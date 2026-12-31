// What the Drag Manager (drag.mm) needs of the windows and controls (carbon_ui.mm), and the other way round. Points are in the
// program's screen coordinates, from the top left.
#pragma once
#include "core/mem/GuestMemory.h"

#import <AppKit/AppKit.h>

#include <set>

namespace b32::appkit {

b32::GuestAddr dragWindowAt(double h, double v);                  // the program's window in front at a point, or 0
NSArray<NSWindow *> *dragHostWindows(b32::GuestAddr window);      // that window's NSWindow, or every one's for 0
b32::GuestAddr dragControlAt(b32::GuestAddr window, double h, double v, const std::set<b32::GuestAddr> &among);
b32::GuestAddr dragControlWindow(b32::GuestAddr control);
// A kEventClassControl drag event (18 to 21) sent to a control's handlers. `accepts` is its kEventParamControlWouldAcceptDrop.
int32_t sendDragToControl(uint32_t kind, b32::GuestAddr control, b32::GuestAddr drag, bool &accepts);
bool dataBrowserDrop(b32::GuestAddr window, double h, double v, b32::GuestAddr drag);  // offered to a Data Browser there (databrowser.mm)
NSPoint dragPointer();
NSPoint dragPoint(NSPoint cocoa);  // from a point of the screen as Cocoa counts it
NSPoint dragScreenPoint(NSPoint guest);  // and back
bool dragButtonDown();
uint32_t dragModifiers();

void dragWindowMade(b32::GuestAddr window);
void testFileDrop(NSWindow *window, NSPoint at, NSArray<NSString *> *paths);  // files dropped at a point of a window

}  // namespace b32::appkit
