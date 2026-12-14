//! JNI Bindings for Kotlin / JVM / Android (`dev.fyre.bridge.NativeCraneMock`)
//!
//! Conditionally compiled and exported when `-Djni=true` (`build_options.enable_jni`).
//! Uses pure-Zig binary-compatible JNI vtables (`jni_abi.zig`) with ZERO JDK/NDK headers.
//!
//! ============================================================================
//! Exact Kotlin `NativeCraneMock` Binding Signatures (1-to-1)
//! ============================================================================
//!
//! ```kotlin
//! package dev.fyre.bridge
//!
//! fun interface NativeEventCallback {
//!     fun onEvent(kind: Int, tabId: Long, payload: ByteArray)
//! }
//! fun interface NativeDynamicRouteCallback {
//!     fun handle(url: String, acceptHeader: String, parsedProfileWire: ByteArray): ByteArray?
//! }
//! fun interface NativeSupportsProbeCallback {
//!     fun probe(modifierStatement: String): Boolean
//! }
//! fun interface NativeInputHookCallback {
//!     fun onInput(tabId: Long, inputEventWire: ByteArray)
//! }
//! fun interface NativeDialogHookCallback {
//!     fun onDialog(requestId: Long, dialogResponseWire: ByteArray)
//! }
//! fun interface NativeProfileHookCallback {
//!     fun onProfile(profileWire: ByteArray)
//! }
//! fun interface NativeCapabilityHookCallback {
//!     fun invoke(capabilityId: String, method: String, payloadJson: ByteArray): ByteArray?
//! }
//! fun interface NativeFunctionHookCallback {
//!     fun invoke(tabId: Long, nodeId: Long, functionName: String, argumentJson: ByteArray): ByteArray?
//! }
//!
//! object NativeCraneMock {
//!     // Stateless helpers
//!     @JvmStatic external fun nativeVersion(): String
//!     // Returns envelope: u32 status (0=OK, 4=PARSE_FAILED, 1=INVALID_ARG, 3=OOM)
//!     //                   + u64 nextNodeId + u32 payloadLen + payloadBytes
//!     @JvmStatic external fun nativeVmlParse(vmlBytes: ByteArray, startNodeId: Long, extractEnvelope: Boolean): ByteArray?
//!     // Returns envelope: u32 status + u64 nextNodeId + u32 errLine + u32 errCol + u32 payloadLen + payloadBytes
//!     @JvmStatic external fun nativeVmlParseEx(vmlBytes: ByteArray, startNodeId: Long, extractEnvelope: Boolean): ByteArray?
//!     @JvmStatic external fun nativeVmlSerialize(nodeWireBytes: ByteArray): ByteArray?
//!     @JvmStatic external fun nativeVssStripComments(cssBytes: ByteArray): ByteArray?
//!     @JvmStatic external fun nativeVssResolveUrl(rawUrl: String, baseUrl: String?): String?
//!     @JvmStatic external fun nativeVssResolveUrlEx(rawUrl: String, baseUrl: String?, allowDataScheme: Boolean): String?
//!     @JvmStatic external fun nativeVssParse(cssBytes: ByteArray, baseUrl: String?): ByteArray?
//!     @JvmStatic external fun nativeVssParseInlineStyle(styleBytes: ByteArray): ByteArray?
//!     @JvmStatic external fun nativeVssResolve(reqWireBytes: ByteArray, probeObj: NativeSupportsProbeCallback?): ByteArray?
//!     @JvmStatic external fun nativeAcceptParse(header: String, dialectFilter: String?): ByteArray?
//!     // Returns envelope: f64 quality (8B LE) + u32 profileWireLen + profileWireBytes (or null)
//!     @JvmStatic external fun nativeAcceptParseDetailed(header: String, dialectFilter: String?): ByteArray?
//!     @JvmStatic external fun nativeAcceptFormat(profileWireBytes: ByteArray): String?
//!     @JvmStatic external fun nativeWireToJson(kind: Int, wireBytes: ByteArray): String?
//!
//!     // GeometrySnapshot
//!     @JvmStatic external fun nativeGeometryCreate(): Long
//!     @JvmStatic external fun nativeGeometryDestroy(handle: Long)
//!     @JvmStatic external fun nativeGeometryReset(handle: Long)
//!     @JvmStatic external fun nativeGeometryUpdateNode(
//!         handle: Long, nodeId: Long,
//!         x: Double, y: Double, width: Double, height: Double,
//!         isRendered: Boolean, zOrder: Long,
//!         hasScroll: Boolean,
//!         offsetX: Double, offsetY: Double, contentWidth: Double, contentHeight: Double,
//!         viewportWidth: Double, viewportHeight: Double,
//!         renderedText: String?
//!     )
//!     @JvmStatic external fun nativeGeometryUpdateScroll(
//!         handle: Long, nodeId: Long,
//!         offsetX: Double, offsetY: Double, contentWidth: Double, contentHeight: Double,
//!         viewportWidth: Double, viewportHeight: Double
//!     )
//!     @JvmStatic external fun nativeGeometryRemoveNode(handle: Long, nodeId: Long)
//!     @JvmStatic external fun nativeGeometryUpdateViewport(
//!         handle: Long, width: Double, height: Double, scaleFactor: Double, refreshRateHz: Double
//!     )
//!     // Returns 32 bytes: 4 x little-endian IEEE-754 f64 (width, height, scaleFactor, refreshRateHz)
//!     @JvmStatic external fun nativeGeometryGetViewport(handle: Long): ByteArray?
//!     // Returns hit nodeId, or 0L on miss
//!     @JvmStatic external fun nativeGeometryHitTest(handle: Long, x: Double, y: Double): Long
//!     // Returns 32 bytes (x, y, width, height) or null if unknown
//!     @JvmStatic external fun nativeGeometryGetLayoutBox(handle: Long, nodeId: Long): ByteArray?
//!     @JvmStatic external fun nativeGeometryIsRendered(handle: Long, nodeId: Long): Boolean
//!     // Returns 48 bytes (offsetX, offsetY, contentW, contentH, viewportW, viewportH) or null
//!     @JvmStatic external fun nativeGeometryGetScroll(handle: Long, nodeId: Long): ByteArray?
//!     @JvmStatic external fun nativeGeometryGetRenderedText(handle: Long, nodeId: Long): String?
//!     @JvmStatic external fun nativeGeometryTrackedCount(handle: Long): Long
//!
//!     // MockHost (mode: 0 = LocalVML, 1 = Programmatic)
//!     @JvmStatic external fun nativeHostCreate(mode: Int, dialect: String?, callbackObj: NativeEventCallback?): Long
//!     @JvmStatic external fun nativeHostDestroy(handle: Long)
//!     @JvmStatic external fun nativeHostSetDelegate(handle: Long, callbackObj: NativeEventCallback?)
//!     @JvmStatic external fun nativeHostStart(handle: Long): Int
//!     @JvmStatic external fun nativeHostShutdown(handle: Long)
//!     @JvmStatic external fun nativeHostRegisterRoute(handle: Long, pathOrUrl: String, vmlBytes: ByteArray, offlineCached: Boolean): Int
//!     @JvmStatic external fun nativeHostRegisterDynamicRoute(handle: Long, pathOrUrl: String, routeCallbackObj: NativeDynamicRouteCallback, offlineCached: Boolean): Int
//!     @JvmStatic external fun nativeHostRegisterFailingRoute(handle: Long, pathOrUrl: String, hasStatusCode: Boolean, statusCode: Int, message: String, isOffline: Boolean): Int
//!     @JvmStatic external fun nativeHostRegisterStylesheet(handle: Long, pathOrUrl: String, contentType: String?, bodyBytes: ByteArray, offlineCached: Boolean): Int
//!     @JvmStatic external fun nativeHostRegisterFailingStylesheet(handle: Long, pathOrUrl: String, statusCode: Int, message: String): Int
//!     @JvmStatic external fun nativeHostUnregisterStylesheet(handle: Long, pathOrUrl: String)
//!     @JvmStatic external fun nativeHostSetInputHook(handle: Long, hookObj: NativeInputHookCallback?)
//!     @JvmStatic external fun nativeHostSetDialogHook(handle: Long, hookObj: NativeDialogHookCallback?)
//!     @JvmStatic external fun nativeHostSetProfileHook(handle: Long, hookObj: NativeProfileHookCallback?)
//!     @JvmStatic external fun nativeHostSetCapabilityHook(handle: Long, hookObj: NativeCapabilityHookCallback?)
//!     @JvmStatic external fun nativeHostInvokeCapability(handle: Long, capabilityId: String, method: String, payloadJson: ByteArray?): ByteArray?
//!     @JvmStatic external fun nativeHostSetNativeFunctionHook(handle: Long, hookObj: NativeFunctionHookCallback?)
//!     @JvmStatic external fun nativeHostInvokeNativeFunction(handle: Long, tabId: Long, nodeId: Long, functionName: String, argumentJson: ByteArray?): ByteArray?
//!     @JvmStatic external fun nativeHostRegisterDialectManifest(handle: Long, manifestWire: ByteArray): Int
//!     @JvmStatic external fun nativeHostStartDevtools(handle: Long, optionsWire: ByteArray): ByteArray?
//!     @JvmStatic external fun nativeHostStopDevtools(handle: Long)
//!     @JvmStatic external fun nativeHostCreateTab(handle: Long, initialUrl: String?): Long
//!     @JvmStatic external fun nativeHostCloseTab(handle: Long, tabId: Long)
//!     @JvmStatic external fun nativeHostNavigate(handle: Long, tabId: Long, url: String)
//!     @JvmStatic external fun nativeHostReload(handle: Long, tabId: Long)
//!     @JvmStatic external fun nativeHostGoHistory(handle: Long, tabId: Long, delta: Long)
//!     @JvmStatic external fun nativeHostRequestResync(handle: Long, tabId: Long)
//!     @JvmStatic external fun nativeHostDispatchInput(handle: Long, tabId: Long, inputWire: ByteArray)
//!     @JvmStatic external fun nativeHostRespondDialog(handle: Long, requestId: Long, responseWire: ByteArray)
//!     @JvmStatic external fun nativeHostLoadVml(handle: Long, tabId: Long, url: String?, vmlBytes: ByteArray): ByteArray?
//!     @JvmStatic external fun nativeHostLoadVmlEx(handle: Long, tabId: Long, url: String?, vmlBytes: ByteArray, presentationHint: Int): ByteArray?
//!     @JvmStatic external fun nativeHostAllocateNodeIds(handle: Long, tabId: Long, count: Long): Long
//!     @JvmStatic external fun nativeHostEmitOps(handle: Long, tabId: Long, opsWire: ByteArray, hasExplicitSequence: Boolean, explicitSequence: Long): ByteArray?
//!     @JvmStatic external fun nativeHostEmitCommit(handle: Long, commitWire: ByteArray)
//!     @JvmStatic external fun nativeHostEmitNavigation(handle: Long, navWire: ByteArray)
//!     @JvmStatic external fun nativeHostEmitNavigationFailure(handle: Long, tabId: Long, failureWire: ByteArray)
//!     @JvmStatic external fun nativeHostEmitDialog(handle: Long, dialogWire: ByteArray)
//!     @JvmStatic external fun nativeHostEmitConsole(handle: Long, level: Int, message: String)
//!     @JvmStatic external fun nativeHostEmitFontFace(handle: Long, fontFaceWire: ByteArray)
//!     @JvmStatic external fun nativeHostSimulateConnectionState(handle: Long, tabId: Long, stateWire: ByteArray)
//!     @JvmStatic external fun nativeHostSetClientProfile(handle: Long, profileWire: ByteArray)
//!     @JvmStatic external fun nativeHostSetDialectCapabilities(handle: Long, capsWire: ByteArray, probeObj: NativeSupportsProbeCallback?)
//!     @JvmStatic external fun nativeHostSetSimulatedOffline(handle: Long, offline: Boolean)
//!     @JvmStatic external fun nativeHostIsSimulatedOffline(handle: Long): Boolean
//!     @JvmStatic external fun nativeHostSetNetworkReachability(handle: Long, reachabilityWire: ByteArray)
//!     @JvmStatic external fun nativeHostSetVisibility(handle: Long, tabId: Long, visible: Boolean)
//!     @JvmStatic external fun nativeHostSetViewport(handle: Long, tabId: Long, width: Double, height: Double, scaleFactor: Double, refreshRateHz: Double)
//!     @JvmStatic external fun nativeHostSetCssEnv(handle: Long, tabId: Long, cssEnvWire: ByteArray)
//!     @JvmStatic external fun nativeHostSetPreferences(handle: Long, prefsWire: ByteArray)
//!     @JvmStatic external fun nativeHostNotifyLayoutUpdated(handle: Long, tabId: Long)
//!     @JvmStatic external fun nativeHostNotifyMemoryPressure(handle: Long, level: Int)
//!     @JvmStatic external fun nativeHostFlushStorage(handle: Long)
//!     @JvmStatic external fun nativeHostRegisterCapabilityId(handle: Long, capabilityId: String)
//!     @JvmStatic external fun nativeHostUnregisterCapabilityId(handle: Long, capabilityId: String)
//!     @JvmStatic external fun nativeHostQuery(handle: Long, queryKind: Int, tabId: Long): ByteArray?
//! }
//! ```

const std = @import("std");
const Allocator = std.mem.Allocator;
const jni = @import("jni_abi.zig");
const lock = @import("lock.zig");
const types = @import("types.zig");
const wire = @import("wire.zig");
const profile_mod = @import("profile.zig");
const vml_parser = @import("vml_parser.zig");
const vml_serializer = @import("vml_serializer.zig");
const geometry = @import("geometry.zig");
const vss_parser = @import("vss_parser.zig");
const vss_engine = @import("vss_engine.zig");
const mock_host = @import("mock_host.zig");
const capi = @import("capi.zig");

const alloc = lock.global_allocator;

// ============================================================================
// JNI Conversion & Thread-Attachment Helpers
// ============================================================================

const AttachedEnv = struct {
    jvm: *jni.JavaVM,
    env: *jni.JNIEnv,
    did_attach: bool,

    fn acquire(jvm: *jni.JavaVM) ?AttachedEnv {
        var raw_env: ?*anyopaque = null;
        const rc = jvm.*.GetEnv(jvm, &raw_env, jni.JNI_VERSION_1_6);
        if (rc == jni.JNI_OK and raw_env != null) {
            return .{
                .jvm = jvm,
                .env = @ptrCast(@alignCast(raw_env.?)),
                .did_attach = false,
            };
        }
        if (rc == jni.JNI_EDETACHED) {
            const attach_rc = jvm.*.AttachCurrentThread(jvm, &raw_env, null);
            if (attach_rc == jni.JNI_OK and raw_env != null) {
                return .{
                    .jvm = jvm,
                    .env = @ptrCast(@alignCast(raw_env.?)),
                    .did_attach = true,
                };
            }
        }
        return null;
    }

    fn release(self: AttachedEnv) void {
        if (self.did_attach) {
            _ = self.jvm.*.DetachCurrentThread(self.jvm);
        }
    }
};

fn clearIfException(env: *jni.JNIEnv) bool {
    if (env.*.ExceptionCheck(env) != jni.JNI_FALSE) {
        env.*.ExceptionClear(env);
        return true;
    }
    return false;
}

fn jlongToU64(v: jni.jlong) u64 {
    return @bitCast(v);
}

fn u64ToJlong(v: u64) jni.jlong {
    return @bitCast(v);
}

fn ptrToHandle(ptr: anytype) jni.jlong {
    if (@typeInfo(@TypeOf(ptr)) == .optional) {
        const p = ptr orelse return 0;
        return @bitCast(@as(u64, @intFromPtr(p)));
    }
    return @bitCast(@as(u64, @intFromPtr(ptr)));
}

fn handleToPtr(comptime T: type, handle: jni.jlong) ?*T {
    if (handle == 0) return null;
    const raw: u64 = @bitCast(handle);
    if (raw == 0) return null;
    return @ptrFromInt(@as(usize, @truncate(raw)));
}

fn readJByteArrayOwned(env: *jni.JNIEnv, arr: jni.jbyteArray) Allocator.Error!?[]u8 {
    if (arr == null) return null;
    const len_i = env.*.GetArrayLength(env, arr);
    if (clearIfException(env) or len_i < 0) return null;
    if (len_i == 0) return "";
    const len: usize = @intCast(len_i);
    const buf = try alloc.alloc(u8, len);
    env.*.GetByteArrayRegion(env, arr, 0, len_i, @ptrCast(buf.ptr));
    if (clearIfException(env)) {
        alloc.free(buf);
        return null;
    }
    return buf;
}

fn freeOwnedBytes(bytes: []u8) void {
    if (bytes.len > 0) alloc.free(bytes);
}

fn newJByteArray(env: *jni.JNIEnv, data: []const u8) jni.jbyteArray {
    const len_i: jni.jsize = std.math.cast(jni.jsize, data.len) orelse return null;
    const arr = env.*.NewByteArray(env, len_i) orelse {
        _ = clearIfException(env);
        return null;
    };
    if (data.len > 0) {
        env.*.SetByteArrayRegion(env, arr, 0, len_i, @ptrCast(data.ptr));
        if (clearIfException(env)) {
            env.*.DeleteLocalRef(env, arr);
            return null;
        }
    }
    return arr;
}

fn readJStringOwned(env: *jni.JNIEnv, jstr: jni.jstring) Allocator.Error!?[]u8 {
    if (jstr == null) return null;
    const len_i = env.*.GetStringLength(env, jstr);
    if (clearIfException(env) or len_i < 0) return null;
    if (len_i == 0) return "";
    const chars = env.*.GetStringChars(env, jstr, null) orelse {
        _ = clearIfException(env);
        return null;
    };
    defer env.*.ReleaseStringChars(env, jstr, chars);
    const len: usize = @intCast(len_i);
    return try jni.utf16ToUtf8Alloc(alloc, chars[0..len]);
}

fn newJString(env: *jni.JNIEnv, s: []const u8) jni.jstring {
    if (s.len == 0) {
        const empty = [_]jni.jchar{0};
        const res = env.*.NewString(env, &empty, 0);
        if (clearIfException(env)) return null;
        return res;
    }
    const u16_buf = jni.utf8ToUtf16Alloc(alloc, s) catch return null;
    defer alloc.free(u16_buf);
    const len_i: jni.jsize = std.math.cast(jni.jsize, u16_buf.len) orelse return null;
    const res = env.*.NewString(env, u16_buf.ptr, len_i);
    if (clearIfException(env)) return null;
    return res;
}

// ============================================================================
// JNI Global-Ref Callback Contexts
// ============================================================================

const JniCallbackCtx = struct {
    jvm: *jni.JavaVM,
    global_ref: jni.jobject,
    method_id: jni.jmethodID,

    fn create(
        env: *jni.JNIEnv,
        obj: jni.jobject,
        method_name: [*:0]const u8,
        method_sig: [*:0]const u8,
    ) ?*JniCallbackCtx {
        if (obj == null) return null;
        var jvm_opt: ?*jni.JavaVM = null;
        if (env.*.GetJavaVM(env, &jvm_opt) != jni.JNI_OK or jvm_opt == null) return null;

        const cls = env.*.GetObjectClass(env, obj) orelse {
            _ = clearIfException(env);
            return null;
        };
        defer env.*.DeleteLocalRef(env, cls);

        const mid = env.*.GetMethodID(env, cls, method_name, method_sig) orelse {
            _ = clearIfException(env);
            return null;
        };

        const gref = env.*.NewGlobalRef(env, obj) orelse {
            _ = clearIfException(env);
            return null;
        };

        const ctx = alloc.create(JniCallbackCtx) catch {
            env.*.DeleteGlobalRef(env, gref);
            return null;
        };
        ctx.* = .{
            .jvm = jvm_opt.?,
            .global_ref = gref,
            .method_id = mid,
        };
        return ctx;
    }

    fn destroy(raw_ctx: ?*anyopaque) callconv(.c) void {
        const ctx: *JniCallbackCtx = @ptrCast(@alignCast(raw_ctx orelse return));
        if (AttachedEnv.acquire(ctx.jvm)) |att| {
            defer att.release();
            att.env.*.DeleteGlobalRef(att.env, ctx.global_ref);
            _ = clearIfException(att.env);
        }
        alloc.destroy(ctx);
    }
};

fn jniEventBridge(raw_ctx: ?*anyopaque, kind: mock_host.EventKind, tab_id: types.TabID, payload: []const u8) void {
    const ctx: *JniCallbackCtx = @ptrCast(@alignCast(raw_ctx orelse return));
    const att = AttachedEnv.acquire(ctx.jvm) orelse return;
    defer att.release();

    const j_payload = newJByteArray(att.env, payload) orelse return;
    defer att.env.*.DeleteLocalRef(att.env, j_payload);

    var args = [_]jni.jvalue{
        .{ .i = @intCast(@intFromEnum(kind)) },
        .{ .j = u64ToJlong(tab_id) },
        .{ .l = j_payload },
    };
    att.env.*.CallVoidMethodA(att.env, ctx.global_ref, ctx.method_id, &args);
    _ = clearIfException(att.env);
}

fn jniDynamicRouteBridge(
    raw_ctx: ?*anyopaque,
    allocator: Allocator,
    url: []const u8,
    accept_header: []const u8,
    parsed_profile_wire: []const u8,
) Allocator.Error!?[]u8 {
    const ctx: *JniCallbackCtx = @ptrCast(@alignCast(raw_ctx orelse return null));
    const att = AttachedEnv.acquire(ctx.jvm) orelse return null;
    defer att.release();

    const j_url = newJString(att.env, url) orelse return null;
    defer att.env.*.DeleteLocalRef(att.env, j_url);
    const j_accept = newJString(att.env, accept_header) orelse return null;
    defer att.env.*.DeleteLocalRef(att.env, j_accept);
    const j_prof = newJByteArray(att.env, parsed_profile_wire) orelse return null;
    defer att.env.*.DeleteLocalRef(att.env, j_prof);

    var args = [_]jni.jvalue{
        .{ .l = j_url },
        .{ .l = j_accept },
        .{ .l = j_prof },
    };
    const ret_obj = att.env.*.CallObjectMethodA(att.env, ctx.global_ref, ctx.method_id, &args);
    if (clearIfException(att.env) or ret_obj == null) return null;
    defer att.env.*.DeleteLocalRef(att.env, ret_obj);

    const len_i = att.env.*.GetArrayLength(att.env, ret_obj);
    if (clearIfException(att.env) or len_i <= 0) return null;
    const len: usize = @intCast(len_i);
    const buf = try allocator.alloc(u8, len);
    att.env.*.GetByteArrayRegion(att.env, ret_obj, 0, len_i, @ptrCast(buf.ptr));
    if (clearIfException(att.env)) {
        allocator.free(buf);
        return null;
    }
    return buf;
}

fn jniSupportsProbeBridge(raw_ctx: ?*anyopaque, stmt: []const u8) bool {
    const ctx: *JniCallbackCtx = @ptrCast(@alignCast(raw_ctx orelse return false));
    const att = AttachedEnv.acquire(ctx.jvm) orelse return false;
    defer att.release();

    const j_stmt = newJString(att.env, stmt) orelse return false;
    defer att.env.*.DeleteLocalRef(att.env, j_stmt);

    var args = [_]jni.jvalue{.{ .l = j_stmt }};
    const res = att.env.*.CallBooleanMethodA(att.env, ctx.global_ref, ctx.method_id, &args);
    if (clearIfException(att.env)) return false;
    return res != jni.JNI_FALSE;
}

const SyncProbeCtx = struct {
    env: *jni.JNIEnv,
    obj: jni.jobject,
    method_id: jni.jmethodID,

    fn probe(raw_ctx: ?*anyopaque, stmt: []const u8) bool {
        const self: *const SyncProbeCtx = @ptrCast(@alignCast(raw_ctx orelse return false));
        const j_stmt = newJString(self.env, stmt) orelse return false;
        defer self.env.*.DeleteLocalRef(self.env, j_stmt);
        var args = [_]jni.jvalue{.{ .l = j_stmt }};
        const res = self.env.*.CallBooleanMethodA(self.env, self.obj, self.method_id, &args);
        if (clearIfException(self.env)) return false;
        return res != jni.JNI_FALSE;
    }
};

fn jniInputHookBridge(raw_ctx: ?*anyopaque, tab_id: types.TabID, input_wire: []const u8) void {
    const ctx: *JniCallbackCtx = @ptrCast(@alignCast(raw_ctx orelse return));
    const att = AttachedEnv.acquire(ctx.jvm) orelse return;
    defer att.release();

    const j_wire = newJByteArray(att.env, input_wire) orelse return;
    defer att.env.*.DeleteLocalRef(att.env, j_wire);

    var args = [_]jni.jvalue{
        .{ .j = u64ToJlong(tab_id) },
        .{ .l = j_wire },
    };
    att.env.*.CallVoidMethodA(att.env, ctx.global_ref, ctx.method_id, &args);
    _ = clearIfException(att.env);
}

fn jniDialogHookBridge(raw_ctx: ?*anyopaque, request_id: u64, response_wire: []const u8) void {
    const ctx: *JniCallbackCtx = @ptrCast(@alignCast(raw_ctx orelse return));
    const att = AttachedEnv.acquire(ctx.jvm) orelse return;
    defer att.release();

    const j_wire = newJByteArray(att.env, response_wire) orelse return;
    defer att.env.*.DeleteLocalRef(att.env, j_wire);

    var args = [_]jni.jvalue{
        .{ .j = u64ToJlong(request_id) },
        .{ .l = j_wire },
    };
    att.env.*.CallVoidMethodA(att.env, ctx.global_ref, ctx.method_id, &args);
    _ = clearIfException(att.env);
}

fn jniProfileHookBridge(raw_ctx: ?*anyopaque, profile_wire: []const u8) void {
    const ctx: *JniCallbackCtx = @ptrCast(@alignCast(raw_ctx orelse return));
    const att = AttachedEnv.acquire(ctx.jvm) orelse return;
    defer att.release();

    const j_wire = newJByteArray(att.env, profile_wire) orelse return;
    defer att.env.*.DeleteLocalRef(att.env, j_wire);

    var args = [_]jni.jvalue{.{ .l = j_wire }};
    att.env.*.CallVoidMethodA(att.env, ctx.global_ref, ctx.method_id, &args);
    _ = clearIfException(att.env);
}

fn jniCapabilityHookBridge(
    raw_ctx: ?*anyopaque,
    allocator: Allocator,
    capability_id: []const u8,
    method: []const u8,
    payload_json: []const u8,
) Allocator.Error!?[]u8 {
    const ctx: *JniCallbackCtx = @ptrCast(@alignCast(raw_ctx orelse return null));
    const att = AttachedEnv.acquire(ctx.jvm) orelse return null;
    defer att.release();

    const j_cid = newJString(att.env, capability_id) orelse return null;
    defer att.env.*.DeleteLocalRef(att.env, j_cid);
    const j_method = newJString(att.env, method) orelse return null;
    defer att.env.*.DeleteLocalRef(att.env, j_method);
    const j_payload = newJByteArray(att.env, payload_json) orelse return null;
    defer att.env.*.DeleteLocalRef(att.env, j_payload);

    var args = [_]jni.jvalue{
        .{ .l = j_cid },
        .{ .l = j_method },
        .{ .l = j_payload },
    };
    const ret_obj = att.env.*.CallObjectMethodA(att.env, ctx.global_ref, ctx.method_id, &args);
    if (clearIfException(att.env) or ret_obj == null) return null;
    defer att.env.*.DeleteLocalRef(att.env, ret_obj);

    const len_i = att.env.*.GetArrayLength(att.env, ret_obj);
    if (clearIfException(att.env) or len_i <= 0) return null;
    const len: usize = @intCast(len_i);
    const buf = try allocator.alloc(u8, len);
    att.env.*.GetByteArrayRegion(att.env, ret_obj, 0, len_i, @ptrCast(buf.ptr));
    if (clearIfException(att.env)) {
        allocator.free(buf);
        return null;
    }
    return buf;
}

fn jniNativeFunctionHookBridge(
    raw_ctx: ?*anyopaque,
    allocator: Allocator,
    tab_id: types.TabID,
    node_id: types.NodeID,
    function_name: []const u8,
    argument_json: []const u8,
) Allocator.Error!?[]u8 {
    const ctx: *JniCallbackCtx = @ptrCast(@alignCast(raw_ctx orelse return null));
    const att = AttachedEnv.acquire(ctx.jvm) orelse return null;
    defer att.release();

    const j_fn = newJString(att.env, function_name) orelse return null;
    defer att.env.*.DeleteLocalRef(att.env, j_fn);
    const j_arg = newJByteArray(att.env, argument_json) orelse return null;
    defer att.env.*.DeleteLocalRef(att.env, j_arg);

    var args = [_]jni.jvalue{
        .{ .j = u64ToJlong(tab_id) },
        .{ .j = u64ToJlong(node_id) },
        .{ .l = j_fn },
        .{ .l = j_arg },
    };
    const ret_obj = att.env.*.CallObjectMethodA(att.env, ctx.global_ref, ctx.method_id, &args);
    if (clearIfException(att.env) or ret_obj == null) return null;
    defer att.env.*.DeleteLocalRef(att.env, ret_obj);

    const len_i = att.env.*.GetArrayLength(att.env, ret_obj);
    if (clearIfException(att.env) or len_i <= 0) return null;
    const len: usize = @intCast(len_i);
    const buf = try allocator.alloc(u8, len);
    att.env.*.GetByteArrayRegion(att.env, ret_obj, 0, len_i, @ptrCast(buf.ptr));
    if (clearIfException(att.env)) {
        allocator.free(buf);
        return null;
    }
    return buf;
}

// ============================================================================
// Stateless JNI Exports
// ============================================================================

pub export fn Java_dev_fyre_bridge_NativeCraneMock_nativeVersion(
    env: *jni.JNIEnv,
    _: jni.jclass,
) callconv(.c) jni.jstring {
    return newJString(env, capi.VERSION_STRING);
}

pub export fn Java_dev_fyre_bridge_NativeCraneMock_nativeVmlParse(
    env: *jni.JNIEnv,
    _: jni.jclass,
    vml_bytes: jni.jbyteArray,
    start_node_id: jni.jlong,
    extract_envelope: jni.jboolean,
) callconv(.c) jni.jbyteArray {
    const vml = (readJByteArrayOwned(env, vml_bytes) catch return null) orelse return null;
    defer freeOwnedBytes(vml);

    var next_id: types.NodeID = jlongToU64(start_node_id);
    var out_wire: capi.COwnedBytes = .{};
    var out_err: capi.COwnedBytes = .{};
    defer capi.crane_bytes_free(out_wire);
    defer capi.crane_bytes_free(out_err);

    const status = capi.crane_vml_parse(
        capi.CBytes.fromSlice(vml),
        &next_id,
        extract_envelope != jni.JNI_FALSE,
        &out_wire,
        &out_err,
    );

    var enc = wire.Encoder.init(alloc);
    defer enc.deinit();
    enc.writeU32(@intCast(@intFromEnum(status))) catch return null;
    enc.writeU64(next_id) catch return null;
    if (status == .ok) {
        const payload = if (out_wire.ptr) |p| p[0..out_wire.len] else "";
        enc.writeStr(payload) catch return null;
    } else {
        const err_msg = if (out_err.ptr) |p| p[0..out_err.len] else "";
        enc.writeStr(err_msg) catch return null;
    }
    return newJByteArray(env, enc.buf.items);
}

pub export fn Java_dev_fyre_bridge_NativeCraneMock_nativeVmlParseEx(
    env: *jni.JNIEnv,
    _: jni.jclass,
    vml_bytes: jni.jbyteArray,
    start_node_id: jni.jlong,
    extract_envelope: jni.jboolean,
) callconv(.c) jni.jbyteArray {
    const vml = (readJByteArrayOwned(env, vml_bytes) catch return null) orelse return null;
    defer freeOwnedBytes(vml);

    var next_id: types.NodeID = jlongToU64(start_node_id);
    var out_wire: capi.COwnedBytes = .{};
    var out_err: capi.COwnedBytes = .{};
    var err_line: u32 = 0;
    var err_col: u32 = 0;
    defer capi.crane_bytes_free(out_wire);
    defer capi.crane_bytes_free(out_err);

    const status = capi.crane_vml_parse_ex(
        capi.CBytes.fromSlice(vml),
        &next_id,
        extract_envelope != jni.JNI_FALSE,
        &out_wire,
        &out_err,
        &err_line,
        &err_col,
    );

    var enc = wire.Encoder.init(alloc);
    defer enc.deinit();
    enc.writeU32(@intCast(@intFromEnum(status))) catch return null;
    enc.writeU64(next_id) catch return null;
    enc.writeU32(err_line) catch return null;
    enc.writeU32(err_col) catch return null;
    if (status == .ok) {
        const payload = if (out_wire.ptr) |p| p[0..out_wire.len] else "";
        enc.writeBytes(payload) catch return null;
    } else {
        const err_msg = if (out_err.ptr) |p| p[0..out_err.len] else "";
        enc.writeStr(err_msg) catch return null;
    }
    return newJByteArray(env, enc.buf.items);
}

pub export fn Java_dev_fyre_bridge_NativeCraneMock_nativeVmlSerialize(
    env: *jni.JNIEnv,
    _: jni.jclass,
    node_wire_bytes: jni.jbyteArray,
) callconv(.c) jni.jbyteArray {
    const wire_in = (readJByteArrayOwned(env, node_wire_bytes) catch return null) orelse return null;
    defer freeOwnedBytes(wire_in);

    var out_vml: capi.COwnedBytes = .{};
    defer capi.crane_bytes_free(out_vml);
    if (capi.crane_vml_serialize(capi.CBytes.fromSlice(wire_in), &out_vml) != .ok) return null;
    const slice = if (out_vml.ptr) |p| p[0..out_vml.len] else "";
    return newJByteArray(env, slice);
}

pub export fn Java_dev_fyre_bridge_NativeCraneMock_nativeVssStripComments(
    env: *jni.JNIEnv,
    _: jni.jclass,
    css_bytes: jni.jbyteArray,
) callconv(.c) jni.jbyteArray {
    const css = (readJByteArrayOwned(env, css_bytes) catch return null) orelse return null;
    defer freeOwnedBytes(css);

    var out_clean: capi.COwnedBytes = .{};
    defer capi.crane_bytes_free(out_clean);
    if (capi.crane_vss_strip_comments(capi.CBytes.fromSlice(css), &out_clean) != .ok) return null;
    const slice = if (out_clean.ptr) |p| p[0..out_clean.len] else "";
    return newJByteArray(env, slice);
}

pub export fn Java_dev_fyre_bridge_NativeCraneMock_nativeVssResolveUrl(
    env: *jni.JNIEnv,
    _: jni.jclass,
    raw_url: jni.jstring,
    base_url: jni.jstring,
) callconv(.c) jni.jstring {
    const raw = (readJStringOwned(env, raw_url) catch return null) orelse return null;
    defer freeOwnedBytes(raw);
    const base_opt = readJStringOwned(env, base_url) catch return null;
    defer if (base_opt) |b| freeOwnedBytes(b);

    var out_resolved: capi.COwnedBytes = .{};
    defer capi.crane_bytes_free(out_resolved);
    const status = capi.crane_vss_resolve_url(
        capi.CBytes.fromSlice(raw),
        capi.CBytes.fromSlice(base_opt orelse ""),
        &out_resolved,
    );
    if (status != .ok) return null;
    const slice = if (out_resolved.ptr) |p| p[0..out_resolved.len] else "";
    return newJString(env, slice);
}

pub export fn Java_dev_fyre_bridge_NativeCraneMock_nativeVssResolveUrlEx(
    env: *jni.JNIEnv,
    _: jni.jclass,
    raw_url: jni.jstring,
    base_url: jni.jstring,
    allow_data_scheme: jni.jboolean,
) callconv(.c) jni.jstring {
    const raw = (readJStringOwned(env, raw_url) catch return null) orelse return null;
    defer freeOwnedBytes(raw);
    const base_opt = readJStringOwned(env, base_url) catch return null;
    defer if (base_opt) |b| freeOwnedBytes(b);

    var out_resolved: capi.COwnedBytes = .{};
    defer capi.crane_bytes_free(out_resolved);
    const status = capi.crane_vss_resolve_url_ex(
        capi.CBytes.fromSlice(raw),
        capi.CBytes.fromSlice(base_opt orelse ""),
        allow_data_scheme != jni.JNI_FALSE,
        &out_resolved,
    );
    if (status != .ok) return null;
    const slice = if (out_resolved.ptr) |p| p[0..out_resolved.len] else "";
    return newJString(env, slice);
}

pub export fn Java_dev_fyre_bridge_NativeCraneMock_nativeVssParse(
    env: *jni.JNIEnv,
    _: jni.jclass,
    css_bytes: jni.jbyteArray,
    base_url: jni.jstring,
) callconv(.c) jni.jbyteArray {
    const css = (readJByteArrayOwned(env, css_bytes) catch return null) orelse return null;
    defer freeOwnedBytes(css);
    const base_opt = readJStringOwned(env, base_url) catch return null;
    defer if (base_opt) |b| freeOwnedBytes(b);

    var out_wire: capi.COwnedBytes = .{};
    defer capi.crane_bytes_free(out_wire);
    const status = capi.crane_vss_parse(
        capi.CBytes.fromSlice(css),
        capi.CBytes.fromSlice(base_opt orelse ""),
        &out_wire,
    );
    if (status != .ok) return null;
    const slice = if (out_wire.ptr) |p| p[0..out_wire.len] else "";
    return newJByteArray(env, slice);
}

pub export fn Java_dev_fyre_bridge_NativeCraneMock_nativeVssParseInlineStyle(
    env: *jni.JNIEnv,
    _: jni.jclass,
    style_bytes: jni.jbyteArray,
) callconv(.c) jni.jbyteArray {
    const style = (readJByteArrayOwned(env, style_bytes) catch return null) orelse return null;
    defer freeOwnedBytes(style);

    var out_wire: capi.COwnedBytes = .{};
    defer capi.crane_bytes_free(out_wire);
    if (capi.crane_vss_parse_inline_style(capi.CBytes.fromSlice(style), &out_wire) != .ok) return null;
    const slice = if (out_wire.ptr) |p| p[0..out_wire.len] else "";
    return newJByteArray(env, slice);
}

pub export fn Java_dev_fyre_bridge_NativeCraneMock_nativeVssResolve(
    env: *jni.JNIEnv,
    _: jni.jclass,
    req_wire_bytes: jni.jbyteArray,
    probe_obj: jni.jobject,
) callconv(.c) jni.jbyteArray {
    const req_wire = (readJByteArrayOwned(env, req_wire_bytes) catch return null) orelse return null;
    defer freeOwnedBytes(req_wire);

    var req = vss_engine.decodeResolveRequest(alloc, req_wire) catch return null;
    defer req.deinit(alloc);

    var sync_probe: SyncProbeCtx = undefined;
    var probe_fn: ?vss_engine.ProbeFn = null;
    var probe_ctx: ?*anyopaque = null;
    if (probe_obj != null) {
        if (env.*.GetObjectClass(env, probe_obj)) |cls| {
            defer env.*.DeleteLocalRef(env, cls);
            if (env.*.GetMethodID(env, cls, "probe", "(Ljava/lang/String;)Z")) |mid| {
                sync_probe = .{ .env = env, .obj = probe_obj, .method_id = mid };
                probe_fn = SyncProbeCtx.probe;
                probe_ctx = @ptrCast(&sync_probe);
            } else {
                _ = clearIfException(env);
            }
        } else {
            _ = clearIfException(env);
        }
    }

    var res = vss_engine.resolveDocument(
        alloc,
        &req.root,
        req.stylesheets,
        &req.registry,
        req.inline_blocks,
        &req.env,
        &req.capabilities,
        probe_fn,
        probe_ctx,
    ) catch return null;
    defer res.deinit(alloc);

    const encoded = vss_engine.encodeResolveResult(alloc, &res) catch return null;
    defer alloc.free(encoded);
    return newJByteArray(env, encoded);
}

pub export fn Java_dev_fyre_bridge_NativeCraneMock_nativeAcceptParse(
    env: *jni.JNIEnv,
    _: jni.jclass,
    header: jni.jstring,
    dialect_filter: jni.jstring,
) callconv(.c) jni.jbyteArray {
    const hdr = (readJStringOwned(env, header) catch return null) orelse return null;
    defer freeOwnedBytes(hdr);
    const filter_opt = readJStringOwned(env, dialect_filter) catch return null;
    defer if (filter_opt) |f| freeOwnedBytes(f);

    var out_wire: capi.COwnedBytes = .{};
    defer capi.crane_bytes_free(out_wire);
    const status = capi.crane_accept_parse(
        capi.CBytes.fromSlice(hdr),
        capi.CBytes.fromSlice(filter_opt orelse ""),
        &out_wire,
    );
    if (status != .ok) return null;
    const slice = if (out_wire.ptr) |p| p[0..out_wire.len] else "";
    return newJByteArray(env, slice);
}

pub export fn Java_dev_fyre_bridge_NativeCraneMock_nativeAcceptParseDetailed(
    env: *jni.JNIEnv,
    _: jni.jclass,
    header: jni.jstring,
    dialect_filter: jni.jstring,
) callconv(.c) jni.jbyteArray {
    const hdr = (readJStringOwned(env, header) catch return null) orelse return null;
    defer freeOwnedBytes(hdr);
    const filter_opt = readJStringOwned(env, dialect_filter) catch return null;
    defer if (filter_opt) |f| freeOwnedBytes(f);

    var out_wire: capi.COwnedBytes = .{};
    var quality: f64 = 0.0;
    defer capi.crane_bytes_free(out_wire);
    const status = capi.crane_accept_parse_detailed(
        capi.CBytes.fromSlice(hdr),
        capi.CBytes.fromSlice(filter_opt orelse ""),
        &out_wire,
        &quality,
    );
    if (status != .ok) return null;
    var enc = wire.Encoder.init(alloc);
    defer enc.deinit();
    enc.writeF64(quality) catch return null;
    const slice = if (out_wire.ptr) |p| p[0..out_wire.len] else "";
    enc.writeBytes(slice) catch return null;
    return newJByteArray(env, enc.buf.items);
}

pub export fn Java_dev_fyre_bridge_NativeCraneMock_nativeAcceptFormat(
    env: *jni.JNIEnv,
    _: jni.jclass,
    profile_wire_bytes: jni.jbyteArray,
) callconv(.c) jni.jstring {
    const wire_in = (readJByteArrayOwned(env, profile_wire_bytes) catch return null) orelse return null;
    defer freeOwnedBytes(wire_in);

    var out_hdr: capi.COwnedBytes = .{};
    defer capi.crane_bytes_free(out_hdr);
    if (capi.crane_accept_format(capi.CBytes.fromSlice(wire_in), &out_hdr) != .ok) return null;
    const slice = if (out_hdr.ptr) |p| p[0..out_hdr.len] else "";
    return newJString(env, slice);
}

pub export fn Java_dev_fyre_bridge_NativeCraneMock_nativeWireToJson(
    env: *jni.JNIEnv,
    _: jni.jclass,
    kind: jni.jint,
    wire_bytes: jni.jbyteArray,
) callconv(.c) jni.jstring {
    if (kind < 0) return null;
    const wire_in = (readJByteArrayOwned(env, wire_bytes) catch return null) orelse return null;
    defer freeOwnedBytes(wire_in);

    var out_json: capi.COwnedBytes = .{};
    defer capi.crane_bytes_free(out_json);
    if (capi.crane_wire_to_json(@intCast(kind), capi.CBytes.fromSlice(wire_in), &out_json) != .ok) return null;
    const slice = if (out_json.ptr) |p| p[0..out_json.len] else "";
    return newJString(env, slice);
}

// ============================================================================
// GeometrySnapshot JNI Exports
// ============================================================================

pub export fn Java_dev_fyre_bridge_NativeCraneMock_nativeGeometryCreate(
    _: *jni.JNIEnv,
    _: jni.jclass,
) callconv(.c) jni.jlong {
    return ptrToHandle(capi.crane_geometry_create());
}

pub export fn Java_dev_fyre_bridge_NativeCraneMock_nativeGeometryDestroy(
    _: *jni.JNIEnv,
    _: jni.jclass,
    handle: jni.jlong,
) callconv(.c) void {
    capi.crane_geometry_destroy(handleToPtr(geometry.GeometrySnapshot, handle));
}

pub export fn Java_dev_fyre_bridge_NativeCraneMock_nativeGeometryReset(
    _: *jni.JNIEnv,
    _: jni.jclass,
    handle: jni.jlong,
) callconv(.c) void {
    capi.crane_geometry_reset(handleToPtr(geometry.GeometrySnapshot, handle));
}

pub export fn Java_dev_fyre_bridge_NativeCraneMock_nativeGeometryUpdateNode(
    env: *jni.JNIEnv,
    _: jni.jclass,
    handle: jni.jlong,
    node_id: jni.jlong,
    x: jni.jdouble,
    y: jni.jdouble,
    width: jni.jdouble,
    height: jni.jdouble,
    is_rendered: jni.jboolean,
    z_order: jni.jlong,
    has_scroll: jni.jboolean,
    offset_x: jni.jdouble,
    offset_y: jni.jdouble,
    content_width: jni.jdouble,
    content_height: jni.jdouble,
    viewport_width: jni.jdouble,
    viewport_height: jni.jdouble,
    rendered_text: jni.jstring,
) callconv(.c) void {
    const g = handleToPtr(geometry.GeometrySnapshot, handle) orelse return;
    const txt_opt = readJStringOwned(env, rendered_text) catch return;
    defer if (txt_opt) |t| freeOwnedBytes(t);

    capi.crane_geometry_update_node(
        g,
        jlongToU64(node_id),
        .{ .x = x, .y = y, .width = width, .height = height },
        is_rendered != jni.JNI_FALSE,
        z_order,
        has_scroll != jni.JNI_FALSE,
        .{
            .offset_x = offset_x,
            .offset_y = offset_y,
            .content_width = content_width,
            .content_height = content_height,
            .viewport_width = viewport_width,
            .viewport_height = viewport_height,
        },
        txt_opt != null,
        capi.CBytes.fromSlice(txt_opt orelse ""),
    );
}

pub export fn Java_dev_fyre_bridge_NativeCraneMock_nativeGeometryUpdateScroll(
    _: *jni.JNIEnv,
    _: jni.jclass,
    handle: jni.jlong,
    node_id: jni.jlong,
    offset_x: jni.jdouble,
    offset_y: jni.jdouble,
    content_width: jni.jdouble,
    content_height: jni.jdouble,
    viewport_width: jni.jdouble,
    viewport_height: jni.jdouble,
) callconv(.c) void {
    const g = handleToPtr(geometry.GeometrySnapshot, handle) orelse return;
    capi.crane_geometry_update_scroll(g, jlongToU64(node_id), .{
        .offset_x = offset_x,
        .offset_y = offset_y,
        .content_width = content_width,
        .content_height = content_height,
        .viewport_width = viewport_width,
        .viewport_height = viewport_height,
    });
}

pub export fn Java_dev_fyre_bridge_NativeCraneMock_nativeGeometryRemoveNode(
    _: *jni.JNIEnv,
    _: jni.jclass,
    handle: jni.jlong,
    node_id: jni.jlong,
) callconv(.c) void {
    const g = handleToPtr(geometry.GeometrySnapshot, handle) orelse return;
    capi.crane_geometry_remove_node(g, jlongToU64(node_id));
}

pub export fn Java_dev_fyre_bridge_NativeCraneMock_nativeGeometryUpdateViewport(
    _: *jni.JNIEnv,
    _: jni.jclass,
    handle: jni.jlong,
    width: jni.jdouble,
    height: jni.jdouble,
    scale_factor: jni.jdouble,
    refresh_rate_hz: jni.jdouble,
) callconv(.c) void {
    const g = handleToPtr(geometry.GeometrySnapshot, handle) orelse return;
    capi.crane_geometry_update_viewport(g, .{
        .width = width,
        .height = height,
        .scale_factor = scale_factor,
        .refresh_rate_hz = refresh_rate_hz,
    });
}

pub export fn Java_dev_fyre_bridge_NativeCraneMock_nativeGeometryGetViewport(
    env: *jni.JNIEnv,
    _: jni.jclass,
    handle: jni.jlong,
) callconv(.c) jni.jbyteArray {
    const g = handleToPtr(geometry.GeometrySnapshot, handle) orelse return null;
    const vp = capi.crane_geometry_get_viewport(g);
    var enc = wire.Encoder.init(alloc);
    defer enc.deinit();
    enc.writeF64(vp.width) catch return null;
    enc.writeF64(vp.height) catch return null;
    enc.writeF64(vp.scale_factor) catch return null;
    enc.writeF64(vp.refresh_rate_hz) catch return null;
    return newJByteArray(env, enc.buf.items);
}

pub export fn Java_dev_fyre_bridge_NativeCraneMock_nativeGeometryHitTest(
    _: *jni.JNIEnv,
    _: jni.jclass,
    handle: jni.jlong,
    x: jni.jdouble,
    y: jni.jdouble,
) callconv(.c) jni.jlong {
    const g = handleToPtr(geometry.GeometrySnapshot, handle) orelse return 0;
    var hit_id: types.NodeID = 0;
    if (capi.crane_geometry_hit_test(g, x, y, &hit_id)) {
        return u64ToJlong(hit_id);
    }
    return 0;
}

pub export fn Java_dev_fyre_bridge_NativeCraneMock_nativeGeometryGetLayoutBox(
    env: *jni.JNIEnv,
    _: jni.jclass,
    handle: jni.jlong,
    node_id: jni.jlong,
) callconv(.c) jni.jbyteArray {
    const g = handleToPtr(geometry.GeometrySnapshot, handle) orelse return null;
    var rect: types.Rect = .{};
    if (!capi.crane_geometry_get_layout_box(g, jlongToU64(node_id), &rect)) return null;
    var enc = wire.Encoder.init(alloc);
    defer enc.deinit();
    enc.writeF64(rect.x) catch return null;
    enc.writeF64(rect.y) catch return null;
    enc.writeF64(rect.width) catch return null;
    enc.writeF64(rect.height) catch return null;
    return newJByteArray(env, enc.buf.items);
}

pub export fn Java_dev_fyre_bridge_NativeCraneMock_nativeGeometryIsRendered(
    _: *jni.JNIEnv,
    _: jni.jclass,
    handle: jni.jlong,
    node_id: jni.jlong,
) callconv(.c) jni.jboolean {
    const g = handleToPtr(geometry.GeometrySnapshot, handle) orelse return jni.JNI_FALSE;
    return if (capi.crane_geometry_is_rendered(g, jlongToU64(node_id))) jni.JNI_TRUE else jni.JNI_FALSE;
}

pub export fn Java_dev_fyre_bridge_NativeCraneMock_nativeGeometryGetScroll(
    env: *jni.JNIEnv,
    _: jni.jclass,
    handle: jni.jlong,
    node_id: jni.jlong,
) callconv(.c) jni.jbyteArray {
    const g = handleToPtr(geometry.GeometrySnapshot, handle) orelse return null;
    var sc: types.ScrollMetrics = .{};
    if (!capi.crane_geometry_get_scroll(g, jlongToU64(node_id), &sc)) return null;
    var enc = wire.Encoder.init(alloc);
    defer enc.deinit();
    enc.writeF64(sc.offset_x) catch return null;
    enc.writeF64(sc.offset_y) catch return null;
    enc.writeF64(sc.content_width) catch return null;
    enc.writeF64(sc.content_height) catch return null;
    enc.writeF64(sc.viewport_width) catch return null;
    enc.writeF64(sc.viewport_height) catch return null;
    return newJByteArray(env, enc.buf.items);
}

pub export fn Java_dev_fyre_bridge_NativeCraneMock_nativeGeometryGetRenderedText(
    env: *jni.JNIEnv,
    _: jni.jclass,
    handle: jni.jlong,
    node_id: jni.jlong,
) callconv(.c) jni.jstring {
    const g = handleToPtr(geometry.GeometrySnapshot, handle) orelse return null;
    var out_text: capi.COwnedBytes = .{};
    defer capi.crane_bytes_free(out_text);
    if (!capi.crane_geometry_get_rendered_text(g, jlongToU64(node_id), &out_text)) return null;
    const slice = if (out_text.ptr) |p| p[0..out_text.len] else "";
    return newJString(env, slice);
}

pub export fn Java_dev_fyre_bridge_NativeCraneMock_nativeGeometryTrackedCount(
    _: *jni.JNIEnv,
    _: jni.jclass,
    handle: jni.jlong,
) callconv(.c) jni.jlong {
    const g = handleToPtr(geometry.GeometrySnapshot, handle) orelse return 0;
    return @intCast(capi.crane_geometry_tracked_count(g));
}

// ============================================================================
// MockHost JNI Exports
// ============================================================================

pub export fn Java_dev_fyre_bridge_NativeCraneMock_nativeHostCreate(
    env: *jni.JNIEnv,
    _: jni.jclass,
    mode_raw: jni.jint,
    dialect_str: jni.jstring,
    callback_obj: jni.jobject,
) callconv(.c) jni.jlong {
    if (mode_raw < 0) return 0;
    const mode = std.enums.fromInt(mock_host.HostMode, @as(u32, @intCast(mode_raw))) orelse return 0;
    const dialect_opt = readJStringOwned(env, dialect_str) catch return 0;
    defer if (dialect_opt) |d| freeOwnedBytes(d);

    var delegate: mock_host.EventCallback = .none;
    var cb_ctx: ?*JniCallbackCtx = null;
    if (callback_obj != null) {
        cb_ctx = JniCallbackCtx.create(env, callback_obj, "onEvent", "(IJ[B)V") orelse return 0;
        delegate = .{ .zig = .{
            .func = jniEventBridge,
            .ctx = @ptrCast(cb_ctx.?),
            .destroy_ctx = JniCallbackCtx.destroy,
        } };
    }

    const host = mock_host.MockHost.create(alloc, mode, dialect_opt orelse "jetpack", delegate) catch {
        if (cb_ctx) |c| JniCallbackCtx.destroy(@ptrCast(c));
        return 0;
    };
    return ptrToHandle(host);
}

pub export fn Java_dev_fyre_bridge_NativeCraneMock_nativeHostDestroy(
    _: *jni.JNIEnv,
    _: jni.jclass,
    handle: jni.jlong,
) callconv(.c) void {
    capi.crane_mock_host_destroy(handleToPtr(mock_host.MockHost, handle));
}

pub export fn Java_dev_fyre_bridge_NativeCraneMock_nativeHostSetDelegate(
    env: *jni.JNIEnv,
    _: jni.jclass,
    handle: jni.jlong,
    callback_obj: jni.jobject,
) callconv(.c) void {
    const h = handleToPtr(mock_host.MockHost, handle) orelse return;
    if (callback_obj == null) {
        h.setDelegate(.none) catch {};
        return;
    }
    const cb_ctx = JniCallbackCtx.create(env, callback_obj, "onEvent", "(IJ[B)V") orelse return;
    h.setDelegate(.{ .zig = .{
        .func = jniEventBridge,
        .ctx = @ptrCast(cb_ctx),
        .destroy_ctx = JniCallbackCtx.destroy,
    } }) catch {
        JniCallbackCtx.destroy(@ptrCast(cb_ctx));
    };
}

pub export fn Java_dev_fyre_bridge_NativeCraneMock_nativeHostStart(
    _: *jni.JNIEnv,
    _: jni.jclass,
    handle: jni.jlong,
) callconv(.c) jni.jint {
    return @intFromEnum(capi.crane_mock_host_start(handleToPtr(mock_host.MockHost, handle)));
}

pub export fn Java_dev_fyre_bridge_NativeCraneMock_nativeHostShutdown(
    _: *jni.JNIEnv,
    _: jni.jclass,
    handle: jni.jlong,
) callconv(.c) void {
    capi.crane_mock_host_shutdown(handleToPtr(mock_host.MockHost, handle));
}

pub export fn Java_dev_fyre_bridge_NativeCraneMock_nativeHostRegisterRoute(
    env: *jni.JNIEnv,
    _: jni.jclass,
    handle: jni.jlong,
    path_or_url: jni.jstring,
    vml_bytes: jni.jbyteArray,
    offline_cached: jni.jboolean,
) callconv(.c) jni.jint {
    const h = handleToPtr(mock_host.MockHost, handle) orelse return @intFromEnum(capi.Status.invalid_argument);
    const path = (readJStringOwned(env, path_or_url) catch return @intFromEnum(capi.Status.out_of_memory)) orelse return @intFromEnum(capi.Status.invalid_argument);
    defer freeOwnedBytes(path);
    const vml = (readJByteArrayOwned(env, vml_bytes) catch return @intFromEnum(capi.Status.out_of_memory)) orelse return @intFromEnum(capi.Status.invalid_argument);
    defer freeOwnedBytes(vml);

    return @intFromEnum(capi.crane_mock_host_register_route(
        h,
        capi.CBytes.fromSlice(path),
        capi.CBytes.fromSlice(vml),
        offline_cached != jni.JNI_FALSE,
    ));
}

pub export fn Java_dev_fyre_bridge_NativeCraneMock_nativeHostRegisterDynamicRoute(
    env: *jni.JNIEnv,
    _: jni.jclass,
    handle: jni.jlong,
    path_or_url: jni.jstring,
    route_callback_obj: jni.jobject,
    offline_cached: jni.jboolean,
) callconv(.c) jni.jint {
    const h = handleToPtr(mock_host.MockHost, handle) orelse return @intFromEnum(capi.Status.invalid_argument);
    const path = (readJStringOwned(env, path_or_url) catch return @intFromEnum(capi.Status.out_of_memory)) orelse return @intFromEnum(capi.Status.invalid_argument);
    defer freeOwnedBytes(path);

    const cb_ctx = JniCallbackCtx.create(
        env,
        route_callback_obj,
        "handle",
        "(Ljava/lang/String;Ljava/lang/String;[B)[B",
    ) orelse return @intFromEnum(capi.Status.invalid_argument);

    h.registerDynamicRoute(
        path,
        .{ .zig = .{
            .func = jniDynamicRouteBridge,
            .ctx = @ptrCast(cb_ctx),
            .destroy_ctx = JniCallbackCtx.destroy,
        } },
        offline_cached != jni.JNI_FALSE,
    ) catch |err| {
        return @intFromEnum(switch (err) {
            error.HostShutdown => capi.Status.shutdown,
            error.NoSuchTab => capi.Status.no_such_tab,
            error.InvalidArgument => capi.Status.invalid_argument,
            error.ParseFailed => capi.Status.parse_failed,
            error.NavigationFailed => capi.Status.navigation_failed,
            error.OutOfMemory => capi.Status.out_of_memory,
        });
    };
    return @intFromEnum(capi.Status.ok);
}

pub export fn Java_dev_fyre_bridge_NativeCraneMock_nativeHostRegisterFailingRoute(
    env: *jni.JNIEnv,
    _: jni.jclass,
    handle: jni.jlong,
    path_or_url: jni.jstring,
    has_status_code: jni.jboolean,
    status_code: jni.jint,
    message: jni.jstring,
    is_offline: jni.jboolean,
) callconv(.c) jni.jint {
    const h = handleToPtr(mock_host.MockHost, handle) orelse return @intFromEnum(capi.Status.invalid_argument);
    const path = (readJStringOwned(env, path_or_url) catch return @intFromEnum(capi.Status.out_of_memory)) orelse return @intFromEnum(capi.Status.invalid_argument);
    defer freeOwnedBytes(path);
    const msg_opt = readJStringOwned(env, message) catch return @intFromEnum(capi.Status.out_of_memory);
    defer if (msg_opt) |m| freeOwnedBytes(m);

    return @intFromEnum(capi.crane_mock_host_register_failing_route(
        h,
        capi.CBytes.fromSlice(path),
        has_status_code != jni.JNI_FALSE,
        status_code,
        capi.CBytes.fromSlice(msg_opt orelse ""),
        is_offline != jni.JNI_FALSE,
    ));
}

pub export fn Java_dev_fyre_bridge_NativeCraneMock_nativeHostRegisterStylesheet(
    env: *jni.JNIEnv,
    _: jni.jclass,
    handle: jni.jlong,
    path_or_url: jni.jstring,
    content_type: jni.jstring,
    body_bytes: jni.jbyteArray,
    offline_cached: jni.jboolean,
) callconv(.c) jni.jint {
    const h = handleToPtr(mock_host.MockHost, handle) orelse return @intFromEnum(capi.Status.invalid_argument);
    const path = (readJStringOwned(env, path_or_url) catch return @intFromEnum(capi.Status.out_of_memory)) orelse return @intFromEnum(capi.Status.invalid_argument);
    defer freeOwnedBytes(path);
    const ct_opt = readJStringOwned(env, content_type) catch return @intFromEnum(capi.Status.out_of_memory);
    defer if (ct_opt) |c| freeOwnedBytes(c);
    const body = (readJByteArrayOwned(env, body_bytes) catch return @intFromEnum(capi.Status.out_of_memory)) orelse return @intFromEnum(capi.Status.invalid_argument);
    defer freeOwnedBytes(body);

    return @intFromEnum(capi.crane_mock_host_register_stylesheet(
        h,
        capi.CBytes.fromSlice(path),
        capi.CBytes.fromSlice(ct_opt orelse ""),
        capi.CBytes.fromSlice(body),
        offline_cached != jni.JNI_FALSE,
    ));
}

pub export fn Java_dev_fyre_bridge_NativeCraneMock_nativeHostRegisterFailingStylesheet(
    env: *jni.JNIEnv,
    _: jni.jclass,
    handle: jni.jlong,
    path_or_url: jni.jstring,
    status_code: jni.jint,
    message: jni.jstring,
) callconv(.c) jni.jint {
    const h = handleToPtr(mock_host.MockHost, handle) orelse return @intFromEnum(capi.Status.invalid_argument);
    const path = (readJStringOwned(env, path_or_url) catch return @intFromEnum(capi.Status.out_of_memory)) orelse return @intFromEnum(capi.Status.invalid_argument);
    defer freeOwnedBytes(path);
    const msg_opt = readJStringOwned(env, message) catch return @intFromEnum(capi.Status.out_of_memory);
    defer if (msg_opt) |m| freeOwnedBytes(m);

    return @intFromEnum(capi.crane_mock_host_register_failing_stylesheet(
        h,
        capi.CBytes.fromSlice(path),
        status_code,
        capi.CBytes.fromSlice(msg_opt orelse ""),
    ));
}

pub export fn Java_dev_fyre_bridge_NativeCraneMock_nativeHostUnregisterStylesheet(
    env: *jni.JNIEnv,
    _: jni.jclass,
    handle: jni.jlong,
    path_or_url: jni.jstring,
) callconv(.c) void {
    const h = handleToPtr(mock_host.MockHost, handle) orelse return;
    const path = (readJStringOwned(env, path_or_url) catch return) orelse return;
    defer freeOwnedBytes(path);
    capi.crane_mock_host_unregister_stylesheet(h, capi.CBytes.fromSlice(path));
}

pub export fn Java_dev_fyre_bridge_NativeCraneMock_nativeHostSetInputHook(
    env: *jni.JNIEnv,
    _: jni.jclass,
    handle: jni.jlong,
    hook_obj: jni.jobject,
) callconv(.c) void {
    const h = handleToPtr(mock_host.MockHost, handle) orelse return;
    if (hook_obj == null) {
        h.setInputHook(.none) catch {};
        return;
    }
    const cb_ctx = JniCallbackCtx.create(env, hook_obj, "onInput", "(J[B)V") orelse return;
    h.setInputHook(.{ .zig = .{
        .func = jniInputHookBridge,
        .ctx = @ptrCast(cb_ctx),
        .destroy_ctx = JniCallbackCtx.destroy,
    } }) catch {
        JniCallbackCtx.destroy(@ptrCast(cb_ctx));
    };
}

pub export fn Java_dev_fyre_bridge_NativeCraneMock_nativeHostSetDialogHook(
    env: *jni.JNIEnv,
    _: jni.jclass,
    handle: jni.jlong,
    hook_obj: jni.jobject,
) callconv(.c) void {
    const h = handleToPtr(mock_host.MockHost, handle) orelse return;
    if (hook_obj == null) {
        h.setDialogHook(.none) catch {};
        return;
    }
    const cb_ctx = JniCallbackCtx.create(env, hook_obj, "onDialog", "(J[B)V") orelse return;
    h.setDialogHook(.{ .zig = .{
        .func = jniDialogHookBridge,
        .ctx = @ptrCast(cb_ctx),
        .destroy_ctx = JniCallbackCtx.destroy,
    } }) catch {
        JniCallbackCtx.destroy(@ptrCast(cb_ctx));
    };
}

pub export fn Java_dev_fyre_bridge_NativeCraneMock_nativeHostSetProfileHook(
    env: *jni.JNIEnv,
    _: jni.jclass,
    handle: jni.jlong,
    hook_obj: jni.jobject,
) callconv(.c) void {
    const h = handleToPtr(mock_host.MockHost, handle) orelse return;
    if (hook_obj == null) {
        h.setProfileHook(.none) catch {};
        return;
    }
    const cb_ctx = JniCallbackCtx.create(env, hook_obj, "onProfile", "([B)V") orelse return;
    h.setProfileHook(.{ .zig = .{
        .func = jniProfileHookBridge,
        .ctx = @ptrCast(cb_ctx),
        .destroy_ctx = JniCallbackCtx.destroy,
    } }) catch {
        JniCallbackCtx.destroy(@ptrCast(cb_ctx));
    };
}

pub export fn Java_dev_fyre_bridge_NativeCraneMock_nativeHostSetCapabilityHook(
    env: *jni.JNIEnv,
    _: jni.jclass,
    handle: jni.jlong,
    hook_obj: jni.jobject,
) callconv(.c) void {
    const h = handleToPtr(mock_host.MockHost, handle) orelse return;
    if (hook_obj == null) {
        h.setCapabilityHook(.none) catch {};
        return;
    }
    const cb_ctx = JniCallbackCtx.create(
        env,
        hook_obj,
        "invoke",
        "(Ljava/lang/String;Ljava/lang/String;[B)[B",
    ) orelse return;
    h.setCapabilityHook(.{ .zig = .{
        .func = jniCapabilityHookBridge,
        .ctx = @ptrCast(cb_ctx),
        .destroy_ctx = JniCallbackCtx.destroy,
    } }) catch {
        JniCallbackCtx.destroy(@ptrCast(cb_ctx));
    };
}

pub export fn Java_dev_fyre_bridge_NativeCraneMock_nativeHostInvokeCapability(
    env: *jni.JNIEnv,
    _: jni.jclass,
    handle: jni.jlong,
    capability_id: jni.jstring,
    method: jni.jstring,
    payload_json: jni.jbyteArray,
) callconv(.c) jni.jbyteArray {
    const h = handleToPtr(mock_host.MockHost, handle) orelse return null;
    const cid = (readJStringOwned(env, capability_id) catch return null) orelse return null;
    defer freeOwnedBytes(cid);
    const meth = (readJStringOwned(env, method) catch return null) orelse return null;
    defer freeOwnedBytes(meth);
    const payload_opt = readJByteArrayOwned(env, payload_json) catch return null;
    defer if (payload_opt) |p| freeOwnedBytes(p);

    var out_result: capi.COwnedBytes = .{};
    defer capi.crane_bytes_free(out_result);
    const status = capi.crane_mock_host_invoke_capability(
        h,
        capi.CBytes.fromSlice(cid),
        capi.CBytes.fromSlice(meth),
        capi.CBytes.fromSlice(payload_opt orelse ""),
        &out_result,
    );
    if (status != .ok) return null;
    const slice = if (out_result.ptr) |p| p[0..out_result.len] else "";
    return newJByteArray(env, slice);
}

pub export fn Java_dev_fyre_bridge_NativeCraneMock_nativeHostSetNativeFunctionHook(
    env: *jni.JNIEnv,
    _: jni.jclass,
    handle: jni.jlong,
    hook_obj: jni.jobject,
) callconv(.c) void {
    const h = handleToPtr(mock_host.MockHost, handle) orelse return;
    if (hook_obj == null) {
        h.setNativeFunctionHook(.none) catch {};
        return;
    }
    const cb_ctx = JniCallbackCtx.create(
        env,
        hook_obj,
        "invoke",
        "(JJLjava/lang/String;[B)[B",
    ) orelse return;
    h.setNativeFunctionHook(.{ .zig = .{
        .func = jniNativeFunctionHookBridge,
        .ctx = @ptrCast(cb_ctx),
        .destroy_ctx = JniCallbackCtx.destroy,
    } }) catch {
        JniCallbackCtx.destroy(@ptrCast(cb_ctx));
    };
}

pub export fn Java_dev_fyre_bridge_NativeCraneMock_nativeHostInvokeNativeFunction(
    env: *jni.JNIEnv,
    _: jni.jclass,
    handle: jni.jlong,
    tab_id: jni.jlong,
    node_id: jni.jlong,
    function_name: jni.jstring,
    argument_json: jni.jbyteArray,
) callconv(.c) jni.jbyteArray {
    const h = handleToPtr(mock_host.MockHost, handle) orelse return null;
    const fn_name = (readJStringOwned(env, function_name) catch return null) orelse return null;
    defer freeOwnedBytes(fn_name);
    const arg_opt = readJByteArrayOwned(env, argument_json) catch return null;
    defer if (arg_opt) |a| freeOwnedBytes(a);

    var out_result: capi.COwnedBytes = .{};
    defer capi.crane_bytes_free(out_result);
    const status = capi.crane_mock_host_invoke_native_function(
        h,
        jlongToU64(tab_id),
        jlongToU64(node_id),
        capi.CBytes.fromSlice(fn_name),
        capi.CBytes.fromSlice(arg_opt orelse ""),
        &out_result,
    );
    if (status != .ok) return null;
    const slice = if (out_result.ptr) |p| p[0..out_result.len] else "";
    return newJByteArray(env, slice);
}

pub export fn Java_dev_fyre_bridge_NativeCraneMock_nativeHostRegisterDialectManifest(
    env: *jni.JNIEnv,
    _: jni.jclass,
    handle: jni.jlong,
    manifest_wire: jni.jbyteArray,
) callconv(.c) jni.jint {
    const h = handleToPtr(mock_host.MockHost, handle) orelse return @intFromEnum(capi.Status.invalid_argument);
    const w = (readJByteArrayOwned(env, manifest_wire) catch return @intFromEnum(capi.Status.out_of_memory)) orelse return @intFromEnum(capi.Status.invalid_argument);
    defer freeOwnedBytes(w);
    return @intFromEnum(capi.crane_mock_host_register_dialect_manifest(h, capi.CBytes.fromSlice(w)));
}

pub export fn Java_dev_fyre_bridge_NativeCraneMock_nativeHostStartDevtools(
    env: *jni.JNIEnv,
    _: jni.jclass,
    handle: jni.jlong,
    options_wire: jni.jbyteArray,
) callconv(.c) jni.jbyteArray {
    const h = handleToPtr(mock_host.MockHost, handle) orelse return null;
    const w = (readJByteArrayOwned(env, options_wire) catch return null) orelse return null;
    defer freeOwnedBytes(w);

    var out_info: capi.COwnedBytes = .{};
    defer capi.crane_bytes_free(out_info);
    const status = capi.crane_mock_host_start_devtools(h, capi.CBytes.fromSlice(w), &out_info);
    if (status != .ok) return null;
    const slice = if (out_info.ptr) |p| p[0..out_info.len] else "";
    return newJByteArray(env, slice);
}

pub export fn Java_dev_fyre_bridge_NativeCraneMock_nativeHostStopDevtools(
    _: *jni.JNIEnv,
    _: jni.jclass,
    handle: jni.jlong,
) callconv(.c) void {
    capi.crane_mock_host_stop_devtools(handleToPtr(mock_host.MockHost, handle));
}

pub export fn Java_dev_fyre_bridge_NativeCraneMock_nativeHostCreateTab(
    env: *jni.JNIEnv,
    _: jni.jclass,
    handle: jni.jlong,
    initial_url: jni.jstring,
) callconv(.c) jni.jlong {
    const h = handleToPtr(mock_host.MockHost, handle) orelse return 0;
    const url_opt = readJStringOwned(env, initial_url) catch return 0;
    defer if (url_opt) |u| freeOwnedBytes(u);

    var tab_id: types.TabID = 0;
    if (capi.crane_mock_host_create_tab(h, capi.CBytes.fromSlice(url_opt orelse ""), &tab_id) != .ok) {
        return 0;
    }
    return u64ToJlong(tab_id);
}

pub export fn Java_dev_fyre_bridge_NativeCraneMock_nativeHostCloseTab(
    _: *jni.JNIEnv,
    _: jni.jclass,
    handle: jni.jlong,
    tab_id: jni.jlong,
) callconv(.c) void {
    capi.crane_mock_host_close_tab(handleToPtr(mock_host.MockHost, handle), jlongToU64(tab_id));
}

pub export fn Java_dev_fyre_bridge_NativeCraneMock_nativeHostNavigate(
    env: *jni.JNIEnv,
    _: jni.jclass,
    handle: jni.jlong,
    tab_id: jni.jlong,
    url: jni.jstring,
) callconv(.c) void {
    const h = handleToPtr(mock_host.MockHost, handle) orelse return;
    const u = (readJStringOwned(env, url) catch return) orelse return;
    defer freeOwnedBytes(u);
    capi.crane_mock_host_navigate(h, jlongToU64(tab_id), capi.CBytes.fromSlice(u));
}

pub export fn Java_dev_fyre_bridge_NativeCraneMock_nativeHostReload(
    _: *jni.JNIEnv,
    _: jni.jclass,
    handle: jni.jlong,
    tab_id: jni.jlong,
) callconv(.c) void {
    capi.crane_mock_host_reload(handleToPtr(mock_host.MockHost, handle), jlongToU64(tab_id));
}

pub export fn Java_dev_fyre_bridge_NativeCraneMock_nativeHostGoHistory(
    _: *jni.JNIEnv,
    _: jni.jclass,
    handle: jni.jlong,
    tab_id: jni.jlong,
    delta: jni.jlong,
) callconv(.c) void {
    capi.crane_mock_host_go_history(handleToPtr(mock_host.MockHost, handle), jlongToU64(tab_id), delta);
}

pub export fn Java_dev_fyre_bridge_NativeCraneMock_nativeHostRequestResync(
    _: *jni.JNIEnv,
    _: jni.jclass,
    handle: jni.jlong,
    tab_id: jni.jlong,
) callconv(.c) void {
    capi.crane_mock_host_request_resync(handleToPtr(mock_host.MockHost, handle), jlongToU64(tab_id));
}

pub export fn Java_dev_fyre_bridge_NativeCraneMock_nativeHostDispatchInput(
    env: *jni.JNIEnv,
    _: jni.jclass,
    handle: jni.jlong,
    tab_id: jni.jlong,
    input_wire: jni.jbyteArray,
) callconv(.c) void {
    const h = handleToPtr(mock_host.MockHost, handle) orelse return;
    const w = (readJByteArrayOwned(env, input_wire) catch return) orelse return;
    defer freeOwnedBytes(w);
    capi.crane_mock_host_dispatch_input(h, jlongToU64(tab_id), capi.CBytes.fromSlice(w));
}

pub export fn Java_dev_fyre_bridge_NativeCraneMock_nativeHostRespondDialog(
    env: *jni.JNIEnv,
    _: jni.jclass,
    handle: jni.jlong,
    request_id: jni.jlong,
    response_wire: jni.jbyteArray,
) callconv(.c) void {
    const h = handleToPtr(mock_host.MockHost, handle) orelse return;
    const w = (readJByteArrayOwned(env, response_wire) catch return) orelse return;
    defer freeOwnedBytes(w);
    capi.crane_mock_host_respond_dialog(h, jlongToU64(request_id), capi.CBytes.fromSlice(w));
}

pub export fn Java_dev_fyre_bridge_NativeCraneMock_nativeHostLoadVml(
    env: *jni.JNIEnv,
    _: jni.jclass,
    handle: jni.jlong,
    tab_id: jni.jlong,
    url: jni.jstring,
    vml_bytes: jni.jbyteArray,
) callconv(.c) jni.jbyteArray {
    const h = handleToPtr(mock_host.MockHost, handle) orelse return null;
    const url_opt = readJStringOwned(env, url) catch return null;
    defer if (url_opt) |u| freeOwnedBytes(u);
    const vml = (readJByteArrayOwned(env, vml_bytes) catch return null) orelse return null;
    defer freeOwnedBytes(vml);

    var out_commit: capi.COwnedBytes = .{};
    defer capi.crane_bytes_free(out_commit);
    const status = capi.crane_mock_host_load_vml(
        h,
        jlongToU64(tab_id),
        capi.CBytes.fromSlice(url_opt orelse ""),
        capi.CBytes.fromSlice(vml),
        &out_commit,
    );
    if (status != .ok) return null;
    const slice = if (out_commit.ptr) |p| p[0..out_commit.len] else "";
    return newJByteArray(env, slice);
}

pub export fn Java_dev_fyre_bridge_NativeCraneMock_nativeHostLoadVmlEx(
    env: *jni.JNIEnv,
    _: jni.jclass,
    handle: jni.jlong,
    tab_id: jni.jlong,
    url: jni.jstring,
    vml_bytes: jni.jbyteArray,
    presentation_hint: jni.jint,
) callconv(.c) jni.jbyteArray {
    const h = handleToPtr(mock_host.MockHost, handle) orelse return null;
    const hint_u8: u8 = std.math.cast(u8, presentation_hint) orelse return null;
    const url_opt = readJStringOwned(env, url) catch return null;
    defer if (url_opt) |u| freeOwnedBytes(u);
    const vml = (readJByteArrayOwned(env, vml_bytes) catch return null) orelse return null;
    defer freeOwnedBytes(vml);

    var out_commit: capi.COwnedBytes = .{};
    defer capi.crane_bytes_free(out_commit);
    const status = capi.crane_mock_host_load_vml_ex(
        h,
        jlongToU64(tab_id),
        capi.CBytes.fromSlice(url_opt orelse ""),
        capi.CBytes.fromSlice(vml),
        hint_u8,
        &out_commit,
    );
    if (status != .ok) return null;
    const slice = if (out_commit.ptr) |p| p[0..out_commit.len] else "";
    return newJByteArray(env, slice);
}

pub export fn Java_dev_fyre_bridge_NativeCraneMock_nativeHostAllocateNodeIds(
    _: *jni.JNIEnv,
    _: jni.jclass,
    handle: jni.jlong,
    tab_id: jni.jlong,
    count: jni.jlong,
) callconv(.c) jni.jlong {
    if (count <= 0) return 0;
    const h = handleToPtr(mock_host.MockHost, handle) orelse return 0;
    var base_id: types.NodeID = 0;
    const status = capi.crane_mock_host_allocate_node_ids(
        h,
        jlongToU64(tab_id),
        @intCast(count),
        &base_id,
    );
    if (status != .ok) return 0;
    return u64ToJlong(base_id);
}

pub export fn Java_dev_fyre_bridge_NativeCraneMock_nativeHostEmitOps(
    env: *jni.JNIEnv,
    _: jni.jclass,
    handle: jni.jlong,
    tab_id: jni.jlong,
    ops_wire: jni.jbyteArray,
    has_explicit_sequence: jni.jboolean,
    explicit_sequence: jni.jlong,
) callconv(.c) jni.jbyteArray {
    const h = handleToPtr(mock_host.MockHost, handle) orelse return null;
    const w = (readJByteArrayOwned(env, ops_wire) catch return null) orelse return null;
    defer freeOwnedBytes(w);

    var out_commit: capi.COwnedBytes = .{};
    defer capi.crane_bytes_free(out_commit);
    const status = capi.crane_mock_host_emit_ops(
        h,
        jlongToU64(tab_id),
        capi.CBytes.fromSlice(w),
        has_explicit_sequence != jni.JNI_FALSE,
        jlongToU64(explicit_sequence),
        &out_commit,
    );
    if (status != .ok) return null;
    const slice = if (out_commit.ptr) |p| p[0..out_commit.len] else "";
    return newJByteArray(env, slice);
}

pub export fn Java_dev_fyre_bridge_NativeCraneMock_nativeHostEmitCommit(
    env: *jni.JNIEnv,
    _: jni.jclass,
    handle: jni.jlong,
    commit_wire: jni.jbyteArray,
) callconv(.c) void {
    const h = handleToPtr(mock_host.MockHost, handle) orelse return;
    const w = (readJByteArrayOwned(env, commit_wire) catch return) orelse return;
    defer freeOwnedBytes(w);
    capi.crane_mock_host_emit_commit(h, capi.CBytes.fromSlice(w));
}

pub export fn Java_dev_fyre_bridge_NativeCraneMock_nativeHostEmitNavigation(
    env: *jni.JNIEnv,
    _: jni.jclass,
    handle: jni.jlong,
    nav_wire: jni.jbyteArray,
) callconv(.c) void {
    const h = handleToPtr(mock_host.MockHost, handle) orelse return;
    const w = (readJByteArrayOwned(env, nav_wire) catch return) orelse return;
    defer freeOwnedBytes(w);
    capi.crane_mock_host_emit_navigation(h, capi.CBytes.fromSlice(w));
}

pub export fn Java_dev_fyre_bridge_NativeCraneMock_nativeHostEmitNavigationFailure(
    env: *jni.JNIEnv,
    _: jni.jclass,
    handle: jni.jlong,
    tab_id: jni.jlong,
    failure_wire: jni.jbyteArray,
) callconv(.c) void {
    const h = handleToPtr(mock_host.MockHost, handle) orelse return;
    const w = (readJByteArrayOwned(env, failure_wire) catch return) orelse return;
    defer freeOwnedBytes(w);
    capi.crane_mock_host_emit_navigation_failure(h, jlongToU64(tab_id), capi.CBytes.fromSlice(w));
}

pub export fn Java_dev_fyre_bridge_NativeCraneMock_nativeHostEmitDialog(
    env: *jni.JNIEnv,
    _: jni.jclass,
    handle: jni.jlong,
    dialog_wire: jni.jbyteArray,
) callconv(.c) void {
    const h = handleToPtr(mock_host.MockHost, handle) orelse return;
    const w = (readJByteArrayOwned(env, dialog_wire) catch return) orelse return;
    defer freeOwnedBytes(w);
    capi.crane_mock_host_emit_dialog(h, capi.CBytes.fromSlice(w));
}

pub export fn Java_dev_fyre_bridge_NativeCraneMock_nativeHostEmitConsole(
    env: *jni.JNIEnv,
    _: jni.jclass,
    handle: jni.jlong,
    level: jni.jint,
    message: jni.jstring,
) callconv(.c) void {
    const h = handleToPtr(mock_host.MockHost, handle) orelse return;
    const msg_opt = readJStringOwned(env, message) catch return;
    defer if (msg_opt) |m| freeOwnedBytes(m);
    const lvl_u8: u8 = std.math.cast(u8, level) orelse 1;
    capi.crane_mock_host_emit_console(h, lvl_u8, capi.CBytes.fromSlice(msg_opt orelse ""));
}

pub export fn Java_dev_fyre_bridge_NativeCraneMock_nativeHostEmitFontFace(
    env: *jni.JNIEnv,
    _: jni.jclass,
    handle: jni.jlong,
    font_face_wire: jni.jbyteArray,
) callconv(.c) void {
    const h = handleToPtr(mock_host.MockHost, handle) orelse return;
    const w = (readJByteArrayOwned(env, font_face_wire) catch return) orelse return;
    defer freeOwnedBytes(w);
    capi.crane_mock_host_emit_font_face(h, capi.CBytes.fromSlice(w));
}

pub export fn Java_dev_fyre_bridge_NativeCraneMock_nativeHostSimulateConnectionState(
    env: *jni.JNIEnv,
    _: jni.jclass,
    handle: jni.jlong,
    tab_id: jni.jlong,
    state_wire: jni.jbyteArray,
) callconv(.c) void {
    const h = handleToPtr(mock_host.MockHost, handle) orelse return;
    const w = (readJByteArrayOwned(env, state_wire) catch return) orelse return;
    defer freeOwnedBytes(w);
    capi.crane_mock_host_simulate_connection_state(h, jlongToU64(tab_id), capi.CBytes.fromSlice(w));
}

pub export fn Java_dev_fyre_bridge_NativeCraneMock_nativeHostSetClientProfile(
    env: *jni.JNIEnv,
    _: jni.jclass,
    handle: jni.jlong,
    profile_wire: jni.jbyteArray,
) callconv(.c) void {
    const h = handleToPtr(mock_host.MockHost, handle) orelse return;
    const w = (readJByteArrayOwned(env, profile_wire) catch return) orelse return;
    defer freeOwnedBytes(w);
    capi.crane_mock_host_set_client_profile(h, capi.CBytes.fromSlice(w));
}

pub export fn Java_dev_fyre_bridge_NativeCraneMock_nativeHostSetDialectCapabilities(
    env: *jni.JNIEnv,
    _: jni.jclass,
    handle: jni.jlong,
    caps_wire: jni.jbyteArray,
    probe_obj: jni.jobject,
) callconv(.c) void {
    const h = handleToPtr(mock_host.MockHost, handle) orelse return;
    const w = (readJByteArrayOwned(env, caps_wire) catch return) orelse return;
    defer freeOwnedBytes(w);

    var probe: mock_host.ProbeCallback = .none;
    if (probe_obj != null) {
        if (JniCallbackCtx.create(env, probe_obj, "probe", "(Ljava/lang/String;)Z")) |cb_ctx| {
            probe = .{ .zig = .{
                .func = jniSupportsProbeBridge,
                .ctx = @ptrCast(cb_ctx),
                .destroy_ctx = JniCallbackCtx.destroy,
            } };
        }
    }
    h.setDialectCapabilitiesWire(w, probe);
}

pub export fn Java_dev_fyre_bridge_NativeCraneMock_nativeHostSetSimulatedOffline(
    _: *jni.JNIEnv,
    _: jni.jclass,
    handle: jni.jlong,
    offline: jni.jboolean,
) callconv(.c) void {
    capi.crane_mock_host_set_simulated_offline(handleToPtr(mock_host.MockHost, handle), offline != jni.JNI_FALSE);
}

pub export fn Java_dev_fyre_bridge_NativeCraneMock_nativeHostIsSimulatedOffline(
    _: *jni.JNIEnv,
    _: jni.jclass,
    handle: jni.jlong,
) callconv(.c) jni.jboolean {
    return if (capi.crane_mock_host_is_simulated_offline(handleToPtr(mock_host.MockHost, handle)))
        jni.JNI_TRUE
    else
        jni.JNI_FALSE;
}

pub export fn Java_dev_fyre_bridge_NativeCraneMock_nativeHostSetNetworkReachability(
    env: *jni.JNIEnv,
    _: jni.jclass,
    handle: jni.jlong,
    reachability_wire: jni.jbyteArray,
) callconv(.c) void {
    const h = handleToPtr(mock_host.MockHost, handle) orelse return;
    const w = (readJByteArrayOwned(env, reachability_wire) catch return) orelse return;
    defer freeOwnedBytes(w);
    capi.crane_mock_host_set_network_reachability(h, capi.CBytes.fromSlice(w));
}

pub export fn Java_dev_fyre_bridge_NativeCraneMock_nativeHostSetVisibility(
    _: *jni.JNIEnv,
    _: jni.jclass,
    handle: jni.jlong,
    tab_id: jni.jlong,
    visible: jni.jboolean,
) callconv(.c) void {
    capi.crane_mock_host_set_visibility(
        handleToPtr(mock_host.MockHost, handle),
        jlongToU64(tab_id),
        visible != jni.JNI_FALSE,
    );
}

pub export fn Java_dev_fyre_bridge_NativeCraneMock_nativeHostSetViewport(
    _: *jni.JNIEnv,
    _: jni.jclass,
    handle: jni.jlong,
    tab_id: jni.jlong,
    width: jni.jdouble,
    height: jni.jdouble,
    scale_factor: jni.jdouble,
    refresh_rate_hz: jni.jdouble,
) callconv(.c) void {
    capi.crane_mock_host_set_viewport(handleToPtr(mock_host.MockHost, handle), jlongToU64(tab_id), .{
        .width = width,
        .height = height,
        .scale_factor = scale_factor,
        .refresh_rate_hz = refresh_rate_hz,
    });
}

pub export fn Java_dev_fyre_bridge_NativeCraneMock_nativeHostSetCssEnv(
    env: *jni.JNIEnv,
    _: jni.jclass,
    handle: jni.jlong,
    tab_id: jni.jlong,
    css_env_wire: jni.jbyteArray,
) callconv(.c) void {
    const h = handleToPtr(mock_host.MockHost, handle) orelse return;
    const w = (readJByteArrayOwned(env, css_env_wire) catch return) orelse return;
    defer freeOwnedBytes(w);
    capi.crane_mock_host_set_css_env(h, jlongToU64(tab_id), capi.CBytes.fromSlice(w));
}

pub export fn Java_dev_fyre_bridge_NativeCraneMock_nativeHostSetPreferences(
    env: *jni.JNIEnv,
    _: jni.jclass,
    handle: jni.jlong,
    prefs_wire: jni.jbyteArray,
) callconv(.c) void {
    const h = handleToPtr(mock_host.MockHost, handle) orelse return;
    const w = (readJByteArrayOwned(env, prefs_wire) catch return) orelse return;
    defer freeOwnedBytes(w);
    capi.crane_mock_host_set_preferences(h, capi.CBytes.fromSlice(w));
}

pub export fn Java_dev_fyre_bridge_NativeCraneMock_nativeHostNotifyLayoutUpdated(
    _: *jni.JNIEnv,
    _: jni.jclass,
    handle: jni.jlong,
    tab_id: jni.jlong,
) callconv(.c) void {
    capi.crane_mock_host_notify_layout_updated(handleToPtr(mock_host.MockHost, handle), jlongToU64(tab_id));
}

pub export fn Java_dev_fyre_bridge_NativeCraneMock_nativeHostNotifyMemoryPressure(
    _: *jni.JNIEnv,
    _: jni.jclass,
    handle: jni.jlong,
    level: jni.jint,
) callconv(.c) void {
    const lvl_u8: u8 = std.math.cast(u8, level) orelse 0;
    capi.crane_mock_host_notify_memory_pressure(handleToPtr(mock_host.MockHost, handle), lvl_u8);
}

pub export fn Java_dev_fyre_bridge_NativeCraneMock_nativeHostFlushStorage(
    _: *jni.JNIEnv,
    _: jni.jclass,
    handle: jni.jlong,
) callconv(.c) void {
    capi.crane_mock_host_flush_storage(handleToPtr(mock_host.MockHost, handle));
}

pub export fn Java_dev_fyre_bridge_NativeCraneMock_nativeHostRegisterCapabilityId(
    env: *jni.JNIEnv,
    _: jni.jclass,
    handle: jni.jlong,
    capability_id: jni.jstring,
) callconv(.c) void {
    const h = handleToPtr(mock_host.MockHost, handle) orelse return;
    const cid = (readJStringOwned(env, capability_id) catch return) orelse return;
    defer freeOwnedBytes(cid);
    capi.crane_mock_host_register_capability_id(h, capi.CBytes.fromSlice(cid));
}

pub export fn Java_dev_fyre_bridge_NativeCraneMock_nativeHostUnregisterCapabilityId(
    env: *jni.JNIEnv,
    _: jni.jclass,
    handle: jni.jlong,
    capability_id: jni.jstring,
) callconv(.c) void {
    const h = handleToPtr(mock_host.MockHost, handle) orelse return;
    const cid = (readJStringOwned(env, capability_id) catch return) orelse return;
    defer freeOwnedBytes(cid);
    capi.crane_mock_host_unregister_capability_id(h, capi.CBytes.fromSlice(cid));
}

pub export fn Java_dev_fyre_bridge_NativeCraneMock_nativeHostQuery(
    env: *jni.JNIEnv,
    _: jni.jclass,
    handle: jni.jlong,
    query_kind: jni.jint,
    tab_id: jni.jlong,
) callconv(.c) jni.jbyteArray {
    if (query_kind < 0) return null;
    const h = handleToPtr(mock_host.MockHost, handle) orelse return null;
    var out_wire: capi.COwnedBytes = .{};
    defer capi.crane_bytes_free(out_wire);
    const status = capi.crane_mock_host_query(h, @intCast(query_kind), jlongToU64(tab_id), &out_wire);
    if (status != .ok) return null;
    const slice = if (out_wire.ptr) |p| p[0..out_wire.len] else "";
    return newJByteArray(env, slice);
}

// ============================================================================
// JNI ABI Binary-Layout Unit Test
// ============================================================================

test "JNI ABI vtable indirection, UTF-16 emoji round-trip, and full C ABI export parity" {
    const MockJni = struct {
        var last_utf16: [256]jni.jchar = undefined;
        var last_utf16_len: usize = 0;
        var used_modified_utf8: bool = false;

        fn getVersion(_: *jni.JNIEnv) callconv(.c) jni.jint {
            return jni.JNI_VERSION_1_6;
        }
        fn findClass(_: *jni.JNIEnv, _: [*:0]const u8) callconv(.c) jni.jclass {
            return null;
        }
        fn throwNew(_: *jni.JNIEnv, _: jni.jclass, _: [*:0]const u8) callconv(.c) jni.jint {
            return 0;
        }
        fn exceptionClear(_: *jni.JNIEnv) callconv(.c) void {}
        fn newGlobalRef(_: *jni.JNIEnv, o: jni.jobject) callconv(.c) jni.jobject {
            return o;
        }
        fn deleteGlobalRef(_: *jni.JNIEnv, _: jni.jobject) callconv(.c) void {}
        fn deleteLocalRef(_: *jni.JNIEnv, _: jni.jobject) callconv(.c) void {}
        fn getObjectClass(_: *jni.JNIEnv, _: jni.jobject) callconv(.c) jni.jclass {
            return null;
        }
        fn getMethodID(_: *jni.JNIEnv, _: jni.jclass, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) jni.jmethodID {
            return null;
        }
        fn callObjectMethodA(_: *jni.JNIEnv, _: jni.jobject, _: jni.jmethodID, _: [*]const jni.jvalue) callconv(.c) jni.jobject {
            return null;
        }
        fn callBooleanMethodA(_: *jni.JNIEnv, _: jni.jobject, _: jni.jmethodID, _: [*]const jni.jvalue) callconv(.c) jni.jboolean {
            return jni.JNI_FALSE;
        }
        fn callVoidMethodA(_: *jni.JNIEnv, _: jni.jobject, _: jni.jmethodID, _: [*]const jni.jvalue) callconv(.c) void {}
        fn newString(_: *jni.JNIEnv, chars: [*]const jni.jchar, len: jni.jsize) callconv(.c) jni.jstring {
            const n: usize = @min(@as(usize, @intCast(len)), last_utf16.len);
            if (n > 0) @memcpy(last_utf16[0..n], chars[0..n]);
            last_utf16_len = n;
            return @ptrFromInt(0x1234);
        }
        fn getStringLength(_: *jni.JNIEnv, _: jni.jstring) callconv(.c) jni.jsize {
            return @intCast(last_utf16_len);
        }
        fn getStringChars(_: *jni.JNIEnv, _: jni.jstring, _: ?*jni.jboolean) callconv(.c) ?[*]const jni.jchar {
            return &last_utf16;
        }
        fn releaseStringChars(_: *jni.JNIEnv, _: jni.jstring, _: [*]const jni.jchar) callconv(.c) void {}
        fn newStringUTF(_: *jni.JNIEnv, _: [*:0]const u8) callconv(.c) jni.jstring {
            used_modified_utf8 = true;
            return null;
        }
        fn getStringUTFLength(_: *jni.JNIEnv, _: jni.jstring) callconv(.c) jni.jsize {
            used_modified_utf8 = true;
            return 0;
        }
        fn getStringUTFChars(_: *jni.JNIEnv, _: jni.jstring, _: ?*jni.jboolean) callconv(.c) ?[*:0]const u8 {
            used_modified_utf8 = true;
            return null;
        }
        fn releaseStringUTFChars(_: *jni.JNIEnv, _: jni.jstring, _: [*:0]const u8) callconv(.c) void {
            used_modified_utf8 = true;
        }
        fn getArrayLength(_: *jni.JNIEnv, _: jni.jarray) callconv(.c) jni.jsize {
            return 0;
        }
        fn newByteArray(_: *jni.JNIEnv, _: jni.jsize) callconv(.c) jni.jbyteArray {
            return null;
        }
        fn getByteArrayElements(_: *jni.JNIEnv, _: jni.jbyteArray, _: ?*jni.jboolean) callconv(.c) ?[*]jni.jbyte {
            return null;
        }
        fn releaseByteArrayElements(_: *jni.JNIEnv, _: jni.jbyteArray, _: [*]jni.jbyte, _: jni.jint) callconv(.c) void {}
        fn getByteArrayRegion(_: *jni.JNIEnv, _: jni.jbyteArray, _: jni.jsize, _: jni.jsize, _: [*]jni.jbyte) callconv(.c) void {}
        fn setByteArrayRegion(_: *jni.JNIEnv, _: jni.jbyteArray, _: jni.jsize, _: jni.jsize, _: [*]const jni.jbyte) callconv(.c) void {}
        fn getJavaVM(_: *jni.JNIEnv, _: *?*jni.JavaVM) callconv(.c) jni.jint {
            return jni.JNI_OK;
        }
        fn exceptionCheck(_: *jni.JNIEnv) callconv(.c) jni.jboolean {
            return jni.JNI_FALSE;
        }
    };

    var table = std.mem.zeroes(jni.JNINativeInterface);
    table.GetVersion = MockJni.getVersion;
    table.FindClass = MockJni.findClass;
    table.ThrowNew = MockJni.throwNew;
    table.ExceptionClear = MockJni.exceptionClear;
    table.NewGlobalRef = MockJni.newGlobalRef;
    table.DeleteGlobalRef = MockJni.deleteGlobalRef;
    table.DeleteLocalRef = MockJni.deleteLocalRef;
    table.GetObjectClass = MockJni.getObjectClass;
    table.GetMethodID = MockJni.getMethodID;
    table.CallObjectMethodA = MockJni.callObjectMethodA;
    table.CallBooleanMethodA = MockJni.callBooleanMethodA;
    table.CallVoidMethodA = MockJni.callVoidMethodA;
    table.NewString = MockJni.newString;
    table.GetStringLength = MockJni.getStringLength;
    table.GetStringChars = MockJni.getStringChars;
    table.ReleaseStringChars = MockJni.releaseStringChars;
    table.NewStringUTF = MockJni.newStringUTF;
    table.GetStringUTFLength = MockJni.getStringUTFLength;
    table.GetStringUTFChars = MockJni.getStringUTFChars;
    table.ReleaseStringUTFChars = MockJni.releaseStringUTFChars;
    table.GetArrayLength = MockJni.getArrayLength;
    table.NewByteArray = MockJni.newByteArray;
    table.GetByteArrayElements = MockJni.getByteArrayElements;
    table.ReleaseByteArrayElements = MockJni.releaseByteArrayElements;
    table.GetByteArrayRegion = MockJni.getByteArrayRegion;
    table.SetByteArrayRegion = MockJni.setByteArrayRegion;
    table.GetJavaVM = MockJni.getJavaVM;
    table.ExceptionCheck = MockJni.exceptionCheck;

    var env_val: jni.JNIEnv = &table;
    const env_ptr: *jni.JNIEnv = &env_val;

    // 1. Version uses UTF-16 NewString (NEVER Modified UTF-8 NewStringUTF!)
    const ver = Java_dev_fyre_bridge_NativeCraneMock_nativeVersion(env_ptr, null);
    try std.testing.expect(ver != null);
    const ver_utf8 = (try readJStringOwned(env_ptr, ver)).?;
    defer freeOwnedBytes(ver_utf8);
    try std.testing.expectEqualStrings("0.3.0", ver_utf8);

    // 2. UTF-16 emoji + embedded NUL round-trip via newJString/readJStringOwned
    const emoji_str = "Fyre \x00 🔥🚀👨‍👩‍👧‍👦 v0.3.0";
    const j_emoji = newJString(env_ptr, emoji_str);
    try std.testing.expect(j_emoji != null);
    const decoded_emoji = (try readJStringOwned(env_ptr, j_emoji)).?;
    defer freeOwnedBytes(decoded_emoji);
    try std.testing.expectEqualStrings(emoji_str, decoded_emoji);
    try std.testing.expect(!MockJni.used_modified_utf8);

    const g_handle = Java_dev_fyre_bridge_NativeCraneMock_nativeGeometryCreate(env_ptr, null);
    try std.testing.expect(g_handle != 0);
    Java_dev_fyre_bridge_NativeCraneMock_nativeGeometryUpdateNode(
        env_ptr,
        null,
        g_handle,
        77,
        0,
        0,
        100,
        100,
        jni.JNI_TRUE,
        1,
        jni.JNI_FALSE,
        0,
        0,
        0,
        0,
        0,
        0,
        null,
    );
    try std.testing.expectEqual(@as(jni.jlong, 77), Java_dev_fyre_bridge_NativeCraneMock_nativeGeometryHitTest(env_ptr, null, g_handle, 50, 50));
    Java_dev_fyre_bridge_NativeCraneMock_nativeGeometryDestroy(env_ptr, null, g_handle);

    const h_handle = Java_dev_fyre_bridge_NativeCraneMock_nativeHostCreate(env_ptr, null, 0, null, null);
    try std.testing.expect(h_handle != 0);
    try std.testing.expectEqual(@as(jni.jint, 0), Java_dev_fyre_bridge_NativeCraneMock_nativeHostStart(env_ptr, null, h_handle));
    const tab_id = Java_dev_fyre_bridge_NativeCraneMock_nativeHostCreateTab(env_ptr, null, h_handle, null);
    try std.testing.expect(tab_id != 0);

    // Exercise v0.2.0 & v0.3.0 JNI exports (100% C ABI parity!)
    try std.testing.expectEqual(
        @as(jni.jint, @intFromEnum(capi.Status.invalid_argument)),
        Java_dev_fyre_bridge_NativeCraneMock_nativeHostRegisterDialectManifest(env_ptr, null, 0, null),
    );
    Java_dev_fyre_bridge_NativeCraneMock_nativeHostSetDelegate(env_ptr, null, h_handle, null);
    try std.testing.expectEqual(@as(jni.jlong, 1), Java_dev_fyre_bridge_NativeCraneMock_nativeHostAllocateNodeIds(env_ptr, null, h_handle, tab_id, 5));
    try std.testing.expectEqual(@as(jni.jlong, 6), Java_dev_fyre_bridge_NativeCraneMock_nativeHostAllocateNodeIds(env_ptr, null, h_handle, tab_id, 2));
    try std.testing.expectEqual(@as(jni.jlong, 0), Java_dev_fyre_bridge_NativeCraneMock_nativeHostAllocateNodeIds(env_ptr, null, h_handle, tab_id, 0));
    try std.testing.expect(Java_dev_fyre_bridge_NativeCraneMock_nativeVmlParseEx(env_ptr, null, null, 1, jni.JNI_FALSE) == null);
    try std.testing.expect(Java_dev_fyre_bridge_NativeCraneMock_nativeVssResolveUrlEx(env_ptr, null, null, null, jni.JNI_TRUE) == null);
    try std.testing.expect(Java_dev_fyre_bridge_NativeCraneMock_nativeAcceptParseDetailed(env_ptr, null, null, null) == null);
    try std.testing.expect(Java_dev_fyre_bridge_NativeCraneMock_nativeWireToJson(env_ptr, null, 1, null) == null);
    try std.testing.expect(Java_dev_fyre_bridge_NativeCraneMock_nativeHostLoadVmlEx(env_ptr, null, h_handle, tab_id, null, null, 3) == null);
    Java_dev_fyre_bridge_NativeCraneMock_nativeHostSetCapabilityHook(env_ptr, null, h_handle, null);
    try std.testing.expect(Java_dev_fyre_bridge_NativeCraneMock_nativeHostInvokeCapability(env_ptr, null, h_handle, null, null, null) == null);
    Java_dev_fyre_bridge_NativeCraneMock_nativeHostSetNativeFunctionHook(env_ptr, null, h_handle, null);
    try std.testing.expect(Java_dev_fyre_bridge_NativeCraneMock_nativeHostInvokeNativeFunction(env_ptr, null, h_handle, tab_id, 1, null, null) == null);
    try std.testing.expect(Java_dev_fyre_bridge_NativeCraneMock_nativeHostStartDevtools(env_ptr, null, h_handle, null) == null);
    Java_dev_fyre_bridge_NativeCraneMock_nativeHostStopDevtools(env_ptr, null, h_handle);

    Java_dev_fyre_bridge_NativeCraneMock_nativeHostCloseTab(env_ptr, null, h_handle, tab_id);
    Java_dev_fyre_bridge_NativeCraneMock_nativeHostDestroy(env_ptr, null, h_handle);
    try std.testing.expect(!MockJni.used_modified_utf8);
}
