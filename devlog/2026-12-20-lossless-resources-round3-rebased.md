# N+14. Lossless-path resource round 3, rebased onto the current history (bit-identical)

*§N+14 of the original CHANGES.md. Landed 2026-12-20 in commit `4982a0c`
("Lossless encode round 3 rebased: stream-plane frees, palette-scan dedup,
wf/hist timing, LZ77-adoption ownership fix (bit-identical)").*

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
