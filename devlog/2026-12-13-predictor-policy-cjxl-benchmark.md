# N+8. Lossless ratio: predictor-set policy + the cjxl compression benchmark + docs split

*§N+8 of the original CHANGES.md. Landed 2026-12-13 in commit `3389924`
("Lossless ratio: predictor-set policy + cjxl benchmark + docs split").*

**libjxl/cjxl**: the lossless modular tree training uses a per-tier
`ModularOptions::predictor` candidate set (enc_modular.cc's
`kUndefinedPredictor` ladder): `Predictor::Variable` at kGlacier only,
`Predictor::Best` {Gradient, Weighted} at efforts 3-9, `Predictor::Weighted`
at falcon, `Predictor::Gradient` at thunder/lightning, and
`Predictor::Zero` for Squeeze residuals / lossy-palette indices. Separately,
cjxl's lossless default is a *distance-1.0 lossy VarDCT* encode (`-d 0` must
be passed for its lossless path), and efforts 7-9 route frames with > 8
groups through the streaming encoder (per-group local trees, a deliberate
ratio handicap for flat memory use) — only `-e 10` always takes the classic
global-tree path.

**Port before**: the tree-training predictor set was hardcoded to the full
Variable set in `stream.trainTree` (an undocumented accident rather than a
policy); there was no measurement of where the lossless ratio stands
against reference `cjxl`, and the README carried every detail inline.

**Implemented**:
- **Predictor-set policy, wired and measured**: `ModularOptions.predictor`
  (the existing, unused field) now flows from the encoder into
  `stream.trainTree` (`setPredictor(opts.predictor, …)`; undefined keeps
  Variable for compatibility with the other callers). `FrameEncoder.predictorSet`
  pins the port's policy: the full **Variable set for every frame type and
  effort** — measured against libjxl's choices on the sample corpus:
  Best (e7, flat art) 73,990 vs Variable 69,097 = **6.7% larger**;
  Best (e7, mixed art) 177,308 vs 173,885 = 2.0% larger;
  Zero (squeeze, 3 images) 0.2-0.6% larger than Variable. The candidate
  set is purely an encoder-side search decision (tree tokens code the
  spec predictor enums), so this never affects validity — verified by
  `djxl` decoding and by the full in-tree suite.
- **`--timing`** (`jxltool encode … --timing`): per-stage wall-clock
  breakdown (channels / patches / global transforms / local transforms /
  tree+tokenize) to stderr, via `codec.encoder.timing` — used to profile
  the lossless path (tree training is 90%+ of a default encode).
- **Lossless benchmark vs cjxl v0.12.0** (`docs/lossless-benchmarks.md`,
  `validation/bench_lossless.sh` + `validation/verify_lossless.py`):
  7-image corpus (photos + art, 23.5 MB), both
  codecs, efforts 7/9/10 lossless (`-d 0` for cjxl — its plain default is
  lossy and gets max-diff-255 output, so it is a different race), squeeze
  variant, group-size variant. Results: **zig-jxl `-e 7` (default) is
  3.0% smaller than `cjxl -d 0 -e 7` by corpus total (5.1% per-image
  geometric mean), smaller on every single image**; **zig-jxl `-e 9` is
  4.0% smaller than `cjxl -d 0 -e 9`** (6.1% per-image mean) and only
  0.7% above `cjxl -d 0 -e 10`; at equal max effort the port lands
  within −0.9%…+2.1% per image of `cjxl -d 0 -e 10` (+0.6% by total —
  parity, same algorithm family).
  Root causes measured and documented: cjxl's streaming handicap at
  e7-e9 (local trees, > 8 groups), the Variable-set/full-sample tree
  training of this port, and Squeeze/patches being ratio-neutral-to-
  negative on this corpus for both codecs. Every benchmark file was
  verified lossless by decoding back to the source pixels
  (`validation/verify_lossless.py`, PIL byte-compare) and the interop was
  checked both ways (djxl decodes port files; the port decodes cjxl
  files; both pixel-exact).
- **README split into docs/**: the README keeps the scope summary, layout,
  build, quick start, the benchmark table and one-paragraph summaries;
  the detailed material moved verbatim into `docs/features.md` (per-feature
  walkthroughs + full restrictions), `docs/cli.md` (full CLI reference and
  option semantics), `docs/validation.md` (in-tree + external validation
  detail) and `docs/lossless-benchmarks.md` (the benchmark above).

**Validation**: `zig build test` 204/204 and the jxl-modular package tests
pass with the predictor wiring; `jxldbg` structure dumps unchanged for
non-responsive frames (the Variable policy byte-matches the previous
build's non-responsive output — `cmp`-verified on the corpus); djxl
decodes `-e 7`/`-e 9`/`-e 10`/`-R 1` outputs pixel-exactly; the full
losslessness sweep above passes 7/7.

