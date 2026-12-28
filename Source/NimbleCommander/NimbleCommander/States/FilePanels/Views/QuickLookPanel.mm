// Copyright (C) 2013-2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public
// License version 3.
#include "QuickLookPanel.h"
#include "QuickLookOverlay.h"
#include "QuickLookVFSBridge.h"
#include "../MainWindowFilePanelState.h"
#include "../PanelController.h"
#include <Base/dispatch_cpp.h>
#include <NimbleCommander/Bootstrap/AppDelegate.h>
#include <NimbleCommander/Core/Theming/Theme.h>
#include <Utility/ActionsShortcutsManager.h>
#include <Utility/StringExtras.h>
#include <algorithm>
#include <cmath>
#include <filesystem>

namespace {

constexpr NSSize kDefaultFloatingSize = {.width = 760., .height = 560.};
constexpr NSSize kMinimumFloatingSize = {.width = 520., .height = 400.};
NSString *const g_FloatingFrameAutosaveName = @"NCFloatingPreviewWindow";

NSString *TitleForPreviewPath(const nc::vfs::VFSPath &_path)
{
    if( !_path || _path.Path().empty() )
        return NSLocalizedString(@"Preview", "Floating preview window title");
    const auto filename = std::filesystem::path{_path.Path()}.filename().native();
    const std::string &display = filename.empty() ? _path.Path() : filename;
    NSString *const title = [NSString stringWithUTF8StdString:display];
    return title.length > 0 ? title : NSLocalizedString(@"Preview", "Floating preview window title");
}

} // namespace

@interface NCFloatingPreviewPanel : NSPanel <NSMenuItemValidation>
@property(nonatomic, weak, nullable) NCPanelQLOverlay *overlay;
@property(nonatomic, copy, nullable) void (^onSpaceCloseRequested)();
@property(nonatomic, nullable) const nc::utility::ActionsShortcutsManager *actionsShortcutsManager;
@end

@implementation NCFloatingPreviewPanel
@synthesize overlay = _overlay;
@synthesize onSpaceCloseRequested = _onSpaceCloseRequested;
@synthesize actionsShortcutsManager = _actionsShortcutsManager;

- (bool)eventMatchesShowPreviewShortcut:(NSEvent *)_event
{
    const nc::utility::ActionsShortcutsManager *const mgr =
        self.actionsShortcutsManager != nullptr
            ? self.actionsShortcutsManager
            : (NCAppDelegate.me != nil ? &NCAppDelegate.me.actionsShortcutsManager : nullptr);
    if( mgr == nullptr )
        return false;
    const auto shortcuts = mgr->ShortcutsFromAction("panel.show_preview");
    if( !shortcuts || shortcuts->empty() )
        return false;
    const nc::utility::ActionShortcut event_sc{nc::utility::ActionShortcut::EventData(_event)};
    if( !event_sc )
        return false;
    return std::ranges::find(*shortcuts, event_sc) != shortcuts->end();
}

- (void)cancelOperation:(id)_sender
{
    if( NCPanelQLOverlay *const overlay = self.overlay ) {
        [overlay cancelOperation:_sender];
        return;
    }
    [self close];
}

- (void)sendEvent:(NSEvent *)_event
{
    if( _event.type == NSEventTypeKeyDown ) {
        NSResponder *const fr = self.firstResponder;
        if( ![fr isKindOfClass:NSText.class] && ![fr isKindOfClass:NSTextField.class] &&
            [self eventMatchesShowPreviewShortcut:_event] ) {
            if( self.onSpaceCloseRequested != nil ) {
                self.onSpaceCloseRequested();
                return;
            }
        }
    }
    [super sendEvent:_event];
}

- (IBAction)OnFileViewCommand:(id)_sender
{
    if( NCPanelQLOverlay *const overlay = self.overlay ) {
        [overlay OnFileViewCommand:_sender];
        return;
    }
    if( self.onSpaceCloseRequested != nil ) {
        self.onSpaceCloseRequested();
        return;
    }
    [self close];
}

- (IBAction)onMainMenuPerformFindAction:(id)_sender
{
    if( NCPanelQLOverlay *const overlay = self.overlay )
        [overlay onMainMenuPerformFindAction:_sender];
}

- (IBAction)onMainMenuPerformFindNextAction:(id)_sender
{
    if( NCPanelQLOverlay *const overlay = self.overlay )
        [overlay onMainMenuPerformFindNextAction:_sender];
}

- (IBAction)onMainMenuPerformFindPreviousAction:(id)_sender
{
    if( NCPanelQLOverlay *const overlay = self.overlay )
        [overlay onMainMenuPerformFindPreviousAction:_sender];
}

- (BOOL)validateMenuItem:(NSMenuItem *)_item
{
    if( _item.action == @selector(onMainMenuPerformFindAction:) ||
        _item.action == @selector(onMainMenuPerformFindNextAction:) ||
        _item.action == @selector(onMainMenuPerformFindPreviousAction:) ) {
        NCPanelQLOverlay *const overlay = self.overlay;
        return overlay != nil && [overlay validateMenuItem:_item];
    }
    if( _item.action == @selector(OnFileViewCommand:) ) {
        return self.overlay != nil || self.onSpaceCloseRequested != nil;
    }
    return [super validateMenuItem:_item];
}

@end

@implementation NCPanelQLPanelAdaptor {
    NCFloatingPreviewPanel *m_Panel;
    NCPanelQLOverlay *m_Overlay;
    nc::panel::QuickLookVFSBridge *m_VFSBridge;
    nc::config::Config *m_Config;
    __weak id m_Owner;
    __weak NSWindow *m_ParentWindow;
    __weak PanelController *m_LastPanel;
    void (^m_OnRestoreFocus)();
    bool m_IsClosing;
}

- (instancetype)initWithBridge:(nc::panel::QuickLookVFSBridge &)_vfs_bridge config:(nc::config::Config &)_config
{
    self = [super init];
    if( self ) {
        m_VFSBridge = &_vfs_bridge;
        m_Config = &_config;
        m_IsClosing = false;
    }
    return self;
}

- (instancetype)init
{
    assert(0);
    return nil;
}

- (void)dealloc
{
    m_Panel.delegate = nil;
    m_Panel.onSpaceCloseRequested = nil;
    [self teardownOverlay];
}

- (void)ensurePanelWithParentWindow:(NSWindow *)_parent_window
{
    if( m_Panel != nil )
        return;

    NCFloatingPreviewPanel *const panel = [[NCFloatingPreviewPanel alloc]
        initWithContentRect:NSMakeRect(0., 0., kDefaultFloatingSize.width, kDefaultFloatingSize.height)
                  styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskResizable
                    backing:NSBackingStoreBuffered
                      defer:true];
    panel.floatingPanel = true;
    panel.hidesOnDeactivate = true;
    panel.releasedWhenClosed = false;
    panel.allowsToolTipsWhenApplicationIsInactive = false;
    panel.minSize = kMinimumFloatingSize;
    panel.title = NSLocalizedString(@"Preview", "Floating preview window title");
    panel.delegate = self;

    if( ![panel setFrameUsingName:g_FloatingFrameAutosaveName] ) {
        NSScreen *const screen = _parent_window.screen ?: NSScreen.mainScreen;
        if( screen != nil ) {
            const NSRect visible = screen.visibleFrame;
            const CGFloat width = std::min(kDefaultFloatingSize.width, visible.size.width);
            const CGFloat height = std::min(kDefaultFloatingSize.height, visible.size.height);
            const NSRect anchor = _parent_window != nil ? _parent_window.frame : visible;
            CGFloat origin_x = std::floor(NSMidX(anchor) - (width * 0.5));
            CGFloat origin_y = std::floor(NSMidY(anchor) - (height * 0.5));
            origin_x = std::clamp(origin_x, visible.origin.x, NSMaxX(visible) - width);
            origin_y = std::clamp(origin_y, visible.origin.y, NSMaxY(visible) - height);
            [panel setFrame:NSMakeRect(origin_x, origin_y, width, height) display:false];
        }
        else {
            [panel center];
        }
    }
    panel.frameAutosaveName = g_FloatingFrameAutosaveName;

    __weak NCPanelQLPanelAdaptor *const weak_self = self;
    panel.onSpaceCloseRequested = ^{
      if( NCPanelQLPanelAdaptor *const me = weak_self )
          [me closeAndRestoreFocus];
    };

    m_Panel = panel;
    [self applyTheme];
}

- (void)ensureOverlay
{
    if( m_Overlay != nil )
        return;

    NSView *const content = m_Panel.contentView;
    NCPanelQLOverlay *const overlay = [[NCPanelQLOverlay alloc] initWithFrame:content.bounds
                                                                       bridge:*m_VFSBridge
                                                                       config:*m_Config];
    overlay.translatesAutoresizingMaskIntoConstraints = false;
    [content addSubview:overlay];
    [NSLayoutConstraint activateConstraints:@[
        [overlay.leadingAnchor constraintEqualToAnchor:content.leadingAnchor],
        [overlay.trailingAnchor constraintEqualToAnchor:content.trailingAnchor],
        [overlay.topAnchor constraintEqualToAnchor:content.topAnchor],
        [overlay.bottomAnchor constraintEqualToAnchor:content.bottomAnchor],
    ]];

    __weak NCPanelQLPanelAdaptor *const weak_self = self;
    overlay.onCloseRequested = ^{
      if( NCPanelQLPanelAdaptor *const me = weak_self )
          [me closeAndRestoreFocus];
    };
    overlay.onReturnFocusRequested = ^{
      if( NCPanelQLPanelAdaptor *const me = weak_self )
          [me restoreFocusToParent];
    };

    m_Overlay = overlay;
    m_Panel.overlay = overlay;
}

- (void)showForOwner:(id)_owner parentWindow:(nullable NSWindow *)_parent_window
{
    [self showForOwner:_owner parentWindow:_parent_window onRestoreFocus:nil];
}

- (void)showForOwner:(id)_owner
        parentWindow:(nullable NSWindow *)_parent_window
      onRestoreFocus:(nullable void (^)())_on_restore_focus
{
    dispatch_assert_main_queue();
    [self ensurePanelWithParentWindow:_parent_window];
    [self ensureOverlay];
    if( m_Owner != _owner )
        m_LastPanel = nil;
    m_Owner = _owner;
    m_ParentWindow = _parent_window;
    m_OnRestoreFocus = [_on_restore_focus copy];
    [m_Panel orderFront:nil];
}

- (void)showStatusMessage:(nullable NSString *)_message title:(nullable NSString *)_title
{
    dispatch_assert_main_queue();
    if( !self.isVisible || m_Overlay == nil )
        return;
    m_LastPanel = nil;
    m_Panel.title = _title.length > 0 ? _title : NSLocalizedString(@"Preview", "Floating preview window title");
    [m_Overlay showStatusMessage:_message];
}

- (void)previewVFSItem:(const nc::vfs::VFSPath &)_path forPanel:(PanelController *)_panel
{
    dispatch_assert_main_queue();
    if( !self.isVisible || m_Overlay == nil )
        return;
    m_LastPanel = _panel;
    m_Panel.title = TitleForPreviewPath(_path);
    [m_Overlay previewVFSItem:_path forPanel:_panel];
}

- (bool)isVisible
{
    return m_Panel != nil && m_Panel.isVisible;
}

- (void)applyTheme
{
    if( m_Panel == nil )
        return;
    if( const auto theme = nc::CurrentTheme() ) {
        m_Panel.appearance = theme->Appearance();
        m_Panel.backgroundColor = theme->ViewerBackgroundColor();
    }
}

- (void)teardownOverlay
{
    m_Panel.overlay = nil;
    if( m_Overlay != nil ) {
        [m_Overlay teardownOverlay];
        [m_Overlay removeFromSuperview];
        m_Overlay = nil;
    }
    m_Owner = nil;
    m_LastPanel = nil;
    m_OnRestoreFocus = nil;
}

- (void)restoreFocusToParent
{
    NSWindow *const parent = m_ParentWindow;
    PanelController *const panel = m_LastPanel;
    void (^const restore_focus)() = m_OnRestoreFocus;
    if( parent != nil && parent.isVisible )
        [parent makeKeyAndOrderFront:nil];
    if( restore_focus != nil )
        restore_focus();
    else if( panel != nil )
        [panel.state ActivatePanelByController:panel];
}

- (void)closeAndRestoreFocus
{
    dispatch_assert_main_queue();
    NSWindow *const parent = m_ParentWindow;
    PanelController *const panel = m_LastPanel;
    void (^const restore_focus)() = m_OnRestoreFocus;
    [self close];
    if( parent != nil && parent.isVisible )
        [parent makeKeyAndOrderFront:nil];
    if( restore_focus != nil )
        restore_focus();
    else if( panel != nil )
        [panel.state ActivatePanelByController:panel];
}

- (void)close
{
    dispatch_assert_main_queue();
    if( m_IsClosing )
        return;
    m_IsClosing = true;
    if( m_Panel != nil && m_Panel.isVisible )
        [m_Panel orderOut:nil];
    [self teardownOverlay];
    m_ParentWindow = nil;
    m_IsClosing = false;
}

- (void)closeIfOwnedBy:(id)_owner
{
    if( _owner != nil && m_Owner == _owner )
        [self close];
}

- (void)windowWillClose:(NSNotification *) [[maybe_unused]] _note
{
    if( m_IsClosing )
        return;
    m_IsClosing = true;
    const bool was_key = m_Panel != nil && m_Panel.isKeyWindow;
    NSWindow *const parent = m_ParentWindow;
    PanelController *const panel = m_LastPanel;
    void (^const restore_focus)() = m_OnRestoreFocus;
    [self teardownOverlay];
    m_ParentWindow = nil;
    m_IsClosing = false;
    if( was_key && parent != nil && parent.isVisible ) {
        [parent makeKeyAndOrderFront:nil];
        if( restore_focus != nil )
            restore_focus();
        else if( panel != nil )
            [panel.state ActivatePanelByController:panel];
    }
}

- (__weak id)owner
{
    return m_Owner;
}

- (nc::panel::QuickLookVFSBridge &)bridge
{
    return *m_VFSBridge;
}

@end
