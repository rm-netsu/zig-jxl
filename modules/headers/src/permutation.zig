//! Lehmer-coded permutations over the ANS stream — ports of libjxl
//! `coeff_order.h/cc` (`DecodePermutation`/`EncodePermutation`/`ReadPermutation`),
//! `lehmer_code.h` (`DecodeLehmerCode`/`ComputeLehmerCode`) and
//! `enc_coeff_order.cc` (`TokenizePermutation`).
//!
//! The permutation codec is shared infrastructure: the TOC (`toc.zig`,
//! `ReadGroupPermutation` — `--group_order=1` / center-first files) and the
//! VarDCT coefficient-order machinery (`used_orders` in the AC global
//! section) both serialize Lehmer codes with the same `kPermutationContexts`
//! ANS histograms. It lives in `jxl-headers` (next to its primary user, the
//! TOC) and depends only on `jxl-bits` + `jxl-entropy`; the VarDCT layer
//! imports it through the `headers` module.

const std = @import("std");
const bit_io = @import("bits").bit_io;
const bits = @import("bits").bits;

const BitReader = bit_io.BitReader;
const BitWriter = bit_io.BitWriter;

const dec_ans = @import("entropy").dec_ans;
const enc_ans = @import("entropy").enc_ans;
const ans_common = @import("entropy").ans_common;

const Allocator = std.mem.Allocator;

/// libjxl `kPermutationContexts`: ANS contexts for the order tokens.
pub const kPermutationContexts: usize = 8;

/// Port of `CoeffOrderContext`: the ANS context for an order token is the
/// `HybridUintConfig(0,0,0)` token of its value, capped at
/// kPermutationContexts-1.
pub fn coeffOrderContext(value: u32) usize {
    const token = ans_common.HybridUintConfig.kHybridUint000Config.encode(
        value,
    ).token;
    return @min(token, kPermutationContexts - 1);
}

/// `ValueOfLowest1Bit(i)` = value (2^k) of the lowest set bit of i>0.
pub fn lowestBitValue(x: u32) u32 {
    return x & (0 -% x);
}

/// Port of `DecodeLehmerCode` (lehmer_code.h). `temp` must have at least
/// `1 << ceilLog2(n)` elements; `permutation` receives the decoded
/// permutation of 0..n-1.
pub fn decodeLehmerCode(
    code: []const u32,
    temp: []u32,
    n: usize,
    permutation: []u32,
) void {
    std.debug.assert(n != 0);
    const log2n = bits.ceilLog2Nonzero(n);
    const padded_n = @as(usize, 1) << @intCast(log2n);

    for (0..padded_n) |i| {
        temp[i] = lowestBitValue(@intCast(i + 1));
    }

    for (0..n) |i| {
        var rank: u32 = code[i] + 1;

        // Extract i-th unused element via implicit order-statistics tree.
        var bit: usize = padded_n;
        var next: usize = 0;
        var b: usize = 0;
        while (b <= log2n) : (b += 1) {
            const cand = next + bit;
            bit >>= 1;
            if (temp[cand - 1] < rank) {
                next = cand;
                rank -= temp[cand - 1];
            }
        }
        permutation[i] = @intCast(next);

        // Mark as used.
        var idx = next + 1;
        while (idx <= padded_n) {
            temp[idx - 1] -= 1;
            idx += lowestBitValue(@intCast(idx));
        }
    }
}

/// Port of `ReadPermutation`: reads a Lehmer-coded permutation of
/// `size` elements (only positions `skip..end` are transmitted).
/// `order` may be null to consume (and discard) the permutation.
pub fn readPermutation(
    allocator: Allocator,
    skip: usize,
    size: usize,
    order: ?[]u32,
    br: *BitReader,
    reader: *dec_ans.ANSSymbolReader,
    context_map: []const u8,
) !void {
    const lehmer = try allocator.alloc(u32, size);
    defer allocator.free(lehmer);
    @memset(lehmer, 0);
    // temp space needs to be as large as the next power of 2, so doubling the
    // allocated size is enough.
    const temp = try allocator.alloc(u32, size * 2);
    defer allocator.free(temp);

    const end = reader.readHybridUint(
        coeffOrderContext(@intCast(size)),
        br,
        context_map,
    ) + skip;
    if (end > size) return error.InvalidPermutationSize;
    var last: u32 = 0;
    var i = skip;
    while (i < end) : (i += 1) {
        lehmer[i] = reader.readHybridUint(
            coeffOrderContext(last),
            br,
            context_map,
        );
        last = lehmer[i];
        if (lehmer[i] >= size - i) return error.InvalidLehmerCode;
    }
    if (order == null) return;
    decodeLehmerCode(lehmer, temp, size, order.?);
}

/// Port of libjxl `DecodePermutation` (coeff_order.cc): a standalone
/// Lehmer-coded permutation with its own `kPermutationContexts` ANS
/// histograms — used by the TOC (`ReadToc`) to permute the section
/// order (`--group_order=1` / center-first files) and by the
/// coefficient-order machinery. `order` receives a permutation of
/// 0..size-1.
pub fn decodePermutation(
    allocator: Allocator,
    skip: usize,
    size: usize,
    order: []u32,
    br: *BitReader,
) !void {
    var code = dec_ans.ANSCode{};
    defer code.deinit(allocator);
    var context_map: std.ArrayList(u8) = .empty;
    defer context_map.deinit(allocator);
    try dec_ans.decodeHistograms(
        allocator,
        br,
        kPermutationContexts,
        &code,
        &context_map,
        false,
    );
    var reader = try dec_ans.ANSSymbolReader.create(
        allocator,
        &code,
        br,
        0,
    );
    defer reader.deinit();
    try readPermutation(
        allocator,
        skip,
        size,
        order,
        br,
        &reader,
        context_map.items,
    );
    if (!reader.checkANSFinalState()) return error.InvalidANSStream;
}

/// Port of libjxl `EncodePermutation` (enc_coeff_order.cc): the inverse of
/// `decodePermutation` — tokenizes the Lehmer code of `order` and writes it
/// as one `kPermutationContexts` ANS stream. Used by the TOC-permutation
/// tests (the encoder itself writes unpermuted TOCs, like libjxl's
/// `WriteToc` without a permutation).
pub fn encodePermutation(
    allocator: Allocator,
    skip: usize,
    size: usize,
    order: []const u32,
    writer: *BitWriter,
) !void {
    var streams: [1]std.ArrayList(enc_ans.Token) = .{.empty};
    defer streams[0].deinit(allocator);
    try tokenizePermutation(
        allocator,
        order[0..size],
        skip,
        &streams[0],
    );
    var codes = enc_ans.EntropyEncodingData.init(
        allocator,
    );
    defer codes.deinit();
    const params = enc_ans.HistogramParams{};
    _ = try enc_ans.buildAndEncodeHistograms(
        allocator,
        &params,
        kPermutationContexts,
        streams[0..],
        &codes,
        writer,
    );
    _ = try enc_ans.writeTokens(
        allocator,
        streams[0].items,
        &codes,
        0,
        writer,
    );
}

/// Port of `ComputeLehmerCode` (lehmer_code.h): factorial-basis code of a
/// permutation of n unique indices in [0..n). `temp` must have n + 1
/// elements. N log N Fenwick-tree version.
pub fn computeLehmerCode(
    permutation: []const u32,
    temp: []u32,
    n: usize,
    code: []u32,
) void {
    @memset(temp[0 .. n + 1], 0);
    for (0..n) |idx| {
        const s = permutation[idx];
        // Compute sum in Fenwick tree.
        var penalty: u32 = 0;
        var i: usize = s + 1;
        while (i != 0) : (i &= i - 1) {
            penalty += temp[i];
        }
        std.debug.assert(s >= penalty);
        code[idx] = s - penalty;
        // Add operation in Fenwick tree.
        i = s + 1;
        while (i < n + 1) : (i += lowestBitValue(@intCast(i))) {
            temp[i] += 1;
        }
    }
}

/// Port of `TokenizePermutation` (enc_coeff_order.cc): the Lehmer code of
/// `order` (a permutation in zig-zag-index space), with the trailing zero
/// digits trimmed; the count of transmitted digits is tokenized first.
pub fn tokenizePermutation(
    allocator: Allocator,
    order: []const u32,
    skip: usize,
    tokens: *std.ArrayList(enc_ans.Token),
) !void {
    const size = order.len;
    const lehmer = try allocator.alloc(u32, size);
    defer allocator.free(lehmer);
    const temp = try allocator.alloc(u32, size + 1);
    defer allocator.free(temp);
    computeLehmerCode(order, temp, size, lehmer);
    var end = size;
    while (end > skip and lehmer[end - 1] == 0) end -= 1;
    try tokens.append(
        allocator,
        .{
            .context = @intCast(coeffOrderContext(@intCast(size))),
            .value = @intCast(end - skip),
        },
    );
    var last: u32 = 0;
    var i = skip;
    while (i < end) : (i += 1) {
        try tokens.append(
            allocator,
            .{
                .context = @intCast(coeffOrderContext(last)),
                .value = lehmer[i],
            },
        );
        last = lehmer[i];
    }
}

test "roundtrip computeLehmerCode/decodeLehmerCode" {
    // Reverse of 0..8: a non-trivial permutation with a full Lehmer code.
    const n = 8;
    var perm: [n]u32 = undefined;
    for (0..n) |i| perm[i] = @intCast(n - 1 - i);
    var code: [n]u32 = undefined;
    var temp: [n + 1]u32 = undefined;
    computeLehmerCode(&perm, &temp, n, &code);
    // Reverse permutation of 8 elements has Lehmer code 7,6,5,4,3,2,1,0.
    for (0..n) |i| try std.testing.expectEqual(@as(u32, @intCast(n - 1 - i)), code[i]);
    var decoded: [n]u32 = undefined;
    var dec_temp: [1 << 3]u32 = undefined;
    decodeLehmerCode(&code, &dec_temp, n, &decoded);
    try std.testing.expectEqualSlices(u32, &perm, &decoded);
}

test "roundtrip encodePermutation/decodePermutation" {
    const allocator = std.testing.allocator;
    const n = 24;
    var perm: [n]u32 = undefined;
    // A fixed scramble of 0..n-1 (not the identity, so the Lehmer code is
    // non-trivial).
    for (0..n) |i| perm[i] = @intCast((i *% 7 + 3) % n);
    // Ensure it is a permutation (7 and 24 are coprime, so yes).

    var writer = BitWriter.init(allocator);
    defer writer.deinit();
    try encodePermutation(allocator, 0, n, &perm, &writer);
    writer.zeroPadToByte();
    var br = BitReader.init(writer.getSpan());
    var out: [n]u32 = undefined;
    try decodePermutation(allocator, 0, n, &out, &br);
    try std.testing.expectEqualSlices(u32, &perm, &out);
}

test "roundtrip encodePermutation/decodePermutation with skip" {
    const allocator = std.testing.allocator;
    const n = 16;
    // With skip != 0 the transmitted Lehmer digits start at position
    // `skip`, so the permutation prefix [0..skip) must be the identity
    // (zero Lehmer digits) — the shape the coeff-order machinery relies
    // on (the first `skip` coefficients keep their natural positions).
    const skip = 4;
    var perm: [n]u32 = undefined;
    for (0..skip) |i| perm[i] = @intCast(i);
    for (skip..n) |i| perm[i] = @intCast(skip + ((i - skip) *% 5 + 1) % (n - skip));
    var writer = BitWriter.init(allocator);
    defer writer.deinit();
    try encodePermutation(allocator, skip, n, &perm, &writer);
    writer.zeroPadToByte();
    var br = BitReader.init(writer.getSpan());
    var out: [n]u32 = undefined;
    try decodePermutation(allocator, skip, n, &out, &br);
    try std.testing.expectEqualSlices(u32, &perm, &out);
}

test {
    std.testing.refAllDecls(@This());
}
