# Patch-search transients: 4-byte offsets, chunked DFS stack

*Round date: 2026-12-21. This is the second atomic half of the lossless
CPU/RAM round; it is independent of the MA-tree/modular half (devlog
`2026-12-21-ma-tree-training-encode-round.md`) and lives entirely inside
`findTextLikePatchesImpl` in `modules/patches/src/enc_patches.zig` — no
interface change. Per-commit attribution numbers below were re-measured at
the split, on this commit's tree alone (the MA-tree commit already
applied).*

## Goal

Cut the dominant transient RAM of the encoder-side patch search without
changing its behavior: the flood-fill queue and the connected-component DFS
stack were the two biggest per-pixel transients of the lossless encode on
photo/art material.

## What was done

1. **Flood-fill queue stores only the 4-byte cur offset.** libjxl (and
   this port, before) queues `(cur, src)` XY pairs — 16 B per entry — and a
   photo with large smooth areas can enqueue most of the image (the
   dominant transient of the whole lossless encode). `src` is recoverable
   from the `background` image itself: every enqueued pixel is written
   exactly once (guarded by `is_background` at enqueue time), so writing
   `background[cur] = src` at **enqueue** time instead of at dequeue time
   leaves the final array bit-identical while the queue carries only the
   packed `y * xsize + x` offset of `cur` (4 B). Seeds are their own flood
   source, so they store their own offset. Measured effect: **4× smaller
   queue transient** (e.g. −180 MB on a 10 MP photo).
2. **Chunked packed DFS stack (`OffsetStack`).** The connected-component
   DFS stack was an ArrayList of `{x,y}` pairs — 8 B per entry, grown by
   realloc-copy with 1.5× capacity overshoot, and the pop-time-visited
   guard pushes duplicates freely, so a photo with large non-background
   areas can hold tens of millions of live entries (measured: **23.6M
   live entries, 267 MB of capacity, on a 10 MP photo**). The stack now
   stores the 4-byte packed offset per entry in fixed 1 Mi-entry chunks:
   no realloc copies, no capacity overshoot, same push/pop sequence. The
   decoded `{x,y}` is identical, so bounding boxes, the first-border
   reference and the pop order — everything the caller observes — are
   unchanged.

Both transients stay on the page allocator as before; only their shape
changed.

## Measurements

Same corpus, harness and methodology as the sibling devlog (7 images,
8-bit photo/art RGB/RGBA, effort 7 default, ReleaseFast, 2 cores, images
cited by ordinal + sha256 prefix; two runs per state, min wall/CPU, max
RSS; this commit's binary vs the MA-tree commit's binary, identical build
flags).

- **Output: byte-identical on all 7 images** (sha256 of the .jxl equal),
  and on a variant sweep over two corpus images (`#2(c73843ee)`, the
  small web graphic, and `#5(845a3c43)`, the patch-heavy art image —
  including `--patches 1`, patches forced on): efforts 1/5/9,
  `--patches 0|1`, `--responsive 1`, `-p`, `--nb-repeats 1`,
  `--colorspace 1`, `--palette-colors 0`, `--group-size-shift 0/3`.
- **Peak RSS** (MiB, effort 7): `#7(573278cb)` 352.8 -> 264.3 (**−25.1%**)
  — the patch-dominant image of the corpus; `#3(d985d99c)` 130.7 -> 117.7
  (−9.9%); the others move ≤0.1 MiB (their peak is set by earlier phases).
- **Wall/CPU: neutral** — corpus wall 141.6 -> 142.6 s and CPU 185.3 ->
  185.8 s, both within the ±1–2% run-to-run noise of this sandbox; the
  change targets RAM, and the added offset pack/unpack (a multiply per
  push, a divide+modulo per decoded cur and src) sits below that noise.
- `zig build test`: 205/205.

## Research notes

- The queue's `src` recovery hinges on the single-writer property: the
  `is_background` guard at enqueue time makes every pixel enter the queue
  at most once, so `background[cur]` is never overwritten before its
  consumer reads it. That invariant is what makes the 16 B -> 4 B cut
  lossless.
- The DFS duplicates are deliberate (the pop-time visited check is the
  reference form); chunking preserves the exact entry sequence, so the
  algorithm's traversal order — and therefore every decision it feeds —
  is untouched.
