// Copyright (C) 2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#include <CUI/DestructiveButton.h>
#include <catch2/catch_all.hpp>

#define PREFIX "CUI::NCDestructiveButton "

TEST_CASE(PREFIX "regular and small control sizes, dynamic switching, and enabled alpha")
{
    NCDestructiveButton *const regular = [[NCDestructiveButton alloc] initWithTitle:@"Reset" target:nil action:nil];
    REQUIRE(regular != nil);
    CHECK(regular.controlSize == NSControlSizeRegular);
    CHECK(regular.intrinsicContentSize.height == Catch::Approx(24.0));
    CHECK(regular.intrinsicContentSize.width >= 68.0);
    CHECK(regular.font.pointSize == Catch::Approx(13.0));

    NCDestructiveButton *const small = [[NCDestructiveButton alloc] initWithTitle:@"Clear"
                                                                      controlSize:NSControlSizeSmall
                                                                           target:nil
                                                                           action:nil];
    REQUIRE(small != nil);
    CHECK(small.controlSize == NSControlSizeSmall);
    CHECK(small.intrinsicContentSize.height == Catch::Approx(20.0));
    CHECK(small.intrinsicContentSize.width >= 44.0);
    CHECK(small.font.pointSize == Catch::Approx(11.5));

    NSColor *const enabled_color = [small.attributedTitle attribute:NSForegroundColorAttributeName
                                                            atIndex:0
                                                     effectiveRange:nullptr];
    REQUIRE(enabled_color != nil);
    CHECK(enabled_color.alphaComponent == Catch::Approx(1.0));

    small.enabled = false;
    NSColor *const disabled_color = [small.attributedTitle attribute:NSForegroundColorAttributeName
                                                             atIndex:0
                                                      effectiveRange:nullptr];
    REQUIRE(disabled_color != nil);
    CHECK(disabled_color.alphaComponent == Catch::Approx(0.42));

    small.enabled = true;
    small.controlSize = NSControlSizeRegular;
    CHECK(small.intrinsicContentSize.height == Catch::Approx(24.0));
    CHECK(small.font.pointSize == Catch::Approx(13.0));
}
