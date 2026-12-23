// Phase 0 measurements (docs/i386-mac-plan.md): the cost of a thunk round
// trip and the speed of translated code, printed as time per operation so
// the same source built natively gives the baseline.
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/time.h>

static double now(void) {
    struct timeval tv;
    gettimeofday(&tv, NULL);
    return tv.tv_sec + tv.tv_usec / 1e6;
}

static int fib(int n) { return n < 2 ? n : fib(n - 1) + fib(n - 2); }

static volatile int sink;

static long comparisons;
static int compareInts(const void *a, const void *b) {
    comparisons++;
    return *(const int *)a - *(const int *)b;
}

// A tree of boxes walked recursively with a test at each node, as a game chooses what is in view (Slender's
// menu): calls and returns, and single-precision minimum, maximum and compare.
typedef struct Node { float lo[3], hi[3]; int left, right; } Node;
static Node nodes[1 << 15];
static int visible;

__attribute__((noinline)) static int hits(const Node *n, const float *o, const float *d) {
    float enter = 0.0f, leave = 1000.0f;
    for (int i = 0; i < 3; i++) {
        float a = (n->lo[i] - o[i]) * d[i], b = (n->hi[i] - o[i]) * d[i];
        float near = a < b ? a : b, far = a > b ? a : b;
        enter = enter > near ? enter : near;
        leave = leave < far ? leave : far;
    }
    return enter <= leave;
}

__attribute__((noinline)) static void walk(int at, const float *o, const float *d) {
    const Node *n = &nodes[at];
    if (!hits(n, o, d)) return;
    if (!n->left) { visible++; return; }
    walk(n->left, o, d);
    walk(n->right, o, d);
}

static void buildTree(int count) {
    for (int i = count - 1; i >= 0; i--) {
        Node *n = &nodes[i];
        int l = 2 * i + 1, r = 2 * i + 2;
        n->left = r < count ? l : 0;
        n->right = r < count ? r : 0;
        for (int k = 0; k < 3; k++) {
            if (n->left) {
                n->lo[k] = nodes[l].lo[k] < nodes[r].lo[k] ? nodes[l].lo[k] : nodes[r].lo[k];
                n->hi[k] = nodes[l].hi[k] > nodes[r].hi[k] ? nodes[l].hi[k] : nodes[r].hi[k];
            } else {
                n->lo[k] = (float)((i * (k * 37 + 11)) % 997) * 0.1f;
                n->hi[k] = n->lo[k] + 20.0f;
            }
        }
    }
}

// Inputs come from argv so the native build can't fold the work away.
int main(int argc, char **argv) {
    enum { kCalls = 2000000, kSieve = 20000000, kMandel = 400 };
    double t;
    char text[64];
    snprintf(text, sizeof text, "thunk round trip %d", argc);
    int depth = 30 + argc;

    // Thunk round trips: strlen is a host function with a trivial body.
    t = now();
    for (int i = 0; i < kCalls; i++) sink += (int)strlen(text);
    t = now() - t;
    printf("thunk: %.3f us per call (%d calls)\n", t / kCalls * 1e6, kCalls);

    // Integer code: calls, branches, arithmetic.
    t = now();
    int f = fib(depth);
    t = now() - t;
    printf("fib(%d)=%d: %.3f s\n", depth, f, t);

    // Memory: a byte sieve.
    char *sieve = malloc(kSieve);
    memset(sieve, 1, kSieve);
    t = now();
    int primes = 0;
    for (int i = 2; i < kSieve; i++) {
        if (!sieve[i]) continue;
        primes++;
        for (int j = i * 2; j < kSieve; j += i) sieve[j] = 0;
    }
    t = now() - t;
    printf("sieve(%d)=%d primes: %.3f s\n", kSieve, primes, t);
    free(sieve);

    // Floating point: a Mandelbrot set in doubles.
    t = now();
    int inside = 0;
    for (int py = 0; py < kMandel; py++)
        for (int px = 0; px < kMandel; px++) {
            double cr = -2.0 + 3.0 * px / kMandel, ci = -1.5 + 3.0 * py / kMandel, zr = 0, zi = 0;
            int k = 0;
            for (; k < 200 && zr * zr + zi * zi < 4.0; k++) {
                double nr = zr * zr - zi * zi + cr;
                zi = 2 * zr * zi + ci;
                zr = nr;
            }
            inside += k == 200;
        }
    t = now() - t;
    printf("mandelbrot(%dx%d)=%d inside: %.3f s\n", kMandel, kMandel, inside, t);

    // The walk of a tree of boxes, 32767 nodes.
    buildTree((1 << 15) - 1);
    t = now();
    for (int i = 0; i < 200; i++) {
        float o[3] = {(float)(i % 7), (float)(argc * 3), 1.0f}, d[3] = {0.013f, 0.011f + i * 0.0001f, 0.017f};
        walk(0, o, d);
    }
    t = now() - t;
    printf("box tree walk x200=%d: %.3f s\n", visible, t);

    // Atomics: a locked add in a single thread.
    t = now();
    int counter = 0;
    for (int i = 0; i < 10000000; i++) __sync_fetch_and_add(&counter, 1);
    t = now() - t;
    printf("lock xadd x10M=%d: %.3f s\n", counter, t);

    // Callbacks: qsort of 37 numbers, as Torque's radius search sorts (NERO's battle), each comparison a call
    // from the host back into guest code.
    enum { kSorts = 20000, kItems = 37 };
    int items[kItems];
    t = now();
    for (int s = 0; s < kSorts; s++) {
        for (int i = 0; i < kItems; i++) items[i] = (i * 7919 + s + argc) % 101;
        qsort(items, kItems, sizeof items[0], compareInts);
    }
    t = now() - t;
    printf("qsort %d x %d: %.3f us per comparison (%ld comparisons)\n", kSorts, kItems, t / comparisons * 1e6,
           comparisons);
    return 0;
}
