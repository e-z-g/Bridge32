// Desktop OpenGL for i386 Mac guests: the host's OpenGL.framework through a
// generated table (opengl_table.inc), plus CGL and the corners of NSOpenGL
// that hand out raw context pointers. A guest's GL calls happen on the thread
// that owns the context, as the host expects, since guest threads are host
// threads.

#include "core/Log.h"
#include "core/appkit/Carbon.h"
#include "core/Runtime.h"
#include "core/objc/Dispatch.h"
#include "core/thunks/CTable.h"

#import <AppKit/AppKit.h>
#import <QuartzCore/QuartzCore.h>
#include <OpenGL/OpenGL.h>
#include <OpenGL/gl.h>
#include <map>
#include <set>
#include <OpenGL/glext.h>
#include <dlfcn.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <sys/resource.h>
#include <sys/sysctl.h>
#include <sys/time.h>
#include <unistd.h>
#include <cstring>
#include <functional>
#include <sys/stat.h>
#include <mutex>
#include <unordered_map>
#include <unordered_set>
#include <regex>
#include <string>
#include <vector>

#pragma clang diagnostic ignored "-Wdeprecated-declarations"

using namespace b32;
using namespace b32::objc;

namespace b32::gl {
// core/gl/retina.mm
bool retinaBox(GLenum name, GLint out[4]);
void retinaShaderSource(GLuint shader, const std::string &source);
void retinaProgramString(GLenum target, const char *text, size_t length);
void retinaAfterPresent();
void retinaSetBackingSize(CGLContextObj cgl, GLint size[2]);
}  // namespace b32::gl

namespace {
void *library() {
    static void *handle = [] {
        void *h = dlopen("/System/Library/Frameworks/OpenGL.framework/OpenGL", RTLD_NOW | RTLD_GLOBAL);
        if (!h) fatal("can't load OpenGL.framework: %s", dlerror());
        return h;
    }();
    return handle;
}

const CFunction kFunctions[] = {
#include "opengl_table.inc"
};

// Whether the array pointer a guest passes is an offset into a bound buffer.
bool glBufferBound(char code) {
    GLint bound = 0;
    glGetIntegerv(code == 'a' ? GL_ARRAY_BUFFER_BINDING : GL_ELEMENT_ARRAY_BUFFER_BINDING, &bound);
    return bound != 0;
}
const int installQuery = (setBufferBoundQuery(glBufferBound), 0);

// CGL: contexts and pixel formats are opaque host pointers behind guest handles.
const CFunction kCGL[] = {
    {"CGLGetCurrentContext", "h:"},
    {"CGLSetCurrentContext", "i:h"},
    {"CGLSetParameter", "i:hup"},
    {"CGLGetParameter", "i:hup"},
    {"CGLEnable", "i:hu"},
    {"CGLDisable", "i:hu"},
    {"CGLIsEnabled", "i:hup"},
    {"CGLRetainContext", "h:h"},
    {"CGLReleaseContext", "v:h"},
    {"CGLGetPixelFormat", "h:h"},
    {"CGLUpdateContext", "i:h"},
    {"CGLClearDrawable", "i:h"},
    {"CGLErrorString", "s:i"},
    {"gluCheckExtension", "B:pp"},
    {"gluBuild2DMipmaps", "i:uiiiuup"},
    {"gluBuild1DMipmaps", "i:uiiuup"},
    {"gluScaleImage", "i:uiiupiiup"},
    {"gluErrorString", "s:u"},
    {"gluLookAt", "v:ddddddddd"},
    {"gluPerspective", "v:dddd"},
    {"gluOrtho2D", "v:dddd"},
    {"gluProject", "i:dddpppppp"},
    {"gluUnProject", "i:dddpppppp"},
};
}  // namespace

namespace b32::gl {
// Tells the current context the pixels it is handed, and hands back, are in the guest's byte order.
void swapGuestPixels() {
#if defined(B32_GUEST_BIG_ENDIAN)
    glPixelStorei(GL_UNPACK_SWAP_BYTES, GL_TRUE);
    glPixelStorei(GL_PACK_SWAP_BYTES, GL_TRUE);
#endif
}
}  // namespace b32::gl

// --- the limits an ARB program may have --------------------------------------------------------------
// Programs of the AGL era tell a card's generation by these: a renderer that says it runs vertex programs of
// any length is, to them, a card newer than the data they shipped with, which some then refuse. The host's
// are far beyond any card of the time (262,144 instructions), so a vertex program's limits stop at a
// GeForce 6800's, the Shader Model 3 card most of those games list (512 instructions, 256 parameters,
// 32 temporaries). Their own programs fit well within them.
namespace {
GLint eraLimit(GLenum target, GLenum name, GLint value) {
    if (target != GL_VERTEX_PROGRAM_ARB) return value;
    switch (name) {
    case GL_MAX_PROGRAM_INSTRUCTIONS_ARB:
    case GL_MAX_PROGRAM_NATIVE_INSTRUCTIONS_ARB:
        return std::min(value, 512);
    case GL_MAX_PROGRAM_PARAMETERS_ARB:
    case GL_MAX_PROGRAM_NATIVE_PARAMETERS_ARB:
        return std::min(value, 256);
    case GL_MAX_PROGRAM_TEMPORARIES_ARB:
    case GL_MAX_PROGRAM_NATIVE_TEMPORARIES_ARB:
        return std::min(value, 32);
    default:
        return value;
    }
}
}  // namespace
// void glGetProgramivARB(target, pname, GLint *params): one value for the names this is asked. Today's Mac GL,
// which runs on Metal, answers 0 for every "native" count of a program it accepted (within native limits), and
// Telltale's engine (Sam & Max Season 3) takes 0 native instructions as "Fragment program not supported in
// hardware" and deletes each program; such a count is answered with the program's own count instead.
B32_THUNK(_glGetProgramivARB) {
    GLenum target = c.args.u32(), name = c.args.u32();
    GuestAddr out = c.args.ptr();
    static const std::unordered_map<GLenum, GLenum> plainCount = {
        {GL_PROGRAM_NATIVE_INSTRUCTIONS_ARB, GL_PROGRAM_INSTRUCTIONS_ARB},
        {GL_PROGRAM_NATIVE_TEMPORARIES_ARB, GL_PROGRAM_TEMPORARIES_ARB},
        {GL_PROGRAM_NATIVE_PARAMETERS_ARB, GL_PROGRAM_PARAMETERS_ARB},
        {GL_PROGRAM_NATIVE_ATTRIBS_ARB, GL_PROGRAM_ATTRIBS_ARB},
        {GL_PROGRAM_NATIVE_ADDRESS_REGISTERS_ARB, GL_PROGRAM_ADDRESS_REGISTERS_ARB},
        {GL_PROGRAM_NATIVE_ALU_INSTRUCTIONS_ARB, GL_PROGRAM_ALU_INSTRUCTIONS_ARB},
        {GL_PROGRAM_NATIVE_TEX_INSTRUCTIONS_ARB, GL_PROGRAM_TEX_INSTRUCTIONS_ARB},
        {GL_PROGRAM_NATIVE_TEX_INDIRECTIONS_ARB, GL_PROGRAM_TEX_INDIRECTIONS_ARB},
    };
    GLint value = 0;
    glGetProgramivARB(target, name, &value);
    if (auto plain = plainCount.find(name); value == 0 && plain != plainCount.end()) {
        GLint native = 0;
        glGetProgramivARB(target, GL_PROGRAM_UNDER_NATIVE_LIMITS_ARB, &native);
        if (native) glGetProgramivARB(target, plain->second, &value);
    }
    if (out) c.mem.write<int32_t>(out, eraLimit(target, name, value));
}

// --- big-endian guests ------------------------------------------------------------------------
// The table hands a pointer argument to the host as it is, which suits bytes and nothing else: a PowerPC
// guest's floats, doubles and ints behind a pointer are in its byte order. These are the fixed-function
// calls that carry such values, converted on the way in or out; being registered before the table, they
// are the ones called. Pixel data is left to GL itself (see glPixelStorei below). Client vertex arrays
// are copied in the host's order at each draw (below).
#if defined(B32_GUEST_BIG_ENDIAN)
namespace {
// How many values a parameter of glFog, glLight, glMaterial, glLightModel, glTexEnv or glTexParameter has.
size_t valueCount(GLenum name) {
    switch (name) {
    case GL_AMBIENT: case GL_DIFFUSE: case GL_SPECULAR: case GL_EMISSION: case GL_POSITION:
    case GL_AMBIENT_AND_DIFFUSE: case GL_FOG_COLOR: case GL_LIGHT_MODEL_AMBIENT: case GL_TEXTURE_ENV_COLOR:
    case GL_TEXTURE_BORDER_COLOR:
        return 4;
    case GL_SPOT_DIRECTION: case GL_COLOR_INDEXES:
        return 3;
    default:
        return 1;
    }
}
}  // namespace

#define B32_GL_FLOATS(name, count) \
    B32_THUNK(_##name) { name(c.mem.readArray<GLfloat>(c.args.ptr(), count).data()); }
#define B32_GL_DOUBLES(name, count) \
    B32_THUNK(_##name) { name(c.mem.readArray<GLdouble>(c.args.ptr(), count).data()); }
B32_GL_FLOATS(glLoadMatrixf, 16)
B32_GL_FLOATS(glMultMatrixf, 16)
B32_GL_DOUBLES(glLoadMatrixd, 16)
B32_GL_DOUBLES(glMultMatrixd, 16)
B32_GL_FLOATS(glColor3fv, 3)
B32_GL_FLOATS(glColor4fv, 4)
B32_GL_FLOATS(glVertex2fv, 2)
B32_GL_FLOATS(glVertex3fv, 3)
B32_GL_FLOATS(glVertex4fv, 4)
B32_GL_FLOATS(glNormal3fv, 3)
B32_GL_FLOATS(glTexCoord2fv, 2)
B32_GL_FLOATS(glTexCoord3fv, 3)
B32_GL_FLOATS(glRasterPos2fv, 2)

// void glFogfv(pname, params), glLightModelfv(pname, params)
B32_THUNK(_glFogfv) {
    GLenum name = c.args.u32();
    glFogfv(name, c.mem.readArray<GLfloat>(c.args.ptr(), valueCount(name)).data());
}
B32_THUNK(_glLightModelfv) {
    GLenum name = c.args.u32();
    glLightModelfv(name, c.mem.readArray<GLfloat>(c.args.ptr(), valueCount(name)).data());
}
// void glLightfv(light, pname, params), and the others with a target before the name.
#define B32_GL_TARGET_FLOATS(function) \
    B32_THUNK(_##function) { \
        GLenum target = c.args.u32(), name = c.args.u32(); \
        function(target, name, c.mem.readArray<GLfloat>(c.args.ptr(), valueCount(name)).data()); \
    }
B32_GL_TARGET_FLOATS(glLightfv)
B32_GL_TARGET_FLOATS(glMaterialfv)
B32_GL_TARGET_FLOATS(glTexEnvfv)
B32_GL_TARGET_FLOATS(glTexParameterfv)
B32_THUNK(_glTexParameteriv) {
    GLenum target = c.args.u32(), name = c.args.u32();
    glTexParameteriv(target, name, c.mem.readArray<GLint>(c.args.ptr(), valueCount(name)).data());
}
// void glClipPlane(plane, const GLdouble equation[4])
B32_THUNK(_glClipPlane) {
    GLenum plane = c.args.u32();
    glClipPlane(plane, c.mem.readArray<GLdouble>(c.args.ptr(), 4).data());
}

// void glGetTexParameteriv(target, pname, params), glGetTexLevelParameteriv(target, level, pname, params)
B32_THUNK(_glGetTexParameteriv) {
    GLenum target = c.args.u32(), name = c.args.u32();
    GuestAddr out = c.args.ptr();
    GLint value = 0;
    glGetTexParameteriv(target, name, &value);
    if (out) c.mem.write<int32_t>(out, value);
}
B32_THUNK(_glGetTexLevelParameteriv) {
    GLenum target = c.args.u32();
    GLint level = c.args.i32();
    GLenum name = c.args.u32();
    GuestAddr out = c.args.ptr();
    GLint value = 0;
    glGetTexLevelParameteriv(target, level, name, &value);
    if (out) c.mem.write<int32_t>(out, value);
}

// void glGenTextures(n, GLuint *names), glDeleteTextures(n, const GLuint *names)
B32_THUNK(_glGenTextures) {
    GLsizei count = c.args.i32();
    GuestAddr out = c.args.ptr();
    if (count <= 0) return;
    std::vector<GLuint> names(size_t(count), 0);
    glGenTextures(count, names.data());
    c.mem.writeArray<GLuint>(out, names.data(), names.size());
}
B32_THUNK(_glDeleteTextures) {
    GLsizei count = c.args.i32();
    GuestAddr names = c.args.ptr();
    if (count > 0) glDeleteTextures(count, c.mem.readArray<GLuint>(names, size_t(count)).data());
}

// Pixels are the guest's too: its 16 and 32-bit components are swapped by GL, which a context is told to
// do when it is first made current (b32::gl::swapGuestPixels), so a guest asking for swapped bytes is
// asking for the host's own order.
B32_THUNK(_glPixelStorei) {
    GLenum name = c.args.u32();
    GLint value = c.args.i32();
    if (name == GL_UNPACK_SWAP_BYTES || name == GL_PACK_SWAP_BYTES) value = !value;
    glPixelStorei(name, value);
}

// --- client vertex arrays ---
// A guest's arrays hold its values in its own byte order, which GL can't be told to swap. Each pointer call is
// recorded; at each draw, the enabled arrays' vertices the draw uses are copied in the host's order and handed
// to GL in place of the guest's, as are glDrawElements' indices. An array in a buffer object (GL_ARRAY_BUFFER
// bound when its pointer was set) is passed as it is: its data came through glBufferData, unconverted.
namespace {
struct ClientArray {
    GLint size = 4;
    GLenum type = GL_FLOAT;
    GLsizei stride = 0;
    GuestAddr pointer = 0;
    bool inBuffer = false;  // the pointer is an offset into a buffer object
    bool enabled = false;
    std::vector<uint8_t> host;
};
constexpr int kTextureUnits = 8;
struct ClientArrays {
    ClientArray vertex, normal{3}, color, texCoord[kTextureUnits];
    int clientUnit = 0;
};
ClientArrays &arrays() {
    static thread_local ClientArrays state;  // GL client state is per context, a context per thread here
    return state;
}

size_t componentSize(GLenum type) {
    switch (type) {
    case GL_BYTE: case GL_UNSIGNED_BYTE: return 1;
    case GL_SHORT: case GL_UNSIGNED_SHORT: case GL_HALF_FLOAT: return 2;
    case GL_DOUBLE: return 8;
    default: return 4;  // GL_FLOAT, GL_INT, GL_UNSIGNED_INT
    }
}

ClientArray *arrayFor(GLenum which) {
    ClientArrays &a = arrays();
    switch (which) {
    case GL_VERTEX_ARRAY: return &a.vertex;
    case GL_NORMAL_ARRAY: return &a.normal;
    case GL_COLOR_ARRAY: return &a.color;
    case GL_TEXTURE_COORD_ARRAY: return &a.texCoord[a.clientUnit];
    default: return nullptr;
    }
}

void record(ClientArray &array, GLint size, GLenum type, GLsizei stride, GuestAddr pointer) {
    GLint buffer = 0;
    glGetIntegerv(GL_ARRAY_BUFFER_BINDING, &buffer);
    array.size = size;
    array.type = type;
    array.stride = stride;
    array.pointer = pointer;
    array.inBuffer = buffer != 0;
}

// The host-order copy of vertices [first, end) of an array, laid out tightly from vertex 0; nullptr for an
// array GL reads as it is.
const void *hostCopy(GuestMemory &mem, ClientArray &array, GLint first, GLint end) {
    size_t component = componentSize(array.type);
    size_t vertexBytes = size_t(array.size) * component;
    size_t step = array.stride ? size_t(array.stride) : vertexBytes;
    array.host.resize(size_t(end) * vertexBytes);
    const uint8_t *from = mem.ptr<uint8_t>(array.pointer);
    for (GLint v = first; v < end; v++) {
        const uint8_t *src = from + size_t(v) * step;
        uint8_t *dst = array.host.data() + size_t(v) * vertexBytes;
        if (component == 1) {
            std::memcpy(dst, src, vertexBytes);
            continue;
        }
        for (size_t at = 0; at < vertexBytes; at += component)
            for (size_t b = 0; b < component; b++) dst[at + b] = src[at + component - 1 - b];
    }
    return array.host.data();
}

// Points GL at host copies of every enabled array for vertices [first, end).
void prepareArrays(GuestMemory &mem, GLint first, GLint end) {
    if (end <= first) return;
    ClientArrays &a = arrays();
    if (a.vertex.enabled && a.vertex.pointer && !a.vertex.inBuffer)
        glVertexPointer(a.vertex.size, a.vertex.type, 0, hostCopy(mem, a.vertex, first, end));
    if (a.normal.enabled && a.normal.pointer && !a.normal.inBuffer)
        glNormalPointer(a.normal.type, 0, hostCopy(mem, a.normal, first, end));
    if (a.color.enabled && a.color.pointer && !a.color.inBuffer)
        glColorPointer(a.color.size, a.color.type, 0, hostCopy(mem, a.color, first, end));
    bool switched = false;
    for (int unit = 0; unit < kTextureUnits; unit++) {
        ClientArray &t = a.texCoord[unit];
        if (!t.enabled || !t.pointer || t.inBuffer) continue;
        glClientActiveTexture(GL_TEXTURE0 + unit);
        switched = true;
        glTexCoordPointer(t.size, t.type, 0, hostCopy(mem, t, first, end));
    }
    if (switched) glClientActiveTexture(GL_TEXTURE0 + a.clientUnit);
}

// The guest's indices in the host's order, and the highest.
std::vector<uint8_t> hostIndices(GuestMemory &mem, GLsizei count, GLenum type, GuestAddr indices, GLint &highest) {
    size_t size = componentSize(type);
    std::vector<uint8_t> out(size_t(count) * size);
    highest = -1;
    for (GLsizei i = 0; i < count; i++) {
        uint32_t value = size == 1 ? mem.read<uint8_t>(indices + i)
                         : size == 2 ? mem.read<uint16_t>(indices + i * 2)
                                     : mem.read<uint32_t>(indices + i * 4);
        std::memcpy(out.data() + i * size, &value, size);  // little-endian host: the low bytes
        highest = std::max(highest, GLint(value));
    }
    return out;
}

bool elementBufferBound() {
    GLint buffer = 0;
    glGetIntegerv(GL_ELEMENT_ARRAY_BUFFER_BINDING, &buffer);
    return buffer != 0;
}
}  // namespace

// void glVertexPointer(size, type, stride, pointer), glColorPointer, glTexCoordPointer; glNormalPointer(type,
// stride, pointer). An array in a buffer object is set at once; a guest array waits for the draw.
#define B32_GL_POINTER(function, member)                                                                    \
    B32_THUNK(_##function) {                                                                                \
        GLint size = c.args.i32();                                                                          \
        GLenum type = c.args.u32();                                                                         \
        GLsizei stride = c.args.i32();                                                                      \
        GuestAddr pointer = c.args.ptr();                                                                   \
        ClientArray &array = member;                                                                        \
        record(array, size, type, stride, pointer);                                                         \
        if (array.inBuffer) function(size, type, stride, reinterpret_cast<const void *>(uintptr_t(pointer))); \
    }
B32_GL_POINTER(glVertexPointer, arrays().vertex)
B32_GL_POINTER(glColorPointer, arrays().color)
B32_GL_POINTER(glTexCoordPointer, arrays().texCoord[arrays().clientUnit])
B32_THUNK(_glNormalPointer) {
    GLenum type = c.args.u32();
    GLsizei stride = c.args.i32();
    GuestAddr pointer = c.args.ptr();
    ClientArray &array = arrays().normal;
    record(array, 3, type, stride, pointer);
    if (array.inBuffer) glNormalPointer(type, stride, reinterpret_cast<const void *>(uintptr_t(pointer)));
}
B32_THUNK(_glEnableClientState) {
    GLenum which = c.args.u32();
    if (ClientArray *array = arrayFor(which)) array->enabled = true;
    glEnableClientState(which);
}
B32_THUNK(_glDisableClientState) {
    GLenum which = c.args.u32();
    if (ClientArray *array = arrayFor(which)) array->enabled = false;
    glDisableClientState(which);
}
B32_THUNK(_glClientActiveTexture) {
    GLenum unit = c.args.u32();
    arrays().clientUnit = std::clamp(int(unit - GL_TEXTURE0), 0, kTextureUnits - 1);
    glClientActiveTexture(unit);
}
B32_THUNK(_glClientActiveTextureARB) { thunk__glClientActiveTexture(c); }

// void glDrawArrays(mode, first, count)
B32_THUNK(_glDrawArrays) {
    GLenum mode = c.args.u32();
    GLint first = c.args.i32();
    GLsizei count = c.args.i32();
    if (count <= 0) return;
    prepareArrays(c.mem, first, first + count);
    glDrawArrays(mode, first, count);
}
// void glDrawElements(mode, count, type, indices), glDrawRangeElements(mode, start, end, count, type, indices)
namespace {
void drawElements(Call &c, GLenum mode, GLsizei count, GLenum type, GuestAddr indices) {
    if (count <= 0) return;
    if (elementBufferBound()) {
        // Indices in a buffer object: the range used isn't known here, so guest arrays aren't converted.
        static bool told = false;
        if (!told) log("glDrawElements from an element buffer: the guest's client arrays are not converted");
        told = true;
        glDrawElements(mode, count, type, reinterpret_cast<const void *>(uintptr_t(indices)));
        return;
    }
    GLint highest = -1;
    std::vector<uint8_t> host = hostIndices(c.mem, count, type, indices, highest);
    prepareArrays(c.mem, 0, highest + 1);
    glDrawElements(mode, count, type, host.data());
}
}  // namespace
B32_THUNK(_glDrawElements) {
    GLenum mode = c.args.u32();
    GLsizei count = c.args.i32();
    GLenum type = c.args.u32();
    drawElements(c, mode, count, type, c.args.ptr());
}
B32_THUNK(_glDrawRangeElements) {
    GLenum mode = c.args.u32();
    c.args.u32();  // start
    c.args.u32();  // end
    GLsizei count = c.args.i32();
    GLenum type = c.args.u32();
    drawElements(c, mode, count, type, c.args.ptr());
}
#else
// B32_TRACE_GL_DRAWS=FILE: each time the file's date changes, the next 400 draws with the samples that passed, the program,
// the color and each texture unit in use.
namespace {
void tracedDraw(const char *call, int count, const std::function<void()> &draw) {
    static const char *set = getenv("B32_TRACE_GL_DRAWS");
    static int left = 0;
    static time_t seen = 0;
    static unsigned calls = 0;
    struct stat info {};
    if (left <= 0 && ++calls % 64 == 0 && stat(set, &info) == 0 && info.st_mtime != seen) seen = info.st_mtime, left = 400;
    if (left <= 0) return draw();
    left--;
    GLuint query = 0, samples = 0;
    glGenQueries(1, &query);
    glBeginQuery(GL_SAMPLES_PASSED, query);
    draw();
    glEndQuery(GL_SAMPLES_PASSED);
    glGetQueryObjectuiv(query, GL_QUERY_RESULT, &samples);
    glDeleteQueries(1, &query);
    auto integer = [](GLenum name) { GLint value = 0; glGetIntegerv(name, &value); return value; };
    GLfloat color[4] = {};
    glGetFloatv(GL_CURRENT_COLOR, color);
    char text[256];
    std::string line;
    const GLint program = integer(GL_CURRENT_PROGRAM), active = integer(GL_ACTIVE_TEXTURE), client = integer(GL_CLIENT_ACTIVE_TEXTURE);
    for (int unit = 0; unit < 8; unit++) {
        glActiveTexture(GLenum(GL_TEXTURE0 + unit));
        const bool on = glIsEnabled(GL_TEXTURE_2D);
        const GLint texture = integer(GL_TEXTURE_BINDING_2D);
        if (!on && !(program && texture)) continue;
        glClientActiveTexture(GLenum(GL_TEXTURE0 + unit));
        GLint width = 0, height = 0, format = 0, smallest = 0, environment = 0, rgb = 0, source[3] = {}, operand[3] = {};
        GLfloat scale = 0, constant[4] = {};
        glGetTexLevelParameteriv(GL_TEXTURE_2D, 0, GL_TEXTURE_WIDTH, &width);
        glGetTexLevelParameteriv(GL_TEXTURE_2D, 0, GL_TEXTURE_HEIGHT, &height);
        glGetTexLevelParameteriv(GL_TEXTURE_2D, 0, GL_TEXTURE_INTERNAL_FORMAT, &format);
        glGetTexParameteriv(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, &smallest);
        glGetTexEnviv(GL_TEXTURE_ENV, GL_TEXTURE_ENV_MODE, &environment);
        glGetTexEnviv(GL_TEXTURE_ENV, GL_COMBINE_RGB, &rgb);
        for (int i = 0; i < 3; i++) {
            glGetTexEnviv(GL_TEXTURE_ENV, GLenum(GL_SOURCE0_RGB + i), &source[i]);
            glGetTexEnviv(GL_TEXTURE_ENV, GLenum(GL_OPERAND0_RGB + i), &operand[i]);
        }
        glGetTexEnvfv(GL_TEXTURE_ENV, GL_RGB_SCALE, &scale);
        glGetTexEnvfv(GL_TEXTURE_ENV, GL_TEXTURE_ENV_COLOR, constant);
        snprintf(text, sizeof text, "; unit %d%s: texture %d %dx%d 0x%x min 0x%x env 0x%x rgb 0x%x (%x/%x %x/%x %x/%x) x%.0f const %.2f %.2f %.2f %.2f, coordinates %s",
                 unit, on ? "" : " (program)", texture, width, height, format, smallest, environment, rgb, source[0], operand[0], source[1], operand[1],
                 source[2], operand[2], scale, constant[0], constant[1], constant[2], constant[3], glIsEnabled(GL_TEXTURE_COORD_ARRAY) ? "array" : "current");
        line += text;
        // The texture's mean color and its brightest red, green and blue.
        if (width > 0 && height > 0 && width <= 2048 && height <= 2048) {
            static std::map<GLint, std::string> means;
            std::string &mean = means[texture];
            if (mean.empty()) {
                GLint pack = 0;
                glGetIntegerv(GL_PIXEL_PACK_BUFFER_BINDING, &pack);
                if (pack) glBindBuffer(GL_PIXEL_PACK_BUFFER, 0);
                std::vector<uint8_t> pixels(size_t(width) * size_t(height) * 4 + 64);
                glGetTexImage(GL_TEXTURE_2D, 0, GL_RGBA, GL_UNSIGNED_BYTE, pixels.data());
                if (pack) glBindBuffer(GL_PIXEL_PACK_BUFFER, GLuint(pack));
                const size_t n = size_t(width) * size_t(height);
                uint64_t sum[4] = {};
                int most[4] = {};
                for (size_t i = 0; i < n * 4; i++) sum[i & 3] += pixels[i], most[i & 3] = std::max(most[i & 3], int(pixels[i]));
                snprintf(text, sizeof text, ", mean %d %d %d %d, most %d %d %d", int(sum[0] / n), int(sum[1] / n), int(sum[2] / n), int(sum[3] / n), most[0], most[1], most[2]);
                mean = text;
            }
            line += mean;
        }
    }
    glActiveTexture(GLenum(active)), glClientActiveTexture(GLenum(client));
    log("%s count %d: %u samples; program %d, arb vertex %d fragment %d, framebuffer %d; color %.2f %.2f %.2f %.2f%s; light %d, blend %d 0x%x 0x%x, depth %d 0x%x, alpha test %d, fog %d%s",
        call + 1, count, samples, program, glIsEnabled(GL_VERTEX_PROGRAM_ARB), glIsEnabled(GL_FRAGMENT_PROGRAM_ARB), integer(GL_FRAMEBUFFER_BINDING_EXT), color[0], color[1], color[2], color[3],
        glIsEnabled(GL_COLOR_ARRAY) ? " (array)" : "", glIsEnabled(GL_LIGHTING), glIsEnabled(GL_BLEND), integer(GL_BLEND_SRC), integer(GL_BLEND_DST),
        glIsEnabled(GL_DEPTH_TEST), integer(GL_DEPTH_FUNC), glIsEnabled(GL_ALPHA_TEST), glIsEnabled(GL_FOG), line.c_str());
}
const int installDrawTrace = (getenv("B32_TRACE_GL_DRAWS") ? setAroundGLDraw(tracedDraw) : void(), 0);
}  // namespace
#endif

// glGetIntegerv, glGetFloatv and glGetDoublev, for every guest: the viewport and scissor box come back in the
// program's units (retinaBox), and a big-endian guest's values are written in its byte order. The i386 build had
// them from the table alone, whose answer was the host's box at the Retina scale: ClanLib saves the viewport and
// sets it again each frame, and Paddle Wars' doubled every frame until it was 16384 wide.
namespace {
// A glGet's answer has as many values as its name says, which the host knows and this doesn't: the values
// it wrote are the ones that no longer hold the filler.
template <typename T, typename Get> void getValues(Call &c, Get get) {
    GLenum name = c.args.u32();
    GuestAddr out = c.args.ptr();
    constexpr size_t kMost = 32;
    T values[kMost];
    uint8_t filler[sizeof(T)];
    std::memset(filler, 0xA5, sizeof filler);
    for (T &value : values) std::memcpy(&value, filler, sizeof(T));
    get(name, values);
    GLint box[4];
    if (b32::gl::retinaBox(name, box))
        for (int i = 0; i < 4; i++) values[i] = T(box[i]);
    size_t count = kMost;
    while (count > 0 && std::memcmp(&values[count - 1], filler, sizeof(T)) == 0) count--;
    if (out && count) c.mem.writeArray<T>(out, values, count);
}

}  // namespace
B32_THUNK(_glGetFloatv) { getValues<GLfloat>(c, [](GLenum name, GLfloat *out) { glGetFloatv(name, out); }); }
B32_THUNK(_glGetDoublev) { getValues<GLdouble>(c, [](GLenum name, GLdouble *out) { glGetDoublev(name, out); }); }
// Whether the program set the window's draw or read buffer to none (glDrawBuffer, glReadBuffer).
static std::atomic<bool> buffersSetToNone{false};
// Today's GL has no draw or read buffer (GL_NONE) while the context has no window yet. On a Mac of the time a new
// context had the back buffer, or the front one when it has no back buffer. GameMaker's runner reads it as it starts and
// sets it again each frame: Light Hero drew nothing into its window.
B32_THUNK(_glGetIntegerv) {
    getValues<GLint>(c, [](GLenum name, GLint *out) {
        glGetIntegerv(name, out);
        if ((name != GL_DRAW_BUFFER && name != GL_READ_BUFFER) || *out != GL_NONE || buffersSetToNone) return;
        GLint framebuffer = 0, twoBuffers = 1;
        glGetIntegerv(name == GL_DRAW_BUFFER ? GL_DRAW_FRAMEBUFFER_BINDING_EXT : GL_READ_FRAMEBUFFER_BINDING_EXT, &framebuffer);
        if (framebuffer) return;
        if (CGLContextObj current = CGLGetCurrentContext())
            if (CGLPixelFormatObj format = CGLGetPixelFormat(current)) CGLDescribePixelFormat(format, 0, kCGLPFADoubleBuffer, &twoBuffers);
        *out = twoBuffers ? GL_BACK : GL_FRONT;
    });
}

namespace {
// glRenderbufferStorageMultisample[EXT](target, samples, internalformat, width, height). A game's quality settings
// can ask for more samples than the host's GL gives (Headlong asks for 8 for GL_RGBA8 and GL_DEPTH_COMPONENT24, which
// Apple silicon's GL refuses with GL_INVALID_OPERATION): the renderbuffer is then left without storage, its
// framebuffer incomplete, and every draw after fails, so the window stays black. A refused count is halved until the
// host takes it, and the count taken caps later calls, so a framebuffer's color and depth agree.
std::atomic<GLsizei> sampleCap{0};  // 0 until a count was refused

void renderbufferStorageMultisample(Call &c, void (*storage)(GLenum, GLsizei, GLenum, GLsizei, GLsizei)) {
    GLenum target = c.args.u32();
    GLsizei samples = c.args.i32();
    GLenum format = c.args.u32();
    GLsizei width = c.args.i32(), height = c.args.i32();
    GLsizei cap = sampleCap.load();
    if (cap && samples > cap) samples = cap;
    // Reading this call's error clears one the guest left pending, which GL can't raise again: logged instead.
    if (GLenum pending = glGetError()) log("GL error 0x%04x pending before glRenderbufferStorageMultisample", pending);
    for (;;) {
        storage(target, samples, format, width, height);
        GLenum error = glGetError();
        if ((error != GL_INVALID_OPERATION && error != GL_INVALID_VALUE) || samples <= 1) break;
        GLsizei fewer = samples / 2;
        if (sampleCap.exchange(fewer) != fewer)
            log("glRenderbufferStorageMultisample: %d samples refused for format 0x%04x, %dx%d; asking for %d", samples, format,
                width, height, fewer);
        samples = fewer;
    }
}
}  // namespace
B32_THUNK(_glRenderbufferStorageMultisampleEXT) { renderbufferStorageMultisample(c, glRenderbufferStorageMultisampleEXT); }
B32_THUNK(_glRenderbufferStorageMultisample) { renderbufferStorageMultisample(c, glRenderbufferStorageMultisampleEXT); }

namespace {
// A query made before any context is current (cocos2d for Mac reads the GL's strings and limits as its director
// starts, before its view first draws) is answered by the context of the application's OpenGL view, made current
// as the AppKit of 10.6 would have had it by then.
NSOpenGLView *findOpenGLView(NSView *view) {
    if ([view isKindOfClass:[NSOpenGLView class]]) return (NSOpenGLView *)view;
    for (NSView *sub in view.subviews)
        if (NSOpenGLView *found = findOpenGLView(sub)) return found;
    return nil;
}
void ensureCurrentContext() {
    if (CGLGetCurrentContext()) return;
    if (!NSApp) return;
    // From the frame view: cocos2d-x for Mac takes its view out of the content view and puts it in the frame view
    // when it changes size, and its director asks glGetString(GL_VENDOR) meanwhile, sometimes while the window has no
    // content view (Video Games Quizzer). The frame view is then reached from the close button.
    for (NSWindow *window in NSApp.windows) {
        NSView *top = window.contentView.superview ?: window.contentView;
        if (!top)
            for (top = [window standardWindowButton:NSWindowCloseButton]; top.superview; top = top.superview) {}
        if (NSOpenGLView *view = findOpenGLView(top)) {
            [view.openGLContext makeCurrentContext];
            log("no context was current: made %s's current", object_getClassName(view));
            return;
        }
    }
}
// Every table GL call checks too: cocos2d for Mac sets its GL defaults (blending among them) before its view's
// context is current, and they were lost, leaving clear parts of sprites black.
const int kBeforeGLHook = (b32::setBeforeGLCall(ensureCurrentContext), 0);
}  // namespace
// openGLContext can be the program's method, and makeCurrentContext can call its code: not from inside the emulator.
b32::InHook b32::tryGLInHook(Call &) { return CGLGetCurrentContext() ? InHook::Serve : InHook::Leave; }
// void glTexImage2D(target, level, internal, width, height, border, format, type, pixels).
// B32_DUMP_TEXTURES=folder writes each level-0 upload there as it was handed over, widened to 8-bit RGBA, as
// <n>_<width>x<height>_<format>_<type>.png: whether a texture is wrong before or after the GL.
namespace {
void dumpTexture(GLsizei width, GLsizei height, GLenum format, GLenum type, const void *data) {
    static const char *folder = getenv("B32_DUMP_TEXTURES");
    static int count = 0;
    if (!folder || !data || width <= 0 || height <= 0) return;
    std::vector<uint8_t> rgba(size_t(width) * size_t(height) * 4);
    const uint8_t *b = static_cast<const uint8_t *>(data);
    const uint16_t *s = static_cast<const uint16_t *>(data);
    for (size_t i = 0; i < size_t(width) * size_t(height); i++) {
        uint8_t *o = &rgba[i * 4];
        if ((type == GL_UNSIGNED_BYTE || type == GL_UNSIGNED_INT_8_8_8_8_REV) && format == GL_RGBA) std::memcpy(o, b + i * 4, 4);
        else if (type == GL_UNSIGNED_BYTE && format == GL_RGB) o[0] = b[i * 3], o[1] = b[i * 3 + 1], o[2] = b[i * 3 + 2], o[3] = 255;
        else if (type == GL_UNSIGNED_BYTE && format == GL_BGR) o[0] = b[i * 3 + 2], o[1] = b[i * 3 + 1], o[2] = b[i * 3], o[3] = 255;
        else if (type == GL_UNSIGNED_BYTE && format == GL_ALPHA) o[0] = o[1] = o[2] = 255, o[3] = b[i];
        else if (type == GL_UNSIGNED_BYTE && format == GL_LUMINANCE) o[0] = o[1] = o[2] = b[i], o[3] = 255;
        else if (type == GL_UNSIGNED_SHORT_4_4_4_4) o[0] = uint8_t((s[i] >> 12 & 15) * 17), o[1] = uint8_t((s[i] >> 8 & 15) * 17), o[2] = uint8_t((s[i] >> 4 & 15) * 17), o[3] = uint8_t((s[i] & 15) * 17);
        else if (type == GL_UNSIGNED_SHORT_5_5_5_1) o[0] = uint8_t((s[i] >> 11 & 31) * 255 / 31), o[1] = uint8_t((s[i] >> 6 & 31) * 255 / 31), o[2] = uint8_t((s[i] >> 1 & 31) * 255 / 31), o[3] = (s[i] & 1) ? 255 : 0;
        else if (type == GL_UNSIGNED_SHORT_5_6_5) o[0] = uint8_t((s[i] >> 11 & 31) * 255 / 31), o[1] = uint8_t((s[i] >> 5 & 63) * 255 / 63), o[2] = uint8_t((s[i] & 31) * 255 / 31), o[3] = 255;
        else if (format == GL_BGRA && (type == GL_UNSIGNED_INT_8_8_8_8_REV || type == GL_UNSIGNED_BYTE)) o[0] = b[i * 4 + 2], o[1] = b[i * 4 + 1], o[2] = b[i * 4], o[3] = b[i * 4 + 3];
        else if (format == GL_BGRA && type == GL_UNSIGNED_SHORT_1_5_5_5_REV) o[0] = uint8_t((s[i] >> 10 & 31) * 255 / 31), o[1] = uint8_t((s[i] >> 5 & 31) * 255 / 31), o[2] = uint8_t((s[i] & 31) * 255 / 31), o[3] = (s[i] & 0x8000) ? 255 : 0;
        else {
            log("texture dump: format 0x%04x type 0x%04x not written", format, type);
            return;
        }
    }
    unsigned char *planes[1] = {rgba.data()};
    NSBitmapImageRep *rep = [[[NSBitmapImageRep alloc] initWithBitmapDataPlanes:planes pixelsWide:width pixelsHigh:height
        bitsPerSample:8 samplesPerPixel:4 hasAlpha:YES isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace
        bitmapFormat:NSBitmapFormatAlphaNonpremultiplied bytesPerRow:width * 4 bitsPerPixel:32] autorelease];
    NSString *path = [NSString stringWithFormat:@"%s/%03d_%dx%d_%04x_%04x.png", folder, count++, width, height, format, type];
    NSData *png = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
    NSError *error = nil;
    if (![png writeToFile:path options:0 error:&error]) log("texture dump to %s failed: %s", path.UTF8String, error.localizedDescription.UTF8String ?: "no PNG");
}
}  // namespace
// The pixels of a texture call: with a buffer bound for them (GL_PIXEL_UNPACK_BUFFER, or GL_PIXEL_PACK_BUFFER for a read) the number is an offset in that buffer. As addresses
// the offsets of the smaller sizes of a texture gave an incomplete, white one (iScreensaver Designer's stage).
static void *pixelsAt(Call &c, GuestAddr pixels, GLenum binding = GL_PIXEL_UNPACK_BUFFER_BINDING) {
    GLint buffer = 0;
    glGetIntegerv(binding, &buffer);
    return buffer ? reinterpret_cast<void *>(uintptr_t(pixels)) : pixels ? c.mem.ptr<void>(pixels) : nullptr;
}
B32_THUNK(_glTexImage1D) {
    GLenum target = c.args.u32();
    GLint level = c.args.i32(), internal = c.args.i32(), width = c.args.i32(), border = c.args.i32();
    GLenum format = c.args.u32(), type = c.args.u32();
    glTexImage1D(target, level, internal, width, border, format, type, pixelsAt(c, c.args.ptr()));
}
B32_THUNK(_glTexImage3D) {
    GLenum target = c.args.u32();
    GLint level = c.args.i32(), internal = c.args.i32(), width = c.args.i32(), height = c.args.i32(), depth = c.args.i32(), border = c.args.i32();
    GLenum format = c.args.u32(), type = c.args.u32();
    glTexImage3D(target, level, internal, width, height, depth, border, format, type, pixelsAt(c, c.args.ptr()));
}
B32_THUNK(_glTexSubImage1D) {
    GLenum target = c.args.u32();
    GLint level = c.args.i32(), x = c.args.i32(), width = c.args.i32();
    GLenum format = c.args.u32(), type = c.args.u32();
    glTexSubImage1D(target, level, x, width, format, type, pixelsAt(c, c.args.ptr()));
}
B32_THUNK(_glTexSubImage2D) {
    GLenum target = c.args.u32();
    GLint level = c.args.i32(), x = c.args.i32(), y = c.args.i32(), width = c.args.i32(), height = c.args.i32();
    GLenum format = c.args.u32(), type = c.args.u32();
    glTexSubImage2D(target, level, x, y, width, height, format, type, pixelsAt(c, c.args.ptr()));
}
B32_THUNK(_glTexSubImage3D) {
    GLenum target = c.args.u32();
    GLint level = c.args.i32(), x = c.args.i32(), y = c.args.i32(), z = c.args.i32(), width = c.args.i32(), height = c.args.i32(), depth = c.args.i32();
    GLenum format = c.args.u32(), type = c.args.u32();
    glTexSubImage3D(target, level, x, y, z, width, height, depth, format, type, pixelsAt(c, c.args.ptr()));
}
static void compressedImage(Call &c) {
    GLenum target = c.args.u32();
    GLint level = c.args.i32();
    GLenum internal = c.args.u32();
    GLint width = c.args.i32(), height = c.args.i32(), border = c.args.i32(), size = c.args.i32();
    glCompressedTexImage2D(target, level, internal, width, height, border, size, pixelsAt(c, c.args.ptr()));
}
static void compressedSubImage(Call &c) {
    GLenum target = c.args.u32();
    GLint level = c.args.i32(), x = c.args.i32(), y = c.args.i32(), width = c.args.i32(), height = c.args.i32();
    GLenum format = c.args.u32();
    GLint size = c.args.i32();
    glCompressedTexSubImage2D(target, level, x, y, width, height, format, size, pixelsAt(c, c.args.ptr()));
}
B32_THUNK(_glCompressedTexImage2D) { compressedImage(c); }
B32_THUNK(_glCompressedTexImage2DARB) { compressedImage(c); }
B32_THUNK(_glCompressedTexSubImage2D) { compressedSubImage(c); }
B32_THUNK(_glCompressedTexSubImage2DARB) { compressedSubImage(c); }
B32_THUNK(_glGetTexImage) {
    GLenum target = c.args.u32();
    GLint level = c.args.i32();
    GLenum format = c.args.u32(), type = c.args.u32();
    glGetTexImage(target, level, format, type, pixelsAt(c, c.args.ptr(), GL_PIXEL_PACK_BUFFER_BINDING));
}
B32_THUNK(_glTexImage2D) {
    GLenum target = c.args.u32();
    GLint level = c.args.i32(), internal = c.args.i32();
    GLsizei width = c.args.i32(), height = c.args.i32();
    GLint border = c.args.i32();
    GLenum format = c.args.u32(), type = c.args.u32();
    GuestAddr pixels = c.args.ptr();
    const void *data = pixelsAt(c, pixels);
    static const bool trace = getenv("B32_TRACE_TEXIMAGE") != nullptr;
    if (trace) log("glTexImage2D target 0x%x level %d internal 0x%x %dx%d format 0x%x type 0x%x pixels 0x%08x", target, level, internal, width, height, format, type, pixels);
    if (level == 0 && data && data == c.mem.ptr<void>(pixels)) dumpTexture(width, height, format, type, data);
    glTexImage2D(target, level, internal, width, height, border, format, type, data);
}
// const GLubyte *glGetString(GLenum): copied into guest memory once per name.
B32_THUNK(_glGetString) {
    ensureCurrentContext();
    GLenum name = c.args.u32();
    static std::unordered_map<GLenum, GuestAddr> strings;
    auto it = strings.find(name);
    if (it != strings.end()) {
        c.ret(it->second);
        return;
    }
    const char *s = reinterpret_cast<const char *>(glGetString(name));
    if (!s) {
        c.ret(0);
        return;
    }
    GuestAddr copy = c.rt.internString(s);
    strings[name] = copy;
    c.ret(copy);
}

// const GLubyte *glGetStringi(GLenum name, GLuint index): the host's (OpenGL 3, so looked up by name: the SDK's gl.h
// doesn't declare it), each answer copied into guest memory once. Unity 5 players on a core context list the
// extensions so; without it they called 0 and aborted ("Receiving unhandled NULL exception": PAC-MAN 256).
B32_THUNK(_glGetStringi) {
    ensureCurrentContext();
    GLenum name = c.args.u32();
    GLuint index = c.args.u32();
    using Fn = const GLubyte *(*)(GLenum, GLuint);
    static auto getStringi = reinterpret_cast<Fn>(dlsym(RTLD_DEFAULT, "glGetStringi"));
    static std::map<std::pair<GLenum, GLuint>, GuestAddr> strings;
    auto key = std::make_pair(name, index);
    if (auto it = strings.find(key); it != strings.end()) return c.ret(it->second);
    const char *s = getStringi ? reinterpret_cast<const char *>(getStringi(name, index)) : nullptr;
    if (!s) return c.ret(0);
    GuestAddr copy = c.rt.internString(s);
    strings[key] = copy;
    c.ret(copy);
}

// The ARB and ATI names of calls that became core, which the host's OpenGL still exports but the SDK's
// headers (and so the generated table) no longer declare. Doom 3 looks them up by name.
const CFunction kExtensionNames[] = {
    {"glActiveTextureARB", "v:u"}, {"glClientActiveTextureARB", "v:u"}, {"glMultiTexCoord2fARB", "v:uff"},
    {"glMultiTexCoord2fvARB", "v:up"}, {"glCompressedTexImage2DARB", "v:uiuiiiip"},
    {"glGetCompressedTexImageARB", "v:uip"}, {"glBindBufferARB", "v:uu"}, {"glBufferDataARB", "v:uzpu"},
    {"glBufferSubDataARB", "v:uzzp"}, {"glDeleteBuffersARB", "v:ip"}, {"glGenBuffersARB", "v:ip"},
    {"glGetBufferParameterivARB", "v:uup"}, {"glGetBufferSubDataARB", "v:uzzp"}, {"glIsBufferARB", "B:u"},
    {"glUnmapBufferARB", "B:u"}, {"glVertexAttribPointerARB", "v:uiuuia"}, {"glEnableVertexAttribArrayARB", "v:u"},
    {"glDisableVertexAttribArrayARB", "v:u"}, {"glStencilOpSeparateATI", "v:uuuu"},
    {"glStencilFuncSeparateATI", "v:uuiu"},
};

// GLU, which the host's OpenGL.framework still exports (pyglet asks gluGetString for each context: gw0rp).
const CFunction kGLU[] = {
    {"gluGetString", "s:u"}, {"gluErrorString", "s:u"}, {"gluOrtho2D", "v:dddd"}, {"gluPerspective", "v:dddd"},
    {"gluLookAt", "v:ddddddddd"}, {"gluBuild2DMipmaps", "i:uiiiuup"}, {"gluScaleImage", "i:uiiupiiup"},
    {"gluProject", "i:dddpppppp"}, {"gluUnProject", "i:dddpppppp"},
    // void gluPickMatrix(x, y, delX, delY, GLint viewport[4]) (glu.h): Leaving Home picks what is clicked so.
    {"gluPickMatrix", "v:ddddp"},
    // Quadrics (glu.h, 10.4u): the GLUquadric is the host's, a handle in the guest.
    {"gluNewQuadric", "h:"}, {"gluDeleteQuadric", "v:h"}, {"gluQuadricNormals", "v:hu"},
    {"gluQuadricOrientation", "v:hu"}, {"gluQuadricTexture", "v:hC"}, {"gluQuadricDrawStyle", "v:hu"},
    {"gluSphere", "v:hdii"}, {"gluCylinder", "v:hdddii"}, {"gluDisk", "v:hddii"}, {"gluPartialDisk", "v:hddiidd"},
};

namespace {
void present(NSOpenGLContext *context);  // below
void updateForNewSize(NSOpenGLContext *context);
}
// Whether the back buffer of a double-buffered format keeps its picture after a swap (NSOpenGLPFABackingStore), as it did in a
// window on the Macs of the time. GameMaker 7's runner draws a message box once and then one letter more each frame. With
// two buffers in turn each had half of the letters (RunMan). The copy after each swap costs some 0.6 ms a frame
// (Fairy Cubes, 540 frames a second without and 410 with it). Only that runner has it, as no other program here has
// needed it. The runner has gamedata.dat and archive.dat beside the program. B32_GL_KEEP_BACK=1 or 0 sets it for any.
namespace b32::gl {
bool keepsBackBuffer() {
    static const bool keep = [] {
        if (const char *setting = getenv("B32_GL_KEEP_BACK")) return strcmp(setting, "0") != 0;
        NSString *folder = NSBundle.mainBundle.executablePath.stringByDeletingLastPathComponent;
        for (NSString *name in @[ @"gamedata.dat", @"archive.dat" ])
            if (![NSFileManager.defaultManager fileExistsAtPath:[folder stringByAppendingPathComponent:name]]) return false;
        log("GameMaker 7's runner: the back buffer keeps its picture after a swap");
        return true;
    }();
    return keep;
}
}  // namespace b32::gl
// Single buffering. A single-buffered context's picture doesn't reach a layer-backed view, which every view is now. A
// format with no double buffer in the guest's list, and +[NSOpenGLView defaultPixelFormat], which a view made without a
// format has too and which is single-buffered today, are double-buffered here with the back buffer kept after a swap
// (NSOpenGLPFABackingStore). On a context of such a format glFlush and glFinish show the picture, as drawing in the front
// buffer did. Jigsaw Boom's title was drawn and never seen, and Light Hero (GameMaker's YYGLView) ends its frames with
// glFinish.
namespace {
std::mutex singleLock;
std::unordered_set<CGLPixelFormatObj> singleFormats;
void rememberSingle(NSOpenGLPixelFormat *format) {
    if (!format) return;
    CGLRetainPixelFormat(format.CGLPixelFormatObj);  // kept, so that no other format has its address
    std::lock_guard guard(singleLock);
    singleFormats.insert(format.CGLPixelFormatObj);
}
NSOpenGLPixelFormat *shownDefaultFormat() {
    static NSOpenGLPixelFormat *format = [] {
        const NSOpenGLPixelFormatAttribute attributes[] = {NSOpenGLPFADoubleBuffer, NSOpenGLPFABackingStore,
                                                           NSOpenGLPFAColorSize, 32, NSOpenGLPFAAlphaSize, 8, 0};
        NSOpenGLPixelFormat *made = [[NSOpenGLPixelFormat alloc] initWithAttributes:attributes];
        rememberSingle(made);
        return made;
    }();
    return format;
}
const bool defaultFormatReplaced = [] {
    Method method = class_getClassMethod(NSOpenGLView.class, @selector(defaultPixelFormat));
    if (method) method_setImplementation(method, imp_implementationWithBlock(^(id) { return shownDefaultFormat(); }));
    return method != nullptr;
}();
NSOpenGLContext *singleContext() {  // the current context, when the guest takes it for a single-buffered one
    {
        std::lock_guard guard(singleLock);
        if (singleFormats.empty()) return nil;
    }
    NSOpenGLContext *context = NSOpenGLContext.currentContext;
    if (!context) return nil;
    std::lock_guard guard(singleLock);
    return singleFormats.count(context.pixelFormat.CGLPixelFormatObj) ? context : nil;
}
// The front buffer such a program names is the back one here.
GLenum namedBuffer(GLenum buffer) {
    bool front = buffer == GL_FRONT || buffer == GL_FRONT_LEFT;
    return front && singleContext() ? GLenum(GL_BACK) : buffer;
}
void presentSingle() {
    NSOpenGLContext *context = singleContext();
    if (!context || !context.view) return;
    GLint framebuffer = 0;
    glGetIntegerv(GL_DRAW_FRAMEBUFFER_BINDING, &framebuffer);
    if (framebuffer == 0) present(context);
}
}  // namespace
// agl.mm's, which the PowerPC core has not.
__attribute__((weak)) void b32::appkit::copyOffScreen() {}
B32_THUNK(_glFlush) {
    glFlush();
    b32::appkit::copyOffScreen();
    presentSingle();
    updateForNewSize(NSOpenGLContext.currentContext);
}
B32_THUNK(_glFinish) {
    glFinish();
    b32::appkit::copyOffScreen();
    presentSingle();
}
B32_THUNK(_glDrawBuffer) {
    uint32_t buffer = c.args.u32();
    if (buffer == GL_NONE) buffersSetToNone = true;
    glDrawBuffer(namedBuffer(buffer));
}
B32_THUNK(_glReadBuffer) {
    uint32_t buffer = c.args.u32();
    if (buffer == GL_NONE) buffersSetToNone = true;
    glReadBuffer(namedBuffer(buffer));
}
// void glSwapAPPLE(void): the current context's swap, as CGLFlushDrawable shows it. Today's glSwapAPPLE shows nothing for a
// view's context (Jigsaw Boom's window stayed black).
B32_THUNK(_glSwapAPPLE) {
    if (NSOpenGLContext *context = NSOpenGLContext.currentContext) present(context);
    else if (CGLContextObj current = CGLGetCurrentContext()) CGLFlushDrawable(current);
}
B32_C_FUNCTIONS(kFunctions, library);
B32_C_FUNCTIONS(kGLU, library);
B32_C_FUNCTIONS(kExtensionNames, library);
B32_C_FUNCTIONS(kCGL, library);

// Methods handing out a context or pixel format as a raw pointer.
// The same record as CGLGetCurrentContext's (agl.mm): Boxer's -[BXGLRenderingView prepareOpenGL] calls GL through
// CGLMacro.h on [[self openGLContext] CGLContextObj], and read address 1, the bare handle (Earthworm Jim 2, Savage
// Empire, Martian Dreams). CGL's calls take the record as they take the handle (cglFromGuest).
B32_OVERRIDE("CGLContextObj") { o.c.ret(b32::appkit::guestCGLRecord(o.c, (NSOpenGLContext *)o.receiver)); }
B32_OVERRIDE("CGLPixelFormatObj") { o.c.ret(hostHandle([(NSOpenGLPixelFormat *)o.receiver CGLPixelFormatObj])); }

// -[NSOpenGLPixelFormat initWithAttributes:]: the list is read in the guest's byte order (the host would read a
// big-endian guest's words swapped, and refuse them: Rocky The Monkey's "Unable to create shared GL context"), and
// attributes today's macOS no longer takes are left out: full screen, off screen, the screen mask (the guest's
// display numbers), and the rest removed by 10.9 (window, robust, MP safe, multi-screen, compliant, single
// renderer, pixel buffers, stereo).
// B32_TRACE_GL_READ=N:file: at the guest's Nth -[NSOpenGLContext flushBuffer], the back buffer as the guest left it
// (the viewport's size, RGBA rows from the bottom, after a 16-byte header: "B32R", width, height, 0) is written to the
// file before the flush: whether a black window is the guest's drawing or what becomes of it (Clandestiny).
namespace {
bool readingGL(id receiver) {
    static const bool on = getenv("B32_TRACE_GL_READ") != nullptr;
    return on && [receiver isKindOfClass:NSOpenGLContext.class];
}
}  // namespace
B32_OVERRIDE_WHEN(readingGL, "flushBuffer") {
    static std::atomic<long> count{0};
    const char *spec = getenv("B32_TRACE_GL_READ");
    char *rest = nullptr;
    long at = strtol(spec, &rest, 0);
    if (++count == at && rest && *rest == ':') {
        GLint viewport[4] = {};
        glGetIntegerv(GL_VIEWPORT, viewport);
        GLint width = viewport[2], height = viewport[3];
        std::vector<uint8_t> pixels(size_t(std::max(width, 0)) * size_t(std::max(height, 0)) * 4);
        glReadBuffer(GL_BACK);
        glReadPixels(viewport[0], viewport[1], width, height, GL_RGBA, GL_UNSIGNED_BYTE, pixels.data());
        if (FILE *out = fopen(rest + 1, "wb")) {
            uint32_t header[4] = {0x52323342, uint32_t(width), uint32_t(height), 0};
            fwrite(header, 1, sizeof header, out);
            fwrite(pixels.data(), 1, pixels.size(), out);
            fclose(out);
            log("B32_TRACE_GL_READ: flush %ld, %dx%d at %d,%d, error 0x%x, written to %s", at, width, height, viewport[0],
                viewport[1], glGetError(), rest + 1);
            // Read off the main thread, which may be waiting on this context's lock: for the trace only.
            NSView *view = ((NSOpenGLContext *)o.receiver).view;
            NSRect frame = view.frame, inWindow = [view convertRect:view.bounds toView:nil];
            BOOL hidden = view.isHiddenOrHasHiddenAncestor;
            log("B32_TRACE_GL_READ: the context's view %s %p, frame %.0f,%.0f %.0fx%.0f, in its window %.0f,%.0f %.0fx%.0f%s",
                view ? object_getClassName(view) : "(none)", (void *)view, frame.origin.x, frame.origin.y, frame.size.width,
                frame.size.height, inWindow.origin.x, inWindow.origin.y, inWindow.size.width, inWindow.size.height,
                hidden ? ", hidden" : "");
        }
    }
    [(NSOpenGLContext *)o.receiver flushBuffer];
}
namespace {
bool isPixelFormat(id receiver) { return [receiver isKindOfClass:NSOpenGLPixelFormat.class]; }
}  // namespace
B32_OVERRIDE_WHEN(isPixelFormat, "initWithAttributes:") {
    GuestAddr list = o.args.ptr();
    // Attributes followed by a value (NSOpenGL.h).
    static const std::set<uint32_t> withValue = {7, 8, 11, 12, 13, 14, 55, 56, 70, 84, 99, 128};
    static const std::set<uint32_t> dropped = {6, 53, 54, 71, 75, 78, 80, 81, 83, 84, 90, 91};
    std::vector<NSOpenGLPixelFormatAttribute> out;
    for (uint32_t i = 0; list && i < 256; i++) {
        uint32_t attribute = o.c.mem.read<uint32_t>(list + i * 4);
        if (!attribute) break;
        bool hasValue = withValue.count(attribute);
        uint32_t value = hasValue ? o.c.mem.read<uint32_t>(list + ++i * 4) : 0;
        if (dropped.count(attribute)) continue;
        out.push_back(attribute);
        if (hasValue) out.push_back(value);
    }
    // Single-buffered: see presentSingle above. A renderer for no window (90, 96 and 97: a pixel buffer, a compute
    // renderer) is left as it is.
    bool single = true;
    for (size_t i = 0; i < out.size(); i += withValue.count(out[i]) ? 2 : 1)
        if (out[i] == NSOpenGLPFADoubleBuffer || out[i] == 90 || out[i] == 96 || out[i] == 97) single = false;
    if (single) out.insert(out.begin(), {NSOpenGLPFADoubleBuffer, NSOpenGLPFABackingStore});
    else if (b32::gl::keepsBackBuffer() && std::find(out.begin(), out.end(), NSOpenGLPixelFormatAttribute(NSOpenGLPFADoubleBuffer)) != out.end())
        out.insert(out.begin(), NSOpenGLPFABackingStore);
    out.push_back(0);
    NSOpenGLPixelFormat *format = [(NSOpenGLPixelFormat *)o.receiver initWithAttributes:out.data()];
    if (single && format) rememberSingle(format);
    if (!format) {
        std::string text;
        for (size_t i = 0; i + 1 < out.size(); i++) text += (i ? " " : "") + std::to_string(out[i]);
        log("NSOpenGLPixelFormat refused the guest's attributes (as sent: %s)", text.c_str());
    }
    o.c.ret(o.bridge.toGuest(format));
}

// -[NSOpenGLContext initWithFormat:shareContext:]: a context sharing with another whose format today's macOS won't
// pair with this one is made again with the other's own format, which shares by construction, and the change logged.
// Sam & Max Season 3 makes its full-screen context so (full screen and the screen mask left out of its format above,
// 24-bit colour and depth, double buffered, accelerated), sharing its view's: refused, it went on with no window.
namespace {
bool isNewOpenGLContext(id receiver) { return [receiver isKindOfClass:[NSOpenGLContext class]]; }
}  // namespace
// A guest subclass's [super initWithFormat:shareContext:] comes here too (Warlock's Gauntlet), and goes on to the
// host method found from its host superclass, not through the receiver, whose class sends it back to the guest.
B32_OVERRIDE_WHEN_SUPER(isNewOpenGLContext, "initWithFormat:shareContext:") {
    NSOpenGLPixelFormat *format = o.bridge.toHost(o.args.ptr());
    NSOpenGLContext *share = o.bridge.toHost(o.args.ptr());
    Class cls = object_getClass(o.receiver);
    using Init = id (*)(id, SEL, NSOpenGLPixelFormat *, NSOpenGLContext *);
    Init init = (Init)class_getMethodImplementation(o.superClass ? o.superClass : cls, o.sel);
    NSOpenGLContext *context = init(o.receiver, o.sel, format, share);
    if (!context && share && share.pixelFormat && share.pixelFormat != format) {
        // The receiver is gone once init refused: a new one of its class, made through the same method.
        context = init([cls alloc], o.sel, share.pixelFormat, share);
        log("NSOpenGLContext: refused with its format and a share context; %s with the share context's format",
            context ? "made" : "refused too");
    }
    o.c.ret(o.bridge.toGuest(context));
}

// Today's compiler refuses a #define of a name starting GL_, which old ones
// took and ES-derived shaders do ("#ifndef GL_ES / #define GL_ES 0"), and it
// also refuses an undefined name in #if. So each such name is renamed throughout.
namespace {
std::string withoutReservedDefines(std::string source) {
    // Old compilers also ignored stray text after an #endif ("#endif]").
    static const std::regex strayAfterEndif("^([ \\t]*#[ \\t]*endif)\\b.*$", std::regex::multiline);
    source = std::regex_replace(source, strayAfterEndif, "$1");
    static const std::regex define("#[ \\t]*define[ \\t]+(GL_\\w+)");
    std::vector<std::string> names;
    for (std::sregex_iterator it(source.begin(), source.end(), define), end; it != end; ++it) names.push_back((*it)[1].str());
    for (const std::string &name : names) source = std::regex_replace(source, std::regex("\\b" + name + "\\b"), "B32_" + name);
    return source;
}
}  // namespace

// void glShaderSource(GLuint, GLsizei count, const GLchar **strings, const GLint *lengths)
B32_THUNK(_glShaderSource) {
    GLuint shader = c.args.u32();
    GLsizei count = c.args.i32();
    GuestAddr strings = c.args.ptr(), lengths = c.args.ptr();
    std::string source;
    for (GLsizei i = 0; i < count; i++) {
        GuestAddr text = c.mem.read<uint32_t>(strings + uint32_t(i) * 4);
        int32_t length = lengths ? c.mem.read<int32_t>(lengths + uint32_t(i) * 4) : -1;
        source += length < 0 ? std::string(c.mem.cstr(text)) : std::string(c.mem.ptr<char>(text), size_t(length));
    }
    source = withoutReservedDefines(std::move(source));
    b32::gl::retinaShaderSource(shader, source);
    // A shader naming no version is GLSL 1.10, which today's compiler holds to: a uniform given a value where it's
    // declared ("uniform bool base_only = false;", Sam & Max Season 3) is refused, as 1.20 first allowed it. The
    // Mac drivers of the time took it, so such a shader is compiled as 1.20, otherwise the same language.
    static const std::regex uniformInitializer("\\buniform\\s[^;]*=");
    if (source.find("#version") == std::string::npos && std::regex_search(source, uniformInitializer))
        source = "#version 120\n" + source;
    // texture2DLod and its kin in a fragment shader: the Mac drivers of the time took them as they are, today's
    // compiler only with GL_ARB_shader_texture_lod enabled ("Invalid call of undeclared identifier
    // 'texture2DLod'": Hector). The directive goes after any #version line, which must come first.
    GLint type = 0;
    glGetShaderiv(shader, GL_SHADER_TYPE, &type);
    static const std::regex lodCall("\\b(texture2DLod|texture2DProjLod|textureCubeLod)\\s*\\(");
    if (type == GL_FRAGMENT_SHADER && source.find("GL_ARB_shader_texture_lod") == std::string::npos &&
        std::regex_search(source, lodCall)) {
        size_t at = 0;
        size_t version = source.find("#version");
        if (version != std::string::npos) {
            size_t end = source.find('\n', version);
            at = end == std::string::npos ? source.size() : end + 1;
        }
        source.insert(at, "#extension GL_ARB_shader_texture_lod : enable\n");
    }
    const GLchar *pointer = source.c_str();
    glShaderSource(shader, 1, &pointer, nullptr);
}

namespace b32::gl {
void anaglyphBeforePresent();  // anaglyph.mm: ghost cancellation for red and blue anaglyph frames
}
// B32_GL_SNAPSHOT=path.png saves what the guest just presented, every 60th
// frame, and logs the frame count: a way to look at a game from a script.
namespace {
// B32_LOG_FPS=1: the presents of each five seconds, logged as a frame rate.
void countPresent() {
    static const bool enabled = getenv("B32_LOG_FPS") != nullptr;
    if (!enabled) return;
    static std::mutex lock;
    static auto start = std::chrono::steady_clock::now();
    static uint32_t frames = 0;
    std::lock_guard guard(lock);
    // Seconds since the process started, for the log lines: a load ends where the rate rises.
    static double began = [] {
        struct kinfo_proc info {};
        size_t size = sizeof info;
        int mib[4] = {CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()};
        if (sysctl(mib, 4, &info, &size, nullptr, 0) != 0) return 0.0;
        return double(info.kp_proc.p_starttime.tv_sec) + double(info.kp_proc.p_starttime.tv_usec) / 1e6;
    }();
    frames++;
    auto now = std::chrono::steady_clock::now();
    double seconds = std::chrono::duration<double>(now - start).count();
    if (seconds >= 5) {
        struct timeval tv;
        gettimeofday(&tv, nullptr);
        double at = began ? double(tv.tv_sec) + double(tv.tv_usec) / 1e6 - began : 0;
        // and the process's CPU time so far (user and system), which other programs running at once disturb
        // far less than the clock: a load's cost to compare between builds.
        struct rusage usage {};
        getrusage(RUSAGE_SELF, &usage);
        double cpu = double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) +
                     double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1e6;
        log("fps: %u frames in %.1f s, %.1f per second (at %.0f s, cpu %.1f s)", frames, seconds, frames / seconds, at, cpu);
        frames = 0;
        start = now;
    }
}
// B32_GL_SNAPSHOT_FRAMEBUFFERS=1, with B32_GL_SNAPSHOT: each of the guest's framebuffer objects (ids 1 to 255) is saved
// too, its first colour attachment as path-fbN.png with its size and format logged: a picture that comes out black
// on the screen (Back to the Future 105) is followed back through the passes that made it.
void snapshotFramebuffers(const char *path) {
    GLint draw = 0, read = 0, texture = 0, alignment = 4;
    glGetIntegerv(GL_DRAW_FRAMEBUFFER_BINDING, &draw);
    glGetIntegerv(GL_READ_FRAMEBUFFER_BINDING, &read);
    glGetIntegerv(GL_TEXTURE_BINDING_2D, &texture);
    glGetIntegerv(GL_PACK_ALIGNMENT, &alignment);
    glPixelStorei(GL_PACK_ALIGNMENT, 1);
    for (GLuint id = 1; id < 256; id++) {
        if (!glIsFramebuffer(id)) continue;
        glBindFramebuffer(GL_FRAMEBUFFER, id);
        GLint type = 0, name = 0, w = 0, h = 0, format = 0;
        glGetFramebufferAttachmentParameteriv(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_FRAMEBUFFER_ATTACHMENT_OBJECT_TYPE, &type);
        glGetFramebufferAttachmentParameteriv(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_FRAMEBUFFER_ATTACHMENT_OBJECT_NAME, &name);
        if (type == GL_TEXTURE) {
            glBindTexture(GL_TEXTURE_2D, GLuint(name));
            glGetTexLevelParameteriv(GL_TEXTURE_2D, 0, GL_TEXTURE_WIDTH, &w);
            glGetTexLevelParameteriv(GL_TEXTURE_2D, 0, GL_TEXTURE_HEIGHT, &h);
            glGetTexLevelParameteriv(GL_TEXTURE_2D, 0, GL_TEXTURE_INTERNAL_FORMAT, &format);
        } else if (type == GL_RENDERBUFFER) {
            glBindRenderbuffer(GL_RENDERBUFFER, GLuint(name));
            glGetRenderbufferParameteriv(GL_RENDERBUFFER, GL_RENDERBUFFER_WIDTH, &w);
            glGetRenderbufferParameteriv(GL_RENDERBUFFER, GL_RENDERBUFFER_HEIGHT, &h);
            glGetRenderbufferParameteriv(GL_RENDERBUFFER, GL_RENDERBUFFER_INTERNAL_FORMAT, &format);
        }
        GLenum status = glCheckFramebufferStatus(GL_FRAMEBUFFER);
        log("framebuffer %u: colour %s %d, %dx%d, format 0x%x, status 0x%x", id,
            type == GL_TEXTURE ? "texture" : type == GL_RENDERBUFFER ? "renderbuffer" : "none", name, w, h, format, status);
        if (w <= 0 || h <= 0 || w > 8192 || h > 8192 || status != GL_FRAMEBUFFER_COMPLETE) continue;
        std::vector<uint8_t> pixels(size_t(w) * h * 3);
        glReadBuffer(GL_COLOR_ATTACHMENT0);
        glReadPixels(0, 0, w, h, GL_RGB, GL_UNSIGNED_BYTE, pixels.data());
        NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:nullptr pixelsWide:w pixelsHigh:h bitsPerSample:8
            samplesPerPixel:3 hasAlpha:NO isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace bytesPerRow:w * 3 bitsPerPixel:24];
        for (int y = 0; y < h; y++) std::memcpy(rep.bitmapData + y * w * 3, pixels.data() + (h - 1 - y) * size_t(w) * 3, size_t(w) * 3);
        // and its alpha's range: a picture whose alpha is 0 throughout draws as nothing when blended by it (Robokill).
        std::vector<uint8_t> alpha(size_t(w) * h);
        glReadPixels(0, 0, w, h, GL_ALPHA, GL_UNSIGNED_BYTE, alpha.data());
        auto [low, high] = std::minmax_element(alpha.begin(), alpha.end());
        log("framebuffer %u: alpha %u to %u", id, *low, *high);
        NSString *file = [[@(path) stringByDeletingPathExtension] stringByAppendingFormat:@"-fb%u.png", id];
        [[rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}] writeToFile:file atomically:YES];
        [rep release];
    }
    glPixelStorei(GL_PACK_ALIGNMENT, alignment);
    glBindTexture(GL_TEXTURE_2D, GLuint(texture));
    glBindFramebuffer(GL_DRAW_FRAMEBUFFER, GLuint(draw));
    glBindFramebuffer(GL_READ_FRAMEBUFFER, GLuint(read));
    glReadBuffer(draw ? GL_COLOR_ATTACHMENT0 : GL_BACK);
}
void snapshotIfAsked() {
    static const char *path = getenv("B32_GL_SNAPSHOT");
    // B32_GL_SNAPSHOT_EVERY=n (default 60): a game that presents in pairs (a picture drawn offscreen, then shown) has
    // every even frame the same kind; an odd interval catches both.
    static const int every = getenv("B32_GL_SNAPSHOT_EVERY") ? std::max(1, atoi(getenv("B32_GL_SNAPSHOT_EVERY"))) : 60;
    static int frames = 0;
    if (!path || ++frames % every) return;
    GLint viewport[4];
    glGetIntegerv(GL_VIEWPORT, viewport);
    int w = viewport[2], h = viewport[3];
    // A context with a backing size of its own (a full-screen picture at the game's mode) is read whole.
    if (CGLContextObj cgl = CGLGetCurrentContext()) {
        GLint enabled = 0, size[2] = {0, 0};
        CGLIsEnabled(cgl, kCGLCESurfaceBackingSize, &enabled);
        if (enabled && CGLGetParameter(cgl, kCGLCPSurfaceBackingSize, size) == kCGLNoError && size[0] > 0 && size[1] > 0)
            w = size[0], h = size[1];
    }
    GLint binding = 0;
    glGetIntegerv(GL_FRAMEBUFFER_BINDING, &binding);
    NSOpenGLContext *current = [NSOpenGLContext currentContext];
    log("frame %d: viewport %dx%d, error 0x%x, framebuffer %d status 0x%x, context %p view %s window %p (visible %d, on screen %d, "
        "frame %s) application hidden %d, layer %p renderer %s", frames, w, h, glGetError(), binding,
        glCheckFramebufferStatus(GL_FRAMEBUFFER), current, object_getClassName(current.view), current.view.window,
        current.view.window.isVisible, current.view.window.isOnActiveSpace, NSStringFromRect(current.view.window.frame).UTF8String,
        NSApp.isHidden, current.view.layer, glGetString(GL_RENDERER));
    // Where the context's view sits, for a picture drawn and flushed that never shows: whether the view is hidden,
    // empty or out of its window's content.
    if (NSView *view = current.view; view && frames <= every)
        log("frame %d: view frame %s, in its window %s, hidden %d, superview %s, the window's content view %s, %lu subviews "
            "there", frames, NSStringFromRect(view.frame).UTF8String,
            NSStringFromRect([view convertRect:view.bounds toView:nil]).UTF8String, view.isHiddenOrHasHiddenAncestor,
            object_getClassName(view.superview), object_getClassName(view.window.contentView),
            (unsigned long)view.window.contentView.subviews.count);
    if (w <= 0 || h <= 0) return;
    // Opaque, as the screen shows it: what a game leaves in alpha (a glow's strength, nothing at all) isn't
    // part of the picture.
    NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:nullptr pixelsWide:w pixelsHigh:h bitsPerSample:8
        samplesPerPixel:3 hasAlpha:NO isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace bytesPerRow:w * 3 bitsPerPixel:24];
    std::vector<uint8_t> flipped(size_t(w) * h * 3);
    // What is presented is the window's own framebuffer, whatever the game has bound (Super Crate Box presents with
    // its offscreen one still bound).
    // The read buffer is the game's again afterwards, as the binding and the alignment are.
    GLint readBuffer = GL_BACK;
    glGetIntegerv(GL_READ_BUFFER, &readBuffer);
    if (binding) glBindFramebuffer(GL_FRAMEBUFFER, 0);
    glReadBuffer(GL_BACK);
    GLint alignment = 4;
    glGetIntegerv(GL_PACK_ALIGNMENT, &alignment);
    glPixelStorei(GL_PACK_ALIGNMENT, 1);
    glReadPixels(0, 0, w, h, GL_RGB, GL_UNSIGNED_BYTE, flipped.data());
    glPixelStorei(GL_PACK_ALIGNMENT, alignment);
    if (binding) glBindFramebuffer(GL_FRAMEBUFFER, GLuint(binding));
    glReadBuffer(GLenum(readBuffer));
    for (int y = 0; y < h; y++) std::memcpy(rep.bitmapData + y * w * 3, flipped.data() + (h - 1 - y) * w * 3, size_t(w) * 3);
    [[rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}] writeToFile:@(path) atomically:YES];
    [rep release];
    if (getenv("B32_GL_SNAPSHOT_FRAMEBUFFERS")) snapshotFramebuffers(path);
}
bool isOpenGLContext(id receiver) { return [receiver isKindOfClass:[NSOpenGLContext class]]; }
}  // namespace

namespace b32::gl {
// For the presents that don't come through here (AGL's).
void snapshotPresented() {
    anaglyphBeforePresent();
    countPresent();
    snapshotIfAsked();
}
}  // namespace b32::gl

// -[NSOpenGLContext cglContext]: Doom 3's own category, which reads the CGL context from the
// class's private _contextAuxiliary, as 10.3's NSOpenGLContext kept it.
B32_OVERRIDE_OVER_GUEST(isOpenGLContext, "cglContext") {
    o.c.ret(hostHandle([(NSOpenGLContext *)o.receiver CGLContextObj]));
}
// -[NSOpenGLView openGLContext]: the view's context is made current, when no other is, the first time the guest
// asks for it. Programs of 10.6's time (cocos2d for Mac's MacGLView) read the GL's limits straight after
// setting the view up, which the AppKit of then let them do; now the context is current only once the view
// draws, and glGetString answering NULL left every texture "invalid".
namespace {
bool isOpenGLView(id receiver) { return !object_isClass(receiver) && [receiver isKindOfClass:[NSOpenGLView class]]; }
}  // namespace
B32_OVERRIDE_WHEN_SUPER(isOpenGLView, "openGLContext") {
    // A guest subclass's own -openGLContext that sends it to super (Bejeweled 3's) gets NSOpenGLView's.
    NSOpenGLContext *context = o.superClass
        ? ((NSOpenGLContext * (*)(id, SEL))class_getMethodImplementation(o.superClass, o.sel))(o.receiver, o.sel)
        : [(NSOpenGLView *)o.receiver openGLContext];
    if (context && !NSOpenGLContext.currentContext) {
        [context makeCurrentContext];
        log("made the view's context %p current (thread %p)", context, NSThread.currentThread);
    }
    o.c.ret(o.bridge.toGuest(context));
}
// -[NSOpenGLContext setFullScreen], which does nothing since 10.7 (the context is left with no drawable, and every
// draw fails with GL_INVALID_FRAMEBUFFER_OPERATION: Telltale's games): the context draws into the full-screen view
// instead, as CGLSetFullScreen's does (core/appkit/agl.mm), at the size of the mode the game asked for.
B32_OVERRIDE_WHEN(isOpenGLContext, "setFullScreen") {
    NSOpenGLContext *context = (NSOpenGLContext *)o.receiver;
    int width = 0, height = 0;
    context.view = b32::appkit::carbonFullScreenView(width, height);
    GLint size[2] = {width, height};
    if (width > 0 && height > 0) {
        b32::gl::retinaSetBackingSize(context.CGLContextObj, size);
        CGLSetParameter(context.CGLContextObj, kCGLCPSurfaceBackingSize, size);
        CGLEnable(context.CGLContextObj, kCGLCESurfaceBackingSize);
    }
    [context update];
    log("-[NSOpenGLContext setFullScreen]: %d x %d", width, height);
}
// A context drawing in the window that stands for an emulated display mode (appkit::setEmulatedDisplayMode) draws
// at the mode's size, scaled to the window; any other gets its view's own size back. Done at -update and after
// -setView: (Destination Treasure Island sets its context's view once its window stands for the display, and never
// sends -update).
namespace {
void fitToEmulatedDisplay(NSOpenGLContext *context);
}
B32_OVERRIDE_WHEN_SUPER(isOpenGLContext, "setView:") {
    NSOpenGLContext *context = (NSOpenGLContext *)o.receiver;
    NSView *view = o.bridge.toHost(o.args.ptr());
    if (o.superClass)
        ((void (*)(id, SEL, id))class_getMethodImplementation(o.superClass, o.sel))(context, o.sel, view);
    else
        [context setView:view];
    fitToEmulatedDisplay(context);
}
B32_OVERRIDE_WHEN_SUPER(isOpenGLContext, "update") {
    NSOpenGLContext *context = (NSOpenGLContext *)o.receiver;
    // A guest subclass's -update that sends it to super (SDL 2.0.3's SDLOpenGLContext) gets NSOpenGLContext's.
    if (o.superClass)
        ((void (*)(id, SEL))class_getMethodImplementation(o.superClass, o.sel))(context, o.sel);
    else
        [context update];
    fitToEmulatedDisplay(context);
}
namespace {
void fitToEmulatedDisplay(NSOpenGLContext *context) {
    int width, height;
    bool emulated = context.view && context.view.window == b32::appkit::emulatedDisplayWindow() &&
                    b32::appkit::emulatedDisplaySize(width, height);
    static NSMapTable<NSOpenGLContext *, NSNumber *> *scaled = [[NSMapTable weakToStrongObjectsMapTable] retain];
    if (emulated) {
        GLint size[2] = {width, height};
        b32::gl::retinaSetBackingSize(context.CGLContextObj, size);
        CGLSetParameter(context.CGLContextObj, kCGLCPSurfaceBackingSize, size);
        CGLEnable(context.CGLContextObj, kCGLCESurfaceBackingSize);
        if (![scaled objectForKey:context]) log("context %p draws at %d x %d, scaled to its window", context, width, height);
        [scaled setObject:@YES forKey:context];
    } else if ([scaled objectForKey:context]) {
        CGLDisable(context.CGLContextObj, kCGLCESurfaceBackingSize);
        [scaled removeObjectForKey:context];
    }
}
}  // namespace
namespace {
// A view put in a window of another size with no -update from the program: AppKit updated the context of an
// NSOpenGLView itself, and a surface of the old size shows only its corner of the picture (To the Rescue! 2 puts its view
// of 1024 x 768 in a window the screen's size).
char surfaceSizeKey;
void updateForNewSize(NSOpenGLContext *context) {
    if (!context || !NSThread.isMainThread || !context.view) return;
    NSSize size = context.view.bounds.size;
    NSValue *last = objc_getAssociatedObject(context, &surfaceSizeKey);
    NSSize before = last ? last.sizeValue : NSZeroSize;
    if (last && NSEqualSizes(before, size)) return;
    objc_setAssociatedObject(context, &surfaceSizeKey, [NSValue valueWithSize:size], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (last) {
        log("a view of %g x %g is %g x %g now: its context updated", before.width, before.height, size.width, size.height);
        [context update];
        // The scissor box is the surface's size when the context first has one. Here that can be before the program
        // changes windows, and on a Mac it was at the first drawing: a box still of the old size follows the view.
        if (NSOpenGLContext.currentContext == context) {
            GLint box[4] = {};
            glGetIntegerv(GL_SCISSOR_BOX, box);
            for (int scale = 1; scale <= 2; scale++)
                if (!box[0] && !box[1] && box[2] == GLint(before.width) * scale && box[3] == GLint(before.height) * scale)
                    glScissor(0, 0, GLint(size.width) * scale, GLint(size.height) * scale);
        }
    }
}
void present(NSOpenGLContext *context) {
    b32::appkit::announceKeyWindowsOnce();
    b32::gl::anaglyphBeforePresent();
    countPresent();
    snapshotIfAsked();
    [context flushBuffer];
    updateForNewSize(context);
    // A view is layer-backed, and its context's picture reaches the screen through the layer, in a Core Animation
    // transaction. On a thread with no run loop nothing commits that transaction: eON's games draw and flush on the
    // thread of the Windows program, and the window stayed black (Velvet Assassin).
    if (!NSThread.isMainThread) [CATransaction flush];
    b32::gl::retinaAfterPresent();
}
}  // namespace
// A program that draws on the main thread and shows the picture from another thread, with no lock. Durak draws from a
// timer and calls -flushBuffer from its display link's thread. Apple's OpenGL runs on Metal now, and it ends the program
// when a swap comes in the middle of a draw ("A command encoder is already encoding to this command buffer"). Such a swap
// is made on the main thread, between two of its frames. The sign of such a program is a thread that swaps with no OpenGL
// call since its last swap, for a context the main thread has made current. A program that locks the context (cocos2d) is
// left alone.
namespace {
std::mutex swapsLock;
struct Swaps {
    bool onMain = false;   // the main thread has made the context current
    bool waiting = false;  // a swap is on its way to the main thread
};
std::unordered_map<const void *, Swaps> swaps;
bool swapOnMainThread(NSOpenGLContext *context) {
    if (NSThread.isMainThread) return false;
    static thread_local uint32_t callsAtLastSwap = 0;
    uint32_t calls = glCallsHere();
    bool drew = calls != callsAtLastSwap;
    callsAtLastSwap = calls;
    if (drew || b32::appkit::contextsLockedHere()) return false;
    {
        std::lock_guard<std::mutex> guard(swapsLock);
        Swaps &s = swaps[context];
        if (!s.onMain) return false;
        if (s.waiting) return true;
        s.waiting = true;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        [context makeCurrentContext];
        present(context);
        std::lock_guard<std::mutex> guard(swapsLock);
        swaps[context].waiting = false;
    });
    return true;
}
}  // namespace
B32_OVERRIDE_WHEN(isOpenGLContext, "makeCurrentContext") {
    auto *context = (NSOpenGLContext *)o.receiver;
    if (NSThread.isMainThread) {
        std::lock_guard<std::mutex> guard(swapsLock);
        swaps[context].onMain = true;
    }
    [context makeCurrentContext];
}
B32_OVERRIDE_WHEN(isOpenGLContext, "flushBuffer") {
    auto *context = (NSOpenGLContext *)o.receiver;
    if (!swapOnMainThread(context)) present(context);
}
B32_THUNK(_CGLFlushDrawable) {
    b32::appkit::announceKeyWindowsOnce();
    b32::gl::anaglyphBeforePresent();
    countPresent();
    snapshotIfAsked();
    CGLContextObj context = b32::appkit::cglFromGuest(c.args.u32());
    b32::appkit::showPendingFullScreen(context);
    c.ret(uint32_t(CGLFlushDrawable(context)));
    if (NSOpenGLContext *current = NSOpenGLContext.currentContext; current.CGLContextObj == context) updateForNewSize(current);
    b32::gl::retinaAfterPresent();
}

// B32_TRACE_SHADERS=1 logs each shader's source and compile log.
B32_THUNK(_glCompileShader) {
    GLuint shader = c.args.u32();
    glCompileShader(shader);
    static const bool trace = getenv("B32_TRACE_SHADERS") != nullptr;
    if (!trace) return;
    GLint status = 0, sourceLength = 0;
    glGetShaderiv(shader, GL_COMPILE_STATUS, &status);
    glGetShaderiv(shader, GL_SHADER_SOURCE_LENGTH, &sourceLength);
    std::string source(size_t(sourceLength) + 1, 0), info(4096, 0);
    glGetShaderSource(shader, sourceLength + 1, nullptr, source.data());
    glGetShaderInfoLog(shader, GLsizei(info.size()), nullptr, info.data());
    log("shader %u compiled %s\n%s\n--- log:\n%s", shader, status ? "ok" : "FAILED", source.c_str(), info.c_str());
}
// Unity 3's water reads the picture behind it, a color texture, with a shadow lookup: "TXP R0.xyz, R0, texture[4], SHADOW2D;".
// The drivers of the time gave the texture's color, and Apple Silicon's gives 0, so the water was black (Wake Up Clone). A
// comparison has one value, so a lookup written to several components is for a color, and becomes a plain 2D one.
namespace {
std::string withColorLookups(std::string text) {
    static const char kShadow[] = ", SHADOW2D";
    for (size_t at = text.find(kShadow); at != std::string::npos; at = text.find(kShadow, at + 1)) {
        size_t start = text.find_last_of(";\n", at);
        start = start == std::string::npos ? 0 : start + 1;
        const size_t dot = text.find('.', start), comma = text.find(',', start);
        if (dot == std::string::npos || dot > comma) continue;  // the whole register, which may be either
        size_t end = dot + 1;
        while (end < text.size() && std::strchr("xyzwrgba", text[end])) end++;
        if (end - dot - 1 < 2) continue;
        text.replace(at, sizeof kShadow - 1, ", 2D");
    }
    return text;
}
}  // namespace
// void glProgramStringARB(GLenum target, GLenum format, GLsizei len, const void *string): an assembly program; with
// B32_TRACE_SHADERS its text, and the GL's error position and message when it is refused.
B32_THUNK(_glProgramStringARB) {
    GLenum target = c.args.u32(), format = c.args.u32();
    GLsizei length = c.args.i32();
    GuestAddr text = c.args.ptr();
    if (std::string source(c.mem.ptr<char>(text), size_t(length)); source.find("SHADOW2D") != std::string::npos) {
        source = withColorLookups(std::move(source));
        glProgramStringARB(target, format, GLsizei(source.size()), source.data());
    } else {
        glProgramStringARB(target, format, length, c.mem.ptr<void>(text));
    }
    b32::gl::retinaProgramString(target, c.mem.ptr<char>(text), size_t(length));
    static const bool trace = getenv("B32_TRACE_SHADERS") != nullptr;
    if (!trace) return;
    GLint errorAt = -1, native = 0;
    glGetIntegerv(GL_PROGRAM_ERROR_POSITION_ARB, &errorAt);
    glGetProgramivARB(target, GL_PROGRAM_UNDER_NATIVE_LIMITS_ARB, &native);
    const char *message = reinterpret_cast<const char *>(glGetString(GL_PROGRAM_ERROR_STRING_ARB));
    log("ARB program 0x%x: error at %d, under native limits %d: %s\n%.*s", target, errorAt, native, message ? message : "",
        length, c.mem.ptr<char>(text));
}
// The ARB names for the same calls: on the Mac a GLhandleARB is the object's name, so a shader made with
// either set of calls takes the other's.
B32_THUNK(_glShaderSourceARB) { thunk__glShaderSource(c); }
B32_THUNK(_glCompileShaderARB) { thunk__glCompileShader(c); }

// void *glMapBuffer(GLenum target, GLenum access) returns host memory no guest pointer can reach, so the
// guest gets a shadow copy in its own memory, written back to the host's mapping by glUnmapBuffer (as
// glMapBufferOES is for the iOS guests, gles.mm). dim3 fills its model and map vertices this way.
namespace {
struct Mapping {
    void *host;
    GuestAddr shadow;
    uint32_t size;
};
// By buffer: the current context and the buffer bound to the target when it was mapped. A program may map several
// buffers of one target at once, binding each in turn (Unity 2.x maps every skinned mesh's vertex buffer, skins them
// on its threads, then unmaps them); kept by target, each map took the place of the one before, an unmap wrote the
// wrong buffer's vertices (some not yet skinned) and the others were never written back.
using MappingKey = std::pair<CGLContextObj, uint32_t>;
std::mutex mappingsLock;
std::map<MappingKey, Mapping> mappings;
GLenum bindingOf(GLenum target) {
    switch (target) {
    case GL_ARRAY_BUFFER: return GL_ARRAY_BUFFER_BINDING;
    case GL_ELEMENT_ARRAY_BUFFER: return GL_ELEMENT_ARRAY_BUFFER_BINDING;
    case GL_PIXEL_PACK_BUFFER: return GL_PIXEL_PACK_BUFFER_BINDING;
    case GL_PIXEL_UNPACK_BUFFER: return GL_PIXEL_UNPACK_BUFFER_BINDING;
    // OpenGL 3's, which the legacy headers leave out: uniform and transform feedback buffers, and the copy targets
    // (each its own binding's name).
    case 0x8A11: return 0x8A28;
    case 0x8C8E: return 0x8C8F;
    case 0x8F36: return 0x8F36;
    case 0x8F37: return 0x8F37;
    default: return 0;
    }
}
// The buffer now bound to the target (for a target with no binding to ask, the target itself, as before).
MappingKey mappingKey(GLenum target) {
    GLint name = 0;
    if (GLenum binding = bindingOf(target)) glGetIntegerv(binding, &name);
    return {CGLGetCurrentContext(), name ? uint32_t(name) : 0x80000000u | target};
}

void mapBuffer(Call &c, void *(*map)(GLenum, GLenum)) {
    uint32_t target = c.args.u32(), access = c.args.u32();
    void *host = map(target, access);
    GLint size = 0;
    if (host) glGetBufferParameteriv(target, GL_BUFFER_SIZE, &size);
    if (!host || size <= 0) {
        if (host) glUnmapBuffer(target);
        c.ret(0);
        return;
    }
    GuestAddr shadow = c.heap.alloc(uint32_t(size));
    // The guest may write only part of it; the rest keeps the buffer's contents.
    c.mem.copyIn(shadow, host, uint32_t(size));
    std::lock_guard guard(mappingsLock);
    mappings[mappingKey(target)] = {host, shadow, uint32_t(size)};
    c.ret(shadow);
}
void unmapBuffer(Call &c) {
    uint32_t target = c.args.u32();
    {
        std::lock_guard guard(mappingsLock);
        if (auto it = mappings.find(mappingKey(target)); it != mappings.end()) {
            std::memcpy(it->second.host, c.mem.ptr<void>(it->second.shadow), it->second.size);
            c.heap.free(it->second.shadow);
            mappings.erase(it);
        }
    }
    c.ret(glUnmapBuffer(target));
}
}  // namespace
B32_THUNK(_glMapBuffer) { mapBuffer(c, glMapBuffer); }
B32_THUNK(_glMapBufferARB) { mapBuffer(c, glMapBuffer); }
// void *glMapBufferRange(GLenum target, GLintptr offset, GLsizeiptr length, GLbitfield access): a shadow of the range,
// as glMapBuffer's (the host's call, OpenGL 3, looked up by name), written back by glUnmapBuffer, or a part at a time by
// glFlushMappedBufferRange(target, offset, length) when the range was mapped for explicit flushing. Unity 5 players
// map their dynamic vertex buffers so, and called 0 when it answered NULL (PAC-MAN 256).
namespace {
using MapRange = void *(*)(GLenum, intptr_t, intptr_t, GLbitfield);
using FlushRange = void (*)(GLenum, intptr_t, intptr_t);
MapRange hostMapBufferRange() {
    static auto fn = reinterpret_cast<MapRange>(dlsym(RTLD_DEFAULT, "glMapBufferRange"));
    return fn;
}
}  // namespace
B32_THUNK(_glMapBufferRange) {
    uint32_t target = c.args.u32();
    int32_t offset = c.args.i32(), length = c.args.i32();
    uint32_t access = c.args.u32();
    void *host = hostMapBufferRange() && length > 0 ? hostMapBufferRange()(target, offset, length, access) : nullptr;
    if (!host) return c.ret(0);
    GuestAddr shadow = c.heap.alloc(uint32_t(length));
    // What the guest doesn't write keeps the buffer's contents (or whatever the mapping holds, when it invalidates).
    c.mem.copyIn(shadow, host, uint32_t(length));
    std::lock_guard guard(mappingsLock);
    mappings[mappingKey(target)] = {host, shadow, uint32_t(length)};
    c.ret(shadow);
}
static void thunkFlushMappedBufferRange(Call &c) {
    uint32_t target = c.args.u32();
    int32_t offset = c.args.i32(), length = c.args.i32();
    {
        std::lock_guard guard(mappingsLock);
        if (auto it = mappings.find(mappingKey(target)); it != mappings.end() && offset >= 0 && length > 0 &&
                                              uint32_t(offset) + uint32_t(length) <= it->second.size)
            std::memcpy(static_cast<char *>(it->second.host) + offset, c.mem.ptr<char>(it->second.shadow + uint32_t(offset)), size_t(length));
    }
    static auto flush = reinterpret_cast<FlushRange>(dlsym(RTLD_DEFAULT, "glFlushMappedBufferRange"));
    if (flush) flush(target, offset, length);
}
// Sync objects (OpenGL 3.2), which the generated table leaves out (a GLsync is a pointer, the timeouts 64-bit): a
// GLsync is the host's sync object as a handle (CTable's hostHandle), the host's calls looked up by name. Unity 5
// players on a core context fence every frame (glFenceSync(GL_SYNC_GPU_COMMANDS_COMPLETE, 0): PAC-MAN 256 called 0).
namespace {
template <typename Fn> Fn glByName(const char *name) { return reinterpret_cast<Fn>(dlsym(RTLD_DEFAULT, name)); }
}  // namespace
// GLsync glFenceSync(GLenum condition, GLbitfield flags)
B32_THUNK(_glFenceSync) {
    uint32_t condition = c.args.u32(), flags = c.args.u32();
    static auto fn = glByName<void *(*)(GLenum, GLbitfield)>("glFenceSync");
    void *sync = fn ? fn(condition, flags) : nullptr;
    c.ret(sync ? hostHandle(sync) : 0);
}
// GLenum glClientWaitSync(GLsync, GLbitfield flags, GLuint64 timeout)
B32_THUNK(_glClientWaitSync) {
    void *sync = hostPointer(c.args.u32());
    uint32_t flags = c.args.u32();
    uint64_t timeout = c.args.u64();
    static auto fn = glByName<GLenum (*)(void *, GLbitfield, uint64_t)>("glClientWaitSync");
    c.ret(fn && sync ? fn(sync, flags, timeout) : 0x911D);  // GL_WAIT_FAILED with none
}
// void glWaitSync(GLsync, GLbitfield flags, GLuint64 timeout)
B32_THUNK(_glWaitSync) {
    void *sync = hostPointer(c.args.u32());
    uint32_t flags = c.args.u32();
    uint64_t timeout = c.args.u64();
    static auto fn = glByName<void (*)(void *, GLbitfield, uint64_t)>("glWaitSync");
    if (fn && sync) fn(sync, flags, timeout);
}
// void glDeleteSync(GLsync), GLboolean glIsSync(GLsync)
B32_THUNK(_glDeleteSync) {
    void *sync = hostPointer(c.args.u32());
    static auto fn = glByName<void (*)(void *)>("glDeleteSync");
    if (fn && sync) fn(sync);
}
B32_THUNK(_glIsSync) {
    void *sync = hostPointer(c.args.u32());
    static auto fn = glByName<GLboolean (*)(void *)>("glIsSync");
    c.ret(fn && sync ? fn(sync) : 0);
}
// void glGetSynciv(GLsync, GLenum pname, GLsizei bufSize, GLsizei *length, GLint *values)
B32_THUNK(_glGetSynciv) {
    void *sync = hostPointer(c.args.u32());
    uint32_t pname = c.args.u32();
    int32_t bufSize = c.args.i32();
    GuestAddr length = c.args.ptr(), values = c.args.ptr();
    static auto fn = glByName<void (*)(void *, GLenum, GLsizei, GLsizei *, GLint *)>("glGetSynciv");
    std::vector<GLint> got(size_t(std::max(bufSize, 0)) + 1);
    GLsizei n = 0;
    if (fn && sync && bufSize > 0) fn(sync, pname, bufSize, &n, got.data());
    if (length) c.mem.write<int32_t>(length, n);
    for (GLsizei i = 0; i < n && values; i++) c.mem.write<int32_t>(values + uint32_t(i) * 4, got[size_t(i)]);
}

// These take the generated table's place (it registers first in this file), so the shadow goes back first.
static void thunkUnmapBuffer(Call &c) { unmapBuffer(c); }
static int unmapRegistration = (ThunkRegistry::all()["_glUnmapBuffer"] = thunkUnmapBuffer,
                                ThunkRegistry::all()["_glUnmapBufferARB"] = thunkUnmapBuffer,
                                ThunkRegistry::all()["_glFlushMappedBufferRange"] = thunkFlushMappedBufferRange, 0);


// --- GLU's tessellator --------------------------------------------------------
// The host's tessellator does the work; what it hands back goes to the guest's callbacks (gluTessCallback), called on
// the guest's thread from inside gluTessEndPolygon. A vertex's data is the guest's pointer, passed through as it is.
// The coordinates given to gluTessVertex are copied, as the host reads them only at gluTessEndPolygon. A combine
// callback is given guest copies of the new point, the four neighbours' data and their weights, and the vertex data it
// makes is passed on (Sea Defender draws its shapes so).
#include <OpenGL/glu.h>
#include <deque>
namespace {
struct GuestTess {
    GLUtesselator *host = nullptr;
    std::map<GLenum, GuestAddr> callbacks;
    std::deque<std::array<GLdouble, 3>> points;  // gluTessVertex's coordinates, kept until the polygon ends
    GuestAddr polygonData = 0;
    Call *call = nullptr;  // the gluTessEndPolygon running the callbacks
    GuestAddr scratch = 0;  // the combine callback's arguments: coords[3] (24), data[4] (16), weight[4] (16), out (4)
};
std::mutex tessLock;
std::unordered_map<uint32_t, GuestTess *> tessellators;
uint32_t nextTess = 1;

GuestTess *tessOf(uint32_t id) {
    std::lock_guard guard(tessLock);
    auto it = tessellators.find(id);
    return it == tessellators.end() ? nullptr : it->second;
}
// The guest's callback for `which`, or for its _DATA form (which takes the polygon's data as its last argument).
void callGuest(GuestTess *t, GLenum which, GLenum withData, std::vector<uint32_t> args) {
    auto it = t->callbacks.find(withData);
    if (it != t->callbacks.end() && it->second) {
        args.push_back(t->polygonData);
        t->call->cpu.call(it->second, args);
        return;
    }
    it = t->callbacks.find(which);
    if (it != t->callbacks.end() && it->second) t->call->cpu.call(it->second, args);
}
void tessBegin(GLenum type, void *p) { callGuest(static_cast<GuestTess *>(p), GLU_TESS_BEGIN, GLU_TESS_BEGIN_DATA, {type}); }
void tessVertex(void *data, void *p) {
    callGuest(static_cast<GuestTess *>(p), GLU_TESS_VERTEX, GLU_TESS_VERTEX_DATA, {uint32_t(uintptr_t(data))});
}
void tessEnd(void *p) { callGuest(static_cast<GuestTess *>(p), GLU_TESS_END, GLU_TESS_END_DATA, {}); }
void tessError(GLenum error, void *p) { callGuest(static_cast<GuestTess *>(p), GLU_TESS_ERROR, GLU_TESS_ERROR_DATA, {error}); }
void tessEdgeFlag(GLboolean flag, void *p) {
    callGuest(static_cast<GuestTess *>(p), GLU_TESS_EDGE_FLAG, GLU_TESS_EDGE_FLAG_DATA, {uint32_t(flag)});
}
void tessCombine(GLdouble coords[3], void *data[4], GLfloat weight[4], void **out, void *p) {
    auto *t = static_cast<GuestTess *>(p);
    *out = nullptr;
    auto plain = t->callbacks.find(GLU_TESS_COMBINE), withData = t->callbacks.find(GLU_TESS_COMBINE_DATA);
    bool hasData = withData != t->callbacks.end() && withData->second;
    if (!hasData && (plain == t->callbacks.end() || !plain->second)) return;
    GuestMemory &mem = t->call->mem;
    if (!t->scratch) t->scratch = t->call->heap.calloc(1, 64);
    GuestAddr s = t->scratch;
    for (int i = 0; i < 3; i++) mem.write<double>(s + uint32_t(i) * 8, coords[i]);
    for (int i = 0; i < 4; i++) mem.write<uint32_t>(s + 24 + uint32_t(i) * 4, uint32_t(uintptr_t(data[i])));
    for (int i = 0; i < 4; i++) mem.write<float>(s + 40 + uint32_t(i) * 4, weight[i]);
    mem.write<uint32_t>(s + 56, 0);
    std::vector<uint32_t> args = {s, s + 24, s + 40, s + 56};
    if (hasData) {
        args.push_back(t->polygonData);
        t->call->cpu.call(withData->second, args);
    } else {
        t->call->cpu.call(plain->second, args);
    }
    *out = reinterpret_cast<void *>(uintptr_t(mem.read<uint32_t>(s + 56)));
}
}  // namespace

// GLUtesselator *gluNewTess(void): an id standing for the host's tessellator.
B32_THUNK(_gluNewTess) {
    auto *t = new GuestTess;
    t->host = gluNewTess();
    gluTessCallback(t->host, GLU_TESS_BEGIN_DATA, (GLvoid(*)())tessBegin);
    gluTessCallback(t->host, GLU_TESS_VERTEX_DATA, (GLvoid(*)())tessVertex);
    gluTessCallback(t->host, GLU_TESS_END_DATA, (GLvoid(*)())tessEnd);
    gluTessCallback(t->host, GLU_TESS_ERROR_DATA, (GLvoid(*)())tessError);
    gluTessCallback(t->host, GLU_TESS_COMBINE_DATA, (GLvoid(*)())tessCombine);
    std::lock_guard guard(tessLock);
    uint32_t id = nextTess++;
    tessellators[id] = t;
    c.ret(id);
}
B32_THUNK(_gluDeleteTess) {
    uint32_t id = c.args.u32();
    GuestTess *t;
    {
        std::lock_guard guard(tessLock);
        auto it = tessellators.find(id);
        if (it == tessellators.end()) return;
        t = it->second;
        tessellators.erase(it);
    }
    gluDeleteTess(t->host);
    delete t;
}
// void gluTessCallback(GLUtesselator *, GLenum which, void (*)()): the guest's function kept; an edge-flag callback
// also makes the host report edge flags (which turns off its fans and strips), as GLU does.
B32_THUNK(_gluTessCallback) {
    GuestTess *t = tessOf(c.args.u32());
    GLenum which = c.args.u32();
    GuestAddr fn = c.args.ptr();
    if (!t) return;
    t->callbacks[which] = fn;
    if (which == GLU_TESS_EDGE_FLAG || which == GLU_TESS_EDGE_FLAG_DATA) {
        bool any = (t->callbacks.count(GLU_TESS_EDGE_FLAG) && t->callbacks[GLU_TESS_EDGE_FLAG]) ||
                   (t->callbacks.count(GLU_TESS_EDGE_FLAG_DATA) && t->callbacks[GLU_TESS_EDGE_FLAG_DATA]);
        gluTessCallback(t->host, GLU_TESS_EDGE_FLAG_DATA, any ? (GLvoid(*)())tessEdgeFlag : nullptr);
    }
}
// void gluTessProperty(GLUtesselator *, GLenum, GLdouble), gluTessNormal(GLUtesselator *, GLdouble x, y, z)
B32_THUNK(_gluTessProperty) {
    GuestTess *t = tessOf(c.args.u32());
    GLenum which = c.args.u32();
    double value = c.args.f64();
    if (t) gluTessProperty(t->host, which, value);
}
B32_THUNK(_gluTessNormal) {
    GuestTess *t = tessOf(c.args.u32());
    double x = c.args.f64(), y = c.args.f64(), z = c.args.f64();
    if (t) gluTessNormal(t->host, x, y, z);
}
// void gluTessBeginPolygon(GLUtesselator *, void *data), gluTessBeginContour, gluTessEndContour
B32_THUNK(_gluTessBeginPolygon) {
    GuestTess *t = tessOf(c.args.u32());
    GuestAddr data = c.args.ptr();
    if (!t) return;
    t->polygonData = data;
    t->points.clear();
    gluTessBeginPolygon(t->host, t);
}
B32_THUNK(_gluTessBeginContour) {
    if (GuestTess *t = tessOf(c.args.u32())) gluTessBeginContour(t->host);
}
B32_THUNK(_gluTessEndContour) {
    if (GuestTess *t = tessOf(c.args.u32())) gluTessEndContour(t->host);
}
// void gluTessVertex(GLUtesselator *, GLdouble coords[3], void *data)
B32_THUNK(_gluTessVertex) {
    GuestTess *t = tessOf(c.args.u32());
    GuestAddr coords = c.args.ptr(), data = c.args.ptr();
    if (!t) return;
    t->points.push_back({c.mem.read<double>(coords), c.mem.read<double>(coords + 8), c.mem.read<double>(coords + 16)});
    gluTessVertex(t->host, t->points.back().data(), reinterpret_cast<void *>(uintptr_t(data)));
}
B32_THUNK(_gluTessEndPolygon) {
    GuestTess *t = tessOf(c.args.u32());
    if (!t) return;
    t->call = &c;
    gluTessEndPolygon(t->host);
    t->call = nullptr;
    t->points.clear();
}
