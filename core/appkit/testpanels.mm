// B32_PANEL_FILE=path (more than one with a line break between), for a test run with no one at the screen: an open panel
// is not shown and has those files as its answer, a panel for folders only has the first folder among them, or the home folder's
// Desktop, and a save panel its suggested name there.
// Cocoa programs' panels are the Mac's (NSOpenPanel, NSSavePanel), and Navigation Services' use them too
// (carbon_files.mm), so replacing the panel's methods here is enough for both. Without the variable nothing changes.

#import <AppKit/AppKit.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <objc/message.h>
#import <objc/runtime.h>

#include "core/Log.h"

#include <cstdlib>
#include <initializer_list>

namespace {

NSArray<NSURL *> *answersOf(NSSavePanel *panel) {
    if (![panel isKindOfClass:NSOpenPanel.class]) {
        NSString *name = panel.nameFieldStringValue.length ? panel.nameFieldStringValue : @"Untitled";
        NSString *type = panel.allowedContentTypes.firstObject.preferredFilenameExtension;
        if (type.length && !name.pathExtension.length) name = [name stringByAppendingPathExtension:type];
        return @[[NSURL fileURLWithPath:[NSHomeDirectory() stringByAppendingPathComponent:[@"Desktop/" stringByAppendingString:name]]]];
    }
    if (!static_cast<NSOpenPanel *>(panel).canChooseFiles) {  // a folder to save in, or to read (GrandPerspective)
        for (NSString *path in [@(getenv("B32_PANEL_FILE")) componentsSeparatedByString:@"\n"]) {
            BOOL folder = NO;
            if ([NSFileManager.defaultManager fileExistsAtPath:path isDirectory:&folder] && folder) return @[[NSURL fileURLWithPath:path isDirectory:YES]];
        }
        return @[[NSURL fileURLWithPath:[NSHomeDirectory() stringByAppendingPathComponent:@"Desktop"] isDirectory:YES]];
    }
    NSMutableArray<NSURL *> *urls = [NSMutableArray array];
    for (NSString *path in [@(getenv("B32_PANEL_FILE")) componentsSeparatedByString:@"\n"])
        if (path.length) [urls addObject:[NSURL fileURLWithPath:path]];
    return urls;
}
NSInteger answer(NSSavePanel *panel) {
    b32::log("B32_PANEL_FILE: %s panel answered with %s", [panel isKindOfClass:NSOpenPanel.class] ? "an open" : "a save",
             answersOf(panel).firstObject.path.UTF8String ?: "nothing");
    return NSModalResponseOK;
}
void later(void (^work)()) { dispatch_async(dispatch_get_main_queue(), work); }

void replace(const char *selector, const char *types, id block) {
    IMP imp = imp_implementationWithBlock(block);
    for (Class cls : {NSSavePanel.class, NSOpenPanel.class}) class_replaceMethod(cls, sel_registerName(selector), imp, types);
}
// The sheets of 10.5 and before: -panelDidEnd:returnCode:contextInfo: on the delegate.
void endSheet(NSSavePanel *panel, id delegate, SEL ended, void *context) {
    later(^{
        const NSInteger code = answer(panel);
        if (delegate && ended) reinterpret_cast<void (*)(id, SEL, id, NSInteger, void *)>(objc_msgSend)(delegate, ended, panel, code, context);
    });
}

}  // namespace

namespace b32::appkit {
void startTestPanels() {
    if (!getenv("B32_PANEL_FILE")) return;
    replace("URL", "@@:", ^NSURL *(NSSavePanel *p) { return answersOf(p).firstObject; });
    replace("URLs", "@@:", ^NSArray *(NSSavePanel *p) { return answersOf(p); });
    replace("filename", "@@:", ^NSString *(NSSavePanel *p) { return answersOf(p).firstObject.path; });
    replace("filenames", "@@:", ^NSArray *(NSSavePanel *p) { return [answersOf(p) valueForKey:@"path"]; });
    replace("runModal", "q@:", ^NSInteger(NSSavePanel *p) { return answer(p); });
    replace("runModalForDirectory:file:", "q@:@@", ^NSInteger(NSSavePanel *p, id, id) { return answer(p); });
    replace("runModalForDirectory:file:types:", "q@:@@@", ^NSInteger(NSSavePanel *p, id, id, id) { return answer(p); });
    replace("runModalForTypes:", "q@:@", ^NSInteger(NSSavePanel *p, id) { return answer(p); });
    replace("beginWithCompletionHandler:", "v@:@?", ^(NSSavePanel *p, void (^done)(NSInteger)) { later(^{ done(answer(p)); }); });
    // File > Open in a document program. Today's NSDocumentController does not read the panel's URLs in its completion block, and it opened an
    // empty list, in a native program too.
    class_replaceMethod(NSDocumentController.class, sel_registerName("beginOpenPanelWithCompletionHandler:"),
                        imp_implementationWithBlock(^(NSDocumentController *, void (^done)(NSArray *)) {
                            later(^{
                                NSOpenPanel *panel = [NSOpenPanel openPanel];
                                panel.canChooseFiles = YES;
                                answer(panel);
                                done(answersOf(panel));
                            });
                        }),
                        "v@:@?");
    replace("beginSheetModalForWindow:completionHandler:", "v@:@@?",
            ^(NSSavePanel *p, id, void (^done)(NSInteger)) { later(^{ done(answer(p)); }); });
    replace("beginSheetForDirectory:file:modalForWindow:modalDelegate:didEndSelector:contextInfo:", "v@:@@@@:^v",
            ^(NSSavePanel *p, id, id, id, id delegate, SEL ended, void *context) { endSheet(p, delegate, ended, context); });
    replace("beginSheetForDirectory:file:types:modalForWindow:modalDelegate:didEndSelector:contextInfo:", "v@:@@@@@:^v",
            ^(NSSavePanel *p, id, id, id, id, id delegate, SEL ended, void *context) { endSheet(p, delegate, ended, context); });
    replace("beginForDirectory:file:types:modelessDelegate:didEndSelector:contextInfo:", "v@:@@@@:^v",
            ^(NSSavePanel *p, id, id, id, id delegate, SEL ended, void *context) { endSheet(p, delegate, ended, context); });
}
}  // namespace b32::appkit
