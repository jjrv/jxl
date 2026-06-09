const std = @import("std");
const BitReader = @import("BitReader.zig").BitReader;
const AnsDecoder = @import("AnsDecoder.zig");
const ANSCode = AnsDecoder.ANSCode;
const ANSSymbolReader = AnsDecoder.ANSSymbolReader;

pub const Predictor = enum(u8) {
	Zero = 0,
	Left = 1,
	Top = 2,
	Avg0 = 3,
	Avg1 = 4,
	Avg2 = 5,
	Avg3 = 6,
	Topleft = 7,
	Gradient = 8,
	Weighted = 9,
	// ... more predictors
};

pub const PropertyDecisionNode = struct {
	property: i16,
	splitval: i32,
	lchild: u32,
	rchild: u32,
	predictor: Predictor,
	predictor_offset: i64,
	multiplier: u32,

	pub fn leaf(pred: Predictor, offset: i64, mult: u32) PropertyDecisionNode {
		return .{
			.property = -1,
			.splitval = 0,
			.lchild = 0,
			.rchild = 0,
			.predictor = pred,
			.predictor_offset = offset,
			.multiplier = mult,
		};
	}

	pub fn split(prop: i16, split_val: i32, lchild_id: u32, rchild_id: u32) PropertyDecisionNode {
		return .{
			.property = prop,
			.splitval = split_val,
			.lchild = lchild_id,
			.rchild = rchild_id,
			.predictor = .Zero,
			.predictor_offset = 0,
			.multiplier = 1,
		};
	}
};

pub const Tree = std.ArrayList(PropertyDecisionNode);

const kSplitValContext = 0;
const kPropertyContext = 1;
const kPredictorContext = 2;
const kOffsetContext = 3;
const kMultiplierLogContext = 4;
const kMultiplierBitsContext = 5;
const kNumTreeContexts = 6;
const kMaxTreeSize = 1 << 22;

fn unpackSigned(v: u32) i32 {
	if (v & 1 == 0) {
		return @intCast(v >> 1);
	} else {
		return -@as(i32, @intCast((v + 1) >> 1));
	}
}

/// Decode a modular tree from the bitstream.
pub fn decodeTree(br: *BitReader, allocator: std.mem.Allocator, tree_size_limit: usize) !Tree {
	// Read tree histograms
	var tree_code = try ANSCode.init(allocator, 1, 5);
	defer tree_code.deinit();
	const tree_context_map = try allocator.alloc(u8, kNumTreeContexts);
	defer allocator.free(tree_context_map);
	@memset(tree_context_map, 0);

	try AnsDecoder.decodeHistograms(br, kNumTreeContexts, &tree_code, tree_context_map, allocator, true);

	var reader = try ANSSymbolReader.init(&tree_code, br);
	defer reader.deinit();
	var tree = Tree.init(allocator);

	var to_decode: usize = 1;
	while (to_decode > 0) {
		if (tree.items.len > tree_size_limit) return error.TreeTooLarge;
		to_decode -= 1;
		const prop1 = reader.readHybridUint(kPropertyContext, br, tree_context_map);
		if (prop1 > 256) return error.InvalidTree;
		const property = @as(i32, @intCast(prop1)) - 1;
		if (property == -1) {
			const predictor_val = reader.readHybridUint(kPredictorContext, br, tree_context_map);
			if (predictor_val >= 16) return error.InvalidPredictor;
			const predictor: Predictor = @enumFromInt(predictor_val);
			const predictor_offset = unpackSigned(reader.readHybridUint(kOffsetContext, br, tree_context_map));
			const mul_log = reader.readHybridUint(kMultiplierLogContext, br, tree_context_map);
			if (mul_log >= 31) return error.InvalidMultiplier;
			const mul_bits = reader.readHybridUint(kMultiplierBitsContext, br, tree_context_map);
			if (mul_bits >= (@as(u32, 1) << (31 - mul_log)) - 1) return error.InvalidMultiplier;
			const multiplier = (mul_bits + 1) << @intCast(mul_log);
			try tree.append(PropertyDecisionNode.leaf(predictor, predictor_offset, multiplier));
			continue;
		}
		const splitval = unpackSigned(reader.readHybridUint(kSplitValContext, br, tree_context_map));
		try tree.append(PropertyDecisionNode.split(@intCast(property), splitval, @intCast(tree.items.len + to_decode + 1), @intCast(tree.items.len + to_decode + 2)));
		to_decode += 2;
	}

	if (!reader.checkFinalState()) return error.ANSFinalStateFailed;
	return tree;
}
