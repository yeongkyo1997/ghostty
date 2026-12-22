@echo off
rem PROTOTYPE, throwaway. Builds with zig cc if missing, then runs.
setlocal
set HERE=%~dp0
set ZIG=zig
where zig >nul 2>nul || set ZIG=%USERPROFILE%\tools\zig-x86_64-windows-0.17.0\zig.exe
if not exist "%HERE%vsync-proto.exe" (
  "%ZIG%" cc -O2 -target x86_64-windows-gnu -o "%HERE%vsync-proto.exe" "%HERE%vsync_proto.c" -lopengl32 -lgdi32 -luser32 -lwinmm -ldwmapi || exit /b 1
)
"%HERE%vsync-proto.exe" %*
