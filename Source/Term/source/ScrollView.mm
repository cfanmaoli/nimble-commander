// Copyright (C) 2015-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include <Utility/FontCache.h>
#include "View.h"
#include "Terminal.h"
#include "Settings.h"
#include "ScrollView.h"
#include "FlippableHolder.h"
#include <algorithm>
#include <cmath>

using namespace nc;
using namespace nc::term;

static const NSEdgeInsets g_Insets = {.top = 2., .left = 5., .bottom = 2., .right = 5.};

@implementation NCTermScrollView {
    NCTermView *m_View;
    NCTermFlippableHolder *m_ViewHolder;
    std::unique_ptr<term::Terminal> m_Terminal;
    std::shared_ptr<nc::term::Settings> m_Settings;
    std::function<void(int sx, int sy)> m_OnScreenResized;
    int m_SettingsNotificationTicket;
    bool m_Overlapped;
    double m_NonOverlappedHeight;
    double m_LastCharWidth;
    double m_LastCharHeight;
    uint32_t m_LastCellWidthPx;
    uint32_t m_LastCellHeightPx;
    NSTrackingArea *m_TrackingArea;
}

@synthesize view = m_View;
@synthesize onScreenResized = m_OnScreenResized;
@synthesize customCursor;

- (id)initWithFrame:(NSRect)frameRect attachToTop:(bool)top settings:(std::shared_ptr<nc::term::Settings>)settings
{
    assert(settings);
    self = [super initWithFrame:frameRect];
    if( self ) {
        m_Overlapped = false;
        m_NonOverlappedHeight = 0.;
        self.customCursor = NSCursor.IBeamCursor;

        auto rc = self.contentView.bounds;
        m_Settings = settings;
        m_View = [[NCTermView alloc] initWithFrame:rc];
        m_View.settings = settings;
        m_ViewHolder = [[NCTermFlippableHolder alloc] initWithFrame:rc andView:m_View beFlipped:top];
        self.documentView = m_ViewHolder;
        self.hasVerticalScroller = !settings->HideScrollbar();
        self.borderType = NSNoBorder;
        self.automaticallyAdjustsContentInsets = NO;
        self.verticalScrollElasticity = NSScrollElasticityNone;
        self.scrollsDynamically = true;
        self.contentView.canDrawConcurrently = false;
        self.contentView.drawsBackground = true;
        self.contentView.backgroundColor = m_Settings->BackgroundColor();
        self.drawsBackground = true;
        self.backgroundColor = m_Settings->BackgroundColor();
        self.verticalLineScroll = m_View.charHeight;
        m_LastCharWidth = m_View.charWidth;
        m_LastCharHeight = m_View.charHeight;
        m_LastCellWidthPx = static_cast<uint32_t>(std::max(1L, std::lround(m_LastCharWidth)));
        m_LastCellHeightPx = static_cast<uint32_t>(std::max(1L, std::lround(m_LastCharHeight)));

        [self tile];
        rc = self.contentView.frame;

        const double char_w = std::max(1.0, m_View.charWidth);
        const double char_h = std::max(1.0, m_View.charHeight);
        const auto init_cols = static_cast<uint16_t>(std::max(1.0, std::floor((rc.size.width + 1e-6) / char_w)));
        const auto init_rows = static_cast<uint16_t>(std::max(1.0, std::floor((rc.size.height + 1e-6) / char_h)));
        m_Terminal = std::make_unique<term::Terminal>(init_cols, init_rows);
        m_Terminal->Resize(init_cols, init_rows, m_LastCellWidthPx, m_LastCellHeightPx);

        [m_View AttachToTerminal:m_Terminal.get()];

        [self addConstraints:[NSLayoutConstraint
                                 constraintsWithVisualFormat:@"H:|-0-[m_ViewHolder(>=100)]-0-|"
                                                     options:0
                                                     metrics:nil
                                                       views:NSDictionaryOfVariableBindings(m_ViewHolder)]];

        [m_View adjustSizes:true];

        [NSNotificationCenter.defaultCenter addObserver:self
                                               selector:@selector(frameDidChange)
                                                   name:NSViewFrameDidChangeNotification
                                                 object:self];

        __weak NCTermScrollView *weak_self = self;
        m_SettingsNotificationTicket = m_Settings->StartChangesObserving([weak_self] {
            if( const auto strong_self = weak_self )
                [strong_self onSettingsChanged];
        });

        [self updateTrackingAreas];
    }
    return self;
}

- (id)initWithFrame:(NSRect)frameRect attachToTop:(bool)top
{
    return [self initWithFrame:frameRect attachToTop:top settings:DefaultSettings::SharedDefaultSettings()];
}

- (void)dealloc
{
    [m_View AttachToTerminal:nullptr];
    if( m_Settings )
        m_Settings->StopChangesObserving(m_SettingsNotificationTicket);
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

- (void)cursorUpdate:(NSEvent *) [[maybe_unused]] _event
{
    if( !m_TrackingArea ) {
        [super cursorUpdate:_event];
        return;
    }

    if( m_Overlapped ) {
        const NSPoint global_mouse_location = NSEvent.mouseLocation;
        const NSPoint window_mouse_location = [self.view.window convertPointFromScreen:global_mouse_location];
        const NSPoint local_mouse_location = [self convertPoint:window_mouse_location fromView:nil];
        const NSRect tracking_rect = m_TrackingArea.rect;
        if( NSPointInRect(local_mouse_location, tracking_rect) ) {
            [self.customCursor set];
        }
        else {
            [super cursorUpdate:_event];
        }
    }
    else {
        [self.customCursor set];
    }
}

- (term::Terminal &)terminal
{
    assert(m_Terminal);
    return *m_Terminal;
}

- (void)onSettingsChanged
{
    self.contentView.backgroundColor = m_Settings->BackgroundColor();
    self.backgroundColor = m_Settings->BackgroundColor();
    const bool scroller_changed = (self.hasVerticalScroller != !m_Settings->HideScrollbar());
    self.hasVerticalScroller = !m_Settings->HideScrollbar();
    m_View.font = m_Settings->Font();
    const bool font_metrics_changed = (m_LastCharHeight != m_View.charHeight || m_LastCharWidth != m_View.charWidth);
    if( font_metrics_changed || scroller_changed ) {
        m_LastCharWidth = m_View.charWidth;
        m_LastCharHeight = m_View.charHeight;
        self.verticalLineScroll = m_View.charHeight;
        [self frameDidChange]; // handle with care - it will cause geometry recalculating
    }
}

- (void)drawRect:(NSRect)dirtyRect
{
    const auto context = NSGraphicsContext.currentContext.CGContext;
    CGContextSetFillColorWithColor(context, m_Settings->BackgroundColor().CGColor);
    CGContextFillRect(context, NSRectToCGRect(NSIntersectionRect(dirtyRect, self.bounds)));
}

- (void)frameDidChange
{
    if( m_Terminal == nullptr )
        return;

    // Tile first so contentView.frame reflects g_Insets, scroller width, and charHeight snapping before
    // computing the terminal grid dimensions (prevents terminal height > clipView height and top clipping).
    [self tile];

    const auto full_size = self.contentView.frame.size;
    const double char_h = std::max(1.0, m_View.charHeight);
    const double char_w = std::max(1.0, m_View.charWidth);
    const int sy = std::max(1, static_cast<int>(std::floor((full_size.height + 1e-6) / char_h)));
    const int sx = std::max(1, static_cast<int>(std::floor((full_size.width + 1e-6) / char_w)));
    const auto cell_w = static_cast<uint32_t>(std::max(1L, std::lround(char_w)));
    const auto cell_h = static_cast<uint32_t>(std::max(1L, std::lround(char_h)));

    const bool grid_changed = (sx != m_Terminal->Width() || sy != m_Terminal->Height());
    const bool cell_changed = (cell_w != m_LastCellWidthPx || cell_h != m_LastCellHeightPx);
    if( grid_changed || cell_changed ) {
        m_LastCellWidthPx = cell_w;
        m_LastCellHeightPx = cell_h;
        m_Terminal->Resize(static_cast<uint16_t>(sx), static_cast<uint16_t>(sy), cell_w, cell_h);

        if( grid_changed && m_OnScreenResized )
            m_OnScreenResized(sx, sy);
    }

    [m_View adjustSizes:true];
}

- (void)scrollWheel:(NSEvent *)theEvent
{
    if( [m_View handleTerminalScrollWheel:theEvent] )
        return;
    [super scrollWheel:theEvent];
}

- (void)setScrollerStyle:(NSScrollerStyle)scrollerStyle
{
    [super setScrollerStyle:scrollerStyle];
    [self frameDidChange];
}

- (void)tile
{
    [super tile];

    auto rc = self.contentView.frame;
    rc.origin.y += g_Insets.top;
    rc.origin.x += g_Insets.left;
    rc.size.height = std::max(0.0, rc.size.height - (g_Insets.top + g_Insets.bottom));
    rc.size.width = std::max(0.0, rc.size.width - (g_Insets.left + g_Insets.right));

    const double char_h = std::max(1.0, m_View.charHeight);
    const auto rest = rc.size.height - (std::floor(rc.size.height / char_h) * char_h);
    rc.size.height -= rest;

    self.contentView.frame = rc;
}

- (NSEdgeInsets)viewInsets
{
    return g_Insets;
}

- (void)mouseDown:(NSEvent *)_event
{
    [m_View mouseDown:_event];
}

- (bool)overlapped
{
    return m_Overlapped;
}

- (void)setOverlapped:(bool)_overlapped
{
    if( m_Overlapped == _overlapped ) {
        return;
    }
    m_Overlapped = _overlapped;
    if( m_TrackingArea ) {
        [self removeTrackingArea:m_TrackingArea];
        m_TrackingArea = nil;
    }
    [self updateTrackingAreas];
}

- (double)nonOverlappedHeight
{
    return m_NonOverlappedHeight;
}

- (void)setNonOverlappedHeight:(double)_height
{
    if( m_NonOverlappedHeight == _height ) {
        return;
    }

    m_NonOverlappedHeight = _height;
    [self updateTrackingAreas];
}

- (void)updateTrackingAreas
{
    [super updateTrackingAreas];

    if( m_Overlapped ) {
        if( m_TrackingArea ) {
            [self removeTrackingArea:m_TrackingArea];
            m_TrackingArea = nil;
        }

        if( m_NonOverlappedHeight > 0. ) {
            const NSTrackingAreaOptions tracking_flags = NSTrackingActiveInKeyWindow | NSTrackingCursorUpdate;
            const NSRect rc = NSMakeRect(
                0., self.bounds.size.height - m_NonOverlappedHeight, self.bounds.size.width, m_NonOverlappedHeight);
            m_TrackingArea = [[NSTrackingArea alloc] initWithRect:rc options:tracking_flags owner:self userInfo:nil];
            [self addTrackingArea:m_TrackingArea];
        }
    }
    else {
        if( m_TrackingArea == nil ) {
            const NSTrackingAreaOptions tracking_flags =
                NSTrackingActiveInKeyWindow | NSTrackingCursorUpdate | NSTrackingInVisibleRect;
            m_TrackingArea = [[NSTrackingArea alloc] initWithRect:NSRect {}
                                                          options:tracking_flags
                                                            owner:self
                                                         userInfo:nil];
            [self addTrackingArea:m_TrackingArea];
        }
    }
}

@end
