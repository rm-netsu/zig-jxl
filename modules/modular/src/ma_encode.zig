//! Port of `lib/jxl/modular/encoding/enc_ma.h` / `enc_ma.cc` — building and
//! writing MA trees (encoder). SIMD (Highway) is replaced by a scalar
//! `estimateBits` implementation with the same `FastLog2f` approximation.

const std = @import("std");
const builtin = @import("builtin");
const common = @import("common.zig");
const options = @import("options.zig");
const bits = @import("bits").bits;
const sys = @import("bits").sys;
const image_mod = @import("image.zig");
const hybrid_uint = @import("hybrid_uint.zig");
const ma = @import("ma.zig");
const rng_mod = @import("rng.zig");
const context_predict = @import("context_predict.zig");

const Allocator = std.mem.Allocator;
const pixel_type = common.pixel_type;
const pixel_type_w = common.pixel_type_w;
const PropertyVal = options.PropertyVal;
const Properties = options.Properties;
const Predictor = options.Predictor;
const Tree = ma.Tree;
const PropertyDecisionNode = ma.PropertyDecisionNode;
const StaticPropRange = options.StaticPropRange;
const ModularMultiplierInfo = options.ModularMultiplierInfo;
const TreeMode = options.TreeMode;

pub const kNumTreeContexts = ma.kNumTreeContexts;
pub const kNumStaticProperties = options.kNumStaticProperties;
pub const kWPProp = options.kWPProp;
pub const kGradientProp = options.kGradientProp;
pub const kNumNonrefProperties = options.kNumNonrefProperties;

/// ANS_TAB_SIZE (ans_params.h).
pub const kANSLogTabSize = 12;
pub const kANSTabSize = 1 << kANSLogTabSize;

/// Port of `Token` (enc_ans.h) — the 8-byte form with the LZ77-length
/// flag packed into bit 31 of `context`; must stay layout-identical to
/// `enc_ans.Token` (the encoder aliases views between the two types).
/// Derived residual extra-bit count: the encoder-side tree-training
/// residual streams are all coded with the fixed hybrid-uint config
/// (split_exponent 4, msb_in_token 1, lsb_in_token 2), for which `nbits`
/// is a pure function of the token: tokens < 16 carry no extra bits,
/// otherwise `nbits = 1 + ((tok - 16) >> 3)` (the decoder-side
/// `readValue` reconstructs the same relation). Training therefore stores
/// only the token column per predictor — 14 bytes instead of 28 per
/// distinct sample — and every consumer derives `nbits` from this table
/// (256 bytes, L1-resident). The gather path additionally debug-asserts
/// the derivation against the encoder's own `encode().nbits`.
const kNbitsOfToken: [256]u8 = blk: {
    @setEvalBranchQuota(10_000);
    var t: [256]u8 = undefined;
    for (0..256) |i| {
        t[i] = if (i < 16) 0 else @intCast(1 + ((i - 16) >> 3));
    }
    break :blk t;
};

pub const Token = struct {
    context: u32 = 0,
    value: u32 = 0,
};

const Vec8f = @Vector(8, f32);
const Vec8i = @Vector(8, i32);

/// Approximation of log2 with a rational polynomial (port of FastLog2f from
/// base/fast_math-inl.h, scalar version).
fn fastLog2f(x: f32) f32 {
    const p = [3]f32{
        -1.8503833400518310E-06,
        1.4287160470083755E+00,
        7.4245873327820566E-01,
    };
    const q = [3]f32{
        9.9032814277590719E-01,
        1.0096718572241148E+00,
        1.7409343003366853E-01,
    };

    const x_bits: i32 = @bitCast(x);
    // Range reduction to [-1/3, 1/3].
    const exp_bits = x_bits -% 0x3f2aaaab; // = 2/3
    const exp_shifted = exp_bits >> 23;
    const mantissa: f32 = @bitCast(x_bits -% (exp_shifted << 23));
    const exp_val: f32 = @floatFromInt(exp_shifted);
    const m = mantissa - 1.0;
    var num = p[2] * m + p[1];
    num = num * m + p[0];
    var den = q[2] * m + q[1];
    den = den * m + q[0];
    return num / den + exp_val;
}

/// Vector form of `fastLog2f`: the identical rational polynomial evaluated
/// on 8 f32 lanes. Every lane performs the same IEEE-754 operations as the
/// scalar version on the same input, so each lane result is bit-identical
/// to `fastLog2f(x_lane)` (Zig does not enable FP contraction).
inline fn fastLog2fVec(x: Vec8f) Vec8f {
    const p2: Vec8f = @splat(7.4245873327820566E-01);
    const p1: Vec8f = @splat(1.4287160470083755E+00);
    const p0: Vec8f = @splat(-1.8503833400518310E-06);
    const q2: Vec8f = @splat(1.7409343003366853E-01);
    const q1: Vec8f = @splat(1.0096718572241144E+00);
    const q0: Vec8f = @splat(9.9032814277590719E-01);

    const x_bits: Vec8i = @bitCast(x);
    const exp_bits = x_bits -% @as(Vec8i, @splat(0x3f2aaaab)); // = 2/3
    const exp_shifted = exp_bits >> @as(Vec8i, @splat(23));
    const mantissa: Vec8f = @bitCast(x_bits -% (exp_shifted << @as(Vec8i, @splat(23))));
    const exp_val: Vec8f = @floatFromInt(exp_shifted);
    const m = mantissa - @as(Vec8f, @splat(1.0));
    var num = p2 * m + p1;
    num = num * m + p0;
    var den = q2 * m + q1;
    den = den * m + q0;
    return num / den + exp_val;
}

/// Port of `EstimateBits` (enc_ma.cc): entropy of the histogram, taking the
/// minimum probability into account for symbols with non-zero counts.
/// Scalar equivalent of the SIMD version (Padded(x) == x for one "lane").
///
/// The `fastLog2f` core is evaluated 8 lanes at a time (`fastLog2fVec`,
/// bit-exact per lane); the final accumulation stays sequential in the
/// original element order so the f32 rounding matches the scalar reference
/// bit for bit — split decisions (and hence the bitstream) are unchanged.
pub fn estimateBits(counts: []const i32, num_symbols: usize) f32 {
    var total: i32 = 0;
    for (counts[0..num_symbols]) |c| total +%= c;

    const minprob: f32 = 1.0 / @as(f32, kANSTabSize);
    const inv_total: f32 = 1.0 / @as(f32, @floatFromInt(total));
    const total_f: f32 = @floatFromInt(total);
    var bits_sum: f32 = 0;
    var s: usize = 0;
    while (s + 8 <= num_symbols) : (s += 8) {
        const c8: Vec8i = counts[s..][0..8].*;
        const cf: Vec8f = @floatFromInt(c8);
        const probs = cf * @as(Vec8f, @splat(inv_total));
        const mprobs = @max(probs, @as(Vec8f, @splat(minprob)));
        var nbps = fastLog2fVec(mprobs);
        // With a single symbol (count == total) the cost is zero.
        const is_total = cf == @as(Vec8f, @splat(total_f));
        nbps = @select(f32, is_total, @as(Vec8f, @splat(0)), nbps);
        inline for (0..8) |k| {
            bits_sum -= @as(f32, cf[k]) * @as(f32, nbps[k]);
        }
    }
    while (s < num_symbols) : (s += 1) {
        const counts_f: f32 = @floatFromInt(counts[s]);
        const probs = counts_f * inv_total;
        const mprobs = @max(probs, minprob);
        var nbps = fastLog2f(mprobs);
        // With a single symbol (count == total) the cost is zero.
        if (counts[s] == total) nbps = 0;
        bits_sum -= counts_f * nbps;
    }
    return bits_sum;
}

/// Scalar reference implementation of `estimateBits`, used by the exactness
/// test against the 8-lane path.
fn estimateBitsScalarRef(counts: []const i32, num_symbols: usize) f32 {
    var total: i32 = 0;
    for (counts[0..num_symbols]) |c| total +%= c;

    const minprob: f32 = 1.0 / @as(f32, kANSTabSize);
    const inv_total: f32 = 1.0 / @as(f32, @floatFromInt(total));
    var bits_sum: f32 = 0;
    for (counts[0..num_symbols]) |c| {
        const counts_f: f32 = @floatFromInt(c);
        const probs = counts_f * inv_total;
        const mprobs = @max(probs, minprob);
        var nbps = fastLog2f(mprobs);
        // With a single symbol (count == total) the cost is zero.
        if (c == total) nbps = 0;
        bits_sum -= counts_f * nbps;
    }
    return bits_sum;
}

/// Port of `MakeSplitNode`. Note: the tree splits on "strictly greater";
/// lchild gets the rpred predictor (the "> splitval" branch), rchild gets
/// lpred (the "<= splitval" branch); the naming is crossed but consistent
/// with the decoder and MATreeLookup.
pub fn makeSplitNode(
    tree: *Tree,
    gpa: Allocator,
    pos: usize,
    property: i32,
    splitval: i32,
    lpred: Predictor,
    loff: i64,
    rpred: Predictor,
    roff: i64,
) !void {
    tree.items[pos].lchild = @intCast(tree.items.len);
    tree.items[pos].rchild = @intCast(tree.items.len + 1);
    tree.items[pos].splitval = splitval;
    tree.items[pos].property = @intCast(property);
    // The first added node (lchild) is the "> splitval" branch with rpred.
    try tree.append(gpa, .{});
    tree.items[tree.items.len - 1].property = -1;
    tree.items[tree.items.len - 1].predictor = rpred;
    tree.items[tree.items.len - 1].predictor_offset = roff;
    tree.items[tree.items.len - 1].multiplier = 1;
    // The second node (rchild) is the "<= splitval" branch with lpred.
    try tree.append(gpa, .{});
    tree.items[tree.items.len - 1].property = -1;
    tree.items[tree.items.len - 1].predictor = lpred;
    tree.items[tree.items.len - 1].predictor_offset = loff;
    tree.items[tree.items.len - 1].multiplier = 1;
}

pub const IntersectionType = enum { none, partial, inside };

/// Port of `BoxIntersects`.
pub fn boxIntersects(
    needle: StaticPropRange,
    haystack: StaticPropRange,
    partial_axis: *u32,
    partial_val: *u32,
) IntersectionType {
    var partial = false;
    for (0..kNumStaticProperties) |i| {
        if (haystack[i][0] >= needle[i][1]) {
            return .none;
        }
        if (haystack[i][1] <= needle[i][0]) {
            return .none;
        }
        if (haystack[i][0] <= needle[i][0] and haystack[i][1] >= needle[i][1]) {
            continue;
        }
        partial = true;
        partial_axis.* = @intCast(i);
        if (haystack[i][0] > needle[i][0] and haystack[i][0] < needle[i][1]) {
            partial_val.* = haystack[i][0] - 1;
        } else {
            partial_val.* = haystack[i][1] - 1;
        }
    }
    return if (partial) .partial else .inside;
}

/// Port of `TreeSamples` (enc_ma.h) — collects all data needed to build a tree.
pub const TreeSamples = struct {
    gpa: Allocator,
    /// Residual information: the hybrid-uint token per predictor (the
    /// extra-bit count is derived from the token via `kNbitsOfToken`).
    residuals: std.ArrayList(std.ArrayList(u8)) = .empty,
    /// Number of occurrences of each sample.
    sample_counts: std.ArrayList(u16) = .empty,
    num_static_props: usize = 0,
    /// Quantized static properties (values bounded by max_property_values
    /// + 1 <= 257, so u16 carries every legal value).
    static_props: [kNumStaticProperties]std.ArrayList(u16) = .{ .empty, .empty },
    /// Property values, quantized to <= 256 distinct values.
    props: std.ArrayList(std.ArrayList(u8)) = .empty,
    /// Dequantization information for `props`.
    compact_properties: std.ArrayList(std.ArrayList(i32)) = .empty,
    /// Properties in use.
    props_to_use: std.ArrayList(u32) = .empty,
    /// Predictors in use.
    predictors: std.ArrayList(Predictor) = .empty,
    /// Property value -> quantized value mapping.
    static_property_mapping: [kNumStaticProperties]std.ArrayList(u16) = .{ .empty, .empty },
    property_mapping: std.ArrayList(std.ArrayList(u8)) = .empty,
    num_samples: usize = 0,
    /// Dedup table bytes: `n_entries * dedupEntryWidth()` little-endian
    /// entries (u24 while distinct-sample ids stay below 2^24 — a quarter
    /// off the power-of-two-sized u32 block at the gather-phase peak —
    /// widened in place to u32 when an id would not fit; see
    /// `dedupMaybeWiden`). `0xFF` fill marks an unused slot in both
    /// widths.
    dedup_table: std.ArrayList(u8) = .empty,
    dedup_wide: bool = false,

    pub const kPropertyRange: i32 = 511;
    pub const kDedupEntryUnused24: u32 = 0xFFFFFF;
    pub const kDedupEntryUnused32: u32 = std.math.maxInt(u32);

    inline fn dedupEntryWidth(self: *const TreeSamples) usize {
        return if (self.dedup_wide) 4 else 3;
    }

    inline fn dedupNumEntries(self: *const TreeSamples) usize {
        return self.dedup_table.items.len / self.dedupEntryWidth();
    }

    inline fn dedupUnused(self: *const TreeSamples) u32 {
        return if (self.dedup_wide) kDedupEntryUnused32 else kDedupEntryUnused24;
    }

    inline fn dedupEntryAt(self: *const TreeSamples, pos: usize) u32 {
        const t = self.dedup_table.items;
        if (self.dedup_wide) {
            return std.mem.readInt(u32, t[pos * 4 ..][0..4], .little);
        }
        return @as(u32, std.mem.readInt(u24, t[pos * 3 ..][0..3], .little));
    }

    inline fn dedupSetEntry(self: *TreeSamples, pos: usize, v: u32) void {
        const t = self.dedup_table.items;
        if (self.dedup_wide) {
            std.mem.writeInt(u32, t[pos * 4 ..][0..4], v, .little);
        } else {
            std.mem.writeInt(u24, t[pos * 3 ..][0..3], @intCast(v), .little);
        }
    }

    /// An incoming distinct-sample id reached the end of the u24 range:
    /// re-encode every entry at width 4. The table size, the hash
    /// positions, every stored id and every unused slot are preserved —
    /// only the entry representation widens — so the merge semantics
    /// (and the tree, and the bitstream) are identical. The 2^24-id region
    /// needs images well past 16.7M distinct training samples, so this
    /// stays cold for every realistic input.
    fn dedupMaybeWiden(self: *TreeSamples, next_id: usize) !void {
        if (self.dedup_wide or next_id < kDedupEntryUnused24) return;
        const gpa = self.gpa;
        const n = self.dedupNumEntries();
        var wide: std.ArrayList(u8) = .empty;
        try wide.resize(gpa, n * 4);
        for (0..n) |pos| {
            const v24: u32 = @as(u32, std.mem.readInt(u24, self.dedup_table.items[pos * 3 ..][0..3], .little));
            const v: u32 = if (v24 == kDedupEntryUnused24) kDedupEntryUnused32 else v24;
            std.mem.writeInt(u32, wide.items[pos * 4 ..][0..4], v, .little);
        }
        self.dedup_table.deinit(gpa);
        self.dedup_table = wide;
        self.dedup_wide = true;
    }

    pub fn init(gpa: Allocator) TreeSamples {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *TreeSamples) void {
        const gpa = self.gpa;
        for (self.residuals.items) |*r| r.deinit(gpa);
        self.residuals.deinit(gpa);
        self.sample_counts.deinit(gpa);
        for (&self.static_props) |*s| s.deinit(gpa);
        for (self.props.items) |*p| p.deinit(gpa);
        self.props.deinit(gpa);
        for (self.compact_properties.items) |*p| p.deinit(gpa);
        self.compact_properties.deinit(gpa);
        self.props_to_use.deinit(gpa);
        self.predictors.deinit(gpa);
        for (&self.static_property_mapping) |*s| s.deinit(gpa);
        for (self.property_mapping.items) |*p| p.deinit(gpa);
        self.property_mapping.deinit(gpa);
        self.dedup_table.deinit(gpa);
    }

    pub fn hasSamples(self: *const TreeSamples) bool {
        return self.residuals.items.len > 0 and self.residuals.items[0].items.len > 0;
    }
    pub fn numDistinctSamples(self: *const TreeSamples) usize {
        return self.sample_counts.items.len;
    }
    pub fn numSamples(self: *const TreeSamples) usize {
        return self.num_samples;
    }
    /// Requested bytes of the per-distinct-sample columns (measurement aid).
    pub fn storageBytes(self: *const TreeSamples) usize {
        var n: usize = self.sample_counts.items.len; // counts
        for (self.residuals.items) |r| n += r.items.len;
        for (&self.static_props) |s| n += s.items.len * 2;
        for (self.props.items) |p| n += p.items.len;
        return n;
    }
    pub fn rTokens(self: *const TreeSamples, pred: usize) []const u8 {
        return self.residuals.items[pred].items;
    }
    pub fn count(self: *const TreeSamples, i: usize) usize {
        return self.sample_counts.items[i];
    }

    pub fn predictorIndex(self: *const TreeSamples, predictor: Predictor) usize {
        for (self.predictors.items, 0..) |p, i| {
            if (p == predictor) return i;
        }
        unreachable;
    }

    pub fn propertyIndex(self: *const TreeSamples, property: u32) usize {
        for (self.props_to_use.items, 0..) |p, i| {
            if (p == property) return i;
        }
        unreachable;
    }

    pub fn numPropertyValues(self: *const TreeSamples, property_index: usize) usize {
        return self.compact_properties.items[property_index].items.len + 1;
    }

    pub fn numStaticProps(self: *const TreeSamples) usize {
        return self.num_static_props;
    }

    /// Returns the *quantized* property value.
    pub fn propertyStatic(self: *const TreeSamples, property_index: usize, i: usize) u32 {
        return self.static_props[property_index].items[i];
    }
    pub fn propertyNonStatic(self: *const TreeSamples, property_index: usize, i: usize) u32 {
        return self.props.items[property_index].items[i];
    }

    pub fn unquantizeProperty(self: *const TreeSamples, property_index: usize, quant: u32) i32 {
        std.debug.assert(quant < self.compact_properties.items[property_index].items.len);
        return self.compact_properties.items[property_index].items[quant];
    }

    pub fn predictorFromIndex(self: *const TreeSamples, index: usize) Predictor {
        return self.predictors.items[index];
    }

    pub fn propertyFromIndex(self: *const TreeSamples, index: usize) u32 {
        return self.props_to_use.items[index];
    }

    pub fn numPredictors(self: *const TreeSamples) usize {
        return self.predictors.items.len;
    }

    pub fn numProperties(self: *const TreeSamples) usize {
        return self.props_to_use.items.len;
    }

    /// Port of `SetPredictor`.
    pub fn setPredictor(self: *TreeSamples, predictor: Predictor, wp_tree_mode: TreeMode) !void {
        const gpa = self.gpa;
        self.predictors.clearRetainingCapacity();
        if (wp_tree_mode == .wp_only) {
            try self.predictors.append(gpa, .weighted);
            try self.residuals.resize(gpa, 1);
            self.residuals.items[0] = .empty;
            return;
        }
        if (wp_tree_mode == .no_wp and predictor == .weighted) {
            return error.InvalidPredictorSettings;
        }
        if (predictor == .variable) {
            for (0..options.kNumModularPredictors) |i| {
                try self.predictors.append(gpa, @enumFromInt(@as(u8, @intCast(i))));
            }
            std.mem.swap(Predictor, &self.predictors.items[0], &self.predictors.items[@intFromEnum(Predictor.weighted)]);
            std.mem.swap(Predictor, &self.predictors.items[1], &self.predictors.items[@intFromEnum(Predictor.gradient)]);
        } else if (predictor == .best) {
            try self.predictors.append(gpa, .weighted);
            try self.predictors.append(gpa, .gradient);
        } else {
            try self.predictors.append(gpa, predictor);
        }
        if (wp_tree_mode == .no_wp) {
            // Remove Weighted.
            var i: usize = 0;
            while (i < self.predictors.items.len) {
                if (self.predictors.items[i] == .weighted) {
                    _ = self.predictors.orderedRemove(i);
                } else {
                    i += 1;
                }
            }
        }
        try self.residuals.resize(gpa, self.predictors.items.len);
        for (self.residuals.items) |*r| r.* = .empty;
    }

    /// Port of `SetProperties`.
    pub fn setProperties(self: *TreeSamples, properties: []const u32, wp_tree_mode: TreeMode) !void {
        const gpa = self.gpa;
        self.props_to_use.clearRetainingCapacity();
        try self.props_to_use.appendSlice(gpa, properties);
        if (wp_tree_mode == .wp_only) {
            self.props_to_use.clearRetainingCapacity();
            try self.props_to_use.append(gpa, @intCast(kWPProp));
        }
        if (wp_tree_mode == .gradient_only) {
            self.props_to_use.clearRetainingCapacity();
            try self.props_to_use.append(gpa, @intCast(kGradientProp));
        }
        if (wp_tree_mode == .no_wp) {
            var i: usize = 0;
            while (i < self.props_to_use.items.len) {
                if (self.props_to_use.items[i] == kWPProp) {
                    _ = self.props_to_use.orderedRemove(i);
                } else {
                    i += 1;
                }
            }
        }
        if (self.props_to_use.items.len == 0) {
            return error.InvalidPropertySetConfiguration;
        }
        self.num_static_props = 0;
        // Static properties, if any, come first.
        for (self.props_to_use.items, 0..) |prop, i| {
            if (prop < kNumStaticProperties) {
                std.debug.assert(i == prop);
                self.num_static_props += 1;
            }
        }
        try self.props.resize(gpa, self.props_to_use.items.len - self.num_static_props);
        for (self.props.items) |*p| p.* = .empty;
    }

    /// Port of `InitTable`.
    fn initTable(self: *TreeSamples, log_size: usize) !void {
        const gpa = self.gpa;
        const size = @as(usize, 1) << @intCast(log_size);
        if (self.dedupNumEntries() == size) return;
        try self.dedup_table.resize(gpa, size * self.dedupEntryWidth());
        @memset(self.dedup_table.items, 0xFF); // unused in both entry widths
        for (0..self.numDistinctSamples()) |i| {
            if (self.sample_counts.items[i] != std.math.maxInt(u16)) {
                self.addToTable(i);
            }
        }
    }

    /// Port of `AddToTableAndMerge`. Returns true if the sample already existed.
    fn addToTableAndMerge(self: *TreeSamples, a: usize) bool {
        const pos1 = self.hash1(a);
        const pos2 = self.hash2(a);
        if (self.dedupEntryAt(pos1) != self.dedupUnused() and
            self.isSameSample(a, self.dedupEntryAt(pos1)))
        {
            self.sample_counts.items[self.dedupEntryAt(pos1)] += 1;
            if (self.sample_counts.items[self.dedupEntryAt(pos1)] == std.math.maxInt(u16)) {
                self.dedupSetEntry(pos1, self.dedupUnused());
            }
            return true;
        }
        if (self.dedupEntryAt(pos2) != self.dedupUnused() and
            self.isSameSample(a, self.dedupEntryAt(pos2)))
        {
            self.sample_counts.items[self.dedupEntryAt(pos2)] += 1;
            if (self.sample_counts.items[self.dedupEntryAt(pos2)] == std.math.maxInt(u16)) {
                self.dedupSetEntry(pos2, self.dedupUnused());
            }
            return true;
        }
        self.addToTable(a);
        return false;
    }

    fn addToTable(self: *TreeSamples, a: usize) void {
        const pos1 = self.hash1(a);
        const pos2 = self.hash2(a);
        if (self.dedupEntryAt(pos1) == self.dedupUnused()) {
            self.dedupSetEntry(pos1, @intCast(a));
        } else if (self.dedupEntryAt(pos2) == self.dedupUnused()) {
            self.dedupSetEntry(pos2, @intCast(a));
        }
    }

    /// Port of `PrepareForSamples`.
    ///
    /// The per-column reservations are precise (`ensureTotalCapacityPrecise`):
    /// the caller's `extra_num_samples` estimate is the channel's expected
    /// sampled pixel count plus 64, and the actually appended distinct rows
    /// stay below it in practice (dedup merges duplicates well below the
    /// estimate; the sample-gate RNG fluctuation is ±0.1% of it), so no
    /// growth realloc runs — and the ArrayList growth slack (~10% of the
    /// column bytes, measured on the reference photo) stays out of the
    /// gather-phase peak RSS. If a channel ever exceeds the estimate, the
    /// ordinary append growth policy still covers it (one realloc).
    pub fn prepareForSamples(self: *TreeSamples, extra_num_samples: usize) !void {
        const gpa = self.gpa;
        for (self.residuals.items) |*res| {
            try res.ensureTotalCapacityPrecise(gpa, res.items.len + extra_num_samples);
        }
        for (0..self.num_static_props) |i| {
            try self.static_props[i].ensureTotalCapacityPrecise(gpa, self.static_props[i].items.len + extra_num_samples);
        }
        for (self.props.items) |*p| {
            try p.ensureTotalCapacityPrecise(gpa, p.items.len + extra_num_samples);
        }
        try self.sample_counts.ensureTotalCapacityPrecise(gpa, self.sample_counts.items.len + extra_num_samples);
        const total_num_samples = extra_num_samples + self.sample_counts.items.len;
        const next_size = bits.ceilLog2Nonzero(@max(total_num_samples * 3 / 2, 1));
        try self.initTable(next_size);
    }

    /// Port of `Hash1`. The residual folds use the token and the
    /// token-derived extra-bit count — the same two values the stored
    /// `ResidualToken` carried, so the hash is unchanged.
    fn hash1(self: *const TreeSamples, a: usize) usize {
        const constant: u64 = 0x1e35a7bd;
        var h: u64 = constant;
        for (self.residuals.items) |r| {
            const tok = r.items[a];
            h = h *% constant +% tok;
            h = h *% constant +% kNbitsOfToken[tok];
        }
        for (0..self.num_static_props) |i| {
            h = h *% constant +% self.static_props[i].items[a];
        }
        for (self.props.items) |p| {
            h = h *% constant +% p.items[a];
        }
        return @intCast((h >> 16) & (self.dedupNumEntries() - 1));
    }

    /// Port of `Hash2`.
    fn hash2(self: *const TreeSamples, a: usize) usize {
        const constant: u64 = 0x1e35a7bd1e35a7bd;
        var h: u64 = constant;
        for (0..self.num_static_props) |i| {
            h = h *% constant ^ self.static_props[i].items[a];
        }
        for (self.props.items) |p| {
            h = h *% constant ^ p.items[a];
        }
        for (self.residuals.items) |r| {
            const tok = r.items[a];
            h = h *% constant ^ tok;
            h = h *% constant ^ kNbitsOfToken[tok];
        }
        return @intCast((h >> 16) & (self.dedupNumEntries() - 1));
    }

    fn isSameSample(self: *const TreeSamples, a: usize, b: usize) bool {
        for (self.residuals.items) |r| {
            if (r.items[a] != r.items[b]) return false;
        }
        for (0..self.num_static_props) |i| {
            if (self.static_props[i].items[a] != self.static_props[i].items[b]) return false;
        }
        for (self.props.items) |p| {
            if (p.items[a] != p.items[b]) return false;
        }
        return true;
    }

    /// `prop` is an INDEX into props_to_use (as in the C++ QuantizeProperty).
    pub fn quantizeProperty(self: *const TreeSamples, prop: u32, v_in: i32) u32 {
        std.debug.assert(prop >= self.num_static_props);
        const v = common.clamp1(v_in, -TreeSamples.kPropertyRange, TreeSamples.kPropertyRange) + TreeSamples.kPropertyRange;
        return self.property_mapping.items[prop - self.num_static_props].items[@intCast(v)];
    }

    pub fn quantizeStaticProperty(self: *const TreeSamples, prop: u32, v_in: i32) u32 {
        std.debug.assert(prop < self.num_static_props);
        const v = common.clamp1(v_in, -TreeSamples.kPropertyRange, TreeSamples.kPropertyRange) + TreeSamples.kPropertyRange;
        return self.static_property_mapping[prop].items[@intCast(v)];
    }

    /// Port of `AddSample` — fused fast path.
    ///
    /// The residual encodings and property quantizations are first computed
    /// into stack buffers, both dedup-table hashes are folded from those
    /// stack values (the original per-list fold order), and only a sample
    /// that is *not* a duplicate is appended to the sample lists. Bit-exact
    /// with the original append-then-truncate formulation: the hash
    /// functions fold the same values in the same order, so dedup decisions
    /// and the stored sample set are identical, while the duplicate path
    /// performs no list writes at all.
    pub fn addSample(
        self: *TreeSamples,
        pixel: pixel_type_w,
        properties: Properties,
        predictions: []const pixel_type_w,
    ) !void {
        const gpa = self.gpa;
        const n_preds = self.predictors.items.len;
        const n_static = self.num_static_props;
        const n_nonstatic = self.props_to_use.items.len - n_static;
        std.debug.assert(n_preds <= options.kNumModularEncoderPredictors);
        std.debug.assert(n_nonstatic <= 64);

        var tok_buf: [options.kNumModularEncoderPredictors]u8 = undefined;
        var sprops_buf: [kNumStaticProperties]u16 = undefined;
        var nprops_buf: [64]u8 = undefined;

        const config = hybrid_uint.HybridUintConfig.init(4, 1, 2);
        for (self.predictors.items, 0..) |pred, i| {
            const v: pixel_type = @truncate(pixel - predictions[@intFromEnum(pred)]);
            const enc = config.encode(common.packSigned(v));
            if (enc.token >= 256) {
                return error.SampleTooLarge;
            }
            tok_buf[i] = @intCast(enc.token);
            // The extra-bit count is a pure function of the token for this
            // fixed config (see `kNbitsOfToken`); the assert keeps the
            // derivation honest in debug/test builds.
            std.debug.assert(enc.nbits == kNbitsOfToken[tok_buf[i]]);
        }
        for (0..n_static) |i| {
            sprops_buf[i] = @intCast(self.quantizeStaticProperty(@intCast(i), properties[i]));
        }
        for (0..n_nonstatic) |k| {
            const i = k + n_static;
            nprops_buf[k] = @intCast(self.quantizeProperty(@intCast(i), properties[self.props_to_use.items[i]]));
        }

        // Fold both dedup hashes from the stack values, in the exact fold
        // order of the original per-list hash1/hash2 (the residual
        // nbits-fold uses the token-derived table value, which the assert
        // above pins to `encode().nbits`).
        const mask: u64 = self.dedupNumEntries() - 1;
        const c1: u64 = 0x1e35a7bd;
        const c2: u64 = 0x1e35a7bd1e35a7bd;
        var h1: u64 = c1;
        for (0..n_preds) |i| {
            h1 = h1 *% c1 +% tok_buf[i];
            h1 = h1 *% c1 +% kNbitsOfToken[tok_buf[i]];
        }
        for (0..n_static) |i| h1 = h1 *% c1 +% sprops_buf[i];
        for (0..n_nonstatic) |i| h1 = h1 *% c1 +% nprops_buf[i];
        var h2: u64 = c2;
        for (0..n_static) |i| h2 = h2 *% c2 ^ sprops_buf[i];
        for (0..n_nonstatic) |i| h2 = h2 *% c2 ^ nprops_buf[i];
        for (0..n_preds) |i| {
            h2 = h2 *% c2 ^ tok_buf[i];
            h2 = h2 *% c2 ^ kNbitsOfToken[tok_buf[i]];
        }
        const pos1: usize = @intCast((h1 >> 16) & mask);
        const pos2: usize = @intCast((h2 >> 16) & mask);

        // The unused sentinel of the CURRENT entry width — captured once
        // because `dedupMaybeWiden` below may flip the width between the
        // reads and the insert, and the insert decision must use the same
        // representation the entries were read in (the widen re-encodes
        // stored values, never the locals).
        const unused_now = self.dedupUnused();
        const entry1 = self.dedupEntryAt(pos1);
        if (entry1 != unused_now and
            self.isSameSampleBuf(tok_buf[0..n_preds], sprops_buf[0..n_static], nprops_buf[0..n_nonstatic], entry1))
        {
            self.sample_counts.items[entry1] += 1;
            if (self.sample_counts.items[entry1] == std.math.maxInt(u16)) {
                self.dedupSetEntry(pos1, self.dedupUnused());
            }
            self.num_samples += 1;
            return;
        }
        const entry2 = self.dedupEntryAt(pos2);
        if (entry2 != unused_now and
            self.isSameSampleBuf(tok_buf[0..n_preds], sprops_buf[0..n_static], nprops_buf[0..n_nonstatic], entry2))
        {
            self.sample_counts.items[entry2] += 1;
            if (self.sample_counts.items[entry2] == std.math.maxInt(u16)) {
                self.dedupSetEntry(pos2, self.dedupUnused());
            }
            self.num_samples += 1;
            return;
        }

        // New distinct sample: widen the entry width first if the new id
        // would not fit the narrow form (the table reallocs — positions,
        // ids and unused slots are preserved; see `dedupMaybeWiden`) —
        // then place it and append.
        const new_id = self.sample_counts.items.len;
        try self.dedupMaybeWiden(new_id);
        if (entry1 == unused_now) {
            self.dedupSetEntry(pos1, @intCast(new_id));
        } else if (entry2 == unused_now) {
            self.dedupSetEntry(pos2, @intCast(new_id));
        }
        for (0..n_preds) |i| {
            try self.residuals.items[i].append(gpa, tok_buf[i]);
        }
        for (0..n_static) |i| {
            try self.static_props[i].append(gpa, sprops_buf[i]);
        }
        for (0..n_nonstatic) |i| {
            try self.props.items[i].append(gpa, nprops_buf[i]);
        }
        try self.sample_counts.append(gpa, 1);
        self.num_samples += 1;
    }

    /// Compares a candidate sample held in stack buffers against the stored
    /// sample `b` (same field order as `isSameSample`; the residual columns
    /// are tokens only — the derived nbits is equal iff the tokens are).
    fn isSameSampleBuf(
        self: *const TreeSamples,
        toks: []const u8,
        sprops: []const u16,
        nprops: []const u8,
        b: usize,
    ) bool {
        for (self.residuals.items, 0..) |r, i| {
            if (toks[i] != r.items[b]) return false;
        }
        for (0..self.num_static_props) |i| {
            if (sprops[i] != self.static_props[i].items[b]) return false;
        }
        for (self.props.items, 0..) |p, i| {
            if (nprops[i] != p.items[b]) return false;
        }
        return true;
    }

    /// Port of `Swap`.
    pub fn swap(self: *TreeSamples, a: usize, b: usize) void {
        if (a == b) return;
        for (self.residuals.items) |*r| {
            std.mem.swap(u8, &r.items[a], &r.items[b]);
        }
        for (0..self.num_static_props) |i| {
            std.mem.swap(u16, &self.static_props[i].items[a], &self.static_props[i].items[b]);
        }
        for (self.props.items) |*p| {
            std.mem.swap(u8, &p.items[a], &p.items[b]);
        }
        std.mem.swap(u16, &self.sample_counts.items[a], &self.sample_counts.items[b]);
    }

    pub fn allSamplesDone(self: *TreeSamples) void {
        const gpa = self.gpa;
        self.dedup_table.clearAndFree(gpa);
    }

    /// Port of `PreQuantizeProperties`.
    pub fn preQuantizeProperties(
        self: *TreeSamples,
        range: StaticPropRange,
        multiplier_info: []const ModularMultiplierInfo,
        group_pixel_count: []const u32,
        channel_pixel_count: []const u32,
        pixel_samples: []const pixel_type,
        diff_samples: []const pixel_type,
        max_property_values: usize,
    ) !void {
        const gpa = self.gpa;
        // Thresholds for channel and group for forced splits.
        var channel_multiplier_thresholds: std.ArrayList(i32) = .empty;
        defer channel_multiplier_thresholds.deinit(gpa);
        var group_multiplier_thresholds: std.ArrayList(i32) = .empty;
        defer group_multiplier_thresholds.deinit(gpa);
        for (multiplier_info) |v| {
            if (v.range[0][0] != range[0][0]) {
                try channel_multiplier_thresholds.append(gpa, @intCast(v.range[0][0] - 1));
            }
            if (v.range[0][1] != range[0][1]) {
                try channel_multiplier_thresholds.append(gpa, @intCast(v.range[0][1] - 1));
            }
            if (v.range[1][0] != range[1][0]) {
                try group_multiplier_thresholds.append(gpa, @intCast(v.range[1][0] - 1));
            }
            if (v.range[1][1] != range[1][1]) {
                try group_multiplier_thresholds.append(gpa, @intCast(v.range[1][1] - 1));
            }
        }
        sortAndDedup(&channel_multiplier_thresholds);
        sortAndDedup(&group_multiplier_thresholds);

        try self.compact_properties.resize(gpa, self.props_to_use.items.len);
        for (self.compact_properties.items) |*cp| cp.* = .empty;

        var pixel_thresholds: std.ArrayList(i32) = .empty;
        defer pixel_thresholds.deinit(gpa);
        var abs_pixel_thresholds: std.ArrayList(i32) = .empty;
        defer abs_pixel_thresholds.deinit(gpa);
        var diff_thresholds: std.ArrayList(i32) = .empty;
        defer diff_thresholds.deinit(gpa);
        var abs_diff_thresholds: std.ArrayList(i32) = .empty;
        defer abs_diff_thresholds.deinit(gpa);

        // Mutable copies of the samples (C++ modifies them in place).
        var pixel_samples_mut: std.ArrayList(pixel_type) = .empty;
        defer pixel_samples_mut.deinit(gpa);
        try pixel_samples_mut.appendSlice(gpa, pixel_samples);
        var diff_samples_mut: std.ArrayList(pixel_type) = .empty;
        defer diff_samples_mut.deinit(gpa);
        try diff_samples_mut.appendSlice(gpa, diff_samples);

        try self.property_mapping.resize(gpa, self.props_to_use.items.len - self.num_static_props);
        for (self.property_mapping.items) |*pm| pm.* = .empty;

        for (self.props_to_use.items, 0..) |prop, i| {
            var cp: std.ArrayList(i32) = .empty;
            errdefer cp.deinit(gpa);
            if (prop == 0) {
                cp = try quantizeChannelOr(gpa, channel_multiplier_thresholds.items, channel_pixel_count, max_property_values);
            } else if (prop == 1) {
                cp = try quantizeGroupIdOr(gpa, group_multiplier_thresholds.items, group_pixel_count, max_property_values);
            } else if (prop == 2 or prop == 3) {
                cp = try quantizeCoordinate(gpa, max_property_values);
            } else if (prop == 6 or prop == 7 or prop == 8 or
                (prop >= kNumNonrefProperties and (prop - kNumNonrefProperties) % 4 == 1))
            {
                cp = try quantizePixelPropCopy(gpa, &pixel_samples_mut, &pixel_thresholds, max_property_values);
            } else if (prop == 4 or prop == 5 or
                (prop >= kNumNonrefProperties and (prop - kNumNonrefProperties) % 4 == 0))
            {
                cp = try quantizeAbsPixelPropCopy(gpa, &pixel_samples_mut, &pixel_thresholds, &abs_pixel_thresholds, max_property_values);
            } else if (prop >= kNumNonrefProperties and (prop - kNumNonrefProperties) % 4 == 2) {
                cp = try quantizeAbsDiffPropCopy(gpa, &diff_samples_mut, &diff_thresholds, &abs_diff_thresholds, max_property_values);
            } else if (prop == kWPProp) {
                cp = try quantizeWPCopy(gpa, max_property_values);
            } else {
                cp = try quantizeDiffPropCopy(gpa, &diff_samples_mut, &diff_thresholds, max_property_values);
            }
            self.compact_properties.items[i] = cp;

            if (i < self.num_static_props) {
                try quantMap(u16, gpa, self.compact_properties.items[i].items, &self.static_property_mapping[i], TreeSamples.kPropertyRange * 2 + 1, TreeSamples.kPropertyRange);
            } else {
                try quantMap(u8, gpa, self.compact_properties.items[i].items, &self.property_mapping.items[i - self.num_static_props], TreeSamples.kPropertyRange * 2 + 1, TreeSamples.kPropertyRange);
            }
        }

        // Note: in C++ pixel_samples/diff_samples are modified in place
        // (absolute values are taken); here they are only read, the copies
        // live inside this function.
    }
};

// PreQuantizeProperties helpers (each returns a copy of the thresholds).

fn quantizeChannelOr(gpa: Allocator, cmt: []const i32, cpc: []const u32, mpv: usize) !std.ArrayList(i32) {
    if (cmt.len != 0) {
        var out: std.ArrayList(i32) = .empty;
        try out.appendSlice(gpa, cmt);
        return out;
    }
    return quantizeHistogram(gpa, cpc, mpv);
}

fn quantizeGroupIdOr(gpa: Allocator, gmt: []const i32, gpc: []const u32, mpv: usize) !std.ArrayList(i32) {
    if (gmt.len != 0) {
        var out: std.ArrayList(i32) = .empty;
        try out.appendSlice(gpa, gmt);
        return out;
    }
    return quantizeHistogram(gpa, gpc, mpv);
}

fn quantizePixelPropCopy(gpa: Allocator, pixel_mut: *std.ArrayList(pixel_type), pt: *std.ArrayList(i32), mpv: usize) !std.ArrayList(i32) {
    if (pt.items.len == 0) {
        clampSamples(pixel_mut.items);
        pt.deinit(gpa);
        pt.* = try quantizeSamples(gpa, pixel_mut.items, mpv);
    }
    var out: std.ArrayList(i32) = .empty;
    try out.appendSlice(gpa, pt.items);
    return out;
}

fn quantizeAbsPixelPropCopy(gpa: Allocator, pixel_mut: *std.ArrayList(pixel_type), pt: *std.ArrayList(i32), apt: *std.ArrayList(i32), mpv: usize) !std.ArrayList(i32) {
    if (apt.items.len == 0) {
        // The pixel thresholds are filled through `pt` as a side effect;
        // the returned copy has no use here and must be freed (libjxl's C++
        // drops the temporary vector, whose buffer is owned by the
        // std::vector destructor).
        var tmp = try quantizePixelPropCopy(gpa, pixel_mut, pt, mpv);
        tmp.deinit(gpa);
        for (pixel_mut.items) |*v| v.* = @intCast(@abs(v.*));
        apt.deinit(gpa);
        apt.* = try quantizeSamples(gpa, pixel_mut.items, mpv);
    }
    var out: std.ArrayList(i32) = .empty;
    try out.appendSlice(gpa, apt.items);
    return out;
}

fn quantizeDiffPropCopy(gpa: Allocator, diff_mut: *std.ArrayList(pixel_type), dt: *std.ArrayList(i32), mpv: usize) !std.ArrayList(i32) {
    if (dt.items.len == 0) {
        clampSamples(diff_mut.items);
        dt.deinit(gpa);
        dt.* = try quantizeSamples(gpa, diff_mut.items, mpv);
    }
    var out: std.ArrayList(i32) = .empty;
    try out.appendSlice(gpa, dt.items);
    return out;
}

fn quantizeAbsDiffPropCopy(gpa: Allocator, diff_mut: *std.ArrayList(pixel_type), dt: *std.ArrayList(i32), adt: *std.ArrayList(i32), mpv: usize) !std.ArrayList(i32) {
    if (adt.items.len == 0) {
        // Side-effect call (fills `dt`); free the returned copy.
        var tmp = try quantizeDiffPropCopy(gpa, diff_mut, dt, mpv);
        tmp.deinit(gpa);
        for (diff_mut.items) |*v| v.* = @intCast(@abs(v.*));
        adt.deinit(gpa);
        adt.* = try quantizeSamples(gpa, diff_mut.items, mpv);
    }
    var out: std.ArrayList(i32) = .empty;
    try out.appendSlice(gpa, adt.items);
    return out;
}

fn quantizeWPCopy(gpa: Allocator, mpv: usize) !std.ArrayList(i32) {
    var out: std.ArrayList(i32) = .empty;
    errdefer out.deinit(gpa);
    if (mpv < 32) {
        try out.appendSlice(gpa, &.{ -127, -63, -31, -15, -7, -3, -1, 0, 1, 3, 7, 15, 31, 63, 127 });
    } else if (mpv < 64) {
        try out.appendSlice(gpa, &.{ -255, -191, -127, -95, -63, -47, -31, -23, -15, -11, -7, -5, -3, -1, 0, 1, 3, 5, 7, 11, 15, 23, 31, 47, 63, 95, 127, 191, 255 });
    } else {
        try out.appendSlice(gpa, &.{ -255, -223, -191, -159, -127, -111, -95, -79, -63, -55, -47, -39, -31, -27, -23, -19, -15, -13, -11, -9, -7, -6, -5, -4, -3, -2, -1, 0, 1, 2, 3, 4, 5, 6, 7, 9, 11, 13, 15, 19, 23, 27, 31, 39, 47, 55, 63, 79, 95, 111, 127, 159, 191, 223, 255 });
    }
    return out;
}

fn sortAndDedup(list: *std.ArrayList(i32)) void {
    std.mem.sort(i32, list.items, {}, std.sort.asc(i32));
    var out_len: usize = 0;
    for (list.items, 0..) |v, i| {
        if (i == 0 or v != list.items[out_len - 1]) {
            list.items[out_len] = v;
            out_len += 1;
        }
    }
    list.items.len = out_len;
}

/// Port of `QuantizeHistogram` (enc_ma.cc): quantile thresholds of the histogram.
pub fn quantizeHistogram(gpa: Allocator, histogram: []const u32, num_chunks: usize) !std.ArrayList(i32) {
    var out: std.ArrayList(i32) = .empty;
    errdefer out.deinit(gpa);
    if (histogram.len == 0 or num_chunks == 0) return out;
    var sum: u64 = 0;
    for (histogram) |h| sum += h;
    if (sum == 0) return out;
    var cumsum: u64 = 0;
    var threshold: u64 = 1;
    for (histogram, 0..) |h, i| {
        cumsum += h;
        if (cumsum * num_chunks >= threshold * sum) {
            try out.append(gpa, @intCast(i));
            while (cumsum * num_chunks >= threshold * sum) threshold += 1;
        }
    }
    // The last value covers the whole histogram and is not a threshold.
    _ = out.pop();
    return out;
}

const kSampleRange = 512;

/// Port of `ClampSamples`.
fn clampSamples(samples: []pixel_type) void {
    for (samples) |*v| {
        v.* = common.clamp1(v.*, -kSampleRange, kSampleRange);
    }
}

/// Port of `QuantizeSamples`: call with values in [-kSampleRange..kSampleRange].
pub fn quantizeSamples(gpa: Allocator, samples: []const pixel_type, num_chunks: usize) !std.ArrayList(i32) {
    var out: std.ArrayList(i32) = .empty;
    errdefer out.deinit(gpa);
    if (samples.len == 0) return out;
    var min_val: i32 = std.math.maxInt(i32);
    for (samples) |s| min_val = @min(min_val, s);
    var counts: [2 * kSampleRange + 1]u32 = .{0} ** (2 * kSampleRange + 1);
    for (samples) |s| {
        const sample_offset: u32 = @intCast(s - min_val);
        counts[sample_offset] += 1;
    }
    var thresholds = try quantizeHistogram(gpa, &counts, num_chunks);
    defer thresholds.deinit(gpa);
    for (thresholds.items) |*v| v.* += min_val;
    try out.appendSlice(gpa, thresholds.items);
    return out;
}

/// Port of `quantize_coordinate`.
fn quantizeCoordinate(gpa: Allocator, max_property_values: usize) !std.ArrayList(i32) {
    var out: std.ArrayList(i32) = .empty;
    errdefer out.deinit(gpa);
    var i: usize = 0;
    while (i + 1 < max_property_values) : (i += 1) {
        try out.append(gpa, @intCast((i + 1) * 256 / max_property_values - 1));
    }
    return out;
}

/// Port of `QuantMap`: to[i] = number of `from` thresholds less than i - bias.
fn quantMap(comptime T: type, gpa: Allocator, from: []const i32, to: *std.ArrayList(T), num_pegs: usize, bias: i32) !void {
    try to.resize(gpa, num_pegs);
    var mapped: usize = 0;
    for (0..num_pegs) |i| {
        while (mapped < from.len and @as(i32, @intCast(i)) - bias > from[mapped]) {
            mapped += 1;
        }
        to.items[i] = @intCast(mapped);
    }
}

/// Port of `SplitTreeSamples<S>`: permutes the samples so that [begin, pos)
/// contains values <= val and [pos, end) contains values > val.
fn splitTreeSamplesStatic(tree_samples: *TreeSamples, begin: usize, pos: usize, end: usize, prop: usize, val: u32) void {
    var begin_pos = begin;
    var end_pos = pos;
    while (true) {
        while (begin_pos < pos and tree_samples.propertyStatic(prop, begin_pos) <= val) {
            begin_pos += 1;
        }
        while (end_pos < end and tree_samples.propertyStatic(prop, end_pos) > val) {
            end_pos += 1;
        }
        if (begin_pos < pos and end_pos < end) {
            tree_samples.swap(begin_pos, end_pos);
        }
        begin_pos += 1;
        end_pos += 1;
        if (!(begin_pos < pos and end_pos < end)) break;
    }
}

fn splitTreeSamplesNonStatic(tree_samples: *TreeSamples, begin: usize, pos: usize, end: usize, prop: usize, val: u32) void {
    var begin_pos = begin;
    var end_pos = pos;
    while (true) {
        while (begin_pos < pos and tree_samples.propertyNonStatic(prop, begin_pos) <= val) {
            begin_pos += 1;
        }
        while (end_pos < end and tree_samples.propertyNonStatic(prop, end_pos) > val) {
            end_pos += 1;
        }
        if (begin_pos < pos and end_pos < end) {
            tree_samples.swap(begin_pos, end_pos);
        }
        begin_pos += 1;
        end_pos += 1;
        if (!(begin_pos < pos and end_pos < end)) break;
    }
}

/// Port of `CollectExtraBitsIncrease<S>` — slice-based fast form: the
/// multiplicity and property columns are passed as plain slices so the
/// per-sample pass walks contiguous arrays.
///
/// Single-scatter form: the original accumulated TWO RMW targets per
/// sample (the per-(p, sym) count row AND the per-p extra-bit total).
/// The extra-bit sum of a row, `sum_sym nbits(sym) * row[sym]`, is a pure
/// function of the count row (the token->nbits map is fixed), so the
/// second RMW — plus its per-sample multiply and table lookup — was
/// removed from this hot loop and the value is recomputed where the
/// sweep consumes it (`rowExtraBits`), over the row's nonzero extent
/// only (a ~0.2% fraction of the fill volume). Integer sums are exact,
/// so the sweep sees bit-identical values.
///
/// Split-phase profile note (d985d99c, e7, ReleaseFast, 3.2 GHz):
/// the scatter destination is L1-resident for every fill call of the
/// corpus (used rows × max_symbols ≤ 16 KB), and the loop runs at
/// ~11.5 cycles per sample with both scatters (measured). That floor was
/// probed with five measured alternatives, all of which LOST against the
/// plain loop and are recorded here so they are not retried:
///   - software prefetch of the RMW line (rw=.write, D=32): ±0%; the
///     destination is already L1, there is no latency to hide;
///   - run accumulation in registers (flush at (p, tok) boundaries):
///     +55% — (p, tok) runs average 1.36 samples, so the flush path runs
///     at 73% of samples on an unpredictable branch;
///   - register accumulation of the extra-bits RMW only (p runs average
///     10 455 samples, the branch is ~free): +5%, still no win — the
///     ebi RMW hides behind the count_increase RMW;
///   - parity double-buffering (two interleaved tables to break
///     store-forward chains): +4% — chains are not the limiter;
///   - fusing predictors into one pass (14 tables): ×2.4 slower; even
///     groups of 2 (×1.5) lose — each extra rt-token stream + scatter
///     region costs more than the redundant (p, cnt) loads it saves.
/// The phase timers (`--timing`) and the bucket trace print the live
/// numbers if this is ever revisited. Both fills are `noinline` on
/// purpose: this loop is layout-sensitive, and an inlined copy inside
/// findBestSplit measured 33% slower once the phase timers were added
/// around the call site (identical instructions, different placement).
noinline fn collectExtraBitsIncreaseStatic(
    sample_counts: []const u16,
    static_prop_vals: []const u16,
    rtokens: []const u8,
    count_increase: []i32,
    begin: usize,
    end: usize,
    max_symbols: usize,
) void {
    for (begin..end) |idx| {
        const t = rtokens[idx];
        const cnt = sample_counts[idx];
        const p = static_prop_vals[idx];
        count_increase[@as(usize, p) * max_symbols + t] += @intCast(cnt);
    }
}

/// Non-static-property twin of the Static fill above (`u8` column); see
/// the profile note there.
noinline fn collectExtraBitsIncreaseNonStatic(
    sample_counts: []const u16,
    nonstatic_prop_vals: []const u8,
    rtokens: []const u8,
    count_increase: []i32,
    begin: usize,
    end: usize,
    max_symbols: usize,
) void {
    for (begin..end) |idx| {
        const t = rtokens[idx];
        const cnt = sample_counts[idx];
        const p = nonstatic_prop_vals[idx];
        count_increase[@as(usize, p) * max_symbols + t] += @intCast(cnt);
    }
}

/// Keyed chunk-pipelined form of one predictor's fill pass (the phase
/// FindBestSplit spends most of the encode in).
///
/// Form: instead of the plain three-input-stream scatter — `t`, `cnt`,
/// `p` loads plus an `imul/lea`-computed RMW address per sample — the
/// property's cell keys `p * max_symbols + t` are materialized into a
/// ping-pong buffer pair and the pass runs as two lean loops: a key
/// build with no RMW chain and a histogram pass with no address
/// arithmetic (`table[key] += cnt`). The build of chunk c+1 is
/// software-pipelined 1:1 into the histogram pass of chunk c, so the
/// chain-free build uops fill the histogram pass's idle ports: measured
/// on the reference photo/art root fills, 3.5 -> 2.2 ns per sample
/// (-37%).
///
/// The buffer pair holds one `kFillChunk`-sample chunk each, so the
/// scratch stays a couple of MB regardless of the node range (the fill
/// is a pure accumulation and integer addition is commutative/
/// associative, so chunk boundaries cannot change any table cell). The
/// produced `count_increase` contents are the same integers the plain
/// per-predictor form accumulates, in a regrouped order — every consumer
/// downstream (the sweep, the row derivation) sees bit-identical values
/// and makes identical decisions.
///
/// Key width: `u16` when `prop_size * max_symbols <= 65536` (the common
/// case — tokens are u8, so `max_symbols <= 256`, and property-value
/// ranges are quantized), `u32` otherwise; both index the same cell
/// `p * max_symbols + t`.
const kFillChunk: usize = 1 << 18;

noinline fn fillKeyedChunkPipelined(
    comptime KeyT: type,
    sample_counts: []const u16,
    prop_vals: anytype, // []const u16 (static) or []const u8 (non-static)
    rtokens: []const u8, // this predictor's residual-token column
    count_increase: []i32,
    begin: usize,
    end: usize,
    max_symbols: usize,
    ka: []KeyT,
    kb: []KeyT,
) void {
    const chunk = ka.len;
    // Priming build: the first chunk's keys into `ka`.
    {
        const c_end = @min(begin + chunk, end);
        for (begin..c_end, 0..) |idx, k| {
            ka[k] = @intCast(@as(usize, prop_vals[idx]) * max_symbols + rtokens[idx]);
        }
    }
    var cur = ka;
    var nxt = kb;
    var c_begin = begin;
    while (c_begin < end) {
        const c_end = @min(c_begin + chunk, end);
        const n = c_end - c_begin;
        if (c_end < end) {
            // Pipelined pass: histogram of this chunk's keys interleaved
            // with the key build of the NEXT chunk (both buffers are
            // chunk-sized, so the next chunk is never longer than the
            // one being histogrammed; the `k < nn` guard covers the final
            // short tail).
            const n_end = @min(c_end + chunk, end);
            const nn = n_end - c_end;
            var k: usize = 0;
            while (k < n) : (k += 1) {
                count_increase[cur[k]] += @as(i32, sample_counts[c_begin + k]);
                if (k < nn) {
                    const j = c_end + k;
                    nxt[k] = @intCast(@as(usize, prop_vals[j]) * max_symbols + rtokens[j]);
                }
            }
        } else {
            for (cur[0..n], 0..) |key, k| {
                count_increase[key] += @as(i32, sample_counts[c_begin + k]);
            }
        }
        const tmp = cur;
        cur = nxt;
        nxt = tmp;
        c_begin = c_end;
    }
}

/// Ping-pong key buffers of one lane's keyed fills, `kFillChunk` samples
/// wide (u16 and/or u32 pairs, allocated per findBestSplit for exactly the
/// width classes the property set can produce). Empty slices mean the
/// width was never needed (the plain scatter fill runs instead).
const KeyedFillScratch = struct {
    k16_a: []u16 = &.{},
    k16_b: []u16 = &.{},
    k32_a: []u32 = &.{},
    k32_b: []u32 = &.{},

    fn deinit(self: *KeyedFillScratch, gpa: Allocator) void {
        if (self.k16_a.len > 0) {
            gpa.free(self.k16_a);
            gpa.free(self.k16_b);
        }
        if (self.k32_a.len > 0) {
            gpa.free(self.k32_a);
            gpa.free(self.k32_b);
        }
        self.* = .{};
    }
};

/// Extra-bit total of one (property-value) count row:
/// `sum over symbols of nbits(symbol) * row[symbol]` — the exact
/// integer the removed per-sample RMW accumulated (a regrouping of the
/// same summands, so the total is bit-identical).
inline fn rowExtraBits(row: []const i32, max_symbols: usize) usize {
    var total: usize = 0;
    var sym: usize = 0;
    while (sym + 8 <= max_symbols) : (sym += 8) {
        inline for (0..8) |k| {
            total +%= @as(usize, kNbitsOfToken[sym + k]) * @as(usize, @intCast(row[sym + k]));
        }
    }
    while (sym < max_symbols) : (sym += 1) {
        total +%= @as(usize, kNbitsOfToken[sym]) * @as(usize, @intCast(row[sym]));
    }
    return total;
}

/// Optional split-phase statistics (printed when `timing` is on): node count
/// and the sweep-loop volume of FindBestSplit, the dominant cost of a
/// learned-tree encode. The whole block folds away at comptime when the
/// build-time switch is off (bits.sys.instrumentation — see the
/// master-switch doc there).
pub var timing: bool = false;

/// The runtime `--timing` switch ANDed with the build-time master switch:
/// comptime false in non-instrumented builds, so the `if (timingOn())`
/// sites below (stat counters, sub-phase timers, the lane-choice branch)
/// fold away entirely instead of compiling to a never-taken check.
inline fn timingOn() bool {
    if (!sys.instrumentation) return false;
    return timing;
}

var stat_nodes: usize = 0;
var stat_sweep_steps: usize = 0;
var stat_estimate_calls: usize = 0;
var stat_symbol_steps: usize = 0;
var stat_sample_passes: usize = 0;
var stat_fill_iters: usize = 0;
/// Fill volume avoided by the constant-property fast exit of
/// `propFillSweep` (the per-predictor passes that would have run over the
/// node's samples only to feed a sweep with zero steps).
var stat_skipped_fill_iters: usize = 0;
var dump_pending: bool = true;
// Phase wall-clock accumulators (CLOCK_MONOTONIC), development aid only.
var stat_hist_ns: u64 = 0;
var stat_fill_ns: u64 = 0;
var stat_sweep_ns: u64 = 0;
// Sub-phase timers of the node loop (development aid for the split profile).
var stat_maxscan_ns: u64 = 0;
var stat_rows_ns: u64 = 0;
var stat_fold_ns: u64 = 0;
var stat_splitpart_ns: u64 = 0;

// Fill-call tracing (active with `--timing`): time/iteration distribution
// over the touched `count_increase` footprint, to attribute the scatter
// cost to cache levels instead of guessing. Comptime-off with the build
// switch, like every probe here.
fn traceOn() bool {
    if (!sys.instrumentation) return false;
    return timing;
}

const FillBucket = struct {
    calls: usize = 0,
    iters: usize = 0,
    ns: u64 = 0,
};
var fill_buckets: [5]FillBucket = @splat(.{});

fn fillBucketOf(touched_bytes: usize) usize {
    if (touched_bytes < 16 * 1024) return 0; // fits L1 easily
    if (touched_bytes < 48 * 1024) return 1; // L1 borderline
    if (touched_bytes < 192 * 1024) return 2; // L2-class
    if (touched_bytes < 768 * 1024) return 3; // L2 overflow / L3
    return 4; // L3/DRAM
}

/// One-shot dump of a large fill call's input columns (offline
/// micro-benchmarking aid). Layout: [7]usize header {variant, begin, end,
/// max_symbols, prop_size, col_len, n_preds}, then the property column
/// (u32 or u8 per variant), then n_preds ResidualToken columns, then the
/// u16 counts column.
fn dumpFillCall(
    variant: u32, // 0 = static (u16 column), 1 = non-static (u8 column)
    begin: usize,
    end: usize,
    max_symbols: usize,
    prop_size: usize,
    n: usize,
    n_preds: usize,
    prop_col_u16: []const u16,
    prop_col_u8: []const u8,
    rtoks: []const []const u8,
    counts_col: []const u16,
) void {
    if (!sys.instrumentation) return; // the dump is a dev aid, never in lean builds
    if (builtin.os.tag != .linux) return; // the dump is a Linux-only dev aid
    if (!dump_pending or n < 1_000_000) return;
    dump_pending = false;
    // Raw syscalls: no Io handle is threaded down to this depth, and this
    // is a development aid only (mirrors the bits.sys probe pattern).
    const fd = std.os.linux.open("/tmp/fill_dump.bin", .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
    if (fd < 0) return;
    defer _ = std.os.linux.close(@intCast(fd));
    const W = struct {
        fd: i32,
        broken: bool = false,
        fn put(w: *@This(), bytes: []const u8) void {
            if (w.broken) return;
            var off: usize = 0;
            while (off < bytes.len) {
                const written = std.os.linux.write(@intCast(w.fd), bytes.ptr + off, bytes.len - off);
                if (written < 0) {
                    w.broken = true;
                    return;
                }
                off += @intCast(written);
            }
        }
    }{ .fd = @intCast(fd) };
    var w = W;
    const col_len = rtoks[0].len;
    const hdr: [7]usize = .{ @as(usize, variant), begin, end, max_symbols, prop_size, col_len, n_preds };
    w.put(std.mem.sliceAsBytes(&hdr));
    if (variant == 0) {
        w.put(std.mem.sliceAsBytes(prop_col_u16[0..@min(prop_col_u16.len, col_len)]));
    } else {
        w.put(prop_col_u8[0..@min(prop_col_u8.len, col_len)]);
    }
    for (rtoks[0..n_preds]) |rc| w.put(std.mem.sliceAsBytes(rc[0..@min(rc.len, col_len)]));
    w.put(std.mem.sliceAsBytes(counts_col[0..@min(counts_col.len, col_len)]));
    std.debug.print("[trace] dumped fill call: variant={d} n={d} ps={d} ms={d} preds={d} -> /tmp/fill_dump.bin\n", .{ variant, n, prop_size, max_symbols, n_preds });
}

fn recordFillCall(
    n: usize,
    prop_size: usize,
    rows_used: usize,
    max_symbols: usize,
    elapsed_ns: u64,
) void {
    if (!sys.instrumentation) return;
    const touched = rows_used * max_symbols * 4;
    const b = fillBucketOf(touched);
    fill_buckets[b].calls += 1;
    fill_buckets[b].iters += n;
    fill_buckets[b].ns += elapsed_ns;
    if (elapsed_ns >= 200_000) {
        std.debug.print("[trace] fill n={d} ps={d} rows={d} ms={d} tbl={d}KB el={d}ms\n", .{ n, prop_size, rows_used, max_symbols, touched / 1024, elapsed_ns / std.time.ns_per_ms });
    }
}

fn monoNs() u64 {
    return sys.monotonicNs();
}

fn printSplitStats() void {
    if (!sys.instrumentation) return;
    if (!timingOn()) return;
    const ms = struct {
        fn f(ns: u64) u64 {
            return ns / std.time.ns_per_ms;
        }
    }.f;
    std.debug.print("[timing] split: nodes={d} fill_iters={d} skipped_fill_iters={d} fill_ms={d} sweep_steps={d} symbol_steps={d} sweep_ms={d} hist_ms={d} sample_passes={d}\n", .{ stat_nodes, stat_fill_iters, stat_skipped_fill_iters, ms(stat_fill_ns), stat_sweep_steps, stat_symbol_steps, ms(stat_sweep_ns), ms(stat_hist_ns), stat_sample_passes });
    if (traceOn()) {
        const labels = [5][]const u8{ "<16KB  ", "16-48KB", "48-192 ", "192-768", ">=768KB" };
        for (labels, 0..) |label, b| {
            const fb = fill_buckets[b];
            if (fb.calls == 0) continue;
            std.debug.print("[trace] bucket {s}: calls={d} iters={d} ms={d} ns/iter={d}\n", .{ label, fb.calls, fb.iters, ms(fb.ns), if (fb.iters == 0) 0 else fb.ns / fb.iters });
        }
        for (&fill_buckets) |*fb| fb.* = .{};
    }
    std.debug.print("[timing] split: subphases maxscan_ms={d} rows_ms={d} fold_ms={d} splitpart_ms={d}\n", .{ ms(stat_maxscan_ns), ms(stat_rows_ns), ms(stat_fold_ns), ms(stat_splitpart_ns) });
    std.debug.print("[timing] split: estimate_bits_calls={d} rest_ms={d}\n", .{ stat_estimate_calls, 0 });
    stat_nodes = 0;
    stat_sweep_steps = 0;
    stat_estimate_calls = 0;
    stat_symbol_steps = 0;
    stat_sample_passes = 0;
    stat_fill_iters = 0;
    stat_skipped_fill_iters = 0;
    stat_hist_ns = 0;
    stat_fill_ns = 0;
    stat_sweep_ns = 0;
    stat_maxscan_ns = 0;
    stat_rows_ns = 0;
    stat_fold_ns = 0;
    stat_splitpart_ns = 0;
    // dump_pending is NOT reset: one dump per process (an animation with
    // hundreds of frames must not write hundreds of 68 MB dumps to /tmp).
}

/// Cost of one side of a candidate split for one (property, value):
/// the entropy bits plus a predictor-change penalty (FindBestSplit's
/// CostInfo; hoisted to file scope for the per-property scratch below).
const CostInfo = struct {
    cost: f32 = std.math.floatMax(f32),
    extra_cost: f32 = 0,
    pred: Predictor = .zero,

    fn total(self: *const CostInfo) f32 {
        return self.cost + self.extra_cost;
    }
};

/// Per-property scratch of the FindBestSplit property pass: the buffers the
/// sequential form kept in node-shared ArrayLists, one private set per
/// property so that independent threads can compute whole properties
/// concurrently without sharing any mutable state. Every buffer is sized
/// once per findBestSplit call to the root node's bounds (every node's
/// token range and property-value range is a subrange) and starts
/// all-zero; the fill/sweep discipline of the sequential form re-zeroes
/// exactly the cells it wrote after each pass, so the buffers re-enter
/// every property pass all-zero just the same.
const PropScratch = struct {
    count_increase: []i32 = &.{},
    prop_value_used_count: []i32 = &.{},
    costs_l: []CostInfo = &.{},
    costs_r: []CostInfo = &.{},
    counts_above: []i32 = &.{},
    counts_below: []i32 = &.{},
    first_used: usize = 0,
    last_used: usize = 0,
};

fn freePropScratch(gpa: Allocator, s: *PropScratch) void {
    gpa.free(s.count_increase);
    gpa.free(s.prop_value_used_count);
    gpa.free(s.costs_l);
    gpa.free(s.costs_r);
    gpa.free(s.counts_above);
    gpa.free(s.counts_below);
    s.* = .{};
}

/// Row-source state of one lane's property passes. The per-predictor
/// histogram rows that every property's sweep seeds from can either be
/// scattered over the node's range (the original rows phase, 14 passes
/// over [begin, end)) or DERIVED from any single property's fill tables:
/// summing `count_increase` over the property's used-value rows regroups
/// the same per-sample integer additions, so the derived row is exactly
/// the scattered row. The first property of the lane that actually runs
/// its fills becomes the donor and derives the rows as a byproduct of
/// its own per-predictor fill passes (the sum costs `used_rows ×
/// max_symbols` adds instead of a `range`-long scatter pass); when the
/// donor's table is too wide for the node's range the lane falls back to
/// the scatter. Either way the rows land in the lane's private buffers,
/// so no lane ever reads another lane's rows and the old barrier between
/// the rows phase and the sweep phase disappears.
const RowPlan = enum {
    /// No property has run its fills yet; the next one that does supplies
    /// the rows (derived or scattered).
    pending,
    /// This property derives the rows inside its per-predictor loop.
    deriving,
    /// The rows are complete in the lane's buffers (scattered fallback
    /// or an earlier donor already finished).
    ready,
};

/// One property's heavy pass of FindBestSplit (the phase the split search
/// spends ~2/3 of the whole encode in): the used-value histogram, and for
/// every predictor the count-increase fill plus the incremental sweep
/// that folds each used property value's rows into above/below costs.
/// Pure given the node's read-only columns and the per-property scratch —
/// no allocation, no shared mutable state — which is what makes the
/// property lanes of a node safely (and bit-exactly) parallelizable.
/// `row_plan` is null on the sequential path (the rows exist already);
/// a lane passes its plan so its first running property can derive or
/// scatter the lane's rows (see RowPlan).
fn propFillSweep(
    tree_samples: *const TreeSamples,
    rtoks: []const []const u8,
    counts: []i32,
    counts_stride: usize,
    tot_extra_bits: []usize,
    sample_counts: []const u16,
    begin: usize,
    end: usize,
    max_symbols: usize,
    num_predictors: usize,
    node_predictor: Predictor,
    change_pred_penalty: f32,
    prop: usize,
    s: *PropScratch,
    row_plan: ?*RowPlan,
    keys: ?*KeyedFillScratch,
) void {
    const prop_size = tree_samples.numPropertyValues(prop);

    @memset(s.prop_value_used_count[0..prop_size], 0);
    var first_used: usize = prop_size;
    var last_used: usize = 0;

    var hist_t0: u64 = 0;
    if (timingOn()) hist_t0 = monoNs();
    if (prop < tree_samples.numStaticProps()) {
        const prop_vals = tree_samples.static_props[prop].items;
        for (prop_vals[begin..end]) |p| {
            s.prop_value_used_count[p] += 1;
            last_used = @max(last_used, p);
            first_used = @min(first_used, p);
        }
    } else {
        const prop_idx = prop - tree_samples.numStaticProps();
        const prop_vals = tree_samples.props.items[prop_idx].items;
        for (prop_vals[begin..end]) |p| {
            s.prop_value_used_count[p] += 1;
            last_used = @max(last_used, p);
            first_used = @min(first_used, p);
        }
    }
    if (timingOn()) stat_hist_ns += monoNs() - hist_t0;

    // Constant-property fast exit: when every sample of the node carries
    // the same property value (first_used == last_used), the sweep loop
    // below runs zero iterations — the split candidate set of this
    // property is empty — and the fill's rows are written only to be
    // re-zeroed. Skipping the per-predictor fill+sweep pass entirely is
    // therefore bit-identical by construction (the sequential fold also
    // skips the property: `first_used >= last_used`). This is the common
    // case, not an edge: the static channel/group properties become
    // constant in every descendant of a split on them (and they split
    // early — they head the property order), and palette/flat-art
    // regions make non-static properties constant too.
    if (first_used >= last_used) {
        // Still publish the (equal) bounds: the sequential fold's own
        // guard must see them for THIS node, not a stale pair from an
        // earlier node's pass on the same property scratch.
        s.first_used = first_used;
        s.last_used = last_used;
        if (timingOn()) stat_skipped_fill_iters += (end - begin) * num_predictors;
        return;
    }

    @memset(s.costs_l[0..prop_size], CostInfo{});
    @memset(s.costs_r[0..prop_size], CostInfo{});
    s.first_used = first_used;
    s.last_used = last_used;

    // Lane row source: this property's fills will run, so it supplies the
    // lane's per-predictor rows. Derived when the donor's used-value
    // window is narrow relative to the range (the sum over
    // `used_rows × max_symbols` cells costs a fraction of one scatter
    // pass over `end - begin` samples), scattered otherwise. Integer
    // equality of both forms: the scatter adds each sample's count into
    // row[t] in sample order, the derivation adds the same counts
    // regrouped by property value — the same summands, so the totals are
    // exact and every consumer downstream is bit-identical.
    var deriving = false;
    if (row_plan) |rp| {
        if (rp.* == .pending) {
            const used_rows = last_used - first_used + 1;
            if (used_rows * max_symbols < (end - begin) * 5) {
                rp.* = .deriving;
                deriving = true;
            } else {
                // Scatter fallback: the original rows phase over this
                // lane's private buffer (14 passes over the range).
                @memset(counts[0 .. num_predictors * counts_stride], 0);
                for (0..num_predictors) |p2| {
                    const rtok = rtoks[p2];
                    const row_base = p2 * counts_stride;
                    for (rtok[begin..end], begin..end) |t, i| {
                        counts[row_base + t] += sample_counts[i];
                    }
                    tot_extra_bits[p2] = rowExtraBits(counts[row_base..], max_symbols);
                }
                rp.* = .ready;
            }
        }
    }

    // For all predictors — the cost of each side of the split. Each
    // predictor's fill runs the keyed chunk-pipelined form when the
    // lane's key buffers cover this (node, property)'s cell-key range
    // (see `fillKeyedChunkPipelined`; bit-identical table contents),
    // otherwise the plain scatter. `--timing` keeps the plain form so the
    // per-phase profile and the fill trace keep their granularity.
    for (0..num_predictors) |pred| {
        if (timingOn()) stat_fill_iters += end - begin;
        var fill_t0: u64 = 0;
        var sweep_t0: u64 = 0;
        if (timingOn()) fill_t0 = monoNs();
        var keyed_filled = false;
        if (!timingOn()) {
            if (keys) |ks| {
                if (prop_size * max_symbols <= @as(usize, std.math.maxInt(u16)) + 1 and ks.k16_a.len > 0) {
                    if (prop < tree_samples.numStaticProps()) {
                        fillKeyedChunkPipelined(u16, sample_counts, tree_samples.static_props[prop].items, rtoks[pred], s.count_increase, begin, end, max_symbols, ks.k16_a, ks.k16_b);
                    } else {
                        const prop_idx = prop - tree_samples.numStaticProps();
                        fillKeyedChunkPipelined(u16, sample_counts, tree_samples.props.items[prop_idx].items, rtoks[pred], s.count_increase, begin, end, max_symbols, ks.k16_a, ks.k16_b);
                    }
                    keyed_filled = true;
                } else if (ks.k32_a.len > 0) {
                    if (prop < tree_samples.numStaticProps()) {
                        fillKeyedChunkPipelined(u32, sample_counts, tree_samples.static_props[prop].items, rtoks[pred], s.count_increase, begin, end, max_symbols, ks.k32_a, ks.k32_b);
                    } else {
                        const prop_idx = prop - tree_samples.numStaticProps();
                        fillKeyedChunkPipelined(u32, sample_counts, tree_samples.props.items[prop_idx].items, rtoks[pred], s.count_increase, begin, end, max_symbols, ks.k32_a, ks.k32_b);
                    }
                    keyed_filled = true;
                }
            }
        }
        if (!keyed_filled) {
            if (prop < tree_samples.numStaticProps()) {
                collectExtraBitsIncreaseStatic(sample_counts, tree_samples.static_props[prop].items, rtoks[pred], s.count_increase, begin, end, max_symbols);
            } else {
                const prop_idx = prop - tree_samples.numStaticProps();
                collectExtraBitsIncreaseNonStatic(sample_counts, tree_samples.props.items[prop_idx].items, rtoks[pred], s.count_increase, begin, end, max_symbols);
            }
        }
        if (timingOn()) {
            stat_fill_ns += monoNs() - fill_t0;
            sweep_t0 = monoNs();
            if (traceOn()) recordFillCall(end - begin, prop_size, last_used - first_used + 1, max_symbols, monoNs() - fill_t0);
            if (traceOn()) {
                if (prop < tree_samples.numStaticProps()) {
                    dumpFillCall(0, begin, end, max_symbols, prop_size, end - begin, num_predictors, tree_samples.static_props[prop].items, &.{}, rtoks[0..num_predictors], sample_counts);
                } else {
                    const pdi = prop - tree_samples.numStaticProps();
                    dumpFillCall(1, begin, end, max_symbols, prop_size, end - begin, num_predictors, &.{}, tree_samples.props.items[pdi].items, rtoks[0..num_predictors], sample_counts);
                }
            }
        }
        if (deriving) {
            // Derive this predictor's histogram row from the fill table
            // before the sweep consumes it: row[t] = sum over used property
            // values of count_increase[p][t] — the same integer summands
            // the scatter pass would add, regrouped by property value.
            // Rows outside [first_used, last_used] are zero (the fill only
            // writes used rows) and holes inside are zero too, so summing
            // the whole window is exact. The LAST_USED row is special: the
            // sweep loop runs i < last_used, so nothing consumes it inside
            // the pred loop — the next predictor's fill would add onto its
            // leftover (the all-zero re-entry discipline is restored only
            // by the single cleanup after the loop). The derivation
            // captures it here and zeroes it immediately, so every pred's
            // fill adds onto a zero row and the captured sum is exact.
            const out_row = counts[pred * counts_stride ..][0..max_symbols];
            for (0..max_symbols) |t| out_row[t] = 0;
            var pv = first_used;
            while (pv <= last_used) : (pv += 1) {
                const trow = s.count_increase[pv * max_symbols ..][0..max_symbols];
                for (0..max_symbols) |t| out_row[t] += trow[t];
            }
            for (0..max_symbols) |t| {
                s.count_increase[last_used * max_symbols + t] = 0;
            }
            tot_extra_bits[pred] = rowExtraBits(out_row, max_symbols);
        }
        @memcpy(s.counts_above[0..max_symbols], counts[pred * counts_stride ..][0..max_symbols]);
        @memset(s.counts_below[0..max_symbols], 0);
        var extra_bits_below: usize = 0;
        // last_used is excluded: neither side is empty.
        var i = first_used;
        while (i < last_used) : (i += 1) {
            if (s.prop_value_used_count[i] == 0) continue;
            const row = s.count_increase[i * max_symbols ..][0..max_symbols];
            // Extra bits carried by this value's row (what the removed
            // per-sample second scatter used to accumulate — the same
            // integer sum, regrouped by symbol).
            extra_bits_below += rowExtraBits(row, max_symbols);
            // 8-wide incremental update: above -= row, below += row,
            // row = 0. Integer SIMD is exact, so the resulting histograms
            // match the scalar reference.
            var sym: usize = 0;
            while (sym + 8 <= max_symbols) : (sym += 8) {
                const inc: Vec8i = row[sym..][0..8].*;
                const ab: Vec8i = s.counts_above[sym..][0..8].*;
                const bl: Vec8i = s.counts_below[sym..][0..8].*;
                s.counts_above[sym..][0..8].* = ab -% inc;
                s.counts_below[sym..][0..8].* = bl +% inc;
                row[sym..][0..8].* = @as(Vec8i, @splat(0));
            }
            while (sym < max_symbols) : (sym += 1) {
                s.counts_above[sym] -= row[sym];
                s.counts_below[sym] += row[sym];
                row[sym] = 0;
            }
            if (timingOn()) {
                stat_sweep_steps += 1;
                stat_estimate_calls += 2;
                stat_symbol_steps += 2 * max_symbols;
            }
            const rcost = estimateBits(s.counts_above[0..max_symbols], max_symbols) +
                @as(f32, @floatFromInt(tot_extra_bits[pred] - extra_bits_below));
            const lcost = estimateBits(s.counts_below[0..max_symbols], max_symbols) +
                @as(f32, @floatFromInt(extra_bits_below));
            var penalty: f32 = 0;
            // Do not discourage moving away from Weighted.
            if (tree_samples.predictorFromIndex(pred) != node_predictor and
                node_predictor != .weighted)
            {
                penalty = change_pred_penalty;
            }
            // On ties prefer Zero, penalize Weighted.
            if (tree_samples.predictorFromIndex(pred) == .weighted) {
                penalty += 1e-8;
            }
            if (tree_samples.predictorFromIndex(pred) == .zero) {
                penalty -= 1e-8;
            }
            if (rcost + penalty < s.costs_r[i - first_used].total()) {
                s.costs_r[i - first_used].cost = rcost;
                s.costs_r[i - first_used].extra_cost = penalty;
                s.costs_r[i - first_used].pred = tree_samples.predictorFromIndex(pred);
            }
            if (lcost + penalty < s.costs_l[i - first_used].total()) {
                s.costs_l[i - first_used].cost = lcost;
                s.costs_l[i - first_used].extra_cost = penalty;
                s.costs_l[i - first_used].pred = tree_samples.predictorFromIndex(pred);
            }
        }
        if (timingOn()) stat_sweep_ns += monoNs() - sweep_t0;
    }
    // Cleanup for last_used (the row the fill wrote but the sweep never
    // consumed).
    for (0..max_symbols) |sym| {
        s.count_increase[last_used * max_symbols + sym] = 0;
    }
}

/// One parallel lane of a node's property passes: a strided property set
/// computed by a worker thread. All inputs are read-only for the duration
/// of the thread; every mutable output (per-property scratch, per-lane
/// histogram rows and extra-bit totals) is private to the lane, so lanes
/// share no mutable state at all and need no rendezvous — the row source
/// (see RowPlan) is derived or scattered into the lane's own buffers by
/// its first running property.
const SplitLaneJob = struct {
    tree_samples: *const TreeSamples,
    rtoks: []const []const u8,
    /// This lane's private per-predictor histogram rows, `counts_stride`
    /// wide, filled from the RowPlan of the lane's first running property.
    counts: []i32,
    counts_stride: usize,
    /// Extra-bit totals per predictor over this lane's rows.
    tot_extra_bits: []usize,
    sample_counts: []const u16,
    begin: usize,
    end: usize,
    max_symbols: usize,
    num_predictors: usize,
    node_predictor: Predictor,
    change_pred_penalty: f32,
    scratch: []PropScratch,
    /// Lane properties by stride (`prop_lo + k * prop_stride`): the
    /// round-robin assignment balances the cheap static-property passes
    /// (small scatter tables) against the heavy non-static ones across
    /// lanes, unlike the previous contiguous ranges which put both
    /// statics on one lane. With the round-robin, lane 0's first
    /// property is the channel property and lane 1's the group property
    /// — the narrowest tables — so the row-donating property of each lane
    /// is a static one whose fill table sums in a few rows.
    prop_lo: usize,
    prop_hi: usize,
    prop_stride: usize = 1,
    /// This lane's private keyed-fill ping-pong buffers (see
    /// `fillKeyedPipelined`).
    keys: *KeyedFillScratch,
};

fn laneSweeps(job: *SplitLaneJob) void {
    var plan: RowPlan = .pending;
    var prop = job.prop_lo;
    while (prop < job.prop_hi) : (prop += job.prop_stride) {
        propFillSweep(job.tree_samples, job.rtoks, job.counts, job.counts_stride, job.tot_extra_bits, job.sample_counts, job.begin, job.end, job.max_symbols, job.num_predictors, job.node_predictor, job.change_pred_penalty, prop, &job.scratch[prop], &plan, job.keys);
    }
}

/// One lane: run this lane's property fill+sweep passes. Constant
/// properties exit early inside propFillSweep and leave the RowPlan
/// pending, so the lane's first NON-constant property becomes the row
/// donor (or scatters the fallback rows) for the properties after it.
fn splitLaneWorker(job: *SplitLaneJob) void {
    laneSweeps(job);
}

/// Port of `FindBestSplit` — greedy tree construction over the collected samples.
pub fn findBestSplit(
    gpa: Allocator,
    tree_samples: *TreeSamples,
    threshold: f32,
    mul_info: []const ModularMultiplierInfo,
    initial_static_prop_range: StaticPropRange,
    fast_decode_multiplier: f32,
    tree: *Tree,
) !void {
    const NodeInfo = struct {
        pos: usize,
        begin: usize,
        end: usize,
        static_prop_range: StaticPropRange,
    };
    var nodes: std.ArrayList(NodeInfo) = .empty;
    defer nodes.deinit(gpa);
    try nodes.append(gpa, .{
        .pos = 0,
        .begin = 0,
        .end = tree_samples.numDistinctSamples(),
        .static_prop_range = initial_static_prop_range,
    });

    const num_predictors = tree_samples.numPredictors();
    const num_properties = tree_samples.numProperties();

    // Per-property scratch (see PropScratch): allocated once for the
    // whole greedy construction at the root node's bounds and reused by
    // every node's property passes — sequential or threaded lane, the
    // same buffers, the same zeroing discipline, the same decisions.
    // (This replaces the node-shared ArrayLists of the original port,
    // whose lazy resize/memset storm is gone along with the sharing.)
    var scratch = try gpa.alloc(PropScratch, num_properties);
    defer {
        for (scratch) |*s| freePropScratch(gpa, s);
        gpa.free(scratch);
    }
    for (scratch) |*s| s.* = .{};
    var root_max_symbols: usize = 1;
    for (0..num_predictors) |pred| {
        for (tree_samples.rTokens(pred)) |t| {
            const t1: usize = @as(usize, t) + 1;
            if (t1 > root_max_symbols) root_max_symbols = t1;
        }
    }
    for (scratch, 0..) |*s, prop| {
        const prop_size = tree_samples.numPropertyValues(prop);
        s.count_increase = try gpa.alloc(i32, prop_size * root_max_symbols);
        @memset(s.count_increase, 0);
        s.prop_value_used_count = try gpa.alloc(i32, prop_size);
        @memset(s.prop_value_used_count, 0);
        s.costs_l = try gpa.alloc(CostInfo, prop_size);
        s.costs_r = try gpa.alloc(CostInfo, prop_size);
        s.counts_above = try gpa.alloc(i32, root_max_symbols);
        s.counts_below = try gpa.alloc(i32, root_max_symbols);
    }

    // Per-node histogram scratch, sized once at the root's bounds and
    // reused by every node (the per-predictor rows are strided by
    // root_max_symbols; a node's own tokens all lie below its own
    // max_symbols <= root_max_symbols, so the row tail stays zero and
    // every [0..max_symbols] slice below is exactly the node's histogram).
    // This removes the per-node ArrayList resize + memset churn and lets
    // the histogram/extra-bit totals be built in the same single pass
    // that computes max_symbols (two passes saved per node).
    const counts_stride: usize = root_max_symbols;
    var counts_root = try gpa.alloc(i32, counts_stride * num_predictors);
    defer gpa.free(counts_root);
    var tot_extra_buf: std.ArrayList(usize) = .empty;
    defer tot_extra_buf.deinit(gpa);
    try tot_extra_buf.resize(gpa, num_predictors);
    var tot_extra_bits = tot_extra_buf.items;
    // The per-sample multiplicity / property columns, hoisted out of the
    // per-node passes (single indirection instead of double).
    const sample_counts = tree_samples.sample_counts.items;

    // Property lanes: the per-property fill+sweep of one node are pure
    // functions of the node's read-only columns, so big nodes distribute
    // the properties over `n_lanes` strided sets — one runs in this
    // thread, the others in spawned threads joined before the sequential
    // fold. Every lane writes only its own per-property scratch AND its
    // own per-predictor row buffers (each lane's rows are derived or
    // scattered by the lane itself — see RowPlan), so the computed costs
    // — and therefore the tree, and the whole bitstream — are exactly
    // the sequential form's; only wall time differs.
    // `--timing` keeps the sequential form so the per-phase profile and
    // the fill trace stay single-threaded and additive.
    const kSplitLaneMinRange: usize = 512;
    const kMaxSplitLanes: usize = 4;
    const cpu_hint: usize = std.Thread.getCpuCount() catch 1;
    const n_lanes: usize = @min(@min(num_properties, @max(1, cpu_hint)), kMaxSplitLanes);
    const lanes_possible = !timingOn() and num_properties >= 2 and n_lanes >= 2;

    // Per-lane private row buffers (the row source of a lane's sweeps —
    // see RowPlan; the derivation/scatter writes [0, max_symbols) of each
    // row, and readers are bounded by the same max_symbols, so the reused
    // buffers need no per-node zeroing on the derive path). Sized once at
    // the root's bounds like every other scratch of the construction.
    var lane_counts: [kMaxSplitLanes][]i32 = .{&.{}} ** kMaxSplitLanes;
    var lane_tot_extra: [kMaxSplitLanes][]usize = .{&.{}} ** kMaxSplitLanes;
    if (lanes_possible) {
        for (0..n_lanes) |lane| {
            lane_counts[lane] = try gpa.alloc(i32, counts_stride * num_predictors);
            lane_tot_extra[lane] = try gpa.alloc(usize, num_predictors);
        }
    }
    defer {
        for (lane_counts) |buf| if (buf.len > 0) gpa.free(buf);
        for (lane_tot_extra) |buf| if (buf.len > 0) gpa.free(buf);
    }

    // Keyed-fill scratch (see `fillKeyedPipelined`): one ping-pong pair
    // per worker that can run property passes concurrently — every lane
    // plus this thread's own sequential passes (the sequential small-node
    // path and lane 0 never overlap, so they share entry 0). The u16 pair
    // serves every (node, property) whose `prop_size * max_symbols` fits
    // 16 bits (at the root or in any descendant — a node's max_symbols
    // never exceeds the root's); the u32 pair is allocated only when some
    // property can exceed the u16 bound at the root and serves those.
    // Buffer width: `min(root range, kFillChunk)` keys, a few MB per
    // worker, on top of a split-phase footprint that stays below the
    // gather peak (the dedup table dwarfs it and is already gone).
    var lane_keys: [kMaxSplitLanes]KeyedFillScratch = @splat(.{});
    const n_key_workers: usize = if (lanes_possible) n_lanes else 1;
    {
        const key_chunk = @min(tree_samples.numDistinctSamples(), kFillChunk);
        var need32 = false;
        for (0..num_properties) |prop| {
            if (tree_samples.numPropertyValues(prop) * root_max_symbols > @as(usize, std.math.maxInt(u16)) + 1) {
                need32 = true;
                break;
            }
        }
        if (key_chunk > 0) {
            for (0..n_key_workers) |lane| {
                lane_keys[lane].k16_a = try gpa.alloc(u16, key_chunk);
                lane_keys[lane].k16_b = try gpa.alloc(u16, key_chunk);
                if (need32) {
                    lane_keys[lane].k32_a = try gpa.alloc(u32, key_chunk);
                    lane_keys[lane].k32_b = try gpa.alloc(u32, key_chunk);
                }
            }
        }
    }
    defer {
        for (0..n_key_workers) |lane| lane_keys[lane].deinit(gpa);
    }

    while (nodes.items.len > 0) {
        if (timingOn()) stat_nodes += 1;
        const node_info = nodes.pop().?;
        const pos = node_info.pos;
        const begin = node_info.begin;
        const end = node_info.end;
        const static_prop_range = node_info.static_prop_range;
        if (begin == end) continue;

        const SplitInfo = struct {
            prop: usize = 0,
            val: u32 = 0,
            pos: usize = 0,
            lcost: f32 = std.math.floatMax(f32),
            rcost: f32 = std.math.floatMax(f32),
            lpred: Predictor = .zero,
            rpred: Predictor = .zero,

            fn cost(self: *const @This()) f32 {
                return self.lcost + self.rcost;
            }
        };

        var best_split_static_constant = SplitInfo{};
        var best_split_static = SplitInfo{};
        var best_split_nonstatic = SplitInfo{};
        var best_split_nowp = SplitInfo{};

        // Per-node max-scan + the node-predictor's histogram row (needed
        // for the base-bits gate). The remaining rows are computed either
        // by the lanes (before the barrier, in parallel — see
        // SplitLaneJob) or inline on the sequential path. The rows live
        // in the root-sized persistent scratch, strided by
        // root_max_symbols; the row tail beyond max_symbols stays zero,
        // so downstream [0..max_symbols] slices see exactly the node's
        // histogram. Extra-bit totals derive from the finished rows
        // (`rowExtraBits`). The max-scan stays its own pass so LLVM
        // vectorizes it; the histogram pass is the multiplicity-weighted
        // scatter.
        @memset(counts_root[0 .. counts_stride * num_predictors], 0);
        var maxscan_t0: u64 = 0;
        if (timingOn()) maxscan_t0 = monoNs();
        var max_symbols: usize = 0;
        for (0..num_predictors) |pred| {
            const rtok = tree_samples.rTokens(pred);
            var m: usize = 0;
            for (rtok[begin..end]) |t| {
                const t1: usize = @as(usize, t) + 1;
                if (t1 > m) m = t1;
            }
            if (m > max_symbols) max_symbols = m;
        }
        if (timingOn()) stat_maxscan_ns += monoNs() - maxscan_t0;
        const node_pred_index = tree_samples.predictorIndex(tree.items[pos].predictor);
        {
            var row_t0: u64 = 0;
            if (timingOn()) row_t0 = monoNs();
            const rtok = tree_samples.rTokens(node_pred_index);
            const row_base = node_pred_index * counts_stride;
            for (rtok[begin..end], begin..end) |t, i| {
                counts_root[row_base + t] += sample_counts[i];
            }
            tot_extra_buf.items[node_pred_index] = rowExtraBits(counts_root[node_pred_index * counts_stride ..], max_symbols);
            if (timingOn()) stat_rows_ns += monoNs() - row_t0;
        }
        const counts: []i32 = counts_root;
        if (timingOn()) stat_sample_passes += (end - begin) * num_predictors;
        // Per-predictor token columns, hoisted once per node.
        var rtoks: [options.kNumModularEncoderPredictors][]const u8 = undefined;
        for (0..num_predictors) |pred| rtoks[pred] = tree_samples.rTokens(pred);

        var base_bits: f32 = undefined;
        {
            base_bits = estimateBits(counts[node_pred_index * counts_stride ..], max_symbols) + @as(f32, @floatFromInt(tot_extra_buf.items[node_pred_index]));
        }

        var best: *SplitInfo = &best_split_nonstatic;

        var forced_split = SplitInfo{};
        // Splits over multiplier ranges.
        for (mul_info) |mmi| {
            var axis: u32 = 0;
            var val: u32 = 0;
            const t = boxIntersects(static_prop_range, mmi.range, &axis, &val);
            if (t == .none) continue;
            if (t == .inside) {
                tree.items[pos].multiplier = mmi.multiplier;
                break;
            }
            if (t == .partial) {
                forced_split.val = tree_samples.quantizeStaticProperty(axis, @intCast(val));
                forced_split.prop = axis;
                forced_split.lcost = base_bits / 2 - threshold;
                forced_split.rcost = base_bits / 2 - threshold;
                forced_split.lpred = tree.items[pos].predictor;
                forced_split.rpred = tree.items[pos].predictor;
                best = &forced_split;
                best.pos = begin;
                if (best.prop < tree_samples.numStaticProps()) {
                    for (begin..end) |x| {
                        if (tree_samples.propertyStatic(best.prop, x) <= best.val) {
                            best.pos += 1;
                        }
                    }
                } else {
                    const prop = best.prop - tree_samples.numStaticProps();
                    for (begin..end) |x| {
                        if (tree_samples.propertyNonStatic(prop, x) <= best.val) {
                            best.pos += 1;
                        }
                    }
                }
                break;
            }
        }

        if (best != &forced_split and base_bits > threshold) {
            const change_pred_penalty: f32 = 800.0 / (100.0 + threshold);

            // Phase (a+b): per-property histogram + fill + sweep, into the
            // per-property scratch. Big nodes run the properties on lanes
            // (bit-exact — see the PropScratch/propFillSweep notes); small
            // or profiled nodes run them inline. A lane is fully
            // independent: its first running property supplies the lane's
            // per-predictor rows — derived by summing that property's fill
            // tables when the used-value window is narrow (the static
            // channel/group donors usually sum in a few rows), or scattered
            // over the range otherwise (see RowPlan) — so there is no
            // rows-before-any-sweep barrier any more; the sequential
            // per-node preamble stays the max-scan plus the gate's one row.
            if (lanes_possible and end - begin >= kSplitLaneMinRange) {
                var jobs: [kMaxSplitLanes]SplitLaneJob = undefined;
                var threads: [kMaxSplitLanes]std.Thread = undefined;
                var spawned: usize = 0;
                var failed: [kMaxSplitLanes]usize = undefined;
                var n_failed: usize = 0;
                {
                    // Round-robin: lane k takes properties k, k+n_lanes, ...
                    // — the cheap static passes spread across lanes, and
                    // each lane's FIRST property is a static one (channel /
                    // group), the narrowest fill table to derive rows from.
                    var lane: usize = 0;
                    while (lane < n_lanes) : (lane += 1) {
                        jobs[lane] = .{
                            .tree_samples = tree_samples,
                            .rtoks = &rtoks,
                            .counts = lane_counts[lane],
                            .counts_stride = counts_stride,
                            .tot_extra_bits = lane_tot_extra[lane],
                            .sample_counts = sample_counts,
                            .begin = begin,
                            .end = end,
                            .max_symbols = max_symbols,
                            .num_predictors = num_predictors,
                            .node_predictor = tree.items[pos].predictor,
                            .change_pred_penalty = change_pred_penalty,
                            .scratch = scratch,
                            .prop_lo = lane,
                            .prop_hi = num_properties,
                            .prop_stride = n_lanes,
                            .keys = &lane_keys[lane],
                        };
                    }
                }
                for (1..n_lanes) |lane| {
                    threads[spawned] = std.Thread.spawn(.{}, splitLaneWorker, .{&jobs[lane]}) catch {
                        failed[n_failed] = lane;
                        n_failed += 1;
                        continue;
                    };
                    spawned += 1;
                }
                // Lane 0 (this thread): sweeps with its own row source.
                laneSweeps(&jobs[0]);
                for (threads[0..spawned]) |t| t.join();
                // Spawn-failure fallback: the failed lanes' properties run
                // on this thread after the join (the lanes are
                // independent, so the order does not matter).
                for (failed[0..n_failed]) |lane| laneSweeps(&jobs[lane]);
            } else {
                // Sequential: the remaining histogram rows, then the
                // property passes (the original single-thread form).
                var rows_t0: u64 = 0;
                if (timingOn()) rows_t0 = monoNs();
                for (0..num_predictors) |pred| {
                    if (pred == node_pred_index) continue;
                    const rtok = tree_samples.rTokens(pred);
                    const row_base = pred * counts_stride;
                    for (rtok[begin..end], begin..end) |t, i| {
                        counts_root[row_base + t] += sample_counts[i];
                    }
                    tot_extra_bits[pred] = rowExtraBits(counts_root[pred * counts_stride ..], max_symbols);
                }
                if (timingOn()) stat_rows_ns += monoNs() - rows_t0;
                for (0..num_properties) |prop| {
                    propFillSweep(tree_samples, &rtoks, counts, counts_stride, tot_extra_bits, sample_counts, begin, end, max_symbols, num_predictors, tree.items[pos].predictor, change_pred_penalty, prop, &scratch[prop], null, &lane_keys[0]);
                }
            }

            // Phase (c): the sequential fold over every property's
            // per-value costs into the shared best-split set — property
            // order, tie-breaks and therefore the chosen splits are the
            // original interleaved loop's exactly (the a+b phases are pure
            // per-property and never read the best-split state).
            var fold_t0: u64 = 0;
            if (timingOn()) fold_t0 = monoNs();
            for (0..num_properties) |prop| {
                const s = &scratch[prop];
                if (s.first_used >= s.last_used) continue;
                var split = begin;
                var i = s.first_used;
                while (i < s.last_used) : (i += 1) {
                    if (s.prop_value_used_count[i] == 0) continue;
                    split += @intCast(s.prop_value_used_count[i]);
                    const rcost = s.costs_r[i - s.first_used].cost;
                    const lcost = s.costs_l[i - s.first_used].cost;

                    const uses_wp = tree_samples.propertyFromIndex(prop) == kWPProp or
                        s.costs_l[i - s.first_used].pred == .weighted or
                        s.costs_r[i - s.first_used].pred == .weighted;
                    const zero_entropy_side = rcost == 0 or lcost == 0;

                    const best_ref: *SplitInfo =
                        if (tree_samples.propertyFromIndex(prop) < kNumStaticProperties)
                            (if (zero_entropy_side) &best_split_static_constant else &best_split_static)
                        else
                            (if (uses_wp) &best_split_nonstatic else &best_split_nowp);
                    if (lcost + rcost < best_ref.cost()) {
                        best_ref.prop = prop;
                        best_ref.val = @intCast(i);
                        best_ref.pos = split;
                        best_ref.lcost = lcost;
                        best_ref.lpred = s.costs_l[i - s.first_used].pred;
                        best_ref.rcost = rcost;
                        best_ref.rpred = s.costs_r[i - s.first_used].pred;
                    }
                }
            }

            // Try to avoid introducing WP.
            if (timingOn()) stat_fold_ns += monoNs() - fold_t0;
            if (best_split_nowp.cost() + threshold < base_bits and
                best_split_nowp.cost() <= fast_decode_multiplier * best.cost())
            {
                best = &best_split_nowp;
            }
            // Split on static properties if it is not much more expensive.
            if (best_split_static.cost() + threshold < base_bits and
                best_split_static.cost() <= fast_decode_multiplier * best.cost())
            {
                best = &best_split_static;
            }
            // Static properties for creating constant nodes.
            if (best_split_static_constant.cost() + threshold < base_bits) {
                best = &best_split_static_constant;
            }
        }

        if (best.cost() + threshold < base_bits) {
            var sp_t0: u64 = 0;
            if (timingOn()) sp_t0 = monoNs();
            const p = tree_samples.propertyFromIndex(best.prop);
            const dequant = tree_samples.unquantizeProperty(best.prop, best.val);
            // Split the node and continue with the children.
            try makeSplitNode(tree, gpa, pos, @intCast(p), dequant, best.lpred, 0, best.rpred, 0);
            // "Sort" by the winning property.
            if (best.prop < tree_samples.numStaticProps()) {
                splitTreeSamplesStatic(tree_samples, begin, best.pos, end, best.prop, best.val);
            } else {
                splitTreeSamplesNonStatic(tree_samples, begin, best.pos, end, best.prop - tree_samples.numStaticProps(), best.val);
            }
            var new_sp_range = static_prop_range;
            if (p < kNumStaticProperties) {
                new_sp_range[p][1] = @intCast(dequant + 1);
            }
            // rchild: [begin, best->pos), values <= splitval.
            try nodes.append(gpa, .{ .pos = tree.items[pos].rchild, .begin = begin, .end = best.pos, .static_prop_range = new_sp_range });
            new_sp_range = static_prop_range;
            if (p < kNumStaticProperties) {
                new_sp_range[p][0] = @intCast(dequant + 1);
            }
            // lchild: [best->pos, end), values > splitval.
            try nodes.append(gpa, .{ .pos = tree.items[pos].lchild, .begin = best.pos, .end = end, .static_prop_range = new_sp_range });
            if (timingOn()) stat_splitpart_ns += monoNs() - sp_t0;
        }
    }
}

/// Port of `ComputeBestTree`.
pub fn computeBestTree(
    gpa: Allocator,
    tree_samples: *TreeSamples,
    threshold: f32,
    mul_info: []const ModularMultiplierInfo,
    static_prop_range: StaticPropRange,
    fast_decode_multiplier: f32,
    tree: *Tree,
) !void {
    defer printSplitStats();
    tree.clearRetainingCapacity();
    try tree.append(gpa, .{});
    tree.items[0].property = -1;
    tree.items[0].predictor = tree_samples.predictorFromIndex(0);
    tree.items[0].predictor_offset = 0;
    tree.items[0].multiplier = 1;
    if (tree_samples.numProperties() >= 64) return error.TooManyProperties;
    if (tree_samples.numDistinctSamples() > std.math.maxInt(u32)) return error.TooManySamples;
    try findBestSplit(gpa, tree_samples, threshold, mul_info, static_prop_range, fast_decode_multiplier, tree);
}

/// Port of `CollectPixelSamples`.
pub fn collectPixelSamples(
    gpa: Allocator,
    img: *const image_mod.Image,
    opts: *const options.ModularOptions,
    group_id: u32,
    group_pixel_count: *std.ArrayList(u32),
    channel_pixel_count: *std.ArrayList(u32),
    pixel_samples: *std.ArrayList(pixel_type),
    diff_samples: *std.ArrayList(pixel_type),
) !void {
    if (opts.nb_repeats == 0) return;
    while (group_pixel_count.items.len <= group_id) {
        try group_pixel_count.append(gpa, 0);
    }
    while (channel_pixel_count.items.len < img.channels.items.len) {
        try channel_pixel_count.append(gpa, 0);
    }
    var rng = rng_mod.Rng.init(group_id);
    // 10% of the total number of samples for property quantization.
    const fraction = @min(opts.nb_repeats * 0.1, 0.99);
    const dist = rng_mod.Rng.makeGeometric(fraction);
    var total_pixels: usize = 0;
    var channel_ids: std.ArrayList(usize) = .empty;
    defer channel_ids.deinit(gpa);
    for (img.channels.items, 0..) |*ch, i| {
        if (i >= img.nb_meta_channels and
            (ch.w > opts.max_chan_size or ch.h > opts.max_chan_size))
        {
            break;
        }
        if (ch.w <= 1 or ch.h == 0) continue; // skip empty/narrow channels
        try channel_ids.append(gpa, i);
        group_pixel_count.items[group_id] += @intCast(ch.w * ch.h);
        channel_pixel_count.items[i] += @intCast(ch.w * ch.h);
        total_pixels += ch.w * ch.h;
    }
    if (channel_ids.items.len == 0) return;
    try pixel_samples.ensureUnusedCapacity(gpa, @intFromFloat(@as(f64, fraction) * @as(f64, @floatFromInt(total_pixels))));
    try diff_samples.ensureUnusedCapacity(gpa, @intFromFloat(@as(f64, fraction) * @as(f64, @floatFromInt(total_pixels))));
    var i: usize = 0;
    var y: usize = 0;
    var x: usize = 0;
    const Advance = struct {
        img: *const image_mod.Image,
        ids: []const usize,
        x: *usize,
        y: *usize,
        i: *usize,

        fn advance(c: *const @This(), amount: usize) void {
            c.x.* += amount;
            while (c.i.* < c.ids.len and c.x.* >= c.img.channels.items[c.ids[c.i.*]].w) {
                c.x.* -= c.img.channels.items[c.ids[c.i.*]].w;
                c.y.* += 1;
                if (c.y.* == c.img.channels.items[c.ids[c.i.*]].h) {
                    c.i.* += 1;
                    c.y.* = 0;
                    if (c.i.* >= c.ids.len) {
                        return;
                    }
                }
            }
        }
    };
    const adv = Advance{ .img = img, .ids = channel_ids.items, .x = &x, .y = &y, .i = &i };
    adv.advance(rng.geometric(dist));
    while (i < channel_ids.items.len) : (adv.advance(rng.geometric(dist) + 1)) {
        const ch = &img.channels.items[channel_ids.items[i]];
        const row_data = ch.row(y);
        try pixel_samples.append(gpa, row_data[x]);
        const xp: usize = if (x == 0) 1 else x - 1;
        try diff_samples.append(gpa, @truncate(@as(i64, row_data[x]) - row_data[xp]));
    }
}

/// Port of `TokenizeTree` (enc_ma.cc): breadth-first traversal of the tree,
/// emitting tokens and the reconstructed tree for the decoder.
pub fn tokenizeTree(
    gpa: Allocator,
    tree: []const PropertyDecisionNode,
    tokens: *std.ArrayList(Token),
    decoder_tree: *Tree,
) !void {
    if (tree.len > ma.kMaxTreeSize) return error.TreeTooLarge;
    var q: std.ArrayList(usize) = .empty;
    defer q.deinit(gpa);
    var head: usize = 0;
    try q.append(gpa, 0);
    var leaf_id: usize = 0;
    decoder_tree.clearRetainingCapacity();
    while (head < q.items.len) {
        const cur = q.items[head];
        head += 1;
        if (tree[cur].property < -1) return error.InvalidTree;
        try tokens.append(gpa, .{ .context = @intCast(@intFromEnum(ma.MATreeContext.property)), .value = @intCast(tree[cur].property + 1) });
        if (tree[cur].property == -1) {
            try tokens.append(gpa, .{
                .context = @intCast(@intFromEnum(ma.MATreeContext.predictor)),
                .value = @intFromEnum(tree[cur].predictor),
            });
            try tokens.append(gpa, .{
                .context = @intCast(@intFromEnum(ma.MATreeContext.offset)),
                .value = common.packSigned(@as(pixel_type, @truncate(tree[cur].predictor_offset))),
            });
            const mul_log: u32 = @intCast(bits.num0BitsBelowLS1BitNonzero(tree[cur].multiplier));
            const mul_bits: u32 = (tree[cur].multiplier >> @intCast(mul_log)) - 1;
            try tokens.append(gpa, .{ .context = @intCast(@intFromEnum(ma.MATreeContext.multiplier_log)), .value = mul_log });
            try tokens.append(gpa, .{ .context = @intCast(@intFromEnum(ma.MATreeContext.multiplier_bits)), .value = mul_bits });
            if (@intFromEnum(tree[cur].predictor) >= @intFromEnum(Predictor.best)) {
                return error.InvalidPredictor;
            }
            try decoder_tree.append(gpa, PropertyDecisionNode.leaf(tree[cur].predictor, tree[cur].predictor_offset, tree[cur].multiplier));
            decoder_tree.items[decoder_tree.items.len - 1].lchild = @intCast(leaf_id);
            leaf_id += 1;
            continue;
        }
        const child_base = decoder_tree.items.len + (q.items.len - head) + 1;
        try decoder_tree.append(gpa, PropertyDecisionNode.split(
            tree[cur].property,
            tree[cur].splitval,
            @intCast(child_base),
            @intCast(child_base + 1),
        ));
        try q.append(gpa, tree[cur].lchild);
        try q.append(gpa, tree[cur].rchild);
        try tokens.append(gpa, .{
            .context = @intCast(@intFromEnum(ma.MATreeContext.split_val)),
            .value = common.packSigned(tree[cur].splitval),
        });
    }
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "estimateBits: zero entropy for a single symbol" {
    const counts = [_]i32{ 0, 0, 100, 0 };
    const b = estimateBits(&counts, counts.len);
    try testing.expectEqual(@as(f32, 0), b);
}

test "estimateBits: 8-lane path is bit-exact vs the scalar reference" {
    var prng = std.Random.DefaultPrng.init(0xC0FFEE);
    const rand = prng.random();
    var counts: [67]i32 = undefined;
    for (0..256) |_| {
        @memset(&counts, 0);
        const n_sym = rand.intRangeAtMost(usize, 1, counts.len);
        for (0..n_sym) |i| {
            counts[i] = @intCast(rand.intRangeLessThan(u32, 0, 1 << 12));
        }
        if (rand.boolean()) {
            counts[rand.intRangeLessThan(usize, 0, n_sym)] = 1 << 20;
        }
        try testing.expectEqual(
            estimateBitsScalarRef(&counts, n_sym),
            estimateBits(&counts, n_sym),
        );
    }
}

test "estimateBits: uniform distribution ~ log2(num_symbols)" {
    const counts = [_]i32{ 10, 10, 10, 10 };
    const b = estimateBits(&counts, counts.len);
    // 4 symbols at 25% -> ~2 bits/symbol * 40 = ~80 bits.
    try testing.expect(b > 70 and b < 90);
}

test "fastLog2f: close to log2" {
    try testing.expectApproxEqAbs(@as(f32, 3.0), fastLog2f(8.0), 0.01);
    try testing.expectApproxEqAbs(@as(f32, 0.0), fastLog2f(1.0), 0.01);
    try testing.expectApproxEqAbs(@as(f32, -2.0), fastLog2f(0.25), 0.01);
}

test "makeSplitNode: crossed child naming" {
    const gpa = testing.allocator;
    var tree = Tree.empty;
    defer tree.deinit(gpa);
    try tree.append(gpa, .{ .property = -1, .predictor = .zero });
    try makeSplitNode(&tree, gpa, 0, 2, 42, .left, 7, .gradient, -7);
    // The root became an internal node.
    try testing.expectEqual(@as(i16, 2), tree.items[0].property);
    try testing.expectEqual(@as(i32, 42), tree.items[0].splitval);
    try testing.expectEqual(@as(u32, 1), tree.items[0].lchild);
    try testing.expectEqual(@as(u32, 2), tree.items[0].rchild);
    // lchild -> the "> splitval" branch -> rpred (gradient).
    try testing.expectEqual(Predictor.gradient, tree.items[1].predictor);
    try testing.expectEqual(@as(i64, -7), tree.items[1].predictor_offset);
    // rchild -> the "<= splitval" branch -> lpred (left).
    try testing.expectEqual(Predictor.left, tree.items[2].predictor);
    try testing.expectEqual(@as(i64, 7), tree.items[2].predictor_offset);
    try testing.expect(ma.validateTree(gpa, tree.items));
}

test "TreeSamples: addSample with deduplication" {
    const gpa = testing.allocator;
    var ts = TreeSamples.init(gpa);
    defer ts.deinit();
    try ts.setPredictor(.zero, .default);
    try ts.setProperties(&.{ 0, 1, 15, 9, 10, 11, 12, 13 }, .default);
    // Skip preQuantizeProperties: we cannot fill the compact properties
    // directly, so we use quantize* through the prepared mappings. For
    // simplicity: prepareForSamples + addSample requires property_mapping;
    // instead we check deduplication on static properties via pre-quantization.
    try ts.preQuantizeProperties(
        .{ .{ 0, 100 }, .{ 0, 100 } },
        &.{},
        &.{100},
        &.{100},
        &.{ 10, 20, 30 },
        &.{ 1, 2, 3 },
        8,
    );
    try ts.prepareForSamples(16);

    var predictions: [options.kNumModularEncoderPredictors]pixel_type_w = .{0} ** options.kNumModularEncoderPredictors;
    var props: [options.kNumNonrefProperties]pixel_type = .{0} ** options.kNumNonrefProperties;
    props[0] = 0; // channel
    props[1] = 0; // group
    props[15] = 5; // WP prop
    props[9] = 3;
    props[10] = -2;
    props[11] = 7;
    props[12] = 1;
    props[13] = 4;

    // Identical samples: 5 times.
    for (0..5) |_| {
        try ts.addSample(100, &props, &predictions);
    }
    try testing.expectEqual(@as(usize, 5), ts.numSamples());
    try testing.expectEqual(@as(usize, 1), ts.numDistinctSamples());
    // A different sample (the quantized value of the WP property changes:
    // thresholds {..., 3, 7, ...} -> 8 quantizes to 11, while 5 -> 10).
    props[15] = 8;
    try ts.addSample(110, &props, &predictions);
    try testing.expectEqual(@as(usize, 6), ts.numSamples());
    try testing.expectEqual(@as(usize, 2), ts.numDistinctSamples());
    ts.allSamplesDone();
}

test "tokenizeTree: single leaf" {
    const gpa = testing.allocator;
    var tree = Tree.empty;
    defer tree.deinit(gpa);
    try tree.append(gpa, PropertyDecisionNode.leaf(.gradient, 3, 8));

    var tokens: std.ArrayList(Token) = .empty;
    defer tokens.deinit(gpa);
    var decoder_tree = Tree.empty;
    defer decoder_tree.deinit(gpa);
    try tokenizeTree(gpa, tree.items, &tokens, &decoder_tree);

    // property+1=0, predictor=5, offset=PackSigned(3)=6, mul_log=3, mul_bits=0
    try testing.expectEqual(@as(usize, 5), tokens.items.len);
    try testing.expectEqual(@as(u32, @intFromEnum(ma.MATreeContext.property)), tokens.items[0].context);
    try testing.expectEqual(@as(u32, 0), tokens.items[0].value);
    try testing.expectEqual(@as(u32, 5), tokens.items[1].value); // gradient
    try testing.expectEqual(@as(u32, 6), tokens.items[2].value); // PackSigned(3)
    try testing.expectEqual(@as(u32, 3), tokens.items[3].value); // mul_log
    try testing.expectEqual(@as(u32, 0), tokens.items[4].value); // mul_bits
    // Decoder tree matches.
    try testing.expectEqual(@as(usize, 1), decoder_tree.items.len);
    try testing.expectEqual(Predictor.gradient, decoder_tree.items[0].predictor);
    try testing.expectEqual(@as(i64, 3), decoder_tree.items[0].predictor_offset);
    try testing.expectEqual(@as(u32, 8), decoder_tree.items[0].multiplier);
}

test "tokenizeTree/decodeTree: tree round trip" {
    const gpa = testing.allocator;
    var tree = Tree.empty;
    defer tree.deinit(gpa);
    try tree.append(gpa, .{ .property = -1 });
    try makeSplitNode(&tree, gpa, 0, 9, 5, .left, 0, .gradient, 0);
    try makeSplitNode(&tree, gpa, 1, 10, 7, .top, 0, .zero, 0);

    var tokens: std.ArrayList(Token) = .empty;
    defer tokens.deinit(gpa);
    var decoder_tree = Tree.empty;
    defer decoder_tree.deinit(gpa);
    try tokenizeTree(gpa, tree.items, &tokens, &decoder_tree);

    // Decode with the mock reader.
    const MockSymbolReader = @import("symbol_reader.zig").MockSymbolReader;
    var seqs: [kNumTreeContexts][]const u32 = undefined;
    var storage: [kNumTreeContexts]std.ArrayList(u32) = .{ .empty, .empty, .empty, .empty, .empty, .empty };
    defer for (&storage) |*s| s.deinit(gpa);
    for (tokens.items) |t| {
        try storage[t.context].append(gpa, t.value);
    }
    for (&seqs, 0..) |*s, i| s.* = storage[i].items;
    var reader = try MockSymbolReader.init(gpa, &seqs);
    defer reader.deinit(gpa);

    var decoded = Tree.empty;
    defer decoded.deinit(gpa);
    const BitReader = @import("bits").bit_io.BitReader;
    var br = BitReader.init(&.{});
    try ma.decodeTree(&br, &reader, &decoded, gpa, 1 << 20);
    try testing.expectEqual(decoder_tree.items.len, decoded.items.len);
    for (decoder_tree.items, decoded.items) |a, b| {
        try testing.expectEqual(a.property, b.property);
        try testing.expectEqual(a.splitval, b.splitval);
        try testing.expectEqual(a.predictor, b.predictor);
        try testing.expectEqual(a.predictor_offset, b.predictor_offset);
        try testing.expectEqual(a.multiplier, b.multiplier);
    }
}

test "computeBestTree: simple split on a property" {
    const gpa = testing.allocator;
    var ts = TreeSamples.init(gpa);
    defer ts.deinit();
    // Two predictors: Zero and Gradient (like Predictor::Best, but without
    // the WP complexity).
    try ts.setPredictor(.best, .default);
    try ts.setProperties(&.{ 0, 1, 15, 9, 10, 11, 12, 13 }, .default);
    try ts.preQuantizeProperties(
        .{ .{ 0, 1 }, .{ 0, 1 } },
        &.{},
        &.{32},
        &.{ 16, 16 },
        &.{ 0, 0, 0, 0, 0, 0, 0, 0 },
        &.{ 0, 0, 0, 0, 0, 0, 0, 0 },
        8,
    );
    try ts.prepareForSamples(64);

    // Samples: the first group (channel=0) is predicted well by Zero,
    // the second (channel=1) by Gradient. Property 0 (channel) should yield
    // a split with different predictors.
    var props: [options.kNumNonrefProperties]pixel_type = .{0} ** options.kNumNonrefProperties;
    var predictions: [options.kNumModularEncoderPredictors]pixel_type_w = .{0} ** options.kNumModularEncoderPredictors;

    // Group A: channel=0, residuals ~ 0 for Zero.
    for (0..16) |_| {
        props[0] = 0;
        props[1] = 0;
        // predictions[zero] = 10, predictions[gradient] = 40: residual 0/30.
        predictions[@intFromEnum(Predictor.zero)] = 10;
        predictions[@intFromEnum(Predictor.gradient)] = 40;
        try ts.addSample(10, &props, &predictions);
    }
    // Group B: channel=1, residuals ~ 0 for Gradient.
    for (0..16) |_| {
        props[0] = 1;
        props[1] = 0;
        predictions[@intFromEnum(Predictor.zero)] = 100;
        predictions[@intFromEnum(Predictor.gradient)] = 50;
        try ts.addSample(50, &props, &predictions);
    }
    ts.allSamplesDone();

    var tree = Tree.empty;
    defer tree.deinit(gpa);
    try computeBestTree(gpa, &ts, 0.5, &.{}, .{ .{ 0, 2 }, .{ 0, 2 } }, 1.01, &tree);
    // The tree must contain a split on the channel (property 0).
    try testing.expect(tree.items.len > 1);
    var found_channel_split = false;
    for (tree.items) |n| {
        if (n.property == 0) found_channel_split = true;
    }
    try testing.expect(found_channel_split);
    try testing.expect(ma.validateTree(gpa, tree.items));
}

test "quantizeHistogram: quantile thresholds" {
    const gpa = testing.allocator;
    const hist = [_]u32{ 10, 10, 10, 10 };
    var th = try quantizeHistogram(gpa, &hist, 2);
    defer th.deinit(gpa);
    // 2 chunks: threshold at the half-sum boundary.
    try testing.expect(th.items.len <= 1);
}

test "quantizeSamples: basic case" {
    const gpa = testing.allocator;
    const samples = [_]pixel_type{ -10, 0, 10, 20, 30, 40, 50, 60 };
    var th = try quantizeSamples(gpa, &samples, 4);
    defer th.deinit(gpa);
    // Thresholds within the sample range.
    for (th.items) |v| {
        try testing.expect(v >= -10 and v <= 60);
    }
}
