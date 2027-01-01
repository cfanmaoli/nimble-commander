// Copyright (C) 2016-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "PanelListViewNameView.h"
#include <algorithm>
#include <optional>
#include <Base/CFPtr.h>
#include <CoreText/CoreText.h>
#include <NimbleCommander/Bootstrap/AppDelegate.h>
#include <NimbleCommander/Core/Theming/Theme.h>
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

static CTLineTruncationType ToCTTruncationType(PanelViewFilenameTrimming _mode) noexcept
{
    switch( _mode ) {
        case PanelViewFilenameTrimming::Heading:
            return kCTLineTruncationStart;
        case PanelViewFilenameTrimming::Trailing:
            return kCTLineTruncationEnd;
        case PanelViewFilenameTrimming::Middle:
        default:
            return kCTLineTruncationMiddle;
    }
}

static CTLineRef EllipsisLineForFont(NSFont *_font)
{
    if( !_font )
        return nullptr;
    struct CacheEntry {
        NSFont *font = nil;
        nc::base::CFPtr<CTLineRef> line;
    };
    [[clang::no_destroy]] static CacheEntry cache[4];
    static size_t next_slot = 0;

    for( const auto &entry : cache ) {
        if( entry.font != nil && (entry.font == _font || [entry.font isEqual:_font]) )
            return entry.line.get();
    }

    NSDictionary *const attrs = @{
        NSFontAttributeName: _font,
        static_cast<NSString *>(kCTForegroundColorFromContextAttributeName): @YES,
    };
    NSAttributedString *const str = [[NSAttributedString alloc] initWithString:@"\u2026" attributes:attrs];
    auto line =
        nc::base::CFPtr<CTLineRef>::adopt(CTLineCreateWithAttributedString(static_cast<CFAttributedStringRef>(str)));
    const size_t slot = next_slot++ % std::size(cache);
    cache[slot].font = _font;
    cache[slot].line = std::move(line);
    return cache[slot].line.get();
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
    nc::base::CFPtr<CTLineRef> m_BaseLine;
    double m_BaseLineWidth;
    nc::base::CFPtr<CTLineRef> m_TruncatedLine;
    double m_TruncatedForWidth;
    PanelViewFilenameTrimming m_TruncatedForMode;
    NSString *m_BuiltFilename;
    NSFont *m_BuiltFont;
    NSColor *m_BuiltTextColor;
    NSColor *m_BuiltBackgroundColor;
    NSColor *m_BuiltTagAccentColor;
    uint64_t m_BuiltThemeGeneration;
    NSAppearanceName m_BuiltAppearanceName;
    PanelViewFilenameTrimming m_BuiltTrimmingMode;
    std::optional<PanelViewFilenameTrimming> m_ExplicitTrimmingMode;
    nc::panel::data::QuickSearchHighlight m_BuiltHighlight;
    bool m_BuiltIsSymlink;
    bool m_BuiltPresentationValid;
    std::vector<nc::utility::Tags::Tag> m_Tags; // Consider a small vector of some sort
    NSTrackingArea *m_HoverTrackingArea;
    bool m_PermitFieldRenaming;
    __weak PanelListViewRowView *m_RowView;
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
        m_BaseLineWidth = 0.0;
        m_TruncatedForWidth = -1.0;
        m_TruncatedForMode = PanelViewFilenameTrimming::Middle;
        m_PermitFieldRenaming = false;
        m_BuiltTrimmingMode = PanelViewFilenameTrimming::Middle;
        m_BuiltThemeGeneration = 0;
        m_BuiltIsSymlink = false;
        m_BuiltPresentationValid = false;
    }
    return self;
}

- (void)viewDidMoveToSuperview
{
    [super viewDidMoveToSuperview];
    m_RowView = nc::objc_cast<PanelListViewRowView>(self.superview);
}

- (void)viewDidChangeEffectiveAppearance
{
    [super viewDidChangeEffectiveAppearance];
    [self setNeedsDisplay:true];
}

- (void)prepareForReuse
{
    [super prepareForReuse];
    [NCPanelFilenameHoverController.shared cancelForAnchorView:self];
    m_Filename = nil;
    m_Tags.clear();
    m_Icon = nil;
    m_BaseLine.reset();
    m_BaseLineWidth = 0.0;
    m_TruncatedLine.reset();
    m_TruncatedForWidth = -1.0;
    m_BuiltFilename = nil;
    m_BuiltPresentationValid = false;
    m_BuiltTextColor = nil;
    m_BuiltBackgroundColor = nil;
    m_BuiltTagAccentColor = nil;
    m_BuiltThemeGeneration = 0;
    m_BuiltAppearanceName = nil;
    m_RowView = nil;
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

- (PanelViewFilenameTrimming)trimmingMode
{
    if( m_ExplicitTrimmingMode.has_value() )
        return *m_ExplicitTrimmingMode;
    return NCAppDelegate.me != nil ? GetCurrentFilenamesTrimmingMode() : PanelViewFilenameTrimming::Middle;
}

- (void)setTrimmingMode:(PanelViewFilenameTrimming)_mode
{
    if( m_ExplicitTrimmingMode.has_value() && *m_ExplicitTrimmingMode == _mode )
        return;
    m_ExplicitTrimmingMode = _mode;
    if( m_BuiltTrimmingMode != _mode ) {
        m_BuiltTrimmingMode = _mode;
        m_TruncatedLine.reset();
        m_TruncatedForWidth = -1.0;
        [self setNeedsDisplay:true];
    }
}

- (void)setFilename:(NSString *)_filename andTags:(std::span<const nc::utility::Tags::Tag>)_tags
{
    const bool name_changed = (m_Filename != _filename) && ![m_Filename isEqualToString:_filename];
    const bool tags_changed = !std::ranges::equal(m_Tags, _tags);
    if( name_changed || tags_changed ) {
        [NCPanelFilenameHoverController.shared cancelForAnchorView:self];
        if( name_changed )
            m_Filename = _filename;
        if( tags_changed ) {
            m_Tags.assign(_tags.begin(), _tags.end());
            m_BuiltPresentationValid = false;
        }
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

- (CTLineRef)lineToDrawForWidth:(CGFloat)_avail_width ellipsis:(CTLineRef)_ellipsis
{
    if( !m_BaseLine || _avail_width <= 0.0 )
        return nullptr;
    const double avail = static_cast<double>(_avail_width);
    if( m_BaseLineWidth <= avail )
        return m_BaseLine.get();
    if( m_TruncatedForWidth != avail || m_TruncatedForMode != m_BuiltTrimmingMode ) {
        m_TruncatedLine = nc::base::CFPtr<CTLineRef>::adopt(
            CTLineCreateTruncatedLine(m_BaseLine.get(), avail, ToCTTruncationType(m_BuiltTrimmingMode), _ellipsis));
        m_TruncatedForWidth = avail;
        m_TruncatedForMode = m_BuiltTrimmingMode;
    }
    return m_TruncatedLine ? m_TruncatedLine.get() : _ellipsis;
}

- (void)drawRect:(NSRect) [[maybe_unused]] _dirtyRect
{
    PanelListViewRowView *const row_view = m_RowView ?: nc::objc_cast<PanelListViewRowView>(self.superview);
    if( !row_view )
        return;
    NCPanelListView *const list_view = row_view.listView;
    if( !list_view )
        return;

    const auto bounds = self.bounds;
    const auto geometry = list_view.geometry;

    [row_view.rowBackgroundColor set];
    NSRectFill(bounds);
    [PanelListViewTableView drawVerticalSeparatorForView:self];

    if( !m_BuiltPresentationValid || m_Filename.length == 0 )
        return;

    const bool is_symlink = row_view.item && row_view.item.IsSymlink();

    const auto text_segment_rect = [self calculateTextSegmentFromBounds:bounds andGeometry:geometry];
    if( m_BaseLine && text_segment_rect.size.width > 0.0 ) {
        const CTLineRef ellipsis = EllipsisLineForFont(m_BuiltFont ?: list_view.font);
        if( const CTLineRef line = [self lineToDrawForWidth:text_segment_rect.size.width ellipsis:ellipsis] ) {
            const CGContextRef context = NSGraphicsContext.currentContext.CGContext;
            const CGColorRef text_cg_color = row_view.rowTextColor.CGColor;
            CGContextSaveGState(context);
            CGContextClipToRect(
                context, CGRectMake(text_segment_rect.origin.x, 0.0, text_segment_rect.size.width, bounds.size.height));
            CGContextSetTextMatrix(context, CGAffineTransformIdentity);
            CGContextSetFillColorWithColor(context, text_cg_color);
            CGContextSetStrokeColorWithColor(context, text_cg_color);
            CGContextSetTextDrawingMode(context, kCGTextFill);
            CGContextSetTextPosition(context, text_segment_rect.origin.x, geometry.TextBaseLine());
            CTLineDraw(line, context);
            CGContextRestoreGState(context);
        }
    }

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
    PanelListViewRowView *const row_view = m_RowView ?: nc::objc_cast<PanelListViewRowView>(self.superview);
    if( !row_view )
        return;
    NSFont *const font = row_view.listView.font;
    if( !font )
        return;

    NSString *const filename = m_Filename ?: @"";
    const auto tm = self.trimmingMode;
    const auto highlight = row_view.qsHighlight;
    const bool is_symlink = row_view.item && row_view.item.IsSymlink();

    const bool filename_changed = (m_BuiltFilename != filename) && ![m_BuiltFilename isEqualToString:filename];
    const bool font_changed = (m_BuiltFont != font) && ![m_BuiltFont isEqual:font];
    const bool highlight_changed = (m_BuiltHighlight != highlight);
    const bool has_cached_line = (filename.length == 0 && !m_BaseLine) || (filename.length > 0 && m_BaseLine);
    const bool base_line_needs_rebuild = !has_cached_line || filename_changed || font_changed || highlight_changed;

    if( base_line_needs_rebuild ) {
        if( filename.length > 0 ) {
            NSDictionary *const attrs = @{
                NSFontAttributeName: font,
                static_cast<NSString *>(kCTForegroundColorFromContextAttributeName): @YES,
            };
            NSAttributedString *attr_str = nil;
            if( highlight.empty() ) {
                attr_str = [[NSAttributedString alloc] initWithString:filename attributes:attrs];
            }
            else {
                NSMutableAttributedString *const mutable_str =
                    [[NSMutableAttributedString alloc] initWithString:filename attributes:attrs];
                const auto fn_len = static_cast<size_t>(filename.length);
                const auto hl = highlight.unpack();
                for( size_t i = 0; i != hl.count; ++i ) {
                    if( hl.segments[i].offset < fn_len && hl.segments[i].offset + hl.segments[i].length <= fn_len ) {
                        const auto range = NSMakeRange(hl.segments[i].offset, hl.segments[i].length);
                        [mutable_str addAttribute:static_cast<NSString *>(kCTUnderlineStyleAttributeName)
                                            value:@(kCTUnderlineStyleSingle)
                                            range:range];
                    }
                }
                attr_str = mutable_str;
            }
            m_BaseLine = nc::base::CFPtr<CTLineRef>::adopt(
                CTLineCreateWithAttributedString(static_cast<CFAttributedStringRef>(attr_str)));
            m_BaseLineWidth =
                m_BaseLine ? std::max(0.0, CTLineGetTypographicBounds(m_BaseLine.get(), nullptr, nullptr, nullptr))
                           : 0.0;
        }
        else {
            m_BaseLine.reset();
            m_BaseLineWidth = 0.0;
        }
        m_TruncatedLine.reset();
        m_TruncatedForWidth = -1.0;
        m_BuiltFilename = filename;
        m_BuiltFont = font;
        m_BuiltHighlight = highlight;
    }

    const bool trimming_changed = (m_BuiltTrimmingMode != tm);
    if( trimming_changed ) {
        m_BuiltTrimmingMode = tm;
        m_TruncatedLine.reset();
        m_TruncatedForWidth = -1.0;
    }

    const auto theme = nc::CurrentTheme();
    const uint64_t theme_gen = theme ? theme->Generation() : 0;
    const NSAppearanceName appearance_name = self.effectiveAppearance.name;
    NSColor *const text_color = row_view.rowTextColor;
    NSColor *const bg_color = row_view.rowBackgroundColor;
    NSColor *const tag_accent = row_view.tagAccentColor;
    const bool text_color_changed = (m_BuiltTextColor != text_color) && ![m_BuiltTextColor isEqual:text_color];
    const bool bg_color_changed = (m_BuiltBackgroundColor != bg_color) && ![m_BuiltBackgroundColor isEqual:bg_color];
    const bool tag_accent_changed =
        (m_BuiltTagAccentColor != tag_accent) && ![m_BuiltTagAccentColor isEqual:tag_accent];
    const bool symlink_changed = (m_BuiltIsSymlink != is_symlink);
    const bool theme_changed = (m_BuiltThemeGeneration != theme_gen);
    const bool appearance_changed =
        (m_BuiltAppearanceName != appearance_name) && ![m_BuiltAppearanceName isEqualToString:appearance_name];

    if( !m_BuiltPresentationValid || base_line_needs_rebuild || trimming_changed || text_color_changed ||
        bg_color_changed || tag_accent_changed || symlink_changed || theme_changed || appearance_changed ) {
        m_BuiltTextColor = text_color;
        m_BuiltBackgroundColor = bg_color;
        m_BuiltTagAccentColor = tag_accent;
        m_BuiltIsSymlink = is_symlink;
        m_BuiltThemeGeneration = theme_gen;
        m_BuiltAppearanceName = appearance_name;
        m_BuiltPresentationValid = (filename.length > 0);
        [self setNeedsDisplay:true];
    }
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
    return m_RowView ?: nc::objc_cast<PanelListViewRowView>(self.superview);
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
    PanelListViewRowView *const row = self.row;
    if( !row || !row.listView )
        return false;
    const auto bounds = self.bounds;
    const auto geometry = row.listView.geometry;
    const auto text_rect = [self calculateTextSegmentFromBounds:bounds andGeometry:geometry];
    const auto width =
        std::min<CGFloat>(static_cast<CGFloat>(m_BaseLineWidth), std::max<CGFloat>(0.0, text_rect.size.width));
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
    PanelListViewRowView *const row = self.row;
    if( !row || !row.listView )
        return false;
    const auto bounds = self.bounds;
    const auto geometry = row.listView.geometry;
    const auto text_rect = [self calculateTextSegmentFromBounds:bounds andGeometry:geometry];
    const auto rendered_width =
        std::min<CGFloat>(static_cast<CGFloat>(m_BaseLineWidth), std::max<CGFloat>(0.0, text_rect.size.width));

    return _position.x <= std::max<CGFloat>(rendered_width, 32.) + text_rect.origin.x;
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
    PanelListViewRowView *const row_view = self.row;
    NCPanelListView *const list_view = row_view.listView;
    if( !list_view || !list_view.font )
        return;

    const NSRect text_rect = [self calculateTextSegmentFromBounds:self.bounds andGeometry:list_view.geometry];
    const CGFloat full_width = (m_BaseLine && (m_BuiltFont == list_view.font || [m_BuiltFont isEqual:list_view.font]))
                                   ? static_cast<CGFloat>(m_BaseLineWidth)
                                   : [m_Filename sizeWithAttributes:@{NSFontAttributeName: list_view.font}].width;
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
