"""Uses the mouse in a real Ghostty window on Windows.

    zig build -Dapp-runtime=win32
    python test/windows/mouse.py [ghostty.exe]

Checks what clicks and drags select, what the wheel scrolls, what a program
that asked for the mouse gets, the shape of the cursor, and that dangerous links
don't open. Only the standard
library is needed. Exits with 1 if a check failed.

This runs in a window station of its own like clipboard.py, because it copies
what is selected to see it. There is no real mouse there, so the messages are
made up. Dragging and hovering with a real one has to be checked by hand.

Only clicks links that Ghostty has to refuse. One that it allows would open in
the browser of the user, so that has to be checked by hand too.
"""

import argparse
import ctypes as c
import os
import sys
import time
from ctypes import wintypes as w

import clipboard
import close
import keys
from keys import user32

WM_SETCURSOR, WM_MOUSEMOVE, WM_CAPTURECHANGED = 0x20, 0x200, 0x215
WM_MOUSEWHEEL, WM_MOUSEHWHEEL = 0x20A, 0x20E

# Down message, up message, wparam of both
LEFT, RIGHT, MIDDLE = (0x201, 0x202, 0), (0x204, 0x205, 0), (0x207, 0x208, 0)
BACK, FORWARD = (0x20B, 0x20C, 1 << 16), (0x20B, 0x20C, 2 << 16)
SWP_NOSIZE, SWP_NOZORDER, SWP_NOACTIVATE = 0x1, 0x4, 0x10

ARROW, IBEAM, HAND, SIZEWE = 32512, 32513, 32649, 32644
HTCLIENT, HTCAPTION, HTRIGHT = 1, 2, 11

for name, restype, argtypes in [
    ("SendMessageW", c.c_ssize_t, [w.HWND, w.UINT, c.c_size_t, c.c_ssize_t]),
    ("ClientToScreen", w.BOOL, [w.HWND, c.c_void_p]),
    ("SetWindowPos", w.BOOL, [w.HWND, w.HWND] + [c.c_int] * 4 + [w.UINT]),
    ("LoadCursorW", w.HANDLE, [w.HINSTANCE, c.c_void_p]),
    ("GetCursor", w.HANDLE, []),
    ("GetCapture", w.HWND, []),
]:
    function = getattr(user32, name)
    function.restype, function.argtypes = restype, argtypes


def pack(x, y):
    return (y & 0xFFFF) << 16 | x & 0xFFFF


class Test(clipboard.Test):
    def __init__(self, window, checks):
        super().__init__(window, checks)
        rect = w.RECT()
        user32.GetClientRect(window.hwnd, c.byref(rect))
        self.width, self.height = rect.right, rect.bottom
        with open(window.output + ".size") as f:
            self.columns, self.rows = map(int, f.read().split())

    def at(self, column, row):
        """The middle of a cell, which a drag to the right has to get past to
        select the cell. There is no padding, but less than a cell can be left
        at the end, so this is only right for the first few rows."""
        return (int((column + 0.5) * self.width / self.columns),
                int((row + 0.5) * self.height / self.rows))

    def post(self, message, wparam, position):
        user32.PostMessageW(self.window.hwnd, message, wparam, pack(*position))
        time.sleep(0.05)

    def move(self, position):
        self.post(WM_MOUSEMOVE, 0, position)

    def down(self, position, button=LEFT):
        self.post(button[0], button[2], position)

    def up(self, position, button=LEFT):
        self.post(button[1], button[2], position)

    def pause(self):
        """Wait until a click doesn't count as another one of the last ones."""
        time.sleep(0.6)

    def click(self, position, times=1, button=LEFT):
        self.pause()
        for _ in range(times):
            self.down(position, button)
            self.up(position, button)

    def drag(self, *positions):
        self.pause()
        self.down(positions[0])
        for position in positions[1:]:
            self.move(position)
        self.up(positions[-1])

    def wheel(self, delta, position, message=WM_MOUSEWHEEL):
        point = w.POINT(*position)
        user32.ClientToScreen(self.window.hwnd, c.byref(point))
        self.post(message, (delta & 0xFFFF) << 16, (point.x, point.y))

    def selected(self, name, select, expected):
        clipboard.put("nothing")
        select()
        self.on_clipboard(name, expected)

    def top_line(self):
        clipboard.put("nothing")
        self.click(self.at(2, 0), 3)
        time.sleep(0.2)
        return clipboard.get_text()

    def hold_ctrl(self, held):
        state = (c.c_ubyte * 256)()
        if held:
            for vk in keys.CTRL:
                state[vk] = 0x80
        user32.SetKeyboardState(state)

    def log(self):
        with open(os.path.join(os.path.dirname(self.window.output), "log"),
                  encoding="utf-8", errors="replace") as f:
            return f.read()

    def cursor(self, name, expected, hit=HTCLIENT):
        user32.SendMessageW(self.window.hwnd, WM_SETCURSOR, self.window.hwnd,
                            WM_MOUSEMOVE << 16 | hit)
        self.shape(name, expected)

    def shape(self, name, expected):
        def current():
            return user32.GetCursor() == user32.LoadCursorW(None, expected)
        self.checks.report(name, keys.wait_for(current, 1))


def shell(path):
    size = os.get_terminal_size()
    with open(path + ".size", "w") as f:
        f.write(f"{size.columns} {size.lines}")
    clipboard.shell(path)


def selects(test):
    at = test.at
    test.print("\x1b[2J\x1b[Hone two-x three\r\nfour five six\r\nseven eight")
    test.selected("drag", lambda: test.drag(at(0, 0), at(2, 0), at(4, 1)),
                  "one two-x three\r\nfour")
    test.selected("double click", lambda: test.click(at(6, 1), 2), "five")
    test.selected("triple click", lambda: test.click(at(6, 1), 3), "four five six")

    test.down(at(5, 0))
    test.checks.report("a button captures the mouse",
                       user32.GetCapture() == test.window.hwnd)
    test.up(at(5, 0))
    test.checks.report("the release lets go of it", not user32.GetCapture())

    above = (at(0, 0)[0], -200)
    test.selected("drag out to the left",
                  lambda: test.drag(at(9, 1), at(3, 1), (-200, at(0, 1)[1])), "four five")
    test.selected("drag out at the top", lambda: test.drag(at(3, 2), at(2, 1), above),
                  "one two-x three\r\nfour five six\r\nsev")
    test.selected("drag out and back in",
                  lambda: test.drag(at(0, 0), above, at(7, 0)), "one two")

    clipboard.put("nothing")
    test.click(at(6, 1), 2)
    clipboard.put("nothing")
    test.up(at(6, 1))
    test.on_clipboard("a release without a press does nothing", "nothing")

    # Another window takes the mouse in the middle of a drag.
    test.pause()
    test.down(at(0, 1))
    test.move(at(4, 1))
    user32.ReleaseCapture()  # Shares the input state of the window
    user32.SendMessageW(test.window.hwnd, WM_CAPTURECHANGED, 0, 0)
    test.on_clipboard("losing the mouse ends a drag", "four")
    test.move(at(8, 1))
    test.up(at(8, 1))
    test.on_clipboard("moving after that selects nothing", "four")

    test.print("\x1b[2J\x1b[Hsee https://example.com/a now")
    test.selected("double click on a link", lambda: test.click(at(10, 0), 2),
                  "https://example.com/a")


def scrolls(test):
    test.print("\x1b[2J\x1b[H" + "\r\n".join(f"line{i}" for i in range(200)))
    middle = test.at(10, 3)

    def number():
        text = test.top_line()
        return int(text[4:]) if text.startswith("line") else None

    bottom = number()
    test.wheel(120, middle)
    tick = bottom - number()
    test.checks.report("the wheel scrolls back", tick > 0, f": {tick} lines")
    test.wheel(-120, middle)
    test.equal("the wheel scrolls forward", number(), bottom)
    for _ in range(4):
        test.wheel(30, middle)
    test.equal("four quarters of a tick are one", number(), bottom - tick)
    test.wheel(-1200, middle)
    test.equal("several ticks in one message", number(), bottom)

    test.pause()
    test.down(test.at(2, 2))
    test.move((test.at(2, 0)[0], -200))
    time.sleep(0.5)
    test.up((test.at(2, 0)[0], -200))
    test.checks.report("holding a drag out of the window scrolls", number() < bottom)
    test.wheel(-12000, middle)


def reports(test):
    at = test.at
    user32.SetWindowPos(test.window.hwnd, None, -3000, -2000, 0, 0,
                        SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE)
    test.print("\x1b[2J\x1b[H\x1b[?1002h\x1b[?1006h")
    test.window.typed()
    for name, button, code in [("left", LEFT, 0), ("middle", MIDDLE, 1), ("right", RIGHT, 2),
                               ("back", BACK, 128), ("forward", FORWARD, 129)]:
        test.click(at(4, 2), button=button)
        test.typed(f"the program gets the {name} button",
                   f"\x1b[<{code};5;3M\x1b[<{code};5;3m")

    test.down(at(4, 2))
    test.move(at(6, 2))
    test.up((-50, at(0, 2)[1]))
    test.typed("the program gets a drag",
               "\x1b[<0;5;3M\x1b[<32;7;3M\x1b[<32;1;3M\x1b[<0;1;3m")

    # The window is at negative coordinates, like on a second monitor.
    test.wheel(120, at(4, 2))
    typed = test.window.typed()
    one = "\x1b[<64;5;3M"
    test.checks.report("the program gets the wheel at the right place",
                       typed and typed == one * (len(typed) // len(one)), f": got {typed!r}")
    test.wheel(120, at(4, 2), WM_MOUSEHWHEEL)
    test.typed("the program gets the wheel to the right", "\x1b[<67;5;3M")
    test.wheel(-120, at(4, 2), WM_MOUSEHWHEEL)
    test.typed("the program gets the wheel to the left", "\x1b[<66;5;3M")
    for _ in range(3):
        test.wheel(30, at(4, 2), WM_MOUSEHWHEEL)
    test.typed("less than a tick to the right does nothing", "")
    test.wheel(30, at(4, 2), WM_MOUSEHWHEEL)
    test.typed("a whole one does", "\x1b[<67;5;3M")
    test.print("\x1b[?1002l\x1b[?1006l")


def shapes(test):
    test.print("\x1b[2J\x1b[Hsee https://example.com/a now")
    test.cursor("text has the text cursor", IBEAM)
    test.cursor("the frame has the cursor to resize", SIZEWE, HTRIGHT)
    test.cursor("the title bar has the arrow", ARROW, HTCAPTION)

    # There is no real mouse over the window, so Windows says that it left at
    # once. Holding a button prevents that.
    test.pause()
    test.window.focus(True)
    test.hold_ctrl(True)
    test.down(test.at(10, 0))
    test.shape("a link has the hand with Ctrl", HAND)
    test.move(test.at(1, 0))
    test.shape("the text next to it doesn't", IBEAM)
    test.hold_ctrl(False)
    test.print("\x1b]22;pointer\x1b\\")
    test.shape("the program changes the cursor", HAND)
    test.up(test.at(1, 0))
    test.cursor("the frame keeps its cursor", SIZEWE, HTRIGHT)


def links(test):
    # None of these exist, so nothing happens if one does open.
    for name, kind, url in [
        ("a file", "osc8", "file:///C:/ghostty-no-such.txt"),
        ("a local path", "osc8", "C:/ghostty-no-such.txt"),
        ("a UNC path", "osc8", "\\\\127.0.0.1\\ghostty-no-such\\a.txt"),
        ("another app", "osc8", "ghostty-no-such:a"),
        ("a file in the text", "unknown", "file:///C:/ghostty-no-such.txt"),
        ("a path in the text that can't exist", "unknown", "./ghostty-no-such?a.txt"),
    ]:
        test.print("\x1b[2J\x1b[H" + (
            url if kind == "unknown" else f"\x1b]8;;{url}\x1b\\a link\x1b]8;;\x1b\\"))
        test.window.focus(True)
        before = len(test.log())
        test.hold_ctrl(True)
        test.click(test.at(3, 0))
        refused = keys.wait_for(
            lambda: f"refused to open a link kind={kind}" in test.log()[before:], 2)
        test.hold_ctrl(False)
        test.checks.report(f"a link to {name} is refused", refused)
        test.checks.report("and the core doesn't open it",
                           "falling back to default opener" not in test.log()[before:])


def main(exe):
    user32.SetProcessDpiAwarenessContext(c.c_void_p(-4))
    checks = keys.Checks(None, False)
    with keys.open_window(
        exe,
        ("--copy-on-select=clipboard", "--window-padding-x=0", "--window-padding-y=0"),
        (os.path.abspath(__file__), "--shell"),
    ) as window:
        test = Test(window, checks)
        for run in (selects, scrolls, reports, shapes, links):
            run(test)
        test.checks.report("the window still works", test.closer.stays_open())
    print(f"{checks.failed} failed" if checks.failed else "all passed")
    return 1 if checks.failed else 0


if __name__ == "__main__":
    if sys.argv[1:2] == ["--shell"]:
        sys.exit(shell(sys.argv[2]))
    if sys.argv[1:2] == ["--run"]:
        sys.stdout.reconfigure(encoding="utf-8")
        sys.exit(main(sys.argv[2]))

    parser = argparse.ArgumentParser(description="Uses the mouse in a real Ghostty window.")
    parser.add_argument("exe", nargs="?", default="zig-out/bin/ghostty.exe")
    options = parser.parse_args()
    sys.exit(keys.on_own_desktop(__file__, os.path.abspath(options.exe), own_clipboard=True))
