"""Resizes a real Ghostty window on Windows and checks the scrollback.

    zig build -Dapp-runtime=win32
    python test/windows/resize.py [ghostty.exe]

ConPTY has a screen of its own without scrollback, and draws it again after a
change of the size. That must not overwrite lines that are only in the
scrollback of Ghostty. Only the standard library is needed. Exits with 1 if a
check failed.

This runs on a hidden desktop like keys.py. Ghostty writes everything to a file
to see it, so the clipboard isn't needed.
"""

import argparse
import ctypes as c
import os
import sys
import time

import clipboard
import keys
from close import CTRL_SHIFT
from keys import CTRL, ENTER, user32
from mouse import SWP_NOACTIVATE, SWP_NOZORDER

SWP_NOMOVE = 0x2
MINUS, ZERO = (0xBD, 0x0C), (0x30, 0x0B)
WIDTH = 800

LINES = [f"line{i}" for i in range(100)]


class Test(clipboard.Test):
    def height(self, height):
        user32.SetWindowPos(self.window.hwnd, None, 0, 0, WIDTH, height,
                            SWP_NOMOVE | SWP_NOZORDER | SWP_NOACTIVATE)
        time.sleep(1)

    def press(self, key, held, times=1):
        for _ in range(times):
            self.closer.press(key, held)
        time.sleep(1)

    def start(self):
        """100 lines and the cursor below them, in a window that is not high."""
        self.height(600)
        self.print("\x1b[2J\x1b[3J\x1b[H" + "".join(f"{line}\r\n" for line in LINES))

    def has(self, name, expected):
        self.window.typed()
        self.closer.press(clipboard.G, CTRL_SHIFT)
        path = self.window.typed()
        with open(path, encoding="utf-8") as f:
            actual = f.read().split()
        os.remove(path)
        os.rmdir(os.path.dirname(path))  # Ghostty makes one for each file
        missing = [line for line in expected if line not in actual]
        twice = sorted({line for line in actual if actual.count(line) > 1})
        self.checks.report(name, actual == expected,
                           f": {len(missing)} missing {missing}, "
                           f"{len(twice)} more than once {twice}, {len(actual)} lines in all")

    def keeps_lines(self, name, resize):
        """The next output has to follow the last line too, which it only does
        if ConPTY and Ghostty agree on where the cursor is."""
        self.start()
        self.has(f"all lines are there before {name}", LINES)
        resize()
        self.has(f"{name} keeps all lines", LINES)
        self.print("after\r\n")
        self.has(f"output after {name} follows them", LINES + ["after"])

    def in_alternate_screen(self, mode, *heights):
        """Like in vim. With mode 1049, ConPTY only resizes its main screen when
        the program leaves the alternate screen. With 1047 and 47 it doesn't
        know about that screen."""
        self.print(f"\x1b[?{mode}h")
        for height in heights:
            self.height(height)
        self.print(f"\x1b[?{mode}l")
        time.sleep(0.5)


def main(exe):
    user32.SetProcessDpiAwarenessContext(c.c_void_p(-4))
    checks = keys.Checks(None, False)
    with clipboard.open_window(exe, "--keybind=ctrl+shift+g=write_screen_file:paste") as window:
        test = Test(window, checks)
        test.keeps_lines("600 to 900 pixels", lambda: test.height(900))
        test.keeps_lines("600 to 1000 pixels", lambda: test.height(1000))
        test.keeps_lines("600 to 900 to 600 pixels",
                         lambda: (test.height(900), test.height(600)))
        test.keeps_lines("600 to 400 to 900 pixels",
                         lambda: (test.height(400), test.height(900)))
        for heights in ((400, 600), (400,), (900,), (400, 900)):
            name = " to ".join(map(str, (600,) + heights))
            test.keeps_lines(f"{name} pixels in the alternate screen",
                             lambda: test.in_alternate_screen(1049, *heights))
        for mode in (1047, 47):
            test.keeps_lines(f"600 to 400 to 600 pixels with mode {mode}",
                             lambda: test.in_alternate_screen(mode, 400, 600))
        test.keeps_lines("a smaller font", lambda: test.press(MINUS, CTRL, 4))
        test.press(ZERO, CTRL)
        test.keeps_lines("fullscreen", lambda: test.press(ENTER, CTRL))
        test.press(ENTER, CTRL)
        test.checks.report("the window still works", test.closer.stays_open())
    print(f"{checks.failed} failed" if checks.failed else "all passed")
    return 1 if checks.failed else 0


if __name__ == "__main__":
    if sys.argv[1:2] == ["--run"]:
        sys.stdout.reconfigure(encoding="utf-8")
        sys.exit(main(sys.argv[2]))

    parser = argparse.ArgumentParser(description="Resizes a real Ghostty window.")
    parser.add_argument("exe", nargs="?", default="zig-out/bin/ghostty.exe")
    options = parser.parse_args()
    sys.exit(keys.on_own_desktop(__file__, os.path.abspath(options.exe)))
