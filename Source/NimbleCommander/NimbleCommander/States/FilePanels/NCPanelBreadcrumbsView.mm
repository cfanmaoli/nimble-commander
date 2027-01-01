// Copyright (C) 2016-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#import "NCPanelBreadcrumbsView.h"
#include "NCPanelPathBarPresentation.h"
#include <Base/CFPtr.h>
#include <CoreText/CoreText.h>
#include <Utility/ObjCpp.h>
#include <algorithm>
#include <cmath>
#include <optional>
#include <string>
#include <vector>

static NSString *const kSep = @"›";

static std::optional<std::string> NCBreadcrumbOptionalUTF8(NSString *_Nullable s) noexcept
{
    if( s.length == 0 )
        return std::nullopt;
    const char *const u = s.UTF8String;
    if( !u )
        return std::nullopt;
    return std::string{u};
}

static NSString *NCBreadcrumbLabel(const nc::panel::PanelHeaderBreadcrumb &breadcrumb) noexcept
{
    return breadcrumb.label ?: @"";
}

static NSString *NCBreadcrumbNavigatePath(const nc::panel::PanelHeaderBreadcrumb &breadcrumb) noexcept
{
    if( !breadcrumb.navigate_to_vfs_path.has_value() || breadcrumb.navigate_to_vfs_path->empty() )
        return @"";
    return [NSString stringWithUTF8String:breadcrumb.navigate_to_vfs_path->c_str()] ?: @"";
}

static NSRect NCBreadcrumbPaddedLinkRect(NSRect hoverBase, CGFloat padX, CGFloat padYTop, CGFloat padYBottom) noexcept
{
    return NSMakeRect(hoverBase.origin.x - padX,
                      hoverBase.origin.y - padYTop,
                      hoverBase.size.width + (2. * padX),
                      hoverBase.size.height + padYTop + padYBottom);
}

/// Extra horizontal/vertical expansion applied to stored link rects during hit testing so narrow
/// glyphs and separator gaps remain easy to click. Values are empirical: ~2pts at 13pt, scaling
/// gently with font size. Vertical slop is small because the header row already fills the strip.
static CGFloat NCBreadcrumbHitTestHorizontalSlop(NSFont *font) noexcept
{
    const CGFloat ps = font != nil ? font.pointSize : 13.;
    return std::max<CGFloat>(3., std::floor(ps * 0.22));
}

static CGFloat NCBreadcrumbHitTestVerticalSlop(NSFont *font) noexcept
{
    const CGFloat ps = font != nil ? font.pointSize : 13.;
    return std::max<CGFloat>(1., std::floor(ps * 0.08));
}

/// Points per pixel for this view (1 on non-Retina, 2 on typical Retina). Used to snap coordinates to the device pixel
/// grid.
static CGFloat NCBreadcrumbViewBackingScale(NSView *view) noexcept
{
    NSWindow *const win = view.window;
    CGFloat s = win != nil ? win.backingScaleFactor : 0.;
    if( s <= 0. && win != nil && win.screen != nil )
        s = win.screen.backingScaleFactor;
    if( s <= 0. )
        s = NSScreen.mainScreen.backingScaleFactor;
    if( s <= 0. )
        s = 2.;
    return s;
}

static inline CGFloat NCBreadcrumbAlignToPixelGrid(CGFloat value, CGFloat scale) noexcept
{
    return std::round(value * scale) / scale;
}

/// Snaps all four edges of a rect to the device pixel grid. Applied to the hover pill before filling
/// so the rounded rect has crisp edges on both @1x and @2x displays.
static NSRect NCBreadcrumbPixelAlignRect(NSRect r, CGFloat scale) noexcept
{
    const CGFloat x0 = std::round(r.origin.x * scale) / scale;
    const CGFloat y0 = std::round(r.origin.y * scale) / scale;
    const CGFloat x1 = std::round((r.origin.x + r.size.width) * scale) / scale;
    const CGFloat y1 = std::round((r.origin.y + r.size.height) * scale) / scale;
    return NSMakeRect(x0, y0, x1 - x0, y1 - y0);
}

/// Horizontal padding on each side of the › separator glyph: half the em size (rounded), floor 2pt, reads well at any
/// font size.
static CGFloat NCBreadcrumbSeparatorSideInset(NSFont *font) noexcept
{
    const CGFloat pointSize = font != nil ? font.pointSize : 13.;
    return std::max<CGFloat>(2., std::round(pointSize * 0.5));
}

// Returns the vertical nudge (in points) to push the › glyph up for optical alignment with text.
// The › sits visually at x-height level while text glyphs reach cap height, so the glyph reads
// as low. The nudge is calculated as: coefficient * (capHeight - xHeight) — the gap between caps and lowercase —
// snapped to the physical pixel grid with a minimum of 1 physical pixel.
static CGFloat NCBreadcrumbSeparatorVerticalNudge(NSFont *font, CGFloat backingScale, CGFloat coefficient) noexcept
{
    const CGFloat capToX = font != nil ? std::max(0., font.capHeight - font.xHeight) : 2.3;
    const CGFloat raw = capToX * coefficient;
    return -(std::max(std::round(raw * backingScale), 1.) / backingScale);
}

namespace {

struct MeasuredLine {
    nc::base::CFPtr<CTLineRef> line;
    CGFloat advance = 0.0;
    bool has_label = false;
};

struct VisibleSegmentLayout {
    NSInteger crumb_index = 0;
    CGFloat x = 0.0;
    CGFloat advance = 0.0;
    NSRect hover_base = NSZeroRect;
    NSRect link_rect = NSZeroRect;
};

MeasuredLine MeasureCoreTextLine(NSString *text, NSFont *font)
{
    if( text.length == 0 || font == nil )
        return {};
    NSDictionary *const attrs = @{
        NSFontAttributeName: font,
        static_cast<NSString *>(kCTForegroundColorFromContextAttributeName): @YES,
    };
    NSAttributedString *const as = [[NSAttributedString alloc] initWithString:text attributes:attrs];
    auto line =
        nc::base::CFPtr<CTLineRef>::adopt(CTLineCreateWithAttributedString(static_cast<CFAttributedStringRef>(as)));
    if( !line )
        return {.line = {}, .advance = 0.0, .has_label = true};
    CGFloat ascent = 0.0;
    CGFloat descent = 0.0;
    CGFloat leading = 0.0;
    const double raw_width = CTLineGetTypographicBounds(line.get(), &ascent, &descent, &leading);
    const CGFloat advance = static_cast<CGFloat>(std::max(0.0, raw_width));
    return {.line = std::move(line), .advance = advance, .has_label = true};
}

} // namespace

@implementation NCPanelBreadcrumbsView {
    std::vector<nc::panel::PanelHeaderBreadcrumb> m_Breadcrumbs;
    /// Cached CoreText lines shaped once per breadcrumbs/font change.
    NSFont *m_MeasuredFont;
    MeasuredLine m_EllipsisLine;
    MeasuredLine m_SeparatorLine;
    CGFloat m_SepSideInset;
    CGFloat m_SepAdvance;
    std::vector<MeasuredLine> m_MeasuredSegments;
    bool m_LinesDirty;

    /// Positioned visible segments computed in rebuildLayout (reused buffer; zero allocations on width resize).
    std::vector<VisibleSegmentLayout> m_VisibleLayout;
    NSInteger m_LayoutStartIndex;
    CGFloat m_ContentOriginX;
    CGFloat m_BaselineY;
}

@synthesize crumbDelegate = _crumbDelegate;
@synthesize hoveredSegmentIndex = _hoveredSegmentIndex;
@synthesize crumbFont = _crumbFont;
@synthesize textColor = _textColor;
@synthesize linkColor = _linkColor;
@synthesize separatorColor = _separatorColor;
@synthesize hoverFillColor = _hoverFillColor;
@synthesize hoverPadX = _hoverPadX;
@synthesize hoverPadY = _hoverPadY;
@synthesize hoverCornerRadius = _hoverCornerRadius;
@synthesize separatorVerticalNudgeCoefficient = _separatorVerticalNudgeCoefficient;
@synthesize menuForEventBlock = _menuForEventBlock;

- (instancetype)initWithFrame:(NSRect)frameRect
{
    self = [super initWithFrame:frameRect];
    if( self ) {
        self.hoveredSegmentIndex = -1;
        m_SepSideInset = 0.;
        m_SepAdvance = 0.;
        m_LinesDirty = true;
        m_LayoutStartIndex = 0;
        m_ContentOriginX = 0.;
        m_BaselineY = 0.;
    }
    return self;
}

- (BOOL)isFlipped
{
    return YES;
}

- (void)setCrumbFont:(NSFont *)crumbFont
{
    if( _crumbFont == crumbFont || [_crumbFont isEqual:crumbFont] )
        return;
    _crumbFont = crumbFont;
    m_LinesDirty = true;
}

- (void)setBreadcrumbs:(const std::vector<nc::panel::PanelHeaderBreadcrumb> &)breadcrumbs
{
    bool labels_changed = (m_Breadcrumbs.size() != breadcrumbs.size());
    if( !labels_changed ) {
        for( size_t i = 0; i < breadcrumbs.size(); ++i ) {
            NSString *const a = NCBreadcrumbLabel(m_Breadcrumbs[i]);
            NSString *const b = NCBreadcrumbLabel(breadcrumbs[i]);
            if( a != b && ![a isEqualToString:b] ) {
                labels_changed = true;
                break;
            }
        }
    }
    m_Breadcrumbs = breadcrumbs;
    if( labels_changed )
        m_LinesDirty = true;
    [self rebuildLayout];
    [self setNeedsDisplay:YES];
}

- (void)ensureMeasuredLinesForFont:(NSFont *)font
{
    const bool font_changed = (m_MeasuredFont == nil || (m_MeasuredFont != font && ![m_MeasuredFont isEqual:font]));
    if( !m_LinesDirty && !font_changed && m_MeasuredSegments.size() == m_Breadcrumbs.size() )
        return;

    if( font_changed ) {
        m_EllipsisLine = MeasureCoreTextLine(@"… ", font);
        m_SeparatorLine = MeasureCoreTextLine(kSep, font);
        m_SepSideInset = NCBreadcrumbSeparatorSideInset(font);
        m_SepAdvance = m_SeparatorLine.advance + (2. * m_SepSideInset);
        m_MeasuredFont = font;
    }

    m_MeasuredSegments.clear();
    m_MeasuredSegments.reserve(m_Breadcrumbs.size());
    for( const auto &segment : m_Breadcrumbs )
        m_MeasuredSegments.push_back(MeasureCoreTextLine(NCBreadcrumbLabel(segment), font));
    m_LinesDirty = false;
}

- (void)rebuildLayout
{
    m_VisibleLayout.clear();
    m_LayoutStartIndex = 0;
    m_ContentOriginX = 0.;
    m_BaselineY = 0.;

    const auto &breadcrumbs = m_Breadcrumbs;
    const CGFloat boundsW = NSWidth(self.bounds);
    if( breadcrumbs.empty() || boundsW < 8. )
        return;

    NSFont *const font = self.crumbFont ?: [NSFont systemFontOfSize:13.];
    [self ensureMeasuredLinesForFont:font];

    // Horizontal inset from view edges to breadcrumb content (not font-derived; pairs with truncation/centering math).
    const CGFloat pad = 6.;
    const NSInteger count = static_cast<NSInteger>(breadcrumbs.size());

    // Single right-to-left O(K) pass over cached advances to find the leftmost start index whose
    // trail (including leading ellipsis when start > 0 and both side paddings) fits within boundsW.
    // Always keep at least the last segment (current folder).
    NSInteger bestStart = count - 1;
    CGFloat bestTrailW = 0.;
    CGFloat suffixW = 0.;
    bool hasAnyAfter = false;
    for( NSInteger i = count - 1; i >= 0; --i ) {
        const auto &seg = m_MeasuredSegments[static_cast<size_t>(i)];
        if( seg.has_label ) {
            if( hasAnyAfter )
                suffixW += m_SepAdvance;
            suffixW += seg.advance;
            hasAnyAfter = true;
        }
        const CGFloat trailW = suffixW + (i > 0 ? m_EllipsisLine.advance : 0.);
        const CGFloat totalW = (2. * pad) + trailW;
        if( i == count - 1 || totalW <= boundsW ) {
            bestStart = i;
            bestTrailW = trailW;
        }
    }

    m_LayoutStartIndex = bestStart;
    const CGFloat backingScale = NCBreadcrumbViewBackingScale(self);
    if( bestStart > 0 ) {
        // Truncated: keep trail aligned to the leading padding (Finder-style).
        m_ContentOriginX = NCBreadcrumbAlignToPixelGrid(pad, backingScale);
    }
    else {
        // Full path fits: center the trail horizontally, snapped to the pixel grid.
        m_ContentOriginX =
            NCBreadcrumbAlignToPixelGrid(std::max<CGFloat>(0., (boundsW - bestTrailW) * 0.5), backingScale);
    }

    const CGFloat stripH = NSHeight(self.bounds);
    const CGFloat capH = font.capHeight > 0. ? font.capHeight : font.ascender;
    // Place the cap-height band centered vertically inside the strip (flipped coordinates: +Y downward).
    m_BaselineY = (stripH + capH) * 0.5;
    const CGFloat hoverY = (stripH - capH) * 0.5;

    const CGFloat padX = self.hoverPadX;
    const CGFloat padY = self.hoverPadY;

    CGFloat x = m_ContentOriginX;
    if( bestStart > 0 )
        x += m_EllipsisLine.advance;

    bool firstVisible = true;
    for( NSInteger i = bestStart; i < count; ++i ) {
        const auto &seg = m_MeasuredSegments[static_cast<size_t>(i)];
        if( !seg.has_label )
            continue;
        if( !firstVisible )
            x += m_SepAdvance;
        firstVisible = false;

        const NSRect hoverBase = NSMakeRect(x, hoverY, seg.advance, capH);
        const NSRect linkRect = NCBreadcrumbPaddedLinkRect(hoverBase, padX, padY, padY);
        m_VisibleLayout.push_back(VisibleSegmentLayout{
            .crumb_index = i,
            .x = x,
            .advance = seg.advance,
            .hover_base = hoverBase,
            .link_rect = linkRect,
        });
        x += seg.advance;
    }
}

- (void)setFrameSize:(NSSize)newSize
{
    [super setFrameSize:newSize];
    self.needsLayout = YES;
}

- (void)layout
{
    [super layout];
    [self rebuildLayout];
}

- (NSInteger)segmentIndexAtPoint:(NSPoint)p
{
    NSFont *const font = self.crumbFont ?: [NSFont systemFontOfSize:13.];
    const CGFloat hSlop = NCBreadcrumbHitTestHorizontalSlop(font);
    const CGFloat vSlop = NCBreadcrumbHitTestVerticalSlop(font);
    for( const auto &vis : m_VisibleLayout ) {
        const NSRect r = NSInsetRect(vis.link_rect, -hSlop, -vSlop);
        if( NSPointInRect(p, r) )
            return vis.crumb_index;
    }
    return -1;
}

- (nullable NSString *)posixPathAtViewPoint:(NSPoint)p
                          fallbackPOSIXPath:(nullable NSString *)fallback
                                  plainPath:(nullable NSString *)plain
{
    if( m_Breadcrumbs.empty() )
        return plain.length ? plain : nil;
    const NSInteger idx = [self segmentIndexAtPoint:p];
    if( idx < 0 ) {
        if( fallback.length )
            return fallback;
        return plain.length ? plain : nil;
    }
    const auto &segment = m_Breadcrumbs[static_cast<size_t>(idx)];
    const auto resolved = nc::panel::ResolvePanelBreadcrumbSegmentPOSIXForMenu(segment.is_current_directory,
                                                                               segment.navigate_to_vfs_path,
                                                                               NCBreadcrumbOptionalUTF8(fallback),
                                                                               NCBreadcrumbOptionalUTF8(plain));
    if( !resolved.has_value() )
        return nil;
    return [NSString stringWithUTF8String:resolved->c_str()];
}

- (void)drawRect:(NSRect)dirtyRect
{
    (void)dirtyRect;
    if( m_Breadcrumbs.empty() || NSWidth(self.bounds) < 8. )
        return;

    const CGContextRef ctx = NSGraphicsContext.currentContext.CGContext;
    if( ctx == nullptr )
        return;

    const NSInteger start = m_LayoutStartIndex;
    const CGFloat stripH = NSHeight(self.bounds);
    const CGFloat boundsW = NSWidth(self.bounds);
    const CGFloat backingScale = NCBreadcrumbViewBackingScale(self);
    const CGFloat alignedBaselineY = NCBreadcrumbAlignToPixelGrid(m_BaselineY, backingScale);
    const CGFloat sepNudge =
        NCBreadcrumbSeparatorVerticalNudge(self.crumbFont, backingScale, self.separatorVerticalNudgeCoefficient);
    const CGFloat alignedSepBaselineY = NCBreadcrumbAlignToPixelGrid(m_BaselineY + sepNudge, backingScale);

    const CGColorRef textCGColor = (self.textColor ?: NSColor.textColor).CGColor;
    const CGColorRef linkCGColor = (self.linkColor ?: NSColor.linkColor).CGColor;
    const CGColorRef sepCGColor = (self.separatorColor ?: NSColor.secondaryLabelColor).CGColor;

    CGContextSaveGState(ctx);
    CGContextClipToRect(ctx, CGRectMake(0., 0., boundsW, stripH));
    CGContextSetTextMatrix(ctx, CGAffineTransformMakeScale(1.0, -1.0));
    CGContextSetTextDrawingMode(ctx, kCGTextFill);

    if( start > 0 && m_EllipsisLine.line ) {
        CGContextSetFillColorWithColor(ctx, textCGColor);
        CGContextSetTextPosition(ctx, NCBreadcrumbAlignToPixelGrid(m_ContentOriginX, backingScale), alignedBaselineY);
        CTLineDraw(m_EllipsisLine.line.get(), ctx);
    }

    const bool hasHoverFill = (self.hoverFillColor != nil && self.hoverFillColor != NSColor.clearColor);
    for( size_t idx = 0; idx < m_VisibleLayout.size(); ++idx ) {
        const auto &vis = m_VisibleLayout[idx];
        const NSInteger i = vis.crumb_index;

        if( idx > 0 && m_SeparatorLine.line ) {
            const CGFloat sepX = vis.x - m_SepAdvance + m_SepSideInset;
            CGContextSetFillColorWithColor(ctx, sepCGColor);
            CGContextSetTextPosition(ctx, NCBreadcrumbAlignToPixelGrid(sepX, backingScale), alignedSepBaselineY);
            CTLineDraw(m_SeparatorLine.line.get(), ctx);
        }

        if( hasHoverFill && self.hoveredSegmentIndex == i ) {
            const NSRect hr = NCBreadcrumbPixelAlignRect(vis.link_rect, backingScale);
            if( hr.size.width >= 1. && hr.size.height >= 0.5 ) {
                const CGFloat cr = static_cast<CGFloat>(self.hoverCornerRadius);
                CGContextSetFillColorWithColor(ctx, self.hoverFillColor.CGColor);
                if( cr > 0. ) {
                    const CGFloat radius = std::min({cr, hr.size.width * 0.5, hr.size.height * 0.5});
                    const CGPathRef pill = CGPathCreateWithRoundedRect(hr, radius, radius, nullptr);
                    CGContextAddPath(ctx, pill);
                    CGContextFillPath(ctx);
                    CGPathRelease(pill);
                }
                else {
                    CGContextFillRect(ctx, hr);
                }
            }
        }

        if( static_cast<size_t>(i) < m_MeasuredSegments.size() ) {
            const auto &measured = m_MeasuredSegments[static_cast<size_t>(i)];
            if( measured.line ) {
                const auto &segment = m_Breadcrumbs[static_cast<size_t>(i)];
                const bool isLink = segment.navigate_to_vfs_path.has_value() && !segment.is_current_directory;
                CGContextSetFillColorWithColor(ctx, isLink ? linkCGColor : textCGColor);
                CGContextSetTextPosition(ctx, NCBreadcrumbAlignToPixelGrid(vis.x, backingScale), alignedBaselineY);
                CTLineDraw(measured.line.get(), ctx);
            }
        }
    }

    CGContextRestoreGState(ctx);
}

- (void)updateTrackingAreas
{
    [super updateTrackingAreas];
    for( NSTrackingArea *ta in [self.trackingAreas copy] )
        if( ta.owner == self )
            [self removeTrackingArea:ta];
    if( self.bounds.size.width > 1 && self.bounds.size.height > 1 ) {
        NSTrackingArea *const ta = [[NSTrackingArea alloc]
            initWithRect:self.bounds
                 options:NSTrackingMouseMoved | NSTrackingMouseEnteredAndExited | NSTrackingActiveInKeyWindow
                   owner:self
                userInfo:nil];
        [self addTrackingArea:ta];
    }
}

- (void)mouseMoved:(NSEvent *)event
{
    // A plain, non-interactive path (e.g. a temporary panel) must not look clickable.
    const NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    const NSInteger idx = self.crumbDelegate != nil ? [self segmentIndexAtPoint:p] : -1;
    if( idx != self.hoveredSegmentIndex ) {
        self.hoveredSegmentIndex = idx;
        [self setNeedsDisplay:YES];
    }
}

- (void)mouseExited:(NSEvent *)event
{
    (void)event;
    self.hoveredSegmentIndex = -1;
    [self setNeedsDisplay:YES];
}

- (void)mouseDown:(NSEvent *)event
{
    if( !self.crumbDelegate ) {
        [super mouseDown:event];
        return;
    }

    if( [self.crumbDelegate respondsToSelector:@selector(breadcrumbsViewWillHandleMouseDown:)] )
        [self.crumbDelegate breadcrumbsViewWillHandleMouseDown:self];

    if( event.clickCount >= 2 ) {
        if( [self.crumbDelegate respondsToSelector:@selector(breadcrumbsViewDidRequestFullPathSelection:)] )
            [self.crumbDelegate breadcrumbsViewDidRequestFullPathSelection:self];
        return;
    }
    const NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    const NSInteger idx = [self segmentIndexAtPoint:p];
    if( idx < 0 ) {
        if( event.clickCount == 1 &&
            [self.crumbDelegate respondsToSelector:@selector(breadcrumbsViewDidClickEmptySpace:)] ) {
            [self.crumbDelegate breadcrumbsViewDidClickEmptySpace:self];
        }
        return;
    }
    const auto &segment = m_Breadcrumbs[static_cast<size_t>(idx)];
    if( segment.is_current_directory ) {
        if( [self.crumbDelegate respondsToSelector:@selector(breadcrumbsViewDidActivateCurrentSegment:)] )
            [self.crumbDelegate breadcrumbsViewDidActivateCurrentSegment:self];
    }
    else {
        NSString *const navigate_path = NCBreadcrumbNavigatePath(segment);
        if( navigate_path.length == 0 )
            return;
        if( [self.crumbDelegate respondsToSelector:@selector(breadcrumbsView:didActivatePOSIXPath:)] )
            [self.crumbDelegate breadcrumbsView:self didActivatePOSIXPath:navigate_path];
    }
}

- (NSMenu *)menuForEvent:(NSEvent *)event
{
    if( self.menuForEventBlock ) {
        NSMenu *const m = self.menuForEventBlock(event);
        if( m )
            return m;
    }
    return [super menuForEvent:event];
}

@end
