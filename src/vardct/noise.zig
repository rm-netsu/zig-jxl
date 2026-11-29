//! Port of libjxl's film-grain noise synthesis for VarDCT frames:
//! `dec_noise.cc` (the per-frame `NoiseParams` bit format, the
//! Xorshift128+ noise input), `render_pipeline/stage_noise.cc`
//! (`ConvolveNoiseStage` + `AddNoiseStage`) and `enc_photon_noise.cc`
//! (`SimulatePhotonNoise`, the cjxl `--photon_noise_iso` model).
//!
//! Codestream layout: the frame header carries the `kNoise` flag and the
//! 8-entry noise LUT rides the DC global section right after the patch
//! dictionary (`DecodeNoise`/`EncodeNoise`: 8 x 10-bit values scaled by
//! 1/1024).
//!
//! The noise input: three random planes at the (upsampled) output
//! resolution, filled per 256x256 group tile by one Xorshift128+ seeded
//! with `(visible_frame_index, nonvisible_frame_index, x0, y0)` — the
//! group origin in output space; libjxl seeds per `group_dim` sub-rect
//! (`Random3Planes`). The values are floats in [1, 2) built from 23
//! random mantissa bits; the whole RNG stream per row
//! (`RandomImage`) is deterministic: whole 16-float batches while more
//! than a batch remains, then one final batch for the tail.
//!
//! `ConvolveNoiseStage` turns each random plane into a zero-sum
//! high-pass kernel (4 * (box - center)); `AddNoiseStage` adds
//! correlated red/green grain to the XYB planes, the strength
//! interpolated from the LUT over `(Y-X)/2` and `(Y+X)/2` and the
//! correlation carried by the DC-level chroma-from-luma ratios.

const std = @import("std");
const bit_io = @import("../base/bit_io.zig");
const nlee = @import("../base/nlee.zig");
const opsin_mod = @import("opsin.zig");

const BitReader = bit_io.BitReader;
const BitWriter = bit_io.BitWriter;

/// libjxl `kNoisePrecision` (10-bit fixed-point LUT values).
pub const kNoisePrecision: f32 = 1024.0;

/// `kNoiseLutMax = 1023.4999 / 1024`.
pub const kNoiseLutMax: f32 = 1023.4999 / kNoisePrecision;

pub const kNumNoisePoints: usize = 8;

/// The per-frame noise strength LUT (`noise.h NoiseParams`).
pub const NoiseParams = struct {
    lut: [kNumNoisePoints]f32 = @splat(0),

    pub fn hasAny(self: *const NoiseParams) bool {
        for (self.lut) |v| {
            if (@abs(v) > 1e-3) return true;
        }
        return false;
    }

    /// `DecodeNoise`: 8 x 10-bit values / kNoisePrecision.
    pub fn read(self: *NoiseParams, br: *BitReader) !void {
        for (&self.lut) |*v| {
            const quant = br.readBits(10);
            v.* = @as(f32, @floatFromInt(quant)) / kNoisePrecision;
        }
    }

    /// `EncodeNoise` (via `EncodeFloatParam`): round(v * precision).
    /// Values must be non-negative and < 1024/1024 after rounding.
    pub fn write(self: *const NoiseParams, writer: *BitWriter) !void {
        for (self.lut) |v| {
            if (v < 0 or v > kNoiseLutMax + 1.0 / kNoisePrecision)
                return error.InvalidNoiseParams;
            const q: u32 = @intFromFloat(@round(v * kNoisePrecision));
            if (q >= 1024) return error.InvalidNoiseParams;
            writer.write(10, @intCast(q));
        }
    }
};

// ---------------------------------------------------------------------------
// Photon noise model (enc_photon_noise.cc SimulatePhotonNoise)
// ---------------------------------------------------------------------------

/// `SimulatePhotonNoise(xsize, ysize, iso)` — the analytic sensor model
/// of `enc_photon_noise.cc` (35mm sensor, daylight spectrum). Produces
/// the 8-entry LUT cjxl writes for `--photon_noise_iso`.
pub fn simulatePhotonNoise(xsize: usize, ysize: usize, iso: f32) NoiseParams {
    const kPhotonsPerLxSPerUm2: f32 = 11260.0;
    const kEffectiveQuantumEfficiency: f32 = 0.20;
    const kPhotoResponseNonUniformity: f32 = 0.005;
    const kInputReferredReadNoise: f32 = 3.0;
    const kSensorAreaUm2: f32 = 36000.0 * 24000.0;

    const bias = opsin_mod.kOpsinAbsorbanceBias;
    const bias_cbrt = std.math.cbrt(bias);

    // Focal plane exposure for 18% of kDefaultIntensityTarget, in lx*s.
    const h_18 = 10.0 / iso;
    const pixel_area_um2 = kSensorAreaUm2 /
        @as(f32, @floatFromInt(xsize * ysize));
    const electrons_per_pixel_18 = kEffectiveQuantumEfficiency *
        kPhotonsPerLxSPerUm2 * h_18 * pixel_area_um2;

    var params = NoiseParams{};
    for (0..kNumNoisePoints) |i| {
        const scaled_index = @as(f32, @floatFromInt(i)) /
            @as(f32, @floatFromInt(kNumNoisePoints - 2));
        const y = 2.0 * scaled_index;
        const linear = @max(
            0.0,
            std.math.pow(f32, y - bias_cbrt, 3.0) + bias,
        );
        const electrons_per_pixel = electrons_per_pixel_18 * (linear / 0.18);
        const noise = @sqrt(
            kInputReferredReadNoise * kInputReferredReadNoise +
                electrons_per_pixel +
                kPhotoResponseNonUniformity * electrons_per_pixel *
                    kPhotoResponseNonUniformity * electrons_per_pixel,
        );
        const linear_noise = noise * (0.18 / electrons_per_pixel_18);
        const opsin_derivative = (1.0 / 3.0) /
            std.math.pow(f32, std.math.cbrt(linear - bias), 2.0);
        const opsin_noise = linear_noise * opsin_derivative;
        params.lut[i] = std.math.clamp(
            opsin_noise / (0.22 * std.math.sqrt(2.0) * 1.13),
            0.0,
            kNoiseLutMax,
        );
    }
    return params;
}

// ---------------------------------------------------------------------------
// The noise input RNG (xorshift128plus-inl.h + dec_noise.cc RandomImage)
// ---------------------------------------------------------------------------

/// libjxl `Xorshift128Plus`: 8 parallel generators, the 4-seed
/// SplitMix64 initialization and the 8-word `Fill`.
const Xorshift128Plus = struct {
    s0: [8]u64,
    s1: [8]u64,

    fn splitMix64(z0: u64) u64 {
        var z = z0;
        z = (z ^ (z >> 30)) *% 0xBF58476D1CE4E5B9;
        z = (z ^ (z >> 27)) *% 0x94D049BB133111EB;
        return z ^ (z >> 31);
    }

    pub fn init(seed1: u32, seed2: u32, seed3: u32, seed4: u32) Xorshift128Plus {
        var self: Xorshift128Plus = undefined;
        const a: u64 = (@as(u64, seed1) << 32) + seed2;
        const b: u64 = (@as(u64, seed3) << 32) + seed4;
        self.s0[0] = splitMix64(a +% 0x9E3779B97F4A7C15);
        self.s1[0] = splitMix64(b +% 0x9E3779B97F4A7C15);
        // Each half chains independently (unlike the single-seed
        // constructor, which crosses): s0[i] = SM(s0[i-1]),
        // s1[i] = SM(s1[i-1]).
        var i: usize = 1;
        while (i < 8) : (i += 1) {
            self.s0[i] = splitMix64(self.s0[i - 1]);
            self.s1[i] = splitMix64(self.s1[i - 1]);
        }
        return self;
    }

    /// One `Fill`: 8 u64 outputs (bits = s0[i] + s1[i]) with the
    /// state update of the scalar reference.
    pub fn fill(self: *Xorshift128Plus) [8]u64 {
        var out: [8]u64 = undefined;
        for (0..8) |i| {
            const a = self.s0[i];
            const b = self.s1[i];
            out[i] = a +% b;
            self.s0[i] = b;
            var s1 = a ^ (a << 23);
            s1 = s1 ^ b ^ (s1 >> 18) ^ (b >> 5);
            self.s1[i] = s1;
        }
        return out;
    }
};

/// `RandomImage`: fills `w * h` floats of one tile row by row into the
/// whole-plane buffer at (x0, y0) with the image stride (tiles of one
/// 256-group are sub-rects, not contiguous blocks); each row consumes
/// whole 16-float batches while more than one batch remains, then one
/// final batch covers the tail (values in [1, 2) from the top 23
/// mantissa bits). `rng` state carries over rows/planes.
fn randomImage(rng: *Xorshift128Plus, plane: []f32, stride: usize, x0: usize, y0: usize, w: usize, h: usize) void {
    const kFloatsPerBatch = 16;
    var y: usize = 0;
    while (y < h) : (y += 1) {
        const row = plane[(y0 + y) * stride + x0 ..][0..w];
        var x: usize = 0;
        var batch: [16]u32 = undefined;
        while (x + kFloatsPerBatch < w) : (x += kFloatsPerBatch) {
            const bits = rng.fill();
            for (0..8) |i| {
                batch[2 * i] = @truncate(bits[i]);
                batch[2 * i + 1] = @truncate(bits[i] >> 32);
            }
            for (0..kFloatsPerBatch) |k| {
                row[x + k] = bitcast12(batch[k]);
            }
        }
        {
            const bx0 = x;
            const bits = rng.fill();
            for (0..8) |i| {
                batch[2 * i] = @truncate(bits[i]);
                batch[2 * i + 1] = @truncate(bits[i] >> 32);
            }
            while (x < w) : (x += 1) {
                row[x] = bitcast12(batch[x - bx0]);
            }
        }
    }
}

/// `BitsToFloat`: (bits >> 9) | 0x3F800000 => [1, 2).
inline fn bitcast12(bits: u32) f32 {
    const v: u32 = (bits >> 9) | 0x3F800000;
    return @bitCast(v);
}

/// Generates the three noise-input planes for the whole (output-space)
/// image: libjxl's `PrepareNoiseInput` per 256x256 tile, seeded with
/// `(1, 0, x0, y0)` for the first-and-only visible still frame and the
/// tile origin in output space (the seed x0/y0 of `Random3Planes`:
/// `(gx * upsampling + ix) * group_dim`). With `upsampling` > 1 each
/// coded-space group covers `upsampling^2` output-space tiles.
pub fn generateNoiseInput(
    allocator: std.mem.Allocator,
    out_w: usize,
    out_h: usize,
    upsampling: usize,
) ![3][]f32 {
    var planes: [3][]f32 = undefined;
    var made: usize = 0;
    errdefer for (planes[0..made]) |p| allocator.free(p);
    for (&planes) |*p| {
        p.* = try allocator.alloc(f32, out_w * out_h);
        made += 1;
    }
    errdefer for (&planes) |p| allocator.free(p);

    const group_dim: usize = 256;
    // Coded-space group grid.
    const coded_w = std.math.divCeil(usize, out_w, upsampling) catch 1;
    const coded_h = std.math.divCeil(usize, out_h, upsampling) catch 1;
    const gx_blocks = std.math.divCeil(usize, coded_w, group_dim) catch 1;
    const gy_blocks = std.math.divCeil(usize, coded_h, group_dim) catch 1;

    for (0..gy_blocks) |gy| {
        for (0..gx_blocks) |gx| {
            for (0..upsampling) |iy| {
                for (0..upsampling) |ix| {
                    const x0 = (gx * upsampling + ix) * group_dim;
                    const y0 = (gy * upsampling + iy) * group_dim;
                    // The tile rect, clipped to the image bounds (the
                    // buffer rect of `GetInputBuffers`).
                    if (x0 >= out_w or y0 >= out_h) continue;
                    const tw = @min(group_dim, out_w - x0);
                    const th = @min(group_dim, out_h - y0);
                    var rng = Xorshift128Plus.init(
                        1,
                        0,
                        @intCast(x0),
                        @intCast(y0),
                    );
                    for (&planes) |p| {
                        randomImage(&rng, p, out_w, x0, y0, tw, th);
                    }
                }
            }
        }
    }
    return planes;
}

// ---------------------------------------------------------------------------
// ConvolveNoiseStage
// ---------------------------------------------------------------------------

/// The zero-sum high-pass of `ConvolveNoiseStage`:
/// `out = 0.16 * sum(5x5 ring) - 3.84 * center` with mirrored borders
/// (the accumulation order follows the reference's row-interleaved sum).
pub fn convolveNoise(
    allocator: std.mem.Allocator,
    plane: []f32,
    w: usize,
    h: usize,
) !void {
    const out = try allocator.alloc(f32, w * h);
    defer allocator.free(out);
    for (0..h) |y| {
        for (0..w) |x| {
            const yi: i64 = @intCast(y);
            const xi: i64 = @intCast(x);
            const p00 = plane[y * w + x];
            var others: f32 = 0;
            var i: i64 = -2;
            while (i <= 2) : (i += 1) {
                others += at(plane, w, h, xi + i, yi - 2);
                others += at(plane, w, h, xi + i, yi - 1);
                others += at(plane, w, h, xi + i, yi + 1);
                others += at(plane, w, h, xi + i, yi + 2);
            }
            others += at(plane, w, h, xi - 2, yi);
            others += at(plane, w, h, xi - 1, yi);
            others += at(plane, w, h, xi + 1, yi);
            others += at(plane, w, h, xi + 2, yi);
            // 4 * (1 - box kernel)
            out[y * w + x] = @mulAdd(f32, others, 0.16, p00 * -3.84);
        }
    }
    @memcpy(plane, out);
}

/// One plane sample at a mirrored (x, y).
inline fn at(p: []const f32, w2: usize, h2: usize, xx: i64, yy: i64) f32 {
    const mx: usize = @intCast(nlee.mirror(xx, @intCast(w2)));
    const my: usize = @intCast(nlee.mirror(yy, @intCast(h2)));
    return p[my * w2 + mx];
}

// ---------------------------------------------------------------------------
// AddNoiseStage
// ---------------------------------------------------------------------------

/// The LUT lookup of `StrengthEvalLut::operator()` +
/// `NoiseStrength`'s [0, 1] clamp.
fn noiseStrength(params: *const NoiseParams, x: f32) f32 {
    const k_scale: f32 = @floatFromInt(kNumNoisePoints - 2);
    const scaled = @max(0.0, x * k_scale);
    var floor_x: f32 = @floor(scaled);
    var frac = scaled - floor_x;
    if (scaled >= k_scale + 1.0) {
        floor_x = k_scale;
        frac = 1.0;
    }
    const idx: usize = @intFromFloat(floor_x);
    const low = params.lut[idx];
    const hi = params.lut[idx + 1];
    const v = @mulAdd(f32, hi - low, frac, low);
    return @max(@min(v, 1.0), 0.0);
}

/// `AddNoiseStage::ProcessRow` on whole-image XYB planes:
///   in_g = (Y - X) * 0.5, in_r = (Y + X) * 0.5
///   red   = ns_r * (127/128 * rnd_c + 1/128 * rnd_r)
///   green = ns_g * (127/128 * rnd_c + 1/128 * rnd_g)
///   X += ytox * (red + green) + (red - green)
///   Y += red + green
///   B += ytob * (red + green)
/// with rnd = noise_input * 0.22 and ytox/ytob the DC-level
/// chroma-from-luma ratios (`ColorCorrelation::YtoXRatio(0)`).
pub fn addNoise(
    xyb: *[3][]f32,
    w: usize,
    h: usize,
    params: *const NoiseParams,
    noise: *const [3][]f32,
    ytox: f32,
    ytob: f32,
) void {
    if (!params.hasAny()) return;
    const kRGCorr: f32 = 127.0 / 128.0;
    const kRGNCorr: f32 = 1.0 / 128.0;
    const norm_const: f32 = 0.22;
    const half: f32 = 0.5;

    for (0..h) |y| {
        for (0..w) |x| {
            const i = y * w + x;
            const vx = xyb[0][i];
            const vy = xyb[1][i];
            const in_g = (vy - vx) * half;
            const in_r = (vy + vx) * half;
            const ns_g = noiseStrength(params, in_g);
            const ns_r = noiseStrength(params, in_r);

            const rnd_r = noise[0][i] * norm_const;
            const rnd_g = noise[1][i] * norm_const;
            const rnd_c = noise[2][i] * norm_const;

            const red = ns_r * @mulAdd(f32, kRGNCorr, rnd_r, kRGCorr * rnd_c);
            const green = ns_g * @mulAdd(f32, kRGNCorr, rnd_g, kRGCorr * rnd_c);
            const rg = red + green;

            xyb[0][i] = @mulAdd(f32, ytox, rg, red - green) + vx;
            xyb[1][i] = vy + rg;
            xyb[2][i] = @mulAdd(f32, ytob, rg, xyb[2][i]);
        }
    }
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "noise params bit roundtrip" {
    var w = bit_io.BitWriter.init(testing.allocator);
    defer w.deinit();
    const params = NoiseParams{ .lut = .{
        0.0,
        0.25,
        0.5,
        kNoiseLutMax,
        0.125,
        0.0,
        0.0625,
        0.03125,
    } };
    try params.write(&w);
    var br = BitReader.init(w.getSpan());
    var back = NoiseParams{};
    try back.read(&br);
    for (params.lut, back.lut) |a, b| {
        try testing.expectApproxEqAbs(a, b, 1.0 / 1024.0);
    }
}

test "photon noise model shape" {
    // ISO 100 on a 256x256 frame: a plausible, monotone-ish,
    // in-range LUT (this is libjxl's own model output shape).
    const p = simulatePhotonNoise(256, 256, 100.0);
    try testing.expect(p.hasAny());
    for (p.lut) |v| {
        try testing.expect(v >= 0.0 and v <= kNoiseLutMax + 1e-6);
    }
    // A larger ISO (more light => less relative photon noise? no:
    // higher ISO = less photons per unit exposure => MORE relative
    // noise): the model's LUT grows with ISO.
    const p2 = simulatePhotonNoise(256, 256, 6400.0);
    try testing.expect(p2.lut[6] > p.lut[6]);
}

test "xorshift128+ splitmix seeding vector" {
    // The constructor chains: s0[0] = SM(a + k); s1[0] = SM(b + k);
    // s0[i] = SM(s0[i-1]); s1[i] = SM(s1[i-1]) (each half
    // independently, unlike the single-seed constructor) — recomputed
    // with a reference SplitMix64 here.
    const sm = struct {
        fn f(z: u64) u64 {
            var t = (z ^ (z >> 30)) *% 0xBF58476D1CE4E5B9;
            t = (t ^ (t >> 27)) *% 0x94D049BB133111EB;
            return t ^ (t >> 31);
        }
    }.f;
    const a: u64 = (1 << 32) + 0;
    const b: u64 = (16 << 32) + 64;
    const rng = Xorshift128Plus.init(1, 0, 16, 64);
    try testing.expectEqual(sm(a +% 0x9E3779B97F4A7C15), rng.s0[0]);
    try testing.expectEqual(sm(b +% 0x9E3779B97F4A7C15), rng.s1[0]);
    var s0: [8]u64 = undefined;
    var s1: [8]u64 = undefined;
    s0[0] = sm(a +% 0x9E3779B97F4A7C15);
    s1[0] = sm(b +% 0x9E3779B97F4A7C15);
    var i: usize = 1;
    while (i < 8) : (i += 1) {
        s0[i] = sm(s0[i - 1]);
        s1[i] = sm(s1[i - 1]);
    }
    for (0..8) |k| {
        try testing.expectEqual(s0[k], rng.s0[k]);
        try testing.expectEqual(s1[k], rng.s1[k]);
    }
}

test "noise input values in [1,2) and deterministic" {
    const alloc = testing.allocator;
    const planes1 = try generateNoiseInput(alloc, 100, 60, 1);
    defer for (planes1) |p| alloc.free(p);
    const planes2 = try generateNoiseInput(alloc, 100, 60, 1);
    defer for (planes2) |p| alloc.free(p);
    for (planes1, planes2) |pa, pb| {
        for (pa, pb) |a, b| {
            try testing.expectEqual(a, b); // deterministic per seed
            try testing.expect(a >= 1.0 and a < 2.0);
        }
    }
}

test "convolved noise sums to ~0 on average" {
    // The kernel is zero-sum: on [1,2)-uniform input the filtered
    // plane has near-zero mean.
    const alloc = testing.allocator;
    const w = 64;
    const h = 64;
    const plane = try alloc.alloc(f32, w * h);
    defer alloc.free(plane);
    for (plane, 0..) |*v, i| v.* = 1.0 + @as(f32, @floatFromInt(i % 64)) / 64.0;
    try convolveNoise(alloc, plane, w, h);
    var sum: f32 = 0;
    for (plane) |v| sum += v;
    try testing.expect(@abs(sum / @as(f32, @floatFromInt(w * h))) < 0.1);
}

test "addNoise modifies Y more than nothing" {
    const alloc = testing.allocator;
    const w = 16;
    const h = 16;
    var xyb: [3][]f32 = .{
        try alloc.alloc(f32, w * h),
        try alloc.alloc(f32, w * h),
        try alloc.alloc(f32, w * h),
    };
    defer for (&xyb) |p| alloc.free(p);
    for (&xyb) |p| @memset(p, 0.25);
    const noise: [3][]f32 = .{
        try alloc.alloc(f32, w * h),
        try alloc.alloc(f32, w * h),
        try alloc.alloc(f32, w * h),
    };
    defer for (&noise) |p| alloc.free(p);
    for (&noise) |p| @memset(p, 1.5);
    const params = NoiseParams{ .lut = .{ 0.5, 0.5, 0.5, 0.5, 0.5, 0.5, 0.5, 0.5 } };
    addNoise(&xyb, w, h, &params, &noise, 0.0, 0.0);
    // in_g = in_r = 0 => strength = lut[0] = 0.5;
    // red = green = 0.5 * (127/128*1.5*0.22 + 1/128*...) ~ 0.5*0.33;
    // Y += red + green > 0.
    try testing.expect(xyb[1][0] > 0.25);
    try testing.expect(xyb[1][0] < 1.0);
}

test "addNoise zero LUT is a no-op" {
    const alloc = testing.allocator;
    const w = 4;
    const h = 4;
    var xyb: [3][]f32 = .{
        try alloc.alloc(f32, w * h),
        try alloc.alloc(f32, w * h),
        try alloc.alloc(f32, w * h),
    };
    defer for (&xyb) |p| alloc.free(p);
    for (&xyb) |p| @memset(p, 0.25);
    const noise: [3][]f32 = .{
        try alloc.alloc(f32, w * h),
        try alloc.alloc(f32, w * h),
        try alloc.alloc(f32, w * h),
    };
    defer for (&noise) |p| alloc.free(p);
    for (&noise) |p| @memset(p, 1.5);
    const params = NoiseParams{};
    addNoise(&xyb, w, h, &params, &noise, 0.0, 0.0);
    for (&xyb) |p| for (p) |v| try testing.expectEqual(@as(f32, 0.25), v);
}
