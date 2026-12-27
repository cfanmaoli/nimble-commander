// Copyright (C) 2026 The Das Commander and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#pragma once

#include <Utility/ActionShortcut.h>
#include <cstdint>
#include <string>
#include <string_view>
#include <vector>

namespace nc::preferences {

// Execution scopes for keyboard shortcuts in NC Fork.
// All viewer.* actions (including mode switches) are active only while focus is inside a Viewer,
// so ViewerFocused does not overlap with Global.
enum class HotkeyScope : uint8_t {
    Global,
    ViewerFocused,
    CommandPalette,
};

struct HotkeyEntry {
    std::string id;
    std::string label;
    HotkeyScope scope = HotkeyScope::Global;
    std::vector<nc::utility::ActionShortcut> shortcuts;
};

struct HotkeyConflict {
    std::string id;
    std::string label;
    HotkeyScope scope = HotkeyScope::Global;
    nc::utility::ActionShortcut shortcut;
};

[[nodiscard]] HotkeyScope ScopeForAction(std::string_view _action_name) noexcept;
[[nodiscard]] std::string_view ScopeDisplayKey(HotkeyScope _scope) noexcept;
[[nodiscard]] std::string_view ScopeDescriptionKey(HotkeyScope _scope) noexcept;
[[nodiscard]] bool ScopesOverlap(HotkeyScope _a, HotkeyScope _b) noexcept;
[[nodiscard]] bool
ActionsCanConflict(std::string_view _a_id, HotkeyScope _a_scope, std::string_view _b_id, HotkeyScope _b_scope) noexcept;

[[nodiscard]] std::vector<HotkeyConflict> FindConflictingEntries(const std::vector<HotkeyEntry> &_entries,
                                                                 std::string_view _candidate_id,
                                                                 HotkeyScope _candidate_scope,
                                                                 nc::utility::ActionShortcut _shortcut);

[[nodiscard]] std::vector<HotkeyConflict> FindAllConflictsForEntry(const std::vector<HotkeyEntry> &_entries,
                                                                   const HotkeyEntry &_entry);

[[nodiscard]] bool RemoveShortcut(std::vector<nc::utility::ActionShortcut> &_shortcuts,
                                  nc::utility::ActionShortcut _shortcut);

// True iff _shortcut is reserved by the Settings window (Cmd+W always closes Settings) and
// cannot be assigned to Settings navigation actions (Find, Back, Forward).
[[nodiscard]] bool IsReservedInSettingsWindow(std::string_view _action_name,
                                              nc::utility::ActionShortcut _shortcut) noexcept;

} // namespace nc::preferences
