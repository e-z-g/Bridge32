// The classic File Manager (FSSpec, directory IDs, reference numbers), which
// 64-bit Carbon dropped. A directory ID is an index into a table of host paths,
// with 2 as the root; files are host descriptors.

#include "Carbon.h"
#include "core/Log.h"
#include "core/Runtime.h"
#include "core/objc/Bridge.h"
#include "core/thunks/Thunks.h"

#import <AppKit/AppKit.h>
#import <Foundation/Foundation.h>
#include <CoreServices/CoreServices.h>
#include <CoreText/CoreText.h>
#include <CoreText/CoreText.h>
#include <fcntl.h>
#include <limits.h>
#include <sys/mount.h>
#include <sys/attr.h>
#include <dirent.h>
#include <sys/stat.h>
#include <unistd.h>

#include <algorithm>
#include <chrono>
#include <cstring>
#include <sys/xattr.h>
#include <list>
#include <mutex>
#include <string>
#include <unordered_map>
#include <unordered_set>
#include <vector>

using namespace b32;

// The folder of the program's own file: Contents/MacOS in a wrapper whose program runs from its link there
// (tools/make-app.sh since 12 December 2026), Contents/B32Guest/MacOS in an older one.
std::string b32::appkit::guestProgramFolder() {
    const std::string &path = b32::objc::Bridge::shared()->runtime().image().path;
    if (size_t slash = path.rfind('/'); slash != std::string::npos && slash > 0) return path.substr(0, slash);
    return [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"Contents/B32Guest/MacOS"].fileSystemRepresentation;
}


namespace {
constexpr int32_t kNoErr = 0, kFnfErr = -43, kDirNFErr = -120, kEofErr = -39, kParamErr = -50, kDupFNErr = -48, kIoErr = -36;
constexpr int16_t kVolume = -1;
constexpr int32_t kRootParent = 1, kRootDir = 2;

std::vector<std::string> directories = {"", "", "/"};  // index 2 is the root
std::unordered_map<std::string, int32_t> directoryIds = {{"/", kRootDir}};

int32_t idForPath(std::string path) {
    while (path.size() > 1 && path.back() == '/') path.pop_back();
    auto it = directoryIds.find(path);
    if (it != directoryIds.end()) return it->second;
    int32_t id = int32_t(directories.size());
    directories.push_back(path);
    directoryIds[path] = id;
    return id;
}
std::string pathForId(int32_t id) {
    if (id >= kRootDir && size_t(id) < directories.size()) return directories[size_t(id)];
    return "/";
}
std::string parentOf(const std::string &path) {
    size_t slash = path.find_last_of('/');
    return slash == 0 || slash == std::string::npos ? "/" : path.substr(0, slash);
}
std::string leafOf(const std::string &path) { return path.substr(path.find_last_of('/') + 1); }

std::string macRomanToUtf8(const char *bytes, size_t n) {
    NSString *s = [[[NSString alloc] initWithBytes:bytes length:n encoding:NSMacOSRomanStringEncoding] autorelease];
    return s.UTF8String ?: "";
}
// An FSRef is 80 opaque bytes the guest only hands back to these calls, so the
// host's can sit in guest memory whatever the byte order.
FSRef *fsRef(Call &c, GuestAddr p) { return static_cast<FSRef *>(c.mem.ptr<void>(p)); }
std::string pascalString(Call &c, GuestAddr p) {
    return p ? macRomanToUtf8(c.mem.ptr<char>(p + 1), c.mem.read<uint8_t>(p)) : "";
}
void writePascal(Call &c, GuestAddr out, const std::string &utf8, uint32_t max = 255) {
    NSString *s = @(utf8.c_str());
    NSData *bytes = [s dataUsingEncoding:NSMacOSRomanStringEncoding allowLossyConversion:YES];
    uint32_t n = std::min(uint32_t(bytes.length), max);
    c.mem.write<uint8_t>(out, uint8_t(n));
    c.mem.copyIn(out + 1, bytes.bytes, n);
}
// A name of more than 31 characters, as the File Manager gave it to the calls whose names are a Str31: the start of it, "#", the file's
// number in hexadecimal and the extension. The short name finds the file again. Panorama Maker 5 has 63 bytes for a name, and a longer one
// went over its stack.
std::mutex shortNamesLock;
std::unordered_map<std::string, std::string> shortNames;  // folder/short name -> the name
std::string classicName(const std::string &path) {
    const std::string leaf = leafOf(path);
    auto roman = [](NSString *s) { return [s dataUsingEncoding:NSMacOSRomanStringEncoding allowLossyConversion:YES].length; };
    NSString *whole = @(leaf.c_str());
    if (!whole || roman(whole) <= 31) return leaf;
    struct stat st {};
    ::lstat(path.c_str(), &st);
    NSString *extension = whole.pathExtension;
    extension = extension.length && roman(extension) <= 5 ? [@"." stringByAppendingString:extension] : @"";
    NSString *tail = [NSString stringWithFormat:@"#%X%@", uint32_t(st.st_ino), extension];
    NSString *start = extension.length ? whole.stringByDeletingPathExtension : whole;
    while (start.length && roman(start) + roman(tail) > 31) start = [start substringToIndex:[start rangeOfComposedCharacterSequenceAtIndex:start.length - 1].location];
    const std::string name = [start stringByAppendingString:tail].UTF8String;
    std::lock_guard guard(shortNamesLock);
    shortNames[path.substr(0, path.find_last_of('/') + 1) + name] = leaf;
    return name;
}
std::string longName(const std::string &folder, const std::string &name) {
    if (name.find('#') == std::string::npos) return name;
    std::lock_guard guard(shortNamesLock);
    auto it = shortNames.find(folder + "/" + name);
    struct stat st;
    return it != shortNames.end() && ::lstat((folder + "/" + name).c_str(), &st) != 0 ? it->second : name;
}
std::string volumeRoot(const std::string &name);
// A name relative to a directory; ':' separates components, and a leading one means "relative".
std::string resolve(int32_t dir, const std::string &name) {
    std::string base = pathForId(dir), rest = name;
    // A disk by its name under the parent of every disk's root (fsRtParID), as a REALbasic folder item has its own disk (JuhOS X).
    if (dir == kRootParent && !name.empty() && name.find(':') == std::string::npos) {
        if (name == "Macintosh HD") return "/";
        if (const std::string root = volumeRoot(name); root != "/") return root;
    }
    bool absolute = !rest.empty() && rest[0] != ':' && rest.find(':') != std::string::npos;
    if (absolute) {
        // "Volume:Folder:File" names from that volume's root (see volumeRoot).
        base = volumeRoot(rest.substr(0, rest.find(':')));
        rest = rest.substr(rest.find(':') + 1);
    } else if (!rest.empty() && rest[0] == ':') {
        rest = rest.substr(1);
    }
    // Each further colon in a row goes up a folder ("::Resources:DataFiles" from Contents/MacOS is
    // Contents/Resources/DataFiles: Nanosaur 2); a colon at the end only marks a folder.
    std::string path = base == "/" ? "" : base;
    size_t start = 0;
    while (start <= rest.size()) {
        size_t colon = rest.find(':', start);
        std::string part = rest.substr(start, colon == std::string::npos ? std::string::npos : colon - start);
        if (!part.empty()) {
            path += "/" + longName(path, part);
        } else if (colon != std::string::npos) {
            size_t slash = path.find_last_of('/');
            path = slash == std::string::npos ? "" : path.substr(0, slash);
        }
        if (colon == std::string::npos) break;
        start = colon + 1;
    }
    static const bool trace = getenv("B32_TRACE_FILES") != nullptr;
    if (trace && name.find(':') != std::string::npos) log("resolve(dir %d, \"%s\") = %s", dir, name.c_str(), path.empty() ? "/" : path.c_str());
    return path.empty() ? "/" : path;
}
bool exists(const std::string &path) {
    struct stat st;
    return ::stat(path.c_str(), &st) == 0;
}
bool isDirectory(const std::string &path) {
    struct stat st;
    return ::stat(path.c_str(), &st) == 0 && S_ISDIR(st.st_mode);
}

// FSSpec: vRefNum (2), parID (4), Str63 name, packed to 70 bytes.
constexpr uint32_t kSpecParent = 2, kSpecName = 6;
int16_t volumeOf(const std::string &path);
void writeSpec(Call &c, GuestAddr spec, const std::string &path) {
    c.mem.write<int16_t>(spec, volumeOf(path));
    c.mem.write<int32_t>(spec + kSpecParent, path == "/" ? kRootParent : idForPath(parentOf(path)));
    writePascal(c, spec + kSpecName, path == "/" ? "Macintosh HD" : leafOf(path), 63);
}
std::string specPath(Call &c, GuestAddr spec) {
    return resolve(c.mem.read<int32_t>(spec + kSpecParent), pascalString(c, spec + kSpecName));
}

}  // namespace
namespace b32::appkit {
std::string specFilePath(Call &c, GuestAddr spec) { return specPath(c, spec); }
void writeFileSpec(Call &c, GuestAddr spec, const std::string &path) { writeSpec(c, spec, path); }
}  // namespace b32::appkit

// --- the Standard File Package -------------------------------------------------------------------
// void StandardPutFile(ConstStr255Param prompt, ConstStr255Param defaultName, StandardFileReply *), StandardGetFile(
// FileFilterUPP, short numTypes, ConstSFTypeListPtr, StandardFileReply *), StandardGetFilePreview(...): AppKit's save
// and open panels. StandardFileReply: sfGood 0, sfReplacing 1, sfType 2, sfFile 6 (an FSSpec), sfScript 76,
// sfFlags 78, sfIsFolder 80, sfIsVolume 81; 88 bytes. With B32_AUTO_OK (a test run with no one at the screen) the
// save is answered with the default name in the program's own folder, and an open is cancelled.
namespace {
std::string programFolder() { return b32::appkit::guestProgramFolder(); }
std::string forkPath(const std::string &path);
std::string forkOwner(const std::string &path);
// A file's 32 bytes of Finder info (type, creator, flags...): its own, else, for a file of the wrapped program, the
// copy make-app.sh kept in B32Guest/FinderInfo before it stripped the bundle's extended attributes for signing
// (CrossCards found no scenario files: every file of its folder had type 0). False if there is none.
bool finderInfoOf(const std::string &path, uint8_t finder[32]) {
    std::memset(finder, 0, 32);
    if (getxattr(path.c_str(), "com.apple.FinderInfo", finder, 32, 0, 0) >= 16) return true;
    NSString *contents = [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"Contents"];
    NSString *full = @(path.c_str());
    // Only items inside Contents: the folder itself (the length check) and "ContentsX" siblings have nothing saved.
    if (full.length <= contents.length + 1 || ![full hasPrefix:[contents stringByAppendingString:@"/"]]) return false;
    NSString *relative = [full substringFromIndex:contents.length + 1];
    if ([relative hasPrefix:@"B32Guest/"]) relative = [relative substringFromIndex:9];
    NSString *saved = [[contents stringByAppendingPathComponent:@"B32Guest/FinderInfo"] stringByAppendingPathComponent:relative];
    FILE *f = fopen(saved.fileSystemRepresentation, "rb");
    if (!f) return false;
    size_t n = fread(finder, 1, 32, f);
    fclose(f);
    return n >= 16;
}
// The size of a file's resource fork: its own, else that of the plain-file copy make-app.sh kept in B32Guest/Forks.
ssize_t resourceForkSize(const std::string &path) {
    ssize_t size = getxattr(path.c_str(), "com.apple.ResourceFork", nullptr, 0, 0, 0);
    if (size > 0) return size;
    std::string fork = forkPath(path);
    struct stat st{};
    return !fork.empty() && ::stat(fork.c_str(), &st) == 0 ? ssize_t(st.st_size) : 0;
}
void finishReply(Call &c, GuestAddr reply, const std::string &path, bool replacing) {
    for (uint32_t i = 0; i < 88; i++) c.mem.write<uint8_t>(reply + i, 0);
    if (path.empty()) return;
    c.mem.write<uint8_t>(reply, 1);
    c.mem.write<uint8_t>(reply + 1, replacing ? 1 : 0);
    uint8_t finder[32] = {};
    if (finderInfoOf(path, finder)) c.mem.copyIn(reply + 2, finder, 4);
    writeSpec(c, reply + 6, path);
}
std::string runPanel(bool save, NSString *prompt, NSString *name) {
    __block std::string chosen;
    void (^work)(void) = ^{
        NSSavePanel *panel = save ? [NSSavePanel savePanel] : [NSOpenPanel openPanel];
        if (prompt.length) panel.message = prompt;
        if (save && name.length) panel.nameFieldStringValue = name;
        if ([panel runModal] == NSModalResponseOK && panel.URL) chosen = panel.URL.fileSystemRepresentation;
    };
    if (pthread_main_np()) work();
    else dispatch_sync(dispatch_get_main_queue(), work);
    return chosen;
}
}  // namespace
B32_THUNK(_StandardPutFile) {
    GuestAddr prompt = c.args.ptr(), defaultName = c.args.ptr(), reply = c.args.ptr();
    if (!reply) return;
    std::string name = pascalString(c, defaultName), path;
    if (getenv("B32_AUTO_OK")) path = programFolder() + "/" + (name.empty() ? std::string("untitled") : name);
    else path = runPanel(true, @(pascalString(c, prompt).c_str()), @(name.c_str()));
    log("StandardPutFile: %s", path.empty() ? "cancelled" : path.c_str());
    struct stat st{};
    finishReply(c, reply, path, !path.empty() && ::stat(path.c_str(), &st) == 0);
}
B32_THUNK(_StandardGetFile) {
    c.args.ptr();
    c.args.u32();
    c.args.ptr();
    GuestAddr reply = c.args.ptr();
    if (!reply) return;
    std::string path = getenv("B32_AUTO_OK") ? std::string() : runPanel(false, nil, nil);
    log("StandardGetFile: %s", path.empty() ? "cancelled" : path.c_str());
    finishReply(c, reply, path, false);
}
// void StandardGetFilePreview(FileFilterUPP, short, ConstSFTypeListPtr, StandardFileReply *): as StandardGetFile.
B32_THUNK(_StandardGetFilePreview) { thunk__StandardGetFile(c); }

// --- Navigation Services' first calls (NavGetFile, NavPutFile) -----------------------------------------------------
// The same panels as the Standard File Package's. NavReplyRecord (256 bytes, packed to 2, the 10.6 SDK's i386 layout
// from tools/apple-docs/i386layout.py): version 0, validRecord 2, replacing 3, selection 6 (an AEDescList), keyScript
// 14, saveFileName 24 (a CFStringRef, left null). The selection here is a 'list' descriptor whose handle holds a count
// (4 bytes) and then that many FSSpecs (70 bytes each), which AECountItems and AEGetNthPtr read back. NavDialogOptions
// (2048 bytes): dialogOptionFlags 2, location 6, clientName 10, windowTitle 266, savedFileName 1034, message 1290, each
// a Str255 (Blades of Avernum's saved parties).
namespace {
constexpr uint32_t kNavReplySize = 256, kNavSelection = 6, kNavOptionsSize = 2048, kNavSavedName = 1034, kNavMessage = 1290;
constexpr uint32_t kSpecSize = 70, kListType = 'list';
// The paths of each selection list's items, by the list's data block, for AEGetNthPtr's FSRefs.
std::mutex navListsLock;
std::unordered_map<GuestAddr, std::vector<std::string>> navListPaths;
void finishNavReply(Call &c, GuestAddr reply, const std::vector<std::string> &paths, bool replacing) {
    for (uint32_t i = 0; i < kNavReplySize; i++) c.mem.write<uint8_t>(reply + i, 0);
    c.mem.write<uint32_t>(reply + kNavSelection, 'null');
    if (paths.empty()) return;
    c.mem.write<uint8_t>(reply + 2, 1);
    c.mem.write<uint8_t>(reply + 3, replacing ? 1 : 0);
    GuestAddr block = c.heap.calloc(1, 4 + kSpecSize * uint32_t(paths.size())), handle = c.heap.calloc(1, 4);
    c.mem.write<uint32_t>(block, uint32_t(paths.size()));
    for (size_t i = 0; i < paths.size(); i++) writeSpec(c, block + 4 + kSpecSize * uint32_t(i), paths[i]);
    c.mem.write<uint32_t>(handle, block);
    c.mem.write<uint32_t>(reply + kNavSelection, kListType);
    c.mem.write<uint32_t>(reply + kNavSelection + 4, handle);
    std::lock_guard guard(navListsLock);
    navListPaths[block] = paths;
}
void finishNavReply(Call &c, GuestAddr reply, const std::string &path, bool replacing) {
    finishNavReply(c, reply, path.empty() ? std::vector<std::string>() : std::vector<std::string>{path}, replacing);
}
NSString *optionText(Call &c, GuestAddr options, uint32_t offset) {
    return options ? @(pascalString(c, options + offset).c_str()) : nil;
}
// The data of a 'list' descriptor made above, else 0.
GuestAddr navListData(Call &c, GuestAddr desc) {
    if (!desc || c.mem.read<uint32_t>(desc) != kListType) return 0;
    GuestAddr handle = c.mem.read<uint32_t>(desc + 4);
    return handle ? c.mem.read<uint32_t>(handle) : 0;
}
}  // namespace
// The files of a NavReplyRecord's selection, for the Apple event calls that read it (appleevents.mm).
bool b32::appkit::navSelectionPaths(Call &c, GuestAddr desc, std::vector<std::string> &paths) {
    GuestAddr data = navListData(c, desc);
    std::lock_guard guard(navListsLock);
    auto it = data ? navListPaths.find(data) : navListPaths.end();
    if (it == navListPaths.end()) return false;
    paths = it->second;
    return true;
}
// OSErr NavGetDefaultDialogOptions(NavDialogOptions *): version 0, kNavDefaultNavDlogOptions (0xE4), location (-1, -1).
B32_THUNK(_NavGetDefaultDialogOptions) {
    GuestAddr out = c.args.ptr();
    if (!out) return c.ret(uint32_t(int32_t(-50)));
    for (uint32_t i = 0; i < kNavOptionsSize; i++) c.mem.write<uint8_t>(out + i, 0);
    c.mem.write<uint32_t>(out + 2, 0xE4);
    c.mem.write<int16_t>(out + 6, -1);
    c.mem.write<int16_t>(out + 8, -1);
    c.ret(0);
}
// OSErr NavGetFile(AEDesc *defaultLocation, NavReplyRecord *, NavDialogOptions *, NavEventUPP, NavPreviewUPP,
// NavObjectFilterUPP, NavTypeListHandle, void *): the open panel; cancelled under B32_AUTO_OK. A cancel is noErr with
// validRecord false, as Navigation Services gave it.
B32_THUNK(_NavGetFile) {
    c.args.ptr();
    GuestAddr reply = c.args.ptr(), options = c.args.ptr();
    if (!reply) return c.ret(uint32_t(int32_t(-50)));
    std::string path = getenv("B32_AUTO_OK") ? std::string() : runPanel(false, optionText(c, options, kNavMessage), nil);
    log("NavGetFile: %s", path.empty() ? "cancelled" : path.c_str());
    finishNavReply(c, reply, path, false);
    c.ret(0);
}
// OSErr NavChooseFile(AEDesc *defaultLocation, NavReplyRecord *, NavDialogOptions *, NavEventUPP, NavPreviewUPP,
// NavObjectFilterUPP, NavTypeListHandle, void *): NavGetFile's panel and reply (Angband opens a savefile so).
B32_THUNK(_NavChooseFile) {
    c.args.ptr();
    GuestAddr reply = c.args.ptr(), options = c.args.ptr();
    if (!reply) return c.ret(uint32_t(int32_t(-50)));
    std::string path = getenv("B32_AUTO_OK") ? std::string() : runPanel(false, optionText(c, options, kNavMessage), nil);
    log("NavChooseFile: %s", path.empty() ? "cancelled" : path.c_str());
    finishNavReply(c, reply, path, false);
    c.ret(0);
}
// OSErr NavChooseFolder(AEDesc *defaultLocation, NavReplyRecord *, NavDialogOptions *, ...): a folder's panel.
B32_THUNK(_NavChooseFolder) {
    c.args.ptr();
    GuestAddr reply = c.args.ptr(), options = c.args.ptr();
    if (!reply) return c.ret(uint32_t(int32_t(-50)));
    __block std::string path;
    NSString *message = optionText(c, options, kNavMessage);
    if (!getenv("B32_AUTO_OK"))
        b32::appkit::onMainThread(^{
            NSOpenPanel *panel = [NSOpenPanel openPanel];
            panel.canChooseFiles = NO;
            panel.canChooseDirectories = YES;
            if (message.length) panel.message = message;
            if ([panel runModal] == NSModalResponseOK && panel.URL) path = panel.URL.fileSystemRepresentation;
        });
    log("NavChooseFolder: %s", path.empty() ? "cancelled" : path.c_str());
    finishNavReply(c, reply, path, false);
    c.ret(0);
}
// OSStatus FSPathMoveObjectToTrashSync(const char *path, char **target, OptionBits): to the Trash, the new path not given back.
// OSStatus FSUnmountVolumeSync(FSVolumeRefNum, OptionBits, pid_t *dissenter): fBsyErr (-47), as a program here ejects no disk.
B32_THUNK(_FSPathMoveObjectToTrashSync) {
    GuestAddr path = c.args.ptr(), target = c.args.ptr();
    if (target) c.mem.write<uint32_t>(target, 0);
    NSString *file = path ? @(c.mem.cstr(path)) : nil;
    NSError *error = nil;
    const bool moved = file.length && [NSFileManager.defaultManager trashItemAtURL:[NSURL fileURLWithPath:file] resultingItemURL:nil error:&error];
    if (!moved) log("FSPathMoveObjectToTrashSync: %s", error.localizedDescription.UTF8String ?: "no path");
    c.ret(moved ? 0u : uint32_t(int32_t(-43)));
}
B32_THUNK(_FSUnmountVolumeSync) {
    c.args.u32(), c.args.u32();
    if (GuestAddr dissenter = c.args.ptr()) c.mem.write<int32_t>(dissenter, 0);
    c.ret(uint32_t(int32_t(-47)));
}
// OSErr NavPutFile(AEDesc *defaultLocation, NavReplyRecord *, NavDialogOptions *, NavEventUPP, OSType fileType,
// OSType fileCreator, void *): the save panel with the options' savedFileName; under B32_AUTO_OK that name in the
// program's folder. The file isn't made: the program makes it from the FSSpec.
B32_THUNK(_NavPutFile) {
    c.args.ptr();
    GuestAddr reply = c.args.ptr(), options = c.args.ptr();
    if (!reply) return c.ret(uint32_t(int32_t(-50)));
    NSString *name = optionText(c, options, kNavSavedName);
    std::string path;
    if (getenv("B32_AUTO_OK")) path = programFolder() + "/" + (name.length ? std::string(name.UTF8String) : std::string("untitled"));
    else path = runPanel(true, optionText(c, options, kNavMessage), name);
    log("NavPutFile: %s", path.empty() ? "cancelled" : path.c_str());
    struct stat st{};
    finishNavReply(c, reply, path, !path.empty() && ::stat(path.c_str(), &st) == 0);
    c.ret(0);
}
B32_THUNK(_NavDisposeReply) {
    if (GuestAddr reply = c.args.ptr()) {
        if (GuestAddr data = navListData(c, reply + kNavSelection)) {
            std::lock_guard guard(navListsLock);
            navListPaths.erase(data);
        }
        c.mem.write<uint32_t>(reply + kNavSelection, 'null'), c.mem.write<uint32_t>(reply + kNavSelection + 4, 0);
    }
    c.ret(0);
}

// --- Navigation Services' dialog objects (NavCreateGetFileDialog and the rest, Carbon's later model) -----------------
// A dialog is a guest handle with a host record of what its creation options gave. NavDialogRun shows the panel modally
// (a sheet's after it has returned), records the user's action, and then calls the program's event function with
// kNavCBStart, kNavCBUserAction and kNavCBTerminate, as a window-modal dialog would after its sheet closed. Real
// Studio's framework instead waits for NavDialogGetUserAction to give a non-zero action. NavDialogCreationOptions (66
// bytes, packed to 2): version 0, optionFlags 2, location 6, clientName 10, windowTitle 14, actionButtonLabel 18,
// cancelButtonLabel 22, saveFileName 26, message 30, preferenceKey 34, popupExtension 38, modality 42, parentWindow
// 46. NavCBRec (254 bytes): version 0, context 2, window 6, customRect 10, previewRect 18, eventData 26, userAction 32.
// A put dialog's reply gives the chosen folder as the selection and the file's name as saveFileName (offset 24).
namespace {
constexpr uint32_t kNavCBRecSize = 254;
enum class NavKind { getFile, chooseFile, chooseFolder, chooseObject, putFile, askSave };
struct NavDialog {
    NavKind kind;
    uint32_t flags = 0;
    NSString *title = nil, *message = nil, *button = nil, *saveName = nil;
    GuestAddr eventProc = 0, user = 0;
    uint32_t action = 0;  // kNavUserAction...
    uint32_t modality = 0;  // WindowModality, 3 for a sheet
    uint32_t reason = 0;  // for a dialog about unsaved changes: closing the document (1), quitting (2) or another (0)
    std::vector<std::string> chosen;
    std::string location;  // the folder the panel starts in, from kNavCtlSetLocation
    bool started = false;  // NavDialogRun has sent kNavCBStart
    NSMutableArray<NSString *> *types = nil;  // NavDialogSetFilterTypeIdentifiers' kinds of file, nil for all
};
std::mutex navDialogsLock;
std::unordered_map<GuestAddr, NavDialog *> navDialogs;
NavDialog *navDialogOf(GuestAddr handle) {
    std::lock_guard guard(navDialogsLock);
    auto it = navDialogs.find(handle);
    return it == navDialogs.end() ? nullptr : it->second;
}
NSString *creationText(Call &c, GuestAddr options, uint32_t offset) {
    if (!options) return nil;
    id text = c.rt.bridge().toHost(c.mem.read<uint32_t>(options + offset));
    return [text isKindOfClass:[NSString class]] ? [text copy] : nil;
}
// OSStatus NavCreate...Dialog(...): the record, and its handle written to the last argument.
void createNavDialog(Call &c, NavKind kind, GuestAddr options, GuestAddr eventProc, GuestAddr user, GuestAddr out) {
    auto *dialog = new NavDialog{kind};
    if (options) {
        dialog->flags = c.mem.read<uint32_t>(options + 2);
        dialog->title = creationText(c, options, 14);
        dialog->button = creationText(c, options, 18);
        dialog->saveName = creationText(c, options, 26);
        dialog->message = creationText(c, options, 30);
        dialog->modality = c.mem.read<uint32_t>(options + 42);
    }
    dialog->eventProc = eventProc, dialog->user = user;
    GuestAddr handle = c.heap.calloc(1, 16);
    {
        std::lock_guard guard(navDialogsLock);
        navDialogs[handle] = dialog;
    }
    if (out) c.mem.write<uint32_t>(out, handle);
    c.ret(0);
}
// The panel for a dialog, run modally on the main thread; the paths chosen, none when cancelled.
std::vector<std::string> runNavPanel(NavDialog *dialog) {
    __block std::vector<std::string> chosen;
    void (^work)(void) = ^{
        bool save = dialog->kind == NavKind::putFile;
        NSSavePanel *panel = save ? [NSSavePanel savePanel] : [NSOpenPanel openPanel];
        if (dialog->title.length) panel.title = dialog->title;
        if (dialog->message.length) panel.message = dialog->message;
        if (dialog->button.length) panel.prompt = dialog->button;
        if (save && dialog->saveName.length) panel.nameFieldStringValue = dialog->saveName;
        if (!dialog->location.empty()) panel.directoryURL = [NSURL fileURLWithPath:@(dialog->location.c_str()) isDirectory:YES];
        if (!save) {
            auto *open = (NSOpenPanel *)panel;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
            if (dialog->types.count) open.allowedFileTypes = dialog->types;  // extensions or type identifiers
#pragma clang diagnostic pop
            open.canChooseFiles = dialog->kind != NavKind::chooseFolder;
            open.canChooseDirectories = dialog->kind == NavKind::chooseFolder || dialog->kind == NavKind::chooseObject;
            open.allowsMultipleSelection = (dialog->flags & 0x80) != 0;  // kNavAllowMultipleFiles
        }
        NSModalResponse response = [panel runModal];
        if (response != NSModalResponseOK) return;
        if (save) {
            if (panel.URL) chosen.push_back(panel.URL.fileSystemRepresentation);
        } else {
            for (NSURL *url in ((NSOpenPanel *)panel).URLs) chosen.push_back(url.fileSystemRepresentation);
        }
    };
    if (pthread_main_np()) work();
    else dispatch_sync(dispatch_get_main_queue(), work);
    return chosen;
}
}  // namespace
namespace b32::appkit {
bool isNavDialog(uint32_t handle) { return navDialogOf(handle) != nullptr; }
}  // namespace b32::appkit
// NavCreateGetFileDialog(options, NavTypeListHandle, NavEventUPP, NavPreviewUPP, NavObjectFilterUPP, void *, NavDialogRef *)
B32_THUNK(_NavCreateGetFileDialog) {
    GuestAddr options = c.args.ptr();
    c.args.ptr();
    GuestAddr eventProc = c.args.ptr();
    c.args.ptr(), c.args.ptr();
    GuestAddr user = c.args.ptr(), out = c.args.ptr();
    createNavDialog(c, NavKind::getFile, options, eventProc, user, out);
}
// NavCreateChooseFileDialog: the same arguments as NavCreateGetFileDialog.
B32_THUNK(_NavCreateChooseFileDialog) {
    GuestAddr options = c.args.ptr();
    c.args.ptr();
    GuestAddr eventProc = c.args.ptr();
    c.args.ptr(), c.args.ptr();
    GuestAddr user = c.args.ptr(), out = c.args.ptr();
    createNavDialog(c, NavKind::chooseFile, options, eventProc, user, out);
}
// NavCreateChooseFolderDialog(options, NavEventUPP, NavObjectFilterUPP, void *, NavDialogRef *)
B32_THUNK(_NavCreateChooseFolderDialog) {
    GuestAddr options = c.args.ptr(), eventProc = c.args.ptr();
    c.args.ptr();
    GuestAddr user = c.args.ptr(), out = c.args.ptr();
    createNavDialog(c, NavKind::chooseFolder, options, eventProc, user, out);
}
// NavCreateChooseObjectDialog(options, NavEventUPP, NavPreviewUPP, NavObjectFilterUPP, void *, NavDialogRef *)
B32_THUNK(_NavCreateChooseObjectDialog) {
    GuestAddr options = c.args.ptr(), eventProc = c.args.ptr();
    c.args.ptr(), c.args.ptr();
    GuestAddr user = c.args.ptr(), out = c.args.ptr();
    createNavDialog(c, NavKind::chooseObject, options, eventProc, user, out);
}
// NavCreatePutFileDialog(options, OSType type, OSType creator, NavEventUPP, void *, NavDialogRef *)
B32_THUNK(_NavCreatePutFileDialog) {
    GuestAddr options = c.args.ptr();
    c.args.u32(), c.args.u32();
    GuestAddr eventProc = c.args.ptr(), user = c.args.ptr(), out = c.args.ptr();
    createNavDialog(c, NavKind::putFile, options, eventProc, user, out);
}
// NavCreateAskSaveChangesDialog(options, NavAskSaveChangesAction, NavEventUPP, void *, NavDialogRef *): the question whether to save
// a document's changes, with Save, Cancel and Don't Save (DiskCatalogMaker).
B32_THUNK(_NavCreateAskSaveChangesDialog) {
    GuestAddr options = c.args.ptr();
    const uint32_t reason = c.args.u32();
    GuestAddr eventProc = c.args.ptr(), user = c.args.ptr(), out = c.args.ptr();
    createNavDialog(c, NavKind::askSave, options, eventProc, user, out);
    if (NavDialog *dialog = out ? navDialogOf(c.mem.read<uint32_t>(out)) : nullptr) dialog->reason = reason;
}
namespace {
// The alert, and the user's action: kNavUserActionSaveChanges (6), kNavUserActionDontSaveChanges (7) or cancel (1).
uint32_t runSaveChangesAlert(NavDialog *dialog) {
    if (getenv("B32_AUTO_OK")) return 7;
    __block uint32_t action = 1;
    b32::appkit::onMainThread(^{
        NSAlert *alert = [[[NSAlert alloc] init] autorelease];
        NSString *name = dialog->saveName.length ? [NSString stringWithFormat:@"the document “%@”", dialog->saveName] : @"this document";
        alert.messageText = dialog->message.length ? dialog->message : [NSString stringWithFormat:@"Do you want to save the changes you made in %@%@?",
                            name, dialog->reason == 2 ? @" before quitting" : @""];
        if (!dialog->message.length) alert.informativeText = @"Your changes will be lost if you don’t save them.";
        [alert addButtonWithTitle:@"Save"];
        [alert addButtonWithTitle:@"Cancel"].keyEquivalent = @"\033";
        [alert addButtonWithTitle:@"Don’t Save"];
        const NSModalResponse answer = [alert runModal];
        action = answer == NSAlertFirstButtonReturn ? 6 : answer == NSAlertThirdButtonReturn ? 7 : 1;
    });
    return action;
}
}  // namespace
// OSErr NavCompleteSave(const NavReplyRecord *, NavTranslationOptions): nothing is left to translate.
B32_THUNK(_NavCompleteSave) { c.ret(0); }
// OSErr FSLockRange, FSUnlockRange(SInt16 fork, UInt16 mode, SInt64 offset, UInt64 count, UInt64 *start): a range of a file kept from
// other programs. Nothing else has these files open.
B32_THUNK(_FSLockRange) { c.ret(0); }
B32_THUNK(_FSUnlockRange) { c.ret(0); }
// OSStatus NavDialogRun(NavDialogRef): under B32_AUTO_OK an open dialog is cancelled and a save goes to the program's
// folder under the dialog's file name. B32_AUTO_OPEN=PATH, for test runs, answers an open dialog with that file (a
// relative path from the folder the dialog starts in); scripted clicks do not reach the open panel, which macOS shows
// from another process.
static void runNavDialog(Call &c, GuestAddr handle, NavDialog *dialog);
// A dialog that is a sheet (kWindowModalityWindowModal, 3) runs on after the call has returned, and the program has the answer from its event procedure. Beyond Compare clears its
// note of the answer after the call, and waited for one that had come before it.
B32_THUNK(_NavDialogRun) {
    GuestAddr handle = c.args.ptr();
    NavDialog *dialog = navDialogOf(handle);
    if (!dialog) return c.ret(uint32_t(int32_t(-50)));
    if (dialog->modality != 3 || !dialog->eventProc) return runNavDialog(c, handle, dialog);
    CFRunLoopPerformBlock(CFRunLoopGetMain(), kCFRunLoopCommonModes, ^{
        NavDialog *still = navDialogOf(handle);
        if (!still) return;
        Runtime &rt = b32::objc::Bridge::shared()->runtime();
        Cpu &cpu = Runtime::threadCpu();
        const uint32_t result = cpu.result();
        Call later{rt, cpu, rt.mem(), rt.heap(), Args(cpu), "NavDialogRun"};
        runNavDialog(later, handle, still);
        cpu.setResult(result);
        // The program can be waiting for an event before it looks at the answer, and a closing sheet brought some: the mouse where it is.
        NSWindow *front = nil;
        for (NSWindow *each in NSApp.orderedWindows)
            if (each.visible && !front) front = each;
        if (front)
            [NSApp postEvent:[NSEvent mouseEventWithType:NSEventTypeMouseMoved location:[front convertPointFromScreen:NSEvent.mouseLocation] modifierFlags:0
                                                timestamp:NSProcessInfo.processInfo.systemUptime windowNumber:front.windowNumber context:nil eventNumber:0 clickCount:0 pressure:0]
                     atStart:NO];
    });
    CFRunLoopWakeUp(CFRunLoopGetMain());
    c.ret(0);
}
static void runNavDialog(Call &c, GuestAddr handle, NavDialog *dialog) {
    bool save = dialog->kind == NavKind::putFile;
    const char *autoOpen = getenv("B32_AUTO_OPEN");
    uint32_t action = 0;
    // The program's event procedure, called as Navigation Services called it: kNavCBStart (2) before the panel, and after it kNavCBNewLocation (5) with the folder and
    // kNavCBSelectEntry (7) with the files, each as an AEDesc, then kNavCBAccept (9) or kNavCBCancel (10), kNavCBUserAction (12) and kNavCBTerminate (3). Qt 4 has its
    // files from 7 and closes its dialog on 9 (Kid3).
    auto tell = [&](uint32_t message, GuestAddr parameter = 0) {
        if (!dialog->eventProc) return;
        GuestAddr record = c.heap.calloc(1, kNavCBRecSize);
        c.mem.write<uint32_t>(record + 2, handle);
        c.mem.write<uint32_t>(record + 26, parameter);
        c.mem.write<uint32_t>(record + 32, message == 12 ? dialog->action : 0);
        c.cpu.call(dialog->eventProc, {message, record, dialog->user});
        c.heap.free(record);
    };
    if (getenv("B32_TRACE_FILES")) log("NavDialogRun: event procedure 0x%08x, data 0x%08x", dialog->eventProc, dialog->user);
    dialog->started = true;
    tell(2);
    if (dialog->kind == NavKind::askSave) {
        action = runSaveChangesAlert(dialog);
    } else if (autoOpen && *autoOpen && !save) {
        std::string path = autoOpen;
        if (path[0] != '/' && !dialog->location.empty()) path = dialog->location + "/" + path;
        dialog->chosen = {path};
    } else if (getenv("B32_AUTO_OK")) {
        dialog->chosen.clear();
        if (save) dialog->chosen.push_back(programFolder() + "/" + (dialog->saveName.length ? std::string(dialog->saveName.UTF8String) : std::string("untitled")));
    } else {
        dialog->chosen = runNavPanel(dialog);
    }
    if (dialog->kind == NavKind::askSave) dialog->action = action;
    else if (dialog->chosen.empty()) dialog->action = 1;  // kNavUserActionCancel
    else if (save) dialog->action = 3;                // kNavUserActionSaveAs
    else if (dialog->kind == NavKind::getFile) dialog->action = 2;  // kNavUserActionOpen
    else dialog->action = 4;                          // kNavUserActionChoose
    if (save && !dialog->chosen.empty()) dialog->saveName = @(dialog->chosen[0].c_str()).lastPathComponent;
    if (dialog->kind == NavKind::askSave) log("NavDialogRun: unsaved changes, action %u", dialog->action);
    else log("NavDialogRun: %s", dialog->chosen.empty() ? "cancelled" : dialog->chosen[0].c_str());
    if (!dialog->chosen.empty() && dialog->kind != NavKind::askSave && dialog->eventProc) {
        FSRef folder;
        const std::string path = parentOf(dialog->chosen[0]);
        if (FSPathMakeRef(reinterpret_cast<const uint8_t *>(path.c_str()), &folder, nullptr) == noErr) {
            GuestAddr desc = c.heap.calloc(1, 8), ref = c.heap.calloc(1, sizeof folder);
            c.mem.copyIn(ref, &folder, sizeof folder);
            c.cpu.call(c.rt.thunks().stubFor("_AECreateDesc"), {uint32_t('fsrf'), ref, uint32_t(sizeof folder), desc});
            tell(5, desc);
            c.cpu.call(c.rt.thunks().stubFor("_AEDisposeDesc"), {desc});
            c.heap.free(ref), c.heap.free(desc);
        }
        if (!save) {
            GuestAddr reply = c.heap.calloc(1, kNavReplySize);
            finishNavReply(c, reply, dialog->chosen, false);
            tell(7, reply + kNavSelection);  // the files stay in memory, as those of a reply do
        }
    }
    if (dialog->kind != NavKind::askSave) tell(dialog->chosen.empty() ? 10 : 9);
    tell(12);
    tell(3);
    c.ret(0);
}
// NavUserAction NavDialogGetUserAction(NavDialogRef)
B32_THUNK(_NavDialogGetUserAction) {
    NavDialog *dialog = navDialogOf(c.args.ptr());
    c.ret(dialog ? dialog->action : 0);
}
// OSStatus NavDialogGetReply(NavDialogRef, NavReplyRecord *): version 1; userCanceledErr after a cancel.
B32_THUNK(_NavDialogGetReply) {
    NavDialog *dialog = navDialogOf(c.args.ptr());
    GuestAddr reply = c.args.ptr();
    if (!dialog || !reply) return c.ret(uint32_t(int32_t(-50)));
    if (dialog->chosen.empty()) {
        finishNavReply(c, reply, std::vector<std::string>(), false);
        return c.ret(uint32_t(int32_t(-128)));
    }
    if (dialog->kind == NavKind::putFile) {
        std::string path = dialog->chosen[0];
        struct stat st{};
        bool exists = ::stat(path.c_str(), &st) == 0;
        finishNavReply(c, reply, std::string(@(path.c_str()).stringByDeletingLastPathComponent.fileSystemRepresentation), exists);
        c.mem.write<uint32_t>(reply + 24, c.rt.bridge().toGuest(@(path.c_str()).lastPathComponent));
    } else {
        finishNavReply(c, reply, dialog->chosen, false);
    }
    c.mem.write<uint16_t>(reply, 1);
    c.ret(0);
}
// CFStringRef NavDialogGetSaveFileName(NavDialogRef)
B32_THUNK(_NavDialogGetSaveFileName) {
    NavDialog *dialog = navDialogOf(c.args.ptr());
    c.ret(dialog && dialog->saveName ? c.rt.bridge().toGuest(dialog->saveName) : 0);
}
// OSStatus NavDialogSetSaveFileName(NavDialogRef, CFStringRef)
B32_THUNK(_NavDialogSetSaveFileName) {
    NavDialog *dialog = navDialogOf(c.args.ptr());
    id text = c.rt.bridge().toHost(c.args.ptr());
    if (dialog && [text isKindOfClass:[NSString class]]) dialog->saveName = [text copy];
    c.ret(0);
}
// OSStatus NavDialogSetFilterTypeIdentifiers(NavDialogRef, CFArrayRef): the kinds of file an open dialog lets through, as uniform type identifiers (10.5's Navigation.h).
// REALbasic 2010's programs look it up by its name and stop without it (HDRtist).
B32_THUNK(_NavDialogSetFilterTypeIdentifiers) {
    NavDialog *dialog = navDialogOf(c.args.ptr());
    id list = c.rt.bridge().toHost(c.args.ptr());
    if (!dialog) return c.ret(uint32_t(int32_t(-50)));
    dialog->types = [NSMutableArray new];
    if ([list isKindOfClass:NSArray.class])
        for (id name in (NSArray *)list)
            if ([name isKindOfClass:NSString.class]) [dialog->types addObject:name];
    c.ret(0);
}
// void NavDialogDispose(NavDialogRef)
B32_THUNK(_NavDialogDispose) {
    GuestAddr handle = c.args.ptr();
    NavDialog *dialog = nullptr;
    {
        std::lock_guard guard(navDialogsLock);
        if (auto it = navDialogs.find(handle); it != navDialogs.end()) dialog = it->second, navDialogs.erase(it);
    }
    if (!dialog) return;
    delete dialog;
    c.heap.free(handle);
}
// WindowRef NavDialogGetWindow(NavDialogRef): no Carbon window stands for the panel.
B32_THUNK(_NavDialogGetWindow) { c.ret(0); }
// OSErr NavCustomControl(NavDialogRef, NavCustomControlMessage, void *): kNavCtlSetLocation (8) with an AEDesc of an
// FSRef ('fsrf') sets the folder the panel starts in (Qt 4's file dialogs: Kakuro Nichiyou's Puzzles folder).
// kNavCtlSelectCustomType (21) with a NavMenuItemSpec chooses an item of the dialog's menu of types, and the program is
// sent kNavCBPopupMenuSelect (8) with it, as when the user does. The other messages are accepted and ignored.
B32_THUNK(_NavCustomControl) {
    GuestAddr handle = c.args.ptr();
    uint32_t message = c.args.u32();
    GuestAddr parms = c.args.ptr();
    NavDialog *dialog = navDialogOf(handle);
    if (dialog && message == 8 && parms && c.mem.read<uint32_t>(parms) == 'fsrf') {
        GuestAddr data = c.mem.read<uint32_t>(parms + 4);
        GuestAddr ref = data ? c.mem.read<uint32_t>(data) : 0;
        char path[PATH_MAX];
        if (ref && FSRefMakePath(fsRef(c, ref), reinterpret_cast<uint8_t *>(path), sizeof path) == noErr) dialog->location = path;
    }
    if (dialog && message == 21 && parms && dialog->eventProc && dialog->started) {
        GuestAddr record = c.heap.calloc(1, kNavCBRecSize);
        c.mem.write<uint32_t>(record + 2, handle);
        c.mem.write<uint32_t>(record + 26, parms);
        c.cpu.call(dialog->eventProc, {8, record, dialog->user});
        c.heap.free(record);
    }
    c.ret(0);
}
// UInt32 NavLibraryVersion(void): 3.0.
B32_THUNK(_NavLibraryVersion) { c.ret(0x03008000u); }
// Boolean NavServicesAvailable(void)
B32_THUNK(_NavServicesAvailable) { c.ret(1); }
#if defined(B32_GUEST_PPC)
void b32::pefFileSpec(Runtime &rt, Cpu &cpu, GuestAddr spec, const std::string &path) {
    Call c{rt, cpu, rt.mem(), rt.heap(), Args(cpu), "CFragInitBlock"};
    writeSpec(c, spec, path);
}
#endif
namespace {

int32_t errnoStatus() { return errno == ENOENT ? kFnfErr : errno == EEXIST ? kDupFNErr : kIoErr; }

// Reference numbers are small: the host descriptor, as guests store them in shorts.
void fileRead(Call &c, bool write) {
    int fd = int16_t(c.args.u32());
    GuestAddr countAddr = c.args.ptr(), buffer = c.args.ptr();
    uint32_t wanted = c.mem.read<uint32_t>(countAddr);
    ssize_t done = write ? ::write(fd, c.mem.ptr<void>(buffer), wanted) : ::read(fd, c.mem.ptr<void>(buffer), wanted);
    c.mem.write<uint32_t>(countAddr, done > 0 ? uint32_t(done) : 0);
    c.ret(uint32_t(done < 0 ? kIoErr : (!write && uint32_t(done) < wanted) ? kEofErr : kNoErr));
}
}  // namespace

// Mounted volumes are numbered from 1 and addressed as -index: the first is the
// boot volume. Pseudo and system mounts aren't shown, as the Finder doesn't show them.
// The host has volume reference numbers of its own (-100 on), which its FSRefs carry in
// their first bytes and games crack out; those resolve here too.
namespace {
struct Volume {
    std::string mount, name;
    int16_t hostRef = 0;
};
std::vector<Volume> listVolumes();
// The volumes, asked of the host at most every two seconds: a game asks on every catalog call, and the host's
// answer takes a while.
std::vector<Volume> mountedVolumes() {
    static std::mutex lock;
    static std::vector<Volume> cached;
    static std::chrono::steady_clock::time_point asked;
    std::lock_guard guard(lock);
    auto now = std::chrono::steady_clock::now();
    if (cached.empty() || now - asked > std::chrono::seconds(2)) {
        cached = listVolumes();
        asked = now;
    }
    return cached;
}
// The start-up disk, the host's volumes in /Volumes, and the folders B32_VOLUMES names as volumes of their own
// ("Name=/folder;Name2=/folder2": a copy of a game's CD, Zoombinis Mountain Rescue's "Zoombini2").
std::vector<Volume> listVolumes() {
    std::vector<Volume> list = {{"/", "Macintosh HD", 0}};
    if (const char *extra = getenv("B32_VOLUMES")) {
        std::string rest = extra;
        while (!rest.empty()) {
            size_t end = rest.find(';');
            std::string item = rest.substr(0, end);
            size_t equals = item.find('=');
            if (equals != std::string::npos && equals > 0) {
                std::string folder = item.substr(equals + 1);
                char real[PATH_MAX];
                if (realpath(folder.c_str(), real)) folder = real;
                list.push_back({folder, item.substr(0, equals), 0});
            }
            if (end == std::string::npos) break;
            rest = rest.substr(end + 1);
        }
    }
    struct statfs *mounts = nullptr;
    int count = ::getmntinfo(&mounts, MNT_NOWAIT);
    for (int i = 0; i < count; i++) {
        std::string path = mounts[i].f_mntonname;
        if (path.rfind("/Volumes/", 0) == 0 && path.find("TimeMachine") == std::string::npos) list.push_back({path, leafOf(path), 0});
    }
    for (ItemCount i = 1;; i++) {
        FSVolumeRefNum ref = 0;
        HFSUniStr255 name;
        FSRef root;
        if (FSGetVolumeInfo(kFSInvalidVolumeRefNum, i, &ref, kFSVolInfoNone, nullptr, &name, &root) != noErr) break;
        char path[PATH_MAX] = "";
        if (FSRefMakePath(&root, reinterpret_cast<uint8_t *>(path), sizeof path) != noErr) continue;
        for (Volume &v : list)
            if (v.mount == path) {
                v.hostRef = ref;
                NSString *own = [NSString stringWithCharacters:name.unicode length:name.length];
                if (own.length) v.name = own.fileSystemRepresentation;  // the volume's own name beats the mount point's leaf
            }
    }
    return list;
}
// Where a volume reference points: ours is -1.. as ioVRefNum hands it out; the host's
// own is -100.. as its FSRefs carry it.
int positionOf(const std::vector<Volume> &volumes, int16_t index, int16_t reference) {
    if (index > 0) return index - 1;
    if (reference >= 0) return 0;
    if (size_t(-reference) <= volumes.size()) return -reference - 1;
    for (size_t i = 0; i < volumes.size(); i++)
        if (volumes[i].hostRef == reference) return int(i);
    return -1;
}
// Where a Mac volume named in a full path is: a mounted volume of that name, else a folder of that name beside the
// program or beside its app (a copy of a game's CD: Zoombinis Mountain Rescue reads "Zoombini2:bmp:..."), else the
// root, as names of the start-up disk. The name is compared without regard to case, as HFS compares names: ClueFinders
// Mystery Mansion reads "Cluefinder's Arcade:..." from its CD named "ClueFinder's Arcade", and was sent to the root.
std::string volumeRoot(const std::string &name) {
    NSString *wanted = @(name.c_str());
    for (const Volume &v : mountedVolumes())
        if (v.mount != "/" && (v.name == name || (wanted && [@(v.name.c_str()) caseInsensitiveCompare:wanted] == NSOrderedSame)))
            return v.mount;
    NSString *bundle = NSBundle.mainBundle.bundlePath;
    for (NSString *dir in @[@(b32::appkit::guestProgramFolder().c_str()), bundle.stringByDeletingLastPathComponent]) {
        std::string candidate = std::string(dir.fileSystemRepresentation) + "/" + name;
        if (isDirectory(candidate)) return candidate;
    }
    return "/";
}
// The number of the disk a file is on, as PBHGetVInfo gives it: that of the longest mount point its path is under, -1 for the start-up disk.
int16_t volumeOf(const std::string &path) {
    const std::vector<Volume> volumes = mountedVolumes();
    size_t best = 0;
    for (size_t i = 1; i < volumes.size(); i++) {
        const std::string &mount = volumes[i].mount;
        const bool under = path.compare(0, mount.size(), mount) == 0 && (path.size() == mount.size() || path[mount.size()] == '/');
        if (under && (best == 0 || mount.size() > volumes[best].mount.size())) best = i;
    }
    return int16_t(-int(best) - 1);
}
bool isVolumeRoot(const std::string &path) {
    if (path == "/") return true;
    for (const Volume &v : mountedVolumes())
        if (v.mount == path) return true;
    return false;
}
}  // namespace

namespace {
int32_t directoryOn(int16_t volume, int32_t dir);
void writeCatalogInfo(Call &c, GuestAddr info, const std::string &path, const struct stat &st);
NSArray<NSString *> *listing(const char *path);
NSArray<NSString *> *itemsOf(const char *path);
}

namespace {
// The names in a folder that the File Manager can make an item of: not a link to something missing, and not /dev. REALbasic took no
// item for the end of its program (JuhOS X, at the start-up disk's .VolumeIcon.icns).
NSArray<NSString *> *itemsOf(const char *path) {
    NSArray<NSString *> *names = [NSFileManager.defaultManager contentsOfDirectoryAtPath:@(path) error:nil] ?: @[];
    NSMutableSet<NSString *> *left = nil;
    if (!std::strcmp(path, "/")) left = [NSMutableSet setWithObject:@"dev"];
    if (DIR *folder = ::opendir(path)) {
        while (const dirent *entry = ::readdir(folder)) {
            struct stat st;
            if (!isCompanionFile(::dirfd(folder), entry->d_name) && (entry->d_type != DT_LNK || ::fstatat(::dirfd(folder), entry->d_name, &st, 0) == 0)) continue;
            if (!left) left = [NSMutableSet set];
            if (NSString *name = @(entry->d_name)) [left addObject:name];
        }
        ::closedir(folder);
    }
    if (!left) return names;
    return [names filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(NSString *name, NSDictionary *) { return ![left containsObject:name]; }]];
}
// A folder's entries as a walk by index sees them (1, 2, 3...): listed when a walk starts (index 1, or `fresh`) and
// kept, so the order holds through the walk and the folder isn't listed again for every item. Kept for each folder,
// not only the last: a walk that goes down into each subfolder and back (Subway Scramble's Xtras at start) listed
// the parent again for every entry, 14 seconds of its start. The 64 folders used last are kept.
NSArray *folderListing(const std::string &path, bool fresh) {
    static std::mutex lock;
    static std::list<std::pair<std::string, NSArray *>> kept;
    std::lock_guard guard(lock);
    for (auto it = kept.begin(); it != kept.end(); ++it) {
        if (it->first != path) continue;
        if (fresh) {
            [it->second release];
            kept.erase(it);
            break;
        }
        kept.splice(kept.begin(), kept, it);
        return [[it->second retain] autorelease];
    }
    NSArray *entries = [itemsOf(path.c_str()) retain];
    kept.emplace_front(path, entries);
    while (kept.size() > 64) {
        [kept.back().second release];
        kept.pop_back();
    }
    return [[entries retain] autorelease];
}
}  // namespace

// OSErr PBGetCatInfoSync(CInfoPBRec *): ioNamePtr 18, ioVRefNum 22, ioFDirIndex 28,
// ioFlAttrib 30, ioDrDirID 48, ioDrParID 100. An index of -1 asks about the
// directory itself; 0 about the named item.
B32_THUNK(_PBGetCatInfoSync) {
    GuestAddr pb = c.args.ptr();
    // The result goes in ioResult (16) too, which callers read instead (Miles walks its folder until it is set).
    auto finish = [&](int16_t result) {
        c.mem.write<int16_t>(pb + 16, result);
        c.ret(uint32_t(int32_t(result)));
    };
    GuestAddr namePtr = c.mem.read<uint32_t>(pb + 18);
    if (namePtr && !c.mem.isMapped(namePtr)) namePtr = 0;  // nothing to read or write there
    int16_t index = c.mem.read<int16_t>(pb + 28);
    int32_t dir = directoryOn(c.mem.read<int16_t>(pb + 22), c.mem.read<int32_t>(pb + 48));
    // The name is read only when asking by name (index 0); by index it is only written, the buffer's old contents
    // being anything at all.
    std::string path = index != 0 || !namePtr ? pathForId(dir) : resolve(dir, pascalString(c, namePtr));
    if (index > 0) {
        NSArray *entries = folderListing(path, index == 1);
        if (size_t(index) > entries.count) return finish(int16_t(kFnfErr));
        path = (path == "/" ? "" : path) + "/" + [entries[size_t(index) - 1] fileSystemRepresentation];
    }
    static const bool trace = getenv("B32_TRACE_FILES") != nullptr;
    if (trace) log("PBGetCatInfoSync(%s, index %d; volume %d, folder %d)", path.c_str(), index, c.mem.read<int16_t>(pb + 22), c.mem.read<int32_t>(pb + 48));
    if (!exists(path)) return finish(int16_t(kFnfErr));
    if (namePtr) writePascal(c, namePtr, path == "/" ? "Macintosh HD" : classicName(path));
    c.mem.write<int16_t>(pb + 22, volumeOf(path));
    bool directory = isDirectory(path);
    c.mem.write<uint8_t>(pb + 30, directory ? 0x10 : 0);
    if (directory) c.mem.write<int32_t>(pb + 48, idForPath(path));
    // DirInfo: ioDrNmFls 52, how many items the folder holds (a walk goes from 1 to it: Zoombinis Mountain Rescue).
    // HFileInfo: ioFlFndrInfo 32 (type, creator, flags...), ioFlLgLen 54 and ioFlPyLen 58 (the data fork),
    // ioFlRLgLen 64 and ioFlRPyLen 68 (the resource fork), ioFlCrDat 72 and ioFlMdDat 76 (seconds since 1904).
    struct stat st{};
    ::stat(path.c_str(), &st);
    if (directory) {
        NSArray *entries = folderListing(path, true);
        c.mem.write<uint16_t>(pb + 52, uint16_t(std::min<NSUInteger>(entries.count, 0xFFFF)));
    } else {
        uint8_t finder[32] = {};
        bool known = finderInfoOf(path, finder);
        if (known) c.mem.copyIn(pb + 32, finder, 16);
        if (trace) log("  type '%.4s', creator '%.4s'%s", reinterpret_cast<char *>(finder), reinterpret_cast<char *>(finder + 4), known ? "" : " (no Finder info)");
        ssize_t rsrc = resourceForkSize(path);
        c.mem.write<uint32_t>(pb + 54, uint32_t(st.st_size));
        c.mem.write<uint32_t>(pb + 58, uint32_t((st.st_size + 511) & ~off_t(511)));
        c.mem.write<uint32_t>(pb + 64, rsrc > 0 ? uint32_t(rsrc) : 0);
        c.mem.write<uint32_t>(pb + 68, rsrc > 0 ? uint32_t((rsrc + 511) & ~ssize_t(511)) : 0);
    }
    c.mem.write<uint32_t>(pb + 72, uint32_t(st.st_birthtimespec.tv_sec + 2082844800));
    c.mem.write<uint32_t>(pb + 76, uint32_t(st.st_mtimespec.tv_sec + 2082844800));
    c.mem.write<int32_t>(pb + 100, isVolumeRoot(path) ? kRootParent : idForPath(parentOf(path)));
    finish(0);
}

namespace {
// The default volume and directory HSetVol (or PBHSetVol) sets, as the pair the caller gave:
// the ids are this file's (idForPath), which FSGetCatalogInfo below hands out,
// so what went in comes back out.
std::mutex defaultDirLock;
int16_t defaultDirVolume = -1;
int32_t defaultDirId = kRootDir;
std::string defaultDirName;
bool defaultDirSet = false;

// Before a program sets a default directory, Mac OS X's is the folder of a bundled program's executable
// (Contents/MacOS), which programs reach their Resources from as "::Resources" (Nanosaur 2). Here that is
// the wrapped bundle's Contents/MacOS, where the program's link is (or B32Guest/MacOS, in an older wrapper).
int32_t programFolderId() {
    std::string folder = b32::appkit::guestProgramFolder();
    return isDirectory(folder) ? idForPath(folder) : kRootDir;
}

// Whether a directory ID is one of this file's (idForPath), which is all a program can have been given.
bool knownDirectory(int32_t dir) { return dir == 0 || (dir >= kRootParent && size_t(dir) < directories.size()); }

void setDefaultDirectory(int16_t volume, int32_t dir) {
    std::lock_guard guard(defaultDirLock);
    defaultDirVolume = volume;
    defaultDirId = dir;
    defaultDirSet = true;
    std::string path = pathForId(dir);
    defaultDirName = path == "/" ? std::string() : leafOf(path);
}

// A directory ID within a volume: 2 (or 0) is that volume's root. Volume 0 and directory 0 name the
// default directory, once a program has set one (Nanosaur 2 opens "::Resources:DataFiles" from it).
int32_t directoryOn(int16_t volume, int32_t dir) {
    if (volume == 0 && dir == 0) {
        std::lock_guard guard(defaultDirLock);
        return defaultDirSet ? defaultDirId : programFolderId();
    }
    if ((dir != kRootDir && dir != 0) || volume >= 0) return dir;
    std::vector<Volume> volumes = mountedVolumes();
    int position = positionOf(volumes, 0, volume);
    return position >= 0 && size_t(position) < volumes.size() ? idForPath(volumes[position].mount) : dir;
}
}  // namespace

// OSErr FSGetCatalogInfo(const FSRef *ref, FSCatalogInfoBitmap whichInfo, FSCatalogInfo *catalogInfo,
//                        HFSUniStr255 *outName, FSSpec *outSpec, FSRef *parentRef): explicit, so the
// node and parent IDs are this file's, which the classic calls (HSetVol, FSpMakeFSRef) resolve.
// The rest of the record comes from stat: dates as seconds since 1904, sizes and permissions;
// what stat has no word for (finder info, sharing) stays zero.
B32_THUNK(_FSGetCatalogInfo) {
    GuestAddr ref = c.args.ptr();
    uint32_t which = c.args.u32();
    GuestAddr info = c.args.ptr(), outName = c.args.ptr(), outSpec = c.args.ptr(), parentRef = c.args.ptr();
    char path[PATH_MAX] = "";
    if (FSRefMakePath(fsRef(c, ref), reinterpret_cast<uint8_t *>(path), sizeof path) != noErr || !exists(path)) {
        c.ret(uint32_t(kFnfErr));
        return;
    }
    struct stat st;
    ::stat(path, &st);
    writeCatalogInfo(c, info, path, st);  // every field, whatever `which` asks for: the rest are harmless
    // The valence when it is asked for (kFSCatInfoValence), from a listing, as an index into the folder counts its items. The file
    // system's own count has the ._ files of a drive that is not a Mac's (exFAT), which no listing here shows: REALbasic counted
    // three plug-ins and their ._ files as six and stopped at the fourth (Illumination Software Creator).
    if (info && (which & 0x2000) && S_ISDIR(st.st_mode)) c.mem.write<uint32_t>(info + 136, uint32_t(listing(path).count));
    if (outName) {
        NSString *leaf = std::strcmp(path, "/") ? @(leafOf(path).c_str()) : @"Macintosh HD";
        NSUInteger length = MIN(leaf.length, NSUInteger(255));
        c.mem.write<uint16_t>(outName, uint16_t(length));
        std::vector<UniChar> characters(length);
        [leaf getCharacters:characters.data() range:NSMakeRange(0, length)];
        c.mem.writeArray<UniChar>(outName + 2, characters.data(), length);
    }
    if (parentRef) {
        FSRef parent;
        std::string up = parentOf(path);
        if (FSPathMakeRef(reinterpret_cast<const uint8_t *>(up.c_str()), &parent, nullptr) == noErr)
            c.mem.copyIn(parentRef, &parent, sizeof parent);
    }
    if (outSpec) writeSpec(c, outSpec, path);
    c.ret(0);
}

// FSIterator: this file's directory table does the walking, so what it hands out
// (ids, specs) matches the rest; the host's iterator would give the host's CNIDs.
namespace {
struct DirectoryIterator {
    std::string base;                  // the directory it walks
    std::vector<std::string> entries;  // leaf names, from the moment it opened
    size_t position = 0;
};
std::mutex directoryIteratorLock;
std::unordered_map<uint32_t, DirectoryIterator> directoryIterators;
uint32_t nextDirectoryIterator = 0x30000000;

// A 32-bit program's FSCatalogInfo, 144 bytes with 2-byte packing: nodeFlags 0, volume 2, parentDirID 4,
// nodeID 8, sharingFlags 12, userPrivileges 13, then five UTCDateTimes (create 16, content change 24,
// attribute change 32, access 40, backup 48), permissions 56 (user, group, a reserved byte, userAccess,
// mode, and a reserved word), finderInfo 72, extFinderInfo 88, the data fork's logical and physical sizes
// 104 and 112, the resource fork's 120 and 128, valence 136, textEncodingHint 140. (The host's own is four
// bytes longer from the permissions on, which hold a pointer there.)
constexpr uint32_t kCatalogInfoSize = 144;
// The names in a folder. An automount map's folder (/home, an empty one on most Macs) has none here: to open it is access to
// a network volume for macOS, which asks the user first, and Amaya's file pane, which looks into each folder of the disk,
// stood in open() until the answer.
NSArray<NSString *> *listing(const char *path) {
    struct statfs fs;
    if (::statfs(path, &fs) == 0 && std::strcmp(fs.f_fstypename, "autofs") == 0) return @[];
    return itemsOf(path);
}
void writeCatalogInfo(Call &c, GuestAddr info, const std::string &path, const struct stat &st) {
    if (!info) return;
    bool directory = S_ISDIR(st.st_mode);
    for (uint32_t i = 0; i < kCatalogInfoSize; i += 4) c.mem.write<uint32_t>(info + i, 0);
    // The Finder info, in the program's byte order: a file's type and creator or a folder's window, then the flags and the rest. It was left as the memory was before 30
    // December 2026, and Qt 4 took a file for a hidden one by the chance bit kIsInvisible (0x4000) of the flags (Kid3 listed no file).
    uint8_t finder[32];
    finderInfoOf(path, finder);
    auto half = [&](int i) { return uint16_t(finder[i] << 8 | finder[i + 1]); };
    if (st.st_flags & UF_HIDDEN) finder[8] |= 0x40;
    if (directory) {
        for (int i = 0; i < 8; i += 2) c.mem.write<uint16_t>(info + 72 + uint32_t(i), half(i));
    } else {
        for (int i = 0; i < 8; i += 4) c.mem.write<uint32_t>(info + 72 + uint32_t(i), uint32_t(half(i)) << 16 | half(i + 2));
    }
    for (int i = 8; i < 28; i += 2) c.mem.write<uint16_t>(info + 72 + uint32_t(i), half(i));
    c.mem.write<uint32_t>(info + 72 + 28, uint32_t(half(28)) << 16 | half(30));
    c.mem.write<uint16_t>(info + 0, directory ? 0x10 : 0);  // kFSNodeIsDirectoryMask
    c.mem.write<int16_t>(info + 2, volumeOf(path));  // HDRtist finds a photo's disk by it, among the disks from the last to the first
    c.mem.write<int32_t>(info + 4, isVolumeRoot(path) ? kRootParent : idForPath(parentOf(path)));
    c.mem.write<int32_t>(info + 8, idForPath(path));
    auto date = [&](uint32_t at, time_t when) {  // UTCDateTime: high then low half of seconds since 1904, then a fraction
        uint64_t seconds = uint64_t(when) + 2082844800;
        c.mem.write<uint16_t>(info + at, uint16_t(seconds >> 32));
        c.mem.write<uint32_t>(info + at + 2, uint32_t(seconds));
        c.mem.write<uint16_t>(info + at + 6, 0);
    };
    date(16, st.st_birthtimespec.tv_sec);
    date(24, st.st_mtimespec.tv_sec);
    date(32, st.st_ctimespec.tv_sec);
    date(40, st.st_atimespec.tv_sec);
    c.mem.write<uint32_t>(info + 56, st.st_uid);
    c.mem.write<uint32_t>(info + 60, st.st_gid);
    c.mem.write<uint8_t>(info + 65, 0);  // userAccess
    c.mem.write<uint16_t>(info + 66, uint16_t(st.st_mode));
    if (directory) {
        // valence: how many items it holds, from the file system's count. Listing the folder for it opened each folder of a
        // listing, /home among them (see listing below).
        struct attrlist wanted = {};
        wanted.bitmapcount = ATTR_BIT_MAP_COUNT;
        wanted.dirattr = ATTR_DIR_ENTRYCOUNT;
        struct {
            uint32_t length, entries;
        } counted = {};
        if (::getattrlist(path.c_str(), &wanted, &counted, sizeof counted, 0) != 0) counted.entries = 0;
        c.mem.write<uint32_t>(info + 136, counted.entries);
    } else {
        c.mem.write<uint64_t>(info + 104, uint64_t(st.st_size));
        c.mem.write<uint64_t>(info + 112, uint64_t(st.st_blocks) * 512);
    }
}
}  // namespace

// OSErr FSOpenIterator(const FSRef *container, FSIteratorFlags, FSIterator *out)
B32_THUNK(_FSOpenIterator) {
    GuestAddr container = c.args.ptr();
    c.args.u32();
    GuestAddr out = c.args.ptr();
    char path[PATH_MAX] = "";
    if (FSRefMakePath(fsRef(c, container), reinterpret_cast<uint8_t *>(path), sizeof path) != noErr || !isDirectory(path)) {
        c.ret(uint32_t(kDirNFErr));
        return;
    }
    static const bool trace = getenv("B32_TRACE_FILES") != nullptr;
    if (trace) log("FSOpenIterator(%s)", path);
    uint32_t handle;
    {
        std::lock_guard guard(directoryIteratorLock);
        handle = nextDirectoryIterator++;
        DirectoryIterator &it = directoryIterators[handle];
        it.base = path;
        it.position = 0;
        NSArray *entries = listing(path);
        it.entries.reserve(entries.count);
        for (NSString *entry in entries) it.entries.push_back(entry.fileSystemRepresentation);
    }
    if (out) c.mem.write<uint32_t>(out, handle);
    c.ret(0);
}
// OSErr FSCloseIterator(FSIterator)
B32_THUNK(_FSCloseIterator) {
    uint32_t handle = c.args.u32();
    std::lock_guard guard(directoryIteratorLock);
    if (directoryIterators.erase(handle) == 0) {
        c.ret(uint32_t(kParamErr));
        return;
    }
    c.ret(0);
}
// OSErr FSGetCatalogInfoBulk(FSIterator, ItemCount maximum, ItemCount *actual, Boolean *containerChanged,
//                            FSCatalogInfoBitmap, FSCatalogInfo[] infos, FSRef[] refs, FSSpec[] specs,
//                            HFSUniStr255[] names): one stride each — FSCatalogInfo 144, FSRef 80, FSSpec 70,
//                            HFSUniStr255 512. Past the last item the answer is errFSNoMoreItems, with
//                            however many there were, which is how callers stop.
B32_THUNK(_FSGetCatalogInfoBulk) {
    uint32_t handle = c.args.u32();
    uint32_t maximum = c.args.u32();
    GuestAddr actual = c.args.ptr(), changes = c.args.ptr();
    c.args.u32();  // whichInfo: the fields it asked for are the ones filled
    GuestAddr infos = c.args.ptr(), refs = c.args.ptr(), specs = c.args.ptr(), names = c.args.ptr();
    uint32_t count = 0;
    {
        std::lock_guard guard(directoryIteratorLock);
        auto found = directoryIterators.find(handle);
        if (found == directoryIterators.end()) {
            c.ret(uint32_t(kParamErr));
            return;
        }
        DirectoryIterator &it = found->second;
        for (; count < maximum && it.position < it.entries.size(); count++, it.position++) {
            const std::string &leaf = it.entries[it.position];
            std::string path = (it.base == "/" ? "" : it.base) + "/" + leaf;
            struct stat st = {};
            ::stat(path.c_str(), &st);
            writeCatalogInfo(c, infos ? infos + uint32_t(count) * kCatalogInfoSize : 0, path, st);
            if (names) {
                NSString *name = @(leaf.c_str());
                NSUInteger length = MIN(name.length, NSUInteger(255));
                GuestAddr out = names + uint32_t(count) * 512;
                c.mem.write<uint16_t>(out, uint16_t(length));
                std::vector<UniChar> characters(length);
                [name getCharacters:characters.data() range:NSMakeRange(0, length)];
                c.mem.writeArray<UniChar>(out + 2, characters.data(), length);
            }
            if (refs) {
                FSRef ref;
                if (FSPathMakeRef(reinterpret_cast<const uint8_t *>(path.c_str()), &ref, nullptr) == noErr)
                    c.mem.copyIn(refs + uint32_t(count) * 80, &ref, sizeof ref);
                else
                    c.mem.write<uint32_t>(refs + uint32_t(count) * 80, 0);
            }
            if (specs) writeSpec(c, specs + uint32_t(count) * 70, path);
        }
    }
    constexpr int32_t kNoMoreItems = -1417;
    if (changes) c.mem.write<uint8_t>(changes, 0);
    if (actual) c.mem.write<uint32_t>(actual, count);
    c.ret(uint32_t(count < maximum ? kNoMoreItems : kNoErr));
}

// OSErr FindFolder(vRefNum, folderType, createFolder, short *foundVRefNum, long *foundDirID)
B32_THUNK(_FindFolder) {
    int16_t domain = int16_t(c.args.u32());
    uint32_t type = c.args.u32();
    bool create = c.args.u32() & 0xff;
    GuestAddr vref = c.args.ptr(), dir = c.args.ptr();
    NSSearchPathDirectory which = NSApplicationSupportDirectory;
    switch (type) {
    case 'pref': which = NSLibraryDirectory; break;
    case 'desk': which = NSDesktopDirectory; break;
    case 'docs': which = NSDocumentDirectory; break;
    case 'cach': which = NSCachesDirectory; break;
    case 'asup': which = NSApplicationSupportDirectory; break;
    default: break;
    }
    NSString *path = NSSearchPathForDirectoriesInDomains(which, NSUserDomainMask, YES).firstObject;
    if (type == 'pref') path = [path stringByAppendingPathComponent:@"Preferences"];
    // B32_PREFERENCES=folder: the Preferences folder a test run gives the program instead of the user's, made if
    // missing, so runs start fresh and leave the user's own preferences alone (CrossCards counted every test run
    // as a launch toward its shareware reminder, which then came up in the middle of later runs).
    if (type == 'pref')
        if (const char *own = getenv("B32_PREFERENCES")) {
            path = @(own);
            create = true;
        }
    if (type == 'temp' || type == 'flnt') path = NSTemporaryDirectory();
    // kFrameworksFolderType, by domain: the system's (kSystemDomain, and kOnAppropriateDisk), the local, or the
    // user's. Unity 2.x's players find OpenAL.framework this way, and without it never opened their sound.
    if (type == 'fram') {
        path = domain == -32765 ? @"/Library/Frameworks"
               : domain == -32763 ? [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Frameworks"]
                                  : @"/System/Library/Frameworks";
    }
    if (create) [NSFileManager.defaultManager createDirectoryAtPath:path withIntermediateDirectories:YES attributes:nil error:nil];
    // A folder that isn't there, and wasn't asked for, isn't found.
    if (!isDirectory(path.fileSystemRepresentation)) {
        c.ret(uint32_t(kFnfErr));
        return;
    }
    if (vref) c.mem.write<int16_t>(vref, kVolume);
    if (dir) c.mem.write<int32_t>(dir, idForPath(path.fileSystemRepresentation));
    c.ret(0);
}

// OSErr FSMakeFSSpec(vRefNum, dirID, ConstStr255Param name, FSSpec *out)
B32_THUNK(_FSMakeFSSpec) {
    int16_t volume = int16_t(c.args.u32());
    int32_t dir = directoryOn(volume, c.args.i32());
    std::string name = pascalString(c, c.args.ptr());
    GuestAddr out = c.args.ptr();
    std::string path = resolve(dir, name);
    writeSpec(c, out, path);
    c.ret(uint32_t(exists(path) ? kNoErr : exists(parentOf(path)) ? kFnfErr : kDirNFErr));
}
// OSErr FSpOpenDF(spec, permission, short *ref)
B32_THUNK(_FSpOpenDF) {
    std::string path = specPath(c, c.args.ptr());
    int permission = c.args.u32() & 0xff;
    GuestAddr out = c.args.ptr();
    int flags = permission == 1 ? O_RDONLY : permission == 2 ? O_WRONLY : O_RDWR;
    int fd = ::open(path.c_str(), flags);
    if (fd < 0 && (flags & O_RDWR)) fd = ::open(path.c_str(), O_RDONLY);
    if (fd < 0) {
        c.ret(uint32_t(errnoStatus()));
        return;
    }
    c.mem.write<int16_t>(out, int16_t(fd));
    c.ret(0);
}
namespace {
// Opens a file's resource fork as a file of bytes (the reference number is the host descriptor); a negative OSErr
// on failure. A file with no resource fork has an empty one, which writing makes (O_CREAT on the named fork).
int openResourceFork(const char *call, const std::string &path, int permission) {
    std::string fork = forkPath(path);
    if (fork.empty()) fork = path + "/..namedfork/rsrc";
    int flags = permission == 1 ? O_RDONLY : permission == 2 ? O_WRONLY : O_RDWR;
    int fd = exists(path) ? ::open(fork.c_str(), flags | (flags == O_RDONLY ? 0 : O_CREAT), 0644) : -1;
    if (fd < 0 && (flags & O_RDWR) && exists(path)) fd = ::open(fork.c_str(), O_RDONLY);
    int status = fd < 0 ? (exists(path) ? errnoStatus() : int(kFnfErr)) : fd;
    static const bool trace = getenv("B32_TRACE_FILES") != nullptr;
    if (trace) log("%s(%s): %s = %d", call, path.c_str(), fork.c_str(), status);
    return status;
}
}  // namespace
// OSErr FSpOpenRF(spec, permission, short *ref): the resource fork as a file of bytes, the plain-file copy
// make-app.sh kept in B32Guest/Forks for a wrapped program's own files (Director's projector reads its Xtras'
// forks so).
B32_THUNK(_FSpOpenRF) {
    std::string path = specPath(c, c.args.ptr());
    int permission = c.args.u32() & 0xff;
    GuestAddr out = c.args.ptr();
    int fd = openResourceFork("FSpOpenRF", path, permission);
    if (fd < 0) return c.ret(uint32_t(fd));
    c.mem.write<int16_t>(out, int16_t(fd));
    c.ret(0);
}
// OSErr HOpenRF(short vRefNum, long dirID, ConstStr255Param name, SInt8 permission, short *ref): FSpOpenRF's fork
// by HOpenDF's arguments. Director's projectors (Super Sleuth, Street Cred) open their own resource fork so, and
// without it stopped at once with "could not write to a temporary file".
B32_THUNK(_HOpenRF) {
    int16_t volume = int16_t(c.args.u32());
    int32_t dir = directoryOn(volume, c.args.i32());
    std::string path = resolve(dir, pascalString(c, c.args.ptr()));
    int permission = c.args.u32() & 0xff;
    GuestAddr out = c.args.ptr();
    int fd = openResourceFork("HOpenRF", path, permission);
    if (fd < 0) return c.ret(uint32_t(fd));
    if (out) c.mem.write<int16_t>(out, int16_t(fd));
    c.ret(0);
}
namespace {
// Opens a file's data fork as the File Manager's reference number (the host descriptor), read-write falling back
// to read-only; a negative OSErr on failure.
int openDataFork(const std::string &path, int permission) {
    int flags = permission == 1 ? O_RDONLY : permission == 2 ? O_WRONLY : O_RDWR;
    int fd = ::open(path.c_str(), flags);
    if (fd < 0 && (flags & O_RDWR)) fd = ::open(path.c_str(), O_RDONLY);
    return fd < 0 ? errnoStatus() : fd;
}
}  // namespace
// OSErr HOpenDF(short vRefNum, long dirID, ConstStr255Param name, SInt8 permission, short *ref)
B32_THUNK(_HOpenDF) {
    int16_t volume = int16_t(c.args.u32());
    int32_t dir = directoryOn(volume, c.args.i32());
    std::string path = resolve(dir, pascalString(c, c.args.ptr()));
    int permission = c.args.u32() & 0xff;
    GuestAddr out = c.args.ptr();
    int fd = openDataFork(path, permission);
    static const bool trace = getenv("B32_TRACE_FILES") != nullptr;
    if (trace) log("HOpenDF(%s, %d) -> %d", path.c_str(), permission, fd);
    if (fd < 0) return c.ret(uint32_t(fd));
    if (out) c.mem.write<int16_t>(out, int16_t(fd));
    c.ret(0);
}
// OSErr HOpen(...): HOpenDF's arguments; the data fork.
B32_THUNK(_HOpen) { thunk__HOpenDF(c); }
// OSErr HGetFInfo(short vRefNum, long dirID, ConstStr255Param name, FInfo *), HSetFInfo(..., const FInfo *): the
// first 16 bytes of the file's Finder info (fdType, fdCreator, fdFlags, fdLocation, fdFldr), as stored
// (big-endian).
B32_THUNK(_HGetFInfo) {
    int16_t volume = int16_t(c.args.u32());
    int32_t dir = directoryOn(volume, c.args.i32());
    std::string path = resolve(dir, pascalString(c, c.args.ptr()));
    GuestAddr out = c.args.ptr();
    struct stat st{};
    if (::stat(path.c_str(), &st) != 0) return c.ret(uint32_t(kFnfErr));
    uint8_t finder[32] = {};
    finderInfoOf(path, finder);
    if (out) c.mem.copyIn(out, finder, 16);
    c.ret(0);
}
// OSStatus LSCopyItemInfoForRef(const FSRef *, LSRequestedInfo, LSItemInfoRecord *): LSItemInfoRecord (LSInfo.h) is
// flags 0, filetype 4, creator 8, extension 12 (a CFString the caller releases), iconFileName 16, kindID 20. The
// flags asked for (kLSRequestBasicFlagsOnly 4, AppTypeFlags 8, AllFlags 0x10): plain file 1, package 2, application
// 4, container 8, symlink 0x20 (with alias file 0x10), invisible 0x40 (a name with a dot first), native application
// 0x80; the type and creator (TypeCreator 2) from the Finder info; the extension (Extension 1).
namespace {
void copyItemInfo(Call &c, const char *path, uint32_t wanted, GuestAddr out) {
    struct stat st{}, lst{};
    if (::stat(path, &st) != 0) return c.ret(uint32_t(kFnfErr));
    ::lstat(path, &lst);
    if (!out) return c.ret(0);
    for (uint32_t i = 0; i < 24; i += 4) c.mem.write<uint32_t>(out + i, 0);
    NSString *full = @(path);
    NSString *extension = full.pathExtension;
    bool directory = S_ISDIR(st.st_mode);
    // A disk is no package, and to ask about one that can be taken out is access to it for macOS, which puts the question to the
    // user and has the program wait (JuhOS X looks at each disk before its window shows).
    bool package = directory && !isVolumeRoot(path) && [NSWorkspace.sharedWorkspace isFilePackageAtPath:full];
    bool application = package ? [extension caseInsensitiveCompare:@"app"] == NSOrderedSame : false;
    uint8_t finder[32] = {};
    finderInfoOf(path, finder);
    auto be32 = [&](int at) { return uint32_t(finder[at]) << 24 | uint32_t(finder[at + 1]) << 16 | uint32_t(finder[at + 2]) << 8 | finder[at + 3]; };
    if (!directory && be32(0) == 'APPL') application = true;
    if (wanted & 0x1C) {
        uint32_t flags = 0;
        if (!directory) flags |= 1;
        if (package) flags |= 2;
        if (application) flags |= 4 | 0x80;
        if (directory) flags |= 8;
        if (S_ISLNK(lst.st_mode)) flags |= 0x10 | 0x20;
        if (full.lastPathComponent.length && [full.lastPathComponent characterAtIndex:0] == '.') flags |= 0x40;
        c.mem.write<uint32_t>(out, flags);
    }
    if (wanted & 2) {
        c.mem.write<uint32_t>(out + 4, directory ? 0 : be32(0));
        c.mem.write<uint32_t>(out + 8, directory ? 0 : be32(4));
    }
    if ((wanted & 1) && extension.length) c.mem.write<uint32_t>(out + 12, c.rt.bridge().toGuest([extension copy]));
    c.ret(0);
}
}  // namespace
B32_THUNK(_LSCopyItemInfoForRef) {
    GuestAddr ref = c.args.ptr();
    uint32_t wanted = c.args.u32();
    GuestAddr out = c.args.ptr();
    char path[1024];
    if (!ref || FSRefMakePath(fsRef(c, ref), reinterpret_cast<uint8_t *>(path), sizeof path) != noErr) return c.ret(uint32_t(kFnfErr));
    copyItemInfo(c, path, wanted, out);
}
// OSStatus LSCopyItemInfoForURL(CFURLRef, LSRequestedInfo, LSItemInfoRecord *): the same for a file URL (MagicShow).
B32_THUNK(_LSCopyItemInfoForURL) {
    NSURL *url = c.rt.bridge().toHost(c.args.ptr());
    uint32_t wanted = c.args.u32();
    GuestAddr out = c.args.ptr();
    if (!url.fileURL || !url.path.length) return c.ret(uint32_t(kFnfErr));
    const std::string path = url.path.fileSystemRepresentation;
    copyItemInfo(c, path.c_str(), wanted, out);
}
// OSStatus LSOpenApplication(const LSApplicationParameters *, ProcessSerialNumber *): the application at the FSRef, opened as
// LSOpenFSRef opens it. LSApplicationParameters (LSOpen.h) is version, flags, the FSRef's address, asyncRefCon, environment,
// argv and initialEvent, and the last three are not passed on.
B32_THUNK(_LSOpenApplication) {
    const GuestAddr parameters = c.args.ptr(), psn = c.args.ptr();
    if (psn) c.mem.write<uint64_t>(psn, 0);
    const GuestAddr ref = parameters ? c.mem.read<uint32_t>(parameters + 8) : 0;
    if (!ref) return c.ret(uint32_t(-50));
    c.ret(uint32_t(c.cpu.call(c.rt.thunks().stubFor("_LSOpenFSRef"), {ref, 0})));
}
// OSStatus LSInit(LSInitializeFlags), LSTerm(void), LSRegisterFSRef(const FSRef *, Boolean): nothing to do. OSStatus
// LSSetItemAttribute(const FSRef *, LSRolesMask, CFStringRef name, CFTypeRef value) and LSSetExtensionHiddenForURL(CFURLRef,
// Boolean): whether the Finder hides the extension, which is left as it is.
B32_THUNK(_LSInit) { c.ret(0); }
B32_THUNK(_LSTerm) { c.ret(0); }
B32_THUNK(_LSRegisterFSRef) { c.ret(0); }
B32_THUNK(_LSSetItemAttribute) { c.ret(0); }
B32_THUNK(_LSSetExtensionHiddenForURL) { c.ret(0); }
// OSErr FSpGetFInfo(const FSSpec *, FInfo *): fdType 0, fdCreator 4, fdFlags 8, fdLocation 10, fdFldr 14, each in the
// program's byte order (the Finder info's are big-endian).
B32_THUNK(_FSpGetFInfo) {
    std::string path = specPath(c, c.args.ptr());
    GuestAddr out = c.args.ptr();
    struct stat st{};
    if (path.empty() || ::stat(path.c_str(), &st) != 0) return c.ret(uint32_t(kFnfErr));
    if (S_ISDIR(st.st_mode)) return c.ret(uint32_t(-50));  // paramErr: a folder has no FInfo
    uint8_t finder[32] = {};
    finderInfoOf(path, finder);
    auto be16 = [&](int at) { return uint16_t(finder[at] << 8 | finder[at + 1]); };
    auto be32 = [&](int at) { return uint32_t(be16(at)) << 16 | be16(at + 2); };
    if (out) {
        c.mem.write<uint32_t>(out, be32(0));
        c.mem.write<uint32_t>(out + 4, be32(4));
        for (int at = 8; at < 16; at += 2) c.mem.write<uint16_t>(out + uint32_t(at), be16(at));
    }
    c.ret(0);
}
B32_THUNK(_HSetFInfo) {
    int16_t volume = int16_t(c.args.u32());
    int32_t dir = directoryOn(volume, c.args.i32());
    std::string path = resolve(dir, pascalString(c, c.args.ptr()));
    GuestAddr in = c.args.ptr();
    struct stat st{};
    if (::stat(path.c_str(), &st) != 0) return c.ret(uint32_t(kFnfErr));
    uint8_t finder[32] = {};
    finderInfoOf(path, finder);
    if (in) std::memcpy(finder, c.mem.ptr<uint8_t>(in), 16);
    setxattr(path.c_str(), "com.apple.FinderInfo", finder, sizeof finder, 0, 0);
    c.ret(0);
}
// OSErr PBHOpenDFSync(HParmBlkPtr), PBHOpenSync(HParmBlkPtr): HOpenDF in a parameter block, ioNamePtr 18,
// ioVRefNum 22, ioPermssn 27, ioDirID 48; the reference number out at ioRefNum 24, the result at ioResult 16.
B32_THUNK(_PBHOpenDFSync) {
    GuestAddr pb = c.args.ptr();
    int32_t dir = directoryOn(c.mem.read<int16_t>(pb + 22), c.mem.read<int32_t>(pb + 48));
    std::string path = resolve(dir, pascalString(c, c.mem.read<uint32_t>(pb + 18)));
    int fd = openDataFork(path, c.mem.read<uint8_t>(pb + 27));
    static const bool trace = getenv("B32_TRACE_FILES") != nullptr;
    if (trace)
        log("PBHOpenDFSync(volume %d, dir %d, \"%s\": %s) = %d", c.mem.read<int16_t>(pb + 22), c.mem.read<int32_t>(pb + 48),
            pascalString(c, c.mem.read<uint32_t>(pb + 18)).c_str(), path.c_str(), fd);
    int16_t result = int16_t(fd < 0 ? fd : 0);
    if (fd >= 0) c.mem.write<int16_t>(pb + 24, int16_t(fd));
    c.mem.write<int16_t>(pb + 16, result);
    c.ret(uint32_t(int32_t(result)));
}
B32_THUNK(_PBHOpenSync) { thunk__PBHOpenDFSync(c); }
// OSErr PBMakeFSSpecSync(HParmBlkPtr): FSMakeFSSpec in a parameter block: ioNamePtr 18, ioVRefNum 22 and ioDirID 48
// in, the spec written to where ioMisc 28 points (Director's IMLLib, which asks with a full path).
B32_THUNK(_PBMakeFSSpecSync) {
    GuestAddr pb = c.args.ptr();
    int32_t dir = directoryOn(c.mem.read<int16_t>(pb + 22), c.mem.read<int32_t>(pb + 48));
    std::string path = resolve(dir, pascalString(c, c.mem.read<uint32_t>(pb + 18)));
    if (GuestAddr out = c.mem.read<uint32_t>(pb + 28)) writeSpec(c, out, path);
    int16_t result = int16_t(exists(path) ? kNoErr : exists(parentOf(path)) ? kFnfErr : kDirNFErr);
    c.mem.write<int16_t>(pb + 16, result);
    c.ret(uint32_t(int32_t(result)));
}
// OSErr PBHDeleteSync(HParmBlkPtr): the file or empty folder named by ioNamePtr 18, ioVRefNum 22 and ioDirID 48.
B32_THUNK(_PBHDeleteSync) {
    GuestAddr pb = c.args.ptr();
    int32_t dir = directoryOn(c.mem.read<int16_t>(pb + 22), c.mem.read<int32_t>(pb + 48));
    std::string path = resolve(dir, pascalString(c, c.mem.read<uint32_t>(pb + 18)));
    int16_t result = int16_t((isDirectory(path) ? ::rmdir(path.c_str()) : ::unlink(path.c_str())) == 0 ? kNoErr : errnoStatus());
    c.mem.write<int16_t>(pb + 16, result);
    c.ret(uint32_t(int32_t(result)));
}
// OSErr HDelete(short vRefNum, long dirID, ConstStr255Param name): PBHDeleteSync's call by its arguments (Director's
// projector removes the copies of its Xtras from the temporary folder when it quits: Subway Scramble).
B32_THUNK(_HDelete) {
    int16_t volume = int16_t(c.args.u32());
    int32_t dirID = c.args.i32();
    std::string path = resolve(directoryOn(volume, dirID), pascalString(c, c.args.ptr()));
    c.ret(uint32_t(int32_t((isDirectory(path) ? ::rmdir(path.c_str()) : ::unlink(path.c_str())) == 0 ? kNoErr : errnoStatus())));
}
// OSErr PBSetCatInfoSync(CInfoPBPtr): Finder information and dates aren't kept; the item has only to exist.
B32_THUNK(_PBSetCatInfoSync) {
    GuestAddr pb = c.args.ptr();
    int32_t dir = directoryOn(c.mem.read<int16_t>(pb + 22), c.mem.read<int32_t>(pb + 48));
    GuestAddr name = c.mem.read<uint32_t>(pb + 18);
    std::string path = name && c.mem.isMapped(name) ? resolve(dir, pascalString(c, name)) : pathForId(dir);
    int16_t result = int16_t(exists(path) ? kNoErr : kFnfErr);
    c.mem.write<int16_t>(pb + 16, result);
    c.ret(uint32_t(int32_t(result)));
}
// OSErr PBHCreateSync(HParmBlkPtr): an empty file, ioNamePtr 18 in ioVRefNum 22 / ioDirID 48; dupFNErr if it exists.
B32_THUNK(_PBHCreateSync) {
    GuestAddr pb = c.args.ptr();
    int32_t dir = directoryOn(c.mem.read<int16_t>(pb + 22), c.mem.read<int32_t>(pb + 48));
    std::string path = resolve(dir, pascalString(c, c.mem.read<uint32_t>(pb + 18)));
    int fd = ::open(path.c_str(), O_CREAT | O_EXCL | O_WRONLY, 0644);
    int16_t result = int16_t(fd >= 0 ? kNoErr : errno == EEXIST ? kDupFNErr : errnoStatus());
    if (fd >= 0) ::close(fd);
    c.mem.write<int16_t>(pb + 16, result);
    c.ret(uint32_t(int32_t(result)));
}
// OSErr HCreate(short vRefNum, long dirID, ConstStr255Param name, OSType creator, OSType fileType): a new empty file,
// its type and creator in its Finder info (big-endian, as stored).
B32_THUNK(_HCreate) {
    int16_t volume = int16_t(c.args.u32());
    int32_t dir = directoryOn(volume, c.args.i32());
    std::string path = resolve(dir, pascalString(c, c.args.ptr()));
    uint32_t creator = c.args.u32(), type = c.args.u32();
    int fd = ::open(path.c_str(), O_CREAT | O_EXCL | O_WRONLY, 0644);
    static const bool trace = getenv("B32_TRACE_FILES") != nullptr;
    if (trace) log("HCreate(%s) -> %d", path.c_str(), fd >= 0 ? 0 : errnoStatus());
    if (fd < 0) return c.ret(uint32_t(errnoStatus()));
    ::close(fd);
    uint8_t finder[32] = {uint8_t(type >> 24), uint8_t(type >> 16), uint8_t(type >> 8), uint8_t(type),
                          uint8_t(creator >> 24), uint8_t(creator >> 16), uint8_t(creator >> 8), uint8_t(creator)};
    setxattr(path.c_str(), "com.apple.FinderInfo", finder, sizeof finder, 0, 0);
    c.ret(0);
}
// OSErr FSpCreate(spec, creator, type, script)
B32_THUNK(_FSpCreate) {
    std::string path = specPath(c, c.args.ptr());
    int fd = ::open(path.c_str(), O_CREAT | O_EXCL | O_WRONLY, 0644);
    if (fd < 0) {
        c.ret(uint32_t(errnoStatus()));
        return;
    }
    ::close(fd);
    c.ret(0);
}
B32_THUNK(_FSpDelete) {
    std::string path = specPath(c, c.args.ptr());
    c.ret(uint32_t((isDirectory(path) ? ::rmdir(path.c_str()) : ::unlink(path.c_str())) == 0 ? kNoErr : errnoStatus()));
}
// OSErr FSpSetFInfo(spec, const FInfo *): type, creator, flags, location and folder written to the file's Finder info
// (Director's projector types the Xtras it copies to a temporary folder 'Xtra', and loads only files so typed).
B32_THUNK(_FSpSetFInfo) {
    std::string path = specPath(c, c.args.ptr());
    GuestAddr in = c.args.ptr();
    struct stat st{};
    if (path.empty() || ::stat(path.c_str(), &st) != 0) return c.ret(uint32_t(kFnfErr));
    uint8_t finder[32] = {};
    finderInfoOf(path, finder);
    if (in) {
        auto put32 = [&](int at, uint32_t v) {
            for (int i = 0; i < 4; i++) finder[at + i] = uint8_t(v >> (24 - 8 * i));
        };
        auto put16 = [&](int at, uint16_t v) {
            finder[at] = uint8_t(v >> 8);
            finder[at + 1] = uint8_t(v);
        };
        put32(0, c.mem.read<uint32_t>(in));       // fdType
        put32(4, c.mem.read<uint32_t>(in + 4));   // fdCreator
        for (int at = 8; at < 16; at += 2) put16(at, c.mem.read<uint16_t>(in + uint32_t(at)));  // flags, location, folder
    }
    int rc = setxattr(path.c_str(), "com.apple.FinderInfo", finder, sizeof finder, 0, 0);
    c.ret(rc == 0 ? 0 : uint32_t(errnoStatus()));
}
// OSErr FSpMakeFSRef(spec, FSRef *)
namespace {
// An FSRef for a file an FSSpec names. A link in the program's own folder (the wrapper's Contents/MacOS links to the
// program's files, tools/make-app.sh) gets a ref to the link, not to what it leads to, so that FSRefMakePath gives
// back the path the program has on a Mac: Jetbot takes its folder from the Process Manager's file of itself, and goes
// to ../Resources only when that folder ends in ".app/Contents/MacOS". Any other path is followed, as before.
OSStatus refForSpecPath(const std::string &path, FSRef *ref) {
    struct stat st {};
    if (parentOf(path) == b32::appkit::guestProgramFolder() && ::lstat(path.c_str(), &st) == 0 && S_ISLNK(st.st_mode))
        return FSPathMakeRefWithOptions(reinterpret_cast<const UInt8 *>(path.c_str()), kFSPathMakeRefDoNotFollowLeafSymlink, ref, nullptr);
    return FSPathMakeRef(reinterpret_cast<const UInt8 *>(path.c_str()), ref, nullptr);
}
}  // namespace
B32_THUNK(_FSpMakeFSRef) {
    std::string path = specPath(c, c.args.ptr());
    c.ret(uint32_t(int32_t(refForSpecPath(path, fsRef(c, c.args.ptr())))));
}
// OSErr PBMakeFSRefSync(FSRefParam *): FSMakeFSRef in a parameter block (68k-aligned): ioResult at 16,
// ioNamePtr 18, ioVRefNum 22, ioDirID 48, newRef 60.
B32_THUNK(_PBMakeFSRefSync) {
    GuestAddr pb = c.args.ptr();
    GuestAddr namePtr = c.mem.read<uint32_t>(pb + 18);
    int32_t dir = directoryOn(c.mem.read<int16_t>(pb + 22), c.mem.read<int32_t>(pb + 48));
    std::string path = namePtr ? resolve(dir, pascalString(c, namePtr)) : pathForId(dir);
    GuestAddr out = c.mem.read<uint32_t>(pb + 60);
    int32_t result = !exists(path) ? kFnfErr
                     : int32_t(refForSpecPath(path, out ? fsRef(c, out) : nullptr));
    c.mem.write<int16_t>(pb + 16, int16_t(result));
    c.ret(uint32_t(result));
}
B32_THUNK(_FSRead) { fileRead(c, false); }
B32_THUNK(_FSWrite) { fileRead(c, true); }
B32_THUNK(_FSClose) { c.ret(uint32_t(::close(int16_t(c.args.u32())) == 0 ? kNoErr : kParamErr)); }
// OSErr GetFPos(short ref, long *position): the mark.
B32_THUNK(_GetFPos) {
    int fd = int16_t(c.args.u32());
    GuestAddr out = c.args.ptr();
    off_t at = ::lseek(fd, 0, SEEK_CUR);
    if (at < 0) return c.ret(uint32_t(int32_t(-51)));  // rfNumErr
    if (out) c.mem.write<int32_t>(out, int32_t(at));
    c.ret(0);
}
// OSErr SetFPos(ref, mode, offset): start 1, end 2, mark 3.
B32_THUNK(_SetFPos) {
    int fd = int16_t(c.args.u32());
    int mode = int16_t(c.args.u32());
    int32_t offset = c.args.i32();
    off_t at = ::lseek(fd, offset, mode == 1 ? SEEK_SET : mode == 2 ? SEEK_END : SEEK_CUR);
    c.ret(uint32_t(at < 0 ? kIoErr : kNoErr));
}
// The File Manager's parameter-block I/O (ParamBlockRec's ioParam): ioResult 16, ioRefNum 24, ioMisc 28 (the EOF),
// ioBuffer 32, ioReqCount 36, ioActCount 40, ioPosMode 44 (low two bits: at the mark 0, from the start 1, from the
// end 2, from the mark 3), ioPosOffset 46 (the mark, after a call).
namespace {
int16_t finishParamBlock(Call &c, GuestAddr pb, int16_t result) {
    c.mem.write<int16_t>(pb + 16, result);
    c.ret(uint32_t(int32_t(result)));
    return result;
}
bool seekForParamBlock(Call &c, GuestAddr pb, int fd) {
    int mode = c.mem.read<int16_t>(pb + 44) & 3;
    int32_t offset = c.mem.read<int32_t>(pb + 46);
    if (mode == 0) return true;
    return ::lseek(fd, offset, mode == 1 ? SEEK_SET : mode == 2 ? SEEK_END : SEEK_CUR) >= 0;
}
void paramBlockTransfer(Call &c, bool write) {
    GuestAddr pb = c.args.ptr();
    int fd = c.mem.read<int16_t>(pb + 24);
    uint32_t want = c.mem.read<uint32_t>(pb + 36);
    GuestAddr buffer = c.mem.read<uint32_t>(pb + 32);
    c.mem.write<uint32_t>(pb + 40, 0);
    if (!seekForParamBlock(c, pb, fd)) return void(finishParamBlock(c, pb, int16_t(kIoErr)));
    ssize_t done = want == 0 ? 0 : write ? ::write(fd, c.mem.ptr<void>(buffer), want) : ::read(fd, c.mem.ptr<void>(buffer), want);
    if (done < 0) return void(finishParamBlock(c, pb, int16_t(kIoErr)));
    c.mem.write<uint32_t>(pb + 40, uint32_t(done));
    c.mem.write<int32_t>(pb + 46, int32_t(::lseek(fd, 0, SEEK_CUR)));
    finishParamBlock(c, pb, int16_t(!write && uint32_t(done) < want ? kEofErr : kNoErr));
}
}  // namespace
B32_THUNK(_PBReadSync) { paramBlockTransfer(c, false); }
// OSErr PBReadAsync(ParmBlkPtr): the read is done at once, but reported as the File Manager reported one: the call
// returns with ioResult 1 (in progress), and only afterwards, from a queue of its own, is the result put in ioResult
// and the completion routine (ioCompletion 12) called with the block. A caller marks the read pending after the call
// and its completion routine clears that (Bink's reading thread waited for ever when both happened inside the call).
B32_THUNK(_PBReadAsync) {
    GuestAddr pb = c.cpu.arg(0);
    paramBlockTransfer(c, false);
    int16_t result = c.mem.read<int16_t>(pb + 16);
    c.mem.write<int16_t>(pb + 16, 1);
    c.ret(0);
    // ioResult and the completion together stand for the interrupt-time end of the read: nothing of the program may
    // run between them. A caller that waits for ioResult with the block in its own stack frame (Storm's ReadFile,
    // StarCraft (Carbon)) returned, and reused the frame, before its completion routine read the block, when the
    // two were done from another queue one after the other. So they are done on the calling thread at its next
    // Thread Manager yield or self-stop, while it holds the turn (Storm's reader stops its thread to wait, Bink's
    // yields), else from a
    // queue of their own after 100 ms, as before.
    GuestMemory *mem = &c.mem;
    deferToYield([mem, pb, result](bool onCaller) {
        mem->write<int16_t>(pb + 16, result);
        static const bool trace = getenv("B32_TRACE_FILES") != nullptr;
        GuestAddr completion = mem->read<uint32_t>(pb + 12);
        if (trace) log("PBReadAsync 0x%08x done (%d), completion 0x%08x%s", pb, result, completion, onCaller ? " at a yield" : " late");
        if (!completion) return;
        Cpu *cpu = onCaller ? Runtime::currentCpu() : nullptr;
        if (cpu) cpu->call(completion, {pb});
        else Runtime::threadCpu().call(completion, {pb});
        if (trace) log("PBReadAsync 0x%08x completion returned", pb);
    }, std::chrono::milliseconds(100));
}
// OSErr PBStatusSync(ParmBlkPtr) / PBControlSync(ParmBlkPtr): a driver's status and control calls (CntrlParam:
// ioCRefNum 24, csCode 26, csParam 28). The one driver asked about is the screen's (its GDevice's gdRefNum),
// for its gamma table: cscGetGamma (8) puts in the VDGammaRecord csParam points to a table that changes nothing, one channel of 256 one-byte entries
// (GammaTbl: gVersion 0, gType 2, gFormulaSize 4, gChanCnt 6, gDataCnt 8, gDataWidth 10, the data from 12),
// and cscSetGamma, like every other control call, is taken and ignored (fades to black don't darken the
// window). Any other status call is statusErr.
B32_THUNK(_PBStatusSync) {
    GuestAddr pb = c.args.ptr();
    int code = c.mem.read<int16_t>(pb + 26);
    if (code == 8) {
        static GuestAddr table = 0;
        if (!table) {
            table = c.rt.heap().calloc(1, 12 + 256);
            c.mem.write<int16_t>(table + 6, 1);
            c.mem.write<int16_t>(table + 8, 256);
            c.mem.write<int16_t>(table + 10, 8);
            for (int i = 0; i < 256; i++) c.mem.write<uint8_t>(table + 12 + i, uint8_t(i));
        }
        if (GuestAddr record = c.mem.read<uint32_t>(pb + 28)) c.mem.write<uint32_t>(record, table);  // VDGammaRecord.csGTable
        finishParamBlock(c, pb, kNoErr);
        return;
    }
    static const bool trace = getenv("B32_TRACE_FILES") != nullptr;
    if (trace) log("PBStatusSync: csCode %d of driver %d: statusErr", code, c.mem.read<int16_t>(pb + 24));
    finishParamBlock(c, pb, -18);
}
B32_THUNK(_PBControlSync) { finishParamBlock(c, c.args.ptr(), kNoErr); }
// OSErr PBFlushVolSync(ParmBlkPtr): written data is the host's to flush.
B32_THUNK(_PBFlushVolSync) { finishParamBlock(c, c.args.ptr(), kNoErr); }
// OSErr PBGetFCBInfoSync(FCBPBPtr): an open file (ioRefNum 24; ioFCBIndx 28 must be 0) described: its name at
// ioNamePtr 18, ioVRefNum 22, ioFCBFlNm 32 (its id), ioFCBFlags 36, ioFCBEOF 40, ioFCBPLen 44, ioFCBCrPs 48 (the
// mark), ioFCBVRefNum 52, ioFCBParID 58.
B32_THUNK(_PBGetFCBInfoSync) {
    GuestAddr pb = c.args.ptr();
    int fd = c.mem.read<int16_t>(pb + 24);
    char path[PATH_MAX] = "";
    struct stat st;
    static const bool trace = getenv("B32_TRACE_FILES") != nullptr;
    uint64_t eof = 0, mark = 0;
    bool writable = false;
    if (c.mem.read<int16_t>(pb + 28) == 0 && ::fcntl(fd, F_GETPATH, path) == 0 && ::fstat(fd, &st) == 0) {
        eof = uint64_t(st.st_size);
        mark = uint64_t(::lseek(fd, 0, SEEK_CUR));
        writable = (::fcntl(fd, F_GETFL) & O_ACCMODE) != O_RDONLY;
    } else {
        // Not a descriptor here: a resource file's refnum from the host's Resource Manager (the program's own, as
        // LMGetCurApRefNum gives it), which on Mac OS X is a File Manager fork refnum the host can describe. Sveerz's
        // Director projector finds its own file this way, and stops ("This application cannot run") without it.
        FSForkInfo info = {};
        FSRef ref;
        if (c.mem.read<int16_t>(pb + 28) != 0 || FSGetForkCBInfo(FSIORefNum(fd), 0, nullptr, nullptr, &info, &ref, nullptr) != noErr ||
            FSRefMakePath(&ref, reinterpret_cast<uint8_t *>(path), sizeof path) != noErr) {
            if (trace) log("PBGetFCBInfoSync(%d, index %d): rfNumErr", fd, c.mem.read<int16_t>(pb + 28));
            return void(finishParamBlock(c, pb, int16_t(-51)));  // rfNumErr
        }
        eof = uint64_t(info.logicalEOF);
        mark = uint64_t(info.currentPosition);
        writable = (info.permissions & fsWrPerm) != 0;
    }
    std::string owner = forkOwner(path);
    std::strncpy(path, owner.c_str(), sizeof path - 1);
    if (trace) log("PBGetFCBInfoSync(%d): %s", fd, path);
    if (GuestAddr name = c.mem.read<uint32_t>(pb + 18)) writePascal(c, name, leafOf(path), 63);
    c.mem.write<int16_t>(pb + 22, kVolume);
    c.mem.write<int32_t>(pb + 32, idForPath(path));
    c.mem.write<uint16_t>(pb + 36, uint16_t(writable ? 0x0100 : 0));  // write permission
    c.mem.write<uint32_t>(pb + 40, uint32_t(eof));
    c.mem.write<uint32_t>(pb + 44, uint32_t((eof + 511) & ~uint64_t(511)));
    c.mem.write<uint32_t>(pb + 48, uint32_t(mark));
    c.mem.write<int16_t>(pb + 52, kVolume);
    c.mem.write<int32_t>(pb + 58, idForPath(parentOf(path)));
    finishParamBlock(c, pb, kNoErr);
}
B32_THUNK(_PBWriteSync) { paramBlockTransfer(c, true); }
B32_THUNK(_PBCloseSync) {
    GuestAddr pb = c.args.ptr();
    finishParamBlock(c, pb, int16_t(::close(c.mem.read<int16_t>(pb + 24)) == 0 ? kNoErr : kParamErr));
}
// OSErr PBSetEOFSync(ParmBlkPtr): the file's length set to ioMisc 28.
B32_THUNK(_PBSetEOFSync) {
    GuestAddr pb = c.args.ptr();
    int16_t result = int16_t(::ftruncate(c.mem.read<int16_t>(pb + 24), off_t(c.mem.read<uint32_t>(pb + 28))) == 0 ? kNoErr : kIoErr);
    finishParamBlock(c, pb, result);
}
B32_THUNK(_PBGetEOFSync) {
    GuestAddr pb = c.args.ptr();
    struct stat st;
    if (::fstat(c.mem.read<int16_t>(pb + 24), &st) != 0) return void(finishParamBlock(c, pb, int16_t(kParamErr)));
    c.mem.write<uint32_t>(pb + 28, uint32_t(st.st_size));
    finishParamBlock(c, pb, kNoErr);
}
B32_THUNK(_PBSetFPosSync) {
    GuestAddr pb = c.args.ptr();
    int fd = c.mem.read<int16_t>(pb + 24);
    if (!seekForParamBlock(c, pb, fd)) return void(finishParamBlock(c, pb, int16_t(kIoErr)));
    c.mem.write<int32_t>(pb + 46, int32_t(::lseek(fd, 0, SEEK_CUR)));
    finishParamBlock(c, pb, kNoErr);
}
B32_THUNK(_PBGetFPosSync) {
    GuestAddr pb = c.args.ptr();
    off_t at = ::lseek(c.mem.read<int16_t>(pb + 24), 0, SEEK_CUR);
    if (at < 0) return void(finishParamBlock(c, pb, int16_t(kParamErr)));
    c.mem.write<int32_t>(pb + 46, int32_t(at));
    c.mem.write<uint16_t>(pb + 44, 0);
    finishParamBlock(c, pb, kNoErr);
}
B32_THUNK(_GetEOF) {
    int fd = int16_t(c.args.u32());
    GuestAddr out = c.args.ptr();
    struct stat st;
    if (::fstat(fd, &st) != 0) {
        c.ret(uint32_t(kParamErr));
        return;
    }
    c.mem.write<int32_t>(out, int32_t(st.st_size));
    c.ret(0);
}
// OSErr PBFlushFileSync(ParmBlkPtr): the file's writes to disk (ioRefNum 24); ioResult set.
B32_THUNK(_PBFlushFileSync) {
    GuestAddr pb = c.args.ptr();
    int fd = c.mem.read<int16_t>(pb + 24);
    int16_t result = ::fsync(fd) == 0 ? int16_t(kNoErr) : int16_t(-51);  // rfNumErr
    c.mem.write<int16_t>(pb + 16, result);
    c.ret(uint32_t(int32_t(result)));
}
// OSErr AllocContig(short refNum, long *count), Allocate(...): room set aside for a file to grow into; a file here
// grows as it is written, so there is nothing to set aside and the count stands.
B32_THUNK(_AllocContig) {
    c.args.u32();
    c.args.ptr();
    c.ret(0);
}
B32_THUNK(_Allocate) {
    c.args.u32();
    c.args.ptr();
    c.ret(0);
}
B32_THUNK(_SetEOF) {
    int fd = int16_t(c.args.u32());
    c.ret(uint32_t(::ftruncate(fd, c.args.i32()) == 0 ? kNoErr : kIoErr));
}
// OSErr HSetVol(ConstStr255Param name, short vRefNum, long dirID)
B32_THUNK(_HSetVol) {
    c.args.ptr();
    int16_t volume = c.args.i32();
    int32_t dir = c.args.i32();
    if (!knownDirectory(dir)) return c.ret(uint32_t(kDirNFErr));
    setDefaultDirectory(volume, dir);
    c.ret(0);
}
// OSErr PBHSetVolSync(WDPBPtr): HSetVol in a parameter block, ioNamePtr 18, ioVRefNum 22, ioWDDirID 48.
// A directory it never handed out is refused, as the File Manager refused it: Nanosaur 2 passes the
// address of its FSSpec's parID rather than the parID, so its default directory stays the program's folder.
B32_THUNK(_PBHSetVolSync) {
    GuestAddr pb = c.args.ptr();
    int32_t dir = c.mem.read<int32_t>(pb + 48);
    int32_t result = knownDirectory(dir) ? kNoErr : kDirNFErr;
    if (result == kNoErr) setDefaultDirectory(c.mem.read<int16_t>(pb + 22), dir);
    c.mem.write<int16_t>(pb + 16, int16_t(result));
    c.ret(uint32_t(result));
}
// OSErr DirCreate(short vRefNum, long parentDirID, ConstStr255Param name, long *createdDirID)
B32_THUNK(_DirCreate) {
    int16_t volume = int16_t(c.args.u32());
    int32_t parent = directoryOn(volume, c.args.i32());
    std::string path = resolve(parent, pascalString(c, c.args.ptr()));
    GuestAddr out = c.args.ptr();
    int result = ::mkdir(path.c_str(), 0755) == 0 ? kNoErr : errnoStatus();
    if (result == kNoErr && out) c.mem.write<int32_t>(out, idForPath(path));
    c.ret(uint32_t(result));
}
// OSErr FSpDirCreate(const FSSpec *, ScriptCode, long *createdDirID): DirCreate for an FSSpec (MacMAME makes its
// folders so).
B32_THUNK(_FSpDirCreate) {
    std::string path = specPath(c, c.args.ptr());
    c.args.u32();
    GuestAddr out = c.args.ptr();
    int result = ::mkdir(path.c_str(), 0755) == 0 ? kNoErr : errnoStatus();
    if (result == kNoErr && out) c.mem.write<int32_t>(out, idForPath(path));
    c.ret(uint32_t(result));
}
// OSErr PBDirCreateSync(HParmBlkPtr): DirCreate in a parameter block, ioNamePtr 18, ioVRefNum 22, ioDirID 48 (the
// parent going in, the new folder's id coming out), ioResult 16.
B32_THUNK(_PBDirCreateSync) {
    GuestAddr pb = c.args.ptr();
    int32_t parent = directoryOn(c.mem.read<int16_t>(pb + 22), c.mem.read<int32_t>(pb + 48));
    std::string path = resolve(parent, pascalString(c, c.mem.read<uint32_t>(pb + 18)));
    int result = ::mkdir(path.c_str(), 0755) == 0 ? kNoErr : errnoStatus();
    if (result == kNoErr) c.mem.write<int32_t>(pb + 48, idForPath(path));
    c.mem.write<int16_t>(pb + 16, int16_t(result));
    c.ret(uint32_t(result));
}
// OSErr ResolveAliasFile(FSSpec *, Boolean resolveChains, Boolean *targetIsFolder, Boolean *wasAliased): nothing
// here is an alias file; the spec stays as it is, and is reported as a folder or not.
B32_THUNK(_ResolveAliasFile) {
    GuestAddr spec = c.args.ptr();
    c.args.u32();
    GuestAddr isFolder = c.args.ptr(), wasAliased = c.args.ptr();
    std::string path = specPath(c, spec);
    if (wasAliased) c.mem.write<uint8_t>(wasAliased, 0);
    if (isFolder) c.mem.write<uint8_t>(isFolder, isDirectory(path) ? 1 : 0);
    c.ret(exists(path) ? kNoErr : uint32_t(int32_t(-43)));  // fnfErr
}
// OSErr ResolveAliasFileWithMountFlags(FSSpec *, Boolean resolveChains, Boolean *targetIsFolder, Boolean *wasAliased,
// unsigned long mountFlags): ResolveAliasFile's answer, the mount flags having nothing to mount (StarCraft (Carbon)).
B32_THUNK(_ResolveAliasFileWithMountFlags) {
    GuestAddr spec = c.args.ptr();
    c.args.u32();
    GuestAddr isFolder = c.args.ptr(), wasAliased = c.args.ptr();
    c.args.u32();
    std::string path = specPath(c, spec);
    if (wasAliased) c.mem.write<uint8_t>(wasAliased, 0);
    if (isFolder) c.mem.write<uint8_t>(isFolder, isDirectory(path) ? 1 : 0);
    c.ret(exists(path) ? kNoErr : uint32_t(int32_t(-43)));  // fnfErr
}
// OSErr GetProcessInformation(const ProcessSerialNumber *, ProcessInfoRec *): this process, whatever the
// number. ProcessInfoRec (68k-aligned): processInfoLength 0, processName 4 (a Str31, or NULL),
// processNumber 8, processType 16, processSignature 20, processMode 24, processLocation 28, processSize 32,
// processFreeMem 36, processLauncher 40, processLaunchDate 48, processActiveTime 52, processAppSpec 56 (an
// FSSpec, or NULL): the program file, as Mac OS X gave it for a bundled program (Nanosaur 2 makes its
// folder the default directory and finds its data from there).
B32_THUNK(_GetProcessInformation) {
    c.args.ptr();
    GuestAddr info = c.args.ptr();
    std::string program = c.rt.imageAt(0).path;
    // processName is the program's file name, not the bundle's CFBundleName, which CopyProcessName gives: macOS 27
    // names Steam's process steam_osx here and Steam there. MacGameStore's DRM wrapper (Dominic Crane's Dreamscape
    // Mystery) reads Contents/MacOS/<processName> to check itself.
    if (GuestAddr name = c.mem.read<uint32_t>(info + 4)) writePascal(c, name, leafOf(program).c_str(), 31);
    c.mem.write<uint32_t>(info + 8, 0);
    c.mem.write<uint32_t>(info + 12, 2);
    c.mem.write<uint32_t>(info + 16, 'APPL');
    NSString *signature = NSBundle.mainBundle.infoDictionary[@"CFBundleSignature"];
    uint32_t creator = '????';
    if (signature.length == 4) {
        const char *s = signature.UTF8String;
        creator = uint32_t(uint8_t(s[0])) << 24 | uint32_t(uint8_t(s[1])) << 16 | uint32_t(uint8_t(s[2])) << 8 | uint8_t(s[3]);
    }
    c.mem.write<uint32_t>(info + 20, creator);
    for (uint32_t offset = 24; offset < 56; offset += 4) c.mem.write<uint32_t>(info + offset, 0);
    if (GuestAddr spec = c.mem.read<uint32_t>(info + 56)) writeSpec(c, spec, program);
    c.ret(0);
}
// OSStatus CopyProcessName(const ProcessSerialNumber *, CFStringRef *): the program's name as the Dock shows it
// (the bundle's CFBundleName, else the program's file name), for any process asked about: only this one is
// known here.
B32_THUNK(_CopyProcessName) {
    c.args.ptr();
    GuestAddr out = c.args.ptr();
    std::string program = c.rt.imageAt(0).path;
    NSString *name = NSBundle.mainBundle.infoDictionary[@"CFBundleName"] ?: @(leafOf(program).c_str());
    if (out) c.mem.write<uint32_t>(out, c.rt.bridge().toGuest([name copy]));
    c.ret(0);
}
// OSErr HGetVol(StringPtr name, short *vRefNum, long *dirID)
B32_THUNK(_HGetVol) {
    GuestAddr name = c.args.ptr(), volume = c.args.ptr(), dir = c.args.ptr();
    {
        std::lock_guard guard(defaultDirLock);
        int32_t id = defaultDirSet ? defaultDirId : programFolderId();
        std::string path = pathForId(id);
        if (name) writePascal(c, name, defaultDirSet ? defaultDirName : path == "/" ? std::string() : leafOf(path));
        if (volume) c.mem.write<int16_t>(volume, defaultDirSet ? defaultDirVolume : kVolume);
        if (dir) c.mem.write<int32_t>(dir, id);
    }
    c.ret(0);
}

// OSErr FSResolveAliasFile(FSRef *, Boolean resolveAliasChains, Boolean *targetIsFolder, Boolean *wasAliased)
// (Files.h, 10.4u): aliases aren't followed here, so the file is its own target; whether it is a folder is the
// host's answer. (Until 11 December 2026 this read three arguments, wrote its 0 into targetIsFolder and returned 1,
// an error.)
namespace {
bool refIsFolder(Call &c, GuestAddr ref, bool &found) {
    char path[PATH_MAX] = "";
    found = ref && FSRefMakePath(fsRef(c, ref), reinterpret_cast<uint8_t *>(path), sizeof path) == noErr && exists(path);
    return found && isDirectory(path);
}
}  // namespace
B32_THUNK(_FSResolveAliasFile) {
    GuestAddr ref = c.args.ptr();
    c.args.u32();
    GuestAddr targetIsFolder = c.args.ptr(), wasAliased = c.args.ptr();
    bool found = false, folder = refIsFolder(c, ref, found);
    if (targetIsFolder) c.mem.write<uint8_t>(targetIsFolder, folder ? 1 : 0);
    if (wasAliased) c.mem.write<uint8_t>(wasAliased, 0);
    c.ret(found ? 0u : uint32_t(kFnfErr));
}
// OSErr FSResolveAliasFileWithMountFlags(FSRef *, Boolean resolveAliasChains, Boolean *targetIsFolder,
// Boolean *wasAliased, unsigned long mountFlags): FSResolveAliasFile's answer, nothing to mount (Word Challenge Extreme).
B32_THUNK(_FSResolveAliasFileWithMountFlags) {
    GuestAddr ref = c.args.ptr();
    c.args.u32();
    GuestAddr targetIsFolder = c.args.ptr(), wasAliased = c.args.ptr();
    c.args.u32();
    bool found = false, folder = refIsFolder(c, ref, found);
    if (targetIsFolder) c.mem.write<uint8_t>(targetIsFolder, folder ? 1 : 0);
    if (wasAliased) c.mem.write<uint8_t>(wasAliased, 0);
    c.ret(found ? 0u : uint32_t(kFnfErr));
}
// OSStatus FNSubscribeByPath(const UInt8 *directoryPath, FNSubscriptionUPP, void *refcon, OptionBits,
// FNSubscriptionRef *): taken, with a subscription of its own, though its callback is never called: no folder's
// changes are reported here (Boxer watches its drives' folders: Earthworm Jim 2). OSStatus FNUnsubscribe(ref).
B32_THUNK(_FNSubscribeByPath) {
    c.args.ptr(), c.args.ptr(), c.args.ptr(), c.args.u32();
    GuestAddr out = c.args.ptr();
    if (out) c.mem.write<uint32_t>(out, c.heap.calloc(1, 4));
    c.ret(0);
}
B32_THUNK(_FNUnsubscribe) {
    if (GuestAddr subscription = c.args.ptr()) c.heap.free(subscription);
    c.ret(0);
}

// OSErr FSIsAliasFile(const FSRef *, Boolean *aliasFileFlag, Boolean *folderFlag): never an alias, as above.
B32_THUNK(_FSIsAliasFile) {
    GuestAddr ref = c.args.ptr(), aliasFlag = c.args.ptr(), folderFlag = c.args.ptr();
    bool found = false, folder = refIsFolder(c, ref, found);
    if (aliasFlag) c.mem.write<uint8_t>(aliasFlag, 0);
    if (folderFlag) c.mem.write<uint8_t>(folderFlag, folder ? 1 : 0);
    c.ret(found ? 0u : uint32_t(kFnfErr));
}
// OSErr IsAliasFile(const FSSpec *, Boolean *aliasFlag, Boolean *folderFlag): the same, from an FSSpec (Name Validator).
B32_THUNK(_IsAliasFile) {
    const std::string path = specPath(c, c.args.ptr());
    GuestAddr aliasFlag = c.args.ptr(), folderFlag = c.args.ptr();
    struct stat about;
    if (path.empty() || ::stat(path.c_str(), &about) != 0) return c.ret(uint32_t(kFnfErr));
    if (aliasFlag) c.mem.write<uint8_t>(aliasFlag, 0);
    if (folderFlag) c.mem.write<uint8_t>(folderFlag, S_ISDIR(about.st_mode) ? 1 : 0);
    c.ret(0);
}

// OSStatus ATSFontActivateFromFileSpecification(const FSSpec *, ATSFontContext, ATSFontFormat,
//                                               ATSFontFilter, OptionBits, ATSFontContainerRef *):
// CoreText registers the font file for the process.
namespace {
std::unordered_map<uint32_t, CFURLRef> fontContainers;  // the guest's container → its file
uint32_t nextFontContainer = 0x60000001;
}
namespace {
// Registers a font file for this process, or each font in a folder, which the calls of the time took as well: Transcriva activates its Fonts folder and quits
// when that fails. True when at least one font of the folder is there to use.
bool registerFonts(CFURLRef url, CFErrorRef *error) {
    if (!url) return false;
    NSNumber *folder = nil;
    if (![(NSURL *)url getResourceValue:&folder forKey:NSURLIsDirectoryKey error:nil] || !folder.boolValue)
        return CTFontManagerRegisterFontsForURL(url, kCTFontManagerScopeProcess, error);
    bool any = false;
    for (NSURL *font in [NSFileManager.defaultManager contentsOfDirectoryAtURL:(NSURL *)url includingPropertiesForKeys:nil
                                                                        options:NSDirectoryEnumerationSkipsHiddenFiles error:nil])
        any = CTFontManagerRegisterFontsForURL((CFURLRef)font, kCTFontManagerScopeProcess, nullptr) || any;
    return any;
}
}  // namespace
B32_THUNK(_ATSFontActivateFromFileSpecification) {
    GuestAddr spec = c.args.ptr();
    c.args.u32();
    c.args.u32();
    c.args.u32();
    c.args.u32();
    GuestAddr out = c.args.ptr();
    std::string path = specPath(c, spec);
    if (!exists(path)) {
        c.ret(uint32_t(kFnfErr));
        return;
    }
    CFURLRef url = CFURLCreateFromFileSystemRepresentation(nullptr, reinterpret_cast<const UInt8 *>(path.c_str()), path.size(), false);
    CFErrorRef error = nullptr;
    bool ok = registerFonts(url, &error);
    if (error) CFRelease(error);
    uint32_t container = 0;
    if (ok) {
        container = nextFontContainer++;
        fontContainers[container] = url;  // kept, for deactivation
    } else if (url) {
        CFRelease(url);
    }
    if (out) c.mem.write<uint32_t>(out, container);
    c.ret(ok ? 0 : uint32_t(kFnfErr));
}
// OSStatus ATSFontActivateFromFileReference(const FSRef *, ATSFontContext, ATSFontFormat, void *refCon,
//                                           ATSOptionFlags, ATSFontContainerRef *): as from a file specification
B32_THUNK(_ATSFontActivateFromFileReference) {
    GuestAddr ref = c.args.ptr();
    for (int i = 0; i < 4; i++) c.args.u32();
    GuestAddr out = c.args.ptr();
    char path[PATH_MAX] = "";
    if (!ref || FSRefMakePath(fsRef(c, ref), reinterpret_cast<UInt8 *>(path), sizeof path) != noErr) {
        c.ret(uint32_t(kFnfErr));
        return;
    }
    CFURLRef url = CFURLCreateFromFileSystemRepresentation(nullptr, reinterpret_cast<const UInt8 *>(path), std::strlen(path), false);
    CFErrorRef error = nullptr;
    bool ok = registerFonts(url, &error);
    if (error) CFRelease(error);
    uint32_t container = 0;
    if (ok) {
        container = nextFontContainer++;
        fontContainers[container] = url;
    } else if (url) {
        CFRelease(url);
    }
    if (out) c.mem.write<uint32_t>(out, container);
    c.ret(ok ? 0 : uint32_t(kFnfErr));
}
// OSStatus ATSFontDeactivate(ATSFontContainerRef, ATSFontDeactivateOptions, ItemCount)
B32_THUNK(_ATSFontDeactivate) {
    uint32_t container = c.args.u32();
    c.args.u32();
    c.args.u32();
    if (auto it = fontContainers.find(container); it != fontContainers.end()) {
        CFErrorRef error = nullptr;
        CTFontManagerUnregisterFontsForURL(it->second, kCTFontManagerScopeProcess, &error);
        if (error) CFRelease(error);
        CFRelease(it->second);
        fontContainers.erase(it);
    }
    c.ret(0);
}

// OSErr PBHGetVInfoSync(HParmBlkPtr): ioNamePtr 18, ioVRefNum 22, ioVolIndex 28,
// ioVNmAlBlks 46, ioVAlBlkSiz 48, ioVFrBlk 62. An index above 0 enumerates, and
// past the last volume the answer is nsvErr, which is how callers stop.
namespace {
// PBHGetVInfoSync and PBXGetVolInfoSync: HVolumeParam and XVolumeParam share their layout (ioNamePtr 18, ioVRefNum
// 22, ioVolIndex 28, ioVNmAlBlks 46, ioVAlBlkSiz 48, ioVFrBlk 62); the X form adds ioVTotalBytes 122 and
// ioVFreeBytes 130 (64-bit). ioResult 16 gets the result too.
void volumeInfo(Call &c, bool extended) {
    constexpr int32_t kNoSuchVolume = -35;
    GuestAddr pb = c.args.ptr();
    int16_t index = c.mem.read<int16_t>(pb + 28), reference = c.mem.read<int16_t>(pb + 22);
    std::vector<Volume> volumes = mountedVolumes();
    int position = positionOf(volumes, index, reference);
    if (position < 0 || size_t(position) >= volumes.size()) {
        c.mem.write<int16_t>(pb + 16, int16_t(kNoSuchVolume));
        c.ret(uint32_t(kNoSuchVolume));
        return;
    }
    const Volume &volume = volumes[size_t(position)];
    struct statfs st;
    uint64_t total = 0, free = 0;
    if (::statfs(volume.mount.c_str(), &st) == 0) {
        total = uint64_t(st.f_blocks) * st.f_bsize;
        free = uint64_t(st.f_bavail) * st.f_bsize;
    }
    // The rest of the record, to ioVFndrInfo's end at 122, with the dates of the volume's top folder (30, 34), 'H+' at 64 and zeros for what
    // is not known. Left as they were, they had what was on the program's stack. MoreFiles' IndexedSearch adds up the volume's number, creation
    // date, blocks and file system ID to see whether a search goes on with the same volume, and iFileX's began again without end.
    std::memset(c.mem.ptr<uint8_t>(pb + 30), 0, 122 - 30);
    if (struct stat top; ::stat(volume.mount.c_str(), &top) == 0) {
        c.mem.write<uint32_t>(pb + 30, uint32_t(top.st_birthtimespec.tv_sec + 2082844800));
        c.mem.write<uint32_t>(pb + 34, uint32_t(top.st_mtimespec.tv_sec + 2082844800));
    }
    c.mem.write<uint16_t>(pb + 64, 0x482B);
    if (extended) {
        c.mem.write<uint64_t>(pb + 122, total);
        c.mem.write<uint64_t>(pb + 130, std::min(free, total));
    }
    // The sizes the block counts give stop at 2 GB, as they always did for the programs that multiply them out in
    // 32 bits: with more than that free, such a sum wraps round to something small.
    constexpr uint64_t kMostReported = 0x7FFFFFFF;
    total = std::min(total, kMostReported);
    free = std::min(free, total);
    uint32_t blockSize = uint32_t(std::max<uint64_t>(total / 65535 + 1, 512));
    if (GuestAddr name = c.mem.read<uint32_t>(pb + 18)) writePascal(c, name, volume.name, 27);
    c.mem.write<int16_t>(pb + 22, int16_t(-(position + 1)));
    c.mem.write<uint16_t>(pb + 46, uint16_t(std::min<uint64_t>(total / blockSize, 65535)));
    c.mem.write<uint32_t>(pb + 48, blockSize);
    c.mem.write<uint16_t>(pb + 62, uint16_t(std::min<uint64_t>(free / blockSize, 65535)));
    c.mem.write<int16_t>(pb + 16, 0);
    c.ret(0);
}
}  // namespace
B32_THUNK(_PBHGetVInfoSync) { volumeInfo(c, false); }
B32_THUNK(_PBXGetVolInfoSync) { volumeInfo(c, true); }

// OSErr FSGetVolumeInfo(FSVolumeRefNum volume, ItemCount index, FSVolumeRefNum *actualVolume,
//     FSVolumeInfoBitmap whichInfo, FSVolumeInfo *info, HFSUniStr255 *name, FSRef *rootDirectory):
// one of the volumes the classic calls number, as statfs has it. FSVolumeInfo is 2-byte aligned:
// four UTCDateTimes, fileCount 32, folderCount 36, totalBytes 40, freeBytes 48, blockSize 56,
// totalBlocks 60, freeBlocks 64, ... signature 120, 126 bytes in all. Only the sizes are known; the
// rest is zero.
namespace {
int32_t readVolumeInfo(Call &c, int16_t reference, uint32_t index, GuestAddr actual, GuestAddr info, GuestAddr name, GuestAddr root) {
    constexpr int32_t kNoSuchVolume = -35;
    std::vector<Volume> volumes = mountedVolumes();
    int position = positionOf(volumes, int16_t(index), reference);
    if (position < 0 || size_t(position) >= volumes.size()) return kNoSuchVolume;
    const Volume &volume = volumes[size_t(position)];
    if (actual) c.mem.write<int16_t>(actual, int16_t(-(position + 1)));
    if (info) {
        std::memset(c.mem.ptr<uint8_t>(info), 0, 126);
        struct statfs st;
        if (::statfs(volume.mount.c_str(), &st) == 0) {
            c.mem.write<uint64_t>(info + 40, uint64_t(st.f_blocks) * st.f_bsize);
            c.mem.write<uint64_t>(info + 48, uint64_t(st.f_bavail) * st.f_bsize);
            c.mem.write<uint32_t>(info + 56, st.f_bsize);
            c.mem.write<uint32_t>(info + 60, uint32_t(std::min<uint64_t>(st.f_blocks, UINT32_MAX)));
            c.mem.write<uint32_t>(info + 64, uint32_t(std::min<uint64_t>(st.f_bavail, UINT32_MAX)));
        }
        c.mem.write<uint16_t>(info + 120, 0x482B);  // 'H+'
    }
    if (name) {
        NSString *text = @(volume.name.c_str());
        NSUInteger length = MIN(text.length, NSUInteger(255));
        c.mem.write<uint16_t>(name, uint16_t(length));
        std::vector<UniChar> characters(length);
        [text getCharacters:characters.data() range:NSMakeRange(0, length)];
        c.mem.writeArray<UniChar>(name + 2, characters.data(), length);
    }
    if (root) {
        FSRef ref;
        if (FSPathMakeRef(reinterpret_cast<const UInt8 *>(volume.mount.c_str()), &ref, nullptr) == noErr)
            c.mem.copyIn(root, &ref, sizeof ref);
    }
    return 0;
}
}  // namespace
B32_THUNK(_FSGetVolumeInfo) {
    int16_t reference = int16_t(c.args.u32());
    uint32_t index = c.args.u32();
    GuestAddr actual = c.args.ptr();
    c.args.u32();  // whichInfo
    GuestAddr info = c.args.ptr(), name = c.args.ptr(), root = c.args.ptr();
    c.ret(uint32_t(readVolumeInfo(c, reference, index, actual, info, name, root)));
}
// OSErr PBGetVolumeInfoSync(FSVolumeInfoParam *): the same through a parameter block (Files.h, packed to 2): ioResult 16,
// ioVRefNum 22, volumeIndex 24, whichInfo 28, volumeInfo 32, volumeName 36, ref 40 (Molecular Mayhem).
B32_THUNK(_PBGetVolumeInfoSync) {
    GuestAddr pb = c.args.ptr();
    auto at = [&](uint32_t offset) { return c.mem.read<uint32_t>(pb + offset); };
    int32_t result = readVolumeInfo(c, c.mem.read<int16_t>(pb + 22), at(24), pb + 22, at(32), at(36), at(40));
    c.mem.write<int16_t>(pb + 16, int16_t(result));
    c.ret(uint32_t(result));
}

// OSErr PBHGetVolParmsSync(HParmBlkPtr): ioNamePtr 18, ioVRefNum 22, ioBuffer 32, ioReqCount 36,
// ioActCount 40. The GetVolParmsInfoBuffer (version 3, 2-byte aligned) says which device the volume is
// on: vMVersion 0, vMAttrib 2, vMLocalHand 6, vMServerAdr 10, vMVolumeGrade 14, vMForeignPrivID 18,
// vMExtendedAttributes 20, vMDeviceID 24 (a C string naming the BSD device, like "disk3s1").
B32_THUNK(_PBHGetVolParmsSync) {
    constexpr int32_t kNoSuchVolume = -35;
    constexpr uint32_t kInfoSize = 28;
    GuestAddr pb = c.args.ptr();
    int16_t reference = c.mem.read<int16_t>(pb + 22);
    GuestAddr buffer = c.mem.read<uint32_t>(pb + 32);
    uint32_t count = c.mem.read<uint32_t>(pb + 36);
    std::vector<Volume> volumes = mountedVolumes();
    int position = positionOf(volumes, 0, reference);
    if (position < 0 || size_t(position) >= volumes.size()) {
        c.ret(uint32_t(kNoSuchVolume));
        return;
    }
    // vMDeviceID points at the device's name, kept for as long as the guest runs.
    static std::unordered_map<std::string, GuestAddr> deviceNames;
    std::string device;
    struct statfs st;
    if (::statfs(volumes[size_t(position)].mount.c_str(), &st) == 0) {
        device = st.f_mntfromname;
        if (device.rfind("/dev/", 0) == 0) device.erase(0, 5);
        else device.clear();
    }
    GuestAddr deviceName = 0;
    if (!device.empty()) {
        GuestAddr &slot = deviceNames[device];
        if (!slot) {
            slot = c.heap.alloc(uint32_t(device.size() + 1));
            c.mem.copyIn(slot, device.c_str(), device.size() + 1);
        }
        deviceName = slot;
    }
    uint8_t info[kInfoSize] = {};
    auto put16 = [&](uint32_t at, uint16_t v) { std::memcpy(info + at, &v, 2); };
    auto put32 = [&](uint32_t at, uint32_t v) { std::memcpy(info + at, &v, 4); };
    put16(0, 3);          // vMVersion
    put32(2, 0);          // vMAttrib
    put32(14, 0);         // vMVolumeGrade
    put32(24, deviceName);  // vMDeviceID
    uint32_t written = std::min(count, kInfoSize);
    if (buffer && written) c.mem.copyIn(buffer, info, written);
    c.mem.write<uint32_t>(pb + 40, written);
    c.ret(0);
}

// OSErr PBHGetDirAccessSync(HParmBlkPtr): who may do what in a directory. ioACUser 31 (what the caller is
// denied: nothing), ioACOwnerID 36, ioACGroupID 40, ioACAccess 44 (see, read and write for owner, group
// and everyone, as the directory's own mode bits say).
B32_THUNK(_PBHGetDirAccessSync) {
    GuestAddr pb = c.args.ptr();
    int32_t dir = directoryOn(c.mem.read<int16_t>(pb + 22), c.mem.read<int32_t>(pb + 48));
    GuestAddr namePtr = c.mem.read<uint32_t>(pb + 18);
    std::string path = namePtr ? resolve(dir, pascalString(c, namePtr)) : pathForId(dir);
    struct stat st;
    if (::stat(path.c_str(), &st) != 0 || !S_ISDIR(st.st_mode)) {
        c.ret(uint32_t(kDirNFErr));
        return;
    }
    // Each byte: search 1, read 2, write 4. Unix has one bit for search and read's listing both.
    auto rights = [](mode_t bits) { return uint32_t((bits & 1 ? 1 : 0) | (bits & 4 ? 2 : 0) | (bits & 2 ? 4 : 0)); };
    uint32_t access = rights(st.st_mode >> 6) << 24 | rights(st.st_mode >> 6) << 16 | rights(st.st_mode >> 3) << 8 | rights(st.st_mode);
    c.mem.write<uint8_t>(pb + 31, 0);
    c.mem.write<int32_t>(pb + 36, int32_t(st.st_uid));
    c.mem.write<int32_t>(pb + 40, int32_t(st.st_gid));
    c.mem.write<uint32_t>(pb + 44, access);
    c.ret(0);
}

// OSStatus FMActivateFonts(const FSSpec *container, const FSFilter *, void *refCon, OptionBits): a game's own
// font file, made available to this process alone. FMDeactivateFonts takes the same arguments.
B32_THUNK(_FMActivateFonts) {
    std::string path = specPath(c, c.args.ptr());
    NSURL *url = [NSURL fileURLWithPath:@(path.c_str())];
    CTFontManagerRegisterFontsForURL((CFURLRef)url, kCTFontManagerScopeProcess, nullptr);
    c.ret(0);
}
B32_THUNK(_FMDeactivateFonts) {
    std::string path = specPath(c, c.args.ptr());
    NSURL *url = [NSURL fileURLWithPath:@(path.c_str())];
    CTFontManagerUnregisterFontsForURL((CFURLRef)url, kCTFontManagerScopeProcess, nullptr);
    c.ret(0);
}

// --- Resource Manager: the host's reads the files; handles are copied to the guest -------
// A wrapped app can't carry resource forks (code signing refuses them), so
// tools/make-app.sh puts each one in Contents/B32Guest/Forks as a plain file.

namespace {
std::unordered_map<Handle, GuestAddr> guestHandles;

// The size a handle was made or set to: the heap rounds a block up, and a classic program reads GetHandleSize
// as the data's length (a resource's, a string list's).
std::mutex handleSizesLock;
std::unordered_map<GuestAddr, uint32_t> handleSizes;  // by block
void setBlockSize(GuestAddr block, uint32_t size) {
    std::lock_guard guard(handleSizesLock);
    handleSizes[block] = size;
}
uint32_t blockSize(Call &c, GuestAddr block) {
    if (!block) return 0;
    {
        std::lock_guard guard(handleSizesLock);
        if (auto it = handleSizes.find(block); it != handleSizes.end() && c.heap.sizeOf(block)) return it->second;
    }
    return c.heap.sizeOf(block);
}
// A new handle of `size` zeroed bytes.
GuestAddr newGuestHandle(Call &c, uint32_t size) {
    GuestAddr master = c.heap.calloc(1, 4), block = c.heap.calloc(1, size ? size : 1);
    c.mem.write<uint32_t>(master, block);
    setBlockSize(block, size);
    return master;
}
// A guest Pascal string's bytes as they are (a resource's name is bytes, not text).
void rawPascal(Call &c, GuestAddr p, Str255 out) {
    out[0] = p ? c.mem.read<uint8_t>(p) : 0;
    if (out[0]) std::memcpy(out + 1, c.mem.ptr<uint8_t>(p + 1), out[0]);
}
// The host resource a guest handle is a copy of, or nullptr.
Handle hostHandleOf(GuestAddr guest) {
    for (auto &[host, g] : guestHandles)
        if (g == guest) return host;
    return nullptr;
}
// The guest's bytes put back into the host's handle, for writing.
void syncToHost(Call &c, Handle host, GuestAddr guest) {
    GuestAddr block = c.mem.read<uint32_t>(guest);
    uint32_t size = blockSize(c, block);
    SetHandleSize(host, Size(size));
    if (MemError() == noErr && size) std::memcpy(*host, c.mem.ptr<uint8_t>(block), size);
}

// The file a plain-file copy of a resource fork (B32Guest/Forks/...) belongs to: the guest's own file under B32Guest
// (Forks/MacOS/X: B32Guest/MacOS/X), else the one under Contents (Forks/Resources/X: Resources/X); `path` itself when
// it is no such copy. An open resource file read from the copy is described as its owner, so a program that finds
// its folder from its resource file's (Director's projector, Subway Scramble) finds its own.
std::string forkOwner(const std::string &path) {
    // A resource fork read in place (a program run from where it is, with B32_LINK_GUEST: ClarusCrate's wrappers):
    // the file is the path without its "/..namedfork/rsrc". Its folder had been "IMLLib/..namedfork", and Subway
    // Scramble's projector, looking for its Xtras from there, read past its stack.
    static const std::string named = "/..namedfork/rsrc";
    if (path.size() > named.size() && path.compare(path.size() - named.size(), named.size(), named) == 0)
        return path.substr(0, path.size() - named.size());
    NSString *contents = [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"Contents"];
    NSString *forks = [contents stringByAppendingPathComponent:@"B32Guest/Forks/"];
    NSString *full = @(path.c_str());
    if (![full hasPrefix:forks]) return path;
    NSString *relative = [full substringFromIndex:forks.length];
    // The program's files by their links in Contents/MacOS first, where the program runs from (tools/make-app.sh).
    NSString *own = [contents stringByAppendingPathComponent:relative];
    if ([relative hasPrefix:@"MacOS/"] && [NSFileManager.defaultManager fileExistsAtPath:own]) return own.fileSystemRepresentation;
    NSString *guest = [[contents stringByAppendingPathComponent:@"B32Guest"] stringByAppendingPathComponent:relative];
    if ([NSFileManager.defaultManager fileExistsAtPath:guest]) return guest.fileSystemRepresentation;
    return [NSFileManager.defaultManager fileExistsAtPath:own] ? own.fileSystemRepresentation : path;
}

std::string forkPath(const std::string &path) {
    NSString *contents = [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"Contents"];
    NSString *full = @(path.c_str());
    if (![full hasPrefix:contents]) return "";
    NSString *relative = [full substringFromIndex:contents.length + 1];
    // The guest's own files (B32Guest/MacOS/...) have their forks under the guest's layout (Forks/MacOS/...).
    if ([relative hasPrefix:@"B32Guest/"]) relative = [relative substringFromIndex:9];
    NSString *fork = [[contents stringByAppendingPathComponent:@"B32Guest/Forks"] stringByAppendingPathComponent:relative];
    return [NSFileManager.defaultManager fileExistsAtPath:fork] ? fork.fileSystemRepresentation : "";
}

// A guest Handle: a pointer to a pointer to the bytes.
// A resource's bytes as its file holds them. The host's Resource Manager swaps Apple's own types (STR#, DITL, crsr,
// snd and others; checked 1 December 2026 on Cythera's forks: a STR# count of 00 04 came back as 04 00) into the
// host's order for a little-endian program, which a big-endian guest must not see (and resourceBytes' readers,
// which read the Mac's order, for either guest), and there is no call left that
// turns it off (RegisterResourceEndianFilter is not in Mac OS X). So the guest's copy is read from the file: the
// resource map of the fork the resource came from, found through its file reference number. False when it isn't
// in a file (a resource the program added) or the fork can't be read.
struct ForkMap {
    struct timespec modified{};
    std::unordered_map<uint64_t, std::pair<uint32_t, uint32_t>> where;  // (type << 16 | id): data offset, length
};
std::mutex forkMapsLock;
std::unordered_map<std::string, ForkMap> forkMaps;
bool rawResource(Handle host, std::vector<uint8_t> &out) {
    ResID id;
    ResType type;
    Str255 name;
    GetResInfo(host, &id, &type, name);
    if (ResError() != noErr) return false;
    ResFileRefNum file = HomeResFile(host);
    if (file <= 0) return false;
    FSRef ref;
    HFSUniStr255 forkName;
    if (FSGetForkCBInfo(file, 0, nullptr, nullptr, nullptr, &ref, &forkName) != noErr) return false;
    UInt8 pathBytes[1024];
    if (FSRefMakePath(&ref, pathBytes, sizeof pathBytes) != noErr) return false;
    std::string path = reinterpret_cast<char *>(pathBytes);
    HFSUniStr255 resourceForkName;
    FSGetResourceForkName(&resourceForkName);
    if (forkName.length == resourceForkName.length &&
        std::memcmp(forkName.unicode, resourceForkName.unicode, forkName.length * sizeof(UniChar)) == 0)
        path += "/..namedfork/rsrc";
    struct stat st{};
    if (::stat(path.c_str(), &st) != 0) return false;
    std::lock_guard guard(forkMapsLock);
    ForkMap &map = forkMaps[path];
    FILE *f = fopen(path.c_str(), "rb");
    if (!f) return false;
    auto be16 = [](const uint8_t *p) { return uint32_t(p[0] << 8 | p[1]); };
    auto be32 = [](const uint8_t *p) { return uint32_t(p[0]) << 24 | uint32_t(p[1]) << 16 | uint32_t(p[2]) << 8 | p[3]; };
    uint8_t header[16];
    bool ok = fread(header, 1, 16, f) == 16;
    uint32_t dataOffset = ok ? be32(header) : 0;
    if (ok && (map.where.empty() || map.modified.tv_sec != st.st_mtimespec.tv_sec || map.modified.tv_nsec != st.st_mtimespec.tv_nsec)) {
        map.where.clear();
        map.modified = st.st_mtimespec;
        uint32_t mapOffset = be32(header + 4), mapLength = be32(header + 12);
        std::vector<uint8_t> m(mapLength);
        ok = fseek(f, long(mapOffset), SEEK_SET) == 0 && fread(m.data(), 1, mapLength, f) == mapLength && mapLength >= 30;
        if (ok) {
            uint32_t typeList = be16(&m[24]), types = (be16(&m[typeList]) + 1) & 0xFFFF;
            for (uint32_t i = 0; i < types && typeList + 10 + 8 * i <= mapLength; i++) {
                const uint8_t *t = &m[typeList + 2 + 8 * i];
                uint32_t count = be16(t + 4) + 1, refs = typeList + be16(t + 6);
                for (uint32_t j = 0; j < count && refs + 12 * j + 8 <= mapLength; j++) {
                    const uint8_t *r = &m[refs + 12 * j];
                    uint32_t at = dataOffset + (be32(r + 4) & 0xFFFFFF);
                    uint8_t length[4];
                    if (fseek(f, long(at), SEEK_SET) != 0 || fread(length, 1, 4, f) != 4) continue;
                    map.where[uint64_t(be32(t)) << 16 | be16(r)] = {at + 4, be32(length)};
                }
            }
        }
    }
    auto it = map.where.find(uint64_t(type) << 16 | uint16_t(id));
    ok = ok && it != map.where.end();
    if (ok) {
        out.resize(it->second.second);
        ok = fseek(f, long(it->second.first), SEEK_SET) == 0 && fread(out.data(), 1, out.size(), f) == out.size();
    }
    fclose(f);
    return ok;
}
// The guest's copy of a loaded resource's bytes, put under `master`.
// The program's flipper for the resource's type (CoreEndianInstallFlipper) run on the guest's copy: an i386 guest
// only. CoreEndianFlipProc(OSType domain, OSType type, short id, void *data, ByteCount size, Boolean currentlyNative,
// void *refcon).
void flipForGuest(Call &c, Handle host, GuestAddr bytes, uint32_t size) {
#if defined(B32_GUEST_BIG_ENDIAN)
    (void)c, (void)host, (void)bytes, (void)size;
#else
    ResID id = 0;
    ResType type = 0;
    Str255 name;
    GetResInfo(host, &id, &type, name);
    uint32_t proc = 0, refcon = 0;
    if (ResError() != noErr || !type || !b32::appkit::resourceFlipper(type, proc, refcon)) return;
    c.cpu.call(proc, {'rsrc', uint32_t(type), uint32_t(uint16_t(id)), bytes, size, 0u, refcon});
#endif
}
void fillGuestHandle(Call &c, Handle host, GuestAddr master) {
    Size size = GetHandleSize(host);
    const void *from = *host;
#if defined(B32_GUEST_BIG_ENDIAN)
    std::vector<uint8_t> raw;
    if (rawResource(host, raw) && Size(raw.size()) == size) from = raw.data();
#endif
    GuestAddr bytes = c.heap.alloc(uint32_t(std::max<Size>(size, 1)));
    c.mem.copyIn(bytes, from, size_t(size));
    flipForGuest(c, host, bytes, uint32_t(size));
    c.mem.write<uint32_t>(master, bytes);
    setBlockSize(bytes, uint32_t(size));
}
// A resource the host hasn't loaded (SetResLoad(false)) is an empty handle, its master pointer NIL, as the Resource
// Manager gave it, until LoadResource or a later GetResource loads it (Director's IMLLib tests each Xtra's 'MXcf' so,
// and reads an empty one as no code for this machine).
// A resource the program released comes from the file again when it is next asked for, whatever the program did to its copy (VISE X swaps its 'INL#' to the
// Mac's order in place each time it loads it). The copy stays readable until then.
std::unordered_set<GuestAddr> releasedHandles;
GuestAddr toGuestHandle(Call &c, Handle host) {
    if (!host) return 0;
    if (auto it = guestHandles.find(host); it != guestHandles.end()) {
        const bool again = releasedHandles.erase(it->second) != 0;
        if (*host && (again || !c.mem.read<uint32_t>(it->second))) fillGuestHandle(c, host, it->second);
        return it->second;
    }
    if (!*host) {
        GuestAddr master = c.heap.calloc(1, 4);
        guestHandles[host] = master;
        return master;
    }
    Size size = GetHandleSize(host);
    const void *from = *host;
#if defined(B32_GUEST_BIG_ENDIAN)
    std::vector<uint8_t> raw;
    if (rawResource(host, raw) && Size(raw.size()) == size) from = raw.data();
#endif
    GuestAddr bytes = c.heap.alloc(uint32_t(std::max<Size>(size, 1))), master = c.heap.calloc(1, 4);
    c.mem.copyIn(bytes, from, size_t(size));
    flipForGuest(c, host, bytes, uint32_t(size));
    c.mem.write<uint32_t>(master, bytes);
    setBlockSize(bytes, uint32_t(size));
    guestHandles[host] = master;
    return master;
}
}  // namespace

namespace {
// A file's resource fork, opened by the host's Resource Manager: the wrapped copy's plain-file copy of it
// when the file is in the bundle, else the file's own.
ResFileRefNum openResFile(const FSRef *ref, SInt8 permission) {
    UInt8 path[1024];
    ResFileRefNum number = -1;
    if (FSRefMakePath(ref, path, sizeof path) == noErr) {
        std::string fork = forkPath(reinterpret_cast<char *>(path));
        FSRef forkRef;
        if (!fork.empty() && FSPathMakeRef(reinterpret_cast<const UInt8 *>(fork.c_str()), &forkRef, nullptr) == noErr) {
            HFSUniStr255 dataFork;
            FSGetDataForkName(&dataFork);
            FSOpenResourceFile(&forkRef, dataFork.length, dataFork.unicode, fsRdPerm, &number);
        } else {
            number = FSOpenResFile(ref, permission);
        }
    }
    return number;
}
}  // namespace
// The application's resource file, as LMGetCurApRefNum gives it: the program's own fork, or with none the first of its
// bundle's resource files.
namespace {
std::atomic<int16_t> applicationResFile{0};
}  // namespace
// short LMGetCurApRefNum(void): REALbasic's runtime makes it current to look for its plugins ('PLCN'); 0, the System
// file, had none (Turing Time: "can't find plugin method BevelButton.DeleteAllRows").
B32_THUNK(_LMGetCurApRefNum) { c.ret(uint32_t(int32_t(applicationResFile.load()))); }
// A program's own resource fork is the application's resource file, opened at launch and made current, as the
// Process Manager did (Zoombinis Island Odyssey's alerts and dialogs are there).
void b32::openProgramResources(Runtime &, const std::string &path) {
    FSRef ref;
    if (FSPathMakeRef(reinterpret_cast<const UInt8 *>(path.c_str()), &ref, nullptr) != noErr) return;
    ResFileRefNum number = openResFile(&ref, fsRdPerm);
    if (number > 0) {
        UseResFile(number);
        applicationResFile = number;
        log("the program's resources: file %d", number);
    }
    // A packaged program keeps its resources in its bundle, Resources/<program>.rsrc and the localized ones in
    // Resources/<language>.lproj/*.rsrc, resource files in data forks, which Mac OS X opened for it at launch
    // (Iconographer's strings and dialogs are there; its own fork holds only 'cfrg' and 'SIZE'). Here the guest's
    // bundle is under B32Guest, beside its MacOS folder. Opened after the program's fork, so they come first.
    std::string macos = path.substr(0, path.rfind('/'));
    std::string resources = macos.substr(0, macos.rfind('/')) + "/Resources";
    std::string leaf = path.substr(path.rfind('/') + 1);
    std::vector<std::string> files = {resources + "/" + leaf + ".rsrc"};
    for (NSString *lproj in @[ @"English.lproj", @"en.lproj" ]) {
        NSString *dir = [@(resources.c_str()) stringByAppendingPathComponent:lproj];
        for (NSString *name in [NSFileManager.defaultManager contentsOfDirectoryAtPath:dir error:nil])
            if ([name.pathExtension isEqualToString:@"rsrc"]) files.push_back([dir stringByAppendingPathComponent:name].fileSystemRepresentation);
    }
    for (const std::string &file : files) {
        FSRef fileRef;
        HFSUniStr255 dataFork;
        FSGetDataForkName(&dataFork);
        ResFileRefNum bundled = -1;
        if (FSPathMakeRef(reinterpret_cast<const UInt8 *>(file.c_str()), &fileRef, nullptr) == noErr &&
            FSOpenResourceFile(&fileRef, dataFork.length, dataFork.unicode, fsRdPerm, &bundled) == noErr && bundled > 0) {
            UseResFile(bundled);
            if (applicationResFile == 0) applicationResFile = bundled;
            log("the bundle's resources %s: file %d", file.c_str(), bundled);
        }
    }
}
// OSErr ResolveAlias(const FSSpec *fromFile, AliasHandle, FSSpec *target, Boolean *wasChanged): by the record's
// relative part, since the folders it names were the maker's. An AliasRecord (version 2, big-endian; read from
// Nanosaur 2's skeletons): target name a Str63 at 50, nlvlFrom at 130 (levels up from fromFile to the folder
// both share) and nlvlTo at 132 (levels down from there to the target), then tagged data from 150, tag 0 the
// target's folder's name. The target is looked for under the shared folder, through that folder name where it
// is one level below, else at the depth nlvlTo says; with no fromFile, at the record's POSIX path (tag 18).
namespace {
// The path of the alias record's target as above, fromPath the file it is relative to ("" for none), or "".
std::string resolveAliasPath(Call &c, const std::string &fromPath, GuestAddr alias) {
    auto be16 = [&](uint32_t at) { return uint16_t(c.mem.read<uint8_t>(alias + at) << 8 | c.mem.read<uint8_t>(alias + at + 1)); };
    uint16_t size = be16(4);
    std::string name = macRomanToUtf8(c.mem.ptr<char>(alias + 51), std::min<uint8_t>(c.mem.read<uint8_t>(alias + 50), 63));
    int up = be16(130), down = be16(132);
    std::string folderName, posixPath;
    for (uint32_t at = 150; at + 4 <= size;) {
        int16_t tag = int16_t(be16(at));
        uint16_t length = be16(at + 2);
        if (tag == -1) break;
        std::string value(c.mem.ptr<char>(alias + at + 4), length);
        if (tag == 0) folderName = macRomanToUtf8(value.data(), value.size());
        if (tag == 18) posixPath = value;
        at += 4 + length + (length & 1);
    }
    std::string found;
    if (!fromPath.empty() && up >= 1 && up != 0xffff) {
        std::string base = parentOf(fromPath);
        for (int i = 1; i < up; i++) base = parentOf(base);
        if (down <= 1) {
            found = base + "/" + name;
        } else if (down == 2 && !folderName.empty() && exists(base + "/" + folderName + "/" + name)) {
            found = base + "/" + folderName + "/" + name;
        } else {
            NSDirectoryEnumerator *walk = [NSFileManager.defaultManager enumeratorAtPath:@(base.c_str())];
            for (NSString *relative in walk) {
                if (walk.level > down) [walk skipDescendants];
                if ([relative.lastPathComponent isEqualToString:@(name.c_str())] && walk.level == down) {
                    found = base + "/" + relative.fileSystemRepresentation;
                    break;
                }
            }
        }
    } else if (!posixPath.empty()) {
        found = posixPath;
    }
    if (found.empty() || !exists(found)) {
        log("ResolveAlias: %s not found", name.c_str());
        return "";
    }
    return found;
}
}  // namespace
B32_THUNK(_ResolveAlias) {
    GuestAddr from = c.args.ptr(), handle = c.args.ptr(), target = c.args.ptr(), changed = c.args.ptr();
    GuestAddr alias = handle ? c.mem.read<uint32_t>(handle) : 0;
    if (changed) c.mem.write<uint8_t>(changed, 0);
    if (!alias || !target) return c.ret(uint32_t(kParamErr));
    std::string found = resolveAliasPath(c, from ? specPath(c, from) : "", alias);
    if (found.empty()) return c.ret(uint32_t(kFnfErr));
    writeSpec(c, target, found);
    c.ret(0);
}
// OSErr FSResolveAlias(const FSRef *fromFile, AliasHandle, FSRef *target, Boolean *wasChanged): the same, by FSRefs
// (Angband's last savefile).
B32_THUNK(_FSResolveAlias) {
    GuestAddr from = c.args.ptr(), handle = c.args.ptr(), target = c.args.ptr(), changed = c.args.ptr();
    GuestAddr alias = handle ? c.mem.read<uint32_t>(handle) : 0;
    if (changed) c.mem.write<uint8_t>(changed, 0);
    if (!alias || !target) return c.ret(uint32_t(kParamErr));
    char fromPath[PATH_MAX] = "";
    if (from) FSRefMakePath(fsRef(c, from), reinterpret_cast<uint8_t *>(fromPath), sizeof fromPath);
    std::string found = resolveAliasPath(c, fromPath, alias);
    if (found.empty()) return c.ret(uint32_t(kFnfErr));
    c.ret(uint32_t(int32_t(refForSpecPath(found, fsRef(c, target)))));
}
// OSErr FSResolveAliasWithMountFlags(from, alias, target, wasChanged, unsigned long mountFlags): the same, with nothing to mount
// (DiskCatalogMaker).
B32_THUNK(_FSResolveAliasWithMountFlags) { thunk__FSResolveAlias(c); }
// OSErr MatchAlias(const FSSpec *fromFile, unsigned long rules, AliasHandle, short *count, FSSpecArrayPtr list, Boolean *needsUpdate,
// AliasFilterUPP, void *): the one file the alias resolves to, where the program gives room for more (Name Validator).
B32_THUNK(_MatchAlias) {
    GuestAddr from = c.args.ptr();
    c.args.u32();
    GuestAddr alias = c.args.ptr(), count = c.args.ptr(), list = c.args.ptr(), needsUpdate = c.args.ptr();
    const std::string found = alias ? resolveAliasPath(c, from ? specPath(c, from) : "", c.mem.read<uint32_t>(alias)) : "";
    if (needsUpdate) c.mem.write<uint8_t>(needsUpdate, 0);
    const bool room = count && c.mem.read<int16_t>(count) > 0;
    if (count) c.mem.write<int16_t>(count, found.empty() || !room ? 0 : 1);
    if (found.empty()) return c.ret(uint32_t(kFnfErr));
    if (room && list) b32::appkit::writeFileSpec(c, list, found);
    c.ret(0);
}
// OSErr NewAlias(const FSSpec *fromFile, const FSSpec *target, AliasHandle *): a version 2 record (see ResolveAlias)
// that names the target and holds its POSIX path (tag 18), its relative levels unknown (0xFFFF), so ResolveAlias
// finds it by the path. Big-endian, as the record is on disk.
void newAlias(Call &c, const std::string &path, GuestAddr out);
B32_THUNK(_NewAlias) {
    c.args.ptr();
    std::string path = specPath(c, c.args.ptr());
    GuestAddr out = c.args.ptr();
    if (!out) return c.ret(uint32_t(kParamErr));
    newAlias(c, path, out);
    c.ret(0);
}
// OSErr FSNewAlias(const FSRef *fromFile, const FSRef *target, AliasHandle *): the same record, from an FSRef.
B32_THUNK(_FSNewAlias) {
    c.args.ptr();
    GuestAddr target = c.args.ptr(), out = c.args.ptr();
    char path[PATH_MAX];
    if (!out || !target) return c.ret(uint32_t(kParamErr));
    if (FSRefMakePath(fsRef(c, target), reinterpret_cast<uint8_t *>(path), sizeof path) != noErr) return c.ret(uint32_t(kFnfErr));
    newAlias(c, path, out);
    c.ret(0);
}
// OSErr NewAliasMinimalFromFullPath(short fullPathLength, const void *fullPath, ConstStr32Param zoneName,
// ConstStr31Param serverName, AliasHandle *): the same record, from a full HFS path ("Volume:Folder:File", Mac Roman;
// the target need not exist) (Word Challenge Extreme).
B32_THUNK(_NewAliasMinimalFromFullPath) {
    int16_t length = int16_t(c.args.u32());
    GuestAddr full = c.args.ptr();
    c.args.ptr();
    c.args.ptr();
    GuestAddr out = c.args.ptr();
    if (!out || !full || length <= 0) return c.ret(uint32_t(kParamErr));
    std::string name = macRomanToUtf8(c.mem.ptr<char>(full), size_t(length));
    newAlias(c, name[0] == '/' ? name : resolve(0, name), out);
    c.ret(0);
}
void newAlias(Call &c, const std::string &path, GuestAddr out) {
    std::string name = path.substr(path.find_last_of('/') + 1);
    uint32_t pathLength = uint32_t(path.size()), size = 150 + 4 + pathLength + (pathLength & 1) + 4;
    std::vector<uint8_t> record(size, 0);
    auto put16 = [&](uint32_t at, uint16_t v) { record[at] = uint8_t(v >> 8), record[at + 1] = uint8_t(v); };
    put16(4, uint16_t(size));
    put16(6, 2);
    NSData *macName = [@(name.c_str()) dataUsingEncoding:NSMacOSRomanStringEncoding allowLossyConversion:YES];
    record[50] = uint8_t(std::min<NSUInteger>(macName.length, 63));
    std::memcpy(&record[51], macName.bytes, record[50]);
    put16(130, 0xFFFF);
    put16(132, 0xFFFF);
    put16(150, 18);
    put16(152, uint16_t(pathLength));
    std::memcpy(&record[154], path.data(), pathLength);
    put16(154 + pathLength + (pathLength & 1), 0xFFFF);
    GuestAddr handle = newGuestHandle(c, size);
    c.mem.copyIn(c.mem.read<uint32_t>(handle), record.data(), size);
    c.mem.write<uint32_t>(out, handle);
}
// OSStatus FSPathCopyObjectSync(const char *source, const char *destinationFolder, CFStringRef name, char **target,
// OptionBits) (10.4u Files.h): a copy of the file or folder into the folder, under the name given or its own,
// replacing one there only with kFSFileOperationOverwrite (1); the target's path in memory the caller frees
// (Pac the Man X).
B32_THUNK(_FSPathCopyObjectSync) {
    GuestAddr source = c.args.ptr(), folder = c.args.ptr();
    NSString *name = (NSString *)c.rt.bridge().toHost(c.args.ptr());
    GuestAddr targetOut = c.args.ptr();
    uint32_t options = c.args.u32();
    if (!source || !folder) return c.ret(uint32_t(kParamErr));
    NSString *from = [NSString stringWithUTF8String:c.mem.cstr(source)];
    NSString *into = [NSString stringWithUTF8String:c.mem.cstr(folder)];
    if (![name isKindOfClass:[NSString class]]) name = from.lastPathComponent;
    NSString *to = [into stringByAppendingPathComponent:name];
    NSFileManager *files = NSFileManager.defaultManager;
    if (![files fileExistsAtPath:from]) return c.ret(uint32_t(kFnfErr));
    if ([files fileExistsAtPath:to]) {
        if (!(options & 1)) return c.ret(uint32_t(-48));  // dupFNErr
        [files removeItemAtPath:to error:nil];
    }
    if (![files copyItemAtPath:from toPath:to error:nil]) return c.ret(uint32_t(-36));  // ioErr
    if (targetOut) {
        const char *path = to.fileSystemRepresentation;
        uint32_t length = uint32_t(strlen(path)) + 1;
        GuestAddr copy = c.heap.calloc(1, length);
        c.mem.copyIn(copy, path, length);
        c.mem.write<uint32_t>(targetOut, copy);
    }
    c.ret(0);
}
// ResFileRefNum FSOpenResFile(const FSRef *, SInt8 permission)
B32_THUNK(_FSOpenResFile) {
    const FSRef *ref = fsRef(c, c.args.ptr());
    SInt8 permission = SInt8(c.args.u32());
    c.ret(uint32_t(int32_t(openResFile(ref, permission))));
}
// Boolean FSResourceFileAlreadyOpen(const FSRef *, Boolean *inChain, SInt16 *refNum) (Paint it!)
B32_THUNK(_FSResourceFileAlreadyOpen) {
    const FSRef *ref = fsRef(c, c.args.ptr());
    GuestAddr inChain = c.args.ptr(), number = c.args.ptr();
    Boolean chained = false;
    ResFileRefNum file = -1;
    Boolean open = ref && FSResourceFileAlreadyOpen(ref, &chained, &file);
    if (inChain) c.mem.write<uint8_t>(inChain, chained);
    if (number) c.mem.write<uint16_t>(number, uint16_t(file));
    c.ret(open);
}
// OSErr FSOpenResourceFile(const FSRef *, UniCharCount forkNameLength, const UniChar *forkName, SInt8 permissions,
// ResFileRefNum *refNum): resources in the named fork, the data fork (a .rsrc file) or the resource fork (as
// FSOpenResFile). The fork's name is read in the guest's byte order (Rocky The Monkey, BlitzMax).
B32_THUNK(_FSOpenResourceFile) {
    const FSRef *ref = fsRef(c, c.args.ptr());
    uint32_t length = c.args.u32();
    GuestAddr name = c.args.ptr();
    SInt8 permission = SInt8(c.args.u32());
    GuestAddr out = c.args.ptr();
    std::vector<UniChar> fork;
    for (uint32_t i = 0; name && i < length && i < 255; i++) fork.push_back(c.mem.read<uint16_t>(name + i * 2));
    HFSUniStr255 resourceFork;
    FSGetResourceForkName(&resourceFork);
    bool isResourceFork = fork.size() == resourceFork.length &&
                          std::equal(fork.begin(), fork.end(), resourceFork.unicode);
    ResFileRefNum number = -1;
    OSErr error = noErr;
    if (!ref) error = paramErr;
    else if (isResourceFork) {
        number = openResFile(ref, permission);
        error = number == -1 ? (ResError() ?: OSErr(eofErr)) : noErr;
    } else {
        error = FSOpenResourceFile(ref, fork.size(), fork.data(), permission, &number);
    }
    static const bool trace = getenv("B32_TRACE_RESFILES") != nullptr;
    if (trace || error) {
        UInt8 path[1024] = {};
        if (ref) FSRefMakePath(ref, path, sizeof path);
        log("FSOpenResourceFile(%s, %s fork) = %d, file %d", path, isResourceFork ? "resource" : fork.empty() ? "unnamed" : "data",
            error, number);
    }
    if (out) c.mem.write<uint16_t>(out, uint16_t(error ? -1 : number));
    c.ret(uint32_t(int32_t(error)));
}
// ResFileRefNum FSpOpenResFile(const FSSpec *, SInt8 permission) (Nanosaur 2's skeletons and terrain)
B32_THUNK(_FSpOpenResFile) {
    std::string path = specPath(c, c.args.ptr());
    SInt8 permission = SInt8(c.args.u32());
    FSRef ref;
    ResFileRefNum number = -1;
    if (FSPathMakeRef(reinterpret_cast<const UInt8 *>(path.c_str()), &ref, nullptr) == noErr) number = openResFile(&ref, permission);
    static const bool trace = getenv("B32_TRACE_RESFILES") != nullptr;
    if (number == -1) log("FSpOpenResFile(%s): not opened", path.c_str());
    else if (trace) log("FSpOpenResFile(%s) -> %d", path.c_str(), number);
    c.ret(uint32_t(int32_t(number)));
}
B32_THUNK(_Count1Resources) { c.ret(uint32_t(Count1Resources(ResType(c.args.u32())))); }
B32_THUNK(_CountResources) { c.ret(uint32_t(CountResources(ResType(c.args.u32())))); }
// void DetachResource(Handle): the guest's copy becomes its own; a later Get makes a new one.
B32_THUNK(_DetachResource) {
    GuestAddr guest = c.args.ptr();
    for (auto it = guestHandles.begin(); it != guestHandles.end(); ++it)
        if (it->second == guest) {
            guestHandles.erase(it);
            break;
        }
}
B32_THUNK(_UseResFile) {
    ResFileRefNum number = ResFileRefNum(int16_t(c.args.u32()));
    static const bool trace = getenv("B32_TRACE_RESFILES") != nullptr;
    if (trace) log("UseResFile(%d)", number);
    UseResFile(number);
}
B32_THUNK(_CurResFile) { c.ret(uint32_t(int32_t(CurResFile()))); }
// OSErr GetTopResourceFile(ResFileRefNum *): the host's Resource Manager answers, as for CurResFile (Kill Monty).
B32_THUNK(_GetTopResourceFile) {
    GuestAddr out = c.args.ptr();
    ResFileRefNum top = 0;
    OSErr err = GetTopResourceFile(&top);
    if (out) c.mem.write<int16_t>(out, top);
    c.ret(uint32_t(int32_t(err)));
}
// OSErr GetNextResourceFile(ResFileRefNum, ResFileRefNum *next): the host's Resource Manager answers (Kill Monty).
B32_THUNK(_GetNextResourceFile) {
    ResFileRefNum current = ResFileRefNum(int16_t(c.args.u32()));
    GuestAddr out = c.args.ptr();
    ResFileRefNum next = 0;
    OSErr err = GetNextResourceFile(current, &next);
    if (out) c.mem.write<int16_t>(out, next);
    c.ret(uint32_t(int32_t(err)));
}
B32_THUNK(_CloseResFile) {
    ResFileRefNum number = ResFileRefNum(int16_t(c.args.u32()));
    static const bool trace = getenv("B32_TRACE_RESFILES") != nullptr;
    if (trace) log("CloseResFile(%d)", number);
    // The file's resources go with it, and the host may hand their addresses to the next file's: the guest
    // copies made for them are forgotten, or a later resource would come back as an earlier file's copy
    // (Nanosaur 2's skeletons: Wormhole's 'Hedr' read as an earlier skeleton's, with more bones than it has).
    for (auto it = guestHandles.begin(); it != guestHandles.end();)
        if (HomeResFile(it->first) == number) {
            if (GetResAttrs(it->first) & resChanged) syncToHost(c, it->first, it->second);  // changed: written as the guest has it
            it = guestHandles.erase(it);
        }
        else ++it;
    CloseResFile(number);
}
// A 'uchr' (keyboard layout) is the host's current layout, in the host's byte order: a program only hands it to
// UCKeyTranslate, which reads it on the host (Key Caps asks the System file for the keyboard script's). A copy of a
// host file's own 'uchr' in guest memory is no longer in the order UCKeyTranslate reads. ResError then says it was
// found (Key Caps keeps the handle only so).
GuestAddr b32_hostUchrHandle(Call &c);
namespace {
thread_local bool uchrFromHost = false;
GuestAddr hostUchr(Call &c) {
    uchrFromHost = true;
    return b32_hostUchrHandle(c);
}
}  // namespace
B32_THUNK(_ResError) { c.ret(uchrFromHost ? 0 : uint32_t(int32_t(ResError()))); }
B32_THUNK(_GetResource) {
    uint32_t type = c.args.u32();
    ResID id = ResID(int16_t(c.args.u32()));
    uchrFromHost = false;
    if (type == 'uchr') return c.ret(hostUchr(c));
    Handle h = GetResource(type, id);
    if (!h) log("GetResource('%c%c%c%c', %d): none (ResError %d, file %d)", char(type >> 24), char(type >> 16), char(type >> 8),
                char(type), id, ResError(), CurResFile());
    c.ret(toGuestHandle(c, h));
}
// CTabHandle GetCTable(short id): the 'clut' resource of that id, else (as for 8, the system's 256 colours) the
// standard palette: the 6 x 6 x 6 cube from white down (215 colours), then ramps of red, green, blue and grey
// (10 each, the cube's levels left out) and black. CTab: ctSeed, ctFlags, ctSize (entries - 1), then
// ColorSpec { value, red, green, blue } of 8 bytes each.
B32_THUNK(_GetCTable) {
    int16_t id = int16_t(c.args.u32());
    if (Handle h = GetResource('clut', id)) return c.ret(toGuestHandle(c, h));
    std::vector<uint16_t> colours;  // r, g, b triples
    // The grey tables, the depth plus 32 (QuickDraw's reference: "black, 14 shades of gray, white" for 36 and so on),
    // and 1, the 1-bit table: even steps from white at 0 to black at the last, as a 1-bit map's set bit is black.
    // Director's Text Xtra draws its glyphs as 4-bit greys (36) into an 8-bit grey line (40) whose values it reads as
    // ink: from the colour table below in their place, its text came out faint (Subway Scramble, 9 December 2026).
    if (id == 1 || id == 33 || id == 34 || id == 36 || id == 40) {
        uint32_t levels = id == 1 ? 2 : 1u << (id - 32);
        for (uint32_t i = 0; i < levels; i++) {
            uint16_t v = uint16_t(0xFFFF - i * (0xFFFF / (levels - 1)));
            colours.insert(colours.end(), {v, v, v});
        }
    }
    if (colours.empty()) {
        const uint16_t cube[6] = {0xFFFF, 0xCCCC, 0x9999, 0x6666, 0x3333, 0x0000};
        for (int r = 0; r < 6; r++)
            for (int g = 0; g < 6; g++)
                for (int b = 0; b < 6; b++)
                    if (r < 5 || g < 5 || b < 5) colours.insert(colours.end(), {cube[r], cube[g], cube[b]});
        const uint16_t ramp[10] = {0xEEEE, 0xDDDD, 0xBBBB, 0xAAAA, 0x8888, 0x7777, 0x5555, 0x4444, 0x2222, 0x1111};
        for (int channel = 0; channel < 4; channel++)
            for (uint16_t level : ramp)
                colours.insert(colours.end(), {uint16_t(channel == 0 || channel == 3 ? level : 0),
                                               uint16_t(channel == 1 || channel == 3 ? level : 0),
                                               uint16_t(channel == 2 || channel == 3 ? level : 0)});
        colours.insert(colours.end(), {0, 0, 0});
    }
    uint32_t count = uint32_t(colours.size() / 3);
    GuestAddr table = c.heap.calloc(1, 8 + count * 8), handle = c.heap.calloc(1, 4);
    c.mem.write<uint32_t>(table, uint32_t(id));
    c.mem.write<uint16_t>(table + 6, uint16_t(count - 1));
    for (uint32_t i = 0; i < count; i++) {
        c.mem.write<uint16_t>(table + 8 + i * 8, uint16_t(i));
        for (uint32_t k = 0; k < 3; k++) c.mem.write<uint16_t>(table + 10 + i * 8 + k * 2, colours[i * 3 + k]);
    }
    c.mem.write<uint32_t>(handle, table);
    c.ret(handle);
}
B32_THUNK(_Get1Resource) {
    uint32_t type = c.args.u32();
    uchrFromHost = false;
    ResID id = ResID(int16_t(c.args.u32()));
    if (type == 'uchr') return c.ret(hostUchr(c));
    Handle h = Get1Resource(type, id);
    c.ret(toGuestHandle(c, h));
}
// Handle GetIndResource(ResType, ResourceIndex), Get1IndResource(...): the index'th resource of the type (from 1),
// REALbasic's plugins ('PLCN') among them.
B32_THUNK(_GetIndResource) {
    uint32_t type = c.args.u32();
    ResourceIndex index = ResourceIndex(c.args.u32() & 0xFFFF);
    c.ret(toGuestHandle(c, GetIndResource(type, index)));
}
B32_THUNK(_Get1IndResource) {
    uint32_t type = c.args.u32();
    ResourceIndex index = ResourceIndex(c.args.u32() & 0xFFFF);
    c.ret(toGuestHandle(c, Get1IndResource(type, index)));
}
// Handle GetNamedResource(ResType, ConstStr255Param), Get1NamedResource(...)
B32_THUNK(_GetNamedResource) {
    uint32_t type = c.args.u32();
    Str255 name;
    rawPascal(c, c.args.ptr(), name);
    Handle found = GetNamedResource(type, name);
    if (getenv("B32_TRACE_RESFILES"))
        log("GetNamedResource('%c%c%c%c', \"%.*s\"): %s (ResError %d, current file %d)", char(type >> 24), char(type >> 16),
            char(type >> 8), char(type), int(name[0]), name + 1, found ? "found" : "none", ResError(), CurResFile());
    c.ret(toGuestHandle(c, found));
}
B32_THUNK(_Get1NamedResource) {
    uint32_t type = c.args.u32();
    Str255 name;
    rawPascal(c, c.args.ptr(), name);
    c.ret(toGuestHandle(c, Get1NamedResource(type, name)));
}
// short UniqueID(ResType), Unique1ID(ResType)
B32_THUNK(_UniqueID) { c.ret(uint32_t(int32_t(UniqueID(ResType(c.args.u32()))))); }
B32_THUNK(_Unique1ID) { c.ret(uint32_t(int32_t(Unique1ID(ResType(c.args.u32()))))); }
// OSErr InsertResourceFile(SInt16 refNum, RsrcChainLocation): the host's, whose files these are.
B32_THUNK(_InsertResourceFile) {
    int16_t number = int16_t(c.args.u32());
    RsrcChainLocation where = RsrcChainLocation(int16_t(c.args.u32()));
    c.ret(uint32_t(int32_t(InsertResourceFile(number, where))));
}
B32_THUNK(_SetResLoad) { SetResLoad(Boolean(c.args.u32() & 0xff)); }
// void AddResource(Handle, ResType, ResID, ConstStr255Param name): a host handle made from the guest's bytes is
// added to the current file, and the guest's handle stands for it from then on.
B32_THUNK(_AddResource) {
    GuestAddr guest = c.args.ptr();
    uint32_t type = c.args.u32();
    ResID id = ResID(int16_t(c.args.u32()));
    GuestAddr namePtr = c.args.ptr();
    Str255 name;
    rawPascal(c, namePtr, name);
    if (!guest) return;
    Handle host = NewHandle(0);
    syncToHost(c, host, guest);
    AddResource(host, type, id, name);
    if (ResError() == noErr) guestHandles[host] = guest;
    else DisposeHandle(host);
}
// void ChangedResource(Handle), WriteResource(Handle): the guest's bytes are put back into the host's resource
// first, so what is written is what the program changed.
B32_THUNK(_ChangedResource) {
    GuestAddr guest = c.args.ptr();
    if (Handle host = hostHandleOf(guest)) {
        syncToHost(c, host, guest);
        ChangedResource(host);
    }
}
B32_THUNK(_WriteResource) {
    GuestAddr guest = c.args.ptr();
    if (Handle host = hostHandleOf(guest)) {
        syncToHost(c, host, guest);
        WriteResource(host);
    }
}
// void RemoveResource(Handle): out of its file; the guest's copy becomes an ordinary handle.
B32_THUNK(_RemoveResource) {
    GuestAddr guest = c.args.ptr();
    if (Handle host = hostHandleOf(guest)) {
        RemoveResource(host);
        if (ResError() == noErr) {
            guestHandles.erase(host);
            DisposeHandle(host);
        }
    }
}
// void UpdateResFile(short): the file's resources the guest holds are put back first.
B32_THUNK(_UpdateResFile) {
    ResFileRefNum number = ResFileRefNum(int16_t(c.args.u32()));
    for (auto &[host, guest] : guestHandles)
        if (HomeResFile(host) == number) syncToHost(c, host, guest);
    UpdateResFile(number);
}
// void FSpCreateResFile(const FSSpec *, OSType creator, OSType type, ScriptCode): the file made if it isn't there,
// with an empty resource map in its resource fork.
namespace {
void createResFile(const std::string &path, uint32_t creator, uint32_t type, bool setInfo);
}
B32_THUNK(_FSpCreateResFile) {
    std::string path = specPath(c, c.args.ptr());
    uint32_t creator = c.args.u32(), type = c.args.u32();
    createResFile(path, creator, type, true);
}
// void HCreateResFile(short vRefNum, long dirID, ConstStr255Param fileName): FSpCreateResFile's, the file's type and
// creator left as they are (Mike's Marbles makes its preferences file so).
B32_THUNK(_HCreateResFile) {
    int16_t volume = int16_t(c.args.u32());
    int32_t dir = directoryOn(volume, c.args.i32());
    createResFile(resolve(dir, pascalString(c, c.args.ptr())), 0, 0, false);
}
namespace {
void createResFile(const std::string &path, uint32_t creator, uint32_t type, bool setInfo) {
    int fd = open(path.c_str(), O_WRONLY | O_CREAT, 0644);
    if (fd >= 0) close(fd);
    FSRef ref;
    if (FSPathMakeRef(reinterpret_cast<const UInt8 *>(path.c_str()), &ref, nullptr) != noErr) return;
    HFSUniStr255 resourceFork;
    FSGetResourceForkName(&resourceFork);
    FSCreateResourceFork(&ref, resourceFork.length, resourceFork.unicode, 0);
    FSCatalogInfo info;
    if (setInfo && FSGetCatalogInfo(&ref, kFSCatInfoFinderInfo, &info, nullptr, nullptr, nullptr) == noErr) {
        auto *finder = reinterpret_cast<FileInfo *>(info.finderInfo);
        finder->fileType = type;
        finder->fileCreator = creator;
        FSSetCatalogInfo(&ref, kFSCatInfoFinderInfo, &info);
    }
    static const bool trace = getenv("B32_TRACE_RESFILES") != nullptr;
    if (trace) log("CreateResFile(%s)", path.c_str());
}
}  // namespace
// short HOpenResFile(short vRefNum, long dirID, ConstStr255Param name, SInt8 permission)
B32_THUNK(_HOpenResFile) {
    int16_t volume = int16_t(c.args.u32());
    int32_t dir = directoryOn(volume, c.args.i32());
    std::string path = resolve(dir, pascalString(c, c.args.ptr()));
    SInt8 permission = SInt8(c.args.u32());
    FSRef ref;
    ResFileRefNum number = -1;
    if (FSPathMakeRef(reinterpret_cast<const UInt8 *>(path.c_str()), &ref, nullptr) == noErr) number = openResFile(&ref, permission);
    static const bool trace = getenv("B32_TRACE_RESFILES") != nullptr;
    if (number == -1) log("HOpenResFile(%s): not opened", path.c_str());
    else if (trace) log("HOpenResFile(%s) -> %d", path.c_str(), number);
    c.ret(uint32_t(int32_t(number)));
}
B32_THUNK(_HPurge) {}
// void LoadResource(Handle): an empty resource handle (one got with SetResLoad(false)) filled from its file.
B32_THUNK(_LoadResource) {
    GuestAddr guest = c.args.ptr();
    if (!guest || c.mem.read<uint32_t>(guest)) return;
    Handle host = hostHandleOf(guest);
    if (!host) return;
    LoadResource(host);
    if (*host) fillGuestHandle(c, host, guest);
}
// void ReleaseResource(Handle): not for one changed and not yet written, which the Resource Manager keeps.
B32_THUNK(_ReleaseResource) {
    const GuestAddr guest = c.args.ptr();
    Handle host = hostHandleOf(guest);
    if (host && !(GetResAttrs(host) & resChanged)) releasedHandles.insert(guest);
}
bool b32::appkit::resourceBytes(uint32_t type, int16_t id, std::vector<uint8_t> &out) {
    Handle h = GetResource(type, id);
    if (!h) return false;
    Size size = GetHandleSize(h);
    // The file's own bytes for either guest, which the callers read in the Mac's order: for an i386 one the host
    // swaps Apple's types, 'MBAR' among them (Mike's Marbles' menus 500 and 501 came out as -3071 and -2815).
    if (rawResource(h, out) && Size(out.size()) == size) return true;
    out.assign(reinterpret_cast<const uint8_t *>(*h), reinterpret_cast<const uint8_t *>(*h) + size);
    return true;
}
// CIconHandle GetCIcon(short id): the 'cicn' resource (Icons.r) made into a CIcon (Icons.h): iconPMap (a PixMap, 0),
// iconMask (a BitMap, 50), iconBMap (a BitMap, 64), iconData (78, a handle to the pixel image) and from 82 the mask's
// and the bitmap's data. In the resource the same header is followed by the mask's data, the bitmap's, the colour
// table (ctSeed, ctFlags, ctSize, then ctSize + 1 entries of value, red, green, blue) and the pixel image. The colour
// table becomes the PixMap's pmTable handle; the base addresses are filled in (handles don't move here). The fields
// are written one by one, in the guest's byte order. Bubble Trouble shows one in its preferences dialog and stops if
// it can't load it.
B32_THUNK(_GetCIcon) {
    int16_t id = int16_t(c.args.u32());
    Handle res = GetResource('cicn', id);
    if (!res) return c.ret(0);
    HLock(res);
    const uint8_t *r = reinterpret_cast<const uint8_t *>(*res);
    uint32_t size = uint32_t(GetHandleSize(res));
#if defined(B32_GUEST_BIG_ENDIAN)
    std::vector<uint8_t> raw;  // the fork's own bytes, as toGuestHandle gives them
    if (rawResource(res, raw) && raw.size() == size) r = raw.data();
#endif
    // The host's Resource Manager turns a 'cicn' it knows into the host's byte order (its fields and colour table; the
    // mask, bitmap and pixel bytes stay), where the fork's own bytes aren't to be had: told apart by the PixMap's
    // rowBytes flag (0x8000), in the first byte in the Mac's order and the second in the host's.
    bool hostOrder = size > 5 && !(r[4] & 0x80) && (r[5] & 0x80);
    auto u16 = [&](uint32_t at) {
        if (at + 2 > size) return uint16_t(0);
        return hostOrder ? uint16_t(r[at + 1] << 8 | r[at]) : uint16_t(r[at] << 8 | r[at + 1]);
    };
    auto u32 = [&](uint32_t at) {
        if (at + 4 > size) return 0u;
        return hostOrder ? uint32_t(u16(at + 2)) << 16 | u16(at) : uint32_t(u16(at)) << 16 | u16(at + 2);
    };
    int height = int16_t(u16(10)) - int16_t(u16(6));
    uint32_t pmRowBytes = u16(4) & 0x3FFF, maskRowBytes = u16(54), bmapRowBytes = u16(68);
    uint32_t maskBytes = maskRowBytes * uint32_t(std::max(height, 0)), bmapBytes = bmapRowBytes * uint32_t(std::max(height, 0));
    uint32_t ct = 82 + maskBytes + bmapBytes;
    uint32_t entries = uint32_t(u16(ct + 6)) + 1, ctBytes = 8 + entries * 8;
    uint32_t pixels = ct + ctBytes, pixelBytes = pmRowBytes * uint32_t(std::max(height, 0));
    if (height <= 0 || pixels + pixelBytes > size) {
        log("GetCIcon(%d): a 'cicn' of %u bytes that doesn't add up", id, size);
        HUnlock(res);
        return c.ret(0);
    }
    GuestAddr record = c.heap.calloc(1, 82 + maskBytes + bmapBytes), handle = c.heap.calloc(1, 4);
    c.mem.write<uint32_t>(handle, record);
    // the PixMap: rowBytes, bounds, pmVersion, packType, packSize, hRes, vRes, pixelType, pixelSize, cmpCount, cmpSize,
    // planeBytes
    c.mem.write<uint16_t>(record + 4, u16(4));
    for (uint32_t at = 6; at < 42; at += 2) c.mem.write<uint16_t>(record + at, u16(at));
    // the two BitMaps' rowBytes and bounds
    for (uint32_t at : {54u, 56u, 58u, 60u, 62u, 68u, 70u, 72u, 74u, 76u}) c.mem.write<uint16_t>(record + at, u16(at));
    c.mem.copyIn(record + 82, r + 82, maskBytes + bmapBytes);
    GuestAddr table = c.heap.calloc(1, ctBytes), tableHandle = c.heap.calloc(1, 4);
    c.mem.write<uint32_t>(table, u32(ct));
    for (uint32_t at = 4; at < ctBytes; at += 2) c.mem.write<uint16_t>(table + at, u16(ct + at));
    c.mem.write<uint32_t>(tableHandle, table);
    c.mem.write<uint32_t>(record + 42, tableHandle);
    GuestAddr image = c.heap.calloc(1, pixelBytes), imageHandle = c.heap.calloc(1, 4);
    c.mem.copyIn(image, r + pixels, pixelBytes);
    c.mem.write<uint32_t>(imageHandle, image);
    c.mem.write<uint32_t>(record + 78, imageHandle);
    c.mem.write<uint32_t>(record, image);                         // iconPMap.baseAddr
    c.mem.write<uint32_t>(record + 50, record + 82);              // iconMask.baseAddr
    c.mem.write<uint32_t>(record + 64, record + 82 + maskBytes);  // iconBMap.baseAddr
    HUnlock(res);
    c.ret(handle);
}
// void DisposeCIcon(CIconHandle): the record, its colour table and its pixels.
B32_THUNK(_DisposeCIcon) {
    GuestAddr handle = c.args.ptr();
    if (!handle) return;
    if (GuestAddr record = c.mem.read<uint32_t>(handle)) {
        for (uint32_t at : {42u, 78u})
            if (GuestAddr h = c.mem.read<uint32_t>(record + at)) {
                c.heap.free(c.mem.read<uint32_t>(h));
                c.heap.free(h);
            }
        c.heap.free(record);
    }
    c.heap.free(handle);
}
#if defined(B32_GUEST_PPC)  // a CFM call: PowerPC programs only
// OSErr GetDiskFragment(const FSSpec *, UInt32 offset, UInt32 length, ConstStr63Param name, CFragLoadOptions,
//                       CFragConnectionID *, Ptr *mainAddr, Str255 errMessage): the PEF container in the file's data
// fork, loaded and its init routine run (StarCraft (Carbon) loads its language file, Local, a fragment of type
// 'Sloc', so); FindSymbol finds its exports. cfragNoLibraryErr (-2804) for a file that isn't one.
B32_THUNK(_GetDiskFragment) {
    std::string path = specPath(c, c.args.ptr());
    uint32_t offset = c.args.u32(), length = c.args.u32();
    c.args.ptr();  // the fragment's name: the file says which
    c.args.u32();  // options: loaded once, as kReferenceCFrag does
    GuestAddr connectionOut = c.args.ptr(), mainOut = c.args.ptr(), message = c.args.ptr();
    GuestAddr main = 0;
    uint32_t connection = c.rt.cfmLoadFile(c.cpu, path, offset, length, &main);
    log("GetDiskFragment(%s, offset %u): %s", path.c_str(), offset, connection ? "loaded" : "not a fragment");
    if (message) c.mem.write<uint8_t>(message, 0);
    if (mainOut) c.mem.write<uint32_t>(mainOut, main);
    if (connectionOut) c.mem.write<uint32_t>(connectionOut, connection);
    c.ret(connection ? 0 : uint32_t(-2804));
}
// OSErr GetMemFragment(void *memAddr, UInt32 length, ConstStr63Param fragName, CFragLoadOptions, CFragConnectionID *,
//                      Ptr *mainAddr, Str255 errMessage): the PEF container in memory, loaded and its init routine
// run. REALbasic's Mach-O runtime loads its plugins so, from 'PLCN' resources (Turing Time). cfragNoLibraryErr
// (-2804) for one that isn't.
B32_THUNK(_GetMemFragment) {
    GuestAddr address = c.args.ptr();
    uint32_t length = c.args.u32();
    GuestAddr namePtr = c.args.ptr();
    c.args.u32();  // options: loaded once
    GuestAddr connectionOut = c.args.ptr(), mainOut = c.args.ptr(), message = c.args.ptr();
    std::string name = "fragment in memory";
    if (namePtr && c.mem.read<uint8_t>(namePtr)) name = macRomanToUtf8(c.mem.ptr<char>(namePtr + 1), c.mem.read<uint8_t>(namePtr));
    GuestAddr main = 0;
    uint32_t connection = address ? c.rt.cfmLoadMemory(c.cpu, address, length, name, &main) : 0;
    log("GetMemFragment(%s, %u bytes at 0x%08x): %s", name.c_str(), length, address, connection ? "loaded" : "not a fragment");
    if (message) c.mem.write<uint8_t>(message, 0);
    if (mainOut) c.mem.write<uint32_t>(mainOut, main);
    if (connectionOut) c.mem.write<uint32_t>(connectionOut, connection);
    c.ret(connection ? 0 : uint32_t(-2804));
}
#endif
// void GetResInfo(Handle, ResID *id, ResType *type, Str255 name): asked of the host's resource the guest's handle is a
// copy of (CrossCards reads its scenario files' resources so); a handle that is no resource sets resNotFound.
// long GetMaxResourceSize(Handle) and GetResourceSizeOnDisk(Handle): the resource's size, its bytes being read in
// whole when the handle is made (Director's IMLLib); -1 for a handle that is no resource.
B32_THUNK(_GetMaxResourceSize) {
    GuestAddr guest = c.args.ptr();
    Handle host = guest ? hostHandleOf(guest) : nullptr;
    if (!host) return c.ret(uint32_t(-1));
    GuestAddr bytes = c.mem.read<uint32_t>(guest);
    c.ret(bytes ? blockSize(c, bytes) : uint32_t(GetResourceSizeOnDisk(host)));  // not loaded yet: SetResLoad(false)
}
// void ReadPartialResource(Handle, long offset, void *buffer, long count): part of a resource read from its file, the
// handle left as it is; an error is in ResError. AmbrosiaTools reads each resource in pieces so (Apeiron X).
B32_THUNK(_ReadPartialResource) {
    GuestAddr guest = c.args.ptr();
    long offset = c.args.i32();
    GuestAddr buffer = c.args.ptr();
    long count = c.args.i32();
    Handle host = guest ? hostHandleOf(guest) : nullptr;
    if (!host || !buffer || count <= 0) return;
    std::vector<uint8_t> bytes(size_t(count), 0);
    ReadPartialResource(host, offset, bytes.data(), count);
    if (ResError() == noErr || ResError() == resourceInMemory) c.mem.copyIn(buffer, bytes.data(), bytes.size());
}
B32_THUNK(_GetResourceSizeOnDisk) { thunk__GetMaxResourceSize(c); }
B32_THUNK(_GetResInfo) {
    GuestAddr guest = c.args.ptr(), idOut = c.args.ptr(), typeOut = c.args.ptr(), nameOut = c.args.ptr();
    Handle host = hostHandleOf(guest);
    if (!host) return;
    ResID id = 0;
    ResType type = 0;
    Str255 name = {0};
    GetResInfo(host, &id, &type, name);
    if (idOut) c.mem.write<int16_t>(idOut, id);
    if (typeOut) c.mem.write<uint32_t>(typeOut, type);
    if (nameOut)
        for (int i = 0; i <= name[0]; i++) c.mem.write<uint8_t>(nameOut + uint32_t(i), name[i]);
}
// short GetResAttrs(Handle): the attributes of the host's resource the guest's handle is a copy of, 0 for a handle
// that is none (Blades of Avernum asks before replacing its preferences resource).
B32_THUNK(_GetResAttrs) {
    Handle host = hostHandleOf(c.args.ptr());
    c.ret(host ? uint32_t(uint16_t(GetResAttrs(host))) : 0u);
}
// void SetResInfo(Handle, ResID, ConstStr255Param name): the host's resource the guest's handle is a copy of, renumbered
// or renamed (a null name leaves the name) (CrossCards).
B32_THUNK(_SetResInfo) {
    GuestAddr guest = c.args.ptr();
    ResID id = ResID(int16_t(c.args.u32()));
    GuestAddr namePtr = c.args.ptr();
    Handle host = hostHandleOf(guest);
    if (!host) return;
    Str255 name = {0};
    if (namePtr) rawPascal(c, namePtr, name);
    SetResInfo(host, id, namePtr ? name : nullptr);
}
// short GetResFileAttrs(short refNum), void SetResFileAttrs(short refNum, short attrs): the host's.
B32_THUNK(_GetResFileAttrs) { c.ret(uint32_t(int32_t(GetResFileAttrs(ResFileRefNum(int16_t(c.args.u32())))))); }
B32_THUNK(_SetResFileAttrs) {
    ResFileRefNum number = ResFileRefNum(int16_t(c.args.u32()));
    SetResFileAttrs(number, ResFileAttributes(int16_t(c.args.u32())));
}
B32_THUNK(_HLock) {}
B32_THUNK(_HLockHi) {}
B32_THUNK(_HNoPurge) {}
// OSErr GetSoundHeaderOffset(SndListHandle, long *offset): where a 'snd ' resource's sound header starts, from
// its first sound or buffer command that points into the resource. The resource is in the host's byte order: the
// Resource Manager swaps Apple's own resource types for a little-endian program, 'snd ' among them, as Mac OS X
// did on Intel (checked 30 Nov 2026: GetResource gives a format word of 01 00 where the fork holds 00 01).
// Format 1 has a count of modifiers (6 bytes each) before the commands, format 2 a reference count.
B32_THUNK(_GetSoundHeaderOffset) {
    GuestAddr handle = c.args.ptr(), out = c.args.ptr();
    GuestAddr bytes = handle ? c.mem.read<uint32_t>(handle) : 0;
    if (!bytes) return c.ret(uint32_t(-50));
    uint16_t format = c.mem.read<uint16_t>(bytes);
    uint32_t at = format == 1 ? 4 + 6 * c.mem.read<uint16_t>(bytes + 2) : 4;
    uint16_t commands = c.mem.read<uint16_t>(bytes + at);
    at += 2;
    for (uint16_t i = 0; i < commands; i++, at += 8) {
        uint16_t cmd = c.mem.read<uint16_t>(bytes + at);
        if ((cmd & 0x8000) && ((cmd & 0x7fff) == 80 || (cmd & 0x7fff) == 81)) {  // soundCmd, bufferCmd
            if (out) c.mem.write<int32_t>(out, int32_t(c.mem.read<uint32_t>(bytes + at + 4)));
            return c.ret(0);
        }
    }
    c.ret(uint32_t(-206));  // badFormat
}
B32_THUNK(_HUnlock) {}
// THz GetZone(void), SetZone(THz), InitZone(...), ApplicationZone(void), SystemZone(void): there is one heap, so
// every zone is the same token zone and making one or switching to one changes nothing.
namespace {
GuestAddr tokenZone(Call &c) {
    static GuestAddr zone = 0;
    if (!zone) zone = c.heap.calloc(1, 64);  // a Zone header's size, read by nobody
    return zone;
}
}  // namespace
B32_THUNK(_GetZone) { c.ret(tokenZone(c)); }
B32_THUNK(_ApplicationZone) { c.ret(tokenZone(c)); }
B32_THUNK(_SystemZone) { c.ret(tokenZone(c)); }
B32_THUNK(_SetZone) { c.args.ptr(); }
B32_THUNK(_InitZone) {}
// OSErr FlushVol(ConstStr63Param, short vRefNum): written data is the host's to flush.
B32_THUNK(_FlushVol) { c.ret(0); }
// StdCLib's Pascal-string routines (MPW's PLStringFuncs.h), which Cythera finds at run time with FindSymbol
// (the Cythera workspace's doc/functions/unnamed.md, sub_0BC7DC): PLstrcmp, PLstrncmp, PLstrcpy, PLstrncpy,
// PLstrcat, PLstrncat, PLstrchr, PLstrrchr, PLstrpbrk, PLstrspn, PLstrstr, PLstrlen, PLpos. A Pascal string is a
// length byte and that many bytes; positions PLpos gives count from 1, 0 for none; the char routines give a pointer
// into the string or 0.
namespace {
std::string pstr(Call &c, GuestAddr p) { return p ? std::string(c.mem.ptr<char>(p + 1), c.mem.read<uint8_t>(p)) : std::string(); }
void putPstr(Call &c, GuestAddr p, const std::string &s) {
    uint8_t n = uint8_t(std::min<size_t>(s.size(), 255));
    c.mem.write<uint8_t>(p, n);
    if (n) c.mem.copyIn(p + 1, s.data(), n);
}
int compareBytes(const std::string &a, const std::string &b) {
    int r = std::memcmp(a.data(), b.data(), std::min(a.size(), b.size()));
    return r ? (r < 0 ? -1 : 1) : a.size() < b.size() ? -1 : a.size() > b.size() ? 1 : 0;
}
}  // namespace
B32_THUNK(_PLstrcpy) {
    GuestAddr dst = c.args.ptr(), src = c.args.ptr();
    if (dst && src) putPstr(c, dst, pstr(c, src));
    c.ret(dst);
}
B32_THUNK(_PLstrncpy) {
    GuestAddr dst = c.args.ptr(), src = c.args.ptr();
    int16_t n = int16_t(c.args.u32());
    if (dst && src) putPstr(c, dst, pstr(c, src).substr(0, size_t(std::max<int16_t>(n, 0))));
    c.ret(dst);
}
B32_THUNK(_PLstrcat) {
    GuestAddr dst = c.args.ptr(), src = c.args.ptr();
    if (dst && src) putPstr(c, dst, pstr(c, dst) + pstr(c, src));
    c.ret(dst);
}
B32_THUNK(_PLstrncat) {
    GuestAddr dst = c.args.ptr(), src = c.args.ptr();
    int16_t n = int16_t(c.args.u32());
    if (dst && src) putPstr(c, dst, pstr(c, dst) + pstr(c, src).substr(0, size_t(std::max<int16_t>(n, 0))));
    c.ret(dst);
}
B32_THUNK(_PLstrcmp) {
    GuestAddr a = c.args.ptr(), b = c.args.ptr();
    c.ret(uint32_t(int32_t(compareBytes(pstr(c, a), pstr(c, b)))));
}
B32_THUNK(_PLstrncmp) {
    GuestAddr a = c.args.ptr(), b = c.args.ptr();
    size_t n = size_t(std::max<int16_t>(int16_t(c.args.u32()), 0));
    c.ret(uint32_t(int32_t(compareBytes(pstr(c, a).substr(0, n), pstr(c, b).substr(0, n)))));
}
B32_THUNK(_PLstrlen) { c.ret(uint32_t(pstr(c, c.args.ptr()).size())); }
B32_THUNK(_PLstrchr) {
    GuestAddr s = c.args.ptr();
    char ch = char(c.args.u32() & 0xFF);
    size_t at = pstr(c, s).find(ch);
    c.ret(at == std::string::npos ? 0 : s + 1 + uint32_t(at));
}
B32_THUNK(_PLstrrchr) {
    GuestAddr s = c.args.ptr();
    char ch = char(c.args.u32() & 0xFF);
    size_t at = pstr(c, s).rfind(ch);
    c.ret(at == std::string::npos ? 0 : s + 1 + uint32_t(at));
}
B32_THUNK(_PLstrpbrk) {
    GuestAddr s = c.args.ptr(), set = c.args.ptr();
    size_t at = pstr(c, s).find_first_of(pstr(c, set));
    c.ret(at == std::string::npos ? 0 : s + 1 + uint32_t(at));
}
B32_THUNK(_PLstrspn) {
    GuestAddr s = c.args.ptr(), set = c.args.ptr();
    std::string str = pstr(c, s);
    size_t at = str.find_first_not_of(pstr(c, set));
    c.ret(uint32_t(at == std::string::npos ? str.size() : at));
}
B32_THUNK(_PLstrstr) {
    GuestAddr s = c.args.ptr(), sub = c.args.ptr();
    size_t at = pstr(c, s).find(pstr(c, sub));
    c.ret(at == std::string::npos ? 0 : s + 1 + uint32_t(at));
}
B32_THUNK(_PLpos) {
    GuestAddr s = c.args.ptr(), sub = c.args.ptr();
    size_t at = pstr(c, s).find(pstr(c, sub));
    c.ret(at == std::string::npos ? 0 : uint32_t(at + 1));
}
// OSErr HandToHand(Handle *): the handle given back as a new one holding a copy of its bytes.
B32_THUNK(_HandToHand) {
    GuestAddr inout = c.args.ptr();
    GuestAddr master = inout ? c.mem.read<uint32_t>(inout) : 0;
    GuestAddr block = master ? c.mem.read<uint32_t>(master) : 0;
    if (!block) return c.ret(uint32_t(int32_t(-109)));  // nilHandleErr
    uint32_t size = blockSize(c, block);
    GuestAddr copy = newGuestHandle(c, size);
    if (size) c.mem.copyIn(c.mem.read<uint32_t>(copy), c.mem.ptr<char>(block), size);
    c.mem.write<uint32_t>(inout, copy);
    c.ret(0);
}
// void MoveHHi(Handle): blocks never move here.
B32_THUNK(_MoveHHi) {}
// void MoreMasters(void): master pointers are made as handles are.
B32_THUNK(_MoreMasters) {}
// void SetGrowZone(GrowZoneUPP): the heap never runs short here, so the routine is never called.
B32_THUNK(_SetGrowZone) { c.args.ptr(); }
// Size MaxMem(Size *grow): as MaxBlock, nothing to grow.
B32_THUNK(_MaxMem) {
    if (GuestAddr grow = c.args.ptr()) c.mem.write<uint32_t>(grow, 0);
    c.ret(64u << 20);
}
// Size MaxBlock(void), FreeMem(void), TempMaxMem(Size *grow): the heap has room; 64 MB is said.
B32_THUNK(_MaxBlock) { c.ret(64u << 20); }
B32_THUNK(_FreeMem) { c.ret(64u << 20); }
// Size CompactMem(Size needed): the largest free block. On Mac OS X compaction is "never necessary nor performed"
// (MacMemory.h, 10.4u).
B32_THUNK(_CompactMem) {
    c.args.u32();
    c.ret(64u << 20);
}
// void PurgeSpace(long *total, long *contig): on Mac OS X "always a large value for both" (MacMemory.h, 10.4u); the
// 64 MB the calls above say.
B32_THUNK(_PurgeSpace) {
    GuestAddr total = c.args.ptr(), contig = c.args.ptr();
    if (total) c.mem.write<uint32_t>(total, 64u << 20);
    if (contig) c.mem.write<uint32_t>(contig, 64u << 20);
}
// void PurgeMem(Size needed): nothing is purgeable here (Molecular Mayhem).
B32_THUNK(_PurgeMem) { c.args.u32(); }
B32_THUNK(_TempMaxMem) {
    if (GuestAddr grow = c.args.ptr()) c.mem.write<uint32_t>(grow, 0);
    c.ret(64u << 20);
}
// void TempHLock(Handle, OSErr *), TempHUnlock(Handle, OSErr *): handles never move here.
B32_THUNK(_TempHLock) {
    c.args.ptr();
    if (GuestAddr error = c.args.ptr()) c.mem.write<int16_t>(error, 0);
}
B32_THUNK(_TempHUnlock) {
    c.args.ptr();
    if (GuestAddr error = c.args.ptr()) c.mem.write<int16_t>(error, 0);
}
// void TempDisposeHandle(Handle, OSErr *): as DisposeHandle, which keeps the block; the error noErr. Missing, Super
// Sleuth's Director Xtra read its result code unwritten after Approve and stopped.
B32_THUNK(_TempDisposeHandle) {
    c.args.ptr();
    if (GuestAddr error = c.args.ptr()) c.mem.write<int16_t>(error, 0);
}
uint32_t b32::appkit::handleSizeOf(Call &c, GuestAddr master) { return master ? uint32_t(blockSize(c, c.mem.read<uint32_t>(master))) : 0; }
B32_THUNK(_GetHandleSize) { c.ret(b32::appkit::handleSizeOf(c, c.args.ptr())); }
B32_THUNK(_InlineGetHandleSize) { c.ret(b32::appkit::handleSizeOf(c, c.args.ptr())); }
// void SetHandleSize(Handle, Size): the bytes kept up to the smaller size, the rest zeroed, in a new block.
B32_THUNK(_SetHandleSize) {
    GuestAddr master = c.args.ptr();
    uint32_t size = c.args.u32();
    b32::appkit::setHandleSize(c, master, size);
}
void b32::appkit::setHandleSize(Call &c, GuestAddr master, uint32_t size) {
    if (!master) return;
    GuestAddr old = c.mem.read<uint32_t>(master);
    uint32_t had = blockSize(c, old);
    if (old && size <= c.heap.sizeOf(old)) {  // fits where it is
        if (size > had) std::memset(c.mem.ptr<uint8_t>(old + had), 0, size - had);
        setBlockSize(old, size);
        return;
    }
    GuestAddr block = c.heap.calloc(1, size ? size : 1);
    if (old && had) c.mem.copyIn(block, c.mem.ptr<char>(old), std::min(had, size));
    c.mem.write<uint32_t>(master, block);
    setBlockSize(block, size);
    if (old) c.heap.free(old);
}
B32_THUNK(_DisposeHandle) {}
// long Munger(Handle h, long offset, const void *ptr1, long len1, const void *ptr2, long len2): from offset, finds
// ptr1's len1 bytes (or, with ptr1 NULL, takes len1 bytes there; a negative len1 runs to the end) and replaces
// them with ptr2's len2 bytes, the handle resized. With ptr2 NULL nothing is replaced and the found offset is the
// result; otherwise the offset just past the replacement. Not found: a negative result.
B32_THUNK(_Munger) {
    GuestAddr master = c.args.ptr();
    int32_t offset = c.args.i32();
    GuestAddr p1 = c.args.ptr();
    int32_t len1 = c.args.i32();
    GuestAddr p2 = c.args.ptr();
    int32_t len2 = c.args.i32();
    GuestAddr block = master ? c.mem.read<uint32_t>(master) : 0;
    int32_t size = int32_t(blockSize(c, block));
    if (!block || offset < 0 || offset > size) return c.ret(uint32_t(-1));
    const uint8_t *data = c.mem.ptr<uint8_t>(block);
    int32_t at = offset, found = len1;
    if (p1) {
        if (len1 < 0) len1 = 0;
        const uint8_t *needle = c.mem.ptr<uint8_t>(p1);
        at = -1;
        for (int32_t i = offset; i + len1 <= size; i++)
            if (std::memcmp(data + i, needle, size_t(len1)) == 0) {
                at = i;
                break;
            }
        if (at < 0) return c.ret(uint32_t(-1));
        found = len1;
    } else if (len1 < 0 || offset + len1 > size) {
        found = size - offset;
    }
    if (!p2) return c.ret(uint32_t(at));
    if (len2 < 0) len2 = 0;
    std::vector<uint8_t> bytes(data, data + size);
    std::vector<uint8_t> with(c.mem.ptr<uint8_t>(p2), c.mem.ptr<uint8_t>(p2) + len2);
    bytes.erase(bytes.begin() + at, bytes.begin() + at + found);
    bytes.insert(bytes.begin() + at, with.begin(), with.end());
    GuestAddr fresh = c.heap.calloc(1, bytes.empty() ? 1 : uint32_t(bytes.size()));
    if (!bytes.empty()) c.mem.copyIn(fresh, bytes.data(), bytes.size());
    c.mem.write<uint32_t>(master, fresh);
    setBlockSize(fresh, uint32_t(bytes.size()));
    c.heap.free(block);
    c.ret(uint32_t(at + len2));
}
// OSErr PtrToHand(const void *, Handle *out, long size): a new handle holding a copy of the bytes
B32_THUNK(_PtrToHand) {
    GuestAddr from = c.args.ptr(), out = c.args.ptr();
    uint32_t size = c.args.u32();
    GuestAddr master = newGuestHandle(c, size);
    if (size && from) c.mem.copyIn(c.mem.read<uint32_t>(master), c.mem.ptr<char>(from), size);
    if (out) c.mem.write<uint32_t>(out, master);
    c.ret(0);
}
// OSErr PtrAndHand(const void *, Handle, long size): the bytes added at the handle's end, the block moved to a
// larger one.
B32_THUNK(_PtrAndHand) {
    GuestAddr from = c.args.ptr(), master = c.args.ptr();
    uint32_t size = c.args.u32();
    if (!master) {
        c.ret(uint32_t(int32_t(-109)));  // nilHandleErr
        return;
    }
    GuestAddr old = c.mem.read<uint32_t>(master);
    uint32_t had = blockSize(c, old);
    GuestAddr block = c.heap.calloc(1, had + size ? had + size : 1);
    if (had) c.mem.copyIn(block, c.mem.ptr<char>(old), had);
    if (size) c.mem.copyIn(block + had, c.mem.ptr<char>(from), size);
    c.mem.write<uint32_t>(master, block);
    setBlockSize(block, had + size);
    if (old) c.heap.free(old);
    c.ret(0);
}
// OSErr HandAndHand(Handle from, Handle to): the first one's bytes added at the end of the second.
B32_THUNK(_HandAndHand) {
    GuestAddr from = c.args.ptr(), to = c.args.ptr();
    if (!from || !to) return c.ret(uint32_t(int32_t(-109)));  // nilHandleErr
    GuestAddr added = c.mem.read<uint32_t>(from), old = c.mem.read<uint32_t>(to);
    const uint32_t size = blockSize(c, added), had = blockSize(c, old);
    GuestAddr block = c.heap.calloc(1, had + size ? had + size : 1);
    if (had) c.mem.copyIn(block, c.mem.ptr<char>(old), had);
    if (size) c.mem.copyIn(block + had, c.mem.ptr<char>(added), size);
    c.mem.write<uint32_t>(to, block);
    setBlockSize(block, had + size);
    if (old) c.heap.free(old);
    c.ret(0);
}
// Handle NewHandle(Size), NewHandleClear(Size): a master pointer to a zeroed block of that size on the guest heap.
GuestAddr b32::appkit::newHandleOfSize(Call &c, uint32_t size) { return newGuestHandle(c, size); }
B32_THUNK(_NewHandle) {
    uint32_t size = c.args.u32();
    c.ret(newGuestHandle(c, size));
}
// Handle TempNewHandle(Size, OSErr *): an ordinary handle; there's no separate temporary memory.
B32_THUNK(_TempNewHandle) {
    uint32_t size = c.args.u32();
    GuestAddr err = c.args.ptr();
    GuestAddr master = newGuestHandle(c, size);
    if (err) c.mem.write<int16_t>(err, 0);
    c.ret(master);
}
B32_THUNK(_NewHandleClear) {
    uint32_t size = c.args.u32();
    c.ret(newGuestHandle(c, size));
}
// void GetIndString(Str255 out, resID, index): the index'th Pascal string of a 'STR#' resource.
namespace b32::appkit {
// A resource from the current chain as a guest handle (GetResource), in the guest's byte order: the file's bytes
// for a big-endian guest, the host's swapped copy for a little-endian one. 0 if there is none.
GuestAddr guestResource(Call &c, uint32_t type, int16_t id) { return toGuestHandle(c, GetResource(type, ResID(id))); }
}  // namespace b32::appkit
// PicHandle GetPicture(short id): the 'PICT' resource of that id. PaletteHandle GetNewPalette(short id): the
// 'pltt' resource, as a palette is only handed back to SetPalette here.
// PatHandle GetPattern(short id): the 'PAT ' resource of that id, 8 bytes of a one-bit pattern (Blades of Avernum).
// void GetIndPattern(Pattern *, short listID, short index): a pattern of a 'PAT#' resource (a count, then 8 bytes each),
// from 1.
B32_THUNK(_GetIndPattern) {
    GuestAddr out = c.args.ptr();
    ResID id = ResID(int16_t(c.args.u32()));
    int index = int16_t(c.args.u32());
    Handle list = GetResource('PAT#', id);
    if (!out || !list || index < 1 || GetHandleSize(list) < 2 + index * 8) return;
    c.mem.copyIn(out, *list + 2 + (index - 1) * 8, 8);
}
B32_THUNK(_GetPattern) { c.ret(toGuestHandle(c, GetResource('PAT ', ResID(int16_t(c.args.u32()))))); }
B32_THUNK(_GetPicture) { c.ret(toGuestHandle(c, GetResource('PICT', ResID(int16_t(c.args.u32()))))); }
// Handle GetIcon(short id): the 'ICON' resource of that id.
B32_THUNK(_GetIcon) { c.ret(toGuestHandle(c, GetResource('ICON', ResID(int16_t(c.args.u32()))))); }
B32_THUNK(_GetNewPalette) { c.ret(toGuestHandle(c, GetResource('pltt', ResID(int16_t(c.args.u32()))))); }
// StringHandle GetString(short id): the 'STR ' resource of that id.
B32_THUNK(_GetString) { c.ret(toGuestHandle(c, GetResource('STR ', ResID(int16_t(c.args.u32()))))); }
B32_THUNK(_GetIndString) {
    GuestAddr out = c.args.ptr();
    ResID id = ResID(int16_t(c.args.u32()));
    int index = int16_t(c.args.u32());
    c.mem.write<uint8_t>(out, 0);
    Handle list = GetResource('STR#', id);
    if (!list || GetHandleSize(list) < 2) return;
    const uint8_t *p = reinterpret_cast<const uint8_t *>(*list);
    int count = p[0] << 8 | p[1];
    p += 2;
    for (int i = 1; i <= count; i++) {
        if (i == index) {
            c.mem.copyIn(out, p, size_t(p[0]) + 1);
            return;
        }
        p += size_t(p[0]) + 1;
    }
}

// --- the Collection Manager -------------------------------------------------------------------------------------------
// A collection is a guest handle with its items (tag, id, data) kept on the host. GetTheme(Collection) adds nothing,
// as there is no Appearance Manager theme to describe, so Qt 4's qt_mac_get_style_name finds no kThemeNameTag item
// and keeps its default (Kakuro Nichiyou).
namespace {
struct CollectionItem {
    uint32_t tag;
    int32_t id;
    std::vector<uint8_t> data;
};
std::mutex collectionsLock;
std::unordered_map<GuestAddr, std::vector<CollectionItem>> collections;
constexpr int32_t kCollectionItemNotFoundErr = -5751, kCollectionIndexRangeErr = -5752;
}  // namespace
// Collection NewCollection(void)
B32_THUNK(_NewCollection) {
    GuestAddr handle = c.heap.calloc(1, 16);
    std::lock_guard guard(collectionsLock);
    collections[handle];
    c.ret(handle);
}
// void DisposeCollection(Collection)
B32_THUNK(_DisposeCollection) {
    GuestAddr handle = c.args.ptr();
    {
        std::lock_guard guard(collectionsLock);
        if (!collections.erase(handle)) return;
    }
    c.heap.free(handle);
}
// OSErr AddCollectionItem(Collection, CollectionTag, SInt32 id, SInt32 itemSize, const void *itemData): an item of
// the same tag and id is replaced.
B32_THUNK(_AddCollectionItem) {
    GuestAddr handle = c.args.ptr();
    uint32_t tag = c.args.u32();
    int32_t id = c.args.i32(), size = c.args.i32();
    GuestAddr data = c.args.ptr();
    std::vector<uint8_t> bytes(size > 0 ? size_t(size) : 0);
    if (data && !bytes.empty()) std::memcpy(bytes.data(), c.mem.ptr<uint8_t>(data), bytes.size());
    std::lock_guard guard(collectionsLock);
    auto it = collections.find(handle);
    if (it == collections.end()) return c.ret(uint32_t(int32_t(-50)));
    for (CollectionItem &item : it->second)
        if (item.tag == tag && item.id == id) {
            item.data = std::move(bytes);
            return c.ret(0);
        }
    it->second.push_back({tag, id, std::move(bytes)});
    c.ret(0);
}
// OSErr GetCollectionItem(Collection, CollectionTag, SInt32 id, SInt32 *itemSize, void *itemData): itemSize gives the
// most bytes wanted in itemData and receives the item's size.
B32_THUNK(_GetCollectionItem) {
    GuestAddr handle = c.args.ptr();
    uint32_t tag = c.args.u32();
    int32_t id = c.args.i32();
    GuestAddr sizeAt = c.args.ptr(), data = c.args.ptr();
    std::lock_guard guard(collectionsLock);
    auto it = collections.find(handle);
    if (it == collections.end()) return c.ret(uint32_t(int32_t(-50)));
    for (const CollectionItem &item : it->second)
        if (item.tag == tag && item.id == id) {
            int32_t wanted = sizeAt ? c.mem.read<int32_t>(sizeAt) : int32_t(item.data.size());
            if (data && wanted > 0) c.mem.copyIn(data, item.data.data(), uint32_t(std::min<size_t>(size_t(wanted), item.data.size())));
            if (sizeAt) c.mem.write<int32_t>(sizeAt, int32_t(item.data.size()));
            return c.ret(0);
        }
    c.ret(uint32_t(kCollectionItemNotFoundErr));
}
// OSErr RemoveCollectionItem(Collection, CollectionTag, SInt32 id)
B32_THUNK(_RemoveCollectionItem) {
    GuestAddr handle = c.args.ptr();
    uint32_t tag = c.args.u32();
    int32_t id = c.args.i32();
    std::lock_guard guard(collectionsLock);
    auto it = collections.find(handle);
    if (it == collections.end()) return c.ret(uint32_t(int32_t(-50)));
    size_t removed = std::erase_if(it->second, [&](const CollectionItem &item) { return item.tag == tag && item.id == id; });
    c.ret(removed ? 0 : uint32_t(kCollectionItemNotFoundErr));
}
// SInt32 CountCollectionItems(Collection)
B32_THUNK(_CountCollectionItems) {
    GuestAddr handle = c.args.ptr();
    std::lock_guard guard(collectionsLock);
    auto it = collections.find(handle);
    c.ret(it == collections.end() ? 0u : uint32_t(it->second.size()));
}
// OSErr GetTaggedCollectionItem(Collection, CollectionTag, SInt32 which, SInt32 *itemSize, void *itemData): the items with
// that tag, counted from 1.
B32_THUNK(_GetTaggedCollectionItem) {
    GuestAddr handle = c.args.ptr();
    uint32_t tag = c.args.u32();
    int32_t which = c.args.i32();
    GuestAddr sizeAt = c.args.ptr(), data = c.args.ptr();
    std::lock_guard guard(collectionsLock);
    auto it = collections.find(handle);
    if (it == collections.end()) return c.ret(uint32_t(int32_t(-50)));
    for (const CollectionItem &item : it->second) {
        if (item.tag != tag || --which) continue;
        int32_t wanted = sizeAt ? c.mem.read<int32_t>(sizeAt) : int32_t(item.data.size());
        if (data && wanted > 0) c.mem.copyIn(data, item.data.data(), uint32_t(std::min<size_t>(size_t(wanted), item.data.size())));
        if (sizeAt) c.mem.write<int32_t>(sizeAt, int32_t(item.data.size()));
        return c.ret(0);
    }
    c.ret(uint32_t(kCollectionItemNotFoundErr));
}
// OSErr GetIndexedCollectionItem(Collection, SInt32 index, SInt32 *itemSize, void *itemData): the index counts from 1.
B32_THUNK(_GetIndexedCollectionItem) {
    GuestAddr handle = c.args.ptr();
    int32_t index = c.args.i32();
    GuestAddr sizeAt = c.args.ptr(), data = c.args.ptr();
    std::lock_guard guard(collectionsLock);
    auto it = collections.find(handle);
    if (it == collections.end()) return c.ret(uint32_t(int32_t(-50)));
    if (index < 1 || size_t(index) > it->second.size()) return c.ret(uint32_t(kCollectionIndexRangeErr));
    const CollectionItem &item = it->second[size_t(index - 1)];
    int32_t wanted = sizeAt ? c.mem.read<int32_t>(sizeAt) : int32_t(item.data.size());
    if (data && wanted > 0) c.mem.copyIn(data, item.data.data(), uint32_t(std::min<size_t>(size_t(wanted), item.data.size())));
    if (sizeAt) c.mem.write<int32_t>(sizeAt, int32_t(item.data.size()));
    c.ret(0);
}
// OSStatus GetTheme(Collection): nothing added (above).
B32_THUNK(_GetTheme) {
    c.args.ptr();
    c.ret(0);
}

// OSErr PBHGetFInfoSync(HParmBlkPtr), PBHSetFInfoSync(HParmBlkPtr): PBGetCatInfoSync's and PBSetCatInfoSync's work for a file. The block is 80 bytes long, where the
// catalog's has 108, so the call has a longer copy. The name, the volume and the directory (48) stay the program's.
namespace {
void hfsFileInfo(Call &c, const char *catalogCall) {
    const GuestAddr pb = c.args.ptr();
    if (!pb) return c.ret(uint32_t(int32_t(-50)));
    const GuestAddr block = c.heap.calloc(1, 128);
    c.mem.copyIn(block, c.mem.ptr<char>(pb), 80);
    const uint32_t result = uint32_t(c.cpu.call(c.rt.thunks().stubFor(catalogCall), {block}));
    const uint32_t directory = c.mem.read<uint32_t>(pb + 48);
    c.mem.copyIn(pb + 16, c.mem.ptr<char>(block + 16), 2);
    if (int16_t(result) == 0) {
        c.mem.copyIn(pb + 22, c.mem.ptr<char>(block + 22), 58);
        c.mem.write<uint32_t>(pb + 48, directory);
    }
    c.heap.free(block);
    c.ret(result);
}
}  // namespace
B32_THUNK(_PBHGetFInfoSync) { hfsFileInfo(c, "_PBGetCatInfoSync"); }
B32_THUNK(_PBHGetFInfo) { hfsFileInfo(c, "_PBGetCatInfoSync"); }
B32_THUNK(_PBHSetFInfoSync) { hfsFileInfo(c, "_PBSetCatInfoSync"); }

// OSErr FSpCatMove(const FSSpec *source, const FSSpec *folder), PBCatMoveSync(CMovePBPtr: ioNamePtr 18, ioVRefNum 22, ioNewName 28, ioNewDirID 36, ioDirID 48),
// FSpExchangeFiles(const FSSpec *, const FSSpec *), HRename(volume, folder, name, new name), PBHRenameSync(ioMisc 28 the new name), and the locks: HSetFLock, HRstFLock,
// PBHSetFLockSync, PBHRstFLockSync.
namespace {
int moveInto(const std::string &path, const std::string &folder) {
    if (!exists(path)) return kFnfErr;
    if (!isDirectory(folder)) return kDirNFErr;
    const std::string to = folder + "/" + path.substr(path.find_last_of('/') + 1);
    if (exists(to)) return kDupFNErr;
    return ::rename(path.c_str(), to.c_str()) == 0 ? kNoErr : errnoStatus();
}
int renameTo(const std::string &path, const std::string &name) {
    const std::string to = parentOf(path) + "/" + name;
    if (!exists(path)) return kFnfErr;
    struct stat a{}, b{};
    if (::lstat(to.c_str(), &b) == 0 && ::lstat(path.c_str(), &a) == 0 && a.st_ino != b.st_ino) return kDupFNErr;
    return ::rename(path.c_str(), to.c_str()) == 0 ? kNoErr : errnoStatus();
}
int lockFile(const std::string &path, bool lock) {
    struct stat st{};
    if (::stat(path.c_str(), &st) != 0) return kFnfErr;
    return ::chflags(path.c_str(), lock ? st.st_flags | UF_IMMUTABLE : st.st_flags & ~uint32_t(UF_IMMUTABLE)) == 0 ? kNoErr : errnoStatus();
}
std::string blockPath(Call &c, GuestAddr pb) {
    const GuestAddr name = c.mem.read<uint32_t>(pb + 18);
    const int32_t dir = directoryOn(c.mem.read<int16_t>(pb + 22), c.mem.read<int32_t>(pb + 48));
    return name ? resolve(dir, pascalString(c, name)) : pathForId(dir);
}
void blockResult(Call &c, GuestAddr pb, int result) {
    c.mem.write<int16_t>(pb + 16, int16_t(result));
    c.ret(uint32_t(int32_t(result)));
}
}  // namespace
B32_THUNK(_FSpCatMove) {
    const std::string from = specPath(c, c.args.ptr());
    c.ret(uint32_t(moveInto(from, specPath(c, c.args.ptr()))));
}
B32_THUNK(_PBCatMoveSync) {
    const GuestAddr pb = c.args.ptr(), name = c.mem.read<uint32_t>(pb + 28);
    const int32_t dir = directoryOn(c.mem.read<int16_t>(pb + 22), c.mem.read<int32_t>(pb + 36));
    blockResult(c, pb, moveInto(blockPath(c, pb), name ? resolve(dir, pascalString(c, name)) : pathForId(dir)));
}
B32_THUNK(_PBCatMoveAsync) { thunk__PBCatMoveSync(c); }
B32_THUNK(_FSpExchangeFiles) {
    const std::string a = specPath(c, c.args.ptr()), b = specPath(c, c.args.ptr());
    if (!exists(a) || !exists(b)) return c.ret(uint32_t(kFnfErr));
    c.ret(uint32_t(::renamex_np(a.c_str(), b.c_str(), RENAME_SWAP) == 0 ? kNoErr : errnoStatus()));
}
B32_THUNK(_HRename) {
    const int16_t volume = int16_t(c.args.u32());
    const int32_t dir = directoryOn(volume, c.args.i32());
    const std::string path = resolve(dir, pascalString(c, c.args.ptr()));
    c.ret(uint32_t(renameTo(path, pascalString(c, c.args.ptr()))));
}
// OSErr FSpRename(const FSSpec *, ConstStr255Param), FSpSetFLock and FSpRstFLock(const FSSpec *), CatMove(volume, dirID, ConstStr255Param oldName, SInt32 newDirID,
// ConstStr255Param newName): the same by their specifications.
B32_THUNK(_FSpRename) {
    const std::string path = specPath(c, c.args.ptr());
    c.ret(uint32_t(renameTo(path, pascalString(c, c.args.ptr()))));
}
B32_THUNK(_FSpSetFLock) { c.ret(uint32_t(lockFile(specPath(c, c.args.ptr()), true))); }
B32_THUNK(_FSpRstFLock) { c.ret(uint32_t(lockFile(specPath(c, c.args.ptr()), false))); }
B32_THUNK(_CatMove) {
    const int16_t volume = int16_t(c.args.u32());
    const int32_t dir = directoryOn(volume, c.args.i32());
    const std::string from = resolve(dir, pascalString(c, c.args.ptr()));
    const int32_t into = directoryOn(volume, c.args.i32());
    const GuestAddr name = c.args.ptr();
    c.ret(uint32_t(moveInto(from, name ? resolve(into, pascalString(c, name)) : pathForId(into))));
}
// OSStatus LSOpenFSRef(const FSRef *, FSRef *outLaunched): LSOpenCFURLRef on the file's URL.
B32_THUNK(_LSOpenFSRef) {
    const GuestAddr ref = c.args.ptr(), launched = c.args.ptr();
    char path[PATH_MAX] = "";
    if (!ref || FSRefMakePath(fsRef(c, ref), reinterpret_cast<uint8_t *>(path), sizeof path) != noErr) return c.ret(uint32_t(kFnfErr));
    const uint32_t status = uint32_t(c.cpu.call(c.rt.thunks().stubFor("_LSOpenCFURLRef"), {c.rt.bridge().toGuest([NSURL fileURLWithPath:@(path)]), 0}));
    if (launched && !status) c.mem.copyIn(launched, c.mem.ptr<uint8_t>(ref), sizeof(FSRef));
    c.ret(status);
}
B32_THUNK(_PBHRenameSync) {
    const GuestAddr pb = c.args.ptr();
    blockResult(c, pb, renameTo(blockPath(c, pb), pascalString(c, c.mem.read<uint32_t>(pb + 28))));
}
B32_THUNK(_HSetFLock) {
    const int16_t volume = int16_t(c.args.u32());
    const int32_t dir = directoryOn(volume, c.args.i32());
    c.ret(uint32_t(lockFile(resolve(dir, pascalString(c, c.args.ptr())), true)));
}
B32_THUNK(_HRstFLock) {
    const int16_t volume = int16_t(c.args.u32());
    const int32_t dir = directoryOn(volume, c.args.i32());
    c.ret(uint32_t(lockFile(resolve(dir, pascalString(c, c.args.ptr())), false)));
}
B32_THUNK(_PBHSetFLockSync) {
    const GuestAddr pb = c.args.ptr();
    blockResult(c, pb, lockFile(blockPath(c, pb), true));
}
B32_THUNK(_PBHRstFLockSync) {
    const GuestAddr pb = c.args.ptr();
    blockResult(c, pb, lockFile(blockPath(c, pb), false));
}
B32_THUNK(_PBHDeleteAsync) { thunk__PBHDeleteSync(c); }
// OSErr PBHOpenDenySync(HParmBlkPtr), PBHOpenRFSync, PBHOpenRFDenySync: the forks opened as PBHOpenDFSync opens one. A deny-mode block has its access rights in the word
// at 26: 1 reads and 2 writes.
B32_THUNK(_PBHOpenDenySync) {
    const GuestAddr pb = c.args.ptr();
    const int fd = openDataFork(blockPath(c, pb), c.mem.read<uint16_t>(pb + 26) & 3);
    if (fd >= 0) c.mem.write<int16_t>(pb + 24, int16_t(fd));
    blockResult(c, pb, fd < 0 ? fd : 0);
}
B32_THUNK(_PBHOpenRFSync) {
    const GuestAddr pb = c.args.ptr();
    const int fd = openResourceFork("PBHOpenRFSync", blockPath(c, pb), c.mem.read<uint8_t>(pb + 27));
    if (fd >= 0) c.mem.write<int16_t>(pb + 24, int16_t(fd));
    blockResult(c, pb, fd < 0 ? fd : 0);
}
B32_THUNK(_PBHOpenRFDenySync) {
    const GuestAddr pb = c.args.ptr();
    const int fd = openResourceFork("PBHOpenRFDenySync", blockPath(c, pb), c.mem.read<uint16_t>(pb + 26) & 3);
    if (fd >= 0) c.mem.write<int16_t>(pb + 24, int16_t(fd));
    blockResult(c, pb, fd < 0 ? fd : 0);
}
// OSErr PBHCopyFileSync(HParmBlkPtr): a server's copy, and paramErr here has the program copy the file by its other way.
B32_THUNK(_PBHCopyFileSync) { blockResult(c, c.args.ptr(), kParamErr); }
B32_THUNK(_PBSetVInfoSync) { blockResult(c, c.args.ptr(), kNoErr); }
// OSErr UnmountVol(ConstStr63Param, short), PBUnmountVol(ParmBlkPtr): refused (fBsyErr), as by a volume in use.
B32_THUNK(_UnmountVol) { c.ret(uint32_t(-47)); }
B32_THUNK(_PBUnmountVol) { blockResult(c, c.args.ptr(), -47); }
// The Desktop Database (PBDT...): Mac OS X's was empty but for what programs put in it. paramErr for one that cannot be opened, afpItemNotFound for its items.
B32_THUNK(_PBDTGetPath) { blockResult(c, c.args.ptr(), kParamErr); }
B32_THUNK(_PBDTOpenInform) { blockResult(c, c.args.ptr(), kParamErr); }
B32_THUNK(_PBDTAddAPPLSync) { blockResult(c, c.args.ptr(), kParamErr); }
B32_THUNK(_PBDTAddIconSync) { blockResult(c, c.args.ptr(), kParamErr); }
B32_THUNK(_PBDTFlushSync) { blockResult(c, c.args.ptr(), kParamErr); }
B32_THUNK(_PBDTSetCommentSync) { blockResult(c, c.args.ptr(), kParamErr); }
B32_THUNK(_PBDTGetAPPLSync) { blockResult(c, c.args.ptr(), -5012); }
B32_THUNK(_PBDTGetIconSync) { blockResult(c, c.args.ptr(), -5012); }
B32_THUNK(_PBDTGetCommentSync) { blockResult(c, c.args.ptr(), -5012); }
// OSErr NewAliasMinimal(const FSSpec *, AliasHandle *); GetAliasInfo(AliasHandle, AliasInfoType, Str63): the target's name (0), its parents' (1 up), its volume's (-3);
// OSType GetAliasUserType(AliasHandle), void SetAliasUserType(AliasHandle, OSType): the record's first four bytes, big-endian.
B32_THUNK(_NewAliasMinimal) {
    const std::string path = specPath(c, c.args.ptr());
    const GuestAddr out = c.args.ptr();
    if (!out) return c.ret(uint32_t(kParamErr));
    newAlias(c, path, out);
    c.ret(0);
}
// The file that an alias handle leads to, or "" (a movie's data reference of type 'alis').
std::string b32::appkit::aliasHandlePath(Call &c, GuestAddr handle) {
    const GuestAddr alias = handle ? c.mem.read<uint32_t>(handle) : 0;
    // Version 2, the one that newAlias writes: a QTNewDataReference handle has a path's text.
    if (!alias || c.mem.read<uint8_t>(alias + 6) != 0 || c.mem.read<uint8_t>(alias + 7) != 2) return "";
    return resolveAliasPath(c, "", alias);
}
// OSErr GetAliasInfo(AliasHandle, AliasInfoType index, Str63): asiAliasName 0 the target's name, 1 and up its folders' names from the
// inside out to the volume's and then "", asiVolumeName -1, and the server's and the zone's, -2 and -3, "" here (Aliases.h).
B32_THUNK(_GetAliasInfo) {
    const GuestAddr alias = c.args.ptr();
    int index = int16_t(c.args.u32());
    const GuestAddr out = c.args.ptr();
    std::string path = b32::appkit::aliasHandlePath(c, alias);
    if (path.empty()) return c.ret(uint32_t(kFnfErr));
    const bool mounted = path.rfind("/Volumes/", 0) == 0;
    const std::string root = mounted ? path.substr(0, path.find('/', 9)) : "/";
    const std::string volume = mounted ? root.substr(9) : [NSFileManager.defaultManager displayNameAtPath:@"/"].UTF8String;
    std::string name;
    if (index == -1) name = volume;
    for (; index > 0 && path != root; index--) path = parentOf(path);
    if (index == 0) name = path == root ? volume : path.substr(path.find_last_of('/') + 1);
    if (out) {
        NSData *roman = [@(name.c_str()) dataUsingEncoding:NSMacOSRomanStringEncoding allowLossyConversion:YES];
        const uint32_t length = uint32_t(std::min<NSUInteger>(roman.length, 63));
        c.mem.write<uint8_t>(out, uint8_t(length));
        c.mem.copyIn(out + 1, roman.bytes, length);
    }
    c.ret(0);
}
B32_THUNK(_GetAliasUserType) {
    const GuestAddr alias = c.args.ptr(), p = alias ? c.mem.read<uint32_t>(alias) : 0;
    c.ret(p ? __builtin_bswap32(c.mem.read<uint32_t>(p)) : 0);
}
B32_THUNK(_SetAliasUserType) {
    const GuestAddr alias = c.args.ptr(), p = alias ? c.mem.read<uint32_t>(alias) : 0;
    if (p) c.mem.write<uint32_t>(p, __builtin_bswap32(c.args.u32()));
}
// void SetResAttrs(Handle, ResAttributes): the host resource's.
B32_THUNK(_SetResAttrs) {
    Handle host = hostHandleOf(c.args.ptr());
    if (host) SetResAttrs(host, ResAttributes(int16_t(c.args.u32())));
}
