// Movies a program writes: CreateMovieFile, a track and a media for each kind of data, AddMediaSample for each frame or run of sound, and
// AddMovieResource. The samples go into the file's 'mdat' as they come, and the 'moov' that describes them is written after them, by the
// QuickTime File Format specification. A sample is stored as the program gave it, with the description the program gave (its numbers
// turned to the file's byte order).
//
// Pictures are compressed as Photo - JPEG, PNG or raw. For any other compressor asked for, the frame is stored as Photo - JPEG and its
// description says so: the other compressors were QuickTime's, and today's players read JPEG.
#include "core/appkit/moviewriter.h"
#include "core/appkit/atoms.h"

#include "core/Log.h"
#include "core/Runtime.h"
#include "core/appkit/Carbon.h"
#include "core/thunks/Thunks.h"

#import <Cocoa/Cocoa.h>
#import <ImageIO/ImageIO.h>

#include <cstdio>
#include <memory>
#include <mutex>
#include <unordered_map>
#include <unordered_set>

#include <copyfile.h>
#include <sys/stat.h>
#include <unistd.h>

using b32::Call;
using b32::GuestAddr;

namespace {

constexpr int32_t kParamErr = -50, kInvalidMedia = -2008, kInvalidTrack = -2009, kInvalidMovie = -2010, kMovieToolboxUninitialized = -2020;
constexpr uint32_t kEpoch = 2082844800u;  // 1904 to 1970

struct Bytes : std::vector<uint8_t> {
    void u8(uint32_t v) { push_back(uint8_t(v)); }
    void u16(uint32_t v) { u8(v >> 8), u8(v); }
    void u32(uint32_t v) { u16(v >> 16), u16(v); }
    void u64(uint64_t v) { u32(uint32_t(v >> 32)), u32(uint32_t(v)); }
    void zeros(size_t n) { resize(size() + n); }
    void add(const std::vector<uint8_t> &b) { insert(end(), b.begin(), b.end()); }
    void box(uint32_t type, const Bytes &body) { u32(uint32_t(body.size() + 8)), u32(type), add(body); }
};

struct Run {  // what one AddMediaSample gave: one sample or more of the same size and duration
    uint64_t at = 0;
    uint32_t size = 0, count = 1, duration = 0, description = 1;
    int32_t shown = 0;  // its display offset
    bool sync = true;
};
struct Edit {
    int64_t start = 0, media = 0, lasts = 0;  // the start in the movie's scale, the others in the media's
    int32_t rate = 0x10000;
};
struct Movie;
struct Track {
    Movie *movie = nullptr;
    GuestAddr handle = 0;
    int32_t width = 0, height = 0;  // Fixed
    int16_t volume = 0x100;
    uint32_t type = 0;
    int32_t scale = 600, offset = 0;
    bool enabled = true;
    std::vector<Bytes> descriptions;
    std::vector<Run> runs;
    std::vector<Edit> edits;
    int64_t mediaDuration() const {
        int64_t all = 0;
        for (const Run &r : runs) all += int64_t(r.duration) * r.count;
        return all;
    }
};
struct Movie {
    GuestAddr handle = 0;
    std::string path;
    bool scratch = false;  // made with no file, so its samples wait in a temporary one
    FILE *file = nullptr;
    uint64_t end = 16;  // where the next sample goes, after 'wide' and the header of 'mdat'
    int32_t scale = 600;
    std::vector<std::unique_ptr<Track>> tracks;
};

std::recursive_mutex lock;
std::unordered_map<GuestAddr, std::unique_ptr<Movie>> movies;
std::unordered_map<GuestAddr, Track *> tracks;

Movie *movieOf(GuestAddr handle) {
    auto it = movies.find(handle);
    return it == movies.end() ? nullptr : it->second.get();
}
Track *trackOf(GuestAddr handle) {
    auto it = tracks.find(handle);
    return it == tracks.end() ? nullptr : it->second;
}
int64_t inMovie(const Track &t, int64_t media) { return t.scale == t.movie->scale ? media : llround(double(media) * t.movie->scale / t.scale); }
int64_t durationOf(const Track &t) {
    int64_t end = 0;
    for (const Edit &e : t.edits) end = std::max(end, e.start + inMovie(t, e.lasts));
    return end ? end + t.offset : 0;
}
int64_t durationOf(const Movie &m) {
    int64_t end = 0;
    for (auto &t : m.tracks) end = std::max(end, durationOf(*t));
    return end;
}

bool begin(Movie &m) {
    if (m.file) return true;
    if (m.path.empty()) {
        m.scratch = true;
        m.path = std::string([NSTemporaryDirectory() stringByAppendingPathComponent:[@"b32movie-" stringByAppendingString:NSUUID.UUID.UUIDString]].fileSystemRepresentation);
    }
    m.file = std::fopen(m.path.c_str(), "wb+");
    if (!m.file) return false;
    Bytes head;
    head.u32(8), head.u32('wide'), head.u32(8), head.u32('mdat');
    std::fwrite(head.data(), 1, head.size(), m.file);
    m.end = head.size();
    return true;
}
uint64_t append(Movie &m, const uint8_t *data, size_t size) {
    if (!begin(m)) return 0;
    const uint64_t at = m.end;
    fseeko(m.file, off_t(at), SEEK_SET);
    if (std::fwrite(data, 1, size, m.file) != size) return 0;
    m.end += size;
    return at;
}

void matrix(Bytes &b) {
    for (uint32_t v : {0x10000u, 0u, 0u, 0u, 0x10000u, 0u, 0u, 0u, 0x40000000u}) b.u32(v);
}
Bytes sampleTable(const Track &t) {
    Bytes table, stsd, stts, ctts, stss, stsc, stsz, stco;
    stsd.u32(0), stsd.u32(uint32_t(t.descriptions.size()));
    for (const Bytes &d : t.descriptions) stsd.add(d);
    // A run of sound counted in frames is stored with the sample size 1, as QuickTime wrote it: the description gives the size.
    bool counted = false, offsets = false, allSync = true;
    for (const Run &r : t.runs) counted = counted || (t.type == 'soun' && r.count > 1), offsets = offsets || r.shown, allSync = allSync && r.sync;
    std::vector<std::pair<uint32_t, uint32_t>> times;
    std::vector<std::pair<uint32_t, int32_t>> shown;
    uint32_t samples = 0;
    for (const Run &r : t.runs) {
        if (!times.empty() && times.back().second == r.duration) times.back().first += r.count;
        else times.push_back({r.count, r.duration});
        if (!shown.empty() && shown.back().second == r.shown) shown.back().first += r.count;
        else shown.push_back({r.count, r.shown});
        samples += r.count;
    }
    stts.u32(0), stts.u32(uint32_t(times.size()));
    for (auto &[count, lasts] : times) stts.u32(count), stts.u32(lasts);
    ctts.u32(0), ctts.u32(uint32_t(shown.size()));
    for (auto &[count, by] : shown) ctts.u32(count), ctts.u32(uint32_t(by));
    Bytes syncs, chunks, sizes, places;
    uint32_t number = 1, chunk = 1, entries = 0, syncCount = 0, last = 0, lastDescription = 0;
    bool wide = false;
    for (const Run &r : t.runs) wide = wide || r.at > 0xFFFFFFFFull;
    for (const Run &r : t.runs) {
        if (r.sync) for (uint32_t i = 0; i < r.count; i++) syncs.u32(number + i), syncCount++;
        if (r.count != last || r.description != lastDescription) chunks.u32(chunk), chunks.u32(r.count), chunks.u32(r.description), entries++;
        last = r.count, lastDescription = r.description;
        if (!counted) for (uint32_t i = 0; i < r.count; i++) sizes.u32(r.size / r.count);
        wide ? places.u64(r.at) : places.u32(uint32_t(r.at));
        number += r.count, chunk++;
    }
    stss.u32(0), stss.u32(syncCount), stss.add(syncs);
    stsc.u32(0), stsc.u32(entries), stsc.add(chunks);
    stsz.u32(0), stsz.u32(counted ? 1 : 0), stsz.u32(samples), stsz.add(sizes);
    stco.u32(0), stco.u32(uint32_t(t.runs.size())), stco.add(places);
    table.box('stsd', stsd), table.box('stts', stts);
    if (offsets) table.box('ctts', ctts);
    if (!allSync) table.box('stss', stss);
    table.box('stsc', stsc), table.box('stsz', stsz), table.box(wide ? 'co64' : 'stco', stco);
    return table;
}
Bytes trackBox(const Track &t, uint32_t id, uint32_t now) {
    Bytes trak, tkhd, edts, elst, mdia, mdhd, hdlr, minf, head, dhlr, dinf, dref, alias;
    tkhd.u32(t.enabled ? 0xF : 0xE), tkhd.u32(now), tkhd.u32(now), tkhd.u32(id), tkhd.u32(0), tkhd.u32(uint32_t(durationOf(t))), tkhd.zeros(8);
    tkhd.u16(0), tkhd.u16(0), tkhd.u16(t.type == 'soun' ? uint16_t(t.volume) : 0), tkhd.u16(0);
    matrix(tkhd), tkhd.u32(uint32_t(t.width)), tkhd.u32(uint32_t(t.height));
    trak.box('tkhd', tkhd);
    std::vector<Edit> edits = t.edits;
    std::sort(edits.begin(), edits.end(), [](const Edit &a, const Edit &b) { return a.start < b.start; });
    Bytes entries;
    uint32_t count = 0;
    int64_t at = -int64_t(t.offset);
    for (const Edit &e : edits) {
        if (e.start > at) entries.u32(uint32_t(e.start - at)), entries.u32(0xFFFFFFFF), entries.u32(0x10000), count++;  // nothing until then
        const int64_t lasts = inMovie(t, e.lasts);
        entries.u32(uint32_t(lasts)), entries.u32(uint32_t(e.media)), entries.u32(uint32_t(e.rate)), count++;
        at = e.start + lasts;
    }
    elst.u32(0), elst.u32(count), elst.add(entries);
    edts.box('elst', elst);
    if (count) trak.box('edts', edts);
    mdhd.u32(0), mdhd.u32(now), mdhd.u32(now), mdhd.u32(uint32_t(t.scale)), mdhd.u32(uint32_t(t.mediaDuration())), mdhd.u16(0), mdhd.u16(0);
    auto handler = [](Bytes &b, uint32_t kind, uint32_t type, const char *name) {
        b.u32(0), b.u32(kind), b.u32(type), b.u32('appl'), b.u32(0), b.u32(0), b.u8(uint32_t(strlen(name)));
        for (const char *p = name; *p; p++) b.u8(uint8_t(*p));
    };
    handler(hdlr, 'mhlr', t.type, t.type == 'vide' ? "Apple Video Media Handler" : t.type == 'soun' ? "Apple Sound Media Handler" : "Apple Media Handler");
    if (t.type == 'vide') head.u32(1), head.u16(0x40), head.u16(0x8000), head.u16(0x8000), head.u16(0x8000), minf.box('vmhd', head);
    else if (t.type == 'soun') head.u32(0), head.u16(0), head.u16(0), minf.box('smhd', head);
    else {
        Bytes gmin;
        gmin.u32(0), gmin.u16(0x40), gmin.u16(0x8000), gmin.u16(0x8000), gmin.u16(0x8000), gmin.u16(0), gmin.u16(0);
        head.box('gmin', gmin), minf.box('gmhd', head);
    }
    handler(dhlr, 'dhlr', 'alis', "Apple Alias Data Handler");
    minf.box('hdlr', dhlr);
    alias.u32(1);  // in this file
    dref.u32(0), dref.u32(1), dref.box('alis', alias);
    dinf.box('dref', dref), minf.box('dinf', dinf), minf.box('stbl', sampleTable(t));
    mdia.box('mdhd', mdhd), mdia.box('hdlr', hdlr), mdia.box('minf', minf);
    trak.box('mdia', mdia);
    return trak;
}
bool finish(Movie &m) {
    if (!begin(m)) return false;
    const uint32_t now = uint32_t(time(nullptr) + kEpoch);
    Bytes moov, mvhd, file;
    mvhd.u32(0), mvhd.u32(now), mvhd.u32(now), mvhd.u32(uint32_t(m.scale)), mvhd.u32(uint32_t(durationOf(m))), mvhd.u32(0x10000), mvhd.u16(0x100), mvhd.zeros(10);
    matrix(mvhd), mvhd.zeros(24), mvhd.u32(uint32_t(m.tracks.size() + 1));
    moov.box('mvhd', mvhd);
    uint32_t id = 1;
    for (auto &t : m.tracks) moov.box('trak', trackBox(*t, id++, now));
    file.box('moov', moov);
    fseeko(m.file, off_t(m.end), SEEK_SET);
    const bool written = std::fwrite(file.data(), 1, file.size(), m.file) == file.size();
    std::fflush(m.file);
    ftruncate(fileno(m.file), off_t(m.end + file.size()));
    Bytes head;
    const uint64_t data = m.end - 8;  // from the header of 'mdat', which follows the 8 bytes of 'wide'
    if (data <= 0xFFFFFFFFull) head.u32(8), head.u32('wide'), head.u32(uint32_t(data)), head.u32('mdat');
    else head.u32(1), head.u32('mdat'), head.u64(m.end);
    fseeko(m.file, 0, SEEK_SET);
    std::fwrite(head.data(), 1, head.size(), m.file);
    std::fflush(m.file);
    b32::log("movie written: %s, %zu tracks, %.2f s, %llu bytes of samples", m.path.c_str(), m.tracks.size(), double(durationOf(m)) / m.scale,
             (unsigned long long)(m.end - 16));
    return written && !std::ferror(m.file);
}

// A sample description from the guest's memory, in the file's byte order. The fields are those of ImageCompression.h, Movies.h and Sound.h.
Bytes description(Call &c, GuestAddr handle, uint32_t type) {
    Bytes out;
    const GuestAddr at = handle ? c.mem.read<uint32_t>(handle) : 0;
    const uint32_t size = at ? c.mem.read<uint32_t>(at) : 0;
    if (size < 16 || size > 1 << 20) return out;
    uint32_t p = 0;
    auto words = [&](int n) { for (; n > 0 && p + 4 <= size; n--, p += 4) out.u32(c.mem.read<uint32_t>(at + p)); };
    auto shorts = [&](int n) { for (; n > 0 && p + 2 <= size; n--, p += 2) out.u16(c.mem.read<uint16_t>(at + p)); };
    auto bytes = [&](uint32_t n) { for (; n > 0 && p < size; n--, p++) out.u8(c.mem.read<uint8_t>(at + p)); };
    words(3), shorts(1);
    out.u16(std::max<uint16_t>(1, c.mem.read<uint16_t>(at + 14))), p = 16;
    if (type == 'vide') {
        shorts(2), words(3), shorts(2), words(3), shorts(1), bytes(32), shorts(2);
    } else if (type == 'soun') {
        const uint16_t version = c.mem.read<uint16_t>(at + 16);
        shorts(2), words(1), shorts(4), words(1);
        if (version == 1) words(4);
        if (version == 2) {
            words(1);
            if (p + 8 <= size) out.u64(c.mem.read<uint64_t>(at + p)), p += 8;
            words(6);  // to 72, and the extensions after them are big-endian already (SoundDescriptionV2)
        }
    } else if (type == 'tmcd') {
        words(4);
    } else if (type == 'text') {
        words(2), shorts(7), words(1), shorts(3), bytes(2), shorts(4);
    }
    bytes(size - p);
    return out;
}
uint32_t descriptionNumber(Call &c, Track &t, GuestAddr handle) {
    Bytes d = description(c, handle, t.type);
    if (d.empty()) return 0;
    if (t.type == 'vide' && d.size() >= 48) std::fill(d.begin() + 44, d.begin() + 48, uint8_t(0));  // each frame's dataSize
    for (size_t i = 0; i < t.descriptions.size(); i++)
        if (t.descriptions[i] == d) return uint32_t(i + 1);
    t.descriptions.push_back(std::move(d));
    return uint32_t(t.descriptions.size());
}
int32_t addSample(Call &c, GuestAddr media, GuestAddr data, uint32_t size, uint32_t duration, int32_t shown, GuestAddr descriptionHandle, uint32_t count,
                  bool sync, int64_t *when) {
    std::lock_guard guard(lock);
    Track *t = trackOf(media);
    if (!t) return kInvalidMedia;
    if (!data || !count) return kParamErr;
    Run r{0, size, count, duration, descriptionNumber(c, *t, descriptionHandle), shown, sync};
    if (!r.description) return kParamErr;
    r.at = append(*t->movie, c.mem.ptr<uint8_t>(data), size);
    if (!r.at) return -34;  // dskFulErr
    if (when) *when = t->mediaDuration();
    t->runs.push_back(r);
    return 0;
}

// --- compression ---------------------------------------------------------------------------------------------------

struct Settings {
    uint32_t type = 'jpeg', quality = 0x300, temporal = 0x200;
    int16_t depth = 24;
    int32_t frameRate = 0, keyRate = 0;
};
struct Sequence {
    Settings settings;
    GuestAddr description = 0;
};
struct SoundSettings {
    uint32_t type = 'NONE', rate = 44100u << 16, inputRate = 0;  // the rates are UnsignedFixed
    uint16_t bits = 16, channels = 2;
    std::vector<uint8_t> codec;
};
struct Compressor {
    Settings settings;
    SoundSettings sound;
    Sequence sequence;
    GuestAddr data = 0;
    bool hasVideo = true, hasSound = false;
};
std::unordered_map<uint32_t, Sequence> compressing;
uint32_t nextSequence = 0x10001;  // clear of the decompression sequences' numbers
std::unordered_map<GuestAddr, Compressor> compressors;

uint32_t storedType(uint32_t asked) { return asked == 'raw ' || asked == 'png ' ? asked : 'jpeg'; }

bool encode(const std::vector<uint8_t> &rgb, int width, int height, const Settings &s, std::vector<uint8_t> &out) {
    out.clear();
    const uint32_t type = storedType(s.type);
    if (type == 'raw ') {
        const bool wide = s.depth == 32;
        const size_t row = wide ? size_t(width) * 4 : (size_t(width) * 3 + 1) & ~size_t(1);
        out.resize(row * size_t(height));
        for (int y = 0; y < height; y++) {
            const uint8_t *from = rgb.data() + size_t(y) * size_t(width) * 3;
            uint8_t *to = out.data() + size_t(y) * row;
            if (!wide) memcpy(to, from, size_t(width) * 3);
            else for (int x = 0; x < width; x++, to += 4, from += 3) to[0] = 0xFF, to[1] = from[0], to[2] = from[1], to[3] = from[2];
        }
        return true;
    }
    CGDataProviderRef provider = CGDataProviderCreateWithData(nullptr, rgb.data(), rgb.size(), nullptr);
    CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGImageRef image = CGImageCreate(size_t(width), size_t(height), 8, 24, size_t(width) * 3, space, kCGBitmapByteOrderDefault | kCGImageAlphaNone, provider, nullptr, false,
                                     kCGRenderingIntentDefault);
    CGColorSpaceRelease(space);
    CGDataProviderRelease(provider);
    if (!image) return false;
    NSMutableData *data = [NSMutableData data];
    CGImageDestinationRef to = CGImageDestinationCreateWithData((CFMutableDataRef)data, type == 'png ' ? CFSTR("public.png") : CFSTR("public.jpeg"), 1, nullptr);
    const double quality = std::max(0.2, std::min(1.0, double(s.quality) / 0x400));
    if (to) CGImageDestinationAddImage(to, image, (CFDictionaryRef) @{(id)kCGImageDestinationLossyCompressionQuality: @(quality)});
    const bool made = to && CGImageDestinationFinalize(to);
    if (to) CFRelease(to);
    CGImageRelease(image);
    if (made) out.assign(static_cast<const uint8_t *>(data.bytes), static_cast<const uint8_t *>(data.bytes) + data.length);
    return made;
}
// ImageDescription: idSize 0, cType 4, version 16, vendor 20, temporalQuality 24, spatialQuality 28, width 32, height 34, hRes 36, vRes 40, dataSize 44,
// frameCount 48, name 50 (Str31), depth 82, clutID 84.
void describe(Call &c, GuestAddr handle, const Settings &s, int width, int height, uint32_t dataSize) {
    if (!handle) return;
    b32::appkit::setHandleSize(c, handle, 86);
    const GuestAddr d = c.mem.read<uint32_t>(handle);
    std::memset(c.mem.ptr<uint8_t>(d), 0, 86);
    const uint32_t type = storedType(s.type);
    const char *name = type == 'raw ' ? "None" : type == 'png ' ? "PNG" : "Photo - JPEG";
    c.mem.write<uint32_t>(d, 86), c.mem.write<uint32_t>(d + 4, type), c.mem.write<uint32_t>(d + 20, 'appl');
    c.mem.write<uint32_t>(d + 24, 0), c.mem.write<uint32_t>(d + 28, s.quality);
    c.mem.write<int16_t>(d + 32, int16_t(width)), c.mem.write<int16_t>(d + 34, int16_t(height));
    c.mem.write<uint32_t>(d + 36, 72 << 16), c.mem.write<uint32_t>(d + 40, 72 << 16), c.mem.write<uint32_t>(d + 44, dataSize);
    c.mem.write<int16_t>(d + 48, 1), c.mem.write<uint8_t>(d + 50, uint8_t(strlen(name)));
    c.mem.copyIn(d + 51, name, uint32_t(strlen(name)));
    c.mem.write<int16_t>(d + 82, type == 'raw ' && s.depth == 32 ? 32 : 24), c.mem.write<int16_t>(d + 84, -1);
}
void noteType(uint32_t asked) {
    static std::unordered_set<uint32_t> noted;
    if (asked == storedType(asked) || !noted.insert(asked).second) return;
    const char name[5] = {char(asked >> 24), char(asked >> 16), char(asked >> 8), char(asked), 0};
    b32::log("compression '%s' asked for: stored as Photo - JPEG", name);
}
bool compress(Call &c, GuestAddr pixMap, GuestAddr rect, const Settings &s, GuestAddr descriptionHandle, std::vector<uint8_t> &out) {
    std::vector<uint8_t> rgb;
    int width = 0, height = 0;
    if (!b32::appkit::readPixMapRGB(c, pixMap, rect, rgb, width, height)) return false;
    noteType(s.type);
    if (!encode(rgb, width, height, s, out)) return false;
    describe(c, descriptionHandle, s, width, height, uint32_t(out.size()));
    return true;
}
Settings settingsOf(uint32_t type, uint32_t quality, int16_t depth) {
    Settings s;
    s.type = type ? type : 'jpeg', s.quality = quality, s.depth = depth == 32 ? 32 : 24;
    return s;
}

GuestAddr newMovie(b32::GuestHeap &heap, const std::string &path) {
    auto m = std::make_unique<Movie>();
    m->handle = heap.calloc(1, 16);
    m->path = path;
    const GuestAddr handle = m->handle;
    std::lock_guard guard(lock);
    movies[handle] = std::move(m);
    return handle;
}
int32_t createFile(b32::GuestHeap &heap, const std::string &path, uint32_t flags, GuestAddr *movie) {
    if (path.empty()) return -35;  // nsvErr
    // createMovieFileDeleteCurFile is the top bit. With no such flag a file of that name is dupFNErr.
    if (!(flags & 0x80000000u) && access(path.c_str(), F_OK) == 0) return -48;
    const GuestAddr made = newMovie(heap, path);
    std::lock_guard guard(lock);
    if (!begin(*movieOf(made))) {
        movies.erase(made);
        return -36;  // ioErr
    }
    *movie = made;
    return 0;
}

}  // namespace

namespace b32::appkit {
bool isWrittenMovie(GuestAddr movie) { std::lock_guard guard(lock); return movieOf(movie) != nullptr; }
bool isWrittenTrack(GuestAddr track) { std::lock_guard guard(lock); return trackOf(track) != nullptr; }
int32_t writtenScale(GuestAddr handle) {
    std::lock_guard guard(lock);
    if (Movie *m = movieOf(handle)) return m->scale;
    Track *t = trackOf(handle);
    return t ? t->scale : 0;
}
int32_t writtenDuration(GuestAddr handle) {
    std::lock_guard guard(lock);
    if (Movie *m = movieOf(handle)) return int32_t(::durationOf(*m));
    Track *t = trackOf(handle);
    return t ? int32_t(::durationOf(*t)) : 0;
}
int32_t writtenMediaDuration(GuestAddr handle) {
    std::lock_guard guard(lock);
    Track *t = trackOf(handle);
    return t ? int32_t(t->mediaDuration()) : 0;
}
GuestAddr writtenTrack(GuestAddr movie, int32_t index, uint32_t type) {
    std::lock_guard guard(lock);
    if (Movie *m = movieOf(movie))
        for (auto &t : m->tracks)
            if ((!type || t->type == type) && --index == 0) return t->handle;
    return 0;
}
GuestAddr writtenMovieOf(GuestAddr track) {
    std::lock_guard guard(lock);
    Track *t = trackOf(track);
    return t ? t->movie->handle : 0;
}
uint32_t writtenMediaType(GuestAddr track) {
    std::lock_guard guard(lock);
    Track *t = trackOf(track);
    return t ? t->type : 0;
}
void writtenDimensions(GuestAddr track, int32_t &width, int32_t &height) {
    std::lock_guard guard(lock);
    if (Track *t = trackOf(track)) width = t->width, height = t->height;
}
void setWrittenDimensions(GuestAddr track, int32_t width, int32_t height) {
    std::lock_guard guard(lock);
    if (Track *t = trackOf(track)) t->width = width, t->height = height;
}
bool disposeWrittenMovie(GuestHeap &heap, GuestAddr movie) {
    std::lock_guard guard(lock);
    Movie *m = movieOf(movie);
    if (!m) return false;
    if (m->file) std::fclose(m->file);
    if (m->scratch) unlink(m->path.c_str());
    for (auto &t : m->tracks) tracks.erase(t->handle), heap.free(t->handle);
    movies.erase(movie);
    heap.free(movie);
    return true;
}
GuestAddr newWrittenMovie(Call &c) { return newMovie(c.heap, ""); }
GuestAddr newWritableMovie(GuestHeap &heap, const std::string &path) {
    if (path.empty()) return newMovie(heap, "");
    GuestAddr movie = 0;
    createFile(heap, path, 0x80000000u, &movie);
    return movie;
}
std::string finishedMoviePath(GuestAddr movie) {
    {
        std::lock_guard guard(lock);
        if (Movie *m = movieOf(movie)) return finish(*m) ? m->path : std::string();
    }
    return movieSourcePath(movie);
}
bool flattenMovie(GuestAddr movie, const std::string &path) {
    const std::string from = finishedMoviePath(movie);
    if (from.empty() || path.empty()) return false;
    if (from != path) unlink(path.c_str());
    const bool done = from == path || copyfile(from.c_str(), path.c_str(), nullptr, COPYFILE_DATA) == 0;
    log("FlattenMovie to %s: %s", path.c_str(), done ? "written" : "failed");
    return done;
}
int32_t addWrittenSample(Call &c, GuestAddr media, GuestAddr data, uint32_t size, uint32_t duration, int32_t shown, GuestAddr descriptionHandle, uint32_t count,
                         bool sync, int64_t *when) {
    return addSample(c, media, data, size, duration, shown, descriptionHandle, count, sync, when);
}
int32_t addMovieImage(GuestHeap &heap, GuestAddr movie, const std::vector<uint8_t> &rgb, int width, int height, int64_t duration, int32_t scale, uint32_t type,
                      uint32_t quality, int32_t trackScale) {
    std::lock_guard guard(lock);
    Movie *m = movieOf(movie);
    if (!m) return kInvalidMovie;
    const Settings s = settingsOf(type, quality, 24);
    std::vector<uint8_t> data;
    noteType(s.type);
    if (!encode(rgb, width, height, s, data)) return -8960;  // codecErr
    Track *t = nullptr;
    for (auto &each : m->tracks)
        if (!t && each->type == 'vide') t = each.get();
    if (!t) {
        auto made = std::make_unique<Track>();
        t = made.get();
        t->movie = m, t->handle = heap.calloc(1, 16), t->width = width << 16, t->height = height << 16, t->type = 'vide';
        t->scale = trackScale > 0 ? trackScale : 600;
        tracks[t->handle] = t;
        m->tracks.push_back(std::move(made));
    }
    const uint32_t stored = storedType(s.type);
    const std::string name = stored == 'raw ' ? "None" : stored == 'png ' ? "PNG" : "Photo - JPEG";
    Bytes d;  // describe()'s fields, in the file's byte order
    d.u32(86), d.u32(stored), d.u32(0), d.u16(0), d.u16(1), d.u32(0), d.u32('appl'), d.u32(0), d.u32(s.quality), d.u16(uint32_t(width)), d.u16(uint32_t(height));
    d.u32(72 << 16), d.u32(72 << 16), d.u32(0), d.u16(1), d.u8(uint32_t(name.size()));
    d.insert(d.end(), name.begin(), name.end());
    d.zeros(82 - d.size()), d.u16(24), d.u16(0xFFFF);
    size_t number = 0;
    while (number < t->descriptions.size() && t->descriptions[number] != d) number++;
    if (number == t->descriptions.size()) t->descriptions.push_back(std::move(d));
    const int64_t lasts = std::max<int64_t>(1, scale > 0 ? llround(double(duration) * t->scale / scale) : duration);
    Run r{append(*m, data.data(), data.size()), uint32_t(data.size()), 1, uint32_t(lasts), uint32_t(number + 1), 0, true};
    if (!r.at) return -34;  // dskFulErr
    t->edits.push_back({durationOf(*t), t->mediaDuration(), lasts, 0x10000});
    t->runs.push_back(r);
    return 0;
}
void compressionSettings(GuestAddr component, uint32_t &quality, double &frameRate, int32_t &keyInterval) {
    std::lock_guard guard(lock);
    auto it = compressors.find(component);
    if (it == compressors.end()) return;
    quality = it->second.settings.quality, frameRate = it->second.settings.frameRate / 65536.0, keyInterval = it->second.settings.keyRate;
}
bool endCompressSequence(uint32_t sequence) { std::lock_guard guard(lock); return compressing.erase(sequence) != 0; }
GuestAddr newCompressionComponent(Call &c, uint32_t type, uint32_t subtype) {
    std::lock_guard guard(lock);
    const GuestAddr instance = c.heap.calloc(1, 16);
    Compressor &k = compressors[instance];
    k = {};
    k.hasSound = type == 'spit' || subtype == 'audi' || subtype == 'soun', k.hasVideo = type == 'spit' || !k.hasSound;
    return instance;
}
bool isCompressionComponent(GuestAddr instance) {
    std::lock_guard guard(lock);
    return compressors.count(instance) != 0;
}
bool closeCompressionComponent(GuestAddr instance) {
    forgetSoundSettings(instance);
    std::lock_guard guard(lock);
    return compressors.erase(instance) != 0;
}
}  // namespace b32::appkit

// OSErr CreateMovieFile(const FSSpec *, OSType creator, ScriptCode, long flags, short *resRefNum, Movie *newmovie)
B32_THUNK(_CreateMovieFile) {
    const std::string path = b32::appkit::specFilePath(c, c.args.ptr());
    c.args.u32(), c.args.u32();
    const uint32_t flags = c.args.u32();
    const GuestAddr refOut = c.args.ptr(), out = c.args.ptr();
    GuestAddr movie = 0;
    const int32_t status = createFile(c.heap, path, flags, &movie);
    b32::log("CreateMovieFile(%s): %d", path.c_str(), status);
    if (refOut) c.mem.write<int16_t>(refOut, status ? -1 : b32::appkit::newMovieFileRef(path));
    if (out) c.mem.write<uint32_t>(out, movie);
    c.ret(uint32_t(status));
}
// OSErr CreateMovieStorage(Handle dataRef, OSType, OSType creator, ScriptCode, long flags, DataHandler *, Movie *): the data handler is the movie.
B32_THUNK(_CreateMovieStorage) {
    const std::string path = b32::appkit::movieDataRefPath(c, c.args.ptr());
    c.args.u32(), c.args.u32(), c.args.u32();
    const uint32_t flags = c.args.u32();
    const GuestAddr handlerOut = c.args.ptr(), out = c.args.ptr();
    GuestAddr movie = 0;
    const int32_t status = createFile(c.heap, path, flags, &movie);
    b32::log("CreateMovieStorage(%s): %d", path.c_str(), status);
    if (handlerOut) c.mem.write<uint32_t>(handlerOut, movie);
    if (out) c.mem.write<uint32_t>(out, movie);
    c.ret(uint32_t(status));
}
B32_THUNK(_CloseMovieStorage) { c.ret(0); }
// OSErr AddMovieToStorage(Movie, DataHandler), AddMovieResource(Movie, short ref, short *resId, ConstStr255Param), UpdateMovieResource(Movie, short,
// short, ConstStr255Param): the movie's description after its samples. A movie opened from a file has it there already, but for
// a change (movieedit.mm).
namespace {
void writeMovie(Call &c, GuestAddr movie) {
    std::lock_guard guard(lock);
    Movie *m = movieOf(movie);
    c.ret(m ? (finish(*m) ? 0u : uint32_t(-36)) : uint32_t(b32::appkit::saveMovieChanges(movie)));
}
}  // namespace
B32_THUNK(_AddMovieToStorage) { writeMovie(c, c.args.ptr()); }
B32_THUNK(_UpdateMovieInStorage) { writeMovie(c, c.args.ptr()); }
B32_THUNK(_UpdateMovieResource) { writeMovie(c, c.args.ptr()); }
B32_THUNK(_AddMovieResource) {
    const GuestAddr movie = c.args.ptr();
    c.args.u32();
    if (GuestAddr id = c.args.ptr()) c.mem.write<int16_t>(id, 128);
    writeMovie(c, movie);
}
// void FlattenMovie(Movie, long, const FSSpec *, OSType, ScriptCode, long flags, short *resId, ConstStr255Param), and Movie FlattenMovieData(Movie, long, const
// FSSpec *, OSType, ScriptCode, long flags): the whole movie in one file, which is how both kinds are stored here.
B32_THUNK(_FlattenMovie) {
    const GuestAddr movie = c.args.ptr();
    c.args.u32();
    const std::string path = b32::appkit::specFilePath(c, c.args.ptr());
    c.args.u32(), c.args.u32(), c.args.u32();
    if (GuestAddr id = c.args.ptr()) c.mem.write<int16_t>(id, 128);
    b32::appkit::flattenMovie(movie, path);
}
B32_THUNK(_FlattenMovieData) {
    const GuestAddr movie = c.args.ptr();
    c.args.u32();
    const std::string path = b32::appkit::specFilePath(c, c.args.ptr());
    c.ret(b32::appkit::flattenMovie(movie, path) ? b32::appkit::openMovieAt(c, path) : 0);
}
// Track NewMovieTrack(Movie, Fixed width, Fixed height, short volume). A movie of NewMovie becomes a written one with its first track.
B32_THUNK(_NewMovieTrack) {
    const GuestAddr movie = c.args.ptr();
    const int32_t width = c.args.i32(), height = c.args.i32();
    const int16_t volume = int16_t(c.args.u32());
    std::lock_guard guard(lock);
    Movie *m = movieOf(movie);
    if (!m) return c.ret(0);
    auto t = std::make_unique<Track>();
    t->movie = m, t->handle = c.heap.calloc(1, 16), t->width = width, t->height = height, t->volume = volume;
    tracks[t->handle] = t.get();
    c.ret(t->handle);
    m->tracks.push_back(std::move(t));
}
B32_THUNK(_DisposeMovieTrack) {
    const GuestAddr handle = c.args.ptr();
    std::lock_guard guard(lock);
    Track *t = trackOf(handle);
    if (!t) return;
    auto &all = t->movie->tracks;
    tracks.erase(handle);
    all.erase(std::remove_if(all.begin(), all.end(), [&](auto &p) { return p.get() == t; }), all.end());
    c.heap.free(handle);
}
// Media NewTrackMedia(Track, OSType mediaType, TimeScale, Handle dataRef, OSType dataRefType)
B32_THUNK(_NewTrackMedia) {
    const GuestAddr handle = c.args.ptr();
    const uint32_t type = c.args.u32();
    const int32_t scale = c.args.i32();
    std::lock_guard guard(lock);
    Track *t = trackOf(handle);
    if (!t) return c.ret(0);
    t->type = type, t->scale = scale > 0 ? scale : 600;
    c.ret(handle);
}
B32_THUNK(_BeginMediaEdits) { c.ret(b32::appkit::isWrittenTrack(c.args.ptr()) ? 0u : uint32_t(kInvalidMedia)); }
B32_THUNK(_EndMediaEdits) { c.ret(b32::appkit::isWrittenTrack(c.args.ptr()) ? 0u : uint32_t(kInvalidMedia)); }
B32_THUNK(_SetMediaTimeScale) {
    const GuestAddr media = c.args.ptr();
    const int32_t scale = c.args.i32();
    std::lock_guard guard(lock);
    if (Track *t = trackOf(media); t && scale > 0) t->scale = scale;
}
B32_THUNK(_SetMovieTimeScale) {
    const GuestAddr movie = c.args.ptr();
    const int32_t scale = c.args.i32();
    std::lock_guard guard(lock);
    if (Movie *m = movieOf(movie); m && scale > 0) {
        for (auto &t : m->tracks)
            for (Edit &e : t->edits) e.start = llround(double(e.start) * scale / m->scale);
        m->scale = scale;
    }
}
B32_THUNK(_SetTrackOffset) {
    const GuestAddr track = c.args.ptr();
    const int32_t offset = c.args.i32();
    std::lock_guard guard(lock);
    if (Track *t = trackOf(track)) t->offset = offset;
}
// OSErr AddMediaSample(Media, Handle dataIn, long inOffset, unsigned long size, TimeValue durationPerSample, SampleDescriptionHandle, long numberOfSamples, short
// flags, TimeValue *sampleTime)
B32_THUNK(_AddMediaSample) {
    const GuestAddr media = c.args.ptr(), handle = c.args.ptr();
    const uint32_t offset = c.args.u32(), size = c.args.u32(), duration = c.args.u32();
    const GuestAddr descriptionHandle = c.args.ptr();
    const uint32_t count = c.args.u32();
    const int16_t flags = int16_t(c.args.u32());
    const GuestAddr whenOut = c.args.ptr();
    const GuestAddr data = handle ? c.mem.read<uint32_t>(handle) : 0;
    int64_t when = 0;
    const int32_t status = addSample(c, media, data ? data + offset : 0, size, duration, 0, descriptionHandle, count, !(flags & 1), &when);
    if (whenOut) c.mem.write<int32_t>(whenOut, int32_t(when));
    c.ret(uint32_t(status));
}
// OSErr AddMediaSample2(Media, const UInt8 *, ByteCount, TimeValue64 duration, TimeValue64 displayOffset, SampleDescriptionHandle, ItemCount, MediaSampleFlags,
// TimeValue64 *sampleDecodeTime)
B32_THUNK(_AddMediaSample2) {
    const GuestAddr media = c.args.ptr(), data = c.args.ptr();
    const uint32_t size = c.args.u32();
    const int64_t duration = int64_t(c.args.u64()), shown = int64_t(c.args.u64());
    const GuestAddr descriptionHandle = c.args.ptr();
    const uint32_t count = c.args.u32(), flags = c.args.u32();
    const GuestAddr whenOut = c.args.ptr();
    int64_t when = 0;
    const int32_t status = addSample(c, media, data, size, uint32_t(duration), int32_t(shown), descriptionHandle, count, !(flags & 1), &when);
    if (whenOut) c.mem.write<int64_t>(whenOut, when);
    c.ret(uint32_t(status));
}
// OSErr InsertMediaIntoTrack(Track, TimeValue trackStart, TimeValue mediaTime, TimeValue mediaDuration, Fixed rate): a start of -1 is the track's end.
B32_THUNK(_InsertMediaIntoTrack) {
    const GuestAddr track = c.args.ptr();
    const int32_t start = c.args.i32(), media = c.args.i32(), lasts = c.args.i32(), rate = c.args.i32();
    std::lock_guard guard(lock);
    Track *t = trackOf(track);
    if (!t) return c.ret(uint32_t(kInvalidTrack));
    t->edits.push_back({start < 0 ? durationOf(*t) : start, media, lasts, rate ? rate : 0x10000});
    c.ret(0);
}
// The movie's user data: accepted and not stored. UserData GetMovieUserData(Movie), OSErr AddUserData(UserData, Handle, OSType), AddUserDataText(UserData, Handle,
// OSType, long index, short language), SetUserDataItem(UserData, void *, long, OSType, long), GetUserData(UserData, Handle, OSType, long), short CountUserDataType.
B32_THUNK(_GetMovieUserData) { c.ret(c.args.ptr()); }
B32_THUNK(_AddUserData) { c.ret(0); }
B32_THUNK(_AddUserDataText) { c.ret(0); }
B32_THUNK(_SetUserDataItem) { c.ret(0); }
B32_THUNK(_RemoveUserData) { c.ret(0); }
B32_THUNK(_CountUserDataType) { c.ret(0); }
B32_THUNK(_GetUserData) { c.ret(uint32_t(-2026)); }  // userDataItemNotFound

// OSErr GetMaxCompressionSize(PixMapHandle, const Rect *, short depth, CodecQ, CodecType, CompressorComponent, long *size): room for the raw pixels and more.
B32_THUNK(_GetMaxCompressionSize) {
    const GuestAddr pixMap = c.args.ptr(), rect = c.args.ptr();
    for (int i = 0; i < 4; i++) c.args.u32();
    const GuestAddr out = c.args.ptr(), map = pixMap ? c.mem.read<uint32_t>(pixMap) : 0, r = rect ? rect : map ? map + 6 : 0;
    if (!r || !out) return c.ret(uint32_t(kParamErr));
    const int height = c.mem.read<int16_t>(r + 4) - c.mem.read<int16_t>(r), width = c.mem.read<int16_t>(r + 6) - c.mem.read<int16_t>(r + 2);
    c.mem.write<int32_t>(out, std::max(0, width) * std::max(0, height) * 4 + 65536);
    c.ret(0);
}
// OSErr CompressImage(PixMapHandle, const Rect *, CodecQ, CodecType, ImageDescriptionHandle, Ptr data), and FCompressImage, which has more to say.
namespace {
void compressTo(Call &c, GuestAddr pixMap, GuestAddr rect, const Settings &s, GuestAddr descriptionHandle, GuestAddr data) {
    std::lock_guard guard(lock);
    std::vector<uint8_t> out;
    if (!data || !compress(c, pixMap, rect, s, descriptionHandle, out)) return c.ret(uint32_t(-8960));  // codecErr
    c.mem.copyIn(data, out.data(), uint32_t(out.size()));
    c.ret(0);
}
}  // namespace
B32_THUNK(_CompressImage) {
    const GuestAddr pixMap = c.args.ptr(), rect = c.args.ptr();
    const uint32_t quality = c.args.u32(), type = c.args.u32();
    const GuestAddr descriptionHandle = c.args.ptr(), data = c.args.ptr();
    compressTo(c, pixMap, rect, settingsOf(type, quality, 24), descriptionHandle, data);
}
B32_THUNK(_FCompressImage) {
    const GuestAddr pixMap = c.args.ptr(), rect = c.args.ptr();
    const int16_t depth = int16_t(c.args.u32());
    const uint32_t quality = c.args.u32(), type = c.args.u32();
    for (int i = 0; i < 6; i++) c.args.u32();  // the codec, its colour table, the flags, the buffer's size and two procedures
    const GuestAddr descriptionHandle = c.args.ptr(), data = c.args.ptr();
    compressTo(c, pixMap, rect, settingsOf(type, quality, depth), descriptionHandle, data);
}
// OSErr CompressSequenceBegin(ImageSequence *, PixMapHandle src, PixMapHandle prev, const Rect *, const Rect *, short depth, CodecType, CompressorComponent, CodecQ
// spatial, CodecQ temporal, long keyFrameRate, CTabHandle, CodecFlags, ImageDescriptionHandle). Each frame is a key frame.
B32_THUNK(_CompressSequenceBegin) {
    const GuestAddr out = c.args.ptr(), pixMap = c.args.ptr();
    c.args.ptr();
    const GuestAddr rect = c.args.ptr();
    c.args.ptr();
    const int16_t depth = int16_t(c.args.u32());
    const uint32_t type = c.args.u32();
    c.args.u32();
    const uint32_t quality = c.args.u32();
    for (int i = 0; i < 4; i++) c.args.u32();
    const GuestAddr descriptionHandle = c.args.ptr();
    std::lock_guard guard(lock);
    Sequence s{settingsOf(type, quality, depth), descriptionHandle};
    std::vector<uint8_t> rgb;
    int width = 0, height = 0;
    if (!out || !b32::appkit::readPixMapRGB(c, pixMap, rect, rgb, width, height)) return c.ret(uint32_t(kParamErr));
    noteType(type);
    describe(c, descriptionHandle, s.settings, width, height, 0);
    c.mem.write<uint32_t>(out, nextSequence);
    compressing[nextSequence++] = s;
    c.ret(0);
}
// OSErr CompressSequenceFrame(ImageSequence, PixMapHandle, const Rect *, CodecFlags, Ptr data, long *dataSize, UInt8 *similarity, ICMCompletionProcRecordPtr): a
// similarity of 0 is a key frame.
B32_THUNK(_CompressSequenceFrame) {
    const uint32_t id = c.args.u32();
    const GuestAddr pixMap = c.args.ptr(), rect = c.args.ptr();
    c.args.u32();
    const GuestAddr data = c.args.ptr(), sizeOut = c.args.ptr(), similarity = c.args.ptr();
    std::lock_guard guard(lock);
    auto it = compressing.find(id);
    std::vector<uint8_t> out;
    if (it == compressing.end() || !data) return c.ret(uint32_t(kParamErr));
    if (!compress(c, pixMap, rect, it->second.settings, it->second.description, out)) return c.ret(uint32_t(-8960));
    c.mem.copyIn(data, out.data(), uint32_t(out.size()));
    if (sizeOut) c.mem.write<int32_t>(sizeOut, int32_t(out.size()));
    if (similarity) c.mem.write<uint8_t>(similarity, 0);
    c.ret(0);
}

// The standard compression component. Its settings start as Photo - JPEG at high quality, and SCRequestSequenceSettings and SCRequestImageSettings, which showed
// QuickTime's dialog, leave them so. SCGetInfo and SCSetInfo: 'sptl' SCSpatialSettings { CodecType, CodecComponent, short depth, CodecQ }, 'tprl' SCTemporalSettings
// { CodecQ, Fixed frameRate, long keyFrameRate }.
B32_THUNK(_SCDefaultPixMapSettings) { c.ret(0); }
B32_THUNK(_SCDefaultPictHandleSettings) { c.ret(0); }
B32_THUNK(_SCSetTestImagePixMap) { c.ret(0); }
B32_THUNK(_SCSetTestImagePictHandle) { c.ret(0); }
B32_THUNK(_SCRequestSequenceSettings) { c.ret(0); }
B32_THUNK(_SCRequestImageSettings) { c.ret(0); }
B32_THUNK(_SCGetInfo) {
    const GuestAddr instance = c.args.ptr();
    const uint32_t kind = c.args.u32();
    const GuestAddr info = c.args.ptr();
    std::lock_guard guard(lock);
    auto it = compressors.find(instance);
    if (it == compressors.end() || !info) return c.ret(uint32_t(kParamErr));
    const Settings &s = it->second.settings;
    if (kind == 'sptl') {
        c.mem.write<uint32_t>(info, s.type), c.mem.write<uint32_t>(info + 4, 0);
        c.mem.write<int16_t>(info + 8, s.depth), c.mem.write<uint32_t>(info + 10, s.quality);
        return c.ret(0);
    }
    if (kind == 'tprl') {
        c.mem.write<uint32_t>(info, s.temporal), c.mem.write<int32_t>(info + 4, s.frameRate), c.mem.write<int32_t>(info + 8, s.keyRate);
        return c.ret(0);
    }
    const SoundSettings &sound = it->second.sound;
    if (kind == 'ssct') return c.mem.write<uint32_t>(info, sound.type), c.ret(0);
    if (kind == 'ssrt') return c.mem.write<uint32_t>(info, sound.rate), c.ret(0);
    if (kind == 'ssir') return c.mem.write<uint32_t>(info, sound.inputRate), c.ret(0);
    if (kind == 'ssss') return c.mem.write<uint16_t>(info, sound.bits), c.ret(0);
    if (kind == 'sscc') return c.mem.write<uint16_t>(info, sound.channels), c.ret(0);
    if (kind == 'cdec') {  // a new handle, the program's to dispose of
        const GuestAddr handle = sound.codec.empty() ? 0 : b32::appkit::newHandleOfSize(c, uint32_t(sound.codec.size()));
        if (handle) c.mem.copyIn(c.mem.read<uint32_t>(handle), sound.codec.data(), uint32_t(sound.codec.size()));
        return c.mem.write<uint32_t>(info, handle), c.ret(0);
    }
    c.ret(uint32_t(-8971));  // scTypeNotFoundErr
}
B32_THUNK(_SCSetInfo) {
    const GuestAddr instance = c.args.ptr();
    const uint32_t kind = c.args.u32();
    const GuestAddr info = c.args.ptr();
    std::lock_guard guard(lock);
    auto it = compressors.find(instance);
    if (it == compressors.end()) return c.ret(uint32_t(kParamErr));
    Settings &s = it->second.settings;
    if (kind == 'sptl' && info) {
        s.type = c.mem.read<uint32_t>(info), s.depth = c.mem.read<int16_t>(info + 8), s.quality = c.mem.read<uint32_t>(info + 10);
        if (!s.type) s.type = 'jpeg';
    }
    if (kind == 'tprl' && info) s.temporal = c.mem.read<uint32_t>(info), s.frameRate = c.mem.read<int32_t>(info + 4), s.keyRate = c.mem.read<int32_t>(info + 8);
    // A sound's: its compressor, rate, input rate, sample size, channels, and the compressor's settings, a Handle.
    SoundSettings &sound = it->second.sound;
    if (kind == 'ssct' && info) sound.type = c.mem.read<uint32_t>(info);
    if (kind == 'ssrt' && info) sound.rate = c.mem.read<uint32_t>(info);
    if (kind == 'ssir' && info) sound.inputRate = c.mem.read<uint32_t>(info);
    if (kind == 'ssss' && info) sound.bits = c.mem.read<uint16_t>(info);
    if (kind == 'sscc' && info) sound.channels = c.mem.read<uint16_t>(info);
    if (kind == 'cdec' && info) {
        const GuestAddr handle = c.mem.read<uint32_t>(info), at = handle ? c.mem.read<uint32_t>(handle) : 0;
        const uint32_t size = at ? b32::appkit::handleSizeOf(c, handle) : 0;
        sound.codec.assign(size ? c.mem.ptr<uint8_t>(at) : nullptr, size ? c.mem.ptr<uint8_t>(at) + size : nullptr);
        uint32_t bitRate = 0, channels = 0;
        double rate = 0;
        if (b32::appkit::readAudioSettings(sound.codec.data(), sound.codec.size(), bitRate, rate, channels)) {  // they say what the sound is made
            if (rate && rate < 65536) sound.rate = uint32_t(rate * 65536);
            if (channels) sound.channels = uint16_t(channels);
        }
    }
    c.ret(0);
}
B32_THUNK(_SCCompressSequenceBegin) {
    const GuestAddr instance = c.args.ptr(), pixMap = c.args.ptr(), rect = c.args.ptr(), out = c.args.ptr();
    std::lock_guard guard(lock);
    auto it = compressors.find(instance);
    std::vector<uint8_t> rgb;
    int width = 0, height = 0;
    if (it == compressors.end() || !b32::appkit::readPixMapRGB(c, pixMap, rect, rgb, width, height)) return c.ret(uint32_t(kParamErr));
    Compressor &k = it->second;
    k.sequence = {k.settings, b32::appkit::newHandleOfSize(c, 86)};
    k.data = b32::appkit::newHandleOfSize(c, 4);
    noteType(k.settings.type);
    describe(c, k.sequence.description, k.settings, width, height, 0);
    if (out) c.mem.write<uint32_t>(out, k.sequence.description);
    c.ret(0);
}
B32_THUNK(_SCCompressSequenceFrame) {
    const GuestAddr instance = c.args.ptr(), pixMap = c.args.ptr(), rect = c.args.ptr(), dataOut = c.args.ptr(), sizeOut = c.args.ptr(), notSync = c.args.ptr();
    std::lock_guard guard(lock);
    auto it = compressors.find(instance);
    std::vector<uint8_t> out;
    if (it == compressors.end() || !it->second.data) return c.ret(uint32_t(kParamErr));
    Compressor &k = it->second;
    if (!compress(c, pixMap, rect, k.sequence.settings, k.sequence.description, out)) return c.ret(uint32_t(-8960));
    b32::appkit::setHandleSize(c, k.data, uint32_t(out.size()));
    c.mem.copyIn(c.mem.read<uint32_t>(k.data), out.data(), uint32_t(out.size()));
    if (dataOut) c.mem.write<uint32_t>(dataOut, k.data);
    if (sizeOut) c.mem.write<int32_t>(sizeOut, int32_t(out.size()));
    if (notSync) c.mem.write<int16_t>(notSync, 0);
    c.ret(0);
}
B32_THUNK(_SCCompressSequenceEnd) { c.ret(0); }
// ComponentResult SCCompressImage(ComponentInstance, PixMapHandle, const Rect *, ImageDescriptionHandle *, Handle *)
B32_THUNK(_SCCompressImage) {
    const GuestAddr instance = c.args.ptr(), pixMap = c.args.ptr(), rect = c.args.ptr(), descriptionOut = c.args.ptr(), dataOut = c.args.ptr();
    std::lock_guard guard(lock);
    auto it = compressors.find(instance);
    if (it == compressors.end()) return c.ret(uint32_t(kParamErr));
    const GuestAddr described = b32::appkit::newHandleOfSize(c, 86);
    std::vector<uint8_t> out;
    if (!compress(c, pixMap, rect, it->second.settings, described, out)) return c.ret(uint32_t(-8960));
    const GuestAddr data = b32::appkit::newHandleOfSize(c, uint32_t(out.size()));
    c.mem.copyIn(c.mem.read<uint32_t>(data), out.data(), uint32_t(out.size()));
    if (descriptionOut) c.mem.write<uint32_t>(descriptionOut, described);
    if (dataOut) c.mem.write<uint32_t>(dataOut, data);
    c.ret(0);
}

// TimeValue64 GetMediaDisplayDuration(Media), GetMediaDecodeDuration(Media), Track GetMediaTrack(Media), OSErr ExtendMediaDecodeDurationToDisplayEndTime(Media,
// Boolean *changed): the last sample's time is as long as it shows here. short QTGetPixelFormatDepthForImageDescription(OSType).
B32_THUNK(_GetMediaDisplayDuration) { c.ret64(uint64_t(b32::appkit::writtenMediaDuration(c.args.ptr()))); }
B32_THUNK(_GetMediaDecodeDuration) { c.ret64(uint64_t(b32::appkit::writtenMediaDuration(c.args.ptr()))); }
B32_THUNK(_GetMediaTrack) { c.ret(c.args.ptr()); }
B32_THUNK(_ExtendMediaDecodeDurationToDisplayEndTime) {
    c.args.ptr();
    if (GuestAddr changed = c.args.ptr()) c.mem.write<uint8_t>(changed, 0);
    c.ret(0);
}
B32_THUNK(_QTGetPixelFormatDepthForImageDescription) {
    const uint32_t format = c.args.u32();
    c.ret(format == 32 || format == 'BGRA' || format == 'RGBA' || format == 'ABGR' ? 32 : 24);
}

// ComponentResult SCGetSettingsAsAtomContainer(ComponentInstance, QTAtomContainer *), SCSetSettingsFromAtomContainer(ComponentInstance, QTAtomContainer), and the
// movie exporter's MovieExportGetSettingsAsAtomContainer and MovieExportSetSettingsFromAtomContainer: a 'vide' atom with the SCSpatialSettings and
// SCTemporalSettings, and a 'soun' atom with the sound's kind, rate, size and channels, as SCGetInfo has them and in big-endian order. 'osbd' (this program's)
// has the sound's whole AudioStreamBasicDescription.
namespace {
struct BigEndian {
    std::vector<uint8_t> bytes;
    size_t at = 0;
    BigEndian &put(uint32_t v, int size = 4) {
        for (int i = size - 1; i >= 0; i--) bytes.push_back(uint8_t(v >> (8 * i)));
        return *this;
    }
    uint32_t get(int size = 4) {
        uint32_t v = 0;
        for (int i = 0; i < size; i++) v = v << 8 | (at < bytes.size() ? bytes[at++] : 0);
        return v;
    }
};
void getSettings(Call &c) {
    const GuestAddr instance = c.args.ptr(), out = c.args.ptr();
    const AudioStreamBasicDescription format = b32::appkit::soundFormat(instance);
    std::lock_guard guard(lock);
    auto it = compressors.find(instance);
    if (it == compressors.end() || !out) return c.ret(uint32_t(kParamErr));
    const Compressor &k = it->second;
    const Settings &s = k.settings;
    using b32::appkit::insertAtom;
    const GuestAddr container = b32::appkit::newAtomContainer(c);
    if (k.hasVideo) {
        const uint32_t video = insertAtom(c, container, 0, 'vide', 1);
        insertAtom(c, container, video, 'sptl', 1, BigEndian().put(s.type).put(0).put(uint16_t(s.depth), 2).put(s.quality).bytes);
        insertAtom(c, container, video, 'tprl', 1, BigEndian().put(s.temporal).put(uint32_t(s.frameRate)).put(uint32_t(s.keyRate)).bytes);
    }
    if (k.hasSound) {
        const uint32_t sound = insertAtom(c, container, 0, 'soun', 1);
        insertAtom(c, container, sound, 'ssct', 1, BigEndian().put(k.sound.type).bytes);
        insertAtom(c, container, sound, 'ssrt', 1, BigEndian().put(k.sound.rate).bytes);
        insertAtom(c, container, sound, 'ssss', 1, BigEndian().put(k.sound.bits, 2).bytes);
        insertAtom(c, container, sound, 'sscc', 1, BigEndian().put(k.sound.channels, 2).bytes);
        BigEndian whole;
        whole.put(uint32_t(format.mSampleRate)).put(format.mFormatID).put(format.mFormatFlags).put(format.mBytesPerPacket).put(format.mFramesPerPacket);
        whole.put(format.mBytesPerFrame).put(format.mChannelsPerFrame).put(format.mBitsPerChannel);
        insertAtom(c, container, sound, 'osbd', 1, whole.bytes);
    }
    c.mem.write<uint32_t>(out, container);
    c.ret(0);
}
void setSettings(Call &c) {
    const GuestAddr instance = c.args.ptr(), container = c.args.ptr();
    using b32::appkit::findAtom;
    auto read = [&](uint32_t parent, uint32_t type, BigEndian &to) {
        const uint32_t atom = parent ? findAtom(c, container, parent, type) : 0;
        if (atom) to.bytes = b32::appkit::atomData(c, container, atom);
        return !to.bytes.empty();
    };
    BigEndian spatial, temporal, kind, rate, bits, channels, whole;
    if (const uint32_t sound = findAtom(c, container, 0, 'soun')) {
        read(sound, 'ssct', kind), read(sound, 'ssrt', rate), read(sound, 'ssss', bits), read(sound, 'sscc', channels);
        if (read(sound, 'osbd', whole)) {
            AudioStreamBasicDescription f = {};
            f.mSampleRate = whole.get(), f.mFormatID = whole.get(), f.mFormatFlags = whole.get(), f.mBytesPerPacket = whole.get(), f.mFramesPerPacket = whole.get();
            f.mBytesPerFrame = whole.get(), f.mChannelsPerFrame = whole.get(), f.mBitsPerChannel = whole.get();
            b32::appkit::setSoundFormat(instance, f);
        }
    }
    std::lock_guard guard(lock);
    auto it = compressors.find(instance);
    if (it == compressors.end()) return c.ret(uint32_t(kParamErr));
    Settings &s = it->second.settings;
    const uint32_t video = findAtom(c, container, 0, 'vide');
    if (read(video, 'sptl', spatial)) {
        s.type = spatial.get() ?: 'jpeg', spatial.get(), s.depth = int16_t(spatial.get(2)), s.quality = spatial.get();
    }
    if (read(video, 'tprl', temporal)) s.temporal = temporal.get(), s.frameRate = int32_t(temporal.get()), s.keyRate = int32_t(temporal.get());
    SoundSettings &sound = it->second.sound;
    if (!kind.bytes.empty()) sound.type = kind.get();
    if (!rate.bytes.empty()) sound.rate = rate.get();
    if (!bits.bytes.empty()) sound.bits = uint16_t(bits.get(2));
    if (!channels.bytes.empty()) sound.channels = uint16_t(channels.get(2));
    c.ret(0);
}
}  // namespace
B32_THUNK(_SCGetSettingsAsAtomContainer) { getSettings(c); }
B32_THUNK(_SCSetSettingsFromAtomContainer) { setSettings(c); }
B32_THUNK(_MovieExportGetSettingsAsAtomContainer) { getSettings(c); }
B32_THUNK(_MovieExportSetSettingsFromAtomContainer) { setSettings(c); }
