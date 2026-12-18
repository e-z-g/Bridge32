// Carbon calls a CFM or Mach-O Carbon game leans on (core/appkit/carbon_ui.mm, classicui.mm, carbon.mm):
//  - a Carbon control's reference: Create...Control makes a control with no classic record behind its handle, and
//    Super Nisqually's window handler calls through the reference of the control FindControlUnderMouse finds
//  - TimeString, the time of day as text, with the seconds when asked (Super Sleuth's date line)
//  - GetDateTime, seconds since 1904 by the local clock, as DateString and SecondsToDate read them
// Bridge32 binds imports by name, so the declarations are this file's own.

#include <stdio.h>
#include <string.h>
#include <time.h>

typedef unsigned char Boolean;
typedef struct { short top, left, bottom, right; } Rect;
typedef struct { short v, h; } Point;
typedef void *WindowRef;
typedef void *ControlRef;
typedef struct { short year, month, day, hour, minute, second, dayOfWeek; } DateTimeRec;

extern int CreateNewWindow(unsigned int windowClass, unsigned int attributes, const Rect *bounds, WindowRef *out);
extern int CreateUserPaneControl(WindowRef, const Rect *, unsigned int features, ControlRef *out);
extern void SetControlReference(ControlRef, long);
extern long GetControlReference(ControlRef);
extern ControlRef FindControlUnderMouse(Point, WindowRef, short *part);
extern void DisposeWindow(WindowRef);
extern void TimeString(unsigned long seconds, Boolean wantSeconds, unsigned char *out, void *intl);
extern void GetDateTime(unsigned long *seconds);
extern void DateToSeconds(const DateTimeRec *, unsigned long *seconds);

static int failures;

static void check(int ok, const char *what) {
    printf("%s=%s\n", what, ok ? "ok" : "FAILED");
    if (!ok) failures++;
}

// A Pascal string as C text.
static const char *text(const unsigned char *p) {
    static char out[256];
    memcpy(out, p + 1, p[0]);
    out[p[0]] = 0;
    return out;
}

int main(void) {
    Rect bounds = {100, 100, 340, 420}, pane = {0, 0, 240, 320};
    WindowRef window = 0;
    ControlRef control = 0;
    check(CreateNewWindow(6, 0, &bounds, &window) == 0 && window, "window");
    check(CreateUserPaneControl(window, &pane, 0, &control) == 0 && control, "user-pane");
    SetControlReference(control, 0x12345678);
    check(GetControlReference(control) == 0x12345678, "control-reference");
    short part = -1;
    Point inside = {50, 60};
    check(FindControlUnderMouse(inside, window, &part) == control, "control-under-mouse");
    DisposeWindow(window);

    DateTimeRec when = {2000, 1, 1, 13, 45, 30, 0};
    unsigned long seconds = 0;
    DateToSeconds(&when, &seconds);
    unsigned char out[256] = {0};
    TimeString(seconds, 1, out, 0);
    printf("time with seconds: %s\n", text(out));
    check(out[0] > 0 && strstr(text(out), "45:30") != 0, "time-string-seconds");
    TimeString(seconds, 0, out, 0);
    printf("time: %s\n", text(out));
    check(out[0] > 0 && strstr(text(out), "45") != 0 && strstr(text(out), ":30") == 0, "time-string");

    time_t now = time(0);
    struct tm local;
    localtime_r(&now, &local);
    unsigned long clock = 0;
    GetDateTime(&clock);
    // Seconds since 1904 pass 2^31 in 1972, so the sum is unsigned and the difference taken in that type.
    unsigned long expected = (unsigned long)now + (unsigned long)local.tm_gmtoff + 2082844800UL;
    long difference = (long)(clock - expected);
    check(difference >= -2 && difference <= 2, "local-clock");

    printf(failures ? "carbon FAILED\n" : "carbon passed\n");
    return failures != 0;
}
