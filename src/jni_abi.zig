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
    _pad64_166: [103]?*anyopaque, // 64..166 (Nonvirtual, Fields, Static methods, String UTF16)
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
