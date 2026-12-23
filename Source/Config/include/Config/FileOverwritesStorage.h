// Copyright (C) 2018-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once

#include "OverwritesStorage.h"
#include <filesystem>
#include <memory>
#include <mutex>
#include <string_view>
#include <time.h>

namespace nc::config {

class FileOverwritesStorage : public OverwritesStorage
{
public:
    FileOverwritesStorage(const std::filesystem::path &_file_path);
    FileOverwritesStorage(const FileOverwritesStorage &) = delete;
    ~FileOverwritesStorage() override;

    void operator=(const FileOverwritesStorage &) = delete;

    [[nodiscard]] std::optional<std::string> Read() const override;
    void Write(std::string_view _overwrites_json) override;
    void SetExternalChangeCallback(std::function<void()> _callback) override;

private:
    struct FileTimestamp {
        time_t sec = 0;
        long nsec = 0;
        bool operator==(const FileTimestamp &_other) const noexcept = default;
    };

    struct State {
        explicit State(std::filesystem::path _file_path) : path(std::move(_file_path)) {}
        void OverwritesDirChanged();

        std::filesystem::path path;
        mutable std::mutex write_mutex;
        mutable FileTimestamp overwrites_time;
        mutable std::mutex callback_mutex;
        std::function<void()> on_change;
        bool alive = true;
    };

    std::shared_ptr<State> m_State;
    uint64_t m_DirObservationTicket = {0};
};

} // namespace nc::config
