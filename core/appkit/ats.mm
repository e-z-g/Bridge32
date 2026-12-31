// ATS, the Font Manager's numbers for fonts, and ATSUI: how Carbon programs found fonts and drew text with
// them. All of it is here on CoreText. The host still exports ATS's lookups, but they hang over a name they
// don't know, the fonts a program activates from memory never show up in them, and ATSUI's styles take none
// of their fonts. So fonts get numbers of their own here, with ATSFontRef and FMFont the same number, and
// ATSFontFamilyRef and FMFontFamily too. A style is a font, a size and QuickDraw's style bits; a layout draws
// its text with CoreText into the current QuickDraw port's pixels, where the port's pen is, in its color.

#include "core/Log.h"
#include "core/Runtime.h"
#include "core/appkit/Carbon.h"
#include "core/appkit/Fonts.h"
#include "core/appkit/QuickDraw.h"
#include "core/objc/Bridge.h"
#include "core/thunks/Thunks.h"

#import <Foundation/Foundation.h>
#include <CoreGraphics/CoreGraphics.h>
#include <CoreText/CoreText.h>
#include <ImageIO/ImageIO.h>

#include <algorithm>
#include <cmath>
#include <cstring>
#include <mutex>
#include <set>
#include <string>
#include <unordered_map>
#include <vector>

using namespace b32;

namespace {

constexpr int32_t kNoErr = 0, kParamErr = -50, kInvalidFamilyStatus = -981, kInvalidLayoutStatus = -8790,
                  kInvalidStyleStatus = -8791, kInvalidFontStatus = -8796;
constexpr uint32_t kFromTextBeginning = 0xFFFFFFFF, kToTextEnd = 0xFFFFFFFF, kUsePenLocation = 0xFFFFFFFF;

// --- the fonts --------------------------------------------------------------------------------------------

struct Font {
    std::string postScript, family, full;
    CTFontDescriptorRef descriptor;  // held
    bool bold, italic;
    uint32_t familyID;
};
// Font numbers start above anything a program might take for one of QuickDraw's own families, and family
// numbers stay within the short an FMFontFamily is.
constexpr uint32_t kFirstFont = 0x4000, kFirstFamily = 0x400;

std::recursive_mutex fontsLock;
std::vector<Font> fonts;
std::unordered_map<std::string, uint32_t> fontByPostScript;
std::vector<std::string> families;
std::unordered_map<std::string, uint32_t> familyByName;
std::unordered_map<uint32_t, std::vector<uint32_t>> familyFonts;

std::string lowercase(NSString *s) { return s.lowercaseString.UTF8String ?: ""; }
std::string utf8(NSString *s) { return s.UTF8String ?: ""; }

const Font *fontOf(uint32_t id) {
    return id >= kFirstFont && id - kFirstFont < fonts.size() ? &fonts[id - kFirstFont] : nullptr;
}
bool isFamily(uint32_t id) { return id >= kFirstFamily && id - kFirstFamily < families.size(); }

uint32_t familyFor(NSString *name) {
    std::string key = lowercase(name);
    if (auto it = familyByName.find(key); it != familyByName.end()) return it->second;
    uint32_t id = kFirstFamily + uint32_t(families.size());
    families.push_back(utf8(name));
    familyByName[key] = id;
    return id;
}

// A face's number, given it the first time it is seen.
uint32_t addFont(CTFontDescriptorRef descriptor) {
    CTFontRef font = CTFontCreateWithFontDescriptor(descriptor, 12, nullptr);
    if (!font) return 0;
    NSString *postScript = [(NSString *)CTFontCopyPostScriptName(font) autorelease];
    NSString *family = [(NSString *)CTFontCopyFamilyName(font) autorelease];
    NSString *full = [(NSString *)CTFontCopyFullName(font) autorelease];
    CTFontSymbolicTraits traits = CTFontGetSymbolicTraits(font);
    CFRelease(font);
    std::string key = lowercase(postScript ?: @"");
    if (key.empty()) return 0;
    if (auto it = fontByPostScript.find(key); it != fontByPostScript.end()) return it->second;
    uint32_t id = kFirstFont + uint32_t(fonts.size());
    uint32_t familyID = familyFor(family ?: postScript);
    CFRetain(descriptor);
    fonts.push_back({utf8(postScript), utf8(family ?: postScript), utf8(full ?: postScript), descriptor,
                     (traits & kCTFontBoldTrait) != 0, (traits & kCTFontItalicTrait) != 0, familyID});
    fontByPostScript[key] = id;
    familyFonts[familyID].push_back(id);
    return id;
}

// Whether a face or family of this name is among the fonts here. CoreText asked for one that Apple offers as a download
// waits for it to come, and with no network it waited for good (Super Sleuth).
bool isHere(NSString *name, bool family) {
    if ([name hasPrefix:@"."]) return true;  // the system's own, which the lists leave out
    NSArray *names = [(NSArray *)(family ? CTFontManagerCopyAvailableFontFamilyNames() : CTFontManagerCopyAvailablePostScriptNames()) autorelease];
    for (NSString *one in names)
        if ([one caseInsensitiveCompare:name] == NSOrderedSame) return true;
    if (family) return false;
    static NSMutableSet *fullNames = nil;
    if (!fullNames) {
        fullNames = [NSMutableSet new];
        CTFontCollectionRef all = CTFontCollectionCreateFromAvailableFonts(nullptr);
        for (id descriptor in [(NSArray *)CTFontCollectionCreateMatchingFontDescriptors(all) autorelease])
            if (NSString *full = [(NSString *)CTFontDescriptorCopyAttribute((CTFontDescriptorRef)descriptor, kCTFontDisplayNameAttribute) autorelease])
                [fullNames addObject:full.lowercaseString];
        CFRelease(all);
    }
    return [fullNames containsObject:name.lowercaseString];
}

// The system's faces whose name (PostScript, full or family) is this one; CoreText would otherwise answer
// with whatever it thinks closest, which a program asking for a font by name doesn't want.
void addSystemFaces(NSString *name, bool family) {
    if (!isHere(name, family)) return;
    NSDictionary *attributes = @{(family ? (id)kCTFontFamilyNameAttribute : (id)kCTFontNameAttribute) : name};
    CTFontDescriptorRef wanted = CTFontDescriptorCreateWithAttributes((CFDictionaryRef)attributes);
    NSSet *mandatory = [NSSet setWithObject:(family ? (id)kCTFontFamilyNameAttribute : (id)kCTFontNameAttribute)];
    NSArray *matches = [(NSArray *)CTFontDescriptorCreateMatchingFontDescriptors(wanted, (CFSetRef)mandatory) autorelease];
    CFRelease(wanted);
    std::string key = lowercase(name);
    for (id match in matches) {
        CTFontRef font = CTFontCreateWithFontDescriptor((CTFontDescriptorRef)match, 12, nullptr);
        bool same = family ? lowercase([(NSString *)CTFontCopyFamilyName(font) autorelease]) == key
                           : lowercase([(NSString *)CTFontCopyPostScriptName(font) autorelease]) == key ||
                                 lowercase([(NSString *)CTFontCopyFullName(font) autorelease]) == key;
        CFRelease(font);
        if (same) addFont((CTFontDescriptorRef)match);
    }
}

// ATSFontFindFromName's answer: a face by its full or PostScript name, or a family's regular face. 0 when
// there is none.
uint32_t findFont(NSString *name) {
    std::string key = lowercase(name);
    auto known = [&]() -> uint32_t {
        for (size_t i = 0; i < fonts.size(); i++)
            if (lowercase(@(fonts[i].full.c_str())) == key || lowercase(@(fonts[i].postScript.c_str())) == key) return kFirstFont + uint32_t(i);
        if (auto it = familyByName.find(key); it != familyByName.end()) {
            const std::vector<uint32_t> &faces = familyFonts[it->second];
            for (uint32_t id : faces)
                if (!fontOf(id)->bold && !fontOf(id)->italic) return id;
            if (!faces.empty()) return faces.front();
        }
        return 0;
    };
    if (uint32_t id = known()) return id;
    addSystemFaces(name, false);
    if (uint32_t id = known()) return id;
    addSystemFaces(name, true);
    return known();
}

uint32_t findFamily(NSString *name) {
    std::string key = lowercase(name);
    auto known = [&]() -> uint32_t {
        auto it = familyByName.find(key);
        return it != familyByName.end() && !familyFonts[it->second].empty() ? it->second : 0;
    };
    if (uint32_t id = known()) return id;
    addSystemFaces(name, true);
    return known();
}

// The face of a family closest to QuickDraw style bits (bold 1, italic 2), and the bits it has itself.
uint32_t familyFace(uint32_t family, int16_t style, int16_t *intrinsic) {
    const std::vector<uint32_t> &faces = familyFonts[family];
    bool bold = style & 1, italic = style & 2;
    uint32_t best = 0;
    int bestScore = -1;
    for (uint32_t id : faces) {
        const Font *f = fontOf(id);
        int score = (f->bold == bold ? 2 : 0) + (f->italic == italic ? 1 : 0);
        if (score > bestScore) best = id, bestScore = score;
    }
    if (intrinsic && best) *intrinsic = int16_t((fontOf(best)->bold ? 1 : 0) | (fontOf(best)->italic ? 2 : 0));
    return best;
}

// A face at a size. Bold or italic the face doesn't have itself is what QuickDraw did with it: italic leans
// the glyphs, and bold is drawn heavier (see attributesFor).
CTFontRef copyFace(uint32_t id, double size, bool italic) {
    const Font *f = fontOf(id);
    if (!f) return CTFontCreateUIFontForLanguage(kCTFontUIFontApplication, size, nullptr);
    CGAffineTransform lean = CGAffineTransformMake(1, 0, 0.2, 1, 0, 0);
    return CTFontCreateWithFontDescriptor(f->descriptor, size, italic && !f->italic ? &lean : nullptr);
}

// --- ATSUI's styles and layouts -----------------------------------------------------------------------------

struct TextStyle {
    uint32_t font = 0;
    double size = 12;
    bool bold = false, italic = false, underline = false;
    bool colored = false;
    b32::appkit::QDColor color;
};
struct Run {
    uint32_t offset, length, style;
    bool toEnd = false;  // set with kATSUToTextEnd: to the end of whatever text the layout has when it is drawn
};
struct Layout {
    GuestAddr text = 0;
    uint32_t offset = 0, length = 0;
    std::vector<Run> runs;
    GuestAddr records = 0;  // the glyph records ATSUDirectGetLayoutDataArrayPtrFromTextLayout hands out
    uint32_t refCon = 0;    // ATSUSetTextLayoutRefCon's
    uint32_t recordCapacity = 0;
    GuestAddr deltas[4] = {};  // ATSUDirectGetLayoutDataArrayPtr's selectors 0 to 3 (below)
    uint32_t deltaCapacity[4] = {};
    GuestAddr context = 0;  // kATSUCGContextTag: a CGContext to draw into, in its own coordinates, not the port
    GuestAddr overrideUPP = 0;  // kATSULayoutOperationOverrideTag's callback and the operations it is for
    uint32_t overrideSelector = 0;
    std::set<uint32_t> softBreaks;  // ATSUSetSoftLineBreak's, ATSUBreakLine's and ATSUBatchBreakLines's
};
std::mutex atsuiLock;
std::unordered_map<uint32_t, TextStyle> styles;
std::unordered_map<uint32_t, Layout> layouts;
uint32_t nextStyle = 0x5A000001, nextLayout = 0x5B000001;  // opaque to the guest

// The face a style draws with: the bold or italic face of its family when it asks for one and there is one.
CTFontRef copyStyleFont(const TextStyle &style) {
    std::lock_guard fontsGuard(fontsLock);
    uint32_t id = style.font;
    if (const Font *f = fontOf(id); f && (style.bold || style.italic))
        if (uint32_t face = familyFace(f->familyID, int16_t((style.bold ? 1 : 0) | (style.italic ? 2 : 0)), nullptr)) id = face;
    return copyFace(id, style.size, style.italic);
}
bool styleFaceIsBold(const TextStyle &style) {
    std::lock_guard fontsGuard(fontsLock);
    const Font *f = fontOf(style.font);
    if (!f) return false;
    uint32_t face = familyFace(f->familyID, int16_t((style.bold ? 1 : 0) | (style.italic ? 2 : 0)), nullptr);
    return face && fontOf(face)->bold;
}

NSDictionary *attributesFor(const TextStyle &style) {
    CTFontRef font = copyStyleFont(style);
    NSMutableDictionary *attributes = [NSMutableDictionary dictionaryWithObject:(id)font forKey:(id)kCTFontAttributeName];
    CFRelease(font);
    if (style.colored) {
        CGColorRef color = CGColorCreateSRGB(style.color.red / 65535.0, style.color.green / 65535.0, style.color.blue / 65535.0, 1);
        attributes[(id)kCTForegroundColorAttributeName] = (id)color;
        CGColorRelease(color);
    } else {
        attributes[(id)kCTForegroundColorFromContextAttributeName] = @YES;
    }
    if (style.bold && !styleFaceIsBold(style)) attributes[(id)kCTStrokeWidthAttributeName] = @(-3.0);
    if (style.underline) attributes[(id)kCTUnderlineStyleAttributeName] = @(kCTUnderlineStyleSingle);
    return attributes;
}

// A layout's text from `offset` for `length` characters (ATSUI's "from the beginning" and "to the end"
// included), as CoreText lays it out with the runs' styles.
NSAttributedString *layoutText(Call &c, const Layout &layout, uint32_t offset, uint32_t length, uint32_t *start = nullptr) {
    uint32_t first = offset == kFromTextBeginning ? layout.offset : offset;
    uint32_t end = layout.offset + layout.length;
    if (first < layout.offset || first > end) first = layout.offset;
    uint32_t count = length == kToTextEnd ? end - first : std::min(length, end - first);
    if (start) *start = first;
    std::vector<uint16_t> chars = layout.text && count ? c.mem.readArray<uint16_t>(layout.text + first * 2, count) : std::vector<uint16_t>();
    // A tab is laid out as a space. ATSUI aligns tabs to stops only under a tab ruler (ATSUSetTabArray, which is not
    // applied here); CoreText's default stops every 28 points made one tab as wide as three or four characters, and
    // Angband, which takes the widest of characters 0-255 as its cell, drew its terminal 2242 points wide.
    for (uint16_t &ch : chars)
        if (ch == '\t') ch = ' ';
    NSString *string = [[[NSString alloc] initWithCharacters:chars.data() length:chars.size()] autorelease];
    NSMutableAttributedString *text = [[[NSMutableAttributedString alloc] initWithString:string] autorelease];
    for (const Run &run : layout.runs) {
        uint32_t runEnd = run.toEnd ? std::max(end, run.offset) : run.offset + run.length;
        uint32_t from = std::max(run.offset, first), to = std::min(runEnd, first + count);
        auto style = styles.find(run.style);
        if (from >= to || style == styles.end()) continue;
        [text setAttributes:attributesFor(style->second) range:NSMakeRange(from - first, to - from)];
    }
    if (layout.runs.empty() && count) {
        TextStyle plain;
        [text setAttributes:attributesFor(plain) range:NSMakeRange(0, count)];
    }
    return text;
}
CTLineRef copyLine(Call &c, const Layout &layout, uint32_t offset, uint32_t length, uint32_t *start = nullptr) {
    return CTLineCreateWithAttributedString((CFAttributedStringRef)layoutText(c, layout, offset, length, start));
}

double fixed(uint32_t value) { return int32_t(value) / 65536.0; }

}  // namespace

// --- QuickDraw's names for fonts (Fonts.h) ----------------------------------------------------------------

namespace b32::appkit {

CTFontRef copyQuickDrawFont(int16_t family, int16_t size, int16_t face) {
    double points = size > 0 ? size : 12;
    if (family == 0) return CTFontCreateUIFontForLanguage(kCTFontUIFontSystem, points, nullptr);
    std::lock_guard guard(fontsLock);
    if (family == 1 || !isFamily(uint32_t(family))) return CTFontCreateUIFontForLanguage(kCTFontUIFontApplication, points, nullptr);
    uint32_t id = familyFace(uint32_t(family), face, nullptr);
    return copyFace(id, points, (face & 2) != 0);
}

// Fonts.h's fixed numbers for the first Macs' fonts (kFontIDGeneva and the others), as this Mac's family of that name. Other numbers are
// given back as they are.
int16_t familyOfClassicNumber(int16_t family) {
    static const std::unordered_map<int16_t, const char *> names = {{2, "New York"}, {3, "Geneva"}, {4, "Monaco"}, {20, "Times"},
                                                                    {21, "Helvetica"}, {22, "Courier"}, {23, "Symbol"}};
    auto it = names.find(family);
    const int16_t found = it == names.end() ? family : quickDrawFamilyNumber(it->second);
    return found ? found : family;
}
std::string quickDrawFamilyName(int16_t family) {
    family = familyOfClassicNumber(family);
    if (family == 0 || family == 1) {
        CTFontRef font = CTFontCreateUIFontForLanguage(family == 0 ? kCTFontUIFontSystem : kCTFontUIFontApplication, 12, nullptr);
        std::string name = utf8([(NSString *)CTFontCopyFamilyName(font) autorelease]);
        CFRelease(font);
        return name;
    }
    std::lock_guard guard(fontsLock);
    return isFamily(uint32_t(family)) ? families[uint32_t(family) - kFirstFamily] : "";
}

bool atsuStyleAsQuickDraw(uint32_t style, QuickDrawStyle &out) {
    TextStyle st;
    {
        std::lock_guard guard(atsuiLock);
        auto it = styles.find(style);
        if (it == styles.end()) return false;
        st = it->second;
    }
    std::lock_guard guard(fontsLock);
    const Font *f = fontOf(st.font);
    out.family = f ? int16_t(f->familyID) : 0;
    out.size = int16_t(std::lround(st.size));
    out.face = int16_t((st.bold || (f && f->bold) ? 1 : 0) | (st.italic || (f && f->italic) ? 2 : 0) | (st.underline ? 4 : 0));
    out.colored = st.colored;
    out.red = st.color.red, out.green = st.color.green, out.blue = st.color.blue;
    return true;
}
int16_t quickDrawFamilyNumber(const std::string &name) {
    if (name.empty()) return 0;
    std::lock_guard guard(fontsLock);
    return int16_t(findFamily([NSString stringWithUTF8String:name.c_str()] ?: @""));
}

}  // namespace b32::appkit

// --- ATS: finding fonts and reading them -------------------------------------------------------------------

// ATSFontRef ATSFontFindFromName(CFStringRef name, ATSOptionFlags), ATSFontFindFromPostScriptName
// Iterating the system's fonts (Unity players list them at start-up): the first iterator registers every
// installed face once; an iterator is a position in the face numbers, which stay fixed once given.
std::unordered_map<uint32_t, size_t> fontIterators;
uint32_t nextIterator = 0x62000001;
constexpr int32_t kATSIterationCompleted = -980;
void addAllFonts() {
    static bool done = false;
    if (done) return;
    done = true;
    CTFontCollectionRef all = CTFontCollectionCreateFromAvailableFonts(nullptr);
    NSArray *descriptors = [(NSArray *)CTFontCollectionCreateMatchingFontDescriptors(all) autorelease];
    CFRelease(all);
    for (id descriptor in descriptors) addFont((CTFontDescriptorRef)descriptor);
}
// OSStatus ATSFontIteratorCreate(context, const ATSFontFilter *, void *refCon, options, ATSFontIterator *)
B32_THUNK(_ATSFontIteratorCreate) {
    c.args.u32();
    c.args.ptr();
    c.args.ptr();
    c.args.u32();
    GuestAddr out = c.args.ptr();
    std::lock_guard guard(fontsLock);
    addAllFonts();
    uint32_t handle = nextIterator++;
    fontIterators[handle] = 0;
    if (out) c.mem.write<uint32_t>(out, handle);
    c.ret(0);
}
// OSStatus ATSFontIteratorNext(ATSFontIterator, ATSFontRef *)
B32_THUNK(_ATSFontIteratorNext) {
    uint32_t handle = c.args.u32();
    GuestAddr out = c.args.ptr();
    std::lock_guard guard(fontsLock);
    auto it = fontIterators.find(handle);
    if (it == fontIterators.end()) {
        c.ret(uint32_t(kParamErr));
        return;
    }
    if (it->second >= fonts.size()) {
        c.ret(uint32_t(kATSIterationCompleted));
        return;
    }
    if (out) c.mem.write<uint32_t>(out, kFirstFont + uint32_t(it->second));
    it->second++;
    c.ret(0);
}
// OSStatus FMCreateFontIterator(const FMFilter *, void *refCon, OptionBits, FMFontIterator *), FMGetNextFont(
// FMFontIterator *, FMFont *), FMDisposeFontIterator(FMFontIterator *): the Font Manager's walk over the faces, whose
// numbers are ATS's here. FMFontIterator is 16 words the caller owns (ATSTypes.h); the position is kept in the first.
// The filter isn't applied. Qt 4 lists the fonts so (QtMutatris).
B32_THUNK(_FMCreateFontIterator) {
    c.args.ptr();
    c.args.ptr();
    c.args.u32();
    GuestAddr iterator = c.args.ptr();
    if (!iterator) return c.ret(uint32_t(kParamErr));
    std::lock_guard guard(fontsLock);
    addAllFonts();
    std::memset(c.mem.ptr<uint8_t>(iterator), 0, 64);
    c.ret(0);
}
B32_THUNK(_FMGetNextFont) {
    GuestAddr iterator = c.args.ptr(), out = c.args.ptr();
    if (!iterator) return c.ret(uint32_t(kParamErr));
    std::lock_guard guard(fontsLock);
    uint32_t position = c.mem.read<uint32_t>(iterator);
    if (position >= fonts.size()) return c.ret(uint32_t(kATSIterationCompleted));  // kFMIterationCompleted, also -980
    if (out) c.mem.write<uint32_t>(out, kFirstFont + position);
    c.mem.write<uint32_t>(iterator, position + 1);
    c.ret(0);
}
B32_THUNK(_FMDisposeFontIterator) {
    c.args.ptr();
    c.ret(0);
}
// The same walk over the families: FMCreateFontFamilyIterator(const FMFilter *, void *refCon, OptionBits,
// FMFontFamilyIterator *), FMGetNextFontFamily and FMDisposeFontFamilyIterator (Mnemosyne).
B32_THUNK(_FMCreateFontFamilyIterator) { thunk__FMCreateFontIterator(c); }
B32_THUNK(_FMGetNextFontFamily) {
    GuestAddr iterator = c.args.ptr(), out = c.args.ptr();
    if (!iterator) return c.ret(uint32_t(kParamErr));
    std::lock_guard guard(fontsLock);
    uint32_t position = c.mem.read<uint32_t>(iterator);
    if (position >= families.size()) return c.ret(uint32_t(kATSIterationCompleted));
    if (out) c.mem.write<uint32_t>(out, kFirstFamily + position);
    c.mem.write<uint32_t>(iterator, position + 1);
    c.ret(0);
}
B32_THUNK(_FMDisposeFontFamilyIterator) { c.ret(0); }
// OSStatus FMGetFontTable(FMFont, tag, offset, length, void *, ByteCount *): ATSFontGetTable's work, the fonts having the
// same numbers.
static void thunk__ATSFontGetTable(Call &c);
B32_THUNK(_FMGetFontTable) { thunk__ATSFontGetTable(c); }
// OSStatus FMCreateFontFamilyInstanceIterator(FMFontFamily, FMFontFamilyInstanceIterator *),
// FMResetFontFamilyInstanceIterator (the same arguments), FMGetNextFontFamilyInstance(FMFontFamilyInstanceIterator *,
// FMFont *, FMFontStyle *, FMFontSize *) and FMDisposeFontFamilyInstanceIterator(FMFontFamilyInstanceIterator *)
// (10.5 SDK, Fonts.h): a family's faces, each with its style bits (bold 1, italic 2) and size 0, as outline faces
// are. The iterator is 16 words the caller owns (ATSTypes.h): the family in the first, the position in the second.
// A QuickDraw family number is the family of its name. Director's font Xtra walks a family so (Super Sleuth).
namespace {
void startFamilyInstances(Call &c) {
    int16_t family = int16_t(c.args.u32());
    GuestAddr iterator = c.args.ptr();
    if (!iterator) return c.ret(uint32_t(kParamErr));
    std::lock_guard guard(fontsLock);
    uint32_t id = isFamily(uint32_t(family)) ? uint32_t(family) : 0;
    if (!id) {
        std::string name = b32::appkit::quickDrawFamilyName(family);
        if (!name.empty()) id = findFamily(@(name.c_str()));
    }
    if (!id) return c.ret(uint32_t(kInvalidFamilyStatus));
    std::memset(c.mem.ptr<uint8_t>(iterator), 0, 64);
    c.mem.write<uint32_t>(iterator, id);
    c.ret(0);
}
}  // namespace
B32_THUNK(_FMCreateFontFamilyInstanceIterator) { startFamilyInstances(c); }
B32_THUNK(_FMResetFontFamilyInstanceIterator) { startFamilyInstances(c); }
B32_THUNK(_FMGetNextFontFamilyInstance) {
    GuestAddr iterator = c.args.ptr(), fontOut = c.args.ptr(), styleOut = c.args.ptr(), sizeOut = c.args.ptr();
    if (!iterator) return c.ret(uint32_t(kParamErr));
    std::lock_guard guard(fontsLock);
    uint32_t family = c.mem.read<uint32_t>(iterator), position = c.mem.read<uint32_t>(iterator + 4);
    const std::vector<uint32_t> &faces = familyFonts[family];
    if (position >= faces.size()) return c.ret(uint32_t(kATSIterationCompleted));  // kFMIterationCompleted, also -980
    const Font *f = fontOf(faces[position]);
    if (fontOut) c.mem.write<uint32_t>(fontOut, faces[position]);
    if (styleOut) c.mem.write<int16_t>(styleOut, int16_t((f->bold ? 1 : 0) | (f->italic ? 2 : 0)));
    if (sizeOut) c.mem.write<int16_t>(sizeOut, 0);
    c.mem.write<uint32_t>(iterator + 4, position + 1);
    c.ret(0);
}
B32_THUNK(_FMDisposeFontFamilyInstanceIterator) {
    c.args.ptr();
    c.ret(0);
}
// OSStatus FMGetFontFormat(FMFont, FourCharCode *format) (10.5 SDK, Fonts.h): the face's outline format from
// CoreText's kCTFontFormatAttribute, 'typ1' (kFMPostScriptFontTechnology) for a Type 1 face, 'OTTO' for OpenType
// with PostScript outlines and 'true' (kFMTrueTypeFontTechnology) for the rest. Director's font Xtra asks it of each
// face of a family; answered with 0 by B32_STUB_MISSING, Super Sleuth then read unmapped memory.
B32_THUNK(_FMGetFontFormat) {
    uint32_t font = c.args.u32();
    GuestAddr out = c.args.ptr();
    std::lock_guard guard(fontsLock);
    const Font *f = fontOf(font);
    if (!f) return c.ret(uint32_t(kInvalidFontStatus));
    uint32_t format = 'true';
    if (NSNumber *kind = [(NSNumber *)CTFontDescriptorCopyAttribute(f->descriptor, kCTFontFormatAttribute) autorelease]) {
        if (kind.intValue == kCTFontFormatPostScript) format = 'typ1';
        else if (kind.intValue == kCTFontFormatOpenTypePostScript) format = 'OTTO';
    }
    if (out) c.mem.write<uint32_t>(out, format);
    c.ret(kNoErr);
}
// OSStatus ATSFontFamilyApplyFunction(ATSFontFamilyApplierFunction, void *refCon) and
// ATSFontApplyFunction(ATSFontApplierFunction, void *refCon) (10.4u ATSFont.h): the guest's function for each family or
// face, with the lock let go while it runs; a function that answers other than noErr ends the walk, its answer
// returned (A House In California and pOnd list the families at start).
B32_THUNK(_ATSFontFamilyApplyFunction) {
    GuestAddr function = c.args.ptr(), refCon = c.args.ptr();
    size_t count;
    {
        std::lock_guard guard(fontsLock);
        addAllFonts();
        count = families.size();
    }
    for (size_t i = 0; function && i < count; i++)
        if (uint32_t status = uint32_t(Runtime::threadCpu().call(function, {kFirstFamily + uint32_t(i), refCon})))
            return c.ret(status);
    c.ret(0);
}
B32_THUNK(_ATSFontApplyFunction) {
    GuestAddr function = c.args.ptr(), refCon = c.args.ptr();
    size_t count;
    {
        std::lock_guard guard(fontsLock);
        addAllFonts();
        count = fonts.size();
    }
    for (size_t i = 0; function && i < count; i++)
        if (uint32_t status = uint32_t(Runtime::threadCpu().call(function, {kFirstFont + uint32_t(i), refCon})))
            return c.ret(status);
    c.ret(0);
}
// The family iterator (10.4u ATSFont.h), as the face one: ATSFontFamilyIteratorCreate and Reset(context, filter,
// refCon, options, ATSFontFamilyIterator *), Next(iterator, ATSFontFamilyRef *), Release(ATSFontFamilyIterator *).
// The filter is not applied.
std::unordered_map<uint32_t, size_t> familyIterators;
B32_THUNK(_ATSFontFamilyIteratorCreate) {
    c.args.u32();
    c.args.ptr();
    c.args.ptr();
    c.args.u32();
    GuestAddr out = c.args.ptr();
    std::lock_guard guard(fontsLock);
    addAllFonts();
    uint32_t handle = nextIterator++;
    familyIterators[handle] = 0;
    if (out) c.mem.write<uint32_t>(out, handle);
    c.ret(0);
}
B32_THUNK(_ATSFontFamilyIteratorReset) {
    c.args.u32();
    c.args.ptr();
    c.args.ptr();
    c.args.u32();
    GuestAddr io = c.args.ptr();
    std::lock_guard guard(fontsLock);
    if (!io) return c.ret(uint32_t(kParamErr));
    uint32_t handle = c.mem.read<uint32_t>(io);
    if (!familyIterators.count(handle)) {
        handle = nextIterator++;
        c.mem.write<uint32_t>(io, handle);
    }
    familyIterators[handle] = 0;
    c.ret(0);
}
B32_THUNK(_ATSFontFamilyIteratorNext) {
    uint32_t handle = c.args.u32();
    GuestAddr out = c.args.ptr();
    std::lock_guard guard(fontsLock);
    auto it = familyIterators.find(handle);
    if (it == familyIterators.end()) return c.ret(uint32_t(kParamErr));
    if (it->second >= families.size()) return c.ret(uint32_t(kATSIterationCompleted));
    if (out) c.mem.write<uint32_t>(out, kFirstFamily + uint32_t(it->second));
    it->second++;
    c.ret(0);
}
B32_THUNK(_ATSFontFamilyIteratorRelease) {
    GuestAddr in = c.args.ptr();
    std::lock_guard guard(fontsLock);
    if (in) familyIterators.erase(c.mem.read<uint32_t>(in));
    c.ret(0);
}
// OSStatus ATSFontFamilyGetName(ATSFontFamilyRef, ATSOptionFlags, CFStringRef *): the family's name, retained.
B32_THUNK(_ATSFontFamilyGetName) {
    uint32_t family = c.args.u32();
    c.args.u32();
    GuestAddr out = c.args.ptr();
    std::lock_guard guard(fontsLock);
    if (!isFamily(family)) return c.ret(uint32_t(kInvalidFamilyStatus));
    const std::string &name = families[family - kFirstFamily];
    if (out) c.mem.write<uint32_t>(out, c.rt.bridge().toGuest([[NSString alloc] initWithUTF8String:name.c_str()]));
    c.ret(0);
}
// TextEncoding ATSFontFamilyGetEncoding(ATSFontFamilyRef): Mac Roman (0) for every family, the families being
// Bridge32's own numbers for today's fonts.
B32_THUNK(_ATSFontFamilyGetEncoding) {
    c.args.u32();
    c.ret(0);
}
// OSStatus ATSFontFamilyGetQuickDrawName(ATSFontFamilyRef, Str255): the name as a Pascal string in Mac Roman,
// with '?' for what Mac Roman lacks.
B32_THUNK(_ATSFontFamilyGetQuickDrawName) {
    uint32_t family = c.args.u32();
    GuestAddr out = c.args.ptr();
    std::lock_guard guard(fontsLock);
    if (!isFamily(family)) return c.ret(uint32_t(kInvalidFamilyStatus));
    if (!out) return c.ret(uint32_t(kParamErr));
    NSString *name = [NSString stringWithUTF8String:families[family - kFirstFamily].c_str()] ?: @"";
    NSData *roman = [name dataUsingEncoding:NSMacOSRomanStringEncoding allowLossyConversion:YES];
    uint8_t length = uint8_t(std::min<NSUInteger>(roman.length, 255));
    c.mem.write<uint8_t>(out, length);
    for (uint8_t i = 0; i < length; i++) c.mem.write<uint8_t>(out + 1 + i, ((const uint8_t *)roman.bytes)[i]);
    c.ret(0);
}
// ATSFontFamilyRef ATSFontFamilyFindFromQuickDrawName(ConstStr255Param): 0 when there is none.
B32_THUNK(_ATSFontFamilyFindFromQuickDrawName) {
    GuestAddr in = c.args.ptr();
    if (!in) return c.ret(0);
    uint8_t length = c.mem.read<uint8_t>(in);
    std::string bytes(length, '\0');
    for (uint8_t i = 0; i < length; i++) bytes[i] = char(c.mem.read<uint8_t>(in + 1 + i));
    NSString *name = [[[NSString alloc] initWithBytes:bytes.data() length:length encoding:NSMacOSRomanStringEncoding] autorelease];
    std::lock_guard guard(fontsLock);
    c.ret(name ? findFamily(name) : 0);
}
// OSStatus ATSUFontCount(ItemCount *) and ATSUGetFontIDs(ATSUFontID ids[], ItemCount size, ItemCount *count) (10.4u
// ATSUnicodeFonts.h): every installed face, by the numbers the other font calls take.
B32_THUNK(_ATSUFontCount) {
    GuestAddr out = c.args.ptr();
    std::lock_guard guard(fontsLock);
    addAllFonts();
    if (out) c.mem.write<uint32_t>(out, uint32_t(fonts.size()));
    c.ret(0);
}
B32_THUNK(_ATSUGetFontIDs) {
    GuestAddr out = c.args.ptr();
    uint32_t size = c.args.u32();
    GuestAddr countOut = c.args.ptr();
    std::lock_guard guard(fontsLock);
    addAllFonts();
    uint32_t count = std::min(size, uint32_t(fonts.size()));
    for (uint32_t i = 0; out && i < count; i++) c.mem.write<uint32_t>(out + i * 4, kFirstFont + i);
    if (countOut) c.mem.write<uint32_t>(countOut, uint32_t(fonts.size()));
    c.ret(0);
}
// CGFontRef CGFontCreateWithPlatformFont(void *platformFontReference): the reference points to an ATSFontRef, one of
// the font numbers here; the face's CGFont, retained (Singleplayer).
B32_THUNK(_CGFontCreateWithPlatformFont) {
    GuestAddr reference = c.args.ptr();
    uint32_t number = reference ? c.mem.read<uint32_t>(reference) : 0;
    std::lock_guard guard(fontsLock);
    if (!fontOf(number)) return c.ret(0);
    CTFontRef face = copyFace(number, 12, false);
    CGFontRef font = CTFontCopyGraphicsFont(face, nullptr);
    CFRelease(face);
    c.ret(c.rt.bridge().toGuest((id)font));
}
// OSStatus ATSFontIteratorRelease(ATSFontIterator *)
B32_THUNK(_ATSFontIteratorRelease) {
    GuestAddr in = c.args.ptr();
    std::lock_guard guard(fontsLock);
    if (in) fontIterators.erase(c.mem.read<uint32_t>(in));
    c.ret(0);
}
// OSStatus ATSFontGetName(ATSFontRef, options, CFStringRef *): the face's full name, retained: the caller releases it.
B32_THUNK(_ATSFontGetName) {
    uint32_t id = c.args.u32();
    c.args.u32();
    GuestAddr out = c.args.ptr();
    std::lock_guard guard(fontsLock);
    const Font *font = fontOf(id);
    if (!font) {
        c.ret(uint32_t(kInvalidFontStatus));
        return;
    }
    if (out) c.mem.write<uint32_t>(out, c.rt.bridge().toGuest([[NSString alloc] initWithUTF8String:font->full.c_str()]));
    c.ret(0);
}
B32_THUNK(_ATSFontFindFromName) {
    NSString *name = (NSString *)c.rt.bridge().toHost(c.args.ptr());
    c.args.u32();
    if (![name isKindOfClass:[NSString class]]) {
        c.ret(0);
        return;
    }
    std::lock_guard guard(fontsLock);
    c.ret(findFont(name));
}
B32_THUNK(_ATSFontFindFromPostScriptName) {
    NSString *name = (NSString *)c.rt.bridge().toHost(c.args.ptr());
    c.args.u32();
    if (![name isKindOfClass:[NSString class]]) {
        c.ret(0);
        return;
    }
    std::lock_guard guard(fontsLock);
    c.ret(findFont(name));
}
// ATSFontRef CTFontGetPlatformFont(CTFontRef, CTFontDescriptorRef *attributes): the font number of the font's face
// (added to the list when new); no attributes (Scrabble3D, Algodoo).
B32_THUNK(_CTFontGetPlatformFont) {
    auto font = (CTFontRef)c.rt.bridge().toHost(c.args.ptr());
    GuestAddr attributes = c.args.ptr();
    if (attributes) c.mem.write<uint32_t>(attributes, 0);
    if (!font || CFGetTypeID(font) != CTFontGetTypeID()) return c.ret(0);
    CTFontDescriptorRef descriptor = CTFontCopyFontDescriptor(font);
    std::lock_guard guard(fontsLock);
    uint32_t number = descriptor ? addFont(descriptor) : 0;
    if (descriptor) CFRelease(descriptor);
    c.ret(number);
}
// CTFontRef CTFontCreateWithPlatformFont(ATSFontRef, CGFloat size, const CGAffineTransform *, CTFontDescriptorRef): 12
// points for a size of 0 (CTFont.h, 10.5). The extra attributes are not applied (Opera).
B32_THUNK(_CTFontCreateWithPlatformFont) {
    uint32_t number = c.args.u32();
    double size = c.args.f32();
    GuestAddr matrix = c.args.ptr();
    std::lock_guard guard(fontsLock);
    if (!fontOf(number)) return c.ret(0);
    CTFontRef face = copyFace(number, size > 0 ? size : 12, false);
    if (matrix) {
        float m[6];
        for (uint32_t i = 0; i < 6; i++) m[i] = c.mem.read<float>(matrix + i * 4);
        CGAffineTransform t = CGAffineTransformMake(m[0], m[1], m[2], m[3], m[4], m[5]);
        CTFontRef turned = CTFontCreateCopyWithAttributes(face, 0, &t, nullptr);
        CFRelease(face);
        face = turned;
    }
    c.ret(c.rt.bridge().toGuest((id)face));
}
// OSStatus ATSUIdle(ATSUTextLayout): nothing waits for idle time here (Super GHOST).
B32_THUNK(_ATSUIdle) {
    c.args.ptr();
    c.ret(0);
}
// ATSFontFamilyRef ATSFontFamilyFindFromName(CFStringRef name, ATSOptionFlags)
B32_THUNK(_ATSFontFamilyFindFromName) {
    NSString *name = (NSString *)c.rt.bridge().toHost(c.args.ptr());
    c.args.u32();
    if (![name isKindOfClass:[NSString class]]) {
        c.ret(0);
        return;
    }
    std::lock_guard guard(fontsLock);
    c.ret(findFamily(name));
}
// The Font Manager's numbers are ATS's: FMFontFamily FMGetFontFamilyFromATSFontFamilyRef(ATSFontFamilyRef)
// and back, FMFont FMGetFontFromATSFontRef(ATSFontRef) and back. An unknown family is kInvalidFontFamily (-1),
// an unknown font kInvalidFont (0).
B32_THUNK(_FMGetFontFamilyFromATSFontFamilyRef) {
    uint32_t family = c.args.u32();
    std::lock_guard guard(fontsLock);
    c.ret(isFamily(family) ? family : uint32_t(-1));
}
B32_THUNK(_FMGetATSFontFamilyRefFromFontFamily) {
    int16_t family = int16_t(c.args.u32());
    std::lock_guard guard(fontsLock);
    c.ret(isFamily(uint32_t(family)) ? uint32_t(family) : 0);
}
B32_THUNK(_FMGetFontFromATSFontRef) {
    uint32_t font = c.args.u32();
    std::lock_guard guard(fontsLock);
    c.ret(fontOf(font) ? font : 0);
}
B32_THUNK(_FMGetATSFontRefFromFont) {
    uint32_t font = c.args.u32();
    std::lock_guard guard(fontsLock);
    c.ret(fontOf(font) ? font : 0);
}
// OSStatus FMGetFontFromFontFamilyInstance(FMFontFamily, FMFontStyle, FMFont *font, FMFontStyle *intrinsic):
// the family's face closest to the style, and the style bits that face has itself (the rest are left for
// the caller to make up, as QuickDraw did). 0 is the system font and 1 the application font (GetAppFont's answer).
B32_THUNK(_FMGetFontFromFontFamilyInstance) {
    int16_t family = int16_t(c.args.u32()), style = int16_t(c.args.u32());
    GuestAddr fontOut = c.args.ptr(), intrinsicOut = c.args.ptr();
    if (family == 0) family = b32::appkit::quickDrawFamilyNumber("Lucida Grande");
    if (family == 1) family = b32::appkit::quickDrawFamilyNumber("Geneva");
    family = b32::appkit::familyOfClassicNumber(family);
    std::lock_guard guard(fontsLock);
    int16_t intrinsic = 0;
    uint32_t font = isFamily(uint32_t(family)) ? familyFace(uint32_t(family), style, &intrinsic) : 0;
    if (!font) {
        log("FMGetFontFromFontFamilyInstance: no font family %d, style %d", family, style);
        c.ret(uint32_t(kInvalidFamilyStatus));
        return;
    }
    if (fontOut) c.mem.write<uint32_t>(fontOut, font);
    if (intrinsicOut) c.mem.write<int16_t>(intrinsicOut, intrinsic);
    c.ret(kNoErr);
}
// OSStatus FMGetFontFamilyInstanceFromFont(FMFont, FMFontFamily *family, FMFontStyle *style)
B32_THUNK(_FMGetFontFamilyInstanceFromFont) {
    uint32_t font = c.args.u32();
    GuestAddr familyOut = c.args.ptr(), styleOut = c.args.ptr();
    std::lock_guard guard(fontsLock);
    const Font *f = fontOf(font);
    if (!f) {
        c.ret(uint32_t(kParamErr));
        return;
    }
    if (familyOut) c.mem.write<int16_t>(familyOut, int16_t(f->familyID));
    if (styleOut) c.mem.write<int16_t>(styleOut, int16_t((f->bold ? 1 : 0) | (f->italic ? 2 : 0)));
    c.ret(kNoErr);
}

// OSStatus ATSFontGetTable(ATSFontRef, FourCharCode tag, ByteOffset offset, ByteCount size, void *buffer,
//                          ByteCount *actual): with no buffer, the table's size.
B32_THUNK(_ATSFontGetTable) {
    uint32_t font = c.args.u32(), tag = c.args.u32(), offset = c.args.u32(), size = c.args.u32();
    GuestAddr buffer = c.args.ptr(), actualOut = c.args.ptr();
    CFDataRef table = nullptr;
    {
        std::lock_guard guard(fontsLock);
        if (!fontOf(font)) {
            c.ret(uint32_t(kParamErr));
            return;
        }
        CTFontRef face = copyFace(font, 12, false);
        table = CTFontCopyTable(face, tag, kCTFontTableOptionNoOptions);
        CFRelease(face);
    }
    if (!table) {
        if (actualOut) c.mem.write<uint32_t>(actualOut, 0);
        c.ret(uint32_t(kParamErr));
        return;
    }
    uint32_t length = uint32_t(CFDataGetLength(table)), copied = length;
    if (buffer && size) {
        copied = offset < length ? std::min(size, length - offset) : 0;
        if (copied) c.mem.copyIn(buffer, CFDataGetBytePtr(table) + offset, copied);
    }
    CFRelease(table);
    if (actualOut) c.mem.write<uint32_t>(actualOut, copied);
    c.ret(kNoErr);
}

// OSStatus ATSFontGetFileReference(ATSFontRef, FSRef *): the file the face comes from (Mellel).
B32_THUNK(_ATSFontGetFileReference) {
    const uint32_t id = c.args.u32();
    const GuestAddr out = c.args.ptr();
    NSURL *url = nil;
    {
        std::lock_guard guard(fontsLock);
        if (const Font *font = fontOf(id)) url = [(NSURL *)CTFontDescriptorCopyAttribute(font->descriptor, kCTFontURLAttribute) autorelease];
    }
    FSRef file;
    if (!out || !url.isFileURL || FSPathMakeRef(reinterpret_cast<const UInt8 *>(url.fileSystemRepresentation), &file, nullptr) != noErr)
        return c.ret(uint32_t(kInvalidFontStatus));
    c.mem.copyIn(out, &file, sizeof file);
    c.ret(0);
}
// OSStatus ATSFontGetFontFamilyResource(ATSFontRef, ByteCount, void *, ByteCount *): the classic 'FOND' resource, which today's font
// files have none of.
B32_THUNK(_ATSFontGetFontFamilyResource) { c.ret(uint32_t(kInvalidFontStatus)); }

// OSStatus ATSFontGetHorizontalMetrics(ATSFontRef, ATSOptionFlags, ATSFontMetrics *): in ems, a 32-bit
// program's record being a version and fourteen floats (ascent, descent below zero, leading, the average
// and widest advances, the least side bearings, stem width and height, cap and x heights, the italic angle,
// and the underline's position and thickness).
B32_THUNK(_ATSFontGetHorizontalMetrics) {
    uint32_t font = c.args.u32();
    c.args.u32();
    GuestAddr out = c.args.ptr();
    CTFontRef face;
    {
        std::lock_guard guard(fontsLock);
        if (!fontOf(font)) {
            c.ret(uint32_t(kParamErr));
            return;
        }
        face = copyFace(font, 1, false);
    }
    // The advances of the letters, for the average and widest.
    UniChar letters[52];
    for (int i = 0; i < 26; i++) letters[i] = UniChar('A' + i), letters[26 + i] = UniChar('a' + i);
    CGGlyph glyphs[52];
    CGSize advances[52];
    CTFontGetGlyphsForCharacters(face, letters, glyphs, 52);
    CTFontGetAdvancesForGlyphs(face, kCTFontOrientationHorizontal, glyphs, advances, 52);
    double total = 0, widest = 0;
    for (const CGSize &a : advances) {
        total += a.width;
        widest = std::max(widest, double(a.width));
    }
    CGRect box = CTFontGetBoundingBox(face);
    const float values[14] = {float(CTFontGetAscent(face)), float(-CTFontGetDescent(face)), float(CTFontGetLeading(face)),
                              float(total / 52), float(std::max(widest, double(box.size.width))), float(box.origin.x), 0, 0, 0,
                              float(CTFontGetCapHeight(face)), float(CTFontGetXHeight(face)), float(CTFontGetSlantAngle(face)),
                              float(CTFontGetUnderlinePosition(face)), float(CTFontGetUnderlineThickness(face))};
    CFRelease(face);
    if (out) {
        c.mem.write<uint32_t>(out, 0);
        c.mem.writeArray<float>(out + 4, values, 14);
    }
    c.ret(kNoErr);
}

// --- fonts a program brings: activated from memory ---------------------------------------------------------

namespace {
// A container's faces, by the numbers they were given.
std::unordered_map<uint32_t, std::vector<uint32_t>> memoryContainers;
uint32_t nextMemoryContainer = 0x61000001;  // the file containers (carbon_files.mm) are 0x60000001 on
}  // namespace
// OSStatus ATSFontActivateFromMemory(LogicalAddress data, ByteCount length, ATSFontContext, ATSFontFormat,
//                                    void *reserved, ATSOptionFlags, ATSFontContainerRef *container):
// the faces are this process's, findable by name before the system's.
B32_THUNK(_ATSFontActivateFromMemory) {
    GuestAddr data = c.args.ptr();
    uint32_t length = c.args.u32();
    c.args.u32();
    c.args.u32();
    c.args.ptr();
    c.args.u32();
    GuestAddr out = c.args.ptr();
    if (!data || !length) {
        c.ret(uint32_t(kParamErr));
        return;
    }
    NSData *bytes = [NSData dataWithBytes:c.mem.ptr<uint8_t>(data) length:length];
    NSArray *descriptors = [(NSArray *)CTFontManagerCreateFontDescriptorsFromData((CFDataRef)bytes) autorelease];
    std::vector<uint32_t> faces;
    {
        std::lock_guard guard(fontsLock);
        for (id descriptor in descriptors)
            if (uint32_t id = addFont((CTFontDescriptorRef)descriptor)) faces.push_back(id);
    }
    if (faces.empty()) {
        c.ret(uint32_t(kParamErr));
        return;
    }
    uint32_t container;
    {
        std::lock_guard guard(fontsLock);
        container = nextMemoryContainer++;
        memoryContainers[container] = faces;
    }
    if (out) c.mem.write<uint32_t>(out, container);
    c.ret(kNoErr);
}
// OSStatus ATSFontFindFromContainer(ATSFontContainerRef, ATSOptionFlags, ItemCount count, ATSFontRef *fonts,
//                                   ItemCount *found): with no array, how many there are.
B32_THUNK(_ATSFontFindFromContainer) {
    uint32_t container = c.args.u32();
    c.args.u32();
    uint32_t count = c.args.u32();
    GuestAddr array = c.args.ptr(), foundOut = c.args.ptr();
    std::lock_guard guard(fontsLock);
    auto it = memoryContainers.find(container);
    if (it == memoryContainers.end()) {
        if (foundOut) c.mem.write<uint32_t>(foundOut, 0);
        c.ret(uint32_t(kParamErr));
        return;
    }
    uint32_t found = uint32_t(it->second.size());
    if (array && count) {
        found = std::min(found, count);
        for (uint32_t i = 0; i < found; i++) c.mem.write<uint32_t>(array + i * 4, it->second[i]);
    }
    if (foundOut) c.mem.write<uint32_t>(foundOut, found);
    c.ret(kNoErr);
}

// --- ATSUI: styles --------------------------------------------------------------------------------------------

// OSStatus ATSUCreateStyle(ATSUStyle *), ATSUDisposeStyle(ATSUStyle)
B32_THUNK(_ATSUCreateStyle) {
    GuestAddr out = c.args.ptr();
    std::lock_guard guard(atsuiLock);
    uint32_t style = nextStyle++;
    styles[style] = TextStyle();
    if (out) c.mem.write<uint32_t>(out, style);
    c.ret(kNoErr);
}
B32_THUNK(_ATSUDisposeStyle) {
    uint32_t style = c.args.u32();
    std::lock_guard guard(atsuiLock);
    c.ret(styles.erase(style) ? kNoErr : uint32_t(kInvalidStyleStatus));
}
// OSStatus ATSUSetAttributes(ATSUStyle, ItemCount, const ATSUAttributeTag *tags, const ByteCount *sizes,
//                            const ATSUAttributeValuePtr *values): the font (261), size (262, Fixed),
// QuickDraw's bold, italic and underline (256 to 258, Booleans) and color (263, an RGBColor) are kept;
// the rest are accepted and have no effect.
B32_THUNK(_ATSUSetAttributes) {
    uint32_t handle = c.args.u32(), count = c.args.u32();
    GuestAddr tags = c.args.ptr(), sizes = c.args.ptr(), values = c.args.ptr();
    std::lock_guard guard(atsuiLock);
    auto it = styles.find(handle);
    if (it == styles.end()) {
        c.ret(uint32_t(kInvalidStyleStatus));
        return;
    }
    TextStyle &style = it->second;
    int32_t status = kNoErr;
    for (uint32_t i = 0; i < count; i++) {
        uint32_t tag = c.mem.read<uint32_t>(tags + i * 4);
        GuestAddr value = c.mem.read<uint32_t>(values + i * 4);
        static const bool trace = getenv("B32_TRACE_ATSU") != nullptr;
        if (trace && value)
            log("ATSUSetAttributes style %u: tag %u size %u, first word 0x%08x", handle, tag, c.mem.read<uint32_t>(sizes + i * 4),
                c.mem.read<uint32_t>(value));
        if (!value) continue;
        switch (tag) {
        case 261: {
            uint32_t font = c.mem.read<uint32_t>(value);
            std::lock_guard fontsGuard(fontsLock);
            if (fontOf(font)) style.font = font;
            else status = kInvalidFontStatus;
            break;
        }
        case 262: style.size = std::max(fixed(c.mem.read<uint32_t>(value)), 1.0); break;
        case 256: style.bold = c.mem.read<uint8_t>(value) != 0; break;
        case 257: style.italic = c.mem.read<uint8_t>(value) != 0; break;
        case 258: style.underline = c.mem.read<uint8_t>(value) != 0; break;
        case 288: {  // kATSURGBAlphaColorTag: four floats
            float rgba[4];
            for (int k = 0; k < 4; k++) rgba[k] = c.mem.read<float>(value + uint32_t(k) * 4);
            style.colored = true;
            auto channel = [](float v) { return uint16_t(std::clamp(v, 0.0f, 1.0f) * 65535); };
            style.color = {channel(rgba[0]), channel(rgba[1]), channel(rgba[2])};
            break;
        }
        case 263:
            style.colored = true;
            style.color = {c.mem.read<uint16_t>(value), c.mem.read<uint16_t>(value + 2), c.mem.read<uint16_t>(value + 4)};
            break;
        default: break;
        }
    }
    c.ret(uint32_t(status));
}

// OSStatus ATSUGetAttribute(ATSUStyle, ATSUAttributeTag, ByteCount expected, ATSUAttributeValuePtr out, ByteCount
// *actual): the attributes ATSUSetAttributes keeps (font, size, bold, italic, underline, colour), with their defaults
// when never set; any other tag is kATSUNotSetErr (-8801, MacErrors.h) and nothing written. Qt 4 reads a style's font
// and size so (QFontEngineMac). The ascent, descent and leading (284 to 286, Fixed) are the font's, which a program reads
// without a value set since Mac OS X 10.2 (ATSUnicodeTypes.h). Qt 4 makes its line height from them, and without them it
// drew the lines of a text over each other (QtMutatris' About box).
B32_THUNK(_ATSUGetAttribute) {
    uint32_t handle = c.args.u32(), tag = c.args.u32(), expected = c.args.u32();
    GuestAddr out = c.args.ptr(), actual = c.args.ptr();
    std::lock_guard guard(atsuiLock);
    auto it = styles.find(handle);
    if (it == styles.end()) return c.ret(uint32_t(kInvalidStyleStatus));
    const TextStyle &style = it->second;
    uint8_t bytes[8] = {};
    uint32_t size = 0;
    auto word = [&](uint32_t v) { v = GuestMemory::inGuestOrder(v); std::memcpy(bytes, &v, 4); size = 4; };
    switch (tag) {
    case 261: word(style.font); break;
    case 262: word(uint32_t(int32_t(std::lround(style.size * 65536)))); break;
    case 256: bytes[0] = style.bold, size = 1; break;
    case 257: bytes[0] = style.italic, size = 1; break;
    case 258: bytes[0] = style.underline, size = 1; break;
    case 284: case 285: case 286: {
        CTFontRef face = copyStyleFont(style);
        if (!face) return c.ret(uint32_t(int32_t(-8801)));
        const double value = tag == 284 ? CTFontGetAscent(face) : tag == 285 ? CTFontGetDescent(face) : CTFontGetLeading(face);
        CFRelease(face);
        word(uint32_t(int32_t(std::lround(std::max(value, 0.0) * 65536))));
        break;
    }
    case 263: {
        const uint16_t rgb[3] = {GuestMemory::inGuestOrder(style.color.red), GuestMemory::inGuestOrder(style.color.green),
                                 GuestMemory::inGuestOrder(style.color.blue)};
        std::memcpy(bytes, rgb, 6);
        size = 6;
        break;
    }
    default: return c.ret(uint32_t(int32_t(-8801)));
    }
    if (out) c.mem.copyIn(out, bytes, std::min(size, expected));
    if (actual) c.mem.write<uint32_t>(actual, size);
    c.ret(kNoErr);
}

// --- ATSUI: layouts -------------------------------------------------------------------------------------------

// OSStatus ATSUCreateTextLayout(ATSUTextLayout *), ATSUDisposeTextLayout(ATSUTextLayout)
B32_THUNK(_ATSUCreateTextLayout) {
    GuestAddr out = c.args.ptr();
    std::lock_guard guard(atsuiLock);
    uint32_t layout = nextLayout++;
    layouts[layout] = Layout();
    if (out) c.mem.write<uint32_t>(out, layout);
    c.ret(kNoErr);
}
B32_THUNK(_ATSUDisposeTextLayout) {
    uint32_t handle = c.args.u32();
    std::lock_guard guard(atsuiLock);
    auto it = layouts.find(handle);
    if (it == layouts.end()) {
        c.ret(uint32_t(kInvalidLayoutStatus));
        return;
    }
    if (it->second.records) c.heap.free(it->second.records);
    for (GuestAddr delta : it->second.deltas)
        if (delta) c.heap.free(delta);
    layouts.erase(it);
    c.ret(kNoErr);
}
// OSStatus ATSUClearLayoutCache(ATSUTextLayout, UniCharArrayOffset lineStart): nothing is cached between calls here;
// each measure and draw lays the text out again.
B32_THUNK(_ATSUClearLayoutCache) {
    uint32_t handle = c.args.u32();
    std::lock_guard guard(atsuiLock);
    c.ret(layouts.count(handle) ? uint32_t(kNoErr) : uint32_t(kInvalidLayoutStatus));
}
// OSStatus ATSUSetTextLayoutRefCon(ATSUTextLayout, URefCon) and ATSUGetTextLayoutRefCon(ATSUTextLayout, URefCon *):
// a value kept with the layout for the program (Qt 4 sets it on every layout it draws with).
B32_THUNK(_ATSUSetTextLayoutRefCon) {
    uint32_t handle = c.args.u32(), refCon = c.args.u32();
    std::lock_guard guard(atsuiLock);
    auto it = layouts.find(handle);
    if (it == layouts.end()) return c.ret(uint32_t(kInvalidLayoutStatus));
    it->second.refCon = refCon;
    c.ret(kNoErr);
}
B32_THUNK(_ATSUGetTextLayoutRefCon) {
    uint32_t handle = c.args.u32();
    GuestAddr out = c.args.ptr();
    std::lock_guard guard(atsuiLock);
    auto it = layouts.find(handle);
    if (it == layouts.end()) return c.ret(uint32_t(kInvalidLayoutStatus));
    if (out) c.mem.write<uint32_t>(out, it->second.refCon);
    c.ret(kNoErr);
}
// OSStatus ATSUSetTextPointerLocation(ATSUTextLayout, ConstUniCharArrayPtr text, UniCharArrayOffset offset,
//                                     UniCharCount length, UniCharCount total): the text stays the caller's,
// read each time it is laid out.
B32_THUNK(_ATSUSetTextPointerLocation) {
    uint32_t handle = c.args.u32();
    GuestAddr text = c.args.ptr();
    uint32_t offset = c.args.u32(), length = c.args.u32(), total = c.args.u32();
    std::lock_guard guard(atsuiLock);
    auto it = layouts.find(handle);
    if (it == layouts.end()) {
        c.ret(uint32_t(kInvalidLayoutStatus));
        return;
    }
    Layout &layout = it->second;
    layout.text = text;
    layout.offset = offset == kFromTextBeginning ? 0 : std::min(offset, total);
    layout.length = length == kToTextEnd ? total - layout.offset : std::min(length, total - layout.offset);
    // The style runs stay (ATSUnicodeObjects.h: new text flushes the layout's caches): Unity 3.5 sets its run style
    // once, from the beginning to the end, then gives each glyph as new text. Cleared, every glyph was drawn in plain
    // 12-point black on its black bitmap: The Cat That Got The Milk's text was invisible.
    c.ret(kNoErr);
}
// OSStatus ATSUSetRunStyle(ATSUTextLayout, ATSUStyle, UniCharArrayOffset, UniCharCount): a later run over the
// same characters takes them.
B32_THUNK(_ATSUSetRunStyle) {
    uint32_t handle = c.args.u32(), style = c.args.u32(), offset = c.args.u32(), length = c.args.u32();
    std::lock_guard guard(atsuiLock);
    auto it = layouts.find(handle);
    if (it == layouts.end()) {
        c.ret(uint32_t(kInvalidLayoutStatus));
        return;
    }
    if (!styles.count(style)) {
        c.ret(uint32_t(kInvalidStyleStatus));
        return;
    }
    Layout &layout = it->second;
    uint32_t first = offset == kFromTextBeginning ? layout.offset : offset;
    uint32_t count = length == kToTextEnd ? layout.offset + layout.length - std::min(first, layout.offset + layout.length) : length;
    bool toEnd = length == kToTextEnd;
    std::erase_if(layout.runs, [&](const Run &r) {
        return toEnd ? r.offset >= first : (r.offset >= first && !r.toEnd && r.offset + r.length <= first + count);
    });
    layout.runs.push_back({first, count, style, toEnd});
    c.ret(kNoErr);
}

// OSStatus ATSUClearLayoutControls(ATSUTextLayout, ItemCount, const ATSUAttributeTag[]): the ones ATSUSetLayoutControls keeps, or both with
// a count of 0xFFFFFFFF (kATSUClearAll)
B32_THUNK(_ATSUClearLayoutControls) {
    const uint32_t handle = c.args.u32(), count = c.args.u32();
    const GuestAddr tags = c.args.ptr();
    std::lock_guard guard(atsuiLock);
    auto it = layouts.find(handle);
    if (it == layouts.end()) return c.ret(uint32_t(kInvalidLayoutStatus));
    auto clear = [&](uint32_t tag) {
        if (tag == 32767) it->second.context = 0;
        else if (tag == 15) it->second.overrideSelector = 0, it->second.overrideUPP = 0;
    };
    if (count == 0xFFFFFFFF) clear(32767), clear(15);
    else for (uint32_t i = 0; tags && i < count; i++) clear(c.mem.read<uint32_t>(tags + i * 4));
    c.ret(kNoErr);
}
// OSStatus ATSUCreateAndCopyTextLayout(ATSUTextLayout, ATSUTextLayout *): the text, its styles and its breaks, with none of the arrays handed out
B32_THUNK(_ATSUCreateAndCopyTextLayout) {
    const uint32_t from = c.args.u32();
    const GuestAddr out = c.args.ptr();
    std::lock_guard guard(atsuiLock);
    auto it = layouts.find(from);
    if (it == layouts.end()) return c.ret(uint32_t(kInvalidLayoutStatus));
    Layout copy = it->second;
    copy.records = 0, copy.recordCapacity = 0;
    for (int i = 0; i < 4; i++) copy.deltas[i] = 0, copy.deltaCapacity[i] = 0;
    const uint32_t made = nextLayout++;
    layouts[made] = copy;
    if (out) c.mem.write<uint32_t>(out, made);
    c.ret(kNoErr);
}
// OSStatus ATSUGetTextLocation(ATSUTextLayout, void **text, Boolean *isHandle, UniCharArrayOffset *, UniCharCount *, UniCharCount *total)
B32_THUNK(_ATSUGetTextLocation) {
    const uint32_t handle = c.args.u32();
    const GuestAddr text = c.args.ptr(), isHandle = c.args.ptr(), offset = c.args.ptr(), length = c.args.ptr(), total = c.args.ptr();
    std::lock_guard guard(atsuiLock);
    auto it = layouts.find(handle);
    if (it == layouts.end()) return c.ret(uint32_t(kInvalidLayoutStatus));
    if (text) c.mem.write<uint32_t>(text, it->second.text);
    if (isHandle) c.mem.write<uint8_t>(isHandle, 0);
    if (offset) c.mem.write<uint32_t>(offset, it->second.offset);
    if (length) c.mem.write<uint32_t>(length, it->second.length);
    if (total) c.mem.write<uint32_t>(total, it->second.offset + it->second.length);
    c.ret(kNoErr);
}
B32_THUNK(_ATSUCopyLineControls) { c.ret(kNoErr); }
// OSStatus ATSUClearStyle(ATSUStyle): as it was made
B32_THUNK(_ATSUClearStyle) {
    const uint32_t style = c.args.u32();
    std::lock_guard guard(atsuiLock);
    auto it = styles.find(style);
    if (it == styles.end()) return c.ret(uint32_t(kInvalidStyleStatus));
    it->second = TextStyle();
    c.ret(kNoErr);
}
// OSStatus ATSUSetVariations(ATSUStyle, ItemCount, const ATSUFontVariationAxis[], const ATSUFontVariationValue[]): the font as it is
B32_THUNK(_ATSUSetVariations) { c.ret(kNoErr); }
// OSStatus ATSUSetLayoutControls(ATSUTextLayout, ItemCount, const ATSUAttributeTag *, const ByteCount *,
// const ATSUAttributeValuePtr *): the CGContext to draw into (32767) and a layout operation override (15, an
// ATSULayoutOperationOverrideSpecifier { selector, UPP }) are kept; the rest have no effect. pyglet's Carbon fonts
// (gw0rp) use both.
B32_THUNK(_ATSUSetLayoutControls) {
    uint32_t handle = c.args.u32(), count = c.args.u32();
    GuestAddr tags = c.args.ptr();
    c.args.ptr();
    GuestAddr values = c.args.ptr();
    std::lock_guard guard(atsuiLock);
    auto it = layouts.find(handle);
    if (it == layouts.end()) {
        c.ret(uint32_t(kInvalidLayoutStatus));
        return;
    }
    for (uint32_t i = 0; i < count; i++) {
        uint32_t tag = c.mem.read<uint32_t>(tags + i * 4);
        GuestAddr value = c.mem.read<uint32_t>(values + i * 4);
        if (!value) continue;
        if (tag == 32767) it->second.context = c.mem.read<uint32_t>(value);
        else if (tag == 15) {
            it->second.overrideSelector = c.mem.read<uint32_t>(value);
            it->second.overrideUPP = c.mem.read<uint32_t>(value + 4);
        }
    }
    c.ret(kNoErr);
}
// OSStatus ATSUCopyLayoutControls(ATSUTextLayout source, ATSUTextLayout dest): the controls kept here (the CGContext
// and the operation override) copied across (Real Studio's framework: SquareBid).
B32_THUNK(_ATSUCopyLayoutControls) {
    uint32_t source = c.args.u32(), dest = c.args.u32();
    std::lock_guard guard(atsuiLock);
    auto from = layouts.find(source), to = layouts.find(dest);
    if (from == layouts.end() || to == layouts.end()) return c.ret(uint32_t(kInvalidLayoutStatus));
    to->second.context = from->second.context;
    to->second.overrideSelector = from->second.overrideSelector;
    to->second.overrideUPP = from->second.overrideUPP;
    c.ret(kNoErr);
}
B32_THUNK(_ATSUSetTransientFontMatching) { c.ret(kNoErr); }
// OSStatus ATSUCreateFontFallbacks(ATSUFontFallbacks *), ATSUSetObjFontFallbacks(ATSUFontFallbacks, ItemCount, const ATSUFontID *,
// ATSUFontFallbackMethod), ATSUDisposeFontFallbacks(ATSUFontFallbacks): CoreText finds the font for a character the style's font has
// not, whatever order a program gives (Praat).
B32_THUNK(_ATSUCreateFontFallbacks) {
    if (GuestAddr out = c.args.ptr()) c.mem.write<uint32_t>(out, c.heap.calloc(1, 16));
    c.ret(kNoErr);
}
B32_THUNK(_ATSUSetObjFontFallbacks) { c.ret(kNoErr); }
B32_THUNK(_ATSUDisposeFontFallbacks) {
    if (GuestAddr made = c.args.ptr()) c.heap.free(made);
    c.ret(kNoErr);
}
// OSStatus ATSUCreateAndCopyStyle(ATSUStyle, ATSUStyle *)
B32_THUNK(_ATSUCreateAndCopyStyle) {
    uint32_t from = c.args.u32();
    GuestAddr out = c.args.ptr();
    std::lock_guard guard(atsuiLock);
    auto it = styles.find(from);
    if (it == styles.end()) return c.ret(uint32_t(kInvalidStyleStatus));
    uint32_t style = nextStyle++;
    styles[style] = it->second;
    if (out) c.mem.write<uint32_t>(out, style);
    c.ret(kNoErr);
}
// OSStatus ATSUSetFontFeatures(ATSUStyle, ItemCount, const ATSUFontFeatureType[], const ATSUFontFeatureSelector[]),
// ATSUClearFontFeatures(the same): font features (ligatures and the like) are CoreText's own here.
B32_THUNK(_ATSUSetFontFeatures) {
    uint32_t style = c.args.u32();
    std::lock_guard guard(atsuiLock);
    c.ret(styles.count(style) ? kNoErr : uint32_t(kInvalidStyleStatus));
}
B32_THUNK(_ATSUClearFontFeatures) {
    uint32_t style = c.args.u32();
    std::lock_guard guard(atsuiLock);
    c.ret(styles.count(style) ? kNoErr : uint32_t(kInvalidStyleStatus));
}
// OSStatus ATSUCreateTextLayoutWithTextPtr(ConstUniCharArrayPtr, UniCharArrayOffset, UniCharCount length,
// UniCharCount total, ItemCount runs, const UniCharCount runLengths[], ATSUStyle styles[], ATSUTextLayout *): a
// layout with its text and runs in one call.
B32_THUNK(_ATSUCreateTextLayoutWithTextPtr) {
    GuestAddr text = c.args.ptr();
    uint32_t offset = c.args.u32(), length = c.args.u32(), total = c.args.u32(), runCount = c.args.u32();
    GuestAddr runLengths = c.args.ptr(), runStyles = c.args.ptr(), out = c.args.ptr();
    std::lock_guard guard(atsuiLock);
    Layout layout;
    layout.text = text;
    layout.offset = offset == kFromTextBeginning ? 0 : std::min(offset, total);
    layout.length = length == kToTextEnd ? total - layout.offset : std::min(length, total - layout.offset);
    uint32_t at = layout.offset;
    for (uint32_t i = 0; i < runCount && runLengths && runStyles; i++) {
        uint32_t n = c.mem.read<uint32_t>(runLengths + i * 4), style = c.mem.read<uint32_t>(runStyles + i * 4);
        if (!styles.count(style)) return c.ret(uint32_t(kInvalidStyleStatus));
        bool toEnd = n == kToTextEnd;
        layout.runs.push_back({at, toEnd ? layout.offset + layout.length - at : n, style, toEnd});
        if (toEnd) break;
        at += n;
    }
    uint32_t handle = nextLayout++;
    layouts[handle] = std::move(layout);
    if (out) c.mem.write<uint32_t>(out, handle);
    c.ret(kNoErr);
}
// OSStatus ATSUGetLayoutControl(ATSUTextLayout, ATSUAttributeTag, ByteCount, ATSUAttributeValuePtr, ByteCount *):
// the CGContext (32767) when one was set; any other control has its default, zero, and kATSUNotSetErr says so.
B32_THUNK(_ATSUGetLayoutControl) {
    uint32_t handle = c.args.u32(), tag = c.args.u32(), size = c.args.u32();
    GuestAddr value = c.args.ptr(), actual = c.args.ptr();
    std::lock_guard guard(atsuiLock);
    auto it = layouts.find(handle);
    if (it == layouts.end()) return c.ret(uint32_t(kInvalidLayoutStatus));
    if (value) for (uint32_t i = 0; i < size; i++) c.mem.write<uint8_t>(value + i, 0);
    if (tag == 32767 && it->second.context) {
        if (value && size >= 4) c.mem.write<uint32_t>(value, it->second.context);
        if (actual) c.mem.write<uint32_t>(actual, 4);
        return c.ret(kNoErr);
    }
    if (actual) c.mem.write<uint32_t>(actual, size);
    c.ret(uint32_t(-8801));  // kATSUNotSetErr (MacErrors.h; it was given as -8794, kATSUFontsNotMatched)
}
// OSStatus ATSUGetRunStyle(ATSUTextLayout, UniCharArrayOffset, ATSUStyle *, UniCharArrayOffset *runStart,
// UniCharCount *runLength): the last run set over the character. A layout with none is given a plain one over all
// its text, as ATSUI's layouts start with a default style.
// OSStatus ATSUMatchFontsToText(ATSUTextLayout, UniCharArrayOffset start, UniCharCount length, ATSUFontID *font,
// UniCharArrayOffset *changedOffset, UniCharCount *changedLength): the host's text system finds a font for every
// character itself when the layout is drawn, so no run needs another font: noErr, nothing changed.
B32_THUNK(_ATSUMatchFontsToText) {
    c.args.ptr();
    uint32_t start = c.args.u32(), length = c.args.u32();
    GuestAddr font = c.args.ptr(), offset = c.args.ptr(), changed = c.args.ptr();
    if (font) c.mem.write<uint32_t>(font, 0);
    if (offset) c.mem.write<uint32_t>(offset, start + length);
    if (changed) c.mem.write<uint32_t>(changed, 0);
    c.ret(0);
}
B32_THUNK(_ATSUGetRunStyle) {
    uint32_t handle = c.args.u32(), offset = c.args.u32();
    GuestAddr styleOut = c.args.ptr(), startOut = c.args.ptr(), lengthOut = c.args.ptr();
    std::lock_guard guard(atsuiLock);
    auto it = layouts.find(handle);
    if (it == layouts.end()) return c.ret(uint32_t(kInvalidLayoutStatus));
    Layout &layout = it->second;
    uint32_t end = layout.offset + layout.length;
    if (layout.runs.empty()) {
        uint32_t style = nextStyle++;
        styles[style] = TextStyle();
        layout.runs.push_back({layout.offset, layout.length, style, true});
    }
    const Run *found = &layout.runs.front();
    for (const Run &run : layout.runs) {
        uint32_t runEnd = run.toEnd ? std::max(end, run.offset + 1) : run.offset + run.length;
        if (offset >= run.offset && offset < runEnd) found = &run;
    }
    uint32_t runEnd = found->toEnd ? std::max(end, found->offset) : found->offset + found->length;
    if (styleOut) c.mem.write<uint32_t>(styleOut, found->style);
    if (startOut) c.mem.write<uint32_t>(startOut, found->offset);
    if (lengthOut) c.mem.write<uint32_t>(lengthOut, runEnd - found->offset);
    c.ret(kNoErr);
}
// OSStatus ATSUOffsetToPosition(ATSUTextLayout, UniCharArrayOffset, Boolean leading, ATSUCaret *main,
// ATSUCaret *second, Boolean *split): the caret before the character, from the line's start, as CoreText places it.
// ATSUCaret is fX, fY, fDeltaX, fDeltaY (Fixed): the caret's two ends, here from the baseline (0) up the line's
// ascent (negative y, QuickDraw's way down). One caret, never split.
B32_THUNK(_ATSUOffsetToPosition) {
    uint32_t handle = c.args.u32(), offset = c.args.u32();
    c.args.u32();
    GuestAddr mainOut = c.args.ptr(), secondOut = c.args.ptr(), splitOut = c.args.ptr();
    std::lock_guard guard(atsuiLock);
    auto it = layouts.find(handle);
    if (it == layouts.end()) return c.ret(uint32_t(kInvalidLayoutStatus));
    uint32_t start = 0;
    CTLineRef line = copyLine(c, it->second, kFromTextBeginning, kToTextEnd, &start);
    CGFloat ascent = 0;
    CTLineGetTypographicBounds(line, &ascent, nullptr, nullptr);
    // A layout with no text has its style's height: the caret of an empty REALbasic field was a dot (Brain Tease II).
    if (ascent <= 0 && !it->second.runs.empty())
        if (auto s = styles.find(it->second.runs.front().style); s != styles.end()) {
            CTFontRef font = copyStyleFont(s->second);
            ascent = CTFontGetAscent(font);
            CFRelease(font);
        }
    double x = CTLineGetOffsetForStringIndex(line, CFIndex(offset >= start ? offset - start : 0), nullptr);
    CFRelease(line);
    int32_t caret[4] = {int32_t(std::lround(x * 65536)), 0, int32_t(std::lround(x * 65536)), int32_t(std::lround(-ascent * 65536))};
    for (GuestAddr out : {mainOut, secondOut})
        if (out) for (uint32_t i = 0; i < 4; i++) c.mem.write<int32_t>(out + i * 4, caret[i]);
    if (splitOut) c.mem.write<uint8_t>(splitOut, 0);
    c.ret(kNoErr);
}
// OSStatus ATSUPositionToOffset(ATSUTextLayout, ATSUTextMeasurement x, ATSUTextMeasurement y (Fixed, from the line's
// start), UniCharArrayOffset *ioPrimaryOffset, Boolean *oIsLeading, UniCharArrayOffset *oSecondaryOffset): the offset
// nearest the point along the line, as CoreText gives it (CTLineGetStringIndexForPosition), the inverse of
// ATSUOffsetToPosition above; leading, and the secondary offset the same (Real Studio's text fields: SquareBid).
B32_THUNK(_ATSUPositionToOffset) {
    uint32_t handle = c.args.u32();
    int32_t x = c.args.i32();
    c.args.i32();
    GuestAddr primaryOut = c.args.ptr(), leadingOut = c.args.ptr(), secondaryOut = c.args.ptr();
    std::lock_guard guard(atsuiLock);
    auto it = layouts.find(handle);
    if (it == layouts.end()) return c.ret(uint32_t(kInvalidLayoutStatus));
    uint32_t start = 0;
    CTLineRef line = copyLine(c, it->second, kFromTextBeginning, kToTextEnd, &start);
    CFIndex index = CTLineGetStringIndexForPosition(line, CGPointMake(x / 65536.0, 0));
    CFRelease(line);
    uint32_t offset = start + uint32_t(index == kCFNotFound || index < 0 ? 0 : index);
    if (primaryOut) c.mem.write<uint32_t>(primaryOut, offset);
    if (secondaryOut) c.mem.write<uint32_t>(secondaryOut, offset);
    if (leadingOut) c.mem.write<uint8_t>(leadingOut, 1);
    c.ret(kNoErr);
}
// OSStatus ATSUGetLineControl(ATSUTextLayout, UniCharArrayOffset, ATSUAttributeTag, ByteCount, void *value,
// ByteCount *actual): the line's ascent (8) and descent (9), as Fixed, from its first run's font.
// OSStatus ATSUSetTabArray(ATSUTextLayout, const ATSUTab[], ItemCount): tab stops aren't used in drawing here; the
// layout is checked and the call succeeds.
B32_THUNK(_ATSUSetTabArray) {
    uint32_t handle = c.args.u32();
    std::lock_guard guard(atsuiLock);
    c.ret(layouts.count(handle) ? uint32_t(kNoErr) : uint32_t(kInvalidLayoutStatus));
}
// OSStatus ATSUBreakLine(ATSUTextLayout, UniCharArrayOffset lineStart, ATSUTextMeasurement width (Fixed),
// Boolean useAsSoftLineBreak, UniCharArrayOffset *lineBreak): where CoreText would end a line of that width starting
// there (CTTypesetterSuggestLineBreak, at a word's end where it can).
namespace {
// Where the line that starts at lineStart ends for a width (Fixed), as the text's offset; the end of the layout's
// text when the rest fits.
uint32_t lineBreak(Call &c, const Layout &layout, uint32_t lineStart, uint32_t width) {
    uint32_t start = 0;
    NSAttributedString *text = layoutText(c, layout, lineStart, kToTextEnd, &start);
    CFIndex count = 0;
    if (text.length) {
        CTTypesetterRef setter = CTTypesetterCreateWithAttributedString((CFAttributedStringRef)text);
        count = CTTypesetterSuggestLineBreak(setter, 0, std::max(fixed(width), 1.0));
        CFRelease(setter);
    }
    return start + uint32_t(count);
}
// Whether a line that ends at an offset ends inside a word, for want of width: the break is made all the same, and ATSUBreakLine's result is
// kATSULineBreakInWord. Panorama Maker 5 starts its messages with a narrow box and widens it to the longest word on that result.
constexpr int32_t kLineBreakInWord = -8808;
bool breaksWord(Call &c, const Layout &layout, uint32_t lineStart, uint32_t at) {
    uint32_t start = 0;
    NSString *text = layoutText(c, layout, lineStart, kToTextEnd, &start).string;
    if (at <= start || at - start >= text.length) return false;
    CFStringTokenizerRef tokens = CFStringTokenizerCreate(nullptr, (CFStringRef)text, CFRangeMake(0, CFIndex(text.length)), kCFStringTokenizerUnitLineBreak, nullptr);
    const bool inside = CFStringTokenizerGoToTokenAtIndex(tokens, at - start) != kCFStringTokenizerTokenNone &&
                        CFStringTokenizerGetCurrentTokenRange(tokens).location != CFIndex(at - start);
    CFRelease(tokens);
    return inside;
}
// A range's first offset and its end, the constants for the whole text resolved.
std::pair<uint32_t, uint32_t> textRange(const Layout &layout, uint32_t start, uint32_t length) {
    uint32_t end = layout.offset + layout.length;
    uint32_t first = start == kFromTextBeginning ? layout.offset : std::clamp(start, layout.offset, end);
    uint32_t last = length == kToTextEnd ? end : std::min(end, first + length);
    return {first, last};
}
}  // namespace
// OSStatus ATSUBreakLine(ATSUTextLayout, UniCharArrayOffset lineStart, ATSUTextMeasurement width, Boolean
// useAsSoftLineBreak, UniCharArrayOffset *lineBreak): a break before the end of the text is kept as a soft
// break when asked.
B32_THUNK(_ATSUBreakLine) {
    uint32_t handle = c.args.u32(), lineStart = c.args.u32(), width = c.args.u32();
    bool keep = c.args.u32() & 0xff;
    GuestAddr out = c.args.ptr();
    std::lock_guard guard(atsuiLock);
    auto it = layouts.find(handle);
    if (it == layouts.end()) return c.ret(uint32_t(kInvalidLayoutStatus));
    Layout &layout = it->second;
    uint32_t at = lineBreak(c, layout, lineStart, width);
    if (keep && at < layout.offset + layout.length) layout.softBreaks.insert(at);
    if (out) c.mem.write<uint32_t>(out, at);
    c.ret(at < layout.offset + layout.length && breaksWord(c, layout, lineStart, at) ? uint32_t(kLineBreakInWord) : uint32_t(kNoErr));
}
// The soft breaks (10.4u ATSUnicodeDrawing.h): ATSUBatchBreakLines(layout, start, length, ATSUTextMeasurement
// width, ItemCount *count) breaks the range into lines of that width and keeps the breaks; ATSUSetSoftLineBreak
// (layout, offset), ATSUClearSoftLineBreaks(layout, start, length), and ATSUGetSoftLineBreaks(layout, start,
// length, ItemCount maximum, UniCharArrayOffset breaks[], ItemCount *count), which gives the count with no array.
B32_THUNK(_ATSUBatchBreakLines) {
    uint32_t handle = c.args.u32(), start = c.args.u32(), length = c.args.u32(), width = c.args.u32();
    GuestAddr countOut = c.args.ptr();
    std::lock_guard guard(atsuiLock);
    auto it = layouts.find(handle);
    if (it == layouts.end()) return c.ret(uint32_t(kInvalidLayoutStatus));
    Layout &layout = it->second;
    auto [first, last] = textRange(layout, start, length);
    uint32_t count = 0;
    for (uint32_t at = first; at < last;) {
        uint32_t next = lineBreak(c, layout, at, width);
        if (next <= at) next = at + 1;
        if (next >= last) break;
        layout.softBreaks.insert(next);
        count++;
        at = next;
    }
    if (countOut) c.mem.write<uint32_t>(countOut, count);
    c.ret(uint32_t(kNoErr));
}
B32_THUNK(_ATSUSetSoftLineBreak) {
    uint32_t handle = c.args.u32(), at = c.args.u32();
    std::lock_guard guard(atsuiLock);
    auto it = layouts.find(handle);
    if (it == layouts.end()) return c.ret(uint32_t(kInvalidLayoutStatus));
    it->second.softBreaks.insert(at);
    c.ret(uint32_t(kNoErr));
}
B32_THUNK(_ATSUClearSoftLineBreaks) {
    uint32_t handle = c.args.u32(), start = c.args.u32(), length = c.args.u32();
    std::lock_guard guard(atsuiLock);
    auto it = layouts.find(handle);
    if (it == layouts.end()) return c.ret(uint32_t(kInvalidLayoutStatus));
    Layout &layout = it->second;
    auto [first, last] = textRange(layout, start, length);
    layout.softBreaks.erase(layout.softBreaks.lower_bound(first), layout.softBreaks.upper_bound(last));
    c.ret(uint32_t(kNoErr));
}
B32_THUNK(_ATSUGetSoftLineBreaks) {
    uint32_t handle = c.args.u32(), start = c.args.u32(), length = c.args.u32(), maximum = c.args.u32();
    GuestAddr out = c.args.ptr(), countOut = c.args.ptr();
    std::lock_guard guard(atsuiLock);
    auto it = layouts.find(handle);
    if (it == layouts.end()) return c.ret(uint32_t(kInvalidLayoutStatus));
    Layout &layout = it->second;
    auto [first, last] = textRange(layout, start, length);
    uint32_t count = 0;
    for (auto b = layout.softBreaks.lower_bound(first); b != layout.softBreaks.end() && *b <= last; ++b, count++)
        if (out && count < maximum) c.mem.write<uint32_t>(out + count * 4, *b);
    if (countOut) c.mem.write<uint32_t>(countOut, out ? std::min(count, maximum) : count);
    c.ret(uint32_t(kNoErr));
}
// OSStatus ATSUTextInserted(ATSUTextLayout, UniCharArrayOffset, UniCharCount): the layout's text is that much longer,
// and so is the style run containing the insertion point, the first of two when it is between them
// (ATSUnicodeObjects.h); the runs and soft breaks after it move along. REALbasic's text field sets its style once and
// reports each typed character, which was drawn black on its black background (Atomic Combat).
B32_THUNK(_ATSUTextInserted) {
    uint32_t handle = c.args.u32(), at = c.args.u32(), count = c.args.u32();
    std::lock_guard guard(atsuiLock);
    auto it = layouts.find(handle);
    if (it == layouts.end()) return c.ret(uint32_t(kInvalidLayoutStatus));
    Layout &layout = it->second;
    if (at == kFromTextBeginning) at = layout.offset;
    auto endOf = [&](const Run &r) { return r.toEnd ? std::max(r.offset, layout.offset + layout.length) : r.offset + r.length; };
    bool follows = std::any_of(layout.runs.begin(), layout.runs.end(), [&](const Run &r) { return r.offset < at && at <= endOf(r); });
    for (Run &r : layout.runs) {
        if (r.offset > at || (r.offset == at && follows)) r.offset += count;
        else if (at <= endOf(r)) r.length += count;
    }
    std::set<uint32_t> breaks;
    for (uint32_t b : layout.softBreaks) breaks.insert(b > at ? b + count : b);
    layout.softBreaks = std::move(breaks);
    layout.length += count;
    c.ret(uint32_t(kNoErr));
}
// OSStatus ATSUTextDeleted(ATSUTextLayout, UniCharArrayOffset start, UniCharCount length): the text's length shrinks
// by the count, as ATSUTextInserted grows it (Spell-O-Gram, TickerType). The runs over the deleted text shrink with it,
// one it covers whole goes, and so do the soft breaks inside it.
B32_THUNK(_ATSUTextDeleted) {
    uint32_t handle = c.args.u32(), at = c.args.u32(), count = c.args.u32();
    std::lock_guard guard(atsuiLock);
    auto it = layouts.find(handle);
    if (it == layouts.end()) return c.ret(uint32_t(kInvalidLayoutStatus));
    Layout &layout = it->second;
    uint32_t end = layout.offset + layout.length;
    if (at == kFromTextBeginning) at = layout.offset;
    at = std::min(at, end);
    count = std::min(count, end - at);  // kATSUToTextEnd too
    uint32_t stop = at + count;
    auto moved = [&](uint32_t place) { return place <= at ? place : place >= stop ? place - count : at; };
    const Run last = layout.runs.empty() ? Run{} : layout.runs.back();
    std::erase_if(layout.runs, [&](const Run &r) {
        return count && !r.toEnd && r.length && r.offset >= at && r.offset + r.length <= stop;
    });
    // With all of the text gone its style stays, for the characters typed next (Brain Tease II's fields became 12 points).
    if (layout.runs.empty() && last.length) layout.runs.push_back({at, 0, last.style, false});
    for (Run &r : layout.runs) {
        uint32_t first = moved(r.offset);
        r.length = moved(r.offset + r.length) - first, r.offset = first;
    }
    std::set<uint32_t> breaks;
    for (uint32_t b : layout.softBreaks)
        if (b <= at || b >= stop) breaks.insert(moved(b));
    layout.softBreaks = std::move(breaks);
    layout.length -= count;
    c.ret(uint32_t(kNoErr));
}
// OSStatus ATSUSetFontFallbacks(ItemCount, const ATSUFontID[], ATSUFontFallbackMethod): CoreText's own fallbacks are
// used; accepted.
B32_THUNK(_ATSUSetFontFallbacks) { c.ret(uint32_t(kNoErr)); }
// OSStatus ATSUTextMoved(ATSUTextLayout, ConstUniCharArrayPtr newLocation): the same text, now at another address.
B32_THUNK(_ATSUTextMoved) {
    uint32_t handle = c.args.u32();
    GuestAddr text = c.args.ptr();
    std::lock_guard guard(atsuiLock);
    auto it = layouts.find(handle);
    if (it == layouts.end()) return c.ret(uint32_t(kInvalidLayoutStatus));
    it->second.text = text;
    c.ret(uint32_t(kNoErr));
}
// OSStatus ATSUSetLineControls(ATSUTextLayout, UniCharArrayOffset lineStart, ItemCount, const ATSUAttributeTag[],
// const ByteCount[], const ATSUAttributeValuePtr[]): a line's controls aren't kept apart from the layout's here; the
// layout is checked and the call succeeds.
B32_THUNK(_ATSUSetLineControls) {
    uint32_t handle = c.args.u32();
    std::lock_guard guard(atsuiLock);
    c.ret(layouts.count(handle) ? uint32_t(kNoErr) : uint32_t(kInvalidLayoutStatus));
}
B32_THUNK(_ATSUGetLineControl) {
    uint32_t handle = c.args.u32();
    c.args.u32();
    uint32_t tag = c.args.u32(), size = c.args.u32();
    GuestAddr value = c.args.ptr(), actual = c.args.ptr();
    std::lock_guard guard(atsuiLock);
    auto it = layouts.find(handle);
    if (it == layouts.end()) {
        c.ret(uint32_t(kInvalidLayoutStatus));
        return;
    }
    if ((tag != 8 && tag != 9) || size < 4 || !value) {
        c.ret(uint32_t(-8801));  // kATSUNotSetErr (MacErrors.h; it was given as -8794, kATSUFontsNotMatched)
        return;
    }
    TextStyle style;
    if (!it->second.runs.empty())
        if (auto s = styles.find(it->second.runs.front().style); s != styles.end()) style = s->second;
    CTFontRef font = copyStyleFont(style);
    double metric = tag == 8 ? CTFontGetAscent(font) : CTFontGetDescent(font);
    CFRelease(font);
    c.mem.write<int32_t>(value, int32_t(std::lround(metric * 65536)));
    if (actual) c.mem.write<uint32_t>(actual, 4);
    c.ret(kNoErr);
}
// OSStatus ATSUFindFontFromName(const void *name, ByteCount length, FontNameCode, FontPlatformCode, FontScriptCode,
// FontLanguageCode, ATSUFontID *): by full, PostScript or family name, as ATSFontFindFromName.
B32_THUNK(_ATSUFindFontFromName) {
    GuestAddr name = c.args.ptr();
    uint32_t length = c.args.u32();
    for (int i = 0; i < 4; i++) c.args.u32();
    GuestAddr out = c.args.ptr();
    NSString *text = name ? [[[NSString alloc] initWithBytes:c.mem.ptr<char>(name) length:length encoding:NSMacOSRomanStringEncoding] autorelease] : nil;
    uint32_t font = 0;
    if (text.length) {
        std::lock_guard fontsGuard(fontsLock);
        font = findFont(text);
    }
    if (out) c.mem.write<uint32_t>(out, font);
    c.ret(font ? kNoErr : uint32_t(kInvalidFontStatus));
}

// OSStatus ATSUFontIDtoFOND(ATSUFontID, short *family, Style *style): the face's QuickDraw family and the style bits
// (bold 1, italic 2) it has itself.
B32_THUNK(_ATSUFontIDtoFOND) {
    uint32_t id = c.args.u32();
    GuestAddr family = c.args.ptr(), style = c.args.ptr();
    std::lock_guard guard(fontsLock);
    const Font *f = fontOf(id);
    if (!f) return c.ret(uint32_t(kInvalidFontStatus));
    if (family) c.mem.write<int16_t>(family, int16_t(f->familyID));
    if (style) c.mem.write<uint8_t>(style, uint8_t((f->bold ? 1 : 0) | (f->italic ? 2 : 0)));
    c.ret(kNoErr);
}
// OSStatus ATSUFONDtoFontID(short family, Style, ATSUFontID *): the family's face closest to the style; the system
// and application fonts (0, 1) by their families' names.
uint32_t b32::appkit::atsuFontOfFamily(int16_t family, int16_t style) {
    std::lock_guard guard(fontsLock);
    if (isFamily(uint32_t(family))) return familyFace(uint32_t(family), style, nullptr);
    if (family == 0 || family == 1) {
        uint32_t f = findFamily(@(b32::appkit::quickDrawFamilyName(family).c_str()));
        if (f) return familyFace(f, style, nullptr);
    }
    return 0;
}
// CTFontRef CTFontCreateWithQuickdrawInstance(ConstStr255Param name, SInt16 identifier, UInt8 style, CGFloat size): the family by its name, or by its number with none (Beyond
// Compare's text).
B32_THUNK(_CTFontCreateWithQuickdrawInstance) {
    const GuestAddr name = c.args.ptr();
    int16_t family = int16_t(c.args.u32());
    const uint8_t style = uint8_t(c.args.u32());
    const float asked = c.args.f32();
    const double size = asked > 0 ? asked : 12;
    if (name && c.mem.read<uint8_t>(name)) {
        const std::string text(c.mem.ptr<char>(name + 1), c.mem.read<uint8_t>(name));
        family = int16_t(b32::appkit::quickDrawFamilyNumber(text.c_str()));
    }
    CTFontRef font = b32::appkit::copyQuickDrawFont(family, int16_t(std::lround(size)), style);
    if (font && std::fabs(CTFontGetSize(font) - size) > 0.01) {
        CTFontRef sized = CTFontCreateCopyWithAttributes(font, size, nullptr, nullptr);
        CFRelease(font);
        font = sized;
    }
    c.ret(font ? c.rt.bridge().toGuest((id)font) : 0);
}
B32_THUNK(_ATSUFONDtoFontID) {
    int16_t family = int16_t(c.args.u32());
    int16_t style = int16_t(c.args.u32() & 0xff);
    GuestAddr out = c.args.ptr();
    uint32_t id = b32::appkit::atsuFontOfFamily(family, style);
    if (out) c.mem.write<uint32_t>(out, id);
    c.ret(id ? kNoErr : uint32_t(kInvalidFontStatus));
}
// OSStatus ATSUFindFontName(ATSUFontID, FontNameCode, FontPlatformCode, FontScriptCode, FontLanguageCode,
//                           ByteCount maximum, Ptr name, ByteCount *length, ItemCount *index): the face's family (1),
// style (2), full (4) or PostScript (6) name; UTF-16 big-endian for the Unicode platform (0), else Mac Roman.
B32_THUNK(_ATSUFindFontName) {
    uint32_t id = c.args.u32(), code = c.args.u32(), platform = c.args.u32();
    c.args.u32();
    c.args.u32();
    uint32_t maximum = c.args.u32();
    GuestAddr out = c.args.ptr(), length = c.args.ptr(), index = c.args.ptr();
    NSString *name = nil;
    {
        std::lock_guard guard(fontsLock);
        const Font *f = fontOf(id);
        if (!f) return c.ret(uint32_t(kInvalidFontStatus));
        if (code == 1) name = @(f->family.c_str());
        else if (code == 4) name = @(f->full.c_str());
        else if (code == 6) name = @(f->postScript.c_str());
        else if (code == 2) name = [(NSString *)CTFontDescriptorCopyAttribute(f->descriptor, kCTFontStyleNameAttribute) autorelease];
    }
    constexpr int32_t kATSUNoFontNameErr = -8905;
    if (!name) return c.ret(uint32_t(kATSUNoFontNameErr));
    NSData *bytes = platform == 0 ? [name dataUsingEncoding:NSUTF16BigEndianStringEncoding]
                                  : [name dataUsingEncoding:NSMacOSRomanStringEncoding allowLossyConversion:YES];
    if (out && maximum) c.mem.copyIn(out, bytes.bytes, std::min<size_t>(bytes.length, maximum));
    if (length) c.mem.write<uint32_t>(length, uint32_t(bytes.length));
    if (index) c.mem.write<uint32_t>(index, 0);
    c.ret(kNoErr);
}

// OSStatus ATSUGetIndFontName(ATSUFontID, ItemCount index, ByteCount maximum, Ptr name, ByteCount *length,
//                             FontNameCode *, FontPlatformCode *, FontScriptCode *, FontLanguageCode *): record index
// of the face's 'name' table, its bytes as stored (encoded for its platform) and its name ID, platform, encoding and
// language (Angband reads record 6 of its text font for the font's name).
B32_THUNK(_ATSUGetIndFontName) {
    uint32_t id = c.args.u32(), index = c.args.u32(), maximum = c.args.u32();
    GuestAddr out = c.args.ptr(), length = c.args.ptr();
    GuestAddr fields[4] = {c.args.ptr(), c.args.ptr(), c.args.ptr(), c.args.ptr()};
    CFDataRef table = nullptr;
    {
        std::lock_guard guard(fontsLock);
        if (!fontOf(id)) return c.ret(uint32_t(kInvalidFontStatus));
        CTFontRef face = copyFace(id, 12, false);
        table = CTFontCopyTable(face, kCTFontTableName, kCTFontTableOptionNoOptions);
        CFRelease(face);
    }
    constexpr int32_t kATSUNoFontNameErr = -8905;
    const uint8_t *t = table ? CFDataGetBytePtr(table) : nullptr;
    size_t size = table ? CFDataGetLength(table) : 0;
    auto be16 = [&](size_t at) { return at + 2 <= size ? uint32_t(t[at] << 8 | t[at + 1]) : 0u; };
    uint32_t count = be16(2), strings = be16(4);
    size_t record = 6 + size_t(index) * 12;
    if (index >= count || record + 12 > size) {
        if (table) CFRelease(table);
        return c.ret(uint32_t(kATSUNoFontNameErr));
    }
    uint32_t platform = be16(record), encoding = be16(record + 2), language = be16(record + 4), code = be16(record + 6);
    size_t bytes = be16(record + 8), at = strings + be16(record + 10);
    if (at + bytes > size) bytes = at < size ? size - at : 0;
    if (out && maximum) c.mem.copyIn(out, t + at, std::min<size_t>(bytes, maximum));
    if (length) c.mem.write<uint32_t>(length, uint32_t(bytes));
    uint32_t values[4] = {code, platform, encoding, language};
    for (int i = 0; i < 4; i++)
        if (fields[i]) c.mem.write<uint32_t>(fields[i], values[i]);
    CFRelease(table);
    c.ret(kNoErr);
}

// A layout's kATSULayoutOperationOverrideTag callback for the post-layout adjustment (0x20, ATSUnicodeTypes.h), as
// ATSUI calls it while it lays the text out: (selector, line, the layout's refcon, NULL, status *), the line being
// the layout here (ATSUDirectGetLayoutDataArrayPtrFromLineRef). Qt 4 reads every string's glyphs and advances there,
// finding its own record through the refcon, and measured the same text again and again while no call came
// (QtMutatris); pyglet reads the advance (gw0rp).
namespace {
void runPostLayout(Call &c, uint32_t handle) {
    GuestAddr upp = 0;
    uint32_t selector = 0, refCon = 0;
    {
        std::lock_guard guard(atsuiLock);
        auto it = layouts.find(handle);
        if (it == layouts.end()) return;
        upp = it->second.overrideUPP;
        selector = it->second.overrideSelector;
        refCon = it->second.refCon;
    }
    if (!upp || !(selector & 0x20)) return;
    GuestAddr status = c.heap.calloc(1, 4);
    c.cpu.call(upp, {0x20u, handle, refCon, 0u, status});
    c.heap.free(status);
}
}  // namespace
// OSStatus ATSUMeasureTextImage(ATSUTextLayout, UniCharArrayOffset, UniCharCount, ATSUTextMeasurement x,
//                               ATSUTextMeasurement y, Rect *): the ink's bounds drawn at (x, y), in QuickDraw's
// coordinates (down from the top), rounded out to whole pixels. Nothing to ink is an empty rect.
B32_THUNK(_ATSUMeasureTextImage) {
    uint32_t handle = c.args.u32(), offset = c.args.u32(), length = c.args.u32();
    double x = fixed(c.args.u32()), y = fixed(c.args.u32());
    GuestAddr out = c.args.ptr();
    runPostLayout(c, handle);
    std::lock_guard guard(atsuiLock);
    auto it = layouts.find(handle);
    if (it == layouts.end()) {
        c.ret(uint32_t(kInvalidLayoutStatus));
        return;
    }
    CTLineRef line = copyLine(c, it->second, offset, length);
    CGRect ink = CTLineGetBoundsWithOptions(line, kCTLineBoundsUseGlyphPathBounds);
    CFRelease(line);
    int16_t rect[4] = {0, 0, 0, 0};
    if (!CGRectIsEmpty(ink) && !CGRectIsNull(ink)) {
        rect[0] = int16_t(std::floor(y - CGRectGetMaxY(ink)));
        rect[1] = int16_t(std::floor(x + CGRectGetMinX(ink)));
        rect[2] = int16_t(std::ceil(y - CGRectGetMinY(ink)));
        rect[3] = int16_t(std::ceil(x + CGRectGetMaxX(ink)));
    }
    if (out) c.mem.writeArray<int16_t>(out, rect, 4);
    c.ret(kNoErr);
}

// OSStatus ATSUDirectGetLayoutDataArrayPtrFromTextLayout(ATSUTextLayout, UniCharArrayOffset line,
//     ATSUDirectDataSelector, void **data, ItemCount *count): the deltas and style indexes (selectors 0 to 3, all 0)
// and the glyph records (selector 100), one an
// ATSLayoutRecord of 14 bytes (glyph 0, flags 2, the character's byte offset in the line 6, the glyph's
// position as a Fixed 10), and a terminator after the last. The array is the layout's until it is laid out
// again.
namespace {
void layoutRecords(Call &c, uint32_t handle, uint32_t lineOffset, uint32_t selector, GuestAddr dataOut, GuestAddr countOut);
}
B32_THUNK(_ATSUDirectGetLayoutDataArrayPtrFromTextLayout) {
    uint32_t handle = c.args.u32(), lineOffset = c.args.u32(), selector = c.args.u32();
    GuestAddr dataOut = c.args.ptr(), countOut = c.args.ptr();
    layoutRecords(c, handle, lineOffset, selector, dataOut, countOut);
}
// OSStatus ATSUDirectGetLayoutDataArrayPtrFromLineRef(ATSULineRef, ATSUDirectDataSelector, Boolean create,
// void **data, ItemCount *count): inside a layout operation callback, where the line is the layout's whole text
// (the line reference handed to the callback is the layout here).
B32_THUNK(_ATSUDirectGetLayoutDataArrayPtrFromLineRef) {
    uint32_t handle = c.args.u32(), selector = c.args.u32();
    c.args.u32();
    GuestAddr dataOut = c.args.ptr(), countOut = c.args.ptr();
    layoutRecords(c, handle, kFromTextBeginning, selector, dataOut, countOut);
}
namespace {
void layoutRecords(Call &c, uint32_t handle, uint32_t lineOffset, uint32_t selector, GuestAddr dataOut, GuestAddr countOut) {
    // ATSLayoutRecord is packed to 2 bytes (ATSLayoutTypes.h, #pragma pack(push, 2)): 14 bytes, with the flags at
    // 2, the offset at 6 and the position at 10 (pyglet reads the last one's position as the advance: gw0rp).
    constexpr uint32_t kLayoutRecords = 100, kRecordSize = 14, kTerminator = 0x00080000, kWhiteSpace = 0x00040000;
    std::lock_guard guard(atsuiLock);
    auto it = layouts.find(handle);
    if (it == layouts.end()) {
        c.ret(uint32_t(kInvalidLayoutStatus));
        return;
    }
    if (selector != kLayoutRecords && selector > 3) {
        if (dataOut) c.mem.write<uint32_t>(dataOut, 0);
        if (countOut) c.mem.write<uint32_t>(countOut, 0);
        c.ret(uint32_t(kParamErr));
        return;
    }
    Layout &layout = it->second;
    uint32_t start = 0;
    CTLineRef line = copyLine(c, layout, lineOffset, kToTextEnd, &start);
    struct Record {
        uint16_t glyph;
        uint32_t flags, offset;
        int32_t position;
    };
    std::vector<Record> records;
    std::vector<uint16_t> chars = layout.text ? c.mem.readArray<uint16_t>(layout.text + start * 2, layout.offset + layout.length - start) : std::vector<uint16_t>();
    for (id runObject in (NSArray *)CTLineGetGlyphRuns(line)) {
        CTRunRef run = (CTRunRef)runObject;
        CFIndex count = CTRunGetGlyphCount(run);
        size_t n = size_t(count);
        std::vector<CGGlyph> glyphs(n);
        std::vector<CGPoint> positions(n);
        std::vector<CFIndex> indices(n);
        CTRunGetGlyphs(run, CFRangeMake(0, 0), glyphs.data());
        CTRunGetPositions(run, CFRangeMake(0, 0), positions.data());
        CTRunGetStringIndices(run, CFRangeMake(0, 0), indices.data());
        for (CFIndex i = 0; i < count; i++) {
            size_t index = size_t(indices[size_t(i)]);
            bool space = index < chars.size() && (chars[index] == ' ' || chars[index] == '\t' || chars[index] == 0xA0);
            records.push_back({glyphs[size_t(i)], space ? kWhiteSpace : 0, uint32_t(index * 2), int32_t(std::lround(positions[size_t(i)].x * 65536))});
        }
    }
    double width = CTLineGetTypographicBounds(line, nullptr, nullptr, nullptr);
    // ATSUI had a record for each character: the later characters of a ligature have the deleted glyph, 0xFFFF, where the
    // ligature ends. Qt 4 sets a character's place in its glyphs from these records, and read one it had not set after an
    // "fi" (HappyBirthday's list of people). A surrogate pair has one record.
    std::vector<uint8_t> covered(chars.size());
    for (const Record &r : records)
        if (r.offset / 2 < covered.size()) covered[r.offset / 2] = 1;
    for (size_t k = 1; k < chars.size(); k++) {
        if (covered[k] || (chars[k] >= 0xDC00 && chars[k] < 0xE000)) continue;
        size_t owner = records.size();
        for (size_t r = 0; r < records.size(); r++)
            if (records[r].offset / 2 < k && (owner == records.size() || records[r].offset >= records[owner].offset)) owner = r;
        if (owner == records.size()) continue;
        const int32_t end = owner + 1 < records.size() ? records[owner + 1].position : int32_t(std::lround(width * 65536));
        records.insert(records.begin() + long(owner) + 1, {0xFFFF, 0, uint32_t(k * 2), end});
        covered[k] = 1;
    }
    CFRelease(line);
    records.push_back({0xFFFF, kTerminator, uint32_t(chars.size() * 2), int32_t(std::lround(width * 65536))});
    if (selector <= 3) {
        // The advance and baseline deltas (Fixed), the device deltas (SInt16) and the style indexes (UInt16), one a
        // record: all 0, as nothing is moved off its position and every glyph is drawn in its run's style. Qt 4 asks
        // for the baseline deltas with create set, and filled in no glyphs when refused (Kakuro Nichiyou).
        uint32_t size = (selector <= 1 ? 4 : 2) * uint32_t(records.size());
        if (size > layout.deltaCapacity[selector]) {
            if (layout.deltas[selector]) c.heap.free(layout.deltas[selector]);
            layout.deltas[selector] = c.heap.calloc(1, size);
            layout.deltaCapacity[selector] = size;
        }
        for (uint32_t i = 0; i < size; i++) c.mem.write<uint8_t>(layout.deltas[selector] + i, 0);
        if (dataOut) c.mem.write<uint32_t>(dataOut, layout.deltas[selector]);
        if (countOut) c.mem.write<uint32_t>(countOut, uint32_t(records.size()));
        c.ret(kNoErr);
        return;
    }
    uint32_t bytes = uint32_t(records.size()) * kRecordSize;
    if (bytes > layout.recordCapacity) {
        if (layout.records) c.heap.free(layout.records);
        layout.records = c.heap.calloc(1, bytes);
        layout.recordCapacity = bytes;
    }
    for (size_t i = 0; i < records.size(); i++) {
        GuestAddr r = layout.records + uint32_t(i) * kRecordSize;
        c.mem.write<uint16_t>(r, records[i].glyph);
        c.mem.write<uint32_t>(r + 2, records[i].flags);
        c.mem.write<uint32_t>(r + 6, records[i].offset);
        c.mem.write<int32_t>(r + 10, records[i].position);
    }
    if (dataOut) c.mem.write<uint32_t>(dataOut, layout.records);
    if (countOut) c.mem.write<uint32_t>(countOut, uint32_t(records.size()));
    c.ret(kNoErr);
}
}  // namespace
// OSStatus ATSUGetGlyphInfo(ATSUTextLayout, UniCharArrayOffset, UniCharCount, ByteCount *size, ATSUGlyphInfoArray *): the glyphs of a line, or with no array only its size.
// ATSUGlyphInfoArray: the layout 0, the count 4, then 28 bytes a glyph: the glyph 0, layoutFlags 4, charIndex 8, style 12, deltaY 16, idealX 20, screenX 24 and caretX 26
// (ATSUnicodeGlyphs.h). Boris RED draws its labels from it.
B32_THUNK(_ATSUGetGlyphInfo) {
    const uint32_t handle = c.args.u32(), offset = c.args.u32(), length = c.args.u32();
    const GuestAddr sizeAt = c.args.ptr(), out = c.args.ptr();
    std::lock_guard guard(atsuiLock);
    auto it = layouts.find(handle);
    if (it == layouts.end()) return c.ret(uint32_t(kInvalidLayoutStatus));
    if (!sizeAt) return c.ret(uint32_t(kParamErr));
    Layout &layout = it->second;
    uint32_t start = 0;
    CTLineRef line = copyLine(c, layout, offset, length, &start);
    struct Glyph {
        uint16_t glyph;
        uint32_t index;
        double x;
    };
    std::vector<Glyph> all;
    for (id runObject in (NSArray *)CTLineGetGlyphRuns(line)) {
        CTRunRef run = (CTRunRef)runObject;
        const size_t n = size_t(CTRunGetGlyphCount(run));
        std::vector<CGGlyph> glyphs(n);
        std::vector<CGPoint> positions(n);
        std::vector<CFIndex> indices(n);
        CTRunGetGlyphs(run, CFRangeMake(0, 0), glyphs.data());
        CTRunGetPositions(run, CFRangeMake(0, 0), positions.data());
        CTRunGetStringIndices(run, CFRangeMake(0, 0), indices.data());
        for (size_t i = 0; i < n; i++) all.push_back({glyphs[i], start + uint32_t(indices[i]), positions[i].x});
    }
    CFRelease(line);
    const uint32_t bytes = 8 + 28 * uint32_t(all.size()), room = c.mem.read<uint32_t>(sizeAt);
    c.mem.write<uint32_t>(sizeAt, bytes);
    if (!out) return c.ret(kNoErr);
    if (room < bytes) return c.ret(uint32_t(kParamErr));
    c.mem.write<uint32_t>(out, handle);
    c.mem.write<uint32_t>(out + 4, uint32_t(all.size()));
    for (size_t i = 0; i < all.size(); i++) {
        const GuestAddr g = out + 8 + uint32_t(i) * 28;
        uint32_t style = 0;
        for (const auto &run : layout.runs)
            if (all[i].index >= run.offset && all[i].index < run.offset + run.length) style = run.style;
        c.mem.write<uint16_t>(g, all[i].glyph);
        c.mem.write<uint16_t>(g + 2, 0);
        c.mem.write<uint32_t>(g + 4, 0);
        c.mem.write<uint32_t>(g + 8, all[i].index);
        c.mem.write<uint32_t>(g + 12, style);
        c.mem.write<float>(g + 16, 0);
        c.mem.write<float>(g + 20, float(all[i].x));
        c.mem.write<int16_t>(g + 24, int16_t(std::lround(all[i].x)));
        c.mem.write<int16_t>(g + 26, int16_t(std::lround(all[i].x)));
    }
    c.ret(kNoErr);
}
// OSStatus ATSUDirectReleaseLayoutDataArrayPtr(ATSULineRef, ATSUDirectDataSelector, void **): the array stays
// with its layout.
B32_THUNK(_ATSUDirectReleaseLayoutDataArrayPtr) {
    c.args.u32();
    c.args.u32();
    if (GuestAddr data = c.args.ptr()) c.mem.write<uint32_t>(data, 0);
    c.ret(kNoErr);
}

// OSStatus ATSUGlyphGetScreenMetrics(ATSUStyle, ItemCount, const GlyphID *glyphs, ByteCount stride,
//     Boolean forcingAntiAlias, Boolean antiAliasSwitch, ATSGlyphScreenMetrics *): one record of 40 bytes a
// glyph: the advance in whole pixels (x, y), the ink's top left from the glyph's origin with up positive,
// its height and width in pixels, and the bearings either side.
B32_THUNK(_ATSUGlyphGetScreenMetrics) {
    uint32_t handle = c.args.u32(), count = c.args.u32();
    GuestAddr glyphs = c.args.ptr();
    uint32_t stride = c.args.u32();
    c.args.u32();
    c.args.u32();
    GuestAddr out = c.args.ptr();
    CTFontRef font;
    {
        std::lock_guard guard(atsuiLock);
        auto it = styles.find(handle);
        if (it == styles.end()) {
            c.ret(uint32_t(kInvalidStyleStatus));
            return;
        }
        font = copyStyleFont(it->second);
    }
    if (!stride) stride = 2;
    for (uint32_t i = 0; i < count && out; i++) {
        CGGlyph glyph = c.mem.read<uint16_t>(glyphs + i * stride);
        CGSize advance;
        CGRect ink;
        CTFontGetAdvancesForGlyphs(font, kCTFontOrientationHorizontal, &glyph, &advance, 1);
        CTFontGetBoundingRectsForGlyphs(font, kCTFontOrientationHorizontal, &glyph, &ink, 1);
        double left = std::floor(CGRectGetMinX(ink)), top = std::ceil(CGRectGetMaxY(ink));
        double right = std::ceil(CGRectGetMaxX(ink)), bottom = std::floor(CGRectGetMinY(ink));
        if (CGRectIsEmpty(ink)) left = top = right = bottom = 0;
        double step = std::round(advance.width);
        const float points[4] = {float(step), 0, float(left), float(top)};
        const float bearings[4] = {float(left), 0, float(step - right), 0};
        GuestAddr m = out + i * 40;
        c.mem.writeArray<float>(m, points, 4);
        c.mem.write<uint32_t>(m + 16, uint32_t(top - bottom));
        c.mem.write<uint32_t>(m + 20, uint32_t(right - left));
        c.mem.writeArray<float>(m + 24, bearings, 4);
    }
    CFRelease(font);
    c.ret(kNoErr);
}

// OSStatus ATSUGlyphGetCubicPaths(ATSUStyle, GlyphID, ATSCubicMoveToUPP, ATSCubicLineToUPP, ATSCubicCurveToUPP,
//     ATSCubicClosePathUPP, void *data, OSStatus *callbackResult): the glyph's outline through the guest's functions,
// at the style's size, with y down. A status other than 0 from one of them ends it (ATSUnicodeGlyphs.h).
B32_THUNK(_ATSUGlyphGetCubicPaths) {
    uint32_t handle = c.args.u32();
    CGGlyph glyph = CGGlyph(c.args.u32() & 0xffff);
    struct Outline {
        Runtime *rt;
        GuestAddr moveTo, lineTo, curveTo, close, data, points;
        CGPoint pen;
        uint32_t status;
        void point(int i, CGPoint p) {
            rt->mem().write<float>(points + uint32_t(i) * 8, float(p.x));
            rt->mem().write<float>(points + uint32_t(i) * 8 + 4, float(-p.y));
        }
    } outline{&c.rt, 0, 0, 0, 0, 0, 0, CGPointZero, 0};
    outline.moveTo = c.args.ptr();
    outline.lineTo = c.args.ptr();
    outline.curveTo = c.args.ptr();
    outline.close = c.args.ptr();
    outline.data = c.args.ptr();
    GuestAddr resultOut = c.args.ptr();
    CTFontRef font;
    {
        std::lock_guard guard(atsuiLock);
        auto it = styles.find(handle);
        if (it == styles.end()) {
            c.ret(uint32_t(kInvalidStyleStatus));
            return;
        }
        font = copyStyleFont(it->second);
    }
    CGPathRef path = CTFontCreatePathForGlyph(font, glyph, nullptr);  // none for a space
    CFRelease(font);
    if (path) {
        outline.points = c.heap.calloc(1, 3 * 8);
        CGPathApply(path, &outline, [](void *info, const CGPathElement *e) {
            auto &o = *static_cast<Outline *>(info);
            if (o.status) return;
            GuestAddr p = o.points;
            auto call = [&](GuestAddr function, std::initializer_list<uint32_t> args) {
                if (function) o.status = uint32_t(Runtime::threadCpu().call(function, args));
            };
            switch (e->type) {
                case kCGPathElementMoveToPoint:
                case kCGPathElementAddLineToPoint:
                    o.point(0, e->points[0]);
                    call(e->type == kCGPathElementMoveToPoint ? o.moveTo : o.lineTo, {p, o.data});
                    o.pen = e->points[0];
                    break;
                case kCGPathElementAddQuadCurveToPoint: {  // a TrueType font's curve, raised to a cubic one
                    CGPoint q = e->points[0], end = e->points[1];
                    o.point(0, CGPointMake(o.pen.x + (q.x - o.pen.x) * 2 / 3, o.pen.y + (q.y - o.pen.y) * 2 / 3));
                    o.point(1, CGPointMake(end.x + (q.x - end.x) * 2 / 3, end.y + (q.y - end.y) * 2 / 3));
                    o.point(2, end);
                    call(o.curveTo, {p, p + 8, p + 16, o.data});
                    o.pen = end;
                    break;
                }
                case kCGPathElementAddCurveToPoint:
                    for (int i = 0; i < 3; i++) o.point(i, e->points[i]);
                    call(o.curveTo, {p, p + 8, p + 16, o.data});
                    o.pen = e->points[2];
                    break;
                case kCGPathElementCloseSubpath: call(o.close, {o.data}); break;
            }
        });
        c.heap.free(outline.points);
        CGPathRelease(path);
    }
    if (resultOut) c.mem.write<uint32_t>(resultOut, outline.status);
    c.ret(outline.status);
}

// OSStatus ATSUGlyphGetIdealMetrics(ATSUStyle, ItemCount, const GlyphID *, ByteOffset stride, ATSGlyphIdealMetrics *): 24 bytes a glyph, the advance, the bearing before
// the ink and the one after it, each an (x, y) of floats.
B32_THUNK(_ATSUGlyphGetIdealMetrics) {
    const uint32_t handle = c.args.u32(), count = c.args.u32();
    const GuestAddr glyphs = c.args.ptr();
    const uint32_t stride = c.args.u32() ?: 2;
    const GuestAddr out = c.args.ptr();
    CTFontRef font;
    {
        std::lock_guard guard(atsuiLock);
        auto it = styles.find(handle);
        if (it == styles.end()) return c.ret(uint32_t(kInvalidStyleStatus));
        font = copyStyleFont(it->second);
    }
    for (uint32_t i = 0; i < count && out && glyphs; i++) {
        const CGGlyph glyph = c.mem.read<uint16_t>(glyphs + i * stride);
        CGSize advance;
        CGRect ink;
        CTFontGetAdvancesForGlyphs(font, kCTFontOrientationHorizontal, &glyph, &advance, 1);
        CTFontGetBoundingRectsForGlyphs(font, kCTFontOrientationHorizontal, &glyph, &ink, 1);
        const bool none = CGRectIsEmpty(ink);
        const float values[6] = {float(advance.width), 0, none ? 0 : float(CGRectGetMinX(ink)), 0, none ? 0 : float(advance.width - CGRectGetMaxX(ink)), 0};
        c.mem.writeArray<float>(out + i * 24, values, 6);
    }
    CFRelease(font);
    c.ret(kNoErr);
}
// OSStatus ATSUGlyphGetQuadraticPaths(ATSUStyle, GlyphID, new path, line (from, to), curve (from, control, to), close path, void *data, OSStatus *callbackResult): as
// ATSUGlyphGetCubicPaths. A cubic curve goes as four quadratic ones.
B32_THUNK(_ATSUGlyphGetQuadraticPaths) {
    const uint32_t handle = c.args.u32();
    const CGGlyph glyph = CGGlyph(c.args.u32() & 0xffff);
    const GuestAddr newPath = c.args.ptr(), lineProc = c.args.ptr(), curveProc = c.args.ptr(), closeProc = c.args.ptr(), data = c.args.ptr(), resultOut = c.args.ptr();
    CTFontRef font;
    {
        std::lock_guard guard(atsuiLock);
        auto it = styles.find(handle);
        if (it == styles.end()) return c.ret(uint32_t(kInvalidStyleStatus));
        font = copyStyleFont(it->second);
    }
    CGPathRef path = CTFontCreatePathForGlyph(font, glyph, nullptr);
    CFRelease(font);
    __block uint32_t status = 0;
    if (path) {
        const GuestAddr points = c.heap.calloc(3, 8);
        __block CGPoint pen = CGPointZero, first = CGPointZero;
        __block bool open = false;
        Runtime *rt = &c.rt;
        auto put = ^(int i, CGPoint p) {
            rt->mem().write<float>(points + uint32_t(i) * 8, float(p.x));
            rt->mem().write<float>(points + uint32_t(i) * 8 + 4, float(-p.y));
        };
        auto straight = ^(CGPoint to) {
            put(0, pen), put(1, to);
            if (!status && lineProc && !CGPointEqualToPoint(pen, to)) status = uint32_t(Runtime::threadCpu().call(lineProc, {points, points + 8, data}));
            pen = to;
        };
        auto curve = ^(CGPoint control, CGPoint to) {
            put(0, pen), put(1, control), put(2, to);
            if (!status && curveProc) status = uint32_t(Runtime::threadCpu().call(curveProc, {points, points + 8, points + 16, data}));
            pen = to;
        };
        auto finish = ^{
            if (!open) return;
            straight(first);
            open = false;
            if (!status && closeProc) status = uint32_t(Runtime::threadCpu().call(closeProc, {data}));
        };
        CGPathApplyWithBlock(path, ^(const CGPathElement *e) {
            if (status) return;
            switch (e->type) {
            case kCGPathElementMoveToPoint:
                finish();
                if (newPath) status = uint32_t(Runtime::threadCpu().call(newPath, {data}));
                pen = first = e->points[0];
                open = true;
                break;
            case kCGPathElementAddLineToPoint: straight(e->points[0]); break;
            case kCGPathElementAddQuadCurveToPoint: curve(e->points[0], e->points[1]); break;
            case kCGPathElementAddCurveToPoint: {
                const CGPoint a = pen, b = e->points[0], d = e->points[1], z = e->points[2];
                auto at = [&](double t) {
                    const double u = 1 - t;
                    return CGPointMake(u * u * u * a.x + 3 * u * u * t * b.x + 3 * u * t * t * d.x + t * t * t * z.x, u * u * u * a.y + 3 * u * u * t * b.y + 3 * u * t * t * d.y + t * t * t * z.y);
                };
                for (int i = 0; i < 4; i++) {
                    const CGPoint from = at(i / 4.0), middle = at((i + 0.5) / 4), to = i == 3 ? z : at((i + 1) / 4.0);
                    curve(CGPointMake(2 * middle.x - (from.x + to.x) / 2, 2 * middle.y - (from.y + to.y) / 2), to);
                }
                break;
            }
            case kCGPathElementCloseSubpath: finish(); break;
            }
        });
        finish();
        c.heap.free(points);
        CGPathRelease(path);
    }
    if (resultOut) c.mem.write<uint32_t>(resultOut, status);
    c.ret(status);
}

// OSStatus ATSUDrawText(ATSUTextLayout, UniCharArrayOffset, UniCharCount, ATSUTextMeasurement x,
//                       ATSUTextMeasurement y): into the current QuickDraw port's pixels, at the pen
// (kATSUUseGrafPortPenLoc) or at (x, y) in the port's coordinates, in the port's foreground color unless the
// style has its own. A 1-bit port gets ink where the text is, unsmoothed, as QuickDraw drew it there.
B32_THUNK(_ATSUDrawText) {
    uint32_t handle = c.args.u32(), offset = c.args.u32(), length = c.args.u32(), xArg = c.args.u32(), yArg = c.args.u32();
    // A layout given a CGContext draws there, at (x, y) in its coordinates, after its post-layout callback (the
    // guest's; pyglet reads the advance from the glyph records there) has run.
    GuestAddr cgContext = 0;
    {
        std::lock_guard guard(atsuiLock);
        if (auto it = layouts.find(handle); it != layouts.end()) cgContext = it->second.context;
    }
    runPostLayout(c, handle);
    if (cgContext) {
        auto context = (CGContextRef)c.rt.bridge().toHost(cgContext);
        // kATSUUseGrafPortPenLoc for one coordinate alone is the current port's pen, in the context's coordinates: Qt 3 moves the pen to the text's x and gives y itself, and
        // each of its texts was drawn from the window's left edge (Mnemosyne). With both it is the context's origin.
        if ((xArg == kUsePenLocation) != (yArg == kUsePenLocation)) {
            const GuestAddr port = b32::appkit::currentQuickDrawPort();
            const b32::appkit::PortState pen = b32::appkit::portState(port);
            const int top = c.mem.read<int16_t>(port + b32::appkit::kPortRect), left = c.mem.read<int16_t>(port + b32::appkit::kPortRect + 2);
            const int bottom = c.mem.read<int16_t>(port + b32::appkit::kPortRect + 4);
            if (xArg == kUsePenLocation) xArg = uint32_t((pen.penH - left) * 65536);
            else yArg = uint32_t((bottom - top - (pen.penV - top)) * 65536);
        }
        CTLineRef line = nullptr;
        {
            std::lock_guard guard(atsuiLock);
            auto it = layouts.find(handle);
            if (it == layouts.end()) {
                c.ret(uint32_t(kInvalidLayoutStatus));
                return;
            }
            line = copyLine(c, it->second, offset, length);
        }
        if (context && line) {
            CGContextSaveGState(context);
            // Glyphs stand upright in a flipped context too, with (x, y) the baseline in its coordinates: FLTK
            // 1.1 draws its labels with ATSU in its window's context flipped to run down from the top, and the
            // Toy Cars vehicle editor's menus and labels were drawn upside down with an identity text matrix.
            CGAffineTransform ctm = CGContextGetCTM(context);
            bool flipped = ctm.a * ctm.d - ctm.b * ctm.c < 0;
            CGContextSetTextMatrix(context, flipped ? CGAffineTransformMakeScale(1, -1) : CGAffineTransformIdentity);
            CGContextSetTextPosition(context, xArg == kUsePenLocation ? 0 : fixed(xArg), yArg == kUsePenLocation ? 0 : fixed(yArg));
            if (getenv("B32_TRACE_ATSU"))
                log("ATSUDrawText layout %u: %u units at %u, at %g,%g in context %p (moved %g,%g, clip %s): %s", handle, length, offset,
                    xArg == kUsePenLocation ? 0 : fixed(xArg), yArg == kUsePenLocation ? 0 : fixed(yArg), context, ctm.tx, ctm.ty,
                    NSStringFromRect(NSRectFromCGRect(CGContextGetClipBoundingBox(context))).UTF8String, [(NSObject *)line description].UTF8String);
            // In a window's context while another port is current, the pixels around the text are kept before and
            // after, so that the text is drawn again over what QuickDraw puts there until the next flush
            // (b32::appkit::deferWindowText, qddraw.mm).
            int bx = 0, by = 0, bw = 0, bh = 0;
            std::vector<uint32_t> before;
            if (b32::appkit::deferWindowText(context) && CGBitmapContextGetData(context)) {
                CGFloat ascent = 0, descent = 0;
                double width = CTLineGetTypographicBounds(line, &ascent, &descent, nullptr);
                CGPoint at = CGContextGetTextPosition(context);
                CGAffineTransform glyphs = CGContextGetTextMatrix(context);
                glyphs.tx = glyphs.ty = 0;
                CGRect around = CGRectApplyAffineTransform(CGRectMake(-2, -descent - 2, width + 4, ascent + descent + 4), glyphs);
                // The CTM's space: the bitmap's pixels from its bottom left.
                CGRect device = CGRectApplyAffineTransform(CGRectOffset(around, at.x, at.y), CGContextGetCTM(context));
                int W = int(CGBitmapContextGetWidth(context)), H = int(CGBitmapContextGetHeight(context));
                bx = std::max(0, int(std::floor(CGRectGetMinX(device))));
                int right = std::min(W, int(std::ceil(CGRectGetMaxX(device))));
                by = std::max(0, H - int(std::ceil(CGRectGetMaxY(device))));
                int bottom = std::min(H, H - int(std::floor(CGRectGetMinY(device))));
                bw = right - bx, bh = bottom - by;
                if (bw > 0 && bh > 0) {
                    auto *base = static_cast<const uint8_t *>(CGBitmapContextGetData(context));
                    size_t rowBytes = CGBitmapContextGetBytesPerRow(context);
                    before.resize(size_t(bw) * size_t(bh));
                    for (int r = 0; r < bh; r++)
                        std::memcpy(&before[size_t(r) * size_t(bw)], base + size_t(by + r) * rowBytes + size_t(bx) * 4, size_t(bw) * 4);
                }
            }
            CTLineDraw(line, context);
            // The text alone, on nothing, for drawing it again: compared with the pixels before, a text drawn over itself has
            // only its edges changed, and Brain Tease II's fields showed hollow digits.
            std::vector<uint32_t> alone;
            if (!before.empty()) {
                alone.assign(before.size(), 0);
                CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
                const uint32_t order = CGBitmapContextGetBitmapInfo(context) & kCGBitmapByteOrderMask;
                if (CGContextRef own = CGBitmapContextCreate(alone.data(), size_t(bw), size_t(bh), 8, size_t(bw) * 4, space,
                                                             order | uint32_t(kCGImageAlphaPremultipliedFirst))) {
                    const CGPoint at = CGPointMake(xArg == kUsePenLocation ? 0 : fixed(xArg), yArg == kUsePenLocation ? 0 : fixed(yArg));
                    CGContextTranslateCTM(own, -bx, -(CGFloat(CGBitmapContextGetHeight(context)) - by - bh));
                    CGContextConcatCTM(own, ctm);
                    CGContextClipToRect(own, CGContextGetClipBoundingBox(context));
                    CGContextSetTextMatrix(own, flipped ? CGAffineTransformMakeScale(1, -1) : CGAffineTransformIdentity);
                    CGContextSetTextPosition(own, at.x, at.y);
                    CTLineDraw(line, own);
                    CGContextFlush(own);
                    CGContextRelease(own);
                }
                CGColorSpaceRelease(space);
            }
            CGContextRestoreGState(context);
            if (!before.empty()) b32::appkit::textDrawn(context, bx, by, bw, bh, before, alone);
            // B32_DUMP_GLYPHS=folder: each bitmap context drawn into this way saved as <n>_<x>_<y>.png afterwards.
            static const char *dumpFolder = getenv("B32_DUMP_GLYPHS");
            static int dumped = 0;
            if (dumpFolder && dumped < 200)
                if (CGImageRef image = CGBitmapContextCreateImage(context)) {
                    NSString *path = [NSString stringWithFormat:@"%s/%03d_%.1f_%.1f.png", dumpFolder, dumped++,
                                      xArg == kUsePenLocation ? 0.0 : fixed(xArg), yArg == kUsePenLocation ? 0.0 : fixed(yArg)];
                    CGImageDestinationRef dest = CGImageDestinationCreateWithURL((CFURLRef)[NSURL fileURLWithPath:path], CFSTR("public.png"), 1, nullptr);
                    if (dest) {
                        CGImageDestinationAddImage(dest, image, nullptr);
                        CGImageDestinationFinalize(dest);
                        CFRelease(dest);
                    }
                    CGImageRelease(image);
                }
        }
        if (line) CFRelease(line);
        c.ret(kNoErr);
        return;
    }
    GuestAddr port = b32::appkit::currentQuickDrawPort();
    b32::appkit::PortPixels px;
    const bool world = b32::appkit::portPixels(c.rt, port, px);
    if (port && !world) {  // a window: through a context over its pixels, clipped as the port is, with y down (Boris RED's labels)
        const b32::appkit::PortState state = b32::appkit::portState(port);
        const double x = xArg == kUsePenLocation ? state.penH : fixed(xArg), y = yArg == kUsePenLocation ? state.penV : fixed(yArg);
        CTLineRef line;
        {
            std::lock_guard guard(atsuiLock);
            auto it = layouts.find(handle);
            if (it == layouts.end()) return c.ret(uint32_t(kInvalidLayoutStatus));
            line = copyLine(c, it->second, offset, length);
        }
        b32::appkit::drawInCurrentPort(c, [&](CGContextRef context) {
            CGContextSetShouldSmoothFonts(context, false);
            CGContextSetRGBFillColor(context, state.fore.red / 65535.0, state.fore.green / 65535.0, state.fore.blue / 65535.0, 1);
            CGContextSetTextMatrix(context, CGAffineTransformMakeScale(1, -1));
            CGContextSetTextPosition(context, x, y);
            CTLineDraw(line, context);
        });
        CFRelease(line);
        return c.ret(kNoErr);
    }
    if (!world || (px.depth != 1 && px.depth != 16 && px.depth != 32)) {
        static std::once_flag warned;
        std::call_once(warned, [] { log("ATSUDrawText: the current port has no pixels here to draw in; text is drawn only into GWorlds"); });
        c.ret(kNoErr);
        return;
    }
    b32::appkit::PortState state = b32::appkit::portState(port);
    double x = xArg == kUsePenLocation ? state.penH : fixed(xArg);
    double y = yArg == kUsePenLocation ? state.penV : fixed(yArg);
    CTLineRef line;
    {
        std::lock_guard guard(atsuiLock);
        auto it = layouts.find(handle);
        if (it == layouts.end()) {
            c.ret(uint32_t(kInvalidLayoutStatus));
            return;
        }
        line = copyLine(c, it->second, offset, length);
    }
    if (getenv("B32_TRACE_ATSU"))
        log("ATSUDrawText layout %u: %u units at %u, at %g,%g in port 0x%08x (%d,%d to %d,%d, depth %d), ink %04x %04x %04x: %s", handle, length,
            offset, x, y, port, px.left, px.top, px.right, px.bottom, px.depth, state.fore.red, state.fore.green, state.fore.blue,
            [(NSObject *)line description].UTF8String);
    size_t width = size_t(px.right - px.left), height = size_t(px.bottom - px.top);
    CGFloat ink[3] = {state.fore.red / 65535.0, state.fore.green / 65535.0, state.fore.blue / 65535.0};
    auto draw = [&](CGContextRef context, bool smooth) {
        CGContextSetShouldAntialias(context, smooth);
        CGContextSetShouldSmoothFonts(context, false);
        CGContextSetRGBFillColor(context, ink[0], ink[1], ink[2], 1);
        CGContextSetTextMatrix(context, CGAffineTransformIdentity);
        // Rows run down from the top in QuickDraw and the bitmap, up from the bottom in CoreGraphics.
        CGContextSetTextPosition(context, x - px.left, CGFloat(px.bottom) - y);
        CTLineDraw(line, context);
    };
    CGColorSpaceRef rgb = CGColorSpaceCreateDeviceRGB();
    if (px.depth == 1) {
        // Drawn black on white beside the port, then set as ink (a dark color) or cleared (a light one).
        std::vector<uint8_t> gray(width * height, 0xff);
        CGColorSpaceRef grayspace = CGColorSpaceCreateDeviceGray();
        CGContextRef context = CGBitmapContextCreate(gray.data(), width, height, 8, width, grayspace, uint32_t(kCGImageAlphaNone));
        CGColorSpaceRelease(grayspace);
        if (context) {
            ink[0] = ink[1] = ink[2] = 0;
            draw(context, false);
            CGContextRelease(context);
            bool dark = state.fore.red * 0.299 + state.fore.green * 0.587 + state.fore.blue * 0.114 < 0x8000;
            uint8_t *pixels = c.mem.ptr<uint8_t>(px.base);
            for (size_t row = 0; row < height; row++)
                for (size_t column = 0; column < width; column++) {
                    if (gray[row * width + column] >= 0x80) continue;
                    uint8_t &byte = pixels[row * px.rowBytes + column / 8];
                    uint8_t bit = uint8_t(0x80 >> (column % 8));
                    byte = dark ? byte | bit : byte & ~bit;
                }
        }
    } else {
        // xRGB, big-endian whatever the processor: QuickDraw's own.
        uint32_t info = px.depth == 32 ? uint32_t(kCGImageAlphaNoneSkipFirst) | uint32_t(kCGBitmapByteOrder32Big)
                                       : uint32_t(kCGImageAlphaNoneSkipFirst) | uint32_t(kCGBitmapByteOrder16Big);
        CGContextRef context = CGBitmapContextCreate(c.mem.ptr<uint8_t>(px.base), width, height, px.depth == 32 ? 8 : 5,
                                                     px.rowBytes, rgb, info);
        if (context) {
            draw(context, true);
            CGContextRelease(context);
        }
    }
    CGColorSpaceRelease(rgb);
    CFRelease(line);
    c.ret(kNoErr);
}

// OSStatus ATSUGetUnjustifiedBounds(ATSUTextLayout, UniCharArrayOffset lineStart, UniCharCount lineLength,
//     ATSUTextMeasurement *before, *after, *ascent, *descent): the line's typographic extent before justification,
// as Fixed: from 0 to its width, and the font's ascent and descent (Lazarus measures its labels with it).
// OSStatus ATSUMeasureText (deprecated in 10.3, 10.4u ATSUnicodeDrawing.h) takes the same arguments and is
// served the same way (pOnd).
static void unjustifiedBounds(Call &c);
B32_THUNK(_ATSUGetUnjustifiedBounds) { unjustifiedBounds(c); }
B32_THUNK(_ATSUMeasureText) { unjustifiedBounds(c); }
static void unjustifiedBounds(Call &c) {
    uint32_t handle = c.args.u32(), offset = c.args.u32(), length = c.args.u32();
    GuestAddr before = c.args.ptr(), after = c.args.ptr(), ascentOut = c.args.ptr(), descentOut = c.args.ptr();
    std::lock_guard guard(atsuiLock);
    auto it = layouts.find(handle);
    if (it == layouts.end()) return c.ret(uint32_t(kInvalidLayoutStatus));
    CTLineRef line = copyLine(c, it->second, offset, length);
    CGFloat ascent = 0, descent = 0, leading = 0;
    double width = CTLineGetTypographicBounds(line, &ascent, &descent, &leading);
    CFRelease(line);
    auto toFixed = [](double v) { return uint32_t(int32_t(std::lround(v * 65536.0))); };
    if (before) c.mem.write<uint32_t>(before, 0);
    if (after) c.mem.write<uint32_t>(after, toFixed(width));
    if (ascentOut) c.mem.write<uint32_t>(ascentOut, toFixed(ascent));
    if (descentOut) c.mem.write<uint32_t>(descentOut, toFixed(descent));
    c.ret(kNoErr);
}
// OSStatus ATSUGetGlyphBounds(ATSUTextLayout, ATSUTextMeasurement x, y, UniCharArrayOffset start, UniCharCount
//     length, UInt16 typeOfBounds, ItemCount maximum, ATSTrapezoid bounds[], ItemCount *actual): one trapezoid (a
// rectangle: the text is left to right) for the characters, from the line's ascent above (x, y) to its
// descent below, in QuickDraw's coordinates (down from the top), as Fixed points. The type of bounds (caret,
// device or fractional origins) changes nothing here; the pen's location as the base point is taken as (0, 0).
B32_THUNK(_ATSUGetGlyphBounds) {
    uint32_t handle = c.args.u32(), xArg = c.args.u32(), yArg = c.args.u32(), start = c.args.u32(), length = c.args.u32();
    c.args.u32();
    uint32_t maximum = c.args.u32();
    GuestAddr out = c.args.ptr(), actual = c.args.ptr();
    std::lock_guard guard(atsuiLock);
    auto it = layouts.find(handle);
    if (it == layouts.end()) return c.ret(uint32_t(kInvalidLayoutStatus));
    const Layout &layout = it->second;
    uint32_t end = layout.offset + layout.length;
    uint32_t first = start == kFromTextBeginning ? layout.offset : std::clamp(start, layout.offset, end);
    uint32_t last = length == kToTextEnd ? end : std::min(end, first + length);
    // The line that has the first character, between two soft breaks: places along it count from its start (Panorama Maker 5 measures
    // each line of its messages, and made the box narrower while one seemed too wide for it).
    uint32_t lineStart = layout.offset, lineEnd = end;
    if (auto next = layout.softBreaks.upper_bound(first); next != layout.softBreaks.end()) lineEnd = std::min(end, *next);
    if (auto next = layout.softBreaks.upper_bound(first); next != layout.softBreaks.begin()) lineStart = std::max(lineStart, *std::prev(next));
    last = std::clamp(last, first, lineEnd);
    CTLineRef line = copyLine(c, layout, lineStart, lineEnd - lineStart);
    CGFloat ascent = 0, descent = 0, leading = 0;
    CTLineGetTypographicBounds(line, &ascent, &descent, &leading);
    double left = CTLineGetOffsetForStringIndex(line, first - lineStart, nullptr);
    double right = CTLineGetOffsetForStringIndex(line, last - lineStart, nullptr);
    CFRelease(line);
    double x = xArg == kUsePenLocation ? 0 : fixed(xArg), y = yArg == kUsePenLocation ? 0 : fixed(yArg);
    auto toFixed = [](double v) { return uint32_t(int32_t(std::lround(v * 65536.0))); };
    // FixedPoint is {x, y}; the corners upper left, upper right, lower right, lower left.
    uint32_t top = toFixed(y - ascent), bottom = toFixed(y + descent), l = toFixed(x + left), r = toFixed(x + right);
    uint32_t trapezoid[8] = {l, top, r, top, r, bottom, l, bottom};
    if (out && maximum) c.mem.writeArray<uint32_t>(out, trapezoid, 8);
    if (actual) c.mem.write<uint32_t>(actual, 1);
    c.ret(uint32_t(kNoErr));
}
// OSStatus ATSUCopyAttributes(ATSUStyle source, ATSUStyle destination): every attribute the source has set.
B32_THUNK(_ATSUCopyAttributes) {
    uint32_t from = c.args.u32(), to = c.args.u32();
    std::lock_guard guard(atsuiLock);
    auto source = styles.find(from), destination = styles.find(to);
    if (source == styles.end() || destination == styles.end()) return c.ret(uint32_t(kInvalidStyleStatus));
    destination->second = source->second;
    c.ret(kNoErr);
}
