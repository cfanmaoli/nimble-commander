// Copyright (C) 2026 The Das Commander contributors. Subject to GNU General Public License version 3.
#include "Tests.h"
#include <CUI/CommandPopover.h>
#include <Base/KeyCodes.h>

#define PREFIX "NCCommandPopover input "

// Exercise the real controller without opening a popup or relying on the test process being the foreground app.
// This test-only protocol exposes methods already implemented by the private controller, not a second input model.
@protocol NCCommandPopoverInputUTController <NSTextFieldDelegate>
- (instancetype)initWithPopover:(NCCommandPopover *)_popover andTitle:(NSString *)_title;
- (bool)processKeyDown:(NSEvent *)_event;
@end

@interface NCCommandPopoverInputUTTarget : NSObject
@property(nonatomic) NSUInteger calls;
- (void)chosen:(id)_sender;
@end

@implementation NCCommandPopoverInputUTTarget
@synthesize calls;

- (void)chosen:(id) [[maybe_unused]] _sender
{
    ++self.calls;
}
@end

namespace {

struct PopoverInputContext {
    NCCommandPopover *popover;
    NSViewController<NCCommandPopoverInputUTController> *controller;
    NSWindow *window;
    NSTextField *field = nil;
    NSTableView *table = nil;
    NCCommandPopoverInputUTTarget *target;

    explicit PopoverInputContext(bool _focus_search = false)
    {
        [NSApplication sharedApplication];
        popover = [[NCCommandPopover alloc] initWithTitle:@"Search folders"];
        popover.focusesSearchField = _focus_search;
        popover.allowsNumericHotkeys = false;
        popover.allowsSpacesInSearch = true;
        popover.hoverSelectsRowsOnlyOnMovement = true;
        target = [[NCCommandPopoverInputUTTarget alloc] init];
        for( NSString *title in @[@"Documents", @"Downloads"] ) {
            NCCommandPopoverItem *const item = [[NCCommandPopoverItem alloc] init];
            item.title = title;
            item.target = target;
            item.action = @selector(chosen:);
            [popover addItem:item];
        }

        controller = [static_cast<NSViewController<NCCommandPopoverInputUTController> *>(
            [NSClassFromString(@"NCCommandPopoverViewController") alloc]) initWithPopover:popover
                                                                                 andTitle:@"Search folders"];
        window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0., 0., 480., 320.)
                                             styleMask:NSWindowStyleMaskBorderless
                                               backing:NSBackingStoreBuffered
                                                 defer:true];
        window.releasedWhenClosed = false;
        window.contentView = controller.view;
        for( NSView *view in controller.view.subviews ) {
            if( [view isKindOfClass:NSTextField.class] )
                field = static_cast<NSTextField *>(view);
            if( [view isKindOfClass:NSScrollView.class] )
                table = static_cast<NSTableView *>(static_cast<NSScrollView *>(view).documentView);
        }
        [controller viewDidAppear];
    }

    ~PopoverInputContext() { [window close]; }
};

NSEvent *BackspaceEvent()
{
    return [NSEvent keyEventWithType:NSEventTypeKeyDown
                            location:NSZeroPoint
                       modifierFlags:0
                           timestamp:0.
                        windowNumber:0
                             context:nil
                          characters:@"\x7f"
         charactersIgnoringModifiers:@"\x7f"
                           isARepeat:false
                             keyCode:nc::base::keycodes::kVK_Delete];
}

} // namespace

TEST_CASE(PREFIX "Search focus is opt-in")
{
    NCCommandPopover *const defaults = [[NCCommandPopover alloc] initWithTitle:@"Search"];
    CHECK_FALSE(defaults.focusesSearchField);

    SECTION("Existing callers keep the table focus")
    {
        const PopoverInputContext ctx;
        REQUIRE(ctx.table != nil);
        CHECK(ctx.window.firstResponder == ctx.table);
    }
    SECTION("A palette starts in AppKit's field editor")
    {
        const PopoverInputContext ctx{true};
        REQUIRE(ctx.field != nil);
        REQUIRE(ctx.field.currentEditor != nil);
        CHECK(ctx.window.firstResponder == ctx.field.currentEditor);
    }
}

TEST_CASE(PREFIX "List backspace deletes a whole composed character")
{
    const PopoverInputContext ctx;
    REQUIRE(ctx.field != nil);
    NSString *suffix = nil;
    SECTION("Surrogate pair")
    {
        suffix = @"😀";
    }
    SECTION("Combining mark")
    {
        suffix = @"e\u0301";
    }
    SECTION("Emoji with skin tone and a joiner")
    {
        suffix = @"👩🏽‍💻";
    }
    ctx.field.stringValue = [@"x" stringByAppendingString:suffix];
    REQUIRE([ctx.controller processKeyDown:BackspaceEvent()]);
    CHECK([ctx.field.stringValue isEqualToString:@"x"]);
    REQUIRE([ctx.controller processKeyDown:BackspaceEvent()]);
    CHECK([ctx.field.stringValue isEqualToString:@""]);
    CHECK_FALSE([ctx.controller processKeyDown:BackspaceEvent()]);
}

TEST_CASE(PREFIX "Marked text keeps Return Escape and arrows in the input method")
{
    const PopoverInputContext ctx{true};
    REQUIRE(ctx.field != nil);
    NSTextView *const editor = static_cast<NSTextView *>(ctx.field.currentEditor);
    REQUIRE(editor != nil);
    [editor setMarkedText:@"に" selectedRange:NSMakeRange(1, 0) replacementRange:NSMakeRange(NSNotFound, 0)];
    REQUIRE(editor.hasMarkedText);
    const NSInteger selection = ctx.table.selectedRow;
    for( SEL command :
         { @selector(insertNewline:), @selector(cancelOperation:), @selector(moveUp:), @selector(moveDown:) } ) {
        CHECK_FALSE([ctx.controller control:ctx.field textView:editor doCommandBySelector:command]);
        CHECK(ctx.table.selectedRow == selection);
        CHECK(ctx.target.calls == 0);
        CHECK(editor.hasMarkedText);
    }
}

TEST_CASE(PREFIX "Committed search text still permits keyboard selection and activation")
{
    const PopoverInputContext ctx{true};
    REQUIRE(ctx.field != nil);
    NSTextView *const editor = static_cast<NSTextView *>(ctx.field.currentEditor);
    REQUIRE(editor != nil);
    [editor insertText:@"Do" replacementRange:NSMakeRange(NSNotFound, 0)];
    REQUIRE([ctx.field.stringValue isEqualToString:@"Do"]);
    REQUIRE_FALSE(editor.hasMarkedText);
    REQUIRE(ctx.table.numberOfRows == 2);
    REQUIRE(ctx.table.selectedRow == 0);
    CHECK([ctx.controller control:ctx.field textView:editor doCommandBySelector:@selector(moveDown:)]);
    CHECK(ctx.table.selectedRow == 1);
    CHECK([ctx.controller control:ctx.field textView:editor doCommandBySelector:@selector(moveUp:)]);
    CHECK(ctx.table.selectedRow == 0);
    CHECK([ctx.controller control:ctx.field textView:editor doCommandBySelector:@selector(insertNewline:)]);
    CHECK(ctx.target.calls == 1);
}

#undef PREFIX
