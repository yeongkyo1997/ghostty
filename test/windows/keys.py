"""Types in a real Ghostty window on Windows and checks what the shell gets.

    zig build -Dapp-runtime=win32
    python test/windows/keys.py [--visible] [ghostty.exe]

The unit tests of src/apprt/win32/key.zig assume what Windows reports for a key
and which encoding the shell asked for. This checks both for real. Only the
standard library is needed. Exits with 1 if a check failed.

This runs on a hidden desktop, away from the focus and the keyboard layout of
the user. Windows doesn't draw there, so what the window shows is only checked
with --visible, on the desktop of the user. Leave the computer alone during
that: a change of the focus or the layout makes checks fail.
"""

import argparse
import ctypes as c
import os
import subprocess
import sys
import tempfile
import time
from contextlib import contextmanager
from ctypes import wintypes as w

WM_CLOSE = 0x10
WM_INPUTLANGCHANGEREQUEST, WM_KEYDOWN, WM_KEYUP = 0x50, 0x100, 0x101
KLF_NOTELLSHELL = 0x80

# Virtual key, scan code
A, C, E, Q, X = (0x41, 0x1E), (0x43, 0x2E), (0x45, 0x12), (0x51, 0x10), (0x58, 0x2D)
ENTER, ESCAPE = (0x0D, 0x1C), (0x1B, 0x01)
CIRCUMFLEX = (0xDC, 0x29)  # A dead key on a German keyboard

# What GetKeyState says is held: the key and its left or right version
CTRL = (0x11, 0xA2)
ALTGR = (0x11, 0xA2, 0x12, 0xA5)


def record(path):
    """Runs in the terminal: write the characters of key presses to a file."""

    class KeyEvent(c.Structure):
        _fields_ = [("down", w.BOOL), ("repeat", w.WORD), ("vk", w.WORD),
                    ("scan", w.WORD), ("char", w.WORD), ("state", w.DWORD)]

    class Record(c.Structure):
        _fields_ = [("type", w.WORD), ("key", KeyEvent)]

    kernel32 = c.WinDLL("kernel32")
    kernel32.GetStdHandle.restype = w.HANDLE
    kernel32.SetConsoleMode.argtypes = [w.HANDLE, w.DWORD]
    kernel32.ReadConsoleInputW.argtypes = [w.HANDLE, c.c_void_p, w.DWORD, c.c_void_p]
    stdin = kernel32.GetStdHandle(-10)
    kernel32.SetConsoleMode(stdin, 0)
    with open(path, "ab", buffering=0) as f:
        print("ready> ", end="", flush=True)
        rec, count = Record(), w.DWORD()
        while kernel32.ReadConsoleInputW(stdin, c.byref(rec), 1, c.byref(count)):
            if rec.type != 1:
                continue
            # Modifier keys type nothing, but a NUL from another key counts.
            # Characters that aren't in the layout of the console are typed as
            # Alt and a number, and come when Alt is released.
            key = rec.key
            if key.down and key.vk not in (0x10, 0x11, 0x12) and not key.state & 0x2:
                f.write(key.char.to_bytes(2, "little"))
            elif not key.down and key.vk == 0x12 and key.char:
                f.write(key.char.to_bytes(2, "little"))


def load_user32():
    user32 = c.WinDLL("user32", use_last_error=True)
    message = [w.HWND, w.UINT, c.c_size_t, c.c_ssize_t]
    for name, restype, argtypes in [
        ("PostMessageW", w.BOOL, message),
        ("SetFocus", w.HWND, [w.HWND]),
        ("GetWindowThreadProcessId", w.DWORD, [w.HWND, c.c_void_p]),
        ("GetClassNameW", c.c_int, [w.HWND, w.LPWSTR, c.c_int]),
        ("GetClientRect", w.BOOL, [w.HWND, c.c_void_p]),
        ("PrintWindow", w.BOOL, [w.HWND, w.HDC, w.UINT]),
        ("GetDC", w.HDC, [w.HWND]),
        ("ReleaseDC", c.c_int, [w.HWND, w.HDC]),
        ("LoadKeyboardLayoutW", c.c_void_p, [w.LPCWSTR, w.UINT]),
        ("UnloadKeyboardLayout", w.BOOL, [c.c_void_p]),
        ("GetKeyboardLayout", c.c_void_p, [w.DWORD]),
        ("GetKeyboardLayoutList", c.c_int, [c.c_int, c.c_void_p]),
        ("SetProcessDpiAwarenessContext", w.BOOL, [c.c_void_p]),
    ]:
        function = getattr(user32, name)
        function.restype, function.argtypes = restype, argtypes
    return user32


def load_gdi32():
    gdi32 = c.WinDLL("gdi32")
    for name, restype, argtypes in [
        ("CreateCompatibleDC", w.HDC, [w.HDC]),
        ("CreateCompatibleBitmap", w.HBITMAP, [w.HDC, c.c_int, c.c_int]),
        ("SelectObject", w.HANDLE, [w.HDC, w.HANDLE]),
        ("GetDIBits", c.c_int,
         [w.HDC, w.HANDLE, w.UINT, w.UINT, c.c_void_p, c.c_void_p, w.UINT]),
        ("DeleteObject", w.BOOL, [w.HANDLE]),
        ("DeleteDC", w.BOOL, [w.HDC]),
    ]:
        function = getattr(gdi32, name)
        function.restype, function.argtypes = restype, argtypes
    return gdi32


user32, gdi32 = load_user32(), load_gdi32()


def wait_for(condition, seconds):
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        if result := condition():
            return result
        time.sleep(0.05)
    return condition()


@contextmanager
def keyboard_layouts(*names):
    """Load layouts, and unload those that the user didn't have."""
    before = (c.c_void_p * 64)()
    before = set(before[: user32.GetKeyboardLayoutList(64, before)])
    loaded = []
    try:
        for name in names:
            loaded.append(user32.LoadKeyboardLayoutW(name, KLF_NOTELLSHELL))
        yield loaded
    finally:
        for layout in set(loaded) - before:
            user32.UnloadKeyboardLayout(layout)


class Window:
    def __init__(self, process, output):
        self.process, self.output, self.read = process, output, 0
        self.hwnd = wait_for(self._find, 20)
        if not self.hwnd or not wait_for(lambda: os.path.exists(output), 20):
            raise RuntimeError("the window or its shell didn't start")
        self.thread = user32.GetWindowThreadProcessId(self.hwnd, None)
        time.sleep(1)

    def _find(self):
        found = []

        @c.WINFUNCTYPE(w.BOOL, w.HWND, w.LPARAM)
        def callback(hwnd, _):
            pid, name = w.DWORD(), c.create_unicode_buffer(64)
            user32.GetWindowThreadProcessId(hwnd, c.byref(pid))
            user32.GetClassNameW(hwnd, name, 64)
            if pid.value == self.process.pid and name.value == "Ghostty":
                found.append(hwnd)
            return True

        user32.EnumWindows(callback, 0)
        return found[0] if found else None

    def use_layout(self, layout):
        user32.PostMessageW(self.hwnd, WM_INPUTLANGCHANGEREQUEST, 0, layout)
        if not wait_for(lambda: user32.GetKeyboardLayout(self.thread) == layout, 5):
            raise RuntimeError("the keyboard layout didn't change")
        self.layout = layout

    def tap(self, key, held=()):
        state = (c.c_ubyte * 256)()
        for vk in held:
            state[vk] = 0x80
        user32.SetKeyboardState(state)
        if user32.GetKeyboardLayout(self.thread) != self.layout:
            raise RuntimeError("something else changed the keyboard layout")
        vk, scan = key
        user32.PostMessageW(self.hwnd, WM_KEYDOWN, vk, 1 | scan << 16)
        time.sleep(0.1)
        user32.PostMessageW(self.hwnd, WM_KEYUP, vk, 1 | scan << 16 | 0xC0000000)
        time.sleep(0.1)
        user32.SetKeyboardState((c.c_ubyte * 256)())

    def typed(self):
        """What the shell got since the last call."""
        time.sleep(0.3)
        with open(self.output, "rb") as f:
            data = f.read()
        new, self.read = data[self.read:], len(data)
        return new.decode("utf-16-le", "replace")

    def focus(self, focused):
        user32.SetFocus(self.hwnd if focused else None)

    def picture(self):
        rect = w.RECT()
        user32.GetClientRect(self.hwnd, c.byref(rect))
        width, height = rect.right, rect.bottom
        screen = user32.GetDC(None)
        dc = gdi32.CreateCompatibleDC(screen)
        bitmap = gdi32.CreateCompatibleBitmap(screen, width, height)
        old = gdi32.SelectObject(dc, bitmap)
        user32.PrintWindow(self.hwnd, dc, 3)  # PW_CLIENTONLY | PW_RENDERFULLCONTENT
        gdi32.SelectObject(dc, old)
        header = (c.c_int32 * 10)(40, width, -height, 1 | 32 << 16)
        pixels = c.create_string_buffer(width * height * 4)
        gdi32.GetDIBits(dc, bitmap, 0, height, pixels, header, 0)
        gdi32.DeleteObject(bitmap)
        gdi32.DeleteDC(dc)
        user32.ReleaseDC(None, screen)
        return pixels.raw


class Checks:
    def __init__(self, window, visible):
        self.window, self.visible, self.failed = window, visible, 0

    def report(self, name, ok, detail=""):
        self.failed += not ok
        print(f"{'ok  ' if ok else 'FAIL'} {name}{'' if ok else detail}")

    def typed(self, name, expected):
        actual = self.window.typed()
        self.report(name, actual == expected, f": expected {expected!r}, got {actual!r}")

    def looks(self, name, picture, same):
        if not self.visible:
            return
        ok = wait_for(lambda: (self.window.picture() == picture) == same, 2)
        self.report(name, ok)


def run(window, visible, german, us):
    checks = Checks(window, visible)
    # The window with the focus is the one that is told about a new layout.
    window.focus(True)
    window.use_layout(german)
    time.sleep(0.5)
    empty = window.picture()
    checks.looks("the picture of an idle window is stable", empty, True)

    window.tap(Q, ALTGR)
    checks.typed("AltGr+Q", "@")
    window.tap(E, ALTGR)
    checks.typed("AltGr+E", "€")

    window.tap(CIRCUMFLEX)
    checks.typed("a dead key sends nothing", "")
    checks.looks("a dead key shows its accent", empty, False)
    window.tap(E)
    checks.typed("a dead key combines", "ê")
    checks.looks("the accent goes away", empty, True)

    window.tap(CIRCUMFLEX)
    window.tap(X)
    checks.typed("a dead key that doesn't combine", "^x")
    window.tap(CIRCUMFLEX)
    window.tap(ENTER)
    checks.typed("a dead key and Enter", "^\r")

    window.tap(CIRCUMFLEX)
    window.tap(C, CTRL)
    checks.typed("Ctrl+C after a dead key", "\x03")
    checks.looks("Ctrl+C keeps the accent", empty, False)
    window.tap(A)
    checks.typed("the accent combines after Ctrl+C", "â")

    window.tap(CIRCUMFLEX)
    window.tap(ESCAPE)
    checks.looks("Escape removes the accent", empty, True)
    window.tap(A)
    checks.typed("Escape cancels a dead key", "a")

    window.tap(CIRCUMFLEX)
    window.focus(False)
    window.focus(True)
    checks.looks("losing the focus removes the accent", empty, True)
    window.tap(E)
    checks.typed("losing the focus cancels a dead key", "e")

    window.tap(CIRCUMFLEX)
    window.use_layout(us)
    checks.looks("changing the layout removes the accent", empty, True)
    window.tap(E)
    checks.typed("changing the layout cancels a dead key", "e")
    return checks.failed


def on_own_desktop(script, exe, own_clipboard=False):
    """Run `script --run exe` on a desktop of its own. The focus and the
    keyboard layout of the user's desktop then don't get in the way, nor does
    this get in the way of the user. All desktops of a window station share a
    clipboard, so that takes a window station too. Returns the exit code."""

    class StartupInfo(c.Structure):
        _fields_ = [("cb", w.DWORD), ("reserved", w.LPWSTR), ("desktop", w.LPWSTR),
                    ("title", w.LPWSTR), ("numbers", w.DWORD * 8), ("show", w.WORD),
                    ("reserved2_size", w.WORD), ("reserved2", c.c_void_p),
                    ("stdin", w.HANDLE), ("stdout", w.HANDLE), ("stderr", w.HANDLE)]

    class ProcessInformation(c.Structure):
        _fields_ = [("process", w.HANDLE), ("thread", w.HANDLE),
                    ("process_id", w.DWORD), ("thread_id", w.DWORD)]

    kernel32 = c.WinDLL("kernel32", use_last_error=True)
    kernel32.WaitForSingleObject.argtypes = [w.HANDLE, w.DWORD]
    kernel32.GetExitCodeProcess.argtypes = [w.HANDLE, c.c_void_p]
    kernel32.CloseHandle.argtypes = [w.HANDLE]
    user32.CreateDesktopW.restype = w.HANDLE
    user32.CreateDesktopW.argtypes = [
        w.LPCWSTR, c.c_void_p, c.c_void_p, w.DWORD, w.DWORD, c.c_void_p]
    user32.CloseDesktop.argtypes = [w.HANDLE]
    user32.GetProcessWindowStation.restype = w.HANDLE
    user32.CreateWindowStationW.restype = w.HANDLE
    user32.CreateWindowStationW.argtypes = [w.LPCWSTR, w.DWORD, w.DWORD, c.c_void_p]
    for function in (user32.SetProcessWindowStation, user32.CloseWindowStation):
        function.argtypes = [w.HANDLE]
    user32.GetUserObjectInformationW.argtypes = [
        w.HANDLE, c.c_int, c.c_void_p, w.DWORD, c.c_void_p]

    name = f"ghostty-test-{os.getpid()}"
    station = desktop = None
    old_station = user32.GetProcessWindowStation()
    try:
        if own_clipboard:
            # Only an administrator can choose the name.
            station = user32.CreateWindowStationW(None, 0, 0x10000000, None)
            if not station or not user32.SetProcessWindowStation(station):
                raise c.WinError(c.get_last_error())
        desktop = user32.CreateDesktopW(name, None, None, 0, 0x10000000, None)
        if not desktop:
            raise c.WinError(c.get_last_error())
        if own_clipboard:
            user32.SetProcessWindowStation(old_station)
            buf = c.create_unicode_buffer(256)
            if not user32.GetUserObjectInformationW(station, 2, buf, c.sizeof(buf), None):
                raise c.WinError(c.get_last_error())
            name = f"{buf.value}\\{name}"

        startup, info = StartupInfo(), ProcessInformation()
        startup.cb, startup.desktop = c.sizeof(startup), name
        command = subprocess.list2cmdline(
            [sys.executable, os.path.abspath(script), "--run", exe])
        sys.stdout.flush()
        if not kernel32.CreateProcessW(
            None, c.create_unicode_buffer(command), None, None, True, 0, None, None,
            c.byref(startup), c.byref(info),
        ):
            raise c.WinError(c.get_last_error())
        kernel32.WaitForSingleObject(info.process, 0xFFFFFFFF)
        code = w.DWORD()
        kernel32.GetExitCodeProcess(info.process, c.byref(code))
        kernel32.CloseHandle(info.process)
        kernel32.CloseHandle(info.thread)
        return code.value
    finally:
        if desktop:
            user32.CloseDesktop(desktop)
        if station:
            user32.SetProcessWindowStation(old_station)
            user32.CloseWindowStation(station)


@contextmanager
def open_window(exe, options=(), shell=(os.path.abspath(__file__), "--record")):
    """Open a Ghostty window with a script as its shell, which gets the path of
    a file that it has to create. By default, that records what the shell gets.
    Shares the input state of the window's thread, so that we can say what has
    the focus and which keys are held."""
    me = c.WinDLL("kernel32").GetCurrentThreadId()
    with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as directory:
        output = os.path.join(directory, "typed")
        with open(os.path.join(directory, "log"), "wb") as log:
            process = subprocess.Popen([
                exe,
                "--config-default-files=false",
                "--confirm-close-surface=false",
                "--cursor-style-blink=false",
                *options,
                "-e", sys.executable, *shell, output,
            ], stderr=log)
        try:
            window = Window(process, output)
            if not user32.AttachThreadInput(me, window.thread, True):
                raise RuntimeError("failed to attach to the window")
            try:
                yield window
            finally:
                user32.AttachThreadInput(me, window.thread, False)
            user32.PostMessageW(window.hwnd, WM_CLOSE, 0, 0)
            process.wait(15)
        finally:
            if process.poll() is None:
                process.kill()
                process.wait()


def main(exe, visible):
    user32.SetProcessDpiAwarenessContext(c.c_void_p(-4))
    with (
        keyboard_layouts("00000407", "00000409") as (german, us),
        open_window(exe) as window,
    ):
        failed = run(window, visible, german, us)
    print(f"{failed} failed" if failed else "all passed")
    if not visible:
        print("not checked without --visible: what the window shows")
    return 1 if failed else 0


if __name__ == "__main__":
    if sys.argv[1:2] == ["--record"]:
        sys.exit(record(sys.argv[2]))
    if sys.argv[1:2] == ["--run"]:
        sys.stdout.reconfigure(encoding="utf-8")
        sys.exit(main(sys.argv[2], visible=False))

    parser = argparse.ArgumentParser(description="Types in a real Ghostty window.")
    parser.add_argument("exe", nargs="?", default="zig-out/bin/ghostty.exe")
    parser.add_argument("--visible", action="store_true",
                        help="also check what the window shows, on this desktop")
    options = parser.parse_args()
    exe = os.path.abspath(options.exe)
    if options.visible:
        sys.stdout.reconfigure(encoding="utf-8")
        sys.exit(main(exe, visible=True))
    sys.exit(on_own_desktop(__file__, exe))
