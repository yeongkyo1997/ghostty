# 설정 reload와 시스템 다크/라이트 테마 변경을 Win32에서 처리하는 방식

- Ticket: https://github.com/yeongkyo1997/ghostty/issues/17
- 기준 코드: `win32-port` (`08af910d6`)
- 환경: Zig 0.17.0 (`C:\Users\windm\tools\zig-x86_64-windows-0.17.0`), MSVC 14.52, Windows SDK 10.0.26100.0, Windows 11 build 26300 (라이트 모드)
- 범위: `reload_config` / `config_change` 를 Win32 apprt에서 받는 방법, 시스템 다크/라이트 감지와 코어 전달, 다크 타이틀바

## 질문

1. 설정 reload의 트리거는 키 바인딩뿐인가? GTK/macOS에는 어떤 경로가 더 있나? `config_change` 를 받으면 Win32 쪽에서 무엇을 다시 적용하나?
2. 시스템 테마를 `WM_SETTINGCHANGE`(`ImmersiveColorSet`)와 레지스트리 `AppsUseLightTheme` 로 감지한다는 가정이 맞나? 시작 시 초기값은 어떻게 얻고, 코어 `colorSchemeCallback` 은 언제 부르나?
3. `DwmSetWindowAttribute(DWMWA_USE_IMMERSIVE_DARK_MODE)` 로 타이틀바를 바꾸는 방법과 1809에서의 차이.

## 요약

- **reload 트리거**: MVP는 (1) 기본 키 바인딩 `ctrl+shift+,` 과 (2) 코어가 스스로 보내는 soft reload 두 가지만 받는다. GTK/macOS의 나머지 경로(SIGUSR2, 앱 메뉴, 설정 오류 창의 Reload 버튼)는 Windows에 대응물이 없거나 MVP에 UI가 없다. 파일 변경 자동 감지는 어느 플랫폼에도 없다.
- **`reload_config`**: GTK `Action.reloadConfig` 를 그대로 옮긴다. soft면 apprt가 보관한 config, hard면 `Config.load` 후 target에 따라 `App.updateConfig` / `Surface.updateConfig`.
- **`config_change`**: `.app` 이면 config를 clone해 보관하고(soft reload용, pointer는 호출 동안만 유효) 테마 동기화를 예약한다. `.surface` 는 MVP에서 다시 적용할 창 수준 설정이 없다(창 크기는 처음에만 쓰이고, 제목은 `set_title` 로 따로 온다).
- **시스템 테마 감지**: 가정이 맞다. 트리거는 `WM_SETTINGCHANGE` 의 `lParam == "ImmersiveColorSet"` (Microsoft의 Windows Terminal이 같은 방식). 값은 레지스트리 `HKCU\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize\AppsUseLightTheme` (0이면 다크, 없거나 읽기 실패면 라이트). 이 메시지는 잠금, UAC에서도 오므로 캐시한 값과 다를 때만 처리한다.
- **코어 전달**: 시작 시 첫 surface를 만들기 **전에** `App.colorSchemeEvent` 를 부른다(surface는 생성 때 App의 conditional state를 복사한다). 실행 중 변경 때는 GTK처럼 `App.colorSchemeEvent` + 모든 surface의 `colorSchemeCallback`. 코어에 넘기는 값은 OS 값이 아니라 `window-theme` 을 반영한 **유효 scheme** 이다(macOS, GTK와 같은 의미).
- **다크 타이틀바**: `DwmSetWindowAttribute(hwnd, 20, &BOOL, 4)`. 실패가 `E_INVALIDARG` 면 1809-1909용 19로 한 번 더 시도하고, 그래도 실패하면 무시(외형 문제일 뿐). 실측: Windows 11에서 TRUE를 주면 시스템이 라이트여도 타이틀바가 다크가 되고, 보이는 창에서 바꿔도 `SWP_FRAMECHANGED` 없이 400 ms 안에 다시 그려진다.
- **기각**: WinRT `UISettings` (문서화된 방법이지만 COM/WinRT 초기화와 vtable 손작성이 필요하고, 첫 활성화 4.9 ms, Zig 0.17 GNU 타깃은 `runtimeobject` import lib이 없어 링크 실패), `RegNotifyChangeKeyValue` 감시, SIGUSR2 대체 IPC, 설정 파일 자동 감시.

## 1. 설정 reload 트리거

### 1.1 업스트림 경로

| 경로 | GTK | macOS | 근거 |
| --- | --- | --- | --- |
| 키 바인딩 `reload_config` (기본 `ctrl+shift+,`, macOS는 `cmd+shift+,`) | 예 | 예 | `src/config/Config.zig:6740-6744` (`inputpkg.ctrlOrSuper`), 코어가 `App.performAction` 에서 `rt_app.performAction(.app, .reload_config, .{})` (`src/App.zig:442`) |
| 앱 메뉴 항목 | `app.reload-config` (`application.zig:1792-1801`) | 메뉴 `reloadConfig` (`AppDelegate.swift:1045-1046`) | |
| SIGUSR2 | `handleSigusr2` (`application.zig:1597-1615`) | `DispatchSource` (`AppDelegate.swift:610-633`) | |
| 설정 오류 창의 Reload 버튼 | `handleReloadConfig` (`application.zig:1677-1695`) | `ConfigurationErrorsView.swift:50-61` | |
| 코어의 soft reload (테마 변경) | 예 | 예 | `App.colorSchemeEvent` (`src/App.zig:396-419`), `Surface.notifyConfigConditionalState` (`src/Surface.zig:1818-1826`) |
| 설정 파일 변경 자동 감지 | 없음 | 없음 | `src` 전체에서 inotify/파일 감시 코드 없음 (`rg`) |

IPC(`src/apprt/ipc.zig`)에는 `new_window` 하나뿐이고 reload는 없다.

### 1.2 Win32 MVP

- **받는 것**: 키 바인딩(코어가 처리하므로 apprt는 `reload_config` action만 구현하면 된다), 코어 soft reload.
- **받지 않는 것**: SIGUSR2(Windows에 없음. 대체 IPC는 범위 밖), 앱 메뉴(MVP에 메뉴 없음), 설정 오류 창(MVP에 없음. 진단은 로그로).
- 원하면 나중에 창의 시스템 메뉴(`GetSystemMenu` + `WM_SYSCOMMAND`)에 "Reload Configuration" 항목을 붙일 수 있지만 MVP에는 넣지 않는다.

## 2. `reload_config` 와 `config_change`

### 2.1 코어 계약

- `reload_config`: "The configuration should be passed to updateConfig either at the app or surface level depending on the target." `ReloadConfig.soft`: "the configuration doesn't need to be read off disk, but libghostty needs the full config again so call updateConfig with it." (`src/apprt/action.zig:280-282`, `:932-937`)
- `config_change`: "The pointer is only valid for the duration of the action and should not be stored. ... The apprt should copy any data it needs" (`src/apprt/action.zig:284-296`).
- `App.updateConfig`: "This can only be called from the main thread. The caller owns the config memory. The memory can be freed immediately when this returns." 모든 surface에 `change_config` 를 보낸 뒤, App의 conditional state를 적용한 config로 `config_change(.app)` 를 부른다 (`src/App.zig:175-206`).
- `Surface.updateConfig`: 렌더러, termio에 새 config를 보내고, `title` 이 있으면 `set_title`, 마지막에 `config_change(.surface)` (`src/Surface.zig:1831-1935`).
- 업스트림 분류([apprt action을 MVP 필수, 무시, 범위 밖으로 분류](https://github.com/yeongkyo1997/ghostty/issues/6))에서 이미 이 둘을 한 쌍의 필수 action으로 정했다: soft reload가 쓸 "현재 config" 를 apprt가 보관하는 유일한 경로가 `config_change(.app)` 이다.

### 2.2 GTK 구현 (옮길 대상)

- `reloadConfig` (`application.zig:2836-2875`): soft면 보관 config에 ref, hard면 `CoreConfig.load(alloc)`(`Config.zig:4085-4100`, `finalize` 포함) 후 GObject로 감싼다. target `.app` 이면 `core().updateConfig(rt, cfg)`, `.surface` 면 `core.updateConfig(cfg)`. systemd 알림은 Linux 전용이라 뺀다.
- `configChange` (`application.zig:2248-2265`): config를 clone. `.surface` 는 surface에 저장, `.app` 은 앱에 저장하고 `syncStyleManager`.

### 2.3 Win32 설계

```zig
// App (src/apprt/win32/App.zig)
config: configpkg.Config,          // config_change(.app) 에서 받은 것의 clone
system_scheme: apprt.ColorScheme,  // 레지스트리 캐시
effective_scheme: apprt.ColorScheme,

.reload_config => {
    // soft: &self.config 를 그대로 넘긴다. hard: Config.load 후 넘기고 defer deinit.
    // target .app => core_app.updateConfig(self, cfg)
    // target .surface => core_surface.updateConfig(cfg)
    // 실패하면 log.warn 하고 기존 config 유지 (GTK와 같음)
},
.config_change => switch (target) {
    .app => { self.config.deinit(); self.config = try value.config.clone(alloc); postThemeSync(); },
    .surface => {}, // MVP에서 다시 적용할 창 수준 설정 없음
},
```

- `config_change(.app)` 안에서 `colorSchemeEvent` 를 바로 부르면 `updateConfig` 안에서 다시 `reload_config` 가 중첩된다. 그래서 `PostMessageW(hwnd, WM_APP_THEME_SYNC)` 로 미루고, 메시지 루프에서 처리한다. `WM_SETTINGCHANGE` 도 같은 메시지로 모은다(3.3절).
- hard reload의 진단(`config._diagnostics`)은 MVP에서 `log.warn` 만 한다. GTK는 창을 띄운다(`showConfigErrorsDialog`).
- `config_change(.surface)` 에서 다시 적용할 것을 따져 본 결과:
  - 창 크기: `window-width`/`window-height` 는 "only used for the initial size" (`Config.zig:2232-2235`). 코어가 글꼴 크기 변경 등으로 `initial_size` 를 다시 보낼 수 있지만(`Surface.zig:2557`) 이미 보이는 창의 크기는 바꾸지 않는다.
  - 제목: `Surface.updateConfig` 가 `set_title` 로 따로 보낸다.
  - 글꼴, 색, 패딩, 커서: 코어/렌더러가 처리한다.
  - `background-opacity`, `window-decoration`: MVP 범위 밖(지도의 Out of scope: 배경 투명도).
  - 타이틀바 테마: `window-theme` 과 `background` 는 앱 수준 config로 판단한다(단일 창이므로 `.app` 만으로 충분).

## 3. 시스템 다크/라이트 감지

### 3.1 1차 출처

- Microsoft Learn [Support Dark and Light themes in Win32 apps](https://learn.microsoft.com/en-us/windows/apps/desktop/modernize/ui/apply-windows-themes): 권장 방법은 WinRT `UISettings().GetColorValue(UIColorType::Foreground)` 의 밝기로 판단하고 `ColorValuesChanged` 로 변경을 받는 것이다. 레지스트리 값이나 `ImmersiveColorSet` 은 Learn에 문서화되어 있지 않다.
- [WM_SETTINGCHANGE](https://learn.microsoft.com/en-us/windows/win32/winmsg/wm-settingchange): "sent to all top-level windows", lParam은 "a pointer to a string that indicates the area containing the system parameter that was changed ... When the string is a registry name, it typically indicates only the leaf node". 처리하면 0을 반환.
- [Message-Only Windows](https://learn.microsoft.com/en-us/windows/win32/winmsg/window-features#message-only-windows): "does not receive broadcast messages". 따라서 `HWND_MESSAGE` 창으로는 받을 수 없고, 보이는 최상위 창의 wndproc에서 받아야 한다.
- Windows Terminal (Microsoft 1차 코드):
  - [`WindowEmperor.cpp:1248-1272`](https://github.com/microsoft/terminal/blob/296816d52f92b1180df5502ecffc8d14a0d61a91/src/cascadia/WindowsTerminal/WindowEmperor.cpp#L1248-L1272): `wParam == 0 && lParam == L"ImmersiveColorSet"` 를 OS 테마 변경 신호로 쓴다. 주석: "ImmersiveColorSet gets sent more often than just on a theme change. It notably gets sent when the PC is locked, or the UAC prompt opens." 그래서 현재 값과 캐시를 비교한다(GH#15732). 또 이 메시지는 SendMessage로 오므로 설정 로딩을 "another tick" 으로 미룬다(GH#19505).
  - [`Theme.cpp:420-428`](https://github.com/microsoft/terminal/blob/296816d52f92b1180df5502ecffc8d14a0d61a91/src/cascadia/TerminalSettingsModel/Theme.cpp#L420-L428): 값은 `UISettings` 로 읽는다.

결론: 트리거(`WM_SETTINGCHANGE` + `ImmersiveColorSet`)는 Microsoft 자신의 코드가 쓰는 방식이라 가정이 맞다. 값 읽기는 문서상 `UISettings` 가 정석이고, 레지스트리는 문서화되지 않은 대안이다.

### 3.2 실측 (이 PC, Windows 11 build 26300)

프로브: 부록 A의 `theme.zig` (MSVC: `zig build-exe theme.zig -target x86_64-windows-msvc -lc`).

| 항목 | 결과 |
| --- | --- |
| `AppsUseLightTheme` | 1 (라이트), `RegGetValueW` 1회 20-80 us |
| `SystemUsesLightTheme` | 1 (작업 표시줄 등 셸 쪽 값. 앱 모드와 별개) |
| `UISettings` 전경색 판정 | 라이트 (레지스트리와 일치) |
| `RoInitialize` + `RoActivateInstance` + 첫 `GetColorValue` | 약 4.9 ms + 4.8 ms, 두 번째 호출부터 63 us |
| GNU 타깃에서 `UISettings` | 링크 실패: "DLL import library for -lruntimeobject not found" (Zig 0.17 mingw) |

한계: 사용자의 시스템 테마를 바꾸지 않았으므로 다크 상태의 값과, 실제 전환 때 `WM_SETTINGCHANGE` 가 오는 것은 이 PC에서 확인하지 않았다. 프로브를 `MODE=watch` 로 실행한 뒤 설정 > 개인 설정 > 색 > 앱 모드를 바꾸면 메시지와 두 값을 로그로 볼 수 있다.

### 3.3 Win32 설계

```zig
// src/apprt/win32/theme.zig
pub fn systemScheme() apprt.ColorScheme {
    // RegGetValueW(HKEY_CURRENT_USER,
    //   "Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize",
    //   "AppsUseLightTheme", RRF_RT_REG_DWORD, ...)
    // 0 => .dark, 그 밖(1, 값 없음, 오류) => .light
}

/// 순수 함수. 단위 테스트 대상.
pub fn effectiveScheme(
    window_theme: configpkg.Config.WindowTheme,
    conditional_theme: bool,        // config._conditional_set.contains(.theme)
    background: terminal.color.RGB, // config.background
    system: apprt.ColorScheme,
) apprt.ColorScheme {
    return switch (window_theme) {
        .light => .light,
        .dark => .dark,
        .system => system,
        // ghostty 는 Linux 전용 값이므로 auto 와 같게 본다.
        .auto, .ghostty => if (conditional_theme)
            system
        else if (background.perceivedLuminance() > 0.5) .light else .dark,
    };
}
```

- **`window-theme` 의 의미**: macOS는 `window-theme` 으로 `NSApp.appearance` 를 정하고(`auto` 는 배경 밝기, `light`/`dark` 는 강제, `system` 은 nil) 그 결과인 `effectiveAppearance` 를 `ghostty_app_set_color_scheme` 으로 코어에 넘긴다(`AppDelegate.swift:340-354`, `:941-945`, `NSAppearance+Extension.swift`). GTK도 style manager의 `dark` 를 넘기는데, `force_dark`/`force_light` 면 시스템과 무관하게 그 값이 된다(`application.zig:1433-1467`, `:1631-1650`). Windows의 앱 모드는 라이트/다크 둘뿐이라 macOS와 같은 표로 정한다.
- **재귀 방지**: `theme = light:X,dark:Y` 처럼 conditional theme이면 `Config.finalize` 가 `auto` 를 `system` 으로 바꾼다(`Config.zig:4828-4834`). GTK는 여기에 `_conditional_set.contains(.theme)` 검사를 더해 배경 밝기 → scheme → 배경 변경의 무한 반복을 막는다(`application.zig:1445-1452`). 위 함수도 같은 검사를 둔다.
- **`WM_SETTINGCHANGE`** (최상위 창 wndproc): `wParam == 0` 이고 `lParam` 문자열이 `ImmersiveColorSet` 이면 `systemScheme()` 을 다시 읽어 캐시와 다를 때만 `PostMessageW(hwnd, WM_APP_THEME_SYNC)`. 0을 반환한다. 무거운 일(config 적용)은 SendMessage 안에서 하지 않는다(Windows Terminal GH#19505와 같은 이유, 방송한 쪽을 붙잡지 않기 위함).
- **`WM_APP_THEME_SYNC`** 처리 `syncTheme()`:
  1. `eff = effectiveScheme(self.config.@"window-theme", ..., self.system_scheme)`
  2. 타이틀바: `setTitleBarDark(hwnd, eff == .dark)` (4절)
  3. `core_app.colorSchemeEvent(rt_app, eff)` 와 `core_app.surfaces` 의 각 `colorSchemeCallback(eff)` (GTK `application.zig:1644-1655` 와 같음). 둘 다 값이 같으면 아무것도 하지 않으므로(`App.zig:406-407`, `Surface.zig:4946-4947`) 반복 호출해도 안전하다.
- **시작 순서**:
  1. 코어 App 생성, 첫 `config_change(.app)` 로 `self.config` 확보.
  2. `system_scheme = systemScheme()`, `eff` 계산, `core_app.colorSchemeEvent(rt_app, eff)` (surface가 없으므로 soft reload는 `config_change(.app)` 만 일으킨다).
  3. 창 생성. `ShowWindow` 전에 `setTitleBarDark` 를 불러 처음부터 맞는 색으로 보이게 한다.
  4. surface 생성. Surface는 생성 때 `app.config_conditional_state` 를 복사하므로(`Surface.zig:648`) 따로 `colorSchemeCallback` 을 부를 필요가 없다.
- 기본 상태는 `.light` 다(`src/config/conditional.zig:11`). 시스템이 다크인데 2번을 건너뛰면 conditional theme이 라이트로 시작한다.
- 링크: `advapi32`(`RegGetValueW`), `dwmapi` 를 win32 apprt일 때만 링크한다. Zig 0.17 std에는 `RegGetValueW`, `DwmSetWindowAttribute` 바인딩이 없으므로(`lib/std` 검색 결과 없음) apprt에 `extern` 으로 직접 선언한다.

## 4. 다크 타이틀바

### 4.1 1차 출처

- [DWMWINDOWATTRIBUTE](https://learn.microsoft.com/en-us/windows/win32/api/dwmapi/ne-dwmapi-dwmwindowattribute): `DWMWA_USE_IMMERSIVE_DARK_MODE = 20`, "Allows the window frame for this window to be drawn in dark mode colors when the dark mode system setting is enabled. For compatibility reasons, all windows default to light mode regardless of the system setting. ... TRUE to honor dark mode for the window, FALSE to always use light mode. This value is supported starting with Windows 11 Build 22000."
- 같은 값이 Windows SDK 10.0.26100.0 `um/dwmapi.h:59` 와 Zig 0.17 mingw 헤더 `lib/libc/include/any-windows-any/dwmapi.h:49` 에 있다.
- Learn의 Win32 예제도 `#define DWMWA_USE_IMMERSIVE_DARK_MODE 20` 을 직접 정의해 `DwmSetWindowAttribute` 에 `BOOL` 을 넘긴다. 라이트로 돌릴 때는 같은 속성에 FALSE를 준다.
- Windows Terminal도 같은 호출이다([`IslandWindow.cpp:1841-1845`](https://github.com/microsoft/terminal/blob/296816d52f92b1180df5502ecffc8d14a0d61a91/src/cascadia/WindowsTerminal/IslandWindow.cpp#L1841-L1845)).
- **1809-1909 (build 17763-18363)의 속성 번호 19**: Microsoft 문서나 SDK 헤더에는 없다. 20은 Windows 10 20H1부터 쓰인다고 알려져 있으나 1차 출처로 확인하지 못했다.

### 4.2 실측 (Windows 11 build 26300, 시스템은 라이트 모드)

`WS_OVERLAPPEDWINDOW` 창의 캡션 중앙 픽셀을 화면 DC에서 읽었다. MSVC와 GNU 결과가 같다.

| 호출 | HRESULT | 직후 | 400 ms 뒤 |
| --- | --- | --- | --- |
| `ShowWindow` 전 20 = TRUE | 0 | | `0x202020` (다크) |
| 20 = FALSE | 0 | 중간색 (전환 애니메이션) | `0xf3f3f3` (라이트) |
| 20 = TRUE | 0 | 중간색 | `0x202020` |
| 19 = TRUE | 0 | 중간색 | `0x202020` |
| 19 = FALSE | 0 | 중간색 | `0xf3f3f3` |
| 21 = TRUE (없는 속성) | `0x80070057` (`E_INVALIDARG`) | | 변화 없음 |

- 문서 문구("when the dark mode system setting is enabled")와 달리, Windows 11에서 TRUE는 **시스템이 라이트여도** 다크 프레임을 그린다. 그래서 `window-theme = dark` 를 그대로 구현할 수 있다.
- 보이는 창에서 바꿔도 `SWP_FRAMECHANGED` 나 `RedrawWindow` 없이 DWM이 애니메이션으로 다시 그린다.
- 모르는 속성 번호에는 `E_INVALIDARG` 가 온다. 1809에서 20을 주면 같은 오류일 것으로 보지만 실측하지 못했다.

### 4.3 Win32 설계

```zig
pub fn setTitleBarDark(hwnd: HWND, dark: bool) void {
    const v: BOOL = @intFromBool(dark);
    var hr = DwmSetWindowAttribute(hwnd, 20, &v, @sizeOf(BOOL));
    if (hr == E_INVALIDARG) hr = DwmSetWindowAttribute(hwnd, 19, &v, @sizeOf(BOOL)); // 1809-1909
    if (hr < 0) log.debug("dark title bar unsupported hr=0x{x}", .{@as(u32, @bitCast(hr))});
}
```

- 버전을 `RtlGetVersion` 으로 보고 번호를 고르는 대신 HRESULT로 판단한다. 버전 표를 코드에 두지 않아도 된다.
- 실패해도 타이틀바가 라이트로 남을 뿐이므로 오류를 올리지 않는다.
- 호출 시점: 창 생성 직후 `ShowWindow` 전, 그리고 `syncTheme()` 마다.

## 5. 기각한 안

- **WinRT `UISettings` 로 값 읽기**: Learn의 정석이고 Windows Terminal도 쓴다. 하지만 Zig에서는 `RoInitialize`, HSTRING, `IUISettings3` vtable을 손으로 써야 하고, UI 스레드에 COM 아파트를 잡는다. 첫 활성화가 약 10 ms로 레지스트리보다 100배 이상 느리고, Zig 0.17 GNU 타깃은 `runtimeobject` import lib이 없어 링크되지 않는다(실측). 레지스트리가 문서화되지 않았다는 위험은 `systemScheme()` 한 함수에 가둬 두면 나중에 바꿀 수 있다.
- **`UISettings.ColorValuesChanged` 로 변경 받기**: 위와 같은 WinRT 비용이 들고, 어차피 최상위 창이 `WM_SETTINGCHANGE` 를 받는다.
- **`RegNotifyChangeKeyValue` 로 레지스트리 감시**: 이벤트와 대기(또는 `MsgWaitForMultipleObjects`)가 더 필요하다. `WM_SETTINGCHANGE` 로 충분하다.
- **SIGUSR2 대체 IPC (named pipe 등), 설정 파일 자동 감시 (`ReadDirectoryChangesW`)**: 업스트림 어느 apprt에도 자동 감시가 없고, IPC reload도 없다. MVP 범위 밖.
- **OS 값을 그대로 코어에 넘기기**: `window-theme = dark` 인데 conditional theme이나 mode 2031 보고가 라이트가 되어 macOS/GTK와 의미가 달라진다.

## 6. 남은 질문

- 실제 테마 전환 때 `ImmersiveColorSet` 이 오고 `AppsUseLightTheme` 이 바뀌는지 이 PC에서 확인하지 않았다(사용자 설정을 바꾸지 않음). 부록 A 프로브의 `MODE=watch` 로 확인할 수 있다.
- Windows 10 1809-1909에서 20이 `E_INVALIDARG` 를 내는지, 19만으로 다크 프레임이 그려지는지, 보이는 창에서 바꿀 때 다시 그려지는지는 Windows 10 VM이 필요하다.
- 고대비 테마: `AppsUseLightTheme` 은 고대비와 무관하다. MVP에서는 따로 다루지 않는다.
- `set_window_theme` action은 [apprt action을 MVP 필수, 무시, 범위 밖으로 분류](https://github.com/yeongkyo1997/ghostty/issues/6) 에서 no-op으로 정했다. `effectiveScheme` 에 override 인자 하나를 더하면 GTK(`window_theme_override`)처럼 구현할 수 있다.
- 설정 오류(`_diagnostics`)를 사용자에게 보여 줄 방법은 MVP에서 로그뿐이다.

## 부록 A. 프로브 `theme.zig`

MSVC: `zig build-exe theme.zig -target x86_64-windows-msvc -lc`. GNU는 `runtimeobject` 가 없어 WinRT 부분을 stub으로 바꾼 사본으로 실행했다.

<details>
<summary>소스</summary>

```zig
// Probe for "설정 reload와 시스템 다크/라이트 테마 변경을 Win32에서 처리하는 방식" (#17).
// 1) system theme: registry AppsUseLightTheme vs WinRT UISettings foreground
// 2) DwmSetWindowAttribute(20 / 19) HRESULT and real title bar pixel colour
// MODE=watch: keep a window open and log every WM_SETTINGCHANGE (toggle the theme by hand).
// Build: zig build-exe theme.zig -target x86_64-windows-msvc  (or -gnu)
const std = @import("std");

const HWND = *anyopaque;
const BOOL = i32;
const DWORD = u32;
const HRESULT = i32;
const LRESULT = isize;
const WPARAM = usize;
const LPARAM = isize;

extern "advapi32" fn RegGetValueW(hkey: usize, sub: [*:0]const u16, val: [*:0]const u16, flags: DWORD, ty: ?*DWORD, data: ?*anyopaque, cb: ?*DWORD) callconv(.winapi) i32;
extern "kernel32" fn QueryPerformanceCounter(c: *i64) callconv(.winapi) BOOL;
extern "kernel32" fn QueryPerformanceFrequency(c: *i64) callconv(.winapi) BOOL;
extern "kernel32" fn GetModuleHandleW(n: ?[*:0]const u16) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn Sleep(ms: DWORD) callconv(.winapi) void;
extern "kernel32" fn GetEnvironmentVariableA(name: [*:0]const u8, buf: [*]u8, n: DWORD) callconv(.winapi) DWORD;
extern "ntdll" fn RtlGetVersion(v: *OSVERSIONINFOW) callconv(.winapi) i32;
extern "runtimeobject" fn RoInitialize(t: u32) callconv(.winapi) HRESULT;
extern "runtimeobject" fn WindowsCreateString(s: [*]const u16, n: u32, out: *?*anyopaque) callconv(.winapi) HRESULT;
extern "runtimeobject" fn RoActivateInstance(id: ?*anyopaque, out: *?*IInspectable) callconv(.winapi) HRESULT;
extern "dwmapi" fn DwmSetWindowAttribute(h: HWND, attr: DWORD, pv: *const anyopaque, cb: DWORD) callconv(.winapi) HRESULT;
extern "dwmapi" fn DwmGetWindowAttribute(h: HWND, attr: DWORD, pv: *anyopaque, cb: DWORD) callconv(.winapi) HRESULT;
extern "dwmapi" fn DwmFlush() callconv(.winapi) HRESULT;
extern "user32" fn RegisterClassExW(wc: *const WNDCLASSEXW) callconv(.winapi) u16;
extern "user32" fn CreateWindowExW(ex: DWORD, cls: [*:0]const u16, title: [*:0]const u16, style: DWORD, x: i32, y: i32, w: i32, h: i32, parent: ?HWND, menu: ?*anyopaque, inst: ?*anyopaque, param: ?*anyopaque) callconv(.winapi) ?HWND;
extern "user32" fn DefWindowProcW(h: HWND, m: u32, w: WPARAM, l: LPARAM) callconv(.winapi) LRESULT;
extern "user32" fn ShowWindow(h: HWND, cmd: i32) callconv(.winapi) BOOL;
extern "user32" fn UpdateWindow(h: HWND) callconv(.winapi) BOOL;
extern "user32" fn SetWindowPos(h: HWND, after: isize, x: i32, y: i32, cx: i32, cy: i32, f: u32) callconv(.winapi) BOOL;
extern "user32" fn PeekMessageW(m: *MSG, h: ?HWND, a: u32, b: u32, r: u32) callconv(.winapi) BOOL;
extern "user32" fn GetMessageW(m: *MSG, h: ?HWND, a: u32, b: u32) callconv(.winapi) BOOL;
extern "user32" fn TranslateMessage(m: *const MSG) callconv(.winapi) BOOL;
extern "user32" fn DispatchMessageW(m: *const MSG) callconv(.winapi) LRESULT;
extern "user32" fn GetDC(h: ?HWND) callconv(.winapi) ?*anyopaque;
extern "user32" fn ReleaseDC(h: ?HWND, dc: *anyopaque) callconv(.winapi) i32;
extern "user32" fn SetForegroundWindow(h: HWND) callconv(.winapi) BOOL;
extern "user32" fn DestroyWindow(h: HWND) callconv(.winapi) BOOL;
extern "gdi32" fn GetPixel(dc: *anyopaque, x: i32, y: i32) callconv(.winapi) u32;

const OSVERSIONINFOW = extern struct { size: DWORD = @sizeOf(OSVERSIONINFOW), major: DWORD = 0, minor: DWORD = 0, build: DWORD = 0, platform: DWORD = 0, csd: [128]u16 = undefined };
const WNDCLASSEXW = extern struct { cbSize: u32 = @sizeOf(WNDCLASSEXW), style: u32 = 0, proc: *const fn (HWND, u32, WPARAM, LPARAM) callconv(.winapi) LRESULT, cls: i32 = 0, wnd: i32 = 0, inst: ?*anyopaque, icon: ?*anyopaque = null, cursor: ?*anyopaque = null, bg: ?*anyopaque = null, menu: ?[*:0]const u16 = null, name: [*:0]const u16, iconsm: ?*anyopaque = null };
const MSG = extern struct { hwnd: ?HWND, message: u32, wParam: WPARAM, lParam: LPARAM, time: DWORD, pt: [2]i32, priv: DWORD };
const RECT = extern struct { l: i32, t: i32, r: i32, b: i32 };
const GUID = extern struct { a: u32, b: u16, c: u16, d: [8]u8 };
const Color = extern struct { a: u8, r: u8, g: u8, b: u8 };
const IInspectable = extern struct { vtbl: *const extern struct {
    QueryInterface: *const fn (*IInspectable, *const GUID, *?*anyopaque) callconv(.winapi) HRESULT,
    AddRef: *const anyopaque,
    Release: *const fn (*IInspectable) callconv(.winapi) u32,
} };
const IUISettings3 = extern struct { vtbl: *const extern struct {
    qi: *const anyopaque, addref: *const anyopaque, release: *const fn (*IUISettings3) callconv(.winapi) u32,
    iids: *const anyopaque, rcn: *const anyopaque, trust: *const anyopaque,
    GetColorValue: *const fn (*IUISettings3, i32, *Color) callconv(.winapi) HRESULT,
} };
const IID_IUISettings3 = GUID{ .a = 0x03021BE4, .b = 0x5254, .c = 0x4781, .d = .{ 0x81, 0x94, 0x51, 0x68, 0xF7, 0xD0, 0x6D, 0x7B } };

const HKCU: usize = 0x80000001;
const RRF_RT_REG_DWORD: DWORD = 0x10;
const WM_SETTINGCHANGE = 0x001A;
const WM_DESTROY = 0x0002;
const WM_APP = 0x8000;

fn w(comptime s: []const u8) [:0]const u16 {
    return std.unicode.utf8ToUtf16LeStringLiteral(s);
}

var freq: i64 = 0;
fn now() i64 { var c: i64 = 0; _ = QueryPerformanceCounter(&c); return c; }
fn us(a: i64, b: i64) f64 { return @as(f64, @floatFromInt(b - a)) * 1e6 / @as(f64, @floatFromInt(freq)); }

fn regLight(name: [:0]const u16) ?u32 {
    var v: DWORD = 0;
    var cb: DWORD = 4;
    const rc = RegGetValueW(HKCU, w("Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize"), name, RRF_RT_REG_DWORD, null, &v, &cb);
    if (rc != 0) return null;
    return v;
}

var ui: ?*IUISettings3 = null;
fn uiForegroundIsLight() ?bool {
    const s = ui orelse return null;
    var c: Color = undefined;
    if (s.vtbl.GetColorValue(s, 1, &c) < 0) return null; // UIColorType_Foreground = 1
    return ((5 * @as(u32, c.g)) + (2 * @as(u32, c.r)) + c.b) > (8 * 128);
}

fn report(tag: []const u8) void {
    const t0 = now();
    const apps = regLight(w("AppsUseLightTheme"));
    const t1 = now();
    const sys = regLight(w("SystemUsesLightTheme"));
    const t2 = now();
    const fg_light = uiForegroundIsLight();
    const t3 = now();
    std.debug.print("[{s}] AppsUseLightTheme={?d} ({d:.1} us) SystemUsesLightTheme={?d} UISettings dark={?} ({d:.1} us) reg+0 {d:.1}\n", .{ tag, apps, us(t0, t1), sys, fg_light, us(t2, t3), us(t1, t2) });
}

fn wndProc(h: HWND, m: u32, wp: WPARAM, lp: LPARAM) callconv(.winapi) LRESULT {
    switch (m) {
        WM_SETTINGCHANGE => {
            var buf: [128]u8 = undefined;
            var n: usize = 0;
            if (lp != 0) {
                const p: [*:0]const u16 = @ptrFromInt(@as(usize, @bitCast(lp)));
                var i: usize = 0;
                while (p[i] != 0 and n < buf.len) : (i += 1) { buf[n] = @truncate(p[i]); n += 1; }
            }
            std.debug.print("WM_SETTINGCHANGE wParam={d} lParam=\"{s}\"\n", .{ wp, buf[0..n] });
            report("on-settingchange");
            return 0;
        },
        WM_DESTROY => return 0,
        else => return DefWindowProcW(h, m, wp, lp),
    }
}

fn pump(ms: u32) void {
    const end = now() + @divTrunc(freq * ms, 1000);
    var msg: MSG = undefined;
    while (now() < end) {
        while (PeekMessageW(&msg, null, 0, 0, 1) != 0) { _ = TranslateMessage(&msg); _ = DispatchMessageW(&msg); }
        Sleep(10);
    }
}

fn caption(h: HWND) u32 {
    _ = DwmFlush();
    var r: RECT = undefined;
    _ = DwmGetWindowAttribute(h, 9, &r, @sizeOf(RECT)); // DWMWA_EXTENDED_FRAME_BOUNDS
    const dc = GetDC(null).?;
    defer _ = ReleaseDC(null, dc);
    return GetPixel(dc, @divTrunc(r.l + r.r, 2), r.t + 10);
}

fn setDark(h: HWND, attr: DWORD, on: bool) HRESULT {
    const v: BOOL = @intFromBool(on);
    return DwmSetWindowAttribute(h, attr, &v, 4);
}

pub fn main() !void {
    _ = QueryPerformanceFrequency(&freq);
    var ver: OSVERSIONINFOW = .{};
    _ = RtlGetVersion(&ver);
    std.debug.print("Windows {d}.{d}.{d}\n", .{ ver.major, ver.minor, ver.build });

    // WinRT UISettings (the Microsoft Learn recommended route)
    const a0 = now();
    const ro = RoInitialize(1); // RO_INIT_MULTITHREADED
    const cls = w("Windows.UI.ViewManagement.UISettings");
    var hs: ?*anyopaque = null;
    _ = WindowsCreateString(cls.ptr, @intCast(cls.len), &hs);
    var insp: ?*IInspectable = null;
    const hr = RoActivateInstance(hs, &insp);
    if (hr >= 0) {
        var p: ?*anyopaque = null;
        if (insp.?.vtbl.QueryInterface(insp.?, &IID_IUISettings3, &p) >= 0) ui = @ptrCast(@alignCast(p));
    }
    const a1 = now();
    std.debug.print("RoInitialize=0x{x} RoActivateInstance=0x{x} first activation {d:.1} us\n", .{ @as(u32, @bitCast(ro)), @as(u32, @bitCast(hr)), us(a0, a1) });
    report("startup");
    report("startup-2nd");

    const inst = GetModuleHandleW(null);
    const wc: WNDCLASSEXW = .{ .proc = wndProc, .inst = inst, .name = w("GhosttyThemeProbe") };
    _ = RegisterClassExW(&wc);
    const WS_OVERLAPPEDWINDOW: DWORD = 0x00CF0000;
    const h = CreateWindowExW(0, w("GhosttyThemeProbe"), w("theme probe"), WS_OVERLAPPEDWINDOW, 200, 200, 640, 300, null, null, inst, null).?;

    var mode_buf: [16]u8 = undefined;
    const mode_n = GetEnvironmentVariableA("MODE", &mode_buf, mode_buf.len);
    const watch = std.mem.eql(u8, mode_buf[0..mode_n], "watch");

    // Before show: set the attribute (what CreateWindow -> WM_CREATE would do)
    const pre = setDark(h, 20, true);
    _ = ShowWindow(h, 1);
    _ = UpdateWindow(h);
    _ = SetWindowPos(h, -1, 0, 0, 0, 0, 0x0001 | 0x0002); // HWND_TOPMOST, NOSIZE|NOMOVE
    _ = SetForegroundWindow(h);
    pump(500);
    std.debug.print("attr20=TRUE before show hr=0x{x} caption=0x{x:0>6}\n", .{ @as(u32, @bitCast(pre)), caption(h) });

    if (watch) {
        std.debug.print("watch mode: toggle Settings > Personalization > Colors > app mode. Close window to end.\n", .{});
        var msg: MSG = undefined;
        while (GetMessageW(&msg, null, 0, 0) > 0) { _ = TranslateMessage(&msg); _ = DispatchMessageW(&msg); }
        return;
    }

    const steps = [_]struct { attr: DWORD, on: bool }{
        .{ .attr = 20, .on = false }, .{ .attr = 20, .on = true }, .{ .attr = 20, .on = false },
        .{ .attr = 19, .on = true }, .{ .attr = 19, .on = false }, .{ .attr = 21, .on = true },
    };
    for (steps) |s| {
        const r = setDark(h, s.attr, s.on);
        const immediate = caption(h);
        pump(400);
        std.debug.print("attr{d}={} hr=0x{x} caption immediately=0x{x:0>6} after 400ms=0x{x:0>6}\n", .{ s.attr, s.on, @as(u32, @bitCast(r)), immediate, caption(h) });
        if (s.attr == 21) _ = setDark(h, 20, false);
    }
    _ = DestroyWindow(h);
}
```

</details>
