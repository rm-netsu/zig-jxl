# N+13. Lossless encode: 8-byte tokens + exact token-block capacity + page-allocated patch scratch (bit-identical)

*§N+13 of the original CHANGES.md. Landed 2026-12-20 in commit `16b6109`
("Lossless encode: 8-byte tokens, exact token-block capacity,
page-allocated patch scratch (bit-identical)").*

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

