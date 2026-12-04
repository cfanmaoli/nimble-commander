// Copyright (C) 2013-2022 Michael Kazakov. Subject to GNU General Public License version 3.
#include "QuickLookOverlay.h"
#include "FolderBriefInfoView.h"
#include "../Helpers/FolderBriefInfo.h"
#include "../PanelController.h"
#include "../PanelView.h"
#include <Panel/PanelData.h>
#include <Panel/PanelDataItemVolatileData.h>
#include <Quartz/Quartz.h>
#include <Utility/SystemInformation.h>
#include <Base/dispatch_cpp.h>
#include <Utility/StringExtras.h>
#include <Utility/ExtensionLowercaseComparison.h>
#include <Utility/PathManip.h>
#include "QuickLookVFSBridge.h"
#include <atomic>
#include <filesystem>

static const std::chrono::nanoseconds g_Delay = std::chrono::milliseconds{100};
static const std::chrono::nanoseconds g_FolderContentsDebounceDelay = std::chrono::milliseconds{50};
static const auto g_HazardousExtensionsList = "filePanel.presentation.quickLookHazardousExtensionsList";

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

- (void)previewItem:(const std::filesystem::path &)_path at:(const VFSHostPtr &)_host;

@end

@implementation NCPanelQLOverlayWrapper {
    std::string m_CurrentPath;
    VFSHostWeakPtr m_CurrentHost;
    std::atomic_bool m_Closed;
    std::atomic_ullong m_CurrentTicket;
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
        m_Closed = false;
        m_Hazard = false;
        m_CurrentTicket = 0;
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

- (void)close
{
    [super close];
    m_Closed = true;
}

- (void)viewDidMoveToSuperview
{
    [super viewDidMoveToSuperview];

    if( self.superview == nil )
        [self close];
}

- (void)previewItem:(const std::filesystem::path &)_path at:(const VFSHostPtr &)_host
{
    dispatch_assert_main_queue();

    if( m_Closed )
        return;

    if( !_host || _path.empty() )
        return;

    if( _path == m_CurrentPath && _host == m_CurrentHost.lock() )
        return;

    if( m_Hazard ) {
        self.previewItem = nil;
        m_Hazard = false;
    }

    m_CurrentPath = _path;
    m_CurrentHost = _host;
    ++m_CurrentTicket; // Discard any previous request

    if( _host->IsNativeFS() )
        [self doNativeNative:_path];
    else
        [self doVFSPreview:_path host:_host ticket:m_CurrentTicket];
}

- (void)doNativeNative:(const std::filesystem::path &)_path
{
    if( const auto path = [NSString stringWithUTF8StdString:_path] ) {
        self.previewItem = [NSURL fileURLWithPath:path];
        if( [self isHazardousPath:_path] ) {
            m_Hazard = true;
        }
    }
}

- (void)doVFSPreview:(const std::filesystem::path &)_path host:(const VFSHostPtr &)_host ticket:(uint64_t)_ticket
{
    const std::filesystem::path &path = _path;
    const VFSHostPtr &host = _host;
    // Debounce expensive requests by delaying them slightly + relying on ticketing that discards previous requests.
    dispatch_after(g_Delay, dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), [=] {
        if( _ticket != m_CurrentTicket || m_Closed )
            return;

        NSURL *const url = m_Bridge->FetchItem(path, *host, [&] { return m_Closed || _ticket != m_CurrentTicket; });

        if( _ticket != m_CurrentTicket || m_Closed )
            return;

        dispatch_to_main_queue([=] {
            if( _ticket != m_CurrentTicket || m_Closed )
                return;
            self.previewItem = url;
            if( [self isHazardousPath:path] )
                m_Hazard = true;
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

@implementation NCPanelQLOverlay {
    NCPanelQLOverlayWrapper *m_QL;
    NCFolderBriefInfoView *m_FolderView;
    nc::panel::QuickLookVFSBridge *m_Bridge;
    nc::config::Config *m_Config;
    __weak PanelController *m_FolderPanel;
    std::string m_FolderPath;
    VFSHostWeakPtr m_FolderHost;
    unsigned long m_FolderDataGeneration;
    bool m_FolderShowHidden;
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
        m_FolderTicket = std::make_shared<std::atomic_ullong>(0);
        m_Closed = std::make_shared<std::atomic_bool>(false);
        [self createQLView];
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

- (void)viewDidMoveToSuperview
{
    [super viewDidMoveToSuperview];
    if( self.superview == nil ) {
        m_Closed->store(true, std::memory_order_release);
        m_FolderTicket->fetch_add(1, std::memory_order_acq_rel);
        if( PanelController *const panel = m_FolderPanel ) {
            [panel cancelPreviewSizeCalculation];
            m_FolderPanel = nil;
        }
    }
}

- (void)createQLView
{
    if( m_QL ) {
        [m_QL removeFromSuperviewWithoutNeedingDisplay];
        m_QL = nil;
    }

    auto ql = [[NCPanelQLOverlayWrapper alloc] initWithFrame:self.frame bridge:*m_Bridge config:*m_Config];
    ql.translatesAutoresizingMaskIntoConstraints = false;
    [self addSubview:ql];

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

- (void)showFolderBriefInfoForItem:(const VFSListingItem &)_item panel:(PanelController *)_panel
{
    [self ensureFolderView];
    m_QL.hidden = true;
    m_FolderView.hidden = false;
    m_FolderPanel = _panel;

    const std::string path = _item.Path();
    const VFSHostPtr &host = _item.Host();
    const unsigned long data_generation = _panel.dataGeneration;
    const bool show_hidden = _panel.data.HardFiltering().show_hidden;
    const bool had_previous_folder = !m_FolderPath.empty();
    const bool is_new_folder =
        (path != m_FolderPath || host != m_FolderHost.lock() || data_generation != m_FolderDataGeneration);

    std::optional<uint64_t> calculated_size;
    if( &_panel.data.Listing() == _item.Listing().get() ) {
        const auto &vd = _panel.data.VolatileDataAtRawPosition(_item.Index());
        if( vd.is_size_calculated() )
            calculated_size = vd.size;
    }

    if( is_new_folder )
        [_panel calculateSizeForPreviewedItem:_item debounce:had_previous_folder force:false];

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
    if( is_new_folder && had_previous_folder )
        dispatch_after(g_FolderContentsDebounceDelay, q, std::move(load_contents));
    else
        dispatch_async(q, std::move(load_contents));
}

- (void)previewVFSItem:(const nc::vfs::VFSPath &)_path forPanel:(PanelController *)_panel
{
    dispatch_assert_main_queue();

    if( m_Closed->load(std::memory_order_acquire) || !_path )
        return;

    if( _panel != nil ) {
        const auto item = _panel.view.item;
        if( item && item.Host() == _path.Host() && item.Path() == _path.Path() ) {
            bool is_package = false;
            if( item.Host()->IsNativeFS() ) {
                if( NSString *const path = [NSString stringWithUTF8StdString:item.Path()] )
                    is_package = [NSWorkspace.sharedWorkspace isFilePackageAtPath:path];
            }
            if( nc::panel::ShouldShowFolderBriefInfo(item, is_package) ) {
                [self showFolderBriefInfoForItem:item panel:_panel];
                return;
            }
        }
        [_panel cancelPreviewSizeCalculation];
    }

    m_FolderTicket->fetch_add(1, std::memory_order_acq_rel);
    m_FolderPath.clear();
    m_FolderHost.reset();
    if( m_FolderView )
        m_FolderView.hidden = true;
    m_QL.hidden = false;
    [m_QL previewItem:_path.Path() at:_path.Host()];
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
    if( self.window.isKeyWindow ) {
        [NSColor.windowBackgroundColor set];
        NSRectFill(dirtyRect);
    }
    else {
        NSDrawWindowBackground(dirtyRect);
    }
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
    return false;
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
