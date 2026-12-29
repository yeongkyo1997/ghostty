"""Runs CLI actions of Ghostty on Windows and checks where their output goes.

    zig build -Dapp-runtime=win32
    python test/windows/cli.py [ghostty.exe]

Checks that output of actions shows in the console of the shell that ran them,
that redirection still works, that the app itself stays off the console, and
that logs go to the debugger output. Only the standard library is needed. Exits
with 1 if a check failed.

The checks run in a hidden console of their own and read what it shows. The
window of the app opens on a hidden desktop, see keys.py.
"""

import argparse
import ctypes as c
import os
import subprocess
import sys
import tempfile
import time
import traceback
from ctypes import wintypes as w

import keys
from keys import user32

DEBUG_ONLY_THIS_PROCESS = 0x2
DETACHED_PROCESS = 0x8
WM_CLOSE = 0x10
WIDTH, HEIGHT = 200, 9999
LOG_LINE = "info: ghostty version="
# Set in the processes that run the checks: the file that collects the results
REPORT = "GHOSTTY_CLI_TEST_REPORT"


kernel32 = c.WinDLL("kernel32", use_last_error=True)
for name, restype, argtypes in [
    ("CreateFileW", w.HANDLE,
     [w.LPCWSTR, w.DWORD, w.DWORD, c.c_void_p, w.DWORD, w.DWORD, w.HANDLE]),
    ("CloseHandle", w.BOOL, [w.HANDLE]),
    ("SetConsoleScreenBufferSize", w.BOOL, [w.HANDLE, w._COORD]),
    ("GetConsoleScreenBufferInfo", w.BOOL, [w.HANDLE, c.c_void_p]),
    ("ReadConsoleOutputCharacterW", w.BOOL,
     [w.HANDLE, w.LPWSTR, w.DWORD, w._COORD, c.c_void_p]),
    ("FillConsoleOutputCharacterW", w.BOOL,
     [w.HANDLE, w.WCHAR, w.DWORD, w._COORD, c.c_void_p]),
    ("SetConsoleCursorPosition", w.BOOL, [w.HANDLE, w._COORD]),
    ("GetConsoleProcessList", w.DWORD, [c.c_void_p, w.DWORD]),
    ("WaitForDebugEventEx", w.BOOL, [c.c_void_p, w.DWORD]),
    ("ContinueDebugEvent", w.BOOL, [w.DWORD, w.DWORD, w.DWORD]),
    ("ReadProcessMemory", w.BOOL,
     [w.HANDLE, c.c_void_p, c.c_void_p, c.c_size_t, c.c_void_p]),
]:
    function = getattr(kernel32, name)
    function.restype, function.argtypes = restype, argtypes


def report(name, ok, detail=""):
    with open(os.environ[REPORT], "a", encoding="utf-8") as f:
        f.write(f"{'ok  ' if ok else 'FAIL'} {name}{'' if ok else detail}\n")


class Console:
    """The screen of the console that this process is in."""

    def __init__(self):
        # GENERIC_READ | GENERIC_WRITE, share read and write, OPEN_EXISTING
        self.handle = kernel32.CreateFileW("CONOUT$", 0xC0000000, 3, None, 3, 0, None)
        if not kernel32.SetConsoleScreenBufferSize(self.handle, w._COORD(WIDTH, HEIGHT)):
            raise c.WinError(c.get_last_error())

    def clear(self):
        written, start = w.DWORD(), w._COORD(0, 0)
        kernel32.FillConsoleOutputCharacterW(
            self.handle, " ", WIDTH * HEIGHT, start, c.byref(written))
        kernel32.SetConsoleCursorPosition(self.handle, start)

    def text(self):
        info = (c.c_short * 11)()
        kernel32.GetConsoleScreenBufferInfo(self.handle, info)
        cursor_row = info[3]
        line, read, lines = c.create_unicode_buffer(WIDTH + 1), w.DWORD(), []
        for y in range(cursor_row + 1):
            kernel32.ReadConsoleOutputCharacterW(
                self.handle, line, WIDTH, w._COORD(0, y), c.byref(read))
            lines.append(line[: read.value].rstrip())
        return "\n".join(lines).rstrip()


def tail(text):
    return f": the console shows {text[-600:]!r}"


def batch(directory, *lines):
    """Run the lines in a batch file, which waits for each program."""
    path = os.path.join(directory, "run.bat")
    with open(path, "w", encoding="mbcs") as f:
        f.write("@echo off\n" + "".join(f"{line}\n" for line in lines))
    shell = subprocess.Popen(["cmd", "/c", path])
    try:
        shell.wait(30)
    except subprocess.TimeoutExpired:
        stop(shell)
        report(f"{lines[0]} ends", False)


def stop(shell):
    """Kill a shell and what it started."""
    subprocess.run(["taskkill", "/T", "/F", "/PID", str(shell.pid)],
                   capture_output=True)
    shell.wait()


def shows(console, expected):
    """Wait for the lines to be on the screen. A line has to start like that."""

    def check():
        lines = console.text().split("\n")
        return all(any(line.startswith(e) for line in lines) for e in expected)

    return keys.wait_for(check, 20)


def ends_of_output(exe, *arguments):
    """The first and the last line of the output that the code page of the
    console can't garble, from a pipe."""
    piped = subprocess.run([exe, *arguments], capture_output=True, timeout=30)
    # +list-fonts has NULs in some names, which a console doesn't show.
    lines = piped.stdout.decode("utf-8", "replace").replace("\0", "").splitlines()
    plain = [line.rstrip() for line in lines if line.strip() and line.isascii()]
    return [plain[0], plain[-1]] if plain else ["(no output in a pipe)"]


def check_output(console, directory, exe):
    # A theme of the user, since a build may come without any
    themes = os.path.join(directory, "ghostty", "themes")
    os.makedirs(themes)
    with open(os.path.join(themes, "cli-test-theme"), "w") as f:
        f.write("background = 000000\n")
    os.environ["XDG_CONFIG_HOME"] = directory

    # These show a TUI in a terminal, which needs input that we don't have.
    for action in ["+list-themes", "+list-colors", "+list-keybinds"]:
        expected = ends_of_output(exe, action)
        console.clear()
        batch(directory, f'"{exe}" {action}')
        ok = shows(console, expected)
        report(f"{action} shows from a batch file", ok, tail(console.text()))

    # A pager would need input too.
    console.clear()
    batch(directory, "set PAGER=more.com", f'"{exe}" +explain-config font-size')
    report("+explain-config shows without a pager",
           shows(console, ends_of_output(exe, "+explain-config", "font-size")),
           tail(console.text()))

    for action in ["+version", "--help", "+list-fonts"]:
        expected = ends_of_output(exe, action)

        console.clear()
        batch(directory, f'"{exe}" {action}')
        ok = shows(console, expected)
        report(f"{action} shows from a batch file", ok, tail(console.text()))

        console.clear()
        quoted = exe.replace("'", "''")
        # PowerShell doesn't wait, and has to live until Ghostty has attached.
        shell = subprocess.Popen([
            "powershell", "-NoProfile", "-Command",
            f"& '{quoted}' {action}; Start-Sleep 30",
        ])
        ok = shows(console, expected)
        report(f"{action} shows from PowerShell", ok, tail(console.text()))
        stop(shell)


def check_errors(console, directory, exe):
    for name, arguments, message in [
        ("an unknown action", "+typo", "Error: unknown CLI action"),
        ("two actions", "+version +help", "Error: multiple CLI actions"),
    ]:
        console.clear()
        batch(directory, f'"{exe}" {arguments}')
        report(f"{name} shows its error", shows(console, [message]), tail(console.text()))


def check_redirection(console, directory, exe):
    def read(name):
        with open(os.path.join(directory, name), encoding="utf-8", errors="replace") as f:
            return f.read()

    out, err = os.path.join(directory, "out"), os.path.join(directory, "err")

    console.clear()
    batch(directory, f'"{exe}" +version > "{out}"', "echo done")
    report("> takes the output to the file", "Build Config" in read("out"),
           f": the file has {read('out')[:200]!r}")
    report("> keeps the output off the console", "Build Config" not in console.text(),
           tail(console.text()))

    for name, content, code in [("bad", "no-such-option = 1\n", 1), ("good", "title = fine\n", 0)]:
        config = os.path.join(directory, name)
        with open(config, "w", encoding="utf-8") as f:
            f.write(content)
        console.clear()
        batch(directory, f'"{exe}" +validate-config "--config-file={config}" > "{out}"',
              "echo code %errorlevel%")
        report(f"a batch file sees the exit code of a {name} config",
               shows(console, [f"code {code}"]), tail(console.text()))
        report(f"the file has {'the' if code else 'no'} errors of a {name} config",
               ("no-such-option" in read("out")) == bool(code),
               f": the file has {read('out')[:200]!r}")

    console.clear()
    batch(directory, f'"{exe}" +typo > "{out}"')
    report("> leaves errors on the console",
           shows(console, ["Error: unknown CLI action"]) and not read("out"),
           tail(console.text()))

    console.clear()
    batch(directory, f'"{exe}" +version 2> "{err}"')
    report("2> leaves the output on the console", shows(console, ["Build Config"]),
           tail(console.text()))

    console.clear()
    batch(directory, f'"{exe}" +version | findstr /c:"Build Config" > "{out}"')
    report("a pipe gets the output", "Build Config" in read("out"),
           f": the file has {read('out')[:200]!r}")


def ssh(path):
    """Runs in place of ssh: write which std handles are a console."""
    kernel32.GetStdHandle.restype = w.HANDLE
    kernel32.GetConsoleMode.argtypes = [w.HANDLE, c.c_void_p]
    mode = w.DWORD()
    handles = [kernel32.GetStdHandle(-10 - i) for i in range(3)]
    result = [bool(kernel32.GetConsoleMode(h, c.byref(mode))) for h in handles]
    with open(path, "w") as f:
        f.write(str(result))


def check_children_and_logs(console, directory, exe):
    path = os.path.join(directory, "ssh")
    batch(directory, f'"{exe}" +ssh --terminfo=false --forward-env=false'
          f' "--ssh={sys.executable}" "{os.path.abspath(__file__)}" --ssh "{path}"')
    result = None
    if os.path.exists(path):
        with open(path) as f:
            result = f.read()
    report("+ssh gives ssh a console", result == str([True] * 3), f": got {result}")

    console.clear()
    batch(directory, "set GHOSTTY_LOG=stderr", f'"{exe}" +list-colors --nope')
    report("GHOSTTY_LOG=stderr shows logs on the console",
           shows(console, [LOG_LINE, "error: CLI action failed"]), tail(console.text()))


def windows_of(pid):
    found = []

    @c.WINFUNCTYPE(w.BOOL, w.HWND, w.LPARAM)
    def callback(hwnd, _):
        owner, name = w.DWORD(), c.create_unicode_buffer(64)
        user32.GetWindowThreadProcessId(hwnd, c.byref(owner))
        user32.GetClassNameW(hwnd, name, 64)
        if owner.value == pid:
            found.append((hwnd, name.value, bool(user32.IsWindowVisible(hwnd))))
        return True

    user32.EnumWindows(callback, 0)
    return found


def run_detached(exe):
    """Runs without a console: run Ghostty, which then has none to attach to."""
    for action, code in [("+version", 0), ("+typo", 1)]:
        process = subprocess.Popen([exe, action])
        shown, end = set(), time.monotonic() + 30
        while process.poll() is None and time.monotonic() < end:
            shown.update(name for _, name, visible in windows_of(process.pid) if visible)
            time.sleep(0.02)
        if process.poll() is None:
            process.kill()
            process.wait()
        report(f"{action} without a console exits with {code}",
               process.returncode == code, f": got {process.returncode}")
        report(f"{action} without a console shows no window", not shown, f": got {shown}")


def app_command(exe):
    return [
        exe,
        "--config-default-files=false",
        "--confirm-close-surface=false",
        "-e", sys.executable, "-c", "import time; time.sleep(60)",
    ]


def app_window(pid):
    return next((hwnd for hwnd, name, _ in windows_of(pid) if name == "Ghostty"), None)


def check_app_console(exe):
    # No redirection, so the app starts like from a shortcut, but has a parent
    # with a console that it could attach to.
    process = subprocess.Popen(app_command(exe))
    try:
        hwnd = keys.wait_for(lambda: app_window(process.pid), 20)
        time.sleep(1)
        pids = (w.DWORD * 64)()
        attached = set(pids[: kernel32.GetConsoleProcessList(pids, 64)])
        report("the app stays off the console",
               hwnd and os.getpid() in attached and process.pid not in attached,
               f": window {hwnd}, pid {process.pid}, console has {attached}")
        if hwnd:
            user32.PostMessageW(hwnd, WM_CLOSE, 0, 0)
            process.wait(15)
    finally:
        if process.poll() is None:
            process.kill()
            process.wait()


def debug_output(command, env, app, stderr):
    """Run the command under a debugger and return what it sent to it. Closes
    the window of the app once it is up."""
    process = subprocess.Popen(
        command, env=env, creationflags=DEBUG_ONLY_THIS_PROCESS,
        stdout=subprocess.DEVNULL, stderr=stderr)
    # DEBUG_EVENT: the code and two ids, then a union at offset 16
    event = (c.c_uint64 * 24)()
    header, union = (w.DWORD * 3).from_buffer(event), c.addressof(event) + 16
    messages, end, closed, exited = [], time.monotonic() + 30, False, False
    try:
        while not exited and time.monotonic() < end:
            if app and not closed and (hwnd := app_window(process.pid)):
                time.sleep(1)
                closed = user32.PostMessageW(hwnd, WM_CLOSE, 0, 0)
            if not kernel32.WaitForDebugEventEx(event, 100):
                continue
            code, pid, tid = header
            status = 0x00010002  # DBG_CONTINUE
            if code == 1:  # EXCEPTION. Only the first breakpoint is ours.
                if w.DWORD.from_address(union).value != 0x80000003:
                    status = 0x80010001  # DBG_EXCEPTION_NOT_HANDLED
            elif code in (3, 6):  # CREATE_PROCESS, LOAD_DLL come with a file
                if file := w.HANDLE.from_address(union).value:
                    kernel32.CloseHandle(file)
            elif code == 5:  # EXIT_PROCESS
                exited = True
            elif code == 8:  # OUTPUT_DEBUG_STRING
                address = c.c_void_p.from_address(union).value
                wide = w.WORD.from_address(union + 8).value
                size = w.WORD.from_address(union + 10).value * (2 if wide else 1)
                data = c.create_string_buffer(size)
                kernel32.ReadProcessMemory(
                    int(process._handle), address, data, size, None)
                text = data.raw.decode("utf-16-le" if wide else "mbcs", "replace")
                messages.append(text.split("\0")[0])
            kernel32.ContinueDebugEvent(pid, tid, status)
    finally:
        if not exited:
            process.kill()
            # The process is only gone once the debugger has seen it go.
            while kernel32.WaitForDebugEventEx(event, 1000):
                kernel32.ContinueDebugEvent(header[1], header[2], 0x00010002)
        code = process.wait(15)
    if code:
        report(f"{command[1]} under a debugger exits with 0", False, f": got {code}")
    return messages


def check_logs(directory, exe):
    base = {k: v for k, v in os.environ.items() if k != "GHOSTTY_LOG"}
    for name, command, app in [
        ("the app", app_command(exe), True),
        ("+version", [exe, "+version"], False),
    ]:
        for log in [None, "no-windows"]:
            env = base if log is None else base | {"GHOSTTY_LOG": log}
            path = os.path.join(directory, "stderr")
            with open(path, "wb") as stderr:
                messages = debug_output(command, env, app, stderr)
            lines = [m for m in messages if m.startswith(LOG_LINE)]
            if log:
                report(f"GHOSTTY_LOG={log} keeps {name} from the debugger",
                       not lines, f": got {lines}")
            else:
                report(f"{name} logs to the debugger",
                       len(lines) == 1 and lines[0].endswith("\n"),
                       f": got {messages[:5]}")
            if app:
                with open(path, "rb") as f:
                    report(f"{name} logs to stderr with GHOSTTY_LOG={log}",
                           LOG_LINE.encode() in f.read())


def run_console(exe):
    """Runs in the hidden console."""
    console = Console()
    with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as directory:
        check_output(console, directory, exe)
        check_errors(console, directory, exe)
        check_redirection(console, directory, exe)
        check_children_and_logs(console, directory, exe)
        check_logs(directory, exe)
    subprocess.run(
        [sys.executable, os.path.abspath(__file__), "--detached", exe],
        creationflags=DETACHED_PROCESS, timeout=90, check=True)
    return keys.on_own_desktop(__file__, exe)


def main(exe):
    with tempfile.TemporaryDirectory() as directory:
        results = os.path.join(directory, "results")
        errors = os.path.join(directory, "errors")
        open(results, "w").close()
        hidden = subprocess.STARTUPINFO(
            dwFlags=subprocess.STARTF_USESHOWWINDOW, wShowWindow=0)
        # The console child has to keep its console handles, so its errors are
        # written to a file by itself.
        code = subprocess.run(
            [sys.executable, os.path.abspath(__file__), "--console", exe, errors],
            creationflags=subprocess.CREATE_NEW_CONSOLE, startupinfo=hidden,
            env=os.environ | {REPORT: results}, timeout=300).returncode
        with open(results, encoding="utf-8") as f:
            output = f.read()
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
        print(output, end="")
        if os.path.exists(errors):
            with open(errors, encoding="utf-8") as f:
                print(f.read(), end="")
    failed = sum(line.startswith("FAIL") for line in output.splitlines())
    if code:
        print("the checks didn't finish")
    print(f"{failed} failed" if failed else "no check failed" if code else "all passed")
    return 1 if failed or code else 0


if __name__ == "__main__":
    if sys.argv[1:2] == ["--console"]:
        try:
            sys.exit(run_console(sys.argv[2]))
        except Exception:
            with open(sys.argv[3], "w", encoding="utf-8") as f:
                traceback.print_exc(file=f)
            sys.exit(1)
    if sys.argv[1:2] == ["--ssh"]:
        sys.exit(ssh(sys.argv[2]))
    if sys.argv[1:2] == ["--detached"]:
        sys.exit(run_detached(sys.argv[2]))
    if sys.argv[1:2] == ["--run"]:
        sys.exit(check_app_console(sys.argv[2]))

    parser = argparse.ArgumentParser(description="Checks CLI output of Ghostty.")
    parser.add_argument("exe", nargs="?", default="zig-out/bin/ghostty.exe")
    sys.exit(main(os.path.abspath(parser.parse_args().exe)))
