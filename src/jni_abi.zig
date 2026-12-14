//! Pure-Zig binary-compatible JNI C ABI definitions (JNI 1.1 – 1.8+).
//!
//! Enables compiling Android (`arm64-v8a`, `x86_64`) and desktop JVM
//! (`macos-arm64`, `linux-x86_64`, `linux-aarch64`) JNI shared libraries
//! directly from Zig 0.16.0 with ZERO JDK headers and ZERO Android NDK required.
//!
//! All slot indices in `JNINativeInterface` and `JNIInvokeInterface` are frozen
//! by the Java Native Interface Specification (Chapter 4 & 5).

const std = @import("std");

pub const jboolean = u8;
pub const jbyte = i8;
pub const jchar = u16;
pub const jshort = i16;
pub const jint = i32;
pub const jlong = i64;
pub const jfloat = f32;
pub const jdouble = f64;
pub const jsize = jint;

pub const jobject = ?*anyopaque;
pub const jclass = jobject;
pub const jstring = jobject;
pub const jarray = jobject;
pub const jbyteArray = jobject;
pub const jmethodID = ?*anyopaque;

pub const JNI_FALSE: jboolean = 0;
pub const JNI_TRUE: jboolean = 1;
pub const JNI_OK: jint = 0;
pub const JNI_EDETACHED: jint = -2;
pub const JNI_VERSION_1_6: jint = 0x00010006;
pub const JNI_ABORT: jint = 2;

pub const jvalue = extern union {
    z: jboolean,
    b: jbyte,
    c: jchar,
    s: jshort,
    i: jint,
    j: jlong,
    f: jfloat,
    d: jdouble,
    l: jobject,
};

pub const JNIEnv = *const JNINativeInterface;
pub const JavaVM = *const JNIInvokeInterface;

pub const JNIInvokeInterface = extern struct {
    reserved0: ?*anyopaque,
    reserved1: ?*anyopaque,
    reserved2: ?*anyopaque,
    DestroyJavaVM: *const fn (*JavaVM) callconv(.c) jint,
    AttachCurrentThread: *const fn (*JavaVM, *?*anyopaque, ?*anyopaque) callconv(.c) jint,
    DetachCurrentThread: *const fn (*JavaVM) callconv(.c) jint,
    GetEnv: *const fn (*JavaVM, *?*anyopaque, jint) callconv(.c) jint,
    AttachCurrentThreadAsDaemon: *const fn (*JavaVM, *?*anyopaque, ?*anyopaque) callconv(.c) jint,
};

/// Frozen JNI function pointer table (`JNINativeInterface_` indices 0..231).
/// Only the entrypoints we invoke are strongly typed; unused slots are opaque pointers
/// occupying exact pointer-sized positions to preserve binary offsets.
pub const JNINativeInterface = extern struct {
    reserved0: ?*anyopaque, // 0
    reserved1: ?*anyopaque, // 1
    reserved2: ?*anyopaque, // 2
    reserved3: ?*anyopaque, // 3
    GetVersion: *const fn (*JNIEnv) callconv(.c) jint, // 4
    DefineClass: ?*anyopaque, // 5
    FindClass: *const fn (*JNIEnv, [*:0]const u8) callconv(.c) jclass, // 6
    FromReflectedMethod: ?*anyopaque, // 7
    FromReflectedField: ?*anyopaque, // 8
    ToReflectedMethod: ?*anyopaque, // 9
    GetSuperclass: ?*anyopaque, // 10
    IsAssignableFrom: ?*anyopaque, // 11
    ToReflectedField: ?*anyopaque, // 12
    Throw: ?*anyopaque, // 13
    ThrowNew: *const fn (*JNIEnv, jclass, [*:0]const u8) callconv(.c) jint, // 14
    ExceptionOccurred: ?*anyopaque, // 15
    ExceptionDescribe: ?*anyopaque, // 16
    ExceptionClear: *const fn (*JNIEnv) callconv(.c) void, // 17
    FatalError: ?*anyopaque, // 18
    PushLocalFrame: ?*anyopaque, // 19
    PopLocalFrame: ?*anyopaque, // 20
    NewGlobalRef: *const fn (*JNIEnv, jobject) callconv(.c) jobject, // 21
    DeleteGlobalRef: *const fn (*JNIEnv, jobject) callconv(.c) void, // 22
    DeleteLocalRef: *const fn (*JNIEnv, jobject) callconv(.c) void, // 23
    IsSameObject: ?*anyopaque, // 24
    NewLocalRef: ?*anyopaque, // 25
    EnsureLocalCapacity: ?*anyopaque, // 26
    AllocObject: ?*anyopaque, // 27
    NewObject: ?*anyopaque, // 28
    NewObjectV: ?*anyopaque, // 29
    NewObjectA: ?*anyopaque, // 30
    GetObjectClass: *const fn (*JNIEnv, jobject) callconv(.c) jclass, // 31
    IsInstanceOf: ?*anyopaque, // 32
    GetMethodID: *const fn (*JNIEnv, jclass, [*:0]const u8, [*:0]const u8) callconv(.c) jmethodID, // 33
    CallObjectMethod: ?*anyopaque, // 34
    CallObjectMethodV: ?*anyopaque, // 35
    CallObjectMethodA: *const fn (*JNIEnv, jobject, jmethodID, [*]const jvalue) callconv(.c) jobject, // 36
    CallBooleanMethod: ?*anyopaque, // 37
    CallBooleanMethodV: ?*anyopaque, // 38
    CallBooleanMethodA: *const fn (*JNIEnv, jobject, jmethodID, [*]const jvalue) callconv(.c) jboolean, // 39
    _pad40_60: [21]?*anyopaque, // 40..60 (Byte/Char/Short/Int/Long/Float/Double methods)
    CallVoidMethod: ?*anyopaque, // 61
    CallVoidMethodV: ?*anyopaque, // 62
    CallVoidMethodA: *const fn (*JNIEnv, jobject, jmethodID, [*]const jvalue) callconv(.c) void, // 63
    _pad64_162: [99]?*anyopaque, // 64..162 (Nonvirtual, Fields, Static methods)
    NewString: *const fn (*JNIEnv, [*]const jchar, jsize) callconv(.c) jstring, // 163
    GetStringLength: *const fn (*JNIEnv, jstring) callconv(.c) jsize, // 164
    GetStringChars: *const fn (*JNIEnv, jstring, ?*jboolean) callconv(.c) ?[*]const jchar, // 165
    ReleaseStringChars: *const fn (*JNIEnv, jstring, [*]const jchar) callconv(.c) void, // 166
    NewStringUTF: *const fn (*JNIEnv, [*:0]const u8) callconv(.c) jstring, // 167
    GetStringUTFLength: *const fn (*JNIEnv, jstring) callconv(.c) jsize, // 168
    GetStringUTFChars: *const fn (*JNIEnv, jstring, ?*jboolean) callconv(.c) ?[*:0]const u8, // 169
    ReleaseStringUTFChars: *const fn (*JNIEnv, jstring, [*:0]const u8) callconv(.c) void, // 170
    GetArrayLength: *const fn (*JNIEnv, jarray) callconv(.c) jsize, // 171
    _pad172_175: [4]?*anyopaque, // 172..175
    NewByteArray: *const fn (*JNIEnv, jsize) callconv(.c) jbyteArray, // 176
    _pad177_183: [7]?*anyopaque, // 177..183
    GetByteArrayElements: *const fn (*JNIEnv, jbyteArray, ?*jboolean) callconv(.c) ?[*]jbyte, // 184
    _pad185_191: [7]?*anyopaque, // 185..191
    ReleaseByteArrayElements: *const fn (*JNIEnv, jbyteArray, [*]jbyte, jint) callconv(.c) void, // 192
    _pad193_199: [7]?*anyopaque, // 193..199
    GetByteArrayRegion: *const fn (*JNIEnv, jbyteArray, jsize, jsize, [*]jbyte) callconv(.c) void, // 200
    _pad201_207: [7]?*anyopaque, // 201..207
    SetByteArrayRegion: *const fn (*JNIEnv, jbyteArray, jsize, jsize, [*]const jbyte) callconv(.c) void, // 208
    _pad209_218: [10]?*anyopaque, // 209..218
    GetJavaVM: *const fn (*JNIEnv, *?*JavaVM) callconv(.c) jint, // 219
    _pad220_227: [8]?*anyopaque, // 220..227
    ExceptionCheck: *const fn (*JNIEnv) callconv(.c) jboolean, // 228
};

comptime {
    // Compile-time verification of exact JNI specification slot offsets!
    const ptr_size = @sizeOf(?*anyopaque);
    std.debug.assert(@offsetOf(JNINativeInterface, "GetVersion") == 4 * ptr_size);
    std.debug.assert(@offsetOf(JNINativeInterface, "FindClass") == 6 * ptr_size);
    std.debug.assert(@offsetOf(JNINativeInterface, "ExceptionClear") == 17 * ptr_size);
    std.debug.assert(@offsetOf(JNINativeInterface, "NewGlobalRef") == 21 * ptr_size);
    std.debug.assert(@offsetOf(JNINativeInterface, "DeleteGlobalRef") == 22 * ptr_size);
    std.debug.assert(@offsetOf(JNINativeInterface, "DeleteLocalRef") == 23 * ptr_size);
    std.debug.assert(@offsetOf(JNINativeInterface, "GetObjectClass") == 31 * ptr_size);
    std.debug.assert(@offsetOf(JNINativeInterface, "GetMethodID") == 33 * ptr_size);
    std.debug.assert(@offsetOf(JNINativeInterface, "CallObjectMethodA") == 36 * ptr_size);
    std.debug.assert(@offsetOf(JNINativeInterface, "CallBooleanMethodA") == 39 * ptr_size);
    std.debug.assert(@offsetOf(JNINativeInterface, "CallVoidMethodA") == 63 * ptr_size);
    std.debug.assert(@offsetOf(JNINativeInterface, "NewString") == 163 * ptr_size);
    std.debug.assert(@offsetOf(JNINativeInterface, "GetStringLength") == 164 * ptr_size);
    std.debug.assert(@offsetOf(JNINativeInterface, "GetStringChars") == 165 * ptr_size);
    std.debug.assert(@offsetOf(JNINativeInterface, "ReleaseStringChars") == 166 * ptr_size);
    std.debug.assert(@offsetOf(JNINativeInterface, "NewStringUTF") == 167 * ptr_size);
    std.debug.assert(@offsetOf(JNINativeInterface, "GetStringUTFLength") == 168 * ptr_size);
    std.debug.assert(@offsetOf(JNINativeInterface, "GetStringUTFChars") == 169 * ptr_size);
    std.debug.assert(@offsetOf(JNINativeInterface, "ReleaseStringUTFChars") == 170 * ptr_size);
    std.debug.assert(@offsetOf(JNINativeInterface, "GetArrayLength") == 171 * ptr_size);
    std.debug.assert(@offsetOf(JNINativeInterface, "NewByteArray") == 176 * ptr_size);
    std.debug.assert(@offsetOf(JNINativeInterface, "GetByteArrayElements") == 184 * ptr_size);
    std.debug.assert(@offsetOf(JNINativeInterface, "ReleaseByteArrayElements") == 192 * ptr_size);
    std.debug.assert(@offsetOf(JNINativeInterface, "GetByteArrayRegion") == 200 * ptr_size);
    std.debug.assert(@offsetOf(JNINativeInterface, "SetByteArrayRegion") == 208 * ptr_size);
    std.debug.assert(@offsetOf(JNINativeInterface, "GetJavaVM") == 219 * ptr_size);
    std.debug.assert(@offsetOf(JNINativeInterface, "ExceptionCheck") == 228 * ptr_size);
}

/// Converts a JNI UTF-16 (`jchar`) slice into standard UTF-8 (handling 4-byte supplementary
/// emojis via surrogate pairs and embedded NULs without Modified UTF-8 ART crashes).
/// Lone surrogates fall back to U+FFFD replacement characters.
pub fn utf16ToUtf8Alloc(allocator: std.mem.Allocator, utf16: []const jchar) std.mem.Allocator.Error![]u8 {
    if (utf16.len == 0) return "";
    if (std.unicode.utf16LeToUtf8Alloc(allocator, utf16)) |out| {
        return out;
    } else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(allocator);
            var it = std.unicode.Utf16LeIterator.init(utf16);
            while (true) {
                const cp: u21 = (it.nextCodepoint() catch 0xFFFD) orelse break;
                var buf: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(cp, &buf) catch 0;
                try out.appendSlice(allocator, buf[0..n]);
            }
            return out.toOwnedSlice(allocator);
        },
    }
}

/// Converts a UTF-8 byte slice into JNI UTF-16 (`jchar`) code units for `JNIEnv.NewString`.
/// Preserves 4-byte emojis (surrogate pairs) and embedded NULs safely for Android ART CheckJNI.
/// Malformed UTF-8 byte sequences are replaced with U+FFFD rather than failing or crashing.
pub fn utf8ToUtf16Alloc(allocator: std.mem.Allocator, utf8: []const u8) std.mem.Allocator.Error![]jchar {
    if (utf8.len == 0) return &.{};
    if (std.unicode.utf8ToUtf16LeAlloc(allocator, utf8)) |out| {
        return out;
    } else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            var out: std.ArrayList(jchar) = .empty;
            errdefer out.deinit(allocator);
            var i: usize = 0;
            while (i < utf8.len) {
                const seq_len = std.unicode.utf8ByteSequenceLength(utf8[i]) catch {
                    try out.append(allocator, 0xFFFD);
                    i += 1;
                    continue;
                };
                if (i + seq_len > utf8.len) {
                    try out.append(allocator, 0xFFFD);
                    break;
                }
                const cp = std.unicode.utf8Decode(utf8[i .. i + seq_len]) catch {
                    try out.append(allocator, 0xFFFD);
                    i += 1;
                    continue;
                };
                if (cp <= 0xFFFF) {
                    try out.append(allocator, @intCast(cp));
                } else {
                    const adj = cp - 0x10000;
                    const hi: u16 = @intCast(0xD800 + (adj >> 10));
                    const lo: u16 = @intCast(0xDC00 + (adj & 0x3FF));
                    try out.append(allocator, hi);
                    try out.append(allocator, lo);
                }
                i += seq_len;
            }
            return out.toOwnedSlice(allocator);
        },
    }
}

test "JNI UTF-16 round-trip preserves 4-byte emojis, ZWJ sequences, and embedded NULs" {
    const allocator = std.testing.allocator;
    const sample = "Hello \x00 🔥🚀👨‍👩‍👧‍👦 café 日本語";
    const u16_units = try utf8ToUtf16Alloc(allocator, sample);
    defer allocator.free(u16_units);

    // Surrogate pairs expand 4-byte emojis into 2 jchar code units; embedded NUL stays 0x0000.
    try std.testing.expect(std.mem.indexOfScalar(jchar, u16_units, 0x0000) != null);
    try std.testing.expect(std.mem.indexOfScalar(jchar, u16_units, 0xD83D) != null); // high surrogate of 🔥/🚀

    const roundtripped = try utf16ToUtf8Alloc(allocator, u16_units);
    defer allocator.free(roundtripped);
    try std.testing.expectEqualStrings(sample, roundtripped);

    // Lone surrogate & invalid UTF-8 fall back cleanly to U+FFFD without crashing.
    const lone = [_]jchar{ 'A', 0xD800, 'B' };
    const decoded_lone = try utf16ToUtf8Alloc(allocator, &lone);
    defer allocator.free(decoded_lone);
    try std.testing.expectEqualStrings("A\u{FFFD}B", decoded_lone);

    const bad_utf8 = "ok\xFF\xFEend";
    const encoded_bad = try utf8ToUtf16Alloc(allocator, bad_utf8);
    defer allocator.free(encoded_bad);
    const decoded_bad = try utf16ToUtf8Alloc(allocator, encoded_bad);
    defer allocator.free(decoded_bad);
    try std.testing.expectEqualStrings("ok\u{FFFD}\u{FFFD}end", decoded_bad);
}
