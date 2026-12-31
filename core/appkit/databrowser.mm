// The Data Browser (HIDataBrowser.h), Carbon's list and table control, on an NSOutlineView. It has no 64-bit host.
//
// The program adds items by number and has a callback for what each cell shows. A cell's callback runs as AppKit draws
// it. The items, their order, the selection and the open containers are held here, and the outline is reloaded from
// them once a turn of the run loop, however many items were added.
//
// Left out: dragging, contextual menus, item help, and the drawing of custom columns ('????'), which show their text if
// the item callback gives one. The column view ('clmv') is an outline with one column.

#include "core/Log.h"
#include "core/Runtime.h"
#include "core/appkit/Carbon.h"
#include "core/appkit/Drag.h"
#include "core/objc/Bridge.h"
#include "core/thunks/Thunks.h"

#import <AppKit/AppKit.h>
#include <CoreServices/CoreServices.h>

#include <algorithm>
#include <functional>
#include <set>
#include <unordered_map>
#include <vector>

#pragma clang diagnostic ignored "-Wdeprecated-declarations"
#pragma clang diagnostic ignored "-Wfour-char-constants"

using namespace b32;
using namespace b32::appkit;
using b32::objc::Bridge;

namespace {

constexpr int32_t kNotFound = -4971, kNotAdded = -4975, kPropertyNotFound = -4972, kInvalidData = -4974, kParamErr = -50;
constexpr uint32_t kListView = 'lstv', kColumnView = 'clmv', kCustom = 0x3F3F3F3F;
constexpr uint32_t kActive = 1, kEditable = 3, kContainer = 4, kSelf = 8;  // the properties below 1024 are the control's
constexpr uint32_t kAdded = 1, kRemoved = 2, kEditStarted = 3, kEditStopped = 4, kSelected = 5, kDeselected = 6, kDoubleClicked = 7,
                   kOpened = 8, kClosing = 9, kClosed = 10, kSorting = 11, kSorted = 12, kUserState = 13, kSelectionSet = 14,
                   kTarget = 15, kUserToggled = 16;
constexpr uint32_t kMutable = 1, kSortable = 1 << 18, kMovable = 1 << 17;
constexpr uint32_t kOnlyOne = 1 << 1, kNeverEmpty = 1 << 6;
constexpr int kCallbacks = 10, kCustomCallbacks = 7;

struct Column {
    BrowserColumn about;
    NSTableColumn *column;
};

}  // namespace

@interface B32BrowserItem : NSObject {
  @public
    uint32_t number;
}
@end
@implementation B32BrowserItem
@end

namespace {

struct Browser {
    GuestAddr handle = 0;
    NSOutlineView *outline = nil;
    uint32_t style = kListView;
    uint32_t callbacks[kCallbacks] = {}, custom[kCustomCallbacks] = {};
    std::unordered_map<uint32_t, std::vector<uint32_t>> children;
    std::unordered_map<uint32_t, uint32_t> parent;
    std::unordered_map<uint32_t, B32BrowserItem *> items;
    std::vector<Column> columns;
    std::set<uint32_t> selection, open;
    uint32_t sortProperty = 0, order = 1, selectionFlags = 0, target = 0, attributes = 0, disclosure = 0, displayType = 'ticn',
             hilite = 0;
    uint16_t rowHeight = 18, columnWidth = 100, headerHeight = 17;
    bool expandableRows = false, active = true, horizontal = true, vertical = true, plain = false, variableColumns = true,
         variableRows = false;
    uint32_t editItem = 0, editProperty = 0;
    bool dirty = false;
    int quiet = 0;  // the outline's own changes, which the program is not notified of
};

// What a cell shows, between a call of the program's callback and the outline.
struct ItemData {
    uint32_t item = 0, property = 0;
    NSString *text = nil;
    uint32_t icon = 0, menu = 0, drawState = 1, itemNumber = 0;
    int32_t value = 0, minimum = 0, maximum = 100;
    uint16_t button = 0, transform = 0;
    bool boolean = false, dated = false;
    int64_t seconds = 0;  // since 1904, in local time
    uint16_t color[3] = {0, 0, 0};
};
std::unordered_map<GuestAddr, ItemData *> given;  // by the DataBrowserItemDataRef the program has
std::vector<GuestAddr> spare;

GuestAddr giveData(ItemData &data) {
    GuestAddr ref;
    if (spare.empty()) {
        ref = Bridge::shared()->runtime().heap().calloc(1, 16);
    } else {
        ref = spare.back();
        spare.pop_back();
    }
    given[ref] = &data;
    return ref;
}
void takeData(GuestAddr ref) {
    given.erase(ref);
    spare.push_back(ref);
}

// Calls the program's item callback for a cell, or for one of the control's properties. False when there is none or it
// returns an error.
bool itemData(Browser &b, uint32_t item, uint32_t property, ItemData &data, bool set = false) {
    if (!b.callbacks[0] || !b.handle) return false;
    data.item = item;
    data.property = property;
    GuestAddr ref = giveData(data);
    int32_t result = int32_t(Runtime::threadCpu().call(b.callbacks[0], {b.handle, item, property, ref, set ? 1u : 0u}));
    takeData(ref);
    return result == 0;
}
bool itemFlag(Browser &b, uint32_t item, uint32_t property, bool usual) {
    ItemData data;
    data.boolean = usual;
    return itemData(b, item, property, data) ? data.boolean : usual;
}
void notify(Browser &b, uint32_t item, uint32_t message) {
    if (!b.callbacks[2] || !b.handle) return;
    // The older of the two kinds of callback has no fourth argument, and leaves it unread.
    ItemData data;
    data.item = item;
    GuestAddr ref = giveData(data);
    Runtime::threadCpu().call(b.callbacks[2], {b.handle, item, message, ref});
    takeData(ref);
}

B32BrowserItem *objectFor(Browser &b, uint32_t number) {
    B32BrowserItem *&item = b.items[number];
    if (!item) {
        item = [[B32BrowserItem alloc] init];
        item->number = number;
    }
    return item;
}
const std::vector<uint32_t> &childrenOf(Browser &b, uint32_t container) {
    static const std::vector<uint32_t> none;
    auto it = b.children.find(container);
    return it == b.children.end() ? none : it->second;
}
Column *columnOf(Browser &b, uint32_t property) {
    for (Column &column : b.columns)
        if (column.about.property == property) return &column;
    return nullptr;
}

// Merged by hand: the program's comparison need not be a strict order, which std::sort may run off the end with.
void sortItems(Browser &b, std::vector<uint32_t> &items) {
    if (!b.callbacks[1] || !b.sortProperty || items.size() < 2) return;
    auto before = [&](uint32_t x, uint32_t y) {
        if (b.order == 2) std::swap(x, y);
        return uint8_t(Runtime::threadCpu().call(b.callbacks[1], {b.handle, x, y, b.sortProperty})) != 0;
    };
    std::vector<uint32_t> merged(items.size());
    for (size_t width = 1; width < items.size(); width *= 2) {
        for (size_t start = 0; start < items.size(); start += 2 * width) {
            size_t left = start, middle = std::min(start + width, items.size()), right = middle, end = std::min(start + 2 * width, items.size());
            for (size_t at = start; at < end; at++)
                merged[at] = right < end && (left >= middle || before(items[right], items[left])) ? items[right++] : items[left++];
        }
        items.swap(merged);
    }
}
void sortContainer(Browser &b, uint32_t container, bool deep) {
    auto it = b.children.find(container);
    if (it == b.children.end()) return;
    std::vector<uint32_t> items = it->second;
    notify(b, container, kSorting);
    sortItems(b, items);
    if (items.size() == b.children[container].size()) b.children[container] = items;
    notify(b, container, kSorted);
    if (deep)
        for (uint32_t item : items) sortContainer(b, item, true);
}

// The outline as the lists here have it.
void showSelection(Browser &b) {
    NSMutableIndexSet *rows = [NSMutableIndexSet indexSet];
    for (uint32_t item : b.selection) {
        NSInteger row = [b.outline rowForItem:objectFor(b, item)];
        if (row >= 0) [rows addIndex:NSUInteger(row)];
    }
    b.quiet++;
    [b.outline selectRowIndexes:rows byExtendingSelection:NO];
    b.quiet--;
}
void reload(Browser &b) {
    if (!b.dirty) return;
    b.dirty = false;
    b.quiet++;
    [b.outline reloadData];
    for (uint32_t item : std::set<uint32_t>(b.open))
        if (b.parent.count(item) && ![b.outline isItemExpanded:objectFor(b, item)]) [b.outline expandItem:objectFor(b, item)];
    b.quiet--;
    showSelection(b);
}

void selectItems(Browser &b, std::set<uint32_t> now) {
    std::set<uint32_t> was = b.selection;
    if (now == was) return;
    b.selection = now;
    for (uint32_t item : was)
        if (!now.count(item)) notify(b, item, kDeselected);
    for (uint32_t item : now)
        if (!was.count(item)) notify(b, item, kSelected);
    notify(b, 0, kSelectionSet);
}

NSString *dateText(int64_t seconds) {
    constexpr int64_t k1904 = 3061152000;  // from 1904 to AppKit's 2001
    NSTimeInterval local = NSTimeInterval(seconds - k1904);
    NSDate *date = [NSDate dateWithTimeIntervalSinceReferenceDate:local - [NSTimeZone.localTimeZone secondsFromGMT]];
    return [NSDateFormatter localizedStringFromDate:date dateStyle:NSDateFormatterShortStyle timeStyle:NSDateFormatterShortStyle];
}

}  // namespace

@interface B32BrowserView : NSScrollView <NSOutlineViewDataSource, NSOutlineViewDelegate> {
  @public
    Browser *browser;
}
@end

// A text cell with an icon in front of its text: kDataBrowserIconAndTextType ('ticn') and kDataBrowserIconType ('icnr').
@interface B32IconCell : NSTextFieldCell
@property(nonatomic, retain) NSImage *icon;
@end
@implementation B32IconCell
- (id)copyWithZone:(NSZone *)zone {
    B32IconCell *copy = [super copyWithZone:zone];
    copy->_icon = [_icon retain];
    return copy;
}
- (void)dealloc {
    [_icon release];
    [super dealloc];
}
- (void)drawInteriorWithFrame:(NSRect)frame inView:(NSView *)view {
    if (!self.icon) return [super drawInteriorWithFrame:frame inView:view];
    const CGFloat size = std::min<CGFloat>(16, frame.size.height - 1);
    [self.icon drawInRect:NSMakeRect(frame.origin.x + 1, frame.origin.y + (frame.size.height - size) / 2, size, size) fromRect:NSZeroRect
                operation:NSCompositingOperationSourceOver fraction:self.enabled ? 1 : 0.5 respectFlipped:YES hints:nil];
    frame.origin.x += size + 3, frame.size.width -= size + 3;
    [super drawInteriorWithFrame:frame inView:view];
}
@end

namespace {
void changed(Browser &b) {
    if (b.dirty) return;
    b.dirty = true;
    B32BrowserView *view = (B32BrowserView *)b.outline.enclosingScrollView;
    if (![view isKindOfClass:[B32BrowserView class]]) return;
    [view retain];
    dispatch_async(dispatch_get_main_queue(), ^{
        reload(*view->browser);
        [view release];
    });
}
NSCell *cellFor(uint32_t type) {
    switch (type) {
    case 'chbx': {
        NSButtonCell *cell = [[[NSButtonCell alloc] initTextCell:@""] autorelease];
        [cell setButtonType:NSButtonTypeSwitch];
        cell.imagePosition = NSImageOnly;
        return cell;
    }
    case 'menu': {
        NSPopUpButtonCell *cell = [[[NSPopUpButtonCell alloc] initTextCell:@"" pullsDown:NO] autorelease];
        cell.bordered = NO;
        return cell;
    }
    case 'sldr': return [[[NSSliderCell alloc] init] autorelease];
    case 'prog':
    case 'rank': {
        auto *cell = [[[NSLevelIndicatorCell alloc] initWithLevelIndicatorStyle:type == 'rank' ? NSLevelIndicatorStyleRelevancy
                                                                                                : NSLevelIndicatorStyleContinuousCapacity] autorelease];
        return cell;
    }
    default: {
        NSTextFieldCell *cell = [[[B32IconCell alloc] initTextCell:@""] autorelease];
        cell.lineBreakMode = NSLineBreakByTruncatingTail;
        cell.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
        return cell;
    }
    }
}
bool isText(uint32_t type) { return type == 'text' || type == 'ticn' || type == 'date' || type == kCustom || type == 'icnr'; }

void sortIndicator(Browser &b) {
    for (Column &column : b.columns) {
        bool sorted = column.about.property == b.sortProperty && (column.about.flags & kSortable);
        [b.outline setIndicatorImage:sorted ? [NSImage imageNamed:b.order == 2 ? @"NSDescendingSortIndicator" : @"NSAscendingSortIndicator"] : nil
                       inTableColumn:column.column];
        if (sorted) b.outline.highlightedTableColumn = column.column;
    }
}
void applySelectionFlags(Browser &b) {
    b.outline.allowsMultipleSelection = !(b.selectionFlags & kOnlyOne);
    b.outline.allowsEmptySelection = !(b.selectionFlags & kNeverEmpty);
}
void addColumn(Browser &b, const BrowserColumn &about, uint32_t position) {
    NSString *name = [NSString stringWithFormat:@"%u", about.property];
    NSTableColumn *column = [[[NSTableColumn alloc] initWithIdentifier:name] autorelease];
    column.title = about.title ?: @"";
    CGFloat least = std::max(1, about.minimum), most = about.maximum > 0 ? std::max(about.maximum, about.minimum) : 10000;
    column.minWidth = least;
    column.maxWidth = most;
    column.width = std::min(most, std::max<CGFloat>(least, b.columnWidth));
    column.editable = (about.flags & kMutable) != 0;
    column.dataCell = cellFor(about.type);
    NSTextAlignment alignment = about.alignment == -1 ? NSTextAlignmentRight : about.alignment == 1 ? NSTextAlignmentCenter : NSTextAlignmentLeft;
    column.headerCell.alignment = alignment;
    if (isText(about.type)) ((NSCell *)column.dataCell).alignment = alignment;
    [b.outline addTableColumn:column];
    Column made{about, column};
    made.about.title = [about.title copy];
    if (position < b.columns.size()) {
        [b.outline moveColumn:b.outline.numberOfColumns - 1 toColumn:NSInteger(position)];
        b.columns.insert(b.columns.begin() + position, made);
    } else {
        b.columns.push_back(made);
    }
    if (b.disclosure == about.property) b.outline.outlineTableColumn = column;
    if (about.type == kCustom) {
        static bool said = false;
        if (!said) log("data browser: a custom column shows its text only (HIDataBrowser's drawItemCallback isn't called)");
        said = true;
    }
}
}  // namespace

@implementation B32BrowserView
- (void)dealloc {
    browser->outline.delegate = nil;
    browser->outline.dataSource = nil;
    for (auto &entry : browser->items) [entry.second release];
    for (Column &column : browser->columns) [column.about.title release];
    [browser->outline release];
    delete browser;
    [super dealloc];
}
- (NSInteger)outlineView:(NSOutlineView *)outline numberOfChildrenOfItem:(id)item {
    return NSInteger(childrenOf(*browser, item ? ((B32BrowserItem *)item)->number : browser->target).size());
}
- (id)outlineView:(NSOutlineView *)outline child:(NSInteger)index ofItem:(id)item {
    const auto &items = childrenOf(*browser, item ? ((B32BrowserItem *)item)->number : browser->target);
    return objectFor(*browser, index >= 0 && size_t(index) < items.size() ? items[size_t(index)] : 0);
}
- (BOOL)outlineView:(NSOutlineView *)outline isItemExpandable:(id)item {
    if (!browser->disclosure && browser->style == kListView) return NO;
    return itemFlag(*browser, ((B32BrowserItem *)item)->number, kContainer, false);
}
- (Column *)columnFor:(NSTableColumn *)column {
    return column ? columnOf(*browser, uint32_t([(NSString *)column.identifier longLongValue])) : nullptr;
}
- (id)outlineView:(NSOutlineView *)outline objectValueForTableColumn:(NSTableColumn *)tableColumn byItem:(id)item {
    Column *column = [self columnFor:tableColumn];
    if (!column) return nil;
    ItemData data;
    if (!itemData(*browser, ((B32BrowserItem *)item)->number, column->about.property, data)) return nil;
    switch (column->about.type) {
    case 'chbx': return @(data.button == 2 ? NSControlStateValueMixed : data.button ? NSControlStateValueOn : NSControlStateValueOff);
    case 'menu': return @(data.value - 1);
    case 'sldr': case 'prog': case 'rank': return @(data.value);
    case 'date': return data.dated ? dateText(data.seconds) : data.text;
    default: return data.text ?: data.dated ? dateText(data.seconds) : @"";
    }
}
- (void)outlineView:(NSOutlineView *)outline willDisplayCell:(NSCell *)cell forTableColumn:(NSTableColumn *)tableColumn item:(id)item {
    Column *column = [self columnFor:tableColumn];
    if (!column) return;
    uint32_t number = ((B32BrowserItem *)item)->number, type = column->about.type;
    cell.enabled = browser->active && itemFlag(*browser, number, kActive, true);
    if ((type == 'ticn' || type == 'icnr') && [cell isKindOfClass:B32IconCell.class]) {
        ItemData shown;
        ((B32IconCell *)cell).icon = itemData(*browser, number, column->about.property, shown) && shown.icon ? b32::appkit::iconImage(shown.icon) : nil;
    }
    if (type != 'menu' && type != 'sldr' && type != 'prog' && type != 'rank') return;
    ItemData data;
    if (!itemData(*browser, number, column->about.property, data)) return;
    if (type == 'menu') {
        NSMenu *menu = carbonMenu(data.menu);
        ((NSPopUpButtonCell *)cell).menu = menu ? [[menu copy] autorelease] : [[[NSMenu alloc] init] autorelease];
        [(NSPopUpButtonCell *)cell selectItemAtIndex:data.value - 1];
    } else if (type == 'sldr') {
        ((NSSliderCell *)cell).minValue = data.minimum;
        ((NSSliderCell *)cell).maxValue = data.maximum;
    } else {
        ((NSLevelIndicatorCell *)cell).minValue = data.minimum;
        ((NSLevelIndicatorCell *)cell).maxValue = data.maximum;
    }
}
- (BOOL)outlineView:(NSOutlineView *)outline shouldEditTableColumn:(NSTableColumn *)tableColumn item:(id)item {
    Column *column = [self columnFor:tableColumn];
    uint32_t number = ((B32BrowserItem *)item)->number;
    if (!column || !(column->about.flags & kMutable) || !isText(column->about.type) || !itemFlag(*browser, number, kEditable, false)) return NO;
    browser->editItem = number;
    browser->editProperty = column->about.property;
    notify(*browser, number, kEditStarted);
    return YES;
}
- (void)outlineView:(NSOutlineView *)outline setObjectValue:(id)value forTableColumn:(NSTableColumn *)tableColumn byItem:(id)item {
    Column *column = [self columnFor:tableColumn];
    if (!column) return;
    uint32_t number = ((B32BrowserItem *)item)->number;
    ItemData data;
    if (isText(column->about.type)) data.text = [value isKindOfClass:[NSString class]] ? value : [value description];
    else if (column->about.type == 'chbx') data.button = uint16_t([value integerValue] == NSControlStateValueMixed ? 2 : [value integerValue] ? 1 : 0);
    else data.value = int32_t([value integerValue]) + (column->about.type == 'menu' ? 1 : 0);
    itemData(*browser, number, column->about.property, data, true);
    if (browser->editItem == number) {
        browser->editItem = browser->editProperty = 0;
        notify(*browser, number, kEditStopped);
    }
    changed(*browser);
}
- (void)outlineViewSelectionDidChange:(NSNotification *)note {
    if (browser->quiet) return;
    std::set<uint32_t> now;
    NSOutlineView *outline = browser->outline;
    for (NSUInteger row = outline.selectedRowIndexes.firstIndex; row != NSNotFound; row = [outline.selectedRowIndexes indexGreaterThanIndex:row])
        if (B32BrowserItem *item = [outline itemAtRow:NSInteger(row)]) now.insert(item->number);
    selectItems(*browser, now);
}
// The program adds a container's items as it is opened, before the outline counts them.
- (void)outlineViewItemWillExpand:(NSNotification *)note {
    uint32_t number = ((B32BrowserItem *)note.userInfo[@"NSObject"])->number;
    if (browser->quiet || !browser->open.insert(number).second) return;
    notify(*browser, number, kUserToggled);
    notify(*browser, number, kOpened);
}
- (void)outlineViewItemDidCollapse:(NSNotification *)note {
    uint32_t number = ((B32BrowserItem *)note.userInfo[@"NSObject"])->number;
    if (browser->quiet || !browser->open.erase(number)) return;
    notify(*browser, number, kUserToggled);
    notify(*browser, number, kClosing);
    notify(*browser, number, kClosed);
}
- (void)outlineView:(NSOutlineView *)outline didClickTableColumn:(NSTableColumn *)tableColumn {
    Column *column = [self columnFor:tableColumn];
    if (!column || !(column->about.flags & kSortable)) return;
    if (browser->sortProperty == column->about.property) browser->order = browser->order == 2 ? 1 : 2;
    else browser->sortProperty = column->about.property, browser->order = column->about.order == 2 ? 2 : 1;
    sortIndicator(*browser);
    sortContainer(*browser, browser->target, true);
    changed(*browser);
    notify(*browser, 0, kUserState);
}
- (void)doubleClicked:(id)sender {
    B32BrowserItem *item = browser->outline.clickedRow >= 0 ? [browser->outline itemAtRow:browser->outline.clickedRow] : nil;
    if (item) notify(*browser, item->number, kDoubleClicked);
}
@end

NSView *b32::appkit::makeBrowserView(CGRect frame, const BrowserAbout &about) {
    B32BrowserView *view = [[[B32BrowserView alloc] initWithFrame:frame] autorelease];
    auto *b = view->browser = new Browser;
    b->outline = [[NSOutlineView alloc] initWithFrame:NSMakeRect(0, 0, view.contentSize.width, view.contentSize.height)];
    b->style = about.style ? about.style : kListView;
    b->selectionFlags = about.selectionFlags;
    if (about.rowHeight) b->rowHeight = about.rowHeight;
    b->outline.style = NSTableViewStylePlain;
    b->outline.intercellSpacing = NSMakeSize(3, 0);
    b->outline.rowHeight = b->rowHeight;
    b->outline.columnAutoresizingStyle = NSTableViewNoColumnAutoresizing;
    b->outline.autosaveExpandedItems = NO;
    b->outline.outlineTableColumn = nil;
    b->outline.dataSource = view;
    b->outline.delegate = view;
    b->outline.target = view;
    b->outline.doubleAction = @selector(doubleClicked:);
    view.borderType = NSBezelBorder;
    view.hasVerticalScroller = view.hasHorizontalScroller = YES;
    view.autohidesScrollers = YES;
    view.documentView = b->outline;
    applySelectionFlags(*b);
    for (const BrowserColumn &column : about.columns) addColumn(*b, column, UINT32_MAX);
    if (b->style == kColumnView) {
        BrowserColumn only;
        only.property = kSelf;
        only.type = 'ticn';
        only.minimum = 40;
        b->columnWidth = uint16_t(std::max<CGFloat>(100, frame.size.width - 20));
        addColumn(*b, only, UINT32_MAX);
        b->outline.headerView = nil;
        b->outline.outlineTableColumn = b->columns[0].column;
        b->disclosure = kSelf;
    }
    return view;
}

namespace {

Browser *browserOf(GuestAddr handle) {
    NSView *view = carbonControlView(handle);
    if (![view isKindOfClass:[B32BrowserView class]]) return nullptr;
    Browser *b = ((B32BrowserView *)view)->browser;
    b->handle = handle;
    return b;
}
// The call's work on the main thread, with the browser its first argument names.
void withBrowser(Call &c, const std::function<int32_t(Browser &)> &work) {
    Browser *b = browserOf(c.args.ptr());
    if (!b) return c.ret(uint32_t(kParamErr));
    __block int32_t result = 0;
    const auto *todo = &work;
    carbonOnMainThread(^{ result = (*todo)(*b); });
    c.ret(uint32_t(result));
}
std::vector<uint32_t> itemList(Call &c, uint32_t count, GuestAddr items) {
    std::vector<uint32_t> list;
    for (uint32_t i = 0; i < count; i++) list.push_back(items ? c.mem.read<uint32_t>(items + i * 4) : i + 1);
    return list;
}
uint32_t stateOf(Browser &b, uint32_t item) { return (b.selection.count(item) ? 1u : 0u) | (b.open.count(item) ? 2u : 0u); }
void collect(Browser &b, uint32_t container, bool deep, uint32_t state, std::vector<uint32_t> &out) {
    for (uint32_t item : childrenOf(b, container)) {
        if (state == 0xffffffffu || (state ? (stateOf(b, item) & state) == state : stateOf(b, item) == 0)) out.push_back(item);
        if (deep) collect(b, item, true, state, out);
    }
}
uint32_t rootOf(Browser &b, uint32_t container) { return container ? container : b.target; }
void removeItem(Browser &b, uint32_t item, std::vector<uint32_t> &gone) {
    for (uint32_t child : std::vector<uint32_t>(childrenOf(b, item))) removeItem(b, child, gone);
    b.children.erase(item);
    if (auto it = b.parent.find(item); it != b.parent.end()) {
        auto &siblings = b.children[it->second];
        siblings.erase(std::remove(siblings.begin(), siblings.end(), item), siblings.end());
        b.parent.erase(it);
    }
    b.open.erase(item);
    gone.push_back(item);
}
void writeByte(Call &c, GuestAddr at, bool value) {
    if (at) c.mem.write<uint8_t>(at, value ? 1 : 0);
}

}  // namespace

// OSStatus CreateDataBrowserControl(WindowRef, const Rect *, DataBrowserViewStyle, ControlRef *).
B32_THUNK(_CreateDataBrowserControl) {
    GuestAddr window = c.args.ptr(), rect = c.args.ptr();
    BrowserAbout about;
    about.style = c.args.u32();
    GuestAddr out = c.args.ptr();
    int16_t edge[4] = {};
    for (uint32_t i = 0; rect && i < 4; i++) edge[i] = c.mem.read<int16_t>(rect + i * 2);
    CGRect frame = CGRectMake(edge[1], edge[0], edge[3] - edge[1], edge[2] - edge[0]);
    GuestAddr handle = makeCarbonControl(c, window, ^NSView *{ return makeBrowserView(frame, about); });
    if (out) c.mem.write<uint32_t>(out, handle);
    c.ret(handle ? 0 : uint32_t(kParamErr));
}

// --- callbacks: { UInt32 version, then the procedures }. The caller sets the version ---------------
namespace {
std::set<GuestAddr> dropBrowsers;  // the ones with a callback for drops
void clearCallbacks(Call &c, int count) {
    GuestAddr at = c.args.ptr();
    for (int i = 0; at && i < count; i++) c.mem.write<uint32_t>(at + 4 + uint32_t(i) * 4, 0);
    c.ret(at ? 0 : uint32_t(kParamErr));
}
void readCallbacks(Call &c, bool custom, bool set) {
    Browser *b = browserOf(c.args.ptr());
    GuestAddr at = c.args.ptr();
    if (!b || !at) return c.ret(uint32_t(kParamErr));
    uint32_t *held = custom ? b->custom : b->callbacks;
    for (int i = 0; i < (custom ? kCustomCallbacks : kCallbacks); i++) {
        if (set) held[i] = c.mem.read<uint32_t>(at + 4 + uint32_t(i) * 4);
        else c.mem.write<uint32_t>(at + 4 + uint32_t(i) * 4, held[i]);
    }
    if (!set) c.mem.write<uint32_t>(at, 0);
    if (set && !custom) carbonOnMainThread(^{ changed(*b); });
    c.ret(0);
    if (set && !custom && b->callbacks[4]) dropBrowsers.insert(b->handle);
}
}  // namespace
// A drop on a Data Browser whose callbacks have the two for it: acceptDragCallback (4), and receiveDragCallback (5) when that returns true, each with the drag and the item under
// the pointer (kDataBrowserNoItem, 0, beside the items). EdgeSounds RatHole's list is filled that way alone.
bool b32::appkit::dataBrowserDrop(GuestAddr window, double x, double y, GuestAddr drag) {
    const GuestAddr handle = dragControlAt(window, x, y, dropBrowsers);
    Browser *b = handle ? browserOf(handle) : nullptr;
    if (!b || !b->callbacks[4] || !b->callbacks[5]) return false;
    __block uint32_t item = 0;
    NSOutlineView *outline = b->outline;
    void (^find)(void) = ^{
        const NSPoint at = [outline convertPoint:[outline.window convertPointFromScreen:dragScreenPoint(NSMakePoint(x, y))] fromView:nil];
        const NSInteger row = [outline rowAtPoint:at];
        if (row >= 0) item = ((B32BrowserItem *)[outline itemAtRow:row])->number;
    };
    if (NSThread.isMainThread) find();
    else dispatch_sync(dispatch_get_main_queue(), find);
    const uint32_t accept = b->callbacks[4], receive = b->callbacks[5];
    if (!(uint32_t(Runtime::threadCpu().call(accept, {handle, drag, item})) & 0xff)) return false;
    return (uint32_t(Runtime::threadCpu().call(receive, {handle, drag, item})) & 0xff) != 0;
}
B32_THUNK(_InitDataBrowserCallbacks) { clearCallbacks(c, kCallbacks); }
B32_THUNK(_InitDataBrowserCustomCallbacks) { clearCallbacks(c, kCustomCallbacks); }
B32_THUNK(_SetDataBrowserCallbacks) { readCallbacks(c, false, true); }
B32_THUNK(_GetDataBrowserCallbacks) { readCallbacks(c, false, false); }
B32_THUNK(_SetDataBrowserCustomCallbacks) { readCallbacks(c, true, true); }
B32_THUNK(_GetDataBrowserCustomCallbacks) { readCallbacks(c, true, false); }

// --- items ------------------------------------------------------------------------------------------
// (browser, container, count, const DataBrowserItemID *, preSortProperty): numbers from 1 with no list.
B32_THUNK(_AddDataBrowserItems) {
    withBrowser(c, [&](Browser &b) {
        uint32_t container = rootOf(b, c.args.u32()), count = c.args.u32();
        std::vector<uint32_t> items = itemList(c, count, c.args.ptr()), added;
        for (uint32_t item : items) {
            if (!item || b.parent.count(item)) continue;
            b.parent[item] = container;
            b.children[container].push_back(item);
            added.push_back(item);
        }
        if (added.empty() && !items.empty()) return kNotAdded;
        for (uint32_t item : added) notify(b, item, kAdded);
        std::vector<uint32_t> sorted = b.children[container];
        sortItems(b, sorted);
        if (sorted.size() == b.children[container].size()) b.children[container] = sorted;
        changed(b);
        return 0;
    });
}
// The same arguments. With no list, or a count of 0, every item of the container.
B32_THUNK(_RemoveDataBrowserItems) {
    withBrowser(c, [&](Browser &b) {
        uint32_t container = rootOf(b, c.args.u32()), count = c.args.u32();
        GuestAddr list = c.args.ptr();
        std::vector<uint32_t> items = list && count ? itemList(c, count, list) : childrenOf(b, container), gone;
        for (uint32_t item : items)
            if (b.parent.count(item)) removeItem(b, item, gone);
        if (gone.empty() && !items.empty()) return kNotFound;
        std::set<uint32_t> left = b.selection;
        for (uint32_t item : gone) left.erase(item);
        selectItems(b, left);
        for (uint32_t item : gone) notify(b, item, kRemoved);
        changed(b);
        return 0;
    });
}
B32_THUNK(_UpdateDataBrowserItems) {
    withBrowser(c, [&](Browser &b) {
        uint32_t container = rootOf(b, c.args.u32()), count = c.args.u32();
        GuestAddr list = c.args.ptr();
        uint32_t preSort = c.args.u32();
        (void)count, (void)list;
        if (b.sortProperty && preSort != b.sortProperty) {
            std::vector<uint32_t> sorted = childrenOf(b, container);
            sortItems(b, sorted);
            if (sorted.size() == childrenOf(b, container).size() && !sorted.empty()) b.children[container] = sorted;
        }
        changed(b);
        return 0;
    });
}
B32_THUNK(_OpenDataBrowserContainer) {
    withBrowser(c, [&](Browser &b) {
        uint32_t container = c.args.u32();
        if (container && !b.parent.count(container)) return kNotFound;
        if (b.open.insert(container).second) notify(b, container, kOpened);
        changed(b);
        return 0;
    });
}
B32_THUNK(_CloseDataBrowserContainer) {
    withBrowser(c, [&](Browser &b) {
        uint32_t container = c.args.u32();
        if (!b.open.count(container)) return 0;
        notify(b, container, kClosing);
        b.open.erase(container);
        b.quiet++;
        reload(b);
        [b.outline collapseItem:objectFor(b, container)];
        b.quiet--;
        notify(b, container, kClosed);
        return 0;
    });
}
B32_THUNK(_SortDataBrowserContainer) {
    withBrowser(c, [&](Browser &b) {
        uint32_t container = rootOf(b, c.args.u32());
        sortContainer(b, container, c.args.u32() & 0xff);
        changed(b);
        return 0;
    });
}
// (browser, container, recurse, state, Handle items), the count, and a call for each.
B32_THUNK(_GetDataBrowserItems) {
    withBrowser(c, [&](Browser &b) {
        uint32_t container = rootOf(b, c.args.u32());
        bool deep = c.args.u32() & 0xff;
        uint32_t state = c.args.u32();
        GuestAddr handle = c.args.ptr();
        std::vector<uint32_t> found;
        collect(b, container, deep, state, found);
        if (!handle) return kParamErr;
        setHandleSize(c, handle, uint32_t(found.size() * 4));
        GuestAddr data = c.mem.read<uint32_t>(handle);
        for (size_t i = 0; data && i < found.size(); i++) c.mem.write<uint32_t>(data + uint32_t(i) * 4, found[i]);
        return 0;
    });
}
B32_THUNK(_GetDataBrowserItemCount) {
    withBrowser(c, [&](Browser &b) {
        uint32_t container = rootOf(b, c.args.u32());
        bool deep = c.args.u32() & 0xff;
        uint32_t state = c.args.u32();
        GuestAddr out = c.args.ptr();
        std::vector<uint32_t> found;
        collect(b, container, deep, state, found);
        if (out) c.mem.write<uint32_t>(out, uint32_t(found.size()));
        return 0;
    });
}
B32_THUNK(_ForEachDataBrowserItem) {
    withBrowser(c, [&](Browser &b) {
        uint32_t container = rootOf(b, c.args.u32());
        bool deep = c.args.u32() & 0xff;
        uint32_t state = c.args.u32();
        GuestAddr callback = c.args.ptr(), user = c.args.ptr();
        std::vector<uint32_t> found;
        collect(b, container, deep, state, found);
        for (uint32_t item : found)
            if (callback) Runtime::threadCpu().call(callback, {item, stateOf(b, item), user});
        return 0;
    });
}
B32_THUNK(_IsDataBrowserItemSelected) {
    Browser *b = browserOf(c.args.ptr());
    c.ret(b && b->selection.count(c.args.u32()) ? 1 : 0);
}
B32_THUNK(_GetDataBrowserItemState) {
    withBrowser(c, [&](Browser &b) {
        uint32_t item = c.args.u32();
        GuestAddr out = c.args.ptr();
        if (!b.parent.count(item)) return kNotFound;
        if (out) c.mem.write<uint32_t>(out, stateOf(b, item));
        return 0;
    });
}
// (browser, item, property, UInt8 options): scrolled to, and selected unless the option bit 1 is set.
B32_THUNK(_RevealDataBrowserItem) {
    withBrowser(c, [&](Browser &b) {
        uint32_t item = c.args.u32();
        c.args.u32();
        uint32_t options = c.args.u32() & 0xff;
        if (!b.parent.count(item)) return kNotFound;
        reload(b);
        NSInteger row = [b.outline rowForItem:objectFor(b, item)];
        if (row >= 0) [b.outline scrollRowToVisible:row];
        if (!(options & 2) && !b.selection.count(item)) {
            selectItems(b, {item});
            showSelection(b);
        }
        return 0;
    });
}
// (browser, count, const DataBrowserItemID *, operation): 0 adds, 1 assigns, 2 toggles, 3 removes.
B32_THUNK(_SetDataBrowserSelectedItems) {
    withBrowser(c, [&](Browser &b) {
        uint32_t count = c.args.u32();
        GuestAddr list = c.args.ptr();
        uint32_t operation = c.args.u32();
        std::vector<uint32_t> items = list ? itemList(c, count, list) : std::vector<uint32_t>();
        std::set<uint32_t> now = operation == 1 ? std::set<uint32_t>() : b.selection;
        for (uint32_t item : items) {
            if (!b.parent.count(item)) continue;
            if (operation == 3 || (operation == 2 && now.count(item))) now.erase(item);
            else now.insert(item);
        }
        selectItems(b, now);
        reload(b);
        showSelection(b);
        return 0;
    });
}
B32_THUNK(_GetDataBrowserSelectionAnchor) {
    withBrowser(c, [&](Browser &b) {
        GuestAddr first = c.args.ptr(), last = c.args.ptr();
        reload(b);
        NSIndexSet *rows = b.outline.selectedRowIndexes;
        B32BrowserItem *top = rows.count ? [b.outline itemAtRow:NSInteger(rows.firstIndex)] : nil;
        B32BrowserItem *bottom = rows.count ? [b.outline itemAtRow:NSInteger(rows.lastIndex)] : nil;
        if (first) c.mem.write<uint32_t>(first, top ? top->number : 0);
        if (last) c.mem.write<uint32_t>(last, bottom ? bottom->number : 0);
        return 0;
    });
}
// (browser, direction, extend): the row above (0) or below (1) the selection.
B32_THUNK(_MoveDataBrowserSelectionAnchor) {
    withBrowser(c, [&](Browser &b) {
        uint32_t direction = c.args.u32();
        bool extend = c.args.u32() & 0xff;
        reload(b);
        NSIndexSet *rows = b.outline.selectedRowIndexes;
        NSInteger row = direction == 0 ? (rows.count ? NSInteger(rows.firstIndex) - 1 : b.outline.numberOfRows - 1)
                                       : direction == 1 ? (rows.count ? NSInteger(rows.lastIndex) + 1 : 0) : -1;
        if (row < 0 || row >= b.outline.numberOfRows) return 0;
        std::set<uint32_t> now = extend ? b.selection : std::set<uint32_t>();
        now.insert(((B32BrowserItem *)[b.outline itemAtRow:row])->number);
        selectItems(b, now);
        showSelection(b);
        [b.outline scrollRowToVisible:row];
        return 0;
    });
}
// The item whose container's items are at the top. A container is opened as it becomes the target.
B32_THUNK(_SetDataBrowserTarget) {
    withBrowser(c, [&](Browser &b) {
        uint32_t target = c.args.u32();
        if (target == b.target) return 0;
        b.target = target;
        changed(b);
        if (target && b.open.insert(target).second) notify(b, target, kOpened);
        notify(b, target, kTarget);
        return 0;
    });
}

// --- values set and read back ----------------------------------------------------------------------
namespace {
template <typename T> void setValue(Call &c, T Browser::*field, void (*apply)(Browser &) = nullptr) {
    withBrowser(c, [&](Browser &b) {
        b.*field = T(c.args.u32());
        if (apply) apply(b);
        return 0;
    });
}
template <typename T> void getValue(Call &c, T Browser::*field) {
    withBrowser(c, [&](Browser &b) {
        if (GuestAddr out = c.args.ptr()) c.mem.write<T>(out, b.*field);
        return 0;
    });
}
void setFlag(Call &c, bool Browser::*field, void (*apply)(Browser &) = nullptr) {
    withBrowser(c, [&](Browser &b) {
        b.*field = (c.args.u32() & 0xff) != 0;
        if (apply) apply(b);
        return 0;
    });
}
void getFlag(Call &c, bool Browser::*field) {
    withBrowser(c, [&](Browser &b) {
        writeByte(c, c.args.ptr(), b.*field);
        return 0;
    });
}
void resort(Browser &b) {
    sortIndicator(b);
    sortContainer(b, b.target, true);
    changed(b);
}
}  // namespace
B32_THUNK(_GetDataBrowserTarget) { getValue(c, &Browser::target); }
B32_THUNK(_SetDataBrowserViewStyle) { setValue(c, &Browser::style); }
B32_THUNK(_GetDataBrowserViewStyle) { getValue(c, &Browser::style); }
B32_THUNK(_SetDataBrowserSortProperty) { setValue(c, &Browser::sortProperty, resort); }
B32_THUNK(_GetDataBrowserSortProperty) { getValue(c, &Browser::sortProperty); }
B32_THUNK(_SetDataBrowserSortOrder) {
    withBrowser(c, [&](Browser &b) {
        uint32_t order = c.args.u32() & 0xffff;
        if (order == b.order) return 0;
        b.order = order;
        resort(b);
        return 0;
    });
}
B32_THUNK(_GetDataBrowserSortOrder) {
    withBrowser(c, [&](Browser &b) {
        if (GuestAddr out = c.args.ptr()) c.mem.write<uint16_t>(out, uint16_t(b.order));
        return 0;
    });
}
B32_THUNK(_SetDataBrowserSelectionFlags) { setValue(c, &Browser::selectionFlags, applySelectionFlags); }
B32_THUNK(_GetDataBrowserSelectionFlags) { getValue(c, &Browser::selectionFlags); }
B32_THUNK(_SetDataBrowserTableViewHiliteStyle) { setValue(c, &Browser::hilite); }
B32_THUNK(_GetDataBrowserTableViewHiliteStyle) { getValue(c, &Browser::hilite); }
B32_THUNK(_SetDataBrowserActiveItems) { setFlag(c, &Browser::active, changed); }
B32_THUNK(_GetDataBrowserActiveItems) { getFlag(c, &Browser::active); }
B32_THUNK(_SetDataBrowserListViewUsePlainBackground) { setFlag(c, &Browser::plain); }
B32_THUNK(_GetDataBrowserListViewUsePlainBackground) { getFlag(c, &Browser::plain); }
B32_THUNK(_SetDataBrowserColumnViewDisplayType) { setValue(c, &Browser::displayType); }
B32_THUNK(_GetDataBrowserColumnViewDisplayType) { getValue(c, &Browser::displayType); }
B32_THUNK(_SetDataBrowserTableViewRowHeight) {
    setValue(c, &Browser::rowHeight, +[](Browser &b) { b.outline.rowHeight = std::max<CGFloat>(1, b.rowHeight); });
}
B32_THUNK(_GetDataBrowserTableViewRowHeight) { getValue(c, &Browser::rowHeight); }
B32_THUNK(_SetDataBrowserTableViewColumnWidth) {
    setValue(c, &Browser::columnWidth, +[](Browser &b) {
        for (Column &column : b.columns) column.column.width = b.columnWidth;
    });
}
B32_THUNK(_GetDataBrowserTableViewColumnWidth) { getValue(c, &Browser::columnWidth); }
B32_THUNK(_SetDataBrowserListViewHeaderBtnHeight) {
    setValue(c, &Browser::headerHeight, +[](Browser &b) {
        if (!b.headerHeight) b.outline.headerView = nil;
    });
}
B32_THUNK(_GetDataBrowserListViewHeaderBtnHeight) { getValue(c, &Browser::headerHeight); }
namespace {
// Attribute 1 << 1 has rows of alternating colors, 1 << 2 lines between the columns.
void applyAttributes(Browser &b) {
    b.outline.usesAlternatingRowBackgroundColors = (b.attributes & 2) != 0;
    b.outline.gridStyleMask = b.attributes & 4 ? NSTableViewSolidVerticalGridLineMask : NSTableViewGridNone;
}
}  // namespace
B32_THUNK(_DataBrowserChangeAttributes) {
    withBrowser(c, [&](Browser &b) {
        uint32_t add = c.args.u32(), remove = c.args.u32();
        b.attributes = (b.attributes & ~remove) | add;
        applyAttributes(b);
        return 0;
    });
}
B32_THUNK(_DataBrowserGetAttributes) { getValue(c, &Browser::attributes); }
B32_THUNK(_DataBrowserSetMetric) { c.ret(0); }
B32_THUNK(_SetDataBrowserHasScrollBars) {
    withBrowser(c, [&](Browser &b) {
        b.horizontal = c.args.u32() & 0xff;
        b.vertical = c.args.u32() & 0xff;
        b.outline.enclosingScrollView.hasHorizontalScroller = b.horizontal;
        b.outline.enclosingScrollView.hasVerticalScroller = b.vertical;
        return 0;
    });
}
B32_THUNK(_GetDataBrowserHasScrollBars) {
    withBrowser(c, [&](Browser &b) {
        writeByte(c, c.args.ptr(), b.horizontal);
        writeByte(c, c.args.ptr(), b.vertical);
        return 0;
    });
}
B32_THUNK(_SetDataBrowserScrollPosition) {
    withBrowser(c, [&](Browser &b) {
        uint32_t top = c.args.u32(), left = c.args.u32();
        reload(b);
        [b.outline scrollPoint:NSMakePoint(left, top)];
        return 0;
    });
}
B32_THUNK(_GetDataBrowserScrollPosition) {
    withBrowser(c, [&](Browser &b) {
        GuestAddr top = c.args.ptr(), left = c.args.ptr();
        NSPoint at = b.outline.enclosingScrollView.contentView.bounds.origin;
        if (top) c.mem.write<uint32_t>(top, uint32_t(std::max(0.0, at.y)));
        if (left) c.mem.write<uint32_t>(left, uint32_t(std::max(0.0, at.x)));
        return 0;
    });
}
B32_THUNK(_SetDataBrowserScrollBarInset) { c.ret(0); }
B32_THUNK(_GetDataBrowserScrollBarInset) {
    withBrowser(c, [&](Browser &) {
        if (GuestAddr out = c.args.ptr()) c.mem.write<uint64_t>(out, 0);
        return 0;
    });
}
// A dictionary of the columns' places and widths a program saves. An empty one, and nothing set from one.
B32_THUNK(_GetDataBrowserUserState) {
    c.args.ptr();
    if (GuestAddr out = c.args.ptr()) c.mem.write<uint32_t>(out, c.rt.bridge().toGuest([[NSDictionary alloc] init]));
    c.ret(0);
}
B32_THUNK(_SetDataBrowserUserState) { c.ret(0); }

// --- editing ---------------------------------------------------------------------------------------
B32_THUNK(_SetDataBrowserEditItem) {
    withBrowser(c, [&](Browser &b) {
        uint32_t item = c.args.u32(), property = c.args.u32();
        reload(b);
        if (!item) {
            [b.outline.window endEditingFor:nil];
            b.editItem = b.editProperty = 0;
            return 0;
        }
        Column *column = columnOf(b, property);
        NSInteger row = [b.outline rowForItem:objectFor(b, item)];
        if (row < 0) return kNotFound;
        if (!column) return kPropertyNotFound;
        [b.outline editColumn:[b.outline.tableColumns indexOfObject:column->column] row:row withEvent:nil select:YES];
        return 0;
    });
}
B32_THUNK(_GetDataBrowserEditItem) {
    withBrowser(c, [&](Browser &b) {
        GuestAddr item = c.args.ptr(), property = c.args.ptr();
        if (item) c.mem.write<uint32_t>(item, b.editItem);
        if (property) c.mem.write<uint32_t>(property, b.editProperty);
        return 0;
    });
}
B32_THUNK(_SetDataBrowserEditText) {
    withBrowser(c, [&](Browser &b) {
        NSString *text = c.rt.bridge().toHost(c.args.ptr());
        if (!b.outline.currentEditor) return kNotFound;
        b.outline.currentEditor.string = text ?: @"";
        return 0;
    });
}
B32_THUNK(_CopyDataBrowserEditText) {
    withBrowser(c, [&](Browser &b) {
        GuestAddr out = c.args.ptr();
        NSText *editor = b.outline.currentEditor;
        if (out) c.mem.write<uint32_t>(out, editor ? c.rt.bridge().toGuest([editor.string copy]) : 0);
        return editor ? 0 : kNotFound;
    });
}
B32_THUNK(_EnableDataBrowserEditCommand) { c.ret(0); }
B32_THUNK(_ExecuteDataBrowserEditCommand) { c.ret(uint32_t(kParamErr)); }

// --- rows and columns ------------------------------------------------------------------------------
B32_THUNK(_RemoveDataBrowserTableViewColumn) {
    withBrowser(c, [&](Browser &b) {
        uint32_t property = c.args.u32();
        for (auto it = b.columns.begin(); it != b.columns.end(); ++it) {
            if (it->about.property != property) continue;
            if (b.outline.outlineTableColumn == it->column) b.outline.outlineTableColumn = nil;
            [b.outline removeTableColumn:it->column];
            [it->about.title release];
            b.columns.erase(it);
            return 0;
        }
        return kPropertyNotFound;
    });
}
B32_THUNK(_GetDataBrowserTableViewColumnCount) {
    withBrowser(c, [&](Browser &b) {
        if (GuestAddr out = c.args.ptr()) c.mem.write<uint32_t>(out, uint32_t(b.columns.size()));
        return 0;
    });
}
B32_THUNK(_SetDataBrowserTableViewNamedColumnWidth) {
    withBrowser(c, [&](Browser &b) {
        Column *column = columnOf(b, c.args.u32());
        uint16_t width = uint16_t(c.args.u32());
        if (!column) return kPropertyNotFound;
        column->column.width = width;
        return 0;
    });
}
B32_THUNK(_GetDataBrowserTableViewNamedColumnWidth) {
    withBrowser(c, [&](Browser &b) {
        Column *column = columnOf(b, c.args.u32());
        GuestAddr out = c.args.ptr();
        if (!column) return kPropertyNotFound;
        if (out) c.mem.write<uint16_t>(out, uint16_t(column->column.width));
        return 0;
    });
}
B32_THUNK(_SetDataBrowserTableViewItemRowHeight) { c.ret(0); }
B32_THUNK(_GetDataBrowserTableViewItemRowHeight) {
    withBrowser(c, [&](Browser &b) {
        c.args.u32();
        if (GuestAddr out = c.args.ptr()) c.mem.write<uint16_t>(out, b.rowHeight);
        return 0;
    });
}
B32_THUNK(_SetDataBrowserTableViewGeometry) {
    withBrowser(c, [&](Browser &b) {
        b.variableColumns = c.args.u32() & 0xff;
        b.variableRows = c.args.u32() & 0xff;
        return 0;
    });
}
B32_THUNK(_GetDataBrowserTableViewGeometry) {
    withBrowser(c, [&](Browser &b) {
        writeByte(c, c.args.ptr(), b.variableColumns);
        writeByte(c, c.args.ptr(), b.variableRows);
        return 0;
    });
}
B32_THUNK(_GetDataBrowserTableViewItemID) {
    withBrowser(c, [&](Browser &b) {
        uint32_t row = c.args.u32();
        GuestAddr out = c.args.ptr();
        reload(b);
        B32BrowserItem *item = row < uint32_t(b.outline.numberOfRows) ? [b.outline itemAtRow:NSInteger(row)] : nil;
        if (!item) return kNotFound;
        if (out) c.mem.write<uint32_t>(out, item->number);
        return 0;
    });
}
B32_THUNK(_GetDataBrowserTableViewItemRow) {
    withBrowser(c, [&](Browser &b) {
        uint32_t item = c.args.u32();
        GuestAddr out = c.args.ptr();
        reload(b);
        NSInteger row = b.parent.count(item) ? [b.outline rowForItem:objectFor(b, item)] : -1;
        if (row < 0) return kNotFound;
        if (out) c.mem.write<uint32_t>(out, uint32_t(row));
        return 0;
    });
}
B32_THUNK(_SetDataBrowserTableViewItemRow) {
    withBrowser(c, [&](Browser &b) {
        uint32_t item = c.args.u32(), row = c.args.u32();
        auto it = b.parent.find(item);
        if (it == b.parent.end()) return kNotFound;
        auto &siblings = b.children[it->second];
        siblings.erase(std::remove(siblings.begin(), siblings.end(), item), siblings.end());
        siblings.insert(siblings.begin() + std::min<size_t>(row, siblings.size()), item);
        changed(b);
        return 0;
    });
}
B32_THUNK(_GetDataBrowserTableViewColumnPosition) {
    withBrowser(c, [&](Browser &b) {
        Column *column = columnOf(b, c.args.u32());
        GuestAddr out = c.args.ptr();
        if (!column) return kPropertyNotFound;
        if (out) c.mem.write<uint32_t>(out, uint32_t([b.outline.tableColumns indexOfObject:column->column]));
        return 0;
    });
}
B32_THUNK(_SetDataBrowserTableViewColumnPosition) {
    withBrowser(c, [&](Browser &b) {
        Column *column = columnOf(b, c.args.u32());
        uint32_t position = c.args.u32();
        if (!column) return kPropertyNotFound;
        [b.outline moveColumn:NSInteger([b.outline.tableColumns indexOfObject:column->column])
                     toColumn:std::min<NSInteger>(position, b.outline.numberOfColumns - 1)];
        return 0;
    });
}
B32_THUNK(_GetDataBrowserTableViewColumnProperty) {
    withBrowser(c, [&](Browser &b) {
        uint32_t position = c.args.u32();
        GuestAddr out = c.args.ptr();
        if (position >= uint32_t(b.outline.numberOfColumns)) return kPropertyNotFound;
        if (out) c.mem.write<uint32_t>(out, uint32_t([(NSString *)b.outline.tableColumns[position].identifier longLongValue]));
        return 0;
    });
}
B32_THUNK(_GetDataBrowserPropertyFlags) {
    withBrowser(c, [&](Browser &b) {
        Column *column = columnOf(b, c.args.u32());
        GuestAddr out = c.args.ptr();
        if (!column) return kPropertyNotFound;
        if (out) c.mem.write<uint32_t>(out, column->about.flags);
        return 0;
    });
}
B32_THUNK(_SetDataBrowserPropertyFlags) {
    withBrowser(c, [&](Browser &b) {
        Column *column = columnOf(b, c.args.u32());
        if (!column) return kPropertyNotFound;
        column->about.flags = c.args.u32();
        column->column.editable = (column->about.flags & kMutable) != 0;
        return 0;
    });
}
// The columns made as wide as their list, in proportion.
B32_THUNK(_AutoSizeDataBrowserListViewColumns) {
    withBrowser(c, [&](Browser &b) {
        CGFloat total = 0, room = b.outline.enclosingScrollView.contentSize.width - 3 * CGFloat(b.columns.size());
        for (Column &column : b.columns) total += column.column.width;
        for (Column &column : b.columns)
            if (total > 0 && room > 0) column.column.width = column.column.width * room / total;
        return 0;
    });
}
// DataBrowserListViewColumnDesc, packed to 2 bytes: { propertyID, propertyType, propertyFlags }, then the header's
// { version, UInt16 minimumWidth, maximumWidth, SInt16 titleOffset, CFStringRef title, UInt16 initialOrder, a
// ControlFontStyleRec (24 bytes, its justification at 10, used when flag 0x40 is set) and a ControlButtonContentInfo }.
namespace {
void readHeader(Call &c, GuestAddr header, BrowserColumn &about) {
    about.minimum = c.mem.read<uint16_t>(header + 4);
    about.maximum = c.mem.read<uint16_t>(header + 6);
    NSString *title = c.rt.bridge().toHost(c.mem.read<uint32_t>(header + 10));
    about.title = [title isKindOfClass:[NSString class]] ? title : @"";
    about.order = c.mem.read<uint16_t>(header + 14);
    if (c.mem.read<int16_t>(header + 16) & 0x40) about.alignment = c.mem.read<int16_t>(header + 26);
}
}  // namespace
B32_THUNK(_AddDataBrowserListViewColumn) {
    withBrowser(c, [&](Browser &b) {
        GuestAddr desc = c.args.ptr();
        uint32_t position = c.args.u32();
        if (!desc) return kParamErr;
        BrowserColumn about;
        about.property = c.mem.read<uint32_t>(desc);
        about.type = c.mem.read<uint32_t>(desc + 4);
        about.flags = c.mem.read<uint32_t>(desc + 8);
        readHeader(c, desc + 12, about);
        if (columnOf(b, about.property)) return kParamErr;
        addColumn(b, about, position);
        changed(b);
        return 0;
    });
}
B32_THUNK(_GetDataBrowserListViewHeaderDesc) {
    withBrowser(c, [&](Browser &b) {
        Column *column = columnOf(b, c.args.u32());
        GuestAddr out = c.args.ptr();
        if (!column) return kPropertyNotFound;
        if (!out) return kParamErr;
        for (uint32_t i = 0; i < 46; i += 2) c.mem.write<uint16_t>(out + i, 0);
        c.mem.write<uint16_t>(out + 4, uint16_t(column->about.minimum));
        c.mem.write<uint16_t>(out + 6, uint16_t(column->about.maximum));
        c.mem.write<uint32_t>(out + 10, c.rt.bridge().toGuest([column->about.title copy]));
        c.mem.write<uint16_t>(out + 14, uint16_t(column->about.order));
        return 0;
    });
}
B32_THUNK(_SetDataBrowserListViewHeaderDesc) {
    withBrowser(c, [&](Browser &b) {
        Column *column = columnOf(b, c.args.u32());
        GuestAddr header = c.args.ptr();
        if (!column) return kPropertyNotFound;
        if (!header) return kParamErr;
        NSString *old = column->about.title;
        readHeader(c, header, column->about);
        column->about.title = [column->about.title copy];
        [old release];
        column->column.title = column->about.title;
        [b.outline.headerView setNeedsDisplay:YES];
        return 0;
    });
}
B32_THUNK(_SetDataBrowserListViewDisclosureColumn) {
    withBrowser(c, [&](Browser &b) {
        b.disclosure = c.args.u32();
        b.expandableRows = c.args.u32() & 0xff;
        Column *column = columnOf(b, b.disclosure);
        b.outline.outlineTableColumn = column ? column->column : nil;
        changed(b);
        return 0;
    });
}
B32_THUNK(_GetDataBrowserListViewDisclosureColumn) {
    withBrowser(c, [&](Browser &b) {
        GuestAddr column = c.args.ptr(), rows = c.args.ptr();
        if (column) c.mem.write<uint32_t>(column, b.disclosure);
        writeByte(c, rows, b.expandableRows);
        return 0;
    });
}
// (browser, item, property, part, Rect *): the cell's place in the window's content.
B32_THUNK(_GetDataBrowserItemPartBounds) {
    withBrowser(c, [&](Browser &b) {
        uint32_t item = c.args.u32(), property = c.args.u32();
        c.args.u32();
        GuestAddr out = c.args.ptr();
        reload(b);
        Column *column = columnOf(b, property);
        NSInteger row = b.parent.count(item) ? [b.outline rowForItem:objectFor(b, item)] : -1;
        if (row < 0) return kNotFound;
        NSRect cell = column ? [b.outline frameOfCellAtColumn:NSInteger([b.outline.tableColumns indexOfObject:column->column]) row:row]
                             : [b.outline rectOfRow:row];
        cell = [b.outline convertRect:cell toView:b.outline.window.contentView];
        const int16_t edges[4] = {int16_t(NSMinY(cell)), int16_t(NSMinX(cell)), int16_t(NSMaxY(cell)), int16_t(NSMaxX(cell))};
        for (uint32_t i = 0; out && i < 4; i++) c.mem.write<int16_t>(out + i * 2, edges[i]);
        return 0;
    });
}
B32_THUNK(_GetDataBrowserColumnViewPathLength) {
    withBrowser(c, [&](Browser &) {
        if (GuestAddr out = c.args.ptr()) c.mem.write<uint32_t>(out, 0);
        return 0;
    });
}

// --- a cell's data, set by the program's callback or read by it ------------------------------------
namespace {
ItemData *dataOf(Call &c) {
    auto it = given.find(c.args.ptr());
    if (it != given.end()) return it->second;
    c.ret(uint32_t(kInvalidData));
    return nullptr;
}
template <typename T> void setData(Call &c, T ItemData::*field) {
    if (ItemData *data = dataOf(c)) {
        data->*field = T(c.args.u32());
        c.ret(0);
    }
}
template <typename T> void getData(Call &c, T ItemData::*field) {
    if (ItemData *data = dataOf(c)) {
        if (GuestAddr out = c.args.ptr()) c.mem.write<T>(out, data->*field);
        c.ret(0);
    }
}
}  // namespace
B32_THUNK(_SetDataBrowserItemDataText) {
    if (ItemData *data = dataOf(c)) {
        NSString *text = c.rt.bridge().toHost(c.args.ptr());
        data->text = [text isKindOfClass:[NSString class]] ? [[text copy] autorelease] : nil;
        c.ret(0);
    }
}
B32_THUNK(_GetDataBrowserItemDataText) {
    if (ItemData *data = dataOf(c)) {
        if (GuestAddr out = c.args.ptr()) c.mem.write<uint32_t>(out, data->text ? c.rt.bridge().toGuest([data->text copy]) : 0);
        c.ret(0);
    }
}
B32_THUNK(_SetDataBrowserItemDataIcon) { setData(c, &ItemData::icon); }
B32_THUNK(_GetDataBrowserItemDataIcon) { getData(c, &ItemData::icon); }
B32_THUNK(_SetDataBrowserItemDataValue) { setData(c, &ItemData::value); }
B32_THUNK(_GetDataBrowserItemDataValue) { getData(c, &ItemData::value); }
B32_THUNK(_SetDataBrowserItemDataMinimum) { setData(c, &ItemData::minimum); }
B32_THUNK(_GetDataBrowserItemDataMinimum) { getData(c, &ItemData::minimum); }
B32_THUNK(_SetDataBrowserItemDataMaximum) { setData(c, &ItemData::maximum); }
B32_THUNK(_GetDataBrowserItemDataMaximum) { getData(c, &ItemData::maximum); }
B32_THUNK(_SetDataBrowserItemDataMenuRef) { setData(c, &ItemData::menu); }
B32_THUNK(_GetDataBrowserItemDataMenuRef) { getData(c, &ItemData::menu); }
B32_THUNK(_SetDataBrowserItemDataDrawState) { setData(c, &ItemData::drawState); }
B32_THUNK(_GetDataBrowserItemDataDrawState) { getData(c, &ItemData::drawState); }
B32_THUNK(_SetDataBrowserItemDataButtonValue) { setData(c, &ItemData::button); }
B32_THUNK(_GetDataBrowserItemDataButtonValue) { getData(c, &ItemData::button); }
B32_THUNK(_SetDataBrowserItemDataIconTransform) { setData(c, &ItemData::transform); }
B32_THUNK(_GetDataBrowserItemDataIconTransform) { getData(c, &ItemData::transform); }
B32_THUNK(_SetDataBrowserItemDataItemID) { setData(c, &ItemData::itemNumber); }
B32_THUNK(_GetDataBrowserItemDataItemID) { getData(c, &ItemData::itemNumber); }
B32_THUNK(_GetDataBrowserItemDataProperty) { getData(c, &ItemData::property); }
B32_THUNK(_SetDataBrowserItemDataBooleanValue) {
    if (ItemData *data = dataOf(c)) {
        data->boolean = c.args.u32() & 0xff;
        c.ret(0);
    }
}
B32_THUNK(_GetDataBrowserItemDataBooleanValue) {
    if (ItemData *data = dataOf(c)) {
        writeByte(c, c.args.ptr(), data->boolean);
        c.ret(0);
    }
}
B32_THUNK(_SetDataBrowserItemDataDateTime) {
    if (ItemData *data = dataOf(c)) {
        data->seconds = int64_t(c.args.u32());
        data->dated = true;
        c.ret(0);
    }
}
B32_THUNK(_GetDataBrowserItemDataDateTime) {
    if (ItemData *data = dataOf(c)) {
        if (GuestAddr out = c.args.ptr()) c.mem.write<uint32_t>(out, uint32_t(data->seconds));
        c.ret(0);
    }
}
B32_THUNK(_SetDataBrowserItemDataLongDateTime) {
    if (ItemData *data = dataOf(c)) {
        if (GuestAddr in = c.args.ptr()) data->seconds = c.mem.read<int64_t>(in);
        data->dated = true;
        c.ret(0);
    }
}
B32_THUNK(_GetDataBrowserItemDataLongDateTime) {
    if (ItemData *data = dataOf(c)) {
        if (GuestAddr out = c.args.ptr()) c.mem.write<int64_t>(out, data->seconds);
        c.ret(0);
    }
}
B32_THUNK(_SetDataBrowserItemDataRGBColor) {
    if (ItemData *data = dataOf(c)) {
        GuestAddr in = c.args.ptr();
        for (uint32_t i = 0; in && i < 3; i++) data->color[i] = c.mem.read<uint16_t>(in + i * 2);
        c.ret(0);
    }
}
B32_THUNK(_GetDataBrowserItemDataRGBColor) {
    if (ItemData *data = dataOf(c)) {
        GuestAddr out = c.args.ptr();
        for (uint32_t i = 0; out && i < 3; i++) c.mem.write<uint16_t>(out + i * 2, data->color[i]);
        c.ret(0);
    }
}
