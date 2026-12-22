// Copyright (C) 2018-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once

#include "OverwritesStorage.h"
#include <atomic>
#include <filesystem>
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

    std::optional<std::string> Read() const override;
    void Write(std::string_view _overwrites_json) override;
    void SetExternalChangeCallback(std::function<void()> _callback) override;

private:
    void OverwritesDirChanged();

    struct FileTimestamp {
        time_t sec = 0;
        long nsec = 0;
        bool operator==(const FileTimestamp &_other) const noexcept = default;
    };

    std::filesystem::path m_Path;
    mutable std::mutex m_WriteMutex;
    mutable FileTimestamp m_OverwritesTime;
    uint64_t m_DirObservationTicket = {0};
    mutable std::mutex m_CallbackMutex;
    std::function<void()> m_OnChange;
};

} // namespace nc::config
