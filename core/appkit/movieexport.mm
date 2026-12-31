// A movie written in another kind of file: ConvertMovieToDataRef, with QuickTime's export component ('spit'), and QTMovie's
// writeToFile:withAttributes:. The samples go over as they are when the new file can hold them, and are compressed again when it cannot.
// The component's settings are accepted and not read. RealPlayer Converter's are for the samples as they are.
#include "core/Log.h"
#include "core/Runtime.h"
#include "core/appkit/Carbon.h"
#include "core/appkit/moviewriter.h"
#include "core/thunks/Thunks.h"

#import <AVFoundation/AVFoundation.h>

#include <string>

using b32::Call;
using b32::GuestAddr;

namespace {

constexpr int32_t kCannotConvert = -2089;  // noExportProcAvailableErr

AVFileType fileTypeFor(NSString *path, uint32_t type) {
    NSDictionary<NSString *, AVFileType> *named = @{
        @"mov": AVFileTypeQuickTimeMovie, @"mp4": AVFileTypeMPEG4, @"m4v": AVFileTypeAppleM4V, @"m4a": AVFileTypeAppleM4A, @"3gp": AVFileType3GPP, @"3g2": AVFileType3GPP2
    };
    if (AVFileType known = named[path.pathExtension.lowercaseString]) return known;
    return type == 'mpg4' ? AVFileTypeMPEG4 : type == '3gpp' ? AVFileType3GPP : type == 'M4A ' ? AVFileTypeAppleM4A : AVFileTypeQuickTimeMovie;
}
bool exportWith(AVAsset *asset, NSString *preset, AVFileType type, NSString *path) {
    AVAssetExportSession *session = [[[AVAssetExportSession alloc] initWithAsset:asset presetName:preset] autorelease];
    if (!session || ![session.supportedFileTypes containsObject:type]) return false;
    [NSFileManager.defaultManager removeItemAtPath:path error:nil];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    session.outputURL = [NSURL fileURLWithPath:path];
    session.outputFileType = type;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    [session exportAsynchronouslyWithCompletionHandler:^{ dispatch_semaphore_signal(done); }];
    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
    dispatch_release(done);
    const bool made = session.status == AVAssetExportSessionStatusCompleted;
    b32::log("movie exported to %s (%s, %s): %s", path.fileSystemRepresentation, type.UTF8String, preset.UTF8String,
             made ? "written" : session.error.description.UTF8String ?: "failed");
#pragma clang diagnostic pop
    return made;
}

}  // namespace

namespace b32::appkit {
bool exportMovie(AVAsset *asset, const std::string &to, uint32_t type) {
    if (!asset || to.empty()) return false;
    @autoreleasepool {
        NSString *path = @(to.c_str());
        const AVFileType kind = fileTypeFor(path, type);
        if (exportWith(asset, AVAssetExportPresetPassthrough, kind, path)) return true;
        return exportWith(asset, [kind isEqualToString:AVFileTypeAppleM4A] ? AVAssetExportPresetAppleM4A : AVAssetExportPresetHighestQuality, kind, path);
    }
}
}  // namespace b32::appkit

// OSErr ConvertMovieToDataRef(Movie, Track onlyTrack, Handle dataRef, OSType dataRefType, OSType fileType, OSType creator, long flags, ComponentInstance)
B32_THUNK(_ConvertMovieToDataRef) {
    const GuestAddr movie = c.args.ptr();
    c.args.ptr();
    const std::string to = b32::appkit::movieDataRefPath(c, c.args.ptr());
    c.args.u32();
    const uint32_t type = c.args.u32();
    const std::string from = b32::appkit::finishedMoviePath(movie);
    if (from.empty() || to.empty() || from == to) return c.ret(uint32_t(-50));
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:@(from.c_str())] options:nil];
    c.ret(b32::appkit::exportMovie(asset, to, type) ? 0 : uint32_t(kCannotConvert));
}
// ComponentResult MovieExportSetSettingsFromAtomContainer(MovieExportComponent, QTAtomContainer), MovieExportGetCreatorType(MovieExportComponent, OSType *):
// QuickTime Player's.
B32_THUNK(_MovieExportSetSettingsFromAtomContainer) { c.ret(0); }
B32_THUNK(_MovieExportGetCreatorType) {
    c.args.ptr();
    if (const GuestAddr out = c.args.ptr()) c.mem.write<uint32_t>(out, 'TVOD');
    c.ret(0);
}
// OSErr SetMovieDefaultDataRef(Movie, Handle, OSType): where new media go, which here is always the movie's file.
B32_THUNK(_SetMovieDefaultDataRef) { c.ret(0); }
