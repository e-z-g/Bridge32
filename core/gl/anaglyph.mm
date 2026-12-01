// Ghost cancellation for red and blue anaglyph frames.
//
// A game drawing for red and blue glasses (Nanosaur 2's anaglyph B&W mode) draws the left eye's picture through a
// red-only colour mask and the right eye's through a blue-only one, so the frame it presents holds the two pictures
// apart: the left in red, the right in blue. Each filter lets a little of the other colour through, and each eye sees
// a faint copy of the other's picture (a ghost). Before such a frame is shown, this pass changes it so that what each
// eye gets through its filter is nearer its own picture alone: with a share a of the blue light reaching the eye behind
// the red filter and a share b of the red reaching the eye behind the blue one, the eyes see
//     left = L' + a R'        right = R' + b L'
// and the pass solves for the L' and R' that make those the pictures drawn, in linear light (the pixels' values taken
// as a 2.2 power). Light can't be taken away below black, so black is lifted first, by the larger share, enough that
// no result is below zero: the price is some contrast. Green is left as it is.
//
// The two shares are the app's defaults B32AnaglyphGhostBlue (a) and B32AnaglyphGhostRed (b), 0 to 0.5; with both 0
// nothing changes. B32_ANAGLYPH_TUNE=1 shows a small panel with a slider for each, which saves them, to tune while
// wearing the glasses. Frames drawn without both masks (any other mode) are left alone.

#include "core/Log.h"
#include "core/thunks/Thunks.h"

#import <AppKit/AppKit.h>
#include <OpenGL/OpenGL.h>
#include <OpenGL/gl.h>
#include <OpenGL/glext.h>

#include <atomic>
#include <cmath>

using namespace b32;

namespace {
std::atomic<float> ghostBlue{-1}, ghostRed{-1};  // a and b above; -1 until read from the defaults
bool sawRedOnly = false, sawBlueOnly = false;    // in the frame being drawn
NSString *const kBlueKey = @"B32AnaglyphGhostBlue", *const kRedKey = @"B32AnaglyphGhostRed";

void readShares() {
    if (ghostBlue.load() >= 0) return;
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    ghostBlue = float(std::clamp([defaults doubleForKey:kBlueKey], 0.0, 0.5));
    ghostRed = float(std::clamp([defaults doubleForKey:kRedKey], 0.0, 0.5));
}
}  // namespace

// The tuning panel: a slider for each share, its value beside it, saved as it moves. It floats above the game and
// never takes the keyboard.
@interface B32AnaglyphPanel : NSObject
@property(retain) NSPanel *panel;
@property(retain) NSTextField *blueValue, *redValue;
@end
@implementation B32AnaglyphPanel
- (NSTextField *)label:(NSString *)text at:(NSRect)frame {
    NSTextField *label = [NSTextField labelWithString:text];
    label.frame = frame;
    [self.panel.contentView addSubview:label];
    return label;
}
- (NSSlider *)sliderAt:(CGFloat)y value:(float)value action:(SEL)action {
    NSSlider *slider = [NSSlider sliderWithValue:value * 100 minValue:0 maxValue:50 target:self action:action];
    slider.frame = NSMakeRect(16, y, 250, 24);
    slider.continuous = YES;
    [self.panel.contentView addSubview:slider];
    return slider;
}
- (void)show {
    self.panel = [[[NSPanel alloc] initWithContentRect:NSMakeRect(40, 40, 340, 170)
                                             styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskUtilityWindow |
                                                       NSWindowStyleMaskNonactivatingPanel
                                               backing:NSBackingStoreBuffered
                                                 defer:NO] autorelease];
    self.panel.title = @"Anaglyph ghosts";
    self.panel.level = NSStatusWindowLevel;
    self.panel.becomesKeyOnlyIfNeeded = YES;
    self.panel.hidesOnDeactivate = NO;
    [self label:@"Blue seen through the red filter" at:NSMakeRect(16, 140, 300, 18)];
    [self sliderAt:114 value:ghostBlue action:@selector(blueMoved:)];
    self.blueValue = [self label:@"" at:NSMakeRect(274, 116, 60, 18)];
    [self label:@"Red seen through the blue filter" at:NSMakeRect(16, 84, 300, 18)];
    [self sliderAt:58 value:ghostRed action:@selector(redMoved:)];
    self.redValue = [self label:@"" at:NSMakeRect(274, 60, 60, 18)];
    NSTextField *note = [NSTextField wrappingLabelWithString:@"Close one eye at a time: move each slider until the faint "
                                                               @"copy of the other eye's picture is gone."];
    note.frame = NSMakeRect(16, 8, 310, 44);
    note.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
    [self.panel.contentView addSubview:note];
    [self showValues];
    [self.panel orderFrontRegardless];
}
- (void)showValues {
    self.blueValue.stringValue = [NSString stringWithFormat:@"%.0f%%", ghostBlue.load() * 100];
    self.redValue.stringValue = [NSString stringWithFormat:@"%.0f%%", ghostRed.load() * 100];
}
- (void)blueMoved:(NSSlider *)slider {
    ghostBlue = float(slider.doubleValue / 100);
    [NSUserDefaults.standardUserDefaults setDouble:ghostBlue forKey:kBlueKey];
    [self showValues];
}
- (void)redMoved:(NSSlider *)slider {
    ghostRed = float(slider.doubleValue / 100);
    [NSUserDefaults.standardUserDefaults setDouble:ghostRed forKey:kRedKey];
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
    "uniform sampler2DRect frame;\n"
    "uniform float a, b, lift;\n"
    "void main() {\n"
    "    vec3 c = texture2DRect(frame, gl_FragCoord.xy).rgb;\n"
    "    vec2 lr = lift + (1.0 - lift) * pow(c.rb, vec2(2.2));\n"
    "    float d = 1.0 - a * b;\n"
    "    vec2 o = vec2(lr.x - a * lr.y, lr.y - b * lr.x) / d;\n"
    "    o = pow(clamp(o, 0.0, 1.0), vec2(1.0 / 2.2));\n"
    "    gl_FragColor = vec4(o.x, c.g, o.y, 1.0);\n"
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
// Called before a present: the pass, on a frame drawn through both masks, when a share is set.
void anaglyphBeforePresent() {
    bool anaglyph = sawRedOnly && sawBlueOnly;
    sawRedOnly = sawBlueOnly = false;
    if (!anaglyph) return;
    showPanelOnce();
    readShares();
    float a = ghostBlue, b = ghostRed;
    if (a <= 0 && b <= 0) return;
    int w, h;
    if (!drawableSize(w, h)) return;

    static GLuint program = 0, texture = 0;
    static int textureW = 0, textureH = 0;
    if (!program) {
        program = glCreateProgram();
        glAttachShader(program, compile(GL_VERTEX_SHADER, kVertex));
        glAttachShader(program, compile(GL_FRAGMENT_SHADER, kFragment));
        glLinkProgram(program);
        glGenTextures(1, &texture);
        log("anaglyph pass: ghost shares blue %.2f, red %.2f, at %d x %d", a, b, w, h);
    }
    GLint oldProgram = 0, oldActive = 0, oldTexture = 0, oldDraw = 0, oldRead = 0;
    glGetIntegerv(GL_CURRENT_PROGRAM, &oldProgram);
    glGetIntegerv(GL_ACTIVE_TEXTURE, &oldActive);
    glGetIntegerv(GL_DRAW_FRAMEBUFFER_BINDING_EXT, &oldDraw);
    glGetIntegerv(GL_READ_FRAMEBUFFER_BINDING_EXT, &oldRead);
    glPushAttrib(GL_ALL_ATTRIB_BITS);
    glPushClientAttrib(GL_CLIENT_ALL_ATTRIB_BITS);
    glActiveTexture(GL_TEXTURE0);
    glGetIntegerv(GL_TEXTURE_BINDING_RECTANGLE_ARB, &oldTexture);
    glBindFramebufferEXT(GL_FRAMEBUFFER_EXT, 0);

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

    glDisable(GL_DEPTH_TEST), glDisable(GL_BLEND), glDisable(GL_CULL_FACE), glDisable(GL_SCISSOR_TEST);
    glDisable(GL_STENCIL_TEST), glDisable(GL_ALPHA_TEST), glDisable(GL_LIGHTING), glDisable(GL_FOG);
    glColorMask(GL_TRUE, GL_TRUE, GL_TRUE, GL_TRUE);
    glDrawBuffer(GL_BACK);
    glViewport(0, 0, w, h);
    glUseProgram(program);
    glUniform1i(glGetUniformLocation(program, "frame"), 0);
    glUniform1f(glGetUniformLocation(program, "a"), a);
    glUniform1f(glGetUniformLocation(program, "b"), b);
    glUniform1f(glGetUniformLocation(program, "lift"), std::max(a, b));
    glBegin(GL_QUADS);
    glVertex2f(-1, -1), glVertex2f(1, -1), glVertex2f(1, 1), glVertex2f(-1, 1);
    glEnd();

    glUseProgram(GLuint(oldProgram));
    glBindTexture(GL_TEXTURE_RECTANGLE_ARB, GLuint(oldTexture));
    glPopClientAttrib();
    glPopAttrib();
    glActiveTexture(GLenum(oldActive));
    glBindFramebufferEXT(GL_DRAW_FRAMEBUFFER_EXT, GLuint(oldDraw));
    glBindFramebufferEXT(GL_READ_FRAMEBUFFER_EXT, GLuint(oldRead));
}
}  // namespace b32::gl

// void glColorMask(red, green, blue, alpha): noted for the pass (a red-only and a blue-only mask in one frame
// make it an anaglyph frame).
B32_THUNK(_glColorMask) {
    GLboolean r = GLboolean(c.args.u32() & 0xFF), g = GLboolean(c.args.u32() & 0xFF), b = GLboolean(c.args.u32() & 0xFF),
              alpha = GLboolean(c.args.u32() & 0xFF);
    if (r && !g && !b) sawRedOnly = true;
    if (!r && !g && b) sawBlueOnly = true;
    glColorMask(r, g, b, alpha);
}
