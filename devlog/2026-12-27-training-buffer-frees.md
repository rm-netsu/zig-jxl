# Tree-training sample buffers freed before the gather peak

*Round date: 2026-12-27.*

## Goal

Cut lossless-encode peak RAM without touching one output byte. The
gather phase is the process peak on training-heavy images (planes +
training columns + the 1.5x-sized dedup table coexist there — 276 MiB
on `#6(95755fe1)` at 2048x2048), and the memtrace live-set reports
(`jxltool --timing`, /tmp/zjxl-mem.log) showed the tree-training
scratch holding memory it no longer needed at exactly that moment.

## What was done

`trainTree` collects three scratch sets before the tree is learned:

- `pixel_samples` / `diff_samples` — a 10% geometric sub-sample of
  every channel's pixels and their horizontal differences
  (`CollectPixelSamples`, consumed by `PreQuantizeProperties` to build
  the per-property quantization thresholds); at effort 7 this is 5% of
  the pixels as two `pixel_type` lists;
- `group_pixel_count` / `channel_pixel_count` — per-group/channel
  pixel counts (u32 lists).

All four were held to the end of `trainTree` by their `defer`s —
through the whole gather phase and the split search. The quantization
thresholds are fixed the moment `preQuantizeProperties` returns, so
the lists are dead from there on; `trainTree` now frees them
(`clearAndFree`) right after that stage, before the gather phase
allocates the training columns and the dedup table.

## Measurements

7-image corpus, effort 7 default, ReleaseFast; A/B = interleaved
medians (2 rounds):

- `#6(95755fe1)`: peak RSS 276.2 → 269.3 MiB (**−6.9 MiB**) — the
  freed lists (5% of 16.7M pixels × 4 B × 2 + counts) leaving the
  gather peak.
- The other images' peaks are unchanged: their high-water marks are
  set by later stages (tokenize/entropy transients), which the gather
  peak does not dominate; the freed bytes still reduce the transient
  live set during training, just not the process maximum.

## Validation

`zig build test` 205/205; output byte-identical on all 7 corpus images
and over the option-mode sweep (the lists are write-once inputs to the
threshold computation; their lifetime change is invisible to the
bitstream).
