// Copyright (C) 2014-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "MainWindowFilePanelState+TabsSupport.h"
#include <Base/CommonPaths.h>
#include "MainWindowFilePanelsStateToolbarDelegate.h"
#include <VFS/Native.h>
#include "PanelView.h"
#include "PanelController.h"
#include "Views/FilePanelMainSplitView.h"
#include "PanelOverlay.h"
#include "FilesDraggingSource.h"
#include "PanelHistory.h"
#include <Panel/PanelData.h>
#include "TabContextMenu.h"
#include <CUI/CommandPopover.h>
#include "Helpers/ClosedPanelsHistory.h"
#include "Helpers/LocationFormatter.h"
#include <NimbleCommander/Core/AnyHolder.h>
#include "Actions/NavigateHistory.h"
#include "Helpers/RecentlyClosedMenuDelegate.h"
#include <Utility/ObjCpp.h>
#include <Utility/StringExtras.h>

#include <algorithm>

using namespace nc::panel;

@implementation MainWindowFilePanelState (TabsSupport)

- (void)tabView:(NSTabView *) [[maybe_unused]] tabView didSelectTabViewItem:(NSTabViewItem *)tabViewItem
{
    if( const auto panel_view = nc::objc_cast<PanelView>(tabViewItem.view) ) {
        [self.window makeFirstResponder:panel_view];
        if( PanelController *const pc = nc::objc_cast<PanelController>(panel_view.delegate) ) {
            [pc triggerDeferredInitialLoadIfNeeded];
            const auto side = [self isLeftController:pc] ? NCPanelOverlaySideLeft : NCPanelOverlaySideRight;
            [m_OverlayHost handleTabSwitchToPanel:pc onSide:side];
            [self synchronizeTerminalInOppositePanelWithPanel:pc];
        }
        else {
            [m_OverlayHost dismissActiveOverlay];
        }
    }
}

- (void)tabView:(NSTabView *) [[maybe_unused]] aTabView receivedClickOnSelectedTabViewItem:(NSTabViewItem *)tabViewItem
{
    if( const auto panel_view = nc::objc_cast<PanelView>(tabViewItem.view) ) {
        if( panel_view.active )
            return;
        [self.window makeFirstResponder:panel_view];
        if( PanelController *const pc = nc::objc_cast<PanelController>(panel_view.delegate) ) {
            [pc triggerDeferredInitialLoadIfNeeded];
            const auto side = [self isLeftController:pc] ? NCPanelOverlaySideLeft : NCPanelOverlaySideRight;
            [m_OverlayHost handleTabSwitchToPanel:pc onSide:side];
            [self synchronizeTerminalInOppositePanelWithPanel:pc];
        }
        else {
            [m_OverlayHost dismissActiveOverlay];
        }
    }
}

- (void)tabView:(NSTabView *) [[maybe_unused]] aTabView
    didDropTabViewItem:(NSTabViewItem *)tabViewItem
          inTabBarView:(NCPanelTabBarView *)tabBarView
{
    const auto dropped_panel_view = nc::objc_cast<PanelView>(tabViewItem.view);
    if( !dropped_panel_view )
        return;

    const auto dropped_panel_controller = nc::objc_cast<PanelController>(dropped_panel_view.delegate);
    if( !dropped_panel_controller )
        return;

    const auto index = [tabBarView.tabView indexOfTabViewItem:tabViewItem];
    if( index == NSNotFound )
        return;

    if( [self isRightController:dropped_panel_controller] ) {
        const auto it = std::ranges::find(m_RightPanelControllers, dropped_panel_controller);
        if( it == end(m_RightPanelControllers) )
            return;
        m_RightPanelControllers.erase(it);
    }

    if( [self isLeftController:dropped_panel_controller] ) {
        const auto it = std::ranges::find(m_LeftPanelControllers, dropped_panel_controller);
        if( it == end(m_LeftPanelControllers) )
            return;
        m_LeftPanelControllers.erase(it);
    }

    if( [tabBarView isDescendantOf:m_SplitView.leftTabbedHolder] )
        m_LeftPanelControllers.insert(next(begin(m_LeftPanelControllers), index), dropped_panel_controller);
    else if( [tabBarView isDescendantOf:m_SplitView.rightTabbedHolder] )
        m_RightPanelControllers.insert(next(begin(m_RightPanelControllers), index), dropped_panel_controller);

    // empty or unselected tab view?
}

static std::string TabNameForController(PanelController *_controller)
{
    if( !_controller.data.IsLoaded() && _controller.pendingInitialLocation ) {
        const std::filesystem::path p = _controller.pendingInitialLocation->path;
        if( p == "/" )
            return "/";
        std::string name = p.filename().native();
        if( name.empty() )
            name = p.parent_path().filename().native();
        return name.empty() ? "/" : name;
    }
    const std::filesystem::path p = _controller.currentDirectoryPath;
    std::string name = p == "/" ? p.native() : p.parent_path().filename().native();
    if( name == "/" && _controller.isUniform && _controller.vfs->Parent() ) {
        // source file name for vfs like archives and xattr
        name = std::filesystem::path(_controller.vfs->JunctionPath()).filename().native();
    }
    return name;
}

- (NSTabViewItem *)tabViewItemForPanelController:(PanelController *)_controller
{
    NSArray<NSTabViewItem *> *tabs;
    if( [self isLeftController:_controller] )
        tabs = m_SplitView.leftTabbedHolder.tabView.tabViewItems;
    else if( [self isRightController:_controller] )
        tabs = m_SplitView.rightTabbedHolder.tabView.tabViewItems;

    if( !tabs )
        return nil;

    for( NSTabViewItem *it in tabs )
        if( it.view == _controller.view )
            return it;

    return nil;
}

static std::string StripTrailingSlashUnlessRoot(std::string _path)
{
    while( _path.size() > 1 && _path.back() == '/' )
        _path.pop_back();
    return _path;
}

static std::string TabFullPathForController(PanelController *_controller)
{
    if( !_controller.data.IsLoaded() && _controller.pendingInitialLocation )
        return StripTrailingSlashUnlessRoot(_controller.pendingInitialLocation->path);
    std::string verbose = _controller.data.VerboseDirectoryFullPath();
    if( !verbose.empty() )
        return StripTrailingSlashUnlessRoot(std::move(verbose));
    return StripTrailingSlashUnlessRoot(_controller.currentDirectoryPath);
}

static NSString *CompactParentPathForOverflowMenu(NSString *_full_path)
{
    if( _full_path.length == 0 )
        return @"";
    const std::string full = _full_path.UTF8String != nullptr ? _full_path.UTF8String : "";
    if( full.empty() || full == "/" )
        return @"";
    const std::filesystem::path parent = std::filesystem::path(full).parent_path();
    std::string parent_str = parent.native();
    if( parent_str.empty() || parent_str == "." )
        return @"";

    std::string home = StripTrailingSlashUnlessRoot(nc::base::CommonPaths::Home());
    if( !home.empty() && home != "/" ) {
        if( parent_str == home ) {
            parent_str = "~";
        }
        else if( parent_str.size() > home.size() && parent_str.starts_with(home) && parent_str[home.size()] == '/' ) {
            parent_str = "~" + parent_str.substr(home.size());
        }
    }

    NSString *const parent_ns = [NSString stringWithUTF8StdString:parent_str];
    static const auto text_font = [NSFont menuFontOfSize:13];
    static const auto text_attributes = @{NSFontAttributeName: text_font};
    return StringByTruncatingToWidth(parent_ns, 260, kTruncateAtMiddle, text_attributes);
}

- (void)updateTabNameForController:(PanelController *)_controller
{
    if( const auto tab_item = [self tabViewItemForPanelController:_controller] ) {
        const auto name = TabNameForController(_controller);
        tab_item.label = [NSString stringWithUTF8StdString:name];
        const auto full_path = TabFullPathForController(_controller);
        tab_item.toolTip = [NSString stringWithUTF8StdString:full_path];
    }
}

- (void)addNewTabToTabView:(NSTabView *)aTabView
{
    [self spawnNewTabInTabView:aTabView autoDirectoryLoading:true activateNewPanel:true];
}

static NSString *ShrinkTitleForRecentlyClosedMenu(NSString *_title)
{
    static const auto text_font = [NSFont menuFontOfSize:13];
    static const auto text_attributes = @{NSFontAttributeName: text_font};
    static const auto max_width = 450;
    return StringByTruncatingToWidth(_title, max_width, kTruncateAtMiddle, text_attributes);
}

- (void)showAddTabMenuForTabView:(NSTabView *)aTabView
{
    if( !m_ClosedPanelsHistory )
        return;

    NCCommandPopover *popover = [[NCCommandPopover alloc] initWithTitle:NSLocalizedString(@"Recently Closed", "")];

    FilePanelsTabbedHolder *holder = nil;
    if( aTabView == m_SplitView.leftTabbedHolder.tabView )
        holder = m_SplitView.leftTabbedHolder;
    if( aTabView == m_SplitView.rightTabbedHolder.tabView )
        holder = m_SplitView.rightTabbedHolder;
    if( !holder )
        return;

    const auto side = holder == m_SplitView.leftTabbedHolder ? RestoreClosedTabRequest::Side::Left
                                                             : RestoreClosedTabRequest::Side::Right;

    const auto max_closed_entries_to_show = 12;
    auto recents = m_ClosedPanelsHistory->FrontElements(max_closed_entries_to_show);
    for( auto &v : recents ) {

        const auto options = static_cast<loc_fmt::Formatter::RenderOptions>(loc_fmt::Formatter::RenderMenuTitle |
                                                                            loc_fmt::Formatter::RenderMenuTooltip |
                                                                            loc_fmt::Formatter::RenderMenuIcon);
        const auto rep = loc_fmt::ListingPromiseFormatter::Render(options, v);
        NCCommandPopoverItem *item = [[NCCommandPopoverItem alloc] init];
        item.title = ShrinkTitleForRecentlyClosedMenu(rep.menu_title);
        item.toolTip = rep.menu_tooltip;
        item.image = rep.menu_icon;
        item.target = self;
        item.action = @selector(respawnRecentlyClosedCallout:);
        item.representedObject = [[AnyHolder alloc] initWithAny:std::any{RestoreClosedTabRequest(side, v)}];
        [popover addItem:item];
    }

    NSButton *const add_button = holder.tabBar.addTabButton;
    m_CommandPopover = popover;
    [popover showRelativeToRect:add_button.bounds ofView:add_button alignment:NCCommandPopoverAlignment::Right];
}

- (void)respawnRecentlyClosedCallout:(id)sender
{
    AnyHolder *payload = nil;

    if( auto popover_item = nc::objc_cast<NCCommandPopoverItem>(sender) ) {
        payload = nc::objc_cast<AnyHolder>(popover_item.representedObject);
    }
    else if( auto menu_item = nc::objc_cast<NSMenuItem>(sender) ) {
        payload = nc::objc_cast<AnyHolder>(menu_item.representedObject);
    }

    if( !payload )
        return;

    if( auto request = std::any_cast<RestoreClosedTabRequest>(&payload.any) ) {
        const auto tab_view = request->side == RestoreClosedTabRequest::Side::Left
                                  ? m_SplitView.leftTabbedHolder.tabView
                                  : m_SplitView.rightTabbedHolder.tabView;
        [self spawnNewTabInTabView:tab_view loadingListingPromise:request->promise activateNewPanel:true];
        if( m_ClosedPanelsHistory )
            m_ClosedPanelsHistory->RemoveListing(request->promise);
    }
}

- (void)spawnNewTabInTabView:(NSTabView *)_aTabView
       loadingListingPromise:(const ListingPromise &)_promise
            activateNewPanel:(bool)_activate
{
    auto pc = [self spawnNewTabInTabView:_aTabView autoDirectoryLoading:true activateNewPanel:_activate];
    ListingPromiseLoader::Load(_promise, pc);
}

- (PanelController *)spawnNewTabInTabView:(NSTabView *)aTabView
                     autoDirectoryLoading:(bool)_load
                         activateNewPanel:(bool)_activate
{
    PanelController *pc = m_PanelFactory();
    [self attachPanel:pc];
    PanelController *source = nil;
    if( aTabView == m_SplitView.leftTabbedHolder.tabView ) {
        source = self.leftPanelController;
        m_LeftPanelControllers.emplace_back(pc);
        [m_SplitView.leftTabbedHolder addPanel:pc.view];
    }
    else if( aTabView == m_SplitView.rightTabbedHolder.tabView ) {
        source = self.rightPanelController;
        m_RightPanelControllers.emplace_back(pc);
        [m_SplitView.rightTabbedHolder addPanel:pc.view];
    }
    else
        assert(0); // something is really broken

    [pc copyOptionsFromController:source];
    if( _load )
        [pc loadListing:source.data.ListingPtr()];

    if( _activate )
        [self ActivatePanelByController:pc];

    return pc;
}

- (void)tabView:(NSTabView *) [[maybe_unused]] aTabView
    didMoveTabViewItem:(NSTabViewItem *)tabViewItem
               toIndex:(NSUInteger)index
{
    PanelController *pc = nc::objc_cast<PanelController>(nc::objc_cast<PanelView>(tabViewItem.view).delegate);
    if( [self isLeftController:pc] ) {
        auto it = std::ranges::find(m_LeftPanelControllers, pc);
        if( it == end(m_LeftPanelControllers) )
            return;

        m_LeftPanelControllers.erase(it);
        m_LeftPanelControllers.insert(begin(m_LeftPanelControllers) + index, pc);
    }
    else if( [self isRightController:pc] ) {
        auto it = std::ranges::find(m_RightPanelControllers, pc);
        if( it == end(m_RightPanelControllers) )
            return;

        m_RightPanelControllers.erase(it);
        m_RightPanelControllers.insert(begin(m_RightPanelControllers) + index, pc);
    }
}

- (NSArray *)allowedDraggedTypesForTabView:(NSTabView *) [[maybe_unused]] aTabView
{
    return @[FilesDraggingSource.privateDragUTI];
}

- (void)tabViewDidChangeNumberOfTabViewItems:(NSTabView *) [[maybe_unused]] tabView
{
    [self updateTabBarsVisibility];
}

- (void)tabView:(NSTabView *) [[maybe_unused]] aTabView didCloseTabViewItem:(NSTabViewItem *)tabViewItem
{
    // NB! at this moment a tab was already removed from NSTabView objects
    if( auto pv = nc::objc_cast<PanelView>(tabViewItem.view) )
        if( auto pc = nc::objc_cast<PanelController>(pv.delegate) ) {
            [self panelWillBeClosed:pc];
            std::erase(m_LeftPanelControllers, pc);
            std::erase(m_RightPanelControllers, pc);
        }
}

- (void)closeTabForController:(PanelController *)_controller
{
    NSTabViewItem *it = nil;
    NCPanelTabBarView *bar = nil;

    if( [self isLeftController:_controller] ) {
        it = [m_SplitView.leftTabbedHolder tabViewItemForController:_controller];
        bar = m_SplitView.leftTabbedHolder.tabBar;
    }
    else if( [self isRightController:_controller] ) {
        it = [m_SplitView.rightTabbedHolder tabViewItemForController:_controller];
        bar = m_SplitView.rightTabbedHolder.tabBar;
    }

    if( it && bar )
        [bar closeTabViewItem:it];
}

- (void)closeOtherTabsForController:(PanelController *)_controller
{
    NCPanelTabBarView *bar = nil;
    if( [self isLeftController:_controller] )
        bar = m_SplitView.leftTabbedHolder.tabBar;
    else if( [self isRightController:_controller] )
        bar = m_SplitView.rightTabbedHolder.tabBar;

    if( !bar )
        return;

    NSMutableArray<NSTabViewItem *> *const items = [NSMutableArray array];
    for( NSTabViewItem *it in bar.tabView.tabViewItems )
        if( it.view != _controller.view )
            [items addObject:it];

    if( items.count == 0 )
        return;

    [bar closeTabViewItems:items];
}

- (unsigned)currentSideTabsCount
{
    if( !self.isPanelActive )
        return 0;

    PanelController *cur = self.activePanelController;
    int tabs = 1;
    if( [self isLeftController:cur] )
        tabs = m_SplitView.leftTabbedHolder.tabsCount;
    else if( [self isRightController:cur] )
        tabs = m_SplitView.rightTabbedHolder.tabsCount;
    return tabs;
}

- (NCPanelTabBarView *)activeTabBarView
{
    PanelController *cur = self.activePanelController;
    if( !cur )
        return nil;

    if( [self isLeftController:cur] )
        return m_SplitView.leftTabbedHolder.tabBar;
    else if( [self isRightController:cur] )
        return m_SplitView.rightTabbedHolder.tabBar;

    return nil;
}

- (FilePanelsTabbedHolder *)activeFilePanelsTabbedHolder
{
    PanelController *cur = self.activePanelController;
    if( !cur )
        return nil;

    if( [self isLeftController:cur] )
        return m_SplitView.leftTabbedHolder;
    else if( [self isRightController:cur] )
        return m_SplitView.rightTabbedHolder;

    return nil;
}

- (void)selectPreviousFilePanelTab
{
    if( auto th = self.activeFilePanelsTabbedHolder )
        [th selectPreviousFilePanelTab];
}

- (void)selectNextFilePanelTab
{
    if( auto th = self.activeFilePanelsTabbedHolder )
        [th selectNextFilePanelTab];
}

- (void)updateTabBarsVisibility
{
    unsigned lc = m_SplitView.leftTabbedHolder.tabsCount;
    unsigned rc = m_SplitView.rightTabbedHolder.tabsCount;
    bool should_be_shown = m_ShowTabs ? true : (lc > 1 || rc > 1);
    m_SplitView.leftTabbedHolder.tabBarShown = should_be_shown;
    m_SplitView.rightTabbedHolder.tabBarShown = should_be_shown;
}

- (FilePanelsTabbedHolder *)leftTabbedHolder
{
    return m_SplitView.leftTabbedHolder;
}

- (FilePanelsTabbedHolder *)rightTabbedHolder
{
    return m_SplitView.rightTabbedHolder;
}

- (NSMenu *)tabView:(NSTabView *) [[maybe_unused]] aTabView menuForTabViewItem:(NSTabViewItem *)tabViewItem
{
    if( auto pv = nc::objc_cast<PanelView>(tabViewItem.view) )
        if( auto pc = nc::objc_cast<PanelController>(pv.delegate) )
            return [[NCPanelTabContextMenu alloc] initWithPanel:pc ofState:self];

    return nil;
}

- (nullable NSMenu *)tabView:(NSTabView *)aTabView overflowMenuForTabBarView:(NCPanelTabBarView *)tabBarView
{
    if( aTabView == nil || tabBarView == nil )
        return nil;

    NSArray<NSTabViewItem *> *const items = aTabView.tabViewItems;
    NSMutableDictionary<NSString *, NSNumber *> *const label_counts = [NSMutableDictionary dictionary];
    for( NSTabViewItem *it in items ) {
        NSString *const key = it.label ?: @"";
        label_counts[key] = @(label_counts[key].unsignedIntegerValue + 1);
    }

    NSMenu *const menu = [[NSMenu alloc] initWithTitle:@""];
    menu.autoenablesItems = false;
    NSTabViewItem *const selected = aTabView.selectedTabViewItem;
    for( NSTabViewItem *it in items ) {
        NSString *const label = it.label ?: @"";
        NSString *title = label;
        if( label_counts[label].unsignedIntegerValue > 1 ) {
            NSString *const parent = CompactParentPathForOverflowMenu(it.toolTip);
            if( parent.length > 0 )
                title = [NSString stringWithFormat:@"%@ — %@", label, parent];
        }
        NSMenuItem *const menu_item = [[NSMenuItem alloc] initWithTitle:title
                                                                 action:@selector(selectTabFromOverflowMenuItem:)
                                                          keyEquivalent:@""];
        menu_item.target = self;
        menu_item.representedObject = @[tabBarView, it];
        menu_item.toolTip = it.toolTip.length > 0 ? it.toolTip : label;
        menu_item.state = (it == selected) ? NSControlStateValueOn : NSControlStateValueOff;
        [menu addItem:menu_item];
    }
    return menu;
}

- (void)selectTabFromOverflowMenuItem:(NSMenuItem *)sender
{
    NSArray *const pair = nc::objc_cast<NSArray>(sender.representedObject);
    if( pair.count != 2 )
        return;
    NCPanelTabBarView *const bar = nc::objc_cast<NCPanelTabBarView>(pair[0]);
    NSTabViewItem *const item = nc::objc_cast<NSTabViewItem>(pair[1]);
    if( bar != nil && item != nil )
        [bar selectTabViewItem:item];
}

@end
