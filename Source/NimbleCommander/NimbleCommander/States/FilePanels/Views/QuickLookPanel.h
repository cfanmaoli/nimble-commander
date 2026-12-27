// Copyright (C) 2013-2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public
// License version 3.
#pragma once

#include <Cocoa/Cocoa.h>
#include <Config/Config.h>
#include "../PanelPreview.h"

namespace nc::panel {
class QuickLookVFSBridge;
}

NS_ASSUME_NONNULL_BEGIN

@interface NCPanelQLPanelAdaptor : NSObject <NCPanelPreview, NSWindowDelegate>

- (instancetype)initWithBridge:(nc::panel::QuickLookVFSBridge &)_vfs_bridge config:(nc::config::Config &)_config;

- (void)showForOwner:(id)_owner parentWindow:(nullable NSWindow *)_parent_window;
- (void)close;
- (void)closeIfOwnedBy:(id)_owner;
- (void)applyTheme;

@property(readonly, nonatomic) bool isVisible;
@property(readonly, nonatomic, weak, nullable) id owner;
@property(readonly, nonatomic) nc::panel::QuickLookVFSBridge &bridge;

@end

NS_ASSUME_NONNULL_END
