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

NSEvent *KeyEvent(NSString *_chars, unsigned short _key_code, NSEventModifierFlags _modifiers = 0)
{
    return [NSEvent keyEventWithType:NSEventTypeKeyDown
                            location:NSZeroPoint
                       modifierFlags:_modifiers
                           timestamp:0.
                        windowNumber:0
                             context:nil
                          characters:_chars
         charactersIgnoringModifiers:_chars
                           isARepeat:false
                             keyCode:_key_code];
}

} // namespace

TEST_CASE(PREFIX "Search focus is opt-in")
{
    NCCommandPopover *const defaults = [[NCCommandPopover alloc] initWithTitle:@"Search"];
    CHECK_FALSE(defaults.focusesSearchField);

    {
        const PopoverInputContext ctx;
        REQUIRE(ctx.table != nil);
        CHECK(ctx.window.firstResponder == ctx.table);
    }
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
    NSEvent *const backspace = KeyEvent(@"\x7f", nc::base::keycodes::kVK_Delete);
    for( NSString *suffix in @[@"😀", @"e\u0301", @"👩🏽‍💻"] ) {
        ctx.field.stringValue = [@"x" stringByAppendingString:suffix];
        REQUIRE([ctx.controller processKeyDown:backspace]);
        CHECK([ctx.field.stringValue isEqualToString:@"x"]);
        REQUIRE([ctx.controller processKeyDown:backspace]);
        CHECK([ctx.field.stringValue isEqualToString:@""]);
        CHECK_FALSE([ctx.controller processKeyDown:backspace]);
    }
}

TEST_CASE(PREFIX "IME marked text stays in input method while committed text navigates and activates")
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

TEST_CASE(PREFIX "Section navigation and section ends skip headers and empty sections")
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
    const auto select = [&](long _row) {
        [ctx.table selectRowIndexes:[NSIndexSet indexSetWithIndex:_row] byExtendingSelection:false];
    };
    const auto next_section = [&](long _direction) {
        [ctx.controller moveSelectionToSectionBy:_direction];
        return ctx.table.selectedRow;
    };
    const auto section_end = [&](long _direction) {
        [ctx.controller moveSelectionToSectionEndBy:_direction];
        return ctx.table.selectedRow;
    };

    // Section jumps: first row of next/previous non-empty section, clamping at ends.
    CHECK(next_section(1) == 3);
    CHECK(next_section(1) == 8);
    CHECK(next_section(1) == 8);
    CHECK(next_section(-1) == 3);
    select(4);
    CHECK(next_section(-1) == 0);
    CHECK(next_section(-1) == 0);
    [ctx.table deselectAll:nil];
    CHECK(next_section(1) == 0);
    [ctx.table deselectAll:nil];
    CHECK(next_section(-1) == 8);

    // Section ends: end/start of current section, then end/start of adjacent non-empty section.
    select(0);
    CHECK(section_end(1) == 1);
    CHECK(section_end(1) == 5);
    CHECK(section_end(1) == 8);
    CHECK(section_end(1) == 8);
    CHECK(section_end(-1) == 3);
    CHECK(section_end(-1) == 0);
    CHECK(section_end(-1) == 0);
    select(4);
    CHECK(section_end(1) == 5);
    select(4);
    CHECK(section_end(-1) == 3);
    [ctx.table deselectAll:nil];
    CHECK(section_end(1) == 1);
    [ctx.table deselectAll:nil];
    CHECK(section_end(-1) == 8);
    CHECK(ctx.target.calls == 0);
}

TEST_CASE(PREFIX "Return with Option, Control or Command doesn't run the selected row")
{
    const PopoverInputContext ctx;
    REQUIRE(ctx.table.selectedRow == 0);
    for( const NSEventModifierFlags mods :
         {NSEventModifierFlagOption, NSEventModifierFlagControl, NSEventModifierFlagCommand} )
        [ctx.table keyDown:KeyEvent(@"\r", nc::base::keycodes::kVK_Return, mods)];
    CHECK(ctx.target.calls == 0);
    [ctx.table keyDown:KeyEvent(@"\r", nc::base::keycodes::kVK_Return, 0)];
    CHECK(ctx.target.calls == 1);
}

#undef PREFIX
