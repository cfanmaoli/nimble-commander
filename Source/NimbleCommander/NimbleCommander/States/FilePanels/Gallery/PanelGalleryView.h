// Copyright (C) 2025 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once

#include "../PanelViewImplementationProtocol.h"
#include "Layout.h"
#include <VFSIcon/IconRepository.h>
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

@class PanelView;

@interface NCPanelGalleryView
    : NSView <NCPanelViewPresentationProtocol, NSCollectionViewDelegate, NSCollectionViewDataSource>

- (instancetype)init NS_UNAVAILABLE;
- (instancetype)initWithFrame:(NSRect)_frame NS_UNAVAILABLE;
- (instancetype)initWithFrame:(NSRect)_frame
               iconRepository:(nc::vfsicon::IconRepository &)_ir
                        UTIDB:(const nc::utility::UTIDB &)_UTIDB
                  QLVFSBridge:(nc::panel::QuickLookVFSBridge &)_ql_vfs_bridge;
- (instancetype)initWithFrame:(NSRect)_frame
               iconRepository:(nc::vfsicon::IconRepository &)_ir
                        UTIDB:(const nc::utility::UTIDB &)_UTIDB
                  QLVFSBridge:(nc::panel::QuickLookVFSBridge &)_ql_vfs_bridge
          extensionIconsCache:(std::shared_ptr<nc::vfsicon::WorkspaceExtensionIconsCache>)_ext_cache
          workspaceIconsCache:(std::shared_ptr<nc::vfsicon::WorkspaceIconsCache>)_ws_cache;

@property(nonatomic) nc::panel::PanelGalleryViewLayout galleryLayout;

// Provides access to the parent PanelView that contains this gallery view.
@property(nonatomic, readonly) PanelView *panelView;

@end
