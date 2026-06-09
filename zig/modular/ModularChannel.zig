const std = @import("std");
const BitReader = @import("../BitReader.zig").BitReader;
const AnsDecoder = @import("../AnsDecoder.zig");
const MaTree = @import("MaTree.zig");
const ModularGlobal = @import("ModularGlobal.zig");

const Predictor = MaTree.Predictor;
const TreeNode = MaTree.TreeNode;

/// Division lookup table for weighted predictor.
const divlookup: [64]u32 = .{
    16777216, 8388608, 5592405, 4194304, 3355443, 2796202, 2396745, 2097152,
    1864135,  1677721, 1525201, 1398101, 1290555, 1198372, 1118481, 1048576,
    986895,   932067,  883011,  838860,  798915,  762600,  729444,  699050,
    671088,   645277,  621378,  599186,  578524,  559240,  541200,  524288,
    508400,   493447,  479349,  466033,  453438,  441505,  430185,  419430,
    409200,   399457,  390167,  381300,  372827,  364722,  356962,  349525,
    342392,   335544,  328965,  322638,  316551,  310689,  305040,  299593,
    294337,   289262,  284359,  279620,  275036,  270600,  266305,  262144,
};

/// kNumPredictors for weighted predictor
const kNumWPredictors = 4;
const kPredExtraBits = 3;
const kPredictionRound = ((1 << kPredExtraBits) >> 1) - 1;

/// Clamped gradient: clamp(n + w - l, min(n, w), max(n, w))
fn clampedGradient(n: i32, w: i32, l: i32) i32 {
    const m = @min(n, w);
    const M = @max(n, w);
    const grad = @as(i32, @bitCast(@as(u32, @bitCast(n)) +% @as(u32, @bitCast(w)) -% @as(u32, @bitCast(l))));
    const grad_clamp_M = if (l < m) M else grad;
    return if (l > M) m else grad_clamp_M;
}

/// Select predictor: choose between left and top based on topleft
fn selectPredictor(left: i32, top: i32, topleft: i32) i32 {
    const wide_left: i64 = left;
    const wide_top: i64 = top;
    const wide_topleft: i64 = topleft;
    const p = wide_left + wide_top - wide_topleft;
    const pa = @abs(p - wide_left);
    const pb = @abs(p - wide_top);
    return if (pa < pb) left else top;
}

fn divTruncI32(value: i64, divisor: i64) i32 {
    return @intCast(@divTrunc(value, divisor));
}

/// Compute a single predictor value
fn predictOne(predictor: Predictor, left: i32, top: i32, toptop: i32, topleft: i32, topright: i32, leftleft: i32, toprightright: i32, wp_pred: i32) i32 {
    return switch (predictor) {
        .Zero => 0,
        .Left => left,
        .Top => top,
        .Average0 => divTruncI32(@as(i64, left) + top, 2),
        .Select => selectPredictor(left, top, topleft),
        .Gradient => clampedGradient(top, left, topleft),
        .Weighted => wp_pred,
        .TopRight => topright,
        .TopLeft => topleft,
        .LeftLeft => leftleft,
        .Average1 => divTruncI32(@as(i64, left) + topleft, 2),
        .Average2 => divTruncI32(@as(i64, topleft) + top, 2),
        .Average3 => divTruncI32(@as(i64, top) + topright, 2),
        .Average4 => divTruncI32(6 * @as(i64, top) - 2 * @as(i64, toptop) + 7 * @as(i64, left) + leftleft + toprightright + 3 * @as(i64, topright) + 8, 16),
    };
}

/// Tree lookup result
const TreeLeaf = struct {
    context: u32,
    predictor: Predictor,
    offset: i64,
    multiplier: u32,
};

/// Traverse tree using computed properties
fn treeLookup(tree: []const TreeNode, properties: []const i32) TreeLeaf {
    var node: u32 = 0;
    while (tree[node].property >= 0) {
        const prop_idx = @as(usize, @intCast(tree[node].property));
        const prop_val = properties[prop_idx];
        if (prop_val > tree[node].splitval) {
            node = tree[node].lchild;
        } else {
            node = tree[node].rchild;
        }
    }
    return .{
        .context = tree[node].lchild,
        .predictor = tree[node].predictor,
        .offset = tree[node].predictor_offset,
        .multiplier = tree[node].multiplier,
    };
}

/// Weighted predictor state
pub const WeightedState = struct {
    header: ModularGlobal.WeightedHeader,
    pred_errors: [4][]u32,
    errors: []i32,
    xsize: usize,
    last_pred: i64 = 0,
    last_predictions: [4]i64 = undefined,

    pub fn init(header: ModularGlobal.WeightedHeader, xsize: usize, ysize: usize, allocator: std.mem.Allocator) !WeightedState {
        _ = ysize;
        var state: WeightedState = .{
            .header = header,
            .pred_errors = undefined,
            .errors = undefined,
            .xsize = xsize,
        };
        const row_size = xsize + 2;
        for (0..4) |i| {
            state.pred_errors[i] = try allocator.alloc(u32, row_size * 2);
            @memset(state.pred_errors[i], 0);
        }
        state.errors = try allocator.alloc(i32, row_size * 2);
        @memset(state.errors, 0);
        return state;
    }

    pub fn deinit(self: *WeightedState, allocator: std.mem.Allocator) void {
        for (0..4) |i| {
            allocator.free(self.pred_errors[i]);
        }
        allocator.free(self.errors);
    }

    fn addBits(x: i32) i64 {
        return @as(i64, x) << kPredExtraBits;
    }

    fn errorWeight(x: u64, maxweight: u32) u32 {
        var shift = @as(i32, @intCast(std.math.log2(x + 1))) - 5;
        if (shift < 0) shift = 0;
        const idx: usize = @intCast(x >> @intCast(shift));
        return 4 + @as(u32, @intCast((@as(u64, maxweight) * divlookup[idx]) >> @intCast(shift)));
    }

    fn weightedAverage(p: *const [4]i64, w: [4]u32) i64 {
        var weights = w;
        var weight_sum: u32 = 0;
        for (0..4) |i| {
            weight_sum += weights[i];
        }
        const log_weight = std.math.log2(weight_sum);
        weight_sum = 0;
        for (0..4) |i| {
            weights[i] >>= @intCast(log_weight - 4);
            weight_sum += weights[i];
        }
        var sum: i64 = @as(i64, @intCast(weight_sum >> 1)) - 1;
        for (0..4) |i| {
            sum += p[i] * @as(i64, @intCast(weights[i]));
        }
        return (sum * @as(i64, @intCast(divlookup[weight_sum - 1]))) >> 24;
    }

    pub fn getWPProperty(self: *WeightedState, x: usize, y: usize, xsize: usize) i32 {
        const cur_row = if (y & 1 != 0) 0 else self.xsize + 2;
        const prev_row = if (y & 1 != 0) self.xsize + 2 else 0;
        const pos_N = prev_row + x;
        const pos_NE = if (x < xsize - 1) pos_N + 1 else pos_N;
        const pos_NW = if (x > 0) pos_N - 1 else pos_N;
        const teW = if (x == 0) 0 else self.errors[cur_row + x - 1];
        const teN = self.errors[pos_N];
        const teNW = self.errors[pos_NW];
        const teNE = self.errors[pos_NE];
        var p = teW;
        if (@abs(teN) > @abs(p)) p = teN;
        if (@abs(teNW) > @abs(p)) p = teNW;
        if (@abs(teNE) > @abs(p)) p = teNE;
        return p;
    }

    pub fn predict(self: *WeightedState, x: usize, y: usize, xsize: usize, N: i32, W: i32, NE: i32, NW: i32, NN: i32) i64 {
        const cur_row = if (y & 1 != 0) 0 else self.xsize + 2;
        const prev_row = if (y & 1 != 0) self.xsize + 2 else 0;
        const pos_N = prev_row + x;
        const pos_NE = if (x < xsize - 1) pos_N + 1 else pos_N;
        const pos_NW = if (x > 0) pos_N - 1 else pos_N;

        var weights: [4]u32 = undefined;
        for (0..4) |i| {
            weights[i] = self.pred_errors[i][pos_N] +% self.pred_errors[i][pos_NE] +% self.pred_errors[i][pos_NW];
            weights[i] = errorWeight(weights[i], self.header.w[i]);
        }

        const aN = addBits(N);
        const aW = addBits(W);
        const aNE = addBits(NE);
        const aNW = addBits(NW);
        const aNN = addBits(NN);

        const teW: i64 = if (x == 0) 0 else self.errors[cur_row + x - 1];
        const teN: i64 = self.errors[pos_N];
        const teNW: i64 = self.errors[pos_NW];
        const sumWN = teN + teW;
        const teNE: i64 = self.errors[pos_NE];

        const p1C: i64 = self.header.p1C;
        const p2C: i64 = self.header.p2C;
        const p3Ca: i64 = self.header.p3Ca;
        const p3Cb: i64 = self.header.p3Cb;
        const p3Cc: i64 = self.header.p3Cc;
        const p3Cd: i64 = self.header.p3Cd;
        const p3Ce: i64 = self.header.p3Ce;
        var predictions: [4]i64 = undefined;
        predictions[0] = aW + aNE - aN;
        predictions[1] = aN - (((@as(i64, sumWN) + teNE) * p1C) >> 5);
        predictions[2] = aW - (((@as(i64, sumWN) + teNW) * p2C) >> 5);
        predictions[3] = aN - ((teNW * p3Ca +
            teN * p3Cb +
            teNE * p3Cc +
            (aNN - aN) * p3Cd +
            (aNW - aW) * p3Ce) >> 5);

        self.last_predictions = predictions;
        var pred: i64 = weightedAverage(&predictions, weights);
        self.last_pred = pred;

        // Clamping (uses addBits-scale neighbors)
        if (((teN ^ teW) | (teN ^ teNW)) > 0) {
            self.last_pred = pred;
            return (pred + kPredictionRound) >> kPredExtraBits;
        }
        const mx = @max(aW, @max(aNE, aN));
        const mn = @min(aW, @min(aNE, aN));
        pred = @max(mn, @min(mx, pred));
        self.last_pred = pred;
        return (pred + kPredictionRound) >> kPredExtraBits;
    }

    pub fn updateErrors(self: *WeightedState, val: i32, x: usize, y: usize) void {
        const cur_row = if (y & 1 != 0) 0 else self.xsize + 2;
        const prev_row = if (y & 1 != 0) self.xsize + 2 else 0;
        const aval = addBits(val);
        self.errors[cur_row + x] = @truncate(self.last_pred - aval);
        for (0..4) |i| {
            const err = (@abs(self.last_predictions[i] - aval) + kPredictionRound) >> kPredExtraBits;
            self.pred_errors[i][cur_row + x] = @truncate(@as(u64, @intCast(err)));
            self.pred_errors[i][prev_row + x + 1] +%= @truncate(@as(u64, @intCast(err)));
        }
    }
};

/// Decode a single modular channel using the provided tree and ANS reader.
pub fn decodeModularChannel(
    br: *BitReader,
    reader: *AnsDecoder.ANSSymbolReader,
    context_map: []const u8,
    tree: []const TreeNode,
    channel: []i32,
    channel_w: u32,
    channel_h: u32,
    chan: usize,
    group_id: usize,
    wp_header: ModularGlobal.WeightedHeader,
    allocator: std.mem.Allocator,
) !usize {
    var symbol_count: usize = 0;
    // Precompute static properties
    const static_props = [_]i32{ @intCast(chan), @intCast(group_id) };

    // Properties array: indices 0-15 as per C++
    var properties: [16]i32 = undefined;

    // Initialize weighted predictor state if needed
    var wp_state: ?WeightedState = null;
    defer if (wp_state) |*ws| ws.deinit(allocator);

    // Check if tree uses weighted predictor state or property.
    var uses_wp = false;
    for (tree) |node| {
        if (node.property == 15 or (node.property == -1 and node.predictor == .Weighted)) {
            uses_wp = true;
            break;
        }
    }
    if (uses_wp) {
        wp_state = try WeightedState.init(wp_header, channel_w, channel_h, allocator);
    }

    for (0..channel_h) |y| {
        // Init static properties for row
        properties[0] = static_props[0];
        properties[1] = static_props[1];
        properties[2] = @intCast(y);
        properties[9] = 0; // local gradient init

        for (0..channel_w) |x| {
            // Compute neighbors
            const idx = y * channel_w + x;
            const left: i32 = if (x > 0) channel[idx - 1] else if (y > 0) channel[(y - 1) * channel_w + x] else 0;
            const top: i32 = if (y > 0) channel[(y - 1) * channel_w + x] else left;
            const topleft: i32 = if (x > 0 and y > 0) channel[(y - 1) * channel_w + (x - 1)] else left;
            const topright: i32 = if (x + 1 < channel_w and y > 0) channel[(y - 1) * channel_w + (x + 1)] else top;
            const toprightright: i32 = if (x + 2 < channel_w and y > 0) channel[(y - 1) * channel_w + (x + 2)] else topright;
            const leftleft: i32 = if (x > 1) channel[idx - 2] else left;
            const toptop: i32 = if (y > 1) channel[(y - 2) * channel_w + x] else top;

            // Compute properties (matching C++ detail::Predict)
            properties[3] = @intCast(x);
            properties[4] = @as(i32, @intCast(@abs(top)));
            properties[5] = @as(i32, @intCast(@abs(left)));
            properties[6] = top;
            properties[7] = left;
            properties[8] = left -% properties[9]; // uses previous pixel's prop[9]
            properties[9] = left +% top -% topleft;
            properties[10] = left -% topleft;
            properties[11] = topleft -% top;
            properties[12] = top -% topright;
            properties[13] = top -% toptop;
            properties[14] = left -% leftleft;

            // WP property and prediction
            var wp_pred: i32 = 0;
            if (uses_wp and wp_state != null) {
                wp_pred = @truncate(wp_state.?.predict(x, y, channel_w, top, left, topright, topleft, toptop));
                properties[15] = wp_state.?.getWPProperty(x, y, channel_w);
            }

            // Traverse tree
            const leaf = treeLookup(tree, &properties);

            // Compute prediction
            const prediction = predictOne(leaf.predictor, left, top, toptop, topleft, topright, leftleft, toprightright, wp_pred);

            // Read residual from ANS
            symbol_count += 1;
            const token = reader.readHybridUint(@intCast(leaf.context), br, context_map);
            const residual = MaTree.unpackSigned(token);

            // Compute pixel
            const pixel = @as(i32, @intCast(residual)) *% @as(i32, @intCast(leaf.multiplier)) +% @as(i32, @intCast(leaf.offset)) +% prediction;
            channel[idx] = pixel;

            // Update weighted predictor errors
            if (uses_wp and wp_state != null) {
                wp_state.?.updateErrors(pixel, x, y);
            }
        }
    }
    return symbol_count;
}
