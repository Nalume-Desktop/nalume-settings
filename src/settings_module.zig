//! Dual-mode Settings module: works both as a nalume-host plugin
//! (libnalume_settings.so) hosting plugin-registered "settings.pages" tabs
//! alongside the built-in Appearance page, and in standalone mode.
const std = @import("std");
const views = @import("views");
const ui = @import("nalume_ui");
const bus = @import("appearance_bus");
const host_sdk = @import("nalume_host");
const abi = host_sdk.abi;
const page = @import("page.zig");
const HostFonts = @import("host_fonts.zig");
const Waker = @import("waker.zig").Waker;
const store = ui.theme_store;

const max_plugin_pages = 32;
const max_str = 128;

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

const CachedPage = struct {
    id_buf: [max_str]u8 = @splat(0),
    label_buf: [max_str]u8 = @splat(0),
    icon_buf: [max_str]u8 = @splat(0),
    user_data: ?*anyopaque = null,
    on_click: ?*const fn (?*anyopaque, abi.SlotClickButton, abi.SlotAnchor) callconv(.c) void = null,
    render_inline: ?*const fn (?*anyopaque, ?*anyopaque) callconv(.c) bool = null,

    fn idSlice(self: *const CachedPage) []const u8 {
        return std.mem.sliceTo(&self.id_buf, 0);
    }

    fn toUi(self: *const CachedPage) page.PluginPage {
        return .{
            .id = std.mem.sliceTo(&self.id_buf, 0),
            .label = std.mem.sliceTo(&self.label_buf, 0),
            .icon = std.mem.sliceTo(&self.icon_buf, 0),
            .user_data = self.user_data,
            .render_inline = self.render_inline,
        };
    }
};

fn copyBuf(dst: *[max_str]u8, src: []const u8) void {
    @memset(dst, 0);
    const n = @min(src.len, max_str - 1);
    @memcpy(dst[0..n], src[0..n]);
}

fn statusNotice(status: store.Catalog.Status) ?[]const u8 {
    return switch (status) {
        .valid => null,
        .missing_preset => "所选主题不可用。已保留外观参数，可重新选择主题后应用。",
        .malformed => "外观配置已损坏。恢复默认外观将替换损坏的配置。",
        .unsupported => "外观配置版本不受支持，请使用兼容版本的设置程序。",
        .unavailable => "无法读取外观配置，请检查配置文件和目录权限。",
    };
}

pub const SettingsModule = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    manager: *views.Manager,
    waker: Waker,
    root_path: []u8,
    root: std.Io.Dir,
    catalog: store.Catalog,
    editor: page.Editor,
    notice: ?[]const u8 = null,
    view: ?*views.View = null,
    notifications: Notifications,
    publishing: std.Io.Group = .init,
    subscriber: ?*bus.Subscriber = null,
    reload_pending: bool = false,
    last_font_generation: u64 = 0,
    last_slot_generation: u64 = 0,
    cached_pages: [max_plugin_pages]CachedPage = @splat(.{}),
    ui_pages: [max_plugin_pages]page.PluginPage = undefined,
    page_count: usize = 0,
    active_page_buf: [max_str]u8 = @splat(0),
    pending_open: bool = false,
    pending_page_buf: [max_str]u8 = @splat(0),

    pub fn create(
        gpa: std.mem.Allocator,
        io: std.Io,
        manager: *views.Manager,
        env: *const std.process.Environ.Map,
        initial_page: []const u8,
        open_immediately: bool,
    ) !*SettingsModule {
        const self = try gpa.create(SettingsModule);
        errdefer gpa.destroy(self);

        const path = (try ui.config_paths.rootPath(gpa, env)) orelse return error.NoConfigDirectory;
        errdefer gpa.free(path);
        var root = try std.Io.Dir.cwd().createDirPathOpen(io, path, .{});
        errdefer root.close(io);
        try store.initialize(io, root);
        var catalog = try store.load(gpa, io, root);
        errdefer catalog.deinit();

        const waker = Waker.fromFd(manager.waker().fd);
        self.* = .{
            .gpa = gpa,
            .io = io,
            .manager = manager,
            .waker = waker,
            .root_path = path,
            .root = root,
            .catalog = catalog,
            .editor = page.Editor.init(&catalog),
            .notice = statusNotice(catalog.status),
            .notifications = .{ .waker = waker },
        };
        copyBuf(&self.active_page_buf, if (initial_page.len > 0) initial_page else "appearance");

        self.subscriber = bus.Subscriber.create(gpa, io, .{
            .context = &self.notifications,
            .notify = Notifications.wake,
        }) catch null;

        abi.RuntimeC.nalume_runtime_set_settings_host(true);
        self.refreshPluginPages();
        if (open_immediately) {
            try self.openWindow(if (initial_page.len > 0) initial_page else null);
        }
        return self;
    }

    pub fn destroy(self: *SettingsModule) void {
        abi.RuntimeC.nalume_runtime_set_settings_host(false);
        self.publishing.await(self.io) catch {};
        if (self.subscriber) |s| s.destroy();
        self.subscriber = null;
        if (self.view) |v| if (self.manager.hasView(v)) v.deinit();
        self.view = null;
        self.catalog.deinit();
        self.root.close(self.io);
        self.gpa.free(self.root_path);
        const gpa = self.gpa;
        gpa.destroy(self);
    }

    fn activePageSlice(self: *const SettingsModule) []const u8 {
        return std.mem.sliceTo(&self.active_page_buf, 0);
    }

    fn refreshPluginPages(self: *SettingsModule) void {
        const Collector = struct {
            module: *SettingsModule,
            fn visit(item: *const abi.SlotItem, raw: ?*anyopaque) callconv(.c) bool {
                const c_self: *@This() = @ptrCast(@alignCast(raw.?));
                const m = c_self.module;
                if (!item.enabled or m.page_count >= max_plugin_pages) return true;
                var slot = &m.cached_pages[m.page_count];
                copyBuf(&slot.id_buf, std.mem.span(item.id));
                copyBuf(&slot.label_buf, std.mem.span(item.label));
                copyBuf(&slot.icon_buf, std.mem.span(item.icon));
                slot.user_data = item.user_data;
                slot.on_click = item.on_click;
                slot.render_inline = item.render_inline;
                m.ui_pages[m.page_count] = slot.toUi();
                m.page_count += 1;
                return true;
            }
        };
        self.page_count = 0;
        var collector: Collector = .{ .module = self };
        _ = abi.RuntimeC.nalume_runtime_slot_visit("settings.pages", Collector.visit, &collector);
        self.last_slot_generation = abi.RuntimeC.nalume_runtime_slot_generation();
    }

    fn notifyPluginPageActivated(self: *SettingsModule, page_id: []const u8) void {
        for (self.cached_pages[0..self.page_count]) |*p| {
            if (std.mem.eql(u8, p.idSlice(), page_id)) {
                if (p.on_click) |cb| cb(p.user_data, .left, .{});
                return;
            }
        }
    }

    pub fn requestOpen(self: *SettingsModule, page_id: []const u8) void {
        copyBuf(&self.pending_page_buf, page_id);
        self.pending_open = true;
        self.waker.wake();
    }

    pub fn openWindow(self: *SettingsModule, page_id: ?[]const u8) !void {
        self.refreshPluginPages();
        if (page_id) |pid| {
            if (pid.len > 0) {
                copyBuf(&self.active_page_buf, pid);
                self.notifyPluginPageActivated(pid);
            }
        } else {
            self.notifyPluginPageActivated(self.activePageSlice());
        }
        if (self.view) |v| {
            if (self.manager.hasView(v) and v.isOpen()) {
                v.requestRedraw();
                return;
            }
            if (self.manager.hasView(v)) v.deinit();
            self.view = null;
        }
        const v = try self.manager.createWindow(.{
            .title = "Nalume 设置",
            .app_id = "nalume-settings",
            .width = 1080,
            .height = 820,
        });
        v.requestRedraw();
        self.view = v;
    }

    fn reloadCatalog(self: *SettingsModule) !void {
        const next = try store.load(self.gpa, self.io, self.root);
        self.catalog.deinit();
        self.catalog = next;
        self.editor = page.Editor.init(&self.catalog);
    }

    fn redraw(self: *SettingsModule) void {
        if (self.view) |v| if (self.manager.hasView(v)) v.requestRedraw();
    }

    pub fn poll(self: *SettingsModule, now_ms: u64) bool {
        _ = now_ms;
        var changed = false;

        const font_gen = HostFonts.generation();
        if (font_gen != self.last_font_generation) {
            self.last_font_generation = font_gen;
            self.redraw();
            changed = true;
        }

        const slot_gen = abi.RuntimeC.nalume_runtime_slot_generation();
        if (slot_gen != self.last_slot_generation) {
            self.refreshPluginPages();
            self.redraw();
            changed = true;
        }

        var req_buf: [max_str]u8 = @splat(0);
        if (abi.RuntimeC.nalume_runtime_take_open_settings_request(&req_buf, req_buf.len)) {
            const req_page = std.mem.sliceTo(&req_buf, 0);
            self.openWindow(if (req_page.len > 0) req_page else null) catch |err| {
                std.log.warn("nalume-settings openWindow: {s}", .{@errorName(err)});
            };
            changed = true;
        }

        if (abi.RuntimeC.nalume_runtime_take_settings_redraw()) {
            self.redraw();
            changed = true;
        }

        if (self.pending_open) {
            self.pending_open = false;
            const req_page = std.mem.sliceTo(&self.pending_page_buf, 0);
            self.openWindow(if (req_page.len > 0) req_page else null) catch |err| {
                std.log.warn("nalume-settings openWindow: {s}", .{@errorName(err)});
            };
            changed = true;
        }

        if (self.subscriber) |s| self.reload_pending = s.takeChanged() or self.reload_pending;
        if (self.reload_pending and !self.editor.isDirty(&self.catalog)) {
            self.reload_pending = false;
            if (self.reloadCatalog()) |_| {
                self.notice = statusNotice(self.catalog.status);
            } else |err| {
                std.log.warn("Reload appearance: {s}", .{@errorName(err)});
                self.notice = "无法读取最新外观，保留当前设置。";
            }
            self.redraw();
            changed = true;
        }

        if (self.notifications.failed.swap(false, .acq_rel)) {
            self.notice = "外观已保存。会话通知不可用，重新打开应用即可生效。";
            self.redraw();
            changed = true;
        }

        return changed;
    }

    pub fn render(self: *SettingsModule) void {
        const v = self.view orelse return;
        if (!self.manager.hasView(v) or !v.isOpen()) {
            if (self.manager.hasView(v)) v.deinit();
            self.view = null;
            return;
        }
        if (!v.renderReady()) return;

        v.begin() catch return;
        ui.theme.setAppearance(self.catalog.appearance());
        // Keep the editor legible even when the saved global opacity is zero.
        var config = self.catalog.settings.metrics.themeConfig();
        config.opacity = 100;
        config.background_opacity = 100;
        config.surface_opacity = 100;
        config.foreground_opacity = 100;
        ui.theme.install(config, !self.catalog.settings.metrics.animation_enabled);
        HostFonts.applyTheme();

        const draw_res = page.drawWithPages(
            &self.catalog,
            &self.editor,
            self.notice,
            self.ui_pages[0..self.page_count],
            self.activePageSlice(),
        );
        v.end() catch {};

        if (draw_res.selected_appearance) {
            copyBuf(&self.active_page_buf, "appearance");
            v.requestRedraw();
        } else if (draw_res.selected_plugin_index) |idx| {
            if (idx < self.page_count) {
                const pid = self.cached_pages[idx].idSlice();
                copyBuf(&self.active_page_buf, pid);
                if (self.cached_pages[idx].on_click) |cb| {
                    cb(self.cached_pages[idx].user_data, .left, .{});
                }
                v.requestRedraw();
            }
        }

        switch (draw_res.action) {
            .none => {},
            .reset => {
                self.editor = page.Editor.init(&self.catalog);
                self.notice = statusNotice(self.catalog.status);
                v.requestRedraw();
            },
            .recover, .apply => {
                const result = if (draw_res.action == .recover)
                    store.recoverMalformed(self.gpa, self.io, self.root, &self.catalog)
                else blk: {
                    const draft = self.editor.settings(&self.catalog) catch {
                        self.notice = "请先修正强调色，再应用更改。";
                        v.requestRedraw();
                        return;
                    };
                    break :blk store.commitChanged(self.gpa, self.io, self.root_path, self.catalog.settings, draft);
                };
                result catch |err| {
                    std.log.err("Save appearance: {s}", .{@errorName(err)});
                    self.notice = "保存失败，请检查配置目录后重试。";
                    if (draw_res.action == .recover or err == error.MalformedSharedSettings or err == error.UnsupportedSharedSettingsSchema) {
                        if (self.reloadCatalog()) |_| {
                            self.notice = statusNotice(self.catalog.status) orelse "配置已由其他程序更新。已载入最新外观。";
                        } else |_| {}
                    }
                    v.requestRedraw();
                    return;
                };
                self.notice = "外观已保存。";
                self.publishing.concurrent(self.io, Notifications.publish, .{ &self.notifications, self.io }) catch {
                    self.notice = "外观已保存。会话通知不可用，重新打开应用即可生效。";
                };
                self.reloadCatalog() catch |err| {
                    std.log.warn("Reload saved appearance: {s}", .{@errorName(err)});
                    self.notice = "外观已保存，但无法重新读取配置。";
                };
                v.requestRedraw();
            },
        }
    }

    pub fn nextDeadlineMs(self: *const SettingsModule) u64 {
        _ = self;
        return abi.no_deadline;
    }
};

// ============================================================================
// nalume-host Plugin C-ABI Entry (libnalume_settings.so)
// ============================================================================
const PluginWrapper = struct {
    io_threaded: std.Io.Threaded,
    env: std.process.Environ.Map,
    module: *SettingsModule,
};

fn parsePageArg(raw: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (std.mem.startsWith(u8, trimmed, "--page=")) return trimmed["--page=".len..];
    if (std.mem.startsWith(u8, trimmed, "--page ")) return std.mem.trim(u8, trimmed["--page ".len..], " \t");
    if (std.mem.eql(u8, trimmed, "--hidden")) return "";
    return trimmed;
}

fn pluginInit(host: *const abi.HostApi, args_ptr: [*]const u8, args_len: usize) callconv(.c) ?*anyopaque {
    const manager_ptr = host.views_manager orelse return null;
    const manager: *views.Manager = @ptrCast(@alignCast(manager_ptr));
    const gpa = std.heap.c_allocator;

    const wrapper = gpa.create(PluginWrapper) catch return null;
    wrapper.io_threaded = .init(gpa, .{});
    const io = wrapper.io_threaded.io();
    wrapper.env = std.process.Environ.Map.init(gpa);

    if (std.c.getenv("HOME")) |h| wrapper.env.put("HOME", std.mem.span(h)) catch {};
    if (std.c.getenv("XDG_CONFIG_HOME")) |c_dir| wrapper.env.put("XDG_CONFIG_HOME", std.mem.span(c_dir)) catch {};
    if (std.c.getenv("XDG_RUNTIME_DIR")) |r_dir| wrapper.env.put("XDG_RUNTIME_DIR", std.mem.span(r_dir)) catch {};

    const args = args_ptr[0..args_len];
    const hidden = std.mem.eql(u8, std.mem.trim(u8, args, " \t\r\n"), "--hidden");
    const initial_page = parsePageArg(args);

    wrapper.module = SettingsModule.create(gpa, io, manager, &wrapper.env, initial_page, !hidden) catch {
        wrapper.env.deinit();
        wrapper.io_threaded.deinit();
        gpa.destroy(wrapper);
        return null;
    };
    _ = abi.RuntimeC.nalume_runtime_register_plugin(1);
    return wrapper;
}

fn pluginActivate(raw: *anyopaque, args_ptr: [*]const u8, args_len: usize) callconv(.c) void {
    const wrapper: *PluginWrapper = @ptrCast(@alignCast(raw));
    const page_id = parsePageArg(args_ptr[0..args_len]);
    wrapper.module.requestOpen(page_id);
}

fn pluginPoll(raw: *anyopaque, now_ms: u64) callconv(.c) bool {
    const wrapper: *PluginWrapper = @ptrCast(@alignCast(raw));
    return wrapper.module.poll(now_ms);
}

fn pluginRender(raw: *anyopaque) callconv(.c) void {
    const wrapper: *PluginWrapper = @ptrCast(@alignCast(raw));
    wrapper.module.render();
}

fn pluginNextDeadline(raw: *anyopaque) callconv(.c) u64 {
    const wrapper: *PluginWrapper = @ptrCast(@alignCast(raw));
    return wrapper.module.nextDeadlineMs();
}

fn pluginDeinit(raw: *anyopaque) callconv(.c) void {
    const wrapper: *PluginWrapper = @ptrCast(@alignCast(raw));
    const gpa = std.heap.c_allocator;
    wrapper.module.destroy();
    wrapper.env.deinit();
    wrapper.io_threaded.deinit();
    _ = abi.RuntimeC.nalume_runtime_register_plugin(-1);
    gpa.destroy(wrapper);
}

pub export const nalume_plugin_descriptor: abi.PluginDescriptor = .{
    .abi_hash = abi.current_abi_hash,
    .name = "nalume-settings",
    .init = pluginInit,
    .poll = pluginPoll,
    .render = pluginRender,
    .next_deadline_ms = pluginNextDeadline,
    .deinit = pluginDeinit,
    .activate = pluginActivate,
};
