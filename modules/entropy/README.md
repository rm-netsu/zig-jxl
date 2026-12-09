# jxl-entropy

The entropy layer of JPEG XL: ANS + prefix codes (a bit-exact port of libjxl
`entropy_coding.h/cc`, `ans_common.h/cc`, `dec_ans.cc`, `enc_ans.cc`,
`dec_huffman.cc`, `enc_huffman.cc`, `enc_cluster.cc`, `enc_context_map.cc`,
`enc_lz77.cc`).

Depends **only on `jxl-bits`** (bit I/O, field coders, fast math) — it knows
nothing about the modular layer or the codec layer.

## Contents (`src/`)

| File | Contents |
| --- | --- |
| `ans_common.zig` | Shared ANS parameters (`ans_log_tab_size`, `ans_tab_size`, `ans_signature`), error types `EncodeError`/`DecodeError` (they break inferred error set cycles), alias tables (`AliasEntry`, `initAliasTable`, `aliasLookup`), re-export of `HybridUintConfig` from `jxl-bits` |
| `dec_ans.zig` | The ANS decoder: `ANSCode`, `readHistogram`, `decodeANSCodes`, `decodeUintConfig(s)`, special distances |
| `enc_ans.zig` | The ANS encoder: `Token`, `ANSCoder`, `ANSHistogramStrategy` strategies, clustering, hybrid-uint configuration selection |
| `dec_huffman.zig` | The Huffman table (`buildHuffmanTable`, `HuffmanDecodingData`) for prefix codes |
| `enc_huffman.zig` | Building and writing the Huffman tree (`createHuffmanTree`, `writeHuffmanTree`, `convertBitDepthsToSymbols`, `buildAndStoreHuffmanTree`) |
| `enc_cluster.zig` | Histogram clustering (`clusterHistograms`, distances, entropy estimates) |
| `enc_context_map.zig` | Context map coding (`encodeContextMap`) |
| `enc_lz77.zig` | LZ77 in entropy-coded streams (`applyLZ77`) |
| `rans.zig` | rANS primitives + a hub re-exporting every module of the package |

## Dependencies

```
bits (path ../bits)   — the "bits" module: BitReader/BitWriter, fields, fast_math, hybrid_uint
std
```

## Build and tests

```sh
zig build test        # 22 tests (alias tables, ANS/prefix roundtrip, LZ77, ...)
zig build             # static library jxl-entropy
```

## Usage as a dependency

```zig
// build.zig.zon
.dependencies = .{
    .entropy = .{ .path = "../entropy" },
},
```

```zig
const entropy = @import("entropy");
var code = entropy.dec_ans.ANSCode{};
try entropy.dec_ans.readHistogram(gpa, ans_log_tab_size, &counts, &br);
```

## Layers and boundaries

- The package imports the bit layer only through `@import("bits")` — the
  relative paths `../base/...` no longer exist; the compiler enforces the
  boundary.
- `HybridUintConfig` lives in `jxl-bits/src/hybrid_uint.zig` (pure math,
  needed by the field coders as well); `ans_common` re-exports it for
  compatibility. Do not mix imports of the type from `bits` and from
  `entropy` — it is one and the same type.
