// Copyright (C) 2013-2024 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once
#include "FSEventsDirUpdate.h"
#include <DiskArbitration/DiskArbitration.h>
#include <CoreServices/CoreServices.h>
#include <dispatch/dispatch.h>
#include <atomic>
#include <mutex>
#include <filesystem>
#include <Base/UnorderedUtil.h>

namespace nc::utility {

class FSEventsDirUpdateImpl : public FSEventsDirUpdate
{
public:
    FSEventsDirUpdateImpl();
    ~FSEventsDirUpdateImpl() override;

    uint64_t AddWatchPath(std::string_view _path, std::function<void()> _handler) override;

    uint64_t AddWatchPath(std::string_view _path, EventPathsHandler _handler) override;

    void RemoveWatchPathWithTicket(uint64_t _ticket) override;

    // Implementation detail exposed for testability
    static bool ShouldFire(std::string_view _watched_path,
                           size_t _num_events,
                           const char *_event_paths[],
                           const FSEventStreamEventFlags _event_flags[]) noexcept;

private:
    struct HandlerEntry {
        uint64_t ticket = 0;
        std::shared_ptr<std::atomic<bool>> alive;
        std::function<void()> fn;
    };
    struct PathHandlerEntry {
        uint64_t ticket = 0;
        std::shared_ptr<std::atomic<bool>> alive;
        EventPathsHandler fn;
    };

    struct WatchData {
        std::string path; // canonical fs representation, should include a trailing slash
        FSEventStreamRef stream = nullptr;
        std::atomic_bool cancelled{false};
        // Guards the handler lists: the stream callback (on m_EventsQueue -> main queue) copies
        // them while other threads may still be attaching or removing handlers.
        std::mutex handlers_mutex;
        std::vector<HandlerEntry> handlers;
        std::vector<PathHandlerEntry> path_handlers;
    };

    using WatchesT = ankerl::unordered_dense::
        map<std::string, std::shared_ptr<WatchData>, UnorderedStringHashEqual, UnorderedStringHashEqual>;

    void OnVolumeDidUnmount(const std::string &_on_path) override;

    static void DiskDisappeared(DADiskRef disk, void *context);
    static void FSEventsDirUpdateCallback(ConstFSEventStreamRef _stream_ref,
                                          void *_user_data,
                                          size_t _num,
                                          void *_paths,
                                          const FSEventStreamEventFlags _flags[],
                                          const FSEventStreamEventId _ids[]);
    static FSEventStreamRef
    CreateEventStream(const std::string &path, std::shared_ptr<WatchData> watch, FSEventStreamEventId _since_when);

    // Registers a handler for '_path', creating (or reusing) the underlying event stream.
    uint64_t AddWatchPathImpl(std::string_view _path, const std::function<void(WatchData &, uint64_t)> &_attach);

    std::mutex m_Lock;
    WatchesT m_Watches;                                                 // path -> watch data;
    ankerl::unordered_dense::map<uint64_t, std::string> m_TicketToPath; // O(1) ticket -> canonical path
    std::atomic_ulong m_LastTicket{1};                                  // no #0 ticket, it's an error code
    dispatch_queue_t m_EventsQueue = nullptr;
    dispatch_queue_t m_TeardownQueue = nullptr;
};

} // namespace nc::utility
