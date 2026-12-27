# In-place RLE materialization for the entropy LZ77 pass

*Round date: 2026-12-28.*

## Goal

Cut the lossless path's transient peak RAM in the entropy stage (and a
little CPU) without changing one output byte. The `--timing` RSS trace
shows the frame's histogram pass (`wf:histo_streams`) allocating a full
second copy of every token stream when RLE-LZ77 fires: on the reference
palette photo the token block is ~64 MiB, so the accept path briefly
holds original + RLE-compacted copies side by side (the two big allocs
at the `buildHistograms` call site in the memtrace log).

## What was done

`ApplyLZ77_RLE`'s materializing pass now compacts every stream IN
PLACE: the decision pass is unchanged (the flat accepted-run bitset,
the reject early-return that touches nothing), and on acceptance the
materialization walks the same runs writing through a write index `j`
that never passes the read index `i` — every accepted run
(`num_to_copy >= min_length >= 3`) is replaced by 2 tokens and
everything else copies 1:1, so the output is never longer than the
input and no second token block is ever allocated. Each stream ends
with `shrinkRetainingCapacity(j)`; the retained capacity is released
with the list itself (the streams die right after their section is
written, as before).

The dispatcher returns a three-way result now — `not_applied`,
`applied_in_place`, `streams` — because the hash-chain methods
(`kLZ77`, `kOptimal`, efforts 9-10 and the ICC stream's small-profile
path) cannot guarantee the never-longer property (their distance/
length pairs can expand short matches) and keep the allocate-and-adopt
form. Their empty-slice "not beneficial" return is normalized to
`not_applied` at the dispatcher (the old caller's `len > 0` contract),
and the caller frees the adopted streams' now-empty shell array
immediately instead of through its defer (the old defer's unconditional
slice free, whose list-deinit branch was dead code, is replaced by an
explicit ownership move).

Two latent hazards the first cut of this change hit and the ICC tests
caught (both fixed here):

- the ICC stream path calls the histogram pass with `kOptimal` and
  relies on the empty-return meaning "not applied"; enabling lz77 on
  an empty result crashed the adoption loop;
- the adoption must free the moved-from stream array (the old defer
  did; a plain ownership move leaked it — 10 leaks in
  `zig build test`'s ICC round).

## Why in-place is safe here

`min_length` is 3 (libjxl's serialized default; asserted), so an
accepted run of k >= 3 tokens is replaced by exactly 2 — the write
index trails the read index by at least k-2 at every accepted run and
equals it elsewhere. The materialization replays the decision pass's
recorded accept bits over the same run boundaries, so the token
sequence is the single-pass form's exactly; the histogram, the token
writer and the bitstream see identical data.

## Measurements

The corpus's process peak RSS is set by the gather phase (planes +
training columns + dedup table), which the entropy transient does not
exceed on these images — so the corpus peak is unchanged (it drops on
inputs where the entropy stage was the maximum: RLE firing on a large
token block with a small training set, e.g. 16-bit or heavily-run
input). The CPU saved is the avoided allocate + copy + free of the
whole token block on every RLE-accepting histogram pass:

- `#6(95755fe1)` e7: `hist:lz77` 226 -> 22 ms, `wf:histo_streams`
  alloc profile drops the 64 MiB + 15 MiB pair; total encode CPU
  −0.2 s (−0.5%, within noise of the keyed-fill round's numbers).
- Corpus bytes: byte-identical on all 7 images.

## Validation

- `zig build test`: 206/206, zero leaks (the ICC round-trip tests
  exercise the `kOptimal` empty-return and adoption paths).
- 28 mode-combinations over 4 images (default, `-e 5/8/9`, `-p`,
  `--responsive 1`, `--patches 1`, `--nb-repeats 1`): byte-identical
  to the previous build, including the ICC-carrying images.
