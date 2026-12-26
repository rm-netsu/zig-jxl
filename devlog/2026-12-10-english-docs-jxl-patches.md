# N+6. Documentation and comments in English; package split: `jxl-patches`

*§N+6 of the original CHANGES.md. Landed 2026-12-10 in commit `46935a5`
("extract module: patches").*

**Before**: the four package READMEs and ~500 comment lines across 12 files
(modular/bits) were written in Russian; `src/patches/` (the reference-patch
layer) lived in the main module.

**Documentation translated to English**:
- All four package READMEs (`modules/{bits,entropy,modular,headers}/README.md`)
  and the one Russian line of the root README.
- All remaining Cyrillic comments: `modules/modular/src/*.zig` (11 files) and
  `modules/bits/src/common.zig` — module headers, doc comments, inline
  comments, test titles. No code or identifiers touched. A Cyrillic scan
  across `*.zig`/`*.md` is now clean, and all documentation/comments are
  written in English going forward.

**Package split**:
- `modules/patches/` — new package (2 files + root: `dictionary.zig` — the
  `PatchDictionary`/`PatchInfo` deserialization port of libjxl
  `patches.cc`; `enc_patches.zig` — the encoder-side repeated-fragment
  search and serialization port of `enc_patches.cc`). Depends on
  `jxl-bits` + `jxl-entropy` + `jxl-modular` + `jxl-headers` via path
  dependencies; tests runnable in isolation via `zig build test` (11 tests
  — the codec's `zig build test` count dropped 203 → 193).
- `src/patches/tests_patches.zig` stays with the main package (renamed
  `src/tests_patches.zig`): the end-to-end patch roundtrips drive the
  codec/animation layers, so they belong above the package boundary.
- All consumers (`codec/{decoder,encoder,animation,tests_lossy}.zig`,
  `vardct/lossy.zig`) import the package as `@import("patches")`;
  `src/root.zig` re-exports it (`jxl.patches.dictionary` /
  `jxl.patches.enc_patches` — the public API is unchanged).
- Technical English README for the package (file map, dependency graph,
  build/test usage, layering notes); root README layout, `src/root.zig`
  header and CHANGES updated.

**Validation**: 26 + 22 + 65 + 24 + 11 package tests and 193 root tests
pass; full `zig build` (jxltool/jxldbg); CLI encode→decode roundtrip is
bit-exact.

