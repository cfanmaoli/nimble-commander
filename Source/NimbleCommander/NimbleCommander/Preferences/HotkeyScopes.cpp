// Copyright (C) 2026 The Das Commander and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#include "HotkeyScopes.h"
#include <algorithm>

namespace nc::preferences {

namespace {

bool IsPaletteToggleAction(const std::string_view _id) noexcept
{
    return _id == "menu.command.command_palette" || _id == "menu.command.panel_folder_palette";
}

} // namespace

HotkeyScope ScopeForAction(const std::string_view _action_name) noexcept
{
    if( _action_name.starts_with("palette.") )
        return HotkeyScope::CommandPalette;
    if( _action_name.starts_with("viewer.") )
        return HotkeyScope::ViewerFocused;
    return HotkeyScope::Global;
}

std::string_view ScopeDisplayKey(const HotkeyScope _scope) noexcept
{
    switch( _scope ) {
        case HotkeyScope::Global:
            return "Global";
        case HotkeyScope::ViewerFocused:
            return "Viewer Focus";
        case HotkeyScope::CommandPalette:
            return "Command Palette";
    }
    return "Global";
}

std::string_view ScopeDescriptionKey(const HotkeyScope _scope) noexcept
{
    switch( _scope ) {
        case HotkeyScope::Global:
            return "Active in main windows and file panels.";
        case HotkeyScope::ViewerFocused:
            return "Active only when keyboard focus is inside a Viewer.";
        case HotkeyScope::CommandPalette:
            return "Active only while the Command Palette is open.";
    }
    return "";
}

bool ScopesOverlap(const HotkeyScope _a, const HotkeyScope _b) noexcept
{
    return _a == _b;
}

bool ActionsCanConflict(const std::string_view _a_id,
                        const HotkeyScope _a_scope,
                        const std::string_view _b_id,
                        const HotkeyScope _b_scope) noexcept
{
    if( ScopesOverlap(_a_scope, _b_scope) )
        return true;
    if( (_a_scope == HotkeyScope::CommandPalette && IsPaletteToggleAction(_b_id)) ||
        (_b_scope == HotkeyScope::CommandPalette && IsPaletteToggleAction(_a_id)) ) {
        return true;
    }
    return false;
}

std::vector<HotkeyConflict> FindConflictingEntries(const std::vector<HotkeyEntry> &_entries,
                                                   const std::string_view _candidate_id,
                                                   const HotkeyScope _candidate_scope,
                                                   const nc::utility::ActionShortcut _shortcut)
{
    std::vector<HotkeyConflict> conflicts;
    if( !_shortcut )
        return conflicts;

    for( const auto &entry : _entries ) {
        if( entry.id == _candidate_id )
            continue;
        if( !ActionsCanConflict(_candidate_id, _candidate_scope, entry.id, entry.scope) )
            continue;
        if( std::ranges::find(entry.shortcuts, _shortcut) != entry.shortcuts.end() ) {
            conflicts.push_back(HotkeyConflict{
                .id = entry.id,
                .label = entry.label,
                .scope = entry.scope,
                .shortcut = _shortcut,
            });
        }
    }
    return conflicts;
}

std::vector<HotkeyConflict> FindAllConflictsForEntry(const std::vector<HotkeyEntry> &_entries,
                                                     const HotkeyEntry &_entry)
{
    std::vector<HotkeyConflict> conflicts;
    for( const auto &sc : _entry.shortcuts ) {
        if( !sc )
            continue;
        auto matches = FindConflictingEntries(_entries, _entry.id, _entry.scope, sc);
        conflicts.insert(
            conflicts.end(), std::make_move_iterator(matches.begin()), std::make_move_iterator(matches.end()));
    }
    return conflicts;
}

bool RemoveShortcut(std::vector<nc::utility::ActionShortcut> &_shortcuts, const nc::utility::ActionShortcut _shortcut)
{
    if( !_shortcut )
        return false;
    const size_t before = _shortcuts.size();
    std::erase(_shortcuts, _shortcut);
    return _shortcuts.size() != before;
}

bool IsReservedInSettingsWindow(const std::string_view _action_name,
                                const nc::utility::ActionShortcut _shortcut) noexcept
{
    if( _action_name != "menu.file.find" && _action_name != "menu.go.back" && _action_name != "menu.go.forward" )
        return false;
    return _shortcut == nc::utility::ActionShortcut{"⌘w"};
}

} // namespace nc::preferences
