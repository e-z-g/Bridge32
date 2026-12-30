// What classicui.mm (controls, dialogs and TextEdit with their records in the program's memory) and carbon_ui.mm
// ask of each other.
#pragma once

#include <vector>
#include "core/thunks/Thunks.h"

#include <functional>
#include <string>

namespace b32::appkit {

// ParamText's four strings, for static text items (^0 to ^3).
void classicParamText(const std::string texts[4]);
// One of them (0-3), as ParamText last set it: Mac Roman bytes.
const std::string &classicParamTextOf(int i);

// classicui.mm's, for carbon_ui.mm: controls with their records in the program's memory, the window's controlList.
// A control whose definition is a function: the classic messages (drawCntl 0 with the part, testCntl 1 with a packed
// point, initCntl 3, dispCntl 4) given to it; what testCntl returns is the part hit.
using ControlDefinition = std::function<uint32_t(Call &, GuestAddr control, int message, uint32_t param)>;
GuestAddr classicNewDefinedControl(Call &c, GuestAddr window, int top, int left, int bottom, int right, bool visible, ControlDefinition def);
bool classicIsControl(GuestAddr control);
GuestAddr classicControlMenu(Call &c, GuestAddr control);  // a classic pop-up's menu, or 0
bool classicControlMenuData(Call &c, GuestAddr control, uint32_t tag, GuestAddr data, uint32_t size, bool set);  // a classic pop-up's menu or static text
std::vector<GuestAddr> classicWindowControls(Call &c, GuestAddr window);  // from its controlList
void classicDrawControl(Call &c, GuestAddr control);
bool classicControlRect(Call &c, GuestAddr control, int &top, int &left, int &bottom, int &right);
// The window's visible classic controls that touch the rect (content coordinates) drawn, bottom to top: a
// compositing window draws the controls NewControl made along with its views.
void drawClassicControlsIn(Call &c, GuestAddr window, int top, int left, int bottom, int right);
void classicSetControlRect(Call &c, GuestAddr control, int top, int left, int bottom, int right);
bool classicControlVisible(Call &c, GuestAddr control);
void classicSetControlVisible(Call &c, GuestAddr control, bool visible);
int classicControlHilite(Call &c, GuestAddr control);
void classicSetControlHilite(Call &c, GuestAddr control, int hilite);
GuestAddr classicControlOwner(Call &c, GuestAddr control);
int32_t classicControlValue(Call &c, GuestAddr control, int which);  // 0 value, 1 minimum, 2 maximum
void classicSetControlAction(Call &c, GuestAddr control, GuestAddr action);  // the routine a control calls when given -1
void classicSetControlValue(Call &c, GuestAddr control, int which, int32_t value);
void classicSetControlViewSize(Call &c, GuestAddr control, int32_t size);
uint32_t classicControlRefCon(Call &c, GuestAddr control);
uint32_t classicControlCommand(GuestAddr control);  // SetControlCommandID's
void classicSetControlCommand(GuestAddr control, uint32_t command);
void classicDisposeControl(Call &c, GuestAddr control);

// carbon_ui.mm's, for classicui.mm.
// A menu by its id (the one known by it, else its 'MENU' resource's), its number of items, and an item's title (from 1).
GuestAddr menuWithID(Call &c, int16_t id);
// A scroll bar as a view, for a compositing window: false for another, and the call is not answered then (carbon_ui.mm).
bool createViewScrollBar(Call &c, GuestAddr window, int top, int left, int bottom, int right, int32_t value, int32_t minimum, int32_t maximum, int32_t shows, GuestAddr action,
                         GuestAddr out);
int menuItemCount(GuestAddr menu);
std::string menuItemTitle(GuestAddr menu, int item);
// A menu shown at a point of the program's screen with an item there (0: the menu's top), until one is chosen: that item, or 0.
int popUpMenu(GuestAddr menu, int top, int left, int item);
// The item the next pop-up menu of a run with scripted input gives (pN in B32_CLICKS), which shows no menu.
void scriptedMenuItem(int item);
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
