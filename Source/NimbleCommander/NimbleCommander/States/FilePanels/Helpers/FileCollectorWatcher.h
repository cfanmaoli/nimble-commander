// Copyright (C) 2026 NC Fork contributors. Subject to GNU General Public License version 3.
#pragma once

#include "FileCollectorStorage.h"
#include <Utility/FSEventsDirUpdate.h>
#include <atomic>
#include <memory>
#include <mutex>
#include <string>
#include <vector>

namespace nc::panel {

/**
 * Monitors unique parent directories of the currently visible File Collector tab via FSEventsDirUpdate,
 * debouncing bursts and probing items with lstat() on a private serial background queue.
 */
class FileCollectorWatcher
{
public:
    explicit FileCollectorWatcher(
        FileCollectorStorage &_storage,
        nc::utility::FSEventsDirUpdate &_fs_events = nc::utility::FSEventsDirUpdate::Instance());
    ~FileCollectorWatcher();

    FileCollectorWatcher(const FileCollectorWatcher &) = delete;
    FileCollectorWatcher &operator=(const FileCollectorWatcher &) = delete;

    // Starts (or updates) directory watches for _collection_id and triggers an immediate probe.
    void WatchCollection(std::string _collection_id);

    // Removes all active directory watches and cancels pending probes.
    void StopWatching();

    // Schedules a debounced lstat probe of the watched collection.
    void ScheduleRefresh();

    // Immediately probes the watched collection on the background queue.
    void RefreshNow();

private:
    struct State;
    std::shared_ptr<State> m_State;
};

} // namespace nc::panel
