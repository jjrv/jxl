const std = @import("std");

/// Reference separable scaled IDCT matching libjxl's ComputeScaledIDCT.
///
/// libjxl uses a scaled DCT where the forward transform divides by N and
/// the inverse does not. The basis vectors use alpha(0)=1, alpha(k>0)=sqrt(2).
///
/// Forward 1D: Y[k] = (1/N) * sum_n alpha(k) * cos(pi * (2n+1) * k / (2N)) * X[n]
/// Inverse 1D: X[n] = sum_k alpha(k) * cos(pi * (2n+1) * k / (2N)) * Y[k]

fn alpha(k: usize) f32 {
    return if (k == 0) 1.0 else std.math.sqrt2;
}

pub fn idct1d(comptime N: usize, input: []const f32, output: []f32) void {
    for (0..N) |n| {
        var sum: f32 = 0;
        for (0..N) |k| {
            const angle = std.math.pi * (@as(f32, @floatFromInt(2 * n + 1)) * @as(f32, @floatFromInt(k))) / @as(f32, @floatFromInt(2 * N));
            sum += alpha(k) * input[k] * @cos(angle);
        }
        output[n] = sum;
    }
}

/// Forward scaled DCT (divides by N to match libjxl).
pub fn dct1d(comptime N: usize, input: []const f32, output: []f32) void {
    for (0..N) |k| {
        var sum: f32 = 0;
        for (0..N) |n| {
            const angle = std.math.pi * (@as(f32, @floatFromInt(2 * n + 1)) * @as(f32, @floatFromInt(k))) / @as(f32, @floatFromInt(2 * N));
            sum += alpha(k) * input[n] * @cos(angle);
        }
        output[k] = sum / @as(f32, @floatFromInt(N));
    }
}

/// 2D separable IDCT: inverse along columns, then along rows.
/// coefficients and pixels are N*M contiguous arrays in row-major order.
pub fn idct2d(comptime N: usize, comptime M: usize, coefficients: []const f32, pixels: []f32, scratch: []f32) void {
    std.debug.assert(coefficients.len >= N * M);
    std.debug.assert(pixels.len >= N * M);
    std.debug.assert(scratch.len >= N * M);

    // Step 1: IDCT along columns (for each row of coefficients)
    var col_in: [N]f32 = undefined;
    var col_out: [N]f32 = undefined;
    for (0..M) |x| {
        for (0..N) |y| {
            col_in[y] = coefficients[y * M + x];
        }
        idct1d(N, &col_in, &col_out);
        for (0..N) |y| {
            scratch[y * M + x] = col_out[y];
        }
    }

    // Step 2: IDCT along rows (for each column of scratch)
    var row_in: [M]f32 = undefined;
    var row_out: [M]f32 = undefined;
    for (0..N) |y| {
        for (0..M) |x| {
            row_in[x] = scratch[y * M + x];
        }
        idct1d(M, &row_in, &row_out);
        for (0..M) |x| {
            pixels[y * M + x] = row_out[x];
        }
    }
}

/// 2D separable scaled DCT (matches libjxl forward transform).
pub fn dct2d(comptime N: usize, comptime M: usize, pixels: []const f32, coefficients: []f32, scratch: []f32) void {
    std.debug.assert(coefficients.len >= N * M);
    std.debug.assert(pixels.len >= N * M);
    std.debug.assert(scratch.len >= N * M);

    // Step 1: DCT along columns
    var col_in: [N]f32 = undefined;
    var col_out: [N]f32 = undefined;
    for (0..M) |x| {
        for (0..N) |y| {
            col_in[y] = pixels[y * M + x];
        }
        dct1d(N, &col_in, &col_out);
        for (0..N) |y| {
            scratch[y * M + x] = col_out[y];
        }
    }

    // Step 2: DCT along rows
    var row_in: [M]f32 = undefined;
    var row_out: [M]f32 = undefined;
    for (0..N) |y| {
        for (0..M) |x| {
            row_in[x] = scratch[y * M + x];
        }
        dct1d(M, &row_in, &row_out);
        for (0..M) |x| {
            coefficients[y * M + x] = row_out[x];
        }
    }
}

/// Runtime-sized 2D separable IDCT.
/// N = number of rows, M = number of columns (pixel dimensions).
/// coefficients and pixels are N*M contiguous arrays in row-major order.
/// scratch must be at least N*M elements.
pub fn idct2dRuntime(N: usize, M: usize, coefficients: []const f32, pixels: []f32, scratch: []f32, allocator: std.mem.Allocator) !void {
    std.debug.assert(coefficients.len >= N * M);
    std.debug.assert(pixels.len >= N * M);
    std.debug.assert(scratch.len >= N * M);

    // Step 1: IDCT along columns (for each row of coefficients)
    const col_in = try allocator.alloc(f32, N);
    const col_out = try allocator.alloc(f32, N);
    defer allocator.free(col_in);
    defer allocator.free(col_out);

    for (0..M) |x| {
        for (0..N) |y| {
            col_in[y] = coefficients[y * M + x];
        }
        idct1dRuntime(N, col_in, col_out);
        for (0..N) |y| {
            scratch[y * M + x] = col_out[y];
        }
    }

    // Step 2: IDCT along rows (for each column of scratch)
    const row_in = try allocator.alloc(f32, M);
    const row_out = try allocator.alloc(f32, M);
    defer allocator.free(row_in);
    defer allocator.free(row_out);

    for (0..N) |y| {
        for (0..M) |x| {
            row_in[x] = scratch[y * M + x];
        }
        idct1dRuntime(M, row_in, row_out);
        for (0..M) |x| {
            pixels[y * M + x] = row_out[x];
        }
    }
}

fn idctColumnsRuntime(N: usize, M: usize, from: []const f32, from_stride: usize, to: []f32, to_stride: usize, allocator: std.mem.Allocator) !void {
    const input = try allocator.alloc(f32, N);
    const output = try allocator.alloc(f32, N);
    defer allocator.free(input);
    defer allocator.free(output);

    for (0..M) |x| {
        for (0..N) |y| input[y] = from[y * from_stride + x];
        idct1dRuntime(N, input, output);
        for (0..N) |y| to[y * to_stride + x] = output[y];
    }
}

fn transposeRuntime(rows: usize, cols: usize, from: []const f32, from_stride: usize, to: []f32, to_stride: usize) void {
    for (0..rows) |y| {
        for (0..cols) |x| {
            to[x * to_stride + y] = from[y * from_stride + x];
        }
    }
}

pub fn jxlScaledIDCTScratchLen(rows: usize, cols: usize) usize {
    const area = rows * cols;
    return area * 2 + @max(rows, cols) * 2;
}

fn idctColumnsScratch(N: usize, M: usize, from: []const f32, from_stride: usize, to: []f32, to_stride: usize, input: []f32, output: []f32) void {
    for (0..M) |x| {
        for (0..N) |y| input[y] = from[y * from_stride + x];
        idct1dRuntimeFast(N, input[0..N], output[0..N]);
        for (0..N) |y| to[y * to_stride + x] = output[y];
    }
}

/// Scratch-backed equivalent of libjxl's ComputeScaledIDCT<ROWS, COLS>.
pub fn jxlScaledIDCTScratch(rows: usize, cols: usize, coefficients: []const f32, pixels: []f32, scratch: []f32) void {
    const area = rows * cols;
    std.debug.assert(coefficients.len >= area);
    std.debug.assert(pixels.len >= area);
    std.debug.assert(scratch.len >= jxlScaledIDCTScratchLen(rows, cols));

    const line_len = @max(rows, cols);
    const from = scratch[0..area];
    const block = scratch[area .. area * 2];
    const line_input = scratch[area * 2 .. area * 2 + line_len];
    const line_output = scratch[area * 2 + line_len .. area * 2 + line_len * 2];
    @memcpy(from, coefficients[0..area]);

    if (rows < cols) {
        transposeRuntime(rows, cols, from, cols, block, rows);
        idctColumnsScratch(cols, rows, block, rows, from, rows, line_input, line_output);
        transposeRuntime(cols, rows, from, rows, block, cols);
        idctColumnsScratch(rows, cols, block, cols, pixels, cols, line_input, line_output);
    } else {
        idctColumnsScratch(cols, rows, from, rows, block, rows, line_input, line_output);
        transposeRuntime(cols, rows, block, rows, from, cols);
        idctColumnsScratch(rows, cols, from, cols, pixels, cols, line_input, line_output);
    }
}

/// Runtime equivalent of libjxl's ComputeScaledIDCT<ROWS, COLS>.
///
/// libjxl's scaled DCT stores coefficients in a maybe-transposed layout:
/// wide blocks are row-major, while square and tall blocks keep the transposed
/// intermediate layout. This mirrors ComputeScaledIDCT's transpose schedule
/// instead of treating the coefficient array as a vanilla row-major DCT block.
pub fn jxlScaledIDCTRuntime(rows: usize, cols: usize, coefficients: []const f32, pixels: []f32, allocator: std.mem.Allocator) !void {
    const scratch = try allocator.alloc(f32, jxlScaledIDCTScratchLen(rows, cols));
    defer allocator.free(scratch);
    jxlScaledIDCTScratch(rows, cols, coefficients, pixels, scratch);
}

/// Transpose an NxM array to MxN in-place using a scratch buffer.
pub fn transpose(N: usize, M: usize, input: []const f32, output: []f32) void {
    for (0..N) |y| {
        for (0..M) |x| {
            output[x * N + y] = input[y * M + x];
        }
    }
}

/// Runtime-sized 2D separable IDCT that correctly handles transposed coefficient arrays.
///
/// libjxl stores coefficients for rectangular transforms in a transposed layout
/// where rows <= columns. This function takes the coefficient dimensions separately
/// from the pixel dimensions and applies the correct transpose order.
///
/// coeff_rows x coeff_cols: the transposed coefficient array layout.
/// pixel_rows x pixel_cols: the output pixel dimensions.
pub fn idct2dRuntimeTransposed(
    coeff_rows: usize,
    coeff_cols: usize,
    pixel_rows: usize,
    pixel_cols: usize,
    coefficients: []const f32,
    pixels: []f32,
    scratch: []f32,
    allocator: std.mem.Allocator,
) !void {
    std.debug.assert(coefficients.len >= coeff_rows * coeff_cols);
    std.debug.assert(pixels.len >= pixel_rows * pixel_cols);
    std.debug.assert(scratch.len >= @max(coeff_rows * coeff_cols, pixel_rows * pixel_cols));

    const col_in = try allocator.alloc(f32, @max(coeff_rows, coeff_cols, pixel_rows, pixel_cols));
    const col_out = try allocator.alloc(f32, @max(coeff_rows, coeff_cols, pixel_rows, pixel_cols));
    defer allocator.free(col_in);
    defer allocator.free(col_out);

    if (pixel_rows < pixel_cols) {
        // DCT8X16 case and similar: transpose first, IDCT larger, transpose back, IDCT smaller.
        // Step 1: transpose coefficients from coeff_rows x coeff_cols to coeff_cols x coeff_rows
        transpose(coeff_rows, coeff_cols, coefficients, scratch);

        // Step 2: IDCT along coeff_cols (now the rows of the transposed array)
        for (0..coeff_rows) |x| {
            for (0..coeff_cols) |y| {
                col_in[y] = scratch[y * coeff_rows + x];
            }
            idct1dRuntime(coeff_cols, col_in, col_out);
            for (0..coeff_cols) |y| {
                scratch[y * coeff_rows + x] = col_out[y];
            }
        }

        // Step 3: transpose back from coeff_cols x coeff_rows to coeff_rows x coeff_cols
        transpose(coeff_cols, coeff_rows, scratch, pixels);

        // Step 4: IDCT along coeff_rows
        for (0..coeff_cols) |x| {
            for (0..coeff_rows) |y| {
                col_in[y] = pixels[y * coeff_cols + x];
            }
            idct1dRuntime(coeff_rows, col_in, col_out);
            for (0..coeff_rows) |y| {
                pixels[y * coeff_cols + x] = col_out[y];
            }
        }
    } else {
        // DCT16X8 case and square case: IDCT smaller first, transpose, IDCT larger.
        // Step 1: IDCT along coeff_rows
        for (0..coeff_cols) |x| {
            for (0..coeff_rows) |y| {
                col_in[y] = coefficients[y * coeff_cols + x];
            }
            idct1dRuntime(coeff_rows, col_in, col_out);
            for (0..coeff_rows) |y| {
                scratch[y * coeff_cols + x] = col_out[y];
            }
        }

        // Step 2: transpose from coeff_rows x coeff_cols to coeff_cols x coeff_rows
        transpose(coeff_rows, coeff_cols, scratch, pixels);

        // Step 3: IDCT along coeff_cols (now the rows of the transposed array)
        for (0..coeff_rows) |x| {
            for (0..coeff_cols) |y| {
                col_in[y] = pixels[y * coeff_rows + x];
            }
            idct1dRuntime(coeff_cols, col_in, col_out);
            for (0..coeff_cols) |y| {
                pixels[y * coeff_rows + x] = col_out[y];
            }
        }
    }
}

fn idct1dRuntime(N: usize, input: []const f32, output: []f32) void {
    for (0..N) |n| {
        var sum: f32 = 0;
        for (0..N) |k| {
            const angle = std.math.pi * (@as(f32, @floatFromInt(2 * n + 1)) * @as(f32, @floatFromInt(k))) / @as(f32, @floatFromInt(2 * N));
            sum += alpha(k) * input[k] * @cos(angle);
        }
        output[n] = sum;
    }
}

fn idct1dRuntimeFast(N: usize, input: []const f32, output: []f32) void {
    switch (N) {
        4 => idct1dWithBasis(4, input, output),
        8 => idct1dWithBasis(8, input, output),
        16 => idct1dWithBasis(16, input, output),
        32 => idct1dWithBasis(32, input, output),
        64 => idct1dWithBasis(64, input, output),
        else => idct1dRuntime(N, input, output),
    }
}

fn idct1dWithBasis(comptime N: usize, input: []const f32, output: []f32) void {
    const Basis = struct {
        const values = makeIDCTBasis(N);
    };
    for (0..N) |n| {
        const row = Basis.values[n * N ..][0..N];
        output[n] = dotProductBasis(N, input, row);
    }
}

fn dotProductBasis(comptime N: usize, input: []const f32, basis: []const f32) f32 {
    const Vec4 = @Vector(4, f32);
    var sum: Vec4 = @splat(0.0);
    var k: usize = 0;
    while (k + 4 <= N) : (k += 4) {
        const input_vec = Vec4{ input[k], input[k + 1], input[k + 2], input[k + 3] };
        const basis_vec = Vec4{ basis[k], basis[k + 1], basis[k + 2], basis[k + 3] };
        sum += input_vec * basis_vec;
    }
    var scalar = @reduce(.Add, sum);
    while (k < N) : (k += 1) scalar += input[k] * basis[k];
    return scalar;
}

fn makeIDCTBasis(comptime N: usize) [N * N]f32 {
    @setEvalBranchQuota(N * N * 8 + 1000);
    var basis: [N * N]f32 = undefined;
    for (0..N) |n| {
        for (0..N) |k| {
            const angle = std.math.pi * (@as(f32, @floatFromInt(2 * n + 1)) * @as(f32, @floatFromInt(k))) / @as(f32, @floatFromInt(2 * N));
            basis[n * N + k] = alpha(k) * @cos(angle);
        }
    }
    return basis;
}
