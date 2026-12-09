//! Hybrid-uint configuration (libjxl: the `HybridUintConfig` part of
//! `dec_ans.h`). Pure math on u32 values with no entropy-coding tables, so it
//! lives in jxl-bits: the field coders (`fields.zig`) need it, and the
//! entropy stack (`jxl-entropy`) re-exports it for compatibility.

const std = @import("std");
const bits = @import("bits.zig");

/// Hybrid-uint encoding configuration. Numbers below `split_token` are
/// encoded directly as tokens; larger numbers are split into a token
/// (containing (bits - split_exponent) + msb_in_token most significant
/// mantissa bits + lsb_in_token least significant bits) and extra data bits.
pub const HybridUintConfig = struct {
    split_exponent: u32 = 4,
    split_token: u32 = 16, // 1 << split_exponent
    msb_in_token: u32 = 2,
    lsb_in_token: u32 = 0,

    pub fn init(split_exponent: u32, msb_in_token: u32, lsb_in_token: u32) HybridUintConfig {
        std.debug.assert(split_exponent >= msb_in_token + lsb_in_token);
        return .{
            .split_exponent = split_exponent,
            .split_token = @as(u32, 1) << @intCast(split_exponent),
            .msb_in_token = msb_in_token,
            .lsb_in_token = lsb_in_token,
        };
    }

    /// Default config (libjxl: HybridUintConfig(4, 2, 0)).
    pub const default: HybridUintConfig = .{ .split_exponent = 4, .split_token = 16, .msb_in_token = 2, .lsb_in_token = 0 };

    pub const kHybridUint420Config = default;
    pub const kHybridUint000Config: HybridUintConfig = .{ .split_exponent = 0, .split_token = 1, .msb_in_token = 0, .lsb_in_token = 0 };
    pub const kHybridUint201Config: HybridUintConfig = .{ .split_exponent = 2, .split_token = 4, .msb_in_token = 0, .lsb_in_token = 1 };

    pub const Encoded = struct {
        token: u32,
        nbits: u32,
        bits: u32,
    };

    /// Splits `value` into a token and (nbits, bits) of extra data.
    pub fn encode(self: HybridUintConfig, value: u32) Encoded {
        if (value < self.split_token) {
            return .{ .token = value, .nbits = 0, .bits = 0 };
        } else {
            const n: u32 = @intCast(bits.floorLog2Nonzero(value));
            const m: u32 = value - (@as(u32, 1) << @intCast(n));
            const token: u32 = self.split_token +
                ((n - self.split_exponent) << @intCast(self.msb_in_token + self.lsb_in_token)) +
                ((m >> @intCast(n - self.msb_in_token)) << @intCast(self.lsb_in_token)) +
                (m & ((@as(u32, 1) << @intCast(self.lsb_in_token)) - 1));
            const nbits: u32 = n - self.msb_in_token - self.lsb_in_token;
            const bits_: u32 = @intCast((@as(u64, value) >> @intCast(self.lsb_in_token)) & ((@as(u64, 1) << @intCast(nbits)) - 1));
            return .{ .token = token, .nbits = nbits, .bits = bits_ };
        }
    }

    pub fn lsbMask(self: HybridUintConfig) u32 {
        return (@as(u32, 1) << @intCast(self.lsb_in_token)) - 1;
    }
};

test "hybrid uint encode roundtrip semantics" {
    // From the libjxl comment: split_exponent=4, msb=2, lsb=0.
    const cfg = HybridUintConfig.init(4, 2, 0);
    const cases = [_]struct { v: u32, tok: u32, nbits: u32, bits: u32 }{
        .{ .v = 0, .tok = 0, .nbits = 0, .bits = 0 },
        .{ .v = 15, .tok = 15, .nbits = 0, .bits = 0 },
        .{ .v = 16, .tok = 16, .nbits = 2, .bits = 0 }, // 10000
        .{ .v = 17, .tok = 16, .nbits = 2, .bits = 1 }, // 10001
        .{ .v = 20, .tok = 17, .nbits = 2, .bits = 0 }, // 10100
        .{ .v = 24, .tok = 18, .nbits = 2, .bits = 0 }, // 11000
        .{ .v = 28, .tok = 19, .nbits = 2, .bits = 0 }, // 11100
        .{ .v = 32, .tok = 20, .nbits = 3, .bits = 0 }, // 100000
        .{ .v = 65535, .tok = 63, .nbits = 13, .bits = 0x1FFF },
    };
    for (cases) |c| {
        const e = cfg.encode(c.v);
        try std.testing.expectEqual(c.tok, e.token);
        try std.testing.expectEqual(c.nbits, e.nbits);
        try std.testing.expectEqual(c.bits, e.bits);
    }
}
