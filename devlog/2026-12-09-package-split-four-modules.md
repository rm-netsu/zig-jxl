# Package split: `jxl-bits`, `jxl-entropy`, `jxl-modular`, `jxl-headers` (§N+2-§N+5)

*§N+2-§N+5 of the original CHANGES.md. Landed 2026-12-09 in commit
`0649901` ("extract modules: bits, entropy, headers, modular").*

## N+2. Package split: `jxl-bits` + `jxl-entropy` (was: one monolithic module)

**Before**: everything lived in a single `jxl` module; `src/base/` (bit I/O,
field coders) and `src/entropy/` (ANS + prefix coding) were plain directories,
and `src/base/fields.zig` imported `src/entropy/ans_common.zig` for
`HybridUintConfig` — an upward dependency from the leaf layer into the entropy
layer.

**Implemented**:
- `jxl-bits/` — new leaf package (9 files: `bit_io` (the bitio adapter from
  §N+1), `bits`, `common`, `dither`, `fast_math`, `fields`, `float_convert`,
  `hybrid_uint`, `nlee`). Depends only on `bitio` + the standard library;
  its own `build.zig` / `build.zig.zon` / `src/root.zig`; tests runnable in
  isolation via `zig build test` (26 tests).
- `jxl-entropy/` — new package (9 files: `ans_common`, `dec_ans`,
  `dec_huffman`, `enc_ans`, `enc_huffman`, `enc_cluster`, `enc_context_map`,
  `enc_lz77`, `rans`). Depends only on `jxl-bits` via a path dependency;
  tests runnable in isolation via `zig build test` (22 tests).
- Layering fix: `HybridUintConfig` moved down into
  `jxl-bits/src/hybrid_uint.zig` (pure math, no ANS tables);
  `ans_common.zig` re-exports it for compatibility, and `fields.zig` now
  imports it locally — the leaf layer no longer reaches into entropy.
- All cross-package imports became module imports: `@import("../base/X.zig")`
  → `@import("bits").X`, `@import("../entropy/Y.zig")` → `@import("entropy").Y`
  across the whole tree; the compiler now enforces the layer boundaries
  (no file can `@import` across a package boundary).
- The main `build.zig.zon` declares both packages as path dependencies and
  the main `build.zig` wires `bits` / `entropy` modules into the `jxl`
  library module; `src/root.zig` re-exports them, so the public API
  (`jxl.base.BitReader`, `jxl.entropy.dec_ans`, ...) is unchanged.
- `bench_bitio.zig` now takes `bit_io` through the `jxl` module (the
  `src/base/` path is gone) and masks benchmark values to the written width
  (the jxl `BitWriter` asserts on out-of-range bits, the raw bitio writer
  masks — the bench only worked before by accident of not being run in
  Debug).

**Validation**: `zig build test` in each package (26 + 22) and in the root
project — 282 tests pass (entropy/base tests now run in their own packages);
lossless encode→decode roundtrip is bit-identical, the lossy path, `jxldbg`
and `zig build bench-bitio` work unchanged.

## N+3. Package split: `jxl-modular` + per-package technical READMEs

**Before**: `src/modular/` (MA trees, predictors, transforms, group streams)
was part of the monolithic module; the three leaf layers had no package-level
documentation.

**Implemented**:
- `jxl-modular/` — new package (15 files: `common`, `options`, `image`, `ma`,
  `ma_encode`, `context_predict`, `stream`, `symbol_reader`, `hybrid_uint`,
  `prefix_code`, `rng`, `transforms`, `enc_transforms` + the two modular
  test suites). Depends only on `jxl-bits` + `jxl-entropy` via path
  dependencies; tests runnable in isolation via `zig build test` (65 tests —
  the codec's `zig build test` count dropped 282 → 222 because the modular
  tests moved into the package).
- Revived dead tests: `tests_roundtrip.zig` was never referenced by the
  monolith's test root, so its compile error (`hybrid_uint.Token` — the
  type is nested in `HybridUintConfig`) had gone unnoticed. Fixed the
  reference; the whole `.variable` trained-tree roundtrip now runs.
- Real bug found by the revived test (prefix codes): `writePrefixCodeHeader`
  chose the Brotli *simple code* representation whenever ≤ 4 symbols had
  nonzero lengths, but a simple code is only valid for the exact length
  shapes (1,1) / (1,2,2) / (2,2,2,2) / (1,2,3,3) and the decoder assigns the
  shortest code to the *first written symbol*. A trained tree with symbol
  lengths (1,2,3,3) was written as an all-2-bit simple code — the decoder
  desynchronized from the first symbol (`InvalidPredictor`). Fixed: symbols
  are now emitted in (length, id) order, the length shape is validated, and
  shapes that don't fit a simple code (or NSYM=4 with lengths (1,2,3,3),
  which sets the fifth-symbol bit) fall back to the complex code. The full
  trained-tree roundtrip test passes.
- Technical `README.md` for each package (`jxl-bits`, `jxl-entropy`,
  `jxl-modular`): file map, key API, dependency graph, build/test usage,
  `build.zig.zon` snippets, libjxl correspondence, and layering notes.
  The root README's Layout section now shows the package tree.

**Validation**: 26 + 22 + 65 + 222 tests pass (4 `zig build test` runs);
lossless encode→decode roundtrip bit-identical; no upward imports across
package boundaries (compiler-enforced).

## N+4. Package relocation: `modules/` directory (was: packages at repo root)

**Before**: the three packages lived at the repository root as
`jxl-bits/`, `jxl-entropy/`, `jxl-modular/`, mixing with the codec's own
`src/`, `build.zig` and `validation/` directories.

**Implemented**:
- Moved to `modules/<short-name>/`:
  - `jxl-bits/`   -> `modules/bits/`
  - `jxl-entropy/` -> `modules/entropy/`
  - `jxl-modular/` -> `modules/modular/`
  Package *names* and exported module names (`jxl-bits`, `jxl-entropy`,
  `jxl-modular`) are unchanged — only the directories moved, so all
  `@import("bits")` / `@import("entropy")` / `@import("modular")` call
  sites, the root `src/root.zig` re-exports and every package README stay
  valid verbatim.
- Path dependencies updated:
  - root `build.zig.zon`: `.path = "modules/{bits,entropy,modular}"`,
    `.paths` lists the new directories;
  - `modules/entropy/build.zig.zon`: `"../bits"`;
  - `modules/modular/build.zig.zon`: `"../bits"`, `"../entropy"`;
  - `modules/bits/build.zig.zon`: the external `bitio` dependency now
    resolves as `"../../../zig-bitio"` (one level deeper).
- Docs updated: root README Layout section and the `src/root.zig` header
  comment show the `modules/` tree; per-package READMEs live inside their
  directories and move with them.

**Validation**: 26 + 22 + 65 package tests and 222 root tests pass
(4 `zig build test` runs) after the move — fingerprints unchanged (they
derive from package names, not paths).

## N+5. Package split: `jxl-headers` (was: `src/header/` in the main module)

**Before**: the codestream-header layer (SizeHeader, ImageMetadata, ColorEncoding,
FrameHeader, TOC, container, ICC codec) lived in `src/header/` of the main
package; `toc.zig` imported the Lehmer/permutation codec upward from the
VarDCT layer (`../vardct/coeff_order.zig` — the same upward-dependency shape
§N+2 fixed for fields/entropy), and every consumer reached into
`../header/X.zig` by relative path.

**Implemented**:
- `modules/headers/` — new package (10 files: `size`, `color`, `metadata`,
  `frame`, `toc`, `container`, `icc`, `enc_icc`, `fields_ext` +
  `permutation`). Depends only on `jxl-bits` + `jxl-entropy` + the brotli
  url dependency (for brob/obrn box payloads); tests runnable in isolation
  via `zig build test` (24 tests — the codec's `zig build test` count dropped
  222 → 203 because the header tests moved into the package).
- Layering fix: the Lehmer/permutation codec (`DecodePermutation`/
  `EncodePermutation`, `DecodeLehmerCode`/`ComputeLehmerCode` — ports of
  libjxl `coeff_order.cc` permutation half + `lehmer_code.h`) moved out of
  `src/vardct/coeff_order.zig` into `modules/headers/src/permutation.zig`,
  next to its primary user, the TOC. `coeff_order.zig` keeps the DCT order
  tables, `decodeCoeffOrders`/`encodeCoeffOrders` and the ComputeCoeffOrder
  heuristic, importing the codec via `@import("headers").permutation` — the
  headers layer no longer depends on vardct (the dependency arrow is fixed
  to point down).
- All cross-package imports became module imports: `@import("../header/X.zig")`
  → `@import("headers").X` across codec/jpeg/patches/vardct; `src/root.zig`
  re-exports the package (`jxl.header` — same public API), the compiler now
  enforces the boundary.
- `src/header/tests_icc.zig` stays with the main package (renamed
  `src/tests_icc.zig`): it tests the ICC codec against libjxl-produced
  profiles and drives jpeg/vardct/codec roundtrips, so it belongs above the
  package boundary; its `@embedFile` paths adjusted.
- Main `build.zig.zon` declares the package as a path dependency; the
  brotli dependency is shared (the package instantiates it with the same
  target/optimize options as the root, so the build system unifies the
  module — a `.dependency("brotli", .{})` with empty options made zig
  compile brotli twice and refuse the duplicate source file).
- Technical `README.md` for the package: file map, dependency graph,
  build/test usage, libjxl correspondence, layering notes (incl. why the
  permutation codec lives here).

**Validation**: 26 + 22 + 65 + 24 package tests and 203 root tests pass;
full `zig build` produces jxltool/jxldbg; a CLI encode→decode roundtrip is
bit-exact; lossless/lossy suites unchanged (the moved tests now run inside
the package).

