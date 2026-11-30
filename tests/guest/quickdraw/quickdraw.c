// QuickDraw's regions (core/appkit/quickdraw.mm, on Graphite's Region): the
// shapes two overlapping squares make, which aren't rectangles, and what the
// calls that move, shrink, copy and compare regions do to them. Bridge32 binds
// imports by name, so the declarations are this file's own.

#include <stdio.h>

typedef unsigned char Boolean;
typedef struct { short top, left, bottom, right; } Rect;
typedef struct { short v, h; } Point;
typedef struct { unsigned short rgnSize; Rect rgnBBox; } MacRegion;
typedef MacRegion **RgnHandle;

extern RgnHandle NewRgn(void);
extern void DisposeRgn(RgnHandle);
extern void SetRectRgn(RgnHandle, short left, short top, short right, short bottom);
extern void RectRgn(RgnHandle, const Rect *);
extern void SetEmptyRgn(RgnHandle);
extern void CopyRgn(RgnHandle src, RgnHandle dst);
extern void UnionRgn(RgnHandle, RgnHandle, RgnHandle);
extern void SectRgn(RgnHandle, RgnHandle, RgnHandle);
extern void DiffRgn(RgnHandle, RgnHandle, RgnHandle);
extern void XorRgn(RgnHandle, RgnHandle, RgnHandle);
extern void OffsetRgn(RgnHandle, short dh, short dv);
extern void InsetRgn(RgnHandle, short dh, short dv);
extern Boolean PtInRgn(Point, RgnHandle);
extern Boolean RectInRgn(const Rect *, RgnHandle);
extern Boolean EqualRgn(RgnHandle, RgnHandle);
extern Boolean EmptyRgn(RgnHandle);
extern Boolean IsRegionRectangular(RgnHandle);
extern Rect *GetRegionBounds(RgnHandle, Rect *);

static int failures;

static void check(int ok, const char *what) {
    printf("%s=%s\n", what, ok ? "ok" : "FAILED");
    if (!ok) failures++;
}

static int bounds(RgnHandle region, short top, short left, short bottom, short right) {
    Rect r;
    Rect *returned = GetRegionBounds(region, &r);
    return returned == &r && r.top == top && r.left == left && r.bottom == bottom && r.right == right;
}

static int in(RgnHandle region, short v, short h) {
    Point p = {v, h};
    return PtInRgn(p, region);
}

int main(void) {
    RgnHandle a = NewRgn(), b = NewRgn(), u = NewRgn(), s = NewRgn(), d = NewRgn(), x = NewRgn(), c = NewRgn();
    SetRectRgn(a, 0, 0, 10, 10);
    SetRectRgn(b, 5, 5, 15, 15);

    UnionRgn(a, b, u);
    check(bounds(u, 0, 0, 15, 15), "union-bounds");
    check(!IsRegionRectangular(u) && (*u)->rgnSize > 10, "union-shape");
    check(in(u, 2, 2) && in(u, 12, 12) && !in(u, 2, 12) && !in(u, 12, 2), "union-points");

    SectRgn(a, b, s);
    check(bounds(s, 5, 5, 10, 10) && IsRegionRectangular(s), "sect");

    DiffRgn(u, b, d);
    check(bounds(d, 0, 0, 10, 10) && !IsRegionRectangular(d) && in(d, 2, 2) && !in(d, 7, 7), "diff");

    XorRgn(a, b, x);
    check(in(x, 2, 2) && in(x, 12, 12) && !in(x, 7, 7), "xor");

    CopyRgn(u, c);
    check(EqualRgn(u, c) && !EqualRgn(u, a), "copy-equal");

    OffsetRgn(c, 100, 50);
    check(bounds(c, 50, 100, 65, 115) && in(c, 52, 102) && !in(c, 52, 112), "offset");

    Rect far = {20, 20, 30, 30}, corner = {8, 8, 12, 12};
    check(!RectInRgn(&far, a) && RectInRgn(&corner, a), "rect-in");

    InsetRgn(a, 2, 2);
    check(bounds(a, 2, 2, 8, 8), "inset");

    Rect r = {1, 2, 3, 4};
    RectRgn(b, &r);
    check(bounds(b, 1, 2, 3, 4) && IsRegionRectangular(b), "rect-rgn");

    SetEmptyRgn(c);
    check(EmptyRgn(c) && !EmptyRgn(u), "empty");

    DisposeRgn(a);
    DisposeRgn(b);
    DisposeRgn(u);
    DisposeRgn(s);
    DisposeRgn(d);
    DisposeRgn(x);
    DisposeRgn(c);
    printf(failures ? "quickdraw FAILED\n" : "quickdraw passed\n");
    return failures != 0;
}
