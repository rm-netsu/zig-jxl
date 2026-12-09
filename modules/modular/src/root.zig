//! jxl-modular: the Modular mode of JPEG XL — MA trees, predictors,
//! transforms and the group stream coder (bit-exact port of libjxl's
//! `modular/`). Depends on `jxl-bits` (bit I/O, field coders) and
//! `jxl-entropy` (ANS + prefix codes) — no codec-level code.
//!
//!   common.zig          - shared modular types (channel, group, ...)
//!   options.zig         - ModularOptions (encoder knobs)
//!   image.zig           - modular Image / channel storage
//!   ma.zig              - MA tree parsing / evaluation
//!   ma_encode.zig       - MA tree learning and encoding
//!   context_predict.zig - predictor properties + residual contexts
//!   stream.zig          - ModularStream: group coding, headers
//!   symbol_reader.zig   - token -> residual decoding stream
//!   hybrid_uint.zig     - hybrid-uint token coder (uses jxl-bits config)
//!   prefix_code.zig     - Brotli-compatible prefix codes
//!   rng.zig             - PRNG for tree sampling
//!   transforms.zig      - RCT / Palette / Squeeze (decode side)
//!   enc_transforms.zig  - transform search / application (encode side)
//!   tests_roundtrip.zig - modular roundtrip test suite
//!   tests_group_palette.zig - group/palette test suite

const std = @import("std");

pub const common = @import("common.zig");
pub const context_predict = @import("context_predict.zig");
pub const enc_transforms = @import("enc_transforms.zig");
pub const hybrid_uint = @import("hybrid_uint.zig");
pub const image = @import("image.zig");
pub const ma = @import("ma.zig");
pub const ma_encode = @import("ma_encode.zig");
pub const options = @import("options.zig");
pub const prefix_code = @import("prefix_code.zig");
pub const rng = @import("rng.zig");
pub const stream = @import("stream.zig");
pub const symbol_reader = @import("symbol_reader.zig");
pub const transforms = @import("transforms.zig");

test {
    std.testing.refAllDecls(@This());
    _ = @import("common.zig");
    _ = @import("context_predict.zig");
    _ = @import("enc_transforms.zig");
    _ = @import("hybrid_uint.zig");
    _ = @import("image.zig");
    _ = @import("ma.zig");
    _ = @import("ma_encode.zig");
    _ = @import("options.zig");
    _ = @import("prefix_code.zig");
    _ = @import("rng.zig");
    _ = @import("stream.zig");
    _ = @import("symbol_reader.zig");
    _ = @import("transforms.zig");
    _ = @import("tests_roundtrip.zig");
    _ = @import("tests_group_palette.zig");
}
