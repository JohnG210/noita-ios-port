// iOS glue for mina4mac (noita-ios). Upstream runtime sources are compiled unchanged; the build redirects a few
// SDL calls made by the SDL2 bridge (sdl2_gen.c, sdl2.c) here with -D, and renames upstream's main().
//
//  - GL: the game speaks desktop GL 2.1 (legacy profile, GLSL 110). gl4es translates it to GLES2. SDL creates a
//    GLES2 context; gl4es is initialized once a context is current, and is told that "framebuffer 0" means the
//    UIKit view's framebuffer (iOS has no default framebuffer object).
//  - Paths: the game folder defaults to <app container>/Documents/noita (NOITA_DIR overrides it).
//  - Log: stderr is appended to Documents/mina4mac.log (one file per launch, previous kept as .1), like upstream's
//    ~/Library/Logs/mina4mac.log.
#include <SDL.h>
#include <SDL_syswm.h>
#include <dirent.h>
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#include <mach/mach.h>
#include <time.h>

#include <OpenGLES/ES3/gl.h>

#include "gl4esinit.h"

void gl4es_setMainFBO(unsigned int fbo);  // patches/gl4es-ios-mainfbo.patch
void gl4es_pre_swap(void);                // gl4es: flush pending display lists/bitmaps before a swap
int mina4mac_main(int argc, char **argv); // upstream runtime/main.c, compiled with -Dmain=mina4mac_main

static void *gles_proc(const char *name) {
    static void *lib;
    if (!lib) lib = dlopen("/System/Library/Frameworks/OpenGLES.framework/OpenGLES", RTLD_NOW | RTLD_LOCAL);
    return lib ? dlsym(lib, name) : NULL;
}

// ---- The game's window: an offscreen framebuffer of the size the game asked for ----
// The game sizes its window from its config (1280x720 by default), sets glViewport from that size and never reads
// the real size back. On iOS the window is the whole screen (e.g. 874x402 points, 2622x1206 pixels), so the game
// gets an offscreen framebuffer of exactly its requested size, which gl4es treats as framebuffer 0. Each swap
// scales it (aspect kept, letterboxed, linear) into the UIKit view's framebuffer. SDL_GetWindowSize and
// SDL_GL_GetDrawableSize report the game's size; ios_map_point() maps view points back to game pixels (touch).
typedef void (*PFN_GEN)(GLsizei, GLuint *);
typedef void (*PFN_BIND)(GLenum, GLuint);
static struct {
    int gw, gh;               // the game's window size
    GLuint fbo, color, depth; // offscreen framebuffer (real GLES objects)
    int fbw, fbh;             // its current size
    int dx, dy, dw, dh;       // last blit destination in view pixels
    int vw, vh;               // view size in pixels
    float scale;              // view pixels per view point
} G = {1280, 720};

int ios_map_point(float px, float py, int *gx, int *gy);

#define GLES(ret, name, params) static ret(*name##_p) params; if (!name##_p) name##_p = (ret(*) params)gles_proc(#name)

static GLuint view_colorbuffer;  // SDL presents whatever is bound to GL_RENDERBUFFER: it must be this one

static GLuint view_framebuffer(SDL_Window *w) {
    SDL_SysWMinfo info;
    SDL_VERSION(&info.version);
    if (SDL_GetWindowWMInfo(w, &info) && info.subsystem == SDL_SYSWM_UIKIT) {
        view_colorbuffer = info.info.uikit.colorbuffer;
        return info.info.uikit.framebuffer;
    }
    fprintf(stderr, "[ios] no UIKit window info: %s\n", SDL_GetError());
    return 0;
}

static void ensure_offscreen(void) {
    if (G.fbo && G.fbw == G.gw && G.fbh == G.gh) return;
    GLES(void, glGenFramebuffers, (GLsizei, GLuint *));
    GLES(void, glGenRenderbuffers, (GLsizei, GLuint *));
    GLES(void, glBindFramebuffer, (GLenum, GLuint));
    GLES(void, glBindRenderbuffer, (GLenum, GLuint));
    GLES(void, glRenderbufferStorage, (GLenum, GLenum, GLsizei, GLsizei));
    GLES(void, glFramebufferRenderbuffer, (GLenum, GLenum, GLenum, GLuint));
    GLES(GLenum, glCheckFramebufferStatus, (GLenum));
    if (!G.fbo) {
        glGenFramebuffers_p(1, &G.fbo);
        glGenRenderbuffers_p(1, &G.color);
        glGenRenderbuffers_p(1, &G.depth);
    }
    glBindRenderbuffer_p(GL_RENDERBUFFER, G.color);
    glRenderbufferStorage_p(GL_RENDERBUFFER, 0x8058 /* GL_RGBA8 */, G.gw, G.gh);
    glBindRenderbuffer_p(GL_RENDERBUFFER, G.depth);
    glRenderbufferStorage_p(GL_RENDERBUFFER, 0x88F0 /* GL_DEPTH24_STENCIL8 */, G.gw, G.gh);
    glBindFramebuffer_p(GL_FRAMEBUFFER, G.fbo);
    glFramebufferRenderbuffer_p(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_RENDERBUFFER, G.color);
    glFramebufferRenderbuffer_p(GL_FRAMEBUFFER, GL_DEPTH_ATTACHMENT, GL_RENDERBUFFER, G.depth);
    glFramebufferRenderbuffer_p(GL_FRAMEBUFFER, GL_STENCIL_ATTACHMENT, GL_RENDERBUFFER, G.depth);
    GLenum st = glCheckFramebufferStatus_p(GL_FRAMEBUFFER);
    G.fbw = G.gw, G.fbh = G.gh;
    fprintf(stderr, "[ios] game framebuffer %u: %dx%d, status %#x\n", G.fbo, G.gw, G.gh, st);
    gl4es_setMainFBO(G.fbo);  // also rebinds whatever gl4es has bound
}

// Touches arrive as SDL's synthesized mouse events (which == SDL_TOUCH_MOUSEID) in view points; the game reads
// the mouse only through events, in its window's pixels. Map them in an event filter, which runs before SDL
// queues the event. Other mouse events (upstream's MINA4MAC_CLICKS script) are already in game pixels.
static int SDLCALL map_touch_mouse(void *ud, SDL_Event *e) {
    (void)ud;
    int gx, gy;
    switch (e->type) {
    case SDL_MOUSEMOTION:
        if (e->motion.which != SDL_TOUCH_MOUSEID) break;
        ios_map_point((float)e->motion.x, (float)e->motion.y, &gx, &gy);
        if (G.dw) e->motion.xrel = e->motion.xrel * G.gw * G.scale / G.dw, e->motion.yrel = e->motion.yrel * G.gh * G.scale / G.dh;
        e->motion.x = gx, e->motion.y = gy;
        break;
    case SDL_MOUSEBUTTONDOWN:
    case SDL_MOUSEBUTTONUP:
        if (e->button.which != SDL_TOUCH_MOUSEID) break;
        if (e->type == SDL_MOUSEBUTTONDOWN) {
            extern void touch_overlay_mouse_used(void);
            touch_overlay_mouse_used();  // the game is in mouse mode now: the next stick touch wakes the pad mode
        }
        ios_map_point((float)e->button.x, (float)e->button.y, &gx, &gy);
        e->button.x = gx, e->button.y = gy;
        break;
    }
    return 1;
}

void ios_controls_start(void);  // controls.m

SDL_Window *ios_SDL_CreateWindow(const char *title, int x, int y, int w, int h, Uint32 flags) {
    if (w > 0 && h > 0) G.gw = w, G.gh = h;
    SDL_SetEventFilter(map_touch_mouse, NULL);
    ios_controls_start();
    fprintf(stderr, "[ios] game window %dx%d (flags %#x)\n", w, h, flags);
    return SDL_CreateWindow(title, x, y, w, h, flags | SDL_WINDOW_ALLOW_HIGHDPI | SDL_WINDOW_FULLSCREEN);
}

void ios_SDL_SetWindowSize(SDL_Window *w, int width, int height) {
    (void)w;
    if (width > 0 && height > 0 && (width != G.gw || height != G.gh)) {
        fprintf(stderr, "[ios] game window size %dx%d\n", width, height);
        G.gw = width, G.gh = height;
        if (SDL_GL_GetCurrentContext()) ensure_offscreen();
    }
}

void ios_SDL_GetWindowSize(SDL_Window *w, int *width, int *height) {
    (void)w;
    if (width) *width = G.gw;
    if (height) *height = G.gh;
}

void ios_SDL_GL_GetDrawableSize(SDL_Window *w, int *width, int *height) { ios_SDL_GetWindowSize(w, width, height); }

// View point (SDL touch/mouse coordinates on iOS) -> game window pixel. Returns 0 outside the game's picture.
int ios_map_point(float px, float py, int *gx, int *gy) {
    if (!G.dw || !G.dh) return 0;
    float vx = px * G.scale, vy = py * G.scale;  // view pixels, origin top-left
    float fx = (vx - G.dx) * G.gw / G.dw, fy = (vy - (G.vh - G.dy - G.dh)) * G.gh / G.dh;
    int inside = fx >= 0 && fy >= 0 && fx < G.gw && fy < G.gh;
    // Touches in the letterbox bars land on the nearest edge of the picture rather than outside the window.
    *gx = fx < 0 ? 0 : fx >= G.gw ? G.gw - 1 : (int)fx;
    *gy = fy < 0 ? 0 : fy >= G.gh ? G.gh - 1 : (int)fy;
    return inside;
}

static void present(SDL_Window *w) {
    GLES(void, glBindFramebuffer, (GLenum, GLuint));
    GLES(void, glBlitFramebuffer, (GLint, GLint, GLint, GLint, GLint, GLint, GLint, GLint, GLbitfield, GLenum));
    GLES(GLboolean, glIsEnabled, (GLenum));
    GLES(void, glEnable, (GLenum));
    GLES(void, glDisable, (GLenum));
    GLES(void, glGetBooleanv, (GLenum, GLboolean *));
    GLES(void, glGetFloatv, (GLenum, GLfloat *));
    GLES(void, glColorMask, (GLboolean, GLboolean, GLboolean, GLboolean));
    GLES(void, glClearColor, (GLfloat, GLfloat, GLfloat, GLfloat));
    GLES(void, glClear, (GLbitfield));
    GLuint view = view_framebuffer(w);
    int pw = 0, ph = 0, ww = 0, wh = 0;
    SDL_GL_GetDrawableSize(w, &pw, &ph);
    SDL_GetWindowSize(w, &ww, &wh);
    if (!view || pw <= 0 || ph <= 0 || !G.fbo) return;
    if (ph > pw) {  // the app is landscape-only: a portrait drawable is a stale cover-screen launch (scene_bridge.m)
        static double next;
        struct timespec ts;
        clock_gettime(CLOCK_MONOTONIC, &ts);
        double now = ts.tv_sec + ts.tv_nsec / 1e9;
        if (now >= next) {
            extern void ios_fix_orientation(void);
            ios_fix_orientation();
            next = now + 2;
        }
    }
    static int lastpw, lastph;
    if (pw != lastpw || ph != lastph) {
        fprintf(stderr, "[ios] drawable %dx%d px\n", pw, ph);
        lastpw = pw, lastph = ph;
    }
    G.vw = pw, G.vh = ph, G.scale = ww > 0 ? (float)pw / ww : 1;
    if ((long)pw * G.fbh <= (long)ph * G.fbw) G.dw = pw, G.dh = (int)((long)pw * G.fbh / G.fbw);
    else G.dh = ph, G.dw = (int)((long)ph * G.fbw / G.fbh);
    G.dx = (pw - G.dw) / 2, G.dy = (ph - G.dh) / 2;
    // Clear and blit ignore the viewport but obey the scissor test and color mask: save, neutralize, restore.
    GLboolean scissor = glIsEnabled_p(GL_SCISSOR_TEST), mask[4];
    GLfloat clear[4];
    glGetBooleanv_p(GL_COLOR_WRITEMASK, mask);
    glGetFloatv_p(GL_COLOR_CLEAR_VALUE, clear);
    glDisable_p(GL_SCISSOR_TEST);
    glColorMask_p(1, 1, 1, 1);
    glBindFramebuffer_p(0x8CA8 /* GL_READ_FRAMEBUFFER */, G.fbo);
    glBindFramebuffer_p(0x8CA9 /* GL_DRAW_FRAMEBUFFER */, view);
    glClearColor_p(0, 0, 0, 1);
    glClear_p(GL_COLOR_BUFFER_BIT);
    glBlitFramebuffer_p(0, 0, G.fbw, G.fbh, G.dx, G.dy, G.dx + G.dw, G.dy + G.dh, GL_COLOR_BUFFER_BIT, GL_LINEAR);
    glClearColor_p(clear[0], clear[1], clear[2], clear[3]);
    glColorMask_p(mask[0], mask[1], mask[2], mask[3]);
    if (scissor) glEnable_p(GL_SCISSOR_TEST);
    glBindFramebuffer_p(GL_FRAMEBUFFER, view);
    GLES(void, glBindRenderbuffer, (GLenum, GLuint));
    glBindRenderbuffer_p(GL_RENDERBUFFER, view_colorbuffer);  // SDL's swap presents the bound renderbuffer
    static int logged;
    if (logged < 3) {  // diagnostics for the first presents only (glReadPixels stalls the GPU)
        GLES(GLenum, glGetError, (void));
        GLES(GLenum, glCheckFramebufferStatus, (GLenum));
        GLES(void, glReadPixels, (GLint, GLint, GLsizei, GLsizei, GLenum, GLenum, void *));
        GLenum err = glGetError_p();
        glBindFramebuffer_p(GL_FRAMEBUFFER, G.fbo);
        unsigned char px[4] = {0}, pv[4] = {0};
        glReadPixels_p(G.fbw / 2, G.fbh / 2, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, px);
        glBindFramebuffer_p(GL_FRAMEBUFFER, view);
        GLenum vst = glCheckFramebufferStatus_p(GL_FRAMEBUFFER);
        glReadPixels_p(pw / 2, ph / 2, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, pv);
        fprintf(stderr, "[ios] present #%d: blit err %#x, view fb %u status %#x, game px %u,%u,%u,%u view px %u,%u,%u,%u\n",
                logged, err, view, vst, px[0], px[1], px[2], px[3], pv[0], pv[1], pv[2], pv[3]);
    }
    if (!logged++) fprintf(stderr, "[ios] present %dx%d -> view %dx%d px (%dx%d pt) at %d,%d size %dx%d\n",
                           G.fbw, G.fbh, pw, ph, ww, wh, G.dx, G.dy, G.dw, G.dh);
}

int ios_SDL_GL_SetAttribute(SDL_GLattr attr, int value) {
    switch (attr) {  // the context is GLES3 for gl4es whatever desktop version/profile the game asks for
    case SDL_GL_CONTEXT_MAJOR_VERSION:
    case SDL_GL_CONTEXT_MINOR_VERSION:
    case SDL_GL_CONTEXT_PROFILE_MASK:
    case SDL_GL_CONTEXT_FLAGS:
        fprintf(stderr, "[ios] SDL_GL_SetAttribute(%d, %d) ignored (GLES3 + gl4es)\n", (int)attr, value);
        return 0;
    default:
        return SDL_GL_SetAttribute(attr, value);
    }
}

SDL_GLContext ios_SDL_GL_CreateContext(SDL_Window *w) {
    // GLES3 for glBlitFramebuffer in present(); gl4es itself uses the GLES2 subset (LIBGL_ES=2).
    SDL_GL_SetAttribute(SDL_GL_CONTEXT_PROFILE_MASK, SDL_GL_CONTEXT_PROFILE_ES);
    SDL_GL_SetAttribute(SDL_GL_CONTEXT_MAJOR_VERSION, 3);
    SDL_GL_SetAttribute(SDL_GL_CONTEXT_MINOR_VERSION, 0);
    SDL_GLContext c = SDL_GL_CreateContext(w);
    if (!c) {
        fprintf(stderr, "[ios] SDL_GL_CreateContext failed: %s\n", SDL_GetError());
        return c;
    }
    static int inited;
    if (!inited) {
        set_getprocaddress(gles_proc);
        initialize_gl4es();
        inited = 1;
        fprintf(stderr, "[ios] gl4es initialized\n");
    }
    ensure_offscreen();
    return c;
}

int ios_SDL_GL_MakeCurrent(SDL_Window *w, SDL_GLContext c) {
    int r = SDL_GL_MakeCurrent(w, c);
    if (r == 0 && w && c && G.fbo) gl4es_setMainFBO(G.fbo);
    return r;
}

// Every 5 s: frames presented and the app's memory footprint (what jetsam counts) to the log.
static void log_stats(void) {
    static double t0;
    static int frames;
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    double now = ts.tv_sec + ts.tv_nsec / 1e9;
    if (!t0) t0 = now;
    frames++;
    if (now - t0 < 5) return;
    task_vm_info_data_t vi;
    mach_msg_type_number_t n = TASK_VM_INFO_COUNT;
    double mb = task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vi, &n) == KERN_SUCCESS
                    ? vi.phys_footprint / 1048576.0 : -1;
    extern size_t os_proc_available_memory(void);  // <os/proc.h>: how much more iOS lets this app use
    fprintf(stderr, "[ios] stats: %.1f fps, footprint %.0f MB, available %.0f MB\n", frames / (now - t0), mb,
            os_proc_available_memory() / 1048576.0);
    t0 = now, frames = 0;
}

// Key press/release for touch gestures (main thread): SDL's internal keyboard path updates both the key state
// and the event queue, as a hardware key would.
extern int SDL_SendKeyboardKey(Uint8 state, SDL_Scancode scancode);
void ios_key(int scancode, int down) { SDL_SendKeyboardKey(down ? SDL_PRESSED : SDL_RELEASED, (SDL_Scancode)scancode); }

// Test hook: NOITA_PAD_SCRIPT="t:a<axis>=<value>;t:b<button>=<0|1>;t:p0=0;t:k<scancode>=<0|1>;..." (p toggles the
// on-screen pad, k presses/releases a key) (t = seconds after the first frame)
// attaches an SDL virtual game controller at the first frame and applies each step at its time. It drives the same
// SDL game-controller path as Apple's on-screen pad and physical controllers, so on-device runs can check controls
// without touching the phone. SDL_CONTROLLER_AXIS_* / SDL_CONTROLLER_BUTTON_* numbering.
static void pad_script(void) {
    static const char *next;
    static int dev = -2;
    static SDL_Joystick *js;
    static double t0;
    if (dev == -2) {
        next = getenv("NOITA_PAD_SCRIPT");
        dev = -1;
        if (!next || !*next) return;
        SDL_InitSubSystem(SDL_INIT_GAMECONTROLLER);
        SDL_VirtualJoystickDesc d;
        SDL_zero(d);
        d.version = SDL_VIRTUAL_JOYSTICK_DESC_VERSION;
        d.type = SDL_JOYSTICK_TYPE_GAMECONTROLLER;
        d.naxes = SDL_CONTROLLER_AXIS_MAX;
        d.nbuttons = SDL_CONTROLLER_BUTTON_MAX;
        d.name = "noita-ios test pad";
        dev = SDL_JoystickAttachVirtualEx(&d);
        js = dev >= 0 ? SDL_JoystickOpen(dev) : NULL;
        fprintf(stderr, "[ios] test pad: device %d %s (%s)\n", dev, js ? "open" : "failed", SDL_GetError());
        struct timespec ts;
        clock_gettime(CLOCK_MONOTONIC, &ts);
        t0 = ts.tv_sec + ts.tv_nsec / 1e9;
    }
    if (!js || !next || !*next) return;
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    double now = ts.tv_sec + ts.tv_nsec / 1e9 - t0;
    double t;
    char kind;
    int idx, val, n = 0;
    while (next && *next && sscanf(next, "%lf:%c%d=%d%n", &t, &kind, &idx, &val, &n) == 4 && now >= t) {
        extern void ios_controls_toggle(void);
        int r = 0;
        if (kind == 'a') r = SDL_JoystickSetVirtualAxis(js, idx, (Sint16)val);
        else if (kind == 'b') r = SDL_JoystickSetVirtualButton(js, idx, (Uint8)val);
        else if (kind == 'p') ios_controls_toggle();  // on-screen pad hide/show, as a two-finger tap does
        else if (kind == 'k') ios_key(idx, val);  // key press/release
        fprintf(stderr, "[ios] test pad t=%.1f %c%d=%d (%d)\n", now, kind, idx, val, r);
        next += n;
        if (*next == ';') next++;
    }
}

// SDL gives the window input focus only on a "did become active" that comes after the window exists. Launched
// straight into the foreground (the usual case), the window never gets it, and the game then ignores
// controllers (it reads them only while its window has focus; touches still work, being events). So when the app
// is active and the window lacks focus, give it focus (SDL's internal SDL_SetKeyboardFocus, which also sends
// SDL_WINDOWEVENT_FOCUS_GAINED). The app's own did-resign-active still takes focus away.
extern void SDL_SetKeyboardFocus(SDL_Window *window);
extern int ios_app_active(void);  // scene_bridge.m
static void ensure_focus(SDL_Window *w) {
    static int last = -1;
    int focus = (SDL_GetWindowFlags(w) & SDL_WINDOW_INPUT_FOCUS) != 0;
    if (!focus && ios_app_active()) {
        SDL_SetKeyboardFocus(w);
        focus = (SDL_GetWindowFlags(w) & SDL_WINDOW_INPUT_FOCUS) != 0;
        fprintf(stderr, "[ios] window had no input focus while active: focus given (%d)\n", focus);
    }
    if (focus != last) {
        fprintf(stderr, "[ios] window input focus %d\n", focus);
        last = focus;
    }
    // SDL may give the window focus during the game's startup, and the game can miss that FOCUS_GAINED event
    // (it then never polls controllers: seen on device with build 6 and 7 binaries alike). Half a second after
    // the app becomes active, replay the focus change (lost + gained in the same frame) so the running game
    // sees it. Repeats on each return from the background.
    static int active_frames;
    if (!ios_app_active()) {
        active_frames = 0;
    } else if (++active_frames == 30) {
        SDL_SetKeyboardFocus(NULL);
        SDL_SetKeyboardFocus(w);
        fprintf(stderr, "[ios] focus replayed for the game (%d)\n", (SDL_GetWindowFlags(w) & SDL_WINDOW_INPUT_FOCUS) != 0);
    }
}

void ios_SDL_GL_SwapWindow(SDL_Window *w) {
    ensure_focus(w);
    // The game reads the controller but never pumps SDL events, so a virtual joystick's state (the on-screen
    // controls) is only copied into the joystick on SDL_JoystickUpdate: pump once per frame.
    static int pumps = 0;
    SDL_JoystickUpdate();
    if (pumps < 3 && getenv("NOITA_TOUCH")) {
        pumps++;
        extern SDL_Joystick *ios_touch_js(void);
        SDL_Joystick *j = ios_touch_js();
        fprintf(stderr, "[ios] pump %d: pad %p axes[0]=%d axes[5]=%d\n", pumps, (void *)j,
                j ? SDL_JoystickGetAxis(j, SDL_CONTROLLER_AXIS_LEFTX) : -9,
                j ? SDL_JoystickGetAxis(j, SDL_CONTROLLER_AXIS_RIGHTX) : -9);
    }
    log_stats();
    pad_script();
    extern void ios_menu_watch(void);
    ios_menu_watch();
    gl4es_pre_swap();
    ensure_offscreen();
    present(w);
    SDL_GL_SwapWindow(w);
    gl4es_setMainFBO(G.fbo);  // back to the game's framebuffer (or whatever gl4es had bound)
}

static void open_log(const char *docs) {
    char path[4096], old[4096];
    snprintf(path, sizeof path, "%s/mina4mac.log", docs);
    snprintf(old, sizeof old, "%s/mina4mac.log.1", docs);
    rename(path, old);
    if (!getenv("NOITA_LOG_CONSOLE")) {  // NOITA_LOG_CONSOLE=1 (simctl launch --console): keep stderr on the console
        freopen(path, "a", stderr);
        setvbuf(stderr, NULL, _IOLBF, 0);
        dup2(fileno(stderr), STDOUT_FILENO);
    }
}

// The game folder: Documents/noita, or any folder up to two levels below Documents that holds noita.exe and
// data/data.wak (however the owner named it when copying it over).
__attribute__((weak)) void ios_steam_spike(void) {}  // steam_spike.c's definition wins when linked

int main(int argc, char **argv) {  // SDL_main.h turns this into SDL_main, which SDL2main runs inside UIKit
    char docs[4096], game[4096];
    snprintf(docs, sizeof docs, "%s/Documents", getenv("HOME"));
    mkdir(docs, 0755);
    open_log(docs);
    extern void ios_steam_boot_sync(void);         // glue/steam_ui.m: automatic Steam Cloud save sync (signed in only)
    extern void ios_steam_apply_cloud_save(void);  // glue/steam_ui.m: swap in a downloaded Steam Cloud save
    ios_steam_boot_sync();
    ios_steam_apply_cloud_save();
    if (!getenv("NOITA_DIR")) {
        // The launcher (glue/launcher.m) finds the game, or walks the player through importing it.
        extern const char *ios_launcher_run(const char *docs, int force);
        const char *l = getenv("NOITA_LAUNCHER");
        snprintf(game, sizeof game, "%s", ios_launcher_run(docs, l && *l == '1'));
        if (!*game) return 0;
        setenv("NOITA_DIR", game, 1);
    }
    // SDL on iOS exposes the accelerometer as joystick 0 by default; the game would see a "controller" that
    // isn't one. NOITA_ACCEL_JOYSTICK=1 restores SDL's default.
    const char *accel = getenv("NOITA_ACCEL_JOYSTICK");
    SDL_SetHint(SDL_HINT_ACCELEROMETER_AS_JOYSTICK, accel && *accel == '1' ? "1" : "0");
    // gl4es defaults; the user can still override any LIBGL_* in the environment.
    setenv("LIBGL_ES", "2", 0);
    setenv("LIBGL_GL", "21", 0);
    fprintf(stderr, "[ios] NOITA_DIR=%s\n", getenv("NOITA_DIR"));
    ios_steam_spike();  // a no-op unless STEAMKIT=1 links glue/steam_spike.c
    extern void ios_audio_session(void);
    ios_audio_session();
    extern void ios_game_setup(const char *game);
    ios_game_setup(getenv("NOITA_DIR"));  // fit config.xml to the screen, install the noita_ios mod
    return mina4mac_main(argc, argv);
}
