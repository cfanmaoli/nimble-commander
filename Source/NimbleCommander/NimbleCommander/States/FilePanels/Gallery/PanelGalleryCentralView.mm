// Copyright (C) 2025 Michael Kazakov. Subject to GNU General Public License version 3.
#include "PanelGalleryCentralView.h"
#include <NimbleCommander/States/FilePanels/Views/QuickLookPreviewCoordinator.h>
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
    dispatch_assert_main_queue();
    self = [super initWithFrame:_frame];
    if( !self )
        return nil;
    m_UTIDB = &_UTIDB;
    m_VFSBridge = &_ql_vfs_bridge;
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
        [m_Coordinator resolvePreviewForPath:path_str
                                        host:_item.Host()
                                   unixFlags:_item.UnixFlags()
                                    hasFlags:is_native_vfs
                                    debounce:rapid_scrub
                                  completion:^(NCQuickLookPreviewOutcome _outcome, NSURL *_url) {
                                    NCPanelGalleryCentralView *const strong_self = weak_self;
                                    if( strong_self == nil )
                                        return;
                                    if( _outcome == NCQuickLookPreviewOutcome::DatalessCloudFile ) {
                                        [strong_self setStatusMessage:NSLocalizedString(
                                                                          @"Cloud-only file (not downloaded locally).",
                                                                          "QuickLook status for dataless cloud file")];
                                        [strong_self commitPreviewedIconNow:FallbackIconForItem(_item)];
                                        return;
                                    }
                                    if( (_outcome == NCQuickLookPreviewOutcome::ReadyNativeURL ||
                                         _outcome == NCQuickLookPreviewOutcome::ReadyVFSURL) &&
                                        _url != nil ) {
                                        [strong_self commitQLURL:_url path:path_str];
                                    }
                                    else {
                                        [strong_self commitPreviewedIconNow:FallbackIconForItem(_item)];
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

    const NSRect bounds = self.bounds;

    __weak NCPanelGalleryCentralView *const weak_self = self;
    NCQuickLookPreviewCoordinator *const coordinator = m_Coordinator;
    const std::string path = _item.Path();
    auto worker = [weak_self, coordinator, path, _ticket, bounds] {
        dispatch_assert_background_queue();
        if( coordinator.isClosed || _ticket != coordinator.currentTicket )
            return; // Expired request

        NSString *const ns_path = [NSString stringWithUTF8StdString:path];
        if( ns_path == nil )
            return;

        // Produce the icon. It can be a (very) lazy NSImage, which is completely opaque and system-dependent.
        NSImage *const image = [[NSWorkspace sharedWorkspace] iconForFile:ns_path];

        if( coordinator.isClosed || _ticket != coordinator.currentTicket )
            return; // Expired request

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

- (void)previewVFSIcon:(const VFSListingItem &)_item ticket:(uint64_t)_ticket
{
    dispatch_assert_main_queue();
    assert(_item);

    __weak NCPanelGalleryCentralView *const weak_self = self;
    NCQuickLookPreviewCoordinator *const coordinator = m_Coordinator;
    const NSRect bounds = self.bounds;

    if( _item.IsDir() && !_item.HasExtension() ) {
        // QuickLookVFSBridge won't fetch it anyway, so just use the generic folder icon right away
        [self commitPreviewedIcon:[NSImage imageNamed:NSImageNameFolder] ticket:_ticket];
        return;
    }

    auto worker = [weak_self, coordinator, _item, _ticket, bounds, bridge = m_VFSBridge] {
        dispatch_assert_background_queue();
        if( coordinator.isClosed || _ticket != coordinator.currentTicket )
            return; // Expired request

        const std::string path = _item.Path();
        NSURL *const url = bridge->FetchItem(
            path, *_item.Host(), [&] { return coordinator.isClosed || _ticket != coordinator.currentTicket; });

        if( coordinator.isClosed || _ticket != coordinator.currentTicket )
            return; // Expired request

        if( url == nil ) {
            NSImage *const fallback = FallbackIconForItem(_item);
            dispatch_to_main_queue([weak_self, fallback, _ticket] {
                if( NCPanelGalleryCentralView *const main_self = weak_self )
                    [main_self commitPreviewedIcon:fallback ticket:_ticket];
            });
            return;
        }

        NSString *const ns_path = [[NSString alloc] initWithCString:url.fileSystemRepresentation
                                                           encoding:NSUTF8StringEncoding];
        NSImage *const image = [[NSWorkspace sharedWorkspace] iconForFile:ns_path];

        if( coordinator.isClosed || _ticket != coordinator.currentTicket )
            return; // Expired request

        NSRect tmp_bounds = bounds;
        [image CGImageForProposedRect:&tmp_bounds context:nil hints:nil];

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
