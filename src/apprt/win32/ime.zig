//! Text from an input method, such as the one for Hangul, through IMM32.
//!
//! The surface passes the messages on and gets back the text that was committed
//! and the text that is still being composed (the preedit). All it has to tell
//! the input method is where the cursor is.
const std = @import("std");
const Allocator = std.mem.Allocator;
const apprt = @import("../../apprt.zig");
const input = @import("../../input.zig");
const windows = @import("../../os/main.zig").windows;
const imm32 = windows.exp.imm32;
const user32 = windows.exp.user32;

const log = std.log.scoped(.win32);

/// What to do for a message. The commit goes first, because the preedit is
/// what comes after it.
pub const Update = struct {
    commit: ?[]const u16 = null,
    preedit: union(enum) {
        keep,
        clear,
        show: []const u16,
    } = .keep,
};

/// Follows the messages of a composition. This calls no Win32, so that it can
/// be tested without an input method.
pub const Composition = struct {
    /// The preedit that is shown, if any. This and the others are hashes since
    /// they are only compared.
    shown: ?u64 = null,

    /// The last text that was committed.
    last_result: ?u64 = null,

    /// The text that was committed because the composition ended without a
    /// message for it. If that message still comes, it is a duplicate.
    recovered: ?u64 = null,

    pub const Message = union(enum) {
        /// WM_IME_STARTCOMPOSITION
        start,

        /// WM_IME_COMPOSITION
        composition: struct {
            /// The GCS_RESULTSTR text, if the message has it.
            result: ?[]const u16 = null,

            /// The GCS_COMPSTR text, if the message has it.
            preedit: ?[]const u16 = null,

            /// The message has no flags at all.
            canceled: bool = false,
        },

        /// WM_IME_ENDCOMPOSITION, with the GCS_RESULTSTR text at that time.
        /// That can be text that was already committed.
        end: []const u16,
    };

    /// The text in the update is that of the message.
    pub fn handle(self: *Composition, msg: Message) Update {
        switch (msg) {
            .start => {
                self.recovered = null;
                return .{};
            },

            .composition => |changes| {
                var update: Update = .{};
                var preedit = changes.preedit;
                if (changes.result) |result| if (result.len > 0) {
                    const hash = textHash(result);
                    if (self.recovered != hash) update.commit = result;
                    self.recovered = null;
                    self.last_result = hash;

                    // What is still being composed comes in the same message.
                    if (preedit == null) preedit = &.{};
                };
                if (changes.canceled) preedit = &.{};
                if (preedit) |text| update.preedit = self.setPreedit(text);
                return update;
            },

            .end => |result| {
                self.recovered = null;
                const shown = self.shown orelse return .{};
                self.shown = null;

                var update: Update = .{ .preedit = .clear };
                if (result.len > 0) {
                    const hash = textHash(result);
                    if (hash == shown or hash != self.last_result) {
                        update.commit = result;
                        self.recovered = hash;
                        self.last_result = hash;
                    }
                }
                return update;
            },
        }
    }

    fn setPreedit(self: *Composition, text: []const u16) @FieldType(Update, "preedit") {
        if (text.len > 0) {
            // This is new text, which can be the same.
            self.recovered = null;
            self.shown = textHash(text);
            return .{ .show = text };
        }
        if (self.shown == null) return .keep;
        self.shown = null;
        return .clear;
    }

    fn textHash(text: []const u16) u64 {
        return std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(text));
    }
};

/// The input method of a window. This has the calls to IMM32.
pub const Ime = struct {
    composition: Composition = .{},

    /// Where the input method was last told that the cursor is.
    cursor: ?windows.RECT = null,

    /// The timer that runs during a composition. The cursor can move at any
    /// time then, because the shell answers what was typed before.
    pub const timer_id = 1;
    const timer_ms = 50;

    /// Handle a WM_IME_STARTCOMPOSITION. `setCursor` has to be called after
    /// this, and then on every WM_TIMER with our timer.
    pub fn start(self: *Ime, hwnd: windows.HWND) void {
        self.cursor = null;
        _ = self.composition.handle(.start);
        if (user32.SetTimer(hwnd, timer_id, timer_ms, null) == 0) {
            log.warn("failed to set input method timer err={}", .{windows.GetLastError()});
        }
    }

    /// Handle a WM_IME_COMPOSITION or a WM_IME_ENDCOMPOSITION. These must not
    /// reach DefWindowProcW, which would type the text a second time.
    pub fn message(
        self: *Ime,
        arena: Allocator,
        hwnd: windows.HWND,
        msg: windows.UINT,
        lparam: windows.LPARAM,
    ) Allocator.Error!Update {
        const himc = imm32.ImmGetContext(hwnd);
        defer if (himc) |v| {
            _ = imm32.ImmReleaseContext(hwnd, v);
        };

        if (msg == windows.WM_IME_ENDCOMPOSITION) {
            _ = user32.KillTimer(hwnd, timer_id);
            return self.composition.handle(.{
                .end = try string(arena, himc, windows.GCS_RESULTSTR),
            });
        }

        return self.composition.handle(.{ .composition = .{
            .result = if (lparam & windows.GCS_RESULTSTR != 0)
                try string(arena, himc, windows.GCS_RESULTSTR)
            else
                null,
            .preedit = if (lparam & windows.GCS_COMPSTR != 0)
                try string(arena, himc, windows.GCS_COMPSTR)
            else
                null,
            .canceled = lparam == 0,
        } });
    }

    fn string(
        arena: Allocator,
        himc_: ?windows.HIMC,
        index: windows.DWORD,
    ) Allocator.Error![]const u16 {
        const himc = himc_ orelse return &.{};

        // The lengths are in bytes, and negative for an error.
        const len = imm32.ImmGetCompositionStringW(himc, index, null, 0);
        if (len <= 0) return &.{};
        const buf = try arena.alloc(u16, @as(usize, @intCast(len)) / 2);
        const written = imm32.ImmGetCompositionStringW(
            himc,
            index,
            buf.ptr,
            @intCast(buf.len * 2),
        );
        if (written <= 0) return &.{};
        return buf[0..@min(@as(usize, @intCast(written)) / 2, buf.len)];
    }

    /// Commit what is being composed. The messages for that come before this
    /// returns, or later.
    pub fn complete(hwnd: windows.HWND) void {
        const himc = imm32.ImmGetContext(hwnd) orelse return;
        defer _ = imm32.ImmReleaseContext(hwnd, himc);
        _ = imm32.ImmNotifyIME(
            himc,
            windows.NI_COMPOSITIONSTR,
            windows.CPS_COMPLETE,
            0,
        );
    }

    /// Tell the input method where the cursor is, in pixels of the client
    /// area, so that its candidate window opens next to it and not over it.
    pub fn setCursor(self: *Ime, hwnd: windows.HWND, rect: windows.RECT) void {
        if (std.meta.eql(self.cursor, rect)) return;
        const himc = imm32.ImmGetContext(hwnd) orelse return;
        defer _ = imm32.ImmReleaseContext(hwnd, himc);
        self.cursor = rect;

        _ = imm32.ImmSetCandidateWindow(himc, &.{
            .dwIndex = 0,
            .dwStyle = windows.CFS_EXCLUDE,
            .ptCurrentPos = .{ .x = rect.left, .y = rect.bottom },
            .rcArea = rect,
        });

        // The composition window is hidden, but some input methods go by it.
        _ = imm32.ImmSetCompositionWindow(himc, &.{
            .dwStyle = windows.CFS_POINT,
            .ptCurrentPos = .{ .x = rect.left, .y = rect.top },
            .rcArea = rect,
        });
    }
};

/// The lParam to give DefWindowProcW for a WM_IME_SETCONTEXT. It hides the
/// composition window, since we draw the preedit.
pub fn contextFlags(lparam: windows.LPARAM) windows.LPARAM {
    return lparam & ~@as(windows.LPARAM, windows.ISC_SHOWUICOMPOSITIONWINDOW);
}

/// The cell of the cursor and the preedit, from the unscaled position of the
/// core. That one is the middle of the bottom of the cell.
pub fn cursorRect(pos: apprt.IMEPos, cell_width: u32) windows.RECT {
    const cell: f64 = @floatFromInt(cell_width);
    const left = pos.x - cell / 2;
    return .{
        .left = @intFromFloat(@floor(left)),
        .top = @intFromFloat(@floor(pos.y - pos.height)),
        // The width is zero without a preedit, and can be negative in the last
        // column.
        .right = @intFromFloat(@ceil(left + @max(pos.width, cell))),
        .bottom = @intFromFloat(@ceil(pos.y)),
    };
}

test cursorRect {
    const testing = std.testing;
    // The third cell of the second row, with cells of 9x20
    const pos: apprt.IMEPos = .{ .x = 22.5, .y = 40, .width = 0, .height = 20 };
    try testing.expectEqual(
        windows.RECT{ .left = 18, .top = 20, .right = 27, .bottom = 40 },
        cursorRect(pos, 9),
    );

    var preedit = pos;
    preedit.width = 18;
    try testing.expectEqual(
        windows.RECT{ .left = 18, .top = 20, .right = 36, .bottom = 40 },
        cursorRect(preedit, 9),
    );
}

/// The event that types committed text. It has no key, and unlike a paste it
/// is never confirmed or bracketed.
pub fn commitEvent(utf8: []const u8) input.KeyEvent {
    return .{ .utf8 = utf8 };
}

/// Checks what a sequence of messages does: "+" is a commit, and the preedit
/// is in brackets.
fn expectUpdates(messages: []const Composition.Message, expected: []const u8) !void {
    var composition: Composition = .{};
    var buf: [256]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    for (messages) |msg| {
        const update = composition.handle(msg);
        if (update.commit) |text| try writer.print("+{f}", .{std.unicode.fmtUtf16Le(text)});
        switch (update.preedit) {
            .keep => {},
            .clear => try writer.writeAll("[]"),
            .show => |text| try writer.print("[{f}]", .{std.unicode.fmtUtf16Le(text)}),
        }
    }
    try std.testing.expectEqualStrings(expected, writer.buffered());
}

const L = std.unicode.utf8ToUtf16LeStringLiteral;

test "typing on commits before the next preedit" {
    // The keys "gksks"
    try expectUpdates(&.{
        .{ .composition = .{ .preedit = L("ㅎ") } },
        .{ .composition = .{ .preedit = L("하") } },
        .{ .composition = .{ .preedit = L("한") } },
        .{ .composition = .{ .result = L("하"), .preedit = L("나") } },
        .{ .composition = .{ .preedit = L("난") } },
        .{ .composition = .{ .result = L("난") } },
        .{ .end = L("난") },
    }, "[ㅎ][하][한]+하[나][난]+난[]");
}

test "canceling a composition removes the preedit" {
    // Without flags, and with the last letter deleted
    try expectUpdates(&.{
        .{ .composition = .{ .preedit = L("ㅎ") } },
        .{ .composition = .{ .canceled = true } },
        .{ .end = L("") },
    }, "[ㅎ][]");
    try expectUpdates(&.{
        .{ .composition = .{ .preedit = L("ㅎ") } },
        .{ .composition = .{ .preedit = L("") } },
        .{ .end = L("") },
    }, "[ㅎ][]");

    // Only the end, while the context still has the text from before
    try expectUpdates(&.{
        .{ .composition = .{ .result = L("한"), .preedit = L("ㄱ") } },
        .{ .end = L("한") },
    }, "+한[ㄱ][]");
}

test "other changes keep the preedit" {
    try expectUpdates(&.{
        .{ .composition = .{ .preedit = L("하") } },
        .{ .composition = .{} },
        .{ .composition = .{ .result = L("하") } },
    }, "[하]+하[]");
}

test "text that comes after the end" {
    try expectUpdates(&.{
        .{ .composition = .{ .preedit = L("한") } },
        .{ .end = L("") },
        .{ .composition = .{ .result = L("한") } },
        .{ .composition = .{ .preedit = L("ㄱ") } },
    }, "[한][]+한[ㄱ]");
}

test "text is committed once" {
    // The end already had the text of the message that comes after it.
    try expectUpdates(&.{
        .{ .composition = .{ .preedit = L("한") } },
        .{ .end = L("한") },
        .{ .composition = .{ .result = L("한") } },
    }, "[한]+한[]");

    // The message never came, and the next composition has no preedit.
    try expectUpdates(&.{
        .{ .composition = .{ .preedit = L("한") } },
        .{ .end = L("한") },
        .start,
        .{ .composition = .{ .result = L("한") } },
    }, "[한]+한[]+한");

    // The same text typed again isn't a duplicate.
    try expectUpdates(&.{
        .{ .composition = .{ .preedit = L("가") } },
        .{ .composition = .{ .result = L("가"), .preedit = L("가") } },
        .{ .end = L("가") },
        .{ .composition = .{ .preedit = L("가") } },
        .{ .composition = .{ .result = L("가") } },
        .{ .end = L("가") },
    }, "[가]+가[가]+가[][가]+가[]");
}

test "committed text is sent as it is" {
    const encode = input.key_encode.encode;
    const options: []const input.key_encode.Options = &.{
        .{ .alt_esc_prefix = true },
        .{ .win32_input = true },
        .{ .kitty_flags = .{ .disambiguate = true, .report_events = true, .report_all = true } },
    };
    for (options) |opts| for ([_][]const u8{ "한", "漢字", "👻" }) |text| {
        var buf: [64]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buf);
        try encode(&writer, commitEvent(text), opts);
        try std.testing.expectEqualStrings(text, writer.buffered());
    };
}
