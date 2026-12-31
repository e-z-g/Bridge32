// Apple's AGL, the OpenGL context API Carbon games use, on NSOpenGLContext.

#include "Carbon.h"

#include "core/Log.h"
#include "core/objc/Bridge.h"
#include "core/Runtime.h"
#include "core/thunks/CTable.h"

#import <AppKit/AppKit.h>
#include <OpenGL/OpenGL.h>
#include <OpenGL/gl.h>
#include <OpenGL/glext.h>

#include <cstring>
#include <mutex>
#include <set>
#include <string>
#include <unordered_map>
#include <unordered_set>
#include <vector>

#pragma clang diagnostic ignored "-Wdeprecated-declarations"

using namespace b32;

namespace b32::gl {
// core/gl/opengl.mm
void swapGuestPixels();
void snapshotPresented();
void retinaAfterPresent();  // core/gl/retina.mm
void retinaSetBackingSize(CGLContextObj cgl, GLint size[2]);
void retinaGetBackingSize(CGLContextObj cgl, GLint size[2]);
}

namespace b32::appkit {
// carbon_ui.mm: a view for a part of a Carbon window, from which AppKit never drags the window; retained.
NSView *carbonPane(NSRect frame);
}  // namespace b32::appkit
namespace b32::gl {
bool keepsBackBuffer();  // opengl.mm
}
namespace {
// AGL attribute numbers.
constexpr int32_t kNone = 0, kAllRenderers = 1, kRGBA = 4, kDouble = 5, kStereo = 6, kPixelSize = 2, kColorSize = 2 /* AGL_BUFFER_SIZE */,
                  kAlphaSize = 11, kDepthSize = 12, kStencilSize = 13, kAccumRed = 14, kFullscreen = 54, kAccelerated = 73,
                  kNoRecovery = 72, kPixelSizeAlias = 50, kRendererID = 70, kSampleBuffers = 55, kSamples = 56;

constexpr int32_t kSwapInterval = 222, kBufferRect = 202, kSwapRect = 200;  // agl.h (203 is AGL_SWAP_LIMIT)
constexpr int32_t kDescAccelerated = 73, kDescVideoMemory = 120, kDescTextureMemory = 121, kDescRendererID = 70, kDescFullscreen = 54,
                  kDescBufferModes = 100, kDescColorModes = 103, kDescDepthModes = 105;

// An AGL context as the guest holds it: a record in its own memory, which begins as the real thing did.
// A program built with aglMacro.h doesn't call glClear(...): it calls through the record,
// (*context->disp.clear)(context->rend, ...). So the record is `rend` (here the record itself) and then the
// dispatch table, a pointer for each OpenGL function in gliDispatch.h's order, each of them a stub that
// drops `rend` and goes on to that function's own thunk.
const char *const kDispatch[] = {
#include "core/gl/gli_dispatch.inc"
};
constexpr uint32_t kDispatchSlots = sizeof kDispatch / sizeof kDispatch[0];
constexpr uint32_t kRecordSize = 4 + kDispatchSlots * 4 + 256;  // and room for what follows the table
constexpr char kForwardPrefix[] = "_gli_";

std::unordered_map<uint32_t, NSOpenGLContext *> aglContexts;

// The thunk behind every slot: the call is for the context named by its first argument.
void dispatchForward(Call &c) {
    struct Target {
        ThunkFn function;
        std::string name;
    };
    // By the stub's own name, which stays where it is for as long as the program runs.
    thread_local std::unordered_map<const char *, Target> targets;
    auto found = targets.find(c.name);
    if (found == targets.end()) {
        std::string name = std::string("_") + (c.name + sizeof kForwardPrefix - 1);
        found = targets.emplace(c.name, Target{ThunkRegistry::find(name), name}).first;
    }
    GuestAddr record = c.args.ptr();
    // By the CGL context, which a CGL program makes current itself (CGLSetCurrentContext): no NSOpenGLContext is
    // current then.
    if (auto context = aglContexts.find(record); context != aglContexts.end() && CGLGetCurrentContext() != context->second.CGLContextObj)
        [context->second makeCurrentContext];
    Call call{c.rt, c.cpu, c.mem, c.heap, c.args, found->second.name.c_str()};
    found->second.function(call);
}
const int dispatchRegistration = [] {
    for (const char *function : kDispatch)
        if (function) ThunkRegistry::all().emplace(std::string(kForwardPrefix) + function, dispatchForward);
    return 0;
}();

GuestAddr aglContextRecord(Call &c, NSOpenGLContext *context) {
    GuestAddr record = c.heap.calloc(1, kRecordSize);
    c.mem.write<uint32_t>(record, record);  // rend: what the record's functions are called with
    for (uint32_t slot = 0; slot < kDispatchSlots; slot++) {
        const char *function = kDispatch[slot];
        if (!function || !ThunkRegistry::find(std::string("_") + function)) continue;
        // A string is answered per name, which the table's thunk would take the record for.
        bool string = !std::strcmp(function, "glGetString");
        c.mem.write<uint32_t>(record + 4 + slot * 4, c.rt.thunks().stubFor(string ? "_aglRecordString" : std::string(kForwardPrefix) + function));
    }
    aglContexts[record] = context;
    return record;
}
// CGL contexts made by CGLCreateContext get the same record (Plants vs. Zombies calls OpenGL through CGLMacro.h's
// cgl_ctx->disp), over an NSOpenGLContext that wraps them; the record is the guest's CGLContextObj.
std::unordered_map<GuestAddr, CGLContextObj> cglRecords;
std::unordered_map<CGLContextObj, GuestAddr> recordOfCGL;
// The NSOpenGLContext over each CGL context, which CGLSetFullScreen shows in the full-screen view.
NSMutableDictionary<NSValue *, NSOpenGLContext *> *cglWrappers() {
    static NSMutableDictionary<NSValue *, NSOpenGLContext *> *wrappers = [[NSMutableDictionary alloc] init];
    return wrappers;
}
}  // namespace
namespace b32::appkit {
CGLContextObj cglFromGuest(uint32_t handle) {
    if (!handle) return nullptr;
    if (auto it = cglRecords.find(handle); it != cglRecords.end()) return it->second;
    if (auto it = aglContexts.find(handle); it != aglContexts.end()) return it->second.CGLContextObj;
    return (CGLContextObj)hostPointer(handle);
}
uint32_t guestCGLHandle(CGLContextObj context) {
    if (!context) return 0;
    if (auto it = recordOfCGL.find(context); it != recordOfCGL.end()) return it->second;
    return hostHandle(context);
}
}  // namespace b32::appkit
namespace {
NSOpenGLContext *contextOf(uint32_t handle) {
    if (!handle) return nil;
    if (auto it = aglContexts.find(handle); it != aglContexts.end()) return it->second;
    return (NSOpenGLContext *)hostPointer(handle);
}

// The current context is each thread's. Royal Envoy 2 loads its pictures on a second thread with a shared context and
// clears it there, and its main thread swaps what aglGetCurrentContext answers.
thread_local uint32_t currentHandle = 0;

// A CGL attribute list, copied out of the guest's byte order: attributes
// ending at a zero, most of them followed by a value (which may be zero too),
// so the ones that stand alone are named.
std::vector<CGLPixelFormatAttribute> hostAttributes(Call &c, GuestAddr list) {
    static const std::set<uint32_t> alone = {1, 5, 6, 51, 52, 53, 54, 57, 58, 59, 60, 61, 71, 72, 73, 74, 75, 76, 78, 80, 81, 83, 90, 91, 96};
    std::vector<CGLPixelFormatAttribute> attributes;
    for (uint32_t i = 0;; i++) {
        uint32_t attribute = c.mem.read<uint32_t>(list + i * 4);
        attributes.push_back(CGLPixelFormatAttribute(attribute));
        if (!attribute) return attributes;
        if (!alone.count(attribute)) attributes.push_back(CGLPixelFormatAttribute(c.mem.read<uint32_t>(list + ++i * 4)));
    }
}
}  // namespace

namespace {
// The pixel format for an AGL attribute list, as a handle (0 when the host has none).
uint32_t choosePixelFormat(Call &c, GuestAddr attribs) {
    std::vector<NSOpenGLPixelFormatAttribute> out{NSOpenGLPFAAccelerated};
    for (uint32_t i = 0;; i++) {
        int32_t attribute = c.mem.read<int32_t>(attribs + i * 4);
        if (attribute == kNone) break;
        auto value = [&] { return NSOpenGLPixelFormatAttribute(c.mem.read<int32_t>(attribs + ++i * 4)); };
        switch (attribute) {
        case kDouble: out.push_back(NSOpenGLPFADoubleBuffer); break;
        case kPixelSizeAlias:
        case kColorSize: {
            NSOpenGLPixelFormatAttribute size = value();
            out.push_back(NSOpenGLPFAColorSize);
            out.push_back(size);
            break;
        }
        case kAlphaSize:
            out.push_back(NSOpenGLPFAAlphaSize);
            out.push_back(value());
            break;
        case kDepthSize:
            out.push_back(NSOpenGLPFADepthSize);
            out.push_back(value());
            break;
        case kStencilSize:
            out.push_back(NSOpenGLPFAStencilSize);
            out.push_back(value());
            break;
        case kSampleBuffers:
            out.push_back(NSOpenGLPFASampleBuffers);
            out.push_back(value());
            break;
        case kSamples:
            out.push_back(NSOpenGLPFASamples);
            out.push_back(value());
            break;
        // Attributes with a value that doesn't matter here (agl.h): AGL_LEVEL, AGL_AUX_BUFFERS, the colour and
        // accumulation sizes, AGL_RENDERER_ID, AGL_VIRTUAL_SCREEN, AGL_DISPLAY_MASK. Read as an attribute, AGL_LEVEL's 0
        // ended the list: Qt 4's QGLWidget lists it before AGL_DOUBLEBUFFER, which was lost, and its single-buffered
        // context never showed a frame (QtMutatris).
        case 3: case 7: case 8: case 9: case 10: case kAccumRed: case 15: case 16: case 17: case kRendererID: case 82: case 84: value(); break;
        default: break;
        }
    }
    if (b32::gl::keepsBackBuffer() && std::find(out.begin(), out.end(), NSOpenGLPixelFormatAttribute(NSOpenGLPFADoubleBuffer)) != out.end())
        out.insert(out.begin(), NSOpenGLPFABackingStore);
    out.push_back(0);
    NSOpenGLPixelFormat *format = [[NSOpenGLPixelFormat alloc] initWithAttributes:out.data()];
    return format ? hostHandle(format) : 0;
}
}  // namespace

// AGLPixelFormat aglChoosePixelFormat(const AGLDevice *devs, GLint ndev, const GLint *attribs)
B32_THUNK(_aglChoosePixelFormat) {
    c.args.ptr();
    c.args.i32();
    c.ret(choosePixelFormat(c, c.args.ptr()));
}
// AGLPixelFormat aglCreatePixelFormat(const GLint *attribs): 10.5's form, without devices (XLarn, 10 December 2026).
B32_THUNK(_aglCreatePixelFormat) { c.ret(choosePixelFormat(c, c.args.ptr())); }
B32_THUNK(_aglDestroyPixelFormat) {}
// AGLPixelFormat aglNextPixelFormat(pix): one format is chosen, so there is no next.
B32_THUNK(_aglNextPixelFormat) { c.ret(0); }
// GLboolean aglConfigure(GLenum pname, GLuint param): AGL's global options (the format cache, retained renderers)
// have no counterpart; accepted.
B32_THUNK(_aglConfigure) { c.ret(1); }
// GLboolean aglDescribePixelFormat(pix, GLint attrib, GLint *value): from the host format, AGL's attribute numbers
// being NSOpenGL's for most (double buffer 5, alpha 11, depth 12, stencil 13, sample buffers 55, samples 56,
// renderer 70, accelerated 73); RGBA is always so, and the pixel and buffer sizes are the colour size.
B32_THUNK(_aglDescribePixelFormat) {
    auto *format = (NSOpenGLPixelFormat *)hostPointer(c.args.u32());
    int32_t attribute = c.args.i32();
    GuestAddr out = c.args.ptr();
    GLint value = 0;
    if (format) {
        switch (attribute) {
        case 4: value = 1; break;  // AGL_RGBA
        case 2: case 50: [format getValues:&value forAttribute:NSOpenGLPFAColorSize forVirtualScreen:0]; break;
        case 8: case 9: case 10:  // red, green, blue: a third of the colour
            [format getValues:&value forAttribute:NSOpenGLPFAColorSize forVirtualScreen:0];
            value = value >= 24 ? 8 : value / 3;
            break;
        default: [format getValues:&value forAttribute:NSOpenGLPixelFormatAttribute(attribute) forVirtualScreen:0]; break;
        }
    }
    if (out) c.mem.write<int32_t>(out, value);
    c.ret(format ? 1u : 0u);
}
// CGDirectDisplayID QDGetCGDirectDisplayID(GDHandle): the main display, the only one Bridge32's GDevice stands for.
B32_THUNK(_QDGetCGDirectDisplayID) {
    c.args.ptr();
    c.ret(CGMainDisplayID());
}
// AGLContext aglCreateContext(pix, share)
B32_THUNK(_aglCreateContext) {
    auto *format = (NSOpenGLPixelFormat *)hostPointer(c.args.u32());
    NSOpenGLContext *share = contextOf(c.args.u32());
    NSOpenGLContext *context = [[NSOpenGLContext alloc] initWithFormat:format shareContext:share];
    c.ret(context ? aglContextRecord(c, context) : 0);
}
// const GLubyte *aglRecordString(AGLRecord, GLenum name): what the record's
// +0x1d8 slot answers, on the record's own context.
B32_THUNK(_aglRecordString) {
    GuestAddr record = c.args.ptr();
    uint32_t name = c.args.u32();
    if (NSOpenGLContext *context = aglContexts[record]) [context makeCurrentContext];
    const GLubyte *string = glGetString(name);
    c.ret(string ? c.rt.internString((const char *)string) : 0);
}
static void forgetSurface(uint32_t handle);
static void dropOffScreen(NSOpenGLContext *context);
B32_THUNK(_aglDestroyContext) {
    uint32_t handle = c.args.u32();
    forgetSurface(handle);
    dropOffScreen(contextOf(handle));
    if (auto it = aglContexts.find(handle); it != aglContexts.end()) {
        [it->second clearDrawable];
        [it->second release];
        aglContexts.erase(it);
    } else if (NSOpenGLContext *context = contextOf(handle)) {
        [context clearDrawable];
        [context release];
        forgetHostHandle(context);
    }
    if (currentHandle == handle) currentHandle = 0;
    c.ret(1);
}
B32_THUNK(_aglSetCurrentContext) {
    uint32_t handle = c.args.u32();
    currentHandle = handle;
    if (NSOpenGLContext *context = contextOf(handle)) {
        [context makeCurrentContext];
        // Pixel store state is the context's own, so each is told once which byte order its pixels are in.
        static std::unordered_set<uint32_t> prepared;
        if (prepared.insert(handle).second) b32::gl::swapGuestPixels();
    } else {
        [NSOpenGLContext clearCurrentContext];
    }
    c.ret(1);
}
B32_THUNK(_aglGetCurrentContext) { c.ret(currentHandle); }
// GLboolean aglSetDrawable(ctx, AGLDrawable port)
// The port each context draws in, for aglGetDrawable: a game that detaches its context for a moment puts back
// what that answered.
std::unordered_map<uint32_t, GuestAddr> drawables;
// AGL_BUFFER_RECT: a part of the window's content the context draws in, { left, bottom, width, height } from the
// content's bottom left corner (Technical Q&A 1222), on when set and enabled. On a Mac the surface lay over the window's
// content; here it is a view of its own over the content view's others, and the context draws in the whole content
// view only without one. Qt 4's QGLWidget draws so in a window full of Qt's own views, which covered it (QtMutatris).
struct BufferRect {
    GLint rect[4] = {0, 0, 0, 0};
    bool set = false, enabled = false;
    NSView *view = nil;  // the view made for it
};
std::unordered_map<uint32_t, BufferRect> bufferRects;
// AGL_BUFFER_NAME (231): contexts with one name in one window have one surface. wxWidgets' canvas has a context that only holds the rectangle, and draws with others
// of its name (Aria Maestosa, whose picture was at the wrong place and black without it). The context whose rectangle another draws in, or the context itself.
std::unordered_map<uint32_t, int32_t> bufferNames;
uint32_t surfaceOf(uint32_t handle) {
    auto name = bufferNames.find(handle);
    if (name == bufferNames.end() || !name->second || bufferRects[handle].set) return handle;
    for (auto &[other, its] : bufferNames)
        if (other != handle && its == name->second && bufferRects[other].set && drawables.count(other) && drawables.count(handle) && drawables[other] == drawables[handle]) return other;
    return handle;
}
// The context's view from its drawable and buffer rectangle.
// A context's drawable followed its window: AGL on a Mac kept the surface the size of the window's content (Bitworld
// draws through aglSetWindowRef, then makes its window 800x600 with -setContentSize: and never calls aglUpdateContext;
// on 10.13 its picture filled the bigger window). An NSOpenGLContext keeps its surface until -update, so the view it
// draws into tells it when its frame changes.
std::unordered_map<uint32_t, id> frameObservers;
void followFrame(uint32_t handle, NSOpenGLContext *context, NSView *view) {
    if (id old = frameObservers[handle]) {
        [NSNotificationCenter.defaultCenter removeObserver:old];
        [old release];
        frameObservers.erase(handle);
    }
    if (!view) return;
    view.postsFrameChangedNotifications = YES;
    id token = [NSNotificationCenter.defaultCenter addObserverForName:NSViewFrameDidChangeNotification object:view queue:nil
                                                           usingBlock:^(NSNotification *) { [context update]; }];
    frameObservers[handle] = [token retain];
}
void placeContext(uint32_t handle) {
    NSOpenGLContext *context = contextOf(handle);
    auto port = drawables.find(handle);
    if (!context || port == drawables.end()) return;
    NSView *content = b32::appkit::carbonViewForPort(port->second);
    if (!content) return;
    const uint32_t surface = surfaceOf(handle);
    BufferRect &b = bufferRects[surface];
    // A context that others draw in the rectangle of only moves it: attached again, it would take the surface from them.
    bool holdsOnly = false;
    for (auto &[other, port] : drawables) holdsOnly = holdsOnly || (other != handle && surfaceOf(other) == handle);
    bool own = b.set && b.enabled && b.rect[2] > 0 && b.rect[3] > 0;
    NSRect r = NSMakeRect(b.rect[0], b.rect[1], b.rect[2], b.rect[3]);
    __block NSView *target = content;
    NSView *existing = b.view;
    b32::appkit::onMainThread(^{
        if (own) {
            NSView *view = existing ?: b32::appkit::carbonPane(NSZeroRect);
            CGFloat height = content.bounds.size.height;
            CGFloat y = content.isFlipped ? height - r.origin.y - r.size.height : r.origin.y;
            view.frame = NSMakeRect(r.origin.x, y, r.size.width, r.size.height);
            if (view.superview != content || content.subviews.lastObject != view) {
                [view removeFromSuperview];
                [content addSubview:view];  // over the content's other views
            }
            target = view;
        } else if (existing) {
            [existing removeFromSuperview];
        }
        if (holdsOnly) return;
        if (context.view != target) {
            b32::appkit::markOpenGLView(context.view, false);
            context.view = target;
            followFrame(handle, context, target);
        }
        [context update];
    });
    b.view = own ? target : nil;
    b32::appkit::markOpenGLView(target, true);
    if (holdsOnly)
        for (auto &[other, port] : std::unordered_map<uint32_t, GuestAddr>(drawables))
            if (other != handle && surfaceOf(other) == handle) placeContext(other);
}
static void forgetSurface(uint32_t handle) { bufferNames.erase(handle); }
B32_THUNK(_aglSetDrawable) {
    uint32_t handle = c.args.u32();
    NSOpenGLContext *context = contextOf(handle);
    GuestAddr port = c.args.ptr();
    static const bool trace = getenv("B32_TRACE_AGL") != nullptr;
    if (trace) {
        NSView *view = port ? b32::appkit::carbonViewForPort(port) : nil;
        log("aglSetDrawable(%u, 0x%x): context %p view %p, port's view %p window %p (visible %d, number %ld), on the main "
            "thread %d", handle, port, context, context.view, view, view.window, int(view.window.visible),
            long(view.window.windowNumber), int(NSThread.isMainThread));
    }
    if (!port) {
        b32::appkit::markOpenGLView(context.view, false);
        b32::appkit::onMainThread(^{ followFrame(handle, context, nil); });
        [context clearDrawable];
        drawables.erase(handle);
        if (NSView *view = bufferRects[handle].view) b32::appkit::onMainThread(^{ [view removeFromSuperview]; });
        bufferRects[handle].view = nil;
    } else if (NSView *content = b32::appkit::carbonViewForPort(port)) {
        drawables[handle] = port;
        placeContext(handle);
        // The first drawable sets the context's viewport and scissor to its size, as OpenGL has it for a context
        // first attached to a window. A context made current before it had one (ClanLib's, Paddle Wars) had kept
        // the 16384 x 16384 a context without a drawable starts with, and its picture fell outside the window.
        static std::unordered_set<uint32_t> attached;
        if (attached.insert(handle).second) {
            __block NSSize size = NSZeroSize;
            NSView *target = bufferRects[surfaceOf(handle)].view ?: content;
            b32::appkit::onMainThread(^{ size = target.bounds.size; });
            if (size.width > 0 && size.height > 0) {
                NSOpenGLContext *previous = [NSOpenGLContext currentContext];
                [context makeCurrentContext];
                glViewport(0, 0, GLsizei(size.width), GLsizei(size.height));
                glScissor(0, 0, GLsizei(size.width), GLsizei(size.height));
                if (previous != context) {
                    if (previous) [previous makeCurrentContext];
                    else [NSOpenGLContext clearCurrentContext];
                }
            }
        }
    }
    c.ret(1);
}
// GLboolean aglSetWindowRef(ctx, WindowRef): as aglSetDrawable with the window's port, which a window is here.
B32_THUNK(_aglSetWindowRef) { thunk__aglSetDrawable(c); }
// AGLDrawable aglGetDrawable(AGLContext): the port it was given, or 0.
B32_THUNK(_aglGetDrawable) {
    auto it = drawables.find(c.args.u32());
    c.ret(it == drawables.end() ? 0 : it->second);
}
// GLboolean aglSetFullScreen(ctx, width, height, freq, device): the picture is
// scaled to the display rather than changing the display's mode. A size of 0 is
// the mode the display is in, which comes back as the size the game asked it for.
B32_THUNK(_aglSetFullScreen) {
    NSOpenGLContext *context = contextOf(c.args.u32());
    GLint size[2] = {c.args.i32(), c.args.i32()};
    log("aglSetFullScreen %d x %d", size[0], size[1]);
    // A later context on the full-screen view, after the one before was taken off it and destroyed (Pangea Arcade
    // makes a new context for each screen): the view took it without showing its frames, and the window kept the
    // last screen's picture while the game went on. Taken off and set again, it shows them. (The game's handle for
    // the new context can be the old one's, so whether this context drew there already is asked of the context.)
    static NSView *fullScreenView = nil;
    NSView *before = context.view;
    NSView *view = b32::appkit::carbonFullScreenView(size[0], size[1]);
    context.view = view;
    if (view && view == fullScreenView && before != view)
        b32::appkit::onMainThread(^{
            context.view = nil;
            context.view = view;
        });
    fullScreenView = view;
    if (size[0] > 0 && size[1] > 0) b32::gl::retinaSetBackingSize(context.CGLContextObj, size);
    if (size[0] > 0 && size[1] > 0) CGLSetParameter(context.CGLContextObj, kCGLCPSurfaceBackingSize, size);
    if (size[0] > 0 && size[1] > 0) CGLEnable(context.CGLContextObj, kCGLCESurfaceBackingSize);
    [context update];
    // A context's first viewport is its drawable, which was the view at its own size until just now; a
    // game that never sets one counts on it being the screen it asked for.
    if (size[0] > 0 && size[1] > 0) {
        NSOpenGLContext *previous = [NSOpenGLContext currentContext];
        [context makeCurrentContext];
        glViewport(0, 0, size[0], size[1]);
        glScissor(0, 0, size[0], size[1]);
        if (previous != context) {
            if (previous) [previous makeCurrentContext];
            else [NSOpenGLContext clearCurrentContext];
        }
    }
    c.ret(1);
}
B32_THUNK(_aglUpdateContext) {
    [contextOf(c.args.u32()) update];
    c.ret(1);
}
B32_THUNK(_aglSwapBuffers) {
    uint32_t swapHandle = c.args.u32();
    b32::gl::snapshotPresented();
    b32::appkit::copyOffScreen();
    [contextOf(swapHandle) flushBuffer];
    b32::gl::retinaAfterPresent();
    b32::appkit::pumpForPresent();
}
// GLboolean aglEnable(ctx, pname) and aglDisable: the AGL_BUFFER_RECT and AGL_SWAP_RECT switches, which a
// context in its own view has no use for; aglIsEnabled says off.
B32_THUNK(_aglEnable) {
    uint32_t handle = c.args.u32();
    if (c.args.i32() == kBufferRect) {
        bufferRects[handle].enabled = true;
        placeContext(handle);
    }
    c.ret(1);
}
B32_THUNK(_aglDisable) {
    uint32_t handle = c.args.u32();
    if (c.args.i32() == kBufferRect) {
        bufferRects[handle].enabled = false;
        placeContext(handle);
    }
    c.ret(1);
}
B32_THUNK(_aglIsEnabled) {
    uint32_t handle = c.args.u32();
    int32_t name = c.args.i32();
    auto it = bufferRects.find(handle);
    c.ret(name == kBufferRect && it != bufferRects.end() && it->second.enabled ? 1 : 0);
}
// const GLubyte *aglErrorString(GLenum)
B32_THUNK(_aglErrorString) { c.ret(c.rt.internString(c.args.u32() ? "AGL error" : "no error")); }
// GLboolean aglGetCGLContext(AGLContext, void **): the host context behind it, as the CGL calls take it.
B32_THUNK(_aglGetCGLContext) {
    NSOpenGLContext *context = contextOf(c.args.u32());
    GuestAddr out = c.args.ptr();
    if (out) c.mem.write<uint32_t>(out, context ? hostHandle([context CGLContextObj]) : 0);
    c.ret(context ? 1 : 0);
}
// GLboolean aglSetInteger(ctx, pname, const GLint *params)
B32_THUNK(_aglSetInteger) {
    uint32_t handle = c.args.u32();
    NSOpenGLContext *context = contextOf(handle);
    int32_t name = c.args.i32();
    GuestAddr params = c.args.ptr();
    if (getenv("B32_TRACE_AGL")) log("aglSetInteger(%u, %d, %d)", handle, name, params ? c.mem.read<int32_t>(params) : 0);
    if (name == kSwapInterval && params) {
        GLint interval = c.mem.read<int32_t>(params);
        [context setValues:&interval forParameter:NSOpenGLContextParameterSwapInterval];
    }
    if (name == 231 && params) {
        bufferNames[handle] = c.mem.read<int32_t>(params);
        placeContext(handle);
    }
    if (name == kBufferRect && params) {
        BufferRect &b = bufferRects[handle];
        for (int i = 0; i < 4; i++) b.rect[i] = c.mem.read<int32_t>(params + uint32_t(i) * 4);
        b.set = true;
        if (getenv("B32_TRACE_AGL")) log("  its buffer rectangle: %d,%d %dx%d", b.rect[0], b.rect[1], b.rect[2], b.rect[3]);
        placeContext(handle);
    }
    (void)kSwapRect;
    c.ret(1);
}
// GLboolean aglGetInteger(AGLContext, GLenum pname, GLint *params): only the swap interval is answered.
B32_THUNK(_aglGetInteger) {
    NSOpenGLContext *context = contextOf(c.args.u32());
    int32_t name = c.args.i32();
    GuestAddr params = c.args.ptr();
    if (name == kSwapInterval && params) {
        GLint interval = 0;
        if (context) [context getValues:&interval forParameter:NSOpenGLContextParameterSwapInterval];
        c.mem.write<int32_t>(params, interval);
        c.ret(1);
        return;
    }
    c.ret(0);
}
B32_THUNK(_aglGetError) { c.ret(0); }
// AGL's pixel buffers, off-screen surfaces a context draws into, are refused by today's CGL (CGLCreatePBuffer answers
// kCGLBadDrawable on Apple silicon), so each is a framebuffer object of its size. GLboolean aglCreatePBuffer(GLint
// width, GLint height, GLenum target, GLenum internalFormat, long max_level, AGLPbuffer *) records the size under a
// handle; GLboolean aglSetPBuffer(AGLContext, AGLPbuffer, GLint face, GLint level, GLint screen) gives the context a
// framebuffer of that size (an RGBA8 color and a depth and stencil renderbuffer), bound in that context from then on,
// as the pixel buffer was its drawable; GLboolean aglDestroyPBuffer(AGLPbuffer) deletes it. ClanLib 0.8's
// CL_Canvas_OpenGL draws a canvas so and copies it into a texture of the shared context with glCopyTexSubImage2D
// (Paddle Wars, MindWall), and refused to start without one.
namespace {
struct PixelBuffer {
    GLint width = 0, height = 0;
    NSOpenGLContext *context = nil;  // the context its framebuffer was made in
    GLuint framebuffer = 0, color = 0, depth = 0;
};
std::unordered_map<uint32_t, PixelBuffer> pixelBuffers;
void deleteFramebuffer(PixelBuffer &buffer) {
    if (!buffer.context || !buffer.framebuffer) return;
    NSOpenGLContext *previous = [NSOpenGLContext currentContext];
    [buffer.context makeCurrentContext];
    glDeleteFramebuffersEXT(1, &buffer.framebuffer);
    glDeleteRenderbuffersEXT(1, &buffer.color);
    glDeleteRenderbuffersEXT(1, &buffer.depth);
    if (previous) [previous makeCurrentContext];
    else [NSOpenGLContext clearCurrentContext];
    [buffer.context release];
    buffer.context = nil;
    buffer.framebuffer = buffer.color = buffer.depth = 0;
}
void makeFramebuffer(PixelBuffer &buffer, NSOpenGLContext *context, const char *caller) {
    buffer.context = [context retain];
    glGenFramebuffersEXT(1, &buffer.framebuffer);
    glGenRenderbuffersEXT(1, &buffer.color);
    glGenRenderbuffersEXT(1, &buffer.depth);
    glBindRenderbufferEXT(GL_RENDERBUFFER_EXT, buffer.color);
    glRenderbufferStorageEXT(GL_RENDERBUFFER_EXT, GL_RGBA8, buffer.width, buffer.height);
    glBindRenderbufferEXT(GL_RENDERBUFFER_EXT, buffer.depth);
    glRenderbufferStorageEXT(GL_RENDERBUFFER_EXT, GL_DEPTH24_STENCIL8_EXT, buffer.width, buffer.height);
    glBindRenderbufferEXT(GL_RENDERBUFFER_EXT, 0);
    glBindFramebufferEXT(GL_FRAMEBUFFER_EXT, buffer.framebuffer);
    glFramebufferRenderbufferEXT(GL_FRAMEBUFFER_EXT, GL_COLOR_ATTACHMENT0_EXT, GL_RENDERBUFFER_EXT, buffer.color);
    glFramebufferRenderbufferEXT(GL_FRAMEBUFFER_EXT, GL_DEPTH_ATTACHMENT_EXT, GL_RENDERBUFFER_EXT, buffer.depth);
    glFramebufferRenderbufferEXT(GL_FRAMEBUFFER_EXT, GL_STENCIL_ATTACHMENT_EXT, GL_RENDERBUFFER_EXT, buffer.depth);
    GLenum status = glCheckFramebufferStatusEXT(GL_FRAMEBUFFER_EXT);
    log("%s: %dx%d framebuffer %u, status 0x%x", caller, buffer.width, buffer.height, buffer.framebuffer, status);
}
}  // namespace
B32_THUNK(_aglCreatePBuffer) {
    GLint width = c.args.i32(), height = c.args.i32();
    for (int i = 0; i < 3; i++) c.args.u32();
    GuestAddr out = c.args.ptr();
    if (!out || width <= 0 || height <= 0) return c.ret(0);
    uint32_t handle = c.heap.calloc(1, 16);
    pixelBuffers[handle] = PixelBuffer{width, height};
    c.mem.write<uint32_t>(out, handle);
    c.ret(1);
}
B32_THUNK(_aglSetPBuffer) {
    NSOpenGLContext *context = contextOf(c.args.u32());
    uint32_t handle = c.args.u32();
    auto it = pixelBuffers.find(handle);
    if (!context || it == pixelBuffers.end()) return c.ret(0);
    PixelBuffer &buffer = it->second;
    if (buffer.context != context) deleteFramebuffer(buffer);
    NSOpenGLContext *previous = [NSOpenGLContext currentContext];
    [context makeCurrentContext];
    if (!buffer.framebuffer) {
        makeFramebuffer(buffer, context, "aglSetPBuffer");
    }
    glBindFramebufferEXT(GL_FRAMEBUFFER_EXT, buffer.framebuffer);
    glViewport(0, 0, buffer.width, buffer.height);
    if (previous) [previous makeCurrentContext];
    else [NSOpenGLContext clearCurrentContext];
    c.ret(1);
}
// GLboolean aglSetOffScreen(ctx, width, height, rowbytes, baseaddr): the context draws into the program's memory. It draws into a framebuffer of that size
// here, which is copied there at each glFlush, glFinish and aglSwapBuffers, the picture's top row first (32-bit pixels, or 16-bit ones when the rows are too
// short for those). pMix's Max/MSP patches draw their controls so.
namespace {
struct OffScreen {
    PixelBuffer buffer;
    GuestAddr base = 0;
    uint32_t rowBytes = 0;
};
std::mutex offScreensLock;
std::unordered_map<CGLContextObj, OffScreen> offScreens;
}  // namespace
static void dropOffScreen(NSOpenGLContext *context) {
    if (!context) return;
    std::lock_guard guard(offScreensLock);
    auto it = offScreens.find(context.CGLContextObj);
    if (it == offScreens.end()) return;
    deleteFramebuffer(it->second.buffer);
    offScreens.erase(it);
}
void b32::appkit::copyOffScreen() {
    std::lock_guard guard(offScreensLock);
    if (offScreens.empty()) return;
    auto it = offScreens.find(CGLGetCurrentContext());
    if (it == offScreens.end()) return;
    const OffScreen &off = it->second;
    const GLint width = off.buffer.width, height = off.buffer.height;
    const bool deep = off.rowBytes >= uint32_t(width) * 4;
    const uint32_t row = uint32_t(width) * (deep ? 4 : 2);
    std::vector<uint8_t> pixels(size_t(row) * size_t(height));
    GLint readFrom = 0, alignment = 4, rowLength = 0, packBuffer = 0;
    glGetIntegerv(GL_READ_FRAMEBUFFER_BINDING_EXT, &readFrom);
    glGetIntegerv(GL_PIXEL_PACK_BUFFER_BINDING, &packBuffer);
    glGetIntegerv(GL_PACK_ALIGNMENT, &alignment), glGetIntegerv(GL_PACK_ROW_LENGTH, &rowLength);
    glBindFramebufferEXT(GL_READ_FRAMEBUFFER_EXT, off.buffer.framebuffer);
    if (packBuffer) glBindBuffer(GL_PIXEL_PACK_BUFFER, 0);
    glPixelStorei(GL_PACK_ALIGNMENT, 1), glPixelStorei(GL_PACK_ROW_LENGTH, 0);
#if defined(B32_GUEST_BIG_ENDIAN)
    if (deep) glReadPixels(0, 0, width, height, GL_BGRA, GL_UNSIGNED_INT_8_8_8_8, pixels.data());
    else glReadPixels(0, 0, width, height, GL_BGRA, GL_UNSIGNED_SHORT_1_5_5_5_REV, pixels.data());
#else
    glReadPixels(0, 0, width, height, GL_BGRA, deep ? GL_UNSIGNED_INT_8_8_8_8_REV : GL_UNSIGNED_SHORT_1_5_5_5_REV, pixels.data());
#endif
    glPixelStorei(GL_PACK_ALIGNMENT, alignment), glPixelStorei(GL_PACK_ROW_LENGTH, rowLength);
    if (packBuffer) glBindBuffer(GL_PIXEL_PACK_BUFFER, GLuint(packBuffer));
    glBindFramebufferEXT(GL_READ_FRAMEBUFFER_EXT, GLuint(readFrom));
    GuestMemory &mem = b32::objc::Bridge::shared()->runtime().mem();
    for (GLint y = 0; y < height; y++) {
        const GuestAddr to = off.base + uint32_t(y) * off.rowBytes;
        if (!mem.isMapped(to) || !mem.isMapped(to + row - 1)) break;
        std::memcpy(mem.ptr<uint8_t>(to), &pixels[size_t(height - 1 - y) * row], row);
    }
}
B32_THUNK(_aglSetOffScreen) {
    NSOpenGLContext *context = contextOf(c.args.u32());
    const GLint width = c.args.i32(), height = c.args.i32();
    const uint32_t rowBytes = c.args.u32();
    const GuestAddr base = c.args.ptr();
    if (!context || width <= 0 || height <= 0 || rowBytes < uint32_t(width) * 2 || !base) return c.ret(0);
    dropOffScreen(context);
    NSOpenGLContext *previous = [NSOpenGLContext currentContext];
    [context makeCurrentContext];
    OffScreen off;
    off.buffer.width = width, off.buffer.height = height, off.base = base, off.rowBytes = rowBytes;
    makeFramebuffer(off.buffer, context, "aglSetOffScreen");
    glBindFramebufferEXT(GL_FRAMEBUFFER_EXT, off.buffer.framebuffer);
    glViewport(0, 0, width, height);
    glScissor(0, 0, width, height);
    {
        std::lock_guard guard(offScreensLock);
        offScreens[context.CGLContextObj] = off;
    }
    if (previous) [previous makeCurrentContext];
    else [NSOpenGLContext clearCurrentContext];
    c.ret(1);
}
B32_THUNK(_aglDestroyPBuffer) {
    uint32_t handle = c.args.u32();
    auto it = pixelBuffers.find(handle);
    if (it == pixelBuffers.end()) return c.ret(0);
    deleteFramebuffer(it->second);
    pixelBuffers.erase(it);
    c.heap.free(handle);
    c.ret(1);
}
B32_THUNK(_aglGetVersion) {
    GuestAddr major = c.args.ptr(), minor = c.args.ptr();
    if (major) c.mem.write<int32_t>(major, 2);
    if (minor) c.mem.write<int32_t>(minor, 2);
}
B32_THUNK(_aglGetVirtualScreen) { c.ret(0); }

// --- CGL's own context creation, which uses the same host objects --------------------------

// CGLError CGLChoosePixelFormat(const CGLPixelFormatAttribute *, CGLPixelFormatObj *out, GLint *count)
B32_THUNK(_CGLChoosePixelFormat) {
    GuestAddr attribs = c.args.ptr(), out = c.args.ptr(), count = c.args.ptr();
    CGLPixelFormatObj format = nullptr;
    GLint n = 0;
    CGLError error = CGLChoosePixelFormat(hostAttributes(c, attribs).data(), &format, &n);
    c.mem.write<uint32_t>(out, format ? hostHandle(format) : 0);
    if (count) c.mem.write<int32_t>(count, n);
    c.ret(uint32_t(error));
}
// CGLPixelFormatObj CGLRetainPixelFormat(CGLPixelFormatObj) and void CGLReleasePixelFormat(CGLPixelFormatObj) (10.5):
// on the host's pixel format behind the handle; retain answers the handle it was given (Snowball).
B32_THUNK(_CGLRetainPixelFormat) {
    uint32_t handle = c.args.u32();
    if (handle) CGLRetainPixelFormat((CGLPixelFormatObj)hostPointer(handle));
    c.ret(handle);
}
B32_THUNK(_CGLReleasePixelFormat) {
    if (uint32_t handle = c.args.u32()) CGLReleasePixelFormat((CGLPixelFormatObj)hostPointer(handle));
}
B32_THUNK(_CGLDestroyPixelFormat) {
    uint32_t handle = c.args.u32();
    if (handle) CGLDestroyPixelFormat((CGLPixelFormatObj)hostPointer(handle));
    c.ret(0);
}
B32_THUNK(_CGLDescribePixelFormat) {
    auto format = (CGLPixelFormatObj)hostPointer(c.args.u32());
    GLint number = c.args.i32();
    auto attribute = CGLPixelFormatAttribute(c.args.u32());
    GuestAddr out = c.args.ptr();
    GLint value = 0;
    CGLError error = CGLDescribePixelFormat(format, number, attribute, &value);
    c.mem.write<int32_t>(out, value);
    c.ret(uint32_t(error));
}
// CGLError CGLCreateContext(pix, share, CGLContextObj *out)
B32_THUNK(_CGLCreateContext) {
    auto format = (CGLPixelFormatObj)hostPointer(c.args.u32());
    uint32_t share = c.args.u32();
    GuestAddr out = c.args.ptr();
    CGLContextObj context = nullptr;
    CGLError error = CGLCreateContext(format, share ? b32::appkit::cglFromGuest(share) : nullptr, &context);
    GuestAddr record = 0;
    if (context) {
        NSOpenGLContext *wrapper = [[NSOpenGLContext alloc] initWithCGLContextObj:context];
        cglWrappers()[[NSValue valueWithPointer:context]] = wrapper;  // CGLSetFullScreen's, if it comes
        record = aglContextRecord(c, wrapper);
        cglRecords[record] = context;
        recordOfCGL[context] = record;
    }
    c.mem.write<uint32_t>(out, record);
    c.ret(uint32_t(error));
}
namespace { void forgetScreenReader(CGLContextObj cgl); }
B32_THUNK(_CGLDestroyContext) {
    uint32_t handle = c.args.u32();
    CGLContextObj context = b32::appkit::cglFromGuest(handle);
    if (auto it = cglRecords.find(handle); it != cglRecords.end()) {
        cglRecords.erase(it);
        recordOfCGL.erase(context);
        aglContexts.erase(handle);
        [cglWrappers() removeObjectForKey:[NSValue valueWithPointer:context]];
        c.heap.free(handle);
    }
    if (context) forgetScreenReader(context), CGLDestroyContext(context);
    c.ret(0);
}
// The rest of CGL's context calls a Wine port makes (TransGaming's Cider: GTA Vice City), on the host's context
// through its handle. A parameter's values are as many as it has: four for the swap rectangle, two for the surface
// backing size, one for the others.
namespace {
CGLContextObj cglContext(Call &c) { return b32::appkit::cglFromGuest(c.args.u32()); }
int cglParameterCount(CGLContextParameter p) {
    if (p == kCGLCPSwapRectangle) return 4;
    if (p == kCGLCPSurfaceBackingSize) return 2;
    return 1;
}
}  // namespace
// A context an NSOpenGLContext made gets a record too, the first time the guest asks for it here: a program that
// draws through CGLMacro.h reads cgl_ctx->rend and cgl_ctx->disp from what this returns (Outnumbered's draw_game,
// whose NSOpenGLContext's context had been a bare handle, read at address 6).
uint32_t b32::appkit::guestCGLRecord(Call &c, NSOpenGLContext *context) {
    CGLContextObj cgl = context.CGLContextObj;
    if (!cgl) return 0;
    if (!recordOfCGL.count(cgl)) {
        GuestAddr record = aglContextRecord(c, context);
        cglRecords[record] = cgl;
        recordOfCGL[cgl] = record;
    }
    return recordOfCGL[cgl];
}
// void CGLGetVersion(GLint *major, GLint *minor)
B32_THUNK(_CGLGetVersion) {
    GuestAddr majorOut = c.args.ptr(), minorOut = c.args.ptr();
    GLint major = 0, minor = 0;
    CGLGetVersion(&major, &minor);
    if (majorOut) c.mem.write<int32_t>(majorOut, major);
    if (minorOut) c.mem.write<int32_t>(minorOut, minor);
}
B32_THUNK(_CGLGetCurrentContext) {
    CGLContextObj current = CGLGetCurrentContext();
    if (current && !recordOfCGL.count(current)) {
        NSOpenGLContext *context = NSOpenGLContext.currentContext;
        if (context && context.CGLContextObj == current) b32::appkit::guestCGLRecord(c, context);
    }
    c.ret(b32::appkit::guestCGLHandle(current));
}
B32_THUNK(_CGLSetCurrentContext) {
    uint32_t handle = c.args.u32();
    c.ret(uint32_t(CGLSetCurrentContext(handle ? b32::appkit::cglFromGuest(handle) : nullptr)));
}
namespace {
thread_local int lockedContexts = 0;
}
int b32::appkit::contextsLockedHere() { return lockedContexts; }
B32_THUNK(_CGLLockContext) {
    CGLError result = CGLLockContext(cglContext(c));
    if (result == kCGLNoError) lockedContexts++;
    c.ret(uint32_t(result));
}
B32_THUNK(_CGLUnlockContext) {
    CGLError result = CGLUnlockContext(cglContext(c));
    if (result == kCGLNoError && lockedContexts > 0) lockedContexts--;
    c.ret(uint32_t(result));
}
// CGLContextObj CGLRetainContext(CGLContextObj), void CGLReleaseContext(CGLContextObj), CGLError
// CGLUpdateContext(CGLContextObj), CGLClearDrawable(CGLContextObj): on the context behind a record as behind a handle
// (Boxer retains the record its NSOpenGLContext's CGLContextObj gave). Retain answers what it was given.
B32_THUNK(_CGLRetainContext) {
    uint32_t handle = c.args.u32();
    if (CGLContextObj context = b32::appkit::cglFromGuest(handle)) CGLRetainContext(context);
    c.ret(handle);
}
B32_THUNK(_CGLReleaseContext) {
    if (CGLContextObj context = cglContext(c)) CGLReleaseContext(context);
}
B32_THUNK(_CGLUpdateContext) { c.ret(uint32_t(CGLUpdateContext(cglContext(c)))); }
B32_THUNK(_CGLClearDrawable) { c.ret(uint32_t(CGLClearDrawable(cglContext(c)))); }
// CGLError CGLGetVirtualScreen(CGLContextObj, GLint *screen)
B32_THUNK(_CGLGetVirtualScreen) {
    CGLContextObj context = cglContext(c);
    GuestAddr out = c.args.ptr();
    GLint screen = 0;
    CGLError error = CGLGetVirtualScreen(context, &screen);
    if (out) c.mem.write<int32_t>(out, screen);
    c.ret(uint32_t(error));
}
B32_THUNK(_CGLSetVirtualScreen) {
    CGLContextObj context = cglContext(c);
    c.ret(uint32_t(CGLSetVirtualScreen(context, c.args.i32())));
}
// CGLPixelFormatObj CGLGetPixelFormat(CGLContextObj)
B32_THUNK(_CGLGetPixelFormat) { c.ret(hostHandle(CGLGetPixelFormat(cglContext(c)))); }
// CGLError CGLEnable(ctx, CGLContextEnable), CGLDisable, CGLIsEnabled(ctx, pname, GLint *enable)
B32_THUNK(_CGLEnable) {
    CGLContextObj context = cglContext(c);
    c.ret(uint32_t(CGLEnable(context, CGLContextEnable(c.args.u32()))));
}
B32_THUNK(_CGLDisable) {
    CGLContextObj context = cglContext(c);
    c.ret(uint32_t(CGLDisable(context, CGLContextEnable(c.args.u32()))));
}
B32_THUNK(_CGLIsEnabled) {
    CGLContextObj context = cglContext(c);
    auto pname = CGLContextEnable(c.args.u32());
    GuestAddr out = c.args.ptr();
    GLint enabled = 0;
    CGLError error = CGLIsEnabled(context, pname, &enabled);
    if (out) c.mem.write<int32_t>(out, enabled);
    c.ret(uint32_t(error));
}
// CGLError CGLSetParameter(ctx, CGLContextParameter, const GLint *params), CGLGetParameter(ctx, pname, GLint *params)
B32_THUNK(_CGLSetParameter) {
    CGLContextObj context = cglContext(c);
    auto pname = CGLContextParameter(c.args.u32());
    GuestAddr in = c.args.ptr();
    GLint values[4] = {};
    for (int i = 0; i < cglParameterCount(pname) && in; i++) values[i] = c.mem.read<int32_t>(in + i * 4);
    if (pname == kCGLCPSurfaceBackingSize) b32::gl::retinaSetBackingSize(context, values);
    c.ret(uint32_t(CGLSetParameter(context, pname, values)));
}
B32_THUNK(_CGLGetParameter) {
    CGLContextObj context = cglContext(c);
    auto pname = CGLContextParameter(c.args.u32());
    GuestAddr out = c.args.ptr();
    GLint values[4] = {};
    CGLError error = CGLGetParameter(context, pname, values);
    if (pname == kCGLCPSurfaceBackingSize) b32::gl::retinaGetBackingSize(context, values);
    for (int i = 0; i < cglParameterCount(pname) && out; i++) c.mem.write<int32_t>(out + i * 4, values[i]);
    c.ret(uint32_t(error));
}
// CGLError CGLSetFullScreen(CGLContextObj) and CGLSetFullScreenOnDisplay(ctx, displayMask): a context
// can no longer take over a display, so the context draws into the full-screen view instead, as an
// AGL one does (aglSetFullScreen), at the size of the mode the game switched to.
//
// Made while no display is captured, the context reads the screen instead: Apple's OpenGLScreenCapture sample (and
// Picture Puzzle's plug-in, cutting its picture into pieces) makes a full-screen context, sets the front buffer to read
// and calls glReadPixels, which gave what the screen showed. Such a context gets no view until it first flushes, so
// no black full-screen window covers the guest's, and until then glReadPixels from its front buffer gives the guest's
// screen picture (the screen's pixel map, where the guest's windows are drawn).
namespace {
std::mutex screenReadersLock;
std::set<CGLContextObj> screenReaders;
void showFullScreen(CGLContextObj cgl) {
    // An NSOpenGLContext over the same CGL context, kept as long as the guest runs, to hold the view.
    NSMutableDictionary<NSValue *, NSOpenGLContext *> *wrappers = cglWrappers();
    NSValue *key = [NSValue valueWithPointer:cgl];
    NSOpenGLContext *context = wrappers[key];
    if (!context) wrappers[key] = context = [[NSOpenGLContext alloc] initWithCGLContextObj:cgl];
    int width = 0, height = 0;
    context.view = b32::appkit::carbonFullScreenView(width, height);
    GLint size[2] = {width, height};
    if (width > 0 && height > 0) {
        b32::gl::retinaSetBackingSize(cgl, size);
        CGLSetParameter(cgl, kCGLCPSurfaceBackingSize, size);
        CGLEnable(cgl, kCGLCESurfaceBackingSize);
    }
    [context update];
    log("CGLSetFullScreen %d x %d", width, height);
}
void setCGLFullScreen(Call &c) {
    CGLContextObj cgl = b32::appkit::cglFromGuest(c.args.u32());
    if (!cgl) return c.ret(uint32_t(kCGLBadContext));
    if (!b32::appkit::displaysCaptured()) {
        std::lock_guard guard(screenReadersLock);
        screenReaders.insert(cgl);
        return c.ret(uint32_t(kCGLNoError));
    }
    showFullScreen(cgl);
    c.ret(uint32_t(kCGLNoError));
}
bool isScreenReader(CGLContextObj cgl) {
    std::lock_guard guard(screenReadersLock);
    return screenReaders.count(cgl) != 0;
}
void forgetScreenReader(CGLContextObj cgl) {
    std::lock_guard guard(screenReadersLock);
    screenReaders.erase(cgl);
}
}  // namespace
void b32::appkit::showPendingFullScreen(CGLContextObj cgl) {
    if (!cgl || !isScreenReader(cgl)) return;
    forgetScreenReader(cgl);
    showFullScreen(cgl);
}
// The guest's screen picture into glReadPixels's buffer: BGRA or RGBA bytes (GL_UNSIGNED_BYTE, or for BGRA
// GL_UNSIGNED_INT_8_8_8_8_REV, the same bytes on a little-endian guest), rows from the bottom, the pack row length and
// alignment kept, and black outside the screen.
bool b32::appkit::readScreenForContext(Call &c, CGLContextObj cgl, int x, int y, int width, int height, unsigned format,
                                       unsigned type, void *pixels) {
    if (!cgl || !pixels || width <= 0 || height <= 0 || !isScreenReader(cgl)) return false;
    GLint readBuffer = 0;
    glGetIntegerv(GL_READ_BUFFER, &readBuffer);
    if (readBuffer != GL_FRONT) return false;
    bool bgra = format == GL_BGRA && (type == GL_UNSIGNED_INT_8_8_8_8_REV || type == GL_UNSIGNED_BYTE);
    bool rgba = format == GL_RGBA && type == GL_UNSIGNED_BYTE;
    if (!bgra && !rgba) return false;
    GuestMemory &mem = c.mem;
    GuestAddr map = mem.read<uint32_t>(screenPixMap(c.rt));
    GuestAddr base = map ? mem.read<uint32_t>(map) : 0;
    if (!base) return false;
    uint32_t rowBytes = mem.read<uint16_t>(map + 4) & 0x3FFF;
    int top = mem.read<int16_t>(map + 6), left = mem.read<int16_t>(map + 8);
    int bottom = mem.read<int16_t>(map + 10), right = mem.read<int16_t>(map + 12);
    GLint rowLength = 0, alignment = 4;
    glGetIntegerv(GL_PACK_ROW_LENGTH, &rowLength);
    glGetIntegerv(GL_PACK_ALIGNMENT, &alignment);
    size_t stride = size_t(rowLength > 0 ? rowLength : width) * 4;
    if (alignment > 1) stride = (stride + alignment - 1) / alignment * alignment;
    const uint8_t *screen = mem.ptr<uint8_t>(base);
    int height0 = bottom - top;
    for (int j = 0; j < height; j++) {
        uint8_t *row = static_cast<uint8_t *>(pixels) + size_t(j) * stride;
        int sy = top + (height0 - 1 - (y + j));  // GL's rows count up from the screen's bottom
        for (int i = 0; i < width; i++) {
            int sx = left + x + i;
            uint8_t *out = row + size_t(i) * 4;
            if (sy < top || sy >= bottom || sx < left || sx >= right) {
                out[0] = out[1] = out[2] = 0, out[3] = 255;
                continue;
            }
            const uint8_t *p = screen + size_t(sy - top) * rowBytes + size_t(sx - left) * 4;  // B, G, R, x
            if (bgra) out[0] = p[0], out[1] = p[1], out[2] = p[2];
            else out[0] = p[2], out[1] = p[1], out[2] = p[0];
            out[3] = 255;
        }
    }
    return true;
}
B32_THUNK(_CGLSetFullScreen) { setCGLFullScreen(c); }
B32_THUNK(_CGLSetFullScreenOnDisplay) { setCGLFullScreen(c); }
// CGLError CGLQueryRendererInfo(display mask, CGLRendererInfoObj *out, GLint *count)
B32_THUNK(_CGLQueryRendererInfo) {
    uint32_t mask = c.args.u32();
    GuestAddr out = c.args.ptr(), count = c.args.ptr();
    CGLRendererInfoObj info = nullptr;
    GLint n = 0;
    CGLError error = CGLQueryRendererInfo(mask, &info, &n);
    c.mem.write<uint32_t>(out, info ? hostHandle(info) : 0);
    if (count) c.mem.write<int32_t>(count, n);
    c.ret(uint32_t(error));
}
B32_THUNK(_CGLDescribeRenderer) {
    auto info = (CGLRendererInfoObj)hostPointer(c.args.u32());
    GLint renderer = c.args.i32();
    auto property = CGLRendererProperty(c.args.u32());
    GuestAddr out = c.args.ptr();
    GLint value = 0;
    CGLError error = CGLDescribeRenderer(info, renderer, property, &value);
    c.mem.write<int32_t>(out, value);
    c.ret(uint32_t(error));
}
B32_THUNK(_CGLDestroyRendererInfo) {
    uint32_t handle = c.args.u32();
    if (handle) CGLDestroyRendererInfo((CGLRendererInfoObj)hostPointer(handle));
    c.ret(0);
}

// One renderer: the host's.
namespace {
constexpr uint32_t kRendererInfo = 0x52454E44;  // any non-zero handle
}
B32_THUNK(_aglQueryRendererInfo) { c.ret(kRendererInfo); }
// AGLRendererInfo aglQueryRendererInfoForCGDirectDisplayIDs(const CGDirectDisplayID *, GLint count): the same one.
B32_THUNK(_aglQueryRendererInfoForCGDirectDisplayIDs) { c.ret(kRendererInfo); }
B32_THUNK(_aglNextRendererInfo) { c.ret(0); }
B32_THUNK(_aglDestroyRendererInfo) {}
// GLboolean aglDescribeRenderer(info, prop, GLint *value)
B32_THUNK(_aglDescribeRenderer) {
    c.args.u32();
    int32_t property = c.args.i32();
    GuestAddr out = c.args.ptr();
    int32_t value = 0;
    switch (property) {
    case kDescAccelerated: value = 1; break;
    case kDescFullscreen: value = 1; break;
    case kDescRendererID: value = 0x00022000; break;
    case kDescVideoMemory:
    case kDescTextureMemory: value = 1024 * 1024 * 1024; break;
    case kDescBufferModes: value = 0x3; break;
    case kDescColorModes: value = 0x7FFF; break;
    case kDescDepthModes: value = 0x7FFF; break;
    default: break;
    }
    if (out) c.mem.write<int32_t>(out, value);
    c.ret(1);
}

// GLboolean aglUseFont(AGLContext, GLint fontID, Style face, GLint size, GLint first, GLint count, GLint base):
// display lists of a font's glyphs, which only Nanosaur 2's debug text draws (glCallLists). The lists are made
// empty, so that text isn't shown; the call succeeds, as the game stops when it fails.
B32_THUNK(_aglUseFont) {
    for (int i = 0; i < 4; i++) c.args.u32();
    GLint count = c.args.i32(), base = c.args.i32();
    for (GLint i = 0; i < count; i++) {
        glNewList(GLuint(base + i), GL_COMPILE);
        glEndList();
    }
    c.ret(1);
}
