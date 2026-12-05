// The fonts the text engine (ats.mm) knows, for QuickDraw's own text calls (quickdraw.mm), which name a font
// by its QuickDraw family number.
#pragma once

#include <CoreText/CoreText.h>

#include <cstdint>
#include <string>

namespace b32::appkit {

// The CoreText font for a QuickDraw font family (0 the system font, 1 the application font, others what
// FMGetFontFamilyFromATSFontFamilyRef handed out), a size in points (0 for the family's usual 12) and style
// bits (bold 1, italic 2). The caller releases it.
CTFontRef copyQuickDrawFont(int16_t family, int16_t size, int16_t face);
// A QuickDraw font family's name.
std::string quickDrawFamilyName(int16_t family);
// An installed font family's QuickDraw number, by name (case ignored); 0 for a name not installed.
int16_t quickDrawFamilyNumber(const std::string &name);
// An ATSUStyle's font as QuickDraw has it (family, size in points, style bits bold 1 and italic 2) and its colour,
// when it set one; false for a style ATSUI doesn't know.
struct QuickDrawStyle {
    int16_t family = 0, size = 12, face = 0;
    bool colored = false;
    uint16_t red = 0, green = 0, blue = 0;
};
bool atsuStyleAsQuickDraw(uint32_t style, QuickDrawStyle &out);
// The ATSUFontID of a QuickDraw family number and style bits (ATSUFONDtoFontID's answer); 0 for none.
uint32_t atsuFontOfFamily(int16_t family, int16_t style);

}  // namespace b32::appkit
