// Copyright (C) 2016-2024 Michael Kazakov. Subject to GNU General Public License version 3.
#include "PanelListViewNameView.h"
#include <algorithm>
#include <Utility/FontExtras.h>
#include <Utility/ObjCpp.h>
#include "../PanelView.h"
#include "../PanelViewPresentationSettings.h"
#include "PanelListView.h"
#include "PanelListViewGeometry.h"
#include "PanelListViewRowView.h"
#include "PanelListViewTableView.h"
#include <Panel/PanelViewFieldEditor.h>
#include <Panel/UI/TagsPresentation.h>

using namespace nc::panel;
using nc::utility::FontGeometryInfo;

static NSParagraphStyle *ParagraphStyle(PanelViewFilenameTrimming _mode)
{
    static NSParagraphStyle *styles[3];
    static std::once_flag once;
    std::call_once(once, [] {
        NSMutableParagraphStyle *const p0 = [NSMutableParagraphStyle new];
        p0.alignment = NSTextAlignmentLeft;
        p0.lineBreakMode = NSLineBreakByTruncatingHead;
        p0.allowsDefaultTighteningForTruncation = false;
        styles[0] = p0;

        NSMutableParagraphStyle *const p1 = [NSMutableParagraphStyle new];
        p1.alignment = NSTextAlignmentLeft;
        p1.lineBreakMode = NSLineBreakByTruncatingTail;
        p1.allowsDefaultTighteningForTruncation = false;
        styles[1] = p1;

        NSMutableParagraphStyle *const p2 = [NSMutableParagraphStyle new];
        p2.alignment = NSTextAlignmentLeft;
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

@implementation PanelListViewNameView {
    NSString *m_Filename;
    NSImage *m_Icon;
    NSMutableAttributedString *m_AttrString;
    NSFont *m_BuiltFont;
    NSColor *m_BuiltTextColor;
    PanelViewFilenameTrimming m_BuiltTrimmingMode;
    nc::panel::data::QuickSearchHighlight m_BuiltHighlight;
    bool m_BuiltIsSymlink;
    bool m_BuiltPresentationValid;
    std::vector<nc::utility::Tags::Tag> m_Tags; // Consider a small vector of some sort
    NSTrackingArea *m_HoverTrackingArea;
    bool m_PermitFieldRenaming;
}

- (BOOL)isOpaque
{
    return true;
}

- (BOOL)wantsDefaultClipping
{
    return false;
}

- (id)initWithFrame:(NSRect) [[maybe_unused]] _frameRect
{
    self = [super initWithFrame:NSRect()];
    if( self ) {
        m_PermitFieldRenaming = false;
        m_BuiltTrimmingMode = PanelViewFilenameTrimming::Middle;
        m_BuiltIsSymlink = false;
        m_BuiltPresentationValid = false;
    }
    return self;
}

- (void)prepareForReuse
{
    [super prepareForReuse];
    m_BuiltPresentationValid = false;
}

- (BOOL)acceptsFirstMouse:(NSEvent *) [[maybe_unused]] _theEvent
{
    /* really always??? */
    return true;
}

- (BOOL)shouldDelayWindowOrderingForEvent:(NSEvent *) [[maybe_unused]] _theEvent
{
    /* really always??? */
    return true;
}

- (void)setFilename:(NSString *)_filename andTags:(std::span<const nc::utility::Tags::Tag>)_tags
{
    const bool name_changed = (m_Filename != _filename) && ![m_Filename isEqualToString:_filename];
    const bool tags_changed = !std::ranges::equal(m_Tags, _tags);
    if( name_changed || tags_changed ) {
        [NCPanelFilenameHoverController.shared cancelForAnchorView:self];
        if( name_changed ) {
            m_Filename = _filename;
            m_BuiltPresentationValid = false;
        }
        if( tags_changed )
            m_Tags.assign(_tags.begin(), _tags.end());
        [self buildPresentation];
        return;
    }

    PanelListViewRowView *const row_view = nc::objc_cast<PanelListViewRowView>(self.superview);
    if( !row_view )
        return;
    NSFont *const font = row_view.listView.font;
    NSColor *const text_color = row_view.rowTextColor;
    const auto tm = GetCurrentFilenamesTrimmingMode();
    const auto highlight = row_view.qsHighlight;
    const bool is_symlink = row_view.item && row_view.item.IsSymlink();
    if( m_BuiltPresentationValid && m_AttrString != nil && m_BuiltFont == font &&
        (m_BuiltTextColor == text_color || [m_BuiltTextColor isEqual:text_color]) && m_BuiltTrimmingMode == tm &&
        m_BuiltHighlight == highlight && m_BuiltIsSymlink == is_symlink ) {
        return;
    }
    [self buildPresentation];
}

- (NSRect)calculateTextSegmentFromBounds:(NSRect)bounds andGeometry:(const PanelListViewGeometry &)g
{
    const int origin = g.FilenameOffsetInColumn();
    const auto tags_geom = TrailingTagsInplaceDisplay::Place(m_Tags);
    const auto width = bounds.size.width - origin - nc::panel::PanelListViewGeometry::RightInset() - tags_geom.margin -
                       tags_geom.width;

    return NSMakeRect(origin, 0, width, bounds.size.height);
}

- (void)drawRect:(NSRect) [[maybe_unused]] _dirtyRect
{
    auto row_view = nc::objc_cast<PanelListViewRowView>(self.superview);
    if( !row_view )
        return;
    if( !row_view.listView )
        return;

    const auto bounds = self.bounds;
    const auto geometry = row_view.listView.geometry;
    const auto is_symlink = row_view.item.IsSymlink();

    [row_view.rowBackgroundColor set];
    NSRectFill(self.bounds);
    [PanelListViewTableView drawVerticalSeparatorForView:self];

    const auto text_segment_rect = [self calculateTextSegmentFromBounds:bounds andGeometry:geometry];
    const auto text_rect =
        NSMakeRect(text_segment_rect.origin.x, geometry.TextBaseLine(), text_segment_rect.size.width, 0);

    [m_AttrString drawWithRect:text_rect options:0];

    const auto icon_rect = NSMakeRect(nc::panel::PanelListViewGeometry::LeftInset(),
                                      ((bounds.size.height - geometry.IconSize()) / 2.) + 0.5,
                                      geometry.IconSize(),
                                      geometry.IconSize());
    const NSRect icon_draw_rect = AspectFitRect(m_Icon, icon_rect);
    [m_Icon drawInRect:icon_draw_rect
              fromRect:NSZeroRect
             operation:NSCompositingOperationSourceOver
              fraction:1.0
        respectFlipped:false
                 hints:nil];

    // Draw symlink arrow over an icon
    if( is_symlink )
        [nc::panel::SymlinkArrowImage() drawInRect:icon_rect
                                          fromRect:NSZeroRect
                                         operation:NSCompositingOperationSourceOver
                                          fraction:1.0
                                    respectFlipped:false
                                             hints:nil];

    if( !m_Tags.empty() ) {
        const auto tags_geom = TrailingTagsInplaceDisplay::Place(m_Tags);
        TrailingTagsInplaceDisplay::Draw(text_segment_rect.origin.x + text_segment_rect.size.width + tags_geom.margin,
                                         bounds.size.height,
                                         m_Tags,
                                         row_view.tagAccentColor,
                                         row_view.rowBackgroundColor);
    }
}

- (void)buildPresentation
{
    PanelListViewRowView *const row_view = nc::objc_cast<PanelListViewRowView>(self.superview);
    if( !row_view )
        return;

    NSFont *const font = row_view.listView.font;
    NSColor *const text_color = row_view.rowTextColor;
    const auto tm = GetCurrentFilenamesTrimmingMode();
    const auto highlight = row_view.qsHighlight;
    const bool is_symlink = row_view.item && row_view.item.IsSymlink();
    if( !m_BuiltPresentationValid || m_AttrString == nil || m_BuiltFont != font ||
        (m_BuiltTextColor != text_color && ![m_BuiltTextColor isEqual:text_color]) || m_BuiltTrimmingMode != tm ||
        m_BuiltHighlight != highlight ) {
        NSDictionary *const attrs = @{
            NSFontAttributeName: font,
            NSForegroundColorAttributeName: text_color,
            NSParagraphStyleAttributeName: ParagraphStyle(tm)
        };
        m_AttrString = [[NSMutableAttributedString alloc] initWithString:(m_Filename ?: @"") attributes:attrs];

        if( !highlight.empty() ) {
            const auto fn_len = static_cast<size_t>(m_Filename.length);
            const auto hl = highlight.unpack();
            for( size_t i = 0; i != hl.count; ++i ) {
                if( hl.segments[i].offset < fn_len && hl.segments[i].offset + hl.segments[i].length <= fn_len ) {
                    const auto range = NSMakeRange(hl.segments[i].offset, hl.segments[i].length);
                    [m_AttrString addAttribute:NSUnderlineStyleAttributeName
                                         value:@(NSUnderlineStyleSingle)
                                         range:range];
                }
            }
        }

        m_BuiltFont = font;
        m_BuiltTextColor = text_color;
        m_BuiltTrimmingMode = tm;
        m_BuiltHighlight = highlight;
        m_BuiltPresentationValid = true;
    }
    m_BuiltIsSymlink = is_symlink;

    [self setNeedsDisplay:true];
}

- (void)setIcon:(NSImage *)icon
{
    if( m_Icon != icon ) {
        m_Icon = icon;

        [self setNeedsDisplay:true];
    }
}

- (NSImage *)icon
{
    return m_Icon;
}

- (PanelListViewRowView *)row
{
    return static_cast<PanelListViewRowView *>(self.superview);
}

- (NCPanelListView *)listView
{
    return self.row.listView;
}

- (void)setupFieldEditor:(NCPanelViewFieldEditor *)_editor
{
    [NCPanelFilenameHoverController.shared cancelForAnchorView:self];
    const auto line_padding = 2.;

    const auto bounds = self.bounds;
    const auto geometry = self.row.listView.geometry;
    const auto font = self.row.listView.font;

    const auto text_segment_rect = [self calculateTextSegmentFromBounds:bounds andGeometry:geometry];
    const auto fi = FontGeometryInfo(font);

    // let the editor occupy the entire text segment and ensure that it is vertically centered within our view
    const auto rc =
        NSMakeRect(text_segment_rect.origin.x - line_padding,
                   geometry.TextBaseLine() - fi.Descent(),
                   text_segment_rect.size.width + 1, // cover for any roundings potentially caused by compressing
                   bounds.size.height - ((geometry.TextBaseLine() - fi.Descent()) * 2.));
    _editor.frame = rc;

    NSTextView *tv = _editor.documentView;
    tv.font = font;
    tv.textContainerInset = NSMakeSize(0, rc.size.height - fi.LineHeight());
    tv.textContainer.lineFragmentPadding = line_padding;

    [self addSubview:_editor];
}

static bool HasNoModifiers(NSEvent *_event)
{
    const auto m = _event.modifierFlags;
    const auto mask =
        NSEventModifierFlagShift | NSEventModifierFlagControl | NSEventModifierFlagOption | NSEventModifierFlagCommand;
    return (m & mask) == 0;
}

- (bool)filenameHitTest:(NSPoint)_position
{
    const auto bounds = self.bounds;
    const auto geometry = self.row.listView.geometry;
    const auto text_rect = [self calculateTextSegmentFromBounds:bounds andGeometry:geometry];
    const auto rc = [m_AttrString boundingRectWithSize:text_rect.size options:0 context:nil];
    const auto width = std::min(rc.size.width, text_rect.size.width);
    const auto hit_rect = NSMakeRect(text_rect.origin.x, 0., width, bounds.size.height);
    return NSPointInRect(_position, hit_rect);
}

- (void)mouseDown:(NSEvent *)event
{
    const NSPoint local_point = [self convertPoint:event.locationInWindow fromView:nil];
    m_PermitFieldRenaming =
        self.row.selected && self.row.panelActive && HasNoModifiers(event) && [self filenameHitTest:local_point];
    [super mouseDown:event];
}

- (void)mouseUp:(NSEvent *)event
{
    //    used for delayed action to ensure that click was single, not double or more
    static std::atomic_ullong current_ticket = {0};
    static const std::chrono::nanoseconds delay = std::chrono::milliseconds(int(NSEvent.doubleClickInterval * 1000));

    const auto my_index = self.row.itemIndex;
    if( my_index < 0 )
        return;

    int click_count = static_cast<int>(event.clickCount);
    if( click_count <= 1 && m_PermitFieldRenaming ) {
        PanelView *const pv = self.listView.panelView;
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
                                   fieldEditor:event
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
        [super mouseUp:event];
    }

    m_PermitFieldRenaming = false;
}

- (bool)dragAndDropHitTest:(NSPoint)_position
{
    const auto bounds = self.bounds;
    const auto geometry = self.row.listView.geometry;
    const auto text_rect = [self calculateTextSegmentFromBounds:bounds andGeometry:geometry];
    const auto rc = [m_AttrString boundingRectWithSize:text_rect.size options:0 context:nil];

    return _position.x <= std::max(rc.size.width, 32.) + text_rect.origin.x;
}

- (NSMenu *)menuForEvent:(NSEvent *)_event
{
    // TODO: mb switch to defaultMenu with a delegate instead of these shenanigans?
    return [self.row menuForEvent:_event];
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
    PanelListViewRowView *const row_view = nc::objc_cast<PanelListViewRowView>(self.superview);
    NCPanelListView *const list_view = row_view.listView;
    if( !list_view || !list_view.font )
        return;

    const NSRect text_rect = [self calculateTextSegmentFromBounds:self.bounds andGeometry:list_view.geometry];
    const CGFloat full_width = [m_Filename sizeWithAttributes:@{NSFontAttributeName: list_view.font}].width;
    if( full_width > text_rect.size.width + 0.5 ) {
        [NCPanelFilenameHoverController.shared scheduleForAnchorView:self filename:m_Filename font:list_view.font];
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
