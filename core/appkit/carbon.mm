// The non-UI layers of Carbon that old Mac games lean on, for i386 guests: the
// Memory Manager, Pascal strings, dates and timing, and CoreFoundation calls
// the iOS side never needed. Carbon's windows, dialogs and QuickDraw have no
// 64-bit host to forward to and aren't here.

#include "core/GuestClock.h"
#include "core/Log.h"
#include "core/appkit/Carbon.h"
#include "core/appkit/Fonts.h"
#include "core/appkit/QuickDraw.h"
#include "core/Runtime.h"
#if defined(B32_GUEST_PPC)
#include "core/arch/ppc/PowerCpu.h"
#endif
#include "core/objc/Bridge.h"
#include "core/thunks/CTable.h"

#import <AppKit/AppKit.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>
#include <Carbon/Carbon.h>
#include <CoreServices/CoreServices.h>
#include <dlfcn.h>
#include <mach/mach_time.h>

#include <algorithm>
#include <atomic>
#include <cmath>
#include <mutex>
#include <map>
#include <cstring>
#include <ctime>
#include <string>
#include <thread>
#include <vector>

#pragma clang diagnostic ignored "-Wdeprecated-declarations"

using namespace b32;
using namespace b32::objc;

namespace {
Bridge &bridge(Call &c) { return c.rt.bridge(); }
void *process() { return RTLD_DEFAULT; }
id object(Call &c) { return bridge(c).toHost(c.args.ptr()); }
// An FSRef is 80 opaque bytes the guest only hands back to these calls, so the
// host's can sit in guest memory whatever the byte order.
FSRef *fsRef(Call &c, GuestAddr p) { return static_cast<FSRef *>(c.mem.ptr<void>(p)); }

constexpr int32_t kNoErr = 0, kMemFullErr = -108;
int32_t lastMemError = kNoErr;

const CFunction kCoreFoundation[] = {
    {"CFCharacterSetGetPredefined", "o:z"},
    {"CFCharacterSetIsCharacterMember", "B:ou"},
    {"CFBundleCopyBundleURL", "o:o"},
    {"CFBundleCopyLocalizedString", "o:oooo"},
    {"CFURLCopyLastPathComponent", "o:o"},
    // Unity 3 players' start-up (Kids vs Goblins). The wrapped app's Info.plist carries the guest's own
    // identifier, so the host's main bundle answers for the guest's.
    {"CFBundleGetIdentifier", "o:o"},
    {"CFBundleCopyPrivateFrameworksURL", "o:o"},
    {"CFBundleUnloadExecutable", "v:o"},
    {"CFRunLoopContainsSource", "B:ooo"},
    {"CGColorSpaceCreateWithName", "o:o"},
    {"IORegistryEntrySearchCFProperty", "o:upoou"},
    {"CFStringAppendPascalString", "v:opu"},
    {"CFLocaleCreateCanonicalLocaleIdentifierFromString", "o:oo"},
    {"CGDisplayUsesOpenGLAcceleration", "u:u"},
    {"NSBitsPerPixelFromDepth", "i:u"},
    {"NSBitsPerSampleFromDepth", "i:u"},
    {"NSColorSpaceFromDepth", "o:u"},
    {"NSNumberOfColorComponents", "i:o"},
    // Unity 4 players' start-up (Get To The Chopper).
    {"CFURLCreateWithBytes", "o:opiuo"},
    {"CFNetworkCopyProxiesForURL", "o:oo"},
    {"CSCopyMachineName", "o:"},
    {"IORegistryEntryFromPath", "u:up"},
    {"CGEventSourceFlagsState", "u:u"},
};
}  // namespace

B32_C_FUNCTIONS(kCoreFoundation, process);
// OSStatus LSOpenCFURLRef(CFURLRef, CFURLRef *outLaunchedURL)
B32_THUNK(_LSOpenCFURLRef) {
    id url = Bridge::shared()->toHost(c.args.ptr());
    GuestAddr launched = c.args.ptr();
    if (launched) c.mem.write<uint32_t>(launched, 0);
    if (b32::appkit::webLinkHeldBack(url)) return c.ret(0);
    CFURLRef opened = nullptr;
    OSStatus status = url ? LSOpenCFURLRef((__bridge CFURLRef)url, launched ? &opened : nullptr) : -50;
    if (launched && opened) c.mem.write<uint32_t>(launched, Bridge::shared()->toGuest((__bridge id)opened));
    c.ret(uint32_t(status));
}

// CFIndex arguments are 'z' above, but the range passed to CFStringFindAndReplace
// is by value, so it needs its own thunk: { location, length } in two words.
B32_THUNK(_CFStringFindAndReplace) {
    NSMutableString *string = object(c);
    NSString *find = object(c), *replace = object(c);
    CFRange range;
    range.location = c.args.i32();
    range.length = c.args.i32();
    c.ret(uint32_t(CFStringFindAndReplace((CFMutableStringRef)string, (CFStringRef)find, (CFStringRef)replace, range, c.args.u32())));
}

// Strings over the caller's own characters. A program can keep a string over a buffer of its own, have CF
// edit the string, and read the result in its buffer, as a string class over a fixed buffer does.
#if !defined(B32_GUEST_BIG_ENDIAN)
// Guest memory is the host's, and its UniChars are in the host's order, so the host string uses the buffer
// itself. It is never the string's to free (whatever deallocator the guest named is the guest's), and an
// edit that outgrows it moves the string to CF's own storage, as one past the buffer's capacity did.
B32_THUNK(_CFStringCreateMutableWithExternalCharactersNoCopy) {
    c.args.ptr();
    GuestAddr chars = c.args.ptr();
    int32_t length = c.args.i32(), capacity = c.args.i32();
    UniChar *buffer = chars ? c.mem.ptr<UniChar>(chars) : nullptr;
    CFMutableStringRef string = CFStringCreateMutableWithExternalCharactersNoCopy(nullptr, buffer, buffer ? length : 0, buffer ? capacity : 0, kCFAllocatorNull);
    c.ret(bridge(c).toGuest((id)string));
}
// void CFStringSetExternalCharactersNoCopy(CFMutableStringRef, UniChar *, CFIndex length, CFIndex capacity)
B32_THUNK(_CFStringSetExternalCharactersNoCopy) {
    CFMutableStringRef string = (CFMutableStringRef)object(c);
    GuestAddr chars = c.args.ptr();
    int32_t length = c.args.i32(), capacity = c.args.i32();
    UniChar *buffer = chars ? c.mem.ptr<UniChar>(chars) : nullptr;
    CFStringSetExternalCharactersNoCopy(string, buffer, buffer ? length : 0, buffer ? capacity : 0);
}
#else
// A big-endian guest's UniChars are the other way round, so its string holds a copy: callers fill the
// buffer first and then read the string, and edits don't reach the buffer.
B32_THUNK(_CFStringCreateMutableWithExternalCharactersNoCopy) {
    c.args.ptr();
    GuestAddr chars = c.args.ptr();
    int32_t length = c.args.i32();
    CFMutableStringRef string = CFStringCreateMutable(nullptr, 0);
    if (chars && length > 0) {
        std::vector<UniChar> text = c.mem.readArray<UniChar>(chars, size_t(length));
        CFStringAppendCharacters(string, text.data(), length);
    }
    c.ret(bridge(c).toGuest((id)string));
}
// void CFStringSetExternalCharactersNoCopy(CFMutableStringRef, UniChar *, CFIndex, CFIndex): the same copy,
// replacing what the string holds.
B32_THUNK(_CFStringSetExternalCharactersNoCopy) {
    CFMutableStringRef string = (CFMutableStringRef)object(c);
    GuestAddr chars = c.args.ptr();
    int32_t length = c.args.i32();
    c.args.i32();  // the capacity of the buffer it would point at
    CFStringDelete(string, CFRangeMake(0, CFStringGetLength(string)));
    if (chars && length > 0) {
        std::vector<UniChar> text = c.mem.readArray<UniChar>(chars, size_t(length));
        CFStringAppendCharacters(string, text.data(), length);
    }
}
#endif
// void CFStringDelete(CFMutableStringRef, CFRange): the range by value, location then length.
B32_THUNK(_CFStringDelete) {
    CFMutableStringRef string = (CFMutableStringRef)object(c);
    CFRange range;
    range.location = c.args.i32();
    range.length = c.args.i32();
    CFIndex length = CFStringGetLength(string);
    if (range.location < 0 || range.length < 0 || range.location + range.length > length) return;
    CFStringDelete(string, range);
}

// Pascal string out of a CFString: buffer holds length then bytes.
B32_THUNK(_CFStringGetPascalString) {
    NSString *string = object(c);
    GuestAddr buffer = c.args.ptr();
    int32_t size = c.args.i32();
    c.ret(CFStringGetPascalString((CFStringRef)string, c.mem.ptr<unsigned char>(buffer), size, c.args.u32()));
}
B32_THUNK(_CFURLCreateFromFSRef) {
    c.args.ptr();
    c.ret(bridge(c).toGuest((__bridge id)CFURLCreateFromFSRef(nullptr, fsRef(c, c.args.ptr()))));
}
// OSStatus FSRefMakePath(const FSRef *, UInt8 *path, UInt32 size): today's answers fnfErr for any size above 8192, natively too, and no path
// is longer than 1024. Soundboard gives it room for 10240.
B32_THUNK(_FSRefMakePath) {
    const GuestAddr ref = c.args.ptr(), path = c.args.ptr();
    const uint32_t size = std::min(c.args.u32(), 4096u);
    if (!ref || !path) return c.ret(uint32_t(-50));
    c.ret(uint32_t(FSRefMakePath(fsRef(c, ref), c.mem.ptr<UInt8>(path), size)));
}
// OSStatus FSPathMakeRef(const UInt8 *path, FSRef *, Boolean *isDirectory); with B32_TRACE_FILES each path
// and its result are logged.
B32_THUNK(_FSPathMakeRef) {
    const char *path = c.mem.cstr(c.args.ptr());
    GuestAddr ref = c.args.ptr(), isDirectory = c.args.ptr();
    Boolean directory = false;
    OSStatus status = FSPathMakeRef(reinterpret_cast<const UInt8 *>(path), ref ? fsRef(c, ref) : nullptr, &directory);
    if (isDirectory) c.mem.write<uint8_t>(isDirectory, directory);
    static const bool trace = getenv("B32_TRACE_FILES") != nullptr;
    if (trace) log("FSPathMakeRef(%s) = %d", path, int(status));
    c.ret(uint32_t(status));
}
// Boolean CFURLGetFSRef(CFURLRef, FSRef *): the URL made absolute first. CFBundleCopyResourcesDirectoryURL gives
// one relative to the bundle, which today's CFURLGetFSRef refuses ("passed a URL which has no scheme"), so Gratuitous
// Space Battles never found its Resources folder to change to.
B32_THUNK(_CFURLGetFSRef) {
    NSURL *url = object(c);
    if ([url isKindOfClass:[NSURL class]] && url.baseURL) url = url.absoluteURL;
    GuestAddr out = c.args.ptr();
    Boolean ok = CFURLGetFSRef((CFURLRef)url, fsRef(c, out));
    // A URL made from a path with its slashes escaped has no scheme, or the escaped path within the current folder
    // (NCH's programs, Copper and Switch): the path is what the escapes stand for.
    if (!ok && [url isKindOfClass:[NSURL class]] && [url.relativeString hasPrefix:@"%2F"])
        if (NSString *path = url.relativeString.stringByRemovingPercentEncoding)
            ok = FSPathMakeRef((const UInt8 *)path.fileSystemRepresentation, fsRef(c, out), nullptr) == noErr;
    if (!ok || getenv("B32_TRACE_FSREF")) log("CFURLGetFSRef(%s) %s", [url description].UTF8String, ok ? "found" : "failed");
    c.ret(ok);
}
// The allocator argument is a guest value the host can't use; the default is fine. JavaApplicationLauncher.framework,
// absent from macOS 26, is answered with JavaVM.framework, which macOS 26 still has: the JavaApplicationStub of Mac
// OS X 10.2 and 10.3 reads the launcher's version, and when it finds no bundle compares the Info.plist's JVMVersion
// with Java 1.3 and shows its "It requires a newer java" alert (TheGame's JVMVersion is 1.4*). With a version above
// 1.0.255 it calls launchJavaApplication, as on 10.4 and later.
B32_THUNK(_CFBundleCreate) {
    c.args.ptr();
    NSURL *url = object(c);
    if ([url isKindOfClass:[NSURL class]] &&
        [url.path.stringByStandardizingPath isEqualToString:@"/System/Library/PrivateFrameworks/JavaApplicationLauncher.framework"] &&
        ![[NSFileManager defaultManager] fileExistsAtPath:url.path])
        url = [NSURL fileURLWithPath:@"/System/Library/Frameworks/JavaVM.framework" isDirectory:YES];
    // QuickTime.framework, gone since macOS 10.15: CoreServices.framework stands for it, as a function is looked up here by its
    // name and not in the bundle. AmbrosiaTools asks it for BeginFullScreen, and Apeiron X then found no monitor.
    if ([url isKindOfClass:[NSURL class]] &&
        [url.path.stringByStandardizingPath isEqualToString:@"/System/Library/Frameworks/QuickTime.framework"] &&
        ![[NSFileManager defaultManager] fileExistsAtPath:url.path])
        url = [NSURL fileURLWithPath:@"/System/Library/Frameworks/CoreServices.framework" isDirectory:YES];
    c.ret(bridge(c).toGuest((__bridge id)CFBundleCreate(nullptr, (__bridge CFURLRef)url)));
}
B32_THUNK(_CFURLCreateCopyAppendingPathComponent) {
    c.args.ptr();
    NSURL *url = object(c);
    NSString *component = object(c);
    c.ret(bridge(c).toGuest((__bridge id)CFURLCreateCopyAppendingPathComponent(nullptr, (CFURLRef)url, (CFStringRef)component, c.args.u32() & 0xff)));
}
B32_THUNK(_CFURLCreateCopyDeletingLastPathComponent) {
    c.args.ptr();
    c.ret(bridge(c).toGuest((__bridge id)CFURLCreateCopyDeletingLastPathComponent(nullptr, (CFURLRef)object(c))));
}
namespace {
// The guest's kind of program: a thin i386 Mach-O, or a fat file with an i386 slice.
bool guestKind(const char *file) {
    FILE *f = std::fopen(file, "rb");
    if (!f) return false;
    uint32_t head[2] = {0, 0};
    bool ok = std::fread(head, 4, 2, f) == 2;
    bool found = false;
    if (ok && head[0] == 0xfeedface && head[1] == 7) found = true;  // MH_MAGIC, CPU_TYPE_X86
    if (ok && head[0] == 0xbebafeca) {  // FAT_MAGIC, read little-endian
        uint32_t count = __builtin_bswap32(head[1]);
        for (uint32_t i = 0; i < count && i < 8 && !found; i++) {
            uint32_t arch[5];
            if (std::fread(arch, 4, 5, f) != 5) break;
            if (__builtin_bswap32(arch[0]) == 7) found = true;
        }
    }
    std::fclose(f);
    return found;
}
// The bundle's program as guest code, loaded once (openLibrary keeps it by path): its handle, or 0 when the bundle's
// program isn't the guest's kind.
uint32_t guestBundleLibrary(Call &c, CFBundleRef bundle) {
    if (!bundle) return 0;
    CFURLRef url = CFBundleCopyExecutableURL(bundle);
    char path[PATH_MAX] = "";
    bool have = url && CFURLGetFileSystemRepresentation(url, true, reinterpret_cast<UInt8 *>(path), sizeof path);
    if (url) CFRelease(url);
    if (!have || !guestKind(path)) return 0;
    return c.rt.openLibrary(path, c.cpu);
}
}  // namespace

// Boolean CFBundleLoadExecutable(CFBundleRef): a bundle whose program is the guest's kind (an i386 plug-in: Ogre's
// RenderSystem_GL.bundle in Tiny Tumblers) is loaded as guest code, its exports then found by
// CFBundleGetFunctionPointerForName; any other is the host's to load.
B32_THUNK(_CFBundleLoadExecutable) {
    CFBundleRef bundle = (__bridge CFBundleRef)object(c);
    if (!bundle) {
        c.ret(0);
        return;
    }
    CFURLRef url = CFBundleCopyExecutableURL(bundle);
    char path[PATH_MAX] = "";
    bool have = url && CFURLGetFileSystemRepresentation(url, true, reinterpret_cast<UInt8 *>(path), sizeof path);
    if (url) CFRelease(url);
    if (have && guestKind(path) && c.rt.openLibrary(path, c.cpu)) {
        log("CFBundleLoadExecutable: %s loaded as guest code", path);
        c.ret(1);
        return;
    }
    c.ret(CFBundleLoadExecutable(bundle) ? 1u : 0u);
}
// void *CFBundleGetFunctionPointerForName(CFBundleRef, CFStringRef name): how a program asks a framework
// for a function it may not have (OpenGL's extensions, looked up one name at a time). A function with a
// thunk is that thunk's stub, and the program's own is its export; anything else is "no such function".
// A bundle of guest code is loaded first if it isn't yet, as CFBundle does, and the name is looked for in its own
// exports (Zinc asks the Flash Player plug-in it unpacks for NP_GetEntryPoints with no CFBundleLoadExecutable: MooPuu).
B32_THUNK(_CFBundleGetFunctionPointerForName) {
    CFBundleRef bundle = (__bridge CFBundleRef)object(c);
    NSString *name = object(c);
    if (![name isKindOfClass:[NSString class]] || !name.length) {
        c.ret(0);
        return;
    }
    std::string symbol = std::string("_") + name.UTF8String;
    GuestAddr code = 0;
    if (uint32_t library = guestBundleLibrary(c, bundle)) code = c.rt.librarySymbol(library, symbol);
    if (!code) code = c.rt.lookUp(symbol, true);
    if (!code) log("CFBundleGetFunctionPointerForName(%s): none here", name.UTF8String);
    else if (getenv("B32_TRACE_LOOKUP")) log("CFBundleGetFunctionPointerForName(%s) -> 0x%08x", name.UTF8String, code);
#if defined(B32_GUEST_PPC)
    // A CFM caller calls what it gets through a transition vector, { code, TOC }, without wrapping it itself
    // (Zoombinis Mountain Rescue's OSXVideoRequest, for ApplicationServices' display calls): it gets one. A variable
    // asked for so (Bubble Trouble's errno) is given as it is.
    if (code && b32::PowerCpu::isCfmCode(c.cpu.returnAddress()) && !c.rt.dataSymbol(symbol)) {
        GuestAddr vector = c.heap.calloc(1, 8);
        c.mem.write<uint32_t>(vector, code);
        code = vector;
    }
#endif
    c.ret(code);
}

// void *CFBundleGetDataPointerForName(CFBundleRef, CFStringRef name): the address of a variable or constant, looked for
// the bundle's own guest exports, then what Bridge32 serves as data (its data symbols, Objective-C data, the host's
// object constants). NULL for none.
namespace {
GuestAddr bundleDataPointer(Call &c, CFBundleRef bundle, NSString *name) {
    if (![name isKindOfClass:[NSString class]] || !name.length) return 0;
    std::string symbol = std::string("_") + name.UTF8String;
    GuestAddr found = 0;
    if (uint32_t library = bundle ? guestBundleLibrary(c, bundle) : 0) found = c.rt.librarySymbol(library, symbol);
    // Not lookUp, which gives a function's thunk stub: a caller reads a variable through what it gets, and PyObjC read
    // a stub's code as a string.
    if (!found) found = c.rt.dataSymbol(symbol);
    if (!found) found = bridge(c).resolveDataSymbol(symbol);
    if (!found) found = bridge(c).resolveHostConstant(symbol);
    if (!found) log("CFBundleGetDataPointerForName(%s): none here", name.UTF8String);
    return found;
}
}  // namespace
B32_THUNK(_CFBundleGetDataPointerForName) {
    CFBundleRef bundle = (__bridge CFBundleRef)object(c);
    NSString *name = object(c);
    c.ret(bundleDataPointer(c, bundle, name));
}
// void CFBundleGetDataPointersForNames(CFBundleRef, CFArrayRef names, void *pointers[]): one at a time, as above.
// PyObjC's Foundation and AppKit modules get the frameworks' constants so (Ren'Py's games).
B32_THUNK(_CFBundleGetDataPointersForNames) {
    CFBundleRef bundle = (__bridge CFBundleRef)object(c);
    NSArray *names = object(c);
    GuestAddr out = c.args.ptr();
    if (![names isKindOfClass:[NSArray class]] || !out) return;
    for (NSUInteger i = 0; i < names.count; i++)
        c.mem.write<uint32_t>(out + uint32_t(i) * 4, bundleDataPointer(c, bundle, names[i]));
}

// --- File Manager: FSRef is opaque and the same on both sides ------------------------------
// The rest isn't for a big-endian guest: UTF-16 names, 64-bit outputs and the
// catalog info structure, which have the host's byte order, get thunks of their
// own below.

namespace {
const CFunction kFiles[] = {
    {"FSFindFolder", "i:iuup"},
    {"FSDeleteObject", "i:p"},
#if !defined(B32_GUEST_BIG_ENDIAN)
    {"FSGetDataForkName", "i:p"},
#endif
};
}  // namespace
B32_C_FUNCTIONS(kFiles, process);

// OSErr FSMakeFSRefUnicode(const FSRef *parent, UniCharCount, const UniChar *, TextEncoding, FSRef *):
// explicit for both guests, to name what wasn't found.
B32_THUNK(_FSMakeFSRefUnicode) {
    GuestAddr parent = c.args.ptr();
    uint32_t length = c.args.u32();
    GuestAddr name = c.args.ptr();
    TextEncoding hint = c.args.u32();
    GuestAddr out = c.args.ptr();
    std::vector<UniChar> text = c.mem.readArray<UniChar>(name, length);
    // ".." is the parent's own parent: today's File Manager refuses the name (bdNamErr), and Word Challenge Extreme
    // walks up from Contents/MacOS that way, going on with the FSRef it did not get.
    if (length == 2 && text[0] == '.' && text[1] == '.' && parent && out) {
        FSRef up;
        OSErr error = FSGetCatalogInfo(fsRef(c, parent), kFSCatInfoNone, nullptr, nullptr, nullptr, &up);
        if (!error) *fsRef(c, out) = up;
        return c.ret(uint32_t(int32_t(error)));
    }
    OSErr error = FSMakeFSRefUnicode(fsRef(c, parent), length, text.data(), hint, fsRef(c, out));
    // The start-up disk by its name, below the root that stands for the parent of all disks here.
    if (error && length == 12) {
        char path[PATH_MAX] = "";
        NSString *wanted = [NSString stringWithCharacters:text.data() length:length];
        if ([wanted isEqualToString:@"Macintosh HD"] && FSRefMakePath(fsRef(c, parent), reinterpret_cast<uint8_t *>(path), sizeof path) == noErr &&
            !std::strcmp(path, "/"))
            error = FSPathMakeRef(reinterpret_cast<const UInt8 *>("/"), fsRef(c, out), nullptr);
    }
    if (error) {  // the name it wanted, and where: a missing resource named for the log
        char path[PATH_MAX] = "";
        FSRefMakePath(fsRef(c, parent), reinterpret_cast<uint8_t *>(path), sizeof path);
        CFStringRef string = CFStringCreateWithCharacters(nullptr, text.data(), length);
        log("FSMakeFSRefUnicode %s/%s -> %d", path, [(__bridge NSString *)string UTF8String] ?: "?", error);
        if (string) CFRelease(string);
    }
    c.ret(uint32_t(int32_t(error)));
}

// OSErr PBMakeFSRefUnicodeSync(FSRefParam *): FSMakeFSRefUnicode with its arguments in the block (10.6 SDK, i386:
// ioResult at 16, ref 28, nameLength 40, name 44, newRef 60, textEncodingHint 64).
B32_THUNK(_PBMakeFSRefUnicodeSync) {
    GuestAddr pb = c.args.ptr();
    GuestAddr parent = c.mem.read<uint32_t>(pb + 28);
    uint32_t length = c.mem.read<uint32_t>(pb + 40);
    GuestAddr name = c.mem.read<uint32_t>(pb + 44);
    GuestAddr out = c.mem.read<uint32_t>(pb + 60);
    TextEncoding hint = c.mem.read<uint32_t>(pb + 64);
    std::vector<UniChar> text = c.mem.readArray<UniChar>(name, length);
    OSErr error = parent && out ? FSMakeFSRefUnicode(fsRef(c, parent), length, text.data(), hint, fsRef(c, out)) : paramErr;
    c.mem.write<int16_t>(pb + 16, error);
    c.ret(uint32_t(int32_t(error)));
}
// OSStatus FSEjectVolumeSync(FSVolumeRefNum, OptionBits, pid_t *dissenter): nothing is ejected (a guest has no
// business with the Mac's own volumes; CD games ask on quitting), and it says it went well.
B32_THUNK(_FSEjectVolumeSync) {
    c.args.i32();
    c.args.u32();
    if (GuestAddr dissenter = c.args.ptr()) c.mem.write<int32_t>(dissenter, 0);
    c.ret(0);
}

#if defined(B32_GUEST_BIG_ENDIAN)
// OSErr FSGetDataForkName(HFSUniStr255 *): { UInt16 length; UniChar unicode[255] }
B32_THUNK(_FSGetDataForkName) {
    GuestAddr out = c.args.ptr();
    HFSUniStr255 name;
    OSErr error = FSGetDataForkName(&name);
    c.mem.write<uint16_t>(out, name.length);
    c.mem.writeArray<UniChar>(out + 2, name.unicode, name.length);
    c.ret(uint32_t(int32_t(error)));
}
// OSErr FSGetResourceForkName(HFSUniStr255 *): the same for the resource fork, "RESOURCE_FORK" (Subway Scramble's
// DRM wrapper writes its game's resource fork under it).
B32_THUNK(_FSGetResourceForkName) {
    GuestAddr out = c.args.ptr();
    HFSUniStr255 name;
    OSErr error = FSGetResourceForkName(&name);
    c.mem.write<uint16_t>(out, name.length);
    c.mem.writeArray<UniChar>(out + 2, name.unicode, name.length);
    c.ret(uint32_t(int32_t(error)));
}
// OSErr FSCreateFileUnicode(parent, UniCharCount, name, whichInfo, const FSCatalogInfo *, FSRef *, FSSpec *):
#endif

// --- catalog info --------------------------------------------------------------------------------
// A 32-bit program's FSCatalogInfo is 144 bytes; the host's is 148, its permissions holding a pointer where
// the guest's has a reserved word, so everything after them sits four bytes further on. The record is
// rebuilt field by field in either direction, never passed through.
namespace {
UTCDateTime guestDate(Call &c, GuestAddr p) {
    return {c.mem.read<uint16_t>(p), c.mem.read<uint32_t>(p + 2), c.mem.read<uint16_t>(p + 6)};
}
// Finder info is sixteen bytes of fields, whose sizes depend on what it describes; `sizes` gives them.
void finderFieldsFromGuest(Call &c, GuestAddr p, UInt8 *host, const char *sizes) {
    for (uint32_t at = 0; *sizes; at += uint32_t(*sizes - '0'), sizes++) {
        if (*sizes == '4') {
            uint32_t value = c.mem.read<uint32_t>(p + at);
            std::memcpy(host + at, &value, 4);
        } else {
            uint16_t value = c.mem.read<uint16_t>(p + at);
            std::memcpy(host + at, &value, 2);
        }
    }
}
FSCatalogInfo catalogInfoFromGuest(Call &c, GuestAddr p, bool directory) {
    FSCatalogInfo info = {};
    info.nodeFlags = c.mem.read<uint16_t>(p);
    info.sharingFlags = c.mem.read<uint8_t>(p + 12);
    info.userPrivileges = c.mem.read<uint8_t>(p + 13);
    info.createDate = guestDate(c, p + 16);
    info.contentModDate = guestDate(c, p + 24);
    info.attributeModDate = guestDate(c, p + 32);
    info.accessDate = guestDate(c, p + 40);
    info.backupDate = guestDate(c, p + 48);
    info.permissions.userID = c.mem.read<uint32_t>(p + 56);
    info.permissions.groupID = c.mem.read<uint32_t>(p + 60);
    info.permissions.userAccess = c.mem.read<uint8_t>(p + 65);
    info.permissions.mode = c.mem.read<uint16_t>(p + 66);
    // A file's: type, creator, flags, location (two shorts), a reserved short. A folder's: its window's
    // rectangle (four shorts), flags, location, a reserved short.
    finderFieldsFromGuest(c, p + 72, info.finderInfo, directory ? "22222222" : "442222");
    // A file's: four reserved shorts, extended flags, a reserved short, the put-away folder. A folder's:
    // a scroll position (two shorts), a reserved long, extended flags, a reserved short, the put-away folder.
    finderFieldsFromGuest(c, p + 88, info.extFinderInfo, directory ? "224224" : "2222224");
    info.textEncodingHint = c.mem.read<uint32_t>(p + 140);
    return info;
}
// The fields a program may set on creating or changing an item; the rest of the bitmap is what the file
// system decides (sizes, IDs), which the host refuses to be told.
constexpr FSCatalogInfoBitmap kSettableInfo = kFSCatInfoNodeFlags | kFSCatInfoCreateDate | kFSCatInfoContentMod | kFSCatInfoAttrMod |
                                              kFSCatInfoAccessDate | kFSCatInfoBackupDate | kFSCatInfoPermissions | kFSCatInfoFinderInfo |
                                              kFSCatInfoFinderXInfo | kFSCatInfoTextEncoding;
}  // namespace

// OSErr FSSetCatalogInfo(const FSRef *, FSCatalogInfoBitmap whichInfo, const FSCatalogInfo *)
B32_THUNK(_FSSetCatalogInfo) {
    FSRef *ref = fsRef(c, c.args.ptr());
    FSCatalogInfoBitmap which = c.args.u32() & kSettableInfo;
    GuestAddr guest = c.args.ptr();
    if (!guest || !which) {
        c.ret(0);
        return;
    }
    FSCatalogInfo current = {};
    bool directory = FSGetCatalogInfo(ref, kFSCatInfoNodeFlags, &current, nullptr, nullptr, nullptr) == noErr && (current.nodeFlags & kFSNodeIsDirectoryMask);
    FSCatalogInfo info = catalogInfoFromGuest(c, guest, directory);
    c.ret(uint32_t(int32_t(FSSetCatalogInfo(ref, which, &info))));
}

namespace {
// The FSSpec of a file or folder just made, from its path.
void writeCreatedSpec(Call &c, GuestAddr spec, const FSRef &ref) {
    UInt8 path[1024];
    if (FSRefMakePath(&ref, path, sizeof path) == noErr) b32::appkit::writeFileSpec(c, spec, reinterpret_cast<const char *>(path));
}
}  // namespace
// OSErr FSCreateFileUnicode(parent, UniCharCount, name, whichInfo, const FSCatalogInfo *, FSRef *, FSSpec *)
B32_THUNK(_FSCreateFileUnicode) {
    GuestAddr parent = c.args.ptr();
    uint32_t length = c.args.u32();
    GuestAddr name = c.args.ptr();
    FSCatalogInfoBitmap which = c.args.u32() & kSettableInfo;
    GuestAddr guest = c.args.ptr();
    GuestAddr out = c.args.ptr(), spec = c.args.ptr();
    std::vector<UniChar> text = c.mem.readArray<UniChar>(name, length);
    FSCatalogInfo info = {};
    if (guest && which) info = catalogInfoFromGuest(c, guest, false);
    else which = kFSCatInfoNone;
    FSRef made;
    OSErr error = FSCreateFileUnicode(fsRef(c, parent), length, text.data(), which, which ? &info : nullptr, &made, nullptr);
    if (error == noErr && out) *fsRef(c, out) = made;
    // The new file's FSSpec too: REALbasic writes a movie resource into a new temporary file through it, then opens
    // the file as a movie (RuntimeGetMovieFromResource; Heat Stroke's intro).
    if (error == noErr && spec) writeCreatedSpec(c, spec, made);
    c.ret(uint32_t(int32_t(error)));
}

// OSErr FSCreateDirectoryUnicode(parent, UniCharCount, name, whichInfo, const FSCatalogInfo *, FSRef *,
//                                FSSpec *, UInt32 *newDirID): the catalog info isn't converted.
B32_THUNK(_FSCreateDirectoryUnicode) {
    GuestAddr parent = c.args.ptr();
    uint32_t length = c.args.u32();
    GuestAddr name = c.args.ptr();
    c.args.u32();
    c.args.ptr();
    GuestAddr out = c.args.ptr(), spec = c.args.ptr();
    GuestAddr directoryID = c.args.ptr();
    std::vector<UniChar> text = c.mem.readArray<UniChar>(name, length);
    UInt32 id = 0;
    OSErr error = FSCreateDirectoryUnicode(fsRef(c, parent), length, text.data(), 0, nullptr, out ? fsRef(c, out) : nullptr, nullptr, &id);
    // A directory that already exists reports dupFNErr without a reference, yet
    // callers go on to ask for its path, so hand back a reference to it.
    if (error == dupFNErr && out) {
        UInt8 base[1024];
        NSString *leaf = [NSString stringWithCharacters:text.data() length:text.size()];
        if (FSRefMakePath(fsRef(c, parent), base, sizeof base) == noErr) {
            NSString *path = [[NSString stringWithUTF8String:reinterpret_cast<char *>(base)] stringByAppendingPathComponent:leaf];
            if (FSPathMakeRef(reinterpret_cast<const UInt8 *>(path.fileSystemRepresentation), fsRef(c, out), nullptr) == noErr) error = noErr;
        }
    }
    if (directoryID) c.mem.write<uint32_t>(directoryID, id);
    if (error == noErr && spec && out) writeCreatedSpec(c, spec, *fsRef(c, out));
    c.ret(uint32_t(int32_t(error)));
}
// --- forks: Unix file descriptors, as the older calls' reference numbers are (carbon_files.mm) -----------------
//
// On Mac OS X one numbering serves both: a fork FSOpenFork opened is read with FSRead or PBReadSync, sized with
// GetEOF and closed with FSClose (Unity 1.x's FileObject2: Phoenix Final), and FSpOpenDF's number works with
// FSReadFork. The older calls here take a file descriptor, so the fork calls do too. Positioning modes (Files.h):
// fsAtMark 0, fsFromStart 1, fsFromLEOF 2, fsFromMark 3, in the low two bits (the rest are cache hints).
namespace {
// The absolute position a mode and offset name, or -1.
off_t forkPosition(int fd, UInt16 mode, SInt64 offset) {
    switch (mode & 3) {
    case 0: return ::lseek(fd, 0, SEEK_CUR);
    case 1: return off_t(offset);
    case 2: {
        struct stat st;
        return ::fstat(fd, &st) == 0 ? st.st_size + off_t(offset) : -1;
    }
    default: {
        off_t mark = ::lseek(fd, 0, SEEK_CUR);
        return mark < 0 ? -1 : mark + off_t(offset);
    }
    }
}
bool isOpen(int fd) { return fd >= 0 && ::fcntl(fd, F_GETFD) != -1; }
}  // namespace

// OSErr FSOpenFork(const FSRef *, UniCharCount forkNameLength, const UniChar *forkName, SInt8 permissions,
// SInt16 *forkRefNum): the data fork for an empty name, the resource fork for FSGetResourceForkName's.
B32_THUNK(_FSOpenFork) {
    const FSRef *ref = fsRef(c, c.args.ptr());
    uint32_t nameLength = c.args.u32();
    std::vector<UniChar> name = c.mem.readArray<UniChar>(c.args.ptr(), nameLength);
    SInt8 permissions = SInt8(c.args.u32());
    GuestAddr out = c.args.ptr();
    UInt8 base[PATH_MAX];
    OSErr error = FSRefMakePath(ref, base, sizeof base);
    if (error != noErr) return c.ret(uint32_t(int32_t(error)));
    std::string path = reinterpret_cast<const char *>(base);
    HFSUniStr255 resource;
    FSGetResourceForkName(&resource);
    if (nameLength == resource.length && std::equal(name.begin(), name.end(), resource.unicode)) path += "/..namedfork/rsrc";
    else if (nameLength != 0) return c.ret(uint32_t(int32_t(errFSForkNotFound)));
    int flags = permissions == fsRdPerm ? O_RDONLY : permissions == fsWrPerm ? O_WRONLY : O_RDWR;
    int fd = ::open(path.c_str(), flags);
    if (fd < 0 && flags == O_RDWR && permissions == fsCurPerm) fd = ::open(path.c_str(), O_RDONLY);
    if (fd < 0 || fd > 0x7fff) {
        if (fd >= 0) ::close(fd);
        return c.ret(uint32_t(int32_t(errno == ENOENT ? fnfErr : errno == EACCES || errno == EPERM ? permErr : ioErr)));
    }
    ::fcntl(fd, F_SETFD, FD_CLOEXEC);
    if (out) c.mem.write<int16_t>(out, int16_t(fd));
    c.ret(0);
}
// OSErr FSCloseFork(FSIORefNum)
B32_THUNK(_FSCloseFork) { c.ret(uint32_t(int32_t(::close(int16_t(c.args.i32())) == 0 ? noErr : rfNumErr))); }
// OSErr FSFlushFork(FSIORefNum)
B32_THUNK(_FSFlushFork) {
    int fd = int16_t(c.args.i32());
    c.ret(uint32_t(int32_t(!isOpen(fd) ? rfNumErr : ::fsync(fd) == 0 ? noErr : ioErr)));
}
// OSErr FSGetForkCBInfo(FSIORefNum desired, FSVolumeRefNum, short *iterator, short *actual, FSForkInfo *, FSRef *,
// HFSUniStr255 *forkName): an open fork by its number. FSForkInfo is 48 bytes: flags 0 (1 writable, 2 a resource fork),
// permissions 1 (Files.h's fsRdPerm 1, fsWrPerm 2, fsRdWrPerm 3), volume 2, nodeID 8, forkID 12, position 16, logical and
// physical EOF 24 and 32, process 40. Going through all open forks (desired 0) finds none.
B32_THUNK(_FSGetForkCBInfo) {
    int fd = int16_t(c.args.i32());
    c.args.i32();
    c.args.ptr();
    GuestAddr actual = c.args.ptr(), info = c.args.ptr(), ref = c.args.ptr(), name = c.args.ptr();
    if (fd == 0) return c.ret(uint32_t(int32_t(errFSNoMoreItems)));
    struct stat st;
    char path[PATH_MAX];
    if (!isOpen(fd) || ::fstat(fd, &st) != 0 || ::fcntl(fd, F_GETPATH, path) != 0) return c.ret(uint32_t(int32_t(rfNumErr)));
    std::string file = path;
    const std::string rsrc = "/..namedfork/rsrc";
    const bool resource = file.size() > rsrc.size() && file.compare(file.size() - rsrc.size(), rsrc.size(), rsrc) == 0;
    if (resource) file.resize(file.size() - rsrc.size());
    FSRef host;
    OSStatus status = FSPathMakeRef(reinterpret_cast<const UInt8 *>(file.c_str()), &host, nullptr);
    if (status != noErr) return c.ret(uint32_t(status));
    if (actual) c.mem.write<int16_t>(actual, int16_t(fd));
    if (info) {
        FSCatalogInfo volume = {};
        FSGetCatalogInfo(&host, kFSCatInfoVolume, &volume, nullptr, nullptr, nullptr);
        const int mode = ::fcntl(fd, F_GETFL) & O_ACCMODE;
        for (uint32_t i = 0; i < 48; i += 4) c.mem.write<uint32_t>(info + i, 0);
        c.mem.write<uint8_t>(info, uint8_t((mode != O_RDONLY ? 1 : 0) | (resource ? 2 : 0)));
        c.mem.write<uint8_t>(info + 1, mode == O_RDONLY ? fsRdPerm : mode == O_WRONLY ? fsWrPerm : fsRdWrPerm);
        c.mem.write<int16_t>(info + 2, volume.volume);
        c.mem.write<uint32_t>(info + 8, uint32_t(st.st_ino));
        c.mem.write<uint64_t>(info + 16, uint64_t(std::max<off_t>(0, ::lseek(fd, 0, SEEK_CUR))));
        c.mem.write<uint64_t>(info + 24, uint64_t(st.st_size));
        c.mem.write<uint64_t>(info + 32, uint64_t(st.st_blocks) * 512);
    }
    if (ref) *fsRef(c, ref) = host;
    if (name) {
        HFSUniStr255 text = {};
        if (resource) FSGetResourceForkName(&text);
        c.mem.write<uint16_t>(name, text.length);
        c.mem.writeArray<UniChar>(name + 2, text.unicode, text.length);
    }
    c.ret(0);
}
// OSErr FSGetForkSize(FSIORefNum, SInt64 *forkSize)
B32_THUNK(_FSGetForkSize) {
    int fd = int16_t(c.args.i32());
    GuestAddr out = c.args.ptr();
    struct stat st;
    if (::fstat(fd, &st) != 0) return c.ret(uint32_t(int32_t(rfNumErr)));
    if (out) c.mem.write<int64_t>(out, st.st_size);
    c.ret(0);
}
// OSErr FSGetForkPosition(FSIORefNum, SInt64 *position)
B32_THUNK(_FSGetForkPosition) {
    int fd = int16_t(c.args.i32());
    GuestAddr out = c.args.ptr();
    off_t at = ::lseek(fd, 0, SEEK_CUR);
    if (at < 0) return c.ret(uint32_t(int32_t(rfNumErr)));
    if (out) c.mem.write<int64_t>(out, at);
    c.ret(0);
}
// OSErr FSCreateFork(const FSRef *, UniCharCount nameLength, const UniChar *name)
B32_THUNK(_FSCreateFork) {
    const FSRef *ref = fsRef(c, c.args.ptr());
    uint32_t nameLength = c.args.u32();
    std::vector<UniChar> name = c.mem.readArray<UniChar>(c.args.ptr(), nameLength);
    c.ret(uint32_t(int32_t(FSCreateFork(ref, nameLength, name.data()))));
}
// OSErr FSAllocateFork(FSIORefNum, FSAllocationFlags, UInt16 positionMode, SInt64 positionOffset,
//                      UInt64 requestCount, UInt64 *actualCount): space is the file system's to find as written;
// all of it is granted.
B32_THUNK(_FSAllocateFork) {
    int fd = int16_t(c.args.i32());
    c.args.u32();
    c.args.u32();
    c.args.u64();
    UInt64 request = c.args.u64();
    GuestAddr actualOut = c.args.ptr();
    if (!isOpen(fd)) return c.ret(uint32_t(int32_t(rfNumErr)));
    if (actualOut) c.mem.write<uint64_t>(actualOut, request);
    c.ret(0);
}
// OSErr FSIterateForks(const FSRef *, CatPositionRec *iterator, HFSUniStr255 *forkName, SInt64 *forkSize,
//                      UInt64 *forkPhysicalSize): the iterator is a long that starts at 0 and six shorts the
// file system keeps its place in.
B32_THUNK(_FSIterateForks) {
    const FSRef *ref = fsRef(c, c.args.ptr());
    GuestAddr position = c.args.ptr(), nameOut = c.args.ptr(), sizeOut = c.args.ptr(), physicalOut = c.args.ptr();
    CatPositionRec iterator = {};
    iterator.initialize = c.mem.read<int32_t>(position);
    for (int i = 0; i < 6; i++) iterator.priv[i] = c.mem.read<int16_t>(position + 4 + uint32_t(i) * 2);
    HFSUniStr255 name = {};
    SInt64 size = 0;
    UInt64 physical = 0;
    OSErr error = FSIterateForks(ref, &iterator, &name, &size, &physical);
    c.mem.write<int32_t>(position, int32_t(iterator.initialize));
    for (int i = 0; i < 6; i++) c.mem.write<int16_t>(position + 4 + uint32_t(i) * 2, iterator.priv[i]);
    if (error == noErr) {
        if (nameOut) {
            c.mem.write<uint16_t>(nameOut, name.length);
            c.mem.writeArray<UniChar>(nameOut + 2, name.unicode, name.length);
        }
        if (sizeOut) c.mem.write<int64_t>(sizeOut, size);
        if (physicalOut) c.mem.write<uint64_t>(physicalOut, physical);
    }
    c.ret(uint32_t(int32_t(error)));
}
namespace {
// OSErr FSReadFork/FSWriteFork(FSIORefNum, UInt16 positionMode, SInt64 positionOffset, ByteCount requestCount,
// void *buffer, ByteCount *actualCount): from the position named, the mark left after what was moved; a read that
// reaches the end of the fork early is eofErr, with the count read.
void forkTransfer(Call &c, bool write) {
    int fd = int16_t(c.args.i32());
    UInt16 mode = UInt16(c.args.u32());
    SInt64 offset = SInt64(c.args.u64());
    ByteCount count = c.args.u32();
    GuestAddr buffer = c.args.ptr(), actualOut = c.args.ptr();
    if (actualOut) c.mem.write<uint32_t>(actualOut, 0);
    if (!isOpen(fd)) return c.ret(uint32_t(int32_t(rfNumErr)));
    off_t at = forkPosition(fd, mode, offset);
    if (at < 0 || ::lseek(fd, at, SEEK_SET) < 0) return c.ret(uint32_t(int32_t(posErr)));
    ByteCount done = 0;
    uint8_t *p = count ? c.mem.ptr<uint8_t>(buffer) : nullptr;
    while (done < count) {
        ssize_t n = write ? ::write(fd, p + done, count - done) : ::read(fd, p + done, count - done);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) break;
        done += ByteCount(n);
    }
    if (actualOut) c.mem.write<uint32_t>(actualOut, uint32_t(done));
    c.ret(uint32_t(int32_t(done == count ? noErr : write ? (errno == ENOSPC ? dskFulErr : ioErr) : eofErr)));
}
}  // namespace
B32_THUNK(_FSReadFork) { forkTransfer(c, false); }
B32_THUNK(_FSWriteFork) { forkTransfer(c, true); }
// OSErr FSSetForkPosition(FSIORefNum, UInt16 positionMode, SInt64 positionOffset)
B32_THUNK(_FSSetForkPosition) {
    int fd = int16_t(c.args.i32());
    UInt16 mode = UInt16(c.args.u32());
    SInt64 offset = SInt64(c.args.u64());
    if (!isOpen(fd)) return c.ret(uint32_t(int32_t(rfNumErr)));
    off_t at = forkPosition(fd, mode, offset);
    c.ret(uint32_t(int32_t(at >= 0 && ::lseek(fd, at, SEEK_SET) >= 0 ? noErr : posErr)));
}
// OSErr FSSetForkSize(FSIORefNum, UInt16 positionMode, SInt64 positionOffset): the end of the fork moved to the
// position named; a mark past it comes back to it.
B32_THUNK(_FSSetForkSize) {
    int fd = int16_t(c.args.i32());
    UInt16 mode = UInt16(c.args.u32());
    SInt64 offset = SInt64(c.args.u64());
    if (!isOpen(fd)) return c.ret(uint32_t(int32_t(rfNumErr)));
    off_t size = forkPosition(fd, mode, offset);
    if (size < 0) return c.ret(uint32_t(int32_t(posErr)));
    if (::ftruncate(fd, size) != 0) return c.ret(uint32_t(int32_t(errno == ENOSPC ? dskFulErr : ioErr)));
    if (::lseek(fd, 0, SEEK_CUR) > size) ::lseek(fd, size, SEEK_SET);
    c.ret(0);
}
// The fork calls with their arguments in an FSForkIOParam (68k-aligned, Files.h; offsets from the 10.4u SDK through
// i386layout.py): ioResult 16, forkRefNum 24, buffer 32, requestCount 36, actualCount 40, positionMode 44,
// positionOffset 46 (an SInt64: the position asked for, and the mark, or the size, back) (Word Challenge Extreme).
namespace {
int16_t finishForkBlock(Call &c, GuestAddr pb, OSErr error) {
    c.mem.write<int16_t>(pb + 16, error);
    c.ret(uint32_t(int32_t(error)));
    return error;
}
void forkBlockMark(Call &c, GuestAddr pb, int fd) { c.mem.write<int64_t>(pb + 46, int64_t(::lseek(fd, 0, SEEK_CUR))); }
void forkBlockTransfer(Call &c, bool write) {
    GuestAddr pb = c.args.ptr();
    int fd = c.mem.read<int16_t>(pb + 24);
    uint32_t count = c.mem.read<uint32_t>(pb + 36);
    GuestAddr buffer = c.mem.read<uint32_t>(pb + 32);
    c.mem.write<uint32_t>(pb + 40, 0);
    if (!isOpen(fd)) return void(finishForkBlock(c, pb, rfNumErr));
    off_t at = forkPosition(fd, c.mem.read<uint16_t>(pb + 44), c.mem.read<int64_t>(pb + 46));
    if (at < 0 || ::lseek(fd, at, SEEK_SET) < 0) return void(finishForkBlock(c, pb, posErr));
    uint32_t done = 0;
    uint8_t *p = count ? c.mem.ptr<uint8_t>(buffer) : nullptr;
    while (done < count) {
        ssize_t n = write ? ::write(fd, p + done, count - done) : ::read(fd, p + done, count - done);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) break;
        done += uint32_t(n);
    }
    c.mem.write<uint32_t>(pb + 40, done);
    forkBlockMark(c, pb, fd);
    finishForkBlock(c, pb, done == count ? noErr : write ? (errno == ENOSPC ? dskFulErr : ioErr) : eofErr);
}
}  // namespace
// OSErr PBReadForkSync(FSForkIOParam *), PBWriteForkSync(FSForkIOParam *): FSReadFork and FSWriteFork.
B32_THUNK(_PBReadForkSync) { forkBlockTransfer(c, false); }
B32_THUNK(_PBWriteForkSync) { forkBlockTransfer(c, true); }
// OSErr PBGetForkSizeSync(FSForkIOParam *): the size in positionOffset.
B32_THUNK(_PBGetForkSizeSync) {
    GuestAddr pb = c.args.ptr();
    struct stat st;
    if (::fstat(c.mem.read<int16_t>(pb + 24), &st) != 0) return void(finishForkBlock(c, pb, rfNumErr));
    c.mem.write<int64_t>(pb + 46, int64_t(st.st_size));
    finishForkBlock(c, pb, noErr);
}
// OSErr PBSetForkPositionSync(FSForkIOParam *): the mark moved to positionMode and positionOffset.
B32_THUNK(_PBSetForkPositionSync) {
    GuestAddr pb = c.args.ptr();
    int fd = c.mem.read<int16_t>(pb + 24);
    if (!isOpen(fd)) return void(finishForkBlock(c, pb, rfNumErr));
    off_t at = forkPosition(fd, c.mem.read<uint16_t>(pb + 44), c.mem.read<int64_t>(pb + 46));
    finishForkBlock(c, pb, at >= 0 && ::lseek(fd, at, SEEK_SET) >= 0 ? noErr : posErr);
}
// OSErr PBSetForkSizeSync(FSForkIOParam *): FSSetForkSize, the end where positionMode and positionOffset say.
B32_THUNK(_PBSetForkSizeSync) {
    GuestAddr pb = c.args.ptr();
    int fd = c.mem.read<int16_t>(pb + 24);
    if (!isOpen(fd)) return void(finishForkBlock(c, pb, rfNumErr));
    off_t size = forkPosition(fd, c.mem.read<uint16_t>(pb + 44), c.mem.read<int64_t>(pb + 46));
    if (size < 0) return void(finishForkBlock(c, pb, posErr));
    if (::ftruncate(fd, size) != 0) return void(finishForkBlock(c, pb, errno == ENOSPC ? dskFulErr : ioErr));
    if (::lseek(fd, 0, SEEK_CUR) > size) ::lseek(fd, size, SEEK_SET);
    finishForkBlock(c, pb, noErr);
}

// --- Memory Manager: blocks from the guest heap -----------------------------------------

namespace {
GuestAddr newPointer(Call &c, bool clear) {
    uint32_t size = c.args.u32();
    GuestAddr p = clear ? c.heap.calloc(1, std::max(size, 1u)) : c.heap.alloc(std::max(size, 1u));
    lastMemError = p ? kNoErr : kMemFullErr;
    return p;
}
}  // namespace

B32_THUNK(_NewPtr) { c.ret(newPointer(c, false)); }
B32_THUNK(_NewPtrClear) { c.ret(newPointer(c, true)); }
B32_THUNK(_DisposePtr) {
    c.heap.free(c.args.ptr());
    lastMemError = kNoErr;
}
B32_THUNK(_GetPtrSize) { c.ret(c.heap.sizeOf(c.args.ptr())); }
B32_THUNK(_SetPtrSize) {
    GuestAddr p = c.args.ptr();
    uint32_t size = c.args.u32();
    lastMemError = size <= c.heap.sizeOf(p) ? kNoErr : kMemFullErr;  // a Ptr can't move
}
B32_THUNK(_MemError) { c.ret(uint32_t(lastMemError)); }
B32_THUNK(_LMGetMemErr) { c.ret(uint32_t(lastMemError)); }  // the same, as a low-memory global

// --- Pascal strings ---------------------------------------------------------------------

B32_THUNK(_c2pstrcpy) {
    GuestAddr dst = c.args.ptr();
    const std::string src = c.mem.cstr(c.args.ptr());  // a copy: the two may be the same memory (SuperCard's error alerts)
    size_t n = std::min<size_t>(src.size(), 255);
    c.mem.write<uint8_t>(dst, uint8_t(n));
    c.mem.copyIn(dst + 1, src.data(), n);
}
B32_THUNK(_p2cstrcpy) {
    GuestAddr dst = c.args.ptr(), src = c.args.ptr();
    uint32_t n = c.mem.read<uint8_t>(src);
    std::memmove(c.mem.ptr<char>(dst), c.mem.ptr<char>(src + 1), n);
    c.mem.write<uint8_t>(dst + n, 0);
}

// --- time -------------------------------------------------------------------------------

namespace {
uint64_t nanosFromTicks(uint64_t ticks) { return b32::nanosFromGuestTime(ticks); }
uint64_t ticksFromNanos(uint64_t nanos) { return b32::guestTimeFromNanos(nanos); }
// A Duration is milliseconds, or microseconds if negative.
uint64_t durationNanos(int32_t duration) {
    return duration >= 0 ? uint64_t(duration) * 1000000 : uint64_t(-int64_t(duration)) * 1000;
}
}  // namespace

// AbsoluteTime and Nanoseconds are 8-byte structs (UnsignedWide), which come back as structs do: in EAX:EDX on
// i386, through a hidden result pointer on PowerPC (Bink's timing called UpTime that way and waited for ever on a
// value never written). Each thunk declares the result before reading its arguments.
// AbsoluteTime AddDurationToAbsolute(Duration, AbsoluteTime)
B32_THUNK(_AddDurationToAbsolute) {
    StructResult out(c, 8);
    int32_t duration = c.args.i32();
    c.mem.write<uint64_t>(out, c.args.u64() + ticksFromNanos(durationNanos(duration)));
}
B32_THUNK(_DurationToAbsolute) {
    StructResult out(c, 8);
    c.mem.write<uint64_t>(out, ticksFromNanos(durationNanos(c.args.i32())));
}
B32_THUNK(_AbsoluteToNanoseconds) {
    StructResult out(c, 8);
    c.mem.write<uint64_t>(out, nanosFromTicks(c.args.u64()));
}
// void Microseconds(UnsignedWide *): microseconds since start-up. UnsignedWide is { hi, lo } on a big-endian
// Mac and { lo, hi } on Intel (MacTypes.h), so it is the guest's 64-bit integer either way.
B32_THUNK(_Microseconds) {
    GuestAddr out = c.args.ptr();
    uint64_t us = nanosFromTicks(b32::guestNow()) / 1000;
#if defined(B32_GUEST_BIG_ENDIAN)
    c.mem.write<uint32_t>(out, uint32_t(us >> 32));
    c.mem.write<uint32_t>(out + 4, uint32_t(us));
#else
    c.mem.write<uint32_t>(out, uint32_t(us));
    c.mem.write<uint32_t>(out + 4, uint32_t(us >> 32));
#endif
}
B32_THUNK(_NanosecondsToAbsolute) {
    StructResult out(c, 8);
    c.mem.write<uint64_t>(out, ticksFromNanos(c.args.u64()));
}
// AbsoluteTime AddAbsoluteToAbsolute(AbsoluteTime, AbsoluteTime), and Sub: both by value, as 64-bit counts.
B32_THUNK(_AddAbsoluteToAbsolute) {
    StructResult out(c, 8);
    uint64_t a = c.args.u64(), b = c.args.u64();
    c.mem.write<uint64_t>(out, a + b);
}
B32_THUNK(_SubAbsoluteFromAbsolute) {
    StructResult out(c, 8);
    uint64_t a = c.args.u64(), b = c.args.u64();
    c.mem.write<uint64_t>(out, a > b ? a - b : 0);
}
// Nanoseconds AbsoluteDeltaToNanoseconds(AbsoluteTime left, AbsoluteTime right): left less right, 0 when right is later.
B32_THUNK(_AbsoluteDeltaToNanoseconds) {
    StructResult out(c, 8);
    uint64_t left = c.args.u64(), right = c.args.u64();
    c.mem.write<uint64_t>(out, left > right ? nanosFromTicks(left - right) : 0);
}
// AbsoluteTime AddNanosecondsToAbsolute(Nanoseconds, AbsoluteTime), and SubNanosecondsFromAbsolute (Peggle Deluxe).
B32_THUNK(_AddNanosecondsToAbsolute) {
    StructResult out(c, 8);
    uint64_t nanos = c.args.u64(), absolute = c.args.u64();
    c.mem.write<uint64_t>(out, absolute + ticksFromNanos(nanos));
}
B32_THUNK(_SubNanosecondsFromAbsolute) {
    StructResult out(c, 8);
    uint64_t nanos = c.args.u64(), absolute = c.args.u64(), ticks = ticksFromNanos(nanos);
    c.mem.write<uint64_t>(out, absolute > ticks ? absolute - ticks : 0);
}
// UInt32 MPProcessors(void): the processors a Multiprocessing Services task could use.
// Boolean _MPIsFullyInitialized(void) (Multiprocessing.h): the Multiprocessing Services are ready (Penny Arcade
// Adventures' engine asks before each use; unanswered it asked thousands of times a second).
B32_THUNK(__MPIsFullyInitialized) { c.ret(1); }
// B32_PROCESSORS=n: the count given (a program that splits work across threads by it, run on one).
B32_THUNK(_MPProcessors) {
    if (const char *given = getenv("B32_PROCESSORS")) return c.ret(uint32_t(std::max(1, atoi(given))));
    unsigned n = std::thread::hardware_concurrency();
    c.ret(uint32_t(n ? std::min(n, 4u) : 1));
}
// The Text Services Manager's documents (inline input of composed text, Unity players make one): there is no
// input method to talk to, so each call succeeds and a document is only a nonzero handle.
// OSErr NewTSMDocument(short, InterfaceTypeList, TSMDocumentID *, long)
B32_THUNK(_NewTSMDocument) {
    c.args.i32();
    c.args.ptr();
    GuestAddr out = c.args.ptr();
    static uint32_t next = 0x7d000001;
    if (out) c.mem.write<uint32_t>(out, next++);
    c.ret(0);
}
// The document last activated is the active one, until it is deactivated or deleted. TSMDocumentID
// TSMGetActiveDocument(void): Flash Player's projector asks (Celestial Mechanica).
namespace {
uint32_t activeTSMDocument = 0;
std::map<uint32_t, std::map<uint32_t, std::vector<uint8_t>>> tsmProperties;  // by document, then tag
}
B32_THUNK(_ActivateTSMDocument) {
    activeTSMDocument = c.args.u32();
    c.ret(0);
}
B32_THUNK(_DeactivateTSMDocument) {
    if (c.args.u32() == activeTSMDocument) activeTSMDocument = 0;
    c.ret(0);
}
B32_THUNK(_DeleteTSMDocument) {
    uint32_t document = c.args.u32();
    if (document == activeTSMDocument) activeTSMDocument = 0;
    tsmProperties.erase(document);
    c.ret(0);
}
// OSStatus TSMSetDocumentProperty(TSMDocumentID, TSMDocumentPropertyTag, UInt32 size, void *data),
// TSMGetDocumentProperty(TSMDocumentID, TSMDocumentPropertyTag, UInt32 bufferSize, UInt32 *actualSize, void *buffer) and
// TSMRemoveDocumentProperty(TSMDocumentID, TSMDocumentPropertyTag) (TextServices.h): any data by tag (E.P.I.C.:
// Wishmaster Adventures). A missing one is tsmDocPropertyNotFoundErr, -2528, and a short buffer
// tsmDocPropertyBufferTooSmallErr, -2529 (MacErrors.h).
B32_THUNK(_TSMSetDocumentProperty) {
    uint32_t document = c.args.u32(), tag = c.args.u32(), size = c.args.u32();
    GuestAddr data = c.args.ptr();
    std::vector<uint8_t> &value = tsmProperties[document][tag];
    value.assign(data ? size : 0, 0);
    if (!value.empty()) std::memcpy(value.data(), c.mem.ptr<uint8_t>(data), size);
    c.ret(0);
}
B32_THUNK(_TSMGetDocumentProperty) {
    uint32_t document = c.args.u32(), tag = c.args.u32(), room = c.args.u32();
    GuestAddr actual = c.args.ptr(), buffer = c.args.ptr();
    auto properties = tsmProperties.find(document);
    if (properties == tsmProperties.end() || !properties->second.count(tag)) return c.ret(uint32_t(-2528));
    const std::vector<uint8_t> &value = properties->second[tag];
    if (actual) c.mem.write<uint32_t>(actual, uint32_t(value.size()));
    if (!buffer) return c.ret(0);
    if (room < value.size()) return c.ret(uint32_t(-2529));
    c.mem.copyIn(buffer, value.data(), value.size());
    c.ret(0);
}
B32_THUNK(_TSMRemoveDocumentProperty) {
    uint32_t document = c.args.u32(), tag = c.args.u32();
    auto properties = tsmProperties.find(document);
    c.ret(properties != tsmProperties.end() && properties->second.erase(tag) ? 0 : uint32_t(-2528));
}
B32_THUNK(_TSMGetActiveDocument) { c.ret(activeTSMDocument); }
B32_THUNK(_FixTSMDocument) { c.ret(0); }
// OSStatus TSMProcessRawKeyEvent(EventRef): HIToolbox exports it, and no public header of the 10.4u to 10.6 SDKs
// declares it. MDM Zinc's ZincEngine passes each key event's EventRef after handling the key itself, and ignores the
// result (Factory Parking stopped at its first key). With no input method, nothing takes the key, so the call answers
// eventNotHandledErr.
B32_THUNK(_TSMProcessRawKeyEvent) { c.ret(uint32_t(-9874)); }
B32_THUNK(_UseInputWindow) { c.ret(0); }
// UInt32 GetCaretTime(void): the insertion point's blink, in ticks (half a second).
B32_THUNK(_GetCaretTime) { c.ret(30); }
// void CopyCStringToPascal(const char *, Str255): at most 255 characters, length first.
B32_THUNK(_CopyCStringToPascal) {
    GuestAddr src = c.args.ptr(), dst = c.args.ptr();
    std::string s = src ? c.mem.cstr(src) : "";
    if (s.size() > 255) s.resize(255);
    c.mem.write<uint8_t>(dst, uint8_t(s.size()));
    for (size_t i = 0; i < s.size(); i++) c.mem.write<uint8_t>(dst + 1 + uint32_t(i), uint8_t(s[i]));
}
// CGEventRef CGEventCreate(CGEventSourceRef) and CGPoint CGEventGetLocation(CGEventRef): where the pointer is.
// CGPoint CGEventGetLocation(CGEventRef): the event's place on the screen, from the top left; during a scripted
// test run (B32_CLICKS) the scripted pointer's, which is where Unity 4 players read the pointer.
// OSStatus GetThemeMetric(ThemeMetric, SInt32 *): the host's (HIToolbox still has it). SimpleText takes its scroll
// OSStatus GetThemeDrawingState(ThemeDrawingState *), SetThemeDrawingState(ThemeDrawingState, Boolean dispose): the
// current port's pen, colours and text mode kept and put back. NormalizeThemeDrawingState(void): a black pen of one
// pixel on white, patCopy. SetThemeBackground(ThemeBrush, SInt16 depth, Boolean color): windows here are white, so the
// background is white for every brush, plain: a pattern left by BackPat or BackPixPat goes (REALbasic's erase of a
// window came out striped in Atomic Combat).
namespace {
void whiteBackground() {
    b32::appkit::editPortState(b32::appkit::currentQuickDrawPort(), [](b32::appkit::PortState &s) {
        s.back = {0xffff, 0xffff, 0xffff}, s.backPixPat = 0;
        std::fill(s.backPattern, s.backPattern + 8, 0);
    });
}
std::unordered_map<uint32_t, b32::appkit::PortState> themeStates;
uint32_t nextThemeState = 0x74680001;
}  // namespace
B32_THUNK(_GetThemeDrawingState) {
    GuestAddr out = c.args.ptr();
    uint32_t token = nextThemeState++;
    themeStates[token] = b32::appkit::portState(b32::appkit::currentQuickDrawPort());
    if (out) c.mem.write<uint32_t>(out, token);
    c.ret(0);
}
B32_THUNK(_SetThemeDrawingState) {
    uint32_t token = c.args.u32();
    bool dispose = c.args.u32() & 0xFF;
    auto it = themeStates.find(token);
    if (it == themeStates.end()) return c.ret(uint32_t(int32_t(-50)));
    b32::appkit::PortState kept = it->second;
    b32::appkit::editPortState(b32::appkit::currentQuickDrawPort(), [&](b32::appkit::PortState &s) {
        s.fore = kept.fore, s.back = kept.back, s.penWidth = kept.penWidth, s.penHeight = kept.penHeight,
        s.penMode = kept.penMode, s.textMode = kept.textMode;
        std::copy(kept.penPattern, kept.penPattern + 8, s.penPattern);
        std::copy(kept.backPattern, kept.backPattern + 8, s.backPattern);
    });
    if (dispose) themeStates.erase(it);
    c.ret(0);
}
B32_THUNK(_NormalizeThemeDrawingState) {
    b32::appkit::editPortState(b32::appkit::currentQuickDrawPort(), [](b32::appkit::PortState &s) {
        s.fore = {0, 0, 0}, s.back = {0xffff, 0xffff, 0xffff}, s.penWidth = s.penHeight = 1, s.penMode = 8;
        std::fill(s.penPattern, s.penPattern + 8, 0xFF);
        std::fill(s.backPattern, s.backPattern + 8, 0);
    });
    c.ret(0);
}
B32_THUNK(_SetThemeBackground) {
    const int brush = c.args.i32();
    c.args.u32();
    c.args.u32();
    whiteBackground();
    // Black, white and the highlight colours (-1 to -5), and a list's even and odd rows (56, 57): a solid colour each. REALbasic
    // erases a list's chosen row with -5 and writes its text in white (RealArchiver, whose chosen rows were empty).
    uint16_t red, green, blue;
    if (((brush >= -5 && brush < 0) || brush == 56 || brush == 57) && b32::appkit::themeBrushColour(brush, red, green, blue))
        b32::appkit::editPortState(b32::appkit::currentQuickDrawPort(), [&](b32::appkit::PortState &s) { s.back = {red, green, blue}; });
    c.ret(0);
}
// OSStatus SetThemePen(ThemeBrush, SInt16 depth, Boolean color): the pen draws in the brush's color, black when macOS has none
// for it (SpeakToMe's text field, and 69 more programs import it).
B32_THUNK(_SetThemePen) {
    uint16_t red = 0, green = 0, blue = 0;
    b32::appkit::themeBrushColour(c.args.i32(), red, green, blue);
    b32::appkit::editPortState(b32::appkit::currentQuickDrawPort(), [&](b32::appkit::PortState &s) {
        s.fore = {red, green, blue}, s.penPixPat = 0;
        std::fill(s.penPattern, s.penPattern + 8, 0xFF);
    });
    c.ret(0);
}
// OSStatus ApplyThemeBackground(ThemeBackgroundKind, const Rect *bounds, ThemeDrawState, SInt16 depth, Boolean
// isColorDev): SetThemeBackground's background, the bounds only placing its pattern (Appearance.h), so the same white.
// REALbasic calls it as it draws a window after a click (Motor Pants!'s OK), and its absence ended the run.
B32_THUNK(_ApplyThemeBackground) {
    whiteBackground();
    c.ret(0);
}
// bar's width from it; with nothing written its window's rectangles were the stack's leftovers, and it drew nothing.
B32_THUNK(_GetThemeMetric) {
    uint32_t metric = c.args.u32();
    GuestAddr out = c.args.ptr();
    SInt32 value = 0;
    OSStatus err = ::GetThemeMetric(ThemeMetric(metric), &value);
    if (out) c.mem.write<int32_t>(out, value);
    c.ret(uint32_t(err));
}

B32_THUNK(_CGEventGetLocation) {
    StructResult out(c, 8);
    auto event = (CGEventRef)c.rt.bridge().toHost(c.args.ptr());
    CGPoint at = event ? CGEventGetLocation(event) : CGPointZero;
    double x, y;
    bool down;
    if (b32::appkit::scriptedPointer(x, y, down)) at = CGPointMake(x, y);
    c.mem.write<float>(out, float(at.x));
    c.mem.write<float>(out + 4, float(at.y));
}
// CGEventFlags CGEventGetFlags(CGEventRef): 64 bits, in eax and edx.
B32_THUNK(_CGEventGetFlags) {
    auto event = (CGEventRef)c.rt.bridge().toHost(c.args.ptr());
    c.ret64(event ? uint64_t(CGEventGetFlags(event)) : 0);
}
// bool CGRectMakeWithDictionaryRepresentation(CFDictionaryRef, CGRect *): the rectangle as the guest's four floats.
B32_THUNK(_CGRectMakeWithDictionaryRepresentation) {
    auto dict = (CFDictionaryRef)c.rt.bridge().toHost(c.args.ptr());
    GuestAddr out = c.args.ptr();
    CGRect r = CGRectZero;
    bool ok = dict && CGRectMakeWithDictionaryRepresentation(dict, &r);
    if (ok && out) {
        float v[4] = {float(r.origin.x), float(r.origin.y), float(r.size.width), float(r.size.height)};
        for (int i = 0; i < 4; i++) c.mem.write<float>(out + 4 * i, v[i]);
    }
    c.ret(ok ? 1 : 0);
}
// bool CGPointMakeWithDictionaryRepresentation(CFDictionaryRef, CGPoint *) and CGSizeMakeWithDictionaryRepresentation, as the
// rect's above. CFDictionaryRef CGPointCreateDictionaryRepresentation(CGPoint), and the size's and rect's: the struct by value.
// The Incident places its objects with them.
B32_THUNK(_CGPointMakeWithDictionaryRepresentation) {
    auto dict = (CFDictionaryRef)c.rt.bridge().toHost(c.args.ptr());
    GuestAddr out = c.args.ptr();
    CGPoint p = CGPointZero;
    const bool ok = dict && CGPointMakeWithDictionaryRepresentation(dict, &p);
    if (ok && out) c.mem.write<float>(out, float(p.x)), c.mem.write<float>(out + 4, float(p.y));
    c.ret(ok ? 1 : 0);
}
B32_THUNK(_CGSizeMakeWithDictionaryRepresentation) {
    auto dict = (CFDictionaryRef)c.rt.bridge().toHost(c.args.ptr());
    GuestAddr out = c.args.ptr();
    CGSize size = CGSizeZero;
    const bool ok = dict && CGSizeMakeWithDictionaryRepresentation(dict, &size);
    if (ok && out) c.mem.write<float>(out, float(size.width)), c.mem.write<float>(out + 4, float(size.height));
    c.ret(ok ? 1 : 0);
}
B32_THUNK(_CGPointCreateDictionaryRepresentation) {
    const float x = c.args.structFloat(), y = c.args.structFloat();
    c.ret(c.rt.bridge().toGuest((id)CGPointCreateDictionaryRepresentation(CGPointMake(x, y))));
}
B32_THUNK(_CGSizeCreateDictionaryRepresentation) {
    const float w = c.args.structFloat(), h = c.args.structFloat();
    c.ret(c.rt.bridge().toGuest((id)CGSizeCreateDictionaryRepresentation(CGSizeMake(w, h))));
}
B32_THUNK(_CGRectCreateDictionaryRepresentation) {
    const float x = c.args.structFloat(), y = c.args.structFloat(), w = c.args.structFloat(), h = c.args.structFloat();
    c.ret(c.rt.bridge().toGuest((id)CGRectCreateDictionaryRepresentation(CGRectMake(x, y, w, h))));
}
// CGError CGGetDisplaysWithPoint(CGPoint, uint32_t max, CGDirectDisplayID *displays, uint32_t *count): the point
// by value, two floats in the argument words (on PowerPC too: a struct's members never travel in the float registers).
B32_THUNK(_CGGetDisplaysWithPoint) {
    float x = c.args.structFloat(), y = c.args.structFloat();
    uint32_t max = c.args.u32();
    GuestAddr out = c.args.ptr(), countOut = c.args.ptr();
    CGDirectDisplayID ids[16];
    uint32_t count = 0;
    CGError e = CGGetDisplaysWithPoint(CGPointMake(x, y), std::min(max ? max : 16u, 16u), ids, &count);
    if (out) for (uint32_t i = 0; i < count && i < max; i++) c.mem.write<uint32_t>(out + 4 * i, ids[i]);
    if (countOut) c.mem.write<uint32_t>(countOut, count);
    c.ret(uint32_t(e));
}
B32_THUNK(_CGEventCreate) {
    c.args.ptr();
    CGEventRef e = CGEventCreate(nullptr);
    c.ret(e ? c.rt.bridge().toGuest((id)e) : 0);  // +1: the guest releases it
}
// CGEventRef CGEventCreateMouseEvent(CGEventSourceRef, CGEventType, CGPoint, CGMouseButton) and void CGEventPost(
// CGEventTapLocation, CGEventRef). Posting to the whole system needs the Accessibility permission, so a posted move
// (kCGEventMouseMoved 5) moves the pointer as CGWarpMouseCursorPosition does, and anything else is dropped. Two
// hidden-object games place the pointer so (Sacra Terra, The Treasures of Mystery Island 2).
B32_THUNK(_CGEventCreateMouseEvent) {
    c.args.ptr();
    auto type = CGEventType(c.args.u32());
    float x = c.args.structFloat();
    float y = c.args.structFloat();
    CGEventRef e = CGEventCreateMouseEvent(nullptr, type, CGPointMake(x, y), CGMouseButton(c.args.u32()));
    c.ret(e ? c.rt.bridge().toGuest((id)e) : 0);
}
B32_THUNK(_CGEventPost) {
    c.args.u32();
    auto event = (CGEventRef)c.rt.bridge().toHost(c.args.ptr());
    if (!event) return;
    if (CGEventGetType(event) == kCGEventMouseMoved) {
        CGPoint point = b32::appkit::gameScreenPoint(CGEventGetLocation(event));
        if (!b32::appkit::scriptedPointerWarped(point.x, point.y)) CGWarpMouseCursorPosition(point);
        return;
    }
    log("CGEventPost: an event of type %u isn't posted to the system", unsigned(CGEventGetType(event)));
}
// CFMachPortRef CGEventTapCreate(tap, place, options, mask, callback, refcon): a tap that only listens, made here,
// since a real one needs the Input Monitoring permission. The pointer's moves and drags (kCGEventMouseMoved,
// kCGEventLeftMouseDragged, kCGEventRightMouseDragged) and the modifier keys' changes (kCGEventFlagsChanged) are read
// from the system's state 60 times a second, as CGEventCreate(NULL) gives them, and handed to the callback, for the
// kinds its mask asks for, on the thread whose run loop holds the tap's source (CFMachPortCreateRunLoopSource) while
// it is enabled (CGEventTapEnable). The callback's answer is not used: nothing is changed or held back.
// FGDesktopLoupe follows the pointer so, and quits without a tap. CGEventTapCreateForPSN gives none ("or NULL if the
// event tap could not be created", the 10.5 reference); SDL 2 (Reversion's) goes on without its tap.
namespace {
struct ListeningTap {
    GuestAddr callback = 0, refcon = 0, port = 0;
    uint64_t mask = 0;
    std::atomic<bool> enabled{true};
    CFRunLoopSourceRef source = nullptr;
    std::mutex lock;
    std::vector<CFRunLoopRef> loops;
    std::vector<CGEventRef> pending;
    CGPoint last = CGPointMake(NAN, NAN);
    CGEventFlags lastFlags = 0;
    dispatch_source_t poll = nullptr;
};
std::mutex tapsLock;
std::map<GuestAddr, ListeningTap *> listeningTaps;  // by the guest's port
ListeningTap *tapOf(GuestAddr port) {
    std::lock_guard guard(tapsLock);
    auto it = listeningTaps.find(port);
    return it == listeningTaps.end() ? nullptr : it->second;
}
void tapScheduled(void *info, CFRunLoopRef loop, CFStringRef) {
    auto *tap = static_cast<ListeningTap *>(info);
    std::lock_guard guard(tap->lock);
    tap->loops.push_back(loop);
}
void tapCancelled(void *info, CFRunLoopRef loop, CFStringRef) {
    auto *tap = static_cast<ListeningTap *>(info);
    std::lock_guard guard(tap->lock);
    std::erase(tap->loops, loop);
}
Runtime *tapRuntime = nullptr;
void tapPerform(void *info) {
    auto *tap = static_cast<ListeningTap *>(info);
    std::vector<CGEventRef> events;
    {
        std::lock_guard guard(tap->lock);
        events.swap(tap->pending);
    }
    for (CGEventRef event : events) {
        if (tap->enabled && tapRuntime) {
            GuestAddr guestEvent = tapRuntime->bridge().toGuest((__bridge id)event);
            Runtime::threadCpu().call(tap->callback, {0, uint32_t(CGEventGetType(event)), guestEvent, tap->refcon});
        }
        CFRelease(event);
    }
}
// What changed since the last look, as events of the kinds the mask asks for, queued and the source signalled.
void tapPoll(ListeningTap *tap) {
    if (!tap->enabled) return;
    CGEventRef now = CGEventCreate(nullptr);
    if (!now) return;
    CGPoint at = CGEventGetLocation(now);
    CGEventFlags flags = CGEventGetFlags(now) & ~CGEventFlags(0xFF);  // the device-dependent low bits left out
    CFRelease(now);
    // A test run's scripted pointer (B32_CLICKS) stands for the real one, as for CGEventGetLocation.
    double sx, sy;
    bool scriptedDown = false, scripted = b32::appkit::scriptedPointer(sx, sy, scriptedDown);
    if (scripted) at = CGPointMake(sx, sy);
    std::vector<CGEventRef> made;
    if (!CGPointEqualToPoint(at, tap->last) && !std::isnan(tap->last.x)) {
        NSUInteger buttons = scripted ? (scriptedDown ? 1 : 0) : NSEvent.pressedMouseButtons;
        CGEventType type = (buttons & 1) ? kCGEventLeftMouseDragged : (buttons & 2) ? kCGEventRightMouseDragged : kCGEventMouseMoved;
        if (tap->mask & CGEventMaskBit(type))
            if (CGEventRef e = CGEventCreateMouseEvent(nullptr, type, at, (buttons & 2) ? kCGMouseButtonRight : kCGMouseButtonLeft)) {
                CGEventSetFlags(e, flags);
                made.push_back(e);
            }
    }
    if (flags != tap->lastFlags && (tap->mask & CGEventMaskBit(kCGEventFlagsChanged)))
        if (CGEventRef e = CGEventCreate(nullptr)) {
            CGEventSetType(e, kCGEventFlagsChanged);
            CGEventSetFlags(e, flags);
            made.push_back(e);
        }
    tap->last = at, tap->lastFlags = flags;
    if (made.empty()) return;
    std::vector<CFRunLoopRef> loops;
    {
        std::lock_guard guard(tap->lock);
        tap->pending.insert(tap->pending.end(), made.begin(), made.end());
        loops = tap->loops;
    }
    CFRunLoopSourceSignal(tap->source);
    for (CFRunLoopRef loop : loops) CFRunLoopWakeUp(loop);
}
}  // namespace
B32_THUNK(_CGEventTapCreate) {
    c.args.u32();  // tap
    c.args.u32();  // place
    uint32_t options = c.args.u32();
    uint64_t mask = c.args.u32();
    mask |= uint64_t(c.args.u32()) << 32;
    GuestAddr callback = c.args.ptr(), refcon = c.args.ptr();
    if (!callback) return c.ret(0);
    tapRuntime = &c.rt;
    auto *tap = new ListeningTap;
    tap->callback = callback, tap->refcon = refcon, tap->mask = mask;
    CFMachPortRef port = CFMachPortCreate(kCFAllocatorDefault, [](CFMachPortRef, void *, CFIndex, void *) {}, nullptr, nullptr);
    if (!port) return c.ret(0);
    tap->port = c.rt.bridge().toGuest((__bridge id)port);  // the guest owns the +1
    CFRunLoopSourceContext context = {0, tap, nullptr, nullptr, nullptr, nullptr, nullptr, tapScheduled, tapCancelled, tapPerform};
    tap->source = CFRunLoopSourceCreate(kCFAllocatorDefault, 0, &context);
    tap->poll = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0));
    dispatch_source_set_timer(tap->poll, DISPATCH_TIME_NOW, NSEC_PER_SEC / 60, NSEC_PER_MSEC);
    dispatch_source_set_event_handler(tap->poll, ^{ tapPoll(tap); });
    dispatch_resume(tap->poll);
    {
        std::lock_guard guard(tapsLock);
        listeningTaps[tap->port] = tap;
    }
    log("CGEventTapCreate: a listening tap (options %u, mask 0x%llx), fed the pointer's moves and the modifier keys",
        options, (unsigned long long)mask);
    c.ret(tap->port);
}
B32_THUNK(_CGEventTapCreateForPSN) { c.ret(0); }
// CGError CGGetEventTapList(uint32_t max, CGEventTapInformation *list, uint32_t *count): no taps, the guest's own
// being Bridge32's and not the system's (Boxer's standalone game bundles ask at start-up: Nam).
B32_THUNK(_CGGetEventTapList) {
    c.args.u32();
    c.args.ptr();
    if (GuestAddr count = c.args.ptr()) c.mem.write<uint32_t>(count, 0);
    c.ret(0);  // kCGErrorSuccess
}
// void CGEventTapEnable(CFMachPortRef, bool)
B32_THUNK(_CGEventTapEnable) {
    GuestAddr port = c.args.ptr();
    bool on = c.args.u32() & 0xFF;
    if (ListeningTap *tap = tapOf(port)) tap->enabled = on;
}
// bool CGEventTapIsEnabled(CFMachPortRef)
B32_THUNK(_CGEventTapIsEnabled) {
    ListeningTap *tap = tapOf(c.args.ptr());
    c.ret(tap && tap->enabled ? 1 : 0);
}
// CFRunLoopSourceRef CFMachPortCreateRunLoopSource(CFAllocatorRef, CFMachPortRef, CFIndex order): a listening tap's
// own source (+1 for the guest); for any other port the host's.
B32_THUNK(_CFMachPortCreateRunLoopSource) {
    c.args.ptr();
    GuestAddr port = c.args.ptr();
    CFIndex order = c.args.i32();
    if (ListeningTap *tap = tapOf(port)) {
        CFRetain(tap->source);
        return c.ret(c.rt.bridge().toGuest((__bridge id)tap->source));
    }
    auto host = (CFMachPortRef)c.rt.bridge().toHost(port);
    CFRunLoopSourceRef source = host ? CFMachPortCreateRunLoopSource(kCFAllocatorDefault, host, order) : nullptr;
    c.ret(source ? c.rt.bridge().toGuest((__bridge id)source) : 0);
}
// TextEncoding CreateTextEncoding(base, variant, format): the base encoding, with the variant and format in
// their bits as the Text Encoding Converter packs them.
B32_THUNK(_CreateTextEncoding) {
    uint32_t base = c.args.u32() & 0xffff, variant = c.args.u32() & 0x3f, format = c.args.u32() & 0xf;
    c.ret(base | variant << 16 | format << 26);
}
// OSStatus MPDelayUntil(AbsoluteTime *)
B32_THUNK(_MPDelayUntil) {
    mach_wait_until(b32::hostTime(c.mem.read<uint64_t>(c.args.ptr())));
    c.ret(0);
}
// void GetTime(DateTimeRec *): year, month, day, hour, minute, second, day of week, as shorts.
B32_THUNK(_GetTime) {
    GuestAddr out = c.args.ptr();
    time_t now = time(nullptr);
    struct tm t;
    localtime_r(&now, &t);
    const int16_t fields[7] = {int16_t(t.tm_year + 1900), int16_t(t.tm_mon + 1), int16_t(t.tm_mday), int16_t(t.tm_hour),
                               int16_t(t.tm_min), int16_t(t.tm_sec), int16_t(t.tm_wday + 1)};
    c.mem.writeArray<int16_t>(out, fields, 7);
}

// Classic dates count seconds from the start of 1904, in local time.
namespace {
constexpr int64_t kSecondsFrom1904To1970 = 2082844800;
struct tm classicDate(int64_t seconds) {
    time_t unixTime = time_t(seconds - kSecondsFrom1904To1970);
    struct tm t;
    gmtime_r(&unixTime, &t);  // the count is local already
    return t;
}
}  // namespace
// void SecondsToDate(UInt32 seconds, DateTimeRec *): the seven shorts GetTime gives.
B32_THUNK(_SecondsToDate) {
    struct tm t = classicDate(c.args.u32());
    const int16_t fields[7] = {int16_t(t.tm_year + 1900), int16_t(t.tm_mon + 1), int16_t(t.tm_mday), int16_t(t.tm_hour),
                               int16_t(t.tm_min), int16_t(t.tm_sec), int16_t(t.tm_wday + 1)};
    c.mem.writeArray<int16_t>(c.args.ptr(), fields, 7);
}
// void DateToSeconds(const DateTimeRec *, unsigned long *seconds): year, month, day, hour, minute, second as
// shorts, back to seconds since 1904 (local, as the record is).
B32_THUNK(_DateToSeconds) {
    GuestAddr in = c.args.ptr(), out = c.args.ptr();
    struct tm t = {};
    t.tm_year = c.mem.read<int16_t>(in) - 1900;
    t.tm_mon = c.mem.read<int16_t>(in + 2) - 1;
    t.tm_mday = c.mem.read<int16_t>(in + 4);
    t.tm_hour = c.mem.read<int16_t>(in + 6);
    t.tm_min = c.mem.read<int16_t>(in + 8);
    t.tm_sec = c.mem.read<int16_t>(in + 10);
    if (out) c.mem.write<uint32_t>(out, uint32_t(int64_t(timegm(&t)) + kSecondsFrom1904To1970));
}
// void BlockMove(const void *src, void *dst, Size count): overlapping is allowed.
B32_THUNK(_BlockMove) {
    GuestAddr src = c.args.ptr(), dst = c.args.ptr();
    int32_t count = c.args.i32();
    if (count > 0) std::memmove(c.mem.ptr<void>(dst), c.mem.ptr<void>(src), size_t(count));
}
// double_t dec2num(const decimal *): SANE's decimal record { sgn 0 (1 negative), exp 2 (short), sig 4 (a Pascal
// string of digits; "N..." a NaN, "I" infinity) } as a number: sig times ten to the exp.
B32_THUNK(_dec2num) {
    GuestAddr d = c.args.ptr();
    bool negative = c.mem.read<uint8_t>(d) != 0;
    int16_t exponent = c.mem.read<int16_t>(d + 2);
    uint8_t length = std::min<uint8_t>(c.mem.read<uint8_t>(d + 4), 36);
    std::string digits(c.mem.ptr<char>(d + 5), length);
    double value;
    if (!digits.empty() && digits[0] == 'I') value = INFINITY;
    else if (!digits.empty() && digits[0] == 'N') value = NAN;
    else value = (digits.empty() ? 0 : std::strtod(digits.c_str(), nullptr)) * std::pow(10.0, exponent);
    c.retF64(negative ? -value : value);
}
// void dec2str(const decform *, const decimal *, char *out) (fp.h): the decimal record (as dec2num reads it) as text,
// with decform's style: 1 a count of digits after the point, 0 a count of significant digits in exponent form. The
// form of the text is printf's ("%.*f", "%.*e"), not checked against SANE's own.
B32_THUNK(_dec2str) {
    GuestAddr f = c.args.ptr(), d = c.args.ptr(), out = c.args.ptr();
    bool fixed = c.mem.read<uint8_t>(f) == 1;
    int count = std::clamp<int>(c.mem.read<int16_t>(f + 2), 0, 80);
    bool negative = c.mem.read<uint8_t>(d) != 0;
    int16_t exponent = c.mem.read<int16_t>(d + 2);
    uint8_t length = std::min<uint8_t>(c.mem.read<uint8_t>(d + 4), 36);
    std::string digits(c.mem.ptr<char>(d + 5), length);
    char text[128];
    if (!digits.empty() && digits[0] == 'I') std::snprintf(text, sizeof text, "%sINF", negative ? "-" : "");
    else if (!digits.empty() && digits[0] == 'N') std::snprintf(text, sizeof text, "NAN");
    else {
        double value = (digits.empty() ? 0 : std::strtod(digits.c_str(), nullptr)) * std::pow(10.0, exponent);
        if (negative) value = -value;
        if (fixed) std::snprintf(text, sizeof text, "%.*f", count, value);
        else std::snprintf(text, sizeof text, "%.*e", std::max(count - 1, 0), value);
    }
    if (out) c.mem.writeArray<char>(out, text, std::strlen(text) + 1);
}
// UniversalProcPtr GetToolTrapAddress(UInt16 trap), GetOSTrapAddress(UInt16), NGetTrapAddress(UInt16, TrapType):
// a program compares a trap's address with _Unimplemented's (0xA89F) to see whether the trap is there. Every trap is
// "there" here (its address made from its number), but _Unimplemented's own.
namespace {
uint32_t trapAddress(uint16_t trap) { return (trap & 0x3FF) == 0x09F ? 0xFFFE0000u : 0xFFFD0000u | trap; }
}  // namespace
B32_THUNK(_GetToolTrapAddress) { c.ret(trapAddress(uint16_t(c.args.u32()))); }
B32_THUNK(_GetOSTrapAddress) { c.ret(trapAddress(uint16_t(c.args.u32()))); }
B32_THUNK(_NGetTrapAddress) { c.ret(trapAddress(uint16_t(c.args.u32()))); }
B32_THUNK(_GetToolboxTrapAddress) { c.ret(trapAddress(uint16_t(c.args.u32()))); }
// void NSetTrapAddress(UniversalProcPtr, UInt16 trap, TrapType), SetToolTrapAddress, SetOSTrapAddress: there are no
// traps to patch here; the program's routine is never called by the system (Bubble Trouble looks the call up).
B32_THUNK(_NSetTrapAddress) {
    c.args.ptr();
    c.args.u32();
    c.args.u32();
}
// OSErr HoldMemory(void *, unsigned long), UnholdMemory(...): guest memory is never paged out, so there is nothing to
// hold.
B32_THUNK(_HoldMemory) {
    c.args.ptr();
    c.args.u32();
    c.ret(0);
}
B32_THUNK(_UnholdMemory) {
    c.args.ptr();
    c.args.u32();
    c.ret(0);
}
// void UppercaseText(Ptr, short length, ScriptCode), LowercaseText(Ptr, short length, ScriptCode): in place, each byte by
// itself in Mac Roman, a letter with no such partner there left as it is. Runtime Revolution makes its table of 256 bytes
// with one call. With the whole text converted at once, the Greek capital omega, which has no small one in Mac Roman, left
// every letter as it was, and no script with a capital in a keyword compiled (Killing Time).
namespace {
void changeCase(Call &c, bool upper) {
    static uint8_t tables[2][256];
    static std::once_flag once;
    std::call_once(once, [] {
        for (int k = 0; k < 2; k++)
            for (int byte = 0; byte < 256; byte++) {
                uint8_t from = uint8_t(byte);
                NSString *one = [[NSString alloc] initWithBytes:&from length:1 encoding:NSMacOSRomanStringEncoding];
                NSData *changed = [(k ? one.uppercaseString : one.lowercaseString) dataUsingEncoding:NSMacOSRomanStringEncoding];
                tables[k][byte] = changed.length == 1 ? *static_cast<const uint8_t *>(changed.bytes) : from;
                [one release];
            }
    });
    GuestAddr text = c.args.ptr();
    int16_t length = int16_t(c.args.u32());
    for (int16_t i = 0; i < length; i++)
        c.mem.write<uint8_t>(text + uint32_t(i), tables[upper][c.mem.read<uint8_t>(text + uint32_t(i))]);
}
}  // namespace
B32_THUNK(_UppercaseText) { changeCase(c, true); }
B32_THUNK(_LowercaseText) { changeCase(c, false); }
// void EmptyHandle(Handle): the handle's block gone, its master pointer NULL.
B32_THUNK(_EmptyHandle) {
    GuestAddr handle = c.args.ptr();
    if (handle) c.mem.write<uint32_t>(handle, 0);
}
// void SetApplLimit(void *), ObscureCursor(void): nothing to do here.
B32_THUNK(_SetApplLimit) { c.args.ptr(); }
B32_THUNK(_ObscureCursor) {}
// Ptr LMGetCurStackBase(void), long LMGetDefltStack(void): the calling thread's stack top and an 8 MB stack.
B32_THUNK(_LMGetCurStackBase) { c.ret((c.cpu.sp() + 0xFFFFF) & ~0xFFFFFu); }
B32_THUNK(_LMGetDefltStack) { c.ret(8u << 20); }
// short LMGetMBarHeight(void): Mac OS X's menu bar, 22 pixels.
B32_THUNK(_LMGetMBarHeight) { c.ret(22); }
// void GetFNum(ConstStr255Param name, short *number): the installed family's number; a name not installed is the
// application font (1).
namespace {
int16_t familyNumberOf(Call &c, GuestAddr name, int16_t missing = 1) {
    if (!name) return missing;
    NSString *text = [[[NSString alloc] initWithBytes:c.mem.ptr<char>(name + 1) length:c.mem.read<uint8_t>(name)
                                             encoding:NSMacOSRomanStringEncoding] autorelease];
    int16_t number = b32::appkit::quickDrawFamilyNumber(text.UTF8String ?: "");
    return number ? number : missing;
}
}  // namespace
B32_THUNK(_GetFNum) {
    GuestAddr name = c.args.ptr();
    if (GuestAddr out = c.args.ptr()) c.mem.write<int16_t>(out, familyNumberOf(c, name));
}
// FMFontFamily FMGetFontFamilyFromName(ConstStr255Param): as GetFNum, but kInvalidFontFamily (-1, ATSTypes.h) for a name not installed. wxWidgets 2.8 takes the application
// font on that number alone, and with 1 it went on to a font of none (Editra).
B32_THUNK(_FMGetFontFamilyFromName) { c.ret(uint32_t(int32_t(familyNumberOf(c, c.args.ptr(), -1)))); }
// short FontToScript(short family): Roman (0) for every font here.
B32_THUNK(_FontToScript) {
    c.args.u32();
    c.ret(0);
}
// UInt32 TSMGetDeadKeyState(void), OSStatus TSMSetDeadKeyState(UInt32): not in the headers; Key Caps keeps the state a
// dead key leaves (option-e and the like) across its own KeyTranslate calls with them. None here: KeyTranslate keeps
// its own (see below).
B32_THUNK(_TSMGetDeadKeyState) { c.ret(0); }
B32_THUNK(_TSMSetDeadKeyState) {
    c.args.u32();
    c.ret(0);
}
// OSErr GetDefaultInputMethod(Component *, ScriptLanguageRecord *): no input methods here (tsmInputMethodNotFoundErr).
B32_THUNK(_GetDefaultInputMethod) {
    GuestAddr component = c.args.ptr();
    if (component) c.mem.write<uint32_t>(component, 0);
    c.ret(uint32_t(int32_t(-2501)));
}
// OSStatus UpgradeScriptInfoToTextEncoding(ScriptCode, LangCode, RegionCode, ConstStr255Param fontName, TextEncoding *):
// a script's text encoding is its own number (Mac Roman 0); "don't care" (-128) is Mac Roman.
B32_THUNK(_UpgradeScriptInfoToTextEncoding) {
    int16_t script = int16_t(c.args.u32());
    c.args.u32();
    c.args.u32();
    c.args.ptr();
    GuestAddr out = c.args.ptr();
    if (out) c.mem.write<uint32_t>(out, script >= 0 ? uint32_t(script) : 0);
    c.ret(0);
}
// OSStatus CreateUnicodeToTextInfo(ConstUnicodeMappingPtr, UnicodeToTextInfo *), DisposeUnicodeToTextInfo(*): a
// converter is a copy of its mapping ({ unicodeEncoding, otherEncoding, mappingVersion }).
B32_THUNK(_CreateUnicodeToTextInfo) {
    GuestAddr mapping = c.args.ptr(), out = c.args.ptr();
    if (!mapping || !out) return c.ret(uint32_t(int32_t(-50)));
    GuestAddr info = c.heap.calloc(1, 12);
    for (uint32_t i = 0; i < 12; i += 4) c.mem.write<uint32_t>(info + i, c.mem.read<uint32_t>(mapping + i));
    c.mem.write<uint32_t>(out, info);
    c.ret(0);
}
B32_THUNK(_DisposeUnicodeToTextInfo) {
    GuestAddr in = c.args.ptr();
    if (in) c.mem.write<uint32_t>(in, 0);
    c.ret(0);
}
// OSStatus CreateTextToUnicodeInfo(ConstUnicodeMappingPtr, TextToUnicodeInfo *): the same copy of the mapping.
B32_THUNK(_CreateTextToUnicodeInfo) {
    GuestAddr mapping = c.args.ptr(), out = c.args.ptr();
    if (!mapping || !out) return c.ret(uint32_t(int32_t(-50)));
    GuestAddr info = c.heap.calloc(1, 12);
    for (uint32_t i = 0; i < 12; i += 4) c.mem.write<uint32_t>(info + i, c.mem.read<uint32_t>(mapping + i));
    c.mem.write<uint32_t>(out, info);
    c.ret(0);
}
B32_THUNK(_DisposeTextToUnicodeInfo) {
    GuestAddr in = c.args.ptr();
    if (in) c.mem.write<uint32_t>(in, 0);
    c.ret(0);
}
namespace {
// The host's own Unicode Converter does the converting: one host converter per guest one and direction, made
// from the mapping the guest converter holds.
UnicodeMapping guestMapping(Call &c, GuestAddr info) {
    UnicodeMapping mapping {};
    mapping.unicodeEncoding = c.mem.read<uint32_t>(info);
    mapping.otherEncoding = c.mem.read<uint32_t>(info + 4);
    mapping.mappingVersion = int32_t(c.mem.read<uint32_t>(info + 8));
    return mapping;
}
std::map<GuestAddr, TextToUnicodeInfo> hostToUnicode;
std::map<GuestAddr, UnicodeToTextInfo> hostFromUnicode;
// The guest's converter for CreateTextToUnicodeInfoByEncoding and CreateUnicodeToTextInfoByEncoding (10.4u
// UnicodeConverter.h; pOnd, A House In California, Killing Time stopped on them): the host's own ByEncoding call
// makes the host converter at once, which side of Unicode it picks being the host's to say; the guest's copy holds the
// encoding with Unicode's meta-value (kTextEncodingUnicodeDefault, TextCommon.h) and the latest mapping.
GuestAddr byEncodingInfo(Call &c, TextEncoding encoding) {
    GuestAddr info = c.heap.calloc(1, 12);
    c.mem.write<uint32_t>(info, kTextEncodingUnicodeDefault);
    c.mem.write<uint32_t>(info + 4, encoding);
    c.mem.write<uint32_t>(info + 8, uint32_t(kUnicodeUseLatestMapping));
    return info;
}
// The arguments after the source both calls share: flags, offsets in and out, output size, read and written counts.
struct ConvertArgs {
    uint32_t flags, offsetCount;
    GuestAddr offsets, outOffsetCount, outOffsets;
    uint32_t outputSize;
    GuestAddr read, written, output;
    std::vector<ByteOffset> inOffsets, outOffsetsHost;
};
ConvertArgs convertArgs(Call &c) {
    ConvertArgs a {};
    a.flags = c.args.u32();
    a.offsetCount = c.args.u32();
    a.offsets = c.args.ptr();
    a.outOffsetCount = c.args.ptr();
    a.outOffsets = c.args.ptr();
    a.outputSize = c.args.u32();
    a.read = c.args.ptr();
    a.written = c.args.ptr();
    a.output = c.args.ptr();
    if (a.offsets)
        for (uint32_t i = 0; i < a.offsetCount; i++) a.inOffsets.push_back(c.mem.read<uint32_t>(a.offsets + i * 4));
    a.outOffsetsHost.resize(a.offsetCount + 1);
    return a;
}
void finishConvert(Call &c, ConvertArgs &a, ByteCount read, ByteCount written, ItemCount outCount) {
    if (a.read) c.mem.write<uint32_t>(a.read, uint32_t(read));
    if (a.written) c.mem.write<uint32_t>(a.written, uint32_t(written));
    if (a.outOffsetCount) c.mem.write<uint32_t>(a.outOffsetCount, uint32_t(outCount));
    if (a.outOffsets)
        for (ItemCount i = 0; i < outCount && i < a.outOffsetsHost.size(); i++)
            c.mem.write<uint32_t>(a.outOffsets + uint32_t(i) * 4, uint32_t(a.outOffsetsHost[i]));
}
} // namespace
// OSStatus CreateTextToUnicodeInfoByEncoding(TextEncoding, TextToUnicodeInfo *)
B32_THUNK(_CreateTextToUnicodeInfoByEncoding) {
    TextEncoding encoding = c.args.u32();
    GuestAddr out = c.args.ptr();
    if (!out) return c.ret(uint32_t(int32_t(-50)));
    TextToUnicodeInfo host = nullptr;
    if (OSStatus err = CreateTextToUnicodeInfoByEncoding(encoding, &host)) return c.ret(uint32_t(err));
    GuestAddr info = byEncodingInfo(c, encoding);
    hostToUnicode[info] = host;
    c.mem.write<uint32_t>(out, info);
    c.ret(0);
}
// OSStatus CreateUnicodeToTextInfoByEncoding(TextEncoding, UnicodeToTextInfo *)
B32_THUNK(_CreateUnicodeToTextInfoByEncoding) {
    TextEncoding encoding = c.args.u32();
    GuestAddr out = c.args.ptr();
    if (!out) return c.ret(uint32_t(int32_t(-50)));
    UnicodeToTextInfo host = nullptr;
    if (OSStatus err = CreateUnicodeToTextInfoByEncoding(encoding, &host)) return c.ret(uint32_t(err));
    GuestAddr info = byEncodingInfo(c, encoding);
    hostFromUnicode[info] = host;
    c.mem.write<uint32_t>(out, info);
    c.ret(0);
}
// Whether a converter's Unicode is UTF-8 (kUnicodeUTF8Format in its mapping), counted and copied in bytes. Taken as 16-bit
// units, a text of an odd length lost its last byte (Runtime Revolution's paths: Killing Time's "cover.gif").
namespace {
bool unicodeInBytes(Call &c, GuestAddr info) {
    return GetTextEncodingFormat(guestMapping(c, info).unicodeEncoding) == kUnicodeUTF8Format;
}
}  // namespace
// OSStatus ConvertFromTextToUnicode(TextToUnicodeInfo, ByteCount, ConstLogicalAddress, OptionBits, ItemCount,
// const ByteOffset[], ItemCount *, ByteOffset[], ByteCount, ByteCount *, ByteCount *, UniChar[]).
B32_THUNK(_ConvertFromTextToUnicode) {
    GuestAddr info = c.args.ptr();
    uint32_t length = c.args.u32();
    GuestAddr source = c.args.ptr();
    ConvertArgs a = convertArgs(c);
    if (!info) return c.ret(uint32_t(int32_t(-50)));
    TextToUnicodeInfo &host = hostToUnicode[info];
    if (!host) {
        UnicodeMapping mapping = guestMapping(c, info);
        if (OSStatus err = CreateTextToUnicodeInfo(&mapping, &host)) return c.ret(uint32_t(err));
    }
    std::vector<uint8_t> in(length);
    for (uint32_t i = 0; i < length; i++) in[i] = c.mem.read<uint8_t>(source + i);
    std::vector<UniChar> out(a.outputSize / 2 + 1);
    ByteCount read = 0, written = 0;
    ItemCount outCount = 0;
    OSStatus err = ConvertFromTextToUnicode(host, length, in.data(), a.flags, a.offsetCount,
                                            a.inOffsets.empty() ? nullptr : a.inOffsets.data(), &outCount,
                                            a.outOffsetsHost.data(), a.outputSize, &read, &written, out.data());
    if (unicodeInBytes(c, info)) c.mem.copyIn(a.output, out.data(), written);
    else for (ByteCount i = 0; i < written / 2; i++) c.mem.write<uint16_t>(a.output + uint32_t(i) * 2, out[i]);
    finishConvert(c, a, read, written, outCount);
    c.ret(uint32_t(err));
}
// OSStatus ConvertFromPStringToUnicode(TextToUnicodeInfo, ConstStr255Param, ByteCount size, ByteCount *, UniChar[]).
B32_THUNK(_ConvertFromPStringToUnicode) {
    GuestAddr info = c.args.ptr(), source = c.args.ptr();
    uint32_t size = c.args.u32();
    GuestAddr length = c.args.ptr(), out = c.args.ptr();
    if (!source) return c.ret(uint32_t(int32_t(-50)));
    std::vector<uint32_t> args = {info, c.mem.read<uint8_t>(source), source + 1, 0, 0, 0, 0, 0, size, 0, length, out};
    c.ret(uint32_t(c.cpu.call(c.rt.thunks().stubFor("_ConvertFromTextToUnicode"), args)));
}
// OSStatus ConvertFromUnicodeToText(UnicodeToTextInfo, ByteCount, const UniChar[], OptionBits, ItemCount,
// const ByteOffset[], ItemCount *, ByteOffset[], ByteCount, ByteCount *, ByteCount *, LogicalAddress).
B32_THUNK(_ConvertFromUnicodeToText) {
    GuestAddr info = c.args.ptr();
    uint32_t length = c.args.u32();
    GuestAddr source = c.args.ptr();
    ConvertArgs a = convertArgs(c);
    if (!info) return c.ret(uint32_t(int32_t(-50)));
    UnicodeToTextInfo &host = hostFromUnicode[info];
    if (!host) {
        UnicodeMapping mapping = guestMapping(c, info);
        if (OSStatus err = CreateUnicodeToTextInfo(&mapping, &host)) return c.ret(uint32_t(err));
    }
    std::vector<UniChar> in(length / 2 + 1);
    if (unicodeInBytes(c, info)) for (uint32_t i = 0; i < length; i++) reinterpret_cast<uint8_t *>(in.data())[i] = c.mem.read<uint8_t>(source + i);
    else for (uint32_t i = 0; i < length / 2; i++) in[i] = c.mem.read<uint16_t>(source + i * 2);
    std::vector<uint8_t> out(a.outputSize + 1);
    ByteCount read = 0, written = 0;
    ItemCount outCount = 0;
    OSStatus err = ConvertFromUnicodeToText(host, length, in.data(), a.flags, a.offsetCount,
                                            a.inOffsets.empty() ? nullptr : a.inOffsets.data(), &outCount,
                                            a.outOffsetsHost.data(), a.outputSize, &read, &written, out.data());
    for (ByteCount i = 0; i < written; i++) c.mem.write<uint8_t>(a.output + uint32_t(i), out[i]);
    finishConvert(c, a, read, written, outCount);
    c.ret(uint32_t(err));
}
// OSStatus ConvertFromUnicodeToPString(UnicodeToTextInfo, ByteCount, const UniChar[], Str255): the bytes after their count
B32_THUNK(_ConvertFromUnicodeToPString) {
    GuestAddr info = c.args.ptr();
    const uint32_t length = c.args.u32();
    GuestAddr source = c.args.ptr(), out = c.args.ptr();
    if (!out) return c.ret(uint32_t(int32_t(-50)));
    const GuestAddr written = c.heap.calloc(1, 4);
    std::vector<uint32_t> args = {info, length, source, 0, 0, 0, 0, 0, 255, 0, written, out + 1};
    const uint32_t status = uint32_t(c.cpu.call(c.rt.thunks().stubFor("_ConvertFromUnicodeToText"), args));
    c.mem.write<uint8_t>(out, uint8_t(std::min<uint32_t>(255, c.mem.read<uint32_t>(written))));
    c.heap.free(written);
    c.ret(status);
}
// Fixed Frac2Fix(Fract): 2 bits and 30 to 16 and 16
B32_THUNK(_Frac2Fix) { c.ret(uint32_t((int64_t(c.args.i32()) + (1 << 13)) >> 14)); }
// void SetOutlinePreferred(Boolean): outline fonts are all there is.
B32_THUNK(_SetOutlinePreferred) { c.args.u32(); }
// OSErr AEInstallSpecialHandler(AEKeyword, AEEventHandlerUPP, Boolean): accepted; no special handler is ever called.
// OSErr AEInstallCoercionHandler(DescType from, DescType to, AECoercionHandlerUPP, refcon, Boolean fromTypeIsDesc, Boolean
// isSysHandler): accepted; no Apple event here has its data coerced by the program. UInt32 QDSwapTextFlags(UInt32): the
// anti-aliasing flags, kept only to hand back.
B32_THUNK(_AEInstallCoercionHandler) { c.ret(0); }
B32_THUNK(_QDSwapTextFlags) {
    static std::atomic<uint32_t> flags{0};
    c.ret(flags.exchange(c.args.u32()));
}
B32_THUNK(_AEInstallSpecialHandler) {
    c.args.u32();
    c.args.ptr();
    c.args.u32();
    c.ret(0);
}
// void LMGetHiliteRGB(RGBColor *): the text highlight colour, a light blue.
B32_THUNK(_LMGetHiliteRGB) {
    GuestAddr out = c.args.ptr();
    if (!out) return;
    c.mem.write<uint16_t>(out, 0xB5B5);
    c.mem.write<uint16_t>(out + 2, 0xD5D5);
    c.mem.write<uint16_t>(out + 4, 0xFFFF);
}
// OSStatus GetThemeScrollBarThumbStyle(ThemeScrollBarThumbStyle *): proportional (1), as Aqua's are.
B32_THUNK(_GetThemeScrollBarThumbStyle) {
    GuestAddr out = c.args.ptr();
    if (out) c.mem.write<uint16_t>(out, 1);
    c.ret(0);
}
// OSStatus GetThemeAccentColors(CTabHandle *): only the platinum theme has them (Appearance.h), so
// themeHasNoAccentsErr (-30564), the handle 0.
B32_THUNK(_GetThemeAccentColors) {
    GuestAddr out = c.args.ptr();
    if (out) c.mem.write<uint32_t>(out, 0);
    c.ret(uint32_t(int32_t(-30564)));
}
B32_THUNK(_NewNMUPP) { c.ret(c.args.ptr()); }
// UniversalProcPtr NewRoutineDescriptor(ProcPtr, ProcInfoType, ISAType): on PowerPC a routine descriptor is only
// the procedure (the 68k emulator's mixed mode isn't here). void DisposeRoutineDescriptor(UniversalProcPtr).
B32_THUNK(_NewRoutineDescriptor) { c.ret(c.args.ptr()); }
B32_THUNK(_DisposeRoutineDescriptor) { c.args.ptr(); }
// StringPtr c2pstr(char *), char *p2cstr(StringPtr): converted in place.
B32_THUNK(_c2pstr) {
    GuestAddr s = c.args.ptr();
    size_t length = std::min<size_t>(std::strlen(c.mem.ptr<char>(s)), 255);
    std::memmove(c.mem.ptr<uint8_t>(s + 1), c.mem.ptr<uint8_t>(s), length);
    c.mem.write<uint8_t>(s, uint8_t(length));
    c.ret(s);
}
B32_THUNK(_p2cstr) {
    GuestAddr s = c.args.ptr();
    uint8_t length = c.mem.read<uint8_t>(s);
    std::memmove(c.mem.ptr<uint8_t>(s), c.mem.ptr<uint8_t>(s + 1), length);
    c.mem.write<uint8_t>(s + length, 0);
    c.ret(s);
}
// void CopyPascalStringToC(ConstStr255Param, char *): the bytes, then a NUL (the two may be the same buffer).
B32_THUNK(_CopyPascalStringToC) {
    GuestAddr from = c.args.ptr(), to = c.args.ptr();
    uint8_t length = c.mem.read<uint8_t>(from);
    std::memmove(c.mem.ptr<uint8_t>(to), c.mem.ptr<uint8_t>(from + 1), length);
    c.mem.write<uint8_t>(to + length, 0);
}
// The Scrap Manager (Scrap.h): one scrap, ScrapRef 1. What the program puts is kept in this process and not given to
// the Mac's clipboard (a test run never changes the clipboard); a text flavour the program has not put ('TEXT' in Mac
// Roman, 'utxt' in UTF-16) is read from the Mac's clipboard. A missing flavour is noTypeErr (-102, MacErrors.h).
namespace {
std::mutex scrapLock;
std::map<uint32_t, std::vector<uint8_t>> scrapFlavors;
bool scrapFlavor(uint32_t type, std::vector<uint8_t> &out) {
    {
        std::lock_guard guard(scrapLock);
        if (auto it = scrapFlavors.find(type); it != scrapFlavors.end()) return out = it->second, true;
    }
    if (type != 'TEXT' && type != 'utxt') return false;
    // Read on the calling thread: the guest's main thread is the host's, so waiting for the main queue from another
    // guest thread could wait for ever.
    NSString *text = [[NSPasteboard.generalPasteboard stringForType:NSPasteboardTypeString] copy];
    if (!text) return false;
    NSData *bytes = [text dataUsingEncoding:type == 'TEXT' ? NSMacOSRomanStringEncoding : NSUTF16LittleEndianStringEncoding
                       allowLossyConversion:YES];
    [text release];
    out.assign(static_cast<const uint8_t *>(bytes.bytes), static_cast<const uint8_t *>(bytes.bytes) + bytes.length);
    return true;
}
}  // namespace
B32_THUNK(_GetCurrentScrap) {
    if (GuestAddr out = c.args.ptr()) c.mem.write<uint32_t>(out, 1);
    c.ret(0);
}
B32_THUNK(_ClearCurrentScrap) {
    std::lock_guard guard(scrapLock);
    scrapFlavors.clear();
    c.ret(0);
}
// OSStatus ClearScrap(ScrapRef *)
B32_THUNK(_ClearScrap) { thunk__ClearCurrentScrap(c); }
// OSStatus GetScrapFlavorFlags(ScrapRef, ScrapFlavorType, ScrapFlavorFlags *), GetScrapFlavorSize(ScrapRef,
// ScrapFlavorType, Size *), GetScrapFlavorData(ScrapRef, ScrapFlavorType, Size *byteCount, void *): the data cut to
// the count given, the count written back.
B32_THUNK(_GetScrapFlavorFlags) {
    c.args.u32();
    uint32_t type = c.args.u32();
    GuestAddr out = c.args.ptr();
    std::vector<uint8_t> data;
    if (!scrapFlavor(type, data)) return c.ret(uint32_t(-102));
    if (out) c.mem.write<uint32_t>(out, 0);
    c.ret(0);
}
B32_THUNK(_GetScrapFlavorSize) {
    c.args.u32();
    uint32_t type = c.args.u32();
    GuestAddr out = c.args.ptr();
    std::vector<uint8_t> data;
    if (!scrapFlavor(type, data)) return c.ret(uint32_t(-102));
    if (out) c.mem.write<int32_t>(out, int32_t(data.size()));
    c.ret(0);
}
B32_THUNK(_GetScrapFlavorData) {
    c.args.u32();
    uint32_t type = c.args.u32();
    GuestAddr count = c.args.ptr(), dst = c.args.ptr();
    std::vector<uint8_t> data;
    if (!scrapFlavor(type, data)) return c.ret(uint32_t(-102));
    size_t n = count ? std::min<size_t>(data.size(), size_t(std::max(c.mem.read<int32_t>(count), 0))) : 0;
    if (dst && n) c.mem.copyIn(dst, data.data(), n);
    if (count) c.mem.write<int32_t>(count, int32_t(n));
    c.ret(0);
}
// OSStatus PutScrapFlavor(ScrapRef, ScrapFlavorType, ScrapFlavorFlags, Size, const void *)
B32_THUNK(_PutScrapFlavor) {
    c.args.u32();
    uint32_t type = c.args.u32();
    c.args.u32();
    int32_t size = c.args.i32();
    GuestAddr src = c.args.ptr();
    std::vector<uint8_t> data;
    if (src && size > 0) data.assign(c.mem.ptr<uint8_t>(src), c.mem.ptr<uint8_t>(src) + size);
    std::lock_guard guard(scrapLock);
    scrapFlavors[type] = std::move(data);
    c.ret(0);
}
// OSStatus GetScrapFlavorCount(ScrapRef, UInt32 *), GetScrapFlavorInfoList(ScrapRef, UInt32 *count, ScrapFlavorInfo[])
// (type and flags, 8 bytes each): the flavours put here.
B32_THUNK(_GetScrapFlavorCount) {
    c.args.u32();
    std::lock_guard guard(scrapLock);
    if (GuestAddr out = c.args.ptr()) c.mem.write<uint32_t>(out, uint32_t(scrapFlavors.size()));
    c.ret(0);
}
B32_THUNK(_GetScrapFlavorInfoList) {
    c.args.u32();
    GuestAddr count = c.args.ptr(), info = c.args.ptr();
    std::lock_guard guard(scrapLock);
    uint32_t room = count ? c.mem.read<uint32_t>(count) : 0, n = 0;
    for (auto &[type, data] : scrapFlavors) {
        if (n >= room || !info) break;
        c.mem.write<uint32_t>(info + n * 8, type);
        c.mem.write<uint32_t>(info + n * 8 + 4, 0);
        n++;
    }
    if (count) c.mem.write<uint32_t>(count, n);
    c.ret(0);
}
// void UnloadScrap(void), MoreMasterPointers(UInt32): nothing to do here.
B32_THUNK(_UnloadScrap) { c.ret(0); }
B32_THUNK(_LoadScrap) { c.ret(0); }
B32_THUNK(_MoreMasterPointers) { c.args.u32(); }
// The Dialog Manager's UPPs: the procedure itself.
B32_THUNK(_NewModalFilterUPP) { c.ret(c.args.ptr()); }
// Boolean InvokeModalFilterUPP(DialogRef, EventRecord *, DialogItemIndex *, ModalFilterUPP): the filter itself, called.
B32_THUNK(_InvokeModalFilterUPP) {
    GuestAddr dialog = c.args.ptr(), event = c.args.ptr(), itemHit = c.args.ptr(), filter = c.args.ptr();
    c.ret(filter ? uint32_t(c.cpu.call(filter, {dialog, event, itemHit}) & 0xFF) : 0);
}
// Boolean StdFilterProc(DialogRef, EventRecord *, DialogItemIndex *): the Dialog Manager's own handling (Return and
// Escape for the default and cancel buttons) is done by the dialog's host window here, so the standard filter has
// nothing left to do: false, the event not handled (StarCraft (Carbon)'s Startup Options filter calls it).
B32_THUNK(_StdFilterProc) {
    c.args.ptr();
    c.args.ptr();
    c.args.ptr();
    c.ret(0);
}
B32_THUNK(_NewUserItemUPP) { c.ret(c.args.ptr()); }
B32_THUNK(_DisposeModalFilterUPP) { c.args.ptr(); }
B32_THUNK(_DisposeUserItemUPP) { c.args.ptr(); }
// void BlockMoveData(const void *src, void *dst, Size count): BlockMove for data (no cache flush, which costs
// nothing here).
B32_THUNK(_BlockMoveData) {
    GuestAddr src = c.args.ptr(), dst = c.args.ptr();
    int32_t count = c.args.i32();
    if (count > 0) std::memmove(c.mem.ptr<void>(dst), c.mem.ptr<void>(src), size_t(count));
}
// void MakeDataExecutable(void *address, unsigned long count): code written into memory, to be run: the JIT drops what
// it compiled from there before (Bubble Trouble compiles its sprite drawing routines).
B32_THUNK(_MakeDataExecutable) {
    GuestAddr address = c.args.ptr();
    uint32_t count = c.args.u32();
    c.cpu.codeChanged(address, count);
}
// void SetStdCProcs(CQDProcs *): the twenty drawing procedures (QuickDraw.h), all 0 here: a port's procedures
// aren't called by Bridge32's QuickDraw, which draws itself, so the standard ones are no procedure.
B32_THUNK(_SetStdCProcs) {
    if (GuestAddr procs = c.args.ptr())
        for (uint32_t i = 0; i < 20; i++) c.mem.write<uint32_t>(procs + i * 4, 0);
}
B32_THUNK(_NewQDRectUPP) { c.ret(c.args.ptr()); }
B32_THUNK(_NewQDRgnUPP) { c.ret(c.args.ptr()); }
// OSStatus ICStop(ICInstance), ICCountMapEntries(ICInstance, Handle, long *), ICGetIndMapEntry(ICInstance, Handle,
// long index, long *pos, ICMapEntry *), ICFindPrefHandle(ICInstance, ConstStr255Param key, ICAttr *, Handle) and
// ICMapEntriesFilename(ICInstance, Handle, ConstStr255Param, ICMapEntry *): no settings, so no entries, and
// icPrefNotFoundErr (-666, InternetConfig.h), except the file mappings ("Mapping"), which are there and empty. wxWidgets
// 2.8 counts the mappings once Internet Config has started and the preference is found, and later walks them up to
// that count whatever happened; the count was never set and the walk went on for good (Gridlock).
B32_THUNK(_ICStop) { c.ret(0); }
B32_THUNK(_ICCountMapEntries) {
    c.args.ptr();
    c.args.ptr();
    if (GuestAddr out = c.args.ptr()) c.mem.write<int32_t>(out, 0);
    c.ret(0);
}
B32_THUNK(_ICGetIndMapEntry) { c.ret(uint32_t(-666)); }
B32_THUNK(_ICFindPrefHandle) {
    c.args.ptr();
    GuestAddr key = c.args.ptr(), attr = c.args.ptr(), handle = c.args.ptr();
    std::string name = key ? std::string(c.mem.ptr<char>(key + 1), c.mem.read<uint8_t>(key)) : "";
    if (name != "Mapping" || !handle) return c.ret(uint32_t(-666));
    if (attr) c.mem.write<uint32_t>(attr, 0);
    c.ret(0);
}
B32_THUNK(_ICMapEntriesFilename) { c.ret(uint32_t(-666)); }
// OSStatus ICGetPref(ICInstance, ConstStr255Param key, ICAttr *, void *buf, long *size), ICGetPrefHandle(ICInstance,
// key, ICAttr *, Handle *), ICMapFilename(ICInstance, ConstStr255Param name, ICMapEntry *) and ICEditPreferences(
// ICInstance, key): nothing set, icPrefNotFoundErr. ICBegin(ICInstance, ICPerm) and ICEnd(ICInstance): nothing to do.
B32_THUNK(_ICGetPref) { c.ret(uint32_t(-666)); }
B32_THUNK(_ICGetPrefHandle) {
    c.args.ptr(), c.args.ptr(), c.args.ptr();
    if (GuestAddr out = c.args.ptr()) c.mem.write<uint32_t>(out, 0);
    c.ret(uint32_t(-666));
}
B32_THUNK(_ICMapFilename) { c.ret(uint32_t(-666)); }
B32_THUNK(_ICEditPreferences) { c.ret(uint32_t(-666)); }
B32_THUNK(_ICBegin) { c.ret(0); }
B32_THUNK(_ICEnd) { c.ret(0); }
// OSStatus ICLaunchURL(ICInstance, ConstStr255Param hint, const void *data, long length, long *selStart, long *selEnd):
// the URL in data from *selStart to *selEnd (the whole when they are not given), without the "<URL:...>" wrapping
// Internet Config allowed, opened as LSOpenCFURLRef opens one. A sandboxed test run (B32_SANDBOX) only logs it, so
// that a scripted click on a game's web button opens nothing.
B32_THUNK(_ICLaunchURL) {
    c.args.ptr(), c.args.ptr();
    GuestAddr data = c.args.ptr();
    int32_t length = c.args.i32();
    GuestAddr startAt = c.args.ptr(), endAt = c.args.ptr();
    int32_t start = startAt ? c.mem.read<int32_t>(startAt) : 0, end = endAt ? c.mem.read<int32_t>(endAt) : length;
    start = std::clamp(start, 0, std::max(length, 0)), end = std::clamp(end, start, std::max(length, 0));
    std::string text = data && end > start ? std::string(c.mem.ptr<char>(data + uint32_t(start)), size_t(end - start)) : "";
    if (text.size() > 2 && text.front() == '<' && text.back() == '>') text = text.substr(1, text.size() - 2);
    if (text.compare(0, 4, "URL:") == 0) text = text.substr(4);
    NSURL *url = text.empty() ? nil : [NSURL URLWithString:[NSString stringWithUTF8String:text.c_str()]];
    if (!url) return c.ret(uint32_t(-50));
    if (getenv("B32_SANDBOX")) {
        log("ICLaunchURL(%s): not opened in a test run", text.c_str());
        return c.ret(0);
    }
    c.ret(uint32_t(LSOpenCFURLRef((__bridge CFURLRef)url, nullptr)));
}
// OSStatus ICStart(ICInstance *, OSType creator): an instance with no settings in it, as a Mac with Internet Config
// always gave one; each preference asked for is then not found (Bubble Trouble asks for its helper applications).
B32_THUNK(_ICStart) {
    if (GuestAddr out = c.args.ptr()) c.mem.write<uint32_t>(out, c.heap.calloc(1, 16));
    c.ret(0);
}
// void BlockZero(void *dst, Size count): StarCraft (Carbon) clears its buffers with it.
B32_THUNK(_BlockZero) {
    GuestAddr dst = c.args.ptr();
    int32_t count = c.args.i32();
    if (count > 0) std::memset(c.mem.ptr<void>(dst), 0, size_t(count));
}
// Boolean BitTst(const void *bytes, long bit), void BitSet(...), void BitClr(...): the Toolbox numbers bits from the
// high bit of the first byte (bit 0) down (CrossCards).
B32_THUNK(_BitTst) {
    GuestAddr bytes = c.args.ptr();
    int32_t bit = c.args.i32();
    c.ret((c.mem.read<uint8_t>(bytes + uint32_t(bit >> 3)) >> (7 - (bit & 7))) & 1);
}
B32_THUNK(_BitSet) {
    GuestAddr bytes = c.args.ptr();
    int32_t bit = c.args.i32();
    GuestAddr at = bytes + uint32_t(bit >> 3);
    c.mem.write<uint8_t>(at, uint8_t(c.mem.read<uint8_t>(at) | (0x80 >> (bit & 7))));
}
B32_THUNK(_BitClr) {
    GuestAddr bytes = c.args.ptr();
    int32_t bit = c.args.i32();
    GuestAddr at = bytes + uint32_t(bit >> 3);
    c.mem.write<uint8_t>(at, uint8_t(c.mem.read<uint8_t>(at) & ~(0x80 >> (bit & 7))));
}
// void LongSecondsToDate(const LongDateTime *seconds (64 bits), LongDateRec *): era, year, month, day, hour,
// minute, second, day of week, day of year, week of year, pm, and three reserved, as shorts.
B32_THUNK(_LongSecondsToDate) {
    struct tm t = classicDate(c.mem.read<int64_t>(c.args.ptr()));
    const int16_t fields[14] = {0, int16_t(t.tm_year + 1900), int16_t(t.tm_mon + 1), int16_t(t.tm_mday), int16_t(t.tm_hour),
                                int16_t(t.tm_min), int16_t(t.tm_sec), int16_t(t.tm_wday + 1), int16_t(t.tm_yday + 1),
                                int16_t(t.tm_yday / 7 + 1), int16_t(t.tm_hour >= 12), 0, 0, 0};
    c.mem.writeArray<int16_t>(c.args.ptr(), fields, 14);
}
// void LongDateToSeconds(const LongDateRec *, LongDateTime *): the record LongSecondsToDate writes (era, year, month,
// day, hour, minute, second as shorts), back to 64-bit seconds since 1904, local as the record is.
B32_THUNK(_LongDateToSeconds) {
    GuestAddr in = c.args.ptr(), out = c.args.ptr();
    struct tm t = {};
    t.tm_year = c.mem.read<int16_t>(in + 2) - 1900;
    t.tm_mon = c.mem.read<int16_t>(in + 4) - 1;
    t.tm_mday = c.mem.read<int16_t>(in + 6);
    t.tm_hour = c.mem.read<int16_t>(in + 8);
    t.tm_min = c.mem.read<int16_t>(in + 10);
    t.tm_sec = c.mem.read<int16_t>(in + 12);
    if (out) c.mem.write<int64_t>(out, int64_t(timegm(&t)) + kSecondsFrom1904To1970);
}
// NumVersion SndSoundManagerVersion(void): 3.6 final, the highest Sound Manager version the 10.4u Sound.h names ("in
// SoundLib 3.6 and later"). A NumVersion is four bytes, returned in eax; read as one 32-bit value it is major,
// minor-and-bug, stage, unreleased revision from the top (MacTypes.h). Argonaut - 2149 stopped on it.
B32_THUNK(_SndSoundManagerVersion) { c.ret(0x03608000); }
// UInt32 NavLibraryVersion(void): 2.0 final in the same form, the highest NavigationLib version Navigation.h names
// (Picture Puzzle stopped on it).
B32_THUNK(_NavLibraryVersion) { c.ret(0x02008000); }
// CFStringRef CSCopyUserName(Boolean useShortName) (10.4u OSUtils.h): the account's short or full name, retained.
B32_THUNK(_CSCopyUserName) {
    bool shortName = c.args.u32() & 0xff;
    c.ret(c.rt.bridge().toGuest([(shortName ? NSUserName() : NSFullUserName()) copy]));
}
// void DateString(long seconds, DateForm, Str255, Handle intl) and LongDateString(const LongDateTime *, DateForm,
// Str255, Handle intl): the date in the Mac's own format for shortDate (0), longDate (1) and abbrevDate (2)
// (DateTimeUtils.h), as NSDateFormatter's short, full and medium styles, Mac Roman; the international resource
// is not read (Blixx).
namespace {
void writeDateString(Call &c, int64_t seconds, uint32_t form, GuestAddr out) {
    if (!out) return;
    NSDateFormatter *f = [[[NSDateFormatter alloc] init] autorelease];
    f.timeZone = [NSTimeZone timeZoneForSecondsFromGMT:0];  // the count is local already
    f.timeStyle = NSDateFormatterNoStyle;
    f.dateStyle = form == 1 ? NSDateFormatterFullStyle : form == 2 ? NSDateFormatterMediumStyle : NSDateFormatterShortStyle;
    NSString *text = [f stringFromDate:[NSDate dateWithTimeIntervalSince1970:double(seconds - kSecondsFrom1904To1970)]];
    NSData *bytes = [text dataUsingEncoding:NSMacOSRomanStringEncoding allowLossyConversion:YES];
    uint8_t length = uint8_t(std::min<NSUInteger>(bytes.length, 255));
    c.mem.write<uint8_t>(out, length);
    c.mem.copyIn(out + 1, bytes.bytes, length);
}
}  // namespace
B32_THUNK(_DateString) {
    uint32_t seconds = c.args.u32(), form = c.args.u32() & 0xff;
    GuestAddr out = c.args.ptr();
    c.args.ptr();
    writeDateString(c, seconds, form, out);
}
// void TimeString(long seconds, Boolean wantSeconds, Str255, Handle intl): the time of day in the Mac's own short
// format, with the seconds when asked (DateTimeUtils.h), Mac Roman. Super Sleuth's date line showed garbage without it.
B32_THUNK(_TimeString) {
    uint32_t seconds = c.args.u32();
    bool wantSeconds = c.args.u32() & 0xff;
    GuestAddr out = c.args.ptr();
    c.args.ptr();
    if (!out) return;
    NSDateFormatter *f = [[[NSDateFormatter alloc] init] autorelease];
    f.timeZone = [NSTimeZone timeZoneForSecondsFromGMT:0];  // the count is local already
    f.dateStyle = NSDateFormatterNoStyle;
    f.timeStyle = wantSeconds ? NSDateFormatterMediumStyle : NSDateFormatterShortStyle;
    NSString *text = [f stringFromDate:[NSDate dateWithTimeIntervalSince1970:double(int64_t(seconds) - kSecondsFrom1904To1970)]];
    // Today's formats put a narrow no-break space before AM and PM, which Mac Roman has no character for.
    text = [text stringByReplacingOccurrencesOfString:@"\u202F" withString:@" "];
    NSData *bytes = [text dataUsingEncoding:NSMacOSRomanStringEncoding allowLossyConversion:YES];
    uint8_t length = uint8_t(std::min<NSUInteger>(bytes.length, 255));
    c.mem.write<uint8_t>(out, length);
    c.mem.copyIn(out + 1, bytes.bytes, length);
}
B32_THUNK(_LongDateString) {
    GuestAddr in = c.args.ptr();
    uint32_t form = c.args.u32() & 0xff;
    GuestAddr out = c.args.ptr();
    c.args.ptr();
    writeDateString(c, in ? c.mem.read<int64_t>(in) : 0, form, out);
}
// TextEncodingBase GetTextEncodingBase(TextEncoding): the low 16 bits, as CreateTextEncoding packs them (Super GHOST).
B32_THUNK(_GetTextEncodingBase) { c.ret(c.args.u32() & 0xffff); }
// long SetCurrentA5(void): 68k's application globals register, which has no meaning here; 0 (Argonaut - 2149).
B32_THUNK(_SetCurrentA5) { c.ret(0); }
// long SetA5(long newA5): the same register set, the old value 0 (Blades of Avernum).
B32_THUNK(_SetA5) { c.ret(0); }
// void InstallDebugAssertOutputHandler(DebugAssertOutputHandlerUPP): assertion messages are never sent to it
// (Singleplayer).
B32_THUNK(_InstallDebugAssertOutputHandler) { c.args.ptr(); }
// DebugAssertOutputHandlerUPP NewDebugAssertOutputHandlerUPP(proc): the routine itself (Gridlock).
B32_THUNK(_NewDebugAssertOutputHandlerUPP) { c.ret(c.args.ptr()); }
// DMExtendedNotificationUPP NewDMExtendedNotificationUPP(proc): the routine itself (Amju Super Cool Pool).
B32_THUNK(_NewDMExtendedNotificationUPP) { c.ret(c.args.ptr()); }
// OSStatus LSSetDefaultHandlerForURLScheme(CFStringRef scheme, CFStringRef bundleID): not done, since it changes
// which program the Mac opens such links with, and noErr returned (Mos Speedrun).
B32_THUNK(_LSSetDefaultHandlerForURLScheme) {
    NSString *scheme = (NSString *)c.rt.bridge().toHost(c.args.ptr());
    c.args.ptr();
    log("LSSetDefaultHandlerForURLScheme(%s): not done, the Mac's default handler stays", [scheme isKindOfClass:[NSString class]] ? scheme.UTF8String : "?");
    c.ret(0);
}
// int asl_add_log_file(aslclient, int fd): accepted; the program's ASL messages go to Bridge32's own log as before
// (Christmas Crisis).
B32_THUNK(_asl_add_log_file) {
    c.args.ptr();
    c.args.i32();
    c.ret(0);
}
// The Unicode collator (10.4u UnicodeUtilities.h), the host's: UCCreateCollator(LocaleRef, LocaleOperationVariant,
// UCCollateOptions, CollatorRef *) with the current locale whatever the guest names (Enigma), UCCompareText(
// CollatorRef, const UniChar *, UniCharCount, const UniChar *, UniCharCount, Boolean *equivalent, SInt32 *order),
// UCDisposeCollator(CollatorRef *). The collator is a handle.
B32_THUNK(_UCCreateCollator) {
    c.args.ptr();
    uint32_t variant = c.args.u32(), options = c.args.u32();
    GuestAddr out = c.args.ptr();
    CollatorRef collator = nullptr;
    OSStatus err = UCCreateCollator(nullptr, variant, options, &collator);
    if (out) c.mem.write<uint32_t>(out, collator ? hostHandle(collator) : 0);
    c.ret(uint32_t(err));
}
B32_THUNK(_UCCompareText) {
    auto collator = static_cast<CollatorRef>(hostPointer(c.args.u32()));
    GuestAddr text1 = c.args.ptr();
    uint32_t length1 = c.args.u32();
    GuestAddr text2 = c.args.ptr();
    uint32_t length2 = c.args.u32();
    GuestAddr equivalentOut = c.args.ptr(), orderOut = c.args.ptr();
    std::vector<UniChar> a(length1 + 1), b(length2 + 1);
    for (uint32_t i = 0; i < length1; i++) a[i] = c.mem.read<uint16_t>(text1 + i * 2);
    for (uint32_t i = 0; i < length2; i++) b[i] = c.mem.read<uint16_t>(text2 + i * 2);
    Boolean equivalent = false;
    SInt32 order = 0;
    OSStatus err = UCCompareText(collator, a.data(), length1, b.data(), length2, &equivalent, &order);
    if (equivalentOut) c.mem.write<uint8_t>(equivalentOut, equivalent);
    if (orderOut) c.mem.write<int32_t>(orderOut, order);
    c.ret(uint32_t(err));
}
B32_THUNK(_UCDisposeCollator) {
    GuestAddr in = c.args.ptr();
    uint32_t handle = in ? c.mem.read<uint32_t>(in) : 0;
    if (auto collator = static_cast<CollatorRef>(hostPointer(handle))) {
        forgetHostHandle(collator);
        UCDisposeCollator(&collator);
    }
    if (in) c.mem.write<uint32_t>(in, 0);
    c.ret(0);
}
// URL Access (URLAccess.h): gone from the host. A reference keeps its URL; downloads are not made, and
// kURLAccessNotAvailableError (-30787, MacErrors.h) says so (Bug Defender).
namespace {
std::mutex urlRefsLock;
std::unordered_map<uint32_t, std::string> urlRefs;
uint32_t nextUrlRef = 1;
}  // namespace
B32_THUNK(_URLNewReference) {
    std::string url = c.mem.cstr(c.args.ptr());
    GuestAddr out = c.args.ptr();
    std::lock_guard guard(urlRefsLock);
    uint32_t ref = nextUrlRef++;
    urlRefs[ref] = url;
    if (out) c.mem.write<uint32_t>(out, ref);
    c.ret(0);
}
B32_THUNK(_URLDisposeReference) {
    std::lock_guard guard(urlRefsLock);
    c.ret(urlRefs.erase(c.args.u32()) ? 0 : uint32_t(-30770));
}
B32_THUNK(_URLDownload) {
    uint32_t ref = c.args.u32();
    std::string url;
    {
        std::lock_guard guard(urlRefsLock);
        if (auto it = urlRefs.find(ref); it != urlRefs.end()) url = it->second;
    }
    log("URLDownload(%s): not made (URL Access is gone)", url.c_str());
    c.ret(uint32_t(-30787));
}
B32_THUNK(_URLGetProperty) { c.ret(uint32_t(-30787)); }
// OSStatus CoreEndianInstallFlipper(OSType domain, OSType type, CoreEndianFlipProc, void *refcon): a flipper for
// resources ('rsrc') is kept and called on each resource of its type as an i386 guest receives it, from the file's
// big-endian order (currentlyNative false), as the Resource Manager did on an Intel Mac. A PowerPC guest reads the
// file's own bytes and has no use for one. Other domains are accepted and never called. Kill Monty's registration
// (FreeRegLib) flips its 'CTL#' lists so, and read every control ID backwards without it (21500 as -941).
namespace {
std::mutex flipperLock;
std::unordered_map<uint32_t, std::pair<uint32_t, uint32_t>> resourceFlippers;
}  // namespace
void b32::appkit::installResourceFlipper(uint32_t type, uint32_t proc, uint32_t refcon) {
    std::lock_guard guard(flipperLock);
    if (proc) resourceFlippers[type] = {proc, refcon};
    else resourceFlippers.erase(type);
}
bool b32::appkit::resourceFlipper(uint32_t type, uint32_t &proc, uint32_t &refcon) {
    std::lock_guard guard(flipperLock);
    auto found = resourceFlippers.find(type);
    if (found == resourceFlippers.end()) return false;
    proc = found->second.first;
    refcon = found->second.second;
    return true;
}
B32_THUNK(_CoreEndianInstallFlipper) {
    uint32_t domain = c.args.u32(), type = c.args.u32();
    GuestAddr proc = c.args.ptr(), refcon = c.args.ptr();
    if (domain == 'rsrc') b32::appkit::installResourceFlipper(type, proc, refcon);
    c.ret(0);
}
// OSStatus CoreEndianGetFlipper(OSType domain, OSType type, CoreEndianFlipProc *, void **refcon): the one the program installed, else handlerNotFoundErr (-1856).
B32_THUNK(_CoreEndianGetFlipper) {
    const uint32_t domain = c.args.u32(), type = c.args.u32();
    const GuestAddr procOut = c.args.ptr(), refconOut = c.args.ptr();
    uint32_t proc = 0, refcon = 0;
    const bool found = domain == 'rsrc' && b32::appkit::resourceFlipper(type, proc, refcon);
    if (procOut) c.mem.write<uint32_t>(procOut, proc);
    if (refconOut) c.mem.write<uint32_t>(refconOut, refcon);
    c.ret(found ? 0u : uint32_t(-1856));
}
// void ReadLocation(MachineLocation *): latitude and longitude (not known: 0), then the offset from GMT in
// seconds in the low three bytes, under a byte that is 0x80 during daylight saving time.
B32_THUNK(_ReadLocation) {
    GuestAddr out = c.args.ptr();
    time_t now = time(nullptr);
    struct tm t;
    localtime_r(&now, &t);
    c.mem.write<int32_t>(out, 0);
    c.mem.write<int32_t>(out + 4, 0);
    c.mem.write<uint32_t>(out + 8, (t.tm_isdst > 0 ? 0x80000000u : 0) | (uint32_t(t.tm_gmtoff) & 0x00FFFFFF));
}
// void CFBundleGetPackageInfo(bundle, UInt32 *type, UInt32 *creator)
B32_THUNK(_CFBundleGetPackageInfo) {
    id bundle = object(c);
    GuestAddr type = c.args.ptr(), creator = c.args.ptr();
    UInt32 hostType = 0, hostCreator = 0;
    if (bundle) CFBundleGetPackageInfo((CFBundleRef)bundle, &hostType, &hostCreator);
    if (type) c.mem.write<uint32_t>(type, hostType);
    if (creator) c.mem.write<uint32_t>(creator, hostCreator);
}

// --- standard alerts: the one piece of Carbon UI games need to say what's wrong ------------

// OSStatus GetStandardAlertDefaultParams(AlertStdCFStringAlertParamPtr, UInt32 version): "Fills out an
// AlertStdCFStringAlertParamRec with default values: not movable, no help button, default button with title
// kAlertDefaultOKText, no cancel or other buttons" (Dialogs.h). It filled nothing before 5 Dec 2026. i386 layout
// (packed to 2): version 0, movable 4, helpButton 5, defaultText 6, cancelText 10, otherText 14, defaultButton 18,
// cancelButton 20, position 22, flags 24.
B32_THUNK(_GetStandardAlertDefaultParams) {
    GuestAddr param = c.args.ptr();
    uint32_t version = c.args.u32();
    if (!param) return c.ret(uint32_t(-50));  // paramErr
    c.mem.write<uint32_t>(param, version);
    c.mem.write<uint8_t>(param + 4, 0);
    c.mem.write<uint8_t>(param + 5, 0);
    c.mem.write<uint32_t>(param + 6, 0xFFFFFFFF);  // kAlertDefaultOKText (-1)
    c.mem.write<uint32_t>(param + 10, 0);
    c.mem.write<uint32_t>(param + 14, 0);
    c.mem.write<uint16_t>(param + 18, 1);  // kAlertStdAlertOKButton
    c.mem.write<uint16_t>(param + 20, 0);
    c.mem.write<uint16_t>(param + 22, 0);  // kWindowDefaultPosition
    c.mem.write<uint32_t>(param + 24, 0);
    c.ret(0);
}
// OSStatus CreateStandardAlert(type, CFStringRef error, CFStringRef explanation, const AlertStdCFStringAlertParamRec *,
// DialogRef *out). The buttons from the record (its layout above), OK, Cancel and Other from the right, items 1, 2 and 3;
// a text of -1 is the standard one (Dialogs.h), and no record is OK alone. With OK alone and item 1 always answered, every
// question could only be agreed to (Second Life: whether to send a crash report).
namespace {
const char kAlertItems = 0;  // the key of the NSAlert's list of dialog items, one for each button
}
namespace b32::appkit {
// The alert of CreateStandardAlert and CreateStandardSheet, retained.
NSAlert *makeStandardAlert(Call &c, NSString *title, NSString *text, GuestAddr params) {
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    NSMutableArray<NSNumber *> *items = [NSMutableArray array];
    NSString *const standard[3] = {@"OK", @"Cancel", @"Don't Save"};
    int defaultItem = 1, cancelItem = 0;
    if (params) {
        for (uint32_t i = 0; i < 3; i++) {
            uint32_t name = c.mem.read<uint32_t>(params + 6 + i * 4);
            if (!name) continue;
            id given = name == 0xFFFFFFFFu ? nil : bridge(c).toHost(name);
            [names addObject:[given isKindOfClass:NSString.class] ? given : standard[i]];
            [items addObject:@(i + 1)];
        }
        defaultItem = c.mem.read<int16_t>(params + 18), cancelItem = c.mem.read<int16_t>(params + 20);
    }
    if (!names.count) [names addObject:@"OK"], [items addObject:@1];
    __block NSAlert *alert = nil;
    // On the main thread, which AppKit wants for its windows (Improviso raises one from a game thread).
    b32::appkit::onMainThread(^{
        alert = [[NSAlert alloc] init];
        alert.messageText = title ?: @"";
        alert.informativeText = text ?: @"";
        for (NSUInteger i = 0; i < names.count; i++) {
            NSButton *button = [alert addButtonWithTitle:names[i]];
            int item = items[i].intValue;
            button.keyEquivalent = item == defaultItem ? @"\r" : item == cancelItem ? @"\x1b" : @"";
        }
        objc_setAssociatedObject(alert, &kAlertItems, items, OBJC_ASSOCIATION_RETAIN);
    });
    // The guest's frames too: an alert with empty text still says who is asking.
    std::string frames;
    for (uint32_t ret : c.cpu.frameChain(12)) {
        char text[16];
        std::snprintf(text, sizeof text, " %08x", ret);
        frames += text;
    }
    log("Carbon alert: %s / %s; frames%s", alert.messageText.UTF8String, alert.informativeText.UTF8String, frames.c_str());
    return alert;
}
// The dialog item (1 OK, 2 Cancel, 3 Other) of the button an alert ended with.
int standardAlertItem(NSAlert *alert, NSInteger response) {
    NSArray<NSNumber *> *items = alert ? objc_getAssociatedObject(alert, &kAlertItems) : nil;
    const NSInteger pressed = response - NSAlertFirstButtonReturn;
    return pressed >= 0 && pressed < NSInteger(items.count) ? items[NSUInteger(pressed)].intValue : 1;
}
}  // namespace b32::appkit
B32_THUNK(_CreateStandardAlert) {
    c.args.u32();
    NSString *title = object(c), *text = object(c);
    GuestAddr params = c.args.ptr(), out = c.args.ptr();
    c.mem.write<uint32_t>(out, bridge(c).toGuest(b32::appkit::makeStandardAlert(c, title, text, params)));
    c.ret(0);
}
// OSStatus RunStandardAlert(DialogRef, filter, DialogItemIndex *hit): the item of the button pressed.
B32_THUNK(_RunStandardAlert) {
    NSAlert *alert = object(c);
    c.args.ptr();
    GuestAddr hit = c.args.ptr();
    __block NSModalResponse response = NSAlertFirstButtonReturn;
    b32::appkit::onMainThread(^{ response = [alert runModal]; });
    if (hit) c.mem.write<uint16_t>(hit, uint16_t(b32::appkit::standardAlertItem(alert, response)));
    c.ret(0);
}

B32_THUNK(_IntlScript) { c.ret(0); }  // smRoman
// short IdenticalString(ConstStr255Param, ConstStr255Param, Handle): 0 if equal.
B32_THUNK(_IdenticalString) {
    GuestAddr a = c.args.ptr(), b = c.args.ptr();
    uint32_t la = c.mem.read<uint8_t>(a), lb = c.mem.read<uint8_t>(b);
    c.ret(la == lb && std::memcmp(c.mem.ptr<char>(a + 1), c.mem.ptr<char>(b + 1), la) == 0 ? 0 : 1);
}
B32_THUNK(_GetScriptVariable) { c.ret(0); }
// long GetScriptManagerVariable(short selector): smKCHRCache (38) is the keyboard layout KeyTranslate takes,
// which here stands for the host's (any address the guest can hold); the rest are 0.
namespace {
GuestAddr keyboardLayoutToken(Call &c) {
    static GuestAddr token = 0;
    if (!token) token = c.heap.calloc(1, 16);
    return token;
}
}  // namespace
namespace {
double themeFontSize(int16_t id) {
    double size = NSFont.systemFontSize;
    if (id == 1 || id == 2) size = NSFont.smallSystemFontSize;
    else if (id == 3) size = 12;
    else if (id == 6) size = NSFont.labelFontSize;
    else if (id == 109) size = [NSFont systemFontSizeForControlSize:NSControlSizeMini];
    return size;
}
}  // namespace
// OSStatus GetThemeFont(ThemeFontID, ScriptCode, Str255 name, SInt16 *size, Style *style): Lucida Grande, the Aqua
// system font (Tiger's release notes: "systemFont with size systemFontSize (Lucida Grande, 13)"), in the sizes the
// host's NSFont gives each (Appearance.h's ids: system 0, small 1, small emphasized 2, views 3, emphasized 4,
// application 5, label 6, mini 109); the emphasized ones bold. The views font is the 12 points NSTableColumn's cells
// had.
B32_THUNK(_GetThemeFont) {
    int16_t id = int16_t(c.args.u32());
    c.args.u32();
    GuestAddr name = c.args.ptr(), sizeOut = c.args.ptr(), styleOut = c.args.ptr();
    double size = themeFontSize(id);
    if (name) {
        static const char kName[] = "Lucida Grande";
        c.mem.write<uint8_t>(name, uint8_t(sizeof kName - 1));
        c.mem.copyIn(name + 1, kName, sizeof kName - 1);
    }
    if (sizeOut) c.mem.write<int16_t>(sizeOut, int16_t(std::lround(size)));
    if (styleOut) c.mem.write<uint8_t>(styleOut, id == 2 || id == 4 ? 1 : 0);
    c.ret(0);
}
// OSStatus UseThemeFont(ThemeFontID, ScriptCode) (Appearance.h): the current port's font set to the theme font of that
// id, as GetThemeFont gives it: the system font (family 0) at its size, the emphasized ones bold (Kill Monty's
// registration window).
B32_THUNK(_UseThemeFont) {
    int16_t id = int16_t(c.args.u32());
    c.args.u32();
    b32::appkit::setCurrentPortText(0, id == 2 || id == 4 ? 1 : 0, int16_t(std::lround(themeFontSize(id))));
    c.ret(0);
}
// OSStatus GetThemeTextShadowOutset(ThemeFontID, ThemeDrawState, Rect *): how far the font's shadow reaches past its text, nothing here (Marten).
B32_THUNK(_GetThemeTextShadowOutset) {
    c.args.u32(), c.args.u32();
    if (GuestAddr out = c.args.ptr())
        for (uint32_t i = 0; i < 8; i += 2) c.mem.write<int16_t>(out + i, 0);
    c.ret(0);
}
// void LMSetResErr(OSErr) (LowMem.h): the host's own, which ResError reads (Kill Monty's registration sets it).
B32_THUNK(_LMSetResErr) { LMSetResErr(OSErr(int16_t(c.args.u32()))); }
// OSStatus GetThemeTextDimensions(CFStringRef, ThemeFontID, ThemeDrawState, Boolean wrapToWidth, Point *ioBounds,
// SInt16 *outBaseline) (Appearance.h): the text's height (v) and width (h, or wrapped to the width given), in the
// theme font of that id at GetThemeFont's size, the emphasized ones bold; the baseline is the offset from the last
// line's bottom up to the first line's baseline, negative (Singleplayer, AlterAeon).
B32_THUNK(_GetThemeTextDimensions) {
    NSString *text = (NSString *)c.rt.bridge().toHost(c.args.ptr());
    int16_t id = int16_t(c.args.u32());
    c.args.u32();
    bool wrap = c.args.u32() & 0xff;
    GuestAddr bounds = c.args.ptr(), baselineOut = c.args.ptr();
    if (![text isKindOfClass:[NSString class]]) text = @"";
    double size = themeFontSize(id);
    NSFont *font = id == 2 || id == 4 ? [NSFont boldSystemFontOfSize:size] : [NSFont systemFontOfSize:size];
    CGFloat width = wrap && bounds ? c.mem.read<int16_t>(bounds + 2) : CGFLOAT_MAX;
    NSRect r = [text boundingRectWithSize:NSMakeSize(width, CGFLOAT_MAX)
                                  options:NSStringDrawingUsesLineFragmentOrigin
                               attributes:@{NSFontAttributeName : font}];
    int16_t height = int16_t(std::ceil(r.size.height));
    if (bounds) {
        c.mem.write<int16_t>(bounds, height);
        if (!wrap) c.mem.write<int16_t>(bounds + 2, int16_t(std::ceil(r.size.width)));
    }
    if (baselineOut) c.mem.write<int16_t>(baselineOut, int16_t(std::lround(font.ascender - height)));
    c.ret(0);
}
// OSStatus DrawThemeTextBox(CFStringRef, ThemeFontID, ThemeDrawState, Boolean wrap, const Rect *box, SInt16 just, CGContextRef): the text in the theme's
// font, into the context given (its y runs down) or the current port. just: 0 left, 1 centered, -1 right. SetThemeTextColor sets the port's color
// for it, which is the theme's black or gray here by the draw state (0 is inactive).
extern "C" OSStatus GetThemeTextColor(SInt16 which, SInt16 depth, Boolean color, RGBColor *);  // in the host's HIToolbox, not in its header
B32_THUNK(_SetThemeTextColor) {
    const int which = c.args.i32(), depth = int16_t(c.args.i32());
    RGBColor rgb{};
    const OSStatus status = GetThemeTextColor(which, SInt16(depth), true, &rgb);
    if (status == noErr)
        b32::appkit::editPortState(b32::appkit::currentQuickDrawPort(), [&](b32::appkit::PortState &p) { p.fore.red = rgb.red, p.fore.green = rgb.green, p.fore.blue = rgb.blue; });
    c.ret(uint32_t(status));
}
B32_THUNK(_DrawThemeTextBox) {
    NSString *text = (NSString *)c.rt.bridge().toHost(c.args.ptr());
    const int16_t id = int16_t(c.args.u32());
    const uint32_t state = c.args.u32();
    const bool wrap = (c.args.u32() & 0xff) != 0;
    const GuestAddr box = c.args.ptr();
    const int16_t just = int16_t(c.args.u32());
    CGContextRef context = (CGContextRef)c.rt.bridge().toHost(c.args.ptr());
    if (![text isKindOfClass:[NSString class]] || !box) return c.ret(uint32_t(-50));
    const int16_t top = c.mem.read<int16_t>(box), left = c.mem.read<int16_t>(box + 2), bottom = c.mem.read<int16_t>(box + 4), right = c.mem.read<int16_t>(box + 6);
    GuestAddr slot = 0;
    const GuestAddr port = b32::appkit::currentQuickDrawPort();
    CGFloat height = 0;
    if (!context) {
        slot = c.heap.calloc(1, 16);
        if (uint32_t(c.cpu.call(c.rt.thunks().stubFor("_QDBeginCGContext"), {port, slot})) == 0) context = (CGContextRef)c.rt.bridge().toHost(c.mem.read<uint32_t>(slot));
        c.cpu.call(c.rt.thunks().stubFor("_GetPortBounds"), {port, slot + 4});
        height = c.mem.read<int16_t>(slot + 8) - c.mem.read<int16_t>(slot + 4);  // the context has the port's origin already (VISE X's column titles)
    }
    if (context) {
        const double size = themeFontSize(id);
        NSMutableParagraphStyle *style = [[[NSMutableParagraphStyle alloc] init] autorelease];
        style.alignment = just == 1 ? NSTextAlignmentCenter : just == -1 ? NSTextAlignmentRight : NSTextAlignmentLeft;
        style.lineBreakMode = wrap ? NSLineBreakByWordWrapping : NSLineBreakByTruncatingTail;
        // kThemeCurrentPortFont (200) is the port's font, and in the port the text has the port's color (VISE X's list).
        const b32::appkit::PortState now = b32::appkit::portState(port);
        NSFont *font = id == 2 || id == 4 ? [NSFont boldSystemFontOfSize:size] : [NSFont systemFontOfSize:size];
        if (id == 200)
            if (CTFontRef own = b32::appkit::copyQuickDrawFont(now.textFont, now.textSize, now.textFace)) font = [(NSFont *)own autorelease];
        NSColor *color = state ? NSColor.blackColor : NSColor.grayColor;
        if (slot && (state || id == 200)) color = [NSColor colorWithDeviceRed:now.fore.red / 65535.0 green:now.fore.green / 65535.0 blue:now.fore.blue / 65535.0 alpha:1];
        NSDictionary *look = @{NSFontAttributeName : font, NSForegroundColorAttributeName : color, NSParagraphStyleAttributeName : style};
        CGContextSaveGState(context);
        if (slot) CGContextTranslateCTM(context, 0, height), CGContextScaleCTM(context, 1, -1);
        [NSGraphicsContext saveGraphicsState];
        NSGraphicsContext.currentContext = [NSGraphicsContext graphicsContextWithCGContext:context flipped:YES];
        static const bool traceText = getenv("B32_TRACE_TEXT") != nullptr;
        if (traceText)
            log("DrawThemeTextBox \"%s\" font %d (%s %g) in %d,%d,%d,%d just %d state %u color %s, port %d,%d,%d,%d", text.UTF8String, id, font.fontName.UTF8String, font.pointSize, top, left, bottom,
                right, just, state, color.description.UTF8String, c.mem.read<int16_t>(port + b32::appkit::kPortRect), c.mem.read<int16_t>(port + b32::appkit::kPortRect + 2),
                c.mem.read<int16_t>(port + b32::appkit::kPortRect + 4), c.mem.read<int16_t>(port + b32::appkit::kPortRect + 6));
        // A line taller than the box is drawn all the same.
        const CGFloat tall = wrap ? bottom - top : std::max<CGFloat>(bottom - top, std::ceil(font.ascender - font.descender + font.leading) + 1);
        [text drawWithRect:NSMakeRect(left, top, right - left, tall) options:NSStringDrawingUsesLineFragmentOrigin attributes:look];
        [NSGraphicsContext restoreGraphicsState];
        CGContextRestoreGState(context);
    }
    if (slot) {
        c.cpu.call(c.rt.thunks().stubFor("_QDEndCGContext"), {port, slot});
        c.heap.free(slot);
    }
    c.ret(0);
}
// TextEncoding GetApplicationTextEncoding(void): Mac Roman (kTextEncodingMacRoman 0), an English system's.
B32_THUNK(_GetApplicationTextEncoding) { c.ret(0); }
// short FontScript(void): the current font's script, Roman (smRoman 0).
B32_THUNK(_FontScript) { c.ret(0); }
// Boolean CheckEventQueueForUserCancel(void): no Command-period waiting.
B32_THUNK(_CheckEventQueueForUserCancel) { c.ret(0); }
// Still exported by the host's CarbonCore, no longer declared by its SDK (signatures from the 10.4u SDK's TextUtils.h
// and Script.h).
extern "C" short IdenticalText(const void *aPtr, const void *bPtr, short aLen, short bLen, Handle itl2Handle);
extern "C" short GetSysDirection(void);
// short IdenticalText(const void *a, const void *b, short aLen, short bLen, Handle itl2): the host's, on copies of
// the bytes (0 the same, 1 not), the 'itl2' left out (Director's Xtras compare names so).
B32_THUNK(_IdenticalText) {
    GuestAddr a = c.args.ptr(), b = c.args.ptr();
    int16_t aLen = int16_t(c.args.u32()), bLen = int16_t(c.args.u32());
    std::vector<uint8_t> ab = c.mem.readArray<uint8_t>(a, uint32_t(std::max<int16_t>(aLen, 0)));
    std::vector<uint8_t> bb = c.mem.readArray<uint8_t>(b, uint32_t(std::max<int16_t>(bLen, 0)));
    c.ret(uint32_t(int32_t(IdenticalText(ab.data(), bb.data(), aLen, bLen, nullptr))));
}
// short GetSysDirection(void): the host's text direction (0 left to right).
B32_THUNK(_GetSysDirection) { c.ret(uint32_t(int32_t(GetSysDirection()))); }
// long WideDivide(const wide *dividend, long divisor, long *remainder): the 64-bit dividend ({hi, lo} on PowerPC,
// {lo, hi} on Intel) divided, toward zero.
B32_THUNK(_WideDivide) {
    GuestAddr dividend = c.args.ptr();
    int32_t divisor = c.args.i32();
    GuestAddr remainder = c.args.ptr();
#if defined(B32_GUEST_BIG_ENDIAN)
    int64_t value = int64_t(uint64_t(c.mem.read<uint32_t>(dividend)) << 32 | c.mem.read<uint32_t>(dividend + 4));
#else
    int64_t value = int64_t(uint64_t(c.mem.read<uint32_t>(dividend + 4)) << 32 | c.mem.read<uint32_t>(dividend));
#endif
    if (divisor == 0) {
        if (remainder) c.mem.write<int32_t>(remainder, 0);
        return c.ret(uint32_t(value < 0 ? 0x80000000u : 0x7fffffffu));
    }
    if (remainder) c.mem.write<int32_t>(remainder, int32_t(value % divisor));
    c.ret(uint32_t(int32_t(value / divisor)));
}
// long StackSpace(void): room left on the stack; a megabyte, which no program here is near.
B32_THUNK(_StackSpace) { c.ret(1u << 20); }
// void SpaceExtra(Fixed): extra width for spaces in drawn text, which Bridge32's text drawing leaves out.
B32_THUNK(_SpaceExtra) { c.args.u32(); }
// Boolean IsValidPort(CGrafPtr): any port but none.
B32_THUNK(_IsValidPort) { c.ret(c.args.ptr() ? 1 : 0); }
// SleepQUPP NewSleepQUPP(SleepQProcPtr): the routine itself, as on PowerPC.
B32_THUNK(_NewSleepQUPP) { c.ret(c.args.ptr()); }

// OSErr SetScriptManagerVariable(short selector, long param): nothing kept (Director's projector sets one at start).
B32_THUNK(_SetScriptManagerVariable) { c.ret(0); }

// --- International resources --------------------------------------------------------------------
// Handle GetIntlResource(short theID) and void GetIntlResourceTable(ScriptCode, short tableCode, Handle *, long *offset,
// long *length): the U.S. 'itl0', 'itl1' and 'itl4' records of IntlResources.h, made field by field with the values
// of Mac OS 8.6's System file (its 'itl0' 0, 'itl1' 0 "U.S." and 'itl4' 0). 'itl2' is a zeroed handle: its sorting
// routines are 68k code, which no PowerPC program calls. Director 8's projector (Subway Scramble) copies the number
// parts table out of the 'itl4' it is given.
namespace {
GuestAddr intlHandle(Call &c, const std::vector<uint8_t> &bytes) {
    GuestAddr handle = b32::appkit::newHandleOfSize(c, uint32_t(bytes.size()));
    c.mem.copyIn(c.mem.read<uint32_t>(handle), bytes.data(), bytes.size());
    return handle;
}
// In the guest's byte order: the Resource Manager flips the system's resource types on an Intel Mac (Molecular Mayhem
// copies the number parts from the offset in the 'itl4', and read it reversed).
#if defined(B32_GUEST_BIG_ENDIAN)
constexpr bool kBigEndianTables = true;
#else
constexpr bool kBigEndianTables = false;
#endif
void putNative16(std::vector<uint8_t> &out, size_t at, uint32_t value) {
    out[at + (kBigEndianTables ? 0 : 1)] = uint8_t(value >> 8);
    out[at + (kBigEndianTables ? 1 : 0)] = uint8_t(value);
}
void putNative32(std::vector<uint8_t> &out, size_t at, uint32_t value) {
    putNative16(out, at + (kBigEndianTables ? 0 : 2), value >> 16);
    putNative16(out, at + (kBigEndianTables ? 2 : 0), value);
}
std::vector<uint8_t> intl0() {
    std::vector<uint8_t> r(32, 0);
    r[0] = '.';    // decimalPt
    r[1] = ',';    // thousSep
    r[2] = ';';    // listSep
    r[3] = '$';    // currSym1
    r[6] = 0xd0;   // currFmt
    r[7] = 0;      // dateOrder
    r[8] = 0;      // shrtDateFmt
    r[9] = '/';    // dateSep
    r[10] = 0xff;  // timeCycle
    r[11] = 0x60;  // timeFmt
    std::memcpy(&r[12], " AM", 3);
    std::memcpy(&r[16], " PM", 3);
    r[20] = ':';   // timeSep
    r[29] = 0;     // metricSys
    putNative16(r, 30, 1);  // intl0Vers: region 0 (U.S.), version 1
    return r;
}
std::vector<uint8_t> intl1() {
    static const char *const names[19] = {"Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday",
                                          "Saturday", "January", "February", "March", "April", "May", "June",
                                          "July", "August", "September", "October", "November", "December"};
    std::vector<uint8_t> r(332, 0);  // the Intl1Rec without the extension (localRtn 0)
    for (int i = 0; i < 19; i++) {
        size_t n = std::strlen(names[i]);
        r[16 * i] = uint8_t(n);
        std::memcpy(&r[16 * i + 1], names[i], n);
    }
    r[304] = 0;     // suppressDay
    r[305] = 0xff;  // lngDateFmt
    r[306] = 0;     // dayLeading0
    r[307] = 3;     // abbrLen
    // st0 to st4, the long date's separators: "", ", ", " ", ", ", "".
    std::memcpy(&r[312], ", ", 2);
    std::memcpy(&r[316], " ", 1);
    std::memcpy(&r[320], ", ", 2);
    putNative16(r, 328, 1);  // intl1Vers: region 0, version 1
    return r;
}
// The 'itl4': an NItl4Rec (68 bytes) whose defPartsOffset and whtSpListOffset lead to the tables after it.
constexpr uint32_t kItl4NumberParts = 68, kItl4NumberPartsLength = 172, kItl4WhiteSpace = 240, kItl4WhiteSpaceLength = 12;
std::vector<uint8_t> itl4() {
    std::vector<uint8_t> r(kItl4WhiteSpace + kItl4WhiteSpaceLength, 0);
    putNative32(r, 2, 'itl4');
    putNative16(r, 10, 1);        // format
    putNative16(r, 18, 8);   // numTables
    putNative32(r, 36, kItl4NumberParts);         // defPartsOffset
    putNative32(r, 40, kItl4WhiteSpace);          // whtSpListOffset
    putNative16(r, 60, kItl4NumberPartsLength);   // defPartsLength
    putNative16(r, 62, kItl4WhiteSpaceLength);    // whtSpListLength
    // NumberParts: version 1; data[], indexed from tokLeftQuote; pePlus "E+", peMinus "E-", peMinusPlus "E";
    // altNumTable "0" to "9".
    size_t p = kItl4NumberParts;
    putNative16(r, p, 1);
    static const uint8_t data[] = {'\'', '\'', '^', 0xca, '#', '0', '%', '+', '-', ',', 0, ';', '\\', '.', '(', ')'};
    for (size_t i = 0; i < sizeof data; i++) putNative16(r, p + 2 + 2 * i, data[i]);
    auto wide = [&](size_t at, int16_t size, const char *chars) {
        putNative16(r, at, uint16_t(size));
        for (size_t i = 0; chars[i]; i++) putNative16(r, at + 2 + 2 * i, uint8_t(chars[i]));
    };
    wide(p + 64, 1, "E+");
    wide(p + 86, 1, "E-");
    wide(p + 108, 0, "E");
    wide(p + 130, 9, "0123456789");
    // The white space list: its length, two strings, their offsets, then " " and tab as Pascal strings.
    static const uint16_t white[] = {12, 2, 8, 10};
    for (size_t i = 0; i < 4; i++) putNative16(r, kItl4WhiteSpace + 2 * i, white[i]);
    std::memcpy(&r[kItl4WhiteSpace + 8], "\x01 \x01\t", 4);
    return r;
}
GuestAddr intlResource(Call &c, int16_t id) {
    static std::map<int16_t, GuestAddr> made;
    if (auto it = made.find(id); it != made.end()) return it->second;
    GuestAddr handle = 0;
    if (id == 0) handle = intlHandle(c, intl0());
    else if (id == 1) handle = intlHandle(c, intl1());
    else if (id == 2) handle = b32::appkit::newHandleOfSize(c, 64);
    else if (id == 4) handle = intlHandle(c, itl4());
    return made[id] = handle;
}
}  // namespace
B32_THUNK(_GetIntlResource) { c.ret(intlResource(c, int16_t(c.args.u32()))); }
B32_THUNK(_GetIntlResourceTable) {
    c.args.u32();
    int16_t table = int16_t(c.args.u32());
    GuestAddr handleOut = c.args.ptr(), offsetOut = c.args.ptr(), lengthOut = c.args.ptr();
    constexpr int16_t kNumberParts = 2, kWhiteSpace = 4;
    GuestAddr handle = 0;
    uint32_t offset = 0, length = 0;
    if (table == kNumberParts) handle = intlResource(c, 4), offset = kItl4NumberParts, length = kItl4NumberPartsLength;
    else if (table == kWhiteSpace) handle = intlResource(c, 4), offset = kItl4WhiteSpace, length = kItl4WhiteSpaceLength;
    if (handleOut) c.mem.write<uint32_t>(handleOut, handle);
    if (offsetOut) c.mem.write<uint32_t>(offsetOut, offset);
    if (lengthOut) c.mem.write<uint32_t>(lengthOut, length);
    c.ret(0);
}
// void LMSetKeyThresh(SInt16) and LMSetKeyRepThresh(SInt16): the system's key repeat isn't changed by a program here.
B32_THUNK(_LMSetKeyThresh) { c.args.u32(); }
B32_THUNK(_LMSetKeyRepThresh) { c.args.u32(); }
// OSStatus LSSetExtensionHiddenForRef(const FSRef *, Boolean hide): the file's name is left as it shows.
B32_THUNK(_LSSetExtensionHiddenForRef) { c.ret(0); }
// CMError CMGetProfileByAVID(CMDisplayIDType, CMProfileRef *): ColorSync's profile objects are gone from macOS, so
// none: cmProfileNotFound (-176), and a NULL profile.
B32_THUNK(_CMGetProfileByAVID) {
    c.args.u32();
    GuestAddr out = c.args.ptr();
    if (out) c.mem.write<uint32_t>(out, 0);
    c.ret(uint32_t(int32_t(-176)));
}
#if !defined(B32_GUEST_I386)
// OSStatus MIDIClientCreate(CFStringRef, MIDINotifyProc, void *, MIDIClientRef *): no CoreMIDI for PowerPC guests
// (an i386 one has it: midi.mm):
// kMIDIServerStartErr (-10839) and no client. DOSBox builds (Nam, Earthworm Jim 2, two Worlds of Ultima) go on
// without MIDI out.
B32_THUNK(_MIDIClientCreate) {
    c.args.ptr();
    c.args.ptr();
    c.args.ptr();
    GuestAddr out = c.args.ptr();
    if (out) c.mem.write<uint32_t>(out, 0);
    c.ret(uint32_t(int32_t(-10839)));
}
// OSStatus MIDIClientDispose(MIDIClientRef): none is made (MIDIClientCreate above); DOSBox disposes of the one it
// asked for even so.
B32_THUNK(_MIDIClientDispose) { c.ret(0); }
#endif
// SInt16 LMGetKeyThresh(void) and LMGetKeyRepThresh(void) (LowMem.h): the ticks before a held key repeats and
// between repeats, from today's settings (NSEvent's keyRepeatDelay and keyRepeatInterval, in seconds).
B32_THUNK(_LMGetKeyThresh) { c.ret(uint32_t(int32_t(int16_t(lround(NSEvent.keyRepeatDelay * 60))))); }
B32_THUNK(_LMGetKeyRepThresh) { c.ret(uint32_t(int32_t(int16_t(lround(NSEvent.keyRepeatInterval * 60))))); }
// ScriptCode GetApplicationScript(void): smRoman (0), the script everything here is in.
B32_THUNK(_GetApplicationScript) { c.ret(0); }
// SInt16 LMGetSysMap(void): the System file's resource map, 0 (LowMem.h). OSErr GetVRefNum(FSIORefNum, FSVolumeRefNum *): the
// boot volume, -1 (Molecular Mayhem).
B32_THUNK(_LMGetSysMap) { c.ret(0); }
// void KeyScript(short code): the keyboard stays the user's (Adobe AIR, as a text field loses the focus: Incredipede).
B32_THUNK(_KeyScript) { c.args.u32(); }
B32_THUNK(_GetVRefNum) {
    c.args.u32();
    if (GuestAddr out = c.args.ptr()) c.mem.write<int16_t>(out, -1);
    c.ret(0);
}
B32_THUNK(_GetScriptManagerVariable) {
    constexpr int16_t kKCHRCache = 38;
    c.ret(int16_t(c.args.u32()) == kKCHRCache ? keyboardLayoutToken(c) : 0);
}
// UInt32 KeyTranslate(const void *layout, UInt16 keycode, UInt32 *state): the character a key makes with the
// modifiers in the keycode's high byte (shift 0x02, caps lock 0x04, option 0x08, control 0x10), as the host's
// keyboard layout has it, in Mac Roman in the low byte. A dead key leaves its state for the next key and
// makes nothing yet; bit 7 of the keycode is a key coming up, which makes nothing.
B32_THUNK(_KeyTranslate) {
    c.args.ptr();
    uint16_t keycode = uint16_t(c.args.u32());
    GuestAddr stateAddr = c.args.ptr();
    static CFDataRef layoutData = [] {
        TISInputSourceRef source = TISCopyCurrentKeyboardLayoutInputSource();
        CFDataRef data = source ? (CFDataRef)TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) : nullptr;
        if (data) CFRetain(data);
        if (source) CFRelease(source);
        return data;
    }();
    UInt32 dead = stateAddr ? c.mem.read<uint32_t>(stateAddr) : 0;
    UniChar chars[4];
    UniCharCount length = 0;
    OSStatus status = -1;
    if (layoutData && !(keycode & 0x80))
        status = UCKeyTranslate(reinterpret_cast<const UCKeyboardLayout *>(CFDataGetBytePtr(layoutData)), keycode & 0x7f, kUCKeyActionDown,
                                (keycode >> 8) & 0xff, LMGetKbdType(), 0, &dead, 4, &length, chars);
    if (stateAddr) c.mem.write<uint32_t>(stateAddr, status == noErr ? dead : 0);
    if (status != noErr || length == 0) {
        c.ret(0);
        return;
    }
    NSString *text = [NSString stringWithCharacters:chars length:length];
    NSData *roman = [text dataUsingEncoding:NSMacOSRomanStringEncoding allowLossyConversion:YES];
    c.ret(roman.length ? static_cast<const uint8_t *>(roman.bytes)[0] : 0);
}
B32_THUNK(_SetQDGlobalsRandomSeed) {}
B32_THUNK(_RegisterEventHotKey) { c.ret(0); }
B32_THUNK(_UnregisterEventHotKey) { c.ret(0); }
// OSStatus GetProcessForPID(pid_t, ProcessSerialNumber *) and GetProcessPID(const ProcessSerialNumber *, pid_t *):
// this process is {0, kCurrentProcess} (GetCurrentProcess), and no other is known (procNotFound).
B32_THUNK(_GetProcessForPID) {
    int32_t pid = c.args.i32();
    GuestAddr psn = c.args.ptr();
    if (pid != getpid()) return c.ret(uint32_t(int32_t(procNotFound)));
    if (psn) {
        c.mem.write<uint32_t>(psn, 0);
        c.mem.write<uint32_t>(psn + 4, 2);
    }
    c.ret(0);
}
B32_THUNK(_GetProcessPID) {
    GuestAddr psn = c.args.ptr();
    GuestAddr out = c.args.ptr();
    uint32_t high = psn ? c.mem.read<uint32_t>(psn) : 1, low = psn ? c.mem.read<uint32_t>(psn + 4) : 0;
    if (high != 0 || low != 2) return c.ret(uint32_t(int32_t(procNotFound)));
    if (out) c.mem.write<int32_t>(out, getpid());
    c.ret(0);
}
B32_THUNK(__ZSt15set_new_handlerPFvvE) { c.ret(0); }
// OSErr GetCurrentProcess(ProcessSerialNumber *): {0, kCurrentProcess}, which the Process Manager calls here
// take as this process.
B32_THUNK(_GetCurrentProcess) {
    if (GuestAddr psn = c.args.ptr()) {
        c.mem.write<uint32_t>(psn, 0);
        c.mem.write<uint32_t>(psn + 4, 2);
    }
    c.ret(0);
}
// CFDictionaryRef ProcessInformationCopyDictionary(const ProcessSerialNumber *, UInt32 infoToReturn): this process,
// whatever the number (the process list is this process alone, as GetNextProcess has it), with the keys
// Processes.h lists. Adobe AIR's runtime reads it at start and went on with NULL.
B32_THUNK(_ProcessInformationCopyDictionary) {
    NSBundle *bundle = NSBundle.mainBundle;
    NSDictionary *info = bundle.infoDictionary;
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    d[@"PSN"] = @(2LL);
    d[@"Flavor"] = @(3);
    d[@"Attributes"] = @(0);
    d[@"pid"] = @(long(getpid()));
    d[@"LSBackgroundOnly"] = @NO;
    d[@"LSUIElement"] = @NO;
    d[@"IsHiddenAttr"] = @NO;
    d[@"IsCheckedInAttr"] = @YES;
    d[@"RequiresCarbon"] = @NO;
    d[@"LSUIPresentationMode"] = @(short(0));
    d[@"FileType"] = @"APPL";
    if (NSString *creator = info[@"CFBundleSignature"]) d[@"FileCreator"] = creator;
    if (bundle.bundlePath) d[@"BundlePath"] = bundle.bundlePath;
    for (NSString *key in @[ (NSString *)kCFBundleExecutableKey, (NSString *)kCFBundleNameKey, (NSString *)kCFBundleIdentifierKey ])
        if (id value = info[key]) d[key] = value;
    c.ret(c.rt.bridge().toGuest([d copy]));
}
// OSErr GetNextProcess(ProcessSerialNumber *): the process list is this process alone, {0, kCurrentProcess},
// then procNotFound (Nanosaur 2 walks it looking for Little Snitch).
B32_THUNK(_GetNextProcess) {
    GuestAddr psn = c.args.ptr();
    if (!psn) return c.ret(uint32_t(-50));
    uint32_t high = c.mem.read<uint32_t>(psn), low = c.mem.read<uint32_t>(psn + 4);
    if (high == 0 && low == 0) {
        c.mem.write<uint32_t>(psn + 4, 2);
        return c.ret(0);
    }
    c.mem.write<uint32_t>(psn, 0);
    c.mem.write<uint32_t>(psn + 4, 0);
    c.ret(uint32_t(-600));  // procNotFound
}
// OSStatus GetProcessBundleLocation(const ProcessSerialNumber *, FSRef *): this application's bundle
B32_THUNK(_GetProcessBundleLocation) {
    c.args.ptr();
    GuestAddr out = c.args.ptr();
    c.ret(uint32_t(int32_t(FSPathMakeRef(reinterpret_cast<const UInt8 *>(NSBundle.mainBundle.bundlePath.fileSystemRepresentation),
                                         fsRef(c, out), nullptr))));
}
B32_THUNK(_CFStringIsEncodingAvailable) { c.ret(uint32_t(CFStringIsEncodingAvailable(CFStringEncoding(c.args.u32())))); }
// void NumToString(long, Str255): the number in decimal as a Pascal string
B32_THUNK(_NumToString) {
    int32_t number = c.args.i32();
    GuestAddr out = c.args.ptr();
    char text[16];
    int length = std::snprintf(text, sizeof text, "%d", number);
    c.mem.write<uint8_t>(out, uint8_t(length));
    c.mem.copyIn(out + 1, text, size_t(length));
}
// void numtostring(long, char *): NumToString's text as a C string (NumberFormatting.h).
B32_THUNK(_numtostring) {
    char text[16];
    int length = std::snprintf(text, sizeof text, "%d", c.args.i32());
    if (GuestAddr out = c.args.ptr()) c.mem.copyIn(out, text, size_t(length) + 1);
}
// OSErr GetCurrentThread(ThreadID *): the application's own thread (kApplicationThreadID)
B32_THUNK(_GetCurrentThread) {
    GuestAddr out = c.args.ptr();
    if (out) c.mem.write<uint32_t>(out, 2);
    c.ret(0);
}
B32_THUNK(_SameProcess) {
    GuestAddr one = c.args.ptr(), other = c.args.ptr(), out = c.args.ptr();
    if (!one || !other || !out) return c.ret(uint32_t(-50));
    bool same = c.mem.read<uint32_t>(one) == c.mem.read<uint32_t>(other) && c.mem.read<uint32_t>(one + 4) == c.mem.read<uint32_t>(other + 4);
    c.mem.write<uint8_t>(out, same ? 1 : 0);
    c.ret(0);
}
// OSErr GetFrontProcess(ProcessSerialNumber *): the guest's own process (GetCurrentProcess's {0, 2}) while it is
// active, else kNoProcess ({0, 0}); it wrote nothing before 5 Dec 2026.
B32_THUNK(_GetFrontProcess) {
    if (GuestAddr psn = c.args.ptr()) {
        __block bool active = false;
        b32::appkit::onMainThread(^{ active = getenv("B32_ASSUME_ACTIVE") || NSApp.isActive; });
        c.mem.write<uint32_t>(psn, 0);
        c.mem.write<uint32_t>(psn + 4, active ? 2 : 0);
    }
    c.ret(0);
}
B32_THUNK(_SetFrontProcess) { c.ret(0); }
// OSStatus SetFrontProcessWithOptions(const ProcessSerialNumber *, OptionBits): as SetFrontProcess (Qt 4 on a click
// in its window: Kakuro Nichiyou).
B32_THUNK(_SetFrontProcessWithOptions) { c.ret(0); }
// OSErr ShowHideProcess(const ProcessSerialNumber *, Boolean visible): the program's windows stay as they are.
B32_THUNK(_ShowHideProcess) {
    c.args.ptr();
    c.args.u32();
    c.ret(0);
}
// CoreGraphics Services' private process calls, which SDL 1.2's SDLMain uses
// to bring an app started outside a bundle to the front. The shell is already
// a foreground app, so each succeeds without doing anything.
// OSErr CPSGetCurrentProcess(CPSProcessSerNum *psn): kCurrentProcess, {0, 2}
B32_THUNK(_CPSGetCurrentProcess) {
    uint32_t psn = c.args.ptr();
    if (psn) {
        c.mem.write<uint32_t>(psn, 0);
        c.mem.write<uint32_t>(psn + 4, 2);
    }
    c.ret(0);
}
B32_THUNK(_CPSEnableForegroundOperation) { c.ret(0); }
// OSStatus TransformProcessType(const ProcessSerialNumber *, ProcessApplicationTransformState): the shell
// is already a foreground application.
B32_THUNK(_TransformProcessType) { c.ret(0); }
// SInt32 CFUserNotificationDisplayAlert(CFTimeInterval timeout, CFOptionFlags, CFURLRef icon, CFURLRef sound,
//     CFURLRef localization, CFStringRef header, CFStringRef message, CFStringRef defaultButton,
//     CFStringRef alternateButton, CFStringRef otherButton, CFOptionFlags *response): shown as an alert with
//     its buttons, and logged; the button pressed is the answer (Warlock's Gauntlet's first-run question, whose
//     Cancel starts it in a window, had only OK).
B32_THUNK(_CFUserNotificationDisplayAlert) {
    c.args.f64();
    c.args.u32();
    c.args.ptr(), c.args.ptr(), c.args.ptr();
    NSString *header = bridge(c).toHost(c.args.ptr());
    NSString *message = bridge(c).toHost(c.args.ptr());
    NSString *defaultButton = bridge(c).toHost(c.args.ptr());
    NSString *alternateButton = bridge(c).toHost(c.args.ptr());
    NSString *otherButton = bridge(c).toHost(c.args.ptr());
    GuestAddr response = c.args.ptr();
    log("alert: %s: %s [%s] [%s] [%s]", header.UTF8String ?: "", message.UTF8String ?: "", defaultButton.UTF8String ?: "",
        alternateButton.UTF8String ?: "", otherButton.UTF8String ?: "");
    // On the main thread, which AppKit insists on for the alert's window (StepMania shows its errors so from its game
    // thread). AppKit gives a button titled Cancel the Escape key.
    __block NSModalResponse pressed = NSAlertFirstButtonReturn;
    b32::appkit::onMainThread(^{
        NSAlert *alert = [[NSAlert alloc] init];
        alert.messageText = header ?: @"";
        alert.informativeText = message ?: @"";
        [alert addButtonWithTitle:defaultButton ?: @"OK"];
        if (alternateButton) [alert addButtonWithTitle:alternateButton];
        if (otherButton) [alert addButtonWithTitle:otherButton];
        pressed = [alert runModal];
        [alert release];
    });
    // kCFUserNotificationDefaultResponse, AlternateResponse and OtherResponse are 0, 1 and 2; the buttons were added
    // in that order, so with no alternate button the other one is the second.
    uint32_t answer = 0;
    if (pressed == NSAlertSecondButtonReturn) answer = alternateButton ? 1 : 2;
    if (pressed == NSAlertThirdButtonReturn) answer = 2;
    if (response) c.mem.write<uint32_t>(response, answer);
    c.ret(0);
}
// CFUserNotificationRef CFUserNotificationCreate(CFAllocatorRef, CFTimeInterval timeout, CFOptionFlags, SInt32 *error,
//     CFDictionaryRef) and SInt32 CFUserNotificationReceiveResponse(CFUserNotificationRef, CFTimeInterval timeout,
//     CFOptionFlags *response): the notification is an object of Bridge32's, and waiting for its answer shows it as an alert
// of the program's, as above, with its checkboxes, pop-up menu and text fields. The answer's low two bits are the button,
// 1 << (8 + i) a checked box and the top byte the pop-up's choice (arRsync's first-run question). One that is never waited
// for is shown by the system, as CFUserNotificationCreate itself does it.
@interface B32UserNotification : NSObject {
@public
    NSDictionary *content;
    NSDictionary *answers;
    CFUserNotificationRef shown;  // the system's, for one not waited for
    CFOptionFlags flags;
    bool waited;
}
@end
@implementation B32UserNotification
- (void)dealloc {
    if (shown) CFRelease(shown);
    [content release];
    [answers release];
    [super dealloc];
}
@end
namespace {
NSArray *several(id value) { return [value isKindOfClass:NSArray.class] ? value : value ? @[value] : @[]; }
CFOptionFlags runNotification(B32UserNotification *n) {
    NSDictionary *d = n->content;
    // Each text goes through the strings of the bundle at the localization URL, as in the system's.
    NSURL *strings = d[(__bridge NSString *)kCFUserNotificationLocalizationURLKey];
    NSBundle *bundle = [strings isKindOfClass:NSURL.class] ? [NSBundle bundleWithURL:strings] : nil;
    auto local = [&](NSString *value) { return bundle ? [bundle localizedStringForKey:value value:value table:nil] : value; };
    auto text = [&](CFStringRef key) -> NSString * {
        id value = d[(__bridge NSString *)key];
        return [value isKindOfClass:NSString.class] ? local(value) : nil;
    };
    NSString *standard = text(kCFUserNotificationDefaultButtonTitleKey), *alternate = text(kCFUserNotificationAlternateButtonTitleKey),
             *other = text(kCFUserNotificationOtherButtonTitleKey);
    log("notification: %s: %s [%s] [%s] [%s]", text(kCFUserNotificationAlertHeaderKey).UTF8String ?: "",
        text(kCFUserNotificationAlertMessageKey).UTF8String ?: "", standard.UTF8String ?: "", alternate.UTF8String ?: "", other.UTF8String ?: "");
    NSAlert *alert = [[[NSAlert alloc] init] autorelease];
    alert.messageText = text(kCFUserNotificationAlertHeaderKey) ?: @"";
    alert.informativeText = text(kCFUserNotificationAlertMessageKey) ?: @"";
    [alert addButtonWithTitle:standard ?: @"OK"];
    if (alternate) [alert addButtonWithTitle:alternate].keyEquivalent = @"\e";
    if (other) [alert addButtonWithTitle:other];
    NSMutableArray<NSView *> *rows = [NSMutableArray array];
    NSMutableArray<NSTextField *> *fields = [NSMutableArray array];
    NSMutableArray<NSButton *> *boxes = [NSMutableArray array];
    NSArray *values = several(d[(__bridge NSString *)kCFUserNotificationTextFieldValuesKey]);
    for (NSString *title in several(d[(__bridge NSString *)kCFUserNotificationTextFieldTitlesKey])) {
        [rows addObject:[NSTextField labelWithString:local(title)]];
        Class kind = n->flags & CFUserNotificationSecureTextField(CFIndex(fields.count)) ? NSSecureTextField.class : NSTextField.class;
        NSTextField *field = [[[kind alloc] initWithFrame:NSMakeRect(0, 0, 230, 22)] autorelease];
        if (fields.count < values.count) field.stringValue = [values[fields.count] description];
        [fields addObject:field], [rows addObject:field];
    }
    NSPopUpButton *menu = nil;
    if (NSArray *titles = several(d[(__bridge NSString *)kCFUserNotificationPopUpTitlesKey]); titles.count) {
        menu = [[[NSPopUpButton alloc] initWithFrame:NSMakeRect(0, 0, 230, 25)] autorelease];
        for (NSString *title in titles) [menu addItemWithTitle:local(title)];
        if (NSUInteger chosen = (n->flags >> 24) & 0xFF; chosen < titles.count) [menu selectItemAtIndex:NSInteger(chosen)];
        [rows addObject:menu];
    }
    for (NSString *title in several(d[(__bridge NSString *)kCFUserNotificationCheckBoxTitlesKey])) {
        NSButton *box = [NSButton checkboxWithTitle:local(title) target:nil action:nil];
        box.state = n->flags & CFUserNotificationCheckBoxChecked(CFIndex(boxes.count)) ? NSControlStateValueOn : NSControlStateValueOff;
        [boxes addObject:box], [rows addObject:box];
    }
    if (rows.count) {
        CGFloat height = 0;
        for (NSView *row in rows) height += row.frame.size.height + 6;
        NSView *all = [[[NSView alloc] initWithFrame:NSMakeRect(0, 0, 230, height)] autorelease];
        for (NSView *row in rows) {
            height -= row.frame.size.height + 6;
            [row setFrameOrigin:NSMakePoint(0, height)];
            [all addSubview:row];
        }
        alert.accessoryView = all;
    }
    const NSModalResponse pressed = [alert runModal];
    CFOptionFlags answer = kCFUserNotificationDefaultResponse;
    if (pressed == NSAlertSecondButtonReturn) answer = alternate ? kCFUserNotificationAlternateResponse : kCFUserNotificationOtherResponse;
    if (pressed == NSAlertThirdButtonReturn) answer = kCFUserNotificationOtherResponse;
    for (NSUInteger i = 0; i < boxes.count; i++)
        if (boxes[i].state == NSControlStateValueOn) answer |= CFUserNotificationCheckBoxChecked(CFIndex(i));
    if (menu) answer |= CFUserNotificationPopUpSelection(CFIndex(menu.indexOfSelectedItem));
    n->answers = [@{(__bridge NSString *)kCFUserNotificationTextFieldValuesKey : [fields valueForKey:@"stringValue"]} retain];
    return answer;
}
B32UserNotification *notification(Call &c) {
    id object = bridge(c).toHost(c.args.ptr());
    return [object isKindOfClass:B32UserNotification.class] ? object : nil;
}
}  // namespace
B32_THUNK(_CFUserNotificationCreate) {
    c.args.ptr();
    const double timeout = c.args.f64();
    const CFOptionFlags flags = c.args.u32();
    GuestAddr error = c.args.ptr();
    NSDictionary *content = bridge(c).toHost(c.args.ptr());
    if (error) c.mem.write<int32_t>(error, 0);
    B32UserNotification *n = [[B32UserNotification alloc] init];
    n->content = [content copy];
    n->flags = flags;
    [n retain];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 2), dispatch_get_main_queue(), ^{
        SInt32 failed = 0;
        if (!n->waited) n->shown = CFUserNotificationCreate(nullptr, timeout, flags, &failed, (__bridge CFDictionaryRef)n->content);
        [n release];
    });
    c.ret(bridge(c).toGuest(n));
}
B32_THUNK(_CFUserNotificationReceiveResponse) {
    B32UserNotification *n = notification(c);
    const double timeout = c.args.f64();
    GuestAddr response = c.args.ptr();
    __block CFOptionFlags answer = kCFUserNotificationCancelResponse;
    __block SInt32 failed = n ? 0 : -1;
    if (n && n->shown) failed = CFUserNotificationReceiveResponse(n->shown, timeout, &answer);
    else if (n) {
        n->waited = true;
        b32::appkit::onMainThread(^{ answer = runNotification(n); });
    }
    if (response) c.mem.write<uint32_t>(response, uint32_t(answer));
    c.ret(uint32_t(failed));
}
// SInt32 CFUserNotificationCancel(CFUserNotificationRef), and what was typed in the text fields: CFDictionaryRef
// CFUserNotificationGetResponseDictionary(CFUserNotificationRef) and CFStringRef CFUserNotificationGetResponseValue(
// CFUserNotificationRef, CFStringRef key, CFIndex).
B32_THUNK(_CFUserNotificationCancel) {
    B32UserNotification *n = notification(c);
    if (n) n->waited = true;
    c.ret(uint32_t(n && n->shown ? CFUserNotificationCancel(n->shown) : 0));
}
B32_THUNK(_CFUserNotificationGetResponseDictionary) {
    B32UserNotification *n = notification(c);
    c.ret(n && n->answers ? bridge(c).toGuest(n->answers) : 0);
}
B32_THUNK(_CFUserNotificationGetResponseValue) {
    B32UserNotification *n = notification(c);
    NSString *key = bridge(c).toHost(c.args.ptr());
    const uint32_t index = c.args.u32();
    NSArray *found = n && n->answers && key ? several(n->answers[key]) : @[];
    c.ret(index < found.count ? bridge(c).toGuest(found[index]) : 0);
}
B32_THUNK(_CPSSetFrontProcess) { c.ret(0); }
B32_THUNK(_ExitToShell) { c.rt.exit(0); }

// What crt1 from before 10.5 looks at: the hooks it calls. Its __start checks only that each variable is there, then
// calls what it holds, so each holds a function that does nothing: holding 0, Xtra (a Xojo
// program) called 0 before its own code ran.
B32_THUNK(__b32_crt_hook) {}  // the function they hold: a name of Bridge32's own (crt.cpp's are PowerPC only)
B32_DATA(_mach_init_routine, 4) { rt.mem().write<uint32_t>(addr, rt.thunks().stubFor("__b32_crt_hook")); }
B32_DATA(__cthread_init_routine, 4) { rt.mem().write<uint32_t>(addr, rt.thunks().stubFor("__b32_crt_hook")); }
B32_DATA(_bootstrap_port, 4) {}
B32_THUNK(___keymgr_dwarf2_register_sections) {}

// Seconds since 1904 by the local clock, as the Mac's clock counts (DateString, SecondsToDate and the rest here
// read the count as local). It was UTC, and Super Sleuth's date line read the next day in the evening.
namespace {
uint32_t localClock() {
    time_t now = time(nullptr);
    struct tm t;
    localtime_r(&now, &t);
    return uint32_t(int64_t(now) + t.tm_gmtoff + 2082844800);
}
}  // namespace
B32_THUNK(_GetDateTime) {
    GuestAddr out = c.args.ptr();
    if (out) c.mem.write<uint32_t>(out, localClock());
}
// OSErr ReadDateTime(unsigned long *): the clock as GetDateTime gives it (Bubble Trouble times its loading with it).
B32_THUNK(_ReadDateTime) {
    GuestAddr out = c.args.ptr();
    if (out) c.mem.write<uint32_t>(out, localClock());
    c.ret(0);
}

// --- Text Utilities (TextUtils.h, StringCompare.h, Script.h of the 10.6 SDK), for Mac Roman text ----------------------
// Xojo's framework (Xtra) sorts and looks names up with CompareText, which answered 0 ("the same") for everything.
namespace {
NSString *romanText(Call &c, GuestAddr p, int32_t length) {
    if (!p || length <= 0) return @"";
    return [[[NSString alloc] initWithBytes:c.mem.ptr<char>(p) length:NSUInteger(length) encoding:NSMacOSRomanStringEncoding] autorelease] ?: @"";
}
}  // namespace
// short CompareText(const void *a, const void *b, short aLen, short bLen, Handle itl2): -1, 0 or 1, in the script's sort
// order: letters first without case or marks, then with them, to break ties.
B32_THUNK(_CompareText) {
    GuestAddr a = c.args.ptr(), b = c.args.ptr();
    int16_t aLength = int16_t(c.args.u32()), bLength = int16_t(c.args.u32());
    c.args.ptr();
    NSString *x = romanText(c, a, aLength), *y = romanText(c, b, bLength);
    NSComparisonResult r = [x compare:y options:NSCaseInsensitiveSearch | NSDiacriticInsensitiveSearch];
    if (r == NSOrderedSame) r = [x compare:y];
    c.ret(uint32_t(int32_t(r == NSOrderedAscending ? -1 : r == NSOrderedDescending ? 1 : 0)));
}
// short CharacterType(Ptr text, short offset, ScriptCode): the class (smCharPunct 0, smCharAscii 1, smCharEuro 7), for
// punctuation its kind (smPunctNumber 0x100, smPunctSymbol 0x200, smPunctBlank 0x300), and smCharUpper (0x4000).
B32_THUNK(_CharacterType) {
    GuestAddr text = c.args.ptr();
    int16_t offset = int16_t(c.args.u32());
    uint8_t byte = c.mem.read<uint8_t>(text + uint32_t(int32_t(offset)));
    NSString *s = romanText(c, text + uint32_t(int32_t(offset)), 1);
    unichar ch = s.length ? [s characterAtIndex:0] : 0;
    uint16_t type;
    if ([NSCharacterSet.letterCharacterSet characterIsMember:ch]) {
        type = byte < 0x80 ? 0x0001 : 0x0007;
        if ([NSCharacterSet.uppercaseLetterCharacterSet characterIsMember:ch]) type |= 0x4000;
    } else if (ch >= '0' && ch <= '9') {
        type = 0x0100;
    } else if (byte <= 0x20 || [NSCharacterSet.whitespaceAndNewlineCharacterSet characterIsMember:ch]) {
        type = 0x0300;
    } else if ([NSCharacterSet.symbolCharacterSet characterIsMember:ch]) {
        type = 0x0200;
    } else {
        type = 0x0000;
    }
    c.ret(uint32_t(int32_t(int16_t(type))));
}
// short CharacterByteType(Ptr text, short offset, ScriptCode): smSingleByte (0), as in a one-byte script.
B32_THUNK(_CharacterByteType) { c.ret(0); }
// Boolean FillParseTable(CharByteTable table, ScriptCode): every byte a character by itself (0), as in a one-byte
// script.
B32_THUNK(_FillParseTable) {
    GuestAddr table = c.args.ptr();
    for (uint32_t i = 0; i < 256; i++) c.mem.write<uint8_t>(table + i, 0);
    c.ret(1);
}

// --- the Text Encoding Converter (TextEncodingConverter.h of the 10.6 SDK) ----------------------------------------------
// A converter is a pair of encodings. TextEncoding and CFStringEncoding number Mac encodings alike (UTF-8 is 0x08000100
// in both), so the text goes through CoreFoundation. Xojo converts its strings this way; without a converter its
// windows came up with every label and list empty (Xtra).
namespace {
struct Converter {
    CFStringEncoding from, to;
};
std::mutex convertersLock;
std::unordered_map<uint32_t, Converter> converters;
uint32_t nextConverter = 0x5C000001;
}  // namespace
// A TextEncoding as CoreFoundation's. Unicode in its native 16- or 32-bit form (format 0 or 3, TextCommon.h) is in
// the program's own byte order: big-endian for a PowerPC program (REALbasic's file names, from Mac Roman, came out
// "䰀椀戀" for "Lib" in the host's order), the host's for an i386 one. Unicode's version bases (0x0101 to 0x01FF) are
// Unicode to CoreFoundation too.
namespace {
CFStringEncoding cfEncoding(uint32_t encoding) {
    uint32_t base = encoding & 0xFFFF, format = (encoding >> 26) & 0x3F;
    if ((base & 0xFF00) != 0x0100) return encoding;
    switch (format) {
    case 0:  // kUnicode16BitFormat
#if defined(B32_GUEST_BIG_ENDIAN)
        return kCFStringEncodingUTF16BE;
#else
        return kCFStringEncodingUTF16LE;
#endif
    case 2: return kCFStringEncodingUTF8;
    case 3:  // kUnicodeUTF32Format
#if defined(B32_GUEST_BIG_ENDIAN)
        return kCFStringEncodingUTF32BE;
#else
        return kCFStringEncodingUTF32LE;
#endif
    case 4: return kCFStringEncodingUTF16BE;
    case 5: return kCFStringEncodingUTF16LE;
    default: return encoding;
    }
}
}  // namespace
// OSStatus TECCreateConverter(TECObjectRef *, TextEncoding input, TextEncoding output)
B32_THUNK(_TECCreateConverter) {
    GuestAddr out = c.args.ptr();
    CFStringEncoding from = cfEncoding(c.args.u32()), to = cfEncoding(c.args.u32());
    if (!CFStringIsEncodingAvailable(from) || !CFStringIsEncodingAvailable(to)) {
        c.ret(uint32_t(int32_t(kTECNoConversionPathErr)));
        return;
    }
    std::lock_guard guard(convertersLock);
    uint32_t handle = nextConverter++;
    converters[handle] = {from, to};
    if (out) c.mem.write<uint32_t>(out, handle);
    c.ret(0);
}
B32_THUNK(_TECDisposeConverter) {
    std::lock_guard guard(convertersLock);
    converters.erase(c.args.u32());
    c.ret(0);
}
B32_THUNK(_TECClearConverterContextInfo) { c.ret(0); }
// OSStatus TECFlushText(TECObjectRef, TextPtr out, ByteCount outLength, ByteCount *actualOut): nothing is held back.
B32_THUNK(_TECFlushText) {
    c.args.u32();
    c.args.ptr();
    c.args.u32();
    if (GuestAddr actual = c.args.ptr()) c.mem.write<uint32_t>(actual, 0);
    c.ret(0);
}
// OSStatus TECConvertText(TECObjectRef, ConstTextPtr in, ByteCount inLength, ByteCount *actualIn, TextPtr out,
// ByteCount outLength, ByteCount *actualOut): as much as fits, with kTECOutputBufferFullStatus and the input taken so
// far when not all of it does.
B32_THUNK(_TECConvertText) {
    uint32_t handle = c.args.u32();
    GuestAddr in = c.args.ptr();
    uint32_t inLength = c.args.u32();
    GuestAddr actualIn = c.args.ptr(), out = c.args.ptr();
    uint32_t outLength = c.args.u32();
    GuestAddr actualOut = c.args.ptr();
    Converter conv;
    {
        std::lock_guard guard(convertersLock);
        auto it = converters.find(handle);
        if (it == converters.end()) {
            c.ret(uint32_t(-50));  // paramErr
            return;
        }
        conv = it->second;
    }
    CFStringRef text = CFStringCreateWithBytes(nullptr, inLength ? c.mem.ptr<UInt8>(in) : nullptr, CFIndex(inLength), conv.from, false);
    if (!text) {
        if (actualIn) c.mem.write<uint32_t>(actualIn, 0);
        if (actualOut) c.mem.write<uint32_t>(actualOut, 0);
        c.ret(uint32_t(int32_t(kTECUnmappableElementErr)));
        return;
    }
    CFIndex length = CFStringGetLength(text), used = 0;
    CFIndex converted = CFStringGetBytes(text, CFRangeMake(0, length), conv.to, '?', false, outLength ? c.mem.ptr<UInt8>(out) : nullptr,
                                         CFIndex(outLength), &used);
    uint32_t taken = inLength;
    int32_t status = 0;
    if (converted < length) {
        // The input bytes of the characters that went out.
        CFStringRef done = CFStringCreateWithSubstring(nullptr, text, CFRangeMake(0, converted));
        CFIndex doneBytes = 0;
        CFStringGetBytes(done, CFRangeMake(0, converted), conv.from, 0, false, nullptr, 0, &doneBytes);
        CFRelease(done);
        taken = uint32_t(doneBytes);
        status = int32_t(kTECOutputBufferFullStatus);
    }
    CFRelease(text);
    if (actualIn) c.mem.write<uint32_t>(actualIn, taken);
    if (actualOut) c.mem.write<uint32_t>(actualOut, uint32_t(used));
    c.ret(uint32_t(status));
}

// void str2dec(const char *s, short *ix, decimal *d, short *vp) (fp.h): the number in s from index *ix (blanks first
// skipped) into SANE's decimal record (as dec2num reads it), *ix moved past it, *vp whether all of s from there was
// a number or the start of one.
B32_THUNK(_str2dec) {
    GuestAddr s = c.args.ptr(), ixp = c.args.ptr(), d = c.args.ptr(), vp = c.args.ptr();
    std::string text = c.mem.cstr(s);
    size_t i = ixp ? size_t(std::max<int16_t>(c.mem.read<int16_t>(ixp), 0)) : 0;
    while (i < text.size() && (text[i] == ' ' || text[i] == '\t')) i++;
    bool negative = false;
    if (i < text.size() && (text[i] == '+' || text[i] == '-')) negative = text[i++] == '-';
    std::string digits;
    int exponent = 0;
    bool any = false;
    std::string sig;
    if (i + 2 < text.size() + 0 && (text.compare(i, 3, "INF") == 0 || text.compare(i, 3, "inf") == 0)) {
        sig = "I";
        i += 3;
        any = true;
    } else if (i + 2 < text.size() + 0 && (text.compare(i, 3, "NAN") == 0 || text.compare(i, 3, "nan") == 0)) {
        sig = "N";
        i += 3;
        any = true;
    } else {
        while (i < text.size() && std::isdigit(uint8_t(text[i]))) digits += text[i++], any = true;
        if (i < text.size() && text[i] == '.') {
            i++;
            while (i < text.size() && std::isdigit(uint8_t(text[i]))) digits += text[i++], exponent--, any = true;
        }
        if (any && i < text.size() && (text[i] == 'e' || text[i] == 'E')) {
            size_t j = i + 1;
            bool expNegative = false;
            if (j < text.size() && (text[j] == '+' || text[j] == '-')) expNegative = text[j++] == '-';
            if (j < text.size() && std::isdigit(uint8_t(text[j]))) {
                int e = 0;
                while (j < text.size() && std::isdigit(uint8_t(text[j]))) e = std::min(e * 10 + (text[j++] - '0'), 9999);
                exponent += expNegative ? -e : e;
                i = j;
            }
        }
        size_t first = digits.find_first_not_of('0');
        sig = first == std::string::npos ? "0" : digits.substr(first);
        while (sig.size() > 1 && sig.back() == '0') sig.pop_back(), exponent++;
        if (sig.size() > 36) exponent += int(sig.size() - 36), sig.resize(36);
        if (sig == "0") exponent = 0;
    }
    if (d) {
        c.mem.write<uint8_t>(d, negative ? 1 : 0);
        c.mem.write<uint8_t>(d + 1, 0);
        c.mem.write<int16_t>(d + 2, int16_t(std::clamp(exponent, -32768, 32767)));
        c.mem.write<uint8_t>(d + 4, uint8_t(sig.size()));
        c.mem.copyIn(d + 5, sig.data(), uint32_t(sig.size()));
    }
    if (any && ixp) c.mem.write<int16_t>(ixp, int16_t(i));
    if (vp) c.mem.write<int16_t>(vp, int16_t(i >= text.size() ? 1 : 0));
}

// --- Launch Services: opening an application ----------------------------------------------------
// OSStatus LSOpenFromRefSpec(const LSLaunchFSRefSpec *, FSRef *outLaunchedRef), the spec { const FSRef *appRef,
// ItemCount numDocs, const FSRef *itemRefs, const AEDesc *passThruParams, LSLaunchFlags, void *asyncRefCon }:
// the application opened as `open` would (b32::openApplication), so one for the guest's CPU runs under Bridge32
// (Subway Scramble's DRM wrapper opens the game it has just written). With no application, the first document
// is opened by the host.
B32_THUNK(_LSOpenFromRefSpec) {
    GuestAddr spec = c.args.ptr(), launched = c.args.ptr();
    GuestAddr app = spec ? c.mem.read<uint32_t>(spec) : 0;
    uint32_t docs = spec ? c.mem.read<uint32_t>(spec + 4) : 0;
    GuestAddr items = spec ? c.mem.read<uint32_t>(spec + 8) : 0;
    GuestAddr target = app ? app : docs && items ? items : 0;
    UInt8 path[PATH_MAX];
    if (!target || FSRefMakePath(fsRef(c, target), path, sizeof path) != noErr) return c.ret(uint32_t(int32_t(kLSApplicationNotFoundErr)));
    pid_t pid = b32::openApplication(reinterpret_cast<const char *>(path));
    log("LSOpenFromRefSpec %s: pid %d", reinterpret_cast<const char *>(path), int(pid));
    if (pid < 0) return c.ret(uint32_t(int32_t(kLSLaunchInProgressErr)));
    if (launched) c.mem.copyIn(launched, fsRef(c, target), sizeof(FSRef));
    b32::appkit::followOpenedApplication(pid);
    c.ret(0);
}

// OSStatus LSOpenFromURLSpec(const LSLaunchURLSpec *, CFURLRef *outLaunchedURL), the spec { CFURLRef appURL, CFArrayRef
// itemURLs, const AEDesc *passThruParams, LSLaunchFlags, void *asyncRefCon }: as LSOpenFromRefSpec, for files (wxWidgets
// 2.8's wxExecute of an application: the Swords & Soldiers launcher).
B32_THUNK(_LSOpenFromURLSpec) {
    GuestAddr spec = c.args.ptr(), launched = c.args.ptr();
    id app = spec ? bridge(c).toHost(c.mem.read<uint32_t>(spec)) : nil;
    id items = spec ? bridge(c).toHost(c.mem.read<uint32_t>(spec + 4)) : nil;
    NSURL *target = [app isKindOfClass:NSURL.class] ? app : [items isKindOfClass:NSArray.class] ? [(NSArray *)items firstObject] : nil;
    if (![target isKindOfClass:NSURL.class] || !target.fileURL) return c.ret(uint32_t(int32_t(kLSApplicationNotFoundErr)));
    pid_t pid = b32::openApplication(target.path.fileSystemRepresentation);
    log("LSOpenFromURLSpec %s: pid %d", target.path.UTF8String, int(pid));
    if (pid < 0) return c.ret(uint32_t(int32_t(kLSLaunchInProgressErr)));
    if (launched) c.mem.write<uint32_t>(launched, bridge(c).toGuest([target retain]));
    b32::appkit::followOpenedApplication(pid);
    c.ret(0);
}

