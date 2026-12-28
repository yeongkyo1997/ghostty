# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

This is the yeongkyo1997 fork of Ghostty, which adds a native Windows app. Work branches off `win32-port`, the default branch, and PRs go back to it. `main` only follows upstream.

## Commands

On Windows, add `-Dapp-runtime=win32` to `zig build` and `zig build test`. The default there builds only libghostty. `docs/agents/windows.md` has the tests that drive a real window.

- Build: `zig build`. Run: `zig build run`.
- Test: `zig build test -Dtest-filter=<part of the test name>`. The full suite is slow.
- Test the terminal core alone: `zig build test-lib-vt -Dtest-filter=<filter>`. Prefer this for changes in `src/terminal`.
- Format: `zig fmt --check --exclude zig-pkg .`, `prettier --write .` for docs and resources, `swiftlint lint --strict --fix` for Swift.

Some directories have an `AGENTS.md` of their own, such as `src/terminal/c` and `macos`. Read it before changing files there.

## Architecture

One Zig core in `src/` is shared by every app. What differs per platform is chosen at compile time.

- **App runtime (apprt)**: windows, input events, clipboard, dialogs. `src/apprt/gtk` and `src/apprt/win32` are apps of their own. `src/apprt/embedded.zig` is the C API that the Swift app in `macos/` uses. The core asks for things through `performAction` with the actions in `src/apprt/action.zig`, so a new action needs a decision in each apprt.
- **`src/App.zig` and `src/Surface.zig`**: the core app and one terminal in it. A surface owns its pty, its renderer, and their threads. It turns input events into bytes for the pty and decides policy, such as when to confirm a paste.
- **`src/termio`**: runs the shell and reads its output on threads of its own. `stream_handler.zig` applies the output to the terminal.
- **`src/terminal`**: the terminal emulator, with no knowledge of apps. It also ships as libghostty-vt (`src/lib_vt.zig`, `include/ghostty/vt`), so changes here reach users outside of this app.
- **`src/renderer`**: draws from the terminal on its own thread, with Metal or OpenGL behind `generic.zig`.

The threads share the terminal under `renderer_state.mutex` of the surface. Everything else goes through mailboxes: other threads send to the app thread and wake it up, and it handles the messages in `App.tick`.

## Agent skills

### Issue tracker

GitHub Issues on the fork `yeongkyo1997/ghostty`, never upstream `ghostty-org/ghostty`. See `docs/agents/issue-tracker.md`.

### Windows

Win32 apprt pitfalls, build and test commands, and known failures: `docs/agents/windows.md`. Read before changing `src/apprt/win32`, and before the first build or test on Windows.

### Input stack

Before changing key, dead key, or IME handling, read "Input Stack Testing" in `HACKING.md` for the behavior to keep.

### Reviews

Rules for reviewing a diff: `CODING_STANDARDS.md`.

### Triage labels

Default five-role vocabulary (`needs-triage`, `needs-info`, `ready-for-agent`, `ready-for-human`, `wontfix`). See `docs/agents/triage-labels.md`.

### Domain docs

Single-context: `GLOSSARY.md` and `docs/adr/` at the repo root. See `docs/agents/domain.md`.
