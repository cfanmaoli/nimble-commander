// Copyright (C) 2026 NC Fork contributors. Subject to GNU General Public License version 3.
#include "FileCollectorWatcher.h"
#include <dispatch/dispatch.h>

namespace nc::panel {

namespace {
constexpr int64_t kDebounceNs = 150 * NSEC_PER_MSEC;
}

FileCollectorWatcher::FileCollectorWatcher(FileCollectorStorage &_storage, nc::utility::FSEventsDirUpdate &_fs_events)
    : m_Storage(_storage), m_FSEvents(_fs_events), m_Alive(std::make_shared<std::atomic<bool>>(true)),
      m_Generation(std::make_shared<std::atomic<uint64_t>>(0))
{
    dispatch_queue_t q =
        dispatch_queue_create("io.github.cfanmaoli.NCFork.file-collector-watcher", DISPATCH_QUEUE_SERIAL);
    m_Queue = (__bridge_retained void *)q;
}

FileCollectorWatcher::~FileCollectorWatcher()
{
    m_Alive->store(false, std::memory_order_release);
    StopWatching();
    if( m_Queue != nullptr ) {
        dispatch_queue_t q = (__bridge_transfer dispatch_queue_t)m_Queue;
        (void)q;
        m_Queue = nullptr;
    }
}

void FileCollectorWatcher::ClearTickets()
{
    std::vector<uint64_t> tickets;
    {
        std::lock_guard lock{m_Lock};
        tickets.swap(m_Tickets);
    }
    for( const uint64_t ticket : tickets )
        m_FSEvents.RemoveWatchPathWithTicket(ticket);
}

void FileCollectorWatcher::StopWatching()
{
    m_Generation->fetch_add(1, std::memory_order_acq_rel);
    {
        std::lock_guard lock{m_Lock};
        m_CollectionId.clear();
        m_RefreshScheduled = false;
    }
    ClearTickets();
}

void FileCollectorWatcher::WatchCollection(std::string _collection_id)
{
    ClearTickets();
    const uint64_t gen = m_Generation->fetch_add(1, std::memory_order_acq_rel) + 1;

    std::vector<std::string> dirs;
    {
        std::lock_guard lock{m_Lock};
        m_CollectionId = std::move(_collection_id);
        m_RefreshScheduled = false;
        dirs = m_Storage.UniqueParentDirectories(m_CollectionId);
    }

    auto alive = m_Alive;
    std::vector<uint64_t> new_tickets;
    new_tickets.reserve(dirs.size());
    for( const auto &dir : dirs ) {
        const uint64_t ticket = m_FSEvents.AddWatchPath(dir, [this, alive] {
            if( !alive->load(std::memory_order_acquire) )
                return;
            ScheduleRefresh();
        });
        if( ticket != nc::utility::FSEventsDirUpdate::no_ticket )
            new_tickets.push_back(ticket);
    }

    {
        std::lock_guard lock{m_Lock};
        if( m_Generation->load(std::memory_order_acquire) == gen ) {
            m_Tickets = std::move(new_tickets);
        }
        else {
            // Superseded while registering watches — release immediately.
            for( const uint64_t ticket : new_tickets )
                m_FSEvents.RemoveWatchPathWithTicket(ticket);
        }
    }

    RefreshNow();
}

void FileCollectorWatcher::ScheduleRefresh()
{
    std::string col_id;
    uint64_t gen = 0;
    {
        std::lock_guard lock{m_Lock};
        if( m_CollectionId.empty() || m_RefreshScheduled )
            return;
        m_RefreshScheduled = true;
        col_id = m_CollectionId;
        gen = m_Generation->load(std::memory_order_acquire);
    }

    auto alive = m_Alive;
    auto generation = m_Generation;
    dispatch_queue_t q = (__bridge dispatch_queue_t)m_Queue;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, kDebounceNs), q, ^{
      if( !alive->load(std::memory_order_acquire) || generation->load(std::memory_order_acquire) != gen )
          return;
      {
          std::lock_guard lock{m_Lock};
          m_RefreshScheduled = false;
      }
      RunProbe(col_id, gen);
    });
}

void FileCollectorWatcher::RefreshNow()
{
    std::string col_id;
    uint64_t gen = 0;
    {
        std::lock_guard lock{m_Lock};
        if( m_CollectionId.empty() )
            return;
        col_id = m_CollectionId;
        gen = m_Generation->load(std::memory_order_acquire);
    }

    auto alive = m_Alive;
    auto generation = m_Generation;
    dispatch_queue_t q = (__bridge dispatch_queue_t)m_Queue;
    dispatch_async(q, ^{
      if( !alive->load(std::memory_order_acquire) || generation->load(std::memory_order_acquire) != gen )
          return;
      RunProbe(col_id, gen);
    });
}

void FileCollectorWatcher::RunProbe(std::string _collection_id, uint64_t _generation)
{
    const auto tab = m_Storage.CollectionById(_collection_id);
    if( !tab || tab->items.empty() )
        return;

    std::vector<PathProbeResult> updates;
    updates.reserve(tab->items.size());
    for( const auto &item : tab->items ) {
        if( !m_Alive->load(std::memory_order_acquire) || m_Generation->load(std::memory_order_acquire) != _generation )
            return;
        updates.push_back(FileCollectorStorage::ProbePathStatus(item.path));
    }

    if( !m_Alive->load(std::memory_order_acquire) || m_Generation->load(std::memory_order_acquire) != _generation )
        return;
    m_Storage.ApplyStatusUpdates(_collection_id, updates);
}

} // namespace nc::panel
