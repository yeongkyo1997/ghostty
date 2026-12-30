# Building and Testing on Windows

The win32 app runtime isn't the default on Windows, so every command needs
`-Dapp-runtime=win32`.

| Command | Time | Use |
| --- | --- | --- |
| `zig build test -Dapp-runtime=win32 -Dtest-filter=apprt.win32 --summary failures` | 1 min | While working. The filter matches test names, which start with the path of the file |
| `zig build -Dapp-runtime=win32` | 1 min | Compiles `Surface.zig` and `App.zig` too, which the unit tests may not. Writes `zig-out/bin/ghostty.exe` |
| `python test/windows/build_commit.py <commit>` | 4 min | To run the window tests against another commit. Prints the path of its `ghostty.exe`, which they take as an argument. The working tree stays as it is, and a commit that was built before takes a second |
| `python test/windows/keys.py` | 10 s | After building, for any change to keyboard input |
| `python test/windows/close.py` | 20 s | After building, for any change to closing the window or to dialogs |
| `python test/windows/clipboard.py` | 1 min | After building, for any change to the clipboard or its dialogs. Leaves the clipboard of the user alone. Fails with "access denied" while the screen is locked |
| `python test/windows/config.py` | 30 s | After building, for any change to reloading the configuration or to dialogs |
| `python test/windows/mouse.py` | 1 min | After building, for any change to the mouse or to opening links. Has the limits of `clipboard.py`, so don't run both at a time |
| `python test/windows/resize.py` | 1 min | After building, for any change to the size of the window or the terminal |
| `python test/windows/dpi.py` | 15 s | After building, for any change to the DPI or the content scale. Leaves the display settings alone |
| `python test/windows/theme.py` | 40 s | After building, for any change to the color scheme, the title bar, or reloading the configuration. Leaves the settings of Windows alone |
| `python test/windows/cli.py` | 15 s | After building, for any change to CLI actions, logging, or how the app starts |
| `python test/windows/ime.py` | 15 s | After building, for any change to input methods. Types on the user's desktop, so ask the user first |
| `zig build test -Dapp-runtime=win32 --summary failures > <file> 2>&1` | over 10 min | Once at the end, in the background. The output is over 1 MB, so search the file for `^error: '` |
| `zig fmt --check --exclude zig-pkg .` | seconds | Before committing. CI checks it |

Without the privilege to create symlinks (Developer Mode turns it on), the full
suite always fails these two tests:

- `lib.tinyio.windows.test.windows: realPath resolves through symlinks`
- `lib.tinyio.test.test.deleteFile edge cases`

## Console

`ghostty.exe` is a GUI program and starts without a console, so CLI actions
attach to the console of the parent. `AttachConsole` replaces all three std
handles with console handles, including the ones that the parent redirected to a
file or a pipe. `attachParentConsole` in `src/os/windows.zig` saves them before
and puts them back.

stdin stays invalid when the parent gave none, so check it too before reading
keys or starting a pager, as `interactive` in `src/cli/tui.zig` does. `+ssh`
doesn't attach, so that Windows opens a console window for the ssh that it runs.

std keeps the stderr handle of the first log, so `global.init` attaches before
it logs anything.

## Callbacks from the core

The core can hold the renderer lock while it calls the apprt. A Win32 call that
dispatches messages then re-enters `wndProc`, which deadlocks once it calls the
core. Post a message to the window and make the call from there, or make it on a
thread without a window. `Dialog.zig` does the first, `clipboard.zig` and
`link.zig` the second.

## Resizing

ConPTY has no scrollback, and draws its screen again after a resize. In the
alternate screen of mode 1049, it resizes its main screen only when the program
leaves. It passes modes 47 and 1047 through and resizes at once. The flags
`resize_pull_scrollback` and `resize_defer_primary` of the terminal follow
this, and `resize.py` checks all three modes.

## Keyboard input

A key reaches the shell through the legacy or the Kitty encoding. The app never
picks the win32 encoding, even if win32-input-mode is on (#56). Tests in
`key.zig` check the bytes of all three, so they pass regardless.

Once ConPTY got one win32-input-mode key, it holds back input that ends within
an escape sequence, such as the ESC of the Escape key, until more comes.
`Exec.zig` sends such keys as win32-input-mode keys from then on.

Input methods ignore keys from `PostMessage`, and with that everything on a
hidden desktop. Only `SendInput` to the window in front reaches them.

`ToUnicodeEx` combines a pending dead key with the key it is asked about, even
with the flag that keeps the keyboard state.

## Clipboard

The clipboard belongs to the window station and not to the desktop, so a hidden
desktop shares it with the user. `clipboard.py` runs in a window station of its
own. Runs at the same time would share that one, so run it once at a time.

While the screen is locked, `OpenClipboard` fails with "access denied" in every
window station.

ConPTY drops every OSC that the terminal writes to it. `Exec.zig` gets the
replies to OSC 5522 through as win32-input-mode keys, but only if the console
host asked for them with mode 9001. Older hosts would type them as text, so
programs get no reply there, and a paste stays text even if they set mode 5522.
ConPTY also drops the request to read with OSC 52 (`?`), so that can't work.
