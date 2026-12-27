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

TEST_CASE(PREFIX "hover close button survives shrinking from overflow back to fitting and cell reuse")
{
    auto send_mouse = [](NSScrollView *_sv, NSWindow *_win, NSEventType _type, NSPoint _pt_in_window) {
        NSEvent *ev = nil;
        if( _type == NSEventTypeMouseEntered || _type == NSEventTypeMouseExited ) {
            ev = [NSEvent enterExitEventWithType:_type
                                        location:_pt_in_window
                                   modifierFlags:0
                                       timestamp:0
                                    windowNumber:_win.windowNumber
                                         context:nil
                                     eventNumber:0
                                  trackingNumber:0
                                        userData:nullptr];
        }
        else {
            ev = [NSEvent mouseEventWithType:_type
                                    location:_pt_in_window
                               modifierFlags:0
                                   timestamp:0
                                windowNumber:_win.windowNumber
                                     context:nil
                                 eventNumber:0
                                  clickCount:0
                                    pressure:0.0f];
        }
        REQUIRE(ev != nil);
        if( _type == NSEventTypeMouseEntered )
            [_sv mouseEntered:ev];
        else if( _type == NSEventTypeMouseMoved )
            [_sv mouseMoved:ev];
        else if( _type == NSEventTypeMouseExited )
            [_sv mouseExited:ev];
    };

    auto center_in_window = [](NSView *_view) {
        const NSRect b = _view.bounds;
        return [_view convertPoint:NSMakePoint(NSMidX(b), NSMidY(b)) toView:nil];
    };

    @autoreleasepool {
        TabBarFixture fx(624.0); // 600pt strip -> 5 tabs fit at 120pt; 7 tabs overflow
        NSScrollView *const sv = FindFirstScrollView(fx.bar);
        NSCollectionView *const cv = FindFirstCollectionView(fx.bar);
        REQUIRE(sv != nil);
        REQUIRE(cv != nil);

        NSMutableArray<NSTabViewItem *> *const items = [NSMutableArray array];
        for( int i = 0; i < 7; ++i )
            [items addObject:fx.AddTab([NSString stringWithFormat:@"T%d", i])];
        [fx.bar reloadTabs];
        [fx.bar selectTabViewItem:items[6]];
        FlushLayout(fx.window, fx.bar);
        REQUIRE(fx.bar.overflowTabsButton.hidden == NO);

        NSButton *const btn6 = [fx.bar closeButtonOfTabViewItem:items[6]];
        REQUIRE(btn6 != nil);
        NSView *const cell6_view = btn6.superview;
        REQUIRE(cell6_view != nil);
        const NSPoint hover_pt = center_in_window(cell6_view);

        send_mouse(sv, fx.window, NSEventTypeMouseEntered, hover_pt);
        send_mouse(sv, fx.window, NSEventTypeMouseMoved, hover_pt);
        CHECK(btn6.hidden == NO);
        for( int i = 0; i < 6; ++i ) {
            if( NSButton *const b = [fx.bar closeButtonOfTabViewItem:items[i]] )
                CHECK(b.hidden == YES);
        }

        // Close T6, T5, T4 one by one while keeping the pointer stationary at hover_pt (7 -> 6 -> 5 -> 4).
        for( int closing = 6; closing >= 4; --closing ) {
            [fx.bar closeTabViewItem:items[closing]];
            FlushLayout(fx.window, fx.bar);
            const NSPoint pt_in_cv = [cv convertPoint:hover_pt fromView:nil];
            NSIndexPath *const hit_ip = [cv indexPathForItemAtPoint:pt_in_cv];
            REQUIRE(hit_ip != nil);
            NSTabViewItem *const hit_tab = fx.tab_view.tabViewItems[hit_ip.item];
            NSButton *const hit_btn = [fx.bar closeButtonOfTabViewItem:hit_tab];
            REQUIRE(hit_btn != nil);
            CHECK(hit_btn.hidden == NO);
        }

        // Overflow collapsed and scroll offset clamped back to 0.
        CHECK(fx.bar.overflowTabsButton.hidden == YES);
        CHECK(sv.contentView.bounds.origin.x == Catch::Approx(0.0).margin(0.5));

        // Sweep across all 4 remaining tabs (including previously off-screen T0 and rightmost T3).
        for( int i = 0; i < 4; ++i ) {
            NSButton *const btn = [fx.bar closeButtonOfTabViewItem:items[i]];
            REQUIRE(btn != nil);
            const NSPoint pt = center_in_window(btn.superview);
            send_mouse(sv, fx.window, NSEventTypeMouseMoved, pt);
            for( int j = 0; j < 4; ++j ) {
                NSButton *const other = [fx.bar closeButtonOfTabViewItem:items[j]];
                REQUIRE(other != nil);
                CHECK(other.hidden == (j != i));
            }
        }

        // Hover directly over close button to trigger hover icon, then exit scroll view to reset.
        NSButton *const btn2 = [fx.bar closeButtonOfTabViewItem:items[2]];
        REQUIRE(btn2 != nil);
        NSImage *const default_img = btn2.image;
        send_mouse(sv, fx.window, NSEventTypeMouseMoved, center_in_window(btn2.superview));
        CHECK(btn2.hidden == NO);
        send_mouse(sv, fx.window, NSEventTypeMouseMoved, center_in_window(btn2));
        CHECK(btn2.image != default_img);
        send_mouse(sv, fx.window, NSEventTypeMouseExited, NSMakePoint(-10, -10));
        for( int j = 0; j < 4; ++j )
            CHECK([fx.bar closeButtonOfTabViewItem:items[j]].hidden == YES);
        CHECK(btn2.image == default_img);

        // Close down to 1 tab while hovering T0 -> close button hides; add a 2nd tab -> close button reappears.
        NSButton *const btn0 = [fx.bar closeButtonOfTabViewItem:items[0]];
        REQUIRE(btn0 != nil);
        const NSPoint t0_pt = center_in_window(btn0.superview);
        send_mouse(sv, fx.window, NSEventTypeMouseEntered, t0_pt);
        send_mouse(sv, fx.window, NSEventTypeMouseMoved, t0_pt);
        CHECK(btn0.hidden == NO);
        [fx.bar closeTabViewItems:@[items[1], items[2], items[3]]];
        FlushLayout(fx.window, fx.bar);
        REQUIRE(fx.bar.numberOfTabViewItems == 1);
        CHECK([fx.bar closeButtonOfTabViewItem:items[0]].hidden == YES);

        fx.AddTab(@"T_new");
        [fx.bar reloadTabs];
        FlushLayout(fx.window, fx.bar);
        CHECK([fx.bar closeButtonOfTabViewItem:items[0]].hidden == NO);
    }
}

TEST_CASE(PREFIX "rapid consecutive close clicks on overflowing tabs keep close button under cursor")
{
    auto send_enter_moved = [](NSScrollView *_sv, NSWindow *_win, NSPoint _pt_in_window) {
        NSEvent *const enter = [NSEvent enterExitEventWithType:NSEventTypeMouseEntered
                                                      location:_pt_in_window
                                                 modifierFlags:0
                                                     timestamp:0
                                                  windowNumber:_win.windowNumber
                                                       context:nil
                                                   eventNumber:0
                                                trackingNumber:0
                                                      userData:nullptr];
        NSEvent *const move = [NSEvent mouseEventWithType:NSEventTypeMouseMoved
                                                 location:_pt_in_window
                                            modifierFlags:0
                                                timestamp:0
                                             windowNumber:_win.windowNumber
                                                  context:nil
                                              eventNumber:0
                                               clickCount:0
                                                 pressure:0.0f];
        REQUIRE(enter != nil);
        REQUIRE(move != nil);
        [_sv mouseEntered:enter];
        [_sv mouseMoved:move];
    };

    auto center_in_window = [](NSView *_view) {
        const NSRect b = _view.bounds;
        return [_view convertPoint:NSMakePoint(NSMidX(b), NSMidY(b)) toView:nil];
    };

    auto order_silently = [](NSWindow *_win) {
        _win.alphaValue = 0.0;
        [_win orderBack:nil];
    };

    auto send_window_events = [](NSWindow *_win, NSArray<NSEvent *> *_events) {
        REQUIRE(_events.count > 0);
        for( NSUInteger i = _events.count; i > 1; --i ) {
            [NSApp postEvent:_events[i - 1] atStart:YES];
        }
        [_win sendEvent:_events[0]];
        const NSEventMask mask = NSEventMaskLeftMouseDragged | NSEventMaskLeftMouseUp;
        while( NSEvent *const remaining = [NSApp nextEventMatchingMask:mask
                                                             untilDate:[NSDate dateWithTimeIntervalSinceNow:0.001]
                                                                inMode:NSDefaultRunLoopMode
                                                               dequeue:YES] ) {
            [_win sendEvent:remaining];
        }
    };

    auto reset_tabs = [](TabBarFixture &_fx, int _count, int _selected_idx) {
        NSMutableArray<NSTabViewItem *> *const items = [NSMutableArray array];
        for( int i = 0; i < _count; ++i )
            [items addObject:_fx.AddTab([NSString stringWithFormat:@"T%d", i])];
        [_fx.bar reloadTabs];
        [_fx.bar selectTabViewItem:items[_selected_idx]];
        FlushLayout(_fx.window, _fx.bar);
        return items;
    };

    auto click_rapidly = [&send_window_events](TabBarFixture &_fx,
                                               NSPoint _pt,
                                               int _clicks,
                                               int _start_click_count,
                                               NSTimeInterval &_timestamp,
                                               NSInteger &_event_number) {
        for( int c = 0; c < _clicks; ++c ) {
            NSView *const hit = [_fx.window.contentView hitTest:_pt];
            REQUIRE(hit != nil);
            REQUIRE([hit isKindOfClass:NSButton.class]);
            REQUIRE(hit.hidden == NO);
            const NSInteger click_count = _start_click_count + c;
            const NSTimeInterval down_ts = _timestamp;
            const NSTimeInterval up_ts = _timestamp + 0.01;
            _timestamp += 0.05;
            NSEvent *const down = [NSEvent mouseEventWithType:NSEventTypeLeftMouseDown
                                                     location:_pt
                                                modifierFlags:0
                                                    timestamp:down_ts
                                                 windowNumber:_fx.window.windowNumber
                                                      context:nil
                                                  eventNumber:_event_number++
                                                   clickCount:click_count
                                                     pressure:1.0f];
            NSEvent *const up = [NSEvent mouseEventWithType:NSEventTypeLeftMouseUp
                                                   location:_pt
                                              modifierFlags:0
                                                  timestamp:up_ts
                                               windowNumber:_fx.window.windowNumber
                                                    context:nil
                                                eventNumber:_event_number++
                                                 clickCount:click_count
                                                   pressure:0.0f];
            REQUIRE(down != nil);
            REQUIRE(up != nil);
            send_window_events(_fx.window, @[down, up]);
        }
    };

    // 1. 40 overflowing tabs, rightmost T39 selected, 30 rapid clicks (clickCount 1..30) across repeated cell reuse:
    //    must close all 30 tabs without accumulating Auto Layout constraints or gesture recognizers.
    @autoreleasepool {
        TabBarFixture fx(624.0);
        order_silently(fx.window);
        NSScrollView *const sv = FindFirstScrollView(fx.bar);
        NSCollectionView *const cv = FindFirstCollectionView(fx.bar);
        REQUIRE(sv != nil);
        REQUIRE(cv != nil);
        NSMutableArray<NSTabViewItem *> *const items = reset_tabs(fx, 40, 39);
        REQUIRE(fx.bar.overflowTabsButton.hidden == NO);
        NSButton *const btn39 = [fx.bar closeButtonOfTabViewItem:items[39]];
        REQUIRE(btn39 != nil);
        REQUIRE(btn39.superview != nil);
        const NSUInteger initial_btn_constraints = btn39.constraints.count;
        const NSUInteger initial_cell_constraints = btn39.superview.constraints.count;
        const NSPoint pt = center_in_window(btn39);
        send_enter_moved(sv, fx.window, pt);
        REQUIRE(btn39.hidden == NO);
        CHECK(btn39.frame.size.width == Catch::Approx(16.0).margin(0.1));
        CHECK(btn39.frame.size.height == Catch::Approx(16.0).margin(0.1));
        NSTimeInterval ts = NSProcessInfo.processInfo.systemUptime;
        NSInteger ev_num = 1;
        click_rapidly(fx, pt, 30, 1, ts, ev_num);
        CHECK(fx.bar.numberOfTabViewItems == 10);
        CHECK(fx.bar.selectedTabViewItem == items[9]);
        NSButton *const btn9 = [fx.bar closeButtonOfTabViewItem:items[9]];
        REQUIRE(btn9 != nil);
        CHECK(btn9.frame.size.width == Catch::Approx(16.0).margin(0.1));
        CHECK(btn9.frame.size.height == Catch::Approx(16.0).margin(0.1));
        for( NSCollectionViewItem *vis in cv.visibleItems ) {
            CHECK(vis.view.constraints.count == initial_cell_constraints);
            for( NSView *sub in vis.view.subviews ) {
                if( [sub isKindOfClass:NSButton.class] ) {
                    CHECK(sub.constraints.count == initial_btn_constraints);
                    CHECK(sub.gestureRecognizers.count <= 1);
                }
            }
        }
    }

    // 2. Left-edge T3 with T5 selected (scrolled to 360pt): no 18pt jump, rapid 4 clicks (clickCount 1..4) close
    // T3..T6.
    @autoreleasepool {
        TabBarFixture fx(624.0);
        order_silently(fx.window);
        NSScrollView *const sv = FindFirstScrollView(fx.bar);
        REQUIRE(sv != nil);
        NSMutableArray<NSTabViewItem *> *const items = reset_tabs(fx, 10, 5);
        [sv.contentView scrollToPoint:NSMakePoint(360.0, 0.0)];
        [sv reflectScrolledClipView:sv.contentView];
        FlushLayout(fx.window, fx.bar);
        REQUIRE(sv.contentView.bounds.origin.x == Catch::Approx(360.0).margin(0.5));
        NSButton *const btn3 = [fx.bar closeButtonOfTabViewItem:items[3]];
        REQUIRE(btn3 != nil);
        const NSPoint pt = center_in_window(btn3);
        send_enter_moved(sv, fx.window, pt);
        REQUIRE(btn3.hidden == NO);
        NSTimeInterval ts = NSProcessInfo.processInfo.systemUptime;
        NSInteger ev_num = 100;
        click_rapidly(fx, pt, 2, 1, ts, ev_num);
        CHECK(sv.contentView.bounds.origin.x == Catch::Approx(360.0).margin(0.5));
        click_rapidly(fx, pt, 1, 3, ts, ev_num);
        CHECK(sv.contentView.bounds.origin.x == Catch::Approx(240.0).margin(0.5));
        click_rapidly(fx, pt, 1, 4, ts, ev_num);
        CHECK(fx.bar.numberOfTabViewItems == 6);
        CHECK(fx.bar.selectedTabViewItem == items[1]);
        CHECK(sv.contentView.bounds.origin.x == Catch::Approx(120.0).margin(0.5));
    }

    // 3. Non-selected T9 with T0 selected while scrolled right: T0 stays selected, no jump to 0.
    @autoreleasepool {
        TabBarFixture fx(624.0);
        order_silently(fx.window);
        NSScrollView *const sv = FindFirstScrollView(fx.bar);
        REQUIRE(sv != nil);
        NSMutableArray<NSTabViewItem *> *const items = reset_tabs(fx, 10, 0);
        const CGFloat max_x = 1200.0 - sv.contentView.bounds.size.width;
        [sv.contentView scrollToPoint:NSMakePoint(max_x, 0.0)];
        [sv reflectScrolledClipView:sv.contentView];
        FlushLayout(fx.window, fx.bar);
        NSButton *const btn9 = [fx.bar closeButtonOfTabViewItem:items[9]];
        REQUIRE(btn9 != nil);
        const NSPoint pt = center_in_window(btn9);
        send_enter_moved(sv, fx.window, pt);
        REQUIRE(btn9.hidden == NO);
        NSTimeInterval ts = NSProcessInfo.processInfo.systemUptime;
        NSInteger ev_num = 200;
        click_rapidly(fx, pt, 4, 1, ts, ev_num);
        CHECK(fx.bar.numberOfTabViewItems == 6);
        CHECK(fx.bar.selectedTabViewItem == items[0]);
        CHECK(sv.contentView.bounds.origin.x > 100.0);
    }

    // 4. First T0 selected (visX = 0), rapid 4 clicks (clickCount 1..4) at T0's close button.
    @autoreleasepool {
        TabBarFixture fx(624.0);
        order_silently(fx.window);
        NSScrollView *const sv = FindFirstScrollView(fx.bar);
        REQUIRE(sv != nil);
        NSMutableArray<NSTabViewItem *> *const items = reset_tabs(fx, 10, 0);
        REQUIRE(sv.contentView.bounds.origin.x == Catch::Approx(0.0).margin(0.5));
        NSButton *const btn0 = [fx.bar closeButtonOfTabViewItem:items[0]];
        REQUIRE(btn0 != nil);
        const NSPoint pt = center_in_window(btn0);
        send_enter_moved(sv, fx.window, pt);
        REQUIRE(btn0.hidden == NO);
        NSTimeInterval ts = NSProcessInfo.processInfo.systemUptime;
        NSInteger ev_num = 300;
        click_rapidly(fx, pt, 4, 1, ts, ev_num);
        CHECK(fx.bar.numberOfTabViewItems == 6);
        CHECK(fx.bar.selectedTabViewItem == items[4]);
    }

    // 5. Press on close button (cc=1) and drag out cancels; immediate cc=2 closes; body click selects tab.
    @autoreleasepool {
        TabBarFixture fx(624.0);
        order_silently(fx.window);
        NSScrollView *const sv = FindFirstScrollView(fx.bar);
        REQUIRE(sv != nil);
        NSMutableArray<NSTabViewItem *> *const items = reset_tabs(fx, 10, 9);
        NSButton *const btn9 = [fx.bar closeButtonOfTabViewItem:items[9]];
        REQUIRE(btn9 != nil);
        const NSPoint pt = center_in_window(btn9);
        const NSPoint pt_out = NSMakePoint(pt.x + 50.0, pt.y);
        send_enter_moved(sv, fx.window, pt);
        REQUIRE(btn9.hidden == NO);

        NSTimeInterval ts = NSProcessInfo.processInfo.systemUptime;
        NSInteger ev_num = 400;
        NSEvent *const drag_down = [NSEvent mouseEventWithType:NSEventTypeLeftMouseDown
                                                      location:pt
                                                 modifierFlags:0
                                                     timestamp:ts
                                                  windowNumber:fx.window.windowNumber
                                                       context:nil
                                                   eventNumber:ev_num++
                                                    clickCount:1
                                                      pressure:1.0f];
        NSEvent *const drag_move = [NSEvent mouseEventWithType:NSEventTypeLeftMouseDragged
                                                      location:pt_out
                                                 modifierFlags:0
                                                     timestamp:ts + 0.01
                                                  windowNumber:fx.window.windowNumber
                                                       context:nil
                                                   eventNumber:ev_num++
                                                    clickCount:1
                                                      pressure:1.0f];
        NSEvent *const drag_up = [NSEvent mouseEventWithType:NSEventTypeLeftMouseUp
                                                    location:pt_out
                                               modifierFlags:0
                                                   timestamp:ts + 0.02
                                                windowNumber:fx.window.windowNumber
                                                     context:nil
                                                 eventNumber:ev_num++
                                                  clickCount:1
                                                    pressure:0.0f];
        REQUIRE(drag_down != nil);
        REQUIRE(drag_move != nil);
        REQUIRE(drag_up != nil);
        send_window_events(fx.window, @[drag_down, drag_move, drag_up]);
        CHECK(fx.bar.numberOfTabViewItems == 10);

        ts += 0.06;
        click_rapidly(fx, pt, 1, 2, ts, ev_num);
        CHECK(fx.bar.numberOfTabViewItems == 9);

        NSButton *const btn7 = [fx.bar closeButtonOfTabViewItem:items[7]];
        REQUIRE(btn7 != nil);
        REQUIRE(btn7.superview != nil);
        const NSPoint body_pt = center_in_window(btn7.superview);
        send_enter_moved(sv, fx.window, body_pt);
        NSEvent *const body_down = [NSEvent mouseEventWithType:NSEventTypeLeftMouseDown
                                                      location:body_pt
                                                 modifierFlags:0
                                                     timestamp:ts + 0.05
                                                  windowNumber:fx.window.windowNumber
                                                       context:nil
                                                   eventNumber:ev_num++
                                                    clickCount:1
                                                      pressure:1.0f];
        NSEvent *const body_up = [NSEvent mouseEventWithType:NSEventTypeLeftMouseUp
                                                    location:body_pt
                                               modifierFlags:0
                                                   timestamp:ts + 0.06
                                                windowNumber:fx.window.windowNumber
                                                     context:nil
                                                 eventNumber:ev_num++
                                                  clickCount:1
                                                    pressure:0.0f];
        REQUIRE(body_down != nil);
        REQUIRE(body_up != nil);
        send_window_events(fx.window, @[body_down, body_up]);
        CHECK(fx.bar.selectedTabViewItem == items[7]);
        CHECK(fx.bar.numberOfTabViewItems == 9);
    }

    // 6. Wheel scrolling on an ordered window materializes newly scrolled-in tabs and immediately reconciles hover.
    @autoreleasepool {
        TabBarFixture fx(624.0);
        order_silently(fx.window);
        NSScrollView *const sv = FindFirstScrollView(fx.bar);
        NSCollectionView *const cv = FindFirstCollectionView(fx.bar);
        REQUIRE(sv != nil);
        REQUIRE(cv != nil);
        NSMutableArray<NSTabViewItem *> *const items = reset_tabs(fx, 15, 0);
        NSButton *const btn2 = [fx.bar closeButtonOfTabViewItem:items[2]];
        REQUIRE(btn2 != nil);
        REQUIRE(btn2.superview != nil);
        const NSPoint hover_pt = center_in_window(btn2.superview);
        send_enter_moved(sv, fx.window, hover_pt);
        REQUIRE(btn2.hidden == NO);

        const CGEventRef cg_wheel = CGEventCreateScrollWheelEvent(nullptr, kCGScrollEventUnitLine, 1, -22);
        REQUIRE(cg_wheel != nullptr);
        NSEvent *const wheel_ev = [NSEvent eventWithCGEvent:cg_wheel];
        CFRelease(cg_wheel);
        REQUIRE(wheel_ev != nil);
        [sv scrollWheel:wheel_ev];

        CHECK(sv.contentView.bounds.origin.x > 400.0);
        const NSPoint pt_in_cv = [cv convertPoint:hover_pt fromView:nil];
        NSIndexPath *const hit_ip = [cv indexPathForItemAtPoint:pt_in_cv];
        REQUIRE(hit_ip != nil);
        REQUIRE(hit_ip.item >= 5);
        for( NSIndexPath *vis_ip in cv.indexPathsForVisibleItems ) {
            NSButton *const b = [fx.bar closeButtonOfTabViewItem:items[vis_ip.item]];
            REQUIRE(b != nil);
            CHECK(b.hidden == (vis_ip.item != hit_ip.item));
        }
    }
}

#undef PREFIX
