// Copyright (C) 2017-2020 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once

#include <VFS/VFSDeclarations.h>
#include <VFS/Native.h>
#include <Cocoa/Cocoa.h>
#include <functional>
#include <string>
#include <vector>

@class FilesDraggingSource;
@class PanelController;

namespace nc::panel {

namespace data {
class Model;
}

class DragSender
{
public:
    using IconCallback = std::function<NSImage *(const VFSListingItem &_item)>;

    DragSender(PanelController *_panel, IconCallback _icon_callback, nc::vfs::NativeHost &_native_vfs);
    ~DragSender();

    void Start(NSView *_from_view, NSEvent *_via_event, int _dragged_panel_item_sorted_index);

    // Starts a drag session using the shared floating pill card and pasteboard wiring.
    // Reused by FileCollectorOverlay so drag visuals match file panels identically.
    static FilesDraggingSource *
    StartWithItems(NSView *_from_view,
                   NSEvent *_via_event,
                   PanelController *_source_controller,
                   std::vector<VFSListingItem> _vfs_items,
                   const VFSListingItem &_lead_item,
                   const IconCallback &_icon_callback,
                   nc::vfs::NativeHost &_native_vfs,
                   bool _prefers_copy_by_default = false,
                   std::function<void(std::vector<std::string>)> _on_move_completed = nullptr);

    struct Impl {
        static constexpr size_t kMaxExternalDragItems = 2000;
        static std::vector<VFSListingItem> ComposeItemsForDragging(int _sorted_pos, const data::Model &_data);
    };

private:
    PanelController *m_Panel;
    IconCallback m_IconCallback;
    nc::vfs::NativeHost &m_NativeHost;
};

} // namespace nc::panel
