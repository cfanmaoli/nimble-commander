// Copyright (C) 2026 The Das Commander contributors. Subject to GNU General Public License version 3.
#include "ShowCommandPalette.h"
#include "../MainWindowFilePanelState.h"
#include "../MainWindowFilePanelState+CommandLineSupport.h"
#include "../FinderReveal.h"
#include "../PanelController.h"
#include "../PanelController+DataAccess.h"
#include "../PanelControllerActionsDispatcher.h"
#include "../PanelView.h"
#include <Utility/ActionsShortcutsManager.h>
#include <Utility/NSMenu+Hierarchical.h>
#include <Utility/ObjCpp.h>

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

static NSString *const g_Locations = NSLocalizedString(@"Locations", "Quick actions section");
static NSString *const g_OpenWith = NSLocalizedString(@"Open With", "Quick actions section");
static NSString *const g_CommandSection = NSLocalizedString(@"Commands", "Quick actions section");

@implementation NCCommandPaletteController {
    __weak NSWindow *m_Window;
    __weak PanelController *m_Panel;
    std::shared_ptr<const std::vector<VFSListingItem>> m_Selection;
    FileOpener *m_FileOpener;
    bool m_AppsFirst;
    bool m_ApplicationsRequested;
    bool m_CanOpenWithApplication;
    bool m_Closed;
    actions::OpenWithApplicationsRequest m_RequestApplications;
    actions::OpenWithApplications m_Applications;
    std::vector<MenuCommand> m_Commands;
    std::vector<Candidate> m_Candidates;
    std::u16string m_Query;
    NSArray<NCCommandPopoverItem *> *m_Items;        // one per command, same indices
    NSArray<NCCommandPopoverItem *> *m_InitialItems; // the list shown for an empty query, with section headers
    NCCommandPopover *m_Popover;
}

- (instancetype)initWithPanel:(PanelController *)_panel
                     commands:(std::vector<MenuCommand>)_commands
                    appsFirst:(bool)_apps_first
                   fileOpener:(FileOpener &)_file_opener
             shortcutsManager:(const nc::utility::ActionsShortcutsManager &)_shortcuts_manager
          requestApplications:(actions::OpenWithApplicationsRequest)_request_applications
{
    self = [super init];
    if( self ) {
        m_Window = _panel.view.window;
        m_Panel = _panel;
        m_Selection =
            std::make_shared<const std::vector<VFSListingItem>>(_panel.selectedEntriesOrFocusedEntryWithDotDot);
        m_FileOpener = &_file_opener;
        m_AppsFirst = _apps_first;
        m_CanOpenWithApplication = actions::CanOpenWithApplication(*m_Selection);
        m_RequestApplications = [_request_applications copy];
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
        m_Items = items;

        m_Popover = [[NCCommandPopover alloc]
            initWithTitle:NSLocalizedString(@"Search commands, apps, and locations", "Quick actions search field")];
        m_Popover.delegate = self;
        m_Popover.allowsNumericHotkeys = false;
        m_Popover.allowsSpacesInSearch = true;
        m_Popover.maximumVisibleRows = 18;
        // Return must run the command the user has seen selected, not one that slid under a stationary pointer.
        m_Popover.hoverSelectsRowsOnlyOnMovement = true;

        NSMutableArray<NCCommandPopoverItem *> *const initial_items = [NSMutableArray array];
        NSArray<NCCommandPopoverItem *> *const apps = [self suggestedApplicationItems];
        if( m_AppsFirst )
            AppendSection(initial_items, g_OpenWith, apps);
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
        AppendSection(initial_items, g_Locations, locations);
        if( !m_AppsFirst )
            AppendSection(initial_items, g_OpenWith, apps);
        AppendSection(initial_items, g_CommandSection, commands);
        m_InitialItems = initial_items;
        for( NCCommandPopoverItem *item in m_InitialItems )
            [m_Popover addItem:item];
    }
    return self;
}

- (NCCommandPopoverItem *)applicationItem:(NSString *)_path name:(NSString *)_name
{
    NCCommandPopoverItem *const item = [[NCCommandPopoverItem alloc] init];
    item.title = _name;
    item.toolTip = _path;
    NSImage *const icon = [[NSWorkspace.sharedWorkspace iconForFile:_path] copy];
    icon.size = NSMakeSize(16, 16);
    item.image = icon;
    item.representedObject = _path;
    item.target = self;
    item.action = @selector(onApplicationChosen:);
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
        [items addObject:[self applicationItem:path name:[NSFileManager.defaultManager displayNameAtPath:path]]];
    return items;
}

- (void)useApplications:(actions::OpenWithApplications)_applications
{
    m_Applications = std::move(_applications);
    m_Candidates.reserve(m_Candidates.size() + m_Applications->size());
    for( const auto &app : *m_Applications )
        m_Candidates.emplace_back(app.name, app.name, true, ApplicationKey(app.path));
}

- (void)requestApplicationsIfNeeded
{
    if( !m_CanOpenWithApplication || m_ApplicationsRequested )
        return;
    m_ApplicationsRequested = true;
    __weak NCCommandPaletteController *weak_self = self;
    auto cached = m_RequestApplications(^(actions::OpenWithApplications _applications) {
      NCCommandPaletteController *const palette = weak_self;
      if( palette == nil || palette->m_Closed )
          return;
      [palette useApplications:std::move(_applications)];
      if( !palette->m_Query.empty() )
          [palette->m_Popover reloadSearchResults];
    });
    if( cached )
        [self useApplications:std::move(cached)];
}

- (void)showRelativeToRect:(NSRect)_rect ofView:(NSView *)_view
{
    [m_Popover showRelativeToRect:_rect ofView:_view alignment:NCCommandPopoverAlignment::Center];
}

- (void)close
{
    [m_Popover close];
}

- (NSArray<NCCommandPopoverItem *> *)commandPopover:(NCCommandPopover *) [[maybe_unused]] _popover
                               itemsForSearchString:(NSString *)_search
{
    // E.g. a typed space, show the same list as for an empty query, including the recently used commands.
    m_Query = FoldQuery(_search);
    if( m_Query.empty() )
        return m_InitialItems;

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
            item = [self applicationItem:app.path name:app.name];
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
    if( m_AppsFirst )
        AppendSection(items, g_OpenWith, apps);
    AppendSection(items, g_Locations, locations);
    if( !m_AppsFirst )
        AppendSection(items, g_OpenWith, apps);
    AppendSection(items, g_CommandSection, commands);
    return items;
}

- (void)commandPopoverDidClose:(NCCommandPopover *) [[maybe_unused]] _popover
{
    m_Closed = true;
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
                                       FileOpener &_file_opener)
    : m_ShortcutsManager(_shortcuts_manager), m_FileOpener(_file_opener)
{
}

bool ShowCommandPalette::Predicate(MainWindowFilePanelState *_target) const
{
    if( g_CurrentPalette != nil )
        return true; // the shortcut closes the palette, which is the key window now
    NSWindow *const window = _target.window;
    return window != nil && window.isKeyWindow && window.attachedSheet == nil;
}

void ShowCommandPalette::Perform(MainWindowFilePanelState *_target, id _sender) const
{
    if( g_CurrentPalette != nil ) {
        [g_CurrentPalette close];
        return;
    }
    if( !Predicate(_target) )
        return;

    PanelController *const from_panel = nc::objc_cast<PanelController>(_sender);
    PanelController *const panel = from_panel ?: _target.commandLineTargetPanel;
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
    for( const char *action :
         {"menu.file.open_with_submenu", "menu.file.always_open_with_submenu", "menu.command.command_palette"} )
        if( const auto tag = m_ShortcutsManager.TagFromAction(action) )
            exclude_tag(*tag);
    exclude_tag(g_DebugSubmenuTag);

    // The palette's window is not key yet, so the validation goes through the responder chain of the main window.
    std::vector<MenuCommand> commands = CollectMenuCommands(
        main_menu, CollectOptions {
            .excluded_menus = excluded_menus, .excluded_items = excluded_items, .validate = true,
            .location_action = @selector(OnGoToFavoriteLocation:)
        });
    if( commands.empty() ) {
        NSBeep();
        return;
    }

    NCCommandPaletteController *const palette = [[NCCommandPaletteController alloc]
              initWithPanel:panel
                   commands:std::move(commands)
                  appsFirst:from_panel != nil
                 fileOpener:m_FileOpener
           shortcutsManager:m_ShortcutsManager
        requestApplications:^OpenWithApplications(OpenWithApplicationsCompletion _completion) {
          return RequestOpenWithApplications(_completion);
        }];
    g_CurrentPalette = palette;
    const NSRect bounds = _target.bounds;
    [palette showRelativeToRect:NSMakeRect(0., bounds.size.height - 8., bounds.size.width, 0.) ofView:_target];
}

} // namespace nc::panel::actions
