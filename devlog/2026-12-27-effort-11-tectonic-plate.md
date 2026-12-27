# Effort 11: the kTectonicPlate expert tier (cjxl `-e 11`)

## What changed

The lossless PNG -> JXL path gains the encoder tier libjxl v0.12.0 gates
behind `cjxl --allow_expert_options`: **effort 11**, SpeedTier
`kTectonicPlate` — "somewhat denser lossless compression at an extreme
compute cost" (cjxl's own help text). Before this change the tier was
missing functionality, not ratio tuning: nothing in the encoder could
reach it.

- **CLI**: `jxltool encode in.png out.jxl -e 11 --allow-expert-options`
  (the flag mirrors cjxl's expert gate; `-e 11` without it is an error,
  checked after the whole flag pass so order does not matter).
- **Driver** (`encoder.encodeTectonic`): the port of enc_frame.cc's
  kTectonicPlate block — first the two palette probes, then either the
  LessPalette or the MorePalette attempt matrix (their sizes decide,
  `probeA <= probeB` -> LessPalette, exactly libjxl's rule), every
  attempt a complete codestream; the smallest wins and is emitted.
- **Attempt matrices**, transcribed state-by-state from
  `TectonicPlateSettingsLessPalette` (24 attempts) and
  `TectonicPlateSettingsMorePalette` (20): every attempt is a kGlacier
  frame with `max_properties = 4` and varies the group size (128..1024),
  `palette_colors` (0/1024/70000), the channel-palette percentages
  (0/95 global, 0/80 group), `nb_repeats` (0/0.01/0.5/0.9/0.95/1.0),
  the tree mode (default / kNoWP), the training predictor set
  (Variable/Zero/Best/Weighted/Select) and patches (default/off).
- **Encoder knobs the attempts needed** (previously unreachable, wired
  through `EncodeOptions`): `max_properties` (previous-channel reference
  properties in the tree-training property list, capped by the channel
  count like enc_modular.cc), `wp_tree_mode_no_wp` (libjxl
  TreeMode::kNoWP: strips the Weighted candidate and the WP property
  from training), `predictor_override` (the training predictor set) and
  `nb_repeats_full` (libjxl's `options.nb_repeats` verbatim — it scales
  both the gather and the property-quantization fractions, unlike the
  gather-only `--nb-repeats` CLI).
- The weighted-predictor mode search is now gated exactly like libjxl's
  `PredictorHasWeighted(options.predictor) && tree mode != kNoWP`.
- **Two latent bugs the first e11 test flushed out** (both in code the
  e1-e10 paths never execute with nonzero knobs):
  1. `gatherTreeData`'s reference plane was allocated `max_properties`
     wide instead of `4 * max_properties` — `precomputeReferences`
     writes four entries (|v|, v, |v - pred|, v - pred) per referenced
     channel, so the RGBA attempts wrote out of bounds (a bounds-check
     crash in Debug, silent adjacent-row corruption in ReleaseFast).
  2. The shared no-edge-cases property path (`detail.predict` with
     `kNoEdgeCases`) skipped the reference-channel property copy under
     the pre-eleven assumption that "tree training never reads slots >=
     kNumNonrefProperties" — which any reference-property tree breaks.
     The NEC paths now copy the reference properties like the general
     path. This fixes **both sides**: the e11 training gather (the tree
     is trained on real reference values) and the **decoder**, whose
     NEC fast path would have mis-evaluated reference-property splits at
     interior pixels — i.e. decoding of cjxl `-e 11` files. Validated
     below: cjxl e11 files now decode pixel-exactly.

## Measurements

`-e 11` on the two small art images (the tier is per-attempt
glacier-shaped: its cost scales with the e10 ladder and is not run on
the multi-megapixel corpus here; ReleaseFast, 2-core VM):

| image | e7 default | e9 default | e10 full-training | **zig-jxl e11** | cjxl v0.12.0 e11 | e11 vs e10 | e11 vs cjxl e11 |
|---|---:|---:|---:|---:|---:|---:|---:|
| c66d1981bb39 | 70,122 | 64,450 | 62,653 | **57,787** | 56,888 | −7.8% | +1.6% |
| c73843eea746 | 172,111 | 168,582 | 167,623 | **150,646** | 151,654 | −10.1% | −0.7% |

(e9/e10-full columns from the benchmark tables; both encoders' e11 runs
pick per-image what the single-tier ladders cannot — the c738 series
prefers unpaletted reference-property trees, the web-art series the
paletted shapes, and the probe pair routes each image accordingly.)

Wall time: 3m33s (c66d1981bb39, 26 attempts) and 6m47s (c73843eea746)
single-threaded-ish on the 2-core VM — the "extreme compute cost" of the
tier, like cjxl's. The attempts run sequentially here (each keeps the
encoder's internal lanes); libjxl runs its attempts on the thread pool,
which trades N concurrent encoder peaks for wall time — this port keeps
the peak at one attempt's RSS instead (the sequential form's peak RSS
is the same as any e10 encode of the same geometry).

## Interop and regression

- **djxl (libjxl v0.12.0) decodes every zig-jxl e11 output pixel-exactly**
  (both images, RGBA incl. ICC).
- **zig-jxl decodes cjxl `-e 11 --allow_expert_options` outputs
  pixel-exactly** — the decoder-side reference-property path exercised on
  real cjxl e11 trees (this is the check the NEC fix enables; before the
  fix, interior-pixel property evaluation would diverge on any
  reference-property split).
- `zig build test`: 206/206 (a new roundtrip test drives `encodeTectonic`
  over 8-bit RGBA and 16-bit RGB inputs — both probe outcomes, the
  reference-property gather/split/tokenize/decode chain end to end).
- Efforts 1-10 and every non-e11 mode (`-p`, `--responsive`,
  `--patches`, `--group-order`, fixed-effort combos) byte-identical to
  the previous build, `cmp`-verified per mode (the NEC/reference changes
  are no-ops when `max_properties == 0`).
- `-d D -e 11` clamps to effort 10 like libjxl's kTectonicPlate ->
  kGlacier lossy fallback; `-e 11` refuses PFM float input and
  animations (documented restrictions).

## Alternatives rejected

- **Porting the attempt pool parallelism**: concurrent attempts multiply
  peak RSS by the pool width; the sequential form costs only wall time
  on many-core boxes and keeps the memory profile of a plain encode.
  cjxl's own sequential-CPU work is the same.
- **A "better" attempt matrix**: the libjxl matrices were transcribed
  verbatim (state-by-state, including the attempts that look
  individually unpromising — Weighted/Select probes, the 0.01-sampling
  Zero probe) so that `-e 11` behaves like cjxl's, warts included. The
  matrices are the spec of the tier; tuning them is future work with
  its own measurements.
- **Extending effort 11 to PFM/animations**: mechanically possible but
  unvalidatable here at reasonable cost; the restrictions are explicit
  and reversible.
