// Copyright (C) 2013-2025 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once
#import <Cocoa/Cocoa.h>
#import "FilePanelsTabbedHolder.h"

namespace nc::utility {
class ActionsShortcutsManager;
}

namespace nc {
class ThemesManager;
}

@class PanelView;

@interface FilePanelMainSplitView : NSSplitView <NSSplitViewDelegate>

- (id)initWithFrame:(NSRect)_frame NS_UNAVAILABLE;
- (id)initWithFrame:(NSRect)_frame
    actionsShortcutsManager:(const nc::utility::ActionsShortcutsManager &)_actions_shortcuts_manager;
- (id)initWithFrame:(NSRect)_frame
    actionsShortcutsManager:(const nc::utility::ActionsShortcutsManager &)_actions_shortcuts_manager
              themesManager:(nc::ThemesManager &)_themes_manager;

- (void)swapViews;

// Active split ratio: left_width / (full_width - divider_thickness), in (0, 1).
@property(nonatomic, readonly) double splitRatio;

// Switches the remembered split-ratio profile (e.g. "" for dual panels, or an overlay-specific key).
// If no ratio has been recorded for _key yet, initializes it to _default_ratio.
- (void)setActiveRatioKey:(NSString *)_key defaultRatio:(double)_default_ratio;

@property(nonatomic, readonly) bool anyOverlayed;
@property(nonatomic, readonly) bool isLeftOverlayed;
@property(nonatomic, readonly) bool isRightOverlayed;

- (bool)isViewOverlayed:(NSView *)_v;

@property(nonatomic) NSView *leftOverlay;
@property(nonatomic) NSView *rightOverlay;

@property(nonatomic, readonly) FilePanelsTabbedHolder *leftTabbedHolder;
@property(nonatomic, readonly) FilePanelsTabbedHolder *rightTabbedHolder;

@end
