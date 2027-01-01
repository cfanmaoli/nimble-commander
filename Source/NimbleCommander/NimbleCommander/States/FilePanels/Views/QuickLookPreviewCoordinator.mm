// Copyright (C) 2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#include "QuickLookPreviewCoordinator.h"
#include "QuickLookVFSBridge.h"
#include <Base/dispatch_cpp.h>
#include <Utility/ExtensionLowercaseComparison.h>
#include <Utility/NativeFSManager.h>
#include <Utility/PathManip.h>
#include <Utility/StringExtras.h>
#include <atomic>
#include <chrono>
#include <memory>
#include <optional>
#include <sys/stat.h>

static constexpr auto g_VFSExtractDebounceDelay = std::chrono::milliseconds{130};
static constexpr auto g_NativeCheckDebounceDelay = std::chrono::milliseconds{110};
static constexpr auto g_RapidScrubWindow = std::chrono::milliseconds{200};

@implementation NCQuickLookPreviewCoordinator {
    nc::panel::QuickLookVFSBridge *m_Bridge;
    std::string m_CurrentPath;
    std::string m_DisplayedNativePath;
    std::filesystem::path m_PinnedVFSPath;
    VFSHostWeakPtr m_CurrentHost;
    uint32_t m_CurrentUnixFlags;
    bool m_CurrentHasFlags;
    bool m_CurrentPreviewIsHazardous;
    std::optional<nc::utility::ExtensionsLowercaseList> m_HazardousExtsList;
    std::shared_ptr<std::atomic_bool> m_Closed;
    std::shared_ptr<std::atomic_ullong> m_CurrentTicket;
    std::chrono::steady_clock::time_point m_LastPreviewSwitchTime;
    void (^m_OnUnmountClear)(NCQuickLookMountRelease);
}

@synthesize onUnmountClear = m_OnUnmountClear;
@synthesize currentPreviewIsHazardous = m_CurrentPreviewIsHazardous;

+ (dispatch_queue_t)sharedVFSSerialQueue
{
    static dispatch_queue_t q = dispatch_queue_create("io.github.cfanmaoli.NCFork.QuickLookVFS", DISPATCH_QUEUE_SERIAL);
    return q;
}

- (instancetype)initWithBridge:(nc::panel::QuickLookVFSBridge &)_bridge
       hazardousExtensionsList:(const std::string &)_hazard_list
{
    self = [super init];
    if( self ) {
        m_Bridge = &_bridge;
        m_CurrentUnixFlags = 0;
        m_CurrentHasFlags = false;
        m_CurrentPreviewIsHazardous = false;
        m_Closed = std::make_shared<std::atomic_bool>(false);
        m_CurrentTicket = std::make_shared<std::atomic_ullong>(0);
        m_LastPreviewSwitchTime = {};

        if( _hazard_list != "*" )
            m_HazardousExtsList.emplace(_hazard_list);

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
    m_Closed->store(true, std::memory_order_release);
    m_CurrentTicket->fetch_add(1, std::memory_order_acq_rel);
    [NSNotificationCenter.defaultCenter removeObserver:self];
    if( !m_PinnedVFSPath.empty() && m_Bridge != nullptr ) {
        m_Bridge->UnpinPath(m_PinnedVFSPath);
        m_PinnedVFSPath.clear();
    }
}

- (bool)isClosed
{
    return m_Closed->load(std::memory_order_acquire);
}

- (uint64_t)currentTicket
{
    return m_CurrentTicket->load(std::memory_order_acquire);
}

- (bool)isHazardousPath:(std::string_view)_path
{
    if( m_HazardousExtsList == std::nullopt )
        return true;
    return m_HazardousExtsList->contains(nc::utility::PathManip::Extension(_path));
}

- (bool)consumeHazardousResetNeeded
{
    if( !m_CurrentPreviewIsHazardous )
        return false;
    m_CurrentPreviewIsHazardous = false;
    return true;
}

- (void)markPreviewCommittedAtPath:(std::string_view)_path
{
    m_CurrentPreviewIsHazardous = [self isHazardousPath:_path];
}

- (bool)notePreviewSwitchAndCheckRapidScrub
{
    const auto now = std::chrono::steady_clock::now();
    const bool rapid = (now - m_LastPreviewSwitchTime) < g_RapidScrubWindow;
    m_LastPreviewSwitchTime = now;
    return rapid;
}

- (bool)isRedundantForPath:(const std::filesystem::path &)_path
                      host:(const VFSHostPtr &)_host
                 unixFlags:(uint32_t)_unix_flags
                  hasFlags:(bool)_has_flags
{
    return _path.native() == m_CurrentPath && _host == m_CurrentHost.lock() && _has_flags == m_CurrentHasFlags &&
           (!_has_flags || _unix_flags == m_CurrentUnixFlags);
}

- (void)clearDisplayedNativePath
{
    dispatch_assert_main_queue();
    m_DisplayedNativePath.clear();
}

- (void)unpinVFSURL
{
    nc::panel::QuickLookVFSBridge::UpdatePinnedURL(m_Bridge, m_PinnedVFSPath, nil);
}

- (uint64_t)beginExternalRequestForPath:(const std::filesystem::path &)_path host:(const VFSHostPtr &)_host
{
    m_CurrentPath = _path.native();
    m_CurrentHost = _host;
    m_CurrentUnixFlags = 0;
    m_CurrentHasFlags = false;
    return m_CurrentTicket->fetch_add(1, std::memory_order_acq_rel) + 1;
}

- (void)volumeWillUnmount:(NSNotification *)_notification
{
    dispatch_assert_main_queue();
    NSString *const mount_ns = _notification.userInfo[@"path"];
    if( mount_ns == nil )
        return;
    const std::string mount_path = mount_ns.fileSystemRepresentationSafe;
    [self releaseIfUnderMount:mount_path];
}

- (NCQuickLookMountRelease)releaseIfUnderMount:(std::string_view)_mount_path
{
    dispatch_assert_main_queue();
    const auto host = m_CurrentHost.lock();
    const bool pending_under_mount =
        host && host->IsNativeFS() && nc::panel::QuickLookVFSBridge::IsPathUnderMount(m_CurrentPath, _mount_path);
    const bool displayed_under_mount =
        !m_DisplayedNativePath.empty() &&
        nc::panel::QuickLookVFSBridge::IsPathUnderMount(m_DisplayedNativePath, _mount_path);
    if( pending_under_mount ) {
        m_CurrentTicket->fetch_add(1, std::memory_order_acq_rel);
        m_CurrentPath.clear();
        m_DisplayedNativePath.clear();
        m_CurrentHost.reset();
        m_CurrentUnixFlags = 0;
        m_CurrentHasFlags = false;
        m_CurrentPreviewIsHazardous = false;
        if( m_OnUnmountClear )
            m_OnUnmountClear(NCQuickLookMountRelease::All);
        [self unpinVFSURL];
        return NCQuickLookMountRelease::All;
    }
    if( displayed_under_mount ) {
        m_DisplayedNativePath.clear();
        m_CurrentPreviewIsHazardous = false;
        if( m_OnUnmountClear )
            m_OnUnmountClear(NCQuickLookMountRelease::DisplayedOnly);
        [self unpinVFSURL];
        return NCQuickLookMountRelease::DisplayedOnly;
    }
    return NCQuickLookMountRelease::None;
}

- (void)clear
{
    dispatch_assert_main_queue();
    m_CurrentTicket->fetch_add(1, std::memory_order_acq_rel);
    m_CurrentPath.clear();
    m_DisplayedNativePath.clear();
    m_CurrentHost.reset();
    m_CurrentUnixFlags = 0;
    m_CurrentHasFlags = false;
    m_CurrentPreviewIsHazardous = false;
    [self unpinVFSURL];
}

- (void)close
{
    if( m_Closed->exchange(true, std::memory_order_acq_rel) )
        return;
    m_CurrentTicket->fetch_add(1, std::memory_order_acq_rel);
    m_CurrentPath.clear();
    m_DisplayedNativePath.clear();
    m_CurrentHost.reset();
    m_CurrentUnixFlags = 0;
    m_CurrentHasFlags = false;
    m_CurrentPreviewIsHazardous = false;
    [NSNotificationCenter.defaultCenter removeObserver:self];
    [self unpinVFSURL];
}

- (bool)resolvePreviewForPath:(const std::filesystem::path &)_path
                         host:(const VFSHostPtr &)_host
                    unixFlags:(uint32_t)_unix_flags
                     hasFlags:(bool)_has_flags
                     debounce:(bool)_debounce
                   completion:(void (^)(NCQuickLookPreviewOutcome outcome, NSURL *_Nullable url))_completion
{
    dispatch_assert_main_queue();
    if( m_Closed->load(std::memory_order_acquire) )
        return false;

    if( !_host || _path.empty() ) {
        [self clear];
        return false;
    }

    if( [self isRedundantForPath:_path host:_host unixFlags:_unix_flags hasFlags:_has_flags] )
        return false;

    m_CurrentPath = _path.native();
    m_CurrentHost = _host;
    m_CurrentUnixFlags = _unix_flags;
    m_CurrentHasFlags = _has_flags;
    const uint64_t ticket = m_CurrentTicket->fetch_add(1, std::memory_order_acq_rel) + 1;

    if( _host->IsNativeFS() ) {
        if( _has_flags && (_unix_flags & SF_DATALESS) != 0 ) {
            m_DisplayedNativePath.clear();
            _completion(NCQuickLookPreviewOutcome::DatalessCloudFile, nil);
            [self unpinVFSURL];
            return true;
        }

        if( !_debounce && _has_flags ) {
            NSURL *const url = [self fileURLForNativePath:_path];
            if( url != nil )
                m_DisplayedNativePath = _path.native();
            else
                m_DisplayedNativePath.clear();
            _completion(url != nil ? NCQuickLookPreviewOutcome::ReadyNativeURL : NCQuickLookPreviewOutcome::Unavailable,
                        url);
            [self unpinVFSURL];
            return true;
        }

        __weak NCQuickLookPreviewCoordinator *const weak_self = self;
        const auto closed = m_Closed;
        const auto ticket_ref = m_CurrentTicket;
        auto check_and_commit =
            [weak_self, closed, ticket_ref, _path, _ticket = ticket, _has_flags, _unix_flags, _completion] {
                if( closed->load(std::memory_order_acquire) || _ticket != ticket_ref->load(std::memory_order_acquire) )
                    return;

                uint32_t flags = _unix_flags;
                if( !_has_flags ) {
                    struct stat st{};
                    if( ::lstat(_path.c_str(), &st) == 0 )
                        flags = st.st_flags;
                }
                const bool dataless = (flags & SF_DATALESS) != 0;
                dispatch_to_main_queue([weak_self, closed, ticket_ref, _path, _ticket, dataless, _completion] {
                    if( closed->load(std::memory_order_acquire) ||
                        _ticket != ticket_ref->load(std::memory_order_acquire) )
                        return;
                    NCQuickLookPreviewCoordinator *const main_me = weak_self;
                    if( main_me == nil )
                        return;
                    if( dataless ) {
                        main_me->m_DisplayedNativePath.clear();
                        _completion(NCQuickLookPreviewOutcome::DatalessCloudFile, nil);
                        [main_me unpinVFSURL];
                        return;
                    }
                    NSURL *const url = [main_me fileURLForNativePath:_path];
                    if( url != nil )
                        main_me->m_DisplayedNativePath = _path.native();
                    else
                        main_me->m_DisplayedNativePath.clear();
                    _completion(url != nil ? NCQuickLookPreviewOutcome::ReadyNativeURL
                                           : NCQuickLookPreviewOutcome::Unavailable,
                                url);
                    [main_me unpinVFSURL];
                });
            };

        const auto q = dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0);
        if( _debounce )
            dispatch_after(g_NativeCheckDebounceDelay, q, std::move(check_and_commit));
        else
            dispatch_async(q, std::move(check_and_commit));
        return true;
    }

    __weak NCQuickLookPreviewCoordinator *const weak_self = self;
    const auto closed = m_Closed;
    const auto ticket_ref = m_CurrentTicket;
    nc::panel::QuickLookVFSBridge *const bridge = m_Bridge;
    dispatch_after(
        g_VFSExtractDebounceDelay,
        [NCQuickLookPreviewCoordinator sharedVFSSerialQueue],
        [weak_self, closed, ticket_ref, bridge, _path, _host, _ticket = ticket, _completion] {
            const auto is_cancelled = [&] {
                return closed->load(std::memory_order_acquire) ||
                       _ticket != ticket_ref->load(std::memory_order_acquire);
            };
            if( is_cancelled() )
                return;

            NSURL *const url = bridge->FetchItem(_path, *_host, is_cancelled);
            if( is_cancelled() )
                return;

            dispatch_to_main_queue([weak_self, closed, ticket_ref, _ticket, url, _completion] {
                if( closed->load(std::memory_order_acquire) || _ticket != ticket_ref->load(std::memory_order_acquire) )
                    return;
                NCQuickLookPreviewCoordinator *const main_me = weak_self;
                if( main_me == nil )
                    return;
                main_me->m_DisplayedNativePath.clear();
                // Pin the replacement file first, update the UI, and only then unpin/delete the previous file.
                std::filesystem::path new_path;
                if( url != nil && url.isFileURL ) {
                    if( const char *const fs_rep = url.fileSystemRepresentation; fs_rep != nullptr )
                        new_path = fs_rep;
                }
                if( !new_path.empty() && main_me->m_Bridge != nullptr )
                    main_me->m_Bridge->PinPath(new_path);
                const std::filesystem::path old_path = std::exchange(main_me->m_PinnedVFSPath, std::move(new_path));
                _completion(
                    url != nil ? NCQuickLookPreviewOutcome::ReadyVFSURL : NCQuickLookPreviewOutcome::Unavailable, url);
                if( !old_path.empty() && old_path != main_me->m_PinnedVFSPath && main_me->m_Bridge != nullptr )
                    main_me->m_Bridge->UnpinPath(old_path);
            });
        });
    return true;
}

- (NSURL *)fileURLForNativePath:(const std::filesystem::path &)_path
{
    if( NSString *const ns_path = [NSString stringWithUTF8StdString:_path] )
        return [NSURL fileURLWithPath:ns_path];
    return nil;
}

@end
