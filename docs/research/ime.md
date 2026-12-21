# IME 방식 선택: IMM32와 TSF 비교

- 관련 이슈: https://github.com/yeongkyo1997/ghostty/issues/3
- 조사 시점의 기준 커밋: Ghostty `9b7ad2fe6`, microsoft/terminal `296816d5`, rust-windowing/winit `2df38fc9` (main) 및 `v0.30.9`, wezterm/wezterm `d3ea91de`, alacritty/alacritty `407c3980`
- 범위: Windows 10 1809+/11 x86_64, 단일 창 MVP, `src/apprt/win32`, Microsoft 한글 IME

## 질문

Win32 apprt의 한글 IME를 IMM32(Input Method Manager)로 구현할지 TSF(Text Services Framework)로 구현할지 정한다. 비교 기준은 Microsoft 한글 IME 호환성, 조합 중 문자열(preedit) 처리, 후보 창 위치 지정, 구현 난이도다. 다른 터미널이 쓰는 방식도 확인한다.

## 결론 요약

MVP는 **IMM32**로 구현한다. 근거는 세 가지다.

1. Windows 10/11의 IME는 모두 TSF text service(TIP)다. IMM32 앱도 CUAS 호환 계층을 거쳐 같은 IME를 쓴다. Windows Terminal의 TSF 구현조차 `TS_SS_TRANSITORY`로 이 CUAS 경로를 일부러 켠다. 그래서 터미널 용도에서는 TSF를 직접 써도 IME 동작 면에서 얻는 것이 거의 없다.
2. IMM32의 메시지 모델(`WM_IME_COMPOSITION`의 `GCS_COMPSTR`/`GCS_RESULTSTR`)은 Ghostty 코어의 `Surface.preeditCallback(?[]const u8)`과 1:1로 대응한다. 후보 창 위치도 `Surface.imePointScaled`의 사각형을 `ImmSetCandidateWindow(CFS_EXCLUDE)`에 그대로 넘기면 된다.
3. 직접 HWND를 소유하는 비교 대상 터미널(Alacritty/winit, WezTerm)과 SDL은 모두 IMM32를 쓴다. TSF를 쓰는 Windows Terminal은 WinUI(XAML) 입력 구조 때문에 TSF가 사실상 강제되는 경우다. 이 사정은 Ghostty에 해당하지 않는다.

TSF는 COM 인터페이스 여러 개를 Zig로 직접 구현해야 하므로 비용이 크다. 그 대가로 얻는 기능(한글 재변환, UILess 후보 창, 터치 키보드 연동, InputScope)은 MVP 범위 밖이다. IME 코드는 `src/apprt/win32` 안의 한 모듈로 격리해, 나중에 TSF로 바꿀 수 있게 둔다.

## 1. Ghostty 코어의 접점

Win32 apprt가 채워야 하는 계약은 다음과 같다.

- `Surface.preeditCallback(self, preedit_: ?[]const u8)` (`src/Surface.zig:2707`)
  - UTF-8 preedit 문자열을 받는다. `null`이면 preedit를 지운다.
  - 주석(`src/Surface.zig:2700-2706`)에 따르면 코어는 `keyCallback`/`charCallback`에서 preedit를 자동으로 지우지 않는다. preedit 상태 추적은 전적으로 apprt 책임이다.
  - 폭이 0인 codepoint는 버린다(`src/Surface.zig:2758`). preedit는 한 줄로만 렌더링된다.
- `Surface.imePoint` / `Surface.imePointScaled(scale)` (`src/Surface.zig:2242`, `src/Surface.zig:2249`)
  - `apprt.IMEPos{ x, y, width, height }`(`src/apprt/structs.zig:30`)를 돌려준다.
  - `x`는 커서 셀의 가로 중앙이고, `y`는 커서 셀의 아래쪽 끝이다. `height`는 셀 높이, `width`는 preedit 폭이다. 모든 값은 `scale`로 나눈 값이다.
  - 스크롤로 커서가 화면 밖에 있을 때의 처리는 아직 TODO다(`src/Surface.zig:2255`).
- `input.KeyEvent.composing` (`src/input/key.zig:38`)
  - 조합 중인 키 이벤트를 표시한다.
  - 인코더는 `composing`인 키를 PTY로 보내지 않는다. 예외는 kitty protocol의 순수 modifier다(`src/input/key_encode.zig:178-179`, `:356-357`, `:425`).

기존 apprt의 연결 방식은 다음과 같다.

- GTK apprt는 `GtkIMContext`의 preedit-changed/commit 신호를 이 계약에 연결한다(`src/apprt/gtk/class/surface.zig:3336`, `:3377`, `:3394`).
- GTK apprt는 `imePointScaled` 결과를 `gtk_im_context_set_cursor_location`에 넘긴다. 이때 rect의 top은 `y - height`로 계산한다(`src/apprt/gtk/class/surface.zig:3296-3320`).
- 한글 IME에는 "음절 commit 직후 다음 음절 preedit가 바로 이어지는" 순서 문제가 있다. GTK 쪽 주석이 fcitx5-hangul의 사례로 이를 설명한다(`src/apprt/gtk/class/surface.zig:3342-3348`).
- macOS는 `ghostty_surface_preedit`/`ghostty_surface_ime_point` C API로 같은 계약을 쓴다(`src/apprt/embedded.zig:2271`, `:2342`).

Win32에서도 결국 다음 세 이벤트만 코어에 전달하면 된다.

- preedit 문자열
- 확정(commit) 문자열
- 커서 사각형

## 2. 두 API의 성격

### IMM32

- IMM은 앱이 IME와 통신하는 Win32 API다.
- 조합 상태가 바뀌면 `WM_IME_COMPOSITION`이 오고, 앱은 `ImmGetCompositionString`으로 문자열을 읽는다. lParam의 `GCS_*` 플래그가 무엇이 바뀌었는지 알려준다.
- GCS 값이 하나도 없으면 조합이 취소된 것이다. 이 경우 앱은 자신이 그린 조합 문자열을 지워야 한다.
  - 출처: [WM_IME_COMPOSITION](https://learn.microsoft.com/en-us/windows/win32/intl/wm-ime-composition)
- 앱이 조합 창을 직접 그리려면 `WM_IME_SETCONTEXT`에서 `ISC_SHOWUICOMPOSITIONWINDOW`를 지운 뒤 `DefWindowProc`에 넘긴다.
  - 출처: [WM_IME_SETCONTEXT](https://learn.microsoft.com/en-us/windows/win32/intl/wm-ime-setcontext)
- 후보 창 위치는 `ImmSetCandidateWindow(CANDIDATEFORM)`으로 지정한다. `CFS_EXCLUDE`는 "rcArea 영역을 피해서" 후보 창을 놓는다.
  - 출처: [ImmSetCandidateWindow](https://learn.microsoft.com/en-us/windows/win32/api/imm/nf-imm-immsetcandidatewindow), [CANDIDATEFORM](https://learn.microsoft.com/en-us/windows/win32/api/imm/ns-imm-candidateform)
- 포커스를 잃을 때나 마우스로 클릭할 때 조합을 강제로 확정하거나 취소하려면 `ImmNotifyIME(NI_COMPOSITIONSTR, CPS_COMPLETE | CPS_CANCEL)`을 쓴다.
  - 출처: [ImmNotifyIME](https://learn.microsoft.com/en-us/windows/win32/api/imm/nf-imm-immnotifyime)

### TSF

- TSF는 COM 기반 텍스트 입력 프레임워크다. 대상 독자는 "COM programmers using the C/C++"로 명시되어 있다.
  - 출처: [Text Services Framework](https://learn.microsoft.com/en-us/windows/win32/tsf/text-services-framework)
- 앱은 다음 순서로 문서 모델을 TSF에 노출해야 한다.
  1. `ITfThreadMgr(Ex)`를 활성화한다.
  2. `ITfDocumentMgr`/`ITfContext`를 만든다.
  3. `ITfContextOwner`, `ITfContextOwnerCompositionSink`, `ITfTextEditSink` 등을 구현한다.
  4. edit session(`ITfEditSession`) 안에서 range와 property를 읽는다.
- 후보 창 위치는 앱이 구현한 `ITfContextOwner::GetTextExt`에서 **화면 좌표**의 사각형으로 돌려준다.
  - 출처: [ITfContextOwner::GetTextExt](https://learn.microsoft.com/en-us/windows/win32/api/msctf/nf-msctf-itfcontextowner-gettextext)

### 한글 IME 호환성: 모든 IME는 TSF, IMM32 앱은 CUAS 경유

- Microsoft의 IME 개발 요구사항 문서는 IME를 TSF로 구현하라고 하며, 이렇게 쓴다.
  > "Now the system blocks IMEs that are implemented by using Input Method Manager (IMM32)."
  - 출처: [Input Method Editor (IME) requirements](https://learn.microsoft.com/en-us/windows/apps/design/input/input-method-editor-requirements)
- 따라서 Windows 10/11의 Microsoft 한글 IME는 TSF TIP다.
- IMM32 앱은 CUAS(Cicero Unaware Application Support)라는 IMM32 에뮬레이션 계층을 통해 이 TIP를 쓴다. Microsoft는 CUAS를 별도 문서로 공개하지 않는다. 다만 Windows Terminal 소스의 Microsoft 개발자 주석이 이를 명시한다.
  > "it enables CUAS, the Cicero Unaware Application Support, which is an emulation layer that fakes IMM32. Cicero is the internal code name for TSF."
  - 출처: [`src/tsf/Implementation.cpp:363-367`](https://github.com/microsoft/terminal/blob/296816d52f92b1180df5502ecffc8d14a0d61a91/src/tsf/Implementation.cpp#L363-L367)
- Windows 11의 새 Microsoft IME에는 "이전 버전의 Microsoft IME 사용" 호환성 토글이 있다. Microsoft는 이를 장기 사용을 권하지 않는 임시 우회책으로 설명한다. 한글 IME는 Windows 11 Insider 22454에서 새 버전이 배포되었다.
  - 출처: [Revert to a previous version of an IME](https://support.microsoft.com/en-us/windows/revert-to-a-previous-version-of-an-input-method-editor-ime-adcc9caa-17cb-44d8-b46e-f5b473b4dd77), [Windows 11 Insider Preview Build 22454](https://blogs.windows.com/windows-insider/2021/09/09/announcing-windows-11-insider-preview-build-22454/)
- **추론**: 어느 API를 고르든 실제 IME는 같은 TSF TIP다. 차이는 앱이 TIP를 IMM32 에뮬레이션으로 보느냐, TSF 문서 모델로 직접 보느냐뿐이다. 새/구 한글 IME 각각에서 IMM32 경로의 동작은 실기 테스트로 확인해야 한다(아래 "열린 질문").

## 3. 기준별 비교

| 기준 | IMM32 | TSF |
| --- | --- | --- |
| MS 한글 IME 호환성 | CUAS를 거쳐 동작한다. winit, WezTerm, SDL 등 다수 앱이 이 경로를 쓴다. 한글 IME 특유의 메시지 순서 문제가 알려져 있으며, 앱 쪽에서 방어해야 한다(아래). | IME를 직접 쓴다. 단, 터미널처럼 확정 문자열을 되돌릴 수 없는 앱은 `TS_SS_TRANSITORY`를 켜야 하고, 그러면 CUAS 경로가 다시 켜진다(Windows Terminal 주석). |
| preedit 처리 | `GCS_COMPSTR` = preedit, `GCS_RESULTSTR` = commit, lParam 0 = 취소. `preeditCallback`에 바로 대응한다. | `GUID_PROP_COMPOSING` property로 range를 순회해 확정분과 조합분을 나눠야 한다. edit session은 비동기(`TF_ES_ASYNC`)로만 안정적으로 동작한다고 WT가 기록했다. |
| 후보 창 위치 | `ImmSetCandidateWindow`(+ `ImmSetCompositionWindow`)에 클라이언트 좌표로 push한다. `CFS_EXCLUDE`로 커서 셀을 피한다. | `GetTextExt`가 화면 좌표를 pull 방식으로 돌려준다. 최대화 시 좌표 오차 같은 버그가 WT에도 있었다(GH#20318 주석). |
| 구현 난이도(Zig) | 일반 Win32 함수 약 6개와 메시지 4개면 된다. `imm32.lib` 링크만 추가한다. | COM vtable 5-6개를 수작업으로 구현해야 한다(`IUnknown` 참조 계수, `ITfContextOwner`, `ITfContextOwnerCompositionSink`, `ITfTextEditSink`, `ITfEditSession`, 필요하면 `ITfInputScope`). COM 초기화와 스레드 제약도 따른다. Zig std에는 TSF 바인딩이 없다. |
| 잃는 기능 | 한글 재변환(이미 확정된 글자의 한자 재변환), UILess 후보 창 직접 렌더링, 터치 키보드 자동 호출, InputScope 힌트 | 없음. 다만 WT 방식(transitory)으로는 재변환도 잃는다. |

### IMM32에서 알려진 한글 IME 메시지 순서 문제

- winit 주석: "Windows Hangul IME sends WM_IME_COMPOSITION after WM_IME_ENDCOMPOSITION". 그래서 winit은 `WM_IME_ENDCOMPOSITION` 시점에 preedit 상태였으면 `GCS_RESULTSTR`을 다시 읽어 commit한다.
  - 출처: [`winit-win32/src/event_loop.rs:1737-1738`](https://github.com/rust-windowing/winit/blob/2df38fc9cea247a62b624cf02e0b73e23ede103b/winit-win32/src/event_loop.rs#L1737-L1738), [`:1783-1790`](https://github.com/rust-windowing/winit/blob/2df38fc9cea247a62b624cf02e0b73e23ede103b/winit-win32/src/event_loop.rs#L1783-L1790)
- 한 `WM_IME_COMPOSITION`에 `GCS_RESULTSTR`과 `GCS_COMPSTR`이 함께 올 수 있다. 예를 들어 "gksk"를 입력하면 "한" 확정과 "나" preedit가 한 메시지에 온다.
  - winit은 결과 문자열을 먼저 commit하고, 그다음 preedit를 갱신한다.
  - 출처: [`winit-win32/src/event_loop.rs:1749-1770`](https://github.com/rust-windowing/winit/blob/2df38fc9cea247a62b624cf02e0b73e23ede103b/winit-win32/src/event_loop.rs#L1749-L1770)
  - 반면 WezTerm은 `GCS_RESULTSTR`이 있으면 확정만 처리하고 같은 메시지의 `GCS_COMPSTR`은 읽지 않는다([`window/src/os/windows/window.rs:2155-2190`](https://github.com/wezterm/wezterm/blob/d3ea91de7c80dbf1d4833c1e636ca4c9efe42630/window/src/os/windows/window.rs#L2155-L2190)). Ghostty는 winit 순서를 따르는 것이 안전하다.
- Windows Terminal의 TSF 주석에 따르면, `TF_TMAE_CONSOLE` 없이 TSF를 쓰면 한글 IME가 "single character composition"(interim character) 모드로 동작한다. 이 모드에서는 "gksks"가 "하나ㄴ"처럼 잘못 확정된다. WT는 이를 막으려고 TSF에 IMM-style 플래그를 일부러 준다.
  - 출처: [`src/tsf/Implementation.cpp:44-53`](https://github.com/microsoft/terminal/blob/296816d52f92b1180df5502ecffc8d14a0d61a91/src/tsf/Implementation.cpp#L44-L53)
  - 즉, TSF를 직접 쓰면 한글에서 오히려 함정이 하나 더 생긴다.
- 조합 중 키 처리
  - IMM32에서는 IME가 처리하는 키가 `WM_KEYDOWN(VK_PROCESSKEY)`로 온다. WezTerm은 이 키를 `TranslateMessage`에 넘겨 IME를 진행시키고 PTY로는 보내지 않는다.
    - 출처: [`window/src/os/windows/window.rs:2514`, `:2546-2563`](https://github.com/wezterm/wezterm/blob/d3ea91de7c80dbf1d4833c1e636ca4c9efe42630/window/src/os/windows/window.rs#L2546-L2563)
  - Ghostty에서는 이 키를 `composing = true`인 `KeyEvent`로 코어에 넘기면 인코더가 알아서 버린다(`src/input/key_encode.zig:356-357`).

## 4. 다른 프로젝트 조사

### Windows Terminal: TSF (conhost에서 가져온 자체 구현)

- `Microsoft::Console::TSF::Implementation`이 `ITfContextOwner`, `ITfContextOwnerCompositionSink`, `ITfTextEditSink`를 구현한다.
  - 출처: [`src/tsf/Implementation.h`](https://github.com/microsoft/terminal/blob/296816d52f92b1180df5502ecffc8d14a0d61a91/src/tsf/Implementation.h)
- 초기화 순서: `CLSID_TF_ThreadMgr` → `ActivateEx` → `CreateDocumentMgr` → `CreateContext` → `AdviseSink` → `Push`.
  - 출처: [`src/tsf/Implementation.cpp:80-100`](https://github.com/microsoft/terminal/blob/296816d52f92b1180df5502ecffc8d14a0d61a91/src/tsf/Implementation.cpp#L80-L100)
- `GetStatus`에서 `TS_SS_TRANSITORY | TS_SS_NOHIDDENTEXT`를 돌려준다.
  - 출처: [`src/tsf/Implementation.cpp:345-378`](https://github.com/microsoft/terminal/blob/296816d52f92b1180df5502ecffc8d14a0d61a91/src/tsf/Implementation.cpp#L345-L378)
  - 확정된 텍스트는 셸에 이미 보냈으므로 되돌릴 수 없다. 그래서 non-transitory context가 요구하는 "이전 내용 접근"을 제공할 수 없다는 것이 이유다.
  - 그 결과 CUAS가 켜지고 "Korean reconversion primarily"를 잃는다고 적혀 있다. 같은 이유로 WinRT `CoreTextServices`도 쓸 수 없다고 한다.
- 후보 창 위치: `GetTextExt`는 provider의 커서 사각형(화면 좌표)을 돌려준다([`src/tsf/Implementation.cpp:314-329`](https://github.com/microsoft/terminal/blob/296816d52f92b1180df5502ecffc8d14a0d61a91/src/tsf/Implementation.cpp#L314-L329)). TermControl은 `ClientToScreen`으로 이를 계산한다([`src/cascadia/TerminalControl/TermControl.cpp:199-215`](https://github.com/microsoft/terminal/blob/296816d52f92b1180df5502ecffc8d14a0d61a91/src/cascadia/TerminalControl/TermControl.cpp#L199-L215)).
- preedit와 commit 분리: edit session에서 `GUID_PROP_COMPOSING`/`GUID_PROP_ATTRIBUTE` range를 순회한다. 문서 앞쪽의 비조합 구간만 확정으로 처리한다.
  - 출처: [`src/tsf/Implementation.cpp:593-688`](https://github.com/microsoft/terminal/blob/296816d52f92b1180df5502ecffc8d14a0d61a91/src/tsf/Implementation.cpp#L593-L688)
- 왜 TSF인가: WinUI의 TSF는 "Windows.UI.Input.InputSite.WindowClass"라는 별도 창에서 동작한다. WT는 그 HWND를 찾아 포커스를 가져와야 한다.
  - 출처: [`TermControl.cpp:175-189`](https://github.com/microsoft/terminal/blob/296816d52f92b1180df5502ecffc8d14a0d61a91/src/cascadia/TerminalControl/TermControl.cpp#L175-L189)
  - 즉, WT는 XAML Islands 구조 때문에 자기 창 프로시저로 `WM_IME_*`를 받는 고전 IMM32 모델을 쓰기 어렵다.
- 추가 방어 코드: 조합 중에는 키를 PTY로 보내지 않는다. 조합이 끝나면 대기 중인 확정 문자열을 먼저 flush한다(GH#20244).
  - 출처: [`TermControl.cpp:1772-1802`](https://github.com/microsoft/terminal/blob/296816d52f92b1180df5502ecffc8d14a0d61a91/src/cascadia/TerminalControl/TermControl.cpp#L1772-L1802)
  - Ghostty도 IMM32로 같은 순서(확정 문자열 → 다음 키)를 지켜야 한다.

### Alacritty (winit): IMM32

- Alacritty는 `winit = 0.30.9`를 쓴다(`alacritty/Cargo.toml`).
- winit의 Windows IME는 v0.30.9와 main 모두 IMM32다.
  - 사용 함수: `ImmGetContext`, `ImmGetCompositionStringW`(`GCS_COMPSTR`/`GCS_RESULTSTR`/`GCS_CURSORPOS`/`GCS_COMPATTR`), `ImmSetCandidateWindow(CFS_EXCLUDE)`, `ImmSetCompositionWindow(CFS_POINT)`, `ImmAssociateContextEx`
  - 출처: [`winit-win32/src/ime.rs`](https://github.com/rust-windowing/winit/blob/2df38fc9cea247a62b624cf02e0b73e23ede103b/winit-win32/src/ime.rs), v0.30.9의 `src/platform_impl/windows/ime.rs:8-9`
- `WM_IME_SETCONTEXT`에서 `ISC_SHOWUICOMPOSITIONWINDOW`를 지워 시스템 조합 창을 숨긴다.
- `WM_IME_COMPOSITION`은 `DefWindowProc`에 넘기지 않는다.
  - 출처: [`event_loop.rs:1773-1774`, `:1800-1804`](https://github.com/rust-windowing/winit/blob/2df38fc9cea247a62b624cf02e0b73e23ede103b/winit-win32/src/event_loop.rs#L1800-L1804)

### WezTerm: IMM32

- 사용 함수: `ImmGetContext`, `ImmGetCompositionStringW`, `ImmSetCandidateWindow(CFS_EXCLUDE)`, `ImmSetCompositionWindow(CFS_POINT)`
  - 출처: [`window/src/os/windows/window.rs:2001-2075`](https://github.com/wezterm/wezterm/blob/d3ea91de7c80dbf1d4833c1e636ca4c9efe42630/window/src/os/windows/window.rs#L2001-L2075)
- `ime_preedit_rendering` 설정으로 preedit를 직접 그리거나(Builtin) 시스템 조합 창에 맡긴다(System).
  - 출처: [`window.rs:672-677`, `:2086-2108`](https://github.com/wezterm/wezterm/blob/d3ea91de7c80dbf1d4833c1e636ca4c9efe42630/window/src/os/windows/window.rs#L2086-L2108)

### 참고: SDL3도 IMM32

- `src/video/windows/SDL_windowskeyboard.c`는 `ImmGetCompositionStringW`, `ImmSetCandidateWindow`, `WM_IME_COMPOSITION`을 쓴다(libsdl-org/SDL main).

## 5. IMM32 기반 MVP 구현 스케치

모든 코드는 `src/apprt/win32` 안에 두며, 다른 플랫폼 코드는 바꾸지 않는다.

1. `WM_IME_SETCONTEXT`: lParam에서 `ISC_SHOWUICOMPOSITIONWINDOW`를 지운 뒤 `DefWindowProcW`에 넘긴다. preedit는 Ghostty 렌더러가 그린다.
2. `WM_IME_STARTCOMPOSITION`: composing 상태로 들어가고 후보 창 위치를 갱신한다.
3. `WM_IME_COMPOSITION`: 다음 순서로 처리한 뒤 0을 반환한다(`DefWindowProc`에 넘기지 않음).
   1. `GCS_RESULTSTR`이 있으면 UTF-16을 UTF-8로 바꿔 commit한다. 경로는 GTK `imCommit`과 같게, 텍스트가 담긴 비조합 `KeyEvent` 또는 `textCallback`을 쓴다.
   2. `GCS_COMPSTR`이 있으면 `preeditCallback(utf8)`을 호출한다. 문자열이 비었으면 `preeditCallback(null)`을 호출한다.
   3. lParam이 0이면 `preeditCallback(null)`을 호출한다.
4. `WM_IME_ENDCOMPOSITION`: 아직 preedit 상태면 `GCS_RESULTSTR`을 한 번 더 확인한다(winit의 한글 IME 우회). 그다음 `preeditCallback(null)`을 호출한다.
5. `WM_KEYDOWN(VK_PROCESSKEY)`: `TranslateMessage`를 거치게 한다. 코어에는 `composing = true`인 이벤트만 넘긴다.
6. 후보 창 위치
   - 커서 이동, 렌더, preedit 변경, 리사이즈, DPI 변경 때 `imePointScaled(.{ .x = 1, .y = 1 })`를 호출한다. per-monitor DPI aware 창의 클라이언트 좌표는 물리 픽셀이므로 scale은 1이다.
   - 사각형 `[x, y - height, x + 1, y]`를 `ImmSetCandidateWindow(CFS_EXCLUDE)`와 `ImmSetCompositionWindow(CFS_POINT)`에 넘긴다. GTK 계산식(`src/apprt/gtk/class/surface.zig:3309-3319`)과 같다.
7. 포커스를 잃거나 마우스로 누를 때 `ImmNotifyIME(himc, NI_COMPOSITIONSTR, CPS_COMPLETE, 0)`으로 조합을 확정한다.
8. 빌드: `imm32` 시스템 라이브러리를 링크한다.

TSF 전환을 대비해, 위 처리는 "preedit/commit/cursor-rect" 세 가지 출력만 갖는 `ime.zig` 모듈 하나로 감싼다. 나중에 `ITfContextOwner` 기반 구현으로 바꿔도 창 프로시저 외부는 바뀌지 않는다.

## 권고

**IMM32를 채택한다.** TSF는 MVP 범위에서 제외하고 후속 이슈로 남긴다. 아래 중 하나가 필요해지면 TSF를 재검토한다.

- 한글 재변환이나 UILess 후보 창
- 터치 키보드 연동
- InputScope 힌트(예: 비밀번호 입력 시 영문 고정)
- IMM32/CUAS 경로에서 고칠 수 없는 Microsoft 한글 IME 버그

TSF로 가더라도 터미널 특성상 Windows Terminal처럼 `TS_SS_TRANSITORY`를 써야 할 가능성이 크다. 따라서 IME 동작 자체보다 터치 키보드와 InputScope가 실익이다.

## 열린 질문

1. **실기 검증 필요**: 새 Microsoft 한글 IME(Windows 11)와 Windows 10 1809의 한글 IME에서 확인할 항목:
   - "gksks" → "하난" 입력이 올바르게 동작하는지
   - 조합 중 Space/Enter/방향키 순서가 맞는지
   - 한자 키 후보 창이 `ImmSetCandidateWindow` 위치를 따르는지
   - "이전 버전" 토글을 켰을 때 동작이 다른지

   1차 문서로는 CUAS 동작을 확인할 수 없었다. Microsoft는 CUAS를 공개 문서화하지 않는다.
2. Chromium의 "MS Korean IME가 조합 중 Space에서 비정상 IME 메시지를 보낸다" 이슈(issues.chromium.org/41280204)는 로그인 없이 본문을 읽을 수 없어 확인하지 못했다.
3. upstream Ghostty가 Windows IME 방식에 선호를 가지고 있는지는 확인하지 못했다.
