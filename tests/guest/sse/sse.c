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
    printf("sse hash %016llX%s\n", (unsigned long long)hash, bad ? " FAIL" : "");
    if (!bad) printf("sse passed\n");
    return bad;
}
