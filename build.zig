const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const ui_dep = b.dependency("nalume_ui", .{ .target = target, .optimize = optimize });
    const ui_mod = ui_dep.module("nalume_ui");
    const dvui_mod = ui_mod.import_table.get("dvui").?;
    const views_mod = ui_mod.import_table.get("views").?;
    const appearance_bus = ui_dep.module("appearance_bus");
    const host_dep = b.dependency("nalume_host", .{ .target = target, .optimize = optimize });
    const host_sdk_mod = host_dep.module("nalume_host");
    const runtime_lib = host_dep.artifact("nalume_runtime");
    b.installArtifact(runtime_lib);

    // 1. nalume-host plugin: libnalume_settings.so
    const plugin_mod = b.createModule(.{
        .root_source_file = b.path("src/plugin.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    plugin_mod.addImport("dvui", dvui_mod);
    plugin_mod.addImport("views", views_mod);
    plugin_mod.addImport("nalume_ui", ui_mod);
    plugin_mod.addImport("appearance_bus", appearance_bus);
    plugin_mod.addImport("nalume_host", host_sdk_mod);
    plugin_mod.linkLibrary(runtime_lib);

    const plugin_lib = b.addLibrary(.{
        .use_llvm = true,
        .name = "nalume_settings",
        .linkage = .dynamic,
        .root_module = plugin_mod,
    });
    b.installArtifact(plugin_lib);

    // 2. Dual-mode launcher: nalume-settings
    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    exe_mod.addImport("dvui", dvui_mod);
    exe_mod.addImport("views", views_mod);
    exe_mod.addImport("nalume_ui", ui_mod);
    exe_mod.addImport("appearance_bus", appearance_bus);
    exe_mod.addImport("nalume_host", host_sdk_mod);
    exe_mod.linkLibrary(runtime_lib);

    const exe = b.addExecutable(.{
        .name = "nalume-settings",
        .root_module = exe_mod,
        .use_llvm = true,
    });
    b.installArtifact(exe);
    const install_desktop = b.addInstallFile(b.path("packaging/nalume-settings.desktop"), "share/applications/nalume-settings.desktop");
    b.getInstallStep().dependOn(&install_desktop.step);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    b.step("run", "Run nalume-settings").dependOn(&run_cmd.step);

    const test_ui_dep = b.dependency("nalume_ui", .{ .target = target, .optimize = optimize, .backend = .testing, .@"native-types" = true });
    const test_ui_mod = test_ui_dep.module("nalume_ui");
    const test_mod = b.createModule(.{
        .root_source_file = b.path("src/page.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    test_mod.addImport("dvui", test_ui_mod.import_table.get("dvui").?);
    test_mod.addImport("nalume_ui", test_ui_mod);
    const tests = b.addTest(.{ .use_llvm = true, .root_module = test_mod });
    b.step("test", "Run standalone appearance editor regressions").dependOn(&b.addRunArtifact(tests).step);
}
