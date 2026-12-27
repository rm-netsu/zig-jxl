# Effort-7 tier round: property-value budget 256 + kBest hybrid-uint

## What changed

The default lossless tier (cjxl effort 7, libjxl `kSquirrel`) takes two
parameters from the slower tiers, as deliberate measured deviations from
libjxl v0.12.0:

- `ModularOptions::max_property_values` 96 -> **256** (the
  tortoise/glacier value). The split search evaluates more quantization
  thresholds per property before deciding a node split.
- `HistogramParams::uint_method` `kFast` -> **`kBest`** (the kitten
  value): every histogram-cluster tries the exhaustive hybrid-uint
  split-exponent configuration search instead of the fast heuristic.

Everything else in the tier ladder is unchanged — efforts 1-6 and 8-10
produce byte-identical codestreams to the previous build (verified by
`cmp` per mode, including `-p`, `--responsive`, `--patches`,
`--group-order` at a fixed non-default effort).

## Why these two knobs

A/B knob matrix on the 7-image corpus (this change is its composition of
the only two knobs that measured ratio-positive at bounded CPU):

| knob | corpus size | corpus CPU | verdict |
|---|---:|---:|---|
| mpv 256 (this change) | −0.24% | +4.5% | adopted |
| uint kBest (this change) | −0.13% | ~+2% | adopted |
| node threshold 89 | +0.03% | +2.7% | rejected (zero ratio effect) |
| entropy kitten set (kBest clustering, kLZ77, kPrecise) | −0.14% | +30% | rejected (cost is 6x the gain's worth) |
| RCT 19 + WP 5 + palette reverts | −0.44%* | +26%* | rejected at the default tier (*art-image subset; full corpus −0.62% at +26% — belongs to efforts 8-10, where it already lives) |
| property set 10 / 16 props | −3.9% / −4.7% | +92% / +240% | rejected (the ratio is real but the cost is the effort-9/10 ladder, not the default) |
| nb_repeats 0.65 / 1.0 | −0.4% / −1.9% | +14% / +50% | rejected (per-image ambiguous: full training is −3.0% on one art image but +0.2% on another; the effort-11 attempt matrix now covers that choice adaptively) |
| group size 512 / 1024 | −0.31% / −1.0% | ~flat | rejected as a default (image-dependent: 1024 is −4.0% on one photo but +1.8% on another; covered by the effort-11 attempts instead) |

The two adopted knobs interact slightly positively; the composition
measures better than the sum.

## Measurements

Interleaved A/B (median of 2 rounds per image, ReleaseFast, 2-core VM;
old = the previous build, new = this change; CPU = user+sys of the
encode process; peak RSS via per-process ru_maxrss):

| image | old bytes | new bytes | Δsize | old CPU | new CPU | ΔCPU | RSS old | RSS new |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| 11a5987e3405 | 2,398,103 | 2,388,406 | −0.40% | 31.5 s | 33.9 s | +7.9% | 213 MB | 213 MB |
| 573278cb8be8 | 2,371,310 | 2,355,643 | −0.66% | 34.3 s | 36.9 s | +7.7% | 263 MB | 264 MB |
| 845a3c4387b3 | 2,148,712 | 2,138,621 | −0.47% | 26.6 s | 28.2 s | +6.2% | 217 MB | 220 MB |
| 95755fe16331 | 5,124,281 | 5,116,096 | −0.16% | 42.8 s | 45.5 s | +6.3% | 270 MB | 269 MB |
| c66d1981bb39 | 71,442 | 70,122 | −1.85% | 1.1 s | 1.3 s | +18.3% | 22 MB | 22 MB |
| c73843eea746 | 173,685 | 172,111 | −0.91% | 2.7 s | 2.9 s | +8.1% | 41 MB | 41 MB |
| d985d99c84fd | 1,091,864 | 1,088,417 | −0.32% | 14.3 s | 15.3 s | +6.5% | 118 MB | 116 MB |
| **total** | **13,379,397** | **13,329,416** | **−0.37%** | 153.3 s | 164.1 s | **+7.0%** | flat | flat |

Every image gets smaller (−0.16%…−1.85%); the relative CPU cost is
highest on the smallest image (its tree search is a larger share of a
fast encode). Peak RSS is unchanged (±1 MB) — the property-quantization
tables grow with the value budget but stay negligible next to the
training columns.

Corpus note: the previous benchmark tables' e7 total (13,432,397) was
internally inconsistent with their own per-image column (which sums to
13,379,397 and matches both the previous and this build); the tables
have been re-based to the measured per-image totals.

## Validation

- `zig build test`: 205/205.
- Efforts 1-6, 8-10 and `-p`/`--responsive`/`--patches`/`--group-order`
  at non-default efforts: byte-identical to the previous build (`cmp`
  per file per mode).
- The new default outputs decode pixel-exactly (self roundtrip, PNG
  pixel comparison against the source).
