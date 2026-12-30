// The Apple Event Manager's data (AEDataModel.h, AppleEvents.h) on the host's. The host still has the whole of it for
// 64-bit programs, with descriptors of another layout, so each descriptor of the guest stands for one of the host's.
//
// A guest AEDesc is { DescType descriptorType, AEDataStorage dataHandle }. The data handle is a block of the guest's
// heap that points to a copy of the data, and is the key of the host's descriptor in `held`. Bridge32 reads the copy
// in places (NavCustomControl). A list, a record or an event has an empty copy, since its storage is private on a Mac
// too: programs reach it through these calls only.
//
// An event a program sends to itself goes to its handler (AESend). One for another application is not sent.

#include "core/Log.h"
#include "core/Runtime.h"
#include "core/appkit/Carbon.h"
#include "core/thunks/Thunks.h"

#import <Foundation/Foundation.h>
#include <ApplicationServices/ApplicationServices.h>
#include <CoreServices/CoreServices.h>

#include <algorithm>
#include <cstring>
#include <mutex>
#include <string>
#include <unordered_map>
#include <utility>
#include <vector>

#pragma clang diagnostic ignored "-Wdeprecated-declarations"
#pragma clang diagnostic ignored "-Wfour-char-constants"

using namespace b32;
using namespace b32::appkit;

namespace {

constexpr int32_t kCoercionFail = -1700, kDescNotFound = -1701, kWrongDataType = -1703, kEventNotHandled = -1708,
                  kProcNotFound = -600, kParamErr = -50;
constexpr uint32_t kSpecSize = 70;

std::recursive_mutex heldLock;
std::unordered_map<GuestAddr, AEDesc> held;  // by the guest's data handle

bool isContainer(DescType type) { return type == 'list' || type == 'reco' || type == 'aevt'; }

// The guest's bytes as the host's or the other way: nothing on i386. On PowerPC the numbers of the types that are
// numbers change order; text, aliases and file references are bytes.
void swapData(DescType type, std::vector<uint8_t> &bytes) {
#if defined(B32_GUEST_BIG_ENDIAN)
    size_t unit = 1;
    switch (type) {
    case 'long': case 'magn': case 'type': case 'enum': case 'keyw': case 'sign': case 'sing': case 'psn ': case 'kpid':
    case 'prop': case 'fixd': unit = 4; break;
    case 'shor': case 'ushr': case 'QDpt': case 'qdrt': case 'utxt': case 'ut16': unit = 2; break;
    case 'comp': case 'ucom': case 'doub': case 'ldt ': unit = 8; break;
    default: break;
    }
    for (size_t at = 0; unit > 1 && at + unit <= bytes.size(); at += unit) std::reverse(bytes.begin() + at, bytes.begin() + at + unit);
#else
    (void)type, (void)bytes;
#endif
}

std::vector<uint8_t> guestData(GuestMemory &mem, DescType type, GuestAddr data, int32_t size) {
    std::vector<uint8_t> bytes(data && size > 0 ? size_t(size) : 0);
    if (!bytes.empty()) std::memcpy(bytes.data(), mem.ptr<char>(data), bytes.size());
    swapData(type, bytes);
    return bytes;
}

std::vector<uint8_t> descData(const AEDesc &desc) {
    std::vector<uint8_t> bytes(isContainer(desc.descriptorType) ? 0 : size_t(std::max<Size>(0, AEGetDescDataSize(&desc))));
    if (!bytes.empty() && AEGetDescData(&desc, bytes.data(), Size(bytes.size())) != noErr) bytes.clear();
    return bytes;
}

// Writes the guest descriptor for the host's, which belongs to `held` from here on.
void give(Runtime &rt, AEDesc desc, GuestAddr out) {
    GuestMemory &mem = rt.mem();
    if (!out) {
        AEDisposeDesc(&desc);
        return;
    }
    mem.write<uint32_t>(out, desc.descriptorType);
    if (desc.descriptorType == 'null' && !desc.dataHandle) {
        mem.write<uint32_t>(out + 4, 0);
        return;
    }
    std::vector<uint8_t> bytes = descData(desc);
    swapData(desc.descriptorType, bytes);
    GuestAddr block = rt.heap().calloc(1, std::max<uint32_t>(8, uint32_t(bytes.size()))), handle = rt.heap().calloc(1, 4);
    if (!bytes.empty()) mem.copyIn(block, bytes.data(), bytes.size());
    mem.write<uint32_t>(handle, block);
    mem.write<uint32_t>(out + 4, handle);
    std::lock_guard guard(heldLock);
    held[handle] = desc;
}

// The host's descriptor in `held` for a guest one, to change in place; null for one that has none.
AEDesc *stored(Call &c, GuestAddr desc) {
    GuestAddr handle = desc ? c.mem.read<uint32_t>(desc + 4) : 0;
    std::lock_guard guard(heldLock);
    auto it = handle ? held.find(handle) : held.end();
    return it == held.end() ? nullptr : &it->second;
}
// After a change in place: the type in the guest's descriptor follows the host's.
OSErr changed(Call &c, GuestAddr desc, const AEDesc &host, OSErr err) {
    if (err == noErr) c.mem.write<uint32_t>(desc, host.descriptorType);
    return err;
}

// The host's descriptor for a guest one, made for the time of a call when `held` has none: a null descriptor, or the
// selection of a Navigation Services dialog, a list of files (carbon_files.mm).
class Borrowed {
public:
    Borrowed(Call &c, GuestAddr desc) {
        if (AEDesc *known = stored(c, desc)) {
            desc_ = *known;
            return;
        }
        own_ = true;
        std::vector<std::string> paths;
        if (desc && navSelectionPaths(c, desc, paths)) {
            AECreateList(nullptr, 0, false, &desc_);
            for (const std::string &path : paths) {
                AEDesc file = fileDesc(path);
                AEPutDesc(&desc_, 0, &file);
                AEDisposeDesc(&file);
            }
            return;
        }
        AECreateDesc(desc ? c.mem.read<uint32_t>(desc) : 'null', nullptr, 0, &desc_);
    }
    ~Borrowed() {
        if (own_) AEDisposeDesc(&desc_);
    }
    Borrowed(const Borrowed &) = delete;
    Borrowed &operator=(const Borrowed &) = delete;
    const AEDesc *operator&() const { return &desc_; }
    const AEDesc &value() const { return desc_; }

    static AEDesc fileDesc(const std::string &path) {
        AEDesc file = {typeNull, nullptr};
        NSURL *url = [NSURL fileURLWithPath:@(path.c_str())];
        NSData *text = [url.absoluteString dataUsingEncoding:NSUTF8StringEncoding];
        AECreateDesc(typeFileURL, text.bytes, Size(text.length), &file);
        return file;
    }

private:
    AEDesc desc_ = {typeNull, nullptr};
    bool own_ = false;
};

// The path of a descriptor that names a file, or "".
// The POSIX path (tag 18) in a version 2 alias record, which is all that NewAlias's here has to find its file by. The host's own
// conversion fails for it (MovieDek sends itself a dropped file so).
std::string aliasRecordPath(const AEDesc &desc) {
    if (desc.descriptorType != 'alis') return "";
    const std::vector<uint8_t> bytes = descData(desc);
    auto half = [&](size_t at) { return at + 2 <= bytes.size() ? size_t(bytes[at] << 8 | bytes[at + 1]) : size_t(0xFFFF); };
    if (half(6) != 2) return "";
    for (size_t at = 150; half(at) != 0xFFFF;) {
        const size_t tag = half(at), length = half(at + 2);
        if (at + 4 + length > bytes.size()) break;
        if (tag == 18) {
            std::string path(bytes.begin() + ptrdiff_t(at) + 4, bytes.begin() + ptrdiff_t(at + 4 + length));
            return path.empty() || path[0] == '/' ? path : "/" + path;
        }
        at += 4 + length + (length & 1);
    }
    return "";
}
std::string pathOf(Call &c, const AEDesc &desc) {
    if (desc.descriptorType == 'fss ') {
        std::vector<uint8_t> bytes = descData(desc);
        if (bytes.size() < 7) return "";
        bytes.resize(kSpecSize);
        GuestAddr spec = c.heap.calloc(1, kSpecSize);
        c.mem.copyIn(spec, bytes.data(), kSpecSize);
        std::string path = specFilePath(c, spec);
        c.heap.free(spec);
        return path;
    }
    AEDesc file = {typeNull, nullptr};
    if (AECoerceDesc(&desc, typeFileURL, &file) != noErr) return aliasRecordPath(desc);
    std::vector<uint8_t> text = descData(file);
    AEDisposeDesc(&file);
    NSString *string = [[[NSString alloc] initWithBytes:text.data() length:text.size() encoding:NSUTF8StringEncoding] autorelease];
    NSString *path = [NSURL URLWithString:string ?: @""].path;
    return path ? path.fileSystemRepresentation : "";
}

// AECoerceDesc, with FSSpec ('fss '), which the 64-bit host no longer knows.
OSErr coerce(Call &c, const AEDesc &in, DescType type, AEDesc *out) {
    if (type == typeWildCard || type == in.descriptorType) return AEDuplicateDesc(&in, out);
    if (type != 'fss ' && in.descriptorType != 'fss ') {
        OSErr err = AECoerceDesc(&in, type, out);
        if (err == noErr || in.descriptorType != 'alis') return err;
        const std::string named = aliasRecordPath(in);
        if (named.empty()) return err;
        AEDesc file = Borrowed::fileDesc(named);
        err = AECoerceDesc(&file, type, out);
        AEDisposeDesc(&file);
        return err;
    }
    std::string path = pathOf(c, in);
    if (path.empty()) return kCoercionFail;
    if (type == 'fss ') {
        GuestAddr spec = c.heap.calloc(1, kSpecSize);
        writeFileSpec(c, spec, path);
        OSErr err = AECreateDesc('fss ', c.mem.ptr<char>(spec), kSpecSize, out);
        c.heap.free(spec);
        return err;
    }
    AEDesc file = Borrowed::fileDesc(path);
    OSErr err = AECoerceDesc(&file, type, out);
    AEDisposeDesc(&file);
    return err;
}

// The end of the calls that copy an item's data out: AEGetNthPtr, AEGetParamPtr and AEGetAttributePtr.
OSErr copyOut(Call &c, const AEDesc &item, DescType desired, GuestAddr typeOut, GuestAddr data, int32_t maximum, GuestAddr actual) {
    AEDesc as = {typeNull, nullptr};
    if (OSErr err = coerce(c, item, desired, &as)) return err;
    std::vector<uint8_t> bytes = descData(as);
    swapData(as.descriptorType, bytes);
    if (typeOut) c.mem.write<uint32_t>(typeOut, as.descriptorType);
    if (actual) c.mem.write<int32_t>(actual, int32_t(bytes.size()));
    size_t count = std::min(bytes.size(), size_t(std::max(0, maximum)));
    if (data && count) c.mem.copyIn(data, bytes.data(), count);
    AEDisposeDesc(&as);
    return noErr;
}
// And of those that give a descriptor.
OSErr giveAs(Call &c, const AEDesc &item, DescType desired, GuestAddr out) {
    AEDesc as = {typeNull, nullptr};
    if (OSErr err = coerce(c, item, desired, &as)) return err;
    give(c.rt, as, out);
    return noErr;
}

uint32_t result(OSStatus status) { return uint32_t(int32_t(status)); }

GuestAddr currentEvent = 0;  // the event whose handler runs

// Whether an event's address is this program: its process by number or ID, its signature or its bundle ID.
bool addressedToSelf(const AppleEvent &event) {
    AEDesc address = {typeNull, nullptr};
    if (AEGetAttributeDesc(&event, keyAddressAttr, typeWildCard, &address) != noErr) return false;
    std::vector<uint8_t> bytes = descData(address);
    DescType type = address.descriptorType;
    AEDisposeDesc(&address);
    if (type == 'psn ' && bytes.size() >= 8) {
        ProcessSerialNumber psn, own = {0, 0};
        std::memcpy(&psn, bytes.data(), sizeof psn);
        GetCurrentProcess(&own);
        return (psn.highLongOfPSN == 0 && psn.lowLongOfPSN == kCurrentProcess) ||
               (psn.highLongOfPSN == own.highLongOfPSN && psn.lowLongOfPSN == own.lowLongOfPSN);
    }
    if (type == typeKernelProcessID && bytes.size() >= 4) {
        pid_t pid;
        std::memcpy(&pid, bytes.data(), sizeof pid);
        return pid == getpid();
    }
    NSDictionary *info = NSBundle.mainBundle.infoDictionary;
    if (type == typeApplSignature && bytes.size() >= 4) {
        OSType code;
        std::memcpy(&code, bytes.data(), sizeof code);
        NSData *signature = [info[@"CFBundleSignature"] dataUsingEncoding:NSMacOSRomanStringEncoding];
        return signature.length == 4 && OSReadBigInt32(signature.bytes, 0) == code;
    }
    if (type == typeApplicationBundleID)
        return [NSBundle.mainBundle.bundleIdentifier isEqualToString:[[[NSString alloc] initWithBytes:bytes.data()
                                                                                               length:bytes.size()
                                                                                             encoding:NSUTF8StringEncoding] autorelease]];
    return false;
}

}  // namespace

// A new Apple event of a class and ID addressed to this program, as a guest AEDesc for its handler.
GuestAddr b32::appkit::newAppleEvent(Runtime &rt, uint32_t cls, uint32_t id) {
    pid_t pid = getpid();
    AEDesc target = {typeNull, nullptr};
    AppleEvent event = {typeNull, nullptr};
    AECreateDesc(typeKernelProcessID, &pid, sizeof pid, &target);
    AECreateAppleEvent(cls, id, &target, kAutoGenerateReturnID, kAnyTransactionID, &event);
    AEDisposeDesc(&target);
    GuestAddr out = rt.heap().calloc(1, 8);
    give(rt, event, out);
    return out;
}
// Frees such an event, or a reply.
void b32::appkit::freeAppleEvent(Runtime &rt, GuestAddr desc) {
    GuestAddr handle = desc ? rt.mem().read<uint32_t>(desc + 4) : 0;
    if (handle) {
        std::lock_guard guard(heldLock);
        if (auto it = held.find(handle); it != held.end()) {
            AEDisposeDesc(&it->second);
            held.erase(it);
            rt.heap().free(rt.mem().read<uint32_t>(handle));
            rt.heap().free(handle);
        }
    }
    if (desc) rt.heap().free(desc);
}
GuestAddr b32::appkit::setCurrentAppleEvent(GuestAddr event) { return std::exchange(currentEvent, event); }

// --- descriptors --------------------------------------------------------------------------------

B32_THUNK(_AEInitializeDesc) {
    if (GuestAddr desc = c.args.ptr()) c.mem.write<uint32_t>(desc, 'null'), c.mem.write<uint32_t>(desc + 4, 0);
}
// OSErr AECreateDesc(DescType, const void *data, Size, AEDesc *result).
B32_THUNK(_AECreateDesc) {
    uint32_t type = c.args.u32();
    GuestAddr data = c.args.ptr();
    int32_t size = c.args.i32();
    GuestAddr out = c.args.ptr();
    if (!out) return c.ret(result(kParamErr));
    std::vector<uint8_t> bytes = guestData(c.mem, type, data, size);
    AEDesc desc = {typeNull, nullptr};
    OSErr err = AECreateDesc(type, bytes.data(), Size(bytes.size()), &desc);
    if (err == noErr) give(c.rt, desc, out);
    c.ret(result(err));
}
// OSErr AEDisposeDesc(AEDesc *).
B32_THUNK(_AEDisposeDesc) {
    GuestAddr desc = c.args.ptr();
    if (!desc) return c.ret(0);
    GuestAddr handle = c.mem.read<uint32_t>(desc + 4);
    {
        std::lock_guard guard(heldLock);
        if (auto it = handle ? held.find(handle) : held.end(); it != held.end()) {
            AEDisposeDesc(&it->second);
            held.erase(it);
            c.heap.free(c.mem.read<uint32_t>(handle));
            c.heap.free(handle);
        }
    }
    c.mem.write<uint32_t>(desc, 'null');
    c.mem.write<uint32_t>(desc + 4, 0);
    c.ret(0);
}
B32_THUNK(_AEDuplicateDesc) {
    Borrowed in(c, c.args.ptr());
    GuestAddr out = c.args.ptr();
    AEDesc copy = {typeNull, nullptr};
    OSErr err = AEDuplicateDesc(&in, &copy);
    if (err == noErr) give(c.rt, copy, out);
    c.ret(result(err));
}
// OSErr AECoerceDesc(const AEDesc *, DescType toType, AEDesc *result).
B32_THUNK(_AECoerceDesc) {
    Borrowed in(c, c.args.ptr());
    uint32_t type = c.args.u32();
    c.ret(result(giveAs(c, in.value(), type, c.args.ptr())));
}
// OSErr AECoercePtr(DescType, const void *data, Size, DescType toType, AEDesc *result).
B32_THUNK(_AECoercePtr) {
    uint32_t type = c.args.u32();
    GuestAddr data = c.args.ptr();
    int32_t size = c.args.i32();
    uint32_t to = c.args.u32();
    std::vector<uint8_t> bytes = guestData(c.mem, type, data, size);
    AEDesc in = {typeNull, nullptr};
    OSErr err = AECreateDesc(type, bytes.data(), Size(bytes.size()), &in);
    if (err == noErr) err = giveAs(c, in, to, c.args.ptr());
    AEDisposeDesc(&in);
    c.ret(result(err));
}
// OSErr AEGetDescData(const AEDesc *, void *data, Size maximum) and Size AEGetDescDataSize(const AEDesc *).
B32_THUNK(_AEGetDescData) {
    Borrowed in(c, c.args.ptr());
    GuestAddr data = c.args.ptr();
    c.ret(result(copyOut(c, in.value(), typeWildCard, 0, data, c.args.i32(), 0)));
}
B32_THUNK(_AEGetDescDataSize) {
    Borrowed in(c, c.args.ptr());
    c.ret(uint32_t(AEGetDescDataSize(&in)));
}
// OSErr AEReplaceDescData(DescType, const void *data, Size, AEDesc *).
B32_THUNK(_AEReplaceDescData) {
    uint32_t type = c.args.u32();
    GuestAddr data = c.args.ptr();
    int32_t size = c.args.i32();
    GuestAddr desc = c.args.ptr();
    if (!desc) return c.ret(result(kParamErr));
    std::vector<uint8_t> bytes = guestData(c.mem, type, data, size);
    AEDesc fresh = {typeNull, nullptr};
    OSErr err = AECreateDesc(type, bytes.data(), Size(bytes.size()), &fresh);
    if (err == noErr) give(c.rt, fresh, desc);
    c.ret(result(err));
}
B32_THUNK(_AECheckIsRecord) {
    Borrowed in(c, c.args.ptr());
    c.ret(AECheckIsRecord(&in) ? 1 : 0);
}
// OSStatus AEPrintDescToHandle(const AEDesc *, Handle *result): the text ends with a 0.
B32_THUNK(_AEPrintDescToHandle) {
    Borrowed in(c, c.args.ptr());
    GuestAddr out = c.args.ptr();
    Handle text = nullptr;
    OSStatus err = AEPrintDescToHandle(&in, &text);
    if (err == noErr && text && out) {
        uint32_t size = uint32_t(std::strlen(*text)) + 1;
        GuestAddr handle = newHandleOfSize(c, size);
        c.mem.copyIn(c.mem.read<uint32_t>(handle), *text, size);
        c.mem.write<uint32_t>(out, handle);
    }
    if (text) DisposeHandle(text);
    c.ret(result(err));
}
B32_THUNK(_AESizeOfFlattenedDesc) {
    Borrowed in(c, c.args.ptr());
    c.ret(uint32_t(AESizeOfFlattenedDesc(&in)));
}
// OSStatus AEFlattenDesc(const AEDesc *, Ptr buffer, Size, Size *actual) and AEUnflattenDesc(const void *, AEDesc *).
B32_THUNK(_AEFlattenDesc) {
    Borrowed in(c, c.args.ptr());
    GuestAddr buffer = c.args.ptr();
    int32_t size = c.args.i32();
    GuestAddr actualOut = c.args.ptr();
    Size actual = 0;
    OSStatus err = AEFlattenDesc(&in, buffer ? c.mem.ptr<char>(buffer) : nullptr, size, &actual);
    if (actualOut) c.mem.write<int32_t>(actualOut, int32_t(actual));
    c.ret(result(err));
}
B32_THUNK(_AEUnflattenDesc) {
    GuestAddr buffer = c.args.ptr(), out = c.args.ptr();
    AEDesc desc = {typeNull, nullptr};
    OSStatus err = buffer ? AEUnflattenDesc(c.mem.ptr<char>(buffer), &desc) : kParamErr;
    if (err == noErr) give(c.rt, desc, out);
    c.ret(result(err));
}

// --- lists and records --------------------------------------------------------------------------

// OSErr AECreateList(const void *factoring, Size, Boolean isRecord, AEDescList *result): no items share a prefix here.
B32_THUNK(_AECreateList) {
    c.args.ptr(), c.args.u32();
    bool record = c.args.u32() & 0xff;
    GuestAddr out = c.args.ptr();
    AEDesc list = {typeNull, nullptr};
    OSErr err = AECreateList(nullptr, 0, record, &list);
    if (err == noErr) give(c.rt, list, out);
    c.ret(result(err));
}
B32_THUNK(_AECountItems) {
    Borrowed in(c, c.args.ptr());
    GuestAddr out = c.args.ptr();
    long count = 0;
    OSErr err = AECountItems(&in, &count);
    if (err == noErr && out) c.mem.write<int32_t>(out, int32_t(count));
    c.ret(result(err));
}
// OSErr AEPutPtr(AEDescList *, long index, DescType, const void *data, Size): index 0 is the end.
B32_THUNK(_AEPutPtr) {
    GuestAddr desc = c.args.ptr();
    int32_t index = c.args.i32();
    uint32_t type = c.args.u32();
    GuestAddr data = c.args.ptr();
    std::vector<uint8_t> bytes = guestData(c.mem, type, data, c.args.i32());
    AEDesc *list = stored(c, desc);
    c.ret(result(list ? changed(c, desc, *list, AEPutPtr(list, index, type, bytes.data(), Size(bytes.size()))) : kWrongDataType));
}
B32_THUNK(_AEPutDesc) {
    GuestAddr desc = c.args.ptr();
    int32_t index = c.args.i32();
    Borrowed item(c, c.args.ptr());
    AEDesc *list = stored(c, desc);
    c.ret(result(list ? changed(c, desc, *list, AEPutDesc(list, index, &item)) : kWrongDataType));
}
// OSErr AEGetNthPtr(const AEDescList *, long index, DescType desired, AEKeyword *, DescType *typeCode, void *data,
// Size maximum, Size *actual) and AEGetNthDesc(const AEDescList *, long index, DescType desired, AEKeyword *, AEDesc *).
B32_THUNK(_AEGetNthPtr) {
    Borrowed list(c, c.args.ptr());
    int32_t index = c.args.i32();
    uint32_t desired = c.args.u32();
    GuestAddr keyOut = c.args.ptr(), typeOut = c.args.ptr(), data = c.args.ptr();
    int32_t maximum = c.args.i32();
    GuestAddr actual = c.args.ptr();
    AEKeyword key = typeWildCard;
    AEDesc item = {typeNull, nullptr};
    OSErr err = AEGetNthDesc(&list, index, typeWildCard, &key, &item);
    if (err == noErr) err = copyOut(c, item, desired, typeOut, data, maximum, actual);
    if (err == noErr && keyOut) c.mem.write<uint32_t>(keyOut, key);
    AEDisposeDesc(&item);
    c.ret(result(err));
}
B32_THUNK(_AEGetNthDesc) {
    Borrowed list(c, c.args.ptr());
    int32_t index = c.args.i32();
    uint32_t desired = c.args.u32();
    GuestAddr keyOut = c.args.ptr(), out = c.args.ptr();
    AEKeyword key = typeWildCard;
    AEDesc item = {typeNull, nullptr};
    OSErr err = AEGetNthDesc(&list, index, typeWildCard, &key, &item);
    if (err == noErr) err = giveAs(c, item, desired, out);
    if (err == noErr && keyOut) c.mem.write<uint32_t>(keyOut, key);
    AEDisposeDesc(&item);
    c.ret(result(err));
}
B32_THUNK(_AESizeOfNthItem) {
    Borrowed list(c, c.args.ptr());
    int32_t index = c.args.i32();
    GuestAddr typeOut = c.args.ptr(), sizeOut = c.args.ptr();
    DescType type = typeNull;
    Size size = 0;
    OSErr err = AESizeOfNthItem(&list, index, &type, &size);
    if (err == noErr && typeOut) c.mem.write<uint32_t>(typeOut, type);
    if (err == noErr && sizeOut) c.mem.write<int32_t>(sizeOut, int32_t(size));
    c.ret(result(err));
}
B32_THUNK(_AEDeleteItem) {
    AEDesc *list = stored(c, c.args.ptr());
    int32_t index = c.args.i32();
    c.ret(result(list ? AEDeleteItem(list, index) : kWrongDataType));
}

// --- Apple events: parameters and attributes ----------------------------------------------------

// OSErr AECreateAppleEvent(AEEventClass, AEEventID, const AEAddressDesc *target, AEReturnID (a short),
// AETransactionID, AppleEvent *result).
B32_THUNK(_AECreateAppleEvent) {
    uint32_t cls = c.args.u32(), id = c.args.u32();
    Borrowed target(c, c.args.ptr());
    int16_t returnID = int16_t(c.args.u32());
    int32_t transaction = c.args.i32();
    GuestAddr out = c.args.ptr();
    AppleEvent event = {typeNull, nullptr};
    OSErr err = AECreateAppleEvent(cls, id, &target, returnID, transaction, &event);
    if (err == noErr) give(c.rt, event, out);
    c.ret(result(err));
}

// OSStatus AEBuildDesc(AEDesc *, AEBuildError *, const char *format, ...) and AEBuildAppleEvent(class, id, address type,
// address, its length, returnID, transactionID, AppleEvent *, AEBuildError *, const char *format, ...): the host's, with
// the arguments its '@'s stand for made 64-bit (Apple's TN2045, table 3). A plain @ is an AEDesc *. Within a type's
// brackets it is a number for bool, shor, long, sing, doub and exte, a C string for TEXT, and for any other type a
// length and a pointer, or with @@ a handle.
namespace {
std::vector<uint64_t> buildArguments(Call &c, const char *format, std::vector<AEDesc> &descs, std::vector<Handle> &handles) {
    std::vector<uint64_t> words;
    descs.reserve(64);
    std::string type;
    bool inside = false;
    for (const char *p = format; p && *p; p++) {
        if (*p == '\'') {
            type.clear();
            for (p++; *p && *p != '\''; p++) type += *p;
            if (!*p) break;
        } else if (*p == '(') {
            inside = true;
        } else if (*p == ')') {
            inside = false;
            type.clear();
        } else if (*p != '@') {
            if (std::isalnum(uint8_t(*p))) {
                if (p == format || !std::isalnum(uint8_t(p[-1]))) type.clear();
                type += *p;
            } else if (*p != ' ') {
                type.clear();
            }
        } else if (p[1] == '@') {
            p++;
            GuestAddr handle = c.args.ptr(), data = handle ? c.mem.read<uint32_t>(handle) : 0;
            uint32_t size = handle ? uint32_t(c.cpu.call(c.rt.thunks().stubFor("_GetHandleSize"), {handle})) : 0;
            Handle copy = NewHandle(Size(size));
            if (copy && data) std::memcpy(*copy, c.mem.ptr<char>(data), size);
            handles.push_back(copy);
            words.push_back(uint64_t(copy));
        } else if (!inside) {
            Borrowed desc(c, c.args.ptr());
            AEDesc copy = {typeNull, nullptr};
            AEDuplicateDesc(&desc, &copy);
            if (descs.size() < 64) descs.push_back(copy);
            words.push_back(uint64_t(&descs.back()));
        } else {
            if (type == "bool" || type == "shor" || type == "long") {
                words.push_back(uint64_t(int64_t(c.args.i32())));
            } else if (type == "sing" || type == "doub" || type == "exte") {
                double value = c.args.f64();
                words.push_back(0);
                std::memcpy(&words.back(), &value, sizeof value);
            } else if (type == "TEXT") {
                words.push_back(uint64_t(c.mem.ptr<char>(c.args.ptr())));
            } else {
                words.push_back(uint64_t(int64_t(c.args.i32())));
                words.push_back(uint64_t(c.mem.ptr<char>(c.args.ptr())));
            }
        }
    }
    words.push_back(0);
    return words;
}
void writeBuildError(Call &c, GuestAddr out, const AEBuildError &error) {
    if (!out) return;
    c.mem.write<uint32_t>(out, error.fError);
    c.mem.write<uint32_t>(out + 4, error.fErrorPos);
}
}  // namespace
B32_THUNK(_AEBuildDesc) {
    GuestAddr out = c.args.ptr(), errorOut = c.args.ptr(), format = c.args.ptr();
    const char *text = format ? c.mem.ptr<char>(format) : "";
    std::vector<AEDesc> descs;
    std::vector<Handle> handles;
    std::vector<uint64_t> words = buildArguments(c, text, descs, handles);
    AEDesc made = {typeNull, nullptr};
    AEBuildError error = {};
    OSStatus err = vAEBuildDesc(&made, &error, text, reinterpret_cast<va_list>(words.data()));
    for (AEDesc &desc : descs) AEDisposeDesc(&desc);
    for (Handle handle : handles) DisposeHandle(handle);
    writeBuildError(c, errorOut, error);
    if (err == noErr) give(c.rt, made, out);
    c.ret(result(OSErr(err)));
}
B32_THUNK(_AEBuildAppleEvent) {
    uint32_t cls = c.args.u32(), id = c.args.u32(), addressType = c.args.u32();
    GuestAddr address = c.args.ptr();
    int32_t length = c.args.i32();
    int16_t returnID = int16_t(c.args.u32());
    int32_t transaction = c.args.i32();
    GuestAddr out = c.args.ptr(), errorOut = c.args.ptr(), format = c.args.ptr();
    const char *text = format ? c.mem.ptr<char>(format) : "";
    std::vector<uint8_t> target = guestData(c.mem, addressType, address, length);
    std::vector<AEDesc> descs;
    std::vector<Handle> handles;
    std::vector<uint64_t> words = buildArguments(c, text, descs, handles);
    AppleEvent event = {typeNull, nullptr};
    AEBuildError error = {};
    OSStatus err = vAEBuildAppleEvent(cls, id, addressType, target.data(), Size(target.size()), returnID, transaction, &event, &error, text,
                                      reinterpret_cast<va_list>(words.data()));
    for (AEDesc &desc : descs) AEDisposeDesc(&desc);
    for (Handle handle : handles) DisposeHandle(handle);
    writeBuildError(c, errorOut, error);
    if (err == noErr) give(c.rt, event, out);
    c.ret(result(OSErr(err)));
}

namespace {
using PutPtr = OSErr (*)(AppleEvent *, AEKeyword, DescType, const void *, Size);
using PutDesc = OSErr (*)(AppleEvent *, AEKeyword, const AEDesc *);
using GetDesc = OSErr (*)(const AppleEvent *, AEKeyword, DescType, AEDesc *);
using SizeOf = OSErr (*)(const AppleEvent *, AEKeyword, DescType *, Size *);

// (AppleEvent *, AEKeyword, DescType, const void *data, Size)
void putPtr(Call &c, PutPtr put) {
    GuestAddr desc = c.args.ptr();
    uint32_t key = c.args.u32(), type = c.args.u32();
    GuestAddr data = c.args.ptr();
    std::vector<uint8_t> bytes = guestData(c.mem, type, data, c.args.i32());
    AEDesc *event = stored(c, desc);
    c.ret(result(event ? changed(c, desc, *event, put(event, key, type, bytes.data(), Size(bytes.size()))) : kWrongDataType));
}
// (AppleEvent *, AEKeyword, const AEDesc *)
void putDesc(Call &c, PutDesc put) {
    GuestAddr desc = c.args.ptr();
    uint32_t key = c.args.u32();
    Borrowed item(c, c.args.ptr());
    AEDesc *event = stored(c, desc);
    c.ret(result(event ? changed(c, desc, *event, put(event, key, &item)) : kWrongDataType));
}
// (const AppleEvent *, AEKeyword, DescType desired, DescType *actual, void *data, Size maximum, Size *actualSize)
void getPtr(Call &c, GetDesc get) {
    Borrowed event(c, c.args.ptr());
    uint32_t key = c.args.u32(), desired = c.args.u32();
    GuestAddr typeOut = c.args.ptr(), data = c.args.ptr();
    int32_t maximum = c.args.i32();
    GuestAddr actual = c.args.ptr();
    AEDesc item = {typeNull, nullptr};
    OSErr err = get(&event, key, typeWildCard, &item);
    if (err == noErr) err = copyOut(c, item, desired, typeOut, data, maximum, actual);
    AEDisposeDesc(&item);
    c.ret(result(err));
}
// (const AppleEvent *, AEKeyword, DescType desired, AEDesc *result)
void getDesc(Call &c, GetDesc get) {
    Borrowed event(c, c.args.ptr());
    uint32_t key = c.args.u32(), desired = c.args.u32();
    GuestAddr out = c.args.ptr();
    AEDesc item = {typeNull, nullptr};
    OSErr err = get(&event, key, typeWildCard, &item);
    if (err == noErr) err = giveAs(c, item, desired, out);
    AEDisposeDesc(&item);
    c.ret(result(err));
}
// (const AppleEvent *, AEKeyword, DescType *, Size *)
void sizeOf(Call &c, SizeOf measure) {
    Borrowed event(c, c.args.ptr());
    uint32_t key = c.args.u32();
    GuestAddr typeOut = c.args.ptr(), sizeOut = c.args.ptr();
    DescType type = typeNull;
    Size size = 0;
    OSErr err = measure(&event, key, &type, &size);
    if (err == noErr && typeOut) c.mem.write<uint32_t>(typeOut, type);
    if (err == noErr && sizeOut) c.mem.write<int32_t>(sizeOut, int32_t(size));
    c.ret(result(err));
}
}  // namespace

B32_THUNK(_AEPutParamPtr) { putPtr(c, AEPutParamPtr); }
B32_THUNK(_AEPutParamDesc) { putDesc(c, AEPutParamDesc); }
B32_THUNK(_AEGetParamPtr) { getPtr(c, AEGetParamDesc); }
B32_THUNK(_AEGetParamDesc) { getDesc(c, AEGetParamDesc); }
B32_THUNK(_AESizeOfParam) { sizeOf(c, AESizeOfParam); }
B32_THUNK(_AEPutAttributePtr) { putPtr(c, AEPutAttributePtr); }
B32_THUNK(_AEPutAttributeDesc) { putDesc(c, AEPutAttributeDesc); }
B32_THUNK(_AEGetAttributePtr) { getPtr(c, AEGetAttributeDesc); }
B32_THUNK(_AEGetAttributeDesc) { getDesc(c, AEGetAttributeDesc); }
B32_THUNK(_AESizeOfAttribute) { sizeOf(c, AESizeOfAttribute); }
B32_THUNK(_AEDeleteParam) {
    AEDesc *event = stored(c, c.args.ptr());
    uint32_t key = c.args.u32();
    c.ret(result(event ? AEDeleteParam(event, key) : kWrongDataType));
}
// The keyed calls on a record are the parameter calls under other names in AEDataModel.h (macros), except these.
B32_THUNK(_AEPutKeyPtr) { putPtr(c, AEPutParamPtr); }
B32_THUNK(_AEPutKeyDesc) { putDesc(c, AEPutParamDesc); }
B32_THUNK(_AEGetKeyPtr) { getPtr(c, AEGetParamDesc); }
B32_THUNK(_AEGetKeyDesc) { getDesc(c, AEGetParamDesc); }

// OSErr AESend(const AppleEvent *, AppleEvent *reply, AESendMode, AESendPriority, long timeout, AEIdleUPP, AEFilterUPP)
// and OSStatus AESendMessage(const AppleEvent *, AppleEvent *reply, AESendMode, long timeout). To this program: its
// handler, called here. To another: procNotFound (-600), as if it were not open.
namespace {
void sendEvent(Call &c) {
    GuestAddr event = c.args.ptr(), reply = c.args.ptr();
    uint32_t mode = c.args.u32();
    AEDesc *host = stored(c, event);
    if (!host) return c.ret(result(kWrongDataType));
    uint32_t cls = 0, id = 0;
    DescType type;
    Size size;
    AEGetAttributePtr(host, keyEventClassAttr, typeType, &type, &cls, sizeof cls, &size);
    AEGetAttributePtr(host, keyEventIDAttr, typeType, &type, &id, sizeof id, &size);
    if (reply) c.mem.write<uint32_t>(reply, 'null'), c.mem.write<uint32_t>(reply + 4, 0);
    if (!addressedToSelf(*host)) {
        log("AESend: '%c%c%c%c' '%c%c%c%c' is for another application, not sent", char(cls >> 24), char(cls >> 16), char(cls >> 8),
            char(cls), char(id >> 24), char(id >> 16), char(id >> 8), char(id));
        return c.ret(result(kProcNotFound));
    }
    GuestAddr answer = newAppleEvent(c.rt, kCoreEventClass, kAEAnswer);
    int32_t status = dispatchAppleEvent(c, cls, id, event, answer);
    // The sender hears only that the event was delivered. The handler's status is in the reply.
    if ((mode & 3) == kAEWaitReply && reply) {
        if (AEDesc *back = stored(c, answer); back && status) AEPutParamPtr(back, keyErrorNumber, typeSInt32, &status, sizeof status);
        c.mem.write<uint32_t>(reply, c.mem.read<uint32_t>(answer));
        c.mem.write<uint32_t>(reply + 4, c.mem.read<uint32_t>(answer + 4));
        c.heap.free(answer);
        return c.ret(0);
    }
    freeAppleEvent(c.rt, answer);
    c.ret(0);
}
}  // namespace
B32_THUNK(_AESend) { sendEvent(c); }
B32_THUNK(_AESendMessage) { sendEvent(c); }

// The event being handled: OSErr AEGetTheCurrentEvent(AppleEvent *), AESetTheCurrentEvent(const AppleEvent *),
// AESuspendTheCurrentEvent(const AppleEvent *) and AEResumeTheCurrentEvent(const AppleEvent *, const AppleEvent *reply,
// AEEventHandlerUPP dispatcher, long refcon). A suspended event has no reply waiting for it here.
B32_THUNK(_AEGetTheCurrentEvent) {
    GuestAddr out = c.args.ptr();
    if (out) {
        c.mem.write<uint32_t>(out, currentEvent ? c.mem.read<uint32_t>(currentEvent) : 'null');
        c.mem.write<uint32_t>(out + 4, currentEvent ? c.mem.read<uint32_t>(currentEvent + 4) : 0);
    }
    c.ret(0);
}
B32_THUNK(_AESetTheCurrentEvent) { c.ret(0); }
B32_THUNK(_AESuspendTheCurrentEvent) { c.ret(0); }
B32_THUNK(_AEResumeTheCurrentEvent) { c.ret(0); }
B32_THUNK(_AEResetTimer) { c.ret(0); }

// --- object specifiers (AEObjects.h, AEHelpers) -------------------------------------------------

// OSErr CreateObjSpecifier(DescType desiredClass, AEDesc *container, DescType keyForm, AEDesc *keyData, Boolean
// disposeInputs, AEDesc *result).
B32_THUNK(_CreateObjSpecifier) {
    uint32_t cls = c.args.u32();
    GuestAddr containerDesc = c.args.ptr();
    uint32_t form = c.args.u32();
    GuestAddr keyDesc = c.args.ptr();
    bool dispose = c.args.u32() & 0xff;
    GuestAddr out = c.args.ptr();
    AEDesc made = {typeNull, nullptr};
    OSErr err;
    {
        Borrowed container(c, containerDesc), key(c, keyDesc);
        err = CreateObjSpecifier(cls, const_cast<AEDesc *>(&container), form, const_cast<AEDesc *>(&key), false, &made);
    }
    if (err == noErr) give(c.rt, made, out);
    if (dispose)
        for (GuestAddr desc : {containerDesc, keyDesc}) {
            if (AEDesc *host = stored(c, desc)) {
                AEDisposeDesc(host);
                std::lock_guard guard(heldLock);
                held.erase(c.mem.read<uint32_t>(desc + 4));
            }
            if (desc) c.mem.write<uint32_t>(desc, 'null'), c.mem.write<uint32_t>(desc + 4, 0);
        }
    c.ret(result(err));
}
