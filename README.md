# zig-jxl

A minimal **lossless JPEG XL (ISO/IEC 18181-1) codec in Zig 0.16**, built from
two bit-exact ports of libjxl v0.12.0 building blocks (the full ANS/prefix
entropy stack and the MA-tree/predictor stack) plus hand-written header,
container, framing and pipeline code.

Scope: the **modular lossless roundtrip path with encoder-side transforms**
(the full cjxl effort ladder `--effort 1..10`: channel/global/group palettes,
the local RCT search, the Squeeze transform with `-R 1`, and the slower-tier
cost-based heuristics — palette reverts, the weighted-predictor mode search
and wide property sets of kKitten/kTortoise/kGlacier), **progressive
lossless codestreams** (multi-pass modular frames, both directions — the
cjxl `-p` shape), **TOC permutations** (`--group_order=1`, both directions),
**float samples** (PFM fp32/fp16 HDR input and output), **embedded ICC
profiles**, **animations** (multi-frame modular codestreams: crops,
reference frames, all blend modes, progressive frames included), and
**reference patches** (`--patches`, spec §6.10.3: repeated fragments coded
once in a `kReferenceOnly` frame saved into slot 3 before the color
transform and blended back at their occurrences, encoder and decoder,
stills — integer samples and **binary16 float** (`--float16`, the
libjxl-API shape cjxl's CLI cannot write), animations for integer
samples — the cjxl `--patches=0|1` feature), **lossy VarDCT with
patches** (`-d D`, the XYB patch subset: patch search on the opsin
image, reference frame, gaborish, DCT-8, adaptive DC smoothing —
encoder and pixel decoder, djxl-validated to float noise), the
**remaining lossy render-pipeline stages** — the **EPF edge-preserving
filter** (`--epf 0..3`, both directions), **VarDCT upsampling**
(`--resampling 2|4|8` with `-d`, both directions) and **noise
synthesis** (`--photon-noise ISO`, the cjxl `--photon_noise_iso`
model, both directions: the per-frame LUT, the xorshift128+ per-tile
noise input, the convolve/add stages), plus LZ77/RLE
in the entropy streams, and
the **lossless JPEG transcode path (VarDCT)**, and **the full VarDCT pixel
decoder** (round 13): every AC strategy / varblock size (all 27
strategies, DCTs up to 256x256 and the IDENTITY / 2X2 / 4X4 / 4X8 /
8X4 / AFV arrangements), the full 17-table DequantMatrices with all
QuantEncoding modes, all 13 coefficient-order buckets, multi-set AC
histograms (streaming-API files), the DC extra-precision scaling,
global-tree-less frames and the all-default frame header —
**default-effort cjxl lossy files decode** (varblocks + adaptive
quantization + EPF + patches + noise + upsampling), pixel-exact to
float noise against djxl, **progressive lossy VarDCT both directions**
(`cjxl -d D -p` / `--progressive_dc` / `--qprogressive_ac` /
`--progressive_ac`: kDCFrame DC frames incl. the 2-level pyramid,
kUseDcFrame main frames and multi-pass AC — every `cjxl -d D -p` file
decodes, and the encoder writes the same shapes). The architecture
mirrors libjxl's module layout so the remaining features have obvious extension
points.

## Layout

```
modules/     self-contained packages, one per layer (each has its README)
  bits/      PACKAGE jxl-bits: bit-level I/O (over the bitio package), field
             coders, fast math, hybrid uint (leaf, no codec deps; see its
             README)
  entropy/   PACKAGE jxl-entropy: ANS + prefix-code stack: histograms,
             clustering, context map, LZ77 — port of
             enc_ans/dec_ans/dec_huffman/... (deps: jxl-bits; see its README)
  modular/   PACKAGE jxl-modular: MA trees, predictors, modular stream
             encode/decode, transforms: RCT/Palette/Squeeze forward AND
             inverse (enc_transforms.zig ports enc_rct/enc_palette/
             enc_squeeze.cc and the enc_modular transform-selection
             heuristics; see its README)
  headers/   PACKAGE jxl-headers: codestream headers — SizeHeader,
             ImageMetadata (incl. animation), ColorEncoding, FrameHeader
             (incl. YCbCrChromaSubsampling, blending info, animation
             frames, LoopFilter), TOC (incl. section permutations),
             container format, ICC profile codec (decode + encode:
             predictICC/writeICC) and the Lehmer-coded permutation codec
             shared with the TOC and VarDCT (deps: jxl-bits + jxl-entropy
             + brotli; see its README)
  patches/   PACKAGE jxl-patches: reference patches (spec §6.10.3) —
             PatchDictionary deserialization and the encoder-side repeated-
             fragment search + serialization (deps: jxl-bits + jxl-entropy
             + jxl-modular + jxl-headers; see its README)
src/
  tests_icc.zig    ICC integration tests (validated against libjxl-produced
             profiles, jpeg/vardct/codec roundtrips)
  tests_patches.zig  patch integration tests (integer + fp16 roundtrips
             through the codec/animation layers, libjxl-validated)
  vardct/    JPEG-transcode VarDCT frames: quantizer params, RAW quant tables,
             block context map, coefficient orders (decode of custom
             Lehmer-coded orders + the encoder-side ComputeCoeffOrder
             heuristic and serialization), chroma-from-luma (decode-side
             restore + the encoder-side FindCorrelation search and QCR
             subtraction, `force_cfl_jpeg_recompression`),
             AC coefficient coding, frame encoder/decoder (ports of
             quant_weights, ac_context, coeff_order, enc_entropy_coder/
             dec_group, enc_frame/dec_frame JPEG paths);
             epf.zig (the EPF loop filter: ComputeSigma + the three
             passes of stage_epf.cc, whole-image with mirrored
             borders), noise.zig (film-grain noise: the LUT bit
             format, the xorshift128+ noise input of dec_noise.cc,
             the convolve/add stages and SimulatePhotonNoise);
             lossy.zig (the general lossy VarDCT subset: XYB patch
             frames end-to-end), opsin.zig (XYB <-> linear sRGB +
             the sRGB EOTF), transform_lossy.zig (scaled DCT-8,
             gaborish pair, quant bias, Libshroom quant weights with
             libjxl's FastPowf)
  codec/     pixel buffers (int + float), modular frame encoder, frame
             decoder, animation encode/decode (frame loop, reference slots,
             blending.cc math), roundtrip tests
  jpeg/      JPEG stage 1: JPEGData, bitstream parser, writer, jbrd
             (bit-exact JPEGData::VisitFields port), brotli wrapper (real
             Brotli compression via zig-brotli at cjxl's default effort 9;
             stored meta-blocks kept as the quality-0 fallback), transcode
  pnm.zig    PNM/PAM image I/O (P5/P6 8/16-bit, P7 for alpha) and PFM
             float I/O (PF/Pf 32-bit IEEE-754, either endianness)
  png.zig    PNG image I/O over the zig-png dependency: streaming decode
             into the pixel buffer (1..16-bit gray/RGB ± alpha, palettes,
             tRNS, Adam7; iCCP/cICP/sRGB/cHRM/gAMA color metadata) and
             streaming encode out of it (adaptive filtering; sRGB/iCCP/
             cICP/cHRM+gAMA tagging from the codestream)
  main.zig   `jxltool` CLI front-end
```

## Build

```
zig build            # library + jxltool (packages: jxl-bits, jxl-entropy,
                     # jxl-modular, jxl-headers, jxl-patches — each with
                     # its own `zig build test`; PNG I/O via the zig-png
                     # dependency, pinned in build.zig.zon)
zig build test       # 204 tests: codec, roundtrips,
                     # ICC codec, animations, ANS stress, JPEG parse/write,
                     # JPEG transcode (incl. CfL + coeff-order variants,
                     # Lehmer/ order roundtrips), float samples (PFM IO,
                     # fp32/fp16 encode/decode, custom-float conversions),
                     # patches (integer + fp16), PNG I/O (format matrix,
                     # metadata passthrough, full png->jxl->png equality)
zig build -Doptimize=ReleaseSafe
```

## CLI

```
jxltool encode <input.pnm|input.png> <output.jxl> [--group-size-shift 0..3]
                  [--responsive 0|1] [--progressive|-p] [--colorspace -1..41]
                  [--palette-colors N] [--channel-colors-global-pct F]
                  [--channel-colors-group-pct F] [--icc <file.icc>]
                  [--resampling 1|2|4|8] [--effort 1..10] [--group-order 0|1]
                  [--patches -1|0|1]   # reference patches (cjxl --patches)
                  [-d/--distance D]    # lossy VarDCT (RGB input, D > 0);
                                       # patches default on at effort >= 7
                  [--epf 0..3]         # lossy loop filter (cjxl --epf;
                                       # a decoder-side-only stage)
                  [--photon-noise ISO] # film-grain noise (cjxl
                                       # --photon_noise_iso) for -d
                  [-p/--progressive]   # with -d: cjxl -p lossy = DC frame
                                       # + 3-pass AC
                  [--progressive-dc 0|1]  # cjxl --progressive_dc (DC frame)
                  [--progressive-ac]   # cjxl --progressive_ac (3-pass AC)
                  [--qprogressive-ac]  # cjxl --qprogressive_ac (2-pass AC)
jxltool encode <input.pfm> <output.jxl> [--float16] [encode options]
jxltool decode <input.jxl> <output.pnm|output.png> [--dump-icc <file.icc>]
                                        [--linear] # --linear: PFM output
                                        # (lossy frames decode to linear-
                                        # sRGB floats); a .png output name
                                        # streams a PNG tagged with the
                                        # codestream's color declaration
jxltool decode-anim <input.jxl> <out_prefix>      # JXL -> per-frame PAMs
jxltool encode-anim <out.jxl> <f1.pnm|f1.png> [f2.png ...] [--duration-ms N]
                  [--loops N] [--group-size-shift N] [--responsive 0|1]
                  [--progressive|-p] [--effort 1..10] [--group-order 0|1]
                  [--patches -1|0|1]
jxltool jpeg-roundtrip <input.jpg> <output.jpg>     # parse -> write, verify
jxltool jpeg-transcode <input.jpg> <output.jxl>     # JPEG -> JXL (VarDCT)
                  [--brotli-effort 0..11] [--no-cfl] [--no-coeff-reorder]
                  [--group-order 0|1]
jxltool jpeg-untranscode <input.jxl> <output.jpg>   # JXL -> original JPEG
```

PNM images are read/written as P5 (gray), P6 (RGB), 8 or 16 bits per sample;
alpha is carried via P7 (PAM) with `TUPLTYPE GRAYSCALE_ALPHA` / `RGB_ALPHA`.

**PNG images** (the zig-png dependency) read as gray/RGB ± alpha at
1..16 bits — packed-scanline decode keeps 16-bit samples exact, 1/2/4-bit
gray scales to 8-bit, indexed images expand through PLTE/tRNS,
truecolor/grayscale tRNS becomes a binary alpha channel and Adam7 rows
scatter by pass geometry — and write back at 8/16 bits with adaptive
filtering. **Color metadata rides along in both directions** in PNG
priority order (cICP > iCCP > sRGB > cHRM/gAMA): iCCP profiles pass
byte-exactly through the codestream's ICC stream, cICP/sRGB/cHRM/gAMA map
onto the JXL ColorEncoding enums (and custom white-point/primaries/gamma
fields for anything non-standard) and back onto sRGB/iCCP/cICP/cHRM+gAMA
chunks, so a tagged PNG roundtrips with its color declaration intact (the
`--icc` option still overrides everything; unmappable declarations warn
and fall back to sRGB). PNG input streams scanline-by-scanline (the
source file never sits whole in RAM) and `.png` output streams rows into
the destination — float samples to `.png` are refused with a hint to use
`.pfm`.

**PFM images (PF/Pf)** carry 32-bit float samples (HDR, values outside
[0,1] and negative included): they encode as float-sample codestreams
(fp32 by default, `--float16` as binary16 patterns — the encoder refuses
values not exactly representable in the target format) and decode back to
PFM with values bit-identical to `djxl`'s PFM output.

`--resampling 2|4|8`
downsamples at encode time (box filter in float space for PFM) and the
decoder applies the NLEE upsampler.

`--group-size-shift` selects the modular group size (128 << shift).

`--effort 1..10` mirrors cjxl `-e` (7 = the default kSquirrel heuristics):
efforts 8-10 are the slower libjxl tiers (kKitten/kTortoise/kGlacier) with
cost-based palette reverts (`maybe_do_transform`), wider tree-training
property sets, more RCT candidates (9/19), the weighted-predictor mode
search (`EstimateWPCost`, per-stream WP headers) and the matching entropy
parameters (kBest clustering, kLZ77/kOptimal); efforts 1-6 are the faster
tiers (fixed trees at 1-3, the global YCoCg at 1-4, tightened property
sets).

`--group-order 1` writes the TOC with the center-first section
permutation (cjxl `--group_order=1`): the Lehmer-coded permutation over the
kPermutationContexts histograms, sections emitted in physical order — the
written permutation values are identical to cjxl's for the same geometry
(checked over many layouts, incl. 2-pass progressive frames).

`--responsive 1` enables the Squeeze transform (cjxl `-R 1`),
`--progressive` / `-p` writes a 2-pass progressive codestream (cjxl `-p`'s
lossless qprogressive shape: Squeeze residuals split across passes by
their downsampling bracket) and the decoder accepts any multi-pass
modular frame, including cjxl `-p` animations. `--colorspace`
selects a fixed RCT or the per-group RCT search (-1, the default), and the
palette options mirror cjxl's `--modular_palette_colors` /
`--modular_channel_colors_global_percent` /
`--modular_channel_colors_group_percent`.

## What works

- Full codestream headers (SizeHeader, ImageMetadata, ColorEncoding incl. ICC
  flag parsing, FrameHeader modular subset, TOC incl. permutations) and the
  ISO/IEC 18181-2
  container (raw codestream output; container-aware input).
- **Progressive lossless (multi-pass modular frames, both directions)**:
  decoding of every `cjxl -d 0 -p` codestream — the pass/downsample
  brackets (`GetDownsamplingBracket`), per-pass AC group sections
  (`AcGroupIndex(pass, group)` + `ModularStreamId::ModularAC(group,
  pass)`), DC-group coarse channels, single-group layouts with empty pass
  sections — and the encoder-side `--progressive`/`-p` (the qprogressive
  2-pass (2,0) header + bracket-partitioned squeeze residuals), for
  stills, PFM floats and animations. Cross-validated pixel-exactly
  against `djxl` in both directions.
- **TOC permutations (both directions)**: decoding of `cjxl
  --group_order=1` center-first files — the Lehmer-coded section
  permutation with its kPermutationContexts ANS histograms and the
  physical-vs-logical section mapping (`ReadToc`/`ReadGroupOffsets`
  semantics) for modular and VarDCT-transcode frames alike — and the
  encoder-side `--group-order 1` (`PermuteGroups`: the center-first
  Chebyshev-distance/angle group order with the exact `std::remainder`
  tie-to-even semantics, written via `WriteTocPermutation`), for stills,
  floats, animations, progressive 2-pass frames and the JPEG transcode;
  the emitted permutation arrays are identical to cjxl's on the same
  geometry (validated across aspect ratios, group sizes and multi-pass
  layouts).
- Modular frames: global tree + per-group trees, all 15 MA-tree predictors,
  trainable trees (collect → TreeSamples → computeBestTree), ANS histograms
  with kFast clustering, per-cluster hybrid-uint configs, prefix (Huffman)
  codes.
- **Modular transforms (decode)**: RCT (all 42 custom types plus the
  permutation-only forms), Palette (incl. negative-index delta palettes, the
  small/large cube lookups and predictor-coded deltas) and Squeeze (the
  default scheme as well as explicit squeeze lists; `InvHSqueeze`/
  `InvVSqueeze` with `SmoothTendency`). Global-stream transforms are recorded
  even when the global stream itself decodes no channels and are undone after
  all groups are decoded (mirroring libjxl's `image.transform` lifetime);
  group-stream transforms are undone right after the group.
- **LZ77 in entropy streams (decode)**: the full
  `ReadHybridUintClusteredInlined<uses_lz77>` port — 64k circular window,
  width-derived special distances, the length uint-config, wrapped-length
  corruption guards — behind the same `ANSSymbolReader` the tree/AC paths
  use, so modular streams, trees and VarDCT AC histograms all accept
  LZ77-enabled streams.
- **Encoder-side transforms** (ports of `enc_rct.cc`, `enc_palette.cc`,
  `enc_squeeze.cc` and the `enc_modular.cc` selection heuristics at the
  cjxl-default `kSquirrel` effort): global + per-group channel palettes and
  the all-channel palette with the implicit-cube extension and luma
  ordering, the lossless local RCT search (EstimateCost over the 7
  squirrel candidates), and the default Squeeze scheme with the libjxl
  shift-cap truncation — `-R 1` streams, including multi-group frames
  where high-shift squeeze channels travel in the modular **DC group**
  streams.
- Encode: PNM → JXL, with `kRLE` LZ77 in the entropy streams (the cjxl
  default at `SpeedTier::kSquirrel`); the output is decoded pixel-exactly by
  libjxl (`djxl`), with the per-stream LZ77 distance multipliers
  (`HistogramParams::image_widths`) matching the decoder's
  special-distance table.
- **ICC profiles** (encode + decode): `--icc` embeds a raw profile into the
  codestream headers through the full `enc_icc_codec.cc` port
  (predictICC + writeICC); `--dump-icc` extracts it back byte-exactly;
  djxl decodes the port's files with a byte-identical `iCCP` chunk. The
  JPEG transcode path carries ICC JPEGs through the headers (real
  `want_icc`) instead of forcing sRGB, restores APP2 chunks on
  untranscode, and handles cjxl's `brob` metadata boxes.
- **Animations** (encode + decode): multi-frame modular codestreams - the
  cjxl `-d 0` GIF/APNG shape. Decode walks the frame loop with reference
  slots 0-3, crop placement (`PackSigned` origins), and the complete
  `blending.cc` math (kReplace/kAdd/kBlend/kAlphaWeightedAdd/kMul,
  premultiplied and clamped variants, padding rows from the reference);
  frames snapshot the canvas (duration-0 frames stay invisible). Encode
  writes coalesced full-frame animations with per-frame durations,
  `save_as_reference` and loops. Cross-validated against djxl APNG output:
  pixel- and duration-exact both directions, including cjxl files with
  cropped/blended frames.
- Decode: JXL → PNM; validated pixel-exact against `cjxl` output for the
  full default-settings lossless matrix: efforts 1–9, default and `-R 1`
  (squeeze) settings, fixed-tree and local-tree streams, single- and
  multi-group modular frames, transform-bearing streams
  (palette/squeeze/RCT — global and per-group, including multi-group
  squeeze frames whose high-shift channels are carried in the modular DC
  group streams and whose group rects must be shift-scaled), 8/16-bit,
  gray/RGB, alpha.
- 8/16-bit, gray/RGB, optional alpha, multi-group frames up to any size.
- **PNG I/O (encode + decode)** over the zig-png dependency: `jxltool
  encode in.png out.jxl` streams the source scanline by scanline (16-bit
  stays 16-bit; 1/2/4-bit gray, palettes + tRNS and Adam7 interlacing all
  decode; a `.png` output name streams the decoded image out with adaptive
  filtering). **Color metadata passes through in both directions** —
  iCCP profiles byte-exactly through the codestream ICC stream, and
  cICP/sRGB/gAMA/cHRM onto the JXL ColorEncoding enums (P3/2020 primaries,
  PQ/HLG/BT.709/linear transfers, exact custom gamma + custom white
  points/primaries) and back onto the matching PNG chunks — so tagged
  PNGs roundtrip with their color declaration intact. Cross-validated
  against PIL as an independent oracle (pixel-exact roundtrips for the
  full format matrix, chunk-level iCCP/cICP/gAMA/cHRM checks).
- The lossless-path **resource profile**: PNG input/output stream (neither
  the source nor the destination file is ever resident whole), the PNM/
  PFM paths release their file copy right after the pixel decode, the
  per-stream token arrays are viewed in place during entropy coding (no
  duplicate of the largest live allocation), and the encoder-side patch
  search frees every discarded candidate's positions (a per-occurrence
  leak on text-like images before) — measured on a 12MP corpus: −27%
  encode peak RSS at identical (byte-exact) output.
- JPEG stage 1: full `ReadJpeg` (baseline + progressive, restart markers,
  APP/COM/ICC/Exif handling) and `WriteJpeg` bit-exact roundtrips; `jbrd`
  serialization bit-exact against libjxl, wrapped in a real Brotli stream via
  zig-brotli: the writer compresses at `brotli_effort` quality (cjxl default
  9) like libjxl's `EncodeJPEGData`, and the reader decodes any valid Brotli
  stream, so cjxl/libjxl-produced `jbrd` boxes are accepted (raw
  stored-meta-block streams remain supported as the quality-0 shape).
- **JPEG transcode (VarDCT, stage 2)**: JPEG → JXL → JPEG lossless recompression
  through the standard kVarDCT codestream — DCT coefficients in
  per-channel/subsampled AC group sections, DC in modular VarDCTDC streams,
  RAW quant tables riding a modular stream in AC global, JPEG-tuned block
  context map, zig-zag coefficient orders, `kSkipAdaptiveDCSmoothing`. The
  container carries `jbrd` so `djxl` reconstructs the original JPEG bytes
  **byte-for-byte** — cross-validated with libjxl v0.12.0 `djxl` on a 38-file
  corpus (444/422/420, gray, baseline/progressive, restart markers, Exif/ICC,
  two-DQT, 1x1 up to 2100px wide/multi-DC-group frames): 38/38 byte-exact
  reconstructions and pixel decoding by libjxl of every file. Gray, YCbCr and
  Adobe-RGB (kNone) color transforms are supported. In the reverse direction,
  cjxl-produced transcoded files (efforts 1–9) reconstruct byte-exactly via
  `jpeg-untranscode` (25/25 sweep; 19/20 of the default corpus — the one
  remaining file has an ICC profile that cjxl 0.11.2 itself rejects).
- **Encoder-side chroma-from-luma for JPEG recompression** (libjxl
  `force_cfl_jpeg_recompression`, cjxl default on): the 444 3-component path
  runs the `FindCorrelation` search (d_num_zeros interval voting,
  `FindAvgIndexOfSumMaximum`, kZeroBias zero-threshold) per 8x8-block tile,
  subtracts the fixed-point `cfl_factor` from the chroma AC coefficients
  (QCR = QChroma − cfl_factor(Y)) and carries the maps in the ACMetadata
  modular streams — exactly the codestream shape cjxl writes at its default
  effort; the decoder has restored CfL since the earlier rounds.
- **Encoder-side custom coefficient orders** (libjxl `ComputeUsedOrders`/
  `ComputeCoeffOrder` at kSquirrel): per-position zero statistics over the
  50% fixed-seed xorshift128+ block sample (including libjxl's shared
  `ac_offset` bookkeeping), count-quantized stable ordering, and the
  Lehmer-coded permutation serialization (Fenwick-tree `ComputeLehmerCode`,
  trailing-zero trimming, kPermutationContexts histograms with default
  HistogramParams) — `used_orders = 1` files like cjxl's, falling back to
  natural zig-zag for images below 40x40 pixels (both dimensions) or when
  the learned order equals the natural one.
- **Float samples** (PFM fp32/fp16, the `cjxl -d 0` PFM path, both
  directions): `readFloat`/`writeFloat` PFM I/O (either endianness, output
  byte-identical to djxl's), `encodeFloat` converts samples to the
  custom-float bit patterns (`float_to_int`; fp32 default, fp16 with
  `--float16`, refusing not-exactly-representable values), with libjxl's
  transform guards (fp32 patterns get no RCT/no palette — `max_bitdepth +
  1 > 32` forces colorspace 0; fp16 patterns keep the full default
  pipeline) and `--resampling` box-downsampling in float space; decode
  applies `int_to_float` and the NLEE upsampler for upsampled frames and
  returns raw f32 values (`DecodedImage`: `.int` or `.float`). Cross-
  validated value-exactly against `djxl` in both directions (fp32, fp16,
  multi-group, odd sizes, resampling 2/4; cjxl efforts 3–9 x default/`-R 1`)
  — and the port encodes PFM inputs where `cjxl` 0.12.0 itself fails at
  efforts 1–2 (its fixed low-effort trees do not support 32-bit float
  patterns).

## Known limitations

- PNG specifics: iCCP passthrough covers RGB matrix/TRC ICC v2/v4 profiles
  (chroma's validation domain — LUT/A2B pipelines cannot ride a PNG `iCCP`
  chunk and fall back to the sRGB tag with a warning, exactly like
  zig-png/libjxl writing to PNG); APNG frames are not composed (the
  animation paths stay PNM/PAM-shaped); float output to `.png` is refused
  (PNG cannot carry it — use `.pfm`); an explicit `--icc` overrides the
  source PNG's own color metadata.
- The encoder's transform heuristics cover the full cjxl effort ladder
  (`--effort 1..10`, see above) including the slower-tier cost-based
  reverts; the remaining gap is the lossy-palette machinery
  (`lossy_palette`, dithering, frequent deltas) — modular streams are
  always lossless — and `nb_repeats` subsampling (the port's tree training
  always samples every pixel, which is slower but never worse).
- No streaming API; whole-image buffers only.
- Float samples: fp32 and fp16 only (no other custom float bit widths);
  no float extra channels (a float alpha would need a float surface next
  to the PFM-style output); animations are integer-only.
- Animation restrictions: modular frames with color_transform none,
  upsampling 1, no loop filter, at most one alpha extra
  channel (multi-pass progressive animation frames ARE supported, both
  directions); VarDCT/lossy animations (incl. their DC frames) and
  preview images are rejected (cjxl lossy GIF output uses VarDCT XYB).
- **Progressive lossy VarDCT is implemented both directions** (CHANGES.md
  §47-51): decoding of every `cjxl -d D -p` / `--progressive_dc 1|2` /
  `--qprogressive_ac` / `--progressive_ac` file — kDCFrame DC frames
  (the modular innermost shape and the VarDCT frames of the 2-level
  pyramid, any group size, the 3-pass squeeze shape cjxl's `-p` writes
  into the DC frame itself), kUseDcFrame main frames (DC from the
  decoded DC frame, quant_dc zero-filled, no adaptive DC smoothing) and
  multi-pass AC (per-pass orders/histograms, the shift-accumulate
  reassembly of both split modes) — plus the encoder side: `-d D -p`
  writes the cjxl `-p` shape (DC frame + 3-pass AC), `--progressive-dc
  1` / `--progressive-ac` / `--qprogressive-ac` the individual pieces
  (the DC frame carries the quantized DC ints with the F16-roundtripped
  steps as its DequantDC, so progressive DC costs no DC accuracy;
  measured ≤ 1 LSB vs the single-pass encode). The encoder's DC frame
  is level-1 only (`--progressive_dc 2` files decode but are not
  written). Lossless progressive keeps its 2-pass modular shape (the
  decoder accepts any pass count in both domains).
- Reference patches (spec §6.10.3) are implemented end-to-end for both
  domains (encoder `--patches -1|0|1`, decoder, animations for the
  modular path; see CHANGES.md §34-36): repeated fragments are coded
  once in a `kReferenceOnly` frame saved into slot 3 before the color
  transform and blended back with kAdd. Integer samples of any bit
  depth <= 16 **and fp16 float samples** (byte-compatible with libjxl
  in both directions; hostile fp16 inputs fail the encode exactly like
  libjxl) on the modular side, and the **lossy VarDCT path** (`-d D`:
  the search runs on the raw XYB opsin image with the is_xyb=true
  weights, the reference frame is a modular XYB frame quantized onto
  the distance-scaled enc_factors grid, and the subtraction happens in
  float before gaborish — the libjxl `LossyFrameHeuristics` flow).
  Restrictions: fp32 excluded from the search (32 > 16), no recursive
  patch dictionaries (the search also runs at `--resampling`'s coded
  size, so patches combine freely with the VarDCT upsampling).
- **The lossy render-pipeline completion** (both directions,
  djxl-validated to float noise):
  - **EPF** (`--epf 0..3`): the decoder-side edge-preserving filter of
    `stage_epf.cc` — sigma from the ACMetadata quant field and EPF
    sharpness (`ComputeSigma`), the three passes (iters >= 3 -> the
    7x7 pass 0, >= 1 -> pass 1, >= 2 -> pass 2) with the sad_mul
    border scaling and the kMinSigma passthrough; the encoder writes
    the loop-filter fields.
  - **VarDCT upsampling** (`--resampling 2|4|8` with `-d`): the frame
    codes the box-downsampled image at `DivCeil(size, factor)` and the
    decoder NLEE-upsamples the XYB planes with mirrored taps at the
    coded image bounds; `cjxl --resampling` files decode identically.
  - **Noise synthesis** (`--photon-noise ISO`, the `SimulatePhotonNoise`
    model of cjxl `--photon_noise_iso`): the per-frame 8-entry LUT
    rides the DC global section; the decoder generates the
    xorshift128+ noise input per 256x256 output-space tile (seeded
    `(1, 0, x0, y0)`), runs the zero-sum convolve stage and adds the
    correlated red/green grain on the XYB planes with the DC-level
    chroma-from-luma ratios. `cjxl --photon_noise_iso` files decode
    bit-for-noise identically to djxl.
- **The decoder of the full VarDCT pixel path** (round 13): every AC
  strategy — plain DCTs up to 256x256 and the special IDENTITY /
  DCT2X2 / DCT4X4 / DCT4X8 / DCT8X4 / AFV0-3 block arrangements — with
  the matching per-strategy natural/custom coefficient orders (all 13
  order buckets), the full 17-table `DequantMatrices` (library,
  custom DCT-band, DCT2/4/4X8/AFV and RAW encodings), multi-set AC
  histograms with per-group selectors (streaming-API files), the
  DC-group `extra_precision` scaling, frames without a global MA tree
  (per-stream local trees) and the all-default frame header.
  **Default cjxl lossy files decode** (`cjxl -d D` at any effort,
  varblocks + adaptive quantization + EPF + patches + noise +
  upsampling combined), validated pixel-exact to float noise against
  djxl (`validation/xval_varblocks.sh`, 56 checks: distances
  0.5..5 x 7 images incl. 16-bit/gray/odd/multi-group, the effort
  ladder e1..e10, EPF 0..3, resampling+photon-noise combos, lossy
  patches, and two streaming-API multi-histogram files produced with
  `validation/make_streaming.c`).
- Lossy VarDCT **encoding** (`-d D`) remains the DCT-8 XYB subset: RGB
  input only (no gray/alpha), constant quant field
  (libjxl's `q = 0.79/d` branch — files are valid and
  djxl-decodable, just larger than cjxl's Butteraugli-driven output;
  the varblock search of `enc_ac_strategy.cc` is the not-ported
  piece). The in-loop filters are complete: gaborish, **EPF**
  (`--epf 0..3`) and **noise** (`--photon-noise`) work in both
  directions, and the **VarDCT upsampling** (`--resampling 2|4|8`)
  uses the same NLEE stages — as does **progressive lossy** (`-p`,
  `--progressive-dc 1`, `--progressive-ac`, `--qprogressive-ac`; see
  above). Remaining decode-side rejections:
  chroma-subsampled lossy (the pixel path is 444-only) and splines.
  (Encode-side: level-2 DC frames are not written; `--progressive_dc 2`
  files decode.)
- 4-component (CMYK/YCCK) JPEGs and sampling patterns outside the
  444/422/420/440 grid (e.g. 4x1) are rejected — the same files libjxl
  v0.12.0 itself rejects (SetColorTransformFromJpegData /
  YCbCrChromaSubsampling::Set).

## Testing

`zig build test` runs 204 tests (plus 26 + 22 + 65 + 24 + 11 in the jxl-bits / jxl-entropy / jxl-modular / jxl-headers / jxl-patches packages): unit tests per module plus image
roundtrips (solid/gradient/noise × 8/16-bit × gray/RGB/alpha ×
single/multi-group), float roundtrips (fp32/fp16, HDR-valued, gray/RGB,
multi-group, responsive), ANS stress roundtrips (random token streams
with 15–200 contexts under kFast clustering), JPEG parse→write bit-exact
roundtrips over a 20-file corpus, and JPEG→JXL→JPEG transcode
roundtrips (byte-exact) over the same corpus plus
multi-group/multi-DC-group/odd-size files, progressive roundtrips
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
decoder inputs cover the full cjxl `-d 0`
matrix — efforts 1–9 with transforms and LZ77 enabled for integer samples,
progressive (`-p`) files at efforts 1–9 and `--group_order=1` center-first
TOC permutations,
efforts 3–9 (default and `-R 1`) for PFM input (cjxl 0.12.0 itself fails to
encode PFM at efforts 1–2: its fixed low-effort trees do not support 32-bit
float patterns).
