const std = @import("std");

const BitReader = @import("BitReader.zig").BitReader;
const FrameDimensions = @import("FrameDimensions.zig").FrameDimensions;

pub const Toc = struct {
    sizes: []u32,
    offsets: []u64,
    permuted: bool,
    permutation: ?[]u32,

    pub fn deinit(self: *Toc, allocator: std.mem.Allocator) void {
        allocator.free(self.sizes);
        allocator.free(self.offsets);
        if (self.permutation) |perm| allocator.free(perm);
    }
};

/// F.3 TOC decoding.
/// Returns parsed TOC. The BitReader should be positioned after the FrameHeader.
pub fn readToc(br: *BitReader, allocator: std.mem.Allocator, dim: FrameDimensions, num_passes: usize) !Toc {
    const toc_entries = dim.numTocEntries(num_passes);

    const permuted = br.get(bool);

    const permutation: ?[]u32 = null;
    if (permuted) {
        // TODO: Implement ANS-based permutation decoding.
        // For now, detect and return error so we know when it's needed.
        return error.PermutedTocNotImplemented;
    }

    br.skipToByte();

    const sizes = try allocator.alloc(u32, toc_entries);
    errdefer allocator.free(sizes);

    for (0..toc_entries) |i| {
        sizes[i] = br.getVar32(.{ 10, 14, 22, 30 }, .{ 0, 1024, 17408, 4211712 });
    }

    br.skipToByte();

    const offsets = try allocator.alloc(u64, toc_entries);
    errdefer allocator.free(offsets);

    var offset: u64 = 0;
    for (0..toc_entries) |i| {
        offsets[i] = offset;
        offset += sizes[i];
    }

    if (permuted) {
        // Apply permutation to offsets and sizes.
        // (Unreachable until permutation decoding is implemented.)
    }

    return .{
        .sizes = sizes,
        .offsets = offsets,
        .permuted = permuted,
        .permutation = permutation,
    };
}
