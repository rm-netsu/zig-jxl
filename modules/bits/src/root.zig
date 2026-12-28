//! jxl-bits: bit-level I/O and field coders for the JPEG XL codestream.
//!
//! Leaf package: depends only on `bitio` (the shared bit-level I/O
//! primitives) and the standard library:
//!   bit_io.zig       - BitReader / BitWriter (libjxl semantics over bitio)
//!   bits.zig         - small bit helpers (floorLog2Nonzero, ...)
//!   common.zig       - shared constants / helpers
//!   fields.zig       - field coders (U32Coder, Bundle, LZ77Params, ...)
//!   float_convert.zig- float <-> int pixel conversions
//!   fast_math.zig    - fast approximations of exp/log/pow
//!   dither.zig       - dithering helpers
//!   nlee.zig         - noise layering / epf helpers
//!   hybrid_uint.zig  - HybridUintConfig (moved down from the entropy stack:
//!                      pure math the field coders also need)
//!   sys.zig          - cross-platform system queries for the --timing
//!                      instrumentation (monotonic clock, RSS probes, log)
//!                      plus the build-time instrumentation master switch
//!                      (`sys.instrumentation`, the root-declaration
//!                      lookup every jxl-* package reads)

const std = @import("std");

pub const bit_io = @import("bit_io.zig");
pub const bits = @import("bits.zig");
pub const common = @import("common.zig");
pub const dither = @import("dither.zig");
pub const fast_math = @import("fast_math.zig");
pub const fields = @import("fields.zig");
pub const float_convert = @import("float_convert.zig");
pub const hybrid_uint = @import("hybrid_uint.zig");
pub const nlee = @import("nlee.zig");
pub const sys = @import("sys.zig");

test {
    std.testing.refAllDecls(@This());
    _ = @import("bit_io.zig");
    _ = @import("bits.zig");
    _ = @import("common.zig");
    _ = @import("dither.zig");
    _ = @import("fast_math.zig");
    _ = @import("fields.zig");
    _ = @import("float_convert.zig");
    _ = @import("hybrid_uint.zig");
    _ = @import("nlee.zig");
    _ = @import("sys.zig");
}
