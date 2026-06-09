const std = @import("std");

const BitReader = @import("BitReader.zig").BitReader;
const ImageHeader = @import("ImageHeader.zig").ImageHeader;
const Reader = @import("BundleReader.zig");

const BundleReader = Reader.BundleReader;
const some = Reader.some;
const neq = Reader.neq;
const If = Reader.If;
const Repeat = Reader.Repeat;

const getName = @import("ImageHeader.zig").getName;
const Extensions = @import("ImageHeader.zig").Extensions;

/// F.2
pub const FrameHeader = struct { //
    frame_type: FrameType = .regular_frame,
    encoding: Encoding = .varDCT,
    flags: Flags = .{},
    do_YCbCr: bool = false,
    jpeg_upsampling: ?[3]u2 = null,
    upsampling: u8 = 1,
    ec_upsampling: ?[]u8 = null,
    group_size_shift: u8 = 1,
    x_qm_scale: u8 = 2,
    b_qm_scale: u8 = 2,
    passes: ?Passes = null,
    lf_level: u8 = 0,
    have_crop: bool = false,
    ux0: u32 = 0, // TODO: i32
    uy0: u32 = 0, // TODO: i32
    width: u32 = 0,
    height: u32 = 0,
    blending_info: ?BlendingInfo = null,
    ec_blending_info: ?[]BlendingInfo = null,
    duration: u32 = 0,
    timecode: u32 = 0,
    is_last: bool = true, // TODO: or false?
    save_as_reference: u8 = 0,
    save_before_ct: bool = false,
    name: ?[]const u8 = null,
    restoration_filter: ?RestorationFilter = null,
    extensions: ?Extensions = null,

    full_frame: bool = true,

    pub fn init(br: *BitReader, allocator: std.mem.Allocator, image: *ImageHeader) !FrameHeader {
        var flags: struct { all_default: bool = false } = .{};

        var r = BundleReader(FrameHeader, @TypeOf(flags)).init(br, null, &flags);

        var frame = try r.get(.{
            .{.all_default},
            .{ If(.all_default, false), .frame_type },
            .{ If(.all_default, false), .encoding },
        });

        if (!flags.all_default) {
            // frame.frame_type = br.get(FrameType);
            // frame.encoding = br.get(Encoding);
            frame.flags = @bitCast(@as(u8, @intCast(br.getVar64())));
            if (!image.metadata.xyb_encoded) frame.do_YCbCr = br.get(bool);

            const num_extra = image.metadata.num_extra;

            if (!frame.flags.useLFFrame) {
                if (frame.do_YCbCr) {
                    var jpeg_upsampling: [3]u2 = undefined;

                    for (0..3) |n| jpeg_upsampling[n] = br.get(u2);
                    frame.jpeg_upsampling = jpeg_upsampling;
                }
                frame.upsampling = ([_]u8{ 1, 2, 4, 8 })[br.get(u2)];

                if (num_extra > 0) {
                    var ec_upsampling = try allocator.alloc(u8, num_extra);

                    for (0..num_extra) |n| {
                        ec_upsampling[n] = ([_]u8{ 1, 2, 4, 8 })[br.get(u2)];
                    }
                    frame.ec_upsampling = ec_upsampling;
                }
            }

            if (frame.encoding == .modular) {
                frame.group_size_shift = br.get(u2);
            }

            if (image.metadata.xyb_encoded and frame.encoding == .varDCT) {
                frame.x_qm_scale = br.get(u3);
                frame.b_qm_scale = br.get(u3);
            }

            frame.passes = .init(br);

            if (frame.frame_type == .LF_frame) {
                frame.lf_level = br.get(u2) + 1;
            } else {
                frame.have_crop = br.get(bool);

                if (frame.have_crop) {
                    if (frame.frame_type != .reference_only) {
                        // TODO: unpack signed
                        frame.ux0 = @bitCast(br.getVar32(.{ 8, 11, 14, 30 }, .{ 0, 256, 2304, 18688 }));
                        frame.uy0 = @bitCast(br.getVar32(.{ 8, 11, 14, 30 }, .{ 0, 256, 2304, 18688 }));
                    }

                    frame.width = br.getVar32(.{ 8, 11, 14, 30 }, .{ 0, 256, 2304, 18688 });
                    frame.height = br.getVar32(.{ 8, 11, 14, 30 }, .{ 0, 256, 2304, 18688 });
                }
            }

            frame.full_frame = !frame.have_crop or ( //
                frame.ux0 <= 0 and //
                frame.uy0 <= 0 and //
                frame.ux0 + frame.width >= image.size.width and //
                frame.uy0 + frame.height >= image.size.height //
            );

            const normal_frame = frame.frame_type == .regular_frame or frame.frame_type == .skip_progressive;

            if (normal_frame) {
                frame.blending_info = .init(br, image, &frame);

                var ec_blending_info = try allocator.alloc(BlendingInfo, num_extra);

                for (0..num_extra) |n| {
                    ec_blending_info[n] = .init(br, image, &frame);
                }
                frame.ec_blending_info = ec_blending_info;

                if (image.metadata.animation) |animation| {
                    frame.duration = br.getVar32(.{ 0, 0, 8, 32 }, .{ 0, 1, 0, 0 });

                    if (animation.have_timecodes) frame.timecode = br.get(u32);
                }

                frame.is_last = br.get(bool);
            }

            if (frame.frame_type != .LF_frame and !frame.is_last) {
                frame.save_as_reference = br.get(u2);
            }

            if (frame.frame_type == .reference_only or ( //
                frame.full_frame and //
                (frame.blending_info == null or frame.blending_info.?.mode == .replace) and //
                !frame.is_last and //
                (frame.duration == 0 or frame.save_as_reference != 0) and //
                frame.frame_type != .LF_frame //
            )) {
                frame.save_before_ct = br.get(bool);
            } else {
                frame.save_before_ct = !normal_frame;
            }

            frame.name = try getName(br, allocator);

            frame.restoration_filter = try RestorationFilter.init(br, frame.encoding == .modular);
            frame.extensions = try Extensions.init(br, allocator);
        }

        return frame;
    }

    pub fn deinit(self: *const FrameHeader, allocator: std.mem.Allocator) void {
        if (self.ec_upsampling) |ec_upsampling| allocator.free(ec_upsampling);
        if (self.ec_blending_info) |ec_blending_info| allocator.free(ec_blending_info);
        if (self.extensions) |ext| ext.deinit(allocator);
    }

    /// Table F.3
    pub const FrameType = enum(u2) { //
        regular_frame = 0,
        LF_frame = 1,
        reference_only = 2,
        skip_progressive = 3,
    };

    /// Table F.4
    pub const Encoding = enum(u1) { //
        varDCT = 0,
        modular = 1,
    };

    /// Table F.5
    pub const Flags = packed struct(u8) { //
        noise: bool = false,
        patches: bool = false,
        _pad1: u2 = 0,
        splines: bool = false,
        useLFFrame: bool = false,
        _pad2: u1 = 0,
        skipAdaptiveLFSmoothing: bool = false,
    };

    /// Table F.6
    pub const Passes = struct { //
        num_passes: u8 = 1,
        num_ds: u8 = 0,
        shift: ?[11]u2 = null,
        downsample: ?[4]u4 = null,
        last_pass: ?[4]u4 = null,

        pub fn init(br: *BitReader) Passes {
            var passes: Passes = .{};

            const num_passes: u8 = @intCast(br.getVar32(.{ 0, 0, 0, 3 }, .{ 1, 2, 3, 4 }));
            passes.num_passes = num_passes;

            if (num_passes > 1) {
                passes.num_ds = @intCast(br.getVar32(.{ 0, 0, 0, 1 }, .{ 0, 1, 2, 3 }));
            }

            return passes;
        }
    };

    /// Table F.7
    pub const BlendingInfo = struct { //
        mode: BlendMode = .replace,
        alpha_channel: u8 = 0,
        clamp: bool = false,
        source: u8 = 0,

        pub fn init(br: *BitReader, image: *ImageHeader, frame: *FrameHeader) BlendingInfo {
            var info: BlendingInfo = .{};

            info.mode = @enumFromInt(br.getVar32(.{ 0, 0, 0, 2 }, .{ 0, 1, 2, 3 }));
            if (image.metadata.num_extra > 0) {
                if (info.mode == .blend or info.mode == .mul_add) info.alpha_channel = @intCast(br.getVar32(.{ 0, 0, 0, 3 }, .{ 0, 1, 2, 3 }));
                if (info.mode == .blend or info.mode == .mul_add or info.mode == .mul) info.clamp = br.get(bool);
            }

            const resets_canvas = frame.full_frame and info.mode == .replace;
            if (!resets_canvas) info.source = br.get(u2);

            return info;
        }

        /// Table F.8
        pub const BlendMode = enum(u3) { //
            replace = 0,
            add = 1,
            blend = 2,
            mul_add = 3,
            mul = 4,
            _,
        };
    };

    /// F.2 restoration filter (loop_filter in libjxl)
    pub const RestorationFilter = struct {
        pub const gab_default_weight1: f32 = 1.1 * 0.104699568;
        pub const gab_default_weight2: f32 = 1.1 * 0.055680538;

        all_default: bool = false,
        gab: bool = true,
        gab_custom: bool = false,
        gab_x_weight1: f32 = gab_default_weight1,
        gab_x_weight2: f32 = gab_default_weight2,
        gab_y_weight1: f32 = gab_default_weight1,
        gab_y_weight2: f32 = gab_default_weight2,
        gab_b_weight1: f32 = gab_default_weight1,
        gab_b_weight2: f32 = gab_default_weight2,
        epf_iters: u8 = 2,
        epf_sharp_custom: bool = false,
        epf_weight_custom: bool = false,
        epf_sigma_custom: bool = false,
        extensions: u64 = 0,

        pub fn init(br: *BitReader, is_modular: bool) !RestorationFilter {
            var flags: struct { all_default: bool = false } = .{};
            var r = BundleReader(RestorationFilter, @TypeOf(flags)).init(br, null, &flags);
            const rf = try r.get(.{
                .{.all_default},
                .{
                    If(.all_default, false), .{
                        .{.gab},
                        .{ If(.gab, true), .gab_custom },
                        .{ If(.gab_custom, true), .{
                            .{.gab_x_weight1},
                            .{.gab_x_weight2},
                            .{.gab_y_weight1},
                            .{.gab_y_weight2},
                            .{.gab_b_weight1},
                            .{.gab_b_weight2},
                        }},
                        .{ .epf_iters, 2 },
                        .{ If(.epf_iters, some(u8, 1)), .{
                            .{ If(.epf_iters, some(u8, 1)), .epf_sharp_custom },
                            .{.epf_weight_custom},
                            .{.epf_sigma_custom},
                        }},
                        .{ .extensions, .Var64 },
                    },
                },
            });
            // TODO: epf_sharp_lut, epf_channel_scale, epf_sigma
            _ = is_modular;
            return rf;
        }
    };

};
