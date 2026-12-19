// Copyright (C) 2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#include <CUI/CommandPopover.h>
#include <catch2/catch_all.hpp>

#define PREFIX "CUI::CommandPopover "

TEST_CASE(PREFIX "NCCommandPopoverItem factory methods and defaults")
{
    NCCommandPopoverItem *const item = [[NCCommandPopoverItem alloc] init];
    item.title = @"Copy";
    item.shortcut = @"⌘C";
    item.tag = 7;

    CHECK([item.title isEqualToString:@"Copy"]);
    CHECK([item.shortcut isEqualToString:@"⌘C"]);
    CHECK(item.tag == 7);
    CHECK(item.enabled);
    CHECK_FALSE(item.separatorItem);
    CHECK_FALSE(item.sectionHeader);

    NCCommandPopoverItem *const sep = [NCCommandPopoverItem separatorItem];
    REQUIRE(sep != nil);
    CHECK(sep.separatorItem);
    CHECK_FALSE(sep.sectionHeader);

    NCCommandPopoverItem *const header = [NCCommandPopoverItem sectionHeaderWithTitle:@"Files"];
    REQUIRE(header != nil);
    CHECK(header.sectionHeader);
    CHECK_FALSE(header.separatorItem);
    CHECK([header.title isEqualToString:@"Files"]);
}

TEST_CASE(PREFIX "NCCommandPopover configures options and accepts items without crashing")
{
    NCCommandPopover *const popover = [[NCCommandPopover alloc] initWithTitle:@"Commands"];
    REQUIRE(popover != nil);

    popover.allowsNumericHotkeys = NO;
    popover.allowsSpacesInSearch = YES;
    popover.maximumVisibleRows = 12;
    popover.hoverSelectsRowsOnlyOnMovement = YES;
    popover.focusesSearchField = YES;
    popover.minimumTitleWidth = 180.0;

    CHECK_FALSE(popover.allowsNumericHotkeys);
    CHECK(popover.allowsSpacesInSearch);
    CHECK(popover.maximumVisibleRows == 12);
    CHECK(popover.hoverSelectsRowsOnlyOnMovement);
    CHECK(popover.focusesSearchField);
    CHECK(popover.minimumTitleWidth == Catch::Approx(180.0));
    CHECK(popover.window == nil);

    [popover addItem:[NCCommandPopoverItem sectionHeaderWithTitle:@"Edit"]];
    NCCommandPopoverItem *const item = [[NCCommandPopoverItem alloc] init];
    item.title = @"Rename";
    [popover addItem:item];
    [popover addItem:[NCCommandPopoverItem separatorItem]];

    REQUIRE_NOTHROW([popover reloadSearchResults]);
    REQUIRE_NOTHROW([popover moveSelectionToSectionBy:1]);
    REQUIRE_NOTHROW([popover moveSelectionToSectionEndBy:1]);
    REQUIRE_NOTHROW([popover close]);
}
