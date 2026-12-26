# Round 8: encoder completion — the effort ladder and TOC permutation encoding

*§29-§34 of the original CHANGES.md. Landed 2026-11-18 in commit `c52ba45`
("dump best effort") — the initial repository dump that carried rounds
1-11 together; the dump date is the earliest recorded date for this work.*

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

