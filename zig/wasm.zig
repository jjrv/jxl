const std = @import("std");

const jxl = @import("jxl.zig");

const allocator = std.heap.wasm_allocator;

const Status = enum(u32) {
    ok = 0,
    invalid_options = 1,
    unsupported_output_format = 2,
    image_too_large = 3,
    animation_not_supported = 4,
    decode_failed = 5,
    out_of_memory = 6,
};

pub const JxlWasmResult = extern struct {
    status: u32,
    width: u32,
    height: u32,
    channels: u32,
    bits_per_sample: u32,
    stride_bytes: u32,
    pixel_ptr: u32,
    pixel_len: u32,
    epf_sigma_ptr: u32,
    epf_sigma_len: u32,
    restoration_flags: u32,
    epf_iters: u32,
    block_columns: u32,
    block_rows: u32,
    gab_x_weight1: f32,
    gab_x_weight2: f32,
    gab_y_weight1: f32,
    gab_y_weight2: f32,
    gab_b_weight1: f32,
    gab_b_weight2: f32,
    profile_ptr: u32,
    profile_len: u32,
};

export fn jxl_alloc(len: usize, alignment_bytes: usize) usize {
    if (len == 0) return 0;
    const alignment = parseAlignment(alignment_bytes) orelse return 0;
    const ptr = allocator.rawAlloc(len, alignment, @returnAddress()) orelse return 0;
    return @intFromPtr(ptr);
}

export fn jxl_free(ptr: usize, len: usize, alignment_bytes: usize) void {
    if (ptr == 0 or len == 0) return;
    const alignment = parseAlignment(alignment_bytes) orelse return;
    const bytes = @as([*]u8, @ptrFromInt(ptr))[0..len];
    allocator.rawFree(bytes, alignment, @returnAddress());
}

export fn jxl_decode(input_ptr: usize, input_len: usize, options_ptr: usize, options_len: usize) usize {
    const result = allocator.create(JxlWasmResult) catch return 0;
    result.* = emptyResult(.ok);

    if (input_ptr == 0 or input_len == 0) return failResult(result, .invalid_options);
    const input = @as([*]const u8, @ptrFromInt(input_ptr))[0..input_len];

    var parsed_options = parseOptions(options_ptr, options_len) catch |err| {
        return failResult(result, switch (err) {
            error.InvalidOutputFormat => .unsupported_output_format,
            else => .invalid_options,
        });
    };

    var profiler: jxl.JxlProfiler = .{};
    if (profileRequested(options_ptr, options_len)) parsed_options.profile = &profiler;

    var decoded = jxl.decodeJxl(allocator, input, parsed_options) catch |err| {
        return failResult(result, statusFromError(err));
    };

    if (
        decoded.width > std.math.maxInt(u32) or
        decoded.height > std.math.maxInt(u32) or
        decoded.channels > std.math.maxInt(u32) or
        decoded.stride_bytes > std.math.maxInt(u32) or
        decoded.pixels.len > std.math.maxInt(u32) or
        decoded.epf_sigma.len > std.math.maxInt(u32) or
        decoded.restoration.xsize_blocks > std.math.maxInt(u32) or
        decoded.restoration.ysize_blocks > std.math.maxInt(u32)
    ) {
        decoded.deinit(allocator);
        return failResult(result, .image_too_large);
    }

    const profile_bytes = packProfile(&profiler) catch {
        decoded.deinit(allocator);
        return failResult(result, .out_of_memory);
    };

    result.* = .{
        .status = @intFromEnum(Status.ok),
        .width = @intCast(decoded.width),
        .height = @intCast(decoded.height),
        .channels = @intCast(decoded.channels),
        .bits_per_sample = decoded.bits_per_sample,
        .stride_bytes = @intCast(decoded.stride_bytes),
        .pixel_ptr = @intCast(@intFromPtr(decoded.pixels.ptr)),
        .pixel_len = @intCast(decoded.pixels.len),
        .epf_sigma_ptr = if (decoded.epf_sigma.len == 0) 0 else @intCast(@intFromPtr(decoded.epf_sigma.ptr)),
        .epf_sigma_len = @intCast(decoded.epf_sigma.len),
        .restoration_flags = if (decoded.restoration.gaborish) 1 else 0,
        .epf_iters = decoded.restoration.epf_iters,
        .block_columns = @intCast(decoded.restoration.xsize_blocks),
        .block_rows = @intCast(decoded.restoration.ysize_blocks),
        .gab_x_weight1 = decoded.restoration.gab_x_weight1,
        .gab_x_weight2 = decoded.restoration.gab_x_weight2,
        .gab_y_weight1 = decoded.restoration.gab_y_weight1,
        .gab_y_weight2 = decoded.restoration.gab_y_weight2,
        .gab_b_weight1 = decoded.restoration.gab_b_weight1,
        .gab_b_weight2 = decoded.restoration.gab_b_weight2,
        .profile_ptr = if (profile_bytes.len == 0) 0 else @intCast(@intFromPtr(profile_bytes.ptr)),
        .profile_len = @intCast(profile_bytes.len),
    };
    return @intFromPtr(result);
}

export fn jxl_free_result(result_ptr: usize) void {
    if (result_ptr == 0) return;
    const result: *JxlWasmResult = @ptrFromInt(result_ptr);
    if (result.pixel_ptr != 0 and result.pixel_len != 0) {
        const pixels = @as([*]u8, @ptrFromInt(result.pixel_ptr))[0..result.pixel_len];
        allocator.free(pixels);
    }
    if (result.epf_sigma_ptr != 0 and result.epf_sigma_len != 0) {
        const sigma = @as([*]u8, @ptrFromInt(result.epf_sigma_ptr))[0..result.epf_sigma_len];
        allocator.free(sigma);
    }
    if (result.profile_ptr != 0 and result.profile_len != 0) {
        const profile = @as([*]u8, @ptrFromInt(result.profile_ptr))[0..result.profile_len];
        allocator.free(profile);
    }
    allocator.destroy(result);
}

fn parseAlignment(alignment_bytes: usize) ?std.mem.Alignment {
    if (alignment_bytes == 0 or !std.math.isPowerOfTwo(alignment_bytes)) return null;
    return .fromByteUnits(alignment_bytes);
}

fn parseOptions(options_ptr: usize, options_len: usize) !jxl.JxlDecodeOptions {
    if (options_len == 0) return .{};
    if (options_ptr == 0 or options_len < 16) return error.InvalidOptions;
    const bytes = @as([*]const u8, @ptrFromInt(options_ptr))[0..options_len];
    const output_format_raw = readU32(bytes, 0);
    const max_pixels = readU32(bytes, 4);
    const allow_animation = readU32(bytes, 8) != 0;
    const apply_restoration = readU32(bytes, 12) != 0;
    return .{
        .output_format = switch (output_format_raw) {
            0 => .rgba8,
            1 => .rgba16,
            2 => .rgba16f,
            3 => .xyb_f32,
            else => return error.InvalidOutputFormat,
        },
        .max_pixels = if (max_pixels == 0) 4096 * 4096 else max_pixels,
        .allow_animation = allow_animation,
        .apply_restoration = apply_restoration,
    };
}

fn profileRequested(options_ptr: usize, options_len: usize) bool {
    if (options_ptr == 0 or options_len < 20) return false;
    const bytes = @as([*]const u8, @ptrFromInt(options_ptr))[0..options_len];
    return readU32(bytes, 16) != 0;
}

fn packProfile(profiler: *const jxl.JxlProfiler) ![]u8 {
    if (profiler.count == 0) return &.{};
    const len = try std.math.mul(usize, profiler.count, 8);
    const out = try allocator.alloc(u8, len);
    errdefer allocator.free(out);
    for (profiler.steps[0..profiler.count], 0..) |step, index| {
        const offset = index * 8;
        std.mem.writeInt(u32, out[offset..][0..4], @intFromEnum(step.id), .little);
        std.mem.writeInt(u32, out[offset + 4 ..][0..4], @as(u32, @bitCast(@as(f32, @floatCast(step.ms)))), .little);
    }
    return out;
}

fn readU32(bytes: []const u8, offset: usize) u32 {
    return std.mem.readInt(u32, bytes[offset..][0..4], .little);
}

fn emptyResult(status: Status) JxlWasmResult {
    return .{
        .status = @intFromEnum(status),
        .width = 0,
        .height = 0,
        .channels = 0,
        .bits_per_sample = 0,
        .stride_bytes = 0,
        .pixel_ptr = 0,
        .pixel_len = 0,
        .epf_sigma_ptr = 0,
        .epf_sigma_len = 0,
        .restoration_flags = 0,
        .epf_iters = 0,
        .block_columns = 0,
        .block_rows = 0,
        .gab_x_weight1 = 0.0,
        .gab_x_weight2 = 0.0,
        .gab_y_weight1 = 0.0,
        .gab_y_weight2 = 0.0,
        .gab_b_weight1 = 0.0,
        .gab_b_weight2 = 0.0,
        .profile_ptr = 0,
        .profile_len = 0,
    };
}

fn failResult(result: *JxlWasmResult, status: Status) usize {
    result.* = emptyResult(status);
    return @intFromPtr(result);
}

fn statusFromError(err: anyerror) Status {
    return switch (err) {
        error.OutOfMemory => .out_of_memory,
        error.UnsupportedJxlOutputFormat => .unsupported_output_format,
        error.JxlImageTooLarge => .image_too_large,
        error.JxlAnimationNotSupported => .animation_not_supported,
        else => .decode_failed,
    };
}