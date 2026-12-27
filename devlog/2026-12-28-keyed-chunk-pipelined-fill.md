# Keyed chunk-pipelined split-search fill

*Round date: 2026-12-28.*

## Goal

Cut lossless-encode CPU without changing one output byte. The
`--profile` sampling histogram (full, unfiltered — the ≥ n/500 print
filter of `--profile` hides spread-out addresses and had misled an
earlier round into under-counting the fill) plus the `--timing` phase
timers attribute ~58% of a default-effort encode's CPU to the
`FindBestSplit` histogram fill (`collectExtraBitsIncrease*`): 8.0e9
scatter iterations on the reference photo, 3.5-6.4 ns each.

## What was done

The fill's inner loop — three sequential input streams (`t` u8 token,
`cnt` u16 multiplicity, `p` u8/u16 property value) plus an
`imul`/`lea`-computed RMW address per sample — is replaced by a keyed
two-loop form per (node, property, predictor):

1. a **key build** pass materializes the cell key
   `p * max_symbols + t` into one of two ping-pong buffers (no RMW, no
   address arithmetic in the consumer);
2. a **histogram** pass does `table[key] += cnt` (no multiply, two
   input streams instead of three).

The build of chunk *c+1* is software-pipelined 1:1 into the histogram
pass of chunk *c*: the chain-free build uops fill the RMW pass's idle
ports. Chunks are capped at `kFillChunk` = 512K samples, so the
ping-pong scratch is 2 MB per worker (u16 keys) / 4 MB (u32) regardless
of the node range; one pair per split lane plus the sequential path.
Keys are `u16` whenever `prop_size * max_symbols <= 65536` (always true
for u8 tokens except very wide static-property ranges), `u32` otherwise.

`--timing` keeps the plain per-predictor form so the per-phase profile
and the fill trace keep their granularity (same policy as the lanes).

## Why this form (measured alternatives)

Microbenchmark over the dumped root fill calls of the reference photo
(`#6(95755fe1)`, ps=56, ms=56, 14 predictors) and art image
(`#5(573278cb)`, ps=56, ms=68), best-of-5, exactness-checked against
the plain form's table:

| form | ns/sample | exact |
|---|---:|---|
| plain (previous) | 3.44-3.68 | — |
| keyed build + hist, sequential | 2.61-2.66 | yes |
| keyed, build fused into next predictor's hist (full-range buffers) | 2.17-2.18 | yes |
| **keyed, next-chunk build pipelined into this chunk's hist (this change)** | **2.21** | **yes** |
| sorted-key run accumulation (ceiling; sort cost excluded) | 0.66-1.00 | n/a |

The full-range pipelining variant matches the chunked form's speed but
needs `2 x range` key buffers per lane (23 MB/lane on the photo — on a
4-lane host that is 4x the dedup table's footprint and can raise the
split-phase peak above the gather peak); the chunked form gets the same
throughput from 2 MB/lane. The sorted-key ceiling is unreachable in
production: the key contains the predictor's token, so a sort would be
per (node, property, predictor) — 14x more sorting work than filling.

Earlier probes recorded in the source (prefetch, register runs, parity
tables, fused all-predictor scatter) all lost against the plain loop;
the keyed form wins because it removes the address arithmetic from the
RMW pass and gives the scheduler two loop bodies with disjoint
bottlenecks to interleave, not because it touches the RMW chain itself
(parity on the keyed histogram also measured no win, 2.66 vs 2.65).

## Bit-exactness

The keyed form adds the same integer summands to the same cells
(`p * max_symbols + t` is the plain form's address), only regrouped by
chunk and by pass; integer addition is commutative and associative, so
every `count_increase` cell is identical, the sweep/row-derivation see
identical rows, and the learned tree — and the whole codestream — is
byte-identical.

## Measurements

7-image corpus, effort 7 default, ReleaseFast, best-of-1 per image
(the A/B round below re-measures with interleaving); CPU = user+sys of
the encode process via wait4, peak RSS via ru_maxrss:

| image | CPU before | CPU after | ΔCPU | bytes | RSS |
|---|---:|---:|---:|---:|---:|
| 11a5987e3405 | 32.97 s | 27.90 s | −15.4% | identical | 213 MB, flat |
| 95755fe16331 | 44.68 s | 36.96 s | −17.3% | identical | 269 MB, flat |
| d985d99c84fd | 15.47 s | 13.37 s | −13.6% | identical | 116 MB, flat |
| c66d1981bb39 | 1.26 s | 1.12 s | −11.1% | identical | 22 MB, flat |
| c73843eea746 | 2.81 s | 2.45 s | −12.8% | identical | 41 MB, flat |
| 573278cb8be8 | 36.91 s | 31.59 s | −14.4% | identical | 264 MB, flat |
| 845a3c4387b3 | 28.78 s | 24.21 s | −15.9% | identical | 220 MB, flat |
| **total** | **162.89 s** | **137.61 s** | **−15.5%** | **byte-identical** | flat |

Peak RSS is unchanged: the 2-6 MB of key scratch lives in the split
phase, whose footprint stays well below the gather-phase peak (the
64 MB dedup table is still live there).

## Validation

- `zig build test`: 206/206.
- Corpus e7: byte-identical outputs on all 7 images (`cmp`).
- Option-mode sweep vs the previous build: 60 combinations over 3
  images (efforts 1/3/5/6/8/9/10, `-p`, `--responsive 1`, `--patches 1`,
  `--group-order 1`, `--group-size-shift 1/3`, `--nb-repeats 1`,
  `--colorspace 6`, combinations): all byte-identical.
