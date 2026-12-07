//! Port of libjxl `ac_strategy.h` / `ac_strategy.cc` (v0.12.0): the 27
//! VarDCT transform strategies, the per-8x8-block strategy image, and the
//! natural (zig-zag-generalized) coefficient order of every strategy
//! (`CoeffOrderAndLut`).
//!
//! A varblock is the rectangle covered by one transform: `covered_x` x
//! `covered_y` 8x8 blocks (`W = covered_x*8`, `H = covered_y*8` pixels).
//! Its coefficient array is stored with the *long* axis as the row stride
//! (`CoefficientLayout`: rows = min(covered_y, covered_x)), exactly the
//! layout `transform_lossy.blockIsTransposed` describes:
//!   W <= H -> linear = u * H + v   (u horizontal frequency, in [0, W))
//!   W >  H -> linear = v * W + u   (v vertical frequency, in [0, H))
//! The `AcStrategyImage` stores one byte per 8x8 block:
//! `(strategy << 1) | is_first` with 0xFF as the "not yet set" sentinel,
//! so a multi-block strategy marks every covered position.

const std = @import("std");
const bits = @import("../base/bits.zig");

/// Raw strategy types, `AcStrategyType` (libjxl enum order — the raw
/// value is what the ACMetadata stream carries).
pub const AcStrategyType = enum(u8) {
    dct = 0,
    identity = 1,
    dct2x2 = 2,
    dct4x4 = 3,
    dct16x16 = 4,
    dct32x32 = 5,
    dct16x8 = 6,
    dct8x16 = 7,
    dct32x8 = 8,
    dct8x32 = 9,
    dct32x16 = 10,
    dct16x32 = 11,
    dct4x8 = 12,
    dct8x4 = 13,
    afv0 = 14,
    afv1 = 15,
    afv2 = 16,
    afv3 = 17,
    dct64x64 = 18,
    dct64x32 = 19,
    dct32x64 = 20,
    dct128x128 = 21,
    dct128x64 = 22,
    dct64x128 = 23,
    dct256x256 = 24,
    dct256x128 = 25,
    dct128x256 = 26,
};

pub const kNumValidStrategies: usize = 27;

/// covered_blocks_x per strategy (libjxl kLut).
const kCoveredX = [kNumValidStrategies]usize{
    1, 1, 1, 1, 2, 4, 1, 2, 1, 4, 2, 4, 1, 1, 1, 1, 1, 1, 8, 4, 8, 16, 8, 16, 32, 16, 32,
};

/// covered_blocks_y per strategy (libjxl kLut).
const kCoveredY = [kNumValidStrategies]usize{
    1, 1, 1, 1, 2, 4, 2, 1, 4, 1, 4, 2, 1, 1, 1, 1, 1, 1, 8, 8, 4, 16, 16, 8, 32, 32, 16,
};

/// log2(covered blocks) per strategy (libjxl kLut).
const kLog2Covered = [kNumValidStrategies]usize{
    0, 0, 0, 0, 2, 4, 1, 1, 2, 2, 3, 3, 0, 0, 0, 0, 0, 0, 6, 5, 5, 8, 7, 7, 10, 9, 9,
};

/// One strategy (plus the "is this the top-left 8x8 block of the
/// varblock" flag), port of `AcStrategy`.
pub const AcStrategy = struct {
    strategy: AcStrategyType,
    is_first: bool = true,

    pub fn rawStrategy(self: AcStrategy) u8 {
        return @intFromEnum(self.strategy);
    }

    pub fn coveredBlocksX(self: AcStrategy) usize {
        return kCoveredX[@intFromEnum(self.strategy)];
    }

    pub fn coveredBlocksY(self: AcStrategy) usize {
        return kCoveredY[@intFromEnum(self.strategy)];
    }

    pub fn log2CoveredBlocks(self: AcStrategy) usize {
        return kLog2Covered[@intFromEnum(self.strategy)];
    }

    pub fn isFirstBlock(self: AcStrategy) bool {
        return self.is_first;
    }

    pub fn isMultiblock(self: AcStrategy) bool {
        return kLog2Covered[@intFromEnum(self.strategy)] != 0;
    }

    /// `IsRawStrategyValid`.
    pub fn isRawStrategyValid(raw: i32) bool {
        return raw >= 0 and raw < kNumValidStrategies;
    }

    pub fn fromRawStrategy(raw: u8) AcStrategy {
        return .{ .strategy = @enumFromInt(raw), .is_first = true };
    }
};

const kInvalid: u8 = 0xFF;

/// The per-8x8-block strategy plane, port of `AcStrategyImage` (dense
/// whole-image layout; the row byte is `(type << 1) | is_first`).
pub const AcStrategyImage = struct {
    data: []u8 = &.{},
    xsize: usize = 0,
    ysize: usize = 0,
    allocator: std.mem.Allocator,

    pub fn create(
        allocator: std.mem.Allocator,
        xsize: usize,
        ysize: usize,
    ) !AcStrategyImage {
        var img = AcStrategyImage{
            .allocator = allocator,
            .xsize = xsize,
            .ysize = ysize,
        };
        img.data = try allocator.alloc(u8, xsize * ysize);
        @memset(img.data, kInvalid);
        return img;
    }

    pub fn deinit(self: *AcStrategyImage) void {
        self.allocator.free(self.data);
        self.data = &.{};
    }

    pub fn isValid(self: *const AcStrategyImage, x: usize, y: usize) bool {
        return self.data[y * self.xsize + x] != kInvalid;
    }

    /// `SetNoBoundsCheck` (without the optional overlap check): marks the
    /// whole covered rectangle, is_first only at the top-left.
    pub fn setNoBoundsCheck(
        self: *AcStrategyImage,
        x: usize,
        y: usize,
        t: AcStrategyType,
    ) void {
        const acs = AcStrategy.fromRawStrategy(@intFromEnum(t));
        for (0..acs.coveredBlocksY()) |iy| {
            for (0..acs.coveredBlocksX()) |ix| {
                self.data[(y + iy) * self.xsize + x + ix] =
                    (@as(u8, @intFromEnum(t)) << 1) |
                    @intFromBool(iy == 0 and ix == 0);
            }
        }
    }

    /// Strategy at block (x, y) — assumes the position was set.
    pub fn at(self: *const AcStrategyImage, x: usize, y: usize) AcStrategy {
        const v = self.data[y * self.xsize + x];
        return .{
            .strategy = @enumFromInt(v >> 1),
            .is_first = (v & 1) != 0,
        };
    }

    /// `CountBlocks`: number of varblocks of a given type.
    pub fn countBlocks(self: *const AcStrategyImage, t: AcStrategyType) usize {
        var ret: usize = 0;
        for (self.data) |v| {
            if (v == ((@as(u8, @intFromEnum(t)) << 1) | 1)) ret += 1;
        }
        return ret;
    }
};

/// `CoefficientLayout`: rows = min(rows, columns), columns = max.
pub fn coefficientLayout(rows: *usize, columns: *usize) void {
    const r = rows.*;
    const c = columns.*;
    rows.* = @min(r, c);
    columns.* = @max(r, c);
}

/// `CoeffOrderAndLut<is_lut=false>`: the natural coefficient order of a
/// strategy — a permutation of 0..size-1 where `order[k]` is the linear
/// index of the k-th coefficient in the natural scan. The first
/// `covered_x * covered_y` entries are the LLF (the DCs of the covered
/// 8x8 blocks, i.e. the top-left covered block grid of the coefficient
/// array).
pub fn computeNaturalCoeffOrder(acs: AcStrategy, out: []u32) void {
    var cy = acs.coveredBlocksY();
    var cx = acs.coveredBlocksX();
    coefficientLayout(&cy, &cx);

    // CoefficientLayout ensures cx >= cy. The zig-zag is computed for a
    // cx*8 x cy*8 grid, discarding the lines that are not multiples of
    // the ratio between cx and cy.
    const xs = cx / cy;
    const xsm = xs - 1;
    const xss = bits.ceilLog2Nonzero(xs);
    var cur: usize = cx * cy;
    // First half of the block.
    var i: usize = 0;
    while (i < cx * 8) : (i += 1) {
        var j: usize = 0;
        while (j <= i) : (j += 1) {
            var x = j;
            var y = i - j;
            if (i % 2 == 1) std.mem.swap(usize, &x, &y);
            if ((y & xsm) != 0) continue;
            y >>= @intCast(xss);
            var val: usize = 0;
            if (x < cx and y < cy) {
                val = y * cx + x;
            } else {
                val = cur;
                cur += 1;
            }
            out[val] = @intCast(y * cx * 8 + x);
        }
    }
    // Second half.
    var ip: usize = cx * 8 - 1;
    while (ip > 0) : (ip -= 1) {
        const ii = ip - 1;
        var j: usize = 0;
        while (j <= ii) : (j += 1) {
            var x = cx * 8 - 1 - (ii - j);
            var y = cx * 8 - 1 - j;
            if (ii % 2 == 1) std.mem.swap(usize, &x, &y);
            if ((y & xsm) != 0) continue;
            y >>= @intCast(xss);
            const val = cur;
            cur += 1;
            out[val] = @intCast(y * cx * 8 + x);
        }
    }
}

/// `kStrategyOrder` (coeff_order.h): the 13 order buckets shared between
/// strategies with equal natural orders.
pub const kStrategyOrder = [kNumValidStrategies]u8{
    0, 1, 1, 1, 2, 3, 4, 4, 5, 5, 6, 6, 1, 1,
    1, 1, 1, 1, 7, 8, 8, 9, 10, 10, 11, 12, 12,
};

/// libjxl `kCoeffOrderOffset` (in units of kDCTBlockSize; index
/// `3 * order + channel`).
pub const kCoeffOrderOffset = [3 * 13 + 1]usize{
    0,    1,    2,    3,    4,    5,    6,    10,   14,   18,
    34,   50,   66,   68,   70,   72,   76,   80,   84,   92,
    100,  108,  172,  236,  300,  332,  364,  396,  652,  908,
    1164, 1292, 1420, 1548, 2572, 3596, 4620, 5132, 5644, 6156,
};

/// `kCoeffOrderMaxSize` — one full flat order array per frame.
pub const kCoeffOrderMaxSize: usize = 6156 * 64;

/// `CoeffOrderOffset(O, C) * kDCTBlockSize` — the flat-array offset of
/// (order bucket O, channel C).
pub fn coeffOrderOffset(ord: usize, c: usize) usize {
    return kCoeffOrderOffset[3 * ord + c] * 64;
}

test "natural coeff order is a permutation with LLF head" {
    const alloc = std.testing.allocator;
    const order = try alloc.alloc(u32, 64 * 32 * 32);
    defer alloc.free(order);
    var raw: u8 = 0;
    while (raw < kNumValidStrategies) : (raw += 1) {
        const acs = AcStrategy.fromRawStrategy(raw);
        const cx = acs.coveredBlocksX();
        const cy = acs.coveredBlocksY();
        const llf = cx * cy;
        const size = llf * 64;
        computeNaturalCoeffOrder(acs, order[0..size]);
        // Permutation check.
        var seen = try alloc.alloc(bool, size);
        defer alloc.free(seen);
        @memset(seen, false);
        for (order[0..size]) |v| {
            try std.testing.expect(!seen[v]);
            seen[v] = true;
        }
        // LLF head: the first `llf` entries are exactly the linear
        // indices of the coefficient-grid rectangle (x < cx', y < cy')
        // (the covered blocks' DC positions in the layout grid).
        var cy2 = cy;
        var cx2 = cx;
        coefficientLayout(&cy2, &cx2);
        var is_llf = try alloc.alloc(bool, size);
        defer alloc.free(is_llf);
        @memset(is_llf, false);
        for (0..cy2) |yy| {
            for (0..cx2) |xx| {
                is_llf[yy * cx2 * 8 + xx] = true;
            }
        }
        for (order[0..llf]) |v| {
            try std.testing.expect(is_llf[v]);
        }
    }
}

test "natural order of DCT-8 equals the zig-zag port" {
    const natural = @import("coeff_order.zig").naturalOrder8x8();
    var order: [64]u32 = undefined;
    computeNaturalCoeffOrder(AcStrategy.fromRawStrategy(0), &order);
    try std.testing.expectEqualSlices(u32, &natural, &order);
}

test "strategy properties match the libjxl tables" {
    // Spot checks from the libjxl LUTs.
    const dct16x8 = AcStrategy.fromRawStrategy(@intFromEnum(AcStrategyType.dct16x8));
    try std.testing.expectEqual(@as(usize, 1), dct16x8.coveredBlocksX());
    try std.testing.expectEqual(@as(usize, 2), dct16x8.coveredBlocksY());
    try std.testing.expectEqual(@as(usize, 1), dct16x8.log2CoveredBlocks());
    try std.testing.expect(dct16x8.isMultiblock());
    const dct = AcStrategy.fromRawStrategy(0);
    try std.testing.expectEqual(@as(usize, 1), dct.coveredBlocksX());
    try std.testing.expectEqual(@as(usize, 0), dct.log2CoveredBlocks());
    try std.testing.expect(!dct.isMultiblock());
    const dct256x128 = AcStrategy.fromRawStrategy(@intFromEnum(AcStrategyType.dct256x128));
    try std.testing.expectEqual(@as(usize, 16), dct256x128.coveredBlocksX());
    try std.testing.expectEqual(@as(usize, 32), dct256x128.coveredBlocksY());
    try std.testing.expectEqual(@as(usize, 9), dct256x128.log2CoveredBlocks());
}

test "AcStrategyImage set/at roundtrip" {
    const alloc = std.testing.allocator;
    var img = try AcStrategyImage.create(alloc, 8, 8);
    defer img.deinit();
    img.setNoBoundsCheck(2, 3, .dct32x32);
    try std.testing.expect(img.isValid(2, 3));
    try std.testing.expect(img.isValid(5, 6));
    try std.testing.expect(!img.isValid(6, 7));
    const first = img.at(2, 3);
    try std.testing.expectEqual(AcStrategyType.dct32x32, first.strategy);
    try std.testing.expect(first.isFirstBlock());
    const inner = img.at(4, 5);
    try std.testing.expectEqual(AcStrategyType.dct32x32, inner.strategy);
    try std.testing.expect(!inner.isFirstBlock());
    try std.testing.expectEqual(@as(usize, 1), img.countBlocks(.dct32x32));
}
