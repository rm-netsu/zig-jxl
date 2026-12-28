//! Counting-allocator instrumentation for the `--memtrace` profile:
//! tracks the requested live bytes (and the live allocation count) of
//! the whole CLI process, so each stage report can show what is actually
//! alive at that point (a high-water mark alone cannot attribute the
//! footprint to a stage because it never comes down).
//!
//! Memory tracing is its own instrumentation class, with its own CLI
//! flag: `--memtrace` (this module's live-set reports and the big-alloc
//! tracer) is independent of `--timing` (the stage clocks and RSS
//! points) — the two profiles answer different questions and neither
//! implies the other. Build-time, both classes fold away together
//! through the single master switch (below).
//!
//! The counter sits in this package (the lib module) and is re-exported
//! through `root.zig`, so the CLI front-end and the encoder share one
//! instance — a file imported by two different modules is compiled twice
//! and would otherwise carry two independent copies of the globals.
//!
//! Build-time switch: the reporting side (the [mem] lines, the big-alloc
//! tracer) folds away at comptime when bits.sys.instrumentation is false
//! — a non-instrumented CLI does not even mount the counter (see
//! main.zig), so nothing here is referenced.
//!
//! Accuracy notes:
//! - counts *requested* bytes (no page rounding the backing allocator
//!   adds), so the number is a lower bound on RSS, but exact for
//!   attribution;
//! - thread-safe: the fill lanes allocate through the encoder allocator,
//!   so the counters are atomics.

const std = @import("std");
const sys = @import("bits").sys;

var live_bytes: std.atomic.Value(usize) = std.atomic.Value(usize).init(0);
var live_allocs: std.atomic.Value(usize) = std.atomic.Value(usize).init(0);

/// Whether the `[mem]` reports and the big-alloc tracer print: set by the
/// `--memtrace` CLI flag (a separate instrumentation class from
/// `--timing` — memory tracing, not stage clocks). Nothing memory-
/// tracing prints or logs unless this is on.
pub var enabled: bool = false;

/// One `[mem]` line with the live set of the process at `stage`, through
/// the shared bits.sys log channel (a file on Linux, stderr elsewhere).
pub fn report(stage: []const u8) void {
    if (!sys.instrumentation) return;
    if (!enabled) return;
    const b = live_bytes.load(.monotonic);
    const n = live_allocs.load(.monotonic);
    var buf: [256]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, "[mem] live at {s}: {d} MiB in {d} allocations\n", .{ stage, b / (1024 * 1024), n }) catch return;
    sys.logLine(line);
}

pub fn liveBytes() usize {
    return live_bytes.load(.monotonic);
}

/// Allocator wrapper: forwards to the child allocator while counting the
/// requested bytes. `resize`/`remap` adjust the live delta; a `remap` that
/// moves the block keeps the accounting identical (same allocation, new
/// address).
pub const Counter = struct {
    child: std.mem.Allocator,

    const vtable = std.mem.Allocator.VTable{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };

    pub fn allocator(self: *Counter) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *Counter = @ptrCast(@alignCast(ctx));
        const child = self.child;
        const mem = child.vtable.alloc(child.ptr, len, alignment, ret_addr) orelse return null;
        // The big-alloc tracer: fires only under the runtime `--memtrace`
        // flag (the `sys.instrumentation` term keeps the whole branch —
        // format machinery included — out of non-instrumented builds at
        // comptime). It used to log on every instrumented run, flag or
        // not, silently growing /tmp/zjxl-mem.log; now the file appears
        // only when memory tracing is asked for.
        if (sys.instrumentation and enabled and len >= 4 * 1024 * 1024) {
            var buf: [128]u8 = undefined;
            const line = std.fmt.bufPrint(&buf, "[mem] big alloc {d} MiB at 0x{x}\n", .{ len / (1024 * 1024), ret_addr }) catch return mem;
            sys.logLine(line);
        }
        _ = live_bytes.fetchAdd(len, .monotonic);
        _ = live_allocs.fetchAdd(1, .monotonic);
        return mem;
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *Counter = @ptrCast(@alignCast(ctx));
        const child = self.child;
        if (!child.vtable.resize(child.ptr, memory, alignment, new_len, ret_addr)) return false;
        if (new_len > memory.len) {
            _ = live_bytes.fetchAdd(new_len - memory.len, .monotonic);
        } else {
            _ = live_bytes.fetchSub(memory.len - new_len, .monotonic);
        }
        return true;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *Counter = @ptrCast(@alignCast(ctx));
        const child = self.child;
        const mem = child.vtable.remap(child.ptr, memory, alignment, new_len, ret_addr) orelse return null;
        if (new_len > memory.len) {
            _ = live_bytes.fetchAdd(new_len - memory.len, .monotonic);
        } else {
            _ = live_bytes.fetchSub(memory.len - new_len, .monotonic);
        }
        return mem;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *Counter = @ptrCast(@alignCast(ctx));
        const child = self.child;
        _ = live_bytes.fetchSub(memory.len, .monotonic);
        _ = live_allocs.fetchSub(1, .monotonic);
        child.vtable.free(child.ptr, memory, alignment, ret_addr);
    }
};

test "Counter tracks live bytes through alloc/resize/free" {
    var counter = Counter{ .child = std.testing.allocator };
    const a = counter.allocator();
    const before = liveBytes();
    const buf = try a.alloc(u8, 1024);
    try std.testing.expectEqual(before + 1024, liveBytes());
    const bigger = try a.realloc(buf, 4096);
    try std.testing.expectEqual(before + 4096, liveBytes());
    a.free(bigger);
    try std.testing.expectEqual(before, liveBytes());
}
