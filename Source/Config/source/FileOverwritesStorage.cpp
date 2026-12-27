// Copyright (C) 2018-2025 Michael Kazakov. Subject to GNU General Public License version 3.
#include "FileOverwritesStorage.h"
#include "Log.h"
#include <sys/stat.h>
#include <unistd.h>
#include <fstream>
#include <Base/CommonPaths.h>
#include <Base/WriteAtomically.h>
#include <Utility/FSEventsDirUpdate.h>
#include <filesystem>
#include <fmt/std.h>

namespace nc::config {

using utility::FSEventsDirUpdate;
static std::optional<std::string> Load(const std::string &_filepath);
static std::pair<time_t, long> ModificationTime(const std::string &_filepath);

FileOverwritesStorage::FileOverwritesStorage(const std::filesystem::path &_file_path)
    : m_State(std::make_shared<State>(_file_path))
{
    Log::Trace("Created storage with path: {}", _file_path);
    const auto parent_path = _file_path.parent_path();
    Log::Trace("Setting observation for directory: {}", parent_path);
    m_DirObservationTicket = FSEventsDirUpdate::Instance().AddWatchPath(
        parent_path.c_str(), [state = m_State] { state->OverwritesDirChanged(); });
}

FileOverwritesStorage::~FileOverwritesStorage()
{
    {
        const std::lock_guard lock{m_State->callback_mutex};
        m_State->alive = false;
        m_State->on_change = nullptr;
    }
    FSEventsDirUpdate::Instance().RemoveWatchPathWithTicket(m_DirObservationTicket);
    Log::Trace("Instance destroyed");
}

std::optional<std::string> FileOverwritesStorage::Read() const
{
    const std::lock_guard lock{m_State->write_mutex};
    auto file_contents = Load(m_State->path);
    if( file_contents ) {
        Log::Info("Successfully read overwrites from {}", m_State->path);
        const auto [sec, nsec] = ModificationTime(m_State->path);
        m_State->overwrites_time = {.sec = sec, .nsec = nsec};
    }
    else {
        Log::Info("Failed to read overwrites from {}", m_State->path);
    }
    return file_contents;
}

void FileOverwritesStorage::Write(std::string_view _overwrites_json)
{
    const auto bytes = std::span<const std::byte>(reinterpret_cast<const std::byte *>(_overwrites_json.data()),
                                                  _overwrites_json.length());
    const std::lock_guard lock{m_State->write_mutex};
    if( const auto rc = base::WriteAtomically(m_State->path, bytes, true); rc ) {
        Log::Info("Successfully written overwrites to {}", m_State->path);
        const auto [sec, nsec] = ModificationTime(m_State->path);
        m_State->overwrites_time = {.sec = sec, .nsec = nsec};
    }
    else {
        Log::Error("Failed to write overwrites to {}: {}", m_State->path, rc.error().LocalizedFailureReason());
    }
}

void FileOverwritesStorage::SetExternalChangeCallback(std::function<void()> _callback)
{
    const std::lock_guard lock{m_State->callback_mutex};
    m_State->on_change = std::move(_callback);
}

void FileOverwritesStorage::State::OverwritesDirChanged()
{
    Log::Info("Overwrites directory was changed");
    bool changed = false;
    {
        const std::lock_guard lock{write_mutex};
        const auto [sec, nsec] = ModificationTime(path);
        const FileTimestamp current_time{.sec = sec, .nsec = nsec};
        if( current_time != overwrites_time ) {
            overwrites_time = current_time;
            changed = true;
        }
    }
    if( !changed )
        return;

    std::function<void()> callback;
    {
        const std::lock_guard lock{callback_mutex};
        if( !alive )
            return;
        callback = on_change;
    }
    if( callback )
        callback();
}

static std::optional<std::string> Load(const std::string &_filepath)
{
    std::ifstream in(_filepath, std::ios::in | std::ios::binary);
    if( !in )
        return std::nullopt;

    std::string contents;
    in.seekg(0, std::ios::end);
    const auto length = in.tellg();
    contents.resize(static_cast<size_t>(length));
    in.seekg(0, std::ios::beg);
    in.read(contents.data(), length);
    in.close();
    return contents;
}

static std::pair<time_t, long> ModificationTime(const std::string &_filepath)
{
    struct stat st{};
    if( stat(_filepath.c_str(), &st) == 0 )
        return {st.st_mtimespec.tv_sec, st.st_mtimespec.tv_nsec};
    return {0, 0};
}

} // namespace nc::config
