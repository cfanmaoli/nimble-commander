// Copyright (C) 2013-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include <NimbleCommander/States/FilePanels/PanelView.h>
#include <NimbleCommander/Bootstrap/AppDelegate.h>
#include <NimbleCommander/Core/Theming/Theme.h>
#include <NimbleCommander/Core/Theming/ThemesManager.h>
#include "FilePanelsTabbedHolder.h"
#include "FilePanelMainSplitView.h"
#include <Utility/ActionsShortcutsManager.h>
#include <Utility/ObjCpp.h>
#include <Base/dispatch_cpp.h>
#include <algorithm>
#include <cmath>
#include <string>
#include <unordered_map>

static constexpr double g_MidGuideGap = 24.;
static constexpr double g_MinPanelWidth = 120.;
static constexpr double g_ResizingGran = 14.;
static constexpr double g_DividerThickness = 1.;
static constexpr double g_DefaultSplitRatio = 0.5;

@implementation FilePanelMainSplitView {
    // if there's no overlays - these will be nils
    // if any part becomes overlayed - basic view is backed up in this array
    FilePanelsTabbedHolder *m_BasicViews[2];
    nc::ThemesManager::ObservationTicket m_ThemeChangesObservation;
    // Target left_width / (full_width - divider_thickness) per ratio profile ("" = standard dual panels).
    std::unordered_map<std::string, double> m_SplitRatios;
    std::string m_ActiveRatioKey;
    double m_SplitRatio;
    // Set only when AppKit invokes splitView:constrainSplitPosition:ofSubviewAt: (user divider drag or
    // programmatic setPosition:ofDividerAtIndex:), never during window resize. Consumed in
    // splitViewDidResizeSubviews: so window resizes never feed rounded/clamped widths back into m_SplitRatio.
    bool m_PendingUserDividerMove;
    const nc::utility::ActionsShortcutsManager *m_ActionsShortcutsManager;
}

@synthesize splitRatio = m_SplitRatio;

- (id)initWithFrame:(NSRect)_frame
    actionsShortcutsManager:(const nc::utility::ActionsShortcutsManager &)_actions_shortcuts_manager
{
    return [self initWithFrame:_frame
        actionsShortcutsManager:_actions_shortcuts_manager
                  themesManager:NCAppDelegate.me.themesManager];
}

- (id)initWithFrame:(NSRect)_frame
    actionsShortcutsManager:(const nc::utility::ActionsShortcutsManager &)_actions_shortcuts_manager
              themesManager:(nc::ThemesManager &)_themes_manager
{
    self = [super initWithFrame:_frame];
    if( self ) {
        m_ActionsShortcutsManager = &_actions_shortcuts_manager;
        m_ActiveRatioKey.clear();
        m_SplitRatio = g_DefaultSplitRatio;
        m_SplitRatios[m_ActiveRatioKey] = m_SplitRatio;
        m_PendingUserDividerMove = false;
        self.vertical = true;
        self.dividerStyle = NSSplitViewDividerStyleThin;
        self.delegate = self;

        FilePanelsTabbedHolder *th1 = [[FilePanelsTabbedHolder alloc] initWithFrame:NSMakeRect(0, 0, 100, 100)
                                                            actionsShortcutsManager:*m_ActionsShortcutsManager
                                                                      themesManager:_themes_manager];
        [self addSubview:th1];
        FilePanelsTabbedHolder *th2 = [[FilePanelsTabbedHolder alloc] initWithFrame:NSMakeRect(0, 0, 100, 100)
                                                            actionsShortcutsManager:*m_ActionsShortcutsManager
                                                                      themesManager:_themes_manager];
        [self addSubview:th2];

        __weak FilePanelMainSplitView *weak_self = self;
        m_ThemeChangesObservation = _themes_manager.ObserveChanges(nc::ThemesManager::Notifications::FilePanelsGeneral,
                                                                   [=] { [weak_self setNeedsDisplay:true]; });
        [self layoutSubviewsForCurrentRatio];
    }
    return self;
}

- (CGFloat)dividerThickness
{
    return g_DividerThickness;
}

- (BOOL)isOpaque
{
    return true;
}

- (void)setActiveRatioKey:(NSString *)_key defaultRatio:(double)_default_ratio
{
    const std::string key = _key != nil ? _key.UTF8String : "";
    if( key == m_ActiveRatioKey )
        return;

    m_SplitRatios[m_ActiveRatioKey] = m_SplitRatio;
    m_ActiveRatioKey = key;
    if( const auto it = m_SplitRatios.find(key); it != m_SplitRatios.end() ) {
        m_SplitRatio = it->second;
    }
    else {
        m_SplitRatio = std::clamp(_default_ratio, 0.05, 0.95);
        m_SplitRatios[key] = m_SplitRatio;
    }
    m_PendingUserDividerMove = false;
    [self layoutSubviewsForCurrentRatio];
}

- (CGFloat)splitView:(NSSplitView *) [[maybe_unused]] _split_view
    constrainSplitPosition:(CGFloat)_proposed_position
               ofSubviewAt:(NSInteger) [[maybe_unused]] _divider_index
{
    if( _divider_index != 0 )
        return _proposed_position;

    m_PendingUserDividerMove = true;

    const double available = std::max(0., self.bounds.size.width - g_DividerThickness);
    const double mid = std::round(available / 2.);
    if( _proposed_position > mid - g_MidGuideGap && _proposed_position < mid + g_MidGuideGap )
        return mid;

    // Explicitly floor the proposed position, since it can income with fractions, e.g. 275.50,
    // which causes interesting layout effects in the subviews.
    return std::floor(_proposed_position);
}

- (void)viewDidChangeBackingProperties
{
    [super viewDidChangeBackingProperties];
    // Without this adjustment the subviews sometimes end up with .5 coords when switching between
    // Retina and non-Retina.
    [self layoutSubviewsForCurrentRatio];
}

- (void)layoutSubviewsForCurrentRatio
{
    NSArray<__kindof NSView *> *const subviews = self.subviews;
    if( subviews.count < 2 )
        return;

    NSView *const left = subviews[0];
    NSView *const right = subviews[1];
    const NSSize size = self.bounds.size;
    const double full_width = size.width;
    const double height = size.height;

    const double available = std::max(0., full_width - g_DividerThickness);
    double left_width = std::round(available * m_SplitRatio);
    if( available >= 2. * g_MinPanelWidth )
        left_width = std::clamp(left_width, g_MinPanelWidth, available - g_MinPanelWidth);
    else
        left_width = std::clamp(left_width, 0., available);
    const double right_width = available - left_width;

    left.frame = NSMakeRect(0., 0., left_width, height);
    right.frame = NSMakeRect(left_width + g_DividerThickness, 0., right_width, height);
}

- (void)captureSplitRatioFromSubviews
{
    if( self.subviews.count < 2 )
        return;
    const double available = self.bounds.size.width - g_DividerThickness;
    if( available <= 0. )
        return;
    const double left_width = self.subviews[0].frame.size.width;
    if( left_width <= 0. || left_width >= available )
        return;
    // Treat positions within 0.5 pt of center (from odd widths or center snap) as exact 50/50.
    if( std::abs(left_width - (available / 2.)) <= 0.5 )
        m_SplitRatio = g_DefaultSplitRatio;
    else
        m_SplitRatio = std::clamp(left_width / available, 0.0, 1.0);
    m_SplitRatios[m_ActiveRatioKey] = m_SplitRatio;
}

- (void)splitView:(NSSplitView *) [[maybe_unused]] _split_view
    resizeSubviewsWithOldSize:(NSSize) [[maybe_unused]] _old_size
{
    m_PendingUserDividerMove = false;
    [self layoutSubviewsForCurrentRatio];
}

- (CGFloat)splitView:(NSSplitView *)splitView
    constrainMaxCoordinate:(CGFloat) [[maybe_unused]] proposedMaximumPosition
               ofSubviewAt:(NSInteger) [[maybe_unused]] dividerIndex
{
    return std::max(g_MinPanelWidth, splitView.frame.size.width - g_MinPanelWidth - g_DividerThickness);
}

- (CGFloat)splitView:(NSSplitView *) [[maybe_unused]] splitView
    constrainMinCoordinate:(CGFloat) [[maybe_unused]] proposedMinimumPosition
               ofSubviewAt:(NSInteger) [[maybe_unused]] dividerIndex
{
    return g_MinPanelWidth;
}

- (void)drawDividerInRect:(NSRect)rect
{
    if( auto c = nc::CurrentTheme().FilePanelsGeneralSplitterColor() ) {
        [c set];
        if( c.alphaComponent == 1. )
            NSRectFill(rect);
        else
            NSRectFillUsingOperation(rect, NSCompositingOperationSourceOver);
    }
    else
        NSDrawWindowBackground(rect);
}

- (BOOL)splitView:(NSSplitView *) [[maybe_unused]] splitView canCollapseSubview:(NSView *) [[maybe_unused]] subview
{
    return NO;
}

- (void)swapViews
{
    NSView *left = self.subviews[0];
    NSView *right = self.subviews[1];

    NSRect leftrect = left.frame;
    NSRect rightrect = right.frame;

    self.subviews = @[right, left];

    left.frame = rightrect;
    right.frame = leftrect;

    std::swap(m_BasicViews[0], m_BasicViews[1]);
    m_BasicViews[0].frame = leftrect;
    m_BasicViews[1].frame = rightrect;
}

- (FilePanelsTabbedHolder *)leftTabbedHolder
{
    if( m_BasicViews[0] )
        return m_BasicViews[0];
    assert(self.subviews.count == 2);
    assert(nc::objc_cast<FilePanelsTabbedHolder>(self.subviews[0]));
    return self.subviews[0];
}

- (FilePanelsTabbedHolder *)rightTabbedHolder
{
    if( m_BasicViews[1] )
        return m_BasicViews[1];
    assert(self.subviews.count == 2);
    assert(nc::objc_cast<FilePanelsTabbedHolder>(self.subviews[1]));
    return self.subviews[1];
}

- (NSView *)leftOverlay
{
    if( m_BasicViews[0] == nil )
        return nil;
    return self.subviews[0];
}

- (NSView *)rightOverlay
{
    if( m_BasicViews[1] == nil )
        return nil;
    return self.subviews[1];
}

- (void)setLeftOverlay:(NSView *)_o
{
    NSRect leftRect = [self.subviews[0] frame];
    if( _o != nil ) {
        _o.frame = leftRect;
        if( m_BasicViews[0] ) {
            [self replaceSubview:self.subviews[0] with:_o];
        }
        else {
            m_BasicViews[0] = self.subviews[0];
            [self replaceSubview:m_BasicViews[0] with:_o];
        }
    }
    else {
        if( m_BasicViews[0] != nil ) {
            m_BasicViews[0].frame = leftRect;
            [self replaceSubview:self.subviews[0] with:m_BasicViews[0]];
            m_BasicViews[0] = nil;
        }
    }
}

- (void)setRightOverlay:(NSView *)_o
{
    NSRect rightRect = [self.subviews[1] frame];
    if( _o != nil ) {
        _o.frame = rightRect;

        if( m_BasicViews[1] ) {
            [self replaceSubview:self.subviews[1] with:_o];
        }
        else {
            m_BasicViews[1] = self.subviews[1];
            [self replaceSubview:m_BasicViews[1] with:_o];
        }
    }
    else {
        if( m_BasicViews[1] != nil ) {
            m_BasicViews[1].frame = rightRect;
            [self replaceSubview:self.subviews[1] with:m_BasicViews[1]];
            m_BasicViews[1] = nil;
        }
    }
}

- (bool)anyOverlayed
{
    return m_BasicViews[0] != nil || m_BasicViews[1] != nil;
}

- (bool)isLeftOverlayed
{
    return m_BasicViews[0] != nil;
}

- (bool)isRightOverlayed
{
    return m_BasicViews[1] != nil;
}

- (bool)isViewOverlayed:(NSView *)_v
{
    return m_BasicViews[0] == _v || m_BasicViews[1] == _v;
}

- (BOOL)performKeyEquivalent:(NSEvent *)_event
{
    struct Tags {
        int move_left = -1;
        int move_right = -1;
    };
    static const Tags tags = [&] {
        Tags t;
        t.move_left = m_ActionsShortcutsManager->TagFromAction("menu.view.panels_position.move_left").value();
        t.move_right = m_ActionsShortcutsManager->TagFromAction("menu.view.panels_position.move_right").value();
        return t;
    }();

    const std::optional<int> event_action_tag = m_ActionsShortcutsManager->FirstOfActionTagsFromShortcut(
        {reinterpret_cast<const int *>(&tags), sizeof(tags) / sizeof(int)},
        nc::utility::ActionShortcut::EventData(_event));

    if( event_action_tag == tags.move_left ) {
        [self OnViewPanelsPositionMoveLeft:self];
        return true;
    }

    if( event_action_tag == tags.move_right ) {
        [self OnViewPanelsPositionMoveRight:self];
        return true;
    }

    return [super performKeyEquivalent:_event];
}

- (IBAction)OnViewPanelsPositionMoveLeft:(id) [[maybe_unused]] sender
{
    dispatch_assert_main_queue();
    if( self.subviews.count < 2 )
        return;

    const double available = self.bounds.size.width - g_DividerThickness;
    if( available < 2. * g_MinPanelWidth ) {
        NSBeep();
        return;
    }

    NSView *const v1 = self.subviews[0];
    NSView *const v2 = self.subviews[1];
    NSRect left = v1.frame;
    NSRect right = v2.frame;

    const double new_left = std::max(g_MinPanelWidth, left.size.width - g_ResizingGran);
    if( new_left == left.size.width ) {
        NSBeep();
        return;
    }

    left.size.width = new_left;
    right.origin.x = new_left + g_DividerThickness;
    right.size.width = available - new_left;

    v1.frame = left;
    v2.frame = right;
    [self captureSplitRatioFromSubviews];
    [self display];
}

- (IBAction)OnViewPanelsPositionMoveRight:(id) [[maybe_unused]] sender
{
    dispatch_assert_main_queue();
    if( self.subviews.count < 2 )
        return;

    const double available = self.bounds.size.width - g_DividerThickness;
    if( available < 2. * g_MinPanelWidth ) {
        NSBeep();
        return;
    }

    NSView *const v1 = self.subviews[0];
    NSView *const v2 = self.subviews[1];
    NSRect left = v1.frame;
    NSRect right = v2.frame;

    const double max_left = available - g_MinPanelWidth;
    const double new_left = std::min(max_left, left.size.width + g_ResizingGran);
    if( new_left == left.size.width ) {
        NSBeep();
        return;
    }

    left.size.width = new_left;
    right.origin.x = new_left + g_DividerThickness;
    right.size.width = available - new_left;

    v1.frame = left;
    v2.frame = right;
    [self captureSplitRatioFromSubviews];
    [self display];
}

- (BOOL)validateUserInterfaceItem:(id<NSValidatedUserInterfaceItem>)_item
{
    static const int move_left_tag =
        m_ActionsShortcutsManager->TagFromAction("menu.view.panels_position.move_left").value();
    static const int move_right_tag =
        m_ActionsShortcutsManager->TagFromAction("menu.view.panels_position.move_right").value();

    const long item_tag = _item.tag;
    if( item_tag == move_left_tag ) {
        return self.subviews.count >= 2 && self.subviews[0].frame.size.width > g_MinPanelWidth;
    }
    if( item_tag == move_right_tag ) {
        return self.subviews.count >= 2 && self.subviews[1].frame.size.width > g_MinPanelWidth;
    }

    return true;
}

- (void)splitViewDidResizeSubviews:(NSNotification *) [[maybe_unused]] _notification
{
    if( m_PendingUserDividerMove ) {
        m_PendingUserDividerMove = false;
        [self captureSplitRatioFromSubviews];
    }
}

@end
