// PROTOTYPE, throwaway. Never merge. Lives on branch prototype/win32-vsync.
//
// Question (wayfinder ticket "vsync 기본값과 출력 폭주 시 CPU 사용량"):
// With direct present on Windows, what should pace frames, and where does the CPU
// go while waiting for vsync? A strategy = finish before swap? / swap interval /
// finish after swap? / extra pacing wait. Per phase we record wall time AND CPU
// time of the render thread, so a wait that spins is visible.
//
// Run: run.bat                 interactive
//      run.bat --bench out.csv every strategy, about 1.5 minutes
// Keys: F1 / Shift+F1 next / previous strategy (live), F2 load: idle, flood120, flood,
//       F3 moving bar (look for tearing), F4 maximize, F5 1280x800,
//       other keys move the cursor and are measured. Stats are in the title bar.
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <GL/gl.h>
#include <mmsystem.h>
#include <dwmapi.h>
#include <stdio.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#define GL_FRAMEBUFFER 0x8D40
#define GL_READ_FRAMEBUFFER 0x8CA8
#define GL_DRAW_FRAMEBUFFER 0x8CA9
#define GL_COLOR_ATTACHMENT0 0x8CE0
#define GL_RENDERBUFFER 0x8D41
#define GL_FRAMEBUFFER_COMPLETE 0x8CD5
#define GL_VERTEX_SHADER 0x8B31
#define GL_FRAGMENT_SHADER 0x8B30
#define GL_COMPILE_STATUS 0x8B81
#define GL_LINK_STATUS 0x8B82
#define GL_BGRA 0x80E1
#define WGL_CONTEXT_MAJOR_VERSION_ARB 0x2091
#define WGL_CONTEXT_MINOR_VERSION_ARB 0x2092
#define WGL_CONTEXT_PROFILE_MASK_ARB 0x9126
#define WGL_CONTEXT_CORE_PROFILE_BIT_ARB 0x1
typedef char GLchar;

#define GLFUNCS(X) \
  X(void, glGenFramebuffers, (GLsizei, GLuint *)) \
  X(void, glDeleteFramebuffers, (GLsizei, const GLuint *)) \
  X(void, glBindFramebuffer, (GLenum, GLuint)) \
  X(GLenum, glCheckFramebufferStatus, (GLenum)) \
  X(void, glGenRenderbuffers, (GLsizei, GLuint *)) \
  X(void, glDeleteRenderbuffers, (GLsizei, const GLuint *)) \
  X(void, glBindRenderbuffer, (GLenum, GLuint)) \
  X(void, glRenderbufferStorage, (GLenum, GLenum, GLsizei, GLsizei)) \
  X(void, glFramebufferRenderbuffer, (GLenum, GLenum, GLenum, GLuint)) \
  X(void, glBlitFramebuffer, (GLint, GLint, GLint, GLint, GLint, GLint, GLint, GLint, GLbitfield, GLenum)) \
  X(GLuint, glCreateShader, (GLenum)) \
  X(void, glShaderSource, (GLuint, GLsizei, const GLchar *const *, const GLint *)) \
  X(void, glCompileShader, (GLuint)) \
  X(void, glGetShaderiv, (GLuint, GLenum, GLint *)) \
  X(void, glGetShaderInfoLog, (GLuint, GLsizei, GLsizei *, GLchar *)) \
  X(GLuint, glCreateProgram, (void)) \
  X(void, glAttachShader, (GLuint, GLuint)) \
  X(void, glLinkProgram, (GLuint)) \
  X(void, glGetProgramiv, (GLuint, GLenum, GLint *)) \
  X(void, glUseProgram, (GLuint)) \
  X(GLint, glGetUniformLocation, (GLuint, const GLchar *)) \
  X(void, glUniform1i, (GLint, GLint)) \
  X(void, glUniform2f, (GLint, GLfloat, GLfloat)) \
  X(void, glGenVertexArrays, (GLsizei, GLuint *)) \
  X(void, glBindVertexArray, (GLuint)) \
  X(void, glDrawArraysInstanced, (GLenum, GLint, GLsizei, GLsizei))
#define DECL(ret, name, args) typedef ret(APIENTRY *PFN_##name) args; static PFN_##name name##_;
GLFUNCS(DECL)
#define LOAD(ret, name, args) name##_ = (PFN_##name)wglGetProcAddress(#name); if (!name##_) die("missing " #name);
typedef HGLRC(WINAPI *PFN_wglCreateContextAttribsARB)(HDC, HGLRC, const int *);
typedef BOOL(WINAPI *PFN_wglSwapIntervalEXT)(int);
static PFN_wglSwapIntervalEXT wglSwapIntervalEXT_;


#define CELL_W 10
#define CELL_H 20
#define MAX_LAT 8192
enum { P_NONE, P_DWM, P_VBL };
typedef struct Strat { const char *name; int pre, interval, post, pace; } Strat;
static const Strat strats[] = {
  {"A old-proto: finish,swap1,finish", 1, 1, 1, P_NONE},
  {"B plan(#9): swap1,finish",         0, 1, 1, P_NONE},
  {"C swap1 only",                     0, 1, 0, P_NONE},
  {"D finish,swap1",                   1, 1, 0, P_NONE},
  {"E swap0,finish",                   0, 0, 1, P_NONE},
  {"F swap-1,finish",                  0, -1, 1, P_NONE},
  {"G swap0,finish,DwmFlush",          0, 0, 1, P_DWM},
  {"H swap0,finish,WaitVBlank",        0, 0, 1, P_VBL},
};
#define NS ((int)(sizeof strats / sizeof *strats))
enum { L_IDLE, L_120, L_FLOOD };
static const char *loads[] = {"idle", "flood120", "flood"};
enum { PH_DRAW, PH_PRE, PH_SWAP, PH_POST, PH_PACE, PH_N };

typedef struct Stats {
  int frames, n_lat; double wall[PH_N], cpu[PH_N], lat[MAX_LAT];
  double t0; ULONGLONG proc0, rend0, ui0, prock0;
} Stats;
static LARGE_INTEGER qpf;
static double cyc_per_ms;
static struct {
  HWND hwnd; HDC dc; HGLRC ctx; HANDLE rth, uth, wake; volatile LONG running;
  CRITICAL_SECTION lock; int w, h, cursor, strat, load, bar, dirty; double pending;
  Stats st; const char *csv; double t_auto, next_probe; int phase; int bad_interval;
} g;
static double now_ms(void) { LARGE_INTEGER t; QueryPerformanceCounter(&t); return t.QuadPart * 1000.0 / qpf.QuadPart; }
static void die(const char *m) { fprintf(stderr, "%s\n", m); if (!g.csv) MessageBoxA(NULL, m, "vsync-proto", MB_OK); ExitProcess(1); }
static ULONGLONG ft(FILETIME f) { return ((ULONGLONG)f.dwHighDateTime << 32) | f.dwLowDateTime; }
static ULONGLONG proc_cpu(ULONGLONG *kern) { FILETIME c, e, k, u; GetProcessTimes(GetCurrentProcess(), &c, &e, &k, &u); if (kern) *kern = ft(k); return ft(k) + ft(u); }
static ULONGLONG th_cyc(HANDLE t) { ULONG64 c = 0; QueryThreadCycleTime(t, &c); return c; }
static void reset(void) { memset(&g.st, 0, sizeof g.st); g.st.t0 = now_ms(); g.st.proc0 = proc_cpu(&g.st.prock0); g.st.rend0 = th_cyc(g.rth); g.st.ui0 = th_cyc(g.uth); }
static int cmpd(const void *a, const void *b) { double x = *(const double *)a, y = *(const double *)b; return x < y ? -1 : x > y; }
static const char *vs_src =
  "#version 330 core\n"
  "uniform vec2 u_vp; uniform vec2 u_cell; uniform int u_cols;\n"
  "flat out int v_idx; out vec2 v_uv;\n"
  "void main(){ int i=gl_InstanceID; int c=i%u_cols; int r=i/u_cols;\n"
  " vec2 k=vec2(gl_VertexID&1,(gl_VertexID>>1)&1); vec2 px=(vec2(c,r)+k)*u_cell;\n"
  " vec2 n=px/u_vp*2.0-1.0; n.y=-n.y; gl_Position=vec4(n,0,1); v_idx=i; v_uv=k; }\n";
static const char *fs_src =
  "#version 330 core\n"
  "uniform int u_cursor; uniform int u_frame; flat in int v_idx; in vec2 v_uv; out vec4 o;\n"
  "float h(int n){ n=(n<<13)^n; return float((n*(n*n*15731+789221)+1376312589)&0x7fffffff)/2147483647.0; }\n"
  "void main(){ if(v_idx==u_cursor){o=vec4(1);return;}\n"
  " int ch=v_idx+u_frame*7; float g=h(ch); vec2 q=floor(v_uv*vec2(5.0,8.0));\n"
  " float on=step(0.55,h(int(q.x)+int(q.y)*5+int(g*97.0)*40)) * step(0.2,g);\n"
  " vec3 fg=vec3(0.4+0.6*h(ch*3),0.4+0.6*h(ch*5),0.4+0.6*h(ch*11));\n"
  " o=vec4(mix(vec3(0.08,0.09,0.11),fg,on),1); }\n";

static GLuint prog, vao, fbo, rb, exp_fbo, exp_rb;
static GLint u_vp, u_cell, u_cols, u_cursor, u_frame;
static int fb_w, fb_h;

static GLuint shader(GLenum t, const char *s) {
  GLuint id = glCreateShader_(t); glShaderSource_(id, 1, &s, NULL); glCompileShader_(id);
  GLint ok; glGetShaderiv_(id, GL_COMPILE_STATUS, &ok);
  if (!ok) { char log[2048]; glGetShaderInfoLog_(id, sizeof log, NULL, log); die(log); }
  return id;
}
static void gl_setup(void) {
  GLFUNCS(LOAD)
  wglSwapIntervalEXT_ = (PFN_wglSwapIntervalEXT)wglGetProcAddress("wglSwapIntervalEXT");
  prog = glCreateProgram_();
  glAttachShader_(prog, shader(GL_VERTEX_SHADER, vs_src));
  glAttachShader_(prog, shader(GL_FRAGMENT_SHADER, fs_src));
  glLinkProgram_(prog);
  GLint ok; glGetProgramiv_(prog, GL_LINK_STATUS, &ok); if (!ok) die("link failed");
  u_vp = glGetUniformLocation_(prog, "u_vp"); u_cell = glGetUniformLocation_(prog, "u_cell");
  u_cols = glGetUniformLocation_(prog, "u_cols"); u_cursor = glGetUniformLocation_(prog, "u_cursor");
  u_frame = glGetUniformLocation_(prog, "u_frame");
  glGenVertexArrays_(1, &vao);
  glGenFramebuffers_(1, &fbo); glGenRenderbuffers_(1, &rb);
  glGenFramebuffers_(1, &exp_fbo); glGenRenderbuffers_(1, &exp_rb);
}
static void fb_resize(int w, int h) {
  GLuint fbs[2] = {fbo, exp_fbo}, rbs[2] = {rb, exp_rb};
  for (int i = 0; i < 2; i++) {
    glBindRenderbuffer_(GL_RENDERBUFFER, rbs[i]);
    glRenderbufferStorage_(GL_RENDERBUFFER, GL_RGBA8, w, h);
    glBindFramebuffer_(GL_FRAMEBUFFER, fbs[i]);
    glFramebufferRenderbuffer_(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_RENDERBUFFER, rbs[i]);
    if (glCheckFramebufferStatus_(GL_FRAMEBUFFER) != GL_FRAMEBUFFER_COMPLETE) die("fbo incomplete");
  }
  fb_w = w; fb_h = h;
}
static void draw_scene(int w, int h, int cursor, int frame) {
  glBindFramebuffer_(GL_FRAMEBUFFER, fbo);
  glViewport(0, 0, w, h);
  glClearColor(0.08f, 0.09f, 0.11f, 1); glClear(GL_COLOR_BUFFER_BIT);
  int cols = (w + CELL_W - 1) / CELL_W, rows = (h + CELL_H - 1) / CELL_H;
  glUseProgram_(prog);
  glUniform2f_(u_vp, (float)w, (float)h); glUniform2f_(u_cell, CELL_W, CELL_H);
  glUniform1i_(u_cols, cols); glUniform1i_(u_cursor, cursor % (cols * rows)); glUniform1i_(u_frame, frame);
  glBindVertexArray_(vao);
  glDrawArraysInstanced_(GL_TRIANGLE_STRIP, 0, 4, cols * rows);
}


typedef struct { HDC hDc; UINT hAdapter; LUID luid; UINT src; } OPENHDC;
typedef struct { UINT hAdapter, hDevice, src; } WAITVBL;
typedef LONG(WINAPI *PFN_open)(OPENHDC *);
typedef LONG(WINAPI *PFN_wait)(const WAITVBL *);

static DWORD WINAPI render_main(void *arg) {
  (void)arg;
  if (!wglMakeCurrent(g.dc, g.ctx)) die("wglMakeCurrent failed");
  gl_setup();
  HMODULE gdi = GetModuleHandleA("gdi32");
  PFN_open d3dopen = (PFN_open)(void *)GetProcAddress(gdi, "D3DKMTOpenAdapterFromHdc");
  PFN_wait d3dwait = (PFN_wait)(void *)GetProcAddress(gdi, "D3DKMTWaitForVerticalBlankEvent");
  MONITORINFOEXA mi; mi.cbSize = sizeof mi; GetMonitorInfoA(MonitorFromWindow(g.hwnd, MONITOR_DEFAULTTONEAREST), (MONITORINFO *)&mi);
  OPENHDC oh = {0}; oh.hDc = CreateDCA(NULL, mi.szDevice, NULL, NULL); // per monitor, picked once
  int vbl_ok = d3dopen && d3dwait && d3dopen(&oh) == 0;
  WAITVBL wv = {oh.hAdapter, 0, oh.src};
  int cur_int = 99, frame = 0; double next = now_ms();
  while (g.running) {
    EnterCriticalSection(&g.lock); int load = g.load; LeaveCriticalSection(&g.lock);
    DWORD to = INFINITE;
    if (load == L_FLOOD) to = 0;
    if (load == L_120) { double d = next - now_ms(); to = d > 0 ? (DWORD)d : 0; }
    WaitForSingleObject(g.wake, to);
    if (!g.running) break;
    EnterCriticalSection(&g.lock);
    int w = g.w, h = g.h, cursor = g.cursor, dirty = g.dirty, bar = g.bar; Strat s = strats[g.strat];
    double t_in = g.pending; g.pending = 0; g.dirty = 0; load = g.load;
    LeaveCriticalSection(&g.lock);
    if (load == L_120) { double n = now_ms(); next += 1000.0 / 120.0; if (next < n) next = n; }
    if (load == L_IDLE && !dirty && t_in == 0) continue;
    if (w <= 0 || h <= 0) { Sleep(10); continue; }
    if (s.interval != cur_int) { g.bad_interval = !wglSwapIntervalEXT_(s.interval); cur_int = s.interval; }
    if (w != fb_w || h != fb_h) fb_resize(w, h);
    if (load != L_IDLE) frame++;

    double t[PH_N + 1]; ULONGLONG c[PH_N + 1]; HANDLE me = GetCurrentThread();
    #define MARK(i) t[i] = now_ms(); c[i] = th_cyc(me);
    MARK(0)
    draw_scene(w, h, cursor, bar ? 0 : frame);
    if (bar) { int x = (int)((now_ms() * 1.2)) % w; glEnable(GL_SCISSOR_TEST); glScissor(x, 0, 40, h); glClearColor(1, 1, 1, 1); glClear(GL_COLOR_BUFFER_BIT); glDisable(GL_SCISSOR_TEST); }
    glBindFramebuffer_(GL_READ_FRAMEBUFFER, fbo); glBindFramebuffer_(GL_DRAW_FRAMEBUFFER, 0);
    glBlitFramebuffer_(0, 0, w, h, 0, 0, w, h, GL_COLOR_BUFFER_BIT, GL_NEAREST);
    MARK(1) if (s.pre) glFinish();
    MARK(2) SwapBuffers(g.dc);
    MARK(3) if (s.post) glFinish();
    MARK(4)
    if (s.pace == P_DWM) { if (DwmFlush() != S_OK) die("DwmFlush failed"); }
    if (s.pace == P_VBL) { LONG st = vbl_ok ? d3dwait(&wv) : -1; if (st != 0) { char m[64]; sprintf(m, "WaitVBlank failed ok=%d st=%lx", vbl_ok, st); die(m); } }
    MARK(5)
    EnterCriticalSection(&g.lock);
    g.st.frames++;
    for (int i = 0; i < PH_N; i++) { g.st.wall[i] += t[i + 1] - t[i]; g.st.cpu[i] += (c[i + 1] - c[i]) / cyc_per_ms; }
    if (t_in > 0 && g.st.n_lat < MAX_LAT) g.st.lat[g.st.n_lat++] = t[4] - t_in; // handed to the OS
    LeaveCriticalSection(&g.lock);
  }
  wglMakeCurrent(NULL, NULL);
  return 0;
}

// caller holds the lock
static void report(char *out, size_t n, int csv) {
  Stats *s = &g.st; double ms = now_ms() - s->t0; ULONGLONG k; ULONGLONG p = proc_cpu(&k);
  double tot = (p - s->proc0) / 1e4 / ms * 100, kern = (k - s->prock0) / 1e4 / ms * 100;
  double rend = (th_cyc(g.rth) - s->rend0) / cyc_per_ms / ms * 100, ui = (th_cyc(g.uth) - s->ui0) / cyc_per_ms / ms * 100;
  double avg = 0, p95 = 0; int f = s->frames ? s->frames : 1;
  if (s->n_lat) { for (int i = 0; i < s->n_lat; i++) avg += s->lat[i]; avg /= s->n_lat; qsort(s->lat, s->n_lat, sizeof(double), cmpd); p95 = s->lat[(int)(s->n_lat * 0.95)]; }
  if (csv) {
    int o = snprintf(out, n, "%s,%ldx%ld,%s,%.1f,%.1f,%.1f,%.1f,%.1f", strats[g.strat].name, (long)g.w, (long)g.h, loads[g.load], s->frames * 1000.0 / ms, tot, kern, rend, ui);
    for (char *q = out; q < out + strlen(strats[g.strat].name); q++) if (*q == ',') *q = '+';
    for (int i = 0; i < PH_N; i++) o += snprintf(out + o, n - o, ",%.2f,%.2f", s->wall[i] / f, s->cpu[i] / f);
    snprintf(out + o, n - o, ",%.1f,%.1f,%d,%d\n", avg, p95, s->n_lat, g.bad_interval);
  } else snprintf(out, n, "[F1] %s | [F2] %s [F3] bar %s | fps %.0f | CPU %.0f%% (render %.0f%%) | latency %.1f / p95 %.1f ms%s",
    strats[g.strat].name, loads[g.load], g.bar ? "on" : "off", s->frames * 1000.0 / ms, tot, rend, avg, p95, g.bad_interval ? " | INTERVAL REJECTED" : "");
}
static void auto_tick(void) {
  double t = now_ms();
  // each (strategy, load): 500 ms warm-up, 3000 ms measured
  if (g.phase == 0 && t - g.t_auto > 500) { EnterCriticalSection(&g.lock); reset(); LeaveCriticalSection(&g.lock); g.phase = 1; }
  else if (g.phase == 1 && t - g.t_auto > 3500) {
    char b[1024]; EnterCriticalSection(&g.lock); report(b, sizeof b, 1);
    if (++g.load > L_FLOOD) { g.load = 0; g.strat++; }
    int done = g.strat >= NS; if (done) g.strat = 0; LeaveCriticalSection(&g.lock);
    FILE *fp = fopen(g.csv, "a"); if (fp) { fputs(b, fp); fclose(fp); }
    if (done) { DestroyWindow(g.hwnd); return; }
    g.phase = 0; g.t_auto = t; SetEvent(g.wake);
  }
  if (g.phase == 1 && t >= g.next_probe) { g.next_probe = t + 47; PostMessageA(g.hwnd, WM_KEYDOWN, 'A', 0); }
}
static void set_client(int w, int h) { RECT r = {0, 0, w, h}; AdjustWindowRect(&r, WS_OVERLAPPEDWINDOW, FALSE); ShowWindow(g.hwnd, SW_RESTORE); SetWindowPos(g.hwnd, NULL, 0, 0, r.right - r.left, r.bottom - r.top, SWP_NOMOVE | SWP_NOZORDER); }
static LRESULT CALLBACK wndproc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
  switch (msg) {
  case WM_ERASEBKGND: return 1;
  case WM_PAINT: ValidateRect(hwnd, NULL); EnterCriticalSection(&g.lock); g.dirty = 1; LeaveCriticalSection(&g.lock); SetEvent(g.wake); return 0;
  case WM_SIZE: EnterCriticalSection(&g.lock); g.w = LOWORD(lp); g.h = HIWORD(lp); g.dirty = 1; LeaveCriticalSection(&g.lock); SetEvent(g.wake); return 0;
  case WM_KEYDOWN:
    if (wp == VK_SHIFT) return 0;
    EnterCriticalSection(&g.lock);
    if (wp == VK_F1) { g.strat = (g.strat + (GetKeyState(VK_SHIFT) < 0 ? NS - 1 : 1)) % NS; g.dirty = 1; reset(); }
    else if (wp == VK_F2) { g.load = (g.load + 1) % 3; g.dirty = 1; reset(); }
    else if (wp == VK_F3) { g.bar = !g.bar; g.dirty = 1; }
    else if (wp != VK_F4 && wp != VK_F5) { g.cursor++; if (g.pending == 0) g.pending = now_ms(); }
    LeaveCriticalSection(&g.lock);
    if (wp == VK_F4) ShowWindow(hwnd, SW_MAXIMIZE);
    if (wp == VK_F5) set_client(1280, 800);
    SetEvent(g.wake); return 0;
  case WM_TIMER:
    if (wp == 2) { auto_tick(); return 0; }
    if (!g.csv) { char b[1024]; EnterCriticalSection(&g.lock); report(b, sizeof b, 0); reset(); LeaveCriticalSection(&g.lock); SetWindowTextA(hwnd, b); }
    return 0;
  case WM_DESTROY: InterlockedExchange(&g.running, 0); SetEvent(g.wake); WaitForSingleObject(g.rth, 2000); PostQuitMessage(0); return 0;
  }
  return DefWindowProcA(hwnd, msg, wp, lp);
}
static void set_pf(HDC dc) {
  PIXELFORMATDESCRIPTOR pfd = {sizeof pfd, 1, PFD_DRAW_TO_WINDOW | PFD_SUPPORT_OPENGL | PFD_DOUBLEBUFFER, PFD_TYPE_RGBA, 32};
  pfd.cAlphaBits = 8; int pf = ChoosePixelFormat(dc, &pfd);
  if (!pf || !SetPixelFormat(dc, pf, &pfd)) die("SetPixelFormat failed");
}
int main(int argc, char **argv) {
  QueryPerformanceFrequency(&qpf); SetProcessDPIAware(); timeBeginPeriod(1);
  int cw = 1280, ch = 800, px = 0, py = 0; g.load = L_FLOOD; g.strat = 1;
  for (int i = 1; i < argc; i++) {
    if (!strcmp(argv[i], "--bench") && i + 1 < argc) { g.csv = argv[++i]; g.load = 0; g.strat = 0; }
    else if (!strcmp(argv[i], "--pos") && i + 2 < argc) { px = atoi(argv[i + 1]); py = atoi(argv[i + 2]); i += 2; }
    else if (!strcmp(argv[i], "--size") && i + 2 < argc) { cw = atoi(argv[i + 1]); ch = atoi(argv[i + 2]); i += 2; }
  }
  { double t0 = now_ms(); ULONGLONG c0 = th_cyc(GetCurrentThread()); while (now_ms() - t0 < 200) {} cyc_per_ms = (th_cyc(GetCurrentThread()) - c0) / (now_ms() - t0); }
  if (g.csv) { FILE *fp = fopen(g.csv, "w"); if (!fp) die("csv"); fputs("strategy,size,load,fps,cpu_total,cpu_kernel,cpu_render_thread,cpu_ui_thread,draw_wall,draw_cpu,pre_wall,pre_cpu,swap_wall,swap_cpu,post_wall,post_cpu,pace_wall,pace_cpu,lat_avg,lat_p95,lat_n,interval_rejected\n", fp); fclose(fp); }
  InitializeCriticalSection(&g.lock); g.wake = CreateEventA(NULL, FALSE, FALSE, NULL);
  DuplicateHandle(GetCurrentProcess(), GetCurrentThread(), GetCurrentProcess(), &g.uth, 0, FALSE, DUPLICATE_SAME_ACCESS);
  HINSTANCE inst = GetModuleHandleA(NULL);
  WNDCLASSA wc = {CS_OWNDC, wndproc, 0, 0, inst, NULL, LoadCursor(NULL, IDC_ARROW), NULL, NULL, "vsync-proto"}; RegisterClassA(&wc);
  RECT r = {0, 0, cw, ch}; AdjustWindowRect(&r, WS_OVERLAPPEDWINDOW, FALSE);
  g.hwnd = CreateWindowA("vsync-proto", "vsync-proto", WS_OVERLAPPEDWINDOW, px, py, r.right - r.left, r.bottom - r.top, NULL, NULL, inst, NULL);
  g.dc = GetDC(g.hwnd); set_pf(g.dc);
  HGLRC legacy = wglCreateContext(g.dc); wglMakeCurrent(g.dc, legacy);
  PFN_wglCreateContextAttribsARB cca = (PFN_wglCreateContextAttribsARB)wglGetProcAddress("wglCreateContextAttribsARB"); if (!cca) die("no cca");
  int at[] = {WGL_CONTEXT_MAJOR_VERSION_ARB, 4, WGL_CONTEXT_MINOR_VERSION_ARB, 3, WGL_CONTEXT_PROFILE_MASK_ARB, WGL_CONTEXT_CORE_PROFILE_BIT_ARB, 0};
  g.ctx = cca(g.dc, NULL, at); if (!g.ctx) die("no 4.3 core");
  wglMakeCurrent(NULL, NULL); wglDeleteContext(legacy);
  g.running = 1; ShowWindow(g.hwnd, SW_SHOW);
  RECT rc; GetClientRect(g.hwnd, &rc); g.w = rc.right; g.h = rc.bottom; g.dirty = 1;
  g.rth = CreateThread(NULL, 0, render_main, NULL, 0, NULL); reset();
  SetTimer(g.hwnd, 1, 500, NULL); if (g.csv) { g.t_auto = now_ms(); SetTimer(g.hwnd, 2, 5, NULL); }
  SetEvent(g.wake);
  MSG m; while (GetMessageA(&m, NULL, 0, 0) > 0) { TranslateMessage(&m); DispatchMessageA(&m); }
  timeEndPeriod(1); return 0;
}
