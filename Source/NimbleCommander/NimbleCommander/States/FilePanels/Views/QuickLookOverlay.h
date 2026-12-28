// Copyright (C) 2013-2021 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once

#include "../PanelPreview.h"
#include "../PanelOverlay.h"
#include <Config/Config.h>
#include <Cocoa/Cocoa.h>

namespace nc::panel {
class QuickLookVFSBridge;
}

NS_ASSUME_NONNULL_BEGIN

@interface NCPanelQLOverlay : NSView <NCPanelPreview, NCPanelOverlay, NSMenuItemValidation>

@property(nonatomic, copy, nullable) void (^onCloseRequested)();
@property(nonatomic, copy, nullable) void (^onReturnFocusRequested)();

- (instancetype)initWithFrame:(NSRect)frameRect
                       bridge:(nc::panel::QuickLookVFSBridge &)_vfs_bridge
                       config:(nc::config::Config &)_config;

- (IBAction)onMainMenuPerformFindAction:(nullable id)_sender;
- (IBAction)onMainMenuPerformFindNextAction:(nullable id)_sender;
- (IBAction)onMainMenuPerformFindPreviousAction:(nullable id)_sender;
- (IBAction)OnFileViewCommand:(nullable id)_sender;
- (void)showStatusMessage:(nullable NSString *)_message;

@end

NS_ASSUME_NONNULL_END
