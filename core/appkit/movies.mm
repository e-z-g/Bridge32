// QuickTime's Movie Toolbox for movies that are sound only (Nanosaur 2's songs, .m4a), on AVFoundation's
// AVAudioPlayer. A movie with a picture still isn't opened: NewMovieFromFile says invalidMovie, as before,
// and games skip it.
//
// A guest Movie is a small guest block standing for the player. Times are in QuickTime's default movie time
// scale, 600 a second. MoviesTask has nothing to do: the player plays on its own.
#include "Carbon.h"

#include "core/Log.h"
#include "core/Runtime.h"
#include "core/thunks/Thunks.h"

#import <AVFoundation/AVFoundation.h>

#include <mutex>
#include <string>
#include <unordered_map>

using namespace b32;

namespace {
constexpr int32_t kFnfErr = -43, kInvalidMovie = -2010;
constexpr double kTimeScale = 600;

std::mutex moviesLock;
std::unordered_map<int16_t, std::string> movieFiles;  // OpenMovieFile's reference number -> path
int16_t nextMovieFile = 1;
std::unordered_map<GuestAddr, AVAudioPlayer *> movies;
std::unordered_map<GuestAddr, bool> started;  // StartMovie called since the last StopMovie

AVAudioPlayer *playerOf(GuestAddr movie) {
    std::lock_guard guard(moviesLock);
    auto it = movies.find(movie);
    return it == movies.end() ? nil : it->second;
}
}  // namespace

B32_THUNK(_EnterMovies) { c.ret(0); }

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
    NSURL *url = path.empty() ? nil : [NSURL fileURLWithPath:@(path.c_str())];
    AVURLAsset *asset = url ? [AVURLAsset URLAssetWithURL:url options:nil] : nil;
    // Pictures aren't played here; a movie with one stays refused.
    bool hasVideo = asset && [asset tracksWithMediaType:AVMediaTypeVideo].count > 0;
    NSError *error = nil;
    AVAudioPlayer *player = url && !hasVideo ? [[AVAudioPlayer alloc] initWithContentsOfURL:url error:&error] : nil;
    if (!player) {
        log("NewMovieFromFile(%s): %s", path.c_str(), hasVideo ? "has a picture, not played" : "not playable");
        if (out) c.mem.write<uint32_t>(out, 0);
        return c.ret(uint32_t(kInvalidMovie));
    }
    [player prepareToPlay];
    GuestAddr movie = c.heap.calloc(1, 16);
    {
        std::lock_guard guard(moviesLock);
        movies[movie] = player;
    }
    log("NewMovieFromFile(%s): sound, %.1f s", path.c_str(), player.duration);
    if (out) c.mem.write<uint32_t>(out, movie);
    c.ret(0);
}
// void DisposeMovie(Movie)
B32_THUNK(_DisposeMovie) {
    GuestAddr movie = c.args.ptr();
    AVAudioPlayer *player = nil;
    {
        std::lock_guard guard(moviesLock);
        if (auto it = movies.find(movie); it != movies.end()) {
            player = it->second;
            movies.erase(it);
            started.erase(movie);
        }
    }
    if (player) {
        [player stop];
        [player release];
        c.heap.free(movie);
    }
}
// TimeValue GetMovieDuration(Movie)
B32_THUNK(_GetMovieDuration) {
    AVAudioPlayer *player = playerOf(c.args.ptr());
    c.ret(player ? uint32_t(player.duration * kTimeScale) : 0);
}
// TimeValue GetMovieTime(Movie, TimeRecord *currentTime): TimeRecord is value (64 bits), scale, base.
B32_THUNK(_GetMovieTime) {
    AVAudioPlayer *player = playerOf(c.args.ptr());
    GuestAddr record = c.args.ptr();
    uint32_t now = player ? uint32_t(player.currentTime * kTimeScale) : 0;
    if (record) {
        c.mem.write<uint64_t>(record, now);
        c.mem.write<uint32_t>(record + 8, uint32_t(kTimeScale));
        c.mem.write<uint32_t>(record + 12, 0);
    }
    c.ret(now);
}
// Track GetMovieIndTrack(Movie, long index): the sound's one track, as an opaque non-zero value.
B32_THUNK(_GetMovieIndTrack) {
    GuestAddr movie = c.args.ptr();
    int32_t index = c.args.i32();
    c.ret(playerOf(movie) && index == 1 ? movie + 8 : 0);
}
// Fixed GetMoviePreferredRate(Movie): normal speed.
B32_THUNK(_GetMoviePreferredRate) {
    c.args.ptr();
    c.ret(0x10000);
}
B32_THUNK(_GoToBeginningOfMovie) {
    if (AVAudioPlayer *player = playerOf(c.args.ptr())) player.currentTime = 0;
}
// Boolean IsMovieDone(Movie): started, and played to its end since (AVAudioPlayer stops by itself there).
B32_THUNK(_IsMovieDone) {
    GuestAddr movie = c.args.ptr();
    AVAudioPlayer *player = playerOf(movie);
    bool wasStarted;
    {
        std::lock_guard guard(moviesLock);
        wasStarted = started[movie];
    }
    c.ret(!player || (wasStarted && !player.playing) ? 1 : 0);
}
// OSErr LoadMovieIntoRam(Movie, TimeValue, TimeValue, long flags); OSErr PrerollMovie(Movie, TimeValue, Fixed);
// OSErr PrePrerollMovie(Movie, TimeValue, Fixed, MoviePrePrerollCompleteUPP, void *): the player is ready.
B32_THUNK(_LoadMovieIntoRam) { c.ret(0); }
B32_THUNK(_PrerollMovie) { c.ret(0); }
B32_THUNK(_PrePrerollMovie) { c.ret(0); }
B32_THUNK(_SetMoviePlayHints) {}
B32_THUNK(_MoviesTask) {}
// void SetMovieVolume(Movie, short volume): 0x100 is full.
B32_THUNK(_SetMovieVolume) {
    AVAudioPlayer *player = playerOf(c.args.ptr());
    int16_t volume = int16_t(c.args.u32());
    if (player) player.volume = std::max(0.0f, std::min(1.0f, volume / 256.0f));
}
B32_THUNK(_StartMovie) {
    GuestAddr movie = c.args.ptr();
    if (AVAudioPlayer *player = playerOf(movie)) {
        [player play];
        std::lock_guard guard(moviesLock);
        started[movie] = true;
    }
}
B32_THUNK(_StopMovie) {
    GuestAddr movie = c.args.ptr();
    if (AVAudioPlayer *player = playerOf(movie)) {
        [player pause];
        std::lock_guard guard(moviesLock);
        started[movie] = false;
    }
}
// short GetMoviesError(void): the last call's result is what each call returned.
B32_THUNK(_GetMoviesError) { c.ret(0); }
// Media GetTrackMedia(Track): the track stands for its media too. OSErr LoadMediaIntoRam(Media, TimeValue,
// TimeValue, long flags): the player has the sound already.
B32_THUNK(_GetTrackMedia) { c.ret(c.args.ptr()); }
B32_THUNK(_LoadMediaIntoRam) { c.ret(0); }

// QTKit's QTMovie, for movies that are sound only (Mr Dork 2's music): what the guest gets for the class name
// QTMovie, which the host no longer has (see Bridge::stubForName). The rest of QTKit (pictures, visual
// contexts, editing) isn't here.
@interface B32Compat_QTMovie : NSObject {
    AVAudioPlayer *player_;
}
@end
@implementation B32Compat_QTMovie
+ (BOOL)canInitWithFile:(NSString *)path { return [[NSFileManager defaultManager] isReadableFileAtPath:path]; }
+ (id)movieWithFile:(NSString *)path error:(NSError **)error { return [[[self alloc] initWithFile:path error:error] autorelease]; }
+ (id)movieWithURL:(NSURL *)url error:(NSError **)error { return [[[self alloc] initWithURL:url error:error] autorelease]; }
- (id)initWithFile:(NSString *)path error:(NSError **)error {
    return [self initWithURL:path ? [NSURL fileURLWithPath:path] : nil error:error];
}
- (id)initWithURL:(NSURL *)url error:(NSError **)error {
    if (!(self = [super init])) return nil;
    AVURLAsset *asset = url ? [AVURLAsset URLAssetWithURL:url options:nil] : nil;
    if (asset && [asset tracksWithMediaType:AVMediaTypeVideo].count > 0) {
        log("QTMovie %s: has a picture, not played", url.path.UTF8String ?: "");
    } else if (url) {
        NSError *failure = nil;
        player_ = [[AVAudioPlayer alloc] initWithContentsOfURL:url error:&failure];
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
- (void)dealloc {
    [player_ stop];
    [player_ release];
    [super dealloc];
}
- (void)play { [player_ play]; }
- (void)stop { [player_ pause]; }
- (void)gotoBeginning { player_.currentTime = 0; }
- (void)gotoEnd { player_.currentTime = player_.duration; }
- (float)volume { return player_.volume; }
- (void)setVolume:(float)volume { player_.volume = volume; }
- (BOOL)muted { return player_.volume == 0; }
- (void)setMuted:(BOOL)muted { if (muted) player_.volume = 0; }
- (float)rate { return player_.playing ? 1 : 0; }
- (void)setRate:(float)rate {
    if (rate > 0) [player_ play];
    else [player_ pause];
}
// QTMovieLoopsAttribute ("QTMovieLoopsAttribute") as a number: whether it plays over again for ever.
- (void)setAttribute:(id)value forKey:(NSString *)key {
    if ([key isEqualToString:@"QTMovieLoopsAttribute"]) player_.numberOfLoops = [value boolValue] ? -1 : 0;
}
- (id)attributeForKey:(NSString *)key {
    if ([key isEqualToString:@"QTMovieLoopsAttribute"]) return @(player_.numberOfLoops < 0);
    return nil;
}
@end
