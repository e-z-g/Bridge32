// What classicui.mm (controls, dialogs and TextEdit with their records in the program's memory) and carbon_ui.mm
// ask of each other.
#pragma once

#include "core/thunks/Thunks.h"

#include <string>

namespace b32::appkit {

// ParamText's four strings, for static text items (^0 to ^3).
void classicParamText(const std::string texts[4]);
// One of them (0-3), as ParamText last set it: Mac Roman bytes.
const std::string &classicParamTextOf(int i);

// carbon_ui.mm's, for classicui.mm.
// HiliteControl for a control that is a view (a dialog's item, a nib's control): false for any other.
bool carbonHiliteControl(GuestAddr control, int part);
// Shows or hides a control that is a view: false for any other.
bool carbonSetControlHidden(GuestAddr control, bool hidden);
// A menu filled with the installed font families' names, by name; an item's text; the one item checked whose text is
// `title` (MLTE's font menu).
void carbonAppendFontFamilies(GuestAddr menu);
std::string carbonMenuItemText(GuestAddr menu, int item);
void carbonCheckMenuItemTitled(GuestAddr menu, const std::string &title);

}  // namespace b32::appkit
