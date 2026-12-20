// Copyright (C) 2025 Michael Kazakov. Subject to GNU General Public License version 3.
#include "PanelGalleryCollectionViewItemCarrier.h"
#include <algorithm>
#include "PanelGalleryCollectionViewItem.h"
#include "PanelGalleryView.h"
#include "../PanelViewPresentationSettings.h"
#include "../PanelView.h"
#include <Panel/PanelViewFieldEditor.h>
#include <NimbleCommander/Core/Theming/Theme.h> // Evil!
#include <Base/algo.h>
#include <Base/CFPtr.h>
#include <Base/dispatch_cpp.h>
#include <Utility/FontCache.h>

#include <fmt/format.h>
#include <CoreText/CoreText.h>

using namespace nc::panel;
using namespace nc::panel::gallery;

static NSImage *const g_SymlinkArrowImage =
    [[NSImage alloc] initWithData:[[NSDataAsset alloc] initWithName:@"AliasBadgeIcon"].data];

static NSParagraphStyle *ParagraphStyle(PanelViewFilenameTrimming _mode)
{
    static NSParagraphStyle *styles[3];
    static std::once_flag once;
    std::call_once(once, [] {
        NSMutableParagraphStyle *const p0 = [NSMutableParagraphStyle new];
        p0.alignment = NSTextAlignmentCenter;
        p0.lineBreakMode = NSLineBreakByTruncatingHead;
        p0.allowsDefaultTighteningForTruncation = false;
        styles[0] = p0;

        NSMutableParagraphStyle *const p1 = [NSMutableParagraphStyle new];
        p1.alignment = NSTextAlignmentCenter;
        p1.lineBreakMode = NSLineBreakByTruncatingTail;
        p1.allowsDefaultTighteningForTruncation = false;
        styles[1] = p1;

        NSMutableParagraphStyle *const p2 = [NSMutableParagraphStyle new];
        p2.alignment = NSTextAlignmentCenter;
        p2.lineBreakMode = NSLineBreakByTruncatingMiddle;
        p2.allowsDefaultTighteningForTruncation = false;
        styles[2] = p2;
    });

    switch( _mode ) {
        case PanelViewFilenameTrimming::Heading:
            return styles[0];
        case PanelViewFilenameTrimming::Trailing:
            return styles[1];
        case PanelViewFilenameTrimming::Middle:
            return styles[2];
        default:
            return nil;
    }
}

static NSRect AspectFitRect(NSImage *image, NSRect bounds)
{
    const NSSize size = image.size;
    if( size.width <= 0 || size.height <= 0 )
        return bounds;
    const CGFloat scale = std::min(bounds.size.width / size.width, bounds.size.height / size.height);
    const NSSize fitted = NSMakeSize(size.width * scale, size.height * scale);
    return NSMakeRect(
        NSMidX(bounds) - (fitted.width / 2), NSMidY(bounds) - (fitted.height / 2), fitted.width, fitted.height);
}

@implementation NCPanelGalleryCollectionViewItemCarrier {
    __weak NCPanelGalleryCollectionViewItem *m_Controller;
    NSImage *m_Icon;
    NSString *m_Filename;
    NSColor *m_BackgroundColor;
    NSColor *m_FilenameColor;
    std::vector<NSMutableAttributedString *> m_AttrStrings;
    ItemLayout m_ItemLayout;
    nc::panel::data::QuickSearchHighlight m_QSHighlight;
    NSTrackingArea *m_HoverTrackingArea;
    bool m_PermitFieldRenaming;
    bool m_IsDropTarget;
    bool m_IsSymlink;
    bool m_Highlighted;
}

@synthesize controller = m_Controller;
@synthesize icon = m_Icon;
@synthesize filename = m_Filename;
@synthesize itemLayout = m_ItemLayout;
@synthesize backgroundColor = m_BackgroundColor;
@synthesize filenameColor = m_FilenameColor;
@synthesize qsHighlight = m_QSHighlight;
@synthesize isSymlink = m_IsSymlink;
@synthesize highlighted = m_Highlighted;

- (id)initWithFrame:(NSRect)frameRect
{
    self = [super initWithFrame:frameRect];
    if( self ) {
        self.autoresizingMask = NSViewNotSizable;
        self.autoresizesSubviews = false;
        m_PermitFieldRenaming = false;
        m_IsSymlink = false;
        m_Highlighted = false;
        m_IsDropTarget = false;
        [self registerForDraggedTypes:PanelView.acceptedDragAndDropTypes];
    }
    return self;
}

- (BOOL)isOpaque
{
    return true;
}

- (BOOL)wantsDefaultClipping
{
    return false;
}

- (void)drawRect:(NSRect) [[maybe_unused]] _dirty_rect
{
    const NSRect bounds = self.bounds;
    const CGContextRef context = NSGraphicsContext.currentContext.CGContext;

    CGContextSetFillColorWithColor(context, m_BackgroundColor.CGColor);
    CGContextFillRect(context, bounds);
    if( m_IsDropTarget || m_Highlighted ) {
        CGContextSetFillColorWithColor(
            context, [nc::CurrentTheme()->FilePanelsGeneralDropBorderColor() colorWithAlphaComponent:0.12].CGColor);
        CGContextFillRect(context, bounds);
    }

    if( m_ItemLayout.icon_size > 0 ) {
        const NSRect icon_rect = [self calculateIconSegmentFromBounds:bounds];

        const NSRect icon_draw_rect = AspectFitRect(m_Icon, icon_rect);
        [m_Icon drawInRect:icon_draw_rect
                  fromRect:NSZeroRect
                 operation:NSCompositingOperationSourceOver
                  fraction:1.0
            respectFlipped:false
                     hints:nil];

        // Draw symlink arrow over an icon
        if( m_IsSymlink )
            [g_SymlinkArrowImage drawInRect:icon_rect
                                   fromRect:NSZeroRect
                                  operation:NSCompositingOperationSourceOver
                                   fraction:1.0
                             respectFlipped:false
                                      hints:nil];
    }

    if( m_AttrStrings.empty() ) {
        [self buildTextAttributes];
    }

    const NSRect text_rect = [self calculateTextSegmentFromBounds:bounds];

    double current_y =
        text_rect.origin.y + text_rect.size.height - m_ItemLayout.font_height + m_ItemLayout.font_baseline;

    for( NSAttributedString *attr_str : m_AttrStrings ) {
        [attr_str drawWithRect:NSMakeRect(text_rect.origin.x, current_y, text_rect.size.width, 0)
                       options:0
                       context:nil];
        current_y -= m_ItemLayout.font_height;
    }
}

- (void)setFilename:(NSString *)_filename
{
    if( m_Filename == _filename )
        return;
    [NCPanelFilenameHoverController.shared cancelForAnchorView:self];
    m_Filename = _filename;
    m_AttrStrings.clear();
    [self setNeedsDisplay:true];
}

- (void)setBackgroundColor:(NSColor *)_background_color
{
    if( m_BackgroundColor == _background_color )
        return;
    m_BackgroundColor = _background_color;
    [self setNeedsDisplay:true];
}

- (void)setFilenameColor:(NSColor *)_filename_color
{
    if( m_FilenameColor == _filename_color )
        return;
    m_FilenameColor = _filename_color;
    m_AttrStrings.clear();
    [self setNeedsDisplay:true];
}

- (void)setQsHighlight:(nc::panel::data::QuickSearchHighlight)_qs_highlight
{
    if( m_QSHighlight == _qs_highlight )
        return;
    m_QSHighlight = _qs_highlight;
    m_AttrStrings.clear();
    [self setNeedsDisplay:true];
}

- (void)setIcon:(NSImage *)_icon
{
    if( m_Icon == _icon )
        return;
    m_Icon = _icon;
    [self setNeedsDisplay:true];
}

- (NSRect)calculateIconSegmentFromBounds:(NSRect)_bounds
{
    const NSRect icon_rect = NSMakeRect(m_ItemLayout.icon_left_margin,
                                        _bounds.size.height - static_cast<double>(m_ItemLayout.icon_top_margin) -
                                            static_cast<double>(m_ItemLayout.icon_size),
                                        m_ItemLayout.icon_size,
                                        m_ItemLayout.icon_size);
    return icon_rect;
}

- (NSRect)calculateTextSegmentFromBounds:(NSRect)_bounds
{
    const int origin_x = m_ItemLayout.text_left_margin;
    const int origin_y = m_ItemLayout.text_bottom_margin;
    const int width =
        static_cast<int>(_bounds.size.width) - m_ItemLayout.text_left_margin - m_ItemLayout.text_right_margin;
    const int height = m_ItemLayout.text_lines * m_ItemLayout.font_height;
    return NSMakeRect(origin_x, origin_y, width, height);
}

static std::vector<NSRange>
CutFilenameIntoWrappedAndTailSubstrings(NSAttributedString *_attr_string, double _width, size_t _max_lines)
{
    assert(_max_lines > 0 && _max_lines <= 4);
    if( _max_lines == 1 ) {
        return {NSMakeRange(0, _attr_string.length)};
    }

    const nc::base::CFPtr<CTTypesetterRef> typesetter = nc::base::CFPtr<CTTypesetterRef>::adopt(
        CTTypesetterCreateWithAttributedString((__bridge CFAttributedStringRef)(_attr_string)));

    std::vector<NSRange> result;
    long start = 0;
    for( size_t line_idx = 0; line_idx < _max_lines - 1; ++line_idx ) {
        const long count = CTTypesetterSuggestLineBreak(typesetter.get(), start, _width);
        if( count <= 0 ) {
            break;
        }
        result.push_back(NSMakeRange(static_cast<NSUInteger>(start), static_cast<NSUInteger>(count)));
        start += count;
    }

    const long length = static_cast<long>(_attr_string.length);
    if( start < length ) {
        result.push_back(NSMakeRange(static_cast<NSUInteger>(start), static_cast<NSUInteger>(length - start)));
    }

    // Check for a special case when the extension is split across 2 lines and could be rebalanced for better
    // readability
    if( result.size() >= 2 ) { // at least 2 lines to consider rebalancing
        const NSRange last_dot = [_attr_string.string rangeOfString:@"." options:NSBackwardsSearch];
        if( last_dot.location != NSNotFound &&                        // actual dot was found ...
            last_dot.location > 0 &&                                  // ... and it's something like an extension
            last_dot.location > result[result.size() - 2].location && // dot is on the previous to the last line
            last_dot.location < result[result.size() - 1].location    // dot is on the previous to the last line
        ) {
            // Check if after rebalancing the last line would still fit
            const long new_break = CTTypesetterSuggestLineBreak(typesetter.get(), last_dot.location, _width);
            if( (new_break + last_dot.location) == static_cast<NSUInteger>(length) ) {
                const long diff = result.back().location - last_dot.location;
                assert(diff > 0);
                result[result.size() - 2].length -= diff;
                result[result.size() - 1].location -= diff;
                result[result.size() - 1].length += diff;
            }
        }
    }

    return result;
}

- (void)buildTextAttributes
{
    static NSParagraphStyle *const breaking_paragraph_style = [] {
        NSMutableParagraphStyle *const p = [NSMutableParagraphStyle new];
        p.alignment = NSTextAlignmentCenter;
        p.lineBreakMode = NSLineBreakByWordWrapping;
        p.allowsDefaultTighteningForTruncation = false;
        return p;
    }();

    assert(m_Filename != nil);

    // Build a minimal set of attributes solely for typesetting
    NSDictionary *typesetting_attrs = @{
        NSFontAttributeName: nc::CurrentTheme()->FilePanelsGalleryFont(),
        NSParagraphStyleAttributeName: breaking_paragraph_style
    };

    // Split the filename into lines that fit within the available width
    NSMutableAttributedString *typesetting_attr_string =
        [[NSMutableAttributedString alloc] initWithString:m_Filename attributes:typesetting_attrs];
    const NSRect text_rect = [self calculateTextSegmentFromBounds:self.bounds];
    const std::vector<NSRange> substrings =
        CutFilenameIntoWrappedAndTailSubstrings(typesetting_attr_string, text_rect.size.width, m_ItemLayout.text_lines);

    // Build the final text attributes for rendering
    NSDictionary *final_attrs = @{
        NSFontAttributeName: nc::CurrentTheme()->FilePanelsGalleryFont(),
        NSForegroundColorAttributeName: m_FilenameColor,
        NSParagraphStyleAttributeName: ParagraphStyle(GetCurrentFilenamesTrimmingMode())
    };

    m_AttrStrings.clear();

    const data::QuickSearchHighlight::Ranges qs_ranges = m_QSHighlight.unpack();

    for( NSRange range : substrings ) {
        NSMutableAttributedString *str =
            [[NSMutableAttributedString alloc] initWithString:[m_Filename substringWithRange:range]
                                                   attributes:final_attrs];

        // Apply QuickSearch underlining if there is one
        if( qs_ranges.count != 0 ) {
            // For every QS range, check if it intersects with the current substring range
            for( size_t i = 0; i != qs_ranges.count; ++i ) {
                const NSRange qs_range = NSMakeRange(qs_ranges.segments[i].offset, qs_ranges.segments[i].length);
                if( NSIntersectionRange(range, qs_range).length > 0 ) {
                    // There is an intersection, apply underline to the intersecting part
                    const NSRange intersection = NSIntersectionRange(range, qs_range);
                    const NSRange local_range =
                        NSMakeRange(intersection.location - range.location, intersection.length);
                    [str addAttribute:NSUnderlineStyleAttributeName value:@(NSUnderlineStyleSingle) range:local_range];
                }
            }
        }

        m_AttrStrings.push_back(str);
    }
}

- (BOOL)acceptsFirstMouse:(NSEvent *) [[maybe_unused]] _event
{
    return true; /* really always??? */
}

- (BOOL)shouldDelayWindowOrderingForEvent:(NSEvent *) [[maybe_unused]] _event
{
    return true; /* really always??? */
}

static bool g_ItemReadyToDrag = false;
static void *g_MouseDownCarrier = nullptr;
static NSPoint g_LastMouseDownPos = {};

static bool HasNoModifiers(NSEvent *_event)
{
    const auto m = _event.modifierFlags;
    const auto mask =
        NSEventModifierFlagShift | NSEventModifierFlagControl | NSEventModifierFlagOption | NSEventModifierFlagCommand;
    return (m & mask) == 0;
}

- (bool)filenameHitTest:(NSPoint)_position
{
    const NSRect text_rect = [self calculateTextSegmentFromBounds:self.bounds];
    if( !NSPointInRect(_position, text_rect) )
        return false;
    if( m_AttrStrings.empty() )
        [self buildTextAttributes];
    double line_top = text_rect.origin.y + text_rect.size.height;
    for( NSAttributedString *attr_str : m_AttrStrings ) {
        const double line_bottom = line_top - m_ItemLayout.font_height;
        if( _position.y >= line_bottom && _position.y <= line_top ) {
            const NSRect rc = [attr_str boundingRectWithSize:NSMakeSize(text_rect.size.width, 0) options:0 context:nil];
            const double width = std::min(rc.size.width, text_rect.size.width);
            const double x_origin = text_rect.origin.x + ((text_rect.size.width - width) / 2.);
            return _position.x >= x_origin && _position.x <= x_origin + width;
        }
        line_top = line_bottom;
    }
    return false;
}

- (void)mouseDown:(NSEvent *)_event
{
    const NSPoint local_point = [self convertPoint:_event.locationInWindow fromView:nil];
    if( !NSPointInRect(local_point, self.bounds) ) {
        // In case of rapid mouse clicks and reloading items of NSCollectionView at the same time it's possible to end
        // up with a situation when mouse events are incoming to the view which is no longer relevant. Sometimes it's
        // possible to partially salvage this situation by manually re-routing the event to the correct view.
        NSView *ht_view = [self.window.contentView hitTest:_event.locationInWindow];
        if( ht_view != nil && ht_view != self )
            [ht_view mouseDown:_event];
        return;
    }

    const int my_index = m_Controller.itemIndex;
    if( my_index < 0 )
        return;

    m_PermitFieldRenaming = m_Controller.selected && m_Controller.panelActive && HasNoModifiers(_event) &&
                            [self filenameHitTest:local_point];

    [m_Controller.galleryView.panelView panelItem:my_index mouseDown:_event];

    const bool lb_pressed = NSEvent.pressedMouseButtons == 1;

    if( lb_pressed ) {
        g_ItemReadyToDrag = true;
        g_MouseDownCarrier = (__bridge void *)self;
        g_LastMouseDownPos = local_point;
    }
}

- (void)mouseUp:(NSEvent *)_event
{
    // used for delayed action to ensure that click was single, not double or more
    static std::atomic_ullong current_ticket = {0};
    static const std::chrono::nanoseconds delay = std::chrono::milliseconds(int(NSEvent.doubleClickInterval * 1000));

    const NSPoint local_point = [self convertPoint:_event.locationInWindow fromView:nil];
    if( !NSPointInRect(local_point, self.bounds) ) {
        // In case of rapid mouse clicks and reloading items of NSCollectionView at the same time it's possible to end
        // up with a situation when mouse events are incoming to the view which is no longer relevant. Sometimes it's
        // possible to partially salvage this situation by manually re-routing the event to the correct view.
        NSView *ht_view = [self.window.contentView hitTest:_event.locationInWindow];
        if( ht_view != nil && ht_view != self )
            [ht_view mouseUp:_event];
        return;
    }

    const auto my_index = m_Controller.itemIndex;
    if( my_index < 0 )
        return;

    int click_count = static_cast<int>(_event.clickCount);
    if( click_count <= 1 && m_PermitFieldRenaming ) {
        PanelView *const pv = m_Controller.galleryView.panelView;
        const auto clicked_item = pv.item;
        if( clicked_item && !clicked_item.IsDotDot() ) {
            std::string expected_name{clicked_item.Filename()};
            std::string expected_dir = clicked_item.Directory();
            const VFSHost *const expected_host = clicked_item.Host().get();
            const uint64_t expected_gen = pv.dataUpdateGeneration;
            uint64_t renaming_ticket = ++current_ticket;
            __weak PanelView *weak_pv = pv;
            dispatch_to_main_queue_after(
                delay, [=, expected_name = std::move(expected_name), expected_dir = std::move(expected_dir)] {
                    if( renaming_ticket == current_ticket )
                        [weak_pv panelItem:my_index
                                   fieldEditor:_event
                              expectedFilename:expected_name
                             expectedDirectory:expected_dir
                                  expectedHost:expected_host
                            expectedGeneration:expected_gen];
                });
        }
    }
    else if( click_count == 2 || click_count == 4 || click_count == 6 || click_count == 8 ) {
        // Handle double-or-four-etc clicks as double-click
        ++current_ticket; // to abort field editing
        [m_Controller.galleryView.panelView panelItem:my_index dblClick:_event];
    }

    m_PermitFieldRenaming = false;
    g_ItemReadyToDrag = false;
    g_MouseDownCarrier = nullptr;
    g_LastMouseDownPos = {};
}

- (void)mouseDragged:(NSEvent *)_event
{
    const double max_drag_dist = 10.;
    if( g_ItemReadyToDrag && g_MouseDownCarrier == (__bridge void *)self ) {
        const NSPoint lp = [self convertPoint:_event.locationInWindow fromView:nil];
        const double dist = hypot(lp.x - g_LastMouseDownPos.x, lp.y - g_LastMouseDownPos.y);
        if( dist > max_drag_dist ) {
            const auto my_index = m_Controller.itemIndex;
            if( my_index < 0 )
                return;

            [m_Controller.galleryView.panelView panelItem:my_index mouseDragged:_event];
            g_ItemReadyToDrag = false;
            g_MouseDownCarrier = nullptr;
            g_LastMouseDownPos = {};
        }
    }
}

- (NSMenu *)menuForEvent:(NSEvent *)_event
{
    const int my_index = m_Controller.itemIndex;
    if( my_index < 0 )
        return nil;

    return [m_Controller.galleryView.panelView panelItem:my_index menuForForEvent:_event];
}

- (void)setupFieldEditor:(NCPanelViewFieldEditor *)_editor
{
    [NCPanelFilenameHoverController.shared cancelForAnchorView:self];
    const double line_padding = 2.;

    const NSRect bounds = self.bounds;
    NSRect text_segment_rect = [self calculateTextSegmentFromBounds:bounds];
    auto fi = nc::utility::FontGeometryInfo(nc::CurrentTheme()->FilePanelsGalleryFont());

    _editor.frame = text_segment_rect;

    // TODO: enable multi-line editing to match the behaviour of this carrier
    NSTextView *tv = _editor.documentView;
    tv.font = nc::CurrentTheme()->FilePanelsGalleryFont();
    tv.textContainerInset = NSMakeSize(0, text_segment_rect.size.height - fi.LineHeight());
    tv.textContainer.lineFragmentPadding = line_padding;

    [self addSubview:_editor];
}

- (void)setIsSymlink:(bool)_is_symlink
{
    if( m_IsSymlink == _is_symlink )
        return;
    m_IsSymlink = _is_symlink;
    [self setNeedsDisplay:true];
}

- (void)setItemLayout:(nc::panel::gallery::ItemLayout)_item_layout
{
    if( m_ItemLayout == _item_layout )
        return;
    m_ItemLayout = _item_layout;
    m_AttrStrings.clear();
    [self setNeedsDisplay:true];
}

- (void)setHighlighted:(bool)_highlighted
{
    if( m_Highlighted == _highlighted )
        return;
    m_Highlighted = _highlighted;
    [self updateBorder];
}

- (void)setIsDropTarget:(bool)_is_drop_target
{
    if( m_IsDropTarget != _is_drop_target ) {
        m_IsDropTarget = _is_drop_target;
        [self updateBorder];
    }
}

- (bool)isDropTarget
{
    return m_IsDropTarget;
}

- (void)updateBorder
{
    if( m_IsDropTarget || m_Highlighted ) {
        self.layer.borderWidth = 1.5;
        self.layer.cornerRadius = 6.0;
        self.layer.borderColor = nc::CurrentTheme()->FilePanelsGeneralDropBorderColor().CGColor;
    }
    else {
        self.layer.borderWidth = 0;
        self.layer.cornerRadius = 0;
    }
    [self setNeedsDisplay:true];
}

- (bool)validateDropHitTest:(id<NSDraggingInfo>)_sender
{
    const NSPoint position = [self convertPoint:_sender.draggingLocation fromView:nil];

    const NSRect bounds = self.bounds;

    const NSRect icon_segment_rect = [self calculateIconSegmentFromBounds:bounds];
    if( NSPointInRect(position, icon_segment_rect) )
        return true;

    const NSRect text_segment_rect = [self calculateTextSegmentFromBounds:bounds];
    if( !NSPointInRect(position, text_segment_rect) )
        return false;

    double current_y = text_segment_rect.origin.y +    //
                       text_segment_rect.size.height - //
                       m_ItemLayout.font_height +      //
                       m_ItemLayout.font_baseline;
    for( NSAttributedString *attr_str : m_AttrStrings ) {
        const NSRect line_pos = NSMakeRect(text_segment_rect.origin.x, current_y, text_segment_rect.size.width, 0);
        const NSRect line_bounds = [attr_str boundingRectWithSize:line_pos.size options:0 context:nil];
        const double ht_width = std::max(line_bounds.size.width, 32.0);
        const NSRect line_rc = NSMakeRect(line_pos.origin.x + ((text_segment_rect.size.width - ht_width) / 2.0),
                                          line_bounds.origin.y + line_pos.origin.y,
                                          ht_width,
                                          line_bounds.size.height);
        if( NSPointInRect(position, line_rc) )
            return true;
        current_y -= m_ItemLayout.font_height;
    }
    return false;
}

- (NSDragOperation)draggingEntered:(id<NSDraggingInfo>)_sender
{
    const int my_index = m_Controller.itemIndex;
    if( my_index < 0 )
        return NSDragOperationNone;

    [m_Controller.galleryView.panelView panelDragHoverItemView:self containerView:self.superview];

    if( [self validateDropHitTest:_sender] ) {
        const NSDragOperation op = [m_Controller.galleryView.panelView panelItem:my_index operationForDragging:_sender];
        if( op != NSDragOperationNone ) {
            self.isDropTarget = true;
            [self.superview draggingExited:_sender];
            return op;
        }
    }

    self.isDropTarget = false;
    return [self.superview draggingEntered:_sender];
}

- (NSDragOperation)draggingUpdated:(id<NSDraggingInfo>)_sender
{
    return [self draggingEntered:_sender];
}

- (void)draggingExited:(id<NSDraggingInfo>)_sender
{
    self.isDropTarget = false;
    [m_Controller.galleryView.panelView panelDragExitView:self];
    [self.superview draggingExited:_sender];
}

- (void)draggingEnded:(id<NSDraggingInfo>) [[maybe_unused]] _sender
{
    self.isDropTarget = false;
    [m_Controller.galleryView.panelView panelDragEnded];
}

- (BOOL)prepareForDragOperation:(id<NSDraggingInfo>) [[maybe_unused]] _sender
{
    return YES; // possibly add some checking stage here later
}

- (BOOL)performDragOperation:(id<NSDraggingInfo>)_sender
{
    const int my_index = m_Controller.itemIndex;
    if( my_index < 0 )
        return false;

    if( self.isDropTarget && !m_Controller.galleryView.panelView.isDragFolderShieldActive ) {
        self.isDropTarget = false;
        return [m_Controller.galleryView.panelView panelItem:my_index performDragOperation:_sender];
    }
    else {
        self.isDropTarget = false;
        return [self.superview performDragOperation:_sender];
    }
}

- (void)updateTrackingAreas
{
    [super updateTrackingAreas];
    if( m_HoverTrackingArea )
        [self removeTrackingArea:m_HoverTrackingArea];
    const NSTrackingAreaOptions opts =
        NSTrackingMouseEnteredAndExited | NSTrackingActiveInKeyWindow | NSTrackingInVisibleRect;
    m_HoverTrackingArea = [[NSTrackingArea alloc] initWithRect:self.bounds options:opts owner:self userInfo:nil];
    [self addTrackingArea:m_HoverTrackingArea];
}

- (void)viewWillMoveToWindow:(NSWindow *)_new_window
{
    if( _new_window != self.window )
        [NCPanelFilenameHoverController.shared cancelForAnchorView:self];
    [super viewWillMoveToWindow:_new_window];
}

- (void)mouseEntered:(NSEvent *) [[maybe_unused]] _event
{
    if( !m_Filename || m_Filename.length == 0 || self.subviews.count > 0 )
        return;
    if( m_AttrStrings.empty() )
        [self buildTextAttributes];

    NSFont *const font = nc::CurrentTheme()->FilePanelsGalleryFont();
    if( !font )
        return;

    const NSRect text_rect = [self calculateTextSegmentFromBounds:self.bounds];
    bool truncated = false;
    for( NSAttributedString *line : m_AttrStrings ) {
        if( [line.string sizeWithAttributes:@{NSFontAttributeName: font}].width > text_rect.size.width + 0.5 ) {
            truncated = true;
            break;
        }
    }

    if( truncated ) {
        [NCPanelFilenameHoverController.shared scheduleForAnchorView:self filename:m_Filename font:font];
    }
    else {
        [NCPanelFilenameHoverController.shared cancelForAnchorView:self];
    }
}

- (void)mouseExited:(NSEvent *) [[maybe_unused]] _event
{
    [NCPanelFilenameHoverController.shared cancelForAnchorView:self];
}

@end
