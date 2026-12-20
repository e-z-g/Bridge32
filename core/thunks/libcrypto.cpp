// OpenSSL's libcrypto (0.9.7, which Mac OS X shipped), as far as the games that link it get.

#include "core/thunks/Thunks.h"

#include <atomic>
#include <mutex>

using namespace b32;

// int CRYPTO_set_mem_functions(malloc, realloc, free): 1 for done. Nothing here allocates on the
// guest's behalf, so there is nothing to switch over.
B32_THUNK(_CRYPTO_set_mem_functions) { c.ret(1); }

// OpenSSL 0.9.7 and 0.9.8 lock their shared state (the random pool, error queues, reference counts) only through a
// callback the program sets, and name every thread by getpid() until the program sets another. A program that uses
// them from two threads without setting both races: in Final Fury two threads seed the random pool at once at start,
// one reads st_idx past the pool's end, and ssleay_rand_add hashes a negative length until the read reaches an
// unmapped page (2 runs of 6 stopped there). A Mac's timing makes that race rare; run here it is not. Runtime.cpp
// points the guest libcrypto's CRYPTO_lock and CRYPTO_thread_id at these two, so its locks are real ones whatever
// callbacks the program sets.
namespace {
std::recursive_mutex opensslLocks[64];
std::atomic<uint32_t> nextOpensslThread{1};
}  // namespace

// void CRYPTO_lock(int mode, int type, const char *file, int line): mode has CRYPTO_LOCK (1) or CRYPTO_UNLOCK (2).
// Dynamic locks (a negative type, for engines) are not kept.
B32_THUNK(___b32_CRYPTO_lock) {
    int mode = c.args.i32(), type = c.args.i32();
    if (type < 0) return;
    std::recursive_mutex &lock = opensslLocks[type % 64];
    if (mode & 1)
        lock.lock();
    else if (mode & 2)
        lock.unlock();
}
// unsigned long CRYPTO_thread_id(void): a number for each thread, the same for the thread's life.
B32_THUNK(___b32_CRYPTO_thread_id) {
    thread_local uint32_t id = nextOpensslThread++;
    c.ret(id);
}
