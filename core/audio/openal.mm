// OpenAL for the guest: the host's OpenAL.framework (the Catalyst build of it for iOS guests),
// called through the C table.

#include "core/Log.h"
#include "core/Runtime.h"
#include "core/thunks/CTable.h"
#include "core/thunks/Thunks.h"

#include <TargetConditionals.h>
#include <dlfcn.h>

#include <cstdio>
#include <cstring>
#include <string>
#include <vector>

using namespace b32;

namespace {

void *openAL() {
    static void *handle = [] {
#if TARGET_OS_MACCATALYST
        const char *path = "/System/iOSSupport/System/Library/Frameworks/OpenAL.framework/OpenAL";
#else
        const char *path = "/System/Library/Frameworks/OpenAL.framework/OpenAL";
#endif
        void *h = dlopen(path, RTLD_NOW | RTLD_GLOBAL);
        if (!h) fatal("can't load the host's OpenAL (%s): %s", path, dlerror());
        return h;
    }();
    return handle;
}

constexpr CFunction kOpenAL[] = {
    {"alcOpenDevice", "h:p"}, {"alcCloseDevice", "B:h"}, {"alcCreateContext", "h:hp"},
    {"alcMakeContextCurrent", "B:h"}, {"alcProcessContext", "v:h"}, {"alcSuspendContext", "v:h"},
    {"alcDestroyContext", "v:h"}, {"alcGetCurrentContext", "h:"}, {"alcGetContextsDevice", "h:h"},
    {"alcGetError", "i:h"}, {"alcGetString", "s:hi"}, {"alcGetIntegerv", "v:hiip"},
    {"alGetError", "i:"}, {"alGenSources", "v:ip"}, {"alDeleteSources", "v:ip"}, {"alIsSource", "B:u"},
    {"alGenBuffers", "v:ip"}, {"alDeleteBuffers", "v:ip"}, {"alIsBuffer", "B:u"}, {"alBufferData", "v:uipii"},
    {"alSourcef", "v:uif"}, {"alSource3f", "v:uifff"}, {"alSourcefv", "v:uip"},
    {"alSourcei", "v:uii"}, {"alSource3i", "v:uiiii"}, {"alSourceiv", "v:uip"},
    {"alGetSourcef", "v:uip"}, {"alGetSourcei", "v:uip"}, {"alGetSourcefv", "v:uip"}, {"alGetSourceiv", "v:uip"},
    {"alSourcePlay", "v:u"}, {"alSourceStop", "v:u"}, {"alSourcePause", "v:u"}, {"alSourceRewind", "v:u"},
    {"alSourcePlayv", "v:ip"}, {"alSourceStopv", "v:ip"}, {"alSourcePausev", "v:ip"},
    {"alSourceQueueBuffers", "v:uip"}, {"alSourceUnqueueBuffers", "v:uip"},
    {"alListenerf", "v:if"}, {"alListener3f", "v:ifff"}, {"alListenerfv", "v:ip"}, {"alListeneri", "v:ii"},
    {"alGetListenerf", "v:ip"}, {"alGetListenerfv", "v:ip"},
    {"alDistanceModel", "v:i"}, {"alDopplerFactor", "v:f"}, {"alSpeedOfSound", "v:f"},
    {"alDopplerVelocity", "v:f"},  // OpenAL 1.0's, still in the host's (No Gravity)
    {"alEnable", "v:i"}, {"alDisable", "v:i"}, {"alGetString", "s:i"}, {"alGetInteger", "i:i"}, {"alGetFloat", "f:i"},
    {"alIsExtensionPresent", "B:p"}, {"alcIsExtensionPresent", "B:hp"}, {"alGetEnumValue", "i:p"},
    {"alGetBufferi", "v:uip"}, {"alGetBufferf", "v:uip"}, {"alcGetEnumValue", "i:hp"},
    // The rest of OpenAL 1.1 (10.4u al.h and alc.h) the census finds missing: listener, source and buffer getters and
    // setters (alGetListener3f stopped LawnMowerKids, alListener3i Hurrican), the state queries, and capture.
    {"alListener3i", "v:iiii"}, {"alListeneriv", "v:ip"}, {"alGetListener3f", "v:ippp"}, {"alGetListeneri", "v:ip"},
    {"alGetListener3i", "v:ippp"}, {"alGetListeneriv", "v:ip"}, {"alGetSource3f", "v:uippp"},
    {"alGetSource3i", "v:uippp"}, {"alSourceRewindv", "v:ip"}, {"alBufferf", "v:uif"}, {"alBuffer3f", "v:uifff"},
    {"alBufferfv", "v:uip"}, {"alBufferi", "v:uii"}, {"alBuffer3i", "v:uiiii"}, {"alBufferiv", "v:uip"},
    {"alGetBuffer3f", "v:uippp"}, {"alGetBuffer3i", "v:uippp"}, {"alGetBufferfv", "v:uip"}, {"alGetBufferiv", "v:uip"},
    {"alGetBoolean", "B:i"}, {"alGetBooleanv", "v:ip"}, {"alGetDouble", "d:i"}, {"alGetDoublev", "v:ip"},
    {"alGetFloatv", "v:ip"}, {"alGetIntegerv", "v:ip"}, {"alIsEnabled", "B:i"},
    {"alcCaptureOpenDevice", "h:puii"}, {"alcCaptureCloseDevice", "B:h"}, {"alcCaptureStart", "v:h"},
    {"alcCaptureStop", "v:h"}, {"alcCaptureSamples", "v:hpi"},
};

B32_C_FUNCTIONS(kOpenAL, openAL);

}  // namespace

// --- OpenAL extensions -----------------------------------------------------------------------

// ALvoid *alcGetProcAddress(ALCdevice *, const ALCchar *funcName) and
// alGetProcAddress(const ALchar *): the guest gets our thunk for an extension
// we bridge, or NULL.
namespace {
GuestAddr procAddress(Call &c, GuestAddr name) {
    std::string symbol = std::string("_") + c.mem.cstr(name);
    if (!ThunkRegistry::all().count(symbol)) {
        log("OpenAL extension %s isn't bridged", symbol.c_str() + 1);
        return 0;
    }
    return c.rt.thunks().stubFor(symbol);
}
}  // namespace
B32_THUNK(_alcGetProcAddress) {
    c.args.u32();
    c.ret(procAddress(c, c.args.ptr()));
}
B32_THUNK(_alGetProcAddress) { c.ret(procAddress(c, c.args.ptr())); }

// void alBufferDataStatic(ALint buffer, ALenum format, ALvoid *data, ALsizei size, ALsizei freq):
// Apple's zero-copy variant, which the host's OpenAL has too. Guest memory
// never moves, so the buffer plays from the guest's own bytes: engines stream
// music by rewriting them in place (Sonic CD), which a copy would miss.
B32_THUNK(_alBufferDataStatic) {
    using BufferData = void (*)(int32_t, int32_t, const void *, int32_t, int32_t);
    static auto bufferDataStatic = [] {
        auto getProcAddress = reinterpret_cast<void *(*)(const char *)>(dlsym(openAL(), "alGetProcAddress"));
        return reinterpret_cast<BufferData>(getProcAddress("alBufferDataStatic"));
    }();
    static auto bufferData = reinterpret_cast<BufferData>(dlsym(openAL(), "alBufferData"));
    int32_t buffer = c.args.i32();
    int32_t format = c.args.i32();
    GuestAddr data = c.args.ptr();
    int32_t size = c.args.i32();
    (bufferDataStatic ?: bufferData)(buffer, format, c.mem.ptr<void>(data), size, c.args.i32());
}

// The host mixes at its own rate.
B32_THUNK(_alcMacOSXMixerOutputRate) {}
B32_THUNK(_alcMacOSXGetMixerOutputRate) { c.retF64(44100.0); }

// void alcMacOSXRenderingQuality(ALint value) and ALint alcMacOSXGetRenderingQuality(void), MacOSX_OALExtensions.h
// (ALC_MAC_OSX_SPATIAL_RENDERING_QUALITY_HIGH 'rqhi' or _LOW 'rdlo'). The 10.4 to 10.6 framework exported them by
// name, and today's gives them only through alcGetProcAddress, as here (Pangea Arcade sets the quality as it starts).
namespace {
void *macOSXExtension(const char *name) {
    auto getProcAddress = reinterpret_cast<void *(*)(void *, const char *)>(dlsym(openAL(), "alcGetProcAddress"));
    return getProcAddress ? getProcAddress(nullptr, name) : nullptr;
}
}  // namespace
B32_THUNK(_alcMacOSXRenderingQuality) {
    static auto set = reinterpret_cast<void (*)(int32_t)>(macOSXExtension("alcMacOSXRenderingQuality"));
    int32_t value = c.args.i32();
    if (set) set(value);
}
B32_THUNK(_alcMacOSXGetRenderingQuality) {
    static auto get = reinterpret_cast<int32_t (*)()>(macOSXExtension("alcMacOSXGetRenderingQuality"));
    c.ret(uint32_t(get ? get() : int32_t('rdlo')));
}

// --- ALUT -----------------------------------------------------------------------------------
// The utility calls Apple's OpenAL.framework carried until 10.4 (from OpenAL 1.0's ALUT), which today's leaves out:
// alutInit and alutExit open and close the default device with one current context, and alutLoadWAVFile and
// alutLoadWAVMemory read a PCM WAV into guest memory, which alutUnloadWAV frees. These are the Mac's forms, with
// no loop argument (FallingUp passes five). A WAV that is not 8- or 16-bit PCM in one or two channels loads as nothing.
namespace {
template <typename F> F alcFunction(const char *name) { return reinterpret_cast<F>(dlsym(openAL(), name)); }
void *alutDevice = nullptr, *alutContext = nullptr;

uint32_t le32(const uint8_t *p) { return p[0] | p[1] << 8 | p[2] << 16 | uint32_t(p[3]) << 24; }
uint16_t le16(const uint8_t *p) { return uint16_t(p[0] | p[1] << 8); }

struct Wave {
    int32_t format = 0, frequency = 0;
    const uint8_t *samples = nullptr;
    uint32_t size = 0;
};
// The RIFF chunks of a WAV in `bytes` (at most `length` of them): its fmt and data.
bool parseWave(const uint8_t *bytes, size_t length, Wave &out) {
    if (length < 12 || std::memcmp(bytes, "RIFF", 4) || std::memcmp(bytes + 8, "WAVE", 4)) return false;
    int channels = 0, bits = 0;
    bool pcm = false;
    for (size_t at = 12; at + 8 <= length;) {
        uint32_t chunk = le32(bytes + at + 4);
        const uint8_t *body = bytes + at + 8;
        size_t room = length - at - 8;
        if (!std::memcmp(bytes + at, "fmt ", 4) && chunk >= 16 && room >= 16) {
            pcm = le16(body) == 1;
            channels = le16(body + 2);
            out.frequency = int32_t(le32(body + 4));
            bits = le16(body + 14);
        } else if (!std::memcmp(bytes + at, "data", 4)) {
            out.samples = body;
            out.size = uint32_t(std::min<size_t>(chunk, room));
            break;
        }
        at += 8 + size_t(chunk) + (chunk & 1);
    }
    constexpr int32_t kMono8 = 0x1100, kMono16 = 0x1101, kStereo8 = 0x1102, kStereo16 = 0x1103;
    if (!pcm || !out.samples || (channels != 1 && channels != 2) || (bits != 8 && bits != 16)) return false;
    out.format = channels == 1 ? (bits == 8 ? kMono8 : kMono16) : (bits == 8 ? kStereo8 : kStereo16);
    return true;
}
// alutLoadWAV*'s outputs: the samples copied into a guest block, or zeros.
void giveWave(Call &c, const Wave *wave, GuestAddr format, GuestAddr data, GuestAddr size, GuestAddr frequency) {
    GuestAddr block = 0;
    if (wave) {
        block = c.heap.alloc(std::max<uint32_t>(wave->size, 1));
        if (block) c.mem.copyIn(block, wave->samples, wave->size);
    }
    bool ok = wave && block;
    if (format) c.mem.write<int32_t>(format, ok ? wave->format : 0);
    if (data) c.mem.write<uint32_t>(data, block);
    if (size) c.mem.write<int32_t>(size, ok ? int32_t(wave->size) : 0);
    if (frequency) c.mem.write<int32_t>(frequency, ok ? wave->frequency : 0);
}
}  // namespace

// void alutInit(ALint *argc, ALbyte **argv)
B32_THUNK(_alutInit) {
    if (alutContext) return;
    alutDevice = alcFunction<void *(*)(const char *)>("alcOpenDevice")(nullptr);
    if (!alutDevice) return log("alutInit: no OpenAL device");
    alutContext = alcFunction<void *(*)(void *, const int *)>("alcCreateContext")(alutDevice, nullptr);
    if (alutContext) alcFunction<char (*)(void *)>("alcMakeContextCurrent")(alutContext);
}
// void alutExit(void)
B32_THUNK(_alutExit) {
    alcFunction<char (*)(void *)>("alcMakeContextCurrent")(nullptr);
    if (alutContext) alcFunction<void (*)(void *)>("alcDestroyContext")(alutContext);
    if (alutDevice) alcFunction<char (*)(void *)>("alcCloseDevice")(alutDevice);
    alutContext = alutDevice = nullptr;
}
// void alutLoadWAVFile(ALbyte *file, ALenum *format, ALvoid **data, ALsizei *size, ALsizei *freq)
B32_THUNK(_alutLoadWAVFile) {
    std::string path = hfsName(c.mem.cstr(c.args.ptr()));
    GuestAddr format = c.args.ptr(), data = c.args.ptr(), size = c.args.ptr(), frequency = c.args.ptr();
    std::vector<uint8_t> bytes;
    if (FILE *f = std::fopen(path.c_str(), "rb")) {
        uint8_t buffer[65536];
        for (size_t n; (n = std::fread(buffer, 1, sizeof buffer, f)) > 0;) bytes.insert(bytes.end(), buffer, buffer + n);
        std::fclose(f);
    }
    Wave wave;
    bool ok = parseWave(bytes.data(), bytes.size(), wave);
    if (!ok) log("alutLoadWAVFile(%s): %s", path.c_str(), bytes.empty() ? "can't read it" : "not a PCM WAV");
    giveWave(c, ok ? &wave : nullptr, format, data, size, frequency);
}
// void alutLoadWAVMemory(ALbyte *memory, ALenum *format, ALvoid **data, ALsizei *size, ALsizei *freq): the
// WAV's length is its RIFF header's.
B32_THUNK(_alutLoadWAVMemory) {
    GuestAddr memory = c.args.ptr();
    GuestAddr format = c.args.ptr(), data = c.args.ptr(), size = c.args.ptr(), frequency = c.args.ptr();
    Wave wave;
    bool ok = false;
    if (memory) {
        const uint8_t *bytes = c.mem.ptr<const uint8_t>(memory);
        ok = parseWave(bytes, size_t(le32(bytes + 4)) + 8, wave);
    }
    giveWave(c, ok ? &wave : nullptr, format, data, size, frequency);
}
// void alutUnloadWAV(ALenum format, ALvoid *data, ALsizei size, ALsizei freq)
B32_THUNK(_alutUnloadWAV) {
    c.args.i32();
    if (GuestAddr data = c.args.ptr()) c.heap.free(data);
}
