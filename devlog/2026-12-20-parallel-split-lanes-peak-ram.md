# N+12. Lossless encode: parallel split lanes + peak-RAM rounds, bit-identical

*§N+12 of the original CHANGES.md. Landed 2026-12-20 in commit `c691d54`
("improve memory usage; parallelize findBestSplit; add timing and tracing
tools").*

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

