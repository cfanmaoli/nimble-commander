// Copyright (C) 2026 NC Fork contributors. Subject to GNU General Public License version 3.
#include "FileCollectorWatcher.h"
#include <algorithm>
#include <dispatch/dispatch.h>

namespace nc::panel {

namespace {
constexpr int64_t kDebounceNs = 150 * NSEC_PER_MSEC;
constexpr size_t kMaxWatchedDirectories = 64;
} // namespace

struct FileCollectorWatcher::State {
    State(FileCollectorStorage &_storage, nc::utility::FSEventsDirUpdate &_fs_events)
        : storage(&_storage), fs_events(&_fs_events),
          queue(dispatch_queue_create("io.github.cfanmaoli.NCFork.file-collector-watcher", DISPATCH_QUEUE_SERIAL))
    {
    }

    ~State() { queue = nil; }

    void ClearTickets()
    {
        std::vector<uint64_t> old_tickets;
        {
            std::lock_guard guard{lock};
            old_tickets.swap(tickets);
        }
        if( old_tickets.empty() )
            return;
        std::lock_guard fs_guard{fs_mutex};
        if( fs_events == nullptr )
            return;
        for( const uint64_t ticket : old_tickets )
            fs_events->RemoveWatchPathWithTicket(ticket);
    }

    static void RunProbe(const std::shared_ptr<State> &_state, std::string _collection_id, uint64_t _generation)
    {
        std::shared_ptr<const CollectionTab> tab;
        {
            std::lock_guard storage_guard{_state->storage_mutex};
            if( !_state->alive.load(std::memory_order_acquire) || _state->storage == nullptr ||
                _state->generation.load(std::memory_order_acquire) != _generation )
                return;
            tab = _state->storage->CollectionSnapshotById(_collection_id);
        }
        if( !tab || tab->items.empty() )
            return;

        std::vector<PathProbeResult> updates;
        updates.reserve(tab->items.size());
        for( const auto &item : tab->items ) {
            if( !_state->alive.load(std::memory_order_acquire) ||
                _state->generation.load(std::memory_order_acquire) != _generation )
                return;
            updates.push_back(FileCollectorStorage::ProbePathStatus(item.path));
        }

        std::lock_guard storage_guard{_state->storage_mutex};
        if( !_state->alive.load(std::memory_order_acquire) || _state->storage == nullptr ||
            _state->generation.load(std::memory_order_acquire) != _generation )
            return;
        _state->storage->ApplyStatusUpdates(_collection_id, updates);
    }

    static void ScheduleRefresh(const std::shared_ptr<State> &_state)
    {
        std::string col_id;
        uint64_t gen = 0;
        {
            std::lock_guard guard{_state->lock};
            if( !_state->alive.load(std::memory_order_acquire) || _state->collection_id.empty() ||
                _state->refresh_scheduled )
                return;
            _state->refresh_scheduled = true;
            col_id = _state->collection_id;
            gen = _state->generation.load(std::memory_order_acquire);
        }

        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, kDebounceNs), _state->queue, ^{
          if( !_state->alive.load(std::memory_order_acquire) ||
              _state->generation.load(std::memory_order_acquire) != gen )
              return;
          {
              std::lock_guard guard{_state->lock};
              _state->refresh_scheduled = false;
          }
          RunProbe(_state, col_id, gen);
        });
    }

    std::atomic<bool> alive{true};
    std::atomic<uint64_t> generation{0};
    std::mutex lock;
    std::string collection_id;
    std::vector<uint64_t> tickets;
    bool refresh_scheduled = false;
    std::mutex storage_mutex; // held only around fast in-memory storage calls, never across lstat
    FileCollectorStorage *storage = nullptr;
    std::mutex fs_mutex;
    nc::utility::FSEventsDirUpdate *fs_events = nullptr;
    dispatch_queue_t queue = nil;
};

FileCollectorWatcher::FileCollectorWatcher(FileCollectorStorage &_storage, nc::utility::FSEventsDirUpdate &_fs_events)
    : m_State(std::make_shared<State>(_storage, _fs_events))
{
}

FileCollectorWatcher::~FileCollectorWatcher()
{
    auto state = m_State;
    state->alive.store(false, std::memory_order_release);
    state->generation.fetch_add(1, std::memory_order_acq_rel);

    std::vector<uint64_t> old_tickets;
    {
        std::lock_guard guard{state->lock};
        state->collection_id.clear();
        state->refresh_scheduled = false;
        old_tickets.swap(state->tickets);
    }
    {
        std::lock_guard storage_guard{state->storage_mutex};
        state->storage = nullptr;
    }
    {
        std::lock_guard fs_guard{state->fs_mutex};
        if( state->fs_events != nullptr ) {
            for( const uint64_t ticket : old_tickets )
                state->fs_events->RemoveWatchPathWithTicket(ticket);
            state->fs_events = nullptr;
        }
    }
}

void FileCollectorWatcher::StopWatching()
{
    auto state = m_State;
    state->generation.fetch_add(1, std::memory_order_acq_rel);
    {
        std::lock_guard guard{state->lock};
        state->collection_id.clear();
        state->refresh_scheduled = false;
    }
    dispatch_async(state->queue, ^{
      if( !state->alive.load(std::memory_order_acquire) )
          return;
      state->ClearTickets();
    });
}

void FileCollectorWatcher::WatchCollection(std::string _collection_id)
{
    auto state = m_State;
    const uint64_t gen = state->generation.fetch_add(1, std::memory_order_acq_rel) + 1;
    {
        std::lock_guard guard{state->lock};
        state->collection_id = _collection_id;
        state->refresh_scheduled = false;
    }

    dispatch_async(state->queue, ^{
      if( !state->alive.load(std::memory_order_acquire) || state->generation.load(std::memory_order_acquire) != gen )
          return;

      state->ClearTickets();
      if( !state->alive.load(std::memory_order_acquire) || state->generation.load(std::memory_order_acquire) != gen )
          return;

      std::vector<std::string> dirs;
      {
          std::lock_guard storage_guard{state->storage_mutex};
          if( !state->alive.load(std::memory_order_acquire) || state->storage == nullptr ||
              state->generation.load(std::memory_order_acquire) != gen )
              return;
          dirs = state->storage->UniqueParentDirectories(_collection_id);
      }
      if( dirs.size() > kMaxWatchedDirectories )
          dirs.resize(kMaxWatchedDirectories);

      std::vector<uint64_t> new_tickets;
      new_tickets.reserve(dirs.size());
      {
          std::lock_guard fs_guard{state->fs_mutex};
          if( !state->alive.load(std::memory_order_acquire) || state->fs_events == nullptr ||
              state->generation.load(std::memory_order_acquire) != gen )
              return;
          for( const auto &dir : dirs ) {
              if( !state->alive.load(std::memory_order_acquire) ||
                  state->generation.load(std::memory_order_acquire) != gen )
                  break;
              const uint64_t ticket = state->fs_events->AddWatchPath(dir, [state] {
                  if( !state->alive.load(std::memory_order_acquire) )
                      return;
                  State::ScheduleRefresh(state);
              });
              if( ticket != nc::utility::FSEventsDirUpdate::no_ticket )
                  new_tickets.push_back(ticket);
          }

          if( !state->alive.load(std::memory_order_acquire) ||
              state->generation.load(std::memory_order_acquire) != gen ) {
              for( const uint64_t ticket : new_tickets )
                  state->fs_events->RemoveWatchPathWithTicket(ticket);
              return;
          }
      }

      std::vector<uint64_t> discarded_tickets;
      {
          std::lock_guard guard{state->lock};
          if( !state->alive.load(std::memory_order_acquire) ||
              state->generation.load(std::memory_order_acquire) != gen )
              discarded_tickets.swap(new_tickets);
          else
              state->tickets.swap(new_tickets);
      }
      if( !discarded_tickets.empty() ) {
          std::lock_guard fs_guard{state->fs_mutex};
          if( state->fs_events != nullptr ) {
              for( const uint64_t ticket : discarded_tickets )
                  state->fs_events->RemoveWatchPathWithTicket(ticket);
          }
          return;
      }

      State::RunProbe(state, _collection_id, gen);
    });
}

void FileCollectorWatcher::ScheduleRefresh()
{
    State::ScheduleRefresh(m_State);
}

void FileCollectorWatcher::RefreshNow()
{
    auto state = m_State;
    std::string col_id;
    uint64_t gen = 0;
    {
        std::lock_guard guard{state->lock};
        if( state->collection_id.empty() )
            return;
        col_id = state->collection_id;
        gen = state->generation.load(std::memory_order_acquire);
    }

    dispatch_async(state->queue, ^{
      if( !state->alive.load(std::memory_order_acquire) || state->generation.load(std::memory_order_acquire) != gen )
          return;
      State::RunProbe(state, col_id, gen);
    });
}

} // namespace nc::panel
