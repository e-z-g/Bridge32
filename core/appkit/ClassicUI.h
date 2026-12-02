// The classic Control Manager, Dialog Manager and TextEdit (classicui.mm), for a classic program
// (Runtime::classicToolbox): the Carbon calls of the same names in carbon_ui.mm hand such a program to these.
#pragma once

#include "core/thunks/Thunks.h"

#include <string>

namespace b32::appkit {

void classic_DisposeControl(Call &c);
void classic_Draw1Control(Call &c);
void classic_ShowControl(Call &c);
void classic_HideControl(Call &c);
void classic_SetControlValue(Call &c);
void classic_GetControlValue(Call &c);
void classic_SetControlMinimum(Call &c);
void classic_GetControlMinimum(Call &c);
void classic_SetControlMaximum(Call &c);
void classic_GetControlMaximum(Call &c);
void classic_SetControlAction(Call &c);
void classic_GetControlData(Call &c);
void classic_SetControlData(Call &c);
void classic_GetNewDialog(Call &c);
void classic_DisposeDialog(Call &c);
void classic_ModalDialog(Call &c);
void classic_GetDialogItem(Call &c);
void classic_GetDialogItemText(Call &c);
void classic_SetDialogItemText(Call &c);
void classic_CountDITL(Call &c);
void classic_TESetSelect(Call &c);
void classic_ActivateControl(Call &c);
void classic_DeactivateControl(Call &c);
// ParamText's four strings, for static text items (^0 to ^3).
void classicParamText(const std::string texts[4]);
// One of them (0-3), as ParamText last set it: Mac Roman bytes.
const std::string &classicParamTextOf(int i);

// carbon_ui.mm's, for classicui.mm.
// A Carbon program's dialog items and controls, which are views: HideDialogItem, ShowDialogItem, SetDialogItem,
// HiliteControl (classicui.mm's thunks hand a Carbon program's call to these).
void carbon_HideDialogItem(Call &c);
void carbon_ShowDialogItem(Call &c);
void carbon_SetDialogItem(Call &c);
void carbon_HiliteControl(Call &c);
GuestAddr makeClassicWindow(Call &c, int top, int left, int bottom, int right, const std::string &title, bool visible, int procID,
                            uint32_t refcon);
bool nextClassicEvent(Call &c, GuestAddr record, double seconds);
void disposeClassicWindow(Call &c, GuestAddr window);
void showClassicWindow(Call &c, GuestAddr window, bool show);
bool isClassicWindow(GuestAddr window);

}  // namespace b32::appkit

// At the start of a Carbon call that a classic program gets the classic version of.
#define B32_CLASSIC(name)                                                                \
    if (c.rt.classicToolbox()) return ::b32::appkit::classic_##name(c)
