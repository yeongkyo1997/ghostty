// PROTOTYPE, throwaway. Raw ConPTY output throughput with the overlapped named pipe
// loop decided in "Windows에서 pty 읽기 스레드를 종료하는 방식", for several buffer sizes.
// Usage: pty_throughput <file>          child runs "cmd /c type <file>" (one write per line)
//        pty_throughput <file> --bulk   child writes 64 KiB per console write
#include <windows.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
static HANDLE quit; static HANDLE rd; static DWORD bufsz;
static volatile LONG64 total, reads; static double t_first, t_last; static LARGE_INTEGER qpf;
static double now_ms(void) { LARGE_INTEGER t; QueryPerformanceCounter(&t); return t.QuadPart * 1000.0 / qpf.QuadPart; }
static DWORD WINAPI reader(void *a) {
  (void)a; char *b = malloc(bufsz); OVERLAPPED ov = {0}; ov.hEvent = CreateEventA(NULL, TRUE, FALSE, NULL);
  HANDLE hs[2] = {quit, ov.hEvent};
  for (;;) {
    DWORD n = 0;
    if (!ReadFile(rd, b, bufsz, NULL, &ov) && GetLastError() != ERROR_IO_PENDING) break;
    if (WaitForMultipleObjects(2, hs, FALSE, INFINITE) == WAIT_OBJECT_0) { CancelIoEx(rd, &ov); GetOverlappedResult(rd, &ov, &n, TRUE); break; }
    if (!GetOverlappedResult(rd, &ov, &n, TRUE)) break;
    t_last = now_ms(); if (!total) t_first = t_last;
    InterlockedAdd64(&total, n); InterlockedIncrement64(&reads);
  }
  return 0;
}
static ULONGLONG ft(FILETIME f) { return ((ULONGLONG)f.dwHighDateTime << 32) | f.dwLowDateTime; }
static int child(const char *f) { // bulk writer: 64 KiB per console write
  SetConsoleOutputCP(65001); HANDLE o = CreateFileA("CONOUT$", GENERIC_READ | GENERIC_WRITE, 3, NULL, OPEN_EXISTING, 0, NULL);
  FILE *fp = fopen(f, "rb"); static char b[65536]; size_t n; DWORD w;
  while ((n = fread(b, 1, sizeof b, fp)) > 0) if (!WriteFile(o, b, (DWORD)n, &w, NULL)) return 2;
  return 0;
}
int main(int argc, char **argv) {
  if (argc < 2) return 1;
  if (argc > 2 && !strcmp(argv[1], "--child")) return child(argv[2]);
  int bulk = argc > 2 && !strcmp(argv[2], "--bulk"); char self[MAX_PATH]; GetModuleFileNameA(NULL, self, MAX_PATH);
  QueryPerformanceFrequency(&qpf);
  DWORD cfg[][2] = {{1024, 4096}, {4096, 4096}, {65536, 4096}, {1024, 65536}, {65536, 65536}, {65536, 1048576}};
  printf("read_buf,pipe_buf,round,out_MB,secs,MB_per_s,reads,avg_read,reader_cpu_pct\n");
  for (int round = 0; round < 3; round++) for (int i = 0; i < 6; i++) {
    bufsz = cfg[i][0]; total = reads = 0; t_first = t_last = 0;
    char name[128]; sprintf(name, "\\\\.\\pipe\\vsync-proto-%lu-%d-%d", GetCurrentProcessId(), round, i);
    rd = CreateNamedPipeA(name, PIPE_ACCESS_INBOUND | FILE_FLAG_FIRST_PIPE_INSTANCE | FILE_FLAG_OVERLAPPED, PIPE_TYPE_BYTE, 1, cfg[i][1], cfg[i][1], 0, NULL);
    HANDLE wr = CreateFileA(name, GENERIC_WRITE, 0, NULL, OPEN_EXISTING, 0, NULL), inr, inw; CreatePipe(&inr, &inw, NULL, 0);
    if (rd == INVALID_HANDLE_VALUE || wr == INVALID_HANDLE_VALUE) { puts("pipe failed"); return 1; }
    HPCON pc; COORD sz = {120, 40}; if (FAILED(CreatePseudoConsole(sz, inr, wr, 0, &pc))) { puts("conpty failed"); return 1; }
    quit = CreateEventA(NULL, TRUE, FALSE, NULL);
    HANDLE th = CreateThread(NULL, 0, reader, NULL, 0, NULL);
    SIZE_T n = 0; InitializeProcThreadAttributeList(NULL, 1, 0, &n);
    STARTUPINFOEXA si = {0}; si.StartupInfo.cb = sizeof si; si.StartupInfo.dwFlags = STARTF_USESTDHANDLES; // null handles: do not leak our redirected stdout into the child
     si.lpAttributeList = malloc(n);
    InitializeProcThreadAttributeList(si.lpAttributeList, 1, 0, &n);
    UpdateProcThreadAttribute(si.lpAttributeList, 0, PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE, pc, sizeof pc, NULL, NULL);
    char cmd[1024]; if (bulk) snprintf(cmd, sizeof cmd, "\"%s\" --child \"%s\"", self, argv[1]); else snprintf(cmd, sizeof cmd, "cmd.exe /c type \"%s\"", argv[1]); PROCESS_INFORMATION pi;
    if (!CreateProcessA(NULL, cmd, NULL, NULL, FALSE, EXTENDED_STARTUPINFO_PRESENT, NULL, NULL, &si.StartupInfo, &pi)) { puts("spawn failed"); return 1; }
    WaitForSingleObject(pi.hProcess, 60000);
    while (now_ms() - t_last < 300) Sleep(20);
    FILETIME c, e, k, u; GetThreadTimes(th, &c, &e, &k, &u);
    double s = (t_last - t_first) / 1000, mb = total / 1048576.0;
    printf("%lu,%lu,%d,%.1f,%.2f,%.1f,%lld,%.0f,%.0f\n", cfg[i][0], cfg[i][1], round, mb, s, mb / s, (long long)reads, (double)total / reads, (ft(k) + ft(u)) / 1e7 / s * 100); fflush(stdout);
    SetEvent(quit); WaitForSingleObject(th, 5000); CloseHandle(rd); ClosePseudoConsole(pc);
    CloseHandle(wr); CloseHandle(inr); CloseHandle(inw); CloseHandle(pi.hProcess); CloseHandle(pi.hThread); CloseHandle(th); CloseHandle(quit);
  }
  return 0;
}
