// GL names the opengl32 bridge references that gl4es doesn't implement (noita-ios).
//  - Fence sync (GL 3.2 / ARB_sync): forwarded to the real GLES GL_APPLE_sync extension, which has the same
//    semantics and enums. gl4es may still hold batched draws when a fence is inserted, so flush it first.
//  - glProvokingVertex, non-square glUniformMatrix*: no GLES2 equivalent; logged once and ignored (Noita's
//    shaders are GLSL 110 and don't use non-square matrices; the log will say if that's wrong).
#include <dlfcn.h>
#include <stdint.h>
#include <stdio.h>

#include <GL/gl.h>
#include <GL/glext.h>

void gl4es_glFlush(void);
void *ios_gles_sym(const char *name);  // sdl_gles_shim.c: dlsym from OpenGLES.framework (aborts if absent)

#define APPLE(type, name, params) static type(*name##_p) params; \
    if (!name##_p) name##_p = (type(*) params)ios_gles_sym(#name "APPLE")

GLsync gl4es_glFenceSync(GLenum condition, GLbitfield flags) {
    APPLE(GLsync, glFenceSync, (GLenum, GLbitfield));
    gl4es_glFlush();
    return glFenceSync_p(condition, flags);
}
GLboolean gl4es_glIsSync(GLsync sync) {
    APPLE(GLboolean, glIsSync, (GLsync));
    return glIsSync_p(sync);
}
void gl4es_glDeleteSync(GLsync sync) {
    APPLE(void, glDeleteSync, (GLsync));
    glDeleteSync_p(sync);
}
GLenum gl4es_glClientWaitSync(GLsync sync, GLbitfield flags, GLuint64 timeout) {
    APPLE(GLenum, glClientWaitSync, (GLsync, GLbitfield, GLuint64));
    return glClientWaitSync_p(sync, flags, timeout);
}
void gl4es_glWaitSync(GLsync sync, GLbitfield flags, GLuint64 timeout) {
    APPLE(void, glWaitSync, (GLsync, GLbitfield, GLuint64));
    glWaitSync_p(sync, flags, timeout);
}
void gl4es_glGetInteger64v(GLenum pname, GLint64 *data) {
    APPLE(void, glGetInteger64v, (GLenum, GLint64 *));
    glGetInteger64v_p(pname, data);
}
void gl4es_glGetSynciv(GLsync sync, GLenum pname, GLsizei bufSize, GLsizei *length, GLint *values) {
    APPLE(void, glGetSynciv, (GLsync, GLenum, GLsizei, GLsizei *, GLint *));
    glGetSynciv_p(sync, pname, bufSize, length, values);
}

#define IGNORED(name) do { static int once; if (!once) { once = 1; \
    fprintf(stderr, "[ios] %s has no GLES2 equivalent: ignored\n", #name); } } while (0)

void gl4es_glProvokingVertex(GLenum mode) { (void)mode; IGNORED(glProvokingVertex); }
#define NONSQUARE(n) void gl4es_glUniformMatrix##n##fv(GLint l, GLsizei c, GLboolean t, const GLfloat *v) \
    { (void)l, (void)c, (void)t, (void)v; IGNORED(glUniformMatrix##n##fv); }
NONSQUARE(2x3)
NONSQUARE(2x4)
NONSQUARE(3x2)
NONSQUARE(3x4)
NONSQUARE(4x2)
NONSQUARE(4x3)
