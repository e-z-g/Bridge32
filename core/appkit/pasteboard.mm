// The Pasteboard Manager (Pasteboard.h of the 10.4 SDK). The clipboard is the Mac's, and any other board is kept in this process.
// In a test run the clipboard is kept here too, empty at the start: a test neither reads nor changes what the person at the Mac
// has copied. Before 29 December 2026 there was no board at all, and iClip, a clipboard manager, stopped on that.
#include "core/appkit/Pasteboard.h"
#include "core/Runtime.h"
#include "core/objc/Bridge.h"

#import <AppKit/AppKit.h>
#include <CoreServices/CoreServices.h>

#include <algorithm>
#include <cstring>
#include <map>

using namespace b32;
using namespace b32::appkit;

namespace {
constexpr int32_t kBadIndex = -25131, kBadItem = -25132, kBadFlavor = -25133, kDuplicateFlavor = -25134, kNoKeeper = -25136, kParam = -50;
constexpr uint32_t kSystemTranslated = 1 << 8, kPromised = 1 << 9;

bool testRun() {
    static const bool test = getenv("B32_CLICKS") || getenv("B32_MUTE");
    return test;
}
const std::vector<std::pair<uint32_t, const char *>> &knownTypes() {
    static const std::vector<std::pair<uint32_t, const char *>> known = {
        {'TEXT', "com.apple.traditional-mac-plain-text"}, {'utxt', "public.utf16-plain-text"}, {'ut16', "public.utf16-external-plain-text"},
        {'utf8', "public.utf8-plain-text"}, {'furl', "public.file-url"}, {'url ', "public.url"}, {'PICT', "com.apple.pict"},
        {'TIFF', "public.tiff"}, {'PDF ', "com.adobe.pdf"}, {'RTF ', "public.rtf"}, {'styl', "com.apple.traditional-mac-styled-text"}};
    return known;
}
void addData(PasteItem &item, const char *identifier, NSData *data, uint32_t flags) {
    if (!data) return;
    const auto *bytes = static_cast<const uint8_t *>(data.bytes);
    PasteFlavor flavor;
    flavor.identifier = identifier, flavor.type = typeForIdentifier(identifier), flavor.flags = flags;
    flavor.data.assign(bytes, bytes + data.length);
    item.flavors.push_back(std::move(flavor));
}
}  // namespace

std::string b32::appkit::identifierForType(uint32_t type) {
    for (auto &[known, identifier] : knownTypes())
        if (known == type) return identifier;
    const char tag[5] = {char(type >> 24), char(type >> 16), char(type >> 8), char(type), 0};
    NSString *text = [[[NSString alloc] initWithBytes:tag length:4 encoding:NSMacOSRomanStringEncoding] autorelease];
    CFStringRef made = UTTypeCreatePreferredIdentifierForTag(kUTTagClassOSType, (CFStringRef)text, nullptr);
    std::string identifier = made ? [(NSString *)made UTF8String] : "";
    if (made) CFRelease(made);
    return identifier;
}
uint32_t b32::appkit::typeForIdentifier(const std::string &identifier) {
    for (auto &[known, text] : knownTypes())
        if (identifier == text) return known;
    CFStringRef tag = UTTypeCopyPreferredTagWithClass((CFStringRef)@(identifier.c_str()), kUTTagClassOSType);
    if (!tag) return 0;
    const uint32_t type = UTGetOSTypeFromString(tag);
    CFRelease(tag);
    return type;
}

@implementation B32Pasteboard
@end

PasteItem *b32::appkit::boardItem(B32Pasteboard *board, uint32_t number, bool make) {
    for (PasteItem &item : board->items)
        if (item.number == number) return &item;
    if (!make) return nullptr;
    board->items.push_back(PasteItem{number, {}, {}});
    return &board->items.back();
}
PasteFlavor *b32::appkit::boardFlavor(PasteItem *item, uint32_t type) {
    for (PasteFlavor &flavor : item->flavors)
        if (flavor.type == type) return &flavor;
    return nullptr;
}
PasteFlavor *b32::appkit::boardFlavor(PasteItem *item, const std::string &identifier) {
    for (PasteFlavor &flavor : item->flavors)
        if (flavor.identifier == identifier) return &flavor;
    return nullptr;
}
bool b32::appkit::keepPromise(Call &c, B32Pasteboard *board, uint32_t number, const std::string &identifier) {
    PasteItem *item = boardItem(board, number);
    PasteFlavor *flavor = item ? boardFlavor(item, identifier) : nullptr;
    if (!flavor || !flavor->promised) return flavor != nullptr;
    if (!board->keeper) return false;
    // OSStatus keeper(PasteboardRef, PasteboardItemID, CFStringRef, void *), which calls PasteboardPutItemFlavor.
    auto &bridge = c.rt.bridge();
    c.cpu.call(board->keeper, {bridge.toGuest(board), number, bridge.toGuest(@(identifier.c_str())), board->context});
    item = boardItem(board, number);
    flavor = item ? boardFlavor(item, identifier) : nullptr;
    return flavor && !flavor->promised;
}

namespace {
B32Pasteboard *boardArgument(Call &c) {
    id board = c.rt.bridge().toHost(c.args.ptr());
    if ([board isKindOfClass:B32Pasteboard.class]) return board;
    c.ret(uint32_t(kParam));
    return nil;
}
PasteItem *itemArgument(Call &c, B32Pasteboard *board) {
    PasteItem *item = board ? boardItem(board, c.args.u32()) : nullptr;
    if (board && !item) c.ret(uint32_t(kBadItem));
    return item;
}
std::string textArgument(Call &c) {
    id text = c.rt.bridge().toHost(c.args.ptr());
    return [text isKindOfClass:NSString.class] ? [text UTF8String] : "";
}
// The clipboard's contents as they are now, when they have changed. Text is there in UTF-8, UTF-16 and Mac Roman.
bool readClipboard(B32Pasteboard *board) {
    NSPasteboard *mac = NSPasteboard.generalPasteboard;
    if (board->seen == mac.changeCount) return false;
    board->seen = mac.changeCount;
    board->owned = false;
    board->items.clear();
    uint32_t number = 0;
    for (NSPasteboardItem *from in mac.pasteboardItems) {
        PasteItem item{++number, {}, {}};
        NSString *text = [from stringForType:NSPasteboardTypeString];
        for (NSPasteboardType type in from.types) addData(item, type.UTF8String, [from dataForType:type], 0);
        if (text && !boardFlavor(&item, std::string("public.utf16-plain-text"))) {
            std::vector<uint16_t> units;
            for (NSUInteger i = 0; i < text.length; i++) units.push_back(GuestMemory::inGuestOrder(uint16_t([text characterAtIndex:i])));
            addData(item, "public.utf16-plain-text", [NSData dataWithBytes:units.data() length:units.size() * 2], kSystemTranslated);
        }
        if (text && !boardFlavor(&item, std::string("com.apple.traditional-mac-plain-text")))
            addData(item, "com.apple.traditional-mac-plain-text", [text dataUsingEncoding:NSMacOSRomanStringEncoding allowLossyConversion:YES],
                    kSystemTranslated);
        board->items.push_back(std::move(item));
    }
    return true;
}
// The clipboard, or the drag's pasteboard for a board of that name, given the program's items, each flavor with its data. Qt 4.8 fills the Carbon board named
// NSDragPboard and starts AppKit's drag with the NSPasteboard of that name (Designer's widgets).
bool isDrag(B32Pasteboard *board) { return board->name == NSPasteboardNameDrag.UTF8String; }
void writeClipboard(B32Pasteboard *board) {
    NSMutableArray<NSPasteboardItem *> *list = [NSMutableArray array];
    for (const PasteItem &item : board->items) {
        NSPasteboardItem *to = [[NSPasteboardItem new] autorelease];
        for (const PasteFlavor &flavor : item.flavors) {
            if (flavor.promised || flavor.identifier.empty()) continue;
            NSData *data = [NSData dataWithBytes:flavor.data.data() length:flavor.data.size()];
            [to setData:data forType:@(flavor.identifier.c_str())];
            NSString *text = nil;
            if (flavor.identifier == "public.utf16-plain-text") {
                std::vector<unichar> units(flavor.data.size() / 2);
                for (size_t i = 0; i < units.size(); i++) {
                    uint16_t unit;
                    std::memcpy(&unit, flavor.data.data() + 2 * i, 2);
                    units[i] = GuestMemory::inGuestOrder(unit);
                }
                text = [NSString stringWithCharacters:units.data() length:units.size()];
            } else if (flavor.identifier == "com.apple.traditional-mac-plain-text" && !boardFlavor(const_cast<PasteItem *>(&item), std::string("public.utf16-plain-text"))) {
                text = [[[NSString alloc] initWithData:data encoding:NSMacOSRomanStringEncoding] autorelease];
            }
            if (text) [to setString:text forType:NSPasteboardTypeString];
        }
        if (to.types.count) [list addObject:to];
    }
    NSPasteboard *mac = isDrag(board) ? [NSPasteboard pasteboardWithName:NSPasteboardNameDrag] : NSPasteboard.generalPasteboard;
    [mac clearContents];
    [mac writeObjects:list];
    board->seen = mac.changeCount;
}
}  // namespace

// OSStatus PasteboardCreate(CFStringRef name, PasteboardRef *): the board of that name, or a new one with a name of its own for NULL.
B32_THUNK(_PasteboardCreate) {
    const std::string name = textArgument(c);
    GuestAddr out = c.args.ptr();
    static std::map<std::string, B32Pasteboard *> named;
    B32Pasteboard *board = nil;
    if (!name.empty())
        if (auto it = named.find(name); it != named.end()) board = [it->second retain];
    if (!board) {
        board = [B32Pasteboard new];
        board->name = name.empty() ? std::string("com.apple.pasteboard.") + NSUUID.UUID.UUIDString.UTF8String : name;
        board->clipboard = name == "com.apple.pasteboard.clipboard" && !testRun();
        board->seen = -1;
        if (!name.empty()) named[name] = [board retain];
    }
    if (out) c.mem.write<uint32_t>(out, c.rt.bridge().toGuest(board));
    c.ret(0);
}
B32_THUNK(_PasteboardGetTypeID) { c.ret(0x7042); }
// PasteboardSyncFlags PasteboardSynchronize(PasteboardRef): kPasteboardModified (1) when another program changed it since the last
// call, kPasteboardClientIsOwner (2) when this one filled it.
B32_THUNK(_PasteboardSynchronize) {
    B32Pasteboard *board = boardArgument(c);
    if (!board) return c.ret(0);
    const bool changed = board->clipboard && readClipboard(board);
    c.ret((changed ? 1 : 0) | (board->owned ? 2 : 0));
}
B32_THUNK(_PasteboardClear) {
    B32Pasteboard *board = boardArgument(c);
    if (!board) return;
    board->items.clear();
    board->owned = true;
    if (board->clipboard || isDrag(board)) writeClipboard(board);
    c.ret(0);
}
B32_THUNK(_PasteboardCopyName) {
    B32Pasteboard *board = boardArgument(c);
    if (!board) return;
    if (GuestAddr out = c.args.ptr()) c.mem.write<uint32_t>(out, c.rt.bridge().toGuest([@(board->name.c_str()) retain]));
    c.ret(0);
}
B32_THUNK(_PasteboardGetItemCount) {
    B32Pasteboard *board = boardArgument(c);
    GuestAddr out = c.args.ptr();
    if (out) c.mem.write<uint32_t>(out, board ? uint32_t(board->items.size()) : 0);
    if (board) c.ret(0);
}
B32_THUNK(_PasteboardGetItemIdentifier) {  // OSStatus PasteboardGetItemIdentifier(PasteboardRef, UInt32 index from 1, PasteboardItemID *)
    B32Pasteboard *board = boardArgument(c);
    if (!board) return;
    const uint32_t index = c.args.u32();
    GuestAddr out = c.args.ptr();
    if (index < 1 || index > board->items.size()) return c.ret(uint32_t(kBadIndex));
    if (out) c.mem.write<uint32_t>(out, board->items[index - 1].number);
    c.ret(0);
}
B32_THUNK(_PasteboardCopyItemFlavors) {
    PasteItem *item = itemArgument(c, boardArgument(c));
    if (!item) return;
    NSMutableArray *list = [NSMutableArray new];
    for (const PasteFlavor &flavor : item->flavors)
        if (!flavor.identifier.empty()) [list addObject:@(flavor.identifier.c_str())];
    if (GuestAddr out = c.args.ptr()) c.mem.write<uint32_t>(out, c.rt.bridge().toGuest(list));
    c.ret(0);
}
B32_THUNK(_PasteboardGetItemFlavorFlags) {
    PasteItem *item = itemArgument(c, boardArgument(c));
    if (!item) return;
    PasteFlavor *flavor = boardFlavor(item, textArgument(c));
    GuestAddr out = c.args.ptr();
    if (!flavor) return c.ret(uint32_t(kBadFlavor));
    if (out) c.mem.write<uint32_t>(out, flavor->flags | (flavor->promised ? kPromised : 0));
    c.ret(0);
}
B32_THUNK(_PasteboardCopyItemFlavorData) {
    B32Pasteboard *board = boardArgument(c);
    PasteItem *item = itemArgument(c, board);
    if (!item) return;
    const uint32_t number = item->number;
    const std::string identifier = textArgument(c);
    GuestAddr out = c.args.ptr();
    if (out) c.mem.write<uint32_t>(out, 0);
    if (!boardFlavor(item, identifier)) return c.ret(uint32_t(kBadFlavor));
    if (!keepPromise(c, board, number, identifier)) return c.ret(uint32_t(kNoKeeper));
    const PasteFlavor *flavor = boardFlavor(boardItem(board, number), identifier);
    if (out) c.mem.write<uint32_t>(out, c.rt.bridge().toGuest([[NSData alloc] initWithBytes:flavor->data.data() length:flavor->data.size()]));
    c.ret(0);
}
// OSStatus PasteboardPutItemFlavor(PasteboardRef, PasteboardItemID, CFStringRef, CFDataRef, flags): NULL data is a promise. The
// clipboard needs the data now, so its promise is kept straight away.
B32_THUNK(_PasteboardPutItemFlavor) {
    B32Pasteboard *board = boardArgument(c);
    if (!board) return;
    const uint32_t number = c.args.u32();
    const std::string identifier = textArgument(c);
    NSData *data = c.rt.bridge().toHost(c.args.ptr());
    const uint32_t flags = c.args.u32();
    PasteItem *item = boardItem(board, number, true);
    PasteFlavor *flavor = boardFlavor(item, identifier);
    if (flavor && !flavor->promised) return c.ret(uint32_t(kDuplicateFlavor));
    if (!flavor) item->flavors.emplace_back(), flavor = &item->flavors.back();
    flavor->identifier = identifier, flavor->type = typeForIdentifier(identifier), flavor->flags = flags;
    flavor->promised = ![data isKindOfClass:NSData.class];
    if (!flavor->promised) flavor->data.assign(static_cast<const uint8_t *>(data.bytes), static_cast<const uint8_t *>(data.bytes) + data.length);
    if (board->clipboard || isDrag(board)) {
        if (flavor->promised) keepPromise(c, board, number, identifier);
        writeClipboard(board);
    }
    c.ret(0);
}
B32_THUNK(_PasteboardSetPromiseKeeper) {
    B32Pasteboard *board = boardArgument(c);
    if (!board) return;
    board->keeper = c.args.ptr(), board->context = c.args.ptr();
    c.ret(0);
}
B32_THUNK(_PasteboardResolvePromises) { c.ret(0); }
B32_THUNK(_PasteboardCopyPasteLocation) {
    c.args.ptr();
    if (GuestAddr out = c.args.ptr()) c.mem.write<uint32_t>(out, 0);
    c.ret(uint32_t(kBadFlavor));
}
B32_THUNK(_PasteboardSetPasteLocation) { c.ret(0); }
