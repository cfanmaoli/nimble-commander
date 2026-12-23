// Copyright (C) 2013-2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public
// License version 3.
#include "QuickLookPanel.h"
#include <Quartz/Quartz.h>
#include "../MainWindowFilePanelState.h"
#include "../PanelController.h"
#include "../PanelView.h"
#include "QuickLookPreviewCoordinator.h"
#include "QuickLookVFSBridge.h"
#include <Base/dispatch_cpp.h>

static const auto g_HazardousExtensionsList = "filePanel.presentation.quickLookHazardousExtensionsList";

@implementation NCPanelQLPanelAdaptor {
    NCQuickLookPreviewCoordinator *m_Coordinator;
    NSURL *m_URL;
    __weak id m_Owner;
    nc::panel::QuickLookVFSBridge *m_VFSBridge;
}

- (instancetype)initWithBridge:(nc::panel::QuickLookVFSBridge &)_vfs_bridge config:(nc::config::Config &)_config
{
    self = [super init];
    if( self ) {
        m_VFSBridge = &_vfs_bridge;
        m_Coordinator =
            [[NCQuickLookPreviewCoordinator alloc] initWithBridge:_vfs_bridge
                                          hazardousExtensionsList:_config.GetString(g_HazardousExtensionsList)];
        __weak NCPanelQLPanelAdaptor *const weak_self = self;
        m_Coordinator.onUnmountClear = ^{
          if( NCPanelQLPanelAdaptor *const main_me = weak_self )
              [main_me setPreviewURL:nil];
        };
    }
    return self;
}

- (void)dealloc
{
    [m_Coordinator close];
}

- (void)clearPreview
{
    dispatch_assert_main_queue();
    [self setPreviewURL:nil];
    [m_Coordinator clear];
}

- (instancetype)init
{
    assert(0);
    return nil;
}

- (void)previewVFSItem:(const nc::vfs::VFSPath &)_path forPanel:(PanelController *)_panel
{
    dispatch_assert_main_queue();

    if( !_path.Host() || _path.Path().empty() ) {
        [self clearPreview];
        return;
    }

    uint32_t unix_flags = 0;
    bool has_flags = false;
    if( _path.Host()->IsNativeFS() && _panel != nil ) {
        const auto item = _panel.view.item;
        if( item && item.Host() == _path.Host() && item.Path() == _path.Path() ) {
            unix_flags = item.UnixFlags();
            has_flags = true;
        }
    }

    if( [m_Coordinator isRedundantForPath:_path.Path() host:_path.Host() unixFlags:unix_flags hasFlags:has_flags] )
        return;

    const bool rapid_scrub = [m_Coordinator notePreviewSwitchAndCheckRapidScrub];
    // Owned copy required: ObjC++ blocks capture C++ references by address, which dangles asynchronously.
    // NOLINTNEXTLINE(performance-unnecessary-copy-initialization)
    const std::string path_str = _path.Path();
    __weak NCPanelQLPanelAdaptor *const weak_self = self;
    [m_Coordinator resolvePreviewForPath:path_str
                                    host:_path.Host()
                               unixFlags:unix_flags
                                hasFlags:has_flags
                                debounce:rapid_scrub
                              completion:^(NCQuickLookPreviewOutcome _outcome, NSURL *_url) {
                                NCPanelQLPanelAdaptor *const main_me = weak_self;
                                if( main_me == nil )
                                    return;
                                if( [main_me->m_Coordinator consumeHazardousResetNeeded] )
                                    [main_me setPreviewURL:nil];

                                if( _outcome == NCQuickLookPreviewOutcome::ReadyNativeURL ||
                                    _outcome == NCQuickLookPreviewOutcome::ReadyVFSURL ) {
                                    [main_me setPreviewURL:_url];
                                    if( _url != nil )
                                        [main_me->m_Coordinator markPreviewCommittedAtPath:path_str];
                                }
                                else {
                                    [main_me setPreviewURL:nil];
                                }
                              }];
}

- (bool)registerExistingQLPreviewPanelFor:(id)_controller
{
    if( !QLPreviewPanel.sharedPreviewPanelExists )
        return false;
    auto ql_panel = QLPreviewPanel.sharedPreviewPanel;

    if( ql_panel.currentController != _controller )
        return false;

    m_Owner = _controller;
    ql_panel.dataSource = self;
    ql_panel.delegate = self;
    return true;
}

- (bool)unregisterExistingQLPreviewPanelFor:(id)_controller
{
    if( _controller != m_Owner )
        return false;

    m_Owner = nil;
    [self clearPreview];

    return true;
}

- (__weak id)owner
{
    return m_Owner;
}

- (nc::panel::QuickLookVFSBridge &)bridge
{
    return *m_VFSBridge;
}

- (NSInteger)numberOfPreviewItemsInPreviewPanel:(QLPreviewPanel *) [[maybe_unused]] _panel
{
    return m_URL ? 1 : 0;
}

- (id<QLPreviewItem>)previewPanel:(QLPreviewPanel *) [[maybe_unused]] _panel previewItemAtIndex:(NSInteger)index
{
    return index == 0 ? m_URL : nil;
}

- (void)setPreviewURL:(NSURL *)_url
{
    if( _url == m_URL )
        return;

    m_URL = _url;
    [QLPreviewPanel.sharedPreviewPanel reloadData];
}

- (BOOL)previewPanel:(QLPreviewPanel *) [[maybe_unused]] _panel handleEvent:(NSEvent *)event
{
    if( event.type == NSEventTypeKeyDown ) {
        auto main_wnd = NSApp.mainWindow;
        if( main_wnd && main_wnd.visible ) {
            [main_wnd.firstResponder keyDown:event];
            return true;
        }
    }
    return false;
}

@end
