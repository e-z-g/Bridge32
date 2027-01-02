// Hand-written replacements for host methods that can't be called generically:
// varargs (stringWithFormat:, arrayWithObjects:), and methods whose pointer
// arguments need more than a type encoding to convert (fast enumeration,
// id buffers with counts).
#pragma once

#include "Bridge.h"

namespace b32::objc {

struct OverrideCall {
    Call &c;
    Bridge &bridge;
    id receiver;          // host receiver
    GuestAddr guestReceiver;
    SEL sel;
    const char *name;
    Args &args;           // positioned at the first argument after _cmd
    GuestAddr retPtr;     // stret result pointer, or 0
    // For a guest's super send, the host class the lookup starts at (the guest subclass's host superclass);
    // otherwise nil. Only overrides marked with B32_OVERRIDE_ACCEPTS_SUPER see super sends, and those call
    // the host method found from here, not through the receiver (whose class is the guest's, back in the guest).
    Class superClass = nil;
};

using OverrideFn = void (*)(OverrideCall &);

// Marks an override as handling a guest's super send of its selector (through OverrideCall::superClass).
struct OverrideAcceptsSuper {
    explicit OverrideAcceptsSuper(OverrideFn fn);
};
bool overrideAcceptsSuper(OverrideFn fn);

// Whether a host NSHashTable was made (by the guest) with a personality that isn't objects, so
// it holds plain guest values (overrides.mm).
bool isRawHashTable(id table);
// What a CF collection the guest made holds as plain guest values rather than objects: 1 for its
// values, 2 for its keys, 0 for neither (core/thunks/corefoundation.mm).
int rawCollectionFlags(id collection);
id asObjects(Bridge &bridge, id collection);
// Marks a CF collection made on the host as holding plain values, as CFArrayCreate with NULL callbacks does (1 values,
// 2 keys): HIToolbarCopyItems's array of toolbar items.
void markRawCollection(id collection, int flags);
// Decides from the receiver alone (without reading arguments) whether the
// override applies, e.g. -bounds only for UIScreen.
using OverrideCondition = bool (*)(id receiver);

struct OverrideRegistry {
    // overGuestCategories: the override also takes the place of a guest category's method of that
    // name on the host class, which otherwise runs first.
    OverrideRegistry(std::initializer_list<const char *> selectors, OverrideFn fn, OverrideCondition when = nullptr,
                     bool overGuestCategories = false);
};

#define B32_OVERRIDE_CONCAT2(a, b) a##b
#define B32_OVERRIDE_CONCAT(a, b) B32_OVERRIDE_CONCAT2(a, b)
// B32_OVERRIDE("sel1:", "sel2:") { ... uses `o` ... }
#define B32_OVERRIDE(...) B32_OVERRIDE_IMPL(B32_OVERRIDE_CONCAT(override_, __LINE__), __VA_ARGS__)
#define B32_OVERRIDE_IMPL(fn, ...)                                                    \
    static void fn(::b32::objc::OverrideCall &o);                                     \
    static ::b32::objc::OverrideRegistry B32_OVERRIDE_CONCAT(fn, _registry)({__VA_ARGS__}, fn); \
    static void fn(::b32::objc::OverrideCall &o)

// B32_OVERRIDE_WHEN(condition, "sel") { ... } applies only when
// condition(receiver) is true; other receivers take the generic path.
#define B32_OVERRIDE_WHEN(condition, ...) B32_OVERRIDE_WHEN_IMPL(B32_OVERRIDE_CONCAT(override_, __LINE__), condition, __VA_ARGS__)
#define B32_OVERRIDE_WHEN_IMPL(fn, condition, ...)                                    \
    static void fn(::b32::objc::OverrideCall &o);                                     \
    static ::b32::objc::OverrideRegistry B32_OVERRIDE_CONCAT(fn, _registry)({__VA_ARGS__}, fn, condition); \
    static void fn(::b32::objc::OverrideCall &o)

// B32_OVERRIDE_WHEN_SUPER(condition, "sel") { ... }: as B32_OVERRIDE_WHEN, and for a guest's super send too.
#define B32_OVERRIDE_WHEN_SUPER(condition, ...) B32_OVERRIDE_WHEN_SUPER_IMPL(B32_OVERRIDE_CONCAT(override_, __LINE__), condition, __VA_ARGS__)
#define B32_OVERRIDE_WHEN_SUPER_IMPL(fn, condition, ...)                              \
    static void fn(::b32::objc::OverrideCall &o);                                     \
    static ::b32::objc::OverrideRegistry B32_OVERRIDE_CONCAT(fn, _registry)({__VA_ARGS__}, fn, condition); \
    static ::b32::objc::OverrideAcceptsSuper B32_OVERRIDE_CONCAT(fn, _super)(fn);     \
    static void fn(::b32::objc::OverrideCall &o)

// B32_OVERRIDE_OVER_GUEST(condition, "sel") { ... }: as B32_OVERRIDE_WHEN, and in place of a guest
// category's method of the same name on the host class too, for a category that reads the host
// class's private ivars, which the guest can't see.
#define B32_OVERRIDE_OVER_GUEST(condition, ...) B32_OVERRIDE_OVER_GUEST_IMPL(B32_OVERRIDE_CONCAT(override_, __LINE__), condition, __VA_ARGS__)
#define B32_OVERRIDE_OVER_GUEST_IMPL(fn, condition, ...)                              \
    static void fn(::b32::objc::OverrideCall &o);                                     \
    static ::b32::objc::OverrideRegistry B32_OVERRIDE_CONCAT(fn, _registry)({__VA_ARGS__}, fn, condition, true); \
    static void fn(::b32::objc::OverrideCall &o)

// How deep the guest is in -[NSApplication terminate:] (core/appkit/appkit.mm). AppKit runs the run loop there and
// draws windows; a guest view's -drawRect: is not sent on meanwhile (Dispatch.mm's trampolineEntry).
extern int guestTerminateDepth;
// The control whose cell a guest is setting on this thread (core/appkit/appkit.mm's -setCell:): AppKit asks for its -cell meanwhile, and is
// given the stored one, not a guest override's.
extern thread_local id controlBeingSetUp;
// How deep this thread is in a guest view's -drawRect:.
extern thread_local int guestDrawDepth;

}  // namespace b32::objc
