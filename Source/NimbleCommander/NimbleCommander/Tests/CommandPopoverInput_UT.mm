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
- (void)moveSelectionToSectionBy:(long)_direction;
- (void)moveSelectionToSectionEndBy:(long)_direction;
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

    // A title starting with '#' adds a section header with the rest of the title.
    explicit PopoverInputContext(bool _focus_search = false,
                                 NSArray<NSString *> *_titles = @[@"Documents", @"Downloads"])
    {
        [NSApplication sharedApplication];
        popover = [[NCCommandPopover alloc] initWithTitle:@"Search folders"];
        popover.focusesSearchField = _focus_search;
        popover.allowsNumericHotkeys = false;
        popover.allowsSpacesInSearch = true;
        popover.hoverSelectsRowsOnlyOnMovement = true;
        target = [[NCCommandPopoverInputUTTarget alloc] init];
        for( NSString *title in _titles ) {
            if( [title hasPrefix:@"#"] ) {
                [popover addItem:[NCCommandPopoverItem sectionHeaderWithTitle:[title substringFromIndex:1]]];
                continue;
            }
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

TEST_CASE(PREFIX "Section navigation selects the first row of the next or previous section")
{
    // Rows: 0 Documents, 1 #Open With, 2 Finder, 3 Preview, 4 #Favorites, 5 Home, 6 #Empty, 7 #Commands, 8 Copy
    const PopoverInputContext ctx
    {
        true, @[
            @"Documents",
            @"#Open With",
            @"Finder",
            @"Preview",
            @"#Favorites",
            @"Home",
            @"#Empty",
            @"#Commands",
            @"Copy"
        ]
    };
    REQUIRE(ctx.table.numberOfRows == 9);
    REQUIRE(ctx.table.selectedRow == 0);
    const auto move = [&](long _direction) {
        [ctx.controller moveSelectionToSectionBy:_direction];
        return ctx.table.selectedRow;
    };
    // Down skips the rest of a section and a section without rows, and stops at the last section.
    CHECK(move(1) == 2);
    CHECK(move(1) == 5);
    CHECK(move(1) == 8);
    CHECK(move(1) == 8);
    CHECK(move(-1) == 5);

    // Up from inside a section goes to the previous section, the leading rows without a header form the first one.
    [ctx.table selectRowIndexes:[NSIndexSet indexSetWithIndex:3] byExtendingSelection:false];
    CHECK(move(-1) == 0);
    CHECK(move(-1) == 0);

    // Without a selection, Down starts at the first section and Up at the last one.
    [ctx.table deselectAll:nil];
    CHECK(move(1) == 0);
    [ctx.table deselectAll:nil];
    CHECK(move(-1) == 8);
    CHECK(ctx.target.calls == 0);
}

TEST_CASE(PREFIX "Section ends select the last or first row of the section, then of the next or previous one")
{
    // Rows: 0 Documents, 1 Desktop, 2 #Open With, 3 Finder, 4 Preview, 5 TextEdit, 6 #Empty, 7 #Commands, 8 Copy
    const PopoverInputContext ctx
    {
        true, @[
            @"Documents",
            @"Desktop",
            @"#Open With",
            @"Finder",
            @"Preview",
            @"TextEdit",
            @"#Empty",
            @"#Commands",
            @"Copy"
        ]
    };
    REQUIRE(ctx.table.numberOfRows == 9);
    REQUIRE(ctx.table.selectedRow == 0);
    const auto move = [&](long _direction) {
        [ctx.controller moveSelectionToSectionEndBy:_direction];
        return ctx.table.selectedRow;
    };
    const auto select = [&](long _row) {
        [ctx.table selectRowIndexes:[NSIndexSet indexSetWithIndex:_row] byExtendingSelection:false];
    };
    // Down goes to the end of the section, then to the end of the next one, skipping a section without rows.
    CHECK(move(1) == 1);
    CHECK(move(1) == 5);
    CHECK(move(1) == 8);
    CHECK(move(1) == 8);
    // Up goes to the start of the section, which is the previous one's start for a one-row section.
    CHECK(move(-1) == 3);
    CHECK(move(-1) == 0);
    CHECK(move(-1) == 0);

    // From the middle of a section.
    select(4);
    CHECK(move(1) == 5);
    select(4);
    CHECK(move(-1) == 3);

    // Without a selection, Down ends the first section and Up starts the last one.
    [ctx.table deselectAll:nil];
    CHECK(move(1) == 1);
    [ctx.table deselectAll:nil];
    CHECK(move(-1) == 8);
    CHECK(ctx.target.calls == 0);
}

TEST_CASE(PREFIX "Return with Option, Control or Command doesn't run the selected row")
{
    const PopoverInputContext ctx;
    REQUIRE(ctx.table.selectedRow == 0);
    const auto press_return = [&](NSEventModifierFlags _modifiers) {
        [ctx.table keyDown:[NSEvent keyEventWithType:NSEventTypeKeyDown
                                                  location:NSZeroPoint
                                             modifierFlags:_modifiers
                                                 timestamp:0.
                                              windowNumber:0
                                                   context:nil
                                                characters:@"\r"
                               charactersIgnoringModifiers:@"\r"
                                                 isARepeat:false
                                                   keyCode:nc::base::keycodes::kVK_Return]];
    };
    press_return(NSEventModifierFlagOption);
    press_return(NSEventModifierFlagControl);
    press_return(NSEventModifierFlagCommand);
    CHECK(ctx.target.calls == 0);
    press_return(0);
    CHECK(ctx.target.calls == 1);
}

#undef PREFIX
