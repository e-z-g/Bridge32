// CoreMIDI (MIDIServices.h) for i386 programs: the Mac's devices, ports and packets. A MIDI object is a 32-bit number on the host and
// a 32-bit pointer to nothing a program reads in the guest, so the numbers go over as they are. Packet lists, notifications and
// callbacks are made over: the guest's packets follow each other with no padding, their time stamps are in the guest's clock.
// Before 30 December 2026 no client could be made, and MIDITrail ended with an error message.
#include "core/GuestClock.h"
#include "core/Log.h"
#include "core/Runtime.h"
#include "core/objc/Bridge.h"
#include "core/thunks/CTable.h"
#include "core/thunks/Thunks.h"

#if defined(B32_GUEST_MAC) && defined(B32_GUEST_I386)

#import <CoreMIDI/CoreMIDI.h>
#import <Foundation/Foundation.h>

#include <algorithm>
#include <cstring>
#include <mutex>
#include <unordered_map>
#include <vector>

using namespace b32;

namespace {

constexpr uint32_t kFirstPacket = 4, kPacketTime = 0, kPacketLength = 8, kPacketData = 10;  // MIDIPacketList and MIDIPacket, packed

struct Callback {
    GuestAddr function = 0, refcon = 0;
};
std::mutex callbacksLock;
std::unordered_map<uint32_t, Callback *> callbacks;  // by client, port or endpoint; kept for the run, as the host may still call

CFStringRef stringArgument(Call &c) { return (CFStringRef)c.rt.bridge().toHost(c.args.ptr()); }
void giveNumber(Call &c, GuestAddr out, uint32_t value, OSStatus status) {
    if (out) c.mem.write<uint32_t>(out, status == noErr ? value : 0);
    c.ret(uint32_t(status));
}
// A guest's packet list as the host's, whose packets start on 4-byte boundaries.
std::vector<uint8_t> hostPackets(Call &c, GuestAddr list) {
    const uint32_t count = std::min(c.mem.read<uint32_t>(list), 65536u);
    std::vector<uint8_t> made(sizeof(MIDIPacketList) + size_t(count) * 280 + 65536);
    auto *to = reinterpret_cast<MIDIPacketList *>(made.data());
    MIDIPacket *at = MIDIPacketListInit(to);
    GuestAddr from = list + kFirstPacket;
    for (uint32_t i = 0; i < count && at; i++) {
        const uint64_t when = c.mem.read<uint64_t>(from + kPacketTime);
        const uint16_t length = c.mem.read<uint16_t>(from + kPacketLength);
        at = MIDIPacketListAdd(to, made.size(), at, when ? hostTime(when) : 0, length, c.mem.ptr<uint8_t>(from + kPacketData));
        from += kPacketData + length;
    }
    return made;
}
void packetsRead(const MIDIPacketList *list, void *context, void *source) {
    auto *callback = static_cast<Callback *>(context);
    if (!callback->function) return;
    Runtime &rt = objc::Bridge::shared()->runtime();
    GuestMemory &mem = rt.mem();
    uint32_t size = kFirstPacket;
    const MIDIPacket *packet = &list->packet[0];
    for (uint32_t i = 0; i < list->numPackets; i++, packet = MIDIPacketNext(packet)) size += kPacketData + packet->length;
    const GuestAddr made = rt.heap().alloc(size);
    mem.write<uint32_t>(made, list->numPackets);
    GuestAddr to = made + kFirstPacket;
    packet = &list->packet[0];
    for (uint32_t i = 0; i < list->numPackets; i++, packet = MIDIPacketNext(packet)) {
        mem.write<uint64_t>(to + kPacketTime, guestTime(packet->timeStamp));
        mem.write<uint16_t>(to + kPacketLength, packet->length);
        mem.copyIn(to + kPacketData, packet->data, packet->length);
        to += kPacketData + packet->length;
    }
    Runtime::threadCpu().call(callback->function, {made, callback->refcon, uint32_t(uintptr_t(source))});
    rt.heap().free(made);
}
// A device came or went, or an object's property changed, whose name is an object.
void notified(const MIDINotification *message, void *context) {
    auto *callback = static_cast<Callback *>(context);
    if (!callback->function) return;
    Runtime &rt = objc::Bridge::shared()->runtime();
    const GuestAddr made = rt.heap().calloc(1, 32);
    uint32_t size = std::min<uint32_t>(message->messageSize, 32);
    if (message->messageID == kMIDIMsgPropertyChanged) {
        const auto *change = reinterpret_cast<const MIDIObjectPropertyChangeNotification *>(message);
        size = 20;
        rt.mem().write<uint32_t>(made + 8, change->object);
        rt.mem().write<int32_t>(made + 12, change->objectType);
        rt.mem().write<uint32_t>(made + 16, rt.bridge().toGuest((id)change->propertyName));
    } else {
        rt.mem().copyIn(made, message, size);
    }
    rt.mem().write<int32_t>(made, message->messageID);
    rt.mem().write<uint32_t>(made + 4, size);
    Runtime::threadCpu().call(callback->function, {made, callback->refcon});
    rt.heap().free(made);
}

}  // namespace

B32_THUNK(_MIDIClientCreate) {
    CFStringRef name = stringArgument(c);
    auto *callback = new Callback{c.args.ptr(), c.args.ptr()};
    GuestAddr out = c.args.ptr();
    MIDIClientRef client = 0;
    const OSStatus status = MIDIClientCreate(name ?: CFSTR(""), notified, callback, &client);
    if (status != noErr) log("MIDIClientCreate: %d", int(status));
    giveNumber(c, out, client, status);
}
B32_THUNK(_MIDIClientDispose) {
    const uint32_t client = c.args.u32();
    c.ret(client ? uint32_t(MIDIClientDispose(client)) : 0);  // DOSBox disposes of the one it asked for even with none made
}
B32_THUNK(_MIDIInputPortCreate) {
    const uint32_t client = c.args.u32();
    CFStringRef name = stringArgument(c);
    auto *callback = new Callback{c.args.ptr(), c.args.ptr()};
    GuestAddr out = c.args.ptr();
    MIDIPortRef port = 0;
    const OSStatus status = MIDIInputPortCreate(client, name ?: CFSTR(""), packetsRead, callback, &port);
    giveNumber(c, out, port, status);
}
B32_THUNK(_MIDIOutputPortCreate) {
    const uint32_t client = c.args.u32();
    CFStringRef name = stringArgument(c);
    GuestAddr out = c.args.ptr();
    MIDIPortRef port = 0;
    const OSStatus status = MIDIOutputPortCreate(client, name ?: CFSTR(""), &port);
    giveNumber(c, out, port, status);
}
B32_THUNK(_MIDIPortDispose) { c.ret(uint32_t(MIDIPortDispose(c.args.u32()))); }
B32_THUNK(_MIDIPortConnectSource) {
    const uint32_t port = c.args.u32(), source = c.args.u32(), refcon = c.args.u32();
    c.ret(uint32_t(MIDIPortConnectSource(port, source, reinterpret_cast<void *>(uintptr_t(refcon)))));
}
B32_THUNK(_MIDIPortDisconnectSource) {
    const uint32_t port = c.args.u32(), source = c.args.u32();
    c.ret(uint32_t(MIDIPortDisconnectSource(port, source)));
}

B32_THUNK(_MIDIGetNumberOfDevices) { c.ret(uint32_t(MIDIGetNumberOfDevices())); }
B32_THUNK(_MIDIGetDevice) { c.ret(MIDIGetDevice(c.args.u32())); }
B32_THUNK(_MIDIGetNumberOfExternalDevices) { c.ret(uint32_t(MIDIGetNumberOfExternalDevices())); }
B32_THUNK(_MIDIGetExternalDevice) { c.ret(MIDIGetExternalDevice(c.args.u32())); }
B32_THUNK(_MIDIDeviceGetNumberOfEntities) { c.ret(uint32_t(MIDIDeviceGetNumberOfEntities(c.args.u32()))); }
B32_THUNK(_MIDIDeviceGetEntity) {
    const uint32_t device = c.args.u32();
    c.ret(MIDIDeviceGetEntity(device, c.args.u32()));
}
B32_THUNK(_MIDIEntityGetNumberOfSources) { c.ret(uint32_t(MIDIEntityGetNumberOfSources(c.args.u32()))); }
B32_THUNK(_MIDIEntityGetSource) {
    const uint32_t entity = c.args.u32();
    c.ret(MIDIEntityGetSource(entity, c.args.u32()));
}
B32_THUNK(_MIDIEntityGetNumberOfDestinations) { c.ret(uint32_t(MIDIEntityGetNumberOfDestinations(c.args.u32()))); }
B32_THUNK(_MIDIEntityGetDestination) {
    const uint32_t entity = c.args.u32();
    c.ret(MIDIEntityGetDestination(entity, c.args.u32()));
}
B32_THUNK(_MIDIEntityGetDevice) {
    const uint32_t entity = c.args.u32();
    MIDIDeviceRef device = 0;
    const OSStatus status = MIDIEntityGetDevice(entity, &device);
    giveNumber(c, c.args.ptr(), device, status);
}
B32_THUNK(_MIDIEndpointGetEntity) {
    const uint32_t endpoint = c.args.u32();
    MIDIEntityRef entity = 0;
    const OSStatus status = MIDIEndpointGetEntity(endpoint, &entity);
    giveNumber(c, c.args.ptr(), entity, status);
}
B32_THUNK(_MIDIGetNumberOfSources) { c.ret(uint32_t(MIDIGetNumberOfSources())); }
B32_THUNK(_MIDIGetSource) { c.ret(MIDIGetSource(c.args.u32())); }
B32_THUNK(_MIDIGetNumberOfDestinations) { c.ret(uint32_t(MIDIGetNumberOfDestinations())); }
B32_THUNK(_MIDIGetDestination) { c.ret(MIDIGetDestination(c.args.u32())); }
B32_THUNK(_MIDIDestinationCreate) {
    const uint32_t client = c.args.u32();
    CFStringRef name = stringArgument(c);
    auto *callback = new Callback{c.args.ptr(), c.args.ptr()};
    GuestAddr out = c.args.ptr();
    MIDIEndpointRef endpoint = 0;
    const OSStatus status = MIDIDestinationCreate(client, name ?: CFSTR(""), packetsRead, callback, &endpoint);
    giveNumber(c, out, endpoint, status);
}
B32_THUNK(_MIDISourceCreate) {
    const uint32_t client = c.args.u32();
    CFStringRef name = stringArgument(c);
    GuestAddr out = c.args.ptr();
    MIDIEndpointRef endpoint = 0;
    const OSStatus status = MIDISourceCreate(client, name ?: CFSTR(""), &endpoint);
    giveNumber(c, out, endpoint, status);
}
B32_THUNK(_MIDIEndpointDispose) { c.ret(uint32_t(MIDIEndpointDispose(c.args.u32()))); }

B32_THUNK(_MIDIObjectGetIntegerProperty) {
    const uint32_t object = c.args.u32();
    CFStringRef property = stringArgument(c);
    GuestAddr out = c.args.ptr();
    SInt32 value = 0;
    const OSStatus status = property ? MIDIObjectGetIntegerProperty(object, property, &value) : OSStatus(kMIDIUnknownProperty);
    if (out && status == noErr) c.mem.write<int32_t>(out, value);
    c.ret(uint32_t(status));
}
B32_THUNK(_MIDIObjectSetIntegerProperty) {
    const uint32_t object = c.args.u32();
    CFStringRef property = stringArgument(c);
    c.ret(property ? uint32_t(MIDIObjectSetIntegerProperty(object, property, c.args.i32())) : uint32_t(kMIDIUnknownProperty));
}
B32_THUNK(_MIDIObjectGetStringProperty) {
    const uint32_t object = c.args.u32();
    CFStringRef property = stringArgument(c), value = nullptr;
    GuestAddr out = c.args.ptr();
    const OSStatus status = property ? MIDIObjectGetStringProperty(object, property, &value) : OSStatus(kMIDIUnknownProperty);
    if (out) c.mem.write<uint32_t>(out, status == noErr && value ? c.rt.bridge().toGuest((id)value) : 0);
    c.ret(uint32_t(status));
}
B32_THUNK(_MIDIObjectSetStringProperty) {
    const uint32_t object = c.args.u32();
    CFStringRef property = stringArgument(c), value = stringArgument(c);
    c.ret(property && value ? uint32_t(MIDIObjectSetStringProperty(object, property, value)) : uint32_t(kMIDIUnknownProperty));
}
B32_THUNK(_MIDIObjectGetDataProperty) {
    const uint32_t object = c.args.u32();
    CFStringRef property = stringArgument(c);
    GuestAddr out = c.args.ptr();
    CFDataRef value = nullptr;
    const OSStatus status = property ? MIDIObjectGetDataProperty(object, property, &value) : OSStatus(kMIDIUnknownProperty);
    if (out) c.mem.write<uint32_t>(out, status == noErr && value ? c.rt.bridge().toGuest((id)value) : 0);
    c.ret(uint32_t(status));
}
B32_THUNK(_MIDIObjectGetProperties) {
    const uint32_t object = c.args.u32();
    GuestAddr out = c.args.ptr();
    CFPropertyListRef value = nullptr;
    const OSStatus status = MIDIObjectGetProperties(object, &value, Boolean(c.args.u32() & 0xff));
    if (out) c.mem.write<uint32_t>(out, status == noErr && value ? c.rt.bridge().toGuest((id)value) : 0);
    c.ret(uint32_t(status));
}
B32_THUNK(_MIDIObjectFindByUniqueID) {
    const int32_t wanted = c.args.i32();
    GuestAddr out = c.args.ptr(), typeOut = c.args.ptr();
    MIDIObjectRef object = 0;
    MIDIObjectType type = kMIDIObjectType_Other;
    const OSStatus status = MIDIObjectFindByUniqueID(wanted, &object, &type);
    if (typeOut) c.mem.write<int32_t>(typeOut, type);
    giveNumber(c, out, object, status);
}

B32_THUNK(_MIDISend) {
    const uint32_t port = c.args.u32(), destination = c.args.u32();
    const GuestAddr list = c.args.ptr();
    if (!list) return c.ret(uint32_t(paramErr));
    c.ret(uint32_t(MIDISend(port, destination, reinterpret_cast<const MIDIPacketList *>(hostPackets(c, list).data()))));
}
B32_THUNK(_MIDIReceived) {
    const uint32_t source = c.args.u32();
    const GuestAddr list = c.args.ptr();
    if (!list) return c.ret(uint32_t(paramErr));
    c.ret(uint32_t(MIDIReceived(source, reinterpret_cast<const MIDIPacketList *>(hostPackets(c, list).data()))));
}
B32_THUNK(_MIDIFlushOutput) { c.ret(uint32_t(MIDIFlushOutput(c.args.u32()))); }
B32_THUNK(_MIDIRestart) { c.ret(0); }  // the Mac's drivers are left running

// OSStatus MIDISendSysex(MIDISysexSendRequest *): destination 0, data 4, bytesToSend 8, complete 12, completionProc 16, refcon 20.
// The data is sent whole and the request marked complete when the Mac says so.
namespace {
struct Sysex {
    MIDISysexSendRequest request;
    std::vector<uint8_t> data;
    GuestAddr guest;
};
void sysexSent(MIDISysexSendRequest *request) {
    auto *sysex = static_cast<Sysex *>(request->completionRefCon);
    GuestMemory &mem = objc::Bridge::shared()->runtime().mem();
    mem.write<uint32_t>(sysex->guest + 8, request->bytesToSend);
    mem.write<uint8_t>(sysex->guest + 12, 1);
    if (const GuestAddr done = mem.read<uint32_t>(sysex->guest + 16)) Runtime::threadCpu().call(done, {sysex->guest});
    delete sysex;
}
}  // namespace
B32_THUNK(_MIDISendSysex) {
    const GuestAddr guest = c.args.ptr();
    if (!guest) return c.ret(uint32_t(paramErr));
    auto *sysex = new Sysex;
    sysex->guest = guest;
    const uint32_t size = std::min(c.mem.read<uint32_t>(guest + 8), 1u << 24);
    const uint8_t *data = c.mem.ptr<uint8_t>(c.mem.read<uint32_t>(guest + 4));
    sysex->data.assign(data, data + size);
    sysex->request = {};
    sysex->request.destination = c.mem.read<uint32_t>(guest);
    sysex->request.data = sysex->data.data();
    sysex->request.bytesToSend = size;
    sysex->request.completionProc = sysexSent;
    sysex->request.completionRefCon = sysex;
    const OSStatus status = MIDISendSysex(&sysex->request);
    if (status != noErr) delete sysex;
    c.ret(uint32_t(status));
}

// MIDIPacket *MIDIPacketListInit(MIDIPacketList *), MIDIPacket *MIDIPacketListAdd(MIDIPacketList *, ByteCount listSize, MIDIPacket
// *current, MIDITimeStamp, ByteCount n, const Byte *data): NULL when the list has no room. Data for the time of the packet before,
// neither being system exclusive, goes on that packet.
B32_THUNK(_MIDIPacketListInit) {
    const GuestAddr list = c.args.ptr();
    c.mem.write<uint32_t>(list, 0);
    c.ret(list + kFirstPacket);
}
B32_THUNK(_MIDIPacketListAdd) {
    const GuestAddr list = c.args.ptr();
    const uint32_t room = c.args.u32();
    GuestAddr at = c.args.ptr();
    const uint64_t when = c.args.u64();
    const uint32_t n = c.args.u32();
    const GuestAddr data = c.args.ptr();
    const uint32_t count = c.mem.read<uint32_t>(list);
    if (!at || !n) return c.ret(at);
    const uint8_t first = c.mem.read<uint8_t>(data);
    if (count) {
        const uint16_t length = c.mem.read<uint16_t>(at + kPacketLength);
        const uint8_t begun = length ? c.mem.read<uint8_t>(at + kPacketData) : 0xF0;
        if (c.mem.read<uint64_t>(at + kPacketTime) == when && begun != 0xF0 && first != 0xF0 && (first & 0x80) && (begun & 0x80) && length + n <= 0xFFFF) {
            if (at + kPacketData + length + n > list + room) return c.ret(0);
            c.mem.copyIn(at + kPacketData + length, c.mem.ptr<uint8_t>(data), n);
            c.mem.write<uint16_t>(at + kPacketLength, uint16_t(length + n));
            return c.ret(at);
        }
        at += kPacketData + length;
    }
    if (n > 0xFFFF || at + kPacketData + n > list + room) return c.ret(0);
    c.mem.write<uint64_t>(at + kPacketTime, when);
    c.mem.write<uint16_t>(at + kPacketLength, uint16_t(n));
    c.mem.copyIn(at + kPacketData, c.mem.ptr<uint8_t>(data), n);
    c.mem.write<uint32_t>(list, count + 1);
    c.ret(at);
}
B32_THUNK(_MIDIPacketNext) {
    const GuestAddr packet = c.args.ptr();
    c.ret(packet + kPacketData + c.mem.read<uint16_t>(packet + kPacketLength));
}

#endif
