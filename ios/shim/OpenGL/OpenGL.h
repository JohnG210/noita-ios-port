// iOS shim for the two CGL names mina4mac uses: "is a GL context current" and its identity.
#pragma once
#include <SDL.h>
typedef void *CGLContextObj;
static inline CGLContextObj CGLGetCurrentContext(void) { return (CGLContextObj)SDL_GL_GetCurrentContext(); }
