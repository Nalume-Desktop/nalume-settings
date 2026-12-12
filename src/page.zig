//! Single-page editor for the appearance shared by Nalume applications.
const std = @import("std");
const dvui = @import("dvui");
const ui = @import("nalume_ui");
const widgets = ui.components;
const theme = ui.theme;
const store = ui.theme_store;

pub const Editor = struct {
    source: store.Source,
    selected: usize,
    dynamic: store.DynamicSettings,
    variant_index: usize,
    metrics: store.Metrics,
    custom_accent: bool,
    color_input: [16]u8,

    pub fn init(catalog: *const store.Catalog) Editor {
        var editor: Editor = .{
            .source = catalog.settings.source,
            .selected = catalog.selected,
            .dynamic = catalog.settings.dynamic,
            .variant_index = catalog.settings.dynamic.variant.index(),
            .metrics = catalog.settings.metrics,
            .custom_accent = catalog.settings.accent != null,
            .color_input = @splat(0),
        };
        const default_accent = if (catalog.settings.source == .wallpaper)
            catalog.wallpaper_seed orelse ui.dynamic_theme.default_seed
        else
            colorHex(catalog.entries[catalog.selected].appearance.palette.accent);
        editor.setColor(catalog.settings.accent orelse default_accent);
        return editor;
    }

    fn setColor(self: *Editor, color: u24) void {
        @memset(&self.color_input, 0);
        _ = std.fmt.bufPrint(&self.color_input, "#{X:0>6}", .{color}) catch unreachable;
    }

    pub fn isDirty(self: *const Editor, catalog: *const store.Catalog) bool {
        const draft = self.settings(catalog) catch return true;
        return draft.source != catalog.settings.source or
            (draft.source == .preset and self.selected != catalog.selected) or
            !std.meta.eql(draft.dynamic, catalog.settings.dynamic) or
            draft.accent != catalog.settings.accent or
            !std.meta.eql(draft.metrics, catalog.settings.metrics);
    }

    pub fn settings(self: *const Editor, catalog: *const store.Catalog) !store.Settings {
        var dynamic = self.dynamic;
        dynamic.variant = ui.dynamic_theme.Variant.fromIndex(self.variant_index);
        return .{
            .source = self.source,
            .theme = catalog.entries[self.selected].id,
            .accent = if (self.custom_accent) try parseColor(std.mem.sliceTo(&self.color_input, 0)) else null,
            .dynamic = dynamic,
            .metrics = self.metrics,
        };
    }
};

fn parseColor(text: []const u8) !u24 {
    const digits = if (std.mem.startsWith(u8, text, "#")) text[1..] else text;
    if (digits.len != 6) return error.InvalidAccent;
    for (digits) |ch| if (!std.ascii.isHex(ch)) return error.InvalidAccent;
    return std.fmt.parseInt(u24, digits, 16);
}

fn colorHex(color: dvui.Color) u24 {
    return (@as(u24, color.r) << 16) | (@as(u24, color.g) << 8) | color.b;
}

fn rgb(color: u24) dvui.Color {
    return .{ .r = @truncate(color >> 16), .g = @truncate(color >> 8), .b = @truncate(color) };
}

pub const Action = enum { none, reset, apply, recover };

pub const PluginPage = struct {
    id: []const u8,
    label: []const u8,
    icon: []const u8,
    user_data: ?*anyopaque = null,
    render_inline: ?*const fn (user_data: ?*anyopaque, dvui_window: ?*anyopaque) callconv(.c) bool = null,
};

pub const DrawResult = struct {
    action: Action = .none,
    selected_plugin_index: ?usize = null,
    selected_appearance: bool = false,
};

fn pageIcon(icon_name: []const u8) []const u8 {
    if (std.mem.eql(u8, icon_name, "image") or std.mem.eql(u8, icon_name, "wallpaper")) return dvui.entypo.image;
    if (std.mem.eql(u8, icon_name, "desktop")) return dvui.entypo.tv;
    if (std.mem.eql(u8, icon_name, "bell")) return dvui.entypo.bell;
    if (std.mem.eql(u8, icon_name, "network")) return dvui.entypo.network;
    if (std.mem.eql(u8, icon_name, "sound") or std.mem.eql(u8, icon_name, "audio")) return dvui.entypo.sound;
    return dvui.entypo.cog;
}

pub fn draw(catalog: *const store.Catalog, editor: *Editor, notice: ?[]const u8) Action {
    return drawWithPages(catalog, editor, notice, &.{}, "appearance").action;
}

pub fn drawWithPages(
    catalog: *const store.Catalog,
    editor: *Editor,
    notice: ?[]const u8,
    plugin_pages: []const PluginPage,
    active_page_id: []const u8,
) DrawResult {
    var result: DrawResult = .{};
    const space = ui.design.Space;
    var active_plugin: ?PluginPage = null;
    var has_wallpaper = false;
    for (plugin_pages) |p| {
        if (std.mem.eql(u8, p.id, "wallpaper")) {
            has_wallpaper = true;
        }
        if (std.mem.eql(u8, p.id, active_page_id)) {
            active_plugin = p;
        }
    }
    const showing_appearance = active_plugin == null;

    var page = dvui.box(@src(), .{ .dir = .horizontal, .num_packed_expanded = 1 }, .{ .expand = .both, .padding = .all(space.card), .background = true, .color_fill = .{ .color = theme.colors.background } });
    defer page.deinit();
    {
        const sidebar_width = if (page.data().contentRect().w < ui.design.Size.module_breakpoint) @as(f32, 96) else ui.design.Size.sidebar;
        const inner_width = sidebar_width - 2 * space.medium;
        var navigation = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .vertical, .min_size_content = .{ .w = inner_width }, .max_size_content = .width(inner_width), .padding = .all(space.medium), .margin = .{ .w = space.card }, .background = true, .color_fill = .{ .color = theme.colors.sidebar }, .corners = .all(theme.radii.surface), .role = .tab_list, .label = .{ .text = "设置分类" } });
        defer navigation.deinit();
        var focus = dvui.focusGroup(@src(), .{ .nav_key_dir = .vertical, .wrap = true }, .{ .role = .none });
        defer focus.deinit();
        if (widgets.tab(@src(), "外观", showing_appearance, .{ .icon = dvui.entypo.cog, .align_x = 0, .inactive_fill = theme.colors.sidebar }, .{ .min_size_content = .{ .h = 40 }, .padding = .{ .x = 12, .w = 12 }, .margin = .{ .h = 6 }, .tag = "appearance-tab" })) {
            result.selected_appearance = true;
        }
        for (plugin_pages, 0..) |p, i| {
            const is_selected = active_plugin != null and std.mem.eql(u8, active_plugin.?.id, p.id);
            if (widgets.tab(@src(), p.label, is_selected, .{ .icon = pageIcon(p.icon), .align_x = 0, .inactive_fill = theme.colors.sidebar }, .{ .id_extra = i + 1, .min_size_content = .{ .h = 40 }, .padding = .{ .x = 12, .w = 12 }, .margin = .{ .h = 6 } })) {
                result.selected_plugin_index = i;
            }
        }
    }
    var pane = dvui.box(@src(), .{ .dir = .vertical, .num_packed_expanded = 1 }, .{ .expand = .both, .padding = .{}, .margin = .{} });
    defer pane.deinit();
    if (active_plugin) |p| {
        if (p.render_inline) |render_fn| {
            _ = render_fn(p.user_data, dvui.currentWindow());
        } else {
            widgets.pageTitle(@src(), p.label, .{ .expand = .horizontal, .margin = .{ .h = space.medium } });
            widgets.caption(@src(), "该插件未提供内嵌设置界面。", .{ .expand = .horizontal });
        }
        return result;
    }
    widgets.pageTitle(@src(), "外观", .{ .expand = .horizontal, .margin = .{ .h = space.medium }, .tag = "外观" });
    // Pack the footer against the bottom first. The scroll viewport gets only
    // the space remaining between the heading and the measured buttons.
    result.action = footer(catalog, editor);
    var scroll = dvui.scrollArea(@src(), .{ .horizontal = .none, .vertical = .auto, .vertical_bar = .auto_overlay }, .{ .expand = .both, .padding = .{}, .border = .{}, .background = false, .tag = "appearance-scroll" });
    defer scroll.deinit();
    appearanceCards(catalog, editor, notice, has_wallpaper);
    return result;
}

fn footer(catalog: *const store.Catalog, editor: *const Editor) Action {
    const space = ui.design.Space;
    var actions = dvui.box(@src(), .{ .dir = .horizontal }, .{ .gravity_x = 1, .gravity_y = 1, .margin = .{ .y = space.medium }, .padding = .{} });
    defer actions.deinit();
    const dirty = editor.isDirty(catalog);
    if (widgets.button(@src(), "撤销更改", .{ .enabled = dirty }, .{ .margin = .{ .w = space.small }, .tag = "撤销更改" })) return .reset;
    if (catalog.status == .malformed) {
        if (widgets.button(@src(), "恢复默认外观", .{ .tone = .primary }, .{ .tag = "恢复默认外观" })) return .recover;
    } else {
        const can_apply = switch (catalog.status) {
            .valid => dirty,
            .missing_preset => true,
            else => false,
        } and (editor.settings(catalog) catch null) != null;
        if (widgets.button(@src(), "应用", .{ .tone = .primary, .enabled = can_apply }, .{ .tag = "应用" })) return .apply;
    }
    return .none;
}

fn appearanceCards(catalog: *const store.Catalog, editor: *Editor, notice: ?[]const u8, has_wallpaper: bool) void {
    const space = ui.design.Space;
    const two_column_min_width: f32 = 400;
    if (notice) |message| widgets.caption(@src(), message, .{ .expand = .horizontal, .margin = .{ .h = space.small } });
    {
        var card = ui.settings.card(@src(), .{ .expand = .horizontal, .margin = .{ .h = space.medium } });
        defer card.deinit();
        widgets.sectionTitle(@src(), "主题与配色", .{ .margin = .{ .h = space.small } });
        if (has_wallpaper) {
            if (widgets.switchRow(@src(), "跟随壁纸动态配色", editor.source == .wallpaper, true, .{ .margin = .{ .h = space.small }, .tag = "follow-wallpaper-switch" })) |follow| {
                editor.source = if (follow) .wallpaper else .preset;
                if (!editor.custom_accent) {
                    const default_accent = if (follow)
                        catalog.wallpaper_seed orelse ui.dynamic_theme.default_seed
                    else
                        colorHex(catalog.entries[editor.selected].appearance.palette.accent);
                    editor.setColor(default_accent);
                }
            }
        }
        const wallpaper_mode = has_wallpaper and editor.source == .wallpaper;
        if (!has_wallpaper and editor.source == .wallpaper) {
            widgets.caption(@src(), "当前配置为跟随壁纸动态配色（未加载壁纸插件）；切换主题方案可改为预设主题。", .{ .expand = .horizontal, .margin = .{ .h = space.small } });
        }
        const preset_palette = catalog.entries[editor.selected].appearance.palette;
        if (wallpaper_mode) {
            if (widgets.switchRow(@src(), "深色模式", editor.dynamic.dark, true, .{ .margin = .{ .h = space.small }, .tag = "dynamic-dark-switch" })) |dark| {
                editor.dynamic.dark = dark;
            }
            _ = widgets.select(@src(), ui.dynamic_theme.variant_names, &editor.variant_index, .{ .expand = .horizontal, .label = .{ .text = "动态风格" }, .tag = "dynamic-variant-select" });
        } else {
            if (widgets.select(@src(), catalog.names, &editor.selected, .{ .expand = .horizontal, .label = .{ .text = "主题方案" } })) {
                editor.source = .preset;
                if (!editor.custom_accent) {
                    editor.setColor(colorHex(catalog.entries[editor.selected].appearance.palette.accent));
                }
            }
        }
        const default_color = if (wallpaper_mode)
            catalog.wallpaper_seed orelse ui.dynamic_theme.default_seed
        else
            colorHex(preset_palette.accent);
        const accent_label = if (wallpaper_mode) "自定义种子色" else "自定义强调色";
        if (widgets.switchRow(@src(), accent_label, editor.custom_accent, true, .{ .margin = .{ .y = space.small } })) |enabled| {
            editor.custom_accent = enabled;
            if (enabled) editor.setColor(default_color);
        }
        if (editor.custom_accent) {
            if (widgets.disclosure(@src(), "色彩选择器", null, .{ .tag = "picker-toggle" })) {
                var hsv = dvui.Color.HSV.fromColor(rgb(parseColor(std.mem.sliceTo(&editor.color_input, 0)) catch default_color));
                if (dvui.colorPicker(@src(), .{ .hsv = &hsv, .hex_text_entry = false }, .{ .min_size_content = .{ .w = 96, .h = 96 }, .tag = "accent-picker" })) editor.setColor(colorHex(hsv.toColor()));
            }
            _ = widgets.textEntry(@src(), .{ .buffer = &editor.color_input, .placeholder = "#RRGGBB" }, .{ .expand = .horizontal, .label = .{ .text = "强调色（十六进制）" } });
            if (parseColor(std.mem.sliceTo(&editor.color_input, 0))) |_| {} else |_| {
                widgets.caption(@src(), "请输入六位十六进制颜色，例如 #88DBB3。", .{ .expand = .horizontal });
            }
        }
        const active_color = if (editor.custom_accent) parseColor(std.mem.sliceTo(&editor.color_input, 0)) catch default_color else default_color;
        const preview_palette = if (wallpaper_mode)
            ui.dynamic_theme.appearanceFromSeed(
                active_color,
                ui.dynamic_theme.Variant.fromIndex(editor.variant_index),
                editor.dynamic.dark,
                editor.dynamic.contrastLevel(),
            ).palette
        else
            preset_palette;
        preview(preview_palette, if (wallpaper_mode) colorHex(preview_palette.accent) else active_color);
    }
    {
        const wide = dvui.parentGet().data().contentRect().w >= two_column_min_width;
        var columns = dvui.box(@src(), .{ .dir = if (wide) .horizontal else .vertical, .equal_space = wide }, .{ .expand = .horizontal, .margin = .{ .h = space.medium }, .padding = .{} });
        defer columns.deinit();
        const gap = space.medium;
        {
            var card = ui.settings.card(@src(), .{ .expand = if (wide) .both else .horizontal, .margin = if (wide) .{ .w = gap / 2 } else .{ .h = gap }, .tag = "opacity-card" });
            defer card.deinit();
            widgets.sectionTitle(@src(), "不透明度", .{ .margin = .{ .h = space.small } });
            metric(@src(), "整体", &editor.metrics.opacity, 100, "%");
            metric(@src(), "背景", &editor.metrics.background_opacity, 100, "%");
            metric(@src(), "表面", &editor.metrics.surface_opacity, 100, "%");
            metric(@src(), "前景", &editor.metrics.foreground_opacity, 100, "%");
        }
        {
            var card = ui.settings.card(@src(), .{ .expand = if (wide) .both else .horizontal, .margin = if (wide) .{ .x = gap / 2 } else .{}, .tag = "radius-card" });
            defer card.deinit();
            widgets.sectionTitle(@src(), "圆角", .{ .margin = .{ .h = space.small } });
            metric(@src(), "窗口", &editor.metrics.window_corner_radius, 128, " px");
            metric(@src(), "表面", &editor.metrics.surface_corner_radius, 128, " px");
            metric(@src(), "控件", &editor.metrics.control_corner_radius, 128, " px");
            metric(@src(), "弹出菜单", &editor.metrics.popup_corner_radius, 128, " px");
            metric(@src(), "工具提示", &editor.metrics.tooltip_corner_radius, 128, " px");
        }
    }
    {
        var card = ui.settings.card(@src(), .{ .expand = .horizontal });
        defer card.deinit();
        widgets.sectionTitle(@src(), "动效", .{ .margin = .{ .h = space.small } });
        if (widgets.switchRow(@src(), "启用动画", editor.metrics.animation_enabled, true, .{})) |value| editor.metrics.animation_enabled = value;
    }
}

fn preview(palette: ui.design.Palette, accent: u24) void {
    const space = ui.design.Space;
    var row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .padding = .all(space.medium), .margin = .{ .y = space.small }, .background = true, .color_fill = .{ .color = palette.raised }, .corners = .all(theme.radii.control) });
    defer row.deinit();
    widgets.text(@src(), "配色预览", palette.text, .{ .expand = .horizontal, .gravity_y = 0.5 });
    for ([_]dvui.Color{ palette.background, palette.raised, palette.text, rgb(accent) }, 0..) |swatch, i| {
        var chip = dvui.box(@src(), .{}, .{ .id_extra = i, .role = .none, .min_size_content = .all(20), .corners = .all(10), .border = .all(1), .color_border = .{ .color = palette.border }, .background = true, .color_fill = .{ .color = swatch }, .margin = .{ .x = space.tiny } });
        chip.deinit();
    }
}

fn metric(src: std.builtin.SourceLocation, label: []const u8, value: *u32, max: u32, comptime suffix: []const u8) void {
    var group = dvui.box(src, .{ .dir = .vertical }, .{ .expand = .horizontal, .padding = .{}, .margin = .{} });
    defer group.deinit();
    {
        var heading = dvui.box(@src(), .{ .dir = .horizontal, .num_packed_expanded = 1 }, .{ .expand = .horizontal, .padding = .{}, .margin = .{} });
        defer heading.deinit();
        widgets.fieldLabel(@src(), label, .{ .expand = .horizontal });
        var buf: [16]u8 = undefined;
        const reading = std.fmt.bufPrint(&buf, "{d}{s}", .{ value.*, suffix }) catch unreachable;
        widgets.caption(@src(), reading, .{ .gravity_y = 0.5 });
    }
    var number: f32 = @floatFromInt(value.*);
    if (widgets.slider(@src(), "{d:.0}" ++ suffix, .{ .value = &number, .min = 0, .max = @floatFromInt(max), .interval = 1 }, .{ .expand = .horizontal, .label = .{ .text = label } })) {
        value.* = @intFromFloat(@round(number));
    }
}

test "accent editor accepts six RGB digits and rejects ambiguous input" {
    for ([_][]const u8{ "#00aBef", "00ABEF" }) |text| try std.testing.expectEqual(@as(u24, 0x00abef), try parseColor(text));
    for ([_][]const u8{ "", "#fff", "#aabbccdd", "A_BBCC", "+12345", "ff00g0" }) |text| try std.testing.expectError(error.InvalidAccent, parseColor(text));
    try std.testing.expectEqual(@as(u24, 0xaa00ef), colorHex(rgb(0xaa00ef)));
}

test "Chinese appearance controls keep the draft isolated until apply" {
    const Harness = struct {
        var catalog: store.Catalog = undefined;
        var editor: Editor = undefined;
        var action: Action = .none;

        fn frame() !dvui.App.Result {
            theme.setAppearance(catalog.appearance());
            theme.install(.{}, false);
            const result = draw(&catalog, &editor, null);
            if (result != .none) action = result;
            return .ok;
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try store.initialize(std.testing.io, tmp.dir);
    Harness.catalog = try store.load(std.testing.allocator, std.testing.io, tmp.dir);
    defer Harness.catalog.deinit();
    Harness.editor = Editor.init(&Harness.catalog);
    try std.testing.expect(!Harness.editor.isDirty(&Harness.catalog));
    Harness.editor.custom_accent = true;
    Harness.editor.setColor(0x123456);
    Harness.editor.metrics.popup_corner_radius = 128;
    Harness.editor.metrics.animation_enabled = false;
    for ([_]dvui.Size{
        .{ .w = 400, .h = 480 },
        .{ .w = 720, .h = 480 },
        .{ .w = 720, .h = 780 },
        .{ .w = 1280, .h = 480 },
    }) |size| {
        var layout_window = try dvui.testing.init(.{ .window_size = size });
        defer layout_window.deinit();
        try dvui.testing.settle(Harness.frame);
        for ([_]bool{ false, true }) |open_picker| {
            if (open_picker) {
                try dvui.testing.moveTo("picker-toggle");
                try dvui.testing.click(.left);
                try dvui.testing.settle(Harness.frame);
                try dvui.testing.expectVisible("accent-picker");
            } else try std.testing.expect(dvui.tagGet("accent-picker") == null);
            const tab = (try dvui.testing.tagGet("appearance-tab")).rect;
            const scroll = (try dvui.testing.tagGet("appearance-scroll")).rect;
            const opacity = (try dvui.testing.tagGet("opacity-card")).rect;
            const radius = (try dvui.testing.tagGet("radius-card")).rect;
            const undo = (try dvui.testing.tagGet("撤销更改")).rect;
            const apply = (try dvui.testing.tagGet("应用")).rect;
            try std.testing.expect(tab.x + tab.w <= scroll.x);
            if (size.w == 400) {
                try std.testing.expect(opacity.y + opacity.h <= radius.y + 1);
            } else {
                try std.testing.expect(opacity.x + opacity.w <= radius.x + 1);
                try std.testing.expectApproxEqAbs(opacity.y, radius.y, 1);
            }
            const viewport = dvui.windowRectPixels();
            const inset = ui.design.Space.card * layout_window.window.natural_scale;
            for ([_][]const u8{ "撤销更改", "应用" }) |tag| {
                const button = try dvui.testing.tagGet(tag);
                try std.testing.expect(button.visible and button.rect.w > 0 and button.rect.h > 0);
                try std.testing.expect(button.rect.x >= viewport.x and button.rect.y >= viewport.y);
                try std.testing.expect(button.rect.x + button.rect.w <= viewport.w + 1);
                try std.testing.expectApproxEqAbs(viewport.h - inset, button.rect.y + button.rect.h, 1);
            }
            try std.testing.expect(scroll.h > 0 and scroll.y + scroll.h <= undo.y + 1);
            try std.testing.expect(undo.x + undo.w <= apply.x + 1);
            try std.testing.expectApproxEqAbs(viewport.w - inset, apply.x + apply.w, 1);
        }
    }
    var window = try dvui.testing.init(.{ .window_size = .{ .w = 720, .h = 780 } });
    defer window.deinit();
    try dvui.testing.settle(Harness.frame);
    try std.testing.expect(dvui.tagGet("外观") != null);
    try std.testing.expect(dvui.tagGet("撤销更改") != null);
    try dvui.testing.moveTo("应用");
    try dvui.testing.click(.left);
    try dvui.testing.settle(Harness.frame);
    try std.testing.expectEqual(Action.apply, Harness.action);
    const draft = try Harness.editor.settings(&Harness.catalog);
    try std.testing.expectEqual(@as(?u24, 0x123456), draft.accent);
    try std.testing.expectEqual(@as(u32, 128), draft.metrics.popup_corner_radius);
    try std.testing.expect(!draft.metrics.animation_enabled);
    try std.testing.expectEqual(@as(?u24, null), Harness.catalog.settings.accent);
    Harness.editor.setColor(0xABCDEF);
    Harness.editor.color_input[4] = 'G';
    Harness.action = .none;
    try dvui.testing.settle(Harness.frame);
    try dvui.testing.click(.left);
    try dvui.testing.settle(Harness.frame);
    try std.testing.expectEqual(Action.none, Harness.action);
    try dvui.testing.moveTo("撤销更改");
    try dvui.testing.click(.left);
    try dvui.testing.settle(Harness.frame);
    try std.testing.expectEqual(Action.reset, Harness.action);

    // A valid draft must never enable ordinary writes for read-only files.
    Harness.editor.setColor(0x123456);
    for ([_]store.Catalog.Status{ .unavailable, .unsupported }) |status| {
        Harness.catalog.status = status;
        Harness.action = .none;
        try dvui.testing.settle(Harness.frame);
        try std.testing.expect(dvui.tagGet("恢复默认外观") == null);
        try dvui.testing.moveTo("应用");
        try dvui.testing.click(.left);
        try dvui.testing.settle(Harness.frame);
        try std.testing.expectEqual(Action.none, Harness.action);
    }
    // Showing a fallback is clean for live reload; Apply explicitly adopts it.
    Harness.catalog.status = .missing_preset;
    Harness.catalog.settings.theme = "removed-preset";
    Harness.editor = Editor.init(&Harness.catalog);
    try std.testing.expect(!Harness.editor.isDirty(&Harness.catalog));
    try std.testing.expectEqualStrings(Harness.catalog.entries[Harness.catalog.selected].id, (try Harness.editor.settings(&Harness.catalog)).theme);
    try dvui.testing.settle(Harness.frame);
    try dvui.testing.moveTo("应用");
    try dvui.testing.click(.left);
    try dvui.testing.settle(Harness.frame);
    try std.testing.expectEqual(Action.apply, Harness.action);

    Harness.catalog.status = .malformed;
    Harness.editor = Editor.init(&Harness.catalog);
    Harness.action = .none;
    try dvui.testing.settle(Harness.frame);
    try std.testing.expect(dvui.tagGet("应用") == null);
    try dvui.testing.moveTo("恢复默认外观");
    try dvui.testing.click(.left);
    try dvui.testing.settle(Harness.frame);
    try std.testing.expectEqual(Action.recover, Harness.action);
}

test "wallpaper color sync control is shown only when wallpaper plugin page is registered" {
    const Harness = struct {
        var catalog: store.Catalog = undefined;
        var editor: Editor = undefined;
        var pages: []const PluginPage = &.{};

        fn frame() !dvui.App.Result {
            theme.setAppearance(catalog.appearance());
            theme.install(.{}, false);
            _ = drawWithPages(&catalog, &editor, null, pages, "appearance");
            return .ok;
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try store.initialize(std.testing.io, tmp.dir);
    Harness.catalog = try store.load(std.testing.allocator, std.testing.io, tmp.dir);
    defer Harness.catalog.deinit();
    Harness.editor = Editor.init(&Harness.catalog);

    var window = try dvui.testing.init(.{ .window_size = .{ .w = 800, .h = 720 } });
    defer window.deinit();

    Harness.pages = &.{};
    try dvui.testing.settle(Harness.frame);
    try std.testing.expect(dvui.tagGet("follow-wallpaper-switch") == null);

    const wp_pages = [_]PluginPage{.{ .id = "wallpaper", .label = "壁纸", .icon = "image" }};
    Harness.pages = &wp_pages;
    try dvui.testing.settle(Harness.frame);
    try std.testing.expect(dvui.tagGet("follow-wallpaper-switch") != null);
}
