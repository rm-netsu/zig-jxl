//! Counting-allocator instrumentation for the `--timing` profile: tracks
//! the requested live bytes (and the live allocation count) of the whole
//! CLI process, so each stage report can show what is actually alive at
//! that point (`VmHWM`/peak-RSS alone cannot attribute the footprint to a
//! stage because a high-water mark never comes down).
//!
//! The counter sits in this package (the lib module) and is re-exported
//! through `root.zig`, so the CLI front-end and the encoder share one
//! instance — a file imported by two different modules is compiled twice
//! and would otherwise carry two independent copies of the globals.
//!
//! Accuracy notes:
//! - counts *requested* bytes (no page rounding the backing allocator
//!   adds), so the number is a lower bound on RSS, but exact for
//!   attribution;
//! - thread-safe: the fill lanes allocate through the encoder allocator,
//!   so the counters are atomics.

const std = @import("std");

var live_bytes: std.atomic.Value(usize) = std.atomic.Value(usize).init(0);
var live_allocs: std.atomic.Value(usize) = std.atomic.Value(usize).init(0);

/// Log file for the `[mem]` reports. The CLI front-end and `std.debug`
/// share fd 2 with independent buffering, which interleaves destructively;
/// the reports go to /tmp/zjxl-mem.log instead, so every line survives
/// (and the profile stays readable — the fill trace spam does not mix in).
var log_fd: std.posix.fd_t = -1;

/// Whether the stage reports print. Tied to the `--timing` flag the same
/// way the other `[timing]` traces are.
pub var enabled: bool = false;

/// One `[mem]` line with the live set of the process at `stage`.
pub fn report(stage: []const u8) void {
    if (!enabled) return;
    const b = live_bytes.load(.monotonic);
    const n = live_allocs.load(.monotonic);
    if (log_fd < 0) {
        log_fd = std.posix.openat(std.posix.AT.FDCWD, "/tmp/zjxl-mem.log", .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true }, 0o644) catch return;
    }
    var buf: [256]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, "[mem] live at {s}: {d} MiB in {d} allocations\n", .{ stage, b / (1024 * 1024), n }) catch return;
    _ = std.os.linux.write(log_fd, line.ptr, line.len);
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
        if (len >= 4 * 1024 * 1024) {
            var buf: [128]u8 = undefined;
            const line = std.fmt.bufPrint(&buf, "[mem] big alloc {d} MiB at 0x{x}\n", .{ len / (1024 * 1024), ret_addr }) catch return mem;
            if (log_fd < 0) {
                log_fd = std.posix.openat(std.posix.AT.FDCWD, "/tmp/zjxl-mem.log", .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true }, 0o644) catch return mem;
            }
            _ = std.os.linux.write(log_fd, line.ptr, line.len);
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
