const std = @import("std");
const BitReader = @import("BitReader.zig").BitReader;

pub const PREFIX_MAX_BITS = 15;
pub const kHuffmanTableBits = 8;
const kCodeLengthCodes = 18;
const kDefaultCodeLength = 8;
const kCodeLengthRepeatCode = 16;

pub const HuffmanCode = struct {
    bits: u8,
    value: u16,
};

pub const HuffmanTable = struct {
    entries: []HuffmanCode,
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator, size: usize) !HuffmanTable {
        const entries = try allocator.alloc(HuffmanCode, size);
        @memset(std.mem.sliceAsBytes(entries), 0);
        return .{ .entries = entries, .allocator = allocator };
    }

    pub fn deinit(self: *HuffmanTable) void {
        self.allocator.free(self.entries);
    }

    pub fn readSymbol(self: *const HuffmanTable, br: *BitReader) u16 {
        const idx: u32 = @intCast(br.peek(kHuffmanTableBits));
        var entry = self.entries[idx];
        if (entry.bits > kHuffmanTableBits) {
            br.consume(kHuffmanTableBits);
            const extra_bits = entry.bits - kHuffmanTableBits;
            const extra_idx: u32 = @intCast(br.peek(@intCast(extra_bits)));
            entry = self.entries[entry.value + extra_idx];
        }
        br.consume(@intCast(entry.bits));
        return entry.value;
    }
};

fn replicateValue(table: [*]HuffmanCode, step: usize, end: usize, code: HuffmanCode) void {
    var i: usize = end;
    while (i > 0) {
        i -= step;
        table[i] = code;
    }
}

fn getNextKey(key: i32, len: usize) i32 {
    var step: i32 = @as(i32, 1) << @intCast(len - 1);
    const k = key;
    const kk = k;
    while ((kk & step) != 0) {
        step >>= 1;
    }
    return (k & (step - 1)) + step;
}

fn nextTableBitSize(count: []const u16, len: usize, root_bits: i32) usize {
    var left: usize = @as(usize, 1) << @intCast(len - @as(usize, @intCast(root_bits)));
    var l = len;
    while (l < PREFIX_MAX_BITS) {
        if (left <= count[l]) break;
        left -= count[l];
        l += 1;
        left <<= 1;
    }
    return l - @as(usize, @intCast(root_bits));
}

/// Builds Huffman lookup table. Returns table size (0 on error).
pub fn buildHuffmanTable(root_table: []HuffmanCode, root_bits: u6, code_lengths: []const u8, counts: []u16) usize {
    if (code_lengths.len > (@as(usize, 1) << PREFIX_MAX_BITS)) return 0;

    var sorted = std.heap.page_allocator.alloc(u16, code_lengths.len) catch return 0;
    defer std.heap.page_allocator.free(sorted);

    var offset: [PREFIX_MAX_BITS + 1]u16 = undefined;
    var max_length: usize = 1;
    {
        var sum: u16 = 0;
        for (1..PREFIX_MAX_BITS + 1) |len| {
            offset[len] = sum;
            if (counts[len] > 0) {
                sum += counts[len];
                max_length = len;
            }
        }
    }

    for (code_lengths, 0..) |cl, symbol| {
        if (cl != 0) {
            sorted[offset[cl]] = @intCast(symbol);
            offset[cl] += 1;
        }
    }

    var table = root_table.ptr;
    var table_bits: usize = root_bits;
    var table_size: i32 = @as(i32, 1) << @intCast(table_bits);
    var total_size: i32 = table_size;

    if (offset[PREFIX_MAX_BITS] == 1) {
        const code = HuffmanCode{ .bits = 0, .value = sorted[0] };
        for (0..@as(usize, @intCast(total_size))) |k| {
            root_table[k] = code;
        }
        return @as(usize, @intCast(total_size));
    }

    if (table_bits > max_length) {
        table_bits = max_length;
        table_size = @as(i32, 1) << @intCast(table_bits);
    }

    var key: i32 = 0;
    var symbol_idx: usize = 0;
    var code = HuffmanCode{ .bits = 1, .value = 0 };
    var step: i32 = 2;
    while (true) {
        while (counts[code.bits] > 0) {
            counts[code.bits] -= 1;
            code.value = sorted[symbol_idx];
            symbol_idx += 1;
            replicateValue(table + @as(usize, @intCast(key)), @as(usize, @intCast(step)), @as(usize, @intCast(table_size)), code);
            key = getNextKey(key, code.bits);
        }
        step <<= 1;
        code.bits += 1;
        if (code.bits > table_bits) break;
    }

    // Replicate if root_bits != table_bits
    while (total_size != table_size) {
        const src = table[0..@as(usize, @intCast(table_size))];
        const dst = table[@as(usize, @intCast(table_size))..@as(usize, @intCast(table_size * 2))];
        @memcpy(dst, src);
        table_size <<= 1;
    }

    // Fill in 2nd level tables
    const mask: i32 = total_size - 1;
    var low: i32 = -1;
    var len = root_bits + 1;
    var step2: i32 = 2;
    while (len <= max_length) : (len += 1) {
        while (counts[len] > 0) {
            counts[len] -= 1;
            if ((key & mask) != low) {
                table += @as(usize, @intCast(table_size));
                table_bits = nextTableBitSize(counts, len, root_bits);
                table_size = @as(i32, 1) << @intCast(table_bits);
                total_size += table_size;
                low = key & mask;
                root_table[@as(usize, @intCast(low))].bits = @intCast(table_bits + root_bits);
                root_table[@as(usize, @intCast(low))].value = @intCast(@intFromPtr(table) - @intFromPtr(root_table.ptr) - @as(usize, @intCast(low)));
            }
            code.bits = @intCast(len - root_bits);
            code.value = sorted[symbol_idx];
            symbol_idx += 1;
            replicateValue(table + @as(usize, @intCast(key >> @intCast(root_bits))), @as(usize, @intCast(step2)), @as(usize, @intCast(table_size)), code);
            key = getNextKey(key, len);
        }
        step2 <<= 1;
    }

    return @as(usize, @intCast(total_size));
}

fn readSimpleCode(alphabet_size: u32, br: *BitReader, table: []HuffmanCode) !void {
    const max_bits: u6 = if (alphabet_size > 1) @intCast(std.math.log2_int(u32, alphabet_size - 1) + 1) else 0;
    var num_symbols = br.get32(2) + 1;

    var symbols: [4]u16 = .{0} ** 4;
    for (0..num_symbols) |i| {
        const sym = br.get32(max_bits);
        if (sym >= alphabet_size) return error.InvalidSimpleCode;
        symbols[i] = @intCast(sym);
    }

    // Check for duplicate symbols
    for (0..num_symbols - 1) |i| {
        for (i + 1..num_symbols) |j| {
            if (symbols[i] == symbols[j]) return error.InvalidSimpleCode;
        }
    }

    if (num_symbols == 4) num_symbols += br.get32(1);

    var table_size: usize = 1;
    switch (num_symbols) {
        1 => {
            table[0] = .{ .bits = 0, .value = symbols[0] };
        },
        2 => {
            if (symbols[0] > symbols[1]) { const t = symbols[0]; symbols[0] = symbols[1]; symbols[1] = t; }
            table[0] = .{ .bits = 1, .value = symbols[0] };
            table[1] = .{ .bits = 1, .value = symbols[1] };
            table_size = 2;
        },
        3 => {
            if (symbols[1] > symbols[2]) { const t = symbols[1]; symbols[1] = symbols[2]; symbols[2] = t; }
            table[0] = .{ .bits = 1, .value = symbols[0] };
            table[2] = .{ .bits = 1, .value = symbols[0] };
            table[1] = .{ .bits = 2, .value = symbols[1] };
            table[3] = .{ .bits = 2, .value = symbols[2] };
            table_size = 4;
        },
        4 => {
            for (0..3) |ii| {
                for (ii + 1..4) |jj| {
                    if (symbols[ii] > symbols[jj]) { const t = symbols[ii]; symbols[ii] = symbols[jj]; symbols[jj] = t; }
                }
            }
            table[0] = .{ .bits = 2, .value = symbols[0] };
            table[2] = .{ .bits = 2, .value = symbols[1] };
            table[1] = .{ .bits = 2, .value = symbols[2] };
            table[3] = .{ .bits = 2, .value = symbols[3] };
            table_size = 4;
        },
        5 => {
            if (symbols[2] > symbols[3]) { const t = symbols[2]; symbols[2] = symbols[3]; symbols[3] = t; }
            table[0] = .{ .bits = 1, .value = symbols[0] };
            table[1] = .{ .bits = 2, .value = symbols[1] };
            table[2] = .{ .bits = 1, .value = symbols[0] };
            table[3] = .{ .bits = 3, .value = symbols[2] };
            table[4] = .{ .bits = 1, .value = symbols[0] };
            table[5] = .{ .bits = 2, .value = symbols[1] };
            table[6] = .{ .bits = 1, .value = symbols[0] };
            table[7] = .{ .bits = 3, .value = symbols[3] };
            table_size = 8;
        },
        else => return error.InvalidSimpleCode,
    }

    const goal_size = @as(usize, 1) << kHuffmanTableBits;
    while (table_size != goal_size) {
        const src = table[0..table_size];
        const dst = table[table_size..table_size * 2];
        @memcpy(dst, src);
        table_size <<= 1;
    }
}

fn readHuffmanCodeLengths(code_length_code_lengths: []const u8, num_symbols: u32, code_lengths: []u8, br: *BitReader) !void {
    var counts: [16]u16 = .{0} ** 16;
    for (code_length_code_lengths) |cl| {
        counts[cl] += 1;
    }

    var table: [32]HuffmanCode = undefined;
    const table_size = buildHuffmanTable(&table, 5, code_length_code_lengths, &counts);
    if (table_size == 0) return error.InvalidHuffmanCode;

    var symbol: u32 = 0;
    var prev_code_len: u8 = kDefaultCodeLength;
    var repeat: i32 = 0;
    var repeat_code_len: u8 = 0;
    var space: i32 = 32768;

    while (symbol < num_symbols and space > 0) {
        br.refill();
        const idx: u32 = br.peek(5);
        const entry = table[idx];
        br.consume(@intCast(entry.bits));
        const code_len: u8 = @intCast(entry.value);

        if (code_len < kCodeLengthRepeatCode) {
            repeat = 0;
            code_lengths[symbol] = code_len;
            symbol += 1;
            if (code_len != 0) {
                prev_code_len = code_len;
                space -= @as(i32, 32768) >> @intCast(code_len);
            }
        } else {
            const extra_bits = code_len - 14;
            const new_len: u8 = if (code_len == kCodeLengthRepeatCode) prev_code_len else 0;
            if (repeat_code_len != new_len) {
                repeat = 0;
                repeat_code_len = new_len;
            }
            const old_repeat = repeat;
            if (repeat > 0) {
                repeat -= 2;
                repeat <<= @intCast(extra_bits);
            }
            repeat += @as(i32, @intCast(br.get32(@intCast(extra_bits)) + 3));
            const repeat_delta = repeat - old_repeat;
            if (symbol + @as(u32, @intCast(repeat_delta)) > num_symbols) return error.InvalidHuffmanCode;
            for (0..@as(usize, @intCast(repeat_delta))) |i| {
                code_lengths[symbol + i] = repeat_code_len;
            }
            symbol += @as(u32, @intCast(repeat_delta));
            if (repeat_code_len != 0) {
                space -= repeat_delta << @intCast(15 - repeat_code_len);
            }
        }
    }

    if (space != 0) return error.InvalidHuffmanCode;
    for (symbol..num_symbols) |i| {
        code_lengths[i] = 0;
    }
}

const static_huffman: [16]HuffmanCode = .{
    .{ .bits = 2, .value = 0 }, .{ .bits = 2, .value = 4 }, .{ .bits = 2, .value = 3 }, .{ .bits = 3, .value = 2 },
    .{ .bits = 2, .value = 0 }, .{ .bits = 2, .value = 4 }, .{ .bits = 2, .value = 3 }, .{ .bits = 4, .value = 1 },
    .{ .bits = 2, .value = 0 }, .{ .bits = 2, .value = 4 }, .{ .bits = 2, .value = 3 }, .{ .bits = 3, .value = 2 },
    .{ .bits = 2, .value = 0 }, .{ .bits = 2, .value = 4 }, .{ .bits = 2, .value = 3 }, .{ .bits = 4, .value = 5 },
};

const kCodeLengthCodeOrder: [kCodeLengthCodes]u8 = .{
    1, 2, 3, 4, 0, 5, 17, 6, 16, 7, 8, 9, 10, 11, 12, 13, 14, 15,
};

pub fn decodeHuffmanTree(br: *BitReader, allocator: std.mem.Allocator, alphabet_size: u32) !HuffmanTable {
    if (alphabet_size > (@as(u32, 1) << PREFIX_MAX_BITS)) return error.InvalidHuffmanCode;

    var table = try HuffmanTable.init(allocator, 1 << kHuffmanTableBits);
    errdefer table.deinit();

    const simple_or_skip = br.get32(2);
    if (simple_or_skip == 1) {
        try readSimpleCode(alphabet_size, br, table.entries);
        return table;
    }

    const code_lengths = try allocator.alloc(u8, alphabet_size);
    defer allocator.free(code_lengths);
    @memset(code_lengths, 0);

    var code_length_code_lengths: [kCodeLengthCodes]u8 = .{0} ** kCodeLengthCodes;
    var space: i32 = 32;
    var num_codes: i32 = 0;
    var i: usize = simple_or_skip;
    while (i < kCodeLengthCodes and space > 0) : (i += 1) {
        const code_len_idx = kCodeLengthCodeOrder[i];
        br.refill();
        const idx: u32 = br.peek(4);
        const entry = static_huffman[idx];
        br.consume(@intCast(entry.bits));
        const v: u8 = @intCast(entry.value);
        code_length_code_lengths[code_len_idx] = v;
        if (v != 0) {
            space -= @as(i32, 32) >> @intCast(v);
            num_codes += 1;
        }
    }

    if (!(num_codes == 1 or space == 0)) return error.InvalidHuffmanCode;

    try readHuffmanCodeLengths(&code_length_code_lengths, alphabet_size, code_lengths, br);

    var counts: [16]u16 = .{0} ** 16;
    for (code_lengths) |cl| {
        counts[cl] += 1;
    }

    var temp_table = try allocator.alloc(HuffmanCode, alphabet_size + 376);
    defer allocator.free(temp_table);
    const table_size = buildHuffmanTable(temp_table, kHuffmanTableBits, code_lengths, &counts);
    if (table_size == 0) return error.InvalidHuffmanCode;

    // Resize to actual table size
    const new_entries = try allocator.alloc(HuffmanCode, table_size);
    @memcpy(new_entries, temp_table[0..table_size]);
    allocator.free(table.entries);
    table.entries = new_entries;

    return table;
}

pub fn decodeVarLenUint16(br: *BitReader) u32 {
    if (br.get(bool)) {
        const nbits: u6 = @intCast(br.get32(4));
        if (nbits == 0) return 1;
        return br.get32(nbits) + (@as(u32, 1) << @intCast(nbits));
    }
    return 0;
}
