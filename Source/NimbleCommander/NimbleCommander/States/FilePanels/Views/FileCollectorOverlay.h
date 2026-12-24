// Copyright (C) 2026 NC Fork contributors. Subject to GNU General Public License version 3.
#pragma once

#include "../PanelOverlay.h"
#include <VFS/VFS_fwd.h>
#include <Cocoa/Cocoa.h>
#include <memory>
#include <string>
#include <vector>

namespace nc {
class ThemesManager;
}

namespace nc::config {
class Config;
}

namespace nc::panel {
class FileCollectorStorage;
}

namespace nc::vfs {
class NativeHost;
}

@interface FileCollectorOverlay : NSView <NCPanelOverlay, NSMenuItemValidation>

- (instancetype)init NS_UNAVAILABLE;
- (instancetype)initWithFrame:(NSRect)_frame NS_UNAVAILABLE;
- (instancetype)initWithFrame:(NSRect)_frame
                      storage:(std::shared_ptr<nc::panel::FileCollectorStorage>)_storage
                   nativeHost:(nc::vfs::NativeHost &)_native_host
                themesManager:(nc::ThemesManager &)_themes_manager;
- (instancetype)initWithFrame:(NSRect)_frame
                      storage:(std::shared_ptr<nc::panel::FileCollectorStorage>)_storage
                   nativeHost:(nc::vfs::NativeHost &)_native_host
                themesManager:(nc::ThemesManager &)_themes_manager
                       config:(nc::config::Config &)_config;

// Adds items to the active collection, skipping non-native entries and showing a brief notice when appropriate.
- (void)addListingItems:(const std::vector<VFSListingItem> &)_items;

// Refreshes visual state from the current storage snapshot (safe to call from main thread).
- (void)reloadAll;

// Applies current theme colors and redraws (also called automatically on theme notifications).
- (void)applyTheme;

@end
