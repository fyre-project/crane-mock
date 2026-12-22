const std = @import("std");
const builtin = @import("builtin");

/// A lock for short critical sections. Waiting for it cannot be cancelled.
pub const Mutex = if (builtin.os.tag.isDarwin()) UnfairMutex else FutexMutex;

/// The lock of Apple's systems. A waiting thread lends its priority to the one that holds the lock.
/// `std.Io.Threaded` of Zig 0.16 does not compile for arm64_32, the processor of older Apple Watches.
const UnfairMutex = struct {
    inner: std.c.os_unfair_lock = .{},

    pub fn lock(self: *UnfairMutex) void {
        std.c.os_unfair_lock_lock(&self.inner);
    }

    pub fn unlock(self: *UnfairMutex) void {
        std.c.os_unfair_lock_unlock(&self.inner);
    }

    pub fn tryLock(self: *UnfairMutex) bool {
        return std.c.os_unfair_lock_trylock(&self.inner);
    }
};

const FutexMutex = struct {
    inner: std.Io.Mutex = .init,

    pub fn lock(self: *FutexMutex) void {
        self.inner.lockUncancelable(std.Io.Threaded.global_single_threaded.io());
    }

    pub fn unlock(self: *FutexMutex) void {
        self.inner.unlock(std.Io.Threaded.global_single_threaded.io());
    }

    pub fn tryLock(self: *FutexMutex) bool {
        return self.inner.tryLock();
    }
};

/// Default multi-threaded allocator for C-ABI & JNI allocations.
pub const global_allocator: std.mem.Allocator = std.heap.smp_allocator;
