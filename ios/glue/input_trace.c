// Controller tracing for noita-ios: the SDL2 bridge's joystick/game-controller calls are redirected here
// (build-app.sh REDIR) so the log shows what the game asks for and what SDL answers. Only changes are logged
// (an axis must move by 8000, a button must flip), so a game polling every frame doesn't flood the log.
// Times are seconds since the first traced call; the touch script stamps [ios] touch script t=... separately.
#include <SDL.h>
#include <stdio.h>
#include <time.h>

static double t0;
static double now(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC_RAW, &ts);
    if (!t0) t0 = ts.tv_sec + ts.tv_nsec / 1e9;
    return ts.tv_sec + ts.tv_nsec / 1e9 - t0;
}
#define TRACE(...) fprintf(stderr, __VA_ARGS__)

int ios_SDL_NumJoysticks(void) {
    static int last = -1;
    int n = SDL_NumJoysticks();
    if (n != last) {
        TRACE("[ios] %.1f input: SDL_NumJoysticks -> %d\n", now(), n);
        for (int i = 0; i < n; i++)
            TRACE("[ios] input:   joystick %d: \"%s\" gamecontroller=%d\n", i, SDL_JoystickNameForIndex(i),
                  SDL_IsGameController(i));
        last = n;
    }
    return n;
}

SDL_bool ios_SDL_IsGameController(int i) {
    SDL_bool r = SDL_IsGameController(i);
    TRACE("[ios] input: SDL_IsGameController(%d) -> %d\n", i, r);
    return r;
}

SDL_GameController *ios_SDL_GameControllerOpen(int i) {
    SDL_GameController *c = SDL_GameControllerOpen(i);
    TRACE("[ios] input: GameControllerOpen(%d) -> %p \"%s\"%s%s\n", i, (void *)c,
          c ? SDL_GameControllerName(c) : "", c ? "" : " error: ", c ? "" : SDL_GetError());
    return c;
}

SDL_Joystick *ios_SDL_JoystickOpen(int i) {
    SDL_Joystick *j = SDL_JoystickOpen(i);
    TRACE("[ios] input: JoystickOpen(%d) -> %p \"%s\"%s\n", i, (void *)j, SDL_JoystickName(j),
          j ? "" : SDL_GetError());
    return j;
}

Sint16 ios_SDL_GameControllerGetAxis(SDL_GameController *c, SDL_GameControllerAxis a) {
    Sint16 v = SDL_GameControllerGetAxis(c, a);
    static Sint16 last[SDL_CONTROLLER_AXIS_MAX];
    if (a >= 0 && a < SDL_CONTROLLER_AXIS_MAX && (v > last[a] + 8000 || v < last[a] - 8000)) {
        TRACE("[ios] %.1f input: GameControllerGetAxis(%p, %d) -> %d\n", now(), (void *)c, a, v);
        last[a] = v;
    }
    return v;
}

Uint8 ios_SDL_GameControllerGetButton(SDL_GameController *c, SDL_GameControllerButton b) {
    Uint8 v = SDL_GameControllerGetButton(c, b);
    static Uint8 last[SDL_CONTROLLER_BUTTON_MAX];
    if (b >= 0 && b < SDL_CONTROLLER_BUTTON_MAX && v != last[b]) {
        TRACE("[ios] %.1f input: GameControllerGetButton(%p, %d) -> %d\n", now(), (void *)c, b, v);
        last[b] = v;
    }
    return v;
}

Sint16 ios_SDL_JoystickGetAxis(SDL_Joystick *j, int a) {
    Sint16 v = SDL_JoystickGetAxis(j, a);
    static Sint16 last[64];
    if (a >= 0 && a < 64 && (v > last[a] + 8000 || v < last[a] - 8000)) {
        TRACE("[ios] %.1f input: JoystickGetAxis(%p, %d) -> %d\n", now(), (void *)j, a, v);
        last[a] = v;
    }
    return v;
}

Uint8 ios_SDL_JoystickGetButton(SDL_Joystick *j, int b) {
    Uint8 v = SDL_JoystickGetButton(j, b);
    static Uint8 last[64];
    if (b >= 0 && b < 64 && v != last[b]) {
        TRACE("[ios] %.1f input: JoystickGetButton(%p, %d) -> %d\n", now(), (void *)j, b, v);
        last[b] = v;
    }
    return v;
}
