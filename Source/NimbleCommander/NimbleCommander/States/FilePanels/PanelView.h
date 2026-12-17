// Copyright (C) 2013-2025 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once

#include <VFS/VFS.h>
#include <VFSIcon/IconRepository.h>
#include "PanelViewTypes.h"
#include "PanelViewLayoutSupport.h"

#include <any>
#include <memory>
#include <Cocoa/Cocoa.h>

@protocol PanelViewDelegate;
@protocol NCPanelViewKeystrokeSink;
@class NCPanelControllerActionsDispatcher;
@class PanelView;
@class NCPanelViewHeader;
@class NCPanelViewFooter;
@class NCPanelBriefView;
@class NCPanelGalleryView;
@class NCPanelListView;

namespace nc::vfs {
class NativeHost;
}

namespace nc::utility {
class ActionsShortcutsManager;
}

namespace nc::panel {
namespace data {
struct ItemVolatileData;
class Model;
} // namespace data

struct PresentationFactory {
    std::function<NCPanelBriefView *(NSRect, nc::vfsicon::IconRepository &)> create_brief_view;
    std::function<NCPanelListView *(NSRect, nc::vfsicon::IconRepository &)> create_list_view;
    std::function<NCPanelGalleryView *(NSRect, nc::vfsicon::IconRepository &)> create_gallery_view;
};

} // namespace nc::panel

@interface PanelView : NSView <NSDraggingDestination>
@property(nonatomic) id<PanelViewDelegate> delegate;

/**
 * Means that window is key and view is the first responder. KVO-compatible.
 */
@property(nonatomic, readonly) bool active;
@property(nonatomic) int curpos;                    // will call EnsureCursorIsVisible implicitly on set
@property(nonatomic, readonly) VFSListingItem item; // return an item at current cursor position if any or nullptr
@property(nonatomic, readonly) const nc::panel::data::ItemVolatileData
    &item_vd; // will return default-initialized default shared stub if there's no current item
@property(nonatomic) nc::panel::data::Model *data;
@property(nonatomic, readonly) NSString *headerTitle; // KVO-bound
@property(nonatomic, readonly) int headerBarHeight;
@property(nonatomic, readonly) NSProgressIndicator *busyIndicator;
@property(nonatomic, readonly) NCPanelViewHeader *headerView;
@property(nonatomic, weak) NCPanelControllerActionsDispatcher *actionsDispatcher;

- (id)initWithFrame:(NSRect)frame
             iconRepository:(std::unique_ptr<nc::vfsicon::IconRepository>)_icon_repository
    actionsShortcutsManager:(const nc::utility::ActionsShortcutsManager &)_actions_shortcuts_manager
                  nativeVFS:(nc::vfs::NativeHost &)_native_vfs // this dependency is weird
                     header:(NCPanelViewHeader *)_header
                     footer:(NCPanelViewFooter *)_footer
        presentationFactory:(const nc::panel::PresentationFactory &)_factory;

/**
 * called by controlled when a directory has been entirely changed in PanelData.
 * possibly focusing some file, may be "".
 */
- (void)panelChangedWithFocusedFilename:(const std::string &)_focused_filename loadPreviousState:(bool)_load;

/**
 * called by controller to inform that internals of panel data object has changed (possibly reloaded).
 * should be called before directoryChanged.
 * volatileDataChanged will be triggered automatically.
 */
- (void)dataUpdated;

- (void)dataSortingHasChanged;

- (void)volatileDataChanged;

- (void)savePathState;
- (void)loadPathState;

/**
 * Configure and bring the popover to the screen.
 */
- (NSPopover *)showPopoverUnderPathBarWithView:(NSViewController *)_view andDelegate:(id<NSPopoverDelegate>)_delegate;

- (void)startFieldEditorRenaming;
- (void)discardFieldEditor;
@property(nonatomic, readonly) bool isFieldEditorActive;

// Encodes a layout of the currently active presentation mode as PanelViewLayout's variant
- (nc::panel::PanelViewLayout::LayoutVariant)presentationLayout;
- (void)setPresentationLayout:(const nc::panel::PanelViewLayout &)_layout;

// Returns a frame of the view representing the item at the specified sorted position.
// Will return std::nullopt if the position is invalid.
- (std::optional<NSRect>)frameOfItemAtSortPos:(int)_sorted_position;

// Exact viewport offset for append-only streaming updates.
- (NSPoint)viewportScrollPosition;
- (void)restoreViewportScrollPosition:(NSPoint)_position;

// The name of the item currently shown at the top of the viewport, if there is one. Views that
// cannot answer return std::nullopt. Used to keep the scroll position stable when the listing
// under the view is extended or replaced.
- (std::optional<std::string>)topVisibleItemName;

// Scrolls the view so that the item with the given name sits at the top of the viewport. Does
// nothing if the item is not there anymore.
- (void)scrollToTopItemNamed:(std::string_view)_filename;

/*
 * PanelView implementation hooks.
 * Later: add hit-test info flags here.
 * _sorted_index==-1 means no specific item, i.e. free view area.
 */
- (void)panelItem:(int)_sorted_index mouseDown:(NSEvent *)_event;
- (void)panelItem:(int)_sorted_index mouseDragged:(NSEvent *)_event;
- (void)panelItem:(int)_sorted_index fieldEditor:(NSEvent *)_event;
@property(nonatomic, readonly) uint64_t dataUpdateGeneration;
- (void)panelItem:(int)_sorted_index
           fieldEditor:(NSEvent *)_event
      expectedFilename:(const std::string &)_filename
     expectedDirectory:(const std::string &)_directory
          expectedHost:(const VFSHost *)_host
    expectedGeneration:(uint64_t)_generation;
- (void)panelItem:(int)_sorted_index dblClick:(NSEvent *)_event;
- (NSDragOperation)panelItem:(int)_sorted_index operationForDragging:(id<NSDraggingInfo>)_dragging;
- (bool)panelItem:(int)_sorted_index performDragOperation:(id<NSDraggingInfo>)_dragging;
@property(nonatomic, readonly) bool isDragFolderShieldActive;
- (void)panelDragHoverItemView:(NSView *)_item_view containerView:(NSView *)_container_view;
- (void)panelDragHoverContainerView:(NSView *)_container_view;
- (void)panelDragExitView:(NSView *)_view;
- (void)panelDragEnded;
- (void)notifyAboutPresentationLayoutChange;

- (NSMenu *)panelItem:(int)_sorted_index menuForForEvent:(NSEvent *)_event;

+ (NSArray *)acceptedDragAndDropTypes;

- (void)addKeystrokeSink:(id<NCPanelViewKeystrokeSink>)_sink;
- (void)removeKeystrokeSink:(id<NCPanelViewKeystrokeSink>)_sink;

@end

/**
 * An NSScrollView that enforces translucent overlay scrollbars with autohiding,
 * preventing space-consuming legacy scrollbar tracks when an external mouse is
 * attached or system scroller preferences change.
 */
@interface NCPanelOverlayScrollView : NSScrollView
@end

/**
 * Displays a non-activating, click-through frosted expansion pill revealing the full filename
 * when hovering over a truncated filename in List, Brief, or Gallery panel views.
 */
@interface NCPanelFilenameHoverController : NSObject

+ (instancetype)shared;

- (void)scheduleForAnchorView:(NSView *)_anchor_view
                   anchorRect:(NSRect)_anchor_rect_in_view
                     filename:(NSString *)_filename
                         font:(NSFont *)_font
                   alignAbove:(bool)_align_above;

- (void)cancelForAnchorView:(NSView *)_anchor_view;
- (void)hideImmediately;

@end
