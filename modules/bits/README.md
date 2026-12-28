# jxl-bits

The bit level of the JPEG XL codec: bit-level I/O, field coders, and small
numeric utilities. A bit-exact port of libjxl (`dec_bit_reader.h` /
`enc_bit_writer.h` / `fields.h` / `quant_weights.h`).

The lowest package of the `zig-jxl` stack: **depends on nothing but `bitio`
and the standard library**. All packages above it (`jxl-entropy`,
`jxl-modular`, `jxl`) import it as the `bits` module.

## Contents (`src/`)

| File | Contents |
| --- | --- |
| `bit_io.zig` | `BitReader` / `BitWriter` — an adapter over `bitio` with libjxl semantics: silent zero-padded re-reads past the end of the stream (detected by `close()` / `allReadsWithinBounds()`), `skipBits` sections, a growing zero-padded write buffer. LSB-first, little-endian — as in the JPEG XL specification |
| `bits.zig` | `floorLog2Nonzero`, `ceilLog2Nonzero`, `divCeil`, `roundUpTo`, ... |
| `fields.zig` | Header field coders: `U32Coder` (+`val`/`bitsOffset`/`bitsDistr`), `Bundle`, `SizeWriter`, `LZ77Params`, `storeVarLenUint8/16`, `decodeVarLenUint8/16` |
| `hybrid_uint.zig` | `HybridUintConfig` (port of `HybridUintConfig` from `dec_ans.h`): pure token/nbits/bits math, constants `kHybridUint420Config` etc. Moved here from the entropy layer — the field coders need it too |
| `common.zig` | Shared constants/helpers (`pixel_type` etc.) |
| `fast_math.zig` | Fast exp/log/pow approximations for the encoder |
| `float_convert.zig` | float↔int sample conversion (the float-pixel path) |
| `dither.zig` | Dithering at decode time |
| `nlee.zig` | Noise layering / EPF helpers |

## Dependencies

```
bitio (path ../../../zig-bitio)   — FastBitReader/FastBitWriter accumulator mechanics
std
```

Upward imports are forbidden: the package knows nothing about the entropy,
modular, and codec layers (the compiler enforces this: `@import` across a
package boundary does not compile).

## Build and tests

```sh
zig build test        # 26 tests
zig build             # static library jxl-bits
```

## Usage as a dependency

```zig
// build.zig.zon
.dependencies = .{
    .bits = .{ .path = "../bits" },   // or .url/.hash for a published version
},
```

```zig
// build.zig
const bits_mod = b.dependency("bits", .{ .target = target, .optimize = optimize })
    .module("jxl-bits");
my_mod.addImport("bits", bits_mod);
```

```zig
const bits = @import("bits");
var br = bits.bit_io.BitReader.init(slice);
const v = bits.fields.U32Coder.read(bits.fields.U32Enc.init(...), &br);
```

## libjxl correspondence

| Here | libjxl |
| --- | --- |
| `bit_io.BitReader` | `jxl::BitReader` (`dec_bit_reader.h`) |
| `bit_io.BitWriter` | `jxl::BitWriter` (`enc_bit_writer.h`) |
| `fields.U32Coder` / `Bundle` | `U32Coder` / `Bundle` (`fields.h`) |
| `hybrid_uint.HybridUintConfig` | `HybridUintConfig` (`dec_ans.h`) |

## Instrumentation master switch

`sys.instrumentation` is the build-time switch for the debug
instrumentation family carried across the jxl packages (`--timing`
stage clocks, RSS points, memtrace, the fill tracer). It is read
through `@import("root")` — the same convention `std.Options` uses —
so the root of the *final compilation* decides for the whole module
graph:

- absent (the default): instrumentation disabled — the lean form;
- `pub const jxl_instrumentation = true;` declared in the consuming
  root: the probes are compiled in (`= false;` is the same as absent,
  spelled out);
- either way, a disabled build folds every probe site away at comptime
  (the probe bodies are not even analyzed — no clocks, no syscalls,
  no log strings).

The repo's own CLI/tests wire it to `-Dinstrumentation` (see the root
`build.zig`; default: off); downstream users only need the root
declaration, no build plumbing.
