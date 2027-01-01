// Copyright (C) 2025 Michael Kazakov. Subject to GNU General Public License version 3.
#include "PanelGalleryCentralView.h"
#include <NimbleCommander/States/FilePanels/Views/QuickLookPreviewCoordinator.h>
#include <NimbleCommander/States/FilePanels/Views/QuickLookVFSBridge.h>
#include <Utility/UTI.h>
#include <Utility/ExtensionLowercaseComparison.h>
#include <Utility/NativeFSManager.h>
#include <Utility/StringExtras.h>
#include <Utility/PathManip.h>
#include <VFSIcon/WorkspaceExtensionIconsCacheImpl.h>
#include <VFSIcon/WorkspaceIconsCacheImpl.h>
#include <Base/dispatch_cpp.h>
#include <Base/mach_time.h>
#include <Quartz/Quartz.h>
#include <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#include <chrono>
#include <sys/stat.h>

static const std::chrono::nanoseconds g_DebounceDelay = std::chrono::milliseconds{16};
static constexpr int g_GalleryIconPxSize = 256;

static NSImage *FallbackIconForItem(const VFSListingItem &_item, nc::vfsicon::WorkspaceExtensionIconsCache &_ext_cache)
{
    if( _item && _item.IsDir() )
        return _ext_cache.GenericFolderIcon(g_GalleryIconPxSize);
    if( _item && _item.HasExtension() ) {
        if( NSImage *const icon = _ext_cache.IconForExtension(std::string{_item.Extension()}, g_GalleryIconPxSize) )
            return icon;
    }
    return _ext_cache.GenericFileIcon(g_GalleryIconPxSize);
}

static bool IsHighResEnoughForGallery(NSImage *_image) noexcept
{
    if( _image == nil )
        return false;
    if( _image.size.width >= 128.0 && _image.size.height >= 128.0 )
        return true;
    for( NSImageRep *const rep in _image.representations ) {
        if( rep.pixelsWide >= 128 && rep.pixelsHigh >= 128 )
            return true;
    }
    return false;
}

@implementation NCPanelGalleryCentralView {
    const nc::utility::UTIDB *m_UTIDB;
    nc::panel::QuickLookVFSBridge *m_VFSBridge;
    std::shared_ptr<nc::vfsicon::WorkspaceExtensionIconsCache> m_ExtensionIconsCache;
    std::shared_ptr<nc::vfsicon::WorkspaceIconsCache> m_WorkspaceIconsCache;
    NCQuickLookPreviewCoordinator *m_Coordinator;
    NSColor *m_BackgroundColor;
    QLPreviewView *m_QLView;
    NSImageView *m_FallbackImageView;
    NSTextField *m_StatusLabel;
    std::filesystem::path m_CurrentPath;
    VFSHostWeakPtr m_CurrentHost;
}

@synthesize backgroundColor = m_BackgroundColor;

- (instancetype)initWithFrame:(NSRect)_frame
                        UTIDB:(const nc::utility::UTIDB &)_UTIDB
    QLHazardousExtensionsList:(const std::string &)_ql_hazard_list
                  QLVFSBridge:(nc::panel::QuickLookVFSBridge &)_ql_vfs_bridge
{
    return [self initWithFrame:_frame
                            UTIDB:_UTIDB
        QLHazardousExtensionsList:_ql_hazard_list
                      QLVFSBridge:_ql_vfs_bridge
              extensionIconsCache:nullptr
              workspaceIconsCache:nullptr];
}

- (instancetype)initWithFrame:(NSRect)_frame
                        UTIDB:(const nc::utility::UTIDB &)_UTIDB
    QLHazardousExtensionsList:(const std::string &)_ql_hazard_list
                  QLVFSBridge:(nc::panel::QuickLookVFSBridge &)_ql_vfs_bridge
          extensionIconsCache:(std::shared_ptr<nc::vfsicon::WorkspaceExtensionIconsCache>)_ext_cache
          workspaceIconsCache:(std::shared_ptr<nc::vfsicon::WorkspaceIconsCache>)_ws_cache
{
    dispatch_assert_main_queue();
    self = [super initWithFrame:_frame];
    if( !self )
        return nil;
    m_UTIDB = &_UTIDB;
    m_VFSBridge = &_ql_vfs_bridge;
    m_ExtensionIconsCache =
        _ext_cache ? std::move(_ext_cache) : std::make_shared<nc::vfsicon::WorkspaceExtensionIconsCacheImpl>(_UTIDB);
    m_WorkspaceIconsCache = _ws_cache ? std::move(_ws_cache) : std::make_shared<nc::vfsicon::WorkspaceIconsCacheImpl>();
    m_Coordinator = [[NCQuickLookPreviewCoordinator alloc] initWithBridge:_ql_vfs_bridge
                                                  hazardousExtensionsList:_ql_hazard_list];
    __weak NCPanelGalleryCentralView *const weak_self = self;
    m_Coordinator.onUnmountClear = ^(NCQuickLookMountRelease _release) {
      if( NCPanelGalleryCentralView *const strong_self = weak_self ) {
          strong_self->m_QLView.previewItem = nil;
          strong_self->m_QLView.hidden = true;
          if( _release == NCQuickLookMountRelease::All ) {
              strong_self->m_CurrentPath.clear();
              strong_self->m_CurrentHost.reset();
              strong_self->m_FallbackImageView.image = nil;
              strong_self->m_FallbackImageView.hidden = true;
              strong_self->m_StatusLabel.hidden = true;
          }
      }
    };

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

    m_StatusLabel = [NSTextField labelWithString:@""];
    m_StatusLabel.translatesAutoresizingMaskIntoConstraints = false;
    m_StatusLabel.font = [NSFont systemFontOfSize:12.0 weight:NSFontWeightMedium];
    m_StatusLabel.textColor = NSColor.secondaryLabelColor;
    m_StatusLabel.alignment = NSTextAlignmentCenter;
    m_StatusLabel.lineBreakMode = NSLineBreakByWordWrapping;
    m_StatusLabel.maximumNumberOfLines = 2;
    m_StatusLabel.hidden = true;
    [self addSubview:m_StatusLabel];

    const auto views_dict = NSDictionaryOfVariableBindings(m_QLView, m_FallbackImageView, m_StatusLabel);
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
    add_constraints(@"|-(16)-[m_StatusLabel]-(16)-|");
    add_constraints(@"V:[m_StatusLabel]-(16)-|");

    return self;
}

- (void)dealloc
{
    m_QLView.previewItem = nil;
    [m_QLView close];
    [m_Coordinator close];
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
    const bool is_dataless = is_native_vfs && (_item.UnixFlags() & SF_DATALESS) != 0;
    const bool rapid_scrub = [m_Coordinator notePreviewSwitchAndCheckRapidScrub];

    // Update our state to represent this item
    m_CurrentHost = _item.Host();
    m_CurrentPath = _item.Path();
    [self setStatusMessage:is_dataless ? NSLocalizedString(@"Cloud-only file (not downloaded locally).",
                                                           "QuickLook status for dataless cloud file")
                                       : nil];

    if( potentially_ql && !is_dataless ) {
        __weak NCPanelGalleryCentralView *const weak_self = self;
        const std::string path_str = _item.Path();
        [m_Coordinator
            resolvePreviewForPath:path_str
                             host:_item.Host()
                        unixFlags:_item.UnixFlags()
                         hasFlags:is_native_vfs
                         debounce:rapid_scrub
                       completion:^(NCQuickLookPreviewOutcome _outcome, NSURL *_url) {
                         NCPanelGalleryCentralView *const strong_self = weak_self;
                         if( strong_self == nil )
                             return;
                         if( _outcome == NCQuickLookPreviewOutcome::DatalessCloudFile ) {
                             [strong_self
                                 setStatusMessage:NSLocalizedString(@"Cloud-only file (not downloaded locally).",
                                                                    "QuickLook status for dataless cloud file")];
                             [strong_self commitPreviewedIconNow:FallbackIconForItem(
                                                                     _item, *strong_self->m_ExtensionIconsCache)];
                             return;
                         }
                         if( (_outcome == NCQuickLookPreviewOutcome::ReadyNativeURL ||
                              _outcome == NCQuickLookPreviewOutcome::ReadyVFSURL) &&
                             _url != nil ) {
                             [strong_self commitQLURL:_url path:path_str];
                         }
                         else {
                             [strong_self commitPreviewedIconNow:FallbackIconForItem(
                                                                     _item, *strong_self->m_ExtensionIconsCache)];
                         }
                       }];
        return;
    }

    const uint64_t ticket = [m_Coordinator beginExternalRequestForPath:_item.Path() host:_item.Host()];
    if( is_native_vfs ) {
        // Icon preview via NSWorkspace (or dataless cloud stub fallback), offload to background queue
        [self previewNativeIcon:_item ticket:ticket];
    }
    else {
        // Icon preview via NSWorkspace, first fetch the item and then build an icon
        [self previewVFSIcon:_item ticket:ticket];
    }
}

- (void)commitQLURL:(NSURL *)_url path:(const std::string &)_path
{
    dispatch_assert_main_queue();
    [self ensureQLVisible];
    if( [m_Coordinator consumeHazardousResetNeeded] )
        m_QLView.previewItem = nil; // to prevent an ObjC exception from inside QL - reset the view first
    m_QLView.previewItem = _url;
    [m_Coordinator markPreviewCommittedAtPath:_path];
}

- (void)previewNativeIcon:(const VFSListingItem &)_item ticket:(uint64_t)_ticket
{
    dispatch_assert_main_queue();
    assert(_item);

    const std::string path = _item.Path();
    NSImage *placeholder = nil;
    if( NSImage *const cached = m_WorkspaceIconsCache->IconIfHas(path, g_GalleryIconPxSize);
        IsHighResEnoughForGallery(cached) ) {
        // Show the cached high-res icon immediately as a placeholder, then still verify freshness
        // in the background via ProduceIcon so modified files/custom icons never stay stale.
        placeholder = cached;
        [self commitPreviewedIcon:placeholder ticket:_ticket];
    }

    const NSRect bounds = self.bounds;

    __weak NCPanelGalleryCentralView *const weak_self = self;
    NCQuickLookPreviewCoordinator *const coordinator = m_Coordinator;
    const auto ws_cache = m_WorkspaceIconsCache;
    auto worker = [weak_self, coordinator, ws_cache, path, _ticket, bounds, placeholder] {
        dispatch_assert_background_queue();
        if( coordinator.isClosed || _ticket != coordinator.currentTicket )
            return; // Expired request

        NSImage *image = ws_cache->ProduceIcon(path, g_GalleryIconPxSize);
        if( image == nil ) {
            NSString *const ns_path = [NSString stringWithUTF8StdString:path];
            if( ns_path == nil )
                return;
            image = [[NSWorkspace sharedWorkspace] iconForFile:ns_path];
            if( image != nil ) {
                NSRect tmp_bounds = bounds;
                [image CGImageForProposedRect:&tmp_bounds context:nil hints:nil];
            }
        }

        if( coordinator.isClosed || _ticket != coordinator.currentTicket || image == nil || image == placeholder )
            return; // Expired request or already showing the identical verified icon

        dispatch_to_main_queue([weak_self, image, _ticket] {
            if( NCPanelGalleryCentralView *const strong_self = weak_self ) {
                [strong_self commitPreviewedIcon:image ticket:_ticket];
            }
        });
    };

    dispatch_after(g_DebounceDelay, dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), worker);
}

- (void)previewVFSIcon:(const VFSListingItem &)_item ticket:(uint64_t)_ticket
{
    dispatch_assert_main_queue();
    assert(_item);

    __weak NCPanelGalleryCentralView *const weak_self = self;
    NCQuickLookPreviewCoordinator *const coordinator = m_Coordinator;
    const NSRect bounds = self.bounds;

    if( _item.IsDir() && !_item.HasExtension() ) {
        // QuickLookVFSBridge won't fetch it anyway, so just use the cached generic folder icon right away
        [self commitPreviewedIcon:m_ExtensionIconsCache->GenericFolderIcon(g_GalleryIconPxSize) ticket:_ticket];
        return;
    }

    const auto ext_cache = m_ExtensionIconsCache;
    auto worker = [weak_self, coordinator, ext_cache, _item, _ticket, bounds, bridge = m_VFSBridge] {
        dispatch_assert_background_queue();
        if( coordinator.isClosed || _ticket != coordinator.currentTicket )
            return; // Expired request

        const std::string path = _item.Path();
        NSURL *const url = bridge->FetchItem(
            path, *_item.Host(), [&] { return coordinator.isClosed || _ticket != coordinator.currentTicket; });

        if( coordinator.isClosed || _ticket != coordinator.currentTicket )
            return; // Expired request

        if( url == nil ) {
            NSImage *const fallback = FallbackIconForItem(_item, *ext_cache);
            dispatch_to_main_queue([weak_self, fallback, _ticket] {
                if( NCPanelGalleryCentralView *const main_self = weak_self )
                    [main_self commitPreviewedIcon:fallback ticket:_ticket];
            });
            return;
        }

        // Resolve and rasterize the ephemeral temp file's icon directly at 256px without inserting
        // short-lived QuickLookVFSBridge paths into the shared app-wide WorkspaceIconsCache.
        const char *const local_fs_path = url.fileSystemRepresentation;
        NSImage *image = local_fs_path != nullptr
                             ? nc::vfsicon::detail::WorkspaceIconsCacheImplBase::IconBuilderImpl::instance.Build(
                                   local_fs_path, g_GalleryIconPxSize)
                             : nil;
        if( image == nil ) {
            NSString *const ns_path =
                url.path
                    ?: (local_fs_path != nullptr ? [[NSString alloc] initWithCString:local_fs_path
                                                                            encoding:NSUTF8StringEncoding]
                                                 : nil);
            image = ns_path != nil ? [[NSWorkspace sharedWorkspace] iconForFile:ns_path] : nil;
            if( image != nil ) {
                NSRect tmp_bounds = bounds;
                [image CGImageForProposedRect:&tmp_bounds context:nil hints:nil];
            }
        }

        if( coordinator.isClosed || _ticket != coordinator.currentTicket || image == nil )
            return; // Expired request

        dispatch_to_main_queue([weak_self, image, _ticket] {
            if( NCPanelGalleryCentralView *const strong_self = weak_self ) {
                [strong_self commitPreviewedIcon:image ticket:_ticket];
            }
        });
    };

    // Debounce VFS icon extractions on the shared serial queue so rapid scrolling never spawns concurrent
    // archive/SFTP extractions.
    dispatch_after(std::chrono::milliseconds{130}, [NCQuickLookPreviewCoordinator sharedVFSSerialQueue], worker);
}

- (void)commitPreviewedIcon:(NSImage *)_image ticket:(uint64_t)_ticket
{
    dispatch_assert_main_queue();
    if( _ticket != m_Coordinator.currentTicket )
        return; // Expired request
    [self commitPreviewedIconNow:_image];
}

- (void)commitPreviewedIconNow:(NSImage *)_image
{
    dispatch_assert_main_queue();
    [self ensureFallbackVisible];
    m_FallbackImageView.image = _image;
}

- (void)setStatusMessage:(NSString *)_message
{
    dispatch_assert_main_queue();
    if( _message.length > 0 ) {
        m_StatusLabel.stringValue = _message;
        m_StatusLabel.hidden = false;
    }
    else {
        m_StatusLabel.stringValue = @"";
        m_StatusLabel.hidden = true;
    }
}

- (void)ensureQLVisible
{
    dispatch_assert_main_queue();
    m_QLView.hidden = false;
    m_FallbackImageView.hidden = true;
    m_StatusLabel.hidden = true;
}

- (void)ensureFallbackVisible
{
    dispatch_assert_main_queue();
    if( !m_QLView.hidden )
        m_QLView.hidden = true;
    if( m_QLView.previewItem != nil )
        m_QLView.previewItem = nil; // NB! Without resetting the preview to nil, it somehow manages to completely freeze
    [m_Coordinator clearDisplayedNativePath];
    [m_Coordinator consumeHazardousResetNeeded];
    [m_Coordinator unpinVFSURL];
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

- (void)viewDidMoveToSuperview
{
    [super viewDidMoveToSuperview];
    if( self.superview == nil ) {
        m_CurrentPath.clear();
        m_CurrentHost.reset();
        m_QLView.previewItem = nil;
        [m_Coordinator clear];
        m_StatusLabel.hidden = true;
    }
    else {
        [m_Coordinator beginExternalRequestForPath:m_CurrentPath host:m_CurrentHost.lock()];
    }
}

- (void)viewDidMoveToWindow
{
    [super viewDidMoveToWindow];
    if( self.window == nil ) {
        m_CurrentPath.clear();
        m_CurrentHost.reset();
        m_QLView.previewItem = nil;
        [m_Coordinator clear];
        m_StatusLabel.hidden = true;
    }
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
