# Ghostty (yeongkyo1997 fork)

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
