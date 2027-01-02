// Copyright (C) 2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#include <CUI/OverlayScrollView.h>
#include <algorithm>
#include <cmath>
#include <cstdint>

@interface NCEmptyOverlayScroller : NSScroller
@end

@implementation NCEmptyOverlayScroller

+ (BOOL)isCompatibleWithOverlayScrollers
{
    return YES;
}

- (void)drawRect:(NSRect) [[maybe_unused]] _dirty_rect
{
}

- (void)drawKnob
{
}

- (void)drawKnobSlotInRect:(NSRect) [[maybe_unused]] _slot_rect highlight:(BOOL) [[maybe_unused]] _flag
{
}

- (NSView *)hitTest:(NSPoint) [[maybe_unused]] _point
{
    return nil;
}

@end

@implementation NCFloatingScrollbar {
    bool m_IsHorizontal;
    CGFloat m_Proportion;
    CGFloat m_Fraction;
    bool m_Hovered;
    bool m_Dragging;
    bool m_HasInitialState;
    bool m_IsVisible;
    bool m_IsDark;
    uint64_t m_FadeGeneration;
    NSColor *m_BackdropColor;
    NSTrackingArea *m_TrackingArea;
    void (^m_OnScrollToFraction)(CGFloat);
}

@synthesize isHorizontal = m_IsHorizontal;
@synthesize isVisuallyVisible = m_IsVisible;
@synthesize fraction = m_Fraction;
@synthesize proportion = m_Proportion;
@synthesize backdropColor = m_BackdropColor;
@synthesize onScrollToFraction = m_OnScrollToFraction;

static constexpr CGFloat kBarStripThickness = 15.0;
static constexpr CGFloat kBarEndPad = 3.0;
static constexpr CGFloat kBarMinThumbLen = 40.0;
static constexpr CGFloat kBarThumbGrabSlop = 4.0;
static constexpr NSTimeInterval kBarFadeInDuration = 0.12;
static constexpr NSTimeInterval kBarFadeOutDuration = 0.25;
static constexpr NSTimeInterval kBarIdleHideDelay = 0.85;
static constexpr NSTimeInterval kBarHoverExitHideDelay = 0.40;

+ (CGFloat)stripThickness
{
    return kBarStripThickness;
}

- (instancetype)initWithHorizontal:(bool)_horizontal
{
    self = [super initWithFrame:NSZeroRect];
    if( self ) {
        m_IsHorizontal = _horizontal;
        m_Proportion = 1.0;
        m_Fraction = 0.0;
        m_Hovered = false;
        m_Dragging = false;
        m_HasInitialState = false;
        m_IsVisible = false;
        m_IsDark = false;
        m_FadeGeneration = 0;
        self.hidden = YES;
        self.alphaValue = 0.0;
        self.wantsLayer = YES;
        [self updateIsDark];
    }
    return self;
}

- (void)viewWillMoveToWindow:(NSWindow *)_new_window
{
    [super viewWillMoveToWindow:_new_window];
    if( _new_window == nil )
        ++m_FadeGeneration;
}

- (void)setVisualAlpha:(CGFloat)_alpha duration:(NSTimeInterval)_duration
{
    if( self.window != nil && _duration > 0.0 ) {
        [NSAnimationContext runAnimationGroup:^(NSAnimationContext *_ctx) {
          _ctx.duration = _duration;
          _ctx.allowsImplicitAnimation = YES;
          self.animator.alphaValue = _alpha;
        }];
    }
    else {
        self.alphaValue = _alpha;
    }
}

- (void)scheduleFadeOutAfter:(NSTimeInterval)_delay
{
    const uint64_t gen = ++m_FadeGeneration;
    __weak NCFloatingScrollbar *const weak_self = self;
    const auto when =
        dispatch_time(DISPATCH_TIME_NOW, static_cast<int64_t>(_delay * static_cast<double>(NSEC_PER_SEC)));
    dispatch_after(when, dispatch_get_main_queue(), ^{
      NCFloatingScrollbar *const strong_self = weak_self;
      if( !strong_self || strong_self->m_FadeGeneration != gen || strong_self->m_Hovered || strong_self->m_Dragging ||
          strong_self.isHidden )
          return;
      strong_self->m_IsVisible = false;
      [strong_self setVisualAlpha:0.0 duration:kBarFadeOutDuration];
    });
}

- (void)flashScroller
{
    if( self.isHidden )
        return;
    ++m_FadeGeneration;
    if( !m_IsVisible ) {
        m_IsVisible = true;
        [self setVisualAlpha:1.0 duration:kBarFadeInDuration];
    }
    if( !m_Hovered && !m_Dragging )
        [self scheduleFadeOutAfter:kBarIdleHideDelay];
}

- (BOOL)isFlipped
{
    return YES;
}

- (BOOL)isOpaque
{
    return NO;
}

- (void)updateProportion:(CGFloat)_proportion fraction:(CGFloat)_fraction
{
    if( !std::isfinite(_proportion) || !std::isfinite(_fraction) )
        return;
    const CGFloat clamped_prop = std::clamp<CGFloat>(_proportion, 0.0, 1.0);
    const CGFloat clamped_frac = std::clamp<CGFloat>(_fraction, 0.0, 1.0);
    const CGFloat old_prop = m_Proportion;
    const CGFloat old_frac = m_Fraction;
    m_Proportion = clamped_prop;
    m_Fraction = clamped_frac;
    const bool fraction_changed = std::abs(old_frac - clamped_frac) > 1e-4 ||
                                  (clamped_frac == 0.0 && old_frac != 0.0) || (clamped_frac == 1.0 && old_frac != 1.0);
    if( std::abs(old_prop - clamped_prop) > 1e-4 || fraction_changed ) {
        [self setNeedsDisplay:YES];
    }
    if( !m_HasInitialState ) {
        m_HasInitialState = true;
    }
    else if( fraction_changed ) {
        [self flashScroller];
    }
}

- (void)setHidden:(BOOL)_hidden
{
    [super setHidden:_hidden];
    if( _hidden ) {
        ++m_FadeGeneration;
        m_Hovered = false;
        m_Dragging = false;
        m_IsVisible = false;
        m_HasInitialState = false;
        self.alphaValue = 0.0;
    }
}

- (void)updateTrackingAreas
{
    [super updateTrackingAreas];
    if( m_TrackingArea )
        [self removeTrackingArea:m_TrackingArea];
    const NSTrackingAreaOptions opts = NSTrackingMouseEnteredAndExited | NSTrackingActiveInActiveApp |
                                       NSTrackingInVisibleRect | NSTrackingEnabledDuringMouseDrag;
    m_TrackingArea = [[NSTrackingArea alloc] initWithRect:self.bounds options:opts owner:self userInfo:nil];
    [self addTrackingArea:m_TrackingArea];
}

- (void)mouseEntered:(NSEvent *) [[maybe_unused]] _event
{
    ++m_FadeGeneration;
    if( !m_Hovered ) {
        m_Hovered = true;
        [self setNeedsDisplay:YES];
    }
    if( !m_IsVisible && !self.isHidden ) {
        m_IsVisible = true;
        [self setVisualAlpha:1.0 duration:kBarFadeInDuration];
    }
}

- (void)mouseExited:(NSEvent *) [[maybe_unused]] _event
{
    if( m_Hovered && !m_Dragging ) {
        m_Hovered = false;
        [self setNeedsDisplay:YES];
        [self scheduleFadeOutAfter:kBarHoverExitHideDelay];
    }
}

- (void)updateIsDark
{
    bool is_dark = [self.effectiveAppearance
                       bestMatchFromAppearancesWithNames:@[NSAppearanceNameAqua, NSAppearanceNameDarkAqua]] ==
                   NSAppearanceNameDarkAqua;
    if( m_BackdropColor != nil ) {
        NSColor *__block resolved = nil;
        [self.effectiveAppearance performAsCurrentDrawingAppearance:^{
          resolved = [self->m_BackdropColor colorUsingColorSpace:NSColorSpace.sRGBColorSpace];
        }];
        if( resolved != nil && resolved.alphaComponent >= 0.5 ) {
            const CGFloat lum = (0.2126 * resolved.redComponent) + (0.7152 * resolved.greenComponent) +
                                (0.0722 * resolved.blueComponent);
            is_dark = lum < 0.5;
        }
    }
    m_IsDark = is_dark;
}

- (void)setBackdropColor:(NSColor *)_backdrop_color
{
    if( m_BackdropColor == _backdrop_color || [m_BackdropColor isEqual:_backdrop_color] )
        return;
    m_BackdropColor = _backdrop_color;
    [self updateIsDark];
    [self setNeedsDisplay:YES];
}

- (void)viewDidChangeEffectiveAppearance
{
    [super viewDidChangeEffectiveAppearance];
    [self updateIsDark];
    [self setNeedsDisplay:YES];
}

- (void)scrollWheel:(NSEvent *)_event
{
    if( NSScrollView *const sv =
            [self.superview isKindOfClass:NSScrollView.class] ? static_cast<NSScrollView *>(self.superview) : nil ) {
        if( NSView *const doc = sv.documentView ) {
            [doc scrollWheel:_event];
            return;
        }
    }
    [self.superview scrollWheel:_event];
}

- (NSView *)hitTest:(NSPoint)_point
{
    if( self.isHidden )
        return nil;
    const NSPoint local = [self convertPoint:_point fromView:self.superview];
    if( !NSPointInRect(local, self.bounds) )
        return nil;
    if( m_Dragging )
        return self;

    const CGFloat perp = m_IsHorizontal ? (self.bounds.size.height - local.y) : (self.bounds.size.width - local.x);
    if( m_Hovered )
        return perp <= 12.0 ? self : nil;

    CGFloat track_len = 0.0;
    CGFloat thumb_len = 0.0;
    CGFloat thumb_offset = 0.0;
    [self computeTrackLength:&track_len thumbLength:&thumb_len thumbOffset:&thumb_offset];
    const CGFloat coord = m_IsHorizontal ? local.x : local.y;
    const bool on_thumb =
        (coord >= thumb_offset - kBarThumbGrabSlop && coord <= thumb_offset + thumb_len + kBarThumbGrabSlop);
    if( (on_thumb && perp <= 12.0) || perp <= 6.0 )
        return self;
    return nil;
}

- (void)computeTrackLength:(CGFloat *)_track_len thumbLength:(CGFloat *)_thumb_len thumbOffset:(CGFloat *)_thumb_offset
{
    const NSRect bounds = self.bounds;
    const CGFloat total = m_IsHorizontal ? bounds.size.width : bounds.size.height;
    const CGFloat track = std::max<CGFloat>(0.0, total - (2.0 * kBarEndPad));
    const CGFloat min_thumb = std::min<CGFloat>({track, kBarMinThumbLen, std::max<CGFloat>(16.0, track * 0.35)});
    const CGFloat thumb = std::clamp<CGFloat>(track * m_Proportion, min_thumb, track);
    const CGFloat travel = std::max<CGFloat>(0.0, track - thumb);
    const CGFloat offset = kBarEndPad + (travel * m_Fraction);
    if( _track_len )
        *_track_len = track;
    if( _thumb_len )
        *_thumb_len = thumb;
    if( _thumb_offset )
        *_thumb_offset = offset;
}

- (void)drawRect:(NSRect) [[maybe_unused]] _dirty_rect
{
    CGFloat track_len = 0.0;
    CGFloat thumb_len = 0.0;
    CGFloat thumb_offset = 0.0;
    [self computeTrackLength:&track_len thumbLength:&thumb_len thumbOffset:&thumb_offset];
    if( track_len <= 1.0 || thumb_len <= 1.0 )
        return;

    const bool is_dark = m_IsDark;
    const bool expanded = m_Hovered || m_Dragging;
    const CGFloat pill_thickness = expanded ? 8.0 : 6.0;
    const CGFloat edge_inset = 2.5;
    const NSRect bounds = self.bounds;

    if( expanded ) {
        const NSRect track_rect =
            m_IsHorizontal
                ? NSMakeRect(kBarEndPad, bounds.size.height - edge_inset - pill_thickness, track_len, pill_thickness)
                : NSMakeRect(bounds.size.width - edge_inset - pill_thickness, kBarEndPad, pill_thickness, track_len);
        NSColor *const track_color =
            is_dark ? [NSColor colorWithWhite:1.0 alpha:0.09] : [NSColor colorWithWhite:0.0 alpha:0.06];
        [track_color setFill];
        [[NSBezierPath bezierPathWithRoundedRect:track_rect xRadius:pill_thickness * 0.5
                                         yRadius:pill_thickness * 0.5] fill];
    }

    const NSRect thumb_rect =
        m_IsHorizontal
            ? NSMakeRect(thumb_offset, bounds.size.height - edge_inset - pill_thickness, thumb_len, pill_thickness)
            : NSMakeRect(bounds.size.width - edge_inset - pill_thickness, thumb_offset, pill_thickness, thumb_len);

    // Subtle 0.5pt outer halo stroke for crisp separation over saturated selection rows
    const NSRect halo_rect = NSInsetRect(thumb_rect, -0.25, -0.25);
    const CGFloat halo_radius = (pill_thickness + 0.5) * 0.5;
    NSBezierPath *const halo_path = [NSBezierPath bezierPathWithRoundedRect:halo_rect
                                                                    xRadius:halo_radius
                                                                    yRadius:halo_radius];
    halo_path.lineWidth = 0.5;
    NSColor *const halo_color =
        is_dark ? [NSColor colorWithWhite:0.0 alpha:0.32] : [NSColor colorWithWhite:1.0 alpha:0.34];
    [halo_color setStroke];
    [halo_path stroke];

    CGFloat alpha = is_dark ? 0.40 : 0.38;
    if( m_Dragging )
        alpha = is_dark ? 0.72 : 0.70;
    else if( m_Hovered )
        alpha = is_dark ? 0.56 : 0.54;
    NSColor *const thumb_color =
        is_dark ? [NSColor colorWithWhite:1.0 alpha:alpha] : [NSColor colorWithWhite:0.0 alpha:alpha];
    [thumb_color setFill];
    [[NSBezierPath bezierPathWithRoundedRect:thumb_rect xRadius:pill_thickness * 0.5
                                     yRadius:pill_thickness * 0.5] fill];
}

- (void)mouseDown:(NSEvent *)_event
{
    if( !self.window )
        return;

    CGFloat track_len = 0.0;
    CGFloat thumb_len = 0.0;
    CGFloat thumb_offset = 0.0;
    [self computeTrackLength:&track_len thumbLength:&thumb_len thumbOffset:&thumb_offset];
    const CGFloat travel = track_len - thumb_len;
    if( travel <= 0.5 )
        return;

    const NSPoint start_pt = [self convertPoint:_event.locationInWindow fromView:nil];
    const CGFloat start_coord = m_IsHorizontal ? start_pt.x : start_pt.y;

    ++m_FadeGeneration;
    m_IsVisible = true;
    [self setVisualAlpha:1.0 duration:0.0];
    m_Dragging = true;
    CGFloat drag_start_coord = start_coord;
    CGFloat drag_start_fraction = m_Fraction;

    if( start_coord < thumb_offset - kBarThumbGrabSlop || start_coord > thumb_offset + thumb_len + kBarThumbGrabSlop ) {
        const CGFloat clicked_fraction =
            std::clamp<CGFloat>((start_coord - kBarEndPad - (thumb_len * 0.5)) / travel, 0.0, 1.0);
        drag_start_fraction = clicked_fraction;
        if( m_OnScrollToFraction )
            m_OnScrollToFraction(clicked_fraction);
    }

    [self setNeedsDisplay:YES];

    const NSEventMask track_mask =
        NSEventMaskLeftMouseDragged | NSEventMaskLeftMouseUp | NSEventMaskAppKitDefined | NSEventMaskApplicationDefined;
    while( self.window && !self.isHidden && NSApp.isActive && (NSEvent.pressedMouseButtons & 1) != 0 ) {
        NSEvent *const next_event = [self.window nextEventMatchingMask:track_mask
                                                             untilDate:[NSDate dateWithTimeIntervalSinceNow:0.25]
                                                                inMode:NSEventTrackingRunLoopMode
                                                               dequeue:YES];
        if( !next_event )
            continue;
        if( next_event.type == NSEventTypeLeftMouseUp )
            break;
        if( next_event.type != NSEventTypeLeftMouseDragged ) {
            [NSApp sendEvent:next_event];
            continue;
        }

        CGFloat cur_track = 0.0;
        CGFloat cur_thumb = 0.0;
        [self computeTrackLength:&cur_track thumbLength:&cur_thumb thumbOffset:nullptr];
        const CGFloat cur_travel = cur_track - cur_thumb;
        if( cur_travel <= 0.5 )
            break;

        const NSPoint pt = [self convertPoint:next_event.locationInWindow fromView:nil];
        const CGFloat coord = m_IsHorizontal ? pt.x : pt.y;
        const CGFloat delta = (coord - drag_start_coord) / cur_travel;
        const CGFloat target_fraction = std::clamp<CGFloat>(drag_start_fraction + delta, 0.0, 1.0);
        if( m_OnScrollToFraction )
            m_OnScrollToFraction(target_fraction);
    }

    m_Dragging = false;
    if( NSWindow *const win = self.window ) {
        const NSPoint final_pt = [self convertPoint:win.mouseLocationOutsideOfEventStream fromView:nil];
        m_Hovered = NSPointInRect(final_pt, self.bounds);
    }
    else {
        m_Hovered = false;
    }
    if( !m_Hovered )
        [self scheduleFadeOutAfter:kBarIdleHideDelay];
    [self setNeedsDisplay:YES];
}

@end

@implementation NCOverlayScrollView {
    NCFloatingScrollbar *m_VBar;
    NCFloatingScrollbar *m_HBar;
    __weak NSView *m_ObservedDocView;
    bool m_UpdatingBars;
}

- (instancetype)initWithFrame:(NSRect)_frame
{
    self = [super initWithFrame:_frame];
    if( self ) {
        self.autohidesScrollers = true;
        self.contentView.postsBoundsChangedNotifications = true;
        self.contentView.postsFrameChangedNotifications = true;

        m_VBar = [[NCFloatingScrollbar alloc] initWithHorizontal:false];
        m_HBar = [[NCFloatingScrollbar alloc] initWithHorizontal:true];
        __weak NCOverlayScrollView *const weak_self = self;
        m_VBar.onScrollToFraction = ^(CGFloat _fraction) {
          if( NCOverlayScrollView *const strong_self = weak_self )
              [strong_self scrollToVisualFraction:_fraction horizontal:false];
        };
        m_HBar.onScrollToFraction = ^(CGFloat _fraction) {
          if( NCOverlayScrollView *const strong_self = weak_self )
              [strong_self scrollToVisualFraction:_fraction horizontal:true];
        };
        [self addSubview:m_VBar];
        [self addSubview:m_HBar];

        [NSNotificationCenter.defaultCenter addObserver:self
                                               selector:@selector(onScrollGeometryChanged:)
                                                   name:NSViewBoundsDidChangeNotification
                                                 object:self.contentView];
        [NSNotificationCenter.defaultCenter addObserver:self
                                               selector:@selector(onScrollGeometryChanged:)
                                                   name:NSViewFrameDidChangeNotification
                                                 object:self.contentView];

        [self enforceOverlayScrollerStyle];
    }
    return self;
}

- (void)dealloc
{
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

- (void)installSilentScrollersIfNeeded
{
    if( self.hasVerticalScroller && ![self.verticalScroller isKindOfClass:NCEmptyOverlayScroller.class] ) {
        NCEmptyOverlayScroller *const vs = [[NCEmptyOverlayScroller alloc] initWithFrame:NSZeroRect];
        vs.scrollerStyle = NSScrollerStyleOverlay;
        self.verticalScroller = vs;
    }
    if( self.hasHorizontalScroller && ![self.horizontalScroller isKindOfClass:NCEmptyOverlayScroller.class] ) {
        NCEmptyOverlayScroller *const hs = [[NCEmptyOverlayScroller alloc] initWithFrame:NSZeroRect];
        hs.scrollerStyle = NSScrollerStyleOverlay;
        self.horizontalScroller = hs;
    }
}

- (void)enforceOverlayScrollerStyle
{
    [self installSilentScrollersIfNeeded];
    if( super.scrollerStyle != NSScrollerStyleOverlay )
        [super setScrollerStyle:NSScrollerStyleOverlay];
    if( self.verticalScroller && self.verticalScroller.scrollerStyle != NSScrollerStyleOverlay )
        self.verticalScroller.scrollerStyle = NSScrollerStyleOverlay;
    if( self.horizontalScroller && self.horizontalScroller.scrollerStyle != NSScrollerStyleOverlay )
        self.horizontalScroller.scrollerStyle = NSScrollerStyleOverlay;
}

- (void)setScrollerStyle:(NSScrollerStyle) [[maybe_unused]] _scroller_style
{
    [self installSilentScrollersIfNeeded];
    [super setScrollerStyle:NSScrollerStyleOverlay];
    if( self.verticalScroller && self.verticalScroller.scrollerStyle != NSScrollerStyleOverlay )
        self.verticalScroller.scrollerStyle = NSScrollerStyleOverlay;
    if( self.horizontalScroller && self.horizontalScroller.scrollerStyle != NSScrollerStyleOverlay )
        self.horizontalScroller.scrollerStyle = NSScrollerStyleOverlay;
}

- (void)syncBackdropColor
{
    NSColor *const color = self.drawsBackground ? self.backgroundColor : nil;
    if( m_VBar )
        m_VBar.backdropColor = color;
    if( m_HBar )
        m_HBar.backdropColor = color;
}

- (void)setBackgroundColor:(NSColor *)_background_color
{
    [super setBackgroundColor:_background_color];
    [self syncBackdropColor];
}

- (void)setDrawsBackground:(BOOL)_flag
{
    [super setDrawsBackground:_flag];
    [self syncBackdropColor];
}

- (void)setHasVerticalScroller:(BOOL)_flag
{
    [super setHasVerticalScroller:_flag];
    [self enforceOverlayScrollerStyle];
    [self updateFloatingScrollbars];
}

- (void)setHasHorizontalScroller:(BOOL)_flag
{
    [super setHasHorizontalScroller:_flag];
    [self enforceOverlayScrollerStyle];
    [self updateFloatingScrollbars];
}

- (void)setDocumentView:(NSView *)_document_view
{
    if( NSView *const old_doc = m_ObservedDocView ) {
        [NSNotificationCenter.defaultCenter removeObserver:self name:NSViewFrameDidChangeNotification object:old_doc];
        m_ObservedDocView = nil;
    }
    [super setDocumentView:_document_view];
    if( _document_view ) {
        _document_view.postsFrameChangedNotifications = true;
        m_ObservedDocView = _document_view;
        [NSNotificationCenter.defaultCenter addObserver:self
                                               selector:@selector(onScrollGeometryChanged:)
                                                   name:NSViewFrameDidChangeNotification
                                                 object:_document_view];
    }
    [self updateFloatingScrollbars];
}

- (void)viewDidMoveToWindow
{
    [super viewDidMoveToWindow];
    if( self.window != nil ) {
        [self enforceOverlayScrollerStyle];
        [self updateFloatingScrollbars];
    }
}

- (void)tile
{
    [super tile];
    [self syncTableHeaderScroll];
    [self updateFloatingScrollbars];
}

- (void)reflectScrolledClipView:(NSClipView *)_clip_view
{
    [super reflectScrolledClipView:_clip_view];
    [self syncTableHeaderScroll];
    [self updateFloatingScrollbars];
}

- (void)setFrameSize:(NSSize)_new_size
{
    [super setFrameSize:_new_size];
    [self updateFloatingScrollbars];
}

- (void)scrollWheel:(NSEvent *)_event
{
    [super scrollWheel:_event];
    if( m_VBar && !m_VBar.isHidden && std::abs(_event.scrollingDeltaY) > 0.01 )
        [m_VBar flashScroller];
    if( m_HBar && !m_HBar.isHidden && std::abs(_event.scrollingDeltaX) > 0.01 )
        [m_HBar flashScroller];
}

- (void)onScrollGeometryChanged:(NSNotification *) [[maybe_unused]] _notification
{
    [self syncTableHeaderScroll];
    [self updateFloatingScrollbars];
}

- (void)syncTableHeaderScroll
{
    NSView *const doc = self.documentView;
    if( ![doc isKindOfClass:NSTableView.class] )
        return;
    NSTableView *const tv = static_cast<NSTableView *>(doc);
    NSTableHeaderView *const header = tv.headerView;
    if( header == nil )
        return;
    NSView *const header_super = header.superview;
    if( header_super == nil || header_super == self.contentView || ![header_super isKindOfClass:NSClipView.class] )
        return;
    NSClipView *const header_clip = static_cast<NSClipView *>(header_super);
    const CGFloat content_x = self.contentView.bounds.origin.x;
    if( std::abs(header_clip.bounds.origin.x - content_x) > 0.01 ) {
        [header_clip scrollToPoint:NSMakePoint(content_x, header_clip.bounds.origin.y)];
        [header setNeedsDisplay:YES];
    }
}

- (void)ensureFloatingBarsOnTop
{
    if( !m_VBar || !m_HBar )
        return;
    NSArray<NSView *> *const subs = self.subviews;
    const NSUInteger count = subs.count;
    const bool already_top = count >= 2 && subs[count - 2] == m_VBar && subs[count - 1] == m_HBar;
    if( !already_top ) {
        [self addSubview:m_VBar positioned:NSWindowAbove relativeTo:nil];
        [self addSubview:m_HBar positioned:NSWindowAbove relativeTo:nil];
    }
}

- (void)updateFloatingScrollbars
{
    if( m_UpdatingBars || !m_VBar || !m_HBar )
        return;
    m_UpdatingBars = true;

    NSView *const doc = self.documentView;
    NSClipView *const clip = self.contentView;
    if( !doc || !clip ) {
        m_VBar.hidden = YES;
        m_HBar.hidden = YES;
        m_UpdatingBars = false;
        return;
    }

    const NSEdgeInsets insets = clip.contentInsets;
    const NSRect clip_bounds = clip.bounds;
    const NSRect doc_frame = doc.frame;
    const CGFloat vis_w = std::max<CGFloat>(0.0, clip_bounds.size.width - insets.left - insets.right);
    const CGFloat vis_h = std::max<CGFloat>(0.0, clip_bounds.size.height - insets.top - insets.bottom);
    const CGFloat max_scroll_x = doc_frame.size.width - vis_w;
    const CGFloat max_scroll_y = doc_frame.size.height - vis_h;

    const bool show_v = self.hasVerticalScroller && vis_h > 1.0 && max_scroll_y > 1.0;
    const bool show_h = self.hasHorizontalScroller && vis_w > 1.0 && max_scroll_x > 1.0;

    if( show_v || show_h ) {
        [self syncBackdropColor];
        [self ensureFloatingBarsOnTop];
    }

    const NSRect area = clip.frame;
    const bool self_flipped = self.isFlipped;

    CGFloat header_top = 0.0;
    if( [doc isKindOfClass:NSTableView.class] ) {
        NSTableView *const tv = static_cast<NSTableView *>(doc);
        if( tv.headerView && !tv.headerView.hidden )
            header_top = tv.headerView.frame.size.height;
    }

    if( show_v ) {
        const CGFloat v_bottom = show_h ? kBarStripThickness : 0.0;
        const CGFloat v_height = std::max<CGFloat>(0.0, area.size.height - header_top - v_bottom);
        const CGFloat v_y = self_flipped ? (area.origin.y + header_top) : (area.origin.y + v_bottom);
        const NSRect v_frame = NSMakeRect(NSMaxX(area) - kBarStripThickness, v_y, kBarStripThickness, v_height);
        if( !NSEqualRects(m_VBar.frame, v_frame) )
            m_VBar.frame = v_frame;

        const bool doc_flipped = doc.isFlipped;
        const CGFloat min_y = doc_flipped ? -insets.top : -insets.bottom;
        const CGFloat raw_frac = std::clamp<CGFloat>((clip_bounds.origin.y - min_y) / max_scroll_y, 0.0, 1.0);
        const CGFloat visual_frac = doc_flipped ? raw_frac : (1.0 - raw_frac);
        const CGFloat proportion = std::clamp<CGFloat>(vis_h / doc_frame.size.height, 0.0, 1.0);
        [m_VBar updateProportion:proportion fraction:visual_frac];
        m_VBar.hidden = NO;
    }
    else {
        m_VBar.hidden = YES;
    }

    if( show_h ) {
        const CGFloat h_right = show_v ? kBarStripThickness : 0.0;
        const CGFloat h_width = std::max<CGFloat>(0.0, area.size.width - h_right);
        const CGFloat h_y = self_flipped ? (NSMaxY(area) - kBarStripThickness) : area.origin.y;
        const NSRect h_frame = NSMakeRect(area.origin.x, h_y, h_width, kBarStripThickness);
        if( !NSEqualRects(m_HBar.frame, h_frame) )
            m_HBar.frame = h_frame;

        const CGFloat min_x = -insets.left;
        const CGFloat visual_frac = std::clamp<CGFloat>((clip_bounds.origin.x - min_x) / max_scroll_x, 0.0, 1.0);
        const CGFloat proportion = std::clamp<CGFloat>(vis_w / doc_frame.size.width, 0.0, 1.0);
        [m_HBar updateProportion:proportion fraction:visual_frac];
        m_HBar.hidden = NO;
    }
    else {
        m_HBar.hidden = YES;
    }

    m_UpdatingBars = false;
}

- (void)scrollToVisualFraction:(CGFloat)_fraction horizontal:(bool)_horizontal
{
    NSView *const doc = self.documentView;
    NSClipView *const clip = self.contentView;
    if( !doc || !clip )
        return;

    const CGFloat clamped = std::clamp<CGFloat>(_fraction, 0.0, 1.0);
    const NSEdgeInsets insets = clip.contentInsets;
    const NSRect clip_bounds = clip.bounds;
    const NSRect doc_frame = doc.frame;
    NSPoint origin = clip_bounds.origin;

    if( _horizontal ) {
        const CGFloat vis_w = std::max<CGFloat>(0.0, clip_bounds.size.width - insets.left - insets.right);
        const CGFloat max_scroll_x = std::max<CGFloat>(0.0, doc_frame.size.width - vis_w);
        origin.x = -insets.left + (clamped * max_scroll_x);
    }
    else {
        const CGFloat vis_h = std::max<CGFloat>(0.0, clip_bounds.size.height - insets.top - insets.bottom);
        const CGFloat max_scroll_y = std::max<CGFloat>(0.0, doc_frame.size.height - vis_h);
        const bool doc_flipped = doc.isFlipped;
        const CGFloat min_y = doc_flipped ? -insets.top : -insets.bottom;
        const CGFloat raw_frac = doc_flipped ? clamped : (1.0 - clamped);
        origin.y = min_y + (raw_frac * max_scroll_y);
    }

    [clip scrollPoint:origin];
    [self reflectScrolledClipView:clip];
}

@end
