const std = @import("std");
const BitReader = @import("../BitReader.zig").BitReader;

/// Weighted predictor header (context_predict.h)
pub const WeightedHeader = struct {
	all_default: bool = true,
	p1C: i32 = 16,
	p2C: i32 = 10,
	p3Ca: i32 = 7,
	p3Cb: i32 = 7,
	p3Cc: i32 = 7,
	p3Cd: i32 = 0,
	p3Ce: i32 = 0,
	w: [4]u32 = .{ 0xd, 0xc, 0xc, 0xc },

	pub fn init(br: *BitReader) WeightedHeader {
		var header: WeightedHeader = .{};
		const all_default = br.get(bool);
		header.all_default = all_default;
		if (!all_default) {
			header.p1C = @as(i32, @intCast(br.get32(5)));
			header.p2C = @as(i32, @intCast(br.get32(5)));
			header.p3Ca = @as(i32, @intCast(br.get32(5)));
			header.p3Cb = @as(i32, @intCast(br.get32(5)));
			header.p3Cc = @as(i32, @intCast(br.get32(5)));
			header.p3Cd = @as(i32, @intCast(br.get32(5)));
			header.p3Ce = @as(i32, @intCast(br.get32(5)));
			header.w[0] = br.get32(4);
			header.w[1] = br.get32(4);
			header.w[2] = br.get32(4);
			header.w[3] = br.get32(4);
		}
		return header;
	}
};

pub const TransformId = enum(u32) {
	kRCT = 0,
	kPalette = 1,
	kSqueeze = 2,
	kInvalid = 3,
};

pub const SqueezeParams = struct {
	horizontal: bool = false,
	in_place: bool = false,
	begin_c: u32 = 0,
	num_c: u32 = 2,

	pub fn init(br: *BitReader) SqueezeParams {
		var params: SqueezeParams = .{};
		params.horizontal = br.get(bool);
		params.in_place = br.get(bool);
		params.begin_c = br.getVar32(.{ 3, 6, 10, 13 }, .{ 0, 8, 72, 1096 });
		params.num_c = br.getVar32(.{ 0, 0, 0, 4 }, .{ 1, 2, 3, 4 });
		return params;
	}
};

pub const Transform = struct {
	id: TransformId = .kInvalid,
	begin_c: u32 = 0,
	rct_type: u32 = 6,
	num_c: u32 = 3,
	nb_colors: u32 = 256,
	nb_deltas: u32 = 0,
	predictor: u32 = 0,
	squeezes: std.ArrayList(SqueezeParams) = undefined,

	pub fn init(br: *BitReader, allocator: std.mem.Allocator) !Transform {
		var transform: Transform = .{};
		const id_val = br.getVar32(.{ 0, 0, 0, 0 }, .{ 0, 1, 2, 3 });
		transform.id = @enumFromInt(id_val);
		switch (transform.id) {
			.kRCT, .kPalette => {
				transform.begin_c = br.getVar32(.{ 3, 6, 10, 13 }, .{ 0, 8, 72, 1096 });
			},
			else => {},
		}
		if (transform.id == .kRCT) {
			transform.rct_type = br.getVar32(.{ 0, 2, 4, 6 }, .{ 6, 0, 2, 10 });
			if (transform.rct_type >= 42) return error.InvalidRCT;
		}
		if (transform.id == .kPalette) {
			transform.num_c = br.getVar32(.{ 0, 0, 0, 13 }, .{ 1, 3, 4, 1 });
			transform.nb_colors = br.getVar32(.{ 8, 10, 12, 16 }, .{ 0, 256, 1280, 5376 });
			transform.nb_deltas = br.getVar32(.{ 0, 8, 10, 16 }, .{ 0, 1, 257, 1281 });
			transform.predictor = br.get32(4);
		}
		if (transform.id == .kSqueeze) {
			const num_squeezes = br.getVar32(.{ 0, 4, 6, 8 }, .{ 0, 1, 9, 41 });
			transform.squeezes = .empty;
			for (0..num_squeezes) |_| {
				try transform.squeezes.append(allocator, SqueezeParams.init(br));
			}
		}
		return transform;
	}

	pub fn deinit(self: *Transform, allocator: std.mem.Allocator) void {
		if (self.id == .kSqueeze) {
			self.squeezes.deinit(allocator);
		}
	}

	/// Meta-apply transform: update channel dimensions before decoding.
	pub fn metaApply(self: Transform, image: *ModularImage, allocator: std.mem.Allocator) !void {
		switch (self.id) {
			.kRCT => {
				const c1 = self.begin_c;
				const c2 = self.begin_c + 2;
				if (c1 >= image.channels.items.len or c2 >= image.channels.items.len or c2 < c1) {
					return error.InvalidChannelRange;
				}
				if (c1 < image.nb_meta_channels and c2 >= image.nb_meta_channels) {
					return error.InvalidMetaChannelMix;
				}
				const ch1 = image.channels.items[c1];
				for (c1 + 1..c2 + 1) |c| {
					const ch2 = image.channels.items[c];
					if (ch1.w != ch2.w or ch1.h != ch2.h or ch1.hshift != ch2.hshift or ch1.vshift != ch2.vshift) {
						return error.ChannelDimensionMismatch;
					}
				}
			},
			.kPalette => {
				const begin_c = self.begin_c;
				const end_c = self.begin_c + self.num_c - 1;
				if (begin_c >= image.channels.items.len or end_c >= image.channels.items.len or end_c < begin_c) {
					return error.InvalidChannelRange;
				}
				if (begin_c < image.nb_meta_channels and end_c >= image.nb_meta_channels) {
					return error.InvalidMetaChannelMix;
				}
				const ch1 = image.channels.items[begin_c];
				for (begin_c + 1..end_c + 1) |c| {
					const ch2 = image.channels.items[c];
					if (ch1.w != ch2.w or ch1.h != ch2.h or ch1.hshift != ch2.hshift or ch1.vshift != ch2.vshift) {
						return error.ChannelDimensionMismatch;
					}
				}
				if (begin_c >= image.nb_meta_channels) {
					image.nb_meta_channels += 1;
				} else {
					if (self.num_c <= 2) {
						image.nb_meta_channels += 2 - self.num_c;
					} else {
						image.nb_meta_channels -= self.num_c - 2;
					}
				}
				var c = end_c + 1;
				while (c > begin_c + 1) {
					c -= 1;
					const removed = image.channels.orderedRemove(c);
					if (removed.pixels) |p| allocator.free(p);
				}
				const palette_w = self.nb_colors + self.nb_deltas;
				const palette_h = self.num_c;
				try image.channels.insert(allocator, 0, .{ .w = palette_w, .h = palette_h, .hshift = -1, .vshift = -1 });
			},
			.kSqueeze => {
				return error.SqueezeNotImplemented;
			},
			.kInvalid => return error.InvalidTransform,
		}
	}

	/// Inverse apply transform to pixel data after decoding.
	pub fn inverseApply(self: Transform, image: *ModularImage, allocator: std.mem.Allocator) !void {
		switch (self.id) {
			.kPalette => try applyPalette(self, image, allocator),
			.kRCT => try applyRCT(self, image, allocator),
			else => {},
		}
	}
};

fn applyPalette(self: Transform, image: *ModularImage, allocator: std.mem.Allocator) !void {
	if (image.channels.items.len < 1) return error.InvalidPalette;
	const palette = image.channels.items[0];
	const c0 = self.begin_c + 1;
	if (c0 >= image.channels.items.len) return error.InvalidPalette;
	const nb = palette.h; // num_c
	const w = image.channels.items[c0].w;
	const h = image.channels.items[c0].h;

	if (nb < 1) return error.InvalidPalette;
	if (self.nb_deltas != 0 or self.predictor != 0) {
		return error.DeltaPaletteNotImplemented;
	}

	// Insert nb-1 new channels after c0.
	var i: usize = 1;
	while (i < nb) : (i += 1) {
		var new_ch = Channel{ .w = w, .h = h };
		new_ch.pixels = try allocator.alloc(i32, w * h);
		@memset(new_ch.pixels.?, 0);
		try image.channels.insert(allocator, c0 + i, new_ch);
	}

	const p_palette = palette.pixels orelse return error.InvalidPalette;
	const palette_w = palette.w;

	for (0..h) |y| {
		const row = y * w;
		for (0..w) |x| {
			const idx = row + x;
			var index = image.channels.items[c0].pixels.?[idx];
			if (nb == 1) {
				if (index < 0) index = 0;
				if (index >= palette_w) index = @as(i32, @intCast(palette_w - 1));
			}
			for (0..nb) |c| {
				const val = getPaletteValue(p_palette, index, c, palette_w, palette_w, @min(image.bitdepth, 24));
				image.channels.items[c0 + c].pixels.?[idx] = val;
			}
		}
	}

	// Remove palette channel (index 0).
	if (palette.pixels) |p| allocator.free(p);
	_ = image.channels.orderedRemove(0);
	if (c0 >= image.nb_meta_channels) {
		if (image.nb_meta_channels > 0) image.nb_meta_channels -= 1;
	} else if (nb <= 2) {
		image.nb_meta_channels -= 2 - nb;
	} else {
		image.nb_meta_channels += nb - 2;
	}
}

fn getPaletteValue(
	palette: []const i32,
	index_value: i32,
	c: usize,
	palette_size: usize,
	palette_stride: usize,
	bit_depth: i32,
) i32 {
	const rgb_channels = 3;
	const small_cube = 4;
	const small_cube_bits = 2;
	const large_cube = 5;
	const large_cube_offset = small_cube * small_cube * small_cube;

	if (index_value < 0) {
		const delta_palette = [_][3]i32{
			.{ 0, 0, 0 },       .{ 4, 4, 4 },       .{ 11, 0, 0 },
			.{ 0, 0, -13 },     .{ 0, -12, 0 },     .{ -10, -10, -10 },
			.{ -18, -18, -18 }, .{ -27, -27, -27 }, .{ -18, -18, 0 },
			.{ 0, 0, -32 },     .{ -32, 0, 0 },     .{ -37, -37, -37 },
			.{ 0, -32, -32 },   .{ 24, 24, 45 },    .{ 50, 50, 50 },
			.{ -45, -24, -24 }, .{ -24, -45, -45 }, .{ 0, -24, -24 },
			.{ -34, -34, 0 },   .{ -24, 0, -24 },   .{ -45, -45, -24 },
			.{ 64, 64, 64 },    .{ -32, 0, -32 },   .{ 0, -32, 0 },
			.{ -32, 0, 32 },    .{ -24, -45, -24 }, .{ 45, 24, 45 },
			.{ 24, -24, -45 },  .{ -45, -24, 24 },  .{ 80, 80, 80 },
			.{ 64, 0, 0 },      .{ 0, 0, -64 },     .{ 0, -64, -64 },
			.{ -24, -24, 45 },  .{ 96, 96, 96 },    .{ 64, 64, 0 },
			.{ 45, -24, -24 },  .{ 34, -34, 0 },    .{ 112, 112, 112 },
			.{ 24, -45, -45 },  .{ 45, 45, -24 },   .{ 0, -32, 32 },
			.{ 24, -24, 45 },   .{ 0, 96, 96 },     .{ 45, -24, 24 },
			.{ 24, -45, -24 },  .{ -24, -45, 24 },  .{ 0, -64, 0 },
			.{ 96, 0, 0 },      .{ 128, 128, 128 }, .{ 64, 0, 64 },
			.{ 144, 144, 144 }, .{ 96, 96, 0 },     .{ -36, -36, 36 },
			.{ 45, -24, -45 },  .{ 45, -45, -24 },  .{ 0, 0, -96 },
			.{ 0, 128, 128 },   .{ 0, 96, 0 },      .{ 45, 24, -45 },
			.{ -128, 0, 0 },    .{ 24, -45, 24 },   .{ -45, 24, -45 },
			.{ 64, 0, -64 },    .{ 64, -64, -64 },  .{ 96, 0, 96 },
			.{ 45, -45, 24 },   .{ 24, 45, -45 },   .{ 64, 64, -64 },
			.{ 128, 128, 0 },   .{ 0, 0, -128 },    .{ -24, 45, -45 },
		};
		if (c >= rgb_channels) return 0;
		var index = -(@as(i64, index_value) + 1);
		index = @mod(index, 1 + 2 * (@as(i64, @intCast(delta_palette.len)) - 1));
		const multiplier: i32 = if ((index & 1) == 0) -1 else 1;
		var result = delta_palette[@intCast((index + 1) >> 1)][c] * multiplier;
		if (bit_depth > 8) result *= @as(i32, 1) << @intCast(bit_depth - 8);
		return result;
	}

	var index: usize = @intCast(index_value);
	if (palette_size <= index and index < palette_size + large_cube_offset) {
		if (c >= rgb_channels) return 0;
		index -= palette_size;
		index >>= @intCast(c * small_cube_bits);
		const midpoint_shift: u5 = @intCast(if (bit_depth > 3) bit_depth - 3 else 0);
		return scalePalette(@intCast(index % small_cube), bit_depth) + (@as(i32, 1) << midpoint_shift);
	}
	if (palette_size + large_cube_offset <= index) {
		if (c >= rgb_channels) return 0;
		index -= palette_size + large_cube_offset;
		switch (c) {
			0 => {},
			1 => index /= large_cube,
			2 => index /= large_cube * large_cube,
			else => unreachable,
		}
		return scalePalette(@intCast(index % large_cube), bit_depth);
	}
	return palette[c * palette_stride + index];
}

fn scalePalette(value: i32, bit_depth: i32) i32 {
	const shift: u6 = @intCast(bit_depth);
	const max_value = (@as(i64, 1) << shift) - 1;
	return @intCast((@as(i64, value) * max_value) >> 2);
}

fn applyRCT(self: Transform, image: *ModularImage, allocator: std.mem.Allocator) !void {
	const m = self.begin_c;
	const rct_type = self.rct_type;
	if (rct_type == 0) return;

	if (m + 2 >= image.channels.items.len) return error.InvalidChannelRange;
	const w = image.channels.items[m].w;
	const h = image.channels.items[m].h;

	const permutation = rct_type / 7;
	const custom = rct_type % 7;
	const second = custom >> 1;
	const third = custom & 1;

	// Permute-only special case.
	if (custom == 0) {
		if (permutation >= 6) return error.InvalidRCT;
		// permutation: 0=RGB, 1=GBR, 2=BRG, 3=RBG, 4=GRB, 5=BGR
		// Swap channels in place using a temporary buffer approach.
		const tmp0 = try allocator.alloc(i32, w * h);
		defer allocator.free(tmp0);
		const tmp1 = try allocator.alloc(i32, w * h);
		defer allocator.free(tmp1);
		const tmp2 = try allocator.alloc(i32, w * h);
		defer allocator.free(tmp2);
		
		@memcpy(tmp0, image.channels.items[m + 0].pixels.?);
		@memcpy(tmp1, image.channels.items[m + 1].pixels.?);
		@memcpy(tmp2, image.channels.items[m + 2].pixels.?);

		const p = permutation;
		const dst0 = m + (p % 3);
		const dst1 = m + ((p + 1 + p / 3) % 3);
		const dst2 = m + ((p + 2 - p / 3) % 3);
		@memcpy(image.channels.items[dst0].pixels.?, tmp0);
		@memcpy(image.channels.items[dst1].pixels.?, tmp1);
		@memcpy(image.channels.items[dst2].pixels.?, tmp2);
		return;
	}

	for (0..h) |y| {
		const row = y * w;
		for (0..w) |x| {
			const idx = row + x;
			const First = image.channels.items[m + 0].pixels.?[idx];
			var Second = image.channels.items[m + 1].pixels.?[idx];
			var Third = image.channels.items[m + 2].pixels.?[idx];

			if (custom == 6) {
				// YCoCg
				const Y = First;
				const Co = Second;
				const Cg = Third;
				const tmp = Y - (Cg >> 1);
				const G = Cg + tmp;
				const B = tmp - (Co >> 1);
				const R = B + Co;
				image.channels.items[m + 0].pixels.?[idx] = R;
				image.channels.items[m + 1].pixels.?[idx] = G;
				image.channels.items[m + 2].pixels.?[idx] = B;
			} else {
				if (third == 1) Third = Third +% First;
				if (second == 1) {
					Second = Second +% First;
				} else if (second == 2) {
					Second = Second +% ((First +% Third) >> 1);
				}
				image.channels.items[m + 0].pixels.?[idx] = First;
				image.channels.items[m + 1].pixels.?[idx] = Second;
				image.channels.items[m + 2].pixels.?[idx] = Third;
			}
		}
	}

	// Apply permutation.
	if (permutation > 0) {
		if (permutation >= 6) return error.InvalidRCT;
		const tmp0 = try allocator.alloc(i32, w * h);
		defer allocator.free(tmp0);
		const tmp1 = try allocator.alloc(i32, w * h);
		defer allocator.free(tmp1);
		const tmp2 = try allocator.alloc(i32, w * h);
		defer allocator.free(tmp2);

		@memcpy(tmp0, image.channels.items[m + 0].pixels.?);
		@memcpy(tmp1, image.channels.items[m + 1].pixels.?);
		@memcpy(tmp2, image.channels.items[m + 2].pixels.?);

		const p = permutation;
		const dst0 = m + (p % 3);
		const dst1 = m + ((p + 1 + p / 3) % 3);
		const dst2 = m + ((p + 2 - p / 3) % 3);
		@memcpy(image.channels.items[dst0].pixels.?, tmp0);
		@memcpy(image.channels.items[dst1].pixels.?, tmp1);
		@memcpy(image.channels.items[dst2].pixels.?, tmp2);
	}
}

pub const GroupHeader = struct {
	use_global_tree: bool = false,
	wp_header: WeightedHeader = .{},
	transforms: std.ArrayList(Transform) = undefined,

	pub fn init(br: *BitReader, allocator: std.mem.Allocator) !GroupHeader {
		var header: GroupHeader = .{};
		header.use_global_tree = br.get(bool);
		header.wp_header = WeightedHeader.init(br);
		const num_transforms = br.getVar32(.{ 0, 0, 4, 8 }, .{ 0, 1, 2, 18 });
		header.transforms = .empty;
		for (0..num_transforms) |_| {
			try header.transforms.append(allocator, try Transform.init(br, allocator));
		}
		return header;
	}

	pub fn deinit(self: *GroupHeader, allocator: std.mem.Allocator) void {
		for (self.transforms.items) |*t| {
			t.deinit(allocator);
		}
		self.transforms.deinit(allocator);
	}
};

pub const Channel = struct {
	w: u32 = 0,
	h: u32 = 0,
	hshift: i32 = 0,
	vshift: i32 = 0,
	pixels: ?[]i32 = null,
};

pub const ModularImage = struct {
	channels: std.ArrayList(Channel) = undefined,
	w: u32 = 0,
	h: u32 = 0,
	bitdepth: i32 = 8,
	nb_meta_channels: usize = 0,
	allocator: std.mem.Allocator = undefined,

	pub fn init(allocator: std.mem.Allocator, iw: u32, ih: u32, bitdepth: i32, nb_chans: usize) !ModularImage {
		var image: ModularImage = .{ .w = iw, .h = ih, .bitdepth = bitdepth, .allocator = allocator };
		image.channels = .empty;
		try image.channels.resize(allocator, nb_chans);
		for (0..nb_chans) |c| {
			image.channels.items[c] = .{ .w = iw, .h = ih };
			image.channels.items[c].pixels = try allocator.alloc(i32, iw * ih);
			@memset(image.channels.items[c].pixels.?, 0);
		}
		return image;
	}

	pub fn deinit(self: *ModularImage, allocator: std.mem.Allocator) void {
		for (self.channels.items) |*ch| {
			if (ch.pixels) |p| allocator.free(p);
		}
		self.channels.deinit(allocator);
	}

	pub fn allocatePixels(self: *ModularImage, allocator: std.mem.Allocator) !void {
		for (self.channels.items) |*ch| {
			if (ch.w > 0 and ch.h > 0 and ch.pixels == null) {
				ch.pixels = try allocator.alloc(i32, ch.w * ch.h);
				@memset(ch.pixels.?, 0);
			}
		}
	}
};

/// Decode modular global data from the bitstream.
pub fn decodeModularGlobal(
	br: *BitReader,
	frame_width: u32,
	frame_height: u32,
	_: u32,
	nb_chans: usize,
	nb_extra: usize,
	allocator: std.mem.Allocator,
) !struct { header: GroupHeader, image: ModularImage } {
	var header = try GroupHeader.init(br, allocator);
	errdefer header.deinit(allocator);

	var image = try ModularImage.init(allocator, frame_width, frame_height, 8, nb_chans + nb_extra);
	errdefer image.deinit(allocator);

	for (header.transforms.items) |t| try t.metaApply(&image, allocator);

	return .{ .header = header, .image = image };
}
