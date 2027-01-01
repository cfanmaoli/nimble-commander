// Copyright (C) 2026 Nimble Commander-Fork contributors. Subject to GNU General Public License version 3.
#include "Tests.h"
#include <Config/ConfigImpl.h>
#include <Config/NonPersistentOverwritesStorage.h>
#include <NimbleCommander/Core/ActionsShortcutsManager.h>
#include <NimbleCommander/Core/Theming/ThemesManager.h>
#include <NimbleCommander/States/FilePanels/List/Layout.h>
#include <NimbleCommander/States/FilePanels/List/PanelListView.h>
#include <NimbleCommander/States/FilePanels/PanelOverlay.h>
#include <NimbleCommander/States/FilePanels/PanelView.h>
#include <NimbleCommander/States/FilePanels/Views/FilePanelMainSplitView.h>
#include <cmath>
#include <utility>
#include <vector>

#define PREFIX "FilePanelMainSplitView "

@interface NCTestPanelOverlay : NSObject <NCPanelOverlay>
@property(nonatomic, strong) NSString *overlayIdentifier;
@property(nonatomic, strong) NSView *overlayView;
@property(nonatomic) bool overlayAcceptsFocus;
@property(nonatomic) NCPanelOverlayTabSwitchPolicy overlayTabSwitchPolicy;
@property(nonatomic) bool overlayProtectsSlotFromTransientOverlays;
@property(nonatomic, strong) NSString *overlaySplitRatioKey;
@property(nonatomic) int attachCount;
@property(nonatomic) int ownerChangeCount;
@property(nonatomic) int detachCount;
@property(nonatomic) int teardownCount;
@end

@implementation NCTestPanelOverlay

@synthesize overlayIdentifier;
@synthesize overlayView;
@synthesize overlayAcceptsFocus;
@synthesize overlayTabSwitchPolicy;
@synthesize overlayProtectsSlotFromTransientOverlays;
@synthesize overlaySplitRatioKey;
@synthesize attachCount;
@synthesize ownerChangeCount;
@synthesize detachCount;
@synthesize teardownCount;

- (instancetype)initWithIdentifier:(NSString *)_identifier
{
    self = [super init];
    if( self ) {
        self.overlayIdentifier = _identifier;
        self.overlayView = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 100, 100)];
    }
    return self;
}

- (void)overlayDidAttachToOwner:(PanelController *) [[maybe_unused]] _owner
                         onSide:(NCPanelOverlaySide) [[maybe_unused]] _side
{
    ++self.attachCount;
}

- (void)overlayDidChangeOwner:(PanelController *) [[maybe_unused]] _new_owner
{
    ++self.ownerChangeCount;
}

- (void)overlayDidDetach
{
    ++self.detachCount;
}

- (void)teardownOverlay
{
    ++self.teardownCount;
}

@end

namespace {

constexpr auto g_ConfigJSON = R"({
    "hotkeyOverrides_v1": {},
    "current": "test",
    "themes": {
        "themes_v1": [
            {"themeName": "test"}
        ]
    }
})";

struct SplitViewFixture {
    nc::config::ConfigImpl config{g_ConfigJSON, std::make_shared<nc::config::NonPersistentOverwritesStorage>("")};
    nc::core::ActionsShortcutsManager shortcuts{{}, {}, config};
    nc::ThemesManager themes{config, "current", "themes", true};
    std::vector<__weak FilePanelMainSplitView *> created;

    ~SplitViewFixture()
    {
        @autoreleasepool {
            // AppKit's NSSplitView schedules internal delayed performs on the main RunLoop that retain the split
            // view past the test's autorelease pool. Cancel them and drain the RunLoop so every view unsubscribes
            // from `themes` before `themes` is destroyed.
            for( const auto &weak_split : created ) {
                if( FilePanelMainSplitView *const split = weak_split ) {
                    [NSObject cancelPreviousPerformRequestsWithTarget:split];
                    for( NSView *const sub in split.subviews )
                        [NSObject cancelPreviousPerformRequestsWithTarget:sub];
                }
            }
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0, false);
        }
        for( const auto &weak_split : created )
            CHECK(weak_split == nil);
    }

    FilePanelMainSplitView *Make(NSRect _frame)
    {
        FilePanelMainSplitView *const split = [[FilePanelMainSplitView alloc] initWithFrame:_frame
                                                                    actionsShortcutsManager:shortcuts
                                                                              themesManager:themes];
        created.emplace_back(split);
        return split;
    }
};

double LeftWidth(FilePanelMainSplitView *_split)
{
    return _split.subviews[0].frame.size.width;
}

double RightWidth(FilePanelMainSplitView *_split)
{
    return _split.subviews[1].frame.size.width;
}

} // namespace

TEST_CASE(PREFIX "Maintains exact 50/50 split without drift across repeated odd/even resizes")
{
    SplitViewFixture f;
    @autoreleasepool {
        FilePanelMainSplitView *const split = f.Make(NSMakeRect(0, 0, 1001, 600));
        REQUIRE(LeftWidth(split) == 500.);
        REQUIRE(RightWidth(split) == 500.);
        REQUIRE(split.splitRatio == Catch::Approx(0.5));

        for( int w = 1001; w <= 1120; ++w ) {
            [split setFrameSize:NSMakeSize(w, 600)];
            CHECK(std::abs(LeftWidth(split) - RightWidth(split)) <= 1.);
            CHECK(LeftWidth(split) + split.dividerThickness + RightWidth(split) == static_cast<double>(w));
            CHECK(split.subviews[1].frame.origin.x == LeftWidth(split) + split.dividerThickness);
            CHECK(std::floor(LeftWidth(split)) == LeftWidth(split));
        }
        for( int w = 1120; w >= 720; w -= 3 ) {
            [split setFrameSize:NSMakeSize(w, 600)];
            CHECK(std::abs(LeftWidth(split) - RightWidth(split)) <= 1.);
            CHECK(LeftWidth(split) + split.dividerThickness + RightWidth(split) == static_cast<double>(w));
        }

        [split setFrameSize:NSMakeSize(1001, 600)];
        CHECK(LeftWidth(split) == 500.);
        CHECK(RightWidth(split) == 500.);
        CHECK(split.splitRatio == Catch::Approx(0.5));
    }
}

TEST_CASE(PREFIX "Preserves custom split ratio inside an Auto Layout window and recovers after min-width clamping")
{
    SplitViewFixture f;
    @autoreleasepool {
        NSWindow *const window =
            [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 1001, 600)
                                        styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskResizable
                                          backing:NSBackingStoreBuffered
                                            defer:NO];
        window.releasedWhenClosed = NO;
        FilePanelMainSplitView *const split = f.Make(NSZeroRect);
        split.translatesAutoresizingMaskIntoConstraints = NO;
        [window.contentView addSubview:split];
        [NSLayoutConstraint activateConstraints:@[
            [split.leadingAnchor constraintEqualToAnchor:window.contentView.leadingAnchor],
            [split.trailingAnchor constraintEqualToAnchor:window.contentView.trailingAnchor],
            [split.topAnchor constraintEqualToAnchor:window.contentView.topAnchor],
            [split.bottomAnchor constraintEqualToAnchor:window.contentView.bottomAnchor],
        ]];
        [window layoutIfNeeded];

        REQUIRE(LeftWidth(split) == 500.);
        REQUIRE(RightWidth(split) == 500.);

        // User moves divider to 30% (300 of 1000 available points).
        [split setPosition:300. ofDividerAtIndex:0];
        [window layoutIfNeeded];
        REQUIRE(LeftWidth(split) == 300.);
        REQUIRE(RightWidth(split) == 700.);
        REQUIRE(split.splitRatio == Catch::Approx(0.3));

        // Resizing the real NSWindow must preserve the 30/70 ratio and never snap back to 50/50.
        for( const double w : {1201., 1202., 851., 1401., 900., 1001.} ) {
            [window setContentSize:NSMakeSize(w, 600)];
            [window layoutIfNeeded];
            const double available = w - split.dividerThickness;
            CHECK(LeftWidth(split) == std::round(available * 0.3));
            CHECK(RightWidth(split) == available - LeftWidth(split));
            CHECK(split.splitRatio == Catch::Approx(0.3));
        }

        // Shrink narrow enough to hit g_MinPanelWidth (120 pt) on the left panel.
        [window setContentSize:NSMakeSize(261., 600)];
        [window layoutIfNeeded];
        CHECK(LeftWidth(split) == 120.);
        CHECK(RightWidth(split) == 140.);
        CHECK(split.splitRatio == Catch::Approx(0.3));

        // Widening back must restore the exact 30/70 split.
        [window setContentSize:NSMakeSize(1001., 600)];
        [window layoutIfNeeded];
        CHECK(LeftWidth(split) == 300.);
        CHECK(RightWidth(split) == 700.);
        [split removeFromSuperview];
        [window close];
    }
}

TEST_CASE(PREFIX "Dual-pane only: refuses collapsing and clamps divider movement at minimum width")
{
    SplitViewFixture f;
    @autoreleasepool {
        FilePanelMainSplitView *const split = f.Make(NSMakeRect(0, 0, 401, 600));
        CHECK([split splitView:split canCollapseSubview:split.subviews[0]] == NO);
        CHECK([split splitView:split canCollapseSubview:split.subviews[1]] == NO);

        // Moving divider past the left minimum clamps at 120 pt and never collapses.
        [split setPosition:10. ofDividerAtIndex:0];
        CHECK(LeftWidth(split) == 120.);
        CHECK(RightWidth(split) == 280.);
        CHECK(!split.subviews[0].hidden);
        CHECK(split.splitRatio == Catch::Approx(120. / 400.));

        // Moving divider past the right minimum clamps right panel at 120 pt and never collapses.
        [split setPosition:390. ofDividerAtIndex:0];
        CHECK(LeftWidth(split) == 280.);
        CHECK(RightWidth(split) == 120.);
        CHECK(!split.subviews[1].hidden);
        CHECK(split.splitRatio == Catch::Approx(280. / 400.));
    }
}

TEST_CASE(PREFIX "Snapping divider to center restores exact 0.5 ratio even on odd widths")
{
    SplitViewFixture f;
    @autoreleasepool {
        FilePanelMainSplitView *const split = f.Make(NSMakeRect(0, 0, 1002, 600));
        [split setPosition:300. ofDividerAtIndex:0];
        REQUIRE(split.splitRatio == Catch::Approx(300. / 1001.));

        [split setPosition:505. ofDividerAtIndex:0];
        CHECK(split.splitRatio == Catch::Approx(0.5));

        [split setFrameSize:NSMakeSize(1001., 600)];
        CHECK(LeftWidth(split) == 500.);
        CHECK(RightWidth(split) == 500.);
    }
}

TEST_CASE(PREFIX "NCPanelOverlayHost enforces slot protection, tab policy, independent ratios, and teardown")
{
    SplitViewFixture f;
    @autoreleasepool {
        FilePanelMainSplitView *const split = f.Make(NSMakeRect(0, 0, 1001, 600));
        NCPanelOverlayHost *const host = [[NCPanelOverlayHost alloc] initWithSplitView:split];

        // Customize dual-pane split to 40/60.
        [split setPosition:400. ofDividerAtIndex:0];
        REQUIRE(split.splitRatio == Catch::Approx(0.4));

        // 1. Transient overlay (QuickLook-like) shares dual-pane ratio and dismisses on tab switch.
        NCTestPanelOverlay *const preview = [[NCTestPanelOverlay alloc] initWithIdentifier:@"preview"];
        preview.overlayAcceptsFocus = false;
        preview.overlayTabSwitchPolicy = NCPanelOverlayTabSwitchDismiss;
        preview.overlayProtectsSlotFromTransientOverlays = false;

        CHECK([host showOverlay:preview onSide:NCPanelOverlaySideRight owner:nil transient:true]);
        CHECK(host.hasActiveOverlay);
        CHECK(!host.hasFocusableOverlay);
        CHECK(split.isRightOverlayed);
        CHECK(split.splitRatio == Catch::Approx(0.4));
        CHECK(preview.attachCount == 1);

        [host handleTabSwitchToPanel:nil onSide:NCPanelOverlaySideLeft];
        CHECK(!host.hasActiveOverlay);
        CHECK(!split.anyOverlayed);
        CHECK(preview.detachCount == 1);

        // 2. Persistent overlay with independent split ratio (defaults to 50/50 per side).
        NCTestPanelOverlay *const tree = [[NCTestPanelOverlay alloc] initWithIdentifier:@"directory_tree"];
        tree.overlayAcceptsFocus = true;
        tree.overlayTabSwitchPolicy = NCPanelOverlayTabSwitchFollowOwner;
        tree.overlayProtectsSlotFromTransientOverlays = true;
        tree.overlaySplitRatioKey = @"directory_tree";
        [host setCachedOverlay:tree forIdentifier:@"directory_tree"];

        CHECK([host showOverlay:tree onSide:NCPanelOverlaySideRight owner:nil transient:false]);
        CHECK(host.hasFocusableOverlay);
        CHECK(split.splitRatio == Catch::Approx(0.5));
        CHECK(LeftWidth(split) == 500.);
        CHECK(RightWidth(split) == 500.);

        // Transient overlay must NOT clobber a protected persistent overlay.
        CHECK(!host.allowsTransientOverlay);
        CHECK(![host showOverlay:preview onSide:NCPanelOverlaySideRight owner:nil transient:true]);
        CHECK(host.activeOverlay == tree);

        // User widens tree to 35% (left 65%).
        [split setPosition:650. ofDividerAtIndex:0];
        CHECK(split.splitRatio == Catch::Approx(0.65));

        // dismissTransientOverlayForOwner must leave protected persistent overlay alone.
        [host dismissTransientOverlayForOwner:nil];
        CHECK(host.activeOverlay == tree);

        // Owner-side tab switch must keep FollowOwner overlay open.
        [host handleTabSwitchToPanel:nil onSide:NCPanelOverlaySideLeft];
        CHECK(host.activeOverlay == tree);

        // Dismissing tree restores the exact 40/60 dual-pane ratio.
        [host dismissActiveOverlay];
        CHECK(!host.hasActiveOverlay);
        CHECK(host.allowsTransientOverlay);
        CHECK(split.splitRatio == Catch::Approx(0.4));
        CHECK(LeftWidth(split) == 400.);
        CHECK(RightWidth(split) == 600.);

        // Opening tree on the LEFT side uses the default 50/50 ratio (not 65% from the right side!).
        CHECK([host showOverlay:tree onSide:NCPanelOverlaySideLeft owner:nil transient:false]);
        CHECK(split.splitRatio == Catch::Approx(0.5));
        CHECK(LeftWidth(split) == 500.);

        // Re-opening tree on the RIGHT side restores its remembered 65/35 ratio!
        CHECK([host showOverlay:tree onSide:NCPanelOverlaySideRight owner:nil transient:false]);
        CHECK(split.splitRatio == Catch::Approx(0.65));
        CHECK(LeftWidth(split) == 650.);

        // 3. Cached hidden overlay + active overlay are both torn down cleanly on teardownAllOverlays.
        NCTestPanelOverlay *const collector = [[NCTestPanelOverlay alloc] initWithIdentifier:@"collector"];
        [host setCachedOverlay:collector forIdentifier:@"collector"];
        [host teardownAllOverlays];
        CHECK(!host.hasActiveOverlay);
        CHECK(!split.anyOverlayed);
        CHECK(tree.teardownCount == 1);
        CHECK(collector.teardownCount == 1);
    }
}

#undef PREFIX

@interface NCScrollAnchorTestDataSource : NSObject <NSTableViewDataSource, NSTableViewDelegate>
@property(nonatomic) NSInteger rowCount;
@end

@implementation NCScrollAnchorTestDataSource
@synthesize rowCount;
- (NSInteger)numberOfRowsInTableView:(NSTableView *) [[maybe_unused]] _table_view
{
    return self.rowCount;
}

- (NSView *)tableView:(NSTableView *) [[maybe_unused]] _table_view
    viewForTableColumn:(NSTableColumn *) [[maybe_unused]] _table_column
                   row:(NSInteger) [[maybe_unused]] _row
{
    return [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 100, 20)];
}
@end

TEST_CASE("PanelListView scroll anchor accounts for floating table header")
{
    @autoreleasepool {
        [NSApplication sharedApplication];

        const NSRect frame = NSMakeRect(0, 0, 400, 240);
        NSScrollView *const scroll_view = [[NSScrollView alloc] initWithFrame:frame];
        scroll_view.hasVerticalScroller = true;
        scroll_view.hasHorizontalScroller = true;

        NSTableView *const table_view = [[NSTableView alloc] initWithFrame:frame];
        table_view.rowHeight = 20.0;
        table_view.intercellSpacing = NSMakeSize(0, 0);
        table_view.style = NSTableViewStylePlain;
        NSTableColumn *const col = [[NSTableColumn alloc] initWithIdentifier:@"A"];
        col.width = 600.0; // wider than viewport so horizontal scroll is testable
        [table_view addTableColumn:col];
        NSTableHeaderView *const header_view = [[NSTableHeaderView alloc] initWithFrame:NSMakeRect(0, 0, 400, 24)];
        table_view.headerView = header_view;

        NCScrollAnchorTestDataSource *const ds = [[NCScrollAnchorTestDataSource alloc] init];
        ds.rowCount = 200;
        table_view.dataSource = ds;
        table_view.delegate = ds;
        scroll_view.documentView = table_view;

        NSWindow *const window = [[NSWindow alloc] initWithContentRect:frame
                                                             styleMask:NSWindowStyleMaskTitled
                                                               backing:NSBackingStoreBuffered
                                                                 defer:false];
        window.releasedWhenClosed = false;
        window.contentView = scroll_view;
        [scroll_view layoutSubtreeIfNeeded];
        [table_view reloadData];
        [scroll_view layoutSubtreeIfNeeded];

        const CGFloat header_height = table_view.headerView.bounds.size.height;
        REQUIRE(header_height > 0.0);

        // 1. Anchoring on row 0 ("..") must place it directly below the header (origin.y == -header_height),
        //    NOT at origin.y == 0 where it gets occluded underneath the column header bar.
        nc::panel::ScrollTableRowToTop(scroll_view, table_view, 0);
        CHECK(scroll_view.documentVisibleRect.origin.y == Catch::Approx(-header_height));
        CHECK(nc::panel::TopVisibleTableRow(scroll_view, table_view) == 0);

        // 2. Simulating repeated incremental removals while anchored on row 0 ("..") must keep row 0
        //    visible below the header on every pass without drifting underneath the header.
        for( NSInteger remaining : {180, 120, 40, 5, 1} ) {
            const NSInteger top_before = nc::panel::TopVisibleTableRow(scroll_view, table_view);
            REQUIRE(top_before == 0);
            const NSInteger old_count = ds.rowCount;
            ds.rowCount = remaining;
            [table_view removeRowsAtIndexes:[NSIndexSet indexSetWithIndexesInRange:NSMakeRange(remaining,
                                                                                               old_count - remaining)]
                              withAnimation:NSTableViewAnimationEffectNone];
            [scroll_view layoutSubtreeIfNeeded];
            nc::panel::ScrollTableRowToTop(scroll_view, table_view, top_before);
            CHECK(scroll_view.documentVisibleRect.origin.y == Catch::Approx(-header_height));
            CHECK(nc::panel::TopVisibleTableRow(scroll_view, table_view) == 0);
        }

        // 3. Restore a long list, scroll down to row 30 (with horizontal offset), and verify that
        //    TopVisibleTableRow + ScrollTableRowToTop round-trip with zero upward drift and preserve x.
        ds.rowCount = 200;
        [table_view reloadData];
        [scroll_view layoutSubtreeIfNeeded];

        [scroll_view.contentView scrollPoint:NSMakePoint(75.0, -header_height)];
        nc::panel::ScrollTableRowToTop(scroll_view, table_view, 30);
        const CGFloat row30_y = [table_view rectOfRow:30].origin.y;
        CHECK(scroll_view.documentVisibleRect.origin.y == Catch::Approx(row30_y - header_height));
        CHECK(scroll_view.documentVisibleRect.origin.x == Catch::Approx(75.0));
        CHECK(nc::panel::TopVisibleTableRow(scroll_view, table_view) == 30);

        // Repeating the anchor cycle must stay pinned at row 30 (no 1-row-per-reload upward creep).
        for( int i = 0; i < 5; ++i ) {
            const NSInteger top = nc::panel::TopVisibleTableRow(scroll_view, table_view);
            REQUIRE(top == 30);
            nc::panel::ScrollTableRowToTop(scroll_view, table_view, top);
            CHECK(scroll_view.documentVisibleRect.origin.y == Catch::Approx(row30_y - header_height));
            CHECK(scroll_view.documentVisibleRect.origin.x == Catch::Approx(75.0));
        }

        // 4. Headerless table (headerView == nil) still anchors cleanly at origin.y == 0.
        table_view.headerView = nil;
        [scroll_view layoutSubtreeIfNeeded];
        nc::panel::ScrollTableRowToTop(scroll_view, table_view, 0);
        CHECK(scroll_view.documentVisibleRect.origin.y == Catch::Approx(0.0));
        CHECK(nc::panel::TopVisibleTableRow(scroll_view, table_view) == 0);

        table_view.dataSource = nil;
        table_view.delegate = nil;
        [window close];
    }
}

TEST_CASE("NCPanelOverlayScrollView stays overlay and autohides across legacy resets")
{
    @autoreleasepool {
        [NSApplication sharedApplication];

        const NSRect frame = NSMakeRect(0, 0, 400, 240);
        NCPanelOverlayScrollView *const scroll_view = [[NCPanelOverlayScrollView alloc] initWithFrame:frame];
        CHECK(scroll_view.autohidesScrollers);
        CHECK(scroll_view.scrollerStyle == NSScrollerStyleOverlay);

        scroll_view.hasVerticalScroller = true;
        scroll_view.hasHorizontalScroller = true;
        REQUIRE(scroll_view.verticalScroller != nil);
        REQUIRE(scroll_view.horizontalScroller != nil);
        CHECK(scroll_view.scrollerStyle == NSScrollerStyleOverlay);
        CHECK(scroll_view.verticalScroller.scrollerStyle == NSScrollerStyleOverlay);
        CHECK(scroll_view.horizontalScroller.scrollerStyle == NSScrollerStyleOverlay);

        // Simulate AppKit reverting to legacy scrollers when a mouse is connected.
        scroll_view.scrollerStyle = NSScrollerStyleLegacy;
        CHECK(scroll_view.scrollerStyle == NSScrollerStyleOverlay);
        CHECK(scroll_view.verticalScroller.scrollerStyle == NSScrollerStyleOverlay);
        CHECK(scroll_view.horizontalScroller.scrollerStyle == NSScrollerStyleOverlay);

        NSView *const doc = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 400, 120)];
        scroll_view.documentView = doc;

        NSWindow *const window = [[NSWindow alloc] initWithContentRect:frame
                                                             styleMask:NSWindowStyleMaskTitled
                                                               backing:NSBackingStoreBuffered
                                                                 defer:false];
        window.releasedWhenClosed = false;
        window.contentView = scroll_view;
        [scroll_view layoutSubtreeIfNeeded];

        CHECK(scroll_view.scrollerStyle == NSScrollerStyleOverlay);
        CHECK(scroll_view.contentView.frame.size.width == Catch::Approx(frame.size.width));
        CHECK(scroll_view.contentView.frame.size.height == Catch::Approx(frame.size.height));

        auto find_floating_bars = [&]() -> std::pair<NSView *, NSView *> {
            NSView *vbar = nil;
            NSView *hbar = nil;
            for( NSView *sub in scroll_view.subviews ) {
                if( [NSStringFromClass(sub.class) isEqualToString:@"NCFloatingScrollbar"] ) {
                    if( vbar == nil )
                        vbar = sub;
                    else
                        hbar = sub;
                }
            }
            return {vbar, hbar};
        };

        auto [vbar, hbar] = find_floating_bars();
        REQUIRE(vbar != nil);
        REQUIRE(hbar != nil);

        // No overflow in either axis -> both floating bars stay hidden.
        CHECK(vbar.isHidden);
        CHECK(hbar.isHidden);

        // Vertical overflow only -> only vertical floating bar is shown.
        doc.frame = NSMakeRect(0, 0, 400, 900);
        [scroll_view layoutSubtreeIfNeeded];
        CHECK(!vbar.isHidden);
        CHECK(hbar.isHidden);

        // Horizontal overflow only -> only horizontal floating bar is shown.
        doc.frame = NSMakeRect(0, 0, 700, 120);
        [scroll_view layoutSubtreeIfNeeded];
        CHECK(vbar.isHidden);
        CHECK(!hbar.isHidden);

        // Both axes overflow -> both floating bars are shown and do not collide at the corner.
        doc.frame = NSMakeRect(0, 0, 700, 900);
        [scroll_view layoutSubtreeIfNeeded];
        CHECK(!vbar.isHidden);
        CHECK(!hbar.isHidden);
        CHECK(!NSIntersectsRect(vbar.frame, hbar.frame));
        CHECK(scroll_view.contentView.frame.size.width == Catch::Approx(frame.size.width));
        CHECK(scroll_view.contentView.frame.size.height == Catch::Approx(frame.size.height));

        // Clicks on the upper portion of the horizontal bar strip away from the thumb must pass through.
        const NSPoint off_thumb_upper = NSMakePoint(NSMaxX(hbar.frame) - 10.0, NSMinY(hbar.frame) + 2.0);
        CHECK([hbar hitTest:off_thumb_upper] == nil);
        // Clicks on the thumb pill itself must be captured by the scrollbar.
        const NSPoint on_thumb = NSMakePoint(NSMinX(hbar.frame) + 20.0, NSMaxY(hbar.frame) - 5.0);
        CHECK([hbar hitTest:on_thumb] == hbar);

        // Bordered scroll views inset floating bars inside clip.frame (never over the bezel border).
        scroll_view.borderType = NSBezelBorder;
        [scroll_view layoutSubtreeIfNeeded];
        CHECK(NSContainsRect(scroll_view.contentView.frame, vbar.frame));
        CHECK(NSContainsRect(scroll_view.contentView.frame, hbar.frame));

        [window close];
    }
}

TEST_CASE("NCPanelFilenameHoverController schedules, cancels, and hides cleanly")
{
    @autoreleasepool {
        [NSApplication sharedApplication];

        NSWindow *const window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 320, 120)
                                                             styleMask:NSWindowStyleMaskTitled
                                                               backing:NSBackingStoreBuffered
                                                                 defer:false];
        window.releasedWhenClosed = false;
        NSView *const anchor_a = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 140, 22)];
        NSView *const anchor_b = [[NSView alloc] initWithFrame:NSMakeRect(0, 22, 140, 22)];
        [window.contentView addSubview:anchor_a];
        [window.contentView addSubview:anchor_b];

        NCPanelFilenameHoverController *const hover = NCPanelFilenameHoverController.shared;
        REQUIRE(hover != nil);
        CHECK(hover == NCPanelFilenameHoverController.shared);

        NSFont *const font = [NSFont systemFontOfSize:13.0];
        [hover scheduleForAnchorView:anchor_a filename:@"VeryLongTruncatedExampleFilename_2026_12_18.xlsx" font:font];
        [hover cancelForAnchorView:anchor_b];
        [hover scheduleForAnchorView:anchor_b filename:@"AnotherLongGalleryFilename_2026_12_18.pdf" font:font];
        [hover cancelForAnchorView:anchor_b];
        [hover hideImmediately];

        [window close];
    }
}

TEST_CASE("NCPanelFilenameHoverController places bubble below cursor and flips above near bottom edge")
{
    const NSRect visible = NSMakeRect(8.0, 8.0, 1424.0, 884.0);

    SECTION("Standard mid-screen cursor places bubble below cursor without overlap")
    {
        const NSPoint cursor = NSMakePoint(400.0, 500.0);
        const NSRect frame = [NCPanelFilenameHoverController bubbleFrameForCursorPoint:cursor
                                                                            bubbleSize:NSMakeSize(260.0, 24.0)
                                                                          visibleFrame:visible];
        CHECK(frame.origin.x == 400.0);
        CHECK(NSMaxY(frame) == 478.0);
        CHECK(frame.size.width == 260.0);
        CHECK(frame.size.height == 24.0);
        CHECK(!NSPointInRect(cursor, frame));
        CHECK(NSContainsRect(visible, frame));
    }

    SECTION("Near bottom edge flips single-line bubble above cursor")
    {
        const NSPoint cursor = NSMakePoint(400.0, 30.0);
        const NSRect frame = [NCPanelFilenameHoverController bubbleFrameForCursorPoint:cursor
                                                                            bubbleSize:NSMakeSize(260.0, 24.0)
                                                                          visibleFrame:visible];
        CHECK(frame.origin.x == 400.0);
        CHECK(NSMinY(frame) == 40.0);
        CHECK(!NSPointInRect(cursor, frame));
        CHECK(NSContainsRect(visible, frame));
    }

    SECTION("Near bottom edge flips tall 4-line bubble above cursor")
    {
        const NSPoint cursor = NSMakePoint(400.0, 80.0);
        const NSRect frame = [NCPanelFilenameHoverController bubbleFrameForCursorPoint:cursor
                                                                            bubbleSize:NSMakeSize(520.0, 72.0)
                                                                          visibleFrame:visible];
        CHECK(NSMinY(frame) == 90.0);
        CHECK(!NSPointInRect(cursor, frame));
        CHECK(NSContainsRect(visible, frame));
    }

    SECTION("Near right edge and bottom-right corner clamps horizontally without overlapping cursor")
    {
        const NSPoint cursor = NSMakePoint(1400.0, 32.0);
        const NSRect frame = [NCPanelFilenameHoverController bubbleFrameForCursorPoint:cursor
                                                                            bubbleSize:NSMakeSize(300.0, 28.0)
                                                                          visibleFrame:visible];
        CHECK(NSMaxX(frame) == NSMaxX(visible));
        CHECK(NSMinY(frame) == 42.0);
        CHECK(!NSPointInRect(cursor, frame));
        CHECK(NSContainsRect(visible, frame));
    }

    SECTION("Near left edge clamps horizontally to visible frame left bound")
    {
        const NSPoint cursor = NSMakePoint(2.0, 500.0);
        const NSRect frame = [NCPanelFilenameHoverController bubbleFrameForCursorPoint:cursor
                                                                            bubbleSize:NSMakeSize(220.0, 24.0)
                                                                          visibleFrame:visible];
        CHECK(NSMinX(frame) == NSMinX(visible));
        CHECK(NSMaxY(frame) == 478.0);
        CHECK(NSContainsRect(visible, frame));
    }
}

namespace {

class StubIconRepository final : public nc::vfsicon::IconRepository
{
public:
    bool IsValidSlot(SlotKey) const override { return false; }
    NSImage *AvailableIconForSlot(SlotKey) const override { return nil; }
    NSImage *AvailableIconForListingItem(const VFSListingItem &) const override { return nil; }
    SlotKey Register(const VFSListingItem &) override { return InvalidKey; }
    std::vector<SlotKey> AllSlots() const override { return {}; }
    void Unregister(SlotKey) override {}
    void ScheduleIconProduction(SlotKey, const VFSListingItem &) override {}
    void SetUpdateCallback(std::function<void(SlotKey, NSImage *)>) override {}
    void SetPxSize(int) override {}
};

nc::panel::PanelListViewColumnsLayout
MakeListColumnsLayout(std::initializer_list<std::pair<nc::panel::PanelListViewColumns, short>> _cols)
{
    nc::panel::PanelListViewColumnsLayout layout;
    for( const auto &[kind, width] : _cols ) {
        nc::panel::PanelListViewColumnsLayout::Column c;
        c.kind = kind;
        c.width = width;
        layout.columns.emplace_back(c);
    }
    return layout;
}

int TotalLayoutWidth(const nc::panel::PanelListViewColumnsLayout &_layout)
{
    int sum = 0;
    for( const auto &c : _layout.columns )
        sum += c.width;
    return sum;
}

NSTableView *FindNestedTableView(NSView *_root)
{
    if( [_root isKindOfClass:NSTableView.class] )
        return static_cast<NSTableView *>(_root);
    for( NSView *const sub in _root.subviews ) {
        if( NSTableView *const found = FindNestedTableView(sub) )
            return found;
    }
    return nil;
}

} // namespace

TEST_CASE("NCPanelListView fills trailing viewport gap after startup restore, layout switch, and resize")
{
    using Col = nc::panel::PanelListViewColumns;
    SplitViewFixture f;
    StubIconRepository icons;

    @autoreleasepool {
        [NSApplication sharedApplication];

        SECTION("Saved narrower explicit widths expand primary column when panel grows from 100pt startup frame")
        {
            NSWindow *const window =
                [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 677, 400)
                                            styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskResizable
                                              backing:NSBackingStoreBuffered
                                                defer:false];
            window.releasedWhenClosed = false;

            // Matches AppDelegate+MainWindowCreation allocating PanelView at 100x100 before attaching to window.
            NCPanelListView *const list_view = [[NCPanelListView alloc] initWithFrame:NSMakeRect(0, 0, 100, 100)
                                                                       iconRepository:icons];
            list_view.translatesAutoresizingMaskIntoConstraints = false;
            list_view.columnsLayout = MakeListColumnsLayout({
                {Col::Filename, 366},
                {Col::Size, 90},
                {Col::DateModified, 90},
            });

            [window.contentView addSubview:list_view];
            [NSLayoutConstraint activateConstraints:@[
                [list_view.leadingAnchor constraintEqualToAnchor:window.contentView.leadingAnchor],
                [list_view.trailingAnchor constraintEqualToAnchor:window.contentView.trailingAnchor],
                [list_view.topAnchor constraintEqualToAnchor:window.contentView.topAnchor],
                [list_view.bottomAnchor constraintEqualToAnchor:window.contentView.bottomAnchor],
            ]];
            [window.contentView layoutSubtreeIfNeeded];

            auto after_launch = list_view.columnsLayout;
            REQUIRE(after_launch.columns.size() == 3);
            CHECK(after_launch.columns[0].width == 497);
            CHECK(after_launch.columns[1].width == 90);
            CHECK(after_launch.columns[2].width == 90);
            CHECK(TotalLayoutWidth(after_launch) == 677);

            // Subsequent window resizes (wider, narrower, back) keep filling the viewport with zero trailing gap.
            [window setContentSize:NSMakeSize(800, 400)];
            [window.contentView layoutSubtreeIfNeeded];
            auto wider = list_view.columnsLayout;
            CHECK(wider.columns[0].width == 620);
            CHECK(wider.columns[1].width == 90);
            CHECK(wider.columns[2].width == 90);
            CHECK(TotalLayoutWidth(wider) == 800);

            [window setContentSize:NSMakeSize(520, 400)];
            [window.contentView layoutSubtreeIfNeeded];
            auto narrower = list_view.columnsLayout;
            CHECK(narrower.columns[0].width == 340);
            CHECK(narrower.columns[1].width == 90);
            CHECK(narrower.columns[2].width == 90);
            CHECK(TotalLayoutWidth(narrower) == 520);

            [window setContentSize:NSMakeSize(677, 400)];
            [window.contentView layoutSubtreeIfNeeded];
            auto restored = list_view.columnsLayout;
            CHECK(restored.columns[0].width == 497);
            CHECK(TotalLayoutWidth(restored) == 677);

            [window close];
        }

        SECTION("Default primary width (-1) set at zero frame fits cleanly once laid out in narrow or wide viewport")
        {
            for( const CGFloat target_width : {300.0, 677.0} ) {
                NSWindow *const window =
                    [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, target_width, 400)
                                                styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskResizable
                                                  backing:NSBackingStoreBuffered
                                                    defer:false];
                window.releasedWhenClosed = false;

                NCPanelListView *const list_view = [[NCPanelListView alloc] initWithFrame:NSZeroRect
                                                                           iconRepository:icons];
                list_view.translatesAutoresizingMaskIntoConstraints = false;
                list_view.columnsLayout = MakeListColumnsLayout({
                    {Col::Filename, -1},
                    {Col::Size, -1},
                    {Col::DateModified, -1},
                });

                [window.contentView addSubview:list_view];
                [NSLayoutConstraint activateConstraints:@[
                    [list_view.leadingAnchor constraintEqualToAnchor:window.contentView.leadingAnchor],
                    [list_view.trailingAnchor constraintEqualToAnchor:window.contentView.trailingAnchor],
                    [list_view.topAnchor constraintEqualToAnchor:window.contentView.topAnchor],
                    [list_view.bottomAnchor constraintEqualToAnchor:window.contentView.bottomAnchor],
                ]];
                [window.contentView layoutSubtreeIfNeeded];

                const auto layout = list_view.columnsLayout;
                REQUIRE(layout.columns.size() == 3);
                CHECK(TotalLayoutWidth(layout) == static_cast<int>(target_width));

                [window close];
            }
        }

        SECTION("Layout switch, adding/removing columns via header menu, and manual resize preservation")
        {
            NSWindow *const window =
                [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 667, 400)
                                            styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskResizable
                                              backing:NSBackingStoreBuffered
                                                defer:false];
            window.releasedWhenClosed = false;

            NCPanelListView *const list_view = [[NCPanelListView alloc] initWithFrame:NSMakeRect(0, 0, 667, 400)
                                                                       iconRepository:icons];
            list_view.translatesAutoresizingMaskIntoConstraints = false;
            [window.contentView addSubview:list_view];
            [NSLayoutConstraint activateConstraints:@[
                [list_view.leadingAnchor constraintEqualToAnchor:window.contentView.leadingAnchor],
                [list_view.trailingAnchor constraintEqualToAnchor:window.contentView.trailingAnchor],
                [list_view.topAnchor constraintEqualToAnchor:window.contentView.topAnchor],
                [list_view.bottomAnchor constraintEqualToAnchor:window.contentView.bottomAnchor],
            ]];
            [window.contentView layoutSubtreeIfNeeded];

            NSTableView *const table = FindNestedTableView(list_view);
            REQUIRE(table != nil);
            REQUIRE(table.headerView != nil);

            // Start with 3 columns filling 100% of the 667pt viewport (487 + 90 + 90 = 667).
            list_view.columnsLayout = MakeListColumnsLayout({
                {Col::Filename, 487},
                {Col::Size, 90},
                {Col::DateModified, 90},
            });
            CHECK(TotalLayoutWidth(list_view.columnsLayout) == 667);

            auto toggle_column = [&](NSString *_ident) {
                NSMenu *const menu = [list_view columnsSelectionMenu];
                NSMenuItem *target_item = nil;
                for( NSMenuItem *const item in menu.itemArray ) {
                    if( [item.identifier isEqualToString:_ident] ) {
                        target_item = item;
                        break;
                    }
                }
                REQUIRE(target_item != nil);
                [NSApp sendAction:target_item.action to:list_view from:target_item];
                [window.contentView layoutSubtreeIfNeeded];
            };

            // Adding Date Created ('C', default 86pt) shrinks Name (487 -> 401) so the new column is visible in header.
            toggle_column(@"C");
            auto after_created = list_view.columnsLayout;
            REQUIRE(after_created.columns.size() == 4);
            CHECK(after_created.columns[0].width == 401);
            CHECK(after_created.columns[1].width == 90);
            CHECK(after_created.columns[2].width == 90);
            CHECK(after_created.columns[3].kind == Col::DateCreated);
            CHECK(TotalLayoutWidth(after_created) == 667);
            CHECK(NSContainsRect(table.headerView.visibleRect, [table.headerView headerRectOfColumn:3]));

            // Adding Extension ('G', default 60pt) shrinks Name (401 -> 341) so all 5 columns are visible in header.
            toggle_column(@"G");
            auto after_ext = list_view.columnsLayout;
            REQUIRE(after_ext.columns.size() == 5);
            CHECK(after_ext.columns[0].width == 341);
            CHECK(after_ext.columns[4].kind == Col::Extension);
            CHECK(TotalLayoutWidth(after_ext) == 667);
            CHECK(NSContainsRect(table.headerView.visibleRect, [table.headerView headerRectOfColumn:4]));

            // Removing Extension expands Name back (341 -> 401) with zero trailing blank gap.
            toggle_column(@"G");
            auto after_remove = list_view.columnsLayout;
            REQUIRE(after_remove.columns.size() == 4);
            CHECK(after_remove.columns[0].width == 401);
            CHECK(TotalLayoutWidth(after_remove) == 667);

            // Applying a layout saved from a wider monitor fits Name to current viewport instead of hiding columns.
            list_view.columnsLayout = MakeListColumnsLayout({
                {Col::Filename, 700},
                {Col::Size, 90},
                {Col::DateModified, 90},
            });
            auto fitted_wide = list_view.columnsLayout;
            CHECK(fitted_wide.columns[0].width == 487);
            CHECK(TotalLayoutWidth(fitted_wide) == 667);
            CHECK(NSContainsRect(table.headerView.visibleRect, [table.headerView headerRectOfColumn:2]));

            // Manual column widening (horizontal scroll) and narrowing survive layout passes at unchanged width.
            table.tableColumns.firstObject.width = 700;
            list_view.needsLayout = true;
            [window.contentView layoutSubtreeIfNeeded];
            CHECK(list_view.columnsLayout.columns[0].width == 700);

            table.tableColumns.firstObject.width = 350;
            list_view.needsLayout = true;
            [window.contentView layoutSubtreeIfNeeded];
            CHECK(list_view.columnsLayout.columns[0].width == 350);

            // In a narrow viewport where min widths overflow, adding a column clamps Name to minWidth and scrolls it
            // into view in the header bar.
            [window setContentSize:NSMakeSize(300, 400)];
            [window.contentView layoutSubtreeIfNeeded];
            toggle_column(@"C"); // adds DateCreated -> 100 + 90 + 90 + 86 = 366 > 300
            auto narrow_added = list_view.columnsLayout;
            REQUIRE(narrow_added.columns.size() == 4);
            CHECK(narrow_added.columns[0].width == 100);
            CHECK(NSContainsRect(table.headerView.visibleRect, [table.headerView headerRectOfColumn:3]));

            [window close];
        }
    }
}
