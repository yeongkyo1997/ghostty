# Win32 클립보드가 지원할 형식과 클립보드 종류 대응

- Ticket: https://github.com/yeongkyo1997/ghostty/issues/16
- 기준 코드: `win32-port` (`08af910d6`)
- 환경: Windows 11 build 26300, Zig 0.17.0 (`C:\Users\windm\tools\zig-x86_64-windows-0.17.0`), `x86_64-windows-msvc`
- 범위: win32 apprt Surface가 구현할 `supportsClipboard`/`clipboardRequest`/`setClipboard` 의 동작. 코어와 다른 apprt는 건드리지 않는다.

## 질문

MVP의 Win32 클립보드는 `CF_UNICODETEXT` 하나로 충분한가? `apprt.Clipboard` 의 `selection`/`primary` 는 standard로 대응할지 "없음"으로 응답할지, 코어가 넘기는 `text/plain` 외 MIME(HTML 등)은 어떻게 할지, Kitty clipboard protocol(OSC 5522)은 지원할지, 붙여넣기 때 CRLF는 어떻게 할지 정한다.

## 요약 (결정)

- **텍스트 전용으로 간다. 읽기는 `CF_UNICODETEXT` 하나, 쓰기는 `CF_UNICODETEXT` 에 더해 코어가 `text/html` 을 넘기면 `HTML Format`(CF_HTML)도 쓴다.** `CF_TEXT`/`CF_OEMTEXT` 는 시스템이 `CF_UNICODETEXT` 와 서로 합성해 주므로 따로 다루지 않는다.
- **`standard` 만 시스템 클립보드에 대응한다. `selection`·`primary` 는 "없음"이다.** `supportsClipboard` 는 `.standard` 일 때만 true, 읽기 요청은 `.unsupported`, 쓰기는 조용히 무시한다. macOS(embedded)의 `primary` 처리와 같다.
- **OSC 5522는 텍스트 MIME에 한해 지원한다.** mode 5522가 켜진 프로그램에서는 일반 붙여넣기가 `.list` 요청으로 바뀌고, 프로그램이 이어서 OSC 5522로 `text/plain` 을 읽기 때문에, "지원 안 함"으로 두면 붙여넣기 자체가 깨진다.
- **줄바꿈: 읽을 때 CRLF를 LF로, 쓸 때 단독 LF를 CRLF로 바꾼다.** 그대로 넘기면 코어가 비괄호(unbracketed) 붙여넣기에서 `\r\n` 을 `\r\r` 로 보내 줄마다 Enter가 두 번 눌린다.
- 문자 변환은 손실 허용(U+FFFD 치환)으로 한다. `OpenClipboard` 는 다른 프로세스가 열고 있으면 실패하므로 짧게 재시도하고, 데이터를 복사한 뒤 곧바로 닫는다. 확인 창(TaskDialog)을 띄우는 동안 클립보드를 열어 두지 않는다.

## 1. 코어가 apprt에 요구하는 클립보드 계약

### 1.1 함수 세 개

win32 Surface가 구현할 것은 embedded·GTK와 같은 세 함수다.

| 함수 | 코어 쪽 호출 지점 | 의미 |
| --- | --- | --- |
| `supportsClipboard(Clipboard) bool` | `Surface.zig:4248` (middle-click `primary-paste`) | 코어가 직접 묻는 곳은 이 한 곳뿐이다. |
| `clipboardRequest(Clipboard, ClipboardRequest) !ClipboardReadResult` | `startClipboardRequest` (`Surface.zig:6278`) | 읽기 요청(`paste`, `osc_52_read`, `kitty_read`, `list`)과 `kitty_write`. `.started` 를 돌려주면 나중에(또는 그 자리에서) `completeClipboardRequest` 를 한 번 불러야 한다. |
| `setClipboard(Clipboard, []const ClipboardContent, confirm: bool) !void` | 복사, OSC 52 쓰기, OSC 5522 쓰기 | `confirm` 은 `clipboard-write = ask` 일 때 true. |

`ClipboardReadResult` 는 세 값이다 (`src/apprt/structs.zig:82`): `started`, `unavailable`(클립보드는 있는데 줄 내용이 없음), `unsupported`(그 클립보드 자체가 없음).

### 1.2 클립보드 종류별로 누가 쓰고 읽는가

`src/apprt/structs.zig:40` 의 `Clipboard` 는 `standard`/`selection`/`primary` 다. 코어 경로를 따라가면 실제 사용자는 다음과 같다.

| 종류 | 쓰기 | 읽기 |
| --- | --- | --- |
| `standard` | `copy_to_clipboard`, `copy_url_to_clipboard`, `copy-on-select = clipboard/both`, OSC 52 `c`, OSC 5522 | `paste_from_clipboard`, `right-click-action` paste 계열, `middle-click-action = clipboard-paste`, **OSC 52 읽기 전부**, OSC 5522 |
| `selection` | `copy-on-select = primary/both` (`Surface.zig:2517-2543`), OSC 52 `s` | `paste_from_selection`, `middle-click-action = primary-paste` |
| `primary` | OSC 52 `p`, OSC 5522 primary | OSC 5522 primary |

OSC 52 읽기는 종류와 상관없이 `standard` 를 읽는다. `Surface.zig:1107` 이 `startClipboardRequest(.standard, .{ .osc_52_read = clipboard })` 로 위치를 `.standard` 로 고정하고, 응답 글자(`c`/`s`/`p`)만 요청대로 붙인다 (`completeClipboardReadOSC52`, `Surface.zig:6459`). OSC 52 `kind` 와 `Clipboard` 의 대응은 `src/termio/stream_handler.zig:1087-1090`.

### 1.3 Windows에서의 기본값

- `copy-on-select` 의 기본값은 Linux·macOS에서만 `primary` 이고 그 밖(Windows 포함)은 `none` 이다 (`src/config/Config.zig:2569-2572`). 하위 호환 값 `true` 도 Windows에서는 `clipboard` 로 바뀐다 (`Config.zig:5210-5213`). 코어가 이미 "Windows에는 selection이 없다"는 전제로 기본값을 잡아 두었다.
- `middle-click-action` 기본값은 `primary-paste` 이고 문서에 "Does nothing on macOS"라고 적혀 있다 (`Config.zig:2586-2596`). `supportsClipboard(.selection)` 이 false면 Windows도 macOS처럼 아무 일도 하지 않는다.
- `clipboard-read` 기본값은 `ask`, `clipboard-write` 는 `allow` 다 (`Config.zig:2480-2481`). 따라서 OSC 52·5522 읽기는 기본적으로 확인 창을 거친다.

### 1.4 다른 apprt는 어떻게 하나

- GTK: 세 종류 모두 지원. `selection`·`primary` 를 둘 다 GDK primary clipboard로 보낸다 (`src/apprt/gtk/class/surface.zig:4764-4765`). 쓰기는 MIME마다 `ContentProvider` 를 만들어 모든 표현을 넣는다 (`surface.zig:4224-4264`).
- macOS(embedded): `standard` 는 `NSPasteboard.general`, `selection` 은 Ghostty 전용 이름 붙은 pasteboard, `primary` 는 nil로 "unsupported" (`macos/Sources/Helpers/Extensions/NSPasteboard+Extension.swift:31,137-150`, `src/apprt/embedded.zig:836-849`). 쓰기는 MIME을 UTType으로 바꿔 모든 표현을 넣는다.

## 2. 클립보드 종류 대응: `standard` 만, 나머지는 "없음"

### 결정

```zig
pub fn supportsClipboard(self: *const Surface, clipboard: apprt.Clipboard) bool {
    _ = self;
    return clipboard == .standard;
}
```

- `clipboardRequest(loc, …)`: `loc != .standard` 이면 `.unsupported`.
- `setClipboard(loc, …)`: `loc != .standard` 이면 아무것도 하지 않고 반환(에러 아님). macOS의 `writeClipboard` 가 pasteboard가 nil일 때 그냥 반환하는 것과 같다.

### 결과로 정해지는 동작

| 경로 | 동작 |
| --- | --- |
| `copy-on-select = none` (기본) | 변화 없음 |
| `copy-on-select = clipboard` / `true` | 시스템 클립보드에 복사 |
| `copy-on-select = primary` | 복사 안 함 (코어 주석 "The selection clipboard is set if supported, otherwise nothing is copied", `Surface.zig:2523`) |
| `copy-on-select = both` | 시스템 클립보드에만 복사 |
| middle-click `primary-paste` (기본) | 아무 일 없음 (macOS와 같음) |
| `paste_from_selection` | `.unsupported` → 바인딩이 수행되지 않은 것으로 처리 (`Surface.zig:5304-5307`) |
| OSC 52 읽기 (`c`/`s`/`p` 모두) | 시스템 클립보드를 읽어 요청한 글자로 응답 (1.2 참고) |
| OSC 52 쓰기 `s`/`p` | 버림 |
| OSC 5522 primary 읽기·쓰기 | `ENOSYS` 응답 (`Surface.zig:6541-6546`, `6580-6588`) |

### 기각한 안

- **`selection`·`primary` 를 모두 standard로 대응**: `copy-on-select = primary` 가 시스템 클립보드를 덮어쓰게 되는데, 설정 문서는 이 값을 "selecting text does not replace the contents of the system clipboard"로 설명한다 (`Config.zig:2552-2556`). 또 middle-click 기본값이 갑자기 시스템 클립보드 붙여넣기로 바뀐다.
- **`primary` 만 standard로 대응 (Windows Terminal 방식)**: Windows Terminal은 OSC 52의 `Pc` 를 보지 않고 무조건 시스템 클립보드에 쓴다 (`_GetOscSetClipboard` 가 첫 `;` 뒤만 디코드, [OutputStateMachineEngine.cpp](https://github.com/microsoft/terminal/blob/296816d52f92b1180df5502ecffc8d14a0d61a91/src/terminal/parser/OutputStateMachineEngine.cpp)). 이렇게 하면 Neovim OSC 52 provider의 `"*` 레지스터(`'p'` 를 씀, [osc52.lua](https://github.com/neovim/neovim/blob/master/runtime/lua/vim/ui/clipboard/osc52.lua))로 yank한 내용도 시스템 클립보드에 들어간다. 하지만 macOS도 시스템 클립보드가 하나뿐인데 `primary` 를 unsupported로 두었고, "별도 선택 영역"이라 믿고 쓰는 원격 프로그램이 시스템 클립보드를 덮어쓰게 된다. Windows만의 근거가 없어서 업스트림 동작을 따른다. 사용자 요구가 생기면 다시 본다(남은 질문).
- **`selection` 을 프로세스 내부 버퍼로 흉내 (macOS 전용 pasteboard처럼)**: 상태가 하나 늘고, Windows 기본값(`copy-on-select = none`)에서는 아무 효과가 없다. MVP 이후.

## 3. 형식(MIME)

### 3.1 코어가 실제로 넘기는 MIME

- 쓰기 (`setClipboard`):
  - 선택 복사 `copySelectionToClipboards` (`Surface.zig:2352`): `copy_to_clipboard` 의 형식이 `plain`/`vt` 면 `text/plain` 하나, `html` 이면 **`text/html` 하나만**, `mixed` 면 `text/plain` + `text/html`. **기본 형식이 `mixed`** 이고 (`src/input/Binding.zig` 테스트 "a=copy_to_clipboard" → `.mixed`), `copy-on-select`, `right-click-action = copy` 도 `.mixed` 를 쓴다. 즉 평소 복사에서 `text/html` 이 늘 같이 온다.
  - OSC 52 쓰기 (`clipboardWrite`, `Surface.zig:2320`): base64를 디코드한 임의 바이트를 `text/plain` 으로. **UTF-8로 유효하다는 보장이 없다.**
  - OSC 5522 쓰기: 프로그램이 보낸 MIME 그대로(`KittyWrite.contents`). 빈 commit은 `text/plain` 빈 문자열 하나로 와서 "클립보드 비우기"를 뜻한다 (`Surface.zig:6183-6192`).
  - `copy_url_to_clipboard`: `text/plain`.
- 읽기: `paste`/`osc_52_read` 는 첫 번째 텍스트 표현만 쓴다 (`clipboardTextContent`, `Surface.zig:6216`). 텍스트 MIME은 `text/plain`, `text/plain;charset=utf-8`, `UTF8_STRING`, `TEXT`, `STRING` 이다 (`src/terminal/clipboard.zig:14-24`). OSC 5522 읽기는 요청한 MIME마다 같은 이름의 표현을 찾고, 텍스트 별칭은 서로 맞춰 준다 (`completeKittyClipboardRead`, `Surface.zig:6617`).

### 3.2 Windows 쪽 사실

- `CF_UNICODETEXT`(13): "Unicode text format. Each line ends with a carriage return/linefeed (CR-LF) combination. A null character signals the end of the data." ([Standard Clipboard Formats](https://learn.microsoft.com/en-us/windows/win32/dataxchg/standard-clipboard-formats)) `CF_TEXT`, `CF_OEMTEXT` 도 같은 CR-LF 규칙이다.
- 시스템은 `CF_TEXT` ↔ `CF_UNICODETEXT` ↔ `CF_OEMTEXT` 를 서로 합성한다. "If the system provides an automatic type conversion for a particular clipboard format, there is no advantage to placing the conversion format(s) on the clipboard." ([Clipboard Formats, Synthesized Clipboard Formats](https://learn.microsoft.com/en-us/windows/win32/dataxchg/clipboard-formats#synthesized-clipboard-formats)) `CF_TEXT` → `CF_UNICODETEXT` 변환은 `CF_LOCALE` 의 코드 페이지를 쓴다.
- CF_HTML: 등록 이름은 `"HTML Format"`, 항상 UTF-8. 헤더 `Version`, `StartHTML`, `EndHTML`, `StartFragment`, `EndFragment` 의 값은 클립보드 데이터 처음부터의 **바이트** 오프셋이고, 0을 앞에 채워도 된다. 조각은 `<!--StartFragment-->` 와 `<!--EndFragment-->` 로 감싼다 ([HTML Clipboard Format](https://learn.microsoft.com/en-us/windows/win32/dataxchg/html-clipboard-format)).
- 여러 형식을 넣을 때는 정보가 많은 형식을 먼저 넣는다 ([Clipboard Formats, Multiple Clipboard Formats](https://learn.microsoft.com/en-us/windows/win32/dataxchg/clipboard-formats#multiple-clipboard-formats)).
- Windows Terminal: 복사는 `CF_UNICODETEXT` 에 `copyFormatting` 이 켜졌을 때만 `HTML Format`, `Rich Text Format` 을 더한다 (`TerminalPage.cpp` 의 `clipboard::write`). `copyFormatting` 기본값은 `false` ([Interaction settings](https://learn.microsoft.com/en-us/windows/terminal/customize-settings/interaction)). 붙여넣기는 `CF_UNICODETEXT` 를 먼저, 없으면 `CF_HDROP` 의 첫 파일 경로를 읽는다 (`clipboard::read`, [TerminalPage.cpp](https://github.com/microsoft/terminal/blob/296816d52f92b1180df5502ecffc8d14a0d61a91/src/cascadia/TerminalApp/TerminalPage.cpp)).

### 3.3 결정

| 방향 | MIME | Windows 형식 | 처리 |
| --- | --- | --- | --- |
| 쓰기 | 텍스트 MIME (첫 번째 것) | `CF_UNICODETEXT` | 손실 허용 UTF-8 → UTF-16, 단독 LF → CRLF, NUL 종료 |
| 쓰기 | `text/html` | `RegisterClipboardFormatW("HTML Format")` | CF_HTML 헤더로 감싼 UTF-8. 줄바꿈 변환 없음 |
| 쓰기 | 그 밖 | 없음 | 버리고 debug 로그 |
| 읽기 | 텍스트 MIME | `CF_UNICODETEXT` | 첫 NUL 또는 `GlobalSize` 까지, 손실 허용 UTF-16 → UTF-8, CRLF → LF |
| 읽기 | 그 밖 | 없음 | 제공하지 않음 (OSC 5522에서는 "그 표현 없음"으로 전달됨) |
| 목록 (`list`) | | | `IsClipboardFormatAvailable(CF_UNICODETEXT)` 이면 `["text/plain"]`, 아니면 빈 목록 |

- 둘 다 오면 `HTML Format` 을 먼저, `CF_UNICODETEXT` 를 나중에 넣는다(3.2 순서 규칙).
- `text/html` 만 오는 경우(`copy_to_clipboard:html`)는 `HTML Format` 만 쓴다. macOS도 HTML 표현만 넣는다.
- 모든 표현이 빈 문자열이면 `EmptyClipboard` 만 하고 형식을 넣지 않는다 (OSC 5522 빈 commit).
- 읽기에 `CF_HTML` 을 지원하지 않으므로 HTML 파서(오프셋 해석)는 필요 없다. 쓰기 쪽 CF_HTML 인코더는 헤더 길이를 고정폭(10자리 0 채움)으로 두면 한 번에 계산되는 순수 함수라 단위 테스트로 검증할 수 있다.

### 기각한 안

- **`CF_UNICODETEXT` 하나만 (HTML 버림)**: 기본 복사(`mixed`)는 문제없지만 `copy_to_clipboard:html` 바인딩이 아무것도 복사하지 않게 된다. GTK·macOS는 HTML 표현을 넣으므로 Windows만 리치 텍스트 붙여넣기(Word, Outlook)가 빠진다. 인코더는 30줄 남짓이고 실측으로 형식을 확인했다(5절). 비용 대비 넣는 편이 낫다.
- **임의 MIME을 `RegisterClipboardFormatW(mime)` 로 저장**: 형식 이름이 같으면 프로세스 간에 공유되지만, MIME 이름으로 형식을 등록해 읽는 Windows 앱은 없어서 Ghostty끼리 왕복하는 용도뿐이다. 이미지(`PNG`, `CF_DIBV5`)와 함께 MVP 이후로.
- **`CF_TEXT` 도 직접 넣기**: 시스템이 합성한다. 실측에서 `CF_UNICODETEXT` 만 넣어도 `CF_TEXT`·`CF_OEMTEXT` 를 읽을 수 있었다(5절).
- **지연 렌더링 (`SetClipboardData(fmt, NULL)` + `WM_RENDERFORMAT`)**: 텍스트에서는 이득이 없고, 종료 때 `WM_RENDERALLFORMATS` 처리가 더 생긴다.

## 4. Kitty clipboard protocol (OSC 5522)

### 왜 "지원 안 함"으로 둘 수 없나

`startClipboardRequest` 는 터미널 mode 5522(`kitty_paste_events`)가 켜져 있으면 일반 붙여넣기 요청을 `.list` 로 바꾼다 (`Surface.zig:6283-6298`). apprt가 MIME 목록을 돌려주면 코어는 프로그램에 paste 이벤트를 보내고(`completeClipboardPasteEvent`, `Surface.zig:6406`), 프로그램은 일회용 비밀번호와 함께 OSC 5522로 `text/plain` 을 읽는다. 따라서 `.list` 와 텍스트 `kitty_read` 를 지원하지 않으면 이 프로그램들에서 Ctrl+Shift+V가 아무것도 붙여넣지 못한다. 텍스트 읽기는 `paste` 와 같은 데이터 경로라 추가 비용이 거의 없다.

### 결정

- `list`: 3.3 표대로 `["text/plain"]` 또는 빈 목록을 `available` 로 넘긴다.
- `kitty_read` (`standard`): 요청 MIME 중 텍스트 MIME이 있고 `CF_UNICODETEXT` 가 있으면 `text/plain` 표현 하나를 넘긴다. 코어가 텍스트 별칭을 요청 이름으로 맞춰 준다. 넘길 것도 없고 목록 요청도 아니면 `.unavailable` (코어가 "표현 0개인 성공"으로 응답, `Surface.zig:6531-6539`).
- `kitty_write` (`standard`): 표현 중 텍스트 MIME이나 `text/html` 이 하나라도 있으면(또는 빈 commit이면) 받아들여 3.3대로 쓴다. 그 밖의 MIME만 있는 쓰기는 `clipboardRequest` 에서 `.unsupported` 를 돌려 `ENOSYS` 로 응답하게 한다. embedded도 지원하지 않는 위치를 같은 지점에서 거른다 (`embedded.zig:865-870`).
- `primary` 위치: 2절대로 `.unsupported` → `ENOSYS`.
- 확인과 세션 grant(`remember`)는 코어가 처리한다. apprt는 `completeClipboardRequest` 가 `error.UnauthorizedPaste` 를 내면 확인 창을 띄우고 결과를 `confirmed`/`remember` 로 다시 넘긴다. "기억하기" 선택지는 `kitty.pw.len > 0` 일 때만 보인다 (GTK `showClipboardConfirmation` 의 `can-remember`, `gtk/class/surface.zig:4785-4795`).

## 5. 줄바꿈과 문자 변환

### 5.1 붙여넣기의 CRLF

- 다른 앱이 넣는 텍스트는 CRLF다. PowerShell `Set-Clipboard -Value @('a','b','한글')` 뒤 `CF_UNICODETEXT` 를 읽으면 CR 2, LF 2, CRLF 2였다(실측).
- 코어의 붙여넣기 인코더는 비괄호 모드에서 LF를 CR로 바꾸고, `\r\n` 은 `\r\r` 이 된다. "For `\r\n` this will result in `\r\r` which does match xterm." (`src/input/paste.zig:109-114`, 테스트 "encode unbracketed windows-stye newline"). 그대로 넘기면 줄마다 Enter가 한 번 더 들어간다. cmd에서는 빈 프롬프트가 한 줄씩 생기는 정도지만, Python REPL처럼 빈 줄이 블록을 끝내는 프로그램에서는 여러 줄 붙여넣기가 깨진다.
- Windows Terminal은 붙여넣을 때 `\r\n` 과 단독 `\n` 을 모두 `\r` 하나로 바꾼다 (`Utils::FilterStringForPaste` 의 `CarriageReturnNewline`, [utils.cpp](https://github.com/microsoft/terminal/blob/296816d52f92b1180df5502ecffc8d14a0d61a91/src/types/utils.cpp), 호출은 `ControlCore::WriteInputString`).
- **결정: apprt가 읽은 텍스트의 `\r\n` 을 `\n` 으로 바꿔 코어에 넘긴다.** 단독 `\r` 은 그대로 둔다. 그러면 비괄호 모드에서 줄마다 CR 하나가 가서 Windows Terminal과 같아지고, 괄호(bracketed) 모드에서는 Linux·macOS의 Ghostty와 같이 LF가 간다. 코어는 수정하지 않는다.
- unsafe paste 판정(`isSafe`: `\r` 또는 `\n` 이 있으면 unsafe, `paste.zig:180`)은 바꾼 뒤에도 같다. 확인 창에 보여 줄 텍스트도 바꾼 텍스트다. OSC 52·OSC 5522 읽기에도 같은 정규화를 적용해, 쓸 때의 LF → CRLF와 짝을 맞춘다 (OSC 52로 `a\nb` 를 쓰고 읽으면 `a\nb` 가 돌아온다).

### 5.2 복사의 LF

코어가 만드는 텍스트는 LF다. `CF_UNICODETEXT` 규칙(CR-LF)에 맞춰 단독 LF만 CRLF로 바꾼다. 이미 CRLF인 곳은 건드리지 않는다. 실측: `"한글 a\nb\r\nc"` 를 쓰면 클립보드에는 CRLF 2개, 겹친 CR 없음. `HTML Format` 은 바꾸지 않는다(문법이 `\r`, `\n`, `\r\n` 을 모두 허용).

### 5.3 손실 허용 변환

- OSC 52 쓰기 데이터는 base64를 푼 임의 바이트다. `std.unicode.utf8ToUtf16LeAllocZ` 는 잘못된 UTF-8에 `error.InvalidUtf8` 을 낸다(실측). 다른 앱이 넣은 UTF-16에는 짝 없는 surrogate가 있을 수 있고 `utf16LeToUtf8Alloc` 은 `error.ExpectedSecondSurrogateHalf` 를 낸다(실측).
- Zig 0.17 표준 라이브러리에 손실 허용 포매터가 있다. `std.unicode.fmtUtf8` (잘못된 바이트를 U+FFFD로, `lib/std/unicode.zig:924-930`)과 `std.unicode.fmtUtf16Le` (짝 없는 surrogate를 U+FFFD로, `unicode.zig:1520-1521`). `std.fmt.allocPrint(alloc, "{f}", .{std.unicode.fmtUtf8(s)})` 로 먼저 정리한 뒤 `utf8ToUtf16LeAllocZ` 로 바꾸면 실패하지 않는다. 실측: `"ok\xffbad"` → 6 units, `{'a', 0xD800, 'b'}` → `61 ef bf bd 62`.

## 6. Win32 API 사용 규칙

- **열기와 소유자**: `OpenClipboard(hwnd)` 에 창 HWND를 넘긴다. 문서상 NULL로 열고 `EmptyClipboard` 를 부르면 소유자가 NULL이 되어 `SetClipboardData` 가 실패한다 ([OpenClipboard](https://learn.microsoft.com/en-us/windows/win32/api/winuser/nf-winuser-openclipboard)). 이 PC(build 26300)에서는 NULL로도 성공했지만 문서를 따른다. 읽기만 할 때도 같은 HWND로 연다.
- **경합**: "OpenClipboard fails if another window has the clipboard open." 실측: 다른 스레드가 300 ms 동안 열고 있으면 `GetLastError() = 5` (`ERROR_ACCESS_DENIED`)로 실패하고 306 ms 뒤에 열렸다. Windows Terminal은 10 ms부터 두 배씩 늘리며 최대 10초 재시도한다 (`clipboard::open`). Ghostty는 UI 스레드에서 부르므로 오래 막으면 안 된다. **10 ms부터 두 배씩 4번(총 150 ms) 재시도하고, 그래도 실패하면 `log.warn` 후 읽기는 `.unavailable`, 쓰기는 error를 돌려준다** (코어는 `setClipboard` 오류를 로그만 남긴다, `Surface.zig:2460-2468`).
- **짧게 열기**: 열고, 필요한 데이터를 자기 버퍼로 복사하고, 바로 `CloseClipboard`. 그다음에 `completeClipboardRequest` 를 부른다. 확인 창을 띄우는 동안 클립보드를 쥐고 있으면 다른 앱 전체의 복사·붙여넣기가 막힌다. `GetClipboardData` 핸들은 `CloseClipboard` 뒤에 무효가 될 수 있다(Windows Terminal 주석).
- **메모리**: `GlobalAlloc(GMEM_MOVEABLE)` 로 만들고 `GlobalLock` → 복사 → `GlobalUnlock` → `SetClipboardData`. 성공하면 시스템이 소유하므로 해제하지 않는다. 실패하면 직접 `GlobalFree` ([SetClipboardData](https://learn.microsoft.com/en-us/windows/win32/api/winuser/nf-winuser-setclipboarddata)).
- **스레드**: 코어는 `clipboardRequest`/`setClipboard` 를 앱(UI) 스레드에서 부른다. win32 apprt도 창을 만든 UI 스레드 하나에서만 클립보드를 다루므로 Windows Terminal의 SRW 락 같은 프로세스 내부 잠금은 필요 없다.
- **동기 완료**: Win32 읽기는 동기라서 `clipboardRequest` 안에서 바로 `completeClipboardRequest` 를 부르고 `.started` 를 돌려준다. macOS도 `readClipboard` 콜백 안에서 바로 완료하고 `STARTED` 를 돌려준다 (`Ghostty.App.swift:298-345`). 확인이 필요해서 완료가 `error.UnsafePaste`/`error.UnauthorizedPaste` 를 내면 요청을 확인 창 흐름에 넘기고, 승인하면 `confirmed = true` 로 다시 완료하고 거절하면 `denyClipboardRequest` 를 부른다(OSC 52 읽기는 빈 응답, OSC 5522는 `EPERM`).
- **`setClipboard(confirm = true)`** (`clipboard-write = ask` 일 때의 OSC 52 쓰기): apprt가 확인 창을 띄우고 승인하면 쓴다. macOS·GTK와 같다. 기본값이 `allow` 라 평소에는 오지 않는다.
- **비용**: 4 MiB 텍스트 쓰기(변환 포함) 45 ms, 읽기 4.9 ms(실측, ReleaseSafe). UI 스레드에서 해도 된다.

## 7. 실측

프로브는 `x86_64-windows-msvc`, `-O ReleaseSafe` 로 빌드해 Windows 11 build 26300에서 실행했다. 메시지 전용 창(`HWND_MESSAGE`, 클래스 `STATIC`)을 클립보드 소유자로 썼다. 실행 전 클립보드에는 텍스트가 없었고, 끝난 뒤 비웠다.

| 항목 | 결과 |
| --- | --- |
| PowerShell `Set-Clipboard -Value @('a','b','한글')` 후 읽기 | 형식 `DataObject`, 13, `Ole Private Data`, 16, 1, 7. UTF-16 `61 00 0d 00 0a 00 62 00 0d 00 0a 00 5c d5 00 ae`, CRLF 2. 합성된 `CF_TEXT` 는 `61 0d 0a 62 0d 0a c7 d1 b1 db 00` (CP949) |
| `CF_UNICODETEXT` 만 쓰기 (`"한글 a\nb\r\nc"`, LF → CRLF 적용) | 열거 순서 13, 16, 1, 7. `CF_TEXT`·`CF_OEMTEXT` 사용 가능, CRLF 2 |
| `HTML Format` + `CF_UNICODETEXT` 쓰기 | 형식 id 49317. .NET `Clipboard.GetText(TextDataFormat.Html)` 이 헤더와 조각을 그대로 읽음 (`StartHTML:0000000105`, `StartFragment:0000000139` 등) |
| `OpenClipboard` 경합 (다른 스레드가 300 ms 보유) | 첫 실패 `GetLastError() = 5`, 10 ms 간격 재시도 20번 실패, 306 ms 뒤 성공 |
| `OpenClipboard(NULL)` + `EmptyClipboard` + `SetClipboardData` | 성공 (문서와 다름. 문서를 따라 HWND를 넘긴다) |
| 4 MiB 쓰기·읽기 | 쓰기 45.0 ms(변환 포함), 읽기 4.9 ms |
| 잘못된 UTF-8 / 짝 없는 surrogate (엄격 변환) | `InvalidUtf8` / `ExpectedSecondSurrogateHalf` |
| `fmtUtf8` / `fmtUtf16Le` (손실 허용) | 성공, U+FFFD로 치환 |
| `Set-Clipboard -Path <파일>` (파일 복사) | 형식 `DataObject`, 15(`CF_HDROP`), `FileNameW`, `FileName`, `Ole Private Data`. `CF_UNICODETEXT` 없음 |

마지막 줄 때문에 Explorer에서 복사한 파일을 붙여넣으면 MVP에서는 아무것도 붙여넣어지지 않는다(남은 질문).

## 8. 남은 질문

- **파일 붙여넣기 (`CF_HDROP`)**: Windows Terminal은 첫 파일 경로만 붙여넣고, macOS Ghostty는 모든 경로를 셸 이스케이프해 공백으로 잇는다. 인용 규칙이 cmd와 PowerShell에서 달라서 MVP에서 정하지 않는다.
- **클립보드 기록 제외**: 원격 프로그램이 OSC 52·5522로 쓴 내용(비밀번호 등)도 Win+V 기록과 클라우드 클립보드에 남는다. `ExcludeClipboardContentFromMonitorProcessing`, `CanIncludeInClipboardHistory`, `CanUploadToCloudClipboard` 형식으로 막을 수 있다 ([Clipboard Formats, Cloud Clipboard and Clipboard History Formats](https://learn.microsoft.com/en-us/windows/win32/dataxchg/clipboard-formats#cloud-clipboard-and-clipboard-history-formats)). 어떤 쓰기를 제외할지는 정책 문제라 MVP 밖.
- **`primary` 를 시스템 클립보드로 대응할지**: Neovim `"*` 레지스터 OSC 52 yank가 버려지는 문제. 사용자 요구가 생기면 Windows Terminal 방식(2절)을 다시 본다.
- **확인 창의 미리보기**: 큰 붙여넣기를 TaskDialog에 얼마나 보여 줄지(잘라서 보여 주기)는 TaskDialog 확인 창 설계에서 정한다.

## 부록: 프로브 소스

```zig
const std = @import("std");

const HWND = ?*anyopaque;
const HANDLE = ?*anyopaque;
const BOOL = i32;

extern "user32" fn OpenClipboard(h: HWND) callconv(.winapi) BOOL;
extern "user32" fn CloseClipboard() callconv(.winapi) BOOL;
extern "user32" fn EmptyClipboard() callconv(.winapi) BOOL;
extern "user32" fn SetClipboardData(fmt: u32, mem: HANDLE) callconv(.winapi) HANDLE;
extern "user32" fn GetClipboardData(fmt: u32) callconv(.winapi) HANDLE;
extern "user32" fn IsClipboardFormatAvailable(fmt: u32) callconv(.winapi) BOOL;
extern "user32" fn EnumClipboardFormats(fmt: u32) callconv(.winapi) u32;
extern "user32" fn GetClipboardFormatNameW(fmt: u32, buf: [*]u16, n: i32) callconv(.winapi) i32;
extern "user32" fn RegisterClipboardFormatW(name: [*:0]const u16) callconv(.winapi) u32;
extern "user32" fn GetClipboardSequenceNumber() callconv(.winapi) u32;
extern "user32" fn CreateWindowExW(ex: u32, cls: [*:0]const u16, name: ?[*:0]const u16, style: u32, x: i32, y: i32, w: i32, h: i32, parent: HWND, menu: ?*anyopaque, inst: ?*anyopaque, param: ?*anyopaque) callconv(.winapi) HWND;
extern "kernel32" fn GlobalAlloc(flags: u32, n: usize) callconv(.winapi) HANDLE;
extern "kernel32" fn GlobalLock(h: HANDLE) callconv(.winapi) ?[*]u8;
extern "kernel32" fn GlobalUnlock(h: HANDLE) callconv(.winapi) BOOL;
extern "kernel32" fn GlobalSize(h: HANDLE) callconv(.winapi) usize;
extern "kernel32" fn GlobalFree(h: HANDLE) callconv(.winapi) HANDLE;
extern "kernel32" fn GetLastError() callconv(.winapi) u32;
extern "kernel32" fn Sleep(ms: u32) callconv(.winapi) void;
extern "kernel32" fn QueryPerformanceCounter(c: *i64) callconv(.winapi) BOOL;
extern "kernel32" fn QueryPerformanceFrequency(c: *i64) callconv(.winapi) BOOL;

const CF_TEXT = 1;
const CF_OEMTEXT = 7;
const CF_UNICODETEXT = 13;
const CF_LOCALE = 16;
const GMEM_MOVEABLE = 0x0002;
const HWND_MESSAGE: HWND = @ptrFromInt(@as(usize, @bitCast(@as(isize, -3))));

const alloc = std.heap.page_allocator;
const p = std.debug.print;

fn msgWindow() HWND {
    const cls = std.unicode.utf8ToUtf16LeStringLiteral("STATIC");
    return CreateWindowExW(0, cls, null, 0, 0, 0, 0, 0, HWND_MESSAGE, null, null, null);
}

fn now() f64 {
    var c: i64 = 0;
    var f: i64 = 0;
    _ = QueryPerformanceCounter(&c);
    _ = QueryPerformanceFrequency(&f);
    return @as(f64, @floatFromInt(c)) * 1000.0 / @as(f64, @floatFromInt(f));
}

/// LF -> CRLF (lone LF only), UTF-8 -> UTF-16, NUL-terminated.
fn toClipboardUtf16(text: []const u8) ![:0]u16 {
    var crlf: std.ArrayList(u8) = .empty;
    defer crlf.deinit(alloc);
    for (text, 0..) |ch, i| {
        if (ch == '\n' and (i == 0 or text[i - 1] != '\r')) try crlf.append(alloc, '\r');
        try crlf.append(alloc, ch);
    }
    return std.unicode.utf8ToUtf16LeAllocZ(alloc, crlf.items);
}

fn setGlobal(fmt: u32, bytes: []const u8) !void {
    const h = GlobalAlloc(GMEM_MOVEABLE, bytes.len) orelse return error.GlobalAlloc;
    const ptr = GlobalLock(h) orelse return error.GlobalLock;
    @memcpy(ptr[0..bytes.len], bytes);
    _ = GlobalUnlock(h);
    if (SetClipboardData(fmt, h) == null) {
        const e = GetLastError();
        _ = GlobalFree(h);
        p("SetClipboardData fmt={d} failed err={d}\n", .{ fmt, e });
        return error.SetClipboardData;
    }
}

fn open(h: HWND) !void {
    if (OpenClipboard(h) == 0) {
        p("OpenClipboard failed err={d}\n", .{GetLastError()});
        return error.OpenClipboard;
    }
}

fn writeText(h: HWND, text: []const u8) !void {
    const w = try toClipboardUtf16(text);
    defer alloc.free(w);
    try open(h);
    defer _ = CloseClipboard();
    if (EmptyClipboard() == 0) return error.EmptyClipboard;
    try setGlobal(CF_UNICODETEXT, std.mem.sliceAsBytes(w[0 .. w.len + 1]));
}

fn dumpFormats() !void {
    try open(null);
    defer _ = CloseClipboard();
    var f: u32 = 0;
    p("formats:", .{});
    while (true) {
        f = EnumClipboardFormats(f);
        if (f == 0) break;
        var buf: [128]u16 = undefined;
        const n = GetClipboardFormatNameW(f, &buf, buf.len);
        if (n > 0) {
            const name = try std.unicode.utf16LeToUtf8Alloc(alloc, buf[0..@intCast(n)]);
            p(" {d}({s})", .{ f, name });
        } else p(" {d}", .{f});
    }
    p("\n", .{});
}

fn readRaw(fmt: u32) !?[]u8 {
    const h = GetClipboardData(fmt) orelse return null;
    const ptr = GlobalLock(h) orelse return null;
    defer _ = GlobalUnlock(h);
    const n = GlobalSize(h);
    return try alloc.dupe(u8, ptr[0..n]);
}

fn hex(bytes: []const u8, max: usize) void {
    for (bytes[0..@min(bytes.len, max)]) |b| p("{x:0>2} ", .{b});
    p("\n", .{});
}

/// Read CF_UNICODETEXT, show UTF-16 units, CRLF count, and normalized UTF-8.
fn readText() !void {
    try open(null);
    defer _ = CloseClipboard();
    p("avail unicode={d} text={d} oem={d}\n", .{ IsClipboardFormatAvailable(CF_UNICODETEXT), IsClipboardFormatAvailable(CF_TEXT), IsClipboardFormatAvailable(CF_OEMTEXT) });
    const raw = (try readRaw(CF_UNICODETEXT)) orelse {
        p("no CF_UNICODETEXT\n", .{});
        return;
    };
    const units = std.mem.bytesAsSlice(u16, raw[0 .. raw.len / 2 * 2]);
    const nul = std.mem.indexOfScalar(u16, @alignCast(units), 0) orelse units.len;
    p("GlobalSize={d} bytes, units-before-NUL={d}\n", .{ raw.len, nul });
    p("utf16 bytes: ", .{});
    hex(raw[0 .. nul * 2], 64);
    var cr: usize = 0;
    var crlf: usize = 0;
    var lf: usize = 0;
    for (units[0..nul], 0..) |u, i| {
        if (u == '\r') cr += 1;
        if (u == '\n') {
            lf += 1;
            if (i > 0 and units[i - 1] == '\r') crlf += 1;
        }
    }
    p("CR={d} LF={d} CRLF={d}\n", .{ cr, lf, crlf });
    if (try readRaw(CF_TEXT)) |t| {
        p("CF_TEXT (synth) bytes: ", .{});
        hex(t, 48);
    }
}

fn htmlWrite(h: HWND) !void {
    const frag = "<span style=\"color:#ff0000\">red</span> plain";
    const pre = "<html><body>\r\n<!--StartFragment-->";
    const post = "<!--EndFragment-->\r\n</body></html>";
    const hdr_fmt = "Version:0.9\r\nStartHTML:{d:0>10}\r\nEndHTML:{d:0>10}\r\nStartFragment:{d:0>10}\r\nEndFragment:{d:0>10}\r\n";
    const hdr_len = (try std.fmt.allocPrint(alloc, hdr_fmt, .{ 0, 0, 0, 0 })).len;
    const start_html = hdr_len;
    const start_frag = start_html + pre.len;
    const end_frag = start_frag + frag.len;
    const end_html = end_frag + post.len;
    const hdr = try std.fmt.allocPrint(alloc, hdr_fmt, .{ start_html, end_html, start_frag, end_frag });
    const all = try std.mem.concat(alloc, u8, &.{ hdr, pre, frag, post, "\x00" });
    const fmt = RegisterClipboardFormatW(std.unicode.utf8ToUtf16LeStringLiteral("HTML Format"));
    p("HTML Format id={d}\n", .{fmt});
    const w = try toClipboardUtf16("red plain");
    try open(h);
    defer _ = CloseClipboard();
    _ = EmptyClipboard();
    try setGlobal(fmt, all);
    try setGlobal(CF_UNICODETEXT, std.mem.sliceAsBytes(w[0 .. w.len + 1]));
}

var hold_ms: u32 = 300;
fn holder(h: HWND) void {
    if (OpenClipboard(h) == 0) {
        p("holder open failed {d}\n", .{GetLastError()});
        return;
    }
    Sleep(hold_ms);
    _ = CloseClipboard();
}

fn contend() !void {
    const a = msgWindow();
    const b = msgWindow();
    const t = try std.Thread.spawn(.{}, holder, .{a});
    Sleep(20);
    const t0 = now();
    var tries: usize = 0;
    var first_err: u32 = 0;
    while (OpenClipboard(b) == 0) : (tries += 1) {
        if (tries == 0) first_err = GetLastError();
        Sleep(10);
    }
    const dt = now() - t0;
    _ = CloseClipboard();
    t.join();
    p("contend: first_err={d} failed_tries={d} waited_ms={d:.1}\n", .{ first_err, tries, dt });
}

fn nullOwner() !void {
    try open(null);
    defer _ = CloseClipboard();
    _ = EmptyClipboard();
    const w = try toClipboardUtf16("null-owner");
    setGlobal(CF_UNICODETEXT, std.mem.sliceAsBytes(w[0 .. w.len + 1])) catch {
        p("null owner: SetClipboardData failed (as documented)\n", .{});
        return;
    };
    p("null owner: SetClipboardData SUCCEEDED\n", .{});
}

fn big(h: HWND) !void {
    const n: usize = 4 * 1024 * 1024;
    const buf = try alloc.alloc(u8, n);
    for (buf, 0..) |*c, i| c.* = if (i % 80 == 79) '\n' else 'a' + @as(u8, @intCast(i % 26));
    const t0 = now();
    try writeText(h, buf);
    const t1 = now();
    try open(null);
    const raw = (try readRaw(CF_UNICODETEXT)).?;
    _ = CloseClipboard();
    const t2 = now();
    p("big: {d} MiB UTF-8 write {d:.1} ms (incl. convert), read {d:.1} ms ({d} bytes)\n", .{ n / 1024 / 1024, t1 - t0, t2 - t1, raw.len });
}

fn invalidUtf8() void {
    if (std.unicode.utf8ToUtf16LeAllocZ(alloc, "ok\xffbad")) |_| {
        p("invalid utf8: converted?!\n", .{});
    } else |e| p("invalid utf8: {s}\n", .{@errorName(e)});
    const lone = [_]u16{ 'a', 0xD800, 'b' };
    if (std.unicode.utf16LeToUtf8Alloc(alloc, &lone)) |_| {
        p("lone surrogate: converted?!\n", .{});
    } else |e| p("lone surrogate: {s}\n", .{@errorName(e)});
}

fn save(path: []const u8) !void {
    _ = path;
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const cmd = args[1];
    const h = msgWindow();
    if (std.mem.eql(u8, cmd, "read")) try readText()
    else if (std.mem.eql(u8, cmd, "formats")) try dumpFormats()
    else if (std.mem.eql(u8, cmd, "write")) try writeText(h, "한글 a\nb\r\nc")
    else if (std.mem.eql(u8, cmd, "html")) try htmlWrite(h)
    else if (std.mem.eql(u8, cmd, "contend")) try contend()
    else if (std.mem.eql(u8, cmd, "nullowner")) try nullOwner()
    else if (std.mem.eql(u8, cmd, "big")) try big(h)
    else if (std.mem.eql(u8, cmd, "utf")) invalidUtf8()
    else if (std.mem.eql(u8, cmd, "seq")) p("seq={d}\n", .{GetClipboardSequenceNumber()});
}
```
