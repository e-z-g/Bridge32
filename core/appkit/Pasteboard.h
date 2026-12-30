// The Pasteboard Manager's boards (pasteboard.mm), which the Drag Manager's drags are kept on too (drag.mm).
#pragma once
#include "core/mem/GuestMemory.h"
#include "core/thunks/Thunks.h"

#import <Foundation/Foundation.h>

#include <string>
#include <vector>

namespace b32::appkit {

// One form of an item's data. A drag's calls know it by a four-character type and the pasteboard's by a uniform type identifier.
struct PasteFlavor {
    uint32_t type = 0;
    std::string identifier;
    uint32_t flags = 0;
    std::vector<uint8_t> data;
    std::string file;       // an 'hfs ' flavor's file, made into its HFSFlavor when it is asked for
    bool promised = false;  // its data comes from the program when it is asked for
};
struct PasteItem {
    uint32_t number = 0;  // a DragItemRef or PasteboardItemID
    std::vector<PasteFlavor> flavors;
    int16_t bounds[4] = {};
};
std::string identifierForType(uint32_t type);
uint32_t typeForIdentifier(const std::string &identifier);

}  // namespace b32::appkit

// A PasteboardRef stands for one of these.
@interface B32Pasteboard : NSObject {
@public
    std::vector<b32::appkit::PasteItem> items;
    std::string name;
    b32::GuestAddr keeper, context;  // the promise keeper and its argument
    bool clipboard;                  // the Mac's clipboard, but for a test run
    bool owned;                      // cleared by this program since
    NSInteger seen;                  // the clipboard's change count when last read or written
}
@end

namespace b32::appkit {
PasteItem *boardItem(B32Pasteboard *board, uint32_t number, bool make = false);
PasteFlavor *boardFlavor(PasteItem *item, uint32_t type);
PasteFlavor *boardFlavor(PasteItem *item, const std::string &identifier);
// The promise keeper called for a flavor. Whether its data is there now.
bool keepPromise(b32::Call &c, B32Pasteboard *board, uint32_t number, const std::string &identifier);
}  // namespace b32::appkit
