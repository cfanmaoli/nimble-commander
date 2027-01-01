// Copyright (C) 2025 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once

#include <Cocoa/Cocoa.h>
#include <VFS/VFS_fwd.h>
#include <memory>

namespace nc::utility {
class UTIDB;
}

namespace nc::panel {
class QuickLookVFSBridge;
}

namespace nc::vfsicon {
class WorkspaceExtensionIconsCache;
class WorkspaceIconsCache;
} // namespace nc::vfsicon

@interface NCPanelGalleryCentralView : NSView

- (instancetype)init NS_UNAVAILABLE;
- (instancetype)initWithFrame:(NSRect)_frame NS_UNAVAILABLE;
- (instancetype)initWithFrame:(NSRect)_frame
                        UTIDB:(const nc::utility::UTIDB &)_UTIDB
    QLHazardousExtensionsList:(const std::string &)_ql_hazard_list
                  QLVFSBridge:(nc::panel::QuickLookVFSBridge &)_ql_vfs_bridge;
- (instancetype)initWithFrame:(NSRect)_frame
                        UTIDB:(const nc::utility::UTIDB &)_UTIDB
    QLHazardousExtensionsList:(const std::string &)_ql_hazard_list
                  QLVFSBridge:(nc::panel::QuickLookVFSBridge &)_ql_vfs_bridge
          extensionIconsCache:(std::shared_ptr<nc::vfsicon::WorkspaceExtensionIconsCache>)_ext_cache
          workspaceIconsCache:(std::shared_ptr<nc::vfsicon::WorkspaceIconsCache>)_ws_cache;

- (void)showVFSItem:(VFSListingItem)_item;

@property(nonatomic) NSColor *backgroundColor;

@end
