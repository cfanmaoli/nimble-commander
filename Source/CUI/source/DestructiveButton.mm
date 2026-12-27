// Copyright (C) 2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#include <CUI/DestructiveButton.h>
#include <algorithm>
#include <cmath>

namespace {

CGFloat DefaultFontSizeForControlSize(NSControlSize _control_size) noexcept
{
    return _control_size == NSControlSizeSmall ? 11.5 : 13.0;
}

} // namespace

@implementation NCDestructiveButton {
    bool m_IsHovered;
    NSTrackingArea *m_TrackingArea;
}

- (instancetype)initWithTitle:(NSString *)_title target:(nullable id)_target action:(nullable SEL)_action
{
    return [self initWithTitle:_title controlSize:NSControlSizeRegular target:_target action:_action];
}

- (instancetype)initWithTitle:(NSString *)_title
                  controlSize:(NSControlSize)_control_size
                       target:(nullable id)_target
                       action:(nullable SEL)_action
{
    self = [super initWithFrame:NSZeroRect];
    if( self ) {
        self.translatesAutoresizingMaskIntoConstraints = false;
        self.bordered = false;
        self.controlSize = _control_size;
        self.title = _title ?: @"";
        self.target = _target;
        self.action = _action;
        [self updateStyledTitle];
    }
    return self;
}

- (CGFloat)cornerRadius
{
    return self.controlSize == NSControlSizeSmall ? 5.0 : 6.0;
}

- (NSSize)intrinsicContentSize
{
    const NSSize base = [super intrinsicContentSize];
    if( self.controlSize == NSControlSizeSmall )
        return NSMakeSize(std::max<CGFloat>(base.width + 16., 44.), 20.);
    return NSMakeSize(std::max<CGFloat>(base.width + 22., 68.), 24.);
}

- (void)dealloc
{
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

- (void)updateTrackingAreas
{
    [super updateTrackingAreas];
    if( m_TrackingArea != nil )
        [self removeTrackingArea:m_TrackingArea];
    m_TrackingArea = [[NSTrackingArea alloc]
        initWithRect:self.bounds
             options:NSTrackingMouseEnteredAndExited | NSTrackingActiveInKeyWindow | NSTrackingInVisibleRect
               owner:self
            userInfo:nil];
    [self addTrackingArea:m_TrackingArea];

    bool now_hovered = false;
    if( self.isEnabled && self.window != nil && self.window.isKeyWindow ) {
        const NSPoint pt = [self convertPoint:self.window.mouseLocationOutsideOfEventStream fromView:nil];
        now_hovered = NSPointInRect(pt, self.visibleRect);
    }
    if( m_IsHovered != now_hovered ) {
        m_IsHovered = now_hovered;
        self.needsDisplay = true;
    }
}

- (void)setControlSize:(NSControlSize)_control_size
{
    [super setControlSize:_control_size];
    [super setFont:[NSFont systemFontOfSize:DefaultFontSizeForControlSize(_control_size) weight:NSFontWeightMedium]];
    [self updateStyledTitle];
    [self invalidateIntrinsicContentSize];
    self.needsDisplay = true;
}

- (void)setFont:(NSFont *)_font
{
    [super setFont:_font];
    [self updateStyledTitle];
    [self invalidateIntrinsicContentSize];
    self.needsDisplay = true;
}

- (void)setTitle:(NSString *)_title
{
    [super setTitle:_title ?: @""];
    [self updateStyledTitle];
    self.needsDisplay = true;
}

- (void)setEnabled:(BOOL)_enabled
{
    [super setEnabled:_enabled];
    if( !_enabled )
        m_IsHovered = false;
    [self updateStyledTitle];
    self.needsDisplay = true;
}

- (void)viewDidMoveToWindow
{
    [super viewDidMoveToWindow];
    [NSNotificationCenter.defaultCenter removeObserver:self name:NSWindowDidResignKeyNotification object:nil];
    if( self.window != nil ) {
        [NSNotificationCenter.defaultCenter addObserver:self
                                               selector:@selector(windowDidResignKey:)
                                                   name:NSWindowDidResignKeyNotification
                                                 object:self.window];
    }
    m_IsHovered = false;
    [self updateStyledTitle];
    self.needsDisplay = true;
}

- (void)windowDidResignKey:(NSNotification *) [[maybe_unused]] _note
{
    if( m_IsHovered ) {
        m_IsHovered = false;
        self.needsDisplay = true;
    }
}

- (void)mouseEntered:(NSEvent *) [[maybe_unused]] _event
{
    if( !self.isEnabled )
        return;
    m_IsHovered = true;
    self.needsDisplay = true;
}

- (void)mouseExited:(NSEvent *) [[maybe_unused]] _event
{
    if( !m_IsHovered )
        return;
    m_IsHovered = false;
    self.needsDisplay = true;
}

- (NSRect)focusRingMaskBounds
{
    return NSInsetRect(self.bounds, 0.5, 0.5);
}

- (void)drawFocusRingMask
{
    const NSRect rect = NSInsetRect(self.bounds, 0.5, 0.5);
    const CGFloat radius = [self cornerRadius];
    [[NSBezierPath bezierPathWithRoundedRect:rect xRadius:radius yRadius:radius] fill];
}

- (void)updateStyledTitle
{
    NSAppearance *const appearance = self.effectiveAppearance;
    const BOOL is_dark =
        [appearance bestMatchFromAppearancesWithNames:@[NSAppearanceNameAqua, NSAppearanceNameDarkAqua]] ==
        NSAppearanceNameDarkAqua;
    const CGFloat text_alpha = self.isEnabled ? 1.0 : 0.42;
    NSColor *const text_color = is_dark ? [NSColor colorWithSRGBRed:0.973 green:0.443 blue:0.443 alpha:text_alpha]
                                        : [NSColor colorWithSRGBRed:0.863 green:0.149 blue:0.149 alpha:text_alpha];
    NSFont *const font = self.font
                             ?: [NSFont systemFontOfSize:DefaultFontSizeForControlSize(self.controlSize)
                                                  weight:NSFontWeightMedium];
    NSMutableParagraphStyle *const para = [[NSMutableParagraphStyle alloc] init];
    para.alignment = NSTextAlignmentCenter;
    self.attributedTitle = [[NSAttributedString alloc] initWithString:self.title ?: @""
                                                           attributes:@{
                                                               NSFontAttributeName: font,
                                                               NSForegroundColorAttributeName: text_color,
                                                               NSParagraphStyleAttributeName: para,
                                                           }];
}

- (void)drawRect:(NSRect) [[maybe_unused]] _dirty_rect
{
    NSAppearance *const appearance = self.effectiveAppearance;
    const BOOL is_dark =
        [appearance bestMatchFromAppearancesWithNames:@[NSAppearanceNameAqua, NSAppearanceNameDarkAqua]] ==
        NSAppearanceNameDarkAqua;
    const BOOL enabled = self.isEnabled;
    const BOOL pressed = enabled && self.cell.isHighlighted;
    CGFloat bg_alpha = is_dark ? 0.11 : 0.06;
    if( !enabled )
        bg_alpha = is_dark ? 0.05 : 0.03;
    else if( pressed )
        bg_alpha = is_dark ? 0.24 : 0.15;
    else if( m_IsHovered )
        bg_alpha = is_dark ? 0.17 : 0.10;

    CGFloat border_alpha = 0.;
    if( enabled )
        border_alpha = is_dark ? 0.24 : 0.20;
    else
        border_alpha = is_dark ? 0.12 : 0.10;
    NSColor *const bg = is_dark ? [NSColor colorWithSRGBRed:0.973 green:0.443 blue:0.443 alpha:bg_alpha]
                                : [NSColor colorWithSRGBRed:0.863 green:0.149 blue:0.149 alpha:bg_alpha];
    NSColor *const border = is_dark ? [NSColor colorWithSRGBRed:0.973 green:0.443 blue:0.443 alpha:border_alpha]
                                    : [NSColor colorWithSRGBRed:0.863 green:0.149 blue:0.149 alpha:border_alpha];

    const NSRect rect = NSInsetRect(self.bounds, 0.5, 0.5);
    const CGFloat radius = [self cornerRadius];
    NSBezierPath *const path = [NSBezierPath bezierPathWithRoundedRect:rect xRadius:radius yRadius:radius];
    [bg setFill];
    [path fill];
    [border setStroke];
    path.lineWidth = 1.0;
    [path stroke];

    NSAttributedString *const attr = self.attributedTitle;
    if( attr.length > 0 ) {
        const NSSize sz = [attr size];
        const NSRect text_rect = NSMakeRect(
            0., std::floor((self.bounds.size.height - sz.height) * 0.5), self.bounds.size.width, std::ceil(sz.height));
        [attr drawInRect:text_rect];
    }
}

- (void)viewDidChangeEffectiveAppearance
{
    [super viewDidChangeEffectiveAppearance];
    [self updateStyledTitle];
    self.needsDisplay = true;
}

@end
