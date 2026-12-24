// QuickTime Music Architecture's tune player ('tune') and note allocator ('nota') components, on macOS's own
// General MIDI synthesizer (the DLS music device, through AVAudioEngine). Cythera plays its music this way: a
// tune header of note requests (which General MIDI instrument each part plays), then pieces of tune queued
// one after another.
//
// The formats are QuickTimeMusic.h's (the 10.4u SDK) and Apple's QuickTime Music Architecture guide (1997). A
// tune is big-endian 32-bit words: a rest event (type 0, 24-bit duration) moves the tune's time on; a note
// event (type 1: part, pitch - 32, velocity, duration) plays a note that long from now; a control event (type
// 2) sets a part's controller to an 8.8 value; a marker event (type 3) of subtype 0 and value 0 ends the tune.
// Extended events are two words (bits 30-31 of the first are 2): extended note (9) and controller (10) events,
// knob events (11, ignored). General events (15) are as many words as their first word's low 16 bits say
// (bits 30-31 are 3), the subtype in the last word: in a header, subtype 1 is a NoteRequest. Times are in the
// player's time scale (TuneSetTimeScale) and a piece plays at its own rate (TuneQueue's Fixed tuneRate).
//
// Each part gets a MIDI channel of the one synthesizer, channel 10 (index 9) for drum kits (General MIDI numbers
// 16385 on, 16385 the standard kit). Pitches are MIDI notes 0-127, 8.8 values from 256 to 32767, or Fixed values
// above 65535. Controllers 1-127 are MIDI's with 8.8 values; 10 (pan) is 1.0 left to 2.0 right, 0 the
// default; 32 is pitch bend in 8.8 semitones (MIDI's default bend range is two).

#include "core/Log.h"
#include "core/Runtime.h"
#include "core/appkit/Carbon.h"
#include "core/thunks/Thunks.h"

#import <AVFoundation/AVFoundation.h>

#include <algorithm>
#include <chrono>
#include <cmath>
#include <condition_variable>
#include <deque>
#include <mutex>
#include <thread>
#include <unordered_map>
#include <vector>

using namespace b32;

namespace {

constexpr uint32_t kTuneType = 'tune', kNoteAllocatorType = 'nota';
constexpr int kDrumChannel = 9;
constexpr int kQueueDepth = 8;                                    // kTuneQueueDepth
constexpr uint32_t kTuneLoopUntil = 16, kTuneStopInstant = 4;     // TuneQueue's and TuneStop's flags
constexpr int32_t kParamErr = -50;
constexpr uint32_t kBadComponentInstance = 0x80008001;

// A tune's words, and a NoteRequest's and ToneDescription's numbers, are big-endian whatever the program's order
// (QuickTimeMusic.h reads them through EndianU32_BtoN).
uint32_t be32(GuestMemory &mem, GuestAddr at) {
#if defined(B32_GUEST_BIG_ENDIAN)
    return mem.read<uint32_t>(at);
#else
    return __builtin_bswap32(mem.read<uint32_t>(at));
#endif
}
void putBe32(GuestMemory &mem, GuestAddr at, uint32_t value) {
#if defined(B32_GUEST_BIG_ENDIAN)
    mem.write<uint32_t>(at, value);
#else
    mem.write<uint32_t>(at, __builtin_bswap32(value));
#endif
}

// The synthesizer, made the first time a note is asked for.
std::mutex synthLock;
AVAudioEngine *engine = nil;
AVAudioUnitMIDIInstrument *synth = nil;
bool channelTaken[16] = {};

bool startSynth() {
    if (synth) return true;
    static bool failed = false;
    if (failed) return false;
    AudioComponentDescription description = {kAudioUnitType_MusicDevice, kAudioUnitSubType_DLSSynth,
                                             kAudioUnitManufacturer_Apple, 0, 0};
    engine = [[AVAudioEngine alloc] init];
    synth = [[AVAudioUnitMIDIInstrument alloc] initWithAudioComponentDescription:description];
    [engine attachNode:synth];
    [engine connect:synth to:engine.mainMixerNode format:nil];
    NSError *error = nil;
    if (![engine startAndReturnError:&error]) {
        log("QuickTime Music: the synthesizer didn't start (%s)", error.localizedDescription.UTF8String);
        failed = true;
        synth = nil;
        return false;
    }
    return true;
}

void send(uint8_t status, uint8_t data1, uint8_t data2) {
    std::lock_guard guard(synthLock);
    if (startSynth()) [synth sendMIDIEvent:status data1:data1 data2:data2];
}

// A MIDI channel for an instrument: 10 for drum kits, else a free one, else the least recently given.
int takeChannel(int32_t gmNumber) {
    if (gmNumber > 16384) return kDrumChannel;
    std::lock_guard guard(synthLock);
    static int next = 0;
    for (int i = 0; i < 16; i++) {
        int ch = (next + i) % 16;
        if (ch == kDrumChannel || channelTaken[ch]) continue;
        channelTaken[ch] = true;
        next = (ch + 1) % 16;
        return ch;
    }
    int ch = next == kDrumChannel ? (next + 1) % 16 : next;
    next = (ch + 1) % 16;
    return ch;
}
void giveChannel(int ch) {
    std::lock_guard guard(synthLock);
    if (ch != kDrumChannel) channelTaken[ch] = false;
}

// A part's instrument chosen: General MIDI 1-128, GS 129 on as the GM instrument they vary, drum kits as kits.
void setProgram(int ch, int32_t gmNumber) {
    int program;
    if (gmNumber > 16384) program = std::clamp(gmNumber - 16385, 0, 127);
    else if (gmNumber >= 129) program = (gmNumber - 129) % 128;
    else program = std::clamp(gmNumber - 1, 0, 127);
    send(uint8_t(0xC0 | ch), uint8_t(program), 0);
}

int midiPitch(int32_t pitch) {
    if (pitch > 65535) return int(std::lround(pitch / 65536.0));  // Fixed
    if (pitch >= 256) return int(std::lround(pitch / 256.0));     // 8.8
    return pitch;
}

struct Part {
    int channel = -1;
    int volume = 127;  // controller 7 as the tune set it, before the player's volume
};

// A controller event on a part's channel.
void controller(const Part &part, int number, int16_t value, double playerVolume) {
    int ch = part.channel;
    if (ch < 0) return;
    int whole = value >> 8;
    switch (number) {
    case 7:
        send(uint8_t(0xB0 | ch), 7, uint8_t(std::clamp(int(std::lround(std::clamp(whole, 0, 127) * playerVolume)), 0, 127)));
        return;
    case 10: {  // 0: centred; 1.0 left to 2.0 right
        int pan = value == 0 ? 64 : std::clamp(int(std::lround((value - 256) * 127.0 / 256)), 0, 127);
        send(uint8_t(0xB0 | ch), 10, uint8_t(pan));
        return;
    }
    case 32: {  // semitones, 8.8
        int bend = std::clamp(8192 + int(std::lround(value * 4096.0 / 256)), 0, 16383);
        send(uint8_t(0xE0 | ch), uint8_t(bend & 0x7F), uint8_t(bend >> 7));
        return;
    }
    case 33:
        send(uint8_t(0xD0 | ch), uint8_t(std::clamp(whole, 0, 127)), 0);
        return;
    case 64:
    case 65:
    case 66:
    case 67:
        send(uint8_t(0xB0 | ch), uint8_t(number), value > 0 ? 127 : 0);
        return;
    default:
        if (number >= 1 && number < 113) send(uint8_t(0xB0 | ch), uint8_t(number), uint8_t(std::clamp(whole, 0, 127)));
        return;
    }
}

// --- the tune player ---------------------------------------------------------

struct Piece {
    GuestAddr tune;
    double rate;
    uint32_t start, stop, flags;
    GuestAddr callback;
    uint32_t refCon;
};

struct Player {
    Runtime *rt = nullptr;
    GuestAddr instance = 0;
    std::mutex lock;
    std::condition_variable wake;
    std::unordered_map<int, Part> parts;  // by the header's part number
    std::deque<Piece> queue;              // the first is playing
    uint32_t timeScale = 600;
    double volume = 1;
    bool quit = false;
    uint32_t stopSeed = 0;               // bumped by TuneStop: the piece playing stops
    GuestAddr position = 0, status = 0;  // where in the tune it is; a TuneStatus for callbacks
    uint32_t time = 0;
    std::vector<std::pair<std::chrono::steady_clock::time_point, std::pair<int, int>>> sounding;  // note-offs: channel, pitch
    std::thread thread;
};

std::mutex playersLock;
std::unordered_map<GuestAddr, Player *> players;
std::unordered_map<GuestAddr, int> noteChannels;  // NoteChannel token: MIDI channel

Player *playerAt(GuestAddr instance) {
    std::lock_guard guard(playersLock);
    auto it = players.find(instance);
    return it == players.end() ? nullptr : it->second;
}

uint32_t eventLength(GuestMemory &mem, GuestAddr at) {
    uint32_t w = be32(mem, at), kind = w >> 30;
    if (kind < 2) return 1;
    if (kind == 2) return 2;
    uint32_t n = w & 0xFFFF;
    return n < 2 ? be32(mem, at + 4) : n;
}

void allNotesOff(Player *p) {
    for (auto &[when, note] : p->sounding) send(uint8_t(0x80 | note.first), uint8_t(note.second), 0);
    p->sounding.clear();
}

// Plays the notes whose time has come off, and waits until `until` or a stop; false if stopped.
bool waitUntil(Player *p, std::chrono::steady_clock::time_point until, uint32_t seed) {
    std::unique_lock guard(p->lock);
    for (;;) {
        if (p->quit || p->stopSeed != seed) return false;
        auto now = std::chrono::steady_clock::now();
        auto next = until;
        for (auto it = p->sounding.begin(); it != p->sounding.end();)
            if (it->first <= now) {
                send(uint8_t(0x80 | it->second.first), uint8_t(it->second.second), 0);
                it = p->sounding.erase(it);
            } else {
                next = std::min(next, it->first);
                ++it;
            }
        if (now >= until) return true;
        p->wake.wait_until(guard, next);
    }
}

void callBack(Player *p, const Piece &piece) {
    if (!piece.callback) return;
    GuestMemory &mem = p->rt->mem();
    {
        std::lock_guard guard(p->lock);
        mem.write<uint32_t>(p->status, piece.tune);
        mem.write<uint32_t>(p->status + 4, p->position);
        mem.write<uint32_t>(p->status + 8, p->time);
        mem.write<int16_t>(p->status + 12, int16_t(p->queue.size()));
        mem.write<int16_t>(p->status + 14, int16_t(kQueueDepth - int(p->queue.size())));
    }
    Runtime::threadCpu().call(piece.callback, {p->status, piece.refCon});
}

// One piece, from its start position to its stop position or end marker; false if stopped.
bool playPiece(Player *p, const Piece &piece, uint32_t seed) {
    GuestMemory &mem = p->rt->mem();
    auto begin = std::chrono::steady_clock::now();
    double secondsPerUnit;
    {
        std::lock_guard guard(p->lock);
        secondsPerUnit = 1.0 / (p->timeScale ? p->timeScale : 600) / (piece.rate > 0 ? piece.rate : 1);
    }
    uint64_t time = 0;
    GuestAddr at = piece.tune;
    for (int guard = 0; guard < 10000000; guard++) {
        uint32_t w = be32(mem, at), length = eventLength(mem, at);
        uint32_t type = (w >> 29) & 7;
        if (type > 3) type = (w >> 28) & 0xF;
        bool live = time >= piece.start;  // before the start position, only controllers count
        if (piece.stop && time >= piece.stop) return true;
        {
            std::lock_guard lock(p->lock);
            p->position = at;
            p->time = uint32_t(time);
        }
        auto now = begin + std::chrono::duration_cast<std::chrono::steady_clock::duration>(
                               std::chrono::duration<double>(double(time > piece.start ? time - piece.start : 0) * secondsPerUnit));
        auto play = [&](int partNumber, int pitch, int velocity, uint32_t duration) {
            if (!live || velocity <= 0) return;
            std::lock_guard lock(p->lock);
            auto it = p->parts.find(partNumber);
            if (it == p->parts.end() || it->second.channel < 0) return;
            int ch = it->second.channel, note = std::clamp(midiPitch(pitch), 0, 127);
            send(uint8_t(0x90 | ch), uint8_t(note), uint8_t(std::clamp(velocity, 1, 127)));
            auto off = now + std::chrono::duration_cast<std::chrono::steady_clock::duration>(std::chrono::duration<double>(duration * secondsPerUnit));
            p->sounding.push_back({off, {ch, note}});
        };
        auto control = [&](int partNumber, int number, int16_t value) {
            std::lock_guard lock(p->lock);
            auto it = p->parts.find(partNumber);
            if (it == p->parts.end()) return;
            if (number == 7) it->second.volume = std::clamp(value >> 8, 0, 127);
            controller(it->second, number, value, p->volume);
        };
        switch (type) {
        case 0:  // rest
            time += w & 0xFFFFFF;
            if (time > piece.start && !waitUntil(p, begin + std::chrono::duration_cast<std::chrono::steady_clock::duration>(
                                                                std::chrono::duration<double>(double(time - piece.start) * secondsPerUnit)),
                                                 seed))
                return false;
            break;
        case 1:
            play(int((w >> 24) & 0x1F), int(((w >> 18) & 0x3F) + 32), int((w >> 11) & 0x7F), w & 0x7FF);
            break;
        case 2:
            control(int((w >> 24) & 0x1F), int((w >> 16) & 0xFF), int16_t(w & 0xFFFF));
            break;
        case 3:
            if (((w >> 16) & 0xFF) == 0 && (w & 0xFFFF) == 0) {  // the end: the last notes finish
                std::chrono::steady_clock::time_point last = now;
                {
                    std::lock_guard lock(p->lock);
                    for (auto &s : p->sounding) last = std::max(last, s.first);
                }
                return waitUntil(p, last, seed);
            }
            break;
        case 9: {
            uint32_t w2 = be32(mem, at + 4);
            play(int((w >> 16) & 0xFFF), int(w & 0xFFFF), int((w2 >> 22) & 0x7F), w2 & 0x3FFFFF);
            break;
        }
        case 10: {
            uint32_t w2 = be32(mem, at + 4);
            control(int((w >> 16) & 0xFFF), int(w2 & 0xFFFF), int16_t(w & 0xFFFF));
            break;
        }
        default:  // knob and general events, and undefined ones: their length is all that is read
            break;
        }
        at += 4 * std::max<uint32_t>(length, 1);
    }
    return true;
}

void run(Player *p) {
    for (;;) {
        Piece piece;
        uint32_t seed;
        {
            std::unique_lock guard(p->lock);
            p->wake.wait(guard, [&] { return p->quit || !p->queue.empty(); });
            if (p->quit) return;
            piece = p->queue.front();
            seed = p->stopSeed;
        }
        bool finished = playPiece(p, piece, seed);
        bool again;
        {
            std::lock_guard guard(p->lock);
            if (!finished || p->stopSeed != seed) {
                allNotesOff(p);
                continue;
            }
            again = (piece.flags & kTuneLoopUntil) && p->queue.size() == 1;
            if (!again && !p->queue.empty()) p->queue.pop_front();
        }
        callBack(p, piece);
    }
}

// The header's note requests: a channel and an instrument for each part.
void readHeader(Call &c, Player *p, GuestAddr header) {
    std::lock_guard guard(p->lock);
    for (auto &[number, part] : p->parts)
        if (part.channel >= 0) giveChannel(part.channel);
    p->parts.clear();
    if (!header) return;
    GuestAddr at = header;
    for (int i = 0; i < 4096; i++) {
        uint32_t w = be32(c.mem, at), length = eventLength(c.mem, at);
        uint32_t type = (w >> 29) & 7;
        if (type > 3) type = (w >> 28) & 0xF;
        if (type == 3 && w == 0x60000000) break;  // the end marker
        if (type == 15 && length >= 2) {
            uint32_t last = be32(c.mem, at + 4 * (length - 1));
            if (((last >> 16) & 0x3FFF) == 1) {  // kGeneralEventNoteRequest: the NoteRequest follows the first word
                int partNumber = int((w >> 16) & 0xFFF);
                int32_t gm = int32_t(be32(c.mem, at + 4 + 80));  // info 8, synthesizer type 4, two Str31s, instrument number 4
                Part part;
                part.channel = takeChannel(gm);
                setProgram(part.channel, gm);
                send(uint8_t(0xB0 | part.channel), 7, uint8_t(std::lround(127 * p->volume)));
                p->parts[partNumber] = part;
            }
        }
        at += 4 * std::max<uint32_t>(length, 1);
    }
    static const bool trace = getenv("B32_TRACE_SOUND") != nullptr;
    if (trace) log("QuickTime Music: header with %zu parts", p->parts.size());
}

}  // namespace

namespace b32 {
// OpenDefaultComponent('tune' or 'nota', ...) in quickdraw.mm: a new instance, 0 for any other type.
GuestAddr openMusicComponent(Runtime &rt, uint32_t type) {
    if (type != kTuneType && type != kNoteAllocatorType) return 0;
    GuestAddr instance = rt.heap().calloc(1, 16);
    rt.mem().write<uint32_t>(instance, type);
    if (type == kTuneType) {
        auto *p = new Player;
        p->rt = &rt;
        p->instance = instance;
        p->status = rt.heap().calloc(1, 32);
        p->thread = std::thread(run, p);
        std::lock_guard guard(playersLock);
        players[instance] = p;
    }
    return instance;
}
// CloseComponent of one: true if it was a music component.
bool closeMusicComponent(GuestAddr instance) {
    Player *p;
    {
        std::lock_guard guard(playersLock);
        auto it = players.find(instance);
        if (it == players.end()) return false;  // a note allocator holds nothing, and closing it is a no-op too
        p = it->second;
        players.erase(it);
    }
    {
        std::lock_guard guard(p->lock);
        p->quit = true;
        allNotesOff(p);
        for (auto &[number, part] : p->parts)
            if (part.channel >= 0) giveChannel(part.channel);
    }
    p->wake.notify_all();
    p->thread.join();
    return true;
}
}  // namespace b32

// ComponentResult TuneSetHeader(TunePlayer, unsigned long *header)
B32_THUNK(_TuneSetHeader) {
    Player *p = playerAt(c.args.ptr());
    GuestAddr header = c.args.ptr();
    if (!p) return c.ret(kBadComponentInstance);
    readHeader(c, p, header);
    c.ret(0);
}
// ComponentResult TuneSetTimeScale(TunePlayer, TimeScale)
B32_THUNK(_TuneSetTimeScale) {
    Player *p = playerAt(c.args.ptr());
    uint32_t scale = c.args.u32();
    if (!p) return c.ret(kBadComponentInstance);
    std::lock_guard guard(p->lock);
    p->timeScale = scale ? scale : 600;
    c.ret(0);
}
// ComponentResult TuneQueue(TunePlayer, unsigned long *tune, Fixed tuneRate, unsigned long startPosition,
// unsigned long stopPosition, unsigned long queueFlags, TuneCallBackUPP, long refCon)
B32_THUNK(_TuneQueue) {
    Player *p = playerAt(c.args.ptr());
    Piece piece;
    piece.tune = c.args.ptr();
    piece.rate = c.args.u32() / 65536.0;
    piece.start = c.args.u32();
    piece.stop = c.args.u32();
    piece.flags = c.args.u32();
    piece.callback = c.args.ptr();
    piece.refCon = c.args.u32();
    if (!p) return c.ret(kBadComponentInstance);
    if (!piece.tune) return c.ret(uint32_t(kParamErr));
    {
        std::lock_guard guard(p->lock);
        if (int(p->queue.size()) >= kQueueDepth) return c.ret(uint32_t(kParamErr));
        p->queue.push_back(piece);
    }
    p->wake.notify_all();
    static const bool trace = getenv("B32_TRACE_SOUND") != nullptr;
    if (trace) log("QuickTime Music: TuneQueue 0x%08x rate %.2f from %u to %u, flags %u", piece.tune, piece.rate, piece.start,
                   piece.stop, piece.flags);
    c.ret(0);
}
// ComponentResult TuneStop(TunePlayer, long stopFlags): the queue emptied and the notes stopped.
B32_THUNK(_TuneStop) {
    Player *p = playerAt(c.args.ptr());
    c.args.u32();
    if (!p) return c.ret(kBadComponentInstance);
    {
        std::lock_guard guard(p->lock);
        p->queue.clear();
        p->stopSeed++;
        allNotesOff(p);
    }
    p->wake.notify_all();
    c.ret(0);
}
// ComponentResult TuneGetStatus(TunePlayer, TuneStatus *): tune 0, tunePtr 4, time 8, queueCount 12,
// queueSpots 14, queueTime 16, reserved 20-31.
B32_THUNK(_TuneGetStatus) {
    Player *p = playerAt(c.args.ptr());
    GuestAddr status = c.args.ptr();
    if (!p) return c.ret(kBadComponentInstance);
    if (!status) return c.ret(uint32_t(kParamErr));
    std::lock_guard guard(p->lock);
    for (uint32_t i = 0; i < 32; i += 4) c.mem.write<uint32_t>(status + i, 0);
    if (!p->queue.empty()) {
        c.mem.write<uint32_t>(status, p->queue.front().tune);
        c.mem.write<uint32_t>(status + 4, p->position);
        c.mem.write<uint32_t>(status + 8, p->time);
    }
    c.mem.write<int16_t>(status + 12, int16_t(p->queue.size()));
    c.mem.write<int16_t>(status + 14, int16_t(kQueueDepth - int(p->queue.size())));
    c.ret(0);
}
// ComponentResult TuneSetVolume(TunePlayer, Fixed): 1.0 is full; the parts' volumes are scaled by it.
B32_THUNK(_TuneSetVolume) {
    Player *p = playerAt(c.args.ptr());
    double volume = int32_t(c.args.u32()) / 65536.0;
    if (!p) return c.ret(kBadComponentInstance);
    std::lock_guard guard(p->lock);
    p->volume = std::clamp(volume, 0.0, 1.0);
    for (auto &[number, part] : p->parts) controller(part, 7, int16_t(part.volume << 8), p->volume);
    c.ret(0);
}
// ComponentResult TunePreroll(TunePlayer), TuneUnroll(TunePlayer): the synthesizer is always ready.
B32_THUNK(_TunePreroll) {
    c.args.ptr();
    c.ret(0);
}
B32_THUNK(_TuneUnroll) {
    c.args.ptr();
    c.ret(0);
}

// --- the note allocator ------------------------------------------------------

// ComponentResult NAStuffToneDescription(NoteAllocator, long gmNumber, ToneDescription *): any synthesizer, the
// General MIDI instrument by number. ToneDescription: synthesizerType 0, synthesizerName 4 (Str31),
// instrumentName 36 (Str31), instrumentNumber 68, gmNumber 72.
B32_THUNK(_NAStuffToneDescription) {
    c.args.ptr();
    int32_t gm = int32_t(c.args.u32());
    GuestAddr td = c.args.ptr();
    if (!td) return c.ret(uint32_t(kParamErr));
    for (uint32_t i = 0; i < 76; i += 4) c.mem.write<uint32_t>(td + i, 0);
    putBe32(c.mem, td + 68, uint32_t(gm));
    putBe32(c.mem, td + 72, uint32_t(gm));
    c.ret(0);
}
// ComponentResult NANewNoteChannel(NoteAllocator, NoteRequest *, NoteChannel *out): a channel playing the
// request's instrument (its ToneDescription's gmNumber, at 8 + 72).
B32_THUNK(_NANewNoteChannel) {
    c.args.ptr();
    GuestAddr request = c.args.ptr();
    GuestAddr out = c.args.ptr();
    if (!request || !out) return c.ret(uint32_t(kParamErr));
    int32_t gm = int32_t(be32(c.mem, request + 80));
    int ch = takeChannel(gm);
    setProgram(ch, gm);
    send(uint8_t(0xB0 | ch), 7, 127);
    GuestAddr token = c.heap.calloc(1, 4);
    {
        std::lock_guard guard(playersLock);
        noteChannels[token] = ch;
    }
    c.mem.write<uint32_t>(out, token);
    c.ret(0);
}
// ComponentResult NAPlayNote(NoteAllocator, NoteChannel, long pitch, long velocity): velocity 0 stops the note.
B32_THUNK(_NAPlayNote) {
    c.args.ptr();
    GuestAddr token = c.args.ptr();
    int32_t pitch = int32_t(c.args.u32()), velocity = int32_t(c.args.u32());
    int ch;
    {
        std::lock_guard guard(playersLock);
        auto it = noteChannels.find(token);
        if (it == noteChannels.end()) return c.ret(uint32_t(kParamErr));
        ch = it->second;
    }
    int note = std::clamp(midiPitch(pitch), 0, 127);
    if (velocity > 0) send(uint8_t(0x90 | ch), uint8_t(note), uint8_t(std::clamp(velocity, 1, 127)));
    else send(uint8_t(0x80 | ch), uint8_t(note), 0);
    c.ret(0);
}
// ComponentResult NADisposeNoteChannel(NoteAllocator, NoteChannel)
B32_THUNK(_NADisposeNoteChannel) {
    c.args.ptr();
    GuestAddr token = c.args.ptr();
    int ch = -1;
    {
        std::lock_guard guard(playersLock);
        auto it = noteChannels.find(token);
        if (it != noteChannels.end()) {
            ch = it->second;
            noteChannels.erase(it);
        }
    }
    if (ch >= 0) {
        send(uint8_t(0xB0 | ch), 123, 0);  // all notes off
        giveChannel(ch);
    }
    c.ret(0);
}

// --- movies of notes ----------------------------------------------------------------------------------

// A QuickTime movie whose sound is a music track ('musi'): the tune header is in the track's sample description, after
// its flags, and each sample is a tune as TuneQueue takes, whose rests add up to the sample's duration. The host's
// frameworks don't play such a track, so its notes are written as a Standard MIDI File (format 0, the track's time
// scale to the quarter note, a quarter note a second), empty when the file has no music track. Pac the Man X's music.
namespace {
struct MovieBytes {
    std::vector<uint8_t> b;
    uint32_t u32(size_t at) const { return at + 4 <= b.size() ? uint32_t(b[at]) << 24 | uint32_t(b[at + 1]) << 16 | uint32_t(b[at + 2]) << 8 | b[at + 3] : 0; }
    // The contents of the first atom `type` in [from, to), as offsets; {0, 0} without one.
    std::pair<size_t, size_t> atom(std::pair<size_t, size_t> in, uint32_t type, int skip = 0) const {
        for (size_t at = in.first; at + 8 <= in.second;) {
            uint32_t size = u32(at);
            if (size < 8 || at + size > in.second) break;
            if (u32(at + 4) == type && skip-- == 0) return {at + 8, at + size};
            at += size;
        }
        return {0, 0};
    }
};
}  // namespace
std::vector<uint8_t> b32::appkit::quickTimeMusicAsMIDI(const std::string &path) {
    MovieBytes f;
    FILE *file = std::fopen(path.c_str(), "rb");
    if (!file) return {};
    std::fseek(file, 0, SEEK_END);
    long total = std::ftell(file);
    std::rewind(file);
    if (total > 0 && total < 8 << 20) {  // notes are small
        f.b.resize(size_t(total));
        f.b.resize(std::fread(f.b.data(), 1, f.b.size(), file));
    }
    std::fclose(file);
    auto moov = f.atom({0, f.b.size()}, 'moov');
    std::pair<size_t, size_t> mdia{0, 0}, stsd, stts, stsz, stco, stsc;
    for (int i = 0; moov.second; i++) {
        auto trak = f.atom(moov, 'trak', i);
        if (!trak.second) return {};
        mdia = f.atom(trak, 'mdia');
        auto handler = f.atom(mdia, 'hdlr');
        uint32_t kind = handler.second ? f.u32(handler.first + 8) : 0;
        if (kind == 'vide' || kind == 'soun') return {};  // a picture or recorded sound is AVFoundation's
        if (kind == 'musi') break;
    }
    if (!mdia.second) return {};
    auto stbl = f.atom(f.atom(mdia, 'minf'), 'stbl');
    stsd = f.atom(stbl, 'stsd'), stts = f.atom(stbl, 'stts'), stsz = f.atom(stbl, 'stsz'), stco = f.atom(stbl, 'stco'), stsc = f.atom(stbl, 'stsc');
    if (!stsd.second || !stts.second || !stsz.second || !stco.second || !stsc.second) return {};
    uint32_t scale = f.u32(f.atom(mdia, 'mdhd').first + 12);
    if (!scale || scale > 32767) return {};

    // Each event's words, from `at` to `to`; the walk ends when the visitor returns false.
    auto walk = [&](size_t at, size_t to, auto visit) {
        while (at + 4 <= to) {
            uint32_t w = f.u32(at), kind = w >> 30, length = kind < 2 ? 1 : kind == 2 ? 2 : std::max(w & 0xFFFF, 2u);
            uint32_t type = w >> 29 > 3 ? w >> 28 : w >> 29;
            if (at + 4 * size_t(length) > to || !visit(type, w, at, length)) return;
            at += 4 * size_t(length);
        }
    };
    struct Event {
        uint64_t time;
        int order;  // at the same time: controllers, then notes ending, then notes starting
        std::vector<uint8_t> bytes;
    };
    std::vector<Event> events;
    std::unordered_map<int, int> channels;
    int nextChannel = 0;
    size_t description = stsd.first + 8;
    walk(description + 20, description + f.u32(description), [&](uint32_t type, uint32_t w, size_t at, uint32_t length) {
        if (w == 0x60000000) return false;
        if (type != 15 || (f.u32(at + 4 * (length - 1)) >> 16 & 0x3FFF) != 1 || length < 23) return true;
        int32_t gm = int32_t(f.u32(at + 84));
        int channel = kDrumChannel;
        if (gm <= 16384) channel = nextChannel % 16, nextChannel += (nextChannel + 1) % 16 == kDrumChannel ? 2 : 1;
        int program = gm > 16384 ? gm - 16385 : gm >= 129 ? (gm - 129) % 128 : gm - 1;
        channels[int(w >> 16 & 0xFFF)] = channel;
        events.push_back({0, 0, {uint8_t(0xC0 | channel), uint8_t(std::clamp(program, 0, 127))}});
        return true;
    });
    if (channels.empty()) return {};

    uint32_t count = f.u32(stsz.first + 8), one = f.u32(stsz.first + 4), chunks = f.u32(stco.first + 4), runs = f.u32(stsc.first + 4);
    uint32_t sample = 0, durationRun = 0, durationLeft = 0;
    uint64_t start = 0, end = 0;
    for (uint32_t chunk = 0, run = 0; chunk < chunks && sample < count; chunk++) {
        while (run + 1 < runs && f.u32(stsc.first + 8 + 12 * (run + 1)) <= chunk + 1) run++;
        size_t at = f.u32(stco.first + 8 + 4 * size_t(chunk));
        for (uint32_t i = 0, n = f.u32(stsc.first + 12 + 12 * size_t(run)); i < n && sample < count; i++, sample++) {
            size_t size = one ? one : f.u32(stsz.first + 12 + 4 * size_t(sample));
            uint64_t time = start;
            auto note = [&](int part, int pitch, int velocity, uint32_t duration) {
                auto it = channels.find(part);
                if (it == channels.end() || velocity <= 0) return;
                uint8_t key = uint8_t(std::clamp(midiPitch(pitch), 0, 127)), channel = uint8_t(it->second);
                events.push_back({time, 2, {uint8_t(0x90 | channel), key, uint8_t(std::clamp(velocity, 1, 127))}});
                events.push_back({time + std::max(duration, 1u), 1, {uint8_t(0x80 | channel), key, 0}});
                end = std::max(end, time + duration);
            };
            auto control = [&](int part, int number, int16_t value) {
                auto it = channels.find(part);
                if (it == channels.end()) return;
                uint8_t channel = uint8_t(it->second), whole = uint8_t(std::clamp(value >> 8, 0, 127));
                if (number == 32) {
                    int bend = std::clamp(8192 + int(std::lround(value * 4096.0 / 256)), 0, 16383);
                    events.push_back({time, 0, {uint8_t(0xE0 | channel), uint8_t(bend & 0x7F), uint8_t(bend >> 7)}});
                } else if (number == 33) {
                    events.push_back({time, 0, {uint8_t(0xD0 | channel), whole}});
                } else if (number == 10) {
                    whole = uint8_t(value == 0 ? 64 : std::clamp(int(std::lround((value - 256) * 127.0 / 256)), 0, 127));
                    events.push_back({time, 0, {uint8_t(0xB0 | channel), 10, whole}});
                } else if (number >= 1 && number < 113) {
                    if (number >= 64 && number <= 67) whole = value > 0 ? 127 : 0;
                    events.push_back({time, 0, {uint8_t(0xB0 | channel), uint8_t(number), whole}});
                }
            };
            walk(at, std::min(at + size, f.b.size()), [&](uint32_t type, uint32_t w, size_t word, uint32_t) {
                uint32_t w2 = f.u32(word + 4);
                if (w == 0x60000000) return false;
                if (type == 0) time += w & 0xFFFFFF;
                if (type == 1) note(int(w >> 24 & 0x1F), int((w >> 18 & 0x3F) + 32), int(w >> 11 & 0x7F), w & 0x7FF);
                if (type == 2) control(int(w >> 24 & 0x1F), int(w >> 16 & 0xFF), int16_t(w));
                if (type == 9) note(int(w >> 16 & 0xFFF), int(w & 0xFFFF), int(w2 >> 22 & 0x7F), w2 & 0x3FFFFF);
                if (type == 10) control(int(w >> 16 & 0xFFF), int(w2 & 0xFFFF), int16_t(w));
                return true;
            });
            while (!durationLeft && durationRun < f.u32(stts.first + 4)) durationLeft = f.u32(stts.first + 8 + 8 * size_t(durationRun++));
            if (durationLeft) durationLeft--, start += f.u32(stts.first + 4 + 8 * size_t(durationRun));
        }
    }
    end = std::max(end, start);
    std::stable_sort(events.begin(), events.end(), [](const Event &a, const Event &b) { return a.time != b.time ? a.time < b.time : a.order < b.order; });

    std::vector<uint8_t> track = {0, 0xFF, 0x51, 3, 0x0F, 0x42, 0x40};  // a quarter note is 1,000,000 microseconds
    uint64_t last = 0;
    auto delta = [&](uint64_t time) {
        uint32_t d = uint32_t(time - last);
        last = time;
        for (int shift = 21; shift > 0; shift -= 7)
            if (d >> shift) track.push_back(uint8_t(d >> shift & 0x7F) | 0x80);
        track.push_back(d & 0x7F);
    };
    for (const Event &e : events) delta(e.time), track.insert(track.end(), e.bytes.begin(), e.bytes.end());
    delta(std::max(end, last));
    track.insert(track.end(), {0xFF, 0x2F, 0});
    std::vector<uint8_t> midi = {'M', 'T', 'h', 'd', 0, 0, 0, 6, 0, 0, 0, 1, uint8_t(scale >> 8), uint8_t(scale), 'M', 'T', 'r', 'k'};
    for (int shift = 24; shift >= 0; shift -= 8) midi.push_back(uint8_t(track.size() >> shift));
    midi.insert(midi.end(), track.begin(), track.end());
    return midi;
}
