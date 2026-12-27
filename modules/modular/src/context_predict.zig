//! Port of `lib/jxl/modular/encoding/context_predict.h` — context prediction
//! of the JPEG XL modular mode:
//!  * namespace weighted: Header (WeightedPredictorHeader) and State
//!    (the self-correcting weighted predictor);
//!  * FlatDecisionNode / MATreeLookup — a flat tree traversed two nodes at a time;
//!  * ClampedGradient, Select;
//!  * PrecomputeReferences — properties from previous channels;
//!  * detail.Predict with comptime modes (kUseTree/kUseWP/...) and wrappers.

const std = @import("std");
const common = @import("common.zig");
const options = @import("options.zig");
const bits = @import("bits").bits;
const image_mod = @import("image.zig");
const BitReader = @import("bits").bit_io.BitReader;
const BitWriter = @import("bits").bit_io.BitWriter;

pub const pixel_type = common.pixel_type;
pub const pixel_type_w = common.pixel_type_w;
pub const PropertyVal = options.PropertyVal;
pub const Properties = options.Properties;
pub const Predictor = options.Predictor;
pub const Channel = image_mod.Channel;
pub const Image = image_mod.Image;

pub const kNumStaticProperties = options.kNumStaticProperties;
pub const kExtraPropsPerChannel = options.kExtraPropsPerChannel;
pub const kNumNonrefProperties = options.kNumNonrefProperties;
pub const kWPProp = options.kWPProp;
pub const kGradientProp = options.kGradientProp;

// ===========================================================================
// namespace weighted
// ===========================================================================

pub const weighted = struct {
    pub const kNumPredictors = 4;
    pub const kPredExtraBits = 3;
    pub const kPredictionRound: i64 = ((1 << kPredExtraBits) >> 1) - 1;
    pub const kNumProperties = 1;

    /// Port of `weighted::Header` (WeightedPredictorHeader).
    /// Bitstream (Bundle): 1 bit all_default; otherwise 5,5,7,7,7,0,0 bits for
    /// p1C..p3Ce and 4x4 bits for w[0..3].
    pub const Header = struct {
        all_default: bool = true,
        p1C: pixel_type = 16,
        p2C: pixel_type = 10,
        p3Ca: pixel_type = 7,
        p3Cb: pixel_type = 7,
        p3Cc: pixel_type = 7,
        p3Cd: pixel_type = 0,
        p3Ce: pixel_type = 0,
        w: [kNumPredictors]u32 = .{ 0xd, 0xc, 0xc, 0xc },

        pub const defaults = Header{};

        /// Port of Bundle::Read + VisitFields.
        pub fn read(br: *BitReader) !Header {
            var h = Header{};
            // visitor->AllDefault: 1 bit; 1 = all fields default.
            h.all_default = (br.readBits(1)) != 0;
            if (h.all_default) {
                return defaults;
            }
            // All seven fields are Bits(5) (visit_p in libjxl fixes 5 bits).
            h.p1C = try visit_p(br, 16, 5);
            h.p2C = try visit_p(br, 10, 5);
            h.p3Ca = try visit_p(br, 7, 5);
            h.p3Cb = try visit_p(br, 7, 5);
            h.p3Cc = try visit_p(br, 7, 5);
            h.p3Cd = try visit_p(br, 0, 5);
            h.p3Ce = try visit_p(br, 0, 5);
            h.w[0] = @intCast(br.readBits(4));
            h.w[1] = @intCast(br.readBits(4));
            h.w[2] = @intCast(br.readBits(4));
            h.w[3] = @intCast(br.readBits(4));
            h.all_default = false;
            return h;
        }

        /// Port of Bundle::Write + VisitFields.
        pub fn write(
            self: *const Header,
            gpa: std.mem.Allocator,
            w: *BitWriter,
        ) !void {
            _ = gpa;
            const is_default = std.meta.eql(self.*, defaults);
            // all_default bit: 1 = all fields default.
            w.write(1, @intFromBool(is_default));
            if (is_default) return;
            w.write(5, @intCast(self.p1C));
            w.write(5, @intCast(self.p2C));
            w.write(5, @intCast(self.p3Ca));
            w.write(5, @intCast(self.p3Cb));
            w.write(5, @intCast(self.p3Cc));
            w.write(5, @intCast(self.p3Cd));
            w.write(5, @intCast(self.p3Ce));
            w.write(4, self.w[0]);
            w.write(4, self.w[1]);
            w.write(4, self.w[2]);
            w.write(4, self.w[3]);
        }

        fn visit_p(
            br: *BitReader,
            default_val: pixel_type,
            comptime nbits: usize,
        ) !pixel_type {
            const up: u64 = br.readBits(nbits);
            const v: pixel_type = @intCast(up);
            // With nbits == 0 the value must match the default.
            if (nbits == 0) return default_val;
            return v;
        }
    };

    /// Port of `weighted::State`.
    pub const State = struct {
        prediction: [kNumPredictors]pixel_type_w = .{ 0, 0, 0, 0 },
        /// Before removing the added bits (kPredExtraBits).
        pred: pixel_type_w = 0,
        pred_errors: [kNumPredictors][]u32 = undefined,
        @"error": []i32 = &.{},
        header: *const Header,

        // Approximation of division by 1..64: divlookup[i] = (1 << 24) / (i + 1).
        const divlookup = [64]u32{
            16777216, 8388608, 5592405, 4194304, 3355443, 2796202, 2396745, 2097152,
            1864135,  1677721, 1525201, 1398101, 1290555, 1198372, 1118481, 1048576,
            986895,   932067,  883011,  838860,  798915,  762600,  729444,  699050,
            671088,   645277,  621378,  599186,  578524,  559240,  541200,  524288,
            508400,   493447,  479349,  466033,  453438,  441505,  430185,  419430,
            409200,   399457,  390167,  381300,  372827,  364722,  356962,  349525,
            342392,   335544,  328965,  322638,  316551,  310689,  305040,  299593,
            294337,   289262,  284359,  279620,  275036,  270600,  266305,  262144,
        };

        pub fn create(
            gpa: std.mem.Allocator,
            header: *const Header,
            xsize: usize,
            ysize: usize,
        ) !State {
            _ = ysize;
            var st = State{ .header = header };
            // Extra padding to avoid out-of-bounds access;
            // room for two rows of data.
            for (&st.pred_errors) |*pe| {
                pe.* = try gpa.alloc(u32, (xsize + 2) * 2);
                @memset(pe.*, 0);
            }
            st.@"error" = try gpa.alloc(i32, (xsize + 2) * 2);
            @memset(st.@"error", 0);
            return st;
        }

        pub fn deinit(self: *State, gpa: std.mem.Allocator) void {
            for (&self.pred_errors) |pe| gpa.free(pe);
            if (self.@"error".len > 0) gpa.free(self.@"error");
        }

        inline fn addBits(x: pixel_type_w) pixel_type_w {
            // C++: static_cast<uint64_t>(x) << kPredExtraBits (the high bits
            // are dropped intentionally) — in Zig this equals wrapping multiply.
            return x *% (1 << kPredExtraBits);
        }

        /// Port of `ErrorWeight`: approximation of 4 + (maxweight << 24) / (x + 1).
        inline fn errorWeight(self: *const State, x: u64, maxweight: u32) u32 {
            _ = self;
            var shift: i32 = @intCast(bits.floorLog2Nonzero(x +% 1));
            shift -= 5;
            if (shift < 0) shift = 0;
            const shx: u6 = @intCast(@min(shift, 63));
            const shd: u5 = @intCast(@min(shift, 31));
            const di = @min(x >> shx, 63);
            return 4 +% ((maxweight *% divlookup[di]) >> shd);
        }

        /// Port of `WeightedAverage`: weighted average without division.
        /// The weights must sum to at least 16.
        inline fn weightedAverage(
            self: *const State,
            p: *const [kNumPredictors]pixel_type_w,
            w_in: [kNumPredictors]u32,
        ) pixel_type_w {
            _ = self;
            var w = w_in;
            var weight_sum: u32 = 0;
            for (w) |wi| weight_sum +%= wi;
            std.debug.assert(weight_sum > 15);
            const log_weight: u5 = @intCast(bits.floorLog2Nonzero(weight_sum)); // at least 4
            weight_sum = 0;
            for (&w) |*wi| {
                wi.* >>= log_weight - 4;
                weight_sum +%= wi.*;
            }
            // For rounding.
            var sum: pixel_type_w = @as(pixel_type_w, weight_sum >> 1) - 1;
            for (w, 0..) |wi, i| {
                sum += p[i] * @as(pixel_type_w, wi);
            }
            return (sum *% @as(pixel_type_w, divlookup[weight_sum - 1])) >> 24;
        }

        /// Port of `weighted::State::Predict<compute_properties>`.
        pub fn predict(
            self: *State,
            comptime compute_properties: bool,
            x: usize,
            y: usize,
            xsize: usize,
            N_in: pixel_type_w,
            W_in: pixel_type_w,
            NE_in: pixel_type_w,
            NW_in: pixel_type_w,
            NN_in: pixel_type_w,
            properties: ?Properties,
            offset_in: usize,
        ) pixel_type_w {
            const cur_row = if (y & 1 != 0) 0 else xsize + 2;
            const prev_row = if (y & 1 != 0) xsize + 2 else 0;
            const pos_N = prev_row + x;
            const pos_NE = if (x < xsize - 1) pos_N + 1 else pos_N;
            const pos_NW = if (x > 0) pos_N - 1 else pos_N;
            var weights: [kNumPredictors]u32 = undefined;
            for (0..kNumPredictors) |i| {
                // pred_errors[pos_N] also contains the error of pixel W;
                // pred_errors[pos_NW] — also the error of pixel WW.
                weights[i] = self.pred_errors[i][pos_N] +% self.pred_errors[i][pos_NE] +% self.pred_errors[i][pos_NW];
                weights[i] = self.errorWeight(weights[i], self.header.w[i]);
            }

            const N = addBits(N_in);
            const W = addBits(W_in);
            const NE = addBits(NE_in);
            const NW = addBits(NW_in);
            const NN = addBits(NN_in);

            const teW: pixel_type_w = if (x == 0) 0 else self.@"error"[cur_row + x - 1];
            const teN: pixel_type_w = self.@"error"[pos_N];
            const teNW: pixel_type_w = self.@"error"[pos_NW];
            const sumWN: pixel_type_w = teN +% teW;
            const teNE: pixel_type_w = self.@"error"[pos_NE];

            var offset = offset_in;
            if (compute_properties) {
                var p = teW;
                if (@abs(teN) > @abs(p)) p = teN;
                if (@abs(teNW) > @abs(p)) p = teNW;
                if (@abs(teNE) > @abs(p)) p = teNE;
                properties.?[offset] = @truncate(p);
                offset += 1;
            }

            self.prediction[0] = W +% NE -% N;
            self.prediction[1] = N -% (((sumWN +% teNE) *% @as(pixel_type_w, self.header.p1C)) >> 5);
            self.prediction[2] = W -% (((sumWN +% teNW) *% @as(pixel_type_w, self.header.p2C)) >> 5);
            self.prediction[3] =
                N -% ((teNW *% @as(pixel_type_w, self.header.p3Ca) +% teN *% @as(pixel_type_w, self.header.p3Cb) +%
                    teNE *% @as(pixel_type_w, self.header.p3Cc) +% (NN -% N) *% @as(pixel_type_w, self.header.p3Cd) +%
                    (NW -% W) *% @as(pixel_type_w, self.header.p3Ce)) >> 5);

            self.pred = self.weightedAverage(&self.prediction, weights);

            // If all three have the same sign, no clamping is needed.
            if (((teN ^ teW) | (teN ^ teNW)) > 0) {
                return (self.pred +% kPredictionRound) >> kPredExtraBits;
            }

            // Otherwise clamp to min/max of the neighboring pixels (W, NE, N).
            const mx = @max(W, @max(NE, N));
            const mn = @min(W, @min(NE, N));
            self.pred = @max(mn, @min(mx, self.pred));
            return (self.pred +% kPredictionRound) >> kPredExtraBits;
        }

        /// Port of `weighted::State::UpdateErrors`.
        pub fn updateErrors(
            self: *State,
            val_in: pixel_type_w,
            x: usize,
            y: usize,
            xsize: usize,
        ) void {
            const cur_row = if (y & 1 != 0) 0 else xsize + 2;
            const prev_row = if (y & 1 != 0) xsize + 2 else 0;
            const val = addBits(val_in);
            self.@"error"[cur_row + x] = @truncate(self.pred -% val);
            for (0..kNumPredictors) |i| {
                const err: u32 = @truncate(
                    (@abs(self.prediction[i] -% val) +% kPredictionRound) >> kPredExtraBits,
                );
                // For the prediction of the next row.
                self.pred_errors[i][cur_row + x] = err;
                // Add this pixel's error to the NE pixel's error: the effect is
                // adding this pixel's error to the E and EE pixels.
                self.pred_errors[i][prev_row + x + 1] +%= err;
            }
        }
    };
};

/// Port of `PredictorMode`: presets of the weighted predictor parameters.
pub fn predictorMode(i: usize, header: *weighted.Header) void {
    header.all_default = false;
    switch (i) {
        0 => {
            // ~ lossless16
            header.w = .{ 0xd, 0xc, 0xc, 0xc };
            header.p1C = 16;
            header.p2C = 10;
            header.p3Ca = 7;
            header.p3Cb = 7;
            header.p3Cc = 7;
            header.p3Cd = 0;
            header.p3Ce = 0;
        },
        1 => {
            // ~ default lossless8
            header.w = .{ 0xd, 0xc, 0xc, 0xb };
            header.p1C = 8;
            header.p2C = 8;
            header.p3Ca = 4;
            header.p3Cb = 0;
            header.p3Cc = 3;
            header.p3Cd = 23;
            header.p3Ce = 2;
        },
        2 => {
            // ~ west lossless8
            header.w = .{ 0xd, 0xc, 0xd, 0xc };
            header.p1C = 10;
            header.p2C = 9;
            header.p3Ca = 7;
            header.p3Cb = 0;
            header.p3Cc = 0;
            header.p3Cd = 16;
            header.p3Ce = 9;
        },
        3 => {
            // ~ north lossless8
            header.w = .{ 0xd, 0xd, 0xc, 0xc };
            header.p1C = 16;
            header.p2C = 8;
            header.p3Ca = 0;
            header.p3Cb = 16;
            header.p3Cc = 0;
            header.p3Cd = 23;
            header.p3Ce = 0;
        },
        else => {
            // something else, because why not
            header.w = .{ 0xd, 0xc, 0xc, 0xc };
            header.p1C = 10;
            header.p2C = 10;
            header.p3Ca = 5;
            header.p3Cb = 5;
            header.p3Cc = 5;
            header.p3Cd = 12;
            header.p3Ce = 4;
        },
    }
}

/// Port of `PredictorHasWeighted`.
pub fn predictorHasWeighted(predictor: Predictor) bool {
    return switch (predictor) {
        .zero, .left, .top, .average0, .select, .gradient => false,
        .weighted => true,
        .top_right, .top_left, .left_left => false,
        .average1, .average2, .average3, .average4 => false,
        .best, .variable => true,
        _ => false,
    };
}

// ===========================================================================
// Flat tree
// ===========================================================================

/// Port of `FlatDecisionNode`: stores a node and its two child nodes at once
/// (two tree levels per check), which significantly reduces the number of branches.
pub const FlatDecisionNode = struct {
    /// Property + splitval of the upper node.
    property0: i32 = -1, // -1 for a leaf
    predictor: Predictor = .zero,
    splitval0: PropertyVal = 0,
    /// Property+splitval of the two child nodes (for a leaf: multiplier).
    splitvals: [2]PropertyVal = .{ 0, 0 },
    multiplier: u32 = 1,
    /// childID is the index of the child; for a leaf — the context id.
    childID: u32 = 0,
    properties: [2]i16 = .{ 0, 0 },
    predictor_offset: i32 = 0,
};

pub const FlatTree = std.ArrayList(FlatDecisionNode);

/// Port of `MATreeLookup`.
pub const MATreeLookup = struct {
    nodes: []const FlatDecisionNode,

    pub fn init(tree: []const FlatDecisionNode) MATreeLookup {
        return .{ .nodes = tree };
    }

    pub const LookupResult = struct {
        context: u32,
        predictor: Predictor,
        offset: i32,
        multiplier: u32,
    };

    /// Port of `Lookup` with TRAVERSE_THE_TREE unrolling: two tree levels
    /// are processed per iteration.
    pub fn lookup(
        self: *const MATreeLookup,
        properties: Properties,
    ) LookupResult {
        var pos: u32 = 0;
        while (true) {
            // First node.
            {
                const node = self.nodes[pos];
                if (node.property0 < 0) {
                    return .{
                        .context = node.childID,
                        .predictor = node.predictor,
                        .offset = node.predictor_offset,
                        .multiplier = node.multiplier,
                    };
                }
                const p0 = properties[@intCast(node.property0)] <= node.splitval0;
                const off0: u32 = @intFromBool(
                    properties[@intCast(node.properties[0])] <= node.splitvals[0],
                );
                const off1: u32 = 2 | @as(
                    u32,
                    @intFromBool(
                        properties[@intCast(node.properties[1])] <= node.splitvals[1],
                    ),
                );
                pos = node.childID + (if (p0) off1 else off0);
            }
            // Second node.
            {
                const node = self.nodes[pos];
                if (node.property0 < 0) {
                    return .{
                        .context = node.childID,
                        .predictor = node.predictor,
                        .offset = node.predictor_offset,
                        .multiplier = node.multiplier,
                    };
                }
                const p0 = properties[@intCast(node.property0)] <= node.splitval0;
                const off0: u32 = @intFromBool(
                    properties[@intCast(node.properties[0])] <= node.splitvals[0],
                );
                const off1: u32 = 2 | @as(
                    u32,
                    @intFromBool(
                        properties[@intCast(node.properties[1])] <= node.splitvals[1],
                    ),
                );
                pos = node.childID + (if (p0) off1 else off0);
            }
        }
    }
};

// ===========================================================================
// Properties
// ===========================================================================

/// Port of `ClampedGradient`: clamps the gradient to min/max(n, w) (l is
/// taken into account implicitly). Intermediate arithmetic is uint32 with
/// wrapping, as in C++.
pub inline fn clampedGradient(n: i32, w: i32, l: i32) i32 {
    const m = @min(n, w);
    const M = @max(n, w);
    // grad = n + w - l (with wrapping; the result in [m, M] does not overflow).
    const grad: i32 = @bitCast(
        @as(u32, @bitCast(n)) +% @as(u32, @bitCast(w)) -% @as(u32, @bitCast(l)),
    );
    const grad_clamp_M: i32 = if (l < m) M else grad;
    return if (l > M) m else grad_clamp_M;
}

/// Port of `Select`.
pub inline fn select(
    a: pixel_type_w,
    b: pixel_type_w,
    c: pixel_type_w,
) pixel_type_w {
    const p = a + b - c;
    const pa = @abs(p - a);
    const pb = @abs(p - b);
    return if (pa < pb) a else b;
}

/// Port of `PrecomputeReferences`: fills the properties from previous channels
/// (|v|, v, |v-pred|, v-pred for each suitable channel).
pub fn precomputeReferences(
    ch: *const Channel,
    y: usize,
    img: *const Image,
    i: usize,
    references: *Channel,
) void {
    image_mod.zeroFillImage(&references.plane);
    var offset: usize = 0;
    const num_extra_props = references.w;
    const ci = &img.channels.items[i];
    var j: i64 = @as(i64, @intCast(i)) - 1;
    while (j >= 0 and offset < num_extra_props) : (j -= 1) {
        const cj = &img.channels.items[@intCast(j)];
        if (cj.w != ci.w or cj.h != ci.h) continue;
        if (cj.hshift != ci.hshift) continue;
        if (cj.vshift != ci.vshift) continue;
        const rpp = cj.row(y);
        const rpprev = cj.row(if (y != 0) y - 1 else 0);
        for (0..ch.w) |x| {
            const v: pixel_type_w = rpp[x];
            const base = references.plane.row(x);
            base[offset + 0] = @intCast(@abs(v));
            base[offset + 1] = @intCast(v);
            const vleft: pixel_type_w = if (x != 0) rpp[x - 1] else 0;
            const vtop: pixel_type_w = if (y != 0) rpprev[x] else vleft;
            const vtopleft: pixel_type_w = if (x != 0 and y != 0)
                rpprev[x - 1]
            else
                vleft;
            const vpredicted = clampedGradient(
                @intCast(vleft),
                @intCast(vtop),
                @intCast(vtopleft),
            );
            base[offset + 2] = @intCast(@abs(v - vpredicted));
            base[offset + 3] = @intCast(v - vpredicted);
        }
        offset += kExtraPropsPerChannel;
    }
}

/// Port of `PredictionResult`.
pub const PredictionResult = struct {
    context: i32 = 0,
    guess: pixel_type_w = 0,
    predictor: Predictor = .zero,
    multiplier: i32 = 1,
};

/// Port of `InitPropsRow`.
pub fn initPropsRow(
    p: Properties,
    static_props: *const [kNumStaticProperties]pixel_type,
    y: i32,
) void {
    for (0..kNumStaticProperties) |i| {
        p[i] = static_props[i];
    }
    p[2] = y;
    p[9] = 0; // local gradient
}

// ===========================================================================
// detail::Predict
// ===========================================================================

pub const detail = struct {
    pub const kUseTree: u32 = 1;
    pub const kUseWP: u32 = 2;
    pub const kForceComputeProperties: u32 = 4;
    pub const kAllPredictions: u32 = 8;
    pub const kNoEdgeCases: u32 = 16;

    /// Port of `PredictOne`.
    pub inline fn predictOne(
        p: Predictor,
        left: pixel_type_w,
        top: pixel_type_w,
        toptop: pixel_type_w,
        topleft: pixel_type_w,
        topright: pixel_type_w,
        leftleft: pixel_type_w,
        toprightright: pixel_type_w,
        wp_pred: pixel_type_w,
    ) pixel_type_w {
        switch (p) {
            .zero => return 0,
            .left => return left,
            .top => return top,
            .select => return select(left, top, topleft),
            .weighted => return wp_pred,
            .gradient => return clampedGradient(
                @truncate(left),
                @truncate(top),
                @truncate(topleft),
            ),
            .top_left => return topleft,
            .top_right => return topright,
            .left_left => return leftleft,
            .average0 => return @divTrunc(left + top, 2),
            .average1 => return @divTrunc(left + topleft, 2),
            .average2 => return @divTrunc(topleft + top, 2),
            .average3 => return @divTrunc(top + topright, 2),
            .average4 => return @divTrunc(
                6 * top -
                    2 * toptop +
                    7 * left +
                    1 * leftleft +
                    1 * toprightright +
                    3 * topright +
                    8,
                16,
            ),
            else => return 0,
        }
    }

    /// Port of `detail::Predict<mode>`.
    /// Instead of the `pp` pointer, a plane and coordinates are passed in.
    pub fn predict(
        comptime mode: u32,
        p: ?Properties,
        w: usize,
        plane: *const image_mod.Plane(pixel_type),
        x: usize,
        y: usize,
        predictor_in: Predictor,
        lookup: ?*const MATreeLookup,
        references: ?*const Channel,
        wp_state: ?*weighted.State,
        predictions: ?[]pixel_type_w,
    ) PredictionResult {
        const compute_properties = (mode & kUseTree) != 0 or
            (mode & kForceComputeProperties) != 0;
        const nec = (mode & kNoEdgeCases) != 0;
        var offset: usize = 3; // 2 static properties + y

        const cur = plane.row(y);
        // Neighboring rows: with nec the contract guarantees y > 1, x > 1.
        const prev: []const pixel_type = if (!nec and y == 0) cur else plane.row(y -| 1);
        const prev2: []const pixel_type = if (!nec and y < 2) prev else plane.row(y -| 2);

        const left: pixel_type_w = if (nec or x != 0)
            cur[x - 1]
        else
            (if (y != 0) prev[x] else 0);
        const top: pixel_type_w = if (nec or y != 0) prev[x] else left;
        const topleft: pixel_type_w = if (nec or (x != 0 and y != 0))
            prev[x - 1]
        else
            left;
        const topright: pixel_type_w = if (nec or (x + 1 < w and y != 0))
            prev[x + 1]
        else
            top;
        const leftleft: pixel_type_w = if (nec or x > 1) cur[x - 2] else left;
        const toptop: pixel_type_w = if (nec or y > 1) prev2[x] else top;
        const toprightright: pixel_type_w = if (nec or (x + 2 < w and y != 0))
            prev[x + 2]
        else
            topright;

        if (compute_properties) {
            // Location
            p.?[offset] = @intCast(x);
            offset += 1;
            // Neighbors (C++ stores pixel_type_w into pixel_type — truncation)
            p.?[offset] = @truncate(if (top > 0) top else -top);
            offset += 1;
            p.?[offset] = @truncate(if (left > 0) left else -left);
            offset += 1;
            p.?[offset] = @truncate(top);
            offset += 1;
            p.?[offset] = @truncate(left);
            offset += 1;
            // Local gradient (uses the old value of p[9]).
            p.?[offset] = @truncate(left -% p.?[offset + 1]);
            offset += 1;
            // Local gradient
            p.?[offset] = @truncate(left +% top -% topleft);
            offset += 1;
            // FFV1 context properties
            p.?[offset] = @truncate(left -% topleft);
            offset += 1;
            p.?[offset] = @truncate(topleft -% top);
            offset += 1;
            p.?[offset] = @truncate(top -% topright);
            offset += 1;
            p.?[offset] = @truncate(top -% toptop);
            offset += 1;
            p.?[offset] = @truncate(left -% leftleft);
            offset += 1;
        }

        var wp_pred: pixel_type_w = 0;
        if ((mode & kUseWP) != 0) {
            wp_pred = wp_state.?.predict(
                compute_properties,
                x,
                y,
                w,
                top,
                left,
                topright,
                topleft,
                toptop,
                p,
                offset,
            );
        }
        if (compute_properties) {
            offset += 1; // weighted::kNumProperties
            // Extra properties from reference channels. The NEC paths
            // copy these too: trees can split on reference properties
            // (any codestream written by cjxl -e 11, and this encoder's
            // effort-11 attempts), so the property slots >= kNumNonref
            // are live for the tree lookup and the training gather
            // alike — the pre-effort-11 "training never reads them"
            // assumption no longer holds.
            const refs = references.?;
            if (refs.w > 0) {
                const rp = refs.plane.row(x);
                for (0..refs.w) |i| {
                    p.?[offset] = rp[i];
                    offset += 1;
                }
            }
        }
        var result = PredictionResult{};
        var predictor = predictor_in;
        if ((mode & kUseTree) != 0) {
            const lr = lookup.?.lookup(p.?);
            result.context = @intCast(lr.context);
            result.guess = lr.offset;
            result.multiplier = @intCast(lr.multiplier);
            predictor = lr.predictor;
        }
        if ((mode & kAllPredictions) != 0) {
            for (0..options.kNumModularPredictors) |i| {
                predictions.?[i] = predictOne(
                    @enumFromInt(@as(u8, @intCast(i))),
                    left,
                    top,
                    toptop,
                    topleft,
                    topright,
                    leftleft,
                    toprightright,
                    wp_pred,
                );
            }
        }
        result.guess += predictOne(
            predictor,
            left,
            top,
            toptop,
            topleft,
            topright,
            leftleft,
            toprightright,
            wp_pred,
        );
        result.predictor = predictor;

        return result;
    }
};

// ===========================================================================
// Wrappers (Predict* interface from context_predict.h)
// ===========================================================================

pub fn predictNoTreeNoWP(
    w: usize,
    plane: *const image_mod.Plane(pixel_type),
    x: usize,
    y: usize,
    predictor: Predictor,
) PredictionResult {
    return detail.predict(
        0,
        null,
        w,
        plane,
        x,
        y,
        predictor,
        null,
        null,
        null,
        null,
    );
}

pub fn predictNoTreeWP(
    w: usize,
    plane: *const image_mod.Plane(pixel_type),
    x: usize,
    y: usize,
    predictor: Predictor,
    wp_state: *weighted.State,
) PredictionResult {
    return detail.predict(
        detail.kUseWP,
        null,
        w,
        plane,
        x,
        y,
        predictor,
        null,
        null,
        wp_state,
        null,
    );
}

pub fn predictTreeNoWP(
    p: Properties,
    w: usize,
    plane: *const image_mod.Plane(pixel_type),
    x: usize,
    y: usize,
    tree_lookup: *const MATreeLookup,
    references: *const Channel,
) PredictionResult {
    return detail.predict(
        detail.kUseTree,
        p,
        w,
        plane,
        x,
        y,
        .zero,
        tree_lookup,
        references,
        null,
        null,
    );
}

/// Only for y > 1, x > 1, x < w-2 and empty references.
pub fn predictTreeNoWPNEC(
    p: Properties,
    w: usize,
    plane: *const image_mod.Plane(pixel_type),
    x: usize,
    y: usize,
    tree_lookup: *const MATreeLookup,
    references: *const Channel,
) PredictionResult {
    return detail.predict(
        detail.kUseTree | detail.kNoEdgeCases,
        p,
        w,
        plane,
        x,
        y,
        .zero,
        tree_lookup,
        references,
        null,
        null,
    );
}

pub fn predictTreeWP(
    p: Properties,
    w: usize,
    plane: *const image_mod.Plane(pixel_type),
    x: usize,
    y: usize,
    tree_lookup: *const MATreeLookup,
    references: *const Channel,
    wp_state: *weighted.State,
) PredictionResult {
    return detail.predict(
        detail.kUseTree | detail.kUseWP,
        p,
        w,
        plane,
        x,
        y,
        .zero,
        tree_lookup,
        references,
        wp_state,
        null,
    );
}

pub fn predictTreeWPNEC(
    p: Properties,
    w: usize,
    plane: *const image_mod.Plane(pixel_type),
    x: usize,
    y: usize,
    tree_lookup: *const MATreeLookup,
    references: *const Channel,
    wp_state: *weighted.State,
) PredictionResult {
    return detail.predict(
        detail.kUseTree | detail.kUseWP | detail.kNoEdgeCases,
        p,
        w,
        plane,
        x,
        y,
        .zero,
        tree_lookup,
        references,
        wp_state,
        null,
    );
}

pub fn predictLearn(
    p: Properties,
    w: usize,
    plane: *const image_mod.Plane(pixel_type),
    x: usize,
    y: usize,
    predictor: Predictor,
    references: *const Channel,
    wp_state: *weighted.State,
) PredictionResult {
    return detail.predict(
        detail.kForceComputeProperties | detail.kUseWP,
        p,
        w,
        plane,
        x,
        y,
        predictor,
        null,
        references,
        wp_state,
        null,
    );
}

pub fn predictLearnAll(
    p: Properties,
    w: usize,
    plane: *const image_mod.Plane(pixel_type),
    x: usize,
    y: usize,
    references: *const Channel,
    wp_state: *weighted.State,
    predictions: []pixel_type_w,
) void {
    _ = detail.predict(
        detail.kForceComputeProperties | detail.kUseWP | detail.kAllPredictions,
        p,
        w,
        plane,
        x,
        y,
        .zero,
        null,
        references,
        wp_state,
        predictions,
    );
}

/// No-edge-cases form of `predictLearnAll` (valid for x > 1, x + 2 < w,
/// y > 1). The skipped edge fallbacks never trigger there, so the
/// computed properties (reference channels included) are identical to
/// the general path on interior pixels.
pub fn predictLearnAllNEC(
    p: Properties,
    w: usize,
    plane: *const image_mod.Plane(pixel_type),
    x: usize,
    y: usize,
    references: *const Channel,
    wp_state: *weighted.State,
    predictions: []pixel_type_w,
) void {
    _ = detail.predict(
        detail.kForceComputeProperties | detail.kUseWP | detail.kAllPredictions | detail.kNoEdgeCases,
        p,
        w,
        plane,
        x,
        y,
        .zero,
        null,
        references,
        wp_state,
        predictions,
    );
}

pub fn predictLearnNEC(
    p: Properties,
    w: usize,
    plane: *const image_mod.Plane(pixel_type),
    x: usize,
    y: usize,
    predictor: Predictor,
    references: *const Channel,
    wp_state: *weighted.State,
) PredictionResult {
    return detail.predict(
        detail.kForceComputeProperties | detail.kUseWP | detail.kNoEdgeCases,
        p,
        w,
        plane,
        x,
        y,
        predictor,
        null,
        references,
        wp_state,
        null,
    );
}

pub fn predictAllNoWP(
    w: usize,
    plane: *const image_mod.Plane(pixel_type),
    x: usize,
    y: usize,
    predictions: []pixel_type_w,
) void {
    _ = detail.predict(
        detail.kAllPredictions,
        null,
        w,
        plane,
        x,
        y,
        .zero,
        null,
        null,
        null,
        predictions,
    );
}

// ===========================================================================
// FilterTree (encoding.cc)
// ===========================================================================

/// Port of `FilterTree` (lib/jxl/modular/encoding/encoding.cc): prunes branches
/// by static properties (channel/group), collapses two levels at a time,
/// duplicates leaf placeholders. The result is a FlatTree for MATreeLookup.
pub fn filterTree(
    gpa: std.mem.Allocator,
    global_tree: []const @import("ma.zig").PropertyDecisionNode,
    static_props: *const [kNumStaticProperties]pixel_type,
    num_props: *usize,
    use_wp: *bool,
    wp_only: *bool,
    gradient_only: *bool,
    output: *FlatTree,
) !void {
    num_props.* = 0;
    var has_wp = false;
    var has_non_wp = false;
    gradient_only.* = true;
    const Mark = struct {
        fn markProperty(
            p: i32,
            has_wp_: *bool,
            has_non_wp_: *bool,
            gradient_only_: *bool,
        ) void {
            if (p == kWPProp) {
                has_wp_.* = true;
            } else if (p >= kNumStaticProperties) {
                has_non_wp_.* = true;
            }
            if (p >= kNumStaticProperties and p != kGradientProp) {
                gradient_only_.* = false;
            }
        }
    };

    output.clearRetainingCapacity();
    var nodes: std.ArrayList(usize) = .empty;
    defer nodes.deinit(gpa);
    var head: usize = 0;
    try nodes.append(gpa, 0);
    while (head < nodes.items.len) {
        var cur = nodes.items[head];
        head += 1;
        // Skip nodes that can be resolved right now, descending to the children.
        while (global_tree[cur].property < kNumStaticProperties and
            global_tree[cur].property != -1)
        {
            if (static_props[@intCast(global_tree[cur].property)] > global_tree[cur].splitval) {
                cur = global_tree[cur].lchild;
            } else {
                cur = global_tree[cur].rchild;
            }
        }
        var flat = FlatDecisionNode{};
        if (global_tree[cur].property == -1) {
            flat.property0 = -1;
            flat.childID = global_tree[cur].lchild;
            flat.predictor = global_tree[cur].predictor;
            flat.predictor_offset = @truncate(global_tree[cur].predictor_offset);
            flat.multiplier = global_tree[cur].multiplier;
            gradient_only.* = gradient_only.* and flat.predictor == .gradient;
            has_wp = has_wp or flat.predictor == .weighted;
            has_non_wp = has_non_wp or flat.predictor != .weighted;
            try output.append(gpa, flat);
            continue;
        }
        flat.childID = @intCast(output.items.len + (nodes.items.len - head) + 1);

        flat.property0 = global_tree[cur].property;
        num_props.* = @max(@as(usize, @intCast(flat.property0 + 1)), num_props.*);
        flat.splitval0 = global_tree[cur].splitval;

        for (0..2) |i| {
            var cur_child = if (i == 0) global_tree[cur].lchild else global_tree[cur].rchild;
            // Skip nodes resolvable by static properties.
            while (global_tree[cur_child].property < kNumStaticProperties and
                global_tree[cur_child].property != -1)
            {
                if (static_props[@intCast(global_tree[cur_child].property)] > global_tree[cur_child].splitval) {
                    cur_child = global_tree[cur_child].lchild;
                } else {
                    cur_child = global_tree[cur_child].rchild;
                }
            }
            // Leaf: add the placeholder and two copies of the leaf.
            if (global_tree[cur_child].property == -1) {
                flat.properties[i] = 0;
                flat.splitvals[i] = 0;
                try nodes.append(gpa, cur_child);
                try nodes.append(gpa, cur_child);
            } else {
                flat.properties[i] = global_tree[cur_child].property;
                flat.splitvals[i] = global_tree[cur_child].splitval;
                try nodes.append(gpa, global_tree[cur_child].lchild);
                try nodes.append(gpa, global_tree[cur_child].rchild);
                num_props.* = @max(@as(usize, @intCast(flat.properties[i] + 1)), num_props.*);
            }
        }

        Mark.markProperty(flat.properties[0], &has_wp, &has_non_wp, gradient_only);
        Mark.markProperty(flat.properties[1], &has_wp, &has_non_wp, gradient_only);
        Mark.markProperty(flat.property0, &has_wp, &has_non_wp, gradient_only);
        try output.append(gpa, flat);
    }
    if (num_props.* > kNumNonrefProperties) {
        num_props.* =
            common.divCeil(num_props.* - kNumNonrefProperties, kExtraPropsPerChannel) *
            kExtraPropsPerChannel + kNumNonrefProperties;
    } else {
        num_props.* = kNumNonrefProperties;
    }
    use_wp.* = has_wp;
    wp_only.* = has_wp and !has_non_wp;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "clampedGradient: clamping to the range" {
    // Regular gradient.
    try testing.expectEqual(@as(i32, 10), clampedGradient(10, 10, 10));
    // l less than min: result M.
    try testing.expectEqual(@as(i32, 20), clampedGradient(10, 20, 0));
    // l greater than max: result m.
    try testing.expectEqual(@as(i32, 10), clampedGradient(10, 20, 100));
    // Gradient inside the range — unchanged.
    try testing.expectEqual(@as(i32, 25), clampedGradient(20, 30, 25));
}

test "select: choosing the closer value" {
    // p = a + b - c; |p - a| < |p - b| -> a, otherwise b (on ties — b).
    try testing.expectEqual(@as(pixel_type_w, 20), select(10, 20, 15));
    try testing.expectEqual(@as(pixel_type_w, 10), select(10, 20, 16));
}

test "predictOne: all basic predictors" {
    const left: pixel_type_w = 30;
    const top: pixel_type_w = 20;
    const toptop: pixel_type_w = 22;
    const topleft: pixel_type_w = 26;
    const topright: pixel_type_w = 24;
    const leftleft: pixel_type_w = 28;
    const toprightright: pixel_type_w = 25;
    try testing.expectEqual(@as(pixel_type_w, 0), detail.predictOne(.zero, left, top, toptop, topleft, topright, leftleft, toprightright, 0));
    try testing.expectEqual(left, detail.predictOne(.left, left, top, toptop, topleft, topright, leftleft, toprightright, 0));
    try testing.expectEqual(top, detail.predictOne(.top, left, top, toptop, topleft, topright, leftleft, toprightright, 0));
    try testing.expectEqual(topleft, detail.predictOne(.top_left, left, top, toptop, topleft, topright, leftleft, toprightright, 0));
    try testing.expectEqual(topright, detail.predictOne(.top_right, left, top, toptop, topleft, topright, leftleft, toprightright, 0));
    try testing.expectEqual(leftleft, detail.predictOne(.left_left, left, top, toptop, topleft, topright, leftleft, toprightright, 0));
    try testing.expectEqual(@divTrunc(left + top, 2), detail.predictOne(.average0, left, top, toptop, topleft, topright, leftleft, toprightright, 0));
    try testing.expectEqual(@divTrunc(left + topleft, 2), detail.predictOne(.average1, left, top, toptop, topleft, topright, leftleft, toprightright, 0));
    try testing.expectEqual(@divTrunc(topleft + top, 2), detail.predictOne(.average2, left, top, toptop, topleft, topright, leftleft, toprightright, 0));
    try testing.expectEqual(@divTrunc(top + topright, 2), detail.predictOne(.average3, left, top, toptop, topleft, topright, leftleft, toprightright, 0));
    const avg4 = @divTrunc(6 * top - 2 * toptop + 7 * left + leftleft + toprightright + 3 * topright + 8, 16);
    try testing.expectEqual(avg4, detail.predictOne(.average4, left, top, toptop, topleft, topright, leftleft, toprightright, 0));
    // Select: p = 30+20-26 = 24; |24-30| = 6 > |24-20| = 4 -> top (20).
    try testing.expectEqual(@as(pixel_type_w, 20), detail.predictOne(.select, left, top, toptop, topleft, topright, leftleft, toprightright, 0));
    // Gradient: n=top=20, w=left=30, l=topleft=26 -> grad=24, in [20,30] -> 24.
    try testing.expectEqual(@as(pixel_type_w, 24), detail.predictOne(.gradient, left, top, toptop, topleft, topright, leftleft, toprightright, 0));
    // Weighted -> wp_pred.
    try testing.expectEqual(@as(pixel_type_w, 99), detail.predictOne(.weighted, left, top, toptop, topleft, topright, leftleft, toprightright, 99));
}

test "weighted.Header: bitstream round trip" {
    const gpa = testing.allocator;
    // Default header: 1 bit.
    {
        var w = BitWriter.init(gpa);
        defer w.deinit();
        const h = weighted.Header{};
        try h.write(gpa, &w);
        w.zeroPadToByte();
        const bytes = try w.takeBytes();
        defer gpa.free(bytes);
        var br = BitReader.init(bytes);
        const h2 = try weighted.Header.read(&br);
        try testing.expect(h2.all_default);
        try testing.expectEqual(@as(pixel_type, 16), h2.p1C);
        try testing.expectEqual(@as(u32, 0xd), h2.w[0]);
    }
    // Non-default header (preset 1).
    {
        var w = BitWriter.init(gpa);
        defer w.deinit();
        var h = weighted.Header{};
        predictorMode(1, &h);
        try h.write(gpa, &w);
        w.zeroPadToByte();
        const bytes = try w.takeBytes();
        defer gpa.free(bytes);
        var br = BitReader.init(bytes);
        const h2 = try weighted.Header.read(&br);
        try testing.expect(!h2.all_default);
        try testing.expectEqual(@as(pixel_type, 8), h2.p1C);
        try testing.expectEqual(@as(pixel_type, 2), h2.p3Ce);
        try testing.expectEqual(@as(u32, 0xb), h2.w[3]);
    }
}

test "weighted.State: deterministic prediction and errors" {
    const gpa = testing.allocator;
    const header = weighted.Header{};
    var st = try weighted.State.create(gpa, &header, 8, 4);
    defer st.deinit(gpa);

    // First pixel: all neighbors 0.
    var props: [options.kNumNonrefProperties]PropertyVal = .{0} ** options.kNumNonrefProperties;
    const p0 = st.predict(true, 0, 0, 8, 0, 0, 0, 0, 0, &props, 15);
    try testing.expectEqual(@as(pixel_type_w, 0), p0);
    st.updateErrors(5, 0, 0, 8);
    // After updating the errors the prediction changes.
    const p1 = st.predict(false, 1, 0, 8, 0, 5, 0, 0, 0, null, 0);
    try testing.expect(p1 != 0);
}

test "MATreeLookup: flat tree traversal" {
    // Real flat tree structure: childID points to the first of the four
    // child slots (two levels). For a tree with a single split:
    // node 0 is internal; leaf children are duplicated (placeholders
    // properties=0, splitvals=0).
    // Left (p0 > splitval0): slots 1/2 — leaf A; right (p0 <= splitval0):
    // slots 3/4 — leaf B.
    const leafA = FlatDecisionNode{ .property0 = -1, .childID = 7, .predictor = .left, .predictor_offset = -3, .multiplier = 4 };
    const leafB = FlatDecisionNode{ .property0 = -1, .childID = 3, .predictor = .gradient, .predictor_offset = 5, .multiplier = 2 };
    const nodes = [_]FlatDecisionNode{
        .{ .property0 = 0, .splitval0 = 10, .splitvals = .{ 0, 0 }, .childID = 1, .properties = .{ 0, 0 } },
        leafA,
        leafA,
        leafB,
        leafB,
    };
    const tl = MATreeLookup.init(&nodes);
    var props: [kNumNonrefProperties]PropertyVal = .{0} ** kNumNonrefProperties;
    // p[0] = 5 <= 10 -> right branch (slots 3/4), placeholder p[0] <= 0 -> 0 -> slot 3.
    props[0] = 5;
    var r = tl.lookup(&props);
    try testing.expectEqual(@as(u32, 3), r.context);
    try testing.expectEqual(Predictor.gradient, r.predictor);
    try testing.expectEqual(@as(i32, 5), r.offset);
    try testing.expectEqual(@as(u32, 2), r.multiplier);
    // p[0] = 50 > 10 -> left branch (slots 1/2), placeholder p[0] <= 0 -> 0 -> slot 1.
    props[0] = 50;
    r = tl.lookup(&props);
    try testing.expectEqual(@as(u32, 7), r.context);
    try testing.expectEqual(Predictor.left, r.predictor);
    try testing.expectEqual(@as(i32, -3), r.offset);
    try testing.expectEqual(@as(u32, 4), r.multiplier);
}

test "precomputeReferences: previous-channel properties" {
    const gpa = testing.allocator;
    var img = Image.create(gpa);
    defer img.deinit();
    _ = try img.addChannel(4, 2); // channel 0
    _ = try img.addChannel(4, 2); // channel 1
    img.channels.items[0].row(0)[0] = 10;
    img.channels.items[0].row(0)[1] = 20;
    img.channels.items[0].row(0)[2] = 30;
    img.channels.items[0].row(0)[3] = 40;
    img.channels.items[0].row(1)[0] = 15;

    var references = try Channel.create(gpa, 4 * kExtraPropsPerChannel, 4, 0, 0);
    defer references.deinit();

    const ch = &img.channels.items[1];
    precomputeReferences(ch, 0, &img, 1, &references);
    // For x=0: v=10, vleft=0, vtop=vleft=0, vtopleft=0, pred = clampedGradient(0,0,0)=0.
    const base0 = references.plane.row(0);
    try testing.expectEqual(@as(pixel_type, 10), base0[0]); // |v|
    try testing.expectEqual(@as(pixel_type, 10), base0[1]); // v
    try testing.expectEqual(@as(pixel_type, 10), base0[2]); // |v - pred|
    try testing.expectEqual(@as(pixel_type, 10), base0[3]); // v - pred
}
