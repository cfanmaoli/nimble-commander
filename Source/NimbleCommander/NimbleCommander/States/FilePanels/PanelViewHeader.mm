// Copyright (C) 2016-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "PanelViewHeader.h"
#import "NCPanelPathBarController.h"
#include <Utility/Layout.h>
#include <Utility/ObjCpp.h>
#include <Utility/ColoredSeparatorLine.h>

using namespace nc::panel;

static NSString *SortLetter(data::SortMode _mode) noexcept;
static void ChangeButtonAttrString(NSButton *_button, NSColor *_new_color, NSFont *_font);
static void ChangeAttributedTitle(NSButton *_button, NSString *_new_text);
static bool IsDark(NSColor *_color);

@interface NCPanelViewHeader ()
@property(nonatomic) NSMenu *sortMenuPopup;
@end

@implementation NCPanelViewHeader {
    NSView *m_PathArea;
    NCPanelPathBarController *m_PathBarController;
    NSTextField *m_SearchTextField;
    NSTextField *m_SearchMatchesField;
    NSButton *m_SearchMagGlassButton;
    NSButton *m_SearchClearButton;

    ColoredSeparatorLine *m_SeparatorLine;
    NSColor *m_Background;
    NSTextField *m_IncompleteMark;
    NSLayoutConstraint *m_PathBarToAreaEnd;
    NSLayoutConstraint *m_PathBarToMark;
    bool m_Incomplete;
    NSString *m_SearchPrompt;
    NSButton *m_SortButton;
    NSProgressIndicator *m_BusyIndicator;
    data::SortMode m_SortMode;
    std::function<void(data::SortMode)> m_SortModeChangeCallback;
    std::function<void(NSString *_Nullable)> m_SearchRequestChangeCallback;
    uint64_t m_SearchDebounceGen;
    std::unique_ptr<nc::panel::HeaderTheme> m_Theme;
    bool m_Active;
}

@synthesize sortMode = m_SortMode;
@synthesize sortModeChangeCallback = m_SortModeChangeCallback;
@synthesize sortMenuPopup;

- (void)dealloc
{
    [m_PathBarController invalidate];
}

- (id)initWithFrame:(NSRect)frameRect theme:(std::unique_ptr<nc::panel::HeaderTheme>)_theme
{
    self = [super initWithFrame:frameRect];
    if( self ) {
        m_Theme = std::move(_theme);
        m_SearchPrompt = nil;
        m_Active = false;

        // Path bar lives in this container so the sort button and path strip share one H stack, the busy spinner
        // layers above the path, and search-prompt mode can hide the whole path slot via one binding.
        m_PathArea = [[NSView alloc] initWithFrame:NSRect()];
        m_PathArea.translatesAutoresizingMaskIntoConstraints = false;
        [self addSubview:m_PathArea];

        m_PathBarController = [[NCPanelPathBarController alloc] init];
        m_PathBarController.view.translatesAutoresizingMaskIntoConstraints = false;
        [m_PathArea addSubview:m_PathBarController.view];

        // Shown at the end of the path when the listing couldn't be read completely (see `incomplete`). It lives in
        // the path area, so it hides together with the path while quick search shows its prompt.
        m_IncompleteMark = [[NSTextField alloc] initWithFrame:NSRect()];
        m_IncompleteMark.translatesAutoresizingMaskIntoConstraints = false;
        m_IncompleteMark.stringValue = @"⚠";
        m_IncompleteMark.bordered = false;
        m_IncompleteMark.editable = false;
        m_IncompleteMark.selectable = false;
        m_IncompleteMark.drawsBackground = false;
        m_IncompleteMark.textColor = NSColor.systemOrangeColor;
        m_IncompleteMark.toolTip = NSLocalizedString(@"The directory listing is incomplete", "");
        m_IncompleteMark.hidden = true;
        [m_IncompleteMark setContentCompressionResistancePriority:NSLayoutPriorityDefaultHigh
                                                   forOrientation:NSLayoutConstraintOrientationHorizontal];
        [m_PathArea addSubview:m_IncompleteMark];

        // While the mark is shown the path bar ends before it instead of running underneath.
        m_PathBarToAreaEnd =
            [m_PathBarController.view.trailingAnchor constraintEqualToAnchor:m_PathArea.trailingAnchor];
        m_PathBarToMark =
            [m_PathBarController.view.trailingAnchor constraintEqualToAnchor:m_IncompleteMark.leadingAnchor
                                                                    constant:-2];
        [NSLayoutConstraint activateConstraints:@[
            [m_PathBarController.view.leadingAnchor constraintEqualToAnchor:m_PathArea.leadingAnchor],
            m_PathBarToAreaEnd,
            [m_PathBarController.view.topAnchor constraintEqualToAnchor:m_PathArea.topAnchor],
            [m_PathBarController.view.bottomAnchor constraintEqualToAnchor:m_PathArea.bottomAnchor],
            [m_IncompleteMark.trailingAnchor constraintEqualToAnchor:m_PathArea.trailingAnchor constant:-2],
            [m_IncompleteMark.centerYAnchor constraintEqualToAnchor:m_PathArea.centerYAnchor],
        ]];

        // NB! Don't use "single line mode" - it doesn't do what you expect.
        // https://stackoverflow.com/questions/36179012/nstextfield-non-system-font-content-clipped-when-usessinglelinemode-is-true

        m_SearchTextField = [[NSTextField alloc] initWithFrame:NSRect()];
        m_SearchTextField.stringValue = @"";
        m_SearchTextField.translatesAutoresizingMaskIntoConstraints = false;
        m_SearchTextField.bordered = false;
        m_SearchTextField.bezeled = false;
        m_SearchTextField.editable = true;
        m_SearchTextField.drawsBackground = false;
        m_SearchTextField.lineBreakMode = NSLineBreakByTruncatingHead;
        m_SearchTextField.maximumNumberOfLines = 1;
        m_SearchTextField.alignment = NSTextAlignmentCenter;
        m_SearchTextField.focusRingType = NSFocusRingTypeNone;
        m_SearchTextField.delegate = self;
        [self addSubview:m_SearchTextField];

        m_SearchMatchesField = [[NSTextField alloc] initWithFrame:NSRect()];
        m_SearchMatchesField.stringValue = @"";
        m_SearchMatchesField.translatesAutoresizingMaskIntoConstraints = false;
        m_SearchMatchesField.bordered = false;
        m_SearchMatchesField.editable = false;
        m_SearchMatchesField.drawsBackground = false;
        m_SearchMatchesField.lineBreakMode = NSLineBreakByTruncatingHead;
        m_SearchMatchesField.maximumNumberOfLines = 1;
        m_SearchMatchesField.alignment = NSTextAlignmentRight;
        [self addSubview:m_SearchMatchesField];

        m_SearchClearButton = [[NSButton alloc] initWithFrame:NSRect()];
        m_SearchClearButton.translatesAutoresizingMaskIntoConstraints = false;
        m_SearchClearButton.image = [NSImage imageWithSystemSymbolName:@"xmark.circle.fill"
                                              accessibilityDescription:nil];
        m_SearchClearButton.imageScaling = NSImageScaleProportionallyDown;
        m_SearchClearButton.refusesFirstResponder = true;
        m_SearchClearButton.bordered = false;
        m_SearchClearButton.target = self;
        m_SearchClearButton.action = @selector(onSearchFieldDiscardButton:);
        [self addSubview:m_SearchClearButton];

        m_SearchMagGlassButton = [[NSButton alloc] initWithFrame:NSRect()];
        m_SearchMagGlassButton.translatesAutoresizingMaskIntoConstraints = false;
        m_SearchMagGlassButton.image = [NSImage imageWithSystemSymbolName:@"magnifyingglass"
                                                 accessibilityDescription:nil];
        m_SearchMagGlassButton.imageScaling = NSImageScaleProportionallyDown;
        m_SearchMagGlassButton.refusesFirstResponder = true;
        m_SearchMagGlassButton.bordered = false;
        m_SearchMagGlassButton.enabled = false;
        [self addSubview:m_SearchMagGlassButton];

        m_SeparatorLine = [[ColoredSeparatorLine alloc] initWithFrame:NSRect()];
        m_SeparatorLine.translatesAutoresizingMaskIntoConstraints = false;
        [self addSubview:m_SeparatorLine];

        m_SortButton = [[NSButton alloc] initWithFrame:NSRect()];
        m_SortButton.translatesAutoresizingMaskIntoConstraints = false;
        m_SortButton.title = @"N";
        m_SortButton.bordered = false;
        m_SortButton.buttonType = NSButtonTypeMomentaryChange;
        [m_SortButton sendActionOn:NSEventMaskLeftMouseDown];
        m_SortButton.action = @selector(onSortButtonAction:);
        m_SortButton.target = self;
        m_SortButton.enabled = true;
        [self addSubview:m_SortButton];

        m_BusyIndicator = [[NSProgressIndicator alloc] initWithFrame:NSMakeRect(0, 0, 16, 16)];
        m_BusyIndicator.translatesAutoresizingMaskIntoConstraints = false;
        m_BusyIndicator.indeterminate = true;
        m_BusyIndicator.style = NSProgressIndicatorStyleSpinning;
        m_BusyIndicator.controlSize = NSControlSizeSmall;
        m_BusyIndicator.displayedWhenStopped = false;
        if( IsDark(m_Theme->ActiveBackgroundColor()) )
            m_BusyIndicator.appearance = [NSAppearance appearanceNamed:NSAppearanceNameVibrantDark];
        [self addSubview:m_BusyIndicator positioned:NSWindowAbove relativeTo:m_PathArea];

        [self setupLayout];
        [self setupAppearance];

        __weak NCPanelViewHeader *weak_self = self;
        m_Theme->ObserveChanges([weak_self] {
            if( const auto strong_self = weak_self )
                [strong_self setupAppearance];
        });
    }
    return self;
}

- (void)setDefaultResponder:(NSResponder *)default_responder
{
    m_PathBarController.defaultResponder = default_responder;
}

- (NSResponder *)defaultResponder
{
    return m_PathBarController.defaultResponder;
}

- (void)setPath:(NSString *)path
{
    [m_PathBarController setDisplayPath:path];
}

- (void)wirePathBarWithContextSource:(std::function<std::optional<nc::panel::PanelPathContext>()>)context_source
                   navigationHandler:(std::function<void(const std::string &)>)navigation_handler
                   contextMenuAction:(nc::panel::NCPanelPathBarContextMenuAction)context_menu_action
{
    m_PathBarController.directoryContextProvider = std::move(context_source);
    m_PathBarController.navigateToVFSPathCallback = std::move(navigation_handler);
    m_PathBarController.contextMenuAction = std::move(context_menu_action);
}

- (void)wirePathBarEditWithContextSource:(std::function<std::optional<nc::panel::PathBarEditContext>()>)context_source
                       navigationHandler:(nc::panel::NCPanelPathBarEditNavigationHandler)navigation_handler
{
    m_PathBarController.editContextProvider = std::move(context_source);
    m_PathBarController.editNavigationHandler = std::move(navigation_handler);
}

- (std::function<NSString *_Nonnull()>)pathBarExternalTerminalMenuTitleProvider
{
    return m_PathBarController.externalTerminalMenuTitleProvider;
}

- (void)setPathBarExternalTerminalMenuTitleProvider:(std::function<NSString *_Nonnull()>)provider
{
    m_PathBarController.externalTerminalMenuTitleProvider = std::move(provider);
}

- (void)setupAppearance
{
    NSFont *const font = m_Theme->Font();
    m_SearchTextField.font = font;
    m_SearchMatchesField.font = font;
    m_IncompleteMark.font = font;

    m_SeparatorLine.borderColor = m_Theme->SeparatorColor();

    const bool active = m_Active;
    m_Background = active ? m_Theme->ActiveBackgroundColor() : m_Theme->InactiveBackgroundColor();
    m_BusyIndicator.appearance = IsDark(m_Theme->ActiveBackgroundColor())
                                     ? [NSAppearance appearanceNamed:NSAppearanceNameVibrantDark]
                                     : [NSAppearance appearanceNamed:NSAppearanceNameVibrantLight];

    NSColor *text_color = active ? m_Theme->ActiveTextColor() : m_Theme->TextColor();
    m_SearchTextField.textColor = text_color;
    m_SearchMatchesField.textColor = text_color;

    ChangeButtonAttrString(m_SortButton, text_color, font);
    m_SearchClearButton.contentTintColor = text_color;
    m_SearchMagGlassButton.contentTintColor = text_color;
    self.needsDisplay = true;
    [m_PathBarController applyTheme:*m_Theme active:m_Active];
}

- (void)setupLayout
{
    NSDictionary *views = NSDictionaryOfVariableBindings(m_PathArea,
                                                         m_SearchTextField,
                                                         m_SeparatorLine,
                                                         m_SearchMatchesField,
                                                         m_SearchClearButton,
                                                         m_SearchMagGlassButton,
                                                         m_SortButton,
                                                         m_BusyIndicator);
    [self addConstraints:[NSLayoutConstraint
                             constraintsWithVisualFormat:@"|-(==0)-[m_SortButton(==20)]-(==0)-[m_PathArea]-(==2)-|"
                                                 options:0
                                                 metrics:nil
                                                   views:views]];
    [self addConstraints:[NSLayoutConstraint constraintsWithVisualFormat:@"[m_BusyIndicator]-(==2)-|"
                                                                 options:0
                                                                 metrics:nil
                                                                   views:views]];
    [self addConstraints:[NSLayoutConstraint constraintsWithVisualFormat:@"|-(0)-[m_SeparatorLine]-(0)-|"
                                                                 options:0
                                                                 metrics:nil
                                                                   views:views]];
    [self addConstraints:[NSLayoutConstraint
                             constraintsWithVisualFormat:@"|-(4)-[m_SearchMagGlassButton(==15)]-[m_SearchTextField]-[m_"
                                                         @"SearchMatchesField]-[m_SearchClearButton(==15)]-(4)-|"
                                                 options:0
                                                 metrics:nil
                                                   views:views]];

    [m_SearchTextField setContentHuggingPriority:NSLayoutPriorityDefaultLow
                                  forOrientation:NSLayoutConstraintOrientationHorizontal];

    [m_SearchMatchesField setContentHuggingPriority:NSLayoutPriorityRequired
                                     forOrientation:NSLayoutConstraintOrientationHorizontal];

    [self addConstraints:[NSLayoutConstraint constraintsWithVisualFormat:@"V:[m_SeparatorLine(==1)]-(==0)-|"
                                                                 options:0
                                                                 metrics:nil
                                                                   views:views]];
    [self addConstraints:[NSLayoutConstraint constraintsWithVisualFormat:@"V:[m_BusyIndicator]-(==2)-|"
                                                                 options:0
                                                                 metrics:nil
                                                                   views:views]];

    [NSLayoutConstraint activateConstraints:@[
        [m_PathArea.topAnchor constraintEqualToAnchor:self.topAnchor],
        [m_PathArea.bottomAnchor constraintEqualToAnchor:m_SeparatorLine.topAnchor],
    ]];
    [self addConstraint:LayoutConstraintForCenteringViewVertically(m_SearchTextField, self)];
    [self addConstraint:LayoutConstraintForCenteringViewVertically(m_SearchMagGlassButton, self)];
    [self addConstraint:LayoutConstraintForCenteringViewVertically(m_SearchMatchesField, self)];
    [self addConstraint:LayoutConstraintForCenteringViewVertically(m_SearchClearButton, self)];
    [self addConstraint:LayoutConstraintForCenteringViewVertically(m_SortButton, self)];
}

- (BOOL)isOpaque
{
    return true;
}

- (BOOL)canDrawSubviewsIntoLayer
{
    return true;
}

- (void)drawRect:(NSRect) [[maybe_unused]] dirtyRect
{
    if( m_Background && m_Background != NSColor.clearColor ) {
        CGContextRef context = NSGraphicsContext.currentContext.CGContext;
        CGContextSetFillColorWithColor(context, m_Background.CGColor);
        CGContextFillRect(context, NSRectToCGRect(self.bounds));
    }
    else {
        NSDrawWindowBackground(self.bounds);
    }
}

- (BOOL)incomplete
{
    return m_Incomplete;
}

- (void)setIncomplete:(bool)_incomplete
{
    if( m_Incomplete == _incomplete )
        return;
    m_Incomplete = _incomplete;
    m_IncompleteMark.hidden = !_incomplete;
    // Deactivate first so that the two trailing constraints are never active together.
    if( _incomplete ) {
        m_PathBarToAreaEnd.active = false;
        m_PathBarToMark.active = true;
    }
    else {
        m_PathBarToMark.active = false;
        m_PathBarToAreaEnd.active = true;
    }
}

- (void)setupBindings
{
    static const auto isnil = @{NSValueTransformerNameBindingOption: NSIsNilTransformerName};
    static const auto isnotnil = @{NSValueTransformerNameBindingOption: NSIsNotNilTransformerName};
    [m_SearchMagGlassButton bind:@"hidden" toObject:self withKeyPath:@"searchPrompt" options:isnil];
    [m_SearchTextField bind:@"hidden" toObject:self withKeyPath:@"searchPrompt" options:isnil];
    [m_SearchMatchesField bind:@"hidden" toObject:self withKeyPath:@"searchPrompt" options:isnil];
    [m_SearchClearButton bind:@"hidden" toObject:self withKeyPath:@"searchPrompt" options:isnil];
    [m_PathArea bind:@"hidden" toObject:self withKeyPath:@"searchPrompt" options:isnotnil];
    [m_SortButton bind:@"hidden" toObject:self withKeyPath:@"searchPrompt" options:isnotnil];
    [m_BusyIndicator bind:@"hidden" toObject:self withKeyPath:@"searchPrompt" options:isnotnil];
}

- (void)removeBindings
{
    [m_SearchMagGlassButton unbind:@"hidden"];
    [m_SearchTextField unbind:@"hidden"];
    [m_SearchMatchesField unbind:@"hidden"];
    [m_SearchClearButton unbind:@"hidden"];
    [m_PathArea unbind:@"hidden"];
    [m_SortButton unbind:@"hidden"];
    [m_BusyIndicator unbind:@"hidden"];
}

- (void)viewDidMoveToSuperview
{
    if( self.superview )
        [self setupBindings];
    else {
        [m_PathBarController invalidate];
        [self removeBindings];
    }
}

- (void)setSearchRequestChangeCallback:(std::function<void(NSString *_Nullable)>)searchRequestChangeCallback
{
    m_SearchRequestChangeCallback = std::move(searchRequestChangeCallback);
}

- (std::function<void(NSString *_Nullable)>)searchRequestChangeCallback
{
    return m_SearchRequestChangeCallback;
}

- (NSString *)searchPrompt
{
    return m_SearchPrompt;
}

- (void)setSearchPrompt:(NSString *)searchPrompt
{
    ++m_SearchDebounceGen;
    if( (m_SearchPrompt == searchPrompt) || (!m_SearchPrompt && !searchPrompt.length) )
        return;

    [self willChangeValueForKey:@"searchPrompt"];
    m_SearchPrompt = searchPrompt.length ? searchPrompt : nil;
    [self didChangeValueForKey:@"searchPrompt"];

    if( m_SearchPrompt != nil )
        [m_PathBarController cancelPathEditingRestoreFocus:false];

    m_SearchTextField.stringValue = m_SearchPrompt ? m_SearchPrompt : @"";
    [m_SearchTextField invalidateIntrinsicContentSize];
    [self layout];
}

- (int)searchMatches
{
    return m_SearchMatchesField.intValue;
}

- (void)setSearchMatches:(int)searchMatches
{
    m_SearchMatchesField.intValue = searchMatches;
}

- (void)onSearchFieldDiscardButton:(id) [[maybe_unused]] _sender
{
    ++m_SearchDebounceGen;
    self.searchPrompt = nil;
    [self.window makeFirstResponder:self.defaultResponder];
    if( m_SearchRequestChangeCallback )
        m_SearchRequestChangeCallback(nil);
}

- (void)controlTextDidChange:(NSNotification *)obj
{
    if( obj.object == m_SearchTextField ) {
        NSString *const v = m_SearchTextField.stringValue;
        const uint64_t gen = ++m_SearchDebounceGen;
        if( v.length > 0 ) {
            if( m_SearchRequestChangeCallback ) {
                __weak NCPanelViewHeader *const weak_self = self;
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 50 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
                  NCPanelViewHeader *const me = weak_self;
                  if( me == nil || me->m_SearchDebounceGen != gen )
                      return;
                  if( me->m_SearchRequestChangeCallback )
                      me->m_SearchRequestChangeCallback(v);
                });
            }
        }
        else {
            [self onSearchFieldDiscardButton:m_SearchTextField];
        }
    }
}

- (NSMenu *)buildSortMenuPopup
{
    NSMenu *const menu = [[NSMenu alloc] initWithTitle:@""];
    auto add_header = [&](NSString *_title) {
        NSMenuItem *const item = [[NSMenuItem alloc] initWithTitle:_title action:nil keyEquivalent:@""];
        item.enabled = false;
        [menu addItem:item];
    };
    auto add_item = [&](NSString *_title, NSInteger _tag, SEL _action) {
        NSMenuItem *const item = [[NSMenuItem alloc] initWithTitle:_title action:_action keyEquivalent:@""];
        item.target = self;
        item.tag = _tag;
        item.indentationLevel = 1;
        [menu addItem:item];
    };

    add_header(NSLocalizedString(@"Sort by", ""));
    add_item(NSLocalizedString(@"Name ↑", ""), 1, @selector(onSortPopupMenuSortByClicked:));
    add_item(NSLocalizedString(@"Name ↓", ""), 2, @selector(onSortPopupMenuSortByClicked:));
    add_item(NSLocalizedString(@"Extension ↑", ""), 3, @selector(onSortPopupMenuSortByClicked:));
    add_item(NSLocalizedString(@"Extension ↓", ""), 4, @selector(onSortPopupMenuSortByClicked:));
    add_item(NSLocalizedString(@"Size ↓", ""), 5, @selector(onSortPopupMenuSortByClicked:));
    add_item(NSLocalizedString(@"Size ↑", ""), 6, @selector(onSortPopupMenuSortByClicked:));
    add_item(NSLocalizedString(@"Modified Time ↓", ""), 7, @selector(onSortPopupMenuSortByClicked:));
    add_item(NSLocalizedString(@"Modified Time ↑", ""), 8, @selector(onSortPopupMenuSortByClicked:));
    add_item(NSLocalizedString(@"Created Time ↓", ""), 9, @selector(onSortPopupMenuSortByClicked:));
    add_item(NSLocalizedString(@"Created Time ↑", ""), 10, @selector(onSortPopupMenuSortByClicked:));
    add_item(NSLocalizedString(@"Added Time ↓", ""), 11, @selector(onSortPopupMenuSortByClicked:));
    add_item(NSLocalizedString(@"Added Time ↑", ""), 12, @selector(onSortPopupMenuSortByClicked:));
    add_item(NSLocalizedString(@"Accessed Time ↓", ""), 13, @selector(onSortPopupMenuSortByClicked:));
    add_item(NSLocalizedString(@"Accessed Time ↑", ""), 14, @selector(onSortPopupMenuSortByClicked:));

    add_header(NSLocalizedString(@"Options", ""));
    add_item(NSLocalizedString(@"Separate Folders from Files", ""), 1, @selector(onSortPopupMenuOptionsClicked:));
    add_item(NSLocalizedString(@"Extensionless Folders", ""), 2, @selector(onSortPopupMenuOptionsClicked:));

    add_header(NSLocalizedString(@"Comparison", ""));
    add_item(NSLocalizedString(@"Natural", ""), 3, @selector(onSortPopupMenuOptionsClicked:));
    add_item(NSLocalizedString(@"Case-Insensitive", ""), 4, @selector(onSortPopupMenuOptionsClicked:));
    add_item(NSLocalizedString(@"Case-Sensitive", ""), 5, @selector(onSortPopupMenuOptionsClicked:));

    return menu;
}

- (void)onSortButtonAction:(id) [[maybe_unused]] _sender
{
    if( !self.sortMenuPopup ) {
        self.sortMenuPopup = [self buildSortMenuPopup];
    }

    for( NSMenuItem *i in self.sortMenuPopup.itemArray ) {
        if( i.action == @selector(onSortPopupMenuSortByClicked:) )
            i.state = i.tag == m_SortMode.sort ? NSControlStateValueOn : NSControlStateValueOff;
        else if( i.action == @selector(onSortPopupMenuOptionsClicked:) )
            switch( i.tag ) {
                case 1:
                    i.state = m_SortMode.sep_dirs ? NSControlStateValueOn : NSControlStateValueOff;
                    break;
                case 2:
                    i.state = m_SortMode.extensionless_dirs ? NSControlStateValueOn : NSControlStateValueOff;
                    break;
                case 3:
                    i.state = m_SortMode.collation == data::SortMode::Collation::Natural ? NSControlStateValueOn
                                                                                         : NSControlStateValueOff;
                    break;
                case 4:
                    i.state = m_SortMode.collation == data::SortMode::Collation::CaseInsensitive
                                  ? NSControlStateValueOn
                                  : NSControlStateValueOff;
                    break;
                case 5:
                    i.state = m_SortMode.collation == data::SortMode::Collation::CaseSensitive ? NSControlStateValueOn
                                                                                               : NSControlStateValueOff;
                    break;
                default:
                    /* do nothing */;
            }
    }

    [self.sortMenuPopup popUpMenuPositioningItem:nil
                                      atLocation:NSMakePoint(m_SortButton.bounds.size.width, 0)
                                          inView:m_SortButton];
}

- (void)setSortMode:(data::SortMode)_mode
{
    if( m_SortMode == _mode )
        return;

    m_SortMode = _mode;
    ChangeAttributedTitle(m_SortButton, SortLetter(_mode));
}

- (IBAction)onSortPopupMenuSortByClicked:(id)sender
{
    if( auto item = nc::objc_cast<NSMenuItem>(sender) ) {
        const auto new_sort_mode = static_cast<data::SortMode::Mode>(item.tag);
        if( !data::SortMode::validate(new_sort_mode) )
            return;

        auto proposed = m_SortMode;
        proposed.sort = new_sort_mode;

        if( proposed != m_SortMode && m_SortModeChangeCallback )
            m_SortModeChangeCallback(proposed);
    }
}

- (IBAction)onSortPopupMenuOptionsClicked:(id)sender
{
    if( auto item = nc::objc_cast<NSMenuItem>(sender) ) {
        auto proposed = m_SortMode;
        switch( item.tag ) {
            case 1:
                proposed.sep_dirs = !proposed.sep_dirs;
                break;
            case 2:
                proposed.extensionless_dirs = !proposed.extensionless_dirs;
                break;
            case 3:
                proposed.collation = data::SortMode::Collation::Natural;
                break;
            case 4:
                proposed.collation = data::SortMode::Collation::CaseInsensitive;
                break;
            case 5:
                proposed.collation = data::SortMode::Collation::CaseSensitive;
                break;
            default:
                /* do nothing */;
        }

        if( proposed != m_SortMode && m_SortModeChangeCallback )
            m_SortModeChangeCallback(proposed);
    }
}

- (NSProgressIndicator *)busyIndicator
{
    return m_BusyIndicator;
}

- (void)setActive:(bool)active
{
    if( active == m_Active )
        return;
    m_Active = active;

    [self setupAppearance];
}

- (bool)active
{
    return m_Active;
}

- (void)cancelOperation:(id)_sender
{
    if( m_SearchPrompt != nil ) {
        [self onSearchFieldDiscardButton:m_SearchTextField];
        return;
    }

    if( [m_PathBarController cancelPathEditingRestoreFocus:true] ) {
        return;
    }

    if( [m_PathBarController cancelFullPathSelectionIfActive] ) {
        return;
    }

    if( NSResponder *const next = self.nextResponder )
        [next doCommandBySelector:@selector(cancelOperation:)];
}

@end

static void ChangeButtonAttrString(NSButton *_button, NSColor *_new_color, NSFont *_font)
{
    NSMutableAttributedString *const sort_title =
        [[NSMutableAttributedString alloc] initWithAttributedString:_button.attributedTitle];
    const unsigned long length = sort_title.length;
    [sort_title addAttribute:NSForegroundColorAttributeName value:_new_color range:NSMakeRange(0, length)];
    [sort_title addAttribute:NSFontAttributeName value:_font range:NSMakeRange(0, length)];
    _button.attributedTitle = sort_title;
}

static void ChangeAttributedTitle(NSButton *_button, NSString *_new_text)
{
    const auto title = [[NSMutableAttributedString alloc] initWithAttributedString:_button.attributedTitle];
    [title replaceCharactersInRange:NSMakeRange(0, title.length) withString:_new_text];
    _button.attributedTitle = title;
}

static NSString *SortLetter(data::SortMode _mode) noexcept
{
    switch( _mode.sort ) {
        case data::SortMode::SortByName:
            return @"n";
        case data::SortMode::SortByNameRev:
            return @"N";
        case data::SortMode::SortByExt:
            return @"e";
        case data::SortMode::SortByExtRev:
            return @"E";
        case data::SortMode::SortBySize:
            return @"s";
        case data::SortMode::SortBySizeRev:
            return @"S";
        case data::SortMode::SortByModTime:
            return @"m";
        case data::SortMode::SortByModTimeRev:
            return @"M";
        case data::SortMode::SortByBirthTime:
            return @"b";
        case data::SortMode::SortByBirthTimeRev:
            return @"B";
        case data::SortMode::SortByAddTime:
            return @"a";
        case data::SortMode::SortByAddTimeRev:
            return @"A";
        case data::SortMode::SortByAccessTime:
            return @"x";
        case data::SortMode::SortByAccessTimeRev:
            return @"X";
        default:
            return @"?";
    }
}

static bool IsDark(NSColor *_color)
{
    const auto c = [_color colorUsingColorSpace:NSColorSpace.genericRGBColorSpace];
    return c.brightnessComponent < 0.60;
}
