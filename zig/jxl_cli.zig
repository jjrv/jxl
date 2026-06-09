const std = @import("std");

const dither_mod = @import("dither");
const jxl = @import("jxl.zig");

pub fn main(init: std.process.Init) !void {
    var gpa = std.heap.DebugAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();
    defer dither_mod.deinitCache(allocator);

    var args = std.process.Args.Iterator.init(init.minimal.args);
    const executable = args.next() orelse "jxl";
    var filename: ?[]const u8 = null;
    var output_name: ?[]const u8 = "output.pam";
    var output_was_set = false;
    var render_sixel = false;
    var verbose = false;

    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--sixel")) {
            render_sixel = true;
        } else if (std.mem.eql(u8, arg, "--no-pam")) {
            output_name = null;
            output_was_set = true;
        } else if (std.mem.eql(u8, arg, "--debug")) {
            verbose = true;
        } else if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            usage(executable);
            return;
        } else if (std.mem.startsWith(u8, arg, "-")) {
            std.debug.print("Unknown option: {s}\n", .{arg});
            usage(executable);
            return;
        } else if (filename == null) {
            filename = arg;
        } else if (!output_was_set) {
            output_name = if (std.mem.eql(u8, arg, "-")) null else arg;
            output_was_set = true;
        } else {
            std.debug.print("Too many positional arguments.\n", .{});
            usage(executable);
            return;
        }
    }

    const input_name = filename orelse {
        usage(executable);
        return;
    };
    if (render_sixel and !output_was_set) output_name = null;

    const io = init.io;
    const file = try std.Io.Dir.openFile(.cwd(), io, input_name, .{ .mode = .read_only });
    defer file.close(io);

    const size = try file.length(io);
    const data = try allocator.alloc(u8, size);
    defer allocator.free(data);
    _ = try file.readPositionalAll(io, data, 0);

    var decoded = try jxl.decodeJxl(allocator, data, .{ .diagnostics = verbose });
    defer decoded.deinit(allocator);

    if (output_name) |name| try writePam(init.io, allocator, name, decoded);

    if (render_sixel) {
        var stdout_buf: [65536]u8 = undefined;
        var stdout_w = std.Io.File.stdout().writer(io, &stdout_buf);
        const stdout = &stdout_w.interface;
        try dither_mod.renderRgbaSixel(allocator, stdout, decoded.pixels, decoded.width, decoded.height, .{});
    }
}

fn usage(executable: []const u8) void {
    std.debug.print("Usage: {s} <input.jxl> [output.pam|-] [--sixel] [--no-pam] [--debug]\n", .{executable});
}

fn writePam(io: std.Io, allocator: std.mem.Allocator, name: []const u8, image: jxl.JxlDecodedImage) !void {
    const header_str = try std.fmt.allocPrint(
        allocator,
        "P7\nWIDTH {d}\nHEIGHT {d}\nDEPTH 4\nMAXVAL 255\nTUPLTYPE RGB_ALPHA\nENDHDR\n",
        .{ image.width, image.height },
    );
    defer allocator.free(header_str);

    const out_file = try std.Io.Dir.cwd().createFile(io, name, .{ .truncate = true });
    defer out_file.close(io);
    _ = try out_file.writePositionalAll(io, header_str, 0);
    _ = try out_file.writePositionalAll(io, image.pixels, header_str.len);
    std.debug.print("Wrote {s}\n", .{name});
}