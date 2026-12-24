//! What the mouse does in the window, in the terms of the core. Nothing here
//! calls Win32, so that it can be tested without a window.
const std = @import("std");
const testing = std.testing;
const apprt = @import("../../apprt.zig");
const input = @import("../../input.zig");
const terminal = @import("../../terminal/main.zig");
const windows = @import("../../os/main.zig").windows;

/// The point in a mouse message. The messages of the wheel have it in
/// coordinates of the screen, and all others in those of the window. It is
/// negative on a monitor to the left of or above the primary one, or if the
/// mouse is dragged out of the window.
pub fn point(lparam: windows.LPARAM) windows.POINT {
    const Point = packed struct(u32) { x: i16, y: i16 };
    const value: Point = @bitCast(@as(u32, @truncate(@as(usize, @bitCast(lparam)))));
    return .{ .x = value.x, .y = value.y };
}

test point {
    try testing.expectEqual(windows.POINT{ .x = 300, .y = 200 }, point(0x00C8_012C));
    try testing.expectEqual(windows.POINT{ .x = -1920, .y = 200 }, point(0x00C8_F880));
    try testing.expectEqual(windows.POINT{ .x = 300, .y = -5 }, point(0xFFFB_012C));

    // The upper half of the parameter means nothing.
    try testing.expectEqual(
        windows.POINT{ .x = -1, .y = -1 },
        point(@bitCast(@as(usize, 0xFFFF_FFFF_FFFF_FFFF))),
    );
}

/// The position for the core of a point in the window. Both are in physical
/// pixels.
pub fn position(client: windows.POINT) apprt.CursorPos {
    return .{ .x = @floatFromInt(client.x), .y = @floatFromInt(client.y) };
}

/// The position that tells the core that the mouse isn't in the window.
pub const outside: apprt.CursorPos = .{ .x = -1, .y = -1 };

/// Whether a position is in a window of this size.
pub fn contains(size: apprt.SurfaceSize, pos: apprt.CursorPos) bool {
    return pos.x >= 0 and pos.x < @as(f32, @floatFromInt(size.width)) and
        pos.y >= 0 and pos.y < @as(f32, @floatFromInt(size.height));
}

test contains {
    const size: apprt.SurfaceSize = .{ .width = 800, .height = 600 };
    try testing.expect(contains(size, position(.{ .x = 0, .y = 0 })));
    try testing.expect(contains(size, position(.{ .x = 799, .y = 599 })));
    try testing.expect(!contains(size, position(.{ .x = 800, .y = 599 })));
    try testing.expect(!contains(size, position(.{ .x = 799, .y = 600 })));
    try testing.expect(!contains(size, position(.{ .x = -1, .y = 5 })));
    try testing.expect(!contains(size, outside));
}

/// How far the wheel turned. It is a fraction of a tick for a precise wheel or
/// a touchpad, which the core adds up. Up is positive.
pub fn verticalTicks(wparam: windows.WPARAM) f64 {
    return @as(f64, @floatFromInt(wheelDelta(wparam))) / windows.WHEEL_DELTA;
}

/// The horizontal wheel. The core rounds each horizontal scroll to whole
/// ticks, so the fractions have to be added up here.
pub const HorizontalWheel = struct {
    /// Less than a tick, in the unit of the message.
    pending: i32 = 0,

    /// The whole ticks to scroll. Left is positive, unlike in the message.
    pub fn ticks(self: *HorizontalWheel, wparam: windows.WPARAM) f64 {
        const total = self.pending + wheelDelta(wparam);
        const whole = @divTrunc(total, windows.WHEEL_DELTA);
        self.pending = total - whole * windows.WHEEL_DELTA;
        return @floatFromInt(-whole);
    }
};

fn wheelDelta(wparam: windows.WPARAM) i16 {
    return @bitCast(highWord(wparam));
}

fn highWord(wparam: windows.WPARAM) u16 {
    return @truncate(wparam >> 16);
}

test verticalTicks {
    try testing.expectEqual(1, verticalTicks(0x0078_0000));
    try testing.expectEqual(-1, verticalTicks(0xFF88_0000));
    try testing.expectEqual(3, verticalTicks(0x0168_0000));
    try testing.expectEqual(0.25, verticalTicks(0x001E_0000));
    try testing.expectEqual(-0.25, verticalTicks(0xFFE2_0000));

    // The lower half has the buttons and keys that are held.
    try testing.expectEqual(1, verticalTicks(0x0078_000C));
}

test HorizontalWheel {
    const right = 0x0078_0000;
    const left = 0xFF88_0000;
    const right_quarter = 0x001E_0000;
    const left_quarter = 0xFFE2_0000;

    var wheel: HorizontalWheel = .{};
    try testing.expectEqual(-1, wheel.ticks(right));
    try testing.expectEqual(1, wheel.ticks(left));

    for (0..2) |_| {
        for (0..3) |_| try testing.expectEqual(0, wheel.ticks(right_quarter));
        try testing.expectEqual(-1, wheel.ticks(right_quarter));
    }
    for (0..3) |_| try testing.expectEqual(0, wheel.ticks(left_quarter));
    try testing.expectEqual(1, wheel.ticks(left_quarter));

    // What is left over from a whole tick counts too.
    try testing.expectEqual(0, wheel.ticks(right_quarter));
    try testing.expectEqual(-1, wheel.ticks(right));
    for (0..2) |_| try testing.expectEqual(0, wheel.ticks(right_quarter));
    try testing.expectEqual(-1, wheel.ticks(right_quarter));
}

/// The button that a message is about, or null if the core doesn't know it.
pub fn button(msg: windows.UINT, wparam: windows.WPARAM) ?input.MouseButton {
    return switch (msg) {
        windows.WM_LBUTTONDOWN, windows.WM_LBUTTONUP => .left,
        windows.WM_RBUTTONDOWN, windows.WM_RBUTTONUP => .right,
        windows.WM_MBUTTONDOWN, windows.WM_MBUTTONUP => .middle,

        // Back and forward. Terminals number the directions of the wheel
        // before these.
        windows.WM_XBUTTONDOWN, windows.WM_XBUTTONUP => switch (highWord(wparam)) {
            windows.XBUTTON1 => .eight,
            windows.XBUTTON2 => .nine,
            else => null,
        },

        else => null,
    };
}

test button {
    try testing.expectEqual(.left, button(windows.WM_LBUTTONDOWN, 0x0001).?);
    try testing.expectEqual(.right, button(windows.WM_RBUTTONUP, 0).?);
    try testing.expectEqual(.middle, button(windows.WM_MBUTTONDOWN, 0x0010).?);
    try testing.expectEqual(.eight, button(windows.WM_XBUTTONDOWN, 0x0001_0020).?);
    try testing.expectEqual(.nine, button(windows.WM_XBUTTONUP, 0x0002_0000).?);
    try testing.expectEqual(null, button(windows.WM_XBUTTONUP, 0x0003_0000));
}

/// The system cursor for a shape. Windows has none for some of them.
pub fn cursor(shape: terminal.MouseShape) windows.RESOURCE {
    return switch (shape) {
        .text, .vertical_text => windows.IDC_IBEAM,
        .pointer, .grab => windows.IDC_HAND,
        .help => windows.IDC_HELP,
        .progress => windows.IDC_APPSTARTING,
        .wait => windows.IDC_WAIT,
        .cell, .crosshair => windows.IDC_CROSS,
        .no_drop, .not_allowed => windows.IDC_NO,
        .move, .grabbing, .all_scroll => windows.IDC_SIZEALL,
        .col_resize, .e_resize, .w_resize, .ew_resize => windows.IDC_SIZEWE,
        .row_resize, .n_resize, .s_resize, .ns_resize => windows.IDC_SIZENS,
        .ne_resize, .sw_resize, .nesw_resize => windows.IDC_SIZENESW,
        .nw_resize, .se_resize, .nwse_resize => windows.IDC_SIZENWSE,
        .default, .context_menu, .alias, .copy, .zoom_in, .zoom_out => windows.IDC_ARROW,
    };
}

test cursor {
    try testing.expectEqual(windows.IDC_IBEAM, cursor(.text));
    try testing.expectEqual(windows.IDC_HAND, cursor(.pointer));
    try testing.expectEqual(windows.IDC_ARROW, cursor(.default));

    // The two diagonals are easy to mix up.
    try testing.expectEqual(windows.IDC_SIZENWSE, cursor(.nw_resize));
    try testing.expectEqual(windows.IDC_SIZENWSE, cursor(.se_resize));
    try testing.expectEqual(windows.IDC_SIZENESW, cursor(.ne_resize));
    try testing.expectEqual(windows.IDC_SIZENESW, cursor(.sw_resize));
}
