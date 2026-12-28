//! Asks the user to confirm something. There is at most one dialog at a time.
//!
//! Messages are still handled while a dialog is open, so that the terminal
//! keeps running behind it. This means that a dialog must not be opened from a
//! callback of the core: the core could be called again before the callback
//! has returned, and closing the window would free what the callback uses.
//! Post a message to the window instead.
const Dialog = @This();

const std = @import("std");
const windows = @import("../../os/main.zig").windows;
const comctl32 = windows.exp.comctl32;
const user32 = windows.exp.user32;
const L = std.unicode.utf8ToUtf16LeStringLiteral;

const log = std.log.scoped(.win32);

state: union(enum) {
    closed,
    opening,
    open: windows.HWND,
    canceled,
} = .closed,

pub const Answer = enum(c_int) {
    accept = windows.IDOK,
    cancel = windows.IDCANCEL,
};

/// All of the text is given, because Windows would label its own buttons in
/// the language of the system while the rest of Ghostty is in English.
pub const Options = struct {
    title: windows.LPCWSTR,
    body: windows.LPCWSTR,
    accept: windows.LPCWSTR,
    cancel: windows.LPCWSTR,

    /// The button that Enter presses. Escape and the X always cancel.
    default: Answer,

    /// The label of a checkbox to remember the answer, or null for none.
    remember: ?windows.LPCWSTR = null,
};

pub const Response = struct {
    answer: Answer,

    /// Whether the user gave the answer. Otherwise the dialog was canceled with
    /// `cancel` or couldn't be shown.
    by_user: bool = false,

    /// Whether the user answered with the checkbox checked, regardless of the
    /// answer.
    remember: bool = false,
};

pub fn isOpen(self: *const Dialog) bool {
    return self.state != .closed;
}

/// Show the dialog and wait for the answer. If it can't be shown, the answer
/// is to cancel.
pub fn show(self: *Dialog, parent: windows.HWND, options: Options) Response {
    std.debug.assert(!self.isOpen());
    self.state = .opening;
    defer self.state = .closed;

    const buttons = [_]windows.TASKDIALOG_BUTTON{
        .{ .nButtonID = @backingInt(Answer.accept), .pszButtonText = options.accept },
        .{ .nButtonID = @backingInt(Answer.cancel), .pszButtonText = options.cancel },
    };
    var button: c_int = 0;
    var remember: windows.BOOL = .FALSE;
    const result = comctl32.TaskDialogIndirect(&.{
        .hwndParent = parent,
        .dwFlags = windows.TDF_ALLOW_DIALOG_CANCELLATION |
            windows.TDF_POSITION_RELATIVE_TO_WINDOW |
            // Long lines would otherwise be cut off without a sign of it.
            windows.TDF_SIZE_TO_CONTENT,
        .pszWindowTitle = L("Ghostty"),
        .pszMainInstruction = options.title,
        .pszContent = options.body,
        .cButtons = buttons.len,
        .pButtons = &buttons,
        .nDefaultButton = @backingInt(options.default),
        .pszVerificationText = options.remember,
        .pfCallback = &callback,
        .lpCallbackData = @bitCast(@intFromPtr(self)),
    }, &button, null, &remember);
    if (result != windows.S_OK) {
        log.err("failed to show a dialog hresult=0x{x}", .{@as(u32, @bitCast(result))});
        return .{ .answer = .cancel };
    }
    const answer: Answer = if (button == @backingInt(Answer.accept)) .accept else .cancel;
    const by_user = answer == .accept or self.state != .canceled;
    return .{
        .answer = answer,
        .by_user = by_user,
        .remember = by_user and remember.toBool(),
    };
}

/// Close the dialog as if the user had canceled it. The call to `show` only
/// returns later.
pub fn cancel(self: *Dialog) void {
    switch (self.state) {
        .closed, .canceled => {},
        // It is canceled as soon as it exists.
        .opening => self.state = .canceled,
        .open => |hwnd| {
            self.state = .canceled;
            clickCancel(hwnd);
        },
    }
}

fn callback(
    hwnd: windows.HWND,
    msg: windows.UINT,
    _: windows.WPARAM,
    _: windows.LPARAM,
    data: isize,
) callconv(.winapi) windows.HRESULT {
    const self: *Dialog = @ptrFromInt(@as(usize, @bitCast(data)));
    if (msg == windows.TDN_CREATED) switch (self.state) {
        .canceled => clickCancel(hwnd),
        else => self.state = .{ .open = hwnd },
    };
    return windows.S_OK;
}

fn clickCancel(hwnd: windows.HWND) void {
    if (!user32.PostMessageW(hwnd, windows.TDM_CLICK_BUTTON, windows.IDCANCEL, 0).toBool()) {
        log.warn("failed to cancel a dialog err={}", .{windows.GetLastError()});
    }
}
