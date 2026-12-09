//! Port of `lib/jxl/huffman_table.cc` (`BuildHuffmanTable`) and
//! `lib/jxl/dec_huffman.cc` (`HuffmanDecodingData`, reading Brotli-compatible
//! prefix codes: simple codes NSYM=1..4/5 and complex codes with length RLE).
//!
//! The full ANS decoder (dec_ans.cc) is not ported per the task scope:
//! the `SymbolReader` interface (see symbol_reader.zig) accepts the prefix
//! codes assembled by this module. Also included is a helper canonical
//! encoder for round-trip tests.

const std = @import("std");
const bits = @import("bits").bits;
const BitReader = @import("bits").bit_io.BitReader;

pub const kHuffmanTableBits = 8;
pub const kPrefixMaxBits = 15; // PREFIX_MAX_BITS

pub const HuffmanCode = struct {
    bits: u8 = 0, // number of bits for this symbol (or table offset)
    value: u16 = 0, // symbol value (or table offset)
};

/// Returns reverse(reverse(key, len) + 1, len).
fn getNextKey(key: u32, len: u32) u32 {
    var step: u32 = @as(u32, 1) << @intCast(len - 1);
    while ((key & step) != 0) {
        step >>= 1;
    }
    // step may reach 0 (the code space is exhausted) — in C++ this is int
    // wraparound, in Zig an explicit % is needed.
    return (key & (step -% 1)) +% step;
}

/// Writes code into table[start], table[start+step], ... — up to end (exclusive).
/// Analogous to ReplicateValue from huffman_table.cc: indices start+end-step ... start+0.
fn replicateValue(table: []HuffmanCode, start: usize, step: usize, end: usize, code: HuffmanCode) void {
    var e = end;
    while (e > 0) {
        e -= step;
        table[start + e] = code;
    }
}

/// Bit width of the next-level table.
fn nextTableBitSize(count: *const [16]u16, len_in: usize, root_bits: usize) usize {
    var len = len_in;
    var left: usize = @as(usize, 1) << @intCast(len - root_bits);
    while (len < kPrefixMaxBits) {
        if (left <= count[len]) break;
        left -= count[len];
        len += 1;
        left <<= 1;
    }
    return len - root_bits;
}

/// Port of `BuildHuffmanTable` (huffman_table.cc).
/// `counts` is the histogram of code lengths (indices 1..15); it is MODIFIED
/// in place, as in C++. Returns the final table size, or 0 on error.
pub fn buildHuffmanTable(
    gpa: std.mem.Allocator,
    root_table: []HuffmanCode,
    root_bits: usize,
    code_lengths: []const u8,
    counts: *[16]u16,
) usize {
    var count = counts.*;
    var max_length: usize = 1;

    if (code_lengths.len > (@as(usize, 1) << kPrefixMaxBits)) return 0;

    // Symbols sorted by length.
    const sorted = gpa.alloc(u16, code_lengths.len) catch return 0;
    defer gpa.free(sorted);

    // Offsets into the sorted table per length.
    var offset: [kPrefixMaxBits + 1]u16 = undefined;
    {
        var sum: u16 = 0;
        for (1..kPrefixMaxBits + 1) |len| {
            offset[len] = sum;
            if (count[len] != 0) {
                sum +%= count[len];
                max_length = len;
            }
        }
    }

    // Sort symbols by length (within a length, by symbol number).
    for (code_lengths, 0..) |l, symbol| {
        if (l != 0) {
            sorted[offset[l]] = @intCast(symbol);
            offset[l] += 1;
        }
    }

    var total_size: usize = @as(usize, 1) << @intCast(root_bits);

    // Special case: a code with a single value (offset[15] — sum of count[1..14]).
    if (offset[kPrefixMaxBits] == 1) {
        const code = HuffmanCode{ .bits = 0, .value = sorted[0] };
        for (0..total_size) |key| root_table[key] = code;
        return total_size;
    }

    var table_off: usize = 0; // offset of "table" from root_table
    var table_bits: usize = root_bits;
    var table_size: usize = @as(usize, 1) << @intCast(table_bits);

    // Shrink the root table if possible.
    if (table_bits > max_length) {
        table_bits = max_length;
        table_size = @as(usize, 1) << @intCast(table_bits);
    }
    var key: u32 = 0;
    var symbol: usize = 0;
    var code_bits: usize = 1;
    var step: usize = 2;
    while (true) : (code_bits += 1) {
        while (count[code_bits] != 0) : (count[code_bits] -= 1) {
            const code = HuffmanCode{ .bits = @intCast(code_bits), .value = sorted[symbol] };
            symbol += 1;
            replicateValue(root_table, key, step, table_size, code);
            key = getNextKey(key, @intCast(code_bits));
        }
        step <<= 1;
        if (code_bits >= table_bits) break;
    }

    // If root_bits != table_bits — only part of the table is filled; repeat.
    while (total_size != table_size) {
        @memcpy(root_table[table_size .. table_size * 2], root_table[0..table_size]);
        table_size <<= 1;
    }

    // Second-level tables + pointers to them in the root table.
    const mask: u32 = @intCast(total_size - 1);
    var low: i64 = -1;
    var len: usize = root_bits + 1;
    step = 2;
    while (len <= max_length) : ({
        len += 1;
        step <<= 1;
    }) {
        while (count[len] != 0) : (count[len] -= 1) {
            if (@as(i64, key & mask) != low) {
                table_off += table_size;
                table_bits = nextTableBitSize(&count, len, root_bits);
                table_size = @as(usize, 1) << @intCast(table_bits);
                total_size += table_size;
                low = @intCast(key & mask);
                root_table[@intCast(low)].bits = @intCast(table_bits + root_bits);
                root_table[@intCast(low)].value = @intCast(table_off - @as(usize, @intCast(low)));
            }
            const code = HuffmanCode{
                .bits = @intCast(len - root_bits),
                .value = sorted[symbol],
            };
            symbol += 1;
            replicateValue(root_table, table_off + (key >> @intCast(root_bits)), step, table_size, code);
            key = getNextKey(key, @intCast(len));
        }
    }

    return total_size;
}

const kCodeLengthCodes = 18;
pub const kCodeLengthCodeOrder = [kCodeLengthCodes]u8{
    1, 2, 3, 4, 0, 5, 17, 6, 16, 7, 8, 9, 10, 11, 12, 13, 14, 15,
};
const kDefaultCodeLength = 8;
const kCodeLengthRepeatCode = 16;

/// Port of `ReadHuffmanCodeLengths` (dec_huffman.cc).
fn readHuffmanCodeLengths(
    gpa: std.mem.Allocator,
    code_length_code_lengths: *const [kCodeLengthCodes]u8,
    num_symbols: usize,
    code_lengths: []u8,
    br: *BitReader,
) bool {
    var symbol: usize = 0;
    var prev_code_len: u8 = kDefaultCodeLength;
    var repeat: i32 = 0;
    var repeat_code_len: u8 = 0;
    var space: i32 = 32768;
    var table: [32]HuffmanCode = .{HuffmanCode{}} ** 32;

    var counts: [16]u16 = .{0} ** 16;
    for (0..kCodeLengthCodes) |i| {
        counts[code_length_code_lengths[i]] += 1;
    }
    if (buildHuffmanTable(gpa, &table, 5, code_length_code_lengths, &counts) == 0) {
        return false;
    }

    while (symbol < num_symbols and space > 0) {
        br.refill();
        const p = table[br.peekFixedBits(5)];
        br.consume(p.bits);
        const code_len: u8 = @intCast(p.value);
        if (code_len < kCodeLengthRepeatCode) {
            repeat = 0;
            code_lengths[symbol] = code_len;
            symbol += 1;
            if (code_len != 0) {
                prev_code_len = code_len;
                space -= @as(i32, 32768) >> @as(u5, @intCast(code_len));
            }
        } else {
            const extra_bits: usize = code_len - 14; // 16 -> 2, 17 -> 3
            const old_repeat = repeat;
            var new_len: u8 = 0;
            if (code_len == kCodeLengthRepeatCode) {
                new_len = prev_code_len;
            }
            if (repeat_code_len != new_len) {
                repeat = 0;
                repeat_code_len = new_len;
            }
            if (repeat > 0) {
                repeat -= 2;
                repeat <<= @intCast(extra_bits);
                // Overflow protection on invalid streams (UB in C++ here).
                if (repeat > 1 << 25) return false;
            }
            repeat +%= @intCast(br.readBits(extra_bits) + 3);
            const repeat_delta = repeat - old_repeat;
            if (repeat_delta < 0 or symbol + @as(usize, @intCast(repeat_delta)) > num_symbols) {
                return false;
            }
            @memset(code_lengths[symbol .. symbol + @as(usize, @intCast(repeat_delta))], repeat_code_len);
            symbol += @intCast(repeat_delta);
            if (repeat_code_len != 0) {
                space -= repeat_delta << @as(u5, @intCast(15 - @as(i32, repeat_code_len)));
            }
        }
    }
    if (space != 0) {
        return false;
    }
    @memset(code_lengths[symbol..], 0);
    return true;
}

/// Port of `ReadSimpleCode` (dec_huffman.cc).
fn readSimpleCode(alphabet_size: usize, br: *BitReader, table: []HuffmanCode) bool {
    const max_bits: usize = if (alphabet_size > 1) bits.floorLog2Nonzero(alphabet_size - 1) + 1 else 0;

    var num_symbols: usize = @intCast(br.readFixedBits(2) + 1);

    var symbols: [4]u16 = .{ 0, 0, 0, 0 };
    for (0..num_symbols) |i| {
        const symbol: u16 = @intCast(br.readBits(max_bits));
        if (symbol >= alphabet_size) return false;
        symbols[i] = symbol;
    }

    for (0..num_symbols - 1) |i| {
        for (i + 1..num_symbols) |j| {
            if (symbols[i] == symbols[j]) return false;
        }
    }

    // With 4 symbols there is an option to encode a fifth.
    if (num_symbols == 4) num_symbols += @intCast(br.readFixedBits(1));

    const swapSymbols = struct {
        fn swap(s: *[4]u16, i: usize, j: usize) void {
            const t = s[j];
            s[j] = s[i];
            s[i] = t;
        }
    }.swap;

    var table_size: usize = 1;
    switch (num_symbols) {
        1 => table[0] = .{ .bits = 0, .value = symbols[0] },
        2 => {
            if (symbols[0] > symbols[1]) swapSymbols(&symbols, 0, 1);
            table[0] = .{ .bits = 1, .value = symbols[0] };
            table[1] = .{ .bits = 1, .value = symbols[1] };
            table_size = 2;
        },
        3 => {
            if (symbols[1] > symbols[2]) swapSymbols(&symbols, 1, 2);
            table[0] = .{ .bits = 1, .value = symbols[0] };
            table[2] = .{ .bits = 1, .value = symbols[0] };
            table[1] = .{ .bits = 2, .value = symbols[1] };
            table[3] = .{ .bits = 2, .value = symbols[2] };
            table_size = 4;
        },
        4 => {
            for (0..3) |i| {
                for (i + 1..4) |j| {
                    if (symbols[i] > symbols[j]) swapSymbols(&symbols, i, j);
                }
            }
            table[0] = .{ .bits = 2, .value = symbols[0] };
            table[2] = .{ .bits = 2, .value = symbols[1] };
            table[1] = .{ .bits = 2, .value = symbols[2] };
            table[3] = .{ .bits = 2, .value = symbols[3] };
            table_size = 4;
        },
        5 => {
            if (symbols[2] > symbols[3]) swapSymbols(&symbols, 2, 3);
            table[0] = .{ .bits = 1, .value = symbols[0] };
            table[1] = .{ .bits = 2, .value = symbols[1] };
            table[2] = .{ .bits = 1, .value = symbols[0] };
            table[3] = .{ .bits = 3, .value = symbols[2] };
            table[4] = .{ .bits = 1, .value = symbols[0] };
            table[5] = .{ .bits = 2, .value = symbols[1] };
            table[6] = .{ .bits = 1, .value = symbols[0] };
            table[7] = .{ .bits = 3, .value = symbols[3] };
            table_size = 8;
        },
        else => return false,
    }

    const goal_size: usize = @as(usize, 1) << kHuffmanTableBits;
    while (table_size != goal_size) {
        @memcpy(table[table_size .. table_size * 2], table[0..table_size]);
        table_size <<= 1;
    }
    return true;
}

/// Port of `HuffmanDecodingData` (dec_huffman.h/cc).
pub const HuffmanDecodingData = struct {
    table: std.ArrayList(HuffmanCode) = .empty,

    pub fn deinit(self: *HuffmanDecodingData, gpa: std.mem.Allocator) void {
        self.table.deinit(gpa);
    }

    /// Port of `HuffmanDecodingData::ReadFromBitStream`.
    /// Returns false if the code could not be read.
    pub fn readFromBitStream(self: *HuffmanDecodingData, gpa: std.mem.Allocator, alphabet_size: usize, br: *BitReader) bool {
        if (alphabet_size > (@as(usize, 1) << kPrefixMaxBits)) return false;

        // simple_code_or_skip: 1 — simple code; 0/2/3 — number of skipped lengths.
        const simple_code_or_skip: u32 = @intCast(br.readFixedBits(2));
        if (simple_code_or_skip == 1) {
            self.table.resize(gpa, 1 << kHuffmanTableBits) catch return false;
            @memset(self.table.items, HuffmanCode{});
            return readSimpleCode(alphabet_size, br, self.table.items);
        }

        const code_lengths = gpa.alloc(u8, alphabet_size) catch return false;
        defer gpa.free(code_lengths);
        @memset(code_lengths, 0);
        var code_length_code_lengths: [kCodeLengthCodes]u8 = .{0} ** kCodeLengthCodes;
        var space: i32 = 32;
        var num_codes: usize = 0;
        // Static Huffman code for the code lengths of code lengths (brotli).
        const huff = [16]HuffmanCode{
            .{ .bits = 2, .value = 0 }, .{ .bits = 2, .value = 4 }, .{ .bits = 2, .value = 3 }, .{ .bits = 3, .value = 2 },
            .{ .bits = 2, .value = 0 }, .{ .bits = 2, .value = 4 }, .{ .bits = 2, .value = 3 }, .{ .bits = 4, .value = 1 },
            .{ .bits = 2, .value = 0 }, .{ .bits = 2, .value = 4 }, .{ .bits = 2, .value = 3 }, .{ .bits = 3, .value = 2 },
            .{ .bits = 2, .value = 0 }, .{ .bits = 2, .value = 4 }, .{ .bits = 2, .value = 3 }, .{ .bits = 4, .value = 5 },
        };
        var i: usize = simple_code_or_skip;
        while (i < kCodeLengthCodes and space > 0) : (i += 1) {
            const code_len_idx = kCodeLengthCodeOrder[i];
            br.refill();
            const p = huff[br.peekFixedBits(4)];
            br.consume(p.bits);
            const v: u8 = @intCast(p.value);
            code_length_code_lengths[code_len_idx] = v;
            if (v != 0) {
                space -= @as(i32, 32) >> @as(u5, @intCast(v));
                num_codes += 1;
            }
        }
        const ok = (num_codes == 1 or space == 0) and
            readHuffmanCodeLengths(gpa, &code_length_code_lengths, alphabet_size, code_lengths, br);
        if (!ok) return false;

        var counts: [16]u16 = .{0} ** 16;
        for (code_lengths) |l| {
            counts[l] += 1;
        }
        self.table.resize(gpa, alphabet_size + 376) catch return false;
        @memset(self.table.items, HuffmanCode{});
        const table_size = buildHuffmanTable(gpa, self.table.items, kHuffmanTableBits, code_lengths, &counts);
        if (table_size == 0 or table_size > self.table.items.len) return false;
        self.table.resize(gpa, table_size) catch return false;
        return true;
    }

    /// Port of `HuffmanDecodingData::ReadSymbol`.
    pub fn readSymbol(self: *const HuffmanDecodingData, br: *BitReader) u16 {
        var table: []const HuffmanCode = self.table.items;
        table = table[br.peekBits(kHuffmanTableBits)..];
        var n_bits: usize = table[0].bits;
        if (n_bits > kHuffmanTableBits) {
            br.consume(kHuffmanTableBits);
            n_bits -= kHuffmanTableBits;
            table = table[table[0].value..];
            table = table[br.peekBits(n_bits)..];
        }
        br.consume(table[0].bits);
        return table[0].value;
    }
};

// ---------------------------------------------------------------------------
// Helper canonical encoder (for tests).
// ---------------------------------------------------------------------------

/// Canonical Huffman codes by lengths (order: length, then symbol number).
pub fn canonicalCodes(code_lengths: []const u8, codes: []u32) void {
    var next_code: [kPrefixMaxBits + 2]u32 = .{0} ** (kPrefixMaxBits + 2);
    var bl_count: [kPrefixMaxBits + 2]u32 = .{0} ** (kPrefixMaxBits + 2);
    for (code_lengths) |l| bl_count[l] += 1;
    bl_count[0] = 0;
    var code: u32 = 0;
    for (1..kPrefixMaxBits + 2) |l| {
        code = (code + bl_count[l - 1]) << 1;
        next_code[l] = code;
    }
    for (code_lengths, 0..) |l, sym| {
        if (l != 0) {
            codes[sym] = next_code[l];
            next_code[l] += 1;
        }
    }
}

pub inline fn reverseBits(value: u32, n_bits: usize) u32 {
    var v: u32 = value;
    var r: u32 = 0;
    for (0..n_bits) |_| {
        r = (r << 1) | (v & 1);
        v >>= 1;
    }
    return r;
}

/// Build Huffman code lengths from frequencies (for the test encoder).
/// A simple O(n^2) merge-of-two-minima implementation; good enough for test
/// alphabets (<= 4096 symbols).
pub fn huffmanCodeLengths(gpa: std.mem.Allocator, freqs: []const u32, lengths: []u8) !void {
    @memset(lengths, 0);
    const Node = struct { weight: u64, left: i32 = -1, right: i32 = -1, sym: i32 = -1 };
    var nodes: std.ArrayList(Node) = .empty;
    defer nodes.deinit(gpa);
    var active: std.ArrayList(usize) = .empty;
    defer active.deinit(gpa);
    for (freqs, 0..) |f, i| {
        if (f != 0) {
            try nodes.append(gpa, .{ .weight = f, .sym = @intCast(i) });
            try active.append(gpa, nodes.items.len - 1);
        }
    }
    if (active.items.len == 0) return;
    if (active.items.len == 1) {
        lengths[@intCast(nodes.items[active.items[0]].sym)] = 1;
        return;
    }
    while (active.items.len > 1) {
        // Find the two smallest active nodes by weight.
        var m1: usize = 0;
        var m2: usize = 1;
        if (nodes.items[active.items[m1]].weight > nodes.items[active.items[m2]].weight) {
            m1 = 1;
            m2 = 0;
        }
        for (active.items[2..]) |idx| {
            const w = nodes.items[idx].weight;
            if (w < nodes.items[active.items[m1]].weight) {
                m2 = m1;
                m1 = active_pos: {
                    for (active.items, 0..) |a, pos| {
                        if (a == idx) break :active_pos pos;
                    }
                    unreachable;
                };
            } else if (w < nodes.items[active.items[m2]].weight) {
                for (active.items, 0..) |a, pos| {
                    if (a == idx) {
                        m2 = pos;
                        break;
                    }
                }
            }
        }
        const n1 = active.items[m1];
        const n2 = active.items[m2];
        const w = nodes.items[n1].weight + nodes.items[n2].weight;
        try nodes.append(gpa, .{ .weight = w, .left = @intCast(n1), .right = @intCast(n2) });
        // Replace i1 with the new node, remove i2 (the order does not matter).
        active.items[m1] = nodes.items.len - 1;
        _ = active.swapRemove(m2);
    }
    const root = active.items[0];

    const Ctx = struct {
        nodes: []const Node,
        depths: []usize,
        fn walk(c: *const @This(), idx: usize, depth: usize) void {
            const nd = c.nodes[idx];
            if (nd.sym >= 0) {
                c.depths[@intCast(nd.sym)] = depth;
                return;
            }
            c.walk(@intCast(nd.left), depth + 1);
            c.walk(@intCast(nd.right), depth + 1);
        }
    };
    const depths = try gpa.alloc(usize, freqs.len);
    defer gpa.free(depths);
    @memset(depths, 0);
    const ctx = Ctx{ .nodes = nodes.items, .depths = depths };
    ctx.walk(root, 0);
    for (depths, 0..) |d, i| {
        lengths[i] = @intCast(@min(d, kPrefixMaxBits));
    }
}

/// Write a prefix code (header) in Brotli format: a simple code for <= 4
/// non-zero symbols, otherwise a complex code with a code-length code.
pub fn writePrefixCodeHeader(gpa: std.mem.Allocator, w: anytype, alphabet_size: usize, code_lengths: []const u8) !void {
    _ = gpa;
    var nonzero: usize = 0;
    for (code_lengths) |l| {
        if (l != 0) nonzero += 1;
    }
    if (nonzero == 0) {
        // An empty code is not used; we should never get here.
        return error.EmptyPrefixCode;
    }
    if (nonzero <= 4) {
        // Simple code (RFC 7932 §9.6.2): 2 bits = 1, then NSYM-1 (2 bits),
        // symbols, optionally a 5th (only for NSYM=4).
        //
        // The decoder gives the FIRST written symbol the shortest code:
        //   NSYM=1: length 0 (degenerate code);
        //   NSYM=2: (1, 1);
        //   NSYM=3: (1, 2, 2);
        //   NSYM=4: (2, 2, 2, 2) or (1, 2, 3, 3) — the fifth bit.
        // Therefore symbols are written in (length, id) order; if the lengths
        // do not form a valid shape, fall back to the complex code.
        var syms: [4]u16 = .{ 0, 0, 0, 0 };
        var lens: [4]u8 = .{ 0, 0, 0, 0 };
        var k: usize = 0;
        for (code_lengths, 0..) |l, i| {
            if (l != 0) {
                syms[k] = @intCast(i);
                lens[k] = l;
                k += 1;
            }
        }
        // Stable sort by (length, id): the original order is already by id.
        for (1..k) |i| {
            var j = i;
            while (j > 0 and lens[j] < lens[j - 1]) : (j -= 1) {
                std.mem.swap(u16, &syms[j], &syms[j - 1]);
                std.mem.swap(u8, &lens[j], &lens[j - 1]);
            }
        }
        const nsym = k;
        var simple_ok = true;
        var extra5: u1 = 0;
        switch (nsym) {
            // NSYM=1 — a degenerate code: the symbol is read with zero bits
            // regardless of the written length (brotli semantics;
            // huffmanCodeLengths produces length 0 for a single symbol).
            1 => simple_ok = true,
            2 => simple_ok = lens[0] == 1 and lens[1] == 1,
            3 => simple_ok = lens[0] == 1 and lens[1] == 2 and lens[2] == 2,
            4 => {
                if (lens[0] == 2 and lens[1] == 2 and lens[2] == 2 and lens[3] == 2) {
                    extra5 = 0;
                } else if (lens[0] == 1 and lens[1] == 2 and lens[2] == 3 and lens[3] == 3) {
                    extra5 = 1;
                } else {
                    simple_ok = false;
                }
            },
            else => unreachable,
        }
        if (simple_ok) {
            w.write(2, 1);
            w.write(2, nsym - 1);
            const max_bits: usize = if (alphabet_size > 1) bits.floorLog2Nonzero(alphabet_size - 1) + 1 else 0;
            for (0..nsym) |i| {
                w.write(max_bits, syms[i]);
            }
            if (nsym == 4) {
                w.write(1, extra5);
            }
            return;
        }
    }
    // Complex code: 2 bits = 0 (no skips), then the code-length-code lengths
    // via the static table from dec_huffman.cc, then the lengths themselves.
    w.write(2, 0);
    // Fixed code-length-code scheme: symbols 1..4 -> length 3,
    // symbols 0 and 5 -> length 4, symbols 6..17 -> length 5.
    // Kraft check: 4/8 + 2/16 + 12/32 = 1 (a complete code).
    const enc: [6][2]usize = .{
        .{ 2, 0 }, // value 0
        .{ 4, 7 }, // value 1
        .{ 3, 3 }, // value 2
        .{ 2, 2 }, // value 3
        .{ 2, 1 }, // value 4
        .{ 4, 15 }, // value 5
    };
    var clcl: [kCodeLengthCodes]u8 = undefined;
    for (0..kCodeLengthCodes) |i| {
        const sym = kCodeLengthCodeOrder[i];
        clcl[i] = if (sym >= 1 and sym <= 4) 3 else if (sym == 0 or sym == 5) 4 else 5;
        w.write(enc[clcl[i]][0], enc[clcl[i]][1]);
    }
    // Canonical codes for the code-length code: lengths must be indexed by
    // SYMBOL NUMBER (0..17), not by emission order.
    var sym_lens: [kCodeLengthCodes]u8 = undefined;
    for (0..kCodeLengthCodes) |s| {
        sym_lens[s] = if (s >= 1 and s <= 4) 3 else if (s == 0 or s == 5) 4 else 5;
    }
    var clcl_codes: [kCodeLengthCodes]u32 = undefined;
    canonicalCodes(&sym_lens, &clcl_codes);
    // Write the alphabet symbol lengths (only up to the last non-zero);
    // the decoder pads with zeros on its own once space is exhausted (space == 0).
    var last: usize = 0;
    for (code_lengths, 0..) |l, i| {
        if (l != 0) last = i;
    }
    for (0..last + 1) |sym| {
        const l = code_lengths[sym];
        std.debug.assert(l < kCodeLengthCodes);
        // The code length of symbol l in the code-length alphabet is sym_lens[l].
        const nb = sym_lens[l];
        w.write(nb, reverseBits(clcl_codes[l], nb));
    }
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "prefix code: simple code NSYM=2 round trip" {
    const gpa = testing.allocator;
    const BitWriter = @import("bits").bit_io.BitWriter;
    var w = BitWriter.init(gpa);
    defer w.deinit();
    // Simple code with 2 symbols {5, 2}: the table sorts the pair ascending.
    w.write(2, 1); // simple
    w.write(2, 1); // nsym = 2
    w.write(8, 5); // alphabet_size = 256 -> max_bits = 8
    w.write(8, 2);
    w.write(1, 1); // bit 1 -> the second symbol of the pair (5)
    w.zeroPadToByte(); const bytes = try w.takeBytes();
    defer gpa.free(bytes);

    var br = BitReader.init(bytes);
    var data = HuffmanDecodingData{};
    defer data.deinit(gpa);
    try testing.expect(data.readFromBitStream(gpa, 256, &br));
    try testing.expectEqual(@as(u16, 5), data.readSymbol(&br));
    try testing.expect(br.allReadsWithinBounds());
}

test "prefix code: complex code round trip" {
    const gpa = testing.allocator;
    const BitWriter = @import("bits").bit_io.BitWriter;
    // Complete code (Kraft: 2/4 + 3/8 + 1/16 + 2/32 = 1).
    const lengths = [_]u8{ 2, 2, 3, 3, 3, 4, 5, 5 };
    var w = BitWriter.init(gpa);
    defer w.deinit();
    try writePrefixCodeHeader(gpa, &w, 8, &lengths);
    var codes: [8]u32 = undefined;
    canonicalCodes(&lengths, &codes);
    const symbols = [_]u16{ 0, 6, 1, 7, 5, 3 };
    for (symbols) |s| {
        w.write(lengths[s], reverseBits(codes[s], lengths[s]));
    }
    w.zeroPadToByte(); const bytes = try w.takeBytes();
    defer gpa.free(bytes);

    var br = BitReader.init(bytes);
    var data = HuffmanDecodingData{};
    defer data.deinit(gpa);
    try testing.expect(data.readFromBitStream(gpa, 8, &br));
    for (symbols) |s| {
        try testing.expectEqual(s, data.readSymbol(&br));
    }
    try testing.expect(br.allReadsWithinBounds());
}

test "prefix code: RLE repeat-prev in ReadHuffmanCodeLengths" {
    const gpa = testing.allocator;
    const BitWriter = @import("bits").bit_io.BitWriter;
    // Complete code of 8 symbols: [3 x 8] (Kraft: 8/8 = 1). We write it via
    // repeat-prev: the first 3 triplets with symbol 3, then repeat-prev for
    // 5 more triplets: repeat = 3 + extra; we need delta = 5 -> extra = 2 (3 + 2 = 5).
    var lengths: [8]u8 = .{3} ** 8;
    _ = &lengths;
    var w = BitWriter.init(gpa);
    defer w.deinit();
    w.write(2, 0); // complex code
    const enc: [6][2]usize = .{ .{ 2, 0 }, .{ 4, 7 }, .{ 3, 3 }, .{ 2, 2 }, .{ 2, 1 }, .{ 4, 15 } };
    var clcl: [kCodeLengthCodes]u8 = undefined;
    for (0..kCodeLengthCodes) |i| {
        const sym = kCodeLengthCodeOrder[i];
        clcl[i] = if (sym >= 1 and sym <= 4) 3 else if (sym == 0 or sym == 5) 4 else 5;
        w.write(enc[clcl[i]][0], enc[clcl[i]][1]);
    }
    var sym_lens: [kCodeLengthCodes]u8 = undefined;
    for (0..kCodeLengthCodes) |sn| {
        sym_lens[sn] = if (sn >= 1 and sn <= 4) 3 else if (sn == 0 or sn == 5) 4 else 5;
    }
    var clcl_codes: [kCodeLengthCodes]u32 = undefined;
    canonicalCodes(&sym_lens, &clcl_codes);
    // Three triplets with symbol "3":
    w.write(3, reverseBits(clcl_codes[3], 3));
    w.write(3, reverseBits(clcl_codes[3], 3));
    w.write(3, reverseBits(clcl_codes[3], 3));
    // repeat-prev (symbol 16): extra = 2 bits, value 2 => 5 repeats.
    w.write(5, reverseBits(clcl_codes[16], 5));
    w.write(2, 2);
    // Total 3 + 5 = 8 symbols with value 3; space: 8 * (32768>>3) = 32768 ✓.
    // Canonical codes: symbols 0..7 get codes 0..7 of length 3.
    for (0..8) |sym| {
        w.write(3, reverseBits(@intCast(sym), 3));
    }
    w.zeroPadToByte(); const bytes = try w.takeBytes();
    defer gpa.free(bytes);

    var br = BitReader.init(bytes);
    var data = HuffmanDecodingData{};
    defer data.deinit(gpa);
    try testing.expect(data.readFromBitStream(gpa, 8, &br));
    for (0..8) |sym| {
        try testing.expectEqual(@as(u16, @intCast(sym)), data.readSymbol(&br));
    }
    try testing.expect(br.allReadsWithinBounds());
}

test "buildHuffmanTable: single symbol" {
    const gpa = testing.allocator;
    var counts: [16]u16 = .{0} ** 16;
    counts[1] = 1;
    var lengths = [_]u8{ 1, 0 };
    var table: [256]HuffmanCode = undefined;
    const size = buildHuffmanTable(gpa, &table, kHuffmanTableBits, &lengths, &counts);
    try testing.expect(size > 0);
    try testing.expectEqual(@as(u8, 0), table[0].bits);
    try testing.expectEqual(@as(u16, 0), table[0].value);
}

test "huffmanCodeLengths: complete code" {
    const gpa = testing.allocator;
    const freqs = [_]u32{ 10, 2, 3, 1, 8, 2, 1, 5 };
    var lengths: [8]u8 = undefined;
    try huffmanCodeLengths(gpa, &freqs, &lengths);
    // Kraft check: the sum of 2^-len == 1.
    var kraft: u32 = 0;
    var max_len: usize = 0;
    for (lengths) |l| {
        if (l != 0) kraft += @as(u32, 1) << @intCast(kPrefixMaxBits - l);
        max_len = @max(max_len, l);
    }
    try testing.expectEqual(@as(u32, 1) << kPrefixMaxBits, kraft);
    try testing.expect(max_len <= kPrefixMaxBits);
    // Encode and decode.
    const BitWriter = @import("bits").bit_io.BitWriter;
    var w = BitWriter.init(gpa);
    defer w.deinit();
    try writePrefixCodeHeader(gpa, &w, 8, &lengths);
    var codes: [8]u32 = undefined;
    canonicalCodes(&lengths, &codes);
    const symbols = [_]u16{ 0, 4, 0, 0, 7, 1, 4 };
    for (symbols) |s| {
        w.write(lengths[s], reverseBits(codes[s], lengths[s]));
    }
    w.zeroPadToByte(); const bytes = try w.takeBytes();
    defer gpa.free(bytes);
    var br = BitReader.init(bytes);
    var data = HuffmanDecodingData{};
    defer data.deinit(gpa);
    try testing.expect(data.readFromBitStream(gpa, 8, &br));
    for (symbols) |s| {
        try testing.expectEqual(s, data.readSymbol(&br));
    }
    try testing.expect(br.allReadsWithinBounds());
}

test "prefix code: simple code NSYM=1 (zero bits per symbol)" {
    const gpa = testing.allocator;
    const BitWriter = @import("bits").bit_io.BitWriter;
    var lengths = [_]u8{0} ** 300;
    lengths[42] = 1;
    var w = BitWriter.init(gpa);
    defer w.deinit();
    try writePrefixCodeHeader(gpa, &w, 300, &lengths);
    w.zeroPadToByte(); const bytes = try w.takeBytes();
    defer gpa.free(bytes);
    var br = BitReader.init(bytes);
    var data = HuffmanDecodingData{};
    defer data.deinit(gpa);
    try testing.expect(data.readFromBitStream(gpa, 300, &br));
    for (0..5) |_| {
        // The single symbol is encoded with zero bits.
        try testing.expectEqual(@as(u16, 42), data.readSymbol(&br));
    }
    try testing.expect(br.allReadsWithinBounds());
}
