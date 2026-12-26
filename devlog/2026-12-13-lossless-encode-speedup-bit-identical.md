# N+9. Lossless-path performance: 1.8x faster encode, less RAM, bit-identical output

*§N+9 of the original CHANGES.md. Landed 2026-12-13 in commit `3c8ff11`
("Lossless path: bit-exact 1.8x encode speedup + 8-18% lower peak RAM").*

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
| 11a5987e... | photo RGBA 2470x1737 | 112.2 s | 61.2 s | 1.83x | 589 MB | 520 MB |
| 95755fe1... | photo RGBA 2048x2048 | 163.9 s | 88.8 s | 1.85x | 679 MB | 628 MB |
| d985d99c... | art 1666x2347 | 50.5 s | 27.6 s | 1.83x | 330 MB | 271 MB |
| c66d1981... | web art 558x668 | 2.90 s | 1.66 s | 1.75x | 55 MB | 48 MB |
| c73843ee... | art 866x886 | 6.64 s | 3.80 s | 1.75x | 98 MB | 87 MB |
| 573278cb... | art 3288x3000 | 130.3 s | 70.6 s | 1.85x | 680 MB | 585 MB |
| 845a3c43... | art 2499x2564 | 98.1 s | 53.6 s | 1.83x | 619 MB | 540 MB |
| **total** | 7 images | **564.6 s** | **306.7 s** | **1.84x** | | |

Decode times are unchanged (2.0-2.7 s per multi-megapixel image, within
noise of the baseline): the lossless path's cost is encoder-dominated,
and the encoder's ratio policy (full 14-predictor Variable tree
training over every pixel) is what this round makes cheaper, not smaller.

