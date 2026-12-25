#pragma once

#include <cstdint>
#include <mach/mach_time.h>

// The clock a guest reads with mach_absolute_time, UpTime, AudioGetCurrentHostTime and the host times in its callbacks.
// On an Intel Mac one tick was one nanosecond (mach_timebase_info gave 1/1), and some i386 programs use the ticks as
// nanoseconds without converting them: Nevosoft's games divide UpTime by 1,000,000 for their milliseconds. Apple
// Silicon's ticks are 125/3 ns, so an i386 guest is given nanoseconds. Other guests are given the host's ticks and
// timebase: a PowerPC Mac's ticks were not nanoseconds, and its programs convert them.
namespace b32 {

inline mach_timebase_info_data_t hostTimebase() {
    static const mach_timebase_info_data_t base = [] {
        mach_timebase_info_data_t b;
        mach_timebase_info(&b);
        return b;
    }();
    return base;
}
inline uint64_t scaleTime(uint64_t t, uint32_t numer, uint32_t denom) {
    return uint64_t(static_cast<unsigned __int128>(t) * numer / denom);
}

#if defined(B32_GUEST_I386)
inline mach_timebase_info_data_t guestTimebase() { return {1, 1}; }
inline uint64_t guestTime(uint64_t host) { return scaleTime(host, hostTimebase().numer, hostTimebase().denom); }
inline uint64_t hostTime(uint64_t guest) { return scaleTime(guest, hostTimebase().denom, hostTimebase().numer); }
#else
inline mach_timebase_info_data_t guestTimebase() { return hostTimebase(); }
inline uint64_t guestTime(uint64_t host) { return host; }
inline uint64_t hostTime(uint64_t guest) { return guest; }
#endif

inline uint64_t guestNow() { return guestTime(mach_absolute_time()); }
inline uint64_t nanosFromGuestTime(uint64_t t) { return scaleTime(t, guestTimebase().numer, guestTimebase().denom); }
inline uint64_t guestTimeFromNanos(uint64_t n) { return scaleTime(n, guestTimebase().denom, guestTimebase().numer); }

}  // namespace b32
