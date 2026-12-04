// Copyright (C) 2013-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include <NimbleCommander/States/FilePanels/PanelView.h>
#include <NimbleCommander/Bootstrap/AppDelegate.h>
#include <NimbleCommander/Core/Theming/Theme.h>
#include <NimbleCommander/Core/Theming/ThemesManager.h>
#include "FilePanelsTabbedHolder.h"
#include "FilePanelMainSplitView.h"
#include <Utility/ActionsShortcutsManager.h>
#include <Utility/ObjCpp.h>
#include <Base/algo.h>
#include <Base/dispatch_cpp.h>
#include <algorithm>
#include <cmath>

static constexpr double g_MidGuideGap = 24.;
static constexpr double g_MinPanelWidth = 120.;
static constexpr double g_ResizingGran = 14.;
static constexpr double g_DividerThickness = 1.;

@implementation FilePanelMainSplitView {
    // if there's no overlays - these will be nils
    // if any part becomes overlayed - basic view is backed up in this array
    FilePanelsTabbedHolder *m_BasicViews[2];
    nc::ThemesManager::ObservationTicket m_ThemeChangesObservation;
    // Target left_width / (full_width - divider_thickness) in (0, 1), updated only by explicit divider adjustments.
    double m_SplitRatio;
    // Non-zero while applying layout from m_SplitRatio (window resize / adjustSubviews), so notifications don't
    // feed rounded frame widths back into m_SplitRatio and cause cumulative drift.
    int m_ResizeLayoutDepth;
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
        m_SplitRatio = 0.5;
        m_ResizeLayoutDepth = 0;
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

- (CGFloat)splitView:(NSSplitView *) [[maybe_unused]] _split_view
    constrainSplitPosition:(CGFloat)_proposed_position
               ofSubviewAt:(NSInteger) [[maybe_unused]] _divider_index
{
    if( _divider_index != 0 )
        return _proposed_position;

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
    // I've no idea why this isn't triggered automatically.
    // Without this adjustment the subviews sometimes end up with .5 coords when switching between
    // Retina and non-Retina.
    [self adjustSubviews];
}

- (void)layoutSubviewsForCurrentRatio
{
    NSArray<__kindof NSView *> *const subviews = self.subviews;
    if( subviews.count < 2 )
        return;

    ++m_ResizeLayoutDepth;
    const auto restore_depth = at_scope_end([self] { --self->m_ResizeLayoutDepth; });

    NSView *const left = subviews[0];
    NSView *const right = subviews[1];
    const NSSize size = self.bounds.size;
    const double full_width = size.width;
    const double height = size.height;

    if( [self isSubviewCollapsed:left] ) {
        left.frame = NSMakeRect(0., 0., 0., height);
        right.frame = NSMakeRect(0., 0., full_width, height);
        return;
    }
    if( [self isSubviewCollapsed:right] ) {
        left.frame = NSMakeRect(0., 0., full_width, height);
        right.frame = NSMakeRect(full_width, 0., 0., height);
        return;
    }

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
    if( self.subviews.count < 2 || self.isLeftCollapsed || self.isRightCollapsed )
        return;
    const double available = self.bounds.size.width - g_DividerThickness;
    if( available <= 0. )
        return;
    const double left_width = self.subviews[0].frame.size.width;
    if( left_width <= 0. || left_width >= available )
        return;
    // Treat positions within 0.5 pt of center (from odd widths or center snap) as exact 50/50.
    if( std::abs(left_width - (available / 2.)) <= 0.5 )
        m_SplitRatio = 0.5;
    else
        m_SplitRatio = std::clamp(left_width / available, 0.0, 1.0);
}

- (void)setFrameSize:(NSSize)_new_size
{
    ++m_ResizeLayoutDepth;
    const auto restore_depth = at_scope_end([self] { --self->m_ResizeLayoutDepth; });
    [super setFrameSize:_new_size];
}

- (void)setBoundsSize:(NSSize)_new_size
{
    ++m_ResizeLayoutDepth;
    const auto restore_depth = at_scope_end([self] { --self->m_ResizeLayoutDepth; });
    [super setBoundsSize:_new_size];
}

- (void)resizeSubviewsWithOldSize:(NSSize)_old_size
{
    ++m_ResizeLayoutDepth;
    const auto restore_depth = at_scope_end([self] { --self->m_ResizeLayoutDepth; });
    [super resizeSubviewsWithOldSize:_old_size];
}

- (void)splitView:(NSSplitView *) [[maybe_unused]] _split_view
    resizeSubviewsWithOldSize:(NSSize) [[maybe_unused]] _old_size
{
    [self layoutSubviewsForCurrentRatio];
}

- (void)adjustSubviews
{
    ++m_ResizeLayoutDepth;
    const auto restore_depth = at_scope_end([self] { --self->m_ResizeLayoutDepth; });
    [super adjustSubviews];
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
    return true;
}

- (bool)isLeftCollapsed
{
    if( self.subviews.count == 0 )
        return false;
    return [self isSubviewCollapsed:[self.subviews objectAtIndex:0]];
}

- (bool)isRightCollapsed
{
    if( self.subviews.count < 2 )
        return false;
    return [self isSubviewCollapsed:[self.subviews objectAtIndex:1]];
}

- (bool)anyCollapsed
{
    NSArray<__kindof NSView *> *subviews = self.subviews;
    unsigned long count = subviews.count;
    return (count > 0 && [self isSubviewCollapsed:subviews[0]]) || //
           (count > 1 && [self isSubviewCollapsed:subviews[1]]);
}

- (bool)anyCollapsedOrOverlayed
{
    if( m_BasicViews[0] != nil || m_BasicViews[1] != nil )
        return true;

    if( self.subviews.count == 0 )
        return false;
    return [self isSubviewCollapsed:self.subviews[0]] || [self isSubviewCollapsed:self.subviews[1]];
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

- (bool)isViewCollapsedOrOverlayed:(NSView *)_v
{
    if( m_BasicViews[0] == _v || m_BasicViews[1] == _v )
        return true;

    return [self isSubviewCollapsed:_v];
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
    if( self.isLeftCollapsed ) {
        NSBeep();
        return;
    }
    if( self.isRightCollapsed ) {
        [self expandRightView];
        return;
    }

    NSView *v1 = self.subviews[0];
    NSView *v2 = self.subviews[1];
    NSRect left = v1.frame;
    NSRect right = v2.frame;

    auto gran = g_ResizingGran;

    left.size.width -= gran;
    right.origin.x -= gran;
    right.size.width += gran;
    if( left.size.width < 0 ) {
        right.origin.x -= left.size.width;
        right.size.width += left.size.width;
        left.size.width = 0;
    }

    if( left.size.width < g_MinPanelWidth ) {
        [self collapseLeftView];
        if( auto h = nc::objc_cast<FilePanelsTabbedHolder>(v2) )
            [self.window makeFirstResponder:h.current];
        else
            [self.window makeFirstResponder:v2];
        return;
    }

    v1.frame = left;
    v2.frame = right;
    [self captureSplitRatioFromSubviews];
    [self display];
}

- (IBAction)OnViewPanelsPositionMoveRight:(id) [[maybe_unused]] sender
{
    dispatch_assert_main_queue();
    if( self.isRightCollapsed ) {
        NSBeep();
        return;
    }
    if( self.isLeftCollapsed ) {
        [self expandLeftView];
        return;
    }

    NSView *v1 = self.subviews[0];
    NSView *v2 = self.subviews[1];
    NSRect left = v1.frame;
    NSRect right = v2.frame;

    auto gran = g_ResizingGran;

    left.size.width += gran;
    right.origin.x += gran;
    right.size.width -= gran;
    if( right.size.width < 0 ) {
        left.size.width += right.size.width;
        right.origin.x -= right.size.width;
        right.size.width = 0;
    }

    if( right.size.width < g_MinPanelWidth ) {
        [self collapseRightView];
        if( auto h = nc::objc_cast<FilePanelsTabbedHolder>(v1) )
            [self.window makeFirstResponder:h.current];
        else
            [self.window makeFirstResponder:v1];
        return;
    }

    v1.frame = left;
    v2.frame = right;
    [self captureSplitRatioFromSubviews];
    [self display];
}

- (void)collapseLeftView
{
    dispatch_assert_main_queue();
    if( self.isLeftCollapsed )
        return;
    NSView *left = [self.subviews objectAtIndex:0];
    left.hidden = true;
    [self layoutSubviewsForCurrentRatio];
    [self display];
}

- (void)expandLeftView
{
    dispatch_assert_main_queue();
    if( !self.isLeftCollapsed )
        return;
    NSView *left = [self.subviews objectAtIndex:0];
    left.hidden = false;
    [self layoutSubviewsForCurrentRatio];
    [self display];
}

- (void)collapseRightView
{
    dispatch_assert_main_queue();
    if( self.isRightCollapsed )
        return;
    NSView *right = [self.subviews objectAtIndex:1];
    right.hidden = true;
    [self layoutSubviewsForCurrentRatio];
    [self display];
}

- (void)expandRightView
{
    dispatch_assert_main_queue();
    if( !self.isRightCollapsed )
        return;
    NSView *right = [self.subviews objectAtIndex:1];
    right.hidden = false;
    [self layoutSubviewsForCurrentRatio];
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
        return !self.isLeftCollapsed;
    }
    if( item_tag == move_right_tag ) {
        return !self.isRightCollapsed;
    }

    return true;
}

- (void)splitViewDidResizeSubviews:(NSNotification *) [[maybe_unused]] _notification
{
    if( m_ResizeLayoutDepth == 0 && !self.inLiveResize )
        [self captureSplitRatioFromSubviews];
}

@end
