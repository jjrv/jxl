const std = @import("std");
const builtin = @import("builtin");

pub const Sizes = @Vector(4, u6);
const debug_bounds = builtin.mode == .Debug and !builtin.target.cpu.arch.isWasm();
const track_pos = true;
const trace_reads = false;

pub const BitReader = struct {
    word_buf: [*]const u32,
    bit_count: u6,
    bits: u64,
    end_ptr: [*]const u8,

    // For debugging, bit offset within stream.
    pos: usize = 0,

    pub fn trace(_: *BitReader, comptime msg: []const u8, args: anytype) void {
        if (comptime builtin.target.cpu.arch.isWasm()) {
            return;
        }
        if (trace_reads) std.debug.print("[bitreader] " ++ msg ++ "\n", args);
    }

    pub fn init(data: []const u8, pos: usize) BitReader {
        const data_ptr: [*]const u8 = @ptrCast(data.ptr);
        const byte_offset = @intFromPtr(data_ptr) & 3;
        const pos_aligned = pos + byte_offset * 8;
        const pos5: u5 = @truncate(pos_aligned);
        const word_buf: [*]const u32 = @ptrCast(@alignCast(data_ptr + (pos_aligned - @as(usize, pos5)) / 8 - byte_offset));
        const bit_count = @as(u6, 32) - pos5;

        return .{ //
            // Without initial refill:
            // .word_buf = word_buf + 1,
            // .bit_count = bit_count,
            // .bits = word_buf[0] >> pos5,

            // With initial refill:
            .word_buf = word_buf + ((bit_count >> 5) ^ 1) + 1,
            .bit_count = bit_count | 32,
            .bits = (word_buf[0] >> pos5) | (@as(u64, word_buf[1]) << bit_count),

            .pos = pos,
            .end_ptr = data.ptr + data.len,
        };
    }

    // General bit stream operations
    // -----------------------------

    fn checkBounds(self: *BitReader) void {
        const word_byte = @intFromPtr(self.word_buf);
        const end_byte = @intFromPtr(self.end_ptr);
        if (word_byte >= end_byte) {
            if (comptime builtin.target.cpu.arch.isWasm()) @trap();
            if (trace_reads) std.debug.print("BitReader word_buf past end: pos={d} word_byte={d} end={d}\n", .{self.pos, word_byte, end_byte});
            std.debug.panic("BitReader out of bounds", .{});
        }
    }

    /// Fill buffer so at least 32 bits are available.
    pub inline fn refill(self: *BitReader) void {
        if (self.bit_count >= 32) return; // already have enough bits
        if (debug_bounds) self.checkBounds();
        self.bits |= @as(u64, self.word_buf[0]) << self.bit_count;
        self.word_buf += (self.bit_count >> 5) ^ 1;
        self.bit_count |= 32;
    }

    /// Read bits from buffer without consuming them.
    /// You can also peek any integer type u1-u32 by directly accessing @truncate(bit_reader.bits).
    pub inline fn peek(self: *BitReader, count: u6) u32 {
        std.debug.assert(count <= 32);
        std.debug.assert(self.bit_count >= count);

        return @intCast(self.bits & ((@as(u64, 1) << count) - 1));
    }

    /// Discard 0-32 bits of input.
    pub inline fn consume(self: *BitReader, count: u6) void {
        std.debug.assert(count <= 32);
        std.debug.assert(self.bit_count >= count);

        self.bits >>= count;
        self.bit_count -= count;

        if (track_pos) self.pos += count;
    }

    /// Discard 0-32 bits of input and fill buffer so at least 32 bits are available.
    pub inline fn consumeRefill(self: *BitReader, count: u6) void {
        std.debug.assert(count <= 32);
        std.debug.assert(self.bit_count >= count);

        const remain_count = self.bit_count - count;

        if (debug_bounds) self.checkBounds();
        self.bits = (self.bits >> count) | (@as(u64, self.word_buf[0]) << remain_count);
        self.word_buf += (remain_count >> 5) ^ 1;
        self.bit_count = remain_count | 32;

        if (track_pos) self.pos += count;
    }

    /// Return given type of value (u1-u32 or equivalent) filled with input bits,
    /// consume them from input buffer and re-fill it.
    /// No bounds checking, caller must avoid reading past end of input.
    pub fn get(self: *BitReader, Type: type) Type {
        const info = @typeInfo(Type);
        // If type is an enum or bool, use size of the represented integer.
        const Int = switch (info) {
            .int => Type,
            .bool => u1,
            .@"enum" => info.@"enum".tag_type,
            else => @compileError("Unsupported type"),
        };
        const count = @typeInfo(Int).int.bits;
        if (count > 32) @compileError("Type has too many bits");

        const pos_before = self.pos;
        defer self.consumeRefill(count);
        const value: Int = @truncate(self.bits);

        self.trace("get({s}) count={d} value={d} pos={d}->{d}", .{@typeName(Type), count, value, pos_before, self.pos + count});
        return switch (info) {
            .int => value,
            .bool => @as(bool, @bitCast(value)),
            .@"enum" => @as(Type, @enumFromInt(value)),
            else => @compileError("Unsupported type"),
        };
    }

    /// Return given number of input bits (0-32), consume them from input buffer and re-fill it.
    /// No bounds checking, caller must avoid reading past end of input.
    pub fn get32(self: *BitReader, count: u6) u32 {
        const pos_before = self.pos;
        defer self.consumeRefill(count);
        const result = self.peek(count);
        self.trace("get32 count={d} value={d} pos={d}->{d}", .{count, result, pos_before, self.pos + count});
        return result;
    }

    // JPEG XL -specific operations
    // ----------------------------

    fn distribute(self: *BitReader, sizes: Sizes, comptime max_size: u6, Offset: type, offsets: @Vector(4, Offset)) u32 {
        const distribution: u2 = @truncate(self.bits);
        const prefix = if (max_size > 30) 0 else 2;
        const size_arr: [4]u6 = sizes + @as(Sizes, @splat(prefix));
        const count = size_arr[distribution];

        if (max_size > 30) self.consumeRefill(2);
        defer self.consumeRefill(count);

        const offset_arr: [4]Offset = offsets;
        return (self.peek(count) >> prefix) + if (Offset == u1) 0 else offset_arr[distribution];
    }

    /// B.2.2 Read variable-length encoded u32.
    pub inline fn getVar32(self: *BitReader, comptime sizes: Sizes, comptime offsets: ?@Vector(4, u32)) u32 {
        const max_size = @reduce(.Max, sizes);

        if (offsets) |off| {
            const max_offset = @reduce(.Max, off);
            const Offset = if (max_offset >= 0x10000) u32 else if (max_offset >= 0x100) u16 else u8;

            return self.distribute(sizes, max_size, Offset, @Vector(4, Offset){ off[0], off[1], off[2], off[3] });
        } else {
            return self.distribute(sizes, max_size, u1, @splat(0));
        }
    }

    /// B.2.3 Read variable-length encoded u64 (here only up to u32).
    pub fn getVar64(self: *BitReader) u32 {
        const pos_before = self.pos;
        const distribution: u2 = @truncate(self.bits);

        const result = if (distribution == 3) block: {
            var result: u64 = self.get(u12);
            var shift: u6 = 12;

            while (self.get(bool)) {
                if (shift == 60) {
                    result |= @as(u64, self.get(u4)) << 60;
                    break;
                }

                result |= @as(u64, self.get(u8)) << shift;
                shift += 8;
            }

            std.debug.assert(result <= 0xffffffff);
            break :block @as(u32, @intCast(result));
        } else self.getVar32(.{ 0, 4, 8, 0 }, .{ 0, 1, 17, 0 });
        self.trace("getVar64 value={d} pos={d}->{d}", .{result, pos_before, self.pos});
        return result;
    }

    /// B.2.4 Read 16-bit float.
    pub fn getF16(self: *BitReader) f32 {
        const pos_before = self.pos;
        const bits: u32 = self.get(u16);
        const sign = (bits & 0x8000) << 16;
        const exp_mantissa = ((bits & 0x7c00) + 0x1c000 + (bits & 0x3ff)) << 13;
        self.trace("getF16 value={d} pos={d}->{d}", .{bits, pos_before, self.pos});
        return @as(f32, @bitCast(sign | exp_mantissa));
    }

    /// B.2.6 Read enum.
    pub fn getEnum(self: *BitReader) u6 {
        const pos_before = self.pos;
        const result: u6 = @intCast(self.getVar32(.{ 0, 0, 4, 6 }, .{ 0, 1, 2, 18 }));
        self.trace("getEnum value={d} pos={d}->{d}", .{result, pos_before, self.pos});
        return result;
    }

    /// B.2.7 Skip to byte boundary.
    pub fn skipToByte(self: *BitReader) void {
        const count = self.bit_count & 7;
        std.debug.assert(self.peek(count) == 0);

        self.consume(count);
    }
};

fn bitAt(data: []const u8, pos: usize) u1 {
    return @truncate(data[pos / 8] >> @truncate(pos));
}

fn bitsAt(data: []const u8, pos: usize, count: usize) u32 {
    var value: u32 = 0;
    for (0..count) |i| {
        value |= @as(u32, bitAt(data, pos + i)) << @truncate(i);
    }
    return value;
}

fn fillPattern(buf: []u8) void {
    for (buf, 0..) |*byte, i| {
        const n: u8 = @truncate(i);
        byte.* = n *% 73 +% 41 +% (n >> 1);
    }
}

test "init at arbitrary bit positions and read variable lengths" {
    const expectEqual = std.testing.expectEqual;
    var storage: [192]u8 = undefined;
    fillPattern(&storage);

    for (0..4) |prefix| {
        const data = storage[prefix..];

        for (0..96) |start| {
            inline for (0..33) |count| {
                var br = BitReader.init(data, start);
                try expectEqual(@as(u32, bitsAt(data, start, count)), br.get32(@truncate(count)));
                try expectEqual(start + count, br.pos);
            }
        }
    }
}

test "typed reads match get32 for all unsigned widths" {
    const expectEqual = std.testing.expectEqual;
    var storage: [192]u8 = undefined;
    fillPattern(&storage);

    inline for (1..33) |count| {
        const Type = std.meta.Int(.unsigned, count);

        for (0..4) |prefix| {
            const data = storage[prefix..];

            for (0..96) |start| {
                var br = BitReader.init(data, start);
                const expected: Type = @intCast(bitsAt(data, start, count));
                try expectEqual(expected, br.get(Type));
                try expectEqual(start + count, br.pos);
            }
        }
    }
}

test "bool reads advance exactly one bit" {
    const expectEqual = std.testing.expectEqual;
    var storage: [96]u8 = undefined;
    fillPattern(&storage);

    for (0..4) |prefix| {
        const data = storage[prefix..];

        for (0..80) |start| {
            var br = BitReader.init(data, start);
            for (0..17) |i| {
                try expectEqual(bitAt(data, start + i) != 0, br.get(bool));
                try expectEqual(start + i + 1, br.pos);
            }
        }
    }
}

test "mixed sequential read lengths preserve bit order" {
    const expectEqual = std.testing.expectEqual;
    const lengths = [_]u6{ 1, 7, 0, 12, 32, 5, 3, 18, 31, 2, 24 };
    var storage: [192]u8 = undefined;
    fillPattern(&storage);

    for (0..4) |prefix| {
        const data = storage[prefix..];

        for (0..64) |start| {
            var br = BitReader.init(data, start);
            var pos = start;

            for (lengths) |count| {
                try expectEqual(bitsAt(data, pos, count), br.get32(count));
                pos += count;
                try expectEqual(pos, br.pos);
            }
        }
    }
}

test "peek consume and refill agree with get32" {
    const expectEqual = std.testing.expectEqual;
    var storage: [192]u8 = undefined;
    fillPattern(&storage);

    for (0..4) |prefix| {
        const data = storage[prefix..];

        for (0..96) |start| {
            inline for (0..33) |count| {
                var br = BitReader.init(data, start);
                br.refill();
                try expectEqual(bitsAt(data, start, count), br.peek(@truncate(count)));
                br.consume(@truncate(count));
                try expectEqual(start + count, br.pos);
            }
        }
    }
}

test "skipToByte consumes zero padding only" {
    const expectEqual = std.testing.expectEqual;
    var storage = [_]u8{ 0xff, 0x00, 0x5a, 0xc3, 0x7e, 0x81, 0x24, 0x18, 0x00, 0x00, 0x00, 0x00 };

    inline for (0..8) |start_bit| {
        storage[1] = 0;
        for (0..start_bit) |bit| storage[1] |= @as(u8, 1) << @truncate(bit);

        var br = BitReader.init(storage[1..], start_bit);
        br.skipToByte();
        try expectEqual(@as(usize, if (start_bit == 0) 0 else 8), br.pos);
        try expectEqual(@as(u32, if (start_bit == 0) storage[1] else storage[2]), br.get32(8));
    }
}
