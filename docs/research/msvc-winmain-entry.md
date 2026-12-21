# MSVC 링크에서 WinMain 진입점을 처리하는 방법

- Ticket: https://github.com/yeongkyo1997/ghostty/issues/11
- 재현 기준: `task/win32-build-env` (`f6549a12f`), `zig build -Dapp-runtime=win32` (Config.zig가 네이티브 Windows 기본 ABI를 `msvc`로 강제한다, `src/build/Config.zig:136-146`)
- 환경: Zig 0.17.0 (`C:\Users\windm\tools\zig-x86_64-windows-0.17.0`), MSVC 14.52.37025, Windows SDK 10.0.26100.0, Windows 11 build 26300
- 범위: `ghostty.exe` 의 진입점과 subsystem, 그리고 CLI 액션(`ghostty +version` 등)의 콘솔 출력

## 질문

`src/build/GhosttyExe.zig:44-50` 은 Windows에서 `exe.subsystem = .windows` 로 설정한다. MSVC ABI로 링크하면 `WinMain` 이 미해결 심볼로 남는다. GNU(mingw) 타깃은 괜찮다. 후보는 (a) `exe.entry` 로 `mainCRTStartup`/`wmainCRTStartup` 지정, (b) `wWinMain` export, (c) Zig 0.17 `std.start` 동작에 맞추기. 다른 플랫폼 코드를 건드리지 않는다는 원칙과, GUI subsystem에서 CLI 액션이 콘솔에 출력할 수 있는지도 따진다.

## 요약

- **권장: (a) MSVC ABI일 때만 `exe.entry = .{ .symbol_name = "mainCRTStartup" }`.** 빌드 스크립트의 Windows 분기 안에서 4줄로 끝나고, 다른 플랫폼과 GNU 타깃의 동작은 바뀌지 않는다. 실제 ghostty 빌드에서 `WinMain` 이 미해결 목록에서 사라지는 것을 확인했다 (남은 것은 기존에 알던 EGL 15개와 `close`/`write`).
- (c)를 따져 보면 결론이 (a)와 같다. `std.start` 는 libc를 링크하고 root에 `main` 이 있으면 C `main` 만 export 한다. `WinMain` 은 만들지 않는다. MSVC CRT에서 C `main` 을 부르는 진입점은 `mainCRTStartup` 이다.
- `wmainCRTStartup` 은 안 된다. Zig가 `wmain` 을 export 하지 않아 `wmain` 이 미해결이 된다 (실측).
- (b) `wWinMain` 은 링크와 실행 모두 되지만, 모든 플랫폼이 공유하는 `src/main.zig` 에서 MSVC일 때 `main` 을 숨겨야 하고, `std.start` 가 `main` 앞뒤로 하는 일(세그폴트 핸들러, 인자/환경 구성)을 손으로 다시 해야 한다. 원칙과 유지보수 양쪽에서 (a)보다 나쁘다.
- CLI 출력: GUI subsystem 프로세스는 콘솔에서 실행해도 표준 핸들이 NULL이라 출력이 사라진다. **CLI 액션일 때만** `AttachConsole(ATTACH_PARENT_PROCESS)` 후 `CONOUT$` 를 열어 `SetStdHandle` 하면 Zig의 `std.Io.File.stdout()` 까지 반영되어 출력된다 (실측). 단, 대화형 cmd/PowerShell은 GUI 프로세스를 기다리지 않으므로 프롬프트와 출력이 섞일 수 있다. 파이프나 파일로 리디렉션하면 attach 없이도 출력된다.
- 대안 (e): Windows 11 24H2(build 26100)+ 전용인 `consoleAllocationPolicy=detached` 매니페스트 + `/SUBSYSTEM:CONSOLE`. WinMain 문제 자체가 없어지고, 셸이 종료를 기다리며, Explorer 실행 시 콘솔 창도 생기지 않는다 (실측). 다만 그보다 오래된 Windows에서는 Explorer로 실행할 때 콘솔 창이 붙는다. 최소 지원 Windows 버전을 정한 뒤 고를 사람의 결정으로 남긴다.

## 1. 원인

### 1.1 lld가 고르는 기본 진입점

Zig는 Windows 실행 파일을 `lld-link` 로 링크한다. 재현 빌드의 `--verbose-link` 출력에는 `-SUBSYSTEM:windows,6.0` 이 있고 `-ENTRY` 는 없다. 그래서 lld가 기본 진입점을 고른다. `lld/COFF/SymbolTable.cpp` 의 `SymbolTable::findDefaultEntry` ([LLVM main](https://github.com/llvm/llvm-project/blob/main/lld/COFF/SymbolTable.cpp)):

```cpp
  if (ctx.config.mingw)
    return mangle(ctx.config.subsystem == IMAGE_SUBSYSTEM_WINDOWS_GUI
                      ? "WinMainCRTStartup"
                      : "mainCRTStartup");
  if (ctx.config.subsystem == IMAGE_SUBSYSTEM_WINDOWS_GUI) {
    if (findUnderscoreMangle("wWinMain")) {
      if (!findUnderscoreMangle("WinMain"))
        return mangle("wWinMainCRTStartup");
      ...
    }
    return mangle("WinMainCRTStartup");
  }
  ...
  return mangle("mainCRTStartup");
```

MSVC 문서도 같은 규칙을 적는다. [/ENTRY](https://learn.microsoft.com/en-us/cpp/build/reference/entry-entry-point-symbol): "**WinMainCRTStartup** (or **wWinMainCRTStartup**) — An application that uses /SUBSYSTEM:WINDOWS; calls `WinMain` (or `wWinMain`)", "**mainCRTStartup** (or **wmainCRTStartup**) — An application that uses /SUBSYSTEM:CONSOLE; calls `main` (or `wmain`)". [/SUBSYSTEM](https://learn.microsoft.com/en-us/cpp/build/reference/subsystem-specify-subsystem): "The choice of subsystem affects the entry point symbol (or entry point function) that the linker will select."

### 1.2 MSVC CRT와 mingw CRT의 차이

- **MSVC**: `WinMainCRTStartup` 은 `libcmt.lib(exe_winmain.obj)` 에 있고 `WinMain` 을 부른다. 재현 오류가 그대로 이것이다:

  ```
  error: lld-link: undefined symbol: WinMain
      note: referenced by ...\vcstartup\src\startup\exe_common.inl:102
      note:               libcmt.lib(exe_winmain.obj):(int __cdecl invoke_main(void))
  ```
- **mingw**: Zig가 링크하는 `crt2.obj` 는 `lib/libc/mingw/crt/crtexe.c` 다. 여기서 `WinMainCRTStartup` 과 `mainCRTStartup` 은 `__mingw_app_type` 값(1/0)만 다르고 둘 다 `__tmainCRTStartup` → `main` 을 부른다 (`crtexe.c:133-147`, `:276`). 그래서 GNU 타깃은 GUI subsystem이어도 `main` 만 있으면 링크된다.

### 1.3 Zig 0.17 `std.start` 가 export 하는 것

`lib/std/start.zig:32-55` (설치된 0.17.0):

- `builtin.link_libc and @hasDecl(root, "main")` 이면 C callconv `main` 하나만 export 한다 (`:32-37`). ghostty는 libc를 링크하고 `src/main.zig` 가 `pub const main` 을 둔다. 이 분기가 먼저 걸린다.
- `wWinMain` 은 libc를 링크하면서 root에 `main` 이 **없고** `wWinMain` 이 있을 때만 export 한다 (`:38-41`).
- libc 없이 링크할 때만 `wWinMainCRTStartup` 을 직접 export 한다 (`:42-55`). ghostty에는 해당하지 않는다.
- `root.WinMain` 은 `@compileError("WinMain not supported; declare wWinMain or main instead")` 다 (`:47-50`).
- export 된 C `main` 은 Windows에서 argc/argv/envp를 버리고 PEB의 `CommandLine` 으로 `callMain` 을 부른다 (`:744-750`). 그래서 CRT가 ANSI `main` 을 부르든 무엇을 넘기든 Zig 쪽 인자 처리는 같다.

정리: Zig 0.17은 "libc + `main` + MSVC + GUI subsystem" 조합에 `WinMain` shim을 주지 않는다. 링커에 "C `main` 을 부르는 CRT 진입점"을 알려 주는 것이 Zig 동작에 맞추는 방법이고, 그것이 (a)다.

## 2. 후보별 실측

최소 재현 프로젝트(libc 링크, root `main`, `-Dtarget=x86_64-windows-msvc`, subsystem windows)를 만들어 확인했다. 결과는 아래와 같다.

| 변형 | 링크 | 실행 | PE 헤더 (dumpbin) |
| --- | --- | --- | --- |
| MSVC, 기본 | 실패: `undefined symbol: WinMain` | - | - |
| MSVC, `entry = mainCRTStartup` | 성공 | 출력 정상, 종료 코드 7 그대로 | entry `mainCRTStartup`, subsystem 2 (Windows GUI) |
| MSVC, `entry = wmainCRTStartup` | 실패: `undefined symbol: wmain` (`exe_wmain.obj`) | - | - |
| MSVC, root에 `main` 없이 `wWinMain` (b) | 성공 | 출력 정상, 종료 코드 9 그대로 | entry `wWinMainCRTStartup`, subsystem 2 |
| GNU, 기본 | 성공 | 정상 | - |
| GNU, `entry = mainCRTStartup` | 성공 | 정상 | - |

Zig는 `exe.entry = .{ .symbol_name = ... }` 를 `lld-link -ENTRY:<name>` 으로 넘긴다 (`--verbose-link` 로 확인).

### 2.1 실제 ghostty 빌드에 (a) 적용

`task/win32-build-env` 를 별도 worktree에 체크아웃해 `zig build -Dapp-runtime=win32` 의 미해결 심볼을 비교했다.

- 적용 전: `WinMain`, `close`, `write`, EGL 15개
- 적용 후: `close`, `write`, EGL 15개 (**`WinMain` 만 사라짐**)

적용한 diff:

```diff
--- a/src/build/GhosttyExe.zig
+++ b/src/build/GhosttyExe.zig
@@ -44,6 +44,12 @@ pub fn init(b: *std.Build, cfg: *const Config, deps: *const SharedDeps) !Ghostty
     switch (cfg.target.result.os.tag) {
         .windows => {
             exe.subsystem = .windows;
+            // With /SUBSYSTEM:WINDOWS the linker defaults the entry to
+            // WinMainCRTStartup. The MSVC CRT's version calls WinMain, but
+            // std.start only exports main. Use the CRT's main entry instead.
+            if (cfg.target.result.abi == .msvc) {
+                exe.entry = .{ .symbol_name = "mainCRTStartup" };
+            }
             exe.root_module.addWin32ResourceFile(.{
                 .file = b.path("dist/windows/ghostty.rc"),
             });
```

남은 `close`/`write` 는 [#8](https://github.com/yeongkyo1997/ghostty/issues/8), EGL은 [#9](https://github.com/yeongkyo1997/ghostty/issues/9) 범위다. 그래서 ghostty.exe 자체의 실행은 아직 확인할 수 없다. 실행은 위 최소 재현으로 대신 확인했다.

### 2.2 조건을 `abi == .msvc` 로 좁히는 이유

GNU 타깃에서도 `mainCRTStartup` 은 링크되고 실행된다. 하지만 mingw의 `mainCRTStartup` 은 `__mingw_app_type = 0` (콘솔 앱)으로 설정해 `WinMainCRTStartup` (`= 1`)과 런타임 동작이 미세하게 다르다 (`crtexe.c:133-147`). 지금 동작하는 GNU 경로를 바꿀 이유가 없으므로 MSVC로만 한정한다.

### 2.3 (b)를 고르지 않는 이유

(b)가 동작하려면 `std.start` 의 `:32` 분기를 피하도록 root에 `main` 이 없어야 한다. 즉 `src/main.zig` 의 `pub const main = entrypoint.main;` 을 `builtin.abi == .msvc` 로 감싸야 한다. 이 파일은 모든 플랫폼과 helpgen/mdgen/webgen 진입점이 공유한다. 또 `wWinMain` 안에서 `std.process.Init.Minimal` 을 PEB로 직접 만들고, `std.start.main` 이 하던 `maybeAttachSignalStack`/`maybeEnableSegfaultHandler` 같은 초기화를 다시 해야 한다 (`start.zig:744-750`). 최소 재현에서는 동작했지만, Zig 버전이 바뀔 때마다 `std.start` 내부를 따라가야 한다.

## 3. "다른 플랫폼 코드를 건드리지 않는다" 원칙

| 안 | 건드리는 곳 | 다른 플랫폼 영향 |
| --- | --- | --- |
| (a) | `src/build/GhosttyExe.zig` 의 `.windows` 분기 안, `abi == .msvc` 조건 | 없음. GNU 타깃도 그대로 |
| (b) | `src/main.zig` (공용 root) + 새 `wWinMain` | comptime으로 막을 수는 있지만 공용 파일을 수정 |
| (e) | `GhosttyExe.zig` `.windows` 분기 (subsystem) + `dist/windows/ghostty.manifest` | 없음. 단 Windows 버전 하한이 생김 |

## 4. CLI 액션의 콘솔 출력

### 4.1 GUI subsystem 프로세스의 표준 핸들

[AttachConsole](https://learn.microsoft.com/en-us/windows/console/attachconsole) Remarks: "This function is primarily useful to applications that were linked with /SUBSYSTEM:WINDOWS ... the standard handles retrieved with GetStdHandle will likely be invalid on startup until AttachConsole is called. The exception to this is if the application is launched with handle inheritance by its parent process."

Zig 0.17의 `std.Io.File.stdout()` 은 호출할 때마다 `peb().ProcessParameters.hStdOutput` 을 읽는다 (`lib/std/Io/File.zig:91-102`). `SetStdHandle` 은 이 PEB 값을 갱신하므로, 표준 핸들을 바꾼 뒤의 `stdout()` 호출에 반영된다.

### 4.2 실측 (최소 재현, MSVC + `mainCRTStartup` + GUI subsystem)

| 실행 방식 | attach 전 stdout | 결과 |
| --- | --- | --- |
| bash 파이프 (`probe \| cat`) | 파이프 핸들 | 출력됨, 종료 코드 전달됨 |
| 파일 리디렉션 (`> out.txt`) | 파일 핸들 | 출력됨 |
| 새 콘솔 창의 cmd 배치, attach 없음 | `NULL` | **출력 안 됨** (쓰기 오류) |
| 새 콘솔 창의 cmd 배치, `AttachConsole(ATTACH_PARENT_PROCESS)` + `CreateFileW("CONOUT$")` + `SetStdHandle` | `NULL` → `CONOUT$` | 출력됨, `GetConsoleMode` 성공(=tty), cmd의 `%ERRORLEVEL%` 이 7로 전달됨 |

attach 순서 (프로브에서 쓴 것):

1. `GetStdHandle(STD_OUTPUT_HANDLE)` 이 유효하면(리디렉션) 아무것도 하지 않는다.
2. `AttachConsole(ATTACH_PARENT_PROCESS)`. 부모에 콘솔이 없으면 `ERROR_INVALID_HANDLE` 로 실패하므로 그냥 넘어간다 (Explorer 실행).
3. 성공하면 `CreateFileW("CONOUT$", GENERIC_READ|GENERIC_WRITE, FILE_SHARE_READ|FILE_SHARE_WRITE, null, OPEN_EXISTING, 0, null)` 후 `SetStdHandle(STD_OUTPUT_HANDLE, h)`. stderr도 같은 방식.

### 4.3 남는 제약

- [Console Allocation Policy](https://learn.microsoft.com/en-us/windows/console/console-allocation-policy) 문서: GUI 앱은 "It'll neither be allocated a console, nor block execution inside a shell." 대화형 cmd/PowerShell에서 `ghostty +version` 을 치면 셸이 기다리지 않고 프롬프트를 먼저 그린다. 출력이 프롬프트 뒤에 섞여 보이고, 종료 코드도 셸 `$?`/`%ERRORLEVEL%` 로 잡히지 않는다. 배치 파일 안에서는 cmd가 기다렸다 (실측에서 ERRORLEVEL 7 전달).
- attach는 **CLI 액션 경로에서만** 해야 한다. GUI 실행 경로에서 부모 콘솔에 붙으면 그 콘솔의 Ctrl+C·창 닫기 이벤트가 ghostty에도 전달된다 (AttachConsole 문서: "A process can be attached to at most one console").
- 위치: `src/main_ghostty.zig` 의 액션 분기 직전에 `if (comptime builtin.os.tag == .windows)` 로 Windows 전용 헬퍼(예: `src/os/windows.zig` 쪽)를 부르는 것이 다른 플랫폼을 건드리지 않는 형태다.

### 4.4 대안 (e): `consoleAllocationPolicy=detached`

Console Allocation Policy 문서는 "seems like a graphical application when run from Explorer, but you can also write debug output to the console, if run inside an existing console session" 을 위해 `/SUBSYSTEM:CONSOLE` + 아래 매니페스트를 안내한다. 요구사항은 "Windows 11 24H2 (build 26100) or later" 다.

```xml
<consoleAllocationPolicy xmlns="http://schemas.microsoft.com/SMI/2024/WindowsSettings">detached</consoleAllocationPolicy>
```

이 PC(build 26300)에서 최소 재현(MSVC, subsystem console, 위 매니페스트를 .rc로 포함)을 실측했다.

| 실행 방식 | 콘솔 창 | stdout | 비고 |
| --- | --- | --- | --- |
| `Start-Process` (콘솔 없는 부모, Explorer와 같은 경로), 매니페스트 있음 | **없음** (`GetConsoleWindow()==0`) | NULL | GUI 앱처럼 동작 |
| 같은 실행, 매니페스트 없음 | 새 콘솔 창 생김 | 콘솔 | 대조군 |
| 콘솔 안의 cmd 배치, 매니페스트 있음 | 부모 콘솔 상속 | 콘솔, 출력됨 | ERRORLEVEL 7 전달, attach 코드 불필요 |
| bash 파이프 | - | 파이프 | 출력됨 |

ghostty 빌드에서도 MSVC일 때 `exe.subsystem = .console` 로 바꾸면 `WinMain` 이 미해결 목록에서 사라졌다 (lld가 `mainCRTStartup` 을 고름, 1.1절).

장점: `WinMain` 문제와 CLI 출력 문제를 한 번에 푼다. 셸이 기다리므로 종료 코드와 출력 순서가 Unix와 같다. 단점:

- 26100 미만 Windows는 매니페스트 항목을 모르므로, Explorer/시작 메뉴로 실행하면 ghostty가 살아 있는 동안 콘솔 창이 함께 뜬다.
- 콘솔에서 `ghostty` 로 GUI를 띄우면 셸이 ghostty 종료까지 막히고, 그 콘솔의 Ctrl+C를 ghostty도 받는다 (Linux에서 터미널로 실행할 때와 같은 동작).
- 기존 `ghostty.manifest` 를 수정해야 한다.

## 5. 결론과 다음 단계

1. 지금 할 것: 2.1절 diff (a)를 `GhosttyExe.zig` 에 넣는다. MSVC + GUI subsystem 링크의 `WinMain` 문제는 이것으로 끝난다.
2. CLI 출력은 별도 작업으로: CLI 액션 경로에서만 4.2절 attach 순서를 수행하는 Windows 전용 헬퍼. 대화형 셸이 기다리지 않는 제약은 문서화한다.
3. 사람이 정할 것: Windows 최소 지원 버전이 11 24H2 이상이면 (e)로 바꾸는 것이 사용자 경험이 더 낫다. 그 경우 (a)의 `entry` 지정과 attach 헬퍼는 필요 없다.

## 출처

- Zig 0.17.0 `lib/std/start.zig:15-92`, `:730-750` (설치본)
- Zig 0.17.0 `lib/std/Io/File.zig:91-102` (설치본)
- Zig 0.17.0 `lib/libc/mingw/crt/crtexe.c:125-147`, `:276` (설치본)
- LLVM `lld/COFF/SymbolTable.cpp` `findDefaultEntry`, `inferSubsystem`: https://github.com/llvm/llvm-project/blob/main/lld/COFF/SymbolTable.cpp
- Microsoft Learn /ENTRY: https://learn.microsoft.com/en-us/cpp/build/reference/entry-entry-point-symbol
- Microsoft Learn /SUBSYSTEM: https://learn.microsoft.com/en-us/cpp/build/reference/subsystem-specify-subsystem
- Microsoft Learn AttachConsole: https://learn.microsoft.com/en-us/windows/console/attachconsole
- Microsoft Learn Console Allocation Policy: https://learn.microsoft.com/en-us/windows/console/console-allocation-policy
- 실측: 최소 재현 프로젝트(`build.zig` + `main.zig`, 콘솔 진단을 파일로 기록), `dumpbin /headers`, ghostty `task/win32-build-env` 빌드의 미해결 심볼 비교
