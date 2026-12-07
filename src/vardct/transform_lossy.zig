//! Lossy VarDCT building blocks: the spec "scaled" DCT-8 pair, the
//! gaborish filters, the dequant bias correction and the default library
//! (Libshroom) DCT-8 quant weights.
//!
//! - DCT-8 (`dct_for_test.h`, "matches the definition in the spec"):
//!   the per-dimension transform is `alpha(u) * sqrt(2)/N * cos(...)`
//!   (forward) resp. `alpha(u) * sqrt(2) * cos(...)` (inverse), applied
//!   separably. Coefficient blocks use the JPEG XL layout
//!   `block[8*u + v] = C(u, v)` with u the horizontal frequency (the
//!   transposition relative to JPEG's row-major blocks — see the JPEG
//!   transcode path).
//! - Gaborish: the decoder applies the normalized 3x3 kernel of
//!   `stage_gaborish.cc` (weights `1.1 * 0.104699568 / 1.1 * 0.055680538`,
//!   mirror borders); the encoder pre-compensates with the 5x5
//!   `GaborishInverse` kernel of `enc_gaborish.cc` (border mirroring,
//!   per-plane normalization `1 / (1 + mul*4*(w0+w1+w2+2*w4... )`).
//! - `adjustQuantBias` ports `quantizer-inl.h` with the accurate
//!   reciprocal (libjxl uses the SIMD `ApproximateReciprocal`; the
//!   relative difference is < 2^-12 on a <= 0.145/|q| correction term).
//! - `libshroomDct8QuantWeights` ports `DequantMatricesLibraryDef::DCT`
//!   band parameters through `GetQuantWeights` (geometric band
//!   interpolation; libjxl's FastPowf is replaced by the accurate pow —
//!   the result is a legal encoder-side table choice and stays within
//!   ~1e-6 of libjxl's values).

const std = @import("std");

const kSqrt2: f64 = 1.4142135623730951;

fn alpha(u: usize) f64 {
    return if (u == 0) 0.7071067811865476 else 1.0;
}

/// Forward basis row `m[u][x]` (u = frequency, x = sample).
fn fwdBasis(u: usize, x: usize) f32 {
    const ang = (@as(f64, @floatFromInt(x)) + 0.5) *
        @as(f64, @floatFromInt(u)) * std.math.pi / 8.0;
    return @floatCast(alpha(u) * kSqrt2 / 8.0 * @cos(ang));
}

/// Inverse basis row `w[u][x]` (u = frequency, x = sample).
fn invBasis(u: usize, x: usize) f32 {
    const ang = (@as(f64, @floatFromInt(x)) + 0.5) *
        @as(f64, @floatFromInt(u)) * std.math.pi / 8.0;
    return @floatCast(alpha(u) * kSqrt2 * @cos(ang));
}

/// Forward 8x8 scaled DCT. `pixels` is row-major (`pixels[8*y + x]`);
/// `out` uses the JXL coefficient layout `out[8*u + v] = C(u,v)`
/// (u = horizontal frequency).
pub fn dct8Forward(pixels: *const [64]f32, out: *[64]f32) void {
    var t: [64]f32 = undefined; // t[v*8 + x] = sum_y m[v][y] * f[y][x]
    for (0..8) |v| {
        for (0..8) |x| {
            var acc: f32 = 0;
            for (0..8) |y| {
                acc += fwdBasis(v, y) * pixels[y * 8 + x];
            }
            t[v * 8 + x] = acc;
        }
    }
    for (0..8) |u| {
        for (0..8) |v| {
            var acc: f32 = 0;
            for (0..8) |x| {
                acc += fwdBasis(u, x) * t[v * 8 + x];
            }
            out[8 * u + v] = acc; // C(u, v)
        }
    }
}

/// Inverse 8x8 scaled DCT: the exact inverse of `dct8Forward`.
pub fn dct8Inverse(coefs: *const [64]f32, out: *[64]f32) void {
    var t: [64]f32 = undefined; // t[x*8 + v] = sum_u w[u][x] * C(u, v)
    for (0..8) |x| {
        for (0..8) |v| {
            var acc: f32 = 0;
            for (0..8) |u| {
                acc += invBasis(u, x) * coefs[8 * u + v];
            }
            t[x * 8 + v] = acc;
        }
    }
    for (0..8) |y| {
        for (0..8) |x| {
            var acc: f32 = 0;
            for (0..8) |v| {
                acc += invBasis(v, y) * t[x * 8 + v];
            }
            out[8 * y + x] = acc;
        }
    }
}

// ---------------------------------------------------------------------------
// Gaborish
// ---------------------------------------------------------------------------

/// libjxl loop_filter defaults: gab_x_weight1 = 1.1 * 0.104699568,
/// gab_x_weight2 = 1.1 * 0.055680538 (same for y/b channels).
const gab_w1: f32 = 1.1 * 0.104699568;
const gab_w2: f32 = 1.1 * 0.055680538;

fn mirrorIdx(i: i64, size: usize) usize {
    if (i < 0) return @intCast(-i - 1);
    const s: i64 = @intCast(size);
    if (i >= s) return @intCast(2 * s - 1 - i);
    return @intCast(i);
}

/// Decoder-side gaborish (`stage_gaborish.cc`): in-place normalized 3x3
/// kernel on all three planes with mirror borders.
pub fn gaborishInverse(
    planes: [3][]f32,
    xsize: usize,
    ysize: usize,
    scratch: [3][]f32,
) void {
    const w0n: f32 = 1.0;
    const w1n: f32 = gab_w1;
    const w2n: f32 = gab_w2;
    const div = w0n + 4 * (w1n + w2n);
    const w0 = w0n / div;
    const w1 = w1n / div;
    const w2 = w2n / div;
    for (0..3) |c| {
        const p = planes[c];
        const s = scratch[c];
        for (0..ysize) |yy| {
            const yt: usize = mirrorIdx(
                @as(i64, @intCast(yy)) - 1,
                ysize,
            );
            const ym = yy;
            const yb: usize = mirrorIdx(
                @as(i64, @intCast(yy)) + 1,
                ysize,
            );
            for (0..xsize) |xx| {
                const xl: usize = mirrorIdx(
                    @as(i64, @intCast(xx)) - 1,
                    xsize,
                );
                const xr: usize = mirrorIdx(
                    @as(i64, @intCast(xx)) + 1,
                    xsize,
                );
                const m = p[ym * xsize + xx];
                const l = p[ym * xsize + xl];
                const r = p[ym * xsize + xr];
                const t = p[yt * xsize + xx];
                const b = p[yb * xsize + xx];
                const tl = p[yt * xsize + xl];
                const tr = p[yt * xsize + xr];
                const bl = p[yb * xsize + xl];
                const br = p[yb * xsize + xr];
                const sum1 = (l + r) + (t + b);
                const sum2 = (tl + tr) + (bl + br);
                // MulAdd chain of stage_gaborish.cc.
                const v = @mulAdd(
                    f32,
                    sum2,
                    w2,
                    @mulAdd(f32, sum1, w1, m * w0),
                );
                s[ym * xsize + xx] = v;
            }
        }
        @memcpy(p[0 .. xsize * ysize], s[0 .. xsize * ysize]);
    }
}

/// libjxl `kGaborish` (enc_gaborish.cc) 5x5 kernel weights, in the
/// WeightsSymmetric5 order {w0, w2, w1, w4, w3} used by the normalization.
const kGaborish5 = [5]f32{
    -0.09495815671340026,
    -0.041031725066768575,
    0.013710004822696948,
    0.006510206083837737,
    -0.0014789063378272242,
};

/// Encoder-side gaborish compensation (`GaborishInverse`, enc_gaborish.cc):
/// the 5x5 symmetric kernel (convolve_symmetric5.cc tap layout) normalized
/// per plane. `mul` is the per-plane weight multiplier (1.0 for the VarDCT
/// main frame; 0.9908511 would be the modular value). Mirror borders
/// (WrapMirror on x at all times, on y near the image edges), per-plane
/// scratch, in place.
pub fn gaborishForward(
    planes: [3][]f32,
    xsize: usize,
    ysize: usize,
    mul: f32,
    scratch: [3][]f32,
) void {
    // enc_gaborish.cc weight mapping (declaration order c, r, R, d, D, L):
    //   c = normalize
    //   r = mul * kGaborish[0] (distance-1 straight)
    //   R = mul * kGaborish[2] (distance-2 straight)
    //   d = mul * kGaborish[1] (diagonal adjacent)
    //   D = mul * kGaborish[4] (corner 2,2)
    //   L = mul * kGaborish[3] (knight distance)
    const k = kGaborish5;
    for (0..3) |c| {
        var sum: f64 = 1.0 + @as(f64, mul) * 4.0 *
            (@as(f64, k[0]) +
                @as(f64, k[1]) +
                @as(f64, k[2]) +
                @as(f64, k[4]) +
                2.0 * @as(f64, k[3]));
        if (sum < 1e-5) sum = 1e-5;
        const normalize: f32 = @floatCast(1.0 / sum);
        const nm = mul * normalize;
        const wc: f32 = normalize;
        const wr: f32 = nm * k[0];
        const wR: f32 = nm * k[2];
        const wd: f32 = nm * k[1];
        const wD: f32 = nm * k[4];
        const wL: f32 = nm * k[3];
        const p = planes[c];
        const s = scratch[c];
        for (0..ysize) |yy| {
            const ym2: usize = mirrorIdx(@as(i64, @intCast(yy)) - 2, ysize);
            const ym1: usize = mirrorIdx(@as(i64, @intCast(yy)) - 1, ysize);
            const yp1: usize = mirrorIdx(@as(i64, @intCast(yy)) + 1, ysize);
            const yp2: usize = mirrorIdx(@as(i64, @intCast(yy)) + 2, ysize);
            const row_m2 = p[ym2 * xsize ..][0..xsize];
            const row_m1 = p[ym1 * xsize ..][0..xsize];
            const row_0 = p[yy * xsize ..][0..xsize];
            const row_p1 = p[yp1 * xsize ..][0..xsize];
            const row_p2 = p[yp2 * xsize ..][0..xsize];
            for (0..xsize) |xx| {
                const xm2: usize = mirrorIdx(@as(i64, @intCast(xx)) - 2, xsize);
                const xm1: usize = mirrorIdx(@as(i64, @intCast(xx)) - 1, xsize);
                const xp1: usize = mirrorIdx(@as(i64, @intCast(xx)) + 1, xsize);
                const xp2: usize = mirrorIdx(@as(i64, @intCast(xx)) + 2, xsize);
                // Kernel rows (Symmetric5Border):
                //   dy=-2/-1/+1/+2: [D L R L D], [L d r d L], [L d r d L], [D L R L D]
                //   dy=0:            [R r c r R]
                var acc: f32 = 0;
                // dy = -2 and +2.
                acc += wD *
                    (row_m2[xm2] + row_m2[xp2]) + wL *
                    (row_m2[xm1] + row_m2[xp1]) + wR *
                    row_m2[xx];
                acc += wD *
                    (row_p2[xm2] + row_p2[xp2]) + wL *
                    (row_p2[xm1] + row_p2[xp1]) + wR *
                    row_p2[xx];
                // dy = -1 and +1.
                acc += wL * (row_m1[xm2] + row_m1[xp2]) + wd *
                    (row_m1[xm1] + row_m1[xp1]) + wr *
                    row_m1[xx];
                acc += wL * (row_p1[xm2] + row_p1[xp2]) + wd *
                    (row_p1[xm1] + row_p1[xp1]) + wr *
                    row_p1[xx];
                // dy = 0.
                acc += wR * (row_0[xm2] + row_0[xp2]) + wr *
                    (row_0[xm1] + row_0[xp1]) + wc *
                    row_0[xx];
                s[yy * xsize + xx] = acc;
            }
        }
        @memcpy(p[0 .. xsize * ysize], s[0 .. xsize * ysize]);
    }
}

// ---------------------------------------------------------------------------
// Dequant bias (quantizer-inl.h)
// ---------------------------------------------------------------------------

/// `AdjustQuantBias` with the accurate reciprocal:
///   q == 0 -> 0; |q| == 1 -> sign(q) * biases[c];
///   |q| >= 2 -> q - biases[3] / q.
pub fn adjustQuantBias(c: usize, q: i32, biases: *const [4]f32) f32 {
    if (q == 0) return 0;
    const qf: f32 = @floatFromInt(q);
    const abs_q = @abs(qf);
    if (abs_q < 1.125) {
        return if (qf < 0) -biases[c] else biases[c];
    }
    return qf - biases[3] / qf;
}

// ---------------------------------------------------------------------------
// Library (Libshroom) DCT-8 quant weights
// ---------------------------------------------------------------------------

/// `DequantMatricesLibraryDef::DCT()` distance bands (X, Y, B rows).
const libshroom_bands = [3][6]f32{
    .{ 3150.0, 0.0, -0.4, -0.4, -0.4, -2.0 },
    .{ 560.0, 0.0, -0.3, -0.3, -0.3, -0.3 },
    .{ 512.0, -2.0, -1.0, 0.0, -1.0, -2.0 },
};

fn bandMult(v: f32) f32 {
    if (v > 0) return 1.0 + v;
    return 1.0 / (1.0 - v);
}

/// libjxl `FastLog2f` (base/fast_math-inl.h): the 2,2 rational
/// polynomial with FMA chains — ported operation-for-operation so the
/// library quant tables match libjxl's computed values.
fn fastLog2f(x: f32) f32 {
    const p = [3]f32{
        -1.8503833400518310e-06,
        1.4287160470083755e+00,
        7.4245873327820566e-01,
    };
    const q = [3]f32{
        9.9032814277590719e-01,
        1.0096718572241148e+00,
        1.7409343003366853e-01,
    };
    const x_bits: i32 = @bitCast(x);
    const exp_bits = x_bits -% @as(i32, @bitCast(@as(u32, 0x3f2aaaab)));
    const exp_shifted = exp_bits >> 23;
    const mantissa: f32 = @bitCast(x_bits -% (exp_shifted << 23));
    const exp_val: f32 = @floatFromInt(exp_shifted);
    const m = mantissa - 1.0;
    var yp = p[2];
    var yq = q[2];
    yp = @mulAdd(f32, yp, m, p[1]);
    yq = @mulAdd(f32, yq, m, q[1]);
    yp = @mulAdd(f32, yp, m, p[0]);
    yq = @mulAdd(f32, yq, m, q[0]);
    return yp / yq + exp_val;
}

/// libjxl `FastPow2f` (max relative error ~3e-7).
fn fastPow2f(x: f32) f32 {
    const floorx = @floor(x);
    const exp_bits: i32 = (@as(i32, @intFromFloat(floorx)) + 127) << 23;
    const exp: f32 = @bitCast(exp_bits);
    const frac = x - floorx;
    var num = frac + 1.01749063e+01;
    num = @mulAdd(f32, num, frac, 4.88687798e+01);
    num = @mulAdd(f32, num, frac, 9.85506591e+01);
    num = num * exp;
    var den = @mulAdd(
        f32,
        frac,
        2.10242958e-01,
        -2.22328856e-02,
    );
    den = @mulAdd(f32, den, frac, -1.94414990e+01);
    den = @mulAdd(f32, den, frac, 9.85506633e+01);
    return num / den;
}

/// libjxl `FastPowf` (max relative error ~3e-5).
pub fn fastPowf(base: f32, exponent: f32) f32 {
    return fastPow2f(fastLog2f(base) * exponent);
}

/// `GetQuantWeights(8, 8, libshroom, 6)`: geometric interpolation between
/// eccentricity bands through libjxl's `InterpolateVec` (FastPowf, not
/// the accurate pow — matching the values djxl computes). Result:
/// `weights[c * 64 + 8 * y + x]` — the *inverse* dequant weights (higher
/// = finer quantization), in the same image-store layout libjxl uses for
/// RAW tables.
pub fn libshroomDct8QuantWeights() [3 * 64]f32 {
    var out: [3 * 64]f32 = undefined;
    const num_bands = 6;
    for (0..3) |c| {
        var bands: [6]f32 = undefined;
        bands[0] = libshroom_bands[c][0];
        var i: usize = 1;
        while (i < num_bands) : (i += 1) {
            bands[i] = bands[i - 1] * bandMult(libshroom_bands[c][i]);
        }
        const scale = @as(f32, num_bands - 1) / (std.math.sqrt2 + 1e-6);
        const rcpcol = scale / 7.0;
        const rcprow = scale / 7.0;
        for (0..8) |y| {
            const dy = @as(f32, @floatFromInt(y)) * rcprow;
            const dy2 = dy * dy;
            for (0..8) |x| {
                const dx = @as(f32, @floatFromInt(x)) * rcpcol;
                // Sqrt(MulAdd(dx, dx, dy2)).
                const scaled_dist = @sqrt(
                    @mulAdd(f32, dx, dx, dy2),
                );
                // InterpolateVec: idx = ConvertTo(int32, scaled_pos)
                // (truncation), frac = scaled_pos - idx, a * FastPowf(b/a, frac).
                const idx: i32 = @intFromFloat(scaled_dist);
                var w: f32 = undefined;
                if (idx + 1 >= num_bands) {
                    w = bands[num_bands - 1];
                } else {
                    const frac = scaled_dist - @as(f32, @floatFromInt(idx));
                    const a = bands[@intCast(idx)];
                    const b = bands[@intCast(idx + 1)];
                    w = a * fastPowf(b / a, frac);
                }
                out[c * 64 + y * 8 + x] = w;
            }
        }
    }
    return out;
}


// ---------------------------------------------------------------------------
// General VarDCT transforms (dec_transforms-inl.h): the scaled IDCT of
// every block size (through the generic orthonormal basis —
// mathematically the same transform as libjxl's factorized
// ComputeScaledIDCT), the special IDENTITY / DCT2X2 / DCT4X4 / DCT4X8 /
// DCT8X4 / AFV block arrangements, and LowestFrequenciesFromDC (the
// DC -> LLF "ReinterpretingDCT" with the DCT resample scales).
// ---------------------------------------------------------------------------

const ac_strategy_mod = @import("ac_strategy.zig");
pub const AcStrategyType = ac_strategy_mod.AcStrategyType;
pub const AcStrategy = ac_strategy_mod.AcStrategy;

/// Generic inverse basis row of a scaled N-point DCT.
fn invBasisN(n: usize, u: usize, x: usize) f64 {
    const ang = (@as(f64, @floatFromInt(x)) + 0.5) *
        @as(f64, @floatFromInt(u)) * std.math.pi / @as(f64, @floatFromInt(n));
    return alpha(u) * kSqrt2 * @cos(ang);
}

/// Generic forward basis row (`alpha(u) * sqrt(2)/N * cos`).
fn fwdBasisN(n: usize, u: usize, x: usize) f64 {
    const ang = (@as(f64, @floatFromInt(x)) + 0.5) *
        @as(f64, @floatFromInt(u)) * std.math.pi / @as(f64, @floatFromInt(n));
    return alpha(u) * kSqrt2 / @as(f64, @floatFromInt(n)) * @cos(ang);
}

/// The varblock coefficient-block orientation: with covered_x <=
/// covered_y (W <= H) the block is transposed (`linear = u * H + v`, u =
/// horizontal frequency in rows — exactly the 8x8 JPEG-transcode
/// layout), otherwise non-transposed (`linear = v * W + u`).
pub fn blockIsTransposed(w: usize, h: usize) bool {
    return w <= h;
}

/// Generic scaled IDCT of a `W x H` transform. `coefs` is the block in
/// the libjxl varblock layout (see `blockIsTransposed`); `out` receives
/// `out[y * pstride + x]` for `y < h`, `x < w`. `scratch` must have at
/// least `w * h` elements. For W == H == 8 this is bit-identical to
/// `dct8Inverse`.
pub fn scaledIdct(
    coefs: []const f32,
    w: usize,
    h: usize,
    out: []f32,
    pstride: usize,
    scratch: []f32,
) void {
    const t = scratch[0 .. w * h]; // t[x * h + v]
    if (blockIsTransposed(w, h)) {
        // linear = u * h + v.
        for (0..w) |x| {
            for (0..h) |v| {
                var acc: f32 = 0;
                for (0..w) |u| {
                    const b: f32 = @floatCast(invBasisN(w, u, x));
                    acc += b * coefs[u * h + v];
                }
                t[x * h + v] = acc;
            }
        }
    } else {
        // linear = v * w + u.
        for (0..w) |x| {
            for (0..h) |v| {
                var acc: f32 = 0;
                for (0..w) |u| {
                    const b: f32 = @floatCast(invBasisN(w, u, x));
                    acc += b * coefs[v * w + u];
                }
                t[x * h + v] = acc;
            }
        }
    }
    for (0..h) |y| {
        for (0..w) |x| {
            var acc: f32 = 0;
            for (0..h) |v| {
                const b: f32 = @floatCast(invBasisN(h, v, y));
                acc += b * t[x * h + v];
            }
            out[y * pstride + x] = acc;
        }
    }
}

/// Generic scaled forward DCT of a `W x H` grid: `in[y * in_stride + x]`
/// (h rows of w) produces `out[v * w + u]` (the canonical row-major
/// layout). Used by the DC -> LLF ReinterpretingDCT. `t` is scratch
/// space with at least `w * h` elements (a [1024]f32 suffices for the
/// 32x32-block DC grids the LLF path uses).
pub fn scaledDctForward(
    in: []const f32,
    in_stride: usize,
    w: usize,
    h: usize,
    out: []f32,
    t: []f32,
) void {
    // t[v * w + x]
    for (0..h) |v| {
        for (0..w) |x| {
            var acc: f32 = 0;
            for (0..h) |y| {
                const b: f32 = @floatCast(fwdBasisN(h, v, y));
                acc += b * in[y * in_stride + x];
            }
            t[v * w + x] = acc;
        }
    }
    for (0..h) |v| {
        for (0..w) |u| {
            var acc: f32 = 0;
            for (0..w) |x| {
                const b: f32 = @floatCast(fwdBasisN(w, u, x));
                acc += b * t[v * w + x];
            }
            out[v * w + u] = acc;
        }
    }
}

/// `IDCT2TopBlock<S>` (dec_transforms-inl.h), in place on an 8x8 block.
fn idct2TopBlock(comptime S: usize, block: *[64]f32) void {
    var temp: [64]f32 = undefined;
    const num_2x2 = S / 2;
    for (0..num_2x2) |y| {
        for (0..num_2x2) |x| {
            const c00 = block[y * 8 + x];
            const c01 = block[y * 8 + num_2x2 + x];
            const c10 = block[(y + num_2x2) * 8 + x];
            const c11 = block[(y + num_2x2) * 8 + num_2x2 + x];
            const r00 = c00 + c01 + c10 + c11;
            const r01 = c00 + c01 - c10 - c11;
            const r10 = c00 - c01 + c10 - c11;
            const r11 = c00 - c01 - c10 + c11;
            temp[y * 2 * 8 + x * 2] = r00;
            temp[y * 2 * 8 + x * 2 + 1] = r01;
            temp[(y * 2 + 1) * 8 + x * 2] = r10;
            temp[(y * 2 + 1) * 8 + x * 2 + 1] = r11;
        }
    }
    for (0..S) |y| {
        for (0..S) |x| {
            block[y * 8 + x] = temp[y * 8 + x];
        }
    }
}

/// The AFV 4x4 basis (`k4x4AFVBasis`): `basis[j][i]` is the contribution
/// of coefficient j to pixel i.
const k4x4AfvBasis = [16][16]f32{
    .{ 0.25, 0.25, 0.25, 0.25, 0.25, 0.25, 0.25, 0.25, 0.25, 0.25, 0.25, 0.25, 0.25, 0.25, 0.25, 0.25 },
    .{ 0.876902929799142, 0.2206518106944235, -0.10140050393753763, -0.1014005039375375, 0.2206518106944236, -0.10140050393753777, -0.10140050393753772, -0.10140050393753763, -0.10140050393753758, -0.10140050393753769, -0.1014005039375375, -0.10140050393753768, -0.10140050393753768, -0.10140050393753759, -0.10140050393753763, -0.10140050393753741 },
    .{ 0.0, 0.0, 0.40670075830260755, 0.44444816619734445, 0.0, 0.0, 0.19574399372042936, 0.2929100136981264, -0.40670075830260716, -0.19574399372042872, 0.0, 0.11379074460448091, -0.44444816619734384, -0.29291001369812636, -0.1137907446044814, 0.0 },
    .{ 0.0, 0.0, -0.21255748058288748, 0.3085497062849767, 0.0, 0.4706702258572536, -0.1621205195722993, 0.0, -0.21255748058287047, -0.16212051957228327, -0.47067022585725277, -0.1464291867126764, 0.3085497062849487, 0.0, -0.14642918671266536, 0.4251149611657548 },
    .{ 0.0, -0.7071067811865474, 0.0, 0.0, 0.7071067811865476, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0 },
    .{ -0.4105377591765233, 0.6235485373547691, -0.06435071657946274, -0.06435071657946266, 0.6235485373547694, -0.06435071657946284, -0.0643507165794628, -0.06435071657946274, -0.06435071657946272, -0.06435071657946279, -0.06435071657946266, -0.06435071657946277, -0.06435071657946277, -0.06435071657946273, -0.06435071657946274, -0.0643507165794626 },
    .{ 0.0, 0.0, -0.4517556589999482, 0.15854503551840063, 0.0, -0.04038515160822202, 0.0074182263792423875, 0.39351034269210167, -0.45175565899994635, 0.007418226379244351, 0.1107416575309343, 0.08298163094882051, 0.15854503551839705, 0.3935103426921022, 0.0829816309488214, -0.45175565899994796 },
    .{ 0.0, 0.0, -0.304684750724869, 0.5112616136591823, 0.0, 0.0, -0.290480129728998, -0.06578701549142804, 0.304684750724884, 0.2904801297290076, 0.0, -0.23889773523344604, -0.5112616136592012, 0.06578701549142545, 0.23889773523345467, 0.0 },
    .{ 0.0, 0.0, 0.3017929516615495, 0.25792362796341184, 0.0, 0.16272340142866204, 0.09520022653475037, 0.0, 0.3017929516615503, 0.09520022653475055, -0.16272340142866173, -0.35312385449816297, 0.25792362796341295, 0.0, -0.3531238544981624, -0.6035859033230976 },
    .{ 0.0, 0.0, 0.40824829046386274, 0.0, 0.0, 0.0, 0.0, -0.4082482904638628, -0.4082482904638635, 0.0, 0.0, -0.40824829046386296, 0.0, 0.4082482904638634, 0.408248290463863, 0.0 },
    .{ 0.0, 0.0, 0.1747866975480809, 0.0812611176717539, 0.0, 0.0, -0.3675398009862027, -0.307882213957909, -0.17478669754808135, 0.3675398009862011, 0.0, 0.4826689115059883, -0.08126111767175039, 0.30788221395790305, -0.48266891150598584, 0.0 },
    .{ 0.0, 0.0, -0.21105601049335784, 0.18567180916109802, 0.0, 0.0, 0.49215859013738733, -0.38525013709251915, 0.21105601049335806, -0.49215859013738905, 0.0, 0.17419412659916217, -0.18567180916109904, 0.3852501370925211, -0.1741941265991621, 0.0 },
    .{ 0.0, 0.0, -0.14266084808807264, -0.3416446842253372, 0.0, 0.7367497537172237, 0.24627107722075148, -0.08574019035519306, -0.14266084808807344, 0.24627107722075137, 0.14883399227113567, -0.04768680350229251, -0.3416446842253373, -0.08574019035519267, -0.047686803502292804, -0.14266084808807242 },
    .{ 0.0, 0.0, -0.13813540350758585, 0.3302282550303788, 0.0, 0.08755115000587084, -0.07946706605909573, -0.4613374887461511, -0.13813540350758294, -0.07946706605910261, 0.49724647109535086, 0.12538059448563663, 0.3302282550303805, -0.4613374887461554, 0.12538059448564315, -0.13813540350758452 },
    .{ 0.0, 0.0, -0.17437602599651067, 0.0702790691196284, 0.0, -0.2921026642334881, 0.3623817333531167, 0.0, -0.1743760259965108, 0.36238173335311646, 0.29210266423348785, -0.4326608024727445, 0.07027906911962818, 0.0, -0.4326608024727457, 0.34875205199302267 },
    .{ 0.0, 0.0, 0.11354987314994337, -0.07417504595810355, 0.0, 0.19402893032594343, -0.435190496523228, 0.21918684838857466, 0.11354987314994257, -0.4351904965232251, 0.5550443808910661, -0.25468277124066463, -0.07417504595810233, 0.2191868483885728, -0.25468277124066413, 0.1135498731499429 },
};

/// `AFVIDCT4x4`: `pixels[i] = sum_j basis[j][i] * coeffs[j]`.
fn afvIdct4x4(coeffs: *const [16]f32, pixels: *[16]f32) void {
    for (0..16) |i| {
        var acc: f32 = 0;
        for (0..16) |j| {
            acc += coeffs[j] * k4x4AfvBasis[j][i];
        }
        pixels[i] = acc;
    }
}

/// `AFVTransformToPixels<afv_kind>` (dec_transforms-inl.h). `coefs` is
/// the 8x8 block in the transposed layout.
fn afvTransformToPixels(
    comptime afv_kind: usize,
    coefs: *const [64]f32,
    pixels: []f32,
    pstride: usize,
    scratch: []f32,
) void {
    const afv_x = afv_kind & 1;
    const afv_y = afv_kind / 2;
    var dcs: [3]f32 = undefined;
    const block00 = coefs[0];
    const block01 = coefs[1];
    const block10 = coefs[8];
    dcs[0] = (block00 + block10 + block01) * 4.0;
    dcs[1] = (block00 + block10 - block01);
    dcs[2] = block00 - block10;
    // IAFV: (even, even) positions.
    var coeff: [16]f32 = undefined;
    coeff[0] = dcs[0];
    for (0..4) |iy| {
        for (0..4) |ix| {
            if (ix == 0 and iy == 0) continue;
            coeff[iy * 4 + ix] = coefs[iy * 2 * 8 + ix * 2];
        }
    }
    var block: [32]f32 = @splat(0);
    {
        var pixels4: [16]f32 = undefined;
        afvIdct4x4(&coeff, &pixels4);
        for (0..4) |iy| {
            for (0..4) |ix| {
                block[(if (afv_y == 1) 3 - iy else iy) * 4 +
                    (if (afv_x == 1) 3 - ix else ix)] = pixels4[iy * 4 + ix];
            }
        }
        for (0..4) |iy| {
            for (0..4) |ix| {
                pixels[(iy + afv_y * 4) * pstride + afv_x * 4 + ix] =
                    block[iy * 4 + ix];
            }
        }
    }
    // IDCT4x4 in (odd, even) positions: the x offset is
    // `(afv_x == 1 ? 0 : 4)` — the sub-block sits in the *other* half of
    // the even columns than the AFV corner.
    block[0] = dcs[1];
    for (0..4) |iy| {
        for (0..4) |ix| {
            if (ix == 0 and iy == 0) continue;
            block[iy * 4 + ix] = coefs[iy * 2 * 8 + ix * 2 + 1];
        }
    }
    scaledIdct(
        &block,
        4,
        4,
        pixels[afv_y * 4 * pstride + (if (afv_x == 1) 0 else 4) ..],
        pstride,
        scratch,
    );
    // IDCT4x8.
    block[0] = dcs[2];
    for (0..4) |iy| {
        for (0..8) |ix| {
            if (ix == 0 and iy == 0) continue;
            block[iy * 8 + ix] = coefs[(1 + iy * 2) * 8 + ix];
        }
    }
    scaledIdct(
        &block,
        8,
        4,
        pixels[(if (afv_y == 1) 0 else 4) * pstride ..],
        pstride,
        scratch,
    );
}

/// `TransformToPixels` (dec_transforms-inl.h): dispatch over the
/// strategies. `coefs` is the varblock coefficient block in the libjxl
/// layout; pixels are written to `out[y * pstride + x]` for the covered
/// rectangle. `scratch` (>= w*h) and `out` (>= w*h) are caller-provided.
pub fn transformToPixels(
    strategy: AcStrategyType,
    coefs: []const f32,
    out: []f32,
    pstride: usize,
    scratch: []f32,
) void {
    const acs = AcStrategy.fromRawStrategy(@intFromEnum(strategy));
    const covx = acs.coveredBlocksX();
    const covy = acs.coveredBlocksY();
    const w = covx * 8;
    const h = covy * 8;
    switch (strategy) {
        .identity => {
            // IDENTITY (dec_transforms-inl.h): a 2x2 arrangement of
            // 4x4 sub-predictions with a shared DC.
            var dcs: [4]f32 = undefined;
            const block00 = coefs[0];
            const block01 = coefs[1];
            const block10 = coefs[8];
            const block11 = coefs[9];
            dcs[0] = block00 + block01 + block10 + block11;
            dcs[1] = block00 + block01 - block10 - block11;
            dcs[2] = block00 - block01 + block10 - block11;
            dcs[3] = block00 - block01 - block10 + block11;
            for (0..2) |y| {
                for (0..2) |x| {
                    const block_dc = dcs[y * 2 + x];
                    var residual_sum: f32 = 0;
                    for (0..4) |iy| {
                        for (0..4) |ix| {
                            if (ix == 0 and iy == 0) continue;
                            residual_sum += coefs[(y + iy * 2) * 8 + x + ix * 2];
                        }
                    }
                    out[(4 * y + 1) * pstride + 4 * x + 1] =
                        block_dc - residual_sum * (1.0 / 16.0);
                    for (0..4) |iy| {
                        for (0..4) |ix| {
                            if (ix == 1 and iy == 1) continue;
                            out[(y * 4 + iy) * pstride + x * 4 + ix] =
                                coefs[(y + iy * 2) * 8 + x + ix * 2] +
                                out[(4 * y + 1) * pstride + 4 * x + 1];
                        }
                    }
                    out[y * 4 * pstride + x * 4] =
                        coefs[(y + 2) * 8 + x + 2] +
                        out[(4 * y + 1) * pstride + 4 * x + 1];
                }
            }
        },
        .dct2x2 => {
            var block: [64]f32 = undefined;
            @memcpy(&block, coefs[0..64]);
            idct2TopBlock(2, &block);
            idct2TopBlock(4, &block);
            idct2TopBlock(8, &block);
            for (0..8) |y| {
                for (0..8) |x| {
                    out[y * pstride + x] = block[y * 8 + x];
                }
            }
        },
        .dct4x4 => {
            var dcs: [4]f32 = undefined;
            const block00 = coefs[0];
            const block01 = coefs[1];
            const block10 = coefs[8];
            const block11 = coefs[9];
            dcs[0] = block00 + block01 + block10 + block11;
            dcs[1] = block00 + block01 - block10 - block11;
            dcs[2] = block00 - block01 + block10 - block11;
            dcs[3] = block00 - block01 - block10 + block11;
            for (0..2) |y| {
                for (0..2) |x| {
                    var block: [16]f32 = undefined;
                    block[0] = dcs[y * 2 + x];
                    for (0..4) |iy| {
                        for (0..4) |ix| {
                            if (ix == 0 and iy == 0) continue;
                            block[iy * 4 + ix] =
                                coefs[(y + iy * 2) * 8 + x + ix * 2];
                        }
                    }
                    scaledIdct(
                        &block,
                        4,
                        4,
                        out[y * 4 * pstride + x * 4 ..],
                        pstride,
                        scratch,
                    );
                }
            }
        },
        .dct8x4 => {
            var dcs: [2]f32 = undefined;
            const block0 = coefs[0];
            const block1 = coefs[8];
            dcs[0] = block0 + block1;
            dcs[1] = block0 - block1;
            for (0..2) |x| {
                var block: [32]f32 = undefined;
                block[0] = dcs[x];
                for (0..4) |iy| {
                    for (0..8) |ix| {
                        if (ix == 0 and iy == 0) continue;
                        block[iy * 8 + ix] = coefs[(x + iy * 2) * 8 + ix];
                    }
                }
                scaledIdct(&block, 4, 8, out[x * 4 ..], pstride, scratch);
            }
        },
        .dct4x8 => {
            var dcs: [2]f32 = undefined;
            const block0 = coefs[0];
            const block1 = coefs[8];
            dcs[0] = block0 + block1;
            dcs[1] = block0 - block1;
            for (0..2) |y| {
                var block: [32]f32 = undefined;
                block[0] = dcs[y];
                for (0..4) |iy| {
                    for (0..8) |ix| {
                        if (ix == 0 and iy == 0) continue;
                        block[iy * 8 + ix] = coefs[(y + iy * 2) * 8 + ix];
                    }
                }
                scaledIdct(
                    &block,
                    8,
                    4,
                    out[y * 4 * pstride ..],
                    pstride,
                    scratch,
                );
            }
        },
        .afv0 => afvTransformToPixels(0, coefs[0..64], out, pstride, scratch),
        .afv1 => afvTransformToPixels(1, coefs[0..64], out, pstride, scratch),
        .afv2 => afvTransformToPixels(2, coefs[0..64], out, pstride, scratch),
        .afv3 => afvTransformToPixels(3, coefs[0..64], out, pstride, scratch),
        // Plain scaled IDCTs (the generic path also covers DCT-8, where
        // it is bit-identical to dct8Inverse).
        .dct, .dct16x16, .dct32x32, .dct16x8, .dct8x16, .dct32x8, .dct8x32, .dct32x16, .dct16x32, .dct64x64, .dct64x32, .dct32x64, .dct128x128, .dct128x64, .dct64x128, .dct256x256, .dct256x128, .dct128x256 => {
            scaledIdct(coefs, w, h, out, pstride, scratch);
        },
    }
}

/// The inverse DCT resample scales (`DCTResampleScales<N, 8N>`):
/// `kInvResampleScales[log2(covered)][k]` scales the LLF value at
/// frequency position k along an axis of `8*covered` pixels.
const kInvResampleScales = [_][]const f32{
    &[_]f32{1.000000000000000000}, // covered 1 (8 px)
    &[_]f32{ 1.000000000000000000, 1.108937353592731823 }, // covered 2 (16 px)
    &[_]f32{ 1.000000000000000000, 1.025760096781116015, 1.108937353592731823, 1.270559368765487251 }, // covered 4 (32 px)
    &[_]f32{ 1.0000000000000000, 1.0063534990068217, 1.0257600967811158, 1.0593017296817173, 1.1089373535927318, 1.1777765381970435, 1.2705593687654873, 1.3944898413647777 }, // covered 8 (64 px)
    &[_]f32{ 1.0, 1.0015830492062623, 1.0063534990068217, 1.0143759095928793, 1.0257600967811158, 1.0406645869480142, 1.0593017296817173, 1.0819447744633812, 1.1089373535927318, 1.1407059950032632, 1.1777765381970435, 1.2207956782315876, 1.2705593687654873, 1.3280505578213306, 1.3944898413647777, 1.4714043176061107 }, // covered 16 (128 px)
    &[_]f32{ 1.0, 1.0003954307206069, 1.0015830492062623, 1.0035668445360069, 1.0063534990068217, 1.009952439375063, 1.0143759095928793, 1.0196390660647288, 1.0257600967811158, 1.0327603660498115, 1.0406645869480142, 1.049501024072585, 1.0593017296817173, 1.0701028169146336, 1.0819447744633812, 1.0948728278734026, 1.1089373535927318, 1.124194353004584, 1.1407059950032632, 1.158541237256391, 1.1777765381970435, 1.1984966740820495, 1.2207956782315876, 1.244777922949508, 1.2705593687654873, 1.2982690107339132, 1.3280505578213306, 1.3600643892400104, 1.3944898413647777, 1.4315278911623237, 1.4714043176061107, 1.5143734423314616 }, // covered 32 (256 px)
};

/// `LowestFrequenciesFromDC` (dec_transforms-inl.h): fills the LLF of
/// the varblock coefficient block from the covered grid of DC values.
/// `dc` points at the DC of the covered block area with `dc_stride` (in
/// blocks); the block's LLF positions (`u < covx`, `v < covy` in the
/// block layout) receive the resample-scaled forward DCT of the DC grid.
pub fn lowestFrequenciesFromDC(
    strategy: AcStrategyType,
    dc: []const f32,
    dc_stride: usize,
    llf: []f32,
) void {
    switch (strategy) {
        .dct,
        .identity,
        .dct2x2,
        .dct4x4,
        .dct4x8,
        .dct8x4,
        .afv0,
        .afv1,
        .afv2,
        .afv3,
        => {
            llf[0] = dc[0];
        },
        else => {
            const acs = AcStrategy.fromRawStrategy(@intFromEnum(strategy));
            const covx = acs.coveredBlocksX();
            const covy = acs.coveredBlocksY();
            const stride = 8 * @max(covx, covy);
            // Small scaled DCT of the DC grid.
            var f: [1024]f32 = undefined;
            var t: [1024]f32 = undefined;
            scaledDctForward(dc, dc_stride, covx, covy, &f, &t);
            const scale_u = kInvResampleScales[std.math.log2_int(usize, covx)];
            const scale_v = kInvResampleScales[std.math.log2_int(usize, covy)];
            for (0..covy) |v| {
                for (0..covx) |u| {
                    const val = f[v * covx + u] * scale_v[v] * scale_u[u];
                    if (blockIsTransposed(covx * 8, covy * 8)) {
                        llf[u * stride + v] = val;
                    } else {
                        llf[v * stride + u] = val;
                    }
                }
            }
        },
    }
}

/// The pixel size of a strategy (width, height).
pub fn strategyPixelSize(strategy: AcStrategyType) struct { w: usize, h: usize } {
    const acs = AcStrategy.fromRawStrategy(@intFromEnum(strategy));
    return .{ .w = acs.coveredBlocksX() * 8, .h = acs.coveredBlocksY() * 8 };
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "dct8 forward/inverse roundtrip" {
    var px: [64]f32 = undefined;
    var prng = std.Random.DefaultPrng.init(42);
    const rnd = prng.random();
    for (&px) |*v| {
        v.* = rnd.float(f32) * 2.0 - 0.5;
    }
    var coefs: [64]f32 = undefined;
    dct8Forward(&px, &coefs);
    var back: [64]f32 = undefined;
    dct8Inverse(&coefs, &back);
    for (px, back) |a, b| {
        try std.testing.expectApproxEqAbs(a, b, 1e-5);
    }
}

test "dct8 flat block: DC == mean, layout transposed" {
    var px: [64]f32 = undefined;
    for (&px) |*v| v.* = 0.25;
    var coefs: [64]f32 = undefined;
    dct8Forward(&px, &coefs);
    // C(0,0) sits at index 0; every AC is zero.
    try std.testing.expectApproxEqAbs(
        @as(f32, 0.25),
        coefs[0],
        1e-6,
    );
    for (coefs[1..]) |v| {
        try std.testing.expectApproxEqAbs(
            @as(f32, 0),
            v,
            1e-6,
        );
    }
    // Single vertical frequency (v=3) impulse: pixel column constant,
    // rows vary -> C(0, 3) at index 8*0+3.
    var px2: [64]f32 = undefined;
    for (0..8) |y| {
        for (0..8) |x| {
            const ang = std.math.cos(
                (@as(f64, @floatFromInt(y)) + 0.5) * 3.0 * std.math.pi / 8.0,
            );
            px2[y * 8 + x] = @floatCast(ang);
        }
    }
    dct8Forward(&px2, &coefs);
    // C(0, 3) = (sum_x m[0][x]) * (sqrt(2)/8 * sum_y cos^2) = 1 * sqrt(2)/2.
    try std.testing.expectApproxEqAbs(
        @as(f32, std.math.sqrt2 / 2.0),
        coefs[3],
        1e-5,
    );
    // No energy in any other coefficient.
    for (coefs, 0..) |v, i| {
        if (i != 3) try std.testing.expectApproxEqAbs(
            @as(f32, 0),
            v,
            1e-6,
        );
    }
    var back2: [64]f32 = undefined;
    dct8Inverse(&coefs, &back2);
    for (px2, back2) |a, b| {
        try std.testing.expectApproxEqAbs(
            a,
            b,
            1e-5,
        );
    }
}

test "gaborish forward/inverse approximately invert" {
    const W = 33;
    const H = 17;
    var planes: [3][]f32 = undefined;
    var scratch: [3][]f32 = undefined;
    var storage: [3][W * H]f32 = undefined;
    var scratch_storage: [3][W * H]f32 = undefined;
    var prng = std.Random.DefaultPrng.init(7);
    const rnd = prng.random();
    for (0..3) |c| {
        for (&storage[c]) |*v| v.* = rnd.float(f32);
        planes[c] = &storage[c];
        scratch[c] = &scratch_storage[c];
    }
    const orig = storage;
    // A constant image passes both kernels unchanged (unit DC gain).
    for (0..3) |c| {
        @memset(&storage[c], 0.375);
    }
    gaborishForward(planes, W, H, 1.0, scratch);
    gaborishInverse(planes, W, H, scratch);
    for (0..3) |c| {
        for (&storage[c]) |v| {
            try std.testing.expectApproxEqAbs(
                @as(f32, 0.375),
                v,
                1e-6,
            );
        }
    }
    prng = std.Random.DefaultPrng.init(7);
    for (0..3) |c| {
        for (&storage[c]) |*v| v.* = rnd.float(f32);
    }
    gaborishForward(planes, W, H, 1.0, scratch);
    gaborishInverse(planes, W, H, scratch);
    for (0..3) |c| {
        for (0..H) |y| {
            for (0..W) |x| {
                // The 5x5 kernel is only an approximate inverse of the
                // decoder's 3x3 gaborish (enc_gaborish.cc: "Only an
                // approximation"); interior pixels round-trip to ~1%.
                if (x >= 2 and x + 2 < W and y >= 2 and y + 2 < H) {
                    try std.testing.expectApproxEqAbs(
                        orig[c][y * W + x],
                        planes[c][y * W + x],
                        2e-2,
                    );
                }
            }
        }
    }
}

test "adjustQuantBias matches the libjxl formula" {
    const b = [4]f32{
        1.0 - 0.05465007330715401,
        1.0 - 0.07005449891748593,
        1.0 - 0.049935103337343655,
        0.145,
    };
    try std.testing.expectEqual(
        @as(f32, 0),
        adjustQuantBias(0, 0, &b),
    );
    try std.testing.expectApproxEqAbs(
        b[0],
        adjustQuantBias(0, 1, &b),
        1e-7,
    );
    try std.testing.expectApproxEqAbs(
        -b[1],
        adjustQuantBias(1, -1, &b),
        1e-7,
    );
    try std.testing.expectApproxEqAbs(
        @as(f32, 2) - 0.145 / 2.0,
        adjustQuantBias(2, 2, &b),
        1e-6,
    );
    try std.testing.expectApproxEqAbs(
        @as(f32, -3) + 0.145 / 3.0,
        adjustQuantBias(0, -3, &b),
        1e-6,
    );
}

test "libshroom table: positive, DC heaviest, chroma coarser" {
    const w = libshroomDct8QuantWeights();
    for (w) |v| try std.testing.expect(v > 0);
    // X DC weight 3150, Y DC 560, B DC 512.
    try std.testing.expectApproxEqAbs(@as(f32, 3150.0), w[0], 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, 560.0), w[64], 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, 512.0), w[128], 1e-3);
    // Highest frequency is coarser than DC.
    try std.testing.expect(w[63] < w[0]);
}

test "scaledDctForward/scaledIdct roundtrip for every block size" {
    const sizes = [_][2]usize{
        .{ 8, 8 },   .{ 16, 16 }, .{ 32, 32 }, .{ 8, 16 },  .{ 16, 8 },
        .{ 8, 32 },  .{ 32, 8 },  .{ 16, 32 }, .{ 32, 16 }, .{ 4, 8 },
        .{ 8, 4 },   .{ 4, 4 },   .{ 64, 64 }, .{ 64, 32 }, .{ 32, 64 },
        .{ 128, 64 }, .{ 64, 128 },
    };
    for (sizes) |s| {
        const w = s[0];
        const h = s[1];
        var prng = std.Random.DefaultPrng.init(11);
        const rnd = prng.random();
        var pixels: [128 * 128]f32 = undefined;
        var coefs: [128 * 128]f32 = undefined;
        var recon: [128 * 128]f32 = undefined;
        var scratch: [128 * 128]f32 = undefined;
        for (0..h) |y| {
            for (0..w) |x| pixels[y * w + x] = rnd.float(f32) * 4 - 2;
        }
        var f: [128 * 128]f32 = undefined;
        var t: [128 * 128]f32 = undefined;
        scaledDctForward(&pixels, w, w, h, &f, &t);
        if (blockIsTransposed(w, h)) {
            // W <= H: coefficient layout is u * H + v.
            for (0..h) |v| {
                for (0..w) |u| coefs[u * h + v] = f[v * w + u];
            }
        } else {
            // W > H: coefficient layout is v * W + u (row-major).
            for (0..h) |v| {
                for (0..w) |u| coefs[v * w + u] = f[v * w + u];
            }
        }
        scaledIdct(&coefs, w, h, &recon, w, &scratch);
        var maxerr: f32 = 0;
        for (0..w * h) |i| maxerr = @max(maxerr, @abs(pixels[i] - recon[i]));
        try std.testing.expect(maxerr < 1e-3);
    }
}

test "dct8Inverse is the 8x8 special case of scaledIdct" {
    var prng = std.Random.DefaultPrng.init(29);
    const rnd = prng.random();
    var coefs: [64]f32 = undefined;
    for (&coefs) |*v| v.* = rnd.float(f32) * 2 - 1;
    var out1: [64]f32 = undefined;
    var out2: [64]f32 = undefined;
    var scratch: [64]f32 = undefined;
    dct8Inverse(&coefs, &out1);
    scaledIdct(&coefs, 8, 8, &out2, 8, &scratch);
    for (0..64) |i| {
        try std.testing.expectApproxEqAbs(out1[i], out2[i], 1e-4);
    }
}

test "transformToPixels of every plain DCT size roundtrips" {
    const cases = [_]AcStrategyType{
        .dct, .dct16x16, .dct16x8, .dct8x16, .dct32x32, .dct32x8,
        .dct8x32, .dct32x16, .dct16x32, .dct64x64, .dct64x32, .dct32x64,
        .dct128x128, .dct128x64, .dct64x128,
    };
    for (cases) |st| {
        const acs = AcStrategy.fromRawStrategy(@intFromEnum(st));
        const w = acs.coveredBlocksX() * 8;
        const h = acs.coveredBlocksY() * 8;
        var prng = std.Random.DefaultPrng.init(7);
        const rnd = prng.random();
        var pixels: [128 * 128]f32 = undefined;
        for (0..h) |y| {
            for (0..w) |x| pixels[y * w + x] = rnd.float(f32) * 4 - 2;
        }
        var f: [128 * 128]f32 = undefined;
        var t: [128 * 128]f32 = undefined;
        scaledDctForward(&pixels, w, w, h, &f, &t);
        var coefs: [128 * 128]f32 = @splat(0);
        // LLF positions first (the covered DC grid), then the rest.
        var cy = acs.coveredBlocksY();
        var cx = acs.coveredBlocksX();
        if (cy > cx) std.mem.swap(usize, &cy, &cx); // cy = min, cx = max
        const transposed = blockIsTransposed(w, h);
        // DC grid -> LLF: the dc of covered block (ix, iy) is the block
        // mean; the forward DCT of the block means gives the LLF.
        for (0..h) |v| {
            for (0..w) |u| {
                const lin: usize = if (transposed) u * h + v else v * w + u;
                coefs[lin] = f[v * w + u];
            }
        }
        var out: [128 * 128]f32 = undefined;
        var scratch: [128 * 128]f32 = undefined;
        transformToPixels(st, &coefs, &out, w, &scratch);
        var maxerr: f32 = 0;
        for (0..w * h) |i| maxerr = @max(maxerr, @abs(pixels[i] - out[i]));
        try std.testing.expect(maxerr < 1e-3);
    }
}

test "lowestFrequenciesFromDC fills the LLF with the DC mean" {
    // Single-block strategies: LLF = the DC itself.
    {
        var llf: [64]f32 = @splat(0);
        const dc = [_]f32{ 3.5 };
        lowestFrequenciesFromDC(.dct, &dc, 1, &llf);
        try std.testing.expectApproxEqAbs(@as(f32, 3.5), llf[0], 1e-6);
    }
    // 16x16: the LLF is the 2x2 forward DCT of the 2x2 DC grid,
    // resample-scaled; a constant DC grid yields the mean in LLF[0] and
    // (near) zero elsewhere.
    {
        var llf: [256]f32 = @splat(0);
        const dc = [4]f32{ 4.0, 8.0, 12.0, 16.0 };
        lowestFrequenciesFromDC(.dct16x16, &dc, 2, &llf);
        // Constant-grid special case first: DC-mean at [0].
        var llf2: [256]f32 = @splat(0);
        const dc2 = [4]f32{ 5.0, 5.0, 5.0, 5.0 };
        lowestFrequenciesFromDC(.dct16x16, &dc2, 2, &llf2);
        try std.testing.expectApproxEqAbs(@as(f32, 5.0), llf2[0], 1e-4);
        // Non-constant: LLF[0] is the mean of the four DCs.
        try std.testing.expectApproxEqAbs(@as(f32, 10.0), llf[0], 1e-4);
    }
}
