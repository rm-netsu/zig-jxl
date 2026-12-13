# Testing and validation

How the codec is verified: in-tree unit/roundtrip tests, and external
cross-validation against libjxl v0.12.0 `cjxl`/`djxl` through the scripts
in `validation/`.

## In-tree tests

`zig build test` runs 204 tests (plus 26 + 22 + 65 + 24 + 11 in the
jxl-bits / jxl-entropy / jxl-modular / jxl-headers / jxl-patches
packages): unit tests per module plus image roundtrips (solid/gradient/
noise × 8/16-bit × gray/RGB/alpha × single/multi-group), float roundtrips
(fp32/fp16, HDR-valued, gray/RGB, multi-group, responsive), ANS stress
roundtrips (random token streams with 15–200 contexts under kFast
clustering), JPEG parse→write bit-exact roundtrips over a 20-file corpus,
and JPEG→JXL→JPEG transcode roundtrips (byte-exact) over the same corpus
plus multi-group/multi-DC-group/odd-size files, progressive roundtrips
(single/multi-group, noise, odd sizes, 16-bit, alpha, multi-DC-group;
progressive animations; bracket and TOC-permutation unit tests), patch
roundtrips (text-like RGB/gray/alpha/16-bit, responsive+progressive
combinations, codestream-shape checks: a `kReferenceOnly` slot-3
pre-transform frame + a last `kPatches` regular frame, no-patch
single-frame negative case, patch effectiveness), **fp16 patch tests**
(RGB/gray roundtrips, default-effort ladder, progressive+responsive,
codestream shape, effectiveness, the hostile unrepresentable-difference
failure, the fp32 search skip) and **lossy VarDCT tests** (gradient
quality, patch roundtrip exactness — glyph pixels survive within a few
LSBs, codestream shape, patch effectiveness, gray/alpha/distance
rejections, distance monotonicity, linear float output), the
**render-pipeline round** (EPF 1..3 roundtrips + header shape + pixel
change, VarDCT resampling roundtrips incl. odd sizes, photon-noise
roundtrip with the kNoise flag and grain variance, EPF+resampling+
noise combos; the epf.zig/noise.zig unit tests: sigma formula,
passthrough below kMinSigma, edge preservation vs sub-LSB smoothing,
LUT bit roundtrip, photon model shape, xorshift128+ seeding vector,
noise input determinism, zero-sum convolve, addNoise) and the
**progressive-lossy round** (the kDCFrame+kUseDcFrame codestream shape,
the `-p` 3-pass and qprogressive 2-pass header fields, progressive-DC
and multi-pass roundtrips vs the single-pass encode — bit-exact for
the AC split, ≤ 3 LSB with the DC frame — and the
`splitAcCoefficients` split+accumulate unit test over both modes).

## External cross-validation (libjxl cjxl/djxl)

External validation (libjxl `cjxl`/`djxl`, see `validation/`): the
effort ladder and encoder TOC permutations are covered by
`xval_effort.sh` (efforts 1-10 in both directions, permutation parity with
cjxl over many geometries, the transcode corpus with `--group-order`);
encoder outputs decode pixel-exactly in `djxl` — stills (options matrix),
float samples value-exactly (fp32/fp16, multi-group, odd sizes, resampling;
`xval_float.sh`), progressive codestreams (stills, floats, animations;
`xval_progressive.sh`), ICC, animations and the JPEG transcode (byte-exact JPEG
reconstruction both directions), the lossy VarDCT render-pipeline
round (`xval_lossy_pipeline.sh`: `--epf 0..3`, `--resampling 2|4`,
`--photon_noise_iso 100..6400` and combinations, both directions on
four geometries incl. 99x77 and 512x384 multi-group — 48/48 checks,
max diff <= 1e-5 on linear PFM), the lossy VarDCT patch round
(`xval_lossy_patches.sh`: port `-d` files decode to within 1.6e-5 of
djxl on linear PFM, patches shrink text-like images 76-91%, the
DCT-8-only cjxl subset decodes, default cjxl lossy rejected), and the
**progressive-lossy round** (`xval_progressive_lossy.sh`, 85 checks:
cjxl `-d 0.5..3 -p` / `--progressive_dc 1|2` / `--qprogressive_ac` /
`--progressive_ac` x photo/edges/odd/16-bit/2200x1600-multi-DC-group,
with `--epf`/`--resampling`/`--photon_noise_iso`/`--patches`/effort
combos, all decoded == djxl to float noise; port `-d D -p` /
`--progressive-dc` / `--progressive-ac` / `--qprogressive-ac` files
(36 shapes incl. extreme distances and the patches combo) all accepted
by djxl and decoding identically in both decoders; plain `-d`
regressions both directions);
decoder inputs cover the full cjxl `-d 0` matrix — efforts 1–9 with
transforms and LZ77 enabled for integer samples, progressive (`-p`)
files at efforts 1–9 and `--group_order=1` center-first TOC
permutations, efforts 3–9 (default and `-R 1`) for PFM input (cjxl
0.12.0 itself fails to encode PFM at efforts 1–2: its fixed low-effort
trees do not support 32-bit float patterns).

## Lossless compression benchmarks

The lossless (modular-path) compression ratio of the encoder is tracked
against reference `cjxl` on a fixed sample corpus — see
[docs/lossless-benchmarks.md](lossless-benchmarks.md) for the current
table (effort ladder, squeeze variant, per-image numbers and the
losslessness check methodology).
