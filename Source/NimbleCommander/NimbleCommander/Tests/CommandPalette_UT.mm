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

namespace {

NSEvent *PaletteKey(NSString *_key, unsigned short _key_code, NSEventModifierFlags _modifiers)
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

NSEvent *ArrowKey(unichar _key, unsigned short _key_code, NSEventModifierFlags _modifiers)
{
    return PaletteKey([NSString stringWithCharacters:&_key length:1],
                      _key_code,
                      _modifiers | NSEventModifierFlagNumericPad | NSEventModifierFlagFunction);
}

VFSListingItem MakeListingItem(const VFSHostPtr &_host, std::string _dir, std::string _name, bool _is_dir)
{
    nc::vfs::ListingInput input;
    input.hosts[0] = _host;
    input.directories[0] = std::move(_dir);
    input.filenames.emplace_back(std::move(_name));
    input.unix_modes.emplace_back(_is_dir ? (S_IFDIR | 0755) : (S_IFREG | 0644));
    input.unix_types.emplace_back(_is_dir ? DT_DIR : DT_REG);
    return VFSListingItem{VFSListing::Build(std::move(input)), 0};
}

struct ShownPalette {
    NSWindow *window = nil;
    NSTextField *field = nil;
    NSSegmentedControl *picker = nil;
    NSTableView *table = nil;
    NSMutableArray<NSString *> *hints = [NSMutableArray array];

    [[nodiscard]] bool ShowsTitle(NSString *_title) const
    {
        const NSInteger title_column = [table columnWithIdentifier:@"L"];
        for( NSInteger row = 0; row < table.numberOfRows; ++row ) {
            NSView *const view = [table viewAtColumn:title_column row:row makeIfNecessary:YES];
            if( [view isKindOfClass:NSTableCellView.class] &&
                [static_cast<NSTableCellView *>(view).textField.stringValue isEqualToString:_title] )
                return true;
        }
        return false;
    }

    [[nodiscard]] NSString *SelectedTitle() const
    {
        const NSInteger row = table.selectedRow;
        if( row < 0 )
            return nil;
        NSView *const view = [table viewAtColumn:[table columnWithIdentifier:@"L"] row:row makeIfNecessary:YES];
        return [view isKindOfClass:NSTableCellView.class] ? static_cast<NSTableCellView *>(view).textField.stringValue
                                                          : nil;
    }
};

struct CommandPaletteFixture {
    nc::config::ConfigImpl config{"{}", std::make_shared<nc::config::NonPersistentOverwritesStorage>("")};
    nc::core::ActionsShortcutsManager manager{nc::bootstrap::g_ActionsTags,
                                              nc::bootstrap::g_DefaultActionShortcuts,
                                              config};
    nc::utility::TemporaryFileStorageImpl temporary{NSTemporaryDirectory().fileSystemRepresentation, "palette-test"};
    nc::utility::UTIDBImpl uti;
    nc::panel::FileOpener opener{temporary, uti, 0};
    NCCommandPaletteUTPanel *panel = nil;
    std::vector<MenuCommand> commands;
    nc::panel::actions::OpenWithApplicationsCompletion complete = nil;
    int requests = 0;
    std::shared_ptr<const std::vector<nc::panel::actions::OpenWithApplication>> apps;
    NSURL *folder_url = [NSURL fileURLWithPath:@"/fixture" isDirectory:YES];

    CommandPaletteFixture()
    {
        [NSApplication sharedApplication];
        panel = [[NCCommandPaletteUTPanel alloc]
            initWithItem:MakeListingItem(VFSHost::DummyHost(), "/project/", "file.txt", false)];
        NSMenuItem *const menu_item = [[NSMenuItem alloc] initWithTitle:@"Copy fixture" action:nil keyEquivalent:@""];
        commands.push_back({.item = menu_item, .path = menu_item.title});
        apps = std::make_shared<const std::vector<nc::panel::actions::OpenWithApplication>>(
            std::vector<nc::panel::actions::OpenWithApplication>{
                {.path = @"/System/Applications/Calculator.app", .name = @"Fixture Viewer"}});
    }

    NCCommandPaletteController *MakePalette(bool _folder, NSURL *_url)
    {
        auto *self_ptr = this;
        const nc::panel::actions::OpenWithApplicationsRequest request =
            ^nc::panel::actions::OpenWithApplications(nc::panel::actions::OpenWithApplicationsCompletion _completion)
        {
            self_ptr->complete = [_completion copy];
            ++self_ptr->requests;
            return {};
        };
        return [[NCCommandPaletteController alloc] initWithPanel:static_cast<PanelController *>(static_cast<id>(panel))
                                                        commands:commands
                                                    folderSearch:[[NCCommandPaletteUTFolderSearch alloc] init]
                                                     panelFolder:_url
                                              targetsPanelFolder:_folder
                                                      fileOpener:opener
                                                shortcutsManager:manager
                                                          config:config
                                             requestApplications:request];
    }

    static NCCommandPopoverItem *
    ResultItem(NCCommandPaletteController *_palette, NCCommandPopover *_popover, NSString *_query, NSString *_title)
    {
        for( NCCommandPopoverItem *item in [_palette commandPopover:_popover itemsForSearchString:_query] )
            if( !item.sectionHeader && [item.title isEqualToString:_title] )
                return item;
        return nil;
    }

    static ShownPalette ShowInHost(NCCommandPaletteController *_palette, NSWindow *_host)
    {
        const auto bounds = _host.contentView.bounds;
        [_palette showRelativeToRect:NSMakeRect(0., NSHeight(bounds) - 8., NSWidth(bounds), 0.)
                              ofView:_host.contentView];
        ShownPalette shown;
        for( NSWindow *candidate in NSApp.windows )
            if( [candidate isKindOfClass:NSClassFromString(@"NCCommandPopoverWindow")] && candidate.isVisible ) {
                shown.window = candidate;
                break;
            }
        if( shown.window == nil )
            return shown;
        for( NSView *view in shown.window.contentView.subviews ) {
            if( [view isKindOfClass:NSTextField.class] )
                shown.field = static_cast<NSTextField *>(view);
            else if( [view isKindOfClass:NSScrollView.class] )
                shown.table = static_cast<NSTableView *>(static_cast<NSScrollView *>(view).documentView);
            else if( [view isKindOfClass:NSStackView.class] )
                for( NSView *child in static_cast<NSStackView *>(view).arrangedSubviews ) {
                    if( [child isKindOfClass:NSSegmentedControl.class] )
                        shown.picker = static_cast<NSSegmentedControl *>(child);
                    else if( [child isKindOfClass:NSTextField.class] )
                        [shown.hints addObject:static_cast<NSTextField *>(child).stringValue];
                }
        }
        return shown;
    }
};

std::vector<Candidate> MakeCandidates(std::initializer_list<std::pair<NSString *, NSString *>> _list)
{
    std::vector<Candidate> candidates;
    for( const auto &[title, path] : _list )
        candidates.emplace_back(title, path);
    return candidates;
}

std::vector<std::string> RankedTitles(NSString *_query, std::span<const Candidate> _candidates)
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

std::vector<std::string> MenuCommandPaths(const std::vector<MenuCommand> &_commands)
{
    std::vector<std::string> paths;
    paths.reserve(_commands.size());
    for( const MenuCommand &command : _commands )
        paths.emplace_back(command.path.UTF8String);
    return paths;
}

} // namespace

TEST_CASE(PREFIX "Default palette shortcuts, alias reassignment, and collision check")
{
    [NSApplication sharedApplication];
    using nc::utility::ActionShortcut;
    namespace priority = nc::panel::view::BiddingPriority;
    nc::config::ConfigImpl config{"{}", std::make_shared<nc::config::NonPersistentOverwritesStorage>("")};
    nc::core::ActionsShortcutsManager manager{
        nc::bootstrap::g_ActionsTags, nc::bootstrap::g_DefaultActionShortcuts, config};

    const auto palette_cmds = manager.ActionTagsFromShortcut(ActionShortcut{"⌘p"});
    REQUIRE(palette_cmds);
    REQUIRE(palette_cmds->size() == 1);
    CHECK(manager.ActionFromTag(palette_cmds->front()) == "menu.command.command_palette");
    const auto folder_cmds = manager.ActionTagsFromShortcut(ActionShortcut{"^⌘p"});
    REQUIRE(folder_cmds);
    REQUIRE(folder_cmds->size() == 1);
    CHECK(manager.ActionFromTag(folder_cmds->front()) == "menu.command.panel_folder_palette");

    // Default hotkeys inside an open palette must not collide with each other.
    std::vector<ActionShortcut> used;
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
    CHECK(palette_actions == 8);
    CHECK_FALSE(IsPaletteHotkey("menu.go.enclosing_folder"));
    CHECK_FALSE(IsPaletteHotkey("menu.go.go_to_palette"));
    CHECK_FALSE(IsPaletteHotkey("panel.open_with_palette"));

    // Panel open-with alias defaults to Escape and follows overrides.
    nc::panel::PanelActionsMap actions;
    const auto parent = MakeListingItem(VFSHost::DummyHost(), "/project/", "..", true);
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

TEST_CASE(PREFIX "Async application scan, target switching, and dismissal cancellation")
{
    CommandPaletteFixture f;
    NCCommandPaletteController *const palette = f.MakePalette(false, f.folder_url);
    NCCommandPopover *const popover = [[NCCommandPopover alloc] initWithTitle:@"Search"];
    const auto has_result = [&](NSString *_query, NSString *_title) {
        return CommandPaletteFixture::ResultItem(palette, popover, _query, _title) != nil;
    };

    CHECK(has_result(@"/fixture", @"Copy folder fixture"));
    CHECK_FALSE(has_result(@"/fixture", @"Copy fixture"));
    CHECK_FALSE(has_result(@"", @"Copy Path"));
    CHECK(f.requests == 0);

    SECTION("Pending scan populates results, caches rows, and is reused across target toggles")
    {
        CHECK(has_result(@"copy", @"Copy fixture"));
        CHECK(has_result(@"copy", @"Copy folder fixture"));
        CHECK_FALSE(has_result(@"viewer", @"Fixture Viewer"));
        REQUIRE(f.complete != nil);
        CHECK(f.requests == 1);
        f.complete(f.apps);

        NCCommandPopoverItem *const selection_app =
            CommandPaletteFixture::ResultItem(palette, popover, @"viewer", @"Fixture Viewer");
        REQUIRE(selection_app != nil);
        CHECK(CommandPaletteFixture::ResultItem(palette, popover, @"viewer", @"Fixture Viewer") == selection_app);

        NSEvent *const toggle = PaletteKey(@"p", 35, NSEventModifierFlagControl | NSEventModifierFlagCommand);
        REQUIRE([palette commandPopover:popover performKeyEquivalent:toggle]);
        NCCommandPopoverItem *const folder_app =
            CommandPaletteFixture::ResultItem(palette, popover, @"viewer", @"Fixture Viewer");
        REQUIRE(folder_app != nil);
        CHECK(folder_app.action != selection_app.action);
        CHECK([folder_app.toolTip isEqualToString:@"/fixture"]);
        CHECK(has_result(@"copy", @"Copy Path"));
        CHECK_FALSE(has_result(@"copy", @"Copy fixture"));
        REQUIRE([palette commandPopover:popover performKeyEquivalent:toggle]);
        CHECK(CommandPaletteFixture::ResultItem(palette, popover, @"viewer", @"Fixture Viewer") == selection_app);
        CHECK(f.requests == 1);
    }

    SECTION("Panel-folder entry point starts on the displayed folder")
    {
        NCCommandPaletteController *const folder_palette = f.MakePalette(true, f.folder_url);
        NCCommandPopoverItem *const finder =
            CommandPaletteFixture::ResultItem(folder_palette, popover, @"", @"Open in Finder");
        REQUIRE(finder != nil);
        CHECK([finder.toolTip isEqualToString:@"/fixture"]);
        NCCommandPopoverItem *const terminal =
            CommandPaletteFixture::ResultItem(folder_palette, popover, @"", @"Open in Terminal");
        REQUIRE(terminal != nil);
        CHECK([terminal.toolTip isEqualToString:@"/fixture"]);
        CHECK(CommandPaletteFixture::ResultItem(folder_palette, popover, @"copy", @"Copy Path") != nil);
        CHECK(CommandPaletteFixture::ResultItem(folder_palette, popover, @"copy", @"Copy fixture") == nil);
        CHECK(f.requests == 1);
    }

    SECTION("Rebound target shortcuts take effect inside the palette")
    {
        REQUIRE(f.manager.SetShortcutOverride("menu.command.panel_folder_palette", nc::utility::ActionShortcut{"^⌘b"}));
        REQUIRE(f.manager.SetShortcutOverride("palette.target_panel_folder", nc::utility::ActionShortcut{"⌥⌘\uF703"}));
        // Old keys are swallowed from menus without switching target.
        CHECK([palette commandPopover:popover
                 performKeyEquivalent:PaletteKey(@"p", 35, NSEventModifierFlagControl | NSEventModifierFlagCommand)]);
        CHECK([palette commandPopover:popover
                 performKeyEquivalent:ArrowKey(NSRightArrowFunctionKey, 124, NSEventModifierFlagCommand)]);
        CHECK_FALSE(has_result(@"copy", @"Copy Path"));
        REQUIRE([palette commandPopover:popover
                   performKeyEquivalent:PaletteKey(@"b", 11, NSEventModifierFlagControl | NSEventModifierFlagCommand)]);
        CHECK(has_result(@"copy", @"Copy Path"));
        REQUIRE([palette commandPopover:popover
                   performKeyEquivalent:ArrowKey(NSLeftArrowFunctionKey, 123, NSEventModifierFlagCommand)]);
        CHECK(has_result(@"copy", @"Copy folder fixture"));
        REQUIRE([palette commandPopover:popover
                   performKeyEquivalent:ArrowKey(NSRightArrowFunctionKey,
                                                 124,
                                                 NSEventModifierFlagOption | NSEventModifierFlagCommand)]);
        CHECK(has_result(@"copy", @"Copy Path"));
    }

    SECTION("Dismissal discards an outstanding application scan reply")
    {
        CHECK_FALSE(has_result(@"viewer", @"Fixture Viewer"));
        REQUIRE(f.complete != nil);
        [palette commandPopoverDidClose:popover];
        f.complete(f.apps);
        CHECK_FALSE(has_result(@"viewer", @"Fixture Viewer"));
        CHECK(f.requests == 1);
    }
}

TEST_CASE(PREFIX "Visible palette preserves search, respects bindings, and blocks menu shortcuts")
{
    CommandPaletteFixture f;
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

    // Without a local panel folder, no target picker is shown.
    NCCommandPaletteController *const remote_palette = f.MakePalette(false, nil);
    const ShownPalette remote = CommandPaletteFixture::ShowInHost(remote_palette, host);
    REQUIRE(remote.window != nil);
    CHECK(remote.picker == nil);
    [remote_palette close];

    // Rebind section navigation and unbind target_selection before opening a local palette.
    REQUIRE(f.manager.SetShortcutOverride("palette.previous_section", nc::utility::ActionShortcut{"⌥⌘\uF700"}));
    REQUIRE(f.manager.SetShortcutOverride("palette.next_section", nc::utility::ActionShortcut{"⌥\uF701"}));
    REQUIRE(f.manager.SetShortcutOverride("palette.target_selection", nc::utility::ActionShortcut{}));

    NSString *const long_name = [@"" stringByPaddingToLength:240 withString:@"W" startingAtIndex:0];
    NSURL *const long_url = [NSURL fileURLWithPath:[@"/" stringByAppendingString:long_name] isDirectory:YES];
    NCCommandPaletteController *const palette = f.MakePalette(false, long_url);
    const auto close_palette = at_scope_end([&] { [palette close]; });
    const ShownPalette shown = CommandPaletteFixture::ShowInHost(palette, host);
    REQUIRE(shown.window != nil);
    REQUIRE(shown.field != nil);
    REQUIRE(shown.picker != nil);
    REQUIRE(shown.table != nil);
    CHECK([shown.hints containsObject:@"⌘→ ⌃⌘P"]); // unbound target_selection omitted

    const auto key = [&](NSString *_key, unsigned short _key_code, NSEventModifierFlags _modifiers) {
        return [shown.window performKeyEquivalent:PaletteKey(_key, _key_code, _modifiers)];
    };

    // Target toggle keeps search query, clamps width to screen, and picker click returns focus to field editor.
    NSTextView *const editor = static_cast<NSTextView *>(shown.field.currentEditor);
    REQUIRE(editor != nil);
    CHECK(shown.window.firstResponder == editor);
    [editor insertText:@"copy" replacementRange:editor.selectedRange];
    REQUIRE(shown.ShowsTitle(@"Copy fixture"));
    REQUIRE(key(@"p", 35, NSEventModifierFlagControl | NSEventModifierFlagCommand));
    CHECK(shown.picker.selectedSegment == 1);
    CHECK([editor.string isEqualToString:@"copy"]);
    CHECK(shown.ShowsTitle(@"Copy Path"));
    CHECK(shown.window.frame.size.width <= screen_frame.size.width);

    REQUIRE([shown.window makeFirstResponder:shown.table]);
    shown.picker.selectedSegment = 0;
    REQUIRE([NSApp sendAction:shown.picker.action to:shown.picker.target from:shown.picker]);
    CHECK(shown.window.firstResponder == shown.field.currentEditor);
    CHECK(shown.ShowsTitle(@"Copy fixture"));

    // Shift+Cmd+Left selects search text instead of switching target.
    REQUIRE([shown.window performKeyEquivalent:ArrowKey(NSRightArrowFunctionKey, 124, 0)]);
    REQUIRE([shown.window performKeyEquivalent:ArrowKey(NSLeftArrowFunctionKey,
                                                        123,
                                                        NSEventModifierFlagCommand | NSEventModifierFlagShift)]);
    CHECK(NSEqualRanges(shown.field.currentEditor.selectedRange, NSMakeRange(0, 4)));
    CHECK(shown.picker.selectedSegment == 0);

    // Switch to panel folder, populate apps, and verify rebound section navigation.
    REQUIRE([shown.window performKeyEquivalent:ArrowKey(NSRightArrowFunctionKey, 124, NSEventModifierFlagCommand)]);
    REQUIRE(f.complete != nil);
    f.complete(f.apps);
    NSTextView *const folder_editor = static_cast<NSTextView *>(shown.field.currentEditor);
    [folder_editor selectAll:nil];
    [folder_editor deleteBackward:nil];
    REQUIRE([shown.SelectedTitle() isEqualToString:@"Open in Finder"]);
    REQUIRE(key(@"\uF701", 125, NSEventModifierFlagOption));
    CHECK([shown.SelectedTitle() isEqualToString:@"Fixture Viewer"]);
    REQUIRE(key(@"\uF700", 126, NSEventModifierFlagOption | NSEventModifierFlagCommand));
    CHECK([shown.SelectedTitle() isEqualToString:@"Open in Finder"]);

    // Menu shortcuts (F8, Cmd+O, Ctrl+Return, F5, Shift+Ctrl+Tab) are absorbed without closing or mutating,
    // while search editing shortcuts (Cmd+A including non-Latin layout, Cmd+Backspace, Undo/Redo) still work.
    REQUIRE([shown.window makeFirstResponder:shown.table]);
    CHECK(key(@"\uF70B", 100, NSEventModifierFlagFunction));
    CHECK(key(@"o", 31, NSEventModifierFlagCommand));
    CHECK(key(@"\r", 36, NSEventModifierFlagControl));
    CHECK(shown.window.isVisible);
    CHECK([shown.SelectedTitle() isEqualToString:@"Open in Finder"]);

    REQUIRE([shown.window makeFirstResponder:shown.field]);
    NSTextView *const edit = static_cast<NSTextView *>(shown.field.currentEditor);
    REQUIRE(edit != nil);
    [edit insertText:@"open" replacementRange:edit.selectedRange];
    [NSRunLoop.currentRunLoop runMode:NSDefaultRunLoopMode beforeDate:NSDate.date];
    CHECK(key(@"\uF70B", 100, NSEventModifierFlagFunction));
    CHECK(key(@"o", 31, NSEventModifierFlagCommand));
    CHECK(key(@"\r", 36, NSEventModifierFlagControl));
    CHECK(key(@"\x19", 48, NSEventModifierFlagControl | NSEventModifierFlagShift));
    CHECK(key(@"\uF708", 96, NSEventModifierFlagFunction)); // F5 must not open word-completion popup
    CHECK(shown.window.firstResponder == edit);
    CHECK([edit.string isEqualToString:@"open"]);
    CHECK(key(@"ф", 0, NSEventModifierFlagCommand)); // non-Latin layout Cmd+A still selects all
    CHECK(NSEqualRanges(edit.selectedRange, NSMakeRange(0, 4)));
    CHECK(key(@"\x7f", 51, NSEventModifierFlagCommand));
    CHECK([edit.string isEqualToString:@""]);
    CHECK(key(@"z", 6, NSEventModifierFlagCommand));
    CHECK([edit.string isEqualToString:@"open"]);
    CHECK(key(@"Z", 6, NSEventModifierFlagCommand | NSEventModifierFlagShift));
    CHECK([edit.string isEqualToString:@""]);
}

TEST_CASE(PREFIX "Palette hotkey classification and assignment guard")
{
    using nc::utility::ActionShortcut;
    for( const char *typed :
         {"\uF70b", "⇧\uF70b", "⌘\x7f", "⌥\x7f", "⌘\uF728", "⇧⌘\uF702", "\uF701", "^a", "^m", "^\uF709", "^⌥\uF702"} )
        CHECK(IsTypedPaletteKey(ActionShortcut{typed}));
    for( const char *refused :
         {"⌘o", "⌘q", "⌘w", "^⌘a", "⇧⌘n", "⌥⌘\x1b", "⌘1", "^\r", "^\x03", "^\t", "⇧^\t", "⇧^\x19", "^⌥o", "^⌥k"} )
        CHECK_FALSE(IsTypedPaletteKey(ActionShortcut{refused}));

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
    CHECK(CanAssignShortcut("panel.show_preview", ActionShortcut{" "}));
    CHECK(CanAssignShortcut("panel.go_root", ActionShortcut{"/"}));
}

TEST_CASE(PREFIX "Finder and Open With use the enclosing folder for a local dotdot row")
{
    struct LocalHost : VFSHost {
        LocalHost() : VFSHost("", nullptr, "Finder eligibility test") {}
        bool IsNativeFS() const noexcept override { return true; }
    };
    const auto local = std::make_shared<LocalHost>();
    using nc::panel::CanRevealInFinder;
    using nc::panel::LocalParentForDotDot;
    using nc::panel::actions::CanOpenWithApplication;
    const auto folder = MakeListingItem(local, "/Users/example/", "project", true);
    const auto parent = MakeListingItem(local, "/Users/example/project/", "..", true);
    const auto parent_is_root = MakeListingItem(local, "/Users/", "..", true);
    const auto no_parent = MakeListingItem(local, "/", "..", true);
    const auto remote_parent = MakeListingItem(VFSHost::DummyHost(), "/project/", "..", true);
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

TEST_CASE(PREFIX "FuzzyScore, Rank, and query normalization")
{
    // Subsequence matching and scoring preferences
    CHECK(FuzzyScore(u"", u"anything") == 0);
    CHECK(FuzzyScore(u"cpy", u"copy to...").has_value());
    CHECK_FALSE(FuzzyScore(u"ypc", u"copy").has_value());
    CHECK_FALSE(FuzzyScore(u"copyy", u"copy").has_value());
    CHECK_FALSE(FuzzyScore(u"a", u"").has_value());
    CHECK(*FuzzyScore(u"re", u"refresh") > *FuzzyScore(u"re", u"compare folders"));
    CHECK(*FuzzyScore(u"cop", u"copy to...") > *FuzzyScore(u"cop", u"compress..."));
    CHECK(*FuzzyScore(u"in", u"copy item name") > *FuzzyScore(u"in", u"find next"));

    CHECK(IsBlankQuery(@""));
    CHECK(IsBlankQuery(@" \t\n "));
    CHECK_FALSE(IsBlankQuery(@" a"));

    // Case-, diacritic-, and whitespace-insensitive matching
    const auto normalized = MakeCandidates({
        {@"Copy To...", @"Command › Copy To..."},
        {@"Café Menu", @"Help › Café Menu"},
    });
    CHECK(RankedTitles(@"  COPY\tto ", normalized) == std::vector<std::string>{"copy to..."});
    CHECK(RankedTitles(@"cafe", normalized) == std::vector<std::string>{"cafe menu"});
    CHECK(RankedTitles(@"CAFÉ", normalized) == std::vector<std::string>{"cafe menu"});

    // Best match ordering, word starts, and empty/tie stability
    const auto ranked = MakeCandidates({
        {@"Compress...", @"Command › Compress..."},
        {@"Find Next", @"File › Find Next"},
        {@"Copy Item Name", @"Command › Copy Item Name"},
        {@"Copy To...", @"Command › Copy To..."},
    });
    CHECK(RankedTitles(@"cop", ranked) == std::vector<std::string>{"copy to...", "copy item name", "compress..."});
    CHECK(RankedTitles(@"in", ranked) == std::vector<std::string>{"copy item name", "find next"});
    CHECK(Rank(@"   ", ranked) == std::vector<size_t>{0, 1, 2, 3});
    const auto twins = MakeCandidates({{@"Open", @"File › Open"}, {@"Open", @"Go › Open"}});
    CHECK(Rank(@"open", twins) == std::vector<size_t>{0, 1});

    // Menu-path matching and title-match bonus
    const auto paths = MakeCandidates({
        {@"By Name", @"View › Sorting › By Name"},
        {@"Resort Items", @"Edit › Resort Items"},
        {@"Swap Panels", @"View › Swap Panels"},
    });
    CHECK(RankedTitles(@"sorting name", paths) == std::vector<std::string>{"by name"});
    CHECK(RankedTitles(@"view", paths) == std::vector<std::string>{"by name", "swap panels"});
    CHECK(RankedTitles(@"sort", paths) == std::vector<std::string>{"resort items", "by name"});
    CHECK(*CandidateScore(u"sort", paths[1]) > *CandidateScore(u"sort", paths[0]));

    // Disabled commands sort after enabled ones
    std::vector<Candidate> mixed;
    mixed.emplace_back(@"Copy", @"Edit › Copy", false);
    mixed.emplace_back(@"Copy Item Name", @"Command › Copy Item Name", true);
    CHECK(RankedTitles(@"copy", mixed) == std::vector<std::string>{"copy item name", "copy"});
}

TEST_CASE(PREFIX "SearchHistory and Best Match respect exact titles, availability, and expiry")
{
    constexpr double now = 1234567890.;
    std::vector<Candidate> candidates;
    candidates.emplace_back(@"Refresh", @"View › Refresh", true, "refresh");
    candidates.emplace_back(@"Reveal in Finder", @"Reveal in Finder", true, "reveal");
    const auto query = FoldQuery(@"  RE  ");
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

    std::vector<Candidate> exact;
    exact.emplace_back(@"Copy", @"Edit › Copy", true, "copy");
    exact.emplace_back(@"Copy Item Name", @"Command › Copy Item Name", true, "copy-name");
    const auto copy_q = FoldQuery(@"copy");
    history.Record("copy-name", copy_q, now);
    CHECK(RankSearch(copy_q, exact, history, now).best_match == 0);
    exact[0].enabled = false;
    CHECK(RankSearch(copy_q, exact, history, now).best_match == 1);
    exact[1].enabled = false;
    CHECK_FALSE(RankSearch(copy_q, exact, history, now).best_match);
}

TEST_CASE(PREFIX "RecentCommands, OrderForEmptyQuery, and RecentKeys")
{
    RecentCommands recent{3};
    CHECK(recent.Keys().empty());
    recent.Add("a");
    recent.Add("b");
    recent.Add("a");
    CHECK(std::ranges::equal(recent.Keys(), std::vector<std::string>{"a", "b"}));
    recent.Add("c");
    recent.Add("d");
    CHECK(std::ranges::equal(recent.Keys(), std::vector<std::string>{"d", "c", "a"}));

    // Empty-query ordering: MRU enabled items first, missing/disabled items stay out of recent section, tag tracks
    // renames.
    std::vector<Candidate> candidates;
    candidates.emplace_back(@"New Window", @"File › New Window", true);
    candidates.emplace_back(@"Paste", @"Edit › Paste", false);
    candidates.emplace_back(@"Refresh", @"View › Refresh", true);
    candidates.emplace_back(@"Hide Hidden Files", @"View › Hide Hidden Files", true, "tag:13020");
    RecentCommands empty_recent;
    CHECK(OrderForEmptyQuery(candidates, empty_recent).recent.empty());
    CHECK(OrderForEmptyQuery(candidates, empty_recent).others == std::vector<size_t>{0, 1, 2, 3});

    empty_recent.Add("View › Refresh");
    empty_recent.Add("Gone › Command");
    empty_recent.Add("Edit › Paste"); // disabled
    empty_recent.Add("tag:13020");    // matched by stable tag despite renamed title
    const auto order = OrderForEmptyQuery(candidates, empty_recent);
    CHECK(order.recent == std::vector<size_t>{3, 2});
    CHECK(order.others == std::vector<size_t>{0, 1});

    const auto make_cmd = [](NSString *_path, NSInteger _tag) {
        NSMenuItem *const item = [[NSMenuItem alloc] initWithTitle:@"Item" action:@selector(run:) keyEquivalent:@""];
        item.tag = _tag;
        return MenuCommand{.item = item, .path = _path, .enabled = true};
    };
    const std::vector<MenuCommand> cmds = {
        make_cmd(@"View › Show Hidden Files", 13'020),
        make_cmd(@"File › Untagged", 0),
        make_cmd(@"Go › Twin A", 77),
        make_cmd(@"Go › Twin B", 77),
    };
    CHECK(RecentKeys(cmds) == std::vector<std::string>{"tag:13020", "File › Untagged", "Go › Twin A", "Go › Twin B"});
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
    add(file, @"", enabled_target);
    add(file, @"Palette", enabled_target);
    add(file, @"With View", enabled_target).view = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 10, 10)];
    NSMenu *const links = add_submenu(file, @"Links");
    add(links, @"Create Link", enabled_target);
    NSMenu *const open_with = add_submenu(file, @"Open With");
    add(open_with, @"Some App", enabled_target);
    (void)add_submenu(file, @"Empty");

    NSMenu *const go = add_submenu(root, @"Go");
    add(go, @"Home", enabled_target);
    add(go, @"A Favorite", enabled_target).representedObject = @"/some/path";
    NSMenuItem *const location = [go addItemWithTitle:@"Project" action:@selector(goToLocation:) keyEquivalent:@""];
    location.target = enabled_target;
    location.representedObject = @"/tmp/projects";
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

    NSMenu *const excluded_menus[] = {open_with};
    NSMenuItem *const excluded_items[] = {[file itemWithTitle:@"Palette"]};
    const auto commands =
        CollectMenuCommands(root, CollectOptions{.excluded_menus = excluded_menus, .excluded_items = excluded_items});

    CHECK(MenuCommandPaths(commands) == std::vector<std::string>{"File › New Window",
                                                                 "File › Print",
                                                                 "File › Alternate",
                                                                 "File › Links › Create Link",
                                                                 "Go › Home",
                                                                 "Window › Minimize"});
    REQUIRE(commands.size() == 6);
    CHECK(commands[0].item == [file itemWithTitle:@"New Window"]);
    CHECK(commands[0].enabled);
    CHECK_FALSE(commands[1].enabled);

    SECTION("Opted-in location action includes location items without other payloads")
    {
        const auto with_locs = CollectMenuCommands(
            root, CollectOptions {
                .excluded_menus = excluded_menus, .excluded_items = excluded_items,
                .location_action = @selector(goToLocation:)
            });
        CHECK(std::ranges::any_of(with_locs, [&](const MenuCommand &_c) { return _c.item == location && _c.enabled; }));
        CHECK(std::ranges::none_of(with_locs,
                                   [](const MenuCommand &_c) { return [_c.path isEqualToString:@"Go › A Favorite"]; }));
    }
    SECTION("Validation can be disabled and submenu holders or root can be excluded")
    {
        [file itemWithTitle:@"Print"].enabled = true;
        file.autoenablesItems = false;
        const auto unvalidated = CollectMenuCommands(root, CollectOptions{.validate = false});
        const auto print = std::ranges::find_if(
            unvalidated, [](const MenuCommand &_c) { return [_c.path isEqualToString:@"File › Print"]; });
        REQUIRE(print != unvalidated.end());
        CHECK(print->enabled);

        NSMenuItem *const excluded_holders[] = {[file itemWithTitle:@"Links"]};
        const auto without_links = CollectMenuCommands(root, CollectOptions{.excluded_items = excluded_holders});
        CHECK(std::ranges::none_of(without_links, [](const MenuCommand &_c) {
            return [_c.path isEqualToString:@"File › Links › Create Link"];
        }));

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
    item.tag = 15'030;
    item.keyEquivalent = @"x";
    item.keyEquivalentModifierMask = NSEventModifierFlagCommand;
    CHECK([ShortcutTitle(item, &manager) isEqualToString:@"⇧⌘C"]);

    item.tag = 15'210;
    CHECK([ShortcutTitle(item, &manager) isEqualToString:@""]);

    item.tag = 0;
    item.keyEquivalent = @"Z";
    item.keyEquivalentModifierMask = NSEventModifierFlagCommand;
    CHECK([ShortcutTitle(item, &manager) isEqualToString:@"⇧⌘Z"]);
    CHECK([ShortcutTitle(item, nullptr) isEqualToString:@"⇧⌘Z"]);

    item.keyEquivalent = @"\u0008"; // NSBackspaceCharacter
    CHECK([ShortcutTitle(item, &manager) isEqualToString:@"⌘⌫"]);
    item.keyEquivalent = @"\u007f"; // NSDeleteCharacter
    CHECK([ShortcutTitle(item, &manager) isEqualToString:@"⌘⌦"]);

    item.keyEquivalent = @"";
    CHECK([ShortcutTitle(item, &manager) isEqualToString:@""]);
}

TEST_CASE(PREFIX "Matches Chinese commands and paths by pinyin initials")
{
    const auto candidates = MakeCandidates({
        {@"查找文件…", @"文件 › 查找文件…"},
        {@"同步文件夹", @"命令 › 同步文件夹"},
        {@"拷贝 UTF-8 路径", @"编辑 › 拷贝 UTF-8 路径"},
        {@"2026项目", @"/Users/lim/2026项目"},
        {@"Plain English", @"File › Plain English"},
    });

    CHECK(candidates[0].title_pinyin == u"czwj…");
    CHECK(candidates[0].path_pinyin == u"wj › czwj…");
    CHECK(candidates[1].title_pinyin == u"tbwjj");
    CHECK(candidates[2].title_pinyin == u"kb utf-8 lj");
    CHECK(candidates[3].title_pinyin == u"2026xm");
    CHECK(candidates[4].title_pinyin.empty());
    CHECK(candidates[4].path_pinyin.empty());

    CHECK(Rank(@"czwj", candidates) == std::vector<size_t>{0});
    CHECK(Rank(@"CZWJ", candidates) == std::vector<size_t>{0});
    CHECK(Rank(@"tbwjj", candidates) == std::vector<size_t>{1});
    // Cross-menu path initials: "文件" + "查找"
    CHECK(Rank(@"wjcz", candidates) == std::vector<size_t>{0});
    // Mixed Chinese + ASCII + digits
    CHECK(Rank(@"kbutf8", candidates) == std::vector<size_t>{2});
    CHECK(Rank(@"2026xm", candidates) == std::vector<size_t>{3});
    // Literal Chinese search still works
    CHECK(Rank(@"查找", candidates) == std::vector<size_t>{0});
    // Pure numeric search matches literally without requiring pinyin
    CHECK(Rank(@"2026", candidates) == std::vector<size_t>{3});
}

TEST_CASE(PREFIX "Literal matches outrank pinyin-initials matches and history promotes pinyin choices")
{
    const std::vector<Candidate> candidates = {
        Candidate{@"释放空间", @"命令 › 释放空间", true, "free-space"},
        Candidate{@"Safari", @"Safari", true, "app:safari"},
        Candidate{@"实时汇总", @"命令 › 实时汇总", true, "live-summary"},
        Candidate{@"SSH", @"SSH", true, "app:ssh"},
        Candidate{@"查找文件…", @"文件 › 查找文件…", true, "tag:11050"},
    };

    // Literal "Safari" outranks pinyin "释放空间" ("sfkj") for "sf".
    const auto sf_ranked = Rank(@"sf", candidates);
    REQUIRE(sf_ranked.size() == 2);
    CHECK(sf_ranked[0] == 1);
    CHECK(sf_ranked[1] == 0);

    // Exact literal "SSH" is best_match over pinyin "实时汇总" ("sshz").
    const auto ssh_ranking = RankSearch(u"ssh", candidates, SearchHistory{}, 1000.);
    REQUIRE(ssh_ranking.matches.size() == 2);
    CHECK(ssh_ranking.matches[0] == 3);
    CHECK(ssh_ranking.best_match == 3);

    // Pinyin match alone does not trigger exact_title best_match...
    const auto before_history = RankSearch(u"czwj", candidates, SearchHistory{}, 1000.);
    CHECK(before_history.matches == std::vector<size_t>{4});
    CHECK(!before_history.best_match.has_value());

    // ...until the user picks it for that pinyin query, after which SearchHistory promotes it.
    SearchHistory history;
    history.Record("tag:11050", u"czwj", 1000.);
    const auto after_history = RankSearch(u"czwj", candidates, history, 1060.);
    CHECK(after_history.matches == std::vector<size_t>{4});
    CHECK(after_history.best_match == 4);
}

#undef PREFIX
