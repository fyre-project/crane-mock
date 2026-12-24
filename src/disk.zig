//! What the engine does with a file for the user: it makes a new one, writes into it and takes it away again.
const std = @import("std");
const builtin = @import("builtin");

pub const Error = error{CannotBeWritten};

// `std.Io.Threaded` of Zig 0.16 does not compile for arm64_32, the processor of older Apple Watches.
const uses_libc = builtin.os.tag.isDarwin();

fn threaded() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

/// A file that nobody else has made
pub const File = struct {
    handle: if (uses_libc) std.c.fd_t else std.Io.File,

    /// `path` has to be a full one. There must be nothing yet, and no symbolic link either.
    pub fn create(path: [:0]const u8) Error!File {
        if (!std.fs.path.isAbsolute(path) or std.mem.indexOfScalar(u8, path, 0) != null) return error.CannotBeWritten;
        if (comptime !uses_libc) {
            const file = std.Io.Dir.createFileAbsolute(threaded(), path, .{ .exclusive = true }) catch return error.CannotBeWritten;
            return .{ .handle = file };
        }
        const flags = std.c.O{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true, .CLOEXEC = true };
        const handle = std.c.open(path, flags, @as(std.c.mode_t, 0o666));
        return if (handle < 0) error.CannotBeWritten else .{ .handle = handle };
    }

    pub fn write(self: File, bytes: []const u8, offset: u64) Error!void {
        if (comptime !uses_libc) return self.handle.writePositionalAll(threaded(), bytes, offset) catch error.CannotBeWritten;
        var done: usize = 0;
        while (done < bytes.len) {
            const count = std.c.pwrite(self.handle, bytes[done..].ptr, bytes.len - done, @intCast(offset + done));
            if (count > 0) {
                done += @intCast(count);
            } else if (count == 0 or std.c.errno(count) != .INTR) return error.CannotBeWritten;
        }
    }

    /// Takes away everything after the first `length` bytes.
    pub fn cut(self: File, length: u64) Error!void {
        if (comptime !uses_libc) return self.handle.setLength(threaded(), length) catch error.CannotBeWritten;
        if (std.c.ftruncate(self.handle, @intCast(length)) != 0) return error.CannotBeWritten;
    }

    /// The disk can still say now that something could not be written.
    pub fn close(self: File) Error!void {
        if (comptime !uses_libc) return self.handle.close(threaded());
        if (std.c.close(self.handle) != 0) return error.CannotBeWritten;
    }
};

pub fn delete(path: [:0]const u8) void {
    if (comptime !uses_libc) return std.Io.Dir.deleteFileAbsolute(threaded(), path) catch {};
    _ = std.c.unlink(path);
}

test "a file is only made where nothing is yet" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var folder = std.testing.tmpDir(.{});
    defer folder.cleanup();
    const path = try folder.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(path);
    const target = try std.fs.path.joinZ(allocator, &.{ path, "a.txt" });
    defer allocator.free(target);

    const file = try File.create(target);
    try file.write("hello", 0);
    try file.cut(2);
    try file.write("y!", 2);
    try file.close();
    const content = try folder.dir.readFileAlloc(io, "a.txt", allocator, .unlimited);
    defer allocator.free(content);
    try std.testing.expectEqualStrings("hey!", content);

    // Something is there, or a link that leads to nothing, or it is no full path.
    try std.testing.expectError(error.CannotBeWritten, File.create(target));
    try folder.dir.symLink(io, "missing.txt", "link.txt", .{});
    const link = try std.fs.path.joinZ(allocator, &.{ path, "link.txt" });
    defer allocator.free(link);
    try std.testing.expectError(error.CannotBeWritten, File.create(link));
    try std.testing.expectError(error.FileNotFound, folder.dir.access(io, "missing.txt", .{}));
    for ([_][:0]const u8{ "b.txt", "", "/no/such/folder/b.txt", "/tmp/a\x00b" }) |wrong| try std.testing.expectError(error.CannotBeWritten, File.create(wrong));

    delete(target);
    delete(target);
    try std.testing.expectError(error.FileNotFound, folder.dir.access(io, "a.txt", .{}));
}
