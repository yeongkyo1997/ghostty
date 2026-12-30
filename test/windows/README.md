# Windows Tests

Manual test programs for Windows-specific functionality.

## test_dll_init.c

Regression test for the DLL CRT initialization fix. Loads
ghostty-internal.dll at runtime and calls ghostty_info + ghostty_init to
verify the MSVC C runtime is properly initialized.

### Build

First build ghostty-internal.dll, then compile the test:

```
zig build -Dapp-runtime=none -Demit-exe=false
zig cc test_dll_init.c -o test_dll_init.exe -target native-native-msvc
```

### Run

From this directory:

```
copy ..\..\zig-out\lib\ghostty-internal.dll . && test_dll_init.exe
```

Expected output (after the CRT fix):

```
ghostty_info: <version string>
```

The ghostty_info call verifies the DLL loads and the CRT is initialized.
Before the fix, loading the DLL would crash with "access violation writing
0x0000000000000024".

## build_commit.py

Builds the `ghostty.exe` of another commit and prints its path, which the tests
below take as an argument. The working tree stays as it is. The top of the file
says how to run it.

## keys.py

Types AltGr and dead keys in a real Ghostty window and checks what the shell
gets. The top of the file says how to run it and what it can't check.

## close.py

Closes a real Ghostty window in every way there is, with and without the
dialog that asks first. The top of the file says how to run it and what it
can't check.

## clipboard.py

Copies and pastes in a real Ghostty window with keys, OSC 52, and OSC 5522, on
a clipboard of its own, and answers the dialogs that ask first. Also checks that
Escape still works after OSC 5522. The top of the file says how to run it and
what it can't check.

## config.py

Reloads the configuration of a real Ghostty window and answers the dialog about
its errors. The top of the file says how to run it and what it can't check.

## mouse.py

Selects, scrolls, and clicks in a real Ghostty window, and checks what a
program gets, the shape of the cursor, and that dangerous links don't open. The
top of the file says how to run it and what it can't check.

## resize.py

Changes the height, the font size, and fullscreen of a real Ghostty window, also
in the alternate screen, and checks that each line is still there once. The top
of the file says how to run it.

## dpi.py

Changes the DPI of a real Ghostty window with a made up WM_DPICHANGED, also in
fullscreen, and checks the size of the window, the grid, and how often the shell
is resized. The top of the file says how to run it and what it can't check.

## theme.py

Reloads `window-theme`, `background`, and `theme` of a real Ghostty window, and
checks whether the title bar and the theme are light or dark. The top of the
file says how to run it and what it can't check.

## cli.py

Runs CLI actions from a batch file and PowerShell in a hidden console, and
checks what the console shows, redirection, exit codes, and the logs that a
debugger gets. The top of the file says how to run it.

## ime.py

Types Hangul with the Microsoft Korean IME in a real Ghostty window. This takes
over the keyboard and the focus of the desktop for a while. The top of the file
says how to run it.
