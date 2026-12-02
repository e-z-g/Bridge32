// Calibration and ghost cancellation for red and blue anaglyph frames.
//
// A game drawing for red and blue glasses (Nanosaur 2's anaglyph B&W mode) draws the left eye's picture through a
// red-only colour mask and the right eye's through a blue-only one, so the frame it presents holds the two pictures
// apart: the left in red, the right in blue. Before such a frame is shown, this pass changes it:
//
// - Each eye's brightness. The eye behind the red filter and the eye behind the blue one see different primaries
//   through different filters, and one picture usually looks brighter; each channel is scaled (in linear light) by a
//   gain of at most 1 to even them.
// - Ghosts. Each filter lets a little of the other colour through, and each eye sees a faint copy of the other's
//   picture. With a share a of the blue light reaching the eye behind the red filter and a share b of the red reaching
//   the eye behind the blue one, the eyes see
//       left = L' + a R'        right = R' + b L'
//   and the pass solves for the L' and R' that make those the pictures meant, in linear light (the pixels' values taken
//   as a 2.2 power). Light can't be taken away below black, so black is lifted first, by the larger share, enough that
//   no result is below zero: the price is some contrast.
// - Grey eyes. A game's B&W mode may grey only its textures, so each eye's picture is one channel of a coloured scene
//   (a red light bright for one eye and dark for the other), which the eyes can't fuse. With B32AnaglyphMono on (the
//   default), a frame that starts with the red-and-blue clear of such a mode (colour mask red and blue, then glClear)
//   has each eye drawn in full colour into a buffer of its own instead: a red-only mask draws to the left eye's, a
//   blue-only one to the right eye's, any other mask back to the window. At the present the two are turned to grey
//   (luminance in linear light) and put in red and blue as below. Nanosaur 2 sets its masks only in OGL_DrawScene
//   (and green-only in Exit2D).
// - Depth. Where the two pictures line up is the screen's plane: nearer things come out of the screen, further ones
//   sink into it. Nanosaur 2 puts it close to its cameras (200 units, with the eyes 35 apart), so nearly the whole scene
//   sinks. Sliding the red picture right and the blue one left by B32AnaglyphForward (a share of the width, 0 to 0.1;
//   0 when not set) moves the plane deeper and brings the scene forward; the strip each slide uncovers at an edge is
//   black.
// - Side by side. With B32AnaglyphSideBySide on, the eyes' own buffers are used in the game's colour anaglyph too
//   (mask red only for the left eye, cyan or blue only for the right), and the present puts the left eye's picture,
//   in full colour, in the window's left half and the right eye's in its right half, each squeezed to half its
//   width: the side-by-side format a 3D headset's or television's player shows one half to each eye. The game's own
//   colour levels (Nanosaur 2's Red, Green and Blue Level) still scale its textures; at their highest the colours are
//   the game's.
// - A test pattern, shown in place of the game's picture while calibrating: a circle only the red-filter eye should
//   see, a square only the blue-filter eye should see, and grey bars both see, for comparing the eyes' brightness.
//
// Green is left as it is. The settings are the app's defaults: B32AnaglyphForward (above), B32AnaglyphMono (above),
// B32AnaglyphGainRed and B32AnaglyphGainBlue (0.2 to 1, 1 when not set), and B32AnaglyphGhostBlue (a) and
// B32AnaglyphGhostRed (b) (0 to 0.5, 0 when not set); at the neutral values only grey eyes change anything.
// B32_ANAGLYPH_TUNE=1 shows a panel to set them while wearing the glasses, with the pattern's switch and the steps
// (B32_ANAGLYPH_PATTERN=1 starts with the pattern on). Frames drawn without both masks (any other mode) are left alone.
//
// The game's own levels are applied before this (Nanosaur 2 bakes its Red and Blue Level into the textures as they
// load), so the pattern, which they don't touch, matches play when they are at their highest.

#include "core/Log.h"
#include "core/thunks/Thunks.h"

#import <AppKit/AppKit.h>
#include <OpenGL/OpenGL.h>
#include <OpenGL/gl.h>
#include <OpenGL/glext.h>

#include <algorithm>
#include <atomic>
#include <cmath>
#include <unordered_map>

using namespace b32;

namespace b32::appkit {
int cursorHideCount();  // carbon_ui.mm: the program's HideCursor calls not yet balanced by ShowCursor
}

namespace {
struct Setting {
    NSString *key;
    float fallback, low, high;
    std::atomic<float> value{-1};  // -1 until read from the defaults
    float get() {
        if (value.load() < 0) {
            id stored = [NSUserDefaults.standardUserDefaults objectForKey:key];
            value = stored ? std::clamp(float([stored doubleValue]), low, high) : fallback;
        }
        return value;
    }
    void set(float v) {
        value = std::clamp(v, low, high);
        [NSUserDefaults.standardUserDefaults setDouble:value forKey:key];
    }
};
Setting gainRed{@"B32AnaglyphGainRed", 1, 0.2f, 1}, gainBlue{@"B32AnaglyphGainBlue", 1, 0.2f, 1};
Setting ghostBlue{@"B32AnaglyphGhostBlue", 0, 0, 0.5f}, ghostRed{@"B32AnaglyphGhostRed", 0, 0, 0.5f};
Setting mono{@"B32AnaglyphMono", 1, 0, 1};
Setting forward{@"B32AnaglyphForward", 0, 0, 0.1f};
Setting sideBySide{@"B32AnaglyphSideBySide", 0, 0, 1};
std::atomic<bool> showPattern{getenv("B32_ANAGLYPH_PATTERN") != nullptr};  // B32_ANAGLYPH_PATTERN=1: on from the start
bool sawRedOnly = false, sawBlueOnly = false, sawCyan = false;  // in the frame being drawn

// The eyes' own buffers, for grey eyes: a colour texture and a depth and stencil buffer each, the drawable's size.
enum class Eye { None, Both, Left, Right };
Eye eye = Eye::None;                    // where drawing goes now: Both between the frame's start and its clear
bool drewLeft = false, drewRight = false;  // in this frame
bool clearedLeft = false, clearedRight = false;  // in this frame, by the switch into them
// The pass's OpenGL objects, made in each context that draws (Nanosaur 2 makes a new context for some scenes, the
// wormhole's among them, and an object's number in one context names nothing in another).
struct GLObjects {
    GLuint program = 0, texture = 0;
    int textureW = 0, textureH = 0;
    GLuint eyeFramebuffer[2] = {0, 0}, eyeTexture[2] = {0, 0}, eyeDepth[2] = {0, 0};
    int eyeW = 0, eyeH = 0;
};
GLObjects &objects() {
    static std::unordered_map<CGLContextObj, GLObjects> byContext;
    return byContext[CGLGetCurrentContext()];
}
bool drawableSize(int &w, int &h);
void checkGL(const char *where);
bool makeEyeBuffers() {
    GLObjects &o = objects();
    int w, h;
    if (!drawableSize(w, h)) return false;
    if (o.eyeFramebuffer[0] && w == o.eyeW && h == o.eyeH) return true;
    if (!o.eyeFramebuffer[0]) {
        glGenFramebuffersEXT(2, o.eyeFramebuffer);
        glGenTextures(2, o.eyeTexture);
        glGenRenderbuffersEXT(2, o.eyeDepth);
    }
    GLint oldTexture = 0, oldRenderbuffer = 0;
    glGetIntegerv(GL_TEXTURE_BINDING_RECTANGLE_ARB, &oldTexture);
    glGetIntegerv(GL_RENDERBUFFER_BINDING_EXT, &oldRenderbuffer);
    bool ok = true;
    for (int i = 0; i < 2; i++) {
        glBindTexture(GL_TEXTURE_RECTANGLE_ARB, o.eyeTexture[i]);
        glTexParameteri(GL_TEXTURE_RECTANGLE_ARB, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
        glTexParameteri(GL_TEXTURE_RECTANGLE_ARB, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
        glTexImage2D(GL_TEXTURE_RECTANGLE_ARB, 0, GL_RGBA8, w, h, 0, GL_BGRA, GL_UNSIGNED_INT_8_8_8_8_REV, nullptr);
        glBindRenderbufferEXT(GL_RENDERBUFFER_EXT, o.eyeDepth[i]);
        glRenderbufferStorageEXT(GL_RENDERBUFFER_EXT, GL_DEPTH24_STENCIL8_EXT, w, h);
        glBindFramebufferEXT(GL_FRAMEBUFFER_EXT, o.eyeFramebuffer[i]);
        glFramebufferTexture2DEXT(GL_FRAMEBUFFER_EXT, GL_COLOR_ATTACHMENT0_EXT, GL_TEXTURE_RECTANGLE_ARB, o.eyeTexture[i], 0);
        glFramebufferRenderbufferEXT(GL_FRAMEBUFFER_EXT, GL_DEPTH_ATTACHMENT_EXT, GL_RENDERBUFFER_EXT, o.eyeDepth[i]);
        glFramebufferRenderbufferEXT(GL_FRAMEBUFFER_EXT, GL_STENCIL_ATTACHMENT_EXT, GL_RENDERBUFFER_EXT, o.eyeDepth[i]);
        ok = ok && glCheckFramebufferStatusEXT(GL_FRAMEBUFFER_EXT) == GL_FRAMEBUFFER_COMPLETE_EXT;
    }
    glBindTexture(GL_TEXTURE_RECTANGLE_ARB, GLuint(oldTexture));
    glBindRenderbufferEXT(GL_RENDERBUFFER_EXT, GLuint(oldRenderbuffer));
    glBindFramebufferEXT(GL_FRAMEBUFFER_EXT, 0);
    checkGL("making the eyes' buffers");
    o.eyeW = w, o.eyeH = h;
    log("anaglyph: grey eyes drawn into buffers of their own, %d x %d%s", w, h, ok ? "" : " (incomplete: not used)");
    if (!ok) o.eyeFramebuffer[0] = 0;
    return ok;
}
// B32_ANAGLYPH_DEBUG=1: an OpenGL error at a step of the eyes' buffers, logged with where it was found.
void checkGL(const char *where) {
    static const bool debug = getenv("B32_ANAGLYPH_DEBUG") != nullptr;
    if (!debug) return;
    for (GLenum e; (e = glGetError()) != GL_NO_ERROR;) log("anaglyph: GL error 0x%04x at %s", e, where);
}
void drawTo(int which);
// An eye's buffer cleared the first time it is drawn to in a frame, to the game's clear colour, depth and stencil
// whatever the masks are (Color mode's frame clears the window before its eyes, not their buffers).
void clearEyeOnce(int which) {
    bool &cleared = which ? clearedRight : clearedLeft;
    if (cleared) return;
    cleared = true;
    GLboolean depthMask = GL_TRUE;
    GLint stencilMask = ~0;
    glGetBooleanv(GL_DEPTH_WRITEMASK, &depthMask);
    glGetIntegerv(GL_STENCIL_WRITEMASK, &stencilMask);
    glColorMask(GL_TRUE, GL_TRUE, GL_TRUE, GL_TRUE);
    glDepthMask(GL_TRUE);
    glStencilMask(~0u);
    GLboolean scissor = glIsEnabled(GL_SCISSOR_TEST);
    glDisable(GL_SCISSOR_TEST);
    glClear(GL_COLOR_BUFFER_BIT | GL_DEPTH_BUFFER_BIT | GL_STENCIL_BUFFER_BIT);
    if (scissor) glEnable(GL_SCISSOR_TEST);
    glDepthMask(depthMask);
    glStencilMask(GLuint(stencilMask));
}
// Drawing to an eye's buffer (0 left, 1 right) or, with -1, to the window.
void drawTo(int which) {
    checkGL("before switching buffers");
    glBindFramebufferEXT(GL_FRAMEBUFFER_EXT, which < 0 ? 0 : objects().eyeFramebuffer[which]);
    checkGL(which < 0 ? "switching to the window" : which ? "switching to the right eye" : "switching to the left eye");
}
}  // namespace

// The calibration panel. It floats above the game, full-screen window included (which is at the main menu's level
// and one: at the status level it took a click on the game to cover it), and never takes the keyboard. The game hides
// the cursor while it plays (Nanosaur 2's HideCursor), so over the panel it is shown, and hidden again on leaving.
@interface B32AnaglyphPanel : NSObject {
    int unhidden;  // the cursor's hides undone while the pointer is over the panel
}
@property(retain) NSPanel *panel;
@property(retain) NSMutableArray<NSSlider *> *sliders;
@property(retain) NSMutableArray<NSTextField *> *values;
@property(retain) NSButton *patternBox;
@end
@implementation B32AnaglyphPanel
- (NSTextField *)text:(NSString *)string at:(NSRect)frame small:(BOOL)small {
    NSTextField *label = [NSTextField wrappingLabelWithString:string];
    label.frame = frame;
    if (small) label.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
    [self.panel.contentView addSubview:label];
    return label;
}
// A row: its label, its slider (in percent) and the value beside it; tag is the setting's number.
- (void)row:(NSString *)title y:(CGFloat)y tag:(NSInteger)tag setting:(Setting &)s {
    [self text:title at:NSMakeRect(16, y + 24, 380, 18) small:NO];
    NSSlider *slider = [NSSlider sliderWithValue:s.get() * 100 minValue:s.low * 100 maxValue:s.high * 100 target:self
                                          action:@selector(moved:)];
    slider.frame = NSMakeRect(16, y, 320, 24);
    slider.continuous = YES;
    slider.tag = tag;
    [self.panel.contentView addSubview:slider];
    [self.sliders addObject:slider];
    [self.values addObject:[self text:@"" at:NSMakeRect(344, y + 3, 56, 18) small:NO]];
}
- (Setting &)setting:(NSInteger)tag {
    switch (tag) {
    case 0: return gainRed;
    case 1: return gainBlue;
    case 2: return ghostBlue;
    case 4: return forward;
    default: return ghostRed;
    }
}
- (void)show {
    self.sliders = [NSMutableArray array];
    self.values = [NSMutableArray array];
    self.panel = [[[NSPanel alloc] initWithContentRect:NSMakeRect(40, 40, 420, 592)
                                             styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskUtilityWindow |
                                                       NSWindowStyleMaskNonactivatingPanel
                                               backing:NSBackingStoreBuffered
                                                 defer:NO] autorelease];
    self.panel.title = @"Anaglyph B&W calibration";
    self.panel.level = NSPopUpMenuWindowLevel;
    self.panel.becomesKeyOnlyIfNeeded = YES;
    self.panel.hidesOnDeactivate = NO;
    [self text:@"1. Tick Show test pattern. The circle is for the eye behind the red filter, the square for the eye "
               @"behind the blue filter, and the bars for both.\n"
               @"2. Brightness: look at the bars with one eye, then the other. Lower the brighter eye's slider until "
               @"both look the same.\n"
               @"3. Ghosts: with only the red-filter eye open, raise \"Blue seen through the red filter\" until the square "
               @"is gone. With only the blue-filter eye open, raise \"Red seen through the blue filter\" until the circle "
               @"is gone. Use the least that does it: more makes black lighter.\n"
               @"4. Untick the pattern and play. Leave the game's own Red Level and Blue Level (in its Calibrate window) "
               @"at the top: these sliders do the balancing."
             at:NSMakeRect(16, 424, 390, 158)
          small:YES];
    self.patternBox = [NSButton checkboxWithTitle:@"Show test pattern" target:self action:@selector(patternChanged:)];
    self.patternBox.frame = NSMakeRect(14, 392, 300, 22);
    self.patternBox.state = showPattern ? NSControlStateValueOn : NSControlStateValueOff;
    [self.panel.contentView addSubview:self.patternBox];
    NSButton *monoBox = [NSButton checkboxWithTitle:@"Make both eyes grey (from the full colour picture)" target:self
                                             action:@selector(monoChanged:)];
    monoBox.frame = NSMakeRect(14, 364, 390, 22);
    monoBox.state = mono.get() > 0.5f ? NSControlStateValueOn : NSControlStateValueOff;
    [self.panel.contentView addSubview:monoBox];
    NSButton *sbsBox = [NSButton checkboxWithTitle:@"Side by side for a 3D headset (game in Color mode)" target:self
                                            action:@selector(sideBySideChanged:)];
    sbsBox.frame = NSMakeRect(14, 336, 390, 22);
    sbsBox.state = sideBySide.get() > 0.5f ? NSControlStateValueOn : NSControlStateValueOff;
    [self.panel.contentView addSubview:sbsBox];
    [self row:@"Bring the scene forward, out of the screen" y:278 tag:4 setting:forward];
    [self row:@"Brightness of the red-filter eye" y:224 tag:0 setting:gainRed];
    [self row:@"Brightness of the blue-filter eye" y:170 tag:1 setting:gainBlue];
    [self row:@"Blue seen through the red filter" y:116 tag:2 setting:ghostBlue];
    [self row:@"Red seen through the blue filter" y:62 tag:3 setting:ghostRed];
    NSButton *reset = [NSButton buttonWithTitle:@"Reset" target:self action:@selector(reset:)];
    reset.frame = NSMakeRect(310, 14, 96, 30);
    [self.panel.contentView addSubview:reset];
    [self showValues];
    NSView *content = self.panel.contentView;
    [content addTrackingArea:[[[NSTrackingArea alloc] initWithRect:NSZeroRect
                                                           options:NSTrackingMouseEnteredAndExited | NSTrackingMouseMoved | NSTrackingActiveAlways |
                                                                   NSTrackingInVisibleRect
                                                             owner:self
                                                          userInfo:nil] autorelease]];
    [self.panel orderFrontRegardless];
}
// AppKit counts hides: the program's outstanding ones are undone while the pointer is over the panel (again as it
// moves, for any the program adds meanwhile), and as many done again as it leaves. CGCursorIsVisible can't say:
// it reported the cursor visible while the program had it hidden.
- (void)showCursor {
    while (unhidden < b32::appkit::cursorHideCount() && unhidden < 256) {
        [NSCursor unhide];
        unhidden++;
    }
    [NSCursor.arrowCursor set];
}
- (void)mouseEntered:(NSEvent *)event {
    [self showCursor];
}
- (void)mouseMoved:(NSEvent *)event {
    [self showCursor];
}
- (void)mouseExited:(NSEvent *)event {
    for (; unhidden > 0; unhidden--) [NSCursor hide];
}
- (void)showValues {
    for (NSUInteger i = 0; i < self.values.count; i++) {
        float v = [self setting:self.sliders[i].tag].get() * 100;
        self.values[i].stringValue = [NSString stringWithFormat:v < 10 && self.sliders[i].tag == 4 ? @"%.1f%%" : @"%.0f%%", v];
    }
}
- (void)moved:(NSSlider *)slider {
    [self setting:slider.tag].set(float(slider.doubleValue / 100));
    [self showValues];
}
- (void)sideBySideChanged:(NSButton *)box {
    sideBySide.set(box.state == NSControlStateValueOn ? 1 : 0);
}
- (void)monoChanged:(NSButton *)box {
    mono.set(box.state == NSControlStateValueOn ? 1 : 0);
}
- (void)patternChanged:(NSButton *)box {
    showPattern = box.state == NSControlStateValueOn;
}
- (void)reset:(id)sender {
    for (NSUInteger i = 0; i < self.sliders.count; i++) {
        Setting &s = [self setting:self.sliders[i].tag];
        s.set(s.fallback);
        self.sliders[i].doubleValue = s.fallback * 100;
    }
    [self showValues];
}
@end

namespace {
void showPanelOnce() {
    static const bool tune = getenv("B32_ANAGLYPH_TUNE") != nullptr;
    static std::atomic<bool> shown{false};
    if (!tune || shown.exchange(true)) return;
    dispatch_async(dispatch_get_main_queue(), ^{ [[[B32AnaglyphPanel alloc] init] show]; });
}

GLuint compile(GLenum type, const char *source) {
    GLuint shader = glCreateShader(type);
    glShaderSource(shader, 1, &source, nullptr);
    glCompileShader(shader);
    GLint ok = 0;
    glGetShaderiv(shader, GL_COMPILE_STATUS, &ok);
    if (!ok) {
        char text[1024] = {};
        glGetShaderInfoLog(shader, sizeof text, nullptr, text);
        log("anaglyph pass: shader failed: %s", text);
    }
    return shader;
}

const char *const kVertex = "void main() { gl_Position = gl_Vertex; }\n";
const char *const kFragment =
    "#extension GL_ARB_texture_rectangle : enable\n"
    "uniform sampler2DRect frame, left, right;\n"
    "uniform vec2 size;\n"
    "uniform float a, b, lift, gainRed, gainBlue, pattern, grey, shift, sbs;\n"
    // The test pattern's two pictures, as the game's would be (values, not light): a circle in the left third for
    // the red-filter eye, a square in the right third for the blue-filter eye, and between them six bars from black to
    // white for both.
    "vec2 testPattern(vec2 p) {\n"
    "    float third = size.x / 3.0, r = min(third, size.y) * 0.32;\n"
    "    if (p.x < third) return vec2(distance(p, vec2(third * 0.5, size.y * 0.5)) < r ? 1.0 : 0.0, 0.0);\n"
    "    if (p.x >= 2.0 * third) {\n"
    "        vec2 d = abs(p - vec2(third * 2.5, size.y * 0.5));\n"
    "        return vec2(0.0, max(d.x, d.y) < r ? 1.0 : 0.0);\n"
    "    }\n"
    "    float bar = floor((size.y - p.y) / size.y * 6.0);\n"
    "    float v = clamp(bar / 5.0, 0.0, 1.0);\n"
    "    return vec2(v, v);\n"
    "}\n"
    // Luminance in linear light (Rec. 709 weights).
    "float luminance(vec3 c) { return dot(pow(c, vec3(2.2)), vec3(0.2126, 0.7152, 0.0722)); }\n"
    "void main() {\n"
    // Side by side: each eye in full colour in its half, squeezed to half its width.
    "    if (sbs > 0.5) {\n"
    "        float mid = size.x * 0.5;\n"
    "        vec2 p = gl_FragCoord.xy;\n"
    "        vec3 c = p.x < mid ? texture2DRect(left, vec2(p.x * 2.0, p.y)).rgb\n"
    "                            : texture2DRect(right, vec2((p.x - mid) * 2.0, p.y)).rgb;\n"
    "        gl_FragColor = vec4(c, 1.0);\n"
    "        return;\n"
    "    }\n"
    "    vec2 lr;\n"
    "    float green = 0.0;\n"
    "    if (pattern > 0.5) lr = pow(testPattern(gl_FragCoord.xy), vec2(2.2));\n"
    // The red picture slid right and the blue one left by half the shift each; past an edge, black.
    "    else {\n"
    "        vec2 pl = gl_FragCoord.xy - vec2(shift * 0.5, 0.0), pr = gl_FragCoord.xy + vec2(shift * 0.5, 0.0);\n"
    "        float inl = pl.x >= 0.0 ? 1.0 : 0.0, inr = pr.x < size.x ? 1.0 : 0.0;\n"
    "        if (grey > 0.5) lr = vec2(luminance(texture2DRect(left, pl).rgb) * inl,\n"
    "                                  luminance(texture2DRect(right, pr).rgb) * inr);\n"
    "        else {\n"
    "            vec3 c = texture2DRect(frame, gl_FragCoord.xy).rgb;\n"
    "            lr = pow(vec2(texture2DRect(frame, pl).r * inl, texture2DRect(frame, pr).b * inr), vec2(2.2));\n"
    "            green = c.g;\n"
    "        }\n"
    "    }\n"
    "    lr = lift + (1.0 - lift) * lr * vec2(gainRed, gainBlue);\n"
    "    float d = 1.0 - a * b;\n"
    "    vec2 o = vec2(lr.x - a * lr.y, lr.y - b * lr.x) / d;\n"
    "    o = pow(clamp(o, 0.0, 1.0), vec2(1.0 / 2.2));\n"
    "    gl_FragColor = vec4(o.x, green, o.y, 1.0);\n"
    "}\n";

// The drawable's size in pixels: the size the context is set to draw at, else its view's.
bool drawableSize(int &w, int &h) {
    NSOpenGLContext *context = NSOpenGLContext.currentContext;
    if (!context) return false;
    CGLContextObj cgl = context.CGLContextObj;
    GLint enabled = 0, size[2] = {0, 0};
    CGLIsEnabled(cgl, kCGLCESurfaceBackingSize, &enabled);
    if (enabled && CGLGetParameter(cgl, kCGLCPSurfaceBackingSize, size) == kCGLNoError && size[0] > 0) {
        w = size[0], h = size[1];
        return true;
    }
    __block NSSize s = NSZeroSize;
    NSView *view = context.view;
    if (!view) return false;
    auto measure = ^{
        NSRect r = view.wantsBestResolutionOpenGLSurface ? [view convertRectToBacking:view.bounds] : view.bounds;
        s = r.size;
    };
    if (NSThread.isMainThread) measure();
    else dispatch_sync(dispatch_get_main_queue(), measure);
    w = int(s.width), h = int(s.height);
    return w > 0 && h > 0;
}
}  // namespace

namespace b32::gl {
// Called before a present: the pass, on a frame drawn through both masks (or with the eyes in their own buffers), when
// a setting is off its neutral value, the eyes are grey or the pattern is on.
void anaglyphBeforePresent() {
    bool eyes = drewLeft && drewRight;  // the eyes in their own buffers this frame
    bool sbs = eyes && sideBySide.get() > 0.5f, grey = eyes && !sbs;
    bool anaglyph = eyes || (sawRedOnly && (sawBlueOnly || sawCyan));
    bool redBlue = sawRedOnly && sawBlueOnly;
    sawRedOnly = sawBlueOnly = sawCyan = false;
    drewLeft = drewRight = false;
    clearedLeft = clearedRight = false;
    if (eye != Eye::None) {  // the window's again for whatever follows
        drawTo(-1);
        eye = Eye::None;
    }
    if (!anaglyph) return;
    showPanelOnce();
    float a = ghostBlue.get(), b = ghostRed.get(), gr = gainRed.get(), gb = gainBlue.get(), fwd = forward.get();
    bool pattern = showPattern;
    if (!eyes && (!redBlue || (a <= 0 && b <= 0 && gr >= 1 && gb >= 1 && fwd <= 0 && !pattern))) return;
    int w, h;
    if (!drawableSize(w, h)) return;

    GLObjects &o = objects();
    GLuint &program = o.program, &texture = o.texture;
    int &textureW = o.textureW, &textureH = o.textureH;
    if (!program) {
        program = glCreateProgram();
        glAttachShader(program, compile(GL_VERTEX_SHADER, kVertex));
        glAttachShader(program, compile(GL_FRAGMENT_SHADER, kFragment));
        glLinkProgram(program);
        glGenTextures(1, &texture);
        log("anaglyph pass: at %d x %d (eyes %.2f, %.2f; ghosts blue %.2f, red %.2f; grey %d)", w, h, gr, gb, a, b, grey);
    }
    GLint oldProgram = 0, oldActive = 0, oldTexture[3] = {0, 0, 0}, oldDraw = 0, oldRead = 0;
    glGetIntegerv(GL_CURRENT_PROGRAM, &oldProgram);
    glGetIntegerv(GL_ACTIVE_TEXTURE, &oldActive);
    glGetIntegerv(GL_DRAW_FRAMEBUFFER_BINDING_EXT, &oldDraw);
    glGetIntegerv(GL_READ_FRAMEBUFFER_BINDING_EXT, &oldRead);
    glPushAttrib(GL_ALL_ATTRIB_BITS);
    glPushClientAttrib(GL_CLIENT_ALL_ATTRIB_BITS);
    for (int unit = 0; unit < 3; unit++) {
        glActiveTexture(GLenum(GL_TEXTURE0 + unit));
        glGetIntegerv(GL_TEXTURE_BINDING_RECTANGLE_ARB, &oldTexture[unit]);
    }
    glBindFramebufferEXT(GL_FRAMEBUFFER_EXT, 0);

    if (eyes) {  // the eyes' own pictures, on units 1 and 2
        glActiveTexture(GL_TEXTURE1);
        glBindTexture(GL_TEXTURE_RECTANGLE_ARB, o.eyeTexture[0]);
        glActiveTexture(GL_TEXTURE2);
        glBindTexture(GL_TEXTURE_RECTANGLE_ARB, o.eyeTexture[1]);
    } else {  // the window's picture as presented, on unit 0
        glActiveTexture(GL_TEXTURE0);
        glBindTexture(GL_TEXTURE_RECTANGLE_ARB, texture);
        glReadBuffer(GL_BACK);
        if (w != textureW || h != textureH) {
            glTexParameteri(GL_TEXTURE_RECTANGLE_ARB, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
            glTexParameteri(GL_TEXTURE_RECTANGLE_ARB, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
            glCopyTexImage2D(GL_TEXTURE_RECTANGLE_ARB, 0, GL_RGB8, 0, 0, w, h, 0);
            textureW = w, textureH = h;
        } else {
            glCopyTexSubImage2D(GL_TEXTURE_RECTANGLE_ARB, 0, 0, 0, 0, 0, w, h);
        }
    }

    glDisable(GL_DEPTH_TEST), glDisable(GL_BLEND), glDisable(GL_CULL_FACE), glDisable(GL_SCISSOR_TEST);
    glDisable(GL_STENCIL_TEST), glDisable(GL_ALPHA_TEST), glDisable(GL_LIGHTING), glDisable(GL_FOG);
    glColorMask(GL_TRUE, GL_TRUE, GL_TRUE, GL_TRUE);
    glDrawBuffer(GL_BACK);
    glViewport(0, 0, w, h);
    glUseProgram(program);
    glUniform1i(glGetUniformLocation(program, "frame"), 0);
    glUniform1i(glGetUniformLocation(program, "left"), 1);
    glUniform1i(glGetUniformLocation(program, "right"), 2);
    glUniform2f(glGetUniformLocation(program, "size"), float(w), float(h));
    glUniform1f(glGetUniformLocation(program, "a"), a);
    glUniform1f(glGetUniformLocation(program, "b"), b);
    glUniform1f(glGetUniformLocation(program, "lift"), std::max(a, b));
    glUniform1f(glGetUniformLocation(program, "gainRed"), gr);
    glUniform1f(glGetUniformLocation(program, "gainBlue"), gb);
    glUniform1f(glGetUniformLocation(program, "pattern"), pattern ? 1.0f : 0.0f);
    glUniform1f(glGetUniformLocation(program, "grey"), grey ? 1.0f : 0.0f);
    glUniform1f(glGetUniformLocation(program, "sbs"), sbs ? 1.0f : 0.0f);
    glUniform1f(glGetUniformLocation(program, "shift"), fwd * float(w));
    glBegin(GL_QUADS);
    glVertex2f(-1, -1), glVertex2f(1, -1), glVertex2f(1, 1), glVertex2f(-1, 1);
    glEnd();

    checkGL("the pass");
    glUseProgram(GLuint(oldProgram));
    for (int unit = 0; unit < 3; unit++) {
        glActiveTexture(GLenum(GL_TEXTURE0 + unit));
        glBindTexture(GL_TEXTURE_RECTANGLE_ARB, GLuint(oldTexture[unit]));
    }
    glPopClientAttrib();
    glPopAttrib();
    glActiveTexture(GLenum(oldActive));
    if (!eyes) {  // a program's own framebuffers back as they were (the eyes' buffers end with the frame)
        glBindFramebufferEXT(GL_DRAW_FRAMEBUFFER_EXT, GLuint(oldDraw));
        glBindFramebufferEXT(GL_READ_FRAMEBUFFER_EXT, GLuint(oldRead));
    }
}
}  // namespace b32::gl

// void glColorMask(red, green, blue, alpha): noted for the pass (a red-only and a blue-only mask in one frame
// make it an anaglyph frame), and with grey eyes, where drawing goes: red and blue (the frame's start) to both eyes'
// buffers for the clear that follows, red only to the left eye's and blue only to the right eye's, each with every
// channel written; any other mask back to the window as it is given.
B32_THUNK(_glColorMask) {
    GLboolean r = GLboolean(c.args.u32() & 0xFF), g = GLboolean(c.args.u32() & 0xFF), b = GLboolean(c.args.u32() & 0xFF),
              alpha = GLboolean(c.args.u32() & 0xFF);
    bool redOnly = r && !g && !b, blueOnly = !r && !g && b, redAndBlue = r && !g && b, cyan = !r && g && b;
    if (redOnly) sawRedOnly = true;
    if (blueOnly) sawBlueOnly = true;
    if (cyan) sawCyan = true;
    if (redOnly && eye == Eye::None && sideBySide.get() > 0.5f && makeEyeBuffers()) {  // Color mode's left eye
        eye = Eye::Left;
        drewLeft = true;
        drawTo(0);
        clearEyeOnce(0);
        glColorMask(GL_TRUE, GL_TRUE, GL_TRUE, alpha);
        return;
    }
    if (cyan && eye == Eye::Left) {  // and its right eye
        eye = Eye::Right;
        drewRight = true;
        drawTo(1);
        clearEyeOnce(1);
        glColorMask(GL_TRUE, GL_TRUE, GL_TRUE, alpha);
        return;
    }
    if (redAndBlue && (mono.get() > 0.5f || sideBySide.get() > 0.5f) && makeEyeBuffers()) {
        eye = Eye::Both;
        drawTo(0);
        glColorMask(GL_TRUE, GL_TRUE, GL_TRUE, alpha);
        return;
    }
    if (eye != Eye::None && (redOnly || blueOnly)) {
        eye = redOnly ? Eye::Left : Eye::Right;
        (redOnly ? drewLeft : drewRight) = true;
        drawTo(redOnly ? 0 : 1);
        glColorMask(GL_TRUE, GL_TRUE, GL_TRUE, alpha);
        return;
    }
    if (eye != Eye::None) {
        eye = Eye::None;
        drawTo(-1);
    }
    glColorMask(r, g, b, alpha);
}
// void glClear(mask): between the frame's start and the first eye, both eyes' buffers are cleared.
B32_THUNK(_glClear) {
    GLbitfield mask = c.args.u32();
    checkGL("before glClear");
    if (eye == Eye::Both) {
        drawTo(1);
        glClear(mask);
        drawTo(0);
    }
    glClear(mask);
}
