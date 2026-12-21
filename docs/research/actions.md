# apprt action 분류: Win32 단일 창 MVP 기준

이 문서는 issue #6 ("apprt action을 MVP 필수, 무시, 범위 밖으로 분류")의 조사 결과다. 기준 commit 은 `9b7ad2fe6` 이고, 모든 `file:line` 은 이 commit 의 저장소 경로 기준이다. 경로 앞의 `src/` 는 문맥상 분명하면 생략했다 (`Surface.zig` = `src/Surface.zig`, `App.zig` = `src/App.zig`, `application.zig` = `src/apprt/gtk/class/application.zig`).

## 질문

`src/apprt/action.zig` 의 action 을 단일 창 MVP 기준으로 (1) 반드시 구현, (2) false/no-op 반환으로 충분, (3) 범위 밖(tab, split, 여러 창 등)으로 나누면 어떻게 되는가. 근거는 GTK apprt 가 각 action 을 어떻게 처리하는지와, apprt 가 처리하지 않았을 때 코어가 어떻게 동작하는지다. 함께 App/Surface 가 구현해야 하는 함수 목록을 정리한다.

## 요약

- `apprt.Action` 은 160여 개가 아니라 **71개**다 (`src/apprt/action.zig:371-442` 의 `Key` enum). 160 이라는 숫자는 근거를 찾지 못했다. keybinding 쪽 `input.Binding.Action` 은 89개(`src/input/Binding.zig:303-1010`)로 별개이고, 이 중 상당수(copy, paste, scroll, font size 등)는 코어가 apprt 없이 처리한다.
- 분류 결과: **(1) 필수 10개, (2) false/no-op 44개, (3) 범위 밖 17개.**
- (1) 필수: `quit`, `close_tab`, `toggle_fullscreen`, `render`, `set_title`, `mouse_shape`, `reload_config`, `config_change`, `close_window`, `open_url`.
- 코어는 action 을 "선택 구현"으로 설계했다. `action.zig:60-62` 는 "actions are generally OPTIONAL to implement by an apprt. Required functionality is called directly on the runtime structure" 라고 명시한다. 그래서 false 를 반환해도 코어가 깨지지는 않는다. 다만 아래 "기본 keybinding 함정" 처럼 Windows 기본 keybinding 이 걸린 action 은 false 면 키가 소비만 되고 아무 일도 일어나지 않는다. 이것이 (1) 의 절반을 결정한 근거다.
- `performAction` 은 어떤 action 에도 error 를 내면 안 된다. `cell_size`, `size_limit`, `set_title` 등은 Surface 초기화 중 `try` 로 호출되므로(`Surface.zig:728`, `734`, `1921`) error 하나가 Surface 생성 실패로 이어진다. 처리하지 않는 action 은 `return false` 로 끝내야 한다.

## 코어가 반환값을 쓰는 세 가지 방식

`performAction` 의 반환값(`!bool`)이 코어 동작을 바꾸는 경로는 세 가지뿐이다.

1. **무시 (`_ = try ...`)**: 대부분의 알림성 action. 예: `render` (`Surface.zig:1807`), `set_title` (`Surface.zig:783`), `mouse_shape` (`Surface.zig:1094`), App 수준 action 전부 (`App.zig:429-461`). false 를 반환하면 그 기능이 그냥 없다.
2. **fallback 이 있는 경우**: false 면 코어가 대체 동작을 한다.
   - `open_url`: `internal_os.open` 으로 fallback (`Surface.zig:4648-4661`). Windows 에서는 `rundll32 url.dll,FileProtocolHandler <url>` 을 실행한다 (`src/os/open.zig:36`).
   - `show_child_exited`: terminal 에 "Process exited. Press any key to close the terminal." 을 출력 (`Surface.zig:1339-1365`), 비정상 종료면 `childExitedAbnormally` (`Surface.zig:1313-1328`).
   - `export_terminal_io`: warning log 만 (`src/inspector/widgets/termio.zig:383-396`).
3. **keybinding 결과로 쓰는 경우**: `performBindingAction` 이 action 의 반환값을 그대로 돌려준다 (`Surface.zig:5007`, `5509-5718`). `keyCallback` 은 이 값을 `performed` 로 쓴다 (`Surface.zig:3166-3194`).
   - binding 에 `performable` flag 가 있으면 false 일 때 binding 이 없는 것처럼 키가 terminal 로 간다 (`Surface.zig:3215-3224`).
   - flag 가 없으면 기본 `consumed = true` (`src/input/Binding.zig:31-34`) 이므로 키는 **소비되고 아무 일도 일어나지 않는다** (`Surface.zig:3226-3249`).

## 기본 keybinding 함정 (Windows = 비 Darwin 기본값)

`src/config/Config.zig` 의 비 Darwin 기본 binding 중, apprt 가 false 를 돌려주면 사용자가 바로 체감하는 것:

| 키 | action | 근거 | false 일 때 |
|---|---|---|---|
| ctrl+shift+w | `close_tab: this` | Config.zig:6936-6940 가 6916-6920 의 `close_surface` 를 같은 trigger 로 덮어쓴다 (`Binding.Set.putFlags` 는 기존 leaf 를 교체, Binding.zig:2590-2627) | 창을 닫는 기본 단축키가 죽는다 |
| alt+F4 | `close_window` | Config.zig:6926-6930 | binding 이 키를 소비하므로 `DefWindowProc` 의 기본 Alt+F4 처리까지 가지 않는다 |
| ctrl+shift+q | `quit` | Config.zig:6921-6925 | 동작 없음 |
| ctrl+enter | `toggle_fullscreen` | Config.zig:7192-7196 | 키 소비, 동작 없음 |
| ctrl+shift+, | `reload_config` | Config.zig:6740-6744 | 동작 없음 |
| ctrl+, | `open_config: os_open` | Config.zig:6745-6749, Binding.zig:1230 | 동작 없음 |
| ctrl+shift+n / t / o / e, ctrl+tab, ctrl+shift+tab, ctrl+shift+enter, ctrl+shift+p, ctrl+shift+i | `new_window`, `new_tab`, `new_split`, `next_tab`/`previous_tab`, `toggle_split_zoom`, `toggle_command_palette`, `inspector` | Config.zig:6897-6907, 6911-6935, 6966-6975, 7101-7105, 7199-7209 | 키 소비, 동작 없음. 범위 밖 기능이라 수용 가능. GTK 도 tab/split 이 하나뿐이면 같은 결과다 (예: `toggle_split_zoom`, application.zig:3169-3171) |
| alt+1..9, ctrl+shift+f, escape, ctrl+shift+arrow 등 | `goto_tab`, `start_search`, `end_search`, `goto_split`, `resize_split`, `move_tab` | performable (Config.zig:7128-7189, 7087-7097, 6976-7035, 7073-7083) | 키가 terminal 로 전달된다. 문제 없음 |

## 분류 표

"코어 호출 위치" 의 "(반환값 사용)" 표시는 위의 2 또는 3 경로다. 표시가 없으면 반환값을 무시한다. GTK 열의 괄호 숫자는 `application.zig` 의 줄 번호이고, `switch :N` 은 `Application.performAction` switch (application.zig:699-842) 안의 분기 줄이다.

### (1) 반드시 구현 (10개)

| action | GTK 처리 (application.zig) | 코어 호출 위치 | 처리하지 않을 때 코어 동작 / Win32 메모 |
|---|---|---|---|
| `quit` | `self.quit()`: `needsConfirmQuit` 이면 확인 dialog, 아니면 `quitNow` (application.zig:627-) (switch :771) | App.zig:432 | 반환값 무시. 처리 안 하면 `quit` keybinding(ctrl+shift+q, Config.zig:6921-6925)이 아무 일도 하지 않는다. Win32: `core_app.needsConfirmQuit()` → 확인 `MessageBoxW` → `DestroyWindow` → `WM_DESTROY` 에서 `PostQuitMessage`. |
| `close_tab` | `tab.close` widget action 활성화 (2125) (switch :706) | Surface.zig:5515 (반환값 사용) | 비 Darwin 기본 ctrl+shift+w 가 `close_tab:this` 다(Config.zig:6936-6940 이 6916-6920 의 `close_surface` 를 덮어씀, Binding.zig:2590-2627). false 면 ctrl+shift+w 가 죽는다. Win32: `.this` 는 core `Surface.close()` (Surface.zig:883) 로 창 닫기, `.other`/`.right` 는 false. |
| `toggle_fullscreen` | `surface.toggleFullscreen` (3099) (switch :805) | Surface.zig:5636 (반환값 사용) | 기본 ctrl+enter(Config.zig:7192-7196, performable 아님)가 false 면 소비만 되어 키가 사라진다. Win32: style 제거 + monitor 크기로 `SetWindowPos(SWP_FRAMECHANGED)` (Raymond Chen 기법). |
| `render` | `surface.framePushed()` → `renderer.takeFrame()` 로 frame 소비 (2877, render_surface.zig:187, surface.zig:864) (switch :779) | Surface.zig:1807 | 반환값 무시지만 처리 안 하면 화면이 갱신되지 않는다. Win32: UI thread 로 `InvalidateRect` → `WM_PAINT` 에서 `takeFrame()` 후 표시. 표시 불가 시 `reportPresentationHealth(.unhealthy)` (Surface.zig:961). |
| `set_title` | `setTitle` (2994) (switch :792) | Surface.zig:783, Surface.zig:803, Surface.zig:812, Surface.zig:1032, Surface.zig:1921, Surface.zig:5381 (반환값 사용) | 반환값 무시지만 창 제목이 고정된다. init 중 `try` 호출(Surface.zig:1921). Win32: UTF-8→UTF-16 후 `SetWindowTextW`. |
| `mouse_shape` | `setMouseShape` (2468) (switch :740) | Surface.zig:1094, Surface.zig:1658, Surface.zig:1745, Surface.zig:1766, Surface.zig:2925, Surface.zig:2948, Surface.zig:4757 | 반환값 무시. 처리 안 하면 커서가 class cursor 로 고정되어 I-beam·link pointer 가 없다. Win32: `WM_SETCURSOR` 에서 `SetCursor`. |
| `reload_config` | soft 면 보관 config, hard 면 `CoreConfig.load` 후 `core.updateConfig` (2836-2875) (switch :775) | App.zig:414, App.zig:442, Surface.zig:1819 | 반환값 무시. 코어가 스스로 soft reload 를 보낸다(App.zig:414, Surface.zig:1818-1825). 처리 안 하면 ctrl+shift+, (Config.zig:6740-6744)와 조건부 config(light/dark)가 동작하지 않는다. |
| `config_change` | app 은 `setConfig`+style 동기화, surface 는 `setConfig` (2248-2265) (switch :711) | App.zig:198, Surface.zig:1928 | 반환값 무시. soft reload 가 쓸 "현재 config" 를 apprt 가 보관하는 유일한 경로라 `reload_config` 와 한 쌍. pointer 는 호출 동안만 유효(action.zig:284-296)하므로 clone. |
| `close_window` | `win.close` (2139) (switch :707) | Surface.zig:5718 (반환값 사용) | 기본 alt+F4 가 `close_window`(Config.zig:6926-6930). binding 이 키를 소비하므로 false 면 alt+F4 도 `DefWindowProc` 까지 가지 않아 창이 안 닫힌다. Win32: confirm 후 `DestroyWindow`. |
| `open_url` | portal `OpenURI`, 실패 시 fallback (2705-2723) (switch :761) | Surface.zig:4648 (반환값 사용) | false 면 코어가 `internal_os.open` 으로 fallback(Surface.zig:4648-4661)하고 Windows 에서는 `rundll32 url.dll,FileProtocolHandler <url>` 를 띄운다(os/open.zig:36). untrusted kind(`unknown`, `osc8`)는 apprt 가 검사해야 하는데(action.zig:963-967) 이 fallback 은 macOS 에서만 거부한다(os/open.zig:27-32). Win32: kind 별 scheme 검사 후 `ShellExecuteW`. |

### (2) false/no-op 반환으로 충분 (44개)

GTK 자신도 11개를 `log.warn` + `return false` 로 미구현 상태로 둔다 (application.zig:821-836): `secure_input`, `close_all_windows`, `float_window`, `toggle_visibility`, `render_inspector`, `renderer_health`, `color_change`, `reset_window_size`, `check_for_updates`, `undo`, `redo`. `selection_changed` 는 명시적 no-op 이다 (application.zig:787-788).

| action | GTK 처리 (application.zig) | 코어 호출 위치 | 처리하지 않을 때 코어 동작 / Win32 메모 |
|---|---|---|---|
| `close_all_windows` | 미구현, `log.warn` 후 false (821-836) (switch :823) | App.zig:453 | 반환값 무시. 단일 창이면 `close_window` 와 같으므로 후속에 재사용 가능. |
| `toggle_maximize` | `surface.toggleMaximize` (3213) (switch :804) | Surface.zig:5630 (반환값 사용) | binding false. 비 Darwin 기본 binding 없음. 후속: `ShowWindow(SW_MAXIMIZE/SW_RESTORE)`. |
| `toggle_window_decorations` | `Window.toggleWindowDecorations` (3239) (switch :809) | Surface.zig:5647 (반환값 사용) | binding false. 기본 binding 없음. |
| `toggle_command_palette` | `surface.toggleCommandPalette` (3258) (switch :810) | Surface.zig:5676 (반환값 사용) | 기본 ctrl+shift+p(Config.zig:7205-7209) 소비만. 창/탭과 무관한 UI 이므로 후속 후보. |
| `toggle_visibility` | 미구현 (825) (switch :825) | App.zig:455 | 반환값 무시. |
| `toggle_background_opacity` | `Window.toggleBackgroundOpacity` (3130) (switch :807) | Surface.zig:5682 (반환값 사용) | binding false. 투명도 자체가 MVP 밖. |
| `present_terminal` | `surface.present()` (2745) (switch :765) | Surface.zig:6727 | 반환값 무시. 후속: `SetForegroundWindow`. |
| `size_limit` | `setMinSize`, max 는 무시 (3066) (switch :800) | Surface.zig:734 | `try` 로 호출되므로 error 를 내면 Surface init 이 실패한다. false 는 안전. 후속: `WM_GETMINMAXINFO`. |
| `reset_window_size` | 미구현 (829) (switch :829) | Surface.zig:5624 (반환값 사용) | binding false. |
| `initial_size` | `setDefaultSize` (2439) (switch :727) | Surface.zig:1975 | `window-width`/`window-height` 설정 시에만 발생(Surface.zig:1948-1949). error 만 `AppActionFailed` 로 바뀌고 false 는 무해(Surface.zig:1975-1979). 후속 1순위: 창 생성 크기에 반영. |
| `cell_size` | `setCellSize` (3086) (switch :802) | Surface.zig:728, Surface.zig:2564 | `try` 호출(Surface.zig:728, 2564). false 안전. 후속: `WM_SIZING` resize increment. |
| `scrollbar` | `setScrollbar` (2956) (switch :790) | Surface.zig:1795 | 반환값 무시. scrollbar UI 가 MVP 밖. |
| `render_inspector` | 미구현 (826) (switch :826) | 코어 호출 없음 (embedded.zig:1324 만) | 코어 호출 없음. |
| `desktop_notification` | `sendDesktopNotification` / `gio.Notification` (2267) (switch :717) | Surface.zig:6707 | 반환값 무시. 후속: toast 는 AUMID 등 준비 필요. |
| `set_window_title` | Window title override (3028) (switch :794) | Surface.zig:5401 (반환값 사용) | binding false. 단일 창이라 의미는 있으나 MVP 밖. |
| `prompt_title` | `promptTitle`/`promptTabTitle`/`promptWindowTitle` dialog (2770) (switch :769) | Surface.zig:5360 (반환값 사용), Surface.zig:5366 (반환값 사용), Surface.zig:5372 (반환값 사용) | binding false. dialog 필요. |
| `pwd` | `setPwd` (2725) (switch :763) | Surface.zig:1132 | 반환값 무시. 새 tab/창 상속용이라 단일 창에서 소비자 없음. |
| `mouse_visibility` | `setMouseHidden` (2478) (switch :741) | Surface.zig:4976, Surface.zig:4988 | 반환값 무시. `mouse-hide-while-typing` 용. 후속 소규모. |
| `mouse_over_link` | hover URL overlay (2456) (switch :739) | Surface.zig:1752, Surface.zig:1771, Surface.zig:2930, Surface.zig:4762 | 반환값 무시. link 열기 자체는 `open_url` 경로라 영향 없음. |
| `renderer_health` | 미구현 (827) (switch :827) | Surface.zig:1784 | 반환값 무시. |
| `open_config` | `os_open` 은 `openUrl(.text)`, `new_window` 는 `/bin/sh -c` 새 창 (2652-2703) (switch :759) | App.zig:434 | 반환값 무시. 기본 ctrl+, 가 `open_config:os_open`(Config.zig:6745-6749, Binding.zig:1230). `open_url` 구현을 재사용하면 몇 줄이라 후속 1순위. |
| `quit_timer` | config 에 따라 timer 시작/중지 (2735, 866-908) (switch :773) | App.zig:217, App.zig:251 | 반환값 무시. Windows 기본값은 `quit-after-last-window-closed=false`(Config.zig:2663)라 이 action 에 의존하면 창이 닫혀도 process 가 남는다. 단일 창 Win32 는 `WM_DESTROY` 에서 바로 loop 를 끝내고 이 action 은 no-op. |
| `float_window` | 미구현 (824) (switch :824) | Surface.zig:5659 (반환값 사용) | binding false. 후속: `SetWindowPos(HWND_TOPMOST)`. |
| `secure_input` | 미구현 (822) (switch :822) | Surface.zig:1471, Surface.zig:5665 (반환값 사용) | 반환값 무시(Surface.zig:1471-1480). |
| `key_sequence` | `keySequenceAction` overlay (3294) (switch :736) | Surface.zig:3121, Surface.zig:3323 | 반환값 무시. sequence 상태는 코어가 관리(Surface.zig:3121). |
| `key_table` | `keyTableAction` overlay (3309) (switch :737) | Surface.zig:3268, Surface.zig:5760, Surface.zig:5789 | 반환값 무시. |
| `color_change` | 미구현 (828) (switch :828) | Surface.zig:1069 | 반환값 무시. |
| `ring_bell` | `setBellRinging` (2949) (switch :785) | Surface.zig:1170 | 반환값 무시. 후속: `MessageBeep`/`FlashWindowEx`. |
| `selection_changed` | 명시적 no-op (787-788) (switch :788) | Surface.zig:2492 | 반환값 무시. |
| `undo` | 미구현 (831) (switch :831) | App.zig:458, Surface.zig:5018 (반환값 사용) | binding false. 기본 binding 은 macOS 만(Config.zig:7230-7248). |
| `redo` | 미구현 (832) (switch :832) | App.zig:460, Surface.zig:5024 (반환값 사용) | 위와 같음. |
| `check_for_updates` | 미구현 (830) (switch :830) | App.zig:456 | 반환값 무시. |
| `show_child_exited` | `surface.childExited` overlay (3052) (switch :796) | Surface.zig:1314 (반환값 사용), Surface.zig:1341 (반환값 사용) | false 면 코어가 terminal 에 "Process exited. Press any key to close the terminal." 을 출력(Surface.zig:1339-1365)하거나 비정상 종료 메시지를 쓴다(1325). 동작에 충분. |
| `progress_report` | `setProgressReport` (2757) (switch :767) | Surface.zig:1180 | 반환값 무시. 후속: `ITaskbarList3`. |
| `show_on_screen_keyboard` | `showOnScreenKeyboard` (3178) (switch :812) | Surface.zig:5688 (반환값 사용) | binding false. |
| `command_finished` | `commandFinished` 알림 (3276) (switch :813) | Surface.zig:1213 | 반환값 무시. |
| `start_search` | `setSearchActive(true)` overlay (2966) (switch :816) | Surface.zig:5126 (반환값 사용), Surface.zig:5136 (반환값 사용) | 기본 binding performable(Config.zig:7088-7091) → false 면 키가 terminal 로 간다. |
| `end_search` | `setSearchActive(false)` (2973) (switch :817) | Surface.zig:5154 | 반환값 무시. |
| `search_total` | `setSearchTotal` (2980) (switch :818) | Surface.zig:1226 | 반환값 무시. |
| `search_selected` | `setSearchSelected` (2987) (switch :819) | Surface.zig:1234 | 반환값 무시. |
| `readonly` | `setReadonly` 표시 (3285) (switch :814) | Surface.zig:5616 | 반환값 무시. 상태는 코어가 바꾼다(Surface.zig:5614-5621). |
| `copy_title_to_clipboard` | `copyTitleToClipboard` (2149) (switch :709) | Surface.zig:5293 (반환값 사용) | binding false. |
| `resize_window` | `Window.resizeSurface` (2925) (switch :783) | Surface.zig:2007 | CSI 8 t. `vt-window-resize-allowed` 검사 후(Surface.zig:1988) `try` 호출. false 안전. |
| `set_window_theme` | style manager + runtime CSS (2816) (switch :777) | App.zig:443 | 반환값 무시. 후속: `DwmSetWindowAttribute`. |

### (3) 범위 밖: tab, split, 여러 창, 별도 창 UI (17개)

모두 `return false`. 코어가 반환값을 binding 결과로만 쓰므로 안전하다.

| action | GTK 처리 (application.zig) | 코어 호출 위치 | 처리하지 않을 때 코어 동작 / Win32 메모 |
|---|---|---|---|
| `new_window` | `Action.newWindow` 로 Window+첫 tab 생성 (2587-2650) (switch :750) | App.zig:306 | 반환값 무시. ctrl+shift+n(Config.zig:6911-6915)은 소비되고 아무 일 없음. 첫 창은 GTK 처럼 이 action 을 거치지 않아도 된다: `run()` 이 직접 만든다(GTK 는 activate 에서 `core().newWindow` 호출, application.zig:1556). |
| `new_tab` | `Window.newTab` (2557) (switch :748) | Surface.zig:5509 (반환값 사용) | binding 결과가 false 가 되어 ctrl+shift+t 는 소비만 된다(기본 flag `consumed=true`, Binding.zig:33-34). |
| `new_split` | `split-tree.new-split` (2535) (switch :746) | Surface.zig:5553 (반환값 사용) | binding false → 소비만. |
| `toggle_tab_overview` | `Window.toggleTabOverview` (3220) (switch :808) | Surface.zig:5653 (반환값 사용) | binding false. |
| `toggle_quick_terminal` | winproto 가 지원하면 별도 quick terminal 창 (3106-3128) (switch :806) | App.zig:454 | 반환값 무시. 별도 창이므로 범위 밖. |
| `move_tab` | `Window.moveTab` (2491) (switch :743) | Surface.zig:5541 (반환값 사용) | 기본 binding 은 performable(Config.zig:7073-7083) 이라 false 면 키가 terminal 로 간다. |
| `goto_tab` | `Window.selectTab` (2350) (switch :725) | Surface.zig:5529 (반환값 사용) | ctrl+tab / ctrl+shift+tab(Config.zig:6897-6907)은 performable 이 아니라 소비만 된다. alt+N `goto_tab` 은 비 Darwin 에서 performable(Config.zig:7140-7186)이라 통과. |
| `goto_split` | `SplitTree.goto` (2318) (switch :721) | Surface.zig:5568 (반환값 사용) | 기본 binding performable → 통과. |
| `goto_window` | toplevel 목록 순회 (2376) (switch :723) | Surface.zig:5579 (반환값 사용) | binding false. |
| `resize_split` | split 이 없으면 false (2905) (switch :781) | Surface.zig:5588 (반환값 사용) | performable → 통과. GTK 도 split 이 없을 때 false. |
| `equalize_splits` | `split-tree.equalize` (2304) (switch :719) | Surface.zig:5602 (반환값 사용) | binding false. |
| `toggle_split_zoom` | split 이 없으면 false (3171) (switch :811) | Surface.zig:5608 (반환값 사용) | 기본 ctrl+shift+enter 는 performable 이 아니라 소비만. GTK 단일 split 에서도 같은 동작. |
| `inspector` | `controlInspector` 로 별도 inspector 창 (3267) (switch :729) | Surface.zig:5705 (반환값 사용) | binding false. 별도 창. |
| `show_gtk_inspector` | GTK 전용 `setInteractiveDebugging` (3062) (switch :798) | App.zig:457 | GTK 전용. |
| `export_terminal_io` | FileChooser 저장 dialog (2156) (switch :730) | inspector/widgets/termio.zig:383 (반환값 사용) | false 면 "does not support" warning 만 (termio.zig:394-396). inspector 의존. |
| `set_tab_title` | Tab title override (3004) (switch :793) | Surface.zig:5391 (반환값 사용) | binding false. |
| `move_tab_to_new_window` | `Window.moveTabToNewWindow` (2515) (switch :744) | Surface.zig:5547 (반환값 사용) | binding false. |

## 함께 확인된 함정

### quit_timer 와 Windows 기본값

코어는 마지막 Surface 가 사라지면 `quit_timer: start` 를, Surface 가 생기면 `stop` 을 보낸다 (App.zig:214-223, 249-257). GTK 는 `quit-after-last-window-closed` 가 true 일 때만 종료 timer 를 건다 (application.zig:866-889). 그런데 이 설정의 기본값은 `builtin.target.os.tag == .linux` 이므로 Windows 에서는 **false** 다 (Config.zig:2663). GTK 방식을 그대로 옮기면 단일 창을 닫아도 process 가 남는다. 단일 창 Win32 는 `WM_DESTROY` 에서 `PostQuitMessage` 로 message loop 를 끝내고, `quit_timer` 는 no-op 으로 둔다. Microsoft 문서도 `PostQuitMessage` 를 "typically used in response to a WM_DESTROY message" 로 설명한다 ([PostQuitMessage](https://learn.microsoft.com/en-us/windows/win32/api/winuser/nf-winuser-postquitmessage)).

### open_url 과 untrusted link

`OpenUrl.Kind` 문서는 `unknown` 과 `osc8` 이 terminal 출력에서 오므로 "apprts must check them before opening" 이라고 한다 (action.zig:963-967, 971-989). 코어 fallback `internal_os.open` 은 macOS 에서만 이 둘을 거부하고 (os/open.zig:27-32), Windows 에서는 그대로 `rundll32 url.dll,FileProtocolHandler` 에 넘긴다 (os/open.zig:36). 그래서 `open_url` 을 false 로 두면 OSC 8 link 가 검사 없이 열린다. Win32 는 kind 가 `unknown`/`osc8` 이면 scheme 을 확인한 뒤 `ShellExecuteW` 로 연다 ([ShellExecuteW](https://learn.microsoft.com/en-us/windows/win32/api/shellapi/nf-shellapi-shellexecutew)).

### render 와 frame handoff

`render` 는 renderer 가 새 frame 을 밀어 넣었다는 알림이다 (Surface.zig:1804-1814). 이 호출은 surface mailbox 의 `.redraw` message 를 처리하는 `handleMessage` 에서 나오고 (Surface.zig:1154), `handleMessage` 는 "Called from the app thread" 다 (Surface.zig:1015). 즉 apprt 의 `core_app.tick()` 안, UI thread 에서 도착한다. GTK 는 이것을 `framePushed` 로 받고 (surface.zig:864), 그리기 시점에 `core.renderer.takeFrame()` 으로 최신 frame 을 가져간다 (render_surface.zig:187). 표시할 수 없으면 `reportPresentationHealth(.unhealthy)` 를 보낸다 (render_surface.zig:198, Surface.zig:958-969). renderer 는 health 가 healthy 가 아니면 CPU memory frame(RGBA8, premultiplied, `width * 4` stride)을 내보낸다 (src/renderer/OpenGL.zig:281-327). 따라서 이 action 을 처리하지 않으면 첫 frame 부터 화면이 갱신되지 않는다.

### close 경로

core `Surface.close()` 는 `rt_surface.close(needsConfirmQuit())` 를 부른다 (Surface.zig:881-885, 995-1013). `close_tab: this`, `close_window`, `quit` 셋 다 단일 창에서는 "확인이 필요하면 묻고 창을 닫는다" 로 수렴하므로 한 함수로 구현할 수 있다.

### 완전한 switch 유지

GTK 는 `else` 없이 71개를 모두 나열하고 "The unhandled case must be explicit in the switch above" 라고 적는다 (application.zig:821-841). action 이 추가되면 compile error 가 나므로 upstream 쪽 변경을 놓치지 않는다. Win32 도 같은 모양을 따른다.

## App/Surface 가 구현해야 하는 함수

### module (`src/apprt/win32.zig`)

`src/apprt/gtk.zig:1-4` 가 "The required comptime API for any apprt" 로 묶은 것과 같다.

| 이름 | 필수 | 근거 |
|---|---|---|
| `App` | 필수 | apprt.zig:52 |
| `Surface` | 필수 | apprt.zig:53 |
| `resourcesDir(alloc)` | 필수 | global.zig:219 |
| `pre_exec`, `post_fork` | 선택 (`@hasDecl`) | Command.zig:145-154, termio/Exec.zig:1064-1066. POSIX fork 용이라 Win32 는 생략 |
| `CAPI` | 선택 | main_c.zig:42 (lib 전용) |

선택 장치는 `src/apprt.zig:43-50` 의 `runtime` switch 와 `src/apprt/runtime.zig` 의 `Runtime` enum 이다. `-Dapp-runtime=win32` 를 넣으려면 두 곳에 `win32` 를 추가해야 하고, `InitialSize.getGObjectType` 같은 `switch (build_config.app_runtime)` 들(action.zig:748-755, Config.zig:9431, 10159, Binding.zig:1010, font/face.zig:61, datastruct/split_tree.zig:1332)도 `win32 => void` 분기가 필요하다. 이 switch 들은 exhaustive 라 분기를 빠뜨리면 compile error 가 난다.

### App (코어가 호출)

| 함수 | 근거 | 메모 |
|---|---|---|
| `init(self, core_app, opts: struct {})` | main_ghostty.zig:104-105 | GTK 도 opts 를 쓰지 않는다 (gtk/App.zig:30-43) |
| `run(self) !void` | main_ghostty.zig:114 | message loop. 첫 창 생성 포함 |
| `terminate(self)` | main_ghostty.zig:106 | |
| `wakeup(self)` | App.zig:550-565 | 다른 thread 에서 mailbox push 후 호출된다. Win32: `PostMessageW` 로 UI thread 를 깨우고, 그 message 에서 `core_app.tick()` (GTK: application.zig:583) |
| `performAction(self, target, comptime action, value) !bool` | action.zig:54-62, 이 문서의 표 | |
| `performIpc(alloc, target, comptime action, value) !bool` (static) | cli/new_window.zig:247, cli/new_tab.zig:260, cli/toggle_quick_terminal.zig:76 | MVP 는 `none.zig:10-17` 처럼 항상 false |
| `startQuitTimer` | main_ghostty.zig:111 (`@hasDecl`) | 선택. 생략 |
| `keyboardLayout()` | Surface.zig:3441-3452 | macOS 에서만 analyze 되는 경로라 불필요 |

### Surface (코어가 `rt_surface.*` 로 호출)

| 함수 | 근거 |
|---|---|
| `core(self) *CoreSurface` | App.zig:234 |
| `rtApp(self) *App` | App.zig:217, 251 |
| `close(self, process_active: bool)` | Surface.zig:884 |
| `getTitle(self) ?[:0]const u8` | Surface.zig:1045 |
| `getContentScale(self) !apprt.ContentScale` | Surface.zig:511, 1951, 1996, 2138, 2243, 2692 |
| `getSize(self) !apprt.SurfaceSize` | Surface.zig:540 |
| `getCursorPos(self) !apprt.CursorPos` | Surface.zig:1257 외 11곳 |
| `supportsClipboard(self, apprt.Clipboard) bool` | Surface.zig:4248. Win32 는 `.standard` 만 true |
| `clipboardRequest(self, type, state) !apprt.ClipboardReadResult` | Surface.zig:6320 |
| `setClipboard(self, type, contents, confirm) !void` | Surface.zig:2343 외 5곳, inspector/widgets/termio.zig:363 |
| `defaultTermioEnv(self) !std.process.Environ.Map` | Surface.zig:668 |
| `renderDeviceOptions(self) !renderer.Device.Options` | Surface.zig:566 |

`deinit`, `redrawInspector` 는 GTK 에 있지만 코어가 `rt_surface` 로 부르지 않는다 (`rg "rt_surface\.(deinit|redrawInspector)" src` 결과 없음).

### apprt 가 코어로 넘겨야 하는 호출 (반대 방향)

GTK 의 호출 위치를 기준으로 Win32 가 window message 에서 불러야 하는 코어 API 다.

| 코어 API | 정의 | GTK 호출 예 | Win32 대응 |
|---|---|---|---|
| `CoreApp.tick` | App.zig:170 | application.zig:583 | wakeup message |
| `CoreApp.addSurface` / `deleteSurface` | App.zig:208, 228 | surface.zig:3642, 2014 | 창 생성/파괴 |
| `CoreSurface.init` | Surface.zig:477 | surface.zig:3684 | `WM_CREATE` 이후 |
| `keyCallback` | Surface.zig:2830 | surface.zig:1481, 3470 | `WM_KEYDOWN`/`WM_SYSKEYDOWN` |
| `preeditCallback` | Surface.zig:2707 | surface.zig:3367, 3389 | `WM_IME_COMPOSITION` (조합 중) |
| `textCallback` | Surface.zig:3463 | - | `WM_IME_COMPOSITION` (`GCS_RESULTSTR`) |
| `imePoint` | Surface.zig:2242 | - | 후보창 위치 (`ImmSetCandidateWindow`) |
| `sizeCallback` / `contentScaleCallback` | Surface.zig:2638, 3826 | surface.zig:3601-3606 | `WM_SIZE` / `WM_DPICHANGED` |
| `focusCallback` / `occlusionCallback` | Surface.zig:3503, 3474 | surface.zig:2982, 3546 | `WM_SETFOCUS`/`WM_KILLFOCUS` / 최소화 |
| `mouseButtonCallback` / `cursorPosCallback` / `scrollCallback` | Surface.zig:3979, 4739, 3678 | surface.zig:3030, 3157, 3229 | mouse message |
| `colorSchemeCallback` | Surface.zig:4936 | application.zig:1648 | 후속 (`WM_SETTINGCHANGE`) |
| `completeClipboardRequest` | Surface.zig:6076 | surface.zig:4384 외 | clipboard 읽기 완료 |
| `renderer.takeFrame` / `reportPresentationHealth` | renderer/generic.zig:1070, Surface.zig:961 | render_surface.zig:187, 198 | `WM_PAINT` |

## Win32 대응에 쓴 Microsoft 문서

- [WM_SETCURSOR](https://learn.microsoft.com/en-us/windows/win32/menurc/wm-setcursor): `mouse_shape`. mouse 가 창 안에서 움직이고 capture 되지 않았을 때 오는 message 라 여기서 `SetCursor` 한다.
- [ShellExecuteW](https://learn.microsoft.com/en-us/windows/win32/api/shellapi/nf-shellapi-shellexecutew): `open_url`, 후속 `open_config`.
- [PostQuitMessage](https://learn.microsoft.com/en-us/windows/win32/api/winuser/nf-winuser-postquitmessage): `quit`, `close_window`, `quit_timer` 대체.
- [How do I switch a window between normal and fullscreen? (The Old New Thing)](https://devblogs.microsoft.com/oldnewthing/20100412-00/?p=14353): `toggle_fullscreen`. `WS_OVERLAPPEDWINDOW` 제거, placement 저장, monitor 크기로 `SetWindowPos(... SWP_FRAMECHANGED)`, 복귀 시 역순.
- [WM_GETMINMAXINFO](https://learn.microsoft.com/en-us/windows/win32/winmsg/wm-getminmaxinfo): 후속 `size_limit`.
- [FlashWindowEx](https://learn.microsoft.com/en-us/windows/win32/api/winuser/nf-winuser-flashwindowex): 후속 `ring_bell`.

## 권고

1. **(1) 필수 10개만 구현하고 나머지 61개는 `return false`** 로 시작한다: `quit`, `close_window`, `close_tab`(`.this` 만), `render`, `set_title`, `mouse_shape`, `open_url`, `reload_config` + `config_change`, `toggle_fullscreen`.
2. `performAction` 은 GTK 처럼 `else` 없는 exhaustive switch 로 쓴다. 미구현은 한 덩어리로 모아 `log.warn` + `return false`. 어떤 분기도 error 를 내지 않는다.
3. 닫기 계열(`quit`, `close_window`, `close_tab: this`, `rt_surface.close`)은 "`needsConfirmQuit` 이면 확인 → `DestroyWindow`" 하나로 합치고, 프로세스 종료는 `WM_DESTROY` → `PostQuitMessage` 가 맡는다. `quit_timer` 에 의존하지 않는다.
4. `open_url` 은 `unknown`/`osc8` 의 scheme 을 확인한 뒤 `ShellExecuteW` 를 쓴다. false 로 두면 코어가 검사 없이 `rundll32` 로 연다.
5. MVP 직후 후속 1순위(작고 체감 큼): `open_config`(`open_url` 재사용), `initial_size`, `size_limit`, `toggle_maximize`, `ring_bell`, `mouse_visibility`.

## 열린 질문

- **WGL 과 `renderDeviceOptions`**: 현재 OpenGL renderer 는 EGL 기반이다. `renderer.Device.Options` 는 EGL display 만 받고 (src/renderer/opengl/Device.zig:19-24), 기본값은 `EGL_PLATFORM_SURFACELESS_MESA` 다 (Device.zig:43-44). WGL 로 offscreen context 를 만들려면 renderer 쪽 `Device`/`threadEnter` 변경이 필요하다. 이는 "다른 플랫폼 코드 무변경" 원칙과 부딪힐 수 있으므로 renderer ticket 에서 정해야 한다. 이 문서의 `render` 분류는 renderer 가 어떤 방식이든 `takeFrame` 으로 frame 을 넘긴다는 전제에 의존한다.
- **ctrl+shift+w 의 의미**: 비 Darwin 기본값에서 `close_surface` 가 `close_tab: this` 로 덮어써지는 것이 의도인지(Config.zig:6916-6940) upstream 에 확인하지 않았다. 어느 쪽이든 Win32 가 `close_tab: this` 를 처리하면 결과는 같다.
