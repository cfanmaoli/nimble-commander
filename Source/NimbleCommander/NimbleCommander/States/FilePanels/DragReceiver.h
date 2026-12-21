// Copyright (C) 2017-2022 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once
#include <VFS/VFS.h>
#include <Cocoa/Cocoa.h>
#include <functional>
#include <optional>
#include <string>
#include <vector>

@class PanelController;
@class FilesDraggingSource;

namespace nc::ops {
class Operation;
}

namespace nc::vfs {
class NativeHost;
}

namespace nc::utility {
class NativeFSManager;
}

namespace nc::panel {

// STA design - use in the main thread only
class DragReceiver
{
public:
    DragReceiver(PanelController *_target,
                 id<NSDraggingInfo> _dragging,
                 int _dragging_over_index, // -1 index means "whole" panel
                 nc::utility::NativeFSManager &_native_fs_man,
                 nc::vfs::NativeHost &_native_host,
                 bool _shield_subfolders = false,
                 std::optional<bool> _allow_dragging_into_folders = std::nullopt);
    ~DragReceiver();

    NSDragOperation Validate();
    bool Receive();
    static NSArray<NSString *> *AcceptedUTIs();
    [[nodiscard]] static bool ShouldShieldSubfolders(NSEventModifierFlags _modifiers) noexcept;

    // Attaches item-status tracking to a move operation and invokes _callback on the main queue
    // with the top-level native source paths verified both Processed and absent (ENOENT) on disk.
    static void AttachVerifiedMoveCallback(nc::ops::Operation &_operation,
                                           const std::vector<VFSListingItem> &_source_items,
                                           std::function<void(std::vector<std::string>)> _callback);

private:
    [[nodiscard]] std::pair<NSDragOperation, int> ValidateOperation() const;
    [[nodiscard]] vfs::VFSPath ComposeDestination() const;
    [[nodiscard]] std::pair<NSDragOperation, int> ScanLocalSource(FilesDraggingSource *_source,
                                                                  const vfs::VFSPath &_dest) const;
    [[nodiscard]] std::pair<NSDragOperation, int> ScanURLsSource(NSArray<NSURL *> *_urls,
                                                                 const vfs::VFSPath &_dest) const;
    [[nodiscard]] std::pair<NSDragOperation, int> ScanURLsPromiseSource(const vfs::VFSPath &_dest) const;
    [[nodiscard]] NSDragOperation BuildOperationForLocal(FilesDraggingSource *_source,
                                                         const vfs::VFSPath &_destination) const;
    [[nodiscard]] static NSDragOperation ResolveLocalOperation(FilesDraggingSource *_source,
                                                               const vfs::VFSPath &_destination,
                                                               NSDragOperation _mask,
                                                               nc::utility::NativeFSManager &_native_fs_manager);
    [[nodiscard]] NSDragOperation BuildOperationForURLs(NSArray<NSURL *> *_source,
                                                        const vfs::VFSPath &_destination) const;
    bool PerformWithLocalSource(FilesDraggingSource *_source, const vfs::VFSPath &_dest);
    bool PerformWithURLsSource(NSArray<NSURL *> *_source, const vfs::VFSPath &_dest);
    bool PerformWithURLsPromiseSource(const vfs::VFSPath &_dest);

    PanelController *m_Target;
    id<NSDraggingInfo> m_Dragging;
    NSDragOperation m_DraggingOperationsMask;
    int m_DraggingOverIndex;
    VFSListingItem m_ItemUnderDrag; // may be nullptr for whole panel
    bool m_DraggingOverDirectory;
    bool m_ShieldSubfolders;
    std::optional<bool> m_AllowDraggingIntoFoldersOverride;
    nc::utility::NativeFSManager &m_NativeFSManager;
    nc::vfs::NativeHost &m_NativeHost;
};

} // namespace nc::panel
