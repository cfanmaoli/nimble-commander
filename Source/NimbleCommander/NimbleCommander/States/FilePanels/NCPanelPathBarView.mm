// Copyright (C) 2016-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#import "NCPanelPathBarView.h"
#import "NCPanelBreadcrumbsView.h"

static const CGFloat kNCPanelPathBarFullPathHorizontalInset = 6.;
static const CGFloat kNCPathScrollFallbackLinePixels = 16.;

@interface NCPathActiveLayoutManager : NSLayoutManager
@end

@implementation NCPathActiveLayoutManager
- (BOOL)layoutManagerOwnsFirstResponderInWindow:(NSWindow *)window
{
    (void)window;
    return true;
}
@end

// Reports losing the first responder status, see NCPanelPathBarView.onFullPathTextResigned.
@interface NCPathTextView : NSTextView
@property(nonatomic, copy, nullable) void (^onResign)();
@end

@interface NCPanelPathBarView ()
@property(nonatomic, readonly) uint64_t selectionSession;
@end

@implementation NCPathTextView
@synthesize onResign;
- (BOOL)resignFirstResponder
{
    const BOOL resigned = [super resignFirstResponder];
    if( resigned && self.onResign )
        self.onResign(); // only records the session; the teardown happens after the responder change
    return resigned;
}
@end

@interface NCPathScrollView : NSScrollView
@end

@implementation NCPathScrollView

- (void)scrollWheel:(NSEvent *)event
{
    CGFloat hDelta;
    if( event.hasPreciseScrollingDeltas ) {
        const CGFloat dx = event.scrollingDeltaX;
        const CGFloat dy = event.scrollingDeltaY;
        hDelta = (fabs(dx) >= fabs(dy)) ? dx : dy;
    }
    else {
        const CGFloat lineStep =
            (self.horizontalLineScroll > 0.) ? self.horizontalLineScroll : kNCPathScrollFallbackLinePixels;
        hDelta = event.deltaY * lineStep;
    }

    if( hDelta == 0.0 )
        return;

    NSClipView *const clip = self.contentView;
    NSPoint origin = clip.bounds.origin;
    const CGFloat maxX = MAX(0.0, NSWidth(self.documentView.bounds) - NSWidth(clip.bounds));
    origin.x = MAX(0.0, MIN(origin.x - hDelta, maxX));
    [clip scrollToPoint:origin];
    [self reflectScrolledClipView:clip];
}

@end

@implementation NCPanelPathBarView {
    NCPanelBreadcrumbsView *m_Breadcrumbs;
    NCPathScrollView *m_PathScrollView;
    NSTextView *m_PathTextView;
    NSView *m_EditContainer;
    NSTextField *m_EditTextField;
    NSTextField *m_EditErrorLabel;
    NSButton *m_EditCancelButton;
    NSString *m_LastEditErrorMessage;
    bool m_PathEditingActive;
    uint64_t m_EditViewSession;
    NSDictionary<NSAttributedStringKey, id> *m_DefaultSelectedTextAttributes;
    uint64_t m_SelectionSession; // bumped on every entry into the full-path selection
    NSColor *m_DefaultInsertionPointColor;
}

@synthesize breadcrumbsView = m_Breadcrumbs;
@synthesize pathTextView = m_PathTextView;
@synthesize editTextField = m_EditTextField;
@synthesize editCancelButton = m_EditCancelButton;
@synthesize editErrorLabel = m_EditErrorLabel;
@synthesize fullPathSelectionActive = _fullPathSelectionActive;
@synthesize pathEditingActive = m_PathEditingActive;
@synthesize lastEditErrorMessage = m_LastEditErrorMessage;
@synthesize onCancelFullPathSelection = _onCancelFullPathSelection;
@synthesize onFullPathTextResigned = _onFullPathTextResigned;
@synthesize onCommitPathEdit = _onCommitPathEdit;
@synthesize onCancelPathEdit = _onCancelPathEdit;
@synthesize selectionSession = m_SelectionSession;

- (instancetype)initWithFrame:(NSRect)frameRect
{
    self = [super initWithFrame:frameRect];
    if( self ) {
        self.clipsToBounds = YES;

        m_Breadcrumbs = [[NCPanelBreadcrumbsView alloc] initWithFrame:NSZeroRect];
        m_Breadcrumbs.translatesAutoresizingMaskIntoConstraints = NO;
        [self addSubview:m_Breadcrumbs];

        self.fullPathSelectionActive = false;
        m_PathEditingActive = false;

        [NSLayoutConstraint activateConstraints:@[
            [m_Breadcrumbs.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
            [m_Breadcrumbs.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
            [m_Breadcrumbs.topAnchor constraintEqualToAnchor:self.topAnchor],
            [m_Breadcrumbs.bottomAnchor constraintEqualToAnchor:self.bottomAnchor],
        ]];
    }
    return self;
}

- (void)ensureFullPathSelectionViews
{
    if( m_PathScrollView != nil )
        return;

    m_PathScrollView = [[NCPathScrollView alloc] initWithFrame:NSZeroRect];
    m_PathScrollView.translatesAutoresizingMaskIntoConstraints = NO;
    m_PathScrollView.hasHorizontalScroller = NO;
    m_PathScrollView.hasVerticalScroller = NO;
    m_PathScrollView.autohidesScrollers = NO;
    m_PathScrollView.borderType = NSNoBorder;
    m_PathScrollView.drawsBackground = NO;
    m_PathScrollView.hidden = YES;
    [self addSubview:m_PathScrollView];

    NCPathTextView *const path_text_view = [[NCPathTextView alloc] initWithFrame:NSZeroRect];
    m_PathTextView = path_text_view;
    m_PathTextView.editable = NO;
    m_PathTextView.selectable = YES;
    m_PathTextView.richText = NO;
    m_PathTextView.drawsBackground = NO;
    m_PathTextView.focusRingType = NSFocusRingTypeNone;
    m_PathTextView.textContainer.widthTracksTextView = NO;
    m_PathTextView.textContainer.containerSize = NSMakeSize(CGFLOAT_MAX, CGFLOAT_MAX);
    m_PathTextView.textContainer.lineFragmentPadding = 0.0;
    [m_PathTextView.textContainer replaceLayoutManager:[[NCPathActiveLayoutManager alloc] init]];
    m_PathTextView.horizontallyResizable = YES;
    m_PathTextView.verticallyResizable = NO;
    m_PathTextView.autoresizingMask = NSViewNotSizable;
    m_PathTextView.delegate = self;
    m_DefaultSelectedTextAttributes = m_PathTextView.selectedTextAttributes;
    m_DefaultInsertionPointColor = m_PathTextView.insertionPointColor;
    __weak NCPanelPathBarView *weak_self = self;
    path_text_view.onResign = ^{
      NCPanelPathBarView *const me = weak_self;
      if( !me || !me.fullPathSelectionActive )
          return;
      // Runs asynchronously: act only if this is still the same selection session and the text really is no
      // longer focused, so that a late notification can't close a selection that was opened again meanwhile.
      const uint64_t session = me.selectionSession;
      dispatch_async(dispatch_get_main_queue(), ^{
        NCPanelPathBarView *const view = weak_self;
        if( view && view.fullPathSelectionActive && view.selectionSession == session &&
            view.window.firstResponder != view->m_PathTextView && view.onFullPathTextResigned )
            view.onFullPathTextResigned();
      });
    };
    m_PathTextView.alignment = NSTextAlignmentCenter;
    m_PathScrollView.documentView = m_PathTextView;
    m_PathScrollView.horizontalLineScroll =
        [m_PathTextView.layoutManager defaultLineHeightForFont:[NSFont systemFontOfSize:13.]];

    [NSLayoutConstraint activateConstraints:@[
        [m_PathScrollView.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
        [m_PathScrollView.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
        [m_PathScrollView.topAnchor constraintEqualToAnchor:self.topAnchor],
        [m_PathScrollView.bottomAnchor constraintEqualToAnchor:self.bottomAnchor],
    ]];
}

- (void)ensurePathEditViews
{
    if( m_EditContainer != nil )
        return;

    m_EditContainer = [[NSView alloc] initWithFrame:NSZeroRect];
    m_EditContainer.translatesAutoresizingMaskIntoConstraints = NO;
    m_EditContainer.wantsLayer = YES;
    m_EditContainer.layer.cornerRadius = 4.0;
    m_EditContainer.layer.borderWidth = 1.0;
    m_EditContainer.hidden = YES;

    m_EditTextField = [[NSTextField alloc] initWithFrame:NSZeroRect];
    m_EditTextField.translatesAutoresizingMaskIntoConstraints = NO;
    m_EditTextField.bordered = NO;
    m_EditTextField.bezeled = NO;
    m_EditTextField.drawsBackground = NO;
    m_EditTextField.editable = YES;
    m_EditTextField.selectable = YES;
    m_EditTextField.focusRingType = NSFocusRingTypeNone;
    m_EditTextField.alignment = NSTextAlignmentLeft;
    m_EditTextField.maximumNumberOfLines = 1;
    m_EditTextField.lineBreakMode = NSLineBreakByTruncatingHead;
    m_EditTextField.cell.wraps = NO;
    m_EditTextField.cell.scrollable = YES;
    m_EditTextField.delegate = self;
    [m_EditTextField setContentHuggingPriority:NSLayoutPriorityDefaultLow
                                forOrientation:NSLayoutConstraintOrientationHorizontal];
    [m_EditTextField setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow
                                              forOrientation:NSLayoutConstraintOrientationHorizontal];

    m_EditErrorLabel = [NSTextField labelWithString:@""];
    m_EditErrorLabel.translatesAutoresizingMaskIntoConstraints = NO;
    m_EditErrorLabel.font = [NSFont systemFontOfSize:10.5 weight:NSFontWeightMedium];
    m_EditErrorLabel.textColor = NSColor.systemRedColor;
    m_EditErrorLabel.maximumNumberOfLines = 1;
    m_EditErrorLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    m_EditErrorLabel.hidden = YES;
    [m_EditErrorLabel setContentHuggingPriority:NSLayoutPriorityRequired
                                 forOrientation:NSLayoutConstraintOrientationHorizontal];
    [m_EditErrorLabel setContentCompressionResistancePriority:NSLayoutPriorityDefaultHigh
                                               forOrientation:NSLayoutConstraintOrientationHorizontal];

    m_EditCancelButton = [[NSButton alloc] initWithFrame:NSZeroRect];
    m_EditCancelButton.translatesAutoresizingMaskIntoConstraints = NO;
    m_EditCancelButton.image = [NSImage imageWithSystemSymbolName:@"xmark.circle.fill"
                                         accessibilityDescription:NSLocalizedString(@"Cancel", "")];
    m_EditCancelButton.imageScaling = NSImageScaleProportionallyDown;
    m_EditCancelButton.bordered = NO;
    m_EditCancelButton.refusesFirstResponder = YES;
    m_EditCancelButton.toolTip = NSLocalizedString(@"Cancel", "");
    m_EditCancelButton.target = self;
    m_EditCancelButton.action = @selector(onEditCancelClicked:);

    [m_EditContainer addSubview:m_EditTextField];
    [m_EditContainer addSubview:m_EditErrorLabel];
    [m_EditContainer addSubview:m_EditCancelButton];
    [self addSubview:m_EditContainer];

    [NSLayoutConstraint activateConstraints:@[
        [m_EditContainer.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:2.0],
        [m_EditContainer.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-2.0],
        [m_EditContainer.topAnchor constraintEqualToAnchor:self.topAnchor constant:1.0],
        [m_EditContainer.bottomAnchor constraintEqualToAnchor:self.bottomAnchor constant:-1.0],

        [m_EditTextField.leadingAnchor constraintEqualToAnchor:m_EditContainer.leadingAnchor constant:6.0],
        [m_EditTextField.centerYAnchor constraintEqualToAnchor:m_EditContainer.centerYAnchor],

        [m_EditErrorLabel.leadingAnchor constraintEqualToAnchor:m_EditTextField.trailingAnchor constant:6.0],
        [m_EditErrorLabel.centerYAnchor constraintEqualToAnchor:m_EditContainer.centerYAnchor],
        [m_EditErrorLabel.widthAnchor constraintLessThanOrEqualToConstant:160.0],

        [m_EditCancelButton.leadingAnchor constraintEqualToAnchor:m_EditErrorLabel.trailingAnchor constant:4.0],
        [m_EditCancelButton.trailingAnchor constraintEqualToAnchor:m_EditContainer.trailingAnchor constant:-4.0],
        [m_EditCancelButton.centerYAnchor constraintEqualToAnchor:m_EditContainer.centerYAnchor],
        [m_EditCancelButton.widthAnchor constraintEqualToConstant:15.0],
        [m_EditCancelButton.heightAnchor constraintEqualToConstant:15.0],
    ]];
    [self updateEditBorderColors];
}

- (NSTextView *)pathTextView
{
    [self ensureFullPathSelectionViews];
    return m_PathTextView;
}

- (NSTextField *)editTextField
{
    [self ensurePathEditViews];
    return m_EditTextField;
}

- (NSButton *)editCancelButton
{
    [self ensurePathEditViews];
    return m_EditCancelButton;
}

- (NSTextField *)editErrorLabel
{
    [self ensurePathEditViews];
    return m_EditErrorLabel;
}

- (void)syncPathTextViewVerticalAlignmentWithFont:(NSFont *)font
{
    [self ensureFullPathSelectionViews];
    NSFont *const f = font ?: [NSFont systemFontOfSize:13.];
    const CGFloat lineH = [m_PathTextView.layoutManager defaultLineHeightForFont:f];
    const CGFloat viewH = NSHeight(m_PathScrollView.contentView.bounds);
    const CGFloat insetY = (viewH > lineH) ? floor((viewH - lineH) * 0.5) : 0.0;
    m_PathTextView.textContainerInset = NSMakeSize(kNCPanelPathBarFullPathHorizontalInset, insetY);
    if( lineH > 0. )
        m_PathScrollView.horizontalLineScroll = lineH;
    [self resizeTextViewToContent];
}

/// Horizontal scroll so the document’s trailing edge aligns with the clip (same idea as breadcrumbs:
/// `rebuildLayout` drops leading segments and keeps the path tail visible).
- (void)scrollFullPathClipToTrailingEdge
{
    if( m_PathScrollView == nil )
        return;
    NSClipView *const clip = m_PathScrollView.contentView;
    NSView *const doc = m_PathScrollView.documentView;
    if( doc == nil )
        return;
    const CGFloat docW = NSWidth(doc.bounds);
    const CGFloat clipW = NSWidth(clip.bounds);
    const CGFloat maxX = MAX(0., docW - clipW);
    NSPoint origin = clip.bounds.origin;
    origin.x = maxX;
    [clip scrollToPoint:origin];
    [m_PathScrollView reflectScrolledClipView:clip];
}

/// Pure layout: sizes the text container and document view to match the current clip and content,
/// but does NOT touch the scroll position. Trailing-edge alignment is owned exclusively by
/// `enterFullPathSelectionWithString:` so re-layouts (window resize, theme change) do not stomp on the
/// user's manual scroll position.
- (void)resizeTextViewToContent
{
    if( m_PathTextView == nil || m_PathScrollView == nil )
        return;
    const CGFloat clipH = NSHeight(m_PathScrollView.contentView.bounds);
    const CGFloat clipW = NSWidth(m_PathScrollView.contentView.bounds);
    const CGFloat insetW = m_PathTextView.textContainerInset.width;
    const CGFloat insetH = m_PathTextView.textContainerInset.height;
    const CGFloat innerW = MAX(1., clipW - (2. * insetW));

    // Pass 1: probe natural text width with an unconstrained container.
    m_PathTextView.textContainer.containerSize = NSMakeSize(CGFLOAT_MAX, CGFLOAT_MAX);
    [m_PathTextView.layoutManager ensureLayoutForTextContainer:m_PathTextView.textContainer];
    const NSRect usedNatural = [m_PathTextView.layoutManager usedRectForTextContainer:m_PathTextView.textContainer];
    const CGFloat textW = ceil(usedNatural.size.width);

    // Pass 2: lock container to max(visibleInner, naturalWidth) so center alignment has room to
    // center for short paths and the document still grows for long ones.
    const CGFloat containerW = MAX(innerW, textW);
    m_PathTextView.textContainer.containerSize = NSMakeSize(containerW, CGFLOAT_MAX);
    [m_PathTextView.layoutManager ensureLayoutForTextContainer:m_PathTextView.textContainer];
    const NSRect used = [m_PathTextView.layoutManager usedRectForTextContainer:m_PathTextView.textContainer];

    const CGFloat contentW = MAX(clipW, containerW + (2. * insetW));
    const CGFloat contentH = MAX(clipH, ceil(used.size.height) + (insetH * 2.0));
    m_PathTextView.frame = NSMakeRect(0.0, 0.0, contentW, contentH);
}

- (void)layout
{
    [super layout];
    if( self.fullPathSelectionActive )
        [self resizeTextViewToContent];
}

- (void)enterFullPathSelectionWithString:(NSString *)path font:(NSFont *)font textColor:(NSColor *)textColor
{
    [self ensureFullPathSelectionViews];
    [self layoutSubtreeIfNeeded];
    NSFont *const f = font ?: [NSFont systemFontOfSize:13.];
    NSColor *const c = textColor ?: NSColor.textColor;

    m_PathTextView.font = f;
    m_PathTextView.textColor = c;
    m_PathTextView.string = path ?: @"";

    ++m_SelectionSession;
    m_Breadcrumbs.hidden = YES;
    m_PathScrollView.hidden = NO;
    self.fullPathSelectionActive = true;
    [self syncPathTextViewVerticalAlignmentWithFont:f];

    [self.window makeFirstResponder:m_PathTextView];
    [m_PathTextView selectAll:nil];
    // selectAll: scrolls the text view to the start of its selection (i.e. the leading edge);
    // realign to the trailing edge so the actual current directory tail stays visible for long paths.
    [self scrollFullPathClipToTrailingEdge];

    // Start from the defaults each time: a previous theme may have overridden them below.
    m_PathTextView.selectedTextAttributes = m_DefaultSelectedTextAttributes;
    m_PathTextView.insertionPointColor = m_DefaultInsertionPointColor;
    if( c.type == NSColorTypeComponentBased ) {
        NSColor *const rgb = [c colorUsingColorSpace:NSColorSpace.sRGBColorSpace];
        if( rgb != nil ) {
            CGFloat r = 0.;
            CGFloat g = 0.;
            CGFloat b = 0.;
            CGFloat a = 0.;
            [rgb getRed:&r green:&g blue:&b alpha:&a];
            if( (0.299 * r) + (0.587 * g) + (0.114 * b) > 0.85 ) {
                m_PathTextView.selectedTextAttributes = @{
                    NSBackgroundColorAttributeName: NSColor.textBackgroundColor,
                    NSForegroundColorAttributeName: NSColor.controlTextColor,
                };
                m_PathTextView.insertionPointColor = c;
            }
        }
    }
}

- (void)exitFullPathSelection
{
    // Cleared first, so that the resign caused by hiding the text view is not reported as a focus loss.
    self.fullPathSelectionActive = false;
    if( m_PathScrollView != nil )
        m_PathScrollView.hidden = YES;
    if( !m_PathEditingActive )
        m_Breadcrumbs.hidden = NO;
}

- (void)updateEditBorderColors
{
    if( m_EditContainer == nil )
        return;
    const bool has_error = m_LastEditErrorMessage.length > 0;
    [self.effectiveAppearance performAsCurrentDrawingAppearance:^{
      m_EditContainer.layer.backgroundColor = [NSColor.textBackgroundColor colorWithAlphaComponent:0.92].CGColor;
      NSColor *const border =
          has_error ? NSColor.systemRedColor : [NSColor.controlAccentColor colorWithAlphaComponent:0.75];
      m_EditContainer.layer.borderColor = border.CGColor;
    }];
}

- (void)viewDidChangeEffectiveAppearance
{
    [super viewDidChangeEffectiveAppearance];
    [self updateEditBorderColors];
}

- (void)applyEditThemeFont:(NSFont *)font textColor:(NSColor *) [[maybe_unused]] textColor
{
    [self ensurePathEditViews];
    m_EditTextField.font = font ?: [NSFont systemFontOfSize:13.];
    m_EditTextField.textColor = NSColor.textColor;
    m_EditCancelButton.contentTintColor = NSColor.secondaryLabelColor;
    [self updateEditBorderColors];
}

- (void)enterPathEditingWithString:(NSString *)path font:(NSFont *)font textColor:(NSColor *)textColor
{
    [self ensurePathEditViews];
    ++m_EditViewSession;
    m_PathEditingActive = true;
    self.fullPathSelectionActive = false;
    m_Breadcrumbs.hidden = YES;
    if( m_PathScrollView != nil )
        m_PathScrollView.hidden = YES;
    m_EditContainer.hidden = NO;
    [self clearPathEditError];
    m_EditTextField.stringValue = path ?: @"";
    [self applyEditThemeFont:font textColor:textColor];
    [self layoutSubtreeIfNeeded];

    if( [self.window makeFirstResponder:m_EditTextField] ) {
        if( NSText *const editor = m_EditTextField.currentEditor )
            [editor selectAll:nil];
    }
}

- (void)exitPathEditing
{
    ++m_EditViewSession;
    m_PathEditingActive = false;
    [self clearPathEditError];
    if( m_EditContainer != nil )
        m_EditContainer.hidden = YES;
    if( !self.fullPathSelectionActive )
        m_Breadcrumbs.hidden = NO;
}

- (void)showPathEditError:(NSString *)message
{
    [self ensurePathEditViews];
    m_LastEditErrorMessage = [message copy];
    m_EditErrorLabel.stringValue = m_LastEditErrorMessage ?: @"";
    m_EditErrorLabel.hidden = (m_LastEditErrorMessage.length == 0);
    [self updateEditBorderColors];
}

- (void)clearPathEditError
{
    m_LastEditErrorMessage = nil;
    if( m_EditErrorLabel != nil ) {
        m_EditErrorLabel.stringValue = @"";
        m_EditErrorLabel.hidden = YES;
    }
    [self updateEditBorderColors];
}

- (void)onEditCancelClicked:(id) [[maybe_unused]] _sender
{
    if( self.onCancelPathEdit )
        self.onCancelPathEdit(true);
}

- (void)controlTextDidChange:(NSNotification *)_obj
{
    if( _obj.object == m_EditTextField && m_LastEditErrorMessage.length > 0 )
        [self clearPathEditError];
}

- (void)controlTextDidEndEditing:(NSNotification *)_obj
{
    if( _obj.object != m_EditTextField || !m_PathEditingActive )
        return;
    const uint64_t session = m_EditViewSession;
    __weak NCPanelPathBarView *weak_self = self;
    dispatch_async(dispatch_get_main_queue(), ^{
      NCPanelPathBarView *const me = weak_self;
      if( me == nil || !me->m_PathEditingActive || me->m_EditViewSession != session )
          return;
      NSResponder *const fr = me.window.firstResponder;
      if( fr == me->m_EditTextField || fr == me->m_EditTextField.currentEditor )
          return;
      if( me.onCancelPathEdit )
          me.onCancelPathEdit(false);
    });
}

- (BOOL)control:(NSControl *)_control textView:(NSTextView *)_textView doCommandBySelector:(SEL)_commandSelector
{
    if( _control != m_EditTextField )
        return NO;
    if( [_textView hasMarkedText] )
        return NO;
    if( _commandSelector == @selector(insertNewline:) ) {
        if( self.onCommitPathEdit )
            self.onCommitPathEdit(m_EditTextField.stringValue ?: @"");
        return YES;
    }
    if( _commandSelector == @selector(cancelOperation:) ) {
        if( self.onCancelPathEdit )
            self.onCancelPathEdit(true);
        return YES;
    }
    return NO;
}

- (BOOL)textView:(NSTextView *)textView doCommandBySelector:(SEL)commandSelector
{
    bool handled = false;
    if( textView == m_PathTextView &&
        (commandSelector == @selector(cancelOperation:) || commandSelector == @selector(insertNewline:)) ) {
        if( self.onCancelFullPathSelection )
            self.onCancelFullPathSelection();
        handled = true;
    }
    return handled;
}

@end
