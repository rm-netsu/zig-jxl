//! JPEG XL lossless codec in Zig.
//!
//! Layout mirrors libjxl's source tree so the mapping stays obvious.
//! Three leaf layers live in their own packages (path dependencies,
//! under modules/):
//!   modules/bits/     - jxl-bits: bit I/O (over the bitio package), field
//!                       coders, fast math
//!   modules/entropy/  - jxl-entropy: ANS + prefix-coding stack (depends on
//!                       jxl-bits)
//!   modules/modular/  - jxl-modular: MA trees, predictors, transforms,
//!                       group streams (depends on jxl-bits + jxl-entropy)
//!   modules/headers/  - jxl-headers: codestream headers, container, ICC,
//!                       Lehmer/permutation codec (depends on jxl-bits +
//!                       jxl-entropy + brotli)
//!   modules/patches/  - jxl-patches: reference patches, PatchDictionary +
//!                       encoder-side patch search (depends on jxl-bits +
//!                       jxl-entropy + jxl-modular + jxl-headers)
//! The remaining layers are part of this package:
//!   codec/    - pixel buffers, frame encoder/decoder
//!   vardct/   - VarDCT (lossy) path
//!   jpeg/     - JPEG bitstream reconstruction (uses brotli)
//!   pnm.zig   - PNM (P5/P6) image input/output
//!   main.zig  - CLI front-end

const std = @import("std");

// Root declaration for compilations whose root is this file (the library's
// own `zig build test`): re-exports the build option so the bits.sys
// master-switch lookup (`@import("root")`, see modules/bits/src/sys.zig)
// applies `-Dinstrumentation` to every jxl-* package in the test
// compilation too. Lazy decls keep downstream consumers (whose root is
// their own file) unaffected.
pub const jxl_instrumentation = @import("jxl_build_options").instrumentation;

// --- jxl-bits package -----------------------------------------------------
pub const bits_pkg = @import("bits");
/// Legacy alias: `jxl.base.BitReader/.BitWriter` (was base/bit_io.zig).
pub const base = bits_pkg.bit_io;
pub const bit_io = bits_pkg.bit_io;
pub const bits = bits_pkg.bits;
pub const common = bits_pkg.common;
pub const dither = bits_pkg.dither;
pub const fast_math = bits_pkg.fast_math;
pub const fields = bits_pkg.fields;
pub const float_convert = bits_pkg.float_convert;
pub const hybrid_uint = bits_pkg.hybrid_uint;
pub const nlee = bits_pkg.nlee;

// --- jxl-entropy package --------------------------------------------------
pub const entropy = @import("entropy");

// --- jxl-modular package --------------------------------------------------
pub const modular = @import("modular");

// --- jxl-headers package --------------------------------------------------
pub const header = @import("headers");

// --- jxl-patches package --------------------------------------------------
pub const patches = @import("patches");
pub const codec = struct {
    pub const pixel = @import("codec/pixel.zig");
    pub const encoder = @import("codec/encoder.zig");
    pub const decoder = @import("codec/decoder.zig");
    pub const animation = @import("codec/animation.zig");
    /// Counting-allocator instrumentation (the `--timing` live-set
    /// reports); re-exported here so the CLI front-end and the encoder
    /// share the same module instance (and thus the same counters).
    pub const memtrace = @import("codec/memtrace.zig");
};
pub const jpeg = struct {
    pub const jpeg_data = @import("jpeg/jpeg_data.zig");
    pub const reader = @import("jpeg/reader.zig");
    pub const writer = @import("jpeg/writer.zig");
    pub const jbrd = @import("jpeg/jbrd.zig");
    pub const brotli = @import("jpeg/brotli.zig");
    pub const transcode = @import("jpeg/transcode.zig");
};
pub const vardct = struct {
    pub const block_context = @import("vardct/block_context.zig");
    pub const coeff_order = @import("vardct/coeff_order.zig");
    pub const quant = @import("vardct/quant.zig");
    pub const ac_coefficient = @import("vardct/ac_coefficient.zig");
    pub const frame_encode = @import("vardct/frame_encode.zig");
    pub const frame_decode = @import("vardct/frame_decode.zig");
    pub const opsin = @import("vardct/opsin.zig");
    pub const transform_lossy = @import("vardct/transform_lossy.zig");
    pub const lossy = @import("vardct/lossy.zig");
};
pub const pnm = @import("pnm.zig");
pub const png = @import("png.zig");

test {
    std.testing.refAllDecls(@This());
    _ = @import("bits");
    _ = @import("entropy");
    _ = @import("modular");
    _ = @import("headers");
    _ = @import("patches");
    _ = @import("tests_icc.zig");
    _ = @import("tests_patches.zig");
    _ = @import("codec/pixel.zig");
    _ = @import("codec/tests_roundtrip.zig");
    _ = @import("codec/tests_ans_stress.zig");
    _ = @import("codec/tests_animation.zig");
    _ = @import("jpeg/jpeg_data.zig");
    _ = @import("jpeg/reader.zig");
    _ = @import("jpeg/writer.zig");
    _ = @import("jpeg/jbrd.zig");
    _ = @import("jpeg/brotli.zig");
    _ = @import("jpeg/transcode.zig");
    _ = @import("vardct/block_context.zig");
    _ = @import("vardct/coeff_order.zig");
    _ = @import("vardct/quant.zig");
    _ = @import("vardct/ac_coefficient.zig");
    _ = @import("vardct/opsin.zig");
    _ = @import("vardct/transform_lossy.zig");
    _ = @import("vardct/lossy.zig");
    _ = @import("codec/tests_lossy.zig");
    _ = @import("jpeg/tests_roundtrip.zig");
    _ = @import("pnm.zig");
    _ = @import("png.zig");
    _ = @import("tests_png.zig");
}
