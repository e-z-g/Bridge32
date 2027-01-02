// QuickTime's graphics exporters (core/appkit/graphicsexport.mm): an offscreen world and a picture written as PNG into a Handle, read back with a
// graphics importer and drawn. Then a speech channel (core/appkit/speech.mm), with its callback. The test runs with B32_MUTE=1, so the speech
// goes into a file. Bridge32 binds imports by name, so the declarations are this file's.

#include <stdio.h>
#include <string.h>
#include <unistd.h>

typedef char **Handle;
typedef unsigned long Type;
typedef struct { short top, left, bottom, right; } Rect;
typedef struct { unsigned short red, green, blue; } Color;

extern short NewGWorld(void **, short depth, const Rect *, void *, void *, unsigned long), OpenADefaultComponent(Type, Type, void **);
extern void GetGWorld(void **, void **), SetGWorld(void *, void *), DisposeGWorld(void *), RGBForeColor(const Color *), PaintRect(const Rect *), EraseRect(const Rect *);
extern void GetCPixel(short, short, Color *), ClosePicture(void), DrawPicture(void *, const Rect *);
extern void *OpenPicture(const Rect *);
extern int CloseComponent(void *);
extern void *FindNextComponent(void *, void *);
extern short OpenAComponent(void *, void **), PtrToHand(const void *, Handle *, long);
extern Handle NewHandle(long);
extern long GetHandleSize(Handle);
extern long GraphicsExportSetInputGWorld(void *, void *), GraphicsExportSetInputPicture(void *, void *), GraphicsExportSetOutputHandle(void *, Handle);
extern long GraphicsExportDoExport(void *, unsigned long *), GraphicsExportSetResolution(void *, long, long), GraphicsExportGetResolution(void *, long *, long *);
extern long GraphicsExportGetDefaultFileNameExtension(void *, Type *);
extern short GetGraphicsImporterForDataRef(Handle, Type, void **);
extern long GraphicsImportSetGWorld(void *, void *, void *), GraphicsImportDraw(void *);
extern short NewSpeechChannel(void *, void **), DisposeSpeechChannel(void *), SetSpeechInfo(void *, Type, const void *), GetSpeechInfo(void *, Type, void *);
extern short SpeakText(void *, const void *, unsigned long), SetSpeechRate(void *, long), GetSpeechRate(void *, long *);

static int failures;
static void check(int ok, const char *what) {
    printf("%s=%s\n", what, ok ? "ok" : "FAILED");
    if (!ok) failures++;
}
static const Rect bounds = {0, 0, 16, 32}, half = {0, 0, 16, 16};

// Red on the left half, white on the right.
static void paint(void) {
    const Color red = {0xffff, 0, 0}, black = {0, 0, 0};
    EraseRect(&bounds);
    RGBForeColor(&red);
    PaintRect(&half);
    RGBForeColor(&black);
}
static int isPainted(void *world) {
    Color left = {1, 1, 1}, right = {1, 1, 1};
    SetGWorld(world, 0);
    GetCPixel(4, 8, &left), GetCPixel(24, 8, &right);
    return left.red > 0xe000 && left.green < 0x3000 && left.blue < 0x3000 && right.red > 0xf000 && right.green > 0xf000;
}
static int readsBack(Handle file) {
    void *importer = 0, *world = 0;
    Handle ref = 0;
    int ok;
    if (PtrToHand(&file, &ref, 4) || GetGraphicsImporterForDataRef(ref, 'hndl', &importer) || NewGWorld(&world, 32, &bounds, 0, 0, 0)) return 0;
    SetGWorld(world, 0);
    EraseRect(&bounds);
    GraphicsImportSetGWorld(importer, world, 0);
    ok = GraphicsImportDraw(importer) == 0 && isPainted(world);
    CloseComponent(importer);
    DisposeGWorld(world);
    return ok;
}

static volatile long spoken, spokenWith;
static void done(void *channel, long ref) { spokenWith = ref, spoken = (long)channel; }

int main(void) {
    void *port = 0, *device = 0, *world = 0, *exporter = 0, *picture, *component, *channel = 0;
    Handle file = NewHandle(0);
    unsigned long size = 0;
    long across = 0, down = 0, rate = 0;
    Type extension = 0;
    short depth;
    struct { Type type, subtype, maker; unsigned long flags, mask; } wanted = {'grex', 'PNGf', 0, 0, 0};
    struct { unsigned char busy, paused; short left[2], code; } status = {9, 9, {0, 0}, 0};
    int i;

    GetGWorld(&port, &device);
    check(OpenADefaultComponent('grex', 'PNGf', &exporter) == 0 && exporter, "exporter");
    check(GraphicsExportDoExport(exporter, &size) != 0, "no input");
    check(GraphicsExportSetResolution(exporter, 300L << 16, 300L << 16) == 0 && GraphicsExportGetResolution(exporter, &across, &down) == 0 &&
          across == 300L << 16 && down == across, "resolution");
    check(GraphicsExportGetDefaultFileNameExtension(exporter, &extension) == 0 && extension == 'png ', "extension");
    for (depth = 8; depth <= 32; depth *= 2) {
        if (NewGWorld(&world, depth, &bounds, 0, 0, 0)) { check(0, "world"); continue; }
        SetGWorld(world, 0);
        paint();
        SetGWorld(port, device);
        size = 0;
        check(GraphicsExportSetInputGWorld(exporter, world) == 0 && GraphicsExportSetOutputHandle(exporter, file) == 0 &&
              GraphicsExportDoExport(exporter, &size) == 0 && size && (long)size == GetHandleSize(file) && memcmp(*file, "\x89PNG", 4) == 0, "world written");
        check(readsBack(file), "world read back");
        if (depth < 32) DisposeGWorld(world);
    }
    SetGWorld(world, 0);
    picture = OpenPicture(&bounds);
    paint();
    ClosePicture();
    check(GraphicsExportSetInputPicture(exporter, picture) == 0 && GraphicsExportDoExport(exporter, &size) == 0 && readsBack(file), "picture");
    CloseComponent(exporter);
    check(GraphicsExportDoExport(exporter, &size) != 0, "closed");
    component = FindNextComponent(0, &wanted);
    exporter = 0;
    check(component && OpenAComponent(component, &exporter) == 0 && exporter && CloseComponent(exporter) == 0, "component");
    SetGWorld(port, device);

    check(NewSpeechChannel(0, &channel) == 0 && channel, "channel");
    check(SetSpeechRate(channel, 200L << 16) == 0 && GetSpeechRate(channel, &rate) == 0 && rate >> 16 >= 190 && rate >> 16 <= 210, "rate");
    check(SetSpeechInfo(channel, 'refc', (void *)1234) == 0 && SetSpeechInfo(channel, 'sdcb', (void *)done) == 0, "callback set");
    check(GetSpeechInfo(channel, 'stat', &status) == 0 && status.busy == 0 && status.paused == 0, "status");
    check(SpeakText(channel, "one two", 7) == 0, "speak");
    for (i = 0; i < 100 && !spoken; i++) usleep(100000);
    check(spoken == (long)channel && spokenWith == 1234, "spoken");
    check(DisposeSpeechChannel(channel) == 0 && SpeakText(channel, "one", 3) != 0, "disposed");

    printf(failures ? "exports FAILED\n" : "exports passed\n");
    return failures != 0;
}
