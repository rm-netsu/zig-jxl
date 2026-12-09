//! Symbol reading interface (analogous to `ANSSymbolReader` from lib/jxl/dec_ans.h)
//! with two implementations:
//!  * `MockSymbolReader` — a stub for unit-testing DecodeTree (a sequence of
//!    values per context);
//!  * `PrefixSymbolReader` — Brotli-compatible prefix codes (no ANS/LZ77),
//!    assembled in prefix_code.zig.
//!
//! A full ANS decoder is out of scope for this port: `ma.decodeTree` accepts
//! any type (comptime anytype) that provides:
//!   readHybridUint(ctx: usize, br: *BitReader) u32   — the context has already
//!       been projected through context_map inside the reader;
//!   checkFinalState() bool                           — analog of CheckANSFinalState;
//!   isPropertyContextDegenerate() bool               — analog of the check
//!       degenerate_symbols[context_map[kPropertyContext]] > 0 ("Infinite tree").

const std = @import("std");
const hybrid_uint = @import("hybrid_uint.zig");
const prefix_code = @import("prefix_code.zig");
const BitReader = @import("bits").bit_io.BitReader;

/// One prefix code plus its hybrid uint configuration
/// (analogous to the (HuffmanDecodingData, HybridUintConfig) pair from ANSCode).
pub const PrefixCode = struct {
    huffman: prefix_code.HuffmanDecodingData = .{},
    uint_config: hybrid_uint.HybridUintConfig = .{},

    pub fn deinit(self: *PrefixCode, gpa: std.mem.Allocator) void {
        self.huffman.deinit(gpa);
    }
};

/// Reader based on prefix codes. Analogous to ANSSymbolReader with
/// use_prefix_code=1 and no LZ77 (LZ77 is part of the ANS layer, not ported).
pub const PrefixSymbolReader = struct {
    codes: []PrefixCode,
    context_map: []const u8,

    /// ctx is a "clustered" index (already after context_map).
    pub fn readHybridUintClustered(self: *const PrefixSymbolReader, ctx: usize, br: *BitReader) u32 {
        // Analogous to br->Refill() in ReadHybridUintClusteredInlined: it covers
        // both the symbol read (<= 15 bits) and the nibbles (<= 29 bits).
        br.refill();
        const code = &self.codes[ctx];
        const token = code.huffman.readSymbol(br);
        return code.uint_config.readValue(token, br);
    }

    /// Analogous to ReadHybridUint(ctx, br, context_map).
    pub fn readHybridUint(self: *const PrefixSymbolReader, ctx: usize, br: *BitReader) u32 {
        return self.readHybridUintClustered(self.context_map[ctx], br);
    }

    pub fn checkFinalState(self: *const PrefixSymbolReader) bool {
        _ = self;
        return true;
    }

    /// Analogous to tree_code.degenerate_symbols[context_map[kPropertyContext]] > 0.
    /// A code is "degenerate" if it contains exactly one symbol; if that symbol
    /// is non-zero, the tree can never terminate ("Infinite tree").
    pub fn isPropertyContextDegenerate(self: *const PrefixSymbolReader) bool {
        // kPropertyContext == 1 (ma_common.h).
        const h = &self.codes[self.context_map[1]].huffman;
        if (h.table.items.len == 0) return false;
        const first = h.table.items[0];
        for (h.table.items) |e| {
            if (e.bits != 0 or e.value != first.value) return false;
        }
        return first.value != 0;
    }
};

/// Stub for unit tests: returns pre-set values per context.
pub const MockSymbolReader = struct {
    values: []const []const u32, // sequence of values per context
    pos: []usize,
    final_state_ok: bool = true,

    pub fn init(gpa: std.mem.Allocator, values: []const []const u32) !MockSymbolReader {
        const pos = try gpa.alloc(usize, values.len);
        @memset(pos, 0);
        return .{ .values = values, .pos = pos };
    }

    pub fn deinit(self: *MockSymbolReader, gpa: std.mem.Allocator) void {
        gpa.free(self.pos);
    }

    pub fn readHybridUint(self: *MockSymbolReader, ctx: usize, br: *BitReader) u32 {
        _ = br;
        const seq = self.values[ctx];
        const v = seq[self.pos[ctx]];
        self.pos[ctx] += 1;
        return v;
    }

    pub fn checkFinalState(self: *const MockSymbolReader) bool {
        return self.final_state_ok;
    }

    pub fn isPropertyContextDegenerate(self: *const MockSymbolReader) bool {
        _ = self;
        return false;
    }
};

test "PrefixSymbolReader: basic reading via a simple code" {
    const gpa = std.testing.allocator;
    const BitWriter = @import("bits").bit_io.BitWriter;

    // Code: 2 symbols {0, 1}, hybrid config (0,0,0) (value = token).
    var w = BitWriter.init(gpa);
    defer w.deinit();
    w.write(2, 1); // simple
    w.write(2, 1); // nsym=2
    w.write(1, 0); // alphabet_size=2 -> max_bits=1
    w.write(1, 1);
    // Symbols: 0 (value 0), 1 (value 1), 1, 0
    w.write(1, 0);
    w.write(1, 1);
    w.write(1, 1);
    w.write(1, 0);
    w.zeroPadToByte(); const bytes = try w.takeBytes();
    defer gpa.free(bytes);

    var codes = [_]PrefixCode{.{ .uint_config = hybrid_uint.HybridUintConfig.init(0, 0, 0) }};
    var br = BitReader.init(bytes);
    try std.testing.expect(codes[0].huffman.readFromBitStream(gpa, 2, &br));
    const context_map = [_]u8{0} ** 8;
    const reader = PrefixSymbolReader{ .codes = &codes, .context_map = &context_map };
    try std.testing.expectEqual(@as(u32, 0), reader.readHybridUint(3, &br));
    try std.testing.expectEqual(@as(u32, 1), reader.readHybridUint(5, &br));
    try std.testing.expectEqual(@as(u32, 1), reader.readHybridUint(0, &br));
    try std.testing.expectEqual(@as(u32, 0), reader.readHybridUint(1, &br));
    try std.testing.expect(reader.checkFinalState());
    codes[0].deinit(gpa);
}

test "MockSymbolReader: sequences" {
    const gpa = std.testing.allocator;
    const seqs = [_][]const u32{ &.{ 1, 0, 2 }, &.{5} };
    var reader = try MockSymbolReader.init(gpa, &seqs);
    defer reader.deinit(gpa);
    try std.testing.expectEqual(@as(u32, 1), reader.readHybridUint(0, undefined));
    try std.testing.expectEqual(@as(u32, 0), reader.readHybridUint(0, undefined));
    try std.testing.expectEqual(@as(u32, 5), reader.readHybridUint(1, undefined));
    try std.testing.expectEqual(@as(u32, 2), reader.readHybridUint(0, undefined));
}
