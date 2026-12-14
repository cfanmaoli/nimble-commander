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

static const std::chrono::nanoseconds g_Delay = std::chrono::milliseconds{130};
static const std::chrono::nanoseconds g_NativeDebounceDelay = std::chrono::milliseconds{110};
static const std::chrono::nanoseconds g_RapidScrubThreshold = std::chrono::milliseconds{200};

static dispatch_queue_t QuickLookPanelVFSSerialQueue() noexcept
{
    static dispatch_queue_t q =
        dispatch_queue_create("com.magnumbytes.NimbleCommander.QuickLookPanelVFS", DISPATCH_QUEUE_SERIAL);
    return q;
}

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
    std::filesystem::path m_PinnedVFSPath;
    VFSHostWeakPtr m_CurrentHost;
    uint32_t m_CurrentUnixFlags;
    bool m_CurrentHasFlags;
    std::shared_ptr<std::atomic_ullong> m_CurrentTicket;
    std::chrono::steady_clock::time_point m_LastPreviewSwitchTime;
    NSURL *m_URL;
    __weak id m_Owner;
    nc::panel::QuickLookVFSBridge *m_VFSBridge;
}

- (instancetype)initWithBridge:(nc::panel::QuickLookVFSBridge &)_vfs_bridge
{
    self = [super init];
    if( self ) {
        m_CurrentUnixFlags = 0;
        m_CurrentHasFlags = false;
        m_CurrentTicket = std::make_shared<std::atomic_ullong>(0);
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
    m_CurrentTicket->fetch_add(1, std::memory_order_acq_rel);
    [NSNotificationCenter.defaultCenter removeObserver:self];
    if( !m_PinnedVFSPath.empty() && m_VFSBridge != nullptr ) {
        m_VFSBridge->UnpinPath(m_PinnedVFSPath);
        m_PinnedVFSPath.clear();
    }
}

- (void)updatePinnedVFSURL:(NSURL *)_url
{
    std::filesystem::path next_path;
    if( _url != nil && _url.isFileURL ) {
        if( const char *const fs_rep = _url.fileSystemRepresentation )
            next_path = fs_rep;
    }
    if( next_path == m_PinnedVFSPath )
        return;
    if( !next_path.empty() && m_VFSBridge != nullptr )
        m_VFSBridge->PinPath(next_path);
    if( !m_PinnedVFSPath.empty() && m_VFSBridge != nullptr )
        m_VFSBridge->UnpinPath(m_PinnedVFSPath);
    m_PinnedVFSPath = std::move(next_path);
}

- (void)clearPreview
{
    dispatch_assert_main_queue();
    m_CurrentTicket->fetch_add(1, std::memory_order_acq_rel);
    m_CurrentPath.clear();
    m_CurrentHost.reset();
    m_CurrentUnixFlags = 0;
    m_CurrentHasFlags = false;
    [self updatePinnedVFSURL:nil];
    [self setPreviewURL:nil];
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
        [self clearPreview];
    }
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

    if( _path.Path() == m_CurrentPath && _path.Host() == m_CurrentHost.lock() && has_flags == m_CurrentHasFlags &&
        (!has_flags || unix_flags == m_CurrentUnixFlags) )
        return;

    const auto now = std::chrono::steady_clock::now();
    const bool rapid_scrub = (now - m_LastPreviewSwitchTime) < g_RapidScrubThreshold;
    m_LastPreviewSwitchTime = now;

    m_CurrentPath = _path.Path();
    m_CurrentHost = _path.Host();
    m_CurrentUnixFlags = unix_flags;
    m_CurrentHasFlags = has_flags;
    const uint64_t ticket = m_CurrentTicket->fetch_add(1, std::memory_order_acq_rel) + 1;

    if( _path.Host()->IsNativeFS() ) {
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
        [self updatePinnedVFSURL:nil];
        [self setPreviewURL:nil];
        return;
    }

    if( !_debounce && _has_flags ) {
        [self updatePinnedVFSURL:nil];
        if( const auto path = [NSString stringWithUTF8StdString:_path] )
            [self setPreviewURL:[NSURL fileURLWithPath:path]];
        return;
    }

    __weak NCPanelQLPanelAdaptor *const weak_self = self;
    const auto ticket_ref = m_CurrentTicket;
    auto check_and_commit = [weak_self, ticket_ref, _path, _ticket, _has_flags, _unix_flags] {
        if( _ticket != ticket_ref->load(std::memory_order_acquire) )
            return;

        uint32_t flags = _unix_flags;
        if( !_has_flags ) {
            struct stat st{};
            if( ::lstat(_path.c_str(), &st) == 0 )
                flags = st.st_flags;
        }
        const bool dataless = (flags & SF_DATALESS) != 0;
        dispatch_to_main_queue([weak_self, ticket_ref, _path, _ticket, dataless] {
            if( _ticket != ticket_ref->load(std::memory_order_acquire) )
                return;
            NCPanelQLPanelAdaptor *const main_me = weak_self;
            if( main_me == nil )
                return;
            [main_me updatePinnedVFSURL:nil];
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
    const auto ticket_ref = m_CurrentTicket;
    auto refresh = [weak_self, ticket_ref, _path, _host, _ticket, bridge = m_VFSBridge] {
        const auto is_cancelled = [&] { return _ticket != ticket_ref->load(std::memory_order_acquire); };
        if( is_cancelled() )
            return;

        const auto url = bridge->FetchItem(_path, *_host, is_cancelled);

        if( is_cancelled() )
            return;

        dispatch_to_main_queue([weak_self, ticket_ref, _ticket, url] {
            if( _ticket != ticket_ref->load(std::memory_order_acquire) )
                return;
            NCPanelQLPanelAdaptor *const main_me = weak_self;
            if( main_me == nil )
                return;
            [main_me updatePinnedVFSURL:url];
            [main_me setPreviewURL:url];
        });
    };

    dispatch_after(g_Delay, QuickLookPanelVFSSerialQueue(), std::move(refresh));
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
