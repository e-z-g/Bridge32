// The vDSP transforms, for sound libraries that decode with them: BASS 2.4 makes an FFTSetup when it opens an MP3 stream
// (Royal Envoy's music) and transforms in place with fft_zip. Declared in the 10.4u SDK's vDSP.h, each under its old name
// and its vDSP_ one. A guest DSPSplitComplex is { float *realp, float *imagp }, and lengths and strides are 32 bits.
// The guest's values are read into the host's arrays and written back, so either byte order works.
#include "core/Log.h"
#include "core/thunks/CTable.h"
#include "core/thunks/Thunks.h"

#include <Accelerate/Accelerate.h>

#include <cmath>
#include <vector>

using namespace b32;

namespace {
struct Split {
    GuestAddr real, imag;
    int32_t stride;
    std::vector<float> r, i;
    Split(Call &c, GuestAddr record, int32_t step, size_t n)
        : real(c.mem.read<uint32_t>(record)), imag(c.mem.read<uint32_t>(record + 4)), stride(step), r(n), i(n) {}
    GuestAddr at(GuestAddr base, size_t k) const { return base + uint32_t(int32_t(k) * stride * 4); }
    void load(Call &c) {
        for (size_t k = 0; k < r.size(); k++) r[k] = c.mem.read<float>(at(real, k)), i[k] = c.mem.read<float>(at(imag, k));
    }
    void store(Call &c) {
        for (size_t k = 0; k < r.size(); k++) c.mem.write<float>(at(real, k), r[k]), c.mem.write<float>(at(imag, k), i[k]);
    }
    DSPSplitComplex host() { return {r.data(), i.data()}; }
};
FFTSetup setupOf(uint32_t handle) { return static_cast<FFTSetup>(hostPointer(handle)); }

// FFTSetup create_fftsetup(vDSP_Length log2n, FFTRadix)
void create(Call &c) {
    vDSP_Length log2n = c.args.u32();
    FFTSetup setup = vDSP_create_fftsetup(log2n, FFTRadix(c.args.i32()));
    c.ret(setup ? hostHandle(setup) : 0);
}
// void destroy_fftsetup(FFTSetup)
void destroy(Call &c) {
    FFTSetup setup = setupOf(c.args.u32());
    if (!setup) return;
    forgetHostHandle(setup);
    vDSP_destroy_fftsetup(setup);
}
// void fft_zip(FFTSetup, DSPSplitComplex *, vDSP_Stride, vDSP_Length log2n, FFTDirection): in place. fft_zrip has the
// same arguments, for a real signal of 2^log2n values packed into half as many complex ones.
void inPlace(Call &c, bool real) {
    FFTSetup setup = setupOf(c.args.u32());
    GuestAddr record = c.args.ptr();
    int32_t stride = c.args.i32();
    vDSP_Length log2n = c.args.u32();
    FFTDirection direction = FFTDirection(c.args.i32());
    if (!setup || log2n > 24) return;
    Split z(c, record, stride, (size_t(1) << log2n) / (real ? 2 : 1));
    z.load(c);
    DSPSplitComplex host = z.host();
    if (real) vDSP_fft_zrip(setup, &host, 1, log2n, direction);
    else vDSP_fft_zip(setup, &host, 1, log2n, direction);
    z.store(c);
}
// void fft_zop(FFTSetup, DSPSplitComplex *signal, vDSP_Stride, DSPSplitComplex *result, vDSP_Stride, vDSP_Length log2n,
// FFTDirection), and fft_zrop.
void outOfPlace(Call &c, bool real) {
    FFTSetup setup = setupOf(c.args.u32());
    GuestAddr signal = c.args.ptr();
    int32_t signalStride = c.args.i32();
    GuestAddr result = c.args.ptr();
    int32_t resultStride = c.args.i32();
    vDSP_Length log2n = c.args.u32();
    FFTDirection direction = FFTDirection(c.args.i32());
    if (!setup || log2n > 24) return;
    size_t n = (size_t(1) << log2n) / (real ? 2 : 1);
    Split from(c, signal, signalStride, n), to(c, result, resultStride, n);
    from.load(c);
    DSPSplitComplex in = from.host(), out = to.host();
    if (real) vDSP_fft_zrop(setup, &in, 1, &out, 1, log2n, direction);
    else vDSP_fft_zop(setup, &in, 1, &out, 1, log2n, direction);
    to.store(c);
}
// void ctoz(const DSPComplex C[], vDSP_Stride strideC, DSPSplitComplex *Z, vDSP_Stride strideZ, vDSP_Length size): pairs
// split in two. The stride of the pairs is counted in floats.
void pairsToSplit(Call &c) {
    GuestAddr pairs = c.args.ptr();
    int32_t step = c.args.i32();
    GuestAddr record = c.args.ptr();
    int32_t stride = c.args.i32();
    Split z(c, record, stride, c.args.u32());
    for (size_t k = 0; k < z.r.size(); k++) {
        GuestAddr at = pairs + uint32_t(int32_t(k) * step * 4);
        z.r[k] = c.mem.read<float>(at), z.i[k] = c.mem.read<float>(at + 4);
    }
    z.store(c);
}
// void ztoc(const DSPSplitComplex *Z, vDSP_Stride strideZ, DSPComplex C[], vDSP_Stride strideC, vDSP_Length size)
void splitToPairs(Call &c) {
    GuestAddr record = c.args.ptr();
    int32_t stride = c.args.i32();
    GuestAddr pairs = c.args.ptr();
    int32_t step = c.args.i32();
    Split z(c, record, stride, c.args.u32());
    z.load(c);
    for (size_t k = 0; k < z.r.size(); k++) {
        GuestAddr at = pairs + uint32_t(int32_t(k) * step * 4);
        c.mem.write<float>(at, z.r[k]), c.mem.write<float>(at + 4, z.i[k]);
    }
}
}  // namespace

B32_THUNK(_create_fftsetup) { create(c); }
B32_THUNK(_vDSP_create_fftsetup) { create(c); }
B32_THUNK(_destroy_fftsetup) { destroy(c); }
B32_THUNK(_vDSP_destroy_fftsetup) { destroy(c); }
B32_THUNK(_fft_zip) { inPlace(c, false); }
B32_THUNK(_vDSP_fft_zip) { inPlace(c, false); }
B32_THUNK(_fft_zrip) { inPlace(c, true); }
B32_THUNK(_vDSP_fft_zrip) { inPlace(c, true); }
B32_THUNK(_fft_zop) { outOfPlace(c, false); }
B32_THUNK(_vDSP_fft_zop) { outOfPlace(c, false); }
B32_THUNK(_fft_zrop) { outOfPlace(c, true); }
B32_THUNK(_vDSP_fft_zrop) { outOfPlace(c, true); }
B32_THUNK(_ctoz) { pairsToSplit(c); }
B32_THUNK(_vDSP_ctoz) { pairsToSplit(c); }
B32_THUNK(_ztoc) { splitToPairs(c); }
B32_THUNK(_vDSP_ztoc) { splitToPairs(c); }

// void vsmul(const float *a, int strideA, const float *scalar, float *out, int strideOut, size_t n), void vadd and vmul(const float *a,
// int strideA, const float *b, int strideB, float *out, int strideOut, size_t n), void dotpr(const float *a, int strideA,
// const float *b, int strideB, float *sum, size_t n), under their old names and their vDSP_ ones (vDSP.h).
namespace {
float element(Call &c, GuestAddr base, int32_t stride, uint32_t k) { return c.mem.read<float>(base + uint32_t(int32_t(k) * stride * 4)); }
void scale(Call &c) {
    const GuestAddr a = c.args.ptr();
    const int32_t strideA = c.args.i32();
    const float by = c.mem.read<float>(c.args.ptr());
    const GuestAddr out = c.args.ptr();
    const int32_t strideOut = c.args.i32();
    const uint32_t n = c.args.u32();
    for (uint32_t k = 0; k < n; k++) c.mem.write<float>(out + uint32_t(int32_t(k) * strideOut * 4), element(c, a, strideA, k) * by);
}
void combine(Call &c, bool multiply) {
    const GuestAddr a = c.args.ptr();
    const int32_t strideA = c.args.i32();
    const GuestAddr b = c.args.ptr();
    const int32_t strideB = c.args.i32();
    const GuestAddr out = c.args.ptr();
    const int32_t strideOut = c.args.i32();
    const uint32_t n = c.args.u32();
    for (uint32_t k = 0; k < n; k++) {
        const float x = element(c, a, strideA, k), y = element(c, b, strideB, k);
        c.mem.write<float>(out + uint32_t(int32_t(k) * strideOut * 4), multiply ? x * y : x + y);
    }
}
void dotProduct(Call &c) {
    const GuestAddr a = c.args.ptr();
    const int32_t strideA = c.args.i32();
    const GuestAddr b = c.args.ptr();
    const int32_t strideB = c.args.i32();
    const GuestAddr out = c.args.ptr();
    const uint32_t n = c.args.u32();
    float sum = 0;
    for (uint32_t k = 0; k < n; k++) sum += element(c, a, strideA, k) * element(c, b, strideB, k);
    c.mem.write<float>(out, sum);
}
}  // namespace
B32_THUNK(_vsmul) { scale(c); }
B32_THUNK(_vDSP_vsmul) { scale(c); }
B32_THUNK(_vadd) { combine(c, false); }
B32_THUNK(_vDSP_vadd) { combine(c, false); }
B32_THUNK(_vmul) { combine(c, true); }
B32_THUNK(_vDSP_vmul) { combine(c, true); }
B32_THUNK(_dotpr) { dotProduct(c); }
B32_THUNK(_vDSP_dotpr) { dotProduct(c); }

// Plain calls over float vectors, each vector with its stride: vDSP_vabs(A, C, n), vDSP_vmax(A, B, C, n), vDSP_maxmgv(A, *C, n),
// vDSP_vsadd(A, *B, C, n), vDSP_vsma(A, *B, C, D, n) and vDSP_vclip(A, *low, *high, D, n). Soundboard draws its waveforms with them.
namespace {
struct Vector {
    GuestAddr base;
    int32_t stride;
    Vector(Call &c) : base(c.args.ptr()), stride(c.args.i32()) {}
    GuestAddr at(uint32_t k) const { return base + uint32_t(int32_t(k) * stride * 4); }
};
float scalar(Call &c) { return c.mem.read<float>(c.args.ptr()); }
}  // namespace
B32_THUNK(_vDSP_vabs) {
    const Vector a(c), out(c);
    const uint32_t n = c.args.u32();
    for (uint32_t k = 0; k < n; k++) c.mem.write<float>(out.at(k), std::fabs(c.mem.read<float>(a.at(k))));
}
B32_THUNK(_vDSP_vmax) {
    const Vector a(c), b(c), out(c);
    const uint32_t n = c.args.u32();
    for (uint32_t k = 0; k < n; k++) c.mem.write<float>(out.at(k), std::fmax(c.mem.read<float>(a.at(k)), c.mem.read<float>(b.at(k))));
}
B32_THUNK(_vDSP_maxmgv) {
    const Vector a(c);
    const GuestAddr out = c.args.ptr();
    const uint32_t n = c.args.u32();
    float most = 0;
    for (uint32_t k = 0; k < n; k++) most = std::fmax(most, std::fabs(c.mem.read<float>(a.at(k))));
    c.mem.write<float>(out, most);
}
// vDSP_maxv and vDSP_minv(A, stride, *C, n): the largest and the smallest value, minus and plus infinity for no values.
B32_THUNK(_vDSP_maxv) {
    const Vector a(c);
    const GuestAddr out = c.args.ptr();
    const uint32_t n = c.args.u32();
    float most = -INFINITY;
    for (uint32_t k = 0; k < n; k++) most = std::fmax(most, c.mem.read<float>(a.at(k)));
    c.mem.write<float>(out, most);
}
B32_THUNK(_vDSP_minv) {
    const Vector a(c);
    const GuestAddr out = c.args.ptr();
    const uint32_t n = c.args.u32();
    float least = INFINITY;
    for (uint32_t k = 0; k < n; k++) least = std::fmin(least, c.mem.read<float>(a.at(k)));
    c.mem.write<float>(out, least);
}
B32_THUNK(_vDSP_vsadd) {
    const Vector a(c);
    const float add = scalar(c);
    const Vector out(c);
    const uint32_t n = c.args.u32();
    for (uint32_t k = 0; k < n; k++) c.mem.write<float>(out.at(k), c.mem.read<float>(a.at(k)) + add);
}
B32_THUNK(_vDSP_vsma) {
    const Vector a(c);
    const float by = scalar(c);
    const Vector add(c), out(c);
    const uint32_t n = c.args.u32();
    for (uint32_t k = 0; k < n; k++) c.mem.write<float>(out.at(k), c.mem.read<float>(a.at(k)) * by + c.mem.read<float>(add.at(k)));
}
B32_THUNK(_vDSP_vclip) {
    const Vector a(c);
    const float low = scalar(c), high = scalar(c);
    const Vector out(c);
    const uint32_t n = c.args.u32();
    for (uint32_t k = 0; k < n; k++) c.mem.write<float>(out.at(k), std::fmin(std::fmax(c.mem.read<float>(a.at(k)), low), high));
}

// vecLib's functions of four numbers at once (vfp.h, 10.4u SDK): vFloat vsinf(vFloat) and the like, each argument and the result in a
// vector register. quadrium2 draws its fractals with them.
namespace {
void four(Call &c, int count, float (*compute)(float, float)) {
    float a[4] = {}, b[4] = {};
    if (!c.cpu.vectorArg(0, reinterpret_cast<uint8_t *>(a)) || (count > 1 && !c.cpu.vectorArg(1, reinterpret_cast<uint8_t *>(b))))
        fatal("%s: this processor's vector registers are not read", c.name);
    for (int i = 0; i < 4; i++) a[i] = compute(a[i], b[i]);
    c.cpu.setVectorResult(reinterpret_cast<const uint8_t *>(a));
}
}  // namespace
#define B32_VFP1(name, function) \
    B32_THUNK(_##name) { four(c, 1, [](float x, float) { return function(x); }); }
#define B32_VFP2(name, function) \
    B32_THUNK(_##name) { four(c, 2, [](float x, float y) { return function(x, y); }); }
B32_VFP1(vsinf, sinf)
B32_VFP1(vcosf, cosf)
B32_VFP1(vtanf, tanf)
B32_VFP1(vasinf, asinf)
B32_VFP1(vacosf, acosf)
B32_VFP1(vatanf, atanf)
B32_VFP1(vsinhf, sinhf)
B32_VFP1(vcoshf, coshf)
B32_VFP1(vtanhf, tanhf)
B32_VFP1(vasinhf, asinhf)
B32_VFP1(vacoshf, acoshf)
B32_VFP1(vatanhf, atanhf)
B32_VFP1(vexpf, expf)
B32_VFP1(vexpm1f, expm1f)
B32_VFP1(vlogf, logf)
B32_VFP1(vlog1pf, log1pf)
B32_VFP1(vlog10f, log10f)
B32_VFP1(vsqrtf, sqrtf)
B32_VFP1(vrsqrtf, 1.0f / sqrtf)
B32_VFP1(vfabsf, fabsf)
B32_VFP1(vfabf, fabsf)
B32_VFP1(vfloorf, floorf)
B32_VFP1(vceilf, ceilf)
B32_VFP1(vtruncf, truncf)
B32_VFP1(vnintf, nearbyintf)
B32_VFP1(vlogbf, logbf)
B32_VFP2(vatan2f, atan2f)
B32_VFP2(vpowf, powf)
B32_VFP2(vfmodf, fmodf)
B32_VFP2(vremainderf, remainderf)
B32_VFP2(vcopysignf, copysignf)
B32_VFP2(vnextafterf, nextafterf)
B32_THUNK(_vdivf) { four(c, 2, [](float x, float y) { return x / y; }); }
// vUInt32 vclassifyf(vFloat): FP_NAN 1, FP_INFINITE 2, FP_ZERO 3, FP_NORMAL 4 and FP_SUBNORMAL 5, as <math.h> has them.
B32_THUNK(_vclassifyf) {
    float a[4] = {};
    if (!c.cpu.vectorArg(0, reinterpret_cast<uint8_t *>(a))) fatal("vclassifyf: this processor's vector registers are not read");
    uint32_t kinds[4];
    for (int i = 0; i < 4; i++) kinds[i] = uint32_t(std::fpclassify(a[i]));
    c.cpu.setVectorResult(reinterpret_cast<const uint8_t *>(kinds));
}
