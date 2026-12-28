"""Copies and pastes in a real Ghostty window on Windows.

    zig build -Dapp-runtime=win32
    python test/windows/clipboard.py [ghostty.exe]

Checks what gets on the clipboard and what the shell gets from it, with keys,
OSC 52, and OSC 5522, what the dialogs that ask first do, and that Escape still
works after OSC 5522. Only the standard library is needed. Exits with 1 if a
check failed.

This runs in a window station of its own, which has its own clipboard. The
clipboard of the user stays as it is. That a program such as Word understands
the HTML has to be checked by hand. Reading with OSC 52 isn't checked, because
ConPTY doesn't pass the request on to the terminal. What the dialogs say isn't
checked either, because Windows doesn't draw them here.
"""

import argparse
import base64
import ctypes as c
import os
import re
import sys
import threading
import time
from contextlib import contextmanager
from ctypes import wintypes as w

import close
import keys
from close import ALT, CTRL_SHIFT, WM_SYSKEYDOWN
from keys import ESCAPE, user32

CF_TEXT, CF_UNICODETEXT = 1, 13

# Virtual key, scan code
A, C, H, V = (0x41, 0x1E), (0x43, 0x2E), (0x48, 0x23), (0x56, 0x2F)
G, O, BACKSPACE, BRACKET = (0x47, 0x22), (0x4F, 0x18), (0x08, 0x0E), (0xDB, 0x1A)
COMMA = (0xBC, 0x33)

# What GetKeyState says is held: the key and its left version
SHIFT = (0x10, 0xA0)

WM_KILLFOCUS, WM_DESTROYCLIPBOARD = 0x8, 0x307
TDM_CLICK_VERIFICATION = 0x471
WNDPROC = c.WINFUNCTYPE(c.c_ssize_t, w.HWND, w.UINT, c.c_size_t, c.c_ssize_t)

kernel32 = c.WinDLL("kernel32", use_last_error=True)
for library, name, restype, argtypes in [
    (kernel32, "GlobalAlloc", w.HANDLE, [w.UINT, c.c_size_t]),
    (kernel32, "GlobalLock", c.c_void_p, [w.HANDLE]),
    (kernel32, "GlobalUnlock", w.BOOL, [w.HANDLE]),
    (kernel32, "GlobalSize", c.c_size_t, [w.HANDLE]),
    (user32, "OpenClipboard", w.BOOL, [w.HWND]),
    (user32, "GetClipboardData", w.HANDLE, [w.UINT]),
    (user32, "SetClipboardData", w.HANDLE, [w.UINT, w.HANDLE]),
    (user32, "RegisterClipboardFormatW", w.UINT, [w.LPCWSTR]),
    (user32, "CreateWindowExW", w.HWND, [w.DWORD, w.LPCWSTR, w.LPCWSTR, w.DWORD]
     + [c.c_int] * 4 + [w.HWND, w.HANDLE, w.HANDLE, c.c_void_p]),
    (user32, "SetWindowLongPtrW", c.c_void_p, [w.HWND, c.c_int, WNDPROC]),
    (user32, "DefWindowProcW", c.c_ssize_t, [w.HWND, w.UINT, c.c_size_t, c.c_ssize_t]),
    (user32, "SendMessageTimeoutW", c.c_ssize_t,
     [w.HWND, w.UINT, c.c_size_t, c.c_ssize_t, w.UINT, w.UINT, c.c_void_p]),
]:
    function = getattr(library, name)
    function.restype, function.argtypes = restype, argtypes

CF_HTML = user32.RegisterClipboardFormatW("HTML Format")


def when_free(function, *args):
    """Call the function again while another program, such as a virus scanner,
    has the file open."""
    while True:
        try:
            return function(*args)
        except PermissionError:
            time.sleep(0.02)


def shell(path):
    """Runs in the terminal: write the input to a file, and print what is in
    another file each time that it appears, until told to exit. A third file is
    printed over and over while it exists."""
    kernel32.GetStdHandle.restype = w.HANDLE
    kernel32.SetConsoleMode.argtypes = [w.HANDLE, w.DWORD]
    kernel32.ReadConsoleW.argtypes = [w.HANDLE, c.c_void_p, w.DWORD, c.c_void_p, c.c_void_p]
    kernel32.SetConsoleOutputCP(65001)
    stdin = kernel32.GetStdHandle(-10)
    kernel32.SetConsoleMode(stdin, 0x200)  # ENABLE_VIRTUAL_TERMINAL_INPUT
    kernel32.SetConsoleMode(kernel32.GetStdHandle(-11), 0x5)

    def read():
        with open(path, "ab", buffering=0) as f:
            buf, count = c.create_unicode_buffer(4096), w.DWORD()
            while kernel32.ReadConsoleW(stdin, buf, 4096, c.byref(count), None):
                f.write(bytes(buf)[: count.value * 2])

    threading.Thread(target=read, daemon=True).start()
    while not os.path.exists(path + ".exit"):
        if os.path.exists(path + ".print"):
            with when_free(open, path + ".print", "rb") as f:
                data = f.read()
            sys.stdout.buffer.write(data)
            sys.stdout.buffer.flush()
            when_free(os.remove, path + ".print")
        if os.path.exists(path + ".repeat"):
            with when_free(open, path + ".repeat", "rb") as f:
                sys.stdout.buffer.write(f.read())
            sys.stdout.buffer.flush()
            time.sleep(0.005)
        else:
            time.sleep(0.02)


@contextmanager
def clipboard():
    if not keys.wait_for(lambda: user32.OpenClipboard(None), 5):
        raise c.WinError(c.get_last_error())
    try:
        yield
    finally:
        user32.CloseClipboard()


def put(text):
    """Text is a string, or None to clear the clipboard."""
    with clipboard():
        user32.EmptyClipboard()
        if text is None:
            return
        data = (text + "\0").encode("utf-16-le", "surrogatepass")
        handle = kernel32.GlobalAlloc(2, len(data))
        c.memmove(kernel32.GlobalLock(handle), data, len(data))
        kernel32.GlobalUnlock(handle)
        if not user32.SetClipboardData(CF_UNICODETEXT, handle):
            raise c.WinError(c.get_last_error())


def get(format):
    with clipboard():
        handle = user32.GetClipboardData(format)
        if not handle:
            return None
        data = c.string_at(kernel32.GlobalLock(handle), kernel32.GlobalSize(handle))
        kernel32.GlobalUnlock(handle)
        return data


def get_text():
    data = get(CF_UNICODETEXT)
    return data and data.decode("utf-16-le", "surrogatepass").split("\0")[0]


def get_html():
    """The fragment, found like a program that pastes would."""
    data = get(CF_HTML)
    if data is None:
        return None
    offsets = {name: int(value) for name, value in
               re.findall(rb"(\w+):(\d+)\r\n", data[:data.index(b"<")])}
    return data[offsets[b"StartFragment"]:offsets[b"EndFragment"]].decode()


@contextmanager
def slow_owner():
    """Own the clipboard with a window that takes a while to let go of it.
    Yields an event that is set when that starts."""
    ready, asked, done = (threading.Event() for _ in range(3))

    @WNDPROC
    def procedure(hwnd, message, wparam, lparam):
        if message == WM_DESTROYCLIPBOARD:
            asked.set()
            time.sleep(1)
        return user32.DefWindowProcW(hwnd, message, wparam, lparam)

    def run():
        hwnd = user32.CreateWindowExW(0, "STATIC", "", 0, 0, 0, 0, 0, None, None, None, None)
        user32.SetWindowLongPtrW(hwnd, -4, procedure)
        user32.OpenClipboard(hwnd)
        user32.EmptyClipboard()
        user32.CloseClipboard()
        ready.set()
        message = w.MSG()
        while not done.is_set():
            while user32.PeekMessageW(c.byref(message), None, 0, 0, 1):
                user32.DispatchMessageW(c.byref(message))
            time.sleep(0.01)
        user32.DestroyWindow(w.HWND(hwnd))

    thread = threading.Thread(target=run)
    thread.start()
    ready.wait()
    try:
        yield asked
    finally:
        done.set()
        thread.join()


def b64(data):
    return base64.b64encode(data.encode() if isinstance(data, str) else data).decode()


def osc52(kind, data):
    return f"\x1b]52;{kind};{data}\x1b\\"


def osc5522(metadata, payload=None):
    return f"\x1b]5522;{metadata}" + (f";{payload}" if payload else "") + "\x1b\\"


def kitty_write(contents, metadata=""):
    return (osc5522("type=write" + metadata)
            + "".join(osc5522(f"type=wdata:mime={b64(mime)}", b64(data))
                      for mime, data in contents)
            + osc5522("type=wdata"))


TEXT, LIST = b64("text/plain"), b64(".")
OK, DONE = osc5522("type=read:status=OK"), osc5522("type=read:status=DONE")


class Test:
    def __init__(self, window, checks):
        self.window, self.checks = window, checks
        self.closer = close.Closer(window)
        window.typed()

    def print(self, text, wait=True, repeat=False):
        path = self.window.output + (".repeat" if repeat else ".print")
        with open(path + ".new", "wb") as f:
            f.write(text.encode() if isinstance(text, str) else text)
        os.replace(path + ".new", path)
        if repeat:
            return
        if not wait:
            return
        if not keys.wait_for(lambda: not os.path.exists(path), 5):
            raise RuntimeError("the shell doesn't print")
        time.sleep(0.2)

    def paste(self):
        self.closer.press(V, CTRL_SHIFT)

    def asked(self, name, *buttons):
        dialog = self.closer.dialog()
        if not dialog:
            raise RuntimeError(f"{name} doesn't ask")
        self.equal(f"{name} asks", close.buttons(dialog), list(buttons))
        return dialog

    def not_asked(self, name):
        time.sleep(0.3)
        self.checks.report(f"{name} doesn't ask", not close.dialogs(self.window))

    def answer(self, dialog, accept, remember=False):
        """Accept with the button, or press Enter for the default."""
        if remember:
            user32.PostMessageW(dialog, TDM_CLICK_VERIFICATION, 1, 0)
        if accept:
            self.closer.accept(dialog)
        else:
            self.closer.answer(0x0D)
        if not self.closer.dialog_gone():
            raise RuntimeError("the dialog stays open")

    def answer_next(self, dialog):
        """Cancel a dialog that another one may follow at once."""
        user32.PostMessageW(dialog, close.TDM_CLICK_BUTTON, 2, 0)
        if not keys.wait_for(lambda: dialog not in close.dialogs(self.window), 5):
            raise RuntimeError("the dialog stays open")

    def equal(self, name, actual, expected):
        self.checks.report(name, actual == expected,
                           f": expected {expected!r}, got {actual!r}")

    def typed(self, name, expected):
        self.equal(name, self.window.typed(), expected)

    def escapes(self, when):
        """Keys that send what could be the start of an escape sequence."""
        for name, expected, *press in [
            ("Escape", "\x1b", ESCAPE, ()),
            ("Escape again", "\x1b", ESCAPE, ()),
            ("Alt+[", "\x1b[", BRACKET, ALT, WM_SYSKEYDOWN),
            ("Alt+O", "\x1bo", O, ALT, WM_SYSKEYDOWN),
            ("Alt+Shift+O", "\x1bO", O, ALT + SHIFT, WM_SYSKEYDOWN),
            ("Alt+Backspace", "\x1b\x7f", BACKSPACE, ALT, WM_SYSKEYDOWN),
            ("two ESC at once", "\x1b\x1b", H, CTRL_SHIFT),
            ("text that ends in ESC", "abc\x1b", G, CTRL_SHIFT),
            ("Escape after those", "\x1b", ESCAPE, ()),
        ]:
            self.closer.press(*press)
            self.typed(f"{name} {when}", expected)

    def on_clipboard(self, name, expected):
        keys.wait_for(lambda: get_text() == expected, 1)
        self.equal(name, get_text(), expected)


def open_window(exe, *options):
    return keys.open_window(exe, options, (os.path.abspath(__file__), "--shell"))


def escapes_after_write(test):
    """ConPTY must not hold back an ESC after it got the reply to OSC 5522."""
    test.escapes("before OSC 5522")
    test.print(kitty_write([("text/plain", "a")]))
    test.typed("OSC 5522 write before Escape", osc5522("type=write:status=DONE"))
    test.escapes("after OSC 5522 write")


def escapes_after_read(test):
    put("a")
    test.print(osc5522("type=read", TEXT))
    test.typed("OSC 5522 read before Escape", OK + osc5522(
        f"type=read:status=DATA:mime={TEXT}", b64("a")) + DONE)
    test.escapes("after OSC 5522 read")


def allowed(test):
    """Nothing needs to be confirmed in this window."""
    put("한글 👻")
    test.paste()
    test.typed("paste", "한글 👻")
    put("a\r\nb\r\n\r\nc")
    test.paste()
    test.typed("paste lines with one Enter each", "a\rb\r\rc")
    test.print("\x1b[?2004h")
    test.paste()
    test.typed("paste lines in brackets", "\x1b[200~a\nb\n\nc\x1b[201~")
    test.print("\x1b[?2004l")
    put("a\ud800b")
    test.paste()
    test.typed("paste an unpaired surrogate", "a\ufffdb")

    test.print("\x1b[2J\x1b[H\x1b[1m한글\x1b[0m 1\r\nline 2")
    test.closer.press(A, CTRL_SHIFT)
    test.closer.press(C, CTRL_SHIFT)
    test.on_clipboard("copy lines", "한글 1\r\nline 2")
    html = get_html() or ""
    test.checks.report("copy as HTML too", html.startswith("<div") and html.endswith("</div>")
                       and "bold" in html, f": got {html!r}")
    test.checks.report("Windows adds other text formats", get(CF_TEXT))
    # The core is locked while it copies, so the window must not handle a
    # message that needs the core in the meantime.
    with slow_owner() as asked:
        test.closer.press(A, CTRL_SHIFT)
        test.closer.press(C, CTRL_SHIFT)
        waited = asked.wait(2)
        answered = user32.SendMessageTimeoutW(
            test.window.hwnd, WM_KILLFOCUS, 0, 0, 0, 3000, None)
        test.checks.report("copy while another window lets go of the clipboard",
                           waited and answered)
        if not answered:
            raise RuntimeError("the window hangs")
    test.on_clipboard("the copy waited", "한글 1\r\nline 2")
    test.closer.press(A, CTRL_SHIFT)
    test.closer.press(H, CTRL_SHIFT)
    test.equal("copy only HTML", (get_text(), get_html() is not None), (None, True))
    test.window.typed()

    test.print(osc52("c", b64("한글\nb\r\nc")))
    test.on_clipboard("OSC 52 write", "한글\r\nb\r\nc")
    test.print(osc52("p", b64("primary")) + osc52("s", b64("selection")))
    test.on_clipboard("OSC 52 write elsewhere is ignored", "한글\r\nb\r\nc")
    test.print(osc52("c", b64(b"a\xffb")))
    test.on_clipboard("OSC 52 write of invalid UTF-8", "a\ufffdb")

    test.print(kitty_write([("text/plain", "한글\nb"), ("text/html", "<b>한글</b>"),
                            ("image/png", b"\x89PNG")]))
    test.typed("OSC 5522 write", osc5522("type=write:status=DONE"))
    test.on_clipboard("OSC 5522 writes text", "한글\r\nb")
    test.equal("OSC 5522 writes HTML", get_html(), "<b>한글</b>")
    test.print(osc5522("type=read", LIST))
    listing = test.window.typed()
    match = re.search(f"mime={LIST};([^\x1b]*)", listing)
    test.equal("OSC 5522 list", match and base64.b64decode(match[1]).split(), [b"text/plain"])
    test.print(osc5522("type=read", b64("text/plain image/png")))
    test.typed("OSC 5522 read", OK + osc5522(
        f"type=read:status=DATA:mime={TEXT}", b64("한글\nb")) + DONE)
    test.print(kitty_write([("image/png", b"\x89PNG")]))
    test.typed("OSC 5522 write of an image", osc5522("type=write:status=ENOSYS"))
    test.on_clipboard("OSC 5522 write of an image changes nothing", "한글\r\nb")
    test.print(kitty_write([("text/plain", "a")], ":loc=primary"))
    test.typed("OSC 5522 write elsewhere", osc5522("type=write:status=ENOSYS"))
    test.print(osc5522("type=read:loc=primary", TEXT))
    test.typed("OSC 5522 read elsewhere", osc5522("type=read:status=ENOSYS"))
    test.print(kitty_write([]))
    test.typed("OSC 5522 clear", osc5522("type=write:status=DONE"))
    test.equal("OSC 5522 clears everything", (get_text(), get_html()), (None, None))
    test.print(osc5522("type=read", TEXT))
    test.typed("OSC 5522 read of nothing", OK + DONE)

    put("locked")
    with clipboard():
        test.paste()
        # The key isn't bound if there is nothing to paste.
        typed = test.window.typed()
        test.checks.report("paste from a locked clipboard", "locked" not in typed,
                           f": got {typed!r}")
        test.print(kitty_write([("text/plain", "a")]))
        test.typed("write to a locked clipboard", osc5522("type=write:status=EIO"))
    test.on_clipboard("a failed write changes nothing", "locked")
    with clipboard():
        test.print(kitty_write([("text/plain", "waited")]), wait=False)
        time.sleep(0.1)
    test.typed("write to a clipboard that is locked for a moment",
               osc5522("type=write:status=DONE"))
    test.on_clipboard("the write waited", "waited")


PASTE, ACCESS = ("Paste", "Cancel"), ("Allow", "Deny")


def asks(test):
    """The defaults, where some of it needs to be confirmed."""
    put("a\r\nb")
    test.paste()
    test.answer(test.asked("an unsafe paste", *PASTE), accept=False)
    test.typed("Enter cancels an unsafe paste", "")
    test.paste()
    dialog = test.asked("an unsafe paste again", *PASTE)
    put("changed")
    test.answer(dialog, accept=True)
    test.typed("the paste is what the dialog showed", "a\rb")
    put("a\r\nb")

    data = OK + osc5522(f"type=read:status=DATA:mime={TEXT}", b64("a\nb")) + DONE
    denied = osc5522("type=read:status=EPERM")
    test.print(osc5522("type=read", TEXT))
    dialog = test.asked("OSC 5522 read", *ACCESS)
    test.print(osc5522("type=read", TEXT) * 2)
    test.typed("OSC 5522 reads behind the dialog are denied", denied * 2)
    test.print(osc5522("type=read", LIST))
    test.checks.report("OSC 5522 list works behind the dialog",
                       "status=DONE" in test.window.typed())
    test.equal("only one dialog at a time", close.dialogs(test.window), [dialog])
    test.answer(dialog, accept=False)
    test.typed("Enter denies OSC 5522 read", denied)
    test.print(osc5522("type=read", TEXT) * 2)
    test.answer(test.asked("two OSC 5522 reads", *ACCESS), accept=True)
    test.typed("the first is allowed and the second is denied", denied + data)
    test.not_asked("the second read")

    read = osc5522(f"type=read:pw={b64('secret')}:name={b64('test')}", TEXT)
    for accept in (False, True):
        test.print(read)
        test.answer(test.asked("OSC 5522 read with a password", *ACCESS), accept, remember=True)
        test.typed("the answer" if accept else "a denied read isn't remembered",
                   data if accept else denied)
    test.print(read)
    test.typed("an allowed read is remembered", data)
    test.print(osc5522("type=read", TEXT))
    test.answer(test.asked("OSC 5522 read without the password", *ACCESS), accept=False)
    test.window.typed()

    test.print("\x1b[?5522h")
    test.paste()
    event = test.window.typed()
    password = re.search(r"pw=([^:;\x1b]+)", event)
    test.checks.report("a paste event", password and TEXT not in event.split(LIST)[0],
                       f": got {event!r}")
    if password:
        test.print(osc5522(f"type=read:pw={password[1]}:name={b64('Paste event')}", TEXT))
        test.typed("the program pastes after the event", OK + osc5522(
            f"type=read:status=DATA:mime={TEXT}", b64("a\nb")) + DONE)


def asks_to_write(test):
    put("old")
    test.print(osc52("c", b64("new")))
    test.answer(test.asked("OSC 52 write", *ACCESS), accept=False)
    test.on_clipboard("Enter denies OSC 52 write", "old")
    test.print(osc52("c", b64("first\nline")) + osc52("c", b64("second")))
    test.answer(test.asked("OSC 52 write again", *ACCESS), accept=True)
    test.on_clipboard("OSC 52 write is allowed", "first\r\nline")
    test.not_asked("a second write behind the dialog")

    write = kitty_write([("text/plain", "kitty"), ("text/html", "<b>kitty</b>")])
    test.print(write)
    test.answer(test.asked("OSC 5522 write", *ACCESS), accept=False)
    test.typed("Enter denies OSC 5522 write", osc5522("type=write:status=EPERM"))
    test.on_clipboard("a denied write changes nothing", "first\r\nline")
    test.print(write)
    test.answer(test.asked("OSC 5522 write again", *ACCESS), accept=True)
    test.typed("OSC 5522 write is allowed", osc5522("type=write:status=DONE"))
    test.equal("OSC 5522 writes everything", (get_text(), get_html()),
               ("kitty", "<b>kitty</b>"))

    test.print(osc52("c", b64("remembered")))
    test.answer(test.asked("OSC 52 write to remember", *ACCESS), accept=True, remember=True)
    test.print(osc52("c", b64("not asked")))
    test.not_asked("OSC 52 write after an allowed one is remembered")
    test.on_clipboard("an allowed OSC 52 write is remembered", "not asked")


def denies_and_exits(test):
    put("old")
    test.print(kitty_write([("text/plain", "new")]))
    dialog = test.asked("OSC 5522 write before the shell exits", *ACCESS)
    test.answer(dialog, accept=False)
    test.print(osc52("c", b64("new")))
    test.answer(test.asked("OSC 52 write to deny for good", *ACCESS), accept=False, remember=True)
    test.print(osc52("c", b64("new")))
    test.not_asked("OSC 52 write after a denied one is remembered")
    test.on_clipboard("a denied OSC 52 write is remembered", "old")

    test.print(osc5522("type=read", TEXT))
    test.asked("OSC 5522 read before the shell exits", *ACCESS)
    open(test.window.output + ".exit", "w").close()
    code = test.closer.exited()
    test.checks.report("the shell exits behind the dialog", code == 0, f": exit code {code}")


READ, DENIED = osc5522("type=read", TEXT), osc5522("type=read:status=EPERM")


def denies_in_a_row(test):
    """After three denials in a row, a program can't ask anymore."""
    put("a\r\nb")
    test.print(READ)
    dialog = test.asked("a read", *ACCESS)
    test.print(READ * 3)
    test.answer(dialog, accept=False)
    for accept in (False, True, False, False):
        test.print(READ)
        test.answer(test.asked("a read before the third denial in a row", *ACCESS), accept)
    test.paste()
    test.answer(test.asked("an unsafe paste between denials", *PASTE), accept=True)
    test.paste()
    test.answer(test.asked("an unsafe paste to cancel", *PASTE), accept=False)
    test.window.typed()
    test.print(osc52("c", b64("new")))
    test.answer(test.asked("a write before the third denial", *ACCESS), accept=False)

    test.print(READ)
    test.not_asked("a read after three denials")
    test.typed("a read after three denials is denied", DENIED)
    test.print(kitty_write([("text/plain", "new")]))
    test.not_asked("OSC 5522 write after three denials")
    test.typed("OSC 5522 write after three denials is denied",
               osc5522("type=write:status=EPERM"))
    test.print(osc52("c", b64("new")))
    test.not_asked("OSC 52 write after three denials")
    test.on_clipboard("nothing was written", "a\r\nb")
    test.print(osc5522("type=read", LIST))
    test.checks.report("OSC 5522 list still works", "status=DONE" in test.window.typed())
    test.paste()
    test.answer(test.asked("an unsafe paste after three denials", *PASTE), accept=False)

    test.closer.press(COMMA, CTRL_SHIFT)
    test.print(READ)
    test.answer(test.asked("a read after reloading the configuration", *ACCESS), accept=False)


def denies_a_loop(test):
    """A program that never stops asking can't keep the user from closing."""
    put("secret")
    test.print(READ, repeat=True)
    for _ in range(3):
        test.answer_next(test.asked("a program in a loop", *ACCESS))
    test.not_asked("the loop after three denials")
    test.checks.report("the window is enabled again",
                       user32.IsWindowEnabled(test.window.hwnd))
    test.closer.title_bar()
    code = test.closer.exited()
    test.checks.report("the window closes despite the loop", code == 0, f": exit code {code}")


def closes_behind(test):
    """Closing cancels a clipboard dialog and then asks as usual."""
    put("a\r\nb")
    for name, ask, buttons, reply in [
        ("a read", lambda: test.print(READ), ACCESS, DENIED),
        ("an unsafe paste", test.paste, PASTE, ""),
    ]:
        ask()
        test.asked(name, *buttons)
        test.closer.behind_dialog()
        time.sleep(0.3)
        dialog = test.asked(f"closing behind {name}", "Close", "Cancel")
        test.typed(f"closing denies {name}", reply)
        test.closer.behind_dialog()
        time.sleep(0.3)
        test.equal("closing twice asks once", close.dialogs(test.window), [dialog])
        test.closer.answer(0x1B)
        test.checks.report(f"closing behind {name} is canceled",
                           test.closer.dialog_gone() and test.closer.stays_open())

    test.print(osc52("c", b64("new")))
    dialog = test.asked("OSC 52 write", *ACCESS)
    user32.PostMessageW(dialog, TDM_CLICK_VERIFICATION, 1, 0)
    time.sleep(0.3)
    test.closer.behind_dialog()
    time.sleep(0.3)
    test.answer_next(test.asked("closing behind OSC 52 write", "Close", "Cancel"))
    test.print(osc52("c", b64("new")))
    test.answer(test.asked("OSC 52 write, as the checkbox wasn't an answer", *ACCESS), accept=True)

    # These denials aren't the user's, so the program can still ask.
    test.print(READ, repeat=True)
    for _ in range(4):
        test.asked("a program in a loop", *ACCESS)
        test.closer.behind_dialog()
        time.sleep(0.3)
        dialog = test.asked("closing despite the loop", "Close", "Cancel")
        test.answer_next(dialog)
    test.asked("the loop after closing was canceled", *ACCESS)
    test.closer.behind_dialog()
    time.sleep(0.3)
    test.asked("closing for good", "Close", "Cancel")
    test.closer.answer(0x0D)
    code = test.closer.exited()
    test.checks.report("the window closes", code == 0, f": exit code {code}")


def closes_at_once(test):
    put("secret")
    test.print(READ, repeat=True)
    test.asked("a read before closing", *ACCESS)
    test.closer.behind_dialog()
    code = test.closer.exited()
    test.checks.report("the window closes without asking", code == 0, f": exit code {code}")


def main(exe):
    checks = keys.Checks(None, False)
    bindings = ("--keybind=ctrl+shift+h=text:\\x1b\\x1b",
                "--keybind=ctrl+shift+g=text:abc\\x1b")
    for run, *options in [
        (escapes_after_write, *bindings),
        (escapes_after_read, *bindings, "--clipboard-read=allow"),
        (allowed, "--clipboard-read=allow", "--clipboard-paste-protection=false",
         "--keybind=ctrl+shift+h=copy_to_clipboard:html"),
        (asks,),
        (asks_to_write, "--clipboard-write=ask"),
        (denies_and_exits, "--clipboard-write=ask"),
        (denies_in_a_row, "--clipboard-write=ask"),
        (denies_a_loop,),
        (closes_behind, "--confirm-close-surface=true", "--clipboard-write=ask"),
        (closes_at_once,),
    ]:
        with open_window(exe, *options) as window:
            run(Test(window, checks))
    print(f"{checks.failed} failed" if checks.failed else "all passed")
    return 1 if checks.failed else 0


if __name__ == "__main__":
    if sys.argv[1:2] == ["--shell"]:
        sys.exit(shell(sys.argv[2]))
    if sys.argv[1:2] == ["--run"]:
        sys.stdout.reconfigure(encoding="utf-8")
        sys.exit(main(sys.argv[2]))

    parser = argparse.ArgumentParser(description="Copies and pastes in a real Ghostty window.")
    parser.add_argument("exe", nargs="?", default="zig-out/bin/ghostty.exe")
    options = parser.parse_args()
    sys.exit(keys.on_own_desktop(__file__, os.path.abspath(options.exe), own_clipboard=True))
