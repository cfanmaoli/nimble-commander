// Copyright (C) 2016-2025 Michael Kazakov. Subject to GNU General Public License version 3.
#include "History.h"
#include <Config/Json.h>
#include <Utility/Encodings.h>
#include <algorithm>

namespace nc::viewer {

static constexpr const char *g_ConfigMaximumHistoryEntries = "viewer.maximumHistoryEntries";
static constexpr const char *g_ConfigSaveFileEnconding = "viewer.saveFileEncoding";
static constexpr const char *g_ConfigSaveFileMode = "viewer.saveFileMode";
static constexpr const char *g_ConfigSaveFilePosition = "viewer.saveFilePosition";
static constexpr const char *g_ConfigSaveFileWrapping = "viewer.saveFileWrapping";
static constexpr const char *g_ConfigSaveFileSelection = "viewer.saveFileSelection";
static constexpr const char *g_ConfigSaveFileLanguage = "viewer.saveFileLanguage";

static nc::config::Value HistoryEntryToJSONObject(const History::Entry &_entry)
{
    using namespace nc::config;
    Value o(kObjectType);
    o.AddMember("path", MakeStandaloneString(_entry.path));
    o.AddMember("position", Value(_entry.position));
    o.AddMember("wrapping", Value(_entry.wrapping));
    o.AddMember("mode", Value(static_cast<int>(_entry.view_mode)));
    o.AddMember("encoding", MakeStandaloneString(utility::NameFromEncoding(_entry.encoding)));
    o.AddMember("selection_loc", Value(static_cast<int64_t>(_entry.selection.location)));
    o.AddMember("selection_len", Value(static_cast<int64_t>(_entry.selection.length)));
    if( _entry.language ) {
        o.AddMember("language", MakeStandaloneString(_entry.language.value()));
    }
    return o;
}

static std::optional<History::Entry> JSONObjectToHistoryEntry(const nc::config::Value &_object)
{
    using namespace nc::config;
    const auto has_string = [&](const char *_key) { return _object.HasMember(_key) && _object[_key].IsString(); };
    const auto has_number = [&](const char *_key) { return _object.HasMember(_key) && _object[_key].IsNumber(); };
    const auto has_bool = [&](const char *_key) { return _object.HasMember(_key) && _object[_key].IsBool(); };

    History::Entry e;

    if( _object.GetType() != kObjectType )
        return std::nullopt;

    if( !has_string("path") )
        return std::nullopt;

    e.path = _object["path"].GetString();

    if( has_number("position") )
        e.position = _object["position"].GetInt64();

    if( has_bool("wrapping") )
        e.wrapping = _object["wrapping"].GetBool();

    if( has_number("mode") ) {
        const int raw_mode = _object["mode"].GetInt();
        if( raw_mode >= static_cast<int>(ViewMode::Text) && raw_mode <= static_cast<int>(ViewMode::Archive) )
            e.view_mode = static_cast<ViewMode>(raw_mode);
        else
            e.view_mode = ViewMode::Text;
    }

    if( has_string("encoding") )
        e.encoding = utility::EncodingFromName(_object["encoding"].GetString());

    if( has_number("selection_loc") && has_number("selection_len") ) {
        e.selection.location = _object["selection_loc"].GetInt64();
        e.selection.length = _object["selection_len"].GetInt64();
    }

    if( has_string("language") ) {
        e.language = _object["language"].GetString();
    }

    return e;
}

History::History(nc::config::Config &_global_config, nc::config::Config &_state_config, const char *_config_path)
    : m_GlobalConfig(_global_config), m_StateConfig(_state_config), m_StateConfigPath(_config_path)
{
    m_Limit = std::clamp(m_GlobalConfig.GetInt(g_ConfigMaximumHistoryEntries), 0, 4096);

    LoadSaveOptions();
    m_GlobalConfig.ObserveMany(
        m_ConfigObservations,
        [this] { LoadSaveOptions(); },
        std::initializer_list<const char *>{g_ConfigSaveFileEnconding,
                                            g_ConfigSaveFileMode,
                                            g_ConfigSaveFilePosition,
                                            g_ConfigSaveFileWrapping,
                                            g_ConfigSaveFileSelection,
                                            g_ConfigSaveFileLanguage});
    LoadFromStateConfig();
}

void History::AddEntry(Entry _entry)
{
    const auto lock = std::lock_guard{m_HistoryLock};
    const auto it = std::ranges::find_if(m_History, [&](auto &_i) { return _i.path == _entry.path; });
    if( it != std::end(m_History) )
        m_History.erase(it);
    m_History.push_front(std::move(_entry));

    while( m_History.size() >= m_Limit )
        m_History.pop_back();
}

std::optional<History::Entry> History::EntryByPath(const std::string &_path) const
{
    const auto lock = std::lock_guard{m_HistoryLock};
    const auto it = std::ranges::find_if(m_History, [&](auto &_i) { return _i.path == _path; });
    if( it != std::end(m_History) )
        return *it;
    return std::nullopt;
}

void History::LoadSaveOptions()
{
    m_Options.encoding = m_GlobalConfig.GetBool(g_ConfigSaveFileEnconding);
    m_Options.mode = m_GlobalConfig.GetBool(g_ConfigSaveFileMode);
    m_Options.position = m_GlobalConfig.GetBool(g_ConfigSaveFilePosition);
    m_Options.wrapping = m_GlobalConfig.GetBool(g_ConfigSaveFileWrapping);
    m_Options.selection = m_GlobalConfig.GetBool(g_ConfigSaveFileSelection);
    m_Options.language = m_GlobalConfig.GetBool(g_ConfigSaveFileLanguage);
}

History::SaveOptions History::Options() const
{
    return m_Options;
}

bool History::Enabled() const
{
    const auto options = Options();
    return options.encoding || options.mode || options.position || options.wrapping || options.selection ||
           options.language;
}

void History::SaveToStateConfig() const
{
    nc::config::Value entries(nc::config::kArrayType);
    {
        const auto lock = std::lock_guard{m_HistoryLock};
        for( auto &e : m_History ) {
            auto o = HistoryEntryToJSONObject(e);
            if( o.GetType() != nc::config::kNullType )
                entries.PushBack(std::move(o));
        }
    }
    m_StateConfig.Set(m_StateConfigPath, entries);
}

void History::LoadFromStateConfig()
{
    using namespace nc::config;
    auto entries = m_StateConfig.Get(m_StateConfigPath);
    const auto lock = std::lock_guard{m_HistoryLock};
    if( entries.GetType() == kArrayType ) {
        for( auto i = entries.Begin(), e = entries.End(); i != e; ++i )
            if( auto c = JSONObjectToHistoryEntry(*i) )
                m_History.emplace_back(*c);
    }
}

void History::ClearHistory()
{
    const auto lock = std::lock_guard{m_HistoryLock};
    m_History.clear();
}

} // namespace nc::viewer
