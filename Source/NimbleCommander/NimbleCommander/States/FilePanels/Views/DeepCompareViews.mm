// Copyright (C) 2026 The Das Commander contributors and Nimble Commander-Fork contributors.
// Subject to GNU General Public License version 3.
#include "DeepCompareViews.h"
#include <QuartzCore/QuartzCore.h>

namespace nc::panel::deep_compare_ui {

NSColor *DynamicColor(NSColor *_dark, NSColor *_light)
{
    return [NSColor
          colorWithName:nil
        dynamicProvider:^NSColor *(NSAppearance *_appearance) {
          const BOOL is_dark =
              [_appearance bestMatchFromAppearancesWithNames:@[NSAppearanceNameAqua, NSAppearanceNameDarkAqua]] ==
              NSAppearanceNameDarkAqua;
          return is_dark ? _dark : _light;
        }];
}

NSColor *CanvasBackgroundColor()
{
    static NSColor *const c = DynamicColor([NSColor colorWithSRGBRed:0.086 green:0.086 blue:0.094 alpha:1.0],
                                           [NSColor colorWithSRGBRed:0.961 green:0.961 blue:0.969 alpha:1.0]);
    return c;
}

NSColor *CardBackgroundColor()
{
    static NSColor *const c = DynamicColor([NSColor colorWithSRGBRed:0.122 green:0.122 blue:0.133 alpha:1.0],
                                           [NSColor colorWithSRGBRed:1.000 green:1.000 blue:1.000 alpha:1.0]);
    return c;
}

NSColor *CardBorderColor()
{
    static NSColor *const c = DynamicColor([NSColor colorWithSRGBRed:1.0 green:1.0 blue:1.0 alpha:0.09],
                                           [NSColor colorWithSRGBRed:0.0 green:0.0 blue:0.0 alpha:0.09]);
    return c;
}

NSColor *HairlineDividerColor()
{
    static NSColor *const c = DynamicColor([NSColor colorWithSRGBRed:1.0 green:1.0 blue:1.0 alpha:0.07],
                                           [NSColor colorWithSRGBRed:0.0 green:0.0 blue:0.0 alpha:0.07]);
    return c;
}

NSColor *TrayBackgroundColor()
{
    static NSColor *const c = DynamicColor([NSColor colorWithSRGBRed:1.0 green:1.0 blue:1.0 alpha:0.045],
                                           [NSColor colorWithSRGBRed:0.0 green:0.0 blue:0.0 alpha:0.045]);
    return c;
}

NSColor *PillOnBackgroundColor()
{
    static NSColor *const c = DynamicColor([NSColor colorWithSRGBRed:0.200 green:0.204 blue:0.224 alpha:1.0],
                                           [NSColor colorWithSRGBRed:1.000 green:1.000 blue:1.000 alpha:1.0]);
    return c;
}

NSColor *PillOnBorderColor()
{
    static NSColor *const c = DynamicColor([NSColor colorWithSRGBRed:1.0 green:1.0 blue:1.0 alpha:0.16],
                                           [NSColor colorWithSRGBRed:0.0 green:0.0 blue:0.0 alpha:0.14]);
    return c;
}

NSColor *PillHoverBackgroundColor()
{
    static NSColor *const c = DynamicColor([NSColor colorWithSRGBRed:1.0 green:1.0 blue:1.0 alpha:0.07],
                                           [NSColor colorWithSRGBRed:0.0 green:0.0 blue:0.0 alpha:0.05]);
    return c;
}

NSColor *PrimaryTextColor()
{
    static NSColor *const c = DynamicColor([NSColor colorWithSRGBRed:0.949 green:0.949 blue:0.961 alpha:1.0],
                                           [NSColor colorWithSRGBRed:0.102 green:0.102 blue:0.118 alpha:1.0]);
    return c;
}

NSColor *SecondaryTextColor()
{
    static NSColor *const c = DynamicColor([NSColor colorWithSRGBRed:0.620 green:0.620 blue:0.659 alpha:1.0],
                                           [NSColor colorWithSRGBRed:0.369 green:0.369 blue:0.408 alpha:1.0]);
    return c;
}

NSColor *MutedTextColor()
{
    static NSColor *const c = DynamicColor([NSColor colorWithSRGBRed:0.451 green:0.451 blue:0.490 alpha:1.0],
                                           [NSColor colorWithSRGBRed:0.557 green:0.557 blue:0.596 alpha:1.0]);
    return c;
}

NSColor *GreenActionColor()
{
    static NSColor *const c = DynamicColor([NSColor colorWithSRGBRed:0.298 green:0.831 blue:0.388 alpha:1.0],
                                           [NSColor colorWithSRGBRed:0.086 green:0.475 blue:0.204 alpha:1.0]);
    return c;
}

NSColor *GreenPillFillColor()
{
    static NSColor *const c = DynamicColor([NSColor colorWithSRGBRed:0.247 green:0.725 blue:0.314 alpha:0.20],
                                           [NSColor colorWithSRGBRed:0.102 green:0.498 blue:0.216 alpha:0.13]);
    return c;
}

NSColor *BlueActionColor()
{
    static NSColor *const c = DynamicColor([NSColor colorWithSRGBRed:0.345 green:0.651 blue:1.000 alpha:1.0],
                                           [NSColor colorWithSRGBRed:0.035 green:0.412 blue:0.855 alpha:1.0]);
    return c;
}

NSColor *BluePillFillColor()
{
    static NSColor *const c = DynamicColor([NSColor colorWithSRGBRed:0.345 green:0.651 blue:1.000 alpha:0.20],
                                           [NSColor colorWithSRGBRed:0.035 green:0.412 blue:0.855 alpha:0.12]);
    return c;
}

NSColor *RedActionColor()
{
    static NSColor *const c = DynamicColor([NSColor colorWithSRGBRed:1.000 green:0.412 blue:0.380 alpha:1.0],
                                           [NSColor colorWithSRGBRed:0.788 green:0.125 blue:0.169 alpha:1.0]);
    return c;
}

NSColor *RedPillFillColor()
{
    static NSColor *const c = DynamicColor([NSColor colorWithSRGBRed:0.973 green:81.0 / 255.0 blue:0.286 alpha:0.20],
                                           [NSColor colorWithSRGBRed:0.812 green:0.133 blue:0.180 alpha:0.12]);
    return c;
}

NSColor *AmberConflictColor()
{
    static NSColor *const c = DynamicColor([NSColor colorWithSRGBRed:0.984 green:0.749 blue:0.141 alpha:1.0],
                                           [NSColor colorWithSRGBRed:0.706 green:0.325 blue:0.035 alpha:1.0]);
    return c;
}

NSColor *AmberPillFillColor()
{
    static NSColor *const c = DynamicColor([NSColor colorWithSRGBRed:0.984 green:0.749 blue:0.141 alpha:0.18],
                                           [NSColor colorWithSRGBRed:0.824 green:0.471 blue:0.059 alpha:0.13]);
    return c;
}

NSColor *GroupRowBackgroundColor()
{
    static NSColor *const c = DynamicColor([NSColor colorWithSRGBRed:0.165 green:0.169 blue:0.184 alpha:1.0],
                                           [NSColor colorWithSRGBRed:0.945 green:0.949 blue:0.957 alpha:1.0]);
    return c;
}

} // namespace nc::panel::deep_compare_ui

using namespace nc::panel::deep_compare_ui;

// --- Styled Surface Views (using updateLayer for crisp macOS Tahoe rendering) ---

@implementation NCFolderSyncSurfaceView
@synthesize fillColor;
@synthesize strokeColor;
@synthesize cornerRadiusValue;

- (instancetype)initWithFrame:(NSRect)_frame
{
    self = [super initWithFrame:_frame];
    if( self ) {
        self.wantsLayer = true;
        self.layerContentsRedrawPolicy = NSViewLayerContentsRedrawOnSetNeedsDisplay;
    }
    return self;
}

- (BOOL)wantsUpdateLayer
{
    return true;
}

- (void)updateLayer
{
    CALayer *const layer = self.layer;
    if( !layer )
        return;
    [self.effectiveAppearance performAsCurrentDrawingAppearance:^{
      layer.backgroundColor = self.fillColor ? self.fillColor.CGColor : NSColor.clearColor.CGColor;
      layer.cornerRadius = self.cornerRadiusValue;
      if( self.strokeColor ) {
          layer.borderWidth = 1.0;
          layer.borderColor = self.strokeColor.CGColor;
      }
      else {
          layer.borderWidth = 0.0;
          layer.borderColor = nil;
      }
      layer.masksToBounds = self.cornerRadiusValue > 0.0;
    }];
}

- (void)viewDidChangeEffectiveAppearance
{
    [super viewDidChangeEffectiveAppearance];
    self.needsDisplay = true;
}

@end

// Calm neutral toggle pill button that avoids macOS Tahoe's harsh solid-blue PushOnPushOff fill.
@implementation NCFolderSyncFilterPillButton {
    bool m_Hovered;
    NSTrackingArea *m_TrackingArea;
}

@synthesize activeTintColor;

- (instancetype)initWithFrame:(NSRect)_frame
{
    self = [super initWithFrame:_frame];
    if( self ) {
        self.bordered = false;
        self.bezelStyle = NSBezelStyleInline;
        self.buttonType = NSButtonTypeToggle;
        self.wantsLayer = true;
        self.layerContentsRedrawPolicy = NSViewLayerContentsRedrawOnSetNeedsDisplay;
        self.focusRingType = NSFocusRingTypeNone;
        m_Hovered = false;
    }
    return self;
}

- (BOOL)wantsUpdateLayer
{
    return true;
}

- (void)updateTrackingAreas
{
    [super updateTrackingAreas];
    if( m_TrackingArea )
        [self removeTrackingArea:m_TrackingArea];
    m_TrackingArea = [[NSTrackingArea alloc]
        initWithRect:self.bounds
             options:NSTrackingMouseEnteredAndExited | NSTrackingActiveInKeyWindow | NSTrackingInVisibleRect
               owner:self
            userInfo:nil];
    [self addTrackingArea:m_TrackingArea];
}

- (void)mouseEntered:(NSEvent *) [[maybe_unused]] _event
{
    m_Hovered = true;
    self.needsDisplay = true;
}

- (void)mouseExited:(NSEvent *) [[maybe_unused]] _event
{
    m_Hovered = false;
    self.needsDisplay = true;
}

- (void)setState:(NSControlStateValue)_state
{
    [super setState:_state];
    [self syncContentAppearance];
    self.needsDisplay = true;
}

- (void)syncContentAppearance
{
    const bool on = self.state == NSControlStateValueOn;
    if( self.title.length > 0 ) {
        NSColor *const text_color = on ? PrimaryTextColor() : SecondaryTextColor();
        NSMutableParagraphStyle *const ps = [[NSMutableParagraphStyle alloc] init];
        ps.alignment = NSTextAlignmentCenter;
        NSDictionary *const attrs = @{
            NSFontAttributeName: [NSFont systemFontOfSize:12 weight:(on ? NSFontWeightMedium : NSFontWeightRegular)],
            NSForegroundColorAttributeName: text_color,
            NSParagraphStyleAttributeName: ps,
        };
        self.attributedTitle = [[NSAttributedString alloc] initWithString:self.title attributes:attrs];
    }
}

- (void)updateLayer
{
    CALayer *const layer = self.layer;
    if( !layer )
        return;
    const bool on = self.state == NSControlStateValueOn;
    [self.effectiveAppearance performAsCurrentDrawingAppearance:^{
      layer.cornerRadius = 6.0;
      layer.opacity = on ? 1.0f : 0.42f;
      if( on ) {
          layer.backgroundColor = PillOnBackgroundColor().CGColor;
          layer.borderWidth = 1.0;
          layer.borderColor = PillOnBorderColor().CGColor;
      }
      else {
          layer.backgroundColor = m_Hovered ? PillHoverBackgroundColor().CGColor : NSColor.clearColor.CGColor;
          layer.borderWidth = 0.0;
          layer.borderColor = nil;
      }
    }];
}

- (void)viewDidChangeEffectiveAppearance
{
    [super viewDidChangeEffectiveAppearance];
    [self syncContentAppearance];
    self.needsDisplay = true;
}

@end

// Table cell that preserves contrast when a row is highlighted.
@implementation NCFolderSyncCellView
@synthesize normalColor;
- (void)setBackgroundStyle:(NSBackgroundStyle)_style
{
    [super setBackgroundStyle:_style];
    self.textField.textColor =
        _style == NSBackgroundStyleEmphasized ? NSColor.alternateSelectedControlTextColor : self.normalColor;
}
@end

// Centered colored capsule badge cell for the middle <=> column.
@implementation NCFolderSyncActionBadgeCellView
@synthesize badgeView;
@synthesize normalTextColor;
@synthesize normalPillFill;

- (void)applyStyle
{
    const bool selected = self.backgroundStyle == NSBackgroundStyleEmphasized;
    self.textField.textColor = selected ? NSColor.alternateSelectedControlTextColor : self.normalTextColor;
    if( selected ) {
        self.badgeView.fillColor =
            self.normalPillFill ? [NSColor colorWithSRGBRed:1.0 green:1.0 blue:1.0 alpha:0.22] : NSColor.clearColor;
    }
    else {
        self.badgeView.fillColor = self.normalPillFill ?: NSColor.clearColor;
    }
    self.badgeView.needsDisplay = true;
}

- (void)setBackgroundStyle:(NSBackgroundStyle)_style
{
    [super setBackgroundStyle:_style];
    [self applyStyle];
}

@end

// Group header row view for subdirectory sections.
@implementation NCFolderSyncGroupRowView
- (void)drawBackgroundInRect:(NSRect)_dirty_rect
{
    [GroupRowBackgroundColor() setFill];
    NSRectFill(_dirty_rect);
}
@end

@implementation NCFolderSyncTableView
@synthesize syncDelegate;

- (void)keyDown:(NSEvent *)_event
{
    NSString *const chars = _event.charactersIgnoringModifiers;
    if( chars.length == 1 ) {
        const unichar ch = [chars characterAtIndex:0];
        if( ch == ' ' ) {
            [self.syncDelegate syncTableToggleSpace:self];
            return;
        }
        if( ch == NSF3FunctionKey ) {
            [self.syncDelegate syncTableViewFocused:self];
            return;
        }
    }
    [super keyDown:_event];
}

- (NSMenu *)menuForEvent:(NSEvent *)_event
{
    const NSPoint pt = [self convertPoint:_event.locationInWindow fromView:nil];
    const NSInteger row = [self rowAtPoint:pt];
    return [self.syncDelegate syncTableContextMenuForRow:row];
}

@end
