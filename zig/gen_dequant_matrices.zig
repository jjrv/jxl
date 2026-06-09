const std = @import("std");

// Port of libjxl quant_weights.cc dequant matrix computation.
// Generates dequant_matrices.bin with all 17 default library tables.

const kBlockDim = 8;
const kDCTBlockSize = 64;
const kNumQuantTables = 17;
const kAlmostZero = 1e-8;

fn mult(v: f32) f32 {
    if (v > 0.0) return 1.0 + v;
    return 1.0 / (1.0 - v);
}

fn interpolate(pos: f32, max: f32, array: []const f32) f32 {
    const scaled_pos = pos * @as(f32, @floatFromInt(array.len - 1)) / max;
    const idx: usize = @intFromFloat(scaled_pos);
    if (idx + 1 >= array.len) {
        return array[array.len - 1];
    }
    const frac = scaled_pos - @as(f32, @floatFromInt(idx));
    const a = array[idx];
    const b = array[idx + 1];
    if (a <= 0) return b;
    return a * std.math.pow(f32, b / a, frac);
}

fn interpolateVec(scaled_pos: f32, array: []const f32) f32 {
    const idx: usize = @intFromFloat(scaled_pos);
    if (idx + 1 >= array.len) {
        return array[array.len - 1];
    }
    const frac = scaled_pos - @as(f32, @floatFromInt(idx));
    const a = array[idx];
    const b = array[idx + 1];
    if (a <= 0) return b;
    return a * std.math.pow(f32, b / a, frac);
}

fn getQuantWeightsDCT2(dct2weights: [3][6]f32, weights: []f32) void {
    const N = kBlockDim;
    for (0..3) |c| {
        const start = c * kDCTBlockSize;
        weights[start] = 0xBAD;
        weights[start + 1] = dct2weights[c][0];
        weights[start + 8] = dct2weights[c][0];
        weights[start + 9] = dct2weights[c][1];
        for (0..2) |y| {
            for (0..2) |x| {
                weights[start + y * N + x + 2] = dct2weights[c][2];
                weights[start + (y + 2) * N + x] = dct2weights[c][2];
            }
        }
        for (0..2) |y| {
            for (0..2) |x| {
                weights[start + (y + 2) * N + x + 2] = dct2weights[c][3];
            }
        }
        for (0..4) |y| {
            for (0..4) |x| {
                weights[start + y * N + x + 4] = dct2weights[c][4];
                weights[start + (y + 4) * N + x] = dct2weights[c][4];
            }
        }
        for (0..4) |y| {
            for (0..4) |x| {
                weights[start + (y + 4) * N + x + 4] = dct2weights[c][5];
            }
        }
    }
}

fn getQuantWeightsIdentity(idweights: [3][3]f32, weights: []f32) void {
    for (0..3) |c| {
        for (0..kDCTBlockSize) |i| {
            weights[64 * c + i] = idweights[c][0];
        }
        weights[64 * c + 1] = idweights[c][1];
        weights[64 * c + 8] = idweights[c][1];
        weights[64 * c + 9] = idweights[c][2];
    }
}

fn getQuantWeights(rows: usize, cols: usize, distance_bands: [3][16]f32, num_bands: usize, out: []f32) void {
    const kSqrt2 = std.math.sqrt2;
    for (0..3) |c| {
        var bands: [16]f32 = undefined;
        bands[0] = distance_bands[c][0];
        std.debug.assert(bands[0] >= kAlmostZero);
        for (1..num_bands) |i| {
            bands[i] = bands[i - 1] * mult(distance_bands[c][i]);
            std.debug.assert(bands[i] >= kAlmostZero);
        }
        const scale = @as(f32, @floatFromInt(num_bands - 1)) / (kSqrt2 + 1e-6);
        const rcpcol = if (cols > 1) scale / @as(f32, @floatFromInt(cols - 1)) else 0;
        const rcprow = if (rows > 1) scale / @as(f32, @floatFromInt(rows - 1)) else 0;
        for (0..rows) |y| {
            const dy = @as(f32, @floatFromInt(y)) * rcprow;
            const dy2 = dy * dy;
            for (0..cols) |x| {
                const dx = @as(f32, @floatFromInt(x)) * rcpcol;
                const distance = std.math.sqrt(dx * dx + dy2);
                const weight = if (num_bands == 1) bands[0] else interpolateVec(distance, bands[0..num_bands]);
                out[c * rows * cols + y * cols + x] = weight;
            }
        }
    }
}

const QuantMode = enum(u8) {
    library,
    id,
    dct2,
    dct4,
    dct4x8,
    afv,
    dct,
    raw,
};

const QuantEncoding = struct {
    mode: QuantMode,
    // DCT params
    dct_params: DctQuantWeightParams = .{},
    dct_params_afv_4x4: DctQuantWeightParams = .{},
    // Mode-specific weights
    idweights: [3][3]f32 = .{.{0} ** 3} ** 3,
    dct2weights: [3][6]f32 = .{.{0} ** 6} ** 3,
    dct4multipliers: [3][2]f32 = .{.{0} ** 2} ** 3,
    dct4x8multipliers: [3]f32 = .{0} ** 3,
    afv_weights: [3][9]f32 = .{.{0} ** 9} ** 3,
};

const DctQuantWeightParams = struct {
    num_distance_bands: usize = 0,
    distance_bands: [3][16]f32 = .{.{0} ** 16} ** 3,
};

fn computeQuantTable(encoding: QuantEncoding, table: []f32, table_num: usize, pos: *usize) void {
    const N = kBlockDim;
    const quant_table_idx = table_num;
    const wrows: usize = N * required_size_x[quant_table_idx];
    const wcols: usize = N * required_size_y[quant_table_idx];
    const num = wrows * wcols;

    var weights: [3 * 256 * 256]f32 = undefined;
    const weights_slice = weights[0 .. 3 * num];
    @memset(weights_slice, 0);

    switch (encoding.mode) {
        .library => unreachable,
        .id => {
            std.debug.assert(num == kDCTBlockSize);
            getQuantWeightsIdentity(encoding.idweights, weights_slice);
        },
        .dct2 => {
            std.debug.assert(num == kDCTBlockSize);
            getQuantWeightsDCT2(encoding.dct2weights, weights_slice);
        },
        .dct4 => {
            std.debug.assert(num == kDCTBlockSize);
            var weights4x4: [3 * 4 * 4]f32 = undefined;
            getQuantWeights(4, 4, encoding.dct_params.distance_bands, encoding.dct_params.num_distance_bands, &weights4x4);
            for (0..3) |c| {
                for (0..N) |y| {
                    for (0..N) |x| {
                        weights_slice[c * num + y * N + x] = weights4x4[c * 16 + (y / 2) * 4 + (x / 2)];
                    }
                }
                weights_slice[c * num + 1] /= encoding.dct4multipliers[c][0];
                weights_slice[c * num + N] /= encoding.dct4multipliers[c][0];
                weights_slice[c * num + N + 1] /= encoding.dct4multipliers[c][1];
            }
        },
        .dct4x8 => {
            std.debug.assert(num == kDCTBlockSize);
            var weights4x8: [3 * 4 * 8]f32 = undefined;
            getQuantWeights(4, 8, encoding.dct_params.distance_bands, encoding.dct_params.num_distance_bands, &weights4x8);
            for (0..3) |c| {
                for (0..N) |y| {
                    for (0..N) |x| {
                        weights_slice[c * num + y * N + x] = weights4x8[c * 32 + (y / 2) * 8 + x];
                    }
                }
                weights_slice[c * num + N] /= encoding.dct4x8multipliers[c];
            }
        },
        .dct => {
            getQuantWeights(wrows, wcols, encoding.dct_params.distance_bands, encoding.dct_params.num_distance_bands, weights_slice);
        },
        .afv => {
            std.debug.assert(num == kDCTBlockSize);
            const kFreqs = [16]f32{
                0xBAD, 0xBAD, 0.8517778890324296, 5.37778436506804,
                0xBAD, 0xBAD, 4.734747904497923, 5.449245381693219,
                1.6598270267479331, 4, 7.275749096817861, 10.423227632456525,
                2.662932286148962, 7.630657783650829, 8.962388608184032, 12.97166202570235,
            };

            var weights4x8: [3 * 4 * 8]f32 = undefined;
            getQuantWeights(4, 8, encoding.dct_params.distance_bands, encoding.dct_params.num_distance_bands, &weights4x8);
            var weights4x4: [3 * 4 * 4]f32 = undefined;
            getQuantWeights(4, 4, encoding.dct_params_afv_4x4.distance_bands, encoding.dct_params_afv_4x4.num_distance_bands, &weights4x4);

            const lo: f32 = 0.8517778890324296;
            const hi: f32 = 12.97166202570235 - lo + 1e-6;
            for (0..3) |c| {
                var bands: [4]f32 = undefined;
                bands[0] = encoding.afv_weights[c][5];
                std.debug.assert(bands[0] >= kAlmostZero);
                for (1..4) |i| {
                    bands[i] = bands[i - 1] * mult(encoding.afv_weights[c][i + 5]);
                    std.debug.assert(bands[i] >= kAlmostZero);
                }
                const start = c * 64;
                weights_slice[start] = 1; // Not used

                // Weights for (0, 1) and (1, 0)
                weights_slice[start + 1] = encoding.afv_weights[c][0];
                weights_slice[start + 8] = encoding.afv_weights[c][1];
                // AFV special weights for 3-pixel corner
                weights_slice[start + 2] = encoding.afv_weights[c][2];
                weights_slice[start + 16] = encoding.afv_weights[c][3];
                weights_slice[start + 18] = encoding.afv_weights[c][4];

                // All other AFV weights
                for (0..4) |y| {
                    for (0..4) |x| {
                        if (x < 2 and y < 2) continue;
                        const val = interpolate(kFreqs[y * 4 + x] - lo, hi, &bands);
                        weights_slice[start + (2 * y) * 8 + (2 * x)] = val;
                    }
                }

                // Put 4x8 weights in odd rows, except (1, 0)
                for (0..4) |y| {
                    for (0..8) |x| {
                        if (x == 0 and y == 0) continue;
                        weights_slice[start + (2 * y + 1) * 8 + x] = weights4x8[c * 32 + y * 8 + x];
                    }
                }
                // Put 4x4 weights in even rows / odd columns, except (0, 1)
                for (0..4) |y| {
                    for (0..4) |x| {
                        if (x == 0 and y == 0) continue;
                        weights_slice[start + (2 * y) * 8 + (2 * x + 1)] = weights4x4[c * 16 + y * 4 + x];
                    }
                }
            }
        },
        .raw => unreachable,
    }

    for (0..num * 3) |i| {
        const inv_val = weights_slice[i];
        std.debug.assert(inv_val < 1.0 / kAlmostZero);
        std.debug.assert(inv_val >= kAlmostZero);
        table[pos.* + i] = 1.0 / inv_val;
    }
    pos.* += 3 * num;
}

// Required sizes for each quant table (in units of 8x8 blocks)
const required_size_x = [kNumQuantTables]usize{ 1, 1, 1, 1, 2, 4, 1, 1, 2, 1, 1, 8, 4, 16, 8, 32, 16 };
const required_size_y = [kNumQuantTables]usize{ 1, 1, 1, 1, 2, 4, 2, 4, 4, 1, 1, 8, 8, 16, 16, 32, 32 };
const kSumRequiredXy = 2056;
pub const kTotalTableSize = kSumRequiredXy * kDCTBlockSize * 3;

fn dctParams(bands: [3][16]f32, num: usize) DctQuantWeightParams {
    var p: DctQuantWeightParams = .{};
    p.num_distance_bands = num;
    for (0..3) |c| {
        for (0..num) |i| {
            p.distance_bands[c][i] = bands[c][i];
        }
    }
    return p;
}

fn makeLibrary() [kNumQuantTables]QuantEncoding {
    var enc: [kNumQuantTables]QuantEncoding = undefined;

    // Table 0: DCT
    enc[0] = .{
        .mode = .dct,
        .dct_params = dctParams(.{
            .{ 3150.0, 0.0, -0.4, -0.4, -0.4, -2.0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 },
            .{ 560.0, 0.0, -0.3, -0.3, -0.3, -0.3, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 },
            .{ 512.0, -2.0, -1.0, 0.0, -1.0, -2.0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 },
        }, 6),
    };

    // Table 1: IDENTITY
    enc[1] = .{
        .mode = .id,
        .idweights = .{
            .{ 280.0, 3160.0, 3160.0 },
            .{ 60.0, 864.0, 864.0 },
            .{ 18.0, 200.0, 200.0 },
        },
    };

    // Table 2: DCT2X2
    enc[2] = .{
        .mode = .dct2,
        .dct2weights = .{
            .{ 3840.0, 2560.0, 1280.0, 640.0, 480.0, 300.0 },
            .{ 960.0, 640.0, 320.0, 180.0, 140.0, 120.0 },
            .{ 640.0, 320.0, 128.0, 64.0, 32.0, 16.0 },
        },
    };

    // Table 3: DCT4X4
    enc[3] = .{
        .mode = .dct4,
        .dct_params = dctParams(.{
            .{ 2200.0, 0.0, 0.0, 0.0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 },
            .{ 392.0, 0.0, 0.0, 0.0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 },
            .{ 112.0, -0.25, -0.25, -0.5, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 },
        }, 4),
        .dct4multipliers = .{
            .{ 1.0, 1.0 },
            .{ 1.0, 1.0 },
            .{ 1.0, 1.0 },
        },
    };

    // Table 4: DCT16X16
    enc[4] = .{
        .mode = .dct,
        .dct_params = dctParams(.{
            .{ 8996.8725711814115328, -1.3000777393353804, -0.49424529824571225, -0.439093774457103443, -0.6350101832695744, -0.90177264050827612, -1.6162099239887414, 0, 0, 0, 0, 0, 0, 0, 0, 0 },
            .{ 3191.48366296844234752, -0.67424582104194355, -0.80745813428471001, -0.44925837484843441, -0.35865440981033403, -0.31322389111877305, -0.37615025315725483, 0, 0, 0, 0, 0, 0, 0, 0, 0 },
            .{ 1157.50408145487200256, -2.0531423165804414, -1.4, -0.50687130033378396, -0.42708730624733904, -1.4856834539296244, -4.9209142884401604, 0, 0, 0, 0, 0, 0, 0, 0, 0 },
        }, 7),
    };

    // Table 5: DCT32X32
    enc[5] = .{
        .mode = .dct,
        .dct_params = dctParams(.{
            .{ 15718.40830982518931456, -1.025, -0.98, -0.9012, -0.4, -0.48819395464, -0.421064, -0.27, 0, 0, 0, 0, 0, 0, 0, 0 },
            .{ 7305.7636810695983104, -0.8041958212306401, -0.7633036457487539, -0.55660379990111464, -0.49785304658857626, -0.43699592683512467, -0.40180866526242109, -0.27321683125358037, 0, 0, 0, 0, 0, 0, 0, 0 },
            .{ 3803.53173721215041536, -3.060733579805728, -2.0413270132490346, -2.0235650159727417, -0.5495389509954993, -0.4, -0.4, -0.3, 0, 0, 0, 0, 0, 0, 0, 0 },
        }, 8),
    };

    // Table 6: DCT8X16
    enc[6] = .{
        .mode = .dct,
        .dct_params = dctParams(.{
            .{ 7240.7734393502, -0.7, -0.7, -0.2, -0.2, -0.2, -0.5, 0, 0, 0, 0, 0, 0, 0, 0, 0 },
            .{ 1448.15468787004, -0.5, -0.5, -0.5, -0.2, -0.2, -0.2, 0, 0, 0, 0, 0, 0, 0, 0, 0 },
            .{ 506.854140754517, -1.4, -0.2, -0.5, -0.5, -1.5, -3.6, 0, 0, 0, 0, 0, 0, 0, 0, 0 },
        }, 7),
    };

    // Table 7: DCT8X32
    enc[7] = .{
        .mode = .dct,
        .dct_params = dctParams(.{
            .{ 16283.2494710648897, -1.7812845336559429, -1.6309059012653515, -1.0382179034313539, -0.85, -0.7, -0.9, -1.2360638576849587, 0, 0, 0, 0, 0, 0, 0, 0 },
            .{ 5089.15750884921511936, -0.320049391452786891, -0.35362849922161446, -0.30340000000000003, -0.61, -0.5, -0.5, -0.6, 0, 0, 0, 0, 0, 0, 0, 0 },
            .{ 3397.77603275308720128, -0.321327362693153371, -0.34507619223117997, -0.70340000000000003, -0.9, -1.0, -1.0, -1.1754605576265209, 0, 0, 0, 0, 0, 0, 0, 0 },
        }, 8),
    };

    // Table 8: DCT16X32
    enc[8] = .{
        .mode = .dct,
        .dct_params = dctParams(.{
            .{ 13844.97076442300573, -0.97113799999999995, -0.658, -0.42026, -0.22712, -0.2206, -0.226, -0.6, 0, 0, 0, 0, 0, 0, 0, 0 },
            .{ 4798.964084220744293, -0.61125308982767057, -0.83770786552491361, -0.79014862079498627, -0.2692727459704829, -0.38272769465388551, -0.22924222653091453, -0.20719098826199578, 0, 0, 0, 0, 0, 0, 0, 0 },
            .{ 1807.236946760964614, -1.2, -1.2, -0.7, -0.7, -0.7, -0.4, -0.5, 0, 0, 0, 0, 0, 0, 0, 0 },
        }, 8),
    };

    // Table 9: DCT4X8
    enc[9] = .{
        .mode = .dct4x8,
        .dct_params = dctParams(.{
            .{ 2198.050556016380522, -0.96269623020744692, -0.76194253026666783, -0.6551140670773547, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 },
            .{ 764.3655248643528689, -0.92630200888366945, -0.9675229603596517, -0.27845290869168118, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 },
            .{ 527.107573587542228, -1.4594385811273854, -1.450082094097871593, -1.5843722511996204, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 },
        }, 4),
        .dct4x8multipliers = .{ 1.0, 1.0, 1.0 },
    };

    // Table 10: AFV0
    enc[10] = .{
        .mode = .afv,
        .dct_params = dctParams(.{
            .{ 2198.050556016380522, -0.96269623020744692, -0.76194253026666783, -0.6551140670773547, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 },
            .{ 764.3655248643528689, -0.92630200888366945, -0.9675229603596517, -0.27845290869168118, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 },
            .{ 527.107573587542228, -1.4594385811273854, -1.450082094097871593, -1.5843722511996204, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 },
        }, 4),
        .dct_params_afv_4x4 = dctParams(.{
            .{ 2200.0, 0.0, 0.0, 0.0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 },
            .{ 392.0, 0.0, 0.0, 0.0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 },
            .{ 112.0, -0.25, -0.25, -0.5, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 },
        }, 4),
        .afv_weights = .{
            .{ 3072.0, 3072.0, 256.0, 256.0, 256.0, 414.0, 0.0, 0.0, 0.0 },
            .{ 1024.0, 1024.0, 50.0, 50.0, 50.0, 58.0, 0.0, 0.0, 0.0 },
            .{ 384.0, 384.0, 12.0, 12.0, 12.0, 22.0, -0.25, -0.25, -0.25 },
        },
    };

    // Table 11: DCT64X64
    enc[11] = .{
        .mode = .dct,
        .dct_params = dctParams(.{
            .{ 0.9 * 26629.073922049845, -1.025, -0.78, -0.65012, -0.19041574084286472, -0.20819395464, -0.421064, -0.32733845535848671, 0, 0, 0, 0, 0, 0, 0, 0 },
            .{ 0.9 * 9311.3238710010046, -0.3041958212306401, -0.3633036457487539, -0.35660379990111464, -0.3443074455424403, -0.33699592683512467, -0.30180866526242109, -0.27321683125358037, 0, 0, 0, 0, 0, 0, 0, 0 },
            .{ 0.9 * 4992.2486445538634, -1.2, -1.2, -0.8, -0.7, -0.7, -0.4, -0.5, 0, 0, 0, 0, 0, 0, 0, 0 },
        }, 8),
    };

    // Table 12: DCT32X64
    enc[12] = .{
        .mode = .dct,
        .dct_params = dctParams(.{
            .{ 0.65 * 23629.073922049845, -1.025, -0.78, -0.65012, -0.19041574084286472, -0.20819395464, -0.421064, -0.32733845535848671, 0, 0, 0, 0, 0, 0, 0, 0 },
            .{ 0.65 * 8611.3238710010046, -0.3041958212306401, -0.3633036457487539, -0.35660379990111464, -0.3443074455424403, -0.33699592683512467, -0.30180866526242109, -0.27321683125358037, 0, 0, 0, 0, 0, 0, 0, 0 },
            .{ 0.65 * 4492.2486445538634, -1.2, -1.2, -0.8, -0.7, -0.7, -0.4, -0.5, 0, 0, 0, 0, 0, 0, 0, 0 },
        }, 8),
    };

    // Table 13: DCT128X128
    enc[13] = .{
        .mode = .dct,
        .dct_params = dctParams(.{
            .{ 1.8 * 26629.073922049845, -1.025, -0.78, -0.65012, -0.19041574084286472, -0.20819395464, -0.421064, -0.32733845535848671, 0, 0, 0, 0, 0, 0, 0, 0 },
            .{ 1.8 * 9311.3238710010046, -0.3041958212306401, -0.3633036457487539, -0.35660379990111464, -0.3443074455424403, -0.33699592683512467, -0.30180866526242109, -0.27321683125358037, 0, 0, 0, 0, 0, 0, 0, 0 },
            .{ 1.8 * 4992.2486445538634, -1.2, -1.2, -0.8, -0.7, -0.7, -0.4, -0.5, 0, 0, 0, 0, 0, 0, 0, 0 },
        }, 8),
    };

    // Table 14: DCT64X128
    enc[14] = .{
        .mode = .dct,
        .dct_params = dctParams(.{
            .{ 1.3 * 23629.073922049845, -1.025, -0.78, -0.65012, -0.19041574084286472, -0.20819395464, -0.421064, -0.32733845535848671, 0, 0, 0, 0, 0, 0, 0, 0 },
            .{ 1.3 * 8611.3238710010046, -0.3041958212306401, -0.3633036457487539, -0.35660379990111464, -0.3443074455424403, -0.33699592683512467, -0.30180866526242109, -0.27321683125358037, 0, 0, 0, 0, 0, 0, 0, 0 },
            .{ 1.3 * 4492.2486445538634, -1.2, -1.2, -0.8, -0.7, -0.7, -0.4, -0.5, 0, 0, 0, 0, 0, 0, 0, 0 },
        }, 8),
    };

    // Table 15: DCT256X256
    enc[15] = .{
        .mode = .dct,
        .dct_params = dctParams(.{
            .{ 3.6 * 26629.073922049845, -1.025, -0.78, -0.65012, -0.19041574084286472, -0.20819395464, -0.421064, -0.32733845535848671, 0, 0, 0, 0, 0, 0, 0, 0 },
            .{ 3.6 * 9311.3238710010046, -0.3041958212306401, -0.3633036457487539, -0.35660379990111464, -0.3443074455424403, -0.33699592683512467, -0.30180866526242109, -0.27321683125358037, 0, 0, 0, 0, 0, 0, 0, 0 },
            .{ 3.6 * 4992.2486445538634, -1.2, -1.2, -0.8, -0.7, -0.7, -0.4, -0.5, 0, 0, 0, 0, 0, 0, 0, 0 },
        }, 8),
    };

    // Table 16: DCT128X256
    enc[16] = .{
        .mode = .dct,
        .dct_params = dctParams(.{
            .{ 2.6 * 23629.073922049845, -1.025, -0.78, -0.65012, -0.19041574084286472, -0.20819395464, -0.421064, -0.32733845535848671, 0, 0, 0, 0, 0, 0, 0, 0 },
            .{ 2.6 * 8611.3238710010046, -0.3041958212306401, -0.3633036457487539, -0.35660379990111464, -0.3443074455424403, -0.33699592683512467, -0.30180866526242109, -0.27321683125358037, 0, 0, 0, 0, 0, 0, 0, 0 },
            .{ 2.6 * 4492.2486445538634, -1.2, -1.2, -0.8, -0.7, -0.7, -0.4, -0.5, 0, 0, 0, 0, 0, 0, 0, 0 },
        }, 8),
    };

    return enc;
}

pub fn computeAllTables(table: []f32) void {
    const library = makeLibrary();
    var pos: usize = 0;
    for (0..kNumQuantTables) |table_num| {
        const enc = library[table_num];
        std.debug.assert(enc.mode != .library);
        computeQuantTable(enc, table, table_num, &pos);
    }
    std.debug.assert(pos == kTotalTableSize);
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const allocator = init.gpa;

    var args = std.process.Args.Iterator.init(init.minimal.args);
    _ = args.skip();
    const output_path = args.next() orelse "dequant_matrices.bin";

    const table = try allocator.alloc(f32, kTotalTableSize);
    defer allocator.free(table);

    computeAllTables(table);

    var file = try std.Io.Dir.cwd().createFile(io, output_path, .{ .truncate = true });
    defer file.close(io);

    var write_buf: [65536]u8 = undefined;
    var file_writer = file.writer(io, &write_buf);
    const out = &file_writer.interface;

    // Write as little-endian f32
    for (table) |val| {
        const bits: u32 = @bitCast(val);
        const bytes = [4]u8{
            @truncate(bits),
            @truncate(bits >> 8),
            @truncate(bits >> 16),
            @truncate(bits >> 24),
        };
        try out.writeAll(&bytes);
    }
    try out.flush();

    var stdout_buf: [4096]u8 = undefined;
    var stdout_w = std.Io.File.stdout().writer(io, &stdout_buf);
    const stdout = &stdout_w.interface;
    try stdout.print("Wrote {s}: {d} floats = {d} bytes\n", .{ output_path, kTotalTableSize, kTotalTableSize * 4 });
    try stdout.flush();
}
