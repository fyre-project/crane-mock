const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");

pub const lock = @import("lock.zig");
pub const clock = @import("clock.zig");
pub const types = @import("types.zig");
pub const wire = @import("wire.zig");
pub const profile = @import("profile.zig");
pub const vml_parser = @import("vml_parser.zig");
pub const vml_custom_elements = @import("vml_custom_elements.zig");
pub const control_values = @import("control_values.zig");
pub const numbers = @import("numbers.zig");
pub const colors = @import("colors.zig");
pub const dates = @import("dates.zig");
pub const time_zones = @import("time_zones.zig");
pub const forms = @import("forms.zig");
pub const form_checks = @import("form_checks.zig");
pub const form_data = @import("form_data.zig");
pub const content_policy = @import("content_policy.zig");
pub const form_submission = @import("form_submission.zig");
pub const kept_values = @import("kept_values.zig");
pub const leaving = @import("leaving.zig");
pub const links = @import("links.zig");
pub const navigations = @import("navigations.zig");
pub const stacks = @import("stacks.zig");
pub const view_transitions = @import("view_transitions.zig");
pub const refreshes = @import("refreshes.zig");
pub const places = @import("places.zig");
pub const page_scripts = @import("page_scripts.zig");
pub const pattern = @import("pattern.zig");
pub const unicode = @import("unicode.zig");
pub const text_encodings = @import("text_encodings.zig");
pub const requests = @import("requests.zig");
pub const saved_tabs = @import("saved_tabs.zig");
pub const session_storage = @import("session_storage.zig");
pub const media_types = @import("media_types.zig");
pub const file_names = @import("file_names.zig");
pub const files = @import("files.zig");
pub const resources = @import("resources.zig");
pub const web_frames = @import("web_frames.zig");
pub const disk = @import("disk.zig");
pub const vml_serializer = @import("vml_serializer.zig");
pub const geometry = @import("geometry.zig");
pub const scroll_positions = @import("scroll_positions.zig");
pub const addresses = @import("addresses.zig");
pub const host_names = @import("host_names.zig");
pub const vss_parser = @import("vss_parser.zig");
pub const vss_engine = @import("vss_engine.zig");
pub const sites = @import("sites.zig");
pub const mock_host = @import("mock_host.zig");
pub const capi = @import("capi.zig");
pub const jni_abi = @import("jni_abi.zig");
/// The tests check in every build that no binding is missing.
pub const jni = if (build_options.enable_jni or builtin.is_test) @import("jni.zig") else struct {};

/// The usual one prints a message, but `std.Io.Threaded` of Zig 0.16 does not compile for arm64_32,
/// the processor of older Apple Watches.
pub const panic = if (@sizeOf(usize) < 8) std.debug.no_panic else std.debug.FullPanic(std.debug.defaultPanic);

comptime {
    for (@typeInfo(capi).@"struct".decls) |decl| {
        _ = @field(capi, decl.name);
    }
    if (build_options.enable_jni) {
        for (@typeInfo(jni).@"struct".decls) |decl| {
            _ = @field(jni, decl.name);
        }
    }
}

test {
    std.testing.refAllDecls(@This());
}
