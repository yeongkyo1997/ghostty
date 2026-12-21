@echo off
rem PROTOTYPE, throwaway. Builds present-proto.exe with zig cc if missing, then runs it.
setlocal
set HERE=%~dp0
set ZIG=zig
where zig >nul 2>nul || set ZIG=%USERPROFILE%\tools\zig-x86_64-windows-0.17.0\zig.exe
if not exist "%HERE%present-proto.exe" (
  "%ZIG%" cc -O2 -target x86_64-windows-gnu -o "%HERE%present-proto.exe" "%HERE%present_proto.c" -lopengl32 -lgdi32 -luser32 -lwinmm || exit /b 1
)
"%HERE%present-proto.exe" %*
