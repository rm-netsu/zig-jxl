# jxltool CLI reference

`jxltool` is the CLI front-end of the library. Every option maps onto a
libjxl/cjxl knob; the mapping is noted inline.

```
jxltool encode <input.pnm|input.png> <output.jxl> [--group-size-shift 0..3]
                  [--responsive 0|1] [--progressive|-p] [--colorspace -1..41]
                  [--palette-colors N] [--channel-colors-global-pct F]
                  [--channel-colors-group-pct F] [--icc <file.icc>]
                  [--resampling 1|2|4|8] [--effort 1..10] [--group-order 0|1]
                  [--allow-expert-options]  # permits --effort 11 (cjxl
                                           # --allow_expert_options)
                  [--patches -1|0|1]   # reference patches (cjxl --patches)
                  [--nb-repeats F]     # MA-tree training sampling fraction
                                       # 0..1 (default: effort tier's
                                       # libjxl nb_repeats — e7 0.5,
                                       # e9/e10 0.65; 1 = train on every
                                       # pixel, best ratio, slowest)
                  [--timing]           # per-stage encode timing + the
                                       # peak-RSS trace to stderr (each
                                       # stage that raised the HWM is
                                       # tagged; the entropy stage and
                                       # the writeFrame sub-stages are
                                       # timed too; ends with one
                                       # peak-rss line)
                  [--memtrace]         # memory tracing, a separate
                                       # instrumentation class from
                                       # --timing: live-set reports
                                       # (requested bytes alive at each
                                       # stage) and the >=4 MiB
                                       # big-alloc tracer, to
                                       # /tmp/zjxl-mem.log
                  [--profile]          # sampling CPU profiler (1 kHz
                                       # ITIMER_PROF): prints a
                                       # "count address" histogram of
                                       # the encode to stderr for
                                       # offline addr2line
                                       # symbolization
                  [-d/--distance D]    # lossy VarDCT (RGB input, D > 0);
                                       # patches default on at effort >= 7
                  [--epf 0..3]         # lossy loop filter (cjxl --epf;
                                       # a decoder-side-only stage)
                  [--photon-noise ISO] # film-grain noise (cjxl
                                       # --photon_noise_iso) for -d
                  [-p/--progressive]   # with -d: cjxl -p lossy = DC frame
                                       # + 3-pass AC
                  [--progressive-dc 0|1]  # cjxl --progressive_dc (DC frame)
                  [--progressive-ac]   # cjxl --progressive_ac (3-pass AC)
                  [--qprogressive-ac]  # cjxl --qprogressive_ac (2-pass AC)
jxltool encode <input.pfm> <output.jxl> [--float16] [encode options]
jxltool decode <input.jxl> <output.pnm|output.png> [--dump-icc <file.icc>]
                                        [--linear] # --linear: PFM output
                                        # (lossy frames decode to linear-
                                        # sRGB floats); a .png output name
                                        # streams a PNG tagged with the
                                        # codestream's color declaration
jxltool decode-anim <input.jxl> <out_prefix>      # JXL -> per-frame PAMs
jxltool encode-anim <out.jxl> <f1.pnm|f1.png> [f2.png ...] [--duration-ms N]
                  [--loops N] [--group-size-shift N] [--responsive 0|1]
                  [--progressive|-p] [--effort 1..10] [--group-order 0|1]
                  [--patches -1|0|1]
jxltool jpeg-roundtrip <input.jpg> <output.jpg>     # parse -> write, verify
jxltool jpeg-transcode <input.jpg> <output.jxl>     # JPEG -> JXL (VarDCT)
                  [--brotli-effort 0..11] [--no-cfl] [--no-coeff-reorder]
                  [--group-order 0|1]
jxltool jpeg-untranscode <input.jxl> <output.jpg>   # JXL -> original JPEG
```

## Input and output formats

PNM images are read/written as P5 (gray), P6 (RGB), 8 or 16 bits per sample;
alpha is carried via P7 (PAM) with `TUPLTYPE GRAYSCALE_ALPHA` / `RGB_ALPHA`.

**PNG images** (the zig-png dependency) read as gray/RGB ± alpha at
1..16 bits — packed-scanline decode keeps 16-bit samples exact, 1/2/4-bit
gray scales to 8-bit, indexed images expand through PLTE/tRNS,
truecolor/grayscale tRNS becomes a binary alpha channel and Adam7 rows
scatter by pass geometry — and write back at 8/16 bits with adaptive
filtering. **Color metadata rides along in both directions** in PNG
priority order (cICP > iCCP > sRGB > cHRM/gAMA): iCCP profiles pass
byte-exactly through the codestream's ICC stream, cICP/sRGB/cHRM/gAMA map
onto the JXL ColorEncoding enums (and custom white-point/primaries/gamma
fields for anything non-standard) and back onto sRGB/iCCP/cICP/cHRM+gAMA
chunks, so a tagged PNG roundtrips with its color declaration intact (the
`--icc` option still overrides everything; unmappable declarations warn
and fall back to sRGB). PNG input streams scanline-by-scanline (the
source file never sits whole in RAM) and `.png` output streams rows into
the destination — float samples to `.png` are refused with a hint to use
`.pfm`.

**PFM images (PF/Pf)** carry 32-bit float samples (HDR, values outside
[0,1] and negative included): they encode as float-sample codestreams
(fp32 by default, `--float16` as binary16 patterns — the encoder refuses
values not exactly representable in the target format) and decode back to
PFM with values bit-identical to `djxl`'s PFM output.

## Option semantics

`--resampling 2|4|8`
downsamples at encode time (box filter in float space for PFM) and the
decoder applies the NLEE upsampler.

`--group-size-shift` selects the modular group size (128 << shift).

`--effort 1..10` mirrors cjxl `-e` (7 = the default kSquirrel heuristics):
efforts 8-10 are the slower libjxl tiers (kKitten/kTortoise/kGlacier) with
cost-based palette reverts (`maybe_do_transform`), wider tree-training
property sets, more RCT candidates (9/19), the weighted-predictor mode
search (`EstimateWPCost`, per-stream WP headers) and the matching entropy
parameters (kBest clustering, kLZ77/kOptimal); efforts 1-6 are the faster
tiers (fixed trees at 1-3, the global YCoCg at 1-4, tightened property
set). Non-responsive and squeeze frames alike train their MA trees with
the full Variable predictor set (all 14 decoder-side predictors as leaf
candidates) at every effort — a deliberate deviation from libjxl's
per-tier sets (`Predictor::Best` at efforts 3-9, `Predictor::Zero` for
squeeze residuals) that measures 2-7% smaller output on art-like images
and 0.2-0.6% smaller on squeezed frames. The effort-7 tier additionally
takes two slower-tier parameters as measured deviations (the 256
property-value budget and the kBest hybrid-uint search — see the
effort-7 tier round in docs/lossless-benchmarks.md).

`--effort 11` (with `--allow-expert-options`, mirroring cjxl's expert
gate) is the kTectonicPlate tier: a two-probe palette test picks one of
libjxl's two attempt matrices (24 palette-light / 20 palette-heavy
variants), every attempt is a complete kGlacier-frame encode with the
previous-channel reference properties enabled (`max_properties = 4`)
varying group size, palettes, sampling, tree mode, predictor set and
patches, and the smallest codestream wins (measured −8..−10% vs effort
10 on art images, at many-minutes-per-megapixel encode cost — the
cjxl-documented "extreme compute"). Restrictions: integer input only
(no PFM), lossless only (`-d D` clamps to effort 10, like libjxl's
kTectonicPlate lossy fallback), no animations; `--nb-repeats` is an
attempt-owned knob at effort 11 and is ignored. Under `--timing`, each
attempt prints its label and size (`[tectonic] attempt N: ...`).

`--group-order 1` writes the TOC with the center-first section
permutation (cjxl `--group_order=1`): the Lehmer-coded permutation over the
kPermutationContexts histograms, sections emitted in physical order — the
written permutation values are identical to cjxl's for the same geometry
(checked over many layouts, incl. 2-pass progressive frames).

`--responsive 1` enables the Squeeze transform (cjxl `-R 1`),
`--progressive` / `-p` writes a 2-pass progressive codestream (cjxl `-p`'s
lossless qprogressive shape: Squeeze residuals split across passes by
their downsampling bracket) and the decoder accepts any multi-pass
modular frame, including cjxl `-p` animations. `--colorspace`
selects a fixed RCT or the per-group RCT search (-1, the default), and
the palette options mirror cjxl's `--modular_palette_colors` /
`--modular_channel_colors_global_percent` /
`--modular_channel_colors_group_percent`.

`--timing` prints the encoder's per-stage wall-clock times (channel setup,
patch search, global transforms, per-group transforms, tree training +
tokenization, entropy coding) to stderr — a development aid for profiling
the lossless path. It also reports the process RSS high-water mark each
time a stage raises it. The entropy histogram build breaks down
into `hist:*`/`hc:*` sub-stages, the frame write into `wf:*`
sub-stages, and the encode ends with a single `peak-rss` line
(getrusage ru_maxrss).

`--memtrace` is the memory-tracing class, deliberately *not* part of
`--timing`: the stage clocks answer "where does the time go", the
memory tracer "what is alive, and who allocated it". It writes one
`[mem] live at <stage>` line per stage (requested live bytes of the
process, measured by a counting allocator) plus one `[mem] big alloc`
line per allocation of 4 MiB or more (with its call site), to
`/tmp/zjxl-mem.log` on Linux (stderr elsewhere) — the attribution that
peak-RSS numbers alone cannot give. The flags are independent: neither
implies the other, and `--timing --memtrace` combines both profiles.

Build-time switch: the whole instrumentation family (`--timing`,
`--memtrace`, `--profile`) is compiled out by default — a plain
`zig build` is the lean form. A build with `-Dinstrumentation=true`
(see README) compiles the family in; without it the flags are
rejected with a clear error, the counting allocator is not mounted,
and nothing writes `/tmp` logs. Codestreams are byte-identical
either way. The same switch also governs library consumers: declare
`pub const jxl_instrumentation = true;` in your root file to opt in
(see `modules/bits/src/sys.zig`).
