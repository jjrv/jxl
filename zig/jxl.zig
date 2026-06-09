const std = @import("std");
const builtin = @import("builtin");

const BitReader = @import("BitReader.zig").BitReader;
const ImageHeader = @import("ImageHeader.zig").ImageHeader;
const FrameHeader = @import("FrameHeader.zig").FrameHeader;
const FrameDimensions = @import("FrameDimensions.zig").FrameDimensions;
const Toc = @import("Toc.zig");
const dequant_generator = if (use_runtime_dequant_matrices) @import("gen_dequant_matrices.zig") else struct {};

const default_max_pixels: usize = 4096 * 4096;
const use_runtime_dequant_matrices = builtin.target.cpu.arch.isWasm();

extern "env" fn jxl_now_ms() f64;

pub const JxlProfileStepId = enum(u32) {
    container = 1,
    image_header = 2,
    frame_header = 3,
    toc = 4,
    lf_global = 5,
    allocate_buffers = 6,
    dc_groups = 7,
    adaptive_dc_smoothing = 8,
    ac_global = 9,
    ac_groups = 10,
    modular_groups = 11,
    cpu_restoration = 12,
    pack_xyb_f32 = 13,
    color_convert_rgba8 = 14,
    pack_epf_sigma = 15,
    ac_setup = 16,
    ac_entropy = 17,
    ac_dequant = 18,
    ac_idct = 19,
    ac_write_planes = 20,
    ac_modular_extra = 21,
    ac_modular_decode = 22,
    ac_modular_inverse = 23,
    ac_modular_copy = 24,
};

pub const JxlProfileStep = struct {
    id: JxlProfileStepId,
    ms: f64,
};

pub const JxlProfiler = struct {
    steps: [64]JxlProfileStep = undefined,
    count: usize = 0,

    pub fn add(self: *JxlProfiler, id: JxlProfileStepId, ms: f64) void {
        if (self.count >= self.steps.len) return;
        self.steps[self.count] = .{ .id = id, .ms = ms };
        self.count += 1;
    }
};

const ProfileMark = struct {
    profiler: ?*JxlProfiler,
    id: JxlProfileStepId,
    start_ms: f64,

    fn end(self: ProfileMark) void {
        if (self.profiler) |profiler| profiler.add(self.id, profileNowMs() - self.start_ms);
    }
};

const ACGroupProfileField = enum {
    setup,
    entropy,
    dequant,
    idct,
    write_planes,
    modular_extra,
    modular_decode,
    modular_inverse,
    modular_copy,
};

const ACGroupProfile = struct {
    setup_ms: f64 = 0.0,
    entropy_ms: f64 = 0.0,
    dequant_ms: f64 = 0.0,
    idct_ms: f64 = 0.0,
    write_planes_ms: f64 = 0.0,
    modular_extra_ms: f64 = 0.0,
    modular_decode_ms: f64 = 0.0,
    modular_inverse_ms: f64 = 0.0,
    modular_copy_ms: f64 = 0.0,

    fn add(self: *ACGroupProfile, field: ACGroupProfileField, ms: f64) void {
        switch (field) {
            .setup => self.setup_ms += ms,
            .entropy => self.entropy_ms += ms,
            .dequant => self.dequant_ms += ms,
            .idct => self.idct_ms += ms,
            .write_planes => self.write_planes_ms += ms,
            .modular_extra => self.modular_extra_ms += ms,
            .modular_decode => self.modular_decode_ms += ms,
            .modular_inverse => self.modular_inverse_ms += ms,
            .modular_copy => self.modular_copy_ms += ms,
        }
    }

    fn flush(self: ACGroupProfile, profiler: *JxlProfiler) void {
        profiler.add(.ac_setup, self.setup_ms);
        profiler.add(.ac_entropy, self.entropy_ms);
        profiler.add(.ac_dequant, self.dequant_ms);
        profiler.add(.ac_idct, self.idct_ms);
        profiler.add(.ac_write_planes, self.write_planes_ms);
        profiler.add(.ac_modular_extra, self.modular_extra_ms);
        profiler.add(.ac_modular_decode, self.modular_decode_ms);
        profiler.add(.ac_modular_inverse, self.modular_inverse_ms);
        profiler.add(.ac_modular_copy, self.modular_copy_ms);
    }
};

fn beginACProfile(profile: ?*ACGroupProfile) f64 {
    return if (profile != null) profileNowMs() else 0.0;
}

fn endACProfile(profile: ?*ACGroupProfile, field: ACGroupProfileField, start_ms: f64) void {
    if (profile) |p| p.add(field, profileNowMs() - start_ms);
}

fn beginProfile(options: JxlDecodeOptions, id: JxlProfileStepId) ProfileMark {
    return .{
        .profiler = options.profile,
        .id = id,
        .start_ms = if (options.profile != null) profileNowMs() else 0.0,
    };
}

fn profileNowMs() f64 {
    if (comptime builtin.target.cpu.arch.isWasm()) return jxl_now_ms();
    if (comptime builtin.target.os.tag == .linux) {
        var ts: std.os.linux.timespec = undefined;
        if (std.os.linux.clock_gettime(.MONOTONIC, &ts) != 0) return 0.0;
        return @as(f64, @floatFromInt(ts.sec)) * 1000.0 + @as(f64, @floatFromInt(ts.nsec)) / 1000000.0;
    }
    return 0.0;
}

var trace_enabled = false;

fn tracePrint(comptime fmt: []const u8, args: anytype) void {
    if (comptime builtin.target.cpu.arch.isWasm()) {
        return;
    }
    if (trace_enabled) std.debug.print(fmt, args);
}

pub const JxlOutputFormat = enum {
    rgba8,
    rgba16,
    rgba16f,
    xyb_f32,
};

pub const JxlDecodeOptions = struct {
    output_format: JxlOutputFormat = .rgba8,
    max_pixels: usize = default_max_pixels,
    allow_animation: bool = false,
    apply_restoration: bool = true,
    diagnostics: bool = false,
    profile: ?*JxlProfiler = null,
};

pub const JxlRestorationInfo = struct {
    gaborish: bool = false,
    epf_iters: u8 = 0,
    xsize_blocks: usize = 0,
    ysize_blocks: usize = 0,
    gab_x_weight1: f32 = 0.0,
    gab_x_weight2: f32 = 0.0,
    gab_y_weight1: f32 = 0.0,
    gab_y_weight2: f32 = 0.0,
    gab_b_weight1: f32 = 0.0,
    gab_b_weight2: f32 = 0.0,
};

pub const JxlDecodedImage = struct {
    width: usize,
    height: usize,
    channels: usize,
    bits_per_sample: u8,
    stride_bytes: usize,
    pixels: []u8,
    epf_sigma: []u8 = &.{},
    restoration: JxlRestorationInfo = .{},

    pub fn deinit(self: *JxlDecodedImage, allocator: std.mem.Allocator) void {
        allocator.free(self.pixels);
        if (self.epf_sigma.len != 0) allocator.free(self.epf_sigma);
        self.* = .{
            .width = 0,
            .height = 0,
            .channels = 0,
            .bits_per_sample = 0,
            .stride_bytes = 0,
            .pixels = &.{},
            .epf_sigma = &.{},
            .restoration = .{},
        };
    }
};

pub fn decodeJxl(allocator: std.mem.Allocator, bytes: []const u8, options: JxlDecodeOptions) !JxlDecodedImage {
    const previous_trace = trace_enabled;
    trace_enabled = options.diagnostics;
    defer trace_enabled = previous_trace;

    switch (options.output_format) {
        .rgba8, .xyb_f32 => {},
        else => return error.UnsupportedJxlOutputFormat,
    }

    const codestream_raw = codestream_raw: {
        const mark = beginProfile(options, .container);
        defer mark.end();
        break :codestream_raw try extractCodestream(bytes);
    };
    // Pad codestream with 8 zero bytes so BitReader can safely read past the end.
    const codestream = try allocator.alloc(u8, codestream_raw.len + 8);
    defer allocator.free(codestream);
    @memcpy(codestream[0..codestream_raw.len], codestream_raw);
    @memset(codestream[codestream_raw.len..], 0);
    var br = BitReader.init(codestream, 16);

    tracePrint("before ImageHeader pos={d}\n", .{br.pos});
    var image = image: {
        const mark = beginProfile(options, .image_header);
        defer mark.end();
        break :image try ImageHeader.init(&br, allocator);
    };
    defer image.deinit(allocator);
    tracePrint("after ImageHeader pos={d}\n", .{br.pos});

    if (image.metadata.animation != null and !options.allow_animation) return error.JxlAnimationNotSupported;

    if (image.metadata.colour_encoding) |encoding| {
        if (encoding.want_icc) {
            const enc_size = br.getVar64();
            _ = enc_size;
        }
    }

    if (image.metadata.preview) |_| {
        // TODO
    }

    br.skipToByte();

    tracePrint("before FrameHeader pos={d}\n", .{br.pos});
    var frame = frame: {
        const mark = beginProfile(options, .frame_header);
        defer mark.end();
        break :frame try FrameHeader.init(&br, allocator, &image);
    };
    defer frame.deinit(allocator);
    tracePrint("after FrameHeader pos={d}\n", .{br.pos});
    const dim = FrameDimensions.init(&image, &frame);
    const num_passes = if (frame.passes) |p| p.num_passes else 1;
    _ = dim.numTocEntries(num_passes);
    const restoration_info: JxlRestorationInfo = if (frame.encoding == .varDCT) restorationInfo(&frame, dim.xsize_blocks, dim.ysize_blocks) else .{};

    tracePrint("frame encoding: {s} do_YCbCr={} xyb_encoded={}\n", .{ @tagName(frame.encoding), frame.do_YCbCr, image.metadata.xyb_encoded });
    tracePrint("frame flags: noise={} patches={} splines={} useLFFrame={} skipAdaptiveLFSmoothing={}\n", .{
        frame.flags.noise, frame.flags.patches, frame.flags.splines, frame.flags.useLFFrame, frame.flags.skipAdaptiveLFSmoothing,
    });
    tracePrint("num_extra: {d}\n", .{image.metadata.num_extra});
    tracePrint("\n=== Frame Dimensions ===\n", .{});
    tracePrint("xsize: {d}, ysize: {d}\n", .{ dim.xsize, dim.ysize });
    tracePrint("num_groups: {d} ({d}x{d})\n", .{ dim.num_groups, dim.xsize_groups, dim.ysize_groups });
    tracePrint("group_dim: {d}\n", .{dim.group_dim});

    tracePrint("\n=== TOC ===\n", .{});
    var toc = toc: {
        const mark = beginProfile(options, .toc);
        defer mark.end();
        break :toc try Toc.readToc(&br, allocator, dim, num_passes);
    };
    defer toc.deinit(allocator);

    tracePrint("TOC: {d} entries\n", .{toc.sizes.len});
    for (toc.offsets, toc.sizes, 0..) |off, sz, i| {
        tracePrint("  [{d:2}] offset={d:8} size={d:8}\n", .{ i, off, sz });
    }

    // LfGlobal starts right after TOC
    const lf_global_start_bit: usize = br.pos;
    tracePrint("LfGlobal start: absolute pos={d}\n", .{lf_global_start_bit});

    // Decode LfGlobal (tree, histograms, global header)
    var vardct_state = VarDCTState.VarDCTGlobal{};
    defer vardct_state.deinit(allocator);
    var global_state = global_state: {
        const mark = beginProfile(options, .lf_global);
        defer mark.end();
        if (frame.encoding == .varDCT) try ensureDefaultDequantMatrices(allocator);
        break :global_state try decodeLfGlobal(&br, allocator, &frame, if (frame.encoding == .varDCT) &vardct_state else null);
    };
    defer global_state.deinit(allocator);

    // Total channels: for modular, 3 color + num_extra; for VarDCT, only num_extra (extra channels)
    const nb_chans: usize = if (frame.encoding == .modular) 3 + image.metadata.num_extra else image.metadata.num_extra;

    const out_w = dim.xsize;
    const out_h = dim.ysize;
    const pixel_count = try std.math.mul(usize, out_w, out_h);
    if (pixel_count > options.max_pixels) return error.JxlImageTooLarge;
    const stride_bytes = try std.math.mul(usize, out_w, 4);
    const out_len = try std.math.mul(usize, pixel_count, 4);
    const alloc_mark = beginProfile(options, .allocate_buffers);
    const out_pixels = try allocator.alloc(u8, out_len);
    var out_pixels_owned = true;
    defer if (out_pixels_owned) allocator.free(out_pixels);
    @memset(out_pixels, 0);

    // Intermediate float XYB planes for VarDCT reconstruction
    var xyb_planes: [3][]f32 = undefined;
    var xyb_allocated: usize = 0;
    defer for (0..xyb_allocated) |c| allocator.free(xyb_planes[c]);
    for (0..3) |c| {
        xyb_planes[c] = try allocator.alloc(f32, pixel_count);
        xyb_allocated += 1;
        @memset(xyb_planes[c], 0.0);
    }
    alloc_mark.end();

    const pass_group_base_idx: usize = 2 + dim.num_dc_groups;

    // Decode DC groups for VarDCT mode
    if (frame.encoding == .varDCT) {
        const mark = beginProfile(options, .dc_groups);
        vardct_state.xsize_blocks = dim.xsize_blocks;
        vardct_state.ysize_blocks = dim.ysize_blocks;
        const blocks = try allocator.create(VarDCTState.BlockGrid);
        blocks.* = try VarDCTState.BlockGrid.init(allocator, dim.xsize_blocks, dim.ysize_blocks, num_passes);
        vardct_state.blocks = blocks;

        for (0..dim.num_dc_groups) |dcg| {
            const dc_group_idx = 1 + dcg;
            const dc_byte_offset = lf_global_start_bit / 8 + @as(usize, @intCast(toc.offsets[dc_group_idx]));
            const dc_size = toc.sizes[dc_group_idx];
            tracePrint("\n=== DC Group (idx={d}, offset={d}, size={d}) ===\n", .{ dc_group_idx, dc_byte_offset, dc_size });

            const dc_raw = codestream[dc_byte_offset .. dc_byte_offset + dc_size];
            const dc_data = try allocator.alloc(u8, dc_raw.len + 8);
            defer allocator.free(dc_data);
            @memcpy(dc_data[0..dc_raw.len], dc_raw);
            @memset(dc_data[dc_raw.len..], 0);

            try decodeDCGroup(dc_data, &global_state, &vardct_state, &frame, dcg, dim.num_dc_groups, dim.xsize_blocks, dim.ysize_blocks, allocator);
        }
        mark.end();

        if (!frame.flags.skipAdaptiveLFSmoothing and !frame.flags.useLFFrame) {
            const smooth_mark = beginProfile(options, .adaptive_dc_smoothing);
            defer smooth_mark.end();
            try adaptiveDCSmoothing(&vardct_state, allocator);
        }
    }

    // Decode AC Global for VarDCT mode
    if (frame.encoding == .varDCT) {
        const mark = beginProfile(options, .ac_global);
        defer mark.end();
        const ac_global_idx = 1 + dim.num_dc_groups;
        const ac_global_byte_offset = lf_global_start_bit / 8 + @as(usize, @intCast(toc.offsets[ac_global_idx]));
        const ac_global_size = toc.sizes[ac_global_idx];
        tracePrint("\n=== AC Global (idx={d}, offset={d}, size={d}) ===\n", .{ ac_global_idx, ac_global_byte_offset, ac_global_size });

        const ac_global_raw = codestream[ac_global_byte_offset .. ac_global_byte_offset + ac_global_size];
        const ac_global_data = try allocator.alloc(u8, ac_global_raw.len + 8);
        defer allocator.free(ac_global_data);
        @memcpy(ac_global_data[0..ac_global_raw.len], ac_global_raw);
        @memset(ac_global_data[ac_global_raw.len..], 0);

        var ac_br = BitReader.init(ac_global_data, 0);
        try decodeACGlobal(&ac_br, allocator, num_passes, &vardct_state, dim.num_groups);
    }

    // Decode all PassGroups
    // NOTE: For VarDCT, AC groups contain VarDCT coefficients before modular data.
    // For now, we consume the VarDCT stream (placeholder) and skip modular extra channels.
    if (frame.encoding == .varDCT) {
        const mark = beginProfile(options, .ac_groups);
        var ac_profile: ACGroupProfile = .{};
        const ac_profile_ptr: ?*ACGroupProfile = if (options.profile != null) &ac_profile else null;
        tracePrint("\n=== VarDCT mode: consuming AC groups ===\n", .{});
        for (0..num_passes) |pass| {
            for (0..dim.num_groups) |g| {
                const group_idx = pass_group_base_idx + pass * dim.num_groups + g;
                const group_byte_offset = lf_global_start_bit / 8 + @as(usize, @intCast(toc.offsets[group_idx]));
                const group_size = toc.sizes[group_idx];

                if (group_size == 0) {
                    tracePrint("Skipping empty AC group {d}\n", .{g});
                    continue;
                }

                const group_raw = codestream[group_byte_offset .. group_byte_offset + group_size];
                const group_data = try allocator.alloc(u8, group_raw.len + 8);
                defer allocator.free(group_data);
                @memcpy(group_data[0..group_raw.len], group_raw);
                @memset(group_data[group_raw.len..], 0);

                try consumeACGroup(group_data, &vardct_state, pass, g, dim, &frame, &xyb_planes, out_pixels, &global_state, image.metadata.num_extra, ac_profile_ptr, allocator);
            }
        }
        mark.end();
        if (options.profile) |profiler| ac_profile.flush(profiler);
    } else {
        const mark = beginProfile(options, .modular_groups);
        defer mark.end();
        const modular_ac_base_id = 1 + 3 * dim.num_dc_groups + kNumQuantTables;

        for (0..num_passes) |pass| {
            for (0..dim.num_groups) |g| {
                const group_idx = pass_group_base_idx + pass * dim.num_groups + g;
                const group_byte_offset = lf_global_start_bit / 8 + @as(usize, @intCast(toc.offsets[group_idx]));
                const group_size = toc.sizes[group_idx];

                if (group_size == 0) {
                    tracePrint("Skipping empty group {d}\n", .{g});
                    continue;
                }

                const rect = groupRect(dim, g);
                const stream_id = modular_ac_base_id + pass * dim.num_groups + g;
                tracePrint("Decoding group {d}: {d}x{d} at ({d},{d}) stream_id={d}\n", .{ g, rect.w, rect.h, rect.x, rect.y, stream_id });

                const group_raw = codestream[group_byte_offset .. group_byte_offset + group_size];
                const group_data = try allocator.alloc(u8, group_raw.len + 8);
                defer allocator.free(group_data);
                @memcpy(group_data[0..group_raw.len], group_raw);
                @memset(group_data[group_raw.len..], 0);
                var group_image = decodePassGroup(group_data, &global_state, rect.w, rect.h, nb_chans, stream_id, allocator) catch |err| {
                    tracePrint("Group {d} decode failed: {s}, skipping\n", .{ g, @errorName(err) });
                    continue;
                };
                defer group_image.deinit(allocator);

                // Copy decoded pixels to output buffer
                try copyGroupToOutput(&group_image, out_pixels, out_w, out_h, rect.x, rect.y, rect.w, rect.h, frame.do_YCbCr);
            }
        }
    }

    // Convert intermediate XYB planes to RGB for VarDCT mode
    if (frame.encoding == .varDCT) {
        if (options.apply_restoration) {
            if (frame.restoration_filter) |rf| {
                const mark = beginProfile(options, .cpu_restoration);
                defer mark.end();
                try applyGaborish(&xyb_planes, out_w, out_h, rf, allocator);
                try applyEPF(&xyb_planes, out_w, out_h, rf, &vardct_state, allocator);
            }
        }

        if (options.output_format == .xyb_f32) {
            const epf_sigma = epf_sigma: {
                const mark = beginProfile(options, .pack_epf_sigma);
                defer mark.end();
                break :epf_sigma try packEPFSigma(allocator, &vardct_state, restoration_info);
            };
            errdefer if (epf_sigma.len != 0) allocator.free(epf_sigma);
            const xyb_pixels = xyb_pixels: {
                const mark = beginProfile(options, .pack_xyb_f32);
                defer mark.end();
                break :xyb_pixels try packXybF32(allocator, &xyb_planes, out_pixels, out_w, out_h, image.metadata.num_extra > 0);
            };
            return .{
                .width = out_w,
                .height = out_h,
                .channels = 4,
                .bits_per_sample = 32,
                .stride_bytes = stride_bytes,
                .pixels = xyb_pixels,
                .epf_sigma = epf_sigma,
                .restoration = restoration_info,
            };
        }

        const mark = beginProfile(options, .color_convert_rgba8);
        defer mark.end();
        for (0..out_h) |y| {
            for (0..out_w) |x| {
                const idx = y * out_w + x;
                const x_val = xyb_planes[0][idx];
                const y_val = xyb_planes[1][idx];
                const b_val = xyb_planes[2][idx];
                const rgb = xybToRgb(x_val, y_val, b_val);
                const dst_idx = idx * 4;
                out_pixels[dst_idx + 0] = @intFromFloat(@max(0.0, @min(255.0, linearToSrgb(rgb.r) * 255.0)));
                out_pixels[dst_idx + 1] = @intFromFloat(@max(0.0, @min(255.0, linearToSrgb(rgb.g) * 255.0)));
                out_pixels[dst_idx + 2] = @intFromFloat(@max(0.0, @min(255.0, linearToSrgb(rgb.b) * 255.0)));
            }
        }
    }

    if (options.output_format == .xyb_f32) return error.UnsupportedJxlOutputFormat;

    out_pixels_owned = false;

    return .{
        .width = out_w,
        .height = out_h,
        .channels = 4,
        .bits_per_sample = 8,
        .stride_bytes = stride_bytes,
        .pixels = out_pixels,
        .restoration = restoration_info,
    };
}

fn restorationInfo(frame: *const FrameHeader, xsize_blocks: usize, ysize_blocks: usize) JxlRestorationInfo {
    if (frame.restoration_filter) |rf| {
        return .{
            .gaborish = rf.gab,
            .epf_iters = rf.epf_iters,
            .xsize_blocks = xsize_blocks,
            .ysize_blocks = ysize_blocks,
            .gab_x_weight1 = rf.gab_x_weight1,
            .gab_x_weight2 = rf.gab_x_weight2,
            .gab_y_weight1 = rf.gab_y_weight1,
            .gab_y_weight2 = rf.gab_y_weight2,
            .gab_b_weight1 = rf.gab_b_weight1,
            .gab_b_weight2 = rf.gab_b_weight2,
        };
    }
    return .{};
}

fn packEPFSigma(allocator: std.mem.Allocator, vardct: *const VarDCTState.VarDCTGlobal, restoration: JxlRestorationInfo) ![]u8 {
    if (restoration.epf_iters == 0 or restoration.xsize_blocks == 0 or restoration.ysize_blocks == 0 or vardct.blocks == null) return &.{};

    const block_count = try std.math.mul(usize, restoration.xsize_blocks, restoration.ysize_blocks);
    const byte_count = try std.math.mul(usize, block_count, 4);
    const sigma = try allocator.alloc(f32, block_count);
    defer allocator.free(sigma);
    computeEPFSigma(vardct, sigma);

    const out = try allocator.alloc(u8, byte_count);
    errdefer allocator.free(out);
    for (sigma, 0..) |value, index| {
        std.mem.writeInt(u32, out[index * 4 ..][0..4], @as(u32, @bitCast(value)), .little);
    }
    return out;
}

fn packXybF32(allocator: std.mem.Allocator, xyb_planes: *const [3][]f32, alpha_rgba: []const u8, width: usize, height: usize, has_alpha: bool) ![]u8 {
    const pixel_count = try std.math.mul(usize, width, height);
    const sample_count = try std.math.mul(usize, pixel_count, 4);
    const byte_count = try std.math.mul(usize, sample_count, 4);
    const out = try allocator.alloc(u8, byte_count);
    errdefer allocator.free(out);

    for (0..3) |channel| {
        const plane = xyb_planes.*[channel];
        for (0..pixel_count) |index| {
            const offset = (channel * pixel_count + index) * 4;
            std.mem.writeInt(u32, out[offset..][0..4], @as(u32, @bitCast(plane[index])), .little);
        }
    }
    const alpha_offset = 3 * pixel_count * 4;
    for (0..pixel_count) |index| {
        const alpha = if (has_alpha) @as(f32, @floatFromInt(alpha_rgba[index * 4 + 3])) / 255.0 else 1.0;
        std.mem.writeInt(u32, out[alpha_offset + index * 4 ..][0..4], @as(u32, @bitCast(alpha)), .little);
    }

    return out;
}

fn groupRect(dim: FrameDimensions, group_id: usize) struct { x: u32, y: u32, w: u32, h: u32 } {
    const gx = group_id % dim.xsize_groups;
    const gy = group_id / dim.xsize_groups;
    const x = gx * dim.group_dim;
    const y = gy * dim.group_dim;
    const w = @min(dim.group_dim, dim.xsize - x);
    const h = @min(dim.group_dim, dim.ysize - y);
    return .{ .x = @intCast(x), .y = @intCast(y), .w = @intCast(w), .h = @intCast(h) };
}

fn copyGroupToOutput(
    image: *const ModularGlobal.ModularImage,
    out_pixels: []u8,
    out_w: usize,
    _: usize,
    x: u32,
    y: u32,
    w: u32,
    h: u32,
    do_ycbcr: bool,
) !void {
    // After all transforms, image should have color channels plus alpha.
    if (image.channels.items.len < 4) {
        tracePrint("Warning: group has only {d} channels, expected 4\n", .{image.channels.items.len});
        return;
    }

    // Find the 4 non-meta channels with the largest dimensions
    var rgb_channels: [4]usize = undefined;
    var found: usize = 0;
    for (image.channels.items, 0..) |ch, channel_index| {
        if (ch.hshift < 0 or ch.vshift < 0) continue; // skip meta channels
        if (found < 4) {
            rgb_channels[found] = channel_index;
            found += 1;
        }
    }
    if (found < 4) {
        tracePrint("Warning: only found {d} non-meta channels\n", .{found});
        return;
    }

    // Copy pixels
    for (0..h) |row| {
        for (0..w) |col| {
            const src_idx = row * w + col;
            const dst_idx = ((y + row) * out_w + (x + col)) * 4;
            const out_x = x + @as(u32, @intCast(col));
            const out_y = y + @as(u32, @intCast(row));
            if (dst_idx + 3 >= out_pixels.len) continue;
            if (do_ycbcr) {
                const cb = image.channels.items[rgb_channels[0]].pixels.?[src_idx];
                const y_sample = image.channels.items[rgb_channels[1]].pixels.?[src_idx];
                const cr = image.channels.items[rgb_channels[2]].pixels.?[src_idx];
                const luma = @as(f64, @floatFromInt(y_sample)) + 128.0;
                const cb_f = @as(f64, @floatFromInt(cb));
                const cr_f = @as(f64, @floatFromInt(cr));
                out_pixels[dst_idx + 0] = toByte(luma + 1.402 * cr_f, out_x, out_y);
                out_pixels[dst_idx + 1] = toByte(luma - (0.114 * 1.772 / 0.587) * cb_f - (0.299 * 1.402 / 0.587) * cr_f, out_x, out_y);
                out_pixels[dst_idx + 2] = toByte(luma + 1.772 * cb_f, out_x, out_y);
                out_pixels[dst_idx + 3] = toByte(@floatFromInt(image.channels.items[rgb_channels[3]].pixels.?[src_idx]), out_x, out_y);
            } else {
                for (0..4) |c| {
                    const ch = image.channels.items[rgb_channels[c]];
                    if (ch.pixels) |p| {
                        out_pixels[dst_idx + c] = toByte(@floatFromInt(p[src_idx]), out_x, out_y);
                    }
                }
            }
        }
    }
}

fn toByte(value: f64, x: u32, y: u32) u8 {
    var dithered = value + ditherAt(x, y);
    if (dithered < 0.0) dithered = 0.0;
    if (dithered > 255.0) dithered = 255.0;
    return @intFromFloat(@round(dithered));
}

fn ditherAt(x: u32, y: u32) f64 {
    const dither = [_]f64{
        -0.4921875, 0.0078125,  -0.3671875, 0.1328125,  -0.4609375, 0.0390625,  -0.3359375, 0.1640625,
        0.2578125,  -0.2421875, 0.3828125,  -0.1171875, 0.2890625,  -0.2109375, 0.4140625,  -0.0859375,
        -0.3046875, 0.1953125,  -0.4296875, 0.0703125,  -0.2734375, 0.2265625,  -0.3984375, 0.1015625,
        0.4453125,  -0.0546875, 0.3203125,  -0.1796875, 0.4765625,  -0.0234375, 0.3515625,  -0.1484375,
        -0.4453125, 0.0546875,  -0.3203125, 0.1796875,  -0.4765625, 0.0234375,  -0.3515625, 0.1484375,
        0.3046875,  -0.1953125, 0.4296875,  -0.0703125, 0.2734375,  -0.2265625, 0.3984375,  -0.1015625,
        -0.2578125, 0.2421875,  -0.3828125, 0.1171875,  -0.2890625, 0.2109375,  -0.4140625, 0.0859375,
        0.4921875,  -0.0078125, 0.3671875,  -0.1328125, 0.4609375,  -0.0390625, 0.3359375,  -0.1640625,
    };
    return dither[(@as(usize, @intCast(y & 7)) * 8) + @as(usize, @intCast(x & 7))];
}

fn extractCodestream(data: []const u8) ![]const u8 {
    if (data.len >= 2 and data[0] == 0xff and data[1] == 0x0a) return data;

    var offset: usize = 0;

    while (offset + 8 <= data.len) {
        const boxSize = std.mem.readInt(u32, data[offset..][0..4], .big);
        if (boxSize < 8) return error.InvalidJPEGXL;

        const boxType = data[offset + 4 .. offset + 8];
        tracePrint("{s}\n", .{boxType});

        if (std.mem.eql(u8, boxType, "jxlc") or std.mem.eql(u8, boxType, "jxlp")) {
            const start = offset + 8;
            const end = offset + @as(usize, boxSize);

            return if (end <= data.len) data[start..end] else error.InvalidJPEGXL;
        }

        offset += boxSize;
    }

    return error.InvalidJPEGXL;
}

const AnsDecoder = @import("AnsDecoder.zig");
const MaTree = @import("modular/MaTree.zig");
const ModularGlobal = @import("modular/ModularGlobal.zig");
const ModularChannel = @import("modular/ModularChannel.zig");
const VarDCTState = @import("VarDCTState.zig");
const DCT = @import("dct.zig");

fn UnpackSigned(u: u32) i32 {
    if ((u & 1) == 0) {
        return @as(i32, @intCast(u >> 1));
    } else {
        return -@as(i32, @intCast((u + 1) >> 1));
    }
}

fn f16ToF32(bits: u16) f32 {
    const sign = @as(u32, bits & 0x8000) << 16;
    const exp = (bits >> 10) & 0x1F;
    const mant = bits & 0x3FF;
    if (exp == 0) {
        if (mant == 0) return @bitCast(sign);
        var mant32: u32 = mant;
        var exp32: i32 = -14;
        while ((mant32 & 0x400) == 0) {
            mant32 <<= 1;
            exp32 -= 1;
        }
        mant32 &= 0x3FF;
        const biased: u32 = @intCast(exp32 + 127);
        return @bitCast(sign | (biased << 23) | (mant32 << 13));
    }
    if (exp == 0x1F) {
        return @bitCast(sign | 0x7F800000 | (@as(u32, mant) << 13));
    }
    const biased = @as(u32, exp) + (127 - 15);
    return @bitCast(sign | (biased << 23) | (@as(u32, mant) << 13));
}

fn parseBlockCtxMap(br: *BitReader, allocator: std.mem.Allocator, v: *VarDCTState.VarDCTGlobal) !void {
    var num_dc_ctxs: usize = 1;
    for (0..3) |j| {
        const count = br.get32(4);
        num_dc_ctxs *= count + 1;
        v.block_ctx_map.dc_thresholds[j] = try allocator.alloc(i32, count);
        for (0..count) |i| {
            const u = br.getVar32(.{ 4, 8, 16, 32 }, .{ 0, 16, 272, 65808 });
            v.block_ctx_map.dc_thresholds[j][i] = UnpackSigned(u);
        }
    }
    const qf_count = br.get32(4);
    v.block_ctx_map.qf_thresholds = try allocator.alloc(u32, qf_count);
    for (0..qf_count) |i| {
        const u = br.getVar32(.{ 2, 3, 5, 8 }, .{ 0, 4, 12, 44 });
        v.block_ctx_map.qf_thresholds[i] = u + 1;
    }
    const ctx_map_size = 3 * VarDCTState.BlockCtxMap.kNumOrders * num_dc_ctxs * (qf_count + 1);
    if (ctx_map_size > 64 * 256) return error.BlockCtxMapTooLarge;
    v.block_ctx_map.ctx_map = try allocator.alloc(u8, ctx_map_size);
    v.block_ctx_map.num_dc_ctxs = num_dc_ctxs;
    var num_ctxs: usize = 0;
    try AnsDecoder.decodeContextMap(v.block_ctx_map.ctx_map, &num_ctxs, br, allocator);
    v.block_ctx_map.num_ctxs = num_ctxs;
    if (num_ctxs > 16) return error.BlockCtxMapTooManyContexts;
    tracePrint("BlockCtxMap stored: num_dc_ctxs={d} qf_count={d} ctx_map_size={d} num_ctxs={d} pos={d}\n", .{ num_dc_ctxs, qf_count, ctx_map_size, num_ctxs, br.pos });
    tracePrint("BlockCtxMap ctx_map: ", .{});
    for (v.block_ctx_map.ctx_map) |cv| tracePrint("{d} ", .{cv});
    tracePrint("\n", .{});
}

const GlobalModularState = struct {
    has_tree: bool = false,
    tree: MaTree.Tree = .empty,
    code: AnsDecoder.ANSCode,
    context_map: []u8 = &.{},
    group_header: ModularGlobal.GroupHeader = .{},

    pub fn init(allocator: std.mem.Allocator) GlobalModularState {
        return .{
            .code = .{
                .alias_tables = &.{},
                .huffman_tables = &.{},
                .uint_config = &.{},
                .histograms = &.{},
                .use_prefix_code = false,
                .log_alpha_size = 8,
                .lz77_enabled = false,
                .lz77_min_symbol = 224,
                .lz77_min_length = 3,
                .lz77_length_uint = .{ .split_exponent = 0, .split_token = 1, .msb_in_token = 0, .lsb_in_token = 0 },
                .lz77_ctx = 0,
                .allocator = allocator,
            },
            .group_header = .{ .transforms = .empty },
        };
    }

    pub fn deinit(self: *GlobalModularState, allocator: std.mem.Allocator) void {
        self.tree.deinit(allocator);
        self.code.deinit();
        allocator.free(self.context_map);
        self.group_header.deinit(allocator);
    }
};

fn decodeLfGlobal(br: *BitReader, allocator: std.mem.Allocator, frame: *const FrameHeader, vardct: ?*VarDCTState.VarDCTGlobal) !GlobalModularState {
    var state = GlobalModularState.init(allocator);
    errdefer state.deinit(allocator);

    tracePrint("\n=== LfGlobal Decode ===\n", .{});

    // LfGlobal structure (per spec Annex F/G, matching libjxl dec_frame.cc ProcessDCGlobal):
    // 1. Patches (if kPatches flag)
    // 2. Splines (if kSplines flag)
    // 3. Noise (if kNoise flag)
    // 4. DequantMatrices::DecodeDC
    // 5. GlobalDCInfo (if VarDCT encoding)
    // 6. Modular global info (has_tree, tree, histograms, GroupHeader)

    // Steps 1-3: skip if flags not set (dice-vardct has none of these)
    if (frame.flags.patches) {
        tracePrint("WARNING: patches flag set, not implemented\n", .{});
        return error.PatchesNotImplemented;
    }
    if (frame.flags.splines) {
        tracePrint("WARNING: splines flag set, not implemented\n", .{});
        return error.SplinesNotImplemented;
    }
    if (frame.flags.noise) {
        tracePrint("WARNING: noise flag set, not implemented\n", .{});
        return error.NoiseNotImplemented;
    }

    // Step 4: DequantMatrices::DecodeDC
    const dm_all_default = br.get(bool);
    tracePrint("DequantMatrices::DecodeDC all_default={} pos={d}\n", .{ dm_all_default, br.pos });
    if (!dm_all_default) {
        // Read 3 F16 values (dc_quant for each channel)
        for (0..3) |_| {
            _ = br.get32(16); // skip F16
        }
    }

    // Step 5: GlobalDCInfo (VarDCT only)
    if (frame.encoding == .varDCT) {
        tracePrint("Decoding GlobalDCInfo (VarDCT)...\n", .{});

        // Quantizer::Decode - Bundle(QuantizerParams)
        const global_scale = br.getVar32(.{ 11, 11, 12, 16 }, .{ 1, 2049, 4097, 8193 });
        const quant_dc = br.getVar32(.{ 0, 5, 8, 16 }, .{ 16, 1, 1, 1 });
        tracePrint("Quantizer: global_scale={d} quant_dc={d} pos={d}\n", .{ global_scale, quant_dc, br.pos });
        if (vardct) |v| {
            v.quantizer.global_scale = global_scale;
            v.quantizer.quant_dc = quant_dc;
        }

        // BlockCtxMap::Decode
        const bctx_is_default = br.get(bool);
        tracePrint("BlockCtxMap is_default={} pos={d}\n", .{ bctx_is_default, br.pos });
        if (!bctx_is_default) {
            if (vardct) |v| {
                try parseBlockCtxMap(br, allocator, v);
            } else {
                // Skip without storing
                var num_dc_ctxs: usize = 1;
                for (0..3) |_| {
                    const count = br.get32(4);
                    num_dc_ctxs *= count + 1;
                    for (0..count) |_| {
                        _ = br.getVar32(.{ 4, 8, 16, 32 }, .{ 0, 16, 272, 65808 });
                    }
                }
                const qf_count = br.get32(4);
                for (0..qf_count) |_| {
                    _ = br.getVar32(.{ 2, 3, 5, 8 }, .{ 0, 4, 12, 44 });
                }
                const ctx_map_size = 3 * VarDCTState.BlockCtxMap.kNumOrders * num_dc_ctxs * (qf_count + 1);
                if (ctx_map_size > 64 * 256) return error.BlockCtxMapTooLarge;
                const ctx_map = try allocator.alloc(u8, ctx_map_size);
                defer allocator.free(ctx_map);
                var num_ctxs: usize = 0;
                try AnsDecoder.decodeContextMap(ctx_map, &num_ctxs, br, allocator);
                if (num_ctxs > 16) return error.BlockCtxMapTooManyContexts;
            }
        } else if (vardct) |v| {
            // Default BlockCtxMap: copy default context map
            v.block_ctx_map.num_ctxs = 15;
            v.block_ctx_map.num_dc_ctxs = 1;
            v.block_ctx_map.ctx_map = try allocator.alloc(u8, VarDCTState.BlockCtxMap.kDefaultCtxMap.len);
            @memcpy(v.block_ctx_map.ctx_map, &VarDCTState.BlockCtxMap.kDefaultCtxMap);
        }

        // ColorCorrelation::DecodeDC (called via cmap.DecodeDC)
        const cmap_all_default = br.get(bool);
        tracePrint("ColorCorrelation all_default={} pos={d}\n", .{ cmap_all_default, br.pos });
        if (!cmap_all_default) {
            const color_factor = br.getVar32(.{ 0, 0, 8, 16 }, .{ 84, 256, 2, 258 });
            const base_x_f16: u16 = @intCast(br.get32(16));
            const base_b_f16: u16 = @intCast(br.get32(16));
            const ytox_dc = br.get32(8);
            const ytob_dc = br.get32(8);
            if (vardct) |v| {
                v.color_correlation.base_correlation_x = f16ToF32(base_x_f16);
                v.color_correlation.base_correlation_b = f16ToF32(base_b_f16);
                v.color_correlation.ytox_dc = @as(i32, UnpackSigned(ytox_dc));
                v.color_correlation.ytob_dc = @as(i32, UnpackSigned(ytob_dc));
                _ = color_factor;
            }
        }

        tracePrint("GlobalDCInfo decode complete! pos={d}\n", .{br.pos});
    }

    // Step 6: Modular global info
    state.has_tree = br.get(bool);
    tracePrint("has_tree={} pos={d}\n", .{ state.has_tree, br.pos });

    if (state.has_tree) {
        // Decode tree histograms
        var tree_code = try AnsDecoder.ANSCode.init(allocator);
        defer tree_code.deinit();
        // Tree contexts: 6 base + 1 potential LZ77 context
        var tree_context_map: [7]u8 = .{0} ** 7;
        try AnsDecoder.decodeHistograms(br, 6, &tree_code, &tree_context_map, allocator, false);
        tracePrint("Decoded tree histograms successfully! pos={d}\n", .{br.pos});

        // Decode the MA tree using ANSSymbolReader
        var tree_reader = try AnsDecoder.ANSSymbolReader.init(&tree_code, br);
        defer tree_reader.deinit();
        state.tree = MaTree.treeInit();
        const tree_size_limit = 1 << 22;
        try MaTree.decodeTree(&tree_reader, br, &tree_context_map, &state.tree, tree_size_limit, allocator);
        tracePrint("Decoded MA tree: {d} nodes, pos={d}\n", .{ state.tree.items.len, br.pos });
        var max_prop: i16 = -1;
        var prop_counts = [_]u32{0} ** 16;
        for (state.tree.items) |node| {
            if (node.property > max_prop) max_prop = node.property;
            if (node.property >= 0) prop_counts[@intCast(node.property)] += 1;
        }
        tracePrint("Tree max property: {d}\n", .{max_prop});
        for (prop_counts, 0..) |c, i| {
            if (c > 0) tracePrint("  property {d}: {d} nodes\n", .{ i, c });
        }

        if (!tree_reader.checkFinalState()) {
            tracePrint("WARNING: Tree ANS final state mismatch!\n", .{});
        } else {
            tracePrint("Tree ANS final state OK\n", .{});
        }

        // Decode modular histograms for global data
        const num_modular_contexts = (state.tree.items.len + 1) / 2;
        tracePrint("Decoding modular histograms with {d} contexts...\n", .{num_modular_contexts});
        state.code = try AnsDecoder.ANSCode.init(allocator);
        state.context_map = try allocator.alloc(u8, num_modular_contexts);
        try AnsDecoder.decodeHistograms(br, num_modular_contexts, &state.code, state.context_map, allocator, false);
        tracePrint("Decoded modular histograms: {d} histograms, log_alpha_size={d}, pos={d}\n", .{
            state.code.histograms.len, state.code.log_alpha_size, br.pos,
        });

        // Decode GroupHeader (raw bits, not ANS)
        state.group_header = try ModularGlobal.GroupHeader.init(br, allocator);
        tracePrint("GroupHeader: use_global_tree={} num_transforms={d} pos={d}\n", .{
            state.group_header.use_global_tree,
            state.group_header.transforms.items.len,
            br.pos,
        });

        tracePrint("LfGlobal decode complete! pos={d}\n", .{br.pos});
    }

    return state;
}

fn decodePassGroup(
    group_data: []const u8,
    global_state: *const GlobalModularState,
    rect_w: u32,
    rect_h: u32,
    nb_chans: usize,
    group_id: usize,
    allocator: std.mem.Allocator,
) !ModularGlobal.ModularImage {
    tracePrint("\n=== PassGroup Decode (group_id={d}) ===\n", .{group_id});
    tracePrint("Group data size: {d}, rect: {d}x{d}\n", .{ group_data.len, rect_w, rect_h });

    var br = BitReader.init(group_data, 0);

    // Decode GroupHeader
    var group_header = try ModularGlobal.GroupHeader.init(&br, allocator);
    defer group_header.deinit(allocator);
    tracePrint("GroupHeader: use_global_tree={} num_transforms={d} wp_all_default={} pos={d}\n", .{
        group_header.use_global_tree,
        group_header.transforms.items.len,
        group_header.wp_header.all_default,
        br.pos,
    });
    for (group_header.transforms.items, 0..) |t, i| {
        tracePrint("  Transform {d}: id={s} begin_c={d} rct_type={d} num_c={d}\n", .{
            i, @tagName(t.id), t.begin_c, t.rct_type, t.num_c,
        });
    }

    // Use global or local tree/histograms
    const tree = if (group_header.use_global_tree) global_state.tree.items else {
        tracePrint("Local tree decode not implemented yet\n", .{});
        return error.LocalTreeNotImplemented;
    };
    const code = if (group_header.use_global_tree) &global_state.code else {
        tracePrint("Local histogram decode not implemented yet\n", .{});
        return error.LocalHistogramNotImplemented;
    };
    const context_map = if (group_header.use_global_tree) global_state.context_map else {
        tracePrint("Local context map not implemented yet\n", .{});
        return error.LocalContextMapNotImplemented;
    };
    const wp_header = group_header.wp_header;

    // Create ModularImage and apply transforms
    var image = try ModularGlobal.ModularImage.init(allocator, rect_w, rect_h, 8, nb_chans);
    errdefer image.deinit(allocator);
    for (group_header.transforms.items) |t| try t.metaApply(&image, allocator);
    try image.allocatePixels(allocator);

    // Create ANSSymbolReader
    var reader = try AnsDecoder.ANSSymbolReader.init(code, &br);
    defer reader.deinit();

    // Decode each channel
    for (image.channels.items, 0..) |ch, c| {
        if (ch.w == 0 or ch.h == 0) continue;
        const channel = ch.pixels orelse continue;
        @memset(channel, 0);

        tracePrint("Decoding channel {d} ({d}x{d})...\n", .{ c, ch.w, ch.h });
        const symbols = try ModularChannel.decodeModularChannel(
            &br,
            &reader,
            context_map,
            tree,
            channel,
            ch.w,
            ch.h,
            c,
            group_id,
            wp_header,
            allocator,
        );
        tracePrint("Channel {d} decoded. First pixel: {d} symbols={d} ANS=0x{x} pos={d}\n", .{ c, channel[0], symbols, reader.state, br.pos });
    }

    // Check ANS final state
    if (!reader.checkFinalState()) {
        tracePrint("WARNING: Group ANS final state mismatch!\n", .{});
    } else {
        tracePrint("Group ANS final state OK\n", .{});
    }

    tracePrint("PassGroup decode complete! pos={d}\n", .{br.pos});

    // Apply inverse transforms in reverse order
    var i: usize = group_header.transforms.items.len;
    while (i > 0) {
        i -= 1;
        try group_header.transforms.items[i].inverseApply(&image, allocator);
    }

    return image;
}

const kNumQuantTables: usize = 17;

/// Decode a modular substream using global tree/code.
/// The caller provides explicit channel dimensions.
const ChannelSize = struct {
    w: u32,
    h: u32,
    hshift: i32 = 0,
    vshift: i32 = 0,
};

fn varDCTDCStreamId(group_id: usize) usize {
    return 1 + group_id;
}

fn acMetadataStreamId(num_dc_groups: usize, group_id: usize) usize {
    return 1 + 2 * num_dc_groups + group_id;
}

fn chromaRawHShift(mode: u2) usize {
    return switch (mode) {
        0 => 0,
        1 => 1,
        2 => 1,
        3 => 0,
    };
}

fn chromaRawVShift(mode: u2) usize {
    return switch (mode) {
        0 => 0,
        1 => 1,
        2 => 0,
        3 => 1,
    };
}

fn chromaHShift(frame: *const FrameHeader, channel: usize) usize {
    const modes = frame.jpeg_upsampling orelse return 0;
    var max_hshift: usize = 0;
    for (modes) |mode| max_hshift = @max(max_hshift, chromaRawHShift(mode));
    return max_hshift - chromaRawHShift(modes[channel]);
}

fn chromaVShift(frame: *const FrameHeader, channel: usize) usize {
    const modes = frame.jpeg_upsampling orelse return 0;
    var max_vshift: usize = 0;
    for (modes) |mode| max_vshift = @max(max_vshift, chromaRawVShift(mode));
    return max_vshift - chromaRawVShift(modes[channel]);
}

fn decodeModularSubstream(
    br: *BitReader,
    global_state: *const GlobalModularState,
    channel_sizes: []const ChannelSize,
    stream_id: usize,
    ac_profile: ?*ACGroupProfile,
    allocator: std.mem.Allocator,
) !ModularGlobal.ModularImage {
    // Decode GroupHeader
    var group_header = try ModularGlobal.GroupHeader.init(br, allocator);
    defer group_header.deinit(allocator);
    tracePrint("  Substream GroupHeader: use_global_tree={} num_transforms={d} pos={d}\n", .{
        group_header.use_global_tree,
        group_header.transforms.items.len,
        br.pos,
    });

    // Use global or local tree/histograms
    var local_tree: MaTree.Tree = MaTree.treeInit();
    defer local_tree.deinit(allocator);
    var local_code: AnsDecoder.ANSCode = try AnsDecoder.ANSCode.init(allocator);
    defer local_code.deinit();
    var local_context_map: []u8 = &.{};
    defer if (!group_header.use_global_tree and local_context_map.len > 0) allocator.free(local_context_map);

    const tree: []const MaTree.TreeNode = if (group_header.use_global_tree) global_state.tree.items else blk: {
        // Decode local tree
        var max_tree_size: usize = 1024;
        for (channel_sizes) |sz| {
            const pixels = @as(usize, sz.w) * @as(usize, sz.h);
            max_tree_size += pixels;
        }
        max_tree_size = @min(max_tree_size, 1 << 20);

        var tree_code = try AnsDecoder.ANSCode.init(allocator);
        defer tree_code.deinit();
        var tree_context_map: [7]u8 = .{0} ** 7;
        tracePrint("  About to decode local tree histograms, pos={d}\n", .{br.pos});
        tracePrint("  tree_code init: histograms.len={d}\n", .{tree_code.histograms.len});
        try AnsDecoder.decodeHistograms(br, 6, &tree_code, &tree_context_map, allocator, false);
        tracePrint("  Local tree histograms decoded successfully!\n", .{});
        tracePrint("  Decoded local tree histograms, pos={d}\n", .{br.pos});

        var tree_reader = try AnsDecoder.ANSSymbolReader.init(&tree_code, br);
        defer tree_reader.deinit();
        try MaTree.decodeTree(&tree_reader, br, &tree_context_map, &local_tree, max_tree_size, allocator);
        tracePrint("  Decoded local tree: {d} nodes\n", .{local_tree.items.len});

        if (!tree_reader.checkFinalState()) {
            tracePrint("WARNING: Local tree ANS final state mismatch!\n", .{});
        }

        break :blk local_tree.items;
    };

    const code: *const AnsDecoder.ANSCode = if (group_header.use_global_tree) &global_state.code else blk: {
        const num_modular_contexts = (tree.len + 1) / 2;
        local_context_map = try allocator.alloc(u8, num_modular_contexts);
        try AnsDecoder.decodeHistograms(br, num_modular_contexts, &local_code, local_context_map, allocator, false);
        tracePrint("  Decoded local histograms: {d} contexts\n", .{num_modular_contexts});
        break :blk &local_code;
    };
    const context_map = if (group_header.use_global_tree) global_state.context_map else local_context_map;
    const wp_header = group_header.wp_header;

    // Create ModularImage with specified channel sizes
    var image = try ModularGlobal.ModularImage.init(allocator, 1, 1, 8, channel_sizes.len);
    errdefer image.deinit(allocator);
    for (channel_sizes, 0..) |sz, i| {
        image.channels.items[i].w = sz.w;
        image.channels.items[i].h = sz.h;
        image.channels.items[i].hshift = sz.hshift;
        image.channels.items[i].vshift = sz.vshift;
        if (sz.w > 0 and sz.h > 0) {
            if (image.channels.items[i].pixels) |p| allocator.free(p);
            image.channels.items[i].pixels = try allocator.alloc(i32, sz.w * sz.h);
            @memset(image.channels.items[i].pixels.?, 0);
        }
    }

    // Apply transforms
    for (group_header.transforms.items) |t| try t.metaApply(&image, allocator);
    try image.allocatePixels(allocator);

    // Create ANSSymbolReader
    const decode_start = beginACProfile(ac_profile);
    var reader = try AnsDecoder.ANSSymbolReader.init(code, br);
    defer reader.deinit();

    // Decode each channel
    for (image.channels.items, 0..) |ch, c| {
        if (ch.w == 0 or ch.h == 0) continue;
        const channel = ch.pixels orelse continue;
        @memset(channel, 0);

        tracePrint("  Decoding substream channel {d} ({d}x{d})...\n", .{ c, ch.w, ch.h });
        const symbols = try ModularChannel.decodeModularChannel(
            br,
            &reader,
            context_map,
            tree,
            channel,
            ch.w,
            ch.h,
            c,
            stream_id,
            wp_header,
            allocator,
        );
        tracePrint("  Channel {d} decoded. symbols={d} pos={d} ANS=0x{x}\n", .{ c, symbols, br.pos, reader.state });
    }

    // Check ANS final state
    const final_ok = reader.checkFinalState();
    if (!final_ok) {
        tracePrint("WARNING: Substream ANS final state mismatch! state=0x{x} expected=0x130000\n", .{reader.state});
    } else {
        tracePrint("Substream ANS final state OK\n", .{});
    }
    endACProfile(ac_profile, .modular_decode, decode_start);

    // Apply inverse transforms in reverse order
    const inverse_start = beginACProfile(ac_profile);
    var i: usize = group_header.transforms.items.len;
    while (i > 0) {
        i -= 1;
        try group_header.transforms.items[i].inverseApply(&image, allocator);
    }
    endACProfile(ac_profile, .modular_inverse, inverse_start);

    return image;
}

/// Decode a DC group for VarDCT mode.
/// Extracts DC coefficients, AC strategy, quant field, and other metadata.
fn decodeDCGroup(
    group_data: []const u8,
    global_state: *const GlobalModularState,
    vardct: *VarDCTState.VarDCTGlobal,
    frame: *const FrameHeader,
    group_id: usize,
    num_dc_groups: usize,
    xsize_blocks: usize,
    ysize_blocks: usize,
    allocator: std.mem.Allocator,
) !void {
    tracePrint("\n=== DecodeDCGroup (group_id={d}) ===\n", .{group_id});
    tracePrint("Group data size: {d}\n", .{group_data.len});

    var br = BitReader.init(group_data, 0);

    // VarDCT DC: 2 bits extra_precision, then modular stream
    const extra_precision = br.get32(2);
    tracePrint("VarDCT DC extra_precision={d} pos={d}\n", .{ extra_precision, br.pos });

    // VarDCT DC modular image: libjxl assigns channel c to c < 2 ? c ^ 1 : c
    // before applying chroma subsampling dimensions.
    const dc_w: u32 = @intCast(xsize_blocks);
    const dc_h: u32 = @intCast(ysize_blocks);
    var vardct_dc_sizes = [_]ChannelSize{ .{ .w = dc_w, .h = dc_h }, .{ .w = dc_w, .h = dc_h }, .{ .w = dc_w, .h = dc_h } };
    var dc_hshift = [_]usize{ 0, 0, 0 };
    var dc_vshift = [_]usize{ 0, 0, 0 };
    for (0..3) |c| {
        const dst_c = if (c < 2) c ^ 1 else c;
        const hshift = chromaHShift(frame, c);
        const vshift = chromaVShift(frame, c);
        dc_hshift[c] = hshift;
        dc_vshift[c] = vshift;
        vardct_dc_sizes[dst_c] = .{
            .w = @intCast(xsize_blocks >> @intCast(hshift)),
            .h = @intCast(ysize_blocks >> @intCast(vshift)),
        };
    }
    var vardct_dc_image = try decodeModularSubstream(&br, global_state, &vardct_dc_sizes, varDCTDCStreamId(group_id), null, allocator);
    defer vardct_dc_image.deinit(allocator);
    tracePrint("VarDCT DC decoded. pos={d}\n", .{br.pos});

    // Copy DC coefficients to block grid with dequantization.
    // libjxl DequantDC: dec[c] = quant[c] * MulDC()[c] * mul + dec_y * CfL_factor[c]
    const block_grid = vardct.blocks.?;
    const inv_global_scale_f = 65536.0 / @as(f32, @floatFromInt(vardct.quantizer.global_scale));
    const inv_quant_dc = inv_global_scale_f / @as(f32, @floatFromInt(vardct.quantizer.quant_dc));
    const dc_quant_inv = vardct.dequant_matrices.dc;
    const mul_dc = [_]f32{
        inv_quant_dc / dc_quant_inv[0],
        inv_quant_dc / dc_quant_inv[1],
        inv_quant_dc / dc_quant_inv[2],
    };
    const mul = 1.0 / @as(f32, @floatFromInt(@as(usize, 1) << @intCast(extra_precision)));
    // Default color correlation DC factors (0 when ColorCorrelation all_default=true)
    const cfl_x = vardct.color_correlation.ytox_dc;
    const cfl_b = vardct.color_correlation.ytob_dc;
    const color_scale = 1.0 / 84.0; // default color_factor = 84
    const cfl_fac_x = vardct.color_correlation.base_correlation_x + @as(f32, @floatFromInt(cfl_x)) * color_scale;
    const cfl_fac_b = vardct.color_correlation.base_correlation_b + @as(f32, @floatFromInt(cfl_b)) * color_scale;

    for (0..3) |c| {
        const src_c = if (c < 2) c ^ 1 else c;
        const ch = vardct_dc_image.channels.items[src_c];
        if (ch.pixels) |src| {
            for (0..dc_h) |y| {
                for (0..dc_w) |x| {
                    const idx = y * dc_w + x;
                    const src_x = x >> @intCast(dc_hshift[c]);
                    const src_y = y >> @intCast(dc_vshift[c]);
                    const src_idx = src_y * ch.w + src_x;
                    block_grid.dc[c][idx] = @as(f32, @floatFromInt(src[src_idx])) * mul_dc[c] * mul;
                }
            }
        }
    }

    // Apply chroma-from-luma to DC: X += Y * cfl_fac_x, B += Y * cfl_fac_b
    for (0..dc_h) |y| {
        for (0..dc_w) |x| {
            const idx = y * dc_w + x;
            const y_val = block_grid.dc[1][idx];
            block_grid.dc[0][idx] += y_val * cfl_fac_x;
            block_grid.dc[2][idx] += y_val * cfl_fac_b;
        }
    }

    // Also fill quant_dc (used for block context computation).
    // This is exactly zero when the BlockCtxMap has no DC thresholds.
    if (vardct.block_ctx_map.num_dc_ctxs <= 1) {
        @memset(block_grid.quant_dc, 0);
    } else {
        for (0..dc_h) |y| {
            for (0..dc_w) |x| {
                const idx = y * dc_w + x;
                var bucket_x: usize = 0;
                var bucket_y: usize = 0;
                var bucket_b: usize = 0;
                for (vardct.block_ctx_map.dc_thresholds[0]) |t| {
                    if (block_grid.dc[0][idx] > @as(f32, @floatFromInt(t))) bucket_x += 1;
                }
                for (vardct.block_ctx_map.dc_thresholds[1]) |t| {
                    if (block_grid.dc[1][idx] > @as(f32, @floatFromInt(t))) bucket_y += 1;
                }
                for (vardct.block_ctx_map.dc_thresholds[2]) |t| {
                    if (block_grid.dc[2][idx] > @as(f32, @floatFromInt(t))) bucket_b += 1;
                }
                var bucket = bucket_x;
                bucket *= vardct.block_ctx_map.dc_thresholds[2].len + 1;
                bucket += bucket_b;
                bucket *= vardct.block_ctx_map.dc_thresholds[1].len + 1;
                bucket += bucket_y;
                block_grid.quant_dc[idx] = @intCast(bucket);
            }
        }
    }

    // Modular DC: extra channels (for dice-vardct, probably none)
    // Skip for now since dice-vardct has no extra channels in DC
    tracePrint("Skipping Modular DC (no extra channels)\n", .{});

    // AC metadata: count, then modular stream
    const upper_bound = xsize_blocks * ysize_blocks;
    const count_bits = ceilLog2Nonzero(upper_bound);
    const count = br.get32(@intCast(count_bits)) + 1;
    tracePrint("AC metadata count={d} (bits={d}) pos={d}\n", .{ count, count_bits, br.pos });

    const color_tile_dim = 8;
    const cr_w: u32 = @intCast((xsize_blocks + color_tile_dim - 1) / color_tile_dim);
    const cr_h: u32 = @intCast((ysize_blocks + color_tile_dim - 1) / color_tile_dim);
    const ac_meta_sizes = &[_]ChannelSize{
        .{ .w = cr_w, .h = cr_h, .hshift = 3, .vshift = 3 }, // YToX
        .{ .w = cr_w, .h = cr_h, .hshift = 3, .vshift = 3 }, // YToB
        .{ .w = @intCast(count), .h = 2 }, // ACS + QF
        .{ .w = @intCast(xsize_blocks), .h = @intCast(ysize_blocks) }, // EPF
    };
    var ac_meta_image = try decodeModularSubstream(&br, global_state, ac_meta_sizes, acMetadataStreamId(num_dc_groups, group_id), null, allocator);
    defer ac_meta_image.deinit(allocator);
    tracePrint("AC metadata decoded. pos={d}\n", .{br.pos});

    // Extract AC strategy and quant field
    const acs_ch = ac_meta_image.channels.items[2];
    if (acs_ch.pixels) |src| {
        var num: usize = 0;
        var local_used_acs: u32 = 0;
        for (0..ysize_blocks) |y| {
            for (0..xsize_blocks) |x| {
                const block_idx = y * xsize_blocks + x;
                if (block_grid.ac_strategy[block_idx] != VarDCTState.BlockGrid.invalid_ac_strategy) {
                    // Already set by a previous multi-block strategy
                    continue;
                }
                if (num >= count) {
                    tracePrint("Invalid AC metadata: count exceeded at block ({d},{d}) count={d}\n", .{ x, y, count });
                    return error.InvalidACMetadataCount;
                }
                const acs_val = src[num];
                const qf_val = src[count + num];
                num += 1;
                if (acs_val >= 27) {
                    tracePrint("Invalid AC strategy {d} at ({d},{d})\n", .{ acs_val, x, y });
                    return error.InvalidACStrategy;
                }
                local_used_acs |= @as(u32, 1) << @intCast(acs_val);
                const cx = kCoveredBlocksX[@intCast(acs_val)];
                const cy = kCoveredBlocksY[@intCast(acs_val)];
                // Set first block
                const clamped_qf = @max(0, @min(255, qf_val));
                block_grid.ac_strategy[block_idx] = @intCast(acs_val);
                block_grid.raw_quant[block_idx] = 1 + clamped_qf;
                // Set non-first blocks in the covered area
                for (0..cy) |iy| {
                    for (0..cx) |ix| {
                        if (ix == 0 and iy == 0) continue;
                        const nx = x + ix;
                        const ny = y + iy;
                        if (nx >= xsize_blocks or ny >= ysize_blocks) continue;
                        const nidx = ny * xsize_blocks + nx;
                        block_grid.ac_strategy[nidx] = @as(u8, @intCast(acs_val)) | 0x80;
                        block_grid.raw_quant[nidx] = 1 + clamped_qf;
                    }
                }
            }
        }
        vardct.used_acs |= local_used_acs;
        tracePrint("AC metadata consumed {d}/{d} entries, local_used_acs=0x{x}, used_acs=0x{x}\n", .{ num, count, local_used_acs, vardct.used_acs });
    }

    // Store color correlation maps
    const yx_ch = ac_meta_image.channels.items[0];
    const yb_ch = ac_meta_image.channels.items[1];
    if (yx_ch.pixels) |src| {
        vardct.color_correlation.map_w = yx_ch.w;
        vardct.color_correlation.map_h = yx_ch.h;
        vardct.color_correlation.ytox_map = try allocator.alloc(i8, yx_ch.w * yx_ch.h);
        for (0..yx_ch.w * yx_ch.h) |i| {
            vardct.color_correlation.ytox_map[i] = @intCast(@max(-128, @min(127, src[i])));
        }
    }
    if (yb_ch.pixels) |src| {
        vardct.color_correlation.ytob_map = try allocator.alloc(i8, yb_ch.w * yb_ch.h);
        for (0..yb_ch.w * yb_ch.h) |i| {
            vardct.color_correlation.ytob_map[i] = @intCast(@max(-128, @min(127, src[i])));
        }
    }

    const epf_ch = ac_meta_image.channels.items[3];
    if (epf_ch.pixels) |src| {
        for (0..ysize_blocks) |y| {
            for (0..xsize_blocks) |x| {
                const block_idx = y * xsize_blocks + x;
                block_grid.epf_sharpness[block_idx] = @intCast(src[block_idx]);
            }
        }
    }

    // Print unique AC strategies used
    var strategy_counts = [_]usize{0} ** 27;
    var first_strategy_counts = [_]usize{0} ** 27;
    var invalid_strategies: usize = 0;
    for (block_grid.ac_strategy) |s| {
        if (s == VarDCTState.BlockGrid.invalid_ac_strategy) {
            invalid_strategies += 1;
            continue;
        }
        const raw = s & 0x7F;
        if (raw < 27) {
            strategy_counts[raw] += 1;
            if ((s & 0x80) == 0) first_strategy_counts[raw] += 1;
        }
    }
    tracePrint("AC strategies used:\n", .{});
    for (0..27) |s| {
        if (strategy_counts[s] > 0) {
            tracePrint("  strategy {d:2}: {d:5} blocks ({d:5} first)\n", .{ s, strategy_counts[s], first_strategy_counts[s] });
        }
    }
    if (invalid_strategies > 0) tracePrint("  invalid/unassigned: {d} blocks\n", .{invalid_strategies});

    tracePrint("DC group decode complete! pos={d}\n", .{br.pos});
}

// AC Global and coefficient order decoding for VarDCT mode.

const kBlockDim = 8;
const kDCTBlockSize = 64;
const kNumOrders = 13;
const kPermutationContexts = 8;
const kCoeffOrderLimit = 6156;
const kCoeffOrderMaxSize = kCoeffOrderLimit * kDCTBlockSize;

fn adaptiveDCSmoothing(vardct: *VarDCTState.VarDCTGlobal, allocator: std.mem.Allocator) !void {
    const xsize = vardct.xsize_blocks;
    const ysize = vardct.ysize_blocks;
    if (xsize <= 2 or ysize <= 2) return;

    const block_grid = vardct.blocks orelse return;
    const num_blocks = xsize * ysize;
    var smoothed = try allocator.alloc(f32, num_blocks * 3);
    defer allocator.free(smoothed);

    for (0..3) |c| {
        @memcpy(smoothed[c * num_blocks .. (c + 1) * num_blocks], block_grid.dc[c]);
    }

    const inv_global_scale = 65536.0 / @as(f32, @floatFromInt(vardct.quantizer.global_scale));
    const inv_quant_dc = inv_global_scale / @as(f32, @floatFromInt(vardct.quantizer.quant_dc));
    const dc_factors = [_]f32{
        inv_quant_dc / vardct.dequant_matrices.dc[0],
        inv_quant_dc / vardct.dequant_matrices.dc[1],
        inv_quant_dc / vardct.dequant_matrices.dc[2],
    };

    const w1: f32 = 0.20345139757231578;
    const w2: f32 = 0.0334829185968739;
    const w0: f32 = 1.0 - 4.0 * (w1 + w2);

    for (1..ysize - 1) |y| {
        for (1..xsize - 1) |x| {
            const idx = y * xsize + x;
            var center = [_]f32{ 0, 0, 0 };
            var smooth = [_]f32{ 0, 0, 0 };
            var gap: f32 = 0.5;

            for (0..3) |c| {
                const plane = block_grid.dc[c];
                const tl = plane[idx - xsize - 1];
                const tc = plane[idx - xsize];
                const tr = plane[idx - xsize + 1];
                const ml = plane[idx - 1];
                const mc = plane[idx];
                const mr = plane[idx + 1];
                const bl = plane[idx + xsize - 1];
                const bc = plane[idx + xsize];
                const br = plane[idx + xsize + 1];

                center[c] = mc;
                smooth[c] = (tl + tr + bl + br) * w2 + (ml + mr + tc + bc) * w1 + mc * w0;

                const channel_gap = @abs((mc - smooth[c]) / dc_factors[c]);
                if (channel_gap > gap) gap = channel_gap;
            }

            var factor: f32 = 3.0 - 4.0 * gap;
            if (factor < 0) factor = 0;

            for (0..3) |c| {
                smoothed[c * num_blocks + idx] = center[c] + (smooth[c] - center[c]) * factor;
            }
        }
    }

    for (0..3) |c| {
        @memcpy(block_grid.dc[c], smoothed[c * num_blocks .. (c + 1) * num_blocks]);
    }
}

const kStrategyOrder = [27]u8{
    0, 1, 1, 1, 2, 3, 4, 4, 5,  5,  6,  6,  1,  1,
    1, 1, 1, 1, 7, 8, 8, 9, 10, 10, 11, 12, 12,
};

const kCoveredBlocksX = [27]u8{ 1, 1, 1, 1, 2, 4, 1, 2, 1, 4, 2, 4, 1, 1, 1, 1, 1, 1, 8, 4, 8, 16, 8, 16, 32, 16, 32 };
const kCoveredBlocksY = [27]u8{ 1, 1, 1, 1, 2, 4, 2, 1, 4, 1, 4, 2, 1, 1, 1, 1, 1, 1, 8, 8, 4, 16, 16, 8, 32, 32, 16 };

const kCoeffOrderOffset = [40]u32{
    0,    1,    2,    3,    4,    5,    6,    10,   14,   18,
    34,   50,   66,   68,   70,   72,   76,   80,   84,   92,
    100,  108,  172,  236,  300,  332,  364,  396,  652,  908,
    1164, 1292, 1420, 1548, 2572, 3596, 4620, 5132, 5644, kCoeffOrderLimit,
};

fn coeffOrderOffset(ord: usize, c: usize) usize {
    return kCoeffOrderOffset[3 * ord + c] * kDCTBlockSize;
}

fn ceilLog2Nonzero(x: usize) usize {
    return std.math.log2_int_ceil(usize, x);
}

// Native tools keep the fast embedded table; Wasm generates it once at startup
// so the browser payload does not carry a 1.5 MB static data section.
const embedded_dequant_matrices: []align(1) const f32 = if (use_runtime_dequant_matrices)
    &[_]f32{}
else
    std.mem.bytesAsSlice(f32, @embedFile("dequant_matrices.bin"));

var runtime_dequant_matrices: []align(1) const f32 = &[_]f32{};

fn ensureDefaultDequantMatrices(allocator: std.mem.Allocator) !void {
    if (comptime !use_runtime_dequant_matrices) return;
    if (runtime_dequant_matrices.len != 0) return;
    const table = try allocator.alloc(f32, dequant_generator.kTotalTableSize);
    errdefer allocator.free(table);
    dequant_generator.computeAllTables(table);
    runtime_dequant_matrices = table;
}

fn defaultDequantMatrices() []align(1) const f32 {
    if (comptime use_runtime_dequant_matrices) return runtime_dequant_matrices;
    return embedded_dequant_matrices;
}

// Offsets into dequant_matrices for each (table, channel).
// Precomputed from required_size_x * required_size_y * 64 per channel.
const kDequantOffsets = [17][3]usize{
    .{      0,     64,    128 },
    .{    192,    256,    320 },
    .{    384,    448,    512 },
    .{    576,    640,    704 },
    .{    768,   1024,   1280 },
    .{   1536,   2560,   3584 },
    .{   4608,   4736,   4864 },
    .{   4992,   5248,   5504 },
    .{   5760,   6272,   6784 },
    .{   7296,   7360,   7424 },
    .{   7488,   7552,   7616 },
    .{   7680,  11776,  15872 },
    .{  19968,  22016,  24064 },
    .{  26112,  42496,  58880 },
    .{  75264,  83456,  91648 },
    .{  99840, 165376, 230912 },
    .{ 296448, 329216, 361984 },
};

const kQuantTablePerStrategy = [27]u8{
    0, 1, 2, 3, 4, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 10, 10,
    11, 12, 12, 13, 14, 14, 15, 16, 16,
};

const kQuantTableSizeX = [17]usize{ 1, 1, 1, 1, 2, 4, 1, 1, 2, 1, 1, 8, 4, 16, 8, 32, 16 };
const kQuantTableSizeY = [17]usize{ 1, 1, 1, 1, 2, 4, 2, 4, 4, 1, 1, 8, 8, 16, 16, 32, 32 };

/// Return the dequant matrix slice for a given strategy and channel.
/// The slice has size = size_x * size_y * 64.
fn dequantMatrixForStrategy(strategy: u8, channel: usize) []align(1) const f32 {
    const qt = kQuantTablePerStrategy[strategy];
    const offset = kDequantOffsets[qt][channel];
    const sx = kQuantTableSizeX[qt];
    const sy = kQuantTableSizeY[qt];
    const num = sx * sy * 64;
    return defaultDequantMatrices()[offset..][0..num];
}

// Resampling scales for ReinterpretingDCT (from libjxl dct_scales.h).
// DCTResampleScales<FROM, TO>::kScales where TO > FROM.
const kResampleScale1to8 = [1]f32{1.0};
const kResampleScale2to16 = [2]f32{ 1.0, 1.108937353592731823 };
const kResampleScale4to32 = [4]f32{ 1.0, 1.025760096781116015, 1.108937353592731823, 1.270559368765487251 };
const kResampleScale8to64 = [8]f32{ 1.0, 1.0063534990068217, 1.0257600967811158, 1.0593017296817173, 1.1089373535927318, 1.1777765381970435, 1.2705593687654873, 1.3944898413647777 };

fn getResampleScale(from: usize, to: usize, idx: usize) f32 {
    if (from == 1 and to == 8) return kResampleScale1to8[idx];
    if (from == 2 and to == 16) return kResampleScale2to16[idx];
    if (from == 4 and to == 32) return kResampleScale4to32[idx];
    if (from == 8 and to == 64) return kResampleScale8to64[idx];
    return 1.0;
}

/// Compute scaled DCT of a small DC grid and place results into the LLF area.
/// Matches libjxl ReinterpretingDCT.
fn reinterpretingDCT(
    comptime rows: usize,
    comptime cols: usize,
    comptime dct_rows: usize,
    comptime dct_cols: usize,
    dc: []const f32,
    dc_stride: usize,
    llf: []f32,
    llf_stride: usize,
    block: []f32,
    scratch: []f32,
) void {
    // Compute scaled DCT of the DC grid (rows x cols)
    // Reuse DCT.dct2d which matches libjxl's ComputeScaledDCT.
    var dc_grid: [rows * cols]f32 = undefined;
    for (0..rows) |y| {
        for (0..cols) |x| {
            dc_grid[y * cols + x] = dc[y * dc_stride + x];
        }
    }
    DCT.dct2d(rows, cols, &dc_grid, block, scratch);

    // Place into LLF with resampling scales.
    // libjxl's ComputeScaledDCT transposes its output when rows >= cols,
    // storing as [y * rows + x]; our dct2d always stores as [y * cols + x].
    if (rows >= cols) {
        for (0..cols) |y| {
            for (0..rows) |x| {
                const scale_y = getResampleScale(cols, dct_cols, y);
                const scale_x = getResampleScale(rows, dct_rows, x);
                // Read from our non-transposed layout at the equivalent position.
                llf[y * llf_stride + x] = block[x * cols + y] * scale_y * scale_x;
            }
        }
    } else {
        for (0..rows) |y| {
            for (0..cols) |x| {
                const scale_y = getResampleScale(rows, dct_rows, y);
                const scale_x = getResampleScale(cols, dct_cols, x);
                llf[y * llf_stride + x] = block[y * cols + x] * scale_y * scale_x;
            }
        }
    }
}

/// Inject DC values into the low-frequency coefficients of a multi-block transform.
/// Matches libjxl LowestFrequenciesFromDC.
fn lowestFrequenciesFromDC(strategy: u8, dc: []const f32, dc_stride: usize, llf: []f32) void {
    var warm_block: [64]f32 = undefined;
    var warm_scratch: [64]f32 = undefined;
    switch (strategy) {
        6 => reinterpretingDCT(2, 1, 16, 8, dc, dc_stride, llf, 16, &warm_block, &warm_scratch),   // DCT16X8
        7 => reinterpretingDCT(1, 2, 8, 16, dc, dc_stride, llf, 16, &warm_block, &warm_scratch),   // DCT8X16
        4 => reinterpretingDCT(2, 2, 16, 16, dc, dc_stride, llf, 16, &warm_block, &warm_scratch),  // DCT16X16
        8 => reinterpretingDCT(4, 1, 32, 8, dc, dc_stride, llf, 32, &warm_block, &warm_scratch),   // DCT32X8
        9 => reinterpretingDCT(1, 4, 8, 32, dc, dc_stride, llf, 32, &warm_block, &warm_scratch),   // DCT8X32
        10 => reinterpretingDCT(4, 2, 32, 16, dc, dc_stride, llf, 32, &warm_block, &warm_scratch), // DCT32X16
        11 => reinterpretingDCT(2, 4, 16, 32, dc, dc_stride, llf, 32, &warm_block, &warm_scratch), // DCT16X32
        5 => reinterpretingDCT(4, 4, 32, 32, dc, dc_stride, llf, 32, &warm_block, &warm_scratch),  // DCT32X32
        18 => reinterpretingDCT(8, 8, 64, 64, dc, dc_stride, llf, 64, &warm_block, &warm_scratch), // DCT64X64
        19 => reinterpretingDCT(8, 4, 64, 32, dc, dc_stride, llf, 64, &warm_block, &warm_scratch), // DCT64X32
        20 => reinterpretingDCT(4, 8, 32, 64, dc, dc_stride, llf, 64, &warm_block, &warm_scratch), // DCT32X64
        else => llf[0] = dc[0], // DCT8X8 and smaller: just DC at position 0
    }
}

fn applyGaborish(xyb_planes: *[3][]f32, width: usize, height: usize, rf: FrameHeader.RestorationFilter, allocator: std.mem.Allocator) !void {
    if (!rf.gab or width == 0 or height == 0) return;

    const plane_len = width * height;
    var scratch = try allocator.alloc(f32, plane_len);
    defer allocator.free(scratch);

    const weight1 = [_]f32{ rf.gab_x_weight1, rf.gab_y_weight1, rf.gab_b_weight1 };
    const weight2 = [_]f32{ rf.gab_x_weight2, rf.gab_y_weight2, rf.gab_b_weight2 };

    for (0..3) |c| {
        const div = 1.0 + 4.0 * (weight1[c] + weight2[c]);
        if (@abs(div) < 1e-8) return error.InvalidGaborishWeights;

        const w0 = 1.0 / div;
        const w1 = weight1[c] / div;
        const w2 = weight2[c] / div;
        const plane = xyb_planes.*[c];

        for (0..height) |y| {
            const y_prev = if (y == 0) 0 else y - 1;
            const y_next = if (y + 1 < height) y + 1 else height - 1;
            for (0..width) |x| {
                const x_prev = if (x == 0) 0 else x - 1;
                const x_next = if (x + 1 < width) x + 1 else width - 1;
                const idx = y * width + x;
                const center = plane[idx];
                const cross = plane[y * width + x_prev] +
                    plane[y * width + x_next] +
                    plane[y_prev * width + x] +
                    plane[y_next * width + x];
                const diagonals = plane[y_prev * width + x_prev] +
                    plane[y_prev * width + x_next] +
                    plane[y_next * width + x_prev] +
                    plane[y_next * width + x_next];
                scratch[idx] = center * w0 + cross * w1 + diagonals * w2;
            }
        }

        @memcpy(plane, scratch);
    }
}

const kInvSigmaNum: f32 = -1.1715728752538099024;
const kMinSigma: f32 = -3.9052429175126996747;

fn clampIndex(value: isize, limit: usize) usize {
    if (value < 0) return 0;
    const idx: usize = @intCast(value);
    if (idx >= limit) return limit - 1;
    return idx;
}

fn samplePlane(plane: []const f32, width: usize, height: usize, x: isize, y: isize) f32 {
    return plane[clampIndex(y, height) * width + clampIndex(x, width)];
}

fn computeEPFSigma(vardct: *const VarDCTState.VarDCTGlobal, sigma: []f32) void {
    const blocks = vardct.blocks.?;
    const quant_scale = @as(f32, @floatFromInt(vardct.quantizer.global_scale)) / 65536.0;
    const sharp_lut = [_]f32{ 0.0, 1.0 / 7.0, 2.0 / 7.0, 3.0 / 7.0, 4.0 / 7.0, 5.0 / 7.0, 6.0 / 7.0, 1.0 };

    for (0..vardct.ysize_blocks) |y| {
        for (0..vardct.xsize_blocks) |x| {
            const idx = y * vardct.xsize_blocks + x;
            const quant = @as(f32, @floatFromInt(@max(blocks.raw_quant[idx], 1)));
            const sharpness = @min(blocks.epf_sharpness[idx], 7);
            const sigma_quant = 0.46 / (quant_scale * quant * kInvSigmaNum);
            var sigma_value = sigma_quant * sharp_lut[sharpness];
            if (sigma_value > -1e-4) sigma_value = -1e-4;
            sigma[idx] = 1.0 / sigma_value;
        }
    }
}

fn epfSadMul(x: usize, y: usize, sm: f32, border_mul: f32) f32 {
    const bsm = sm * border_mul;
    if (y % kBlockDim == 0 or y % kBlockDim == kBlockDim - 1) return bsm;
    if (x % kBlockDim == 0 or x % kBlockDim == kBlockDim - 1) return bsm;
    return sm;
}

fn epfWeight(sad: f32, inv_sigma: f32) f32 {
    const weight = sad * inv_sigma + 1.0;
    return if (weight > 0.0) weight else 0.0;
}

fn applyEPF1(xyb_planes: *[3][]f32, width: usize, height: usize, vardct: *const VarDCTState.VarDCTGlobal, sigma: []const f32, allocator: std.mem.Allocator) !void {
    const plane_len = width * height;
    var out = try allocator.alloc(f32, plane_len * 3);
    defer allocator.free(out);

    const channel_scale = [_]f32{ 40.0, 5.0, 3.5 };
    const border_mul: f32 = 2.0 / 3.0;
    const sm_base: f32 = 1.65;

    for (0..height) |y| {
        const block_y = @min(y / kBlockDim, vardct.ysize_blocks - 1);
        for (0..width) |x| {
            const idx = y * width + x;
            const block_x = @min(x / kBlockDim, vardct.xsize_blocks - 1);
            const sigma_value = sigma[block_y * vardct.xsize_blocks + block_x];
            if (sigma_value < kMinSigma) {
                for (0..3) |c| out[c * plane_len + idx] = xyb_planes.*[c][idx];
                continue;
            }

            const xi: isize = @intCast(x);
            const yi: isize = @intCast(y);
            var sad = [_]f32{ 0.0, 0.0, 0.0, 0.0 };

            for (0..3) |c| {
                const plane = xyb_planes.*[c];
                const p20 = samplePlane(plane, width, height, xi, yi - 2);
                const p21 = samplePlane(plane, width, height, xi, yi - 1);
                const p11 = samplePlane(plane, width, height, xi - 1, yi - 1);
                const p31 = samplePlane(plane, width, height, xi + 1, yi - 1);
                const p02 = samplePlane(plane, width, height, xi - 2, yi);
                const p12 = samplePlane(plane, width, height, xi - 1, yi);
                const p22 = samplePlane(plane, width, height, xi, yi);
                const p32 = samplePlane(plane, width, height, xi + 1, yi);
                const p42 = samplePlane(plane, width, height, xi + 2, yi);
                const p13 = samplePlane(plane, width, height, xi - 1, yi + 1);
                const p23 = samplePlane(plane, width, height, xi, yi + 1);
                const p33 = samplePlane(plane, width, height, xi + 1, yi + 1);
                const p24 = samplePlane(plane, width, height, xi, yi + 2);

                var sad0 = @abs(p20 - p21);
                var sad1 = @abs(p11 - p21);
                var sad2 = @abs(p31 - p21);
                sad1 += @abs(p02 - p12);
                sad0 += @abs(p11 - p12);
                const t0 = @abs(p12 - p22);
                sad1 += t0;
                sad2 += t0;
                const t1 = @abs(p22 - p21);
                var sad3 = t1;
                sad0 += t1;
                sad0 += @abs(p31 - p32);
                const t2 = @abs(p22 - p32);
                sad1 += t2;
                sad2 += t2;
                sad2 += @abs(p42 - p32);
                sad3 += @abs(p13 - p12);
                const t3 = @abs(p22 - p23);
                sad0 += t3;
                sad3 += t3;
                sad1 += @abs(p13 - p23);
                sad2 += @abs(p33 - p23);
                sad3 += @abs(p33 - p32);
                sad3 += @abs(p24 - p23);

                sad[0] += sad0 * channel_scale[c];
                sad[1] += sad1 * channel_scale[c];
                sad[2] += sad2 * channel_scale[c];
                sad[3] += sad3 * channel_scale[c];
            }

            const inv_sigma = sigma_value * epfSadMul(x, y, sm_base, border_mul);
            const weights = [_]f32{
                epfWeight(sad[0], inv_sigma),
                epfWeight(sad[1], inv_sigma),
                epfWeight(sad[2], inv_sigma),
                epfWeight(sad[3], inv_sigma),
            };
            var total_weight: f32 = 1.0;
            for (weights) |w| total_weight += w;

            for (0..3) |c| {
                const plane = xyb_planes.*[c];
                var accum = plane[idx];
                accum += weights[0] * samplePlane(plane, width, height, xi, yi - 1);
                accum += weights[1] * samplePlane(plane, width, height, xi - 1, yi);
                accum += weights[2] * samplePlane(plane, width, height, xi + 1, yi);
                accum += weights[3] * samplePlane(plane, width, height, xi, yi + 1);
                out[c * plane_len + idx] = accum / total_weight;
            }
        }
    }

    for (0..3) |c| {
        @memcpy(xyb_planes.*[c], out[c * plane_len .. (c + 1) * plane_len]);
    }
}

fn applyEPF2(xyb_planes: *[3][]f32, width: usize, height: usize, vardct: *const VarDCTState.VarDCTGlobal, sigma: []const f32, allocator: std.mem.Allocator) !void {
    const plane_len = width * height;
    var out = try allocator.alloc(f32, plane_len * 3);
    defer allocator.free(out);

    const channel_scale = [_]f32{ 40.0, 5.0, 3.5 };
    const border_mul: f32 = 2.0 / 3.0;
    const sm_base: f32 = 6.5 * 1.65;

    for (0..height) |y| {
        const block_y = @min(y / kBlockDim, vardct.ysize_blocks - 1);
        for (0..width) |x| {
            const idx = y * width + x;
            const block_x = @min(x / kBlockDim, vardct.xsize_blocks - 1);
            const sigma_value = sigma[block_y * vardct.xsize_blocks + block_x];
            if (sigma_value < kMinSigma) {
                for (0..3) |c| out[c * plane_len + idx] = xyb_planes.*[c][idx];
                continue;
            }

            const xi: isize = @intCast(x);
            const yi: isize = @intCast(y);
            const inv_sigma = sigma_value * epfSadMul(x, y, sm_base, border_mul);
            const offsets = [_]struct { dx: isize, dy: isize }{
                .{ .dx = 0, .dy = -1 },
                .{ .dx = -1, .dy = 0 },
                .{ .dx = 1, .dy = 0 },
                .{ .dx = 0, .dy = 1 },
            };
            var weights: [4]f32 = undefined;

            for (offsets, 0..) |offset, i| {
                var sad: f32 = 0.0;
                for (0..3) |c| {
                    const plane = xyb_planes.*[c];
                    const center = plane[idx];
                    const neighbor = samplePlane(plane, width, height, xi + offset.dx, yi + offset.dy);
                    sad += @abs(neighbor - center) * channel_scale[c];
                }
                weights[i] = epfWeight(sad, inv_sigma);
            }

            var total_weight: f32 = 1.0;
            for (weights) |w| total_weight += w;

            for (0..3) |c| {
                const plane = xyb_planes.*[c];
                var accum = plane[idx];
                for (offsets, 0..) |offset, i| {
                    accum += weights[i] * samplePlane(plane, width, height, xi + offset.dx, yi + offset.dy);
                }
                out[c * plane_len + idx] = accum / total_weight;
            }
        }
    }

    for (0..3) |c| {
        @memcpy(xyb_planes.*[c], out[c * plane_len .. (c + 1) * plane_len]);
    }
}

fn applyEPF(xyb_planes: *[3][]f32, width: usize, height: usize, rf: FrameHeader.RestorationFilter, vardct: *const VarDCTState.VarDCTGlobal, allocator: std.mem.Allocator) !void {
    if (rf.epf_iters == 0 or width == 0 or height == 0) return;
    if (vardct.blocks == null or vardct.xsize_blocks == 0 or vardct.ysize_blocks == 0) return;

    const sigma = try allocator.alloc(f32, vardct.xsize_blocks * vardct.ysize_blocks);
    defer allocator.free(sigma);
    computeEPFSigma(vardct, sigma);

    if (rf.epf_iters >= 1) try applyEPF1(xyb_planes, width, height, vardct, sigma, allocator);
    if (rf.epf_iters >= 2) try applyEPF2(xyb_planes, width, height, vardct, sigma, allocator);
}

/// XYB to linear RGB conversion (matches libjxl XybToRgb).
/// Input XYB values are in the internal opsin space.
fn xybToRgb(x: f32, y: f32, b: f32) struct { r: f32, g: f32, b: f32 } {
    const kOpsinBias = 0.0037930732552754493;
    const kOpsinBiasCbrt = -0.15595420054924863;

    const gamma_r = x + y - kOpsinBiasCbrt;
    const gamma_g = y - x - kOpsinBiasCbrt;
    const gamma_b_val = b - kOpsinBiasCbrt;

    const mixed_r = gamma_r * gamma_r * gamma_r - kOpsinBias;
    const mixed_g = gamma_g * gamma_g * gamma_g - kOpsinBias;
    const mixed_b = gamma_b_val * gamma_b_val * gamma_b_val - kOpsinBias;

    // kDefaultInverseOpsinAbsorbanceMatrix
    const r = 11.031566901960783 * mixed_r + -9.866943921568629 * mixed_g + -0.16462299647058826 * mixed_b;
    const g = -3.254147380392157 * mixed_r + 4.418770392156863 * mixed_g + -0.16462299647058826 * mixed_b;
    const b_out = -3.6588512862745097 * mixed_r + 2.7129230470588235 * mixed_g + 1.9459282392156863 * mixed_b;

    return .{ .r = r, .g = g, .b = b_out };
}

/// sRGB transfer function (linear to encoded).
fn linearToSrgb(v: f32) f32 {
    const abs_v = @abs(v);
    const sign: f32 = if (v < 0) -1.0 else 1.0;
    if (abs_v <= 0.0031308) {
        return sign * abs_v * 12.92;
    } else {
        return sign * (1.055 * std.math.pow(f32, abs_v, 1.0 / 2.4) - 0.055);
    }
}

fn coefficientLayout(rows: *usize, columns: *usize) void {
    const r = rows.*;
    const c = columns.*;
    rows.* = if (r < c) r else c;
    columns.* = if (r < c) c else r;
}

/// Compute natural coefficient order for a strategy with given covered block sizes.
/// This matches C++ AcStrategy::ComputeNaturalCoeffOrder.
fn computeNaturalCoeffOrder(cx: usize, cy: usize, order: []u32) void {
    var rx = cx;
    var ry = cy;
    coefficientLayout(&ry, &rx); // ensures rx >= ry

    const xs = rx / ry;
    const xsm = xs - 1;
    const xss = ceilLog2Nonzero(xs);

    var cur: usize = rx * ry;

    // First half
    var i: usize = 0;
    while (i < rx * kBlockDim) : (i += 1) {
        var j: usize = 0;
        while (j <= i) : (j += 1) {
            var x = j;
            var y = i - j;
            if (i % 2 != 0) {
                const tmp = x;
                x = y;
                y = tmp;
            }
            if ((y & xsm) != 0) continue;
            y >>= @intCast(xss);
            var val: usize = undefined;
            if (x < rx and y < ry) {
                val = y * rx + x;
            } else {
                val = cur;
                cur += 1;
            }
            order[val] = @intCast(y * rx * kBlockDim + x);
        }
    }

    // Second half
    var ip: usize = rx * kBlockDim - 1;
    while (ip > 0) : (ip -= 1) {
        i = ip - 1;
        var j: usize = 0;
        while (j <= i) : (j += 1) {
            var x = rx * kBlockDim - 1 - (i - j);
            var y = rx * kBlockDim - 1 - j;
            if (i % 2 != 0) {
                const tmp = x;
                x = y;
                y = tmp;
            }
            if ((y & xsm) != 0) continue;
            y >>= @intCast(xss);
            const val = cur;
            cur += 1;
            order[val] = @intCast(y * rx * kBlockDim + x);
        }
    }
}

fn coeffOrderContext(val: u32) u32 {
    // Matches HybridUintConfig(0, 0, 0).Encode(val, ...) token selection.
    const token: u32 = if (val == 0) 0 else @as(u32, std.math.log2_int(u32, val)) + 1;
    return if (token < kPermutationContexts) token else kPermutationContexts - 1;
}

/// Decode Lehmer code to permutation.
/// Matches C++ DecodeLehmerCode.
fn decodeLehmerCode(code: []const u32, temp: []u32, n: usize, permutation: []u32) !void {
    if (n == 0) return;
    const log2n = ceilLog2Nonzero(n);
    const padded_n = @as(usize, 1) << @intCast(log2n);

    // Initialize temp with value of lowest 1-bit
    for (0..padded_n) |idx| {
        const ii: i32 = @intCast(idx + 1);
        temp[idx] = @intCast(ii & -ii);
    }

    for (0..n) |idx| {
        if (code[idx] + idx >= n) return error.InvalidLehmerCode;
        var rank: u32 = code[idx] + 1;

        var bit: usize = padded_n;
        var next: usize = 0;
        for (0..log2n + 1) |_| {
            const cand = next + bit;
            std.debug.assert(cand >= 1);
            bit >>= 1;
            if (temp[cand - 1] < rank) {
                next = cand;
                rank -= temp[cand - 1];
            }
        }

        permutation[idx] = @intCast(next);

        // Mark as used
        next += 1;
        while (next <= padded_n) : (next += next & (~next +% 1)) {
            temp[next - 1] -= 1;
        }
    }
}

/// Read a permutation from the ANS stream.
/// Matches C++ ReadPermutation.
fn readPermutation(
    skip: usize,
    size: usize,
    order: ?[]u32,
    br: *BitReader,
    reader: *AnsDecoder.ANSSymbolReader,
    context_map: []const u8,
    allocator: std.mem.Allocator,
) !void {
    var lehmer = try allocator.alloc(u32, size);
    defer allocator.free(lehmer);
    @memset(lehmer, 0);

    // temp needs to be next power of 2
    const temp_size = if (size == 0) 1 else @as(usize, 1) << @intCast(ceilLog2Nonzero(size));
    const temp = try allocator.alloc(u32, temp_size);
    defer allocator.free(temp);

    const end = reader.readHybridUint(coeffOrderContext(@intCast(size)), br, context_map) + @as(u32, @intCast(skip));
    tracePrint("  ReadPermutation: skip={d} size={d} end={d} pos={d}\n", .{ skip, size, end, br.pos });
    if (end > size) return error.InvalidPermutationSize;

    var last: u32 = 0;
    for (skip..end) |i| {
        lehmer[i] = reader.readHybridUint(coeffOrderContext(last), br, context_map);
        tracePrint("    lehmer[{d}] = {d} (last={d})\n", .{ i, lehmer[i], last });
        last = lehmer[i];
        if (lehmer[i] >= size - i) return error.InvalidLehmerCode;
    }

    if (order) |o| {
        try decodeLehmerCode(lehmer, temp, size, o);
    }
}

/// Decode coefficient orders for a single pass.
/// Matches C++ DecodeCoeffOrders.
fn decodeCoeffOrders(
    br: *BitReader,
    allocator: std.mem.Allocator,
    used_orders: u16,
    used_acs: u32,
    orders: []u32,
) !void {
    var computed: u16 = 0;

    var context_map: []u8 = &.{};
    var code: AnsDecoder.ANSCode = undefined;
    var reader: AnsDecoder.ANSSymbolReader = undefined;

    if (used_orders != 0) {
        code = try AnsDecoder.ANSCode.init(allocator);
        context_map = try allocator.alloc(u8, kPermutationContexts);
        try AnsDecoder.decodeHistograms(br, kPermutationContexts, &code, context_map, allocator, false);
        tracePrint("  Permutation histograms: lz77_enabled={} histograms={d} log_alpha_size={d}\n", .{
            code.lz77_enabled, code.histograms.len, code.log_alpha_size,
        });
        tracePrint("  Context map: ", .{});
        for (context_map) |cm| tracePrint("{d} ", .{cm});
        tracePrint("\n", .{});
        reader = try AnsDecoder.ANSSymbolReader.init(&code, br);
    }

    defer {
        if (used_orders != 0) {
            reader.deinit();
            code.deinit();
            allocator.free(context_map);
        }
    }

    // Build acs_mask from used_acs
    var acs_mask: u32 = 0;
    for (0..27) |o| {
        if ((used_acs & (@as(u32, 1) << @intCast(o))) == 0) continue;
        acs_mask |= @as(u32, 1) << @intCast(kStrategyOrder[o]);
    }

    // Allocate a large enough buffer for natural order computation.
    // The C++ ComputeNaturalCoeffOrder may write up to cx*kBlockDim*(cx*kBlockDim+1)
    // elements, which can exceed size for square blocks. Max is 32*8*257 = 65792.
    var natural_order_buf = try allocator.alloc(u32, 65792);
    defer allocator.free(natural_order_buf);

    for (0..27) |o| {
        const ord = kStrategyOrder[o];
        if ((computed & (@as(u16, 1) << @intCast(ord))) != 0) continue;
        computed |= @as(u16, 1) << @intCast(ord);

        const llf = @as(usize, kCoveredBlocksX[o]) * @as(usize, kCoveredBlocksY[o]);
        const size = kDCTBlockSize * llf;

        const used = (acs_mask & (@as(u32, 1) << @intCast(ord))) != 0;
        tracePrint("DecodeCoeffOrders: strategy={d} ord={d} used={} used_orders_bit={}\n", .{ o, ord, used, (used_orders & (@as(u16, 1) << @intCast(ord))) != 0 });

        if (used or (used_orders & (@as(u16, 1) << @intCast(ord))) != 0) {
            computeNaturalCoeffOrder(kCoveredBlocksX[o], kCoveredBlocksY[o], natural_order_buf);
        }

        if ((used_orders & (@as(u16, 1) << @intCast(ord))) == 0) {
            if (used) {
                for (0..3) |c| {
                    const offset = coeffOrderOffset(ord, c);
                    @memcpy(orders[offset..][0..size], natural_order_buf[0..size]);
                }
            }
        } else {
            for (0..3) |c| {
                tracePrint("  Decoding order for channel {d}...\n", .{c});
                if (used) {
                    const offset = coeffOrderOffset(ord, c);
                    try readPermutation(llf, size, orders[offset..], br, &reader, context_map, allocator);
                    // Remap through natural order
                    for (0..size) |k| {
                        orders[offset + k] = natural_order_buf[orders[offset + k]];
                    }
                } else {
                    try readPermutation(llf, size, null, br, &reader, context_map, allocator);
                }
            }
        }
    }

    if (used_orders != 0) {
        if (!reader.checkFinalState()) {
            return error.InvalidANSFinalState;
        }
    }
}

fn decodeACGlobal(
    br: *BitReader,
    allocator: std.mem.Allocator,
    num_passes: usize,
    vardct: *VarDCTState.VarDCTGlobal,
    num_groups: usize,
) !void {
    tracePrint("\n=== DecodeACGlobal ===\n", .{});

    // Step 1: DequantMatrices::Decode
    const dm_all_default = br.get(bool);
    tracePrint("DequantMatrices all_default={}\n", .{dm_all_default});
    // For now, we only handle all_default=true (default matrices)
    if (!dm_all_default) {
        tracePrint("Non-default DequantMatrices not implemented\n", .{});
        return error.NonDefaultDequantMatrices;
    }

    // Step 2: num_histograms
    const num_histo_bits = ceilLog2Nonzero(num_groups);
    vardct.num_histograms = 1 + br.get32(@intCast(num_histo_bits));
    tracePrint("num_histograms={d} (bits={d})\n", .{ vardct.num_histograms, num_histo_bits });

    // Step 3: Read coefficient orders and histograms per pass
    tracePrint("num_passes={d}\n", .{num_passes});

    vardct.coeff_orders = try allocator.alloc([]u32, num_passes);
    vardct.ac_codes = try allocator.alloc(AnsDecoder.ANSCode, num_passes);
    for (vardct.ac_codes) |*code| {
        code.* = try AnsDecoder.ANSCode.init(allocator);
    }
    vardct.ac_context_maps = try allocator.alloc([]u8, num_passes);
    @memset(vardct.ac_context_maps, &.{});

    // Allocate orders array for each pass
    for (0..num_passes) |i| {
        vardct.coeff_orders[i] = try allocator.alloc(u32, kCoeffOrderMaxSize);
        @memset(vardct.coeff_orders[i], 0);
    }

    const used_acs: u32 = vardct.used_acs;
    if (used_acs == 0) return error.NoACStrategiesDecoded;
    tracePrint("AC Global used_acs=0x{x}\n", .{used_acs});

    for (0..num_passes) |i| {
        // Read used_orders
        const used_orders = br.getVar32(.{ 0, 0, 0, 13 }, .{ 95, 19, 0, 0 });
        tracePrint("Pass {d}: used_orders=0x{x}\n", .{ i, used_orders });

        try decodeCoeffOrders(br, allocator, @intCast(used_orders), used_acs, vardct.coeff_orders[i]);
        tracePrint("Decoded coeff orders for pass {d}, pos={d}\n", .{ i, br.pos });

        // Decode histograms
        const num_ac_contexts = vardct.num_histograms * vardct.block_ctx_map.NumACContexts();
        tracePrint("Decoding AC histograms: {d} contexts ({d} histograms * {d} AC contexts)\n", .{
            num_ac_contexts, vardct.num_histograms, vardct.block_ctx_map.NumACContexts(),
        });

        vardct.ac_codes[i] = try AnsDecoder.ANSCode.init(allocator);
        // C++ pads context map with kZeroDensityContextLimit - kZeroDensityContextCount extra entries
        const context_map_padding = VarDCTState.BlockCtxMap.kZeroDensityContextLimit - VarDCTState.BlockCtxMap.kZeroDensityContextCount;
        vardct.ac_context_maps[i] = try allocator.alloc(u8, num_ac_contexts + context_map_padding);
        @memset(vardct.ac_context_maps[i], 0);
        try AnsDecoder.decodeHistograms(br, num_ac_contexts, &vardct.ac_codes[i], vardct.ac_context_maps[i], allocator, false);
        tracePrint("Decoded AC histograms for pass {d}: {d} histograms, log_alpha_size={d}, pos={d}\n", .{
            i, vardct.ac_codes[i].histograms.len, vardct.ac_codes[i].log_alpha_size, br.pos,
        });
    }

    tracePrint("AC Global decode complete! pos={d}\n", .{br.pos});
}

const kCoeffFreqContext = [64]u16{
    0xBAD, 0,  1,  2,  3,  4,  5,  6,  7,  8,  9,  10, 11, 12, 13, 14,
    15,    15, 16, 16, 17, 17, 18, 18, 19, 19, 20, 20, 21, 21, 22, 22,
    23,    23, 23, 23, 24, 24, 24, 24, 25, 25, 25, 25, 26, 26, 26, 26,
    27,    27, 27, 27, 28, 28, 28, 28, 29, 29, 29, 29, 30, 30, 30, 30,
};

const kCoeffNumNonzeroContext = [64]u16{
    0xBAD, 0,   31,  62,  62,  93,  93,  93,  93,  123, 123, 123, 123,
    152,   152, 152, 152, 152, 152, 152, 152, 180, 180, 180, 180, 180,
    180,   180, 180, 180, 180, 180, 180, 206, 206, 206, 206, 206, 206,
    206,   206, 206, 206, 206, 206, 206, 206, 206, 206, 206, 206, 206,
    206,   206, 206, 206, 206, 206, 206, 206, 206, 206, 206, 206,
};

fn predictFromTopAndLeft(row_top: ?[]const i32, row: []const i32, x: usize, default_val: i32) i32 {
    if (x == 0) {
        return if (row_top) |rt| rt[x] else default_val;
    }
    if (row_top == null) {
        return row[x - 1];
    }
    return @divTrunc(row_top.?[x] + row[x - 1] + 1, 2);
}

fn zeroDensityContext(nonzeros_left: usize, k: usize, covered_blocks: usize, log2_covered_blocks: usize, prev: usize) usize {
    const nz = (nonzeros_left + covered_blocks - 1) >> @intCast(log2_covered_blocks);
    const kk = k >> @intCast(log2_covered_blocks);
    std.debug.assert(kk > 0);
    std.debug.assert(kk < 64);
    std.debug.assert(nz < 64);
    const ctx = (kCoeffNumNonzeroContext[nz] + kCoeffFreqContext[kk]) * 2 + prev;
    return ctx;
}

fn decodeACVarBlock(
    ctx_offset: usize,
    log2_covered_blocks: usize,
    row_nzeros: []i32,
    row_nzeros_top: ?[]const i32,
    nzeros_stride: usize,
    c: usize,
    bx: usize,
    by: usize,
    acs_raw: u8,
    coeff_order: []const u32,
    br: *BitReader,
    decoder: *AnsDecoder.ANSSymbolReader,
    context_map: []const u8,
    quant_dc_val: u8,
    qf_val: i32,
    block_ctx_map: *const VarDCTState.BlockCtxMap,
    block: []i32,
    shift: usize,
) !void {
    const covered_blocks = @as(usize, 1) << @intCast(log2_covered_blocks);
    const size = covered_blocks * kDCTBlockSize;

    const predicted_nzeros = predictFromTopAndLeft(row_nzeros_top, row_nzeros, bx, 32);

    const ord = kStrategyOrder[acs_raw & 0x7F];
    const order = coeff_order[coeffOrderOffset(ord, c)..];

    const dc_idx = quant_dc_val;
    const qf = qf_val;
    const block_ctx = block_ctx_map.Context(dc_idx, @intCast(qf), ord, c);
    const nzero_ctx = block_ctx_map.NonZeroContext(@intCast(predicted_nzeros), block_ctx) + ctx_offset;

    const nzeros = decoder.readHybridUint(@intCast(nzero_ctx), br, context_map);
    if (nzeros > size - covered_blocks) {
        tracePrint("Invalid AC: nzeros={d} > size-covered={d} (bx={d}, by={d}, c={d}, ord={d})\n", .{ nzeros, size - covered_blocks, bx, by, c, ord });
        return error.InvalidACNzeros;
    }

    // Store nzeros for prediction
    const cb_x = kCoveredBlocksX[acs_raw & 0x7F];
    const cb_y = kCoveredBlocksY[acs_raw & 0x7F];
    for (0..cb_y) |y| {
        for (0..cb_x) |x| {
            row_nzeros[bx + x + y * nzeros_stride] = @intCast((nzeros + covered_blocks - 1) >> @intCast(log2_covered_blocks));
        }
    }

    const histo_offset = ctx_offset + block_ctx_map.ZeroDensityContextsOffset(@intCast(block_ctx));

    var prev: usize = if (nzeros > size / 16) 0 else 1;
    var remaining_nzeros: usize = nzeros;
    var decoded_count: usize = 0;
    for (covered_blocks..size) |k| {
        if (remaining_nzeros == 0) break;
        const ctx = histo_offset + zeroDensityContext(remaining_nzeros, k, covered_blocks, log2_covered_blocks, prev);
        const u_coeff = decoder.readHybridUint(@intCast(ctx), br, context_map);
        const magnitude = u_coeff >> 1;
        const coeff = if ((u_coeff & 1) == 0) @as(i32, @intCast(magnitude)) else -@as(i32, @intCast(magnitude + 1));
        const shifted_coeff = coeff << @intCast(shift);
        block[order[k]] = shifted_coeff;
        prev = if (u_coeff != 0) 1 else 0;
        remaining_nzeros -= prev;
        decoded_count += 1;
    }

    const actual_nzeros = nzeros - remaining_nzeros;
    if (remaining_nzeros != 0) {
        tracePrint("Invalid AC: remaining_nzeros={d} at end of block (bx={d}, by={d}, c={d}, ord={d}, nzeros={d}, predicted={d}, block_ctx={d}, decoded={d}/{d}, actual_nzeros={d})\n", .{remaining_nzeros, bx, by, c, ord, nzeros, predicted_nzeros, block_ctx, decoded_count, size - covered_blocks, actual_nzeros});
        return error.InvalidACNzeros;
    }
}

fn strategyLog2CoveredBlocks(raw: u8) usize {
    const lut = [_]u8{ 0, 0, 0, 0, 2, 4, 1, 1, 2, 2, 3, 3, 0, 0, 0, 0, 0, 0, 6, 5, 5, 8, 7, 7, 10, 9, 9 };
    return lut[raw & 0x7F];
}

fn strategyIsDCTBased(raw: u8) bool {
    const r = raw & 0x7F;
    return r == 0 or r == 2 or r == 3 or r == 4 or r == 5 or r == 6 or r == 7 or
        r == 8 or r == 9 or r == 10 or r == 11 or r == 12 or r == 13 or
        r == 18 or r == 19 or r == 20 or r == 21 or r == 22 or r == 23 or
        r == 24 or r == 25 or r == 26;
}

fn strategyIsSpecialNonDCT(raw: u8) bool {
    const r = raw & 0x7F;
    return r == 1 or (r >= 14 and r <= 17);
}

fn strategyUsesSpecialTransform(raw: u8) bool {
    const r = raw & 0x7F;
    return r == 1 or r == 2 or r == 3 or r == 12 or r == 13 or (r >= 14 and r <= 17);
}

const k4x4AFVBasis = [16][16]f32{
    .{ 0.25, 0.25, 0.25, 0.25, 0.25, 0.25, 0.25, 0.25, 0.25, 0.25, 0.25, 0.25, 0.25, 0.25, 0.25, 0.25 },
    .{ 0.876902929799142, 0.2206518106944235, -0.10140050393753763, -0.1014005039375375, 0.2206518106944236, -0.10140050393753777, -0.10140050393753772, -0.10140050393753763, -0.10140050393753758, -0.10140050393753769, -0.1014005039375375, -0.10140050393753768, -0.10140050393753768, -0.10140050393753759, -0.10140050393753763, -0.10140050393753741 },
    .{ 0.0, 0.0, 0.40670075830260755, 0.44444816619734445, 0.0, 0.0, 0.19574399372042936, 0.2929100136981264, -0.40670075830260716, -0.19574399372042872, 0.0, 0.11379074460448091, -0.44444816619734384, -0.29291001369812636, -0.1137907446044814, 0.0 },
    .{ 0.0, 0.0, -0.21255748058288748, 0.3085497062849767, 0.0, 0.4706702258572536, -0.1621205195722993, 0.0, -0.21255748058287047, -0.16212051957228327, -0.47067022585725277, -0.1464291867126764, 0.3085497062849487, 0.0, -0.14642918671266536, 0.4251149611657548 },
    .{ 0.0, -0.7071067811865474, 0.0, 0.0, 0.7071067811865476, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0 },
    .{ -0.4105377591765233, 0.6235485373547691, -0.06435071657946274, -0.06435071657946266, 0.6235485373547694, -0.06435071657946284, -0.0643507165794628, -0.06435071657946274, -0.06435071657946272, -0.06435071657946279, -0.06435071657946266, -0.06435071657946277, -0.06435071657946277, -0.06435071657946273, -0.06435071657946274, -0.0643507165794626 },
    .{ 0.0, 0.0, -0.4517556589999482, 0.15854503551840063, 0.0, -0.04038515160822202, 0.0074182263792423875, 0.39351034269210167, -0.45175565899994635, 0.007418226379244351, 0.1107416575309343, 0.08298163094882051, 0.15854503551839705, 0.3935103426921022, 0.0829816309488214, -0.45175565899994796 },
    .{ 0.0, 0.0, -0.304684750724869, 0.5112616136591823, 0.0, 0.0, -0.290480129728998, -0.06578701549142804, 0.304684750724884, 0.2904801297290076, 0.0, -0.23889773523344604, -0.5112616136592012, 0.06578701549142545, 0.23889773523345467, 0.0 },
    .{ 0.0, 0.0, 0.3017929516615495, 0.25792362796341184, 0.0, 0.16272340142866204, 0.09520022653475037, 0.0, 0.3017929516615503, 0.09520022653475055, -0.16272340142866173, -0.35312385449816297, 0.25792362796341295, 0.0, -0.3531238544981624, -0.6035859033230976 },
    .{ 0.0, 0.0, 0.40824829046386274, 0.0, 0.0, 0.0, 0.0, -0.4082482904638628, -0.4082482904638635, 0.0, 0.0, -0.40824829046386296, 0.0, 0.4082482904638634, 0.408248290463863, 0.0 },
    .{ 0.0, 0.0, 0.1747866975480809, 0.0812611176717539, 0.0, 0.0, -0.3675398009862027, -0.307882213957909, -0.17478669754808135, 0.3675398009862011, 0.0, 0.4826689115059883, -0.08126111767175039, 0.30788221395790305, -0.48266891150598584, 0.0 },
    .{ 0.0, 0.0, -0.21105601049335784, 0.18567180916109802, 0.0, 0.0, 0.49215859013738733, -0.38525013709251915, 0.21105601049335806, -0.49215859013738905, 0.0, 0.17419412659916217, -0.18567180916109904, 0.3852501370925211, -0.1741941265991621, 0.0 },
    .{ 0.0, 0.0, -0.14266084808807264, -0.3416446842253372, 0.0, 0.7367497537172237, 0.24627107722075148, -0.08574019035519306, -0.14266084808807344, 0.24627107722075137, 0.14883399227113567, -0.04768680350229251, -0.3416446842253373, -0.08574019035519267, -0.047686803502292804, -0.14266084808807242 },
    .{ 0.0, 0.0, -0.13813540350758585, 0.3302282550303788, 0.0, 0.08755115000587084, -0.07946706605909573, -0.4613374887461511, -0.13813540350758294, -0.07946706605910261, 0.49724647109535086, 0.12538059448563663, 0.3302282550303805, -0.4613374887461554, 0.12538059448564315, -0.13813540350758452 },
    .{ 0.0, 0.0, -0.17437602599651067, 0.0702790691196284, 0.0, -0.2921026642334881, 0.3623817333531167, 0.0, -0.1743760259965108, 0.36238173335311646, 0.29210266423348785, -0.4326608024727445, 0.07027906911962818, 0.0, -0.4326608024727457, 0.34875205199302267 },
    .{ 0.0, 0.0, 0.11354987314994337, -0.07417504595810355, 0.0, 0.19402893032594343, -0.435190496523228, 0.21918684838857466, 0.11354987314994257, -0.4351904965232251, 0.5550443808910661, -0.25468277124066463, -0.07417504595810233, 0.2191868483885728, -0.25468277124066413, 0.1135498731499429 },
};

fn identityTransformToPixels(coefficients: []const f32, pixels: []f32, pixels_stride: usize) void {
    const block00 = coefficients[0];
    const block01 = coefficients[1];
    const block10 = coefficients[8];
    const block11 = coefficients[9];
    const dcs = [4]f32{
        block00 + block01 + block10 + block11,
        block00 + block01 - block10 - block11,
        block00 - block01 + block10 - block11,
        block00 - block01 - block10 + block11,
    };

    for (0..2) |y| {
        for (0..2) |x| {
            const block_dc = dcs[y * 2 + x];
            var residual_sum: f32 = 0.0;
            for (0..4) |iy| {
                for (0..4) |ix| {
                    if (ix == 0 and iy == 0) continue;
                    residual_sum += coefficients[(y + iy * 2) * 8 + x + ix * 2];
                }
            }
            const center_idx = (4 * y + 1) * pixels_stride + 4 * x + 1;
            pixels[center_idx] = block_dc - residual_sum * (1.0 / 16.0);
            for (0..4) |iy| {
                for (0..4) |ix| {
                    if (ix == 1 and iy == 1) continue;
                    pixels[(y * 4 + iy) * pixels_stride + x * 4 + ix] = coefficients[(y + iy * 2) * 8 + x + ix * 2] + pixels[center_idx];
                }
            }
            pixels[y * 4 * pixels_stride + x * 4] = coefficients[(y + 2) * 8 + x + 2] + pixels[center_idx];
        }
    }
}

fn afvIDCT4x4(coeffs: []const f32, pixels: []f32) void {
    for (0..16) |i| {
        var pixel: f32 = 0.0;
        for (0..16) |j| pixel += coeffs[j] * k4x4AFVBasis[j][i];
        pixels[i] = pixel;
    }
}

fn copySmallBlock(src: []const f32, src_w: usize, src_h: usize, dst: []f32, dst_stride: usize, dst_x: usize, dst_y: usize) void {
    for (0..src_h) |y| {
        for (0..src_w) |x| {
            dst[(dst_y + y) * dst_stride + dst_x + x] = src[y * src_w + x];
        }
    }
}

fn idct2TopBlock(comptime s: usize, block: []const f32, stride_out: usize, out: []f32) void {
    comptime {
        std.debug.assert(kBlockDim % s == 0);
        std.debug.assert(s % 2 == 0);
    }
    var temp: [kDCTBlockSize]f32 = undefined;
    @memset(temp[0..], 0.0);
    const num_2x2 = s / 2;
    for (0..num_2x2) |y| {
        for (0..num_2x2) |x| {
            const c00 = block[y * kBlockDim + x];
            const c01 = block[y * kBlockDim + num_2x2 + x];
            const c10 = block[(y + num_2x2) * kBlockDim + x];
            const c11 = block[(y + num_2x2) * kBlockDim + num_2x2 + x];
            temp[y * 2 * kBlockDim + x * 2] = c00 + c01 + c10 + c11;
            temp[y * 2 * kBlockDim + x * 2 + 1] = c00 + c01 - c10 - c11;
            temp[(y * 2 + 1) * kBlockDim + x * 2] = c00 - c01 + c10 - c11;
            temp[(y * 2 + 1) * kBlockDim + x * 2 + 1] = c00 - c01 - c10 + c11;
        }
    }
    for (0..s) |y| {
        for (0..s) |x| out[y * stride_out + x] = temp[y * kBlockDim + x];
    }
}

fn dct2x2TransformToPixels(coefficients: []const f32, pixels: []f32, pixels_stride: usize) void {
    var coeffs: [kDCTBlockSize]f32 = undefined;
    @memcpy(coeffs[0..], coefficients[0..kDCTBlockSize]);
    idct2TopBlock(2, coeffs[0..], kBlockDim, coeffs[0..]);
    idct2TopBlock(4, coeffs[0..], kBlockDim, coeffs[0..]);
    idct2TopBlock(8, coeffs[0..], kBlockDim, coeffs[0..]);
    copySmallBlock(coeffs[0..], 8, 8, pixels, pixels_stride, 0, 0);
}

fn dct4x4TransformToPixels(coefficients: []const f32, pixels: []f32, pixels_stride: usize, scratch: []f32) void {
    const block00 = coefficients[0];
    const block01 = coefficients[1];
    const block10 = coefficients[8];
    const block11 = coefficients[9];
    const dcs = [4]f32{
        block00 + block01 + block10 + block11,
        block00 + block01 - block10 - block11,
        block00 - block01 + block10 - block11,
        block00 - block01 - block10 + block11,
    };

    for (0..2) |y| {
        for (0..2) |x| {
            var block: [16]f32 = undefined;
            @memset(block[0..], 0.0);
            block[0] = dcs[y * 2 + x];
            for (0..4) |iy| {
                for (0..4) |ix| {
                    if (ix == 0 and iy == 0) continue;
                    block[iy * 4 + ix] = coefficients[(y + iy * 2) * 8 + x + ix * 2];
                }
            }
            var transformed: [16]f32 = undefined;
            DCT.jxlScaledIDCTScratch(4, 4, block[0..], transformed[0..], scratch);
            copySmallBlock(transformed[0..], 4, 4, pixels, pixels_stride, x * 4, y * 4);
        }
    }
}

fn dct8x4TransformToPixels(coefficients: []const f32, pixels: []f32, pixels_stride: usize, scratch: []f32) void {
    const block0 = coefficients[0];
    const block1 = coefficients[8];
    const dcs = [2]f32{ block0 + block1, block0 - block1 };
    for (0..2) |x| {
        var block: [32]f32 = undefined;
        @memset(block[0..], 0.0);
        block[0] = dcs[x];
        for (0..4) |iy| {
            for (0..8) |ix| {
                if (ix == 0 and iy == 0) continue;
                block[iy * 8 + ix] = coefficients[(x + iy * 2) * 8 + ix];
            }
        }
        var transformed: [32]f32 = undefined;
        DCT.jxlScaledIDCTScratch(8, 4, block[0..], transformed[0..], scratch);
        copySmallBlock(transformed[0..], 4, 8, pixels, pixels_stride, x * 4, 0);
    }
}

fn dct4x8TransformToPixels(coefficients: []const f32, pixels: []f32, pixels_stride: usize, scratch: []f32) void {
    const block0 = coefficients[0];
    const block1 = coefficients[8];
    const dcs = [2]f32{ block0 + block1, block0 - block1 };
    for (0..2) |y| {
        var block: [32]f32 = undefined;
        @memset(block[0..], 0.0);
        block[0] = dcs[y];
        for (0..4) |iy| {
            for (0..8) |ix| {
                if (ix == 0 and iy == 0) continue;
                block[iy * 8 + ix] = coefficients[(y + iy * 2) * 8 + ix];
            }
        }
        var transformed: [32]f32 = undefined;
        DCT.jxlScaledIDCTScratch(4, 8, block[0..], transformed[0..], scratch);
        copySmallBlock(transformed[0..], 8, 4, pixels, pixels_stride, 0, y * 4);
    }
}

fn afvTransformToPixels(kind: u8, coefficients: []const f32, pixels: []f32, pixels_stride: usize, scratch: []f32) void {
    const afv_x: usize = kind & 1;
    const afv_y: usize = kind / 2;
    const block00 = coefficients[0];
    const block01 = coefficients[1];
    const block10 = coefficients[8];
    const dcs = [3]f32{
        (block00 + block10 + block01) * 4.0,
        block00 + block10 - block01,
        block00 - block10,
    };

    var coeff16: [16]f32 = undefined;
    @memset(coeff16[0..], 0.0);
    coeff16[0] = dcs[0];
    for (0..4) |iy| {
        for (0..4) |ix| {
            if (ix == 0 and iy == 0) continue;
            coeff16[iy * 4 + ix] = coefficients[iy * 2 * 8 + ix * 2];
        }
    }
    var afv_block: [16]f32 = undefined;
    afvIDCT4x4(coeff16[0..], afv_block[0..]);
    for (0..4) |iy| {
        for (0..4) |ix| {
            const src_y = if (afv_y == 1) 3 - iy else iy;
            const src_x = if (afv_x == 1) 3 - ix else ix;
            pixels[(iy + afv_y * 4) * pixels_stride + afv_x * 4 + ix] = afv_block[src_y * 4 + src_x];
        }
    }

    var block44: [16]f32 = undefined;
    @memset(block44[0..], 0.0);
    block44[0] = dcs[1];
    for (0..4) |iy| {
        for (0..4) |ix| {
            if (ix == 0 and iy == 0) continue;
            block44[iy * 4 + ix] = coefficients[iy * 2 * 8 + ix * 2 + 1];
        }
    }
    var pixels44: [16]f32 = undefined;
    DCT.jxlScaledIDCTScratch(4, 4, block44[0..], pixels44[0..], scratch);
    copySmallBlock(pixels44[0..], 4, 4, pixels, pixels_stride, if (afv_x == 1) 0 else 4, afv_y * 4);

    var block48: [32]f32 = undefined;
    @memset(block48[0..], 0.0);
    block48[0] = dcs[2];
    for (0..4) |iy| {
        for (0..8) |ix| {
            if (ix == 0 and iy == 0) continue;
            block48[iy * 8 + ix] = coefficients[(1 + iy * 2) * 8 + ix];
        }
    }
    var pixels48: [32]f32 = undefined;
    DCT.jxlScaledIDCTScratch(4, 8, block48[0..], pixels48[0..], scratch);
    copySmallBlock(pixels48[0..], 8, 4, pixels, pixels_stride, 0, if (afv_y == 1) 0 else 4);
}

fn transformSpecialToPixels(strategy: u8, coefficients: []const f32, pixels: []f32, pixels_stride: usize, scratch: []f32) void {
    switch (strategy & 0x7F) {
        1 => identityTransformToPixels(coefficients, pixels, pixels_stride),
        2 => dct2x2TransformToPixels(coefficients, pixels, pixels_stride),
        3 => dct4x4TransformToPixels(coefficients, pixels, pixels_stride, scratch),
        12 => dct4x8TransformToPixels(coefficients, pixels, pixels_stride, scratch),
        13 => dct8x4TransformToPixels(coefficients, pixels, pixels_stride, scratch),
        14...17 => |raw| afvTransformToPixels(raw - 14, coefficients, pixels, pixels_stride, scratch),
        else => unreachable,
    }
}

fn strategyBlockSize(raw: u8) struct { w: usize, h: usize } {
    const r = raw & 0x7F;
    return .{ .w = kCoveredBlocksX[r], .h = kCoveredBlocksY[r] };
}

fn groupBlockRect(dim: FrameDimensions, group_id: usize) struct { x0: usize, y0: usize, xsize: usize, ysize: usize } {
    const blocks_per_group = dim.group_dim / kBlockDim;
    const gx = group_id % dim.xsize_groups;
    const gy = group_id / dim.xsize_groups;
    const x0 = gx * blocks_per_group;
    const y0 = gy * blocks_per_group;
    const xsize = @min(blocks_per_group, dim.xsize_blocks - x0);
    const ysize = @min(blocks_per_group, dim.ysize_blocks - y0);
    return .{ .x0 = x0, .y0 = y0, .xsize = xsize, .ysize = ysize };
}

/// Consume AC group data (VarDCT coefficients + modular extra channels).
fn consumeACGroup(
    group_data: []const u8,
    vardct: *const VarDCTState.VarDCTGlobal,
    pass: usize,
    group_id: usize,
    dim: FrameDimensions,
    frame: *const FrameHeader,
    xyb_planes: *[3][]f32,
    out_pixels: []u8,
    global_state: *const GlobalModularState,
    num_extra: usize,
    ac_profile: ?*ACGroupProfile,
    allocator: std.mem.Allocator,
) !void {
    tracePrint("\n=== ConsumeACGroup (pass={d}, group_id={d}) ===\n", .{ pass, group_id });
    tracePrint("Group data size: {d}\n", .{group_data.len});

    const setup_start = beginACProfile(ac_profile);
    var br = BitReader.init(group_data, 0);

    if (pass >= vardct.ac_codes.len) {
        tracePrint("Pass {d} out of range\n", .{pass});
        return;
    }

    // Read histogram selector
    const histo_selector_bits = if (vardct.num_histograms > 1) ceilLog2Nonzero(vardct.num_histograms) else 0;
    const cur_histogram = if (histo_selector_bits > 0) br.get32(@intCast(histo_selector_bits)) else 0;
    if (cur_histogram >= vardct.num_histograms) {
        return error.InvalidHistogramSelector;
    }
    const ctx_offset = cur_histogram * vardct.block_ctx_map.NumACContexts();
    tracePrint("Histogram selector: {d} / {d}, ctx_offset={d}\n", .{ cur_histogram, vardct.num_histograms, ctx_offset });

    var decoder = try AnsDecoder.ANSSymbolReader.init(&vardct.ac_codes[pass], &br);
    defer decoder.deinit();

    const context_map = vardct.ac_context_maps[pass];
    const coeff_orders = vardct.coeff_orders[pass];
    const shift = if (frame.passes) |p| (if (p.shift) |s| s[pass] else 0) else 0;

    const grect = groupBlockRect(dim, group_id);
    tracePrint("Group rect: blocks ({d},{d}) size {d}x{d}\n", .{ grect.x0, grect.y0, grect.xsize, grect.ysize });

    const block_grid = vardct.blocks.?;

    // Allocate num_nzeros arrays for this group
    const nzeros_w = grect.xsize;
    const nzeros_h = grect.ysize;
    var num_nzeros = try allocator.alloc([]i32, 3);
    defer {
        for (num_nzeros) |row| allocator.free(row);
        allocator.free(num_nzeros);
    }
    for (0..3) |c| {
        num_nzeros[c] = try allocator.alloc(i32, nzeros_w * nzeros_h);
        @memset(num_nzeros[c], 0);
    }

    // Scratch buffers for transforms
    const max_coeffs = 32 * 32 * kDCTBlockSize;
    var scratch_coeffs = try allocator.alloc(i32, max_coeffs * 3);
    defer allocator.free(scratch_coeffs);
    const max_pixels = 256 * 256;
    var scratch_idct = try allocator.alloc(f32, max_pixels * 3);
    defer allocator.free(scratch_idct);
    var scratch_tmp = try allocator.alloc(f32, max_coeffs * 3);
    defer allocator.free(scratch_tmp);
    const scratch_work = try allocator.alloc(f32, DCT.jxlScaledIDCTScratchLen(256, 256));
    defer allocator.free(scratch_work);
    endACProfile(ac_profile, .setup, setup_start);

    const inv_global_scale = 65536.0 / @as(f32, @floatFromInt(vardct.quantizer.global_scale));
    const x_dm_multiplier = std.math.pow(f32, 0.8, @as(f32, @floatFromInt(frame.x_qm_scale)) - 2.0);
    const b_dm_multiplier = std.math.pow(f32, 0.8, @as(f32, @floatFromInt(frame.b_qm_scale)) - 2.0);
    const biases = [4]f32{ 0.94534993, 0.9299455, 0.9500649, 0.145 };
    const color_factor = 84.0;

    const map_w = vardct.color_correlation.map_w;
    const map_h = vardct.color_correlation.map_h;

    for (0..grect.ysize) |by| {
        const abs_y = grect.y0 + by;
        for (0..grect.xsize) |bx| {
            const abs_x = grect.x0 + bx;
            const block_idx = abs_y * dim.xsize_blocks + abs_x;
            const acs_raw = block_grid.ac_strategy[block_idx];
            if (acs_raw == VarDCTState.BlockGrid.invalid_ac_strategy) {
                tracePrint("WARNING: skipping unassigned AC strategy at block ({d},{d})\n", .{ abs_x, abs_y });
                continue;
            }
            const is_first = (acs_raw & 0x80) == 0;
            if (!is_first) continue;

            const raw_strategy = acs_raw & 0x7F;
            const log2_covered = strategyLog2CoveredBlocks(raw_strategy);
            const covered_blocks = @as(usize, 1) << @intCast(log2_covered);
            const size = covered_blocks * kDCTBlockSize;
            const bs = strategyBlockSize(raw_strategy);

            const entropy_start = beginACProfile(ac_profile);
            // Decode coefficients for each channel
            for ([_]usize{ 1, 0, 2 }) |c| {
                const row_nzeros = num_nzeros[c][by * nzeros_w ..];
                const row_nzeros_top = if (by > 0) num_nzeros[c][(by - 1) * nzeros_w .. by * nzeros_w] else null;
                const quant_dc_val = block_grid.quant_dc[block_idx];
                const qf_val = block_grid.raw_quant[block_idx];

                const block = scratch_coeffs[c * size .. (c + 1) * size];
                @memset(block, 0);

                try decodeACVarBlock(
                    ctx_offset,
                    log2_covered,
                    row_nzeros,
                    row_nzeros_top,
                    nzeros_w,
                    c,
                    bx,
                    by,
                    raw_strategy,
                    coeff_orders,
                    &br,
                    &decoder,
                    context_map,
                    quant_dc_val,
                    qf_val,
                    &vardct.block_ctx_map,
                    block,
                    shift,
                );
            }
            endACProfile(ac_profile, .entropy, entropy_start);

            if (strategyIsDCTBased(raw_strategy) or strategyIsSpecialNonDCT(raw_strategy)) {
                const dequant_start = beginACProfile(ac_profile);
                const pixel_w = bs.w * kBlockDim;
                const pixel_h = bs.h * kBlockDim;
                const pixel_size = pixel_w * pixel_h;
                const out_w = dim.xsize;
                const out_h = dim.ysize;
                const pixel_x0 = abs_x * kBlockDim;
                const pixel_y0 = abs_y * kBlockDim;

                const quant = block_grid.raw_quant[block_idx];
                const quant_f = @as(f32, @floatFromInt(quant));
                const scaled_dequant_s = inv_global_scale / quant_f;
                const scaled_dequant_x = scaled_dequant_s * x_dm_multiplier;
                const scaled_dequant_y = scaled_dequant_s;
                const scaled_dequant_b = scaled_dequant_s * b_dm_multiplier;

                // Get dequant matrices
                const dm_x = dequantMatrixForStrategy(raw_strategy, 0);
                const dm_y = dequantMatrixForStrategy(raw_strategy, 1);
                const dm_b = dequantMatrixForStrategy(raw_strategy, 2);

                // Color correlation multipliers
                var x_cc_mul: f32 = vardct.color_correlation.base_correlation_x;
                var b_cc_mul: f32 = vardct.color_correlation.base_correlation_b;
                const kColorTileDimInBlocks = 8;
                if (vardct.color_correlation.ytox_map.len > 0 and map_w > 0 and map_h > 0) {
                    const map_x = @min(abs_x / kColorTileDimInBlocks, map_w - 1);
                    const map_y = @min(abs_y / kColorTileDimInBlocks, map_h - 1);
                    const map_idx = map_y * map_w + map_x;
                    x_cc_mul += @as(f32, @floatFromInt(vardct.color_correlation.ytox_map[map_idx])) / color_factor;
                }
                if (vardct.color_correlation.ytob_map.len > 0 and map_w > 0 and map_h > 0) {
                    const map_x = @min(abs_x / kColorTileDimInBlocks, map_w - 1);
                    const map_y = @min(abs_y / kColorTileDimInBlocks, map_h - 1);
                    const map_idx = map_y * map_w + map_x;
                    b_cc_mul += @as(f32, @floatFromInt(vardct.color_correlation.ytob_map[map_idx])) / color_factor;
                }

                // Dequantize and apply color correlation for each channel
                for (0..size) |k| {
                    const qx = @as(f32, @floatFromInt(scratch_coeffs[0 * size + k]));
                    const qy = @as(f32, @floatFromInt(scratch_coeffs[1 * size + k]));
                    const qb = @as(f32, @floatFromInt(scratch_coeffs[2 * size + k]));

                    const biased_x = adjustQuantBias(qx, 0, biases);
                    const biased_y = adjustQuantBias(qy, 1, biases);
                    const biased_b = adjustQuantBias(qb, 2, biases);

                    const dmx = if (k < dm_x.len) dm_x[k] else 1.0;
                    const dmy = if (k < dm_y.len) dm_y[k] else 1.0;
                    const dmb = if (k < dm_b.len) dm_b[k] else 1.0;

                    const dequant_y = biased_y * dmy * scaled_dequant_y;
                    const dequant_x_cc = biased_x * dmx * scaled_dequant_x;
                    const dequant_b_cc = biased_b * dmb * scaled_dequant_b;

                    scratch_tmp[0 * size + k] = dequant_x_cc + x_cc_mul * dequant_y;
                    scratch_tmp[1 * size + k] = dequant_y;
                    scratch_tmp[2 * size + k] = dequant_b_cc + b_cc_mul * dequant_y;
                }

                // Inject DC values into low-frequency coefficients.
                const dc_stride = dim.xsize_blocks;
                for (0..3) |c| {
                    const llf = scratch_tmp[c * size .. (c + 1) * size];
                    lowestFrequenciesFromDC(raw_strategy, block_grid.dc[c][block_idx..], dc_stride, llf);
                }
                endACProfile(ac_profile, .dequant, dequant_start);

                const idct_start = beginACProfile(ac_profile);
                for (0..3) |c| {
                    const idct_block = scratch_tmp[c * size .. (c + 1) * size];
                    const pixels = scratch_idct[c * pixel_size .. (c + 1) * pixel_size];
                    if (strategyIsDCTBased(raw_strategy) and !strategyUsesSpecialTransform(raw_strategy)) {
                        DCT.jxlScaledIDCTScratch(pixel_h, pixel_w, idct_block, pixels, scratch_work);
                    } else {
                        transformSpecialToPixels(raw_strategy, idct_block, pixels, pixel_w, scratch_work);
                    }
                }
                endACProfile(ac_profile, .idct, idct_start);

                const write_start = beginACProfile(ac_profile);
                // Write reconstructed XYB samples to intermediate planes
                for (0..pixel_h) |py| {
                    for (0..pixel_w) |px| {
                        const out_x = pixel_x0 + px;
                        const out_y = pixel_y0 + py;
                        if (out_x >= out_w or out_y >= out_h) continue;
                        const dst_idx = out_y * out_w + out_x;

                        xyb_planes.*[0][dst_idx] = scratch_idct[0 * pixel_size + py * pixel_w + px];
                        xyb_planes.*[1][dst_idx] = scratch_idct[1 * pixel_size + py * pixel_w + px];
                        xyb_planes.*[2][dst_idx] = scratch_idct[2 * pixel_size + py * pixel_w + px];
                    }
                }
                endACProfile(ac_profile, .write_planes, write_start);
            } else {
                // Unsupported non-DCT strategy: leave as zero (black) in XYB planes
                // until the strategy is implemented.
            }
        }
    }

    // Check ANS final state for VarDCT
    if (!decoder.checkFinalState()) {
        tracePrint("WARNING: AC group ANS final state mismatch! state=0x{x}\n", .{decoder.state});
    } else {
        tracePrint("AC group ANS final state OK\n", .{});
    }

    // Debug: dump non-DCT strategies in this group
    for (0..grect.ysize) |by| {
        const abs_y = grect.y0 + by;
        for (0..grect.xsize) |bx| {
            const abs_x = grect.x0 + bx;
            const block_idx = abs_y * dim.xsize_blocks + abs_x;
            const acs_raw = block_grid.ac_strategy[block_idx];
            const raw = acs_raw & 0x7F;
            if (!strategyIsDCTBased(raw) and !strategyIsSpecialNonDCT(raw) and raw != 0x7F) {
                tracePrint("Unsupported strategy at ({d},{d}): raw={d}\n", .{abs_x, abs_y, raw});
            }
        }
    }

    tracePrint("AC group VarDCT consumed, pos={d}\n", .{br.pos});

    // Decode modular AC for extra channels (alpha, etc.)
    if (num_extra > 0 and global_state.code.histograms.len > 0) {
        const modular_start = beginACProfile(ac_profile);
        tracePrint("Decoding modular AC for {d} extra channels...\n", .{num_extra});

        const grect_px = groupBlockRect(dim, group_id);
        const rect_w = grect_px.xsize * kBlockDim;
        const rect_h = grect_px.ysize * kBlockDim;

        var channel_sizes = try allocator.alloc(ChannelSize, num_extra);
        defer allocator.free(channel_sizes);
        for (0..num_extra) |ec| {
            const upsampling = if (frame.ec_upsampling) |eu| eu[ec] else 1;
            channel_sizes[ec] = .{
                .w = @intCast(@max(1, rect_w / upsampling)),
                .h = @intCast(@max(1, rect_h / upsampling)),
                .hshift = 0,
                .vshift = 0,
            };
        }

        const modular_ac_stream_id = 1 + 3 * dim.num_dc_groups + kNumQuantTables + pass * dim.num_groups + group_id;
        var mod_image = decodeModularSubstream(&br, global_state, channel_sizes, modular_ac_stream_id, ac_profile, allocator) catch |err| {
            tracePrint("Modular AC decode failed for group {d}: {s}\n", .{ group_id, @errorName(err) });
            // If modular AC fails, leave alpha as 0 (already set by @memset in main)
            endACProfile(ac_profile, .modular_extra, modular_start);
            return;
        };
        defer mod_image.deinit(allocator);

        // Copy extra channels to output
        const copy_start = beginACProfile(ac_profile);
        for (0..num_extra) |ec| {
            const upsampling = if (frame.ec_upsampling) |eu| eu[ec] else 1;
            const ch = mod_image.channels.items[ec];
            if (ch.pixels) |src| {
                for (0..ch.h) |y| {
                    for (0..ch.w) |x| {
                        const out_x = grect_px.x0 * kBlockDim + x * upsampling;
                        const out_y = grect_px.y0 * kBlockDim + y * upsampling;
                        if (out_x >= dim.xsize or out_y >= dim.ysize) continue;
                        const dst_idx = (out_y * dim.xsize + out_x) * 4 + 3 + ec;
                        if (dst_idx >= out_pixels.len) continue;
                        const val = src[y * ch.w + x];
                        out_pixels[dst_idx] = @intFromFloat(@max(0.0, @min(255.0, @as(f32, @floatFromInt(val)))));
                    }
                }
            }
        }
        endACProfile(ac_profile, .modular_copy, copy_start);
        endACProfile(ac_profile, .modular_extra, modular_start);
    }
}

fn adjustQuantBias(q: f32, c: usize, biases: [4]f32) f32 {
    if (q == 0.0) return 0.0;
    const abs_q = @abs(q);
    if (abs_q <= 1.0) return q * biases[c];
    return q - biases[3] / q;
}
