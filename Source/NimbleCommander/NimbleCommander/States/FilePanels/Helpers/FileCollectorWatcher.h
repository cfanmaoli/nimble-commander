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
    void ClearTickets();
    void RunProbe(std::string _collection_id, uint64_t _generation);

    FileCollectorStorage &m_Storage;
    nc::utility::FSEventsDirUpdate &m_FSEvents;

    std::shared_ptr<std::atomic<bool>> m_Alive;
    std::shared_ptr<std::atomic<uint64_t>> m_Generation;
    std::mutex m_Lock;
    std::string m_CollectionId;
    std::vector<uint64_t> m_Tickets;
    bool m_RefreshScheduled = false;
    void *m_Queue = nullptr; // dispatch_queue_t (bridged safely in .mm)
};

} // namespace nc::panel
