// PROTOTYPE, throwaway. Never merge. Lives on branch prototype/win32-present.
//
// Question (wayfinder ticket "화면 표시 방식 선택: 메모리 프레임과 렌더러 직접 표시 비교"):
// For the Win32 apprt, should a frame the OpenGL renderer drew offscreen through
// WGL reach the window by
//   memory-rgba : today's contract. Render thread flips (blit), glReadPixels RGBA
//                 into a fresh heap buffer every frame, hands it to the UI thread,
//                 which swizzles RGBA->BGRA and draws it with SetDIBitsToDevice.
//   memory-bgra : same, but the renderer reads back BGRA bottom-up, so GDI takes
//                 it as is (no flip, no swizzle). Needs a small renderer change.
//   direct      : render thread binds its context to the window DC, blits the
//                 offscreen target to the default framebuffer and SwapBuffers.
// Compared on: resize smoothness (drag it yourself), input latency, CPU use at 4K.
//
// The workload is a stand-in for the terminal: one instanced quad per cell with a
// procedural "glyph", 10x20 px cells. Like Ghostty's opengl/Frame.zig, every frame
// ends with glFinish. Latency is app-side: key message handled -> frame handed to
// the OS (after SetDIBitsToDevice+GdiFlush, or after SwapBuffers+glFinish). DWM
// composition adds about one more refresh to both.
//
// Run:  run.bat                 (interactive, starts in memory-rgba)
//       run.bat --bench out.csv (all modes x 3 sizes, about 1 minute, writes CSV)
// Keys: F1 next mode (restarts the process), F2 stress on/off (content changes
//       every frame, capped at 120 fps, like 'cat bigfile'), F3 vsync on/off
//       (direct only), F4 client 3840x2160, F5 client 1280x800, other keys move
//       the cursor and are measured for latency. Stats are in the title bar.
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <GL/gl.h>
#include <mmsystem.h>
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

enum { M_RGBA, M_BGRA, M_DIRECT, M_COUNT };
static const char *mode_names[M_COUNT] = {"memory-rgba", "memory-bgra", "direct"};
#define WM_APP_FRAME (WM_APP + 1)
#define CELL_W 10
#define CELL_H 20
#define MAX_LAT 8192

typedef struct Frame { uint8_t *px; int w, h; double t_input; } Frame;

typedef struct Stats {
  int frames, paints, n_lat;
  double render, readback, present, paint;
  double lat[MAX_LAT];
  double t0; ULONGLONG cpu0;
} Stats;

static LARGE_INTEGER qpf;
static struct {
  HWND hwnd, hidden; HDC win_dc, hidden_dc; HGLRC ctx; HANDLE thread, wake;
  int mode; volatile LONG running;
  CRITICAL_SECTION lock;
  int w, h, cursor, stress, vsync, dirty;
  double pending_input;
  Frame *latest;
  Stats st;
  // auto (bench child)
  int auto_mode; const char *auto_csv; double auto_t0; int auto_phase; double next_probe;
} g;
static Frame *shown; // UI thread only

static double now_ms(void) { LARGE_INTEGER t; QueryPerformanceCounter(&t); return t.QuadPart * 1000.0 / qpf.QuadPart; }
static void die(const char *m) { MessageBoxA(NULL, m, "present-proto", MB_OK); ExitProcess(1); }
static ULONGLONG cpu_now(void) {
  FILETIME c, e, k, u; GetProcessTimes(GetCurrentProcess(), &c, &e, &k, &u);
  return (((ULONGLONG)k.dwHighDateTime << 32) | k.dwLowDateTime) + (((ULONGLONG)u.dwHighDateTime << 32) | u.dwLowDateTime);
}
static void stats_reset(Stats *s) { memset(s, 0, sizeof *s); s->t0 = now_ms(); s->cpu0 = cpu_now(); }
static void add_lat(double v) { if (g.st.n_lat < MAX_LAT) g.st.lat[g.st.n_lat++] = v; }
static int cmpd(const void *a, const void *b) { double x = *(const double *)a, y = *(const double *)b; return x < y ? -1 : x > y; }

typedef struct Summary { double fps, cpu, render, readback, present, paint, lat_avg, lat_p95, secs; int n_lat; } Summary;
static Summary summarize(Stats *s) {
  Summary r = {0};
  double secs = (now_ms() - s->t0) / 1000.0; r.secs = secs;
  r.fps = s->frames / secs;
  r.cpu = (cpu_now() - s->cpu0) / 1e4 / (secs * 1000.0) * 100.0; // % of one core
  if (s->frames) { r.render = s->render / s->frames; r.readback = s->readback / s->frames; r.present = s->present / s->frames; }
  if (s->paints) r.paint = s->paint / s->paints;
  r.n_lat = s->n_lat;
  if (s->n_lat) {
    double sum = 0; for (int i = 0; i < s->n_lat; i++) sum += s->lat[i];
    r.lat_avg = sum / s->n_lat;
    qsort(s->lat, s->n_lat, sizeof(double), cmpd);
    r.lat_p95 = s->lat[(int)(s->n_lat * 0.95)];
  }
  return r;
}

// ---------------------------------------------------------------- GL (render thread)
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

static DWORD WINAPI render_main(void *arg) {
  (void)arg;
  if (!wglMakeCurrent(g.mode == M_DIRECT ? g.win_dc : g.hidden_dc, g.ctx)) die("wglMakeCurrent failed");
  gl_setup();
  int cur_vsync = -1, frame = 0;
  double next = now_ms();
  while (g.running) {
    EnterCriticalSection(&g.lock);
    int stress = g.stress;
    LeaveCriticalSection(&g.lock);
    DWORD timeout = INFINITE;
    if (stress) { double d = next - now_ms(); timeout = d > 0 ? (DWORD)d : 0; }
    WaitForSingleObject(g.wake, timeout);
    if (!g.running) break;

    EnterCriticalSection(&g.lock);
    int w = g.w, h = g.h, cursor = g.cursor, vsync = g.vsync, dirty = g.dirty;
    double t_input = g.pending_input; g.pending_input = 0; g.dirty = 0;
    stress = g.stress;
    LeaveCriticalSection(&g.lock);
    if (stress) { double n = now_ms(); next += 1000.0 / 120.0; if (next < n) next = n; }
    else if (!dirty && t_input == 0) continue;
    if (w <= 0 || h <= 0) continue;
    if (g.mode == M_DIRECT && vsync != cur_vsync && wglSwapIntervalEXT_) { wglSwapIntervalEXT_(vsync); cur_vsync = vsync; }
    if (w != fb_w || h != fb_h) fb_resize(w, h);
    if (stress) frame++;

    double t0 = now_ms();
    draw_scene(w, h, cursor, frame);
    glFinish();
    double t1 = now_ms();

    if (g.mode == M_DIRECT) {
      glBindFramebuffer_(GL_READ_FRAMEBUFFER, fbo); glBindFramebuffer_(GL_DRAW_FRAMEBUFFER, 0);
      glBlitFramebuffer_(0, 0, w, h, 0, 0, w, h, GL_COLOR_BUFFER_BIT, GL_NEAREST);
      SwapBuffers(g.win_dc);
      glFinish();
      double t2 = now_ms();
      EnterCriticalSection(&g.lock);
      g.st.frames++; g.st.render += t1 - t0; g.st.present += t2 - t1;
      if (t_input > 0) add_lat(t2 - t_input);
      LeaveCriticalSection(&g.lock);
    } else {
      Frame *f = malloc(sizeof *f);
      f->w = w; f->h = h; f->t_input = t_input;
      f->px = malloc((size_t)w * h * 4); // fresh buffer per frame, like readPixelsAlloc
      if (g.mode == M_RGBA) {
        glBindFramebuffer_(GL_READ_FRAMEBUFFER, fbo); glBindFramebuffer_(GL_DRAW_FRAMEBUFFER, exp_fbo);
        glBlitFramebuffer_(0, 0, w, h, 0, h, w, 0, GL_COLOR_BUFFER_BIT, GL_NEAREST); // flip to top row first
        glBindFramebuffer_(GL_READ_FRAMEBUFFER, exp_fbo);
        glReadPixels(0, 0, w, h, GL_RGBA, GL_UNSIGNED_BYTE, f->px);
      } else {
        glBindFramebuffer_(GL_READ_FRAMEBUFFER, fbo);
        glReadPixels(0, 0, w, h, GL_BGRA, GL_UNSIGNED_BYTE, f->px);
      }
      glFinish();
      double t2 = now_ms();
      EnterCriticalSection(&g.lock);
      g.st.frames++; g.st.render += t1 - t0; g.st.readback += t2 - t1;
      Frame *old = g.latest; g.latest = f;
      if (old && old->t_input > 0 && f->t_input == 0) f->t_input = old->t_input; // keep the probe
      LeaveCriticalSection(&g.lock);
      if (old) { free(old->px); free(old); }
      PostMessageA(g.hwnd, WM_APP_FRAME, 0, 0);
    }
  }
  wglMakeCurrent(NULL, NULL);
  return 0;
}

// ---------------------------------------------------------------- UI thread
static void paint_memory(HWND hwnd) {
  PAINTSTRUCT ps; HDC dc = BeginPaint(hwnd, &ps);
  EnterCriticalSection(&g.lock);
  Frame *f = g.latest; g.latest = NULL;
  LeaveCriticalSection(&g.lock);
  int fresh = f != NULL;
  if (f) { if (shown) { free(shown->px); free(shown); } shown = f; }
  if (shown) {
    double t0 = now_ms();
    int w = shown->w, h = shown->h;
    if (fresh && g.mode == M_RGBA) { // RGBA -> BGRA, what the apprt must do with today's frames
      uint32_t *p = (uint32_t *)shown->px; size_t n = (size_t)w * h;
      for (size_t i = 0; i < n; i++) { uint32_t v = p[i]; p[i] = (v & 0xFF00FF00u) | ((v & 0xFF) << 16) | ((v >> 16) & 0xFF); }
    }
    BITMAPINFO bi = {0};
    bi.bmiHeader.biSize = sizeof bi.bmiHeader; bi.bmiHeader.biWidth = w;
    bi.bmiHeader.biHeight = g.mode == M_RGBA ? -h : h; // RGBA frames are top row first
    bi.bmiHeader.biPlanes = 1; bi.bmiHeader.biBitCount = 32; bi.bmiHeader.biCompression = BI_RGB;
    SetDIBitsToDevice(dc, 0, 0, w, h, 0, 0, 0, h, shown->px, &bi, DIB_RGB_COLORS);
    RECT rc; GetClientRect(hwnd, &rc);
    HBRUSH br = CreateSolidBrush(RGB(255, 0, 255)); // magenta = area the shown frame does not cover (stale size)
    RECT r1 = {w, 0, rc.right, rc.bottom}, r2 = {0, h, w, rc.bottom};
    if (rc.right > w) FillRect(dc, &r1, br);
    if (rc.bottom > h) FillRect(dc, &r2, br);
    DeleteObject(br);
    GdiFlush();
    double t1 = now_ms();
    EnterCriticalSection(&g.lock);
    g.st.paints++; g.st.paint += t1 - t0;
    if (fresh && shown->t_input > 0) add_lat(t1 - shown->t_input);
    LeaveCriticalSection(&g.lock);
    if (fresh) shown->t_input = 0;
  }
  EndPaint(hwnd, &ps);
}

static void set_client(int w, int h) {
  RECT r = {0, 0, w, h};
  AdjustWindowRect(&r, WS_OVERLAPPEDWINDOW, FALSE);
  SetWindowPos(g.hwnd, NULL, 0, 0, r.right - r.left, r.bottom - r.top, SWP_NOMOVE | SWP_NOZORDER);
}

static void restart_next_mode(void) {
  char exe[MAX_PATH], cmd[MAX_PATH + 128]; GetModuleFileNameA(NULL, exe, MAX_PATH);
  RECT rc; GetClientRect(g.hwnd, &rc);
  EnterCriticalSection(&g.lock); int stress = g.stress; LeaveCriticalSection(&g.lock);
  snprintf(cmd, sizeof cmd, "\"%s\" --mode %s --size %ld %ld%s", exe, mode_names[(g.mode + 1) % M_COUNT], rc.right, rc.bottom, stress ? " --stress" : "");
  STARTUPINFOA si = {sizeof si}; PROCESS_INFORMATION pi;
  if (CreateProcessA(NULL, cmd, NULL, NULL, FALSE, 0, NULL, NULL, &si, &pi)) { CloseHandle(pi.hThread); CloseHandle(pi.hProcess); }
  DestroyWindow(g.hwnd);
}

static void key_input(void) {
  EnterCriticalSection(&g.lock);
  g.cursor++;
  if (g.pending_input == 0) g.pending_input = now_ms();
  LeaveCriticalSection(&g.lock);
  SetEvent(g.wake);
}

static void auto_row(const char *phase) {
  RECT rc; GetClientRect(g.hwnd, &rc);
  EnterCriticalSection(&g.lock);
  Summary s = summarize(&g.st); stats_reset(&g.st);
  LeaveCriticalSection(&g.lock);
  FILE *fp = fopen(g.auto_csv, "a");
  if (fp) {
    fprintf(fp, "%s%s,%ldx%ld,%s,%.1f,%.1f,%.2f,%.2f,%.2f,%.2f,%.2f,%.2f,%d\n", mode_names[g.mode],
      g.mode == M_DIRECT ? (g.vsync ? "+vsync" : "-novsync") : "", rc.right, rc.bottom, phase,
      s.fps, s.cpu, s.render, s.readback, s.present, s.paint, s.lat_avg, s.lat_p95, s.n_lat);
    fclose(fp);
  }
}

static void auto_tick(void) {
  double t = now_ms() - g.auto_t0;
  // 0-500 warm-up idle, 500-3500 idle typing, 3500-4000 warm-up stress, 4000-7000 stress typing
  if (g.auto_phase == 0 && t >= 500) { EnterCriticalSection(&g.lock); stats_reset(&g.st); LeaveCriticalSection(&g.lock); g.auto_phase = 1; }
  else if (g.auto_phase == 1 && t >= 3500) {
    auto_row("idle-typing");
    EnterCriticalSection(&g.lock); g.stress = 1; LeaveCriticalSection(&g.lock); SetEvent(g.wake); g.auto_phase = 2;
  } else if (g.auto_phase == 2 && t >= 4000) { EnterCriticalSection(&g.lock); stats_reset(&g.st); LeaveCriticalSection(&g.lock); g.auto_phase = 3; }
  else if (g.auto_phase == 3 && t >= 7000) { auto_row("stress-typing"); DestroyWindow(g.hwnd); return; }
  if ((g.auto_phase == 1 || g.auto_phase == 3) && now_ms() >= g.next_probe) { g.next_probe = now_ms() + 50; PostMessageA(g.hwnd, WM_KEYDOWN, 'A', 0); }
}

static LRESULT CALLBACK wndproc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
  switch (msg) {
  case WM_ERASEBKGND: return 1;
  case WM_PAINT:
    if (g.mode == M_DIRECT) { ValidateRect(hwnd, NULL); EnterCriticalSection(&g.lock); g.dirty = 1; LeaveCriticalSection(&g.lock); SetEvent(g.wake); return 0; }
    paint_memory(hwnd); return 0;
  case WM_APP_FRAME: InvalidateRect(hwnd, NULL, FALSE); return 0;
  case WM_SIZE:
    EnterCriticalSection(&g.lock); g.w = LOWORD(lp); g.h = HIWORD(lp); g.dirty = 1; LeaveCriticalSection(&g.lock);
    SetEvent(g.wake); return 0;
  case WM_GETMINMAXINFO: { MINMAXINFO *m = (MINMAXINFO *)lp; m->ptMaxTrackSize.x = 8000; m->ptMaxTrackSize.y = 5000; return 0; }
  case WM_KEYDOWN:
    switch (wp) {
    case VK_F1: restart_next_mode(); return 0;
    case VK_F2: EnterCriticalSection(&g.lock); g.stress = !g.stress; g.dirty = 1; LeaveCriticalSection(&g.lock); SetEvent(g.wake); return 0;
    case VK_F3: EnterCriticalSection(&g.lock); g.vsync = !g.vsync; g.dirty = 1; LeaveCriticalSection(&g.lock); SetEvent(g.wake); return 0;
    case VK_F4: set_client(3840, 2160); return 0;
    case VK_F5: set_client(1280, 800); return 0;
    default: key_input(); return 0;
    }
  case WM_TIMER:
    if (wp == 2) { auto_tick(); return 0; }
    if (!g.auto_mode) {
      RECT rc; GetClientRect(hwnd, &rc);
      EnterCriticalSection(&g.lock);
      Summary s = summarize(&g.st); stats_reset(&g.st); int stress = g.stress, vsync = g.vsync;
      LeaveCriticalSection(&g.lock);
      char title[512];
      snprintf(title, sizeof title,
        "[F1] %s%s %ldx%ld [F2] %s | fps %.0f cpu %.0f%% | render %.2f readback %.2f swap %.2f paint %.2f ms | input lat %.1f / p95 %.1f ms",
        mode_names[g.mode], g.mode == M_DIRECT ? (vsync ? " [F3]vsync" : " [F3]novsync") : "", rc.right, rc.bottom,
        stress ? "stress" : "idle", s.fps, s.cpu, s.render, s.readback, s.present, s.paint, s.lat_avg, s.lat_p95);
      SetWindowTextA(hwnd, title);
    }
    return 0;
  case WM_DESTROY:
    InterlockedExchange(&g.running, 0); SetEvent(g.wake);
    WaitForSingleObject(g.thread, 2000);
    PostQuitMessage(0); return 0;
  }
  return DefWindowProcA(hwnd, msg, wp, lp);
}

static void set_pf(HDC dc) {
  PIXELFORMATDESCRIPTOR pfd = {sizeof pfd, 1, PFD_DRAW_TO_WINDOW | PFD_SUPPORT_OPENGL | PFD_DOUBLEBUFFER, PFD_TYPE_RGBA, 32};
  pfd.cAlphaBits = 8; pfd.iLayerType = PFD_MAIN_PLANE;
  int pf = ChoosePixelFormat(dc, &pfd);
  if (!pf || !SetPixelFormat(dc, pf, &pfd)) die("SetPixelFormat failed");
}

static int bench(const char *csv) {
  FILE *fp = fopen(csv, "w");
  if (!fp) return 1;
  fprintf(fp, "mode,size,phase,fps,cpu_pct_one_core,render_ms,readback_ms,swap_ms,paint_ms,lat_avg_ms,lat_p95_ms,lat_samples\n");
  fclose(fp);
  char exe[MAX_PATH]; GetModuleFileNameA(NULL, exe, MAX_PATH);
  const char *sizes[] = {"1280 800", "2560 1440", "3840 2160"};
  const char *modes[] = {"memory-rgba", "memory-bgra", "direct", "direct --novsync"};
  for (int s = 0; s < 3; s++)
    for (int m = 0; m < 4; m++) {
      char cmd[MAX_PATH * 3];
      snprintf(cmd, sizeof cmd, "\"%s\" --mode %s --size %s --auto \"%s\"", exe, modes[m], sizes[s], csv);
      STARTUPINFOA si = {sizeof si}; PROCESS_INFORMATION pi;
      if (!CreateProcessA(NULL, cmd, NULL, NULL, FALSE, 0, NULL, NULL, &si, &pi)) return 1;
      WaitForSingleObject(pi.hProcess, 30000);
      CloseHandle(pi.hThread); CloseHandle(pi.hProcess);
    }
  return 0;
}

int main(int argc, char **argv) {
  QueryPerformanceFrequency(&qpf);
  typedef BOOL(WINAPI * PFN_SPDAC)(HANDLE);
  PFN_SPDAC spdac = (PFN_SPDAC)GetProcAddress(GetModuleHandleA("user32"), "SetProcessDpiAwarenessContext");
  if (spdac) spdac((HANDLE)-4); else SetProcessDPIAware();
  timeBeginPeriod(1);

  int cw = 1280, ch = 800;
  g.vsync = 1;
  for (int i = 1; i < argc; i++) {
    if (!strcmp(argv[i], "--bench") && i + 1 < argc) return bench(argv[i + 1]);
    if (!strcmp(argv[i], "--mode") && i + 1 < argc) { i++; for (int m = 0; m < M_COUNT; m++) if (!strcmp(argv[i], mode_names[m])) g.mode = m; }
    else if (!strcmp(argv[i], "--size") && i + 2 < argc) { cw = atoi(argv[i + 1]); ch = atoi(argv[i + 2]); i += 2; }
    else if (!strcmp(argv[i], "--stress")) g.stress = 1;
    else if (!strcmp(argv[i], "--novsync")) g.vsync = 0;
    else if (!strcmp(argv[i], "--auto") && i + 1 < argc) { g.auto_mode = 1; g.auto_csv = argv[++i]; }
  }

  InitializeCriticalSection(&g.lock);
  g.wake = CreateEventA(NULL, FALSE, FALSE, NULL);
  stats_reset(&g.st);
  HINSTANCE inst = GetModuleHandleA(NULL);
  WNDCLASSA wc = {CS_OWNDC, wndproc, 0, 0, inst, NULL, LoadCursor(NULL, IDC_ARROW), NULL, NULL, "present-proto"};
  WNDCLASSA hc = {CS_OWNDC, DefWindowProcA, 0, 0, inst, NULL, NULL, NULL, NULL, "present-proto-hidden"};
  RegisterClassA(&wc); RegisterClassA(&hc);

  g.hidden = CreateWindowA("present-proto-hidden", "", WS_POPUP, 0, 0, 1, 1, NULL, NULL, inst, NULL);
  g.hidden_dc = GetDC(g.hidden); set_pf(g.hidden_dc);
  RECT r = {0, 0, cw, ch}; AdjustWindowRect(&r, WS_OVERLAPPEDWINDOW, FALSE);
  g.hwnd = CreateWindowA("present-proto", "present-proto", WS_OVERLAPPEDWINDOW, g.auto_mode ? 0 : CW_USEDEFAULT, g.auto_mode ? 0 : CW_USEDEFAULT,
    r.right - r.left, r.bottom - r.top, NULL, NULL, inst, NULL);
  g.win_dc = GetDC(g.hwnd);
  if (g.mode == M_DIRECT) set_pf(g.win_dc); // a pixel format can never be removed, so mode is fixed per process

  // Context: legacy first to reach wglCreateContextAttribsARB, then 4.3 core like Ghostty.
  HGLRC legacy = wglCreateContext(g.hidden_dc); wglMakeCurrent(g.hidden_dc, legacy);
  PFN_wglCreateContextAttribsARB cca = (PFN_wglCreateContextAttribsARB)wglGetProcAddress("wglCreateContextAttribsARB");
  if (!cca) die("no wglCreateContextAttribsARB");
  int attrs[] = {WGL_CONTEXT_MAJOR_VERSION_ARB, 4, WGL_CONTEXT_MINOR_VERSION_ARB, 3, WGL_CONTEXT_PROFILE_MASK_ARB, WGL_CONTEXT_CORE_PROFILE_BIT_ARB, 0};
  g.ctx = cca(g.hidden_dc, NULL, attrs);
  if (!g.ctx) die("no GL 4.3 core context");
  wglMakeCurrent(NULL, NULL); wglDeleteContext(legacy);

  g.running = 1;
  ShowWindow(g.hwnd, SW_SHOW);
  RECT rc; GetClientRect(g.hwnd, &rc); g.w = rc.right; g.h = rc.bottom; g.dirty = 1;
  g.thread = CreateThread(NULL, 0, render_main, NULL, 0, NULL);
  SetTimer(g.hwnd, 1, 500, NULL);
  if (g.auto_mode) { g.auto_t0 = now_ms(); SetTimer(g.hwnd, 2, 5, NULL); }
  SetEvent(g.wake);

  MSG msg;
  while (GetMessageA(&msg, NULL, 0, 0) > 0) { TranslateMessage(&msg); DispatchMessageA(&msg); }
  timeEndPeriod(1);
  return 0;
}
