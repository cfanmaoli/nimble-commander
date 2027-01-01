// Copyright (C) 2026 The Das Commander contributors. Subject to GNU General Public License version 3.
#include "ShowCommandPalette.h"
#include "ShowGoToPalette.h"
#include "../MainWindowFilePanelState.h"
#include "../FinderReveal.h"
#include "../PanelController.h"
#include "../PanelController+DataAccess.h"
#include "../PanelControllerActionsDispatcher.h"
#include "../PanelView.h"
#include <Base/algo.h>
#include <NimbleCommander/Core/ExternalTerminal.h>
#include <Utility/ActionsShortcutsManager.h>
#include <Utility/NSMenu+Hierarchical.h>
#include <Utility/ObjCpp.h>
#include <Utility/StringExtras.h>

#include <algorithm>
#include <initializer_list>
#include <string>
#include <vector>

using namespace nc::panel;
using namespace nc::panel::command_palette;

// The palette being shown, kept alive until it closes.
static NCCommandPaletteController *g_CurrentPalette = nil;

// The commands run from the palette during this session, the most recent first.
[[clang::no_destroy]] static RecentCommands g_RecentCommands;
static NSString *const g_PaletteUsageDefaultsKey = @"FilePanelsCommandPaletteUsage";

static SearchHistory &UsageHistory()
{
    [[clang::no_destroy]] static SearchHistory history{
        [NSUserDefaults.standardUserDefaults arrayForKey:g_PaletteUsageDefaultsKey]};
    return history;
}

static void RecordChoice(std::string_view _key, std::u16string_view _query)
{
    auto &history = UsageHistory();
    history.Record(_key, _query, NSDate.date.timeIntervalSince1970);
    [NSUserDefaults.standardUserDefaults setObject:history.StoredVisits() forKey:g_PaletteUsageDefaultsKey];
}

static std::string ApplicationKey(NSString *_path)
{
    return std::string("app:") + _path.fileSystemRepresentation;
}

// The tag of the Help > Debug submenu, which is hidden unless Option is held (see NCHelpMenuDelegate).
static constexpr NSInteger g_DebugSubmenuTag = 17'020;

static bool CanRunInWindow(NSWindow *_window)
{
    // The window the palette was opened for must be key again, so that the action goes through the same responder
    // chain as it would from the menu, e.g. to the focused panel.
    return _window != nil && _window.isVisible && _window.isKeyWindow && _window.attachedSheet == nil;
}

static bool IsLocation(NSMenuItem *_item)
{
    return _item.action == @selector(OnGoToFavoriteLocation:) && _item.representedObject != nil;
}

static bool RunMenuItem(NSMenuItem *_item)
{
    // Recent locations are rebuilt on every menu update. Run the captured location through the normal action.
    if( IsLocation(_item) )
        return [NSApp sendAction:_item.action to:nil from:_item];

    NSMenu *const menu = _item.menu;
    if( menu == nil )
        return false;

    // Validate again, the state might have changed since the palette was opened. Validation can also hide the item,
    // e.g. File > Close Window with a single tab, or rebuild the menu.
    [menu update];
    if( _item.menu != menu )
        return false;
    const NSInteger index = [menu indexOfItem:_item];
    if( index < 0 || _item.hiddenOrHasHiddenAncestor || !_item.enabled )
        return false;

    [menu performActionForItemAtIndex:index];
    return true;
}

static void
AppendSection(NSMutableArray<NCCommandPopoverItem *> *_items, NSString *_title, NSArray<NCCommandPopoverItem *> *_rows)
{
    if( _rows.count == 0 )
        return;
    [_items addObject:[NCCommandPopoverItem sectionHeaderWithTitle:_title]];
    [_items addObjectsFromArray:_rows];
}

static constexpr std::string_view g_PanelFolderAction = "menu.command.panel_folder_palette";

static NCCommandPopoverItem *SearchMessage(NSString *_title)
{
    NCCommandPopoverItem *const item = [[NCCommandPopoverItem alloc] init];
    item.title = _title;
    item.enabled = false;
    return item;
}

static NSURL *CurrentLocalFolder(PanelController *_panel)
{
    if( (!_panel.isUniform && !_panel.isFlatView) || !_panel.vfs || !_panel.vfs->IsNativeFS() )
        return nil;
    const auto path = _panel.currentDirectoryPath;
    return path.empty() ? nil
                        : [NSURL fileURLWithFileSystemRepresentation:path.c_str() isDirectory:YES relativeToURL:nil];
}

static NSString *LocationsSectionTitle()
{
    return NSLocalizedString(@"Locations", "Quick actions section");
}

static NSString *OpenWithSectionTitle()
{
    return NSLocalizedString(@"Open With", "Quick actions section");
}

static NSString *CommandsSectionTitle()
{
    return NSLocalizedString(@"Commands", "Quick actions section");
}

@implementation NCCommandPaletteController {
    __weak NSWindow *m_Window;
    __weak PanelController *m_Panel;
    std::shared_ptr<const std::vector<VFSListingItem>> m_Selection;
    FileOpener *m_FileOpener;
    NCPaletteFolderSearch *m_FolderSearch;
    NSURL *m_PanelFolder;
    bool m_TargetsPanelFolder;
    NSSegmentedControl *m_TargetControl;
    NSTextField *m_TargetLabel;
    NSArray<NCCommandPopoverItem *> *m_PanelFolderActions;
    std::vector<Candidate> m_PanelFolderCandidates;
    const nc::utility::ActionsShortcutsManager *m_ShortcutsManager;
    const nc::config::Config *m_Config;
    bool m_PassingKeyOn;
    bool m_ApplicationsRequested;
    bool m_CanOpenWithApplication;
    bool m_Closed;
    actions::OpenWithApplicationsRequest m_RequestApplications;
    actions::OpenWithApplications m_Applications;
    NSMutableDictionary<NSString *, NCCommandPopoverItem *> *m_ApplicationItems;
    NSMutableDictionary<NSString *, NCCommandPopoverItem *> *m_PanelFolderApplicationItems;
    std::vector<MenuCommand> m_Commands;
    std::vector<Candidate> m_Candidates;
    std::u16string m_Query;
    NSArray<NCCommandPopoverItem *> *m_Items;        // one per non-app candidate, same indices
    NSArray<NCCommandPopoverItem *> *m_InitialItems; // the list shown for an empty query, with section headers
    NCCommandPopover *m_Popover;
}

- (instancetype)initWithPanel:(PanelController *)_panel
                     commands:(std::vector<MenuCommand>)_commands
                 folderSearch:(NCPaletteFolderSearch *)_folder_search
                  panelFolder:(NSURL *)_panel_folder
           targetsPanelFolder:(bool)_targets_panel_folder
                   fileOpener:(FileOpener &)_file_opener
             shortcutsManager:(const nc::utility::ActionsShortcutsManager &)_shortcuts_manager
                       config:(const nc::config::Config &)_config
          requestApplications:(actions::OpenWithApplicationsRequest)_request_applications
{
    self = [super init];
    if( self ) {
        m_Window = _panel.view.window;
        m_Panel = _panel;
        m_Selection =
            std::make_shared<const std::vector<VFSListingItem>>(_panel.selectedEntriesOrFocusedEntryWithDotDot);
        m_FileOpener = &_file_opener;
        m_Config = &_config;
        m_FolderSearch = _folder_search;
        m_PanelFolder = _panel_folder;
        m_TargetsPanelFolder = _targets_panel_folder && m_PanelFolder != nil;
        m_ShortcutsManager = &_shortcuts_manager;
        m_CanOpenWithApplication = actions::CanOpenWithApplication(*m_Selection);
        m_RequestApplications = [_request_applications copy];
        m_ApplicationItems = [NSMutableDictionary dictionary];
        m_PanelFolderApplicationItems = [NSMutableDictionary dictionary];
        m_Commands = std::move(_commands);

        NSMutableArray<NCCommandPopoverItem *> *const items = [NSMutableArray arrayWithCapacity:m_Commands.size() + 1];
        std::vector<std::string> keys = RecentKeys(m_Commands);
        m_Candidates.reserve(m_Commands.size());
        for( size_t idx = 0; idx < m_Commands.size(); ++idx ) {
            const MenuCommand &command = m_Commands[idx];
            NSString *const path = IsLocation(command.item) ? command.item.toolTip ?: command.path : command.path;
            if( IsLocation(command.item) )
                keys[idx] = std::string("location:") + (command.item.toolTip ?: command.item.title).UTF8String;
            m_Candidates.emplace_back(command.item.title, path, command.enabled, std::move(keys[idx]));

            NCCommandPopoverItem *const item = [[NCCommandPopoverItem alloc] init];
            item.title = command.path;
            item.shortcut = ShortcutTitle(command.item, &_shortcuts_manager);
            item.enabled = command.enabled;
            item.toolTip = command.item.toolTip;
            item.target = self;
            item.action = @selector(onCommandChosen:);
            item.tag = static_cast<NSInteger>(idx);
            [items addObject:item];
        }
        if( CanRevealInFinder(*m_Selection) ) {
            NCCommandPopoverItem *const reveal = [[NCCommandPopoverItem alloc] init];
            reveal.title = NSLocalizedString(@"Reveal in Finder", "Reveal selected items in Finder");
            reveal.target = self;
            reveal.action = @selector(onRevealChosen:);
            m_Candidates.emplace_back(reveal.title, reveal.title, true, "reveal-in-finder");
            [items addObject:reveal];
        }
        m_PanelFolderActions = [self makePanelFolderActions];
        for( NCCommandPopoverItem *action in m_PanelFolderActions )
            m_PanelFolderCandidates.emplace_back(action.title, action.title);
        m_Items = items;

        m_Popover = [[NCCommandPopover alloc]
            initWithTitle:NSLocalizedString(@"Search commands, apps, and folders", "Quick actions search field")];
        m_Popover.delegate = self;
        m_Popover.searchAccessoryView = [self makeAccessory];
        m_Popover.minimumTitleWidth = 480.;
        m_Popover.focusesSearchField = true;
        m_FolderSearch.popover = m_Popover;
        m_Popover.allowsNumericHotkeys = false;
        m_Popover.allowsSpacesInSearch = true;
        m_Popover.maximumVisibleRows = 18;
        // Return must run the command the user has seen selected, not one that slid under a stationary pointer.
        m_Popover.hoverSelectsRowsOnlyOnMovement = true;

        NSMutableArray<NCCommandPopoverItem *> *const initial_items = [NSMutableArray array];
        NSArray<NCCommandPopoverItem *> *const apps = [self suggestedApplicationItems];
        const EmptyQueryOrder order = OrderForEmptyQuery(m_Candidates, g_RecentCommands);
        if( !order.recent.empty() ) {
            [initial_items addObject:[NCCommandPopoverItem
                                         sectionHeaderWithTitle:NSLocalizedString(
                                                                    @"Recently Used",
                                                                    "Section of the command palette with the recently "
                                                                    "used commands")]];
            for( const size_t idx : order.recent )
                [initial_items addObject:m_Items[idx]];
        }
        NSMutableArray<NCCommandPopoverItem *> *const locations = [NSMutableArray array];
        NSMutableArray<NCCommandPopoverItem *> *const commands = [NSMutableArray array];
        for( const size_t idx : order.others ) {
            auto *const group = idx < m_Commands.size() && IsLocation(m_Commands[idx].item) ? locations : commands;
            [group addObject:m_Items[idx]];
        }
        AppendSection(initial_items, LocationsSectionTitle(), locations);
        AppendSection(initial_items, OpenWithSectionTitle(), apps);
        if( m_FolderSearch != nil )
            [initial_items addObjectsFromArray:[m_FolderSearch itemsMatchingString:@""]];
        AppendSection(initial_items, CommandsSectionTitle(), commands);
        m_InitialItems = initial_items;
    }
    return self;
}

// The current shortcuts of the actions, e.g. "⌘← ⌘→", or an empty string if none is assigned.
static NSString *ShortcutsHint(const nc::utility::ActionsShortcutsManager &_manager,
                               std::initializer_list<std::string_view> _actions)
{
    NSMutableArray<NSString *> *const parts = [NSMutableArray array];
    for( const std::string_view action : _actions )
        if( const auto shortcuts = _manager.ShortcutsFromAction(action); shortcuts && !shortcuts->empty() )
            if( NSString *const pretty = shortcuts->front().PrettyString(); pretty.length != 0 )
                [parts addObject:pretty];
    return [parts componentsJoinedByString:@" "];
}

static NSTextField *HintLabel(NSString *_text, NSString *_tool_tip)
{
    NSTextField *const hint = [NSTextField labelWithString:_text];
    hint.textColor = NSColor.secondaryLabelColor;
    hint.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
    hint.lineBreakMode = NSLineBreakByTruncatingTail;
    hint.toolTip = _tool_tip;
    [hint setAccessibilityLabel:[NSString stringWithFormat:@"%@: %@", _tool_tip, _text]];
    [hint setContentHuggingPriority:NSLayoutPriorityRequired forOrientation:NSLayoutConstraintOrientationHorizontal];
    // Long custom shortcuts are truncated after the target name, rather than overflowing the palette.
    [hint setContentCompressionResistancePriority:NSLayoutPriorityDefaultHigh
                                   forOrientation:NSLayoutConstraintOrientationHorizontal];
    return hint;
}

// The row under the search field: the target picker for a local panel folder, and the palette's own shortcuts.
- (NSView *)makeAccessory
{
    NSStackView *const accessory = [[NSStackView alloc] init];
    accessory.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    accessory.alignment = NSLayoutAttributeCenterY;
    accessory.spacing = 8.;
    [accessory setClippingResistancePriority:NSLayoutPriorityDefaultLow
                              forOrientation:NSLayoutConstraintOrientationHorizontal];

    if( m_PanelFolder != nil ) {
        const bool parent = m_Selection->size() == 1 && m_Selection->front().IsDotDot();
        NSString *const selection_title = parent ? NSLocalizedString(@"Parent Folder", "Palette target")
                                                 : NSLocalizedString(@"Selection", "Palette target");
        m_TargetControl = [NSSegmentedControl
            segmentedControlWithLabels:@[selection_title, NSLocalizedString(@"Panel Folder", "Palette target")]
                          trackingMode:NSSegmentSwitchTrackingSelectOne
                                target:self
                                action:@selector(onTargetChanged:)];
        m_TargetControl.controlSize = NSControlSizeSmall;
        [m_TargetControl setAccessibilityLabel:NSLocalizedString(@"Act on", "Palette target picker")];
        [m_TargetControl setContentHuggingPriority:NSLayoutPriorityRequired
                                    forOrientation:NSLayoutConstraintOrientationHorizontal];
        [m_TargetControl setContentCompressionResistancePriority:NSLayoutPriorityRequired
                                                  forOrientation:NSLayoutConstraintOrientationHorizontal];

        m_TargetLabel = [NSTextField labelWithString:@""];
        m_TargetLabel.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
        m_TargetLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;
        [m_TargetLabel setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow
                                                forOrientation:NSLayoutConstraintOrientationHorizontal];
        [accessory addView:m_TargetControl inGravity:NSStackViewGravityLeading];
        [accessory addView:m_TargetLabel inGravity:NSStackViewGravityLeading];

        NSString *const keys = ShortcutsHint(
            *m_ShortcutsManager, {"palette.target_selection", "palette.target_panel_folder", g_PanelFolderAction});
        if( keys.length != 0 )
            [accessory addView:HintLabel(keys,
                                         NSLocalizedString(@"Switch between the selection and panel folder",
                                                           "Palette target shortcut"))
                     inGravity:NSStackViewGravityLeading];
        [self updateTargetAccessory];
    }

    NSString *const sections = ShortcutsHint(*m_ShortcutsManager, {"palette.previous_section", "palette.next_section"});
    if( sections.length != 0 )
        [accessory
              addView:HintLabel([NSString stringWithFormat:NSLocalizedString(@"%@ Sections",
                                                                             "Palette section shortcuts, e.g. "
                                                                             "'⌘↑ ⌘↓ Sections'"),
                                                           sections],
                                NSLocalizedString(@"Jump to the previous or next section", "Palette section shortcuts"))
            inGravity:NSStackViewGravityTrailing];
    NSString *const ends = ShortcutsHint(*m_ShortcutsManager, {"palette.section_start", "palette.section_end"});
    if( ends.length != 0 )
        [accessory addView:HintLabel([NSString stringWithFormat:NSLocalizedString(@"%@ Start/End",
                                                                                  "Palette section end shortcuts, e.g. "
                                                                                  "'⇧⌘↑ ⇧⌘↓ Start/End'"),
                                                                ends],
                                     NSLocalizedString(@"Jump to the start or end of the section",
                                                       "Palette section end shortcuts"))
                 inGravity:NSStackViewGravityTrailing];

    return accessory.views.count != 0 ? accessory : nil;
}

- (void)updateTargetAccessory
{
    m_TargetControl.selectedSegment = m_TargetsPanelFolder ? 1 : 0;
    NSString *title;
    NSString *path = nil;
    if( m_TargetsPanelFolder ) {
        path = m_PanelFolder.path;
        title = m_PanelFolder.lastPathComponent ?: path;
    }
    else if( m_Selection->size() == 1 && m_Selection->front() ) {
        const auto &item = m_Selection->front();
        if( const auto parent = LocalParentForDotDot(item); !parent.empty() ) {
            path = [NSString stringWithUTF8StdStringView:parent];
            title = path.lastPathComponent;
        }
        else {
            title = item.DisplayNameNS();
        }
    }
    else if( m_Selection->empty() ) {
        title = NSLocalizedString(@"No selection", "Empty palette target");
    }
    else {
        title = [NSString stringWithFormat:NSLocalizedString(@"%lu selected", "Palette selection count"),
                                           static_cast<unsigned long>(m_Selection->size())];
    }
    m_TargetLabel.stringValue = title ?: @"";
    m_TargetLabel.toolTip = path;
}

- (void)switchTarget
{
    [self setTargetsPanelFolder:!m_TargetsPanelFolder];
}

- (void)setTargetsPanelFolder:(bool)_panel_folder
{
    if( m_PanelFolder == nil ) {
        NSBeep();
        return;
    }
    if( m_TargetsPanelFolder == _panel_folder )
        return;
    m_TargetsPanelFolder = _panel_folder;
    [self updateTargetAccessory];
    [m_Popover reloadSearchResults];
}

- (void)onTargetChanged:(NSSegmentedControl *)_sender
{
    if( (_sender.selectedSegment == 1) != m_TargetsPanelFolder )
        [self switchTarget];
    [m_Popover focusSearchField];
}

- (bool)commandPopover:(NCCommandPopover *)_popover performKeyEquivalent:(NSEvent *)_event
{
    // A key that the list doesn't handle comes back here from the window, which stops it.
    if( m_PassingKeyOn )
        return true;
    using nc::utility::ActionShortcut;
    const ActionShortcut::EventData event_data{_event};
    const ActionShortcut shortcut{event_data};
    ActionShortcut menu_shortcut = shortcut;
    // Match legacy persisted delete equivalents (0x08 is normalized in ActionShortcut(string_view)).
    if( shortcut.unicode == NSDeleteCharacter ) {
        menu_shortcut.unicode = NSBackspaceCharacter;
    }
    else if( shortcut.unicode == NSDeleteFunctionKey ) {
        menu_shortcut.unicode = 0x2326; // Erase to the Right
    }
    else if( _event.modifierFlags & NSEventModifierFlagShift ) {
        // The menu shortcut recorder uses the unmodified key, e.g. Shift+1 is stored as '1', not '!'.
        if( NSString *const characters = [_event charactersByApplyingModifiers:0]; characters.length == 1 ) {
            auto unshifted_data = event_data;
            unshifted_data.char_without_modifiers = [characters characterAtIndex:0];
            menu_shortcut = ActionShortcut{unshifted_data};
        }
    }
    // With Command, layouts such as Russian or Dvorak - QWERTY ⌘ type other letters, e.g. Cmd+C as Cmd+С.
    ActionShortcut command_shortcut = menu_shortcut;
    if( _event.modifierFlags & NSEventModifierFlagCommand )
        if( NSString *const characters = [_event charactersByApplyingModifiers:NSEventModifierFlagCommand];
            characters.length == 1 ) {
            auto command_data = event_data;
            command_data.char_without_modifiers = [characters characterAtIndex:0];
            command_shortcut = ActionShortcut{command_data};
        }
    const auto matches = [&](std::string_view _action) {
        const auto shortcuts = m_ShortcutsManager->ShortcutsFromAction(_action);
        return shortcuts && std::ranges::any_of(*shortcuts, [&](ActionShortcut _candidate) {
                   return _candidate == shortcut || _candidate == menu_shortcut || _candidate == command_shortcut;
               });
    };
    if( matches(g_PanelFolderAction) ) {
        if( !_event.isARepeat )
            [self switchTarget];
        return true;
    }
    if( matches("menu.command.command_palette") ) {
        if( !_event.isARepeat )
            [self close];
        return true;
    }
    if( matches("palette.previous_section") || matches("palette.next_section") ) {
        [m_Popover moveSelectionToSectionBy:matches("palette.next_section") ? 1 : -1];
        return true;
    }
    if( matches("palette.section_start") || matches("palette.section_end") ) {
        [m_Popover moveSelectionToSectionEndBy:matches("palette.section_end") ? 1 : -1];
        return true;
    }
    // Without a target picker these shortcuts are left to the search field.
    if( m_PanelFolder != nil && (matches("palette.target_selection") || matches("palette.target_panel_folder")) ) {
        [self setTargetsPanelFolder:matches("palette.target_panel_folder")];
        return true;
    }

    // Other keys never reach the menus behind the palette, which act on the panel's files. The standard editing
    // commands work on the search field, text editing and navigation keys go to the search field or the list.
    NSResponder *const responder = _popover.window.firstResponder;
    const auto is = [&](const char *_key) {
        return shortcut == ActionShortcut{_key} || menu_shortcut == ActionShortcut{_key} ||
               command_shortcut == ActionShortcut{_key};
    };
    SEL command = nullptr;
    if( matches("menu.edit.copy") )
        command = @selector(copy:);
    else if( matches("menu.edit.paste") )
        command = @selector(paste:);
    else if( matches("menu.edit.select_all") )
        command = @selector(selectAll:);
    else if( is("⌘x") )
        command = @selector(cut:);
    else if( is("⌘z") )
        command = NSSelectorFromString(@"undo:"); // NSWindow handles it, but doesn't declare it
    else if( is("⇧⌘z") )
        command = NSSelectorFromString(@"redo:");
    if( command != nullptr ) {
        // Only the palette's own responders, a nil target would reach the panel behind it.
        if( ![responder tryToPerform:command with:nil] )
            NSBeep();
    }
    else if( IsTypedPaletteKey(shortcut) && responder != nil ) {
        m_PassingKeyOn = true;
        const auto passed = at_scope_end([&] { m_PassingKeyOn = false; });
        [responder keyDown:_event];
    }
    else
        NSBeep();
    return true;
}

- (NSArray<NCCommandPopoverItem *> *)makePanelFolderActions
{
    if( m_PanelFolder == nil )
        return @[];
    NCCommandPopoverItem *const finder = [[NCCommandPopoverItem alloc] init];
    finder.title = NSLocalizedString(@"Open in Finder", "Open the displayed folder in Finder");
    finder.toolTip = m_PanelFolder.path;
    finder.target = self;
    finder.action = @selector(onOpenPanelFolderInFinder:);

    NCCommandPopoverItem *const terminal = [[NCCommandPopoverItem alloc] init];
    terminal.title = nc::core::OpenInExternalTerminalMenuTitle(*m_Config);
    terminal.toolTip = m_PanelFolder.path;
    terminal.target = self;
    terminal.action = @selector(onOpenPanelFolderInTerminal:);

    NCCommandPopoverItem *const copy = [[NCCommandPopoverItem alloc] init];
    copy.title = NSLocalizedString(@"Copy Path", "Copy the displayed folder's path");
    copy.toolTip = m_PanelFolder.path;
    copy.target = self;
    copy.action = @selector(onCopyPanelFolderPath:);
    return @[finder, terminal, copy];
}

- (NCCommandPopoverItem *)applicationItem:(NSString *)_path name:(NSString *)_name forPanelFolder:(bool)_panel_folder
{
    auto *const cache = _panel_folder ? m_PanelFolderApplicationItems : m_ApplicationItems;
    if( NCCommandPopoverItem *const cached = cache[_path] )
        return cached;

    NCCommandPopoverItem *const item = [[NCCommandPopoverItem alloc] init];
    item.title = _name;
    item.toolTip = _panel_folder ? m_PanelFolder.path : _path;
    NSImage *const icon = [[NSWorkspace.sharedWorkspace iconForFile:_path] copy];
    icon.size = NSMakeSize(16, 16);
    item.image = icon;
    item.representedObject = _path;
    item.target = self;
    item.action = _panel_folder ? @selector(onPanelFolderApplicationChosen:) : @selector(onApplicationChosen:);
    cache[_path] = item;
    return item;
}

- (NSArray<NCCommandPopoverItem *> *)suggestedApplicationItems
{
    if( !m_CanOpenWithApplication )
        return @[];
    NSMutableOrderedSet<NSString *> *const paths =
        [NSMutableOrderedSet orderedSetWithArray:actions::RecentOpenWithApplications()];
    const auto &first = m_Selection->front();
    if( first.Host()->IsNativeFS() ) {
        const auto path = first.IsDotDot() ? std::string{LocalParentForDotDot(first)} : first.Path();
        NSURL *const url = [NSURL fileURLWithFileSystemRepresentation:path.c_str()
                                                          isDirectory:first.IsDir()
                                                        relativeToURL:nil];
        if( NSString *const app = [NSWorkspace.sharedWorkspace URLForApplicationToOpenURL:url].path ) {
            [paths removeObject:app];
            [paths insertObject:app atIndex:0];
        }
    }
    NSMutableArray<NCCommandPopoverItem *> *const items = [NSMutableArray array];
    for( NSString *path in paths )
        [items addObject:[self applicationItem:path
                                          name:[NSFileManager.defaultManager displayNameAtPath:path]
                                forPanelFolder:false]];
    return items;
}

- (void)useApplications:(actions::OpenWithApplications)_applications
{
    m_Applications = std::move(_applications);
    m_Candidates.reserve(m_Candidates.size() + m_Applications->size());
    m_PanelFolderCandidates.reserve(m_PanelFolderCandidates.size() + m_Applications->size());
    for( const auto &app : *m_Applications ) {
        if( m_CanOpenWithApplication )
            m_Candidates.emplace_back(app.name, app.name, true, ApplicationKey(app.path));
        if( m_PanelFolder != nil )
            m_PanelFolderCandidates.emplace_back(app.name, app.name);
    }
}

- (void)requestApplicationsIfNeeded
{
    if( m_ApplicationsRequested )
        return;
    m_ApplicationsRequested = true;
    __weak NCCommandPaletteController *weak_self = self;
    auto cached = m_RequestApplications(^(actions::OpenWithApplications _applications) {
      NCCommandPaletteController *const palette = weak_self;
      if( palette == nil || palette->m_Closed )
          return;
      [palette useApplications:std::move(_applications)];
      if( palette->m_TargetsPanelFolder || !palette->m_Query.empty() )
          [palette->m_Popover reloadSearchResults];
    });
    if( cached )
        [self useApplications:std::move(cached)];
}

- (void)showRelativeToRect:(NSRect)_rect ofView:(NSView *)_view
{
    for( NCCommandPopoverItem *item in [self commandPopover:m_Popover itemsForSearchString:@""] )
        [m_Popover addItem:item];
    [m_Popover showRelativeToRect:_rect ofView:_view alignment:NCCommandPopoverAlignment::Center];
}

- (void)close
{
    [m_Popover close];
}

- (NSArray<NCCommandPopoverItem *> *)panelFolderItemsForQuery:(NSString *)_query
{
    [self requestApplicationsIfNeeded];
    const auto matches = Rank(_query, m_PanelFolderCandidates);
    NSMutableArray<NCCommandPopoverItem *> *const actions = [NSMutableArray array];
    NSMutableArray<NCCommandPopoverItem *> *const apps = [NSMutableArray array];
    constexpr NSUInteger max_apps = 15;
    for( const size_t idx : matches ) {
        if( idx < m_PanelFolderActions.count ) {
            [actions addObject:m_PanelFolderActions[idx]];
        }
        else if( apps.count < max_apps ) {
            const auto &app = (*m_Applications)[idx - m_PanelFolderActions.count];
            [apps addObject:[self applicationItem:app.path name:app.name forPanelFolder:true]];
        }
    }
    NSMutableArray<NCCommandPopoverItem *> *const items = [NSMutableArray array];
    AppendSection(items, NSLocalizedString(@"Panel Folder Actions", "Quick actions section"), actions);
    AppendSection(items, OpenWithSectionTitle(), apps);
    if( items.count == 0 ) {
        [items
            addObject:m_Applications
                          ? SearchMessage(NSLocalizedString(@"No matches", "Empty command palette search"))
                          : SearchMessage(NSLocalizedString(@"Searching applications…", "Pending application search"))];
    }
    return items;
}

- (NSArray<NCCommandPopoverItem *> *)commandPopover:(NCCommandPopover *) [[maybe_unused]] _popover
                               itemsForSearchString:(NSString *)_search
{
    if( m_TargetsPanelFolder ) {
        [m_FolderSearch itemsMatchingString:@""];
        m_Query.clear();
        return [self panelFolderItemsForQuery:_search];
    }

    NSArray<NCCommandPopoverItem *> *const folders = [m_FolderSearch itemsMatchingString:_search];
    if( m_FolderSearch != nil && go_to_palette::IsExplicitPath(_search.stringByTrimmingLeadingWhitespace) ) {
        m_Query.clear();
        return folders;
    }

    // E.g. a typed space, show the same list as for an empty query, including the recently used commands.
    m_Query = FoldQuery(_search);
    if( m_Query.empty() )
        return m_InitialItems;

    if( m_CanOpenWithApplication )
        [self requestApplicationsIfNeeded];
    const auto ranking = RankSearch(m_Query, m_Candidates, UsageHistory(), NSDate.date.timeIntervalSince1970);
    NSMutableArray<NCCommandPopoverItem *> *const items = [NSMutableArray array];
    NSMutableArray<NCCommandPopoverItem *> *const locations = [NSMutableArray array];
    NSMutableArray<NCCommandPopoverItem *> *const commands = [NSMutableArray array];
    NSMutableArray<NCCommandPopoverItem *> *const apps = [NSMutableArray array];
    constexpr size_t max_apps = 15;
    size_t app_count = 0;
    for( const size_t idx : ranking.matches ) {
        NCCommandPopoverItem *item;
        NSMutableArray<NCCommandPopoverItem *> *group;
        if( idx < m_Items.count ) {
            item = m_Items[idx];
            group = idx < m_Commands.size() && IsLocation(m_Commands[idx].item) ? locations : commands;
        }
        else {
            if( app_count >= max_apps )
                continue;
            const auto &app = (*m_Applications)[idx - m_Items.count];
            item = [self applicationItem:app.path name:app.name forPanelFolder:false];
            group = apps;
            ++app_count;
        }
        if( ranking.best_match == idx ) {
            AppendSection(items, NSLocalizedString(@"Best Match", "Best result in the command palette"), @[item]);
        }
        else {
            [group addObject:item];
        }
    }
    AppendSection(items, CommandsSectionTitle(), commands);
    AppendSection(items, OpenWithSectionTitle(), apps);
    AppendSection(items, LocationsSectionTitle(), locations);
    if( folders != nil )
        [items addObjectsFromArray:folders];
    if( items.count == 0 ) {
        [items addObject:SearchMessage(NSLocalizedString(@"No matches", "Empty command palette search"))];
    }
    return items;
}

- (void)commandPopoverDidClose:(NCCommandPopover *) [[maybe_unused]] _popover
{
    m_Closed = true;
    [m_FolderSearch cancelPendingSearch];
    // The popover is still in the middle of closing, keep it and this controller alive until it's done.
    NCCommandPaletteController *const keep_alive = self;
    if( g_CurrentPalette == self )
        g_CurrentPalette = nil;
    dispatch_async(dispatch_get_main_queue(), ^{
      (void)keep_alive;
    });
}

- (void)onCommandChosen:(id)_sender
{
    const auto popover_item = nc::objc_cast<NCCommandPopoverItem>(_sender);
    if( popover_item == nil || popover_item.tag < 0 || static_cast<size_t>(popover_item.tag) >= m_Commands.size() )
        return;
    const size_t idx = static_cast<size_t>(popover_item.tag);
    const std::string key = m_Candidates[idx].key;
    const std::u16string query = m_Query;

    // The popover is closed by now. Give the key status back to the window the palette was opened for and run the
    // command on the next run loop cycle, once the popover window is gone.
    NSMenuItem *const menu_item = m_Commands[idx].item;
    [self performWithPanel:^(PanelController *) {
      if( RunMenuItem(menu_item) ) {
          RecordChoice(key, query);
          if( !IsLocation(menu_item) )
              g_RecentCommands.Add(key);
      }
      else {
          NSBeep();
      }
    }];
}

- (void)onRevealChosen:(id) [[maybe_unused]] _sender
{
    const auto selection = m_Selection;
    const std::u16string query = m_Query;
    [self performWithPanel:^(PanelController *) {
      RevealInFinder(*selection);
      RecordChoice("reveal-in-finder", query);
      g_RecentCommands.Add("reveal-in-finder");
    }];
}

- (void)onApplicationChosen:(NCCommandPopoverItem *)_sender
{
    NSString *const path = nc::objc_cast<NSString>(_sender.representedObject);
    const auto selection = m_Selection;
    const std::u16string query = m_Query;
    FileOpener *const file_opener = m_FileOpener;
    [self performWithPanel:^(PanelController *panel) {
      if( actions::OpenItemsWithApplication(*selection, panel, *file_opener, path) )
          RecordChoice(ApplicationKey(path), query);
    }];
}

- (void)openPanelFolderInApplication:(NSURL *)_application
{
    NSURL *const folder = m_PanelFolder;
    [self performWithPanel:^(PanelController *) {
      if( folder == nil || _application == nil ) {
          NSBeep();
          return;
      }
      [NSWorkspace.sharedWorkspace openURLs:@[folder]
                       withApplicationAtURL:_application
                              configuration:NSWorkspaceOpenConfiguration.configuration
                          completionHandler:^(NSRunningApplication *_app, NSError *) {
                            if( _app == nil )
                                dispatch_async(dispatch_get_main_queue(), ^{
                                  NSBeep();
                                });
                          }];
    }];
}

- (void)onOpenPanelFolderInFinder:(id) [[maybe_unused]] _sender
{
    [self openPanelFolderInApplication:[NSWorkspace.sharedWorkspace
                                           URLForApplicationWithBundleIdentifier:@"com.apple.finder"]];
}

- (void)onOpenPanelFolderInTerminal:(id) [[maybe_unused]] _sender
{
    NSURL *const folder = m_PanelFolder;
    const nc::config::Config *const config = m_Config;
    [self performWithPanel:^(PanelController *panel) {
      const char *const fsr = folder.fileSystemRepresentation;
      if( fsr == nullptr || fsr[0] == '\0' || config == nullptr ) {
          NSBeep();
          return;
      }
      nc::core::OpenDirectoryInExternalTerminal(fsr, *config, panel.window);
    }];
}

- (void)onCopyPanelFolderPath:(id) [[maybe_unused]] _sender
{
    NSString *const path = m_PanelFolder.path;
    [self performWithPanel:^(PanelController *) {
      if( path == nil ) {
          NSBeep();
          return;
      }
      NSPasteboard *const pasteboard = NSPasteboard.generalPasteboard;
      [pasteboard clearContents];
      if( ![pasteboard setString:path forType:NSPasteboardTypeString] )
          NSBeep();
    }];
}

- (void)onPanelFolderApplicationChosen:(NCCommandPopoverItem *)_sender
{
    NSString *const path = nc::objc_cast<NSString>(_sender.representedObject);
    [self openPanelFolderInApplication:path == nil ? nil : [NSURL fileURLWithPath:path isDirectory:YES]];
}

- (void)performWithPanel:(void (^)(PanelController *))_action
{
    NSWindow *const window = m_Window;
    if( window != nil && window.isVisible && !window.isKeyWindow )
        [window makeKeyWindow];
    __weak PanelController *weak_panel = m_Panel;
    dispatch_async(dispatch_get_main_queue(), ^{
      PanelController *const panel = weak_panel;
      if( !CanRunInWindow(window) || panel == nil || panel.view.window != window ) {
          NSBeep();
          return;
      }
      _action(panel);
    });
}

@end

namespace nc::panel::actions {

ShowCommandPalette::ShowCommandPalette(const nc::utility::ActionsShortcutsManager &_shortcuts_manager,
                                       FileOpener &_file_opener,
                                       NetworkConnectionsManager &_network_manager,
                                       const nc::config::Config &_config,
                                       bool _targets_panel_folder)
    : m_ShortcutsManager(_shortcuts_manager), m_FileOpener(_file_opener), m_NetworkManager(_network_manager),
      m_Config(_config), m_TargetsPanelFolder(_targets_panel_folder)
{
}

bool ShowCommandPalette::Predicate(MainWindowFilePanelState *_target) const
{
    if( g_CurrentPalette != nil )
        return true; // the shortcut closes the palette, which is the key window now
    NSWindow *const window = _target.window;
    return window != nil && window.isKeyWindow && window.attachedSheet == nil &&
           (!m_TargetsPanelFolder || CurrentLocalFolder(_target.targetPanelController) != nil);
}

void ShowCommandPalette::Perform(MainWindowFilePanelState *_target, id _sender) const
{
    if( g_CurrentPalette != nil ) {
        if( m_TargetsPanelFolder )
            [g_CurrentPalette switchTarget];
        else
            [g_CurrentPalette close];
        return;
    }
    if( !Predicate(_target) )
        return;

    PanelController *const from_panel = nc::objc_cast<PanelController>(_sender);
    PanelController *const panel = from_panel ?: _target.targetPanelController;
    NSMenu *const main_menu = NSApp.mainMenu;
    if( panel == nil || panel.view.window != _target.window || main_menu == nil )
        return;

    std::vector<NSMenu *> excluded_menus;
    if( NSMenu *const services = NSApp.servicesMenu )
        excluded_menus.push_back(services);

    // The holder items are excluded rather than their submenus: validating the Open With items replaces their
    // submenus with new ones (see OpenFileWithSubmenu::ValidateMenuItem()).
    std::vector<NSMenuItem *> excluded_items;
    const auto exclude_tag = [&](NSInteger _tag) {
        if( NSMenuItem *const item = [main_menu itemWithTagHierarchical:_tag] )
            excluded_items.push_back(item);
    };
    // The Open With submenus are filled on the fly for the current selection, and the palette skips its own item.
    for( const std::string_view action : std::initializer_list<std::string_view>{"menu.file.open_with_submenu",
                                                                                 "menu.file.always_open_with_submenu",
                                                                                 "menu.command.command_palette",
                                                                                 g_PanelFolderAction} )
        if( const auto tag = m_ShortcutsManager.TagFromAction(action) )
            exclude_tag(*tag);
    exclude_tag(g_DebugSubmenuTag);

    // The palette's window is not key yet, so the validation goes through the responder chain of the main window.
    std::vector<MenuCommand> commands = CollectMenuCommands(
        main_menu, CollectOptions {
            .excluded_menus = excluded_menus, .excluded_items = excluded_items, .validate = true,
            .location_action = @selector(OnGoToFavoriteLocation:)
        });
    NCPaletteFolderSearch *folder_search = nil;
    if( _target.favoriteLocationsStorage ) {
        auto snapshot = go_to_palette::Collect(*_target.favoriteLocationsStorage, panel.history);
        folder_search = [[NCPaletteFolderSearch alloc] initWithState:_target
                                                               panel:panel
                                                            snapshot:std::move(snapshot)
                                                      networkManager:m_NetworkManager];
        std::erase_if(commands, [](const MenuCommand &_command) { return IsLocation(_command.item); });
    }
    if( commands.empty() && folder_search == nil ) {
        NSBeep();
        return;
    }

    NCCommandPaletteController *const palette = [[NCCommandPaletteController alloc]
              initWithPanel:panel
                   commands:std::move(commands)
               folderSearch:folder_search
                panelFolder:CurrentLocalFolder(panel)
         targetsPanelFolder:m_TargetsPanelFolder
                 fileOpener:m_FileOpener
           shortcutsManager:m_ShortcutsManager
                     config:m_Config
        requestApplications:^OpenWithApplications(OpenWithApplicationsCompletion _completion) {
          return RequestOpenWithApplications(_completion);
        }];
    g_CurrentPalette = palette;
    const NSRect bounds = _target.bounds;
    [palette showRelativeToRect:NSMakeRect(0., bounds.size.height - 8., bounds.size.width, 0.) ofView:_target];
}

} // namespace nc::panel::actions
