//! Conversions between what window messages carry and what the core expects.
//! Nothing here calls Win32, so that it can be tested without a window.
const std = @import("std");
const Allocator = std.mem.Allocator;
const apprt = @import("../../apprt.zig");
const windows = @import("../../os/main.zig").windows;

/// The size of the client area from a WM_SIZE, or null if there is nothing to
/// show the terminal in. The terminal keeps its size in that case.
pub fn clientSize(wparam: windows.WPARAM, lparam: windows.LPARAM) ?apprt.SurfaceSize {
    if (wparam == windows.SIZE_MINIMIZED) return null;

    const Size = packed struct(u32) { width: u16, height: u16 };
    const size: Size = @bitCast(@as(u32, @truncate(@as(usize, @bitCast(lparam)))));
    if (size.width == 0 or size.height == 0) return null;
    return .{ .width = size.width, .height = size.height };
}

test clientSize {
    const testing = std.testing;

    try testing.expectEqual(
        apprt.SurfaceSize{ .width = 1280, .height = 800 },
        clientSize(windows.SIZE_RESTORED, 0x0320_0500).?,
    );
    try testing.expectEqual(
        apprt.SurfaceSize{ .width = 1920, .height = 1040 },
        clientSize(windows.SIZE_MAXIMIZED, 0x0410_0780).?,
    );

    // Sizes are unsigned.
    try testing.expectEqual(
        apprt.SurfaceSize{ .width = 40000, .height = 50000 },
        clientSize(windows.SIZE_RESTORED, 0xC350_9C40).?,
    );

    // Minimized, and a window dragged so small that only its frame is left.
    try testing.expectEqual(null, clientSize(windows.SIZE_MINIMIZED, 0));
    try testing.expectEqual(null, clientSize(windows.SIZE_RESTORED, 0x0000_0088));
    try testing.expectEqual(null, clientSize(windows.SIZE_RESTORED, 0x0320_0000));
}

/// The top left corner stays where it is.
pub fn scaledRect(rect: windows.RECT, ratio: f32) windows.RECT {
    const width: f32 = @floatFromInt(rect.right - rect.left);
    const height: f32 = @floatFromInt(rect.bottom - rect.top);
    return .{
        .left = rect.left,
        .top = rect.top,
        .right = rect.left + @as(c_long, @intFromFloat(@round(width * ratio))),
        .bottom = rect.top + @as(c_long, @intFromFloat(@round(height * ratio))),
    };
}

test scaledRect {
    try std.testing.expectEqual(
        windows.RECT{ .left = -100, .top = 50, .right = 860, .bottom = 770 },
        scaledRect(.{ .left = -100, .top = 50, .right = 700, .bottom = 650 }, 1.2),
    );
}

/// Convert text from the core for Win32. The core doesn't guarantee valid
/// UTF-8, so invalid parts become U+FFFD.
pub fn utf16Alloc(alloc: Allocator, text: []const u8) Allocator.Error![:0]u16 {
    return std.unicode.utf8ToUtf16LeAllocZ(alloc, text) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidUtf8 => {
            const valid = try alloc.print("{f}", .{std.unicode.fmtUtf8(text)});
            defer alloc.free(valid);
            return std.unicode.utf8ToUtf16LeAllocZ(alloc, valid) catch |err2| switch (err2) {
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidUtf8 => unreachable,
            };
        },
    };
}

test utf16Alloc {
    const testing = std.testing;
    const alloc = testing.allocator;

    const cases = .{
        .{ "", &[_]u16{} },
        .{ "vim 한글.txt", &[_]u16{ 'v', 'i', 'm', ' ', 0xD55C, 0xAE00, '.', 't', 'x', 't' } },
        .{ "👻", &[_]u16{ 0xD83D, 0xDC7B } },
        .{ "a\xFFb", &[_]u16{ 'a', 0xFFFD, 'b' } },
    };
    inline for (cases) |case| {
        const actual = try utf16Alloc(alloc, case[0]);
        defer alloc.free(actual);
        try testing.expectEqualSlices(u16, case[1], actual);
    }
}
