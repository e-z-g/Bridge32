// Guest threads for the APIs that make their own (Multiprocessing Services' tasks), started as pthread_create
// starts them (pthread.cpp).
#pragma once

#include "core/mem/GuestMemory.h"

#include <cstdint>
#include <functional>

namespace b32 {

class Runtime;

// Runs fn(arg) on a new guest thread, detached; `started`, if given, is called on that thread before fn (the Thread
// Manager waits there for its turn), and `finished` with what fn returned (or what it exited with). The answer is
// the thread's pthread_t.
GuestAddr startGuestThread(Runtime &rt, GuestAddr fn, GuestAddr arg, std::function<void(uint32_t result)> finished,
                           std::function<void()> started = nullptr);
// The pthread_t of the calling thread when the guest started it (pthread_create, startGuestThread), else 0.
GuestAddr startedGuestThread();
// Lets a thread pthread_create_suspended_np made start, given its Mach port; false if there is none waiting.
bool resumeSuspendedStart(uint32_t port);

}  // namespace b32
