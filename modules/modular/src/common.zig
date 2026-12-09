//! Port of `lib/jxl/pack_signed.h` and small libjxl utility helpers.
//!
//! pixel_type  = int32_t (channel/property values)
//! pixel_type_w = int64_t (wide predictor arithmetic)

const std = @import("std");

pub const pixel_type = i32;
pub const pixel_type_w = i64;

/// Port of `PackSigned` (pack_signed.h).
/// Non-negative X -> 2*X, negative -X -> 2*X-1 (with wrapping).
pub inline fn packSigned(value: pixel_type) u32 {
    const u: u32 = @bitCast(value);
    // (~value) as u32, then a LOGICAL right shift by 31 (as in C++).
    const nv: u32 = @bitCast(~value);
    const sign: u32 = (nv >> 31) -% 1;
    // u << 1 with wrapping (C++ allows unsigned overflow).
    return (u *% 2) ^ sign;
}

/// Port of `UnpackSigned` (pack_signed.h). Inverse of packSigned.
pub inline fn unpackSigned(value: u32) pixel_type {
    const t: u32 = (value >> 1) ^ ((~value & 1) -% 1);
    return @bitCast(t);
}

/// Port of `jxl::Clamp1` (base/common.h): min(max(x, lo), hi).
pub inline fn clamp1(x: anytype, lo: @TypeOf(x), hi: @TypeOf(x)) @TypeOf(x) {
    return @min(@max(x, lo), hi);
}

/// DivCeil from base/common.h: (a + b - 1) / b.
pub inline fn divCeil(a: anytype, b: @TypeOf(a)) @TypeOf(a) {
    return (a + b - 1) / b;
}

test "packSigned/unpackSigned round trip" {
    const values = [_]pixel_type{
        0,   1,    -1,  2,   -2,   3,       -3,
        127, -128, 255, 510, -511, 1 << 30, -(1 << 30),
    };
    for (values) |v| {
        const packed_val = packSigned(v);
        try std.testing.expectEqual(
            v,
            unpackSigned(packed_val),
        );
    }
    // Known values: 0 -> 0, 1 -> 2, -1 -> 1, -2 -> 3.
    try std.testing.expectEqual(@as(u32, 0), packSigned(0));
    try std.testing.expectEqual(@as(u32, 2), packSigned(1));
    try std.testing.expectEqual(@as(u32, 1), packSigned(-1));
    try std.testing.expectEqual(@as(u32, 3), packSigned(-2));
}

/// Port of `PixelAdd`: wrapping add with u32 semantics (libjxl transform
/// arithmetic relies on the wraparound).
pub inline fn pixelAdd(a: pixel_type, b: pixel_type) pixel_type {
    const ua: u32 = @bitCast(a);
    const ub: u32 = @bitCast(b);
    return @bitCast(ua +% ub);
}
