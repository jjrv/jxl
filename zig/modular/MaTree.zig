const std = @import("std");
const BitReader = @import("../BitReader.zig").BitReader;
const AnsDecoder = @import("../AnsDecoder.zig");
const ANSSymbolReader = AnsDecoder.ANSSymbolReader;

pub const Predictor = enum(u32) {
	Zero = 0,
	Left = 1,
	Top = 2,
	Average0 = 3,
	Select = 4,
	Gradient = 5,
	Weighted = 6,
	TopRight = 7,
	TopLeft = 8,
	LeftLeft = 9,
	Average1 = 10,
	Average2 = 11,
	Average3 = 12,
	Average4 = 13,
};

pub const kNumModularPredictors = @intFromEnum(Predictor.Average4) + 1;

pub const TreeNode = struct {
	splitval: i32,
	property: i16,
	lchild: u32,
	rchild: u32,
	predictor: Predictor,
	predictor_offset: i64,
	multiplier: u32,
};

pub const Tree = std.ArrayList(TreeNode);

pub fn treeInit() Tree {
	return .{ .items = &.{}, .capacity = 0 };
}

/// Context indices for tree coding.
pub const kSplitValContext = 0;
pub const kPropertyContext = 1;
pub const kPredictorContext = 2;
pub const kOffsetContext = 3;
pub const kMultiplierLogContext = 4;
pub const kMultiplierBitsContext = 5;
pub const kNumTreeContexts = 6;

fn packSigned(value: i32) u32 {
	const u = @as(u32, @bitCast(value));
	return (u << 1) ^ if (value < 0) 0xFFFFFFFF else 0;
}

pub fn unpackSigned(value: u32) i32 {
	const sign: i32 = if (value & 1 != 0) -1 else 0;
	const mag = @as(i32, @intCast(value >> 1));
	return mag ^ sign;
}

/// Decode an MA tree from the bitstream using the provided ANS reader and context map.
pub fn decodeTree(reader: *ANSSymbolReader, br: *BitReader, context_map: []const u8, tree: *Tree, tree_size_limit: usize, allocator: std.mem.Allocator) !void {
	var to_decode: usize = 1;
	var leaf_id: u32 = 0;
	tree.clearRetainingCapacity();
	while (to_decode > 0) {
		if (tree.items.len > tree_size_limit) return error.TreeTooLarge;
		to_decode -= 1;
		const prop1 = reader.readHybridUint(kPropertyContext, br, context_map);
		if (prop1 > 256) return error.InvalidTreeProperty;
		const property: i16 = @intCast(@as(i32, @intCast(prop1)) - 1);
		if (property == -1) {
			const predictor_val = reader.readHybridUint(kPredictorContext, br, context_map);
			if (predictor_val >= kNumModularPredictors) return error.InvalidPredictor;
			const predictor: Predictor = @enumFromInt(predictor_val);
			const offset = unpackSigned(reader.readHybridUint(kOffsetContext, br, context_map));
			const mul_log = reader.readHybridUint(kMultiplierLogContext, br, context_map);
			if (mul_log >= 31) return error.InvalidMultiplierLog;
			const mul_bits = reader.readHybridUint(kMultiplierBitsContext, br, context_map);
			if (mul_bits >= (@as(u32, 1) << @intCast(31 - mul_log)) - 1) return error.InvalidMultiplierBits;
			const multiplier = (mul_bits + 1) << @intCast(mul_log);
			try tree.append(allocator, .{
				.splitval = 0,
				.property = -1,
				.lchild = leaf_id,
				.rchild = 0,
				.predictor = predictor,
				.predictor_offset = offset,
				.multiplier = multiplier,
			});
			leaf_id += 1;
		} else {
			const splitval = unpackSigned(reader.readHybridUint(kSplitValContext, br, context_map));
			const lchild: u32 = @intCast(tree.items.len + to_decode + 1);
			const rchild: u32 = @intCast(tree.items.len + to_decode + 2);
			try tree.append(allocator, .{
				.splitval = splitval,
				.property = property,
				.lchild = lchild,
				.rchild = rchild,
				.predictor = .Zero,
				.predictor_offset = 0,
				.multiplier = 1,
			});
			to_decode += 2;
		}
	}
}

pub const MaError = error{
	TreeTooLarge,
	InvalidTreeProperty,
	InvalidPredictor,
	InvalidMultiplierLog,
	InvalidMultiplierBits,
};
