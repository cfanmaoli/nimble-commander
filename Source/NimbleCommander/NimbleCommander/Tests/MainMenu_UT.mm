// Copyright (C) 2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#include "Tests.h"
#include <NimbleCommander/Bootstrap/Actions.h>
#include <NimbleCommander/Bootstrap/MainMenuBuilder.h>
#include <Utility/NSMenu+Hierarchical.h>
#include <set>
#include <unordered_set>

#define PREFIX "MainMenu "

namespace {

void CollectMenuTags(NSMenu *_menu, std::vector<NSInteger> &_tags, int &_alternates)
{
    for( NSMenuItem *item in _menu.itemArray ) {
        if( item.tag != 0 )
            _tags.push_back(item.tag);
        if( item.isAlternate )
            ++_alternates;
        if( item.hasSubmenu )
            CollectMenuTags(item.submenu, _tags, _alternates);
    }
}

} // namespace

TEST_CASE(PREFIX "BuildMainMenu populates all system menus, references, alternates, and action tags")
{
    NSObject *const dummy_delegate = [NSObject new];
    const auto refs = nc::bootstrap::BuildMainMenu(NSApplication.sharedApplication, dummy_delegate);

    REQUIRE(refs.main_menu != nil);
    REQUIRE(refs.services_menu != nil);
    REQUIRE(refs.windows_menu != nil);
    REQUIRE(refs.help_menu != nil);
    REQUIRE(refs.recently_closed_menu != nil);
    REQUIRE(refs.tools_menu != nil);

    // Top-level menus: NC Fork, File, Edit, View, Go, Command, Window, Help (no stray trailing Help item)
    REQUIRE(refs.main_menu.numberOfItems == 8);

    std::vector<NSInteger> tags;
    int alternates = 0;
    CollectMenuTags(refs.main_menu, tags, alternates);
    CHECK(tags.size() == 145);
    CHECK(alternates == 13);

    // Verify no duplicate tags exist in the main menu
    const std::set<NSInteger> unique_tags(tags.begin(), tags.end());
    CHECK(unique_tags.size() == tags.size());

    // Verify critical non-FirstResponder targets
    NSMenuItem *const about_item = [refs.main_menu itemWithTagHierarchical:10'000];
    REQUIRE(about_item != nil);
    CHECK(about_item.action == @selector(orderFrontStandardAboutPanel:));
    CHECK(about_item.target == NSApplication.sharedApplication);

    NSMenuItem *const quit_item = [refs.main_menu itemWithTagHierarchical:10'050];
    REQUIRE(quit_item != nil);
    CHECK(quit_item.action == @selector(terminate:));
    CHECK(quit_item.target == NSApplication.sharedApplication);

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wundeclared-selector"
    NSMenuItem *const new_win_item = [refs.main_menu itemWithTagHierarchical:11'000];
    REQUIRE(new_win_item != nil);
    CHECK(new_win_item.action == @selector(onMainMenuNewWindow:));
    CHECK(new_win_item.target == dummy_delegate);
#pragma clang diagnostic pop

    // Verify all delegate-lookup anchor tags exist
    CHECK([refs.main_menu itemWithTagHierarchical:13'050] != nil); // layout 1
    CHECK([refs.main_menu itemWithTagHierarchical:14'210] != nil); // manage favorites
    CHECK([refs.main_menu itemWithTagHierarchical:14'220] != nil); // clear frequent
    CHECK([refs.main_menu itemWithTagHierarchical:14'240] != nil); // manage connections
    CHECK([refs.main_menu itemWithTagHierarchical:14'290] != nil); // restore closed tab
    CHECK([refs.main_menu itemWithTagHierarchical:17'000] != nil); // help

    // Every live menu.* action tag in g_ActionsTags (excluding known legacy/removed tags) must exist in the built menu.
    const std::unordered_set<int> retired_tags{
        10'080, 10'090, 10'100, 10'110, 10'120, // legacy license items
        11'060, 11'070, 11'080,                 // removed page setup / print / checksum
        13'000, 13'010, 13'170, 13'175, 13'185, 13'190, 13'200, 13'210, 13'220, 13'230, 13'240, 13'250, 13'260,
        14'250, // legacy LAN share / removed view items
    };
    for( const auto &[name, tag] : nc::bootstrap::g_ActionsTags ) {
        const std::string_view sv{name};
        if( !sv.starts_with("menu.") )
            continue;
        if( retired_tags.contains(tag) )
            continue;
        INFO("Missing menu item for action " << sv << " tag=" << tag);
        CHECK([refs.main_menu itemWithTagHierarchical:tag] != nil);
    }
}
