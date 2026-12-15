// Grand Central Dispatch on the host's libdispatch. Queues, groups,
// semaphores and sources are host objects (OS_dispatch_*) that the bridge
// proxies like any other; guest blocks become host blocks (core/objc/Blocks.h),
// so the host's queues run guest code on their own threads, each of which
// gets a guest CPU when it first calls in.
//
// What needs converting by hand: dispatch_time_t is 64-bit (two guest
// words), dispatch_once's predicate is a 32-bit long, the *_f variants take
// guest functions, and the framework's globals (_dispatch_main_q, the queue
// attributes and source types) are guest variables aliased to the host's.

#include "core/Log.h"
#include "core/Runtime.h"
#include "MainQueue.h"
#include "core/objc/Blocks.h"
#include "core/objc/Bridge.h"

#import <Foundation/Foundation.h>
#include <dispatch/dispatch.h>

#include <mutex>
#include <pthread.h>

using namespace b32;

MainQueueHold b32::mainQueueHold = nullptr;

namespace {

objc::Bridge &bridge(Call &c) { return c.rt.bridge(); }
template <typename T> T object(Call &c) { return (T)bridge(c).toHost(c.args.ptr()); }
GuestAddr guest(Call &c, id object) { return bridge(c).toGuest(object); }

// A guest function and its context, for the *_f variants.
struct GuestFunction {
    GuestAddr fn, context;
};
void callGuestFunction(void *data) {
    auto *f = static_cast<GuestFunction *>(data);
    Runtime::threadCpu().call(f->fn, {f->context});
    delete f;
}
GuestFunction *guestFunction(Call &c) {
    GuestAddr context = c.args.ptr();
    return new GuestFunction{c.args.ptr(), context};
}

bool isData(Call &c, GuestAddr p, const char *symbol) { return p && p == c.rt.dataSymbol(symbol); }

dispatch_queue_attr_t queueAttr(Call &c, GuestAddr attr) {
    return isData(c, attr, "__dispatch_queue_attr_concurrent") ? DISPATCH_QUEUE_CONCURRENT : DISPATCH_QUEUE_SERIAL;
}

dispatch_source_type_t sourceType(Call &c, GuestAddr type) {
    if (isData(c, type, "__dispatch_source_type_timer")) return DISPATCH_SOURCE_TYPE_TIMER;
    if (isData(c, type, "__dispatch_source_type_data_add")) return DISPATCH_SOURCE_TYPE_DATA_ADD;
    if (isData(c, type, "__dispatch_source_type_data_or")) return DISPATCH_SOURCE_TYPE_DATA_OR;
    if (isData(c, type, "__dispatch_source_type_read")) return DISPATCH_SOURCE_TYPE_READ;
    if (isData(c, type, "__dispatch_source_type_write")) return DISPATCH_SOURCE_TYPE_WRITE;
    if (isData(c, type, "__dispatch_source_type_signal")) return DISPATCH_SOURCE_TYPE_SIGNAL;
    if (isData(c, type, "__dispatch_source_type_vnode")) return DISPATCH_SOURCE_TYPE_VNODE;
    // 10.9's: the system's memory pressure, handle unused, the mask the levels to report (dispatch/source.h);
    // the host's own (G5's Mystery of the Opera).
    if (isData(c, type, "__dispatch_source_type_memorypressure")) return DISPATCH_SOURCE_TYPE_MEMORYPRESSURE;
    fatal("unsupported dispatch source type 0x%08x", type);
}

}  // namespace

// --- the framework's globals ----------------------------------------------------------------

// dispatch_get_main_queue() is &_dispatch_main_q.
B32_DATA(__dispatch_main_q, 64) { rt.bridge().aliasObject(addr, dispatch_get_main_queue()); }
// Compared by address in queueAttr() and sourceType().
B32_DATA(__dispatch_queue_attr_concurrent, 16) {}
B32_DATA(__dispatch_source_type_timer, 16) {}
B32_DATA(__dispatch_source_type_data_add, 16) {}
B32_DATA(__dispatch_source_type_data_or, 16) {}
B32_DATA(__dispatch_source_type_read, 16) {}
B32_DATA(__dispatch_source_type_write, 16) {}
B32_DATA(__dispatch_source_type_signal, 16) {}
B32_DATA(__dispatch_source_type_vnode, 16) {}
B32_DATA(__dispatch_source_type_memorypressure, 16) {}

// --- queues ------------------------------------------------------------------------------------

B32_THUNK(_dispatch_get_global_queue) {
    long priority = c.args.i32();
    c.ret(guest(c, dispatch_get_global_queue(priority, c.args.u32())));
}
B32_THUNK(_dispatch_get_main_queue) { c.ret(guest(c, dispatch_get_main_queue())); }
// CoreFoundation's private call that runs the blocks waiting on the main queue, which a program finds with dlsym
// (The Island: Castaway 2's quit drains the main queue with it while it waits for its game thread, and crashed
// calling the NULL it got). The host's runs the host's main queue, where the guest's main-queue blocks are.
extern "C" void _dispatch_main_queue_callback_4CF(void *);
B32_THUNK(__dispatch_main_queue_callback_4CF) {
    if (pthread_main_np()) _dispatch_main_queue_callback_4CF(nullptr);
}
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
B32_THUNK(_dispatch_get_current_queue) { c.ret(guest(c, dispatch_get_current_queue())); }
#pragma clang diagnostic pop

// dispatch_queue_attr_t dispatch_queue_attr_make_with_qos_class(dispatch_queue_attr_t,
//     dispatch_qos_class_t, int relative_priority): the QoS is dropped, the attr kept.
B32_THUNK(_dispatch_queue_attr_make_with_qos_class) { c.ret(c.args.ptr()); }

// dispatch_queue_t dispatch_queue_create(const char *label, dispatch_queue_attr_t attr)
B32_THUNK(_dispatch_queue_create) {
    GuestAddr label = c.args.ptr();
    dispatch_queue_attr_t attr = queueAttr(c, c.args.ptr());
    c.ret(guest(c, dispatch_queue_create(label ? c.mem.cstr(label) : nullptr, attr)));
}

// dispatch_queue_t dispatch_queue_create_with_target(const char *label, dispatch_queue_attr_t,
//                                                    dispatch_queue_t target)
B32_THUNK(_dispatch_queue_create_with_target$V2) {
    GuestAddr label = c.args.ptr();
    dispatch_queue_attr_t attr = queueAttr(c, c.args.ptr());
    auto target = object<dispatch_queue_t>(c);
    c.ret(guest(c, dispatch_queue_create_with_target(label ? c.mem.cstr(label) : nullptr, attr, target)));
}

B32_THUNK(_dispatch_queue_get_label) {
    const char *label = dispatch_queue_get_label(object<dispatch_queue_t>(c));
    c.ret(label ? c.rt.internString(label) : 0);
}

B32_THUNK(_dispatch_set_target_queue) {
    auto obj = object<dispatch_object_t>(c);
    dispatch_set_target_queue(obj, object<dispatch_queue_t>(c));
}

namespace {
// libdispatch crashes on a null queue or block; say which, with the guest's values.
void checkQueueAndBlock(Call &c, const char *fn, id queue, id block) {
    if (!queue || !block)
        fatal("%s with %s (queue 0x%08x, block 0x%08x, from 0x%08x)", fn, queue ? "no block" : "no queue",
              c.cpu.arg(0), c.cpu.arg(1), c.cpu.returnAddress());
}
}  // namespace

B32_THUNK(_dispatch_async) {
    auto queue = object<dispatch_queue_t>(c);
    auto block = object<dispatch_block_t>(c);
    checkQueueAndBlock(c, "dispatch_async", queue, block);
    if (mainQueueHold && mainQueueHold(queue, block)) return;
    dispatch_async(queue, block);
}
B32_THUNK(_dispatch_sync) {
    auto queue = object<dispatch_queue_t>(c);
    auto block = object<dispatch_block_t>(c);
    checkQueueAndBlock(c, "dispatch_sync", queue, block);
    dispatch_sync(queue, block);
}
B32_THUNK(_dispatch_barrier_async) {
    auto queue = object<dispatch_queue_t>(c);
    dispatch_barrier_async(queue, object<dispatch_block_t>(c));
}
B32_THUNK(_dispatch_barrier_sync) {
    auto queue = object<dispatch_queue_t>(c);
    dispatch_barrier_sync(queue, object<dispatch_block_t>(c));
}

// void dispatch_after(dispatch_time_t when, dispatch_queue_t, dispatch_block_t)
B32_THUNK(_dispatch_after) {
    dispatch_time_t when = c.args.u64();
    auto queue = object<dispatch_queue_t>(c);
    dispatch_after(when, queue, object<dispatch_block_t>(c));
}

// void dispatch_apply(size_t iterations, dispatch_queue_t, void (^block)(size_t))
B32_THUNK(_dispatch_apply) {
    size_t iterations = c.args.u32();
    auto queue = object<dispatch_queue_t>(c);
    dispatch_apply(iterations, queue, object<void (^)(size_t)>(c));
}

B32_THUNK(_dispatch_async_f) {
    auto queue = object<dispatch_queue_t>(c);
    void *context = guestFunction(c);
    if (mainQueueHold && mainQueueHold(queue, ^{ callGuestFunction(context); })) return;
    dispatch_async_f(queue, context, callGuestFunction);
}
B32_THUNK(_dispatch_sync_f) {
    auto queue = object<dispatch_queue_t>(c);
    dispatch_sync_f(queue, guestFunction(c), callGuestFunction);
}
B32_THUNK(_dispatch_after_f) {
    dispatch_time_t when = c.args.u64();
    auto queue = object<dispatch_queue_t>(c);
    dispatch_after_f(when, queue, guestFunction(c), callGuestFunction);
}

// void dispatch_once(dispatch_once_t *predicate, dispatch_block_t): the
// predicate is a 32-bit long, ~0 once done. The block runs right here.
namespace {
std::recursive_mutex onceLock;
}
B32_THUNK(_dispatch_once) {
    GuestAddr predicate = c.args.ptr(), block = c.args.ptr();
    if (c.mem.read<int32_t>(predicate) == -1) return;
    std::lock_guard guard(onceLock);
    if (c.mem.read<int32_t>(predicate) == -1) return;
    c.cpu.call(c.mem.read<uint32_t>(block + 12), {block});  // the block's invoke
    c.mem.write<int32_t>(predicate, -1);
}
B32_THUNK(_dispatch_once_f) {
    GuestAddr predicate = c.args.ptr(), context = c.args.ptr(), fn = c.args.ptr();
    if (c.mem.read<int32_t>(predicate) == -1) return;
    std::lock_guard guard(onceLock);
    if (c.mem.read<int32_t>(predicate) == -1) return;
    c.cpu.call(fn, {context});
    c.mem.write<int32_t>(predicate, -1);
}

// --- objects -------------------------------------------------------------------------------------

B32_THUNK(_dispatch_retain) { [object<id>(c) retain]; }
B32_THUNK(_dispatch_release) { [object<id>(c) release]; }
B32_THUNK(_dispatch_suspend) { dispatch_suspend(object<dispatch_object_t>(c)); }
B32_THUNK(_dispatch_resume) { dispatch_resume(object<dispatch_object_t>(c)); }

// --- time --------------------------------------------------------------------------------------

// dispatch_time_t dispatch_time(dispatch_time_t when, int64_t delta)
B32_THUNK(_dispatch_time) {
    dispatch_time_t when = c.args.u64();
    c.ret64(dispatch_time(when, int64_t(c.args.u64())));
}

// dispatch_time_t dispatch_walltime(const struct timespec *when, int64_t delta):
// the guest's timespec is two 32-bit words.
B32_THUNK(_dispatch_walltime) {
    GuestAddr when = c.args.ptr();
    int64_t delta = int64_t(c.args.u64());
    if (!when) {
        c.ret64(dispatch_walltime(nullptr, delta));
        return;
    }
    struct timespec ts = {c.mem.read<int32_t>(when), c.mem.read<int32_t>(when + 4)};
    c.ret64(dispatch_walltime(&ts, delta));
}

// --- groups ----------------------------------------------------------------------------------

B32_THUNK(_dispatch_group_create) { c.ret(guest(c, dispatch_group_create())); }
B32_THUNK(_dispatch_group_enter) { dispatch_group_enter(object<dispatch_group_t>(c)); }
B32_THUNK(_dispatch_group_leave) { dispatch_group_leave(object<dispatch_group_t>(c)); }
B32_THUNK(_dispatch_group_async) {
    auto group = object<dispatch_group_t>(c);
    auto queue = object<dispatch_queue_t>(c);
    dispatch_group_async(group, queue, object<dispatch_block_t>(c));
}
B32_THUNK(_dispatch_group_async_f) {
    auto group = object<dispatch_group_t>(c);
    auto queue = object<dispatch_queue_t>(c);
    dispatch_group_async_f(group, queue, guestFunction(c), callGuestFunction);
}
B32_THUNK(_dispatch_group_notify) {
    auto group = object<dispatch_group_t>(c);
    auto queue = object<dispatch_queue_t>(c);
    dispatch_group_notify(group, queue, object<dispatch_block_t>(c));
}
// long dispatch_group_wait(dispatch_group_t, dispatch_time_t timeout)
B32_THUNK(_dispatch_group_wait) {
    auto group = object<dispatch_group_t>(c);
    c.ret(uint32_t(dispatch_group_wait(group, c.args.u64())));
}

// --- semaphores --------------------------------------------------------------------------------

B32_THUNK(_dispatch_semaphore_create) { c.ret(guest(c, dispatch_semaphore_create(c.args.i32()))); }
B32_THUNK(_dispatch_semaphore_signal) { c.ret(uint32_t(dispatch_semaphore_signal(object<dispatch_semaphore_t>(c)))); }
// long dispatch_semaphore_wait(dispatch_semaphore_t, dispatch_time_t timeout)
B32_THUNK(_dispatch_semaphore_wait) {
    auto semaphore = object<dispatch_semaphore_t>(c);
    c.ret(uint32_t(dispatch_semaphore_wait(semaphore, c.args.u64())));
}

// --- sources -----------------------------------------------------------------------------------

// dispatch_source_t dispatch_source_create(dispatch_source_type_t, uintptr_t handle,
//                                          unsigned long mask, dispatch_queue_t)
B32_THUNK(_dispatch_source_create) {
    dispatch_source_type_t type = sourceType(c, c.args.ptr());
    uintptr_t handle = c.args.u32();
    unsigned long mask = c.args.u32();
    c.ret(guest(c, dispatch_source_create(type, handle, mask, object<dispatch_queue_t>(c))));
}
// void dispatch_source_set_timer(dispatch_source_t, dispatch_time_t start, uint64_t interval, uint64_t leeway)
B32_THUNK(_dispatch_source_set_timer) {
    auto source = object<dispatch_source_t>(c);
    dispatch_time_t start = c.args.u64();
    uint64_t interval = c.args.u64();
    dispatch_source_set_timer(source, start, interval, c.args.u64());
}
B32_THUNK(_dispatch_source_set_event_handler) {
    auto source = object<dispatch_source_t>(c);
    dispatch_source_set_event_handler(source, object<dispatch_block_t>(c));
}
B32_THUNK(_dispatch_source_set_cancel_handler) {
    auto source = object<dispatch_source_t>(c);
    dispatch_source_set_cancel_handler(source, object<dispatch_block_t>(c));
}
B32_THUNK(_dispatch_source_cancel) { dispatch_source_cancel(object<dispatch_source_t>(c)); }
B32_THUNK(_dispatch_source_testcancel) { c.ret(uint32_t(dispatch_source_testcancel(object<dispatch_source_t>(c)))); }
B32_THUNK(_dispatch_source_get_data) { c.ret(uint32_t(dispatch_source_get_data(object<dispatch_source_t>(c)))); }
B32_THUNK(_dispatch_source_merge_data) {
    auto source = object<dispatch_source_t>(c);
    dispatch_source_merge_data(source, c.args.u32());
}

// --- queue-specific values -------------------------------------------------------------------
// Keys and values are guest words, kept as is (the guest only compares them).
// A guest destructor isn't run: the value is the guest's to free.

// void dispatch_queue_set_specific(dispatch_queue_t, const void *key, void *context, dispatch_function_t)
B32_THUNK(_dispatch_queue_set_specific) {
    auto queue = object<dispatch_queue_t>(c);
    auto key = reinterpret_cast<const void *>(uintptr_t(c.args.ptr()));
    auto context = reinterpret_cast<void *>(uintptr_t(c.args.ptr()));
    dispatch_queue_set_specific(queue, key, context, nullptr);
}
B32_THUNK(_dispatch_queue_get_specific) {
    auto queue = object<dispatch_queue_t>(c);
    auto key = reinterpret_cast<const void *>(uintptr_t(c.args.ptr()));
    c.ret(uint32_t(uintptr_t(dispatch_queue_get_specific(queue, key))));
}
B32_THUNK(_dispatch_get_specific) {
    auto key = reinterpret_cast<const void *>(uintptr_t(c.args.ptr()));
    c.ret(uint32_t(uintptr_t(dispatch_get_specific(key))));
}

// --- object contexts and finalizers --------------------------------------------------------------
// dispatch_set_context, dispatch_get_context and dispatch_set_finalizer_f: the guest's context and finalizer, both
// guest words, are kept in a record that is the host object's context, and the host's finalizer runs the guest's
// with the context when the object goes (Royal Trouble's).
namespace {
struct GuestContext {
    GuestAddr context = 0, finalizer = 0;
};
void finalizeGuest(void *data) {
    auto *held = static_cast<GuestContext *>(data);
    if (held->finalizer) Runtime::threadCpu().call(held->finalizer, {held->context});
    delete held;
}
GuestContext *contextRecord(dispatch_object_t object) {
    auto *held = static_cast<GuestContext *>(dispatch_get_context(object));
    if (!held) {
        held = new GuestContext;
        dispatch_set_context(object, held);
        dispatch_set_finalizer_f(object, finalizeGuest);
    }
    return held;
}
}  // namespace
// void dispatch_set_context(dispatch_object_t, void *context)
B32_THUNK(_dispatch_set_context) {
    auto obj = object<dispatch_object_t>(c);
    GuestAddr context = c.args.ptr();
    if (obj) contextRecord(obj)->context = context;
}
// void *dispatch_get_context(dispatch_object_t)
B32_THUNK(_dispatch_get_context) {
    auto obj = object<dispatch_object_t>(c);
    auto *held = obj ? static_cast<GuestContext *>(dispatch_get_context(obj)) : nullptr;
    c.ret(held ? held->context : 0);
}
// void dispatch_set_finalizer_f(dispatch_object_t, dispatch_function_t)
B32_THUNK(_dispatch_set_finalizer_f) {
    auto obj = object<dispatch_object_t>(c);
    GuestAddr finalizer = c.args.ptr();
    if (obj) contextRecord(obj)->finalizer = finalizer;
}

// void dispatch_apply_f(size_t iterations, dispatch_queue_t, void *context, void (*work)(void *, size_t))
B32_THUNK(_dispatch_apply_f) {
    size_t iterations = c.args.u32();
    auto queue = object<dispatch_queue_t>(c);
    GuestAddr context = c.args.ptr(), work = c.args.ptr();
    dispatch_apply(iterations, queue, ^(size_t i) { Runtime::threadCpu().call(work, {context, uint32_t(i)}); });
}

// --- dispatch data and I/O -------------------------------------------------------------------------
// Dispatch data objects are the host's, proxied. Their bytes are in host memory, so wherever the guest is handed a
// buffer (dispatch_data_create_map, dispatch_data_apply) they are copied into a guest block first, which the data
// object that owns it frees when it goes. A guest handler or applier block is copied to the guest heap and its invoke
// called with guest words: the bridge's own block conversion would hand it host pointers (Royal Trouble reads its
// files with dispatch_read).
namespace {
// The guest's invoke of a copied guest block, called with `args` after the block itself; the low byte of the result.
uint32_t invokeGuestBlock(GuestMemory &mem, GuestAddr block, std::initializer_list<uint32_t> args) {
    std::vector<uint32_t> all{block};
    all.insert(all.end(), args);
    return uint32_t(Runtime::threadCpu().call(mem.read<uint32_t>(block + 12), all));
}
// A host dispatch data object over a new guest block holding `data`'s bytes, and that block.
dispatch_data_t mapIntoGuest(Call &c, dispatch_data_t data, GuestAddr &block) {
    size_t size = dispatch_data_get_size(data);
    block = c.heap.alloc(uint32_t(std::max<size_t>(size, 1)));
    if (!block) fatal("dispatch data: no guest memory for %zu bytes", size);
    GuestMemory *mem = &c.mem;
    GuestAddr at = block;
    dispatch_data_apply(data, ^bool(dispatch_data_t, size_t offset, const void *bytes, size_t length) {
        mem->copyIn(at + GuestAddr(offset), bytes, length);
        return true;
    });
    GuestHeap *heap = &c.heap;
    GuestAddr owned = block;
    return dispatch_data_create(c.mem.ptr<void>(block), size, nullptr, ^{ heap->free(owned); });
}
}  // namespace

// dispatch_data_t dispatch_data_create(const void *buffer, size_t size, dispatch_queue_t, dispatch_block_t destructor):
// the bytes are copied, and a destructor block (the default is 0) is run on the queue at once, since the buffer is
// no longer used.
B32_THUNK(_dispatch_data_create) {
    GuestAddr buffer = c.args.ptr();
    uint32_t size = c.args.u32();
    auto queue = object<dispatch_queue_t>(c);
    GuestAddr destructor = c.args.ptr();
    dispatch_data_t data = dispatch_data_create(size ? c.mem.ptr<void>(buffer) : nullptr, size, nullptr,
                                                DISPATCH_DATA_DESTRUCTOR_DEFAULT);
    if (destructor) {
        dispatch_block_t done = (dispatch_block_t)objc::blocks::toHost(bridge(c), destructor);
        dispatch_async(queue ?: dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), done);
    }
    c.ret(guest(c, data));
}
B32_THUNK(_dispatch_data_get_size) { c.ret(uint32_t(dispatch_data_get_size(object<dispatch_data_t>(c)))); }
// dispatch_data_t dispatch_data_create_subrange(dispatch_data_t, size_t offset, size_t length)
B32_THUNK(_dispatch_data_create_subrange) {
    auto data = object<dispatch_data_t>(c);
    uint32_t offset = c.args.u32(), length = c.args.u32();
    c.ret(guest(c, dispatch_data_create_subrange(data, offset, length)));
}
// dispatch_data_t dispatch_data_create_concat(dispatch_data_t, dispatch_data_t)
B32_THUNK(_dispatch_data_create_concat) {
    auto first = object<dispatch_data_t>(c);
    auto second = object<dispatch_data_t>(c);
    c.ret(guest(c, dispatch_data_create_concat(first, second)));
}
// dispatch_data_t dispatch_data_copy_region(dispatch_data_t, size_t location, size_t *offset)
B32_THUNK(_dispatch_data_copy_region) {
    auto data = object<dispatch_data_t>(c);
    uint32_t location = c.args.u32();
    GuestAddr offsetOut = c.args.ptr();
    size_t offset = 0;
    dispatch_data_t region = dispatch_data_copy_region(data, location, &offset);
    if (offsetOut) c.mem.write<uint32_t>(offsetOut, uint32_t(offset));
    c.ret(guest(c, region));
}
// dispatch_data_t dispatch_data_create_map(dispatch_data_t, const void **buffer, size_t *size): one region in guest
// memory.
B32_THUNK(_dispatch_data_create_map) {
    auto data = object<dispatch_data_t>(c);
    GuestAddr bufferOut = c.args.ptr(), sizeOut = c.args.ptr();
    GuestAddr block = 0;
    dispatch_data_t map = mapIntoGuest(c, data, block);
    if (bufferOut) c.mem.write<uint32_t>(bufferOut, block);
    if (sizeOut) c.mem.write<uint32_t>(sizeOut, uint32_t(dispatch_data_get_size(map)));
    c.ret(guest(c, map));
}
// bool dispatch_data_apply(dispatch_data_t, bool (^applier)(dispatch_data_t region, size_t offset, const void *buffer,
// size_t size)): the whole object as one region, in guest memory.
B32_THUNK(_dispatch_data_apply) {
    auto data = object<dispatch_data_t>(c);
    GuestAddr applier = c.args.ptr();
    if (dispatch_data_get_size(data) == 0) return c.ret(1);
    GuestAddr block = 0;
    dispatch_data_t map = mapIntoGuest(c, data, block);
    GuestAddr copy = objc::blocks::copy(bridge(c), applier);
    uint32_t more = invokeGuestBlock(c.mem, copy, {guest(c, map), 0, block, uint32_t(dispatch_data_get_size(map))});
    objc::blocks::release(bridge(c), copy);
    [map release];
    c.ret(more & 0xFF ? 1 : 0);
}
namespace {
// A dispatch_read or dispatch_write handler, void (^)(dispatch_data_t data, int error): the guest block, copied, and
// a host block that calls it with the data object's guest word.
void (^ioHandler(Call &c, GuestAddr handler))(dispatch_data_t, int) {
    GuestAddr copy = objc::blocks::copy(bridge(c), handler);
    objc::Bridge *br = &bridge(c);
    GuestMemory *mem = &c.mem;
    return [^(dispatch_data_t data, int error) {
        invokeGuestBlock(*mem, copy, {data ? br->toGuest(data) : 0, uint32_t(error)});
        objc::blocks::release(*br, copy);
    } copy];
}
}  // namespace
// void dispatch_read(dispatch_fd_t, size_t length, dispatch_queue_t, void (^handler)(dispatch_data_t, int))
B32_THUNK(_dispatch_read) {
    int fd = c.args.i32();
    uint32_t length = c.args.u32();
    auto queue = object<dispatch_queue_t>(c);
    auto handler = ioHandler(c, c.args.ptr());
    dispatch_read(fd, length == 0xFFFFFFFF ? SIZE_MAX : length, queue, handler);
    [handler release];
}
// void dispatch_write(dispatch_fd_t, dispatch_data_t, dispatch_queue_t, void (^handler)(dispatch_data_t, int))
B32_THUNK(_dispatch_write) {
    int fd = c.args.i32();
    auto data = object<dispatch_data_t>(c);
    auto queue = object<dispatch_queue_t>(c);
    auto handler = ioHandler(c, c.args.ptr());
    dispatch_write(fd, data, queue, handler);
    [handler release];
}
