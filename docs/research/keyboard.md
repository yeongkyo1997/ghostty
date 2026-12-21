# Win32 키보드 메시지를 `input.KeyEvent`로 바꾸는 방식

관련 이슈: [#4 키보드 입력을 KeyEvent로 바꾸는 방식](https://github.com/yeongkyo1997/ghostty/issues/4)

이 문서의 저장소 인용(`파일:줄`)은 커밋 `9b7ad2fe6` 기준이다. 외부 저장소는 조사 시점의 HEAD 커밋에 고정한 링크를 쓴다.

## 질문

Win32 메시지(`WM_KEYDOWN`/`WM_SYSKEYDOWN`/`WM_CHAR`/`WM_DEADCHAR`)를 코어의 `input.KeyEvent`로 어떻게 바꿔야 하는가? 다룰 범위는 physical key(scan code), `utf8`, `unshifted_codepoint`, `consumed_mods`, dead key, AltGr(Ctrl+Alt), IME 조합 중의 키 처리다.

## 요약

- 한 번의 키 입력은 Win32에서 메시지 여러 개로 온다. `WM_KEYDOWN` 하나 뒤에 `TranslateMessage`가 넣은 `WM_CHAR`가 0개 이상 따라온다. `WM_KEYDOWN`을 처리할 때 `PeekMessageW`로 뒤따르는 문자 메시지를 큐에서 꺼내 KeyEvent **하나**로 합친다. 이 방식은 이 저장소의 libghostty-vt C API 문서에 이미 예시로 있고, winit과 GLFW도 같은 방식을 쓴다.
- `key`는 lParam의 scan code(bit 16-23)와 extended 비트(bit 24)를 `0xE0xx` 꼴로 합친 뒤 `input.keycodes.entries`의 `native`에서 찾는다. 코어 표의 Windows 열이 바로 이 꼴이다. scan code가 0이면 `MapVirtualKeyExW(vk, MAPVK_VK_TO_VSC_EX)`로 보완하고, 한/영·한자 키는 VK로 따로 처리한다.
- `utf8`은 `WM_CHAR`의 UTF-16 단위를 UTF-8로 바꾼 값이다. Ctrl 때문에 C0 제어 문자가 나오면 macOS apprt처럼 Ctrl을 뺀 상태로 `ToUnicodeEx`를 다시 호출한 결과를 쓴다. Enter, Tab처럼 제어 문자만 내는 키는 `utf8`을 비운다.
- `unshifted_codepoint`는 수정자를 모두 뺀 키보드 상태로 `ToUnicodeEx(..., wFlags = 0b100)`를 호출해 얻는다. bit 2는 커널 키보드 상태(dead key 버퍼)를 바꾸지 않는 플래그다. Windows 10 1607부터 있으므로 MVP 최소 버전(1809)에서 쓸 수 있다.
- `consumed_mods`는 macOS apprt의 휴리스틱을 Windows에 맞게 옮긴다. 글자를 낸 키에서 Shift는 소비된 것으로 본다. Ctrl과 Alt는 AltGr로 판정된 경우에만 둘 다 소비된 것으로 본다. AltGr은 "Ctrl과 Alt가 모두 눌렸고 `WM_CHAR`가 출력 가능한 문자를 냈다"로 판정한다(Windows Terminal의 휴리스틱). 이렇게 하면 이 저장소의 win32-input-mode 테스트 벡터(German AltGr+Q)가 기대하는 모양과 그대로 맞는다.
- Dead key는 `TranslateMessage`에 맡긴다. `WM_DEADCHAR`가 온 키는 `composing = true`로 보내고, 그 spacing 문자를 preedit으로 보여 준다. 다음 키의 `WM_CHAR`(조합된 글자, 또는 조합 실패 시 두 글자)가 일반 KeyEvent의 `utf8`이 된다.
- IME(한국어 포함)는 IMM32 메시지로 처리한다. `VK_PROCESSKEY`(0xE5) 키 누름은 코어로 보내지 않는다. `WM_IME_COMPOSITION`의 `GCS_COMPSTR`은 `preeditCallback`으로 보내고, `GCS_RESULTSTR`은 GTK apprt처럼 `key = .unidentified`인 KeyEvent의 `utf8`로 보낸다.
- `KeyEvent.win32`(`virtual_key`, `scan_code`, `extended`, `unicode_char`)는 메시지 값을 손대지 않고 그대로 채운다. 그러면 win32-input-mode 인코더가 레이아웃 추측 없이 정확한 레코드를 만든다.

## 1. 코어가 기대하는 KeyEvent

`input.KeyEvent`(`src/input/key.zig:16`)의 필드와 코어가 각 필드를 쓰는 방식은 다음과 같다.

| 필드 | 정의 | 코어에서 쓰는 곳 |
| --- | --- | --- |
| `action` | press, release, repeat (`src/input/key.zig:112` `Action`) | release는 legacy 인코딩에서 무시되고, binding이 press를 소비했으면 release도 소비된다 (`src/Surface.zig:2830` `keyCallback`, `maybeHandleBinding`). |
| `key` | 레이아웃과 무관한 physical key (`src/input/key.zig:19-22`) | binding의 `physical` trigger 매칭 (`src/input/Binding.zig:2720-2724`), 인코더의 기능 키 판정 |
| `mods` | 눌린 수정자. `sides`로 좌우 구분 (`src/input/key_mods.zig`) | binding은 `mods.binding()`으로 매칭한다 (`src/input/Binding.zig:2721`). 소비된 수정자를 빼지 않는다. |
| `consumed_mods` | 텍스트를 만드는 데 쓰인 수정자. `utf8`이 비면 의미 없음 (`src/input/key.zig:28-34`) | `effectiveMods()` = `mods` - `consumed_mods` (`src/input/key.zig:80-83`). Kitty 인코딩(`src/input/key_encode.zig:153`), legacy 인코딩(`src/input/key_encode.zig:418`), win32 레코드 문자(`src/input/win32.zig:337`) |
| `composing` | dead key 조합 중 (`src/input/key.zig:36-38`) | 세 인코더 모두 `composing`이면 아무것도 내보내지 않는다 (`src/input/key_encode.zig:357`, `:425`, Kitty는 수정자 키만) |
| `utf8` | 키가 만든 텍스트 (`src/input/key.zig:40-44`) | legacy는 그대로 쓰고, ctrl 시퀀스는 1바이트일 때 C0로 바꾼다 (`src/input/key_encode.zig:793` `ctrlSeq`) |
| `unshifted_codepoint` | 수정자 없이 눌렀을 때의 codepoint (`src/input/key.zig:46-48`) | binding의 unicode trigger fallback (`src/input/Binding.zig:2744`), Kitty/fixterms의 shift 판정 |
| `win32` | Windows가 보고한 값 (`src/input/key.zig:50-77`) | win32-input-mode 레코드 (`src/input/win32.zig:70` `Record.fromEvent`) |

`win32` 필드는 이 포크에만 있다. 각 필드의 출처는 다음 두 곳에 문서화돼 있다.

- `src/input/key.zig:58-77`: `virtual_key`는 `WM_KEYDOWN`의 wParam, `scan_code`는 lParam의 bit 16-23(0xE0 접두 없이), `extended`는 lParam의 bit 24, `unicode_char`는 `WM_CHAR`의 UTF-16 한 단위다.
- `include/ghostty/vt/key/event.h:41-119`, `:617-700`: 같은 내용을 C API로 설명한다. `WM_KEYDOWN` 핸들러 안에서 `PeekMessageW(..., PM_NOREMOVE)`로 뒤따르는 `WM_CHAR`/`WM_SYSCHAR`를 확인하고 `PM_REMOVE`로 꺼내는 예시 코드가 있다. 그 예시는 제어 문자(`< 0x20`, `0x7F`)를 텍스트로 넣지 말라고 하고, release에도 press의 문자를 다시 넣으라고 한다.

인코더는 `VK_PROCESSKEY`를 이미 알고 있다. `virtual_key == 0xE5`인 이벤트의 텍스트는 키 레코드가 아니라 일반 텍스트로 쓴다 (`src/input/win32.zig:303-313`). 즉 IME 커밋 텍스트를 어떻게 다룰지는 인코더 쪽에서 이미 정해져 있다.

텍스트 전달 경로도 확인해야 한다. `Surface.textCallback`은 붙여넣기 경로(`completeClipboardPaste(text, true)`, `src/Surface.zig:3463-3468`)라서 paste protection과 bracketed paste가 적용된다. 따라서 IME 커밋은 `textCallback`이 아니라 `keyCallback`으로 보내야 한다. GTK apprt도 커밋을 `key = .unidentified`, `utf8 = str`인 `keyCallback`으로 보낸다 (`src/apprt/gtk/class/surface.zig:3394-3480`, `.key = .unidentified`는 `:3472`).

## 2. Win32 키보드 메시지가 오는 순서

Microsoft 문서에서 확인한 사실은 다음과 같다.

- 키를 누르면 `WM_KEYDOWN` 또는 `WM_SYSKEYDOWN`이, 떼면 `WM_KEYUP` 또는 `WM_SYSKEYUP`이 큐에 들어간다. 자동 반복 중에는 down이 연달아 오고 up은 한 번만 온다. ([Keyboard Input Overview, Keystroke Messages](https://learn.microsoft.com/en-us/windows/win32/inputdev/about-keyboard-input#keystroke-messages))
- system keystroke(`WM_SYS*`)는 Alt와 함께 누른 키이거나, 포커스된 창이 없을 때 누른 키다. 이 메시지를 처리한 뒤 `DefWindowProc`에 넘기지 않으면 Alt+Tab, Alt+Esc, 시스템 메뉴 같은 Alt 관련 시스템 동작이 꺼진다. (같은 문서, "System and Nonsystem Keystrokes")
- lParam의 상위 워드에는 `KF_EXTENDED`(0x0100), `KF_ALTDOWN`(0x2000), `KF_REPEAT`(0x4000), `KF_UP`(0x8000)가 있다. 문서 예시는 extended이면 scan code를 `MAKEWORD(scanCode, 0xE0)`로 만들고, `VK_SHIFT`/`VK_CONTROL`/`VK_MENU`는 `MapVirtualKeyW(scanCode, MAPVK_VSC_TO_VK_EX)`로 좌우를 구분한다. (같은 문서, "Keystroke Message Flags")
- extended key는 오른쪽 Alt와 Ctrl, 편집 키 6개와 화살표, Break(Ctrl+Pause), Print Screen, 키패드 `/`와 Enter, Windows 키와 Application 키다. Num Lock은 Pause와 scan code가 같고 extended 비트로만 구분된다. 오른쪽 Shift는 extended가 아니며 scan code `0x36`을 따로 쓴다. (같은 문서, "Extended-Key Flag")
- `TranslateMessage`는 `WM_KEYDOWN`을 처리할 때 `WM_CHAR` 또는 `WM_DEADCHAR`를, `WM_SYSKEYDOWN`을 처리할 때 `WM_SYSCHAR` 또는 `WM_SYSDEADCHAR`를 큐에 **post**한다. 메시지 자체는 바꾸지 않는다. 키 메시지에 대해서는 번역 여부와 상관없이 0이 아닌 값을 돌려준다. ([TranslateMessage](https://learn.microsoft.com/en-us/windows/win32/api/winuser/nf-winuser-translatemessage))
- `WM_CHAR`의 wParam은 UTF-16 단위다(유니코드 창 클래스일 때). Vista부터 surrogate pair가 메시지 두 개로 온다. lParam 상위 워드의 정보는 "문자 메시지 직전의 가장 최근 `WM_KEYDOWN`"에만 해당하며, 키와 문자 메시지는 일대일이 아니다. ([WM_CHAR](https://learn.microsoft.com/en-us/windows/win32/inputdev/wm-char))
- Dead key 순서는 `WM_KEYDOWN`, `WM_DEADCHAR`, `WM_KEYUP`, `WM_KEYDOWN`, `WM_CHAR`, `WM_KEYUP`이다. `WM_CHAR`의 wParam은 diacritic이 붙은 글자다. 조합할 수 없는 글자가 오면 `WM_CHAR`가 두 번 온다(먼저 diacritic, 다음 글자). 앱은 보통 `WM_DEADCHAR`를 무시하며, 쓰더라도 사용자에게 피드백을 보여 주는 용도다. ([Keyboard Input Overview, Dead-Character Messages](https://learn.microsoft.com/en-us/windows/win32/inputdev/about-keyboard-input#dead-character-messages), [WM_DEADCHAR](https://learn.microsoft.com/en-us/windows/win32/inputdev/wm-deadchar))
- `ToUnicodeEx`의 `wFlags` bit 2는 "keyboard state is not changed (Windows 10, version 1607 and newer)"이다. 이 플래그가 없으면 호출할 때마다 커널 키보드 버퍼(dead key, ligature, Alt+Numpad)가 바뀌고, `TranslateMessage`와 함께 쓰면 부작용이 생긴다. 반환값이 음수이면 dead key이며 spacing 문자(예: U+00B4)를 버퍼에 쓴다. ([ToUnicodeEx](https://learn.microsoft.com/en-us/windows/win32/api/winuser/nf-winuser-tounicodeex))
- `MapVirtualKeyExW`의 `MAPVK_VK_TO_VSC_EX`는 extended scan code의 상위 바이트에 0xE0 또는 0xE1을 넣어 돌려준다. ([MapVirtualKeyExW](https://learn.microsoft.com/en-us/windows/win32/api/winuser/nf-winuser-mapvirtualkeyexw))
- IME가 처리한 키 메시지는 VK가 `VK_PROCESSKEY`로 바뀐다. 원래 VK는 `ImmGetVirtualKey`로 얻을 수 있지만, `TranslateMessage`를 호출하기 전에만 가능하다. ([ImmGetVirtualKey](https://learn.microsoft.com/en-us/windows/win32/api/imm/nf-imm-immgetvirtualkey))
- `WM_IME_COMPOSITION`의 lParam에는 `GCS_COMPSTR`(조합 중 문자열), `GCS_RESULTSTR`(확정 문자열) 같은 플래그가 있다. GCS 플래그가 하나도 없으면 조합이 취소된 것이다. 조합 문자열을 직접 그리는 앱이 이 메시지를 처리한다. ([WM_IME_COMPOSITION](https://learn.microsoft.com/en-us/windows/win32/intl/wm-ime-composition))

AltGr에 대한 공식 Win32 API 문서는 찾지 못했다. 근거로 삼을 수 있는 1차 자료는 다음 두 가지다.

- WDK 샘플의 German과 French 레이아웃 소스는 `KLLF_ALTGR` 플래그를 켠다 ([kbdgr.c:469](https://github.com/microsoft/Windows-driver-samples/blob/bc620750290b6bd463a8168ade5e54255ab9cac7/input/layout/all_kbds/kbdgr/kbdgr.c#L469), [kbdfr.c:478](https://github.com/microsoft/Windows-driver-samples/blob/bc620750290b6bd463a8168ade5e54255ab9cac7/input/layout/all_kbds/kbdfr/kbdfr.c#L478)). US 레이아웃(`kbdus.c`)에는 없다.
- Windows Terminal 소스에 따르면 `KLLF_ALTGR` 레이아웃은 오른쪽 Alt를 누르면 가짜 LeftCtrl을 함께 만든다 ([terminalInput.cpp:286-287, :364-374](https://github.com/microsoft/terminal/blob/296816d52f92b1180df5502ecffc8d14a0d61a91/src/terminal/input/terminalInput.cpp#L364-L374)).

## 3. 필드별 변환 규칙

### 3.1 `key` (physical key)

코어 표 `input.keycodes.entries`는 Windows에서 Chromium 표의 "win" 열을 `native`로 쓴다 (`src/input/keycodes.zig:10-15`). 이 열은 extended key에 `0xE0` 접두가 붙은 값이다. 예를 들어 ArrowUp은 `0xe048`(`:371`), AltRight는 `0xe038`(`:561`), NumLock은 `0xe045`(`:372`), Pause는 `0x0045`(`:358`)이다. 이 값은 2절의 Microsoft 문서 예시가 만드는 `MAKEWORD(scanCode, 0xE0)` 꼴과 같다. 따라서 변환은 다음과 같다.

```
sc   = (lParam >> 16) & 0xFF
ext  = (lParam >> 24) & 1
code = (ext ? 0xE000 : 0) | sc
key  = entries에서 native == code인 항목의 key, 없으면 .unidentified
```

embedded apprt(`src/apprt/embedded.zig:120-123`)와 GTK apprt(`src/apprt/gtk/class/surface.zig:1420-1424` 부근)도 같은 선형 탐색을 한다.

보정이 필요한 경우는 다음과 같다.

- **scan code가 0인 경우.** 미디어 키, `SendInput`으로 만든 이벤트, 클립보드 기록 창이 보내는 합성 키가 여기에 해당한다. `MapVirtualKeyExW(vk, MAPVK_VK_TO_VSC_EX, hkl)`로 scan code를 다시 구한다. GLFW는 `MapVirtualKeyW`로 같은 보정을 한다 ([win32_window.c:713-720](https://github.com/glfw/glfw/blob/92dcf4ce74f2e2554a98fea09be7c705c17daa5a/src/win32_window.c#L713-L720)). conhost는 `OneCoreSafeMapVirtualKeyW(..., MAPVK_VK_TO_VSC_EX)`로 보정하고, 그래도 0이면 이벤트를 버린다 ([windowio.cpp:160-175](https://github.com/microsoft/terminal/blob/296816d52f92b1180df5502ecffc8d14a0d61a91/src/interactivity/win32/windowio.cpp#L160-L175)). `VK_PACKET`(유니코드 주입)은 scan code가 의미 없으므로 `.unidentified`로 두고 텍스트만 보낸다.
- **Alt+PrintScreen, Ctrl+Pause, CJK IME의 오른쪽 Shift.** GLFW는 `0x54`(SysRq)를 `0x137`(PrintScreen)로, `0x146`(Break)을 `0x45`(Pause)로, `0x136`을 `0x36`으로 되돌린다 ([win32_window.c:722-732](https://github.com/glfw/glfw/blob/92dcf4ce74f2e2554a98fea09be7c705c17daa5a/src/win32_window.c#L722-L732)). Ghostty 표에서는 Break(`0xe046`)과 SysRq(`0x54`)가 다른 key로 잡히거나 `.unidentified`가 되므로 같은 보정이 필요하다.
- **한/영·한자 키.** Microsoft scan code 표에 따르면 LANG1과 LANG2는 레거시 키보드 메시지에서 `0xF2`/`0xF1`로 오고, `0x72`/`0x71`은 release에서만 온다 ([Scan Codes 표와 주석 3, 6](https://learn.microsoft.com/en-us/windows/win32/inputdev/about-keyboard-input#scan-codes)). winit은 `0xe0f2`를 `Lang1`, `0xe0f1`을 `Lang2`로 매핑하고 주석에 "for Korean layout"이라고 적는다 ([keyboard.rs:1165-1167](https://github.com/rust-windowing/winit/blob/2df38fc9cea247a62b624cf02e0b73e23ede103b/winit-win32/src/keyboard.rs#L1165-L1167)). Ghostty 표에는 `0x0072`/`0x0071`만 있다 (`src/input/keycodes.zig:462`, `:466`). 따라서 한/영 키를 누르면 `.unidentified`가 된다. 또 한국어 레이아웃에서는 오른쪽 Alt와 Ctrl 자리의 키가 `VK_HANGUL`(0x15)과 `VK_HANJA`(0x19)로 올 수 있는데, 이때 scan code로 찾으면 `alt_right`/`control_right`가 된다. 권장안: VK가 `VK_HANGUL`이면 `.lang1`, `VK_HANJA`이면 `.lang2`로 정한다.
- **`VK_SHIFT`/`VK_CONTROL`/`VK_MENU`의 좌우.** scan code와 extended 비트로 이미 `shift_left`/`shift_right` 등이 정해지므로 별도 처리는 필요 없다.

### 3.2 `action`

- `WM_KEYDOWN`/`WM_SYSKEYDOWN`에서 lParam bit 30(`KF_REPEAT`)이 1이면 `.repeat`, 아니면 `.press`이다.
- `WM_KEYUP`/`WM_SYSKEYUP`이면 `.release`이다.
- repeat count(bit 0-15)가 1보다 크면 메시지 하나가 여러 번의 반복을 합친 것이다. MVP에서는 이벤트 하나로 처리해도 된다. winit과 WezTerm도 반복 횟수만큼 이벤트를 늘리지 않는다.

### 3.3 `mods`

`GetKeyState`(메시지 큐와 동기화된 상태)로 `VK_LSHIFT`/`VK_RSHIFT`, `VK_LCONTROL`/`VK_RCONTROL`, `VK_LMENU`/`VK_RMENU`, `VK_LWIN`/`VK_RWIN`의 down 비트(0x8000)와 `VK_CAPITAL`/`VK_NUMLOCK`의 toggle 비트(0x0001)를 읽는다. 오른쪽 키가 눌려 있으면 `sides`의 해당 항목을 `.right`로 둔다. WezTerm은 같은 값을 `GetKeyboardState`로 읽는다 ([window.rs:2570-2641](https://github.com/wezterm/wezterm/blob/d3ea91de7c80dbf1d4833c1e636ca4c9efe42630/window/src/os/windows/window.rs#L2570-L2641)).

수정자 키 자신의 이벤트에서는 GTK의 `eventMods`처럼 해당 수정자를 `action != .release`로 덮어쓰고 `sides`를 키의 좌우로 정한다 (`src/apprt/gtk/key.zig:154-220`). `WM_SYSKEYDOWN`이라고 해서 Alt가 눌렸다고 보면 안 된다. F10도 system keystroke로 오기 때문이다. Alt 여부는 `GetKeyState`로 판단한다.

### 3.4 `utf8`

`WM_KEYDOWN`/`WM_SYSKEYDOWN` 핸들러에서 `PeekMessageW(&msg, hwnd, WM_KEYFIRST, WM_KEYLAST, PM_NOREMOVE)`를 반복 호출한다. 다음 메시지가 `WM_CHAR`/`WM_SYSCHAR`/`WM_DEADCHAR`/`WM_SYSDEADCHAR`이면 `PM_REMOVE`로 꺼내 UTF-16 단위를 모은다. 이 방식은 메시지 루프가 `TranslateMessage`를 `DispatchMessage`보다 먼저 호출해야 성립한다. 그래야 `WM_KEYDOWN`이 창 프로시저에 도착할 때 문자 메시지가 이미 큐에 있다.

모은 단위로 `utf8`을 정하는 규칙은 다음과 같다.

1. 문자 메시지가 없으면 `utf8 = ""`이다. 화살표, F 키, Ctrl+Alt+알파벳(AltGr이 아닌 레이아웃) 등이 여기에 해당한다.
2. 단위 하나가 C0 제어 문자(`< 0x20`)이거나 `0x7F`인 경우:
   - Ctrl이 눌려 있고 AltGr이 아니면(예: Ctrl+C가 `0x03`을 낸 경우) Ctrl을 뺀 키보드 상태로 `ToUnicodeEx(vk, sc, state, buf, n, 0b100, hkl)`를 호출해 그 결과를 `utf8`로 쓴다. macOS apprt는 단일 제어 문자이면 control을 뺀 문자로 바꾸고, C0 인코딩은 코어의 KeyEncoder가 맡는다 (`macos/Sources/Ghostty/NSEvent+Extension.swift:54-75`). winit도 Ctrl이 켜져 있으면 Ctrl만 뺀 상태로 문자를 다시 구한다 ([keyboard.rs:216-247](https://github.com/rust-windowing/winit/blob/2df38fc9cea247a62b624cf02e0b73e23ede103b/winit-win32/src/keyboard.rs#L216-L247)). GTK는 IM 커밋이 없으면 keyval의 유니코드를 `utf8`로 넣는데, 이 값은 Ctrl의 영향을 받지 않는다. 다만 `cp < 0x20`이면 넣지 않는다 (`src/apprt/gtk/class/surface.zig:1466-1477`).
   - Ctrl 없이 제어 문자가 나온 경우(Enter `\r`, Tab `\t`, Backspace `0x08`, Esc `0x1B`)는 `utf8 = ""`이다. 이 키들은 인코더가 physical key로 처리한다. `event.h`의 예시도 같은 규칙을 쓴다.
3. 그 밖에는 모은 UTF-16 단위 전체를 UTF-8로 바꾼다. surrogate pair와 조합 실패로 생긴 두 글자도 모두 포함한다.

`KeyEvent.utf8`은 슬라이스이므로 apprt가 버퍼를 갖고 있어야 하며, `keyCallback`이 끝날 때까지 유효해야 한다. GTK의 `im_buf`와 같은 방식이다.

### 3.5 `unshifted_codepoint`

256바이트 키보드 상태를 모두 0으로 두고(수정자 없음, CapsLock 끔) `ToUnicodeEx(vk, sc, zero_state, buf, n, 0b100, GetKeyboardLayout(0))`를 호출한다.

- 반환값이 1이고 결과가 surrogate가 아니면 그 codepoint를 쓴다.
- 반환값이 음수(dead key)이면 버퍼에 쓰인 spacing 문자를 쓴다. 예를 들어 독일어 레이아웃의 `^` 키는 `'^'`가 된다.
- 반환값이 0이면 `unshifted_codepoint = 0`이다.

이 값은 GTK의 "현재 group의 level 0 keyval"(`src/apprt/gtk/key.zig:107-152`)과 macOS의 `characters(byApplyingModifiers: [])`(`macos/Sources/Ghostty/NSEvent+Extension.swift:34-45` 부근)에 해당한다.

bit 2 플래그가 꼭 필요하다. 이 플래그 없이 `ToUnicodeEx`를 호출하면 dead key 대기 상태가 소모되거나 이중으로 기록된다. Windows Terminal은 이 문제 때문에 `0b101`을 쓰고 ([terminalInput.cpp:1605](https://github.com/microsoft/terminal/blob/296816d52f92b1180df5502ecffc8d14a0d61a91/src/terminal/input/terminalInput.cpp#L1605)), 소스 주석에 "pressing it a second time"이 된다고 적는다 ([terminalInput.cpp:1303-1307](https://github.com/microsoft/terminal/blob/296816d52f92b1180df5502ecffc8d14a0d61a91/src/terminal/input/terminalInput.cpp#L1303-L1307)). winit은 1607 이전 버전을 지원해야 해서 레이아웃별 표를 미리 만들어 둔다 ([keyboard_layout.rs:199-206](https://github.com/rust-windowing/winit/blob/2df38fc9cea247a62b624cf02e0b73e23ede103b/winit-win32/src/keyboard_layout.rs#L199-L206)). WezTerm은 dead key 표를 미리 탐색한다 ([window.rs:2289-2410](https://github.com/wezterm/wezterm/blob/d3ea91de7c80dbf1d4833c1e636ca4c9efe42630/window/src/os/windows/window.rs#L2289-L2410)). MVP 최소 버전이 1809이므로 Ghostty는 이런 우회가 필요 없다.

### 3.6 `consumed_mods`

Win32에는 GDK의 `gdk_key_event_get_consumed_modifiers`(`src/apprt/gtk/class/surface.zig:1444-1451`)에 해당하는 API가 없다. macOS apprt는 "control과 command는 텍스트 번역에 기여하지 않고 나머지는 기여했다"는 휴리스틱을 쓴다 (`macos/Sources/Ghostty/NSEvent+Extension.swift:26-32`). Windows에서는 다음과 같이 옮긴다.

- `utf8`이 비어 있으면 `consumed_mods = .{}`이다(의미 없음).
- Shift가 눌려 있으면 `consumed.shift = true`이다.
- AltGr로 판정되면 `consumed.ctrl = true`, `consumed.alt = true`이다.
- 그 밖의 Ctrl, Alt, Win은 소비되지 않은 것으로 본다. 왼쪽 Alt+a는 `WM_SYSCHAR 'a'`를 내지만 Alt는 남아 있어야 legacy 인코더가 ESC 접두를 붙인다 (`src/input/key_encode.zig:637` `legacyAltPrefix`).

이 규칙은 이 저장소의 테스트 벡터와 정확히 맞는다. "German AltGr+Q types @. Windows reports AltGr as right Alt with left Ctrl, both used by the layout" 케이스는 `mods = {ctrl, alt, sides.alt = .right}`, `consumed_mods = {ctrl, alt}`, `utf8 = "@"`, `unshifted_codepoint = 'q'`를 기대한다 (`src/input/key_encode.zig:3242-3249`).

더 정확한 대안은 `ToUnicodeEx(..., 0b100)`로 수정자를 하나씩 뺀 결과와 실제 텍스트를 비교해, 결과가 달라지는 수정자만 소비된 것으로 보는 방법이다. 비용은 키 입력마다 `ToUnicodeEx`를 2-3번 더 호출하는 정도다. MVP에는 휴리스틱으로 충분하고, 문제가 되는 레이아웃이 확인되면 이 방법으로 바꾼다.

### 3.7 `win32`

`event.h`의 예시를 그대로 따른다 (`include/ghostty/vt/key/event.h:617-700`).

| 필드 | 값 |
| --- | --- |
| `virtual_key` | 키 메시지의 wParam을 그대로 쓴다. Num Lock이나 Ctrl+Pause(`VK_CANCEL`)로 바뀐 값, `VK_PROCESSKEY`도 바꾸지 않는다 (`include/ghostty/vt/key/event.h:70-80`). |
| `scan_code` | lParam bit 16-23. 3.1절 보정 후의 하위 바이트 |
| `extended` | lParam bit 24 |
| `has_unicode_char` | press/repeat에서는 항상 `true`(문자 메시지가 없다는 것도 정보다) |
| `unicode_char` | 첫 `WM_CHAR`/`WM_SYSCHAR`의 wParam을 그대로 쓴다. 제어 문자도 포함한다(예: Ctrl+C는 0x03, 독일어 Ctrl+#은 0x1C). |

release에는 press의 문자를 다시 넣어야 한다 (`include/ghostty/vt/key/event.h:640-642`). apprt가 scan code별로 마지막 press의 `unicode_char`를 기억해 두면 된다.

## 4. AltGr (Ctrl+Alt)

**현상.** `KLLF_ALTGR` 레이아웃에서 오른쪽 Alt를 누르면 Windows가 가짜 `WM_KEYDOWN(VK_CONTROL, 왼쪽)`을 먼저 보내고, 이어서 `VK_MENU`(extended)를 보낸다. 키보드 상태에도 LCtrl과 RAlt가 모두 눌린 것으로 기록된다.

**다른 구현의 대응.**

| 구현 | 가짜 LCtrl 이벤트 | AltGr 판정 |
| --- | --- | --- |
| GLFW | 다음 메시지가 같은 `time`의 extended `VK_MENU`이면 LCtrl을 버린다 ([win32_window.c:737-772](https://github.com/glfw/glfw/blob/92dcf4ce74f2e2554a98fea09be7c705c17daa5a/src/win32_window.c#L737-L772)) | 없음(문자는 `WM_CHAR`로 따로 전달) |
| winit | 다음 메시지가 `0xE038`이면 버린다 ([keyboard.rs:702-720](https://github.com/rust-windowing/winit/blob/2df38fc9cea247a62b624cf02e0b73e23ede103b/winit-win32/src/keyboard.rs#L702-L720)) | 레이아웃을 탐색해 `has_alt_graph`를 정하고, AltGr이면 CONTROL/ALT 수정자에서 뺀다 ([keyboard_layout.rs:276-280](https://github.com/rust-windowing/winit/blob/2df38fc9cea247a62b624cf02e0b73e23ede103b/winit-win32/src/keyboard_layout.rs#L276-L280)) |
| WezTerm | 버리지 않는다 | `probe_alt_gr`로 레이아웃을 탐색한다. `RMENU`와 `CONTROL`이 함께 눌렸으면 `RIGHT_ALT`로 표시하고 CTRL/ALT는 켜지 않는다. VNC용 `treat_left_ctrlalt_as_altgr` 옵션이 있다 ([window.rs:2594-2626](https://github.com/wezterm/wezterm/blob/d3ea91de7c80dbf1d4833c1e636ca4c9efe42630/window/src/os/windows/window.rs#L2594-L2626)) |
| Windows Terminal | 버리지 않는다(XAML에서 모든 키를 받음) | `altGrPressed = anyAlt && anyCtrl && codepoint > 0x20 && codepoint != 0x7f`. 진짜 LCtrl은 LCtrl과 RAlt의 시간 차가 50ms를 넘는지로 추정한다. AltGr 조합은 key binding 검사에서 뺀다 ([terminalInput.cpp:364-398](https://github.com/microsoft/terminal/blob/296816d52f92b1180df5502ecffc8d14a0d61a91/src/terminal/input/terminalInput.cpp#L364-L398), [TermControl.cpp:1777-1792](https://github.com/microsoft/terminal/blob/296816d52f92b1180df5502ecffc8d14a0d61a91/src/cascadia/TerminalControl/TermControl.cpp#L1777-L1792)) |
| conhost | lParam `0x02000000`이 켜진 키 메시지를 "if alt-gr, ignore"로 버린다 ([windowio.cpp:181-201](https://github.com/microsoft/terminal/blob/296816d52f92b1180df5502ecffc8d14a0d61a91/src/interactivity/win32/windowio.cpp#L181-L201)). 이 비트는 공개 문서에 없다. | - |

**권장.**

- 가짜 LCtrl 이벤트는 버리지 않고 `control_left` press/release로 그대로 보낸다. Windows 콘솔 앱이 실제로 받는 레코드열과 같고, 코어의 win32 레코드도 AltGr을 "left Ctrl + right Alt"로 표현한다 (`src/input/key_encode.zig:3242-3243`, `src/input/win32.zig:134-141`). GLFW와 winit 방식은 다음 메시지를 엿보고 시간을 비교해야 하고, Kitty의 "report all keys" 모드에서 수정자 이벤트를 빠뜨린다.
- AltGr 판정은 Windows Terminal 휴리스틱을 따른다. Ctrl과 Alt가 모두 눌렸고, 이 키의 `WM_CHAR`가 출력 가능한 문자(`> 0x20`, `!= 0x7F`)이면 AltGr로 본다. 레이아웃을 탐색할 필요가 없고, 왼쪽 Ctrl+Alt로 AltGr 문자를 입력하는 경우(`KLLF_ALTGR` 레이아웃에서 Windows가 허용함)도 자연스럽게 처리된다.
- AltGr이면 `mods`는 그대로 두고(`ctrl`, `alt`, `sides.alt = .right`) `consumed_mods`에 ctrl과 alt를 넣는다. 그러면 `effectiveMods()`에서 ctrl과 alt가 빠지므로 인코더는 "@"를 일반 텍스트로 보낸다.

**남는 문제.** 코어의 binding 매칭은 `mods.binding()`을 쓰고 `consumed_mods`를 보지 않는다 (`src/input/Binding.zig:2720-2724`). 그래서 사용자가 `ctrl+alt+q`에 binding을 걸면 독일어 AltGr+Q("@")도 그 binding에 걸린다. Windows Terminal은 AltGr일 때 binding 검사 자체를 건너뛴다. 이 문제는 GTK에도 같은 구조로 있으므로 apprt가 아니라 코어에서 다룰 사안이다(미해결 질문 2).

## 5. Dead key

**선택지.**

1. `TranslateMessage`에 맡기고 `WM_DEADCHAR`를 조합 신호로 쓴다. winit은 `WM_DEADCHAR`에서 그 키의 이벤트를 마무리하고 dead key 상태로 보고한다 ([keyboard.rs:154-164](https://github.com/rust-windowing/winit/blob/2df38fc9cea247a62b624cf02e0b73e23ede103b/winit-win32/src/keyboard.rs#L154-L164)). conhost도 `WM_DEADCHAR`를 문자 메시지로 함께 처리한다 ([windowio.cpp:131](https://github.com/microsoft/terminal/blob/296816d52f92b1180df5502ecffc8d14a0d61a91/src/interactivity/win32/windowio.cpp#L131)).
2. WezTerm처럼 `TranslateMessage`를 쓰지 않고 dead key 표를 미리 탐색한 뒤 직접 조합한다 ([window.rs:2565-2568, 2693-2797](https://github.com/wezterm/wezterm/blob/d3ea91de7c80dbf1d4833c1e636ca4c9efe42630/window/src/os/windows/window.rs#L2693-L2797)). 이 방식은 IME 키(`VK_PROCESSKEY`)를 처리할 때만 `TranslateMessage`를 호출한다(`:2547-2562`).

**권장: 1번.** Microsoft 문서가 정의한 경로이고 코드가 가장 적다. 처리 순서는 다음과 같다.

- `WM_KEYDOWN` 직후 `PeekMessage`로 `WM_DEADCHAR`를 꺼냈으면 `composing = true`, `utf8 = ""`, `unshifted_codepoint`는 3.5절 규칙대로 KeyEvent를 보낸다. 세 인코더 모두 이 이벤트를 무시한다 (`src/input/key_encode.zig:357`, `:425`). 이어서 `preeditCallback(spacing 문자)`를 호출해 화면에 diacritic을 보여 준다. GTK의 simple IM이 dead key에서 preedit을 띄우는 동작과 같다.
- 조합이 진행 중인 동안 오는 release도 `composing = true`로 보낸다. GTK는 `im_composing`을 그대로 `composing`에 넣는다 (`src/apprt/gtk/class/surface.zig:1486`).
- 다음 키의 `WM_CHAR`가 오면 `preeditCallback(null)`을 호출한 뒤 일반 KeyEvent를 보낸다. `utf8`은 조합된 글자(예: "ô")이거나, 조합 실패 시 두 글자(예: "^x")다. 두 글자는 단일 codepoint가 아니므로 win32 인코더가 일반 텍스트로 쓰고 (`src/input/win32.zig:303-305`), legacy 인코더도 `utf8`을 그대로 쓴다.
- dead key 대기 중에 포커스를 잃거나 레이아웃이 바뀌면 preedit을 지운다(`WM_KILLFOCUS`, `WM_INPUTLANGCHANGE`).

## 6. IME 조합 중 키 처리 (한국어 포함)

이 절은 KeyEvent 변환에 필요한 범위만 다룬다. IMM32와 TSF 중 무엇을 쓸지, 후보 창 위치 같은 IME 설계 전체는 별도 티켓 사안이다.

**메시지와 동작.**

| 메시지 | 처리 | 근거 |
| --- | --- | --- |
| `WM_KEYDOWN`, wParam `VK_PROCESSKEY` | 코어로 보내지 않는다. 메시지 루프의 `TranslateMessage`가 IME를 진행시킨다. | GLFW는 버린다 ([win32_window.c:774-779](https://github.com/glfw/glfw/blob/92dcf4ce74f2e2554a98fea09be7c705c17daa5a/src/win32_window.c#L774-L779)). WezTerm은 IME에 넘기고 끝낸다 ([window.rs:2547-2562](https://github.com/wezterm/wezterm/blob/d3ea91de7c80dbf1d4833c1e636ca4c9efe42630/window/src/os/windows/window.rs#L2547-L2562)). GTK는 IM이 처리했고 조합 중이면 반환한다 (`src/apprt/gtk/class/surface.zig:1376-1387`). |
| 조합 중의 `WM_KEYUP` | `composing = true`로 보내거나 버린다. | GTK는 release를 `composing` 플래그와 함께 보낸다. |
| `WM_IME_STARTCOMPOSITION` | 조합 상태를 켜고 후보 창 위치를 갱신한다. | winit [event_loop.rs:1721-1730](https://github.com/rust-windowing/winit/blob/2df38fc9cea247a62b624cf02e0b73e23ede103b/winit-win32/src/event_loop.rs#L1721-L1730) |
| `WM_IME_COMPOSITION` + `GCS_RESULTSTR` | `ImmGetCompositionStringW`로 읽은 문자열을 `keyCallback(.{ .key = .unidentified, .utf8 = s })`로 보낸다. | GTK `imCommit` (`src/apprt/gtk/class/surface.zig:3394-3480`) |
| `WM_IME_COMPOSITION` + `GCS_COMPSTR` | `preeditCallback(s)`를 호출한다. 같은 메시지에 RESULT와 COMP가 함께 오면 RESULT를 먼저 처리한다. | winit [event_loop.rs:1732-1775](https://github.com/rust-windowing/winit/blob/2df38fc9cea247a62b624cf02e0b73e23ede103b/winit-win32/src/event_loop.rs#L1732-L1775) ("Google Japanese Input and ATOK have both flags") |
| `WM_IME_COMPOSITION`, lParam 0 | `preeditCallback(null)`을 호출한다(조합 취소). | [WM_IME_COMPOSITION](https://learn.microsoft.com/en-us/windows/win32/intl/wm-ime-composition), WezTerm [window.rs:2146-2153](https://github.com/wezterm/wezterm/blob/d3ea91de7c80dbf1d4833c1e636ca4c9efe42630/window/src/os/windows/window.rs#L2146-L2153) |
| `WM_IME_ENDCOMPOSITION` | 조합 상태를 끄고 `preeditCallback(null)`을 호출한다. 남은 결과 문자열이 있으면 커밋한다. | winit은 "Windows Hangul IME sends WM_IME_COMPOSITION after WM_IME_ENDCOMPOSITION"에 대응한다 ([event_loop.rs:1777-1797](https://github.com/rust-windowing/winit/blob/2df38fc9cea247a62b624cf02e0b73e23ede103b/winit-win32/src/event_loop.rs#L1777-L1797)) |
| `WM_IME_SETCONTEXT` | lParam에서 `ISC_SHOWUICOMPOSITIONWINDOW`를 지우고 `DefWindowProc`에 넘긴다. 시스템 조합 창을 숨기고 Ghostty가 preedit을 그린다. | winit [event_loop.rs:1800-1804](https://github.com/rust-windowing/winit/blob/2df38fc9cea247a62b624cf02e0b73e23ede103b/winit-win32/src/event_loop.rs#L1800-L1804), WezTerm [window.rs:2086-2108](https://github.com/wezterm/wezterm/blob/d3ea91de7c80dbf1d4833c1e636ca4c9efe42630/window/src/os/windows/window.rs#L2086-L2108) |

`WM_IME_COMPOSITION`을 처리했으면 `DefWindowProc`에 넘기지 않는다. 넘기면 기본 IME 창이 `WM_IME_CHAR`/`WM_CHAR`를 만들어 커밋 텍스트가 두 번 들어간다. winit도 "Not calling DefWindowProc to hide composing text drawn by IME"로 처리한다 (`event_loop.rs:1773-1774`).

**한국어에서 주의할 점.**

- 한글 조합은 자모 키마다 `VK_PROCESSKEY` 누름과 `GCS_COMPSTR` 갱신으로 진행된다. 다음 음절이 시작되면 `GCS_RESULTSTR`(앞 음절)과 `GCS_COMPSTR`(새 자모)이 한 메시지에 함께 올 수 있으므로 위 표의 순서대로 처리한다.
- 조합 중 Space, Enter, 화살표, Backspace처럼 조합을 끝내거나 고치는 키는 IME가 먼저 소비한다. 그 키가 커밋 **뒤에** 일반 `WM_KEYDOWN`으로 다시 오는지, 아니면 `VK_PROCESSKEY`로만 오는지는 1차 문서에서 확인하지 못했다(미해결 질문 1). Windows Terminal은 TSF 경로에서 "The IME re-injects navigation/confirmation keys after composition ends"라고 적고, 커밋 텍스트가 그 키보다 먼저 PTY에 가도록 `FlushPendingComposition`을 호출한다 ([TermControl.cpp:1770-1802](https://github.com/microsoft/terminal/blob/296816d52f92b1180df5502ecffc8d14a0d61a91/src/cascadia/TerminalControl/TermControl.cpp#L1770-L1802), [windowio.cpp:133-136](https://github.com/microsoft/terminal/blob/296816d52f92b1180df5502ecffc8d14a0d61a91/src/interactivity/win32/windowio.cpp#L133-L136)). IMM32에서는 `GCS_RESULTSTR`이 `TranslateMessage`(IME 처리) 중에 동기적으로 전달되므로 순서가 지켜질 것으로 예상하지만, 실기에서 확인해야 한다.
- 한/영 전환 키는 3.1절의 VK 기반 매핑으로 `.lang1`/`.lang2`를 준다. IME가 소비한 경우(`VK_PROCESSKEY`)에는 보내지 않는다.

## 7. 그 밖의 경계 사례

- **Alt+F4, Alt+Space.** `WM_SYSKEYDOWN`을 모두 삼키면 Alt+F4가 동작하지 않는다. WezTerm은 이 두 조합만 `TranslateMessage`와 기본 처리로 넘긴다 ([window.rs:2902-2909](https://github.com/wezterm/wezterm/blob/d3ea91de7c80dbf1d4833c1e636ca4c9efe42630/window/src/os/windows/window.rs#L2902-L2909)). winit은 Alt+F4를 키 이벤트로 보내지 않는다 ([keyboard.rs:104-108](https://github.com/rust-windowing/winit/blob/2df38fc9cea247a62b624cf02e0b73e23ede103b/winit-win32/src/keyboard.rs#L104-L108)). 권장: binding이 소비하지 않은 Alt+F4만 `DefWindowProc`에 넘긴다. Alt+Space(시스템 메뉴)를 넘길지는 정책으로 정한다.
- **경고음.** `WM_SYSCHAR`를 `DefWindowProc`에 넘기면 메뉴 니모닉이 없을 때 경고음이 난다. 위 방식처럼 `WM_SYSCHAR`를 `PeekMessage`로 꺼내 소비하면 이 문제가 생기지 않는다. 보조 수단으로 `WM_MENUCHAR`에 `MNC_CLOSE << 16`을 돌려준다(winit [event_loop.rs:1717-1719](https://github.com/rust-windowing/winit/blob/2df38fc9cea247a62b624cf02e0b73e23ede103b/winit-win32/src/event_loop.rs#L1717-L1719)).
- **PeekMessage 재진입.** `PeekMessageW`는 큐 밖에서 sent된 메시지를 처리하므로 창 프로시저에 다시 들어올 수 있다. winit은 이 문제 때문에 pending 이벤트 큐를 둔다 ([keyboard.rs:732-745, 851-866](https://github.com/rust-windowing/winit/blob/2df38fc9cea247a62b624cf02e0b73e23ede103b/winit-win32/src/keyboard.rs#L851-L866)). Ghostty apprt는 `keyCallback` 호출 전에 문자 메시지 수집을 끝내고, 수집 중에는 surface 상태를 잡지(lock) 않는다.
- **양쪽 Shift.** 두 Shift를 함께 누른 뒤 하나를 떼면 up 이벤트가 오지 않는다. GLFW는 Shift up을 받으면 양쪽 Shift를 모두 떼는 처리를 한다 ([win32_window.c:781-788](https://github.com/glfw/glfw/blob/92dcf4ce74f2e2554a98fea09be7c705c17daa5a/src/win32_window.c#L781-L788)). MVP 이후 과제로 둔다.
- **포커스.** `WM_KILLFOCUS`에서 dead key와 IME preedit을 지운다. winit은 포커스를 얻고 잃을 때 수정자 이벤트를 합성한다 ([keyboard.rs:91-102](https://github.com/rust-windowing/winit/blob/2df38fc9cea247a62b624cf02e0b73e23ede103b/winit-win32/src/keyboard.rs#L91-L102)). Ghostty 코어는 이벤트마다 `mods`를 받으므로 합성은 필요 없다.

## 8. 구현 비교

| 항목 | GTK apprt | macOS apprt | GLFW | winit | WezTerm | Windows Terminal/conhost |
| --- | --- | --- | --- | --- | --- | --- |
| 키와 텍스트 결합 | IM `commit`을 키 이벤트 안에서 받음 | `interpretKeyEvents` 누적 | 분리(`_glfwInputKey`/`_glfwInputChar`) | `PeekMessage`로 결합 | `ToUnicode` 직접 호출 | conhost: `StoreKeyInfo`/`RetrieveKeyInfo`로 결합 |
| Ctrl 텍스트 | keyval(Ctrl 무관) | Ctrl을 뺀 문자 | - | Ctrl을 뺀 `ToUnicode` | Ctrl을 뺀 `ToUnicode` | `ToUnicodeEx`, `_makeCtrlChar` |
| unshifted | level 0 keyval | `byApplyingModifiers: []` | - | 레이아웃 표 | - | `ToUnicodeEx(0b101)` |
| consumed | GDK API | ctrl/cmd 제외 휴리스틱 | - | - | - | - |
| AltGr | xkb | Option 설정 | 가짜 LCtrl 버림 | 가짜 LCtrl 버림, 레이아웃 탐색 | 레이아웃 탐색 | 문자 기반 휴리스틱 |
| Dead key | IM preedit | IME | `WM_CHAR`만 | `WM_DEADCHAR` | 직접 조합 | `WM_DEADCHAR` |
| IME | GtkIMContext | NSTextInputClient | `VK_PROCESSKEY` 버림 | IMM32 | IMM32 | TSF |

## 9. 권장안

`src/apprt/win32`의 키 처리를 다음 구조로 만든다. 코어 쪽 변경은 필요 없다.

1. **메시지 루프**는 `GetMessageW`, `TranslateMessage`, `DispatchMessageW` 순서를 지킨다. `TranslateMessage`를 항상 호출해야 dead key, AltGr, Alt+Numpad, IME를 Windows가 처리한다.
2. **`WM_KEYDOWN`/`WM_SYSKEYDOWN`** 핸들러는 다음 순서로 처리한다.
   - wParam이 `VK_PROCESSKEY`이면 반환한다(IME가 처리함).
   - `PeekMessageW(WM_KEYFIRST..WM_KEYLAST, PM_NOREMOVE)`와 `PM_REMOVE`로 뒤따르는 `WM_(SYS)CHAR`와 `WM_(SYS)DEADCHAR`를 모은다.
   - `key`: `(ext ? 0xE000 : 0) | sc`를 `keycodes.entries`에서 찾는다. sc가 0이면 `MAPVK_VK_TO_VSC_EX`로 보완하고, SysRq/Break/CJK 오른쪽 Shift와 `VK_HANGUL`/`VK_HANJA`는 3.1절대로 보정한다.
   - `mods`: `GetKeyState`로 읽고, 수정자 키 자신은 GTK `eventMods`처럼 덮어쓴다.
   - AltGr: `ctrl && alt && 첫 문자 > 0x20 && != 0x7F`
   - `utf8`: 3.4절 규칙(Ctrl 제어 문자이면 Ctrl을 뺀 `ToUnicodeEx(0b100)`)
   - `unshifted_codepoint`: 수정자 없는 `ToUnicodeEx(0b100)`
   - `consumed_mods`: `shift`(텍스트가 있을 때)와, AltGr이면 `ctrl`, `alt`
   - `composing`: `WM_DEADCHAR`가 있었으면 `true`(이때 `utf8 = ""`, preedit에 spacing 문자 표시)
   - `win32`: wParam, sc, ext, `has_unicode_char = true`, 첫 문자 단위(제어 문자 포함)
   - `keyCallback`을 호출한다. `.consumed`이고 Alt+F4가 아니면 `0`을 돌려주고, 그 밖에는 `WM_SYS*`이면 `DefWindowProc`에 넘긴다.
3. **`WM_KEYUP`/`WM_SYSKEYUP`**: 같은 `key`, `mods`, `win32` 규칙을 쓰고 `utf8 = ""`로 둔다. `unicode_char`는 press 때 기억한 값을 쓰고, dead key나 IME 조합 중이면 `composing = true`로 둔다.
4. **IME**는 IMM32 메시지로 처리한다(6절의 표). 커밋은 `key = .unidentified`인 `keyCallback`으로, 조합 문자열은 `preeditCallback`으로 보낸다. `textCallback`은 쓰지 않는다.
5. **테스트.** 변환 함수(lParam, wParam, 문자 단위, 키 상태 -> `input.KeyEvent`)를 Win32 호출과 분리한 순수 함수로 만들고, 이 저장소의 win32-input-mode 테스트 벡터(`src/input/key_encode.zig:2947` 이후)와 같은 입력으로 단위 테스트한다. `ToUnicodeEx` 결과는 인자로 주입한다.

## 미해결 질문

1. **한국어 IME의 조합 종료 키.** Microsoft IME(Windows 10/11, 새 버전과 이전 버전)에서 한글 조합 중 Space, Enter, 화살표를 누르면 IMM32 경로에서 메시지가 어떤 순서로 오는가? 커밋(`GCS_RESULTSTR`)이 먼저 오고 그 키가 일반 VK로 다시 오는가? 1차 문서로는 확정하지 못했다. Spy++나 로그로 실기 확인이 필요하다.
2. **AltGr과 binding.** 코어의 binding 매칭이 `consumed_mods`를 무시하므로 AltGr 문자가 `ctrl+alt+*` binding에 걸릴 수 있다. Windows Terminal처럼 AltGr일 때 binding을 건너뛰는 처리를 apprt에서 할지(코어 변경 없이 가능하지만 GTK와 동작이 달라짐), 코어에 제안할지 정해야 한다.
3. **가짜 LCtrl 유지.** 4절에서는 가짜 LCtrl press/release를 보내자고 권했다. Kitty "report all keys" 모드를 쓰는 앱이 AltGr마다 Ctrl 이벤트를 받는 것이 문제가 되는지는 확인하지 않았다. Windows 콘솔 레코드와 같다는 점을 근거로 삼았다.
4. **IMM32와 TSF.** Windows Terminal과 conhost는 TSF를 쓴다. MVP에서 IMM32로 Microsoft 한국어 IME가 충분히 동작하는지는 IME 티켓에서 확인해야 한다.
5. **표 보정 위치.** LANG1/LANG2와 SysRq/Break 보정을 apprt에 둘지, `keycodes.zig`의 Windows 열을 고칠지 정해야 한다. 후자는 다른 플랫폼 코드에는 영향이 없지만 Chromium 표에서 벗어난다.

## 출처

이 저장소(커밋 `9b7ad2fe6`):

- `src/input/key.zig`, `src/input/key_mods.zig`, `src/input/keycodes.zig`, `src/input/win32.zig`, `src/input/key_encode.zig`, `src/input/Binding.zig`, `src/Surface.zig`
- `include/ghostty/vt/key/event.h`
- `src/apprt/gtk/class/surface.zig`, `src/apprt/gtk/key.zig`, `src/apprt/embedded.zig`
- `macos/Sources/Ghostty/NSEvent+Extension.swift`, `macos/Sources/Ghostty/Surface View/SurfaceView_AppKit.swift`

Microsoft 문서:

- [Keyboard Input Overview](https://learn.microsoft.com/en-us/windows/win32/inputdev/about-keyboard-input)
- [WM_CHAR](https://learn.microsoft.com/en-us/windows/win32/inputdev/wm-char), [WM_DEADCHAR](https://learn.microsoft.com/en-us/windows/win32/inputdev/wm-deadchar)
- [TranslateMessage](https://learn.microsoft.com/en-us/windows/win32/api/winuser/nf-winuser-translatemessage), [ToUnicodeEx](https://learn.microsoft.com/en-us/windows/win32/api/winuser/nf-winuser-tounicodeex), [MapVirtualKeyExW](https://learn.microsoft.com/en-us/windows/win32/api/winuser/nf-winuser-mapvirtualkeyexw)
- [ImmGetVirtualKey](https://learn.microsoft.com/en-us/windows/win32/api/imm/nf-imm-immgetvirtualkey), [WM_IME_COMPOSITION](https://learn.microsoft.com/en-us/windows/win32/intl/wm-ime-composition)
- WDK 레이아웃 샘플: [kbdgr.c](https://github.com/microsoft/Windows-driver-samples/blob/bc620750290b6bd463a8168ade5e54255ab9cac7/input/layout/all_kbds/kbdgr/kbdgr.c), [kbdfr.c](https://github.com/microsoft/Windows-driver-samples/blob/bc620750290b6bd463a8168ade5e54255ab9cac7/input/layout/all_kbds/kbdfr/kbdfr.c)

다른 구현(고정 커밋):

- winit `2df38fc9`: [winit-win32/src/keyboard.rs](https://github.com/rust-windowing/winit/blob/2df38fc9cea247a62b624cf02e0b73e23ede103b/winit-win32/src/keyboard.rs), [keyboard_layout.rs](https://github.com/rust-windowing/winit/blob/2df38fc9cea247a62b624cf02e0b73e23ede103b/winit-win32/src/keyboard_layout.rs), [event_loop.rs](https://github.com/rust-windowing/winit/blob/2df38fc9cea247a62b624cf02e0b73e23ede103b/winit-win32/src/event_loop.rs), [ime.rs](https://github.com/rust-windowing/winit/blob/2df38fc9cea247a62b624cf02e0b73e23ede103b/winit-win32/src/ime.rs)
- WezTerm `d3ea91de`: [window/src/os/windows/window.rs](https://github.com/wezterm/wezterm/blob/d3ea91de7c80dbf1d4833c1e636ca4c9efe42630/window/src/os/windows/window.rs)
- GLFW `92dcf4ce`: [src/win32_window.c](https://github.com/glfw/glfw/blob/92dcf4ce74f2e2554a98fea09be7c705c17daa5a/src/win32_window.c)
- Windows Terminal `296816d5`: [src/terminal/input/terminalInput.cpp](https://github.com/microsoft/terminal/blob/296816d52f92b1180df5502ecffc8d14a0d61a91/src/terminal/input/terminalInput.cpp), [src/cascadia/TerminalControl/TermControl.cpp](https://github.com/microsoft/terminal/blob/296816d52f92b1180df5502ecffc8d14a0d61a91/src/cascadia/TerminalControl/TermControl.cpp), [src/interactivity/win32/windowio.cpp](https://github.com/microsoft/terminal/blob/296816d52f92b1180df5502ecffc8d14a0d61a91/src/interactivity/win32/windowio.cpp)
