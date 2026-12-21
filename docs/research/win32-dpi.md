# 모니터별 DPI(Per-Monitor v2) 변경 처리 방식

- Ticket: https://github.com/yeongkyo1997/ghostty/issues/14
- 기준: `win32-port` (`08af910d6`)
- 환경: Windows 11 build 26300, Zig 0.17.0 (`C:\Users\windm\tools\zig-x86_64-windows-0.17.0`), MSVC 14.52, 모니터 2대(둘 다 125%, 120 DPI)
- 범위: DPI 인지 선언, content scale 계산과 코어 통지 시점, `WM_DPICHANGED` 처리 순서, `WM_GETDPISCALEDSIZE` 사용 여부, 네이티브 프레임·다크 타이틀바와의 관계

## 질문

Win32 apprt는 DPI를 어떻게 코어에 알리고, 모니터를 옮기거나 배율을 바꿀 때 무엇을 어떤 순서로 처리할까?

## 요약

- **권장: 매니페스트(PerMonitorV2)만 쓰고 런타임 호출은 하지 않는다. content scale은 `dpi / 96` 을 Surface 필드에 캐시한다. `WM_DPICHANGED` 에서 (1) 캐시 갱신 → (2) `contentScaleCallback` → (3) 제안 사각형으로 `SetWindowPos` 순서로 처리하고, (3)이 동기로 보내는 `WM_SIZE` 에서 `sizeCallback` 을 부른다. `WM_GETDPISCALEDSIZE` 는 처리하지 않는다.**
- 매니페스트는 이미 충분하다. 같은 `.rc` 를 `addWin32ResourceFile` 로 넣은 프로브는 시작부터 PMv2였고, 이후 `SetProcessDpiAwarenessContext(PMv2)` 는 `ERROR_ACCESS_DENIED` (5)로 실패했다 (실측). 매니페스트를 뺀 대조군은 DPI unaware였다.
- 순서는 코어가 정해 준다. `contentScaleCallback` 은 폰트 grid를 다시 만들고 셀 크기·padding을 갱신한 뒤 **기존 화면 크기로** `resize` 를 한 번 부른다. 그다음 `sizeCallback` 이 새 픽셀 크기를 반영한다. macOS와 GTK apprt도 같은 순서(scale 먼저, size 나중)다. 두 번의 pty resize는 IO 스레드가 25 ms 동안 하나로 합친다.
- 렌더 스레드에 apprt가 따로 할 일은 없다. 폰트 grid와 화면 크기는 코어가 렌더러 mailbox로 보낸다.
- 네이티브 프레임은 PMv2가 자동으로 DPI에 맞춰 그린다. `DWMWA_USE_IMMERSIVE_DARK_MODE` 는 창 속성이라 DPI 변경 때 다시 설정할 근거가 없다. 다만 실제 DPI 변경 상황은 이 PC에서 만들 수 없어 실측하지 못했다.

## 1. DPI 인지 선언: 매니페스트로 충분하다

### 1.1 현재 선언

`dist/windows/ghostty.manifest` 는 두 요소를 함께 쓴다.

```xml
<dpiAware xmlns="http://schemas.microsoft.com/SMI/2005/WindowsSettings">true/pm</dpiAware>
<dpiAwareness xmlns="http://schemas.microsoft.com/SMI/2016/WindowsSettings">PerMonitorV2</dpiAwareness>
```

`dist/windows/ghostty.rc` 가 이 파일을 `RT_MANIFEST 24` (ID 1)로 넣고, `src/build/GhosttyExe.zig:44-50` 의 Windows 분기가 `exe.root_module.addWin32ResourceFile` 로 링크한다.

[Setting the default DPI awareness for a process](https://learn.microsoft.com/en-us/windows/win32/hidpi/setting-the-default-dpi-awareness-for-a-process):

- "We recommended that you specify the default process DPI awareness via a manifest setting. While specifying the default via API is supported, it is not recommended."
- "On Windows 10, version 1607, and on, the <dpiAware> setting is ignored if the <dpiAwareness> element is present." 목표인 1809+에서는 `dpiAwareness` 만 의미가 있다. `true/pm` 은 1607 미만의 대비책이라 지워도 되고 남겨도 해가 없다.
- PMv2는 `<dpiAware>` 로는 "Not supported" 이고 `<dpiAwareness>PerMonitorV2</dpiAwareness>` 로만 지정한다.

[DPI_AWARENESS_CONTEXT](https://learn.microsoft.com/en-us/windows/win32/hidpi/dpi-awareness-context): PMv2는 "made available in the Creators Update of Windows 10 (also known as version 1703)". 1809는 이보다 새롭다.

### 1.2 런타임 호출은 하지 않는다

[SetProcessDpiAwarenessContext](https://learn.microsoft.com/en-us/windows/win32/api/winuser/nf-winuser-setprocessdpiawarenesscontext):

- "It is recommended that you set the process-default DPI awareness via application manifest, not an API call. ... Setting the process-default DPI awareness via API call can lead to unexpected application behavior."
- "**ERROR_ACCESS_DENIED** if the default API awareness mode for the process has already been set (via a previous API call or within the application manifest)."

매니페스트가 있으면 호출은 항상 실패하므로 넣을 이유가 없다. 매니페스트가 빠진 빌드를 감지하고 싶다면, 호출하지 말고 시작 시 `AreDpiAwarenessContextsEqual(GetThreadDpiAwarenessContext(), DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2)` 가 거짓일 때 `log.warn` 하는 정도면 된다.

### 1.3 실측

프로브: C 한 파일 + `build.zig`. ghostty와 같은 방식(`addWin32ResourceFile`, `exe.subsystem = .windows`, `exe.entry = mainCRTStartup`, 타깃 `x86_64-windows-msvc`)으로 빌드했고, `.rc` 에는 ghostty.rc의 매니페스트 줄과 같은 `RT_MANIFEST 24 "ghostty.manifest"` 만 남겼다. 매니페스트 파일은 저장소의 것을 그대로 복사했다.

| 항목 | 매니페스트 있음 | 매니페스트 없음(대조군) |
| --- | --- | --- |
| `GetAwarenessFromDpiAwarenessContext(GetThreadDpiAwarenessContext())` | 2 (per monitor) | 0 (unaware) |
| PMv2 context와 같음 | 1 | 0 |
| `GetProcessDpiAwareness` | 2 | 0 |
| `SetProcessDpiAwarenessContext(PMv2)` | FALSE, `GetLastError` = 5 | TRUE |
| 창 생성 후 `GetDpiForWindow` | 120 | 120 (런타임 호출로 PMv2가 된 뒤) |

## 2. content scale 계산과 코어 통지 시점

### 2.1 값

- `apprt.ContentScale` 은 "the ratio between the current DPI and the platform's default DPI" 다 (`src/apprt/structs.zig:5-11`).
- 코어는 `xdpi = content_scale.x * font.face.default_dpi` 로 폰트 DPI를 만든다 (`src/Surface.zig:511-513`, `3832-3833`). `default_dpi` 는 macOS가 아니면 96이다 (`src/font/face.zig:29`).
- 그래서 `scale = dpi / 96.0` 이면 코어 xdpi는 Windows DPI와 정확히 같다(125% → 120). 포인트→픽셀은 `points * ydpi / 72` (`face.zig:55-58`).
- [WM_DPICHANGED](https://learn.microsoft.com/en-us/windows/win32/hidpi/wm-dpichanged): "The values of the X-axis and the Y-axis are identical for Windows apps." x와 y에 같은 값을 넣는다.
- Windows 배율은 100% 미만이 없으므로 embedded apprt의 `@max(1, ...)` 같은 방어(`src/apprt/embedded.zig:1145-1161`)는 필요 없다.

### 2.2 캐시하고, 통지 전에 갱신한다

`getContentScale` 은 Surface 필드에 캐시한 값을 돌려준다. embedded apprt와 같은 방식이다 (`embedded.zig:824`, `1152-1155`).

**필드는 `contentScaleCallback` 을 부르기 전에 갱신해야 한다.** 코어 `contentScaleCallback` → `setFontSize` → `setCellSize` → `balancePaddingIfNeeded` 가 안에서 다시 `rt_surface.getContentScale()` 을 부르기 때문이다 (`Surface.zig:2548-2551`, `2690-2695`). 갱신이 늦으면 `window-padding-balance` 가 켜졌을 때 padding이 옛 DPI로 계산된다. IME 위치(`imePoint`, `Surface.zig:2242`)도 같은 값을 쓴다.

값의 출처는 생성 시 `GetDpiForWindow(hwnd)`, 변경 시 `WM_DPICHANGED` 의 `LOWORD(wParam)` 이다. `GetDpiForWindow` 는 per-monitor 창이면 "The DPI of the monitor where the window is located" 를 돌려주고 1607부터 있다 ([GetDpiForWindow](https://learn.microsoft.com/en-us/windows/win32/api/winuser/nf-winuser-getdpiforwindow)).

### 2.3 생성 시 순서

코어 `Surface.init` 이 처음부터 `rt_surface.getContentScale()` 을 부른다 (`Surface.zig:511`). 그래서 HWND가 먼저 있어야 한다.

1. `CreateWindowExW` (`WS_VISIBLE` 없이, `CS_OWNDC`). PMv2 창은 만들어진 모니터의 DPI를 바로 갖는다 (실측: 생성 직후 120).
2. `content_scale = GetDpiForWindow(hwnd) / 96`, `size = GetClientRect` 를 필드에 넣는다.
3. 코어 Surface를 초기화한다. 여기서 폰트가 이미 올바른 DPI로 로드되므로 생성 시에는 `contentScaleCallback` 을 따로 부르지 않는다.
4. (후속 `initial_size` 를 구현하면) 받은 픽셀 크기를 `AdjustWindowRectExForDpi(..., GetDpiForWindow(hwnd))` 로 창 크기로 바꿔 `SetWindowPos` 한다. 코어의 크기 값은 물리 픽셀이고 PMv2 창의 좌표도 물리 픽셀이라 변환이 필요 없다.
5. `ShowWindow`.

`CreateWindowExW` 에 넘기는 기본 크기를 고정값으로 정한다면 96 DPI 기준값에 `MulDiv(v, dpi, 96)` 을 곱해야 한다. 창이 생기기 전에는 DPI를 모르므로, 숨긴 상태로 만들고 2번에서 크기를 다시 맞추는 편이 단순하다.

## 3. WM_DPICHANGED 처리 순서

### 3.1 권장 처리

```zig
WM_DPICHANGED => {
    const dpi: u32 = LOWORD(wparam);
    const rect: *const RECT = @ptrFromInt(lparam);
    // (1) 코어가 (2) 안에서 다시 읽으므로 먼저 갱신
    self.content_scale = .{ .x = dpi / 96.0, .y = dpi / 96.0 };
    // (2) 폰트 grid, 셀 크기, padding 갱신. 기존 화면 크기로 resize 1회
    self.core_surface.contentScaleCallback(self.content_scale) catch |err| log.err(...);
    // (3) 제안 사각형 적용. WM_SIZE가 이 호출 안에서 동기로 와서 sizeCallback
    _ = SetWindowPos(hwnd, null, rect.left, rect.top,
        rect.right - rect.left, rect.bottom - rect.top,
        SWP_NOZORDER | SWP_NOACTIVATE);
    return 0;
},
```

(의사 코드. 실제 바인딩 이름은 구현 때 정한다.)

### 3.2 근거

- [WM_DPICHANGED](https://learn.microsoft.com/en-us/windows/win32/hidpi/wm-dpichanged): "In order to handle this message correctly, you will need to resize and reposition your window based on the suggestions provided by *lParam* and using SetWindowPos. If you do not do this, your window will grow or shrink with respect to everything else on the new monitor." 문서 예시도 DPI 의존 자원을 먼저 갱신(`UpdateDpiDependentFontsAndResources()`)하고 그다음 `SetWindowPos` 한다. 반환값은 0.
- `SetWindowPos` 안에서 `WM_SIZE` 가 동기로 온다 (실측: 프로브에서 `SetWindowPos` 호출 안쪽 깊이로 `WM_SIZE type=0 client=882x603` 가 찍혔다). 그래서 (3)이 끝나면 코어는 새 DPI와 새 크기를 모두 안다.
- 코어 `contentScaleCallback` (`Surface.zig:3826-3858`): xdpi/ydpi가 같으면 바로 return 한다. 다르면 `setFontSize` (새 grid를 렌더러 mailbox로 보내고 `setCellSize` 로 IO에 resize), padding 재계산, `resize(self.size.screen)` 순서다. 이 resize는 **옛 화면 크기**를 쓴다.
- 코어 `sizeCallback` (`Surface.zig:2638-2654`): 화면 크기가 같으면 return, 다르면 `resize` 가 IO와 렌더러 mailbox에 새 크기를 보낸다.
- 다른 apprt도 scale을 먼저, size를 나중에 보낸다.
  - macOS `viewDidChangeBackingProperties` : `ghostty_surface_set_content_scale` 다음 `setSurfaceSize` (`macos/Sources/Ghostty/Surface View/SurfaceView_AppKit.swift:914-918`).
  - GTK `renderSurfaceResize` : `contentScaleCallback` 다음 크기가 바뀌었으면 `sizeCallback` (`src/apprt/gtk/class/surface.zig:3598-3610`).

### 3.3 중간 상태와 pty

어느 순서든 코어 API가 scale과 size를 한 번에 받지 않으므로 중간 격자가 한 번 생긴다. scale 먼저면 "새 폰트 + 옛 크기"(격자가 잠깐 작아짐), size 먼저면 "옛 폰트 + 새 크기"(잠깐 커짐)다. 이 중간 격자는 셸에 닿지 않는다. IO 스레드의 `handleResize` 가 마지막 값만 남기고 25 ms 타이머(`Coalesce.min_ms = 25`)가 끝날 때 한 번 적용하기 때문이다 (`src/termio/Thread.zig:31`, `393-409`, `447-452`). 위 처리는 한 메시지 핸들러 안에서 끝나므로 25 ms 안이다. ConPTY에는 `ResizePseudoConsole` 이 한 번 간다 (`src/pty.zig:477`).

scale을 먼저 두는 이유는 같은 순서를 쓰는 기존 apprt(macOS, GTK)와 Microsoft 예시에 맞추기 위해서다. 결과는 어느 순서든 같다. 중간 상태는 메인 스레드의 한 핸들러 안에서만 존재하므로 렌더 스레드가 그 사이에 그려도 최대 한 프레임이고, 터미널 격자 자체는 어차피 coalesce된 resize가 적용될 때 바뀐다.

### 3.4 렌더 스레드

[화면 표시 방식 선택: 메모리 프레임과 렌더러 직접 표시 비교](https://github.com/yeongkyo1997/ghostty/issues/7) 와 [WGL 컨텍스트 경로를 렌더러 GL device에 넣는 방식](https://github.com/yeongkyo1997/ghostty/issues/9) 에서 렌더 스레드가 창 DC에 직접 `SwapBuffers` 하기로 했다. 크기와 폰트 grid는 코어가 렌더러 mailbox(`.font_grid`, `.resize`)로 보낸다 (`Surface.zig:2595-2602`, `2676-2683`). 그래서 DPI 변경 때 apprt가 렌더 스레드에 따로 보낼 것은 없다. 창 크기가 바뀐 뒤 렌더러가 새 크기를 받기 전 한두 프레임이 옛 viewport로 그려질 수 있는데, 이는 일반 리사이즈와 같은 현상이라 DPI 전용 처리를 두지 않는다.

## 4. WM_GETDPISCALEDSIZE: 처리하지 않는다

[WM_GETDPISCALEDSIZE](https://learn.microsoft.com/en-us/windows/win32/hidpi/wm-getdpiscaledsize):

- PMv2 최상위 창에 `WM_DPICHANGED` 보다 먼저 온다. "As linear DPI scaling is the default behavior, this is only useful in scenarios where the window wants to scale non-linearly. If the application responds to this message, the resulting size will be the candidate rectangle sent to WM_DPICHANGED."
- FALSE(또는 `DefWindowProc` 의 0)를 돌려주면 "the default linear DPI scaling will apply". 1703부터 있다.

처리하지 않는 이유:

- Ghostty는 기본적으로 창을 셀 단위로 맞추지 않는다. 셀 단위 리사이즈 설정 `window-step-resize` 는 기본값 false이고 "Currently only supported on macOS" 다 (`src/config/Config.zig:2304-2307`). 셀에 맞지 않는 나머지는 padding(`window-padding-balance`)이 맡는다.
- 셀 격자를 지키는 크기를 계산하려면 **새 DPI에서의 셀 크기**를 DPI가 바뀌기 전에 알아야 한다. 코어에는 상태를 바꾸지 않고 가상의 DPI로 셀 크기를 묻는 API가 없다. `contentScaleCallback` 을 미리 부르면 실제 상태가 바뀐다. 이를 위해 코어를 고치는 것은 MVP 원칙에 어긋난다.
- 선형 스케일이면 셀 크기도 거의 선형으로 바뀌므로 열·행 수는 대개 그대로이고, 반올림으로 1개 정도 달라질 수 있다. 셸은 coalesce된 resize 한 번만 받는다.

나중에 Windows에서 `window-step-resize` 를 지원한다면 `WM_SIZING` 과 함께 이 메시지를 다시 볼 수 있다.

## 5. 네이티브 프레임과 다크 타이틀바

- PMv2의 동작에 "Automatic non-client area (window caption, scroll bars, etc.) DPI scaling by Windows" 가 있다 ([High DPI Desktop Application Development on Windows](https://learn.microsoft.com/en-us/windows/win32/hidpi/high-dpi-desktop-application-development-on-windows)). `DPI_AWARENESS_CONTEXT` 문서도 "Calls to EnableNonClientDpiScaling are unnecessary" 라고 적는다. 네이티브 프레임을 쓰는 MVP는 비클라이언트 영역에 할 일이 없다.
- 비클라이언트 영역은 선형으로 커지지 않는다. 프로브의 `AdjustWindowRectExForDpi(800x600, WS_OVERLAPPEDWINDOW)` 결과는 96 DPI에서 816x639(caption 23), 120에서 818x647(29), 144에서 822x656(34), 192에서 826x671(45)이었다. 그래서 클라이언트 크기를 정할 때는 반드시 해당 DPI로 `AdjustWindowRectExForDpi` 를 쓰고, DPI 없는 `AdjustWindowRectEx` 를 쓰지 않는다. `WM_DPICHANGED` 의 제안 사각형은 창 사각형이므로 그대로 쓰면 된다.
- `DWMWA_USE_IMMERSIVE_DARK_MODE` (20)는 "Allows the window frame for this window to be drawn in dark mode colors" 인 창 단위 속성이다 ([DWMWINDOWATTRIBUTE](https://learn.microsoft.com/en-us/windows/win32/api/dwmapi/ne-dwmapi-dwmwindowattribute)). DPI와 관련된 언급이 없고 DWM이 프레임을 다시 그릴 때 이 값을 쓴다. 따라서 DPI 변경 때 다시 설정하지 않는다. 프로브에서 설정은 성공(`S_OK`)했지만, DPI 변경 후에도 값이 유지되는지는 아래 이유로 실측하지 못했다.
- 문서는 이 속성을 "supported starting with Windows 11 Build 22000" 이라고 적는다. 목표인 Windows 10 1809-21H2에서 다크 타이틀바를 어떻게 켤지는 DPI와 별개 질문이다 (보고의 NEW 참고).

## 6. 좌표 관련 부수 사실

PMv2 창은 "seeing the raw pixels of each display" 이다 (High DPI 문서). 코어 쪽 단위와 맞춰 보면:

- `SurfaceSize` 와 `CursorPos` 는 픽셀 단위다 (`structs.zig:13-27`). `WM_SIZE` 의 클라이언트 크기와 `WM_MOUSEMOVE` 의 클라이언트 좌표를 그대로 넘긴다. GTK는 논리 좌표라 scale을 곱하지만(`gtk/class/surface.zig:1540-1545`) Win32는 곱하지 않는다.
- `imePoint` 는 반대로 content scale로 **나눈** 값을 돌려준다 (`Surface.zig:2242-2245`, "Our sizes are all scaled so we need to send the unscaled values back"). IMM32 후보 창 위치는 클라이언트 물리 좌표이므로 Win32 apprt는 `imePoint` 결과에 scale을 다시 곱하거나 `imePointScaled(.{ .x = 1, .y = 1 })` 를 써야 한다.

## 7. 실측하지 못한 것

이 PC의 모니터 2대가 모두 120 DPI라 실제 `WM_DPICHANGED` 를 일으킬 수 없었다. 배율 설정을 바꾸면 사용자 환경이 바뀌므로 하지 않았다. 프로브는 DPI가 다른 모니터가 있으면 그쪽으로 창을 옮겨 `WM_GETDPISCALEDSIZE` → `WM_DPICHANGED` → (중첩된) `WM_SIZE` 순서와 다크 속성 유지를 기록하도록 만들어 두었다. 구현 후 수동 확인 항목:

1. 설정 > 디스플레이 > 배율을 125% → 150% → 125%로 바꿨을 때 글자 크기가 따라가고 열·행 수가 유지되는지(±1).
2. DPI가 다른 모니터 사이로 창을 끌었을 때 창이 핑퐁 없이 넘어가는지, 셸이 resize를 한 번만 받는지.
3. 다크 타이틀바가 DPI 변경 뒤에도 유지되는지.

## 기각한 안

- **`SetProcessDpiAwarenessContext` 런타임 호출 추가**: 매니페스트가 있으면 항상 `ERROR_ACCESS_DENIED` 로 실패하고(문서, 실측), Microsoft가 매니페스트를 권장한다.
- **`WM_GETDPISCALEDSIZE` 로 셀 격자에 맞춘 크기 반환**: 새 DPI의 셀 크기를 미리 알려면 코어 수정이 필요하고, Ghostty는 Windows에서 셀 단위 리사이즈를 하지 않는다.
- **size 먼저, scale 나중**: 결과는 같지만 기존 apprt·Microsoft 예시와 순서가 달라 얻는 것이 없다.
- **`getContentScale` 에서 매번 `GetDpiForWindow` 호출**: 동작은 하겠지만 코어에 알린 값과 apprt가 돌려주는 값이 어긋날 시점이 생긴다. embedded처럼 캐시해 "코어에 알린 값 = 돌려주는 값" 을 지킨다.

## 출처

- Microsoft Learn: [WM_DPICHANGED](https://learn.microsoft.com/en-us/windows/win32/hidpi/wm-dpichanged), [WM_GETDPISCALEDSIZE](https://learn.microsoft.com/en-us/windows/win32/hidpi/wm-getdpiscaledsize), [SetProcessDpiAwarenessContext](https://learn.microsoft.com/en-us/windows/win32/api/winuser/nf-winuser-setprocessdpiawarenesscontext), [Setting the default DPI awareness for a process](https://learn.microsoft.com/en-us/windows/win32/hidpi/setting-the-default-dpi-awareness-for-a-process), [High DPI Desktop Application Development on Windows](https://learn.microsoft.com/en-us/windows/win32/hidpi/high-dpi-desktop-application-development-on-windows), [DPI_AWARENESS_CONTEXT](https://learn.microsoft.com/en-us/windows/win32/hidpi/dpi-awareness-context), [GetDpiForWindow](https://learn.microsoft.com/en-us/windows/win32/api/winuser/nf-winuser-getdpiforwindow), [AdjustWindowRectExForDpi](https://learn.microsoft.com/en-us/windows/win32/api/winuser/nf-winuser-adjustwindowrectexfordpi), [DWMWINDOWATTRIBUTE](https://learn.microsoft.com/en-us/windows/win32/api/dwmapi/ne-dwmapi-dwmwindowattribute)
- 저장소(`win32-port`): `dist/windows/ghostty.manifest`, `dist/windows/ghostty.rc`, `src/build/GhosttyExe.zig`, `src/Surface.zig`, `src/apprt/structs.zig`, `src/apprt/embedded.zig`, `src/apprt/gtk/class/surface.zig`, `macos/Sources/Ghostty/Surface View/SurfaceView_AppKit.swift`, `src/termio/Thread.zig`, `src/font/face.zig`, `src/config/Config.zig` 
- 프로브: C + `build.zig` (Zig 0.17.0, `x86_64-windows-msvc`). 저장소에는 넣지 않았다.
