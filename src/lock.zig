const std = @import("std");

/// Cross-platform uncancelable Mutex using Zig 0.16's OS-futex `std.Io.Mutex`
/// backed by `std.Io.Threaded.global_single_threaded.io()`.
pub const Mutex = struct {
    inner: std.Io.Mutex = .init,

    pub fn lock(self: *Mutex) void {
        self.inner.lockUncancelable(std.Io.Threaded.global_single_threaded.io());
    }

    pub fn unlock(self: *Mutex) void {
        self.inner.unlock(std.Io.Threaded.global_single_threaded.io());
    }

    pub fn tryLock(self: *Mutex) bool {
        return self.inner.tryLock();
    }
};

/// Default multi-threaded allocator for C-ABI & JNI allocations.
pub const global_allocator: std.mem.Allocator = std.heap.smp_allocator;
