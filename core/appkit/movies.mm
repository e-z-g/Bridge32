// QuickTime's Movie Toolbox on AVFoundation. A movie's sound plays on an AVAudioPlayer (Nanosaur 2's songs,
// .m4a). A movie with a picture opened through NewMovieFromDataRef (Unity 3's UnityQTPlayback plug-in: Frederic -
// Resurrection of Music) has its frames decoded by an AVAssetReader as 32-bit BGRA, and MoviesTask writes the frame
// due by the movie's clock into the movie's GWorld (SetMovieGWorld), in the movie box (its natural size at 0,0 unless
// SetMovieBox moves it), in the GWorld's own pixel format. NewMovieFromFile opens one too: a frame drawn into a
// window's port (the screen's pixels) is put on screen with the window (Heat Stroke's intro in a REALbasic
// MoviePlayer, a controller's movie, drawn as MCIdle is called).
//
// A guest Movie is a small guest block standing for the player. Times are in QuickTime's default movie time
// scale, 600 a second.
#include "Carbon.h"
#include "moviewriter.h"
#include "QuickDraw.h"

#include "core/Log.h"
#include "core/Runtime.h"
#include "core/objc/Bridge.h"
#include "core/objc/Dispatch.h"
#include "core/thunks/Thunks.h"

#import <AppKit/AppKit.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreImage/CoreImage.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>

#include <sys/stat.h>
#include <AudioToolbox/AudioToolbox.h>
#include <OpenGL/OpenGL.h>
#include <OpenGL/gl.h>
#include <OpenGL/glext.h>
#include <mach/mach_time.h>

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <unistd.h>
#include <cstring>
#include <mutex>
#include <string>
#include <unordered_map>
#include <vector>

using namespace b32;

// A Standard MIDI File opened as a movie (JetDucks' music, NewMovieFromFile on Resources/midi/*.mid): QuickTime
// played one through its General MIDI synthesizer. AVAudioPlayer reads no MIDI, so an AVMIDIPlayer on macOS's
// default sound bank plays it, behind the AVAudioPlayer calls the movie thunks make (play, pause, stop, the
// position, duration, loops, playing and volume). AVMIDIPlayer has no volume of its own, so the volume is kept and
// read back only.
@interface B32MIDIMoviePlayer : NSObject {
    AVMIDIPlayer *midi_;
    float volume_;
    NSInteger loops_;
    NSUInteger generation_;  // counted on each stop and pause, so a finished play's loop does not start again
    NSURL *url_;
}
@property(nonatomic, assign) id<AVAudioPlayerDelegate> delegate;
@property(nonatomic, readonly) NSURL *url;
@property(nonatomic) float rate;
@property(nonatomic) BOOL enableRate;
- (instancetype)initWithURL:(NSURL *)url;
- (instancetype)initWithData:(NSData *)data;
@property(nonatomic) NSTimeInterval currentTime;
@property(nonatomic, readonly) NSTimeInterval duration;
@property(nonatomic) NSInteger numberOfLoops;
@property(nonatomic, readonly, getter=isPlaying) BOOL playing;
@property(nonatomic) float volume;
- (BOOL)prepareToPlay;
- (BOOL)play;
- (void)pause;
- (void)stop;
@end

@implementation B32MIDIMoviePlayer
@synthesize delegate = delegate_, enableRate = enableRate_;
- (instancetype)initWithURL:(NSURL *)url {
    if ((self = [self initWithData:[NSData dataWithContentsOfURL:url]])) url_ = [url retain];
    return self;
}
- (NSURL *)url { return url_; }
- (float)rate { return midi_.rate; }
- (void)setRate:(float)rate { midi_.rate = rate; }
- (instancetype)initWithData:(NSData *)data {
    if (!(self = [super init])) return nil;
    NSError *error = nil;
    midi_ = data ? [[AVMIDIPlayer alloc] initWithData:data soundBankURL:nil error:&error] : nil;
    if (!midi_) {
        [self release];
        return nil;
    }
    volume_ = 1;
    return self;
}
- (void)dealloc {
    [midi_ stop];
    [midi_ release];
    [url_ release];
    [super dealloc];
}
- (NSTimeInterval)currentTime { return midi_.currentPosition; }
- (void)setCurrentTime:(NSTimeInterval)time { midi_.currentPosition = time; }
- (NSTimeInterval)duration { return midi_.duration; }
- (NSInteger)numberOfLoops { return loops_; }
- (void)setNumberOfLoops:(NSInteger)loops { loops_ = loops; }
- (BOOL)isPlaying { return midi_.playing; }
- (float)volume { return volume_; }
- (void)setVolume:(float)volume { volume_ = volume; }
- (BOOL)prepareToPlay {
    [midi_ prepareToPlay];
    return YES;
}
- (BOOL)play {
    NSUInteger generation = generation_;
    B32MIDIMoviePlayer *player = [self retain];
    [midi_ play:^{
        dispatch_async(dispatch_get_main_queue(), ^{
            if (player->generation_ == generation && player->loops_ != 0 && !player->midi_.playing) {
                if (player->loops_ > 0) player->loops_--;
                player->midi_.currentPosition = 0;
                [player play];
            } else if (player->generation_ == generation && !player->midi_.playing) {
                [player.delegate audioPlayerDidFinishPlaying:(AVAudioPlayer *)player successfully:YES];
            }
            [player release];
        });
    }];
    return YES;
}
- (void)pause {
    generation_++;
    [midi_ stop];
}
- (void)stop {
    generation_++;
    [midi_ stop];
}
@end

// An NSSound of a Standard MIDI File. QuickTime read those for NSSound, and today's -init... answers nil for one (Midi Sheet Music writes a MIDI file and plays it so).
@interface B32MIDISound : NSSound <AVAudioPlayerDelegate> {
    B32MIDIMoviePlayer *player_;
    BOOL paused_;
}
- (instancetype)initWithMIDI:(NSData *)data;
@end
@implementation B32MIDISound
- (instancetype)initWithMIDI:(NSData *)data {
    if (!(self = [super init])) return nil;
    player_ = [[B32MIDIMoviePlayer alloc] initWithData:data];
    if (!player_) {
        [self release];
        return nil;
    }
    player_.delegate = self;
    return self;
}
- (void)dealloc {
    player_.delegate = nil;
    [player_ stop];
    [player_ release];
    [super dealloc];
}
- (BOOL)play {
    if (player_.playing) return NO;
    if (!paused_) player_.currentTime = 0;
    paused_ = NO;
    return [player_ play];
}
- (BOOL)pause {
    if (!player_.playing) return NO;
    paused_ = YES;
    [player_ pause];
    return YES;
}
- (BOOL)resume { return paused_ && [self play]; }
- (BOOL)stop {
    const BOOL was = player_.playing || paused_;
    paused_ = NO;
    [player_ stop];
    return was;
}
- (BOOL)isPlaying { return player_.playing || paused_; }
- (NSTimeInterval)duration { return player_.duration; }
- (NSTimeInterval)currentTime { return player_.currentTime; }
- (void)setCurrentTime:(NSTimeInterval)time { player_.currentTime = time; }
- (float)volume { return player_.volume; }
- (void)setVolume:(float)volume { player_.volume = volume; }
- (BOOL)loops { return player_.numberOfLoops != 0; }
- (void)setLoops:(BOOL)loops { player_.numberOfLoops = loops ? -1 : 0; }
- (void)audioPlayerDidFinishPlaying:(AVAudioPlayer *)player successfully:(BOOL)done {
    if ([(id)self.delegate respondsToSelector:@selector(sound:didFinishPlaying:)]) [self.delegate sound:self didFinishPlaying:done];
}
@end
namespace {
// NSSound's three ways to begin with sound data, each with a B32MIDISound for a file whose first bytes are MThd.
template <typename... Rest> void soundsOfMIDI(SEL selector, NSData *(*dataOf)(id)) {
    Method method = class_getInstanceMethod(NSSound.class, selector);
    if (!method) return;
    auto original = reinterpret_cast<id (*)(id, SEL, id, Rest...)>(method_getImplementation(method));
    method_setImplementation(method, imp_implementationWithBlock(^id(id sound, id from, Rest... rest) {
        NSData *data = from ? dataOf(from) : nil;
        if (data.length < 14 || std::memcmp(data.bytes, "MThd", 4)) return original(sound, selector, from, rest...);
        [sound release];
        return [[B32MIDISound alloc] initWithMIDI:data];
    }));
}
NSData *startOfFile(NSString *path) { return [NSData dataWithContentsOfFile:path options:NSDataReadingMappedIfSafe error:nil]; }
__attribute__((constructor)) void letSoundsBeMIDI() {
    soundsOfMIDI<BOOL>(@selector(initWithContentsOfFile:byReference:), [](id path) { return startOfFile(path); });
    soundsOfMIDI<BOOL>(@selector(initWithContentsOfURL:byReference:), [](id url) { return [url isFileURL] ? startOfFile([url path]) : (NSData *)nil; });
    soundsOfMIDI<>(@selector(initWithData:), [](id data) { return (NSData *)data; });
}
}  // namespace

namespace {
constexpr int32_t kFnfErr = -43, kInvalidMovie = -2010;
constexpr double kTimeScale = 600;

std::mutex moviesLock;
std::unordered_map<int16_t, std::string> movieFiles;  // OpenMovieFile's reference number -> path
int16_t nextMovieFile = 1;
std::unordered_map<GuestAddr, AVAudioPlayer *> movies;
std::unordered_map<GuestAddr, bool> started;  // StartMovie called since the last StopMovie
std::unordered_map<GuestAddr, std::string> dataRefs;  // the QTNewDataReference... calls' handles -> path

// A movie with a picture: its frames, its clock and where it draws.
struct MoviePicture {
    AVURLAsset *asset = nil;
    AVAssetReader *reader = nil;
    AVAssetReaderTrackOutput *output = nil;
    CMSampleBufferRef pending = nullptr;  // the next frame, not yet due
    CVPixelBufferRef shown = nullptr;     // the last frame drawn, for a redraw
    double duration = 0;
    int width = 0, height = 0;            // natural size
    int16_t box[4] = {0, 0, 0, 0};        // top, left, bottom, right
    GuestAddr port = 0;                   // SetMovieGWorld's
    GuestAddr context = 0;                // a QuickTime visual context the frames go to instead (NewMovieFromProperties)
    bool running = false;
    double startedAt = 0, offset = 0;     // host uptime when started; movie time then (or when stopped)
    double now() const { return running ? offset + (NSProcessInfo.processInfo.systemUptime - startedAt) : offset; }
};
std::unordered_map<GuestAddr, MoviePicture *> pictures;
std::unordered_map<GuestAddr, std::string> movieSources;  // under moviesLock: the file each movie came from

// A pixel buffer visual context (QTPixelBufferContextCreate): the pixel format and size its images are given in (0 for
// the movie's natural size), and the latest frame the movie's clock has reached, as decoded (BGRA).
// An OpenGL texture context (QTOpenGLTextureContextCreate) hands them out as textures in its CGL context instead. A
// QTMovie's frames come from an AVPlayerItemVideoOutput on its player (SetMovieVisualContext with the movie's
// quickTimeMovie: The Fall Trilogy's videos).
struct VisualContext {
    OSType format = kCVPixelFormatType_32ARGB;
    int width = 0, height = 0;
    CVPixelBufferRef latest = nullptr;
    bool fresh = false;
    CGLContextObj cgl = nullptr;              // an OpenGL texture context's
    AVPlayerItemVideoOutput *output = nil;    // a QTMovie's frames
    AVPlayerItem *item = nil;                 // the item the output is on
    GuestAddr available = 0, availableRefCon = 0;  // QTVisualContextSetImageAvailableCallback's
    AVAssetImageGenerator *stills = nil;      // for the frames of a QTMovie that is not running
    double still = -1;                        // the time of the last of them
};
std::unordered_map<GuestAddr, double> movieTargets;  // under moviesLock: the time a QTMovie that is not running was last set to
std::unordered_map<GuestAddr, VisualContext *> visualContexts;  // under moviesLock
// -[QTMovie quickTimeMovie]'s handles: the AVPlayer of the QTMovie behind each (nil for a movie that is sound only).
std::unordered_map<GuestAddr, AVPlayer *> qtMoviePlayers;  // under moviesLock
std::unordered_map<GuestAddr, AVAudioPlayer *> qtMovieSounds;  // the same for the ones that are sound only

// The AVPlayer of a QTMovie whose -quickTimeMovie a call of the Movie Toolbox is given, nil for any other movie.
AVPlayer *videoPlayerOf(GuestAddr movie) {
    std::lock_guard guard(moviesLock);
    auto it = qtMoviePlayers.find(movie);
    return it == qtMoviePlayers.end() ? nil : it->second;
}
uint32_t inMovieScale(CMTime t) {
    return CMTIME_IS_NUMERIC(t) ? uint32_t(std::max<int64_t>(CMTimeConvertScale(t, int32_t(kTimeScale), kCMTimeRoundingMethod_RoundHalfAwayFromZero).value, 0)) : 0;
}
AVAudioPlayer *playerOf(GuestAddr movie) {
    std::lock_guard guard(moviesLock);
    if (auto sound = qtMovieSounds.find(movie); sound != qtMovieSounds.end()) return sound->second;
    auto it = movies.find(movie);
    return it == movies.end() ? nil : it->second;
}
MoviePicture *pictureOf(GuestAddr movie) {
    std::lock_guard guard(moviesLock);
    auto it = pictures.find(movie);
    return it == pictures.end() ? nullptr : it->second;
}
// (Re)starts reading frames at the beginning.
bool openReader(MoviePicture *p) {
    if (p->pending) CFRelease(p->pending), p->pending = nullptr;
    [p->reader cancelReading];
    [p->reader release], p->reader = nil;
    [p->output release], p->output = nil;
    AVAssetTrack *track = [p->asset tracksWithMediaType:AVMediaTypeVideo].firstObject;
    NSError *error = nil;
    AVAssetReader *reader = track ? [[AVAssetReader alloc] initWithAsset:p->asset error:&error] : nil;
    if (!reader) return false;
    auto *output = [[AVAssetReaderTrackOutput alloc]
        initWithTrack:track outputSettings:@{(id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA)}];
    output.alwaysCopiesSampleData = NO;
    [reader addOutput:output];
    if (![reader startReading]) {
        [output release];
        [reader release];
        return false;
    }
    p->reader = reader;
    p->output = output;
    return true;
}
// Writes a BGRA frame into the port's PixMap, scaled into the movie box and clipped to the PixMap's bounds.
// PixMap: baseAddr 0, rowBytes 4, bounds 6, pixelSize 32, pixelFormat 38 (QTNewGWorldFromPtr's format).
void drawFrame(Call &c, MoviePicture *p, CVPixelBufferRef image) {
    if (!p->port) return;
    GuestAddr handle = c.mem.read<uint32_t>(p->port + b32::appkit::kPortPixMap);
    GuestAddr map = handle ? c.mem.read<uint32_t>(handle) : 0;
    if (!map) return;
    GuestAddr base = c.mem.read<uint32_t>(map);
    uint32_t rowBytes = c.mem.read<uint16_t>(map + 4) & 0x3fff;
    int16_t top = c.mem.read<int16_t>(map + 6), left = c.mem.read<int16_t>(map + 8);
    int16_t bottom = c.mem.read<int16_t>(map + 10), right = c.mem.read<int16_t>(map + 12);
    int16_t pixelSize = c.mem.read<int16_t>(map + 32);
    uint32_t format = c.mem.read<uint32_t>(map + 38);
    if (format == 0 || format <= 32) format = pixelSize == 32 ? 'ARGB' : pixelSize == 24 ? 24 : 0;
    int bytes = format == 24 ? 3 : (format == 'ARGB' || format == 'BGRA' || format == 'RGBA' || format == 'ABGR') ? 4 : 0;
    if (!base || !bytes) return;
    int boxW = p->box[3] - p->box[1], boxH = p->box[2] - p->box[0];
    if (boxW <= 0 || boxH <= 0) return;
    CVPixelBufferLockBaseAddress(image, kCVPixelBufferLock_ReadOnly);
    const uint8_t *src = static_cast<const uint8_t *>(CVPixelBufferGetBaseAddress(image));
    size_t srcRow = CVPixelBufferGetBytesPerRow(image);
    int srcW = int(CVPixelBufferGetWidth(image)), srcH = int(CVPixelBufferGetHeight(image));
    int x0 = std::max<int>(p->box[1], left), x1 = std::min<int>(p->box[3], right);
    int y0 = std::max<int>(p->box[0], top), y1 = std::min<int>(p->box[2], bottom);
    for (int y = y0; y < y1 && src; y++) {
        const uint8_t *line = src + size_t((y - p->box[0]) * srcH / boxH) * srcRow;
        uint8_t *out = c.mem.ptr<uint8_t>(base + uint32_t(y - top) * rowBytes) + (x0 - left) * bytes;
        for (int x = x0; x < x1; x++, out += bytes) {
            const uint8_t *px = line + size_t((x - p->box[1]) * srcW / boxW) * 4;  // B, G, R, A
            switch (format) {
            case 24: out[0] = px[2], out[1] = px[1], out[2] = px[0]; break;
            case 'ARGB': out[0] = 0xff, out[1] = px[2], out[2] = px[1], out[3] = px[0]; break;
            case 'BGRA': out[0] = px[0], out[1] = px[1], out[2] = px[2], out[3] = 0xff; break;
            case 'RGBA': out[0] = px[2], out[1] = px[1], out[2] = px[0], out[3] = 0xff; break;
            case 'ABGR': out[0] = 0xff, out[1] = px[0], out[2] = px[1], out[3] = px[2]; break;
            }
        }
    }
    CVPixelBufferUnlockBaseAddress(image, kCVPixelBufferLock_ReadOnly);
    b32::appkit::showCarbonWindowPort(c.rt, p->port);  // a window's port: the frame on screen (false for a GWorld)
}
// Takes the frames due by the movie's clock and draws the last of them.
void task(Call &c, MoviePicture *p) {
    if (!p->output) return;
    double t = p->now();
    CMSampleBufferRef due = nullptr;
    for (;;) {
        if (!p->pending) p->pending = [p->output copyNextSampleBuffer];
        if (!p->pending) break;
        if (CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(p->pending)) > t) break;
        if (due) CFRelease(due);
        due = p->pending;
        p->pending = nullptr;
    }
    if (!due) return;
    if (CVImageBufferRef image = CMSampleBufferGetImageBuffer(due)) {
        if (p->context) {
            std::lock_guard guard(moviesLock);
            if (auto it = visualContexts.find(p->context); it != visualContexts.end()) {
                if (it->second->latest) CVPixelBufferRelease(it->second->latest);
                it->second->latest = CVPixelBufferRetain(image);
                it->second->fresh = true;
            }
        } else {
            drawFrame(c, p, image);
            CVPixelBufferRetain(image);
            if (p->shown) CVPixelBufferRelease(p->shown);
            p->shown = image;
        }
    }
    CFRelease(due);
}
// The movie's present frame drawn again, or for the first time, running or not (MCDraw).
void redraw(Call &c, MoviePicture *p) {
    CVPixelBufferRef before = p->shown;
    task(c, p);
    if (p->shown && p->shown == before) drawFrame(c, p, p->shown);
}
MoviePicture *newPicture(AVAsset *asset, AVAssetTrack *video) {
    auto *picture = new MoviePicture;
    picture->asset = (decltype(picture->asset))[asset retain];
    CGSize size = video.naturalSize;
    picture->width = int(size.width), picture->height = int(size.height);
    picture->box[2] = int16_t(picture->height), picture->box[3] = int16_t(picture->width);
    picture->duration = CMTimeGetSeconds(asset.duration);
    if (openReader(picture)) return picture;
    [picture->asset release];
    delete picture;
    return nullptr;
}
// A movie file as an asset. AVFoundation goes by the name's extension, and QuickTime's movies often have none (AddMovie writes
// Untitled, opens it, and only then adds .mov), so one that starts with a QuickTime atom is opened as a movie.
AVURLAsset *movieAsset(NSURL *url) {
    NSDictionary *options = nil;
    if (@available(macOS 14.0, *)) {
        char head[8] = {};
        if (FILE *file = url.pathExtension.length ? nullptr : std::fopen(url.fileSystemRepresentation, "rb")) {
            const bool read = std::fread(head, 1, 8, file) == 8;
            std::fclose(file);
            for (const char *atom : {"ftyp", "moov", "mdat", "wide", "free", "skip"})
                if (read && !std::memcmp(head + 4, atom, 4)) options = @{AVURLAssetOverrideMIMETypeKey : @"video/quicktime"};
        }
    }
    return [AVURLAsset URLAssetWithURL:url options:options];
}
// Opens a movie file for a new guest Movie: its sound, and its picture if `pictures` allows one.
int32_t openMovie(GuestHeap &heap, const std::string &path, bool allowPicture, GuestAddr *out, const char *caller) {
    *out = 0;
    NSURL *url = path.empty() ? nil : [NSURL fileURLWithPath:@(path.c_str())];
    // A movie of notes alone, which AVFoundation doesn't play.
    std::vector<uint8_t> midi = url ? b32::appkit::quickTimeMusicAsMIDI(path) : std::vector<uint8_t>();
    AVURLAsset *asset = url && midi.empty() ? movieAsset(url) : nil;
    AVAssetTrack *video = [asset tracksWithMediaType:AVMediaTypeVideo].firstObject;
    bool hasSound = [asset tracksWithMediaType:AVMediaTypeAudio].count > 0;
    if (video && !allowPicture) {
        log("%s(%s): has a picture, not played", caller, path.c_str());
        return kInvalidMovie;
    }
    NSError *error = nil;
    AVAudioPlayer *player = nil;
    if (!midi.empty()) player = (AVAudioPlayer *)[[B32MIDIMoviePlayer alloc] initWithData:[NSData dataWithBytes:midi.data() length:midi.size()]];
    else if (url && (hasSound || !video)) player = [[AVAudioPlayer alloc] initWithContentsOfURL:url error:&error];
    // A Standard MIDI File (its first four bytes MThd) plays on a B32MIDIMoviePlayer, which answers the same calls.
    if (!player && !video && url) {
        char head[4] = {};
        if (FILE *file = std::fopen(path.c_str(), "rb")) {
            if (std::fread(head, 1, 4, file) == 4 && !std::memcmp(head, "MThd", 4))
                player = (AVAudioPlayer *)[[B32MIDIMoviePlayer alloc] initWithURL:url];
            std::fclose(file);
        }
    }
    MoviePicture *picture = nullptr;
    if (video) {
        picture = newPicture(asset, video);
    }
    if (!player && !picture) {
        log("%s(%s): not playable", caller, path.c_str());
        return kInvalidMovie;
    }
    [player prepareToPlay];
    GuestAddr movie = heap.calloc(1, 16);
    {
        std::lock_guard guard(moviesLock);
        if (player) movies[movie] = player;
        if (picture) pictures[movie] = picture;
    }
    if (picture)
        log("%s(%s): picture %dx%d, %.1f s%s", caller, path.c_str(), picture->width, picture->height, picture->duration,
            player ? ", with sound" : "");
    else
        log("%s(%s): sound, %.1f s", caller, path.c_str(), player.duration);
    *out = movie;
    std::lock_guard guard(moviesLock);
    movieSources[movie] = path;
    return 0;
}
}  // namespace
int16_t b32::appkit::newMovieFileRef(const std::string &path) {
    std::lock_guard guard(moviesLock);
    const int16_t ref = nextMovieFile++;
    movieFiles[ref] = path;
    return ref;
}
GuestAddr b32::appkit::openMovieAt(Call &c, const std::string &path) {
    GuestAddr movie = 0;
    openMovie(c.heap, path, true, &movie, "FlattenMovieData");
    return movie;
}
std::string b32::appkit::movieSourcePath(GuestAddr movie) {
    std::lock_guard guard(moviesLock);
    auto it = movieSources.find(movie);
    return it == movieSources.end() ? std::string() : it->second;
}

B32_THUNK(_EnterMovies) { c.ret(0); }
// void QTMLYieldCPUTime(long milliSeconds, unsigned long flags) (10.4u QTML.h): gives up the processor for that
// long; Snood 4 calls it in its loop. Capped at a tenth of a second.
B32_THUNK(_QTMLYieldCPUTime) {
    int32_t ms = c.args.i32();
    if (ms > 0) usleep(useconds_t(std::min(ms, 100)) * 1000);
}
// void ExitMovies(void): nothing to end (Director's projector calls it as it quits: Subway Scramble).
B32_THUNK(_ExitMovies) {}

// OSErr OpenMovieFile(const FSSpec *, short *resRefNum, SInt8 permission)
B32_THUNK(_OpenMovieFile) {
    std::string path = b32::appkit::specFilePath(c, c.args.ptr());
    GuestAddr out = c.args.ptr();
    c.args.u32();
    if (access(path.c_str(), R_OK) != 0) {
        log("OpenMovieFile(%s): not found", path.c_str());
        return c.ret(uint32_t(kFnfErr));
    }
    std::lock_guard guard(moviesLock);
    int16_t ref = nextMovieFile++;
    movieFiles[ref] = path;
    if (out) c.mem.write<int16_t>(out, ref);
    c.ret(0);
}
// OSErr CloseMovieFile(short resRefNum)
B32_THUNK(_CloseMovieFile) {
    int16_t ref = int16_t(c.args.u32());
    std::lock_guard guard(moviesLock);
    movieFiles.erase(ref);
    c.ret(0);
}
// OSErr NewMovieFromFile(Movie *, short resRefNum, short *resId, StringPtr resName, short flags, Boolean *changed)
B32_THUNK(_NewMovieFromFile) {
    GuestAddr out = c.args.ptr();
    int16_t ref = int16_t(c.args.u32());
    c.args.ptr(), c.args.ptr(), c.args.u32();
    GuestAddr changed = c.args.ptr();
    if (changed) c.mem.write<uint8_t>(changed, 0);
    std::string path;
    {
        std::lock_guard guard(moviesLock);
        if (auto it = movieFiles.find(ref); it != movieFiles.end()) path = it->second;
    }
    GuestAddr movie = 0;
    int32_t status = openMovie(c.heap, path, true, &movie, "NewMovieFromFile");
    if (out) c.mem.write<uint32_t>(out, movie);
    c.ret(uint32_t(status));
}
// OSErr QTNewDataReferenceFromFullPathCFString(CFStringRef path, QTPathStyle, UInt32 flags, Handle *dataRef,
// OSType *dataRefType): a handle holding the path, of type 'alis', which NewMovieFromDataRef takes.
namespace {
void newPathDataRef(Call &c, const char *utf8, GuestAddr out, GuestAddr type);
}
B32_THUNK(_QTNewDataReferenceFromFullPathCFString) {
    NSString *path = (NSString *)c.rt.bridge().toHost(c.args.ptr());
    c.args.u32(), c.args.u32();
    GuestAddr out = c.args.ptr(), type = c.args.ptr();
    const char *utf8 = [path isKindOfClass:[NSString class]] ? path.fileSystemRepresentation : nullptr;
    if (!utf8) return c.ret(uint32_t(int32_t(-50)));  // paramErr
    newPathDataRef(c, utf8, out, type);
}
// OSErr QTNewDataReferenceFromCFURL(CFURLRef, UInt32 flags, Handle *dataRef, OSType *dataRefType): the same handle, from
// a file's URL (Pac the Man X's music).
B32_THUNK(_QTNewDataReferenceFromCFURL) {
    NSURL *url = (NSURL *)c.rt.bridge().toHost(c.args.ptr());
    c.args.u32();
    GuestAddr out = c.args.ptr(), type = c.args.ptr();
    const char *utf8 = [url isKindOfClass:[NSURL class]] && url.path ? url.path.fileSystemRepresentation : nullptr;
    if (!utf8) return c.ret(uint32_t(int32_t(-50)));  // paramErr
    newPathDataRef(c, utf8, out, type);
}
// OSErr QTNewDataReferenceFromFSRef(const FSRef *, UInt32 flags, Handle *dataRef, OSType *dataRefType): the same
// handle, from the FSRef's path (Pangea Arcade opens its movies so). A guest FSRef holds the host's FSRef bytes.
B32_THUNK(_QTNewDataReferenceFromFSRef) {
    GuestAddr ref = c.args.ptr();
    c.args.u32();
    GuestAddr out = c.args.ptr(), type = c.args.ptr();
    char path[PATH_MAX];
    if (!ref || FSRefMakePath(reinterpret_cast<const FSRef *>(c.mem.ptr<uint8_t>(ref)), reinterpret_cast<uint8_t *>(path), sizeof path) != noErr)
        return c.ret(uint32_t(int32_t(kFnfErr)));
    newPathDataRef(c, path, out, type);
}
namespace {
void newPathDataRef(Call &c, const char *utf8, GuestAddr out, GuestAddr type) {
    uint32_t length = uint32_t(strlen(utf8));
    GuestAddr handle = b32::appkit::newHandleOfSize(c, length + 1);
    std::memcpy(c.mem.ptr<char>(c.mem.read<uint32_t>(handle)), utf8, length + 1);
    {
        std::lock_guard guard(moviesLock);
        dataRefs[handle] = utf8;
    }
    if (out) c.mem.write<uint32_t>(out, handle);
    if (type) c.mem.write<uint32_t>(type, 'alis');
    c.ret(0);
}
}  // namespace
std::string b32::appkit::movieDataRefPath(Call &c, GuestAddr dataRef) {
    {
        std::lock_guard guard(moviesLock);
        if (auto it = dataRefs.find(dataRef); it != dataRefs.end()) return it->second;
    }
    return b32::appkit::aliasHandlePath(c, dataRef);  // an alias that the program made (JES Extensifier, with FSNewAlias)
}
// OSErr NewMovieFromDataRef(Movie *, short flags, short *id, Handle dataRef, OSType dataRefType): a path's
// data reference from the call above, picture and all.
B32_THUNK(_NewMovieFromDataRef) {
    GuestAddr out = c.args.ptr();
    c.args.u32();
    GuestAddr id = c.args.ptr();
    GuestAddr handle = c.args.ptr();
    const std::string path = b32::appkit::movieDataRefPath(c, handle);
    if (id) c.mem.write<int16_t>(id, 0);
    GuestAddr movie = 0;
    int32_t status = path.empty() ? kFnfErr : openMovie(c.heap, path, true, &movie, "NewMovieFromDataRef");
    if (out) c.mem.write<uint32_t>(out, movie);
    c.ret(uint32_t(status));
}
// Movie NewMovie(long flags): an empty movie, with no player (REALbasic's MoviePlayer starts with one).
B32_THUNK(_NewMovie) {
    c.args.u32();
    c.ret(b32::appkit::newWrittenMovie(c));
}
// void DisposeMovie(Movie)
namespace {
void deletePicture(MoviePicture *picture) {
    if (picture->pending) CFRelease(picture->pending);
    if (picture->shown) CVPixelBufferRelease(picture->shown);
    [picture->reader cancelReading];
    [picture->reader release];
    [picture->output release];
    [picture->asset release];
    delete picture;
}
void disposeMovie(GuestHeap &heap, GuestAddr movie) {
    b32::appkit::forgetMovieChanges(movie);
    b32::appkit::forgetSoundMedia(movie);
    AVAudioPlayer *player = nil;
    MoviePicture *picture = nullptr;
    {
        std::lock_guard guard(moviesLock);
        movieSources.erase(movie);
        if (auto it = movies.find(movie); it != movies.end()) {
            player = it->second;
            movies.erase(it);
            started.erase(movie);
        }
        if (auto it = pictures.find(movie); it != pictures.end()) {
            picture = it->second;
            pictures.erase(it);
        }
    }
    if (player) {
        [player stop];
        [player release];
    }
    if (picture) deletePicture(picture);
    if (player || picture) heap.free(movie);
}
}  // namespace
B32_THUNK(_DisposeMovie) {
    const GuestAddr movie = c.args.ptr();
    if (!b32::appkit::disposeWrittenMovie(c.heap, movie)) disposeMovie(c.heap, movie);
}
// TimeValue GetMovieDuration(Movie)
B32_THUNK(_GetMovieDuration) {
    GuestAddr movie = c.args.ptr();
    if (b32::appkit::isWrittenMovie(movie)) return c.ret(uint32_t(b32::appkit::writtenDuration(movie)));
    if (MoviePicture *p = pictureOf(movie)) return c.ret(uint32_t(p->duration * kTimeScale));
    if (AVPlayer *video = videoPlayerOf(movie)) return c.ret(inMovieScale(video.currentItem.asset.duration));
    AVAudioPlayer *player = playerOf(movie);
    c.ret(player ? uint32_t(player.duration * kTimeScale) : 0);
}
// TimeValue GetMovieTime(Movie, TimeRecord *currentTime): TimeRecord is value (64 bits), scale, base.
B32_THUNK(_GetMovieTime) {
    GuestAddr movie = c.args.ptr();
    AVAudioPlayer *player = playerOf(movie);
    MoviePicture *picture = pictureOf(movie);
    GuestAddr record = c.args.ptr();
    AVPlayer *video = videoPlayerOf(movie);  // NicePlayer's clock and slider
    uint32_t now = picture ? uint32_t(std::min(picture->now(), picture->duration) * kTimeScale)
                   : video ? std::min(inMovieScale(video.currentTime), inMovieScale(video.currentItem.asset.duration))
                           : player ? uint32_t(player.currentTime * kTimeScale) : 0;
    if (record) {
        c.mem.write<uint64_t>(record, now);
        c.mem.write<uint32_t>(record + 8, uint32_t(kTimeScale));
        c.mem.write<uint32_t>(record + 12, 0);
    }
    c.ret(now);
}
namespace {
// The video track of a movie, whichever way it was opened: a QTMovie's by its quickTimeMovie, or the Movie Toolbox's.
AVAssetTrack *videoTrackOf(GuestAddr movie) {
    AVAsset *asset = videoPlayerOf(movie).currentItem.asset;
    if (!asset)
        if (MoviePicture *p = pictureOf(movie)) asset = p->asset;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    return [asset tracksWithMediaType:AVMediaTypeVideo].firstObject;
#pragma clang diagnostic pop
}
}  // namespace
// Track GetMovieIndTrack(Movie, long index): the sound's one track, as an opaque non-zero value.
B32_THUNK(_GetMovieIndTrack) {
    GuestAddr movie = c.args.ptr();
    int32_t index = c.args.i32();
    if (b32::appkit::isWrittenMovie(movie)) return c.ret(b32::appkit::writtenTrack(movie, index, 0));
    c.ret((playerOf(movie) || pictureOf(movie) || videoTrackOf(movie)) && index == 1 ? movie + 8 : 0);
}
// Track GetMovieIndTrackType(Movie, long index, OSType trackType, long flags): the one track, when it is the sound's
// and 'soun' is asked for, or the picture's and 'vide' (flags, which say whether the type is a media type or a
// characteristic, are not told apart).
B32_THUNK(_GetMovieIndTrackType) {
    GuestAddr movie = c.args.ptr();
    int32_t index = c.args.i32();
    uint32_t type = c.args.u32();
    c.args.u32();
    if (b32::appkit::isWrittenMovie(movie)) return c.ret(b32::appkit::writtenTrack(movie, index, type));
    // 'eyes' and 'vfrr' are the characteristics of a picture, and of one with a frame rate; 'ears' is a sound's.
    bool has = ((type == 'soun' || type == 'ears') && playerOf(movie)) ||
               ((type == 'vide' || type == 'eyes' || type == 'vfrr') && (pictureOf(movie) || videoTrackOf(movie)));
    const bool sound = (type == 'soun' || type == 'ears') && pictureOf(movie);
    c.ret(has && index == 1 ? movie + (sound ? 12 : 8) : 0);
}
// Fixed GetMoviePreferredRate(Movie): normal speed.
B32_THUNK(_GetMoviePreferredRate) {
    c.args.ptr();
    c.ret(0x10000);
}
B32_THUNK(_GoToBeginningOfMovie) {
    GuestAddr movie = c.args.ptr();
    if (AVAudioPlayer *player = playerOf(movie)) player.currentTime = 0;
    [videoPlayerOf(movie) seekToTime:kCMTimeZero];
    if (MoviePicture *p = pictureOf(movie)) {
        p->offset = 0;
        p->startedAt = NSProcessInfo.processInfo.systemUptime;
        openReader(p);
    }
}
// Boolean IsMovieDone(Movie): started, and played to its end since (AVAudioPlayer stops by itself there).
namespace {
bool movieDone(GuestAddr movie) {
    if (MoviePicture *p = pictureOf(movie)) return p->now() >= p->duration;
    AVAudioPlayer *player = playerOf(movie);
    bool wasStarted;
    {
        std::lock_guard guard(moviesLock);
        wasStarted = started[movie];
    }
    return !player || (wasStarted && !player.playing);
}
}  // namespace
B32_THUNK(_IsMovieDone) { c.ret(movieDone(c.args.ptr()) ? 1 : 0); }

// Time base callbacks. TimeBase GetMovieTimeBase(Movie): the movie stands for its own time base. QTCallBack
// NewCallBack(TimeBase, short callBackType), OSErr CallMeWhen(QTCallBack, QTCallBackUPP, long refCon, long param1,
// long param2, long param3), OSErr CancelCallBack(QTCallBack), void DisposeCallBack(QTCallBack). A callback of type
// callBackAtExtremes (4) armed with triggerAtStop (2) in param1 is called as QuickTime calls it, once, as
// proc(callBack, refCon), from MoviesTask after its movie has played to its end, and is armed again only by another
// CallMeWhen (Pangea Arcade starts its next song so). Other kinds are kept and never called.
namespace {
struct MovieCallBack {
    GuestAddr timeBase = 0, proc = 0;
    uint32_t refCon = 0;
    int16_t type = 0;
    int32_t when = 0;
    bool armed = false;
};
std::unordered_map<GuestAddr, MovieCallBack> callBacks;  // guarded by moviesLock
constexpr int16_t kCallBackAtExtremes = 4;
constexpr int32_t kTriggerAtStop = 2;
}  // namespace
B32_THUNK(_GetMovieTimeBase) { c.ret(c.args.ptr()); }
B32_THUNK(_NewCallBack) {
    GuestAddr timeBase = c.args.ptr();
    int16_t type = int16_t(c.args.u32());
    GuestAddr callBack = c.heap.calloc(1, 16);
    std::lock_guard guard(moviesLock);
    callBacks[callBack] = MovieCallBack{timeBase, 0, 0, type, 0, false};
    c.ret(callBack);
}
B32_THUNK(_CallMeWhen) {
    GuestAddr callBack = c.args.ptr();
    GuestAddr proc = c.args.ptr();
    uint32_t refCon = c.args.u32();
    int32_t when = c.args.i32();
    std::lock_guard guard(moviesLock);
    auto it = callBacks.find(callBack);
    if (it == callBacks.end()) return c.ret(uint32_t(int32_t(-50)));  // paramErr
    it->second.proc = proc;
    it->second.refCon = refCon;
    it->second.when = when;
    it->second.armed = true;
    c.ret(0);
}
B32_THUNK(_CancelCallBack) {
    GuestAddr callBack = c.args.ptr();
    std::lock_guard guard(moviesLock);
    if (auto it = callBacks.find(callBack); it != callBacks.end()) it->second.armed = false;
    c.ret(0);
}
B32_THUNK(_DisposeCallBack) {
    GuestAddr callBack = c.args.ptr();
    {
        std::lock_guard guard(moviesLock);
        callBacks.erase(callBack);
    }
    if (callBack) c.heap.free(callBack);
}
namespace {
// The armed stop callbacks of movies that have played to their end, disarmed and called.
void fireStopCallBacks(Call &c) {
    std::vector<std::pair<GuestAddr, MovieCallBack>> armed;
    {
        std::lock_guard guard(moviesLock);
        for (auto &[callBack, cb] : callBacks)
            if (cb.armed && cb.proc && cb.type == kCallBackAtExtremes && (cb.when & kTriggerAtStop) && started[cb.timeBase])
                armed.push_back({callBack, cb});
    }
    for (auto &[callBack, cb] : armed) {
        if (!movieDone(cb.timeBase)) continue;
        {
            std::lock_guard guard(moviesLock);
            auto it = callBacks.find(callBack);
            if (it == callBacks.end() || !it->second.armed) continue;
            it->second.armed = false;
        }
        c.cpu.call(cb.proc, {callBack, cb.refCon});
    }
}
}  // namespace
// OSErr LoadMovieIntoRam(Movie, TimeValue, TimeValue, long flags); OSErr PrerollMovie(Movie, TimeValue, Fixed);
// OSErr PrePrerollMovie(Movie, TimeValue, Fixed, MoviePrePrerollCompleteUPP, void *): the player is ready.
B32_THUNK(_LoadMovieIntoRam) { c.ret(0); }
B32_THUNK(_PrerollMovie) { c.ret(0); }
B32_THUNK(_PrePrerollMovie) { c.ret(0); }
B32_THUNK(_SetMoviePlayHints) {}
// void SetMediaPlayHints(Media, long, long), SetTrackLoadSettings(Track, ...), SetTrackDimensions(Track, Fixed, Fixed): AVFoundation plays
// at full quality from its own buffers, and the view gives the picture its size.
B32_THUNK(_SetMediaPlayHints) {}
B32_THUNK(_SetTrackLoadSettings) {}
// void GetTrackLoadSettings(Track, TimeValue *preloadTime, TimeValue *preloadDuration, long *preloadFlags, long *defaultHints): none.
B32_THUNK(_GetTrackLoadSettings) {
    c.args.ptr();
    for (int i = 0; i < 4; i++)
        if (GuestAddr out = c.args.ptr()) c.mem.write<uint32_t>(out, 0);
}
// OSErr AttachMovieToCurrentThread(Movie), DetachMovieFromCurrentThread(Movie): a movie here works from any thread.
B32_THUNK(_AttachMovieToCurrentThread) { c.ret(0); }
B32_THUNK(_DetachMovieFromCurrentThread) { c.ret(0); }
// OSErr PutMovieIntoHandle(Movie, Handle), NewMovieFromHandle(Movie *, Handle, short flags, Boolean *changed): a program copies a movie so. The handle has the movie's file
// here, and the copy is that file opened again.
B32_THUNK(_PutMovieIntoHandle) {
    const GuestAddr movie = c.args.ptr(), handle = c.args.ptr();
    std::string path;
    {
        std::lock_guard guard(moviesLock);
        if (auto it = movieSources.find(movie); it != movieSources.end()) path = it->second;
        else if (auto player = qtMoviePlayers.find(movie); player != qtMoviePlayers.end())
            if (AVAsset *asset = player->second.currentItem.asset; [asset isKindOfClass:AVURLAsset.class]) path = ((AVURLAsset *)asset).URL.path.UTF8String ?: "";
    }
    if (path.empty() || !handle) return c.ret(uint32_t(-2010));  // invalidMovie
    path = "b32moov:" + path;
    b32::appkit::setHandleSize(c, handle, uint32_t(path.size()) + 1);
    c.mem.copyIn(c.mem.read<uint32_t>(handle), path.c_str(), uint32_t(path.size()) + 1);
    c.ret(0);
}
B32_THUNK(_NewMovieFromHandle) {
    const GuestAddr out = c.args.ptr(), handle = c.args.ptr();
    c.args.u32();
    if (GuestAddr changed = c.args.ptr()) c.mem.write<uint8_t>(changed, 0);
    const GuestAddr bytes = handle ? c.mem.read<uint32_t>(handle) : 0;
    GuestAddr movie = 0;
    const bool ours = bytes && std::memcmp(c.mem.ptr<char>(bytes), "b32moov:", 8) == 0;
    const int32_t status = ours ? openMovie(c.heap, c.mem.cstr(bytes + 8), true, &movie, "NewMovieFromHandle") : -2048;  // noMovieFound
    if (out) c.mem.write<uint32_t>(out, movie);
    c.ret(uint32_t(status));
}
// void GetMediaNextInterestingTime(Media, short flags, TimeValue, Fixed rate, TimeValue *, TimeValue *duration): the movie's, whose scale the media has here.
B32_THUNK(_GetMediaNextInterestingTime) {
    const GuestAddr media = c.args.ptr();
    const uint32_t flags = c.args.u32(), time = c.args.u32(), rate = c.args.u32(), at = c.args.u32();
    c.cpu.call(c.rt.thunks().stubFor("_GetMovieNextInterestingTime"), {media > 8 ? b32::appkit::movieOfTrack(media) : 0, flags, 0, 0, time, rate, at, c.args.u32()});
}
B32_THUNK(_SetTrackDimensions) {
    const GuestAddr track = c.args.ptr();
    const int32_t width = c.args.i32();
    b32::appkit::setWrittenDimensions(track, width, c.args.i32());
}
// TimeValue GetTrackDuration(Track): the movie's. A track here is its movie's address and 8 (GetMovieIndTrackType).
B32_THUNK(_GetTrackDuration) {
    const GuestAddr track = c.args.ptr();
    if (b32::appkit::isWrittenTrack(track)) return c.ret(uint32_t(b32::appkit::writtenDuration(track)));
    c.ret(track > 8 ? uint32_t(c.cpu.call(c.rt.thunks().stubFor("_GetMovieDuration"), {b32::appkit::movieOfTrack(track)})) : 0);
}
// What a track's media holds beyond its picture and sound: no sample descriptions, no user data, no time code. MediaHandler
// GetMediaHandler(Media), long GetMediaSampleDescriptionCount(Media), UserData GetTrackUserData(Track), OSErr GetUserDataText(UserData, Handle,
// OSType, long, short), HandlerError TCGetCurrentTimeCode, TCGetCurrentFrameAndTimeCodeDef, TCTimeCodeToString (MediaHandler first), and
// OSErr GetCodecInfo(CodecInfo *, CodecType, CodecComponent). The codes are MacErrors.h's.
B32_THUNK(_GetMediaHandler) { c.ret(0); }
// The property calls of movies and image descriptions (soundsettings.mm has those of components): kQTPropertyNotSupportedErr for each.
B32_THUNK(_QTGetMoviePropertyInfo) { c.ret(uint32_t(-2195)); }
B32_THUNK(_ICMImageDescriptionGetPropertyInfo) { c.ret(uint32_t(-2195)); }
B32_THUNK(_TCGetTimeCodeAtTime) { c.ret(0x80008001); }
B32_THUNK(_FlattenMovieDataToDataRef) { c.ret(0); }  // no movie made
B32_THUNK(_DisposeTrackMedia) {}
B32_THUNK(_GetMediaSampleReference) { c.ret(uint32_t(-2008)); }  // invalidMedia
B32_THUNK(_AddMediaSampleReference) { c.ret(uint32_t(-2008)); }
// long GetMediaSampleDescriptionCount(Media): a picture's. JES Extensifier looks at a movie's descriptions by it.
B32_THUNK(_GetMediaSampleDescriptionCount) {
    const GuestAddr media = c.args.ptr();
    if (b32::appkit::isSoundOfPicture(media)) return c.ret(b32::appkit::soundDescriptionCount(media));
    AVAssetTrack *track = media > 8 ? videoTrackOf(b32::appkit::movieOfTrack(media)) : nil;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    c.ret(uint32_t(track.formatDescriptions.count));
#pragma clang diagnostic pop
}
B32_THUNK(_GetTrackUserData) { c.ret(0); }
B32_THUNK(_GetUserDataText) { c.ret(uint32_t(-2026)); }               // userDataItemNotFound
B32_THUNK(_TCGetCurrentTimeCode) { c.ret(0x80008001); }                // badComponentInstance
B32_THUNK(_TCGetCurrentFrameAndTimeCodeDef) { c.ret(0x80008001); }
B32_THUNK(_TCTimeCodeToString) { c.ret(0x80008001); }
B32_THUNK(_GetCodecInfo) { c.ret(uint32_t(-8961)); }                   // noCodecErr
// void SetMovieActive(Movie, Boolean): a movie plays when started whether or not it is active (Phoenix Ball sets it).
B32_THUNK(_SetMovieActive) {}
namespace {
void taskContext(Call &c, GuestAddr handle);
}
// void MoviesTask(Movie, long maxMilliSecs): a movie's picture drawn as its clock stands; 0 for every movie. The stop
// callbacks of movies that have ended are called here too.
B32_THUNK(_MoviesTask) {
    GuestAddr movie = c.args.ptr();
    std::vector<MoviePicture *> due;
    {
        std::lock_guard guard(moviesLock);
        for (auto &[m, p] : pictures)
            if (!movie || m == movie) due.push_back(p);
    }
    for (MoviePicture *p : due) task(c, p);
    std::vector<GuestAddr> contexts;
    {
        std::lock_guard guard(moviesLock);
        for (auto &[handle, v] : visualContexts) {
            if (!v->item || !v->available) continue;
            auto player = qtMoviePlayers.find(movie);
            if (!movie || (player != qtMoviePlayers.end() && player->second.currentItem == v->item)) contexts.push_back(handle);
        }
    }
    for (GuestAddr handle : contexts) taskContext(c, handle);
    fireStopCallBacks(c);
}
// void SetMovieVolume(Movie, short volume): 0x100 is full.
B32_THUNK(_SetMovieVolume) {
    AVAudioPlayer *player = playerOf(c.args.ptr());
    int16_t volume = int16_t(c.args.u32());
    if (player) player.volume = std::max(0.0f, std::min(1.0f, volume / 256.0f));
}
// void SetTrackVolume(Track, short volume): the movie's one track is the movie (GetMovieIndTrack gives movie + 8), so
// its sound's volume, 0x100 full (Rats and Spears).
B32_THUNK(_SetTrackVolume) {
    GuestAddr track = c.args.ptr();
    int16_t volume = int16_t(c.args.u32());
    if (AVAudioPlayer *player = track > 8 ? playerOf(b32::appkit::movieOfTrack(track)) : nil)
        player.volume = std::max(0.0f, std::min(1.0f, volume / 256.0f));
}
B32_THUNK(_StartMovie) {
    GuestAddr movie = c.args.ptr();
    if (MoviePicture *p = pictureOf(movie); p && !p->running) {
        p->startedAt = NSProcessInfo.processInfo.systemUptime;
        p->running = true;
    }
    [videoPlayerOf(movie) play];
    if (AVAudioPlayer *player = playerOf(movie)) {
        [player play];
        std::lock_guard guard(moviesLock);
        started[movie] = true;
    }
}
B32_THUNK(_StopMovie) {
    GuestAddr movie = c.args.ptr();
    if (MoviePicture *p = pictureOf(movie); p && p->running) {
        p->offset = p->now();
        p->running = false;
    }
    [videoPlayerOf(movie) pause];
    if (AVAudioPlayer *player = playerOf(movie)) {
        [player pause];
        std::lock_guard guard(moviesLock);
        started[movie] = false;
    }
}
// void SetMovieRate(Movie, Fixed): 0 stops the movie and any other rate plays it, at normal speed. Fixed
// GetMovieRate(Movie): 1.0 while it plays, else 0.
B32_THUNK(_SetMovieRate) {
    c.args.ptr();
    Call again{c.rt, c.cpu, c.mem, c.heap, Args(c.cpu), "_StartMovie"};
    if (c.args.i32()) thunk__StartMovie(again);
    else thunk__StopMovie(again);
}
B32_THUNK(_GetMovieRate) {
    GuestAddr movie = c.args.ptr();
    MoviePicture *p = pictureOf(movie);
    AVAudioPlayer *player = playerOf(movie);
    c.ret(p && p->running ? 0x10000 : player.playing ? 0x10000 : uint32_t(int32_t(videoPlayerOf(movie).rate * 0x10000)));
}
// short GetMoviesError(void): the last call's result is what each call returned.
B32_THUNK(_GetMoviesError) { c.ret(0); }
// Media GetTrackMedia(Track): the track stands for its media too. OSErr LoadMediaIntoRam(Media, TimeValue,
// TimeValue, long flags): the player has the sound already.
B32_THUNK(_GetTrackMedia) { c.ret(c.args.ptr()); }
B32_THUNK(_LoadMediaIntoRam) { c.ret(0); }
// void GetMediaHandlerDescription(Media, OSType *mediaType, Str255 creatorName, OSType *creatorManufacturer): 'vide' for
// a movie's picture and 'soun' for its sound, by Apple (Jack of All Tribes, looking through its movies' tracks).
B32_THUNK(_GetMediaHandlerDescription) {
    GuestAddr media = c.args.ptr(), type = c.args.ptr(), name = c.args.ptr(), maker = c.args.ptr();
    bool picture = media > 8 && !b32::appkit::isSoundOfPicture(media) && pictureOf(b32::appkit::movieOfTrack(media));
    if (type) c.mem.write<uint32_t>(type, picture ? 'vide' : 'soun');
    if (name) c.mem.write<uint8_t>(name, 0);
    if (maker) c.mem.write<uint32_t>(maker, 'appl');
}
// void SetTrackEnabled(Track, Boolean) and Boolean GetTrackEnabled(Track): a sound switched off is silent. The picture's
// track stays on, as the only one.
B32_THUNK(_SetTrackEnabled) {
    GuestAddr track = c.args.ptr();
    bool enabled = c.args.u32() & 0xFF;
    if (AVAudioPlayer *player = track > 8 ? playerOf(b32::appkit::movieOfTrack(track)) : nil) player.volume = enabled ? 1.0f : 0.0f;
}
B32_THUNK(_GetTrackEnabled) {
    GuestAddr track = c.args.ptr();
    AVAudioPlayer *player = track > 8 ? playerOf(b32::appkit::movieOfTrack(track)) : nil;
    c.ret(!player || player.volume > 0);
}

// OSErr PutMovieIntoTypedHandle(Movie, Track, OSType handleType, Handle, TimeValue start, TimeValue duration, long
// flags, ComponentInstance): only 'snd ', for a movie of sound. The file is decoded whole to 16-bit samples at its own
// rate (one or two channels) and written into the handle as a format 1 'snd ' resource in the guest's byte order: one
// sampledSynth modifier, one bufferCmd pointing at an extended sound header (64 bytes) followed by the samples
// (Real Studio's FolderItem.OpenAsSound: SquareBid). Anything else is invalidMovie (-2010).
B32_THUNK(_PutMovieIntoTypedHandle) {
    GuestAddr movie = c.args.ptr();
    c.args.ptr();
    uint32_t type = c.args.u32();
    GuestAddr handle = c.args.ptr();
    NSURL *url = nil;
    {
        std::lock_guard guard(moviesLock);
        if (auto it = movies.find(movie); it != movies.end()) url = it->second.url;
    }
    if (type != 'snd ' || !handle || !url) {
        log("PutMovieIntoTypedHandle('%.4s'): not converted", (const char *)&type);
        return c.ret(uint32_t(int32_t(-2010)));
    }
    ExtAudioFileRef file = nullptr;
    if (ExtAudioFileOpenURL((__bridge CFURLRef)url, &file) != noErr) return c.ret(uint32_t(int32_t(-2010)));
    AudioStreamBasicDescription source{};
    UInt32 size = sizeof(source);
    ExtAudioFileGetProperty(file, kExtAudioFileProperty_FileDataFormat, &size, &source);
    SInt64 fileFrames = 0;
    size = sizeof(fileFrames);
    ExtAudioFileGetProperty(file, kExtAudioFileProperty_FileLengthFrames, &size, &fileFrames);
    UInt32 channels = std::min<UInt32>(std::max<UInt32>(source.mChannelsPerFrame, 1), 2);
    AudioStreamBasicDescription pcm{};
    pcm.mSampleRate = source.mSampleRate > 0 ? source.mSampleRate : 22050;
    pcm.mFormatID = kAudioFormatLinearPCM;
    pcm.mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked;
#if defined(B32_GUEST_BIG_ENDIAN)
    pcm.mFormatFlags |= kAudioFormatFlagIsBigEndian;
#endif
    pcm.mChannelsPerFrame = channels;
    pcm.mBitsPerChannel = 16;
    pcm.mBytesPerFrame = pcm.mBytesPerPacket = 2 * channels;
    pcm.mFramesPerPacket = 1;
    ExtAudioFileSetProperty(file, kExtAudioFileProperty_ClientDataFormat, sizeof(pcm), &pcm);
    std::vector<uint8_t> samples;
    std::vector<uint8_t> chunk(65536);
    for (;;) {
        AudioBufferList list{};
        list.mNumberBuffers = 1;
        list.mBuffers[0].mNumberChannels = channels;
        list.mBuffers[0].mDataByteSize = UInt32(chunk.size());
        list.mBuffers[0].mData = chunk.data();
        UInt32 frames = UInt32(chunk.size() / pcm.mBytesPerFrame);
        if (ExtAudioFileRead(file, &frames, &list) != noErr || !frames) break;
        samples.insert(samples.end(), chunk.begin(), chunk.begin() + frames * pcm.mBytesPerFrame);
    }
    ExtAudioFileDispose(file);
    uint32_t frames = uint32_t(samples.size() / pcm.mBytesPerFrame);
    constexpr uint32_t kHeader = 20, kExtHeaderSize = 64;
    b32::appkit::setHandleSize(c, handle, kHeader + kExtHeaderSize + uint32_t(samples.size()));
    GuestAddr p = c.mem.read<uint32_t>(handle);
    if (!p) return c.ret(uint32_t(int32_t(-108)));  // memFullErr
    for (uint32_t i = 0; i < kHeader + kExtHeaderSize; i++) c.mem.write<uint8_t>(p + i, 0);
    c.mem.write<uint16_t>(p, 1);              // format 1
    c.mem.write<uint16_t>(p + 2, 1);          // one modifier
    c.mem.write<uint16_t>(p + 4, 5);          // sampledSynth
    c.mem.write<uint32_t>(p + 6, channels == 2 ? 0xC0 : 0x80);  // initStereo or initMono
    c.mem.write<uint16_t>(p + 10, 1);         // one command
    c.mem.write<uint16_t>(p + 12, 0x8051);    // bufferCmd, its param2 an offset into the resource
    c.mem.write<uint32_t>(p + 16, kHeader);
    GuestAddr h = p + kHeader;
    c.mem.write<uint32_t>(h + 4, channels);
    c.mem.write<uint32_t>(h + 8, uint32_t(std::lround(std::min(pcm.mSampleRate, 65535.0) * 65536.0)));
    c.mem.write<uint8_t>(h + 20, 0xFF);       // extSH
    c.mem.write<uint8_t>(h + 21, 60);         // baseFrequency, middle C
    c.mem.write<uint32_t>(h + 22, frames);
    c.mem.write<uint16_t>(h + 48, 16);        // sampleSize
    if (!samples.empty()) c.mem.copyIn(h + kExtHeaderSize, samples.data(), uint32_t(samples.size()));
    log("PutMovieIntoTypedHandle(%s): 'snd ', %u frames, %u channels, %.0f Hz", url.path.UTF8String, frames, channels, pcm.mSampleRate);
    c.ret(0);
}

// --- visual contexts ----------------------------------------------------------------------------------------------
// QTPixelBufferContextCreate's context hands the movie's frames out as CVPixelBuffers in guest memory, in the pixel
// format and size its attributes ask for (kQTVisualContextPixelBufferAttributesKey: a dictionary with
// kCVPixelBufferPixelFormatTypeKey, kCVPixelBufferWidthKey and kCVPixelBufferHeightKey), 32-bit ARGB at the movie's
// size when they don't. A movie draws into one when NewMovieFromProperties names it (Armado's intro).
// A visual context as the guest sees it: a host object, so that CFRelease releases it as QTVisualContextRelease
// does. Its dealloc ends the context.
@interface B32VisualContext : NSObject {
@public
    GuestAddr handle;
}
@end
namespace {
GuestAddr newVisualContextHandle(Call &c, VisualContext *context) {
    B32VisualContext *box = [[B32VisualContext alloc] init];
    GuestAddr handle = c.rt.bridge().toGuest(box);
    box->handle = handle;
    std::lock_guard guard(moviesLock);
    visualContexts[handle] = context;
    return handle;
}
}  // namespace
B32_DATA(_kQTVisualContextPixelBufferAttributesKey, 4) {
    rt.mem().write<uint32_t>(addr, rt.bridge().toGuest(@"QTVisualContextPixelBufferAttributesKey"));
}
B32_DATA(_kQTVisualContextOutputColorSpaceKey, 4) {
    rt.mem().write<uint32_t>(addr, rt.bridge().toGuest(@"QTVisualContextOutputColorSpaceKey"));
}
B32_DATA(_kQTVisualContextWorkingColorSpaceKey, 4) {
    rt.mem().write<uint32_t>(addr, rt.bridge().toGuest(@"QTVisualContextWorkingColorSpaceKey"));
}
// OSStatus QTPixelBufferContextCreate(CFAllocatorRef, CFDictionaryRef attributes, QTVisualContextRef *)
B32_THUNK(_QTPixelBufferContextCreate) {
    c.args.ptr();
    auto attributes = (NSDictionary *)c.rt.bridge().toHost(c.args.ptr());
    GuestAddr out = c.args.ptr();
    auto *context = new VisualContext;
    NSDictionary *buffer = [attributes isKindOfClass:[NSDictionary class]] ? attributes[@"QTVisualContextPixelBufferAttributesKey"] : nil;
    if ([buffer isKindOfClass:[NSDictionary class]]) {
        if (NSNumber *n = buffer[(id)kCVPixelBufferPixelFormatTypeKey]; [n isKindOfClass:[NSNumber class]]) context->format = n.unsignedIntValue;
        if (NSNumber *n = buffer[(id)kCVPixelBufferWidthKey]; [n isKindOfClass:[NSNumber class]]) context->width = n.intValue;
        if (NSNumber *n = buffer[(id)kCVPixelBufferHeightKey]; [n isKindOfClass:[NSNumber class]]) context->height = n.intValue;
    }
    GuestAddr handle = newVisualContextHandle(c, context);
    log("QTPixelBufferContextCreate: '%.4s' %dx%d", (const char *)&context->format, context->width, context->height);
    if (out) c.mem.write<uint32_t>(out, handle);
    c.ret(0);
}
namespace {
VisualContext *visualContextOf(GuestAddr handle) {
    std::lock_guard guard(moviesLock);
    auto it = visualContexts.find(handle);
    return it == visualContexts.end() ? nullptr : it->second;
}
// A frame of the QTMovie behind a context while it is not running: the one at the time it was set to, once for each time. A player's
// output gives frames only as it plays, and a program steps through a paused movie with SetMovieTimeValue and MoviesTask
// (PixelConduit). `paused` is whether the movie stands still, frame or not.
CVPixelBufferRef copyStill(GuestAddr handle, bool &paused) {
    AVAssetImageGenerator *generator = nil;
    double at = 0;
    {
        std::lock_guard guard(moviesLock);
        auto it = visualContexts.find(handle);
        if (it == visualContexts.end() || !it->second->item) return nullptr;
        VisualContext *v = it->second;
        for (auto &[movie, player] : qtMoviePlayers) {
            if (player.currentItem != v->item) continue;
            if (player.rate != 0) return v->still = -1, nullptr;
            paused = true;
            auto target = movieTargets.find(movie);
            at = target != movieTargets.end() ? target->second : std::max(0.0, CMTimeGetSeconds(player.currentTime));
        }
        if (!paused || std::fabs(at - v->still) < 1e-4 || !std::isfinite(at)) return nullptr;
        v->still = at;
        if (!v->stills) {
            v->stills = [[AVAssetImageGenerator alloc] initWithAsset:v->item.asset];
            v->stills.requestedTimeToleranceBefore = v->stills.requestedTimeToleranceAfter = kCMTimeZero;
        }
        generator = [[v->stills retain] autorelease];
    }
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    CGImageRef image = [generator copyCGImageAtTime:CMTimeMakeWithSeconds(at, 90000) actualTime:nullptr error:nil];
#pragma clang diagnostic pop
    if (!image) return nullptr;
    const size_t w = CGImageGetWidth(image), h = CGImageGetHeight(image);
    CVPixelBufferRef frame = nullptr;
    if (CVPixelBufferCreate(nullptr, w, h, kCVPixelFormatType_32BGRA, nullptr, &frame) == kCVReturnSuccess) {
        CVPixelBufferLockBaseAddress(frame, 0);
        // In the picture's color space, so its values are not converted: a frame of the running movie has the same ones.
        static CGColorSpaceRef device = CGColorSpaceCreateDeviceRGB();
        CGColorSpaceRef space = CGImageGetColorSpace(image);
        if (!space || CGColorSpaceGetModel(space) != kCGColorSpaceModelRGB || !CGColorSpaceSupportsOutput(space)) space = device;
        CGContextRef g = CGBitmapContextCreate(CVPixelBufferGetBaseAddress(frame), w, h, 8, CVPixelBufferGetBytesPerRow(frame), space,
                                               uint32_t(kCGImageAlphaNoneSkipFirst) | uint32_t(kCGBitmapByteOrder32Little));
        if (g) CGContextDrawImage(g, CGRectMake(0, 0, w, h), image), CGContextRelease(g);
        CVPixelBufferUnlockBaseAddress(frame, 0);
    }
    CGImageRelease(image);
    return frame;
}
// Takes the frame for now of the QTMovie behind a context when it is a new one, and says so to the program's callback.
void pollContext(GuestAddr handle) {
    AVPlayerItemVideoOutput *output = nil;
    {
        std::lock_guard guard(moviesLock);
        if (auto it = visualContexts.find(handle); it != visualContexts.end()) output = [[it->second->output retain] autorelease];
    }
    if (!output) return;
    bool paused = false;
    CVPixelBufferRef frame = copyStill(handle, paused);
    if (!paused) {
        CMTime now = [output itemTimeForMachAbsoluteTime:int64_t(mach_absolute_time())];
        if (![output hasNewPixelBufferForItemTime:now]) return;
        frame = [output copyPixelBufferForItemTime:now itemTimeForDisplay:nullptr];
    }
    if (!frame) return;
    GuestAddr callback = 0, refCon = 0;
    {
        std::lock_guard guard(moviesLock);
        auto it = visualContexts.find(handle);
        if (it == visualContexts.end()) return CVPixelBufferRelease(frame);
        if (it->second->latest) CVPixelBufferRelease(it->second->latest);
        it->second->latest = frame;
        it->second->fresh = true;
        callback = it->second->available, refCon = it->second->availableRefCon;
    }
    // void (*)(QTVisualContextRef, const CVTimeStamp *, void *refCon): NULL for the time is a frame to show at once.
    if (callback) Runtime::threadCpu().call(callback, {handle, 0u, refCon});
}
// QuickTime called the callback as a movie ran, with no call from the program. The contexts that have one are looked at 60 times a
// second, on the main thread, until the last of them goes.
void pollCallbacks() {
    static NSTimer *timer = nil;
    if (timer) return;
    timer = [NSTimer timerWithTimeInterval:1.0 / 60 repeats:YES block:^(NSTimer *) {
        std::vector<GuestAddr> running;
        bool any = false;
        {
            std::lock_guard guard(moviesLock);
            for (auto &[handle, v] : visualContexts) {
                if (!v->available) continue;
                any = true;
                for (auto &[movie, player] : qtMoviePlayers)
                    if (v->item && player.currentItem == v->item && player.rate != 0) running.push_back(handle);
            }
        }
        if (!any) return [timer invalidate], void(timer = nil);
        for (GuestAddr handle : running) pollContext(handle);
    }];
    [NSRunLoop.mainRunLoop addTimer:timer forMode:NSRunLoopCommonModes];
}
// Runs the clock of each movie drawing into the context, and takes a QTMovie's frame for now when it is new.
void taskContext(Call &c, GuestAddr handle) {
    std::vector<MoviePicture *> due;
    {
        std::lock_guard guard(moviesLock);
        for (auto &[m, p] : pictures)
            if (p->context == handle) due.push_back(p);
    }
    for (MoviePicture *p : due) task(c, p);
    pollContext(handle);
}
// Takes a context's output off its player item.
void detachOutput(VisualContext *v) {
    if (v->output && v->item) [v->item removeOutput:v->output];
    [v->output release], v->output = nil;
    [v->item release], v->item = nil;
    [v->stills release], v->stills = nil, v->still = -1;
}
}  // namespace
@implementation B32VisualContext
- (void)dealloc {
    VisualContext *context = nullptr;
    {
        std::lock_guard guard(moviesLock);
        if (auto it = visualContexts.find(handle); it != visualContexts.end()) context = it->second, visualContexts.erase(it);
        for (auto &[m, p] : pictures)
            if (p->context == handle) p->context = 0;
        if (context) detachOutput(context);
    }
    if (context && context->latest) CVPixelBufferRelease(context->latest);
    delete context;
    [super dealloc];
}
@end
namespace {
}  // namespace
// A CVOpenGLTexture as an OpenGL texture context gives it: one frame, made a rectangle texture (rows top first, so
// flipped: the upper left corner is at 0,0) when the guest first asks for its name or target. That is on the thread
// that draws, with the guest's context current there (The Fall Trilogy takes its frames on its display link's
// thread and draws them on the main thread); with none current, the visual context's CGL context is used.
@interface B32GLTexture : NSObject {
@public
    CVPixelBufferRef frame;
    GLuint name;
    GLenum target;
    int width, height;
    CGLContextObj cgl;       // the visual context's
    CGLContextObj uploaded;  // the context the texture was made in
}
@end
@implementation B32GLTexture
- (void)dealloc {
    if (frame) CVPixelBufferRelease(frame);
    [super dealloc];
}
@end
namespace {
// Runs `work` with `cgl` current, then makes the context that was current before current again.
template <typename F> void withContext(CGLContextObj cgl, F work) {
    CGLContextObj before = CGLGetCurrentContext();
    if (before != cgl) CGLSetCurrentContext(cgl);
    work();
    if (before != cgl) CGLSetCurrentContext(before);
}
B32GLTexture *newTexture(CGLContextObj cgl, CVPixelBufferRef frame) {
    if (CVPixelBufferGetPixelFormatType(frame) != kCVPixelFormatType_32BGRA) return nil;
    B32GLTexture *texture = [[B32GLTexture alloc] init];
    texture->frame = CVPixelBufferRetain(frame);
    texture->target = GL_TEXTURE_RECTANGLE_ARB;
    texture->width = int(CVPixelBufferGetWidth(frame));
    texture->height = int(CVPixelBufferGetHeight(frame));
    texture->cgl = cgl;
    return texture;
}
void upload(B32GLTexture *texture) {
    if (texture->name || !texture->frame) return;
    CGLContextObj into = CGLGetCurrentContext() ?: texture->cgl;
    if (!into) return;
    CVPixelBufferRef frame = texture->frame;
    CVPixelBufferLockBaseAddress(frame, kCVPixelBufferLock_ReadOnly);
    withContext(into, [&] {
        GLint bound = 0, rowLength = 0, alignment = 4, skipRows = 0, skipPixels = 0, clientStorage = 0, unpackBuffer = 0;
        glGetIntegerv(GL_TEXTURE_BINDING_RECTANGLE_ARB, &bound);
        glGetIntegerv(GL_UNPACK_ROW_LENGTH, &rowLength);
        glGetIntegerv(GL_UNPACK_ALIGNMENT, &alignment);
        glGetIntegerv(GL_UNPACK_SKIP_ROWS, &skipRows);
        glGetIntegerv(GL_UNPACK_SKIP_PIXELS, &skipPixels);
        glGetIntegerv(GL_UNPACK_CLIENT_STORAGE_APPLE, &clientStorage);
        glGetIntegerv(GL_PIXEL_UNPACK_BUFFER_BINDING, &unpackBuffer);
        if (unpackBuffer) glBindBuffer(GL_PIXEL_UNPACK_BUFFER, 0);
        glPixelStorei(GL_UNPACK_ROW_LENGTH, GLint(CVPixelBufferGetBytesPerRow(frame) / 4));
        glPixelStorei(GL_UNPACK_ALIGNMENT, 4);
        glPixelStorei(GL_UNPACK_SKIP_ROWS, 0);
        glPixelStorei(GL_UNPACK_SKIP_PIXELS, 0);
        glPixelStorei(GL_UNPACK_CLIENT_STORAGE_APPLE, GL_FALSE);
        glGenTextures(1, &texture->name);
        glBindTexture(GL_TEXTURE_RECTANGLE_ARB, texture->name);
        glTexParameteri(GL_TEXTURE_RECTANGLE_ARB, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
        glTexParameteri(GL_TEXTURE_RECTANGLE_ARB, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
        glTexParameteri(GL_TEXTURE_RECTANGLE_ARB, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
        glTexParameteri(GL_TEXTURE_RECTANGLE_ARB, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
        glTexImage2D(GL_TEXTURE_RECTANGLE_ARB, 0, GL_RGBA8, texture->width, texture->height, 0, GL_BGRA,
                     GL_UNSIGNED_INT_8_8_8_8_REV, CVPixelBufferGetBaseAddress(frame));
        glBindTexture(GL_TEXTURE_RECTANGLE_ARB, GLuint(bound));
        glPixelStorei(GL_UNPACK_ROW_LENGTH, rowLength);
        glPixelStorei(GL_UNPACK_ALIGNMENT, alignment);
        glPixelStorei(GL_UNPACK_SKIP_ROWS, skipRows);
        glPixelStorei(GL_UNPACK_SKIP_PIXELS, skipPixels);
        glPixelStorei(GL_UNPACK_CLIENT_STORAGE_APPLE, clientStorage);
        if (unpackBuffer) glBindBuffer(GL_PIXEL_UNPACK_BUFFER, GLuint(unpackBuffer));
    });
    CVPixelBufferUnlockBaseAddress(frame, kCVPixelBufferLock_ReadOnly);
    texture->uploaded = into;
}
B32GLTexture *guestTexture(Call &c) {
    id texture = c.rt.bridge().toHost(c.args.ptr());
    return [texture isKindOfClass:[B32GLTexture class]] ? (B32GLTexture *)texture : nil;
}
}  // namespace
// OSStatus QTOpenGLTextureContextCreate(CFAllocatorRef, CGLContextObj, CGLPixelFormatObj, CFDictionaryRef,
// QTVisualContextRef *): a visual context whose images are textures in that CGL context.
B32_THUNK(_QTOpenGLTextureContextCreate) {
    c.args.ptr();
    CGLContextObj cgl = b32::appkit::cglFromGuest(c.args.u32());
    c.args.ptr(), c.args.ptr();
    GuestAddr out = c.args.ptr();
    if (out) c.mem.write<uint32_t>(out, 0);
    if (!cgl) return c.ret(uint32_t(int32_t(-50)));
    auto *context = new VisualContext;
    context->format = kCVPixelFormatType_32BGRA;
    context->cgl = cgl;
    GuestAddr handle = newVisualContextHandle(c, context);
    log("QTOpenGLTextureContextCreate: CGL context %p", (void *)cgl);
    if (out) c.mem.write<uint32_t>(out, handle);
    c.ret(0);
}
// OSStatus SetMovieVisualContext(Movie, QTVisualContextRef): the movie's frames go to the context (none for 0). A
// QTMovie's (its quickTimeMovie) through a video output on its player; a Movie Toolbox movie's by its own clock.
B32_THUNK(_SetMovieVisualContext) {
    GuestAddr movie = c.args.ptr();
    GuestAddr handle = c.args.ptr();
    std::lock_guard guard(moviesLock);
    if (auto it = qtMoviePlayers.find(movie); it != qtMoviePlayers.end()) {
        AVPlayerItem *item = it->second.currentItem;
        for (auto &[h, v] : visualContexts)
            if (v->item && v->item == item) detachOutput(v);
        auto ctx = visualContexts.find(handle);
        if (ctx != visualContexts.end() && item) {
            VisualContext *v = ctx->second;
            detachOutput(v);
            v->output = [[AVPlayerItemVideoOutput alloc]
                initWithPixelBufferAttributes:@{(id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA)}];
            v->item = [item retain];
            [item addOutput:v->output];
        }
        return c.ret(0);
    }
    if (auto it = pictures.find(movie); it != pictures.end()) it->second->context = handle;
    c.ret(0);
}
// GLuint CVOpenGLTextureGetName(CVOpenGLTextureRef), GLenum CVOpenGLTextureGetTarget(CVOpenGLTextureRef),
// Boolean CVOpenGLTextureIsFlipped(CVOpenGLTextureRef)
B32_THUNK(_CVOpenGLTextureGetName) {
    B32GLTexture *t = guestTexture(c);
    if (t) upload(t);
    c.ret(t ? t->name : 0);
}
B32_THUNK(_CVOpenGLTextureGetTarget) {
    B32GLTexture *t = guestTexture(c);
    c.ret(t ? t->target : 0);
}
B32_THUNK(_CVOpenGLTextureIsFlipped) { c.ret(guestTexture(c) ? 1 : 0); }
// void CVOpenGLTextureGetCleanTexCoords(CVOpenGLTextureRef, GLfloat lowerLeft[2], lowerRight[2], upperRight[2],
// upperLeft[2]): a rectangle texture's coordinates are in pixels; the rows are top first.
B32_THUNK(_CVOpenGLTextureGetCleanTexCoords) {
    B32GLTexture *t = guestTexture(c);
    float w = t ? float(t->width) : 0, h = t ? float(t->height) : 0;
    const float corners[4][2] = {{0, h}, {w, h}, {w, 0}, {0, 0}};
    for (const auto &corner : corners)
        if (GuestAddr p = c.args.ptr()) c.mem.write<float>(p, corner[0]), c.mem.write<float>(p + 4, corner[1]);
}
// void CVOpenGLTextureRelease(CVOpenGLTextureRef): the texture is deleted in its context.
B32_THUNK(_CVOpenGLTextureRelease) {
    B32GLTexture *t = guestTexture(c);
    if (!t) return;
    if (t->name && t->uploaded) withContext(t->uploaded, [&] { glDeleteTextures(1, &t->name); });
    t->name = 0;
    [t release];
}
// +[CIImage imageWithCVImageBuffer:] of an OpenGL texture context's image: Core Image is given the frame behind the
// texture (Jack of All Tribes draws its story's movies with a CIContext and never reads the texture's name).
namespace {
bool isCIImageClass(id receiver) { return object_isClass(receiver) && [(Class)receiver isSubclassOfClass:[CIImage class]]; }
}  // namespace
B32_OVERRIDE_WHEN(isCIImageClass, "imageWithCVImageBuffer:", "imageWithCVImageBuffer:options:") {
    id buffer = o.bridge.toHost(o.args.ptr());
    NSDictionary *options = strstr(o.name, "options:") ? o.bridge.toHost(o.args.ptr()) : nil;
    CVImageBufferRef image = [buffer isKindOfClass:[B32GLTexture class]] ? ((B32GLTexture *)buffer)->frame : (CVImageBufferRef)buffer;
    o.c.ret(o.bridge.toGuest(image ? [(Class)o.receiver imageWithCVImageBuffer:image options:options] : nil));
}
// void QTVisualContextTask(QTVisualContextRef)
B32_THUNK(_QTVisualContextTask) { taskContext(c, c.args.ptr()); }
// OSStatus QTVisualContextSetImageAvailableCallback(QTVisualContextRef, QTVisualContextImageAvailableCallback, void *refCon)
B32_THUNK(_QTVisualContextSetImageAvailableCallback) {
    VisualContext *context = visualContextOf(c.args.ptr());
    const GuestAddr callback = c.args.ptr(), refCon = c.args.ptr();
    std::lock_guard guard(moviesLock);
    if (context) context->available = callback, context->availableRefCon = refCon;
    if (context && callback) dispatch_async(dispatch_get_main_queue(), ^{ pollCallbacks(); });
    c.ret(context ? 0 : uint32_t(-50));
}
// Boolean QTVisualContextIsNewImageAvailable(QTVisualContextRef, const CVTimeStamp *): a frame not yet copied out.
B32_THUNK(_QTVisualContextIsNewImageAvailable) {
    GuestAddr handle = c.args.ptr();
    taskContext(c, handle);
    VisualContext *context = visualContextOf(handle);
    std::lock_guard guard(moviesLock);
    c.ret(context && context->fresh && context->latest ? 1 : 0);
}
// OSStatus QTVisualContextCopyImageForTime(QTVisualContextRef, CFAllocatorRef, const CVTimeStamp *, CVImageBufferRef *):
// the latest frame, converted into a new pixel buffer in guest memory that the guest releases.
B32_THUNK(_QTVisualContextCopyImageForTime) {
    GuestAddr handle = c.args.ptr();
    c.args.ptr(), c.args.ptr();
    GuestAddr out = c.args.ptr();
    if (out) c.mem.write<uint32_t>(out, 0);
    taskContext(c, handle);
    VisualContext *context = visualContextOf(handle);
    CVPixelBufferRef frame = nullptr;
    {
        std::lock_guard guard(moviesLock);
        if (context && context->latest) frame = CVPixelBufferRetain(context->latest), context->fresh = false;
    }
    if (!frame) return c.ret(uint32_t(int32_t(-50)));  // paramErr: nothing to give
    if (context->cgl) {
        B32GLTexture *texture = newTexture(context->cgl, frame);
        CVPixelBufferRelease(frame);
        if (!texture) return c.ret(uint32_t(int32_t(-50)));
        if (out) c.mem.write<uint32_t>(out, c.rt.bridge().toGuest(texture));
        return c.ret(0);
    }
    int srcW = int(CVPixelBufferGetWidth(frame)), srcH = int(CVPixelBufferGetHeight(frame));
    int w = context->width > 0 ? context->width : srcW, h = context->height > 0 ? context->height : srcH;
    OSType format = context->format;
    int bytes = format == kCVPixelFormatType_24RGB ? 3 : format == kCVPixelFormatType_422YpCbCr8 ? 2 : 4;
    size_t rowBytes = (size_t(w) * bytes + 15) & ~size_t(15);
    GuestAddr pixels = c.heap.calloc(1, uint32_t(rowBytes * h));
    CVPixelBufferLockBaseAddress(frame, kCVPixelBufferLock_ReadOnly);
    const uint8_t *src = static_cast<const uint8_t *>(CVPixelBufferGetBaseAddress(frame));
    size_t srcRow = CVPixelBufferGetBytesPerRow(frame);
    for (int y = 0; y < h && src; y++) {
        const uint8_t *line = src + size_t(y * srcH / h) * srcRow;
        uint8_t *dst = c.mem.ptr<uint8_t>(pixels + uint32_t(y * rowBytes));
        for (int x = 0; x < w; x++, dst += bytes) {
            const uint8_t *px = line + size_t(x * srcW / w) * 4;  // B, G, R, A
            switch (format) {
            case kCVPixelFormatType_422YpCbCr8: {  // Cb Y0 Cr Y1, by ITU-R BT.601, in the video range
                const int b = px[0], g = px[1], r = px[2];
                dst[1] = uint8_t(16 + (66 * r + 129 * g + 25 * b + 128) / 256);
                dst[0] = uint8_t(x & 1 ? 128 + (112 * r - 94 * g - 18 * b) / 256 : 128 + (112 * b - 74 * g - 38 * r) / 256);
                break;
            }
            case kCVPixelFormatType_32BGRA: dst[0] = px[0], dst[1] = px[1], dst[2] = px[2], dst[3] = 0xff; break;
            case kCVPixelFormatType_32RGBA: dst[0] = px[2], dst[1] = px[1], dst[2] = px[0], dst[3] = 0xff; break;
            case kCVPixelFormatType_32ABGR: dst[0] = 0xff, dst[1] = px[0], dst[2] = px[1], dst[3] = px[2]; break;
            case kCVPixelFormatType_24RGB: dst[0] = px[2], dst[1] = px[1], dst[2] = px[0]; break;
            default: dst[0] = 0xff, dst[1] = px[2], dst[2] = px[1], dst[3] = px[0]; break;  // 32ARGB
            }
        }
    }
    CVPixelBufferUnlockBaseAddress(frame, kCVPixelBufferLock_ReadOnly);
    CVPixelBufferRelease(frame);
    auto release = [](void *refCon, const void *) {
        objc::Bridge::shared()->runtime().heap().free(GuestAddr(uintptr_t(refCon)));
    };
    CVPixelBufferRef image = nullptr;
    CVReturn status = CVPixelBufferCreateWithBytes(nullptr, w, h, format, c.mem.ptr<void>(pixels), rowBytes, release,
                                                   (void *)uintptr_t(pixels), nullptr, &image);
    if (status != kCVReturnSuccess) {
        c.heap.free(pixels);
        return c.ret(uint32_t(status));
    }
    if (out) c.mem.write<uint32_t>(out, c.rt.bridge().toGuest((id)image));
    c.ret(0);
}
// void QTVisualContextRelease(QTVisualContextRef), QTVisualContextRef QTVisualContextRetain(QTVisualContextRef): a
// context is a host object, released by CFRelease as well (The Fall Trilogy).
B32_THUNK(_QTVisualContextRelease) {
    id box = c.rt.bridge().toHost(c.args.ptr());
    if ([box isKindOfClass:[B32VisualContext class]]) [box release];
}
B32_THUNK(_QTVisualContextRetain) {
    GuestAddr handle = c.args.ptr();
    id box = c.rt.bridge().toHost(handle);
    if ([box isKindOfClass:[B32VisualContext class]]) [box retain];
    c.ret(handle);
}
// TimeScale GetMovieTimeScale(Movie): QuickTime's default, as every time here is given in.
// void GetMovieNextInterestingTime(Movie, short flags, short typeCount, const OSType *types, TimeValue time, Fixed rate, TimeValue
// *interesting, TimeValue *duration): the start of the next sample after a time (or the last before it, with a negative rate)
// and how long it lasts, -1 for no more. nextTimeEdgeOK (1 << 14) counts one that starts at the time itself.
// The times are the video track's own, else the sound's, read once from the file. MovieDek counts a movie's frames so, with a rate of 0.
namespace {
struct SampleTimes {
    std::vector<int32_t> starts;
    int32_t end = 0;
};
const SampleTimes &sampleTimes(AVAsset *asset) {
    static std::mutex lock;
    static std::map<const void *, SampleTimes> known;  // the assets are retained with it
    std::lock_guard guard(lock);
    auto it = known.find((__bridge const void *)asset);
    if (it != known.end()) return it->second;
    SampleTimes made;
    AVAssetTrack *track = [asset tracksWithMediaType:AVMediaTypeVideo].firstObject ?: [asset tracksWithMediaType:AVMediaTypeAudio].firstObject;
    AVAssetReader *reader = track ? [AVAssetReader assetReaderWithAsset:asset error:nil] : nil;
    if (reader) {
        AVAssetReaderTrackOutput *output = [AVAssetReaderTrackOutput assetReaderTrackOutputWithTrack:track outputSettings:nil];
        [reader addOutput:output];
        if ([reader startReading])
            while (CMSampleBufferRef buffer = [output copyNextSampleBuffer]) {
                for (CMItemCount i = 0, count = CMSampleBufferGetNumSamples(buffer); i < count; i++) {
                    CMSampleTimingInfo timing;
                    if (CMSampleBufferGetSampleTimingInfo(buffer, i, &timing) == noErr && CMTIME_IS_NUMERIC(timing.presentationTimeStamp))
                        made.starts.push_back(int32_t(CMTimeConvertScale(timing.presentationTimeStamp, kTimeScale, kCMTimeRoundingMethod_RoundHalfAwayFromZero).value));
                }
                CFRelease(buffer);
            }
        std::sort(made.starts.begin(), made.starts.end());
        made.starts.erase(std::unique(made.starts.begin(), made.starts.end()), made.starts.end());
    }
    made.end = int32_t(CMTimeConvertScale(asset.duration, kTimeScale, kCMTimeRoundingMethod_RoundHalfAwayFromZero).value);
    return known[(__bridge const void *)[asset retain]] = std::move(made);
}
}  // namespace
B32_THUNK(_GetMovieNextInterestingTime) {
    const GuestAddr movie = c.args.ptr();
    const uint32_t flags = c.args.u32() & 0xffff;
    c.args.u32(), c.args.ptr();
    const int32_t time = c.args.i32(), rate = c.args.i32();
    const GuestAddr timeOut = c.args.ptr(), durationOut = c.args.ptr();
    AVAsset *asset = nil;
    if (MoviePicture *picture = pictureOf(movie)) asset = picture->asset;
    if (!asset) {
        std::lock_guard guard(moviesLock);
        if (auto it = qtMoviePlayers.find(movie); it != qtMoviePlayers.end()) asset = it->second.currentItem.asset;
    }
    int32_t found = -1, lasts = 0;
    if (asset) {
        const SampleTimes &times = sampleTimes(asset);
        const bool edge = flags & 0x4000;
        auto &starts = times.starts;
        auto at = starts.end();
        if (rate >= 0) at = edge ? std::lower_bound(starts.begin(), starts.end(), time) : std::upper_bound(starts.begin(), starts.end(), time);
        else {
            at = edge ? std::upper_bound(starts.begin(), starts.end(), time) : std::lower_bound(starts.begin(), starts.end(), time);
            at = at == starts.begin() ? starts.end() : at - 1;
        }
        if (at != starts.end()) found = *at, lasts = (at + 1 == starts.end() ? std::max(times.end, found) : *(at + 1)) - found;
    }
    if (timeOut) c.mem.write<int32_t>(timeOut, found);
    if (durationOut) c.mem.write<int32_t>(durationOut, lasts);
}
B32_THUNK(_GetMovieTimeScale) {
    const GuestAddr movie = c.args.ptr();
    if (b32::appkit::isWrittenMovie(movie)) return c.ret(uint32_t(b32::appkit::writtenScale(movie)));
    c.ret(uint32_t(kTimeScale));
}
// OSStatus NewMovieFromProperties(ItemCount inputCount, QTNewMoviePropertyElement *inputs, ItemCount outputCount,
//     QTNewMoviePropertyElement *outputs, Movie *): each element is { propClass, propID, propValueSize,
// propValueAddress, propStatus }, 20 bytes (Movies.h). The movie's place is 'dloc' with a CFString path ('cfnp',
// 'cfpp') or a CFURL ('cfur'); 'ctxt' 'visu' gives the visual context to draw into. Other properties are accepted.
B32_THUNK(_NewMovieFromProperties) {
    uint32_t count = c.args.u32();
    GuestAddr inputs = c.args.ptr();
    c.args.u32(), c.args.ptr();
    GuestAddr out = c.args.ptr();
    std::string path;
    GuestAddr context = 0;
    for (uint32_t i = 0; i < count; i++) {
        GuestAddr e = inputs + i * 20;
        uint32_t cls = c.mem.read<uint32_t>(e), prop = c.mem.read<uint32_t>(e + 4);
        GuestAddr value = c.mem.read<uint32_t>(e + 12);
        c.mem.write<uint32_t>(e + 16, 0);
        if (!value) continue;
        if (cls == 'dloc' && (prop == 'cfnp' || prop == 'cfpp')) {
            id string = c.rt.bridge().toHost(c.mem.read<uint32_t>(value));
            if ([string isKindOfClass:[NSString class]]) path = [string UTF8String];
        } else if (cls == 'dloc' && prop == 'cfur') {
            id url = c.rt.bridge().toHost(c.mem.read<uint32_t>(value));
            if ([url isKindOfClass:[NSURL class]] && [url path]) path = [[url path] UTF8String];
        } else if (cls == 'ctxt' && prop == 'visu') {
            context = c.mem.read<uint32_t>(value);
        }
    }
    GuestAddr movie = 0;
    int32_t status = path.empty() ? kFnfErr : openMovie(c.heap, path, true, &movie, "NewMovieFromProperties");
    if (movie && context)
        if (MoviePicture *p = pictureOf(movie)) p->context = context;
    if (out) c.mem.write<uint32_t>(out, movie);
    c.ret(uint32_t(status));
}

// --- movie controllers --------------------------------------------------------------------------------------------
// A controller stands for its movie's player, with no bar drawn: MCDoAction's play, time, volume and looping act on
// the player (REALbasic's MoviePlayer and its sounds: Walking Stick). The action filter is kept but not called.
// Actions (Movies.h): mcActionPlay 8 (Fixed rate), mcActionGoToTime 12 (TimeRecord *), mcActionSetVolume 14 (short),
// mcActionGetVolume 15 (short *), mcActionSetLooping 21 (Boolean), mcActionGetFlags 39 (long *),
// mcActionGetPlayRate 42 (Fixed *), mcActionPrerollAndPlay 55 and mcActionAutoPlay 83 (Fixed rate); the others are
// accepted and do nothing.
namespace {
std::unordered_map<GuestAddr, GuestAddr> controllers;  // controller -> movie
GuestAddr movieOfController(GuestAddr controller) {
    std::lock_guard guard(moviesLock);
    auto it = controllers.find(controller);
    return it == controllers.end() ? 0 : it->second;
}
}  // namespace
// MovieController NewMovieController(Movie, const Rect *movieRect, long flags): a picture's box is placed in the rect,
// centred unless mcTopLeftMovie (1), and scaled down to fit it with mcScaleMovieToFit (2) (Movies.h).
B32_THUNK(_NewMovieController) {
    GuestAddr movie = c.args.ptr();
    GuestAddr rect = c.args.ptr();
    uint32_t flags = c.args.u32();
    if (!movie) return c.ret(0);
    if (MoviePicture *p = pictureOf(movie); p && rect) {
        int top = c.mem.read<int16_t>(rect), left = c.mem.read<int16_t>(rect + 2);
        int rw = c.mem.read<int16_t>(rect + 6) - left, rh = c.mem.read<int16_t>(rect + 4) - top;
        double w = p->width, h = p->height;
        if ((flags & 2) && w > 0 && h > 0 && (w > rw || h > rh)) {
            double scale = std::min(rw / w, rh / h);
            w *= scale, h *= scale;
        }
        int x = (flags & 1) ? left : left + (rw - int(w)) / 2, y = (flags & 1) ? top : top + (rh - int(h)) / 2;
        p->box[0] = int16_t(y), p->box[1] = int16_t(x), p->box[2] = int16_t(y + int(h)), p->box[3] = int16_t(x + int(w));
    }
    GuestAddr controller = c.heap.calloc(1, 16);
    std::lock_guard guard(moviesLock);
    controllers[controller] = movie;
    c.ret(controller);
}
// void DisposeMovieController(MovieController)
B32_THUNK(_DisposeMovieController) {
    GuestAddr controller = c.args.ptr();
    std::lock_guard guard(moviesLock);
    if (controllers.erase(controller)) c.heap.free(controller);
}
// void SetMovieGWorld(Movie, CGrafPtr, GDHandle): where a picture is drawn (a sound has nothing to draw).
B32_THUNK(_SetMovieGWorld) {
    GuestAddr movie = c.args.ptr();
    GuestAddr port = c.args.ptr();
    MoviePicture *p = pictureOf(movie);
    // A QTMovie's, to be drawn with QuickDraw from now on: it has a picture of its own then, which the Movie Toolbox's calls for its time
    // and MoviesTask go to (RealPlayer Converter steps through a movie so, a frame at a time into an offscreen world).
    if (AVPlayer *player = !p && port ? videoPlayerOf(movie) : nil) {
        AVAsset *asset = player.currentItem.asset;
        if (AVAssetTrack *video = [asset tracksWithMediaType:AVMediaTypeVideo].firstObject; video && (p = newPicture(asset, video))) {
            log("SetMovieGWorld: a QTMovie's picture, %dx%d, for QuickDraw", p->width, p->height);
            std::lock_guard guard(moviesLock);
            pictures[movie] = p;
        }
    }
    if (p) p->port = port;
}
// void GetMovieBox(Movie, Rect *), SetMovieBox(Movie, const Rect *): a picture's box (top, left, bottom, right),
// its natural size at 0,0 to begin with; a sound's is empty.
B32_THUNK(_GetMovieBox) {
    GuestAddr movie = c.args.ptr();
    GuestAddr box = c.args.ptr();
    MoviePicture *p = pictureOf(movie);
    int16_t sides[4] = {0, 0, 0, 0};
    if (p) std::memcpy(sides, p->box, sizeof sides);
    else if (AVPlayer *player = videoPlayerOf(movie))
        if (AVAssetTrack *video = [player.currentItem.asset tracksWithMediaType:AVMediaTypeVideo].firstObject)
            sides[2] = int16_t(video.naturalSize.height), sides[3] = int16_t(video.naturalSize.width);
    for (int i = 0; i < 4 && box; i++) c.mem.write<int16_t>(box + 2 * i, sides[i]);
}
// void GetMovieNaturalBoundsRect(Movie, Rect *): the size its pictures have, from the top left; a QTMovie's too (NicePlayer).
B32_THUNK(_GetMovieNaturalBoundsRect) {
    const GuestAddr movie = c.args.ptr(), box = c.args.ptr();
    CGSize size = CGSizeZero;
    if (MoviePicture *p = pictureOf(movie)) size = CGSizeMake(p->width, p->height);
    else {
        std::lock_guard guard(moviesLock);
        if (auto it = qtMoviePlayers.find(movie); it != qtMoviePlayers.end())
            if (AVAssetTrack *track = [it->second.currentItem.asset tracksWithMediaType:AVMediaTypeVideo].firstObject)
                size = CGSizeApplyAffineTransform(track.naturalSize, track.preferredTransform);
    }
    const int16_t fields[4] = {0, 0, int16_t(std::abs(size.height)), int16_t(std::abs(size.width))};
    if (box) c.mem.writeArray<int16_t>(box, fields, 4);
}
// void SetMovieTimeValue(Movie, TimeValue): the movie's time, in its scale. void SetMovieTime(Movie, const TimeRecord *): the same, from a
// 64-bit value and its scale. void GoToEndOfMovie(Movie).
namespace {
void setMovieTime(GuestAddr movie, int32_t value) {
    if (AVAudioPlayer *player = playerOf(movie)) player.currentTime = value / kTimeScale;
    if (MoviePicture *p = pictureOf(movie)) {
        const double before = p->now();
        p->offset = value / kTimeScale;
        p->startedAt = NSProcessInfo.processInfo.systemUptime;
        if (p->offset < before) openReader(p);  // the frames are read forwards only
        return;
    }
    // The player's time follows when the seek is done; until then the movie's time is the one asked for. The seek can say that it is
    // done before it returns, so the lock is not kept for it.
    const double target = value / double(kTimeScale);
    AVPlayer *video = nil;
    {
        std::lock_guard guard(moviesLock);
        auto it = qtMoviePlayers.find(movie);
        if (it == qtMoviePlayers.end()) return;
        video = [[it->second retain] autorelease];
        movieTargets[movie] = target;
    }
    [video seekToTime:CMTimeMake(value, int32_t(kTimeScale)) toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero completionHandler:^(BOOL done) {
        std::lock_guard guard(moviesLock);
        if (auto set = movieTargets.find(movie); done && set != movieTargets.end() && set->second == target) movieTargets.erase(set);
    }];
}
}  // namespace
B32_THUNK(_SetMovieTimeValue) {
    const GuestAddr movie = c.args.ptr();
    setMovieTime(movie, c.args.i32());
}
B32_THUNK(_SetMovieTime) {
    const GuestAddr movie = c.args.ptr(), record = c.args.ptr();
    if (!record) return;
    const int32_t scale = c.mem.read<int32_t>(record + 8);
    setMovieTime(movie, int32_t(double(c.mem.read<int64_t>(record)) / (scale > 0 ? scale : kTimeScale) * kTimeScale));
}
// REALbasic's movies (Sh-CaBeCa's reading of a dropped movie). A MatrixRecord is nine 32-bit values, the last column in Fract. The movie's
// one leads from its natural size to its box, and each track's is the identity. The one track is the movie at movie + 8, and its media too.
namespace {
void writeMatrix(Call &c, GuestAddr out, double sx, double sy, double tx, double ty) {
    const int32_t m[9] = {int32_t(sx * 65536), 0, 0, 0, int32_t(sy * 65536), 0, int32_t(tx * 65536), int32_t(ty * 65536), 0x40000000};
    if (out) c.mem.writeArray<int32_t>(out, m, 9);
}
bool knownMovie(GuestAddr movie) { return movie && (playerOf(movie) || pictureOf(movie) || videoPlayerOf(movie)); }
int32_t durationOf(GuestAddr movie) {
    if (MoviePicture *p = pictureOf(movie)) return int32_t(p->duration * kTimeScale);
    if (AVPlayer *video = videoPlayerOf(movie)) return int32_t(inMovieScale(video.currentItem.asset.duration));
    AVAudioPlayer *player = playerOf(movie);
    return player ? int32_t(player.duration * kTimeScale) : 0;
}
}  // namespace
B32_THUNK(_GetMovieMatrix) {
    MoviePicture *p = pictureOf(c.args.ptr());
    const GuestAddr out = c.args.ptr();
    if (!p || !p->width || !p->height) return writeMatrix(c, out, 1, 1, 0, 0);
    writeMatrix(c, out, double(p->box[3] - p->box[1]) / p->width, double(p->box[2] - p->box[0]) / p->height, p->box[1], p->box[0]);
}
B32_THUNK(_SetMovieMatrix) {
    MoviePicture *p = pictureOf(c.args.ptr());
    const GuestAddr in = c.args.ptr();
    if (!p) return;
    double sx = 1, sy = 1, tx = 0, ty = 0;
    if (in) {
        sx = c.mem.read<int32_t>(in) / 65536.0, sy = c.mem.read<int32_t>(in + 16) / 65536.0;
        tx = c.mem.read<int32_t>(in + 24) / 65536.0, ty = c.mem.read<int32_t>(in + 28) / 65536.0;
    }
    p->box[0] = int16_t(std::lround(ty)), p->box[1] = int16_t(std::lround(tx));
    p->box[2] = int16_t(std::lround(ty + sy * p->height)), p->box[3] = int16_t(std::lround(tx + sx * p->width));
}
B32_THUNK(_GetTrackMatrix) {
    c.args.ptr();
    writeMatrix(c, c.args.ptr(), 1, 1, 0, 0);
}
B32_THUNK(_SetTrackMatrix) {}
// RgnHandle GetTrackClipRgn(Track): none, as no track is clipped here. RgnHandle GetTrackMovieBoundsRgn(Track): where the track's picture is
// in the movie, a region for the program to dispose of.
B32_THUNK(_GetTrackClipRgn) { c.ret(0); }
B32_THUNK(_GetTrackMovieBoundsRgn) {
    const GuestAddr track = c.args.ptr();
    MoviePicture *p = track > 8 ? pictureOf(b32::appkit::movieOfTrack(track)) : nullptr;
    const std::vector<uint8_t> record = b32::appkit::rectRegionRecord(0, 0, p ? p->height : 0, p ? p->width : 0);
    const GuestAddr handle = b32::appkit::newHandleOfSize(c, uint32_t(record.size())), region = c.mem.read<uint32_t>(handle);
    for (uint32_t i = 0; i + 1 < record.size(); i += 2) c.mem.write<uint16_t>(region + i, uint16_t(record[i] << 8 | record[i + 1]));
    c.ret(handle);
}
// OSErr CanQuickTimeOpenDataRef(Handle, OSType, Boolean *asPicture, Boolean *asMovie, Boolean *preferPicture, UInt32 flags): by the file's
// type, as its name and contents give it.
B32_THUNK(_CanQuickTimeOpenDataRef) {
    const std::string path = b32::appkit::movieDataRefPath(c, c.args.ptr());
    c.args.u32();
    const GuestAddr picture = c.args.ptr(), movie = c.args.ptr(), prefer = c.args.ptr();
    if (path.empty()) return c.ret(uint32_t(int32_t(kFnfErr)));
    NSString *type = [NSWorkspace.sharedWorkspace typeOfFile:@(path.c_str()) error:nil];
    const bool isPicture = type && [NSWorkspace.sharedWorkspace type:type conformsToType:@"public.image"];
    const bool isMovie = type && [NSWorkspace.sharedWorkspace type:type conformsToType:@"public.audiovisual-content"];
    if (picture) c.mem.write<uint8_t>(picture, isPicture);
    if (movie) c.mem.write<uint8_t>(movie, isMovie);
    if (prefer) c.mem.write<uint8_t>(prefer, isPicture && !isMovie);
    c.ret(0);
}
// void GetTrackDimensions(Track, Fixed *width, Fixed *height)
B32_THUNK(_GetTrackDimensions) {
    const GuestAddr track = c.args.ptr(), width = c.args.ptr(), height = c.args.ptr();
    MoviePicture *p = track > 8 ? pictureOf(b32::appkit::movieOfTrack(track)) : nullptr;
    if (b32::appkit::isSoundOfPicture(track)) p = nullptr;
    int32_t w = p ? p->width << 16 : 0, h = p ? p->height << 16 : 0;
    if (AVAssetTrack *video = !p && track > 8 && !b32::appkit::isSoundOfPicture(track) ? videoTrackOf(b32::appkit::movieOfTrack(track)) : nil) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        w = int32_t(video.naturalSize.width) << 16, h = int32_t(video.naturalSize.height) << 16;
#pragma clang diagnostic pop
    }
    b32::appkit::writtenDimensions(track, w, h);
    if (width) c.mem.write<int32_t>(width, w);
    if (height) c.mem.write<int32_t>(height, h);
}
// OSErr GetMovieVisualBrightness(Movie, Float32 *, UInt32 flags), and its contrast, hue and saturation: 0, the movie as it is. The Set calls
// answer noErr and change nothing.
#define B32_MOVIE_VISUAL(name)                              \
    B32_THUNK(_GetMovieVisual##name) {                      \
        c.args.ptr();                                       \
        if (GuestAddr out = c.args.ptr()) c.mem.write<float>(out, 0); \
        c.ret(0);                                           \
    }                                                       \
    B32_THUNK(_SetMovieVisual##name) { c.ret(0); }
B32_MOVIE_VISUAL(Brightness)
B32_MOVIE_VISUAL(Contrast)
B32_MOVIE_VISUAL(Hue)
B32_MOVIE_VISUAL(Saturation)
#undef B32_MOVIE_VISUAL
B32_THUNK(_GetMovieLoadState) { c.ret(100000); }  // kMovieLoadStateComplete
B32_THUNK(_GetMovieActive) { c.ret(1); }
B32_THUNK(_GetMoviePreferredVolume) { c.ret(0x100); }
B32_THUNK(_SetMoviePreferredVolume) {}
B32_THUNK(_SetMoviePreferredRate) {}
B32_THUNK(_GetMovieVolume) {
    AVAudioPlayer *player = playerOf(c.args.ptr());
    c.ret(player ? uint32_t(std::lround(player.volume * 256)) : 0x100);
}
B32_THUNK(_GetTrackVolume) {
    const GuestAddr track = c.args.ptr();
    AVAudioPlayer *player = track > 8 ? playerOf(b32::appkit::movieOfTrack(track)) : nil;
    c.ret(player ? uint32_t(std::lround(player.volume * 256)) : 0x100);
}
B32_THUNK(_SetMovieProgressProc) {}
B32_THUNK(_HasMovieChanged) {
    std::vector<uint8_t> description;
    c.ret(b32::appkit::changedImageDescription(c.args.ptr(), description));
}
B32_THUNK(_ClearMovieChanged) {}
B32_THUNK(_GetMoviePosterTime) { c.ret(0); }
// PicHandle GetMoviePict(Movie, TimeValue), GetMoviePosterPict(Movie), GetTrackPict(Track, TimeValue): a frame as a picture for the program
// to dispose of, 0 for a movie with none. The poster is the first frame here.
namespace {
GuestAddr framePict(Call &c, GuestAddr movie, double seconds) {
    const std::string path = b32::appkit::movieSourcePath(movie);
    if (path.empty()) return 0;
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:@(path.c_str())] options:nil];
    AVAssetImageGenerator *frames = [AVAssetImageGenerator assetImageGeneratorWithAsset:asset];
    frames.appliesPreferredTrackTransform = YES;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    CGImageRef frame = [frames copyCGImageAtTime:CMTimeMakeWithSeconds(seconds, 60000) actualTime:nullptr error:nil];
#pragma clang diagnostic pop
    if (!frame) return 0;
    NSBitmapImageRep *rep = [[[NSBitmapImageRep alloc] initWithCGImage:frame] autorelease];
    NSData *png = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
    const GuestAddr picture = png ? b32::appkit::pictureOfFile(c, png, int(CGImageGetWidth(frame)), int(CGImageGetHeight(frame))) : 0;
    CGImageRelease(frame);
    return picture;
}
}  // namespace
B32_THUNK(_GetMoviePosterPict) { c.ret(framePict(c, c.args.ptr(), 0)); }
B32_THUNK(_GetMoviePict) {
    const GuestAddr movie = c.args.ptr();
    c.ret(framePict(c, movie, c.args.i32() / kTimeScale));
}
B32_THUNK(_GetTrackPict) {
    const GuestAddr track = c.args.ptr();
    c.ret(track > 8 ? framePict(c, b32::appkit::movieOfTrack(track), c.args.i32() / kTimeScale) : 0);
}
B32_THUNK(_SetMoviePosterTime) {}
B32_THUNK(_SetMovieActiveSegment) {}
B32_THUNK(_SetMovieSelection) {}
B32_THUNK(_ClearMovieSelection) {}
B32_THUNK(_GetMovieActiveSegment) {
    const GuestAddr movie = c.args.ptr(), start = c.args.ptr(), lasts = c.args.ptr();
    if (start) c.mem.write<int32_t>(start, 0);
    if (lasts) c.mem.write<int32_t>(lasts, durationOf(movie));
}
// void GetMovieGWorld(Movie, CGrafPtr *port, GDHandle *device)
B32_THUNK(_GetMovieGWorld) {
    MoviePicture *p = pictureOf(c.args.ptr());
    const GuestAddr port = c.args.ptr(), device = c.args.ptr();
    if (port) c.mem.write<uint32_t>(port, p ? p->port : 0);
    if (device) c.mem.write<uint32_t>(device, 0);
}
B32_THUNK(_GetMovieTrack) {
    const GuestAddr movie = c.args.ptr();
    if (b32::appkit::isWrittenMovie(movie)) return c.ret(b32::appkit::writtenTrack(movie, c.args.i32(), 0));
    c.ret(knownMovie(movie) && c.args.i32() == 1 ? movie + 8 : 0);
}
B32_THUNK(_GetTrackMovie) {
    const GuestAddr track = c.args.ptr();
    if (GuestAddr movie = b32::appkit::writtenMovieOf(track)) return c.ret(movie);
    c.ret(track > 8 ? b32::appkit::movieOfTrack(track) : 0);
}
B32_THUNK(_GetTrackID) { c.ret(1); }
B32_THUNK(_GetTrackOffset) { c.ret(0); }
B32_THUNK(_GetTrackLayer) { c.ret(0); }
B32_THUNK(_SetTrackLayer) {}
B32_THUNK(_GetTrackReferenceCount) { c.ret(0); }
B32_THUNK(_GetTrackReference) { c.ret(0); }
B32_THUNK(_GetNextTrackReferenceType) { c.ret(0); }
B32_THUNK(_GetMediaTimeScale) {
    const GuestAddr media = c.args.ptr();
    int32_t scale = b32::appkit::writtenScale(media), duration = 0;
    if (!scale && !b32::appkit::soundMediaTiming(media, scale, duration)) scale = int32_t(kTimeScale);
    c.ret(uint32_t(scale));
}
B32_THUNK(_GetMediaDuration) {
    const GuestAddr media = c.args.ptr();
    if (b32::appkit::isWrittenTrack(media)) return c.ret(uint32_t(b32::appkit::writtenMediaDuration(media)));
    if (int32_t scale, duration; b32::appkit::soundMediaTiming(media, scale, duration)) return c.ret(uint32_t(duration));
    c.ret(uint32_t(media > 8 ? durationOf(b32::appkit::movieOfTrack(media)) : 0));
}
B32_THUNK(_TrackTimeToMediaTime) {
    const int32_t time = c.args.i32();
    int32_t scale = 0, duration = 0;
    c.ret(uint32_t(b32::appkit::soundMediaTiming(c.args.ptr(), scale, duration) ? int32_t(int64_t(time) * scale / int64_t(kTimeScale)) : time));
}
B32_THUNK(_GoToEndOfMovie) {
    const GuestAddr movie = c.args.ptr();
    setMovieTime(movie, durationOf(movie));
}

// void GetMediaSampleDescription(Media, long index, SampleDescriptionHandle): a picture's ImageDescription (ImageCompression.h, 86 bytes):
// the size 0, the codec 4, the version 16, the vendor 20, the qualities 24 and 28, the width 32 and height 34, 72 dpi as Fixed 36 and 40,
// the frame count 48, the codec's name (Str31) 50, the depth 82 and the color table 84.
B32_THUNK(_GetMediaSampleDescription) {
    const GuestAddr media = c.args.ptr();
    const int32_t index = c.args.i32();
    const GuestAddr handle = c.args.ptr();
    AVAssetTrack *track = media > 8 && !b32::appkit::isSoundOfPicture(media) ? videoTrackOf(b32::appkit::movieOfTrack(media)) : nil;
    if (!track && handle) b32::appkit::describeSoundMedia(c, media, index, handle);
    if (!track || !handle) return;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    CMFormatDescriptionRef format = index >= 1 && index <= NSInteger(track.formatDescriptions.count) ? (CMFormatDescriptionRef)track.formatDescriptions[NSUInteger(index - 1)] : nullptr;
    const CGSize natural = track.naturalSize;
#pragma clang diagnostic pop
    if (std::vector<uint8_t> now; index == 1 && b32::appkit::changedImageDescription(b32::appkit::movieOfTrack(media), now) && b32::appkit::writeImageDescriptionBytes(c, now, handle)) return;
    if (!format || b32::appkit::writeImageDescription(c, format, handle)) return;
    const CMVideoDimensions coded = CMVideoFormatDescriptionGetDimensions(format);
    const FourCharCode codec = CMFormatDescriptionGetMediaSubType(format);
    b32::appkit::setHandleSize(c, handle, 86);
    const GuestAddr d = c.mem.read<uint32_t>(handle);
    for (uint32_t i = 0; i < 86; i++) c.mem.write<uint8_t>(d + i, 0);
    c.mem.write<uint32_t>(d, 86), c.mem.write<uint32_t>(d + 4, codec);
    c.mem.write<uint32_t>(d + 20, 'appl'), c.mem.write<uint32_t>(d + 24, 512), c.mem.write<uint32_t>(d + 28, 512);
    c.mem.write<int16_t>(d + 32, int16_t(coded.width ? coded.width : natural.width));
    c.mem.write<int16_t>(d + 34, int16_t(coded.height ? coded.height : natural.height));
    c.mem.write<uint32_t>(d + 36, 72u << 16), c.mem.write<uint32_t>(d + 40, 72u << 16), c.mem.write<int16_t>(d + 48, 1);
    const char *name = codec == 'avc1' ? "H.264" : codec == 'mp4v' ? "MPEG-4 Video" : codec == 'jpeg' ? "Photo - JPEG" : "";
    c.mem.write<uint8_t>(d + 50, uint8_t(std::strlen(name))), c.mem.copyIn(d + 51, name, std::strlen(name));
    c.mem.write<int16_t>(d + 82, 24), c.mem.write<int16_t>(d + 84, -1);
}
B32_THUNK(_SetMovieBox) {
    GuestAddr movie = c.args.ptr();
    GuestAddr box = c.args.ptr();
    if (MoviePicture *p = pictureOf(movie); p && box)
        for (int i = 0; i < 4; i++) p->box[i] = c.mem.read<int16_t>(box + 2 * i);
}
// ComponentResult MCSetActionFilterWithRefCon(MovieController, MCActionFilterWithRefConUPP, long refCon)
B32_THUNK(_MCSetActionFilterWithRefCon) { c.ret(0); }
// ComponentResult MCSetControllerBoundsRect(MovieController, const Rect *); MCGetControllerBoundsRect(..., Rect *):
// no bar, an empty rect.
B32_THUNK(_MCSetControllerBoundsRect) { c.ret(0); }
B32_THUNK(_MCGetControllerBoundsRect) {
    c.args.ptr();
    GuestAddr rect = c.args.ptr();
    if (rect) for (uint32_t i = 0; i < 8; i += 2) c.mem.write<int16_t>(rect + i, 0);
    c.ret(0);
}
// ComponentResult MCIdle(MovieController), MCMovieChanged(MovieController, Movie), MCDraw(MovieController,
// WindowRef), MCClick(MovieController, WindowRef, Point, long when, long modifiers): the player plays by itself; a
// playing picture's frame due is drawn at MCIdle.
B32_THUNK(_MCIdle) {
    if (MoviePicture *p = pictureOf(movieOfController(c.args.ptr())); p) task(c, p);  // stopped too: its first frame, or the one gone to
    c.ret(0);
}
B32_THUNK(_MCMovieChanged) { c.ret(0); }
// OSErr UpdateMovie(Movie): its present frame, after the window under it was drawn.
B32_THUNK(_UpdateMovie) {
    if (MoviePicture *p = pictureOf(c.args.ptr())) redraw(c, p);
    c.ret(0);
}
B32_THUNK(_MCDraw) {
    if (MoviePicture *p = pictureOf(movieOfController(c.args.ptr()))) redraw(c, p);
    c.ret(0);
}
B32_THUNK(_MCClick) { c.ret(0); }
// Movie MCGetIndMovie(MovieController, short index): its one movie, at index 0.
B32_THUNK(_MCGetIndMovie) {
    GuestAddr movie = movieOfController(c.args.ptr());
    c.ret(int16_t(c.args.u32()) == 0 ? movie : 0);
}
// ComponentResult MCDoAction(MovieController, short action, void *params)
B32_THUNK(_MCDoAction) {
    GuestAddr movie = movieOfController(c.args.ptr());
    int action = int16_t(c.args.u32());
    uint32_t param = c.args.u32();
    if (MoviePicture *p = pictureOf(movie)) {
        if (action == 8 || action == 55 || action == 83) {  // play at a rate (0 pauses), as StartMovie and StopMovie
            if (int32_t(param) != 0 && !p->running) p->startedAt = NSProcessInfo.processInfo.systemUptime, p->running = true;
            if (int32_t(param) == 0 && p->running) p->offset = p->now(), p->running = false;
        }
        if (action == 42 && param) c.mem.write<int32_t>(param, p->running ? 0x10000 : 0);
    }
    AVAudioPlayer *player = playerOf(movie);
    if (!player) return c.ret(0);
    switch (action) {
    case 8: case 55: case 83:  // play at a rate (0 pauses)
        if (int32_t(param) != 0) {
            [player play];
            std::lock_guard guard(moviesLock);
            started[movie] = true;
        } else {
            [player pause];
        }
        break;
    case 12:  // go to a time: TimeRecord { value (64 bits), scale, base }
        if (param) {
            int64_t value = c.mem.read<int64_t>(param);
            int32_t scale = c.mem.read<int32_t>(param + 8);
            player.currentTime = scale > 0 ? double(value) / scale : 0;
        }
        break;
    case 14: player.volume = std::max(0.0f, std::min(1.0f, int16_t(param) / 256.0f)); break;
    case 15: if (param) c.mem.write<int16_t>(param, int16_t(lround(player.volume * 256))); break;
    case 21: player.numberOfLoops = (param & 0xFF) ? -1 : 0; break;
    case 39: if (param) c.mem.write<uint32_t>(param, 0); break;
    case 42: if (param) c.mem.write<int32_t>(param, player.playing ? 0x10000 : 0); break;
    default: break;
    }
    c.ret(0);
}

// AppKit's NSMovie, which today's AppKit keeps only as a class with no methods: what the guest gets for the name
// (Bridge::stubForName), a QuickTime Movie opened from the URL as NewMovieFromFile opens one, and handed out by
// -QTMovie for the Movie Toolbox calls (Phoenix Ball plays its music so, StartMovie and IsMovieDone).
@interface B32Compat_NSMovie : NSObject {
    GuestAddr movie_;
}
@end
@implementation B32Compat_NSMovie
- (id)initWithURL:(NSURL *)url byReference:(BOOL)byRef {
    if (!(self = [super init])) return nil;
    std::string path = url.isFileURL ? url.path.UTF8String : "";
    if (path.empty() || openMovie(objc::Bridge::shared()->runtime().heap(), path, true, &movie_, "NSMovie") != 0) {
        [self release];
        return nil;
    }
    return self;
}
- (void)dealloc {
    if (movie_) disposeMovie(objc::Bridge::shared()->runtime().heap(), movie_);
    [super dealloc];
}
// The guest Movie (a 32-bit guest address, so typed here as a 32-bit integer).
- (unsigned int)QTMovie { return movie_; }
+ (NSArray *)movieUnfilteredFileTypes { return @[ @"mov", @"m4a", @"mp3", @"aiff", @"wav", @"mp4" ]; }
@end

// QTKit's QTMovie: what the guest gets for the class name QTMovie, which the host no longer has (see
// Bridge::stubForName). A movie that is sound only plays on an AVAudioPlayer (Mr Dork 2's music); one with a picture
// on an AVPlayer, shown by a QTMovieView it is given to (core/appkit/compat.mm) and posting QTMovieDidEndNotification
// at its end (Clandestiny's background loop). The rest of QTKit (visual contexts, editing) isn't here.
// QTKit's QTTime as the guest lays it out: { long long timeValue; long timeScale; long flags }, 16 bytes. The bridge
// converts it field by field, and it reads a host `q` as the guest's 32-bit long (a 64-bit host encodes long so),
// so the time value is two 32-bit halves, low first.
struct B32QTTime {
    uint32_t valueLow, valueHigh;
    int32_t timeScale;
    int32_t flags;
};
static B32QTTime b32QTTime(long long value, int32_t scale, int32_t flags = 0) {
    return B32QTTime{uint32_t(uint64_t(value)), uint32_t(uint64_t(value) >> 32), scale, flags};
}
// In the movie's scale, which GetMovieTimeScale and the Movie Toolbox's times have: MovieDek takes the scale from -duration for a time
// from GetMovieNextInterestingTime.
static B32QTTime b32QTTime(CMTime t) {
    if (!CMTIME_IS_NUMERIC(t)) return b32QTTime(0, int32_t(kTimeScale), 1);  // kQTTimeIsIndefinite
    return b32QTTime(CMTimeConvertScale(t, int32_t(kTimeScale), kCMTimeRoundingMethod_RoundHalfAwayFromZero).value, int32_t(kTimeScale));
}
// QTTime.h and QTTimeRange.h: a time or a range in an NSValue, as the attributes have them.
struct B32QTTimeRange {
    B32QTTime time, duration;
};
@interface NSValue (B32QTTimeExtensions)
@end
@implementation NSValue (B32QTTimeExtensions)
+ (NSValue *)valueWithQTTime:(B32QTTime)time { return [NSValue valueWithBytes:&time objCType:@encode(B32QTTime)]; }
+ (NSValue *)valueWithQTTimeRange:(B32QTTimeRange)range { return [NSValue valueWithBytes:&range objCType:@encode(B32QTTimeRange)]; }
- (B32QTTime)QTTimeValue {
    B32QTTime time = {};
    if (std::strcmp(self.objCType, @encode(B32QTTime)) == 0) [self getValue:&time size:sizeof time];
    return time;
}
- (B32QTTimeRange)QTTimeRangeValue {
    B32QTTimeRange range = {};
    if (std::strcmp(self.objCType, @encode(B32QTTimeRange)) == 0) [self getValue:&range size:sizeof range];
    return range;
}
@end
// QTKit's QTTrack, one of a movie's tracks as tracksOfMediaType: and tracks give them: whether it is enabled, which
// for a movie with a picture switches the AVPlayerItemTrack. The track stands for its QTMedia too, and its
// quickTimeMedia is a token with the track's Mac OS language code in it, for GetMediaLanguage (Destination Treasure
// Island enables the sound track of its intro movie in the game's language). A track with no language has none (0).
// CFLocaleGetLanguageRegionEncodingForLocaleIdentifier is exported by today's CoreFoundation but in no header; it
// gives Script.h's codes for ISO 639 codes ("fra" French, 1).
static const uint32_t kMediaLanguageToken = 0x4D4C0000;  // 'ML', the language in the low 16 bits
extern "C" Boolean CFLocaleGetLanguageRegionEncodingForLocaleIdentifier(CFStringRef, LangCode *, RegionCode *, ScriptCode *,
                                                                        CFStringEncoding *);
@interface B32Compat_QTTrack : NSObject {
    AVPlayerItemTrack *track_;
    BOOL enabled_;
    float volume_;
}
@end
@implementation B32Compat_QTTrack
- (id)initWithTrack:(AVPlayerItemTrack *)track {
    if ((self = [super init])) {
        volume_ = 1;
        track_ = [track retain];
        enabled_ = track ? track.enabled : YES;
    }
    return self;
}
- (void)dealloc {
    [track_ release];
    [super dealloc];
}
- (BOOL)isEnabled { return enabled_; }
- (void)setEnabled:(BOOL)enabled {
    enabled_ = enabled;
    track_.enabled = enabled;
}
- (id)media { return track_ ? self : nil; }
- (uint32_t)quickTimeMedia {
    NSString *language = track_.assetTrack.languageCode;
    if (!language.length || [language isEqualToString:@"und"]) return 0;
    LangCode code = 0;
    RegionCode region;
    ScriptCode script;
    CFStringEncoding encoding;
    if (!CFLocaleGetLanguageRegionEncodingForLocaleIdentifier((CFStringRef)language, &code, &region, &script, &encoding))
        return 0;
    return kMediaLanguageToken | uint16_t(code);
}
- (id)attributeForKey:(NSString *)key {
    if ([key isEqualToString:@"QTTrackDisplayNameAttribute"])
        return [track_.assetTrack.mediaType isEqualToString:AVMediaTypeVideo] ? @"Video Track" : @"Sound Track";
    if ([key isEqualToString:@"QTTrackMediaTypeAttribute"]) return track_.assetTrack.mediaType ?: AVMediaTypeAudio;
    if ([key isEqualToString:@"QTTrackEnabledAttribute"]) return @(enabled_);
    if ([key isEqualToString:@"QTTrackVolumeAttribute"]) return @(volume_);
    if ([key isEqualToString:@"QTTrackDimensionsAttribute"]) return [NSValue valueWithSize:[self apertureModeDimensionsForMode:nil]];
    if ([key isEqualToString:@"QTMediaTypeAttribute"]) return track_.assetTrack.mediaType ?: AVMediaTypeAudio;
    if ([key isEqualToString:@"QTMediaTimeScaleAttribute"]) return @(track_ ? long(track_.assetTrack.naturalTimeScale) : 600L);
    // A program divides the one by the other for the frame rate (zeitAnker Teletext's "Framerate does not match").
    if ([key isEqualToString:@"QTMediaSampleCountAttribute"]) return track_ ? @(long([self sampleCount])) : nil;
    if ([key isEqualToString:@"QTMediaDurationAttribute"] || [key isEqualToString:@"QTTrackRangeAttribute"]) {
        if (!track_) return nil;
        const int32_t scale = [key hasPrefix:@"QTMedia"] ? std::max<int32_t>(track_.assetTrack.naturalTimeScale, 1) : int32_t(kTimeScale);
        const CMTime length = CMTimeConvertScale(track_.assetTrack.timeRange.duration, scale, kCMTimeRoundingMethod_RoundHalfAwayFromZero);
        const B32QTTime time = b32QTTime(length.value, scale);
        if ([key hasPrefix:@"QTMedia"]) return [NSValue valueWithQTTime:time];
        return [NSValue valueWithQTTimeRange:{b32QTTime(0, scale), time}];
    }
    if ([key isEqualToString:@"QTMediaQualityAttribute"]) return @(short(0));
    if ([key isEqualToString:@"QTTrackIDAttribute"]) return @(long(track_.assetTrack.trackID));
    if ([key isEqualToString:@"QTTrackTimeScaleAttribute"]) return @(long(kTimeScale));
    if ([key isEqualToString:@"QTTrackLayerAttribute"]) return @(short(0));
    return nil;
}
- (int64_t)sampleCount {
    AVAssetTrack *track = track_.assetTrack;
    if (track.canProvideSampleCursors)
        if (AVSampleCursor *cursor = [track makeSampleCursorAtFirstSampleInDecodeOrder]) return [cursor stepInDecodeOrderByCount:INT64_MAX] + 1;
    return std::llround(CMTimeGetSeconds(track.timeRange.duration) * track.nominalFrameRate);
}
- (void)setAttribute:(id)value forKey:(NSString *)key {
    if ([key isEqualToString:@"QTTrackEnabledAttribute"]) [self setEnabled:[value boolValue]];
    if ([key isEqualToString:@"QTTrackVolumeAttribute"]) volume_ = [value floatValue];
}
- (void)setTrackAttributes:(NSDictionary *)attributes {
    for (NSString *key in attributes) [self setAttribute:attributes[key] forKey:key];
}
- (void)setMediaAttributes:(NSDictionary *)attributes {}
- (float)volume { return volume_; }
- (void)setVolume:(float)volume { volume_ = volume; }
- (id)movie { return nil; }
- (uint32_t)quickTimeTrack { return 0; }
- (BOOL)hasCharacteristic:(NSString *)characteristic {
    const BOOL video = [track_.assetTrack.mediaType isEqualToString:AVMediaTypeVideo];
    if ([characteristic isEqualToString:@"QTMediaCharacteristicVisual"]) return video;
    if ([characteristic isEqualToString:@"QTMediaCharacteristicAudio"]) return !video;
    return NO;
}
// The size of the picture in an aperture mode: the track's, in each, since the picture here has no clean aperture of its own.
- (NSSize)apertureModeDimensionsForMode:(NSString *)mode {
    const CGSize size = track_ ? CGSizeApplyAffineTransform(track_.assetTrack.naturalSize, track_.assetTrack.preferredTransform) : CGSizeZero;
    return NSMakeSize(std::fabs(size.width), std::fabs(size.height));
}
- (void)setApertureModeDimensions:(NSSize)dimensions forMode:(NSString *)mode {}
- (void)generateApertureModeDimensions {}
- (void)removeApertureModeDimensions {}
- (NSDictionary *)trackAttributes {
    NSMutableDictionary *all = [NSMutableDictionary dictionary];
    for (NSString *key in @[@"QTTrackDisplayNameAttribute", @"QTTrackMediaTypeAttribute", @"QTTrackEnabledAttribute"]) all[key] = [self attributeForKey:key];
    return all;
}
- (NSDictionary *)mediaAttributes {
    NSMutableDictionary *all = [NSMutableDictionary dictionary];
    for (NSString *key in @[@"QTMediaTypeAttribute", @"QTMediaTimeScaleAttribute", @"QTMediaSampleCountAttribute", @"QTMediaDurationAttribute", @"QTMediaQualityAttribute"])
        if (id value = [self attributeForKey:key]) all[key] = value;
    return all;
}
- (id)track { return self; }  // the track stands for its media too
- (id)insertSegmentOfTrack:(id)track timeRange:(B32QTTimeRange)range atTime:(B32QTTime)time { return nil; }
- (void)insertSegmentOfTrack:(id)track fromRange:(B32QTTimeRange)from scaledToRange:(B32QTTimeRange)to {}
- (void)insertEmptySegmentAt:(B32QTTimeRange)range {}
- (void)deleteSegment:(B32QTTimeRange)range {}
- (void)scaleSegment:(B32QTTimeRange)range newDuration:(B32QTTime)duration {}
- (void)addImage:(id)image forDuration:(B32QTTime)duration withAttributes:(NSDictionary *)attributes {}
+ (id)trackWithQuickTimeTrack:(uint32_t)track error:(NSError **)error { return [[[self alloc] initWithQuickTimeTrack:track error:error] autorelease]; }
- (id)initWithQuickTimeTrack:(uint32_t)track error:(NSError **)error { return [self initWithTrack:nil]; }
@end
// short GetMediaLanguage(Media): the language a QTTrack's quickTimeMedia token holds, English (0) for any other.
B32_THUNK(_GetMediaLanguage) {
    uint32_t media = c.args.u32();
    c.ret((media & 0xFFFF0000) == kMediaLanguageToken ? media & 0xFFFF : 0);
}

// QTKit's QTDataReference: a file, a URL or data in memory that a movie is made from (Building Academy's sounds, read
// out of its archive).
@interface B32Compat_QTDataReference : NSObject {
    NSData *data_;
    NSURL *url_;
    NSString *name_, *type_;
}
@end
@implementation B32Compat_QTDataReference
+ (id)dataReferenceWithReferenceToData:(NSData *)data { return [self dataReferenceWithReferenceToData:data name:nil MIMEType:nil]; }
+ (id)dataReferenceWithReferenceToData:(NSData *)data name:(NSString *)name MIMEType:(NSString *)type {
    return [[[self alloc] initWithReferenceToData:data name:name MIMEType:type] autorelease];
}
+ (id)dataReferenceWithReferenceToFile:(NSString *)path { return [[[self alloc] initWithReferenceToFile:path] autorelease]; }
+ (id)dataReferenceWithReferenceToURL:(NSURL *)url { return [[[self alloc] initWithReferenceToURL:url] autorelease]; }
- (id)initWithReferenceToData:(NSData *)data { return [self initWithReferenceToData:data name:nil MIMEType:nil]; }
- (id)initWithReferenceToData:(NSData *)data name:(NSString *)name MIMEType:(NSString *)type {
    if ((self = [super init])) {
        data_ = [data copy];
        name_ = [name copy];
        type_ = [type copy];
    }
    return self;
}
- (id)initWithReferenceToFile:(NSString *)path { return [self initWithReferenceToURL:path ? [NSURL fileURLWithPath:path] : nil]; }
- (id)initWithReferenceToURL:(NSURL *)url {
    if ((self = [super init])) url_ = [url copy];
    return self;
}
- (void)dealloc {
    [data_ release];
    [url_ release];
    [name_ release];
    [type_ release];
    [super dealloc];
}
- (NSData *)referenceData { return data_; }
- (NSURL *)referenceURL { return url_; }
- (NSString *)referenceFile { return url_.fileURL ? url_.path : nil; }
- (NSString *)name { return name_; }
- (NSString *)MIMEType { return type_; }
@end

// QTKit's QTMedia for a media of the Movie Toolbox's.
@interface B32Compat_QTMedia : NSObject {
    uint32_t media_;
    NSMutableDictionary *attributes_;
}
@end
@implementation B32Compat_QTMedia
+ (id)mediaWithQuickTimeMedia:(uint32_t)media error:(NSError **)error { return [[[self alloc] initWithQuickTimeMedia:media error:error] autorelease]; }
- (id)initWithQuickTimeMedia:(uint32_t)media error:(NSError **)error {
    if ((self = [super init])) media_ = media, attributes_ = [NSMutableDictionary new];
    return self;
}
- (void)dealloc {
    [attributes_ release];
    [super dealloc];
}
- (uint32_t)quickTimeMedia { return media_; }
- (NSDictionary *)mediaAttributes { return attributes_; }
- (void)setMediaAttributes:(NSDictionary *)attributes { [attributes_ addEntriesFromDictionary:attributes]; }
- (id)attributeForKey:(NSString *)key { return attributes_[key]; }
- (void)setAttribute:(id)value forKey:(NSString *)key { attributes_[key] = value; }
- (BOOL)hasCharacteristic:(NSString *)characteristic { return NO; }
- (id)track { return nil; }
@end

@interface B32Compat_QTMovie : NSObject <AVAudioPlayerDelegate> {
    AVAudioPlayer *player_;
    AVPlayer *video_;
    id endObserver_;
    GuestAddr quickTimeMovie_;  // quickTimeMovie's handle, made when first asked for
    BOOL wraps_;                // it is the program's movie (movieWithQuickTimeMovie:), not one made here
    id delegate_;
    BOOL idling_;
@public
    BOOL ended_;  // played to its end (AVPlayer's time can stop short of the duration there)
    BOOL written_;                    // made to be written to (initToWritableFile:error:), with the Movie Toolbox's calls on its quickTimeMovie
    AVMutableComposition *pieces_;    // or by putting parts of other movies together, in it or in an empty movie (+movie)
}
@end
@implementation B32Compat_QTMovie
// An empty movie, to which a program would add tracks. Nothing plays from it.
+ (id)movie { return [[[self alloc] init] autorelease]; }
+ (id)movieNamed:(NSString *)name error:(NSError **)error {
    NSString *path = nil;
    for (NSString *type in @[@"", @"mov", @"mp4", @"m4v", @"aif", @"aiff", @"mp3", @"wav"])
        if ((path = [NSBundle.mainBundle pathForResource:name ofType:type])) break;
    return [[[self alloc] initWithFile:path error:error] autorelease];
}
// Each thread that uses QuickTime says so. There is nothing to set up.
+ (void)enterQTKitOnThread {}
// A QTMovie for a movie of the Movie Toolbox's that the program made. Its -quickTimeMovie is that movie.
+ (id)movieWithQuickTimeMovie:(uint32_t)movie disposeWhenDone:(BOOL)dispose error:(NSError **)error {
    return [[[self alloc] initWithQuickTimeMovie:movie disposeWhenDone:dispose error:error] autorelease];
}
- (id)initWithQuickTimeMovie:(uint32_t)movie disposeWhenDone:(BOOL)dispose error:(NSError **)error {
    if ((self = [self init])) quickTimeMovie_ = movie, wraps_ = YES;
    return self;
}
+ (void)enterQTKitOnThreadDisablingThreadSafetyProtection {}
+ (void)exitQTKitOnThread {}
+ (NSArray *)movieUnfilteredFileTypes { return [self movieFileTypes:0]; }
// The extensions, then the classic file types as an open panel takes them, 'MooV' with its quotes. QTIncludeStillImageTypes (1) adds pictures.
+ (NSArray *)movieFileTypes:(NSUInteger)options {
    NSMutableArray *types = [NSMutableArray arrayWithObjects:@"mov", @"qt", @"mp4", @"m4v", @"m4a", @"m4b", @"mp3", @"aif", @"aiff", @"aifc", @"wav", @"au",
                                                             @"caf", @"aac", @"ac3", @"3gp", @"3g2", @"mpg", @"mpeg", @"avi", @"'MooV'", @"'mpg4'",
                                                             @"'M4V '", @"'M4A '", @"'AIFF'", @"'WAVE'", nil];
    if (options & 1) [types addObjectsFromArray:@[ @"png", @"jpg", @"jpeg", @"gif", @"tif", @"tiff", @"bmp", @"pict", @"psd" ]];
    return types;
}
// The same as uniform type identifiers.
+ (NSArray *)movieTypesWithOptions:(NSUInteger)options {
    NSMutableArray *types = [NSMutableArray arrayWithObjects:@"public.movie", @"public.audio", @"com.apple.quicktime-movie", @"public.mpeg-4", @"public.mp3", nil];
    if (options & 1) [types addObject:@"public.image"];
    return types;
}
+ (NSArray *)movieUnfilteredPasteboardTypes { return @[]; }
+ (BOOL)canInitWithFile:(NSString *)path { return [[NSFileManager defaultManager] isReadableFileAtPath:path]; }
+ (BOOL)canInitWithURL:(NSURL *)url { return url.isFileURL ? [self canInitWithFile:url.path] : url != nil; }
+ (BOOL)canInitWithPasteboard:(id)pasteboard { return NO; }
+ (id)movieWithAttributes:(NSDictionary *)attributes error:(NSError **)error {
    return [[[self alloc] initWithAttributes:attributes error:error] autorelease];
}
+ (id)movieWithFile:(NSString *)path error:(NSError **)error { return [[[self alloc] initWithFile:path error:error] autorelease]; }
+ (id)movieWithURL:(NSURL *)url error:(NSError **)error { return [[[self alloc] initWithURL:url error:error] autorelease]; }
+ (id)movieWithData:(NSData *)data error:(NSError **)error { return [[[self alloc] initWithData:data error:error] autorelease]; }
- (id)initWithData:(NSData *)data error:(NSError **)error {
    return [self initWithDataReference:[B32Compat_QTDataReference dataReferenceWithReferenceToData:data] error:error];
}
+ (id)movieWithPasteboard:(id)pasteboard error:(NSError **)error { return nil; }
- (id)initWithPasteboard:(id)pasteboard error:(NSError **)error {
    [self release];
    return nil;
}
- (id)delegate { return delegate_; }
- (void)setDelegate:(id)delegate { delegate_ = delegate; }
- (void)setIdling:(BOOL)idling { idling_ = idling; }
- (BOOL)isIdling { return idling_; }
- (BOOL)attachToCurrentThread { return YES; }
- (BOOL)detachFromCurrentThread { return YES; }
- (void)invalidate { [self stop]; }
- (void)gotoPosterTime { [self gotoBeginning]; }
- (void)gotoNextSelectionPoint {}
- (void)gotoPreviousSelectionPoint {}
- (void)generateApertureModeDimensions {}
- (void)removeApertureModeDimensions {}
- (uint32_t)quickTimeMovieController { return 0; }
// A movie from a file is played here and not edited. One made to be written to is.
- (BOOL)canUpdateMovieFile { return written_; }
- (BOOL)updateMovieFile { return written_ && !b32::appkit::finishedMoviePath(quickTimeMovie_).empty(); }
- (BOOL)removeChapters { return NO; }
- (void)removeTrack:(id)track {}
- (NSData *)movieFormatRepresentation { return nil; }
- (BOOL)writeToFile:(NSString *)path withAttributes:(NSDictionary *)attributes { return [self writeToFile:path withAttributes:attributes error:nil]; }
// The movie flattened, or exported in the kind of file that QTMovieExportType says. The export's settings are not read, so
// a movie from a file is only flattened.
- (BOOL)writeToFile:(NSString *)path withAttributes:(NSDictionary *)attributes error:(NSError **)error {
    const BOOL exports = [attributes[@"QTMovieExport"] boolValue];
    const uint32_t type = exports ? [attributes[@"QTMovieExportType"] unsignedIntValue] : 'MooV';
    const std::string to = path.length ? path.fileSystemRepresentation : "";
    if (pieces_.tracks.count && b32::appkit::exportMovie(pieces_, to, type)) return YES;
    if (written_ && !pieces_.tracks.count) {
        if (type == 'MooV' || !type) {
            if (b32::appkit::flattenMovie(quickTimeMovie_, to)) return YES;
        } else if (const std::string from = b32::appkit::finishedMoviePath(quickTimeMovie_); !from.empty()) {
            if (b32::appkit::exportMovie([AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:@(from.c_str())] options:nil], to, type)) return YES;
        }
    }
    if (!written_ && !exports && [self b32Asset] && b32::appkit::exportMovie([self b32Asset], to, type)) return YES;
    if (error) *error = [NSError errorWithDomain:NSOSStatusErrorDomain code:-2195 userInfo:nil];  // kQTPropertyNotSupportedErr
    return NO;
}
// The source is named by one of the attributes, a file, a URL, a data reference or data. The rest go to the movie.
- (id)initWithAttributes:(NSDictionary *)attributes error:(NSError **)error {
    id movie = nil;
    if (id reference = attributes[@"QTMovieDataReferenceAttribute"]) movie = [self initWithDataReference:reference error:error];
    else if (NSURL *url = attributes[@"QTMovieURLAttribute"]) movie = [self initWithURL:url error:error];
    else if (NSData *data = attributes[@"QTMovieDataAttribute"])
        movie = [self initWithDataReference:[B32Compat_QTDataReference dataReferenceWithReferenceToData:data] error:error];
    else movie = [self initWithFile:attributes[@"QTMovieFileNameAttribute"] error:error];
    for (NSString *key in attributes)
        if (![@[ @"QTMovieDataReferenceAttribute", @"QTMovieURLAttribute", @"QTMovieDataAttribute", @"QTMovieFileNameAttribute" ] containsObject:key])
            [movie setAttribute:attributes[key] forKey:key];
    return movie;
}
- (id)initWithFile:(NSString *)path error:(NSError **)error {
    return [self initWithURL:path ? [NSURL fileURLWithPath:path] : nil error:error];
}
+ (BOOL)canInitWithDataReference:(B32Compat_QTDataReference *)reference { return reference.referenceData || reference.referenceURL; }
+ (id)movieWithDataReference:(B32Compat_QTDataReference *)reference error:(NSError **)error {
    return [[[self alloc] initWithDataReference:reference error:error] autorelease];
}
// Data in memory plays when it is sound.
- (id)initWithDataReference:(B32Compat_QTDataReference *)reference error:(NSError **)error {
    if (!reference.referenceData) return [self initWithURL:reference.referenceURL error:error];
    if (!(self = [super init])) return nil;
    NSError *failure = nil;
    player_ = [[AVAudioPlayer alloc] initWithData:reference.referenceData error:&failure];
    if (!player_) player_ = (AVAudioPlayer *)[[B32MIDIMoviePlayer alloc] initWithData:reference.referenceData];
    player_.delegate = self;
    [player_ prepareToPlay];
    log("QTMovie from %lu bytes (%s): %s", (unsigned long)reference.referenceData.length, reference.name.UTF8String ?: "", player_ ? "sound" : "not playable");
    if (player_) return self;
    if (error) *error = failure;
    [self release];
    return nil;
}
- (id)initWithURL:(NSURL *)url error:(NSError **)error {
    if (!(self = [super init])) return nil;
    AVURLAsset *asset = url ? movieAsset(url) : nil;
    if (asset && [asset tracksWithMediaType:AVMediaTypeVideo].count > 0) {
        video_ = [[AVPlayer alloc] initWithPlayerItem:[AVPlayerItem playerItemWithAsset:asset]];
        video_.actionAtItemEnd = AVPlayerActionAtItemEndPause;
        B32Compat_QTMovie *movie = self;  // not retained: the observer goes in dealloc
        endObserver_ = [[[NSNotificationCenter defaultCenter]
            addObserverForName:AVPlayerItemDidPlayToEndTimeNotification object:video_.currentItem queue:NSOperationQueue.mainQueue
                    usingBlock:^(NSNotification *) {
                        // QTMovieDidEndNotification by its name, as the guest gets it (QTKit's string constant).
                        movie->ended_ = YES;
                        [[NSNotificationCenter defaultCenter] postNotificationName:@"QTMovieDidEndNotification" object:movie];
                    }] retain];
        log("QTMovie %s: picture and sound", url.path.UTF8String ?: "");
        return self;
    } else if (url) {
        NSError *failure = nil;
        player_ = [[AVAudioPlayer alloc] initWithContentsOfURL:url error:&failure];
        // A MIDI file, which QuickTime played with its synthesizer (Aria Maestosa plays its songs so).
        if (!player_) player_ = (AVAudioPlayer *)[[B32MIDIMoviePlayer alloc] initWithURL:url];
        player_.delegate = self;
        if (player_) [player_ prepareToPlay];
        log("QTMovie %s: %s", url.path.UTF8String ?: "", player_ ? "sound" : "not playable");
        if (!player_ && error) *error = failure;
    }
    if (!player_) {
        [self release];
        return nil;
    }
    return self;
}
// What the movie was opened from, for a part of it to go into another.
- (AVAsset *)b32Asset {
    if (video_) return video_.currentItem.asset;
    return player_.url ? [AVURLAsset URLAssetWithURL:player_.url options:nil] : nil;
}
- (void)dealloc {
    if (written_) b32::appkit::disposeWrittenMovie(objc::Bridge::shared()->runtime().heap(), quickTimeMovie_);
    [pieces_ release];
    if (quickTimeMovie_ && !wraps_) {
        {
            std::lock_guard guard(moviesLock);
            qtMoviePlayers.erase(quickTimeMovie_);
            qtMovieSounds.erase(quickTimeMovie_);
            if (auto it = pictures.find(quickTimeMovie_); it != pictures.end()) deletePicture(it->second), pictures.erase(it);
            for (auto &[h, v] : visualContexts)
                if (v->item && v->item == video_.currentItem) detachOutput(v);
        }
        objc::Bridge::shared()->runtime().heap().free(quickTimeMovie_);
    }
    if (endObserver_) [[NSNotificationCenter defaultCenter] removeObserver:endObserver_];
    [endObserver_ release];
    [video_ pause];
    [video_ release];
    player_.delegate = nil;
    [player_ stop];
    [player_ release];
    [super dealloc];
}
// The AVPlayer of a movie with a picture, for QTMovieView; nil for one that is sound only.
- (AVPlayer *)b32VideoPlayer { return video_; }
// The Movie Toolbox's Movie for this QTMovie: a small guest block that SetMovieVisualContext knows by it.
- (unsigned int)quickTimeMovie {
    if (!quickTimeMovie_) {
        quickTimeMovie_ = objc::Bridge::shared()->runtime().heap().calloc(1, 16);
        std::lock_guard guard(moviesLock);
        qtMoviePlayers[quickTimeMovie_] = video_;
        if (player_) qtMovieSounds[quickTimeMovie_] = player_;
    }
    return quickTimeMovie_;
}
// Played at its end, a movie with a picture starts again from the beginning (Clandestiny loops its background so).
- (void)play {
    if (video_) {
        if (ended_) [video_ seekToTime:kCMTimeZero];
        ended_ = NO;
        [video_ play];
    }
    if (player_) ended_ = NO;
    [player_ play];
}
- (void)stop {
    [video_ pause];
    [player_ pause];
}
// Plays as soon as enough is loaded, which it is.
- (void)autoplay { [self play]; }
- (void)audioPlayerDidFinishPlaying:(AVAudioPlayer *)player successfully:(BOOL)ok {
    ended_ = YES;
    [[NSNotificationCenter defaultCenter] postNotificationName:@"QTMovieDidEndNotification" object:self];
}
- (void)gotoBeginning {
    [video_ seekToTime:kCMTimeZero];
    ended_ = NO;
    player_.currentTime = 0;
}
- (void)gotoEnd {
    if (video_) [video_ seekToTime:video_.currentItem.duration];
    player_.currentTime = player_.duration;
}
- (float)volume { return video_ ? video_.volume : player_.volume; }
- (void)setVolume:(float)volume {
    video_.volume = volume;
    player_.volume = volume;
}
- (BOOL)muted { return video_ ? video_.muted : player_.volume == 0; }
- (void)setMuted:(BOOL)muted {
    video_.muted = muted;
    if (muted) player_.volume = 0;
}
- (float)rate { return video_ ? video_.rate : player_.playing ? 1 : 0; }
- (void)setRate:(float)rate {
    if (video_) video_.rate = rate;
    else if (rate > 0) [player_ play];
    else [player_ pause];
}
// -duration, -currentTime and -setCurrentTime: in QTKit's QTTime, which the guest lays out as B32QTTime.
- (B32QTTime)duration {
    if (pieces_.tracks.count) return b32QTTime(pieces_.duration);
    if (written_) return b32QTTime(b32::appkit::writtenDuration(quickTimeMovie_), b32::appkit::writtenScale(quickTimeMovie_));
    if (video_) return b32QTTime(video_.currentItem.asset.duration);
    return b32QTTime(llround(player_.duration * 600), 600);
}
// At its end a movie's time is its duration exactly, as QTKit's was. AVPlayer's time there is in another time scale
// and need not match to the nanosecond, and the end notification comes through the main queue, which a program
// polling on the main thread keeps waiting. Emma and the Inventor polls until QTTimeCompare(duration, currentTime) is
// equal before going on from each movie.
- (B32QTTime)currentTime {
    if (video_ && (ended_ || CMTimeCompare(video_.currentTime, video_.currentItem.asset.duration) >= 0)) return [self duration];
    if (video_) return b32QTTime(video_.currentTime);
    return b32QTTime(llround(player_.currentTime * 600), 600);
}
- (void)setCurrentTime:(B32QTTime)time {
    long long value = (long long)(uint64_t(time.valueHigh) << 32 | time.valueLow);
    double seconds = time.timeScale ? double(value) / time.timeScale : 0;
    if (video_) [video_ seekToTime:CMTimeMakeWithSeconds(seconds, 600)];
    player_.currentTime = seconds;
    ended_ = NO;
}
// QTMovieLoopsAttribute ("QTMovieLoopsAttribute") as a number: whether it plays over again for ever. The attributes with nothing behind them here are kept as they are set.
- (void)setAttribute:(id)value forKey:(NSString *)key {
    if ([key isEqualToString:@"QTMovieLoopsAttribute"]) player_.numberOfLoops = [value boolValue] ? -1 : 0;
    else if ([key isEqualToString:@"QTMovieRateAttribute"]) self.rate = [value floatValue];
    else if ([key isEqualToString:@"QTMovieVolumeAttribute"]) self.volume = [value floatValue];
    else if ([key isEqualToString:@"QTMovieMutedAttribute"]) self.muted = [value boolValue];
    else if ([key isEqualToString:@"QTMovieCurrentTimeAttribute"]) [self setCurrentTime:[value QTTimeValue]];
    else if ([key isEqualToString:@"QTMovieDelegateAttribute"]) [self setDelegate:value];
    else if (value && key) {
        NSMutableDictionary *set = objc_getAssociatedObject(self, @selector(attributeForKey:));
        if (!set) objc_setAssociatedObject(self, @selector(attributeForKey:), set = [NSMutableDictionary dictionary], OBJC_ASSOCIATION_RETAIN);
        set[key] = value;
    }
}
- (id)attributeForKey:(NSString *)key {
    if (id set = key ? ((NSDictionary *)objc_getAssociatedObject(self, @selector(attributeForKey:)))[key] : nil) return set;
    if ([key isEqualToString:@"QTMovieDurationAttribute"]) return [NSValue valueWithQTTime:[self duration]];
    if ([key isEqualToString:@"QTMovieCurrentTimeAttribute"]) return [NSValue valueWithQTTime:[self currentTime]];
    if ([key isEqualToString:@"QTMoviePosterTimeAttribute"]) return [NSValue valueWithQTTime:b32QTTime(0, int32_t(kTimeScale))];
    if ([key isEqualToString:@"QTMovieSelectionAttribute"] || [key isEqualToString:@"QTMoviePreviewRangeAttribute"])
        return [NSValue valueWithQTTimeRange:{b32QTTime(0, int32_t(kTimeScale)), b32QTTime(0, int32_t(kTimeScale))}];
    if ([key isEqualToString:@"QTMovieTimeScaleAttribute"]) return @(long(kTimeScale));
    if ([key isEqualToString:@"QTMovieDelegateAttribute"]) return delegate_;
    for (NSString *yes in @[@"QTMovieHasDurationAttribute", @"QTMovieIsLinearAttribute", @"QTMovieIsSteppableAttribute", @"QTMovieIsActiveAttribute", @"QTMovieRateChangesPreservePitchAttribute"])
        if ([key isEqualToString:yes]) return @YES;
    for (NSString *no in @[@"QTMovieEditableAttribute", @"QTMovieIsInteractiveAttribute", @"QTMovieLoopsBackAndForthAttribute", @"QTMoviePlaysAllFramesAttribute", @"QTMoviePlaysSelectionOnlyAttribute",
                           @"QTMoviePreferredMutedAttribute", @"QTMoviePreviewModeAttribute", @"QTMovieAutoAlternatesAttribute", @"QTMovieHasApertureModeDimensionsAttribute"])
        if ([key isEqualToString:no]) return @NO;
    if ([key isEqualToString:@"QTMoviePreferredVolumeAttribute"]) return @1.0f;
    if ([key isEqualToString:@"QTMovieDataSizeAttribute"] || [key isEqualToString:@"QTMovieCreationTimeAttribute"] || [key isEqualToString:@"QTMovieModificationTimeAttribute"]) {
        AVAsset *from = video_.currentItem.asset;
        NSURL *file = [from isKindOfClass:AVURLAsset.class] ? ((AVURLAsset *)from).URL : player_.url;
        NSDictionary *about = file.fileURL ? [NSFileManager.defaultManager attributesOfItemAtPath:file.path error:nil] : nil;
        return about[[key hasPrefix:@"QTMovieData"] ? NSFileSize : [key hasPrefix:@"QTMovieCreation"] ? NSFileCreationDate : NSFileModificationDate];
    }
    if ([key isEqualToString:@"QTMovieLoopsAttribute"]) return @(player_.numberOfLoops < 0);
    if ([key isEqualToString:@"QTMovieLoadStateAttribute"]) return @(100000);  // QTMovieLoadStateComplete (QTMovie.h)
    AVAsset *asset = video_.currentItem.asset;
    if ([key isEqualToString:@"QTMovieHasVideoAttribute"]) return @(video_ != nil);
    if ([key isEqualToString:@"QTMovieHasAudioAttribute"]) return @(player_ != nil || [asset tracksWithMediaType:AVMediaTypeAudio].count > 0);
    if ([key isEqualToString:@"QTMovieNaturalSizeAttribute"] || [key isEqualToString:@"QTMovieCurrentSizeAttribute"])
        return [NSValue valueWithSize:[self b32PictureSize]];
    if ([key isEqualToString:@"QTMovieRateAttribute"]) return @(self.rate);
    if ([key isEqualToString:@"QTMoviePreferredRateAttribute"]) return @1.0f;
    if ([key isEqualToString:@"QTMovieVolumeAttribute"]) return @(self.volume);
    if ([key isEqualToString:@"QTMovieMutedAttribute"]) return @(self.muted);
    NSURL *url = [asset isKindOfClass:AVURLAsset.class] ? ((AVURLAsset *)asset).URL : player_.url;
    if ([key isEqualToString:@"QTMovieURLAttribute"]) return url;
    if ([key isEqualToString:@"QTMovieFileNameAttribute"]) return url.path;
    if ([key isEqualToString:@"QTMovieDisplayNameAttribute"]) return url.lastPathComponent;
    return nil;
}
- (NSSize)b32PictureSize {
    AVAssetTrack *track = [video_.currentItem.asset tracksWithMediaType:AVMediaTypeVideo].firstObject;
    if (!track) return NSZeroSize;
    const CGSize turned = CGSizeApplyAffineTransform(track.naturalSize, track.preferredTransform);
    return NSMakeSize(std::abs(turned.width), std::abs(turned.height));
}
// A frame as a picture: at a time, now, and the poster's, which is the first frame here. nil for a movie that is sound only.
- (NSImage *)b32FrameAt:(CMTime)time {
    AVAsset *asset = video_.currentItem.asset;
    if (!asset) return nil;
    AVAssetImageGenerator *frames = [AVAssetImageGenerator assetImageGeneratorWithAsset:asset];
    frames.appliesPreferredTrackTransform = YES;
    frames.requestedTimeToleranceBefore = frames.requestedTimeToleranceAfter = kCMTimeZero;
    CGImageRef frame = [frames copyCGImageAtTime:time actualTime:nullptr error:nil];
    if (!frame) {  // past the last frame, or between two that are far apart
        frames.requestedTimeToleranceBefore = frames.requestedTimeToleranceAfter = kCMTimePositiveInfinity;
        frame = [frames copyCGImageAtTime:time actualTime:nullptr error:nil];
    }
    if (!frame) return nil;
    NSImage *image = [[[NSImage alloc] initWithSize:NSMakeSize(CGImageGetWidth(frame), CGImageGetHeight(frame))] autorelease];
    [image addRepresentation:[[[NSBitmapImageRep alloc] initWithCGImage:frame] autorelease]];
    CGImageRelease(frame);
    return image;
}
- (NSImage *)frameImageAtTime:(B32QTTime)time {
    const long long value = (long long)(uint64_t(time.valueHigh) << 32 | time.valueLow);
    return [self b32FrameAt:time.timeScale ? CMTimeMake(value, int32_t(time.timeScale)) : kCMTimeZero];
}
// frameImageAtTime:withAttributes:error: gives an NSImage, or a CGImageRef for the attribute QTMovieFrameImageType of QTMovieFrameImageTypeCGImageRef.
- (id)frameImageAtTime:(B32QTTime)time withAttributes:(NSDictionary *)attributes error:(NSError **)error {
    NSImage *image = [self frameImageAtTime:time];
    if (NSValue *size = attributes[@"QTMovieFrameImageSize"]; size && image) image.size = size.sizeValue;
    if (!image && error) *error = [NSError errorWithDomain:NSOSStatusErrorDomain code:-2010 userInfo:nil];
    if (![attributes[@"QTMovieFrameImageType"] isEqual:@"QTMovieFrameImageTypeCGImageRef"]) return image;
    return (id)[image CGImageForProposedRect:nullptr context:nil hints:nil];
}
// The selection, a range of the movie the program sets and reads. A movie made to be written to, or an empty one, is edited by
// adding parts of others to it. The other editing methods do nothing.
- (void)setSelection:(B32QTTimeRange)range { [self setAttribute:[NSValue valueWithQTTimeRange:range] forKey:@"QTMovieSelectionAttribute"]; }
- (B32QTTime)selectionStart { return [[self attributeForKey:@"QTMovieSelectionAttribute"] QTTimeRangeValue].time; }
- (B32QTTime)selectionDuration { return [[self attributeForKey:@"QTMovieSelectionAttribute"] QTTimeRangeValue].duration; }
- (B32QTTime)selectionEnd {
    const B32QTTimeRange range = [[self attributeForKey:@"QTMovieSelectionAttribute"] QTTimeRangeValue];
    auto value = [](B32QTTime t) { return (long long)(uint64_t(t.valueHigh) << 32 | t.valueLow); };
    if (!range.time.timeScale || !range.duration.timeScale) return range.time;
    return b32QTTime(value(range.time) + value(range.duration) * range.time.timeScale / range.duration.timeScale, range.time.timeScale);
}
- (void)replaceSelectionWithSelectionFromMovie:(id)movie {}
- (void)appendSelectionFromMovie:(id)movie {
    const B32QTTimeRange range = [[movie attributeForKey:@"QTMovieSelectionAttribute"] QTTimeRangeValue];
    [self b32Insert:movie range:range at:pieces_ ? pieces_.duration : kCMTimeZero];
}
- (void)insertSegmentOfMovie:(id)movie timeRange:(B32QTTimeRange)range atTime:(B32QTTime)time {
    [self b32Insert:movie range:range at:time.timeScale ? CMTimeMake((long long)(uint64_t(time.valueHigh) << 32 | time.valueLow), int32_t(time.timeScale)) : kCMTimeZero];
}
- (void)b32Insert:(B32Compat_QTMovie *)movie range:(B32QTTimeRange)range at:(CMTime)at {
    AVAsset *from = [movie isKindOfClass:B32Compat_QTMovie.class] ? [movie b32Asset] : nil;
    auto time = [](B32QTTime t) { return t.timeScale ? CMTimeMake((long long)(uint64_t(t.valueHigh) << 32 | t.valueLow), int32_t(t.timeScale)) : kCMTimeZero; };
    // AddMovie puts its clips in an empty movie and then writes that.
    const bool empty = !video_ && !player_ && !quickTimeMovie_;
    if (!(written_ || empty) || !from) return;
    if (!pieces_) pieces_ = [[AVMutableComposition alloc] init];
    NSError *error = nil;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    const CMTimeRange part = CMTimeRangeGetIntersection(CMTimeRangeMake(time(range.time), time(range.duration)), CMTimeRangeMake(kCMTimeZero, from.duration));
    const bool put = !CMTIMERANGE_IS_EMPTY(part) && [pieces_ insertTimeRange:part ofAsset:from atTime:at error:&error];
#pragma clang diagnostic pop
    log("QTMovie: %.3f s put at %.3f s: %s", CMTimeGetSeconds(part.duration), CMTimeGetSeconds(at), put ? "yes" : error.description.UTF8String ?: "nothing");
}
- (void)insertSegmentOfMovie:(id)movie fromRange:(B32QTTimeRange)from scaledToRange:(B32QTTimeRange)to {}
- (void)insertEmptySegmentAt:(B32QTTimeRange)range {}
- (void)deleteSegment:(B32QTTimeRange)range {}
- (void)scaleSegment:(B32QTTimeRange)range newDuration:(B32QTTime)duration {}
- (id)insertSegmentOfTrack:(id)track timeRange:(B32QTTimeRange)range atTime:(B32QTTime)time { return nil; }
- (id)insertSegmentOfTrack:(id)track fromRange:(B32QTTimeRange)from scaledToRange:(B32QTTimeRange)to { return nil; }
- (void)addChapters:(NSArray *)chapters withAttributes:(NSDictionary *)attributes error:(NSError **)error {}
- (void)setVisualContext:(uint32_t)context {}
- (uint32_t)visualContext { return 0; }
- (id)initToWritableDataReference:(id)reference error:(NSError **)error { return [self initToWritableData:nil error:error]; }
// A part of a movie as a movie: all of it here.
- (id)initWithMovie:(id)movie timeRange:(B32QTTimeRange)range error:(NSError **)error {
    NSURL *url = [movie attributeForKey:@"QTMovieURLAttribute"];
    return [self initWithFile:url.path error:error];
}
- (id)movieWithTimeRange:(B32QTTimeRange)range error:(NSError **)error { return [[[B32Compat_QTMovie alloc] initWithMovie:self timeRange:range error:error] autorelease]; }
- (NSImage *)currentFrameImage { return [self b32FrameAt:video_ ? video_.currentTime : kCMTimeZero]; }
- (NSImage *)posterImage { return [self b32FrameAt:kCMTimeZero]; }
- (NSDictionary *)movieAttributes {
    NSMutableDictionary *all = [NSMutableDictionary dictionary];
    for (NSString *key in @[@"QTMovieHasVideoAttribute", @"QTMovieHasAudioAttribute", @"QTMovieNaturalSizeAttribute", @"QTMovieRateAttribute",
                            @"QTMovieVolumeAttribute", @"QTMovieMutedAttribute", @"QTMovieURLAttribute", @"QTMovieFileNameAttribute",
                            @"QTMovieDisplayNameAttribute", @"QTMovieLoadStateAttribute", @"QTMovieLoopsAttribute", @"QTMovieDurationAttribute",
                            @"QTMovieCurrentTimeAttribute", @"QTMovieTimeScaleAttribute", @"QTMovieCurrentSizeAttribute", @"QTMovieHasDurationAttribute",
                            @"QTMovieEditableAttribute", @"QTMoviePreferredRateAttribute", @"QTMoviePreferredVolumeAttribute", @"QTMovieSelectionAttribute"])
        if (id value = [self attributeForKey:key]) all[key] = value;
    return all;
}
// Chapters (QTMovie.h, 10.5): a movie has none here (NicePlayer asks each movie it opens).
- (BOOL)hasChapters { return NO; }
- (NSInteger)chapterCount { return 0; }
- (NSArray *)chapters { return @[]; }
- (NSArray *)chapterList { return @[]; }  // private, and NicePlayer's way to them
- (NSInteger)currentChapterIndex { return 0; }
- (B32QTTime)maxTimeLoaded { return [self duration]; }
- (NSInteger)chapterIndexForTime:(B32QTTime)time { return 0; }
- (B32QTTime)startTimeOfChapter:(NSInteger)index { return b32QTTime(0, int32_t(kTimeScale)); }
- (void)setMovieAttributes:(NSDictionary *)attributes {
    for (NSString *key in attributes) [self setAttribute:attributes[key] forKey:key];
}
// The picture paused at the next frame, or the one before.
- (void)b32Step:(int)by {
    AVAsset *asset = video_.currentItem.asset;
    if (!asset) return;
    [video_ pause];
    const std::vector<int32_t> &starts = sampleTimes(asset).starts;
    const int32_t now = int32_t(CMTimeConvertScale(video_.currentTime, int32_t(kTimeScale), kCMTimeRoundingMethod_RoundHalfAwayFromZero).value);
    auto at = by > 0 ? std::upper_bound(starts.begin(), starts.end(), now) : std::lower_bound(starts.begin(), starts.end(), now);
    if (by > 0 ? at == starts.end() : at == starts.begin()) return;
    [self setCurrentTime:b32QTTime(by > 0 ? *at : *(at - 1), int32_t(kTimeScale))];
}
- (void)stepForward { [self b32Step:1]; }
- (void)stepBackward { [self b32Step:-1]; }
// A movie to be made, in a new file or in memory. The program adds to it with the Movie Toolbox's calls on its quickTimeMovie, or with
// parts of other movies. One in memory is in a temporary file here until it is written somewhere, and the program's data stays empty.
- (id)initToWritableData:(id)data error:(NSError **)error { return [self b32InitToWrite:"" error:error]; }
- (id)initToWritableFile:(NSString *)path error:(NSError **)error {
    if (!path.length) return [self b32InitToWrite:"/" error:error];
    return [self b32InitToWrite:path.fileSystemRepresentation error:error];
}
// The image at its size in points, over black.
- (void)addImage:(NSImage *)image forDuration:(B32QTTime)duration withAttributes:(NSDictionary *)attributes {
    const int width = int(std::lround(image.size.width)), height = int(std::lround(image.size.height));
    if (!written_ || width < 1 || height < 1 || width > 16384 || height > 16384)
        return log("-[QTMovie addImage:]: %s", written_ ? "no image" : "the movie is not one to write to");
    std::vector<uint8_t> pixels(size_t(width) * size_t(height) * 4), rgb(size_t(width) * size_t(height) * 3);
    CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef context = CGBitmapContextCreate(pixels.data(), size_t(width), size_t(height), 8, size_t(width) * 4, space, uint32_t(kCGImageAlphaNoneSkipLast));
    CGColorSpaceRelease(space);
    if (!context) return;
    CGContextSetRGBFillColor(context, 0, 0, 0, 1);
    CGContextFillRect(context, CGRectMake(0, 0, width, height));
    [NSGraphicsContext saveGraphicsState];
    NSGraphicsContext.currentContext = [NSGraphicsContext graphicsContextWithCGContext:context flipped:NO];
    [image drawInRect:NSMakeRect(0, 0, width, height) fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1];
    [NSGraphicsContext restoreGraphicsState];
    CGContextRelease(context);
    for (size_t i = 0, n = rgb.size() / 3; i < n; i++) std::memcpy(&rgb[i * 3], &pixels[i * 4], 3);
    // The codec is a string of its four letters, or a number.
    id codec = attributes[@"QTAddImageCodecType"];
    uint32_t type = 0;
    if ([codec isKindOfClass:[NSString class]] && [codec length] == 4)
        for (NSUInteger i = 0; i < 4; i++) type = type << 8 | ([codec characterAtIndex:i] & 0xFF);
    else if ([codec isKindOfClass:[NSNumber class]]) type = [codec unsignedIntValue];
    NSNumber *quality = attributes[@"QTAddImageCodecQuality"], *scale = attributes[@"QTTrackTimeScaleAttribute"];
    const int32_t status = b32::appkit::addMovieImage(objc::Bridge::shared()->runtime().heap(), quickTimeMovie_, rgb, width, height,
                                                      int64_t(uint64_t(duration.valueHigh) << 32 | duration.valueLow), duration.timeScale, type, quality ? quality.unsignedIntValue : 0x200, scale.intValue);
    if (status) log("-[QTMovie addImage:]: error %d", status);
}
- (id)b32InitToWrite:(std::string)path error:(NSError **)error {
    if (!(self = [super init])) return nil;
    const GuestAddr movie = b32::appkit::newWritableMovie(objc::Bridge::shared()->runtime().heap(), path);
    if (movie) {
        quickTimeMovie_ = movie, wraps_ = YES, written_ = YES;
        return self;
    }
    if (error) *error = [NSError errorWithDomain:NSOSStatusErrorDomain code:-36 userInfo:nil];
    [self release];
    return nil;
}
// QTKit's media types are AVFoundation's four-letter codes ("vide", "soun"). A movie that is sound only has one sound
// track. The Fall Trilogy counts the sound tracks of its videos and chooses among them by language when there are two
// or more.
- (NSArray *)tracksOfMediaType:(NSString *)type {
    NSMutableArray *tracks = [NSMutableArray array];
    if (video_) {
        for (AVPlayerItemTrack *t in video_.currentItem.tracks)
            if (!type || [t.assetTrack.mediaType isEqualToString:type])
                [tracks addObject:[[[B32Compat_QTTrack alloc] initWithTrack:t] autorelease]];
    } else if (player_ && (!type || [type isEqualToString:AVMediaTypeAudio])) {
        [tracks addObject:[[[B32Compat_QTTrack alloc] initWithTrack:nil] autorelease]];
    }
    return tracks;
}
- (NSArray *)tracks { return [self tracksOfMediaType:nil]; }
@end

// BOOL QTGetTimeInterval(QTTime, NSTimeInterval *) (QTTime.h): the time in seconds.
B32_THUNK(_QTGetTimeInterval) {
    int64_t value = int64_t(c.args.u64());
    int32_t scale = c.args.i32();
    uint32_t flags = c.args.u32();
    GuestAddr out = c.args.ptr();
    bool known = scale && !(flags & 1);
    if (out) c.mem.write<double>(out, known ? double(value) / scale : 0);
    c.ret(known ? 1 : 0);
}
// BOOL QTGetTimeRecord(QTTime, TimeRecord *), QTTime QTMakeTimeWithTimeRecord(TimeRecord): the same time as { wide value (high, low), long scale, TimeBase }.
B32_THUNK(_QTGetTimeRecord) {
    const uint64_t value = c.args.u64();
    const int32_t scale = c.args.i32();
    c.args.u32();
    const GuestAddr out = c.args.ptr();
    if (!out) return c.ret(0);
    const uint32_t high = uint32_t(value >> 32), low = uint32_t(value);
#if defined(B32_GUEST_BIG_ENDIAN)
    c.mem.write<uint32_t>(out, high), c.mem.write<uint32_t>(out + 4, low);
#else
    c.mem.write<uint32_t>(out, low), c.mem.write<uint32_t>(out + 4, high);
#endif
    c.mem.write<int32_t>(out + 8, scale);
    c.mem.write<uint32_t>(out + 12, 0);
    c.ret(1);
}
// QTTime QTMakeTime(long long timeValue, long timeScale)
B32_THUNK(_QTMakeTime) {
    StructResult out(c, 16);
    uint64_t value = c.args.u64();
    uint32_t scale = c.args.u32();
    c.mem.write<uint64_t>(out, value);
    c.mem.write<uint32_t>(out + 8, scale);
    c.mem.write<uint32_t>(out + 12, 0);
}
// QTTime QTTimeDecrement(QTTime, QTTime), QTTimeIncrement: in the first's scale. QTTimeRange QTMakeTimeRange(QTTime, QTTime): the two,
// one after the other. NSString *QTStringForOSType(OSType), OSType QTOSTypeForString(NSString *) (Poser).
namespace {
void addTimes(Call &c, int sign) {
    StructResult out(c, 16);
    int64_t value[2];
    int32_t scale[2];
    uint32_t flags[2];
    for (int i = 0; i < 2; i++) value[i] = int64_t(c.args.u64()), scale[i] = c.args.i32(), flags[i] = c.args.u32();
    const int64_t second = scale[1] ? llround(double(value[1]) * scale[0] / scale[1]) : 0;
    c.mem.write<uint64_t>(out, uint64_t(value[0] + sign * second));
    c.mem.write<int32_t>(out + 8, scale[0]);
    c.mem.write<uint32_t>(out + 12, flags[0]);
}
}  // namespace
B32_THUNK(_QTTimeDecrement) { addTimes(c, -1); }
B32_THUNK(_QTTimeIncrement) { addTimes(c, 1); }
// QTTimeRange QTIntersectionTimeRange(QTTimeRange, QTTimeRange): what both have, in the first one's scale.
B32_THUNK(_QTIntersectionTimeRange) {
    StructResult out(c, 32);
    double seconds[4];
    int32_t scale = 600;
    for (int i = 0; i < 4; i++) {
        const int64_t value = int64_t(c.args.u64());
        const int32_t each = c.args.i32();
        c.args.u32();
        if (!i && each) scale = each;
        seconds[i] = each ? double(value) / each : 0;
    }
    const double from = std::max(seconds[0], seconds[2]), to = std::max(from, std::min(seconds[0] + seconds[1], seconds[2] + seconds[3]));
    for (uint32_t i = 0; i < 2; i++) {
        c.mem.write<uint64_t>(out + i * 16, uint64_t(std::llround((i ? to - from : from) * scale)));
        c.mem.write<int32_t>(out + i * 16 + 8, scale);
        c.mem.write<uint32_t>(out + i * 16 + 12, 0);
    }
}
B32_THUNK(_QTMakeTimeRange) {
    StructResult out(c, 32);
    for (uint32_t i = 0; i < 32; i += 4) c.mem.write<uint32_t>(out + i, c.args.u32());
}
B32_THUNK(_QTStringForOSType) {
    const uint32_t type = c.args.u32();
    const char text[5] = {char(type >> 24), char(type >> 16), char(type >> 8), char(type), 0};
    c.ret(c.rt.bridge().toGuest([[[NSString alloc] initWithBytes:text length:4 encoding:NSMacOSRomanStringEncoding] autorelease]));
}
B32_THUNK(_QTOSTypeForString) {
    NSString *text = c.rt.bridge().toHost(c.args.ptr());
    NSData *bytes = [text isKindOfClass:NSString.class] ? [text dataUsingEncoding:NSMacOSRomanStringEncoding] : nil;
    const auto *b = static_cast<const uint8_t *>(bytes.bytes);
    c.ret(bytes.length >= 4 ? uint32_t(b[0]) << 24 | uint32_t(b[1]) << 16 | uint32_t(b[2]) << 8 | b[3] : 0);
}
B32_DATA(_QTZeroTime, 16) {
    for (uint32_t i = 0; i < 16; i += 4) rt.mem().write<uint32_t>(addr + i, i == 8 ? 600 : 0);
}
// NSComparisonResult QTTimeCompare(QTTime, QTTime): both by value, 16 bytes each; compared as seconds, an
// indefinite time (flags bit 0) after every other.
B32_THUNK(_QTTimeCompare) {
    double seconds[2];
    bool indefinite[2];
    for (int i = 0; i < 2; i++) {
        int64_t value = int64_t(c.args.u64());
        int32_t scale = c.args.i32();
        uint32_t flags = c.args.u32();
        indefinite[i] = flags & 1;
        seconds[i] = scale ? double(value) / scale : 0;
    }
    int result = indefinite[0] != indefinite[1] ? (indefinite[0] ? 1 : -1)
                 : seconds[0] < seconds[1]      ? -1
                 : seconds[0] > seconds[1]      ? 1
                                                : 0;
    c.ret(uint32_t(result));
}


// CVPixelBuffer's calls for the Mac shell (the iOS shell has its own in core/gl/gles.mm): a guest pixel buffer is the
// host's, and its pixels are in guest memory when QTVisualContextCopyImageForTime made it (Armado).
namespace {
CVPixelBufferRef guestPixelBuffer(Call &c) { return (CVPixelBufferRef)c.rt.bridge().toHost(c.args.ptr()); }
// A buffer the host made (a decoded frame of an AVAssetReader) has its pixels outside guest memory. While it is locked,
// the guest has a copy of them, which goes back at the unlock unless the lock was for reading only.
std::mutex pixelCopiesLock;
std::unordered_map<CVPixelBufferRef, GuestAddr> pixelCopies;
}  // namespace
B32_THUNK(_CVPixelBufferGetBaseAddress) {
    CVPixelBufferRef buffer = guestPixelBuffer(c);
    auto *base = static_cast<uint8_t *>(buffer ? CVPixelBufferGetBaseAddress(buffer) : nullptr);
    if (!base) return c.ret(0);
    const uint8_t *guest = c.mem.ptr<uint8_t>(0);
    if (base >= guest && base < guest + (uint64_t(1) << 32)) return c.ret(c.mem.guestAddrOf(base));
    std::lock_guard<std::mutex> guard(pixelCopiesLock);
    GuestAddr &copy = pixelCopies[buffer];
    if (!copy) {
        size_t size = CVPixelBufferGetBytesPerRow(buffer) * CVPixelBufferGetHeight(buffer);
        copy = c.heap.alloc(uint32_t(size));
        if (copy) std::memcpy(c.mem.ptr<void>(copy), base, size);
    }
    c.ret(copy);
}
B32_THUNK(_CVPixelBufferGetBytesPerRow) { c.ret(uint32_t(CVPixelBufferGetBytesPerRow(guestPixelBuffer(c)))); }
B32_THUNK(_CVPixelBufferGetWidth) { c.ret(uint32_t(CVPixelBufferGetWidth(guestPixelBuffer(c)))); }
B32_THUNK(_CVPixelBufferGetHeight) { c.ret(uint32_t(CVPixelBufferGetHeight(guestPixelBuffer(c)))); }
B32_THUNK(_CVPixelBufferGetPixelFormatType) { c.ret(CVPixelBufferGetPixelFormatType(guestPixelBuffer(c))); }
B32_THUNK(_CVPixelBufferLockBaseAddress) {
    CVPixelBufferRef buffer = guestPixelBuffer(c);
    c.ret(uint32_t(CVPixelBufferLockBaseAddress(buffer, c.args.u32())));
}
B32_THUNK(_CVPixelBufferUnlockBaseAddress) {
    CVPixelBufferRef buffer = guestPixelBuffer(c);
    uint32_t flags = c.args.u32();
    {
        std::lock_guard<std::mutex> guard(pixelCopiesLock);
        if (auto it = pixelCopies.find(buffer); it != pixelCopies.end()) {
            void *base = CVPixelBufferGetBaseAddress(buffer);
            if (base && it->second && !(flags & kCVPixelBufferLock_ReadOnly))
                std::memcpy(base, c.mem.ptr<void>(it->second), CVPixelBufferGetBytesPerRow(buffer) * CVPixelBufferGetHeight(buffer));
            if (it->second) c.heap.free(it->second);
            pixelCopies.erase(it);
        }
    }
    c.ret(uint32_t(CVPixelBufferUnlockBaseAddress(buffer, flags)));
}
B32_THUNK(_CVPixelBufferRelease) {
    if (CVPixelBufferRef buffer = guestPixelBuffer(c)) CFRelease(buffer);
}
B32_THUNK(_CVPixelBufferRetain) {
    GuestAddr guest = c.args.ptr();
    if (auto buffer = (CVPixelBufferRef)c.rt.bridge().toHost(guest)) CFRetain(buffer);
    c.ret(guest);
}

// CVBuffer's calls and the pools of pixel buffers (CVBuffer.h, CVPixelBufferPool.h): the host's. A pool's buffer has its pixels outside guest memory, and the guest has the copy
// that CVPixelBufferGetBaseAddress makes while it is locked. ScopeBox's test patterns come from a pool.
B32_THUNK(_CVBufferRelease) {
    if (CVPixelBufferRef buffer = guestPixelBuffer(c)) CFRelease(buffer);
}
B32_THUNK(_CVBufferRetain) {
    const GuestAddr guest = c.args.ptr();
    if (auto buffer = (CVBufferRef)c.rt.bridge().toHost(guest)) CFRetain(buffer);
    c.ret(guest);
}
B32_THUNK(_CVPixelBufferGetDataSize) {
    CVPixelBufferRef buffer = guestPixelBuffer(c);
    c.ret(buffer ? uint32_t(CVPixelBufferGetDataSize(buffer)) : 0);
}
B32_THUNK(_CVPixelBufferPoolCreate) {
    c.args.ptr();
    auto pool = (CFDictionaryRef)c.rt.bridge().toHost(c.args.ptr());
    auto buffers = (CFDictionaryRef)c.rt.bridge().toHost(c.args.ptr());
    const GuestAddr out = c.args.ptr();
    CVPixelBufferPoolRef made = nullptr;
    const CVReturn result = CVPixelBufferPoolCreate(nullptr, pool, buffers, &made);
    if (out) c.mem.write<uint32_t>(out, made ? c.rt.bridge().toGuest((id)made) : 0);
    c.ret(uint32_t(result));
}
B32_THUNK(_CVPixelBufferPoolCreatePixelBuffer) {
    c.args.ptr();
    auto pool = (CVPixelBufferPoolRef)c.rt.bridge().toHost(c.args.ptr());
    const GuestAddr out = c.args.ptr();
    CVPixelBufferRef made = nullptr;
    const CVReturn result = pool ? CVPixelBufferPoolCreatePixelBuffer(nullptr, pool, &made) : kCVReturnInvalidArgument;
    if (out) c.mem.write<uint32_t>(out, made ? c.rt.bridge().toGuest((id)made) : 0);
    c.ret(uint32_t(result));
}
// CVReturn CVPixelBufferCreate(CFAllocatorRef, size_t width, size_t height, OSType format, CFDictionaryRef attributes, CVPixelBufferRef *out),
// void CVBufferSetAttachment(CVBufferRef, CFStringRef key, CFTypeRef value, CVAttachmentMode) (RealPlayer Converter's frames).
B32_THUNK(_CVPixelBufferCreate) {
    c.args.ptr();
    const uint32_t width = c.args.u32(), height = c.args.u32(), format = c.args.u32();
    auto attributes = (CFDictionaryRef)c.rt.bridge().toHost(c.args.ptr());
    const GuestAddr out = c.args.ptr();
    CVPixelBufferRef made = nullptr;
    const CVReturn result = CVPixelBufferCreate(nullptr, width, height, format, attributes, &made);
    if (out) c.mem.write<uint32_t>(out, made ? c.rt.bridge().toGuest((id)made) : 0);
    c.ret(uint32_t(result));
}
B32_THUNK(_CVBufferSetAttachment) {
    CVPixelBufferRef buffer = guestPixelBuffer(c);
    auto key = (CFStringRef)c.rt.bridge().toHost(c.args.ptr());
    auto value = (CFTypeRef)c.rt.bridge().toHost(c.args.ptr());
    const uint32_t mode = c.args.u32();
    if (buffer && key && value) CVBufferSetAttachment(buffer, key, value, CVAttachmentMode(mode));
}
B32_THUNK(_CVPixelBufferPoolGetPixelBufferAttributes) {
    auto pool = (CVPixelBufferPoolRef)c.rt.bridge().toHost(c.args.ptr());
    CFDictionaryRef attributes = pool ? CVPixelBufferPoolGetPixelBufferAttributes(pool) : nullptr;
    c.ret(attributes ? c.rt.bridge().toGuest((id)attributes) : 0);
}
B32_THUNK(_CVPixelBufferPoolRelease) {
    if (id pool = c.rt.bridge().toHost(c.args.ptr())) CFRelease((CFTypeRef)pool);
}

// QuickTime's video effects: there are none here. A
// program that finds none draws a transition itself (Runtime Revolution's wipe between pages: Killing Time).
// OSErr MakeImageDescriptionForEffect(OSType, ImageDescriptionHandle *): noCodecErr.
B32_THUNK(_MakeImageDescriptionForEffect) {
    c.args.u32();
    if (GuestAddr out = c.args.ptr()) c.mem.write<uint32_t>(out, 0);
    c.ret(uint32_t(-8961));
}

// --- a movie's sound read out -------------------------------------------------------------------------------------------
// OSStatus MovieAudioExtractionBegin(Movie, UInt32 flags, MovieAudioExtractionRef *) and its calls: the sound of the movie's file through
// ExtAudioFile, which converts it to the format the program sets. Its properties (Movies.h) are of the movie, 'xmov' (the time, 'time', a
// TimeRecord, and 'disc' and 'qual'), and of the sound, 'xaud' ('asbd', 'clay' and what is left, 'dura'). Soundboard plays and draws its
// sounds from it.
namespace {
struct Extraction {
    ExtAudioFileRef file = nullptr;
    AudioStreamBasicDescription format{};  // what the program is given
    double fileRate = 0;
    std::vector<uint8_t> layout;           // the guest's AudioChannelLayout, as it is set or as made
};
std::mutex extractionsLock;
std::unordered_map<GuestAddr, Extraction *> extractions;
constexpr uint32_t kNoSuchProperty = uint32_t(-2195);  // kQTPropertyNotSupportedErr
constexpr uint32_t kLayoutSize = 32;                    // an AudioChannelLayout with room for one description

Extraction *extractionOf(GuestAddr session) {
    std::lock_guard guard(extractionsLock);
    auto it = extractions.find(session);
    return it == extractions.end() ? nullptr : it->second;
}
void writeFormat(Call &c, GuestAddr out, const AudioStreamBasicDescription &d) {
    c.mem.write<double>(out, d.mSampleRate);
    const uint32_t words[8] = {d.mFormatID, d.mFormatFlags, d.mBytesPerPacket, d.mFramesPerPacket, d.mBytesPerFrame, d.mChannelsPerFrame, d.mBitsPerChannel, 0};
    c.mem.writeArray<uint32_t>(out + 8, words, 8);
}
AudioStreamBasicDescription readFormat(Call &c, GuestAddr in) {
    AudioStreamBasicDescription d{};
    d.mSampleRate = c.mem.read<double>(in);
    d.mFormatID = c.mem.read<uint32_t>(in + 8), d.mFormatFlags = c.mem.read<uint32_t>(in + 12), d.mBytesPerPacket = c.mem.read<uint32_t>(in + 16);
    d.mFramesPerPacket = c.mem.read<uint32_t>(in + 20), d.mBytesPerFrame = c.mem.read<uint32_t>(in + 24);
    d.mChannelsPerFrame = c.mem.read<uint32_t>(in + 28), d.mBitsPerChannel = c.mem.read<uint32_t>(in + 32);
    return d;
}
void makeLayout(Call &c, Extraction *e) {
    const uint32_t channels = e->format.mChannelsPerFrame;
    const uint32_t tag = channels == 1 ? kAudioChannelLayoutTag_Mono : channels == 2 ? kAudioChannelLayoutTag_Stereo : kAudioChannelLayoutTag_DiscreteInOrder | channels;
    e->layout.assign(kLayoutSize, 0);
    const uint32_t word = GuestMemory::inGuestOrder(tag);
    std::memcpy(e->layout.data(), &word, 4);
}
// The place in the file, in frames at the program's rate, which ExtAudioFile counts at the file's.
double placeOf(Extraction *e) {
    SInt64 at = 0;
    ExtAudioFileTell(e->file, &at);
    return e->fileRate > 0 ? double(at) / e->fileRate : 0;
}
double lengthOf(Extraction *e) {
    SInt64 frames = 0;
    UInt32 size = sizeof frames;
    ExtAudioFileGetProperty(e->file, kExtAudioFileProperty_FileLengthFrames, &size, &frames);
    return e->fileRate > 0 ? double(frames) / e->fileRate : 0;
}
uint32_t propertySize(Extraction *e, uint32_t cls, uint32_t id) {
    if (cls == 'xaud') return id == 'asbd' ? 40 : id == 'clay' ? uint32_t(e->layout.size()) : id == 'dura' ? 16 : 0;
    return cls == 'xmov' ? id == 'time' ? 16 : id == 'disc' ? 1 : id == 'qual' ? 4 : 0 : 0;
}
}  // namespace
B32_THUNK(_MovieAudioExtractionBegin) {
    const GuestAddr movie = c.args.ptr();
    c.args.u32();
    const GuestAddr out = c.args.ptr();
    if (out) c.mem.write<uint32_t>(out, 0);
    NSURL *url = playerOf(movie).url;
    if (!url)
        if (AVAsset *asset = videoPlayerOf(movie).currentItem.asset; [asset isKindOfClass:AVURLAsset.class]) url = static_cast<AVURLAsset *>(asset).URL;
    if (!url)
        if (MoviePicture *picture = pictureOf(movie)) url = picture->asset.URL;
    auto *e = new Extraction;
    if (!out || !url || ExtAudioFileOpenURL((__bridge CFURLRef)url, &e->file) != noErr) {
        delete e;
        return c.ret(uint32_t(-2008));  // invalidMedia
    }
    AudioStreamBasicDescription file{};
    UInt32 size = sizeof file;
    ExtAudioFileGetProperty(e->file, kExtAudioFileProperty_FileDataFormat, &size, &file);
    e->fileRate = file.mSampleRate;
    const uint32_t channels = std::max<uint32_t>(file.mChannelsPerFrame, 1);
    e->format = {file.mSampleRate, kAudioFormatLinearPCM, kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, 4 * channels, 1, 4 * channels, channels, 32, 0};
#if defined(B32_GUEST_BIG_ENDIAN)
    e->format.mFormatFlags |= kAudioFormatFlagIsBigEndian;
#endif
    ExtAudioFileSetProperty(e->file, kExtAudioFileProperty_ClientDataFormat, sizeof e->format, &e->format);
    makeLayout(c, e);
    const GuestAddr session = c.heap.calloc(1, 16);
    {
        std::lock_guard guard(extractionsLock);
        extractions[session] = e;
    }
    c.mem.write<uint32_t>(out, session);
    c.ret(0);
}
B32_THUNK(_MovieAudioExtractionEnd) {
    const GuestAddr session = c.args.ptr();
    Extraction *e = extractionOf(session);
    if (!e) return c.ret(uint32_t(-50));
    {
        std::lock_guard guard(extractionsLock);
        extractions.erase(session);
    }
    ExtAudioFileDispose(e->file);
    delete e;
    c.heap.free(session);
    c.ret(0);
}
// (session, class, id, type *, ByteCount *size, UInt32 *flags)
B32_THUNK(_MovieAudioExtractionGetPropertyInfo) {
    Extraction *e = extractionOf(c.args.ptr());
    const uint32_t cls = c.args.u32(), id = c.args.u32();
    const GuestAddr type = c.args.ptr(), sizeOut = c.args.ptr(), flags = c.args.ptr();
    const uint32_t size = e ? propertySize(e, cls, id) : 0;
    if (!size) return c.ret(kNoSuchProperty);
    if (type) c.mem.write<uint32_t>(type, id);
    if (sizeOut) c.mem.write<uint32_t>(sizeOut, size);
    if (flags) c.mem.write<uint32_t>(flags, id == 'dura' ? 1 : 3);  // kComponentPropertyFlagCanGetNow, kComponentPropertyFlagCanSetNow
    c.ret(0);
}
// (session, class, id, ByteCount size, void *value, ByteCount *used)
B32_THUNK(_MovieAudioExtractionGetProperty) {
    Extraction *e = extractionOf(c.args.ptr());
    const uint32_t cls = c.args.u32(), id = c.args.u32(), room = c.args.u32();
    const GuestAddr out = c.args.ptr(), used = c.args.ptr();
    const uint32_t size = e ? propertySize(e, cls, id) : 0;
    if (!size) return c.ret(kNoSuchProperty);
    if (!out || (room < size && id != 'clay')) return c.ret(uint32_t(-50));
    if (id == 'asbd') writeFormat(c, out, e->format);
    else if (id == 'clay') c.mem.copyIn(out, e->layout.data(), std::min<size_t>(room, e->layout.size()));
    else if (id == 'disc') c.mem.write<uint8_t>(out, 0);
    else if (id == 'qual') c.mem.write<uint32_t>(out, 0x7F);  // kRenderQuality_Max
    else {
        const double seconds = id == 'dura' ? std::max(0.0, lengthOf(e) - placeOf(e)) : placeOf(e);
        const uint32_t scale = e->format.mSampleRate > 0 ? uint32_t(e->format.mSampleRate) : 600;
        c.mem.write<int64_t>(out, int64_t(std::llround(seconds * scale)));
        c.mem.write<uint32_t>(out + 8, scale);
        c.mem.write<uint32_t>(out + 12, 0);
    }
    if (used) c.mem.write<uint32_t>(used, std::min(size, room));
    c.ret(0);
}
// (session, class, id, ByteCount size, const void *value)
B32_THUNK(_MovieAudioExtractionSetProperty) {
    Extraction *e = extractionOf(c.args.ptr());
    const uint32_t cls = c.args.u32(), id = c.args.u32(), size = c.args.u32();
    const GuestAddr in = c.args.ptr();
    if (!e || !in || !propertySize(e, cls, id) || id == 'dura') return c.ret(kNoSuchProperty);
    if (id == 'asbd' && size >= 40) {
        const AudioStreamBasicDescription d = readFormat(c, in);
        const OSStatus status = ExtAudioFileSetProperty(e->file, kExtAudioFileProperty_ClientDataFormat, sizeof d, &d);
        if (status != noErr) return c.ret(uint32_t(status));
        const bool channels = d.mChannelsPerFrame != e->format.mChannelsPerFrame;
        e->format = d;
        if (channels) makeLayout(c, e);
    } else if (id == 'clay' && size >= 12) {
        e->layout.assign(c.mem.ptr<uint8_t>(in), c.mem.ptr<uint8_t>(in) + size);
    } else if (id == 'time' && size >= 12) {
        const double value = double(c.mem.read<int64_t>(in));
        const uint32_t scale = c.mem.read<uint32_t>(in + 8);
        if (scale) ExtAudioFileSeek(e->file, SInt64(std::llround(value / scale * e->fileRate)));
    }
    c.ret(0);
}
// (session, UInt32 *frames, AudioBufferList *, UInt32 *flags)
B32_THUNK(_MovieAudioExtractionFillBuffer) {
    Extraction *e = extractionOf(c.args.ptr());
    const GuestAddr framesAt = c.args.ptr(), list = c.args.ptr(), flags = c.args.ptr();
    if (!e || !framesAt || !list) return c.ret(uint32_t(-50));
    const uint32_t count = std::min(c.mem.read<uint32_t>(list), 64u), wanted = c.mem.read<uint32_t>(framesAt);
    std::vector<uint8_t> storage(offsetof(AudioBufferList, mBuffers) + sizeof(AudioBuffer) * std::max(count, 1u));
    auto *host = reinterpret_cast<AudioBufferList *>(storage.data());
    host->mNumberBuffers = count;
    for (uint32_t i = 0; i < count; i++) {
        const GuestAddr b = list + 4 + i * 12, samples = c.mem.read<uint32_t>(b + 8);
        host->mBuffers[i] = {c.mem.read<uint32_t>(b), c.mem.read<uint32_t>(b + 4), samples ? c.mem.ptr<void>(samples) : nullptr};
    }
    UInt32 frames = wanted;
    const OSStatus status = ExtAudioFileRead(e->file, &frames, host);
    if (status != noErr) frames = 0;
    c.mem.write<uint32_t>(framesAt, frames);
    for (uint32_t i = 0; i < count; i++) c.mem.write<uint32_t>(list + 4 + i * 12 + 4, status == noErr ? host->mBuffers[i].mDataByteSize : 0);
    if (flags) c.mem.write<uint32_t>(flags, frames < wanted ? 1 : 0);  // kQTMovieAudioExtractionComplete
    c.ret(uint32_t(status));
}
// OSErr QTGetTrackPropertyInfo, QTGetTrackProperty, QTSetTrackProperty(Track, class, id, ...): of a track's properties, and a movie's, only
// whether it has aperture mode dimensions ('visu' 'hamd', a Boolean), and a track's dimensions for the clean, production and encoded pixels
// modes ('cadi', 'prdi' and 'endi', a FixedPoint), have an answer (movieedit.mm).
B32_THUNK(_QTGetTrackPropertyInfo) { c.ret(kNoSuchProperty); }
namespace {
void hasApertureModes(Call &c, GuestAddr movie) {
    const uint32_t kind = c.args.u32(), id = c.args.u32(), room = c.args.u32();
    const GuestAddr out = c.args.ptr(), used = c.args.ptr();
    if (kind != 'visu' || id != 'hamd' || !out || room < 1) return c.ret(kNoSuchProperty);
    c.mem.write<uint8_t>(out, movie && b32::appkit::movieHasApertureModes(movie));
    if (used) c.mem.write<uint32_t>(used, 1);
    c.ret(0);
}
}  // namespace
B32_THUNK(_QTGetTrackProperty) {
    const GuestAddr track = c.args.ptr();
    const uint32_t id = c.cpu.arg(2), type = id == 'cadi' ? 'clef' : id == 'prdi' ? 'prof' : id == 'endi' ? 'enof' : 0;
    if (type && c.cpu.arg(1) == 'visu' && c.cpu.arg(3) >= 8 && c.cpu.arg(4) && track > 8) {
        uint32_t size[2];
        if (!b32::appkit::movieApertureSize(b32::appkit::movieOfTrack(track), type, size)) return c.ret(kNoSuchProperty);
        c.mem.write<uint32_t>(c.cpu.arg(4), size[0]), c.mem.write<uint32_t>(c.cpu.arg(4) + 4, size[1]);
        if (c.cpu.arg(5)) c.mem.write<uint32_t>(c.cpu.arg(5), 8);
        return c.ret(0);
    }
    hasApertureModes(c, track > 8 ? b32::appkit::movieOfTrack(track) : 0);
}
B32_THUNK(_QTGetMovieProperty) { hasApertureModes(c, c.args.ptr()); }
// OSErr QTSetMovieProperty(Movie, class, id, ByteCount, const void *): the aperture mode ('visu' 'apmd', an OSType) is accepted and changes
// nothing, as a movie draws its whole picture here (JES Extensifier sets it for its preview). A movie has no other to set.
B32_THUNK(_QTSetMovieProperty) {
    c.args.ptr();
    const uint32_t kind = c.args.u32(), id = c.args.u32();
    c.ret(kind == 'visu' && id == 'apmd' ? 0 : kNoSuchProperty);
}
B32_THUNK(_QTSetTrackProperty) { c.ret(kNoSuchProperty); }
// QTSoundDescriptionGetProperty(SoundDescriptionHandle, ...) and its Info: no track has a sound description here (GetMediaSampleDescription).
B32_THUNK(_QTSoundDescriptionGetProperty) { c.ret(kNoSuchProperty); }
B32_THUNK(_QTSoundDescriptionGetPropertyInfo) { c.ret(kNoSuchProperty); }

// --- QuickTime's metadata, and what RoadMovie asks of a movie --------------------------------------------------------
// OSStatus QTCopyMovieMetaData(Movie, QTMetaDataRef *), QTCopyTrackMetaData: a store with no items in it, so QTMetaDataGetNextItem ends at once and an item added
// or set is not kept.
namespace {
void emptyMetaData(Call &c) {
    c.args.ptr();
    if (GuestAddr out = c.args.ptr()) c.mem.write<uint32_t>(out, c.heap.calloc(1, 16));
    c.ret(0);
}
constexpr int32_t kNoMoreItems = -2177;  // kQTMetaDataNoMoreItemsErr
constexpr int32_t kNotSupported = -2195;  // kQTPropertyNotSupportedErr
}  // namespace
B32_THUNK(_QTCopyMovieMetaData) { emptyMetaData(c); }
B32_THUNK(_QTCopyTrackMetaData) { emptyMetaData(c); }
B32_THUNK(_QTMetaDataRetain) { c.ret(c.args.ptr()); }
B32_THUNK(_QTMetaDataRelease) {}  // 16 bytes, left: a store may have been retained
B32_THUNK(_QTMetaDataGetNextItem) { c.ret(uint32_t(kNoMoreItems)); }
B32_THUNK(_QTMetaDataGetItemCountWithKey) {
    for (int i = 0; i < 5; i++) c.args.u32();
    if (GuestAddr out = c.args.ptr()) c.mem.write<uint32_t>(out, 0);
    c.ret(0);
}
B32_THUNK(_QTMetaDataGetItemValue) { c.ret(uint32_t(kNotSupported)); }
B32_THUNK(_QTMetaDataGetItemProperty) { c.ret(uint32_t(kNotSupported)); }
B32_THUNK(_QTMetaDataGetItemPropertyInfo) { c.ret(uint32_t(kNotSupported)); }
B32_THUNK(_QTMetaDataAddItem) { c.ret(0); }
B32_THUNK(_QTMetaDataSetItem) { c.ret(0); }
B32_THUNK(_QTMetaDataRemoveItem) { c.ret(0); }
B32_THUNK(_QTMetaDataRemoveItemsWithKey) { c.ret(0); }
// ComponentResult MediaHasCharacteristic(MediaHandler, OSType, Boolean *): no handlers here, so nothing is claimed. MediaGetPublicInfo the same.
B32_THUNK(_MediaHasCharacteristic) {
    c.args.ptr(), c.args.u32();
    if (GuestAddr out = c.args.ptr()) c.mem.write<uint8_t>(out, 0);
    c.ret(0);
}
B32_THUNK(_MediaGetPublicInfo) { c.ret(uint32_t(kNotSupported)); }
B32_THUNK(_MediaSetGraphicsMode) { c.ret(0); }
B32_THUNK(_GetMovieAudioBalance) {
    c.args.ptr();
    if (GuestAddr out = c.args.ptr()) c.mem.write<float>(out, 0);
    c.ret(0);
}
B32_THUNK(_SetMovieAudioBalance) { c.ret(0); }
B32_THUNK(_SetMediaLanguage) {}
B32_THUNK(_SetMediaDataRefAttributes) { c.ret(0); }
// OSErr GetMaxLoadedTimeInMovie(Movie, TimeValue *): all of it. OSErr QTMovieNeedsTimeTable(Movie, Boolean *): a movie in a file does not.
B32_THUNK(_GetMaxLoadedTimeInMovie) {
    const GuestAddr movie = c.args.ptr();
    if (GuestAddr out = c.args.ptr()) c.mem.write<int32_t>(out, b32::appkit::isWrittenMovie(movie) ? b32::appkit::writtenDuration(movie) : durationOf(movie));
    c.ret(0);
}
B32_THUNK(_QTMovieNeedsTimeTable) {
    c.args.ptr();
    if (GuestAddr out = c.args.ptr()) c.mem.write<uint8_t>(out, 0);
    c.ret(0);
}
// void GetTrackNextInterestingTime(Track, short flags, TimeValue, Fixed rate, TimeValue *, TimeValue *): the movie's, whose frames are the track's.
B32_THUNK(_GetTrackNextInterestingTime) {
    const GuestAddr track = c.args.ptr();
    const uint32_t flags = c.args.u32(), time = c.args.u32(), rate = c.args.u32();
    const GuestAddr timeOut = c.args.ptr(), durationOut = c.args.ptr();
    if (track > 8) c.cpu.call(c.rt.thunks().stubFor("_GetMovieNextInterestingTime"), {b32::appkit::movieOfTrack(track), flags, 0, 0, time, rate, timeOut, durationOut});
}
// long GetMediaSampleCount(Media): a picture's frames, by its length and rate.
B32_THUNK(_GetMediaSampleCount) {
    const GuestAddr media = c.args.ptr();
    AVAsset *asset = nil;
    if (MoviePicture *p = media > 8 ? pictureOf(b32::appkit::movieOfTrack(media)) : nullptr) asset = p->asset;
    else if (AVPlayer *video = media > 8 ? videoPlayerOf(b32::appkit::movieOfTrack(media)) : nil) asset = video.currentItem.asset;
    AVAssetTrack *track = [asset tracksWithMediaType:AVMediaTypeVideo].firstObject;
    c.ret(track ? uint32_t(std::lround(CMTimeGetSeconds(track.timeRange.duration) * track.nominalFrameRate)) : 0);
}
// void TranslateMatrix(MatrixRecord *, Fixed deltaH, Fixed deltaV)
B32_THUNK(_TranslateMatrix) {
    const GuestAddr matrix = c.args.ptr();
    const int32_t h = c.args.i32(), v = c.args.i32();
    if (!matrix) return;
    c.mem.write<int32_t>(matrix + 24, c.mem.read<int32_t>(matrix + 24) + h);
    c.mem.write<int32_t>(matrix + 28, c.mem.read<int32_t>(matrix + 28) + v);
}
// QTTime QTMakeTimeScaled(QTTime, long timeScale); QTTime QTTimeFromString(NSString *): "days:hours:minutes:seconds.frames/scale", the form of
// QTStringFromTime.
B32_THUNK(_QTMakeTimeScaled) {
    StructResult out(c, 16);
    const int64_t value = int64_t(c.args.u64());
    const int32_t scale = c.args.i32();
    const uint32_t flags = c.args.u32();
    const int32_t to = c.args.i32();
    c.mem.write<int64_t>(out, scale > 0 && to > 0 ? llround(double(value) * to / scale) : value);
    c.mem.write<int32_t>(out + 8, to);
    c.mem.write<uint32_t>(out + 12, flags);
}
// NSString *QTStringFromTime(QTTime): "days:hours:minutes:seconds.frames/scale", with a - before a negative one. Transcriva drops the first two characters
// (a day of one digit and its colon), splits the rest at . and / and shows the first part.
B32_THUNK(_QTStringFromTime) {
    const int64_t value = int64_t(c.args.u64());
    const int32_t scale = c.args.i32();
    c.args.u32();
    const uint64_t size = value < 0 ? uint64_t(0) - uint64_t(value) : uint64_t(value), per = scale > 0 ? uint64_t(scale) : 1, seconds = size / per;
    NSString *text = [NSString stringWithFormat:@"%s%llu:%02llu:%02llu:%02llu.%02llu/%d", value < 0 ? "-" : "", (unsigned long long)(seconds / 86400),
                                                (unsigned long long)(seconds / 3600 % 24), (unsigned long long)(seconds / 60 % 60),
                                                (unsigned long long)(seconds % 60), (unsigned long long)(size % per), scale];
    c.ret(c.rt.bridge().toGuest(text));
}
B32_THUNK(_QTTimeFromString) {
    StructResult out(c, 16);
    NSString *text = c.rt.bridge().toHost(c.args.ptr());
    const char *s = text.UTF8String ?: "";
    const bool negative = *s == '-';
    long long days = 0, hours = 0, minutes = 0, seconds = 0, frames = 0, scale = 0;
    std::sscanf(s + (negative ? 1 : 0), "%lld:%lld:%lld:%lld.%lld/%lld", &days, &hours, &minutes, &seconds, &frames, &scale);
    if (scale <= 0) scale = 600, frames = 0;
    const int64_t value = (((days * 24 + hours) * 60 + minutes) * 60 + seconds) * scale + frames;
    c.mem.write<int64_t>(out, negative ? -value : value);
    c.mem.write<int32_t>(out + 8, int32_t(scale));
    c.mem.write<uint32_t>(out + 12, 0);
}
// void ClearMoviesStickyError(void), OSErr EnterMoviesOnThread(UInt32 flags), OSErr ExitMoviesOnThread(void): a movie belongs to no thread here.
B32_THUNK(_ClearMoviesStickyError) {}
B32_THUNK(_EnterMoviesOnThread) { c.ret(0); }
B32_THUNK(_ExitMoviesOnThread) { c.ret(0); }

// Core Video's attachments and sizes, and its descriptions of pixel formats.
B32_THUNK(_CVBufferGetAttachment) {
    CVBufferRef buffer = (CVBufferRef)c.rt.bridge().toHost(c.args.ptr());
    CFStringRef key = (CFStringRef)c.rt.bridge().toHost(c.args.ptr());
    const GuestAddr modeOut = c.args.ptr();
    CVAttachmentMode mode = kCVAttachmentMode_ShouldNotPropagate;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    CFTypeRef value = buffer && key ? CVBufferGetAttachment(buffer, key, &mode) : nullptr;
#pragma clang diagnostic pop
    if (modeOut) c.mem.write<uint32_t>(modeOut, mode);
    c.ret(value ? c.rt.bridge().toGuest((id)value) : 0);
}
B32_THUNK(_CVBufferRemoveAttachment) {
    CVBufferRef buffer = (CVBufferRef)c.rt.bridge().toHost(c.args.ptr());
    CFStringRef key = (CFStringRef)c.rt.bridge().toHost(c.args.ptr());
    if (buffer && key) CVBufferRemoveAttachment(buffer, key);
}
// CGSize CVImageBufferGetEncodedSize(CVImageBufferRef), and the size to show it at
B32_THUNK(_CVImageBufferGetEncodedSize) {
    StructResult out(c, 8);
    CVPixelBufferRef buffer = guestPixelBuffer(c);
    const CGSize size = buffer ? CVImageBufferGetEncodedSize(buffer) : CGSizeZero;
    c.mem.write<float>(out, float(size.width)), c.mem.write<float>(out + 4, float(size.height));
}
B32_THUNK(_CVImageBufferGetDisplaySize) {
    StructResult out(c, 8);
    CVPixelBufferRef buffer = guestPixelBuffer(c);
    const CGSize size = buffer ? CVImageBufferGetDisplaySize(buffer) : CGSizeZero;
    c.mem.write<float>(out, float(size.width)), c.mem.write<float>(out + 4, float(size.height));
}
B32_THUNK(_CVPixelFormatDescriptionCreateWithPixelFormatType) {
    c.args.ptr();
    CFDictionaryRef description = CVPixelFormatDescriptionCreateWithPixelFormatType(nullptr, c.args.u32());
    c.ret(description ? c.rt.bridge().toGuest((id)description) : 0);
}
// OSStatus ICMSetPixelFormatInfo(OSType, ICMPixelFormatInfoPtr) and ICMGetPixelFormatInfo: what a program says of a pixel format
// it adds. The record's first word is its size.
namespace {
std::unordered_map<uint32_t, std::vector<uint8_t>> pixelFormatInfos;  // under moviesLock
}
B32_THUNK(_ICMSetPixelFormatInfo) {
    const uint32_t format = c.args.u32();
    const GuestAddr info = c.args.ptr();
    if (!info) return c.ret(uint32_t(-50));
    const uint32_t size = std::clamp<uint32_t>(c.mem.read<uint32_t>(info), 4, 256);
    std::lock_guard guard(moviesLock);
    pixelFormatInfos[format] = c.mem.readArray<uint8_t>(info, size);
    c.ret(0);
}
B32_THUNK(_ICMGetPixelFormatInfo) {
    const uint32_t format = c.args.u32();
    const GuestAddr info = c.args.ptr();
    std::lock_guard guard(moviesLock);
    auto it = pixelFormatInfos.find(format);
    if (info && it == pixelFormatInfos.end() &&
        (format == kCVPixelFormatType_422YpCbCr8 || format == kCVPixelFormatType_32BGRA || format == kCVPixelFormatType_32ARGB)) {
        // ICMPixelFormatInfo, 100 bytes (ImageCompression.h): the size, the flags, short bitsPerPixel[14] at 8, Fixed defaultGammaLevel
        // at 36, short horizontalSubsampling[14] at 40 and verticalSubsampling[14] at 68, cmpCount at 96 and cmpSize at 98.
        const bool yuv = format == kCVPixelFormatType_422YpCbCr8;
        c.mem.write<uint32_t>(info + 4, 0);
        for (uint32_t i = 0; i < 14; i++) {
            c.mem.write<int16_t>(info + 8 + i * 2, i ? 0 : yuv ? 16 : 32);
            c.mem.write<int16_t>(info + 40 + i * 2, i ? 0 : yuv ? 2 : 1), c.mem.write<int16_t>(info + 68 + i * 2, i ? 0 : 1);
        }
        c.mem.write<uint32_t>(info + 36, 0), c.mem.write<int16_t>(info + 96, yuv ? 3 : 4), c.mem.write<int16_t>(info + 98, 8);
        return c.ret(0);
    }
    if (!info || it == pixelFormatInfos.end()) return c.ret(uint32_t(info ? -157 : -50));  // cDepthErr: a format not known
    const uint32_t size = c.mem.read<uint32_t>(info);
    c.mem.copyIn(info, it->second.data(), std::min<size_t>(size ? size : it->second.size(), it->second.size()));
    c.ret(0);
}
// OSErr GetComponentPublicResource(Component, OSType, short id, Handle *): a decoder's list of the pixel formats it gives ('cpix'), which a
// program matches with its formats before it makes a pixel buffer context (PixelConduit). No component here has another resource.
B32_THUNK(_GetComponentPublicResource) {
    c.args.u32();
    const uint32_t type = c.args.u32();
    c.args.u32();
    const GuestAddr out = c.args.ptr();
    if (type != 'cpix' || !out) {
        if (out) c.mem.write<uint32_t>(out, 0);
        return c.ret(uint32_t(-192));  // resNotFound
    }
    const uint32_t formats[] = {kCVPixelFormatType_422YpCbCr8, kCVPixelFormatType_32BGRA, kCVPixelFormatType_32ARGB};
    const GuestAddr handle = b32::appkit::newHandleOfSize(c, sizeof formats), data = c.mem.read<uint32_t>(handle);
    for (uint32_t i = 0; i < 3; i++) c.mem.write<uint32_t>(data + i * 4, formats[i]);
    c.mem.write<uint32_t>(out, handle);
    c.ret(0);
}

// What a program reads about a movie's samples and sizes (Metadata Hootenanny's list and information pages). A picture's samples are taken
// as evenly spaced, by the track's frame rate, and the times are in the Movie Toolbox's scale here.
namespace {
double sampleSeconds(GuestAddr media) {
    AVAssetTrack *track = media > 8 ? videoTrackOf(b32::appkit::movieOfTrack(media)) : nil;
    return track && track.nominalFrameRate > 0 ? 1.0 / track.nominalFrameRate : 0;
}
struct SampleAt {
    int64_t number, time, duration;
};
SampleAt sampleAtTime(GuestAddr media, int64_t time) {
    const double each = sampleSeconds(media) * kTimeScale;
    if (each <= 0) return {1, 0, std::max(1, durationOf(media > 8 ? b32::appkit::movieOfTrack(media) : media))};
    const int64_t n = int64_t(std::max<double>(0, double(time) / each + 1e-6));
    return {n + 1, llround(double(n) * each), std::max<int64_t>(1, llround(each))};
}
int64_t dataSizeOf(GuestAddr movie) {
    std::string path = b32::appkit::movieSourcePath(movie);
    struct stat st;
    return !path.empty() && ::stat(path.c_str(), &st) == 0 ? st.st_size : 0;
}
int64_t shareOf(GuestAddr movie, int64_t whole, int32_t duration) {
    const int32_t all = durationOf(movie);
    return all > 0 && duration > 0 && duration < all ? whole * duration / all : whole;
}
}  // namespace
// void MediaTimeToSampleNum(Media, TimeValue, long *number, TimeValue *time, TimeValue *duration), void SampleNumToMediaTime(Media, long number,
// TimeValue *time, TimeValue *duration), and the 64-bit ones of QuickTime 7
B32_THUNK(_MediaTimeToSampleNum) {
    const GuestAddr media = c.args.ptr();
    const SampleAt s = sampleAtTime(media, c.args.i32());
    for (int64_t value : {s.number, s.time, s.duration})
        if (const GuestAddr out = c.args.ptr()) c.mem.write<int32_t>(out, int32_t(value));
}
B32_THUNK(_SampleNumToMediaTime) {
    const GuestAddr media = c.args.ptr();
    const int32_t number = c.args.i32();
    const SampleAt s = sampleAtTime(media, llround((number - 1) * sampleSeconds(media) * kTimeScale));
    for (int64_t value : {s.time, s.duration})
        if (const GuestAddr out = c.args.ptr()) c.mem.write<int32_t>(out, int32_t(value));
}
B32_THUNK(_MediaDecodeTimeToSampleNum) {
    const GuestAddr media = c.args.ptr();
    const SampleAt s = sampleAtTime(media, int64_t(c.args.u64()));
    for (int64_t value : {s.number, s.time, s.duration})
        if (const GuestAddr out = c.args.ptr()) c.mem.write<int64_t>(out, value);
}
B32_THUNK(_MediaDisplayTimeToSampleNum) {
    const GuestAddr media = c.args.ptr();
    const SampleAt s = sampleAtTime(media, int64_t(c.args.u64()));
    for (int64_t value : {s.number, s.time, s.duration})
        if (const GuestAddr out = c.args.ptr()) c.mem.write<int64_t>(out, value);
}
// long GetTrackDataSize(Track, TimeValue start, TimeValue duration), OSErr GetTrackDataSize64(Track, TimeValue, TimeValue, wide *) and
// GetMovieDataSize64(Movie, ...): the file's size for the whole of it
B32_THUNK(_GetTrackDataSize) {
    const GuestAddr track = c.args.ptr();
    c.args.i32();
    const GuestAddr movie = track > 8 ? b32::appkit::movieOfTrack(track) : 0;
    c.ret(uint32_t(shareOf(movie, dataSizeOf(movie), c.args.i32())));
}
namespace {
void dataSize64(Call &c, GuestAddr movie) {
    c.args.i32();
    const int64_t size = shareOf(movie, dataSizeOf(movie), c.args.i32());
    if (const GuestAddr out = c.args.ptr()) c.mem.write<int64_t>(out, size);
    c.ret(0);
}
}  // namespace
B32_THUNK(_GetTrackDataSize64) {
    const GuestAddr track = c.args.ptr();
    dataSize64(c, track > 8 ? b32::appkit::movieOfTrack(track) : 0);
}
B32_THUNK(_GetMovieDataSize64) { dataSize64(c, c.args.ptr()); }
// OSErr GetMediaDataRefCount(Media, short *): one, the movie's file. OSErr GetMediaDataRef(Media, short, Handle *, OSType *, long *attributes)
B32_THUNK(_GetMediaDataRefCount) {
    c.args.ptr();
    if (const GuestAddr out = c.args.ptr()) c.mem.write<int16_t>(out, 1);
    c.ret(0);
}
B32_THUNK(_GetMediaDataRef) {
    c.args.ptr(), c.args.u32();
    if (const GuestAddr out = c.args.ptr()) c.mem.write<uint32_t>(out, 0);
    c.ret(uint32_t(-2050));  // badDataRefIndex: the reference itself is not made
}
// Track GetTrackAlternate(Track): the track alone. void SelectMovieAlternates(Movie), SetMovieLanguage(Movie, long) and SetTrackAlternate(Track,
// Track): there are none to choose from.
B32_THUNK(_GetTrackAlternate) { c.ret(c.args.ptr()); }
B32_THUNK(_SetTrackAlternate) { c.ret(0); }
B32_THUNK(_SelectMovieAlternates) {}
B32_THUNK(_SetMovieLanguage) {}
B32_THUNK(_GetMediaPlayHints) {
    c.args.ptr();
    if (const GuestAddr out = c.args.ptr()) c.mem.write<uint32_t>(out, 0);
}
// long GetNextUserDataType(UserData, OSType): 0, no more. OSErr CopyMovieUserData(Movie, Movie, OSType): none to copy.
B32_THUNK(_GetNextUserDataType) { c.ret(0); }
B32_THUNK(_CopyMovieUserData) { c.ret(0); }
B32_THUNK(_DisposeUserData) { c.ret(0); }
// OSStatus GetTrackAudioGain(Track, Float32 *gain, UInt32 flags): 1, as recorded. The movie's level meters stay at 0.
B32_THUNK(_GetTrackAudioGain) {
    c.args.ptr();
    if (const GuestAddr out = c.args.ptr()) c.mem.write<float>(out, 1.0f);
    c.ret(0);
}
B32_THUNK(_SetMovieAudioFrequencyMeteringNumBands) { c.ret(0); }
B32_THUNK(_SetMovieAudioVolumeMeteringEnabled) { c.ret(0); }
B32_THUNK(_GetMovieAudioFrequencyLevels) { c.ret(uint32_t(-50)); }
// ComponentResult MediaGetGraphicsMode(MediaHandler, long *mode, RGBColor *): a plain copy
B32_THUNK(_MediaGetGraphicsMode) {
    c.args.ptr();
    if (const GuestAddr mode = c.args.ptr()) c.mem.write<int32_t>(mode, 0);
    if (const GuestAddr color = c.args.ptr())
        for (uint32_t i = 0; i < 3; i++) c.mem.write<uint16_t>(color + i * 2, 0);
    c.ret(0);
}
// OSErr AutoSleepControl(SInt16), Boolean IsAutoSlpControlDisabled(void): the display's sleep is the user's to set.
B32_THUNK(_AutoSleepControl) { c.ret(0); }
B32_THUNK(_IsAutoSlpControlDisabled) { c.ret(0); }
// short WideCompare(const wide *, const wide *): 1, 0 or -1
B32_THUNK(_WideCompare) {
    const GuestAddr a = c.args.ptr(), b = c.args.ptr();
    auto wide = [&](GuestAddr at) { return int64_t(c.mem.read<uint64_t>(at)); };
    c.ret(uint32_t(int32_t(wide(a) > wide(b) ? 1 : wide(a) < wide(b) ? -1 : 0)));
}
// Boolean TransformRect(const MatrixRecord *, Rect *, FixedPoint corners[4]): the rectangle around the four corners, moved by the matrix, and
// whether they still make one.
B32_THUNK(_TransformRect) {
    const GuestAddr matrix = c.args.ptr(), rect = c.args.ptr(), corners = c.args.ptr();
    if (!matrix || !rect) return c.ret(0);
    double m[9];
    for (uint32_t i = 0; i < 9; i++) m[i] = c.mem.read<int32_t>(matrix + i * 4) / (i % 3 == 2 ? 1073741824.0 : 65536.0);
    const double top = c.mem.read<int16_t>(rect), left = c.mem.read<int16_t>(rect + 2), bottom = c.mem.read<int16_t>(rect + 4), right = c.mem.read<int16_t>(rect + 6);
    const double at[4][2] = {{left, top}, {right, top}, {right, bottom}, {left, bottom}};
    double x0 = 1e9, y0 = 1e9, x1 = -1e9, y1 = -1e9;
    for (uint32_t i = 0; i < 4; i++) {
        const double x = m[0] * at[i][0] + m[3] * at[i][1] + m[6], y = m[1] * at[i][0] + m[4] * at[i][1] + m[7];
        x0 = std::min(x0, x), x1 = std::max(x1, x), y0 = std::min(y0, y), y1 = std::max(y1, y);
        if (corners) c.mem.write<int32_t>(corners + i * 8, int32_t(llround(x * 65536))), c.mem.write<int32_t>(corners + i * 8 + 4, int32_t(llround(y * 65536)));
    }
    const double sides[4] = {y0, x0, y1, x1};
    for (uint32_t i = 0; i < 4; i++) c.mem.write<int16_t>(rect + i * 2, int16_t(llround(std::clamp(sides[i], -32767.0, 32767.0))));
    c.ret((m[1] == 0 && m[3] == 0) || (m[0] == 0 && m[4] == 0) ? 1 : 0);
}
