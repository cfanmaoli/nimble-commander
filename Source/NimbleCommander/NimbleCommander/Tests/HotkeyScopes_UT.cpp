// Copyright (C) 2026 The Das Commander and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#include "Tests.h"
#include <NimbleCommander/Bootstrap/Actions.h>
#include <NimbleCommander/Preferences/HotkeyScopes.h>
#include <ranges>

using nc::preferences::ActionsCanConflict;
using nc::preferences::FindAllConflictsForEntry;
using nc::preferences::FindConflictingEntries;
using nc::preferences::HotkeyEntry;
using nc::preferences::HotkeyScope;
using nc::preferences::IsReservedInSettingsWindow;
using nc::preferences::RemoveShortcut;
using nc::preferences::ScopeForAction;
using nc::preferences::ScopesOverlap;
using nc::utility::ActionShortcut;

#define PREFIX "nc::preferences::HotkeyScopes "

TEST_CASE(PREFIX "classifies action scopes accurately")
{
    CHECK(ScopeForAction("menu.file.copy") == HotkeyScope::Global);
    CHECK(ScopeForAction("panel.move_up") == HotkeyScope::Global);
    CHECK(ScopeForAction("tool:0") == HotkeyScope::Global);
    CHECK(ScopeForAction("menu.command.command_palette") == HotkeyScope::Global);
    CHECK(ScopeForAction("menu.command.panel_folder_palette") == HotkeyScope::Global);

    CHECK(ScopeForAction("viewer.toggle_text") == HotkeyScope::ViewerFocused);
    CHECK(ScopeForAction("viewer.toggle_hex") == HotkeyScope::ViewerFocused);
    CHECK(ScopeForAction("viewer.toggle_preview") == HotkeyScope::ViewerFocused);
    CHECK(ScopeForAction("viewer.toggle_archive") == HotkeyScope::ViewerFocused);
    CHECK(ScopeForAction("viewer.toggle_table") == HotkeyScope::ViewerFocused);
    CHECK(ScopeForAction("viewer.show_goto") == HotkeyScope::ViewerFocused);
    CHECK(ScopeForAction("viewer.refresh") == HotkeyScope::ViewerFocused);

    CHECK(ScopeForAction("palette.next_section") == HotkeyScope::CommandPalette);
    CHECK(ScopeForAction("palette.target_selection") == HotkeyScope::CommandPalette);
}

TEST_CASE(PREFIX "evaluates scope overlap and palette toggle conflicts")
{
    CHECK(ScopesOverlap(HotkeyScope::Global, HotkeyScope::Global));
    CHECK(ScopesOverlap(HotkeyScope::ViewerFocused, HotkeyScope::ViewerFocused));
    CHECK(ScopesOverlap(HotkeyScope::CommandPalette, HotkeyScope::CommandPalette));

    CHECK_FALSE(ScopesOverlap(HotkeyScope::Global, HotkeyScope::ViewerFocused));
    CHECK_FALSE(ScopesOverlap(HotkeyScope::Global, HotkeyScope::CommandPalette));
    CHECK_FALSE(ScopesOverlap(HotkeyScope::ViewerFocused, HotkeyScope::CommandPalette));

    CHECK_FALSE(ActionsCanConflict(
        "viewer.toggle_text", HotkeyScope::ViewerFocused, "menu.go.quick_lists.parent_folders", HotkeyScope::Global));
    CHECK(ActionsCanConflict(
        "viewer.toggle_text", HotkeyScope::ViewerFocused, "viewer.toggle_hex", HotkeyScope::ViewerFocused));
    CHECK_FALSE(ActionsCanConflict(
        "palette.next_section", HotkeyScope::CommandPalette, "menu.go.into_folder", HotkeyScope::Global));
    CHECK(ActionsCanConflict(
        "palette.next_section", HotkeyScope::CommandPalette, "menu.command.command_palette", HotkeyScope::Global));
    CHECK(ActionsCanConflict("menu.command.panel_folder_palette",
                             HotkeyScope::Global,
                             "palette.target_panel_folder",
                             HotkeyScope::CommandPalette));
}

TEST_CASE(PREFIX "finds conflicts and removes matching shortcuts")
{
    const std::vector<HotkeyEntry> entries = {
        {.id = "menu.go.quick_lists.parent_folders",
         .label = "Parent Folders",
         .scope = HotkeyScope::Global,
         .shortcuts = {ActionShortcut{"⌘1"}}},
        {.id = "viewer.toggle_text",
         .label = "Toggle Text",
         .scope = HotkeyScope::ViewerFocused,
         .shortcuts = {ActionShortcut{"⌘1"}}},
        {.id = "viewer.toggle_hex",
         .label = "Toggle Hex",
         .scope = HotkeyScope::ViewerFocused,
         .shortcuts = {ActionShortcut{"⌘1"}}},
        {.id = "menu.command.command_palette",
         .label = "Command Palette",
         .scope = HotkeyScope::Global,
         .shortcuts = {ActionShortcut{"⌘p"}}},
        {.id = "palette.next_section",
         .label = "Next Section",
         .scope = HotkeyScope::CommandPalette,
         .shortcuts = {ActionShortcut{"⌘p"}}},
    };

    const auto viewer_conflicts = FindAllConflictsForEntry(entries, entries[1]);
    REQUIRE(viewer_conflicts.size() == 1);
    CHECK(viewer_conflicts[0].id == "viewer.toggle_hex");

    const auto global_conflicts = FindAllConflictsForEntry(entries, entries[0]);
    CHECK(global_conflicts.empty());

    const auto palette_toggle_conflicts =
        FindConflictingEntries(entries, "menu.command.command_palette", HotkeyScope::Global, ActionShortcut{"⌘p"});
    REQUIRE(palette_toggle_conflicts.size() == 1);
    CHECK(palette_toggle_conflicts[0].id == "palette.next_section");

    std::vector<ActionShortcut> scs = {ActionShortcut{"⌘1"}, ActionShortcut{"⌘2"}, ActionShortcut{"⌘1"}};
    CHECK(RemoveShortcut(scs, ActionShortcut{"⌘1"}));
    CHECK(scs == std::vector<ActionShortcut>{ActionShortcut{"⌘2"}});
    CHECK_FALSE(RemoveShortcut(scs, ActionShortcut{"⌘3"}));
}

TEST_CASE(PREFIX "reserves Cmd+W for Settings window navigation actions")
{
    CHECK(IsReservedInSettingsWindow("menu.file.find", ActionShortcut{"⌘w"}));
    CHECK(IsReservedInSettingsWindow("menu.go.back", ActionShortcut{"⌘w"}));
    CHECK(IsReservedInSettingsWindow("menu.go.forward", ActionShortcut{"⌘w"}));

    CHECK_FALSE(IsReservedInSettingsWindow("menu.file.find", ActionShortcut{"⌥⌘w"}));
    CHECK_FALSE(IsReservedInSettingsWindow("menu.file.find", ActionShortcut{"⌘f"}));
    CHECK_FALSE(IsReservedInSettingsWindow("menu.file.find", ActionShortcut{}));
    CHECK_FALSE(IsReservedInSettingsWindow("menu.file.close", ActionShortcut{"⌘w"}));
}

TEST_CASE(PREFIX "shipped default action shortcuts have zero overlapping-scope conflicts")
{
    std::vector<HotkeyEntry> entries;
    entries.reserve(std::size(nc::bootstrap::g_DefaultActionShortcuts));
    for( const auto &[action_id, persisted] : nc::bootstrap::g_DefaultActionShortcuts ) {
        if( persisted == nullptr || persisted[0] == '\0' )
            continue;
        const std::string_view id{action_id};
        entries.push_back(HotkeyEntry{
            .id = std::string{id},
            .label = std::string{id},
            .scope = ScopeForAction(id),
            .shortcuts = {ActionShortcut{persisted}},
        });
    }

    for( const auto &entry : entries ) {
        const auto conflicts = FindAllConflictsForEntry(entries, entry);
        CAPTURE(entry.id);
        CHECK(conflicts.empty());
    }
}
