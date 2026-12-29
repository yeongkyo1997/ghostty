//! Whether the window is light or dark.
const std = @import("std");
const apprt = @import("../../apprt.zig");
const Config = @import("../../config.zig").Config;
const windows = @import("../../os/main.zig").windows;

const log = std.log.scoped(.win32);

const L = std.unicode.utf8ToUtf16LeStringLiteral;

/// The color scheme that the user chose for apps in the settings of Windows.
/// This is light if there is no such setting, as in Windows itself.
pub fn system() apprt.ColorScheme {
    var light: windows.DWORD = undefined;
    var size: windows.DWORD = @sizeOf(windows.DWORD);
    const status = windows.exp.advapi32.RegGetValueW(
        windows.HKEY_CURRENT_USER,
        L("Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize"),
        L("AppsUseLightTheme"),
        windows.RRF_RT_REG_DWORD,
        null,
        &light,
        &size,
    );
    if (status != windows.ERROR_SUCCESS) {
        log.info("no color scheme in the registry status={}", .{status});
        return .light;
    }
    return if (light == 0) .dark else .light;
}

/// Whether a WM_SETTINGCHANGE is about the colors of Windows. It also comes
/// without a change, for example when the screen is unlocked.
pub fn isColorChange(wparam: windows.WPARAM, lparam: windows.LPARAM) bool {
    if (wparam != 0) return false;
    const area = @as(
        ?[*:0]const u16,
        @ptrFromInt(@as(usize, @bitCast(lparam))),
    ) orelse return false;
    return std.mem.eql(u16, std.mem.span(area), L("ImmersiveColorSet"));
}

/// The color scheme for the window and for a theme with a light and a dark
/// variant.
pub fn effective(config: *const Config, system_scheme: apprt.ColorScheme) apprt.ColorScheme {
    return switch (config.@"window-theme") {
        .light => .light,
        .dark => .dark,
        .system => system_scheme,
        .auto, .ghostty => {
            // The background of such a theme follows the scheme, so the scheme
            // can't follow the background.
            if (config._conditional_set.contains(.theme)) return system_scheme;

            const luminance = config.background.toTerminalRGB().perceivedLuminance();
            return if (luminance > 0.5) .light else .dark;
        },
    };
}

test isColorChange {
    const testing = std.testing;
    const lparam = struct {
        fn lparam(area: [*:0]const u16) windows.LPARAM {
            return @bitCast(@intFromPtr(area));
        }
    }.lparam;

    try testing.expect(isColorChange(0, lparam(L("ImmersiveColorSet"))));
    try testing.expect(!isColorChange(0, lparam(L("Environment"))));
    try testing.expect(!isColorChange(1, lparam(L("ImmersiveColorSet"))));
    try testing.expect(!isColorChange(0, 0));
}

test effective {
    const testing = std.testing;
    var config: Config = try .default(testing.allocator);
    defer config.deinit();

    const white: Config.Color = .{ .r = 0xFF, .g = 0xFF, .b = 0xFF };
    const black: Config.Color = .{ .r = 0, .g = 0, .b = 0 };
    const Expected = union(enum) { fixed: apprt.ColorScheme, system };
    const cases = [_]struct { Config.WindowTheme, Config.Color, bool, Expected }{
        .{ .light, black, false, .{ .fixed = .light } },
        .{ .light, black, true, .{ .fixed = .light } },
        .{ .dark, white, false, .{ .fixed = .dark } },
        .{ .dark, white, true, .{ .fixed = .dark } },
        .{ .system, white, false, .system },
        .{ .system, black, true, .system },
        .{ .auto, white, false, .{ .fixed = .light } },
        .{ .auto, black, false, .{ .fixed = .dark } },
        .{ .auto, white, true, .system },
        .{ .auto, black, true, .system },
        .{ .ghostty, white, false, .{ .fixed = .light } },
        .{ .ghostty, black, false, .{ .fixed = .dark } },
        .{ .ghostty, white, true, .system },
        .{ .ghostty, black, true, .system },
    };
    for (cases) |case| {
        const window_theme, const background, const conditional, const expected = case;
        config.@"window-theme" = window_theme;
        config.background = background;
        config._conditional_set = .{};
        if (conditional) config._conditional_set.insert(.theme);
        for ([_]apprt.ColorScheme{ .light, .dark }) |scheme| {
            try testing.expectEqual(switch (expected) {
                .fixed => |fixed| fixed,
                .system => scheme,
            }, effective(&config, scheme));
        }
    }
}
