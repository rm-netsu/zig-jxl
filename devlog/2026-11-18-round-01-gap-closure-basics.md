# Round 1: gap-closure basics — real Brotli `jbrd`, modular transforms, LZ77 (vs. libjxl v0.12.0)

*§1-§4 plus the still-out-of-scope note of the original CHANGES.md. Landed
2026-11-18 in commit `c52ba45` ("dump best effort") — the initial
repository dump that carried rounds 1-11 together; the dump date is the
earliest recorded date for this work.*

This round documents the functionality that exists in the official libjxl and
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

