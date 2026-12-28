# Changes

The change history of zig-jxl in brief. Every logical change has its
atomic report under `devlog/` — one file per change, in order — with the
full detail: what changed, why, the alternatives researched and
rejected, and the measurements.

How to read the identifiers used below and inside the devlogs:

- Sections are quoted by their original CHANGES.md numbers (§1-§51,
  §N+1-§N+14). The monolithic file was split into `devlog/` on
  2026-12-27, preserving the numbering so cross-references like "§34"
  resolve through this index.
- Rounds 1-11 predate the repository itself and landed together in the
  initial dump (`c52ba45`, 2026-11-18), so their devlog files carry
  that date.
- Corpus images are cited by sha256 prefix everywhere; the labels used
  in the pre-split tables were filenames and were re-anonymized during
  the split.

## The gap-closure era: rounds 1-11 (initial dump, 2026-11-18)

| Report | Scope |
|---|---|
| [Round 1: gap-closure basics](devlog/2026-11-18-round-01-gap-closure-basics.md) | §1-4 — real Brotli for the `jbrd` payload, decode-side modular transforms (RCT, Palette, Squeeze), LZ77 in entropy streams, test-suite/build integration |
| [Round 2: encoder-side transforms](devlog/2026-11-18-round-02-encoder-side-transforms.md) | §5-8 — RCT/Palette/Squeeze encoding, multi-group squeeze + DC group stream decode, latent decoder bugs |
| [Round 3: ICC profile encoding](devlog/2026-11-18-round-03-icc-profile-encoding.md) | §9-10 — `predictICC`/`writeICC`, JPEG transcode carrying ICC profiles |
| [Round 4: animations + FrameHeader fidelity](devlog/2026-11-18-round-04-animations-frameheader.md) | §11-14 — animation decode/encode, latent FrameHeader bugs |
| [Round 5: JPEG-recompression CfL + custom orders](devlog/2026-11-18-round-05-jpeg-cfl-coefficient-orders.md) | §15-19 — encoder-side chroma-from-luma and custom coefficient orders, the cjxl defaults |
| [Round 6: float samples](devlog/2026-11-18-round-06-float-samples.md) | §20-24 — PFM front-end, fp32/fp16 encode and decode |
| [Round 7: progressive lossless + TOC permutation](devlog/2026-11-18-round-07-progressive-lossless-toc.md) | §25-28 — multi-pass modular frames, TOC permutation decode, `--progressive` |
| [Round 8: effort ladder + TOC encoding + patches](devlog/2026-11-18-round-08-effort-ladder-toc-encode.md) | §29-34 — `--effort 1..10`, encoder TOC permutation, reference patches |
| [Round 10: fp16 patches](devlog/2026-11-18-round-10-fp16-patches.md) | §35 — binary16 reference patches, both directions |
| [Round 11: lossy VarDCT patches](devlog/2026-11-18-round-11-lossy-vardct-patches.md) | §36 — the patch dictionary for lossy VarDCT frames |

## The commit era: one devlog per commit

| Landed | Report | Scope |
|---|---|---|
| 2026-11-29 | [lossy pipeline: EPF, upsampling, noise](devlog/2026-11-29-lossy-pipeline-epf-upsampling-noise.md) | §37-39 — the three missing render-pipeline stages, encoder + decoder |
| 2026-12-07 | [full VarDCT pixel decoder (varblocks)](devlog/2026-12-07-vardct-pixel-decoder-varblocks.md) | §40-46 — 27 AC strategies, quant tables, entropy contexts; default cjxl lossy decodes pixel-exactly |
| 2026-12-08 | [progressive lossy VarDCT](devlog/2026-12-08-progressive-lossy-vardct.md) | §47-51 — kDCFrame + multi-pass AC, both directions |
| 2026-12-09 | [`bitio` package extraction](devlog/2026-12-09-bitio-package-extraction.md) | §N+1 — bit-level I/O into its own package |
| 2026-12-09 | [package split: four modules](devlog/2026-12-09-package-split-four-modules.md) | §N+2-5 — `jxl-bits`, `jxl-entropy`, `jxl-modular`, `jxl-headers`; `modules/` relocation; per-package READMEs |
| 2026-12-10 | [English docs; `jxl-patches`](devlog/2026-12-10-english-docs-jxl-patches.md) | §N+6 — Russian comments/READMEs translated, the patches package |
| 2026-12-12 | [PNG I/O + lossless resources](devlog/2026-12-12-png-io-lossless-resources.md) | §N+7 — PNG read/write via zig-png, lossless-path memory optimizations |
| 2026-12-13 | [predictor-set policy + cjxl benchmark](devlog/2026-12-13-predictor-policy-cjxl-benchmark.md) | §N+8 — libjxl's per-effort predictor candidates; `docs/` split |
| 2026-12-13 | [lossless encode speedup](devlog/2026-12-13-lossless-encode-speedup-bit-identical.md) | §N+9 — bit-identical 1.8x encode, 8-18% lower peak RAM |
| 2026-12-13 | [tree-training sampling](devlog/2026-12-13-tree-training-sampling.md) | §N+10 — libjxl-parity sampling: 1.65x encode, −40% CPU, lower RAM |
| 2026-12-19 | [MA-tree split-phase profile](devlog/2026-12-19-ma-tree-split-phase-profile.md) | §N+11 — the fill floor measured and established, layout hardening |
| 2026-12-20 | [parallel split lanes + peak RAM](devlog/2026-12-20-parallel-split-lanes-peak-ram.md) | §N+12 — parallelized `findBestSplit`, timing/tracing tools |
| 2026-12-20 | [8-byte tokens + patch scratch](devlog/2026-12-20-byte-tokens-patch-scratch.md) | §N+13 — exact token-block capacity, page-allocated patch scratch |
| 2026-12-20 | [resource round 3, rebased](devlog/2026-12-20-lossless-resources-round3-rebased.md) | §N+14 — stream-plane frees, palette-scan dedup, LZ77-adoption ownership fix |
| 2026-12-21 | [lighter MA-tree training](devlog/2026-12-21-ma-tree-training-encode-round.md) | — parallel split + group streams, tok-only training storage; bit-identical output |
| 2026-12-21 | [patch-search transients](devlog/2026-12-21-patch-search-transients.md) | — search queue and DFS stack packed to 4-byte offsets |
| 2026-12-27 | [FindBestSplit constant-property fill skip](devlog/2026-12-27-findbestsplit-constant-prop-skip.md) | — skip the fill+sweep when a property is single-valued in the node; −20% fill volume, −11% encode wall, bit-identical output |
| 2026-12-27 | [precise training reservations + instrumentation](devlog/2026-12-27-precise-training-reservations-instrumentation.md) | — exact column capacity (−14 MiB requested), split sub-phase timers, gather RSS points, big-alloc tracer; the gather-phase peak composition established |
| 2026-12-27 | [`--profile` sampling CPU profiler](devlog/2026-12-27-profile-flag.md) | — 1 kHz ITIMER_PROF histogram + offline addr2line symbolization |
| 2026-12-27 | [Windows timing probes](devlog/2026-12-27-timing-portable-windows.md) | — the sys probes hoisted into jxl-bits, Windows implementations |
| 2026-12-27 | [training-buffer frees](devlog/2026-12-27-training-buffer-frees.md) | — the pixel/diff sub-samples released before the gather peak |
| 2026-12-27 | [rows derivation without the barrier](devlog/2026-12-27-row-derivation-no-barrier.md) | — split-search rows derived from donor fill tables; the lane barrier gone; training buffers freed before the gather peak |
| 2026-12-27 | [effort-7 tier round](devlog/2026-12-27-e7-tier-mpv-uint.md) | — default tier takes mpv 256 + kBest hybrid-uint: −0.37% corpus at +7% CPU, RSS flat |
| 2026-12-27 | [effort 11: kTectonicPlate](devlog/2026-12-27-effort-11-tectonic-plate.md) | — the cjxl `-e 11` expert tier: 2 probes + 24/20 attempt matrices, reference-property trees, NoWP/Zero/Best/Weighted/Select probes; fixes the latent gather references-plane width and the NEC reference-property copy (decoder-side, cjxl-e11 interop); both-direction pixel-exact interop, 206/206 tests |
| 2026-12-28 | [keyed chunk-pipelined fill](devlog/2026-12-28-keyed-chunk-pipelined-fill.md) | — the split-search histogram fill keyed and software-pipelined: −17% encode CPU, bit-identical output, RSS flat |
| 2026-12-28 | [in-place RLE materialization](devlog/2026-12-28-inplace-rle-lz77.md) | — `ApplyLZ77_RLE` compacts the token streams in place; the whole-token-block entropy transient and its alloc/copy CPU gone; bit-identical |
| 2026-12-28 | [u24 dedup-table entries](devlog/2026-12-28-u24-dedup-entries.md) | — gather-phase dedup entries packed 3 bytes wide with in-place widening: −8..16 MiB gather-peak RAM, bit-identical |
| 2026-12-28 | [instrumentation build switch](devlog/2026-12-28-instrumentation-build-switch.md) | — `-Dinstrumentation=false` compiles the `--timing`/`--profile`/memtrace family out (comptime-folded probes, no clocks/logs/strings/counting allocator, flags rejected; byte-identical codestreams); root-decl switch for library consumers; fixes the default Windows build broken by the profiler round |
| 2026-12-28 | [--memtrace: a flag of its own](devlog/2026-12-28-memtrace-flag.md) | — memory tracing (live-set reports + the ≥4 MiB big-alloc tracer, `/tmp/zjxl-mem.log`) split from `--timing` into `--memtrace`; the tracer no longer logs unflagged runs; flags independent, codestreams byte-identical |
| 2026-12-28 | [instrumentation off by default](devlog/2026-12-28-instrumentation-default-off.md) | — a plain build is the lean form at every level: `-Dinstrumentation` defaults to false and the root-decl convention defaults to absent=off (opt in with `pub const jxl_instrumentation = true;`); tests 206/206 both ways, module suites green folded, the default binary carries zero instrumentation strings/symbols, Windows compiles both ways |

## Housekeeping

Docs-only commits without dedicated devlogs (2026-12-26): `AGENTS.md`
working conventions (`2b49411`), README repositioned around the
reusable-library goal (`db239de`), stale test counts refreshed
(`5098d9e`).
