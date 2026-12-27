// Copyright (C) 2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#include <Cocoa/Cocoa.h>
#include <QuartzCore/QuartzCore.h>
#include <Panel/UI/PanelTabBarView.h>
#include <objc/message.h>
#include <vector>
#include "../Tests.h"

#define PREFIX "NCPanelTabBarView "

@interface NCTestTabBarDelegate : NSObject <NCPanelTabBarViewDelegate>
@property(nonatomic, strong) NSMutableArray<NSTabViewItem *> *closedItems;
@end

@implementation NCTestTabBarDelegate
@synthesize closedItems = _closedItems;
- (instancetype)init
{
    self = [super init];
    if( self ) {
        _closedItems = [NSMutableArray array];
    }
    return self;
}

- (void)tabView:(NSTabView *) [[maybe_unused]] tabView didCloseTabViewItem:(NSTabViewItem *)tabViewItem
{
    [_closedItems addObject:tabViewItem];
}
@end

namespace {

NSScrollView *FindFirstScrollView(NSView *_root)
{
    if( [_root isKindOfClass:NSScrollView.class] )
        return static_cast<NSScrollView *>(_root);
    for( NSView *sub in _root.subviews ) {
        if( NSScrollView *const found = FindFirstScrollView(sub) )
            return found;
    }
    return nil;
}

NSCollectionView *FindFirstCollectionView(NSView *_root)
{
    if( [_root isKindOfClass:NSCollectionView.class] )
        return static_cast<NSCollectionView *>(_root);
    for( NSView *sub in _root.subviews ) {
        if( NSCollectionView *const found = FindFirstCollectionView(sub) )
            return found;
    }
    return nil;
}

void FlushLayout(NSWindow *_window, NSView *_view)
{
    [_view layoutSubtreeIfNeeded];
    [_window.contentView layoutSubtreeIfNeeded];
    [_window displayIfNeeded];
    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.01, false);
    [_view layoutSubtreeIfNeeded];
}

void PumpMainLoop()
{
    __block bool drained = false;
    dispatch_async(dispatch_get_main_queue(), ^{
      drained = true;
    });
    for( int i = 0; i < 50 && !drained; ++i ) {
        [NSRunLoop.mainRunLoop runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.005]];
    }
}

struct TabBarFixture {
    NSWindow *window = nil;
    NSTabView *tab_view = nil;
    NCPanelTabBarView *bar = nil;
    NCTestTabBarDelegate *delegate = nil;

    explicit TabBarFixture(CGFloat _width = 624.0)
    {
        [NSApplication sharedApplication];
        window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, _width, 120)
                                             styleMask:NSWindowStyleMaskTitled
                                               backing:NSBackingStoreBuffered
                                                 defer:NO];
        window.releasedWhenClosed = NO;

        tab_view = [[NSTabView alloc] initWithFrame:NSMakeRect(0, 0, _width, 96)];
        tab_view.tabViewType = NSNoTabsNoBorder;

        bar = [[NCPanelTabBarView alloc] initWithFrame:NSMakeRect(0, 96, _width, 24)];
        bar.translatesAutoresizingMaskIntoConstraints = NO;
        bar.tabView = tab_view;
        delegate = [[NCTestTabBarDelegate alloc] init];
        bar.delegate = delegate;
        tab_view.delegate = bar;

        [window.contentView addSubview:bar];
        [NSLayoutConstraint activateConstraints:@[
            [bar.leadingAnchor constraintEqualToAnchor:window.contentView.leadingAnchor],
            [bar.trailingAnchor constraintEqualToAnchor:window.contentView.trailingAnchor],
            [bar.topAnchor constraintEqualToAnchor:window.contentView.topAnchor],
            [bar.heightAnchor constraintEqualToConstant:24.0],
        ]];
        FlushLayout(window, bar);
    }

    NSTabViewItem *AddTab(NSString *_label, NSString *_tooltip = nil)
    {
        NSTabViewItem *const item = [[NSTabViewItem alloc] initWithIdentifier:nil];
        item.label = _label;
        item.toolTip = _tooltip;
        item.view = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 100, 100)];
        [tab_view addTabViewItem:item];
        return item;
    }

    ~TabBarFixture()
    {
        tab_view.delegate = nil;
        bar.delegate = nil;
        bar.tabView = nil;
        [bar removeFromSuperview];
        [window close];
    }
};

} // namespace

TEST_CASE(PREFIX "equal split when fitting, 120pt overflow without oscillation, and 0-item safety")
{
    @autoreleasepool {
        TabBarFixture fx(624.0); // 624 - 24 (add button chrome) = 600pt strip width
        NSCollectionView *const cv = FindFirstCollectionView(fx.bar);
        REQUIRE(cv != nil);
        NSButton *const overflow = fx.bar.overflowTabsButton;
        REQUIRE(overflow != nil);

        // 0 items: must not divide by zero
        [fx.bar reloadTabs];
        FlushLayout(fx.window, fx.bar);
        CHECK(overflow.hidden == YES);
        const auto zero_delegate = static_cast<id<NSCollectionViewDelegateFlowLayout>>(static_cast<id>(fx.bar));
        const NSSize zero_sz = [zero_delegate collectionView:cv
                                                      layout:cv.collectionViewLayout
                                      sizeForItemAtIndexPath:[NSIndexPath indexPathForItem:0 inSection:0]];
        CHECK(zero_sz.width == Catch::Approx(120.0));

        // 5 tabs fit exactly in 600pt (5 * 120 = 600)
        for( int i = 0; i < 5; ++i )
            fx.AddTab([NSString stringWithFormat:@"T%d", i]);
        [fx.bar reloadTabs];
        FlushLayout(fx.window, fx.bar);
        CHECK(overflow.hidden == YES);
        const NSSize fit_sz = [zero_delegate collectionView:cv
                                                     layout:cv.collectionViewLayout
                                     sizeForItemAtIndexPath:[NSIndexPath indexPathForItem:0 inSection:0]];
        CHECK(fit_sz.width == Catch::Approx(120.0));

        // 3 tabs expand equally across 600pt
        fx.tab_view.tabViewItems =
            @[fx.tab_view.tabViewItems[0], fx.tab_view.tabViewItems[1], fx.tab_view.tabViewItems[2]];
        [fx.bar reloadTabs];
        FlushLayout(fx.window, fx.bar);
        CHECK(overflow.hidden == YES);
        const NSSize wide_sz = [zero_delegate collectionView:cv
                                                      layout:cv.collectionViewLayout
                                      sizeForItemAtIndexPath:[NSIndexPath indexPathForItem:0 inSection:0]];
        CHECK(wide_sz.width == Catch::Approx(200.0));

        // 6 tabs overflow 600pt (6 * 120 = 720 > 600) and stay stable across repeated layouts
        fx.AddTab(@"T3");
        fx.AddTab(@"T4");
        fx.AddTab(@"T5");
        [fx.bar reloadTabs];
        FlushLayout(fx.window, fx.bar);
        CHECK(overflow.hidden == NO);
        FlushLayout(fx.window, fx.bar);
        CHECK(overflow.hidden == NO);
        const NSSize over_sz = [zero_delegate collectionView:cv
                                                      layout:cv.collectionViewLayout
                                      sizeForItemAtIndexPath:[NSIndexPath indexPathForItem:0 inSection:0]];
        CHECK(over_sz.width == Catch::Approx(120.0));

        // Expanding window above threshold hides overflow button again
        [fx.window setContentSize:NSMakeSize(760.0, 120.0)];
        FlushLayout(fx.window, fx.bar);
        CHECK(overflow.hidden == YES);
    }
}

TEST_CASE(PREFIX "selecting off-screen tab scrolls horizontally into view")
{
    @autoreleasepool {
        TabBarFixture fx(500.0);
        NSScrollView *const sv = FindFirstScrollView(fx.bar);
        NSCollectionView *const cv = FindFirstCollectionView(fx.bar);
        REQUIRE(sv != nil);
        REQUIRE(cv != nil);

        NSMutableArray<NSTabViewItem *> *const items = [NSMutableArray array];
        for( int i = 0; i < 10; ++i )
            [items addObject:fx.AddTab([NSString stringWithFormat:@"Tab%d", i])];
        [fx.bar reloadTabs];
        [fx.bar selectTabViewItem:items[0]];
        FlushLayout(fx.window, fx.bar);
        CHECK(sv.contentView.bounds.origin.x == Catch::Approx(0.0).margin(1.0));

        // Selecting the last tab must scroll right to reveal it
        [fx.bar selectTabViewItem:items[9]];
        FlushLayout(fx.window, fx.bar);
        NSCollectionViewLayoutAttributes *const last_attrs =
            [cv.collectionViewLayout layoutAttributesForItemAtIndexPath:[NSIndexPath indexPathForItem:9 inSection:0]];
        REQUIRE(last_attrs != nil);
        const NSRect vis_after_last = sv.contentView.bounds;
        CHECK(NSMaxX(last_attrs.frame) <= NSMaxX(vis_after_last) + 1.0);
        CHECK(vis_after_last.origin.x > 50.0);

        // Selecting the first tab scrolls back to the leading edge
        [fx.bar selectTabViewItem:items[0]];
        FlushLayout(fx.window, fx.bar);
        CHECK(sv.contentView.bounds.origin.x == Catch::Approx(0.0).margin(1.0));
    }
}

TEST_CASE(PREFIX "closes off-screen tabs via model API, preserves last tab, and updates overflow")
{
    @autoreleasepool {
        TabBarFixture fx(400.0);
        NSMutableArray<NSTabViewItem *> *const items = [NSMutableArray array];
        for( int i = 0; i < 12; ++i )
            [items addObject:fx.AddTab([NSString stringWithFormat:@"Tab%d", i])];
        [fx.bar reloadTabs];
        [fx.bar selectTabViewItem:items[0]];
        FlushLayout(fx.window, fx.bar);
        REQUIRE(fx.bar.overflowTabsButton.hidden == NO);

        // Close a far off-screen tab that has no materialized collection view cell
        NSTabViewItem *const offscreen = items[11];
        CHECK([fx.bar closeButtonOfTabViewItem:offscreen] == nil);
        [fx.bar closeTabViewItem:offscreen];
        FlushLayout(fx.window, fx.bar);
        CHECK(fx.bar.numberOfTabViewItems == 11);
        CHECK(fx.delegate.closedItems.count == 1);
        CHECK(fx.delegate.closedItems[0] == offscreen);

        // Close all remaining tabs in bulk (including duplicates and the keeper to ensure >= 1 remains)
        NSMutableArray<NSTabViewItem *> *const bulk = [NSMutableArray array];
        for( int i = 0; i < 11; ++i )
            [bulk addObject:items[i]];
        [bulk addObject:items[1]];
        [fx.bar closeTabViewItems:bulk];
        FlushLayout(fx.window, fx.bar);
        CHECK(fx.bar.numberOfTabViewItems == 1);
        CHECK(fx.delegate.closedItems.count == 11);
        CHECK(fx.bar.overflowTabsButton.hidden == YES);

        // Attempting to close the last remaining tab is a no-op
        NSTabViewItem *const last = fx.tab_view.tabViewItems[0];
        [fx.bar closeTabViewItem:last];
        CHECK(fx.bar.numberOfTabViewItems == 1);
        CHECK(fx.delegate.closedItems.count == 11);
    }
}

TEST_CASE(PREFIX "vertical scroll wheel scrolls horizontally and updates edge fade mask")
{
    @autoreleasepool {
        TabBarFixture fx(400.0);
        NSScrollView *const sv = FindFirstScrollView(fx.bar);
        REQUIRE(sv != nil);
        for( int i = 0; i < 10; ++i )
            fx.AddTab([NSString stringWithFormat:@"Tab%d", i]);
        [fx.bar reloadTabs];
        [fx.bar selectTabViewItem:fx.tab_view.tabViewItems[0]];
        FlushLayout(fx.window, fx.bar);

        // At left edge: right fade only (3 gradient stops)
        REQUIRE(sv.layer.mask != nil);
        auto *mask = static_cast<CAGradientLayer *>(sv.layer.mask);
        CHECK(mask.colors.count == 3);
        CHECK(mask.locations[0].doubleValue == Catch::Approx(0.0));
        CHECK(mask.locations[2].doubleValue == Catch::Approx(1.0));

        // Vertical scroll wheel scrolls right into the middle -> both fades (4 gradient stops)
        const CGEventRef cg_mid = CGEventCreateScrollWheelEvent(nullptr, kCGScrollEventUnitLine, 1, -4);
        REQUIRE(cg_mid != nullptr);
        NSEvent *const ev_mid = [NSEvent eventWithCGEvent:cg_mid];
        CFRelease(cg_mid);
        REQUIRE(ev_mid != nil);
        [sv scrollWheel:ev_mid];
        FlushLayout(fx.window, fx.bar);
        CHECK(sv.contentView.bounds.origin.x > 0.5);
        REQUIRE(sv.layer.mask != nil);
        mask = static_cast<CAGradientLayer *>(sv.layer.mask);
        CHECK(mask.colors.count == 4);

        // Scroll to the very end -> left fade only (3 gradient stops, second location < 0.5)
        [fx.bar selectTabViewItem:fx.tab_view.tabViewItems[9]];
        FlushLayout(fx.window, fx.bar);
        REQUIRE(sv.layer.mask != nil);
        mask = static_cast<CAGradientLayer *>(sv.layer.mask);
        CHECK(mask.colors.count == 3);
        CHECK(mask.locations[1].doubleValue < 0.5);

        // Expand window so everything fits -> fade mask cleared
        [fx.window setContentSize:NSMakeSize(1400.0, 120.0)];
        FlushLayout(fx.window, fx.bar);
        CHECK(sv.layer.mask == nil);
    }
}

TEST_CASE(PREFIX "propagates toolTip, builds pure default overflow menu, and tears down cleanly")
{
    __weak NCPanelTabBarView *weak_bar = nil;
    @autoreleasepool {
        TabBarFixture fx(400.0);
        weak_bar = fx.bar;
        NSCollectionView *const cv = FindFirstCollectionView(fx.bar);
        REQUIRE(cv != nil);

        NSMutableArray<NSTabViewItem *> *const items = [NSMutableArray array];
        for( int i = 0; i < 6; ++i ) {
            [items addObject:fx.AddTab([NSString stringWithFormat:@"Dir%d", i],
                                       [NSString stringWithFormat:@"/tmp/path/Dir%d", i])];
        }
        [fx.bar reloadTabs];
        [fx.bar selectTabViewItem:items[2]];
        FlushLayout(fx.window, fx.bar);

        NSCollectionViewItem *const cell0 = [cv itemAtIndexPath:[NSIndexPath indexPathForItem:0 inSection:0]];
        REQUIRE(cell0 != nil);
        CHECK([cell0.view.toolTip isEqualToString:@"/tmp/path/Dir0"]);

        items[0].toolTip = @"/tmp/updated/Dir0";
        PumpMainLoop();
        CHECK([cell0.view.toolTip isEqualToString:@"/tmp/updated/Dir0"]);

        NSMenu *const menu = reinterpret_cast<NSMenu *(*)(id, SEL, NSTabView *)>(objc_msgSend)(
            fx.bar, NSSelectorFromString(@"buildDefaultOverflowMenuFor:"), fx.tab_view);
        REQUIRE(menu != nil);
        CHECK(menu.itemArray.count == 6);
        CHECK(menu.itemArray[2].state == NSControlStateValueOn);
        CHECK(menu.itemArray[0].state == NSControlStateValueOff);
        for( NSMenuItem *mi in menu.itemArray )
            CHECK_FALSE(mi.isSeparatorItem);

        // Selecting an item from the overflow menu switches the active tab
        NSMenuItem *const target = menu.itemArray[5];
        [NSApp sendAction:target.action to:target.target from:target];
        CHECK(fx.bar.selectedTabViewItem == items[5]);
    }
    PumpMainLoop();
    CHECK(weak_bar == nil);
}

#undef PREFIX
