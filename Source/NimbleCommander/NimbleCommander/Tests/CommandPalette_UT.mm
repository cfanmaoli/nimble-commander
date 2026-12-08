// Copyright (C) 2026 The Das Commander contributors. Subject to GNU General Public License version 3.
#include "Tests.h"
#include <NimbleCommander/Bootstrap/Actions.h>
#include <NimbleCommander/States/FilePanels/Actions/OpenWithPicker.h>
#include <NimbleCommander/States/FilePanels/Actions/ShowCommandPalette.h>
#include <NimbleCommander/States/FilePanels/Actions/ShowGoToPalette.h>
#include <NimbleCommander/States/FilePanels/CommandPalette.h>
#include <NimbleCommander/States/FilePanels/FinderReveal.h>
#include <NimbleCommander/States/FilePanels/PanelAux.h>
#include <NimbleCommander/States/FilePanels/PanelControllerActionsDispatcher.h>
#include <NimbleCommander/Core/ActionsShortcutsManager.h>
#include <Base/algo.h>
#include <Config/ConfigImpl.h>
#include <Config/NonPersistentOverwritesStorage.h>
#include <Panel/PanelData.h>
#include <Utility/TemporaryFileStorageImpl.h>
#include <Utility/UTIImpl.h>
#include <VFS/VFSListingInput.h>

#include <dirent.h>
#include <ranges>

using namespace nc::panel::command_palette;

#define PREFIX "nc::panel::command_palette "

@interface NCCommandPaletteUTPanel : NSObject
- (instancetype)initWithItem:(VFSListingItem)_item;
@end

@implementation NCCommandPaletteUTPanel {
    VFSListingItem m_Item;
    nc::panel::data::Model m_Data;
}
- (instancetype)initWithItem:(VFSListingItem)_item
{
    self = [super init];
    if( self )
        m_Item = std::move(_item);
    return self;
}
- (instancetype)view
{
    return self;
}
- (NSWindow *)window
{
    return nil;
}
- (VFSListingItem)item
{
    return m_Item;
}
- (std::vector<VFSListingItem>)selectedEntriesOrFocusedEntryWithDotDot
{
    return {m_Item};
}
- (const nc::panel::data::Model &)data
{
    return m_Data;
}
@end

@interface NCCommandPaletteUTFolderSearch : NCPaletteFolderSearch
@end

@implementation NCCommandPaletteUTFolderSearch
- (NSArray<NCCommandPopoverItem *> *)itemsMatchingString:(NSString *)_search
{
    if( ![_search isEqualToString:@"/fixture"] && ![_search isEqualToString:@"copy"] )
        return @[];
    NCCommandPopoverItem *const item = [[NCCommandPopoverItem alloc] init];
    item.title = @"Copy folder fixture";
    return @[item];
}
@end

static NSEvent *PaletteKey(NSString *_key, unsigned short _key_code, NSEventModifierFlags _modifiers)
{
    return [NSEvent keyEventWithType:NSEventTypeKeyDown
                            location:NSZeroPoint
                       modifierFlags:_modifiers
                           timestamp:0
                        windowNumber:0
                             context:nil
                          characters:_key
         charactersIgnoringModifiers:_key
                           isARepeat:NO
                             keyCode:_key_code];
}

TEST_CASE(PREFIX "The palette defaults to Cmd+P and the panel alias can be reassigned from Escape")
{
    [NSApplication sharedApplication];
    using nc::utility::ActionShortcut;
    namespace priority = nc::panel::view::BiddingPriority;
    nc::config::ConfigImpl config{"{}", std::make_shared<nc::config::NonPersistentOverwritesStorage>("")};
    nc::core::ActionsShortcutsManager manager{
        nc::bootstrap::g_ActionsTags, nc::bootstrap::g_DefaultActionShortcuts, config};
    const auto commands = manager.ActionTagsFromShortcut(ActionShortcut{"⌘p"});
    REQUIRE(commands);
    REQUIRE(commands->size() == 1);
    CHECK(manager.ActionFromTag(commands->front()) == "menu.command.command_palette");
    const auto folder_commands = manager.ActionTagsFromShortcut(ActionShortcut{"^⌘p"});
    REQUIRE(folder_commands);
    REQUIRE(folder_commands->size() == 1);
    CHECK(manager.ActionFromTag(folder_commands->front()) == "menu.command.panel_folder_palette");

    nc::panel::PanelActionsMap actions;
    nc::vfs::ListingInput input;
    input.hosts[0] = VFSHost::DummyHost();
    input.directories[0] = "/project/";
    input.filenames.emplace_back("..");
    input.unix_modes.emplace_back(S_IFDIR | 0755);
    input.unix_types.emplace_back(DT_DIR);
    const VFSListingItem parent{VFSListing::Build(std::move(input)), 0};
    [[clang::objc_precise_lifetime]] NCCommandPaletteUTPanel *const panel =
        [[NCCommandPaletteUTPanel alloc] initWithItem:parent];
    actions[@selector(onOpenFileWithAppPicker:)] = std::make_unique<nc::panel::actions::OpenFilesWithAppPicker>();
    NCPanelControllerActionsDispatcher *const dispatcher = [[NCPanelControllerActionsDispatcher alloc]
             initWithController:static_cast<PanelController *>(static_cast<id>(panel))
                     actionsMap:actions
        actionsShortcutsManager:manager];
    NSEvent *const escape = PaletteKey(@"\x1b", 53, 0);
    NSEvent *const custom = PaletteKey(@"o", 31, NSEventModifierFlagControl | NSEventModifierFlagOption);
    CHECK([dispatcher bidForHandlingKeyDown:escape forPanelView:nil] == priority::Low);
    CHECK([dispatcher bidForHandlingKeyDown:custom forPanelView:nil] == priority::Skip);
    REQUIRE(manager.SetShortcutOverride("panel.open_with_palette", ActionShortcut{"^⌥o"}));
    CHECK([dispatcher bidForHandlingKeyDown:escape forPanelView:nil] == priority::Skip);
    CHECK([dispatcher bidForHandlingKeyDown:custom forPanelView:nil] == priority::High);
}

TEST_CASE(PREFIX "The default keys inside an open palette don't collide")
{
    nc::config::ConfigImpl config{"{}", std::make_shared<nc::config::NonPersistentOverwritesStorage>("")};
    nc::core::ActionsShortcutsManager manager{
        nc::bootstrap::g_ActionsTags, nc::bootstrap::g_DefaultActionShortcuts, config};
    std::vector<nc::utility::ActionShortcut> used;
    size_t palette_actions = 0;
    for( const auto &[action, tag] : nc::bootstrap::g_ActionsTags ) {
        if( !IsPaletteHotkey(action) )
            continue;
        ++palette_actions;
        const auto shortcuts = manager.ShortcutsFromAction(action);
        REQUIRE(shortcuts);
        for( const auto &shortcut : *shortcuts ) {
            INFO(action);
            CHECK(std::ranges::find(used, shortcut) == used.end());
            used.push_back(shortcut);
        }
    }
    CHECK(palette_actions == 9);
    CHECK_FALSE(IsPaletteHotkey("menu.go.enclosing_folder"));
    CHECK_FALSE(IsPaletteHotkey("panel.open_with_palette"));
}

TEST_CASE(PREFIX "A pending application scan leaves command search and dismissal usable")
{
    [NSApplication sharedApplication];
    nc::config::ConfigImpl config{"{}", std::make_shared<nc::config::NonPersistentOverwritesStorage>("")};
    nc::core::ActionsShortcutsManager manager{
        nc::bootstrap::g_ActionsTags, nc::bootstrap::g_DefaultActionShortcuts, config};
    nc::utility::TemporaryFileStorageImpl temporary{NSTemporaryDirectory().fileSystemRepresentation, "palette-test"};
    nc::utility::UTIDBImpl uti;
    nc::panel::FileOpener opener{temporary, uti, 0};

    nc::vfs::ListingInput input;
    input.hosts[0] = VFSHost::DummyHost();
    input.directories[0] = "/project/";
    input.filenames.emplace_back("file.txt");
    input.unix_modes.emplace_back(S_IFREG | 0644);
    input.unix_types.emplace_back(DT_REG);
    const VFSListingItem entry{VFSListing::Build(std::move(input)), 0};
    [[clang::objc_precise_lifetime]] NCCommandPaletteUTPanel *const panel =
        [[NCCommandPaletteUTPanel alloc] initWithItem:entry];
    NSMenuItem *const menu_item = [[NSMenuItem alloc] initWithTitle:@"Copy fixture" action:nil keyEquivalent:@""];
    std::vector<MenuCommand> commands{{.item = menu_item, .path = menu_item.title}};

    using namespace nc::panel::actions;
    __block OpenWithApplicationsCompletion complete = nil;
    __block int requests = 0;
    const OpenWithApplicationsRequest request = ^OpenWithApplications(OpenWithApplicationsCompletion _completion) {
      complete = [_completion copy];
      ++requests;
      return {};
    };
    const auto make_palette = [&](bool _folder, NSURL *_url) {
        return [[NCCommandPaletteController alloc] initWithPanel:static_cast<PanelController *>(static_cast<id>(panel))
                                                        commands:commands
                                                    folderSearch:[[NCCommandPaletteUTFolderSearch alloc] init]
                                                     panelFolder:_url
                                              targetsPanelFolder:_folder
                                                      fileOpener:opener
                                                shortcutsManager:manager
                                             requestApplications:request];
    };
    NSURL *const folder_url = [NSURL fileURLWithPath:@"/fixture" isDirectory:YES];
    NCCommandPaletteController *const palette = make_palette(false, folder_url);
    NCCommandPopover *const popover = [[NCCommandPopover alloc] initWithTitle:@"Search"];
    const auto result_item =
        [&](NCCommandPaletteController *_palette, NSString *_query, NSString *_title) -> NCCommandPopoverItem * {
        for( NCCommandPopoverItem *item in [_palette commandPopover:popover itemsForSearchString:_query] )
            if( !item.sectionHeader && [item.title isEqualToString:_title] )
                return item;
        return nil;
    };
    const auto has_result = [&](NSString *_query, NSString *_title) {
        return result_item(palette, _query, _title) != nil;
    };
    CHECK(has_result(@"/fixture", @"Copy folder fixture"));
    CHECK_FALSE(has_result(@"/fixture", @"Copy fixture"));
    CHECK_FALSE(has_result(@"", @"Copy Path"));
    CHECK(requests == 0);
    const auto apps = std::make_shared<const std::vector<OpenWithApplication>>(
        std::vector<OpenWithApplication>{{.path = @"/System/Applications/Calculator.app", .name = @"Fixture Viewer"}});

    SECTION("The live palette can search applications after discovery")
    {
        CHECK(has_result(@"copy", @"Copy fixture"));
        CHECK(has_result(@"copy", @"Copy folder fixture"));
        CHECK_FALSE(has_result(@"viewer", @"Fixture Viewer"));
        REQUIRE(complete != nil);
        CHECK(requests == 1);
        complete(apps);
        NCCommandPopoverItem *const first_app_row = result_item(palette, @"viewer", @"Fixture Viewer");
        REQUIRE(first_app_row != nil);
        CHECK(result_item(palette, @"viewer", @"Fixture Viewer") == first_app_row);
        CHECK(has_result(@"copy", @"Copy fixture"));
    }

    SECTION("The shortcut switches the target of an existing app query and reuses the app scan")
    {
        NSString *const query = @"viewer";
        CHECK_FALSE(has_result(query, @"Fixture Viewer"));
        REQUIRE(complete != nil);
        complete(apps);
        NCCommandPopoverItem *const selection_app = result_item(palette, query, @"Fixture Viewer");
        REQUIRE(selection_app != nil);

        NSEvent *const toggle = PaletteKey(@"p", 35, NSEventModifierFlagControl | NSEventModifierFlagCommand);
        REQUIRE([palette commandPopover:popover performKeyEquivalent:toggle]);
        NCCommandPopoverItem *const folder_app = result_item(palette, query, @"Fixture Viewer");
        REQUIRE(folder_app != nil);
        CHECK(folder_app.action != selection_app.action);
        CHECK([folder_app.toolTip isEqualToString:@"/fixture"]);
        CHECK(has_result(@"copy", @"Copy Path"));
        CHECK_FALSE(has_result(@"copy", @"Copy fixture"));
        CHECK_FALSE(has_result(@"copy", @"Copy folder fixture"));
        REQUIRE([palette commandPopover:popover performKeyEquivalent:toggle]);
        CHECK(result_item(palette, query, @"Fixture Viewer") == selection_app);
        CHECK(has_result(@"copy", @"Copy folder fixture"));
        CHECK(requests == 1);
    }

    SECTION("The panel-folder entry point opens on the displayed folder")
    {
        NCCommandPaletteController *const folder_palette = make_palette(true, folder_url);
        NCCommandPopoverItem *const finder = result_item(folder_palette, @"", @"Open in Finder");
        REQUIRE(finder != nil);
        CHECK([finder.toolTip isEqualToString:@"/fixture"]);
        CHECK(result_item(folder_palette, @"copy", @"Copy Path") != nil);
        CHECK(result_item(folder_palette, @"copy", @"Copy fixture") == nil);
        CHECK(requests == 1);
    }

    SECTION("A rebind changes the shortcut inside the palette too")
    {
        REQUIRE(manager.SetShortcutOverride("menu.command.panel_folder_palette", nc::utility::ActionShortcut{"^⌘b"}));
        NSEvent *const old = PaletteKey(@"p", 35, NSEventModifierFlagControl | NSEventModifierFlagCommand);
        NSEvent *const rebound = PaletteKey(@"b", 11, NSEventModifierFlagControl | NSEventModifierFlagCommand);
        // The palette keeps the old key from the menus, but it no longer switches the target.
        CHECK([palette commandPopover:popover performKeyEquivalent:old]);
        CHECK_FALSE(has_result(@"copy", @"Copy Path"));
        REQUIRE([palette commandPopover:popover performKeyEquivalent:rebound]);
        CHECK(has_result(@"copy", @"Copy Path"));
    }

    SECTION("The section and target shortcuts follow their bindings in Settings")
    {
        const auto arrow = [](unichar _key, unsigned short _key_code, NSEventModifierFlags _modifiers) {
            return PaletteKey([NSString stringWithCharacters:&_key length:1],
                              _key_code,
                              _modifiers | NSEventModifierFlagNumericPad | NSEventModifierFlagFunction);
        };
        constexpr auto cmd = NSEventModifierFlagCommand;
        constexpr auto opt_cmd = NSEventModifierFlagOption | NSEventModifierFlagCommand;
        REQUIRE(manager.SetShortcutOverride("palette.target_panel_folder", nc::utility::ActionShortcut{"⌥⌘\uF703"}));
        CHECK([palette commandPopover:popover performKeyEquivalent:arrow(NSRightArrowFunctionKey, 124, cmd)]);
        CHECK_FALSE(has_result(@"copy", @"Copy Path"));
        REQUIRE([palette commandPopover:popover performKeyEquivalent:arrow(NSRightArrowFunctionKey, 124, opt_cmd)]);
        CHECK(has_result(@"copy", @"Copy Path"));
        REQUIRE([palette commandPopover:popover performKeyEquivalent:arrow(NSLeftArrowFunctionKey, 123, cmd)]);
        CHECK(has_result(@"copy", @"Copy folder fixture"));
    }

    SECTION("A visible palette keeps the search and refreshes the results when the target changes")
    {
        NSString *const basename = [@"" stringByPaddingToLength:240 withString:@"W" startingAtIndex:0];
        NSURL *const url = [NSURL fileURLWithPath:[@"/" stringByAppendingString:basename] isDirectory:YES];
        NCCommandPaletteController *const visible_palette = make_palette(false, url);
        NSScreen *const screen = NSScreen.mainScreen;
        REQUIRE(screen != nil);
        const NSRect screen_frame = screen.visibleFrame;
        const NSRect host_frame = NSMakeRect(NSMidX(screen_frame) - 240., NSMidY(screen_frame) - 160., 480., 320.);
        NSWindow *const host = [[NSWindow alloc] initWithContentRect:host_frame
                                                           styleMask:NSWindowStyleMaskBorderless
                                                             backing:NSBackingStoreBuffered
                                                               defer:true];
        host.releasedWhenClosed = false;
        const auto close_windows = at_scope_end([&] {
            [visible_palette close];
            [host close];
        });
        const auto bounds = host.contentView.bounds;
        const auto anchor = NSMakeRect(0., NSHeight(bounds) - 8., NSWidth(bounds), 0.);
        [visible_palette showRelativeToRect:anchor ofView:host.contentView];

        NSWindow *window = nil;
        for( NSWindow *candidate in NSApp.windows )
            if( [candidate isKindOfClass:NSClassFromString(@"NCCommandPopoverWindow")] && candidate.isVisible ) {
                window = candidate;
                break;
            }
        REQUIRE(window != nil);
        NSTextField *field = nil;
        NSSegmentedControl *picker = nil;
        NSTableView *table = nil;
        for( NSView *view in window.contentView.subviews ) {
            if( [view isKindOfClass:NSTextField.class] )
                field = static_cast<NSTextField *>(view);
            if( [view isKindOfClass:NSStackView.class] ) {
                for( NSView *child in static_cast<NSStackView *>(view).arrangedSubviews )
                    if( [child isKindOfClass:NSSegmentedControl.class] )
                        picker = static_cast<NSSegmentedControl *>(child);
            }
            if( [view isKindOfClass:NSScrollView.class] )
                table = static_cast<NSTableView *>(static_cast<NSScrollView *>(view).documentView);
        }
        REQUIRE(field != nil);
        REQUIRE(picker != nil);
        REQUIRE(table != nil);
        // The row under the search field shows the palette's current shortcuts.
        NSMutableArray<NSString *> *const hints = [NSMutableArray array];
        for( NSView *view in window.contentView.subviews )
            if( [view isKindOfClass:NSStackView.class] )
                for( NSView *child in static_cast<NSStackView *>(view).arrangedSubviews )
                    if( [child isKindOfClass:NSTextField.class] )
                        [hints addObject:static_cast<NSTextField *>(child).stringValue];
        CHECK([hints containsObject:@"⌘← ⌘→ ⌃⌘P"]);
        CHECK([hints containsObject:@"⌘↑ ⌘↓ Sections"]);
        NSTextView *const editor = static_cast<NSTextView *>(field.currentEditor);
        REQUIRE(editor != nil);
        CHECK(window.firstResponder == editor);
        [editor insertText:@"copy" replacementRange:editor.selectedRange];
        const auto shows = [&](NSString *_title) {
            const NSInteger title_column = [table columnWithIdentifier:@"L"];
            for( NSInteger row = 0; row < table.numberOfRows; ++row ) {
                NSView *const view = [table viewAtColumn:title_column row:row makeIfNecessary:YES];
                if( [view isKindOfClass:NSTableCellView.class] &&
                    [static_cast<NSTableCellView *>(view).textField.stringValue isEqualToString:_title] )
                    return true;
            }
            return false;
        };
        REQUIRE(shows(@"Copy fixture"));
        CHECK_FALSE(shows(@"Copy Path"));

        const auto modifiers = NSEventModifierFlagControl | NSEventModifierFlagCommand;
        REQUIRE([window performKeyEquivalent:PaletteKey(@"p", 35, modifiers)]);
        CHECK(picker.selectedSegment == 1);
        CHECK([editor.string isEqualToString:@"copy"]);
        CHECK(shows(@"Copy Path"));
        CHECK_FALSE(shows(@"Copy fixture"));
        CHECK(window.frame.size.width <= screen_frame.size.width);

        REQUIRE([window makeFirstResponder:table]);
        REQUIRE(window.firstResponder == table);
        picker.selectedSegment = 0;
        REQUIRE([NSApp sendAction:picker.action to:picker.target from:picker]);
        CHECK(window.firstResponder == field.currentEditor);
        CHECK([field.currentEditor.string isEqualToString:@"copy"]);
        CHECK(shows(@"Copy fixture"));

        REQUIRE(manager.SetShortcutOverride("menu.command.panel_folder_palette", nc::utility::ActionShortcut{"^⌘b"}));
        REQUIRE([window performKeyEquivalent:PaletteKey(@"b", 11, modifiers)]);
        CHECK(picker.selectedSegment == 1);
        CHECK(shows(@"Copy Path"));

        REQUIRE(manager.SetShortcutOverride("menu.command.panel_folder_palette", nc::utility::ActionShortcut{"⌘\x08"}));
        REQUIRE([window performKeyEquivalent:PaletteKey(@"\x7f", 51, NSEventModifierFlagCommand)]);
        CHECK(picker.selectedSegment == 0);
        CHECK(shows(@"Copy fixture"));

        // Cmd+Left and Cmd+Right pick the target on that side of the picker and keep the search.
        const auto arrow = [](unichar _key, unsigned short _key_code, NSEventModifierFlags _modifiers) {
            return PaletteKey([NSString stringWithCharacters:&_key length:1],
                              _key_code,
                              _modifiers | NSEventModifierFlagNumericPad | NSEventModifierFlagFunction);
        };
        NSEvent *const cmd_left = arrow(NSLeftArrowFunctionKey, 123, NSEventModifierFlagCommand);
        NSEvent *const cmd_right = arrow(NSRightArrowFunctionKey, 124, NSEventModifierFlagCommand);
        REQUIRE([window performKeyEquivalent:cmd_right]);
        CHECK(picker.selectedSegment == 1);
        CHECK(shows(@"Copy Path"));
        REQUIRE([window performKeyEquivalent:cmd_right]);
        CHECK(picker.selectedSegment == 1);
        REQUIRE([window performKeyEquivalent:cmd_left]);
        CHECK(picker.selectedSegment == 0);
        CHECK(shows(@"Copy fixture"));
        CHECK([field.currentEditor.string isEqualToString:@"copy"]);
        // Shift+Cmd+Left still selects the search text.
        REQUIRE([window performKeyEquivalent:arrow(NSRightArrowFunctionKey, 124, 0)]);
        REQUIRE(NSEqualRanges(field.currentEditor.selectedRange, NSMakeRange(4, 0)));
        REQUIRE([window performKeyEquivalent:arrow(NSLeftArrowFunctionKey,
                                                   123,
                                                   NSEventModifierFlagCommand | NSEventModifierFlagShift)]);
        CHECK(NSEqualRanges(field.currentEditor.selectedRange, NSMakeRange(0, 4)));
        CHECK(picker.selectedSegment == 0);

        // Cmd+Down and Cmd+Up jump between the sections.
        REQUIRE([window performKeyEquivalent:cmd_right]);
        REQUIRE(complete != nil);
        complete(apps);
        NSTextView *const folder_editor = static_cast<NSTextView *>(field.currentEditor);
        REQUIRE(folder_editor != nil);
        [folder_editor selectAll:nil];
        [folder_editor deleteBackward:nil];
        REQUIRE(shows(@"Fixture Viewer"));
        const auto selected_title = [&]() -> NSString * {
            const NSInteger row = table.selectedRow;
            if( row < 0 )
                return nil;
            NSView *const view = [table viewAtColumn:[table columnWithIdentifier:@"L"] row:row makeIfNecessary:YES];
            return [view isKindOfClass:NSTableCellView.class]
                       ? static_cast<NSTableCellView *>(view).textField.stringValue
                       : nil;
        };
        CHECK([selected_title() isEqualToString:@"Open in Finder"]);
        REQUIRE([window performKeyEquivalent:arrow(NSDownArrowFunctionKey, 125, NSEventModifierFlagCommand)]);
        CHECK([selected_title() isEqualToString:@"Fixture Viewer"]);
        REQUIRE([window performKeyEquivalent:arrow(NSUpArrowFunctionKey, 126, NSEventModifierFlagCommand)]);
        CHECK([selected_title() isEqualToString:@"Open in Finder"]);
    }

    SECTION("Dismissal discards the outstanding reply")
    {
        CHECK_FALSE(has_result(@"viewer", @"Fixture Viewer"));
        REQUIRE(complete != nil);
        [palette commandPopoverDidClose:popover];
        complete(apps);
        CHECK_FALSE(has_result(@"viewer", @"Fixture Viewer"));
        CHECK(requests == 1);
    }
}

TEST_CASE(PREFIX "A visible palette shows and uses the current bindings")
{
    [NSApplication sharedApplication];
    nc::config::ConfigImpl config{"{}", std::make_shared<nc::config::NonPersistentOverwritesStorage>("")};
    nc::core::ActionsShortcutsManager manager{
        nc::bootstrap::g_ActionsTags, nc::bootstrap::g_DefaultActionShortcuts, config};
    nc::utility::TemporaryFileStorageImpl temporary{NSTemporaryDirectory().fileSystemRepresentation, "palette-test"};
    nc::utility::UTIDBImpl uti;
    nc::panel::FileOpener opener{temporary, uti, 0};
    nc::vfs::ListingInput input;
    input.hosts[0] = VFSHost::DummyHost();
    input.directories[0] = "/project/";
    input.filenames.emplace_back("file.txt");
    input.unix_modes.emplace_back(S_IFREG | 0644);
    input.unix_types.emplace_back(DT_REG);
    const VFSListingItem entry{VFSListing::Build(std::move(input)), 0};
    [[clang::objc_precise_lifetime]] NCCommandPaletteUTPanel *const panel =
        [[NCCommandPaletteUTPanel alloc] initWithItem:entry];
    NSMenuItem *const menu_item = [[NSMenuItem alloc] initWithTitle:@"Copy fixture" action:nil keyEquivalent:@""];
    std::vector<MenuCommand> commands{{.item = menu_item, .path = menu_item.title}};
    using namespace nc::panel::actions;
    __block OpenWithApplicationsCompletion complete = nil;
    const OpenWithApplicationsRequest request = ^OpenWithApplications(OpenWithApplicationsCompletion _completion) {
      complete = [_completion copy];
      return {};
    };
    const auto make_palette = [&](bool _folder, NSURL *_url) {
        return [[NCCommandPaletteController alloc] initWithPanel:static_cast<PanelController *>(static_cast<id>(panel))
                                                        commands:commands
                                                    folderSearch:[[NCCommandPaletteUTFolderSearch alloc] init]
                                                     panelFolder:_url
                                              targetsPanelFolder:_folder
                                                      fileOpener:opener
                                                shortcutsManager:manager
                                             requestApplications:request];
    };
    NSURL *const folder_url = [NSURL fileURLWithPath:@"/fixture" isDirectory:YES];
    const auto apps = std::make_shared<const std::vector<OpenWithApplication>>(
        std::vector<OpenWithApplication>{{.path = @"/System/Applications/Calculator.app", .name = @"Fixture Viewer"}});

    REQUIRE(manager.SetShortcutOverride("palette.previous_section", nc::utility::ActionShortcut{"⌥⌘\uF700"}));
    REQUIRE(manager.SetShortcutOverride("palette.next_section", nc::utility::ActionShortcut{"⌥\uF701"}));
    REQUIRE(manager.SetShortcutOverride("palette.target_selection", nc::utility::ActionShortcut{}));
    NSScreen *const screen = NSScreen.mainScreen;
    REQUIRE(screen != nil);
    const NSRect screen_frame = screen.visibleFrame;
    NSWindow *const host = [[NSWindow alloc]
        initWithContentRect:NSMakeRect(NSMidX(screen_frame) - 240., NSMidY(screen_frame) - 160., 480., 320.)
                  styleMask:NSWindowStyleMaskBorderless
                    backing:NSBackingStoreBuffered
                      defer:true];
    host.releasedWhenClosed = false;
    const auto close_host = at_scope_end([&] { [host close]; });
    struct Shown {
        NSWindow *window = nil;
        NSTextField *field = nil;
        NSTableView *table = nil;
        bool picker = false;
        NSMutableArray<NSString *> *hints = [NSMutableArray array];
    };
    const auto show = [&](NCCommandPaletteController *_palette) {
        const auto bounds = host.contentView.bounds;
        [_palette showRelativeToRect:NSMakeRect(0., NSHeight(bounds) - 8., NSWidth(bounds), 0.)
                              ofView:host.contentView];
        Shown shown;
        for( NSWindow *candidate in NSApp.windows )
            if( [candidate isKindOfClass:NSClassFromString(@"NCCommandPopoverWindow")] && candidate.isVisible )
                shown.window = candidate;
        if( shown.window == nil )
            return shown;
        for( NSView *view in shown.window.contentView.subviews ) {
            if( [view isKindOfClass:NSTextField.class] )
                shown.field = static_cast<NSTextField *>(view);
            if( [view isKindOfClass:NSScrollView.class] )
                shown.table = static_cast<NSTableView *>(static_cast<NSScrollView *>(view).documentView);
            if( [view isKindOfClass:NSStackView.class] )
                for( NSView *child in static_cast<NSStackView *>(view).arrangedSubviews ) {
                    if( [child isKindOfClass:NSSegmentedControl.class] )
                        shown.picker = true;
                    else if( [child isKindOfClass:NSTextField.class] )
                        [shown.hints addObject:static_cast<NSTextField *>(child).stringValue];
                }
        }
        return shown;
    };

    // Without a panel folder, the row shows only the section keys.
    NCCommandPaletteController *const remote_palette = make_palette(false, nil);
    const Shown remote = show(remote_palette);
    REQUIRE(remote.window != nil);
    CHECK_FALSE(remote.picker);
    CHECK([remote.hints isEqualToArray:@[@"⌥⌘↑ ⌥↓ Sections", @"⇧⌘↑ ⇧⌘↓ Start/End"]]);
    [remote_palette close];

    // An unbound action drops out of the hint.
    NCCommandPaletteController *const local_palette = make_palette(false, folder_url);
    const auto close_local = at_scope_end([&] { [local_palette close]; });
    const Shown local = show(local_palette);
    REQUIRE(local.window != nil);
    REQUIRE(local.field != nil);
    REQUIRE(local.table != nil);
    CHECK(local.picker);
    CHECK([local.hints containsObject:@"⌘→ ⌃⌘P"]);
    CHECK([local.hints containsObject:@"⌥⌘↑ ⌥↓ Sections"]);

    // Two sections: the panel folder's actions and the apps.
    REQUIRE([local.window performKeyEquivalent:PaletteKey(@"\uF703", 124, NSEventModifierFlagCommand)]);
    REQUIRE(complete != nil);
    complete(apps);
    const auto selected_title = [&]() -> NSString * {
        const NSInteger row = local.table.selectedRow;
        if( row < 0 )
            return nil;
        NSView *const view = [local.table viewAtColumn:[local.table columnWithIdentifier:@"L"]
                                                   row:row
                                       makeIfNecessary:YES];
        return [view isKindOfClass:NSTableCellView.class] ? static_cast<NSTableCellView *>(view).textField.stringValue
                                                          : nil;
    };
    REQUIRE([selected_title() isEqualToString:@"Open in Finder"]);
    // Option+Down is an arrow key, so it reaches the palette like the default Command+Down.
    REQUIRE([local.window performKeyEquivalent:PaletteKey(@"\uF701", 125, NSEventModifierFlagOption)]);
    CHECK([selected_title() isEqualToString:@"Fixture Viewer"]);
    CHECK([local.field.stringValue isEqualToString:@""]);
    REQUIRE([local.window
        performKeyEquivalent:PaletteKey(@"\uF700", 126, NSEventModifierFlagOption | NSEventModifierFlagCommand)]);
    CHECK([selected_title() isEqualToString:@"Open in Finder"]);

    // Shift+Cmd+Down and Shift+Cmd+Up go to the end and the start of the section, then on to the next or previous one.
    const auto shift_cmd = [&](unichar _key, unsigned short _key_code) {
        return [local.window performKeyEquivalent:PaletteKey([NSString stringWithCharacters:&_key length:1],
                                                             _key_code,
                                                             NSEventModifierFlagShift | NSEventModifierFlagCommand)];
    };
    REQUIRE(shift_cmd(NSDownArrowFunctionKey, 125));
    CHECK([selected_title() isEqualToString:@"Copy Path"]);
    REQUIRE(shift_cmd(NSDownArrowFunctionKey, 125));
    CHECK([selected_title() isEqualToString:@"Fixture Viewer"]);
    REQUIRE(shift_cmd(NSDownArrowFunctionKey, 125));
    CHECK([selected_title() isEqualToString:@"Fixture Viewer"]);
    REQUIRE(shift_cmd(NSUpArrowFunctionKey, 126));
    CHECK([selected_title() isEqualToString:@"Open in Finder"]);
    REQUIRE(shift_cmd(NSDownArrowFunctionKey, 125));
    REQUIRE([selected_title() isEqualToString:@"Copy Path"]);
    REQUIRE(shift_cmd(NSUpArrowFunctionKey, 126));
    CHECK([selected_title() isEqualToString:@"Open in Finder"]);

    // Other shortcuts never reach the menus: F8 (Move to Trash) and Cmd+O do nothing, whether the list or the search
    // field has the focus, while the arrows, Select All and Cmd+Backspace still work there.
    const auto key = [&](NSString *_key, unsigned short _key_code, NSEventModifierFlags _modifiers) {
        return [local.window performKeyEquivalent:PaletteKey(_key, _key_code, _modifiers)];
    };
    constexpr auto arrow_flags = NSEventModifierFlagNumericPad | NSEventModifierFlagFunction;
    REQUIRE([local.window makeFirstResponder:local.table]);
    CHECK(key(@"\uF70B", 100, NSEventModifierFlagFunction));
    CHECK(key(@"o", 31, NSEventModifierFlagCommand));
    CHECK([selected_title() isEqualToString:@"Open in Finder"]);
    CHECK([local.field.stringValue isEqualToString:@""]);
    // Ctrl+Return (Show Context Menu) doesn't run the selected result either.
    CHECK(key(@"\r", 36, NSEventModifierFlagControl));
    CHECK(key(@"a", 0, NSEventModifierFlagControl));
    CHECK(local.window.isVisible);
    CHECK([selected_title() isEqualToString:@"Open in Finder"]);
    CHECK(key(@"\uF701", 125, arrow_flags));
    CHECK([selected_title() isEqualToString:@"Copy Path"]);

    REQUIRE([local.window makeFirstResponder:local.field]);
    NSTextView *const editor = static_cast<NSTextView *>(local.field.currentEditor);
    REQUIRE(editor != nil);
    [editor insertText:@"open" replacementRange:editor.selectedRange];
    // Ends the typing's undo group, as the end of a key event does.
    [NSRunLoop.currentRunLoop runMode:NSDefaultRunLoopMode beforeDate:NSDate.date];
    CHECK(key(@"\uF70B", 100, NSEventModifierFlagFunction));
    CHECK(key(@"o", 31, NSEventModifierFlagCommand));
    CHECK(key(@"m", 46, NSEventModifierFlagControl));
    CHECK(key(@"\r", 36, NSEventModifierFlagControl));
    CHECK(key(@"o", 31, NSEventModifierFlagControl | NSEventModifierFlagOption));
    // Shift+Ctrl+Tab (Show Previous Tab) keeps the focus in the search.
    CHECK(key(@"\x19", 48, NSEventModifierFlagControl | NSEventModifierFlagShift));
    CHECK(local.window.firstResponder == editor);
    CHECK(local.window.isVisible);
    CHECK([editor.string isEqualToString:@"open"]);
    // Option+Esc asks for word completion as well.
    [editor doCommandBySelector:@selector(complete:)];
    CHECK([editor.string isEqualToString:@"open"]);
    // F5 (Copy in the menu) is also the text system's key for word completion, which the search doesn't offer.
    const auto visible_windows = [] {
        size_t count = 0;
        for( NSWindow *window in NSApp.windows )
            count += window.isVisible ? 1 : 0;
        return count;
    };
    const auto windows_before_f5 = visible_windows();
    CHECK(key(@"\uF708", 96, NSEventModifierFlagFunction));
    CHECK(visible_windows() == windows_before_f5);
    CHECK([editor.string isEqualToString:@"open"]);
    CHECK(key(@"a", 0, NSEventModifierFlagCommand));
    CHECK(NSEqualRanges(editor.selectedRange, NSMakeRange(0, 4)));
    CHECK(key(@"\uF703", 124, arrow_flags));
    CHECK(NSEqualRanges(editor.selectedRange, NSMakeRange(4, 0)));
    // On a Russian layout Cmd+A types Cmd+Ф, and still selects all.
    CHECK(key(@"ф", 0, NSEventModifierFlagCommand));
    CHECK(NSEqualRanges(editor.selectedRange, NSMakeRange(0, 4)));
    CHECK(key(@"\uF703", 124, arrow_flags));
    CHECK(key(@"\x7f", 51, NSEventModifierFlagCommand));
    CHECK([editor.string isEqualToString:@""]);
    CHECK(key(@"z", 6, NSEventModifierFlagCommand));
    CHECK([editor.string isEqualToString:@"open"]);
    CHECK(key(@"Z", 6, NSEventModifierFlagCommand | NSEventModifierFlagShift));
    CHECK([editor.string isEqualToString:@""]);
}

TEST_CASE(PREFIX "An open palette keeps other shortcuts from the menus")
{
    using nc::utility::ActionShortcut;
    for( const char *typed :
         {"\uF70b", "⇧\uF70b", "⌘\x7f", "⌥\x7f", "⌘\uF728", "⇧⌘\uF702", "\uF701", "^a", "^m", "^\uF709", "^⌥\uF702"} )
        CHECK(IsTypedPaletteKey(ActionShortcut{typed}));
    for( const char *refused :
         {"⌘o", "⌘q", "⌘w", "^⌘a", "⇧⌘n", "⌥⌘\x1b", "⌘1", "^\r", "^\x03", "^\t", "⇧^\t", "⇧^\x19", "^⌥o", "^⌥k"} )
        CHECK_FALSE(IsTypedPaletteKey(ActionShortcut{refused}));
}

TEST_CASE(PREFIX "Settings only gives the palette keys that don't type into its search")
{
    using nc::utility::ActionShortcut;
    for( const char *action : {"palette.previous_section",
                               "palette.next_section",
                               "palette.section_start",
                               "palette.section_end",
                               "palette.target_selection",
                               "palette.target_panel_folder"} ) {
        INFO(action);
        for( const char *allowed :
             {"⌘\uF701", "^n", "^⌥⌘j", "\uF701", "⌥\uF700", "⇧\uF702", "\uF704", "\uF72C", "\uF729"} )
            CHECK(CanAssignShortcut(action, ActionShortcut{allowed}));
        CHECK(CanAssignShortcut(action, ActionShortcut{}));
        for( const char *refused : {"j", "⇧j", "⌥j", "1", " ", "\t", "\r", "\x1b", "\x7f", "\uF728"} )
            CHECK_FALSE(CanAssignShortcut(action, ActionShortcut{refused}));
    }
    // Other actions keep accepting single keys, e.g. Space for the panel preview.
    CHECK(CanAssignShortcut("panel.show_preview", ActionShortcut{" "}));
    CHECK(CanAssignShortcut("panel.go_root", ActionShortcut{"/"}));
}

// A target which reports its menu items as enabled or disabled
@interface NCCommandPaletteUTTarget : NSObject <NSMenuItemValidation>
@property(nonatomic) bool enable;
- (void)run:(id)_sender;
- (void)goToLocation:(id)_sender;
@end

@implementation NCCommandPaletteUTTarget
@synthesize enable;
- (void)run:(id) [[maybe_unused]] _sender
{
}
- (void)goToLocation:(id) [[maybe_unused]] _sender
{
}
- (BOOL)validateMenuItem:(NSMenuItem *) [[maybe_unused]] _item
{
    return self.enable;
}
@end

static std::vector<Candidate> CommandPaletteUTCandidates(std::initializer_list<std::pair<NSString *, NSString *>> _list)
{
    std::vector<Candidate> candidates;
    for( const auto &[title, path] : _list )
        candidates.emplace_back(title, path);
    return candidates;
}

static std::vector<std::string> CommandPaletteUTRankedTitles(NSString *_query, std::span<const Candidate> _candidates)
{
    std::vector<std::string> titles;
    for( const size_t idx : Rank(_query, _candidates) ) {
        NSString *const title =
            [[NSString alloc] initWithCharacters:reinterpret_cast<const unichar *>(_candidates[idx].title.data())
                                          length:_candidates[idx].title.size()];
        titles.emplace_back(title.UTF8String);
    }
    return titles;
}

static std::vector<std::string> CommandPaletteUTPaths(const std::vector<MenuCommand> &_commands)
{
    std::vector<std::string> paths;
    paths.reserve(_commands.size());
    for( const MenuCommand &command : _commands )
        paths.emplace_back(command.path.UTF8String);
    return paths;
}

TEST_CASE(PREFIX "FuzzyScore matches subsequences only")
{
    CHECK(FuzzyScore(u"", u"anything") == 0);
    CHECK(FuzzyScore(u"cpy", u"copy to...").has_value());
    CHECK(FuzzyScore(u"copy", u"copy").has_value());
    CHECK_FALSE(FuzzyScore(u"ypc", u"copy").has_value()); // wrong order
    CHECK_FALSE(FuzzyScore(u"copyy", u"copy").has_value());
    CHECK_FALSE(FuzzyScore(u"x", u"copy").has_value());
    CHECK_FALSE(FuzzyScore(u"a", u"").has_value());
}

TEST_CASE(PREFIX "The palette includes opted-in locations without including other menu payloads")
{
    [NSApplication sharedApplication];
    NCCommandPaletteUTTarget *const target = [[NCCommandPaletteUTTarget alloc] init];
    target.enable = true;
    NSMenu *const root = [[NSMenu alloc] initWithTitle:@"Menu Bar"];
    NSMenu *const menu = [[NSMenu alloc] initWithTitle:@"Go"];
    [root addItemWithTitle:@"Go" action:nil keyEquivalent:@""].submenu = menu;
    NSMenuItem *const location = [menu addItemWithTitle:@"Project" action:@selector(goToLocation:) keyEquivalent:@""];
    location.target = target;
    location.representedObject = @"/tmp/projects";
    NSMenuItem *const tool = [menu addItemWithTitle:@"External Tool" action:@selector(run:) keyEquivalent:@""];
    tool.target = target;
    tool.representedObject = @"tool";
    CHECK(CollectMenuCommands(root, {}).empty());
    const auto commands = CollectMenuCommands(root, { .location_action = @selector(goToLocation:) });
    REQUIRE(commands.size() == 1);
    CHECK(commands.front().item == location);
    CHECK(commands.front().enabled);
}

TEST_CASE(PREFIX "Finder and Open With use the enclosing folder for a local dotdot row")
{
    struct LocalHost : VFSHost {
        LocalHost() : VFSHost("", nullptr, "Finder eligibility test") {}
        bool IsNativeFS() const noexcept override { return true; }
    };
    const auto item = [](const VFSHostPtr &_host, std::string _directory, std::string _name) {
        nc::vfs::ListingInput input;
        input.hosts[0] = _host;
        input.directories[0] = std::move(_directory);
        input.filenames.emplace_back(std::move(_name));
        input.unix_modes.emplace_back(S_IFDIR | 0755);
        input.unix_types.emplace_back(DT_DIR);
        return VFSListingItem{VFSListing::Build(std::move(input)), 0};
    };
    const auto local = std::make_shared<LocalHost>();
    using nc::panel::CanRevealInFinder;
    using nc::panel::LocalParentForDotDot;
    using nc::panel::actions::CanOpenWithApplication;
    const auto folder = item(local, "/Users/example/", "project");
    const auto parent = item(local, "/Users/example/project/", "..");
    const auto parent_is_root = item(local, "/Users/", "..");
    const auto no_parent = item(local, "/", "..");
    const auto remote_parent = item(VFSHost::DummyHost(), "/project/", "..");
    CHECK(LocalParentForDotDot(parent) == "/Users/example/");
    CHECK(LocalParentForDotDot(parent_is_root) == "/");
    CHECK(CanRevealInFinder(std::array{folder}));
    CHECK(CanRevealInFinder(std::array{parent}));
    CHECK(CanOpenWithApplication(std::array{parent}));
    CHECK_FALSE(CanRevealInFinder(std::array{no_parent}));
    CHECK_FALSE(CanOpenWithApplication(std::array{no_parent}));
    CHECK_FALSE(CanRevealInFinder(std::array{remote_parent}));
    CHECK_FALSE(CanOpenWithApplication(std::array{remote_parent}));
    CHECK_FALSE(CanRevealInFinder(std::array{folder, remote_parent}));
    CHECK_FALSE(CanOpenWithApplication(std::array{folder, parent}));
    CHECK_FALSE(CanRevealInFinder({}));
}

TEST_CASE(PREFIX "FuzzyScore prefers prefixes, word starts and consecutive characters")
{
    // A prefix beats the same letters in the middle of a word
    CHECK(*FuzzyScore(u"re", u"refresh") > *FuzzyScore(u"re", u"compare folders"));
    // Consecutive characters beat scattered ones
    CHECK(*FuzzyScore(u"cop", u"copy to...") > *FuzzyScore(u"cop", u"compress..."));
    // Word starts beat letters inside words
    CHECK(*FuzzyScore(u"in", u"copy item name") > *FuzzyScore(u"in", u"find next"));
}

TEST_CASE(PREFIX "Matching is case-, diacritic- and whitespace-insensitive")
{
    const auto candidates = CommandPaletteUTCandidates({
        {@"Copy To...", @"Command › Copy To..."},
        {@"Café Menu", @"Help › Café Menu"},
    });
    CHECK(CommandPaletteUTRankedTitles(@"COPY", candidates) == std::vector<std::string>{"copy to..."});
    CHECK(CommandPaletteUTRankedTitles(@"copy to", candidates) == std::vector<std::string>{"copy to..."});
    CHECK(CommandPaletteUTRankedTitles(@"  copy\tto ", candidates) == std::vector<std::string>{"copy to..."});
    CHECK(CommandPaletteUTRankedTitles(@"cafe", candidates) == std::vector<std::string>{"cafe menu"});
    CHECK(CommandPaletteUTRankedTitles(@"CAFÉ", candidates) == std::vector<std::string>{"cafe menu"});
}

TEST_CASE(PREFIX "Rank puts the best matches first")
{
    const auto candidates = CommandPaletteUTCandidates({
        {@"Compress...", @"Command › Compress..."},
        {@"Close Window", @"File › Close Window"},
        {@"Copy Item Name", @"Command › Copy Item Name"},
        {@"Copy To...", @"Command › Copy To..."},
    });
    // Both "Copy" items match equally well, the shorter title goes first, "Compress" needs a gap
    CHECK(CommandPaletteUTRankedTitles(@"cop", candidates) ==
          std::vector<std::string>{"copy to...", "copy item name", "compress..."});
}

TEST_CASE(PREFIX "Rank prefers word starts over letters inside words")
{
    const auto candidates = CommandPaletteUTCandidates({
        {@"Find Next", @"File › Find Next"},
        {@"Copy Item Name", @"Command › Copy Item Name"},
    });
    CHECK(CommandPaletteUTRankedTitles(@"in", candidates) == std::vector<std::string>{"copy item name", "find next"});
}

TEST_CASE(PREFIX "Rank matches the menu path when the title alone doesn't match")
{
    const auto candidates = CommandPaletteUTCandidates({
        {@"By Name", @"View › Sorting › By Name"},
        {@"Swap Panels", @"View › Swap Panels"},
        {@"New Window", @"File › New Window"},
    });
    CHECK(CommandPaletteUTRankedTitles(@"sorting name", candidates) == std::vector<std::string>{"by name"});
    // A match within the title beats a match that needs the menu path
    CHECK(CommandPaletteUTRankedTitles(@"new", candidates) == std::vector<std::string>{"new window"});
    CHECK(CommandPaletteUTRankedTitles(@"window", candidates) == std::vector<std::string>{"new window"});
    const auto view = CommandPaletteUTRankedTitles(@"view", candidates);
    CHECK(view == std::vector<std::string>{"by name", "swap panels"});
}

TEST_CASE(PREFIX "Rank gives a match within the title a bonus over a match that needs the menu path")
{
    // Without the bonus, "sort" at a word start in the path of "By Name" would beat "sort" inside a word of the title
    // "Resort Items"
    const auto candidates = CommandPaletteUTCandidates({
        {@"By Name", @"View › Sorting › By Name"},
        {@"Resort Items", @"Edit › Resort Items"},
    });
    CHECK(CommandPaletteUTRankedTitles(@"sort", candidates) == std::vector<std::string>{"resort items", "by name"});
    CHECK(*CandidateScore(u"sort", candidates[1]) > *CandidateScore(u"sort", candidates[0]));
}

TEST_CASE(PREFIX "IsBlankQuery")
{
    CHECK(IsBlankQuery(@""));
    CHECK(IsBlankQuery(@" "));
    CHECK(IsBlankQuery(@" \t\n "));
    CHECK_FALSE(IsBlankQuery(@" a"));
    CHECK_FALSE(IsBlankQuery(@"."));
}

TEST_CASE(PREFIX "Rank puts disabled commands after enabled ones")
{
    std::vector<Candidate> candidates;
    candidates.emplace_back(@"Copy", @"Edit › Copy", false);
    candidates.emplace_back(@"Copy Item Name", @"Command › Copy Item Name", true);
    CHECK(CommandPaletteUTRankedTitles(@"copy", candidates) == std::vector<std::string>{"copy item name", "copy"});
}

TEST_CASE(PREFIX "Rank keeps the menu order for an empty query and for ties")
{
    const auto candidates = CommandPaletteUTCandidates({
        {@"Gamma", @"Edit › Gamma"},
        {@"Beta", @"File › Beta"},
        {@"Alfa", @"File › Alfa"},
    });
    CHECK(Rank(@"", candidates) == std::vector<size_t>{0, 1, 2});
    CHECK(Rank(@"   ", candidates) == std::vector<size_t>{0, 1, 2});
    const auto twins = CommandPaletteUTCandidates({
        {@"Open", @"File › Open"},
        {@"Open", @"Go › Open"},
    });
    CHECK(Rank(@"open", twins) == std::vector<size_t>{0, 1});
}

TEST_CASE(PREFIX "Search remembers the latest chosen result for a query across launches")
{
    std::vector<Candidate> candidates;
    candidates.emplace_back(@"Refresh", @"View › Refresh", true, "refresh");
    candidates.emplace_back(@"Reveal in Finder", @"Reveal in Finder", true, "reveal");
    const auto query = FoldQuery(@"  RE  ");
    constexpr double now = 1234567890.;
    SearchHistory history;
    const auto initial = RankSearch(query, candidates, history, now);
    CHECK(initial.matches == std::vector<size_t>{0, 1});
    CHECK_FALSE(initial.best_match);

    history.Record("refresh", query, now);
    history.Record("reveal", query, now);
    const SearchHistory reloaded{history.StoredVisits()};
    const auto learned = RankSearch(FoldQuery(@"re"), candidates, reloaded, now);
    CHECK(learned.matches == std::vector<size_t>{1, 0});
    CHECK(learned.best_match == 1);
    CHECK_FALSE(RankSearch(FoldQuery(@"rev"), candidates, reloaded, now).best_match);
    CHECK_FALSE(RankSearch(query, candidates, reloaded, now + (31 * 86400.)).best_match);
}

TEST_CASE(PREFIX "Best Match respects exact titles and current availability")
{
    std::vector<Candidate> candidates;
    candidates.emplace_back(@"Copy", @"Edit › Copy", true, "copy");
    candidates.emplace_back(@"Copy Item Name", @"Command › Copy Item Name", true, "copy-name");
    const auto query = FoldQuery(@"copy");
    constexpr double now = 1234567890.;
    SearchHistory history;
    history.Record("copy-name", query, now);
    CHECK(RankSearch(query, candidates, history, now).best_match == 0);

    candidates[0].enabled = false;
    CHECK(RankSearch(query, candidates, history, now).best_match == 1);
    candidates[1].enabled = false;
    CHECK_FALSE(RankSearch(query, candidates, history, now).best_match);
}

TEST_CASE(PREFIX "RecentCommands")
{
    RecentCommands recent{3};
    CHECK(recent.Keys().empty());
    recent.Add("a");
    recent.Add("b");
    recent.Add("a"); // moves to the front instead of duplicating
    CHECK(std::ranges::equal(recent.Keys(), std::vector<std::string>{"a", "b"}));
    recent.Add("c");
    recent.Add("d"); // drops the oldest one
    CHECK(std::ranges::equal(recent.Keys(), std::vector<std::string>{"d", "c", "a"}));
}

TEST_CASE(PREFIX "OrderForEmptyQuery puts the recently used commands first")
{
    const auto candidates = CommandPaletteUTCandidates({
        {@"New Window", @"File › New Window"},
        {@"Copy", @"Edit › Copy"},
        {@"Paste", @"Edit › Paste"},
        {@"Refresh", @"View › Refresh"},
    });
    RecentCommands recent;
    SECTION("Nothing used yet")
    {
        const auto order = OrderForEmptyQuery(candidates, recent);
        CHECK(order.recent.empty());
        CHECK(order.others == std::vector<size_t>{0, 1, 2, 3});
    }
    SECTION("Some used, one of them is not in the menu anymore")
    {
        recent.Add("Edit › Paste");
        recent.Add("Gone › Command");
        recent.Add("View › Refresh");
        const auto order = OrderForEmptyQuery(candidates, recent);
        CHECK(order.recent == std::vector<size_t>{3, 2});
        CHECK(order.others == std::vector<size_t>{0, 1});
    }
}

TEST_CASE(PREFIX "OrderForEmptyQuery leaves disabled recently used commands in menu order")
{
    std::vector<Candidate> candidates;
    candidates.emplace_back(@"New Window", @"File › New Window", true);
    candidates.emplace_back(@"Paste", @"Edit › Paste", false);
    candidates.emplace_back(@"Refresh", @"View › Refresh", true);
    RecentCommands recent;
    recent.Add("View › Refresh");
    recent.Add("Edit › Paste");
    const auto order = OrderForEmptyQuery(candidates, recent);
    CHECK(order.recent == std::vector<size_t>{2});
    CHECK(order.others == std::vector<size_t>{0, 1});
}

TEST_CASE(PREFIX "Recently used commands are found by their tag after their title has changed")
{
    RecentCommands recent;
    {
        std::vector<Candidate> before;
        before.emplace_back(@"Show Hidden Files", @"View › Show Hidden Files", true, "tag:13020");
        before.emplace_back(@"Refresh", @"View › Refresh", true);
        CHECK(before[0].key == "tag:13020");
        CHECK(before[1].key == "View › Refresh"); // no key given, the path is used
        recent.Add(before[0].key);
    }
    std::vector<Candidate> after;
    after.emplace_back(@"Refresh", @"View › Refresh", true);
    after.emplace_back(@"Hide Hidden Files", @"View › Hide Hidden Files", true, "tag:13020");
    const auto order = OrderForEmptyQuery(after, recent);
    CHECK(order.recent == std::vector<size_t>{1});
    CHECK(order.others == std::vector<size_t>{0});
}

TEST_CASE(PREFIX "RecentKeys uses unique non-zero tags and the menu path otherwise")
{
    const auto command = [](NSString *_path, NSInteger _tag) {
        NSMenuItem *const item = [[NSMenuItem alloc] initWithTitle:@"Item" action:@selector(run:) keyEquivalent:@""];
        item.tag = _tag;
        return MenuCommand{.item = item, .path = _path, .enabled = true};
    };
    const std::vector<MenuCommand> commands = {
        command(@"View › Show Hidden Files", 13'020),
        command(@"File › Untagged", 0),
        command(@"Go › Twin A", 77),
        command(@"Go › Twin B", 77),
    };
    CHECK(RecentKeys(commands) ==
          std::vector<std::string>{"tag:13020", "File › Untagged", "Go › Twin A", "Go › Twin B"});
    CHECK(RecentKeys({}).empty());
}

TEST_CASE(PREFIX "CollectMenuCommands")
{
    [NSApplication sharedApplication];
    NCCommandPaletteUTTarget *const enabled_target = [[NCCommandPaletteUTTarget alloc] init];
    enabled_target.enable = true;
    NCCommandPaletteUTTarget *const disabled_target = [[NCCommandPaletteUTTarget alloc] init];
    disabled_target.enable = false;

    const auto add = [](NSMenu *_menu, NSString *_title, id _target) -> NSMenuItem * {
        NSMenuItem *const item = [_menu addItemWithTitle:_title action:@selector(run:) keyEquivalent:@""];
        item.target = _target;
        return item;
    };
    const auto add_submenu = [](NSMenu *_menu, NSString *_title) -> NSMenu * {
        NSMenuItem *const holder = [_menu addItemWithTitle:_title action:nil keyEquivalent:@""];
        NSMenu *const submenu = [[NSMenu alloc] initWithTitle:_title];
        holder.submenu = submenu;
        return submenu;
    };

    NSMenu *const root = [[NSMenu alloc] initWithTitle:@"Main"];
    NSMenu *const file = add_submenu(root, @"File");
    add(file, @"New Window", enabled_target);
    [file addItem:NSMenuItem.separatorItem];
    add(file, @"Print", disabled_target);
    add(file, @"Hidden", enabled_target).hidden = true;
    add(file, @"Alternate", enabled_target).alternate = true;
    [file addItemWithTitle:@"No Action" action:nil keyEquivalent:@""];
    add(file, @"", enabled_target); // no title
    add(file, @"Palette", enabled_target);
    add(file, @"With View", enabled_target).view = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 10, 10)];
    NSMenu *const links = add_submenu(file, @"Links");
    add(links, @"Create Link", enabled_target);
    NSMenu *const open_with = add_submenu(file, @"Open With");
    add(open_with, @"Some App", enabled_target);
    NSMenu *const empty = add_submenu(file, @"Empty");
    (void)empty;

    NSMenu *const go = add_submenu(root, @"Go");
    add(go, @"Home", enabled_target);
    add(go, @"A Favorite", enabled_target).representedObject = @"/some/path";
    NSMenu *const hidden_submenu = add_submenu(go, @"Hidden Submenu");
    add(hidden_submenu, @"Inside Hidden", enabled_target);
    [go itemWithTitle:@"Hidden Submenu"].hidden = true;

    NSMenu *const window = add_submenu(root, @"Window");
    add(window, @"Minimize", enabled_target);
    NSWindow *const some_window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 10, 10)
                                                              styleMask:NSWindowStyleMaskBorderless
                                                                backing:NSBackingStoreBuffered
                                                                  defer:true];
    some_window.releasedWhenClosed = false;
    NSMenuItem *const window_item = [window addItemWithTitle:@"Some Window"
                                                      action:@selector(makeKeyAndOrderFront:)
                                               keyEquivalent:@""];
    window_item.target = some_window;

    NSMenuItem *const palette_item = [file itemWithTitle:@"Palette"];
    NSMenu *const excluded_menus[] = {open_with};
    NSMenuItem *const excluded_items[] = {palette_item};
    const auto commands =
        CollectMenuCommands(root, CollectOptions{.excluded_menus = excluded_menus, .excluded_items = excluded_items});

    CHECK(CommandPaletteUTPaths(commands) == std::vector<std::string>{"File › New Window",
                                                                      "File › Print",
                                                                      "File › Alternate",
                                                                      "File › Links › Create Link",
                                                                      "Go › Home",
                                                                      "Window › Minimize"});
    REQUIRE(commands.size() == 6);
    CHECK(commands[0].item == [file itemWithTitle:@"New Window"]);
    CHECK(commands[0].enabled);
    CHECK_FALSE(commands[1].enabled); // validated against its target
    CHECK(commands[3].enabled);

    SECTION("Validation can be turned off")
    {
        [file itemWithTitle:@"Print"].enabled = true;
        file.autoenablesItems = false;
        const auto unvalidated = CollectMenuCommands(root, CollectOptions{.validate = false});
        const auto print = std::ranges::find_if(
            unvalidated, [](const MenuCommand &_c) { return [_c.path isEqualToString:@"File › Print"]; });
        REQUIRE(print != unvalidated.end());
        CHECK(print->enabled);
    }
    SECTION("Excluding a submenu's holder item drops the submenu's items")
    {
        NSMenuItem *const links_holder = [file itemWithTitle:@"Links"];
        NSMenuItem *const excluded_holders[] = {links_holder};
        const auto without_links = CollectMenuCommands(root, CollectOptions{.excluded_items = excluded_holders});
        CHECK(std::ranges::none_of(without_links, [](const MenuCommand &_c) {
            return [_c.path isEqualToString:@"File › Links › Create Link"];
        }));
        CHECK(std::ranges::any_of(
            without_links, [](const MenuCommand &_c) { return [_c.path isEqualToString:@"File › New Window"]; }));
    }
    SECTION("The whole menu can be excluded")
    {
        NSMenu *const excluded_root[] = {root};
        CHECK(CollectMenuCommands(root, CollectOptions{.excluded_menus = excluded_root}).empty());
    }
}

TEST_CASE(PREFIX "ShortcutTitle")
{
    static const std::pair<const char *, int> actions[] = {
        {"menu.command.copy_file_name", 15'030},
        {"menu.command.link_edit", 15'210},
    };
    static const std::pair<const char *, const char *> shortcuts[] = {
        {"menu.command.copy_file_name", "⇧⌘c"},
        {"menu.command.link_edit", ""},
    };
    nc::config::ConfigImpl config{R"({"hotkeyOverrides_v1": {}})",
                                  std::make_shared<nc::config::NonPersistentOverwritesStorage>("")};
    const nc::core::ActionsShortcutsManager manager{actions, shortcuts, config};

    NSMenuItem *const item = [[NSMenuItem alloc] initWithTitle:@"Item" action:nil keyEquivalent:@""];
    SECTION("Known tag uses the shortcuts manager, not the stale key equivalent")
    {
        item.tag = 15'030;
        item.keyEquivalent = @"x";
        item.keyEquivalentModifierMask = NSEventModifierFlagCommand;
        CHECK([ShortcutTitle(item, &manager) isEqualToString:@"⇧⌘C"]);
    }
    SECTION("Known tag without a shortcut")
    {
        item.tag = 15'210;
        CHECK([ShortcutTitle(item, &manager) isEqualToString:@""]);
    }
    SECTION("Unknown tag falls back to the key equivalent, an uppercase letter implies Shift")
    {
        item.tag = 0;
        item.keyEquivalent = @"Z";
        item.keyEquivalentModifierMask = NSEventModifierFlagCommand;
        CHECK([ShortcutTitle(item, &manager) isEqualToString:@"⇧⌘Z"]);
        CHECK([ShortcutTitle(item, nullptr) isEqualToString:@"⇧⌘Z"]);
    }
    SECTION("Backspace and Forward Delete key equivalents are shown as these keys")
    {
        item.tag = 0;
        item.keyEquivalentModifierMask = NSEventModifierFlagCommand;
        item.keyEquivalent = @"\u0008"; // NSBackspaceCharacter, what Backspace is set as
        CHECK([ShortcutTitle(item, &manager) isEqualToString:@"⌘⌫"]);
        item.keyEquivalent = @"\u007f"; // NSDeleteCharacter, what Forward Delete is set as
        CHECK([ShortcutTitle(item, &manager) isEqualToString:@"⌘⌦"]);
    }
    SECTION("No key equivalent")
    {
        item.tag = 0;
        CHECK([ShortcutTitle(item, &manager) isEqualToString:@""]);
    }
}

#undef PREFIX
