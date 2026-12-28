"""Reloads the configuration of a real Ghostty window on Windows.

    zig build -Dapp-runtime=win32
    python test/windows/config.py [ghostty.exe]

Checks that Ctrl+Shift+, applies a changed file, when the dialog about
configuration errors opens, and what its answers do. Only the standard library
is needed. Exits with 1 if a check failed.

This runs on a hidden desktop like keys.py. What the dialog says isn't checked,
because Windows doesn't draw there.
"""

import argparse
import ctypes as c
import os
import sys
import tempfile
import time
from contextlib import contextmanager
from ctypes import wintypes as w

import close
import keys
from close import CTRL_SHIFT, WM_CLOSE
from keys import user32

# Virtual key, scan code
COMMA, H = (0xBC, 0x33), (0x48, 0x23)

BUTTONS = ["Reload Configuration", "Ignore"]
ERROR = "no-such-option = 1\n"


kernel32 = c.WinDLL("kernel32", use_last_error=True)
kernel32.CreateFileW.restype = w.HANDLE
kernel32.CreateFileW.argtypes = [
    w.LPCWSTR, w.DWORD, w.DWORD, c.c_void_p, w.DWORD, w.DWORD, w.HANDLE]
kernel32.CloseHandle.argtypes = [w.HANDLE]


@contextmanager
def locked(path):
    """Open the file without letting anyone else read it."""
    # GENERIC_READ, OPEN_EXISTING
    handle = kernel32.CreateFileW(path, 0x80000000, 0, None, 3, 0, None)
    if handle == w.HANDLE(-1).value:
        raise c.WinError(c.get_last_error())
    try:
        yield
    finally:
        kernel32.CloseHandle(handle)


class Test:
    def __init__(self, window, checks, path):
        self.window, self.report, self.path = window, checks.report, path
        self.closer = close.Closer(window)

    def write(self, text):
        with open(self.path, "w", encoding="utf-8") as f:
            f.write(text)

    def reload(self):
        self.closer.press(COMMA, CTRL_SHIFT)

    def title(self, name, expected):
        """The title in the configuration shows which one is in use."""
        keys.wait_for(lambda: close.text(self.window.hwnd) == expected, 3)
        actual = close.text(self.window.hwnd)
        self.report(name, actual == expected, f": expected {expected!r}, got {actual!r}")

    def asked(self, name):
        # Ghostty tries for a few seconds to open a locked file.
        keys.wait_for(lambda: close.dialogs(self.window), 10)
        dialog = self.closer.dialog()
        labels = dialog and close.buttons(dialog)
        self.report(name, labels == BUTTONS, f": got {labels!r}")
        if not dialog:
            raise RuntimeError("there is no dialog to answer")
        return dialog

    def click_reload(self, dialog):
        self.closer.accept(dialog)
        return keys.wait_for(lambda: dialog not in close.dialogs(self.window), 5)

    def ignored(self, name):
        self.report(name, self.closer.dialog_gone() and self.closer.stays_open())


def run(test):
    closer = test.closer
    test.asked("errors at the start are shown")
    test.title("the rest of the file is applied", "start")
    closer.answer(0x0D)
    test.ignored("Enter ignores the errors")

    test.write("title = fixed\n")
    test.reload()
    test.title("Ctrl+Shift+, applies the file", "fixed")
    test.report("nothing is shown without errors", closer.stays_open())

    test.write("title = broken\n" + ERROR)
    test.reload()
    test.asked("errors of a reload are shown")
    test.title("a reload with errors applies the rest", "broken")
    closer.answer(0x1B)
    test.ignored("Escape ignores the errors")
    test.title("ignoring changes nothing", "broken")

    test.reload()
    user32.PostMessageW(test.asked("the errors are shown again"), WM_CLOSE, 0, 0)
    test.ignored("the X ignores the errors")

    test.reload()
    dialog = test.asked("the errors are shown before the button is used")
    test.report("the button closes the dialog", test.click_reload(dialog))
    dialog = test.asked("the button shows errors that are still there")
    test.write("title = button\n")
    test.report("the button closes the dialog again", test.click_reload(dialog))
    test.title("the button applies the file", "button")
    test.report("the button shows nothing without errors", closer.stays_open())

    # The actions of a chain belong to the configuration that is replaced.
    test.write("title = chain\nconfirm-close-surface = true\n"
               "keybind = ctrl+shift+h=reload_config\nkeybind = chain=reload_config\n")
    test.reload()
    test.title("a chain is bound", "chain")
    for i in range(3):
        with open(test.path, encoding="utf-8") as f:
            text = f.read()
        test.write(text.replace(text.split("\n")[0], f"title = chain {i}"))
        closer.press(H, CTRL_SHIFT)
        test.title(f"a chain reloads {i}", f"chain {i}")

    # Keys don't get to the window behind a dialog, but this one was already
    # on its way.
    closer.title_bar()
    dialog = closer.dialog()
    test.report("closing asks after a reload turned that on",
                dialog and close.buttons(dialog) == ["Close", "Cancel"])
    test.write("title = behind\n" + ERROR)
    test.reload()
    test.title("a reload works behind a dialog", "behind")
    test.report("only one dialog at a time", close.dialogs(test.window) == [dialog])
    closer.answer(0x1B)
    keys.wait_for(lambda: dialog not in close.dialogs(test.window), 5)
    test.asked("the errors are shown once the other dialog is gone")

    closer.behind_dialog()
    time.sleep(0.3)
    test.report("closing is ignored behind the errors", len(close.dialogs(test.window)) == 1)
    open(test.window.output + ".exit", "w").close()
    code = closer.exited()
    test.report("the shell exits behind the errors", code == 0, f": exit code {code}")


def unreadable(test):
    """The file is in the default place, and a theme is set by an option, which
    makes the configuration load twice."""
    test.title("the default file is applied", "default")
    test.write("title = changed\n")
    with locked(test.path):
        test.reload()
        dialog = test.asked("a file that can't be read is shown")
        test.title("the old configuration is kept", "default")
        test.report("the button closes the dialog", test.click_reload(dialog))
        test.asked("the button shows that it still can't be read")
        test.title("the old configuration is still kept", "default")
    test.closer.accept(close.dialogs(test.window)[0])
    test.title("the button applies the file once it can be read", "changed")
    test.report("nothing is shown then", test.closer.dialog_gone() and test.closer.stays_open())

    test.write("title = again\n")
    test.reload()
    test.title("a reload works after that", "again")


def main(exe):
    checks = keys.Checks(None, False)
    with tempfile.TemporaryDirectory() as directory:
        path = os.path.join(directory, "config")
        with open(path, "w") as f:
            f.write("title = start\n" + ERROR)
        with close.open_window(exe, f"--config-file={path}") as window:
            run(Test(window, checks, path))

        os.environ["XDG_CONFIG_HOME"] = directory
        os.mkdir(os.path.join(directory, "ghostty"))
        path = os.path.join(directory, "ghostty", "config.ghostty")
        theme = os.path.join(directory, "theme")
        with open(theme, "w") as f:
            f.write("background = 000000\n")
        options = "--config-default-files=true", f"--theme={theme}"
        with open(path, "w") as f:
            f.write("title = default\n")
        with close.open_window(exe, *options) as window:
            unreadable(Test(window, checks, path))
        with locked(path), close.open_window(exe, *options) as window:
            test = Test(window, checks, path)
            test.asked("a file that can't be read at the start is shown")
            test.closer.answer(0x0D)
            test.ignored("Enter ignores that")
        with locked(path), close.open_window(exe) as window:
            checks.report("a default file that isn't used isn't shown",
                          close.Closer(window).stays_open())
    print(f"{checks.failed} failed" if checks.failed else "all passed")
    return 1 if checks.failed else 0


if __name__ == "__main__":
    if sys.argv[1:2] == ["--run"]:
        sys.stdout.reconfigure(encoding="utf-8")
        sys.exit(main(sys.argv[2]))

    parser = argparse.ArgumentParser(
        description="Reloads the configuration of a real Ghostty window.")
    parser.add_argument("exe", nargs="?", default="zig-out/bin/ghostty.exe")
    options = parser.parse_args()
    sys.exit(keys.on_own_desktop(__file__, os.path.abspath(options.exe)))
