// Copyright (C) 2026 The Das Commander contributors. Subject to GNU General Public License version 3.
#pragma once
#include <Config/RapidJSON.h>
#include <cstdint>
#include <optional>
#include <string_view>

namespace nc::bootstrap {

// Members that the encoded panels state carries about itself: the app session that wrote it and when, in
// milliseconds since the Unix epoch.
inline constexpr const char *g_WindowStateSessionKey = "session";
inline constexpr const char *g_WindowStateWrittenAtKey = "writtenAt";

// The session tag of an encoded panels state, or an empty view if it has none (e.g. an older version wrote it).
inline std::string_view WindowStateSessionTag(const config::Value &_state) noexcept
{
    if( !_state.IsObject() )
        return {};
    const auto it = _state.FindMember(g_WindowStateSessionKey);
    if( it == _state.MemberEnd() || !it->value.IsString() )
        return {};
    return {it->value.GetString(), it->value.GetStringLength()};
}

// When an encoded panels state was written, if it says so.
inline std::optional<int64_t> WindowStateWrittenAt(const config::Value &_state) noexcept
{
    if( !_state.IsObject() )
        return std::nullopt;
    const auto it = _state.FindMember(g_WindowStateWrittenAtKey);
    if( it == _state.MemberEnd() || !it->value.IsInt64() )
        return std::nullopt;
    return it->value.GetInt64();
}

// True if an encoded panels state has the shape that can be restored: two panes with at least one tab each.
inline bool IsRestorableWindowState(const config::Value &_state) noexcept
{
    if( !_state.IsObject() )
        return false;
    const auto it = _state.FindMember("panels_v1");
    if( it == _state.MemberEnd() || !it->value.IsArray() || it->value.Size() != 2 )
        return false;
    return it->value[0].IsArray() && !it->value[0].Empty() && it->value[1].IsArray() && !it->value[1].Empty();
}

// macOS keeps its own copy of a window's state ("system state") and restores windows from it ahead of the
// app's own copy, which is written to the state config whenever the last main window closes, including on
// quit ("saved state"). The system copy goes stale whenever a session ends without macOS saving it again,
// e.g. after a launch with ApplePersistenceIgnoreState, and the saved copy is replaced wholesale when settings
// are imported. Decides whether the saved state should be restored instead of the system one:
// - never if the saved state can't be restored;
// - if there is no system state;
// - if the saved state comes from outside the app (untagged) while the system state was written by this
//   version (tagged), as after an import;
// - if both come from different sessions and the saved state was written later. A crash leaves an older saved
//   state next to a newer system state, which then wins. Within one session the system state is current and
//   is the only one that knows about the other windows.
inline bool PreferSavedWindowStateOverSystemState(const config::Value *_system_state,
                                                  const config::Value &_saved_state) noexcept
{
    if( !IsRestorableWindowState(_saved_state) )
        return false;
    if( _system_state == nullptr || !IsRestorableWindowState(*_system_state) )
        return true;

    const std::string_view saved_tag = WindowStateSessionTag(_saved_state);
    const std::string_view system_tag = WindowStateSessionTag(*_system_state);
    if( saved_tag.empty() )
        return !system_tag.empty();
    if( saved_tag == system_tag )
        return false;

    const auto saved_at = WindowStateWrittenAt(_saved_state);
    const auto system_at = WindowStateWrittenAt(*_system_state);
    if( !saved_at )
        return false;
    if( !system_at )
        return true;
    return *saved_at > *system_at;
}

} // namespace nc::bootstrap
