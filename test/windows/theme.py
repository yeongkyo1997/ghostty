"""Checks whether a real Ghostty window on Windows is light or dark.

    zig build -Dapp-runtime=win32
    python test/windows/theme.py [ghostty.exe]

Checks the title bar and `theme = light:X,dark:Y` with each `window-theme`, at
the start and after a reload, and what programs that ask for the color scheme
are told. Only the standard library is needed. Exits with 1 if a check failed.

This runs on a hidden desktop like keys.py. It leaves the settings of Windows
alone, so a change between light and dark there has to be checked by hand. The
color of the title bar isn't checked either, only what Ghostty asked for.
"""

import argparse
import ctypes as c
import os
import sys
import tempfile
import time
import winreg

import clipboard
import close
import config
import keys
from ctypes import wintypes as w
from keys import user32

DWMWA_USE_IMMERSIVE_DARK_MODE = 20
WM_SETTINGCHANGE = 0x1A
PERSONALIZE = r"Software\Microsoft\Windows\CurrentVersion\Themes\Personalize"

dwmapi = c.WinDLL("dwmapi")
dwmapi.DwmGetWindowAttribute.argtypes = [w.HWND, w.DWORD, c.c_void_p, w.DWORD]
user32.SendMessageW.restype = c.c_ssize_t
user32.SendMessageW.argtypes = [w.HWND, w.UINT, c.c_size_t, c.c_void_p]


def system_scheme():
    try:
        with winreg.OpenKey(winreg.HKEY_CURRENT_USER, PERSONALIZE) as key:
            return "light" if winreg.QueryValueEx(key, "AppsUseLightTheme")[0] else "dark"
    except OSError:
        return "light"


def title_bar(window):
    dark = w.BOOL()
    result = dwmapi.DwmGetWindowAttribute(
        window.hwnd, DWMWA_USE_IMMERSIVE_DARK_MODE, c.byref(dark), c.sizeof(dark))
    if result:
        raise c.WinError(result)
    return "dark" if dark else "light"


class Test(config.Test):
    def scheme(self, name, expected):
        keys.wait_for(lambda: title_bar(self.window) == expected, 3)
        actual = title_bar(self.window)
        self.report(f"{name}: the title bar is {expected}", actual == expected,
                    f": got {actual}")

    def colors_changed(self):
        """What Windows sends for a change of its colors, and also without one."""
        area = c.create_unicode_buffer("ImmersiveColorSet")
        user32.SendMessageW(self.window.hwnd, WM_SETTINGCHANGE, 0, c.addressof(area))


def variants(directory):
    """A theme with a title, which shows the variant that is in use."""
    for name, background in ("light", "ffffff"), ("dark", "000000"):
        with open(os.path.join(directory, name), "w") as f:
            f.write(f"background = {background}\ntitle = {name}\n")
    path = directory.replace("\\", "/")
    return f"theme = light:{path}/light,dark:{path}/dark\n"


def run(test, theme, system):
    test.scheme("a dark window-theme at the start", "dark")
    for text, expected in [
        ("window-theme = light\nbackground = 000000\n", "light"),
        ("window-theme = dark\nbackground = ffffff\n", "dark"),
        ("background = ffffff\n", "light"),
        ("background = 000000\n", "dark"),
        ("window-theme = ghostty\nbackground = ffffff\n", "light"),
        ("window-theme = ghostty\nbackground = 000000\n", "dark"),
        ("window-theme = system\n", system),
    ]:
        test.write(text)
        test.reload()
        test.scheme(" and ".join(text.split("\n")[:-1]), expected)

    for text, expected in [
        ("window-theme = light\n", "light"),
        ("window-theme = dark\n", "dark"),
        ("", system),
        ("window-theme = dark\n", "dark"),
        ("window-theme = ghostty\n", system),
    ]:
        test.write(theme + text)
        test.reload()
        name = f"theme with {text.strip() or 'the default window-theme'}"
        test.title(f"{name}: it is {expected}", expected)
        test.scheme(name, expected)

    test.colors_changed()
    test.title("a message without a change changes nothing", system)
    test.report("the window still works", test.closer.stays_open())


def variants_disagree(test, theme, directory):
    """Each variant asks for the other one, which must not go on forever."""
    for name, other in ("light", "dark"), ("dark", "light"):
        with open(os.path.join(directory, name), "a") as f:
            f.write(f"window-theme = {other}\n")
    test.write(theme)
    test.reload()
    # The dark background at the start loads the dark variant first.
    test.title("the dark variant asks for the light one", "light")
    seen = set()
    end = time.monotonic() + 1
    while time.monotonic() < end:
        seen.add((close.text(test.window.hwnd), title_bar(test.window)))
    test.report("the light one doesn't switch back", seen == {("light", "light")}, f": got {seen}")
    test.report("the window still works after that", test.closer.stays_open())


def errors_once(test, theme):
    """A new color scheme loads the configuration again, but the user has seen
    the errors in it."""
    test.asked("errors at the start are shown")
    test.closer.answer(0x1B)
    test.ignored("Escape ignores them")
    for scheme in "light", "dark":
        test.write(f"{theme}window-theme = {scheme}\n{config.ERROR}")
        test.reload()
        test.asked(f"errors are shown for a reload to {scheme}")
        test.title(f"the theme is {scheme}", scheme)
        test.closer.answer(0x1B)
        test.ignored(f"errors are shown once for a reload to {scheme}")


REPORTS = {"dark": "\x1b[?997;1n", "light": "\x1b[?997;2n"}


def reports(window, checks, path, theme, start):
    """What a program is told that asks for the color scheme, and one that
    turned on mode 2031 to be told about changes."""
    shell = clipboard.Test(window, checks)
    test = Test(window, checks, path)
    name = "with a light and a dark theme" if theme else "without a theme"
    other = "light" if start == "dark" else "dark"

    shell.print("\x1b[?996n")
    shell.typed(f"{start} is the answer at the start {name}", REPORTS[start])
    shell.print("\x1b[?2031h")
    shell.typed("mode 2031 alone reports nothing", "")
    for scheme in other, start:
        test.write(f"{theme}window-theme = {scheme}\n")
        test.reload()
        test.scheme(f"a reload to {scheme} {name}", scheme)
        # A reload also reports the color scheme from before it.
        actual = window.typed()
        checks.report(f"mode 2031 reports {scheme} last {name}",
                      actual.endswith(REPORTS[scheme]), f": got {actual!r}")
        shell.print("\x1b[?996n")
        shell.typed(f"{scheme} is the answer after a reload {name}", REPORTS[scheme])


def main(exe):
    checks = keys.Checks(None, False)
    system = system_scheme()
    with tempfile.TemporaryDirectory() as directory:
        theme = variants(directory)
        path = os.path.join(directory, "config")
        with open(path, "w") as f:
            f.write("window-theme = dark\n")
        with close.open_window(exe, f"--config-file={path}") as window:
            run(Test(window, checks, path), theme, system)
        for scheme in "light", "dark":
            with open(path, "w") as f:
                f.write(f"{theme}window-theme = {scheme}\n")
            with close.open_window(exe, f"--config-file={path}") as window:
                test = Test(window, checks, path)
                test.title(f"the theme is {scheme} at the start", scheme)
                test.scheme(f"{scheme} at the start", scheme)
        with open(path, "a") as f:
            f.write(config.ERROR)
        with close.open_window(exe, f"--config-file={path}") as window:
            errors_once(Test(window, checks, path), theme)
        with open(path, "w") as f:
            f.write("title = start\n")
        with close.open_window(exe, f"--config-file={path}") as window:
            variants_disagree(Test(window, checks, path), theme, directory)
        theme = variants(directory)
        for text in "", theme:
            for scheme in "light", "dark":
                with open(path, "w") as f:
                    f.write(f"{text}window-theme = {scheme}\n")
                with clipboard.open_window(exe, f"--config-file={path}") as window:
                    reports(window, checks, path, text, scheme)
    print(f"{checks.failed} failed" if checks.failed else "all passed")
    return 1 if checks.failed else 0


if __name__ == "__main__":
    if sys.argv[1:2] == ["--run"]:
        sys.stdout.reconfigure(encoding="utf-8")
        sys.exit(main(sys.argv[2]))

    parser = argparse.ArgumentParser(
        description="Checks whether a real Ghostty window is light or dark.")
    parser.add_argument("exe", nargs="?", default="zig-out/bin/ghostty.exe")
    options = parser.parse_args()
    sys.exit(keys.on_own_desktop(__file__, os.path.abspath(options.exe)))
