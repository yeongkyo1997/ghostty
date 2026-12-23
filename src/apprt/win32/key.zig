//! Converts the keyboard messages of a window to the key events of the core.
//! Nothing here calls Win32: what the keyboard layout and the modifiers say is
//! part of the `Message`, so that this can be tested without a window.
const std = @import("std");
const input = @import("../../input.zig");
const windows = @import("../../os/main.zig").windows;

/// The most UTF-16 units that we take from one key.
pub const max_chars = 16;

/// A WM_KEYDOWN, WM_KEYUP, or one of their WM_SYS versions, with everything
/// else that we have to know about the key.
pub const Message = struct {
    /// The wParam
    vk: u16,

    /// The lParam
    info: Info,

    /// The modifiers that are held and the locks that are on.
    mods: input.Mods = .{},

    /// The UTF-16 text of the character messages that followed a press.
    chars: []const u16 = &.{},

    /// The accent of the dead character message that followed a press, which
    /// Windows combines with the next character.
    dead_char: ?u16 = null,

    /// Whether this is an Escape press that cancels a dead key. This is set by
    /// `Keyboard.takeAccent`.
    cancels_accent: bool = false,

    /// What the key types if Ctrl isn't held. Only read if Ctrl is held.
    chars_without_ctrl: []const u16 = &.{},

    /// What the key types if no modifier is held and no lock is on.
    chars_unmodified: []const u16 = &.{},

    /// The MAPVK_VK_TO_VSC_EX scan code of `vk`. Only read if `info` has no
    /// scan code.
    mapped_scan_code: u16 = 0,

    pub const Info = packed struct(u32) {
        repeat_count: u16 = 1,
        scan_code: u8,
        extended: bool = false,
        _reserved: u4 = 0,
        alt: bool = false,
        was_down: bool = false,
        up: bool = false,

        pub fn init(lparam: windows.LPARAM) Info {
            return @bitCast(@as(u32, @truncate(@as(usize, @bitCast(lparam)))));
        }
    };
};

/// Turns messages into key events. This has the state that has to be kept
/// from one message to the next.
pub const Keyboard = struct {
    /// The first UTF-16 unit that each key typed when it was last pressed, by
    /// scan code and extended bit. Keys without a scan code are at the end, by
    /// virtual key code.
    pressed_chars: [0x300]u16 = @splat(0),

    /// The first half of a surrogate pair whose other half comes with the next
    /// press.
    high_surrogate: ?u16 = null,

    /// The keys that started or canceled a dead key, or that an input method
    /// used, when they were last pressed, by the same index as `pressed_chars`.
    pressed_composing: std.StaticBitSet(0x300) = .empty,

    /// The accent of the dead key that Windows will combine with the next
    /// character, if any.
    accent: ?u16 = null,

    /// The text of the last event from `takeAccent`.
    accent_utf8: [3]u8 = undefined,

    /// The text of the last event.
    utf8: [(max_chars + 1) * 3]u8 = undefined,

    /// Update `accent` for a message. This has to be called before `event`.
    ///
    /// If the key doesn't combine with the accent, Windows types the accent
    /// followed by what the key types. This then takes the accent out of the
    /// message and returns an event that types it, which goes before the event
    /// of the key. The key can be one that isn't text, such as Enter. The text
    /// of the event is valid until the next call.
    ///
    /// Escape is the exception: it cancels the dead key and does nothing else.
    pub fn takeAccent(self: *Keyboard, msg: *Message) ?input.KeyEvent {
        const accent = self.accent orelse {
            self.accent = msg.dead_char;
            return null;
        };

        // Windows keeps the accent for keys that type nothing and for the
        // control characters of Ctrl. Other control characters come after the
        // accent.
        if (msg.dead_char == null and !isText(msg.chars)) return null;
        self.accent = msg.dead_char;

        const combined = msg.chars.len == 0 or msg.chars[0] != accent or
            (msg.chars.len == 1 and msg.dead_char == null);
        if (combined) return null;
        msg.chars = msg.chars[1..];
        if (msg.vk == windows.VK_ESCAPE) {
            msg.chars = &.{};
            msg.cancels_accent = true;
            return null;
        }

        const len = std.unicode.utf16LeToUtf8(&self.accent_utf8, &.{accent}) catch return null;
        return .{ .utf8 = self.accent_utf8[0..len] };
    }

    /// Returns the event for a message, or null if there is nothing to tell
    /// the core. Its text is valid until the next call.
    ///
    /// The press and the release of a dead key, or of the Escape key that
    /// cancels it, are composing, so the core sends nothing for them. The text
    /// of a dead key press is the accent to show.
    pub fn event(self: *Keyboard, msg: Message) ?input.KeyEvent {
        const action: input.Action = if (msg.info.up)
            .release
        else if (msg.info.was_down)
            .repeat
        else
            .press;

        const index: usize = if (msg.info.scan_code == 0)
            0x200 | (msg.vk & 0xFF)
        else
            @as(u16, @intFromBool(msg.info.extended)) << 8 | msg.info.scan_code;

        // An input method is using the key. Its release has the real virtual
        // key, so remember not to send that one either.
        if (msg.vk == windows.VK_PROCESSKEY) {
            self.pressed_composing.setValue(index, true);
            return null;
        }

        const pressed_char = &self.pressed_chars[index];
        if (action != .release) {
            self.pressed_composing.setValue(index, msg.dead_char != null or msg.cancels_accent);
        }

        // Injected text comes as one press per UTF-16 unit, so put surrogate
        // pairs back together.
        var chars_buf: [max_chars + 1]u16 = undefined;
        const chars: []const u16 = if (action == .release) &.{} else chars: {
            var chars: std.ArrayList(u16) = .initBuffer(&chars_buf);
            if (self.high_surrogate) |high| {
                self.high_surrogate = null;
                if (msg.chars.len > 0 and std.unicode.utf16IsLowSurrogate(msg.chars[0])) {
                    chars.appendAssumeCapacity(high);
                }
            }
            chars.appendSliceAssumeCapacity(msg.chars);
            break :chars chars.items;
        };
        if (chars.len == 1 and std.unicode.utf16IsHighSurrogate(chars[0])) {
            self.high_surrogate = chars[0];
            return null;
        }

        // The key encoder takes the rest of a surrogate pair from the text,
        // which a release doesn't have.
        const char: u16 = if (action == .release)
            pressed_char.*
        else if (chars.len > 0) chars[0] else 0;
        pressed_char.* = if (std.unicode.utf16IsHighSurrogate(char)) 0 else char;

        const key = physicalKey(msg);
        const typed = if (msg.dead_char) |*accent| accent[0..1] else chars;
        const utf8 = self.text(typed, msg);

        // Text that comes with both Ctrl and Alt held means that they are
        // AltGr, which types text. Otherwise they don't type anything.
        const altgr = msg.mods.ctrl and msg.mods.alt and isText(typed);
        return .{
            .action = action,
            .key = key,
            .mods = eventMods(key, action, msg.mods),
            .consumed_mods = .{
                .shift = utf8.len > 0 and msg.mods.shift,
                .ctrl = altgr,
                .alt = altgr,
            },
            .composing = self.pressed_composing.isSet(index),
            .utf8 = utf8,
            .unshifted_codepoint = unshiftedCodepoint(msg.chars_unmodified),
            .win32 = .{
                .virtual_key = msg.vk,
                .scan_code = msg.info.scan_code,
                .extended = msg.info.extended,
                .has_unicode_char = true,
                .unicode_char = char,
            },
        };
    }

    /// The text that a press typed. This never has control characters, since
    /// the core makes those from the key and the modifiers.
    fn text(self: *Keyboard, typed: []const u16, msg: Message) []const u8 {
        if (msg.info.up) return "";

        // Ctrl turns text into a control character, or into nothing.
        const chars = if (msg.mods.ctrl and !isText(typed))
            msg.chars_without_ctrl
        else
            typed;
        if (!isText(chars)) return "";

        // This only fails if a surrogate is unpaired, which isn't text.
        const len = std.unicode.utf16LeToUtf8(&self.utf8, chars) catch return "";
        return self.utf8[0..len];
    }
};

fn isText(chars: []const u16) bool {
    return switch (chars.len) {
        0 => false,
        1 => !isControl(chars[0]),
        else => true,
    };
}

fn isControl(char: u16) bool {
    return char < 0x20 or char == 0x7F;
}

fn unshiftedCodepoint(chars: []const u16) u21 {
    if (chars.len != 1) return 0;
    if (isControl(chars[0]) or std.unicode.utf16IsHighSurrogate(chars[0]) or
        std.unicode.utf16IsLowSurrogate(chars[0])) return 0;
    return chars[0];
}

fn physicalKey(msg: Message) input.Key {
    switch (msg.vk) {
        // These can be where other keyboards have the right Alt and Ctrl
        // keys, and then have the scan codes of those. The core has no keys
        // for them.
        windows.VK_HANGUL, windows.VK_HANJA => return .unidentified,

        // Text from a program instead of a key
        windows.VK_PACKET => return .unidentified,

        else => {},
    }

    const key = scanCodeKey(scanCode(msg));

    // The table only knows what the keypad does with Num Lock on.
    return switch (key) {
        .numpad_0 => if (msg.vk == windows.VK_INSERT) .numpad_insert else key,
        .numpad_1 => if (msg.vk == windows.VK_END) .numpad_end else key,
        .numpad_2 => if (msg.vk == windows.VK_DOWN) .numpad_down else key,
        .numpad_3 => if (msg.vk == windows.VK_NEXT) .numpad_page_down else key,
        .numpad_4 => if (msg.vk == windows.VK_LEFT) .numpad_left else key,
        .numpad_5 => if (msg.vk == windows.VK_CLEAR) .numpad_begin else key,
        .numpad_6 => if (msg.vk == windows.VK_RIGHT) .numpad_right else key,
        .numpad_7 => if (msg.vk == windows.VK_HOME) .numpad_home else key,
        .numpad_8 => if (msg.vk == windows.VK_UP) .numpad_up else key,
        .numpad_9 => if (msg.vk == windows.VK_PRIOR) .numpad_page_up else key,
        .numpad_decimal => if (msg.vk == windows.VK_DELETE) .numpad_delete else key,
        else => key,
    };
}

/// The scan code of the key as it is in the core's table, where extended keys
/// have the prefix 0xE0.
fn scanCode(msg: Message) u32 {
    const code: u32 = if (msg.info.scan_code != 0)
        @as(u32, if (msg.info.extended) 0xE000 else 0) | msg.info.scan_code
    else switch (msg.vk) {
        // Windows doesn't say that these are extended keys.
        windows.VK_PRIOR,
        windows.VK_NEXT,
        windows.VK_END,
        windows.VK_HOME,
        windows.VK_LEFT,
        windows.VK_UP,
        windows.VK_RIGHT,
        windows.VK_DOWN,
        windows.VK_INSERT,
        windows.VK_DELETE,
        windows.VK_NUMLOCK,
        => 0xE000 | @as(u32, msg.mapped_scan_code),
        else => msg.mapped_scan_code,
    };

    return switch (code) {
        // Alt+PrintScreen is SysRq.
        0x54 => 0xE037,
        // Ctrl+Pause is Break. The other is what Windows has for VK_PAUSE.
        0xE046, 0xE11D => 0x45,
        // Some input methods make the right Shift key an extended key.
        0xE036 => 0x36,
        else => code,
    };
}

fn scanCodeKey(code: u32) input.Key {
    // Keys without a scan code are in the table as zero.
    if (code == 0) return .unidentified;
    for (input.keycodes.entries) |entry| {
        if (entry.native == code) return entry.key;
    }
    return .unidentified;
}

/// The modifiers for an event. The event of a modifier key says whether that
/// key itself is held now.
fn eventMods(key: input.Key, action: input.Action, held: input.Mods) input.Mods {
    const down = action != .release;
    var mods = held;
    switch (key) {
        .shift_left, .shift_right => {
            mods.shift = down;
            mods.sides.shift = if (key == .shift_right) .right else .left;
        },
        .control_left, .control_right => {
            mods.ctrl = down;
            mods.sides.ctrl = if (key == .control_right) .right else .left;
        },
        .alt_left, .alt_right => {
            mods.alt = down;
            mods.sides.alt = if (key == .alt_right) .right else .left;
        },
        .meta_left, .meta_right => {
            mods.super = down;
            mods.sides.super = if (key == .meta_right) .right else .left;
        },
        else => {},
    }
    return mods;
}

/// Checks what a sequence of messages sends to the pty.
fn expectBytes(
    opts: input.key_encode.Options,
    messages: []const Message,
    expected: []const u8,
) !void {
    var keyboard: Keyboard = .{};
    var buf: [256]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    for (messages) |original| {
        var msg = original;
        if (keyboard.takeAccent(&msg)) |event| {
            try input.key_encode.encode(&writer, event, opts);
        }
        const event = keyboard.event(msg) orelse continue;
        try input.key_encode.encode(&writer, event, opts);
    }
    try std.testing.expectEqualStrings(expected, writer.buffered());
}

const test_legacy: input.key_encode.Options = .{ .alt_esc_prefix = true };
const test_win32: input.key_encode.Options = .{ .win32_input = true };
const test_kitty: input.key_encode.Options = .{ .kitty_flags = .{
    .disambiguate = true,
    .report_events = true,
} };

/// The messages for the C key on a US keyboard.
fn testC(info: Message.Info, mods: input.Mods, chars: []const u16) Message {
    return .{
        .vk = 'C',
        .info = info,
        .mods = mods,
        .chars = chars,
        .chars_without_ctrl = if (mods.shift) &.{'C'} else &.{'c'},
        .chars_unmodified = &.{'c'},
    };
}

test "text" {
    try expectBytes(test_legacy, &.{
        testC(.{ .scan_code = 0x2E }, .{}, &.{'c'}),
        testC(.{ .scan_code = 0x2E, .was_down = true, .up = true }, .{}, &.{}),
        testC(.{ .scan_code = 0x2E }, .{ .shift = true }, &.{'C'}),
        .{ .vk = '1', .info = .{ .scan_code = 0x02 }, .chars = &.{'1'}, .chars_unmodified = &.{'1'} },
        .{ .vk = '1', .info = .{ .scan_code = 0x02 }, .mods = .{ .shift = true }, .chars = &.{'!'}, .chars_unmodified = &.{'1'} },
        .{ .vk = 0xBF, .info = .{ .scan_code = 0x35 }, .chars = &.{'/'}, .chars_unmodified = &.{'/'} },
        .{ .vk = 0x20, .info = .{ .scan_code = 0x39 }, .chars = &.{' '}, .chars_unmodified = &.{' '} },
        // One key that types several units: Hangul, and a surrogate pair.
        .{ .vk = 'A', .info = .{ .scan_code = 0x1E }, .chars = &.{ 0xD55C, 0xAE00 } },
        .{ .vk = 'A', .info = .{ .scan_code = 0x1E }, .chars = &.{ 0xD83D, 0xDC7B } },
    }, "cC1!/ 한글👻");
}

test "ctrl and alt" {
    const cases = [_]struct { Message, []const u8 }{
        .{ testC(.{ .scan_code = 0x2E }, .{ .ctrl = true }, &.{0x03}), "\x03" },
        .{ testC(.{ .scan_code = 0x2E }, .{ .ctrl = true, .caps_lock = true }, &.{0x03}), "\x03" },
        .{ testC(.{ .scan_code = 0x2E }, .{ .ctrl = true, .shift = true }, &.{0x03}), "\x1b[99;6u" },
        .{ testC(.{ .scan_code = 0x2E }, .{ .alt = true }, &.{'c'}), "\x1bc" },
        .{ testC(.{ .scan_code = 0x2E }, .{ .alt = true, .shift = true }, &.{'C'}), "\x1bC" },
        .{ testC(.{ .scan_code = 0x2E }, .{ .ctrl = true, .alt = true }, &.{}), "\x1b\x03" },
        .{ .{ .vk = 0x20, .info = .{ .scan_code = 0x39 }, .mods = .{ .ctrl = true }, .chars = &.{' '}, .chars_without_ctrl = &.{' '}, .chars_unmodified = &.{' '} }, "\x00" },
        .{ .{ .vk = '6', .info = .{ .scan_code = 0x07 }, .mods = .{ .ctrl = true, .shift = true }, .chars = &.{0x1E}, .chars_without_ctrl = &.{'^'}, .chars_unmodified = &.{'6'} }, "\x1e" },
        // Windows gives no character at all for these.
        .{ .{ .vk = 0xBF, .info = .{ .scan_code = 0x35 }, .mods = .{ .ctrl = true }, .chars_without_ctrl = &.{'/'}, .chars_unmodified = &.{'/'} }, "\x1f" },
        .{ .{ .vk = 0xBA, .info = .{ .scan_code = 0x27 }, .mods = .{ .ctrl = true }, .chars_without_ctrl = &.{';'}, .chars_unmodified = &.{';'} }, "\x1b[59;5u" },
        // Russian "с"
        .{ .{ .vk = 'C', .info = .{ .scan_code = 0x2E }, .mods = .{ .ctrl = true }, .chars = &.{0x03}, .chars_without_ctrl = &.{0x0441}, .chars_unmodified = &.{0x0441} }, "\x03" },
    };
    for (cases) |case| try expectBytes(test_legacy, &.{case[0]}, case[1]);
}

test "AltGr" {
    // AltGr is the right Alt key, for which Windows also presses the left Ctrl
    // key. This is German AltGr+Q.
    const ctrl: input.Mods = .{ .ctrl = true };
    const altgr: input.Mods = .{ .ctrl = true, .alt = true, .sides = .{ .alt = .right } };
    const at: Message = .{
        .vk = 'Q',
        .info = .{ .scan_code = 0x10 },
        .mods = altgr,
        .chars = &.{'@'},
        .chars_without_ctrl = &.{'q'},
        .chars_unmodified = &.{'q'},
    };

    var keyboard: Keyboard = .{};
    const event = keyboard.event(at).?;
    try std.testing.expectEqualStrings("@", event.utf8);
    try std.testing.expectEqual(input.Mods{ .ctrl = true, .alt = true }, event.consumed_mods);

    // The record is from the "win32: other layouts" test of the key encoder.
    try expectBytes(test_win32, &.{at}, "\x1b[81;16;64;1;9;1_");
    try expectBytes(test_kitty, &.{at}, "@");
    try expectBytes(test_legacy, &.{at}, "@");
    try expectBytes(.{ .alt_esc_prefix = true, .modify_other_keys_state_2 = true }, &.{at}, "@");

    // German AltGr+E and AltGr with "+"
    for ([_]struct { u16, []const u8 }{ .{ 0x20AC, "€" }, .{ '~', "~" } }) |case| {
        var msg = at;
        msg.chars = &.{case[0]};
        try expectBytes(test_legacy, &.{msg}, case[1]);
    }

    // Programs get the Ctrl key that Windows presses, as in a console.
    try expectBytes(test_win32, &.{
        .{ .vk = 0x11, .info = .{ .scan_code = 0x1D }, .mods = ctrl },
        .{ .vk = 0x12, .info = .{ .scan_code = 0x38, .extended = true }, .mods = altgr },
        at,
        .{ .vk = 'Q', .info = .{ .scan_code = 0x10, .was_down = true, .up = true }, .mods = altgr },
        .{ .vk = 0x11, .info = .{ .scan_code = 0x1D, .was_down = true, .up = true }, .mods = .{ .alt = true, .sides = .{ .alt = .right } } },
        .{ .vk = 0x12, .info = .{ .scan_code = 0x38, .extended = true, .was_down = true, .up = true } },
    }, "\x1b[17;29;0;1;8;1_\x1b[18;56;0;1;265;1_" ++
        "\x1b[81;16;64;1;9;1_\x1b[81;16;64;0;9;1_" ++
        "\x1b[17;29;0;0;1;1_\x1b[18;56;0;0;256;1_");

    // With Shift, which is then also part of what typed the text.
    var shifted = at;
    shifted.mods.shift = true;
    shifted.chars = &.{0x1E9E};
    try std.testing.expectEqual(
        input.Mods{ .shift = true, .ctrl = true, .alt = true },
        keyboard.event(shifted).?.consumed_mods,
    );

    // Ctrl+Alt that types nothing is a shortcut.
    try std.testing.expectEqual(
        input.Mods{},
        keyboard.event(testC(.{ .scan_code = 0x2E }, .{ .ctrl = true, .alt = true }, &.{})).?.consumed_mods,
    );
}

/// A press or release of the German "^" key, which is a dead key.
fn testCircumflex(up: bool, chars: []const u16, dead_char: ?u16) Message {
    return .{
        .vk = 0xDC,
        .info = .{ .scan_code = 0x29, .was_down = up, .up = up },
        .chars = chars,
        .dead_char = dead_char,
        .chars_unmodified = &.{'^'},
    };
}

fn testLetter(vk: u16, scan_code: u8, char: u16, chars: []const u16) Message {
    return .{
        .vk = vk,
        .info = .{ .scan_code = scan_code },
        .chars = chars,
        .chars_unmodified = &.{char},
    };
}

test "dead keys" {
    // What Windows types after "^" on a German keyboard.
    const dead = testCircumflex(false, &.{}, '^');
    const dead_release = testCircumflex(true, &.{}, null);
    const e = testLetter('E', 0x12, 'e', &.{0xEA});
    const x = testLetter('X', 0x2D, 'x', &.{ '^', 'x' });
    const enter: Message = .{ .vk = 0x0D, .info = .{ .scan_code = 0x1C }, .chars = &.{ '^', '\r' } };
    const backspace: Message = .{ .vk = 0x08, .info = .{ .scan_code = 0x0E }, .chars = &.{ '^', 0x08 } };
    const escape: Message = .{ .vk = 0x1B, .info = .{ .scan_code = 0x01 }, .chars = &.{ '^', 0x1B } };
    const escape_release: Message = .{ .vk = 0x1B, .info = .{ .scan_code = 0x01, .was_down = true, .up = true } };
    const a = testLetter('A', 0x1E, 'a', &.{'a'});

    const Case = struct { []const Message, []const u8 };
    const text_cases = [_]Case{
        // The dead key itself sends nothing.
        .{ &.{ dead, dead_release }, "" },
        // The key combines with the accent, or types both.
        .{ &.{ dead, dead_release, e }, "ê" },
        .{ &.{ dead, dead_release, x }, "^x" },
        .{ &.{ dead, dead_release, testLetter(0x20, 0x39, ' ', &.{'^'}) }, "^" },
        // Two dead keys, the same or another
        .{ &.{ dead, dead_release, testCircumflex(false, &.{ '^', '^' }, null) }, "^^" },
        .{ &.{ dead, dead_release, testLetter(0xDD, 0x0D, 0xB4, &.{ '^', 0xB4 }) }, "^´" },
        // Keys that don't type text still do what they do.
        .{ &.{ dead, dead_release, enter }, "^\r" },
        .{ &.{ dead, dead_release, backspace }, "^\x7f" },
        // Escape only cancels the dead key.
        .{ &.{ dead, dead_release, escape, escape_release, a }, "a" },
    };
    for (text_cases) |case| try expectBytes(test_legacy, case[0], case[1]);

    // The dead key sends nothing in the modes that report every key either.
    const kitty_cases = [_]Case{
        .{ &.{ dead, dead_release, e }, "ê" },
        .{ &.{ dead, dead_release, x }, "^x" },
        .{ &.{ dead, dead_release, backspace }, "^\x7f" },
        .{ &.{ dead, dead_release, escape, escape_release, a }, "a" },
    };
    for (kitty_cases) |case| try expectBytes(test_kitty, case[0], case[1]);
    const win32_cases = [_]Case{
        .{ &.{ dead, dead_release, e }, "\x1b[69;18;234;1;0;1_" },
        .{ &.{ dead, dead_release, x }, "^\x1b[88;45;120;1;0;1_" },
        .{ &.{ dead, dead_release, enter }, "^\x1b[13;28;13;1;0;1_" },
        .{ &.{ dead, dead_release, escape, escape_release, a }, "\x1b[65;30;97;1;0;1_" },
    };
    for (win32_cases) |case| try expectBytes(test_win32, case[0], case[1]);
}

test "the accent of a dead key is shown until it is typed" {
    const Case = struct { Message, ?u16 };
    const cases = [_]Case{
        .{ testCircumflex(false, &.{}, '^'), '^' },
        .{ testCircumflex(true, &.{}, null), '^' },
        // Keys that type nothing leave the accent. Windows also does so for
        // the control characters of Ctrl.
        .{ .{ .vk = 0x10, .info = .{ .scan_code = 0x2A } }, '^' },
        .{ .{ .vk = 0x25, .info = .{ .scan_code = 0x4B, .extended = true } }, '^' },
        .{ testC(.{ .scan_code = 0x2E }, .{ .ctrl = true }, &.{0x03}), '^' },
        .{ testLetter('E', 0x12, 'e', &.{0xEA}), null },
        // Spanish AltGr+4 is a dead key too.
        .{ .{ .vk = '4', .info = .{ .scan_code = 0x05 }, .mods = .{ .ctrl = true, .alt = true }, .dead_char = '~' }, '~' },
        .{ testLetter('X', 0x2D, 'x', &.{ '~', 'x' }), null },
    };

    var keyboard: Keyboard = .{};
    for (cases) |case| {
        var msg = case[0];
        _ = keyboard.takeAccent(&msg);
        try std.testing.expectEqual(case[1], keyboard.accent);

        const event = keyboard.event(msg).?;
        if (msg.dead_char) |char| {
            var buf: [3]u8 = undefined;
            const len = try std.unicode.utf8Encode(char, &buf);
            try std.testing.expect(event.composing);
            try std.testing.expectEqualStrings(buf[0..len], event.utf8);
        } else if (!msg.info.up) try std.testing.expect(!event.composing);
    }
}

test "keys without text" {
    const cases = [_]struct { Message, []const u8 }{
        .{ .{ .vk = 0x0D, .info = .{ .scan_code = 0x1C }, .chars = &.{'\r'}, .chars_unmodified = &.{'\r'} }, "\r" },
        .{ .{ .vk = 0x09, .info = .{ .scan_code = 0x0F }, .chars = &.{'\t'}, .chars_unmodified = &.{'\t'} }, "\t" },
        .{ .{ .vk = 0x08, .info = .{ .scan_code = 0x0E }, .chars = &.{0x08}, .chars_unmodified = &.{0x08} }, "\x7f" },
        .{ .{ .vk = 0x08, .info = .{ .scan_code = 0x0E }, .mods = .{ .ctrl = true }, .chars = &.{0x7F}, .chars_without_ctrl = &.{0x08}, .chars_unmodified = &.{0x08} }, "\x08" },
        .{ .{ .vk = 0x1B, .info = .{ .scan_code = 0x01 }, .chars = &.{0x1B}, .chars_unmodified = &.{0x1B} }, "\x1b" },
        .{ .{ .vk = 0x26, .info = .{ .scan_code = 0x48, .extended = true } }, "\x1b[A" },
        .{ .{ .vk = 0x25, .info = .{ .scan_code = 0x4B, .extended = true }, .mods = .{ .ctrl = true } }, "\x1b[1;5D" },
        .{ .{ .vk = 0x2E, .info = .{ .scan_code = 0x53, .extended = true } }, "\x1b[3~" },
        .{ .{ .vk = 0x70, .info = .{ .scan_code = 0x3B } }, "\x1bOP" },
        .{ .{ .vk = 0x7B, .info = .{ .scan_code = 0x58 } }, "\x1b[24~" },
    };
    for (cases) |case| try expectBytes(test_legacy, &.{case[0]}, case[1]);
}

test "press, repeat, and release" {
    const press: Message = testC(.{ .scan_code = 0x2E }, .{ .ctrl = true }, &.{0x03});
    const repeat: Message = testC(.{ .scan_code = 0x2E, .was_down = true }, .{ .ctrl = true }, &.{0x03});
    const release: Message = testC(.{ .scan_code = 0x2E, .was_down = true, .up = true }, .{ .ctrl = true }, &.{});

    try expectBytes(test_legacy, &.{ press, repeat, release }, "\x03\x03");
    try expectBytes(
        test_kitty,
        &.{ press, repeat, release },
        "\x1b[99;5u\x1b[99;5:2u\x1b[99;5:3u",
    );
    // The release repeats the character of the press, even if other keys were
    // pressed in between.
    try expectBytes(
        test_win32,
        &.{
            press,
            .{ .vk = 'D', .info = .{ .scan_code = 0x20 }, .mods = .{ .ctrl = true }, .chars = &.{0x04} },
            release,
        },
        "\x1b[67;46;3;1;8;1_\x1b[68;32;4;1;8;1_\x1b[67;46;3;0;8;1_",
    );
}

test "win32-input-mode gets what Windows reported" {
    // These are from the "win32: Windows key data" test of the key encoder.
    const cases = [_]struct { Message, []const u8 }{
        // German "ü"
        .{ .{ .vk = 0xBA, .info = .{ .scan_code = 0x1A }, .chars = &.{0xFC}, .chars_unmodified = &.{0xFC} }, "\x1b[186;26;252;1;0;1_" },
        .{ .{ .vk = 0xBA, .info = .{ .scan_code = 0x1A }, .mods = .{ .ctrl = true }, .chars = &.{0x1B}, .chars_without_ctrl = &.{0xFC}, .chars_unmodified = &.{0xFC} }, "\x1b[186;26;27;1;8;1_" },
        // German Ctrl with "<" types nothing.
        .{ .{ .vk = 0xE2, .info = .{ .scan_code = 0x56 }, .mods = .{ .ctrl = true }, .chars_without_ctrl = &.{'<'}, .chars_unmodified = &.{'<'} }, "\x1b[226;86;0;1;8;1_" },
        // Swedish Ctrl with "-"
        .{ .{ .vk = 0xBD, .info = .{ .scan_code = 0x35 }, .mods = .{ .ctrl = true }, .chars = &.{0x1F}, .chars_without_ctrl = &.{'-'}, .chars_unmodified = &.{'-'} }, "\x1b[189;53;31;1;8;1_" },
        // Keypad Enter
        .{ .{ .vk = 0x0D, .info = .{ .scan_code = 0x1C, .extended = true }, .chars = &.{'\r'} }, "\x1b[13;28;13;1;256;1_" },
        // A surrogate pair is two records.
        .{ .{ .vk = 'A', .info = .{ .scan_code = 0x1E }, .chars = &.{ 0xD83D, 0xDE00 } }, "\x1b[65;30;55357;1;0;1_\x1b[65;30;56832;1;0;1_" },
    };
    for (cases) |case| try expectBytes(test_win32, &.{case[0]}, case[1]);
}

fn expectKey(expected: input.Key, msg: Message) !void {
    var keyboard: Keyboard = .{};
    try std.testing.expectEqual(expected, keyboard.event(msg).?.key);
}

test "keys that aren't what their scan code says" {
    // Hangul and Hanja, in the place of the right Alt and Ctrl keys or as
    // their own keys. They must not act as modifiers.
    const lang_keys = [_]struct { Message, []const u8 }{
        .{ .{ .vk = 0x15, .info = .{ .scan_code = 0x38, .extended = true } }, "\x1b[21;56;0;1;256;1_" },
        .{ .{ .vk = 0x15, .info = .{ .scan_code = 0xF2 } }, "\x1b[21;242;0;1;0;1_" },
        .{ .{ .vk = 0x19, .info = .{ .scan_code = 0x1D, .extended = true } }, "\x1b[25;29;0;1;256;1_" },
        .{ .{ .vk = 0x19, .info = .{ .scan_code = 0xF1 } }, "\x1b[25;241;0;1;0;1_" },
    };
    for (lang_keys) |case| {
        try expectKey(.unidentified, case[0]);
        try expectBytes(test_legacy, &.{case[0]}, "");
        try expectBytes(test_win32, &.{case[0]}, case[1]);
    }
    try expectKey(.alt_right, .{ .vk = 0x12, .info = .{ .scan_code = 0x38, .extended = true } });

    // Alt+PrintScreen (SysRq), and Ctrl+Pause (Break)
    try expectKey(.print_screen, .{ .vk = 0x2C, .info = .{ .scan_code = 0x54 } });
    try expectKey(.print_screen, .{ .vk = 0x2C, .info = .{ .scan_code = 0x37, .extended = true } });
    try expectKey(.pause, .{ .vk = 0x03, .info = .{ .scan_code = 0x46, .extended = true } });
    try expectKey(.pause, .{ .vk = 0x13, .info = .{ .scan_code = 0x45 } });
    try expectKey(.num_lock, .{ .vk = 0x90, .info = .{ .scan_code = 0x45, .extended = true } });

    // Break keeps the values that make the console host send a break.
    try expectBytes(test_win32, &.{
        .{ .vk = 0x03, .info = .{ .scan_code = 0x46, .extended = true }, .mods = .{ .ctrl = true }, .chars = &.{0x03} },
    }, "\x1b[3;70;3;1;264;1_");
}

test "keys without a scan code" {
    // The scan codes are what MapVirtualKeyExW returns on Windows 11.
    try expectKey(.key_a, .{ .vk = 'A', .info = .{ .scan_code = 0 }, .mapped_scan_code = 0x1E });
    try expectKey(.audio_volume_up, .{ .vk = 0xAF, .info = .{ .scan_code = 0 }, .mapped_scan_code = 0xE030 });
    try expectKey(.numpad_8, .{ .vk = 0x68, .info = .{ .scan_code = 0 }, .mapped_scan_code = 0x48 });
    try expectKey(.numpad_divide, .{ .vk = 0x6F, .info = .{ .scan_code = 0 }, .mapped_scan_code = 0xE035 });

    // These come without the prefix or with another one.
    try expectKey(.arrow_up, .{ .vk = 0x26, .info = .{ .scan_code = 0 }, .mapped_scan_code = 0x48 });
    try expectKey(.home, .{ .vk = 0x24, .info = .{ .scan_code = 0 }, .mapped_scan_code = 0x47 });
    try expectKey(.delete, .{ .vk = 0x2E, .info = .{ .scan_code = 0 }, .mapped_scan_code = 0x53 });
    try expectKey(.num_lock, .{ .vk = 0x90, .info = .{ .scan_code = 0 }, .mapped_scan_code = 0x45 });
    try expectKey(.pause, .{ .vk = 0x13, .info = .{ .scan_code = 0 }, .mapped_scan_code = 0xE11D });
    try expectKey(.print_screen, .{ .vk = 0x2C, .info = .{ .scan_code = 0 }, .mapped_scan_code = 0x54 });

    try expectKey(.unidentified, .{ .vk = 0xFF, .info = .{ .scan_code = 0 } });
}

test "releases without a scan code" {
    // Both keys are held at the same time.
    const release: Message.Info = .{ .scan_code = 0, .was_down = true, .up = true };
    var keyboard: Keyboard = .{};
    _ = keyboard.event(.{ .vk = 'A', .info = .{ .scan_code = 0 }, .chars = &.{'a'} });
    _ = keyboard.event(.{ .vk = 'B', .info = .{ .scan_code = 0 }, .chars = &.{'b'} });
    try std.testing.expectEqual('a', keyboard.event(.{ .vk = 'A', .info = release }).?.win32.unicode_char);
    try std.testing.expectEqual('b', keyboard.event(.{ .vk = 'B', .info = release }).?.win32.unicode_char);
}

test "injected text" {
    const press: Message.Info = .{ .scan_code = 0 };
    const release: Message.Info = .{ .scan_code = 0, .was_down = true, .up = true };
    try expectKey(.unidentified, .{ .vk = 0xE7, .info = press, .chars = &.{0xAC00} });

    // A surrogate pair comes as two keys.
    const messages: []const Message = &.{
        .{ .vk = 0xE7, .info = press, .chars = &.{0xAC00} },
        .{ .vk = 0xE7, .info = release },
        .{ .vk = 0xE7, .info = press, .chars = &.{0xD83D} },
        .{ .vk = 0xE7, .info = release },
        .{ .vk = 0xE7, .info = press, .chars = &.{0xDC7B} },
        .{ .vk = 0xE7, .info = release },
        .{ .vk = 0xE7, .info = press, .chars = &.{'a'} },
        .{ .vk = 0xE7, .info = release },
    };
    try expectBytes(test_legacy, messages, "가👻a");
    try expectBytes(test_win32, messages[2..5], "\x1b[231;0;0;0;0;1_" ++
        "\x1b[231;0;55357;1;0;1_\x1b[231;0;56443;1;0;1_");
}

test "keys used by an input method" {
    try expectBytes(test_win32, &.{
        .{ .vk = 0xE5, .info = .{ .scan_code = 0x22 }, .chars_unmodified = &.{'g'} },
    }, "");

    // Its release comes with the real key, which was never pressed for the
    // shell.
    const release: Message = .{
        .vk = 'G',
        .info = .{ .scan_code = 0x22, .was_down = true, .up = true },
        .chars_unmodified = &.{'g'},
    };
    for ([_]input.key_encode.Options{ test_win32, test_kitty }) |opts| {
        try expectBytes(opts, &.{
            .{ .vk = 0xE5, .info = .{ .scan_code = 0x22 }, .chars_unmodified = &.{'g'} },
            release,
        }, "");
    }

    // The input method gives a key back after it committed the text.
    try expectBytes(test_win32, &.{
        .{ .vk = 0xE5, .info = .{ .scan_code = 0x39 } },
        .{ .vk = 0x20, .info = .{ .scan_code = 0x39 }, .chars = &.{' '}, .chars_unmodified = &.{' '} },
        .{ .vk = 0x20, .info = .{ .scan_code = 0x39, .was_down = true, .up = true }, .chars_unmodified = &.{' '} },
    }, "\x1b[32;57;32;1;0;1_\x1b[32;57;32;0;0;1_");
}

test "keypad" {
    const cases = [_]struct { Message, []const u8, []const u8 }{
        // Num Lock on
        .{
            .{ .vk = 0x68, .info = .{ .scan_code = 0x48 }, .mods = .{ .num_lock = true }, .chars = &.{'8'}, .chars_unmodified = &.{'8'} },
            "8",
            "\x1b[104;72;56;1;32;1_",
        },
        // Num Lock off, so these are navigation keys.
        .{ .{ .vk = 0x26, .info = .{ .scan_code = 0x48 } }, "\x1b[A", "\x1b[38;72;0;1;0;1_" },
        .{ .{ .vk = 0x2D, .info = .{ .scan_code = 0x52 } }, "\x1b[2~", "\x1b[45;82;0;1;0;1_" },
        .{ .{ .vk = 0x2E, .info = .{ .scan_code = 0x53 } }, "\x1b[3~", "\x1b[46;83;0;1;0;1_" },
        .{ .{ .vk = 0x0C, .info = .{ .scan_code = 0x4C } }, "\x1b[E", "\x1b[12;76;0;1;0;1_" },
        .{ .{ .vk = 0x6B, .info = .{ .scan_code = 0x4E }, .chars = &.{'+'}, .chars_unmodified = &.{'+'} }, "+", "\x1b[107;78;43;1;0;1_" },
        .{ .{ .vk = 0x0D, .info = .{ .scan_code = 0x1C, .extended = true }, .chars = &.{'\r'} }, "\r", "\x1b[13;28;13;1;256;1_" },
    };
    for (cases) |case| {
        try expectBytes(test_legacy, &.{case[0]}, case[1]);
        try expectBytes(test_win32, &.{case[0]}, case[2]);
    }
}

test "modifier keys" {
    var keyboard: Keyboard = .{};

    // The event of a modifier key has its own modifier while it is held, no
    // matter what the state says.
    const press = keyboard.event(.{ .vk = 0x11, .info = .{ .scan_code = 0x1D, .extended = true } }).?;
    try std.testing.expectEqual(input.Key.control_right, press.key);
    try std.testing.expectEqual(input.Mods{ .ctrl = true, .sides = .{ .ctrl = .right } }, press.mods);

    const release = keyboard.event(.{
        .vk = 0x10,
        .info = .{ .scan_code = 0x2A, .was_down = true, .up = true },
        .mods = .{ .shift = true, .alt = true },
    }).?;
    try std.testing.expectEqual(input.Key.shift_left, release.key);
    try std.testing.expectEqual(input.Mods{ .alt = true }, release.mods);

    try expectBytes(test_win32, &.{
        .{ .vk = 0x11, .info = .{ .scan_code = 0x1D, .extended = true } },
    }, "\x1b[17;29;0;1;260;1_");
}

test "bindings" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var config = try @import("../../config.zig").Config.default(alloc);
    defer config.deinit();
    try config.keybind.parseCLI(alloc, "ctrl+alt+c=new_tab");

    const cases = [_]struct { Message, std.meta.Tag(input.Binding.Action) }{
        .{ .{ .vk = 0x0D, .info = .{ .scan_code = 0x1C }, .mods = .{ .ctrl = true }, .chars = &.{'\n'}, .chars_without_ctrl = &.{'\r'} }, .toggle_fullscreen },
        .{ .{ .vk = 0xBC, .info = .{ .scan_code = 0x33 }, .mods = .{ .ctrl = true, .shift = true }, .chars_without_ctrl = &.{'<'}, .chars_unmodified = &.{','} }, .reload_config },
        .{ testC(.{ .scan_code = 0x2E }, .{ .ctrl = true, .shift = true }, &.{0x03}), .copy_to_clipboard },
        .{ testC(.{ .scan_code = 0x2E }, .{ .ctrl = true, .alt = true }, &.{}), .new_tab },
    };
    for (cases) |case| {
        var keyboard: Keyboard = .{};
        const entry = config.keybind.set.getEvent(keyboard.event(case[0]).?).?;
        try std.testing.expectEqual(case[1], std.meta.activeTag(entry.value_ptr.leaf.action));
    }
}
