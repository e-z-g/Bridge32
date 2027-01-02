// Calls that applications make as they start and games seldom do: fonts by attribute, icons, text encodings, file
// notifications, system settings. 112 applications of the ADDL6TB table and the App Store downloads stopped at one of
// them (26 December 2026). Where the host still has the call it goes there. Where it has nothing to answer with, the
// comment says what the program is told.

#include "core/Log.h"
#include "core/Runtime.h"
#include "core/appkit/Carbon.h"
#include "core/appkit/QuickDraw.h"
#include "core/objc/Bridge.h"
#include "core/thunks/CTable.h"
#include "core/thunks/Thunks.h"

#import <AppKit/AppKit.h>
#include <ApplicationServices/ApplicationServices.h>
#include <CoreServices/CoreServices.h>
#include <CoreText/CoreText.h>

#include <dlfcn.h>
#include <sys/select.h>
#include <sys/stat.h>
#include <unistd.h>
#include <wctype.h>

#include <algorithm>
#include <cerrno>
#include <cmath>
#include <cstdlib>
#include <cstring>
#include <mutex>
#include <string>
#include <vector>

#pragma clang diagnostic ignored "-Wdeprecated-declarations"
#pragma clang diagnostic ignored "-Wfour-char-constants"

using namespace b32;
using namespace b32::appkit;

namespace {

template <typename T> T ref(Call &c) { return (T)c.rt.bridge().toHost(c.args.ptr()); }
GuestAddr guest(Call &c, CFTypeRef object) { return object ? c.rt.bridge().toGuest((id)object) : 0; }
uint32_t status(int32_t value) { return uint32_t(value); }
constexpr int32_t kParamErr = -50;

std::string refPath(Call &c, GuestAddr fsRef) {
    char path[PATH_MAX];
    if (!fsRef || FSRefMakePath(c.mem.ptr<char>(fsRef) ? reinterpret_cast<const FSRef *>(c.mem.ptr<char>(fsRef)) : nullptr,
                                reinterpret_cast<uint8_t *>(path), sizeof path) != noErr)
        return "";
    return path;
}
// A guest handle with a copy of a host one's bytes. The host's is disposed of.
GuestAddr takeHandle(Call &c, Handle handle) {
    if (!handle) return 0;
    uint32_t size = uint32_t(GetHandleSize(handle));
    GuestAddr copy = newHandleOfSize(c, size);
    if (size) c.mem.copyIn(c.mem.read<uint32_t>(copy), *handle, size);
    DisposeHandle(handle);
    return copy;
}
void writeFloats(Call &c, GuestAddr out, std::initializer_list<double> values) {
    for (double v : values) {
        if (out) c.mem.write<float>(out, float(v));
        out += out ? 4 : 0;
    }
}
CGRect rectArg(Call &c) {
    double x = c.args.f32(), y = c.args.f32(), w = c.args.f32(), h = c.args.f32();
    return CGRectMake(x, y, w, h);
}

void *applicationServices() {
    static void *handle = dlopen("/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices", RTLD_NOW);
    return handle;
}
void *foundation() {
    static void *handle = dlopen("/System/Library/Frameworks/Foundation.framework/Foundation", RTLD_NOW);
    return handle;
}
void *coreFoundation() {
    static void *handle = dlopen("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation", RTLD_NOW);
    return handle;
}
void *security() {
    static void *handle = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_NOW);
    return handle;
}
void *systemConfiguration() {
    static void *handle = dlopen("/System/Library/Frameworks/SystemConfiguration.framework/SystemConfiguration", RTLD_NOW);
    return handle;
}
void *carbon() {
    static void *handle = dlopen("/System/Library/Frameworks/Carbon.framework/Carbon", RTLD_NOW);
    return handle;
}

const CFunction kText[] = {
    {"CTFontGetUnitsPerEm", "u:o"},
    // What Skia reads of a font (LiveCode 8).
    {"CTFontGetGlyphCount", "z:o"},
    {"CTFontCopyCharacterSet", "o:o"},
    {"CTFontCopyVariationAxes", "o:o"},
    {"CTFontCopyVariation", "o:o"},
    {"CTFontCopyLocalizedName", "o:ooO"},
    {"CGFontCopyVariationAxes", "o:o"},
    {"CGFontCopyVariations", "o:o"},
    {"CGFontCreateCopyWithVariations", "o:oo"},
    {"CTFontCopyAttribute", "o:oo"},
    {"CTFontCopyName", "o:oo"},
    {"CTFontCopyGraphicsFont", "o:oO"},
    {"CTFontDescriptorCreateWithAttributes", "o:o"},
    {"CTFontDescriptorCopyLocalizedAttribute", "o:ooO"},
    {"CTFontDescriptorCreateMatchingFontDescriptors", "o:oo"},
    {"LSCopyApplicationURLsForURL", "o:ou"},
    {"LSCopyItemAttribute", "i:puoO"},
};
B32_C_FUNCTIONS(kText, applicationServices);
const CFunction kFoundation[] = {{"NSHomeDirectoryForUser", "o:o"}};
B32_C_FUNCTIONS(kFoundation, foundation);
const CFunction kCoreFoundation[] = {{"CFURLCopyResourcePropertyForKey", "B:ooOO"}};
B32_C_FUNCTIONS(kCoreFoundation, coreFoundation);
const CFunction kSecurity[] = {
    {"SecRequirementCreateWithData", "i:ouO"},
    {"SecCodeCopyDesignatedRequirement", "i:ouO"},
    {"SecPolicyCreateWithOID", "o:o"},
    {"SecTrustCopyAnchorCertificates", "i:O"},
};
B32_C_FUNCTIONS(kSecurity, security);
const CFunction kSystemConfiguration[] = {
    {"SCDynamicStoreCopyComputerName", "o:op"},
    {"SCDynamicStoreCopyKeyList", "o:oo"},
    {"SCDynamicStoreCopyConsoleUser", "o:opp"},
};
B32_C_FUNCTIONS(kSystemConfiguration, systemConfiguration);
const CFunction kCarbon[] = {{"TISCreateInputSourceList", "o:oC"}};
B32_C_FUNCTIONS(kCarbon, carbon);

}  // namespace

// --- Core Text, Core Graphics, CoreFoundation ---------------------------------------------------

// CGAffineTransform CTRunGetTextMatrix(CTRunRef).
B32_THUNK(_CTRunGetTextMatrix) {
    StructResult out(c, 24);
    CGAffineTransform t = CTRunGetTextMatrix(ref<CTRunRef>(c));
    writeFloats(c, out, {t.a, t.b, t.c, t.d, t.tx, t.ty});
}
B32_THUNK(_CGContextGetUserSpaceToDeviceSpaceTransform) {
    StructResult out(c, 24);
    CGAffineTransform t = CGContextGetUserSpaceToDeviceSpaceTransform(ref<CGContextRef>(c));
    writeFloats(c, out, {t.a, t.b, t.c, t.d, t.tx, t.ty});
}
B32_THUNK(_CGContextGetPathCurrentPoint) {
    StructResult out(c, 8);
    CGPoint p = CGContextGetPathCurrentPoint(ref<CGContextRef>(c));
    writeFloats(c, out, {p.x, p.y});
}
// void CGContextSetShadow(CGContextRef, CGSize offset, float blur).
B32_THUNK(_CGContextSetShadow) {
    auto context = ref<CGContextRef>(c);
    double width = c.args.f32(), height = c.args.f32();
    CGContextSetShadow(context, CGSizeMake(width, height), c.args.f32());
}
// void CGContextSetCompositeOperation(CGContextRef, int operation), private: AppKit's operations by number.
B32_THUNK(_CGContextSetCompositeOperation) {
    static auto set = reinterpret_cast<void (*)(CGContextRef, int)>(dlsym(RTLD_DEFAULT, "CGContextSetCompositeOperation"));
    auto context = ref<CGContextRef>(c);
    int operation = c.args.i32();
    if (set) set(context, operation);
}
// CGImageRef CGDisplayCreateImage(CGDirectDisplayID) and CGDisplayCreateImageForRect(CGDirectDisplayID, CGRect). macOS
// asks the user before a program may read the screen, and gives none until then. The program gets a black picture of the
// size instead, as Qt's screen shots don't expect none (EasyMeasurer, CropAndNote). With B32_NO_SCREEN_CAPTURE=1, for
// test runs, the host's call is not made and no question comes up.
namespace {
CGImageRef blankPicture(CGRect area) {
    size_t width = size_t(std::clamp(area.size.width, 1.0, 16384.0)), height = size_t(std::clamp(area.size.height, 1.0, 16384.0));
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    CGContextRef context = CGBitmapContextCreate(nullptr, width, height, 8, 0, space, kCGImageAlphaNoneSkipFirst | uint32_t(kCGBitmapByteOrder32Little));
    CGColorSpaceRelease(space);
    CGImageRef image = CGBitmapContextCreateImage(context);
    CGContextRelease(context);
    return image;
}
void screenPicture(Call &c, uint32_t display, const CGRect *part) {
    using Whole = CGImageRef (*)(CGDirectDisplayID);
    using Part = CGImageRef (*)(CGDirectDisplayID, CGRect);
    CGImageRef image = nullptr;
    if (!getenv("B32_NO_SCREEN_CAPTURE")) {
        if (part) {
            if (auto host = reinterpret_cast<Part>(dlsym(RTLD_DEFAULT, "CGDisplayCreateImageForRect"))) image = host(display, *part);
        } else if (auto host = reinterpret_cast<Whole>(dlsym(RTLD_DEFAULT, "CGDisplayCreateImage"))) {
            image = host(display);
        }
    }
    c.ret(guest(c, image ? image : blankPicture(part ? *part : CGDisplayBounds(display))));
}
}  // namespace
B32_THUNK(_CGDisplayCreateImage) { screenPicture(c, c.args.u32(), nullptr); }
B32_THUNK(_CGDisplayCreateImageForRect) {
    uint32_t display = c.args.u32();
    CGRect part = rectArg(c);
    screenPicture(c, display, &part);
}
// CFGregorianDate CFAbsoluteTimeGetGregorianDate(CFAbsoluteTime, CFTimeZoneRef): { SInt32 year; SInt8 month, day, hour,
// minute; double second }, 16 bytes.
B32_THUNK(_CFAbsoluteTimeGetGregorianDate) {
    StructResult out(c, 16);
    CFAbsoluteTime at = c.args.f64();
    CFGregorianDate date = CFAbsoluteTimeGetGregorianDate(at, ref<CFTimeZoneRef>(c));
    GuestAddr p = out;
    c.mem.write<int32_t>(p, date.year);
    c.mem.write<int8_t>(p + 4, date.month);
    c.mem.write<int8_t>(p + 5, date.day);
    c.mem.write<int8_t>(p + 6, date.hour);
    c.mem.write<int8_t>(p + 7, date.minute);
    c.mem.write<double>(p + 8, date.second);
}

// --- AppKit's functions -------------------------------------------------------------------------

// OSErr KillProcess(const ProcessSerialNumber *): procNotFound; another program is never ended from here.
B32_THUNK(_KillProcess) { c.ret(uint32_t(int32_t(-600))); }
B32_THUNK(_NSUpdateDynamicServices) {}
// BOOL NSPerformService(NSString *item, NSPasteboard *)
B32_THUNK(_NSPerformService) {
    NSString *item = (NSString *)c.rt.bridge().toHost(c.args.ptr());
    NSPasteboard *board = (NSPasteboard *)c.rt.bridge().toHost(c.args.ptr());
    c.ret(NSPerformService(item, board) ? 1 : 0);
}
B32_THUNK(_NSAccessibilityPostNotification) {}
// NSString *NSAccessibilityRoleDescription(NSString *role, NSString *subrole), NSAccessibilityActionDescription(NSString *action), id
// NSAccessibilityUnignoredAncestor(id element), NSArray *NSAccessibilityUnignoredChildren(NSArray *): the host's (LibreOffice).
B32_THUNK(_NSAccessibilityRoleDescription) {
    id role = c.rt.bridge().toHost(c.args.ptr()), subrole = c.rt.bridge().toHost(c.args.ptr());
    c.ret(role ? c.rt.bridge().toGuest(NSAccessibilityRoleDescription(role, subrole)) : 0);
}
B32_THUNK(_NSAccessibilityActionDescription) {
    id action = c.rt.bridge().toHost(c.args.ptr());
    c.ret(action ? c.rt.bridge().toGuest(NSAccessibilityActionDescription(action)) : 0);
}
B32_THUNK(_NSAccessibilityUnignoredAncestor) {
    id element = c.rt.bridge().toHost(c.args.ptr());
    c.ret(element ? c.rt.bridge().toGuest(NSAccessibilityUnignoredAncestor(element)) : 0);
}
B32_THUNK(_NSAccessibilityUnignoredChildren) {
    id children = c.rt.bridge().toHost(c.args.ptr());
    c.ret(children ? c.rt.bridge().toGuest(NSAccessibilityUnignoredChildren(children)) : 0);
}
// void NSDrawThreePartImage(NSRect, NSImage *start, NSImage *center, NSImage *end, BOOL vertical,
// NSCompositingOperation, CGFloat alpha, BOOL flipped) and NSDrawNinePartImage(NSRect, nine images by rows, the same).
B32_THUNK(_NSDrawThreePartImage) {
    NSRect frame = rectArg(c);
    NSImage *start = ref<NSImage *>(c), *center = ref<NSImage *>(c), *end = ref<NSImage *>(c);
    bool vertical = c.args.u32() & 0xff;
    uint32_t operation = c.args.u32();
    double alpha = c.args.f32();
    NSDrawThreePartImage(frame, start, center, end, vertical, NSCompositingOperation(operation), alpha, c.args.u32() & 0xff);
}
B32_THUNK(_NSDrawNinePartImage) {
    NSRect frame = rectArg(c);
    NSImage *part[9];
    for (NSImage *&image : part) image = ref<NSImage *>(c);
    uint32_t operation = c.args.u32();
    double alpha = c.args.f32();
    NSDrawNinePartImage(frame, part[0], part[1], part[2], part[3], part[4], part[5], part[6], part[7], part[8],
                        NSCompositingOperation(operation), alpha, c.args.u32() & 0xff);
}
// AppleScript Studio's start. macOS 27 has AppleScriptKit in full, though its headers are gone, and the compiled scripts in Contents/Resources/Scripts run in
// this process: the framework connects them to the nib's objects, which are AppKit's here.
//
// AppleScript's do shell script is the event syso/exec, which the system's Standard Additions answer with /bin/sh. A tool of the program's own that is for
// i386 alone (VideoSpec's ffprobe) does not start there, so this handler goes first, has such a tool run by Bridge32, and leaves the rest to them.
namespace {
OSErr shellScriptEvent(const AppleEvent *event, AppleEvent *, SRefCon) {
    AEDesc text = {typeNull, nullptr};
    if (AEGetParamDesc(event, keyDirectObject, typeUTF8Text, &text) == noErr) {
        std::string script(size_t(AEGetDescDataSize(&text)), 0);
        AEGetDescData(&text, script.data(), Size(script.size()));
        AEDisposeDesc(&text);
        const std::string changed = b32::hostShellScript(script);
        static const bool trace = getenv("B32_TRACE_SPAWN") != nullptr;
        if (trace) log("do shell script: %s", changed.c_str());
        if (changed != script) AEPutParamPtr(const_cast<AppleEvent *>(event), keyDirectObject, typeUTF8Text, changed.data(), Size(changed.size()));
    }
    return errAEEventNotHandled;
}
}  // namespace
// AppleScriptKit's call method gives no result for a method that returns a BOOL, and passes no BOOL argument: the type code is 'B' on Apple silicon, and it knows
// 'c', BOOL's code before, which has the same size. While it runs, the method's signature has 'c'. MiJournal's scripts read `result` after readRTFDFromFile: and
// ended with "The variable result is not defined".
namespace {
thread_local int callingMethod = 0;
void letCallMethodUseBools() {
    static bool done = false;
    Class command = objc_getClass("ASKCallMethodScriptCommand");
    Method perform = class_getInstanceMethod(command, @selector(performDefaultImplementation));
    if (done || !perform) return;
    done = true;
    auto run = reinterpret_cast<id (*)(id, SEL)>(method_getImplementation(perform));
    class_replaceMethod(command, @selector(performDefaultImplementation), imp_implementationWithBlock(^id(id me) {
                            callingMethod++;
                            @try {
                                return run(me, @selector(performDefaultImplementation));
                            } @finally {
                                callingMethod--;
                            }
                        }),
                        method_getTypeEncoding(perform));
    auto old = [](const char *type) { return type && callingMethod && !std::strcmp(type, "B") ? "c" : type; };
    Method result = class_getInstanceMethod([NSMethodSignature class], @selector(methodReturnType));
    auto resultType = reinterpret_cast<const char *(*)(id, SEL)>(method_getImplementation(result));
    method_setImplementation(result, imp_implementationWithBlock(^const char *(id me) { return old(resultType(me, @selector(methodReturnType))); }));
    Method argument = class_getInstanceMethod([NSMethodSignature class], @selector(getArgumentTypeAtIndex:));
    auto argumentType = reinterpret_cast<const char *(*)(id, SEL, NSUInteger)>(method_getImplementation(argument));
    method_setImplementation(argument, imp_implementationWithBlock(^const char *(id me, NSUInteger i) { return old(argumentType(me, @selector(getArgumentTypeAtIndex:), i)); }));
}
// `set title of cell 1 to 1`: AppleScriptKit passes the number itself to setTitle:, and today's AppKit shows nothing for one (MiJournal's day numbers).
void letTitlesBeNumbers() {
    static bool done = false;
    if (done) return;
    done = true;
    for (Class kind : {[NSButtonCell class], [NSMenuItem class], [NSWindow class], [NSBox class]}) {
        Method m = class_getInstanceMethod(kind, @selector(setTitle:));
        auto set = reinterpret_cast<void (*)(id, SEL, id)>(method_getImplementation(m));
        class_replaceMethod(kind, @selector(setTitle:), imp_implementationWithBlock(^(id me, id title) {
                                set(me, @selector(setTitle:), [title isKindOfClass:[NSNumber class]] ? [title stringValue] : title);
                            }),
                            method_getTypeEncoding(m));
    }
}
}  // namespace
B32_THUNK(_ASKInitialize) {
    void *kit = dlopen("/System/Library/Frameworks/AppleScriptKit.framework/AppleScriptKit", RTLD_NOW);
    auto initialize = reinterpret_cast<void (*)()>(kit ? dlsym(kit, "ASKInitialize") : nullptr);
    log("AppleScriptKit: %s", initialize ? "the system's" : "not in this macOS, so the program's scripts do not run");
    if (initialize) initialize();
    letCallMethodUseBools();
    letTitlesBeNumbers();
    AEInstallEventHandler('syso', 'exec', NewAEEventHandlerUPP(shellScriptEvent), 0, false);
    c.ret(0);
}

// --- files, icons and Launch Services -----------------------------------------------------------

// OSStatus LSCopyDisplayNameForRef(const FSRef *, CFStringRef *) and LSCopyDisplayNameForURL(CFURLRef, CFStringRef *).
B32_THUNK(_LSCopyDisplayNameForRef) {
    std::string path = refPath(c, c.args.ptr());
    GuestAddr out = c.args.ptr();
    NSString *name = path.empty() ? nil : [NSFileManager.defaultManager displayNameAtPath:@(path.c_str())];
    if (out) c.mem.write<uint32_t>(out, name ? guest(c, [name copy]) : 0);
    c.ret(name ? 0 : status(fnfErr));
}
B32_THUNK(_LSCopyDisplayNameForURL) {
    NSURL *url = ref<NSURL *>(c);
    GuestAddr out = c.args.ptr();
    NSString *name = url.path ? [NSFileManager.defaultManager displayNameAtPath:url.path] : nil;
    if (out) c.mem.write<uint32_t>(out, name ? guest(c, [name copy]) : 0);
    c.ret(name ? 0 : status(fnfErr));
}
// OSStatus LSSetDefaultRoleHandlerForContentType(CFStringRef type, LSRolesMask, CFStringRef bundleID): noErr, and the
// Mac's setting stays as it was.
B32_THUNK(_LSSetDefaultRoleHandlerForContentType) { c.ret(0); }
// CFStringRef LSCopyDefaultRoleHandlerForContentType(CFStringRef type, LSRolesMask) and
// CFStringRef LSCopyDefaultHandlerForURLScheme(CFStringRef scheme): the host's (Opera looks whether it is the browser).
B32_THUNK(_LSCopyDefaultRoleHandlerForContentType) {
    id type = c.rt.bridge().toHost(c.args.ptr());
    uint32_t role = c.args.u32();
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    c.ret(guest(c, [type isKindOfClass:[NSString class]] ? LSCopyDefaultRoleHandlerForContentType((CFStringRef)type, role) : nullptr));
#pragma clang diagnostic pop
}
B32_THUNK(_LSCopyDefaultHandlerForURLScheme) {
    id scheme = c.rt.bridge().toHost(c.args.ptr());
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    c.ret(guest(c, [scheme isKindOfClass:[NSString class]] ? LSCopyDefaultHandlerForURLScheme((CFStringRef)scheme) : nullptr));
#pragma clang diagnostic pop
}
// OSStatus LSGetApplicationForURL(CFURLRef, LSRolesMask, FSRef *, CFURLRef *): none found (kLSApplicationNotFoundErr).
B32_THUNK(_LSGetApplicationForURL) {
    c.args.ptr(), c.args.u32(), c.args.ptr();
    if (GuestAddr out = c.args.ptr()) c.mem.write<uint32_t>(out, 0);
    c.ret(status(-10814));
}
// OSStatus LSCopyKindStringForRef(const FSRef *, CFStringRef *kind), LSCopyKindStringForURL(CFURLRef, CFStringRef *kind): the kind that the Finder
// shows for a file (iFileX's list of files found).
namespace {
void copyKind(Call &c, NSURL *file, GuestAddr out) {
    NSString *kind = nil;
    if (![file getResourceValue:&kind forKey:NSURLLocalizedTypeDescriptionKey error:nil] || !kind) return c.ret(uint32_t(int32_t(fnfErr)));
    if (out) c.mem.write<uint32_t>(out, c.rt.bridge().toGuest([kind copy]));  // the program's to release
    c.ret(0);
}
}  // namespace
B32_THUNK(_LSCopyKindStringForRef) {
    const GuestAddr ref = c.args.ptr(), out = c.args.ptr();
    char path[PATH_MAX];
    if (!ref || FSRefMakePath(reinterpret_cast<const FSRef *>(c.mem.ptr<uint8_t>(ref)), reinterpret_cast<uint8_t *>(path), sizeof path) != noErr)
        return c.ret(uint32_t(int32_t(fnfErr)));
    copyKind(c, [NSURL fileURLWithPath:@(path)], out);
}
B32_THUNK(_LSCopyKindStringForURL) {
    NSURL *file = (NSURL *)c.rt.bridge().toHost(c.args.ptr());
    copyKind(c, file, c.args.ptr());
}
// OSStatus LSCopyKindStringForMIMEType(CFStringRef, CFStringRef *kind): no kind known, as for a type with no program.
B32_THUNK(_LSCopyKindStringForMIMEType) {
    c.args.ptr();
    if (GuestAddr out = c.args.ptr()) c.mem.write<uint32_t>(out, 0);
    c.ret(status(-10814));
}
// Boolean CFPropertyListIsValid(CFPropertyListRef, CFPropertyListFormat)
B32_THUNK(_CFPropertyListIsValid) {
    id list = c.rt.bridge().toHost(c.args.ptr());
    c.ret(list && CFPropertyListIsValid((CFPropertyListRef)list, CFPropertyListFormat(c.args.u32())));
}
// OSStatus FNSubscribe(const FSRef *, FNSubscriptionUPP, void *refcon, OptionBits, FNSubscriptionRef *),
// FNSubscribeByPath(const UInt8 *, the same), FNUnsubscribe(FNSubscriptionRef), FNNotify(const FSRef *, FNMessage,
// OptionBits), FNNotifyByPath and FNNotifyAll: a subscription that is never notified.
namespace {
void subscribe(Call &c) {
    c.args.ptr(), c.args.ptr(), c.args.ptr(), c.args.u32();
    if (GuestAddr out = c.args.ptr()) c.mem.write<uint32_t>(out, c.heap.calloc(1, 4));
    c.ret(0);
}
}  // namespace
B32_THUNK(_FNSubscribe) { subscribe(c); }
B32_THUNK(_FNSubscribeByPath) { subscribe(c); }
B32_THUNK(_FNUnsubscribe) { c.ret(0); }
B32_THUNK(_FNNotify) { c.ret(0); }
B32_THUNK(_FNNotifyByPath) { c.ret(0); }
B32_THUNK(_FNNotifyAll) { c.ret(0); }
// OSStatus ReadIconFromFSRef(const FSRef *, IconFamilyHandle *): an .icns file's bytes.
B32_THUNK(_ReadIconFromFSRef) {
    GuestAddr file = c.args.ptr(), out = c.args.ptr();
    IconFamilyHandle family = nullptr;
    OSStatus err = file ? ReadIconFromFSRef(reinterpret_cast<const FSRef *>(c.mem.ptr<char>(file)), &family) : kParamErr;
    if (out) c.mem.write<uint32_t>(out, err == noErr ? takeHandle(c, reinterpret_cast<Handle>(family)) : 0);
    c.ret(status(err));
}
// OSErr ReadIconFile(const FSSpec *, IconFamilyHandle *): the same, from an FSSpec (Express Scribe).
B32_THUNK(_ReadIconFile) {
    GuestAddr spec = c.args.ptr(), out = c.args.ptr();
    IconFamilyHandle family = nullptr;
    FSRef ref;
    const std::string path = spec ? b32::appkit::specFilePath(c, spec) : std::string();
    OSStatus err = path.empty() ? OSStatus(kParamErr) : FSPathMakeRef(reinterpret_cast<const UInt8 *>(path.c_str()), &ref, nullptr);
    if (err == noErr) err = ReadIconFromFSRef(&ref, &family);
    if (out) c.mem.write<uint32_t>(out, err == noErr ? takeHandle(c, reinterpret_cast<Handle>(family)) : 0);
    c.ret(status(err));
}
// OSStatus FSNewAliasFromPath(const char *from, const char *target, OptionBits, AliasHandle *, Boolean *isDirectory).
B32_THUNK(_FSNewAliasFromPath) {
    GuestAddr from = c.args.ptr(), target = c.args.ptr();
    uint32_t flags = c.args.u32();
    GuestAddr out = c.args.ptr(), directory = c.args.ptr();
    AliasHandle alias = nullptr;
    Boolean isDirectory = false;
    OSStatus err = target ? FSNewAliasFromPath(from ? c.mem.cstr(from) : nullptr, c.mem.cstr(target), flags, &alias, &isDirectory) : kParamErr;
    if (out) c.mem.write<uint32_t>(out, err == noErr ? takeHandle(c, reinterpret_cast<Handle>(alias)) : 0);
    if (directory) c.mem.write<uint8_t>(directory, isDirectory);
    c.ret(status(err));
}
// OSErr PBGetCatalogInfoSync(FSRefParam *): FSGetCatalogInfo with its arguments in the block { ioResult 16, ref 28,
// whichInfo 32, catInfo 36, spec 52, parentRef 56, outName 68 } (Files.h, mac68k alignment).
B32_THUNK(_PBGetCatalogInfoSync) {
    GuestAddr block = c.args.ptr();
    if (!block) return c.ret(status(kParamErr));
    auto field = [&](uint32_t at) { return c.mem.read<uint32_t>(block + at); };
    uint32_t err = uint32_t(c.cpu.call(c.rt.thunks().stubFor("_FSGetCatalogInfo"),
                                       {field(28), field(32), field(36), field(68), field(52), field(56)}));
    c.mem.write<int16_t>(block + 16, int16_t(err));
    c.ret(err);
}

// --- memory and tasks ---------------------------------------------------------------------------

// Handle NewEmptyHandle(void): a handle whose master pointer is 0 until ReallocateHandle or SetHandleSize.
B32_THUNK(_NewEmptyHandle) {
    GuestAddr handle = newHandleOfSize(c, 0);
    c.mem.write<uint32_t>(handle, 0);
    c.ret(handle);
}
namespace {
// A handle given a block of `size` zeroed bytes in place of what it had, or of nothing.
void giveBlock(Call &c, GuestAddr handle, uint32_t size) {
    if (c.mem.read<uint32_t>(handle)) return setHandleSize(c, handle, size);
    c.mem.write<uint32_t>(handle, c.mem.read<uint32_t>(newHandleOfSize(c, size)));
}
}  // namespace
// void ReallocateHandle(Handle, Size): for an empty handle.
B32_THUNK(_ReallocateHandle) {
    GuestAddr handle = c.args.ptr();
    if (handle) giveBlock(c, handle, c.args.u32());
}
// OSErr PtrToXHand(const void *source, Handle destination, long size): the handle's contents replaced.
B32_THUNK(_PtrToXHand) {
    GuestAddr source = c.args.ptr(), handle = c.args.ptr();
    int32_t size = c.args.i32();
    if (!handle || size < 0) return c.ret(status(kParamErr));
    std::vector<char> bytes(source ? size_t(size) : 0);
    if (!bytes.empty()) std::memcpy(bytes.data(), c.mem.ptr<char>(source), bytes.size());
    giveBlock(c, handle, uint32_t(size));
    if (!bytes.empty()) c.mem.copyIn(c.mem.read<uint32_t>(handle), bytes.data(), bytes.size());
    c.ret(0);
}
// OSErr GetIconFamilyData(IconFamilyHandle, OSType, Handle): one element of a family, whose bytes are an .icns file's (big-
// endian: 'icns' and the size, then for each element its type, its size with these eight bytes, and the data). An empty
// handle and noIconDataAvailableErr (-2582) when it has none. wxWidgets goes on with the null family that
// IconRefToIconFamily gives here, and looks at the handles' sizes (Amaya's icons).
// The 32-bit pictures ('is32', 'il32', 'ih32', 'it32') are packed in the file: the red bytes, then the green and the blue, each in runs. A byte of 128 or more repeats the next
// one that many times less 125, and a smaller one has that many and one more bytes after it. The call gives them unpacked, four bytes a pixel with the first 0. wxWidgets
// checks that size, and Twine's alert icon was noise.
static std::vector<uint8_t> unpackedIcon(uint32_t type, const std::vector<uint8_t> &packed) {
    const size_t side = type == 'is32' ? 16 : type == 'il32' ? 32 : type == 'ih32' ? 48 : type == 'it32' ? 128 : 0, pixels = side * side;
    if (!side || packed.empty() || packed.size() == pixels * 4) return packed;
    std::vector<uint8_t> out(pixels * 4);
    size_t at = type == 'it32' ? 4 : 0;  // four zero bytes first
    for (size_t part = 1; part <= 3; part++)
        for (size_t done = 0; done < pixels && at < packed.size();) {
            const uint8_t code = packed[at++];
            const bool run = code >= 128;
            for (size_t n = run ? code - 125 : code + 1; n && done < pixels && at < packed.size(); n--) out[done++ * 4 + part] = run ? packed[at] : packed[at++];
            if (run) at++;
        }
    return out;
}
B32_THUNK(_GetIconFamilyData) {
    GuestAddr family = c.args.ptr();
    const uint32_t type = c.args.u32();
    GuestAddr handle = c.args.ptr();
    std::vector<uint8_t> found;
    if (GuestAddr data = family ? c.mem.read<uint32_t>(family) : 0) {
        auto word = [&](uint32_t at) {
            const auto *b = c.mem.ptr<uint8_t>(data + at);
            return uint32_t(b[0]) << 24 | uint32_t(b[1]) << 16 | uint32_t(b[2]) << 8 | b[3];
        };
        const uint32_t total = std::min(word(4), uint32_t(16) << 20);
        for (uint32_t at = 8; at + 8 <= total;) {
            const uint32_t size = word(at + 4);
            if (size < 8 || size > total - at) break;
            if (word(at) == type) {
                const auto *bytes = c.mem.ptr<uint8_t>(data + at + 8);
                found.assign(bytes, bytes + size - 8);
                break;
            }
            at += size;
        }
    }
    found = unpackedIcon(type, found);
    if (handle) {
        giveBlock(c, handle, uint32_t(found.size()));
        if (!found.empty()) c.mem.copyIn(c.mem.read<uint32_t>(handle), found.data(), found.size());
    }
    c.ret(found.empty() ? status(-2582) : 0);
}
// StringPtr LMGetCurApName(void): the program's name, at most 31 characters (Audio Overload's Open button, for its panel).
B32_THUNK(_LMGetCurApName) {
    static const GuestAddr name = [&] {
        NSString *title = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleName"] ?: NSProcessInfo.processInfo.processName;
        NSData *text = [title dataUsingEncoding:NSMacOSRomanStringEncoding allowLossyConversion:YES];
        const uint8_t length = uint8_t(std::min<NSUInteger>(text.length, 31));
        const GuestAddr at = c.heap.calloc(1, 32);
        c.mem.write<uint8_t>(at, length);
        c.mem.copyIn(at + 1, text.bytes, length);
        return at;
    }();
    c.ret(name);
}
// GrowZoneUPP GetGrowZone(void): none is installed.
B32_THUNK(_GetGrowZone) { c.ret(0); }
// long TempFreeMem(void): 256 MB, as a program of the time would hear on a large Mac.
B32_THUNK(_TempFreeMem) { c.ret(256u << 20); }
B32_THUNK(_MPProcessorsScheduled) { c.ret(uint32_t(c.cpu.call(c.rt.thunks().stubFor("_MPProcessors"), {}))); }
// UInt8 BitAndAtomic8(UInt32 mask, UInt8 *value) and BitOrAtomic8, BitXorAtomic8 (DriverSynchronization.h): the value before.
B32_THUNK(_BitAndAtomic8) {
    uint8_t mask = uint8_t(c.args.u32());
    c.ret(__atomic_fetch_and(c.mem.ptr<uint8_t>(c.args.ptr()), mask, __ATOMIC_SEQ_CST));
}
B32_THUNK(_BitOrAtomic8) {
    uint8_t mask = uint8_t(c.args.u32());
    c.ret(__atomic_fetch_or(c.mem.ptr<uint8_t>(c.args.ptr()), mask, __ATOMIC_SEQ_CST));
}
B32_THUNK(_BitXorAtomic8) {
    uint8_t mask = uint8_t(c.args.u32());
    c.ret(__atomic_fetch_xor(c.mem.ptr<uint8_t>(c.args.ptr()), mask, __ATOMIC_SEQ_CST));
}
B32_THUNK(_malloc_default_purgeable_zone) { c.ret(uint32_t(c.cpu.call(c.rt.thunks().stubFor("_malloc_default_zone"), {}))); }

// --- text encodings and text breaks -------------------------------------------------------------

// TextEncodingFormat GetTextEncodingFormat(TextEncoding): bits 26 to 29 of the packed value (TextCommon.h).
B32_THUNK(_GetTextEncodingFormat) { c.ret(c.args.u32() >> 26 & 0xF); }
// OSStatus RevertTextEncodingToScriptInfo(TextEncoding, ScriptCode *, LangCode *, Str255 font): the Mac encodings below
// 0x20 have their script's number. kTextUnsupportedEncodingErr (-8738) for others.
B32_THUNK(_RevertTextEncodingToScriptInfo) {
    uint32_t base = c.args.u32() & 0xffff;
    GuestAddr script = c.args.ptr(), language = c.args.ptr(), font = c.args.ptr();
    if (base > 0x20) return c.ret(status(-8738));
    if (script) c.mem.write<int16_t>(script, int16_t(base));
    if (language) c.mem.write<int16_t>(language, 0);
    if (font) c.mem.write<uint8_t>(font, 0);
    c.ret(0);
}
B32_THUNK(_TECCountAvailableTextEncodings) {
    if (GuestAddr out = c.args.ptr()) c.mem.write<uint32_t>(out, 0);
    c.ret(0);
}
// OSStatus UCCreateTextBreakLocator(LocaleRef, LocaleOperationVariant, UCTextBreakType, TextBreakLocatorRef *),
// UCDisposeTextBreakLocator(TextBreakLocatorRef *) and UCFindTextBreak(TextBreakLocatorRef, UCTextBreakType,
// UCTextBreakOptions, const UniChar *text, UniCharCount, UniCharArrayOffset start, UniCharArrayOffset *out): the next
// break after `start` (kUCTextBreakGoBackwardsMask, 2: the last one before it), of characters (1), clusters (4), words
// (0x10) or lines (0x40).
B32_THUNK(_UCCreateTextBreakLocator) {
    c.args.ptr(), c.args.u32(), c.args.u32();
    if (GuestAddr out = c.args.ptr()) c.mem.write<uint32_t>(out, c.heap.calloc(1, 4));
    c.ret(0);
}
B32_THUNK(_UCDisposeTextBreakLocator) {
    if (GuestAddr slot = c.args.ptr()) c.mem.write<uint32_t>(slot, 0);
    c.ret(0);
}
B32_THUNK(_UCFindTextBreak) {
    c.args.ptr();
    uint32_t type = c.args.u32(), options = c.args.u32();
    GuestAddr text = c.args.ptr();
    uint32_t length = c.args.u32(), start = c.args.u32();
    GuestAddr out = c.args.ptr();
    if (!text || start > length) return c.ret(status(kParamErr));
    std::vector<uint16_t> units = c.mem.readArray<uint16_t>(text, length);
    NSString *string = [NSString stringWithCharacters:units.data() length:length];
    bool back = options & 2;
    uint32_t at = back ? 0 : length;
    if (type & 0x50) {
        CFStringTokenizerRef tokens = CFStringTokenizerCreate(nullptr, (CFStringRef)string, CFRangeMake(0, length),
                                                              type & 0x40 ? kCFStringTokenizerUnitLineBreak : kCFStringTokenizerUnitWordBoundary, nullptr);
        while (CFStringTokenizerAdvanceToNextToken(tokens) != kCFStringTokenizerTokenNone) {
            CFRange r = CFStringTokenizerGetCurrentTokenRange(tokens);
            for (uint32_t edge : {uint32_t(r.location), uint32_t(r.location + r.length)}) {
                if (back && edge < start) at = std::max(at, edge);
                if (!back && edge > start) at = std::min(at, edge);
            }
        }
        CFRelease(tokens);
    } else if (back ? start > 0 : start < length) {
        NSRange r = [string rangeOfComposedCharacterSequenceAtIndex:back ? start - 1 : start];
        at = uint32_t(back ? r.location : NSMaxRange(r));
    }
    if (out) c.mem.write<uint32_t>(out, at);
    c.ret(0);
}

// --- the look of controls and windows -----------------------------------------------------------

B32_THUNK(_GetThemeMenuBarHeight) {
    if (GuestAddr out = c.args.ptr()) c.mem.write<int16_t>(out, 22);
    c.ret(0);
}
// The text of the theme calls: a CFString in the theme's font of a HIThemeTextInfo { version 0, state 4, fontID (a
// UInt16) 8, horizontal flush 10, vertical flush 11, options 12, truncation 13, most lines 14 (a UInt32 at 16) }.
namespace {
NSAttributedString *themeText(Call &c, id text, GuestAddr info) {
    static const double sizes[] = {13, 11, 11, 13, 13, 11, 11, 11, 9, 13, 13, 13};  // by ThemeFontID, as themeFontSize
    uint16_t font = info ? c.mem.read<uint16_t>(info + 8) : 0;
    double size = font < std::size(sizes) ? sizes[font] : 13;
    bool bold = font == 2 || font == 4;
    NSString *string = [text isKindOfClass:NSString.class] ? (NSString *)text : @"";
    NSMutableParagraphStyle *style = [[[NSMutableParagraphStyle alloc] init] autorelease];
    // HIThemeTextInfo { UInt32 version, state; UInt16 font; UInt32 horizontal, vertical, options, ... }, packed to two bytes
    uint32_t flush = info ? c.mem.read<uint32_t>(info + 10) : 0;
    style.alignment = flush == 1 ? NSTextAlignmentCenter : flush == 2 ? NSTextAlignmentRight : NSTextAlignmentLeft;
    // An attributed string keeps its font and colour (the buttons of REALbasic's appearance plug-in: DayCalc).
    if ([text isKindOfClass:NSAttributedString.class]) {
        NSMutableAttributedString *given = [[(NSAttributedString *)text mutableCopy] autorelease];
        [given addAttribute:NSParagraphStyleAttributeName value:style range:NSMakeRange(0, given.length)];
        return given;
    }
    return [[[NSAttributedString alloc] initWithString:string attributes:@{
        NSFontAttributeName : bold ? [NSFont boldSystemFontOfSize:size] : [NSFont systemFontOfSize:size],
        NSForegroundColorAttributeName : NSColor.blackColor, NSParagraphStyleAttributeName : style
    }] autorelease];
}
}  // namespace
// OSStatus HIThemeGetTextDimensions(CFTypeRef, CGFloat width, HIThemeTextInfo *, CGFloat *width, *height, *baseline):
// with a width of 0 the text is on one line.
B32_THUNK(_HIThemeGetTextDimensions) {
    id text = ref<id>(c);
    double limit = c.args.f32();
    NSAttributedString *string = themeText(c, text, c.args.ptr());
    GuestAddr width = c.args.ptr(), height = c.args.ptr(), baseline = c.args.ptr();
    NSRect box = [string boundingRectWithSize:NSMakeSize(limit > 0 ? limit : 1e6, 1e6)
                                      options:NSStringDrawingUsesLineFragmentOrigin];
    NSFont *font = string.length ? [string attribute:NSFontAttributeName atIndex:0 effectiveRange:nil] : nil;
    writeFloats(c, width, {std::ceil(box.size.width)});
    writeFloats(c, height, {std::ceil(box.size.height)});
    writeFloats(c, baseline, {std::ceil(-font.descender)});
    c.ret(0);
}
// OSStatus HIThemeDrawTextBox(CFTypeRef, const HIRect *, HIThemeTextInfo *, CGContextRef, HIThemeOrientation): with the
// normal orientation (0) the context's y runs down.
B32_THUNK(_HIThemeDrawTextBox) {
    id text = ref<id>(c);
    GuestAddr rect = c.args.ptr(), info = c.args.ptr();
    auto context = ref<CGContextRef>(c);
    bool flipped = c.args.u32() == 0;
    if (!rect || !context) return c.ret(status(kParamErr));
    NSAttributedString *string = themeText(c, text, info);
    std::vector<float> r = c.mem.readArray<float>(rect, 4);
    NSRect box = NSMakeRect(r[0], r[1], r[2], r[3]);
    double height = [string boundingRectWithSize:NSMakeSize(r[2], 1e6) options:NSStringDrawingUsesLineFragmentOrigin].size.height;
    uint32_t vertical = info ? c.mem.read<uint32_t>(info + 14) : 0;  // top 0, center 1, bottom 2
    double spare = std::max(0.0, box.size.height - height), above = vertical == 1 ? spare / 2 : vertical == 2 ? spare : 0;
    if (flipped) box.origin.y += above;
    else box.size.height -= above;
    [NSGraphicsContext saveGraphicsState];
    NSGraphicsContext.currentContext = [NSGraphicsContext graphicsContextWithCGContext:context flipped:flipped];
    [string drawWithRect:box options:NSStringDrawingUsesLineFragmentOrigin];
    [NSGraphicsContext restoreGraphicsState];
    c.ret(0);
}
// Lines and arrows of the theme that are not drawn here.
B32_THUNK(_HIThemeDrawPaneSplitter) { c.ret(0); }
B32_THUNK(_HIThemeDrawSeparator) { c.ret(0); }
B32_THUNK(_HIThemeDrawPopupArrow) { c.ret(0); }
// OSStatus HICreateTransformedCGImage(CGImageRef, OptionBits, CGImageRef *): the image as it is, for a disabled or
// selected look.
B32_THUNK(_HICreateTransformedCGImage) {
    auto image = ref<CGImageRef>(c);
    c.args.u32();
    GuestAddr out = c.args.ptr();
    if (out) c.mem.write<uint32_t>(out, image ? guest(c, CGImageRetain(image)) : 0);
    c.ret(image ? 0 : status(kParamErr));
}

// --- QuickDraw and color matching ---------------------------------------------------------------

// CQDProcsPtr GetPortGrafProcs(CGrafPtr) and void SetPortGrafProcs(CGrafPtr, CQDProcsPtr): the standard drawing (0).
B32_THUNK(_GetPortGrafProcs) { c.ret(0); }
B32_THUNK(_SetPortGrafProcs) {}
B32_THUNK(_QDAddRectToDirtyRegion) { c.ret(0); }
B32_THUNK(_QDAddRegionToDirtyRegion) { c.ret(0); }  // OSStatus (CGrafPtr, RgnHandle), the same (Qt 3: Mnemosyne)
B32_THUNK(_QDUnregisterNamedPixMapCursor) { c.ret(0); }
#if defined(B32_GUEST_I386)
// OSErr QTNewGWorld(GWorldPtr *, OSType pixelFormat, const Rect *, CTabHandle, GDHandle, GWorldFlags): NewGWorld with a
// pixel format where NewGWorld has a depth, 32 for the formats of four letters.
B32_THUNK(_QTNewGWorld) {
    GuestAddr out = c.args.ptr();
    uint32_t format = c.args.u32();
    GuestAddr bounds = c.args.ptr(), colors = c.args.ptr(), device = c.args.ptr();
    uint32_t flags = c.args.u32();
    uint32_t depth = format <= 40 ? (format > 32 ? format - 32 : format) : 32;
    c.ret(uint32_t(c.cpu.call(c.rt.thunks().stubFor("_NewGWorld"), {out, depth, bounds, colors, device, flags})));
}
#endif
// CMError NCWNewColorWorld(CMWorldRef *, CMProfileRef, CMProfileRef): cmProfileError (-170), so the program draws its
// colors unmatched. CWMatchBitmap leaves the picture as it is.
B32_THUNK(_NCWNewColorWorld) {
    if (GuestAddr out = c.args.ptr()) c.mem.write<uint32_t>(out, 0);
    c.ret(status(-170));
}
B32_THUNK(_CWMatchBitmap) { c.ret(0); }
// CMError CMGetProfileHeader(CMProfileRef, CMAppleProfileHeader *): cmProfileError, the 128 bytes 0.
B32_THUNK(_CMGetProfileHeader) {
    c.args.ptr();
    if (GuestAddr out = c.args.ptr())
        for (uint32_t i = 0; i < 128; i += 4) c.mem.write<uint32_t>(out + i, 0);
    c.ret(status(-170));
}

// --- QuickTime ----------------------------------------------------------------------------------

B32_THUNK(_MCSetClip) { c.ret(0); }
B32_THUNK(_MCIsPlayerEvent) { c.ret(0); }
B32_THUNK(_MCGetVisible) { c.ret(1); }
B32_THUNK(_MCSetVisible) { c.ret(0); }
B32_THUNK(_MCActivate) { c.ret(0); }
B32_THUNK(_QTVRGetQTVRTrack) { c.ret(0); }
B32_THUNK(_SGDisposeChannel) { c.ret(0); }
// The Sequence Grabber's calls, which record from a camera. OpenDefaultComponent and its like give no such component, so
// each answers badComponentInstance, as QuickTime does for a component that is not open (Fun Booth calls
// SGGetChannelDeviceList all the same, and Flash's players import most of them).
#define B32_NO_GRABBER(name) B32_THUNK(name) { c.ret(0x80008001u); }
B32_NO_GRABBER(_SGInitialize)
B32_NO_GRABBER(_SGNewChannel)
B32_NO_GRABBER(_SGSetChannelUsage)
B32_NO_GRABBER(_SGIdle)
B32_NO_GRABBER(_SGStartRecord)
B32_NO_GRABBER(_SGSetChannelBounds)
B32_NO_GRABBER(_SGSetGWorld)
B32_NO_GRABBER(_SGGetChannelSampleDescription)
B32_NO_GRABBER(_SGSetDataRef)
B32_NO_GRABBER(_SGSetDataProc)
B32_NO_GRABBER(_SGGetVideoDigitizerComponent)
B32_NO_GRABBER(_SGPrepare)
B32_NO_GRABBER(_SGGetSrcVideoBounds)
B32_NO_GRABBER(_SGSetChannelDevice)
B32_NO_GRABBER(_SGSetChannelDeviceInput)
B32_NO_GRABBER(_SGDisposeDeviceList)
B32_NO_GRABBER(_SGGetChannelDeviceList)
B32_NO_GRABBER(_SGPause)
B32_NO_GRABBER(_SGSetFrameRate)
B32_NO_GRABBER(_SGStop)
B32_NO_GRABBER(_SGSetChannelRefCon)
B32_NO_GRABBER(_SGSetVideoDigitizerComponent)
B32_NO_GRABBER(_SGSetSoundInputParameters)
B32_NO_GRABBER(_SGGetSoundInputDriver)
B32_NO_GRABBER(_SGSetDataOutput)
B32_NO_GRABBER(_SGSetSoundInputRate)
B32_NO_GRABBER(_SGGetChannelDeviceAndInputNames)
B32_NO_GRABBER(_SGGetChannelSettings)
B32_NO_GRABBER(_SGGetChannelTimeScale)
B32_NO_GRABBER(_SGSetChannelSettings)
B32_NO_GRABBER(_SGSoundInputDriverChanged)
B32_NO_GRABBER(_SGStartPreview)
B32_NO_GRABBER(_SGSettingsDialog)
B32_NO_GRABBER(_SGGetChannelRefCon)
B32_NO_GRABBER(_SGGetChannelUsage)
B32_NO_GRABBER(_SGGetIndChannel)
B32_NO_GRABBER(_SGGetSettings)
B32_NO_GRABBER(_SGGetVideoCompressorType)
B32_NO_GRABBER(_SGSetChannelPlayFlags)
B32_NO_GRABBER(_SGGetChannelBounds)
B32_NO_GRABBER(_SGGetChannelPlayFlags)
B32_NO_GRABBER(_SGGetPause)
B32_NO_GRABBER(_SGGetTimeBase)
B32_NO_GRABBER(_SGSetMaximumRecordTime)
B32_NO_GRABBER(_SGSetVideoCompressorType)
B32_NO_GRABBER(_SGDisposeOutput)
B32_NO_GRABBER(_SGGetDataRef)
B32_NO_GRABBER(_SGGetMovie)
B32_NO_GRABBER(_SGGetVideoCompressor)
B32_NO_GRABBER(_SGGrabPict)
B32_NO_GRABBER(_SGNewOutput)
B32_NO_GRABBER(_SGSetChannelOutput)
B32_NO_GRABBER(_SGSetOutputMaximumOffset)
B32_NO_GRABBER(_SGSetOutputNextOutput)
B32_NO_GRABBER(_SGSetSettings)
B32_NO_GRABBER(_SGChangedSource)
B32_NO_GRABBER(_SGGetChannelTimeBase)
B32_NO_GRABBER(_SGRelease)
B32_NO_GRABBER(_SGSetChannelSettingsStateChanging)
B32_NO_GRABBER(_SGSetChannelVolume)
B32_NO_GRABBER(_SGSetSoundInputDriver)
B32_NO_GRABBER(_SGSetUseScreenBuffer)
B32_NO_GRABBER(_SGUpdate)
B32_NO_GRABBER(_SGVideoDigitizerChanged)
#undef B32_NO_GRABBER
// long CountComponents(ComponentDescription *): none.
// void GetMovieSelection(Movie, TimeValue *start, TimeValue *duration): nothing is selected.
B32_THUNK(_GetMovieSelection) {
    c.args.ptr();
    for (int i = 0; i < 2; i++)
        if (GuestAddr out = c.args.ptr()) c.mem.write<int32_t>(out, 0);
}
// long GetMovieTrackCount(Movie): the one track GetMovieIndTrack gives, or none.
B32_THUNK(_GetMovieTrackCount) {
    GuestAddr movie = c.args.ptr();
    c.ret(c.cpu.call(c.rt.thunks().stubFor("_GetMovieIndTrack"), {movie, 1}) ? 1 : 0);
}
// TimeValue MCGetCurrentTime(MovieController, TimeScale *).
B32_THUNK(_MCGetCurrentTime) {
    GuestAddr controller = c.args.ptr(), scale = c.args.ptr();
    GuestAddr movie = GuestAddr(c.cpu.call(c.rt.thunks().stubFor("_MCGetIndMovie"), {controller, 0}));
    if (scale) c.mem.write<uint32_t>(scale, movie ? uint32_t(c.cpu.call(c.rt.thunks().stubFor("_GetMovieTimeScale"), {movie})) : 600);
    c.ret(movie ? uint32_t(c.cpu.call(c.rt.thunks().stubFor("_GetMovieTime"), {movie, 0})) : 0);
}
// OSErr GetQuickTimePreference(OSType, QTAtomContainer *): none is set (paramErr).
B32_THUNK(_GetQuickTimePreference) {
    c.args.u32();
    if (GuestAddr out = c.args.ptr()) c.mem.write<uint32_t>(out, 0);
    c.ret(status(kParamErr));
}
B32_THUNK(_QTDisposeAtomContainer) { c.ret(0); }

// --- scripting ----------------------------------------------------------------------------------

// OSErr AESetObjectCallbacks(seven procedures) and AEInstallObjectAccessor(...): noErr. No script reaches the program.
B32_THUNK(_AESetObjectCallbacks) { c.ret(0); }
B32_THUNK(_AEInstallObjectAccessor) { c.ret(0); }

// --- system services ----------------------------------------------------------------------------

// OSStatus SecKeychainGetUserInteractionAllowed(Boolean *) and SecKeychainSetUserInteractionAllowed(Boolean): the
// Mac's setting is read as on, and stays as it was.
B32_THUNK(_SecKeychainGetUserInteractionAllowed) {
    if (GuestAddr out = c.args.ptr()) c.mem.write<uint8_t>(out, 1);
    c.ret(0);
}
B32_THUNK(_SecKeychainSetUserInteractionAllowed) { c.ret(0); }
// CFRunLoopSourceRef IOPSNotificationCreateRunLoopSource(callback, void *): a source that never fires.
B32_THUNK(_IOPSNotificationCreateRunLoopSource) {
    CFRunLoopSourceContext context = {};
    context.perform = [](void *) {};
    c.ret(guest(c, CFRunLoopSourceCreate(nullptr, 0, &context)));
}
// kern_return_t IOFramebufferOpen(...): kIOReturnError, so gamma tables and screens are left alone.
B32_THUNK(_IOFramebufferOpen) { c.ret(0xE00002BCu); }
B32_THUNK(_IOPMSleepEnabled) { c.ret(1); }
// CFMessagePortRef CFMessagePortCreateLocal(CFAllocatorRef, CFStringRef name, callback, context, Boolean *): NULL, which
// a program also gets when the name is in use. Another program reaches this one through it.
B32_THUNK(_CFMessagePortCreateLocal) { c.ret(0); }
// int DNSServiceRefSockFD(DNSServiceRef): no Bonjour here (DNSServiceBrowse).
B32_THUNK(_DNSServiceRefSockFD) { c.ret(status(-1)); }
// OSStatus PMPrinterCopyDescriptionURL(PMPrinter, CFStringRef, CFURLRef *): kPMInvalidPrinter (-30870).
B32_THUNK(_PMPrinterCopyDescriptionURL) {
    c.args.ptr(), c.args.ptr();
    if (GuestAddr out = c.args.ptr()) c.mem.write<uint32_t>(out, 0);
    c.ret(status(-30870));
}

// --- libc ---------------------------------------------------------------------------------------

// int sigaddset(sigset_t *, int), sigdelset and sigismember: a sigset_t is a word, bit n - 1 for signal n.
B32_THUNK(_sigaddset) {
    GuestAddr set = c.args.ptr();
    c.mem.write<uint32_t>(set, c.mem.read<uint32_t>(set) | 1u << ((c.args.u32() - 1) & 31));
    c.ret(0);
}
B32_THUNK(_sigdelset) {
    GuestAddr set = c.args.ptr();
    c.mem.write<uint32_t>(set, c.mem.read<uint32_t>(set) & ~(1u << ((c.args.u32() - 1) & 31)));
    c.ret(0);
}
B32_THUNK(_towlower_l) { c.ret(uint32_t(towlower(wint_t(c.args.u32())))); }
B32_THUNK(_towupper_l) { c.ret(uint32_t(towupper(wint_t(c.args.u32())))); }
B32_THUNK(_getlogin_r) {
    GuestAddr out = c.args.ptr();
    uint32_t size = c.args.u32();
    std::string name = NSUserName().UTF8String ?: "";
    if (!out || size <= name.size()) return c.ret(ERANGE);
    c.mem.copyIn(out, name.c_str(), name.size() + 1);
    c.ret(0);
}
// The group file is not read: getgrent ends at once.
B32_THUNK(_getgrent) { c.ret(0); }
B32_THUNK(_setgrent) { c.ret(1); }
B32_THUNK(_endgrent) {}
// long fpathconf(int, int) and pathconf(const char *, int); int chown(const char *, uid_t, gid_t); int chflags(const
// char *, u_int); char *tempnam(const char *folder, const char *prefix); char *strndup(const char *, size_t).
namespace {
void answer(Call &c, long value) {
    if (value < 0) setGuestErrno(c, errno);
    c.ret(uint32_t(value));
}
GuestAddr newString(Call &c, const std::string &text) {
    GuestAddr copy = c.heap.calloc(1, uint32_t(text.size()) + 1);
    c.mem.copyIn(copy, text.data(), text.size());
    return copy;
}
}  // namespace
B32_THUNK(_fpathconf) {
    int fd = c.args.i32();
    answer(c, ::fpathconf(fd, c.args.i32()));
}
B32_THUNK(_chown) {
    const char *path = c.mem.cstr(c.args.ptr());
    uint32_t user = c.args.u32();
    answer(c, ::chown(path, user, c.args.u32()));
}
B32_THUNK(_chflags) {
    const char *path = c.mem.cstr(c.args.ptr());
    answer(c, ::chflags(path, c.args.u32()));
}
B32_THUNK(_tempnam) {
    GuestAddr folder = c.args.ptr(), prefix = c.args.ptr();
    char *name = ::tempnam(folder ? c.mem.cstr(folder) : nullptr, prefix ? c.mem.cstr(prefix) : nullptr);
    c.ret(name ? newString(c, name) : 0);
    std::free(name);
}
B32_THUNK(_strndup) {
    const char *text = c.mem.cstr(c.args.ptr());
    c.ret(newString(c, std::string(text, strnlen(text, c.args.u32()))));
}
// int pselect(int, fd_set *, fd_set *, fd_set *, const struct timespec *, const sigset_t *): the mask is not used.
B32_THUNK(_pselect) {
    int n = c.args.i32();
    fd_set *sets[3];
    for (fd_set *&set : sets) {
        GuestAddr at = c.args.ptr();
        set = at ? reinterpret_cast<fd_set *>(c.mem.ptr<char>(at)) : nullptr;
    }
    GuestAddr wait = c.args.ptr();
    struct timespec limit = {};
    if (wait) limit.tv_sec = c.mem.read<int32_t>(wait), limit.tv_nsec = c.mem.read<int32_t>(wait + 4);
    answer(c, ::pselect(n, sets[0], sets[1], sets[2], wait ? &limit : nullptr, nullptr));
}

// --- a second round: what the 37 programs still stopped at (26 December 2026) ----------------------

namespace {
uint32_t other(Call &c, const char *symbol, std::initializer_list<uint32_t> args) {
    return uint32_t(c.cpu.call(c.rt.thunks().stubFor(symbol), args));
}
const CFunction kMoreText[] = {{"CTFontCopyDefaultCascadeListForLanguages", "o:oo"}};
B32_C_FUNCTIONS(kMoreText, applicationServices);
}  // namespace

// CGRect CTFontGetBoundingBox(CTFontRef) and CGFloat CTFontGetSlantAngle(CTFontRef).
B32_THUNK(_CTFontGetBoundingBox) {
    StructResult out(c, 16);
    CGRect box = CTFontGetBoundingBox(ref<CTFontRef>(c));
    writeFloats(c, out, {box.origin.x, box.origin.y, box.size.width, box.size.height});
}
B32_THUNK(_CTFontGetSlantAngle) { c.retF32(float(CTFontGetSlantAngle(ref<CTFontRef>(c)))); }
// void CFAttributedStringReplaceString(CFMutableAttributedStringRef, CFRange, CFStringRef).
B32_THUNK(_CFAttributedStringReplaceString) {
    auto string = ref<CFMutableAttributedStringRef>(c);
    CFIndex location = c.args.i32(), length = c.args.i32();
    auto text = ref<CFStringRef>(c);
    if (string && text) CFAttributedStringReplaceString(string, CFRangeMake(location, length), text);
}
// CFArrayRef CFStringCreateArrayWithFindResults(allocator, string, find, CFRange, flags): pointers to CFRanges, in one
// block that is never freed.
B32_THUNK(_CFStringCreateArrayWithFindResults) {
    c.args.ptr();
    auto string = ref<CFStringRef>(c), find = ref<CFStringRef>(c);
    CFIndex location = c.args.i32(), length = c.args.i32();
    CFStringCompareFlags flags = c.args.u32();
    CFArrayRef found = string && find ? CFStringCreateArrayWithFindResults(nullptr, string, find, CFRangeMake(location, length), flags) : nullptr;
    if (!found) return c.ret(0);
    CFIndex count = CFArrayGetCount(found);
    GuestAddr ranges = c.heap.calloc(uint32_t(count), 8), pointers = c.heap.calloc(uint32_t(count), 4);
    for (CFIndex i = 0; i < count; i++) {
        const auto *range = static_cast<const CFRange *>(CFArrayGetValueAtIndex(found, i));
        c.mem.write<int32_t>(ranges + uint32_t(i) * 8, int32_t(range->location));
        c.mem.write<int32_t>(ranges + uint32_t(i) * 8 + 4, int32_t(range->length));
        c.mem.write<uint32_t>(pointers + uint32_t(i) * 4, ranges + uint32_t(i) * 8);
    }
    CFRelease(found);
    uint32_t array = other(c, "_CFArrayCreate", {0, pointers, uint32_t(count), 0});
    c.heap.free(pointers);
    c.ret(array);
}
// CFPropertyListRef CFPropertyListCreateFromStream(allocator, CFReadStreamRef, CFIndex length, CFOptionFlags,
// CFPropertyListFormat *, CFStringRef *error).
B32_THUNK(_CFPropertyListCreateFromStream) {
    c.args.ptr();
    auto stream = ref<CFReadStreamRef>(c);
    CFIndex length = c.args.i32();
    CFOptionFlags options = c.args.u32();
    GuestAddr formatOut = c.args.ptr(), errorOut = c.args.ptr();
    CFPropertyListFormat format = kCFPropertyListXMLFormat_v1_0;
    CFErrorRef error = nullptr;
    CFPropertyListRef list = stream ? CFPropertyListCreateWithStream(nullptr, stream, length, options, &format, &error) : nullptr;
    if (formatOut) c.mem.write<uint32_t>(formatOut, uint32_t(format));
    if (errorOut) c.mem.write<uint32_t>(errorOut, error ? guest(c, CFErrorCopyDescription(error)) : 0);
    if (error) CFRelease(error);
    c.ret(guest(c, list));
}
// CoreFoundation's private helpers, called by libraries built from its sources: CFRange __CFRangeMake(CFIndex, CFIndex)
// and void *_CFGetTSD(uint32_t slot), nothing kept.
B32_THUNK(___CFRangeMake) {
    uint32_t location = c.args.u32(), length = c.args.u32();
    c.ret64(uint64_t(location) | (uint64_t(length) << 32));
}
B32_THUNK(__CFGetTSD) { c.ret(0); }
// CFIndex CFGetRetainCount(CFTypeRef): of a window, control, menu or toolbar item 1, as none is counted here (wxWidgets
// 2.8's toolbars, in pgAdmin III and Aria Maestosa).
B32_THUNK(_CFGetRetainCount) {
    GuestAddr object = c.args.ptr();
    if (!object || isCarbonObject(object)) return c.ret(object ? 1 : 0);
    CFTypeRef host = (CFTypeRef)c.rt.bridge().toHost(object);
    c.ret(host ? uint32_t(CFGetRetainCount(host)) : 0);
}
// Boolean CFNetServiceSetClient(service, callback, context): a callback of Bridge32's, which does nothing. CFNetwork
// crashes in CFNetServiceScheduleWithRunLoop for a service with none (XBMC).
B32_THUNK(_CFNetServiceSetClient) {
    auto service = ref<CFNetServiceRef>(c);
    CFNetServiceClientContext context = {};
    c.ret(service && CFNetServiceSetClient(service, [](CFNetServiceRef, CFStreamError *, void *) {}, &context) ? 1 : 0);
}
B32_THUNK(_CFNetServiceScheduleWithRunLoop) {
    auto service = ref<CFNetServiceRef>(c);
    auto loop = ref<CFRunLoopRef>(c);
    auto mode = ref<CFStringRef>(c);
    if (service && loop && mode) CFNetServiceScheduleWithRunLoop(service, loop, mode);
}
B32_THUNK(_CFNetServiceUnscheduleFromRunLoop) {
    auto service = ref<CFNetServiceRef>(c);
    auto loop = ref<CFRunLoopRef>(c);
    auto mode = ref<CFStringRef>(c);
    if (service && loop && mode) CFNetServiceUnscheduleFromRunLoop(service, loop, mode);
}
B32_THUNK(_CFNetServiceCancel) {
    if (auto service = ref<CFNetServiceRef>(c)) CFNetServiceCancel(service);
}
// Boolean CFNetServiceRegisterWithOptions(service, CFOptionFlags, CFStreamError *): the program is not announced on the
// local network.
B32_THUNK(_CFNetServiceRegisterWithOptions) {
    c.args.ptr();
    c.args.u32();
    if (GuestAddr error = c.args.ptr()) c.mem.write<uint64_t>(error, 0);
    c.ret(0);
}

// CGDataProviderRef CGDataProviderCreateDirectAccess(void *info, size_t size, const callbacks *): the bytes copied at
// once. The callbacks are { getBytePointer, releaseBytePointer, getBytes(info, buffer, offset, count), releaseProvider }.
B32_THUNK(_CGDataProviderCreateDirectAccess) {
    GuestAddr info = c.args.ptr();
    uint32_t size = c.args.u32();
    GuestAddr callbacks = c.args.ptr();
    if (!callbacks) return c.ret(0);
    GuestAddr get = c.mem.read<uint32_t>(callbacks), release = c.mem.read<uint32_t>(callbacks + 4),
              copy = c.mem.read<uint32_t>(callbacks + 8), done = c.mem.read<uint32_t>(callbacks + 12);
    if (GuestAddr bytes = get ? GuestAddr(c.cpu.call(get, {info})) : 0) return c.ret(guest(c, b32::directProvider(c, info, bytes, size, release, done)));
    NSMutableData *data = [NSMutableData dataWithLength:size];
    if (copy) {
        GuestAddr buffer = c.heap.calloc(1, size);
        c.cpu.call(copy, {info, buffer, 0, size});
        std::memcpy(data.mutableBytes, c.mem.ptr<char>(buffer), size);
        c.heap.free(buffer);
    }
    if (done) c.cpu.call(done, {info});
    c.ret(guest(c, CGDataProviderCreateWithCFData((__bridge CFDataRef)data)));
}
// CGDataProviderRef CGDataProviderCreateDirect(void *info, off_t size, const CGDataProviderDirectCallbacks *) (10.5): the
// callbacks { version, getBytePointer, releaseBytePointer, getBytesAtPosition, releaseInfo }, the position an off_t (two
// words). The memory that getBytePointer gives is used as it is (directProvider), and a provider without it is read whole at once.
B32_THUNK(_CGDataProviderCreateDirect) {
    GuestAddr info = c.args.ptr();
    uint32_t size = uint32_t(c.args.u64());
    GuestAddr callbacks = c.args.ptr();
    if (!callbacks) return c.ret(0);
    GuestAddr get = c.mem.read<uint32_t>(callbacks + 4), release = c.mem.read<uint32_t>(callbacks + 8),
              copy = c.mem.read<uint32_t>(callbacks + 12), done = c.mem.read<uint32_t>(callbacks + 16);
    if (GuestAddr bytes = get ? GuestAddr(c.cpu.call(get, {info})) : 0) return c.ret(guest(c, b32::directProvider(c, info, bytes, size, release, done)));
    NSMutableData *data = [NSMutableData dataWithLength:size];
    if (copy) {
        GuestAddr buffer = c.heap.calloc(1, size);
        c.cpu.call(copy, {info, buffer, 0, 0, size});
        std::memcpy(data.mutableBytes, c.mem.ptr<char>(buffer), size);
        c.heap.free(buffer);
    }
    if (done) c.cpu.call(done, {info});
    c.ret(guest(c, CGDataProviderCreateWithCFData((__bridge CFDataRef)data)));
}
// OSStatus CreateCGImageFromPixMaps(PixMapHandle image, PixMapHandle mask, CGImageRef *): 32-bit pixels, opaque.
B32_THUNK(_CreateCGImageFromPixMaps) {
    GuestAddr handle = c.args.ptr();
    c.args.ptr();
    GuestAddr out = c.args.ptr(), map = handle ? c.mem.read<uint32_t>(handle) : 0;
    if (!map || !out) return c.ret(status(kParamErr));
    size_t rowBytes = c.mem.read<uint16_t>(map + 4) & 0x3fff;
    int top = c.mem.read<int16_t>(map + 6), left = c.mem.read<int16_t>(map + 8), bottom = c.mem.read<int16_t>(map + 10),
        right = c.mem.read<int16_t>(map + 12);
    GuestAddr pixels = pixelsOf(c.mem, map);
    if (c.mem.read<uint16_t>(map + 32) != 32 || !pixels || bottom <= top || right <= left) return c.ret(status(kParamErr));
    NSData *data = [NSData dataWithBytes:c.mem.ptr<char>(pixels) length:rowBytes * size_t(bottom - top)];
    CGDataProviderRef provider = CGDataProviderCreateWithCFData((__bridge CFDataRef)data);
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    bool little = c.mem.read<uint32_t>(map + 38) == kPixelFormatBGRA;  // otherwise x, R, G, B
    CGBitmapInfo info = CGBitmapInfo(kCGImageAlphaNoneSkipFirst) | (little ? kCGBitmapByteOrder32Little : kCGBitmapByteOrder32Big);
    CGImageRef image = CGImageCreate(size_t(right - left), size_t(bottom - top), 8, 32, rowBytes, space, info, provider, nullptr, false,
                                     kCGRenderingIntentDefault);
    CGColorSpaceRelease(space);
    CGDataProviderRelease(provider);
    c.mem.write<uint32_t>(out, guest(c, image));
    c.ret(image ? 0 : status(kParamErr));
}
// QDPictRef QDPictCreateWithProvider(CGDataProviderRef): none, the pictures drawn here are the QuickDraw calls'.
B32_THUNK(_QDPictCreateWithProvider) { c.ret(0); }
// vImage_Error vImagePermuteChannels_ARGB8888(const vImage_Buffer *src, *dest, const uint8_t map[4], flags): a buffer is
// { data, height, width, rowBytes }.
B32_THUNK(_vImagePermuteChannels_ARGB8888) {
    GuestAddr in = c.args.ptr(), out = c.args.ptr(), map = c.args.ptr();
    if (!in || !out || !map) return c.ret(status(-21772));  // kvImageNullPointerArgument
    const auto *from = c.mem.ptr<uint8_t>(c.mem.read<uint32_t>(in));
    auto *to = c.mem.ptr<uint8_t>(c.mem.read<uint32_t>(out));
    uint32_t height = std::min(c.mem.read<uint32_t>(in + 4), c.mem.read<uint32_t>(out + 4)),
             width = std::min(c.mem.read<uint32_t>(in + 8), c.mem.read<uint32_t>(out + 8)), inRow = c.mem.read<uint32_t>(in + 12),
             outRow = c.mem.read<uint32_t>(out + 12);
    uint8_t place[4];
    for (uint32_t i = 0; i < 4; i++) place[i] = c.mem.read<uint8_t>(map + i) & 3;
    for (uint32_t y = 0; y < height; y++)
        for (uint32_t x = 0; x < width; x++) {
            uint8_t pixel[4];
            std::memcpy(pixel, from + size_t(y) * inRow + x * 4, 4);
            for (int i = 0; i < 4; i++) to[size_t(y) * outRow + x * 4 + size_t(i)] = pixel[place[i]];
        }
    c.ret(0);
}

// OSErr GetLabel(SInt16 number, RGBColor *, Str255): the Finder's labels as the system named them.
B32_THUNK(_GetLabel) {
    static const struct { const char *name; uint16_t color[3]; } labels[8] = {
        {"None", {0, 0, 0}}, {"Gray", {0x8888, 0x8888, 0x8888}}, {"Green", {0x6666, 0xBBBB, 0x3333}}, {"Purple", {0x9999, 0x6666, 0xCCCC}},
        {"Blue", {0x3333, 0x7777, 0xDDDD}}, {"Yellow", {0xDDDD, 0xCCCC, 0x3333}}, {"Red", {0xDDDD, 0x3333, 0x3333}}, {"Orange", {0xEEEE, 0x8888, 0x2222}}};
    const auto &label = labels[c.args.u32() & 7];
    GuestAddr color = c.args.ptr(), name = c.args.ptr();
    for (uint32_t i = 0; color && i < 3; i++) c.mem.write<uint16_t>(color + i * 2, label.color[i]);
    if (name) {
        c.mem.write<uint8_t>(name, uint8_t(std::strlen(label.name)));
        c.mem.copyIn(name + 1, label.name, uint32_t(std::strlen(label.name)));
    }
    c.ret(0);
}

// Controls, menus and windows by the calls Bridge32 has under another name.
B32_THUNK(_HIViewGetEventTarget) { c.ret(other(c, "_GetControlEventTarget", {c.args.u32()})); }
B32_THUNK(_HIViewSetActivated) {
    uint32_t view = c.args.u32();
    c.ret(other(c, c.args.u32() & 0xff ? "_ActivateControl" : "_DeactivateControl", {view}));
}
B32_THUNK(_UpdateControls) { drawCarbonControls(c, c.args.ptr()); }
B32_THUNK(_GetBevelButtonMenuHandle) {
    c.args.ptr();
    if (GuestAddr out = c.args.ptr()) c.mem.write<uint32_t>(out, 0);
    c.ret(status(kParamErr));
}
// short GetControlPopupMenuID(ControlRef), void SetControlPopupMenuHandle(ControlRef, MenuRef): the control's data.
B32_THUNK(_GetControlPopupMenuID) {
    uint32_t control = c.args.u32();
    GuestAddr scratch = c.heap.calloc(1, 4);
    other(c, "_GetControlData", {control, 0, 'mnid', 2, scratch, 0});
    int16_t menu = c.mem.read<int16_t>(scratch);
    c.heap.free(scratch);
    c.ret(uint32_t(int32_t(menu)));
}
B32_THUNK(_SetControlPopupMenuHandle) {
    uint32_t control = c.args.u32();
    GuestAddr scratch = c.heap.calloc(1, 4);
    c.mem.write<uint32_t>(scratch, c.args.u32());
    other(c, "_SetControlData", {control, 0, 'mhan', 4, scratch});
    c.heap.free(scratch);
}
B32_THUNK(_SetControlPopupMenuID) {
    uint32_t control = c.args.u32();
    GuestAddr scratch = c.heap.calloc(1, 4);
    c.mem.write<int16_t>(scratch, int16_t(c.args.u32()));
    other(c, "_SetControlData", {control, 0, 'mnid', 2, scratch});
    c.heap.free(scratch);
}
B32_THUNK(_RegisterMenuDefinition) { c.ret(0); }
B32_THUNK(_TXNSetSpellCheckAsYouType) { c.ret(0); }
// OSStatus HIWindowCopyShape(WindowRef, WindowRegionCode, HICoordinateSpace, HIShapeRef *): the region's bounds.
B32_THUNK(_HIWindowCopyShape) {
    uint32_t window = c.args.u32(), region = c.args.u32(), space = c.args.u32();
    GuestAddr out = c.args.ptr(), rect = c.heap.calloc(1, 16);
    int32_t result = int32_t(other(c, "_HIWindowGetBounds", {window, region, space, rect}));
    CGRect bounds = CGRectMake(c.mem.read<float>(rect), c.mem.read<float>(rect + 4), c.mem.read<float>(rect + 8), c.mem.read<float>(rect + 12));
    c.heap.free(rect);
    if (out) c.mem.write<uint32_t>(out, result ? 0 : guest(c, HIShapeCreateWithRect(&bounds)));
    c.ret(status(result));
}
// void SetPortTextFont(CGrafPtr, short) and SetPortTextSize: TextFont and TextSize in that port.
namespace {
void inPort(Call &c, const char *symbol) {
    GuestAddr port = c.args.ptr(), before = currentPort;
    uint32_t value = c.args.u32();
    setCurrentPort(c.rt, port);
    other(c, symbol, {value});
    setCurrentPort(c.rt, before);
}
}  // namespace
B32_THUNK(_SetPortTextFont) { inPort(c, "_TextFont"); }
B32_THUNK(_SetPortTextSize) { inPort(c, "_TextSize"); }

// Memory, resources and files.
B32_THUNK(_GZSaveHnd) { c.ret(0); }  // the handle a grow-zone function must leave alone: none
B32_THUNK(_GetAliasSize) { c.ret(other(c, "_GetHandleSize", {c.args.u32()})); }
B32_THUNK(_FSNewAliasMinimal) {
    uint32_t target = c.args.u32(), out = c.args.u32();
    c.ret(other(c, "_FSNewAlias", {0, target, out}));
}
B32_THUNK(_HomeResFile) { c.ret(other(c, "_CurResFile", {})); }
B32_THUNK(_LMGetResLoad) { c.ret(1); }
// OSErr AEGetObjectAccessor(...): none is installed (AEInstallObjectAccessor above). AEManagerInfo: nothing to report.
B32_THUNK(_AEGetObjectAccessor) { c.ret(status(errAEAccessorNotFound)); }
B32_THUNK(_AEManagerInfo) {
    c.args.u32();
    if (GuestAddr out = c.args.ptr()) c.mem.write<uint32_t>(out, 0);
    c.ret(0);
}
B32_THUNK(_GetThreadCurrentTaskRef) {
    if (GuestAddr out = c.args.ptr()) c.mem.write<uint32_t>(out, 1);
    c.ret(0);
}
B32_THUNK(_MPTerminateTask) {
    log("MPTerminateTask: the task goes on to its end");
    c.ret(0);
}
// OSErr GetCodecNameList(CodecNameSpecListPtr *, short): QuickTime's compressors, of which there are none here.
B32_THUNK(_GetCodecNameList) {
    if (GuestAddr out = c.args.ptr()) c.mem.write<uint32_t>(out, c.heap.calloc(1, 8));
    c.ret(0);
}
B32_THUNK(_DisposeCodecNameList) {
    if (GuestAddr list = c.args.ptr()) c.heap.free(list);
    c.ret(0);
}
// Sound input: no recording device is offered (siNoSoundInHardware).
B32_THUNK(_SPBOpenDevice) { c.ret(status(-220)); }
B32_THUNK(_SPBCloseDevice) { c.ret(status(-220)); }
B32_THUNK(_SPBRecord) { c.ret(status(-220)); }
B32_THUNK(_SPBGetDeviceInfo) { c.ret(status(-220)); }
B32_THUNK(_SPBSetDeviceInfo) { c.ret(status(-220)); }
// FMOD 3 stops its recording as it closes, whether or not it recorded (Monorail's exit).
B32_THUNK(_SPBStopRecording) { c.ret(status(-220)); }
B32_THUNK(_SPBPauseRecording) { c.ret(status(-220)); }
B32_THUNK(_SPBResumeRecording) { c.ret(status(-220)); }
B32_THUNK(_SPBGetRecordingStatus) { c.ret(status(-220)); }
B32_THUNK(_SPBGetIndexedDevice) { c.ret(status(-220)); }
B32_THUNK(_SPBMillisecondsToBytes) { c.ret(status(-220)); }
B32_THUNK(_SPBBytesToMilliseconds) { c.ret(status(-220)); }

// The C library and the Objective-C runtime.
B32_THUNK(_isblank) {
    uint32_t character = c.args.u32();
    c.ret(character == ' ' || character == '\t');
}
B32_THUNK(_sigblock) { c.ret(0); }
B32_THUNK(__objc_flush_caches) {}
B32_THUNK(__objc_resolve_categories_for_class) {}
// void objc_exception_get_functions(objc_exception_functions_t *) and the setter: { version, then five functions }.
// Bridge32 raises and catches exceptions itself, so none are handed out and the program's are not used.
B32_THUNK(_objc_exception_get_functions) {
    GuestAddr table = c.args.ptr();
    for (uint32_t i = 0; table && i < 6; i++) c.mem.write<uint32_t>(table + i * 4, 0);
}
B32_THUNK(_objc_exception_set_functions) {}

// Printing as it was before sessions (PMApplicationDeprecated.h): formats and settings are tokens, as those of sessions
// are (carbon_ui.mm), and a dialog comes back canceled.
namespace {
void newToken(Call &c) {
    if (GuestAddr out = c.args.ptr()) c.mem.write<uint32_t>(out, c.heap.calloc(1, 16));
    c.ret(0);
}
void flatten(Call &c) {
    c.args.ptr();
    if (GuestAddr out = c.args.ptr()) c.mem.write<uint32_t>(out, newHandleOfSize(c, 16));
    c.ret(0);
}
void unflatten(Call &c) {
    c.args.ptr();
    newToken(c);
}
void unchanged(Call &c) {  // (the token, Boolean *)
    c.args.ptr();
    if (GuestAddr out = c.args.ptr()) c.mem.write<uint8_t>(out, 0);
    c.ret(0);
}
void canceled(Call &c) {  // (format, settings, Boolean *), or (format, Boolean *)
    c.args.ptr();
    if (GuestAddr out = c.args.ptr()) c.mem.write<uint8_t>(out, 0);
    c.ret(0);
}
}  // namespace
B32_THUNK(_PMBegin) { c.ret(0); }
B32_THUNK(_PMEnd) { c.ret(0); }
B32_THUNK(_PMNewPageFormat) { newToken(c); }
B32_THUNK(_PMNewPrintSettings) { newToken(c); }
B32_THUNK(_PMDefaultPageFormat) { c.ret(0); }
B32_THUNK(_PMDefaultPrintSettings) { c.ret(0); }
B32_THUNK(_PMDisposePageFormat) { c.ret(0); }
B32_THUNK(_PMDisposePrintSettings) { c.ret(0); }
B32_THUNK(_PMFlattenPageFormat) { flatten(c); }
B32_THUNK(_PMFlattenPrintSettings) { flatten(c); }
B32_THUNK(_PMUnflattenPageFormat) { unflatten(c); }
B32_THUNK(_PMUnflattenPrintSettings) { unflatten(c); }
B32_THUNK(_PMValidatePageFormat) { unchanged(c); }
B32_THUNK(_PMValidatePrintSettings) { unchanged(c); }
B32_THUNK(_PMPageSetupDialog) { canceled(c); }
B32_THUNK(_PMPrintDialog) {
    c.args.ptr();
    canceled(c);
}
B32_THUNK(_PMSetResolution) { c.ret(0); }

// Menus' and text's older calls (Boris RED, Media 100 Suite, Bryce, Switch).
B32_THUNK(_GetItemStyle) {
    c.args.u32(), c.args.u32();
    if (GuestAddr out = c.args.ptr()) c.mem.write<int16_t>(out, 0);
}
B32_THUNK(_GetItemIcon) {
    c.args.u32(), c.args.u32();
    if (GuestAddr out = c.args.ptr()) c.mem.write<int16_t>(out, 0);
}
B32_THUNK(_SetItemIcon) {}
B32_THUNK(_TESetAlignment) {}
B32_THUNK(_RetainWindowGroup) { c.ret(0); }
B32_THUNK(_GetOutlinePreferred) { c.ret(1); }
B32_THUNK(_AllowPurgePixels) {}
// void StringToNum(ConstStr255Param, long *).
B32_THUNK(_StringToNum) {
    GuestAddr text = c.args.ptr(), out = c.args.ptr();
    std::string digits = text ? std::string(c.mem.ptr<char>(text + 1), c.mem.read<uint8_t>(text)) : "";
    if (out) c.mem.write<int32_t>(out, int32_t(std::strtoll(digits.c_str(), nullptr, 10)));
}
// short CompareString(ConstStr255Param, ConstStr255Param, Handle): -1, 0 or 1, letters of either case the same.
B32_THUNK(_CompareString) {
    std::string text[2];
    for (std::string &each : text)
        if (GuestAddr at = c.args.ptr()) each.assign(c.mem.ptr<char>(at + 1), c.mem.read<uint8_t>(at));
    int order = strcasecmp(text[0].c_str(), text[1].c_str());
    c.ret(uint32_t(order < 0 ? -1 : order > 0 ? 1 : 0));
}
// Boolean IsControlHilited(ControlRef): the hilite is a pressed part, and none stays pressed between calls.
B32_THUNK(_IsControlHilited) { c.ret(0); }
// OSStatus HIShapeGetAsQDRgn(HIShapeRef, RgnHandle): the shape's bounds as the region (wxWidgets).
B32_THUNK(_HIShapeGetAsQDRgn) {
    auto shape = ref<HIShapeRef>(c);
    uint32_t region = c.args.u32();
    CGRect bounds = CGRectZero;
    if (shape) HIShapeGetBounds(shape, &bounds);
    other(c, "_SetRectRgn", {region, uint32_t(int32_t(CGRectGetMinX(bounds))), uint32_t(int32_t(CGRectGetMinY(bounds))),
                             uint32_t(int32_t(CGRectGetMaxX(bounds))), uint32_t(int32_t(CGRectGetMaxY(bounds)))});
    c.ret(0);
}
// OSStatus TXNGetDataEncoded(TXNObject, TXNOffset start, TXNOffset end, Handle *, TXNDataType): TXNGetData's UTF-16.
B32_THUNK(_TXNGetDataEncoded) {
    uint32_t object = c.args.u32(), start = c.args.u32(), end = c.args.u32(), out = c.args.u32();
    c.ret(other(c, "_TXNGetData", {object, start, end, out}));
}
// CDSA's random numbers, from Flash Player 11 in Snowball. OSStatus SecKeychainGetCSPHandle(SecKeychainRef,
// CSSM_CSP_HANDLE *), CSSM_RETURN CSSM_CSP_CreateRandomGenContext(CSSM_CSP_HANDLE, CSSM_ALGORITHMS, const
// CSSM_CRYPTO_DATA *seed, uint32 length, CSSM_CC_HANDLE *), CSSM_GenerateRandom(CSSM_CC_HANDLE, CSSM_DATA *) and
// CSSM_DeleteContext(CSSM_CC_HANDLE), a CSSM_CC_HANDLE being a uint64 (10.4u's cssmapi.h and cssmtype.h). The handles
// are names with nothing behind them, and the bytes are the host's random ones.
B32_THUNK(_SecKeychainGetCSPHandle) {
    c.args.ptr();
    if (GuestAddr out = c.args.ptr()) c.mem.write<uint32_t>(out, 1);
    c.ret(0);
}
B32_THUNK(_CSSM_CSP_CreateRandomGenContext) {
    c.args.u32(), c.args.u32(), c.args.ptr();
    uint64_t length = c.args.u32();
    if (GuestAddr out = c.args.ptr()) c.mem.write<uint64_t>(out, length + 1);  // the length, for CSSM_GenerateRandom
    c.ret(0);
}
B32_THUNK(_CSSM_GenerateRandom) {
    uint64_t context = c.args.u64();
    GuestAddr data = c.args.ptr();  // { uint32 Length, uint8 *Data }
    uint32_t length = c.mem.read<uint32_t>(data);
    GuestAddr bytes = c.mem.read<uint32_t>(data + 4);
    if (!length || !bytes) {  // the caller leaves the buffer to CSSM
        length = uint32_t(context - 1);
        bytes = c.heap.calloc(1, std::max(length, 1u));
        c.mem.write<uint32_t>(data, length);
        c.mem.write<uint32_t>(data + 4, bytes);
    }
    arc4random_buf(c.mem.ptr<void>(bytes), length);
    c.ret(0);
}
B32_THUNK(_CSSM_DeleteContext) { c.ret(0); }
// OSErr AEObjectInit(): the forwarded calls have it for Intel programs only (Windows Media Player 9 is PowerPC).
B32_THUNK(_AEObjectInit) { c.ret(status(AEObjectInit())); }
// OSType UTGetOSTypeFromString(CFStringRef): the four characters' code, 0 for a string of another length (iShowU HD).
B32_THUNK(_UTGetOSTypeFromString) {
    id string = c.rt.bridge().toHost(c.args.ptr());
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    c.ret([string isKindOfClass:[NSString class]] ? UTGetOSTypeFromString((CFStringRef)string) : 0);
#pragma clang diagnostic pop
}
