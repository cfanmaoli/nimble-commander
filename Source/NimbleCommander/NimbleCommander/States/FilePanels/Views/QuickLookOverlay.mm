// Copyright (C) 2013-2022 Michael Kazakov. Subject to GNU General Public License version 3.
#include "QuickLookOverlay.h"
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
#include <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#include <Utility/NativeFSManager.h>
#include <Utility/SystemInformation.h>
#include <Base/dispatch_cpp.h>
#include <Utility/StringExtras.h>
#include <Utility/ExtensionLowercaseComparison.h>
#include <Utility/PathManip.h>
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

static dispatch_queue_t QuickLookVFSSerialQueue() noexcept
{
    static dispatch_queue_t q =
        dispatch_queue_create("com.magnumbytes.NimbleCommander.QuickLookVFS", DISPATCH_QUEUE_SERIAL);
    return q;
}

static bool IsOverlayPathUnderMount(std::string_view _path, std::string_view _mount) noexcept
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

static bool IsDirectoryPackageFast(const VFSListingItem &_item) noexcept
{
    if( !_item || !_item.IsDir() || _item.IsDotDot() || !_item.HasExtension() )
        return false;
    NSString *const ext = [NSString stringWithUTF8StdString:std::string{_item.Extension()}];
    if( ext.length == 0 )
        return false;
    UTType *const ut_type = [UTType typeWithFilenameExtension:ext];
    if( ut_type == nil )
        return false;
    return [ut_type conformsToType:UTTypePackage] || [ut_type conformsToType:UTTypeBundle];
}

// static NSImage *CaptureViewHierarcy(NSView *_view)
//{
//    if( _view.superview == nil )
//        return nil;
//    NSWindow *window = _view.window;
//    if( window == nil )
//        return nil;
//    NSScreen *screen = window.screen;
//    if( screen == nil )
//        return nil;
//
//    auto wnd_rc = [_view convertRect:_view.bounds toView:nil];
//    auto scr_rc = [_view.window convertRectToScreen:wnd_rc];
//    scr_rc.origin.y = screen.frame.size.height - scr_rc.origin.y - scr_rc.size.height;
//    auto win_num = static_cast<CGWindowID>(_view.window.windowNumber);
//    CGImageRef img =  CGWindowListCreateImage(scr_rc,
//                                       kCGWindowListOptionIncludingWindow,
//                                       win_num,
//                                       0);
//    NSImage *ns_img = [[NSImage alloc] initWithCGImage:img size:NSZeroSize];
//    return ns_img;
//};

@interface NCPanelQLOverlayWrapper : QLPreviewView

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
    std::string m_CurrentPath;
    std::filesystem::path m_PinnedVFSPath;
    VFSHostWeakPtr m_CurrentHost;
    uint32_t m_CurrentUnixFlags;
    bool m_CurrentHasFlags;
    std::shared_ptr<std::atomic_bool> m_Closed;
    std::shared_ptr<std::atomic_ullong> m_CurrentTicket;
    nc::panel::QuickLookVFSBridge *m_Bridge;
    // It's a workaround for the macOS bug reported in FB9809109/FB5352643.
    bool m_Hazard;
    std::optional<nc::utility::ExtensionsLowercaseList> m_HazardousExtsList;
}

- (id)initWithFrame:(NSRect)frameRect
             bridge:(nc::panel::QuickLookVFSBridge &)_vfs_bridge
             config:(nc::config::Config &)_config
{
    self = [super initWithFrame:frameRect style:QLPreviewViewStyleNormal];
    if( self ) {
        m_Bridge = &_vfs_bridge;
        m_CurrentUnixFlags = 0;
        m_CurrentHasFlags = false;
        m_Closed = std::make_shared<std::atomic_bool>(false);
        m_Hazard = false;
        m_CurrentTicket = std::make_shared<std::atomic_ullong>(0);
        self.shouldCloseWithWindow = false;

        auto hazard_list = _config.GetString(g_HazardousExtensionsList);
        if( hazard_list != "*" ) {
            m_HazardousExtsList.emplace(hazard_list);
        }
    }
    return self;
}

- (BOOL)acceptsFirstResponder
{
    return false;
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
    if( !next_path.empty() && m_Bridge != nullptr )
        m_Bridge->PinPath(next_path);
    if( !m_PinnedVFSPath.empty() && m_Bridge != nullptr )
        m_Bridge->UnpinPath(m_PinnedVFSPath);
    m_PinnedVFSPath = std::move(next_path);
}

- (void)close
{
    if( m_Closed->exchange(true, std::memory_order_acq_rel) )
        return;
    m_CurrentTicket->fetch_add(1, std::memory_order_acq_rel);
    self.previewItem = nil;
    [self updatePinnedVFSURL:nil];
    [super close];
}

- (void)clearPreview
{
    dispatch_assert_main_queue();
    m_CurrentTicket->fetch_add(1, std::memory_order_acq_rel);
    m_CurrentPath.clear();
    m_CurrentHost.reset();
    m_CurrentUnixFlags = 0;
    m_CurrentHasFlags = false;
    m_Hazard = false;
    if( !m_Closed->load(std::memory_order_acquire) )
        self.previewItem = nil;
    [self updatePinnedVFSURL:nil];
}

- (void)releaseIfUnderMount:(std::string_view)_mount_path
{
    dispatch_assert_main_queue();
    // The item still on screen can differ from the latest (debounced, still pending) request.
    if( NSURL *const shown = nc::objc_cast<NSURL>(self.previewItem); shown != nil && shown.isFileURL ) {
        if( const char *const shown_path = shown.fileSystemRepresentation;
            shown_path != nullptr && IsOverlayPathUnderMount(shown_path, _mount_path) ) {
            self.previewItem = nil;
            m_Hazard = false;
        }
    }
    const auto host = m_CurrentHost.lock();
    if( !host || !host->IsNativeFS() )
        return;
    if( IsOverlayPathUnderMount(m_CurrentPath, _mount_path) ) {
        [self clearPreview];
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

    if( m_Closed->load(std::memory_order_acquire) )
        return;

    if( !_host || _path.empty() ) {
        [self clearPreview];
        return;
    }

    if( _path == m_CurrentPath && _host == m_CurrentHost.lock() && _has_flags == m_CurrentHasFlags &&
        (!_has_flags || _unix_flags == m_CurrentUnixFlags) )
        return;

    if( m_Hazard ) {
        self.previewItem = nil;
        m_Hazard = false;
    }

    m_CurrentPath = _path;
    m_CurrentHost = _host;
    m_CurrentUnixFlags = _unix_flags;
    m_CurrentHasFlags = _has_flags;
    const uint64_t ticket =
        m_CurrentTicket->fetch_add(1, std::memory_order_acq_rel) + 1; // Discard any previous request

    if( _host->IsNativeFS() )
        [self doNativeNative:_path
                      ticket:ticket
                   unixFlags:_unix_flags
                    hasFlags:_has_flags
                    debounce:_debounce
              statusCallback:_status_callback];
    else
        [self doVFSPreview:_path host:_host ticket:ticket statusCallback:_status_callback];
}

- (void)commitNativeURL:(NSURL *)_url forPath:(const std::filesystem::path &)_path isVFS:(bool)_is_vfs
{
    dispatch_assert_main_queue();
    if( m_Closed->load(std::memory_order_acquire) )
        return;
    [self updatePinnedVFSURL:_is_vfs ? _url : nil];
    self.previewItem = _url;
    if( _url != nil && [self isHazardousPath:_path] ) {
        m_Hazard = true;
    }
}

- (void)doNativeNative:(const std::filesystem::path &)_path
                ticket:(uint64_t)_ticket
             unixFlags:(uint32_t)_unix_flags
              hasFlags:(bool)_has_flags
              debounce:(bool)_debounce
        statusCallback:(void (^)(NSString *))_status_callback
{
    if( _has_flags && (_unix_flags & SF_DATALESS) != 0 ) {
        [self commitNativeURL:nil forPath:_path isVFS:false];
        if( _status_callback )
            _status_callback(NSLocalizedString(@"Cloud-only file (not downloaded locally).",
                                               "QuickLook status for dataless cloud file"));
        return;
    }

    if( !_debounce && _has_flags ) {
        if( _status_callback )
            _status_callback(nil);
        if( const auto path = [NSString stringWithUTF8StdString:_path] ) {
            [self commitNativeURL:[NSURL fileURLWithPath:path] forPath:_path isVFS:false];
        }
        return;
    }

    __weak NCPanelQLOverlayWrapper *const weak_self = self;
    const auto closed = m_Closed;
    const auto ticket_ref = m_CurrentTicket;
    auto check_and_commit = [weak_self, closed, ticket_ref, _path, _ticket, _has_flags, _unix_flags, _status_callback] {
        if( closed->load(std::memory_order_acquire) || _ticket != ticket_ref->load(std::memory_order_acquire) )
            return;

        uint32_t flags = _unix_flags;
        if( !_has_flags ) {
            struct stat st{};
            if( ::lstat(_path.c_str(), &st) == 0 )
                flags = st.st_flags;
        }
        const bool dataless = (flags & SF_DATALESS) != 0;
        dispatch_to_main_queue([weak_self, closed, ticket_ref, _path, _ticket, dataless, _status_callback] {
            if( closed->load(std::memory_order_acquire) || _ticket != ticket_ref->load(std::memory_order_acquire) )
                return;
            NCPanelQLOverlayWrapper *const main_me = weak_self;
            if( main_me == nil )
                return;
            if( dataless ) {
                [main_me commitNativeURL:nil forPath:_path isVFS:false];
                if( _status_callback )
                    _status_callback(NSLocalizedString(@"Cloud-only file (not downloaded locally).",
                                                       "QuickLook status for dataless cloud file"));
                return;
            }
            if( _status_callback )
                _status_callback(nil);
            if( const auto ns_path = [NSString stringWithUTF8StdString:_path] ) {
                [main_me commitNativeURL:[NSURL fileURLWithPath:ns_path] forPath:_path isVFS:false];
            }
        });
    };

    const auto q = dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0);
    if( _debounce )
        dispatch_after(g_NativeDebounceDelay, q, std::move(check_and_commit));
    else
        dispatch_async(q, std::move(check_and_commit));
}

- (void)doVFSPreview:(const std::filesystem::path &)_path
                host:(const VFSHostPtr &)_host
              ticket:(uint64_t)_ticket
      statusCallback:(void (^)(NSString *))_status_callback
{
    __weak NCPanelQLOverlayWrapper *const weak_self = self;
    const auto closed = m_Closed;
    const auto ticket_ref = m_CurrentTicket;
    nc::panel::QuickLookVFSBridge *const bridge = m_Bridge;
    // Debounce expensive VFS extractions (130 ms) and serialize them on a single-flight queue so rapid
    // scrubbing never spawns competing archive/SFTP extractions.
    dispatch_after(
        g_Delay,
        QuickLookVFSSerialQueue(),
        [weak_self, closed, ticket_ref, bridge, _path, _host, _ticket, _status_callback] {
            const auto is_cancelled = [&] {
                return closed->load(std::memory_order_acquire) ||
                       _ticket != ticket_ref->load(std::memory_order_acquire);
            };
            if( is_cancelled() )
                return;

            NSURL *const url = bridge->FetchItem(_path, *_host, is_cancelled);

            if( is_cancelled() )
                return;

            dispatch_to_main_queue([weak_self, closed, ticket_ref, _path, _ticket, url, _status_callback] {
                if( closed->load(std::memory_order_acquire) || _ticket != ticket_ref->load(std::memory_order_acquire) )
                    return;
                NCPanelQLOverlayWrapper *const main_me = weak_self;
                if( main_me == nil )
                    return;
                [main_me commitNativeURL:url forPath:_path isVFS:true];
                if( _status_callback ) {
                    _status_callback(url == nil
                                         ? NSLocalizedString(@"Preview unavailable for this remote or archive item.",
                                                             "QuickLook status when VFS preview cannot be extracted")
                                         : nil);
                }
            });
        });
}

- (bool)isHazardousPath:(const std::filesystem::path &)_path
{
    if( m_HazardousExtsList == std::nullopt )
        return true;
    return m_HazardousExtsList->contains(nc::utility::PathManip::Extension(_path.native()));
}

@end

@interface NCPanelQLOverlay () <NSMenuItemValidation>
@end

@implementation NCPanelQLOverlay {
    NCPanelQLOverlayWrapper *m_QL;
    NCFolderBriefInfoView *m_FolderView;
    NCViewerViewController *m_Viewer;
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
    std::shared_ptr<std::atomic_bool> m_Closed;
}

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
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

- (void)clearViewer
{
    dispatch_assert_main_queue();
    if( m_Viewer == nil )
        return;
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
    if( viewer_host && viewer_host->IsNativeFS() && IsOverlayPathUnderMount(m_ViewerPath, mount_path) ) {
        [self resetViewerState];
    }

    const auto folder_host = m_FolderHost.lock();
    if( folder_host && folder_host->IsNativeFS() && IsOverlayPathUnderMount(m_FolderPath, mount_path) ) {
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
}

- (void)ensureQLView
{
    if( m_QL != nil )
        return;

    auto ql = [[NCPanelQLOverlayWrapper alloc] initWithFrame:self.bounds bridge:*m_Bridge config:*m_Config];
    ql.translatesAutoresizingMaskIntoConstraints = false;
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

- (void)showFolderBriefInfoForItem:(const VFSListingItem &)_item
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
    m_FolderPanel = _panel;

    const std::string path = _item.Path();
    const VFSHostPtr &host = _item.Host();
    const unsigned long data_generation = _panel.dataGeneration;
    const bool show_hidden = _panel.data.HardFiltering().show_hidden;
    const bool should_debounce = _rapid_navigation || !m_FolderPath.empty();
    const bool is_new_folder =
        (path != m_FolderPath || host != m_FolderHost.lock() || data_generation != m_FolderDataGeneration);

    std::optional<uint64_t> calculated_size;
    if( &_panel.data.Listing() == _item.Listing().get() ) {
        const auto &vd = _panel.data.VolatileDataAtRawPosition(_item.Index());
        if( vd.is_size_calculated() )
            calculated_size = vd.size;
    }

    if( is_new_folder )
        [_panel calculateSizeForPreviewedItem:_item debounce:should_debounce force:false];

    nc::panel::FolderBriefInfo info;
    info.name = _item.Filename();
    info.path = path;
    if( _item.HasSymlink() )
        info.symlink_target = _item.Symlink();
    info.is_native = host->IsNativeFS();
    info.mtime = _item.MTime();
    info.btime = _item.BTime();
    info.mode = _item.UnixMode();
    info.calculated_size = calculated_size;
    info.calculating_size = [_panel isCalculatingSizeForItem:_item];

    [m_FolderView updateWithInfo:info];

    if( !is_new_folder && show_hidden == m_FolderShowHidden )
        return;

    m_FolderPath = path;
    m_FolderHost = host;
    m_FolderDataGeneration = data_generation;
    m_FolderShowHidden = show_hidden;
    const uint64_t ticket = m_FolderTicket->fetch_add(1, std::memory_order_acq_rel) + 1;
    [m_FolderView updateWithLoadingContents];

    __weak NCPanelQLOverlay *weak_self = self;
    const auto closed = m_Closed;
    const auto ticket_ref = m_FolderTicket;
    auto load_contents = [weak_self, closed, ticket_ref, host, path, show_hidden, ticket] {
        const auto is_cancelled = [&] {
            return closed->load(std::memory_order_acquire) || ticket != ticket_ref->load(std::memory_order_acquire);
        };
        if( is_cancelled() )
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
    view.translatesAutoresizingMaskIntoConstraints = false;
    [self addSubview:view];
    [NSLayoutConstraint activateConstraints:@[
        [view.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
        [view.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
        [view.topAnchor constraintEqualToAnchor:self.topAnchor],
        [view.bottomAnchor constraintEqualToAnchor:self.bottomAnchor],
    ]];
    m_Viewer.view = view;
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

- (void)previewVFSItem:(const nc::vfs::VFSPath &)_path forPanel:(PanelController *)_panel
{
    dispatch_assert_main_queue();

    if( m_Closed->load(std::memory_order_acquire) )
        return;

    if( !_path ) {
        m_FolderTicket->fetch_add(1, std::memory_order_acq_rel);
        m_FolderPath.clear();
        m_FolderHost.reset();
        [self resetViewerState];
        if( m_QL != nil )
            [m_QL clearPreview];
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
                    const bool is_package = IsDirectoryPackageFast(item);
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

    if( !use_ql_directly ) {
        [self showViewerForPath:_path.Path()
                           host:_path.Host()
                      unixFlags:unix_flags
                       hasFlags:has_flags
                       debounce:rapid_native_scrub];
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
    [m_QL previewItem:_path.Path()
                    at:_path.Host()
             unixFlags:unix_flags
              hasFlags:has_flags
              debounce:rapid_native_scrub
        statusCallback:^(NSString *_status) {
          if( NCPanelQLOverlay *const overlay = weak_overlay )
              [overlay setStatusMessage:_status];
        }];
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
    [nc::CurrentTheme().ViewerBackgroundColor() set];
    NSRectFill(dirtyRect);
}

- (void)keyDown:(NSEvent *)_event
{
    if( _event.keyCode == 48 && (_event.modifierFlags & NSEventModifierFlagDeviceIndependentFlagsMask) == 0 ) {
        // Tab returns focus to the owner file panel when focus is inside the opposite-panel Viewer.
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

- (void)cancelOperation:(id) [[maybe_unused]] _sender
{
    if( m_Viewer != nil && m_Viewer.view != nil && !m_Viewer.view.searchView.hidden ) {
        m_Viewer.view.searchView.hidden = true;
        [self.window makeFirstResponder:m_Viewer.view.keyboardResponder];
        return;
    }
    if( PanelController *const owner = m_OwnerPanel ) {
        MainWindowFilePanelState *const state = owner.state;
        [state closeAttachedUI:owner];
        [state ActivatePanelByController:owner];
    }
}

- (IBAction)onMainMenuPerformFindAction:(id)_sender
{
    if( m_Viewer != nil )
        [m_Viewer onMainMenuPerformFindAction:_sender];
}

- (IBAction)onMainMenuPerformFindNextAction:(id)_sender
{
    if( m_Viewer != nil )
        [m_Viewer onMainMenuPerformFindNextAction:_sender];
}

- (IBAction)onMainMenuPerformFindPreviousAction:(id)_sender
{
    if( m_Viewer != nil )
        [m_Viewer onMainMenuPerformFindPreviousAction:_sender];
}

- (BOOL)validateMenuItem:(NSMenuItem *)_item
{
    if( _item.action == @selector(onMainMenuPerformFindAction:) ||
        _item.action == @selector(onMainMenuPerformFindNextAction:) ||
        _item.action == @selector(onMainMenuPerformFindPreviousAction:) ) {
        return m_Viewer != nil && m_Viewer.isOpened;
    }
    return true;
}

- (void)viewWillMoveToWindow:(NSWindow *)_wnd
{
    [super viewWillMoveToWindow:_wnd];

    if( !_wnd )
        return;
    [NSNotificationCenter.defaultCenter addObserver:self
                                           selector:@selector(windowKeyChanged)
                                               name:NSWindowDidBecomeKeyNotification
                                             object:_wnd];
    [NSNotificationCenter.defaultCenter addObserver:self
                                           selector:@selector(windowKeyChanged)
                                               name:NSWindowDidResignKeyNotification
                                             object:_wnd];
}

- (void)windowKeyChanged
{
    self.needsDisplay = true;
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
