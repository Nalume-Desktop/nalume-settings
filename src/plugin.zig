//! Shared-library entry point for libnalume_settings.so.
pub const module = @import("settings_module.zig");

comptime {
    _ = &module.nalume_plugin_descriptor;
}
