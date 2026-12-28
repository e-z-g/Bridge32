// The processors a Mac program reads with host_info, and the Mac's memory from there and from sysctlbyname.
// Alawar's engine starts as many threads as host_info has processors and waits for them.
#include <mach/mach.h>
#include <stdint.h>
#include <stdio.h>
#include <sys/sysctl.h>

int main(void) {
    int failures = 0;
    struct host_basic_info info = {0};
    mach_msg_type_number_t count = HOST_BASIC_INFO_COUNT;
    kern_return_t result = host_info(mach_host_self(), HOST_BASIC_INFO, (host_info_t)&info, &count);
    uint64_t memory = 0;
    size_t size = sizeof memory;
    int named = sysctlbyname("hw.memsize", &memory, &size, NULL, 0);
    printf("host_info %d: %d of %d processors, %llu bytes, type %d, %u words; hw.memsize %d: %llu bytes\n", result,
           info.avail_cpus, info.max_cpus, info.max_mem, info.cpu_type, count, named, memory);
    if (result != KERN_SUCCESS || info.avail_cpus < 1 || info.max_cpus < info.avail_cpus) failures++;
    if (named != 0 || size != 8 || memory < (1ull << 30) || memory != info.max_mem) failures++;
    // Room for five words, as a program from before 10.5 has: nothing past them is written.
    integer_t old[8] = {0, 0, 0, 0, 0, 1234, 1234, 1234};
    count = 5;
    result = host_info(mach_host_self(), HOST_BASIC_INFO, (host_info_t)old, &count);
    if (result != KERN_SUCCESS || count != 5 || old[0] != info.max_cpus || old[5] != 1234) failures++;
    printf(failures ? "hostinfo failed: %d\n" : "hostinfo passed\n", failures);
    return failures != 0;
}
