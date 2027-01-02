// Desktop OpenGL at the screen's scale for a program that doesn't support high-resolution displays.
//
// Such a program is told a backing scale of 1 (core/appkit/appkit.mm) and sets up its drawing in points. Its
// views' OpenGL surfaces are made at the screen's scale all the same, and the calls that take sizes in the
// screen's pixels are scaled while the screen is the framebuffer drawn to: the viewport, the scissor box,
// line width and point size, and a blit's rectangle on the screen's side. What the program reads back is in
// points: the viewport and scissor box it set, and the screen's pixels, read or copied into a texture through
// a framebuffer of the size it asked for. So it draws its textures at the screen's full resolution and never
// sees a difference.
//
// A few calls can't be hidden so: glDrawPixels, glBitmap and glCopyPixels on the screen, a depth or stencil
// read from it, a GLSL program that reads gl_FragCoord drawing on the screen, and an ARB fragment program
// that reads fragment.position. The first of these drops the program's OpenGL back to scale 1 for the rest
// of the run (logged as "Retina: ...").
//
// G5's games (a view of class KDMainView) are drawn at scale 1 too, unless B32_GL_SCALE=2.
//
// B32_GL_SCALE=1 keeps every OpenGL surface at scale 1 from the start; B32_GL_SCALE=drop:N drops to 1 after the Nth
// present, a test of the switch. A program that supports high-resolution
// displays gets none of this: it sees the real scale and sizes its own drawing.

#include "core/Log.h"
#include "core/appkit/Carbon.h"
#include "core/thunks/Thunks.h"

#import <AppKit/AppKit.h>
#include <sys/stat.h>
#include <OpenGL/OpenGL.h>
#include <OpenGL/gl.h>
#include <OpenGL/glext.h>
#include <objc/runtime.h>

#include <atomic>
#include <cstdlib>
#include <cstring>
#include <mutex>
#include <string>
#include <vector>
#include <unordered_map>
#include <unordered_set>

#pragma clang diagnostic ignored "-Wdeprecated-declarations"

using namespace b32;

namespace b32::gl {
extern std::atomic<int> listPairs;  // Thunks.cpp
extern void (*callInListPair)(const char *name);
}  // namespace b32::gl
namespace {

constexpr GLenum kFramebuffer = 0x8D40, kReadFramebuffer = 0x8CA8, kDrawFramebuffer = 0x8CA9;
constexpr GLenum kDrawFramebufferBinding = 0x8CA6, kReadFramebufferBinding = 0x8CAA;
constexpr GLenum kRenderbuffer = 0x8D41, kColorAttachment0 = 0x8CE0;
constexpr GLenum kPixelPackBufferBinding = 0x88ED, kCurrentProgram = 0x8B8D;

std::atomic<bool> droppedToOne{false};

// B32_TRACE_RETINA=1 logs each viewport and scissor box with the scale it is put to the host at.
bool tracing() {
    static const bool on = getenv("B32_TRACE_RETINA") != nullptr;
    return on;
}

bool offFromStart() {
    static const bool off = [] {
        const char *setting = getenv("B32_GL_SCALE");
        return setting && atoi(setting) == 1;
    }();
    return off;
}

bool active() { return !b32::appkit::guestHighResolution() && !offFromStart() && !droppedToOne.load(); }

// Contexts whose surface has a set size (CGLSetParameter's kCGLCPSurfaceBackingSize), from the program (The Island:
// Castaway 2 sizes it to the screen) or from Bridge32 for a display mode or full screen (Nanosaur 2), which was
// multiplied by this scale.
std::mutex sizedLock;
std::unordered_map<CGLContextObj, int> sizedByProgram;
int programSizedScale(CGLContextObj cgl) {
    std::lock_guard<std::mutex> guard(sizedLock);
    auto it = sizedByProgram.find(cgl);
    return it == sizedByProgram.end() ? 0 : it->second;
}

// The surface's pixels to a point for the current context: the window's scale for a context drawing in a view,
// 1 for one drawing at a set size (an emulated display mode, full screen) or with no view.
int contextScale() {
    if (!active()) return 1;
    CGLContextObj cgl = CGLGetCurrentContext();
    if (!cgl) return 1;
    GLint fixedSize = 0;
    if (CGLIsEnabled(cgl, kCGLCESurfaceBackingSize, &fixedSize) == kCGLNoError && fixedSize) {
        int scale = programSizedScale(cgl);
        return scale ? scale : 1;
    }
    NSOpenGLContext *context = [NSOpenGLContext currentContext];
    NSWindow *window = context.view.window;
    if (!window) return 1;
    CGFloat scale = window.backingScaleFactor;
    return scale >= 2 ? int(scale) : 1;
}

GLint binding(GLenum name) {
    GLint value = 0;
    glGetIntegerv(name, &value);
    return value;
}
bool drawingOnScreen() { return binding(kDrawFramebufferBinding) == 0; }
bool readingScreen() { return binding(kReadFramebufferBinding) == 0; }
// The scale to apply to a size the program gives for what it draws on now.
int drawScale() {
    int scale = contextScale();
    return scale > 1 && drawingOnScreen() ? scale : 1;
}
int readScale() {
    int scale = contextScale();
    return scale > 1 && readingScreen() ? scale : 1;
}

// What the program set, per context: the viewport and scissor box in its own units.
struct Boxes {
    GLint viewport[4] = {0, 0, 0, 0}, scissor[4] = {0, 0, 0, 0};
    bool viewportSet = false, scissorSet = false;
    bool popped = false;  // glPopAttrib put back boxes this file did not see set, at the scale of their time
    int appliedScale = 1;  // the scale the boxes were last put to the host at, while drawing on the screen
};
std::mutex boxesLock;
std::unordered_map<CGLContextObj, Boxes> boxesByContext;

// Display lists compiled with a viewport or scissor box in them, and the scale it went in at. A list compiled at scale
// 2 and called after the drop to scale 1 puts the doubled box to the host; the box goes again in points after the
// call. Annex (MegaGlest) compiles its viewport into the lists that set up each frame's 3D and 2D drawing.
struct ListBoxes {
    GLint viewport[4] = {0, 0, 0, 0}, scissor[4] = {0, 0, 0, 0};
    bool viewportSet = false, scissorSet = false;
    int scale = 1;
};
std::mutex listsLock;
std::unordered_map<GLuint, ListBoxes> boxesByList;
// The list being compiled, if any, with a box the program gives now: recorded with the scale it goes in at.
void recordListBox(GLenum which, const GLint box[4]) {
    // A core-profile context has no lists, and the query raises GL_INVALID_ENUM there, which the program finds with
    // glGetError (PixelShop raised an exception of its own for it).
    const char *version = reinterpret_cast<const char *>(glGetString(GL_VERSION));
    if (!version || version[0] >= '3') return;
    GLint list = 0;
    glGetIntegerv(GL_LIST_INDEX, &list);
    if (!list) return;
    std::lock_guard<std::mutex> guard(listsLock);
    ListBoxes &boxes = boxesByList[GLuint(list)];
    boxes.scale = drawScale();
    if (which == GL_VIEWPORT) std::memcpy(boxes.viewport, box, sizeof boxes.viewport), boxes.viewportSet = true;
    else std::memcpy(boxes.scissor, box, sizeof boxes.scissor), boxes.scissorSet = true;
}

void applyViewport(const GLint box[4], int scale) { glViewport(box[0] * scale, box[1] * scale, box[2] * scale, box[3] * scale); }
void applyScissor(const GLint box[4], int scale) { glScissor(box[0] * scale, box[1] * scale, box[2] * scale, box[3] * scale); }

// The current context's boxes put to the host again at the scale of what it draws on now.
void reapplyBoxes() {
    CGLContextObj cgl = CGLGetCurrentContext();
    if (!cgl) return;
    Boxes boxes;
    {
        std::lock_guard<std::mutex> guard(boxesLock);
        auto it = boxesByContext.find(cgl);
        if (it == boxesByContext.end()) return;
        boxes = it->second;
    }
    int scale = drawScale();
    if (boxes.viewportSet) applyViewport(boxes.viewport, scale);
    if (boxes.scissorSet) applyScissor(boxes.scissor, scale);
    if (drawingOnScreen()) {
        std::lock_guard<std::mutex> guard(boxesLock);
        boxesByContext[cgl].appliedScale = scale;
    }
}

void recordDefaultBoxes(bool popped = false);
void dropToOne(const char *why) {
    // A viewport or scissor box the program never set is the surface's size at the scale it had: recorded in points, so that
    // it is put again below. Babylon 5: I've Found Her sets no viewport and reads the screen's depth, and a quarter of its
    // picture filled the window from then on.
    if (!droppedToOne.load()) recordDefaultBoxes(true);
    if (droppedToOne.exchange(true)) return;
    log("Retina: %s; this program's OpenGL is drawn at scale 1 from here on", why);
    CGLContextObj cgl = CGLGetCurrentContext();
    if (int scale = cgl ? programSizedScale(cgl) : 0) {  // a set size goes back to what it was given as
        GLint size[2] = {0, 0};
        CGLGetParameter(cgl, kCGLCPSurfaceBackingSize, size);
        size[0] /= scale, size[1] /= scale;
        CGLSetParameter(cgl, kCGLCPSurfaceBackingSize, size);
        std::lock_guard<std::mutex> guard(sizedLock);
        sizedByProgram.erase(cgl);
    }
    NSOpenGLContext *context = [NSOpenGLContext currentContext];
    NSView *view = context.view;
    // Every view's getter answers NO from now on (below); its setter has AppKit make the surface again. The current
    // context's view first, then every view of the program's windows: a program with several OpenGL windows draws
    // in the others too (Plasma Pong's first text went to its first window, and it plays in its game mode window).
    void (^remake)() = ^{
        if (view) view.wantsBestResolutionOpenGLSurface = NO;
        for (NSWindow *window in NSApp.windows) {
            NSMutableArray<NSView *> *views = [NSMutableArray array];
            if (window.contentView) [views addObject:window.contentView];
            while (views.count) {
                NSView *v = views.lastObject;
                [views removeLastObject];
                [views addObjectsFromArray:v.subviews];
                if (v != view) v.wantsBestResolutionOpenGLSurface = NO;
            }
        }
    };
    if (NSThread.isMainThread) remake();
    else dispatch_async(dispatch_get_main_queue(), remake);
    if (view) [context update];
    reapplyBoxes();
}

// GLSL shaders that read gl_FragCoord, and the programs they are part of.
std::mutex shadersLock;
std::unordered_set<GLuint> fragCoordShaders, fragCoordPrograms;
bool usesFragCoord(GLuint program) {
    std::lock_guard<std::mutex> guard(shadersLock);
    return fragCoordPrograms.count(program) != 0;
}
void checkProgramOnScreen() {
    if (contextScale() < 2 || !drawingOnScreen()) return;
    GLint program = binding(kCurrentProgram);
    if (program && usesFragCoord(GLuint(program))) dropToOne("a shader that reads gl_FragCoord draws on the screen");
}

// Framebuffers the screen's pixels are read through, at the size the program asked for: per context, as
// framebuffers aren't shared.
struct ReadTarget {
    GLuint framebuffer = 0, renderbuffer = 0;
    GLsizei width = 0, height = 0;
};
struct ReadTargets {
    ReadTarget small, resolved;
};
std::mutex targetsLock;
std::unordered_map<CGLContextObj, ReadTargets> targetsByContext;

void sizeTarget(ReadTarget &target, GLsizei width, GLsizei height) {
    if (!target.framebuffer) {
        glGenFramebuffers(1, &target.framebuffer);
        glGenRenderbuffers(1, &target.renderbuffer);
    }
    if (target.width == width && target.height == height) return;
    GLint previous = binding(0x8CA7 /* GL_RENDERBUFFER_BINDING */);
    glBindRenderbuffer(kRenderbuffer, target.renderbuffer);
    glRenderbufferStorage(kRenderbuffer, GL_RGBA8, width, height);
    glBindRenderbuffer(kRenderbuffer, GLuint(previous));
    glBindFramebuffer(kDrawFramebuffer, target.framebuffer);
    glFramebufferRenderbuffer(kDrawFramebuffer, kColorAttachment0, kRenderbuffer, target.renderbuffer);
    target.width = width, target.height = height;
}

// Runs `read` with the screen's pixels of the box (in points) at (0, 0) of the read framebuffer, scaled down
// to the box's size, then puts the framebuffer bindings back.
template <typename Read> void readScreenScaled(GLint x, GLint y, GLsizei width, GLsizei height, int scale, Read read) {
    CGLContextObj cgl = CGLGetCurrentContext();
    ReadTargets *targets;
    {
        std::lock_guard<std::mutex> guard(targetsLock);
        targets = &targetsByContext[cgl];
    }
    GLint drawFramebuffer = binding(kDrawFramebufferBinding);
    GLboolean scissor = glIsEnabled(GL_SCISSOR_TEST);
    if (scissor) glDisable(GL_SCISSOR_TEST);
    glBindFramebuffer(kDrawFramebuffer, 0);
    GLint samples = binding(GL_SAMPLE_BUFFERS);
    GLint x0 = x * scale, y0 = y * scale, x1 = (x + width) * scale, y1 = (y + height) * scale;
    GLuint source = 0;
    if (samples > 0) {  // a multisampled screen is resolved at its own size first
        sizeTarget(targets->resolved, std::max(x1, targets->resolved.width), std::max(y1, targets->resolved.height));
        glBindFramebuffer(kDrawFramebuffer, targets->resolved.framebuffer);
        glBlitFramebuffer(x0, y0, x1, y1, x0, y0, x1, y1, GL_COLOR_BUFFER_BIT, GL_NEAREST);
        source = targets->resolved.framebuffer;
        glBindFramebuffer(kReadFramebuffer, source);
    }
    sizeTarget(targets->small, std::max<GLsizei>(width, 1), std::max<GLsizei>(height, 1));
    glBindFramebuffer(kDrawFramebuffer, targets->small.framebuffer);
    glBlitFramebuffer(x0, y0, x1, y1, 0, 0, width, height, GL_COLOR_BUFFER_BIT, GL_LINEAR);
    glBindFramebuffer(kReadFramebuffer, targets->small.framebuffer);
    read();
    glBindFramebuffer(kReadFramebuffer, 0);
    glBindFramebuffer(kDrawFramebuffer, GLuint(drawFramebuffer));
    if (scissor) glEnable(GL_SCISSOR_TEST);
}

void *packPointer(Call &c, GuestAddr address) {
    if (binding(kPixelPackBufferBinding)) return reinterpret_cast<void *>(uintptr_t(address));
    return address ? c.mem.ptr<void>(address) : nullptr;
}

bool isDepthOrStencil(GLenum format) {
    return format == GL_DEPTH_COMPONENT || format == GL_STENCIL_INDEX || format == 0x84F9 /* GL_DEPTH_STENCIL */;
}

// The viewport and scissor box start as the surface's size, at the screen's scale, and one the program never sets would
// stay doubled on a framebuffer of its own: before the first is bound, they are recorded in points as if it had set
// them. epacse sets no viewport and draws its 200 x 150 scene in a texture, and a quarter of it filled the window.
void recordDefaultBoxes(bool popped) {
    int scale = contextScale();
    CGLContextObj cgl = CGLGetCurrentContext();
    if (scale == 1 || !cgl || !drawingOnScreen()) return;
    GLint viewport[4] = {}, scissor[4] = {};
    glGetIntegerv(GL_VIEWPORT, viewport);
    glGetIntegerv(GL_SCISSOR_BOX, scissor);
    std::lock_guard<std::mutex> guard(boxesLock);
    Boxes &boxes = boxesByContext[cgl];
    if (boxes.popped && !popped) return;
    if (!boxes.viewportSet && viewport[2] > 0 && viewport[3] > 0) {
        for (int i = 0; i < 4; i++) boxes.viewport[i] = viewport[i] / scale;
        boxes.viewportSet = true, boxes.appliedScale = scale;
    }
    if (!boxes.scissorSet && scissor[2] > 0 && scissor[3] > 0) {
        for (int i = 0; i < 4; i++) boxes.scissor[i] = scissor[i] / scale;
        boxes.scissorSet = true, boxes.appliedScale = scale;
    }
}

void bindFramebuffer(Call &c, void (*bind)(GLenum, GLuint)) {
    GLenum target = c.args.u32();
    GLuint framebuffer = c.args.u32();
    if (framebuffer && target != kReadFramebuffer) recordDefaultBoxes();
    bind(target, framebuffer);
    if (target == kReadFramebuffer) return;
    reapplyBoxes();
    if (framebuffer == 0) checkProgramOnScreen();
}

void blit(Call &c, void (*blitFn)(GLint, GLint, GLint, GLint, GLint, GLint, GLint, GLint, GLbitfield, GLenum)) {
    GLint box[8];
    for (GLint &value : box) value = c.args.i32();
    GLbitfield mask = c.args.u32();
    GLenum filter = c.args.u32();
    int from = readScale(), to = drawScale();
    // A multisampled framebuffer can be copied only at the same size (GL_INVALID_OPERATION otherwise), so the screen's
    // pixels, read at its scale for a framebuffer in points, are resolved at their size first. Velvet Assassin (eON)
    // copies its antialiased screen into a texture to light each scene, and its world was black.
    if (from > 1 && to == 1) {
        GLint drawing = binding(kDrawFramebufferBinding);
        glBindFramebuffer(kDrawFramebuffer, 0);
        bool multisampled = binding(GL_SAMPLE_BUFFERS) > 0;
        glBindFramebuffer(kDrawFramebuffer, GLuint(drawing));
        if (multisampled && (mask & ~GLbitfield(GL_COLOR_BUFFER_BIT))) {  // no depth in the resolved copy
            dropToOne("the depth of a multisampled screen is copied");
            from = 1;
        } else if (multisampled) {
            GLint left = std::max(0, std::min(box[0], box[2])) * from, bottom = std::max(0, std::min(box[1], box[3])) * from;
            GLint right = std::max(box[0], box[2]) * from, top = std::max(box[1], box[3]) * from;
            GLboolean scissor = glIsEnabled(GL_SCISSOR_TEST);
            if (scissor) glDisable(GL_SCISSOR_TEST);
            ReadTargets *targets;
            {
                std::lock_guard<std::mutex> guard(targetsLock);
                targets = &targetsByContext[CGLGetCurrentContext()];
            }
            sizeTarget(targets->resolved, std::max(right, targets->resolved.width), std::max(top, targets->resolved.height));
            glBindFramebuffer(kDrawFramebuffer, targets->resolved.framebuffer);
            glBlitFramebuffer(left, bottom, right, top, left, bottom, right, top, GL_COLOR_BUFFER_BIT, GL_NEAREST);
            glBindFramebuffer(kReadFramebuffer, targets->resolved.framebuffer);
            glBindFramebuffer(kDrawFramebuffer, GLuint(drawing));
            if (scissor) glEnable(GL_SCISSOR_TEST);
            glBlitFramebuffer(box[0] * from, box[1] * from, box[2] * from, box[3] * from, box[4], box[5], box[6], box[7], mask, GL_LINEAR);
            glBindFramebuffer(kReadFramebuffer, 0);
            return;
        }
    }
    for (int i = 0; i < 4; i++) box[i] *= from, box[4 + i] *= to;
    blitFn(box[0], box[1], box[2], box[3], box[4], box[5], box[6], box[7], mask, filter);
    static const bool checkGL = getenv("B32_GL_ERRORS") != nullptr;
    static int told = 0;
    if (!checkGL || told >= 20) return;
    if (GLenum error = glGetError()) {
        told++;
        auto attachment = [](GLenum target, GLenum point) {
            GLint kind = 0, name = 0;
            glGetFramebufferAttachmentParameteriv(target, point, 0x8CD0, &kind);
            if (kind) glGetFramebufferAttachmentParameteriv(target, point, 0x8CD1, &name);
            glGetError();
            return std::to_string(name) + (kind == GL_TEXTURE ? " (texture)" : kind ? " (renderbuffer)" : " (none)");
        };
        GLint reading = binding(kReadFramebufferBinding), drawing = binding(kDrawFramebufferBinding), samples = binding(GL_SAMPLES);
        log("GL error 0x%04x from a blit of mask 0x%x, filter 0x%x: framebuffer %d (status 0x%x, color %s, depth %s) %d,%d to %d,%d into "
            "framebuffer %d (status 0x%x, color %s, depth %s, %d samples) %d,%d to %d,%d",
            error, mask, filter, reading, glCheckFramebufferStatus(kReadFramebuffer), attachment(kReadFramebuffer, kColorAttachment0).c_str(),
            attachment(kReadFramebuffer, 0x8D00).c_str(), box[0], box[1], box[2], box[3], drawing, glCheckFramebufferStatus(kDrawFramebuffer),
            attachment(kDrawFramebuffer, kColorAttachment0).c_str(), attachment(kDrawFramebuffer, 0x8D00).c_str(), samples, box[4], box[5], box[6], box[7]);
    }
}

// -[NSView wantsBestResolutionOpenGLSurface]: YES for a program told scale 1, until it drops to 1.
BOOL bestResolution(id, SEL) { return !droppedToOne.load() && !offFromStart(); }
[[maybe_unused]] const bool surfacesAtScreenScale = [] {
    if (b32::appkit::guestHighResolution()) return false;
    Method m = class_getInstanceMethod([NSView class], @selector(wantsBestResolutionOpenGLSurface));
    if (m) method_setImplementation(m, (IMP)bestResolution);
    return true;
}();

// A thunk here replaces opengl.mm's generated table entry of the same name, whichever file's statics run first
// (ThunkRegistry keeps the first it is given).
struct Replacing {
    Replacing(const char *symbol, ThunkFn fn) { ThunkRegistry::all()[symbol] = fn; }
};
#define RETINA_THUNK(symbol)                                         \
    static void thunk_##symbol(::b32::Call &c);                      \
    static Replacing replacing_##symbol(#symbol, thunk_##symbol);    \
    static void thunk_##symbol(::b32::Call &c)

}  // namespace

namespace b32::gl {
// Pixels drawn on the screen by Bridge32 for the program, as glBitmap draws them (GLUT's bitmap fonts,
// core/appkit/glut.mm): the program drops to scale 1 first.
void screenPixelsDrawn(const char *why) {
    if (drawScale() > 1) dropToOne(why);
}
// The viewport or scissor box the program set, for glGet: false when it set none (the host's answer stands).
bool retinaBox(GLenum name, GLint out[4]) {
    if (name != GL_VIEWPORT && name != GL_SCISSOR_BOX) return false;
    CGLContextObj cgl = CGLGetCurrentContext();
    std::lock_guard<std::mutex> guard(boxesLock);
    auto it = boxesByContext.find(cgl);
    bool popped = false;
    if (it != boxesByContext.end()) {
        const Boxes &boxes = it->second;
        if (name == GL_VIEWPORT && boxes.viewportSet) return std::memcpy(out, boxes.viewport, sizeof boxes.viewport), true;
        if (name == GL_SCISSOR_BOX && boxes.scissorSet) return std::memcpy(out, boxes.scissor, sizeof boxes.scissor), true;
        popped = boxes.popped;
    }
    // Never set: the host's box, the surface's whole size at the context's scale, in points, with a framebuffer of
    // the program's bound too (The Invasion of the Blobs reads it with its framebuffer bound and sets it again after,
    // and the screen's box was doubled twice). A box glPopAttrib put back may be from either scale: the scale of what
    // is drawn on now is the guess.
    int scale = popped ? drawScale() : contextScale();
    if (scale == 1) return false;
    glGetIntegerv(name, out);
    for (int i = 0; i < 4; i++) out[i] /= scale;
    return true;
}
// After each present: a program that set its viewport once, before its view was on a screen of another scale
// (Sheep Goes Left), has its boxes put to the host again at the scale the surface has now.
void retinaAfterPresent() {
    static const long dropAt = [] {
        const char *setting = getenv("B32_GL_SCALE");
        return setting && std::strncmp(setting, "drop:", 5) == 0 ? atol(setting + 5) : 0L;
    }();
    static std::atomic<long> presents{0};
    if (dropAt && ++presents == dropAt) dropToOne("B32_GL_SCALE asked for it");
    // G5's engine (the KD layer) puts its panels and maps together from small tiles, a texel to a point. At twice the size
    // the filter reads past a tile's edges, and lines show where the tiles meet (Virtual City). B32_GL_SCALE=2 leaves
    // these games at the screen's scale.
    static const bool tiled = [] {
        const char *setting = getenv("B32_GL_SCALE");
        return !setting || atoi(setting) != 2;
    }();
    if (tiled && !droppedToOne.load())
        if (Class view = objc_getClass("KDMainView"); view && [[NSOpenGLContext currentContext].view isKindOfClass:view])
            dropToOne("G5's engine draws its pictures in tiles");
    CGLContextObj cgl = CGLGetCurrentContext();
    if (!cgl || !drawingOnScreen()) return;
    int scale = contextScale();
    {
        std::lock_guard<std::mutex> guard(boxesLock);
        auto it = boxesByContext.find(cgl);
        if (it == boxesByContext.end() || it->second.appliedScale == scale) return;
    }
    if (tracing()) log("Retina: the surface's scale is now %d; boxes put again", scale);
    reapplyBoxes();
}
// A surface size about to be set with CGLSetParameter's kCGLCPSurfaceBackingSize, by the program or by Bridge32: it
// is multiplied by the main screen's scale, and the context counted as drawing at that scale.
void retinaSetBackingSize(CGLContextObj cgl, GLint size[2]) {
    int scale = 1;
    if (active()) {
        CGFloat screen = NSScreen.mainScreen.backingScaleFactor;
        scale = screen >= 2 ? int(screen) : 1;
    }
    {
        std::lock_guard<std::mutex> guard(sizedLock);
        if (scale > 1) sizedByProgram[cgl] = scale;
        else sizedByProgram.erase(cgl);
    }
    if (tracing()) log("Retina: a surface sized %d x %d is made %d x %d", size[0], size[1], size[0] * scale, size[1] * scale);
    size[0] *= scale, size[1] *= scale;
}
// CGLGetParameter's kCGLCPSurfaceBackingSize: the size as the program gave it.
void retinaGetBackingSize(CGLContextObj cgl, GLint size[2]) {
    if (int scale = programSizedScale(cgl)) size[0] /= scale, size[1] /= scale;
}
// Called with each GLSL shader's source (core/gl/opengl.mm).
void retinaShaderSource(GLuint shader, const std::string &source) {
    if (source.find("gl_FragCoord") == std::string::npos) return;
    std::lock_guard<std::mutex> guard(shadersLock);
    fragCoordShaders.insert(shader);
}
// Called with each ARB program's text as it is loaded (core/gl/opengl.mm).
void retinaProgramString(GLenum target, const char *text, size_t length) {
    if (target != GL_FRAGMENT_PROGRAM_ARB || contextScale() < 2) return;
    if (std::string(text, length).find("fragment.position") != std::string::npos)
        dropToOne("an ARB fragment program reads fragment.position");
}
}  // namespace b32::gl

RETINA_THUNK(_glViewport) {
    GLint box[4] = {c.args.i32(), c.args.i32(), c.args.i32(), c.args.i32()};
    if (CGLContextObj cgl = CGLGetCurrentContext()) {
        std::lock_guard<std::mutex> guard(boxesLock);
        Boxes &boxes = boxesByContext[cgl];
        std::memcpy(boxes.viewport, box, sizeof box);
        boxes.viewportSet = true;
        if (drawingOnScreen()) boxes.appliedScale = contextScale();
    }
    recordListBox(GL_VIEWPORT, box);
    if (tracing())
        log("Retina: glViewport %d %d %d %d on framebuffer %d at scale %d (context %d)", box[0], box[1], box[2], box[3],
            binding(kDrawFramebufferBinding), drawScale(), contextScale());
    applyViewport(box, drawScale());
}
RETINA_THUNK(_glScissor) {
    GLint box[4] = {c.args.i32(), c.args.i32(), c.args.i32(), c.args.i32()};
    if (CGLContextObj cgl = CGLGetCurrentContext()) {
        std::lock_guard<std::mutex> guard(boxesLock);
        Boxes &boxes = boxesByContext[cgl];
        std::memcpy(boxes.scissor, box, sizeof box);
        boxes.scissorSet = true;
        if (drawingOnScreen()) boxes.appliedScale = contextScale();
    }
    recordListBox(GL_SCISSOR_BOX, box);
    applyScissor(box, drawScale());
}
// GL_INVALID_FRAMEBUFFER_OPERATION (0x0506) with the default framebuffer bound is a context drawing before it has a
// surface (glCheckFramebufferStatus gives GL_FRAMEBUFFER_UNDEFINED), which the Macs of the time let pass: the program
// is not told. Pac the Man X clears its context before aglSetDrawable and stops at any error.
RETINA_THUNK(_glGetError) {
    GLenum error = glGetError();
    if (error == 0x0506 && CGLGetCurrentContext() && binding(kDrawFramebufferBinding) == 0) error = glGetError();
    c.ret(error);
}
// GL_CLAMP blends a texture's outermost half pixel with its border color, black unless set. A picture cut into tiles drawn at
// its size never samples there, but drawn at the screen's scale it does, and thin dark lines showed between the tiles
// (Laser Dolphin's title). At a larger scale the edge pixel is used instead.
static GLint wrapAtScale(GLenum name, GLint value) {
    const bool wrap = name == GL_TEXTURE_WRAP_S || name == GL_TEXTURE_WRAP_T;
    return wrap && value == GL_CLAMP && active() ? GL_CLAMP_TO_EDGE : value;
}
RETINA_THUNK(_glTexParameteri) {
    GLenum target = c.args.u32(), name = c.args.u32();
    glTexParameteri(target, name, wrapAtScale(name, c.args.i32()));
}
RETINA_THUNK(_glTexParameterf) {
    GLenum target = c.args.u32(), name = c.args.u32();
    const GLfloat value = c.args.f32();
    const GLint kept = wrapAtScale(name, GLint(value));
    if (kept == GLint(value)) glTexParameterf(target, name, value);
    else glTexParameteri(target, name, kept);
}
RETINA_THUNK(_glLineWidth) { glLineWidth(c.args.f32() * float(drawScale())); }
RETINA_THUNK(_glPointSize) { glPointSize(c.args.f32() * float(drawScale())); }
// glPushAttrib and glPopAttrib: what the program had set goes with the attributes, and a viewport or scissor box that comes
// back at another scale than what is drawn on now (pushed before the drop to scale 1, or with a framebuffer bound) is put
// again. A pop with no push seen leaves the host's box to answer, measured at the scale of what is drawn on (retinaBox).
namespace {
struct PushedBoxes {
    GLbitfield mask;
    int scale;
    Boxes boxes;
};
std::unordered_map<CGLContextObj, std::vector<PushedBoxes>> pushedBoxes;  // under boxesLock
bool onlyCompiling() { return binding(GL_LIST_INDEX) && binding(GL_LIST_MODE) == GL_COMPILE; }
}  // namespace
RETINA_THUNK(_glPushAttrib) {
    GLbitfield mask = c.args.u32();
    glPushAttrib(mask);
    CGLContextObj cgl = CGLGetCurrentContext();
    if (!cgl || onlyCompiling()) return;
    int scale = drawScale();
    std::lock_guard<std::mutex> guard(boxesLock);
    std::vector<PushedBoxes> &stack = pushedBoxes[cgl];
    if (stack.size() < 64) stack.push_back({mask, scale, boxesByContext[cgl]});
}
RETINA_THUNK(_glPopAttrib) {
    glPopAttrib();
    CGLContextObj cgl = CGLGetCurrentContext();
    if (!cgl || onlyCompiling()) return;
    int scale = drawScale();
    PushedBoxes pushed;
    {
        std::lock_guard<std::mutex> guard(boxesLock);
        Boxes &boxes = boxesByContext[cgl];
        std::vector<PushedBoxes> &stack = pushedBoxes[cgl];
        if (stack.empty()) {
            boxes = Boxes();
            boxes.popped = true;
            return;
        }
        pushed = stack.back();
        stack.pop_back();
        if (pushed.mask & GL_VIEWPORT_BIT) {
            std::memcpy(boxes.viewport, pushed.boxes.viewport, sizeof boxes.viewport);
            boxes.viewportSet = pushed.boxes.viewportSet;
        }
        if (pushed.mask & GL_SCISSOR_BIT) {
            std::memcpy(boxes.scissor, pushed.boxes.scissor, sizeof boxes.scissor);
            boxes.scissorSet = pushed.boxes.scissorSet;
        }
    }
    if (pushed.scale == scale) return;
    GLint box[4];
    if (pushed.mask & GL_VIEWPORT_BIT) {
        glGetIntegerv(GL_VIEWPORT, box);
        for (GLint &value : box) value /= pushed.scale;
        applyViewport(box, scale);
    }
    if (pushed.mask & GL_SCISSOR_BIT) {
        glGetIntegerv(GL_SCISSOR_BOX, box);
        for (GLint &value : box) value /= pushed.scale;
        applyScissor(box, scale);
    }
}
// Apple's OpenGL on Apple Silicon leaves out parts of a display list made of very many pairs of glBegin and glEnd, a polygon
// each, depending on what was drawn just before the list. The cloth and two rails of Amju Super Cool Pool's table never showed, and
// letters showed as rings. While a list is compiled, a glEnd of points, lines, triangles or quads waits. The next glBegin
// of the same kind goes on in the same pair, and any other call but those allowed between the two ends it first.
struct ListPair {
    bool compiling = false;
    bool open = false;    // a glBegin given to the host and no glEnd so far
    bool inside = false;  // the program is between its glBegin and glEnd
    bool whole = false;   // every vertex of the pair counted
    GLenum mode = 0;
    uint32_t corners = 0, vertices = 0;
};
static thread_local ListPair lists;
static void closeListPair() {
    if (!lists.open) return;
    lists.open = lists.inside = false;
    b32::gl::listPairs--;
    glEnd();
}
static void callInListPair(const char *name) {
    if (!lists.open || strncmp(name, "_gl", 3) != 0) return;
    const char *call = name + 3;
    auto is = [&](const char *start) { return strncmp(call, start, strlen(start)) == 0; };
    if (!strcmp(call, "Begin") || !strcmp(call, "End") || !strcmp(call, "EndList")) return;
    if (is("Vertex") && !is("VertexPointer") && !is("VertexAttribPointer")) {
        lists.vertices++;
        return;
    }
    if (is("ArrayElement") || is("Eval") || is("CallList")) {
        lists.whole = false;
        if (lists.inside) return;
    }
    if ((is("Normal") || is("Color") || is("TexCoord") || is("MultiTexCoord") || is("Material") || is("EdgeFlag") || is("Index") ||
         is("FogCoord") || is("SecondaryColor")) &&
        !strstr(call, "Pointer") && !is("ColorMask") && !is("ColorTable") && !is("ColorMaterial") && !is("ColorSubTable") && !is("IndexMask"))
        return;
    if (!lists.inside) closeListPair();
}
[[maybe_unused]] static const bool listPairsHooked = (b32::gl::callInListPair = callInListPair, true);
RETINA_THUNK(_glNewList) {
    GLuint list = c.args.u32();
    GLenum mode = c.args.u32();
    {
        std::lock_guard<std::mutex> guard(listsLock);
        boxesByList.erase(list);
    }
    lists.compiling = true, lists.open = lists.inside = false;
    glNewList(list, mode);
}
// Pairs of glBegin and glEnd joined while a display list is compiled (listPairs, below).
RETINA_THUNK(_glEndList) {
    closeListPair();
    lists.compiling = false;
    glEndList();
}
RETINA_THUNK(_glBegin) {
    GLenum mode = c.args.u32();
    static const bool off = getenv("B32_GL_LIST_PAIRS") && !strcmp(getenv("B32_GL_LIST_PAIRS"), "0");
    const uint32_t corners = mode == GL_POINTS ? 1 : mode == GL_LINES ? 2 : mode == GL_TRIANGLES ? 3 : mode == GL_QUADS ? 4 : 0;
    if (!lists.compiling || !corners || off) {
        closeListPair();
        glBegin(mode);
        return;
    }
    if (!(lists.open && lists.mode == mode)) {
        closeListPair();
        glBegin(mode);
        b32::gl::listPairs++;
    }
    lists.open = lists.inside = lists.whole = true;
    lists.mode = mode, lists.corners = corners, lists.vertices = 0;
}
RETINA_THUNK(_glEnd) {
    if (!lists.inside) {
        glEnd();
        return;
    }
    lists.inside = false;
    // Corners left over would move into the next pair's first polygon.
    if (!lists.whole || lists.vertices % lists.corners) closeListPair();
}
// B32_TRACE_GL_LISTS=FILE: each time the file's date changes, 300 glCallList calls with the state they draw in and the samples
// that passed.
static bool tracedList(Call &c, GLuint list) {
    static const char *set = getenv("B32_TRACE_GL_LISTS");
    if (!set) return false;
    static int left = 0;
    static time_t seen = 0;
    static unsigned calls = 0;
    struct stat info {};
    if (left <= 0 && ++calls % 64 == 0 && stat(set, &info) == 0 && info.st_mtime != seen) seen = info.st_mtime, left = 300;
    if (left <= 0) return false;
    GLint building = 0;
    glGetIntegerv(GL_LIST_INDEX, &building);
    if (building) return false;
    left--;
    GLfloat color[4] = {}, diffuse[4] = {}, ambient[4] = {}, matrix[16] = {};
    GLint texture = 0, source = 0, destination = 0, compare = 0, shade = 0, face = 0, front = 0, environment = 0, alpha = 0;
    GLboolean depthMask = 0;
    glGetFloatv(GL_CURRENT_COLOR, color);
    glGetMaterialfv(GL_FRONT, GL_DIFFUSE, diffuse);
    glGetMaterialfv(GL_FRONT, GL_AMBIENT, ambient);
    glGetFloatv(GL_MODELVIEW_MATRIX, matrix);
    glGetIntegerv(GL_TEXTURE_BINDING_2D, &texture);
    glGetIntegerv(GL_BLEND_SRC, &source);
    glGetIntegerv(GL_BLEND_DST, &destination);
    glGetIntegerv(GL_DEPTH_FUNC, &compare);
    glGetIntegerv(GL_SHADE_MODEL, &shade);
    glGetIntegerv(GL_CULL_FACE_MODE, &face);
    glGetIntegerv(GL_FRONT_FACE, &front);
    glGetBooleanv(GL_DEPTH_WRITEMASK, &depthMask);
    glGetTexEnviv(GL_TEXTURE_ENV, GL_TEXTURE_ENV_MODE, &environment);
    glGetTexLevelParameteriv(GL_TEXTURE_2D, 0, GL_TEXTURE_ALPHA_SIZE, &alpha);
    // The same list without culling and without the depth test, drawn nowhere: what hides a part that does not show.
    GLuint query = 0, samples = 0, uncut = 0, undepth = 0;
    glGenQueries(1, &query);
    for (int pass = 0; pass < 2; pass++) {
        const GLenum what = pass ? GL_DEPTH_TEST : GL_CULL_FACE;
        glPushAttrib(GL_ALL_ATTRIB_BITS);
        glColorMask(0, 0, 0, 0), glDepthMask(0), glDisable(what);
        glPushMatrix();
        glBeginQuery(GL_SAMPLES_PASSED, query);
        glCallList(list);
        glEndQuery(GL_SAMPLES_PASSED);
        glPopMatrix();
        glPopAttrib();
        glGetQueryObjectuiv(query, GL_QUERY_RESULT, pass ? &undepth : &uncut);
    }
    glBeginQuery(GL_SAMPLES_PASSED, query);
    glCallList(list);
    glEndQuery(GL_SAMPLES_PASSED);
    glGetQueryObjectuiv(query, GL_QUERY_RESULT, &samples);
    glDeleteQueries(1, &query);
    // The polygons in it, from the feedback mode with everything in view.
    static std::vector<GLfloat> feedback(1 << 20);
    int polygons = 0, corners = 0;
    {
        glPushAttrib(GL_ALL_ATTRIB_BITS);
        glMatrixMode(GL_PROJECTION), glPushMatrix(), glLoadIdentity(), glOrtho(-1e4, 1e4, -1e4, 1e4, -1e4, 1e4);
        glMatrixMode(GL_MODELVIEW), glPushMatrix(), glLoadIdentity();
        glDisable(GL_CULL_FACE);
        glFeedbackBuffer(GLsizei(feedback.size()), GL_3D, feedback.data());
        glRenderMode(GL_FEEDBACK);
        glCallList(list);
        const GLint count = glRenderMode(GL_RENDER);
        for (GLint i = 0; i < count;) {
            if (feedback[size_t(i)] != GLfloat(GL_POLYGON_TOKEN)) { i++; continue; }
            const int n = int(feedback[size_t(i) + 1]);
            polygons++, corners += n, i += 2 + n * 3;
        }
        if (count < 0) polygons = -1;
        glMatrixMode(GL_PROJECTION), glPopMatrix(), glMatrixMode(GL_MODELVIEW), glPopMatrix();
        glPopAttrib();
    }
    log("list %u from 0x%08x: %u samples (%u uncull, %u undepth, %d polygons of %d corners); at %.1f,%.1f,%.1f; color %.2f %.2f %.2f %.2f%s, diffuse %.2f %.2f %.2f %.2f; texture %d %s (alpha %d, env 0x%x, gen %d); "
        "blend %d 0x%x 0x%x; depth %d 0x%x write %d; cull %d 0x%x 0x%x; light %d (0 on %d), alpha test %d, fog %d, polygon offset %d",
        list, c.cpu.returnAddress(), samples, uncut, undepth, polygons, corners, matrix[12], matrix[13], matrix[14], color[0], color[1], color[2], color[3],
        glIsEnabled(GL_COLOR_MATERIAL) ? " (material)" : "", diffuse[0], diffuse[1], diffuse[2], diffuse[3], texture,
        glIsEnabled(GL_TEXTURE_2D) ? "on" : "off", alpha, environment, glIsEnabled(GL_TEXTURE_GEN_S), glIsEnabled(GL_BLEND), source, destination,
        glIsEnabled(GL_DEPTH_TEST), compare, depthMask, glIsEnabled(GL_CULL_FACE), face, front, glIsEnabled(GL_LIGHTING), glIsEnabled(GL_LIGHT0),
        glIsEnabled(GL_ALPHA_TEST), glIsEnabled(GL_FOG), glIsEnabled(GL_POLYGON_OFFSET_FILL));
    return true;
}
RETINA_THUNK(_glCallList) {
    GLuint list = c.args.u32();
    if (!tracedList(c, list)) glCallList(list);
    ListBoxes boxes;
    {
        std::lock_guard<std::mutex> guard(listsLock);
        auto it = boxesByList.find(list);
        if (it == boxesByList.end()) return;
        boxes = it->second;
    }
    int scale = drawScale();
    if (boxes.scale == scale) return;
    if (boxes.viewportSet) applyViewport(boxes.viewport, scale);
    if (boxes.scissorSet) applyScissor(boxes.scissor, scale);
}
RETINA_THUNK(_glBindFramebuffer) { bindFramebuffer(c, glBindFramebuffer); }
RETINA_THUNK(_glBindFramebufferEXT) { bindFramebuffer(c, glBindFramebufferEXT); }
RETINA_THUNK(_glBlitFramebuffer) { blit(c, glBlitFramebuffer); }
RETINA_THUNK(_glBlitFramebufferEXT) { blit(c, glBlitFramebufferEXT); }

// void glReadPixels(x, y, width, height, format, type, pixels)
RETINA_THUNK(_glReadPixels) {
    GLint x = c.args.i32(), y = c.args.i32();
    GLsizei width = c.args.i32(), height = c.args.i32();
    GLenum format = c.args.u32(), type = c.args.u32();
    void *pixels = packPointer(c, c.args.ptr());
    if (b32::appkit::readScreenForContext(c, CGLGetCurrentContext(), x, y, width, height, format, type, pixels)) return;
    int scale = readScale();
    if (scale > 1 && isDepthOrStencil(format)) {
        dropToOne("the program reads the screen's depth or stencil");
        scale = 1;
    }
    if (scale == 1) return glReadPixels(x, y, width, height, format, type, pixels);
    readScreenScaled(x, y, width, height, scale, [&] { glReadPixels(0, 0, width, height, format, type, pixels); });
}
// void glCopyTexImage2D(target, level, internal, x, y, width, height, border)
RETINA_THUNK(_glCopyTexImage2D) {
    GLenum target = c.args.u32();
    GLint level = c.args.i32();
    GLenum internal = c.args.u32();
    GLint x = c.args.i32(), y = c.args.i32();
    GLsizei width = c.args.i32(), height = c.args.i32();
    GLint border = c.args.i32();
    int scale = readScale();
    if (scale == 1 || isDepthOrStencil(internal) || internal == GL_DEPTH_COMPONENT16 || internal == GL_DEPTH_COMPONENT24 ||
        internal == GL_DEPTH_COMPONENT32)
        return glCopyTexImage2D(target, level, internal, x, y, width, height, border);
    readScreenScaled(x, y, width, height, scale, [&] { glCopyTexImage2D(target, level, internal, 0, 0, width, height, border); });
}
// void glCopyTexSubImage2D(target, level, xoffset, yoffset, x, y, width, height)
RETINA_THUNK(_glCopyTexSubImage2D) {
    GLenum target = c.args.u32();
    GLint level = c.args.i32(), xoffset = c.args.i32(), yoffset = c.args.i32();
    GLint x = c.args.i32(), y = c.args.i32();
    GLsizei width = c.args.i32(), height = c.args.i32();
    int scale = readScale();
    GLint format = 0;
    if (scale > 1) glGetTexLevelParameteriv(target, level, GL_TEXTURE_INTERNAL_FORMAT, &format);
    if (scale == 1 || format == GL_DEPTH_COMPONENT || format == GL_DEPTH_COMPONENT16 || format == GL_DEPTH_COMPONENT24 ||
        format == GL_DEPTH_COMPONENT32)
        return glCopyTexSubImage2D(target, level, xoffset, yoffset, x, y, width, height);
    readScreenScaled(x, y, width, height, scale,
                     [&] { glCopyTexSubImage2D(target, level, xoffset, yoffset, 0, 0, width, height); });
}

// Pixel drawing on the screen, which has no scale: the program drops to 1 first.
RETINA_THUNK(_glDrawPixels) {
    GLsizei width = c.args.i32(), height = c.args.i32();
    GLenum format = c.args.u32(), type = c.args.u32();
    GuestAddr pixels = c.args.ptr();
    if (drawScale() > 1) dropToOne("the program draws pixels on the screen (glDrawPixels)");
    GLint unpack = binding(0x88EF /* GL_PIXEL_UNPACK_BUFFER_BINDING */);
    glDrawPixels(width, height, format, type,
                 unpack ? reinterpret_cast<void *>(uintptr_t(pixels)) : pixels ? c.mem.ptr<void>(pixels) : nullptr);
}
RETINA_THUNK(_glBitmap) {
    GLsizei width = c.args.i32(), height = c.args.i32();
    GLfloat xorig = c.args.f32(), yorig = c.args.f32(), xmove = c.args.f32(), ymove = c.args.f32();
    GuestAddr bitmap = c.args.ptr();
    if (drawScale() > 1) dropToOne("the program draws bitmaps on the screen (glBitmap)");
    GLint unpack = binding(0x88EF);
    glBitmap(width, height, xorig, yorig, xmove, ymove,
             unpack ? reinterpret_cast<const GLubyte *>(uintptr_t(bitmap)) : bitmap ? c.mem.ptr<GLubyte>(bitmap) : nullptr);
}
RETINA_THUNK(_glCopyPixels) {
    GLint x = c.args.i32(), y = c.args.i32();
    GLsizei width = c.args.i32(), height = c.args.i32();
    GLenum type = c.args.u32();
    if (drawScale() > 1 || readScale() > 1) dropToOne("the program copies pixels on the screen (glCopyPixels)");
    glCopyPixels(x, y, width, height, type);
}

// Which programs have a shader that reads gl_FragCoord, and whether one is put to use on the screen.
RETINA_THUNK(_glAttachShader) {
    GLuint program = c.args.u32(), shader = c.args.u32();
    glAttachShader(program, shader);
    std::lock_guard<std::mutex> guard(shadersLock);
    if (fragCoordShaders.count(shader)) fragCoordPrograms.insert(program);
}
RETINA_THUNK(_glAttachObjectARB) { thunk__glAttachShader(c); }
RETINA_THUNK(_glUseProgram) {
    glUseProgram(c.args.u32());
    checkProgramOnScreen();
}
RETINA_THUNK(_glUseProgramObjectARB) { thunk__glUseProgram(c); }
