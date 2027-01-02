// The Speech Synthesis Manager (SpeechSynthesis.h): a speech channel here is one of the Mac's, which still has these calls.
// A channel's callbacks are the program's functions, called with its reference constant. Repeat After Me needs them, and so do
// about 60 programs of the survey, REALbasic's among them.
// A muted run (B32_MUTE) speaks into ~/Library/Caches/b32-speech.aiff. The speech server plays the sound, out of B32_MUTE's reach.
#include "core/Log.h"
#include "core/Runtime.h"
#include "core/appkit/Carbon.h"
#include "core/objc/Bridge.h"
#include "core/thunks/CTable.h"
#include "core/thunks/Thunks.h"

#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <objc/runtime.h>

#include <atomic>
#include <cstring>
#include <map>
#include <mutex>
#include <vector>

#pragma clang diagnostic ignored "-Wdeprecated-declarations"

using b32::Call;
using b32::GuestAddr;
using b32::Runtime;

namespace {

constexpr int kUnknownSelector = -231;  // siUnknownInfoType

bool muted() {
    static const bool is = [] { const char *v = getenv("B32_MUTE"); return v && *v && std::strcmp(v, "0") != 0; }();
    return is;
}
NSURL *silentFile() {
    NSString *folder = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Caches"];
    [NSFileManager.defaultManager createDirectoryAtPath:folder withIntermediateDirectories:YES attributes:nil error:nil];
    return [NSURL fileURLWithPath:[folder stringByAppendingPathComponent:@"b32-speech.aiff"]];
}

struct Channel {
    SpeechChannel host = nullptr;
    uint32_t handle = 0;
    std::atomic<uint32_t> refCon{0}, textDone{0}, done{0}, sync{0}, error{0}, phoneme{0}, word{0};
};
std::mutex lock;
std::map<uint32_t, Channel *> channels;  // by the program's handle. A Channel stays after its channel is gone, for a late callback
Channel *channelOf(uint32_t handle) {
    std::lock_guard guard(lock);
    auto it = channels.find(handle);
    return it == channels.end() ? nullptr : it->second;
}

void tell(Channel *ch, uint32_t function, std::initializer_list<uint32_t> more) {
    if (!function || !channelOf(ch->handle)) return;
    std::vector<uint32_t> args = {ch->handle, ch->refCon};
    args.insert(args.end(), more);
    Runtime::threadCpu().call(function, args);
}
void onDone(SpeechChannel, SRefCon ref) { auto *ch = (Channel *)ref; tell(ch, ch->done, {}); }
void onSync(SpeechChannel, SRefCon ref, OSType message) { auto *ch = (Channel *)ref; tell(ch, ch->sync, {uint32_t(message)}); }
void onError(SpeechChannel, SRefCon ref, OSErr error, long at) { auto *ch = (Channel *)ref; tell(ch, ch->error, {uint32_t(int32_t(error)), uint32_t(at)}); }
void onPhoneme(SpeechChannel, SRefCon ref, SInt16 code) { auto *ch = (Channel *)ref; tell(ch, ch->phoneme, {uint32_t(int32_t(code))}); }
void onWord(SpeechChannel, SRefCon ref, unsigned long at, UInt16 length) { auto *ch = (Channel *)ref; tell(ch, ch->word, {uint32_t(at), length}); }
// The next text, which the program may give as the last one runs out.
void onTextDone(SpeechChannel, SRefCon ref, const void **next, unsigned long *length, SInt32 *flags) {
    auto *ch = (Channel *)ref;
    *next = nullptr, *length = 0;
    if (!ch->textDone || !channelOf(ch->handle)) return;
    Runtime &rt = b32::objc::Bridge::shared()->runtime();
    const GuestAddr out = rt.heap().calloc(1, 12);
    tell(ch, ch->textDone, {out, out + 4, out + 8});
    if (const GuestAddr text = rt.mem().read<uint32_t>(out)) {
        *next = rt.mem().ptr<char>(text), *length = rt.mem().read<uint32_t>(out + 4);
        if (flags) *flags = rt.mem().read<int32_t>(out + 8);
    }
    rt.heap().free(out);
}

// A call with the channel alone, or with one more word.
template <typename F> void onChannel(Call &c, F f) {
    Channel *ch = channelOf(c.args.u32());
    c.ret(uint32_t(int32_t(ch ? f(ch->host) : OSErr(-240))));  // noSynthFound
}
void getFixed(Call &c, OSErr (*get)(SpeechChannel, Fixed *)) {
    Channel *ch = channelOf(c.args.u32());
    const GuestAddr out = c.args.ptr();
    Fixed value = 0;
    const OSErr status = ch ? get(ch->host, &value) : OSErr(-240);
    if (!status && out) c.mem.write<int32_t>(out, value);
    c.ret(uint32_t(int32_t(status)));
}
OSErr speak(Channel *ch, const void *text, uint32_t length, int32_t flags) {
    if (muted()) SetSpeechProperty(ch->host, kSpeechOutputToFileURLProperty, (CFURLRef)silentFile());
    const OSErr status = flags ? SpeakBuffer(ch->host, text, length, flags) : SpeakText(ch->host, text, length);
    b32::log("SpeakText: %u bytes%s: %d", length, muted() ? ", into a file" : "", status);
    return status;
}

// -[NSSpeechSynthesizer startSpeakingString:] in a muted run.
const int installSilentCocoaSpeech = [] {
    if (!muted()) return 0;
    Method plain = class_getInstanceMethod(NSSpeechSynthesizer.class, @selector(startSpeakingString:));
    if (plain) method_setImplementation(plain, imp_implementationWithBlock(^BOOL(NSSpeechSynthesizer *s, NSString *text) {
        return [s startSpeakingString:text ?: @"" toURL:silentFile()];
    }));
    return 0;
}();

}  // namespace

// OSErr NewSpeechChannel(VoiceSpec *voice, SpeechChannel *out). VoiceSpec is { OSType creator, id }.
B32_THUNK(_NewSpeechChannel) {
    const GuestAddr voice = c.args.ptr(), out = c.args.ptr();
    VoiceSpec spec = {};
    if (voice) spec.creator = c.mem.read<uint32_t>(voice), spec.id = c.mem.read<uint32_t>(voice + 4);
    auto *ch = new Channel;
    OSErr status = NewSpeechChannel(voice ? &spec : nullptr, &ch->host);
    // A voice of an old Mac that this one lacks: the Mac's own choice of voice.
    if (status && voice) status = NewSpeechChannel(nullptr, &ch->host);
    b32::log("NewSpeechChannel: %d", status);
    if (status) {
        delete ch;
        if (out) c.mem.write<uint32_t>(out, 0);
        return c.ret(uint32_t(int32_t(status)));
    }
    ch->handle = b32::hostHandle(ch->host);
    {
        std::lock_guard guard(lock);
        channels[ch->handle] = ch;
    }
    SetSpeechInfo(ch->host, soRefCon, ch);
    if (out) c.mem.write<uint32_t>(out, ch->handle);
    c.ret(0);
}
B32_THUNK(_DisposeSpeechChannel) {
    const uint32_t handle = c.args.u32();
    Channel *ch = channelOf(handle);
    if (!ch) return c.ret(uint32_t(-240));
    {
        std::lock_guard guard(lock);
        channels.erase(handle);
    }
    const OSErr status = DisposeSpeechChannel(ch->host);
    b32::forgetHostHandle(ch->host);
    c.ret(uint32_t(int32_t(status)));
}
// OSErr SpeakText(SpeechChannel, const void *text, unsigned long bytes), and SpeakBuffer with SInt32 flags after them.
B32_THUNK(_SpeakText) {
    Channel *ch = channelOf(c.args.u32());
    const GuestAddr text = c.args.ptr();
    const uint32_t length = c.args.u32();
    c.ret(uint32_t(int32_t(ch ? speak(ch, text ? c.mem.ptr<char>(text) : nullptr, length, 0) : OSErr(-240))));
}
B32_THUNK(_SpeakBuffer) {
    Channel *ch = channelOf(c.args.u32());
    const GuestAddr text = c.args.ptr();
    const uint32_t length = c.args.u32();
    const int32_t flags = c.args.i32();
    c.ret(uint32_t(int32_t(ch ? speak(ch, text ? c.mem.ptr<char>(text) : nullptr, length, flags) : OSErr(-240))));
}
// OSErr SpeakString(ConstStr255Param): with a channel of the Mac's.
B32_THUNK(_SpeakString) {
    const GuestAddr text = c.args.ptr();
    c.ret(uint32_t(int32_t(muted() ? OSErr(0) : SpeakString(text ? c.mem.ptr<uint8_t>(text) : nullptr))));
}
B32_THUNK(_StopSpeech) { onChannel(c, [](SpeechChannel ch) { return StopSpeech(ch); }); }
B32_THUNK(_ContinueSpeech) { onChannel(c, [](SpeechChannel ch) { return ContinueSpeech(ch); }); }
B32_THUNK(_StopSpeechAt) { onChannel(c, [&](SpeechChannel ch) { return StopSpeechAt(ch, c.args.i32()); }); }
B32_THUNK(_PauseSpeechAt) { onChannel(c, [&](SpeechChannel ch) { return PauseSpeechAt(ch, c.args.i32()); }); }
B32_THUNK(_SetSpeechRate) { onChannel(c, [&](SpeechChannel ch) { return SetSpeechRate(ch, c.args.i32()); }); }
B32_THUNK(_SetSpeechPitch) { onChannel(c, [&](SpeechChannel ch) { return SetSpeechPitch(ch, c.args.i32()); }); }
B32_THUNK(_GetSpeechRate) { getFixed(c, GetSpeechRate); }
B32_THUNK(_GetSpeechPitch) { getFixed(c, GetSpeechPitch); }

// OSErr SetSpeechInfo(SpeechChannel, OSType selector, const void *info). For a callback and the reference constant, `info` is the
// value, and for the rest a pointer to it.
B32_THUNK(_SetSpeechInfo) {
    Channel *ch = channelOf(c.args.u32());
    const uint32_t selector = c.args.u32();
    const GuestAddr info = c.args.ptr();
    if (!ch) return c.ret(uint32_t(-240));
    auto callback = [&](std::atomic<uint32_t> &kept, void *function) {
        kept = info;
        return SetSpeechInfo(ch->host, selector, info ? function : nullptr);
    };
    OSErr status = kUnknownSelector;
    switch (selector) {
    case soRefCon: ch->refCon = info, status = 0; break;
    case soTextDoneCallBack: status = callback(ch->textDone, (void *)onTextDone); break;
    case soSpeechDoneCallBack: status = callback(ch->done, (void *)onDone); break;
    case soSyncCallBack: status = callback(ch->sync, (void *)onSync); break;
    case soErrorCallBack: status = callback(ch->error, (void *)onError); break;
    case soPhonemeCallBack: status = callback(ch->phoneme, (void *)onPhoneme); break;
    case soWordCallBack: status = callback(ch->word, (void *)onWord); break;
    case soReset: status = SetSpeechInfo(ch->host, selector, nullptr); break;
    case soInputMode: case soCharacterMode: case soNumberMode: case soRate: case soPitchBase: case soPitchMod: case soVolume: case soPhonemeOptions:
        if (info) {
            uint32_t value = c.mem.read<uint32_t>(info);
            status = SetSpeechInfo(ch->host, selector, &value);
        }
        break;
    case soCurrentVoice:
        if (info) {
            VoiceSpec spec = {c.mem.read<uint32_t>(info), c.mem.read<uint32_t>(info + 4)};
            status = SetSpeechInfo(ch->host, selector, &spec);
        }
        break;
    case soCommandDelimiter:  // four characters
        if (info) status = SetSpeechInfo(ch->host, selector, c.mem.ptr<char>(info));
        break;
    }
    if (status) b32::log("SetSpeechInfo('%c%c%c%c'): %d", selector >> 24, selector >> 16, selector >> 8, selector, status);
    c.ret(uint32_t(int32_t(status)));
}
// OSErr GetSpeechInfo(SpeechChannel, OSType selector, void *info). The status is { Boolean busy, paused, long left, SInt16 phoneme }
// packed to two bytes.
B32_THUNK(_GetSpeechInfo) {
    Channel *ch = channelOf(c.args.u32());
    const uint32_t selector = c.args.u32();
    const GuestAddr info = c.args.ptr();
    if (!ch || !info) return c.ret(uint32_t(-240));
    OSErr status = kUnknownSelector;
    switch (selector) {
    case soStatus: {
        SpeechStatusInfo now = {};
        status = GetSpeechInfo(ch->host, selector, &now);
        if (!status) {
            c.mem.write<uint8_t>(info, now.outputBusy), c.mem.write<uint8_t>(info + 1, now.outputPaused);
            c.mem.write<uint32_t>(info + 2, uint32_t(now.inputBytesLeft)), c.mem.write<int16_t>(info + 6, now.phonemeCode);
        }
        break;
    }
    case soInputMode: case soCharacterMode: case soNumberMode: case soRate: case soPitchBase: case soPitchMod: case soVolume: case soRecentSync: {
        uint32_t value = 0;
        status = GetSpeechInfo(ch->host, selector, &value);
        if (!status) c.mem.write<uint32_t>(info, value);
        break;
    }
    }
    c.ret(uint32_t(int32_t(status)));
}
// OSErr TextToPhonemes(SpeechChannel, const void *text, unsigned long bytes, Handle phonemes, long *count)
B32_THUNK(_TextToPhonemes) {
    Channel *ch = channelOf(c.args.u32());
    const GuestAddr text = c.args.ptr();
    const uint32_t length = c.args.u32();
    const GuestAddr handle = c.args.ptr(), count = c.args.ptr();
    if (!ch || !text || !handle) return c.ret(uint32_t(-240));
    Handle made = NewHandle(0);
    long bytes = 0;
    const OSErr status = TextToPhonemes(ch->host, c.mem.ptr<char>(text), length, made, &bytes);
    if (!status) {
        b32::appkit::setHandleSize(c, handle, uint32_t(bytes));
        if (bytes) c.mem.copyIn(c.mem.read<uint32_t>(handle), *made, size_t(bytes));
    }
    if (!status && count) c.mem.write<uint32_t>(count, uint32_t(bytes));
    DisposeHandle(made);
    c.ret(uint32_t(int32_t(status)));
}

B32_THUNK(_NewSpeechTextDoneUPP) { c.ret(c.args.ptr()); }
B32_THUNK(_NewSpeechDoneUPP) { c.ret(c.args.ptr()); }
B32_THUNK(_NewSpeechSyncUPP) { c.ret(c.args.ptr()); }
B32_THUNK(_NewSpeechErrorUPP) { c.ret(c.args.ptr()); }
B32_THUNK(_NewSpeechPhonemeUPP) { c.ret(c.args.ptr()); }
B32_THUNK(_NewSpeechWordUPP) { c.ret(c.args.ptr()); }
B32_THUNK(_DisposeSpeechTextDoneUPP) {}
B32_THUNK(_DisposeSpeechDoneUPP) {}
B32_THUNK(_DisposeSpeechSyncUPP) {}
B32_THUNK(_DisposeSpeechErrorUPP) {}
B32_THUNK(_DisposeSpeechPhonemeUPP) {}
B32_THUNK(_DisposeSpeechWordUPP) {}
