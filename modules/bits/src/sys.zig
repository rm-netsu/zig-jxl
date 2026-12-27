//! Cross-platform system queries for the `--timing` instrumentation.
//!
//! The timing profile (stage clocks, RSS probes, the memtrace log) used
//! to issue raw Linux syscalls from four separate copies (the codec
//! layer, the modular stream, the MA-tree training and the entropy
//! histograms), which does not even compile on Windows — `std.posix`
//! file calls are `@compileError` there — while the `clock_gettime`
//! copies would trap at runtime wherever they did compile. This module is
//! now the single place that talks to the OS: one implementation per
//! supported platform, a degenerate fallback elsewhere, shared by every
//! package that carries timing probes (entropy, modular, the codec
//! layer all import jxl-bits).
//!
//! The probes deliberately stay context-free: the 0.16 `std.Io` file API
//! needs a threaded `Io` instance that is not threaded down to these
//! depths, so Linux keeps using raw syscalls.

const std = @import("std");
const builtin = @import("builtin");

/// Monotonic nanoseconds since an arbitrary epoch; for deltas only.
pub fn monotonicNs() u64 {
    switch (builtin.os.tag) {
        .linux => {
            var ts: std.os.linux.timespec = undefined;
            _ = std.os.linux.clock_gettime(std.os.linux.CLOCK.MONOTONIC, &ts);
            return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
        },
        // Degenerate elsewhere: stage deltas collapse to 0 ms instead of
        // breaking the build. Platforms get a real port when they need one.
        else => return 0,
    }
}

/// Peak resident set (high-water mark) in bytes; 0 when unavailable.
pub fn peakRssBytes() usize {
    switch (builtin.os.tag) {
        .linux => {
            var buf: [2048]u8 = undefined;
            const text = linuxReadSmallFile("/proc/self/status", &buf) orelse return 0;
            const needle = "VmHWM:";
            const idx = std.mem.indexOf(u8, text, needle) orelse return 0;
            var it = std.mem.tokenizeAny(u8, text[idx + needle.len ..], " \t\r\n");
            const kib = std.fmt.parseInt(usize, it.next() orelse return 0, 10) catch return 0;
            return kib * 1024;
        },
        else => return 0,
    }
}

/// Current resident set in bytes; 0 when unavailable.
pub fn rssBytes() usize {
    switch (builtin.os.tag) {
        .linux => {
            // statm: size resident shared ... — resident is field 2, pages.
            var buf: [128]u8 = undefined;
            const text = linuxReadSmallFile("/proc/self/statm", &buf) orelse return 0;
            var it = std.mem.tokenizeScalar(u8, text, ' ');
            _ = it.next();
            const pages = std.fmt.parseInt(usize, it.next() orelse return 0, 10) catch return 0;
            return pages * std.heap.pageSize();
        },
        else => return 0,
    }
}

/// Log channel for the `[mem]` reports. On Linux the lines go to
/// /tmp/zjxl-mem.log, kept open across reports: the CLI front-end and
/// `std.debug` share fd 2 with independent buffering, which interleaves
/// destructively, and the file keeps every line intact (and free of the
/// fill-trace spam). Elsewhere they print through `std.debug` — the same
/// channel the other `[timing]` lines use.
var log_fd: ?std.posix.fd_t = null;

pub fn logLine(line: []const u8) void {
    switch (builtin.os.tag) {
        .linux => {
            if (log_fd == null) {
                log_fd = std.posix.openat(std.posix.AT.FDCWD, "/tmp/zjxl-mem.log", .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true }, 0o644) catch null;
            }
            const fd = log_fd orelse return;
            _ = std.os.linux.write(fd, line.ptr, line.len);
        },
        else => std.debug.print("{s}", .{line}),
    }
}

/// Reads a small whole file (a /proc entry) via raw syscalls; null on
/// any failure. Open-per-probe: the probes run once per stage, so the
/// fd churn is noise, and there is no global fd state to keep
/// thread-safe (the fill lanes can reach `logLine`/probes in parallel).
fn linuxReadSmallFile(path: [:0]const u8, buf: []u8) ?[]u8 {
    const fd = std.os.linux.open(path, .{ .ACCMODE = .RDONLY }, 0);
    if (fd < 0) return null;
    defer _ = std.os.linux.close(@intCast(fd));
    const n = std.os.linux.read(@intCast(fd), buf.ptr, buf.len);
    if (n <= 0) return null;
    return buf[0..@intCast(n)];
}

test {
    // Force analysis of the platform prongs on whatever OS runs the tests
    // (file-scope decls are otherwise lazy and would hide prong errors).
    _ = monotonicNs;
    _ = peakRssBytes;
    _ = rssBytes;
    _ = logLine;
}
