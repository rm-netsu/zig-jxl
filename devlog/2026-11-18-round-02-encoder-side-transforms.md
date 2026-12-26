# Round 2: encoder-side transforms (vs. libjxl v0.12.0)

*§5-§8 of the original CHANGES.md. Landed 2026-11-18 in commit `c52ba45`
("dump best effort") — the initial repository dump that carried rounds
1-11 together; the dump date is the earliest recorded date for this work.*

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

