//! Bit-level I/O for the JXL codestream: a thin adapter over the `bitio`
//! package that keeps the bit-exact semantics of the libjxl port
//! (`dec_bit_reader.h` / `enc_bit_writer.h`).
//!
//! The accumulator mechanics (bulk little-endian 64-bit refill, the
//! zlib-style amortization) live in `bitio.FastBitReader`; this module
//! supplies the libjxl-specific behavior on top:
//!  - silent zero-padded overread: reads past the end of the stream
//!    return zeros and are only flagged by `close()` /
//!    `allReadsWithinBounds()` (via `bitio.PaddedSliceSource`);
//!  - `skipBits` over whole sections with libjxl overflow accounting;
//!  - a growing zero-padded writer buffer (`bitio.ListSink`).
//!
//! Both sides are little-endian and LSB-first within a byte, exactly as in
//! the JPEG XL codestream specification.

const std = @import("std");
const bitio = @import("bitio");

pub const kMaxBitsPerCall: usize = 56;
pub const kBitsPerByte: usize = 8;

const FastR = bitio.FastBitReader(.lsb_first, bitio.PaddedSliceSource);
const FastW = bitio.FastBitWriter(.lsb_first, bitio.ListSink);

/// Port of `jxl::BitReader`, delegating the accumulator work to bitio.
///
/// Reads bits written by `BitWriter`. Reading past the end of the stream
/// returns zeros and is flagged by `close()` / `allReadsWithinBounds()`,
/// matching libjxl.
pub const BitReader = struct {
    r: FastR,
    checked_out_of_bounds_bits: usize = 0,
    close_called: bool = false,

    /// `bytes` need not be aligned nor padded. Refills immediately.
    pub fn init(bytes: []const u8) BitReader {
        var br = BitReader{ .r = FastR.init(bitio.PaddedSliceSource.init(bytes)) };
        br.refill();
        return br;
    }

    /// Tops the accumulator up to >= 56 bits (one bulk LE-64 load in the
    /// common case); a no-op when the accumulator is already full enough.
    pub fn refill(self: *BitReader) void {
        self.r.refill();
    }

    /// Returns the bits that would be returned by read() without consuming.
    /// It is legal to peek at more bits than present; those bits are zero.
    /// Hot path: refills once, then reads the accumulator directly — after
    /// a refill the accumulator holds >= 56 bits (PaddedSliceSource keeps
    /// refilling with zeros past the end), and the bits above `cnt` are
    /// always zero, so the mask yields valid-or-zero bits like libjxl.
    pub fn peekFixedBits(self: *BitReader, comptime N: usize) u64 {
        comptime std.debug.assert(N <= kMaxBitsPerCall);
        if (self.r.cnt < N) self.refill();
        return self.r.acc & ((@as(u64, 1) << @intCast(N)) - 1);
    }

    pub fn peekBits(self: *BitReader, nbits: usize) u64 {
        std.debug.assert(nbits <= kMaxBitsPerCall);
        if (self.r.cnt < nbits) self.refill();
        return self.r.acc & ((@as(u64, 1) << @intCast(nbits)) - 1);
    }

    /// Removes bits from the buffer. The buffer must contain at least
    /// num_bits.
    pub fn consume(self: *BitReader, num_bits: usize) void {
        std.debug.assert(num_bits <= 64);
        self.r.consume(@intCast(num_bits)) catch unreachable;
    }

    pub fn readBits(self: *BitReader, nbits: usize) u64 {
        if (self.r.cnt < nbits) self.refill();
        const bits = self.r.acc & ((@as(u64, 1) << @intCast(nbits)) - 1);
        self.r.acc >>= @intCast(nbits);
        self.r.cnt -= @intCast(nbits);
        return bits;
    }

    pub fn readFixedBits(self: *BitReader, comptime N: usize) u64 {
        if (self.r.cnt < N) self.refill();
        const bits = self.r.acc & ((@as(u64, 1) << N) - 1);
        self.r.acc >>= N;
        self.r.cnt -= N;
        return bits;
    }

    /// Equivalent to calling readFixedBits(1) `skip0` times, but much faster.
    /// Mirrors the libjxl `BitReader::SkipBits` overflow accounting: an
    /// oversized skip poisons the position so `close()` reports failure.
    pub fn skipBits(self: *BitReader, skip0: usize) void {
        var skip = skip0;
        // Buffer is large enough - don't zero acc below.
        if (skip <= self.r.cnt) {
            if (skip == 64) {
                self.r.acc = 0;
            } else {
                self.r.acc >>= @intCast(skip);
            }
            self.r.cnt -= @intCast(skip);
            return;
        }

        // First deduct what we can satisfy from the buffer: zero the
        // accumulator; dropping `cnt` moves those buffered bits into the
        // consumed count (bitPosition() == bits_fed - cnt), matching the
        // libjxl `bits_in_buf = 0` step.
        skip -= self.r.cnt;
        self.r.cnt = 0;
        self.r.acc = 0;

        // Skip whole bytes straight through the source (O(1), like libjxl).
        const whole_bytes = skip / kBitsPerByte;
        skip %= kBitsPerByte;
        const avail = self.r.src.data.len - @min(self.r.src.pos, self.r.src.data.len);
        if (whole_bytes > avail) {
            // Overflow condition; jump the accounting past the end
            // (libjxl moves `next` to data.len and counts 8 overread bytes).
            const jumped = avail;
            self.r.src.pos += jumped;
            self.r.bits_fed += @as(u64, jumped) * kBitsPerByte + 8 * kBitsPerByte;
            skip += kBitsPerByte;
        } else {
            self.r.src.advanceBytes(whole_bytes);
            self.r.bits_fed += @as(u64, whole_bytes) * kBitsPerByte;
        }

        self.refill();
        self.consume(skip);
    }

    pub fn totalBitsConsumed(self: *const BitReader) usize {
        return @intCast(self.r.bitPosition());
    }

    pub fn totalBytes(self: *const BitReader) usize {
        return self.r.src.data.len;
    }

    pub fn jumpToByteBoundary(self: *BitReader) !void {
        const remainder = self.totalBitsConsumed() % kBitsPerByte;
        if (remainder == 0) return;
        if (self.readBits(kBitsPerByte - remainder) != 0) {
            return error.NonZeroPaddingBits;
        }
    }

    /// Forces the reader into an out-of-bounds state, like
    /// `BitReader::MarkUnhealthy`.
    pub fn markUnhealthy(self: *BitReader) void {
        const jumped = self.r.src.data.len - @min(self.r.src.pos, self.r.src.data.len);
        self.r.src.pos += jumped;
        self.r.bits_fed += @as(u64, jumped) * kBitsPerByte + 8 * kBitsPerByte;
    }

    /// Returns whether all bits read so far were within the input bounds.
    /// Marks the current position as checked (see `BitReader::Close`).
    pub fn allReadsWithinBounds(self: *BitReader) bool {
        self.checked_out_of_bounds_bits = self.totalBitsConsumed();
        return self.totalBitsConsumed() <= self.totalBytes() * kBitsPerByte;
    }

    /// Must be called once, after all reads; mirrors `BitReader::Close()`.
    pub fn close(self: *BitReader) !void {
        std.debug.assert(!self.close_called);
        self.close_called = true;
        if (self.totalBitsConsumed() > self.checked_out_of_bounds_bits and
            self.totalBitsConsumed() > self.totalBytes() * kBitsPerByte)
        {
            return error.ReadMoreBitsThanAvailable;
        }
    }
};

/// Port of `jxl::BitWriter`, delegating the accumulator work to bitio.
///
/// Writes bits into bytes in increasing addresses, least-significant-bit
/// first within a byte. Unlike libjxl (which uses an explicit Allotment
/// mechanism), this implementation simply grows a zero-padded byte buffer.
pub const BitWriter = struct {
    w: FastW,

    pub fn init(allocator: std.mem.Allocator) BitWriter {
        return .{ .w = FastW.init(bitio.ListSink.init(allocator)) };
    }

    pub fn deinit(self: *BitWriter) void {
        self.w.sink.deinit();
    }

    pub fn bitsWritten(self: *const BitWriter) usize {
        return @intCast(self.w.bitPosition());
    }

    /// Byte-aligned view of the written data.
    /// Caller must ensure byte alignment (zeroPadToByte).
    pub fn getSpan(self: *BitWriter) []const u8 {
        std.debug.assert(self.w.bitPosition() % kBitsPerByte == 0);
        self.w.flushReady() catch @panic("OOM");
        return self.w.sink.items()[0 .. self.w.bitPosition() / kBitsPerByte];
    }

    pub fn takeBytes(self: *BitWriter) ![]u8 {
        std.debug.assert(self.w.bitPosition() % kBitsPerByte == 0);
        try self.w.finish(); // align (no-op) + drain the accumulator
        return self.w.sink.toOwnedSlice();
    }

    /// Writes bits; can write up to 56 bits in one go.
    pub fn write(self: *BitWriter, n_bits: usize, bits: u64) void {
        std.debug.assert(n_bits <= kMaxBitsPerCall);
        std.debug.assert((bits >> @intCast(n_bits)) == 0);
        self.w.writeBitsAny(bits, @intCast(n_bits)) catch @panic("OOM");
    }

    pub fn zeroPadToByte(self: *BitWriter) void {
        _ = self.w.alignToByte() catch @panic("OOM");
    }

    /// Appends whole bytes (bulk `putSlice`); requires byte alignment —
    /// callers must `zeroPadToByte` first (all current call sites write
    /// TOC-padded section data, so this is always aligned). Emits the same
    /// bits as the per-byte `write(8, b)` loop it replaces.
    pub fn writeBytes(self: *BitWriter, bytes: []const u8) void {
        std.debug.assert(self.w.bitPosition() % kBitsPerByte == 0);
        self.w.writeBytes(bytes) catch @panic("OOM");
    }

    /// Concatenates another writer's bits without aligning first.
    pub fn appendUnaligned(self: *BitWriter, other: *BitWriter) void {
        other.w.flushReady() catch @panic("OOM");
        // Invariant: bits_put == items().len * 8 + cnt, so after the drain
        // items() holds exactly the whole bytes and acc the 0..7 tail bits.
        for (other.w.sink.items()) |b| {
            self.w.writeBitsAny(b, 8) catch @panic("OOM");
        }
        if (other.w.cnt > 0) {
            const mask = (@as(u64, 1) << @intCast(other.w.cnt)) - 1;
            self.w.writeBitsAny(other.w.acc & mask, @intCast(other.w.cnt)) catch @panic("OOM");
        }
    }
};

test "bit writer / bit reader roundtrip" {
    const alloc = std.testing.allocator;
    var w = BitWriter.init(alloc);
    defer w.deinit();

    w.write(3, 0b101);
    w.write(13, 0x1BEE);
    w.write(32, 0xDEADBEEF);
    w.write(56, 0x0123456789ABCD);
    w.zeroPadToByte();

    const span = w.getSpan();
    var br = BitReader.init(span);
    try std.testing.expectEqual(@as(u64, 0b101), br.readFixedBits(3));
    try std.testing.expectEqual(@as(u64, 0x1BEE), br.readFixedBits(13));
    try std.testing.expectEqual(@as(u64, 0xDEADBEEF), br.readFixedBits(32));
    try std.testing.expectEqual(@as(u64, 0x0123456789ABCD), br.readFixedBits(56));
    try br.close();
}

test "bit reader detects overread" {
    const alloc = std.testing.allocator;
    var w = BitWriter.init(alloc);
    defer w.deinit();
    w.write(4, 0xA);
    w.zeroPadToByte();
    var br = BitReader.init(w.getSpan());
    try std.testing.expectEqual(
        @as(u64, 0xA),
        br.readFixedBits(4),
    );
    _ = br.readBits(56); // past the end -> zeros
    _ = br.readBits(44); // more zeros
    // AllReadsWithinBounds reports the failure and marks it as checked.
    try std.testing.expect(!br.allReadsWithinBounds());
    // Since the out-of-bounds read was checked, close() succeeds
    // (matching libjxl BitReader::Close semantics).
    try br.close();

    // Without checking, close() reports the failure.
    var br2 = BitReader.init(w.getSpan());
    _ = br2.readBits(9);
    try std.testing.expectError(
        error.ReadMoreBitsThanAvailable,
        br2.close(),
    );
}

test "bit reader skip bits" {
    const alloc = std.testing.allocator;
    var w = BitWriter.init(alloc);
    defer w.deinit();
    var prng = std.Random.DefaultPrng.init(12345);
    const rand = prng.random();
    var expected: [200]u64 = undefined;
    var bits_at: [200]usize = undefined;
    var total: usize = 0;
    for (0..200) |i| {
        const nbits = 1 + rand.uintLessThan(usize, 56);
        const val = rand.int(u64) & ((@as(u64, 1) << @intCast(nbits)) - 1);
        w.write(nbits, val);
        expected[i] = val;
        bits_at[i] = total;
        total += nbits;
    }
    w.zeroPadToByte();

    // Randomly skip over a run of values, then verify the value at the
    // landing position by reading it.
    var br = BitReader.init(w.getSpan());
    var idx: usize = 0;
    while (idx < 200) {
        if (rand.boolean() and idx + 1 < 200) {
            const target = idx + 1 + rand.uintLessThan(
                usize,
                @min(50, 200 - idx - 1),
            );
            br.skipBits(bits_at[target] - br.totalBitsConsumed());
            idx = target;
        } else {
            // Recompute the width from the recorded offsets.
            const end = if (idx + 1 < 200) bits_at[idx + 1] else total;
            try std.testing.expectEqual(
                expected[idx],
                br.readBits(end - bits_at[idx]),
            );
            idx += 1;
        }
    }
}

test "bit writer append unaligned" {
    const alloc = std.testing.allocator;
    var a = BitWriter.init(alloc);
    defer a.deinit();
    var b = BitWriter.init(alloc);
    defer b.deinit();
    a.write(5, 0b10101);
    b.write(7, 0b1010101);
    a.appendUnaligned(&b);
    a.zeroPadToByte();

    var br = BitReader.init(a.getSpan());
    try std.testing.expectEqual(@as(u64, 0b10101), br.readFixedBits(5));
    try std.testing.expectEqual(@as(u64, 0b1010101), br.readFixedBits(7));
    try br.close();
}
