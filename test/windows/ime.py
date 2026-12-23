"""Types Hangul in a real Ghostty window with the Microsoft Korean IME.

    zig build -Dapp-runtime=win32
    python test/windows/ime.py [--pictures DIRECTORY] [ghostty.exe]

Input methods only see real input, which goes to the window in front. So unlike
keys.py, this runs on the desktop of the user and takes the focus for about 15
seconds. Leave the computer alone during that: this stops if another window
comes to the front. Needs the Korean keyboard of Windows with its standard
2-beolsik layout. Exits with 1 if a check failed.

Where the candidate window opens has to be looked at: --pictures saves what the
window looks like with it open.
"""

import argparse
import ctypes as c
import os
import struct
import sys
import time
import zlib
from ctypes import wintypes as w

import keys
from keys import gdi32, user32

WM_IME_CONTROL, IMC_SETCONVERSIONMODE, IMC_SETOPENSTATUS = 0x283, 2, 6
WM_LBUTTONDOWN, WM_LBUTTONUP = 0x201, 0x202

# Virtual key, scan code. 0x100 marks an extended key.
BACKSPACE, SPACE = (0x08, 0x0E), (0x20, 0x39)
LEFT, CTRL = (0x25, 0x14B), (0x11, 0x1D)
HANGUL, HANJA = (0x15, 0x138), (0x19, 0x11D)
SCAN_CODES = dict(zip("qwertyuiop", range(0x10, 0x1A)))
SCAN_CODES |= dict(zip("asdfghjkl", range(0x1E, 0x27)))
SCAN_CODES |= dict(zip("zxcvbnm", range(0x2C, 0x33)))


class Input(c.Structure):
    class Union(c.Union):
        class Key(c.Structure):
            _fields_ = [("vk", w.WORD), ("scan", w.WORD), ("flags", w.DWORD),
                        ("time", w.DWORD), ("extra", c.c_void_p)]

        _fields_ = [("key", Key), ("size", c.c_ubyte * 32)]

    _fields_ = [("type", w.DWORD), ("u", Union)]


imm32 = c.WinDLL("imm32")
imm32.ImmGetDefaultIMEWnd.restype = w.HWND
imm32.ImmGetDefaultIMEWnd.argtypes = [w.HWND]
user32.SendInput.argtypes = [w.UINT, c.c_void_p, c.c_int]
user32.GetForegroundWindow.restype = w.HWND
user32.SetForegroundWindow.argtypes = [w.HWND]
user32.SendMessageTimeoutW.argtypes = [
    w.HWND, w.UINT, c.c_size_t, c.c_ssize_t, w.UINT, w.UINT, c.c_void_p]
user32.GetWindowRect.argtypes = [w.HWND, c.c_void_p]
gdi32.BitBlt.argtypes = [
    w.HDC, c.c_int, c.c_int, c.c_int, c.c_int, w.HDC, c.c_int, c.c_int, w.DWORD]


class Typist:
    def __init__(self, window):
        self.window, self.delay = window, 0.05

    def to_front(self):
        user32.SetForegroundWindow(self.window.hwnd)
        if not keys.wait_for(self.in_front, 3):
            raise RuntimeError("the window didn't come to the front")
        self.window.focus(True)

    def in_front(self):
        return user32.GetForegroundWindow() == self.window.hwnd

    def send(self, key, up):
        # Never type into a window of the user.
        if not self.in_front():
            raise RuntimeError("another window came to the front")
        vk, scan = key
        event = Input(type=1)
        event.u.key.vk, event.u.key.scan = vk, scan & 0xFF
        event.u.key.flags = (1 if scan & 0x100 else 0) | (2 if up else 0)
        if not user32.SendInput(1, c.byref(event), c.sizeof(event)):
            raise c.WinError(c.get_last_error())

    def tap(self, *chord):
        for key in chord:
            self.send(key, False)
        for key in reversed(chord):
            self.send(key, True)
        time.sleep(self.delay)

    def type(self, letters):
        for letter in letters:
            self.tap((ord(letter.upper()), SCAN_CODES[letter]))

    def hangul(self):
        """Make the input method compose Hangul."""
        ime = imm32.ImmGetDefaultIMEWnd(self.window.hwnd)
        for command, value in (IMC_SETOPENSTATUS, 1), (IMC_SETCONVERSIONMODE, 1):
            user32.SendMessageTimeoutW(
                ime, WM_IME_CONTROL, command, value, 2, 3000, None)


def save_picture(path, hwnd):
    """Save what the screen shows of the window, as a PNG."""
    rect = w.RECT()
    user32.GetWindowRect(hwnd, c.byref(rect))
    width, height = rect.right - rect.left, rect.bottom - rect.top
    screen = user32.GetDC(None)
    dc = gdi32.CreateCompatibleDC(screen)
    bitmap = gdi32.CreateCompatibleBitmap(screen, width, height)
    old = gdi32.SelectObject(dc, bitmap)
    # SRCCOPY | CAPTUREBLT
    gdi32.BitBlt(dc, 0, 0, width, height, screen, rect.left, rect.top, 0x40CC0020)
    gdi32.SelectObject(dc, old)
    header = (c.c_int32 * 10)(40, width, -height, 1 | 32 << 16)
    pixels = c.create_string_buffer(width * height * 4)
    gdi32.GetDIBits(dc, bitmap, 0, height, pixels, header, 0)
    gdi32.DeleteObject(bitmap)
    gdi32.DeleteDC(dc)
    user32.ReleaseDC(None, screen)

    rgb = bytearray(width * height * 3)
    for channel in range(3):
        rgb[channel::3] = pixels.raw[2 - channel::4]
    rows = b"".join(
        bytes(1) + rgb[y * width * 3:(y + 1) * width * 3] for y in range(height))

    def chunk(kind, data):
        return (struct.pack(">I", len(data)) + kind + data
                + struct.pack(">I", zlib.crc32(kind + data)))

    with open(path, "wb") as f:
        f.write(bytes([0x89]) + b"PNG\r\n" + bytes([0x1A]) + b"\n"
                + chunk(b"IHDR", struct.pack(">2I5B", width, height, 8, 2, 0, 0, 0))
                + chunk(b"IDAT", zlib.compress(bytes(rows)))
                + chunk(b"IEND", b""))


def run(window, korean, us, pictures):
    checks = keys.Checks(window, visible=True)
    typist = Typist(window)
    typist.to_front()
    window.use_layout(korean)
    time.sleep(1)
    typist.hangul()
    time.sleep(0.5)
    window.typed()
    empty = window.picture()
    checks.looks("the picture of an idle window is stable", empty, True)

    typist.type("gks")
    checks.typed("composing sends nothing", "")
    checks.looks("composing shows the preedit", empty, False)
    typist.type("ks")
    checks.typed("typing on commits the syllable before", "하")
    typist.tap(SPACE)
    checks.typed("Space comes after the text", "난 ")
    checks.looks("the preedit goes away", empty, True)

    typist.type("gks")
    typist.tap(keys.ENTER)
    checks.typed("Enter comes after the text", "한\r")
    typist.type("gks")
    typist.tap(LEFT)
    checks.typed("an arrow comes after the text", "한" + chr(0))
    typist.type("gks")
    typist.tap(CTRL, keys.C)
    checks.typed("Ctrl+C comes after the text", "한" + chr(3))
    typist.type("rkrk")
    typist.tap(SPACE)
    checks.typed("the same syllable twice", "가가 ")

    typist.delay = 0.005
    typist.type("dkssudgktpdy" * 5)
    typist.tap(SPACE)
    typist.delay = 0.05
    checks.typed("typing fast", "안녕하세요" * 5 + " ")

    typist.type("gks")
    for _ in range(3):
        typist.tap(BACKSPACE)
    checks.typed("deleting the preedit sends nothing", "")
    checks.looks("deleting the preedit removes it", empty, True)

    typist.type("gks")
    user32.PostMessageW(window.hwnd, WM_LBUTTONDOWN, 1, 100 << 16 | 100)
    user32.PostMessageW(window.hwnd, WM_LBUTTONUP, 0, 100 << 16 | 100)
    checks.typed("a click commits", "한")
    checks.looks("a click removes the preedit", empty, True)
    typist.type("gks")
    window.focus(False)
    checks.typed("losing the focus commits", "한")
    window.focus(True)
    checks.looks("losing the focus removes the preedit", empty, True)

    typist.type("gks")
    typist.tap(HANGUL)
    typist.type("a")
    checks.typed("changing to English commits", "한a")
    typist.tap(HANGUL)

    typist.type("gks")
    window.use_layout(us)
    typist.type("a")
    checks.typed("changing the layout commits", "한a")
    window.use_layout(korean)
    time.sleep(1)
    typist.hangul()
    time.sleep(0.5)

    typist.type("gks")
    typist.tap(HANJA)
    time.sleep(1.5)
    if pictures:
        save_picture(os.path.join(pictures, "candidates.png"), window.hwnd)
    typist.tap((0x31, 0x02))
    time.sleep(0.5)
    typist.tap(SPACE)
    hanja = window.typed()
    checks.report("choosing a Hanja commits it once",
                  len(hanja) == 2 and 0x4E00 <= ord(hanja[0]) <= 0x9FFF
                  and hanja[1] == " ",
                  f": got {hanja!r}")
    return checks.failed


def main(exe, pictures):
    user32.SetProcessDpiAwarenessContext(c.c_void_p(-4))
    before = user32.GetForegroundWindow()
    try:
        with (
            keys.keyboard_layouts("00000412", "00000409") as (korean, us),
            keys.open_window(exe) as window,
        ):
            failed = run(window, korean, us, pictures)
    finally:
        user32.SetForegroundWindow(before)
    print(f"{failed} failed" if failed else "all passed")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.stdout.reconfigure(encoding="utf-8")
    parser = argparse.ArgumentParser(description="Types Hangul in a real Ghostty window.")
    parser.add_argument("exe", nargs="?", default="zig-out/bin/ghostty.exe")
    parser.add_argument("--pictures", metavar="DIRECTORY",
                        help="save a picture of the candidate window here")
    options = parser.parse_args()
    sys.exit(main(os.path.abspath(options.exe), options.pictures))
