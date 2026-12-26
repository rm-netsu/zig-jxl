# Round 7: progressive lossless + TOC permutation — vs. libjxl v0.12.0

*§25-§28 of the original CHANGES.md. Landed 2026-11-18 in commit `c52ba45`
("dump best effort") — the initial repository dump that carried rounds
1-11 together; the dump date is the earliest recorded date for this work.*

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

