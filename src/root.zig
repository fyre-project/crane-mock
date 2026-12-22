const std = @import("std");
const build_options = @import("build_options");

pub const lock = @import("lock.zig");
pub const types = @import("types.zig");
pub const wire = @import("wire.zig");
pub const profile = @import("profile.zig");
pub const vml_parser = @import("vml_parser.zig");
pub const vml_custom_elements = @import("vml_custom_elements.zig");
pub const vml_serializer = @import("vml_serializer.zig");
pub const geometry = @import("geometry.zig");
pub const addresses = @import("addresses.zig");
pub const vss_parser = @import("vss_parser.zig");
pub const vss_engine = @import("vss_engine.zig");
pub const mock_host = @import("mock_host.zig");
pub const capi = @import("capi.zig");
pub const jni_abi = @import("jni_abi.zig");
pub const jni = if (build_options.enable_jni) @import("jni.zig") else struct {};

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
