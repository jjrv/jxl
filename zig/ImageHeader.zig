const std = @import("std");

const BitReader = @import("BitReader.zig").BitReader;
const Reader = @import("BundleReader.zig");
const tables = @import("tables.zig");

const BundleReader = Reader.BundleReader;
const some = Reader.some;
const neq = Reader.neq;
const If = Reader.If;
const Repeat = Reader.Repeat;

pub fn getName(br: *BitReader, allocator: std.mem.Allocator) !?[]u8 {
    const name_len: u16 = @truncate(br.getVar32(.{ 0, 4, 5, 10 }, .{ 0, 0, 16, 48 }));

    if (name_len == 0) return null;

    var name = try allocator.alloc(u8, name_len);
    for (0..name_len) |n| name[n] = br.get(u8);

    return name;
}

/// B.3
pub const Extensions = struct { //
    extensions: u32 = 0,
    extension_bits: ?[]u32 = null,

    pub fn init(br: *BitReader, allocator: std.mem.Allocator) !Extensions {
        var r = BundleReader(Extensions, void).init(br, allocator, null);
        errdefer r.target.deinit(allocator);

        return try r.get(.{
            .{ .extensions, .Var64 },
            .{ Repeat(.extensions), .extension_bits, .Var64 },
        });
    }

    pub fn deinit(self: *const Extensions, allocator: std.mem.Allocator) void {
        if (self.extension_bits) |bits| {
            allocator.free(bits);
        }
    }
};

/// D.1
pub const ImageHeader = struct { //
    size: SizeHeader = .{},
    metadata: ImageMetadata = .{},

    pub fn init(br: *BitReader, allocator: std.mem.Allocator) !ImageHeader {
        var r = BundleReader(ImageHeader, void).init(br, allocator, null);

        return try r.get(.{
            .{.size}, //
            .{ .metadata, .{allocator} },
        });
    }

    pub fn deinit(self: *const ImageHeader, allocator: std.mem.Allocator) void {
        self.metadata.deinit(allocator);
    }

    /// D.2
    pub const SizeHeader = struct { //
        width: u32 = 0,
        height: u32 = 0,

        pub fn init(br: *BitReader) SizeHeader {
            const div8 = br.get(bool);
            const height = getDimension(br, div8);
            const ratio = br.get(u3);

            return .{ //
                .width = if (ratio == 0) getDimension(br, div8) else applyRatio(height, ratio),
                .height = height,
            };
        }

        fn getDimension(br: *BitReader, div8: bool) u32 {
            return if (div8)
                (br.get32(5) + 1) << 3
            else
                br.getVar32(.{ 9, 13, 18, 30 }, null) + 1;
        }

        pub fn applyRatio(height: u32, ratio: u3) u32 {
            return @truncate( //
                @as(u64, height) *
                ([_]u8{ 0, 1, 6, 4, 3, 16, 5, 2 })[ratio] /
                ([_]u8{ 0, 1, 5, 3, 2, 9, 4, 1 })[ratio] //
            );
        }
    };

    /// D.3.1
    pub const ImageMetadata = struct {
        orientation: Orientation = .top_left,
        intrinsic_size: ?SizeHeader = null,
        preview: ?PreviewHeader = null,
        animation: ?AnimationHeader = null,
        bit_depth: ?BitDepth = null,
        modular_16bit_buffers: bool = true,
        num_extra: u16 = 0,
        ec_info: ?[]ExtraChannelInfo = null,
        xyb_encoded: bool = true,
        colour_encoding: ?ColourEncoding = null,
        tone_mapping: ?ToneMapping = null,
        extensions: ?Extensions = null,
        opsin_inverse_matrix: ?OpsinInverseMatrix = null,
        up2_weight: [15]f32 = tables.up2_weight,
        up4_weight: [55]f32 = tables.up4_weight,
        up8_weight: [210]f32 = tables.up8_weight,

        pub fn init(br: *BitReader, allocator: std.mem.Allocator) !ImageMetadata {
            var flags: struct { //
                all_default: bool = false,
                extra_fields: bool = false,
                have_intr_size: bool = false,
                have_preview: bool = false,
                have_animation: bool = false,
                default_m: bool = false,
                cw_mask: u3 = 0,
            } = .{};

            var r = BundleReader(ImageMetadata, @TypeOf(flags)).init(br, allocator, &flags);
            errdefer r.target.deinit(allocator);
            const custom_schema = .{
                .{.extra_fields},
                .{
                    If(.extra_fields, true), .{
                        .{.orientation}, //
                        .{.have_intr_size},
                        .{ If(.have_intr_size, true), .intrinsic_size },
                        .{.have_preview},
                        .{ If(.have_preview, true), .preview },
                        .{.have_animation},
                        .{ If(.have_animation, true), .animation },
                    },
                },
                .{.bit_depth}, //
                .{.modular_16bit_buffers},
                .{ .num_extra, .{ 0, 0, 4, 12 }, .{ 0, 1, 2, 1 } },
                .{ Repeat(.num_extra), .ec_info, .{allocator} },
                .{.xyb_encoded},
                .{.colour_encoding},
                .{ If(.extra_fields, true), .tone_mapping },
                .{ .extensions, .{allocator} },
                .{.default_m},
                .{
                    If(.default_m, false), .{ //
                        .{ If(.xyb_encoded, true), .opsin_inverse_matrix },
                        .{.cw_mask},
                        .{ If(.cw_mask, some(u3, 1)), .up2_weight },
                        .{ If(.cw_mask, some(u3, 2)), .up4_weight },
                        .{ If(.cw_mask, some(u3, 4)), .up8_weight },
                    },
                },
            };

            return try r.get(.{
                .{.all_default},
                .{ If(.all_default, false), custom_schema },
            });
        }

        pub fn deinit(self: *const ImageMetadata, allocator: std.mem.Allocator) void {
            if (self.ec_info) |ec_info| {
                for (0..self.num_extra) |n| ec_info[n].deinit(allocator);
                allocator.free(ec_info);
            }

            if (self.extensions) |extensions| extensions.deinit(allocator);
        }

        /// D.3.2
        pub const Orientation = enum(u3) { //
            top_left = 0,
            top_right = 1,
            bottom_right = 2,
            bottom_left = 3,
            left_top = 4,
            right_top = 5,
            right_bottom = 6,
            left_bottom = 7,
        };

        /// D.3.3
        pub const PreviewHeader = struct {
            width: u32 = 8,
            height: u32 = 8,

            pub fn init(br: *BitReader) PreviewHeader {
                const div8 = br.get(bool);
                const height = getDimension(br, div8);
                const ratio = br.get(u3);

                return .{ //
                    .width = if (ratio == 0) getDimension(br, div8) else SizeHeader.applyRatio(height, ratio),
                    .height = height,
                };
            }

            fn getDimension(br: *BitReader, div8: bool) u32 {
                return if (div8)
                    br.getVar32(.{ 0, 0, 5, 9 }, .{ 16, 32, 1, 33 }) << 3
                else
                    br.getVar32(.{ 6, 8, 10, 12 }, .{ 1, 65, 321, 1345 });
            }
        };

        /// D.3.4
        pub const AnimationHeader = struct { //
            tps_numerator: u32 = 0,
            tps_denominator: u16 = 0,
            num_loops: u32 = 0,
            have_timecodes: bool = false,

            pub fn init(br: *BitReader) AnimationHeader {
                var r = BundleReader(AnimationHeader, void).init(br, null, null);

                return try r.get(.{
                    .{ .tps_numerator, .{ 0, 0, 10, 30 }, .{ 100, 1000, 1, 1 } },
                    .{ .tps_denominator, .{ 0, 0, 8, 10 }, .{ 1, 1001, 1, 1 } },
                    .{ .num_loops, .{ 0, 3, 16, 32 } },
                    .{.have_timecodes},
                });
            }
        };

        /// D.3.5
        pub const BitDepth = struct { //
            bits_per_sample: u8 = 8,
            exp_bits: u8 = 0,

            pub fn init(br: *BitReader) BitDepth {
                var flags: struct { float_sample: bool = false } = .{};

                var r = BundleReader(BitDepth, @TypeOf(flags)).init(br, null, &flags);

                return try r.get(.{
                    .{.float_sample},
                    .{ If(.float_sample, true), .{
                        .{ .bits_per_sample, .{ 0, 0, 0, 6 }, .{ 32, 16, 24, 1 } },
                        .{ .exp_bits, 4, 1 },
                    } },
                    .{ If(.float_sample, false), .bits_per_sample, .{ 0, 0, 0, 6 }, .{ 8, 10, 12, 1 } },
                });
            }
        };

        /// D.3.6
        pub const ExtraChannelInfo = struct { //
            channel_type: ExtraChannelType = .alpha,
            bit_depth: ?BitDepth = null,
            dim_shift: u8 = 0,
            name: ?[]const u8 = null,
            alpha_associated: bool = false,
            red: f32 = 0,
            green: f32 = 0,
            blue: f32 = 0,
            solidity: f32 = 0,
            cfa_channel: u16 = 1,

            pub fn init(br: *BitReader, allocator: std.mem.Allocator) !ExtraChannelInfo {
                var flags: struct { d_alpha: bool = false } = .{};

                var r = BundleReader(ExtraChannelInfo, @TypeOf(flags)).init(br, null, &flags);

                var info = try r.get(.{
                    .{.d_alpha},
                    .{ If(.d_alpha, false), .{
                        .{ .channel_type, .Enum },
                        .{.bit_depth},
                        .{ .dim_shift, .{ 0, 0, 0, 3 }, .{ 0, 3, 4, 1 } },
                    } },
                });

                // TODO move to schema on lines above.
                if (!flags.d_alpha) {
                    info.name = try getName(br, allocator);

                    switch (info.channel_type) {
                        .alpha => info.alpha_associated = br.get(bool),
                        .spot_colour => {
                            info.red = br.getF16();
                            info.green = br.getF16();
                            info.blue = br.getF16();
                            info.solidity = br.getF16();
                        },
                        .cfa => {
                            info.cfa_channel = @truncate(br.getVar32(.{ 0, 2, 4, 8 }, .{ 1, 0, 3, 19 }));
                        },
                        else => {},
                    }
                }

                return info;
            }

            pub fn deinit(self: *const ExtraChannelInfo, allocator: std.mem.Allocator) void {
                if (self.name) |name| allocator.free(name);
            }

            pub const ExtraChannelType = enum(u6) { //
                alpha = 0,
                depth = 1,
                spot_colour = 2,
                selection_mask = 3,
                black = 4,
                cfa = 5,
                thermal = 6,
                non_optional = 15,
                optional = 16,
                _,
            };
        };

        /// E.2 / Table E.1
        pub const ColourEncoding = struct { //
            want_icc: bool = false,
            colour_space: ColourSpace = .rgb,
            white_point: WhitePoint = .d65,
            white: ?CustomXY = null,
            primaries: Primaries = .srgb,
            red: ?CustomXY = null,
            green: ?CustomXY = null,
            blue: ?CustomXY = null,
            tf: ?CustomTransferFunction = null,
            rendering_intent: RenderingIntent = .relative,

            pub fn init(br: *BitReader) ColourEncoding {
                var flags: struct { all_default: bool = false } = .{};

                var r = BundleReader(ColourEncoding, @TypeOf(flags)).init(br, null, &flags);
                const custom_schema = .{
                    .{.want_icc},
                    .{ .colour_space, .Enum },
                    .{
                        If(.want_icc, false), .{
                            .{
                                If(.colour_space, neq(ColourSpace, .xyb)),
                                .{
                                    .{ .white_point, .Enum },
                                    .{ If(.white_point, WhitePoint.custom), .white },
                                    .{ If(.colour_space, neq(ColourSpace, .grey)), .{
                                        .{ .primaries, .Enum },
                                        .{ If(.primaries, Primaries.custom), .{
                                            .{.red},
                                            .{.green},
                                            .{.blue},
                                        } },
                                    } },
                                    // SPEC missing not_xyb
                                    .{.tf},
                                },
                            },
                            .{ .rendering_intent, .Enum },
                        },
                    },
                };

                return try r.get(.{
                    .{.all_default}, //
                    .{ If(.all_default, false), custom_schema },
                });
            }

            /// Table E.2
            pub const CustomXY = struct {
                // TODO: Implement signed unpack, then change these to i32.
                ux: u32 = 0,
                uy: u32 = 0,

                pub fn init(br: *BitReader) CustomXY {
                    var r = BundleReader(CustomXY, void).init(br, null, null);

                    return try r.get(.{ .{.ux}, .{.uy} });
                }
            };

            /// Table E.3
            pub const ColourSpace = enum(u6) { //
                rgb = 0,
                grey = 1,
                xyb = 2,
                unknown = 3,
                _,
            };

            /// Table E.4
            pub const WhitePoint = enum(u6) { //
                d65 = 1,
                custom = 2,
                e = 10,
                dci = 11,
                _,
            };

            /// Table E.5
            pub const Primaries = enum(u6) { //
                srgb = 1,
                custom = 2,
                bt2100 = 9,
                p3 = 11,
                _,
            };

            /// Table E.7
            pub const CustomTransferFunction = struct {
                gamma: ?u32 = null,
                transfer_function: TransferFunction = .srgb,

                pub fn init(br: *BitReader) CustomTransferFunction {
                    var flags: struct { have_gamma: bool = false } = .{};

                    var r = BundleReader(CustomTransferFunction, @TypeOf(flags)).init(br, null, &flags);

                    return try r.get(.{
                        .{.have_gamma},
                        .{ If(.have_gamma, true), .gamma, 24 },
                        .{ If(.have_gamma, false), .transfer_function, .Enum },
                    });
                }

                /// Table E.6
                pub const TransferFunction = enum(u6) { //
                    bt709 = 1,
                    unknown = 2,
                    linear = 8,
                    srgb = 13,
                    pq = 16,
                    dci = 17,
                    hlg = 18,
                };
            };

            /// Table E.8
            pub const RenderingIntent = enum(u6) { //
                perceptual = 0,
                relative = 1,
                saturation = 2,
                absolute = 3,
                _,
            };
        };

        /// E.3 / Table E.9
        pub const ToneMapping = struct { //
            intensity_target: f32 = 255,
            min_nits: f32 = 0,
            relative_to_max_display: bool = false,
            linear_below: f32 = 0,

            pub fn init(br: *BitReader) ToneMapping {
                var flags: struct { all_default: bool = false } = .{};

                var r = BundleReader(ToneMapping, @TypeOf(flags)).init(br, null, &flags);

                return try r.get(.{
                    .{.all_default},
                    .{
                        If(.all_default, false), .{ //
                            .{.intensity_target},
                            .{.min_nits},
                            .{.relative_to_max_display},
                            .{.linear_below},
                        },
                    },
                });
            }
        };

        pub const OpsinInverseMatrix = struct { //
            inv_mat: [9]f32 = [_]f32{ //
                11.031566901960783,  -9.866943921568629, -0.16462299647058826,
                -3.254147380392157,  4.418770392156863,  -0.16462299647058826,
                -3.6588512862745097, 2.7129230470588235, 1.9459282392156863,
            },
            opsin_bias: [3]f32 = [_]f32{ opsin_bias_term, opsin_bias_term, opsin_bias_term },
            quant_bias: [3]f32 = [_]f32{ //
                1 - 0.05465007330715401,
                1 - 0.07005449891748593,
                1 - 0.049935103337343655,
            },
            quant_bias_numerator: f32 = 0.145,

            const opsin_bias_term = 0.0037930732552754493;

            pub fn init(br: *BitReader) OpsinInverseMatrix {
                var flags: struct { all_default: bool = false } = .{};

                var r = BundleReader(OpsinInverseMatrix, @TypeOf(flags)).init(br, null, &flags);

                return try r.get(.{
                    .{.all_default},
                    .{
                        If(.all_default, false), .{ //
                            .{.inv_mat},
                            .{.opsin_bias},
                            .{.quant_bias},
                            .{.quant_bias_numerator},
                        },
                    },
                });
            }
        };
    };
};
