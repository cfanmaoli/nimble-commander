// Copyright (C) 2024-2025 Michael Kazakov. Subject to GNU General Public License version 3.
#include "ViewerSearchView.h"
#include "Internal.h"

@implementation NCViewerSearchView {
    NSSearchField *m_SearchField;
    NSProgressIndicator *m_SearchProgressIndicator;
    NSTextField *m_StatusLabel;
    NSButton *m_RegexButton;
    NSButton *m_PreviousButton;
    NSButton *m_NextButton;
    NSButton *m_CloseButton;
    NSColor *m_BorderColor;
    NSVisualEffectView *m_Background;
    std::function<void()> m_OnClose;
}

@synthesize onClose = m_OnClose;

- (instancetype)initWithFrame:(NSRect)_frame
{
    using namespace nc::viewer;
    self = [super initWithFrame:_frame];
    if( self ) {
        m_BorderColor = NSColor.separatorColor;

        m_SearchField = [[NSSearchField alloc] initWithFrame:NSRect()];
        m_SearchField.translatesAutoresizingMaskIntoConstraints = false;
        [self addSubview:m_SearchField];

        m_SearchProgressIndicator = [[NSProgressIndicator alloc] initWithFrame:NSRect()];
        m_SearchProgressIndicator.translatesAutoresizingMaskIntoConstraints = false;
        m_SearchProgressIndicator.style = NSProgressIndicatorStyleSpinning;
        m_SearchProgressIndicator.controlSize = NSControlSizeSmall;
        m_SearchProgressIndicator.indeterminate = true;
        m_SearchProgressIndicator.displayedWhenStopped = false;
        [self addSubview:m_SearchProgressIndicator];

        m_StatusLabel = [NSTextField labelWithString:@""];
        m_StatusLabel.translatesAutoresizingMaskIntoConstraints = false;
        m_StatusLabel.font = [NSFont monospacedDigitSystemFontOfSize:NSFont.smallSystemFontSize
                                                              weight:NSFontWeightRegular];
        m_StatusLabel.textColor = NSColor.secondaryLabelColor;
        m_StatusLabel.alignment = NSTextAlignmentRight;
        m_StatusLabel.lineBreakMode = NSLineBreakByTruncatingTail;
        [m_StatusLabel setContentHuggingPriority:NSLayoutPriorityRequired
                                  forOrientation:NSLayoutConstraintOrientationHorizontal];
        [m_StatusLabel setContentCompressionResistancePriority:NSLayoutPriorityDefaultHigh
                                                forOrientation:NSLayoutConstraintOrientationHorizontal];
        [self addSubview:m_StatusLabel];

        m_RegexButton = [[NSButton alloc] initWithFrame:NSRect()];
        m_RegexButton.translatesAutoresizingMaskIntoConstraints = false;
        m_RegexButton.title = @".*";
        m_RegexButton.font = [NSFont monospacedSystemFontOfSize:11. weight:NSFontWeightMedium];
        m_RegexButton.bezelStyle = NSBezelStyleInline;
        m_RegexButton.buttonType = NSButtonTypePushOnPushOff;
        m_RegexButton.controlSize = NSControlSizeSmall;
        [self addSubview:m_RegexButton];

        auto make_nav_button = ^(NSString *symbol_name, NSString *fallback_title) {
          NSButton *const btn = [[NSButton alloc] initWithFrame:NSRect()];
          btn.translatesAutoresizingMaskIntoConstraints = false;
          NSImage *const img = [NSImage imageWithSystemSymbolName:symbol_name accessibilityDescription:fallback_title];
          if( img != nil ) {
              NSImageSymbolConfiguration *const cfg =
                  [NSImageSymbolConfiguration configurationWithPointSize:11. weight:NSFontWeightMedium];
              btn.image = [img imageWithSymbolConfiguration:cfg];
              btn.imagePosition = NSImageOnly;
          }
          else {
              btn.title = fallback_title;
          }
          btn.bordered = false;
          btn.bezelStyle = NSBezelStyleToolbar;
          btn.buttonType = NSButtonTypeMomentaryPushIn;
          [self addSubview:btn];
          return btn;
        };

        m_PreviousButton = make_nav_button(@"chevron.up", @"‹");
        m_NextButton = make_nav_button(@"chevron.down", @"›");

        m_CloseButton = [[NSButton alloc] initWithFrame:NSRect()];
        if( NSImage *const sym = [NSImage imageWithSystemSymbolName:@"xmark" accessibilityDescription:@"Close"] ) {
            NSImageSymbolConfiguration *const cfg =
                [NSImageSymbolConfiguration configurationWithPointSize:11. weight:NSFontWeightMedium];
            m_CloseButton.image = [sym imageWithSymbolConfiguration:cfg];
        }
        else {
            m_CloseButton.image = [Bundle() imageForResource:@"xmark"];
            [m_CloseButton.image setTemplate:true];
        }
        m_CloseButton.imagePosition = NSImageOnly;
        m_CloseButton.imageScaling = NSImageScaleNone;
        m_CloseButton.translatesAutoresizingMaskIntoConstraints = false;
        m_CloseButton.bordered = false;
        m_CloseButton.bezelStyle = NSBezelStyleToolbar;
        m_CloseButton.buttonType = NSButtonTypeMomentaryPushIn;
        m_CloseButton.target = self;
        m_CloseButton.action = @selector(onClose:);
        [self addSubview:m_CloseButton];

        m_Background = [[NSVisualEffectView alloc] initWithFrame:NSRect()];
        m_Background.translatesAutoresizingMaskIntoConstraints = false;
        m_Background.wantsLayer = true;
        m_Background.blendingMode = NSVisualEffectBlendingModeWithinWindow;
        m_Background.material = NSVisualEffectMaterialSheet;
        m_Background.state = NSVisualEffectStateFollowsWindowActiveState;
        m_Background.layer.cornerRadius = 8.;
        m_Background.layer.borderColor = m_BorderColor.CGColor;
        m_Background.layer.borderWidth = 1;
        [self addSubview:m_Background positioned:NSWindowBelow relativeTo:self.subviews.firstObject];

        [NSLayoutConstraint activateConstraints:@[
            [m_Background.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
            [m_Background.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
            [m_Background.topAnchor constraintEqualToAnchor:self.topAnchor],
            [m_Background.bottomAnchor constraintEqualToAnchor:self.bottomAnchor],

            [self.heightAnchor constraintEqualToConstant:40.],

            [m_SearchProgressIndicator.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:10.],
            [m_SearchProgressIndicator.widthAnchor constraintEqualToConstant:16.],
            [m_SearchProgressIndicator.heightAnchor constraintEqualToConstant:16.],
            [m_SearchProgressIndicator.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],

            [m_SearchField.leadingAnchor constraintEqualToAnchor:m_SearchProgressIndicator.trailingAnchor constant:6.],
            [m_SearchField.widthAnchor constraintGreaterThanOrEqualToConstant:160.],
            [m_SearchField.heightAnchor constraintEqualToConstant:22.],
            [m_SearchField.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],

            [m_StatusLabel.leadingAnchor constraintEqualToAnchor:m_SearchField.trailingAnchor constant:6.],
            [m_StatusLabel.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],

            [m_RegexButton.leadingAnchor constraintEqualToAnchor:m_StatusLabel.trailingAnchor constant:6.],
            [m_RegexButton.widthAnchor constraintEqualToConstant:26.],
            [m_RegexButton.heightAnchor constraintEqualToConstant:20.],
            [m_RegexButton.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],

            [m_PreviousButton.leadingAnchor constraintEqualToAnchor:m_RegexButton.trailingAnchor constant:4.],
            [m_PreviousButton.widthAnchor constraintEqualToConstant:20.],
            [m_PreviousButton.heightAnchor constraintEqualToConstant:20.],
            [m_PreviousButton.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],

            [m_NextButton.leadingAnchor constraintEqualToAnchor:m_PreviousButton.trailingAnchor constant:2.],
            [m_NextButton.widthAnchor constraintEqualToConstant:20.],
            [m_NextButton.heightAnchor constraintEqualToConstant:20.],
            [m_NextButton.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],

            [m_CloseButton.leadingAnchor constraintEqualToAnchor:m_NextButton.trailingAnchor constant:6.],
            [m_CloseButton.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-10.],
            [m_CloseButton.widthAnchor constraintEqualToConstant:16.],
            [m_CloseButton.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
        ]];

        self.wantsLayer = YES;
        [self makeBackingLayer];

        NSShadow *shadow = [[NSShadow alloc] init];
        shadow.shadowOffset = NSMakeSize(0, -2);
        shadow.shadowBlurRadius = 6;
        shadow.shadowColor = [NSColor colorWithWhite:0.0 alpha:0.18];
        self.shadow = shadow;
    }
    return self;
}

- (NSSize)intrinsicContentSize
{
    return NSMakeSize(420., 40.);
}

- (void)viewDidChangeEffectiveAppearance
{
    [super viewDidChangeEffectiveAppearance];
    [self.effectiveAppearance performAsCurrentDrawingAppearance:^{
      m_Background.layer.borderColor = m_BorderColor.CGColor;
    }];
}

- (NSSearchField *)searchField
{
    return m_SearchField;
}

- (NSProgressIndicator *)progressIndicator
{
    return m_SearchProgressIndicator;
}

- (NSTextField *)statusLabel
{
    return m_StatusLabel;
}

- (NSButton *)regexButton
{
    return m_RegexButton;
}

- (NSButton *)previousButton
{
    return m_PreviousButton;
}

- (NSButton *)nextButton
{
    return m_NextButton;
}

- (NSButton *)closeButton
{
    return m_CloseButton;
}

- (void)onClose:(id) [[maybe_unused]] _sender
{
    self.hidden = true;
    if( m_OnClose )
        m_OnClose();
}

@end
