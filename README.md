# zig-jxl

An attempt to implement a **reusable JPEG XL (ISO/IEC 18181-1) codec
library natively in Zig 0.16**. The project started as a minimal lossless
codec and that modular lossless path remains the priority core, but the
library has grown well past it. The codec layers are independently
consumable Zig packages, built from two bit-exact ports of libjxl v0.12.0
building blocks (the full ANS/prefix entropy stack and the MA-tree/
predictor stack) plus hand-written header, container, framing and pipeline
code; `jxltool` is a thin CLI front-end over the packages.

Current scope: the **modular lossless roundtrip path with encoder-side
transforms** (the full cjxl effort ladder `--effort 1..10` plus the
expert `--effort 11` behind `--allow-expert-options`: channel/global/
group palettes, the local RCT search, the Squeeze transform with `-R 1`,
the slower-tier cost-based heuristics — palette reverts, the
weighted-predictor mode search and wide property sets of kKitten/
kTortoise/kGlacier — and kTectonicPlate, libjxl v0.12.0's multi-attempt
expert tier: two palette probes pick one of the 24/20-attempt matrices,
every attempt a kGlacier-frame encode, the smallest codestream wins),
**progressive lossless codestreams** (multi-pass
modular frames, both directions), **TOC permutations** (`--group_order=1`,
both directions), **float samples** (PFM fp32/fp16 HDR input and output),
**embedded ICC profiles**, **animations** (multi-frame modular codestreams:
crops, reference frames, all blend modes, progressive frames included),
**reference patches** (`--patches`, spec §6.10.3, both domains incl. the
fp16 and lossy VarDCT subsets), **lossy VarDCT** (the DCT-8 XYB encode
subset and the **full pixel decoder** — every AC strategy, varblocks,
adaptive quantization, EPF, upsampling, noise; default cjxl lossy files
decode pixel-exactly to float noise), **progressive lossy** both
directions, and the **lossless JPEG transcode path** (JPEG → JXL →
byte-exact JPEG).

The architecture mirrors libjxl's module layout; the remaining features
have obvious extension points. See [docs/features.md](docs/features.md)
for the per-feature walkthrough (ported source files, exact codestream
shapes and restrictions).

## Layout

```
modules/     self-contained packages, one per layer (each has its README)
  bits/      PACKAGE jxl-bits: bit-level I/O (over the bitio package), field
             coders, fast math, hybrid uint (leaf, no codec deps)
  entropy/   PACKAGE jxl-entropy: ANS + prefix-code stack — histograms,
             clustering, context map, LZ77 (port of enc_ans/dec_ans/...)
  modular/   PACKAGE jxl-modular: MA trees, predictors, modular stream
             encode/decode, transforms RCT/Palette/Squeeze forward AND
             inverse (ports of enc_rct/enc_palette/enc_squeeze.cc and the
             enc_modular.cc selection heuristics)
  headers/   PACKAGE jxl-headers: codestream headers (SizeHeader,
             ImageMetadata, ColorEncoding, FrameHeader, TOC), container
             format, ICC profile codec (encode + decode), the Lehmer-coded
             permutation codec
  patches/   PACKAGE jxl-patches: reference patches — deserialization and
             the encoder-side repeated-fragment search + serialization
src/
  codec/     pixel buffers (int + float), modular frame encoder, frame
             decoder, animation encode/decode, roundtrip tests
  vardct/    JPEG-transcode VarDCT frames: quantizer params, RAW quant
             tables, block context map, coefficient orders, CfL, AC
             coefficient coding, frame encoder/decoder; epf/noise/lossy
             pipeline pieces
  jpeg/      JPEG stage 1 (parse/write, jbrd, Brotli wrapper) and
             jpeg-transcode/untranscode
  png.zig    PNG image I/O over the zig-png dependency (streaming decode/
             encode, full color-metadata passthrough)
  pnm.zig    PNM/PAM/PFM image I/O
  main.zig   `jxltool` CLI front-end
docs/        feature walkthroughs, CLI reference, validation notes and the
             lossless benchmark log (this directory)
devlog/      per-change engineering reports — one atomic file per logical
             change: what was done, why this form, alternatives rejected,
             measurements
```

## Build

```
zig build            # library + jxltool, instrumentation off by default
                     # (packages: jxl-bits, jxl-entropy, jxl-modular,
                     # jxl-headers, jxl-patches — each with its own
                     # `zig build test`; PNG I/O via the zig-png
                     # dependency, pinned in build.zig.zon)
zig build test       # 206 tests (see docs/validation.md)
zig build -Doptimize=ReleaseFast   # release build (the Debug default is
                     # ~5x slower at identical output)
zig build -Dinstrumentation=true   # compile the debug instrumentation
                     # family (--timing/--memtrace/--profile) in; a plain
                     # build is already the lean form — no clocks, no
                     # log files, no counting allocator, and the
                     # codestreams are byte-identical either way (see
                     # devlog/2026-12-28-instrumentation-default-off.md)
```

## Quick start

```
jxltool encode in.png out.jxl                # lossless PNG -> JXL
jxltool encode in.png out.jxl -e 10          # max-effort (smaller output)
jxltool decode out.jxl restored.png         # JXL -> PNG (color metadata
                                             # restored)
jxltool jpeg-transcode in.jpg out.jxl       # JPEG -> JXL, byte-exact back
```

The full CLI (all options, format notes and cjxl mappings) is in
[docs/cli.md](docs/cli.md).

## Lossless compression vs reference cjxl

Measured on a 7-image sample corpus (photographs + digital art, 8-bit
RGB/RGBA, total 23.5 MB) against **libjxl v0.12.0 `cjxl -d 0`**; every
`zig-jxl` file in the table decodes pixel-exactly (verified by
roundtripping back to the source pixels, and `djxl` decodes them
identically — full both-ways interop):

| encoder | settings | bytes (7 images) | vs `cjxl -d 0 -e 7` |
|---|---|---|---|
| cjxl | `-d 0 -e 7` (its lossless default) | 13,683,992 | reference |
| **zig-jxl** | **`-e 7` (default)** | **13,329,416** | **−2.6%** |
| zig-jxl | `-e 7 --nb-repeats 1` | 13,270,173 | −3.0% |
| cjxl | `-d 0 -e 9` | 13,311,401 | −2.7% |
| **zig-jxl** | **`-e 9`** | **see benchmarks** | **−4..−6% vs cjxl e9** |
| cjxl | `-d 0 -e 10` (max) | 12,692,076 | −7.2% |

Per-image numbers, timings and methodology: **[docs/lossless-benchmarks.md](docs/lossless-benchmarks.md)**.
One thing this port does differently from libjxl on purpose: every
frame's MA tree is trained with the full 14-predictor Variable set
(libjxl uses the 2-predictor Best set at efforts 3-9 and Zero for
squeeze; +2-7% measured here). Tree training now subsamples exactly
like libjxl (`nb_repeats`: 50% of pixels at the default effort, 65% at
efforts 9-10), which made the default lossless encode **1.65x faster**
on top of the earlier bit-exact 1.8x round, with **9-14% lower peak
RAM** on the training-heavy images and 30-40% less CPU; the full cost
is ~+1.2% file size, and `--nb-repeats 1` restores full-pixel training
(bit-identical to the previous behavior) for maximum ratio. A further
bit-identical resource round (keyed chunk-pipelined split-search fill,
in-place RLE, u24 dedup entries) took another **−17% encode CPU** and
−6% peak RAM on the largest-table images — see the keyed-fill round in
[docs/lossless-benchmarks.md](docs/lossless-benchmarks.md).

## What works (summary)

- Lossless modular encode + decode, gray/RGB ± alpha, 8/16-bit, up to any
  size; effort ladder `-e 1..11` (11 = the cjxl expert tier, behind
  `--allow-expert-options`); palettes, RCT search, Squeeze, patches.
- PNG input/output with full color-metadata passthrough (iCCP byte-exact,
  cICP/sRGB/cHRM/gAMA both directions); PNM/PAM/PFM I/O; streaming I/O.
- Progressive lossless, TOC permutations, animations, float samples
  (fp32/fp16), embedded ICC, LZ77/RLE entropy streams.
- JPEG transcode both directions (byte-exact reconstruction), CfL +
  custom coefficient orders.
- Lossy VarDCT: full pixel decode (varblocks, EPF, upsampling, noise,
  patches, progressive), DCT-8 XYB encode subset.
- Roundtrip-validated against libjxl v0.12.0 in both directions.

Detailed coverage and restrictions: **[docs/features.md](docs/features.md)**.

## Known limitations (summary)

- Lossy VarDCT encoding stays the DCT-8 XYB subset (no varblock search,
  constant quant field); chroma-subsampled lossy and splines are rejected
  on decode.
- No streaming encode API (whole-image buffers); animations are
  integer-samples modular only; float extra channels unsupported.
- PNG: APNG frames are not composed; LUT/A2B ICC profiles fall back to
  sRGB tagging (like libjxl); `--icc` overrides source color metadata.
- The lossy-palette machinery (`lossy_palette`, dithering) is not ported;
  modular streams are always lossless.
- 4-component (CMYK) JPEGs and non-standard subsampling grids are rejected
  (the same files libjxl v0.12.0 rejects).

Full detail: [docs/features.md](docs/features.md).

## Testing

`zig build test` runs 205 in-tree tests (roundtrips, ANS stress, JPEG
corpora, patches, floats, animations, progressive). External
cross-validation against `cjxl`/`djxl` covers the effort ladder, float
samples, progressive, ICC, animations, the JPEG transcode, the lossy
pipeline and interop in both directions — see
**[docs/validation.md](docs/validation.md)**.
