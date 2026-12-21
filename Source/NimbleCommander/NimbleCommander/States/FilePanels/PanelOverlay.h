// Copyright (C) 2026 Nimble Commander-Fork contributors. Subject to GNU General Public License version 3.
#pragma once

#include <Cocoa/Cocoa.h>
#include <cstdint>

@class FilePanelMainSplitView;
@class PanelController;

extern NSString *const NCPanelOverlayIdentifierQuickLook;
extern NSString *const NCPanelOverlayIdentifierSystemOverview;
extern NSString *const NCPanelOverlayIdentifierTerminal;
extern NSString *const NCPanelOverlayIdentifierFileCollector;

enum NCPanelOverlaySide : uint8_t {
    NCPanelOverlaySideLeft = 0,
    NCPanelOverlaySideRight = 1,
};

enum NCPanelOverlayTabSwitchPolicy : uint8_t {
    // Dismiss the overlay when switching tabs (e.g. QuickLook preview or system overview).
    NCPanelOverlayTabSwitchDismiss = 0,
    // Keep the overlay open when switching tabs on the owner side and rebind it to the newly active tab
    // (e.g. opposite-panel terminal, virtual file collector, directory tree).
    NCPanelOverlayTabSwitchFollowOwner = 1,
};

@protocol NCPanelOverlay <NSObject>

// Stable identifier used for lookup, toggling, caching, and split-ratio profiling.
@property(nonatomic, readonly) NSString *overlayIdentifier;

// The NSView hosted in FilePanelMainSplitView's opposite slot.
@property(nonatomic, readonly) NSView *overlayView;

// Whether this overlay can receive keyboard focus (Tab / Ctrl+Tab toggles between owner panel and overlay).
@property(nonatomic, readonly) bool overlayAcceptsFocus;

// How this overlay behaves when the user switches tabs.
@property(nonatomic, readonly) NCPanelOverlayTabSwitchPolicy overlayTabSwitchPolicy;

@optional

// Whether transient overlays (QuickLook, System Overview) are refused while this overlay occupies the slot.
@property(nonatomic, readonly) bool overlayProtectsSlotFromTransientOverlays;

// Whether a transient overlay (e.g. QuickLook via Space) temporarily suspends this overlay and
// restores it automatically once the transient overlay is dismissed.
@property(nonatomic, readonly) bool overlaySuspendsForTransientOverlays;

// Optional split-ratio profile key (e.g. @"directory_tree"). Return nil to share the standard dual-pane ratio.
@property(nonatomic, readonly) NSString *overlaySplitRatioKey;

// Default fraction of split view width occupied by this overlay when overlaySplitRatioKey has no saved ratio yet
// (e.g. 0.28 for a directory tree -> left width 0.28 when on left, 0.72 when on right). Defaults to 0.5.
@property(nonatomic, readonly) double overlayDefaultWidthFraction;

// Moves keyboard focus into this overlay (invoked when overlayAcceptsFocus is true).
- (void)focusOverlay;

// Lifecycle hooks invoked on the main thread by NCPanelOverlayHost.
- (void)overlayDidAttachToOwner:(PanelController *)_owner onSide:(NCPanelOverlaySide)_side;
- (void)overlayDidChangeOwner:(PanelController *)_new_owner;
- (void)overlayDidDetach;

// Owner panel change notifications dispatched when this overlay is active.
- (void)overlayOwnerDidChangeDirectory:(PanelController *)_owner;
- (void)overlayOwnerDidChangeSelection:(PanelController *)_owner;

// Called before window close so overlays drain background threads, PTYs, or observers on the main thread.
- (void)teardownOverlay;

@end

// Coordinates the single active opposite-panel overlay slot on top of FilePanelMainSplitView,
// including mutual exclusion, per-overlay split-ratio profiles, tab-switch policy, session caching,
// and unified window-close teardown.
@interface NCPanelOverlayHost : NSObject

- (instancetype)init NS_UNAVAILABLE;
- (instancetype)initWithSplitView:(FilePanelMainSplitView *)_split_view;

@property(nonatomic, readonly) id<NCPanelOverlay> activeOverlay;
@property(nonatomic, readonly) NSString *activeOverlayIdentifier;
@property(nonatomic, readonly) NCPanelOverlaySide overlaySide;
@property(nonatomic, readonly) PanelController *ownerPanel;
@property(nonatomic, readonly) bool hasActiveOverlay;
@property(nonatomic, readonly) bool hasFocusableOverlay;
@property(nonatomic, readonly) bool allowsTransientOverlay;

- (id<NCPanelOverlay>)overlayWithIdentifier:(NSString *)_identifier;
- (id<NCPanelOverlay>)suspendedOverlayWithIdentifier:(NSString *)_identifier;
- (bool)isOverlayActiveOrSuspendedWithIdentifier:(NSString *)_identifier;

// Optional window-scoped session cache so hidden overlays (e.g. terminal, file collector, directory tree)
// preserve their live state across show/hide cycles and are torn down uniformly on window close.
- (id<NCPanelOverlay>)cachedOverlayForIdentifier:(NSString *)_identifier;
- (void)setCachedOverlay:(id<NCPanelOverlay>)_overlay forIdentifier:(NSString *)_identifier;
- (void)removeCachedOverlayForIdentifier:(NSString *)_identifier;

- (bool)showOverlay:(id<NCPanelOverlay>)_overlay
             onSide:(NCPanelOverlaySide)_side
              owner:(PanelController *)_owner
          transient:(bool)_transient;

- (void)dismissActiveOverlay;
- (void)dismissOverlayIfIdentifier:(NSString *)_identifier;
- (void)dismissOverlayOnSide:(NCPanelOverlaySide)_side;
- (void)dismissTransientOverlayForOwner:(PanelController *)_owner;

- (void)handleTabSwitchToPanel:(PanelController *)_panel onSide:(NCPanelOverlaySide)_panel_side;
- (void)notifyOwnerDidChangeDirectory:(PanelController *)_panel;
- (void)notifyOwnerDidChangeSelection:(PanelController *)_panel;

- (void)teardownAllOverlays;

@end
