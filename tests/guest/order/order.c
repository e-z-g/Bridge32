// The order of one thread's stores and loads as another thread sees them, which x86 keeps and an arm64 host does not
// by itself. One thread writes a growing number to a line of data and then to a flag, again and again without
// waiting. The other reads the flag and then that line, which must be at least as new. The emulator leaves barriers
// out for a thread's own stack, so the cases are the ways that could go wrong. With no barriers at all each case
// finds dozens to hundreds of stale reads in each run.
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>

#define ROUNDS 6000000u
#define SLOTS 256u

// A line of data and the flag at a fixed distance from it, for code that has only one address.
typedef struct { volatile uint32_t value, pad[63]; } Line;
static Line lines[SLOTS + 1];
#define FLAG (lines[SLOTS].value)
static volatile uint32_t *volatile base;
static volatile int done;

static void putPlain(uint32_t round) {
    volatile uint32_t *at = &lines[round % SLOTS].value;
    *at = round;
    FLAG = round;
}
static int getPlain(void) {
    uint32_t round = FLAG;
    uint32_t got = lines[round % SLOTS].value;
    return got < round;
}

// The same through %ebp, as code without a frame pointer may have it: %ebp is the first line's address.
static void putEbp(uint32_t round) {
    uint32_t offset = round % SLOTS * sizeof(Line);
    __asm__ volatile("pushl %%ebp\n\tmovl %0, %%ebp\n\tmovl %1, (%%ebp)\n\tmovl %1, (%2)\n\tpopl %%ebp"
                     : : "a"((uint32_t)(uintptr_t)lines + offset), "c"(round), "d"(&FLAG) : "memory");
}
static int getEbp(void) {
    uint32_t round, got;
    __asm__ volatile("pushl %%ebp\n\tmovl %2, %%ebp\n\tmovl (%%ebp), %%ecx\n\tmovl %%ecx, %%edx\n\t"
                     "andl $255, %%edx\n\tshll $8, %%edx\n\tleal (%3,%%edx), %%ebp\n\tmovl (%%ebp), %%eax\n\tpopl %%ebp"
                     : "=&c"(round), "=&a"(got) : "S"(&FLAG), "D"(lines) : "memory", "cc", "edx");
    return got < round;
}

// The data on the writing thread's stack, whose address the other thread has.
static void *writer(void *arg) {
    int kind = (int)(intptr_t)arg;
    volatile uint32_t mine[SLOTS * 16];
    for (unsigned i = 0; i < SLOTS * 16; i++) mine[i] = 0;
    base = mine;
    for (uint32_t round = 1; round <= ROUNDS; round++) {
        if (kind == 0) putPlain(round);
        if (kind == 1) putEbp(round);
        if (kind == 2) {
            mine[round % SLOTS * 16] = round;
            FLAG = round;
        }
    }
    done = 1;
    while (done != 2) {}  // `mine` is read until then
    return 0;
}

static void *reader(void *arg) {
    int kind = (int)(intptr_t)arg;
    intptr_t stale = 0;
    while (!base) {}
    while (!done) {
        if (kind == 0) stale += getPlain();
        if (kind == 1) stale += getEbp();
        if (kind == 2) {
            uint32_t round = FLAG;
            stale += base[round % SLOTS * 16] < round;
        }
    }
    done = 2;
    return (void *)stale;
}

int main(void) {
    static const char *const names[] = {"plain", "through %ebp", "another thread's stack"};
    int failures = 0;
    for (int kind = 0; kind < 3; kind++) {
        pthread_t a, b;
        void *stale = 0;
        for (unsigned i = 0; i <= SLOTS; i++) lines[i].value = 0;
        base = 0;
        done = 0;
        pthread_create(&b, 0, reader, (void *)(intptr_t)kind);
        pthread_create(&a, 0, writer, (void *)(intptr_t)kind);
        pthread_join(a, 0);
        pthread_join(b, &stale);
        if (stale) {
            printf("%s: %d stale reads\n", names[kind], (int)(intptr_t)stale);
            failures++;
        }
    }
    if (failures) {
        printf("order failed: %d\n", failures);
        return 1;
    }
    printf("order passed\n");
    return 0;
}
