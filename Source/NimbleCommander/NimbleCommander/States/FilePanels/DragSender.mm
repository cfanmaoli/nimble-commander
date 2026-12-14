// Copyright (C) 2017-2024 Michael Kazakov. Subject to GNU General Public License version 3.
#include "DragSender.h"
#include "FilesDraggingSource.h"
#include "PanelController.h"
#include <Panel/PanelData.h>
#include <Panel/PanelDataItemVolatileData.h>
#include <Utility/FontExtras.h>
#include <VFS/Native.h>
#include <cmath>

/*//////////////////////////////////////////////////////////////////////////////////////////////////
This is the most obscure Cocoa usage in NC.

Test cases to check if it works:
- drag and drop few images into Messages.app.
  it should show them all in an outgoing message.
- drag and drop a few images/files into Mail.app in a new letter.
  should work as expected
- drag and drop few videos/tracks into VLC player in:
  1) playlist
  2) media library
  should work everywhere as expected
- drag and drop few files into Finder.app.
  should work everywhere as expected

Check table:
 target app        drag from native      drag from vfs
 Messages.app             +                      +
 Mail.app                 +                      -
 VLC.app                  +                      -
 Finder.app               +                      +
 Firefox(drag to Gdrive)  +                      -
 Safari(drag to Gdrive)   +                      -
 Chrome(drag to Gdrive)   +                      -


*///////////////////////////////////////////////////////////////////////////////////////////////////

namespace nc::panel {

static NSArray *BuildImageComponentsForLabel(NSImage *_icon, NSString *_label);
static NSArray *BuildImageComponentsForItem(NSImage *_icon, NSString *_filename);

static NSPasteboardItem *MakePrivateDragPasteboardItem()
{
    NSPasteboardItem *const pb_item = [NSPasteboardItem new];
    [pb_item setData:[NSData data] forType:FilesDraggingSource.privateDragUTI];
    return pb_item;
}

DragSender::DragSender(PanelController *_panel, IconCallback _icon_callback, nc::vfs::NativeHost &_native_vfs)
    : m_Panel(_panel), m_IconCallback(std::move(_icon_callback)), m_NativeHost(_native_vfs)
{
    assert(m_Panel != nullptr);
    assert(m_IconCallback != nullptr);
}

DragSender::~DragSender() = default;

void DragSender::Start(NSView *_from_view, NSEvent *_via_event, int _dragged_panel_item_sorted_index)
{
    auto vfs_items = Impl::ComposeItemsForDragging(_dragged_panel_item_sorted_index, m_Panel.data);
    if( vfs_items.empty() )
        return;

    auto position = [_from_view convertPoint:_via_event.locationInWindow fromView:nil];
    position.x -= 16;
    position.y -= 16;

    const size_t total_count = vfs_items.size();
    const bool allow_external = total_count <= Impl::kMaxExternalDragItems;

    const auto dragging_source = [[FilesDraggingSource alloc] initWithSourceController:m_Panel];
    [dragging_source setItems:std::move(vfs_items) allowExternalDrop:allow_external];

    const auto &items = dragging_source.items;
    NSMutableArray<NSDraggingItem *> *drag_items = nil;

    if( total_count <= Impl::kMaxIndividualVisualDragItems ) {
        drag_items = [[NSMutableArray alloc] initWithCapacity:total_count];
        for( const auto &item : items ) {
            // Native items get direct file URLs from writeURLsPBoard(); only non-native VFS items
            // need NSFilePromiseProvider for asynchronous materialization on external drops.
            const id<NSPasteboardWriting> pasteboard_writer =
                item.Host()->IsNativeFS()
                    ? static_cast<id<NSPasteboardWriting>>(MakePrivateDragPasteboardItem())
                    : static_cast<id<NSPasteboardWriting>>([[PanelDraggingFilePromiseProvider alloc]
                          initWithItem:item
                            nativeHost:m_NativeHost.SharedPtr()]);

            NSDraggingItem *const drag_item = [[NSDraggingItem alloc] initWithPasteboardWriter:pasteboard_writer];
            drag_item.draggingFrame = NSMakeRect(std::floor(position.x), std::floor(position.y), 32, 32);

            NSImage *const icon = m_IconCallback(item);
            NSString *const filename = item.FilenameNS();
            drag_item.imageComponentsProvider = ^{
              return BuildImageComponentsForItem(icon, filename);
            };

            [drag_items addObject:drag_item];
            position.y -= 16;
        }
    }
    else {
        // Large selection: build a single compact summary drag card to avoid rendering thousands of
        // NSImage bitmaps on the main thread. For <= kMaxExternalDragItems non-native VFS items,
        // still attach file promise writers without visual components so external drops keep working.
        NSImage *const lead_icon = m_IconCallback(items.front());
        NSString *const summary_label = [NSString
            stringWithFormat:NSLocalizedString(@"%zu items", "Drag badge label when dragging many items at once"),
                             total_count];

        const bool attach_vfs_promises = allow_external && !dragging_source.areAllHostsNative;
        if( attach_vfs_promises ) {
            drag_items = [[NSMutableArray alloc] initWithCapacity:total_count];
            for( size_t idx = 0; idx < total_count; ++idx ) {
                const auto &item = items[idx];
                const id<NSPasteboardWriting> writer =
                    item.Host()->IsNativeFS()
                        ? static_cast<id<NSPasteboardWriting>>(MakePrivateDragPasteboardItem())
                        : static_cast<id<NSPasteboardWriting>>([[PanelDraggingFilePromiseProvider alloc]
                              initWithItem:item
                                nativeHost:m_NativeHost.SharedPtr()]);
                NSDraggingItem *const drag_item = [[NSDraggingItem alloc] initWithPasteboardWriter:writer];
                drag_item.draggingFrame = NSMakeRect(std::floor(position.x), std::floor(position.y), 32, 32);
                if( idx == 0 ) {
                    drag_item.imageComponentsProvider = ^{
                      return BuildImageComponentsForLabel(lead_icon, summary_label);
                    };
                }
                else {
                    drag_item.imageComponentsProvider = ^NSArray<NSDraggingImageComponent *> *
                    {
                        return @[];
                    };
                }
                [drag_items addObject:drag_item];
            }
        }
        else {
            drag_items = [[NSMutableArray alloc] initWithCapacity:1];
            NSDraggingItem *const summary_item =
                [[NSDraggingItem alloc] initWithPasteboardWriter:MakePrivateDragPasteboardItem()];
            summary_item.draggingFrame = NSMakeRect(std::floor(position.x), std::floor(position.y), 32, 32);
            summary_item.imageComponentsProvider = ^{
              return BuildImageComponentsForLabel(lead_icon, summary_label);
            };
            [drag_items addObject:summary_item];
        }
    }

    const auto session = [_from_view beginDraggingSessionWithItems:drag_items event:_via_event source:dragging_source];
    if( session ) {
        if( allow_external )
            [dragging_source writeURLsPBoard:session.draggingPasteboard];
        [NSApp preventWindowOrdering];
    }
}

std::vector<VFSListingItem> DragSender::Impl::ComposeItemsForDragging(int _sorted_pos, const data::Model &_data)
{
    const auto dragged_item = _data.EntryAtSortPosition(_sorted_pos);
    if( !dragged_item || dragged_item.IsDotDot() )
        return {};

    const auto dragged_item_vd = _data.VolatileDataAtSortPosition(_sorted_pos);

    std::vector<VFSListingItem> items;

    if( !dragged_item_vd.is_selected() )
        items.emplace_back(dragged_item); // drag only clicked item
    else
        items = _data.SelectedEntriesSorted(); // drag all selected items

    return items;
}

static NSDraggingImageComponent *BuildIconComponent(NSImage *_icon)
{
    if( _icon == nil )
        return nil;
    const auto icon_image = static_cast<NSImage *>(_icon.copy);
    const auto key = NSDraggingImageComponentIconKey;
    icon_image.size = NSMakeSize(16, 16);

    const auto component = [NSDraggingImageComponent draggingImageComponentWithKey:key];
    component.frame = NSMakeRect(0, 0, 16, 16);
    component.contents = icon_image;

    return component;
}

static void DrawRoundedRect(NSImage *_context)
{
    const auto sz = _context.size;
    const auto r = std::floor(sz.height / 2);
    const auto rect = NSMakeRect(0, 0, sz.width, sz.height);
    const auto bezier_path = [NSBezierPath bezierPathWithRoundedRect:rect xRadius:r yRadius:r];
    [NSColor.blueColor set];
    [bezier_path fill];
}

static NSDraggingImageComponent *
BuildLabelComponent(NSString *_label, NSFont *_font, const utility::FontGeometryInfo &_fi)
{
    const auto key = NSDraggingImageComponentLabelKey;
    const auto max_label_width = 250.;
    const auto height = _fi.LineHeight();

    static const auto attributes = [&] {
        NSMutableParagraphStyle *const item_text_pstyle = [NSMutableParagraphStyle new];
        item_text_pstyle.alignment = NSTextAlignmentLeft;
        item_text_pstyle.lineBreakMode = NSLineBreakByTruncatingMiddle;
        const auto attrs = @{
            NSFontAttributeName: _font,
            NSForegroundColorAttributeName: NSColor.whiteColor,
            NSParagraphStyleAttributeName: item_text_pstyle
        };
        return attrs;
    }();

    NSString *const text = _label ?: @"";
    const auto estimated_label_bounds = [text boundingRectWithSize:NSMakeSize(max_label_width, 0)
                                                           options:0
                                                        attributes:attributes];
    const auto label_width = std::min(max_label_width, std::ceil(estimated_label_bounds.size.width)) + height;

    const auto label_image = [[NSImage alloc] initWithSize:CGSizeMake(label_width, height)];

    [label_image lockFocus];
    DrawRoundedRect(label_image);
    [text drawWithRect:NSMakeRect(std::floor(height / 2), _fi.Descent(), label_width - height, 0)
               options:0
            attributes:attributes];
    [label_image unlockFocus];

    const auto label_component = [NSDraggingImageComponent draggingImageComponentWithKey:key];
    label_component.frame = NSMakeRect(17, 0, label_image.size.width, label_image.size.height);
    label_component.contents = label_image;

    return label_component;
}

static NSArray *BuildImageComponentsForLabel(NSImage *_icon, NSString *_label)
{
    static const auto font = [NSFont systemFontOfSize:13];
    static const utility::FontGeometryInfo font_info{(__bridge CTFontRef)font};

    if( _label == nil )
        return nil;

    const auto label_component = BuildLabelComponent(_label, font, font_info);
    assert(label_component != nil);

    const auto icon_component = BuildIconComponent(_icon);
    if( icon_component != nil )
        return @[icon_component, label_component];
    else
        return @[label_component];
}

static NSArray *BuildImageComponentsForItem(NSImage *_icon, NSString *_filename)
{
    return BuildImageComponentsForLabel(_icon, _filename);
}

} // namespace nc::panel
