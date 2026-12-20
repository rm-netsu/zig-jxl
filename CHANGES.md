# zig-jxl: gap-closure report (vs. official libjxl v0.12.0)

This file documents the functionality that exists in the official libjxl and
was missing from this Zig port, and how it was implemented.

## 1. Real Brotli for the `jbrd` payload (was: stored meta-blocks only)

**libjxl**: `EncodeJPEGData` compresses the APP/COM/inter-marker/tail blob with
`BrotliEncoderCompressStream` at `cparams.brotli_effort` (cjxl default 9);
the decoder runs the full Brotli decoder on it.

**Port before**: `jbrd` was written as *stored* (uncompressed) Brotli
meta-blocks and the reader only accepted that exact shape — every
cjxl/libjxl-produced `jbrd` box (real Brotli) was rejected.

**Implemented** (`src/jpeg/brotli.zig`, `src/jpeg/jbrd.zig`,
`src/jpeg/transcode.zig`):
- `brotli.zig` is now a thin wrapper over the zig-brotli dependency:
  `compress(quality 0..11, lgwin)` / `decompress` with libjxl-matching
  semantics (trailing bytes rejected like libjxl's "Unused data after brotli
  stream").
- `jbrd.encode` compresses the blob at `brotli_effort` (default 9 = cjxl
  default); quality 0 keeps the stored-meta-block shape for tests.
- `jbrd.decode` accepts **any** valid Brotli stream, so both cjxl-produced
  and self-produced boxes decode.

**Validation**: 20/20 byte-exact JPEG reconstructions of this codec's output
by libjxl `djxl`; cjxl-transcoded files (efforts 1–9, 25/25 sweep) reconstruct
byte-exactly via `jpeg-untranscode` (the one default-corpus failure is an
invalid ICC profile that cjxl 0.11.2 itself rejects before writing anything).

## 2. Modular transforms: RCT, Palette, Squeeze (was: rejected)

**libjxl**: `modular/transform/{rct,palette,squeeze}.cc` — channels are
restructured by `MetaApply`, entropy-coded in the transformed domain, and
undone by `InvRCT`/`InvPalette`/`InvSqueeze` at the end of the stream (or of
the frame for global transforms). cjxl's *default* lossless settings emit
palette and/or squeeze/RCT transforms, so without them the port could not
decode default cjxl output at all.

**Port before**: transforms were parsed syntactically and rejected with
`error.UnsupportedFrameFeatures`.

**Implemented** (`src/modular/transforms.zig`, `src/modular/stream.zig`,
`src/codec/decoder.zig`):
- `inverseRCT`: all 42 `custom` types + the 6 permutation-only forms
  (whole-channel swap), bit-exact against `InvRCT` including the wraparound
  arithmetic (`PixelAdd`).
- `inversePalette`: `GetPaletteValue` port with the negative-index delta
  palette (72 entries), the small/large cube lookups, bit-depth scaling, and
  the predictor-coded delta path (Weighted-predictor state when the palette's
  predictor uses it); `nb_meta_channels` bookkeeping with the signed update
  from libjxl.
- `inverseSqueeze` (+ `invHSqueeze`/`invVSqueeze`): `SmoothTendency`, odd
  width/height tail handling, `hshift/vshift` repair, residual channel
  removal; the default squeeze scheme is materialized into the transform at
  meta-apply time (as libjxl mutates the transform) so the inverse can replay
  it.
- `decodeStream` integration: `MetaApply` before channel decode, inverse
  after; **global-stream transforms are exported even when the global stream
  decodes zero channels** (the `num_chans == 0` early return previously
  dropped them — this was also the root cause of the "residual decoder gap"
  with `cjxl -e 3/4` multi-group files, whose global stream carries an RCT
  while all pixel data lives in the group streams); the frame decoder undoes
  them after all groups, exactly like libjxl's `image.transform` +
  `FinalizeDecoding`.
- Memory: channels dropped by `metaPalette`/`inverseSqueeze` are now freed
  (two DebugAllocator leaks fixed).

**Validation**: 54/54 pixel-exact decodes of cjxl `-d 0` files across efforts
1–9 (palette shapes, squeeze shapes, global and per-group RCT), 10/10
default-effort files incl. 16-bit/gray/alpha, all against `djxl` output.

## 3. LZ77 in entropy streams (was: disallowed)

**libjxl**: the modular/VarDCT entropy coding carries an `LZ77Params` bundle
per histogram set; the `ANSSymbolReader` transparently replays length/
distance commands over a 64k window with width-derived special distances.
cjxl default (kSquirrel, modular) writes `kRLE` LZ77.

**Port before**: every `decodeHistograms` call passed `disallow_lz77=true`,
rejecting LZ77-enabled streams, and the encoder forced `kNone`.

**Implemented**:
- The reader side was already ported inside `dec_ans.zig`
  (`readHybridUintClusteredInlined<uses_lz77>` — window, special distances,
  wrapped-length guards); the policy flags at every call site were flipped to
  `false` to match libjxl (`stream.zig`, `codec/decoder.zig`,
  `vardct/frame_decode.zig`; the context-map internal call keeps the libjxl
  rule `context_map.size() <= 2`).
- The encoder now writes `kRLE` (`codec/encoder.zig`, `vardct/
  frame_encode.zig`) — the cjxl default — exercising both sides in every
  roundtrip.
- Fixed the half-finished `checkFinalState` guard in `decodeStream`
  (`error.ANSFinalState`, as libjxl's "ANS decode final state failed").

**Validation**: included in the sweeps above (every cjxl default file is
LZ77-enabled); port-encoded output with kRLE decodes pixel-exactly in `djxl`
(9/9).

## 4. Test-suite / build integration

- zig-brotli is vendored at `vendor/zig-brotli` and wired as a Zig
  dependency (`build.zig.zon`, `build.zig`; `lib_mod`/`exe_mod` import the
  `brotli` module). No C brotli anywhere.
- `zig build test`: **151 tests pass** (was 147; the new brotli-wrapper tests
  are included).
- External cross-validation summary (libjxl 0.11.2 `cjxl`/`djxl`):

| Direction | Files | Result |
| --- | --- | --- |
| cjxl `-d 0` → port decode (efforts 1–9) | 54 | 54 pixel-exact vs djxl |
| cjxl `-d 0` → port decode (default, incl. 16-bit/gray/alpha) | 10 | 10 pixel-exact vs djxl |
| port encode → djxl decode | 9 | 9 pixel-exact |
| port jpeg-transcode → djxl JPEG reconstruction | 20-file corpus | 20 byte-exact |
| cjxl jpeg-transcode (efforts 1–9) → port jpeg-untranscode | 25 | 25 byte-exact |
| cjxl jpeg-transcode (default) → port jpeg-untranscode | 20 | 19 byte-exact (1 fails inside cjxl itself: invalid ICC) |

## What is still out of scope (unchanged; patches were closed in §34)

- Slower-effort transform heuristics (cost-based reverts below
  `kSquirrel`), lossy palettes and general lossy VarDCT / noise /
  splines — see README "Known limitations". (Lossless reference patches
  are implemented since §34.)

---

# Round 2: encoder-side transforms (vs. libjxl v0.12.0)

This round closes the biggest remaining gap: the encoder wrote
**transform-free** modular streams while the decoder accepted any transform
shape. It now produces the codestream shapes cjxl itself writes, plus a set
of latent decoder bugs this work uncovered (all found by cross-validation
against libjxl 0.12.0 `cjxl`/`djxl` built from source).

## 5. Encoder-side transforms: RCT, Palette, Squeeze (was: not written)

**libjxl**: `modular/transform/{enc_rct,enc_palette,enc_squeeze,enc_transform}.cc`
apply the forward transforms; `enc_modular.cc` decides which to use
(`try_palettes`, the local RCT search, the responsive squeeze pipeline with
the shift-cap truncation).

**Port before**: streams were written transform-free (README limitation #1).

**Implemented** (`src/modular/enc_transforms.zig`, `src/codec/encoder.zig`):
- `fwdRct`: all 42 custom types + permutations, bit-exact against
  `FwdRct` (permutation swap for type%7==0, scratch-channel forwarding for
  the aliased in-place cases).
- `fwdPalette`: the lossless paths of `enc_palette.cc` — the `nb==1`
  channel palette (lookup-table and sorted-set variants), the multi-channel
  palette with the **implicit cube** (189 small/large-cube colors promoted
  when frequent, indices `nb_colors+k`), luma ordering with the
  frequent-colors-first key, and the exact channel-list surgery of
  `MetaPalette` so encoder and decoder layouts stay identical.
- `fwdHSqueeze`/`fwdVSqueeze`/`fwdSqueeze` + `truncateDefaultSqueeze`
  (the `shift_cap = 7 + group_size_shift` script truncation).
- `estimateCost` (scalar port of `enc_modular_simd.cc`): gradient residuals
  in 17 local-activity contexts, driving the RCT search and the palette
  color-count heuristic.
- The selection drivers at cjxl's default effort (kSquirrel): global
  `try_palettes` at the pre-transform percentage, the all-minus-one-channel
  fallback, per-channel palettes, the 7-candidate local RCT search, the
  responsive YCoCg-then-squeeze pipeline, and the single-group global
  stream getting the local pass (`PrepareStreamParams` for
  `ModularStreamId::Global()`).
- Stream plumbing: per-stream `GroupHeader`s carry their transform lists;
  AC group images are built with libjxl's unclamped group rect, the [0,2]
  shift bracket and shift-scaled channel rects; squeeze frames additionally
  populate the **modular DC group streams** (shift bracket [3,1000], DC
  group rects), which the port previously rejected outright.

**Validation**: 176/176 encode→djxl and encode→self pixel-exact roundtrips
(22 images x 8 option combinations: default, `--responsive 1`,
`--palette-colors 0`, group shifts 0/3, fixed colorspaces, combinations);
sizes match or beat cjxl 0.12.0 on the corpus (e.g. 1000x1000 gradient
3.6 KB vs 36 KB, flat-region image 117 B vs 119 B, noise 786 KB vs 832 KB).

## 6. Decoder: multi-group squeeze + DC group streams (was: broken)

- **Squeeze default scheme export**: `decodeStream` copied the global
  stream's transforms to the frame level *before* `MetaApply` ran, so a
  default-scheme Squeeze (empty parameter list, materialized only inside
  `MetaSqueeze`) reached the frame-level inverse with no parameters and the
  undo was a no-op → `InvalidChannelRange`. The export now happens after
  `MetaApply` (single-group squeeze files decode pixel-exact).
- **Group channel routing**: AC group images now use libjxl's unclamped
  group rect (the clamped rect loses coverage of shifted channels at the
  right/bottom frame edge — e.g. a 513px-wide image's last column), the
  [0,2] single-pass min-shift bracket, and per-channel shift-scaled rects.
- **Modular DC group streams** (new): channels with min-shift >= 3 over the
  2048px DC group rects — required for squeeze frames larger than 2048px;
  the port previously rejected non-empty DC group sections.
- **`FrameDim.modularDcGroupRect`**: the pixel-based DC group rect (the
  existing `dcGroupRect` is the block-based VarDCT one).

**Validation**: 130/130 base + 90/90 alpha-corpus cjxl→port decodes
pixel-exact vs `djxl` (efforts 1-9 x default/`-R 1`, incl. 3000x1200
DC-group squeeze frames and 513px odd-size edge cases).

## 7. Latent bugs found by the new paths (both directions)

- **`getPaletteValue` large-cube modulo** (`transforms.zig`): the large-cube
  branch computed `index % (kLargeCube - 1)` (4) instead of libjxl's
  `index % kLargeCube` (5) — every implicit-cube palette index whose cube
  coordinate depended on the difference decoded to a wrong color. cjxl
  streams never hit it (its encoder promotes frequent implicit colors to
  the explicit palette), the port's new palette encoder did.
- **LZ77 RLE distance symbols** (`enc_lz77.zig` callers): the RLE encoder
  wrote distance symbol 0 whenever `HistogramParams::image_widths` was
  empty, but the decoder always activates the special-distance table
  (multiplier = max stream channel width), where symbol 0 means "one row
  up" and **symbol 1** is distance 1. The modular and VarDCT encoders now
  fill `image_widths` with the per-stream max channel widths exactly as
  libjxl does (the tree token stream keeps multiplier 0, matching
  `EncodeGlobalInfo`); without this, any RLE run in a palette channel
  corrupted the stream on decode.
- **`inversePalette` dangling palette pointer** (`transforms.zig`): the
  palette channel pointer was captured before the `nb-1` channel inserts;
  an ArrayList growth invalidated it and the inverse read a garbage
  palette width (a cjxl effort-1 gray+alpha file crashed the decoder).
  The pointer is re-fetched after the inserts.

## 8. Tests

- `zig build test`: **172 tests pass** (was 151): +7 enc_transforms unit
  tests (all 42 RCT forward/inverse roundtrips, palette roundtrips incl.
  the implicit cube and the sorted-set channel palette, default-scheme
  squeeze roundtrips with layout checks, the squeeze truncation, EstimateCost
  sanity, the full try_palettes+RCT-search pipeline), +6 group-palette
  regression tests driving the real stream encode/decode path (the shapes
  that exposed the cube-mod and distance-symbol bugs), +8 codec roundtrips
  (few-color palettes, fixed colorspaces, responsive single/multi group,
  odd sizes, no-palette).
- External cross-validation vs libjxl **v0.12.0** (this round's reference
  build):

| Direction | Files | Result |
| --- | --- | --- |
| cjxl `-d 0` (efforts 1-9, default + `-R 1`) → port decode | 130 | 130 pixel-exact vs djxl |
| cjxl alpha/gray/16-bit corpus (same matrix) → port decode | 90 | 90 pixel-exact vs djxl |
| port encode (22 images x 8 option combos) → djxl + port decode | 176 | 176 pixel-exact |
| port jpeg-transcode → djxl byte-exact JPEG | 20 | 20 byte-exact |
| cjxl jpeg-transcode (e3/e7/e9) → port jpeg-untranscode | 57 | 57 byte-exact |

---

# Round 3: ICC profiles in the codestream headers (vs. libjxl v0.12.0)

The port could parse `want_icc` files (the full `icc_codec.cc` decoder was
already in place) but could not *write* them: the encoder always serialized
an enum ColorEncoding, and the JPEG transcode path forced sRGB headers for
ICC-carrying JPEGs, keeping the profile only inside the `jbrd` blob.

## 9. ICC encoder: `predictICC` + `writeICC` (was: decode-only)

**libjxl**: `enc_icc_codec.cc` transforms a raw ICC profile into a
commands+data stream (tag keyword/offset prediction, per-tag-type linear
prediction of multi-byte values, byte interleaving) and `WriteICC`
entropy-codes it (prefix codes, LZ77) into the header position after
CustomTransformData.

**Implemented** (`src/header/enc_icc.zig`, port of `enc_icc_codec.cc`):
- `predictICC`: all 23 ICC commands (`kColorEncoding`, `kTrc`, `kChad`...),
  the tag-table prediction (`PredictTag`/`PredictSize` byte games), the
  per-tag-type predictors (XYZ, `curv`, `parag`, `para`-family, text,
  `mluc`, `mft1/2`, `sf32`), unshuffle of both commands and data, and the
  41-context stream layout; `writeICC` builds histograms (kFast clustering,
  kRLE LZ77) and writes the U64 size prefix + entropy-coded stream.
- The decoder side (`icc.zig`) gained the `shuffle`/`unpredict` paths that
  the encoder exercises (roundtrip-tested over random inputs and over
  plausible synthetic profiles, incl. `mluc`/`desc`/`text` tag shapes).
- `--icc <file.icc>` on `jxltool encode` embeds a real profile
  (`ColorEncoding.wantIcc`); `--dump-icc` extracts it back byte-exactly.

## 10. JPEG transcode with ICC (was: forced sRGB headers)

`jpeg-transcode` now detects a canonically chunked APP2 ICC profile
(`DetectIccProfile`), extracts it, and when it is a complete profile rides
it through the codestream headers (`SetFieldsFromICC` semantics: `want_icc`
+ the compressed ICC stream) instead of an sRGB enum; the APP2 payloads are
then no longer stored in `jbrd`. `jpeg-untranscode` rebuilds the APP2
chunk sequence from the codestream profile (`SetJPEGDataFromICC`), and
cjxl-produced containers are handled in both directions: Exif/XMP payloads
that cjxl moves into `brob`/`Exif`/`xml ` container boxes are decompressed
and restored into their typed APP1 markers (Brotli via zig-brotli).

**Validation** (libjxl v0.12.0): 26/26 - encode `--icc` x 4 profiles
(sRGB/gray/AdobeRGB/linear, lcms2-generated) decode in djxl with
byte-identical ICC in the PNG `iCCP` chunk and identical pixels; the
20-file JPEG corpus still reconstructs byte-exactly through djxl (incl.
the ICC JPEG, which cjxl itself rejects); fresh valid ICC JPEGs
(PIL/lcms2) round-trip byte-exactly in both directions (port->djxl and
cjxl->port).

---

# Round 4: animations + FrameHeader fidelity (vs. libjxl v0.12.0)

Multi-frame codestreams were rejected outright (`!frame.is_last`). This
round adds full still-image-animation support for the modular lossless
path - the codestream shape cjxl writes for `-d 0` GIF/APNG input - in
both directions, and fixes a set of latent FrameHeader bugs the work
uncovered (all found by bit-level cross-validation against libjxl).

## 11. Latent FrameHeader bugs (affect every cjxl-produced file)

- **LoopFilter extensions** (`frame.zig`): libjxl's `LoopFilter` bundle
  ends with its own `BeginExtensions/EndExtensions` U64 field; the port
  neither read nor wrote it. Every frame header was 2 bits short. The TOC
  byte-alignment silently absorbed the error for ~3/4 of header alignments
  (which is why 130+ still files decoded pixel-exactly), but whenever the
  header ended at bit%8 in {6,7} the TOC landed on the wrong byte and the
  frame misparsed - always fatal for multi-frame files at some frame
  boundary, e.g. the 5th frame of a cjxl alpha animation.
- **BlendingInfo nonserialized wipe** (`frame.zig`): `BlendingInfo.read`
  began with `self.* = .{}`, erasing the `nonserialized_is_partial_frame`/
  `nonserialized_num_extra_channels` values the caller sets - so
  partial-frame replace-mode sources and blend-mode alpha channels were
  never read (impossible to parse cropped/blend animation frames).
- **Frame origin packing** (`frame.zig`): origins were serialized with a
  raw `@bitCast` instead of libjxl `PackSigned/UnpackSigned`
  (non-negative X -> 2X), so every cropped frame decoded at doubled
  offsets.
- **Animation duration** (`frame.zig`): read/written as U64 instead of
  `U32(Val(0), Val(1), Bits(8), Bits(32))`; the 32-bit `timecode` field
  (when `have_timecodes`) was missing entirely.
- **save_before_color_transform**: gated on `save_as_reference != 0`
  instead of `CanBeReferenced()` (a duration-0 frame with slot 0 is
  referenceable too), and never read for `kReferenceOnly` frames (libjxl
  reads it unconditionally there).

## 12. Animation decode (new: `src/codec/animation.zig`)

Port of the decode.cc/dec_frame.cc frame loop and blending.cc for the
modular lossless path:
- Frame loop: FrameHeader + TOC + sections per frame until `is_last`;
  reference frame slots 0-3 with libjxl semantics (`CanBeReferenced`,
  pre-transform saves keep the frame-sized image at the frame origin,
  post-transform saves are coalesced full-canvas images at (0,0) - the
  render pipeline's `SwitchToImageDimensions` behavior of the
  BlendingStage).
- Compositing: a float [0,1] canvas; frames that need blending (crop or
  any non-replace mode) are blended over their background references
  inside the frame rect and copy the reference outside it
  (ProcessPaddingRow); full-frame replace frames copy through without any
  float math (exact lossless roundtrips). Blending math is the
  PerformAlphaBlending/PerformAlphaWeightedAdd/PerformMulBlending port
  (premultiplied vs non-premultiplied alpha, clamp flags, the kBlend
  alpha-output rewrite, extra channels blended first with pre-blend
  alpha); int<->float conversion matches dec_modular
  (`f32(1.0/(2^bits-1))` scaling, round-half-even output via the
  NearestInt port).
- Frames with duration > 0 (plus the last frame) snapshot the canvas;
  duration-0 and reference-only frames update state silently. tps/loops/
  timecodes come from ImageMetadata.animation.
- Restrictions: modular encoding, color_transform none, upsampling 1,
  single pass, no loop filter, extra channels limited to one alpha
  (matches the pixel-buffer surface); DC frames, patches/noise/splines
  are rejected as before.

## 13. Animation encode (new: `encodeAnimation` + CLI)

`encodeAnimation` writes the codestream headers once (with
`have_animation`, tps 1000/1, loops) and then one full-canvas modular
frame per input: the FrameEncoder pipeline (transforms, trees, entropy
coding) is reused per frame via the extracted `prepareFrame`/
`writeCodestreamHeaders`/`writeFrame` helpers; each frame carries its
duration, `is_last` on the final one, and `save_as_reference=1` otherwise
(the cjxl coalesced-animation shape). CLI: `jxltool encode-anim <out.jxl>
<f1.pnm> [f2...] [--duration-ms N] [--loops N] [encode options]` and
`jxltool decode-anim <in.jxl> <prefix>` (per-frame PAM/PNM +
`<prefix>.frames.txt` duration sidecar).

## 14. Validation (libjxl v0.12.0 cjxl/djxl)

| Direction | Result |
| --- | --- |
| cjxl animations (`-d 0`: RGB, RGB+alpha, gray; efforts 7/9; `-R 1`) -> port `decode-anim` vs djxl APNG | 6/6 files, all frames pixel- and duration-exact |
| cjxl cropped+blended animation (50x30 crops, disposal-2 GIF) -> port vs djxl APNG | pixel- and duration-exact |
| port `encode-anim` (RGB 3-frame, RGBA 4-frame) -> djxl APNG vs sources | pixel- and duration-exact |
| full regression: stills (24 encode + 32 decode combos), ICC (3), JPEG transcode (17) | 107/107 |

`zig build test`: **195 tests pass** (was 187): +8 animation tests
(RGB/alpha/gray roundtrips incl. per-frame durations and loops,
single-frame == still equivalence, multi-group animations, round-half-even
checks, mismatched-frame rejection).

---

# Round 5: encoder-side CfL + custom coefficient orders for JPEG recompression (vs. libjxl v0.12.0)

The JPEG transcode path could *decode* cjxl's default-effort files (which
always carry chroma-from-luma maps and custom coefficient orders), but the
port's own encoder wrote zero CfL maps and natural zig-zag orders — the two
libjxl encoder features that are on by default
(`cparams.force_cfl_jpeg_recompression = true`; `ComputeUsedOrders`
customizes orders at every speed tier slower than kFalcon). This round
closes both gaps, so the port's default output now has the same feature
shape as cjxl's and compresses measurably better.

## 15. Encoder-side chroma-from-luma (was: zero maps)

**libjxl**: `ComputeJPEGTranscodingData` (enc_frame.cc) runs the
FindCorrelation tile loop for 444 3-component frames — per 8x8-block tile
it votes, per chroma coefficient, the interval of CfL factors that would
zero the residual (`d_num_zeros` + `FindAvgIndexOfSumMaximum<256>`, with
the `kZeroBiasDefault` zero-threshold and the XYB=false base of 127), then
subtracts the fixed-point `cfl_factor` from every chroma coefficient
(`QCR = QChroma - cfl_factor(Y)` via `RatioJPEG` and the
`scaled_qtable` quant-ratio table) and ships the maps in the ACMetadata
modular streams (ConvertPlaneAndClamp of `cmap.ytox_map`/`ytob_map`).

**Implemented** (`src/vardct/frame_encode.zig`, `TranscodeData`):
- `scaled_qtable`: the transposed (X-table / c-table) 2^11 fixed-point
  ratios, built alongside the existing range check (identical
  construction to the decoder's, so encode/decode share the exact
  semantics).
- `findCorrelation`: the full tile search in f32 — same expression order
  as the C++ (`scaled_m`, `scaled_s`, the [from, to] zero-threshold
  interval, ceil/floor bucket votes, `best_sum > offset_sum + 1`
  activation rule, int8 wraparound for `best == 255`).
- QCR subtraction inside the coefficient extraction loop (integer
  fixed-point, i64 where C++ uses int — identical values wherever the C++
  is defined), per-tile map lookup, and the ACMetadata stream channels 0/1
  now carry the real map tiles over each DC group's tile rect.
- The CfL DC section and the ACMetadata maps the decoder reads were
  already in place (validated against cjxl output in earlier rounds).

## 16. Encoder-side custom coefficient orders (was: used_orders = 0)

**libjxl**: `ComputeUsedOrders` marks the DCT-8 order bucket for
customization (unless the image is < 5x5 blocks in both dimensions);
`ComputeCoeffOrder` gathers per-position zero counts over a 50% block
sample drawn by a fixed-seed xorshift128+ stream
(`{0x94D049BB133111EB, 0xBF58476D1CE4E5B9}`), quantizes them
(`num_zeros / sqrt(64) + 0.1`), stable-sorts positions by
`(count << 16) | index`, and `EncodeCoeffOrders` serializes each channel's
order as a Lehmer-coded permutation (Fenwick-tree `ComputeLehmerCode`,
trailing-zero digit trimming, `kPermutationContexts` histograms built
with a default `HistogramParams`). When the learned order equals the
natural one the bit is cleared again (`is_nondefault`).

**Implemented** (`src/vardct/coeff_order.zig` + `frame_encode.zig`):
- `computeLehmerCode` (lehmer_code.h port), `tokenizePermutation`,
  `encodeCoeffOrders` — the histogram section uses the vendored entropy
  stack with libjxl's default `HistogramParams` (kBest clustering, kRLE
  LZ77, kPrecise).
- `computeCoeffOrder`: the xorshift128+ sampler (reference values
  unit-tested), per-group contiguous channel storage materialized in
  full-grid scan order, and — verbatim — libjxl's shared `ac_offset`
  bookkeeping (it advances only for sampled blocks and indexes every
  channel's storage uniformly; for subsampled layouts this reads beyond
  the channel's written blocks, where libjxl reads whatever the ACImage
  plane holds — this port reads deterministic zeros there, which yields
  equally valid but not bit-identical orders; the orders are transmitted
  either way).
- `TokenizeCoefficients` now takes per-channel scan orders; the AC global
  section writes the computed `used_orders` bitfield followed by the
  permutations; the orders are learned from the *post-CfL* coefficient
  planes exactly like libjxl (CfL runs first, then
  `ComputeAllCoeffOrders`).

## 17. Latent encoder bug fixed (found by the new paths)

`buildAndEncodeHistograms` implements libjxl's
`tokens = std::move(tokens_lz77)` semantics: when LZ77 is adopted the
input token lists are *replaced in place*. The VarDCT transcode path
converted the original lists again for `writeTokens`
(`writeModularStream`) — harmless for every previously-produced file
(LZ77 adoption never triggered for those streams) but a silent
corruption (dangling buffer / plain tokens under LZ77 histograms) once
the new permutation streams triggered adoption. All call sites now pass
and write the same list storage, matching `encoder.zig`'s modular-image
path and libjxl.

## 18. CLI

`jxltool jpeg-transcode` gains `--brotli-effort 0..11` (libjxl
`cparams.brotli_effort`), `--no-cfl` and `--no-coeff-reorder` (A/B
switches for the two new features; both default on, like cjxl).

## 19. Validation (libjxl v0.12.0 cjxl/djxl)

| Direction | Result |
| --- | --- |
| port jpeg-transcode (cfl+orders on) -> djxl JPEG reconstruction + pixel decode | 37/37 files byte-exact, 74/74 checks (fresh 17-file corpus: 444/422/420/440 samplings, gray, progressive, restart markers, 400x300..2100x1400; plus the 20-file unit corpus, incl. two-DQT/Exif/ICC/multi-group) |
| port self roundtrip, all 4 option combinations | 37/37 byte-exact |
| cjxl transcode (efforts 7/9) -> port jpeg-untranscode | 74/74 byte-exact (regression: cjxl's own CfL/orders streams) |
| sizes | port default now matches or beats cjxl default on nearly every file (text_800x600 135315 vs 143058, big_gray 14305 vs 16235, photo_2100x1400_q92_444 959720 vs 963925); vs the old port shape: two_dqt_444 67864 -> 55528 (-18%), text_800x600 143042 -> 135315 (-5%), photo_1024x768_q88_444 157767 -> 156484; on tiny images both cjxl and the new default pay a few bytes of permutation overhead (e.g. baseline_420 1109 -> 1112 vs cjxl 1142) |

Full regression of the unaffected paths (libjxl v0.12.0): stills
encode->djxl 48/48, cjxl stills (efforts 1/9, default/`-R 1`) -> port
decode 32/32 pixel-exact, ICC 3/3.

`zig build test`: **204 tests pass** (was 195): +5 coeff_order unit tests
(Lehmer encode/decode inverse, permutation write/read roundtrip through
the real entropy stack, used_orders=0 shape, xorshift128+ reference
sequence, computeCoeffOrder small/zero/asymmetric cases), +2 transcode
option-matrix tests (all four combinations byte-exact, CfL engages and
helps on a 444 file; subsampled/gray stay correct with every vector),
+2 frame_encode tests (maps engage for 444 and stay empty otherwise;
QCR subtraction is the exact inverse of the decoder's applyCfl).

---

# Round 6: float samples (PFM, fp32/fp16) — vs. libjxl v0.12.0

The port was integer-only: PFM (HDR) input was rejected and float-sample
codestreams (bit_depth.floating_point_sample) failed to decode. This
round adds the full libjxl float-sample path (the `cjxl -d 0` PFM shape)
in both directions: `decode` returns integer samples as `.int` and float
samples as `.float` (a `DecodedImage` union now).

## 20. PFM front-end (`src/pnm.zig`)

`readFloat` parses PF/Pf (32-bit IEEE-754, either endianness, rows
bottom-up) into a `FloatPixelBuffer`; `writeFloat` serializes it back
byte-identically to djxl's PFM output (big-endian samples, +1.0 scale).
`isPfm` auto-detects the format, so `jxltool encode in.pfm out.jxl`
needs no switch.

## 21. Float encode (`encoder.encodeFloat`, `float_convert`)

- Every sample is converted to the custom-float bit pattern
  (`enc_modular`'s `float_to_int`): fp32 patterns (bits 32 / exp 8) by
  default, **fp16** (bits 16 / exp 5) with `--float16` — the encoder
  refuses values that are not exactly representable
  (`FloatLosesPrecision`), unlike libjxl which silently quantizes.
- `--resampling N` works on float input: the image is box-downsampled in
  float space exactly like libjxl's encoder (average of the source
  floats, not of the bit patterns) and the frame carries `upsampling=N`.
- Transform guards exactly as `enc_modular.cc` computes them
  (`max_bitdepth = bits + (fp ? 0 : 1)`, level cap 32): **fp32 patterns
  get no RCT and no palette** (libjxl forces `colorspace = 0` —
  `max_bitdepth + 1 > level_max_bitdepth` — and `ForwardPalette` returns
  false for `bitdepth >= 32`); fp16 patterns (bitdepth 16) keep the full
  default pipeline: global/local palettes, the 7-candidate local RCT
  search and responsive squeeze.
- `fwdRctRow` now uses int32 wraparound arithmetic (`+%`/`-%`,
  `PixelAdd`), the exact semantics the C++ compiles to on real targets
  — float bit patterns span the full int32 range and the intermediates
  can overflow.

## 22. Float decode (`decoder.assembleFloatFast` / `assembleUpsampled`)

- `int_to_float` per sample (dec_modular's `IntToF`), PFM-style output:
  no alpha (float extra channels are rejected with
  `UnsupportedFloatSample`, matching the PFM output surface).
- The upsampled pipeline (frame or extra-channel upsampling > 1):
  int→float, then the NLEE upsampler with the CustomTransformData
  weight sets, then raw float output — matching libjxl's dec_modular →
  UpsamplingStage → float output pipeline (integer samples keep the
  dithered/NearestInt conversion).

## 23. CLI

`jxltool encode <in.pfm> <out.jxl> [--float16] [--resampling 2|4|8]
[encode options]` and `jxltool decode <in.jxl> <out.pfm>` (float files
auto-write PFM; integer files still write PNM/PAM).

## 24. Validation (libjxl v0.12.0 cjxl/djxl; `validation/xval_float.sh`)

| Direction | Result |
| --- | --- |
| port fp32 encode (5 images x options matrix: default, gss 0/3, responsive, colorspace 5, odd sizes) -> djxl PFM | values exact (all) |
| port fp16 encode (incl. 520x300 multi-group + palette) -> djxl PFM | values exact (all) |
| port `--resampling 2/4` (lossy box+NLEE) -> port decode == djxl decode | values exact (incl. odd sizes) |
| cjxl fp32 (efforts 3-9, default/`-R 1`) -> port decode == djxl decode | values exact (41 files) |
| port self roundtrips (fp32/fp16, default/responsive) | values exact |
| regression: stills (options matrix), ICC, JPEG transcode (djxl auto-reconstruction), animations | 91/91 |
| `zig build test` | **222 pass** (was 204): +4 PFM IO tests, +5 float_convert tests, +4 float roundtrips, +4 float pixel-buffer/decoder tests |

Notable: **cjxl v0.12.0 itself fails to encode PFM input at efforts 1-2**
(`JxlEncoderProcessOutput failed`, gray or color, any content) — the
low-effort path builds a *fixed* global tree (kThunder→kGradientFixedDC,
kFalcon→kWPFixedDC) that does not support 32-bit float bit patterns — and
it fails intermittently at efforts 3-7 on some content (e.g. a smooth
200x150 float gradient at e7). Those encoder-effort cells are skipped in
the matrix (9 skips); the port encodes every one of those inputs cleanly
(learned trees, no fixed-tree shortcut) and djxl decodes the port's files
value-exactly. On the cells where cjxl does run, the port matches or
beats its size (60x40 HDR gradient: port 9059 B vs cjxl 9231 B at e9).

---

# Round 7: progressive lossless + TOC permutation — vs. libjxl v0.12.0

Two decode-side gaps remained where cjxl-produced lossless files were
rejected outright, plus the matching encoder feature:

## 25. Progressive (multi-pass) modular frames (was: rejected)

**libjxl**: `cjxl -d 0 -p` (and every `-p` lossless encode) writes a
*progressive* codestream: `Passes` in the FrameHeader carries
`num_passes > 1` with `(downsample, last_pass)` pairs (the lossless shape is
the qprogressive mode `progressive_passes_dc_quant_ac_full_ac`: 2 passes with
(2, 0)), the responsive Squeeze transform supplies channels at several
resolutions, and each AC group section is emitted **per pass** — the pass's
channels are those whose min(h,v)-shift falls inside the pass's downsampling
bracket (`Passes::GetDownsamplingBracket`). Decoding walks
`AcGroupIndex(pass, group)` (`2 + num_dc_groups + pass * num_groups + group`)
with the stream id `ModularStreamId::ModularAC(group, pass)`.

**Port before**: `frame.passes.num_passes != 1` returned
`UnsupportedFrameFeatures` — every `-p` file failed.

**Implemented** (`src/header/frame.zig`, `src/codec/decoder.zig`,
`src/codec/animation.zig`):
- `Passes.getDownsamplingBracket` rewritten to the exact libjxl algorithm
  (the previous hand-rolled variant produced wrong brackets; unit tests
  pin the semantics for 1/2/3/4-pass layouts, including the (8,0) case
  where pass 0 has an empty AC bracket because the coarse channels travel
  in the DC group sections).
- The frame decoder loops over passes, computes each pass's bracket and
  decodes every AC group section `acGroupIndex(pass, g, ...)`
  (decode-side `ProcessACGroup`); `decodeACGroup` takes the pass and
  bracket; the modular stream id is `modularAC(g, pass)`. The single-section
  special case now applies only when `num_groups == 1 && num_passes == 1`
  (progressive single-group frames carry 2 + ndc + np sections, the pass
  ones empty — everything decodes in the global stream).
- The animation decoder's frame gate no longer rejects multi-pass frames
  (`decodeFrameImage` shares the pass loop), so `cjxl -d 0 -p` animations
  (APNG/GIF input) decode frame- and duration-exactly.

## 26. TOC permutation (was: rejected)

**libjxl**: `cjxl --group_order=1` (center-first group order) writes the
frame TOC with the permutation bit set: a standalone Lehmer-coded
permutation (its own `kPermutationContexts` ANS histograms —
`DecodePermutation`) reorders the AC group sections, and the size list
order is *physical* while `permutation[i]` names the slot holding logical
section `i` (`ReadToc` + `ReadGroupOffsets`: logical i lives at
`prefix_sum(sizes)[permutation[i]]`).

**Port before**: `readToc` rejected any permuted TOC.

**Implemented** (`src/vardct/coeff_order.zig`, `src/header/toc.zig`):
- `coeff_order.decodePermutation` / `encodePermutation`: standalone
  ports of libjxl `DecodePermutation`/`EncodePermutation` (the same
  kPermutationContexts histograms + Lehmer/Fenwick machinery the
  coefficient orders use).
- `toc.readTocWithPermutation` returns a `Toc` (physical-order sizes +
  optional permutation, validated as a bijection); `Toc.logicalLayout`
  computes per-logical-section byte ranges (`starts[i]`/`sizes[i]`).
  The still decoder, the animation decoder and the VarDCT JPEG-transcode
  decoder all consume the layout (the VarDCT path itself never *writes*
  permutations, but cjxl `--group_order=1` files now decode).

## 27. Encoder: `--progressive` (`cjxl -p` equivalent)

`EncodeOptions.progressive` (CLI `--progressive` / `-p`, also on
`encode-anim`): forces responsive (libjxl "Modular has to be squeezed to
show progressive HF passes"), writes the qprogressive Passes header
(np=2, (downsample,last_pass)=(2,0), shift[0]=1), and lays out the AC
group sections per pass with the bracket-partitioned channels
(enc_modular.cc's per-pass `AddModularGroupImage`); the TOC carries
num_groups * num_passes AC entries. Float samples
(`encodeFloat --progressive`) and animations
(`encodeAnimation` with `.progressive = true`) go through the same path.

## 28. Validation (libjxl 0.11.2 cjxl/djxl — the field layouts this round
depends on are byte-identical in v0.11.2 and v0.12.0: SizeHeader,
ImageMetadata, CustomTransformData, Passes/GetDownsamplingBracket and the
toc/coeff_order permutation code all diff clean between the two versions;
`validation/xval_progressive.sh`)

| Direction | Result |
| --- | --- |
| cjxl `-d 0 -p` (4 images x efforts 1/2/5/7, incl. odd sizes, noise, multi-group) -> port decode == djxl | 16/16 pixel-exact |
| cjxl `--group_order=1` (multi-group) -> port decode == djxl | 2/2 pixel-exact |
| cjxl `-p --group_order=1` combined -> port decode == djxl | 2/2 pixel-exact |
| port `--progressive` (3 images x gss 0/1/3) -> djxl and self decode | 18/18 pixel-exact |
| cjxl `-p` APNG animation -> port `decode-anim` vs djxl APNG frames | 4/4 frames pixel-exact |
| port `encode-anim --progressive` -> djxl APNG + self | 4/4 frames pixel-exact (both) |
| port `--progressive` on PFM float input -> djxl PFM + self | values exact (both) |
| regression: plain / `-R 1` stills, JPEG transcode, animations, float samples | all pass |
| `zig build test` | **234 pass** (was 222): +1 bracket unit test (1/2/3/4-pass layouts), +1 Passes read/write roundtrip, +2 TOC permutation tests, +7 progressive roundtrips (single/multi-group, noise, odd, 16-bit gray, rgba, multi-DC-group), +1 progressive animation roundtrip |

---

# Round 8: encoder completion — the effort ladder and TOC permutation encoding

This round closes the two remaining encoder-side feature gaps against
libjxl v0.12.0: the cjxl effort ladder (`-e 1..10` — the slower tiers'
cost-based heuristics that were explicitly listed as unsupported, plus the
faster tiers' fixed trees) and the *encoder-side* TOC permutation
(`--group_order=1`, previously decode-only). Both are wired into every
encode path (stills, floats, animations, progressive frames, the JPEG
transcode).

## 29. Encoder TOC permutation: `--group-order 1` (was: decode-only)

**libjxl**: `cparams.centerfirst` (cjxl `--group_order=1`) makes
`PermuteGroups` (enc_frame.cc) reorder the AC-group sections
center-first — groups sorted by (Chebyshev distance from the central
group, rotated angle), the permutation Lehler-coded into the TOC by
`WriteTocPermutation` + `EncodePermutation` over the shared
kPermutationContexts histograms.

**Implemented** (`src/header/toc.zig`: `permuteGroups`,
`writeTocWithPermutation`):
- `permuteGroups` is a line-faithful port of `PermuteGroups`: the image
  center (cjxl defaults, no `--center_x/y`), the central group's center,
  the `side` rotation via `fmod(-atan2(...) + 5pi/4, 2pi) * 2 / pi`, and
  the per-group key (max(|dx|,|dy|), `remainder(atan2(dy,dx) + pi/4 +
  side*pi/2, 2pi)`), stable-sorted; the globals/DC head stays identity and
  every pass block carries the same inverse center-first order.
  One subtlety mattered for bit-parity: C `std::remainder` rounds the
  quotient **ties-to-even** — with `@round` (half-away) the angle of
  exactly ±pi flips sign and the ring rotates. `roundTiesToEven` fixes
  that; with it the emitted permutation arrays are **identical to cjxl's**
  on every tested geometry (see validation).
- `writeTocWithPermutation` ports `WriteTocPermutation`+`WriteTocSizes`:
  permutation-present bit, `encodePermutation` (already in
  coeff_order.zig for the JPEG custom orders — the same
  kPermutationContexts machinery), byte alignment, sizes in physical
  order; the section writers are permuted exactly like libjxl moves its
  `group_codes`.
- Wired into `encoder.writeFrame` (stills/floats/animations/progressive —
  multi-pass frames write per-pass blocks), `frame_encode.zig`
  (JPEG transcode) and the CLI (`encode`, `encode-anim`,
  `jpeg-transcode`; also `jxldbg --toc <file>` dumps the permutation for
  parity testing).

## 30. Encoder effort ladder: `--effort 1..10` (was: kSquirrel only)

**libjxl**: `JxlEncoderFrameSettingsSetOption(EFFORT)` maps effort e to
`SpeedTier(10-e)`; the tier changes the modular lossless heuristics in
enc_modular.cc (property sets, palette gates, the RCT candidate count,
`maybe_do_transform` reverts, the WP-mode search, the fixed trees of
ComputeTree) and `HistogramParams::ForModular` in enc_ans.cc.

**Implemented** (`encoder.zig`: `SpeedTier`/`TierParams`/`tierParams`;
`enc_transforms.zig`: `estimateWPCost`, `searchWpMode`,
`doTransformMaybe`; `encoder.zig`: `makeFixedTree`):
- Efforts 8/9/10 (kKitten/kTortoise/kGlacier): `maybe_do_transform` —
  palettes whose post-transform `EstimateCost` exceeds the pre-transform
  cost are undone (`doTransformMaybe` runs the recorded inverse and pops
  the transform, exactly libjxl's `t.Inverse(image)` + pop); the RCT
  search tries 9/19 candidates (the full 19-entry libjxl list);
  per-stream weighted-predictor mode search — `EstimateWPCost` (the 33
  cutoff contexts over the WP error property, hybrid-uint extra bits, the
  "unhealthy" overflow guard) over the five `PredictorMode` presets, the
  winning header serialized per group and used consistently in tree
  training (`TrainStream.wp_header`), tokenization and the GroupHeader;
  the 10/16-property training sets (128/256 quantized values, the libjxl
  node thresholds 75+14*tier, group-id property kept at tortoise/glacier)
  and the kBest/kLZ77/kOptimal histogram parameters.
- Efforts 1-6 (lightning..cheetah): the `MakeFixedTree` ports — kWPFixedDC
  (falcon/e3), kGradientFixedDC (thunder/e2), the single gradient leaf
  (lightning/e1) with the small-image height reduction and the
  >11-bit cutoff scaling; the global YCoCg replaces the local RCT search
  (the corrected `colorspace < 0 && (responsive || tier > kHare)` gate),
  no local palettes at cheetah and faster, the tightened property sets of
  hare/wombat, and the arbitrary-bpp palette cost estimate of the fast
  tiers.
- The default effort 7 keeps the kSquirrel heuristics; its property set
  now matches libjxl exactly (7 properties of `prop_order`, node
  threshold 117) and the pre-transform palette gate follows libjxl's
  `speed_tier <= kThunder || bits > 8` (the channel-palette pass now keys
  on `channel_colors_percent` alone, like `try_palettes`).

## 31. Latent bugs found by the new paths

- **kBest-clustering double free** (`enc_cluster.zig`): the merge
  compaction moved live histograms down with a shallow struct copy and
  left the moved-from slot aliasing the same `counts` buffer — the tail
  free then released it and `histogramReindex` freed it a second time.
  Only reachable with `clustering = kBest` (first enabled by efforts
  8-10); the compaction now empties the moved-from slots.
- **`quantizeAbsPixelPropCopy`/`quantizeAbsDiffPropCopy` leaks**
  (`ma_encode.zig`): the side-effect calls to the `...PropCopy` helpers
  discarded their returned threshold ArrayLists. Only reachable with
  properties 4-8 in the training set (the 16-property tortoise set).
- **`decode-anim` sidecar leak** (`main.zig`): the per-frame
  `allocPrint` duration lines were appended without freeing.

## 32. Tests

- `zig build test`: **250 pass** (was 234): +3 permuteGroups tests (the
  2x2 center-first order, the no-permutation single-group shape, and the
  bijection/identity-head/center-rank/per-pass-block invariants),
  +4 WP-mode tests (estimateWPCost sanity, searchWpMode argmin fidelity,
  the non-default-mode usefulness probe, the maybe-do-transform revert on
  a harmful palette, the 0-candidate RCT no-op), +8 roundtrips (the
  effort ladder over noise/gradient/16-bit-alpha, effort 8-10 responsive
  and progressive, group-order multi-group/multi-DC/progressive/effort-9
  combinations).

## 33. Validation (`validation/xval_effort.sh`, libjxl v0.12.0 cjxl/djxl,
105/105)

| Direction | Result |
| --- | --- |
| port `--effort 1..10` (3 images x 10 efforts) -> djxl + self decode | 60/60 pixel-exact |
| port `--effort 8-10` combos (-R 1, -p, --group-order, gss 0, palette 0) -> djxl | 5/5 pixel-exact |
| cjxl `-d 0 -e 8/9/10` -> port decode | 6/6 pixel-exact |
| port `--group-order 1` (3 images x 4 option combos) -> djxl + self | 24/24 pixel-exact |
| permutation parity: port `--group-order 1` vs cjxl `--group_order=1` | 8/8 geometries identical (incl. odd sizes, gss 0/1/2) |
| progressive 2-pass permutation parity vs cjxl | identical |
| port `jpeg-transcode --group-order 1` (20-file corpus) -> djxl byte-exact JPEG | 20/20 |
| cjxl `--group_order=1` transcode -> port `jpeg-untranscode` | 19/19 byte-exact (the 20th is the ICC file cjxl itself rejects) |
| float samples at efforts 8-10 -> djxl + self | values exact (both) |
| animation `--effort 9` / `--group-order` / combined -> self + djxl | frames pixel-exact |
| regression: default matrix (plain/-R 1/-p/palette 0/colorspace/gss 0+3, gray+RGB+alpha) | all pixel-exact |

## 34. Patches (reference patches, spec 18181-1 §6.10.3; was: missing)

The last big functional gap this port had versus the official libjxl:
**the patch dictionary**. Repeated image fragments (text, UI elements,
logos) are coded once in a patch reference frame and blended back at
their occurrences, which cjxl uses by default at effort >= 7
(`cjxl --patches`, libjxl `FindTextLikePatches` /
`FindBestPatchDictionary`). Before this round the port rejected
everything patch-shaped: `kPatches` flag files failed, no
`kReferenceOnly` frames existed, `--patches` did not exist.

**Implemented** (`src/patches/dictionary.zig`, `src/patches/enc_patches.zig`,
both written from scratch in the previous round but never wired in;
integration + encoder reference-frame path this round):

- *Decoder*: `decode()` runs a frame loop; `kReferenceOnly` frames are
  decoded and stored (float [0,1] planes, per-channel
  SingleFromSingle bit depths) into the 4-slot reference store with the
  `save_before_color_transform` flag; a last regular frame carrying
  `kPatches` reads its patch dictionary from the head of the DC global
  section (libjxl `ProcessDCGlobal` order: patches first, before the
  dequant DC bit) and blends it into the decoded channel planes with
  `PerformBlending` (kAdd/kReplace/kNone/mul/alpha-weighted/clamp math)
  after all transforms are undone and before the output assembly.
  `decodeFrameImage` gained the same support, so animations decode
  patch frames too (per-frame reference stores, pre-transform saves).
- *Encoder*: `EncodeOptions.patches` (`PatchOverride`, cjxl
  `--patches=-1|0|1`; default: search at effort >= 7 like
  FindTextLikePatches, `.on` forces it at effort >= 5, `.off` disables)
  with the libjxl enc_modular gate (integer input, <= 16 bits,
  resampling 1). The search (`findTextLikePatches`, the non-XYB
  branch: 4x4 screenshot-like seeds, background flood-fill, connected
  components, quantized fg-bg difference) and bin-packing
  (`packPatches`, grow-by-1.05 until it fits) run between
  `buildChannels` and the global transforms; the packed reference image
  is encoded as its own `kReferenceOnly` frame — signed modular planes
  (`InputImage.planes`, new: the patch content is a *difference* image,
  negative where a fragment is darker than its background, which no
  displayable `PixelBuffer` can carry) — saved into slot 3 before the
  color transform, appended byte-aligned just ahead of its main frame
  (libjxl `AppendByteAligned(special_frames)`); the dictionary
  positions are written to the DC global head; the content is
  subtracted from the main frame channels in the exact integer domain
  (libjxl's float subtraction + float_to_int is bit-equal there), so
  the decoder's kAdd blend reconstructs the input bit-exactly.
- *CLI*: `encode`/`encode-anim` `--patches -1|0|1` (both `--patches N`
  and `--patches=N` forms, like cjxl).

**Latent bugs found and fixed in the previously-unwired modules**
(the `SubtractFrom` port had never executed once):
- `PatchDictionaryEncoder::SubtractFrom`: read the patch content from
  the reference store (libjxl `reference_frames_`), not from the frame
  being encoded; one blending info per color group
  (`blendings[blending_idx]` for all color channels), like libjxl; no
  `clamp01`/range clamps on the reconstruction — the patch content is
  negative for dark-on-light fragments and must stay signed.

**Validation** (`validation/xval_patches.sh` +
`validation/xval_patch_regression.sh`, libjxl v0.12.0 cjxl/djxl):

| Direction | Result |
| --- | --- |
| port `--patches=1` (4 text-like images: RGB/RGB-alpha/16-bit) -> port decode | pixel-exact |
| port `--patches=1` -> djxl | pixel-exact |
| cjxl `-d 0 --patches=1` (efforts 7-10 default, 5-6 forced) -> port decode == djxl | 24/24 pixel-exact (identical patch sets: 195 positions, 11 references) |
| patch detection parity: port vs cjxl on the same image | identical dictionaries |
| sizes: port 357 B vs cjxl 362 B on the 256x256 text corpus | port smaller |
| port `-e 5/7` ladder with patches default (on at >= 7) -> djxl | pixel-exact |
| animations: port `encode-anim --patches=1` (2 frames) -> self + djxl APNG | frames pixel-exact |
| cjxl APNG `--patches=1` -> port `decode-anim` == djxl | frames pixel-exact |
| post-patch regression: 82 checks (options matrix, cjxl matrix, progressive/group-order/resampling, animation tail) | all pixel-exact |
| `zig build test`: 269 tests incl. 9 new patch tests (roundtrips, codestream shape: [kReferenceOnly slot 3 pre-transform] + [regular kPatches last], no-patch single-frame, effectiveness) | all pass |

New validation assets: `gen_patch_images.py` (text-like corpus),
`compare_ppm.py` (PNM/PAM exact-raster comparer), `make_apng.py`
(deterministic 2-frame APNG builder for cjxl animation input;
per-frame independent zlib streams, the layout libpng accepts).

---

# Round 10: float-sample (binary16) patches (vs. libjxl v0.12.0)

The last sample-format gap of the patch dictionary: libjxl's
`enc_modular.cc` gate for the patch search is
`metadata.bit_depth.bits_per_sample <= 16` — which does not mean
"integer up to 16 bits" but *any* format up to 16 bits per sample,
**including 16-bit float (binary16)**. cjxl's CLI cannot even write fp16
samples (no `--float16` flag), but the libjxl encoder API can
(`JxlEncoderAddImageFrame` with `JXL_TYPE_FLOAT16` +
`exponent_bits_per_sample = 5`), and its patch search runs there. The
port rejected the whole float domain before this round: the decoder
failed with `UnsupportedFloatSample` and the encoder gate returned
early on `.float` input.

## 35. fp16 reference patches, encoder and decoder

**Implemented** (on top of the §34 integer patch path):

- *Shared sample format* (`patches/dictionary.zig`): `SampleFormat`
  (bits / exp_bits / floating) plus the two conversions every patch
  site needs — `sampleToFloat` (integers scale by 1/maxval like
  `ConvertFromExternal`; float patterns go through the bit-exact
  `int_to_float` port) and `floatToSample` (integers: clamp01, x maxval,
  round-to-nearest-even, clamp; float patterns: `float_to_int`, which
  errors on values not exactly representable — the same failure libjxl
  reports from `enc_modular.cc`).
- *Decoder* (`codec/decoder.zig`): `storePatchReference` converts the
  reference frame's planes per channel — fp16 patch frames carry bit
  patterns, now turned into floats via `int_to_float` instead of the
  integer `v/maxval` scaling. `applyPatches` dropped the
  `UnsupportedFloatSample` rejection: the affected rows convert
  pattern→float, blend with the same `PerformBlending` math, and the
  write-back converts with `float_to_int` — exact for lossless files,
  since residual + content reproduces the original pattern bit-for-bit.
  Per-channel formats come from the metadata bit depths (color channels
  and extra channels each carry their own).
- *Encoder* (`codec/encoder.zig`): the `tryPatches` gate now follows
  libjxl exactly — `bits_per_sample <= 16` whatever the format, so
  binary16 (16/5) passes and fp32 (32 > 16) stays excluded, like
  libjxl. The search runs on the float view of the pattern planes (the
  actual sample values, exactly libjxl's float `Image3F` domain); the
  patch reference frame is written with the pattern width as the
  modular bit depth and inherits the codestream's float metadata;
  `subtractFrom` does the subtraction in float space and converts the
  residual back with `float_to_int`.
- *Search* (`patches/enc_patches.zig`): `findTextLikePatches` /
  `packPatches` take the `SampleFormat`. Float patches keep the raw f32
  difference bits in `fpixels`; `packPatches` converts them to the
  [bits]/[exp_bits] patterns of the reference image — the exact point
  where libjxl's patch-frame `float_to_int` fails on unrepresentable
  differences, so hostile inputs error out identically (after dedup and
  the size filters, matching libjxl's failure stage).
- *Animation decoder* (`codec/animation.zig`): float-sample animations
  are still out of scope (integer-only pipeline), but they are now
  rejected with `UnsupportedFloatSample` up front instead of silently
  scaling bit patterns into garbage.

**Behavior parity with libjxl v0.12.0** (all verified against a
reference build):

- fp16 text-like encode with patches is lossless and the file decodes
  in djxl value-exactly; on the 256x256 corpus the port's files are
  smaller than the API encoder's (384 B vs 430 B).
- Files produced by the libjxl API (patches on/off, efforts 5-9)
  decode identically in this port and in djxl.
- Hostile fp16 input (every sample fp16-exact but the glyph/background
  difference, 1 - 2^-13 = 8191 * 2^-13, needs 13 significant bits):
  both encoders fail the whole encode at default settings (libjxl:
  `float_to_int` "losing precision" inside the patch-reference-frame
  encode; the port: `FloatLosesPrecision` from `packPatches`), and both
  succeed with patches disabled.
- fp32 input never enters the patch search (32 > 16), same as libjxl.

**Validation** (`validation/xval_patches_float.sh` +
`gen_fp16_patch_images.py` + `compare_pfm.py`, 32/32 checks; reference
files produced with `scripts/make_fp16_patches.c` against the local
libjxl shared library — cjxl cannot write these files):

| Direction | Result |
| --- | --- |
| port `--float16 --patches=1` (RGB / gray / 640x400 multi-group) -> self + djxl | value-exact, patches shrink 694->384 B (RGB), 621->384 (gray), 2457->1141 (big) |
| port `--float16` effort ladder (5/6/7/9) -> djxl | value-exact; patches auto-on at >= 7 (384 < 1691 B at e5) |
| port `--float16 --patches=1` x options (group shifts 0/3, `-p`, `-p`+gss0, colorspace, `-e 10`) -> self + djxl | value-exact |
| libjxl API fp16 (patches 1/0, e5/e7/e9) -> port decode == djxl decode | identical output; the libjxl files are lossless (checked vs source) |
| hostile fp16: port `--patches=1` / default | encode fails (FloatLosesPrecision) — same as libjxl; `--patches=0` succeeds (both) |
| fp32 `--patches=1` | search skipped, single frame, roundtrip exact |
| regression: `xval_patches.sh` 43/43, `xval_patch_regression.sh` 82/82 | all pixel-exact |
| `zig build test` | 278 tests pass (was 269; +9 fp16 patch tests: roundtrips RGB/gray/default-effort/progressive+responsive, codestream shape, effectiveness, hostile failure, fp32 skip) |

---

# Round 11: lossy VarDCT patches (vs. libjxl v0.12.0)

The VarDCT half of the patch dictionary — the last piece of the
`--patches` feature this port did not implement. In libjxl the lossy
patch path lives in `enc_heuristics.cc` (`LossyFrameHeuristics`:
`FindBestPatchDictionary(opsin, ..., is_xyb=true)` on the raw XYB opsin
image, then `PatchDictionaryEncoder::SubtractFrom` before gaborish) and
on the decoder side in the render pipeline (`dec_cache.cc` order:
gaborish -> EPF -> **patches** -> upsampling -> XYB-to-linear). This
round adds the whole carrier path around it — the port had no
general-purpose lossy VarDCT at all (only the JPEG-transcode subset):

## 36. Lossy VarDCT frames with patches (encoder + decoder)

**New modules**:

- *`vardct/opsin.zig`* — the XYB color space: `linearRgbToXyb`
  (`enc_xyb.cc` OpsinAbsorbance + cube roots + the `(m0-m1)/2` mixing)
  and `xybToLinearRgb` (`dec_xyb-inl.h` XybToRgb with the spec inverse
  matrix, FMA chains preserved), the exact sRGB EOTF pair, the frozen
  matrices/biases of `cms/opsin_params.h` and `kDefaultQuantBias`.
- *`vardct/transform_lossy.zig`* — the spec "scaled" DCT-8 pair
  (`dct_for_test.h` convention: DC = block mean, blocks in the JXL
  transposed layout `block[8u+v]`), the gaborish filters (decoder: the
  normalized 3x3 kernel of `stage_gaborish.cc` with mirror borders;
  encoder: the 5x5 `GaborishInverse` kernel of `enc_gaborish.cc` with
  the WeightsSymmetric5 tap layout of `convolve_symmetric5.cc`),
  `AdjustQuantBias` (`quantizer-inl.h`), and the default Libshroom
  DCT-8 quant weights (`DequantMatricesLibraryDef::DCT` bands through
  `GetQuantWeights` — with libjxl's `FastPowf` ported
  operation-for-operation so the computed table matches djxl's).
- *`vardct/lossy.zig`* — the frame encoder and pixel decoder:

**Encoder** (`encoder.encodeLossy`, CLI `encode -d D`, cjxl `-d`):
sRGB integer RGB input -> linear -> XYB opsin planes -> patch search
(`findTextLikePatchesXyb`: the is_xyb=true branch — XYB similarity
weights {30,3,1}, quantization steps {0.01615, 0.08875, 0.1922}) ->
`packPatchesXyb` (bin-packing + the `enc_modular.cc` XYB modular
quantization: the distance-scaled `enc_factors {65536/(1+23d),
4096/(1+14d), 4096/(1+14d)}` F16-round-tripped like the DequantDC
field, the [Y, X, B-Y] channel order, `trunc(v*factor + 0.5)` rounding)
-> float kAdd subtraction on the opsin planes -> gaborish compensation
-> per-block DCT-8 with DC split off (`AddVarDCTDC` quantizer:
`InitialQuantDC`, `Quantizer::ComputeGlobalScaleAndQuant` +
`SetQuant`'s constant quant field q = 0.79/d — libjxl's simple branch,
not Butteraugli) -> AC quantization against the Libshroom weights,
serialized as a **RAW quant table** (den 2^-16, exactly representable in
F16). The patch reference frame is a `kReferenceOnly` modular XYB frame
(slot 3, saved before the color transform, custom DequantDC) carrying
the [Y,X,B-Y] planes; the main frame is kVarDCT/XYB with `kPatches`,
gaborish on, EPF off, adaptive DC smoothing on, zero-base CfL DC header
(no chroma-from-luma — legal, simpler, and the file stays djxl-valid).
Coefficients reuse the transcode machinery (orders, contexts, ANS).

**Decoder** (`lossy.decodeLossyFrame`, wired into `codec/decoder.zig`):
DC global (patch dictionary first) -> DC groups (VarDCTDC with the
CfL-DC-aware `DequantDC` of `compressed_dc.cc`, ACMetadata with the
CfL maps / ACS / quant field / EPF sharpness) -> `AdaptiveDCSmoothing`
-> AC global (RAW or all-default library tables, custom orders,
histograms) -> AC groups (8x8 `DecodeACVarBlock` reuse) -> dequant
(`DequantBlock`: bias correction, per-channel qm multipliers
`pow(1/1.25, qm_scale-2)` of `dec_cache.h`, CfL restore from the
dequantized Y block) -> DC -> IDCT-8 -> gaborish -> **patches**
(`PatchDictionary.applyToFloatImage`, the render-pipeline stage order)
-> XYB-to-linear. Output: sRGB-encoded PNM (exact inverse EOTF) or
`--linear` PFM. The frame-loop now also accepts the XYB modular patch
reference frames ahead of the VarDCT frame (`storePatchReference`
reconstructs X = ch1*dcq, Y = ch0*dcq, B = (ch2+ch0)*dcq from the
frame's own DequantDC — `ModularImageToDecodedRect`).

**Bug fixes in shared code found by the new paths**:
- `LoopFilter.read` hardcoded `nonserialized_is_modular = true`: VarDCT
  frame headers misparsed (the `epf_sharp_custom` bit and the modular
  sigma F16). Now threaded through like libjxl.
- The modular DC global now parses custom DequantDC values (needed by
  the XYB patch reference frames; everything else wrote all-default).

**Restrictions** (documented): RGB input only (no gray/alpha lossy),
DCT-8 only, EPF off, no noise/splines/upsampling, single pass. Default
cjxl lossy output (varblocks > 8x8, EPF, adaptive quantization) is
rejected with `UnsupportedFrameFeatures`; the DCT-8-only cjxl subset
(`cjxl -d D -e 1 --epf 0 [--gaborish 0] [--patches=1]`) decodes.

**Validation** (`validation/xval_lossy_patches.sh`, 30/30; libjxl
v0.12.0 cjxl/djxl, linear PFM compared with
`djxl --color_space=RGB_D65_SRG_Rel_Lin`):

| Direction | Result |
| --- | --- |
| port `-d 0.5/1/3 --patches=1` (256x256, 777x403 multi-group) -> port decode == djxl | max abs diff <= 1.6e-5 (float noise; identical pipeline) |
| port `--patches=0` (no-patch negative) -> djxl | same agreement |
| port 16-bit `-d 1 --patches=1` -> djxl | same agreement |
| port patches effectiveness | 1348 vs 14396 B (256x256, -91%), 1749 vs 16471 B (multi-group, -90%), 1278 vs 5249 (d=3, -76%) |
| 8-bit PPM port vs djxl (djxl dithers) | max +-1 LSB, 0 pixels beyond |
| cjxl `-d 1 -e 1 --epf 0` files (--patches=0/1, --gaborish 0/1) -> port decode == djxl | max abs diff <= 4.9e-6 |
| default cjxl lossy (varblocks+EPF) | rejected (documented restriction) |
| regression: `xval_patches.sh` 43/43, `xval_patch_regression.sh` 82/82, `xval_effort.sh` (62 checks run) all pass | no regressions |
| `zig build test` | 292 tests pass (was 285; +7 lossy tests: gradient quality, patch roundtrip exactness, codestream shape, effectiveness, gray/alpha/distance rejections, distance monotonicity, linear output) |

---

# Round 12: the lossy VarDCT render-pipeline completion (vs. libjxl v0.12.0)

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

# Round 13: the full VarDCT pixel decoder — varblocks (vs. libjxl v0.12.0)

The last big decode-side restriction of the lossy path: the port's VarDCT
pixel decoder was **DCT-8-only** — every cjxl-produced default lossy file
(varblocks, adaptive quantization, EPF) was rejected with
`UnsupportedVarDct`. This round ports the whole varblock machinery: the 27
AC strategies, their transforms, natural coefficient orders, quant tables
and entropy contexts, so **default cjxl lossy files now decode
pixel-exactly** (float-noise agreement with djxl).

## 40. `ac_strategy.zig` (new): the AC strategy image

Port of `ac_strategy.h/cc`: the 27-strategy `AcStrategyType` enum (the raw
values the ACMetadata stream carries), `AcStrategy` with the
covered-blocks/log2 LUTs, and `AcStrategyImage` — one `(type << 1) |
is_first` byte per 8x8 block with 0xFF as the not-yet-set sentinel, so a
varblock marks every covered position (the `!IsFirstBlock()` skip of the
libjxl group loop). `computeNaturalCoeffOrder` ports `CoeffOrderAndLut`
verbatim: the zig-zag generalized to a cx*8 x cy*8 grid that discards the
lines not multiple of the cx/cy ratio. The coefficient layout it implies
(short axis as the array's row stride: `u*H+v` when W <= H, `v*W+u`
otherwise) is exactly what the varblock transforms consume.

## 41. All-strategy transforms (`transform_lossy.zig`)

- `scaledIdct`/`scaledDctForward`: the generic orthonormal-basis scaled
  DCT pair of every block size (mathematically `ComputeScaledIDCT`/
  `ComputeScaledDCT`; bit-identical to the existing DCT-8 port at 8x8 —
  unit-tested).
- `transformToPixels`: the `TransformToPixels` dispatch — plain scaled
  IDCTs for every DCT size up to 256x256 and the special arrangements:
  `IDENTITY` (2x2 arrangement of 4x4 sub-predictions with the shared-DC
  residual sum), `DCT2X2` (the `IDCT2TopBlock` chain), `DCT4X4`
  (2x2 of scaled 4x4s from the shared DCs), `DCT4X8`/`DCT8X4` (two
  sub-blocks from dcs[0]/dcs[1]), `AFV0-3` (`AFVTransformToPixels` with
  the `k4x4AFVBasis` corner IDCT and the two flipped sub-blocks).
  One port bug found by the cjxl cross-validation and fixed: the AFV
  4x4 sub-block's x offset is `(afv_x == 1 ? 0 : 4)` — writing it at 0
  for afv_x=0 corrupted the even-column half of AFV0/AFV2 blocks (the
  error bled one block out through EPF; the bleed initially looked like
  DCT2X2/16x16 failures).
- `lowestFrequenciesFromDC`: the `ReinterpretingDCT` DC -> LLF fill for
  every multi-block size, with the `DCTResampleScales<N/8, N>` tables.
- A latent overflow fixed: `scaledDctForward`'s internal `[1024]f32` scratch
  could not hold 64x64+ grids; it now takes caller scratch (a [1024]f32
  suffices for the 32x32-block DC grids the LLF path uses).

## 42. The full `DequantMatrices` (`quant.zig`)

- `kAcStrategyToQuantTableMap`, the per-table flat offsets and the
  per-strategy offset table (libjxl's `table_offsets_`).
- All 17 library (Libshroom) table parameters
  (`DequantMatricesLibraryDef`): DCT-8, IDENTITY, DCT2X2, DCT4X4,
  16x16/32x32/8x16/8x32/16x32/4X8, AFV, 64x64/32x64/128x128/64x128/
  256x256/128x256 families.
- `QuantEncoding` parse: every codestream mode (library, ID, DCT2, DCT4,
  DCT4X8, AFV, DCT, RAW) with the F16 `*64` seed scaling — cjxl default
  files carry custom DCT-band/AFV/DCT2 tables for the strategies in use,
  which the old RAW-or-default-only reader rejected.
- `ComputeQuantTable`: the weight builders per mode (`GetQuantWeights`
  with the FastPowf `InterpolateVec` arithmetic, `GetQuantWeightsDCT2`,
  the 4x4/4x8 upscales, the AFV corner/4x8/4x4 assembly) and the 1/weights
  dequant values.
- `EnsureComputed(used_acs)`: only the tables of used strategies are
  computed; `DequantMatrices.matrix(kind, c)` serves the per-strategy
  slices the group loop dequantizes with (CfL from the dequantized Y
  applies per coefficient across the whole varblock, `DequantLane`
  semantics).

## 43. Coefficient orders and entropy contexts

- `decodeCoeffOrdersGeneral`: the full `DecodeCoeffOrders` — the 13 order
  buckets shared via `kStrategyOrder`, natural orders materialized for the
  used strategies (`used_acs`), custom Lehmer-coded permutations decoded
  (and discarded) for unused-but-transmitted buckets, all against the flat
  `kCoeffOrderMaxSize` order array.
- `decodeACVarBlock` generalized to varblocks: `size = covered*64`
  coefficients in the strategy's layout, the LLF head
  (`covered_blocks` natural-order positions) skipped in the scan, the
  nzeros prediction context rows filled over the whole covered rectangle
  with the per-varblock average, `ctx_offset` for multi-set AC histograms,
  and the block context keyed by the strategy's order bucket
  (`kStrategyOrder[raw]`) and the varblock's qf value.

## 44. The lossy decoder rework (`lossy.zig`)

- **ACS parse** (`DecodeAcMetadata`): the acs/qf channel entries carry one
  value per *varblock* (top-left position); covered positions are skipped,
  validated (`IsRawStrategyValid`, no overlap through the sentinel image,
  no AC-group or DC-rect overflow) and accumulated into `used_acs`.
- **qf field**: filled only at varblock top-left positions (1 + clamp).
- **AC global**: `DequantMatrices` read + `EnsureComputed`,
  `num_histograms` decoded (1 + bits; **multi-set AC histograms
  supported**) and `decodeCoeffOrdersGeneral` over `used_acs`; the AC
  histograms cover `num_histograms * NumACContexts` contexts.
- **AC groups**: the `histo_selector_bits` per-group histogram selector
  read ahead of the ANS stream, the varblock loop (`bx += llf_x`,
  `!IsFirstBlock` skip), per-channel coefficient decode, dequant with the
  strategy's table + x/b qm multipliers, CfL, `LowestFrequenciesFromDC`
  from the (smoothed) DC grid, `TransformToPixels` and clipped pixel
  writes. Scratch buffers sized for the largest varblock (32x32 blocks).
- **DC extra precision** (`DecodeVarDCTDC`): the 2-bit
  `extra_precision` scales the DC dequant step by 1/(1<<ep) (DequantDC's
  `mul`); adaptive DC smoothing keeps the unscaled MulDC factors exactly
  like dec_frame.cc.
- **DC buckets from the raw quantized ints** (bug fix): the threshold-scan
  buckets are now computed from the VarDCTDC channel ints before the CfL
  reconstruction, like libjxl's `DequantDC` — the previous float
  round-trip was wrong whenever the CfL DC base correlations are nonzero
  (cjxl default lossy files).
- **`has_tree == 0` frames** supported: per-stream local MA trees (cjxl
  writes this shape on multi-group default-lossy encodes).
- **`all_default` frame headers** (`FrameHeader.read`): the full
  `visitor->SetDefault()` default set — VarDCT regular frame, XYB, x_qm 3
  / b_qm 2, 1 pass, LoopFilter gab+epf_iters 2, is_last — the header
  cjxl writes when every field matches the defaults.
- **Double-free fix**: `decodeLossyFrame`'s `errdefer`+`defer` pairs
  double-freed `qf_field`/`quant_dc_buckets`/`dc`/`xyb` on the error path
  (a pre-existing bug masked by the DebugAllocator crash on any
  post-allocation rejection); single `defer`s now handle both paths.

## 45. EPF sigma for varblocks (`epf.zig`)

`computeSigma` (general `ComputeSigma`): non-first covered positions are
skipped, and each varblock fills the sigma of its whole covered rectangle
from its top-left quant value and each covered position's own sharpness.

## 46. Validation (`validation/xval_varblocks.sh` + `make_streaming.c`)

| Direction | Result |
| --- | --- |
| cjxl `-d 0.5/1/2/5` x 7 images (photo/edges/text/odd/gray/16-bit/smooth) -> port == djxl | 28/28 pixel-exact (max diff 1.4e-6..7.5e-6) |
| cjxl `-d 1 -e 1..10` (photo, edges) -> port == djxl | 14/14 pixel-exact |
| cjxl `--epf 0..3` with varblocks -> port == djxl | 4/4 pixel-exact |
| cjxl `--resampling 2/4`, `--photon_noise_iso`, combos, odd sizes -> port == djxl | 5/5 pixel-exact |
| cjxl `--patches=1` (lossy patches + varblocks) -> port == djxl | 1/1 pixel-exact |
| streaming-API files (`JXL_ENC_FRAME_SETTING_BUFFERING=2`; num_histograms=4, produced by `make_streaming.c`) -> port == djxl | 2/2 pixel-exact |
| port `-d 1` self roundtrip + djxl decode | 2/2 |
| **Total** | **56/56** |
| regression: xval_lossy_pipeline 48/48, xval_lossy_patches 28/28 (F check updated: default cjxl lossy now decodes == djxl), xval_patches 43/43, xval_patch_regression 82/82, xval_jpeg_cfl 160/160, xval_regression 85/85, xval_icc 14/14, xval_float 96/0, xval_effort 43/0, xval_progressive 42/0, xval_anim_decode/encode | all pass |
| `zig build test` | **320 tests pass** (was 308): +4 ac_strategy (LUTs, image roundtrip, natural-order permutation + LLF head, DCT-8 parity with the old zig-zag port), +2 dequant-matrices (library values match the DCT-8 port; all-strategy compute sanity), +2 general coeff orders (natural fills incl. 256x256; DCT-8 custom stream parity), +4 transforms (scaled DCT roundtrips of every size, scaledIdct == dct8Inverse at 8x8, transformToPixels roundtrips, lowestFrequenciesFromDC) |

Also fixed in this round: `scaledDctForward`'s scratch overflow (41), the
stale build/test paths in the older validation scripts (the reference
cjxl/djxl location and the port path are now `ROOT`-relative; the scripts
run from any checkout), and `envIsSet` (dead code that used a removed
std API; replaced with a `debug_acs` module flag).

**Remaining documented restrictions** (the lossy *encoder* keeps its
DCT-8-only search — libjxl's `enc_ac_strategy.cc` varblock heuristics are
the not-ported piece): encode-side varblocks/adaptive quant, chroma-
subsampled lossy decode (the pixel path is 444-only), splines, kDCFrame
progressive DC, multi-pass lossy.

---

# Round 14: progressive lossy VarDCT (kDCFrame + multi-pass AC)

`cjxl -d D -p` (and `--progressive_dc`, `--qprogressive_ac`,
`--progressive_ac`) files were rejected with `UnsupportedFrameFeatures`
(frame.zig rejected the `kUseDcFrame` flag; the still decoder rejected the
`kDCFrame` frame type; `decodeLossyFrame` rejected `num_passes != 1`) —
and the encoder could not write any of it. Since `-p` auto-enables
`progressive_dc=1` for lossy input (cjxl_main.cc), **every** progressive
lossy file of cjxl was undecodable. This round implements the whole
feature, both directions.

## 47. The DC-frame store and the kDCFrame decode (`codec/decoder.zig`)

- `lossy.DcFrames` (`[4]?DcFramePlanes`): the port of
  `PassesDecoderState::SharedStorage::dc_frames[4]`. A level-L `kDCFrame`
  writes its output into `dc_frames[L-1]`; a frame with `kUseDcFrame`
  reads its DC from `dc_frames[its own dc_level]` (passes_state.cc
  `shared->dc = &dc_frames[dc_level]`, the level-4 rejection included).
- A `kDCFrame` decodes at `DivCeil(image, 8^dc_level)` pixels
  (`ToFrameDimensions`; the level-2 frame of `--progressive_dc 2` is
  1/64-res) — its own TOC geometry, group size and passes.
- **Modular DC frames** (cjxl's `--progressive_dc 1` innermost shape, and
  the single DC frame `-p` writes): decoded with the existing
  `FrameDecoder` channel path (any group size, transforms and the
  3-pass squeeze/progressive shape cjxl's inherited `progressive_mode`
  produces in the DC frame itself), then converted to the XYB DC grid
  exactly like `ModularImageToDecodedRect`: X = ch1·dcq, Y = ch0·dcq,
  B = (ch2+ch0)·dcq with **this frame's** DequantDC values (its DC
  global carries the custom F16 steps).
- **VarDCT DC frames** (the level-1 frame of `--progressive_dc 2`):
  `decodeLossyFrame` with `out_xyb = true` — the frame's render pipeline
  ends before the color conversion, and the raw XYB planes become the DC
  grid (dec_cache.cc's `GetWriteToImage3FStage` position). Such frames
  carry `kUseDcFrame` themselves and take their own DC from
  `dc_frames[dc_level]`.
- The still-decode loop keeps the store alive across frames (like the
  patch reference store) and skips the frame bytes in the main reader.

## 48. kUseDcFrame main frames (`vardct/lossy.zig`)

`decodeLossyFrame` grew a `dc_frames` parameter and the kUseDcFrame path:

- The DC planes are taken verbatim from `dc_frames[dc_level]` (dimension
  check against the frame's block grid; passes_state.cc semantics).
- The DC group sections carry **no VarDCTDC payload** — dec_frame.cc
  `ProcessDCGroup` skips `DecodeVarDCTDC` entirely (the 2-bit
  `extra_precision` lives inside it), the ModularDC streams are empty
  (zero bits, `DecodeGroup`'s `gi.channel.empty()` early return), so the
  section starts directly with the ACMetadata count.
- `quant_dc` stays zero-filled (`ZeroFillImage` of passes_state.cc): the
  AC block contexts all see DC bucket 0, symmetric with the encoder.
- Adaptive DC smoothing is skipped (`FinalizeDC`'s third condition).

## 49. Multi-pass AC decode (`vardct/lossy.zig`, `vardct/ac_coefficient.zig`)

- **AC global**: `num_histograms` is read once, then one
  `used_orders` + `DecodeCoeffOrders` + `DecodeHistograms` group per pass
  (the exact `ProcessACGlobal` loop) — per-pass coefficient orders,
  histogram codes and context maps.
- **AC groups**: one section per `(pass, group)` (`toc.acGroupIndex`),
  each with its own histogram selector and ANS reader, and a per-pass
  nzeros cache (`GroupDecCache::num_nzeroes[i]`). The passes are decoded
  interleaved per varblock into one accumulator block — the order within
  a pass's reader/nzeros state is what matters, and it matches the
  encoder's tokenization order.
- **`decodeACVarBlock`** gained the `shift` parameter of
  `GetBlockFromBitstream` (`shift_for_pass`): the decoded magnitude is
  shifted on the unsigned pattern exactly like libjxl
  (`(magnitude ^ (neg_sign - 1)) << shift` before the ptrdiff_t cast,
  wrapping semantics preserved via `std.math.shl`) and **accumulated**
  (`block[order[k]] += coeff`). Pass 0 of qprogressive codes the halved
  values; pass 1 the residual low bits; progressive's three passes code
  the 2x2 / 3x3 / full coefficient corners (SplitACCoefficients' corner
  semantics — the coefficient-set restriction is implicit in which
  positions the encoder left non-zero).

## 50. The encoder side

- **The DC frame** (`codec/encoder.zig::writeDcFrameXyb`): the quantized
  DC integers as a level-1 modular XYB frame at `xsize_blocks x
  ysize_blocks` — the [Y, X, B−Y] planes carry `data.dc` (B as
  `qb − qy`, integers exactly like the modular-XYB int space), and the
  frame's DequantDC carries the DC dequant steps round-tripped through
  the F16 grid (`F16(step·128)/128`, the `DequantMatricesSetCustomDC`
  round trip). Every decoder therefore reconstructs exactly
  `{X=qx·stepX, Y=qy·stepY, B=qb·stepB}` — the same grid the main
  frame's coefficients were quantized onto, so progressive DC costs no
  DC accuracy vs. the single-pass shape (only the skipped adaptive DC
  smoothing differs; measured: ≤ 1 LSB on the roundtrip tests).
  The frame carries the kDCFrame header shape (no blend/animation/
  save-as-reference fields, `dc_level = 1`, no loop filter — libjxl's
  DC-frame cparams force gaborish/epf off) and the smallest group size,
  like cjxl's.
- **kUseDcFrame main frame**: `FrameFlagsFromParams`' flag, no VarDCTDC
  streams and no `extra_precision` bit in the DC groups.
- **Progressive AC** (`ProgressiveAc` options): the port of
  `SplitACCoefficients` specialized to 8x8 blocks — the pass table of
  both modes (`progressive_passes_dc_vlf_lf_full_ac` 3-pass (2,3,8) for
  `-p`/`--progressive-ac`, `progressive_passes_dc_quant_ac_full_ac`
  2-pass (8, shift 1) for `--qprogressive-ac`), `shift_right_round0` on
  negatives, the residual hand-off between shifted passes, and the
  `InitPasses` header fields (shifts, `num_downsample`,
  `downsample[]`, `last_pass[]` — cjxl's exact 3-pass values {4,2}/{0,1}
  and 2-pass {2}/{0}).
- Tokenization runs per pass over the split planes with per-pass nzeros
  caches; the AC global writes one orders+histogram group per pass (the
  shared learned orders are reused for every pass); the AC group
  sections are written per (pass, group) with each pass's entropy code;
  the TOC accounts `num_passes × num_groups` sections.
- CLI: `-d D -p` maps to `progressive_dc + progressive_ac(.progressive)`
  (cjxl's `-p` semantics for lossy input), plus explicit
  `--progressive-dc 0|1`, `--progressive-ac`, `--qprogressive-ac`.

## 51. Validation (`validation/xval_progressive_lossy.sh`, 85 checks)

| Direction | Result |
| --- | --- |
| cjxl `-d 0.5/1/2/3 -p` x photo/edges/odd/rgb16 → port == djxl | 26/26 float-noise (≤1.4e-5) |
| cjxl `--progressive_dc 1` / `--progressive_dc 2` (2-level pyramid) → port == djxl | 8/8 |
| cjxl `--qprogressive_ac` / `--progressive_ac` → port == djxl | 8/8 |
| cjxl `-p` with `--epf`, `--resampling`, `--photon_noise_iso`, `--patches=1`, `-e 1/10` → port == djxl | 11/11 |
| cjxl 2200x1600 multi-DC-group `-p` / `--progressive_dc 2` → port == djxl | 2/2 |
| port `-d D -p` / `--progressive-dc 1` / `--qprogressive-ac` / `--progressive-ac` x 4 images → djxl == port | 36/36 (djxl accepts every file) |
| port extreme distances (0.3, 15) + patches+`-p` combo on 2200x1600 → djxl == port | 3/3 |
| regressions: plain `-d` / `--epf 3` / `--resampling 2` both directions | 12/12 |
| **Total** | **85/85** |
| regression suites: xval_varblocks 54/54, xval_lossy_pipeline 48/48, xval_progressive (lossless) 42/42, xval_lossy_patches 28/28 | all pass |
| `zig build test` | **327 tests pass** (was 320): +7 — the DC-frame codestream shape (kDCFrame + kUseDcFrame), progressive-DC roundtrip vs the plain encode (≤ 3 LSB), the `-p` 3-pass header fields, the qprogressive 2-pass header fields, multi-pass AC roundtrips == single-pass bit-exact, `-p` multi-group roundtrip, `splitAcCoefficients` split+accumulate == original (both modes, negative values) |

Also in this round: `jxldbg --frames` now walks TOC permutations and
kDCFrame geometries (it previously failed on every `--group_order`/`-p`
file), and `tests_lossy.frameInfos` gained the DC-frame/per-pass fields.

**Remaining documented restrictions** (the lossy *encoder* keeps its
DCT-8-only search — libjxl's `enc_ac_strategy.cc` varblock heuristics are
the not-ported piece): encode-side varblocks/adaptive quant, chroma-
subsampled lossy decode (the pixel path is 444-only), splines, and the
encoder's level-2 DC frame (`--progressive_dc 2` is decode-only in the
port; the decoder handles the full 4-level pyramid).

## N+1. Bit-level I/O delegated to the `bitio` package

**Before**: `src/base/bit_io.zig` was a self-contained port of libjxl
`dec_bit_reader.h` / `enc_bit_writer.h` — its own 64-bit accumulator,
refill, skip and writer logic.

**Implemented**: the accumulator mechanics now live in the `bitio`
dependency (`zig-bitio` 0.2.0, path dependency `../zig-bitio`);
`base/bit_io.zig` is a thin adapter that keeps the libjxl semantics on
top (silent zero-padded overread flagged by `close()` /
`allReadsWithinBounds()`, `skipBits` section skipping, growing
zero-padded writer buffer). The public API (`BitReader`, `BitWriter`,
all method signatures) is unchanged — no call sites were touched.

What was contributed back to bitio for this:
- bulk refill with the libjxl overlap trick: optional Source protocol
  methods `peekU64LE` / `advanceBytes` let `FastBitReader` refill with a
  single little-endian 64-bit load (`acc |= le << cnt` is OR-idempotent
  for the overlap; `cnt |= 56` mirrors `bits_in_buf |= 56`);
- `PaddedSliceSource`: reads past the end of the stream return zeros and
  never fail — the codec flags the overshoot itself via `bitPosition()`,
  exactly like `BitReader::Close`;
- `peekBitsPadAny(n)` runtime-width zero-padded peek (1..56) and
  `FastBitWriter.flushReady()` (drain without aligning);
- counters widened `u7` -> `usize` (byte-sized counters cost up to 3x on
  x86 due to partial-register stalls) and a `discard(64)` shift-UB fix.

**Benchmarks** (ReleaseFast, single core, 8 MiB payload, mixed widths
1..56 — the adapter replaces the previous port one-to-one):
- read, runtime widths: 2.3 -> 2.9 GB/s (+21%)
- read, comptime widths: 1.58 -> 1.62 GB/s (=)
- read, single bits: 0.12 -> 0.35 GB/s (2.9x, the ANS/entropy hot path)
- write, growing buffer: 0.40 -> 0.62 GB/s (+53%)

**Validation**: the full suite (327 tests: modular roundtrips, ANS stress,
ICC, patches, animations, lossy VarDCT, JPEG transcode) passes bit-exactly
in Debug and ReleaseFast.

## N+2. Package split: `jxl-bits` + `jxl-entropy` (was: one monolithic module)

**Before**: everything lived in a single `jxl` module; `src/base/` (bit I/O,
field coders) and `src/entropy/` (ANS + prefix coding) were plain directories,
and `src/base/fields.zig` imported `src/entropy/ans_common.zig` for
`HybridUintConfig` — an upward dependency from the leaf layer into the entropy
layer.

**Implemented**:
- `jxl-bits/` — new leaf package (9 files: `bit_io` (the bitio adapter from
  §N+1), `bits`, `common`, `dither`, `fast_math`, `fields`, `float_convert`,
  `hybrid_uint`, `nlee`). Depends only on `bitio` + the standard library;
  its own `build.zig` / `build.zig.zon` / `src/root.zig`; tests runnable in
  isolation via `zig build test` (26 tests).
- `jxl-entropy/` — new package (9 files: `ans_common`, `dec_ans`,
  `dec_huffman`, `enc_ans`, `enc_huffman`, `enc_cluster`, `enc_context_map`,
  `enc_lz77`, `rans`). Depends only on `jxl-bits` via a path dependency;
  tests runnable in isolation via `zig build test` (22 tests).
- Layering fix: `HybridUintConfig` moved down into
  `jxl-bits/src/hybrid_uint.zig` (pure math, no ANS tables);
  `ans_common.zig` re-exports it for compatibility, and `fields.zig` now
  imports it locally — the leaf layer no longer reaches into entropy.
- All cross-package imports became module imports: `@import("../base/X.zig")`
  → `@import("bits").X`, `@import("../entropy/Y.zig")` → `@import("entropy").Y`
  across the whole tree; the compiler now enforces the layer boundaries
  (no file can `@import` across a package boundary).
- The main `build.zig.zon` declares both packages as path dependencies and
  the main `build.zig` wires `bits` / `entropy` modules into the `jxl`
  library module; `src/root.zig` re-exports them, so the public API
  (`jxl.base.BitReader`, `jxl.entropy.dec_ans`, ...) is unchanged.
- `bench_bitio.zig` now takes `bit_io` through the `jxl` module (the
  `src/base/` path is gone) and masks benchmark values to the written width
  (the jxl `BitWriter` asserts on out-of-range bits, the raw bitio writer
  masks — the bench only worked before by accident of not being run in
  Debug).

**Validation**: `zig build test` in each package (26 + 22) and in the root
project — 282 tests pass (entropy/base tests now run in their own packages);
lossless encode→decode roundtrip is bit-identical, the lossy path, `jxldbg`
and `zig build bench-bitio` work unchanged.

## N+3. Package split: `jxl-modular` + per-package technical READMEs

**Before**: `src/modular/` (MA trees, predictors, transforms, group streams)
was part of the monolithic module; the three leaf layers had no package-level
documentation.

**Implemented**:
- `jxl-modular/` — new package (15 files: `common`, `options`, `image`, `ma`,
  `ma_encode`, `context_predict`, `stream`, `symbol_reader`, `hybrid_uint`,
  `prefix_code`, `rng`, `transforms`, `enc_transforms` + the two modular
  test suites). Depends only on `jxl-bits` + `jxl-entropy` via path
  dependencies; tests runnable in isolation via `zig build test` (65 tests —
  the codec's `zig build test` count dropped 282 → 222 because the modular
  tests moved into the package).
- Revived dead tests: `tests_roundtrip.zig` was never referenced by the
  monolith's test root, so its compile error (`hybrid_uint.Token` — the
  type is nested in `HybridUintConfig`) had gone unnoticed. Fixed the
  reference; the whole `.variable` trained-tree roundtrip now runs.
- Real bug found by the revived test (prefix codes): `writePrefixCodeHeader`
  chose the Brotli *simple code* representation whenever ≤ 4 symbols had
  nonzero lengths, but a simple code is only valid for the exact length
  shapes (1,1) / (1,2,2) / (2,2,2,2) / (1,2,3,3) and the decoder assigns the
  shortest code to the *first written symbol*. A trained tree with symbol
  lengths (1,2,3,3) was written as an all-2-bit simple code — the decoder
  desynchronized from the first symbol (`InvalidPredictor`). Fixed: symbols
  are now emitted in (length, id) order, the length shape is validated, and
  shapes that don't fit a simple code (or NSYM=4 with lengths (1,2,3,3),
  which sets the fifth-symbol bit) fall back to the complex code. The full
  trained-tree roundtrip test passes.
- Technical `README.md` for each package (`jxl-bits`, `jxl-entropy`,
  `jxl-modular`): file map, key API, dependency graph, build/test usage,
  `build.zig.zon` snippets, libjxl correspondence, and layering notes.
  The root README's Layout section now shows the package tree.

**Validation**: 26 + 22 + 65 + 222 tests pass (4 `zig build test` runs);
lossless encode→decode roundtrip bit-identical; no upward imports across
package boundaries (compiler-enforced).

## N+4. Package relocation: `modules/` directory (was: packages at repo root)

**Before**: the three packages lived at the repository root as
`jxl-bits/`, `jxl-entropy/`, `jxl-modular/`, mixing with the codec's own
`src/`, `build.zig` and `validation/` directories.

**Implemented**:
- Moved to `modules/<short-name>/`:
  - `jxl-bits/`   -> `modules/bits/`
  - `jxl-entropy/` -> `modules/entropy/`
  - `jxl-modular/` -> `modules/modular/`
  Package *names* and exported module names (`jxl-bits`, `jxl-entropy`,
  `jxl-modular`) are unchanged — only the directories moved, so all
  `@import("bits")` / `@import("entropy")` / `@import("modular")` call
  sites, the root `src/root.zig` re-exports and every package README stay
  valid verbatim.
- Path dependencies updated:
  - root `build.zig.zon`: `.path = "modules/{bits,entropy,modular}"`,
    `.paths` lists the new directories;
  - `modules/entropy/build.zig.zon`: `"../bits"`;
  - `modules/modular/build.zig.zon`: `"../bits"`, `"../entropy"`;
  - `modules/bits/build.zig.zon`: the external `bitio` dependency now
    resolves as `"../../../zig-bitio"` (one level deeper).
- Docs updated: root README Layout section and the `src/root.zig` header
  comment show the `modules/` tree; per-package READMEs live inside their
  directories and move with them.

**Validation**: 26 + 22 + 65 package tests and 222 root tests pass
(4 `zig build test` runs) after the move — fingerprints unchanged (they
derive from package names, not paths).

## N+5. Package split: `jxl-headers` (was: `src/header/` in the main module)

**Before**: the codestream-header layer (SizeHeader, ImageMetadata, ColorEncoding,
FrameHeader, TOC, container, ICC codec) lived in `src/header/` of the main
package; `toc.zig` imported the Lehmer/permutation codec upward from the
VarDCT layer (`../vardct/coeff_order.zig` — the same upward-dependency shape
§N+2 fixed for fields/entropy), and every consumer reached into
`../header/X.zig` by relative path.

**Implemented**:
- `modules/headers/` — new package (10 files: `size`, `color`, `metadata`,
  `frame`, `toc`, `container`, `icc`, `enc_icc`, `fields_ext` +
  `permutation`). Depends only on `jxl-bits` + `jxl-entropy` + the brotli
  url dependency (for brob/obrn box payloads); tests runnable in isolation
  via `zig build test` (24 tests — the codec's `zig build test` count dropped
  222 → 203 because the header tests moved into the package).
- Layering fix: the Lehmer/permutation codec (`DecodePermutation`/
  `EncodePermutation`, `DecodeLehmerCode`/`ComputeLehmerCode` — ports of
  libjxl `coeff_order.cc` permutation half + `lehmer_code.h`) moved out of
  `src/vardct/coeff_order.zig` into `modules/headers/src/permutation.zig`,
  next to its primary user, the TOC. `coeff_order.zig` keeps the DCT order
  tables, `decodeCoeffOrders`/`encodeCoeffOrders` and the ComputeCoeffOrder
  heuristic, importing the codec via `@import("headers").permutation` — the
  headers layer no longer depends on vardct (the dependency arrow is fixed
  to point down).
- All cross-package imports became module imports: `@import("../header/X.zig")`
  → `@import("headers").X` across codec/jpeg/patches/vardct; `src/root.zig`
  re-exports the package (`jxl.header` — same public API), the compiler now
  enforces the boundary.
- `src/header/tests_icc.zig` stays with the main package (renamed
  `src/tests_icc.zig`): it tests the ICC codec against libjxl-produced
  profiles and drives jpeg/vardct/codec roundtrips, so it belongs above the
  package boundary; its `@embedFile` paths adjusted.
- Main `build.zig.zon` declares the package as a path dependency; the
  brotli dependency is shared (the package instantiates it with the same
  target/optimize options as the root, so the build system unifies the
  module — a `.dependency("brotli", .{})` with empty options made zig
  compile brotli twice and refuse the duplicate source file).
- Technical `README.md` for the package: file map, dependency graph,
  build/test usage, libjxl correspondence, layering notes (incl. why the
  permutation codec lives here).

**Validation**: 26 + 22 + 65 + 24 package tests and 203 root tests pass;
full `zig build` produces jxltool/jxldbg; a CLI encode→decode roundtrip is
bit-exact; lossless/lossy suites unchanged (the moved tests now run inside
the package).

## N+6. Documentation and comments in English; package split: `jxl-patches`

**Before**: the four package READMEs and ~500 comment lines across 12 files
(modular/bits) were written in Russian; `src/patches/` (the reference-patch
layer) lived in the main module.

**Documentation translated to English**:
- All four package READMEs (`modules/{bits,entropy,modular,headers}/README.md`)
  and the one Russian line of the root README.
- All remaining Cyrillic comments: `modules/modular/src/*.zig` (11 files) and
  `modules/bits/src/common.zig` — module headers, doc comments, inline
  comments, test titles. No code or identifiers touched. A Cyrillic scan
  across `*.zig`/`*.md` is now clean, and all documentation/comments are
  written in English going forward.

**Package split**:
- `modules/patches/` — new package (2 files + root: `dictionary.zig` — the
  `PatchDictionary`/`PatchInfo` deserialization port of libjxl
  `patches.cc`; `enc_patches.zig` — the encoder-side repeated-fragment
  search and serialization port of `enc_patches.cc`). Depends on
  `jxl-bits` + `jxl-entropy` + `jxl-modular` + `jxl-headers` via path
  dependencies; tests runnable in isolation via `zig build test` (11 tests
  — the codec's `zig build test` count dropped 203 → 193).
- `src/patches/tests_patches.zig` stays with the main package (renamed
  `src/tests_patches.zig`): the end-to-end patch roundtrips drive the
  codec/animation layers, so they belong above the package boundary.
- All consumers (`codec/{decoder,encoder,animation,tests_lossy}.zig`,
  `vardct/lossy.zig`) import the package as `@import("patches")`;
  `src/root.zig` re-exports it (`jxl.patches.dictionary` /
  `jxl.patches.enc_patches` — the public API is unchanged).
- Technical English README for the package (file map, dependency graph,
  build/test usage, layering notes); root README layout, `src/root.zig`
  header and CHANGES updated.

**Validation**: 26 + 22 + 65 + 24 + 11 package tests and 193 root tests
pass; full `zig build` (jxltool/jxldbg); CLI encode→decode roundtrip is
bit-exact.

## N+7. PNG image I/O through the zig-png dependency + lossless-path resource optimizations

**libjxl/cjxl**: `lib/extras/dec/apng.cc` + `lib/extras/enc/apng.cc` read and
write PNG (all color types and depths, palettes, tRNS, Adam7, iCCP/sRGB/
cHRM/gAMA color metadata); the CLI picks its format by extension and carries
the color declaration into the codestream headers.

**Port before**: PNG was not readable or writable at all (`pnm.zig` only);
the CLI buffered the whole input file next to the pixel buffer; the token
stream was held twice in RAM (one token-by-token duplicate during entropy
coding); the encoder-side patch search leaked one positions `ArrayList` per
discarded patch candidate (dozens per typical encode at the default effort
— visible as DebugAllocator reports on any text-like image).

**Implemented**:
- `src/png.zig` — the PNG counterpart of `pnm.zig`, over the
  [zig-png](https://github.com/rm-netsu/zig-png) dependency (pinned by
  package hash in `build.zig.zon`; zig-chroma resolved transitively):
  - `read(allocator, *Reader)` streams a PNG scanline by scanline into the
    codec `PixelBuffer`: samples come from zig-png's packed `nextRow` rows,
    **not** its RGBA8 expansion, so 16-bit PNGs stay 16-bit end to end;
    1/2/4-bit gray scales to 8-bit (bit-replication-equivalent rounding);
    indexed images expand through PLTE/tRNS; grayscale/truecolor tRNS
    becomes a binary alpha channel matched at full source precision;
    Adam7 rows scatter by pass geometry; iCCP/cICP/sRGB/gAMA/cHRM are
    collected into a `SourceColor`.
  - `write(allocator, *Writer, pb, OutputColor)` streams the pixel buffer
    out as a PNG (adaptive per-row filtering, 64 KiB IDAT chunks, zlib
    level 6): gray/RGB ± alpha at 8/16 bits, color metadata chunks per the
    `OutputColor` (sRGB intent, iCCP, cICP, or gAMA+cHRM).
- **Color-metadata fidelity** (the critical missing piece of the lossless
  PNG<->JXL path — pixels used to roundtrip but every color declaration
  was silently dropped):
  - encoder: `EncodeOptions.color_encoding` (new) lets the codestream
    declare a non-default `ColorEncoding`; `png.jxlColorPlan` maps a source
    PNG in PNG priority order (cICP > iCCP > sRGB > cHRM/gAMA) onto either
    an ICC embed (`EncodeOptions.icc`, the pre-existing want_icc path) or
    the enum/custom ColorEncoding fields (primaries {sRGB, BT.2100, P3},
    white points {D65, E, DCI, custom}, transfers {sRGB, linear, BT.709,
    PQ, HLG, exact gamma} with 5e-4 enum snapping; custom cHRM coordinates
    map to the JXL custom_x/y fields);
  - decoder: `DecodeOptions.color_out` (new) exposes the decoded
    `ColorEncoding`; `png.pngColorFromJxl` picks the best PNG declaration
    for it (iCCP when the profile is a matrix/TRC ICC — chroma-validated
    pre-flight, sRGB-chunk fallback otherwise; cICP for the D65 enum
    spaces; gAMA/cHRM for the rest), so a tagged PNG roundtrips with its
    color declaration intact;
  - `jxltool decode x.jxl out.png` now picks PNG output by the `.png`
    extension (cjxl/djxl convention) and tags it from the codestream;
    float output to `.png` is refused with a hint to use `.pfm`.
- **Resource optimizations** (all bitstream-neutral, verified below):
  - PNG input streams from the file reader (no whole-file buffer in RAM);
    PNG output streams rows into the file writer (no whole-output buffer);
    the PNM/PFM paths free the whole-file input right after the pixel
    decode, before the encoder allocates its planes; `decode` frees its
    input before the output stage.
  - `encoder.zig`: the per-stream token lists are now *viewed* as entropy
    tokens in place (the MA `Token` and entropy `Token` are layout-identical
    — asserted at comptime) instead of being copied token-by-token into a
    parallel `all_tokens` structure — for a 12MP RGB photo that removes a
    ~430 MB duplicate allocation plus the copy pass at exactly zero output
    change (the two structs already carried identical bytes).
  - `modules/patches/enc_patches.zig`: the duplicate-run merge now frees
    every discarded group's positions (two leak paths: under-populated
    runs overwritten by the next group, and the final under-populated run
    dropped by the shrink) — one ArrayList per candidate occurrence used
    to leak on every text-like encode at effort >= 7.

**Validation**: 204/204 `zig build test` (11 new: 7 `src/png.zig` unit tests
— layout/depth roundtrips, indexed/tRNS/Adam7/sub-byte, color-metadata
mappings; 4 `src/tests_png.zig` integration tests — the full
png->encode->decode->png pixel equality over the geometry matrix incl.
multi-group/responsive/progressive, and iCCP/cICP/cHRM+gAMA metadata
survival with a chroma-parsable synthetic matrix ICC). External
cross-validation with PIL as the independent PNG oracle
(`scripts/validate_png.py`): pixel-exact roundtrips for 8/16-bit
gray/RGB/alpha, palette, palette+tRNS, 16-bit gray+tRNS, truecolor tRNS and
Adam7-interlaced input; chunk-level checks confirm iCCP profiles pass
byte-exactly and cICP/gAMA/cHRM survive the codestream.

**Benchmark** (12MP photo-like corpus with 45 text patches, ReleaseFast,
`scripts/bench_one.py`): codestreams byte-identical to the previous build
(`cmp`-verified, 8- and 16-bit); encode peak RSS 1734->1267 MB (-27%) at
equal wall time (313.8 -> 318.1 s, within noise) for the 8-bit PNM path,
1763->1375 MB for the 16-bit path; the PNG-input path peaks at 1263 MB
(the 10.3 MB source file itself is never resident); decode paths unchanged.

## N+8. Lossless ratio: predictor-set policy + the cjxl compression benchmark + docs split

**libjxl/cjxl**: the lossless modular tree training uses a per-tier
`ModularOptions::predictor` candidate set (enc_modular.cc's
`kUndefinedPredictor` ladder): `Predictor::Variable` at kGlacier only,
`Predictor::Best` {Gradient, Weighted} at efforts 3-9, `Predictor::Weighted`
at falcon, `Predictor::Gradient` at thunder/lightning, and
`Predictor::Zero` for Squeeze residuals / lossy-palette indices. Separately,
cjxl's lossless default is a *distance-1.0 lossy VarDCT* encode (`-d 0` must
be passed for its lossless path), and efforts 7-9 route frames with > 8
groups through the streaming encoder (per-group local trees, a deliberate
ratio handicap for flat memory use) — only `-e 10` always takes the classic
global-tree path.

**Port before**: the tree-training predictor set was hardcoded to the full
Variable set in `stream.trainTree` (an undocumented accident rather than a
policy); there was no measurement of where the lossless ratio stands
against reference `cjxl`, and the README carried every detail inline.

**Implemented**:
- **Predictor-set policy, wired and measured**: `ModularOptions.predictor`
  (the existing, unused field) now flows from the encoder into
  `stream.trainTree` (`setPredictor(opts.predictor, …)`; undefined keeps
  Variable for compatibility with the other callers). `FrameEncoder.predictorSet`
  pins the port's policy: the full **Variable set for every frame type and
  effort** — measured against libjxl's choices on the sample corpus:
  Best (e7, flat art) 73,990 vs Variable 69,097 = **6.7% larger**;
  Best (e7, mixed art) 177,308 vs 173,885 = 2.0% larger;
  Zero (squeeze, 3 images) 0.2-0.6% larger than Variable. The candidate
  set is purely an encoder-side search decision (tree tokens code the
  spec predictor enums), so this never affects validity — verified by
  `djxl` decoding and by the full in-tree suite.
- **`--timing`** (`jxltool encode … --timing`): per-stage wall-clock
  breakdown (channels / patches / global transforms / local transforms /
  tree+tokenize) to stderr, via `codec.encoder.timing` — used to profile
  the lossless path (tree training is 90%+ of a default encode).
- **Lossless benchmark vs cjxl v0.12.0** (`docs/lossless-benchmarks.md`,
  `validation/bench_lossless.sh` + `validation/verify_lossless.py`):
  7-image corpus (photos + art, 23.5 MB), both
  codecs, efforts 7/9/10 lossless (`-d 0` for cjxl — its plain default is
  lossy and gets max-diff-255 output, so it is a different race), squeeze
  variant, group-size variant. Results: **zig-jxl `-e 7` (default) is
  3.0% smaller than `cjxl -d 0 -e 7` by corpus total (5.1% per-image
  geometric mean), smaller on every single image**; **zig-jxl `-e 9` is
  4.0% smaller than `cjxl -d 0 -e 9`** (6.1% per-image mean) and only
  0.7% above `cjxl -d 0 -e 10`; at equal max effort the port lands
  within −0.9%…+2.1% per image of `cjxl -d 0 -e 10` (+0.6% by total —
  parity, same algorithm family).
  Root causes measured and documented: cjxl's streaming handicap at
  e7-e9 (local trees, > 8 groups), the Variable-set/full-sample tree
  training of this port, and Squeeze/patches being ratio-neutral-to-
  negative on this corpus for both codecs. Every benchmark file was
  verified lossless by decoding back to the source pixels
  (`validation/verify_lossless.py`, PIL byte-compare) and the interop was
  checked both ways (djxl decodes port files; the port decodes cjxl
  files; both pixel-exact).
- **README split into docs/**: the README keeps the scope summary, layout,
  build, quick start, the benchmark table and one-paragraph summaries;
  the detailed material moved verbatim into `docs/features.md` (per-feature
  walkthroughs + full restrictions), `docs/cli.md` (full CLI reference and
  option semantics), `docs/validation.md` (in-tree + external validation
  detail) and `docs/lossless-benchmarks.md` (the benchmark above).

**Validation**: `zig build test` 204/204 and the jxl-modular package tests
pass with the predictor wiring; `jxldbg` structure dumps unchanged for
non-responsive frames (the Variable policy byte-matches the previous
build's non-responsive output — `cmp`-verified on the corpus); djxl
decodes `-e 7`/`-e 9`/`-e 10`/`-R 1` outputs pixel-exactly; the full
losslessness sweep above passes 7/7.

## N+9. Lossless-path performance: 1.8x faster encode, less RAM, bit-identical output

**Goal**: cut the wall/CPU time and the memory peak of the lossless
PNG -> JXL encode (and tidy the decode side) without changing a single
output byte — every optimization in this round is bitstream- or
pixel-exact, verified by `cmp` against the pre-optimization binary.

**Implemented** (encoder):
- **Fused `TreeSamples.addSample`** (`jxl-modular/ma_encode.zig`): the
  14 residual encodings and the property quantizations are computed into
  stack buffers first, both dedup-table hashes are folded from those
  stack values in the original per-list order, and only a *new* sample
  is appended — duplicates (common on flat art) do no list writes at
  all. Bit-exact: same hashes, same dedup decisions, same sample set.
- **`FindBestSplit` restructure**: all scratch buffers (per-node
  histograms, count_increase, costs, above/below) are hoisted out of the
  greedy node loop — previously every node re-allocated and re-memset
  ~10 buffers (the count_increase memset alone summed to gigabytes per
  large-image encode). The zero-invariants the algorithm relies on are
  preserved exactly (consumed rows are zeroed during the sweep, the
  last_used row right after it, and any growth re-memsets), so every
  split decision — and therefore the tree — is identical.
- **Exact 8-lane `estimateBits`**: the `FastLog2f` rational polynomial
  runs 8 lanes at a time (`fastLog2fVec`, same IEEE-754 operations per
  lane — Zig performs no FP contraction), while the final accumulation
  stays sequential in the original element order, so the f32 rounding
  matches the scalar reference bit for bit (regression-tested against a
  scalar reference in `zig build test`). The incremental per-value
  histogram updates run 8 lanes at a time with wrapping i32 SIMD
  (exact). Per-predictor token columns and the multiplicity array are
  consumed as plain slices instead of double-indirect `TreeSamples`
  accessors.
- **No-edge-cases fast path** for training gather and tokenization
  (`predictLearnAllNEC`, `predictTree*NEC`): interior pixels (x > 1,
  x+2 < w, y > 1) skip the eight per-pixel edge fallbacks; the property
  slots the tree actually reads receive identical values.
- **`estimateCost` context LUT** (`jxl-modular/enc_transforms.zig`): the
  17-comparison linear cutoff scan per pixel becomes one comptime
  501-entry table lookup with the identical context value.
- **`buildChannels` fast path** (`src/codec/encoder.zig`): the common
  no-downsampling integer deinterleave runs on hoisted row slices
  instead of bounds-checked per-pixel accessors.
- **Token capacity reservation**: stream token lists are pre-grown to
  their exact final length (one per pixel), removing the amortized
  doubling realloc+copy churn on the largest allocation of the encode.
- **Memory**: with `EncodeOptions.free_input_pixels` (CLI on by
  default) the encoder frees the interleaved input buffer as soon as it
  owns its planar channels; multi-group non-responsive frames release
  the group-covered full-image channel planes right after the group
  rect copies (geometry kept, like libjxl). Peak encode RSS drops
  8-18% on the corpus.

**Implemented** (decoder, pixel-exact): interior NEC fast path in
`decodeChannelMAANS`; `AnsMaReader` dispatches non-LZ77 streams to the
comptime-`false` hybrid-uint instantiation; `inversePalette` and
`assembleIntFast` run on hoisted per-row slices. (The 4 MiB LZ77 window
memset stays: it is load-bearing for the distance-0 zero-run semantics,
same as libjxl's value-initialized window.)

**Measured and rejected** (kept as comments at the call sites):
a fused fill of all 14 predictors' histograms in one sample pass
(halves the read traffic but the 14 scatter regions no longer fit
L1/L2 — measurably slower), and skipping single-valued properties in
the split search (strictly less work, yet ~20% slower — the extra
back-edge defeats the straight-line codegen of the property loop).

**`--timing` extended**: `train:collect_samples / prequantize /
gather_tree_data / compute_best_tree` sub-stages and a
`split:` statistics line (node count, sweep volume, fill iterations,
sample passes) — the instrumentation that located the hot spots.

**Validation**: every optimization verified bit-exact against the
pre-optimization binary — the full 7-image corpus at the default effort
7 (encode `cmp` + decode PNG `cmp`, 0 differences), efforts 9 and 10 on
two images (`cmp`), and self-roundtrips for `-R 1`, `-p`,
`--group-size-shift 2` and efforts 1-9 (pixel compare). `zig build test`
204/204.

**Results** (2-core VM, single-threaded ReleaseFast, this machine; older
tables in `docs/lossless-benchmarks.md` were measured on a different,
~10% slower host):

| image | type | encode before | after | speedup | peak RSS before | after |
|---|---|---:|---:|---:|---:|---:|
| 28d9c7a7... | photo RGBA 2470x1737 | 112.2 s | 61.2 s | 1.83x | 589 MB | 520 MB |
| 6af6ce44... | photo RGBA 2048x2048 | 163.9 s | 88.8 s | 1.85x | 679 MB | 628 MB |
| VSTaraLickSkchHD | art 3288x3000 | 50.5 s | 27.6 s | 1.83x | 330 MB | 271 MB |
| araYayWEB | web art 558x668 | 2.90 s | 1.66 s | 1.75x | 55 MB | 48 MB |
| fdff4b67... | art 866x886 | 6.64 s | 3.80 s | 1.75x | 98 MB | 87 MB |
| kesisDinnerHD | art 3288x3000 | 130.3 s | 70.6 s | 1.85x | 680 MB | 585 MB |
| marleyHD | art 3288x3000 | 98.1 s | 53.6 s | 1.83x | 619 MB | 540 MB |
| **total** | 7 images | **564.6 s** | **306.7 s** | **1.84x** | | |

Decode times are unchanged (2.0-2.7 s per multi-megapixel image, within
noise of the baseline): the lossless path's cost is encoder-dominated,
and the encoder's ratio policy (full 14-predictor Variable tree
training over every pixel) is what this round makes cheaper, not smaller.

## N+10. Lossless path: libjxl-parity tree-training sampling (1.65x encode, −40% CPU, lower RAM)

**Goal**: the `--timing` instrumentation of §N+9 showed ~92% of the
default-effort encode inside MA-tree training (gather + FindBestSplit),
and the single biggest algorithmic gap to libjxl: the port trained its
tree on **every** pixel while libjxl samples a per-effort fraction
(`ModularOptions::nb_repeats`). This round ports libjxl's sampling
exactly, plus one port-side improvement: skipped pixels skip the whole
prediction pass.

**Implemented** (`jxl-modular/stream.zig`, `src/codec/encoder.zig`):
- **`GatherTreeData` sampling**: per-channel fraction
  `min(1, nb_repeats)` with libjxl's floor `max(f, min(1, 1024/(w·h)))`
  (small channels — palette meta channels — still contribute fully);
  the gate is the fixed-seed xorshift128+ `use_sample` with
  `threshold = (2^32−1)·f` over the sum's high 32 bits, one draw per
  pixel in raster order, bit-for-bit the libjxl sequence.
- **Skip-on-miss fast path** (beyond libjxl): a non-sampled pixel
  skips property computation and all 14 predictor evaluations — only
  the WP error update runs. `weighted.State.predict` writes a scratch
  output only; the error state advances in `updateErrors` alone, so
  sampled pixels see identical WP predictions and the gathered sample
  set is exactly the one libjxl's (always-predict-then-maybe-add)
  structure would produce.
- **`LearnTree` threshold scaling**: `required_cost =
  pixel_fraction·0.9 + 0.1` from the actually-achieved
  NumSamples/total_pixels ratio (was the hardcoded 1.0 of full
  sampling), so a partially-sampled tree stops growing at the same
  relative cost — the exact libjxl semantics.
- **Tier ladder** (`TierParams.nb_repeats`, libjxl enc_modular.cc):
  e10/e9 0.65, e8 0.55, e7 0.5, e6 0.35, e5 0.25, e4 0.15; fixed-tree
  tiers (e1-e3) train nothing. The property-quantization sampling
  (`CollectPixelSamples`, fraction × 0.1) follows the same field, so
  at the default effort it stays 0.05 exactly as before.
- **Capacity scaling**: `prepareForSamples` reserves
  `fraction·w·h + 64` per channel (libjxl's reservation), halving the
  tree-sample table growth at the default effort.
- **`--nb-repeats F` CLI / `EncodeOptions.nb_repeats_override`**:
  scales *only* the gather fraction (the property-quantization fraction
  keeps the tier value). `--nb-repeats 1` restores full-pixel training
  and is **bit-identical to the previous release** (cmp-verified) — the
  documented escape hatch for maximum ratio and a regression anchor.

**Validation**: `zig build test` 204/204; all 7 corpus images at the
default effort decode pixel-exactly (PIL compare); `--nb-repeats 1`
cmp-identical to the §N+9 binary on VSTaraLickSkchHD and araYayWEB at
effort 7 and on the effort-9 spot set; effort sweep 1-9 roundtrips
unchanged (sampling is an encoder-side search heuristic — the tree
token stream codes whatever tree the search picked, so any sampled
tree is a valid bitstream).

**Results** (default effort 7, same machine and method as §N+9):

| image | type | encode before | after | speedup | peak RSS before | after | size before | after |
|---|---|---:|---:|---:|---:|---:|---:|---:|
| 28d9c7a7... | photo RGBA | 60.2 s | 36.6 s | 1.64x | 526 MB | 521 MB | 2,358,742 | 2,398,103 |
| 6af6ce44... | photo RGBA | 87.3 s | 52.1 s | 1.68x | 617 MB | 528 MB | 5,115,651 | 5,124,281 |
| VSTaraLickSkchHD | art | 27.6 s | 17.3 s | 1.60x | 275 MB | 271 MB | 1,070,423 | 1,091,864 |
| araYayWEB | web art | 1.69 s | 1.14 s | 1.48x | 47 MB | 49 MB | 69,097 | 71,442 |
| fdff4b67... | art | 3.88 s | 2.72 s | 1.42x | 87 MB | 88 MB | 173,885 | 173,685 |
| kesisDinnerHD | art | 71.0 s | 41.9 s | 1.69x | 584 MB | 528 MB | 2,335,110 | 2,371,310 |
| marleyHD | art | 53.1 s | 32.4 s | 1.64x | 537 MB | 541 MB | 2,147,265 | 2,148,712 |
| **total** | 7 images | **304.8 s** | **184.2 s** | **1.65x** | | | **13,270,173** | **13,432,397** |

Decode is untouched (11.05 s vs 11.06 s corpus total). CPU time equals
wall time throughout (single-threaded), so the corpus CPU cost drops
the same 40%. Stage view (VSTara, effort 7): gather 2.78 s → 1.55 s,
FindBestSplit 22.4 s → 12.8 s. Ratio cost of sampling: +1.2% corpus
total at e7 (+0.07%…+3.4% per image), still −1.8% vs cjxl's default;
`--nb-repeats 1` is the zero-cost point. Effort 9 corpus: 12,833,126 B
(+0.39% vs full training, −3.6% vs cjxl `-d 0 -e 9`, every image
smaller; spot timing 1.38-1.41x faster, peak RSS −33…−34% on the two
smallest images). Reference libjxl v0.12.0 djxl decodes every sampled
output pixel-exactly (e7 corpus, e9 corpus, `--nb-repeats 1` and
`0.1`, `-R 1`, `-p`), and the freshly built cjxl reproduces the
documented reference sizes exactly.

## N+11. MA-tree training: split-phase profile, fill floor established, layout hardening

**Goal**: the sampling round (§N+10) left `FindBestSplit` at ~70% of the
default-effort encode, with a standing TODO to "restructure the fill
cache-friendly". This round split the phase, measured it, and closed
that TODO with data instead of a guess.

**Implemented** (`jxl-modular/ma_encode.zig`):
- **Phase timers**: `--timing` now prints separate wall time for the
  fill (`CollectExtraBitsIncrease`), the sweep (incremental update +
  `estimateBits`), and the per-property histogram pass, alongside the
  existing volume counters — plus a footprint-bucket trace (calls /
  iterations / ns-per-iter by touched `count_increase` size class).
- **Fill-call dump**: one `--timing`-gated dump per process of a large
  fill call's exact input columns (property column, all 14 predictor
  token columns, multiplicity column) to `/tmp/fill_dump.bin`; the
  offline harness `scripts/fill_bench.zig` replays it (correctness
  cmp + rdtsc timing) so future experiments run in seconds against
  production data instead of 40-second encoder runs.
- **The fill floor, measured**: the scatter destination is L1-resident
  for every corpus fill call (≤ 16 KB touched), the loop runs at
  ~11.5 cycles/sample, and five restructures all lose — prefetch ±0%,
  (p, tok) run accumulation +55% (runs average 1.36 samples — the
  dedup'd stream keeps the token changing), ebi-only registerization
  +5%, parity double-buffering +4%, predictor fusion ×1.5-2.4. All
  numbers are recorded in the `CollectExtraBitsIncrease` profile note
  so they are not retried; the "cache-friendly fill" TODO is closed
  as not actionable on this class of machine.
- **Layout hardening**: the two fill functions are `noinline` now —
  while adding the timers, the inlined copy lost 33% to code placement
  alone (identical instructions, different layout). Pinned out-of-line
  with the sensitivity documented.

**Result**: bitstream byte-identical to §N+10 (cmp per corpus image,
efforts 7 and 9; e9 corpus total 12,833,126 B unchanged), corpus
effort-7 encode 183.4 s vs 184.2 s (parity within noise), peak RSS
within ±2 MB. The golden corpus under `scripts/golden/` was regenerated
with the current binary — the previous files predated the sampling
round (they were full-training outputs, ~1% smaller) and are
superseded.

**Validation**: `zig build test` 204/204; all 7 corpus images
pixel-exact after roundtrip at effort 7 (PIL) and effort 9 (PIL);
effort-9 corpus size total matches §N+10 exactly; reference djxl
compatibility unchanged (the bitstream is byte-identical to the
§N+10 release, which was djxl-verified round and per-image).

## N+12. Lossless encode: parallel split lanes + peak-RAM rounds, bit-identical

**Goal**: reduce lossless PNG→JXL CPU and peak RAM without touching the
output bits (the strongest quality guarantee available), and add the
missing functionality where the path needed it.

**Implemented**:
- **Parallel property lanes in `FindBestSplit`** (`jxl-modular/ma_encode.zig`):
  the per-property fill+sweep of one node are pure functions of the node's
read-only sample columns, so big nodes (range ≥ 8192) now distribute their
properties over up to `min(4, cpu_count)` contiguous lanes — one runs in
the caller thread, the rest in spawned threads joined before the
sequential fold of the per-property costs into the shared best-split set.
Every lane writes only its own per-property scratch (`PropScratch`: the
fill's scatter tables, the used-value histogram, the above/below cost
buffers), sized once per call to the root node's bounds; no lane
allocates. The property order, the tie-breaks and therefore the chosen
splits are exactly the sequential form's — the whole bitstream is
byte-identical, verified corpus-wide (7 images × {default, e5, e9,
`--nb-repeats 1`, `-p`, `-R 1`, `--patches 0`, `--group-order 1`,
responsive} and the PFM fp32/fp16 paths). `--timing` keeps the sequential
form so the phase profile stays single-threaded and additive.
- **Patch-search RAM** (`jxl-patches/enc_patches.zig`): the flood-fill
  background image keeps the *source seed index* per flooded pixel (u32,
  4 B/px) instead of a full float copy of the background colors (3×f32,
  12 B/px); `bgColorAt` recomputes the same float from the same plane
  sample and scale, bit-exact, and the flood's per-pixel write gets
  cheaper (one u32 store instead of three f32 stores). Plus the
  interleaved input buffer is freed right after `buildChannels` — before
  the patch search and everything later — instead of at the end of
  `prepareFrame`.
- **Entropy-stage RAM** (`jxl-entropy/enc_lz77.zig`): `ApplyLZ77_RLE` is
  two passes now — a decision pass (costs + accepted runs in a 1-bit/token
  bitset, no token output) and a materializing pass that runs only after
  the accept decision, replaying the recorded decisions. The single-pass
  form built a full second copy of every token stream up front and threw
  it away on rejection — a transient as large as the whole token block.
- **Token lifetime** (`jxl/encoder.zig`): each stream's token list is
  freed right after its section is written (the tree's tokens likewise),
  so the write phase does not hold every stream's tokens to the end.
- **CPU shaves**: bulk byte-aligned section writes (`BitWriter.writeBytes`
  over the bitio sink's `putSlice`) replace the per-byte `write(8, b)`
  loops of `appendFrameBytes`/TOC section flush; `FwdRct` runs in place
  with no scratch channels (the per-pixel read-all-then-write row order
  keeps every permutation safe — the pure-permutation path became a
  per-pixel loop for the same reason); the local RCT search writes the
  winning transform straight from the saved originals instead of
  restore-copy + re-apply through another scratch set; `WriteTokens`
  pre-grows its reversed-bit buffers.
- **Dev aids**: `--timing` now reports the process RSS high-water mark at
  each stage that raised it (VmHWM via /proc/self/status) and times the
  entropy stage (`write:tree_entropy`, `write:stream_histograms`,
  `writeFrame`) — previously unprofiled.

**Result** (7-image private corpus, referred to by SHA-256 prefix of the
source file; ReleaseFast; the reference machine this round ran on is
cgroup-cpu-limited to ~1.3 effective cores, so the parallel wall-time win
is capped here and scales further on unrestricted multicore): corpus
encode 181.4 s → 146.6 s (1.24×), peak RSS 521–537 MB → 377–397 MB
(−27%), every output byte-identical to the pre-round binary, all
lossless roundtrips pixel-exact.

**Validation**: `zig build test` 204/204; corpus outputs byte-identical
per option mode listed above (cmp per image); lossless roundtrips
pixel-exact (PIL) on the full corpus at effort 7.

## N+13. Lossless encode: 8-byte tokens + exact token-block capacity + page-allocated patch scratch (bit-identical)

The round after N+12, driven by a new live-set profiler: a counting
allocator (`src/codec/memtrace.zig`, mounted by the CLI and re-exported
through the lib so both share one counter) reports the requested live
bytes at every `--timing` stage boundary. `VmHWM`/peak-RSS alone cannot
attribute the footprint — a high-water mark never comes back down — and
the counter showed the N+12 conclusion "the peaks sit at the token block"
was right but incomplete: on the 10 MP reference image the token block
held **393 MiB live at end-of-tokenize, of which ~100 MiB was pure
ArrayList slack** and the element itself was 12 B where libjxl's is 8 B.

- **Token = 8 bytes** (libjxl parity): `Token` dropped its separate
  `is_lz77_length` bool — the flag now lives in bit 31 of `context`
  (contexts are MA-tree leaf indices plus the small LZ77 special
  contexts; bits 0..30 always suffice). Every context-index consumer
  goes through `contextOf()` so the raw field may carry the flag.
  Both mirrors (entropy + modular) changed in lockstep; the aliased
  in-place view between them still asserts layout identity. The token
  stream is the biggest live allocation of a lossless encode (a 100 MP
  photo carries ~300 M tokens), and this alone cut its live size by a
  third: 393 → 286 MiB on the reference image.
- **Exact token-block capacity**: `encodeStreamTokens` already computed
  the exact per-stream token count, but reserved through
  `ensureUnusedCapacity`, which grows by the std ArrayList's
  `1.5x + cacheline` policy — the whole corpus summed to
  18.7 M tokens living in 28.1 M slots (+50%). The reservation is now
  `ensureTotalCapacityPrecise`; `WriteTokens`' pre-grown reversed-bit
  buffers switched to precise the same way. Token-block live:
  286 → 215 MiB (image channels 71 + tokens 150... at exactly
  len-sized capacity), and no growth realloc ever runs.
- **Patch-search scratch → page allocator**: the [mem] profile showed
  the process VmHWM was being set *inside the patch stage* by its
  transients (~220 MB touched on the reference image: the flood-fill
  `background` u32 map, `is_background`/`visited` u8 maps, and the
  seed-enqueue queue whose prealloc is 2× the seed-pixel count — a
  smooth-sky photo plants 131 k seeds). Those buffers are now
  mmap-backed (`std.heap.page_allocator`): freeing returns the pages
  to the OS instead of pinning them resident in allocator slabs; the
  queue is released before the component phase so the two phases'
  peaks do not stack, and its prealloc is precise. The patch-search
  results stay on the caller's allocator (ownership unchanged).
- **tokenize:streams on lanes**: the group streams tokenize
  independently (own token list, read-only tree/images/WP headers), so
  they now run on up to min(4, cpus) workers over an atomic job index
  with per-stream sequences unchanged — bit-identical by construction;
  `--timing` keeps the sequential form so the profile stays additive.
  Neutral on the ~1.3-core quota box, ~4× faster on real multicore.
- **Instrumentation kept**: `--timing` now also writes one
  `[mem] live at <stage>: X MiB in N allocations` line per stage to
  `/tmp/zjxl-mem.log` (the CLI's buffered stderr and `std.debug`
  interleave destructively, so the reports go to their own file), and
  the token trace reports the total count and capacity of the stream
  token lists.

**Result** (7-image private corpus by SHA-256 prefix, ReleaseFast,
quota-limited box; wall time parity within noise, the RAM is the round's
product): peak RSS 393 → 277 MB, 416 → 353, 399 → 285, 397 → 374 on
the four large images (−6 % to −30 %; the small ones sit at the
allocator's ~205 MB floor); every output byte-identical per image and
option mode, all roundtrips pixel-exact.

**Validation**: `zig build test` 204/204; corpus outputs cmp-identical
(7/7 default + the N+12 option modes re-verified as roundtrips);
`--patches 0` cross-check of the patch-allocator change on the
reference image.

## N+14. Lossless-path resource round 3, rebased onto the current history (bit-identical)

The round-3 resource work (developed against the pre-N+12 tree)
rebased on top of N+12/N+13: the items those rounds already carry
(8-byte Token, exact token-block capacity, bulk section writes,
per-stream token-list section frees, `WriteTokens` buffer prealloc,
VmHWM stage tracing) are not repeated; what this round adds on top:

- **Stream plane frees** (`jxl/encoder.zig`): each stream's channel
  planes are dropped right after that stream's tokenization
  (non-responsive frames; geometry kept for the later size decisions),
  so the later streams' pixels never coexist with the earlier streams'
  tokens — the pixel+token coexistence is capped at one stream's planes
  instead of the sum over all streams. Both the sequential and the
  lane forms free per stream.
- **Palette scan dedup** (`jxl-modular/enc_transforms.zig`): the
  single-channel pass's budgeting min/max scan is passed to the forward
  palette as a transient `minmax_hint` carried on the pending transform
  (never serialized; `doTransform` copies only the codestream fields) —
  the second full-channel rescan of the same unchanged channel is gone.
- **`--timing` granularity**: `writeFrame` gained `wf:*` sub-stages
  (`wf:histo_tree`, `wf:tok_tree`, `wf:histo_streams`, `wf:tok_global`,
  `wf:tok_groups`, `wf:copy`), the entropy histogram build gained the
  `hist:*`/`hc:*` breakdown, and the encode ends with one
  `peak-rss` line (`getrusage` ru_maxrss) so the resource profile
  needs no external `time(1)` harness; the `em]` live-set reports
  follow the new stage names.
- **Latent double-free fixed** in the LZ77-adoption path of
  `writeFrame`: the histogram pass now receives LIVE views of the
  per-stream token lists (and of the tree token list). It previously
  received *copies* of the list headers and rewrote them in place on
  LZ77 adoption, leaving the encoder's own entries pointing at freed
  buffers whenever `lz77.enabled` (unreachable on the corpus at
  e7/e9, reachable on periodic content at e9 — verified with
  periodic-row and periodic-block images: byte-identical output vs
  the pre-change binary, clean under the debug allocator,
  pixel-exact roundtrip). The views are now live aliases.

**Result** (7-image private corpus by SHA-256 prefix, ReleaseFast):
peak RSS 285 → 253 MiB on the image whose peak is the pixel+token
coexistence (−11%), 280 → 275 on one more (−2%), parity within ±0.5%
elsewhere (the small images sit at the allocator floor); wall time
parity (149.0 → 146.7 s corpus total); every output byte-identical
per image and option mode.

**Validation**: `zig build test` 205/205; corpus outputs cmp-identical
(7/7 private + 5/5 synthetic corpus images, plus the periodic-row and
periodic-block images at efforts 7 and 9 for the adoption path); all
roundtrips pixel-exact (PIL); the debug-allocator builds of both
binaries agree bit-for-bit on the adoption path.
