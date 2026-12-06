// The calls generated from the SDK headers (core/thunks/forwarded_calls.mm), one or more of each kind of argument
// and result the table forwarder converts: doubles, floats, 64-bit results, 16- and 8-bit values, zero-extended
// unsigned longs, objects, guest memory, and a host reference given through a pointer and then passed back. Bridge32
// binds imports by name, so the declarations are this file's own, as the 10.4u SDK has them for i386.
#include <stdio.h>

typedef const void *CFTypeRef;
typedef const struct __CFString *CFStringRef;
typedef const struct __CFURL *CFURLRef;
typedef const struct __CFData *CFDataRef;
typedef const struct __CFAllocator *CFAllocatorRef;
typedef const struct __CFTimeZone *CFTimeZoneRef;
typedef struct OpaqueMusicPlayer *MusicPlayer;
typedef struct { unsigned long creator, id; } VoiceSpec;

extern double scalb(double, double);
extern long long llrint(double);
extern long long llrintf(float);
extern float nextafterf(float, float);
extern CFStringRef CFStringCreateWithPascalString(CFAllocatorRef, const unsigned char *, unsigned long);
extern long CFStringGetLength(CFStringRef);
extern long CFAbsoluteTimeGetDayOfWeek(double, CFTimeZoneRef);
extern short MakeVoiceSpec(unsigned long creator, unsigned long id, VoiceSpec *);
extern long NewMusicPlayer(MusicPlayer *);
extern long DisposeMusicPlayer(MusicPlayer);
extern CFURLRef CFURLCreateWithString(CFAllocatorRef, CFStringRef, CFURLRef);
extern CFStringRef CFStringCreateWithCString(CFAllocatorRef, const char *, unsigned long);
extern CFDataRef CFURLCreateData(CFAllocatorRef, CFURLRef, unsigned long, unsigned char);
extern long CFDataGetLength(CFDataRef);
extern unsigned char CFURLHasDirectoryPath(CFURLRef);
extern void CFRelease(CFTypeRef);

static int failures;
static void check(int ok, const char *what) {
    if (!ok) {
        printf("FAILED: %s\n", what);
        failures++;
    }
}

int main(void) {
    check(scalb(3.0, 4.0) == 48.0, "scalb");
    check(llrint(3000000000.0) == 3000000000LL, "llrint");
    check(llrintf(-5000000000.0f) == -5000000000LL, "llrintf");
    check(nextafterf(1.0f, 2.0f) > 1.0f && nextafterf(1.0f, 2.0f) < 1.0001f, "nextafterf");

    CFStringRef s = CFStringCreateWithPascalString(0, (const unsigned char *)"\005hello", 0 /* MacRoman */);
    check(s && CFStringGetLength(s) == 5, "CFStringCreateWithPascalString");
    if (s) CFRelease(s);

    // Noon on Wednesday 3 January 2001, absolute time, in any time zone within twelve hours of GMT.
    check(CFAbsoluteTimeGetDayOfWeek(2 * 86400.0 + 43200.0, 0) == 3, "CFAbsoluteTimeGetDayOfWeek");

    VoiceSpec spec = {0, 0};
    check(MakeVoiceSpec(0x61626364, 0x12345678, &spec) == 0 && spec.creator == 0x61626364 && spec.id == 0x12345678,
          "MakeVoiceSpec");

    MusicPlayer player = 0;
    check(NewMusicPlayer(&player) == 0 && player != 0, "NewMusicPlayer");
    if (player) check(DisposeMusicPlayer(player) == 0, "DisposeMusicPlayer");

    CFStringRef text = CFStringCreateWithCString(0, "http://example.com/a/", 0x08000100 /* UTF-8 */);
    CFURLRef url = CFURLCreateWithString(0, text, 0);
    CFDataRef data = url ? CFURLCreateData(0, url, 0x08000100, 1) : 0;
    check(data && CFDataGetLength(data) == 21, "CFURLCreateData");
    check(url && CFURLHasDirectoryPath(url), "CFURLHasDirectoryPath");
    if (data) CFRelease(data);
    if (url) CFRelease(url);
    if (text) CFRelease(text);

    printf(failures ? "forwarded FAILED\n" : "forwarded passed\n");
    return failures != 0;
}
