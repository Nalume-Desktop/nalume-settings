//! Standalone Wayland appearance editor. Only a compositor and a writable
//! Nalume config directory are needed; the session bus is best-effort.
const std = @import("std");
const views = @import("views");
const ui = @import("nalume_ui");
const bus = @import("appearance_bus");
const page = @import("page.zig");
const store = ui.theme_store;
const Waker = @import("waker.zig").Waker;

const Notifications = struct {
    waker: Waker,
    failed: std.atomic.Value(bool) = .init(false),

    fn wake(context: *anyopaque) void {
        const self: *Notifications = @ptrCast(@alignCast(context));
        self.waker.wake();
    }

    fn publish(self: *Notifications, io: std.Io) void {
        bus.publish(io) catch |err| {
            std.log.warn("Appearance saved, notification unavailable: {s}", .{@errorName(err)});
            self.failed.store(true, .release);
            self.waker.wake();
        };
    }
};

fn statusNotice(status: store.Catalog.Status) ?[]const u8 {
    return switch (status) {
        .valid => null,
        .missing_preset => "所选主题不可用。已保留外观参数，可重新选择主题后应用。",
        .malformed => "外观配置已损坏。恢复默认外观将替换损坏的配置。",
        .unsupported => "外观配置版本不受支持，请使用兼容版本的设置程序。",
        .unavailable => "无法读取外观配置，请检查配置文件和目录权限。",
    };
}

fn reload(a: std.mem.Allocator, io: std.Io, root: std.Io.Dir, catalog: *store.Catalog, editor: *page.Editor) !void {
    const next = try store.load(a, io, root);
    catalog.deinit();
    catalog.* = next;
    editor.* = page.Editor.init(catalog);
}

pub fn main(init: std.process.Init) !void {
    const path = (try ui.config_paths.rootPath(init.gpa, init.environ_map)) orelse return error.NoConfigDirectory;
    defer init.gpa.free(path);
    var root = try std.Io.Dir.cwd().createDirPathOpen(init.io, path, .{});
    defer root.close(init.io);
    try store.initialize(init.io, root);
    var catalog = try store.load(init.gpa, init.io, root);
    defer catalog.deinit();
    var editor = page.Editor.init(&catalog);
    var notice = statusNotice(catalog.status);

    const settings_dir = try ui.config_paths.appPath(init.gpa, init.environ_map, "settings");
    defer if (settings_dir) |dir| init.gpa.free(dir);
    const fonts = try ui.fonts.Fonts.createInConfigDirectory(init.gpa, init.io, settings_dir);
    defer fonts.destroy();
    var manager = try views.Manager.connect(init.gpa, init.io, null);
    defer manager.deinit();
    manager.font_hooks = fonts.hooks();
    const view = try manager.createWindow(.{ .title = "Nalume 设置", .app_id = "nalume-settings", .width = 720, .height = 780 });
    var notifications: Notifications = .{ .waker = Waker.fromFd(manager.waker().fd) };
    var publishing: std.Io.Group = .init;
    defer publishing.await(init.io) catch {};
    const subscriber = bus.Subscriber.create(init.gpa, init.io, .{ .context = &notifications, .notify = Notifications.wake }) catch null;
    defer if (subscriber) |s| s.destroy();
    var reload_pending = false;

    while (view.isOpen()) {
        const timeout = view.nextRenderTimeoutMs();
        try manager.dispatchWithTimeout(if (fonts.busy() and (timeout < 0 or timeout > 16)) 16 else timeout);
        if (!view.isOpen()) break;
        _ = manager.takeWake();
        if (subscriber) |s| reload_pending = s.takeChanged() or reload_pending;
        if (reload_pending and !editor.isDirty(&catalog)) {
            reload_pending = false;
            if (reload(init.gpa, init.io, root, &catalog, &editor)) |_| {
                notice = statusNotice(catalog.status);
            } else |err| {
                std.log.warn("Reload appearance: {s}", .{@errorName(err)});
                notice = "无法读取最新外观，保留当前设置。";
            }
            view.requestRedraw();
        }
        if (notifications.failed.swap(false, .acq_rel)) {
            notice = "外观已保存。会话通知不可用，重新打开应用即可生效。";
            view.requestRedraw();
        }
        if (fonts.poll()) view.requestRedraw();
        if (!view.renderReady()) continue;
        try view.begin();
        ui.theme.setAppearance(catalog.appearance());
        // Keep the editor legible even when the saved global opacity is zero.
        var config = catalog.settings.metrics.themeConfig();
        config.opacity = 100;
        config.background_opacity = 100;
        config.surface_opacity = 100;
        config.foreground_opacity = 100;
        ui.theme.install(config, !catalog.settings.metrics.animation_enabled);
        fonts.applyTheme();
        const action = page.draw(&catalog, &editor, notice);
        try view.end();
        switch (action) {
            .none => continue,
            .reset => {
                editor = page.Editor.init(&catalog);
                notice = statusNotice(catalog.status);
            },
            .recover, .apply => {
                const result = if (action == .recover)
                    store.recoverMalformed(init.gpa, init.io, root, &catalog)
                else blk: {
                    const draft = editor.settings(&catalog) catch {
                        notice = "请先修正强调色，再应用更改。";
                        view.requestRedraw();
                        continue;
                    };
                    break :blk store.commitChanged(init.gpa, init.io, path, catalog.settings, draft);
                };
                result catch |err| {
                    std.log.err("Save appearance: {s}", .{@errorName(err)});
                    notice = "保存失败，请检查配置目录后重试。";
                    if (action == .recover or err == error.MalformedSharedSettings or err == error.UnsupportedSharedSettingsSchema) {
                        if (reload(init.gpa, init.io, root, &catalog, &editor)) |_| {
                            notice = statusNotice(catalog.status) orelse "配置已由其他程序更新。已载入最新外观。";
                        } else |_| {}
                    }
                    view.requestRedraw();
                    continue;
                };
                notice = "外观已保存。";
                publishing.concurrent(init.io, Notifications.publish, .{ &notifications, init.io }) catch {
                    notice = "外观已保存。会话通知不可用，重新打开应用即可生效。";
                };
                reload(init.gpa, init.io, root, &catalog, &editor) catch |err| {
                    std.log.warn("Reload saved appearance: {s}", .{@errorName(err)});
                    notice = "外观已保存，但无法重新读取配置。";
                };
            },
        }
        view.requestRedraw();
    }
}
