// Copyright (C) 2017-2024 Michael Kazakov. Subject to GNU General Public License version 3.
#include "DragSender.h"
#include "FilesDraggingSource.h"
#include "PanelController.h"
#include <Panel/PanelData.h>
#include <Panel/PanelDataItemVolatileData.h>
#include <VFS/Native.h>
#include <algorithm>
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

static NSArray *
BuildImageComponentsForCard(NSImage *_icon, NSString *_label, size_t _badge_count, NSAppearance *_appearance);

namespace {
constexpr CGFloat kShadowPad = 8.0;
constexpr CGFloat kPillHeight = 24.0;
constexpr CGFloat kCornerRadius = 7.0;
constexpr CGFloat kIconSize = 16.0;
constexpr CGFloat kPaddingLeft = 8.0;
constexpr CGFloat kIconTextGap = 6.0;
constexpr CGFloat kPaddingRight = 10.0;
constexpr CGFloat kPaddingRightWithBadge = 6.0;
constexpr CGFloat kTextBadgeGap = 6.0;
constexpr CGFloat kBadgeHeight = 16.0;
constexpr CGFloat kBadgePadX = 5.0;
constexpr CGFloat kMaxTextWidth = 190.0;
constexpr CGFloat kMaxTextWidthWithBadge = 160.0;
constexpr CGFloat kMinPillWidth = 48.0;
constexpr CGFloat kCursorOffsetRight = 12.0;
constexpr CGFloat kCursorOffsetBelow = 20.0;
constexpr CGFloat kDefaultDraggingFrameWidth = 120.0;
} // namespace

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
    const auto clicked_item = m_Panel.data.EntryAtSortPosition(_dragged_panel_item_sorted_index);
    auto vfs_items = Impl::ComposeItemsForDragging(_dragged_panel_item_sorted_index, m_Panel.data);
    if( vfs_items.empty() )
        return;
    const auto &lead_item = clicked_item ? clicked_item : vfs_items.front();
    StartWithItems(
        _from_view, _via_event, m_Panel, std::move(vfs_items), lead_item, m_IconCallback, m_NativeHost, false, nullptr);
}

FilesDraggingSource *DragSender::StartWithItems(NSView *_from_view,
                                                NSEvent *_via_event,
                                                PanelController *_source_controller,
                                                std::vector<VFSListingItem> _vfs_items,
                                                const VFSListingItem &_lead_item,
                                                const IconCallback &_icon_callback,
                                                nc::vfs::NativeHost &_native_vfs,
                                                bool _prefers_copy_by_default,
                                                std::function<void(std::vector<std::string>)> _on_move_completed)
{
    if( _vfs_items.empty() )
        return nil;

    const NSPoint cursor = [_from_view convertPoint:_via_event.locationInWindow fromView:nil];
    const CGFloat origin_x = std::floor(cursor.x + kCursorOffsetRight);
    const CGFloat origin_y = _from_view.isFlipped ? std::floor(cursor.y + kCursorOffsetBelow)
                                                  : std::floor(cursor.y - kCursorOffsetBelow - kPillHeight);
    const NSRect drag_frame = NSMakeRect(origin_x, origin_y, kDefaultDraggingFrameWidth, kPillHeight);

    NSAppearance *const appearance = _from_view.effectiveAppearance ?: NSApp.effectiveAppearance;

    const size_t total_count = _vfs_items.size();
    const bool allow_external = total_count <= Impl::kMaxExternalDragItems;

    const auto dragging_source = [[FilesDraggingSource alloc] initWithSourceController:_source_controller];
    dragging_source.prefersCopyByDefault = _prefers_copy_by_default;
    dragging_source.onMoveCompleted = std::move(_on_move_completed);
    [dragging_source setItems:std::move(_vfs_items) allowExternalDrop:allow_external];

    const auto &items = dragging_source.items;
    const auto &effective_lead = _lead_item ? _lead_item : items.front();
    NSImage *const lead_icon = _icon_callback ? _icon_callback(effective_lead) : nil;
    NSString *const card_label = effective_lead.DisplayNameNS();
    const size_t badge_count = total_count > 1 ? total_count : 0;

    // Always render a single compact floating pill card (O(1) bitmap work and minimal target obstruction).
    // For <= kMaxExternalDragItems, provide 1-to-1 NSDraggingItem pasteboard writers so AppKit pairs each
    // drag item with its pasteboard entry and external apps using enumerateDraggingItemsWithOptions: (e.g.
    // Movist Pro) receive every file URL or promise without a pasteboard/drag-item count mismatch.
    NSMutableArray<NSDraggingItem *> *drag_items = nil;
    if( allow_external ) {
        drag_items = [[NSMutableArray alloc] initWithCapacity:total_count];
        for( size_t idx = 0; idx < total_count; ++idx ) {
            const auto &item = items[idx];
            id<NSPasteboardWriting> writer = nil;
            if( item.Host()->IsNativeFS() ) {
                const std::string path = item.Path();
                NSURL *const url = [NSURL fileURLWithFileSystemRepresentation:path.c_str()
                                                                  isDirectory:item.IsDir()
                                                                relativeToURL:nil];
                if( url != nil ) {
                    writer = (idx == 0) ? static_cast<id<NSPasteboardWriting>>([[PanelDraggingFileURLWriter alloc]
                                                    initWithURL:url
                                              includePrivateUTI:true])
                                        : static_cast<id<NSPasteboardWriting>>(url);
                }
                else {
                    writer = MakePrivateDragPasteboardItem();
                }
            }
            else {
                writer = [[PanelDraggingFilePromiseProvider alloc] initWithItem:item
                                                                     nativeHost:_native_vfs.SharedPtr()];
            }
            NSDraggingItem *const drag_item = [[NSDraggingItem alloc] initWithPasteboardWriter:writer];
            drag_item.draggingFrame = drag_frame;
            if( idx == 0 ) {
                drag_item.imageComponentsProvider = ^{
                  return BuildImageComponentsForCard(lead_icon, card_label, badge_count, appearance);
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
        NSDraggingItem *const card_item =
            [[NSDraggingItem alloc] initWithPasteboardWriter:MakePrivateDragPasteboardItem()];
        card_item.draggingFrame = drag_frame;
        card_item.imageComponentsProvider = ^{
          return BuildImageComponentsForCard(lead_icon, card_label, badge_count, appearance);
        };
        [drag_items addObject:card_item];
    }

    const auto session = [_from_view beginDraggingSessionWithItems:drag_items event:_via_event source:dragging_source];
    if( session ) {
        session.draggingFormation = NSDraggingFormationNone;
        [NSApp preventWindowOrdering];
        return dragging_source;
    }
    return nil;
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

static NSRect AspectFitRect(NSImage *_image, NSRect _bounds)
{
    const NSSize size = _image.size;
    if( size.width <= 0 || size.height <= 0 )
        return _bounds;
    const CGFloat scale = std::min(_bounds.size.width / size.width, _bounds.size.height / size.height);
    const NSSize fitted = NSMakeSize(size.width * scale, size.height * scale);
    return NSMakeRect(
        NSMidX(_bounds) - (fitted.width / 2.0), NSMidY(_bounds) - (fitted.height / 2.0), fitted.width, fitted.height);
}

static NSArray *
BuildImageComponentsForCard(NSImage *_icon, NSString *_label, size_t _badge_count, NSAppearance *_appearance)
{
    if( _label == nil )
        return nil;

    NSAppearance *const effective_appearance =
        _appearance ?: (NSApp.effectiveAppearance ?: [NSAppearance appearanceNamed:NSAppearanceNameAqua]);
    const NSAppearanceName matched =
        [effective_appearance bestMatchFromAppearancesWithNames:@[NSAppearanceNameAqua, NSAppearanceNameDarkAqua]];
    const bool is_dark = [matched isEqualToString:NSAppearanceNameDarkAqua];

    NSColor *const fill_color =
        is_dark ? [NSColor colorWithWhite:0.17 alpha:0.84] : [NSColor colorWithWhite:0.99 alpha:0.86];
    NSColor *const border_color =
        is_dark ? [NSColor colorWithWhite:1.0 alpha:0.18] : [NSColor colorWithWhite:0.0 alpha:0.14];
    NSColor *const text_color =
        is_dark ? [NSColor colorWithWhite:0.95 alpha:1.0] : [NSColor colorWithWhite:0.10 alpha:1.0];
    NSColor *const shadow_color =
        is_dark ? [NSColor colorWithWhite:0.0 alpha:0.40] : [NSColor colorWithWhite:0.0 alpha:0.18];

    NSFont *const font = [NSFont systemFontOfSize:12.5 weight:NSFontWeightMedium];
    NSMutableParagraphStyle *const pstyle = [NSMutableParagraphStyle new];
    pstyle.alignment = NSTextAlignmentLeft;
    pstyle.lineBreakMode = NSLineBreakByTruncatingMiddle;
    NSDictionary<NSAttributedStringKey, id> *const attrs = @{
        NSFontAttributeName: font,
        NSForegroundColorAttributeName: text_color,
        NSParagraphStyleAttributeName: pstyle,
    };

    const bool has_badge = (_badge_count > 1);
    NSString *badge_text = nil;
    NSDictionary<NSAttributedStringKey, id> *badge_attrs = nil;
    CGFloat badge_width = 0.0;
    CGFloat badge_text_height = 0.0;
    CGFloat badge_text_width = 0.0;
    if( has_badge ) {
        badge_text = [NSString stringWithFormat:@"%zu", _badge_count];
        NSFont *const badge_font = [NSFont monospacedDigitSystemFontOfSize:11.0 weight:NSFontWeightSemibold];
        badge_attrs = @{
            NSFontAttributeName: badge_font,
            NSForegroundColorAttributeName: NSColor.whiteColor,
        };
        const NSSize badge_size = [badge_text sizeWithAttributes:badge_attrs];
        badge_text_width = std::ceil(badge_size.width);
        badge_text_height = std::ceil(badge_size.height);
        badge_width = std::max<CGFloat>(kBadgeHeight, badge_text_width + (kBadgePadX * 2.0));
    }

    const CGFloat max_text_width = has_badge ? kMaxTextWidthWithBadge : kMaxTextWidth;
    NSString *const text = _label;
    const NSRect text_bounds = [text boundingRectWithSize:NSMakeSize(max_text_width, 0) options:0 attributes:attrs];
    const CGFloat line_height = std::ceil([text sizeWithAttributes:attrs].height);
    const CGFloat text_width = std::min(max_text_width, std::ceil(text_bounds.size.width));
    const bool has_icon = (_icon != nil);
    const CGFloat trailing_width = has_badge ? (kTextBadgeGap + badge_width + kPaddingRightWithBadge) : kPaddingRight;
    const CGFloat content_width =
        kPaddingLeft + (has_icon ? (kIconSize + kIconTextGap) : 0.0) + text_width + trailing_width;
    const CGFloat pill_width = std::max(kMinPillWidth, content_width);
    const NSSize canvas_size = NSMakeSize(pill_width + (kShadowPad * 2.0), kPillHeight + (kShadowPad * 2.0));
    const NSRect pill_rect = NSMakeRect(kShadowPad, kShadowPad, pill_width, kPillHeight);

    NSImage *const card_image = [NSImage
         imageWithSize:canvas_size
               flipped:NO
        drawingHandler:^BOOL(NSRect) {
          [effective_appearance performAsCurrentDrawingAppearance:^{
            NSBezierPath *const pill_path = [NSBezierPath bezierPathWithRoundedRect:pill_rect
                                                                            xRadius:kCornerRadius
                                                                            yRadius:kCornerRadius];
            [NSGraphicsContext saveGraphicsState];
            NSShadow *const shadow = [[NSShadow alloc] init];
            shadow.shadowOffset = NSMakeSize(0.0, -2.0);
            shadow.shadowBlurRadius = 6.0;
            shadow.shadowColor = shadow_color;
            [shadow set];
            [fill_color setFill];
            [pill_path fill];
            [NSGraphicsContext restoreGraphicsState];

            const NSRect border_rect = NSInsetRect(pill_rect, 0.5, 0.5);
            const CGFloat border_radius = kCornerRadius - 0.5;
            NSBezierPath *const border_path = [NSBezierPath bezierPathWithRoundedRect:border_rect
                                                                              xRadius:border_radius
                                                                              yRadius:border_radius];
            border_path.lineWidth = 1.0;
            [border_color setStroke];
            [border_path stroke];

            CGFloat text_x = pill_rect.origin.x + kPaddingLeft;
            if( has_icon ) {
                const NSRect icon_slot = NSMakeRect(pill_rect.origin.x + kPaddingLeft,
                                                    pill_rect.origin.y + ((kPillHeight - kIconSize) / 2.0),
                                                    kIconSize,
                                                    kIconSize);
                const NSRect draw_rect = AspectFitRect(_icon, icon_slot);
                [_icon drawInRect:draw_rect
                          fromRect:NSZeroRect
                         operation:NSCompositingOperationSourceOver
                          fraction:1.0
                    respectFlipped:NO
                             hints:nil];
                text_x += kIconSize + kIconTextGap;
            }

            const CGFloat text_y = pill_rect.origin.y + std::floor((kPillHeight - line_height) / 2.0);
            [text drawInRect:NSMakeRect(text_x, text_y, text_width + 1.0, line_height) withAttributes:attrs];

            if( has_badge ) {
                const NSRect badge_rect = NSMakeRect(NSMaxX(pill_rect) - kPaddingRightWithBadge - badge_width,
                                                     pill_rect.origin.y + ((kPillHeight - kBadgeHeight) / 2.0),
                                                     badge_width,
                                                     kBadgeHeight);
                const CGFloat badge_radius = kBadgeHeight / 2.0;
                NSBezierPath *const badge_path = [NSBezierPath bezierPathWithRoundedRect:badge_rect
                                                                                 xRadius:badge_radius
                                                                                 yRadius:badge_radius];
                [[NSColor.controlAccentColor colorWithAlphaComponent:0.92] setFill];
                [badge_path fill];

                const CGFloat badge_text_x = badge_rect.origin.x + ((badge_width - badge_text_width) / 2.0);
                const CGFloat badge_text_y = badge_rect.origin.y + std::floor((kBadgeHeight - badge_text_height) / 2.0);
                [badge_text drawInRect:NSMakeRect(badge_text_x, badge_text_y, badge_text_width + 1.0, badge_text_height)
                        withAttributes:badge_attrs];
            }
          }];
          return YES;
        }];

    NSDraggingImageComponent *const component =
        [NSDraggingImageComponent draggingImageComponentWithKey:NSDraggingImageComponentIconKey];
    component.frame = NSMakeRect(-kShadowPad, -kShadowPad, canvas_size.width, canvas_size.height);
    component.contents = card_image;
    return @[component];
}

} // namespace nc::panel
