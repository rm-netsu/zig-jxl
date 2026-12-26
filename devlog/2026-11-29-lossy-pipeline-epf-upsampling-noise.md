# Round 12: the lossy VarDCT render-pipeline completion (vs. libjxl v0.12.0)

*§37-§39 of the original CHANGES.md. Landed 2026-11-29 in commit `d846a3c`
("implement epf, upsampling & noise").*

The three render-pipeline stages that only existed on libjxl's side of
the lossy path: the EPF edge-preserving filter, the VarDCT upsampling
and the noise synthesis. Before this round the port's lossy decoder
rejected every file with `epf_iters > 0` (i.e. every default cjxl
`--epf` file), every `--resampling`-encoded VarDCT frame and every
`kNoise` frame; its encoder could write none of the three.

## 37. EPF, the edge-preserving filter (encoder + decoder)

**New module** `src/vardct/epf.zig` (ports `epf.cc` + the three
`stage_epf.cc` stages):

- *Sigma* (`ComputeSigma`, DCT-8 subset): per 8x8 block from the
  ACMetadata raw quant field and EPF sharpness —
  `sigma_quant = epf_quant_mul / (quant_scale * qf * kInvSigmaNum)`,
  `sigma = min(-1e-4, sigma_quant * sharp_lut[sharp])`, stored
  inverted like libjxl's `state->sigma`. Pixels whose stored sigma is
  below `kMinSigma` pass through unfiltered. The port previously
  validated but discarded the sharpness field; it is now kept and fed
  into sigma (the encoder's `FillPlane(4)` default is unchanged —
  cjxl's own fast-tier value).
- *Passes* exactly in `dec_cache.cc`'s order (iters >= 3 -> pass 0,
  >= 1 -> pass 1, >= 2 -> pass 2): pass 0 is the 7x7 filter (12
  ring neighbors, each with a 5-term plus-SAD computed against the
  center's neighborhood), pass 1 the 5x5 filter (4 neighbors with
  plus-SADs), pass 2 the 3x3 filter (4 neighbors with single-pixel
  channel-scaled SADs); weights `max(0, 1 + sad * inv_sigma)` with the
  `sad_mul` border scaling (`1.65`/`0.9*1.65`/`6.5*1.65` and
  `bsm = sm * 2/3`) on block-boundary rows/columns, FMA accumulation
  order preserved.
- Whole-image processing with `Mirror` borders is equivalent to
  libjxl's per-group pipeline (the filter is translation-invariant and
  only mirrors at image edges; sigma is block-granular so libjxl's
  sigma-image padding is never observable).

The pipeline slot is the reference order (`PreparePipeline`):
gaborish -> **EPF** -> patches. The encoder side is header-only: the
loop-filter params (`--epf 0..3`) — EPF is a decoder-side stage, so
`encodeLossyFrame` just writes `epf_iters` (custom weights/sigma/sharp
remain rejected by `LoopFilter.read`, matching cjxl's default files).

**Restriction lifted**: `cjxl -d D -e 1 --epf 1|2|3` files (the DCT-8
subset) now decode; previously only `--epf 0` files were accepted.

## 38. VarDCT upsampling / `--resampling` for the lossy path (both directions)

**libjxl**: the frame is coded at `DivCeil(size, upsampling)`; after
gaborish/EPF/patches the render pipeline NLEE-upsamples the color
channels (`stage_upsampling.cc`) to the full grid.

**Port**: `FrameDim.initVarDctU` computes the coded grid; the decoder
reconstructs the XYB planes on the coded grid and `Upsampler.default`
(NLEE) produces the output planes. The key finding (validated by
dumping libjxl's stage inputs): the upsampler's taps mirror at the
**coded image bounds** — the render pipeline's
`GetMirroredY`/`ApplyXMirroring` overwrite the padded block data at the
borders before the upsampler reads it, so the padded IDCT values are
never observable (the first whole-image implementation that read them
failed exactly at the 3 rightmost/bottommost output rows+columns of
odd-size frames). The encoder (`encodeLossy`) box-downsamples the
input in linear space (`buildXybPlanesDownsampled`), runs the patch
search at the coded size (patches + resampling combine freely) and
writes `frame.upsampling`.

**Restriction lifted**: `cjxl -d D -e 1 --resampling 2|4|8` files
decode; the port's `-d` path gains `--resampling`.

## 39. Noise synthesis / `--photon-noise` (encoder + decoder)

**New module** `src/vardct/noise.zig` (ports `noise.h`/`dec_noise.cc`
bit format + RNG, `stage_noise.cc` stages, `enc_photon_noise.cc`):

- *LUT*: `DecodeNoise`/`EncodeNoise` — 8 values x 10-bit fixed point
  (1/1024), riding the DC global section right after the patch
  dictionary; the frame header carries the `kNoise` bit (previously
  rejected in `FrameHeader.read`, now only rejected for *modular*
  frames like libjxl's own encoder restriction).
- *Noise input*: `Random3Planes` — one `Xorshift128Plus` per 256x256
  output-space tile (seed `(1, 0, x0, y0)` — visible/nonvisible frame
  indexes of a single still — and the tile origin; with upsampling the
  coded group's output area is `upsampling^2` tiles), values in [1,2)
  from 23 random mantissa bits, the per-row RNG stream (whole 16-float
  batches + one tail batch). Two port bugs found against the dumps:
  the SplitMix64 seeding chain is **parallel per half**
  (`s0[i] = SM(s0[i-1])`, not the single-seed constructor's crossed
  chain), and the tiles are sub-rects of the whole plane (image
  stride, not tile stride) — the latter only visible on images wider
  than one 256-group.
- *Stages*: `ConvolveNoiseStage` (zero-sum `0.16 * ring - 3.84 *
  center`, 5x5, mirrored) and `AddNoiseStage` (LUT-interpolated
  strength over `(Y-X)/2`/`(Y+X)/2` clamped to [0,1]; red/green grain
  `127/128`-correlated through the third plane, added on the XYB
  planes with the DC-level `ytox`/`ytob` ratios).
- *Encoder*: `simulatePhotonNoise` (the `SimulatePhotonNoise` analytic
  sensor model: 35mm, 20% QE, `--photon-noise ISO` CLI) — the LUT and
  the `kNoise` flag in `encodeLossyFrame`.

The pipeline slot is after upsampling (before XYB->linear), matching
`PreparePipeline`'s noise stages.

**Restriction lifted**: `cjxl -d D --photon_noise_iso N` files decode.

**Validation** (`validation/xval_lossy_pipeline.sh`, 48/48; libjxl
v0.12.0 cjxl/djxl, linear PFM):

| Direction | Result |
| --- | --- |
| cjxl `-d 1 -e 1 --epf 1/2/3` x 4 images (incl. 99x77) -> port == djxl | max diff 3.5e-6 .. 1.4e-5 |
| cjxl `--resampling 2/4` x epf 0/2 x 3 images -> port == djxl | max diff 4.9e-6 .. 9.5e-6 |
| cjxl `--photon_noise_iso 100/3200` (+epf) x 3 images -> port == djxl | max diff 3.2e-6 .. 7.6e-6 |
| port `--epf 0..3` -> port == djxl; djxl outputs differ per level (EPF applied) | max diff 7.0e-6 |
| port `--resampling 2/4 --epf 2` (8/16-bit, odd) -> port == djxl | max diff 3.3e-6 .. 7.1e-6 |
| port `--photon-noise 100/6400` -> port == djxl | max diff 3.2e-6 |
| combined epf3+rs2+noise, 512x384 multi-group, port and cjxl -> port == djxl | max diff 3.5e-6 |
| patches+EPF (port and cjxl) -> port == djxl | max diff 6.8e-6 |
| regression: plain `-d 1` (no new features) -> port == djxl | unchanged |
| regression: `xval_lossy_patches.sh` 28/28, `xval_progressive.sh` 42/42, `xval_effort.sh` 105/105, `xval_patch_regression.sh` 82/82, `xval_regression.sh` 85/0, `xval_patches.sh` 43/43 | all pass |
| `zig build test` | 308 tests pass (was 292; +5 roundtrips: EPF 1..3 + header shape, resampling incl. odd, photon noise, combo; the epf/noise modules carry 11 unit tests of their own) |

**Remaining documented restrictions of the lossy path** (unchanged from
round 11 beyond the three lifted above): RGB input only, DCT-8 only
(varblocks, adaptive quantization and default-effort cjxl lossy files
still rejected), single pass, constant quant field, splines and
kDCFrame progressive DC rejected.

---

