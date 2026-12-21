# Windows에서 termios 타이머 처리 방법

- Ticket: https://github.com/yeongkyo1997/ghostty/issues/5
- 기준 commit: `9b7ad2fe6` (upstream/main에 포함된 HEAD. 이 fork의 `src/termio/Exec.zig`, `src/pty.zig`는 upstream과 diff가 없다)
- 범위: native Win32 apprt (`-Dapp-runtime=win32`) single-window MVP, ConPTY backend

## 질문

`src/termio/Exec.zig:328` 근처의 termios 타이머는 Windows에서 `@panic`한다. 이 타이머는 무엇을 하는가? ConPTY에서는 꺼 두면 되는가, 아니면 대체 구현이 필요한가? 같은 파일의 다른 Windows 분기와 Windows에서 skip되는 test가 MVP에 영향을 주는가?

## 요약

- 타이머는 200ms마다 pty의 `ICANON`/`ECHO` 플래그를 읽어 "password 입력 중"인지 추정하는 heuristic이다. 결과는 lock 모양 cursor와 apprt `secure_input` action으로만 쓰인다.
- Windows에서는 이미 두 곳(`threadEnter`, `focusGained`)에서 comptime으로 꺼져 있다. 그래서 `@panic`은 runtime에 도달할 수 없는 guard이고, win32 apprt MVP는 이 코드를 건드릴 필요가 없다.
- ConPTY host는 child의 console input mode를 공식적으로 조회할 수 없다. 우회로(`AttachConsole` + `GetConsoleMode`)는 process 전역 상태를 바꾸고, WSL/ssh 같은 주요 사용 사례에서는 아무것도 감지하지 못한다. 따라서 MVP에서는 대체 구현을 하지 않는다.

## 1. 타이머의 정체

### 1.1 무엇을 polling 하는가

- `TERMIOS_POLL_MS = 200` (`src/termio/Exec.zig:35-36`).
- `threadEnter`는 `xev.Timer`를 만든다 (`src/termio/Exec.zig:133-137`). 주석에 목적이 적혀 있다: "This is used to detect things such as when password input is being done so we can render the terminal in a different way."
- 콜백 `termiosTimer` (`src/termio/Exec.zig:317-399`)가 하는 일:
  1. `Pty{ .master = exec.read_thread_fd }.getMode()`로 mode를 읽는다 (`:349-357`). POSIX 구현은 `tcgetattr` 결과의 `c_lflag`에서 `ICANON`, `ECHO`를 꺼낸다 (`src/pty.zig:196-204`).
  2. 직전 값과 다르면 `password_input = mode.canonical and !mode.echo`로 판단한다 (`:361-366`). 코드 주석도 "This is a heuristic"이라고 쓴다.
  3. terminal flag와 다를 때만 `surface_mailbox`에 `.password_input`을 push 한다 (`:368-385`).
  4. `termios_timer_running`이 true면 200ms 뒤 다시 예약한다 (`:388-397`).
- `focusGained`는 focus를 잃으면 `termios_timer_running = false`로 타이머를 멈추고, focus를 얻으면 `termiosTimer`를 직접 불러 즉시 검사하고 재시작한다 (`src/termio/Exec.zig:232-264`). focus가 있는 surface만 polling 한다는 뜻이다.
- 이 기능은 2024-09-18 commit `4f6995d72` ("termio: poll termios for changes", Mitchell Hashimoto)에서 들어왔다.

### 1.2 결과를 누가 쓰는가

- `Surface.passwordInput` (`src/Surface.zig:1456-1482`)은 `terminal.flags.password_input` (`src/terminal/Terminal.zig:152`)을 갱신하고, apprt에 `.secure_input` action을 `.on`/`.off`로 보낸다. apprt가 실패해도 log만 남긴다.
- renderer는 `password_input`이 true면 cursor를 `.lock` 모양으로 그린다 (`src/renderer/cursor.zig:52-53`).
- apprt 쪽: `secure_input`은 "setup system APIs to not log the input" 같은 용도로 정의되어 있다 (`src/apprt/action.zig:259-261`, enum `src/apprt/action.zig:618-626`). 실제로 구현한 곳은 macOS app뿐이다 (`macos/Sources/Features/Secure Input/SecureInput.swift`). GTK apprt는 `.secure_input`을 "Unimplemented" 목록에 넣고 warn log만 남긴다 (`src/apprt/gtk/class/application.zig:821-833`).

정리하면 이 타이머가 없어도 terminal 동작(입출력, 렌더링, IME)은 바뀌지 않는다. 잃는 것은 password prompt에서 보이는 lock cursor와, platform별 "secure input" 훅 두 가지뿐이다.

## 2. Windows에서의 현재 상태

### 2.1 이미 꺼져 있다

- `threadEnter`: `if (comptime builtin.target.os.tag != .windows) { termios_timer.run(...) }` (`src/termio/Exec.zig:181-193`). 주석: "We don't support this on Windows. Fundamentally, we could support this on Windows so we're just waiting for someone to implement it."
- `focusGained`: `if (comptime builtin.target.os.tag == .windows) return;` (`src/termio/Exec.zig:242-243`). 이 guard는 2026-04-23 commit `ef7ecbd3e`에서 추가되었고 upstream/main에 들어가 있다. commit 메시지: "skip the termios focus timer on Windows since Windows has no termios; the focusGained callback was starting a timer whose callback would then do nothing."
- 콜백 안의 `@panic("termios timer not implemented on Windows")` (`src/termio/Exec.zig:325-331`)은 위 두 guard가 깨졌을 때를 잡기 위한 assertion이다. 주석: "This should never happen because we guard starting our timer on windows but we want this assertion to fire if we ever do start the timer on windows."

그러므로 Windows에서 `termiosTimer`를 부르는 경로는 없다. `xev.Timer.init()`(`:136`)과 `deinit()`(`:563-564`)만 실행되고, 타이머는 한 번도 arm 되지 않는다. win32 apprt는 `src/termio`를 고치지 않고도 이 panic을 만나지 않는다.

### 2.2 Windows pty에는 getMode가 없다

- `WindowsPty`에는 `getMode`가 없다 (`src/pty.zig:325-492`. `Error` 집합에도 `GetModeError`가 없다, `:326`). `PosixPty.getMode`(`:196-204`), `NullPty.getMode`(`:80-83`, 항상 기본값)와 대조된다.
- `Mode`의 기본값은 `canonical = true, echo = true`, 즉 "password 아님"이다 (`src/pty.zig:25-37`). 주석은 이 기본값을 "makes it easier for cross-platform code which doesn't support all of the modes to work correctly"라고 설명한다. 따라서 Windows에서 `password_input`은 늘 false인 채로 남고, 이것이 설계상 의도된 fallback이다.

## 3. ConPTY에서 대체 구현이 가능한가

### 3.1 공식 API에는 조회 수단이 없다

- `CreatePseudoConsole`의 host 쪽 채널은 hInput/hOutput 두 stream뿐이다. "The input and output streams encoded as UTF-8 contain plain text interleaved with Virtual Terminal Sequences" (https://learn.microsoft.com/en-us/windows/console/createpseudoconsole). 문서는 client의 console mode를 host에 알려 주는 API를 언급하지 않는다.
- "Creating a Pseudoconsole Session" 문서도 host와 client의 통신을 input pipe의 write end와 output pipe의 read end로만 설명한다 (https://learn.microsoft.com/en-us/windows/console/creating-a-pseudoconsole-session, "Communicating with the Pseudoconsole Session").
- POSIX의 `ICANON`/`ECHO`에 해당하는 것은 console input buffer의 `ENABLE_LINE_INPUT`(0x0002)/`ENABLE_ECHO_INPUT`(0x0004)이다. 그런데 "ENABLE_ECHO_INPUT ... can be used only if the ENABLE_LINE_INPUT mode is also enabled"이고, "The ENABLE_LINE_INPUT and ENABLE_ECHO_INPUT modes only affect processes that use ReadFile or ReadConsole" (https://learn.microsoft.com/en-us/windows/console/getconsolemode). 이 mode는 pseudoconsole 내부의 console host가 들고 있다. cooked read의 echo도 host가 VT 출력으로 만들어 보내기 때문에, Ghostty는 echo가 꺼졌다는 사실을 출력 stream만 보고 알 수 없다.

### 3.2 우회로: AttachConsole + GetConsoleMode

이론적으로는 다음 절차로 mode를 읽을 수 있다. child pid로 `AttachConsole(pid)`를 부르고, `CONIN$`을 `GENERIC_READ`로 열어 `GetConsoleMode`를 부른 뒤 `FreeConsole`로 떼어 낸다. 공식 문서에 근거한 문제는 다음과 같다.

- "A process can be attached to at most one console. If the calling process is already attached to a console, the error code returned is ERROR_ACCESS_DENIED." (https://learn.microsoft.com/en-us/windows/console/attachconsole). 이것은 process 전역 상태다. IO thread가 200ms마다 attach/detach를 반복하면 같은 process의 다른 코드(std handle, 다른 surface)와 경쟁한다. GUI 앱이 console subsystem으로 빌드됐거나 console에서 실행되면 먼저 `FreeConsole`을 해야 하는 것도 부작용이다.
- `GetConsoleMode`의 handle은 "must have the GENERIC_READ access right"이다 (getconsolemode 문서). 반드시 `CONIN$`을 열어야 한다.
- heuristic이 맞는 상황이 좁다. mode가 의미 있는 경우는 client가 `ReadFile`/`ReadConsole` cooked read를 할 때뿐이다(위 인용). WSL(`wsl.exe`)이나 ssh처럼 원격 쪽 termios가 실제 상태를 갖는 경우, Windows 쪽 console mode는 그 상태를 반영하지 않는다(원격 termios는 host가 볼 수 없다. 이것은 구조상 추론이며 측정하지는 않았다).

정리하면 우회 구현은 가능하지만 비용(process 전역 console 상태 조작, multi-surface 경쟁)이 이득(cmd.exe 같은 native cooked-read prompt에서 lock cursor)보다 크다. 다른 Windows terminal이 이 기능을 구현했다는 primary source는 찾지 못했다.

## 4. 같은 파일의 다른 Windows 분기와 skip된 test

`src/termio/Exec.zig`의 `TODO`는 `:328` 하나뿐이다 (`grep -n TODO` 결과). 나머지 Windows 분기는 TODO가 아니라 구현이다. MVP 관점에서 정리한다.

| 위치 | 내용 | MVP 영향 |
| --- | --- | --- |
| `:142`, `:1786-1834` | Windows 전용 read thread. 동기 `ReadFile` loop, quit pipe는 `PeekNamedPipe`로 확인 | 필요. 이미 구현됨 |
| `:200-227` | `threadExit`: quit pipe에 1 byte를 쓰고, Windows에서는 `CancelIoEx`로 blocking `ReadFile`을 깨움 | 필요. 이미 구현됨 (아래 open question 참고) |
| `:775`, `:854` | 기본 shell `cmd.exe`, OOM fallback `cmd.exe` | 그대로 사용 |
| `:926`, `:937` | Windows에는 slave fd가 없어 close를 건너뜀 | 해당 없음 |
| `:1035-1049`, `:1093-1096` | `Command`에 `pseudo_console`을 넘기고, read/write로 `out_pipe`/`in_pipe`를 사용 | 필요. 이미 구현됨 |
| `:1172-1175` | kill은 `TerminateProcess` | 필요. 이미 구현됨 |
| `:1985-2015` | shell 값을 `cmd.exe /C` 없이 공백 기준으로 split해서 실행 (`ef7ecbd3e`) | 동작 차이를 문서화할 대상. quoting은 지원하지 않음 |
| `:1271-1274` -> `src/pty.zig:489-491` | `getProcessInfo`가 Windows에서 항상 `null` | foreground pid, tty name 기반 기능이 비활성. 사용처는 embedded apprt(`src/apprt/embedded.zig:2152`, `:2158`)와 `Surface.getProcessInfo`(`src/Surface.zig:6738`). single-window MVP의 필수 기능은 아님 |

Windows에서 skip되는 test는 4개다:

- `execCommand: shell command, empty passwd` (`:2128-2129`), `execCommand: shell command, error passwd` (`:2154-2155`): `/bin/sh -c` wrapping을 검증하므로 Windows와는 의미가 다르다. Windows 동작은 `execCommand windows: ...` test 4개(`:2238-2319`)가 따로 검증한다.
- `execCommand: direct command, error passwd` (`:2180-2181`), `execCommand: direct command, config freed` (`:2206-2207`): `.direct` 경로는 platform과 무관한 clone이다 (`execCommand`의 `.direct` 분기). Windows에서는 `direct command is passed through unchanged`(`:2297`)가 pass-through를 검증한다. 다만 "config freed"(원본 command arena를 해제한 뒤에도 결과가 유효한지 보는 test)는 Windows용 대응 test가 없다. 이 공백은 작지만, 나중에 skip을 풀어도 되는 후보다.

termios 관련 test는 없다. 이 4개는 모두 MVP 동작에 영향을 주지 않는다.

## 5. 권장 사항

1. **MVP에서는 termios 타이머를 끈 상태로 둔다. `src/termio/Exec.zig`는 수정하지 않는다.** 이미 `:184`와 `:243`의 comptime guard로 꺼져 있다. `:328-331`의 `@panic`은 runtime에 도달할 수 없는 assertion이므로 지우거나 바꿀 이유가 없다. 이 방식은 "다른 platform 코드 변경 없음" 원칙과 upstream 형태를 함께 지킨다.
2. **win32 apprt는 `.secure_input` action을 GTK처럼 "unimplemented"로 처리한다.** 오류를 내지 말고 log만 남기거나 무시한다. 이 action은 Windows에서 실제로 오지 않지만, `toggle_secure_input` keybind 같은 다른 경로로 올 수 있으므로 switch에서 빠뜨리지 않는다.
3. **대체 구현(`AttachConsole` + `GetConsoleMode` polling)은 MVP 범위 밖으로 둔다.** 나중에 하더라도 `WindowsPty.getMode`를 추가하는 형태로 `src/pty.zig`에 넣고, upstream issue에서 설계를 먼저 합의한 뒤 진행한다.

## Open questions

- `threadExit`의 quit pipe write는 `posix.system.write(exec.read_thread_pipe, "x", 1)` (`src/termio/Exec.zig:206`)이다. `read_thread_pipe`는 `CreatePipe`가 만든 Win32 `HANDLE`이다 (`src/os/pipe.zig:12-19`). Zig 0.17 + MSVC libc에서 `posix.system.write`가 HANDLE을 올바로 받는지는 local에 zig가 없어 확인하지 못했다. write가 실패하면 `CancelIoEx` 뒤 `PeekNamedPipe`가 0을 돌려주고 read loop가 다시 `ReadFile`에서 block 될 수 있다 (`:1797-1832`). 그러면 `read_thread.join()`이 hang 할 수 있으므로, win32 apprt에서 창을 닫을 때 실제 Windows build로 검증해야 한다.
- read thread는 `OPERATION_ABORTED` 외의 `ReadFile` 오류를 `unreachable`로 처리한다 (`src/termio/Exec.zig:1801-1810`). 지금은 `WindowsPty`가 `out_pipe_pty`(write end)를 `deinit`까지 들고 있어서 `ERROR_BROKEN_PIPE`가 나기 어려워 보이지만, child 종료 경로에서 실제로 그런지는 실행으로 확인하지 않았다.
- Win32-OpenSSH나 PowerShell `Read-Host -AsSecureString`이 password prompt에서 `ENABLE_ECHO_INPUT`만 끄고 `ENABLE_LINE_INPUT`은 켜 두는지는 확인하지 않았다. 이 답에 따라 3.2 우회로의 실효성이 달라진다.
