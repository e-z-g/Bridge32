// libB32JavaView.dylib: a view to draw in for a Java game whose LWJGL is older than Java 7.
//
// Bridge32 runs a Java program in the Mac's installed Java (core/thunks/java.mm). A game's window comes from LWJGL's own x86_64
// library, which calls JAWT_GetAWT for the NSView of its canvas (JAWT_MacOSXDrawingSurfaceInfo, Mac OS X 10.6 and before). Java 7
// and later have no such view. Their JAWT_GetAWT fails unless the caller sets JAWT_MACOSX_USE_CALAYER, and then gives an object that
// shows a CALayer. LWJGL before 2.9 does not, and stops at "Could not get the JAWT interface" (Titan Attacks, Blocks That Matter).
// It also takes the function from JavaVM.framework, where today's is only a stub.
//
// java.mm loads this library in the Java process as an agent. Each library that imports JAWT_GetAWT has the import pointed here as
// it loads. The answer is the installed Java's, with the flag set, and its drawing surface has a view as the old structure has it: a
// plain NSView over the canvas, moved and sized with it. LWJGL sets up its NSOpenGLContext on its own thread, where today's AppKit
// refuses view calls, and those are made on the main thread.
//
// Manual reference counting. The structures are those of Java's jawt.h.
#import <AppKit/AppKit.h>
#import <QuartzCore/QuartzCore.h>
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <mach-o/nlist.h>
#include <objc/runtime.h>
#include <sys/mman.h>

typedef struct { int32_t x, y, width, height; } Rectangle;
typedef struct Surface Surface;
typedef struct {
    void *platformInfo;
    Surface *surface;
    Rectangle bounds;
    int32_t clipSize;
    Rectangle *clip;
} SurfaceInfo;
struct Surface {
    void *env, *target;
    int32_t (*lock)(Surface *);
    SurfaceInfo *(*info)(Surface *);
    void (*freeInfo)(SurfaceInfo *);
    void (*unlock)(Surface *);
};
typedef struct {
    int32_t version;
    Surface *(*surface)(void *env, void *target);
    void (*freeSurface)(Surface *);
    void (*lock)(void *env), (*unlock)(void *env);
    void *(*component)(void *env, void *platformInfo);
} Awt;
enum { kUseLayer = (int32_t)0x80000000 };  // JAWT_MACOSX_USE_CALAYER

static void onMain(void (^block)(void)) {
    if (NSThread.isMainThread) return block();
    // AWT waits in a run loop mode of its own while a call from its event thread is under way.
    id copy = [block copy];
    [copy performSelectorOnMainThread:@selector(invoke) withObject:nil waitUntilDone:YES
                                modes:@[ NSDefaultRunLoopMode, NSModalPanelRunLoopMode, NSEventTrackingRunLoopMode, @"AWTRunLoopMode" ]];
    [copy release];
}

@interface B32JavaView : NSView {
  @public
    struct { NSView *view; } old;  // JAWT_MacOSXDrawingSurfaceInfo
}
@end
@implementation B32JavaView
- (NSView *)hitTest:(NSPoint)point {
    return nil;  // the pointer's events go to AWT's view under it
}
- (BOOL)isOpaque {
    return YES;
}
@end

@protocol SurfaceLayers
- (CALayer *)windowLayer;
@end

static SurfaceInfo *(*javaInfo)(Surface *);
static SurfaceInfo *info(Surface *surface) {
    SurfaceInfo *found = javaInfo(surface);
    if (!found || !found->platformInfo) return found;
    id layers = (id)found->platformInfo;
    const Rectangle at = found->bounds;
    __block B32JavaView *view = nil;
    onMain(^{
        static NSMapTable *views;  // by the canvas's layers object
        if (!views) views = [[NSMapTable weakToStrongObjectsMapTable] retain];
        CALayer *layer = [layers respondsToSelector:@selector(windowLayer)] ? [(id<SurfaceLayers>)layers windowLayer] : nil;
        while (layer && ![(id)layer.delegate isKindOfClass:NSView.class]) layer = layer.superlayer;
        NSView *window = (NSView *)layer.delegate;
        view = [views objectForKey:layers];
        if (!window) return;
        const NSRect frame = NSMakeRect(at.x, window.isFlipped ? at.y : window.bounds.size.height - at.y - at.height, at.width, at.height);
        if (view.superview != window) {
            [view removeFromSuperview];
            view = [[[B32JavaView alloc] initWithFrame:frame] autorelease];
            view->old.view = view;
            view.wantsBestResolutionOpenGLSurface = NO;  // the game's viewport is in points
            [views setObject:view forKey:layers];
            [window addSubview:view];
        } else if (!NSEqualRects(view.frame, frame)) {
            view.frame = frame;
        }
    });
    if (view) found->platformInfo = &view->old;
    return found;
}

static Surface *(*javaSurface)(void *, void *);
static Surface *surface(void *env, void *target) {
    Surface *found = javaSurface(env, target);
    if (found && found->info != info) {
        javaInfo = found->info;
        found->info = info;
    }
    return found;
}

static void (*contextSetView)(id, SEL, NSView *), (*contextUpdate)(id, SEL);
static void setViewOnMain(id self, SEL sel, NSView *view) {
    onMain(^{ contextSetView(self, sel, view); });
}
static void updateOnMain(id self, SEL sel) {
    onMain(^{ contextUpdate(self, sel); });
}

static uint8_t getAWT(void *env, Awt *awt) {
    static uint8_t (*java)(void *, Awt *);
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        char path[4096];
        uint32_t size = sizeof path - 32;
        char *bin = _NSGetExecutablePath(path, &size) == 0 ? strstr(path, "/bin/java") : NULL;
        if (!bin) return;
        strcpy(bin, "/lib/libjawt.dylib");
        void *library = dlopen(path, RTLD_NOW);
        if (library) java = (uint8_t(*)(void *, Awt *))dlsym(library, "JAWT_GetAWT");
    });
    if (!java) return 0;
    if (java(env, awt)) return 1;  // LWJGL 2.9, which knows the layers
    awt->version |= kUseLayer;
    if (!java(env, awt)) return 0;
    static dispatch_once_t threads;
    dispatch_once(&threads, ^{
        contextSetView = (void (*)(id, SEL, NSView *))method_setImplementation(
            class_getInstanceMethod(NSOpenGLContext.class, @selector(setView:)), (IMP)setViewOnMain);
        contextUpdate = (void (*)(id, SEL))method_setImplementation(class_getInstanceMethod(NSOpenGLContext.class, @selector(update)), (IMP)updateOnMain);
    });
    javaSurface = awt->surface;
    awt->surface = surface;
    return 1;
}

// dyld's __interpose leaves out a library with no LC_DYLD_INFO, as LWJGL 2.8.4's is, so the import is set here.
static void loaded(const struct mach_header *header, intptr_t slide) {
    if (header->magic != MH_MAGIC_64 || (header->flags & MH_DYLIB_IN_CACHE)) return;
    const char *commands = (const char *)header + sizeof(struct mach_header_64);
    const struct symtab_command *symtab = NULL;
    const struct dysymtab_command *dysymtab = NULL;
    const struct segment_command_64 *linkedit = NULL;
    const char *at = commands;
    for (uint32_t i = 0; i < header->ncmds; i++, at += ((const struct load_command *)at)->cmdsize) {
        const uint32_t cmd = ((const struct load_command *)at)->cmd;
        if (cmd == LC_SYMTAB) symtab = (const void *)at;
        if (cmd == LC_DYSYMTAB) dysymtab = (const void *)at;
        if (cmd == LC_SEGMENT_64 && !strcmp(((const struct segment_command_64 *)at)->segname, SEG_LINKEDIT)) linkedit = (const void *)at;
    }
    if (!symtab || !dysymtab || !linkedit || !dysymtab->nindirectsyms) return;
    const char *file = (const char *)(slide + linkedit->vmaddr - linkedit->fileoff);
    const struct nlist_64 *symbols = (const void *)(file + symtab->symoff);
    const uint32_t *indirect = (const void *)(file + dysymtab->indirectsymoff);
    at = commands;
    for (uint32_t i = 0; i < header->ncmds; i++, at += ((const struct load_command *)at)->cmdsize) {
        const struct segment_command_64 *segment = (const void *)at;
        if (segment->cmd != LC_SEGMENT_64) continue;
        const struct section_64 *section = (const void *)(segment + 1);
        for (uint32_t s = 0; s < segment->nsects; s++, section++) {
            const uint32_t type = section->flags & SECTION_TYPE;
            if (type != S_LAZY_SYMBOL_POINTERS && type != S_NON_LAZY_SYMBOL_POINTERS) continue;
            void **pointers = (void **)(slide + section->addr);
            for (uint32_t k = 0; k < section->size / sizeof(void *); k++) {
                const uint32_t n = indirect[section->reserved1 + k];
                if (n & (INDIRECT_SYMBOL_LOCAL | INDIRECT_SYMBOL_ABS)) continue;
                if (strcmp(file + symtab->stroff + symbols[n].n_un.n_strx, "_JAWT_GetAWT")) continue;
                const uintptr_t page = (uintptr_t)(pointers + k) & ~(uintptr_t)(getpagesize() - 1);
                if (mprotect((void *)page, getpagesize(), PROT_READ | PROT_WRITE) == 0) pointers[k] = (void *)getAWT;
            }
        }
    }
}

// LWJGL before 2.9 also takes the number of colors in a cursor as whether there are cursors. Apple's Java gave 32768. Today's gives java.awt.Toolkit's
// default, 0, and Revenge of the Titans stopped at "Native cursors not supported". Toolkit.getMaximumCursorColors is made to return 32767 as
// its class loads: 19 bytes of code, whose first instruction (checkHeadless) stays and is followed by sipush 32767, ireturn.
static void loadingClass(void *tools, void *env, void *redefined, void *loader, const char *name, void *domain, int32_t size,
                         const uint8_t *bytes, int32_t *newSize, uint8_t **newBytes) {
    if (!name || strcmp(name, "java/awt/Toolkit")) return;
    // The name's place in the constant pool, then the method: name, type, one or more attributes with Code first.
    const uint32_t count = bytes[8] << 8 | bytes[9];
    const char *wanted = "getMaximumCursorColors";
    uint32_t constant = 0;
    int32_t at = 10;
    for (uint32_t n = 1; n < count && at + 3 < size; n++) {
        const uint8_t tag = bytes[at];
        const uint32_t length = bytes[at + 1] << 8 | bytes[at + 2];
        if (tag == 1 && length == strlen(wanted) && at + 3 + (int32_t)length <= size && !memcmp(bytes + at + 3, wanted, length)) constant = n;
        at += tag == 1 ? 3 + length : tag == 7 || tag == 8 || tag == 16 ? 3 : tag == 15 ? 4 : tag == 5 || tag == 6 ? 9 : 5;
        if (tag == 5 || tag == 6) n++;  // a long or a double has two numbers
    }
    int32_t found = -1;
    for (int32_t i = at + 20; constant && i + 19 <= size; i++) {
        const uint8_t *code = bytes + i;
        if ((uint32_t)(code[-20] << 8 | code[-19]) == constant && !memcmp(code - 4, "\0\0\0\x13\xb8", 5) && !memcmp(code + 16, "\xac\x03\xac", 3)) found = i;
    }
    if (found < 0) return;
    int32_t (*allocate)(void *, int64_t, uint8_t **) = (*(void ***)tools)[45];
    if (allocate(tools, size, newBytes)) return;
    memcpy(*newBytes, bytes, size);
    memcpy(*newBytes + found + 3, "\x11\x7f\xff\xac", 4);
    *newSize = size;
}

// Java's start, as java.mm loads this with -agentpath. The numbers are jvmti.h's.
__attribute__((visibility("default"))) int32_t Agent_OnLoad(void *vm, char *options, void *reserved) {
    _dyld_register_func_for_add_image(loaded);
    void *tools = NULL;
    int32_t (*getEnv)(void *, void **, int32_t) = (*(void ***)vm)[6];
    if (getEnv(vm, &tools, 0x30010000)) return 0;
    void **functions = *(void ***)tools;
    const uint32_t capabilities[4] = {1u << 26};  // can_generate_all_class_hook_events
    void *callbacks[64] = {0};                    // from event 50
    callbacks[4] = (void *)loadingClass;
    if (((int32_t(*)(void *, const void *))functions[141])(tools, capabilities)) return 0;
    if (((int32_t(*)(void *, const void *, int32_t))functions[121])(tools, callbacks, sizeof(void *) * 5)) return 0;
    ((int32_t(*)(void *, int32_t, int32_t, void *, ...))functions[1])(tools, 1, 54, NULL);
    return 0;
}
