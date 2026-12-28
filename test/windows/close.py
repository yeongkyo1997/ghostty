"""Closes a real Ghostty window on Windows in every way there is.

    zig build -Dapp-runtime=win32
    python test/windows/close.py [--visible] [ghostty.exe]

Checks when Ghostty asks before it closes, what the answers do, and that the
process ends without a crash. Only the standard library is needed. Exits with 1
if a check failed.

This runs on a hidden desktop like keys.py. Windows doesn't draw there, so that
the terminal is still drawn behind the dialog is only checked with --visible,
on the desktop of the user.
"""

import argparse
import ctypes as c
import os
import subprocess
import sys
import time
from ctypes import wintypes as w

import keys
from keys import user32

WM_CLOSE, WM_KEYDOWN, WM_SYSKEYDOWN = 0x10, 0x100, 0x104
WM_SYSCOMMAND, SC_CLOSE, SC_MINIMIZE = 0x112, 0xF060, 0xF020
TDM_CLICK_BUTTON, IDOK = 0x466, 1

# Virtual key, scan code
F4, O, Q, W = (0x73, 0x3E), (0x4F, 0x18), (0x51, 0x10), (0x57, 0x11)
ALT = (0x12, 0xA4)
CTRL_SHIFT = (0x11, 0xA2, 0x10, 0xA0)

user32.GetFocus.restype = w.HWND
user32.GetWindowLongW.argtypes = [w.HWND, c.c_int]
user32.IsWindowEnabled.argtypes = [w.HWND]
user32.IsIconic.argtypes = [w.HWND]
user32.GetWindowTextW.argtypes = [w.HWND, w.LPWSTR, c.c_int]


def shell(path):
    """Runs in the terminal: count until told to exit."""
    open(path, "w").close()
    n = 0
    while not os.path.exists(path + ".exit"):
        n += 1
        print(f"\r{n}\x1b]2;{n}\x07", end="", flush=True)
        time.sleep(0.05)


def text(hwnd):
    buf = c.create_unicode_buffer(256)
    user32.GetWindowTextW(hwnd, buf, 256)
    return buf.value


def class_name(hwnd):
    buf = c.create_unicode_buffer(256)
    user32.GetClassNameW(hwnd, buf, 256)
    return buf.value


def visible(hwnd):
    """IsWindowVisible is always false in a window station of its own, because
    not even the desktop is visible there."""
    return user32.GetWindowLongW(hwnd, -16) & 0x10000000  # GWL_STYLE, WS_VISIBLE


def enumerate_windows(function, *args):
    found = []

    @c.WINFUNCTYPE(w.BOOL, w.HWND, w.LPARAM)
    def callback(hwnd, _):
        found.append(hwnd)
        return True

    function(*args, callback, 0)
    return found


def dialogs(window):
    """The visible dialogs of the process."""
    found = []
    for hwnd in enumerate_windows(user32.EnumWindows):
        pid = w.DWORD()
        user32.GetWindowThreadProcessId(hwnd, c.byref(pid))
        if (pid.value == window.process.pid and class_name(hwnd) == "#32770"
                and visible(hwnd)):
            found.append(hwnd)
    return found


def buttons(dialog):
    return [text(child)
            for child in enumerate_windows(user32.EnumChildWindows, w.HWND(dialog))
            if class_name(child) == "Button" and visible(child)]


class Closer:
    def __init__(self, window):
        self.window = window

    def press(self, key, held, message=WM_KEYDOWN):
        self.window.focus(True)
        state = (c.c_ubyte * 256)()
        for vk in held:
            state[vk] = 0x80
        user32.SetKeyboardState(state)
        vk, scan = key
        user32.PostMessageW(self.window.hwnd, message, vk, 1 | scan << 16)
        time.sleep(0.2)
        user32.SetKeyboardState((c.c_ubyte * 256)())

    def title_bar(self):
        user32.PostMessageW(self.window.hwnd, WM_SYSCOMMAND, SC_CLOSE, 0)

    def behind_dialog(self):
        """Ask to close the window like another program would. Windows drops
        what the title bar sends while a dialog disables the window."""
        user32.PostMessageW(self.window.hwnd, WM_CLOSE, 0, 0)

    def alt_f4(self):
        self.press(F4, ALT, WM_SYSKEYDOWN)

    def ctrl_shift_w(self):
        self.press(W, CTRL_SHIFT)

    def ctrl_shift_q(self):
        self.press(Q, CTRL_SHIFT)

    def ctrl_shift_o(self):
        self.press(O, CTRL_SHIFT)

    def dialog(self):
        found = keys.wait_for(lambda: dialogs(self.window), 5)
        if not found:
            return None
        time.sleep(0.3)
        return found[0]

    def answer(self, vk):
        """Press a key in the dialog."""
        user32.PostMessageW(user32.GetFocus(), WM_KEYDOWN, vk, 1)

    def accept(self, dialog):
        """Click the button that isn't Cancel."""
        user32.PostMessageW(dialog, TDM_CLICK_BUTTON, IDOK, 0)

    def dialog_gone(self):
        return keys.wait_for(lambda: not dialogs(self.window), 5)

    def exited(self):
        """The exit code, or None if the process still runs."""
        try:
            return self.window.process.wait(10)
        except subprocess.TimeoutExpired:
            return None

    def stays_open(self):
        time.sleep(0.5)
        return (self.window.process.poll() is None and not dialogs(self.window)
                and user32.IsWindowEnabled(self.window.hwnd))


WAYS = ["title_bar", "alt_f4", "ctrl_shift_w", "ctrl_shift_q"]


def open_window(exe, *options):
    return keys.open_window(exe, options, (os.path.abspath(__file__), "--shell"))


def main(exe, on_screen):
    user32.SetProcessDpiAwarenessContext(c.c_void_p(-4))
    checks = keys.Checks(None, on_screen)
    report = checks.report

    with open_window(exe, "--confirm-close-surface=true",
                     "--keybind=ctrl+shift+o=close_tab:other") as window:
        closer = Closer(window)
        for way in WAYS:
            getattr(closer, way)()
            dialog = closer.dialog()
            report(f"{way} asks", dialog)
            if not dialog:
                continue
            labels = buttons(dialog)
            report(f"{way} has English buttons", labels == ["Close", "Cancel"],
                   f": got {labels!r}")
            closer.answer(0x1B)
            report(f"{way}: Escape cancels", closer.dialog_gone() and closer.stays_open())

        closer.ctrl_shift_o()
        report("close_tab:other does nothing", closer.stays_open())

        user32.PostMessageW(window.hwnd, WM_SYSCOMMAND, SC_MINIMIZE, 0)
        time.sleep(0.5)
        closer.title_bar()
        report("a minimized window asks", closer.dialog())
        report("the minimized window comes back", not user32.IsIconic(window.hwnd))
        closer.answer(0x1B)
        closer.dialog_gone()

        closer.title_bar()
        dialog = closer.dialog()
        user32.PostMessageW(window.hwnd, WM_CLOSE, 0, 0)
        closer.title_bar()
        time.sleep(0.5)
        report("only one dialog at a time", len(dialogs(window)) == 1)
        title = text(window.hwnd)
        report("the title still changes behind the dialog",
               keys.wait_for(lambda: text(window.hwnd) != title, 2))
        if on_screen:
            picture = window.picture()
            report("the terminal is still drawn behind the dialog",
                   keys.wait_for(lambda: window.picture() != picture, 2))
        user32.PostMessageW(dialog, WM_CLOSE, 0, 0)
        report("the X of the dialog cancels", closer.dialog_gone() and closer.stays_open())

        closer.title_bar()
        closer.dialog()
        closer.answer(0x0D)
        code = closer.exited()
        report("Enter closes", code == 0, f": exit code {code}")

    for name, ask in [("the shell exits", False),
                      ("the shell exits behind the dialog", True)]:
        with open_window(exe, "--confirm-close-surface=true") as window:
            closer = Closer(window)
            if ask:
                closer.title_bar()
                report("asks before the shell exits", closer.dialog())
            open(window.output + ".exit", "w").close()
            code = closer.exited()
            report(name, code == 0, f": exit code {code}")

    for way in WAYS:
        with open_window(exe, "--confirm-close-surface=false") as window:
            closer = Closer(window)
            getattr(closer, way)()
            code = closer.exited()
            report(f"{way} closes without asking", code == 0, f": exit code {code}")

    print(f"{checks.failed} failed" if checks.failed else "all passed")
    if not on_screen:
        print("not checked without --visible: what the window shows")
    return 1 if checks.failed else 0


if __name__ == "__main__":
    if sys.argv[1:2] == ["--shell"]:
        sys.exit(shell(sys.argv[2]))
    if sys.argv[1:2] == ["--run"]:
        sys.exit(main(sys.argv[2], on_screen=False))

    parser = argparse.ArgumentParser(description="Closes a real Ghostty window.")
    parser.add_argument("exe", nargs="?", default="zig-out/bin/ghostty.exe")
    parser.add_argument("--visible", action="store_true",
                        help="also check what the window shows, on this desktop")
    options = parser.parse_args()
    exe = os.path.abspath(options.exe)
    if options.visible:
        sys.exit(main(exe, on_screen=True))
    sys.exit(keys.on_own_desktop(__file__, exe))
