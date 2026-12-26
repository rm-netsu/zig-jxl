# Round 4: animations + FrameHeader fidelity (vs. libjxl v0.12.0)

*§11-§14 of the original CHANGES.md. Landed 2026-11-18 in commit `c52ba45`
("dump best effort") — the initial repository dump that carried rounds
1-11 together; the dump date is the earliest recorded date for this work.*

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

