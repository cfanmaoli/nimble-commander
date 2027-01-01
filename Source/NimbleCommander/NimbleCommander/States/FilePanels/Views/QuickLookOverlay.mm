// Copyright (C) 2013-2022 Michael Kazakov. Subject to GNU General Public License version 3.
#include "QuickLookOverlay.h"
#include "QuickLookPreviewCoordinator.h"
#include "FolderBriefInfoView.h"
#include "../Helpers/FolderBriefInfo.h"
#include "../MainWindowFilePanelState.h"
#include "../PanelController.h"
#include "../PanelView.h"
#include <NimbleCommander/Bootstrap/AppDelegate+ViewerCreation.h>
#include <NimbleCommander/Core/Theming/Theme.h>
#include <Panel/PanelData.h>
#include <Panel/PanelDataItemVolatileData.h>
#include <Viewer/ViewerSearchView.h>
#include <Viewer/ViewerView.h>
#include <Viewer/ViewerViewController.h>
#include <Quartz/Quartz.h>
#include <Utility/NativeFSManager.h>
#include <Base/dispatch_cpp.h>
#include <Utility/StringExtras.h>
#include <Utility/ObjCpp.h>
#include "QuickLookVFSBridge.h"
#include <atomic>
#include <chrono>
#include <filesystem>
#include <sys/stat.h>
#include <utility>

static const std::chrono::nanoseconds g_Delay = std::chrono::milliseconds{130};
static const std::chrono::nanoseconds g_NativeDebounceDelay = std::chrono::milliseconds{110};
static const std::chrono::nanoseconds g_RapidNavigationWindow = std::chrono::milliseconds{150};
static const std::chrono::nanoseconds g_RapidNativeScrubWindow = std::chrono::milliseconds{200};
static const std::chrono::nanoseconds g_FolderContentsDebounceDelay = std::chrono::milliseconds{50};
static const std::chrono::nanoseconds g_ViewerLoadingLabelDelay = std::chrono::milliseconds{100};
static const auto g_HazardousExtensionsList = "filePanel.presentation.quickLookHazardousExtensionsList";

@interface NCPanelQLOverlayWrapper : QLPreviewView

@property(nonatomic, copy, nullable) void (^onAllUnmountClear)();

- (void)previewItem:(const std::filesystem::path &)_path
                 at:(const VFSHostPtr &)_host
          unixFlags:(uint32_t)_unix_flags
           hasFlags:(bool)_has_flags
           debounce:(bool)_debounce
     statusCallback:(void (^)(NSString *))_status_callback;
- (void)releaseIfUnderMount:(std::string_view)_mount_path;
- (void)clearPreview;

@end

@implementation NCPanelQLOverlayWrapper {
    NCQuickLookPreviewCoordinator *m_Coordinator;
    bool m_Closed;
    void (^m_OnAllUnmountClear)();
}

@synthesize onAllUnmountClear = m_OnAllUnmountClear;

- (id)initWithFrame:(NSRect)frameRect
             bridge:(nc::panel::QuickLookVFSBridge &)_vfs_bridge
             config:(nc::config::Config &)_config
{
    self = [super initWithFrame:frameRect style:QLPreviewViewStyleNormal];
    if( self ) {
        m_Closed = false;
        self.shouldCloseWithWindow = false;
        auto hazard_list = _config.GetString(g_HazardousExtensionsList);
        m_Coordinator = [[NCQuickLookPreviewCoordinator alloc] initWithBridge:_vfs_bridge
                                                      hazardousExtensionsList:hazard_list];
        __weak NCPanelQLOverlayWrapper *const weak_self = self;
        m_Coordinator.onUnmountClear = ^(NCQuickLookMountRelease _release) {
          if( NCPanelQLOverlayWrapper *const main_me = weak_self; main_me != nil && !main_me->m_Closed ) {
              main_me.previewItem = nil;
              if( _release == NCQuickLookMountRelease::All && main_me->m_OnAllUnmountClear )
                  main_me->m_OnAllUnmountClear();
          }
        };
    }
    return self;
}

- (BOOL)acceptsFirstResponder
{
    return false;
}

- (void)close
{
    if( m_Closed )
        return;
    m_Closed = true;
    m_OnAllUnmountClear = nil;
    self.previewItem = nil;
    [m_Coordinator close];
    [super close];
}

- (void)clearPreview
{
    dispatch_assert_main_queue();
    if( !m_Closed )
        self.previewItem = nil;
    [m_Coordinator clear];
}

- (void)releaseIfUnderMount:(std::string_view)_mount_path
{
    dispatch_assert_main_queue();
    const auto release = [m_Coordinator releaseIfUnderMount:_mount_path];
    if( release == NCQuickLookMountRelease::None ) {
        // Fallback check in case self.previewItem still holds a URL under _mount_path without coordinator tracking.
        if( NSURL *const shown = nc::objc_cast<NSURL>(self.previewItem); shown != nil && shown.isFileURL ) {
            if( const char *const shown_path = shown.fileSystemRepresentation;
                shown_path != nullptr && nc::panel::QuickLookVFSBridge::IsPathUnderMount(shown_path, _mount_path) ) {
                self.previewItem = nil;
                [m_Coordinator consumeHazardousResetNeeded];
            }
        }
    }
}

- (void)viewDidMoveToSuperview
{
    [super viewDidMoveToSuperview];

    if( self.superview == nil )
        [self close];
}

- (void)previewItem:(const std::filesystem::path &)_path
                 at:(const VFSHostPtr &)_host
          unixFlags:(uint32_t)_unix_flags
           hasFlags:(bool)_has_flags
           debounce:(bool)_debounce
     statusCallback:(void (^)(NSString *))_status_callback
{
    dispatch_assert_main_queue();
    if( m_Closed )
        return;

    if( !_host || _path.empty() ) {
        [self clearPreview];
        return;
    }

    // Owned copy required: ObjC++ blocks capture C++ references by address, which dangles asynchronously.
    // NOLINTNEXTLINE(performance-unnecessary-copy-initialization)
    const std::string path_str = _path.native();
    const bool is_native_fs = _host->IsNativeFS();
    __weak NCPanelQLOverlayWrapper *const weak_self = self;
    [m_Coordinator
        resolvePreviewForPath:_path
                         host:_host
                    unixFlags:_unix_flags
                     hasFlags:_has_flags
                     debounce:_debounce
                   completion:^(NCQuickLookPreviewOutcome _outcome, NSURL *_url) {
                     NCPanelQLOverlayWrapper *const main_me = weak_self;
                     if( main_me == nil || main_me->m_Closed )
                         return;
                     if( [main_me->m_Coordinator consumeHazardousResetNeeded] )
                         main_me.previewItem = nil;

                     switch( _outcome ) {
                         case NCQuickLookPreviewOutcome::DatalessCloudFile:
                             main_me.previewItem = nil;
                             if( _status_callback )
                                 _status_callback(NSLocalizedString(@"Cloud-only file (not downloaded locally).",
                                                                    "QuickLook status for dataless cloud file"));
                             break;
                         case NCQuickLookPreviewOutcome::ReadyNativeURL:
                         case NCQuickLookPreviewOutcome::ReadyVFSURL:
                             main_me.previewItem = _url;
                             if( _url != nil )
                                 [main_me->m_Coordinator markPreviewCommittedAtPath:path_str];
                             if( _status_callback )
                                 _status_callback(nil);
                             break;
                         case NCQuickLookPreviewOutcome::Unavailable:
                             main_me.previewItem = nil;
                             if( _status_callback )
                                 _status_callback(is_native_fs
                                                      ? nil
                                                      : NSLocalizedString(@"Preview unavailable for this remote or "
                                                                          @"archive item.",
                                                                          "QuickLook status when VFS preview cannot be "
                                                                          "extracted"));
                             break;
                     }
                   }];
}

@end

@implementation NCPanelQLOverlay {
    NCPanelQLOverlayWrapper *m_QL;
    NCFolderBriefInfoView *m_FolderView;
    NCViewerViewController *m_Viewer;
    __weak NSWindow *m_ViewerResponderWindow;
    NSTextField *m_StatusLabel;
    nc::panel::QuickLookVFSBridge *m_Bridge;
    nc::config::Config *m_Config;
    __weak PanelController *m_OwnerPanel;
    __weak PanelController *m_FolderPanel;
    std::string m_FolderPath;
    VFSHostWeakPtr m_FolderHost;
    unsigned long m_FolderDataGeneration;
    bool m_FolderShowHidden;
    std::string m_ViewerPath;
    VFSHostWeakPtr m_ViewerHost;
    uint32_t m_ViewerUnixFlags;
    bool m_ViewerHasFlags;
    bool m_ViewerOpening;
    bool m_ViewerPendingOpen;
    uint64_t m_ViewerRequest;
    std::chrono::steady_clock::time_point m_LastPreviewActivityTime;
    std::shared_ptr<std::atomic_ullong> m_FolderTicket;
    std::shared_ptr<std::atomic_ullong> m_NativeProbeTicket;
    std::shared_ptr<std::atomic_bool> m_Closed;
    void (^m_OnCloseRequested)();
    void (^m_OnReturnFocusRequested)();
}

@synthesize onCloseRequested = m_OnCloseRequested;
@synthesize onReturnFocusRequested = m_OnReturnFocusRequested;

- (instancetype)initWithFrame:(NSRect)frameRect
                       bridge:(nc::panel::QuickLookVFSBridge &)_vfs_bridge
                       config:(nc::config::Config &)_config
{
    self = [super initWithFrame:frameRect];
    if( self ) {
        m_Bridge = &_vfs_bridge;
        m_Config = &_config;
        m_FolderDataGeneration = 0;
        m_FolderShowHidden = true;
        m_ViewerUnixFlags = 0;
        m_ViewerHasFlags = false;
        m_ViewerOpening = false;
        m_ViewerPendingOpen = false;
        m_ViewerRequest = 0;
        m_LastPreviewActivityTime = {};
        m_FolderTicket = std::make_shared<std::atomic_ullong>(0);
        m_NativeProbeTicket = std::make_shared<std::atomic_ullong>(0);
        m_Closed = std::make_shared<std::atomic_bool>(false);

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

- (id)initWithFrame:(NSRect) [[maybe_unused]] _frame_rect
{
    assert(0);
    return nil;
}

- (void)dealloc
{
    m_Closed->store(true, std::memory_order_release);
    m_FolderTicket->fetch_add(1, std::memory_order_acq_rel);
    m_NativeProbeTicket->fetch_add(1, std::memory_order_acq_rel);
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

- (void)clearViewer
{
    dispatch_assert_main_queue();
    if( m_Viewer == nil )
        return;
    if( NSWindow *const w = m_ViewerResponderWindow; w != nil && w.nextResponder == m_Viewer ) {
        w.nextResponder = m_Viewer.nextResponder;
        m_Viewer.nextResponder = nil;
    }
    m_ViewerResponderWindow = nil;
    [m_Viewer saveFileState];
    [m_Viewer clear];
    [m_Viewer.view removeFromSuperview];
    m_Viewer = nil;
}

- (void)resetViewerState
{
    dispatch_assert_main_queue();
    ++m_ViewerRequest;
    m_ViewerPath.clear();
    m_ViewerHost.reset();
    m_ViewerUnixFlags = 0;
    m_ViewerHasFlags = false;
    m_ViewerPendingOpen = false;
    [self clearViewer];
}

- (void)shutdownPreviewResources
{
    m_Closed->store(true, std::memory_order_release);
    m_FolderTicket->fetch_add(1, std::memory_order_acq_rel);
    m_NativeProbeTicket->fetch_add(1, std::memory_order_acq_rel);
    [self resetViewerState];
    if( PanelController *const panel = m_FolderPanel ) {
        [panel cancelPreviewSizeCalculation];
        m_FolderPanel = nil;
    }
    [m_QL close];
}

- (void)volumeWillUnmount:(NSNotification *)_notification
{
    dispatch_assert_main_queue();
    NSString *const mount_ns = _notification.userInfo[@"path"];
    if( mount_ns == nil )
        return;
    const std::string mount_path = mount_ns.fileSystemRepresentationSafe;
    [m_QL releaseIfUnderMount:mount_path];

    const auto viewer_host = m_ViewerHost.lock();
    if( viewer_host && viewer_host->IsNativeFS() &&
        nc::panel::QuickLookVFSBridge::IsPathUnderMount(m_ViewerPath, mount_path) ) {
        [self resetViewerState];
    }

    const auto folder_host = m_FolderHost.lock();
    if( folder_host && folder_host->IsNativeFS() &&
        nc::panel::QuickLookVFSBridge::IsPathUnderMount(m_FolderPath, mount_path) ) {
        m_FolderTicket->fetch_add(1, std::memory_order_acq_rel);
        m_FolderPath.clear();
        m_FolderHost.reset();
        if( PanelController *const panel = m_FolderPanel )
            [panel cancelPreviewSizeCalculation];
    }
}

- (void)viewDidMoveToSuperview
{
    [super viewDidMoveToSuperview];
    if( self.superview == nil ) {
        [self shutdownPreviewResources];
    }
}

- (void)overlayDidAttachToOwner:(PanelController *)_owner onSide:(NCPanelOverlaySide) [[maybe_unused]] _side
{
    m_OwnerPanel = _owner;
}

- (void)overlayDidChangeOwner:(PanelController *)_new_owner
{
    m_OwnerPanel = _new_owner;
}

- (void)overlayDidDetach
{
    m_OwnerPanel = nil;
    [self shutdownPreviewResources];
}

- (void)teardownOverlay
{
    m_OwnerPanel = nil;
    [self shutdownPreviewResources];
    m_OnCloseRequested = nil;
    m_OnReturnFocusRequested = nil;
}

- (void)ensureQLView
{
    if( m_QL != nil )
        return;

    auto ql = [[NCPanelQLOverlayWrapper alloc] initWithFrame:self.bounds bridge:*m_Bridge config:*m_Config];
    ql.translatesAutoresizingMaskIntoConstraints = false;
    __weak NCPanelQLOverlay *const weak_self = self;
    ql.onAllUnmountClear = ^{
      if( NCPanelQLOverlay *const overlay = weak_self )
          [overlay setStatusMessage:nil];
    };
    [self addSubview:ql positioned:NSWindowBelow relativeTo:m_StatusLabel];

    NSDictionary *views = NSDictionaryOfVariableBindings(ql);
    [self addConstraints:[NSLayoutConstraint constraintsWithVisualFormat:@"|-(==0)-[ql]-(==0)-|"
                                                                 options:0
                                                                 metrics:nil
                                                                   views:views]];
    [self addConstraints:[NSLayoutConstraint constraintsWithVisualFormat:@"V:|-(==0)-[ql]-(==0)-|"
                                                                 options:0
                                                                 metrics:nil
                                                                   views:views]];

    m_QL = ql;
}

- (void)ensureFolderView
{
    if( m_FolderView )
        return;

    auto fv = [[NCFolderBriefInfoView alloc] initWithFrame:self.bounds];
    fv.translatesAutoresizingMaskIntoConstraints = false;
    [self addSubview:fv];

    NSDictionary *views = NSDictionaryOfVariableBindings(fv);
    [self addConstraints:[NSLayoutConstraint constraintsWithVisualFormat:@"|-(==0)-[fv]-(==0)-|"
                                                                 options:0
                                                                 metrics:nil
                                                                   views:views]];
    [self addConstraints:[NSLayoutConstraint constraintsWithVisualFormat:@"V:|-(==0)-[fv]-(==0)-|"
                                                                 options:0
                                                                 metrics:nil
                                                                   views:views]];

    m_FolderView = fv;
}

- (void)setStatusMessage:(NSString *)_message
{
    if( _message.length == 0 ) {
        if( m_StatusLabel )
            m_StatusLabel.hidden = true;
        return;
    }
    if( m_StatusLabel == nil ) {
        m_StatusLabel = [NSTextField labelWithString:@""];
        m_StatusLabel.translatesAutoresizingMaskIntoConstraints = false;
        m_StatusLabel.alignment = NSTextAlignmentCenter;
        m_StatusLabel.textColor = NSColor.secondaryLabelColor;
        m_StatusLabel.lineBreakMode = NSLineBreakByWordWrapping;
        m_StatusLabel.maximumNumberOfLines = 0;
        [self addSubview:m_StatusLabel];
        [NSLayoutConstraint activateConstraints:@[
            [m_StatusLabel.centerXAnchor constraintEqualToAnchor:self.centerXAnchor],
            [m_StatusLabel.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
            [m_StatusLabel.leadingAnchor constraintGreaterThanOrEqualToAnchor:self.leadingAnchor constant:24.],
            [m_StatusLabel.trailingAnchor constraintLessThanOrEqualToAnchor:self.trailingAnchor constant:-24.],
        ]];
    }
    m_StatusLabel.stringValue = _message;
    m_StatusLabel.hidden = false;
}

- (void)showFolderBriefInfoForPath:(const std::string &)_path
                              host:(const VFSHostPtr &)_host
                              name:(const std::string &)_name
                             mtime:(time_t)_mtime
                             btime:(time_t)_btime
                              mode:(mode_t)_mode
                     symlinkTarget:(const std::string &)_symlink_target
                    calculatedSize:(std::optional<uint64_t>)_calculated_size
                   calculatingSize:(bool)_calculating_size
                             panel:(PanelController *)_panel
                   rapidNavigation:(bool)_rapid_navigation
{
    [self resetViewerState];
    [self ensureFolderView];
    [self setStatusMessage:nil];
    if( m_QL != nil ) {
        [m_QL clearPreview];
        m_QL.hidden = true;
    }
    m_FolderView.hidden = false;
    if( PanelController *const prev_panel = m_FolderPanel; prev_panel != nil && prev_panel != _panel )
        [prev_panel cancelPreviewSizeCalculation];
    m_FolderPanel = _panel;

    const unsigned long data_generation = _panel != nil ? _panel.dataGeneration : 0;
    const bool show_hidden = _panel != nil ? _panel.data.HardFiltering().show_hidden : true;
    const bool should_debounce = _rapid_navigation || !m_FolderPath.empty();
    const bool is_new_folder =
        (_path != m_FolderPath || _host != m_FolderHost.lock() || data_generation != m_FolderDataGeneration);

    nc::panel::FolderBriefInfo info;
    info.name = _name;
    info.path = _path;
    info.symlink_target = _symlink_target;
    info.is_native = _host->IsNativeFS();
    info.mtime = _mtime;
    info.btime = _btime;
    info.mode = _mode;
    info.calculated_size = _calculated_size;
    info.calculating_size = _calculating_size;

    [m_FolderView updateWithInfo:info];

    if( !is_new_folder && show_hidden == m_FolderShowHidden )
        return;

    m_FolderPath = _path;
    m_FolderHost = _host;
    m_FolderDataGeneration = data_generation;
    m_FolderShowHidden = show_hidden;
    const uint64_t ticket = m_FolderTicket->fetch_add(1, std::memory_order_acq_rel) + 1;
    [m_FolderView updateWithLoadingContents];

    __weak NCPanelQLOverlay *weak_self = self;
    const auto closed = m_Closed;
    const auto ticket_ref = m_FolderTicket;
    const VFSHostWeakPtr host_weak = _host;
    auto load_contents = [weak_self, closed, ticket_ref, host_weak, path = _path, show_hidden, ticket] {
        const auto is_cancelled = [&] {
            return closed->load(std::memory_order_acquire) || ticket != ticket_ref->load(std::memory_order_acquire);
        };
        if( is_cancelled() )
            return;

        const auto host = host_weak.lock();
        if( !host )
            return;

        auto contents = nc::panel::CollectFolderDirectContents(*host, path, show_hidden, 15, is_cancelled);

        if( is_cancelled() )
            return;

        dispatch_to_main_queue([weak_self, closed, ticket_ref, ticket, contents = std::move(contents)] {
            if( closed->load(std::memory_order_acquire) || ticket != ticket_ref->load(std::memory_order_acquire) )
                return;
            if( NCPanelQLOverlay *const me = weak_self )
                [me->m_FolderView updateWithDirectContents:contents];
        });
    };

    const dispatch_queue_t q = dispatch_get_global_queue(QOS_CLASS_UTILITY, 0);
    if( is_new_folder && should_debounce )
        dispatch_after(g_FolderContentsDebounceDelay, q, std::move(load_contents));
    else
        dispatch_async(q, std::move(load_contents));
}

- (void)showFolderBriefInfoForItem:(const VFSListingItem &)_item
                             panel:(PanelController *)_panel
                   rapidNavigation:(bool)_rapid_navigation
{
    const std::string path = _item.Path();
    const VFSHostPtr &host = _item.Host();
    const unsigned long data_generation = _panel != nil ? _panel.dataGeneration : 0;
    const bool should_debounce = _rapid_navigation || !m_FolderPath.empty();
    const bool is_new_folder =
        (path != m_FolderPath || host != m_FolderHost.lock() || data_generation != m_FolderDataGeneration);

    std::optional<uint64_t> calculated_size;
    if( _panel != nil && &_panel.data.Listing() == _item.Listing().get() ) {
        const auto &vd = _panel.data.VolatileDataAtRawPosition(_item.Index());
        if( vd.is_size_calculated() )
            calculated_size = vd.size;
    }

    if( _panel != nil && is_new_folder )
        [_panel calculateSizeForPreviewedItem:_item debounce:should_debounce force:false];

    const bool calculating_size = _panel != nil && [_panel isCalculatingSizeForItem:_item];
    const std::string symlink_target = _item.HasSymlink() ? std::string{_item.Symlink()} : std::string{};
    [self showFolderBriefInfoForPath:path
                                host:host
                                name:std::string{_item.Filename()}
                               mtime:_item.MTime()
                               btime:_item.BTime()
                                mode:_item.UnixMode()
                       symlinkTarget:symlink_target
                      calculatedSize:calculated_size
                     calculatingSize:calculating_size
                               panel:_panel
                     rapidNavigation:_rapid_navigation];
}

- (void)revealViewerLoadingLabelLater:(uint64_t)_request
{
    __weak NCPanelQLOverlay *const weak_self = self;
    const auto closed = m_Closed;
    dispatch_to_main_queue_after(g_ViewerLoadingLabelDelay, [weak_self, closed, _request] {
        if( closed->load(std::memory_order_acquire) )
            return;
        if( NCPanelQLOverlay *const overlay = weak_self ) {
            if( _request == overlay->m_ViewerRequest && overlay->m_Viewer == nil ) {
                [overlay setStatusMessage:NSLocalizedString(@"Loading…", "Opposite-panel viewer loading state")];
            }
        }
    });
}

- (void)scheduleViewerOpenAfter:(std::chrono::nanoseconds)_delay
{
    dispatch_assert_main_queue();
    if( m_Closed->load(std::memory_order_acquire) || m_ViewerOpening || m_ViewerPath.empty() )
        return;
    const auto host = m_ViewerHost.lock();
    if( !host )
        return;
    if( _delay <= std::chrono::nanoseconds{0} ) {
        [self openRequestedViewerFile];
        return;
    }
    const uint64_t request = m_ViewerRequest;
    __weak NCPanelQLOverlay *const weak_self = self;
    const auto closed = m_Closed;
    dispatch_to_main_queue_after(_delay, [weak_self, closed, request] {
        if( closed->load(std::memory_order_acquire) )
            return;
        if( NCPanelQLOverlay *const overlay = weak_self ) {
            if( request == overlay->m_ViewerRequest && !overlay->m_ViewerOpening )
                [overlay openRequestedViewerFile];
        }
    });
}

- (void)openRequestedViewerFile
{
    dispatch_assert_main_queue();
    const auto host = m_ViewerHost.lock();
    if( !host || m_ViewerPath.empty() || m_Closed->load(std::memory_order_acquire) )
        return;

    m_ViewerOpening = true;
    m_ViewerPendingOpen = false;
    const uint64_t request = m_ViewerRequest;
    const std::string path = m_ViewerPath;
    const bool has_flags = m_ViewerHasFlags;
    const uint32_t unix_flags = m_ViewerUnixFlags;
    const bool is_native = host->IsNativeFS();

    NCViewerViewController *viewer = [NCAppDelegate.me makeViewerController];
    [viewer setFile:path at:host];

    __weak NCPanelQLOverlay *const weak_self = self;
    const auto closed = m_Closed;
    dispatch_to_background([viewer, weak_self, closed, request, path, has_flags, unix_flags, is_native]() mutable {
        bool dataless = false;
        if( is_native ) {
            uint32_t flags = unix_flags;
            if( !has_flags ) {
                struct stat st{};
                if( ::lstat(path.c_str(), &st) == 0 )
                    flags = st.st_flags;
            }
            dataless = (flags & SF_DATALESS) != 0;
        }

        const bool opened =
            (!dataless && !closed->load(std::memory_order_acquire)) ? [viewer performBackgroundOpening] : false;

        // Always release or commit NCViewerViewController on the main queue.
        dispatch_to_main_queue([viewer = std::exchange(viewer, nil), weak_self, closed, request, dataless, opened] {
            if( closed->load(std::memory_order_acquire) ) {
                [viewer clear];
                return;
            }
            NCPanelQLOverlay *const overlay = weak_self;
            if( overlay == nil ) {
                [viewer clear];
                return;
            }
            [overlay finishOpeningViewer:viewer request:request dataless:dataless opened:opened];
        });
    });
}

- (void)finishOpeningViewer:(NCViewerViewController *)_viewer
                    request:(uint64_t)_request
                   dataless:(bool)_dataless
                     opened:(bool)_opened
{
    dispatch_assert_main_queue();
    m_ViewerOpening = false;
    if( _request != m_ViewerRequest || m_Closed->load(std::memory_order_acquire) ) {
        [_viewer clear];
        if( !m_Closed->load(std::memory_order_acquire) && m_ViewerPendingOpen && !m_ViewerPath.empty() &&
            !m_ViewerHost.expired() ) {
            [self scheduleViewerOpenAfter:std::chrono::nanoseconds{0}];
        }
        return;
    }

    if( _dataless ) {
        [_viewer clear];
        [self setStatusMessage:NSLocalizedString(@"Cloud-only file (not downloaded locally).",
                                                 "QuickLook status for dataless cloud file")];
        return;
    }

    if( !_opened ) {
        [_viewer clear];
        [self setStatusMessage:NSLocalizedString(@"Could not open this file.", "Opposite-panel viewer open error")];
        return;
    }

    [self clearViewer];
    m_Viewer = _viewer;
    NCViewerView *const view = [NCAppDelegate.me makeViewerWithFrame:self.bounds];
    if( m_Bridge != nullptr )
        view.previewCache = m_Bridge->SharedCache();
    view.translatesAutoresizingMaskIntoConstraints = false;
    [self addSubview:view];
    [NSLayoutConstraint activateConstraints:@[
        [view.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
        [view.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
        [view.topAnchor constraintEqualToAnchor:self.topAnchor],
        [view.bottomAnchor constraintEqualToAnchor:self.bottomAnchor],
    ]];
    m_Viewer.view = view;
    if( m_OnCloseRequested != nil ) {
        if( NSWindow *const w = self.window ) {
            // Dedicated floating preview window: let ViewerViewController recognize window first responder in Preview
            // mode when QLPreviewView declines focus, matching dedicated viewer hosts.
            m_ViewerResponderWindow = w;
            m_Viewer.nextResponder = w.nextResponder;
            w.nextResponder = m_Viewer;
        }
    }
    [self setStatusMessage:nil];
    [m_Viewer show];
}

- (void)showViewerForPath:(const std::string &)_path
                     host:(const VFSHostPtr &)_host
                unixFlags:(uint32_t)_unix_flags
                 hasFlags:(bool)_has_flags
                 debounce:(bool)_debounce
{
    dispatch_assert_main_queue();
    if( _path == m_ViewerPath && _host == m_ViewerHost.lock() && _has_flags == m_ViewerHasFlags &&
        (!_has_flags || _unix_flags == m_ViewerUnixFlags) )
        return;

    m_FolderTicket->fetch_add(1, std::memory_order_acq_rel);
    m_FolderPath.clear();
    m_FolderHost.reset();
    if( m_FolderView != nil )
        m_FolderView.hidden = true;
    if( m_QL != nil ) {
        [m_QL clearPreview];
        m_QL.hidden = true;
    }

    [self clearViewer];
    m_ViewerPath = _path;
    m_ViewerHost = _host;
    m_ViewerUnixFlags = _unix_flags;
    m_ViewerHasFlags = _has_flags;
    ++m_ViewerRequest;
    [self setStatusMessage:nil];

    if( _host->IsNativeFS() && _has_flags && (_unix_flags & SF_DATALESS) != 0 ) {
        m_ViewerPendingOpen = false;
        [self setStatusMessage:NSLocalizedString(@"Cloud-only file (not downloaded locally).",
                                                 "QuickLook status for dataless cloud file")];
        return;
    }

    m_ViewerPendingOpen = true;
    [self revealViewerLoadingLabelLater:m_ViewerRequest];

    NSEvent *const event = NSApp.currentEvent;
    const bool key_repeat = event != nil && event.type == NSEventTypeKeyDown && event.isARepeat;
    std::chrono::nanoseconds delay{0};
    if( !_host->IsNativeFS() )
        delay = g_Delay;
    else if( key_repeat || _debounce )
        delay = g_NativeDebounceDelay;
    [self scheduleViewerOpenAfter:delay];
}

- (void)showStatusMessage:(nullable NSString *)_message
{
    dispatch_assert_main_queue();
    if( m_Closed->load(std::memory_order_acquire) )
        return;
    m_NativeProbeTicket->fetch_add(1, std::memory_order_acq_rel);
    m_FolderTicket->fetch_add(1, std::memory_order_acq_rel);
    m_FolderPath.clear();
    m_FolderHost.reset();
    if( PanelController *const panel = m_FolderPanel ) {
        [panel cancelPreviewSizeCalculation];
        m_FolderPanel = nil;
    }
    [self resetViewerState];
    if( m_QL != nil ) {
        [m_QL clearPreview];
        m_QL.hidden = true;
    }
    if( m_FolderView != nil )
        m_FolderView.hidden = true;
    [self setStatusMessage:_message];
}

- (void)presentResolvedPath:(const std::string &)_path
                       host:(const VFSHostPtr &)_host
                  unixFlags:(uint32_t)_unix_flags
                   hasFlags:(bool)_has_flags
              useQLDirectly:(bool)_use_ql_directly
           rapidNativeScrub:(bool)_rapid_native_scrub
{
    dispatch_assert_main_queue();
    if( !_use_ql_directly ) {
        [self showViewerForPath:_path
                           host:_host
                      unixFlags:_unix_flags
                       hasFlags:_has_flags
                       debounce:_rapid_native_scrub];
        return;
    }

    [self resetViewerState];
    m_FolderTicket->fetch_add(1, std::memory_order_acq_rel);
    m_FolderPath.clear();
    m_FolderHost.reset();
    if( m_FolderView )
        m_FolderView.hidden = true;
    [self ensureQLView];
    m_QL.hidden = false;
    __weak NCPanelQLOverlay *const weak_overlay = self;
    [m_QL previewItem:_path
                    at:_host
             unixFlags:_unix_flags
              hasFlags:_has_flags
              debounce:_rapid_native_scrub
        statusCallback:^(NSString *_status) {
          if( NCPanelQLOverlay *const overlay = weak_overlay )
              [overlay setStatusMessage:_status];
        }];
}

- (void)previewVFSItem:(const nc::vfs::VFSPath &)_path forPanel:(PanelController *)_panel
{
    dispatch_assert_main_queue();

    if( m_Closed->load(std::memory_order_acquire) )
        return;

    const uint64_t probe_ticket = m_NativeProbeTicket->fetch_add(1, std::memory_order_acq_rel) + 1;

    if( !_path ) {
        m_FolderTicket->fetch_add(1, std::memory_order_acq_rel);
        m_FolderPath.clear();
        m_FolderHost.reset();
        [self resetViewerState];
        if( m_QL != nil )
            [m_QL clearPreview];
        if( PanelController *const prev_panel = m_FolderPanel ) {
            [prev_panel cancelPreviewSizeCalculation];
            m_FolderPanel = nil;
        }
        if( _panel != nil )
            [_panel cancelPreviewSizeCalculation];
        if( m_FolderView )
            m_FolderView.hidden = true;
        [self setStatusMessage:nil];
        return;
    }

    const auto now = std::chrono::steady_clock::now();
    const auto elapsed = now - m_LastPreviewActivityTime;
    const bool rapid_navigation = elapsed < g_RapidNavigationWindow;
    const bool rapid_native_scrub = elapsed < g_RapidNativeScrubWindow;
    m_LastPreviewActivityTime = now;

    uint32_t unix_flags = 0;
    bool has_flags = false;
    bool use_ql_directly = false;
    if( _panel != nil ) {
        const auto item = _panel.view.item;
        if( item && item.Host() == _path.Host() && item.Path() == _path.Path() ) {
            unix_flags = item.UnixFlags();
            has_flags = true;
            if( item.IsDir() ) {
                if( !item.IsDotDot() ) {
                    const bool is_package = nc::panel::QuickLookVFSBridge::IsDirectoryPackage(item);
                    if( nc::panel::ShouldShowFolderBriefInfo(item, is_package) ) {
                        [self showFolderBriefInfoForItem:item panel:_panel rapidNavigation:rapid_navigation];
                        return;
                    }
                    // Directory packages (.app, .rtfd, .pages, etc.) cannot be opened as regular VFS files;
                    // hand them directly to system QuickLook.
                    use_ql_directly = true;
                }
                else {
                    use_ql_directly = true;
                }
            }
        }
        [_panel cancelPreviewSizeCalculation];
    }
    else if( _path.Host() && _path.Host()->IsNativeFS() ) {
        if( PanelController *const prev_panel = m_FolderPanel ) {
            [prev_panel cancelPreviewSizeCalculation];
            m_FolderPanel = nil;
        }
        __weak NCPanelQLOverlay *const weak_self = self;
        const auto closed = m_Closed;
        const auto ticket_ref = m_NativeProbeTicket;
        const VFSHostWeakPtr host_weak = _path.Host();
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0),
                       [weak_self,
                        closed,
                        ticket_ref,
                        probe_ticket,
                        host_weak,
                        path = _path.Path(),
                        rapid_navigation,
                        rapid_native_scrub] {
                           const auto is_cancelled = [&] {
                               return closed->load(std::memory_order_acquire) ||
                                      probe_ticket != ticket_ref->load(std::memory_order_acquire);
                           };
                           if( is_cancelled() )
                               return;

                           struct NativeProbeResult {
                               uint32_t unix_flags = 0;
                               bool has_flags = false;
                               bool use_ql_directly = false;
                               bool show_folder_brief = false;
                               std::string folder_path;
                               std::string folder_name;
                               time_t folder_mtime = 0;
                               time_t folder_btime = 0;
                               mode_t folder_mode = 0;
                               std::string folder_symlink_target;
                           };

                           NativeProbeResult result;
                           {
                               const auto host = host_weak.lock();
                               if( !host )
                                   return;

                               auto listing = host->FetchSingleItemListing(path, 0, is_cancelled);
                               if( is_cancelled() )
                                   return;

                               if( listing ) {
                                   const auto item = (*listing)->Item(0);
                                   result.unix_flags = item.UnixFlags();
                                   result.has_flags = true;
                                   if( item.IsDir() ) {
                                       const bool is_package = nc::panel::QuickLookVFSBridge::IsDirectoryPackage(item);
                                       if( nc::panel::ShouldShowFolderBriefInfo(item, is_package) ) {
                                           result.show_folder_brief = true;
                                           result.folder_path = item.Path();
                                           result.folder_name = item.Filename();
                                           result.folder_mtime = item.MTime();
                                           result.folder_btime = item.BTime();
                                           result.folder_mode = item.UnixMode();
                                           if( item.HasSymlink() )
                                               result.folder_symlink_target = std::string{item.Symlink()};
                                       }
                                       else {
                                           result.use_ql_directly = true;
                                       }
                                   }
                               }
                               else if( path == "/" ) {
                                   struct stat root_st{};
                                   if( ::stat("/", &root_st) == 0 && S_ISDIR(root_st.st_mode) ) {
                                       result.show_folder_brief = true;
                                       result.folder_path = "/";
                                       result.folder_name = "/";
                                       result.folder_mtime = root_st.st_mtimespec.tv_sec;
                                       result.folder_btime = root_st.st_birthtimespec.tv_sec;
                                       result.folder_mode = root_st.st_mode;
                                   }
                               }
                           }

                           if( is_cancelled() )
                               return;

                           dispatch_to_main_queue([weak_self,
                                                   closed,
                                                   ticket_ref,
                                                   probe_ticket,
                                                   host_weak,
                                                   path,
                                                   result = std::move(result),
                                                   rapid_navigation,
                                                   rapid_native_scrub] {
                               if( closed->load(std::memory_order_acquire) ||
                                   probe_ticket != ticket_ref->load(std::memory_order_acquire) )
                                   return;
                               NCPanelQLOverlay *const overlay = weak_self;
                               if( overlay == nil )
                                   return;
                               const auto host = host_weak.lock();
                               if( !host )
                                   return;

                               if( result.show_folder_brief ) {
                                   [overlay showFolderBriefInfoForPath:result.folder_path
                                                                  host:host
                                                                  name:result.folder_name
                                                                 mtime:result.folder_mtime
                                                                 btime:result.folder_btime
                                                                  mode:result.folder_mode
                                                         symlinkTarget:result.folder_symlink_target
                                                        calculatedSize:std::nullopt
                                                       calculatingSize:false
                                                                 panel:nil
                                                       rapidNavigation:rapid_navigation];
                                   return;
                               }

                               [overlay presentResolvedPath:path
                                                       host:host
                                                  unixFlags:result.unix_flags
                                                   hasFlags:result.has_flags
                                              useQLDirectly:result.use_ql_directly
                                           rapidNativeScrub:rapid_native_scrub];
                           });
                       });
        return;
    }

    [self presentResolvedPath:_path.Path()
                         host:_path.Host()
                    unixFlags:unix_flags
                     hasFlags:has_flags
                useQLDirectly:use_ql_directly
             rapidNativeScrub:rapid_native_scrub];
}

- (BOOL)acceptsFirstResponder
{
    return false;
}

- (BOOL)isOpaque
{
    return true;
}

- (void)drawRect:(NSRect)dirtyRect
{
    if( const auto theme = nc::CurrentTheme() ) {
        [theme->ViewerBackgroundColor() set];
        NSRectFill(dirtyRect);
    }
}

- (void)keyDown:(NSEvent *)_event
{
    if( _event.keyCode == 48 && (_event.modifierFlags & NSEventModifierFlagDeviceIndependentFlagsMask) == 0 ) {
        // Tab returns focus to the owner file panel when focus is inside the Viewer.
        if( m_OnReturnFocusRequested != nil ) {
            m_OnReturnFocusRequested();
            return;
        }
        if( PanelController *const owner = m_OwnerPanel ) {
            [owner.state switchFocusBetweenOppositeOverlayAndPanel];
            return;
        }
    }
    if( _event.keyCode == 53 ) {
        [self cancelOperation:self];
        return;
    }
    [super keyDown:_event];
}

- (void)closePreview
{
    if( m_OnCloseRequested != nil ) {
        m_OnCloseRequested();
        return;
    }
    if( PanelController *const owner = m_OwnerPanel ) {
        MainWindowFilePanelState *const state = owner.state;
        [state closeAttachedUI:owner];
        [state ActivatePanelByController:owner];
    }
}

- (void)cancelOperation:(id) [[maybe_unused]] _sender
{
    if( m_Viewer != nil && [m_Viewer dismissSearchViewIfVisible] )
        return;
    [self closePreview];
}

- (IBAction)OnFileViewCommand:(id) [[maybe_unused]] _sender
{
    [self closePreview];
}

- (IBAction)onMainMenuPerformFindAction:(id)_sender
{
    if( m_Viewer != nil && m_Viewer.view != nil && m_Viewer.view.mode != nc::viewer::ViewMode::Preview )
        [m_Viewer onMainMenuPerformFindAction:_sender];
}

- (IBAction)onMainMenuPerformFindNextAction:(id)_sender
{
    if( m_Viewer != nil && m_Viewer.view != nil && m_Viewer.view.mode != nc::viewer::ViewMode::Preview )
        [m_Viewer onMainMenuPerformFindNextAction:_sender];
}

- (IBAction)onMainMenuPerformFindPreviousAction:(id)_sender
{
    if( m_Viewer != nil && m_Viewer.view != nil && m_Viewer.view.mode != nc::viewer::ViewMode::Preview )
        [m_Viewer onMainMenuPerformFindPreviousAction:_sender];
}

- (BOOL)validateMenuItem:(NSMenuItem *)_item
{
    if( _item.action == @selector(onMainMenuPerformFindAction:) ||
        _item.action == @selector(onMainMenuPerformFindNextAction:) ||
        _item.action == @selector(onMainMenuPerformFindPreviousAction:) ) {
        return m_Viewer != nil && m_Viewer.isOpened && m_Viewer.view != nil &&
               m_Viewer.view.mode != nc::viewer::ViewMode::Preview;
    }
    if( _item.action == @selector(OnFileViewCommand:) ) {
        return true;
    }
    return true;
}

- (NSString *)overlayIdentifier
{
    return NCPanelOverlayIdentifierQuickLook;
}

- (NSView *)overlayView
{
    return self;
}

- (bool)overlayAcceptsFocus
{
    return m_Viewer != nil && m_Viewer.view != nil;
}

- (void)focusOverlay
{
    if( m_Viewer != nil && m_Viewer.view != nil ) {
        NSResponder *const target = m_Viewer.view.keyboardResponder ?: m_Viewer.view;
        [self.window makeFirstResponder:target];
    }
}

- (NCPanelOverlayTabSwitchPolicy)overlayTabSwitchPolicy
{
    return NCPanelOverlayTabSwitchDismiss;
}

- (bool)overlayProtectsSlotFromTransientOverlays
{
    return false;
}

@end
