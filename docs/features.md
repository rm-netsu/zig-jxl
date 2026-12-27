# Feature details

The per-feature walkthroughs of the codec: what is implemented, which
libjxl source each piece ports, and the exact restrictions. The concise
feature list lives in the README; this document carries the detail.

## Codestream headers and container

Full codestream headers (SizeHeader, ImageMetadata, ColorEncoding incl. ICC
flag parsing, FrameHeader modular subset, TOC incl. permutations) and the
ISO/IEC 18181-2 container (raw codestream output; container-aware input).

## Modular frames

Modular frames: global tree + per-group trees, all 15 MA-tree predictors,
trainable trees (collect → TreeSamples → computeBestTree), ANS histograms
with kFast clustering, per-cluster hybrid-uint configs, prefix (Huffman)
codes.

**Modular transforms (decode)**: RCT (all 42 custom types plus the
permutation-only forms), Palette (incl. negative-index delta palettes, the
small/large cube lookups and predictor-coded deltas) and Squeeze (the
default scheme as well as explicit squeeze lists; `InvHSqueeze`/
`InvVSqueeze` with `SmoothTendency`). Global-stream transforms are recorded
even when the global stream itself decodes no channels and are undone after
all groups are decoded (mirroring libjxl's `image.transform` lifetime);
group-stream transforms are undone right after the group.

**LZ77 in entropy streams (decode)**: the full
`ReadHybridUintClusteredInlined<uses_lz77>` port — 64k circular window,
width-derived special distances, the length uint-config, wrapped-length
corruption guards — behind the same `ANSSymbolReader` the tree/AC paths
use, so modular streams, trees and VarDCT AC histograms all accept
LZ77-enabled streams.

**Encoder-side transforms** (ports of `enc_rct.cc`, `enc_palette.cc`,
`enc_squeeze.cc` and the `enc_modular.cc` selection heuristics at the
cjxl-default `kSquirrel` effort): global + per-group channel palettes and
the all-channel palette with the implicit-cube extension and luma
ordering, the lossless local RCT search (EstimateCost over the 7
squirrel candidates), and the default Squeeze scheme with the libjxl
shift-cap truncation — `-R 1` streams, including multi-group frames
where high-shift squeeze channels travel in the modular **DC group**
streams. Tree training uses the full Variable predictor set for every
frame, responsive included (a measured ratio win over libjxl's per-tier
sets — `Predictor::Best` at efforts 3-9, `Predictor::Zero` for squeeze
residuals — see docs/lossless-benchmarks.md).

Encode: PNM/PNG → JXL, with `kRLE` LZ77 in the entropy streams (the cjxl
default at `SpeedTier::kSquirrel`); the output is decoded pixel-exactly by
libjxl (`djxl`), with the per-stream LZ77 distance multipliers
(`HistogramParams::image_widths`) matching the decoder's
special-distance table.

**Effort 11 — the kTectonicPlate expert tier** (cjxl `-e 11
--allow_expert_options`, both directions): the multi-attempt lossless
driver of libjxl v0.12.0's enc_frame.cc — two palette probes decide the
LessPalette (24 attempts) or MorePalette (20 attempts) matrix, every
attempt a complete kGlacier-frame encode varying group size, palettes,
`nb_repeats`, the NoWP tree mode, the training predictor set and patches,
the smallest codestream wins. This is the only reachable configuration
that trains trees over the previous-channel **reference properties**
(`max_properties = 4`, libjxl's `kNumNonrefProperties + i` ladder); the
reference-property gather/split/tokenize path and the decoder's
reference-property evaluation (including the no-edge-cases fast path)
are exercised end to end. zig-jxl's e11 files decode pixel-exactly under
`djxl`, and `cjxl -e 11` files decode pixel-exactly under zig-jxl.
Restrictions: integer input, lossless only, no animations (see
docs/cli.md).

## Progressive lossless

**Progressive lossless (multi-pass modular frames, both directions)**:
decoding of every `cjxl -d 0 -p` codestream — the pass/downsample
brackets (`GetDownsamplingBracket`), per-pass AC group sections
(`AcGroupIndex(pass, group)` + `ModularStreamId::ModularAC(group,
pass)`), DC-group coarse channels, single-group layouts with empty pass
sections — and the encoder-side `--progressive`/`-p` (the qprogressive
2-pass (2,0) header + bracket-partitioned squeeze residuals), for
stills, PFM floats and animations. Cross-validated pixel-exactly
against `djxl` in both directions.

## TOC permutations

**TOC permutations (both directions)**: decoding of `cjxl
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

## ICC profiles

**ICC profiles** (encode + decode): `--icc` embeds a raw profile into the
codestream headers through the full `enc_icc_codec.cc` port
(predictICC + writeICC); `--dump-icc` extracts it back byte-exactly;
djxl decodes the port's files with a byte-identical `iCCP` chunk. The
JPEG transcode path carries ICC JPEGs through the headers (real
`want_icc`) instead of forcing sRGB, restores APP2 chunks on
untranscode, and handles cjxl's `brob` metadata boxes.

## Animations

**Animations** (encode + decode): multi-frame modular codestreams - the
cjxl `-d 0` GIF/APNG shape. Decode walks the frame loop with reference
slots 0-3, crop placement (`PackSigned` origins), and the complete
`blending.cc` math (kReplace/kAdd/kBlend/kAlphaWeightedAdd/kMul,
premultiplied and clamped variants, padding rows from the reference);
frames snapshot the canvas (duration-0 frames stay invisible). Encode
writes coalesced full-frame animations with per-frame durations,
`save_as_reference` and loops. Cross-validated against djxl APNG output:
pixel- and duration-exact both directions, including cjxl files with
cropped/blended frames.

## Pixel decode coverage

Decode: JXL → PNM/PNG; validated pixel-exact against `cjxl` output for
the full default-settings lossless matrix: efforts 1–9, default and `-R 1`
(squeeze) settings, fixed-tree and local-tree streams, single- and
multi-group modular frames, transform-bearing streams
(palette/squeeze/RCT — global and per-group, including multi-group
squeeze frames whose high-shift channels are carried in the modular DC
group streams and whose group rects must be shift-scaled), 8/16-bit,
gray/RGB, alpha.

8/16-bit, gray/RGB, optional alpha, multi-group frames up to any size.

## PNG I/O

**PNG I/O (encode + decode)** over the zig-png dependency: `jxltool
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

## Lossless-path resource profile

PNG input/output stream (neither the source nor the destination file is
ever resident whole), the PNM/PFM paths release their file copy right after
the pixel decode, the per-stream token arrays are viewed in place during
entropy coding (no duplicate of the largest live allocation), and the
encoder-side patch search frees every discarded candidate's positions (a
per-occurrence leak on text-like images before) — measured on a 12MP
corpus: −27% encode peak RSS at identical (byte-exact) output.

## JPEG stage 1 (parse/write)

JPEG stage 1: full `ReadJpeg` (baseline + progressive, restart markers,
APP/COM/ICC/Exif handling) and `WriteJpeg` bit-exact roundtrips; `jbrd`
serialization bit-exact against libjxl, wrapped in a real Brotli stream via
zig-brotli: the writer compresses at `brotli_effort` quality (cjxl default
9) like libjxl's `EncodeJPEGData`, and the reader decodes any valid Brotli
stream, so cjxl/libjxl-produced `jbrd` boxes are accepted (raw
stored-meta-block streams remain supported as the quality-0 shape).

## JPEG transcode (VarDCT, stage 2)

**JPEG transcode (VarDCT, stage 2)**: JPEG → JXL → JPEG lossless recompression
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

**Encoder-side chroma-from-luma for JPEG recompression** (libjxl
`force_cfl_jpeg_recompression`, cjxl default on): the 444 3-component path
runs the `FindCorrelation` search (d_num_zeros interval voting,
`FindAvgIndexOfSumMaximum`, kZeroBias zero-threshold) per 8x8-block tile,
subtracts the fixed-point `cfl_factor` from the chroma AC coefficients
(QCR = QChroma − cfl_factor(Y)) and carries the maps in the ACMetadata
modular streams — exactly the codestream shape cjxl writes at its default
effort; the decoder has restored CfL since the earlier rounds.

**Encoder-side custom coefficient orders** (libjxl `ComputeUsedOrders`/
`ComputeCoeffOrder` at kSquirrel): per-position zero statistics over the
50% fixed-seed xorshift128+ block sample (including libjxl's shared
`ac_offset` bookkeeping), count-quantized stable ordering, and the
Lehmer-coded permutation serialization (Fenwick-tree `ComputeLehmerCode`,
trailing-zero trimming, kPermutationContexts histograms with default
HistogramParams) — `used_orders = 1` files like cjxl's, falling back to
natural zig-zag for images below 40x40 pixels (both dimensions) or when
the learned order equals the natural one.

## Float samples

**Float samples** (PFM fp32/fp16, the `cjxl -d 0` PFM path, both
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

## Reference patches

Reference patches (spec §6.10.3) are implemented end-to-end for both
domains (encoder `--patches -1|0|1`, decoder, animations for the
modular path; see the patches rounds in `devlog/` —
`2026-11-18-round-08-effort-ladder-toc-encode.md` (§34),
`2026-11-18-round-10-fp16-patches.md` (§35) and
`2026-11-18-round-11-lossy-vardct-patches.md` (§36)): repeated
fragments are coded once in a `kReferenceOnly` frame saved into slot 3
before the color transform and blended back with kAdd. Integer samples of any bit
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

## Lossy render pipeline

**The lossy render-pipeline completion** (both directions,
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

## VarDCT pixel decode

**The decoder of the full VarDCT pixel path** (round 13): every AC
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

## Progressive lossy VarDCT

- **Progressive lossy VarDCT is implemented both directions**
  (`devlog/2026-12-08-progressive-lossy-vardct.md`, §47-51): decoding of every `cjxl -d D -p` / `--progressive_dc 1|2` /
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

## Lossy VarDCT encoding

Lossy VarDCT **encoding** (`-d D`) remains the DCT-8 XYB subset: RGB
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

4-component (CMYK/YCCK) JPEGs and sampling patterns outside the
444/422/420/440 grid (e.g. 4x1) are rejected — the same files libjxl
v0.12.0 itself rejects (SetColorTransformFromJpegData /
YCbCrChromaSubsampling::Set).
