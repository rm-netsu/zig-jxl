//! Port of libjxl's edge-preserving filter: `epf.cc` (`ComputeSigma`) and
//! the three render-pipeline stages of `render_pipeline/stage_epf.cc`
//! (`EPF0Stage`/`EPF1Stage`/`EPF2Stage`).
//!
//! libjxl runs the filter per 256x256 group through the render pipeline
//! with mirrored borders; the filter is per-pixel with a 7x7 (pass 0),
//! 5x5 (pass 1) or 3x3 (pass 2) support and translation-invariant, so
//! whole-image processing with `nlee.mirror` borders is equivalent.
//! The arithmetic keeps the reference's fused multiply-adds
//! (`MulAdd`/`MulAdd` chains) so the float results match the AVX2
//! build up to the same float-noise tolerance as the rest of the lossy
//! path.
//!
//! Sigma is block-granular: `ComputeSigma` fills one value per 8x8 block
//! (1/sigma, pre-inverted) from the ACMetadata quant field and EPF
//! sharpness; every pixel of a block uses that block's sigma. libjxl
//! stores the sigma image with 2 blocks of mirrored padding, but a pixel
//! at (x, y) only ever reads the sigma of its own block, so the padding
//! is unnecessary here (out-of-image kernel taps mirror the *pixels*, the
//! sigma of the output pixel itself is always in range).

const std = @import("std");
const nlee = @import("../base/nlee.zig");
const ac_strategy_mod = @import("ac_strategy.zig");
const AcStrategyImage = ac_strategy_mod.AcStrategyImage;

/// `kInvSigmaNum` = 4 * (sqrt(0.5)-1), so that Weight(sigma) = 0.5.
pub const kInvSigmaNum: f32 = -1.1715728752538099024;

/// kInvSigmaNum / 0.3 — pixels whose (stored, inverted) sigma is below
/// this are not filtered at all.
pub const kMinSigma: f32 = -3.90524291751269967465540850526868;

/// Loop-filter parameters that are not serialized when the header writes
/// the all-default flags (custom values are rejected by the port's
/// `LoopFilter.read`): the defaults of `loop_filter.cc VisitFields`.
pub const LoopFilterParams = struct {
    epf_sharp_lut: [8]f32 = .{ 0.0, 1.0 / 7.0, 2.0 / 7.0, 3.0 / 7.0, 4.0 / 7.0, 5.0 / 7.0, 6.0 / 7.0, 1.0 },
    epf_channel_scale: [3]f32 = .{ 40.0, 5.0, 3.5 },
    epf_pass1_zeroflush: f32 = 0.45,
    epf_pass2_zeroflush: f32 = 0.6,
    epf_quant_mul: f32 = 0.46,
    epf_pass0_sigma_scale: f32 = 0.9,
    epf_pass2_sigma_scale: f32 = 6.5,
    epf_border_sad_mul: f32 = 0.6666666666666666,
};

/// Computes the per-block sigma (stored inverted, like libjxl's
/// `state->sigma`) for the DCT-8-only subset: every block is 8x8, so
/// `ComputeSigma`'s `covered_blocks` loops collapse to one entry.
///   sigma_quant = epf_quant_mul / (quant_scale * qf * kInvSigmaNum)
///   sigma = min(-1e-4, sigma_quant * sharp_lut[sharpness])
///   out[b] = 1 / sigma
/// `quant_scale` is the libjxl `Quantizer::Scale()` (= global_scale /
/// 2^16) and `qf` the (already +1-ed) raw quant field value.
pub fn computeSigmaDct8(
    sigma: []f32,
    xb: usize,
    yb: usize,
    sharpness: []const u8,
    qf_field: []const i32,
    quant_scale: f32,
    lf: *const LoopFilterParams,
) void {
    for (0..yb) |by| {
        for (0..xb) |bx| {
            const i = by * xb + bx;
            const qf: f32 = @floatFromInt(qf_field[i]);
            const sigma_quant = lf.epf_quant_mul /
                (quant_scale * qf * kInvSigmaNum);
            const s = @min(-1e-4, sigma_quant * lf.epf_sharp_lut[sharpness[i]]);
            sigma[i] = 1.0 / s;
        }
    }
}

/// General `ComputeSigma` (epf.cc): walks the 8x8-block grid, skips
/// covered (non-top-left) positions of multi-block strategies and fills
/// the whole covered rectangle from the varblock's top-left quant field
/// value and each covered position's own sharpness.
pub fn computeSigma(
    sigma: []f32,
    xb: usize,
    yb: usize,
    acs_img: *const AcStrategyImage,
    sharpness: []const u8,
    qf_field: []const i32,
    quant_scale: f32,
    lf: *const LoopFilterParams,
) void {
    for (0..yb) |by| {
        for (0..xb) |bx| {
            const acs = acs_img.at(bx, by);
            if (!acs.isFirstBlock()) continue;
            const qf: f32 = @floatFromInt(qf_field[by * xb + bx]);
            const sigma_quant = lf.epf_quant_mul /
                (quant_scale * qf * kInvSigmaNum);
            for (0..acs.coveredBlocksY()) |iy| {
                for (0..acs.coveredBlocksX()) |ix| {
                    const i = (by + iy) * xb + bx + ix;
                    const s = @min(
                        -1e-4,
                        sigma_quant * lf.epf_sharp_lut[sharpness[i]],
                    );
                    sigma[i] = 1.0 / s;
                }
            }
        }
    }
}

/// The `Weight` helper of stage_epf.cc: `max(0, 1 + sad * inv_sigma)`
/// (`MulAdd` then `ZeroIfNegative`; the `thres` argument of the original
/// is vestigial — it is not used in the body).
inline fn weight(sad: f32, inv_sigma: f32) f32 {
    const v = @mulAdd(f32, sad, inv_sigma, 1.0);
    return if (v < 0) 0 else v;
}

inline fn acc(w: f32, v: f32, x: f32) f32 {
    return @mulAdd(f32, w, v, x);
}

/// One 3-channel pixel at a mirrored (x, y).
inline fn px(planes: *const [3][]f32, w: usize, h: usize, c: usize, x: i64, y: i64) f32 {
    const mx: usize = @intCast(nlee.mirror(x, @intCast(w)));
    const my: usize = @intCast(nlee.mirror(y, @intCast(h)));
    return planes[c][my * w + mx];
}

/// The per-row `sad_mul` vectors of the stages: `sm`/`bsm` for the row
/// type (interior vs block-border rows) and the in-block x position.
inline fn sadMulAt(y: usize, x: usize, sm: f32, bsm: f32) f32 {
    if (y % 8 == 0 or y % 8 == 7) return bsm;
    return if (x % 8 == 0 or x % 8 == 7) bsm else sm;
}

const ChannelScales = struct { v: [3]f32 };

/// EPF pass 0 (applied first when `epf_iters == 3`): 5x5 plus-shaped
/// kernel, 12 neighbors each carrying a 5-term plus-SAD.
fn epfPass0(
    planes: *[3][]f32,
    scratch: *[3][]f32,
    w: usize,
    h: usize,
    sigma: []const f32,
    lf: *const LoopFilterParams,
) void {
    const in = planes;
    const out = scratch;
    const sm = lf.epf_pass0_sigma_scale * 1.65;
    const bsm = sm * lf.epf_border_sad_mul;

    for (0..h) |y| {
        const row_sigma = sigma[(y / 8) * ((w + 7) / 8) ..]; // block row
        for (0..w) |x| {
            const s = row_sigma[x / 8];
            if (s < kMinSigma) {
                for (0..3) |c| out[c][y * w + x] = in[c][y * w + x];
                continue;
            }
            const inv_sigma = s * sadMulAt(y, x, sm, bsm);
            // 12 neighbor offsets (a ring around the center).
            const offs = [12][2]i64{
                .{ -2, 0 },  .{ -1, -1 }, .{ -1, 0 }, .{ -1, 1 }, .{ 0, -2 },
                .{ 0, -1 },  .{ 0, 1 },   .{ 0, 2 },   .{ 1, -1 }, .{ 1, 0 },
                .{ 1, 1 },   .{ 2, 0 },
            };
            const plus = [5][2]i64{ .{ 0, 0 }, .{ -1, 0 }, .{ 0, -1 }, .{ 1, 0 }, .{ 0, 1 } };
            var sads: [12]f32 = @splat(0);
            for (0..3) |c| {
                const scale = lf.epf_channel_scale[c];
                for (0..12) |i| {
                    var sad: f32 = 0;
                    for (plus) |off| {
                        const r = px(in, w, h, c, @as(i64, @intCast(x)) + offs[i][1] + off[1], @as(i64, @intCast(y)) + offs[i][0] + off[0]);
                        const cc = px(in, w, h, c, @as(i64, @intCast(x)) + off[1], @as(i64, @intCast(y)) + off[0]);
                        sad += @abs(r - cc);
                    }
                    sads[i] = @mulAdd(f32, sad, scale, sads[i]);
                }
            }
            var vx = in[0][y * w + x];
            var vy = in[1][y * w + x];
            var vb = in[2][y * w + x];
            var wsum: f32 = 1;
            for (0..12) |i| {
                const n_weight = weight(sads[i], inv_sigma);
                const cx = px(in, w, h, 0, @as(i64, @intCast(x)) + offs[i][1], @as(i64, @intCast(y)) + offs[i][0]);
                const cy = px(in, w, h, 1, @as(i64, @intCast(x)) + offs[i][1], @as(i64, @intCast(y)) + offs[i][0]);
                const cb = px(in, w, h, 2, @as(i64, @intCast(x)) + offs[i][1], @as(i64, @intCast(y)) + offs[i][0]);
                wsum += n_weight;
                vx = acc(n_weight, cx, vx);
                vy = acc(n_weight, cy, vy);
                vb = acc(n_weight, cb, vb);
            }
            const inv_w = 1.0 / wsum;
            out[0][y * w + x] = vx * inv_w;
            out[1][y * w + x] = vy * inv_w;
            out[2][y * w + x] = vb * inv_w;
        }
    }
    for (0..3) |c| {
        @memcpy(planes[c], out[c]);
    }
}

/// EPF pass 1 (the always-on pass): 3x3 plus kernel, 4 neighbors with
/// 5-term plus-SADs computed incrementally from the 5x5 neighborhood.
fn epfPass1(
    planes: *[3][]f32,
    scratch: *[3][]f32,
    w: usize,
    h: usize,
    sigma: []const f32,
    lf: *const LoopFilterParams,
) void {
    const in = planes;
    const out = scratch;
    const sm: f32 = 1.65;
    const bsm = sm * lf.epf_border_sad_mul;

    for (0..h) |y| {
        const row_sigma = sigma[(y / 8) * ((w + 7) / 8) ..];
        for (0..w) |x| {
            const s = row_sigma[x / 8];
            if (s < kMinSigma) {
                for (0..3) |c| out[c][y * w + x] = in[c][y * w + x];
                continue;
            }
            const inv_sigma = s * sadMulAt(y, x, sm, bsm);

            // sad0: top neighbor (x, y-1); sad1: left (x-1, y);
            // sad2: right (x+1, y); sad3: bottom (x, y+1).
            // Each is the plus-SAD between the neighbor's 3x3
            // neighborhood and the center's (5 terms per channel).
            var sads: [4]f32 = @splat(0);
            for (0..3) |c| {
                const p20 = px(in, w, h, c, @as(i64, @intCast(x)), @as(i64, @intCast(y)) - 2);
                const p21 = px(in, w, h, c, @as(i64, @intCast(x)), @as(i64, @intCast(y)) - 1);
                const p11 = px(in, w, h, c, @as(i64, @intCast(x)) - 1, @as(i64, @intCast(y)) - 1);
                const p31 = px(in, w, h, c, @as(i64, @intCast(x)) + 1, @as(i64, @intCast(y)) - 1);
                const p12 = px(in, w, h, c, @as(i64, @intCast(x)) - 1, @as(i64, @intCast(y)));
                const p22 = px(in, w, h, c, @as(i64, @intCast(x)), @as(i64, @intCast(y)));
                const p32 = px(in, w, h, c, @as(i64, @intCast(x)) + 1, @as(i64, @intCast(y)));
                const p42 = px(in, w, h, c, @as(i64, @intCast(x)) + 2, @as(i64, @intCast(y)));
                const p13 = px(in, w, h, c, @as(i64, @intCast(x)) - 1, @as(i64, @intCast(y)) + 1);
                const p23 = px(in, w, h, c, @as(i64, @intCast(x)), @as(i64, @intCast(y)) + 1);
                const p33 = px(in, w, h, c, @as(i64, @intCast(x)) + 1, @as(i64, @intCast(y)) + 1);
                const p24 = px(in, w, h, c, @as(i64, @intCast(x)), @as(i64, @intCast(y)) + 2);

                var sad0 = @abs(p20 - p21);
                var sad1 = @abs(p11 - p21);
                var sad2 = @abs(p31 - p21);
                const ad02p12 = @abs(px(in, w, h, c, @as(i64, @intCast(x)) - 2, @as(i64, @intCast(y))) - p12);
                sad1 += ad02p12;
                sad0 += @abs(p11 - p12);
                const t12p22 = @abs(p12 - p22);
                sad1 += t12p22;
                sad2 += t12p22;
                const t22p21 = @abs(p22 - p21);
                var sad3 = t22p21;
                sad0 += t22p21;
                sad0 += @abs(p31 - p32);
                const t22p32 = @abs(p22 - p32);
                sad1 += t22p32;
                sad2 += t22p32;
                sad2 += @abs(p42 - p32);
                sad3 += @abs(p13 - p12);
                const t22p23 = @abs(p22 - p23);
                sad0 += t22p23;
                sad3 += t22p23;
                sad1 += @abs(p13 - p23);
                sad2 += @abs(p33 - p23);
                sad3 += @abs(p33 - p32);
                sad3 += @abs(p24 - p23);

                const scale = lf.epf_channel_scale[c];
                sads[0] = @mulAdd(f32, sad0, scale, sads[0]);
                sads[1] = @mulAdd(f32, sad1, scale, sads[1]);
                sads[2] = @mulAdd(f32, sad2, scale, sads[2]);
                sads[3] = @mulAdd(f32, sad3, scale, sads[3]);
            }

            var vx = in[0][y * w + x];
            var vy = in[1][y * w + x];
            var vb = in[2][y * w + x];
            var wsum: f32 = 1;
            // Top, left, right, bottom.
            const ns = [4][2]i64{ .{ -1, 0 }, .{ 0, -1 }, .{ 0, 1 }, .{ 1, 0 } };
            for (0..4) |i| {
                const n_weight = weight(sads[i], inv_sigma);
                const cx = px(in, w, h, 0, @as(i64, @intCast(x)) + ns[i][1], @as(i64, @intCast(y)) + ns[i][0]);
                const cy = px(in, w, h, 1, @as(i64, @intCast(x)) + ns[i][1], @as(i64, @intCast(y)) + ns[i][0]);
                const cb = px(in, w, h, 2, @as(i64, @intCast(x)) + ns[i][1], @as(i64, @intCast(y)) + ns[i][0]);
                wsum += n_weight;
                vx = acc(n_weight, cx, vx);
                vy = acc(n_weight, cy, vy);
                vb = acc(n_weight, cb, vb);
            }
            const inv_w = 1.0 / wsum;
            out[0][y * w + x] = vx * inv_w;
            out[1][y * w + x] = vy * inv_w;
            out[2][y * w + x] = vb * inv_w;
        }
    }
    for (0..3) |c| {
        @memcpy(planes[c], out[c]);
    }
}

/// EPF pass 2 (applied when `epf_iters >= 2`): 3x3 plus kernel, 4
/// neighbors with single-pixel channel-scaled SADs.
fn epfPass2(
    planes: *[3][]f32,
    scratch: *[3][]f32,
    w: usize,
    h: usize,
    sigma: []const f32,
    lf: *const LoopFilterParams,
) void {
    const in = planes;
    const out = scratch;
    const sm = lf.epf_pass2_sigma_scale * 1.65;
    const bsm = sm * lf.epf_border_sad_mul;

    for (0..h) |y| {
        const row_sigma = sigma[(y / 8) * ((w + 7) / 8) ..];
        for (0..w) |x| {
            const s = row_sigma[x / 8];
            if (s < kMinSigma) {
                for (0..3) |c| out[c][y * w + x] = in[c][y * w + x];
                continue;
            }
            const inv_sigma = s * sadMulAt(y, x, sm, bsm);

            const x_cc = in[0][y * w + x];
            const y_cc = in[1][y * w + x];
            const b_cc = in[2][y * w + x];

            var vx = x_cc;
            var vy = y_cc;
            var vb = b_cc;
            var wsum: f32 = 1;
            const ns = [4][2]i64{ .{ -1, 0 }, .{ 0, -1 }, .{ 0, 1 }, .{ 1, 0 } };
            for (0..4) |i| {
                const cx = px(in, w, h, 0, @as(i64, @intCast(x)) + ns[i][1], @as(i64, @intCast(y)) + ns[i][0]);
                const cy = px(in, w, h, 1, @as(i64, @intCast(x)) + ns[i][1], @as(i64, @intCast(y)) + ns[i][0]);
                const cb = px(in, w, h, 2, @as(i64, @intCast(x)) + ns[i][1], @as(i64, @intCast(y)) + ns[i][0]);
                var sad = @abs(cx - x_cc) * lf.epf_channel_scale[0];
                sad = @mulAdd(f32, @abs(cy - y_cc), lf.epf_channel_scale[1], sad);
                sad = @mulAdd(f32, @abs(cb - b_cc), lf.epf_channel_scale[2], sad);
                const n_weight = weight(sad, inv_sigma);
                wsum += n_weight;
                vx = acc(n_weight, cx, vx);
                vy = acc(n_weight, cy, vy);
                vb = acc(n_weight, cb, vb);
            }
            const inv_w = 1.0 / wsum;
            out[0][y * w + x] = vx * inv_w;
            out[1][y * w + x] = vy * inv_w;
            out[2][y * w + x] = vb * inv_w;
        }
    }
    for (0..3) |c| {
        @memcpy(planes[c], out[c]);
    }
}

/// Applies the EPF pass sequence of `dec_cache.cc PreparePipeline`:
/// iters >= 3 -> pass 0; iters >= 1 -> pass 1; iters >= 2 -> pass 2
/// (in that order), on the whole image. `sigma` is the per-block
/// inverted sigma produced by `computeSigmaDct8` (row-major
/// `ceil(w/8) * ceil(h/8)`).
pub fn applyEpf(
    allocator: std.mem.Allocator,
    planes: *[3][]f32,
    w: usize,
    h: usize,
    epf_iters: u32,
    sigma: []const f32,
    lf: *const LoopFilterParams,
) !void {
    std.debug.assert(epf_iters >= 1 and epf_iters <= 3);
    var scratch: [3][]f32 = undefined;
    var ok = false;
    errdefer if (ok) for (&scratch) |p| allocator.free(p);
    for (&scratch) |*p| {
        p.* = try allocator.alloc(f32, w * h);
    }
    ok = true;
    defer for (&scratch) |p| allocator.free(p);
    if (epf_iters >= 3) epfPass0(planes, &scratch, w, h, sigma, lf);
    if (epf_iters >= 1) epfPass1(planes, &scratch, w, h, sigma, lf);
    if (epf_iters >= 2) epfPass2(planes, &scratch, w, h, sigma, lf);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

const TestImage = struct {
    planes: [3][]f32 = .{ &.{}, &.{}, &.{} },
    n: usize = 0,
    fn init(self: *TestImage, alloc: std.mem.Allocator, w: usize, h: usize, f: fn (x: usize, y: usize, c: usize) f32) !void {
        for (&self.planes) |*p| {
            p.* = try alloc.alloc(f32, w * h);
            self.n += 1;
        }
        for (0..h) |y| for (0..w) |x| for (0..3) |c| {
            self.planes[c][y * w + x] = f(x, y, c);
        };
    }
    fn deinit(self: *TestImage, alloc: std.mem.Allocator) void {
        for (&self.planes) |p| alloc.free(p);
    }
};

test "sigma matches libjxl formula" {
    const lf = LoopFilterParams{};
    // libjxl's worked shape: quant_scale 0.5, qf 4, sharpness 0.
    var sigma: [1]f32 = undefined;
    const sharp = [_]u8{0};
    const qf = [_]i32{4};
    computeSigmaDct8(&sigma, 1, 1, &sharp, &qf, 0.5, &lf);
    const sigma_quant = lf.epf_quant_mul / (0.5 * 4.0 * kInvSigmaNum);
    const s = @min(-1e-4, sigma_quant * lf.epf_sharp_lut[0]);
    try testing.expectEqual(1.0 / s, sigma[0]);
}

test "passthrough when stored sigma below kMinSigma" {
    // Tiny |sigma| => stored 1/sigma far below kMinSigma => passthrough.
    const alloc = testing.allocator;
    const w = 8;
    const h = 8;
    var img = TestImage{};
    defer img.deinit(alloc);
    const constant = struct {
        fn f(x: usize, y: usize, c: usize) f32 {
            _ = x;
            _ = y;
            return @floatFromInt(c * 100 + 7);
        }
    }.f;
    try img.init(alloc, w, h, constant);
    const lf = LoopFilterParams{};
    const sigma = [_]f32{-100.0};
    try applyEpf(alloc, &img.planes, w, h, 1, &sigma, &lf);
    try applyEpf(alloc, &img.planes, w, h, 2, &sigma, &lf);
    try applyEpf(alloc, &img.planes, w, h, 3, &sigma, &lf);
    for (0..3) |c| for (0..w * h) |i| try testing.expectEqual(@as(f32, @floatFromInt(c * 100 + 7)), img.planes[c][i]);
}

test "constant image preserved by all passes" {
    // All SADs are zero => every weight is 1 => plain average of the
    // plus-neighborhood + center; a constant image stays constant.
    const alloc = testing.allocator;
    const w = 16;
    const h = 8;
    var img = TestImage{};
    defer img.deinit(alloc);
    const constant = struct {
        fn f(x: usize, y: usize, c: usize) f32 {
            _ = x;
            _ = y;
            return 0.375 * @as(f32, @floatFromInt(c + 1));
        }
    }.f;
    try img.init(alloc, w, h, constant);
    const lf = LoopFilterParams{};
    var sigma: [2]f32 = undefined;
    @memset(&sigma, -0.5);
    try applyEpf(alloc, &img.planes, w, h, 3, &sigma, &lf);
    for (0..3) |c| for (0..w * h) |i| {
        try testing.expectApproxEqAbs(0.375 * @as(f32, @floatFromInt(c + 1)), img.planes[c][i], 1e-6);
    };
}

test "pass1 smooths sub-LSB noise, preserves a step edge" {
    // XYB-scale behavior: tiny alternating noise (SAD below the sigma
    // threshold) is averaged toward the neighborhood, while a real edge
    // (SAD far above the threshold) gets weight-0 neighbors and is
    // preserved exactly.
    const alloc = testing.allocator;
    const w = 8;
    const h = 8;
    // Noise case: alternating 0.25 / 0.2508, stored sigma -0.5.
    {
        var img = TestImage{};
        defer img.deinit(alloc);
        const noisy = struct {
            fn f(x: usize, y: usize, c: usize) f32 {
                _ = y;
                _ = c;
                return if (x % 2 == 0) 0.25 else 0.2508;
            }
        }.f;
        try img.init(alloc, w, h, noisy);
        const lf = LoopFilterParams{};
        const sigma = [_]f32{-0.5};
        try applyEpf(alloc, &img.planes, w, h, 1, &sigma, &lf);
        const v0 = img.planes[0][0];
        try testing.expect(v0 > 0.25 and v0 < 0.2508);
    }
    // Edge case: 0.2 | 0.4 step, least-aggressive sigma: all edge-column
    // weights collapse to 0 and flat areas have zero SAD => every pixel
    // keeps its value.
    {
        var img = TestImage{};
        defer img.deinit(alloc);
        const step = struct {
            fn f(x: usize, y: usize, c: usize) f32 {
                _ = y;
                _ = c;
                return if (x < 4) 0.2 else 0.4;
            }
        }.f;
        try img.init(alloc, w, h, step);
        const lf = LoopFilterParams{};
        const sigma = [_]f32{-0.26};
        // iters 1 (pass 1) and 2 (passes 1+2): every mismatched neighbor's
        // weight is clamped to 0 and flat areas have zero SAD, so the
        // step is preserved up to float rounding.
        try applyEpf(alloc, &img.planes, w, h, 1, &sigma, &lf);
        for (0..h) |yy| for (0..w) |xx| {
            const v: f32 = if (xx < 4) 0.2 else 0.4;
            try testing.expectApproxEqAbs(v, img.planes[0][yy * w + xx], 1e-6);
        };
        try applyEpf(alloc, &img.planes, w, h, 2, &sigma, &lf);
        for (0..h) |yy| for (0..w) |xx| {
            const v: f32 = if (xx < 4) 0.2 else 0.4;
            try testing.expectApproxEqAbs(v, img.planes[0][yy * w + xx], 1e-6);
        };
    }
}
