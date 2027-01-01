// Copyright (C) 2016-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "PanelBriefViewItemCarrier.h"
#include "PanelBriefView.h"
#include "PanelBriefViewCollectionViewItem.h"
#include "../PanelView.h"
#include "../PanelViewPresentationSettings.h"
#include <Base/CFPtr.h>
#include <Base/dispatch_cpp.h>
#include <CoreText/CoreText.h>
#include <NimbleCommander/Bootstrap/AppDelegate.h>
#include <NimbleCommander/Core/Theming/Theme.h>
#include <Panel/PanelViewFieldEditor.h>
#include <Panel/UI/TagsPresentation.h>
#include <Utility/FontExtras.h>
#include <algorithm>
#include <optional>
#include <ranges>
#include <vector>

using namespace nc::panel;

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

@implementation PanelBriefViewItemCarrier {
    NSColor *m_BackgroundColor;
    NSColor *m_TagAccentColor;
    NSColor *m_TextColor;
    NSString *m_Filename;
    NSImage *m_Icon;
    nc::base::CFPtr<CTLineRef> m_BaseLine;
    double m_BaseLineWidth;
    nc::base::CFPtr<CTLineRef> m_TruncatedLine;
    double m_TruncatedForWidth;
    PanelViewFilenameTrimming m_TruncatedForMode;
    NSString *m_BuiltFilename;
    NSFont *m_BuiltFont;
    uint64_t m_BuiltThemeGeneration;
    NSAppearanceName m_BuiltAppearanceName;
    PanelViewFilenameTrimming m_BuiltTrimmingMode;
    std::optional<PanelViewFilenameTrimming> m_ExplicitTrimmingMode;
    nc::panel::data::QuickSearchHighlight m_BuiltHighlight;
    std::vector<nc::utility::Tags::Tag> m_BuiltTags;
    bool m_BuiltPresentationValid;
    PanelBriefViewItemLayoutConstants m_LayoutConstants;
    __weak PanelBriefViewItem *m_Controller;
    nc::panel::data::QuickSearchHighlight m_QSHighlight;
    NSTrackingArea *m_HoverTrackingArea;
    bool m_Highlighted;
    bool m_PermitFieldRenaming;
    bool m_IsDropTarget;
    bool m_IsSymlink;
}

@synthesize backgroundColor = m_BackgroundColor;
@synthesize tagAccentColor = m_TagAccentColor;
@synthesize filename = m_Filename;
@synthesize layoutConstants = m_LayoutConstants;
@synthesize controller = m_Controller;
@synthesize qsHighlight = m_QSHighlight;
@synthesize highlighted = m_Highlighted;

- (id)initWithFrame:(NSRect)frameRect
{
    self = [super initWithFrame:frameRect];
    if( self ) {
        self.autoresizingMask = NSViewNotSizable;
        self.autoresizesSubviews = false;
        self.postsFrameChangedNotifications = false;
        self.postsBoundsChangedNotifications = false;
        m_TextColor = NSColor.blackColor;
        m_Filename = @"";
        m_BaseLineWidth = 0.0;
        m_TruncatedForWidth = -1.0;
        m_TruncatedForMode = PanelViewFilenameTrimming::Middle;
        m_BuiltThemeGeneration = 0;
        m_BuiltTrimmingMode = PanelViewFilenameTrimming::Middle;
        m_BuiltPresentationValid = false;
        m_QSHighlight = {};
        m_PermitFieldRenaming = false;
        m_Highlighted = false;
        m_IsDropTarget = false;
        m_IsSymlink = false;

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

- (void)viewDidChangeEffectiveAppearance
{
    [super viewDidChangeEffectiveAppearance];
    if( m_IsDropTarget || m_Highlighted ) {
        [self.effectiveAppearance performAsCurrentDrawingAppearance:^{
          if( const auto theme = nc::CurrentTheme() )
              self.layer.borderColor = theme->FilePanelsGeneralDropBorderColor().CGColor;
        }];
    }
    [self setNeedsDisplay:true];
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

- (void)setFrameOrigin:(NSPoint)_new_origin
{
    if( NSEqualPoints(_new_origin, self.frame.origin) )
        return;
    [super setFrameOrigin:_new_origin];
    [self setNeedsDisplay:true];
}

- (void)setFrameSize:(NSSize)_new_size
{
    if( NSEqualSizes(_new_size, self.frame.size) )
        return;
    [super setFrameSize:_new_size];
    [self setNeedsDisplay:true];
}

- (void)setFrame:(NSRect)_new_frame
{
    if( NSEqualRects(_new_frame, self.frame) )
        return;
    [super setFrame:_new_frame];
    [self setNeedsDisplay:true];
}

- (NSRect)calculateTextSegmentFromBounds:(NSRect)bounds
{
    const int origin = m_LayoutConstants.icon_size ? (2 * m_LayoutConstants.inset_left) + m_LayoutConstants.icon_size
                                                   : m_LayoutConstants.inset_left;
    const auto item = m_Controller.item;
    const auto tags = item ? item.Tags() : std::span<const nc::utility::Tags::Tag>{};
    const auto tags_geom = TrailingTagsInplaceDisplay::Place(tags);
    const auto width = bounds.size.width - origin - m_LayoutConstants.inset_right - tags_geom.margin - tags_geom.width;
    return NSMakeRect(origin, 0, width, bounds.size.height);
}

static NSColor *Blend(NSColor *_front, NSColor *_back)
{
    const auto alpha = _front.alphaComponent;
    if( alpha == 1. )
        return _front;
    if( alpha == 0. )
        return _back;

    const auto cs = NSColorSpace.genericRGBColorSpace;
    _front = [_front colorUsingColorSpace:cs];
    _back = [_back colorUsingColorSpace:cs];
    const auto r = (_front.redComponent * alpha) + (_back.redComponent * (1. - alpha));
    const auto g = (_front.greenComponent * alpha) + (_back.greenComponent * (1. - alpha));
    const auto b = (_front.blueComponent * alpha) + (_back.blueComponent * (1. - alpha));
    return [NSColor colorWithCalibratedRed:r green:g blue:b alpha:1.];
}

- (NSColor *)deduceBackground:(NSRect)_bounds theme:(const nc::Theme &)_theme
{
    const bool is_odd = _bounds.size.height > 0.0 && (int(self.frame.origin.y / _bounds.size.height) % 2);
    auto c = is_odd ? _theme.FilePanelsBriefRegularOddRowBackgroundColor()
                    : _theme.FilePanelsBriefRegularEvenRowBackgroundColor();

    if( m_BackgroundColor ) {
        const auto alpha = m_BackgroundColor.alphaComponent;
        if( alpha == 1. )
            return m_BackgroundColor;
        return Blend(m_BackgroundColor, c);
    }
    else {
        return c;
    }
}

- (bool)syncTextPresentationWithFont:(NSFont *)_font
                        trimmingMode:(PanelViewFilenameTrimming)_tm
                     themeGeneration:(uint64_t)_theme_gen
{
    if( !_font )
        return false;

    NSString *const filename = m_Filename ?: @"";
    const bool filename_changed = (m_BuiltFilename != filename) && ![m_BuiltFilename isEqualToString:filename];
    const bool font_changed = (m_BuiltFont != _font) && ![m_BuiltFont isEqual:_font];
    const bool highlight_changed = (m_BuiltHighlight != m_QSHighlight);
    const bool has_cached_line = (filename.length == 0 && !m_BaseLine) || (filename.length > 0 && m_BaseLine);
    const bool base_line_needs_rebuild = !has_cached_line || filename_changed || font_changed || highlight_changed;

    if( base_line_needs_rebuild ) {
        if( filename.length > 0 ) {
            NSDictionary *const attrs = @{
                NSFontAttributeName: _font,
                static_cast<NSString *>(kCTForegroundColorFromContextAttributeName): @YES,
            };
            NSAttributedString *attr_str = nil;
            if( m_QSHighlight.empty() ) {
                attr_str = [[NSAttributedString alloc] initWithString:filename attributes:attrs];
            }
            else {
                NSMutableAttributedString *const mutable_str =
                    [[NSMutableAttributedString alloc] initWithString:filename attributes:attrs];
                const auto hl = m_QSHighlight.unpack();
                const auto fn_len = static_cast<size_t>(filename.length);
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
        m_BuiltFont = _font;
        m_BuiltHighlight = m_QSHighlight;
    }

    const bool trimming_changed = (m_BuiltTrimmingMode != _tm);
    if( trimming_changed ) {
        m_BuiltTrimmingMode = _tm;
        m_TruncatedLine.reset();
        m_TruncatedForWidth = -1.0;
    }

    const auto item = m_Controller.item;
    const auto tags = item ? item.Tags() : std::span<const nc::utility::Tags::Tag>{};
    const bool tags_changed = !std::ranges::equal(m_BuiltTags, tags);
    if( tags_changed )
        m_BuiltTags.assign(tags.begin(), tags.end());

    const NSAppearanceName appearance_name = self.effectiveAppearance.name;
    const bool theme_changed = (m_BuiltThemeGeneration != _theme_gen);
    const bool appearance_changed =
        (m_BuiltAppearanceName != appearance_name) && ![m_BuiltAppearanceName isEqualToString:appearance_name];

    const bool changed = !m_BuiltPresentationValid || base_line_needs_rebuild || trimming_changed || tags_changed ||
                         theme_changed || appearance_changed;
    m_BuiltThemeGeneration = _theme_gen;
    m_BuiltAppearanceName = appearance_name;
    m_BuiltPresentationValid = true;
    return changed;
}

- (void)ensureTextPresentationUpToDate
{
    const auto theme = nc::CurrentTheme();
    if( !theme )
        return;
    const uint64_t theme_gen = theme->Generation();
    const bool theme_changed = (m_BuiltThemeGeneration != theme_gen);
    if( [self syncTextPresentationWithFont:theme->FilePanelsBriefFont()
                              trimmingMode:self.trimmingMode
                           themeGeneration:theme_gen] ) {
        if( theme_changed && (m_IsDropTarget || m_Highlighted) ) {
            [self.effectiveAppearance performAsCurrentDrawingAppearance:^{
              self.layer.borderColor = theme->FilePanelsGeneralDropBorderColor().CGColor;
            }];
        }
        [self setNeedsDisplay:true];
    }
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

- (void)drawRect:(NSRect) [[maybe_unused]] _dirty_rect
{
    const auto bounds = self.bounds;
    const auto context = NSGraphicsContext.currentContext.CGContext;
    const auto theme = nc::CurrentTheme();
    NSFont *const font = theme->FilePanelsBriefFont();

    [self syncTextPresentationWithFont:font trimmingMode:self.trimmingMode themeGeneration:theme->Generation()];

    NSColor *const background = [self deduceBackground:bounds theme:*theme];
    CGContextSetFillColorWithColor(context, background.CGColor);
    CGContextFillRect(context, bounds);
    if( m_IsDropTarget || m_Highlighted ) {
        CGContextSetFillColorWithColor(
            context, [theme->FilePanelsGeneralDropBorderColor() colorWithAlphaComponent:0.12].CGColor);
        CGContextFillRect(context, bounds);
    }

    const auto grid_color = theme->FilePanelsBriefGridColor();
    CGContextSetFillColorWithColor(context, grid_color.CGColor);
    CGContextFillRect(context, NSMakeRect(bounds.size.width - 1, 0, 1, bounds.size.height));

    const auto text_segment_rect = [self calculateTextSegmentFromBounds:bounds];
    /* using additional 0.5 width to eliminate situations when truncation trims string due to
       rounding/rendering side effects */
    const CGFloat avail_width = text_segment_rect.size.width + 0.5;
    if( m_BaseLine && avail_width > 0.0 ) {
        const CTLineRef ellipsis = EllipsisLineForFont(m_BuiltFont ?: font);
        if( const CTLineRef line = [self lineToDrawForWidth:avail_width ellipsis:ellipsis] ) {
            const CGColorRef text_cg_color = (m_TextColor ?: NSColor.blackColor).CGColor;
            CGContextSaveGState(context);
            CGContextClipToRect(context, CGRectMake(text_segment_rect.origin.x, 0.0, avail_width, bounds.size.height));
            CGContextSetTextMatrix(context, CGAffineTransformIdentity);
            CGContextSetFillColorWithColor(context, text_cg_color);
            CGContextSetStrokeColorWithColor(context, text_cg_color);
            CGContextSetTextDrawingMode(context, kCGTextFill);
            CGContextSetTextPosition(context, text_segment_rect.origin.x, m_LayoutConstants.font_baseline);
            CTLineDraw(line, context);
            CGContextRestoreGState(context);
        }
    }

    const auto icon_rect = NSMakeRect(m_LayoutConstants.inset_left,
                                      ((bounds.size.height - m_LayoutConstants.icon_size) / 2.) + 0.5,
                                      m_LayoutConstants.icon_size,
                                      m_LayoutConstants.icon_size);
    const NSRect icon_draw_rect = AspectFitRect(m_Icon, icon_rect);
    [m_Icon drawInRect:icon_draw_rect
              fromRect:NSZeroRect
             operation:NSCompositingOperationSourceOver
              fraction:1.0
        respectFlipped:false
                 hints:nil];

    // Draw symlink arrow over an icon
    if( m_IsSymlink )
        [nc::panel::SymlinkArrowImage() drawInRect:icon_rect
                                          fromRect:NSZeroRect
                                         operation:NSCompositingOperationSourceOver
                                          fraction:1.0
                                    respectFlipped:false
                                             hints:nil];

    if( const auto item = m_Controller.item ) {
        if( const auto tags = item.Tags(); !tags.empty() ) {
            const auto tags_geom = TrailingTagsInplaceDisplay::Place(tags);
            TrailingTagsInplaceDisplay::Draw(text_segment_rect.origin.x + text_segment_rect.size.width +
                                                 tags_geom.margin,
                                             bounds.size.height,
                                             tags,
                                             m_TagAccentColor,
                                             background);
        }
    }
}

- (BOOL)acceptsFirstMouse:(NSEvent *) [[maybe_unused]] _event
{
    /* really always??? */
    return true;
}

- (BOOL)shouldDelayWindowOrderingForEvent:(NSEvent *) [[maybe_unused]] _event
{
    /* really always??? */
    return true;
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
    const auto bounds = self.bounds;
    const auto text_segment_rect = [self calculateTextSegmentFromBounds:bounds];
    const auto width =
        std::min<CGFloat>(static_cast<CGFloat>(m_BaseLineWidth), std::max<CGFloat>(0.0, text_segment_rect.size.width));
    const auto hit_rect = NSMakeRect(text_segment_rect.origin.x, 0., width, bounds.size.height);
    return NSPointInRect(_position, hit_rect);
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

    const auto my_index = m_Controller.itemIndex;
    if( my_index < 0 )
        return;

    m_PermitFieldRenaming = m_Controller.selected && m_Controller.panelActive && HasNoModifiers(_event) &&
                            [self filenameHitTest:local_point];

    [m_Controller.briefView.panelView panelItem:my_index mouseDown:_event];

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
        PanelView *const pv = m_Controller.briefView.panelView;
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
        [m_Controller.briefView.panelView panelItem:my_index dblClick:_event];
    }

    m_PermitFieldRenaming = false;
    g_ItemReadyToDrag = false;
    g_MouseDownCarrier = nullptr;
    g_LastMouseDownPos = {};
}

- (void)mouseDragged:(NSEvent *)event
{
    const auto max_drag_dist = 10.;
    if( g_ItemReadyToDrag && g_MouseDownCarrier == (__bridge void *)self ) {
        const auto lp = [self convertPoint:event.locationInWindow fromView:nil];
        const auto dist = hypot(lp.x - g_LastMouseDownPos.x, lp.y - g_LastMouseDownPos.y);
        if( dist > max_drag_dist ) {
            const auto my_index = m_Controller.itemIndex;
            if( my_index < 0 )
                return;

            [m_Controller.briefView.panelView panelItem:my_index mouseDragged:event];
            g_ItemReadyToDrag = false;
            g_MouseDownCarrier = nullptr;
            g_LastMouseDownPos = {};
        }
    }
}

- (NSMenu *)menuForEvent:(NSEvent *)_event
{
    const auto my_index = m_Controller.itemIndex;
    if( my_index < 0 )
        return nil;

    return [m_Controller.briefView.panelView panelItem:my_index menuForForEvent:_event];
}

- (NSImage *)icon
{
    return m_Icon;
}

- (void)setIcon:(NSImage *)icon
{
    if( m_Icon != icon ) {
        m_Icon = icon;
        [self setNeedsDisplay:true];
    }
}

- (NSColor *)filenameColor
{
    return m_TextColor;
}

- (void)setFilenameColor:(NSColor *)filenameColor
{
    NSColor *const color = filenameColor ?: NSColor.blackColor;
    if( m_TextColor != color && ![m_TextColor isEqual:color] ) {
        m_TextColor = color;
        [self setNeedsDisplay:true];
    }
}

- (void)setBackgroundColor:(NSColor *)background
{
    if( m_BackgroundColor != background && ![m_BackgroundColor isEqual:background] ) {
        m_BackgroundColor = background;
        [self setNeedsDisplay:true];
    }
}

- (void)setTagAccentColor:(NSColor *)tagAccentColor
{
    if( m_TagAccentColor != tagAccentColor && ![m_TagAccentColor isEqual:tagAccentColor] ) {
        m_TagAccentColor = tagAccentColor;
        [self setNeedsDisplay:true];
    }
}

- (void)setFilename:(NSString *)filename
{
    NSString *const normalized = filename ?: @"";
    const bool name_changed = (m_Filename != normalized) && ![m_Filename isEqualToString:normalized];
    if( name_changed ) {
        [NCPanelFilenameHoverController.shared cancelForAnchorView:self];
        m_Filename = normalized;
    }
    [self ensureTextPresentationUpToDate];
}

- (void)setQsHighlight:(nc::panel::data::QuickSearchHighlight)qsHighlight
{
    if( m_QSHighlight != qsHighlight ) {
        m_QSHighlight = qsHighlight;
        [self ensureTextPresentationUpToDate];
    }
}

- (void)setupFieldEditor:(NCPanelViewFieldEditor *)_editor
{
    [NCPanelFilenameHoverController.shared cancelForAnchorView:self];
    const auto line_padding = 2.;

    const auto bounds = self.bounds;
    auto text_segment_rect = [self calculateTextSegmentFromBounds:bounds];
    auto fi = nc::utility::FontGeometryInfo(nc::CurrentTheme()->FilePanelsBriefFont());

    // let the editor occupy the entire text segment and ensure that it is vertically centered within our view
    text_segment_rect.origin.y = m_LayoutConstants.font_baseline - fi.Descent();
    text_segment_rect.origin.x -= line_padding;
    text_segment_rect.size.height = bounds.size.height - (text_segment_rect.origin.y * 2.);
    text_segment_rect.size.width += 1.; // cover for any roundings potentially caused by compressing
    _editor.frame = text_segment_rect;

    NSTextView *tv = _editor.documentView;
    tv.font = nc::CurrentTheme()->FilePanelsBriefFont();
    tv.textContainerInset = NSMakeSize(0, text_segment_rect.size.height - fi.LineHeight());
    tv.textContainer.lineFragmentPadding = line_padding;

    [self addSubview:_editor];
}

- (void)setHighlighted:(bool)highlighted
{
    if( m_Highlighted != highlighted ) {
        m_Highlighted = highlighted;
        [self updateBorder];
    }
}

- (bool)validateDropHitTest:(id<NSDraggingInfo>)sender
{
    const auto bounds = self.bounds;
    const auto text_segment_rect = [self calculateTextSegmentFromBounds:bounds];
    const auto rendered_width =
        std::min<CGFloat>(static_cast<CGFloat>(m_BaseLineWidth), std::max<CGFloat>(0.0, text_segment_rect.size.width));
    const auto position = [self convertPoint:sender.draggingLocation fromView:nil];
    return position.x < text_segment_rect.origin.x + std::max<CGFloat>(rendered_width, 32.);
}

- (NSDragOperation)draggingEntered:(id<NSDraggingInfo>)sender
{
    const auto my_index = m_Controller.itemIndex;
    if( my_index < 0 )
        return NSDragOperationNone;

    [m_Controller.briefView.panelView panelDragHoverItemView:self containerView:self.superview];

    if( [self validateDropHitTest:sender] ) {
        const auto op = [m_Controller.briefView.panelView panelItem:my_index operationForDragging:sender];
        if( op != NSDragOperationNone ) {
            self.isDropTarget = true;
            [self.superview draggingExited:sender];
            return op;
        }
    }

    self.isDropTarget = false;
    return [self.superview draggingEntered:sender];
}

- (NSDragOperation)draggingUpdated:(id<NSDraggingInfo>)sender
{
    return [self draggingEntered:sender];
}

- (void)draggingExited:(id<NSDraggingInfo>)sender
{
    if( self.isDropTarget ) {
        self.isDropTarget = false;
    }
    [m_Controller.briefView.panelView panelDragExitView:self];
    [self.superview draggingExited:sender];
}

- (void)draggingEnded:(id<NSDraggingInfo>) [[maybe_unused]] sender
{
    self.isDropTarget = false;
    [m_Controller.briefView.panelView panelDragEnded];
}

- (BOOL)prepareForDragOperation:(id<NSDraggingInfo>) [[maybe_unused]] sender
{
    // possibly add some checking stage here later
    return YES;
}

- (BOOL)performDragOperation:(id<NSDraggingInfo>)sender
{
    const auto my_index = m_Controller.itemIndex;
    if( my_index < 0 )
        return false;

    if( self.isDropTarget && !m_Controller.briefView.panelView.isDragFolderShieldActive ) {
        self.isDropTarget = false;
        return [m_Controller.briefView.panelView panelItem:my_index performDragOperation:sender];
    }
    else {
        self.isDropTarget = false;
        return [self.superview performDragOperation:sender];
    }
}

- (bool)isDropTarget
{
    return m_IsDropTarget;
}

- (void)setIsDropTarget:(bool)isDropTarget
{
    if( m_IsDropTarget != isDropTarget ) {
        m_IsDropTarget = isDropTarget;
        [self updateBorder];
    }
}

- (void)updateBorder
{
    if( m_IsDropTarget || m_Highlighted ) {
        self.layer.borderWidth = 1.5;
        self.layer.cornerRadius = 4.0;
        [self.effectiveAppearance performAsCurrentDrawingAppearance:^{
          self.layer.borderColor = nc::CurrentTheme()->FilePanelsGeneralDropBorderColor().CGColor;
        }];
    }
    else {
        self.layer.borderWidth = 0;
        self.layer.cornerRadius = 0;
    }
    [self setNeedsDisplay:true];
}

- (void)setLayoutConstants:(PanelBriefViewItemLayoutConstants)layoutConstants
{
    if( m_LayoutConstants != layoutConstants ) {
        m_LayoutConstants = layoutConstants;
        [self setNeedsDisplay:true];
    }
}

- (bool)isSymlink
{
    return m_IsSymlink;
}

- (void)setIsSymlink:(bool)isSymlink
{
    if( m_IsSymlink != isSymlink ) {
        m_IsSymlink = isSymlink;
        [self setNeedsDisplay:true];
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
    if( !m_Controller || !m_Controller.item || !m_Filename || m_Filename.length == 0 || self.subviews.count > 0 )
        return;
    NSFont *const font = nc::CurrentTheme()->FilePanelsBriefFont();
    if( !font )
        return;

    const NSRect text_rect = [self calculateTextSegmentFromBounds:self.bounds];
    const CGFloat full_width = (m_BaseLine && (m_BuiltFont == font || [m_BuiltFont isEqual:font]))
                                   ? static_cast<CGFloat>(m_BaseLineWidth)
                                   : [m_Filename sizeWithAttributes:@{NSFontAttributeName: font}].width;
    if( full_width > text_rect.size.width + 0.5 ) {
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
