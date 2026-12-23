// addss, subss, mulss, divss and their sd forms over many operand pairs (normal
// numbers mostly, and zeros, denormals, infinities, NaNs, near-overflow and
// near-underflow values), with a register and a memory second operand, under
// each MXCSR setting a game might use. Every result and the MXCSR after it go
// into one hash. The emulator does these inline on the host's FPU when it can
// and through softfloat otherwise (B32_NO_INLINE_FOP=1 for softfloat always),
// and both ways must give the same hash.
#include <stdint.h>
#include <stdio.h>
#include <string.h>

static uint64_t rng = 0x9E3779B97F4A7C15ull;
static uint64_t next(void) {
    rng ^= rng << 13;
    rng ^= rng >> 7;
    rng ^= rng << 17;
    return rng;
}

static uint64_t hash = 0xCBF29CE484222325ull;
static void mix(uint64_t v) {
    for (int i = 0; i < 8; i++) {
        hash ^= (v >> (i * 8)) & 0xFF;
        hash *= 0x100000001B3ull;
    }
}

static uint32_t getcsr(void) {
    uint32_t m;
    __asm__ volatile("stmxcsr %0" : "=m"(m));
    return m;
}
static void setcsr(uint32_t m) { __asm__ volatile("ldmxcsr %0" : : "m"(m)); }

static uint32_t f32bits(void) {
    uint32_t sign = (uint32_t)(next() & 1) << 31, mant = (uint32_t)next() & 0x7FFFFF, e;
    switch (next() % 16) {
    case 0: return (uint32_t)next();                       // anything
    case 1: return sign | mant;                             // denormal or zero
    case 2: return sign;                                    // zero
    case 3: return sign | 0x7F800000 | (next() & 1 ? mant : 0);  // inf or NaN
    case 4: e = 240 + next() % 15; break;                   // near overflow
    case 5: e = 1 + next() % 30; break;                     // near underflow
    default: e = 100 + next() % 55; break;                  // ordinary
    }
    return sign | e << 23 | mant;
}
static uint64_t f64bits(void) {
    uint64_t sign = (next() & 1) << 63, mant = next() & 0xFFFFFFFFFFFFFull, e;
    switch (next() % 16) {
    case 0: return next();
    case 1: return sign | mant;
    case 2: return sign;
    case 3: return sign | 0x7FF0000000000000ull | (next() & 1 ? mant : 0);
    case 4: e = 2000 + next() % 47; break;
    case 5: e = 1 + next() % 60; break;
    default: e = 900 + next() % 250; break;
    }
    return sign | e << 52 | mant;
}

#define OPS(name, insn)                                                                     \
    static float name##_ss_r(float a, float b) {                                            \
        __asm__ volatile(insn "ss %1, %0" : "+x"(a) : "x"(b));                              \
        return a;                                                                           \
    }                                                                                       \
    static float name##_ss_m(float a, const float *b) {                                     \
        __asm__ volatile(insn "ss %1, %0" : "+x"(a) : "m"(*b));                             \
        return a;                                                                           \
    }                                                                                       \
    static double name##_sd_r(double a, double b) {                                         \
        __asm__ volatile(insn "sd %1, %0" : "+x"(a) : "x"(b));                              \
        return a;                                                                           \
    }                                                                                       \
    static double name##_sd_m(double a, const double *b) {                                  \
        __asm__ volatile(insn "sd %1, %0" : "+x"(a) : "m"(*b));                             \
        return a;                                                                           \
    }
OPS(add, "add")
OPS(sub, "sub")
OPS(mul, "mul")
OPS(div, "div")

typedef float (*ssr)(float, float);
typedef float (*ssm)(float, const float *);
typedef double (*sdr)(double, double);
typedef double (*sdm)(double, const double *);
static const ssr ss_r[4] = {add_ss_r, sub_ss_r, mul_ss_r, div_ss_r};
static const ssm ss_m[4] = {add_ss_m, sub_ss_m, mul_ss_m, div_ss_m};
static const sdr sd_r[4] = {add_sd_r, sub_sd_r, mul_sd_r, div_sd_r};
static const sdm sd_m[4] = {add_sd_m, sub_sd_m, mul_sd_m, div_sd_m};

static uint32_t asf(float f) { uint32_t u; memcpy(&u, &f, 4); return u; }
static uint64_t asd(double d) { uint64_t u; memcpy(&u, &d, 8); return u; }
static float fromf(uint32_t u) { float f; memcpy(&f, &u, 4); return f; }
static double fromd(uint64_t u) { double d; memcpy(&d, &u, 8); return d; }

// Minimum, maximum, compare and conversion from an integer. The bits go through memory only, as a float returned
// from a function passes through the x87, which can change a NaN.
#define TWO(name, type, insn, mov)                                                                      \
    static type name##_r(type a, type b) {                                                              \
        type r;                                                                                         \
        __asm__ volatile(mov " %1, %%xmm0\n\t" mov " %2, %%xmm1\n\t" insn " %%xmm1, %%xmm0\n\t" mov     \
                         " %%xmm0, %0" : "=m"(r) : "m"(a), "m"(b) : "xmm0", "xmm1");                    \
        return r;                                                                                       \
    }                                                                                                   \
    static type name##_m(type a, type b) {                                                              \
        type r;                                                                                         \
        __asm__ volatile(mov " %1, %%xmm0\n\t" insn " %2, %%xmm0\n\t" mov " %%xmm0, %0"                 \
                         : "=m"(r) : "m"(a), "m"(b) : "xmm0");                                          \
        return r;                                                                                       \
    }
TWO(minss, uint32_t, "minss", "movss")
TWO(maxss, uint32_t, "maxss", "movss")
TWO(minsd, uint64_t, "minsd", "movsd")
TWO(maxsd, uint64_t, "maxsd", "movsd")

// The flags after a compare, by lahf and by conditional moves that read them (carry, zero, parity).
#define FLAGS(name, type, insn, mov)                                                                    \
    static uint32_t name(type a, type b) {                                                              \
        uint32_t f, above = 0, equal = 0, odd = 0, one = 1;                                             \
        __asm__ volatile(mov " %4, %%xmm0\n\t" insn " %5, %%xmm0\n\t"                                   \
                         "cmova %6, %1\n\tcmove %6, %2\n\tcmovp %6, %3\n\tlahf\n\tmovzbl %%ah, %%eax"   \
                         : "=&a"(f), "+r"(above), "+r"(equal), "+r"(odd)                                \
                         : "m"(a), "m"(b), "r"(one) : "xmm0", "cc");                                    \
        return f | above << 8 | equal << 9 | odd << 10;                                                 \
    }
FLAGS(ucomiss, uint32_t, "ucomiss", "movss")
FLAGS(comiss, uint32_t, "comiss", "movss")
FLAGS(ucomisd, uint64_t, "ucomisd", "movsd")
FLAGS(comisd, uint64_t, "comisd", "movsd")

static uint32_t si2ss_r(int32_t v) {
    uint32_t r;
    __asm__ volatile("cvtsi2ss %1, %%xmm0\n\tmovss %%xmm0, %0" : "=m"(r) : "r"(v) : "xmm0");
    return r;
}
static uint32_t si2ss_m(int32_t v) {
    uint32_t r;
    __asm__ volatile("cvtsi2ssl %1, %%xmm0\n\tmovss %%xmm0, %0" : "=m"(r) : "m"(v) : "xmm0");
    return r;
}
static uint64_t si2sd_r(int32_t v) {
    uint64_t r;
    __asm__ volatile("cvtsi2sd %1, %%xmm0\n\tmovsd %%xmm0, %0" : "=m"(r) : "r"(v) : "xmm0");
    return r;
}

static void compares(int pairs) {
    for (int i = 0; i < pairs; i++) {
        uint32_t a = f32bits(), b = next() % 4 == 0 ? a ^ ((uint32_t)next() & 1) : f32bits();
        uint64_t c = f64bits(), d = next() % 4 == 0 ? c ^ (next() & 1) : f64bits();
        mix((uint64_t)minss_r(a, b) << 32 | minss_m(a, b));
        mix((uint64_t)maxss_r(a, b) << 32 | maxss_m(a, b));
        mix(minsd_r(c, d)); mix(minsd_m(c, d)); mix(maxsd_r(c, d)); mix(maxsd_m(c, d));
        mix((uint64_t)ucomiss(a, b) << 32 | comiss(a, b));
        mix((uint64_t)ucomisd(c, d) << 32 | comisd(c, d));
        int32_t v = (int32_t)next() >> (next() % 32);
        mix((uint64_t)si2ss_r(v) << 32 | si2ss_m(v)); mix(si2sd_r(v));
        if (i % 97 == 0) mix(getcsr());
    }
}

static int knownCompares(void) {
    const uint32_t one = 0x3F800000, two = 0x40000000, nan = 0x7FC00000, zero = 0, minus0 = 0x80000000;
    int bad = 0;
    // (first, second): the second operand comes back for a NaN and for two zeros.
    if (minss_r(one, two) != one || minss_r(two, one) != one || maxss_r(one, two) != two) bad++;
    if (minss_r(nan, one) != one || minss_r(one, nan) != nan || maxss_r(nan, one) != one || maxss_r(one, nan) != nan) bad++;
    if (minss_r(zero, minus0) != minus0 || minss_r(minus0, zero) != zero || maxss_r(zero, minus0) != minus0) bad++;
    // carry is 0x01, parity 0x04, zero 0x40; bit 1 is always set.
    if ((ucomiss(one, two) & 0x45) != 0x01 || (ucomiss(two, one) & 0x45) || (ucomiss(one, one) & 0x45) != 0x40) bad++;
    if ((ucomiss(nan, one) & 0x45) != 0x45 || (comiss(one, nan) & 0x45) != 0x45 || (ucomiss(zero, minus0) & 0x45) != 0x40) bad++;
    if (si2ss_r(-3) != 0xC0400000 || si2ss_r(0) != 0 || si2ss_r(16777217) != 0x4B800000 || si2sd_r(-1) != 0xBFF0000000000000ull) bad++;
    return bad;
}

int main(void) {
    // Default; flags cleared (so the first inexact result sets them); round down, up, toward
    // zero; flush to zero; denormals are zero; both.
    static const uint32_t settings[] = {0x1F80, 0x1F80, 0x3F80, 0x5F80, 0x7F80, 0x9F80, 0x1FC0, 0x9FC0};
    int pairs = 40000;
    for (unsigned s = 0; s < sizeof settings / sizeof settings[0]; s++) {
        setcsr(settings[s]);
        uint64_t before = hash;
        for (int i = 0; i < pairs; i++) {
            int op = (int)(next() % 4);
            uint32_t a = f32bits(), b = next() % 8 == 0 ? a ^ ((uint32_t)next() & 0xF) : f32bits();
            float fb = fromf(b);
            mix(asf(ss_r[op](fromf(a), fb)));
            mix(asf(ss_m[op](fromf(a), &fb)));
            uint64_t c = f64bits(), d = next() % 8 == 0 ? c ^ (next() & 0xF) : f64bits();
            double db = fromd(d);
            mix(asd(sd_r[op](fromd(c), db)));
            mix(asd(sd_m[op](fromd(c), &db)));
            if (i % 97 == 0) mix(getcsr());
        }
        compares(pairs / 2);
        mix(getcsr());
        printf("setting %04X: %016llX\n", settings[s], (unsigned long long)(hash ^ before));
    }
    setcsr(0x1F80);
    // A few known answers, rounded to nearest.
    int bad = 0;
    if (add_ss_r(1.5f, 2.25f) != 3.75f) bad++;
    if (div_ss_r(1.0f, 3.0f) != 1.0f / 3.0f) bad++;
    if (mul_sd_r(0.1, 3.0) != 0.30000000000000004) bad++;
    if (sub_sd_r(1e308, -1e308) != __builtin_inf()) bad++;
    bad += knownCompares();
    printf("sse hash %016llX%s\n", (unsigned long long)hash, bad ? " FAIL" : "");
    if (!bad) printf("sse passed\n");
    return bad;
}
