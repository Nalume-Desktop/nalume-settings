//! Dual-mode launcher for nalume-settings:
//! Attaches to nalume-host (sharing EGLContext & hosting plugin settings pages)
//! if host.sock is present, otherwise runs SettingsModule standalone automatically.
const std = @import("std");
const views = @import("views");
const ui = @import("nalume_ui");
const host_sdk = @import("nalume_host");
const HostFonts = @import("host_fonts.zig");
const SettingsModule = @import("settings_module.zig").SettingsModule;

const StandaloneCtx = struct {
    init: std.process.Init,
    page_id: []const u8,
};

fn runStandalone(ctx: StandaloneCtx) !void {
    const gpa = ctx.init.gpa;
    const io = ctx.init.io;
    const env = ctx.init.environ_map;

    const settings_dir = try ui.config_paths.appPath(gpa, env, "settings");
    defer if (settings_dir) |dir| gpa.free(dir);
    const fonts = try ui.fonts.Fonts.createInConfigDirectory(gpa, io, settings_dir);
    defer fonts.destroy();

    var manager = try views.Manager.connect(gpa, io, null);
    defer manager.deinit();
    manager.font_hooks = fonts.hooks();

    const module = try SettingsModule.create(gpa, io, &manager, env, ctx.page_id, true);
    defer module.destroy();

    while (module.view) |v| {
        if (fonts.poll()) HostFonts.publish(fonts);
        _ = module.poll(0);
        module.render();
        if (module.view == null) break;
        const timeout = v.nextRenderTimeoutMs();
        try manager.dispatchWithTimeout(if (fonts.busy() and (timeout < 0 or timeout > 16)) 16 else timeout);
        _ = manager.takeWake();
    }
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    var force_standalone = false;
    var socket_override: ?[]const u8 = null;
    var plugin_override: ?[]const u8 = null;
    var page_override: ?[]const u8 = null;

    var args_it = try init.minimal.args.iterateAllocator(gpa);
    defer args_it.deinit();
    _ = args_it.next();
    while (args_it.next()) |arg| {
        if (std.mem.eql(u8, arg, "--standalone")) {
            force_standalone = true;
        } else if (std.mem.eql(u8, arg, "--socket")) {
            socket_override = args_it.next();
        } else if (std.mem.eql(u8, arg, "--plugin")) {
            plugin_override = args_it.next();
        } else if (std.mem.eql(u8, arg, "--page")) {
            page_override = args_it.next();
        } else if (std.mem.startsWith(u8, arg, "--page=")) {
            page_override = arg["--page=".len..];
        }
    }

    const socket_path = if (socket_override) |s|
        try gpa.dupe(u8, s)
    else
        try host_sdk.ipc.defaultSocketPath(gpa, init.environ_map);
    defer gpa.free(socket_path);

    const page_arg = page_override orelse "";
    _ = try host_sdk.launcher.runDualMode(.{
        .socket_path = socket_path,
        .plugin_so_path = plugin_override orelse "libnalume_settings.so",
        .args = page_arg,
        .force_standalone = force_standalone,
    }, StandaloneCtx{ .init = init, .page_id = page_arg }, runStandalone);
}
