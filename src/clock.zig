const std = @import("std");
const builtin = @import("builtin");

/// Nanoseconds since some moment in the past. They also pass while the computer sleeps.
pub fn now() u64 {
    // `std.Io.Threaded` of Zig 0.16 does not compile for arm64_32, the processor of older Apple Watches.
    if (builtin.os.tag.isDarwin()) {
        var time: std.c.timespec = undefined;
        _ = std.c.clock_gettime(.MONOTONIC_RAW, &time);
        return @as(u64, @intCast(time.sec)) * std.time.ns_per_s + @as(u64, @intCast(time.nsec));
    }
    const io = std.Io.Threaded.global_single_threaded.io();
    return @intCast(@max(0, std.Io.Clock.boot.now(io).nanoseconds));
}

/// Seconds since 1970
pub fn wall() i64 {
    if (builtin.os.tag.isDarwin()) {
        var time: std.c.timespec = undefined;
        _ = std.c.clock_gettime(.REALTIME, &time);
        return time.sec;
    }
    const io = std.Io.Threaded.global_single_threaded.io();
    return @intCast(@divFloor(std.Io.Clock.real.now(io).nanoseconds, std.time.ns_per_s));
}

test "time passes" {
    const start = now();
    while (now() == start) {}
    try std.testing.expect(now() > start);
    // This file is from 2026.
    try std.testing.expect(wall() > 1_767_225_600);
}
