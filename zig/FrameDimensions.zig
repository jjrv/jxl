const std = @import("std");

const ImageHeader = @import("ImageHeader.zig").ImageHeader;
const FrameHeader = @import("FrameHeader.zig").FrameHeader;

pub const kBlockDim = 8;
pub const kGroupDim = 256;

fn divCeil(a: usize, b: usize) usize {
    return (a + b - 1) / b;
}

pub const FrameDimensions = struct {
    xsize: usize,
    ysize: usize,
    xsize_upsampled: usize,
    ysize_upsampled: usize,
    xsize_padded: usize,
    ysize_padded: usize,
    xsize_blocks: usize,
    ysize_blocks: usize,
    xsize_groups: usize,
    ysize_groups: usize,
    xsize_dc_groups: usize,
    ysize_dc_groups: usize,
    num_groups: usize,
    num_dc_groups: usize,
    group_dim: usize,
    dc_group_dim: usize,

    pub fn init(image: *const ImageHeader, frame: *const FrameHeader) FrameDimensions {
        const group_size_shift = frame.group_size_shift;
        const upsampling = frame.upsampling;
        const modular_mode = frame.encoding == .modular;

        const xsize = image.size.width;
        const ysize = image.size.height;

        var max_hshift: usize = 0;
        var max_vshift: usize = 0;
        if (frame.jpeg_upsampling) |jpu| {
            for (jpu) |v| {
                max_hshift = @max(max_hshift, v & 1);
                max_vshift = @max(max_vshift, v >> 1);
            }
        }

        const group_dim = (kGroupDim >> 1) * (@as(usize, 1) << @intCast(group_size_shift));
        const dc_group_dim = group_dim * kBlockDim;
        const xsize_upsampled = xsize;
        const ysize_upsampled = ysize;
        const frame_xsize = divCeil(xsize, upsampling);
        const frame_ysize = divCeil(ysize, upsampling);
        const xsize_blocks = divCeil(frame_xsize, kBlockDim * (@as(usize, 1) << @intCast(max_hshift))) * (@as(usize, 1) << @intCast(max_hshift));
        const ysize_blocks = divCeil(frame_ysize, kBlockDim * (@as(usize, 1) << @intCast(max_vshift))) * (@as(usize, 1) << @intCast(max_vshift));
        var xsize_padded = xsize_blocks * kBlockDim;
        var ysize_padded = ysize_blocks * kBlockDim;
        if (modular_mode) {
            xsize_padded = frame_xsize;
            ysize_padded = frame_ysize;
        }
        const xsize_groups = divCeil(frame_xsize, group_dim);
        const ysize_groups = divCeil(frame_ysize, group_dim);
        const xsize_dc_groups = divCeil(xsize_blocks, group_dim);
        const ysize_dc_groups = divCeil(ysize_blocks, group_dim);
        const num_groups = xsize_groups * ysize_groups;
        const num_dc_groups = xsize_dc_groups * ysize_dc_groups;

        return .{
            .xsize = frame_xsize,
            .ysize = frame_ysize,
            .xsize_upsampled = xsize_upsampled,
            .ysize_upsampled = ysize_upsampled,
            .xsize_padded = xsize_padded,
            .ysize_padded = ysize_padded,
            .xsize_blocks = xsize_blocks,
            .ysize_blocks = ysize_blocks,
            .xsize_groups = xsize_groups,
            .ysize_groups = ysize_groups,
            .xsize_dc_groups = xsize_dc_groups,
            .ysize_dc_groups = ysize_dc_groups,
            .num_groups = num_groups,
            .num_dc_groups = num_dc_groups,
            .group_dim = group_dim,
            .dc_group_dim = dc_group_dim,
        };
    }

    pub fn numTocEntries(self: FrameDimensions, num_passes: usize) usize {
        if (self.num_groups == 1 and num_passes == 1) return 1;
        return 2 + self.num_dc_groups + self.num_groups * num_passes;
    }
};
