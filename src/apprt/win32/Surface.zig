//! The Win32 surface: the one terminal shown in the application's window.
const Self = @This();

const std = @import("std");
const apprt = @import("../../apprt.zig");
const configpkg = @import("../../config.zig");
const global = @import("../../global.zig");
const renderer = @import("../../renderer.zig");
const windows = @import("../../os/main.zig").windows;
const user32 = windows.exp.user32;
const input = @import("../../input.zig");
const terminal = @import("../../terminal/main.zig");
const CoreSurface = @import("../../Surface.zig");
const App = @import("App.zig");
const Dialog = @import("Dialog.zig");
const clipboard = @import("clipboard.zig");
const ime = @import("ime.zig");
const key = @import("key.zig");
const message = @import("message.zig");
const mouse = @import("mouse.zig");
const preview = @import("preview.zig");
const theme = @import("theme.zig");

const log = std.log.scoped(.win32);

const L = std.unicode.utf8ToUtf16LeStringLiteral;
const class_name = L("Ghostty");

/// ID_ICON_GHOSTTY in dist/windows/ghostty.rc
const icon_id: windows.RESOURCE = @ptrFromInt(1);

app: *App,
hwnd: windows.HWND,
content_scale: apprt.ContentScale,
size: apprt.SurfaceSize,

/// The title set by the terminal, if any.
title: ?[:0]const u8 = null,

dialog: Dialog = .{},

/// What to handle once the open dialog is gone. Only clipboard dialogs give way
/// to a request to close the window.
after_dialog: enum { nothing, close_requested, shell_exited } = .nothing,

/// The clipboard request that the user is being asked about, or will be once
/// the message for it arrives.
confirmation: ?Confirmation = null,

/// How many times in a row the user denied a program access to the clipboard,
/// up to `max_denials`. Reloading the configuration resets this.
denials: u8 = 0,

/// The errors in the configuration still have to be shown.
config_errors_pending: bool = false,

keyboard: key.Keyboard = .{},
input_method: ime.Ime = .{},

/// The dead keys that make up `keyboard.accent`. It takes more than one if the
/// layout has accents that are typed with several dead keys. This is stale if
/// there is no accent.
dead_keys: std.ArrayList(DeadKey) = .empty,
dead_keys_buf: [4]DeadKey = undefined,

/// Where the mouse was in the last message about it, or `mouse.outside`. While
/// a button is held, this can be a real position out of the window.
mouse_pos: apprt.CursorPos = mouse.outside,

/// What the mouse looks like in the terminal.
mouse_shape: terminal.MouseShape = .text,

/// The buttons that were pressed in the terminal and are still held. The mouse
/// is captured while there are any, so that we also get what happens out of the
/// window.
mouse_buttons: std.EnumSet(input.MouseButton) = .empty,

/// Windows will send WM_MOUSELEAVE.
mouse_tracked: bool = false,

horizontal_wheel: mouse.HorizontalWheel = .{},

/// Where the window goes when it leaves fullscreen, or null if it isn't
/// fullscreen.
windowed: ?struct {
    placement: windows.WINDOWPLACEMENT,

    /// The placement of a window that is snapped to a side of the screen only
    /// has where it was before that.
    rect: windows.RECT,

    /// The scale that both of them are for.
    scale: f32,
} = null,

/// The window is being placed, which can change its size and its scale several
/// times. The core only gets to know the result, in `placed`.
placing: bool = false,

core_surface: CoreSurface,

/// After this many denials in a row, programs can't ask for access to the
/// clipboard anymore. Without a limit, a program could ask again and again, and
/// the user would never get to the window behind the dialog.
const max_denials = 3;

/// What it takes to press a dead key again.
const DeadKey = struct {
    vk: u16,
    scan_code: u8,
    state: [256]u8,
};

/// A clipboard request that waits for the user, with a copy of what completes
/// it. The clipboard may have changed by the time that the user answers.
const Confirmation = struct {
    arena: std.heap.ArenaAllocator,
    request: apprt.ClipboardRequest,
    complete: CoreSurface.CompleteClipboard,
};

/// Create the window, which starts hidden, and the terminal in it. Destroying
/// the window deinitializes the surface.
pub fn init(self: *Self, app: *App) !void {
    const hinstance = windows.exp.kernel32.GetModuleHandleW(null);
    if (user32.RegisterClassExW(&.{
        // The renderer keeps a DC for the lifetime of the window.
        .style = windows.CS_OWNDC,
        .lpfnWndProc = &wndProc,
        .hInstance = hinstance,
        .hIcon = user32.LoadIconW(hinstance, icon_id),
        .hCursor = user32.LoadCursorW(null, windows.IDC_ARROW),
        // The renderer paints the whole window.
        .hbrBackground = null,
        .lpszClassName = class_name,
    }) == 0) return windows.unexpectedError(windows.GetLastError());

    const hwnd = user32.CreateWindowExW(
        0,
        class_name,
        L("Ghostty"),
        windows.WS_OVERLAPPEDWINDOW,
        windows.CW_USEDEFAULT,
        windows.CW_USEDEFAULT,
        windows.CW_USEDEFAULT,
        windows.CW_USEDEFAULT,
        null,
        null,
        hinstance,
        null,
    ) orelse return windows.unexpectedError(windows.GetLastError());
    errdefer _ = user32.DestroyWindow(hwnd);

    var rect: windows.RECT = undefined;
    if (!user32.GetClientRect(hwnd, &rect).toBool())
        return windows.unexpectedError(windows.GetLastError());

    self.* = .{
        .app = app,
        .hwnd = hwnd,
        .content_scale = contentScale(user32.GetDpiForWindow(hwnd)),
        .size = .{
            .width = @intCast(rect.right - rect.left),
            .height = @intCast(rect.bottom - rect.top),
        },
        .core_surface = undefined,
    };
    self.dead_keys = .initBuffer(&self.dead_keys_buf);

    errdefer if (self.title) |title| app.core_app.alloc.free(title);

    self.setColorScheme(app.colorScheme());

    app.hwnd = hwnd;
    errdefer app.hwnd = null;

    const core_app = app.core_app;
    try core_app.addSurface(self);
    errdefer core_app.deleteSurface(self);
    try self.core_surface.init(
        core_app.alloc,
        &app.config,
        core_app,
        app,
        self,
    );

    // Only now, so that the window procedure never sees a surface that isn't
    // fully initialized.
    _ = user32.SetWindowLongPtrW(
        hwnd,
        windows.GWLP_USERDATA,
        @bitCast(@intFromPtr(self)),
    );
}

/// Part of the apprt interface. The core only calls this for surfaces that
/// are still open when the app exits, but we exit by closing the surface.
pub fn deinit(self: *Self) void {
    self.core_surface.deinit();
}

fn wndProc(
    hwnd: windows.HWND,
    msg: windows.UINT,
    wparam: windows.WPARAM,
    lparam: windows.LPARAM,
) callconv(.winapi) windows.LRESULT {
    const ptr: usize = @bitCast(user32.GetWindowLongPtrW(hwnd, windows.GWLP_USERDATA));
    const self = @as(?*Self, @ptrFromInt(ptr)) orelse
        return user32.DefWindowProcW(hwnd, msg, wparam, lparam);

    switch (msg) {
        App.WM_WAKEUP => self.app.tick(),

        // Another program can send this in the middle of handling a key, so
        // this isn't the time to destroy the window or to ask.
        windows.WM_CLOSE => self.post(App.WM_CLOSE_REQUEST),
        App.WM_CLOSE_REQUEST => self.closeRequested(),
        App.WM_SHELL_EXITED => self.shellExited(),
        App.WM_CONFIRM_CLIPBOARD => self.confirmClipboard(),
        App.WM_RELOAD_CONFIG => self.app.reloadConfig(.app, false),
        App.WM_CONFIG_ERRORS => self.showConfigErrors(),
        App.WM_SYNC_COLOR_SCHEME => self.app.syncColorScheme(),
        windows.WM_SETTINGCHANGE => {
            if (theme.isColorChange(wparam, lparam)) self.app.systemColorSchemeChanged();
            return user32.DefWindowProcW(hwnd, msg, wparam, lparam);
        },

        // The render thread draws, so just ask it for a frame.
        windows.WM_PAINT => {
            _ = user32.ValidateRect(hwnd, null);
            self.core_surface.refreshCallback() catch |err| {
                log.warn("error requesting a frame err={}", .{err});
            };
        },

        windows.WM_SIZE => {
            self.sizeChanged(message.clientSize(wparam, lparam));
            self.updateImeCursor();
        },
        windows.WM_DPICHANGED => self.dpiChanged(wparam, lparam),
        windows.WM_SETFOCUS => self.focusChanged(true),
        windows.WM_KILLFOCUS => {
            ime.Ime.complete(hwnd);
            self.dropDeadKey();
            self.focusChanged(false);
        },

        windows.WM_INPUTLANGCHANGE => {
            self.dropDeadKey();
            return user32.DefWindowProcW(hwnd, msg, wparam, lparam);
        },

        windows.WM_KEYDOWN,
        windows.WM_KEYUP,
        windows.WM_SYSKEYDOWN,
        windows.WM_SYSKEYUP,
        => return self.keyMessage(msg, wparam, lparam),

        windows.WM_IME_SETCONTEXT => return user32.DefWindowProcW(
            hwnd,
            msg,
            wparam,
            ime.contextFlags(lparam),
        ),
        windows.WM_IME_STARTCOMPOSITION => {
            self.input_method.start(hwnd);
            self.updateImeCursor();
        },
        windows.WM_IME_COMPOSITION,
        windows.WM_IME_ENDCOMPOSITION,
        => self.imeMessage(msg, lparam),
        windows.WM_TIMER => switch (wparam) {
            ime.Ime.timer_id => self.updateImeCursor(),
            else => return user32.DefWindowProcW(hwnd, msg, wparam, lparam),
        },

        windows.WM_LBUTTONDOWN,
        windows.WM_RBUTTONDOWN,
        windows.WM_MBUTTONDOWN,
        windows.WM_XBUTTONDOWN,
        => {
            ime.Ime.complete(hwnd);
            self.mouseButton(.press, msg, wparam, lparam);
        },
        windows.WM_LBUTTONUP,
        windows.WM_RBUTTONUP,
        windows.WM_MBUTTONUP,
        windows.WM_XBUTTONUP,
        => self.mouseButton(.release, msg, wparam, lparam),
        windows.WM_CAPTURECHANGED => self.mouseCaptureLost(),

        windows.WM_MOUSEMOVE => self.mouseMoved(mouse.position(mouse.point(lparam))),
        windows.WM_MOUSELEAVE => {
            self.mouse_tracked = false;
            if (!self.mouseCaptured()) self.mouseMoved(mouse.outside);
        },
        windows.WM_MOUSEWHEEL,
        windows.WM_MOUSEHWHEEL,
        => self.mouseWheel(msg, wparam, lparam),

        windows.WM_SETCURSOR => {
            // Windows has its own cursors for the frame.
            const hit: u16 = @truncate(@as(usize, @bitCast(lparam)));
            if (hit != windows.HTCLIENT) return user32.DefWindowProcW(hwnd, msg, wparam, lparam);
            self.showCursor();
            return 1;
        },

        // Without this, a key that isn't in an open menu makes a sound.
        windows.WM_MENUCHAR => return windows.MNC_CLOSE << 16,

        windows.WM_DESTROY => {
            _ = user32.SetWindowLongPtrW(hwnd, windows.GWLP_USERDATA, 0);
            self.destroyed();

            // We're a single-window application, so this always quits,
            // regardless of `quit-after-last-window-closed`.
            user32.PostQuitMessage(0);
        },

        else => return user32.DefWindowProcW(hwnd, msg, wparam, lparam),
    }

    return 0;
}

/// Shut down the terminal. The window still exists at this point, which the
/// render thread relies on until it exits.
fn destroyed(self: *Self) void {
    const app = self.app;
    app.core_app.deleteSurface(self);

    if (self.confirmation) |*confirmation| {
        switch (confirmation.request) {
            inline .kitty_read, .kitty_write => |kitty| kitty.destroy(),
            .paste, .list, .osc_52_read, .osc_52_write => {},
        }
        confirmation.arena.deinit();
        self.confirmation = null;
    }

    // Deinitializing waits for the surface's threads. Those can in turn wait
    // for us, to make room in the full app mailbox or to handle a message
    // sent to the window, so we have to stay responsive in the meantime.
    if (std.Thread.spawn(.{}, CoreSurface.deinit, .{&self.core_surface})) |thread| {
        const handle = thread.getHandle();
        while (true) {
            app.tick();
            switch (user32.MsgWaitForMultipleObjects(
                1,
                @ptrCast(&handle),
                windows.FALSE,
                10,
                windows.QS_SENDMESSAGE,
            )) {
                windows.WAIT_OBJECT_0, windows.WAIT_FAILED => break,

                // This handles sent messages as a side effect.
                windows.WAIT_OBJECT_0 + 1 => {
                    var msg: windows.MSG = undefined;
                    _ = user32.PeekMessageW(&msg, null, 0, 0, windows.PM_NOREMOVE);
                },

                else => {},
            }
        }
        thread.join();
    } else |err| {
        log.warn("failed to spawn close thread, closing may hang err={}", .{err});
        self.core_surface.deinit();
    }

    app.hwnd = null;
    if (self.title) |title| app.core_app.alloc.free(title);
    self.title = null;
}

/// Handle a key being pressed or released.
fn keyMessage(
    self: *Self,
    msg: windows.UINT,
    wparam: windows.WPARAM,
    lparam: windows.LPARAM,
) windows.LRESULT {
    const vk: u16 = @truncate(wparam);
    const info: key.Message.Info = .init(lparam);
    const mods = heldMods();
    const layout = user32.GetKeyboardLayout(0);

    // This has to be done before calling the core, because looking at the
    // queue can run the window procedure for messages sent to the window.
    var chars_buf: [key.max_chars]u16 = undefined;
    const typed: TypedChars = if (!info.up and vk != windows.VK_PROCESSKEY)
        self.takeChars(&chars_buf)
    else
        .{};

    var key_msg: key.Message = .{
        .vk = vk,
        .info = info,
        .mods = mods,
        .chars = typed.chars,
        .dead_char = typed.dead_char,
        .mapped_scan_code = if (info.scan_code == 0)
            @truncate(user32.MapVirtualKeyExW(vk, windows.MAPVK_VK_TO_VSC_EX, layout))
        else
            0,
    };
    const had_accent = self.keyboard.accent != null;
    const accent_event = self.keyboard.takeAccent(&key_msg);
    const has_accent = self.keyboard.accent != null;

    var state: [256]u8 = undefined;
    if (!user32.GetKeyboardState(&state).toBool()) state = @splat(0);
    if (typed.dead_char != null) {
        // If the last dead key had typed its accent, this is a new one.
        if (!had_accent or typed.chars.len > 0) self.dead_keys.clearRetainingCapacity();
        self.dead_keys.appendBounded(.{
            .vk = vk,
            .scan_code = info.scan_code,
            .state = state,
        }) catch log.warn("too many dead keys for one accent", .{});
    }

    var without_ctrl_buf: [key.max_chars]u16 = undefined;
    var unmodified_buf: [key.max_chars]u16 = undefined;
    {
        // Windows would combine the accent with what we ask for here, so take
        // it away for as long as that takes.
        if (has_accent) finishDeadKey(layout);
        defer if (has_accent) for (self.dead_keys.items) |*dead_key| {
            pressKey(dead_key.vk, dead_key.scan_code, &dead_key.state, layout);
        };

        if (!info.up and mods.ctrl) {
            state[windows.VK_CONTROL] = 0;
            state[windows.VK_LCONTROL] = 0;
            state[windows.VK_RCONTROL] = 0;
            key_msg.chars_without_ctrl = layoutChars(vk, info, &state, layout, &without_ctrl_buf);
        }
        key_msg.chars_unmodified = layoutChars(vk, info, &@splat(0), layout, &unmodified_buf);
    }

    if (had_accent and !has_accent) self.showPreedit(null);
    if (accent_event) |event| {
        const effect = self.core_surface.keyCallback(event) catch |err| effect: {
            log.warn("error handling accent err={}", .{err});
            break :effect .ignored;
        };
        if (effect == .closed) return 0;
    }

    const event = self.keyboard.event(key_msg) orelse return 0;
    if (typed.dead_char != null) self.showPreedit(event.utf8);

    // Alt+F4 closes the window and Alt+Space opens its menu, unless they are
    // bound to something else.
    if (msg == windows.WM_SYSKEYDOWN and
        (vk == windows.VK_F4 or vk == windows.VK_SPACE) and
        event.mods.binding().equal(.{ .alt = true }) and
        self.core_surface.keyEventIsBinding(event) == null)
    {
        // This may destroy the surface.
        const result = user32.DefWindowProcW(self.hwnd, msg, wparam, lparam);

        // The menu opens for the character and not for the key. This isn't
        // what the key typed, because that is the accent after a dead key.
        if (vk == windows.VK_SPACE) {
            _ = user32.DefWindowProcW(self.hwnd, windows.WM_SYSCHAR, ' ', lparam);
        }
        return result;
    }

    const effect = self.core_surface.keyCallback(event) catch |err| {
        log.warn("error handling key err={}", .{err});
        return 0;
    };
    return switch (effect) {
        .consumed, .closed => 0,

        // Windows would open the menu bar for Alt and F10. We have none, so
        // that would only lose the next key.
        .ignored => switch (msg) {
            windows.WM_SYSKEYDOWN, windows.WM_SYSKEYUP => 0,
            else => user32.DefWindowProcW(self.hwnd, msg, wparam, lparam),
        },
    };
}

/// Show the text that is being composed at the cursor, or stop showing it.
fn showPreedit(self: *Self, text: ?[]const u8) void {
    self.core_surface.preeditCallback(text) catch |err| {
        log.warn("error in preedit callback err={}", .{err});
    };
}

/// Type what an input method commits and show what it is composing.
fn imeMessage(self: *Self, msg: windows.UINT, lparam: windows.LPARAM) void {
    var arena_state: std.heap.ArenaAllocator = .init(self.app.core_app.alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    self.applyImeMessage(arena, msg, lparam) catch |err| {
        log.warn("error handling input method message err={}", .{err});
    };
}

fn applyImeMessage(
    self: *Self,
    arena: std.mem.Allocator,
    msg: windows.UINT,
    lparam: windows.LPARAM,
) !void {
    const update = try self.input_method.message(arena, self.hwnd, msg, lparam);

    if (update.commit) |text| {
        const utf8 = try arena.print("{f}", .{std.unicode.fmtUtf16Le(text)});
        const effect = self.core_surface.keyCallback(ime.commitEvent(utf8)) catch |err| effect: {
            log.warn("error handling committed text err={}", .{err});
            break :effect .ignored;
        };
        if (effect == .closed) return;
    }

    switch (update.preedit) {
        .keep => {},
        .clear => self.showPreedit(null),
        .show => |text| self.showPreedit(
            try arena.print("{f}", .{std.unicode.fmtUtf16Le(text)}),
        ),
    }
    self.updateImeCursor();
}

/// Tell the input method where the cursor is, if that changed.
fn updateImeCursor(self: *Self) void {
    self.input_method.setCursor(self.hwnd, ime.cursorRect(
        self.core_surface.imePointScaled(.{ .x = 1, .y = 1 }),
        self.core_surface.size.cell.width,
    ));
}

/// Forget a dead key that is waiting for the next character, so that its
/// accent isn't typed later when it is no longer shown.
fn dropDeadKey(self: *Self) void {
    if (self.keyboard.accent == null) return;
    self.keyboard.accent = null;
    finishDeadKey(user32.GetKeyboardLayout(0));
    self.showPreedit(null);
}

const TypedChars = struct {
    chars: []const u16 = &.{},
    dead_char: ?u16 = null,
};

/// Take the characters typed by the key press that is being handled out of
/// the message queue.
fn takeChars(self: *Self, buf: *[key.max_chars]u16) TypedChars {
    var len: usize = 0;
    var dead_char: ?u16 = null;
    while (len < buf.len) {
        var msg: windows.MSG = undefined;
        if (!user32.PeekMessageW(
            &msg,
            self.hwnd,
            windows.WM_KEYFIRST,
            windows.WM_KEYLAST,
            windows.PM_NOREMOVE,
        ).toBool()) break;
        switch (msg.message) {
            windows.WM_CHAR,
            windows.WM_SYSCHAR,
            windows.WM_DEADCHAR,
            windows.WM_SYSDEADCHAR,
            => {},
            else => break,
        }
        if (!user32.PeekMessageW(
            &msg,
            self.hwnd,
            msg.message,
            msg.message,
            windows.PM_REMOVE,
        ).toBool()) break;
        const char: u16 = @truncate(msg.wParam);
        switch (msg.message) {
            windows.WM_DEADCHAR, windows.WM_SYSDEADCHAR => dead_char = char,
            else => {
                buf[len] = char;
                len += 1;
            },
        }
    }
    return .{ .chars = buf[0..len], .dead_char = dead_char };
}

/// Press a key in the keyboard layout as if it was typed, but drop what it
/// types. This only matters for the dead key that it finishes or starts.
fn pressKey(
    vk: u16,
    scan_code: u8,
    state: *const [256]u8,
    layout: ?windows.HKL,
) void {
    var buf: [key.max_chars]u16 = undefined;
    _ = user32.ToUnicodeEx(vk, scan_code, state, &buf, buf.len, 0, layout);
}

/// Make Windows forget the dead key that is waiting for the next character.
fn finishDeadKey(layout: ?windows.HKL) void {
    pressKey(windows.VK_SPACE, 0x39, &@splat(0), layout);
}

/// What a key types in the keyboard layout with the given keys held. For a
/// dead key, this is its accent.
fn layoutChars(
    vk: u16,
    info: key.Message.Info,
    state: *const [256]u8,
    layout: ?windows.HKL,
    buf: *[key.max_chars]u16,
) []const u16 {
    const len = user32.ToUnicodeEx(
        vk,
        info.scan_code,
        state,
        buf,
        buf.len,
        windows.TOUNICODE_KEEP_STATE,
        layout,
    );
    return buf[0..@min(@abs(len), buf.len)];
}

/// The modifiers at the time of the message that is being handled.
fn heldMods() input.Mods {
    const State = packed struct(u16) { toggled: bool, _: u14, down: bool };
    const get = struct {
        fn get(vk: c_int) State {
            return @bitCast(user32.GetKeyState(vk));
        }
    }.get;

    const right_shift = get(windows.VK_RSHIFT).down;
    const right_ctrl = get(windows.VK_RCONTROL).down;
    const right_alt = get(windows.VK_RMENU).down;
    const right_super = get(windows.VK_RWIN).down;
    return .{
        .shift = right_shift or get(windows.VK_LSHIFT).down,
        .ctrl = right_ctrl or get(windows.VK_LCONTROL).down,
        .alt = right_alt or get(windows.VK_LMENU).down,
        .super = right_super or get(windows.VK_LWIN).down,
        .caps_lock = get(windows.VK_CAPITAL).toggled,
        .num_lock = get(windows.VK_NUMLOCK).toggled,
        .sides = .{
            .shift = if (right_shift) .right else .left,
            .ctrl = if (right_ctrl) .right else .left,
            .alt = if (right_alt) .right else .left,
            .super = if (right_super) .right else .left,
        },
    };
}

fn mouseCaptured(self: *const Self) bool {
    return self.mouse_buttons.count() > 0;
}

fn mouseMoved(self: *Self, new_pos: apprt.CursorPos) void {
    const inside = mouse.contains(self.size, new_pos);
    if (inside and !self.mouse_tracked and !self.mouseCaptured()) {
        var track: windows.TRACKMOUSEEVENT = .{
            .dwFlags = windows.TME_LEAVE,
            .hwndTrack = self.hwnd,
        };
        self.mouse_tracked = user32.TrackMouseEvent(&track).toBool();
    }

    // Windows also sends this if the mouse didn't move. The core would take
    // that for a drag, which replaces the selection of a double click on a
    // link.
    const pos = if (inside or self.mouseCaptured()) new_pos else mouse.outside;
    if (std.meta.eql(pos, self.mouse_pos)) return;

    self.mouse_pos = pos;
    self.core_surface.cursorPosCallback(pos, heldMods()) catch |err| {
        log.warn("error in cursor position callback err={}", .{err});
    };
}

fn mouseButton(
    self: *Self,
    state: input.MouseButtonState,
    msg: windows.UINT,
    wparam: windows.WPARAM,
    lparam: windows.LPARAM,
) void {
    const button = mouse.button(msg, wparam) orelse return;
    const pos = mouse.position(mouse.point(lparam));
    switch (state) {
        .press => {
            if (!self.mouseCaptured()) _ = user32.SetCapture(self.hwnd);
            self.mouse_buttons.insert(button);
            self.mouseMoved(pos);
            self.reportMouseButton(.press, button);
        },
        .release => {
            // The press can have been somewhere else, such as a double click
            // on the title bar that maximized the window.
            if (!self.mouse_buttons.contains(button)) return;

            self.mouseMoved(pos);
            self.mouse_buttons.remove(button);
            self.reportMouseButton(.release, button);
            if (!self.mouseCaptured()) {
                _ = user32.ReleaseCapture();
                self.mouseMoved(pos);
            }
        },
    }
}

/// Another window took the mouse, so we won't get the release of the buttons.
fn mouseCaptureLost(self: *Self) void {
    if (!self.mouseCaptured()) return;
    var held = self.mouse_buttons.iterator();
    while (held.next()) |button| self.reportMouseButton(.release, button);
    self.mouse_buttons = .empty;
    self.mouseMoved(self.mouse_pos);
}

fn reportMouseButton(
    self: *Self,
    state: input.MouseButtonState,
    button: input.MouseButton,
) void {
    _ = self.core_surface.mouseButtonCallback(state, button, heldMods()) catch |err| {
        log.warn("error in mouse button callback err={}", .{err});
    };
}

fn mouseWheel(
    self: *Self,
    msg: windows.UINT,
    wparam: windows.WPARAM,
    lparam: windows.LPARAM,
) void {
    var point = mouse.point(lparam);
    if (!user32.ScreenToClient(self.hwnd, &point).toBool()) return;
    self.mouseMoved(mouse.position(point));

    const x: f64, const y: f64 = switch (msg) {
        windows.WM_MOUSEHWHEEL => .{ self.horizontal_wheel.ticks(wparam), 0 },
        else => .{ 0, mouse.verticalTicks(wparam) },
    };
    self.core_surface.scrollCallback(x, y, .{}) catch |err| {
        log.warn("error in scroll callback err={}", .{err});
    };
}

/// Change what the mouse looks like in the terminal. The core can be locked
/// when it calls this.
pub fn setMouseShape(self: *Self, shape: terminal.MouseShape) void {
    self.mouse_shape = shape;

    // Otherwise, the mouse is over something else, which decides that.
    if (self.mouseCaptured() or mouse.contains(self.size, self.mouse_pos)) self.showCursor();
}

fn showCursor(self: *const Self) void {
    _ = user32.SetCursor(user32.LoadCursorW(null, mouse.cursor(self.mouse_shape)));
}

/// Cover the monitor that the window is on, or go back to where the window
/// was before.
pub fn toggleFullscreen(self: *Self) !void {
    const hwnd = self.hwnd;
    const style = user32.GetWindowLongPtrW(hwnd, windows.GWL_STYLE);

    if (self.windowed) |windowed| {
        self.windowed = null;
        self.placing = true;
        defer self.placed();
        _ = user32.SetWindowLongPtrW(
            hwnd,
            windows.GWL_STYLE,
            style | windows.WS_OVERLAPPEDWINDOW,
        );
        if (!user32.SetWindowPlacement(hwnd, &windowed.placement).toBool())
            return windows.unexpectedError(windows.GetLastError());

        // The scale is now the one of the monitor that the window went back to.
        // If that one changed in the meantime, the window has to follow.
        var rect = windowed.rect;
        const ratio = self.content_scale.x / windowed.scale;
        if (ratio != 1) {
            var placement = windowed.placement;
            const normal = &placement.rcNormalPosition;

            // A snapped window depends on the size of the monitor instead.
            const snapped = rect.right - rect.left != normal.right - normal.left or
                rect.bottom - rect.top != normal.bottom - normal.top;
            if (!snapped) rect = message.scaledRect(rect, ratio);
            normal.* = message.scaledRect(normal.*, ratio);
            if (!user32.SetWindowPlacement(hwnd, &placement).toBool())
                return windows.unexpectedError(windows.GetLastError());
        }

        const flags: windows.UINT = windows.SWP_NOZORDER |
            windows.SWP_NOOWNERZORDER | windows.SWP_FRAMECHANGED;
        const maximized = windowed.placement.showCmd == windows.SW_SHOWMAXIMIZED;
        try self.setRect(
            rect,
            if (maximized) flags | windows.SWP_NOMOVE | windows.SWP_NOSIZE else flags,
        );
        return;
    }

    var placement: windows.WINDOWPLACEMENT = undefined;
    placement.length = @sizeOf(windows.WINDOWPLACEMENT);
    if (!user32.GetWindowPlacement(hwnd, &placement).toBool())
        return windows.unexpectedError(windows.GetLastError());

    var windowed_rect: windows.RECT = undefined;
    if (!user32.GetWindowRect(hwnd, &windowed_rect).toBool())
        return windows.unexpectedError(windows.GetLastError());

    const rect = try self.monitorRect();

    self.windowed = .{
        .placement = placement,
        .rect = windowed_rect,
        .scale = self.content_scale.x,
    };
    _ = user32.SetWindowLongPtrW(
        hwnd,
        windows.GWL_STYLE,
        style & ~@as(isize, windows.WS_OVERLAPPEDWINDOW),
    );
    try self.setRect(rect, windows.SWP_NOOWNERZORDER | windows.SWP_FRAMECHANGED);
}

/// The size is null when there is nothing to show, such as when minimized.
fn sizeChanged(self: *Self, size_: ?apprt.SurfaceSize) void {
    // The size goes first so that a restored window is drawn at its new size.
    if (size_) |size| {
        self.size = size;
        if (!self.placing) self.core_surface.sizeCallback(size) catch |err| {
            log.warn("error in size callback err={}", .{err});
        };
    }
    self.core_surface.occlusionCallback(size_ != null) catch |err| {
        log.warn("error in occlusion callback err={}", .{err});
    };
}

fn contentScale(dpi: windows.UINT) apprt.ContentScale {
    const scale = @as(f32, @floatFromInt(dpi)) / 96;
    return .{ .x = scale, .y = scale };
}

/// The window moved to a monitor with another DPI, or its monitor got one.
fn dpiChanged(self: *Self, wparam: windows.WPARAM, lparam: windows.LPARAM) void {
    self.content_scale = contentScale(@as(u16, @truncate(wparam)));

    // Whoever is placing the window knows better where it goes.
    if (self.placing) return;

    self.placing = true;
    defer self.placed();

    const suggested: *const windows.RECT = @ptrFromInt(@as(usize, @bitCast(lparam)));
    const rect = if (self.windowed == null) suggested.* else self.monitorRect() catch |err| {
        log.warn("failed to find the monitor err={}", .{err});
        return;
    };
    self.setRect(rect, windows.SWP_NOZORDER | windows.SWP_NOACTIVATE) catch |err| {
        log.warn("failed to resize window err={}", .{err});
    };
}

/// Tell the core about the scale and the size that the window ended up with.
fn placed(self: *Self) void {
    self.placing = false;
    self.core_surface.contentScaleAndSizeCallback(self.content_scale, self.size) catch |err| {
        log.warn("error in content scale callback err={}", .{err});
    };
    self.updateImeCursor();
}

/// The whole monitor that the window is on.
fn monitorRect(self: *const Self) !windows.RECT {
    var monitor: windows.MONITORINFO = undefined;
    monitor.cbSize = @sizeOf(windows.MONITORINFO);
    if (!user32.GetMonitorInfoW(
        user32.MonitorFromWindow(self.hwnd, windows.MONITOR_DEFAULTTONEAREST) orelse
            return error.NoMonitor,
        &monitor,
    ).toBool()) return windows.unexpectedError(windows.GetLastError());
    return monitor.rcMonitor;
}

fn setRect(self: *const Self, rect: windows.RECT, flags: windows.UINT) !void {
    if (!user32.SetWindowPos(
        self.hwnd,
        null,
        rect.left,
        rect.top,
        rect.right - rect.left,
        rect.bottom - rect.top,
        flags,
    ).toBool()) return windows.unexpectedError(windows.GetLastError());
}

pub fn focusChanged(self: *Self, focused: bool) void {
    self.core_surface.focusCallback(focused) catch |err| {
        log.warn("error in focus callback err={}", .{err});
    };
}

/// Show the title in the window. If this fails, the old title is kept.
pub fn setTitle(self: *Self, title: [:0]const u8) !void {
    const alloc = self.app.core_app.alloc;
    const utf16 = try message.utf16Alloc(alloc, title);
    defer alloc.free(utf16);
    const copy = try alloc.dupeSentinel(u8, title, 0);
    errdefer alloc.free(copy);

    if (!user32.SetWindowTextW(self.hwnd, utf16.ptr).toBool())
        return windows.unexpectedError(windows.GetLastError());

    if (self.title) |old| alloc.free(old);
    self.title = copy;
}

pub fn core(self: *Self) *CoreSurface {
    return &self.core_surface;
}

pub fn rtApp(self: *Self) *App {
    return self.app;
}

/// Close the window, after asking if the process is active. The core is still
/// using the surface when it calls this, so all of that happens later.
pub fn close(self: *Self, process_active: bool) void {
    self.post(if (!process_active and self.core_surface.child_exited)
        App.WM_SHELL_EXITED
    else
        App.WM_CLOSE_REQUEST);
}

fn post(self: *Self, msg: windows.UINT) void {
    self.tryPost(msg) catch {};
}

fn tryPost(self: *Self, msg: windows.UINT) error{PostFailed}!void {
    if (!user32.PostMessageW(self.hwnd, msg, 0, 0).toBool()) {
        log.warn("failed to post message msg=0x{x} err={}", .{ msg, windows.GetLastError() });
        return error.PostFailed;
    }
}

/// The user wants to close the window. This may destroy the surface.
fn closeRequested(self: *Self) void {
    if (self.confirmation != null) {
        // `confirmClipboard` closes the window once it is done.
        if (self.after_dialog == .nothing) self.after_dialog = .close_requested;
        self.dialog.cancel();
        return;
    }
    if (self.isAsking()) return;
    self.closeWindow();
}

/// Close the window, after asking the user if that is needed. This may destroy
/// the surface.
fn closeWindow(self: *Self) void {
    if (self.core_surface.needsConfirmQuit()) {
        switch (self.ask(.{
            .title = L("Close Window?"),
            .body = L("All terminal sessions in this window will be terminated."),
            .accept = L("Close"),
            .cancel = L("Cancel"),
            .default = .accept,
        }).answer) {
            .accept => {},
            .cancel => return,
        }
    }
    _ = user32.DestroyWindow(self.hwnd);
}

/// The shell exited and the window has to close. This may destroy the surface.
fn shellExited(self: *Self) void {
    if (self.dialog.isOpen()) {
        // What opened the dialog still needs the surface to handle the answer.
        self.after_dialog = .shell_exited;
        self.dialog.cancel();
        return;
    }
    _ = user32.DestroyWindow(self.hwnd);
}

/// Whether a dialog is open or about to be.
fn isAsking(self: *const Self) bool {
    return self.dialog.isOpen() or
        self.confirmation != null or
        self.config_errors_pending;
}

/// Show a dialog and wait for the answer. This must not be called from a
/// callback of the core.
fn ask(self: *Self, options: Dialog.Options) Dialog.Response {
    // The dialog of a minimized window opens in the corner of the screen,
    // without showing what it is about.
    if (user32.IsIconic(self.hwnd).toBool()) {
        _ = user32.ShowWindow(self.hwnd, windows.SW_RESTORE);
    }
    const response = self.dialog.show(self.hwnd, options);
    if (self.after_dialog == .shell_exited) self.post(App.WM_SHELL_EXITED);
    if (self.config_errors_pending) self.requestConfigErrors();
    return response;
}

/// Make the title bar light or dark. It stays light if Windows can't do that.
pub fn setColorScheme(self: *const Self, scheme: apprt.ColorScheme) void {
    const dark: windows.BOOL = switch (scheme) {
        .light => windows.FALSE,
        .dark => windows.TRUE,
    };

    // Windows 10 before 20H1 has another number for the same attribute.
    var result: windows.HRESULT = undefined;
    for ([_]windows.DWORD{
        windows.DWMWA_USE_IMMERSIVE_DARK_MODE,
        windows.DWMWA_USE_IMMERSIVE_DARK_MODE_BEFORE_20H1,
    }) |attribute| {
        result = windows.exp.dwmapi.DwmSetWindowAttribute(
            self.hwnd,
            attribute,
            &dark,
            @sizeOf(windows.BOOL),
        );
        if (result != windows.E_INVALIDARG) break;
    }
    if (result != windows.S_OK) log.warn(
        "failed to set the color of the title bar result=0x{x}",
        .{@as(u32, @bitCast(result))},
    );
}

pub fn configChanged(self: *Self) void {
    self.denials = 0;
}

/// Show the errors in the configuration as soon as no other dialog is in the
/// way.
pub fn requestConfigErrors(self: *Self) void {
    // Without the message, nothing would ever reset this.
    self.config_errors_pending = if (self.tryPost(App.WM_CONFIG_ERRORS)) true else |_| false;
}

fn showConfigErrors(self: *Self) void {
    if (!self.config_errors_pending) return;

    // `ask` posts this again once the dialog is gone.
    if (self.dialog.isOpen()) return;

    // The message for this one is already in the queue.
    if (self.confirmation != null) return self.requestConfigErrors();

    self.config_errors_pending = false;
    const response = self.askConfigErrors() catch |err| {
        log.warn("failed to show the configuration errors err={}", .{err});
        return;
    };
    switch (response orelse return) {
        .accept => self.app.reloadConfig(.app, false),
        .cancel => {},
    }
}

/// Returns null if there are no errors anymore.
fn askConfigErrors(self: *Self) !?Dialog.Answer {
    const errors = self.app.configErrors();
    if (errors.len == 0) return null;

    var arena_state: std.heap.ArenaAllocator = .init(self.app.core_app.alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const body = try message.utf16Alloc(arena, try arena.print(
        "One or more configuration errors were found. Please review the errors below, " ++
            "and either reload your configuration or ignore these errors.\n\n{s}",
        .{try preview.formatErrors(arena, errors)},
    ));
    self.app.clearLoadError();

    return self.ask(.{
        .title = L("Configuration Errors"),
        .body = body,
        .accept = L("Reload Configuration"),
        .cancel = L("Ignore"),

        // This can open while the user types. Ignoring is harmless then, while
        // reloading would only show the same errors again.
        .default = .cancel,
    }).answer;
}

pub fn getTitle(self: *Self) ?[:0]const u8 {
    return self.title;
}

pub fn getContentScale(self: *const Self) !apprt.ContentScale {
    return self.content_scale;
}

pub fn getSize(self: *const Self) !apprt.SurfaceSize {
    return self.size;
}

pub fn getCursorPos(self: *const Self) !apprt.CursorPos {
    return self.mouse_pos;
}

pub fn supportsClipboard(
    self: *const Self,
    clipboard_type: apprt.Clipboard,
) bool {
    _ = self;
    return switch (clipboard_type) {
        .standard => true,
        // Windows only has the one clipboard.
        .selection, .primary => false,
    };
}

pub fn clipboardRequest(
    self: *Self,
    clipboard_type: apprt.Clipboard,
    state: apprt.ClipboardRequest,
) !apprt.ClipboardReadResult {
    if (!self.supportsClipboard(clipboard_type)) return .unsupported;

    const read_text, const list = switch (state) {
        .paste, .osc_52_read => .{ true, false },

        // This must not read any data.
        .list => .{ false, true },

        .kitty_read => |kitty| .{
            for (kitty.mimes) |mime| {
                if (terminal.clipboard.isTextMime(mime)) break true;
            } else false,
            kitty.list,
        },

        // This has its own contents, or none to clear the clipboard.
        .kitty_write => |kitty| {
            if (kitty.contents.len > 0 and clipboard.Contents.init(kitty.contents) == null)
                return .unsupported;
            self.completeClipboardRequest(state, .{});
            return .started;
        },

        // The core calls setClipboard for these.
        .osc_52_write => unreachable,
    };

    const alloc = self.app.core_app.alloc;
    const text: ?[]const u8 = if (read_text)
        try clipboard.readText(alloc, self.hwnd)
    else
        null;
    defer if (text) |data| alloc.free(data);
    if (text == null and !list) return .unavailable;

    const has_text = if (read_text) text != null else clipboard.hasText();
    self.completeClipboardRequest(state, .{
        .contents = if (text) |data| &.{.{ .mime = "text/plain", .data = data }} else &.{},
        .available = if (has_text) &.{"text/plain"} else &.{},
    });
    return .started;
}

/// Give the core what it asked for, after asking the user if that is needed.
/// This consumes the request, even if it fails.
fn completeClipboardRequest(
    self: *Self,
    state: apprt.ClipboardRequest,
    complete: CoreSurface.CompleteClipboard,
) void {
    self.core_surface.completeClipboardRequest(state, complete) catch |err| switch (err) {
        error.UnsafePaste, error.UnauthorizedPaste => self.requestConfirmation(state, complete),
        else => log.err("error completing clipboard request err={}", .{err}),
    };
}

/// Ask the user about a clipboard request once the core has returned. If
/// something else is being asked, or the user denied the last `max_denials`
/// requests of programs, this denies the request instead, so that a program
/// can't pile up dialogs. This consumes the request.
fn requestConfirmation(
    self: *Self,
    request: apprt.ClipboardRequest,
    complete: CoreSurface.CompleteClipboard,
) void {
    if (self.isAsking()) {
        log.info("denying a clipboard request because the user is already being asked", .{});
        self.core_surface.denyClipboardRequest(request);
        return;
    }
    // Only the user pastes.
    if (request != .paste and self.denials >= max_denials) {
        log.info("denying a clipboard request because the user denied the last ones", .{});
        self.core_surface.denyClipboardRequest(request);
        return;
    }
    self.scheduleConfirmation(request, complete) catch |err| {
        log.warn("failed to ask about a clipboard request err={}", .{err});
        self.core_surface.denyClipboardRequest(request);
    };
}

fn scheduleConfirmation(
    self: *Self,
    request: apprt.ClipboardRequest,
    complete: CoreSurface.CompleteClipboard,
) !void {
    var arena_state: std.heap.ArenaAllocator = .init(self.app.core_app.alloc);
    errdefer arena_state.deinit();
    const arena = arena_state.allocator();

    const contents = try arena.alloc(terminal.clipboard.Content, complete.contents.len);
    for (contents, complete.contents) |*copy, content| copy.* = .{
        .mime = try arena.dupe(u8, content.mime),
        .data = try arena.dupe(u8, content.data),
    };
    const available = try arena.alloc([]const u8, complete.available.len);
    for (available, complete.available) |*copy, mime| copy.* = try arena.dupe(u8, mime);

    try self.tryPost(App.WM_CONFIRM_CLIPBOARD);
    self.confirmation = .{
        .arena = arena_state,
        .request = request,
        .complete = .{ .contents = contents, .available = available },
    };
}

/// Ask the user about the clipboard request that waits for it. This may destroy
/// the surface.
fn confirmClipboard(self: *Self) void {
    self.answerClipboard();

    // This must not wait for another message, because a program could ask again
    // before it arrives.
    if (self.after_dialog == .close_requested) {
        self.after_dialog = .nothing;
        self.closeWindow();
    }
}

fn answerClipboard(self: *Self) void {
    const confirmation = if (self.confirmation) |*v| v else return;
    defer {
        confirmation.arena.deinit();
        self.confirmation = null;
    }
    const request = confirmation.request;
    const surface = &self.core_surface;

    const response: Dialog.Response = if (self.after_dialog == .close_requested)
        .{ .answer = .cancel }
    else
        self.askClipboard(confirmation) catch |err| response: {
            log.warn("failed to ask about a clipboard request err={}", .{err});
            break :response .{ .answer = .cancel };
        };
    if (request != .paste and response.by_user) self.denials = switch (response.answer) {
        .accept => 0,
        .cancel => self.denials + 1,
    };
    switch (response.answer) {
        .accept => {
            var complete = confirmation.complete;
            complete.confirmed = true;
            complete.remember = response.remember;
            self.completeClipboardRequest(request, complete);
        },

        // This has to come before the policy changes, because the reply to a
        // read asserts that reads aren't denied.
        .cancel => surface.denyClipboardRequest(request),
    }

    // The core remembers the rest itself. Reloading the configuration resets
    // these.
    if (response.remember) {
        const access: configpkg.ClipboardAccess = switch (response.answer) {
            .accept => .allow,
            .cancel => .deny,
        };
        switch (request) {
            .osc_52_read => surface.config.clipboard_read = access,
            .osc_52_write => surface.config.clipboard_write = access,
            .paste, .list, .kitty_read, .kitty_write => {},
        }
    }
}

fn askClipboard(self: *Self, confirmation: *Confirmation) !Dialog.Response {
    const arena = confirmation.arena.allocator();
    const request = confirmation.request;

    const contents = switch (request) {
        .kitty_write => |kitty| try preview.format(arena, kitty.contents),
        else => try preview.format(arena, confirmation.complete.contents),
    };
    const explanation = switch (request) {
        .paste => "Pasting this text into the terminal may be dangerous as it looks like " ++
            "some commands may be executed.",
        .osc_52_read, .kitty_read => "An application is attempting to read from the clipboard. " ++
            "The current clipboard contents are shown below.",
        .osc_52_write, .kitty_write => "An application is attempting to write to the clipboard. " ++
            "The current clipboard contents are shown below.",
        // This only tells the program which formats there are.
        .list => unreachable,
    };
    const body = try message.utf16Alloc(
        arena,
        try arena.print("{s}\n\n{s}", .{ explanation, contents }),
    );

    return self.ask(switch (request) {
        .paste => .{
            .title = L("Warning: Potentially Unsafe Paste"),
            .body = body,
            .accept = L("Paste"),
            .cancel = L("Cancel"),
            .default = .cancel,
        },
        else => .{
            .title = L("Authorize Clipboard Access"),
            .body = body,
            .accept = L("Allow"),
            .cancel = L("Deny"),
            .default = .cancel,
            .remember = switch (request) {
                .osc_52_read, .osc_52_write => L("Remember choice until the configuration is reloaded"),

                // The password is what a later request is recognized by.
                inline .kitty_read, .kitty_write => |kitty| if (kitty.pw.len > 0)
                    L("If allowed, also allow future requests with the same token")
                else
                    null,

                .paste, .list => null,
            },
        },
    });
}

pub fn setClipboard(
    self: *Self,
    clipboard_type: apprt.Clipboard,
    contents: []const apprt.ClipboardContent,
    confirm: bool,
) !void {
    if (!self.supportsClipboard(clipboard_type)) return;

    if (confirm) {
        // Only OSC 52 gets here, which writes a single text.
        for (contents) |content| {
            if (!terminal.clipboard.isTextMime(content.mime)) continue;
            self.requestConfirmation(.{ .osc_52_write = clipboard_type }, .{
                .contents = &.{.{ .mime = content.mime, .data = content.data }},
            });
            return;
        }
        return error.UnsupportedMime;
    }

    try clipboard.write(
        self.app.core_app.alloc,
        clipboard.Contents.init(contents) orelse return error.UnsupportedMime,
    );
}

pub fn defaultTermioEnv(self: *Self) !std.process.Environ.Map {
    _ = self;
    return try global.environMap();
}

/// Redraw the inspector for our surface. There is no inspector on Windows.
pub fn redrawInspector(self: *Self) void {
    _ = self;
}

pub fn renderDeviceOptions(self: *Self) !renderer.Device.Options {
    _ = self;
    return .{};
}
