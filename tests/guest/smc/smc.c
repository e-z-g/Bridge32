// Guest code that rewrites itself, in ordinary data memory. Writes only need
// the emulator's slow path on pages holding translated code, and every case
// here is a way of getting that wrong and running stale code.
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <strings.h>

#define PAGE 4096

static uint8_t storage[PAGE * 8];

// mov eax, imm32; ret
#define FN_SIZE 6
static void emit(volatile uint8_t *at, uint32_t value) {
    at[0] = 0xB8;
    at[1] = value & 0xFF;
    at[2] = (value >> 8) & 0xFF;
    at[3] = (value >> 16) & 0xFF;
    at[4] = (value >> 24) & 0xFF;
    at[5] = 0xC3;
}

static uint32_t run(volatile uint8_t *at) { return ((uint32_t(*)(void))(uintptr_t)at)(); }

static int failures;
static void expect(const char *what, uint32_t got, uint32_t want) {
    if (got == want) return;
    printf("%s: got %u, want %u\n", what, got, want);
    failures++;
}

int main(void) {
    volatile uint8_t *page = (volatile uint8_t *)(((uintptr_t)storage + PAGE - 1) & ~(uintptr_t)(PAGE - 1));

    // A page already written as plain data, which then gains code.
    for (int i = 0; i < PAGE; i++) page[i] = 0;
    emit(page, 1);
    expect("data page gains code", run(page), 1);

    // Rewriting the only block on a page, again and again, with data writes
    // to the same page in between.
    for (uint32_t i = 2; i < 2000; i++) {
        page[PAGE - 1] = (uint8_t)i;
        emit(page, i);
        page[PAGE - 2] = (uint8_t)i;
        expect("rewritten block", run(page), i);
    }

    // Two blocks on one page: rewriting the first must leave the page
    // protected for the second.
    volatile uint8_t *second = page + 64;
    for (uint32_t i = 1; i < 1000; i++) {
        emit(page, i);
        emit(second, i + 1);
        expect("first of two", run(page), i);
        expect("second of two", run(second), i + 1);
        page[1] = (uint8_t)(i * 3);
        page[2] = page[3] = page[4] = 0;
        second[1] = (uint8_t)(i * 5);
        second[2] = second[3] = second[4] = 0;
        expect("first of two, rewritten", run(page), (uint8_t)(i * 3));
        expect("second of two, rewritten", run(second), (uint8_t)(i * 5));
    }

    // A block across two pages, changed through its second page only.
    volatile uint8_t *across = page + 2 * PAGE - 3;
    emit(across, 0x11223344);
    expect("across pages", run(across), 0x11223344);
    across[3] = 0x77;
    expect("across pages, second page", run(across), 0x11773344);

    // Code at the start of a page, changed by a write that begins in the page before it. That page is plain data,
    // written before and after the code is translated, so its writes are the emulator's fastest.
    volatile uint8_t *start = page + 5 * PAGE;
    for (int i = 0; i < 64; i++) *(volatile uint32_t *)(start - 256 + i * 4 - 4) = (uint32_t)i;
    for (uint32_t i = 1; i < 500; i++) {
        emit(start, 0x01010100);
        expect("code after a data page", run(start), 0x01010100);
        *(volatile uint32_t *)(start - 64) = i;
        // The last two bytes of the data page, the mov's opcode and the low byte of its value.
        *(volatile uint32_t *)(start - 2) = 0x00B80000u | (i & 0xFF) << 24;
        expect("4-byte write over the page's end", run(start), 0x01010100 | (i & 0xFF));
        uint64_t eight = 0xB8ull << 24 | (uint64_t)(i * 7 & 0xFFFFFFFF) << 32;
        __asm__ volatile("movq %1, %%xmm0\n\tmovq %%xmm0, %0" : "=m"(*(volatile uint64_t *)(start - 3)) : "m"(eight)
                         : "xmm0");
        expect("8-byte write over the page's end", run(start), i * 7);
    }

    // Code copied over older code by the library's copy calls, as JavaScriptCore puts its compiled functions in place.
    uint8_t made[64];
    volatile size_t size = FN_SIZE;  // not a constant, or the compiler stores the bytes itself
    volatile uint8_t *copied = page + 3 * PAGE;
    for (uint32_t i = 1; i < 500; i++) {
        emit(made, i);
        memcpy((void *)copied, made, size);
        expect("code put there by memcpy", run(copied), i);
        emit(made, i * 3);
        memmove((void *)copied, made, size);
        expect("code put there by memmove", run(copied), i * 3);
        emit(made, i * 5);
        bcopy(made, (void *)copied, size);
        expect("code put there by bcopy", run(copied), i * 5);
    }

    if (failures) {
        printf("smc failed: %d\n", failures);
        return 1;
    }
    printf("smc passed\n");
    return 0;
}
