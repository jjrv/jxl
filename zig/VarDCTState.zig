const std = @import("std");

/// Block context map for AC coefficient entropy coding.
pub const BlockCtxMap = struct {
	dc_thresholds: [3][]i32 = .{ &.{}, &.{}, &.{} },
	qf_thresholds: []u32 = &.{},
	ctx_map: []u8 = &.{},
	num_ctxs: usize = 0,
	num_dc_ctxs: usize = 1,

	pub const kDefaultCtxMap: [39]u8 = .{
		0, 1, 2, 2, 3, 3, 4, 5, 6, 6, 6, 6, 6,
		7, 8, 9, 9, 10, 11, 12, 13, 14, 14, 14, 14, 14,
		7, 8, 9, 9, 10, 11, 12, 13, 14, 14, 14, 14, 14,
	};
	pub const kNumOrders = 13;
	pub const kNonZeroBuckets = 37;
	pub const kZeroDensityContextCount = 458;
	pub const kZeroDensityContextLimit = 474;

	pub fn deinit(self: *BlockCtxMap, allocator: std.mem.Allocator) void {
		for (&self.dc_thresholds) |dt| allocator.free(dt);
		allocator.free(self.qf_thresholds);
		allocator.free(self.ctx_map);
	}

	pub fn Context(self: *const BlockCtxMap, dc_idx: usize, qf: u32, ord: usize, c: usize) usize {
		var qf_idx: usize = 0;
		for (self.qf_thresholds) |t| {
			if (qf > t) qf_idx += 1;
		}
		var idx = if (c < 2) c ^ 1 else 2;
		idx = idx * kNumOrders + ord;
		idx = idx * (self.qf_thresholds.len + 1) + qf_idx;
		idx = idx * self.num_dc_ctxs + dc_idx;
		return self.ctx_map[idx];
	}

	pub fn NonZeroContext(self: *const BlockCtxMap, non_zeros: u32, block_ctx: usize) u32 {
		var nz = non_zeros;
		if (nz >= 64) nz = 64;
		var ctx: u32 = 0;
		if (nz < 8) {
			ctx = nz;
		} else {
			ctx = 4 + nz / 2;
		}
		return ctx * @as(u32, @intCast(self.num_ctxs)) + @as(u32, @intCast(block_ctx));
	}

	pub fn ZeroDensityContextsOffset(self: *const BlockCtxMap, block_ctx: u32) u32 {
		return @as(u32, @intCast(self.num_ctxs * kNonZeroBuckets)) + kZeroDensityContextCount * block_ctx;
	}

	pub fn NumACContexts(self: *const BlockCtxMap) u32 {
		return @as(u32, @intCast(self.num_ctxs * (kNonZeroBuckets + kZeroDensityContextCount)));
	}
};

pub const Quantizer = struct {
	global_scale: u32 = 0,
	quant_dc: u32 = 0,
};

pub const ColorCorrelation = struct {
	ytox_dc: i32 = 0,
	ytob_dc: i32 = 0,
	base_correlation_x: f32 = 0.0,
	base_correlation_b: f32 = 1.0,
	ytox_map: []i8 = &.{},
	ytob_map: []i8 = &.{},
	map_w: usize = 0,
	map_h: usize = 0,
};

pub const DequantMatrices = struct {
	// libjxl defaults from kInvDCQuant in quant_weights.h.
	dc: [3]f32 = .{ 4096.0, 512.0, 256.0 },
};

/// AC strategy types (matching libjxl AcStrategy::Type)
pub const AcStrategyType = enum(u8) {
	DCT = 0,
	IDENTITY = 1,
	DCT2X2 = 2,
	DCT4X4 = 3,
	DCT16X16 = 4,
	DCT32X32 = 5,
	DCT16X8 = 6,
	DCT8X16 = 7,
	DCT32X8 = 8,
	DCT8X32 = 9,
	DCT32X16 = 10,
	DCT16X32 = 11,
	DCT4X8 = 12,
	DCT8X4 = 13,
	AFV0 = 14,
	AFV1 = 15,
	AFV2 = 16,
	AFV3 = 17,
	DCT64X64 = 18,
	DCT64X32 = 19,
	DCT32X64 = 20,
	DCT128X128 = 21,
	DCT128X64 = 22,
	DCT64X128 = 23,
	DCT256X256 = 24,
	DCT256X128 = 25,
	DCT128X256 = 26,
	kNumValidStrategies = 27,
};

/// Per-block storage for DC coefficients and metadata.
/// All arrays are sized xsize_blocks * ysize_blocks.
pub const BlockGrid = struct {
	pub const invalid_ac_strategy: u8 = 0xFF;

	// DC coefficients (dequantized float values) for 3 channels
	dc: [3][]f32 = .{ &.{}, &.{}, &.{} },
	// Quantized DC values (u8) for block context
	quant_dc: []u8 = &.{},
	// Raw quant field (i32 per block)
	raw_quant: []i32 = &.{},
	// AC strategy per block (u8)
	ac_strategy: []u8 = &.{},
	// EPF sharpness per block (u8)
	epf_sharpness: []u8 = &.{},
	// Number of non-zeros per block per channel per pass
	// Flattened as [pass][channel][y * xsize + x]
	non_zeros: [][][]i32 = &.{},

	pub fn init(allocator: std.mem.Allocator, xsize_blocks: usize, ysize_blocks: usize, num_passes: usize) !BlockGrid {
		var grid: BlockGrid = .{};
		const num_blocks = xsize_blocks * ysize_blocks;

		for (0..3) |c| {
			grid.dc[c] = try allocator.alloc(f32, num_blocks);
			@memset(grid.dc[c], 0);
		}
		grid.quant_dc = try allocator.alloc(u8, num_blocks);
		@memset(grid.quant_dc, 0);
		grid.raw_quant = try allocator.alloc(i32, num_blocks);
		@memset(grid.raw_quant, 0);
		grid.ac_strategy = try allocator.alloc(u8, num_blocks);
		@memset(grid.ac_strategy, invalid_ac_strategy);
		grid.epf_sharpness = try allocator.alloc(u8, num_blocks);
		@memset(grid.epf_sharpness, 0);

		if (num_passes > 0) {
			grid.non_zeros = try allocator.alloc([][]i32, num_passes);
			for (0..num_passes) |p| {
				grid.non_zeros[p] = try allocator.alloc([]i32, 3);
				for (0..3) |c| {
					grid.non_zeros[p][c] = try allocator.alloc(i32, num_blocks);
					@memset(grid.non_zeros[p][c], 0);
				}
			}
		}
		return grid;
	}

	pub fn deinit(self: *BlockGrid, allocator: std.mem.Allocator) void {
		for (0..3) |c| allocator.free(self.dc[c]);
		allocator.free(self.quant_dc);
		allocator.free(self.raw_quant);
		allocator.free(self.ac_strategy);
		allocator.free(self.epf_sharpness);
		for (self.non_zeros) |pass| {
			for (pass) |ch| allocator.free(ch);
			allocator.free(pass);
		}
		allocator.free(self.non_zeros);
	}
};

/// Global VarDCT state parsed from LfGlobal, DC groups, and AC Global.
pub const VarDCTGlobal = struct {
	block_ctx_map: BlockCtxMap = .{},
	quantizer: Quantizer = .{},
	color_correlation: ColorCorrelation = .{},
	dequant_matrices: DequantMatrices = .{},
	num_histograms: usize = 1,
	// Frame dimensions in blocks
	xsize_blocks: usize = 0,
	ysize_blocks: usize = 0,
	// Per-block data
	blocks: ?*BlockGrid = null,
	// Coefficient orders per pass
	coeff_orders: [][]u32 = &.{},
	// AC entropy code per pass
	ac_codes: []ANSCode = &.{},
	ac_context_maps: [][]u8 = &.{},
	used_acs: u32 = 0,

	pub fn deinit(self: *VarDCTGlobal, allocator: std.mem.Allocator) void {
		self.block_ctx_map.deinit(allocator);
		allocator.free(self.color_correlation.ytox_map);
		allocator.free(self.color_correlation.ytob_map);
		if (self.blocks) |b| {
			b.deinit(allocator);
			allocator.destroy(b);
		}
		for (self.coeff_orders) |co| allocator.free(co);
		allocator.free(self.coeff_orders);
		for (self.ac_codes) |*code| code.deinit();
		allocator.free(self.ac_codes);
		for (self.ac_context_maps) |cm| allocator.free(cm);
		allocator.free(self.ac_context_maps);
	}
};

// Need ANSCode from AnsDecoder - we'll import it in jxl.zig
const AnsDecoder = @import("AnsDecoder.zig");
const ANSCode = AnsDecoder.ANSCode;
