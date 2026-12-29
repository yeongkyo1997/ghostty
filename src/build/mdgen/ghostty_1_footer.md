# FILES

_\$XDG_CONFIG_HOME/ghostty/config.ghostty_

: Location of the default configuration file.

_\$HOME/Library/Application Support/com.mitchellh.ghostty/config.ghostty_

: **On macOS**, location of the default configuration file. This location takes
precedence over the XDG environment locations.

_\$LOCALAPPDATA/ghostty/config.ghostty_

: **On Windows**, if _\$XDG_CONFIG_HOME_ is not set, _\$LOCALAPPDATA_ will be searched
for configuration files.

# ENVIRONMENT

**TERM**

: Defaults to `xterm-ghostty`. Can be configured with the `term` configuration option.

**GHOSTTY_RESOURCES_DIR**

: Where the Ghostty resources can be found.

**XDG_CONFIG_HOME**

: Default location for configuration files.

**$HOME/Library/Application Support/com.mitchellh.ghostty**

: **MACOS ONLY** default location for configuration files. This location takes
precedence over the XDG environment locations.

**LOCALAPPDATA**

: **WINDOWS ONLY:** alternate location to search for configuration files.

**GHOSTTY_LOG**

: The `GHOSTTY_LOG` environment variable can be used to control which
destinations receive logs. Ghostty currently defines three destinations:

: - `stderr` - logging to `stderr`.
: - `macos` - logging to macOS's unified log (has no effect on non-macOS platforms).
: - `windows` - logging to the Windows debugger output (has no effect on non-Windows platforms).

: Combine values with a comma to enable multiple destinations. Prefix a
destination with `no-` to disable it. Enabling and disabling destinations
can be done at the same time. Setting `GHOSTTY_LOG` to `true` will enable all
destinations. Setting `GHOSTTY_LOG` to `false` will disable all destinations.

: On Windows, `windows` is enabled by default and `no-windows` disables it. Run
DebugView or a debugger to see these logs. They show only the logs sent while
they run, so start them before Ghostty.

# CLI ACTIONS ON WINDOWS

`ghostty.exe` is a program of the Windows GUI subsystem. It writes the output of
CLI actions to the console of the shell that ran it. In cmd and batch files,
redirection and pipes work. A batch file waits for it and sees its exit code.

In PowerShell, only pipes work: use `ghostty +show-config | Out-File config`.
With `>` the file ends up empty, and a variable gets nothing.

An interactive cmd or PowerShell doesn't wait for a GUI program. The output then
mixes with the prompt, and the exit code isn't set. Ghostty doesn't get the input
of the shell either, so `+list-themes`, `+list-colors`, and `+list-keybinds`
print a plain list, long output isn't sent to a pager, and `+boo` doesn't work.
`+ssh` opens a console window of its own.
Text that isn't ASCII needs the UTF-8 code page (`chcp 65001`).

# BUGS

See GitHub issues: <https://github.com/ghostty-org/ghostty/issues>

# AUTHOR

Mitchell Hashimoto <m@mitchellh.com>
Ghostty contributors <https://github.com/ghostty-org/ghostty/graphs/contributors>

# SEE ALSO

**ghostty(5)**
