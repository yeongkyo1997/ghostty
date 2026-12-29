"""Changes the DPI of a real Ghostty window on Windows.

    zig build -Dapp-runtime=win32
    python test/windows/dpi.py [ghostty.exe]

Checks that the window takes the size that Windows suggests, that the text and
the number of columns and rows follow, and that the shell gets one resize. Only
the standard library is needed. Exits with 1 if a check failed.

This runs on a hidden desktop like keys.py. It leaves the display settings
alone and makes the change up: it sends WM_DPICHANGED, and Windows copies the
suggested rectangle over to Ghostty. So GetDpiForWindow and the frame around
the window stay as they are. Real monitors, how sharp the text is, and the title
bar have to be checked by hand.
"""

import argparse
import ctypes as c
import os
import sys
import threading
import time
from ctypes import wintypes as w

import keys
from close import Closer
from keys import CTRL, ENTER, user32
from mouse import SWP_NOACTIVATE, SWP_NOZORDER

WM_DPICHANGED = 0x02E0

for name, restype, argtypes in [
    ("GetDpiForWindow", w.UINT, [w.HWND]),
    ("GetWindowRect", w.BOOL, [w.HWND, c.c_void_p]),
]:
    function = getattr(user32, name)
    function.restype, function.argtypes = restype, argtypes


def shell(path):
    """Runs in the terminal: record what keys.py records, and every size that
    the terminal has."""
    def watch():
        last = None
        with open(path + ".sizes", "a", buffering=1) as f:
            while True:
                size = os.get_terminal_size()
                if size != last:
                    f.write(f"{size.columns} {size.lines}\n")
                    last = size
                time.sleep(0.001)

    threading.Thread(target=watch, daemon=True).start()
    keys.record(path)


def monitors():
    rects = []

    @c.WINFUNCTYPE(w.BOOL, w.HANDLE, w.HDC, c.POINTER(w.RECT), w.LPARAM)
    def add(_monitor, _dc, rect, _param):
        rect = rect.contents
        rects.append((rect.left, rect.top, rect.right, rect.bottom))
        return True

    user32.EnumDisplayMonitors(None, None, add, 0)
    return rects


class Test:
    def __init__(self, window, checks):
        self.window, self.checks = window, checks
        self.closer = Closer(window)
        self.read = 0
        self.grid = None

    def resizes(self):
        """The sizes that the shell got since the last call."""
        time.sleep(1)
        with open(self.window.output + ".sizes") as f:
            sizes = [tuple(map(int, line.split())) for line in f]
        new, self.read = sizes[self.read:], len(sizes)
        if new:
            self.grid = new[-1]
        return new

    def rect(self):
        rect = w.RECT()
        user32.GetWindowRect(self.window.hwnd, c.byref(rect))
        return rect.left, rect.top, rect.right, rect.bottom

    def dpi_changed(self, dpi, suggested):
        """Returns the sizes that the shell got."""
        rect = w.RECT(*suggested)
        user32.SendMessageW(self.window.hwnd, WM_DPICHANGED, dpi << 16 | dpi,
                            c.addressof(rect))
        return self.resizes()

    def one_resize(self, name, before, sizes):
        """No size in between, and none at all if the grid stays the same."""
        expected = [self.grid] if self.grid != before else []
        self.checks.report(f"{name}: the shell gets one resize", sizes == expected,
                           f": got {sizes} after {before}")

    def about(self, name, expected):
        """A cell is a whole number of pixels, so its size is not in proportion
        to the DPI. In a wide window, that adds up to several columns."""
        ok = all(abs(actual - wanted) <= max(1, wanted / 10)
                 for actual, wanted in zip(self.grid, expected))
        self.checks.report(name, ok, f": expected about {expected}, got {self.grid}")

    def equal(self, name, actual, expected):
        self.checks.report(name, actual == expected,
                           f": expected {expected}, got {actual}")


def proportional(test, base):
    """Like a move to a monitor with another scale."""
    left, top, right, bottom = test.rect()
    start = test.grid
    for step, dpi in enumerate((144, 192, 96, 168, 240, 216, base), 1):
        name = f"to {dpi} DPI"
        x, y = left + 10 * (step % 4), top + 10 * (step % 4)
        suggested = (x, y, x + round((right - left) * dpi / base),
                     y + round((bottom - top) * dpi / base))
        before = test.grid
        sizes = test.dpi_changed(dpi, suggested)
        test.equal(f"{name}: the window takes the suggested rect", test.rect(), suggested)
        test.about(f"{name}: columns and rows follow", start)
        test.one_resize(name, before, sizes)


def same_rect(test, base, where):
    """Only the DPI changes, so the grid shows the size of the font."""
    rect, start = test.rect(), test.grid
    dpi = base * 8 // 5
    sizes = test.dpi_changed(dpi, rect)
    test.about(f"{where}: a higher DPI makes the text larger",
               tuple(n * base // dpi for n in start))
    test.one_resize(f"{where}, higher DPI", start, sizes)
    before = test.grid
    sizes = test.dpi_changed(base, rect)
    test.equal(f"{where}: the old DPI brings the grid back", test.grid, start)
    test.one_resize(f"{where}, old DPI", before, sizes)


def fullscreen(test, base):
    windowed = test.rect()
    test.closer.press(ENTER, CTRL)
    test.resizes()
    covering, start = test.rect(), test.grid
    test.checks.report("fullscreen changes the window", covering != windowed)

    dpi = base * 8 // 5
    left, top, right, bottom = covering
    suggested = (left, top, left + (right - left) * dpi // base,
                 top + (bottom - top) * dpi // base)
    sizes = test.dpi_changed(dpi, suggested)
    test.equal("fullscreen: a higher DPI leaves the window alone", test.rect(), covering)
    test.about("fullscreen: the grid changes", tuple(n * base // dpi for n in start))
    test.one_resize("fullscreen, higher DPI", start, sizes)

    before = test.grid
    sizes = test.dpi_changed(base, covering)
    test.equal("fullscreen: the old DPI brings the grid back", test.grid, start)
    test.one_resize("fullscreen, old DPI", before, sizes)
    test.closer.press(ENTER, CTRL)
    test.resizes()
    test.equal("fullscreen ends where it started", test.rect(), windowed)


def leaves_scaled(test, base):
    """The scale of the monitor changes while the window is fullscreen."""
    left, top, right, bottom = test.rect()
    start, dpi = test.grid, base * 8 // 5
    test.closer.press(ENTER, CTRL)
    test.resizes()
    test.dpi_changed(dpi, test.rect())
    before = test.grid
    test.closer.press(ENTER, CTRL)
    sizes = test.resizes()
    expected = (left, top, left + (right - left) * dpi // base,
                top + (bottom - top) * dpi // base)
    test.equal("a higher DPI in fullscreen scales the window after it", test.rect(), expected)
    test.about("a higher DPI in fullscreen: columns and rows follow", start)
    test.one_resize("leaving fullscreen with a higher DPI", before, sizes)
    test.dpi_changed(base, (left, top, right, bottom))


def other_monitor(test, base):
    """A fullscreen window arrives on another monitor in its old size."""
    test.closer.press(ENTER, CTRL)
    test.resizes()
    here = test.rect()
    others = [rect for rect in monitors() if rect != here]
    if others:
        left, top, right, bottom = there = others[0]
        # Any larger, and most of the window would still be on the first one.
        user32.SetWindowPos(test.window.hwnd, None, left, top, (right - left) // 2,
                            (bottom - top) // 2, SWP_NOZORDER | SWP_NOACTIVATE)
        test.dpi_changed(base * 8 // 5, here)
        test.equal("fullscreen covers the monitor that it moves to", test.rect(), there)
        test.dpi_changed(base, here)
    else:
        print("skip fullscreen on another monitor: there is only one")
    test.closer.press(ENTER, CTRL)
    test.resizes()


def main(exe):
    user32.SetProcessDpiAwarenessContext(c.c_void_p(-4))
    shell_args = (os.path.abspath(__file__), "--shell")
    with keys.open_window(exe, shell=shell_args) as window:
        checks = keys.Checks(window, False)
        test = Test(window, checks)
        base = user32.GetDpiForWindow(window.hwnd)
        user32.SetWindowPos(window.hwnd, None, 100, 100, 800, 600,
                            SWP_NOZORDER | SWP_NOACTIVATE)
        test.resizes()

        proportional(test, base)
        same_rect(test, base, "windowed")
        fullscreen(test, base)
        leaves_scaled(test, base)
        other_monitor(test, base)

        window.typed()
        test.closer.press(ENTER, ())
        checks.typed("the shell still gets keys", "\r")
        checks.report("the window still works", test.closer.stays_open())
    print(f"{checks.failed} failed" if checks.failed else "all passed")
    return 1 if checks.failed else 0


if __name__ == "__main__":
    if sys.argv[1:2] == ["--shell"]:
        sys.exit(shell(sys.argv[2]))
    if sys.argv[1:2] == ["--run"]:
        sys.stdout.reconfigure(encoding="utf-8")
        sys.exit(main(sys.argv[2]))

    parser = argparse.ArgumentParser(description="Changes the DPI of a real Ghostty window.")
    parser.add_argument("exe", nargs="?", default="zig-out/bin/ghostty.exe")
    options = parser.parse_args()
    sys.exit(keys.on_own_desktop(__file__, os.path.abspath(options.exe)))
