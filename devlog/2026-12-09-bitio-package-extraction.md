# N+1. Bit-level I/O delegated to the `bitio` package

*§N+1 of the original CHANGES.md. Landed 2026-12-09 in commit `29a130a`
("delegate part of bit_io module to a separate package").*

**Before**: `src/base/bit_io.zig` was a self-contained port of libjxl
`dec_bit_reader.h` / `enc_bit_writer.h` — its own 64-bit accumulator,
refill, skip and writer logic.

**Implemented**: the accumulator mechanics now live in the `bitio`
dependency (`zig-bitio` 0.2.0, path dependency `../zig-bitio`);
`base/bit_io.zig` is a thin adapter that keeps the libjxl semantics on
top (silent zero-padded overread flagged by `close()` /
`allReadsWithinBounds()`, `skipBits` section skipping, growing
zero-padded writer buffer). The public API (`BitReader`, `BitWriter`,
all method signatures) is unchanged — no call sites were touched.

What was contributed back to bitio for this:
- bulk refill with the libjxl overlap trick: optional Source protocol
  methods `peekU64LE` / `advanceBytes` let `FastBitReader` refill with a
  single little-endian 64-bit load (`acc |= le << cnt` is OR-idempotent
  for the overlap; `cnt |= 56` mirrors `bits_in_buf |= 56`);
- `PaddedSliceSource`: reads past the end of the stream return zeros and
  never fail — the codec flags the overshoot itself via `bitPosition()`,
  exactly like `BitReader::Close`;
- `peekBitsPadAny(n)` runtime-width zero-padded peek (1..56) and
  `FastBitWriter.flushReady()` (drain without aligning);
- counters widened `u7` -> `usize` (byte-sized counters cost up to 3x on
  x86 due to partial-register stalls) and a `discard(64)` shift-UB fix.

**Benchmarks** (ReleaseFast, single core, 8 MiB payload, mixed widths
1..56 — the adapter replaces the previous port one-to-one):
- read, runtime widths: 2.3 -> 2.9 GB/s (+21%)
- read, comptime widths: 1.58 -> 1.62 GB/s (=)
- read, single bits: 0.12 -> 0.35 GB/s (2.9x, the ANS/entropy hot path)
- write, growing buffer: 0.40 -> 0.62 GB/s (+53%)

**Validation**: the full suite (327 tests: modular roundtrips, ANS stress,
ICC, patches, animations, lossy VarDCT, JPEG transcode) passes bit-exactly
in Debug and ReleaseFast.

