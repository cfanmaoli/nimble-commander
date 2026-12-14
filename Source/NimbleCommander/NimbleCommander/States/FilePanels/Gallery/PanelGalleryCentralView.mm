// Copyright (C) 2025 Michael Kazakov. Subject to GNU General Public License version 3.
#include "PanelGalleryCentralView.h"
#include <NimbleCommander/States/FilePanels/Views/QuickLookVFSBridge.h>
#include <Utility/UTI.h>
#include <Utility/ExtensionLowercaseComparison.h>
#include <Utility/NativeFSManager.h>
#include <Utility/StringExtras.h>
#include <Utility/PathManip.h>
#include <Base/dispatch_cpp.h>
#include <Base/mach_time.h>
#include <Quartz/Quartz.h>
#include <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#include <chrono>
#include <sys/stat.h>

static const std::chrono::nanoseconds g_DebounceDelay = std::chrono::milliseconds{16};
static const std::chrono::nanoseconds g_VFSDebounceDelay = std::chrono::milliseconds{130};
static const std::chrono::nanoseconds g_NativeDebounceDelay = std::chrono::milliseconds{110};
static const std::chrono::nanoseconds g_RapidNativeScrubWindow = std::chrono::milliseconds{200};

static dispatch_queue_t GalleryVFSSerialQueue() noexcept
{
    static dispatch_queue_t q =
        dispatch_queue_create("com.magnumbytes.NimbleCommander.GalleryVFS", DISPATCH_QUEUE_SERIAL);
    return q;
}

static bool IsGalleryPathUnderMount(std::string_view _path, std::string_view _mount) noexcept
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

static NSImage *FallbackIconForItem(const VFSListingItem &_item)
{
    if( _item && _item.IsDir() )
        return [NSWorkspace.sharedWorkspace iconForContentType:UTTypeFolder];
    if( _item && _item.HasExtension() ) {
        if( NSString *const ext = [NSString stringWithUTF8StdString:std::string{_item.Extension()}]; ext.length > 0 ) {
            if( UTType *const ut_type = [UTType typeWithFilenameExtension:ext] )
                return [NSWorkspace.sharedWorkspace iconForContentType:ut_type];
        }
    }
    return [NSWorkspace.sharedWorkspace iconForContentType:UTTypeData];
}

@implementation NCPanelGalleryCentralView {
    const nc::utility::UTIDB *m_UTIDB;
    nc::panel::QuickLookVFSBridge *m_VFSBridge;
    NSColor *m_BackgroundColor;
    QLPreviewView *m_QLView;
    NSImageView *m_FallbackImageView;
    std::shared_ptr<std::atomic_ullong> m_CurrentTicket;
    std::chrono::steady_clock::time_point m_LastPreviewSwitchTime;

    std::filesystem::path m_CurrentPath;
    std::filesystem::path m_PinnedVFSPath;
    VFSHostWeakPtr m_CurrentHost;

    // It's a workaround for the macOS bug reported in FB9809109/FB5352643.
    bool m_CurrentPreviewIsHazardous;
    std::optional<nc::utility::ExtensionsLowercaseList> m_HazardousExtsList; // empty means everything is hazardous
}

@synthesize backgroundColor = m_BackgroundColor;

- (instancetype)initWithFrame:(NSRect)_frame
                        UTIDB:(const nc::utility::UTIDB &)_UTIDB
    QLHazardousExtensionsList:(const std::string &)_ql_hazard_list
                  QLVFSBridge:(nc::panel::QuickLookVFSBridge &)_ql_vfs_bridge
{
    dispatch_assert_main_queue();
    self = [super initWithFrame:_frame];
    if( !self )
        return nil;
    m_UTIDB = &_UTIDB;
    m_VFSBridge = &_ql_vfs_bridge;
    m_CurrentPreviewIsHazardous = false;
    m_CurrentTicket = std::make_shared<std::atomic_ullong>(0);
    m_LastPreviewSwitchTime = {};

    self.translatesAutoresizingMaskIntoConstraints = false;
    self.wantsLayer = true;

    m_QLView = [[QLPreviewView alloc] initWithFrame:_frame style:QLPreviewViewStyleNormal];
    m_QLView.shouldCloseWithWindow = false;
    m_QLView.translatesAutoresizingMaskIntoConstraints = false;
    [self addSubview:m_QLView];

    m_FallbackImageView = [[NSImageView alloc] initWithFrame:_frame];
    m_FallbackImageView.translatesAutoresizingMaskIntoConstraints = false;
    m_FallbackImageView.imageScaling = NSImageScaleProportionallyUpOrDown;
    m_FallbackImageView.hidden = true;
    [self addSubview:m_FallbackImageView];

    const auto views_dict = NSDictionaryOfVariableBindings(m_QLView, m_FallbackImageView);
    const auto add_constraints = [&](NSString *_vis_fmt) {
        const auto constraints = [NSLayoutConstraint constraintsWithVisualFormat:_vis_fmt
                                                                         options:0
                                                                         metrics:nil
                                                                           views:views_dict];
        [self addConstraints:constraints];
    };
    add_constraints(@"|-(0)-[m_QLView]-(0)-|");
    add_constraints(@"|-(0)-[m_FallbackImageView]-(0)-|");
    add_constraints(@"V:|-(0)-[m_QLView]-(0)-|");
    add_constraints(@"V:|-(0)-[m_FallbackImageView]-(0)-|");

    if( _ql_hazard_list != "*" ) {
        m_HazardousExtsList.emplace(_ql_hazard_list);
    }

    NSString *const unmount_notif =
        [[NSString alloc] initWithBytes:nc::utility::NativeFSManager::VolumeWillUnmountNotification.data()
                                 length:nc::utility::NativeFSManager::VolumeWillUnmountNotification.size()
                               encoding:NSUTF8StringEncoding];
    [NSNotificationCenter.defaultCenter addObserver:self
                                           selector:@selector(volumeWillUnmount:)
                                               name:unmount_notif
                                             object:nil];

    return self;
}

- (void)dealloc
{
    m_CurrentTicket->fetch_add(1, std::memory_order_acq_rel);
    [NSNotificationCenter.defaultCenter removeObserver:self];
    m_QLView.previewItem = nil;
    [m_QLView close];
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
    if( IsGalleryPathUnderMount(m_CurrentPath.native(), mount_path) ) {
        m_CurrentTicket->fetch_add(1, std::memory_order_acq_rel);
        m_CurrentPath.clear();
        m_CurrentHost.reset();
        m_QLView.previewItem = nil;
        [self updatePinnedVFSURL:nil];
        m_CurrentPreviewIsHazardous = false;
    }
}

- (BOOL)isOpaque
{
    return true;
}

- (BOOL)wantsUpdateLayer
{
    return true;
}

- (void)showVFSItem:(VFSListingItem)_item
{
    dispatch_assert_main_queue();
    if( !_item )
        return; // ignore bogus requests. TODO: reset the view here?

    if( m_CurrentPath == _item.Path() && m_CurrentHost.lock() == _item.Host() )
        return; // nothing to do - redundant request

    const bool is_native_vfs = _item.Host()->IsNativeFS();
    const bool potentially_ql = [self couldBeSupportedByQuickLook:_item];

    // Regardless of the following logic, a new request means cancelling any previous ones
    const uint64_t ticket = m_CurrentTicket->fetch_add(1, std::memory_order_acq_rel) + 1;
    const auto now = std::chrono::steady_clock::now();
    const bool rapid_scrub = (now - m_LastPreviewSwitchTime) < g_RapidNativeScrubWindow;
    m_LastPreviewSwitchTime = now;

    // Update our state to represent this item
    m_CurrentHost = _item.Host();
    m_CurrentPath = _item.Path();

    if( is_native_vfs ) {
        const bool is_dataless = (_item.UnixFlags() & SF_DATALESS) != 0;
        if( potentially_ql && !is_dataless ) {
            [self previewNativeQL:_item ticket:ticket debounce:rapid_scrub];
        }
        else {
            // Icon preview via NSWorkspace (or dataless cloud stub fallback), offload to background queue
            [self previewNativeIcon:_item ticket:ticket];
        }
    }
    else {
        if( potentially_ql ) {
            // First fetch the item and them display via QL
            [self previewVFSQL:_item ticket:ticket];
        }
        else {
            // Icon preview via NSWorkspace, first fetch the item and then build an icon
            [self previewVFSIcon:_item ticket:ticket];
        }
    }
}

- (void)commitNativeQL:(const std::string &)_path ticket:(uint64_t)_ticket
{
    dispatch_assert_main_queue();
    if( _ticket != m_CurrentTicket->load(std::memory_order_acquire) )
        return;
    if( NSString *const ns_path = [NSString stringWithUTF8StdString:_path] ) {
        if( NSURL *const url = [NSURL fileURLWithPath:ns_path] ) {
            [self ensureQLVisible];
            if( m_CurrentPreviewIsHazardous )
                m_QLView.previewItem = nil; // to prevent an ObjC exception from inside QL - reset the view first
            m_QLView.previewItem = url;
            [self updatePinnedVFSURL:nil];
            m_CurrentPreviewIsHazardous = [self isHazardousPath:_path];
        }
    }
}

- (void)previewNativeQL:(const VFSListingItem &)_item ticket:(uint64_t)_ticket debounce:(bool)_debounce
{
    dispatch_assert_main_queue();
    assert(_item);
    const std::string path = _item.Path();
    if( !_debounce ) {
        [self commitNativeQL:path ticket:_ticket];
        return;
    }

    __weak NCPanelGalleryCentralView *const weak_self = self;
    dispatch_after(g_NativeDebounceDelay, dispatch_get_main_queue(), [weak_self, path, _ticket] {
        if( NCPanelGalleryCentralView *const strong_self = weak_self )
            [strong_self commitNativeQL:path ticket:_ticket];
    });
}

- (void)commitVFSQL:(const VFSListingItem &)_item native:(NSURL *)_url ticket:(uint64_t)_ticket
{
    dispatch_assert_main_queue();
    assert(_item);
    if( _ticket != m_CurrentTicket->load(std::memory_order_acquire) )
        return; // Expired request

    [self ensureQLVisible];
    if( m_CurrentPreviewIsHazardous )
        m_QLView.previewItem = nil; // to prevent an ObjC exception from inside QL - reset the view first
    [self updatePinnedVFSURL:_url];
    m_QLView.previewItem = _url;
    m_CurrentPreviewIsHazardous = [self isHazardousPath:_item.Path()];
}

- (void)previewNativeIcon:(const VFSListingItem &)_item ticket:(uint64_t)_ticket
{
    dispatch_assert_main_queue();
    assert(_item);

    const NSRect bounds = self.bounds;

    __weak NCPanelGalleryCentralView *const weak_self = self;
    const auto ticket_ref = m_CurrentTicket;
    const std::string path = _item.Path();
    auto worker = [weak_self, ticket_ref, path, _ticket, bounds] {
        dispatch_assert_background_queue();
        if( _ticket != ticket_ref->load(std::memory_order_acquire) )
            return; // Expired request

        NSString *const ns_path = [NSString stringWithUTF8StdString:path];
        if( ns_path == nil )
            return;

        // Produce the icon. It can be a (very) lazy NSImage, which is completely opaque and system-dependent.
        NSImage *const image = [[NSWorkspace sharedWorkspace] iconForFile:ns_path];

        if( _ticket != ticket_ref->load(std::memory_order_acquire) )
            return; // Expired request

        // Force image rendering at ~ desired size, here at the background, instead of the main thread.
        // This avoids (or at least reduces) stuttering when the image is finally assigned to the image view.
        // The result of this operation is purposely discarded.
        // TODO: how to handle pixel scaling here?
        NSRect tmp_bounds = bounds;
        [image CGImageForProposedRect:&tmp_bounds context:nil hints:nil];

        dispatch_to_main_queue([weak_self, image, _ticket] {
            if( NCPanelGalleryCentralView *const strong_self = weak_self ) {
                [strong_self commitPreviewedIcon:image ticket:_ticket];
            }
        });
    };

    dispatch_after(g_DebounceDelay, dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), worker);
}

- (void)previewVFSQL:(const VFSListingItem &)_item ticket:(uint64_t)_ticket
{
    dispatch_assert_main_queue();
    assert(_item);

    __weak NCPanelGalleryCentralView *const weak_self = self;
    const auto ticket_ref = m_CurrentTicket;

    auto worker = [weak_self, ticket_ref, _item, _ticket, bridge = m_VFSBridge] {
        dispatch_assert_background_queue();
        if( _ticket != ticket_ref->load(std::memory_order_acquire) )
            return; // Expired request

        const std::string path = _item.Path();

        NSURL *const url = bridge->FetchItem(
            path, *_item.Host(), [&] { return _ticket != ticket_ref->load(std::memory_order_acquire); });

        if( _ticket != ticket_ref->load(std::memory_order_acquire) )
            return;

        if( url == nil ) {
            NSImage *const fallback = FallbackIconForItem(_item);
            dispatch_to_main_queue([weak_self, fallback, _ticket] {
                if( NCPanelGalleryCentralView *const main_self = weak_self )
                    [main_self commitPreviewedIcon:fallback ticket:_ticket];
            });
            return;
        }

        dispatch_to_main_queue([weak_self, url, _item, _ticket] {
            if( NCPanelGalleryCentralView *const strong_self = weak_self ) {
                [strong_self commitVFSQL:_item native:url ticket:_ticket];
            }
        });
    };

    // Debounce expensive VFS extractions (130 ms) on a single-flight serial queue.
    dispatch_after(g_VFSDebounceDelay, GalleryVFSSerialQueue(), worker);
}

- (void)previewVFSIcon:(const VFSListingItem &)_item ticket:(uint64_t)_ticket
{
    dispatch_assert_main_queue();
    assert(_item);

    __weak NCPanelGalleryCentralView *const weak_self = self;
    const auto ticket_ref = m_CurrentTicket;
    const NSRect bounds = self.bounds;

    if( _item.IsDir() && !_item.HasExtension() ) {
        // QuickLookVFSBridge won't fetch it anyway, so just use the generic folder icon right away
        [self commitPreviewedIcon:[NSImage imageNamed:NSImageNameFolder] ticket:_ticket];
        return;
    }

    auto worker = [weak_self, ticket_ref, _item, _ticket, bounds, bridge = m_VFSBridge] {
        dispatch_assert_background_queue();
        if( _ticket != ticket_ref->load(std::memory_order_acquire) )
            return; // Expired request

        const std::string path = _item.Path();
        NSURL *const url = bridge->FetchItem(
            path, *_item.Host(), [&] { return _ticket != ticket_ref->load(std::memory_order_acquire); });

        if( _ticket != ticket_ref->load(std::memory_order_acquire) )
            return; // Expired request

        if( url == nil ) {
            NSImage *const fallback = FallbackIconForItem(_item);
            dispatch_to_main_queue([weak_self, fallback, _ticket] {
                if( NCPanelGalleryCentralView *const main_self = weak_self )
                    [main_self commitPreviewedIcon:fallback ticket:_ticket];
            });
            return;
        }

        // Produce the icon. It can be a (very) lazy NSImage, which is completely opaque and system-dependent.
        NSString *const ns_path = [[NSString alloc] initWithCString:url.fileSystemRepresentation
                                                           encoding:NSUTF8StringEncoding];
        NSImage *const image = [[NSWorkspace sharedWorkspace] iconForFile:ns_path];

        if( _ticket != ticket_ref->load(std::memory_order_acquire) )
            return; // Expired request

        // Force image rendering at ~ desired size, here at the background, instead of the main thread.
        // This avoids (or at least reduces) stuttering when the image is finally assigned to the image view.
        // The result of this operation is purposely discarded.
        // TODO: how to handle pixel scaling here?
        NSRect tmp_bounds = bounds;
        [image CGImageForProposedRect:&tmp_bounds context:nil hints:nil];

        dispatch_to_main_queue([weak_self, image, _ticket] {
            if( NCPanelGalleryCentralView *const strong_self = weak_self ) {
                [strong_self commitPreviewedIcon:image ticket:_ticket];
            }
        });
    };

    // Debounce VFS icon extractions on the same serial queue as VFS QL previews so rapid scrolling
    // never spawns concurrent archive/SFTP extractions.
    dispatch_after(g_VFSDebounceDelay, GalleryVFSSerialQueue(), worker);
}

- (void)commitPreviewedIcon:(NSImage *)_image ticket:(uint64_t)_ticket
{
    dispatch_assert_main_queue();
    if( _ticket != m_CurrentTicket->load(std::memory_order_acquire) )
        return; // Expired request
    [self ensureFallbackVisible];
    m_FallbackImageView.image = _image;
}

- (void)ensureQLVisible
{
    dispatch_assert_main_queue();
    m_QLView.hidden = false;
    m_FallbackImageView.hidden = true;
}

- (void)ensureFallbackVisible
{
    dispatch_assert_main_queue();
    if( !m_QLView.hidden )
        m_QLView.hidden = true;
    if( m_QLView.previewItem != nil )
        m_QLView.previewItem = nil; // NB! Without resetting the preview to nil, it somehow manages to completely freeze
    [self updatePinnedVFSURL:nil];
    if( m_FallbackImageView.hidden )
        m_FallbackImageView.hidden = false;
}

- (bool)couldBeSupportedByQuickLook:(const VFSListingItem &)_item
{
    if( !_item.HasExtension() ) {
        // No extensions -> no UTI mapping -> no QL generator / preview appex / thumbnail appex can support it
        return false;
    }

    const std::string_view extension = _item.Extension();
    if( extension == "app" ) {
        return false; // QL cannot preview .app bundles, leave it to NSWorkspace
    }

    // Anything permanently registered in the system can be theoretically supported by QL
    const std::string uti = m_UTIDB->UTIForExtension(extension);
    return m_UTIDB->IsDeclaredUTI(uti);
}

- (bool)isHazardousPath:(std::string_view)_path
{
    if( m_HazardousExtsList == std::nullopt )
        return true;
    return m_HazardousExtsList->contains(nc::utility::PathManip::Extension(_path));
}

- (void)viewDidMoveToSuperview
{
    [super viewDidMoveToSuperview];
    m_CurrentTicket->fetch_add(1, std::memory_order_acq_rel); // Better safe than sorry
    if( self.superview == nil ) {
        m_CurrentPath.clear();
        m_CurrentHost.reset();
        m_QLView.previewItem = nil;
        [self updatePinnedVFSURL:nil];
        m_CurrentPreviewIsHazardous = false;
    }
}

- (void)viewDidMoveToWindow
{
    [super viewDidMoveToWindow];
    m_CurrentTicket->fetch_add(1, std::memory_order_acq_rel); // Better safe than sorry
}

- (void)setBackgroundColor:(NSColor *)_background_color
{
    if( m_BackgroundColor == _background_color || [m_BackgroundColor isEqual:_background_color] )
        return;
    m_BackgroundColor = _background_color;
    [self setNeedsDisplay:true];
}

- (void)updateLayer
{
    self.layer.backgroundColor = m_BackgroundColor.CGColor;
}

@end
