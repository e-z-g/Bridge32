// CoreGraphics calls with arguments the table forwarder does not convert: a PDF file's page boxes, dictionaries and arrays, a page drawn
// into a rect, positions for glyphs, color spaces from white points, a context's path, and a dictionary made with NULL callbacks as the
// options of an ImageIO call. Bridge32 binds imports by name, so the declarations are this file's own, as the 10.4u SDK has them for i386.
#include <stdio.h>
#include <string.h>

typedef const void *Ref;
typedef struct { float x, y; } CGPoint;
typedef struct { float x, y, w, h; } CGRect;

extern Ref CFDataCreate(Ref, const unsigned char *, long);
extern Ref CFDataCreateMutable(Ref, long);
extern Ref CFNumberCreate(Ref, long type, const void *);
extern Ref CFStringCreateWithCString(Ref, const char *, unsigned long);
extern Ref CFDictionaryCreate(Ref, const void **, const void **, long, const void *, const void *);
extern long CFDataGetLength(Ref);
extern Ref CGDataProviderCreateWithCFData(Ref);
extern Ref CGPDFDocumentCreateWithProvider(Ref);
extern Ref CGPDFDocumentGetCatalog(Ref);
extern CGRect CGPDFDocumentGetMediaBox(Ref, int);
extern CGRect CGPDFDocumentGetCropBox(Ref, int);
extern unsigned char CGPDFDictionaryGetInteger(Ref, const char *, long *);
extern unsigned char CGPDFDictionaryGetNumber(Ref, const char *, float *);
extern unsigned char CGPDFDictionaryGetName(Ref, const char *, const char **);
extern unsigned char CGPDFDictionaryGetArray(Ref, const char *, Ref *);
extern unsigned char CGPDFDictionaryGetObject(Ref, const char *, Ref *);
extern unsigned char CGPDFArrayGetInteger(Ref, unsigned long, long *);
extern unsigned char CGPDFArrayGetNumber(Ref, unsigned long, float *);
extern unsigned char CGPDFArrayGetName(Ref, unsigned long, const char **);
extern int CGPDFObjectGetType(Ref);
extern unsigned char CGPDFObjectGetValue(Ref, int, void *);
extern void CGPDFDictionaryApplyFunction(Ref, void (*)(const char *, Ref, void *), void *);
extern Ref CGColorSpaceCreateDeviceRGB(void);
extern Ref CGColorSpaceCreateCalibratedGray(const float *, const float *, float);
extern Ref CGColorSpaceCreateLab(const float *, const float *, const float *);
extern unsigned long CGColorSpaceGetNumberOfComponents(Ref);
extern Ref CGBitmapContextCreate(void *, unsigned long, unsigned long, unsigned long, unsigned long, Ref, unsigned);
extern Ref CGBitmapContextCreateImage(Ref);
extern void CGContextDrawPDFDocument(Ref, CGRect, Ref, int);
extern void CGContextBeginPath(Ref);
extern void CGContextAddRect(Ref, CGRect);
extern unsigned char CGContextPathContainsPoint(Ref, CGPoint, int);
extern Ref CGImageDestinationCreateWithData(Ref, Ref, unsigned long, Ref);
extern void CGImageDestinationAddImage(Ref, Ref, Ref);
extern unsigned char CGImageDestinationFinalize(Ref);
extern Ref CGImageSourceCreateWithData(Ref, Ref);
extern Ref CGImageSourceCreateThumbnailAtIndex(Ref, unsigned long, Ref);
extern unsigned long CGImageGetWidth(Ref);
extern const Ref kCGImageSourceCreateThumbnailFromImageAlways, kCGImageSourceThumbnailMaxPixelSize, kCFBooleanTrue;

static int failures;
static void check(int ok, const char *what) {
    if (!ok) {
        printf("FAILED: %s\n", what);
        failures++;
    }
}

static const char pdf[] =
    "%PDF-1.4\n"
    "1 0 obj<</Type/Catalog/Pages 2 0 R/Seven 7/Half 2.5/Kind/Plain/List[3 1.5/Third]>>\n"
    "endobj\n"
    "2 0 obj<</Type/Pages/Kids[3 0 R]/Count 1>>\n"
    "endobj\n"
    "3 0 obj<</Type/Page/Parent 2 0 R/MediaBox[0 0 200 100]/CropBox[10 20 110 70]/Contents 4 0 R/Resources<<>>>>\n"
    "endobj\n"
    "4 0 obj<</Length 26>>stream\n"
    "1 0 0 rg 0 0 100 50 re f  \n"
    "endstream\n"
    "endobj\n"
    "xref\n"
    "0 5\n"
    "0000000000 65535 f \n"
    "0000000009 00000 n \n"
    "0000000099 00000 n \n"
    "0000000149 00000 n \n"
    "0000000264 00000 n \n"
    "trailer<</Size 5/Root 1 0 R>>\n"
    "startxref\n"
    "336\n"
    "%%EOF\n";

static int entries, sevens;
static void entry(const char *key, Ref object, void *info) {
    long value = 0;
    entries++;
    if (info == &entries && !strcmp(key, "Seven") && CGPDFObjectGetType(object) == 3 && CGPDFObjectGetValue(object, 3, &value) && value == 7) sevens++;
}

int main(void) {
    Ref data = CFDataCreate(0, (const unsigned char *)pdf, sizeof pdf - 1);
    Ref document = CGPDFDocumentCreateWithProvider(CGDataProviderCreateWithCFData(data));
    check(document != 0, "CGPDFDocumentCreateWithProvider");
    CGRect media = CGPDFDocumentGetMediaBox(document, 1), crop = CGPDFDocumentGetCropBox(document, 1);
    check(media.w == 200 && media.h == 100, "CGPDFDocumentGetMediaBox");
    check(crop.x == 10 && crop.y == 20 && crop.w == 100 && crop.h == 50, "CGPDFDocumentGetCropBox");

    Ref catalog = CGPDFDocumentGetCatalog(document), list = 0, object = 0;
    long whole = 0;
    float real = 0;
    const char *name = 0;
    check(CGPDFDictionaryGetInteger(catalog, "Seven", &whole) && whole == 7, "CGPDFDictionaryGetInteger");
    check(!CGPDFDictionaryGetInteger(catalog, "Nothing", &whole), "a key that is not there");
    check(CGPDFDictionaryGetNumber(catalog, "Half", &real) && real == 2.5f, "CGPDFDictionaryGetNumber");
    check(CGPDFDictionaryGetNumber(catalog, "Seven", &real) && real == 7.0f, "CGPDFDictionaryGetNumber of an integer");
    check(CGPDFDictionaryGetName(catalog, "Kind", &name) && name && !strcmp(name, "Plain"), "CGPDFDictionaryGetName");
    check(CGPDFDictionaryGetArray(catalog, "List", &list) && list, "CGPDFDictionaryGetArray");
    check(CGPDFArrayGetInteger(list, 0, &whole) && whole == 3, "CGPDFArrayGetInteger");
    check(CGPDFArrayGetNumber(list, 1, &real) && real == 1.5f, "CGPDFArrayGetNumber");
    check(CGPDFArrayGetName(list, 2, &name) && name && !strcmp(name, "Third"), "CGPDFArrayGetName");
    check(CGPDFDictionaryGetObject(catalog, "Kind", &object) && CGPDFObjectGetType(object) == 5, "CGPDFObjectGetType");
    CGPDFDictionaryApplyFunction(catalog, entry, &entries);
    check(entries == 6 && sevens == 1, "CGPDFDictionaryApplyFunction");

    // The page's lower left quarter is red, here in a bitmap a tenth of its size.
    static unsigned pixels[10][20];
    Ref context = CGBitmapContextCreate(pixels, 20, 10, 8, 80, CGColorSpaceCreateDeviceRGB(), 2 | 2 << 12);
    CGContextDrawPDFDocument(context, (CGRect){0, 0, 20, 10}, document, 1);
    check((pixels[7][4] & 0xFF0000) > 0xC00000 && !pixels[2][4] && !pixels[7][14], "CGContextDrawPDFDocument");

    CGContextBeginPath(context);
    CGContextAddRect(context, (CGRect){2, 2, 5, 5});
    check(CGContextPathContainsPoint(context, (CGPoint){4, 4}, 0) && !CGContextPathContainsPoint(context, (CGPoint){9, 4}, 0), "CGContextPathContainsPoint");

    const float white[3] = {0.9505f, 1, 1.089f}, range[4] = {-100, 100, -100, 100};
    Ref gray = CGColorSpaceCreateCalibratedGray(white, 0, 1.8f), lab = CGColorSpaceCreateLab(white, 0, range);
    check(gray && CGColorSpaceGetNumberOfComponents(gray) == 1, "CGColorSpaceCreateCalibratedGray");
    check(lab && CGColorSpaceGetNumberOfComponents(lab) == 3, "CGColorSpaceCreateLab");

    Ref png = CFDataCreateMutable(0, 0);
    Ref destination = CGImageDestinationCreateWithData(png, CFStringCreateWithCString(0, "public.png", 0x08000100), 1, 0);
    CGImageDestinationAddImage(destination, CGBitmapContextCreateImage(context), 0);
    check(CGImageDestinationFinalize(destination) && CFDataGetLength(png) > 50, "CGImageDestinationFinalize");
    int largest = 10;
    const void *keys[2] = {kCGImageSourceCreateThumbnailFromImageAlways, kCGImageSourceThumbnailMaxPixelSize};
    const void *values[2] = {kCFBooleanTrue, CFNumberCreate(0, 3, &largest)};
    Ref options = CFDictionaryCreate(0, keys, values, 2, 0, 0);
    Ref small = CGImageSourceCreateThumbnailAtIndex(CGImageSourceCreateWithData(png, 0), 0, options);
    check(small && CGImageGetWidth(small) == 10, "CGImageSourceCreateThumbnailAtIndex");

    printf(failures ? "coregraphics FAILED\n" : "coregraphics passed\n");
    return failures != 0;
}
