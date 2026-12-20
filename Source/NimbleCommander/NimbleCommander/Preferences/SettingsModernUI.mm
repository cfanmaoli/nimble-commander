// Copyright (C) 2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#include "SettingsModernUI.h"
#include <CUI/Alert.h>
#include <QuartzCore/QuartzCore.h>
#include <algorithm>
#include <cmath>

namespace {

constexpr CGFloat kFormHorizontalInset = 24.;
constexpr CGFloat kFormTopInset = 12.;
constexpr CGFloat kFormBottomInset = 28.;
constexpr CGFloat kMaxComfortableFormWidth = 700.;
constexpr CGFloat kCardCornerRadius = 10.;
constexpr CGFloat kRowHorizontalPadding = 16.;
constexpr CGFloat kRowVerticalPadding = 12.;
constexpr CGFloat kRowMinHeight = 46.;
constexpr CGFloat kRowTrailingGap = 16.;
constexpr CGFloat kSectionSpacing = 22.;
constexpr CGFloat kHeaderToCardSpacing = 8.;
constexpr CGFloat kCardToFooterSpacing = 7.;
constexpr CGFloat kPageHeaderToContentSpacing = 18.;
constexpr CGFloat kSectionHeaderLeadingInset = 4.;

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

void StyleTrailingControl(NSView *_view)
{
    if( [_view isKindOfClass:NSSwitch.class] ) {
        static_cast<NSSwitch *>(_view).controlSize = NSControlSizeSmall;
        return;
    }
    if( [_view isKindOfClass:NSPopUpButton.class] ) {
        NSPopUpButton *const popup = static_cast<NSPopUpButton *>(_view);
        if( !popup.pullsDown ) {
            popup.bordered = true;
            popup.controlSize = NSControlSizeRegular;
            popup.font = [NSFont systemFontOfSize:13. weight:NSFontWeightMedium];
        }
        return;
    }
    if( [_view isKindOfClass:NSButton.class] ) {
        NSButton *const button = static_cast<NSButton *>(_view);
        if( button.bordered && button.title.length > 0 && button.imagePosition != NSImageOnly ) {
            button.font = [NSFont systemFontOfSize:13. weight:NSFontWeightMedium];
        }
        return;
    }
    if( [_view isKindOfClass:NSStackView.class] ) {
        for( NSView *subview in static_cast<NSStackView *>(_view).arrangedSubviews )
            StyleTrailingControl(subview);
    }
}

NSTextField *MakeLabel(NSString *_text, NSFont *_font, NSColor *_color, bool _wraps)
{
    NSTextField *const label = [NSTextField labelWithString:_text ?: @""];
    label.translatesAutoresizingMaskIntoConstraints = false;
    label.font = _font;
    label.textColor = _color;
    label.lineBreakMode = _wraps ? NSLineBreakByWordWrapping : NSLineBreakByTruncatingTail;
    label.maximumNumberOfLines = _wraps ? 0 : 1;
    [label setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow
                                    forOrientation:NSLayoutConstraintOrientationHorizontal];
    [label setContentHuggingPriority:NSLayoutPriorityRequired forOrientation:NSLayoutConstraintOrientationVertical];
    return label;
}

} // namespace

@implementation NCSettingsPalette

+ (NSColor *)sidebarBackground
{
    static NSColor *const c = DynamicColor([NSColor colorWithSRGBRed:0.086 green:0.086 blue:0.098 alpha:1.0],
                                           [NSColor colorWithSRGBRed:0.957 green:0.957 blue:0.965 alpha:1.0]);
    return c;
}

+ (NSColor *)detailBackground
{
    static NSColor *const c = DynamicColor([NSColor colorWithSRGBRed:0.067 green:0.067 blue:0.078 alpha:1.0],
                                           [NSColor colorWithSRGBRed:0.980 green:0.980 blue:0.984 alpha:1.0]);
    return c;
}

+ (NSColor *)cardBackground
{
    static NSColor *const c =
        DynamicColor([NSColor colorWithSRGBRed:0.098 green:0.098 blue:0.118 alpha:1.0], NSColor.whiteColor);
    return c;
}

+ (NSColor *)cardBorder
{
    static NSColor *const c = DynamicColor([NSColor.whiteColor colorWithAlphaComponent:0.075],
                                           [NSColor.blackColor colorWithAlphaComponent:0.075]);
    return c;
}

+ (NSColor *)divider
{
    static NSColor *const c = DynamicColor([NSColor.whiteColor colorWithAlphaComponent:0.07],
                                           [NSColor.blackColor colorWithAlphaComponent:0.075]);
    return c;
}

+ (NSColor *)accentBar
{
    static NSColor *const c = DynamicColor([NSColor colorWithSRGBRed:0.506 green:0.549 blue:0.973 alpha:1.0],
                                           [NSColor colorWithSRGBRed:0.145 green:0.388 blue:0.922 alpha:1.0]);
    return c;
}

+ (NSColor *)rowSelection
{
    static NSColor *const c = DynamicColor([NSColor colorWithSRGBRed:0.388 green:0.400 blue:0.945 alpha:0.15],
                                           [NSColor colorWithSRGBRed:0.145 green:0.388 blue:0.922 alpha:0.09]);
    return c;
}

+ (NSColor *)rowSelectionBorder
{
    static NSColor *const c = DynamicColor([NSColor colorWithSRGBRed:0.388 green:0.400 blue:0.945 alpha:0.26],
                                           [NSColor colorWithSRGBRed:0.145 green:0.388 blue:0.922 alpha:0.15]);
    return c;
}

+ (NSColor *)rowHover
{
    static NSColor *const c = DynamicColor([NSColor.whiteColor colorWithAlphaComponent:0.045],
                                           [NSColor.blackColor colorWithAlphaComponent:0.035]);
    return c;
}

+ (NSColor *)searchBackground
{
    static NSColor *const c = DynamicColor([NSColor.whiteColor colorWithAlphaComponent:0.05], NSColor.whiteColor);
    return c;
}

+ (NSColor *)searchBorder
{
    static NSColor *const c = DynamicColor([NSColor.whiteColor colorWithAlphaComponent:0.09],
                                           [NSColor.blackColor colorWithAlphaComponent:0.095]);
    return c;
}

+ (NSColor *)badgeBackground
{
    static NSColor *const c = DynamicColor([NSColor.whiteColor colorWithAlphaComponent:0.08],
                                           [NSColor.blackColor colorWithAlphaComponent:0.05]);
    return c;
}

+ (NSColor *)primaryText
{
    static NSColor *const c = DynamicColor([NSColor colorWithSRGBRed:0.957 green:0.957 blue:0.965 alpha:1.0],
                                           [NSColor colorWithSRGBRed:0.078 green:0.078 blue:0.090 alpha:1.0]);
    return c;
}

+ (NSColor *)selectedText
{
    static NSColor *const c =
        DynamicColor(NSColor.whiteColor, [NSColor colorWithSRGBRed:0.114 green:0.306 blue:0.847 alpha:1.0]);
    return c;
}

+ (NSColor *)selectedIcon
{
    static NSColor *const c = DynamicColor([NSColor colorWithSRGBRed:0.506 green:0.549 blue:0.973 alpha:1.0],
                                           [NSColor colorWithSRGBRed:0.145 green:0.388 blue:0.922 alpha:1.0]);
    return c;
}

+ (NSColor *)navText
{
    static NSColor *const c = DynamicColor([NSColor colorWithSRGBRed:0.784 green:0.784 blue:0.831 alpha:1.0],
                                           [NSColor colorWithSRGBRed:0.208 green:0.212 blue:0.251 alpha:1.0]);
    return c;
}

+ (NSColor *)navIcon
{
    static NSColor *const c = DynamicColor([NSColor colorWithSRGBRed:0.541 green:0.541 blue:0.596 alpha:1.0],
                                           [NSColor colorWithSRGBRed:0.408 green:0.412 blue:0.463 alpha:1.0]);
    return c;
}

+ (NSColor *)secondaryText
{
    static NSColor *const c = DynamicColor([NSColor colorWithSRGBRed:0.640 green:0.640 blue:0.686 alpha:1.0],
                                           [NSColor colorWithSRGBRed:0.349 green:0.353 blue:0.396 alpha:1.0]);
    return c;
}

+ (NSColor *)mutedText
{
    static NSColor *const c = DynamicColor([NSColor colorWithSRGBRed:0.431 green:0.431 blue:0.486 alpha:1.0],
                                           [NSColor colorWithSRGBRed:0.490 green:0.494 blue:0.545 alpha:1.0]);
    return c;
}

+ (NSColor *)sectionHeaderText
{
    static NSColor *const c = DynamicColor([NSColor colorWithSRGBRed:0.600 green:0.600 blue:0.651 alpha:1.0],
                                           [NSColor colorWithSRGBRed:0.365 green:0.369 blue:0.420 alpha:1.0]);
    return c;
}

@end

@implementation NCSettingsSectionHeader

+ (instancetype)headerWithTitle:(NSString *)_title
{
    NCSettingsSectionHeader *const label = [[NCSettingsSectionHeader alloc] initWithFrame:NSZeroRect];
    label.translatesAutoresizingMaskIntoConstraints = false;
    label.editable = false;
    label.selectable = false;
    label.bordered = false;
    label.drawsBackground = false;
    label.stringValue = _title ?: @"";
    label.font = [NSFont systemFontOfSize:12. weight:NSFontWeightSemibold];
    label.textColor = NCSettingsPalette.sectionHeaderText;
    label.lineBreakMode = NSLineBreakByTruncatingTail;
    label.maximumNumberOfLines = 1;
    [label setContentHuggingPriority:NSLayoutPriorityRequired forOrientation:NSLayoutConstraintOrientationVertical];
    return label;
}

- (NSSize)intrinsicContentSize
{
    NSSize size = [super intrinsicContentSize];
    if( size.width != NSViewNoIntrinsicMetric )
        size.width = std::ceil(size.width);
    if( size.height != NSViewNoIntrinsicMetric ) {
        const CGFloat h = std::ceil(size.height);
        size.height = (static_cast<long>(h) % 2 != 0) ? (h + 1.) : h;
    }
    return size;
}

@end

@implementation NCSettingsCaptionLabel

+ (instancetype)captionWithText:(NSString *)_text
{
    NCSettingsCaptionLabel *const label = [[NCSettingsCaptionLabel alloc] initWithFrame:NSZeroRect];
    label.translatesAutoresizingMaskIntoConstraints = false;
    label.editable = false;
    label.selectable = false;
    label.bordered = false;
    label.drawsBackground = false;
    label.stringValue = _text ?: @"";
    label.font = [NSFont systemFontOfSize:12.];
    label.textColor = NCSettingsPalette.secondaryText;
    label.lineBreakMode = NSLineBreakByWordWrapping;
    label.maximumNumberOfLines = 0;
    [label setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow
                                    forOrientation:NSLayoutConstraintOrientationHorizontal];
    [label setContentHuggingPriority:NSLayoutPriorityRequired forOrientation:NSLayoutConstraintOrientationVertical];
    return label;
}

- (NSSize)intrinsicContentSize
{
    NSSize size = [super intrinsicContentSize];
    if( size.width != NSViewNoIntrinsicMetric )
        size.width = std::ceil(size.width);
    if( size.height != NSViewNoIntrinsicMetric ) {
        const CGFloat h = std::ceil(size.height);
        size.height = (static_cast<long>(h) % 2 != 0) ? (h + 1.) : h;
    }
    return size;
}

@end

@implementation NCSettingsPageHeaderView {
    NSTextField *m_TitleLabel;
    NCSettingsCaptionLabel *m_SubtitleLabel;
}

- (instancetype)initWithFrame:(NSRect)_frame
{
    self = [super initWithFrame:_frame];
    if( self ) {
        self.translatesAutoresizingMaskIntoConstraints = false;

        m_TitleLabel = MakeLabel(
            @"", [NSFont systemFontOfSize:18. weight:NSFontWeightSemibold], NCSettingsPalette.primaryText, false);
        [m_TitleLabel setContentCompressionResistancePriority:NSLayoutPriorityRequired
                                               forOrientation:NSLayoutConstraintOrientationVertical];
        m_SubtitleLabel = [NCSettingsCaptionLabel captionWithText:@""];
        m_SubtitleLabel.font = [NSFont systemFontOfSize:12.];

        NSStackView *const stack = [[NSStackView alloc] initWithFrame:NSZeroRect];
        stack.translatesAutoresizingMaskIntoConstraints = false;
        stack.orientation = NSUserInterfaceLayoutOrientationVertical;
        stack.alignment = NSLayoutAttributeLeading;
        stack.spacing = 3.;
        [stack addArrangedSubview:m_TitleLabel];
        [stack addArrangedSubview:m_SubtitleLabel];
        [self addSubview:stack];

        [NSLayoutConstraint activateConstraints:@[
            [stack.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:2.],
            [stack.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-2.],
            [stack.topAnchor constraintEqualToAnchor:self.topAnchor],
            [stack.bottomAnchor constraintEqualToAnchor:self.bottomAnchor],
            [m_SubtitleLabel.widthAnchor constraintLessThanOrEqualToAnchor:stack.widthAnchor],
        ]];
    }
    return self;
}

- (void)setTitle:(NSString *)_title subtitle:(nullable NSString *)_subtitle
{
    m_TitleLabel.stringValue = _title ?: @"";
    m_SubtitleLabel.stringValue = _subtitle ?: @"";
    m_SubtitleLabel.hidden = (_subtitle.length == 0);
}

- (void)updateWrapWidth:(CGFloat)_width
{
    m_SubtitleLabel.preferredMaxLayoutWidth = std::max<CGFloat>(160., _width - 4.);
}

@end

@interface NCSettingsDestructiveButton : NSButton
@end

@implementation NCSettingsDestructiveButton {
    bool m_IsHovered;
    NSTrackingArea *m_TrackingArea;
}

- (instancetype)initWithTitle:(NSString *)_title target:(nullable id)_target action:(nullable SEL)_action
{
    self = [super initWithFrame:NSZeroRect];
    if( self ) {
        self.translatesAutoresizingMaskIntoConstraints = false;
        self.bordered = false;
        self.title = _title ?: @"";
        self.target = _target;
        self.action = _action;
        self.font = [NSFont systemFontOfSize:13. weight:NSFontWeightMedium];
        [self updateStyledTitle];
    }
    return self;
}

- (NSSize)intrinsicContentSize
{
    const NSSize base = [super intrinsicContentSize];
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
    [[NSBezierPath bezierPathWithRoundedRect:rect xRadius:6. yRadius:6.] fill];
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
    NSMutableParagraphStyle *const para = [[NSMutableParagraphStyle alloc] init];
    para.alignment = NSTextAlignmentCenter;
    self.attributedTitle = [[NSAttributedString alloc]
        initWithString:self.title ?: @""
            attributes:@{
                NSFontAttributeName: [NSFont systemFontOfSize:13. weight:NSFontWeightMedium],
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
    NSBezierPath *const path = [NSBezierPath bezierPathWithRoundedRect:rect xRadius:6. yRadius:6.];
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

@implementation NCSettingsRow {
    NSTextField *m_TitleLabel;
    NCSettingsCaptionLabel *m_SubtitleLabel;
    NSView *m_TrailingView;
    NSView *m_HighlightOverlay;
    uint64_t m_HighlightToken;
}

@synthesize titleLabel = m_TitleLabel;
@synthesize subtitleLabel = m_SubtitleLabel;
@synthesize trailingView = m_TrailingView;

+ (instancetype)rowWithTitle:(NSString *)_title
                    subtitle:(nullable NSString *)_subtitle
                trailingView:(nullable NSView *)_trailing_view
{
    return [[NCSettingsRow alloc] initWithTitle:_title subtitle:_subtitle trailingView:_trailing_view];
}

+ (NSButton *)destructiveButtonWithTitle:(NSString *)_title target:(nullable id)_target action:(nullable SEL)_action
{
    return [[NCSettingsDestructiveButton alloc] initWithTitle:_title target:_target action:_action];
}

- (instancetype)initWithTitle:(NSString *)_title
                     subtitle:(nullable NSString *)_subtitle
                 trailingView:(nullable NSView *)_trailing_view
{
    self = [super initWithFrame:NSZeroRect];
    if( self ) {
        self.translatesAutoresizingMaskIntoConstraints = false;

        m_TitleLabel = MakeLabel(
            _title, [NSFont systemFontOfSize:13. weight:NSFontWeightMedium], NCSettingsPalette.primaryText, true);
        if( _subtitle.length > 0 )
            m_SubtitleLabel = [NCSettingsCaptionLabel captionWithText:_subtitle];
        m_TrailingView = _trailing_view;
        if( m_TrailingView != nil )
            StyleTrailingControl(m_TrailingView);

        NSStackView *const text_stack = [[NSStackView alloc] initWithFrame:NSZeroRect];
        text_stack.translatesAutoresizingMaskIntoConstraints = false;
        text_stack.orientation = NSUserInterfaceLayoutOrientationVertical;
        text_stack.alignment = NSLayoutAttributeLeading;
        text_stack.spacing = 4.;
        [text_stack addArrangedSubview:m_TitleLabel];
        if( m_SubtitleLabel != nil )
            [text_stack addArrangedSubview:m_SubtitleLabel];
        [text_stack setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow
                                             forOrientation:NSLayoutConstraintOrientationHorizontal];
        [self addSubview:text_stack];

        NSMutableArray<NSLayoutConstraint *> *const constraints = [NSMutableArray arrayWithArray:@[
            [self.heightAnchor constraintGreaterThanOrEqualToConstant:kRowMinHeight],
            [text_stack.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:kRowHorizontalPadding],
            [text_stack.topAnchor constraintGreaterThanOrEqualToAnchor:self.topAnchor constant:kRowVerticalPadding],
            [self.bottomAnchor constraintGreaterThanOrEqualToAnchor:text_stack.bottomAnchor
                                                           constant:kRowVerticalPadding],
            [text_stack.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
            [m_TitleLabel.widthAnchor constraintLessThanOrEqualToAnchor:text_stack.widthAnchor],
        ]];
        if( m_SubtitleLabel != nil ) {
            [constraints
                addObject:[m_SubtitleLabel.widthAnchor constraintLessThanOrEqualToAnchor:text_stack.widthAnchor]];
        }

        if( m_TrailingView != nil ) {
            m_TrailingView.translatesAutoresizingMaskIntoConstraints = false;
            [m_TrailingView setContentHuggingPriority:NSLayoutPriorityRequired
                                       forOrientation:NSLayoutConstraintOrientationHorizontal];
            [m_TrailingView setContentCompressionResistancePriority:NSLayoutPriorityRequired
                                                     forOrientation:NSLayoutConstraintOrientationHorizontal];
            [self addSubview:m_TrailingView];

            [constraints addObjectsFromArray:@[
                [m_TrailingView.trailingAnchor constraintEqualToAnchor:self.trailingAnchor
                                                              constant:-kRowHorizontalPadding],
                [m_TrailingView.leadingAnchor constraintGreaterThanOrEqualToAnchor:text_stack.trailingAnchor
                                                                          constant:kRowTrailingGap],
                [m_TrailingView.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
                [m_TrailingView.topAnchor constraintGreaterThanOrEqualToAnchor:self.topAnchor constant:6.],
                [self.bottomAnchor constraintGreaterThanOrEqualToAnchor:m_TrailingView.bottomAnchor constant:6.],
            ]];

            // Link visible label to the trailing control for VoiceOver.
            if( [m_TrailingView isKindOfClass:NSControl.class] ) {
                if( m_TrailingView.accessibilityLabel.length == 0 )
                    m_TrailingView.accessibilityLabel = _title;
                if( m_SubtitleLabel != nil && m_TrailingView.accessibilityHelp.length == 0 )
                    m_TrailingView.accessibilityHelp = _subtitle;
            }
        }
        else {
            [constraints addObject:[text_stack.trailingAnchor constraintEqualToAnchor:self.trailingAnchor
                                                                             constant:-kRowHorizontalPadding]];
        }

        [NSLayoutConstraint activateConstraints:constraints];
        [self setContentHuggingPriority:NSLayoutPriorityRequired forOrientation:NSLayoutConstraintOrientationVertical];
        NSLayoutConstraint *const compact_height = [self.heightAnchor constraintEqualToConstant:kRowMinHeight];
        compact_height.priority = NSLayoutPriorityDefaultLow;
        compact_height.active = true;
    }
    return self;
}

- (void)updateWrapWidthForRowWidth:(CGFloat)_row_width
{
    CGFloat trailing_width = 0.;
    if( m_TrailingView != nil ) {
        const CGFloat fitting = m_TrailingView.fittingSize.width;
        const CGFloat intrinsic = m_TrailingView.intrinsicContentSize.width;
        trailing_width = std::max(fitting, intrinsic > 0. ? intrinsic : 0.) + kRowTrailingGap;
    }
    const CGFloat available = std::max<CGFloat>(120., _row_width - (2. * kRowHorizontalPadding) - trailing_width);
    m_TitleLabel.preferredMaxLayoutWidth = available;
    if( m_SubtitleLabel != nil )
        m_SubtitleLabel.preferredMaxLayoutWidth = available;
}

- (void)highlightBriefly
{
    if( m_HighlightOverlay == nil ) {
        m_HighlightOverlay = [[NSView alloc] initWithFrame:self.bounds];
        m_HighlightOverlay.translatesAutoresizingMaskIntoConstraints = false;
        m_HighlightOverlay.wantsLayer = true;
        m_HighlightOverlay.layer.cornerRadius = 7.;
        m_HighlightOverlay.layer.borderWidth = 1.5;
        [self addSubview:m_HighlightOverlay positioned:NSWindowBelow relativeTo:nil];
        [NSLayoutConstraint activateConstraints:@[
            [m_HighlightOverlay.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:2.],
            [m_HighlightOverlay.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-2.],
            [m_HighlightOverlay.topAnchor constraintEqualToAnchor:self.topAnchor constant:2.],
            [m_HighlightOverlay.bottomAnchor constraintEqualToAnchor:self.bottomAnchor constant:-2.],
        ]];
    }

    __block CGColorRef fill_color = nullptr;
    __block CGColorRef border_color = nullptr;
    [self.effectiveAppearance performAsCurrentDrawingAppearance:^{
      fill_color = CGColorRetain([NSColor.controlAccentColor colorWithAlphaComponent:0.16].CGColor);
      border_color = CGColorRetain([NSColor.controlAccentColor colorWithAlphaComponent:0.65].CGColor);
    }];
    m_HighlightOverlay.layer.backgroundColor = fill_color;
    m_HighlightOverlay.layer.borderColor = border_color;
    CGColorRelease(fill_color);
    CGColorRelease(border_color);

    m_HighlightOverlay.alphaValue = 1.;
    m_HighlightOverlay.hidden = false;

    const uint64_t token = ++m_HighlightToken;
    __weak NCSettingsRow *const weak_self = self;
    dispatch_after(
        dispatch_time(DISPATCH_TIME_NOW, static_cast<int64_t>(1.1 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
          NCSettingsRow *const me = weak_self;
          if( me == nil || me->m_HighlightToken != token )
              return;
          [NSAnimationContext
              runAnimationGroup:^(NSAnimationContext *_ctx) {
                _ctx.duration = 0.45;
                me->m_HighlightOverlay.animator.alphaValue = 0.;
              }
              completionHandler:^{
                NCSettingsRow *const inner = weak_self;
                if( inner != nil && inner->m_HighlightToken == token )
                    inner->m_HighlightOverlay.hidden = true;
              }];
        });
}

@end

@interface NCSettingsHairlineView : NSView
@end

@implementation NCSettingsHairlineView

- (instancetype)initWithFrame:(NSRect)_frame
{
    self = [super initWithFrame:_frame];
    if( self ) {
        self.translatesAutoresizingMaskIntoConstraints = false;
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
    NSAppearance *const appearance = self.effectiveAppearance;
    const BOOL is_dark =
        [appearance bestMatchFromAppearancesWithNames:@[NSAppearanceNameAqua, NSAppearanceNameDarkAqua]] ==
        NSAppearanceNameDarkAqua;
    [appearance performAsCurrentDrawingAppearance:^{
      NSColor *const line = is_dark ? [NSColor.whiteColor colorWithAlphaComponent:0.06]
                                    : [NSColor.blackColor colorWithAlphaComponent:0.06];
      self.layer.backgroundColor = line.CGColor;
    }];
}

- (void)viewDidChangeEffectiveAppearance
{
    [super viewDidChangeEffectiveAppearance];
    self.needsDisplay = true;
}

@end

@implementation NCSettingsCard {
    NSStackView *m_Stack;
    NSMutableArray<NSView *> *m_Rows;
}

+ (NSView *)hairlineSeparator
{
    return [[NCSettingsHairlineView alloc] initWithFrame:NSZeroRect];
}

- (instancetype)initWithFrame:(NSRect)_frame
{
    self = [super initWithFrame:_frame];
    if( self ) {
        self.translatesAutoresizingMaskIntoConstraints = false;
        self.wantsLayer = true;
        self.layerContentsRedrawPolicy = NSViewLayerContentsRedrawOnSetNeedsDisplay;

        m_Rows = [NSMutableArray array];
        m_Stack = [[NSStackView alloc] initWithFrame:NSZeroRect];
        m_Stack.translatesAutoresizingMaskIntoConstraints = false;
        m_Stack.orientation = NSUserInterfaceLayoutOrientationVertical;
        m_Stack.alignment = NSLayoutAttributeLeading;
        m_Stack.spacing = 0.;
        [m_Stack setHuggingPriority:NSLayoutPriorityRequired forOrientation:NSLayoutConstraintOrientationVertical];
        [self addSubview:m_Stack];
        [self setContentHuggingPriority:NSLayoutPriorityRequired forOrientation:NSLayoutConstraintOrientationVertical];

        [NSLayoutConstraint activateConstraints:@[
            [m_Stack.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
            [m_Stack.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
            [m_Stack.topAnchor constraintEqualToAnchor:self.topAnchor],
            [m_Stack.bottomAnchor constraintEqualToAnchor:self.bottomAnchor],
        ]];
    }
    return self;
}

- (BOOL)wantsUpdateLayer
{
    return true;
}

- (void)updateLayer
{
    NSAppearance *const appearance = self.effectiveAppearance;
    const BOOL is_dark =
        [appearance bestMatchFromAppearancesWithNames:@[NSAppearanceNameAqua, NSAppearanceNameDarkAqua]] ==
        NSAppearanceNameDarkAqua;
    [appearance performAsCurrentDrawingAppearance:^{
      NSColor *const shadow =
          is_dark ? NSColor.blackColor : [NSColor colorWithSRGBRed:0.059 green:0.090 blue:0.165 alpha:1.0];
      self.layer.backgroundColor = NCSettingsPalette.cardBackground.CGColor;
      self.layer.borderColor = NCSettingsPalette.cardBorder.CGColor;
      self.layer.borderWidth = 1.;
      self.layer.cornerRadius = kCardCornerRadius;
      self.layer.masksToBounds = false;
      self.layer.shadowColor = shadow.CGColor;
      self.layer.shadowOpacity = is_dark ? 0.22f : 0.035f;
      self.layer.shadowRadius = is_dark ? 6. : 4.;
      self.layer.shadowOffset = CGSizeMake(0., -1.);
    }];
}

- (void)layout
{
    [super layout];
    if( self.layer != nil && self.bounds.size.width > 0. && self.bounds.size.height > 0. ) {
        const CGFloat r = std::min({kCardCornerRadius, self.bounds.size.width * 0.5, self.bounds.size.height * 0.5});
        const CGPathRef path = CGPathCreateWithRoundedRect(self.bounds, r, r, nullptr);
        self.layer.shadowPath = path;
        CGPathRelease(path);
    }
}

- (void)viewDidChangeEffectiveAppearance
{
    [super viewDidChangeEffectiveAppearance];
    self.needsDisplay = true;
}

- (void)addRow:(NSView *)_row
{
    if( m_Rows.count > 0 ) {
        NSView *const sep_wrap = [[NSView alloc] initWithFrame:NSZeroRect];
        sep_wrap.translatesAutoresizingMaskIntoConstraints = false;
        NSView *const sep = [NCSettingsCard hairlineSeparator];
        [sep_wrap addSubview:sep];
        [NSLayoutConstraint activateConstraints:@[
            [sep.leadingAnchor constraintEqualToAnchor:sep_wrap.leadingAnchor constant:kRowHorizontalPadding],
            [sep.trailingAnchor constraintEqualToAnchor:sep_wrap.trailingAnchor constant:-kRowHorizontalPadding],
            [sep.topAnchor constraintEqualToAnchor:sep_wrap.topAnchor],
            [sep.bottomAnchor constraintEqualToAnchor:sep_wrap.bottomAnchor],
            [sep_wrap.heightAnchor constraintEqualToConstant:1.],
        ]];
        [m_Stack addArrangedSubview:sep_wrap];
        [sep_wrap.widthAnchor constraintEqualToAnchor:m_Stack.widthAnchor].active = true;
    }

    _row.translatesAutoresizingMaskIntoConstraints = false;
    [m_Rows addObject:_row];
    [m_Stack addArrangedSubview:_row];
    [_row.widthAnchor constraintEqualToAnchor:m_Stack.widthAnchor].active = true;
}

- (void)addRows:(NSArray<NSView *> *)_rows
{
    for( NSView *row in _rows )
        [self addRow:row];
}

- (void)updateWrapWidthsForCardWidth:(CGFloat)_card_width
{
    for( NSView *row in m_Rows ) {
        if( [row isKindOfClass:NCSettingsRow.class] )
            [static_cast<NCSettingsRow *>(row) updateWrapWidthForRowWidth:_card_width];
    }
}

@end

@implementation NCSettingsFormView {
    NSStackView *m_Stack;
    NSLayoutConstraint *m_StackLeadingConstraint;
    NSLayoutConstraint *m_StackWidthConstraint;
    NCSettingsPageHeaderView *m_PageHeader;
    NSMutableArray<NCSettingsCard *> *m_Cards;
    NSMutableArray<NCSettingsCaptionLabel *> *m_Footers;
    NSLayoutConstraint *m_FlexibleConstraint;
    CGFloat m_FlexibleMinHeight;
    CGFloat m_LastWidth;
    CGFloat m_LastMinHeight;
}

- (instancetype)initWithInitialWidth:(CGFloat)_width
{
    self = [super initWithFrame:NSMakeRect(0., 0., _width, 400.)];
    if( self ) {
        m_Cards = [NSMutableArray array];
        m_Footers = [NSMutableArray array];
        m_LastWidth = std::max<CGFloat>(360., _width);
        m_LastMinHeight = 360.;

        m_Stack = [[NSStackView alloc] initWithFrame:NSZeroRect];
        m_Stack.translatesAutoresizingMaskIntoConstraints = false;
        m_Stack.orientation = NSUserInterfaceLayoutOrientationVertical;
        m_Stack.alignment = NSLayoutAttributeLeading;
        m_Stack.spacing = 0.;
        [m_Stack setHuggingPriority:NSLayoutPriorityRequired forOrientation:NSLayoutConstraintOrientationVertical];
        [self addSubview:m_Stack];
        [self setContentHuggingPriority:NSLayoutPriorityRequired forOrientation:NSLayoutConstraintOrientationVertical];

        const CGFloat content_w =
            std::max<CGFloat>(300., std::min(m_LastWidth - (2. * kFormHorizontalInset), kMaxComfortableFormWidth));
        const CGFloat leading_x = std::max<CGFloat>(0., std::floor((m_LastWidth - content_w) * 0.5));
        m_StackLeadingConstraint = [m_Stack.leadingAnchor constraintEqualToAnchor:self.leadingAnchor
                                                                         constant:leading_x];
        m_StackWidthConstraint = [m_Stack.widthAnchor constraintEqualToConstant:content_w];
        [NSLayoutConstraint activateConstraints:@[
            [m_Stack.topAnchor constraintEqualToAnchor:self.topAnchor constant:kFormTopInset],
            m_StackLeadingConstraint,
            m_StackWidthConstraint,
        ]];
    }
    return self;
}

- (BOOL)isFlipped
{
    return true;
}

- (void)setPageTitle:(nullable NSString *)_title subtitle:(nullable NSString *)_subtitle
{
    if( _title.length == 0 ) {
        if( m_PageHeader != nil ) {
            [m_Stack removeArrangedSubview:m_PageHeader];
            [m_PageHeader removeFromSuperview];
            m_PageHeader = nil;
        }
        return;
    }
    if( m_PageHeader == nil ) {
        m_PageHeader = [[NCSettingsPageHeaderView alloc] initWithFrame:NSZeroRect];
        [m_Stack insertArrangedSubview:m_PageHeader atIndex:0];
        [m_PageHeader.widthAnchor constraintEqualToAnchor:m_Stack.widthAnchor].active = true;
        [m_Stack setCustomSpacing:kPageHeaderToContentSpacing afterView:m_PageHeader];
    }
    [m_PageHeader setTitle:_title subtitle:_subtitle];
}

- (void)addSectionWithTitle:(nullable NSString *)_title card:(NCSettingsCard *)_card footer:(nullable NSString *)_footer
{
    const bool has_existing_content = m_Stack.arrangedSubviews.count > (m_PageHeader != nil ? 1U : 0U);
    if( _title.length > 0 ) {
        NSView *const header_wrap = [[NSView alloc] initWithFrame:NSZeroRect];
        header_wrap.translatesAutoresizingMaskIntoConstraints = false;
        NCSettingsSectionHeader *const header = [NCSettingsSectionHeader headerWithTitle:_title];
        [header_wrap addSubview:header];
        [NSLayoutConstraint activateConstraints:@[
            [header.leadingAnchor constraintEqualToAnchor:header_wrap.leadingAnchor
                                                 constant:kSectionHeaderLeadingInset],
            [header.trailingAnchor constraintLessThanOrEqualToAnchor:header_wrap.trailingAnchor],
            [header.topAnchor constraintEqualToAnchor:header_wrap.topAnchor],
            [header.bottomAnchor constraintEqualToAnchor:header_wrap.bottomAnchor],
        ]];
        [m_Stack addArrangedSubview:header_wrap];
        [header_wrap.widthAnchor constraintEqualToAnchor:m_Stack.widthAnchor].active = true;
        if( has_existing_content )
            [m_Stack setCustomSpacing:kSectionSpacing
                            afterView:m_Stack.arrangedSubviews[m_Stack.arrangedSubviews.count - 2]];
        [m_Stack setCustomSpacing:kHeaderToCardSpacing afterView:header_wrap];
    }
    else if( has_existing_content ) {
        [m_Stack setCustomSpacing:kSectionSpacing afterView:m_Stack.arrangedSubviews.lastObject];
    }

    [m_Cards addObject:_card];
    [m_Stack addArrangedSubview:_card];
    [_card.widthAnchor constraintEqualToAnchor:m_Stack.widthAnchor].active = true;

    if( _footer.length > 0 ) {
        NCSettingsCaptionLabel *const footer = [NCSettingsCaptionLabel captionWithText:_footer];
        [m_Footers addObject:footer];
        [m_Stack setCustomSpacing:kCardToFooterSpacing afterView:_card];
        [m_Stack addArrangedSubview:footer];
        [footer.widthAnchor constraintEqualToAnchor:m_Stack.widthAnchor constant:-8.].active = true;
    }
}

- (void)addFullWidthView:(NSView *)_view topSpacing:(CGFloat)_top_spacing
{
    if( m_Stack.arrangedSubviews.count > 0 && _top_spacing > 0. )
        [m_Stack setCustomSpacing:_top_spacing afterView:m_Stack.arrangedSubviews.lastObject];
    _view.translatesAutoresizingMaskIntoConstraints = false;
    [m_Stack addArrangedSubview:_view];
    [_view.widthAnchor constraintEqualToAnchor:m_Stack.widthAnchor].active = true;
}

- (void)setFlexibleHeightConstraint:(NSLayoutConstraint *)_constraint minimumHeight:(CGFloat)_min_height
{
    m_FlexibleConstraint = _constraint;
    m_FlexibleMinHeight = _min_height;
}

- (void)settingsLayoutForWidth:(CGFloat)_width minimumHeight:(CGFloat)_minimum_height
{
    const CGFloat safe_width = std::max<CGFloat>(360., std::floor(_width));
    const CGFloat safe_min_h = std::max<CGFloat>(200., std::floor(_minimum_height));
    m_LastWidth = safe_width;
    m_LastMinHeight = safe_min_h;

    const CGFloat content_width =
        std::max<CGFloat>(300., std::min(safe_width - (2. * kFormHorizontalInset), kMaxComfortableFormWidth));
    m_StackLeadingConstraint.constant = std::max<CGFloat>(0., std::floor((safe_width - content_width) * 0.5));
    m_StackWidthConstraint.constant = content_width;

    if( m_PageHeader != nil )
        [m_PageHeader updateWrapWidth:content_width];
    for( NCSettingsCard *card in m_Cards )
        [card updateWrapWidthsForCardWidth:content_width];
    for( NCSettingsCaptionLabel *footer in m_Footers )
        footer.preferredMaxLayoutWidth = std::max<CGFloat>(160., content_width - 8.);

    if( m_FlexibleConstraint != nil )
        m_FlexibleConstraint.constant = m_FlexibleMinHeight;

    [m_Stack layoutSubtreeIfNeeded];
    const CGFloat base_height = std::ceil(m_Stack.fittingSize.height + kFormTopInset + kFormBottomInset);

    if( m_FlexibleConstraint != nil && safe_min_h > base_height ) {
        m_FlexibleConstraint.constant = m_FlexibleMinHeight + (safe_min_h - base_height);
        [m_Stack layoutSubtreeIfNeeded];
    }

    const CGFloat final_height =
        std::max(safe_min_h, std::ceil(m_Stack.fittingSize.height + kFormTopInset + kFormBottomInset));
    if( !NSEqualSizes(self.frame.size, NSMakeSize(safe_width, final_height)) )
        self.frame = NSMakeRect(0., 0., safe_width, final_height);
    [self layoutSubtreeIfNeeded];
}

- (void)relayout
{
    [self settingsLayoutForWidth:m_LastWidth minimumHeight:m_LastMinHeight];
}

@end

@implementation NCSettingsTableScrollView {
    CGFloat m_CornerRadius;
}

@synthesize cornerRadius = m_CornerRadius;

- (instancetype)initWithDocumentView:(NSView *)_document_view
{
    self = [super initWithFrame:NSZeroRect];
    if( self ) {
        m_CornerRadius = kCardCornerRadius;
        self.translatesAutoresizingMaskIntoConstraints = false;
        self.borderType = NSNoBorder;
        self.drawsBackground = true;
        self.backgroundColor = NCSettingsPalette.cardBackground;
        self.scrollerStyle = NSScrollerStyleOverlay;
        self.hasVerticalScroller = true;
        self.hasHorizontalScroller = false;
        self.autohidesScrollers = true;
        self.documentView = _document_view;
        if( [_document_view isKindOfClass:NSTableView.class] ) {
            NSTableView *const tv = static_cast<NSTableView *>(_document_view);
            tv.gridColor = NCSettingsPalette.divider;
        }
        self.wantsLayer = true;
        [self updateAppearanceColors];
    }
    return self;
}

- (void)setScrollerStyle:(NSScrollerStyle) [[maybe_unused]] _scroller_style
{
    [super setScrollerStyle:NSScrollerStyleOverlay];
}

- (void)setCornerRadius:(CGFloat)_corner_radius
{
    m_CornerRadius = _corner_radius;
    [self updateAppearanceColors];
}

- (void)updateAppearanceColors
{
    self.backgroundColor = NCSettingsPalette.cardBackground;
    if( !self.layer )
        return;
    [self.effectiveAppearance performAsCurrentDrawingAppearance:^{
      self.layer.masksToBounds = true;
      self.layer.cornerRadius = self->m_CornerRadius;
      self.layer.borderWidth = 1.;
      self.layer.backgroundColor = NCSettingsPalette.cardBackground.CGColor;
      self.layer.borderColor = NCSettingsPalette.cardBorder.CGColor;
    }];
}

- (void)layout
{
    [super layout];
    [self updateAppearanceColors];
}

- (void)viewDidChangeEffectiveAppearance
{
    [super viewDidChangeEffectiveAppearance];
    [self updateAppearanceColors];
}

- (void)viewDidMoveToWindow
{
    [super viewDidMoveToWindow];
    [self updateAppearanceColors];
}

@end

@implementation NCSettingsResponsiveContainerView {
    NSView *m_Content;
    CGFloat m_MinWidth;
    CGFloat m_MinHeight;
    NSEdgeInsets m_Insets;
}

- (instancetype)initWithContentView:(NSView *)_content
                       minimumWidth:(CGFloat)_min_width
                      minimumHeight:(CGFloat)_min_height
                             insets:(NSEdgeInsets)_insets
{
    self = [super initWithFrame:NSMakeRect(0., 0., _min_width, _min_height)];
    if( self ) {
        m_Content = _content;
        m_MinWidth = _min_width;
        m_MinHeight = _min_height;
        m_Insets = _insets;
        m_Content.translatesAutoresizingMaskIntoConstraints = false;
        [self addSubview:m_Content];
        [NSLayoutConstraint activateConstraints:@[
            [m_Content.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:_insets.left],
            [m_Content.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-_insets.right],
            [m_Content.topAnchor constraintEqualToAnchor:self.topAnchor constant:_insets.top],
            [m_Content.bottomAnchor constraintEqualToAnchor:self.bottomAnchor constant:-_insets.bottom],
        ]];
    }
    return self;
}

- (BOOL)isFlipped
{
    return true;
}

- (void)settingsLayoutForWidth:(CGFloat)_width minimumHeight:(CGFloat)_minimum_height
{
    const CGFloat w = std::max(m_MinWidth, std::floor(_width));
    const CGFloat h = std::max(m_MinHeight, std::floor(_minimum_height));
    if( !NSEqualSizes(self.frame.size, NSMakeSize(w, h)) )
        self.frame = NSMakeRect(0., 0., w, h);
    [self layoutSubtreeIfNeeded];
}

@end

BOOL NCSettingsConfirmDestructive(NSString *_message, NSString *_Nullable _informative)
{
    NCAlert *const alert = [[NCAlert alloc] init];
    alert.messageText = _message ?: @"";
    if( _informative.length > 0 )
        alert.informativeText = _informative;
    [alert addButtonWithTitle:NSLocalizedStringFromTable(@"OK", @"Preferences", "")];
    [alert addButtonWithTitle:NSLocalizedStringFromTable(@"Cancel", @"Preferences", "")];
    [alert.buttons objectAtIndex:0].keyEquivalent = @"";
    return [alert runModal] == NSAlertFirstButtonReturn;
}
