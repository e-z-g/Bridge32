// A change to a movie that came from a file, saved in the file. The changes served are to the picture's track, another image description
// (SetMediaSampleDescription) and the sizes for its aperture modes ('tapt', GenerateTrackApertureModeDimensions), as JES Extensifier
// makes to give a movie its color, field and pixel aspect data.
//
// A movie file is a list of atoms, each a size, a type and its contents, all big-endian. 'moov' describes the movie, and its sample
// tables name places in the file, so the rest of the file must not move. The new 'moov' is written at the file's end, and then the old
// one's type is made 'free', the type of an atom to pass over (QuickTime File Format, "Movie Atoms" and "Free Space Atoms").
#include "core/Log.h"
#include "core/Runtime.h"
#include "core/appkit/Carbon.h"
#include "core/appkit/moviewriter.h"
#include "core/thunks/Thunks.h"
#import <CoreMedia/CoreMedia.h>
#include <cstdio>
#include <cstring>
#include <mutex>
#include <optional>
#include <unordered_map>
#include <vector>
using b32::Call;
using b32::GuestAddr;

namespace {
using Bytes = std::vector<uint8_t>;
constexpr int32_t kWriteError = -61, kBadParameter = -50, kFileNotFound = -43;
constexpr size_t kLargestDescription = 64u << 20;

std::mutex lock;
struct Change {
    Bytes description;                                 // the picture's image description as the file is to have it, or empty
    enum { Kept, Removed, Generated } sizes = Kept;    // the track's 'tapt'
};
std::unordered_map<GuestAddr, Change> changed;  // by movie

uint32_t big32(const uint8_t *p) { return uint32_t(p[0]) << 24 | uint32_t(p[1]) << 16 | uint32_t(p[2]) << 8 | p[3]; }
void putBig32(uint8_t *p, uint32_t v) { p[0] = uint8_t(v >> 24), p[1] = uint8_t(v >> 16), p[2] = uint8_t(v >> 8), p[3] = uint8_t(v); }

struct Atom {
    uint32_t type;
    size_t at, size;
};
// The atoms from `from` to `to`, or nothing when they do not fill the space. Four zeros can end a list.
std::optional<std::vector<Atom>> atomsIn(const Bytes &b, size_t from, size_t to) {
    std::vector<Atom> found;
    while (from + 8 <= to) {
        const uint32_t size = big32(&b[from]);
        if (size < 8 || size > to - from) return std::nullopt;
        found.push_back({big32(&b[from + 4]), from, size});
        from += size;
    }
    return found;
}
const Atom *named(const std::vector<Atom> &atoms, uint32_t type) {
    for (const Atom &a : atoms)
        if (a.type == type) return &a;
    return nullptr;
}
// The 'moov' with its first picture track's one description replaced. Nothing when it has another form.
std::optional<Bytes> withDescription(const Bytes &moov, const Bytes &description) {
    const auto tracks = atomsIn(moov, 8, moov.size());
    if (!tracks) return std::nullopt;
    for (const Atom &trak : *tracks) {
        if (trak.type != 'trak') continue;
        std::vector<Atom> path{trak};
        bool picture = false;
        for (uint32_t type : {'mdia', 'minf', 'stbl', 'stsd'}) {
            const auto inside = atomsIn(moov, path.back().at + 8, path.back().at + path.back().size);
            const Atom *next = inside ? named(*inside, type) : nullptr;
            if (!next) break;
            if (type == 'minf')
                if (const Atom *handler = named(*inside, 'hdlr'); handler && handler->size >= 20) picture = big32(&moov[handler->at + 16]) == 'vide';
            path.push_back(*next);
        }
        if (path.size() != 5 || !picture) continue;
        // 'stsd': its size and type, version and flags, the count, then the descriptions.
        const Atom &stsd = path.back();
        if (stsd.size < 32 || big32(&moov[stsd.at + 12]) != 1) return std::nullopt;
        const size_t old = stsd.at + 16, oldSize = big32(&moov[old]);
        if (oldSize < 16 || oldSize > stsd.size - 16) return std::nullopt;
        Bytes entry = description;
        std::memcpy(&entry[8], &moov[old + 8], 8);  // the reserved bytes and the number of the media's file
        Bytes out(moov.begin(), moov.begin() + long(old));
        out.insert(out.end(), entry.begin(), entry.end());
        out.insert(out.end(), moov.begin() + long(old + oldSize), moov.end());
        const int64_t more = int64_t(entry.size()) - int64_t(oldSize);
        for (const Atom &a : path) putBig32(&out[a.at], uint32_t(int64_t(a.size) + more));
        putBig32(&out[0], uint32_t(out.size()));
        return out;
    }
    return std::nullopt;
}
// The first picture track, by its handler.
std::optional<Atom> pictureTrack(const Bytes &moov) {
    const auto tracks = atomsIn(moov, 8, moov.size());
    if (!tracks) return std::nullopt;
    for (const Atom &trak : *tracks) {
        if (trak.type != 'trak') continue;
        const auto parts = atomsIn(moov, trak.at + 8, trak.at + trak.size);
        const Atom *mdia = parts ? named(*parts, 'mdia') : nullptr;
        const auto media = mdia ? atomsIn(moov, mdia->at + 8, mdia->at + mdia->size) : std::nullopt;
        const Atom *handler = media ? named(*media, 'hdlr') : nullptr;
        if (handler && handler->size >= 20 && big32(&moov[handler->at + 16]) == 'vide') return trak;
    }
    return std::nullopt;
}
Bytes descriptionIn(const Bytes &moov) {
    const std::optional<Atom> trak = pictureTrack(moov);
    if (!trak) return {};
    Atom at = *trak;
    for (uint32_t type : {'mdia', 'minf', 'stbl', 'stsd'}) {
        const auto inside = atomsIn(moov, at.at + 8, at.at + at.size);
        const Atom *next = inside ? named(*inside, type) : nullptr;
        if (!next) return {};
        at = *next;
    }
    if (at.size < 24) return {};
    const uint32_t size = big32(&moov[at.at + 16]);
    if (size < 16 || size > at.size - 16) return {};
    return {moov.begin() + long(at.at + 16), moov.begin() + long(at.at + 16 + size)};
}
// The track's 'tapt', or nothing.
Bytes sizesIn(const Bytes &moov) {
    const std::optional<Atom> trak = pictureTrack(moov);
    const auto parts = trak ? atomsIn(moov, trak->at + 8, trak->at + trak->size) : std::nullopt;
    const Atom *a = parts ? named(*parts, 'tapt') : nullptr;
    return a ? Bytes(moov.begin() + long(a->at), moov.begin() + long(a->at + a->size)) : Bytes();
}
// 'tapt': the picture's size with its pixel aspect and clean aperture ('clef'), with its pixel aspect ('prof') and as encoded ('enof'), each
// after a version and flags, as two Fixed (MoviesFormat.h). Core Media works them out from the description.
Bytes sizesFor(const Bytes &description) {
    CMVideoFormatDescriptionRef format = nullptr;
    if (CMVideoFormatDescriptionCreateFromBigEndianImageDescriptionData(kCFAllocatorDefault, description.data(), description.size(), kCFStringEncodingMacRoman,
                                                                        kCMImageDescriptionFlavor_QuickTimeMovie, &format) != noErr || !format)
        return {};
    Bytes b(8 + 3 * 20, 0);
    putBig32(&b[0], uint32_t(b.size())), putBig32(&b[4], 'tapt');
    size_t at = 8;
    for (auto [type, aspect, clean] : {std::tuple{'clef', true, true}, std::tuple{'prof', true, false}, std::tuple{'enof', false, false}}) {
        const CGSize size = CMVideoFormatDescriptionGetPresentationDimensions(format, aspect, clean);
        putBig32(&b[at], 20), putBig32(&b[at + 4], uint32_t(type));
        putBig32(&b[at + 12], uint32_t(int32_t(size.width * 65536 + 0.5))), putBig32(&b[at + 16], uint32_t(int32_t(size.height * 65536 + 0.5)));
        at += 20;
    }
    CFRelease(format);
    return b;
}
// The 'moov' with its picture track's 'tapt' replaced by another, or by none. A new one follows the track's header.
std::optional<Bytes> withSizes(const Bytes &moov, const Bytes &sizes) {
    const std::optional<Atom> trak = pictureTrack(moov);
    const auto parts = trak ? atomsIn(moov, trak->at + 8, trak->at + trak->size) : std::nullopt;
    if (!parts) return std::nullopt;
    Bytes track(moov.begin() + long(trak->at), moov.begin() + long(trak->at) + 8);
    for (const Atom &a : *parts) {
        if (a.type == 'tapt') continue;
        track.insert(track.end(), moov.begin() + long(a.at), moov.begin() + long(a.at + a.size));
        if (a.type == 'tkhd') track.insert(track.end(), sizes.begin(), sizes.end());
    }
    putBig32(&track[0], uint32_t(track.size()));
    Bytes out(moov.begin(), moov.begin() + long(trak->at));
    out.insert(out.end(), track.begin(), track.end());
    out.insert(out.end(), moov.begin() + long(trak->at + trak->size), moov.end());
    putBig32(&out[0], uint32_t(out.size()));
    return out;
}
// The file's 'moov' and where it is. The file is as long as `end`.
int32_t readMoov(FILE *file, off_t end, Bytes &moov, off_t &moovAt) {
    moovAt = -1;
    for (off_t at = 0; at + 8 <= end;) {
        uint8_t head[16] = {};
        fseeko(file, at, SEEK_SET);
        if (std::fread(head, 1, 16, file) < 8) return kWriteError;
        uint64_t size = big32(head);
        if (size == 1) size = uint64_t(big32(head + 8)) << 32 | big32(head + 12);
        // An atom of size 0 goes to the end of the file, and nothing can be written after it.
        if (size < 8 || size > uint64_t(end - at)) return kBadParameter;
        if (big32(head + 4) == 'moov' && moovAt < 0) {
            if (size > kLargestDescription) return kBadParameter;
            moovAt = at, moov.resize(size);
            fseeko(file, at, SEEK_SET);
            if (std::fread(moov.data(), 1, moov.size(), file) != moov.size()) return kWriteError;
        }
        at += off_t(size);
        if (at < end && end - at < 8) return kBadParameter;
    }
    return moovAt < 0 ? kBadParameter : 0;
}
int32_t save(const std::string &path, const Change &change) {
    FILE *file = std::fopen(path.c_str(), "r+b");
    if (!file) return kFileNotFound;
    struct Closer {
        FILE *f;
        ~Closer() { std::fclose(f); }
    } closer{file};
    fseeko(file, 0, SEEK_END);
    const off_t end = ftello(file);
    off_t moovAt = -1;
    Bytes moov;
    if (const int32_t status = readMoov(file, end, moov, moovAt)) return status;
    std::optional<Bytes> fresh = moov;
    if (!change.description.empty()) fresh = withDescription(*fresh, change.description);
    if (fresh && change.sizes != Change::Kept) {
        const Bytes sizes = change.sizes == Change::Generated ? sizesFor(descriptionIn(*fresh)) : Bytes();
        if (change.sizes == Change::Generated && sizes.empty()) return kBadParameter;
        fresh = withSizes(*fresh, sizes);
    }
    if (!fresh) return kBadParameter;
    fseeko(file, end, SEEK_SET);
    if (std::fwrite(fresh->data(), 1, fresh->size(), file) != fresh->size() || std::fflush(file) != 0) {
        ftruncate(fileno(file), end);
        return kWriteError;
    }
    fseeko(file, moovAt + 4, SEEK_SET);
    return std::fwrite("free", 1, 4, file) == 4 && std::fflush(file) == 0 ? 0 : kWriteError;
}
// An image description between the program's byte order and the file's: the header's fields, but not its text.
void header(Call &c, GuestAddr d, Bytes &b) {
    putBig32(&b[0], uint32_t(b.size()));
    for (uint32_t at : {4u, 8u, 20u, 24u, 28u, 36u, 40u, 44u}) putBig32(&b[at], c.mem.read<uint32_t>(d + at));
    for (uint32_t at : {12u, 14u, 16u, 18u, 32u, 34u, 48u, 82u, 84u}) {
        const uint16_t v = c.mem.read<uint16_t>(d + at);
        b[at] = uint8_t(v >> 8), b[at + 1] = uint8_t(v);
    }
}
}  // namespace

bool b32::appkit::changedImageDescription(GuestAddr movie, std::vector<uint8_t> &description) {
    std::lock_guard guard(lock);
    const auto it = changed.find(movie);
    if (it == changed.end() || it->second.description.empty()) return false;
    description = it->second.description;
    return true;
}
void b32::appkit::forgetMovieChanges(GuestAddr movie) {
    std::lock_guard guard(lock);
    changed.erase(movie);
}
// 0 for a movie with no change, whose file has it as it is.
int32_t b32::appkit::saveMovieChanges(GuestAddr movie) {
    Change change;
    {
        std::lock_guard guard(lock);
        const auto it = changed.find(movie);
        if (it == changed.end()) return 0;
        change = it->second;
    }
    const std::string path = movieSourcePath(movie);
    const int32_t status = path.empty() ? kFileNotFound : save(path, change);
    b32::log("a changed movie saved in %s: %d", path.c_str(), status);
    if (status == 0) forgetMovieChanges(movie);
    return status;
}

// void SetMediaSampleDescription(Media, long index, SampleDescriptionHandle): the picture's first description.
B32_THUNK(_SetMediaSampleDescription) {
    const GuestAddr media = c.args.ptr();
    const int32_t index = c.args.i32();
    const GuestAddr handle = c.args.ptr(), d = handle ? c.mem.read<uint32_t>(handle) : 0;
    const uint32_t size = d ? c.mem.read<uint32_t>(d) : 0;
    if (media <= 8 || index != 1 || size < 86 || size > 1u << 24) return b32::log("SetMediaSampleDescription: only a picture's first is served");
    Bytes b(c.mem.ptr<uint8_t>(d), c.mem.ptr<uint8_t>(d) + size);
    header(c, d, b);
    std::lock_guard guard(lock);
    changed[b32::appkit::movieOfTrack(media)].description = std::move(b);
}
// OSErr OpenMovieStorage(Handle dataRef, OSType, long flags, DataHandler *): a data handler that UpdateMovieInStorage and CloseMovieStorage
// are given. The movie has its file here already, so it is only not 0.
B32_THUNK(_OpenMovieStorage) {
    const std::string path = b32::appkit::movieDataRefPath(c, c.args.ptr());
    c.args.u32(), c.args.u32();
    const GuestAddr out = c.args.ptr();
    if (path.empty()) return c.ret(uint32_t(kFileNotFound));
    if (out) c.mem.write<uint32_t>(out, c.heap.calloc(1, 16));
    c.ret(0);
}
// A movie's 'tapt' as it is to be saved, or nothing.
static Bytes sizesOf(GuestAddr movie) {
    Change change;
    {
        std::lock_guard guard(lock);
        if (const auto it = changed.find(movie); it != changed.end()) change = it->second;
    }
    if (change.sizes == Change::Removed) return {};
    FILE *file = std::fopen(b32::appkit::movieSourcePath(movie).c_str(), "rb");
    if (!file) return {};
    fseeko(file, 0, SEEK_END);
    Bytes moov;
    off_t at;
    const bool read = readMoov(file, ftello(file), moov, at) == 0;
    std::fclose(file);
    if (!read) return {};
    return change.sizes == Change::Generated ? sizesFor(change.description.empty() ? descriptionIn(moov) : change.description) : sizesIn(moov);
}
bool b32::appkit::movieHasApertureModes(GuestAddr movie) { return !sizesOf(movie).empty(); }
bool b32::appkit::movieApertureSize(GuestAddr movie, uint32_t type, uint32_t size[2]) {
    const Bytes sizes = sizesOf(movie);
    const auto parts = sizes.empty() ? std::nullopt : atomsIn(sizes, 8, sizes.size());
    const Atom *a = parts ? named(*parts, type) : nullptr;
    if (!a || a->size < 20) return false;
    size[0] = big32(&sizes[a->at + 12]), size[1] = big32(&sizes[a->at + 16]);
    return true;
}
// OSErr GenerateTrackApertureModeDimensions(Track), RemoveTrackApertureModeDimensions(Track). QuickTime could look in the media for a missing
// pixel aspect and clean aperture too, which is not done here.
B32_THUNK(_GenerateTrackApertureModeDimensions) {
    const GuestAddr track = c.args.ptr();
    if (track <= 8) return c.ret(uint32_t(kBadParameter));
    std::lock_guard guard(lock);
    changed[b32::appkit::movieOfTrack(track)].sizes = Change::Generated;
    c.ret(0);
}
B32_THUNK(_RemoveTrackApertureModeDimensions) {
    const GuestAddr track = c.args.ptr();
    if (track <= 8) return c.ret(uint32_t(kBadParameter));
    const bool has = b32::appkit::movieHasApertureModes(b32::appkit::movieOfTrack(track));
    std::lock_guard guard(lock);
    if (has || changed.count(b32::appkit::movieOfTrack(track))) changed[b32::appkit::movieOfTrack(track)].sizes = has ? Change::Removed : changed[b32::appkit::movieOfTrack(track)].sizes;
    c.ret(0);
}
// void SetTrackClipRgn(Track, RgnHandle): no track is clipped here (GetTrackClipRgn).
B32_THUNK(_SetTrackClipRgn) {}
