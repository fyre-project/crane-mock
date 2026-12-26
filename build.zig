const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const enable_jni = b.option(bool, "jni", "Export JNI symbols for JVM / Android Kotlin bindings") orelse false;
    const linkage_opt = b.option(std.builtin.LinkMode, "linkage", "Library linkage (static or dynamic)") orelse .static;
    const strip_opt = b.option(bool, "strip", "Strip debug symbols from library output") orelse false;
    const lib_name = b.option([]const u8, "name", "Output library base name") orelse "crane_mock";
    const default_max_page_size: ?u64 = if (target.result.abi.isAndroid()) 16384 else null;
    const max_page_size_opt = b.option(
        u64,
        "max-page-size",
        "ELF -z max-page-size alignment (defaults to 16384 for Android 16 KB page support)",
    ) orelse default_max_page_size;

    const options = b.addOptions();
    options.addOption(bool, "enable_jni", enable_jni);

    const root_mod = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .pic = true,
        .strip = strip_opt,
    });
    root_mod.addOptions("build_options", options);

    const lib = b.addLibrary(.{
        .name = lib_name,
        .linkage = linkage_opt,
        .root_module = root_mod,
    });
    lib.bundle_compiler_rt = true;
    if (linkage_opt == .dynamic) {
        if (max_page_size_opt) |mps| {
            lib.link_z_max_page_size = mps;
            lib.link_z_common_page_size = mps;
        }
        if (target.result.os.tag.isDarwin()) {
            lib.headerpad_max_install_names = true;
        }
    }
    lib.installHeader(b.path("include/crane_mock.h"), "crane_mock.h");
    lib.installHeader(b.path("include/module.modulemap"), "module.modulemap");
    b.installArtifact(lib);

    // For arm64_32 Zig 0.16 writes an empty archive, but a complete object file.
    const object_step = b.step("object", "Build one object file, for a target that Zig cannot archive");
    const object = b.addObject(.{ .name = lib_name, .root_module = root_mod });
    object.bundle_compiler_rt = true;
    object_step.dependOn(&b.addInstallFile(object.getEmittedBin(), b.fmt("lib/{s}.o", .{lib_name})).step);

    // Also provide a dedicated dynamic library step for JVM / Android / C consumers.
    const dylib_step = b.step("dylib", "Build dynamic library (with JNI exports when -Djni=true)");
    const dylib_mod = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .pic = true,
        .strip = strip_opt,
    });
    dylib_mod.addOptions("build_options", options);
    const dylib = b.addLibrary(.{
        .name = lib_name,
        .linkage = .dynamic,
        .root_module = dylib_mod,
    });
    if (max_page_size_opt) |mps| {
        dylib.link_z_max_page_size = mps;
        dylib.link_z_common_page_size = mps;
    }
    if (target.result.os.tag.isDarwin()) {
        dylib.headerpad_max_install_names = true;
    }
    const install_dylib = b.addInstallArtifact(dylib, .{});
    dylib_step.dependOn(&install_dylib.step);

    // Unit & conformance tests
    const test_mod = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    test_mod.addOptions("build_options", options);
    const header = b.addTranslateC(.{
        .root_source_file = b.path("include/crane_mock.h"),
        .target = target,
        .optimize = optimize,
    });
    test_mod.addImport("crane_mock_header", header.createModule());

    const unit_tests = b.addTest(.{
        .root_module = test_mod,
    });
    const run_unit_tests = b.addRunArtifact(unit_tests);
    const test_step = b.step("test", "Run crane-mock Zig unit & conformance tests");
    test_step.dependOn(&run_unit_tests.step);

    // An Apple Watch before Series 9 has 32-bit addresses. This only checks that everything compiles for it.
    const watch_mod = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = b.resolveTargetQuery(.{ .cpu_arch = .aarch64, .os_tag = .watchos, .abi = .ilp32 }),
        // As in scripts/build-dist.sh. With symbols, the standard library itself does not compile for it.
        .optimize = .ReleaseSafe,
        .pic = true,
        .strip = true,
    });
    watch_mod.addOptions("build_options", options);
    const watch_object = b.addObject(.{ .name = "crane_mock_watch", .root_module = watch_mod });
    const watch_step = b.step("check-watch", "Check that the engine compiles for a watch with 32-bit addresses");
    watch_step.dependOn(&watch_object.step);
    test_step.dependOn(watch_step);
}
