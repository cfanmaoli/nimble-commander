// Copyright (C) 2013-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "QuickLookPanel.h"
#include <Quartz/Quartz.h>
#include "../MainWindowFilePanelState.h"
#include "../PanelController.h"
#include "../PanelView.h"
#include "QuickLookVFSBridge.h"
#include <Base/dispatch_cpp.h>
#include <Utility/NativeFSManager.h>
#include <Utility/StringExtras.h>
#include <chrono>
#include <sys/stat.h>

static const std::chrono::nanoseconds g_Delay = std::chrono::milliseconds{100};
static const std::chrono::nanoseconds g_NativeDebounceDelay = std::chrono::milliseconds{30};
static const std::chrono::nanoseconds g_RapidScrubThreshold = std::chrono::milliseconds{80};

static bool IsPathUnderMount(std::string_view _path, std::string_view _mount) noexcept
{
    if( _path.empty() || _mount.empty() )
        return false;
    while( _mount.size() > 1 && _mount.back() == '/' )
        _mount.remove_suffix(1);
    if( _mount == "/" )
        return _path.starts_with('/');
    return _path == _mount ||
           (_path.size() > _mount.size() && _path.starts_with(_mount) && _path[_mount.size()] == '/');
}

@implementation NCPanelQLPanelAdaptor {
    std::string m_CurrentPath;
    VFSHostWeakPtr m_CurrentHost;
    std::atomic_ullong m_CurrentTicket;
    std::chrono::steady_clock::time_point m_LastPreviewSwitchTime;
    NSURL *m_URL;
    __weak id m_Owner;
    nc::panel::QuickLookVFSBridge *m_VFSBridge;
}

- (instancetype)initWithBridge:(nc::panel::QuickLookVFSBridge &)_vfs_bridge
{
    self = [super init];
    if( self ) {
        m_CurrentTicket = 0;
        m_LastPreviewSwitchTime = {};
        m_VFSBridge = &_vfs_bridge;

        NSString *const unmount_notif =
            [[NSString alloc] initWithBytes:nc::utility::NativeFSManager::VolumeWillUnmountNotification.data()
                                     length:nc::utility::NativeFSManager::VolumeWillUnmountNotification.size()
                                   encoding:NSUTF8StringEncoding];
        [NSNotificationCenter.defaultCenter addObserver:self
                                               selector:@selector(volumeWillUnmount:)
                                                   name:unmount_notif
                                                 object:nil];
    }
    return self;
}

- (void)dealloc
{
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

- (instancetype)init
{
    assert(0);
    return nil;
}

- (void)volumeWillUnmount:(NSNotification *)_notification
{
    dispatch_assert_main_queue();
    NSString *const mount_ns = _notification.userInfo[@"path"];
    if( mount_ns == nil )
        return;
    const auto host = m_CurrentHost.lock();
    if( !host || !host->IsNativeFS() )
        return;
    const std::string mount_path = mount_ns.fileSystemRepresentationSafe;
    if( IsPathUnderMount(m_CurrentPath, mount_path) ) {
        ++m_CurrentTicket;
        m_CurrentPath.clear();
        m_CurrentHost.reset();
        [self setPreviewURL:nil];
    }
}

- (void)previewVFSItem:(const nc::vfs::VFSPath &)_path forPanel:(PanelController *)_panel
{
    dispatch_assert_main_queue();

    if( !_path.Host() || _path.Path().empty() )
        return;

    if( _path.Path() == m_CurrentPath && _path.Host() == m_CurrentHost.lock() )
        return;

    const auto now = std::chrono::steady_clock::now();
    const bool rapid_scrub = (now - m_LastPreviewSwitchTime) < g_RapidScrubThreshold;
    m_LastPreviewSwitchTime = now;

    m_CurrentPath = _path.Path();
    m_CurrentHost = _path.Host();
    const uint64_t ticket = ++m_CurrentTicket;

    if( _path.Host()->IsNativeFS() ) {
        uint32_t unix_flags = 0;
        bool has_flags = false;
        if( _panel != nil ) {
            const auto item = _panel.view.item;
            if( item && item.Host() == _path.Host() && item.Path() == _path.Path() ) {
                unix_flags = item.UnixFlags();
                has_flags = true;
            }
        }
        [self doNativePreview:_path.Path() ticket:ticket unixFlags:unix_flags hasFlags:has_flags debounce:rapid_scrub];
    }
    else {
        [self doVFSPreview:_path.Path() host:_path.Host() ticket:ticket];
    }
}

- (void)doNativePreview:(const std::string &)_path
                 ticket:(uint64_t)_ticket
              unixFlags:(uint32_t)_unix_flags
               hasFlags:(bool)_has_flags
               debounce:(bool)_debounce
{
    if( _has_flags && (_unix_flags & SF_DATALESS) != 0 ) {
        [self setPreviewURL:nil];
        return;
    }

    if( !_debounce && _has_flags ) {
        if( const auto path = [NSString stringWithUTF8StdString:_path] )
            [self setPreviewURL:[NSURL fileURLWithPath:path]];
        return;
    }

    __weak NCPanelQLPanelAdaptor *const weak_self = self;
    auto check_and_commit = [weak_self, _path, _ticket, _has_flags, _unix_flags] {
        NCPanelQLPanelAdaptor *const me = weak_self;
        if( me == nil || _ticket != me->m_CurrentTicket )
            return;

        uint32_t flags = _unix_flags;
        if( !_has_flags ) {
            struct stat st{};
            if( ::lstat(_path.c_str(), &st) == 0 )
                flags = st.st_flags;
        }
        const bool dataless = (flags & SF_DATALESS) != 0;
        dispatch_to_main_queue([weak_self, _path, _ticket, dataless] {
            NCPanelQLPanelAdaptor *const main_me = weak_self;
            if( main_me == nil || _ticket != main_me->m_CurrentTicket )
                return;
            if( dataless ) {
                [main_me setPreviewURL:nil];
                return;
            }
            if( const auto ns_path = [NSString stringWithUTF8StdString:_path] )
                [main_me setPreviewURL:[NSURL fileURLWithPath:ns_path]];
        });
    };

    const auto q = dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0);
    if( _debounce )
        dispatch_after(g_NativeDebounceDelay, q, std::move(check_and_commit));
    else
        dispatch_async(q, std::move(check_and_commit));
}

- (void)doVFSPreview:(const std::string &)_path host:(const VFSHostPtr &)_host ticket:(uint64_t)_ticket
{
    __weak NCPanelQLPanelAdaptor *const weak_self = self;
    auto refresh = [weak_self, _path, _host, _ticket, bridge = m_VFSBridge] {
        NCPanelQLPanelAdaptor *const me = weak_self;
        if( me == nil || _ticket != me->m_CurrentTicket )
            return;

        const auto url = bridge->FetchItem(_path, *_host, [weak_self, _ticket] {
            NCPanelQLPanelAdaptor *const strong_me = weak_self;
            return strong_me == nil || _ticket != strong_me->m_CurrentTicket;
        });

        if( NCPanelQLPanelAdaptor *const after_me = weak_self; after_me == nil || _ticket != after_me->m_CurrentTicket )
            return;

        dispatch_to_main_queue([weak_self, _ticket, url] {
            NCPanelQLPanelAdaptor *const main_me = weak_self;
            if( main_me == nil || _ticket != main_me->m_CurrentTicket )
                return;
            [main_me setPreviewURL:url];
        });
    };

    dispatch_after(g_Delay, dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), std::move(refresh));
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
    m_CurrentPath = "";
    m_CurrentHost.reset();
    [self setPreviewURL:nil];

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
