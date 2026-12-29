//! The Win32 application. The core talks to the apprt through this.
const App = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const apprt = @import("../../apprt.zig");
const cli = @import("../../cli.zig");
const configpkg = @import("../../config.zig");
const Config = configpkg.Config;
const CoreApp = @import("../../App.zig");
const windows = @import("../../os/main.zig").windows;
const user32 = windows.exp.user32;
const Surface = @import("Surface.zig");
const link = @import("link.zig");
const theme = @import("theme.zig");

const log = std.log.scoped(.win32);

/// Posted to the window to run a tick of the core app.
pub const WM_WAKEUP = windows.WM_APP;

/// Posted to the window when the user wants to close it. This may ask first.
pub const WM_CLOSE_REQUEST = windows.WM_APP + 1;

/// Posted to the window to close it because its shell has exited.
pub const WM_SHELL_EXITED = windows.WM_APP + 2;

/// Posted to the window to ask the user about a clipboard request.
pub const WM_CONFIRM_CLIPBOARD = windows.WM_APP + 3;

/// Posted to the window to read the configuration again.
pub const WM_RELOAD_CONFIG = windows.WM_APP + 4;

/// Posted to the window to show the errors in the configuration.
pub const WM_CONFIG_ERRORS = windows.WM_APP + 5;

/// Posted to the window to follow a change of the configuration or of Windows
/// between light and dark.
pub const WM_SYNC_COLOR_SCHEME = windows.WM_APP + 6;

core_app: *CoreApp,

/// The app configuration. The core reads this directly for app-scoped
/// keybindings.
config: Config,

/// Why the configuration couldn't be read, until the user has seen it. This
/// isn't in `config`, because that is still the old one then.
load_error: ?cli.Diagnostic = null,

/// What Windows uses for apps. The configuration can overrule this.
system_color_scheme: apprt.ColorScheme,

/// The window that receives our wakeups. Only written while no other thread
/// can call `wakeup`.
hwnd: ?windows.HWND = null,

/// True while a wakeup is posted but not handled, so that a flood of them
/// doesn't fill the message queue and starve input and painting.
wakeup_pending: std.atomic.Value(bool) = .init(false),

pub fn init(
    self: *App,
    core_app: *CoreApp,

    // Required by the apprt interface but we don't use it.
    opts: struct {},
) !void {
    _ = opts;

    self.* = .{
        .core_app = core_app,
        .config = try Config.load(core_app.alloc),
        .system_color_scheme = theme.system(),
    };
    if (self.config._unreadable_file) |path| self.setLoadError("can't read {s}", .{path});
}

pub fn run(self: *App) !void {
    // A new surface starts with the color scheme that the core app has.
    self.syncColorScheme();

    const alloc = self.core_app.alloc;
    const surface = try alloc.create(Surface);
    defer alloc.destroy(surface);
    try surface.init(self);

    // The surface must not outlive this function even if the loop ends
    // without the window having been destroyed.
    defer if (self.hwnd) |hwnd| {
        _ = user32.DestroyWindow(hwnd);
    };

    _ = user32.ShowWindow(surface.hwnd, windows.SW_SHOWDEFAULT);

    // The core assumes that a new surface is focused, but the window may have
    // been opened in the background.
    if (user32.GetFocus() != surface.hwnd) surface.focusChanged(false);

    self.reportConfigErrors();

    // This ends once the window is destroyed, which also deinitializes the
    // surface.
    var msg: windows.MSG = undefined;
    while (true) switch (user32.GetMessageW(&msg, null, 0, 0)) {
        0 => return,
        -1 => return windows.unexpectedError(windows.GetLastError()),
        else => {
            // This queues the characters that a key types. It has to be before
            // the dispatch because the surface takes them when it handles the
            // key.
            _ = user32.TranslateMessage(&msg);
            _ = user32.DispatchMessageW(&msg);
        },
    };
}

pub fn terminate(self: *App) void {
    self.clearLoadError();
    self.config.deinit();
}

/// Called by CoreApp to wake up the event loop. This is called from any
/// thread.
pub fn wakeup(self: *App) void {
    const hwnd = self.hwnd orelse return;
    if (self.wakeup_pending.swap(true, .acq_rel)) return;
    if (!user32.PostMessageW(hwnd, WM_WAKEUP, 0, 0).toBool()) {
        self.wakeup_pending.store(false, .release);
        log.warn("failed to post wakeup err={}", .{windows.GetLastError()});
    }
}

/// Handle a wakeup on the UI thread.
pub fn tick(self: *App) void {
    // This must be before the tick so that anything queued while we're
    // ticking posts a new wakeup.
    self.wakeup_pending.store(false, .release);
    self.core_app.tick() catch |err| {
        log.err("error in app tick err={}", .{err});

        // The tick stops at the first error, so come back for the rest.
        self.wakeup();
    };
}

/// Apply the configuration again, after reading it again unless this is a soft
/// reload. If this fails, the old configuration is kept and the user is told.
pub fn reloadConfig(self: *App, target: apprt.Target, soft: bool) void {
    self.tryReloadConfig(target, soft) catch |err| {
        // The reason is set already if it is a file.
        if (err != error.UnreadableFile)
            self.setLoadError("failed to reload the configuration: {t}", .{err});
        self.reportConfigErrors();
    };
}

fn tryReloadConfig(self: *App, target: apprt.Target, soft: bool) !void {
    var loaded: ?Config = if (soft) null else try Config.load(self.core_app.alloc);
    defer if (loaded) |*config| config.deinit();
    if (loaded) |*config| {
        if (config._unreadable_file) |path| {
            self.setLoadError("can't read {s}", .{path});
            return error.UnreadableFile;
        }
        self.clearLoadError();
    }
    const config = if (loaded) |*config| config else &self.config;
    const old_errors = self.configErrors().len;

    // For the app, this comes back to us as `config_change`.
    switch (target) {
        .app => try self.core_app.updateConfig(self, config),
        .surface => |surface| try surface.updateConfig(config),
    }

    // A soft reload is for a new color scheme. That only adds errors if the
    // theme for it has some, and the user has seen the others.
    if (!soft or self.configErrors().len > old_errors) self.reportConfigErrors();
}

/// Keep a copy of the new configuration, which may be the one we have.
fn configChanged(self: *App, new: *const Config) Allocator.Error!void {
    const copy = try new.clone(self.core_app.alloc);
    self.config.deinit();
    self.config = copy;
    self.requestColorSchemeSync();
}

/// Windows may have changed between light and dark. This is called while the
/// sender of the message waits, so only look at what changed here.
pub fn systemColorSchemeChanged(self: *App) void {
    const scheme = theme.system();
    if (scheme == self.system_color_scheme) return;
    self.system_color_scheme = scheme;
    self.requestColorSchemeSync();
}

fn requestColorSchemeSync(self: *App) void {
    // Before there is a window, `run` does this.
    const hwnd = self.hwnd orelse return;
    if (!user32.PostMessageW(hwnd, WM_SYNC_COLOR_SCHEME, 0, 0).toBool()) {
        log.warn("failed to post color scheme err={}", .{windows.GetLastError()});
    }
}

pub fn colorScheme(self: *const App) apprt.ColorScheme {
    return theme.effective(&self.config, self.system_color_scheme);
}

/// Tell the core and the title bars about the color scheme. The core reloads
/// the configuration if it changed, which requests this once more.
pub fn syncColorScheme(self: *App) void {
    const scheme = self.colorScheme();
    self.core_app.colorSchemeEvent(self, scheme) catch |err| {
        log.warn("error updating the color scheme of the app err={}", .{err});
    };
    for (self.core_app.surfaces.items) |surface| {
        surface.core().colorSchemeCallback(scheme) catch |err| {
            log.warn("error updating the color scheme of the surface err={}", .{err});
        };
        surface.setColorScheme(scheme);
    }
}

fn setLoadError(self: *App, comptime fmt: []const u8, args: anytype) void {
    self.clearLoadError();
    const text = self.core_app.alloc.printSentinel(fmt, args, 0) catch |err| {
        log.err("failed to keep a configuration error err={}", .{err});
        return;
    };
    self.load_error = .{ .message = text };
}

/// Forget why the configuration couldn't be read.
pub fn clearLoadError(self: *App) void {
    if (self.load_error) |err| self.core_app.alloc.free(err.message);
    self.load_error = null;
}

/// What to tell the user about the configuration. If it couldn't be read, the
/// errors in the one that is in use don't matter.
pub fn configErrors(self: *const App) []const cli.Diagnostic {
    if (self.load_error) |*err| return err[0..1];
    return self.config._diagnostics.items();
}

/// Log the errors in the configuration, if any, and show them to the user.
fn reportConfigErrors(self: *App) void {
    const errors = self.configErrors();
    if (errors.len == 0) return;
    for (errors) |*err| log.warn("configuration error: {f}", .{err.*});
    for (self.core_app.surfaces.items) |surface| surface.requestConfigErrors();
}

/// Perform an action requested by the core. Returns false for actions that
/// aren't implemented.
///
/// This must never return an error for an unimplemented action: some actions
/// are performed while a core surface initializes, and an error there makes
/// creating the surface fail.
pub fn performAction(
    self: *App,
    target: apprt.Target,
    comptime action: apprt.Action.Key,
    value: apprt.Action.Value(action),
) !bool {
    // There is deliberately no `else` so that a new action is a compile error
    // here until we decide how to handle it.
    switch (action) {
        .set_title => switch (target) {
            .app => return false,
            .surface => |surface| {
                surface.rt_surface.setTitle(value.title) catch |err| {
                    log.warn("failed to set title err={}", .{err});
                };
                return true;
            },
        },

        // There is only one window, so closing it is the same as quitting.
        .quit => {
            const hwnd = self.hwnd orelse return false;
            if (!user32.PostMessageW(hwnd, WM_CLOSE_REQUEST, 0, 0).toBool()) {
                log.warn("failed to post quit err={}", .{windows.GetLastError()});
            }
            return true;
        },

        // The window is the only tab, so there are never others to close.
        .close_tab => switch (target) {
            .app => return false,
            .surface => |surface| switch (value) {
                .this => {
                    surface.close();
                    return true;
                },
                .other, .right => return false,
            },
        },

        // Alt+F4 is bound to this by default.
        .close_window => switch (target) {
            .app => return false,
            .surface => |surface| {
                surface.close();
                return true;
            },
        },

        .toggle_fullscreen => switch (target) {
            .app => return false,
            .surface => |surface| {
                surface.rt_surface.toggleFullscreen() catch |err| {
                    log.warn("failed to toggle fullscreen err={}", .{err});
                };
                return true;
            },
        },

        .reload_config => {
            // The core may be going through the actions of a keybinding, which
            // belong to the configuration that this replaces. A soft reload
            // never comes from a keybinding.
            if (!value.soft) if (self.hwnd) |hwnd| {
                if (!user32.PostMessageW(hwnd, WM_RELOAD_CONFIG, 0, 0).toBool()) {
                    log.warn("failed to post reload err={}", .{windows.GetLastError()});
                }
                return true;
            };
            self.reloadConfig(target, value.soft);
            return true;
        },

        .config_change => switch (target) {
            .app => {
                self.configChanged(value.config) catch |err| {
                    log.err("failed to keep the new configuration err={}", .{err});
                };
                return true;
            },
            .surface => |surface| {
                surface.rt_surface.configChanged();
                return true;
            },
        },

        // This is also true for a link that is refused, because the core would
        // open it without checking it otherwise.
        .open_url => {
            link.open(value);
            return true;
        },

        .mouse_shape => switch (target) {
            .app => return false,
            .surface => |surface| {
                surface.rt_surface.setMouseShape(value);
                return true;
            },
        },

        // Unimplemented
        .new_window,
        .new_tab,
        .new_split,
        .close_all_windows,
        .toggle_maximize,
        .toggle_tab_overview,
        .toggle_window_decorations,
        .toggle_quick_terminal,
        .toggle_command_palette,
        .toggle_visibility,
        .toggle_background_opacity,
        .move_tab,
        .goto_tab,
        .goto_split,
        .goto_window,
        .resize_split,
        .equalize_splits,
        .toggle_split_zoom,
        .present_terminal,
        .size_limit,
        .reset_window_size,
        .initial_size,
        .cell_size,
        .scrollbar,
        .render,
        .inspector,
        .show_gtk_inspector,
        .render_inspector,
        .export_terminal_io,
        .desktop_notification,
        .set_tab_title,
        .set_window_title,
        .prompt_title,
        .pwd,
        .mouse_visibility,
        .mouse_over_link,
        .renderer_health,
        .open_config,
        .quit_timer,
        .float_window,
        .secure_input,
        .key_sequence,
        .key_table,
        .color_change,
        .ring_bell,
        .selection_changed,
        .undo,
        .redo,
        .check_for_updates,
        .show_child_exited,
        .progress_report,
        .show_on_screen_keyboard,
        .command_finished,
        .start_search,
        .end_search,
        .search_total,
        .search_selected,
        .readonly,
        .copy_title_to_clipboard,
        .move_tab_to_new_window,
        .resize_window,
        .set_window_theme,
        => return false,
    }
}

test "a refused link doesn't get to the fallback of the core" {
    // The core opens a link without checking it if this returns false.
    var app: App = undefined;
    for ([_]apprt.action.OpenUrl.Kind{ .unknown, .osc8 }) |kind| {
        try std.testing.expect(try app.performAction(
            .app,
            .open_url,
            .{ .kind = kind, .url = "file:///C:/Windows/System32/calc.exe" },
        ));
    }
}

/// Always returns false because there is no IPC on Windows.
pub fn performIpc(
    _: Allocator,
    _: apprt.ipc.Target,
    comptime action: apprt.ipc.Action.Key,
    _: apprt.ipc.Action.Value(action),
) !bool {
    return false;
}

/// Redraw the inspector for the given surface.
pub fn redrawInspector(_: *App, surface: *Surface) void {
    surface.redrawInspector();
}
