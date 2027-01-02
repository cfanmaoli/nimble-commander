// Copyright (C) 2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#include <CUI/OverlayScrollView.h>
#include <catch2/catch_all.hpp>
#include <limits>

#define PREFIX "CUI::OverlayScrollView "

TEST_CASE(PREFIX "NCFloatingScrollbar clamps proportion and fraction and fires callback")
{
    NCFloatingScrollbar *const bar = [[NCFloatingScrollbar alloc] initWithHorizontal:NO];
    REQUIRE(bar != nil);
    bar.frame = NSMakeRect(0, 0, NCFloatingScrollbar.stripThickness, 200);

    CHECK_FALSE(bar.isHorizontal);
    CHECK(NCFloatingScrollbar.stripThickness > 0.0);

    [bar updateProportion:0.001 fraction:1.5];
    CHECK(bar.fraction == Catch::Approx(1.0));
    CHECK(bar.proportion >= 0.0);
    CHECK(bar.proportion <= 1.0);

    [bar updateProportion:2.0 fraction:-0.5];
    CHECK(bar.fraction == Catch::Approx(0.0));
    CHECK(bar.proportion == Catch::Approx(1.0));

    [bar updateProportion:0.25 fraction:0.4];
    CHECK(bar.proportion == Catch::Approx(0.25));
    CHECK(bar.fraction == Catch::Approx(0.4));

    __block double callback_fraction = -1.0;
    bar.onScrollToFraction = ^(CGFloat _f) {
      callback_fraction = _f;
    };
    REQUIRE(bar.onScrollToFraction != nil);
    bar.onScrollToFraction(0.75);
    CHECK(callback_fraction == Catch::Approx(0.75));
}

TEST_CASE(PREFIX "NCOverlayScrollView attaches document view and tracks scroll updates")
{
    NCOverlayScrollView *const scroll_view = [[NCOverlayScrollView alloc] initWithFrame:NSMakeRect(0, 0, 200, 120)];
    REQUIRE(scroll_view != nil);

    NSTextView *const doc_view = [[NSTextView alloc] initWithFrame:NSMakeRect(0, 0, 200, 800)];
    scroll_view.hasVerticalScroller = YES;
    scroll_view.hasHorizontalScroller = YES;
    scroll_view.documentView = doc_view;
    [scroll_view layoutSubtreeIfNeeded];

    CHECK(scroll_view.documentView == doc_view);
    [scroll_view.contentView scrollToPoint:NSMakePoint(0, 160)];
    [scroll_view reflectScrolledClipView:scroll_view.contentView];
    [scroll_view layoutSubtreeIfNeeded];

    CHECK(scroll_view.contentView.bounds.origin.y == Catch::Approx(160.0));
}

TEST_CASE(PREFIX "NCFloatingScrollbar horizontal orientation initializes cleanly")
{
    NCFloatingScrollbar *const bar = [[NCFloatingScrollbar alloc] initWithHorizontal:YES];
    REQUIRE(bar != nil);
    CHECK(bar.isHorizontal);
    bar.frame = NSMakeRect(0, 0, 300, NCFloatingScrollbar.stripThickness);
    [bar updateProportion:0.5 fraction:0.2];
    CHECK(bar.proportion == Catch::Approx(0.5));
    CHECK(bar.fraction == Catch::Approx(0.2));
}

TEST_CASE(PREFIX "NCFloatingScrollbar ignores NaN and preserves exact endpoints")
{
    NCFloatingScrollbar *const bar = [[NCFloatingScrollbar alloc] initWithHorizontal:NO];
    REQUIRE(bar != nil);
    [bar updateProportion:0.4 fraction:0.99995];
    CHECK(bar.proportion == Catch::Approx(0.4));
    CHECK(bar.fraction == Catch::Approx(0.99995));

    // NaN updates must be ignored without poisoning state
    [bar updateProportion:std::numeric_limits<CGFloat>::quiet_NaN() fraction:0.2];
    [bar updateProportion:0.2 fraction:std::numeric_limits<CGFloat>::quiet_NaN()];
    CHECK(bar.proportion == Catch::Approx(0.4));
    CHECK(bar.fraction == Catch::Approx(0.99995));

    // Exact endpoints update even within 1e-4 of the previous value
    [bar updateProportion:0.4 fraction:1.0];
    CHECK(bar.fraction == 1.0);
    [bar updateProportion:0.4 fraction:0.00005];
    [bar updateProportion:0.4 fraction:0.0];
    CHECK(bar.fraction == 0.0);

    // Hiding resets cleanly without throwing
    bar.hidden = YES;
    CHECK(bar.isHidden);
}

TEST_CASE(PREFIX "NCFloatingScrollbar auto-fades when idle and flashes on scroll")
{
    NCFloatingScrollbar *const bar = [[NCFloatingScrollbar alloc] initWithHorizontal:NO];
    REQUIRE(bar != nil);
    bar.frame = NSMakeRect(0, 0, NCFloatingScrollbar.stripThickness, 200);

    // Starts hidden and faded out
    CHECK_FALSE(bar.isVisuallyVisible);
    CHECK(bar.alphaValue == 0.0);

    // flashScroller is a no-op while hidden
    [bar flashScroller];
    CHECK_FALSE(bar.isVisuallyVisible);
    CHECK(bar.alphaValue == 0.0);

    // Initial state update does not flash so idle panels start clean
    bar.hidden = NO;
    [bar updateProportion:0.3 fraction:0.0];
    CHECK_FALSE(bar.isVisuallyVisible);
    CHECK(bar.alphaValue == 0.0);

    // Subsequent fraction change flashes visible
    [bar updateProportion:0.3 fraction:0.25];
    CHECK(bar.isVisuallyVisible);
    CHECK(bar.alphaValue == Catch::Approx(1.0));

    // Hiding resets visual visibility and alpha immediately
    bar.hidden = YES;
    CHECK_FALSE(bar.isVisuallyVisible);
    CHECK(bar.alphaValue == 0.0);

    // Re-showing + explicit flashScroller reveals the bar
    bar.hidden = NO;
    [bar flashScroller];
    CHECK(bar.isVisuallyVisible);
    CHECK(bar.alphaValue == Catch::Approx(1.0));
}

TEST_CASE(PREFIX "NCFloatingScrollbar renders cleanly in Aqua and DarkAqua")
{
    NCFloatingScrollbar *const bar = [[NCFloatingScrollbar alloc] initWithHorizontal:NO];
    REQUIRE(bar != nil);
    bar.frame = NSMakeRect(0, 0, NCFloatingScrollbar.stripThickness, 200);
    bar.hidden = NO;
    [bar updateProportion:0.3 fraction:0.4];
    [bar flashScroller];

    for( NSAppearanceName name in @[NSAppearanceNameAqua, NSAppearanceNameDarkAqua] ) {
        bar.appearance = [NSAppearance appearanceNamed:name];
        NSBitmapImageRep *const rep = [bar bitmapImageRepForCachingDisplayInRect:bar.bounds];
        REQUIRE(rep != nil);
        [bar cacheDisplayInRect:bar.bounds toBitmapImageRep:rep];
    }
}

TEST_CASE(PREFIX "NCFloatingScrollbar supports explicit dark and light backdropColor")
{
    NCFloatingScrollbar *const bar = [[NCFloatingScrollbar alloc] initWithHorizontal:NO];
    REQUIRE(bar != nil);
    bar.frame = NSMakeRect(0, 0, NCFloatingScrollbar.stripThickness, 200);
    bar.hidden = NO;
    [bar updateProportion:0.3 fraction:0.4];
    [bar flashScroller];
    bar.appearance = [NSAppearance appearanceNamed:NSAppearanceNameAqua];

    for( NSColor *bg in @[NSColor.blackColor, NSColor.whiteColor, [NSColor colorWithWhite:0.5 alpha:0.1]] ) {
        bar.backdropColor = bg;
        CHECK(bar.backdropColor == bg);
        NSBitmapImageRep *const rep = [bar bitmapImageRepForCachingDisplayInRect:bar.bounds];
        REQUIRE(rep != nil);
        [bar cacheDisplayInRect:bar.bounds toBitmapImageRep:rep];
    }

    // Verify cached m_IsDark flips rendered thumb brightness between dark and light backdrops.
    auto sample_thumb_brightness = [&]() -> double {
        NSBitmapImageRep *const rep = [bar bitmapImageRepForCachingDisplayInRect:bar.bounds];
        REQUIRE(rep != nil);
        [bar cacheDisplayInRect:bar.bounds toBitmapImageRep:rep];
        double sum = 0.0;
        int count = 0;
        for( NSInteger y = 0; y < rep.pixelsHigh; ++y ) {
            for( NSInteger x = 0; x < rep.pixelsWide; ++x ) {
                NSColor *const px = [[rep colorAtX:x y:y] colorUsingColorSpace:NSColorSpace.sRGBColorSpace];
                if( px != nil && px.alphaComponent > 0.25 ) {
                    sum += (px.redComponent + px.greenComponent + px.blueComponent) / 3.0;
                    ++count;
                }
            }
        }
        REQUIRE(count > 0);
        return sum / static_cast<double>(count);
    };

    bar.backdropColor = NSColor.blackColor;
    const double on_dark_bg = sample_thumb_brightness();
    bar.backdropColor = NSColor.whiteColor;
    const double on_light_bg = sample_thumb_brightness();
    CHECK(on_dark_bg > 0.7);
    CHECK(on_light_bg < 0.3);

    // Clearing backdropColor falls back to effectiveAppearance (cached via viewDidChangeEffectiveAppearance).
    bar.backdropColor = nil;
    bar.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
    const double on_dark_appearance = sample_thumb_brightness();
    bar.appearance = [NSAppearance appearanceNamed:NSAppearanceNameAqua];
    const double on_light_appearance = sample_thumb_brightness();
    CHECK(on_dark_appearance > 0.7);
    CHECK(on_light_appearance < 0.3);
}

TEST_CASE(PREFIX "NCOverlayScrollView keeps NSTableView header synchronized during horizontal scroll")
{
    @autoreleasepool {
        [NSApplication sharedApplication];

        NSWindow *const window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 300, 240)
                                                             styleMask:NSWindowStyleMaskTitled
                                                               backing:NSBackingStoreBuffered
                                                                 defer:NO];
        window.releasedWhenClosed = NO;

        NCOverlayScrollView *const scroll_view = [[NCOverlayScrollView alloc] initWithFrame:NSMakeRect(0, 0, 300, 240)];
        scroll_view.hasVerticalScroller = YES;
        scroll_view.hasHorizontalScroller = YES;

        NSTableView *const table = [[NSTableView alloc] initWithFrame:NSMakeRect(0, 0, 300, 240)];
        table.style = NSTableViewStylePlain;
        table.intercellSpacing = NSZeroSize;
        for( int i = 0; i < 4; ++i ) {
            NSTableColumn *const col =
                [[NSTableColumn alloc] initWithIdentifier:[NSString stringWithFormat:@"col%d", i]];
            col.width = 150.0;
            [table addTableColumn:col];
        }
        scroll_view.documentView = table;
        [window.contentView addSubview:scroll_view];
        [window.contentView layoutSubtreeIfNeeded];

        REQUIRE(table.headerView != nil);
        REQUIRE([table.headerView.superview isKindOfClass:NSClipView.class]);
        NSClipView *const header_clip = static_cast<NSClipView *>(table.headerView.superview);

        NCFloatingScrollbar *hbar = nil;
        for( NSView *const sub in scroll_view.subviews ) {
            if( [sub isKindOfClass:NCFloatingScrollbar.class] ) {
                NCFloatingScrollbar *const candidate = static_cast<NCFloatingScrollbar *>(sub);
                if( candidate.isHorizontal )
                    hbar = candidate;
            }
        }
        REQUIRE(hbar != nil);
        REQUIRE(hbar.onScrollToFraction != nil);
        CHECK_FALSE(hbar.isHidden);

        // Dragging the floating horizontal scrollbar must move the table header in lockstep.
        for( const CGFloat frac : {0.5, 1.0, 0.25, 0.0} ) {
            hbar.onScrollToFraction(frac);
            const CGFloat expected_x = frac * 300.0; // 4 * 150 - 300 = 300 max scroll
            CHECK(scroll_view.contentView.bounds.origin.x == Catch::Approx(expected_x).margin(0.5));
            CHECK(header_clip.bounds.origin.x == Catch::Approx(scroll_view.contentView.bounds.origin.x).margin(0.01));
            CHECK(table.headerView.visibleRect.origin.x ==
                  Catch::Approx(scroll_view.contentView.bounds.origin.x).margin(0.01));
        }

        // Direct setBoundsOrigin: / scrollToPoint: on contentView (e.g. non-smooth scrolling) also stays synced.
        [scroll_view.contentView setBoundsOrigin:NSMakePoint(180.0, scroll_view.contentView.bounds.origin.y)];
        CHECK(header_clip.bounds.origin.x == Catch::Approx(180.0).margin(0.01));
        CHECK(table.headerView.visibleRect.origin.x == Catch::Approx(180.0).margin(0.01));

        [scroll_view.contentView scrollToPoint:NSMakePoint(45.0, scroll_view.contentView.bounds.origin.y)];
        CHECK(header_clip.bounds.origin.x == Catch::Approx(45.0).margin(0.01));
        CHECK(table.headerView.visibleRect.origin.x == Catch::Approx(45.0).margin(0.01));

        [window close];
    }
}
