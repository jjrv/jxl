const std = @import("std");
const builtin = @import("builtin");
const BitReader = @import("BitReader.zig").BitReader;
const PrefixCode = @import("PrefixCode.zig");

const debug_ans = false;

fn tracePrint(comptime fmt: []const u8, args: anytype) void {
	if (comptime builtin.target.cpu.arch.isWasm()) {
		return;
	}
	if (debug_ans) std.debug.print(fmt, args);
}

pub const ANS_LOG_TAB_SIZE = 12;
pub const ANS_TAB_SIZE = 1 << ANS_LOG_TAB_SIZE;
pub const ANS_MAX_ALPHABET_SIZE = 256;
pub const PREFIX_MAX_BITS = 15;
pub const ANS_SIGNATURE = 0x13;

/// Hybrid uint configuration for decoding tokens into values.
pub const HybridUintConfig = struct {
	split_exponent: u32,
	split_token: u32,
	msb_in_token: u32,
	lsb_in_token: u32,

	pub fn default() HybridUintConfig {
		return .{ .split_exponent = 4, .split_token = 16, .msb_in_token = 2, .lsb_in_token = 0 };
	}

	/// Decode a token into the original value.
	pub fn decode(self: HybridUintConfig, token: u32, br: *BitReader) u32 {
		if (token < self.split_token) return token;
		const n = self.split_exponent - (self.msb_in_token + self.lsb_in_token) +
			((token - self.split_token) >> @intCast(self.msb_in_token + self.lsb_in_token));
		const nbits = n & 31;
		const low = token & ((@as(u32, 1) << @intCast(self.lsb_in_token)) - 1);
		const tok = token >> @intCast(self.lsb_in_token);
		const bits = br.get32(@intCast(nbits));
		const ret = (((((@as(u32, 1) << @intCast(self.msb_in_token)) | (tok & ((@as(u32, 1) << @intCast(self.msb_in_token)) - 1))) << @intCast(nbits)) | bits) << @intCast(self.lsb_in_token)) | low;
		return ret;
	}
};

/// Alias table entry for ANS symbol lookup.
pub const AliasEntry = packed struct {
	cutoff: u8,
	right_value: u8,
	freq0: u16,
	offsets1: u16,
	freq1_xor_freq0: u16,
};

pub const AliasSymbol = struct {
	value: usize,
	offset: usize,
	freq: usize,
};

/// Lookup a symbol in the alias table.
fn aliasLookup(table: []const AliasEntry, value: u32, log_entry_size: u32, entry_size_minus_1: u32) AliasSymbol {
	const i = value >> @intCast(log_entry_size);
	const pos = value & entry_size_minus_1;
	const entry = table[i];
	const cutoff = entry.cutoff;
	const right_value = entry.right_value;
	const freq0 = entry.freq0;
	const greater = pos >= cutoff;
	const offsets1_or_0 = if (greater) entry.offsets1 else 0;
	const freq1_xor_freq0_or_0 = if (greater) entry.freq1_xor_freq0 else 0;
	return .{
		.value = if (greater) right_value else i,
		.offset = offsets1_or_0 + pos,
		.freq = freq0 ^ freq1_xor_freq0_or_0,
	};
}

/// ANS code holding histograms and alias tables.
pub const ANSCode = struct {
	alias_tables: []AliasEntry,
	huffman_tables: []PrefixCode.HuffmanTable,
	uint_config: []HybridUintConfig,
	histograms: [][]i32,
	use_prefix_code: bool,
	log_alpha_size: u8,
	lz77_enabled: bool,
	lz77_min_symbol: u32,
	lz77_min_length: u32,
	lz77_length_uint: HybridUintConfig,
	lz77_ctx: usize,
	allocator: std.mem.Allocator,

	pub fn init(allocator: std.mem.Allocator) !ANSCode {
		return .{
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
		};
	}

	pub fn deinit(self: *ANSCode) void {
		if (self.alias_tables.len > 0) self.allocator.free(self.alias_tables);
		for (self.huffman_tables) |*ht| ht.deinit();
		if (self.huffman_tables.len > 0) self.allocator.free(self.huffman_tables);
		if (self.uint_config.len > 0) self.allocator.free(self.uint_config);
		for (self.histograms) |h| self.allocator.free(h);
		if (self.histograms.len > 0) self.allocator.free(self.histograms);
	}
};

/// ANS symbol reader for decoding symbols from the bitstream.
pub const ANSSymbolReader = struct {
	code: *const ANSCode,
	state: u32,
	log_alpha_size: u32,
	log_entry_size: u32,
	entry_size_minus_1: u32,
	lz77_window: []u32,
	copy_pos: usize,
	num_decoded: usize,
	num_to_copy: usize,
	allocator: std.mem.Allocator,

	const kWindowSize = 1 << 20;
	const kWindowMask = kWindowSize - 1;

	pub fn init(code: *const ANSCode, br: *BitReader) !ANSSymbolReader {
		const lz77_window = if (code.lz77_enabled) try code.allocator.alloc(u32, kWindowSize) else @constCast(&[_]u32{});
		if (code.use_prefix_code) {
			return .{
				.code = code,
				.state = ANS_SIGNATURE << 16,
				.log_alpha_size = 0,
				.log_entry_size = 0,
				.entry_size_minus_1 = 0,
				.lz77_window = lz77_window,
				.copy_pos = 0,
				.num_decoded = 0,
				.num_to_copy = 0,
				.allocator = code.allocator,
			};
		}
		const state = br.get(u32);
		const log_alpha_size = code.log_alpha_size;
		const log_entry_size = ANS_LOG_TAB_SIZE - log_alpha_size;
		const entry_size_minus_1 = (@as(u32, 1) << @intCast(log_entry_size)) - 1;
		return .{
			.code = code,
			.state = state,
			.log_alpha_size = log_alpha_size,
			.log_entry_size = log_entry_size,
			.entry_size_minus_1 = entry_size_minus_1,
			.lz77_window = lz77_window,
			.copy_pos = 0,
			.num_decoded = 0,
			.num_to_copy = 0,
			.allocator = code.allocator,
		};
	}

	pub fn deinit(self: *ANSSymbolReader) void {
		if (self.lz77_window.len > 0) self.allocator.free(self.lz77_window);
	}

	/// Read a symbol from the ANS stream without refilling the bit buffer.
	pub fn readSymbolWithoutRefill(self: *ANSSymbolReader, histo_idx: usize, br: *BitReader) u32 {
		if (self.code.use_prefix_code) {
			return self.code.huffman_tables[histo_idx].readSymbol(br);
		}
		const res = self.state & (ANS_TAB_SIZE - 1);
		const table = self.code.alias_tables[histo_idx << @intCast(self.log_alpha_size) ..];
		const symbol = aliasLookup(table, res, self.log_entry_size, self.entry_size_minus_1);
		const old_state = self.state;
		const expected = @as(u32, @intCast(symbol.freq)) * (self.state >> ANS_LOG_TAB_SIZE) + @as(u32, @intCast(symbol.offset));
		self.state = expected;
		const did_refill = self.state < (1 << 16);
		if (did_refill) {
			self.state = (self.state << 16) | br.get(u16);
		}
		if (self.state != expected and !did_refill) {
			tracePrint("ANS STATE BUG: histo={d} old=0x{x} expected=0x{x} actual=0x{x} res={d} sym={d} freq={d} off={d}\n", .{histo_idx, old_state, expected, self.state, res, symbol.value, symbol.freq, symbol.offset});
		}
		// tracePrint("    ANS read: histo={d} state=0x{x}->0x{x} res={d} sym={d} freq={d} off={d} refill={}\n", .{histo_idx, old_state, self.state, res, symbol.value, symbol.freq, symbol.offset, did_refill});
		return @intCast(symbol.value);
	}

	/// Read a hybrid uint value using the context map.
	pub fn readHybridUint(self: *ANSSymbolReader, ctx: usize, br: *BitReader, context_map: []const u8) u32 {
		if (self.code.lz77_enabled and self.num_to_copy > 0) {
			const ret = self.lz77_window[self.copy_pos & kWindowMask];
			self.copy_pos += 1;
			self.num_to_copy -= 1;
			self.lz77_window[self.num_decoded & kWindowMask] = ret;
			self.num_decoded += 1;
			return ret;
		}

		br.refill();
		const clustered_ctx = context_map[ctx];
		const token = self.readSymbolWithoutRefill(clustered_ctx, br);
		if (self.code.lz77_enabled and token >= self.code.lz77_min_symbol) {
			self.num_to_copy = self.code.lz77_length_uint.decode(token - self.code.lz77_min_symbol, br) + self.code.lz77_min_length;
			br.refill();
			const dist_token = self.readSymbolWithoutRefill(self.code.lz77_ctx, br);
			var distance = self.code.uint_config[self.code.lz77_ctx].decode(dist_token, br) + 1;
			if (distance > self.num_decoded) distance = @intCast(self.num_decoded);
			if (distance > kWindowSize) distance = kWindowSize;
			self.copy_pos = self.num_decoded - distance;
			if (distance == 0) {
				const to_fill = @min(self.num_to_copy, kWindowSize);
				@memset(self.lz77_window[0..to_fill], 0);
			}
			if (self.num_to_copy < self.code.lz77_min_length) return 0;
			const ret = self.lz77_window[self.copy_pos & kWindowMask];
			self.copy_pos += 1;
			self.num_to_copy -= 1;
			self.lz77_window[self.num_decoded & kWindowMask] = ret;
			self.num_decoded += 1;
			return ret;
		}
		const ret = self.code.uint_config[clustered_ctx].decode(token, br);
		if (self.code.lz77_enabled) {
			self.lz77_window[self.num_decoded & kWindowMask] = ret;
			self.num_decoded += 1;
		}
		return ret;
	}

	/// Check the ANS final state.
	pub fn checkFinalState(self: *const ANSSymbolReader) bool {
		return self.state == (ANS_SIGNATURE << 16);
	}
};

fn decodeVarLenUint8(br: *BitReader) u32 {
	if (br.get(bool)) {
		const nbits = br.get32(3);
		if (nbits == 0) return 1;
		return br.get32(@intCast(nbits)) + (@as(u32, 1) << @intCast(nbits));
	}
	return 0;
}

fn decodeVarLenUint16(br: *BitReader) u32 {
	if (br.get(bool)) {
		const nbits = br.get32(4);
		if (nbits == 0) return 1;
		return br.get32(nbits) + (@as(u32, 1) << nbits);
	}
	return 0;
}

pub fn ceilLog2Nonzero(x: u32) u32 {
	const floor = floorLog2Nonzero(x);
	return if ((x & (x - 1)) == 0) floor else floor + 1;
}

pub fn floorLog2Nonzero(x: u32) u32 {
	return 31 - @clz(x);
}

fn getPopulationCountPrecision(logcount: u32, shift: u32) u32 {
	const lhs: i32 = @as(i32, @intCast(logcount));
	const rhs: i32 = @as(i32, @intCast(shift)) - @as(i32, @intCast((ANS_LOG_TAB_SIZE - logcount) >> 1));
	const r = @min(lhs, rhs);
	if (r < 0) return 0;
	return @as(u32, @intCast(r));
}

fn createFlatHistogram(length: usize, total_count: usize, allocator: std.mem.Allocator) ![]i32 {
	const count = @divTrunc(total_count, length);
	const rem = total_count % length;
	const result = try allocator.alloc(i32, length);
	@memset(result, @intCast(count));
	for (0..rem) |i| {
		result[i] += 1;
	}
	return result;
}

const huff_table = [128][2]u8{
	.{ 3, 10 }, .{ 7, 12 }, .{ 3, 7 }, .{ 4, 3 }, .{ 3, 6 }, .{ 3, 8 }, .{ 3, 9 }, .{ 4, 5 },
	.{ 3, 10 }, .{ 4, 4 }, .{ 3, 7 }, .{ 4, 1 }, .{ 3, 6 }, .{ 3, 8 }, .{ 3, 9 }, .{ 4, 2 },
	.{ 3, 10 }, .{ 5, 0 }, .{ 3, 7 }, .{ 4, 3 }, .{ 3, 6 }, .{ 3, 8 }, .{ 3, 9 }, .{ 4, 5 },
	.{ 3, 10 }, .{ 4, 4 }, .{ 3, 7 }, .{ 4, 1 }, .{ 3, 6 }, .{ 3, 8 }, .{ 3, 9 }, .{ 4, 2 },
	.{ 3, 10 }, .{ 6, 11 }, .{ 3, 7 }, .{ 4, 3 }, .{ 3, 6 }, .{ 3, 8 }, .{ 3, 9 }, .{ 4, 5 },
	.{ 3, 10 }, .{ 4, 4 }, .{ 3, 7 }, .{ 4, 1 }, .{ 3, 6 }, .{ 3, 8 }, .{ 3, 9 }, .{ 4, 2 },
	.{ 3, 10 }, .{ 5, 0 }, .{ 3, 7 }, .{ 4, 3 }, .{ 3, 6 }, .{ 3, 8 }, .{ 3, 9 }, .{ 4, 5 },
	.{ 3, 10 }, .{ 4, 4 }, .{ 3, 7 }, .{ 4, 1 }, .{ 3, 6 }, .{ 3, 8 }, .{ 3, 9 }, .{ 4, 2 },
	.{ 3, 10 }, .{ 7, 13 }, .{ 3, 7 }, .{ 4, 3 }, .{ 3, 6 }, .{ 3, 8 }, .{ 3, 9 }, .{ 4, 5 },
	.{ 3, 10 }, .{ 4, 4 }, .{ 3, 7 }, .{ 4, 1 }, .{ 3, 6 }, .{ 3, 8 }, .{ 3, 9 }, .{ 4, 2 },
	.{ 3, 10 }, .{ 5, 0 }, .{ 3, 7 }, .{ 4, 3 }, .{ 3, 6 }, .{ 3, 8 }, .{ 3, 9 }, .{ 4, 5 },
	.{ 3, 10 }, .{ 4, 4 }, .{ 3, 7 }, .{ 4, 1 }, .{ 3, 6 }, .{ 3, 8 }, .{ 3, 9 }, .{ 4, 2 },
	.{ 3, 10 }, .{ 6, 11 }, .{ 3, 7 }, .{ 4, 3 }, .{ 3, 6 }, .{ 3, 8 }, .{ 3, 9 }, .{ 4, 5 },
	.{ 3, 10 }, .{ 4, 4 }, .{ 3, 7 }, .{ 4, 1 }, .{ 3, 6 }, .{ 3, 8 }, .{ 3, 9 }, .{ 4, 2 },
	.{ 3, 10 }, .{ 5, 0 }, .{ 3, 7 }, .{ 4, 3 }, .{ 3, 6 }, .{ 3, 8 }, .{ 3, 9 }, .{ 4, 5 },
	.{ 3, 10 }, .{ 4, 4 }, .{ 3, 7 }, .{ 4, 1 }, .{ 3, 6 }, .{ 3, 8 }, .{ 3, 9 }, .{ 4, 2 },
};

/// Read a single histogram from the bitstream.
fn readHistogram(precision_bits: i32, br: *BitReader, allocator: std.mem.Allocator) ![]i32 {
	tracePrint("[readHistogram] start pos={d}\n", .{br.pos});
	const range = @as(i32, 1) << @intCast(precision_bits);
	const simple_code = br.get32(1);
	tracePrint("[readHistogram] simple_code={d} pos={d}\n", .{simple_code, br.pos});
	if (simple_code == 1) {
		const num_symbols = br.get32(1) + 1;
		var symbols: [2]u32 = .{ 0, 0 };
		var max_symbol: u32 = 0;
		for (0..num_symbols) |i| {
			symbols[i] = decodeVarLenUint8(br);
			if (symbols[i] > max_symbol) max_symbol = symbols[i];
		}
		const counts = try allocator.alloc(i32, max_symbol + 1);
		@memset(counts, 0);
		if (num_symbols == 1) {
			counts[symbols[0]] = range;
		} else {
			if (symbols[0] == symbols[1]) return error.CorruptHistogram;
			counts[symbols[0]] = @intCast(br.get32(@intCast(precision_bits)));
			counts[symbols[1]] = range - counts[symbols[0]];
		}
		return counts;
	}

	const is_flat = br.get32(1);
	if (is_flat == 1) {
		const alphabet_size = decodeVarLenUint8(br) + 1;
		return createFlatHistogram(alphabet_size, @intCast(range), allocator);
	}

	// Decode shift
	const upper_bound_log = floorLog2Nonzero(ANS_LOG_TAB_SIZE + 1);
	var log: u32 = 0;
	for (0..upper_bound_log) |_| {
		if (br.get32(1) == 0) break;
		log += 1;
	}
	const shift = (br.get32(@intCast(log)) | (@as(u32, 1) << @intCast(log))) - 1;
	if (shift > ANS_LOG_TAB_SIZE + 1) return error.InvalidShift;

	const length = decodeVarLenUint8(br) + 3;
	var counts = try allocator.alloc(i32, length);
	@memset(counts, 0);
	var total_count: i32 = 0;

	var logcounts = try allocator.alloc(u8, length);
	defer allocator.free(logcounts);
	var same = try allocator.alloc(u8, length);
	defer allocator.free(same);
	@memset(same, 0);

	var omit_log: i32 = -1;
	var omit_pos: i32 = -1;

	var i: usize = 0;
	while (i < logcounts.len) : (i += 1) {
		br.refill();
		const idx = br.peek(7);
		br.consume(@intCast(huff_table[idx][0]));
		logcounts[i] = huff_table[idx][1];
		if (logcounts[i] == ANS_LOG_TAB_SIZE + 1) {
			const rle_length = decodeVarLenUint8(br);
			same[i] = @intCast(rle_length + 5);
			i += @intCast(rle_length + 3);
			continue;
		}
		if (logcounts[i] > omit_log) {
			omit_log = logcounts[i];
			omit_pos = @intCast(i);
		}
	}

	if (omit_pos < 0) return error.CorruptHistogram;
	if (@as(usize, @intCast(omit_pos)) + 1 < logcounts.len and logcounts[@as(usize, @intCast(omit_pos)) + 1] == ANS_TAB_SIZE + 1) {
		return error.CorruptHistogram;
	}

	var prev: i32 = 0;
	var numsame: u32 = 0;
	for (0..counts.len) |idx| {
		if (same[idx] > 0) {
			numsame = same[idx] - 1;
			prev = if (idx > 0) counts[idx - 1] else 0;
		}
		if (numsame > 0) {
			counts[idx] = prev;
			numsame -= 1;
		} else {
			const code = logcounts[idx];
			if (idx == @as(usize, @intCast(omit_pos))) {
				continue;
			} else if (code == 0) {
				continue;
			} else if (code == 1) {
				counts[idx] = 1;
			} else {
				const bitcount = getPopulationCountPrecision(code - 1, shift);
				counts[idx] = @as(i32, @intCast((@as(u32, 1) << @intCast(code - 1)) + (br.get32(@intCast(bitcount)) << @intCast(@as(u32, code) - 1 - bitcount))));
			}
		}
		total_count += counts[idx];
	}

	counts[@as(usize, @intCast(omit_pos))] = range - total_count;
	if (counts[@as(usize, @intCast(omit_pos))] <= 0) return error.CorruptHistogram;
	return counts;
}

/// Initialize alias table from a distribution.
fn initAliasTable(distribution: []const i32, log_range: u32, log_alpha_size: u32, table: []AliasEntry) !void {
	const range = @as(u32, 1) << @intCast(log_range);
	const table_size = @as(usize, 1) << @intCast(log_alpha_size);
	std.debug.assert(table_size <= range);

	var dist = try std.ArrayList(i32).initCapacity(std.heap.page_allocator, distribution.len);
	defer dist.deinit(std.heap.page_allocator);
	for (distribution) |d| {
		dist.appendAssumeCapacity(d);
	}
	while (dist.items.len > 0 and dist.items[dist.items.len - 1] == 0) {
		_ = dist.pop();
	}
	if (dist.items.len == 0) {
		dist.appendAssumeCapacity(@intCast(range));
	}
	std.debug.assert(dist.items.len <= table_size);
	const entry_size = range >> @intCast(log_alpha_size);

	var single_symbol: i32 = -1;
	var sum: i32 = 0;
	for (0..dist.items.len) |sym| {
		const v = dist.items[sym];
		sum += v;
		if (v == ANS_TAB_SIZE) {
			std.debug.assert(single_symbol == -1);
			single_symbol = @intCast(sym);
		}
	}
	std.debug.assert(@as(u32, @intCast(sum)) == range);

	if (single_symbol != -1) {
		const sym: u8 = @intCast(single_symbol);
		for (0..table_size) |j| {
			table[j].right_value = sym;
			table[j].cutoff = 0;
			table[j].offsets1 = @intCast(entry_size * j);
			table[j].freq0 = 0;
			table[j].freq1_xor_freq0 = ANS_TAB_SIZE;
		}
		return;
	}

	var underfull = std.ArrayList(u32){ .items = &.{}, .capacity = 0 };
	defer underfull.deinit(std.heap.page_allocator);
	var overfull = std.ArrayList(u32){ .items = &.{}, .capacity = 0 };
	defer overfull.deinit(std.heap.page_allocator);
	var cutoffs = try std.heap.page_allocator.alloc(u32, table_size);
	defer std.heap.page_allocator.free(cutoffs);

	for (0..dist.items.len) |j| {
		cutoffs[j] = @intCast(dist.items[j]);
		if (cutoffs[j] > entry_size) {
			try overfull.append(std.heap.page_allocator, @intCast(j));
		} else if (cutoffs[j] < entry_size) {
			try underfull.append(std.heap.page_allocator, @intCast(j));
		}
	}
	for (@intCast(dist.items.len)..table_size) |j| {
		cutoffs[j] = 0;
		try underfull.append(std.heap.page_allocator, @intCast(j));
	}

	while (overfull.items.len > 0) {
		const overfull_i = overfull.pop().?;
		std.debug.assert(underfull.items.len > 0);
		const underfull_i = underfull.pop().?;
		const underfull_by = entry_size - cutoffs[underfull_i];
		cutoffs[overfull_i] -= underfull_by;
		table[underfull_i].right_value = @intCast(overfull_i);
		table[underfull_i].offsets1 = @intCast(cutoffs[overfull_i]);
		if (cutoffs[overfull_i] < entry_size) {
			try underfull.append(std.heap.page_allocator, overfull_i);
		} else if (cutoffs[overfull_i] > entry_size) {
			try overfull.append(std.heap.page_allocator, overfull_i);
		}
	}

	for (0..table_size) |j| {
		if (cutoffs[j] == entry_size) {
			table[j].right_value = @intCast(j);
			table[j].offsets1 = 0;
			table[j].cutoff = 0;
		} else {
			table[j].offsets1 -= @intCast(cutoffs[j]);
			table[j].cutoff = @intCast(cutoffs[j]);
		}
		const freq0 = if (j < dist.items.len) @as(u32, @intCast(dist.items[j])) else 0;
		const right_val = table[j].right_value;
		const freq1 = if (right_val < dist.items.len) @as(u32, @intCast(dist.items[right_val])) else 0;
		table[j].freq0 = @intCast(freq0);
		table[j].freq1_xor_freq0 = @intCast(freq1 ^ freq0);
	}
}

/// Decode ANS codes (histograms) from the bitstream.
pub fn decodeANSCodes(num_histograms: usize, max_alphabet_size: usize, br: *BitReader, code: *ANSCode, allocator: std.mem.Allocator) AnsError!void {
	tracePrint("[decodeANSCodes] start num_histograms={d} max_alpha={d} pos={d}\n", .{num_histograms, max_alphabet_size, br.pos});
	if (code.histograms.len > 0) {
		for (code.histograms) |h| allocator.free(h);
		allocator.free(code.histograms);
	}
	code.histograms = try allocator.alloc([]i32, num_histograms);
	tracePrint("[decodeANSCodes] allocated histograms len={d}\n", .{code.histograms.len});
	for (0..num_histograms) |c| {
		tracePrint("[decodeANSCodes] reading histogram {d} pos={d}\n", .{c, br.pos});
		const counts = try readHistogram(ANS_LOG_TAB_SIZE, br, allocator);
		if (debug_ans) tracePrint("[zig-ans] hist_counts[{d}] size={d} max_alphabet={d}\n", .{c, counts.len, max_alphabet_size});
		if (counts.len > max_alphabet_size) return error.AlphabetTooLarge;
		const table = code.alias_tables[c * (@as(usize, 1) << @intCast(code.log_alpha_size)) .. (c + 1) * (@as(usize, 1) << @intCast(code.log_alpha_size))];
		try initAliasTable(counts, ANS_LOG_TAB_SIZE, code.log_alpha_size, table);
		tracePrint("Alias table {d} (first 8 entries):\n", .{c});
		tracePrint("  uint_config[{d}]: split_exp={d} split_token={d} msb={d} lsb={d}\n", .{c, code.uint_config[c].split_exponent, code.uint_config[c].split_token, code.uint_config[c].msb_in_token, code.uint_config[c].lsb_in_token});
		for (0..@min(table.len, 8)) |j| {
			tracePrint("  entry[{d}]: cutoff={d} right={d} freq0={d} off1={d} freq1xor={d}\n", .{j, table[j].cutoff, table[j].right_value, table[j].freq0, table[j].offsets1, table[j].freq1_xor_freq0});
		}
		code.histograms[c] = counts;
	}
}

/// Decode a hybrid uint config from the bitstream.
pub fn decodeUintConfig(log_alpha_size: u32, br: *BitReader) !HybridUintConfig {
	const split_exponent = br.get32(@truncate(ceilLog2Nonzero(log_alpha_size + 1)));
	var msb_in_token: u32 = 0;
	var lsb_in_token: u32 = 0;
	if (split_exponent != log_alpha_size) {
		const nbits = ceilLog2Nonzero(split_exponent + 1);
		msb_in_token = br.get32(@truncate(nbits));
		if (msb_in_token > split_exponent) return error.InvalidUintConfig;
		const nbits2 = ceilLog2Nonzero(split_exponent - msb_in_token + 1);
		lsb_in_token = br.get32(@truncate(nbits2));
	}
	if (lsb_in_token + msb_in_token > split_exponent) return error.InvalidUintConfig;
	return .{
		.split_exponent = split_exponent,
		.split_token = @as(u32, 1) << @intCast(split_exponent),
		.msb_in_token = msb_in_token,
		.lsb_in_token = lsb_in_token,
	};
}

/// Decode context map from the bitstream.
pub const AnsError = error{ InvalidHistogram, InvalidUintConfig, AlphabetTooLarge, LZ77Disallowed, OutOfMemory, ContextMapTooSmall, InvalidContextMap, IncompleteContextMap, PrefixCodeNotImplemented, CorruptHistogram, InvalidShift, InvalidHuffmanCode, InvalidSimpleCode };

pub fn decodeContextMap(context_map: []u8, num_htrees: *usize, br: *BitReader, allocator: std.mem.Allocator) AnsError!void {
	const is_simple = br.get(bool);
	if (is_simple) {
		const bits_per_entry = br.get32(2);
		if (bits_per_entry != 0) {
			for (context_map) |*entry| {
				entry.* = @intCast(br.get32(@truncate(bits_per_entry)));
			}
		} else {
			@memset(context_map, 0);
		}
	} else {
		const use_mtf = br.get(bool);
		var code = try ANSCode.init(allocator);
		defer code.deinit();
		const sink_ctx_map = try allocator.alloc(u8, 2);
		defer allocator.free(sink_ctx_map);
		@memset(sink_ctx_map, 0);
		try decodeHistograms(br, 1, &code, sink_ctx_map, allocator, context_map.len <= 2);
		var reader = try ANSSymbolReader.init(&code, br);
		defer reader.deinit();
		var maxsym: u32 = 0;
		for (context_map) |*entry| {
			const sym = reader.readHybridUint(0, br, sink_ctx_map);
			if (sym >= 256) return error.InvalidContextMap;
			entry.* = @intCast(sym);
			if (sym > maxsym) maxsym = sym;
		}
		if (!reader.checkFinalState()) return error.InvalidContextMap;
		if (use_mtf) {
			inverseMoveToFrontTransform(context_map);
		}
	}
	var max_h: u8 = 0;
	for (context_map) |v| {
		if (v > max_h) max_h = v;
	}
	num_htrees.* = max_h + 1;
	// Verify context map
	var have_htree = try allocator.alloc(bool, num_htrees.*);
	defer allocator.free(have_htree);
	@memset(have_htree, false);
	var num_found: usize = 0;
	for (context_map) |htree| {
		if (htree >= num_htrees.*) return error.InvalidContextMap;
		if (!have_htree[htree]) {
			have_htree[htree] = true;
			num_found += 1;
		}
	}
	if (num_found != num_htrees.*) return error.IncompleteContextMap;
}

fn inverseMoveToFrontTransform(data: []u8) void {
	var mtf: [256]u8 = undefined;
	for (0..256) |i| {
		mtf[i] = @intCast(i);
	}
	for (data) |*v| {
		const idx = v.*;
		v.* = mtf[idx];
		if (idx > 0) {
			std.mem.copyForwards(u8, mtf[1..idx + 1], mtf[0..idx]);
			mtf[0] = v.*;
		}
	}
}

/// Decode histograms from the bitstream.
pub fn decodeHistograms(br: *BitReader, num_contexts: usize, code: *ANSCode, context_map: []u8, allocator: std.mem.Allocator, disallow_lz77: bool) AnsError!void {
	tracePrint("[decodeHistograms] start num_contexts={d} pos={d}\n", .{num_contexts, br.pos});
	// LZ77 params
	const lz77_enabled = br.get(bool);
	tracePrint("[decodeHistograms] lz77_enabled={} pos={d}\n", .{lz77_enabled, br.pos});
	if (debug_ans) tracePrint("[zig-ans] lz77.enabled={} pos={d}\n", .{lz77_enabled, br.pos});
	var num_actual_contexts = num_contexts;
	if (lz77_enabled) {
		num_actual_contexts += 1;
		code.lz77_enabled = true;
		code.lz77_min_symbol = br.getVar32(.{ 0, 0, 0, 15 }, .{ 224, 512, 4096, 8 });
		code.lz77_min_length = br.getVar32(.{ 0, 0, 2, 8 }, .{ 3, 4, 5, 9 });
		// Read LZ77 length uint config
		code.lz77_length_uint = try decodeUintConfig(8, br);
		if (disallow_lz77) return error.LZ77Disallowed;
	}
	if (context_map.len < num_actual_contexts) return error.ContextMapTooSmall;
	var num_histograms: usize = 1;
	tracePrint("[decodeHistograms] before context_map pos={d}\n", .{br.pos});
	if (num_actual_contexts > 1) {
		try decodeContextMap(context_map[0..num_actual_contexts], &num_histograms, br, allocator);
	} else {
		@memset(context_map[0..num_actual_contexts], 0);
	}
	tracePrint("[decodeHistograms] after context_map num_histograms={d} pos={d}\n", .{num_histograms, br.pos});
	if (num_actual_contexts > 0) code.lz77_ctx = context_map[num_actual_contexts - 1];
	const use_prefix_code = br.get(bool);
	tracePrint("[decodeHistograms] use_prefix_code={} pos={d}\n", .{use_prefix_code, br.pos});
	if (use_prefix_code) {
		code.log_alpha_size = PREFIX_MAX_BITS;
		code.use_prefix_code = true;
	} else {
		code.log_alpha_size = @intCast(br.get32(2) + 5);
		code.use_prefix_code = false;
	}
	if (debug_ans) tracePrint("[zig-ans] num_histograms={d} use_prefix_code={} log_alpha_size={d} num_contexts={d} pos={d}\n", .{num_histograms, use_prefix_code, code.log_alpha_size, num_actual_contexts, br.pos});
	if (code.uint_config.len < num_histograms) {
		allocator.free(code.uint_config);
		code.uint_config = try allocator.alloc(HybridUintConfig, num_histograms);
	}
	for (0..num_histograms) |i| {
		code.uint_config[i] = try decodeUintConfig(code.log_alpha_size, br);
	}
	tracePrint("[decodeHistograms] after uint_config pos={d}\n", .{br.pos});
	const max_alphabet_size = @as(usize, 1) << @intCast(code.log_alpha_size);
	if (use_prefix_code) {
		try decodePrefixCodes(num_histograms, max_alphabet_size, br, code, allocator);
	} else {
		// Reallocate alias_tables if needed
		const table_entries = num_histograms * (@as(usize, 1) << @intCast(code.log_alpha_size));
		if (code.alias_tables.len < table_entries) {
			allocator.free(code.alias_tables);
			code.alias_tables = try allocator.alloc(AliasEntry, table_entries);
		}
		tracePrint("[decodeHistograms] before decodeANSCodes pos={d}\n", .{br.pos});
		try decodeANSCodes(num_histograms, max_alphabet_size, br, code, allocator);
		tracePrint("[decodeHistograms] after decodeANSCodes pos={d}\n", .{br.pos});
	}
	tracePrint("[decodeHistograms] end pos={d}\n", .{br.pos});
}

/// Decode prefix codes (Huffman trees) from the bitstream.
pub fn decodePrefixCodes(num_histograms: usize, max_alphabet_size: usize, br: *BitReader, code: *ANSCode, allocator: std.mem.Allocator) AnsError!void {
	if (max_alphabet_size > (@as(usize, 1) << PrefixCode.PREFIX_MAX_BITS)) return error.AlphabetTooLarge;
	// Free old huffman tables
	for (code.huffman_tables) |*ht| ht.deinit();
	if (code.huffman_tables.len > 0) allocator.free(code.huffman_tables);
	code.huffman_tables = &.{};
	code.huffman_tables = try allocator.alloc(PrefixCode.HuffmanTable, num_histograms);
	// Read alphabet sizes
	var alphabet_sizes = try allocator.alloc(u32, num_histograms);
	defer allocator.free(alphabet_sizes);
	for (0..num_histograms) |c| {
		alphabet_sizes[c] = PrefixCode.decodeVarLenUint16(br) + 1;
		if (alphabet_sizes[c] > max_alphabet_size) return error.AlphabetTooLarge;
	}
	// Decode huffman trees
	for (0..num_histograms) |c| {
		if (alphabet_sizes[c] > 1) {
			code.huffman_tables[c] = try PrefixCode.decodeHuffmanTree(br, allocator, alphabet_sizes[c]);
		} else {
			// Single symbol: create a minimal table that always returns 0
			var ht = try PrefixCode.HuffmanTable.init(allocator, 1 << PrefixCode.kHuffmanTableBits);
			ht.entries[0] = .{ .bits = 0, .value = 0 };
			code.huffman_tables[c] = ht;
		}
	}
}
