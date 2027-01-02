// CoreFoundation for the guest. CF objects are toll-free ObjC objects on the
// host, so they cross the bridge like any other object; CFIndex is 32-bit in
// the guest ('z'), and CFRange and the number types need hand conversion.

#include "CTable.h"
#include "Format.h"
#include "core/Log.h"
#include "core/Runtime.h"
#include "core/objc/Blocks.h"
#include "core/objc/Bridge.h"
#include "core/objc/Dispatch.h"

#import <CoreText/CoreText.h>
#import <Foundation/Foundation.h>
#include <map>
#include <CFNetwork/CFNetwork.h>
#include <CoreFoundation/CoreFoundation.h>
#include <dlfcn.h>
#include <objc/message.h>
#include <objc/runtime.h>

#include <algorithm>
#include <cstring>
#include <vector>
#include <unordered_map>
#include <unordered_set>
#include <mutex>
#include <ffi/ffi.h>

using namespace b32;

namespace {

void *coreFoundation() { return RTLD_DEFAULT; }

constexpr CFunction kCoreFoundation[] = {
    {"CFAbsoluteTimeGetCurrent", "d:"},
    {"CFArrayGetCount", "z:o"}, 
    {"CFDataGetLength", "z:o"}, {"CFDataCreate", "o:opz"}, {"CFDataCreateMutable", "o:oz"},
    {"CFDataSetLength", "v:oz"},
    {"CFDictionaryGetCount", "z:o"},
    
    {"CFPreferencesAppSynchronize", "B:o"}, {"CFPreferencesCopyAppValue", "o:oo"},
    {"CFPreferencesCopyKeyList", "o:ooo"}, {"CFPreferencesSynchronize", "B:ooo"},
    {"CFPreferencesGetAppBooleanValue", "B:oop"},
    {"CFPreferencesGetAppIntegerValue", "z:oop"},
    {"CFRunLoopGetCurrent", "o:"}, {"CFRunLoopGetMain", "o:"}, {"CFRunLoopPerformBlock", "v:ooo"},
    {"CFRunLoopWakeUp", "v:o"}, {"CFRunLoopRun", "v:"},
    {"CFRunLoopAddTimer", "v:ooo"}, {"CFRunLoopTimerInvalidate", "v:o"},
    {"CFStringAppendCString", "v:opu"},
    {"CFStringCreateWithPascalString", "o:opu"}, {"CFStringCreateWithCString", "o:opu"}, {"CFStringGetCString", "B:opzu"},
    {"CFStringGetLength", "z:o"}, {"CFStringCreateMutable", "o:oz"}, {"CFStringCreateCopy", "o:oo"},
    {"CFStringGetFileSystemRepresentation", "B:opz"}, {"CFStringGetMaximumSizeOfFileSystemRepresentation", "z:o"},
    {"CFStringCompare", "z:ooz"}, {"CFStringGetIntValue", "i:o"}, {"CFStringGetDoubleValue", "d:o"},
    {"CFUUIDCreate", "o:o"}, {"CFUUIDCreateString", "o:oo"},
    {"CFGetTypeID", "z:o"}, {"CFStringGetTypeID", "z:"}, {"CFNumberGetTypeID", "z:"},
    {"CFArrayGetTypeID", "z:"}, {"CFDictionaryGetTypeID", "z:"}, {"CFDataGetTypeID", "z:"}, {"CFBooleanGetTypeID", "z:"}, {"CFErrorGetTypeID", "z:"},
    {"CFSetGetTypeID", "z:"}, {"CFDateGetTypeID", "z:"}, {"CFNullGetTypeID", "z:"}, {"CFURLGetTypeID", "z:"},
    {"CFBooleanGetValue", "B:o"}, {"CFNumberIsFloatType", "B:o"}, {"CFEqual", "B:oo"}, {"CFHash", "z:o"},
    // CFBundleGetMainBundle and CFURLCreateWithFileSystemPath: by hand below (a started app's bundle, HFS paths)
    // CFURLRef CFURLCreateAbsoluteURLWithBytes(CFAllocatorRef, const UInt8 *, CFIndex, CFStringEncoding, CFURLRef base,
    // Boolean useCompatibilityMode): Adobe AIR makes its content's URL with it.
    {"CFURLCreateAbsoluteURLWithBytes", "o:opzuou"},
    {"CFBundleCopyResourceURL", "o:oooo"}, {"CFBundleCopyResourcesDirectoryURL", "o:o"},
    {"CFLocaleCopyCurrent", "o:"}, {"CFLocaleGetIdentifier", "o:o"}, {"CFLocaleGetSystem", "o:"},
    // Strings, locales, time zones, calendars and formatters (Adobe AIR).
    {"CFStringNormalize", "v:oz"}, {"CFStringCreateWithBytes", "o:opzuu"},
    {"CFStringGetCharacterAtIndex", "u:oz"}, {"CFStringGetSystemEncoding", "u:"},
    {"CFStringCompareWithOptionsAndLocale", "z:oozzzo"}, {"CFStringConvertEncodingToWindowsCodepage", "u:u"},
    {"CFStringConvertWindowsCodepageToEncoding", "u:u"}, {"CFAllocatorGetDefault", "o:"}, {"CFDataCreateCopy", "o:oo"},
    {"CFLocaleCreate", "o:oo"}, {"CFLocaleCreateCopy", "o:oo"}, {"CFLocaleCopyAvailableLocaleIdentifiers", "o:"},
    {"CFTimeZoneCopyDefault", "o:"}, {"CFTimeZoneCopySystem", "o:"}, {"CFTimeZoneCreateWithTimeIntervalFromGMT", "o:od"},
    {"CFTimeZoneGetSecondsFromGMT", "d:od"}, {"CFTimeZoneIsDaylightSavingTime", "B:od"},
    {"CFCalendarCreateWithIdentifier", "o:oo"}, {"CFCalendarGetFirstWeekday", "z:o"}, {"CFCalendarSetTimeZone", "v:oo"},
    {"CFDateFormatterCreate", "o:oozz"}, {"CFDateFormatterSetFormat", "v:oo"}, {"CFDateFormatterGetFormat", "o:o"},
    {"CFDateFormatterCopyProperty", "o:oo"}, {"CFDateFormatterSetProperty", "v:ooo"},
    {"CFDateFormatterCreateStringWithAbsoluteTime", "o:ood"},
    {"CFNumberFormatterCreate", "o:ooz"}, {"CFNumberFormatterCopyProperty", "o:oo"},
    {"CFNumberFormatterSetProperty", "v:ooo"}, {"CFNumberFormatterCreateStringWithValue", "o:oozp"},
    {"CFURLCreateWithString", "o:ooo"}, {"CFURLCopyNetLocation", "o:o"},
    // CFNetwork: proxies, HTTP messages and streams.
    {"CFNetworkCopySystemProxySettings", "o:"}, {"CFHTTPMessageCreateRequest", "o:oooo"},
    {"CFHTTPMessageSetHeaderFieldValue", "v:ooo"}, {"CFHTTPMessageSetBody", "v:oo"},
    {"CFHTTPMessageCopyAllHeaderFields", "o:o"}, {"CFHTTPMessageGetResponseStatusCode", "z:o"},
    {"CFHTTPMessageGetTypeID", "z:"}, {"CFReadStreamCreateForHTTPRequest", "o:oo"},
    {"CFReadStreamCreateForStreamedHTTPRequest", "o:ooo"}, {"CFReadStreamCreateWithBytesNoCopy", "o:opzo"},
    {"CFReadStreamOpen", "B:o"}, {"CFReadStreamClose", "v:o"}, {"CFReadStreamGetStatus", "z:o"},
    {"CFReadStreamHasBytesAvailable", "B:o"}, {"CFReadStreamRead", "z:opz"}, {"CFReadStreamCopyProperty", "o:oo"},
    {"CFReadStreamSetProperty", "B:ooo"}, {"CFReadStreamCopyError", "o:o"}, {"CFReadStreamScheduleWithRunLoop", "v:ooo"},
    {"CFWriteStreamOpen", "B:o"}, {"CFWriteStreamClose", "v:o"}, {"CFWriteStreamWrite", "z:opz"},
    {"CFWriteStreamCanAcceptBytes", "B:o"}, {"CFWriteStreamSetProperty", "B:ooo"}, {"CFWriteStreamCopyError", "o:o"},
    {"CFRunLoopAddSource", "v:ooo"}, {"CFRunLoopRemoveSource", "v:ooo"}, {"CFRunLoopAddObserver", "v:ooo"},
    {"CFRunLoopRemoveObserver", "v:ooo"}, {"CFRunLoopObserverInvalidate", "v:o"},
    {"CFRunLoopSourceSignal", "v:o"}, {"CFRunLoopSourceInvalidate", "v:o"}, {"CFRunLoopSourceIsValid", "B:o"},
    {"CFDictionaryCreateMutableCopy", "o:ozo"}, {"CFLocaleGetValue", "o:oo"}, {"CFURLCopyQueryString", "o:oo"},
    {"CFRunLoopIsWaiting", "B:o"}, {"CFRunLoopRemoveTimer", "v:ooo"},
    // CFError, more CFString, CFHTTPMessage and stream calls (PopCap games).
    {"CFStringCreateExternalRepresentation", "o:oouu"}, {"CFStringCreateFromExternalRepresentation", "o:oou"},
    {"CFStringCreateWithCStringNoCopy", "o:opuo"}, {"CFURLCopyScheme", "o:o"},
    {"CFErrorCopyDescription", "o:o"}, {"CFErrorCopyUserInfo", "o:o"}, {"CFErrorGetCode", "z:o"},
    {"CFErrorGetDomain", "o:o"}, {"CFHTTPMessageCopyHeaderFieldValue", "o:oo"},
    {"CFHTTPMessageCopyRequestURL", "o:o"}, {"CFHTTPMessageCopyResponseStatusLine", "o:o"},
    {"CFHTTPMessageCopySerializedMessage", "o:o"}, {"CFReadStreamUnscheduleFromRunLoop", "v:ooo"},
    {"CFRunLoopTimerSetNextFireDate", "v:od"},
    {"CFStringGetFastestEncoding", "u:o"}, {"CFStringGetSmallestEncoding", "u:o"},
    {"CFStringGetMaximumSizeForEncoding", "z:zu"},
    {"CFStringConvertEncodingToNSStringEncoding", "z:u"}, {"CFStringConvertNSStringEncodingToEncoding", "u:z"},
    {"CFStringConvertEncodingToIANACharSetName", "o:u"}, {"CFStringConvertIANACharSetNameToEncoding", "u:o"},
    {"CFStringCreateMutableCopy", "o:ozo"}, {"CFStringCreateWithSubstring", "o:oozz"},
    {"CFStringHasPrefix", "B:oo"}, {"CFStringHasSuffix", "B:oo"}, {"CFStringLowercase", "v:oo"},
    {"CFStringUppercase", "v:oo"}, {"CFStringCreateArrayBySeparatingStrings", "o:ooo"},
    {"CFStringAppend", "v:oo"},
    // Mutable string edits and lookups Xcode 3's plug-ins make (a CFRange is its two words).
    // CoreFoundation's private character-set tests, which Xcode 2's text code calls (a UTF32Char and a set).
    {"CFUniCharIsMemberOf", "B:uu"}, {"CFUniCharGetBidiCategory", "B:u"},
    {"CFStringReplace", "v:ozzo"}, {"CFStringInsert", "v:ozo"}, {"CFStringTrimWhitespace", "v:o"},
    {"CFStringCompareWithOptions", "z:oozzz"}, {"CFStringCreateWithFileSystemRepresentation", "o:op"},
    {"CFUUIDCreateFromString", "o:oo"}, {"CFUUIDGetTypeID", "z:"},
    // Mutable sets always hold objects here (CFSetCreateMutable takes the CFType callbacks).
    {"CFSetRemoveValue", "v:oo"}, {"CFSetSetValue", "v:oo"}, {"CFSetGetValue", "o:oo"},
    {"CFDictionaryRemoveAllValues", "v:o"}, {"CFDataDeleteBytes", "v:ozz"},
    {"CFURLCopyAbsoluteURL", "o:o"}, {"CFURLCreateWithFileSystemPathRelativeToBase", "o:oozuo"},
    {"CFBundleCopyResourceURLsOfType", "o:ooo"},
    {"CFBundleCopyResourceURLForLocalization", "o:ooooo"},
    {"CFBundleCopyBundleLocalizations", "o:o"}, {"CFBundleCopyPreferredLocalizationsFromArray", "o:o"}, {"CFBundleCopyLocalizationsForPreferences", "o:oo"},
    {"CFBundleCopyResourceURLsOfTypeForLocalization", "o:oooo"},
    {"CFPreferencesCopyValue", "o:oooo"}, {"CFTimeZoneCreateWithName", "o:oou"},
    {"CFRunLoopAddCommonMode", "v:oo"}, {"CFShow", "v:o"},
    {"CFWriteStreamGetStatus", "z:o"}, {"CFTreeGetChildCount", "z:o"}, {"CFTreeGetChildAtIndex", "o:oz"},
    {"CFCopyDescription", "o:o"}, {"CFDateCompare", "z:oop"},
    {"CFArrayAppendArray", "v:oozz"}, {"CFArrayRemoveValueAtIndex", "v:oz"},
    
    {"CFArrayRemoveAllValues", "v:o"}, 
    {"CFBundleGetInfoDictionary", "o:o"},
    {"CFNotificationCenterGetLocalCenter", "o:"}, {"CFNotificationCenterGetDarwinNotifyCenter", "o:"},
    {"CFRunLoopContainsTimer", "B:ooo"},
    {"CFURLCreateStringByAddingPercentEscapes", "o:oooou"},
    {"CFURLCreateStringByReplacingPercentEscapes", "o:ooo"},
    {"CFURLCreateStringByReplacingPercentEscapesUsingEncoding", "o:ooou"},
    {"CFURLCreateFromFileSystemRepresentation", "o:opzu"}, {"CFURLGetFileSystemRepresentation", "B:oupz"},
    {"CFURLCreateFromFileSystemRepresentationRelativeToBase", "o:opzuo"},
    {"CFStringCreateByCombiningStrings", "o:ooo"},
    {"CFURLCopyPathExtension", "o:o"}, {"CFURLGetString", "o:o"},
    {"CFAttributedStringSetAttribute", "v:ozzoo"}, {"CFAttributedStringRemoveAttribute", "v:ozzo"},
};

B32_C_FUNCTIONS(kCoreFoundation, coreFoundation);

objc::Bridge &bridge(Call &c) { return c.rt.bridge(); }

// CFRange is { CFIndex location, length }: two words in the guest.
CFRange range(Call &c) {
    CFIndex location = c.args.i32();
    return CFRangeMake(location, c.args.i32());
}

}  // namespace

// --- collections -----------------------------------------------------------------------------------
// A CF collection made with the kCFType callbacks holds objects; one made
// with NULL callbacks holds plain pointer-sized values (the guest's malloc'd
// buffers, small integers), which pass through unconverted. The latter are
// marked with an associated object. A dictionary with callbacks of the
// guest's own (C string keys, say) holds plain values too, compared, hashed,
// retained and released by calling those guest functions.

namespace {
char rawKey;
constexpr int kRawValues = 1, kRawKeys = 2;

std::atomic<bool> anyRaw{false};
void markRaw(id collection, int flags) {
    if (flags) anyRaw = true;
    if (flags) objc_setAssociatedObject(collection, &rawKey, @(flags), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}
int rawFlags(id collection) { return [objc_getAssociatedObject(collection, &rawKey) intValue]; }

const void *hostValue(Call &c, bool raw, GuestAddr value) {
    return raw ? reinterpret_cast<const void *>(uintptr_t(value)) : (const void *)bridge(c).toHost(value);
}
GuestAddr guestValue(Call &c, bool raw, const void *value) {
    return raw ? GuestAddr(uintptr_t(value)) : bridge(c).toGuest((id)value);
}
}  // namespace
std::string b32::asText(const std::string &formatted) {
    auto lengthAt = [&](size_t i) -> size_t {
        const uint8_t b = uint8_t(formatted[i]);
        const size_t n = b < 0x80 ? 1 : b >= 0xC2 && b < 0xE0 ? 2 : b >= 0xE0 && b < 0xF0 ? 3 : b >= 0xF0 && b < 0xF5 ? 4 : 0;
        for (size_t k = 1; k < n; k++)
            if (i + k >= formatted.size() || (uint8_t(formatted[i + k]) & 0xC0) != 0x80) return 0;
        return n;
    };
    std::string out;
    for (size_t i = 0; i < formatted.size();) {
        if (const size_t n = lengthAt(i)) {
            out.append(formatted, i, n);
            i += n;
            continue;
        }
        NSString *one = [[[NSString alloc] initWithBytes:&formatted[i] length:1 encoding:NSMacOSRomanStringEncoding] autorelease];
        out += one.UTF8String ?: "?";
        i++;
    }
    return out;
}
int b32::objc::rawCollectionFlags(id collection) { return rawFlags(collection); }
void b32::objc::markRawCollection(id collection, int flags) { markRaw(collection, flags); }
// A dictionary or array of guest addresses, made with NULL callbacks, as a host call outside CoreFoundation is given it: a copy of the
// objects the addresses stand for, when every one is an object (Picture2Icon's thumbnail options). Any other collection is returned.
id b32::objc::asObjects(Bridge &bridge, id collection) {
    if (!anyRaw || !collection || object_isClass(collection)) return collection;
    const CFTypeID type = CFGetTypeID((CFTypeRef)collection);
    const bool dictionary = type == CFDictionaryGetTypeID();
    if (!dictionary && type != CFArrayGetTypeID()) return collection;
    const int flags = rawFlags(collection);
    if (!flags) return collection;
    const CFIndex count = dictionary ? CFDictionaryGetCount((CFDictionaryRef)collection) : CFArrayGetCount((CFArrayRef)collection);
    std::vector<const void *> keys(size_t(count), nullptr), values(size_t(count), nullptr);
    if (dictionary) CFDictionaryGetKeysAndValues((CFDictionaryRef)collection, keys.data(), values.data());
    else CFArrayGetValues((CFArrayRef)collection, CFRangeMake(0, count), values.data());
    auto toObjects = [&](std::vector<const void *> &list) {
        for (const void *&one : list) {
            const GuestAddr address = GuestAddr(uintptr_t(one));
            if (!bridge.knowsObject(address) && !bridge.isConstantString(address)) return false;
            if (!(one = (const void *)bridge.toHost(address))) return false;
        }
        return true;
    };
    if ((flags & kRawValues) && !toObjects(values)) return collection;
    if (dictionary && (flags & kRawKeys) && !toObjects(keys)) return collection;
    return dictionary ? [(id)CFDictionaryCreate(nullptr, keys.data(), values.data(), count, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks) autorelease]
                      : [(id)CFArrayCreate(nullptr, values.data(), count, &kCFTypeArrayCallBacks) autorelease];
}
// A CFDictionary or CFArray of plain pointers, made with NULL callbacks, answers messages with those pointers (MixMeister BPM Analyzer reads its own pointer from a
// notification's userInfo with -objectForKey:). The condition comes with each such message, so it asks for the flags only once one was made.
namespace {
bool isRawDictionary(id receiver) { return anyRaw && !object_isClass(receiver) && [receiver isKindOfClass:NSDictionary.class] && rawFlags(receiver); }
bool isRawArray(id receiver) { return anyRaw && !object_isClass(receiver) && [receiver isKindOfClass:NSArray.class] && rawFlags(receiver); }
}  // namespace
B32_OVERRIDE_WHEN(isRawDictionary, "objectForKey:") {
    const int flags = rawFlags(o.receiver);
    const GuestAddr key = o.args.ptr();
    o.c.ret(guestValue(o.c, flags & kRawValues, CFDictionaryGetValue((CFDictionaryRef)o.receiver, hostValue(o.c, flags & kRawKeys, key))));
}
B32_OVERRIDE_WHEN(isRawArray, "objectAtIndex:") {
    const uint32_t index = o.args.u32();
    const CFIndex count = CFArrayGetCount((CFArrayRef)o.receiver);
    o.c.ret(CFIndex(index) < count ? guestValue(o.c, rawFlags(o.receiver) & kRawValues, CFArrayGetValueAtIndex((CFArrayRef)o.receiver, index)) : 0);
}
// The other messages of an array that keeps its objects without retaining them, as OmniDazzle's list of its display contexts is. They
// are found by address: a member can be gone, so none is sent -isEqual:.
namespace {
CFArrayRef rawArray(b32::objc::OverrideCall &o) { return (CFArrayRef)o.receiver; }
CFMutableArrayRef rawMutable(b32::objc::OverrideCall &o) { return (CFMutableArrayRef)o.receiver; }
const void *plain(GuestAddr value) { return reinterpret_cast<const void *>(uintptr_t(value)); }
CFIndex rawIndex(b32::objc::OverrideCall &o, GuestAddr value) {
    return CFArrayGetFirstIndexOfValue(rawArray(o), CFRangeMake(0, CFArrayGetCount(rawArray(o))), plain(value));
}
NSArray *objectsOf(b32::objc::OverrideCall &o) {
    NSMutableArray *all = [NSMutableArray array];
    for (CFIndex i = 0, n = CFArrayGetCount(rawArray(o)); i < n; i++)
        if (id one = o.bridge.toHost(GuestAddr(uintptr_t(CFArrayGetValueAtIndex(rawArray(o), i))))) [all addObject:one];
    return all;
}
}  // namespace
B32_OVERRIDE_WHEN(isRawArray, "addObject:") { CFArrayAppendValue(rawMutable(o), plain(o.args.ptr())); }
B32_OVERRIDE_WHEN(isRawArray, "insertObject:atIndex:") {
    const GuestAddr value = o.args.ptr();
    CFArrayInsertValueAtIndex(rawMutable(o), std::min<CFIndex>(o.args.u32(), CFArrayGetCount(rawArray(o))), plain(value));
}
B32_OVERRIDE_WHEN(isRawArray, "replaceObjectAtIndex:withObject:") {
    const uint32_t index = o.args.u32();
    if (CFIndex(index) < CFArrayGetCount(rawArray(o))) CFArraySetValueAtIndex(rawMutable(o), index, plain(o.args.ptr()));
}
B32_OVERRIDE_WHEN(isRawArray, "removeObject:", "removeObjectIdenticalTo:") {
    const GuestAddr value = o.args.ptr();
    for (CFIndex at = rawIndex(o, value); at >= 0; at = rawIndex(o, value)) CFArrayRemoveValueAtIndex(rawMutable(o), at);
}
B32_OVERRIDE_WHEN(isRawArray, "indexOfObject:", "indexOfObjectIdenticalTo:") {
    const CFIndex at = rawIndex(o, o.args.ptr());
    o.c.ret(at < 0 ? 0x7fffffffu : uint32_t(at));  // NSNotFound
}
B32_OVERRIDE_WHEN(isRawArray, "containsObject:") { o.c.ret(rawIndex(o, o.args.ptr()) >= 0 ? 1 : 0); }
B32_OVERRIDE_WHEN(isRawArray, "lastObject") {
    const CFIndex count = CFArrayGetCount(rawArray(o));
    o.c.ret(count ? GuestAddr(uintptr_t(CFArrayGetValueAtIndex(rawArray(o), count - 1))) : 0);
}
B32_OVERRIDE_WHEN(isRawArray, "objectEnumerator") { o.c.ret(o.bridge.toGuest([objectsOf(o) objectEnumerator])); }
B32_OVERRIDE_WHEN(isRawArray, "reverseObjectEnumerator") { o.c.ret(o.bridge.toGuest([objectsOf(o) reverseObjectEnumerator])); }
B32_OVERRIDE_WHEN(isRawArray, "copy", "mutableCopy") {
    NSArray *all = objectsOf(o);
    o.c.ret(o.bridge.toGuest(!strcmp(o.name, "copy") ? (id)[all copy] : (id)[all mutableCopy]));
}
B32_OVERRIDE_WHEN(isRawArray, "makeObjectsPerformSelector:") {
    SEL sel = sel_registerName(o.bridge.selName(o.args.u32()));
    for (id one in objectsOf(o)) reinterpret_cast<void (*)(id, SEL)>(objc_msgSend)(one, sel);
}

// CFArrayRef CFArrayCreate(CFAllocatorRef, const void **values, CFIndex count, const CFArrayCallBacks *)
// HFS paths (kCFURLHFSPathStyle, 1): "Volume:folder:file", relative when it starts with ':', an empty part between
// colons going up a folder, and '/' allowed in a name. Today's CoreFoundation no longer converts them (CFURL.h:
// deprecated in 10.9) and took "Macintosh HD:Users:..." for one POSIX name: FMOD Ex (Gratuitous Space Battles) found
// none of its sounds. The startup volume is "/", any other "/Volumes/<name>".
namespace {
NSString *startupVolumeName() {
    static NSString *name = [] {
        NSString *value = nil;
        [[NSURL fileURLWithPath:@"/"] getResourceValue:&value forKey:NSURLVolumeNameKey error:nil];
        return [value ?: @"Macintosh HD" copy];
    }();
    return name;
}
NSString *posixFromHFS(NSString *hfs) {
    bool relative = [hfs hasPrefix:@":"];
    NSArray<NSString *> *parts = [hfs componentsSeparatedByString:@":"];
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    NSUInteger first = relative ? 1 : 0;
    if (!relative && parts.count) {
        NSString *volume = parts[0];
        first = 1;
        if (![volume isEqualToString:startupVolumeName()]) [out addObjectsFromArray:@[@"Volumes", [volume stringByReplacingOccurrencesOfString:@"/" withString:@":"]]];
    }
    for (NSUInteger i = first; i < parts.count; i++) {
        NSString *part = parts[i];
        if (!part.length) {
            if (i + 1 < parts.count) [out addObject:@".."];  // "a::b": up one; a trailing ':' only marks a folder
            continue;
        }
        [out addObject:[part stringByReplacingOccurrencesOfString:@"/" withString:@":"]];
    }
    NSString *joined = [out componentsJoinedByString:@"/"];
    return relative ? joined : [@"/" stringByAppendingString:joined];
}
NSString *hfsFromPOSIX(NSString *posix) {
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    for (NSString *part in [posix componentsSeparatedByString:@"/"])
        if (part.length) [parts addObject:[part stringByReplacingOccurrencesOfString:@":" withString:@"/"]];
    if (![posix hasPrefix:@"/"]) return [@":" stringByAppendingString:[parts componentsJoinedByString:@":"]];
    NSString *volume = startupVolumeName();
    if (parts.count >= 2 && [parts[0] isEqualToString:@"Volumes"]) {
        volume = parts[1];
        [parts removeObjectsInRange:NSMakeRange(0, 2)];
    }
    return parts.count ? [NSString stringWithFormat:@"%@:%@", volume, [parts componentsJoinedByString:@":"]]
                       : [volume stringByAppendingString:@":"];
}
}  // namespace
// CFURLRef CFURLCreateWithFileSystemPath(CFAllocatorRef, CFStringRef, CFURLPathStyle, Boolean isDirectory)
// Boolean CFCalendarDecomposeAbsoluteTime(CFCalendarRef, CFAbsoluteTime, const char *componentDesc, int *...) and
// CFCalendarComposeAbsoluteTime(CFCalendarRef, CFAbsoluteTime *, const char *componentDesc, int...) (10.5
// CFCalendar.h): variadic, so the host's own is called a letter at a time to decompose, and with up to eight values
// to compose; the letters are the host's to read (SquareBid).
B32_THUNK(_CFCalendarDecomposeAbsoluteTime) {
    auto calendar = (__bridge CFCalendarRef)c.rt.bridge().toHost(c.args.ptr());
    double at = c.args.f64();
    std::string desc = c.mem.cstr(c.args.ptr());
    bool ok = calendar != nullptr;
    for (char letter : desc) {
        GuestAddr out = c.args.ptr();
        const char one[2] = {letter, 0};
        int value = 0;
        ok = ok && CFCalendarDecomposeAbsoluteTime(calendar, at, one, &value);
        if (out) c.mem.write<int32_t>(out, value);
    }
    c.ret(ok ? 1 : 0);
}
B32_THUNK(_CFCalendarComposeAbsoluteTime) {
    auto calendar = (__bridge CFCalendarRef)c.rt.bridge().toHost(c.args.ptr());
    GuestAddr atOut = c.args.ptr();
    std::string desc = c.mem.cstr(c.args.ptr());
    int v[8] = {};
    for (size_t i = 0; i < desc.size() && i < 8; i++) v[i] = c.args.i32();
    CFAbsoluteTime at = 0;
    const char *d = desc.c_str();
    Boolean ok = false;
    if (calendar && desc.size() <= 8) {
        switch (desc.size()) {
        case 0: ok = CFCalendarComposeAbsoluteTime(calendar, &at, d); break;
        case 1: ok = CFCalendarComposeAbsoluteTime(calendar, &at, d, v[0]); break;
        case 2: ok = CFCalendarComposeAbsoluteTime(calendar, &at, d, v[0], v[1]); break;
        case 3: ok = CFCalendarComposeAbsoluteTime(calendar, &at, d, v[0], v[1], v[2]); break;
        case 4: ok = CFCalendarComposeAbsoluteTime(calendar, &at, d, v[0], v[1], v[2], v[3]); break;
        case 5: ok = CFCalendarComposeAbsoluteTime(calendar, &at, d, v[0], v[1], v[2], v[3], v[4]); break;
        case 6: ok = CFCalendarComposeAbsoluteTime(calendar, &at, d, v[0], v[1], v[2], v[3], v[4], v[5]); break;
        case 7: ok = CFCalendarComposeAbsoluteTime(calendar, &at, d, v[0], v[1], v[2], v[3], v[4], v[5], v[6]); break;
        case 8: ok = CFCalendarComposeAbsoluteTime(calendar, &at, d, v[0], v[1], v[2], v[3], v[4], v[5], v[6], v[7]); break;
        }
    }
    if (atOut && ok) c.mem.write<double>(atOut, at);
    c.ret(ok ? 1 : 0);
}
// Boolean CFCalendarAddComponents(CFCalendarRef, CFAbsoluteTime *at, CFOptionFlags, const char *componentDesc,
// int...) and CFCalendarGetComponentDifference(CFCalendarRef, CFAbsoluteTime start, CFAbsoluteTime result,
// CFOptionFlags, const char *componentDesc, int *...) (10.5 CFCalendar.h): variadic as the two above. Adding is done
// with all the amounts at once (a month then a day differs from a day then a month); a difference a letter at a time,
// as each letter's difference is counted on its own. REALbasic's Date looks both up by name (Zoltan!).
B32_THUNK(_CFCalendarAddComponents) {
    auto calendar = (__bridge CFCalendarRef)c.rt.bridge().toHost(c.args.ptr());
    GuestAddr atInOut = c.args.ptr();
    CFOptionFlags options = c.args.u32();
    std::string desc = c.mem.cstr(c.args.ptr());
    int v[8] = {};
    for (size_t i = 0; i < desc.size() && i < 8; i++) v[i] = c.args.i32();
    if (!calendar || !atInOut || desc.size() > 8) return c.ret(0);
    CFAbsoluteTime at = c.mem.read<double>(atInOut);
    const char *d = desc.c_str();
    Boolean ok = false;
    switch (desc.size()) {
    case 0: ok = CFCalendarAddComponents(calendar, &at, options, d); break;
    case 1: ok = CFCalendarAddComponents(calendar, &at, options, d, v[0]); break;
    case 2: ok = CFCalendarAddComponents(calendar, &at, options, d, v[0], v[1]); break;
    case 3: ok = CFCalendarAddComponents(calendar, &at, options, d, v[0], v[1], v[2]); break;
    case 4: ok = CFCalendarAddComponents(calendar, &at, options, d, v[0], v[1], v[2], v[3]); break;
    case 5: ok = CFCalendarAddComponents(calendar, &at, options, d, v[0], v[1], v[2], v[3], v[4]); break;
    case 6: ok = CFCalendarAddComponents(calendar, &at, options, d, v[0], v[1], v[2], v[3], v[4], v[5]); break;
    case 7: ok = CFCalendarAddComponents(calendar, &at, options, d, v[0], v[1], v[2], v[3], v[4], v[5], v[6]); break;
    case 8: ok = CFCalendarAddComponents(calendar, &at, options, d, v[0], v[1], v[2], v[3], v[4], v[5], v[6], v[7]); break;
    }
    if (ok) c.mem.write<double>(atInOut, at);
    c.ret(ok ? 1 : 0);
}
B32_THUNK(_CFCalendarGetComponentDifference) {
    auto calendar = (__bridge CFCalendarRef)c.rt.bridge().toHost(c.args.ptr());
    double start = c.args.f64(), result = c.args.f64();
    CFOptionFlags options = c.args.u32();
    std::string desc = c.mem.cstr(c.args.ptr());
    bool ok = calendar != nullptr;
    for (char letter : desc) {
        GuestAddr out = c.args.ptr();
        const char one[2] = {letter, 0};
        int value = 0;
        ok = ok && CFCalendarGetComponentDifference(calendar, start, result, options, one, &value);
        if (out) c.mem.write<int32_t>(out, value);
    }
    c.ret(ok ? 1 : 0);
}
// Boolean CFDateFormatterGetAbsoluteTimeFromString(CFDateFormatterRef, CFStringRef, CFRange *rangep,
// CFAbsoluteTime *atp) (10.5 CFDateFormatter.h): CFRange is two CFIndex, 32-bit each on i386.
B32_THUNK(_CFDateFormatterGetAbsoluteTimeFromString) {
    auto formatter = (__bridge CFDateFormatterRef)c.rt.bridge().toHost(c.args.ptr());
    auto string = (__bridge CFStringRef)c.rt.bridge().toHost(c.args.ptr());
    GuestAddr rangeAt = c.args.ptr(), atOut = c.args.ptr();
    if (!formatter || !string) return c.ret(0);
    CFRange range = rangeAt ? CFRangeMake(c.mem.read<int32_t>(rangeAt), c.mem.read<int32_t>(rangeAt + 4))
                            : CFRangeMake(0, CFStringGetLength(string));
    CFAbsoluteTime at = 0;
    Boolean ok = CFDateFormatterGetAbsoluteTimeFromString(formatter, string, &range, &at);
    if (rangeAt) c.mem.write<int32_t>(rangeAt, int32_t(range.location)), c.mem.write<int32_t>(rangeAt + 4, int32_t(range.length));
    if (ok && atOut) c.mem.write<double>(atOut, at);
    c.ret(ok ? 1 : 0);
}
// CFAbsoluteTime CFAbsoluteTimeAddGregorianUnits(CFAbsoluteTime, CFTimeZoneRef, CFGregorianUnits) (CFDate.h): the units passed
// by value, five SInt32 and a double (the Swords & Soldiers launcher).
B32_THUNK(_CFAbsoluteTimeAddGregorianUnits) {
    CFAbsoluteTime at = c.args.f64();
    auto zone = (__bridge CFTimeZoneRef)c.rt.bridge().toHost(c.args.ptr());
    CFGregorianUnits units;
    units.years = c.args.i32(), units.months = c.args.i32(), units.days = c.args.i32();
    units.hours = c.args.i32(), units.minutes = c.args.i32();
    units.seconds = c.args.f64();
    c.retF64(CFAbsoluteTimeAddGregorianUnits(at, zone, units));
}
// CFAbsoluteTime CFGregorianDateGetAbsoluteTime(CFGregorianDate, CFTimeZoneRef) (10.5 CFDate.h): the date passed
// by value, 16 bytes on i386: year SInt32 at 0, month, day, hour, minute SInt8 at 4 to 7, second double at 8
// (Christmas Crisis).
B32_THUNK(_CFGregorianDateGetAbsoluteTime) {
    CFGregorianDate date;
    date.year = c.args.i32();
    uint32_t packed = c.args.u32();
    date.month = SInt8(packed), date.day = SInt8(packed >> 8), date.hour = SInt8(packed >> 16), date.minute = SInt8(packed >> 24);
    date.second = c.args.f64();
    auto zone = (__bridge CFTimeZoneRef)c.rt.bridge().toHost(c.args.ptr());
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    c.retF64(CFGregorianDateGetAbsoluteTime(date, zone));
#pragma clang diagnostic pop
}
// Boolean CFGregorianDateIsValid(CFGregorianDate, CFOptionFlags unitFlags)
B32_THUNK(_CFGregorianDateIsValid) {
    CFGregorianDate date;
    date.year = c.args.i32();
    uint32_t packed = c.args.u32();
    date.month = SInt8(packed), date.day = SInt8(packed >> 8), date.hour = SInt8(packed >> 16), date.minute = SInt8(packed >> 24);
    date.second = c.args.f64();
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    c.ret(CFGregorianDateIsValid(date, c.args.u32()));
#pragma clang diagnostic pop
}
B32_THUNK(_CFURLCreateWithFileSystemPath) {
    c.args.ptr();
    NSString *path = (NSString *)bridge(c).toHost(c.args.ptr());
    int32_t style = c.args.i32();
    bool directory = c.args.u32() & 0xFF;
    if (!path) return c.ret(0);
    if (getenv("B32_TRACE_PATHS")) log("CFURLCreateWithFileSystemPath(\"%s\", style %d)", path.UTF8String, style);
    if (style == 1) {
        // An empty HFS path makes no URL (CoreFoundation's answer on macOS 26). FMOD Ex tests a sound in memory
        // as a file this way, and posixFromHFS would have made it the volume list, /Volumes (dive).
        if (!path.length) return c.ret(0);
        path = posixFromHFS(path);
        style = kCFURLPOSIXPathStyle;
    }
    CFURLRef url = CFURLCreateWithFileSystemPath(nullptr, (CFStringRef)path, CFURLPathStyle(style), directory);
    c.ret(url ? bridge(c).toGuest((id)url) : 0);
}
// CFStringRef CFURLCopyFileSystemPath(CFURLRef, CFURLPathStyle)
B32_THUNK(_CFURLCopyFileSystemPath) {
    CFURLRef url = (CFURLRef)bridge(c).toHost(c.args.ptr());
    int32_t style = c.args.i32();
    if (!url) return c.ret(0);
    CFStringRef path = CFURLCopyFileSystemPath(url, style == 1 ? kCFURLPOSIXPathStyle : CFURLPathStyle(style));
    if (path && style == 1) {
        NSString *hfs = hfsFromPOSIX((NSString *)path);
        CFRelease(path);
        path = (CFStringRef)[hfs copy];
    }
    c.ret(path ? bridge(c).toGuest((id)path) : 0);
}

namespace {
// Whether an array's or a set's callbacks { version, retain, release, copyDescription, equal, hash } leave its values as plain ones: none
// given, or a record with a description at most, as OmniFoundation's arrays of integers have (OmniDazzle appended a 0).
bool plainCallbacks(Call &c, GuestAddr callbacks, uint32_t words) {
    if (!callbacks) return true;
    for (uint32_t i = 1; i < words; i++)
        if (i != 3 && c.mem.read<uint32_t>(callbacks + i * 4)) return false;
    return callbacks != c.rt.dataSymbol("_kCFTypeArrayCallBacks") && callbacks != c.rt.dataSymbol("_kCFTypeSetCallBacks") &&
           callbacks != c.rt.dataSymbol("_kCFCopyStringSetCallBacks");
}
}  // namespace
B32_THUNK(_CFArrayCreate) {
    c.args.ptr();
    GuestAddr values = c.args.ptr();
    int32_t count = c.args.i32();
    bool raw = plainCallbacks(c, c.args.ptr(), 5);
    std::vector<const void *> items(size_t(std::max(count, 0)));
    for (int32_t i = 0; i < count; i++) items[size_t(i)] = hostValue(c, raw, c.mem.read<uint32_t>(values + uint32_t(i) * 4));
    CFArrayRef array = CFArrayCreate(nullptr, items.data(), count, raw ? nullptr : &kCFTypeArrayCallBacks);
    markRaw((id)array, raw ? kRawValues : 0);
    c.ret(bridge(c).toGuest((id)array));
}

// CFArrayRef CTFontCopyAvailableTables(CTFontRef, CTFontTableOptions): an array of plain numbers, the tables' tags.
B32_THUNK(_CTFontCopyAvailableTables) {
    auto font = (__bridge CTFontRef)bridge(c).toHost(c.args.ptr());
    const uint32_t options = c.args.u32();
    CFArrayRef tags = font ? CTFontCopyAvailableTables(font, options) : nullptr;
    if (tags) markRaw((id)tags, kRawValues);
    c.ret(bridge(c).toGuest((id)tags));
}

// CFSetRef CFSetCreate(CFAllocatorRef, const void **values, CFIndex count, const CFSetCallBacks *): with
// no callbacks the values are raw pointers, any others are taken for kCFTypeSetCallBacks.
B32_THUNK(_CFSetCreate) {
    c.args.ptr();
    GuestAddr values = c.args.ptr();
    int32_t count = c.args.i32();
    bool raw = plainCallbacks(c, c.args.ptr(), 6);
    std::vector<const void *> items(size_t(std::max(count, 0)));
    for (int32_t i = 0; i < count; i++) items[size_t(i)] = hostValue(c, raw, c.mem.read<uint32_t>(values + uint32_t(i) * 4));
    CFSetRef set = CFSetCreate(nullptr, items.data(), count, raw ? nullptr : &kCFTypeSetCallBacks);
    markRaw((id)set, raw ? kRawValues : 0);
    c.ret(bridge(c).toGuest((id)set));
}
B32_THUNK(_CFSetGetCount) { c.ret(uint32_t(CFSetGetCount((CFSetRef)bridge(c).toHost(c.args.ptr())))); }
// void CFSetGetValues(CFSetRef, const void **values)
B32_THUNK(_CFSetGetValues) {
    id set = bridge(c).toHost(c.args.ptr());
    GuestAddr out = c.args.ptr();
    bool raw = rawFlags(set) & kRawValues;
    std::vector<const void *> values(size_t(CFSetGetCount((CFSetRef)set)));
    CFSetGetValues((CFSetRef)set, values.data());
    for (size_t i = 0; i < values.size(); i++) c.mem.write<uint32_t>(out + uint32_t(i) * 4, guestValue(c, raw, values[i]));
}

// CFMutableArrayRef CFArrayCreateMutable(CFAllocatorRef, CFIndex capacity, const CFArrayCallBacks *)
B32_THUNK(_CFArrayCreateMutable) {
    c.args.ptr();
    CFIndex capacity = c.args.i32();
    bool raw = plainCallbacks(c, c.args.ptr(), 5);
    CFMutableArrayRef array = CFArrayCreateMutable(nullptr, capacity, raw ? nullptr : &kCFTypeArrayCallBacks);
    markRaw((id)array, raw ? kRawValues : 0);
    c.ret(bridge(c).toGuest((id)array));
}

namespace {

// A host callback that calls a guest callback function, as a libffi closure.
struct GuestCallback {
    enum Kind { Retain, Release, Equal, Hash } kind;
    GuestAddr fn;
    ffi_cif cif;
    ffi_type *args[2];
};

void callGuestCallback(ffi_cif *, void *ret, void **args, void *data) {
    auto *cb = static_cast<GuestCallback *>(data);
    auto arg = [&](int i) { return uint32_t(*static_cast<uintptr_t *>(args[i])); };
    Cpu &cpu = Runtime::threadCpu();
    switch (cb->kind) {
    case GuestCallback::Retain:  // const void *(CFAllocatorRef, const void *)
        *static_cast<void **>(ret) = reinterpret_cast<void *>(uintptr_t(uint32_t(cpu.call(cb->fn, {0, arg(1)}))));
        break;
    case GuestCallback::Release:  // void (CFAllocatorRef, const void *)
        cpu.call(cb->fn, {0, arg(1)});
        break;
    case GuestCallback::Equal:  // Boolean (const void *, const void *)
        *static_cast<ffi_arg *>(ret) = uint8_t(cpu.call(cb->fn, {arg(0), arg(1)}));
        break;
    case GuestCallback::Hash:  // CFHashCode (const void *)
        *static_cast<uint64_t *>(ret) = uint32_t(cpu.call(cb->fn, {arg(0)}));
        break;
    }
}

// The host function for the guest callback at `fn`, or null for none.
void *hostCallback(GuestAddr fn, GuestCallback::Kind kind) {
    if (!fn) return nullptr;
    auto *cb = new GuestCallback{kind, fn, {}, {&ffi_type_pointer, &ffi_type_pointer}};
    unsigned argc = kind == GuestCallback::Hash ? 1 : 2;
    ffi_type *ret = kind == GuestCallback::Retain ? &ffi_type_pointer : kind == GuestCallback::Release ? &ffi_type_void
                  : kind == GuestCallback::Equal  ? &ffi_type_uint8   : &ffi_type_uint64;
    void *code = nullptr;
    auto *closure = static_cast<ffi_closure *>(ffi_closure_alloc(sizeof(ffi_closure), &code));
    if (!closure || ffi_prep_cif(&cb->cif, FFI_DEFAULT_ABI, argc, ret, cb->args) != FFI_OK ||
        ffi_prep_closure_loc(closure, &cb->cif, callGuestCallback, cb, code) != FFI_OK)
        fatal("can't make a host callback for guest function 0x%08x", fn);
    return code;
}

// How a guest collection's callbacks are honoured.
enum class Callbacks { Objects, Plain, Guest };
Callbacks callbacksKind(Call &c, GuestAddr callbacks, const char *standard, const char *standard2 = nullptr) {
    if (!callbacks) return Callbacks::Plain;
    if (callbacks == c.rt.dataSymbol(standard) || (standard2 && callbacks == c.rt.dataSymbol(standard2)))
        return Callbacks::Objects;
    return Callbacks::Guest;
}

// Host versions of guest key and value callbacks
//   { version, retain, release, copyDescription, equal, hash },
// made once per guest callbacks structure.
const CFDictionaryKeyCallBacks *hostKeyCallbacks(Call &c, GuestAddr guest) {
    static std::mutex lock;
    static std::unordered_map<GuestAddr, CFDictionaryKeyCallBacks *> made;
    std::lock_guard guard(lock);
    if (auto it = made.find(guest); it != made.end()) return it->second;
    auto *cb = new CFDictionaryKeyCallBacks{};
    cb->retain = reinterpret_cast<CFDictionaryRetainCallBack>(hostCallback(c.mem.read<uint32_t>(guest + 4), GuestCallback::Retain));
    cb->release = reinterpret_cast<CFDictionaryReleaseCallBack>(hostCallback(c.mem.read<uint32_t>(guest + 8), GuestCallback::Release));
    cb->equal = reinterpret_cast<CFDictionaryEqualCallBack>(hostCallback(c.mem.read<uint32_t>(guest + 16), GuestCallback::Equal));
    cb->hash = reinterpret_cast<CFDictionaryHashCallBack>(hostCallback(c.mem.read<uint32_t>(guest + 20), GuestCallback::Hash));
    made[guest] = cb;
    return cb;
}
const CFDictionaryValueCallBacks *hostValueCallbacks(Call &c, GuestAddr guest) {
    static std::mutex lock;
    static std::unordered_map<GuestAddr, CFDictionaryValueCallBacks *> made;
    std::lock_guard guard(lock);
    if (auto it = made.find(guest); it != made.end()) return it->second;
    auto *cb = new CFDictionaryValueCallBacks{};
    cb->retain = reinterpret_cast<CFDictionaryRetainCallBack>(hostCallback(c.mem.read<uint32_t>(guest + 4), GuestCallback::Retain));
    cb->release = reinterpret_cast<CFDictionaryReleaseCallBack>(hostCallback(c.mem.read<uint32_t>(guest + 8), GuestCallback::Release));
    cb->equal = reinterpret_cast<CFDictionaryEqualCallBack>(hostCallback(c.mem.read<uint32_t>(guest + 16), GuestCallback::Equal));
    made[guest] = cb;
    return cb;
}

}  // namespace

// CFMutableDictionaryRef CFDictionaryCreateMutable(CFAllocatorRef, CFIndex capacity,
//     const CFDictionaryKeyCallBacks *, const CFDictionaryValueCallBacks *)
B32_THUNK(_CFDictionaryCreateMutable) {
    c.args.ptr();
    CFIndex capacity = c.args.i32();
    GuestAddr keyCallbacks = c.args.ptr(), valueCallbacks = c.args.ptr();
    Callbacks keys = callbacksKind(c, keyCallbacks, "_kCFTypeDictionaryKeyCallBacks", "_kCFCopyStringDictionaryKeyCallBacks");
    Callbacks values = callbacksKind(c, valueCallbacks, "_kCFTypeDictionaryValueCallBacks");
    const CFDictionaryKeyCallBacks *hostKeys = keys == Callbacks::Objects ? &kCFTypeDictionaryKeyCallBacks
                                             : keys == Callbacks::Guest   ? hostKeyCallbacks(c, keyCallbacks)
                                                                          : nullptr;
    const CFDictionaryValueCallBacks *hostValues = values == Callbacks::Objects ? &kCFTypeDictionaryValueCallBacks
                                                 : values == Callbacks::Guest   ? hostValueCallbacks(c, valueCallbacks)
                                                                                : nullptr;
    CFMutableDictionaryRef dict = CFDictionaryCreateMutable(nullptr, capacity, hostKeys, hostValues);
    markRaw((id)dict, (keys != Callbacks::Objects ? kRawKeys : 0) | (values != Callbacks::Objects ? kRawValues : 0));
    c.ret(bridge(c).toGuest((id)dict));
}

// CFDictionaryRef CFDictionaryCreate(CFAllocatorRef, const void **keys, const void **values, CFIndex count,
//     const CFDictionaryKeyCallBacks *, const CFDictionaryValueCallBacks *)
B32_THUNK(_CFDictionaryCreate) {
    c.args.ptr();
    GuestAddr keyList = c.args.ptr(), valueList = c.args.ptr();
    int32_t count = c.args.i32();
    GuestAddr keyCallbacks = c.args.ptr(), valueCallbacks = c.args.ptr();
    Callbacks keys = callbacksKind(c, keyCallbacks, "_kCFTypeDictionaryKeyCallBacks", "_kCFCopyStringDictionaryKeyCallBacks");
    Callbacks values = callbacksKind(c, valueCallbacks, "_kCFTypeDictionaryValueCallBacks");
    const CFDictionaryKeyCallBacks *hostKeys = keys == Callbacks::Objects ? &kCFTypeDictionaryKeyCallBacks
                                             : keys == Callbacks::Guest   ? hostKeyCallbacks(c, keyCallbacks)
                                                                          : nullptr;
    const CFDictionaryValueCallBacks *hostValues = values == Callbacks::Objects ? &kCFTypeDictionaryValueCallBacks
                                                 : values == Callbacks::Guest   ? hostValueCallbacks(c, valueCallbacks)
                                                                                : nullptr;
    bool rawKeys = keys != Callbacks::Objects, rawValues = values != Callbacks::Objects;
    std::vector<const void *> k(size_t(std::max(count, 0))), v(k.size());
    for (int32_t i = 0; i < count; i++) {
        k[size_t(i)] = hostValue(c, rawKeys, c.mem.read<uint32_t>(keyList + uint32_t(i) * 4));
        v[size_t(i)] = hostValue(c, rawValues, c.mem.read<uint32_t>(valueList + uint32_t(i) * 4));
    }
    CFDictionaryRef dict = CFDictionaryCreate(nullptr, k.data(), v.data(), count, hostKeys, hostValues);
    markRaw((id)dict, (rawKeys ? kRawKeys : 0) | (rawValues ? kRawValues : 0));
    c.ret(bridge(c).toGuest((id)dict));
}

B32_THUNK(_CFArrayGetValueAtIndex) {
    id array = bridge(c).toHost(c.args.ptr());
    c.ret(guestValue(c, rawFlags(array) & kRawValues, CFArrayGetValueAtIndex((CFArrayRef)array, c.args.i32())));
}
B32_THUNK(_CFArrayAppendValue) {
    id array = bridge(c).toHost(c.args.ptr());
    CFArrayAppendValue((CFMutableArrayRef)array, hostValue(c, rawFlags(array) & kRawValues, c.args.ptr()));
}
B32_THUNK(_CFArraySetValueAtIndex) {
    id array = bridge(c).toHost(c.args.ptr());
    CFIndex index = c.args.i32();
    CFArraySetValueAtIndex((CFMutableArrayRef)array, index, hostValue(c, rawFlags(array) & kRawValues, c.args.ptr()));
}
B32_THUNK(_CFArrayInsertValueAtIndex) {
    id array = bridge(c).toHost(c.args.ptr());
    CFIndex index = c.args.i32();
    CFArrayInsertValueAtIndex((CFMutableArrayRef)array, index, hostValue(c, rawFlags(array) & kRawValues, c.args.ptr()));
}
// CFIndex CFArrayGetFirstIndexOfValue(CFArrayRef, CFRange, const void *value)
B32_THUNK(_CFArrayGetFirstIndexOfValue) {
    id array = bridge(c).toHost(c.args.ptr());
    CFRange r = range(c);
    c.ret(uint32_t(CFArrayGetFirstIndexOfValue((CFArrayRef)array, r, hostValue(c, rawFlags(array) & kRawValues, c.args.ptr()))));
}

// Boolean CFArrayContainsValue(CFArrayRef, CFRange, const void *value)
B32_THUNK(_CFArrayContainsValue) {
    id array = bridge(c).toHost(c.args.ptr());
    CFRange r = range(c);
    c.ret(CFArrayContainsValue((CFArrayRef)array, r, hostValue(c, rawFlags(array) & kRawValues, c.args.ptr())) ? 1 : 0);
}
// CFIndex CFArrayGetCountOfValue(CFArrayRef, CFRange, const void *value)
// const uint8_t *CFUniCharGetBitmapPtrForPlane(uint32_t charset, uint32_t plane): the host's 8 KB bitmap of a
// set's characters in a plane, copied into the guest's heap the first time it's asked for.
B32_THUNK(_CFUniCharGetBitmapPtrForPlane) {
    static auto function = reinterpret_cast<const uint8_t *(*)(uint32_t, uint32_t)>(
        dlsym(RTLD_DEFAULT, "CFUniCharGetBitmapPtrForPlane"));
    static std::mutex lock;
    static std::map<std::pair<uint32_t, uint32_t>, GuestAddr> copies;
    uint32_t set = c.args.u32(), plane = c.args.u32();
    std::lock_guard guard(lock);
    auto it = copies.find({set, plane});
    if (it == copies.end()) {
        const uint8_t *bits = function ? function(set, plane) : nullptr;
        GuestAddr copy = 0;
        if (bits) {
            copy = c.heap.alloc(8192);
            c.mem.copyIn(copy, bits, 8192);
        }
        it = copies.emplace(std::make_pair(set, plane), copy).first;
    }
    c.ret(it->second);
}
// const void *CFUniCharGetUnicodePropertyDataForPlane(uint32_t property, uint32_t plane): a table the
// caller indexes itself, so it's copied into the guest's heap. The combining (0) and bidi (1) properties
// are byte tables whose first 256 bytes give each page's block, the first block being that index itself:
// table[(table[ch >> 8] << 8) + (ch & 0xFF)]. So it is (the largest block + 1) * 256 bytes. Any other
// property has a table of another shape, and has no answer here.
B32_THUNK(_CFUniCharGetUnicodePropertyDataForPlane) {
    static auto function = reinterpret_cast<const uint8_t *(*)(uint32_t, uint32_t)>(
        dlsym(RTLD_DEFAULT, "CFUniCharGetUnicodePropertyDataForPlane"));
    static std::mutex lock;
    static std::map<std::pair<uint32_t, uint32_t>, GuestAddr> copies;
    uint32_t property = c.args.u32(), plane = c.args.u32();
    std::lock_guard guard(lock);
    auto it = copies.find({property, plane});
    if (it == copies.end()) {
        const uint8_t *table = function && property <= 1 ? function(property, plane) : nullptr;
        GuestAddr copy = 0;
        if (table) {
            uint32_t blocks = 0;
            for (int i = 0; i < 256; i++) blocks = std::max<uint32_t>(blocks, table[i]);
            copy = c.heap.alloc((blocks + 1) * 256);
            c.mem.copyIn(copy, table, (blocks + 1) * 256);
        }
        it = copies.emplace(std::make_pair(property, plane), copy).first;
    }
    c.ret(it->second);
}

B32_THUNK(_CFArrayGetCountOfValue) {
    id array = bridge(c).toHost(c.args.ptr());
    CFRange r = range(c);
    c.ret(uint32_t(CFArrayGetCountOfValue((CFArrayRef)array, r, hostValue(c, rawFlags(array) & kRawValues, c.args.ptr()))));
}

// CFArrayRef CFArrayCreateCopy(CFAllocatorRef, CFArrayRef): the copy keeps the original's callbacks,
// so it holds raw values if the original did.
B32_THUNK(_CFArrayCreateCopy) {
    c.args.ptr();
    id array = bridge(c).toHost(c.args.ptr());
    id copy = (id)CFArrayCreateCopy(nullptr, (CFArrayRef)array);
    markRaw(copy, rawFlags(array));
    c.ret(bridge(c).toGuest(copy));
}

// void CFArrayGetValues(CFArrayRef, CFRange, const void **values)
B32_THUNK(_CFArrayGetValues) {
    id array = bridge(c).toHost(c.args.ptr());
    CFRange r = range(c);
    GuestAddr out = c.args.ptr();
    bool raw = rawFlags(array) & kRawValues;
    std::vector<const void *> values(size_t(r.length));
    CFArrayGetValues((CFArrayRef)array, r, values.data());
    for (CFIndex i = 0; i < r.length; i++) c.mem.write<uint32_t>(out + uint32_t(i) * 4, guestValue(c, raw, values[size_t(i)]));
}

// void CFDictionaryGetKeysAndValues(CFDictionaryRef, const void **keys, const void **values):
// either array may be NULL.
B32_THUNK(_CFDictionaryGetKeysAndValues) {
    id dict = bridge(c).toHost(c.args.ptr());
    GuestAddr outKeys = c.args.ptr(), outValues = c.args.ptr();
    int flags = rawFlags(dict);
    size_t count = size_t(CFDictionaryGetCount((CFDictionaryRef)dict));
    std::vector<const void *> keys(count), values(count);
    CFDictionaryGetKeysAndValues((CFDictionaryRef)dict, keys.data(), values.data());
    for (size_t i = 0; i < count; i++) {
        if (outKeys) c.mem.write<uint32_t>(outKeys + uint32_t(i) * 4, guestValue(c, flags & kRawKeys, keys[i]));
        if (outValues) c.mem.write<uint32_t>(outValues + uint32_t(i) * 4, guestValue(c, flags & kRawValues, values[i]));
    }
}

B32_THUNK(_CFDictionaryGetValue) {
    id dict = bridge(c).toHost(c.args.ptr());
    int flags = rawFlags(dict);
    const void *key = hostValue(c, flags & kRawKeys, c.args.ptr());
    c.ret(guestValue(c, flags & kRawValues, CFDictionaryGetValue((CFDictionaryRef)dict, key)));
}
B32_THUNK(_CFDictionarySetValue) {
    id dict = bridge(c).toHost(c.args.ptr());
    int flags = rawFlags(dict);
    const void *key = hostValue(c, flags & kRawKeys, c.args.ptr());
    CFDictionarySetValue((CFMutableDictionaryRef)dict, key, hostValue(c, flags & kRawValues, c.args.ptr()));
}
B32_THUNK(_CFDictionaryReplaceValue) {
    id dict = bridge(c).toHost(c.args.ptr());
    int flags = rawFlags(dict);
    const void *key = hostValue(c, flags & kRawKeys, c.args.ptr());
    CFDictionaryReplaceValue((CFMutableDictionaryRef)dict, key, hostValue(c, flags & kRawValues, c.args.ptr()));
}
B32_THUNK(_CFDictionaryAddValue) {
    id dict = bridge(c).toHost(c.args.ptr());
    int flags = rawFlags(dict);
    const void *key = hostValue(c, flags & kRawKeys, c.args.ptr());
    CFDictionaryAddValue((CFMutableDictionaryRef)dict, key, hostValue(c, flags & kRawValues, c.args.ptr()));
}
B32_THUNK(_CFDictionaryRemoveValue) {
    id dict = bridge(c).toHost(c.args.ptr());
    CFDictionaryRemoveValue((CFMutableDictionaryRef)dict, hostValue(c, rawFlags(dict) & kRawKeys, c.args.ptr()));
}
// Boolean CFDictionaryGetValueIfPresent(CFDictionaryRef, const void *key, const void **value)
B32_THUNK(_CFDictionaryGetValueIfPresent) {
    id dict = bridge(c).toHost(c.args.ptr());
    int flags = rawFlags(dict);
    const void *key = hostValue(c, flags & kRawKeys, c.args.ptr());
    GuestAddr out = c.args.ptr();
    const void *value = nullptr;
    Boolean found = CFDictionaryGetValueIfPresent((CFDictionaryRef)dict, key, &value);
    if (found && out) c.mem.write<uint32_t>(out, guestValue(c, flags & kRawValues, value));
    c.ret(found);
}

B32_THUNK(_CFDictionaryContainsKey) {
    id dict = bridge(c).toHost(c.args.ptr());
    c.ret(CFDictionaryContainsKey((CFDictionaryRef)dict, hostValue(c, rawFlags(dict) & kRawKeys, c.args.ptr())));
}
B32_THUNK(_CFDictionaryContainsValue) {
    id dict = bridge(c).toHost(c.args.ptr());
    c.ret(CFDictionaryContainsValue((CFDictionaryRef)dict, hostValue(c, rawFlags(dict) & kRawValues, c.args.ptr())));
}
// CFDictionaryRef CFDictionaryCreateCopy(CFAllocatorRef, CFDictionaryRef): keeps raw keys and values raw.
B32_THUNK(_CFDictionaryCreateCopy) {
    c.args.ptr();
    id dict = bridge(c).toHost(c.args.ptr());
    id copy = (id)CFDictionaryCreateCopy(nullptr, (CFDictionaryRef)dict);
    markRaw(copy, rawFlags(dict));
    c.ret(bridge(c).toGuest(copy));
}

// CFDataRef CFDataCreateWithBytesNoCopy(CFAllocatorRef, const UInt8 *, CFIndex, CFAllocatorRef deallocator)
// The bytes stay in guest memory, which never moves.
B32_THUNK(_CFDataCreateWithBytesNoCopy) {
    c.args.ptr();
    GuestAddr bytes = c.args.ptr();
    int32_t length = c.args.i32();
    c.args.ptr();  // the guest frees its own buffer; the host never deallocates guest memory
    CFDataRef data = CFDataCreateWithBytesNoCopy(nullptr, c.mem.ptr<UInt8>(bytes), length, kCFAllocatorNull);
    c.ret(bridge(c).toGuest((id)data));
}

// const UInt8 *CFDataGetBytePtr(CFDataRef): host storage is copied into guest
// memory owned by the data object (unless it already is guest memory).
B32_THUNK(_CFDataGetBytePtr) {
    NSData *data = (NSData *)bridge(c).toHost(c.args.ptr());
    const uint8_t *bytes = static_cast<const uint8_t *>(data.bytes);
    if (!bytes) {
        c.ret(0);
        return;
    }
    GuestMemory &mem = c.mem;
    if (bytes >= mem.base() && bytes < mem.base() + GuestMemory::kSize) {
        c.ret(mem.guestAddrOf(bytes));
        return;
    }
    c.ret(bridge(c).guestBytes(bytes, uint32_t(data.length), data));
}

// UInt8 *CFDataGetMutableBytePtr(CFMutableDataRef): the same guest buffer as -mutableBytes.
B32_THUNK(_CFDataGetMutableBytePtr) { c.ret(bridge(c).mutableBytes(bridge(c).toHost(c.args.ptr()))); }

// CFStringRef CFStringCreateWithBytesNoCopy(CFAllocatorRef, const UInt8 *bytes, CFIndex numBytes,
//     CFStringEncoding, Boolean isExternalRepresentation, CFAllocatorRef contentsDeallocator):
// a copy, since the host mustn't free guest memory with the deallocator.
B32_THUNK(_CFStringCreateWithBytesNoCopy) {
    c.args.ptr();
    GuestAddr bytes = c.args.ptr();
    CFIndex length = c.args.i32();
    CFStringEncoding encoding = c.args.u32();
    Boolean external = Boolean(c.args.u32());
    CFStringRef string = CFStringCreateWithBytes(nullptr, c.mem.ptr<UInt8>(bytes), length, encoding, external);
    c.ret(bridge(c).toGuest((id)string));
}

// void CFDataGetBytes(CFDataRef, CFRange, UInt8 *buffer)
B32_THUNK(_CFDataGetBytes) {
    CFDataRef data = (CFDataRef)bridge(c).toHost(c.args.ptr());
    CFRange r = range(c);
    CFDataGetBytes(data, r, c.mem.ptr<UInt8>(c.args.ptr()));
}

namespace {
// The long, CFIndex and NSInteger types are 32-bit in the guest, CGFloat a float: the type the host is asked for.
CFNumberType hostNumberType(CFNumberType type) {
    switch (type) {
    case kCFNumberLongType: case kCFNumberCFIndexType: case kCFNumberNSIntegerType: return kCFNumberSInt32Type;
    case kCFNumberCGFloatType: return kCFNumberFloat32Type;
    default: return type;
    }
}
// The value's size in the guest. It is moved as an integer of that size, so a PowerPC guest gets its own byte order.
uint32_t guestNumberSize(CFNumberType type) {
    switch (type) {
    case kCFNumberSInt8Type: case kCFNumberCharType: return 1;
    case kCFNumberSInt16Type: case kCFNumberShortType: return 2;
    case kCFNumberSInt64Type: case kCFNumberLongLongType: case kCFNumberFloat64Type: case kCFNumberDoubleType: return 8;
    default: return 4;
    }
}
}  // namespace

// Boolean CFNumberGetValue(CFNumberRef, CFNumberType, void *valuePtr)
B32_THUNK(_CFNumberGetValue) {
    CFNumberRef number = (CFNumberRef)bridge(c).toHost(c.args.ptr());
    CFNumberType type = CFNumberType(c.args.u32());
    GuestAddr out = c.args.ptr();
    alignas(8) uint8_t value[8] = {};
    Boolean ok = CFNumberGetValue(number, hostNumberType(type), value);
    switch (guestNumberSize(type)) {
    case 1: c.mem.write<uint8_t>(out, value[0]); break;
    case 2: { uint16_t v; std::memcpy(&v, value, 2); c.mem.write<uint16_t>(out, v); break; }
    case 8: { uint64_t v; std::memcpy(&v, value, 8); c.mem.write<uint64_t>(out, v); break; }
    default: { uint32_t v; std::memcpy(&v, value, 4); c.mem.write<uint32_t>(out, v); break; }
    }
    c.ret(ok);
}

// CFComparisonResult CFNumberCompare(CFNumberRef, CFNumberRef, void *context) (Gardenscapes)
B32_THUNK(_CFNumberCompare) {
    CFNumberRef number = (CFNumberRef)bridge(c).toHost(c.args.ptr());
    CFNumberRef other = (CFNumberRef)bridge(c).toHost(c.args.ptr());
    c.ret(number && other ? uint32_t(int32_t(CFNumberCompare(number, other, nullptr))) : 0);
}
// CFNumberType CFNumberGetType(CFNumberRef): types whose size differs in the
// guest (long, CFIndex, NSInteger, CGFloat are 64-bit here) are reported by
// their explicit 64-bit names, which mean the same in both.
B32_THUNK(_CFNumberGetType) {
    CFNumberType type = CFNumberGetType((CFNumberRef)bridge(c).toHost(c.args.ptr()));
    switch (type) {
    case kCFNumberLongType: case kCFNumberCFIndexType: case kCFNumberNSIntegerType: type = kCFNumberSInt64Type; break;
    case kCFNumberCGFloatType: type = kCFNumberFloat64Type; break;
    default: break;
    }
    c.ret(uint32_t(type));
}
// CFIndex CFNumberGetByteSize(CFNumberRef): after that translation, the sizes agree.
B32_THUNK(_CFNumberGetByteSize) { c.ret(uint32_t(CFNumberGetByteSize((CFNumberRef)bridge(c).toHost(c.args.ptr())))); }

// CFNumberRef CFNumberCreate(CFAllocatorRef, CFNumberType, const void *valuePtr)
B32_THUNK(_CFNumberCreate) {
    c.args.ptr();
    CFNumberType type = CFNumberType(c.args.u32());
    GuestAddr in = c.args.ptr();
    alignas(8) uint8_t value[8] = {};
    switch (guestNumberSize(type)) {
    case 1: value[0] = c.mem.read<uint8_t>(in); break;
    case 2: { uint16_t v = c.mem.read<uint16_t>(in); std::memcpy(value, &v, 2); break; }
    case 8: { uint64_t v = c.mem.read<uint64_t>(in); std::memcpy(value, &v, 8); break; }
    default: { uint32_t v = c.mem.read<uint32_t>(in); std::memcpy(value, &v, 4); break; }
    }
    CFNumberRef number = CFNumberCreate(nullptr, hostNumberType(type), value);
    c.ret(bridge(c).toGuest((id)number));
}

// --- CFNetServices (Bonjour): services and browsers are the host's, and nothing is announced, searched for or resolved, so macOS has no question about the
// local network. A service that was none ended XBMC, which releases it when it could not be announced.
B32_THUNK(_CFNetServiceBrowserCreate) {
    CFNetServiceClientContext context = {};
    CFNetServiceBrowserRef browser = CFNetServiceBrowserCreate(nullptr, [](CFNetServiceBrowserRef, CFOptionFlags, CFTypeRef, CFStreamError *, void *) {}, &context);
    c.ret(browser ? bridge(c).toGuest((id)browser) : 0);
}
// CFNetServiceRef CFNetServiceCreate(CFAllocatorRef, CFStringRef domain, CFStringRef type, CFStringRef name, SInt32 port)
B32_THUNK(_CFNetServiceCreate) {
    c.args.ptr();
    auto text = [&] {
        id value = bridge(c).toHost(c.args.ptr());
        return (CFStringRef)([value isKindOfClass:NSString.class] ? value : @"");
    };
    CFStringRef domain = text(), type = text(), name = text();
    const int32_t port = c.args.i32();
    CFNetServiceRef service = CFNetServiceCreate(nullptr, domain, type, name, port);
    c.ret(service ? bridge(c).toGuest((id)service) : 0);
}
// Boolean CFNetServiceBrowserSearchForServices(browser, domain, type, CFStreamError *), ...StopSearch(browser, CFStreamError *),
// CFNetServiceResolveWithTimeout(service, CFTimeInterval, CFStreamError *)
B32_THUNK(_CFNetServiceBrowserSearchForServices) { c.ret(0); }
B32_THUNK(_CFNetServiceBrowserStopSearch) {}
B32_THUNK(_CFNetServiceResolveWithTimeout) { c.ret(0); }

// An SInt32, not an object.
// const CFTimeInterval kCFAbsoluteTimeIntervalSince1904, CFDateRef CFDateFormatterCreateDateFromString(allocator, formatter,
// string, CFRange *range), and Boolean CFHostSetClient(host, callback, context): no host lookup reports here (DiskCatalogMaker).
B32_DATA(_kCFAbsoluteTimeIntervalSince1904, 8) { rt.mem().write<double>(addr, kCFAbsoluteTimeIntervalSince1904); }
B32_THUNK(_CFDateFormatterCreateDateFromString) {
    c.args.ptr();
    CFDateFormatterRef formatter = (__bridge CFDateFormatterRef)c.rt.bridge().toHost(c.args.ptr());
    CFStringRef text = (__bridge CFStringRef)c.rt.bridge().toHost(c.args.ptr());
    GuestAddr range = c.args.ptr();
    if (!formatter || !text) return c.ret(0);
    CFRange used = range ? CFRangeMake(c.mem.read<int32_t>(range), c.mem.read<int32_t>(range + 4)) : CFRangeMake(0, CFStringGetLength(text));
    CFDateRef date = CFDateFormatterCreateDateFromString(kCFAllocatorDefault, formatter, text, &used);
    if (range) c.mem.write<int32_t>(range, int32_t(used.location)), c.mem.write<int32_t>(range + 4, int32_t(used.length));
    c.ret(date ? c.rt.bridge().toGuest((__bridge id)date) : 0);
}
B32_THUNK(_CFHostSetClient) { c.ret(0); }
B32_DATA(_kCFStreamErrorDomainNetServices, 4) { rt.mem().write<int32_t>(addr, kCFStreamErrorDomainNetServices); }

// --- constants ------------------------------------------------------------------------------

B32_OBJC_CONSTANT(kCFAllocatorDefault)
B32_OBJC_CONSTANT(kCFAllocatorNull)
B32_OBJC_CONSTANT(kCFAllocatorSystemDefault)
B32_OBJC_CONSTANT(kCFBooleanTrue)
B32_OBJC_CONSTANT(kCFBooleanFalse)
B32_OBJC_CONSTANT(kCFRunLoopCommonModes)
B32_OBJC_CONSTANT(kCFRunLoopDefaultMode)
B32_OBJC_CONSTANT(kCFPreferencesCurrentApplication)
B32_OBJC_CONSTANT(kCFPreferencesCurrentUser)
B32_OBJC_CONSTANT(kCFPreferencesAnyHost)
B32_OBJC_CONSTANT(NSFileSystemFreeSize)
B32_OBJC_CONSTANT(NSFileModificationDate)
B32_OBJC_CONSTANT(NSGregorianCalendar)
B32_OBJC_CONSTANT(NSLocalizedDescriptionKey)
B32_OBJC_CONSTANT(NSUnderlyingErrorKey)
B32_OBJC_CONSTANT(NSLocaleCountryCode)

// --- run loop timers ---------------------------------------------------------------------

namespace {
struct GuestTimer {
    GuestAddr callout;
    GuestAddr info;
    GuestAddr timer;  // the guest's reference to the timer
    uint32_t context[5];  // the guest's context as it gave it, for CFRunLoopTimerGetContext
};

std::mutex guestTimersLock;
std::unordered_set<GuestTimer *> guestTimers;

void timerFired(CFRunLoopTimerRef, void *data) {
    auto *t = static_cast<GuestTimer *>(data);
    Runtime::threadCpu().call(t->callout, {t->timer, t->info});
}
}  // namespace

// CFRunLoopTimerRef CFRunLoopTimerCreate(CFAllocatorRef, CFAbsoluteTime fireDate,
//     CFTimeInterval interval, CFOptionFlags, CFIndex order, CFRunLoopTimerCallBack,
//     CFRunLoopTimerContext *)
// The guest context is { version, info, retain, release, copyDescription }. The timer calls back with info alone
// (games pass plain pointers), and the five words are kept for CFRunLoopTimerGetContext.
B32_THUNK(_CFRunLoopTimerCreate) {
    c.args.ptr();
    CFAbsoluteTime fireDate = c.args.f64();
    CFTimeInterval interval = c.args.f64();
    CFOptionFlags flags = c.args.u32();
    CFIndex order = c.args.i32();
    auto *t = new GuestTimer{c.args.ptr(), 0, 0, {}};
    if (GuestAddr context = c.args.ptr()) {
        for (int i = 0; i < 5; i++) t->context[i] = c.mem.read<uint32_t>(context + 4 * i);
        t->info = t->context[1];
    }
    {
        std::lock_guard<std::mutex> lock(guestTimersLock);
        guestTimers.insert(t);
    }
    CFRunLoopTimerContext context = {0, t, nullptr, nullptr, nullptr};
    CFRunLoopTimerRef timer = CFRunLoopTimerCreate(nullptr, fireDate, interval, flags, order, timerFired, &context);
    t->timer = bridge(c).toGuest((id)timer);
    c.ret(t->timer);
}

#if B32_GUEST_MAC
// FSEventStreamRef FSEventStreamCreate(CFAllocatorRef, FSEventStreamCallback, FSEventStreamContext *, CFArrayRef paths,
//     FSEventStreamEventId sinceWhen, CFTimeInterval latency, FSEventStreamCreateFlags): a host stream whose events go to
// the guest's callback(stream, info, count, paths, flags, ids) on the run loop it is scheduled with. The paths are C
// strings, or an array with kFSEventStreamCreateFlagUseCFTypes (1). The stream is a handle, as the other calls for it
// have it (forwarded_calls.mm). With no such call, Apeiron X releases two strings it never made.
namespace {
struct GuestFileEvents {
    Runtime *rt;
    GuestAddr callback, info;
    bool cfTypes;
};
void fileEventsCame(ConstFSEventStreamRef stream, void *data, size_t count, void *paths, const FSEventStreamEventFlags *flags,
                    const FSEventStreamEventId *ids) {
    auto *e = static_cast<GuestFileEvents *>(data);
    Runtime &rt = *e->rt;
    std::vector<GuestAddr> blocks;
    auto block = [&](size_t size) {
        blocks.push_back(rt.heap().calloc(1, uint32_t(std::max<size_t>(size, 4))));
        return blocks.back();
    };
    GuestAddr guestPaths;
    if (e->cfTypes) {
        guestPaths = rt.bridge().toGuest((id)paths);
    } else {
        guestPaths = block(count * 4);
        for (size_t i = 0; i < count; i++) {
            const char *path = static_cast<const char *const *>(paths)[i];
            GuestAddr copy = block(std::strlen(path) + 1);
            std::memcpy(rt.mem().ptr<char>(copy), path, std::strlen(path) + 1);
            rt.mem().write<uint32_t>(guestPaths + uint32_t(i) * 4, copy);
        }
    }
    GuestAddr guestFlags = block(count * 4), guestIds = block(count * 8);
    for (size_t i = 0; i < count; i++) {
        rt.mem().write<uint32_t>(guestFlags + uint32_t(i) * 4, flags[i]);
        rt.mem().write<uint64_t>(guestIds + uint32_t(i) * 8, ids[i]);
    }
    Runtime::threadCpu().call(e->callback, {hostHandle(const_cast<void *>(static_cast<const void *>(stream))), e->info, uint32_t(count),
                                            guestPaths, guestFlags, guestIds});
    for (GuestAddr b : blocks) rt.heap().free(b);
}
}  // namespace
B32_THUNK(_FSEventStreamCreate) {
    c.args.ptr();
    GuestAddr callback = c.args.ptr(), context = c.args.ptr();
    auto paths = (__bridge CFArrayRef)c.rt.bridge().toHost(c.args.ptr());
    FSEventStreamEventId since = c.args.u64();
    CFTimeInterval latency = c.args.f64();
    FSEventStreamCreateFlags flags = c.args.u32();
    if (!callback || !paths) return c.ret(0);
    // An array made with no callbacks holds the guest's references as they are (Apeiron X's).
    NSMutableArray *watched = [NSMutableArray array];
    for (CFIndex i = 0; i < CFArrayGetCount(paths); i++) {
        auto value = uintptr_t(CFArrayGetValueAtIndex(paths, i));
        id path = value >> 32 ? (id)value : c.rt.bridge().toHost(GuestAddr(value));
        if ([path isKindOfClass:NSString.class]) [watched addObject:path];
    }
    if (!watched.count) return c.ret(0);
    auto *e = new GuestFileEvents{&c.rt, callback, context ? c.mem.read<uint32_t>(context + 4) : 0, (flags & 1) != 0};
    FSEventStreamContext host = {0, e, nullptr, [](const void *info) { delete static_cast<const GuestFileEvents *>(info); }, nullptr};
    FSEventStreamRef stream = FSEventStreamCreate(nullptr, fileEventsCame, &host, (CFArrayRef)watched, since, latency, flags);
    c.ret(stream ? hostHandle(stream) : 0);
}
#endif

// void CFRunLoopTimerGetContext(CFRunLoopTimerRef, CFRunLoopTimerContext *): the guest's context as
// CFRunLoopTimerCreate had it (Velvet Assassin's eON timers). A timer made some other way, by NSTimer and the
// like, gives a context of zeros.
B32_THUNK(_CFRunLoopTimerGetContext) {
    auto timer = (__bridge CFRunLoopTimerRef)c.rt.bridge().toHost(c.args.ptr());
    GuestAddr out = c.args.ptr();
    if (!out) return;
    uint32_t words[5] = {};
    if (timer) {
        CFRunLoopTimerContext host = {};
        CFRunLoopTimerGetContext(timer, &host);
        auto *t = static_cast<GuestTimer *>(host.info);
        std::lock_guard<std::mutex> lock(guestTimersLock);
        if (guestTimers.count(t)) std::copy(t->context, t->context + 5, words);
    }
    for (int i = 0; i < 5; i++) c.mem.write<uint32_t>(out + 4 * i, words[i]);
}

// --- sockets ----------------------------------------------------------------------------------------
// A CFSocket is the host's, as the guest's object; the guest's callout is called on the thread whose run loop has the
// socket's source, as CFSocketCallBack(s, type, address, data, info). Its data is guest memory or a guest object, by
// type: the accepted socket's native handle (accept), the error as an SInt32 (connect, NULL when it succeeds), the
// CFData read (data), NULL otherwise. The CFSocket calls with no callout (CFSocketGetNative, CFSocketInvalidate, the
// run loop source and the rest) are forwarded_calls.mm's (netPong, Apple's TCPServer sample).

namespace {
struct GuestSocket {
    GuestAddr callout;
    GuestAddr info;
};

void socketEvent(CFSocketRef s, CFSocketCallBackType type, CFDataRef address, const void *data, void *context) {
    auto *g = static_cast<GuestSocket *>(context);
    if (!g->callout) return;
    objc::Bridge &b = *objc::Bridge::shared();
    Runtime &rt = b.runtime();
    GuestAddr guestData = 0, scratch = 0;
    if (type == kCFSocketAcceptCallBack && data) {
        guestData = scratch = rt.heap().alloc(4);
        rt.mem().write<int32_t>(guestData, *static_cast<const CFSocketNativeHandle *>(data));
    } else if (type == kCFSocketConnectCallBack && data) {
        guestData = scratch = rt.heap().alloc(4);
        rt.mem().write<int32_t>(guestData, *static_cast<const SInt32 *>(data));
    } else if (type == kCFSocketDataCallBack && data) {
        guestData = b.toGuest((id)data);
    }
    Runtime::threadCpu().call(g->callout, {b.toGuest((id)s), uint32_t(type), address ? b.toGuest((id)address) : 0,
                                           guestData, g->info});
    if (scratch) rt.heap().free(scratch);
}

GuestSocket *guestSocket(Call &c, GuestAddr callout, GuestAddr context) {
    return new GuestSocket{callout, context ? c.mem.read<uint32_t>(context + 4) : 0};
}
}  // namespace

// CFSocketRef CFSocketCreate(CFAllocatorRef, SInt32 family, SInt32 type, SInt32 protocol, CFOptionFlags callBackTypes,
//     CFSocketCallBack, const CFSocketContext *)
// The guest context is { version, info, retain, release, copyDescription }; only info is kept.
B32_THUNK(_CFSocketCreate) {
    c.args.ptr();
    SInt32 family = c.args.i32(), type = c.args.i32(), protocol = c.args.i32();
    CFOptionFlags types = c.args.u32();
    GuestAddr callout = c.args.ptr(), context = c.args.ptr();
    CFSocketContext hostContext = {0, guestSocket(c, callout, context), nullptr, nullptr, nullptr};
    CFSocketRef s = CFSocketCreate(nullptr, family, type, protocol, types, socketEvent, &hostContext);
    c.ret(s ? bridge(c).toGuest((id)s) : 0);
}
// CFSocketRef CFSocketCreateWithNative(CFAllocatorRef, CFSocketNativeHandle, CFOptionFlags, CFSocketCallBack,
//     const CFSocketContext *)
B32_THUNK(_CFSocketCreateWithNative) {
    c.args.ptr();
    CFSocketNativeHandle sock = c.args.i32();
    CFOptionFlags types = c.args.u32();
    GuestAddr callout = c.args.ptr(), context = c.args.ptr();
    CFSocketContext hostContext = {0, guestSocket(c, callout, context), nullptr, nullptr, nullptr};
    CFSocketRef s = CFSocketCreateWithNative(nullptr, sock, types, socketEvent, &hostContext);
    c.ret(s ? bridge(c).toGuest((id)s) : 0);
}
// CFSocketRef CFSocketCreateWithSocketSignature(CFAllocatorRef, const CFSocketSignature *, CFOptionFlags, CFSocketCallBack,
//     const CFSocketContext *): the guest's signature is { SInt32 family, type, protocol; CFDataRef address }, 16
// bytes. The socket is made and bound to the address (Emma and the Inventor).
B32_THUNK(_CFSocketCreateWithSocketSignature) {
    c.args.ptr();
    GuestAddr signature = c.args.ptr();
    CFOptionFlags types = c.args.u32();
    GuestAddr callout = c.args.ptr(), context = c.args.ptr();
    GuestAddr address = c.mem.read<uint32_t>(signature + 12);
    CFSocketSignature host = {c.mem.read<int32_t>(signature), c.mem.read<int32_t>(signature + 4),
                              c.mem.read<int32_t>(signature + 8), address ? (CFDataRef)bridge(c).toHost(address) : nullptr};
    CFSocketContext hostContext = {0, guestSocket(c, callout, context), nullptr, nullptr, nullptr};
    CFSocketRef s = CFSocketCreateWithSocketSignature(nullptr, &host, types, socketEvent, &hostContext);
    c.ret(s ? bridge(c).toGuest((id)s) : 0);
}
// Boolean CFHostStartInfoResolution(CFHostRef, CFHostInfoType, CFStreamError *): resolved here and now, as with no
// client set. The guest's CFStreamError is { CFIndex domain; SInt32 error }, two 32-bit words.
B32_THUNK(_CFHostStartInfoResolution) {
    auto host = (CFHostRef)bridge(c).toHost(c.args.ptr());
    auto info = CFHostInfoType(c.args.i32());
    GuestAddr errorOut = c.args.ptr();
    CFStreamError error = {0, 0};
    Boolean done = host ? CFHostStartInfoResolution(host, info, &error) : false;
    if (errorOut) {
        c.mem.write<int32_t>(errorOut, int32_t(error.domain));
        c.mem.write<int32_t>(errorOut + 4, error.error);
    }
    c.ret(uint32_t(done));
}
// CFSocketError CFSocketSetAddress(CFSocketRef, CFDataRef address): the address's bytes are a sockaddr, laid out
// the same for the guest and the host.
B32_THUNK(_CFSocketSetAddress) {
    auto s = (CFSocketRef)bridge(c).toHost(c.args.ptr());
    auto address = (CFDataRef)bridge(c).toHost(c.args.ptr());
    c.ret(uint32_t(CFSocketSetAddress(s, address)));
}
// CFSocketError CFSocketConnectToAddress(CFSocketRef, CFDataRef address, CFTimeInterval timeout)
B32_THUNK(_CFSocketConnectToAddress) {
    auto s = (CFSocketRef)bridge(c).toHost(c.args.ptr());
    auto address = (CFDataRef)bridge(c).toHost(c.args.ptr());
    CFTimeInterval timeout = c.args.f64();
    c.ret(uint32_t(CFSocketConnectToAddress(s, address, timeout)));
}
// CFSocketError CFSocketSendData(CFSocketRef, CFDataRef address, CFDataRef data, CFTimeInterval timeout)
B32_THUNK(_CFSocketSendData) {
    auto s = (CFSocketRef)bridge(c).toHost(c.args.ptr());
    GuestAddr address = c.args.ptr(), data = c.args.ptr();
    CFTimeInterval timeout = c.args.f64();
    c.ret(uint32_t(CFSocketSendData(s, address ? (CFDataRef)bridge(c).toHost(address) : nullptr,
                                    (CFDataRef)bridge(c).toHost(data), timeout)));
}
// void CFStreamCreatePairWithSocket(CFAllocatorRef, CFSocketNativeHandle, CFReadStreamRef *, CFWriteStreamRef *)
B32_THUNK(_CFStreamCreatePairWithSocket) {
    c.args.ptr();
    CFSocketNativeHandle sock = c.args.i32();
    GuestAddr readOut = c.args.ptr(), writeOut = c.args.ptr();
    CFReadStreamRef read = nullptr;
    CFWriteStreamRef write = nullptr;
    CFStreamCreatePairWithSocket(nullptr, sock, readOut ? &read : nullptr, writeOut ? &write : nullptr);
    if (readOut) c.mem.write<uint32_t>(readOut, read ? bridge(c).toGuest((id)read) : 0);
    if (writeOut) c.mem.write<uint32_t>(writeOut, write ? bridge(c).toGuest((id)write) : 0);
}
B32_OBJC_CONSTANT(kCFStreamPropertyShouldCloseNativeSocket)
B32_OBJC_CONSTANT(kCFStreamPropertySocketNativeHandle)

// --- the rest of CFString and CFArray -----------------------------------------------------------------

// const UniChar *CFStringGetCharactersPtr(CFStringRef): the characters of a text of up to 4096, as a copy in guest memory that lasts as long as the
// string. For a longer one no pointer, as any string may answer (CFString.h), so that a program that calls this for each character does not have the
// text copied each time. macOS has no pointer for most strings now, where a formatted one gave it on the systems of the time, and code of the
// time reads it unchecked: Panorama Maker 5 names its temporary files so, and with no name each was the one there already, for ever.
B32_THUNK(_CFStringGetCharactersPtr) {
    constexpr CFIndex kLongest = 4096;
    static char keptKey;                                  // an NSNumber: the copy's address, then its length
    static std::map<std::vector<UniChar>, GuestAddr> shared;  // for strings that are no objects of their own (tagged pointers)
    static std::mutex lock;
    CFStringRef string = (CFStringRef)bridge(c).toHost(c.args.ptr());
    if (!string || CFGetTypeID(string) != CFStringGetTypeID()) return c.ret(0);
    const CFIndex length = CFStringGetLength(string);
    if (length > kLongest) return c.ret(0);
    std::vector<UniChar> text(size_t(length) + 1, 0);
    CFStringGetCharacters(string, CFRangeMake(0, length), text.data());
    std::lock_guard guard(lock);
    GuestAddr copy = 0;
    if (intptr_t(string) < 0) {
        GuestAddr &at = shared[text];
        if (!at) at = c.heap.alloc(uint32_t(text.size() * 2));
        copy = at;
    } else {
        NSNumber *kept = objc_getAssociatedObject((id)string, &keptKey);
        if (kept && uint32_t(kept.unsignedLongLongValue) == uint32_t(length)) copy = GuestAddr(kept.unsignedLongLongValue >> 32);
        if (!copy) {
            copy = bridge(c).guestBytes(text.data(), uint32_t(text.size() * 2), (id)string);
            objc_setAssociatedObject((id)string, &keptKey, @((unsigned long long)(copy) << 32 | uint32_t(length)), OBJC_ASSOCIATION_RETAIN);
        }
    }
    c.mem.writeArray<UniChar>(copy, text.data(), uint32_t(text.size()));
    c.ret(copy);
}

// CFMachPortRef CFMachPortCreate(CFAllocatorRef, CFMachPortCallBack, CFMachPortContext *, Boolean *shouldFree): a
// host port with a receive right, as the guest's object. A guest callback isn't called: messages to the port go
// nowhere. Allegro 4 makes one only to register it with the bootstrap server (darwin.cpp, bootstrap_register).
namespace {
void ignoreMachMessage(CFMachPortRef, void *, CFIndex, void *) {}
}  // namespace
B32_THUNK(_CFMachPortCreate) {
    c.args.ptr();
    GuestAddr callback = c.args.ptr();
    c.args.ptr();
    GuestAddr shouldFree = c.args.ptr();
    if (callback) log("CFMachPortCreate: the guest's callback 0x%08x won't be called", callback);
    CFMachPortRef port = CFMachPortCreate(kCFAllocatorDefault, ignoreMachMessage, nullptr, nullptr);
    if (shouldFree) c.mem.write<uint8_t>(shouldFree, 0);
    c.ret(port ? bridge(c).toGuest((id)port) : 0);  // the guest owns the +1, as CFMachPortCreate gives it
}

// CFStringRef CFStringCreateWithFormat(CFAllocatorRef, CFDictionaryRef options, CFStringRef format, ...)
B32_THUNK(_CFStringCreateWithFormat) {
    c.args.ptr();
    c.args.ptr();
    NSString *format = (NSString *)bridge(c).toHost(c.args.ptr());
    std::string s = formatGuest(c, format.UTF8String, c.args, objc::describeObject);
    c.ret(bridge(c).toGuest([[NSString alloc] initWithUTF8String:b32::asText(s).c_str()]));
}

// void CFStringGetCharacters(CFStringRef, CFRange, UniChar *buffer): the guest's CFRange is two words.
// The range is clamped to the string: a guest reading a fixed 256 characters out of a shorter one
// (a name into a Str255) was fine in the era, where today's CFString throws instead.
B32_THUNK(_CFStringGetCharacters) {
    auto string = (CFStringRef)bridge(c).toHost(c.args.ptr());
    CFIndex location = c.args.i32(), length = c.args.i32();
    GuestAddr out = c.args.ptr();
    CFIndex size = string ? CFStringGetLength(string) : 0;
    if (length < 0 || location < 0 || location > size) length = 0;
    else length = std::min(length, size - location);
    std::vector<UniChar> characters(size_t(std::max<CFIndex>(length, 0)));
    CFStringGetCharacters(string, CFRangeMake(location, length), characters.data());
    c.mem.writeArray<UniChar>(out, characters.data(), characters.size());
}

// CFStringRef CFStringCreateWithCharacters(CFAllocatorRef, const UniChar *, CFIndex) and void
// CFStringAppendCharacters(CFMutableStringRef, const UniChar *, CFIndex): the characters read in the guest's byte
// order (a PowerPC program's are big-endian; passed as they were, REALbasic's folder names came out "䴀愀挀伀匀" for
// "MacOS").
B32_THUNK(_CFStringCreateWithCharacters) {
    c.args.ptr();
    GuestAddr chars = c.args.ptr();
    CFIndex length = std::max<CFIndex>(c.args.i32(), 0);
    std::vector<UniChar> text = c.mem.readArray<UniChar>(chars, size_t(length));
    c.ret(bridge(c).toGuest((id)CFStringCreateWithCharacters(nullptr, text.data(), length)));
}
B32_THUNK(_CFStringAppendCharacters) {
    auto string = (CFMutableStringRef)bridge(c).toHost(c.args.ptr());
    GuestAddr chars = c.args.ptr();
    CFIndex length = std::max<CFIndex>(c.args.i32(), 0);
    std::vector<UniChar> text = c.mem.readArray<UniChar>(chars, size_t(length));
    if (string) CFStringAppendCharacters(string, text.data(), length);
}

// CFRange CFStringFind(CFStringRef, CFStringRef toFind, CFStringCompareFlags): an 8-byte struct, which i386 returns
// in eax:edx. The location alone left the length unset (py2app's bootstrap builds its framework path from both:
// gw0rp).
B32_THUNK(_CFStringFind) {
    auto string = (CFStringRef)bridge(c).toHost(c.args.ptr());
    auto toFind = (CFStringRef)bridge(c).toHost(c.args.ptr());
    CFStringCompareFlags flags = c.args.u32();
    CFRange r = string && toFind ? CFStringFind(string, toFind, flags) : CFRangeMake(kCFNotFound, 0);
    c.ret64(uint64_t(uint32_t(r.location)) | (uint64_t(uint32_t(r.length)) << 32));
}
// Boolean CFStringFindWithOptions(CFStringRef, CFStringRef toFind, CFRange rangeToSearch,
//                                 CFStringCompareFlags, CFRange *result)
B32_THUNK(_CFStringFindWithOptions) {
    auto string = (CFStringRef)bridge(c).toHost(c.args.ptr());
    auto toFind = (CFStringRef)bridge(c).toHost(c.args.ptr());
    CFIndex location = c.args.i32(), length = c.args.i32();
    CFStringCompareFlags flags = c.args.u32();
    GuestAddr resultOut = c.args.ptr();
    CFRange found;
    Boolean ok = CFStringFindWithOptions(string, toFind, CFRangeMake(location, length), flags, &found);
    if (ok && resultOut) {
        c.mem.write<int32_t>(resultOut, int32_t(found.location));
        c.mem.write<int32_t>(resultOut + 4, int32_t(found.length));
    }
    c.ret(ok);
}

// CFStringRef CFStringCreateWithFormatAndArguments(CFAllocatorRef, CFDictionaryRef options, CFStringRef format, va_list)
B32_THUNK(_CFStringCreateWithFormatAndArguments) {
    c.args.ptr();
    c.args.ptr();
    NSString *format = (NSString *)bridge(c).toHost(c.args.ptr());
    Args va = Args::fromVaList(c.cpu, c.args.ptr());
    std::string s = formatGuest(c, format.UTF8String, va, objc::describeObject);
    c.ret(bridge(c).toGuest([[NSString alloc] initWithUTF8String:b32::asText(s).c_str()]));
}

// void CFStringAppendFormat(CFMutableStringRef, CFDictionaryRef options, CFStringRef format, ...)
B32_THUNK(_CFStringAppendFormat) {
    auto *string = (NSMutableString *)bridge(c).toHost(c.args.ptr());
    c.args.ptr();
    NSString *format = (NSString *)bridge(c).toHost(c.args.ptr());
    std::string s = formatGuest(c, format.UTF8String, c.args, objc::describeObject);
    [string appendString:[NSString stringWithUTF8String:b32::asText(s).c_str()]];
}

// Boolean CFStringTransform(CFMutableStringRef, CFRange *range, CFStringRef transform, Boolean reverse):
// the guest's CFRange is two 32-bit words.
B32_THUNK(_CFStringTransform) {
    auto string = (CFMutableStringRef)bridge(c).toHost(c.args.ptr());
    GuestAddr rangeAddr = c.args.ptr();
    auto transform = (CFStringRef)bridge(c).toHost(c.args.ptr());
    Boolean reverse = c.args.u32() != 0;
    CFRange range;
    if (rangeAddr) range = CFRangeMake(c.mem.read<int32_t>(rangeAddr), c.mem.read<int32_t>(rangeAddr + 4));
    Boolean ok = CFStringTransform(string, rangeAddr ? &range : nullptr, transform, reverse);
    if (rangeAddr) {
        c.mem.write<int32_t>(rangeAddr, int32_t(range.location));
        c.mem.write<int32_t>(rangeAddr + 4, int32_t(range.length));
    }
    c.ret(ok);
}

// void CFArrayApplyFunction(CFArrayRef, CFRange, void (*applier)(const void *value, void *context), void *context)
B32_THUNK(_CFArrayApplyFunction) {
    auto array = (CFArrayRef)bridge(c).toHost(c.args.ptr());
    CFIndex location = c.args.i32(), length = c.args.i32();
    GuestAddr applier = c.args.ptr(), context = c.args.ptr();
    for (CFIndex i = location; i < location + length; i++)
        c.cpu.call(applier, {guestValue(c, rawFlags((id)array) & kRawValues, CFArrayGetValueAtIndex(array, i)), context});
}

// void CFArraySortValues(CFMutableArrayRef, CFRange, CFComparatorFunction, void *context): sorted on the host,
// each pair compared by the guest's function (a CFComparisonResult: -1, 0, 1).
B32_THUNK(_CFArraySortValues) {
    auto array = (CFMutableArrayRef)bridge(c).toHost(c.args.ptr());
    CFIndex location = c.args.i32(), length = c.args.i32();
    GuestAddr comparator = c.args.ptr(), context = c.args.ptr();
    if (!array || !comparator || length < 2) return;
    bool raw = rawFlags((id)array) & kRawValues;
    std::vector<std::pair<GuestAddr, const void *>> items;
    for (CFIndex i = location; i < location + length; i++) {
        const void *value = CFArrayGetValueAtIndex(array, i);
        items.emplace_back(guestValue(c, raw, value), value);
    }
    std::stable_sort(items.begin(), items.end(), [&](const auto &a, const auto &b) {
        return int32_t(c.cpu.call(comparator, {a.first, b.first, context})) < 0;
    });
    for (CFIndex i = 0; i < length; i++) CFArraySetValueAtIndex(array, location + i, items[size_t(i)].second);
}

// CFUUIDBytes is 16 bytes: four words in, through r0 out.
B32_THUNK(_CFUUIDCreateFromUUIDBytes) {
    c.args.ptr();
    CFUUIDBytes bytes;
    for (int i = 0; i < 4; i++) {
        uint32_t w = c.args.u32();
        // The struct is 16 bytes passed as four words; put each back in the order its bytes had.
        w = GuestMemory::inGuestOrder(w);
        std::memcpy(reinterpret_cast<uint8_t *>(&bytes) + i * 4, &w, 4);
    }
    c.ret(bridge(c).toGuest((id)CFUUIDCreateFromUUIDBytes(nullptr, bytes)));
}
B32_THUNK(_CFUUIDGetUUIDBytes) {
    StructResult out(c, 16);
    CFUUIDBytes bytes = CFUUIDGetUUIDBytes((CFUUIDRef)bridge(c).toHost(c.args.ptr()));
    c.mem.copyIn(out, &bytes, sizeof bytes);
}

// Notifications by the C calls (CFNotificationCenter.h). An observer is the program's pointer, its function and the name and object that it waits for, and each has one
// observer of the host's, which calls the function on the thread the notification comes on. The object of a notification can be any pointer: one that is no object goes
// through in a B32PointerBox, the same one for the same pointer, since the center compares them. Before 30 December 2026 an observer was never called and there was no
// call to post (MixMeister BPM Analyzer).
@interface B32PointerBox : NSObject {
@public
    GuestAddr address;
}
@end
@implementation B32PointerBox
@end
namespace {
struct Observer {
    CFNotificationCenterRef center;
    GuestAddr guestCenter, observer, callback, object;
    std::string name;
};
std::mutex observersLock;
std::vector<Observer *> observers;  // kept after their removal, since a notification may be on its way to one
std::map<GuestAddr, B32PointerBox *> boxes;
const void *notificationObject(Call &c, GuestAddr object) {
    if (!object) return nullptr;
    if (bridge(c).knowsObject(object) || bridge(c).isConstantString(object)) return (const void *)bridge(c).toHost(object);
    std::lock_guard guard(observersLock);
    B32PointerBox *&box = boxes[object];
    if (!box) box = [B32PointerBox new], box->address = object;
    return box;
}
void notified(CFNotificationCenterRef, void *context, CFStringRef name, const void *object, CFDictionaryRef info) {
    const Observer o = *static_cast<Observer *>(context);
    if (!o.callback) return;
    auto &b = b32::objc::Bridge::shared()->runtime().bridge();
    // Distributed and Darwin notifications carry an object that is a string or nothing.
    GuestAddr from = 0;
    if (object) from = object_getClass((id)object) == B32PointerBox.class ? ((B32PointerBox *)object)->address : b.toGuest((id)object);
    Runtime::threadCpu().call(o.callback, {o.guestCenter, o.observer, name ? b.toGuest((id)name) : 0, from, info ? b.toGuest((id)info) : 0});
}
void removeObservers(Call &c, bool every) {
    const auto center = (CFNotificationCenterRef)bridge(c).toHost(c.args.ptr());
    const GuestAddr observer = c.args.ptr();
    NSString *name = every ? nil : (NSString *)bridge(c).toHost(c.args.ptr());
    const GuestAddr object = every ? 0 : c.args.ptr();
    std::vector<Observer *> gone;
    {
        std::lock_guard guard(observersLock);
        for (Observer *o : observers)
            if (o->center == center && o->observer == observer && o->callback && (!name || o->name == name.UTF8String) && (!object || o->object == object)) gone.push_back(o);
    }
    for (Observer *o : gone) {
        CFNotificationCenterRemoveEveryObserver(center, o);
        o->callback = 0;
    }
}
}  // namespace
// void CFNotificationCenterAddObserver(center, const void *observer, CFNotificationCallback, CFStringRef name, const void *object, suspensionBehavior)
B32_THUNK(_CFNotificationCenterAddObserver) {
    const GuestAddr guestCenter = c.args.ptr(), observer = c.args.ptr(), callback = c.args.ptr();
    const auto name = (CFStringRef)bridge(c).toHost(c.args.ptr());
    const GuestAddr object = c.args.ptr();
    const auto behavior = CFNotificationSuspensionBehavior(c.args.u32());
    const auto center = (CFNotificationCenterRef)bridge(c).toHost(guestCenter);
    if (!center || !callback) return;
    const bool darwin = center == CFNotificationCenterGetDarwinNotifyCenter();
    if (darwin && !name) return;
    auto *o = new Observer{center, guestCenter, observer, callback, object, name ? std::string([(NSString *)name UTF8String]) : std::string()};
    {
        std::lock_guard guard(observersLock);
        observers.push_back(o);
    }
    CFNotificationCenterAddObserver(center, o, notified, name, darwin ? nullptr : notificationObject(c, object), behavior);
}
B32_THUNK(_CFNotificationCenterRemoveObserver) { removeObservers(c, false); }
B32_THUNK(_CFNotificationCenterRemoveEveryObserver) { removeObservers(c, true); }
// void CFNotificationCenterPostNotification(center, CFStringRef name, const void *object, CFDictionaryRef userInfo, Boolean deliverImmediately), and ...WithOptions with
// CFOptionFlags in its place.
static void postNotification(Call &c, bool options) {
    const auto center = (CFNotificationCenterRef)bridge(c).toHost(c.args.ptr());
    const auto name = (CFStringRef)bridge(c).toHost(c.args.ptr());
    const void *object = notificationObject(c, c.args.ptr());
    const auto info = (CFDictionaryRef)bridge(c).toHost(c.args.ptr());
    const uint32_t last = c.args.u32();
    if (!center || !name) return;
    if (options) CFNotificationCenterPostNotificationWithOptions(center, name, object, info, last);
    else CFNotificationCenterPostNotification(center, name, object, info, Boolean((last & 0xFF) != 0));
}
B32_THUNK(_CFNotificationCenterPostNotification) { postNotification(c, false); }
B32_THUNK(_CFNotificationCenterPostNotificationWithOptions) { postNotification(c, true); }

// CFIndex CFStringGetBytes(CFStringRef, CFRange, CFStringEncoding, UInt8 lossByte,
//     Boolean isExternalRepresentation, UInt8 *buffer, CFIndex maxBufLen, CFIndex *usedBufLen)
B32_THUNK(_CFStringGetBytes) {
    CFStringRef string = (CFStringRef)bridge(c).toHost(c.args.ptr());
    CFRange r = range(c);
    CFStringEncoding encoding = c.args.u32();
    UInt8 lossByte = UInt8(c.args.u32());
    Boolean external = c.args.u32() != 0;
    GuestAddr buffer = c.args.ptr();
    CFIndex maxLength = c.args.i32();
    GuestAddr used = c.args.ptr();
    CFIndex usedLength = 0;
    // A range past the string's end stops there. Today's CoreFoundation throws for a short string (Paint it!).
    CFIndex length = string ? CFStringGetLength(string) : 0;
    r.location = std::clamp<CFIndex>(r.location, 0, length);
    r.length = std::clamp<CFIndex>(r.length, 0, length - r.location);
    CFIndex converted = CFStringGetBytes(string, r, encoding, lossByte, external,
                                         buffer ? c.mem.ptr<UInt8>(buffer) : nullptr, maxLength, &usedLength);
    if (used) c.mem.write<int32_t>(used, int32_t(usedLength));
    c.ret(uint32_t(converted));
}

// CFIndex CFDictionaryGetCountOfKey(CFDictionaryRef, const void *key)
B32_THUNK(_CFDictionaryGetCountOfKey) {
    id dict = bridge(c).toHost(c.args.ptr());
    c.ret(uint32_t(CFDictionaryGetCountOfKey((CFDictionaryRef)dict, hostValue(c, rawFlags(dict) & kRawKeys, c.args.ptr()))));
}

// CFBundleRef CFBundleGetBundleWithIdentifier(CFStringRef): the host's, or else one of the guest's own frameworks
// with that identifier (Ogre finds its RenderSystem_GL.bundle in Ogre.framework's Resources: Tiny Tumblers), from
// the wrapped app's frameworks and those beside its program, then those of the images loaded. Kept, as Get bundles
// are.
// CFURLRef CFBundleCopyAuxiliaryExecutableURL(CFBundleRef, CFStringRef name): a wrapped app's own programs are in
// Contents/B32Guest/MacOS, not beside the host's Bridge32 (py2app's bootstrap looks for its "python": gw0rp).
B32_THUNK(_CFBundleCopyAuxiliaryExecutableURL) {
    auto bundle = (CFBundleRef)bridge(c).toHost(c.args.ptr());
    auto name = (CFStringRef)bridge(c).toHost(c.args.ptr());
    CFURLRef url = bundle && name ? CFBundleCopyAuxiliaryExecutableURL(bundle, name) : nullptr;
    if (!url && bundle && name) {
        CFURLRef bundleURL = CFBundleCopyBundleURL(bundle);
        NSString *path = [[(__bridge NSURL *)bundleURL path] stringByAppendingPathComponent:@"Contents/B32Guest/MacOS"];
        if (bundleURL) CFRelease(bundleURL);
        path = [path stringByAppendingPathComponent:(__bridge NSString *)name];
        if ([NSFileManager.defaultManager isExecutableFileAtPath:path]) url = (CFURLRef)CFBridgingRetain([NSURL fileURLWithPath:path]);
    }
    c.ret(url ? bridge(c).toGuest((id)url) : 0);
}
// CFBundleRef CFBundleGetMainBundle(void): the host's, unless the program is in another application's
// Contents/MacOS, as when a guest opened that application and it runs in a copy of Bridge32 (spawn.cpp). Its own
// bundle then, as macOS gave it: SDL 1.2's SDLMain works from the folder that holds it (Dominic Crane's Dreamscape
// Mystery, which MacGameStore's DRM wrapper opens from its Resources/.Game).
B32_THUNK(_CFBundleGetMainBundle) {
    static CFBundleRef bundle = [&]() -> CFBundleRef {
        const std::string &program = c.rt.image().path;
        static const std::string marker = ".app/Contents/MacOS/";
        size_t at = program.rfind(marker);
        if (at == std::string::npos || program.find('/', at + marker.size()) != std::string::npos)
            return CFBundleGetMainBundle();
        NSString *own = @(program.substr(0, at + 4).c_str());
        if ([own.stringByResolvingSymlinksInPath isEqualToString:NSBundle.mainBundle.bundlePath.stringByResolvingSymlinksInPath])
            return CFBundleGetMainBundle();
        CFBundleRef other = CFBundleCreate(nullptr, (__bridge CFURLRef)[NSURL fileURLWithPath:own]);
        return other ? other : CFBundleGetMainBundle();
    }();
    c.ret(bridge(c).toGuest((__bridge id)bundle));
}
// CFURLRef CFBundleCopyExecutableURL(CFBundleRef): for a wrapped app's main bundle, the guest's own program
// (Contents/B32Guest/MacOS/<name>), not the wrapper's Bridge32. Game Maker 7's runner takes its working_directory
// from it and loads the pictures beside its program from there (Animosity's sprite_add of its PNG files).
B32_THUNK(_CFBundleCopyExecutableURL) {
    auto bundle = (CFBundleRef)bridge(c).toHost(c.args.ptr());
    CFURLRef url = nullptr;
    if (bundle && bundle == CFBundleGetMainBundle() && NSBundle.mainBundle.infoDictionary[@"B32GuestExecutable"])
        url = (CFURLRef)CFBridgingRetain([NSURL fileURLWithPath:@(c.rt.image().path.c_str())]);
    else if (bundle)
        url = CFBundleCopyExecutableURL(bundle);
    c.ret(url ? bridge(c).toGuest((id)url) : 0);
}
// CFURLRef CFBundleCopyBundleURL(CFBundleRef): for the main bundle, when the guest's program is not in a bundle's
// Contents/MacOS, the program's folder, as CoreFoundation takes a program outside a bundle's MacOS folder: a program
// started from Contents/Resources (Savage XR's autoupdater, a-u, run by the game's starter with execv) has that folder
// as its main bundle, changes to it and opens au.cfg there. The host's main bundle there is the wrapped app.
B32_THUNK(_CFBundleCopyBundleURL) {
    auto bundle = (CFBundleRef)bridge(c).toHost(c.args.ptr());
    CFURLRef url = nullptr;
    if (bundle && bundle == CFBundleGetMainBundle()) {
        NSString *program = @(c.rt.image().path.c_str()), *folder = program.stringByDeletingLastPathComponent;
        if (![folder.lastPathComponent isEqualToString:@"MacOS"])
            url = (CFURLRef)CFBridgingRetain([NSURL fileURLWithPath:folder isDirectory:YES]);
    }
    if (!url && bundle) url = CFBundleCopyBundleURL(bundle);
    c.ret(url ? bridge(c).toGuest((id)url) : 0);
}
B32_THUNK(_CFBundleGetBundleWithIdentifier) {
    NSString *identifier = (NSString *)bridge(c).toHost(c.args.ptr());
    if (![identifier isKindOfClass:[NSString class]]) {
        c.ret(0);
        return;
    }
    if (CFBundleRef host = CFBundleGetBundleWithIdentifier((CFStringRef)identifier)) {
        c.ret(bridge(c).toGuest((__bridge id)host));
        return;
    }
    static NSMutableDictionary<NSString *, NSBundle *> *found = [[NSMutableDictionary alloc] init];
    NSBundle *bundle = found[identifier];
    if (!bundle) {
        NSString *contents = [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"Contents"];
        for (NSString *folder in @[@"B32Guest/Frameworks", @"Frameworks", @"B32Guest/MacOS"]) {
            NSString *dir = [contents stringByAppendingPathComponent:folder];
            for (NSString *entry in [NSFileManager.defaultManager contentsOfDirectoryAtPath:dir error:nil]) {
                if (![entry.pathExtension isEqualToString:@"framework"] && ![entry.pathExtension isEqualToString:@"bundle"]) continue;
                NSBundle *candidate = [NSBundle bundleWithPath:[dir stringByAppendingPathComponent:entry]];
                if ([candidate.bundleIdentifier isEqualToString:identifier]) {
                    bundle = candidate;
                    break;
                }
            }
            if (bundle) break;
        }
        // A framework the guest has loaded, wherever it is, as CoreFoundation finds it: Secret Maryo Chronicles keeps
        // CEGUI.framework in Contents/Resources, and CEGUI finds its parser plug-ins in that framework's Resources.
        for (size_t i = 0; !bundle && i < c.rt.imageCount(); i++) {
            NSString *path = @(c.rt.imageAt(i).path.c_str());
            NSRange framework = [path rangeOfString:@".framework/" options:NSBackwardsSearch];
            if (framework.location == NSNotFound) continue;
            // The framework, or its version folder (Versions/A, whose Resources/Info.plist makes it a bundle too) in
            // a copy that lost the framework's links, as Secret Maryo Chronicles' did.
            for (NSString *root in @[[path substringToIndex:NSMaxRange(framework) - 1], path.stringByDeletingLastPathComponent]) {
                NSBundle *candidate = [NSBundle bundleWithPath:root];
                if (![candidate.bundleIdentifier isEqualToString:identifier]) continue;
                bundle = candidate;
                break;
            }
        }
        if (bundle) found[identifier] = bundle;
    }
    CFBundleRef ref = bundle ? CFBundleCreate(nullptr, (__bridge CFURLRef)bundle.bundleURL) : nullptr;
    static NSMutableArray *kept = [[NSMutableArray alloc] init];
    if (ref) [kept addObject:(__bridge id)ref];
    c.ret(ref ? bridge(c).toGuest((__bridge id)ref) : 0);
}

// const char *CFStringGetCStringPtr(CFStringRef, CFStringEncoding): the string's bytes in that encoding, as a copy
// kept in guest memory (one per distinct text). Today's CoreFoundation often answers NULL where the systems of the
// time gave the bytes, and code of the time read them unchecked (Dream Meanies' colour strings).
B32_THUNK(_CFStringGetCStringPtr) {
    CFStringRef string = (CFStringRef)bridge(c).toHost(c.args.ptr());
    CFStringEncoding encoding = c.args.u32();
    if (!string || CFGetTypeID(string) != CFStringGetTypeID()) {
        c.ret(0);
        return;
    }
    std::string text;
    if (const char *direct = CFStringGetCStringPtr(string, encoding)) {
        text = direct;
    } else {
        CFIndex size = CFStringGetMaximumSizeForEncoding(CFStringGetLength(string), encoding) + 1;
        std::vector<char> buffer(size_t(size > 0 ? size : 1));
        if (!CFStringGetCString(string, buffer.data(), size, encoding)) {
            c.ret(0);
            return;
        }
        text = buffer.data();
    }
    c.ret(c.rt.internString(text));
}

// void CFDictionaryApplyFunction(CFDictionaryRef, CFDictionaryApplierFunction, void *context):
// calls the guest's function(key, value, context) for each entry.
B32_THUNK(_CFDictionaryApplyFunction) {
    id dict = bridge(c).toHost(c.args.ptr());
    GuestAddr fn = c.args.ptr(), context = c.args.ptr();
    int flags = rawFlags(dict);
    CFIndex count = CFDictionaryGetCount((CFDictionaryRef)dict);
    std::vector<const void *> keys(static_cast<size_t>(count)), values(static_cast<size_t>(count));
    CFDictionaryGetKeysAndValues((CFDictionaryRef)dict, keys.data(), values.data());
    for (CFIndex i = 0; i < count; i++)
        c.cpu.call(fn, {guestValue(c, flags & kRawKeys, keys[size_t(i)]), guestValue(c, flags & kRawValues, values[size_t(i)]),
                        context});
}

// void CFSetApplyFunction(CFSetRef, CFSetApplierFunction, void *context): the guest's function on each value, as
// CFArrayApplyFunction (Unity 4 and 5 players walk IOHIDManagerCopyDevices' set so).
B32_THUNK(_CFSetApplyFunction) {
    id set = bridge(c).toHost(c.args.ptr());
    GuestAddr fn = c.args.ptr(), context = c.args.ptr();
    if (!set) return;
    CFIndex count = CFSetGetCount((CFSetRef)set);
    std::vector<const void *> values(static_cast<size_t>(count));
    CFSetGetValues((CFSetRef)set, values.data());
    for (CFIndex i = 0; i < count; i++) c.cpu.call(fn, {guestValue(c, rawFlags(set) & kRawValues, values[size_t(i)]), context});
}

// --- allocators -----------------------------------------------------------------------------
//
// CF objects live on the host, which never allocates through guest code, so
// a guest allocator (AIDA64 wraps the default one to count memory) is never
// installed: creating one gives back the default allocator, and the context
// of any allocator is empty.

// void CFAllocatorGetContext(CFAllocatorRef, CFAllocatorContext *): the guest
// context is { version, info, retain, release, copyDescription, allocate,
// reallocate, deallocate, preferredSize }.
B32_THUNK(_CFAllocatorGetContext) {
    c.args.ptr();
    GuestAddr context = c.args.ptr();
    for (uint32_t i = 1; i < 9; i++) c.mem.write<uint32_t>(context + i * 4, 0);
}

// CFAllocatorRef CFAllocatorCreate(CFAllocatorRef, CFAllocatorContext *)
B32_THUNK(_CFAllocatorCreate) {
    CFAllocatorRef allocator = CFAllocatorGetDefault();
    CFRetain(allocator);
    c.ret(bridge(c).toGuest((id)allocator));
}

// void CFAllocatorSetDefault(CFAllocatorRef)
B32_THUNK(_CFAllocatorSetDefault) {}

// --- run loop observers ---------------------------------------------------------------------

namespace {
struct GuestObserver {
    GuestAddr callout;
    GuestAddr info;
    GuestAddr observer;  // the guest's reference to the observer
};

void observerFired(CFRunLoopObserverRef, CFRunLoopActivity activity, void *data) {
    auto *o = static_cast<GuestObserver *>(data);
    Runtime::threadCpu().call(o->callout, {o->observer, uint32_t(activity), o->info});
}
}  // namespace

// CFRunLoopObserverRef CFRunLoopObserverCreate(CFAllocatorRef, CFOptionFlags activities,
//     Boolean repeats, CFIndex order, CFRunLoopObserverCallBack, CFRunLoopObserverContext *)
// The guest context is { version, info, retain, release, copyDescription }; only info is kept.
B32_THUNK(_CFRunLoopObserverCreate) {
    c.args.ptr();
    CFOptionFlags activities = c.args.u32();
    Boolean repeats = c.args.u32() != 0;
    CFIndex order = c.args.i32();
    auto *o = new GuestObserver{c.args.ptr(), 0, 0};
    if (GuestAddr context = c.args.ptr()) o->info = c.mem.read<uint32_t>(context + 4);
    CFRunLoopObserverContext context = {0, o, nullptr, nullptr, nullptr};
    CFRunLoopObserverRef observer = CFRunLoopObserverCreate(nullptr, activities, repeats, order, observerFired, &context);
    o->observer = bridge(c).toGuest((id)observer);
    c.ret(o->observer);
}

namespace {
// The guest block (a heap copy, kept for the observer's life) in `callout`.
void observerBlockFired(CFRunLoopObserverRef, CFRunLoopActivity activity, void *data) {
    auto *o = static_cast<GuestObserver *>(data);
    Cpu &cpu = Runtime::threadCpu();
    cpu.call(cpu.mem().read<uint32_t>(o->callout + 12), {o->callout, o->observer, uint32_t(activity)});  // its invoke
}
}  // namespace

// CFRunLoopObserverRef CFRunLoopObserverCreateWithHandler(CFAllocatorRef, CFOptionFlags activities,
//     Boolean repeats, CFIndex order, void (^)(CFRunLoopObserverRef, CFRunLoopActivity))
B32_THUNK(_CFRunLoopObserverCreateWithHandler) {
    c.args.ptr();
    CFOptionFlags activities = c.args.u32();
    Boolean repeats = c.args.u32() != 0;
    CFIndex order = c.args.i32();
    auto *o = new GuestObserver{objc::blocks::copy(bridge(c), c.args.ptr()), 0, 0};
    CFRunLoopObserverContext context = {0, o, nullptr, nullptr, nullptr};
    CFRunLoopObserverRef observer = CFRunLoopObserverCreate(nullptr, activities, repeats, order, observerBlockFired, &context);
    o->observer = bridge(c).toGuest((id)observer);
    c.ret(o->observer);
}

// --- read stream clients ------------------------------------------------------------------

namespace {
struct GuestStreamClient {
    GuestAddr callback;
    GuestAddr info;
    GuestAddr stream;  // the guest's reference to the stream
};

void streamEvent(CFReadStreamRef, CFStreamEventType type, void *data) {
    auto *client = static_cast<GuestStreamClient *>(data);
    Runtime::threadCpu().call(client->callback, {client->stream, uint32_t(type), client->info});
}
}  // namespace

// Boolean CFReadStreamSetClient(CFReadStreamRef, CFOptionFlags events, CFReadStreamClientCallBack,
//     CFStreamClientContext *)
// The guest context is { version, info, retain, release, copyDescription }; only info is kept.
B32_THUNK(_CFReadStreamSetClient) {
    GuestAddr guestStream = c.args.ptr();
    CFReadStreamRef stream = (CFReadStreamRef)bridge(c).toHost(guestStream);
    CFOptionFlags events = c.args.u32();
    GuestAddr callback = c.args.ptr(), context = c.args.ptr();
    if (!callback) {
        c.ret(CFReadStreamSetClient(stream, kCFStreamEventNone, nullptr, nullptr));
        return;
    }
    auto *client = new GuestStreamClient{callback, context ? c.mem.read<uint32_t>(context + 4) : 0, guestStream};
    CFStreamClientContext hostContext = {0, client, nullptr, nullptr, nullptr};
    c.ret(CFReadStreamSetClient(stream, events, streamEvent, &hostContext));
}

// --- run loop sources ----------------------------------------------------------------------

namespace {
// A version 0 source's guest callbacks: schedule(info, runLoop, mode),
// cancel(info, runLoop, mode) and perform(info).
struct GuestSource {
    GuestAddr info, schedule, cancel, perform;
};

// B32_TRACE_SOURCES=1 logs where each guest source is scheduled and the first performs.
const bool traceSources = getenv("B32_TRACE_SOURCES") != nullptr;
void sourceScheduled(void *data, CFRunLoopRef runLoop, CFRunLoopMode mode) {
    auto *s = static_cast<GuestSource *>(data);
    if (traceSources)
        log("run loop source %p (perform 0x%08x) scheduled in %s on the %s run loop", s, s->perform,
            [(NSString *)mode UTF8String], runLoop == CFRunLoopGetMain() ? "main" : "a thread's");
    objc::Bridge &b = *objc::Bridge::shared();
    if (s->schedule) Runtime::threadCpu().call(s->schedule, {s->info, b.toGuest((id)runLoop), b.toGuest((id)mode)});
}
void sourceCancelled(void *data, CFRunLoopRef runLoop, CFRunLoopMode mode) {
    auto *s = static_cast<GuestSource *>(data);
    objc::Bridge &b = *objc::Bridge::shared();
    if (s->cancel) Runtime::threadCpu().call(s->cancel, {s->info, b.toGuest((id)runLoop), b.toGuest((id)mode)});
}
void sourcePerformed(void *data) {
    auto *s = static_cast<GuestSource *>(data);
    static std::atomic<int> traced{0};
    if (traceSources && traced++ < 5) log("run loop source %p performed (main thread %d)", s, int(pthread_main_np()));
    if (s->perform) Runtime::threadCpu().call(s->perform, {s->info});
}
}  // namespace

// CFRunLoopSourceRef CFRunLoopSourceCreate(CFAllocatorRef, CFIndex order, CFRunLoopSourceContext *)
// The guest context is { version, info, retain, release, copyDescription, equal,
// hash, schedule, cancel, perform }; only version 0 sources (signalled ones)
// are supported, and info is kept as given.
B32_THUNK(_CFRunLoopSourceCreate) {
    c.args.ptr();
    CFIndex order = c.args.i32();
    GuestAddr context = c.args.ptr();
    if (!context || c.mem.read<uint32_t>(context) != 0) fatal("only version 0 run loop sources are supported");
    auto *s = new GuestSource{c.mem.read<uint32_t>(context + 4), c.mem.read<uint32_t>(context + 28),
                              c.mem.read<uint32_t>(context + 32), c.mem.read<uint32_t>(context + 36)};
    CFRunLoopSourceContext host = {};
    host.info = s;
    host.schedule = sourceScheduled;
    host.cancel = sourceCancelled;
    host.perform = sourcePerformed;
    c.ret(bridge(c).toGuest((id)CFRunLoopSourceCreate(nullptr, order, &host)));
}

// CFTypeRef CFAutorelease(CFTypeRef): an autorelease of the host object.
B32_THUNK(_CFAutorelease) {
    GuestAddr object = c.args.ptr();
    if (object) CFAutorelease((CFTypeRef)bridge(c).toHost(object));
    c.ret(object);
}

// Boolean CFURLCreateDataAndPropertiesFromResource(CFAllocatorRef, CFURLRef, CFDataRef *data,
//     CFDictionaryRef *properties, CFArrayRef desiredProperties, SInt32 *errorCode)
// Long deprecated, but games still read files with it. Only the data is
// fetched; properties come back NULL. The host's own call is made: it still fetches an http address, which
// -[NSData dataWithContentsOfURL:] refuses here (Cocoa error 256 for Antares' scenario download,
// http://downloads.arescentral.org/Ares/Ares-1.2.0.zip, which redirects to Google's storage). NSData is tried when it
// fails.
B32_THUNK(_CFURLCreateDataAndPropertiesFromResource) {
    c.args.ptr();
    CFURLRef url = (CFURLRef)bridge(c).toHost(c.args.ptr());
    GuestAddr dataOut = c.args.ptr(), propertiesOut = c.args.ptr();
    c.args.ptr();
    GuestAddr errorOut = c.args.ptr();
    CFDataRef fetched = nullptr;
    SInt32 fetchError = 0;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    if (url) CFURLCreateDataAndPropertiesFromResource(nullptr, url, &fetched, nullptr, nullptr, &fetchError);
#pragma clang diagnostic pop
    NSData *data = [(NSData *)fetched autorelease];
    if (!data && url) data = [NSData dataWithContentsOfURL:(__bridge NSURL *)url];
    if (dataOut) c.mem.write<uint32_t>(dataOut, data ? bridge(c).toGuest((id)CFBridgingRetain(data)) : 0);
    if (propertiesOut) c.mem.write<uint32_t>(propertiesOut, 0);
    if (errorOut) c.mem.write<int32_t>(errorOut, data ? 0 : kCFURLResourceNotFoundError);
    c.ret(data ? 1 : 0);
}

namespace {
// A property list as CF reads it: a collection made with no callbacks (raw, kRawValues and kRawKeys) holds the guest's
// addresses as they were given, which on a Mac are the objects themselves when the program put CF objects in it. Kill
// Monty keeps its scores in arrays from CFArrayCreateMutable(NULL, 0, NULL), filled with CFStrings and CFNumbers, and
// saves them with CFPreferencesSetAppValue: CF took the addresses for objects and Bridge32 crashed as the game ended.
// Copied here with each raw value or key that is an object the guest holds turned into that object, and the
// collections inside done the same; a raw value that is no object is left out.
id plistValue(Call &c, id value) {
    if (!value) return nil;
    auto object = [&](const void *raw) -> id {
        GuestAddr addr = GuestAddr(uintptr_t(raw));
        return bridge(c).knowsObject(addr) || bridge(c).isConstantString(addr) ? bridge(c).toHost(addr) : nil;
    };
    CFTypeID type = CFGetTypeID((CFTypeRef)value);
    if (type == CFArrayGetTypeID()) {
        bool raw = rawFlags(value) & kRawValues;
        CFIndex n = CFArrayGetCount((CFArrayRef)value);
        NSMutableArray *out = [NSMutableArray arrayWithCapacity:NSUInteger(n)];
        for (CFIndex i = 0; i < n; i++) {
            const void *v = CFArrayGetValueAtIndex((CFArrayRef)value, i);
            id item = plistValue(c, raw ? object(v) : (id)v);
            if (item) [out addObject:item];
        }
        return out;
    }
    if (type == CFDictionaryGetTypeID()) {
        int flags = rawFlags(value);
        CFIndex n = CFDictionaryGetCount((CFDictionaryRef)value);
        std::vector<const void *> keys(static_cast<size_t>(n)), values(static_cast<size_t>(n));
        CFDictionaryGetKeysAndValues((CFDictionaryRef)value, keys.data(), values.data());
        NSMutableDictionary *out = [NSMutableDictionary dictionaryWithCapacity:NSUInteger(n)];
        for (CFIndex i = 0; i < n; i++) {
            id k = flags & kRawKeys ? object(keys[size_t(i)]) : (id)keys[size_t(i)];
            id v = plistValue(c, flags & kRawValues ? object(values[size_t(i)]) : (id)values[size_t(i)]);
            if (k && v) out[k] = v;
        }
        return out;
    }
    return value;
}
}  // namespace

// void CFPreferencesSetAppValue(CFStringRef key, CFPropertyListRef value, CFStringRef appID) and
// CFPreferencesSetValue(key, value, appID, user, host): the value as plistValue gives it.
B32_THUNK(_CFPreferencesSetAppValue) {
    id key = bridge(c).toHost(c.args.ptr()), value = plistValue(c, bridge(c).toHost(c.args.ptr())),
       app = bridge(c).toHost(c.args.ptr());
    CFPreferencesSetAppValue((CFStringRef)key, (CFPropertyListRef)value, (CFStringRef)app);
}
B32_THUNK(_CFPreferencesSetValue) {
    id key = bridge(c).toHost(c.args.ptr()), value = plistValue(c, bridge(c).toHost(c.args.ptr()));
    id app = bridge(c).toHost(c.args.ptr()), user = bridge(c).toHost(c.args.ptr()), host = bridge(c).toHost(c.args.ptr());
    CFPreferencesSetValue((CFStringRef)key, (CFPropertyListRef)value, (CFStringRef)app, (CFStringRef)user, (CFStringRef)host);
}
// CFDataRef CFPropertyListCreateXMLData(CFAllocatorRef, CFPropertyListRef)
B32_THUNK(_CFPropertyListCreateXMLData) {
    c.args.ptr();
    id list = plistValue(c, bridge(c).toHost(c.args.ptr()));
    CFDataRef data = list ? CFPropertyListCreateData(nullptr, (CFPropertyListRef)list, kCFPropertyListXMLFormat_v1_0, 0, nullptr) : nullptr;
    c.ret(data ? bridge(c).toGuest((id)data) : 0);  // the program's to release
}

// CFPropertyListRef CFPropertyListCreateFromXMLData(CFAllocatorRef, CFDataRef,
//     CFOptionFlags mutabilityOption, CFStringRef *errorString)
B32_THUNK(_CFPropertyListCreateFromXMLData) {
    c.args.ptr();
    CFDataRef data = (CFDataRef)bridge(c).toHost(c.args.ptr());
    CFOptionFlags options = c.args.u32();
    GuestAddr errorOut = c.args.ptr();
    CFErrorRef error = nullptr;
    CFPropertyListRef list = data ? CFPropertyListCreateWithData(nullptr, data, options, nullptr, &error) : nullptr;
    if (errorOut) {
        CFStringRef message = error ? CFErrorCopyDescription(error) : nullptr;
        c.mem.write<uint32_t>(errorOut, message ? bridge(c).toGuest((id)message) : 0);
    }
    if (error) CFRelease(error);
    c.ret(list ? bridge(c).toGuest((id)list) : 0);
}
