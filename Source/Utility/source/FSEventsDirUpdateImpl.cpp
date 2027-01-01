// Copyright (C) 2013-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "FSEventsDirUpdateImpl.h"
#include <sys/param.h>
#include <vector>
#include <ankerl/unordered_dense.h>
#include <Utility/StringExtras.h>
#include <Utility/Log.h>
#include <Base/dispatch_cpp.h>
#include <Base/StackAllocator.h>
#include <fmt/ranges.h>
#include <span>

namespace nc::utility {

static const CFAbsoluteTime g_FSEventsLatency = 0.05; // 50ms

static std::string GetRealPath(std::string_view _path_in)
{
    StackAllocator alloc;
    const std::pmr::string path_in(_path_in, &alloc);

    const int tfd = open(path_in.c_str(), O_RDONLY | O_CLOEXEC);
    if( tfd == -1 ) {
        Log::Warn("GetRealPath() failed to open '{}'", _path_in);
        return {};
    }
    char path_buf[MAXPATHLEN];
    const int ret = fcntl(tfd, F_GETPATH, path_buf);
    close(tfd);
    if( ret == -1 ) {
        Log::Warn("GetRealPath() failed to F_GETPATH of '{}', errno: {}", _path_in, errno);
        return {};
    }

    std::string path_out(path_buf);
    if( !path_out.empty() && path_out.back() != '/' )
        path_out += '/';

    return path_out;
}

static void StopAndReleaseStream(FSEventStreamRef _stream)
{
    if( _stream == nullptr )
        return;
    FSEventStreamStop(_stream);
    FSEventStreamInvalidate(_stream);
    FSEventStreamRelease(_stream);
}

FSEventsDirUpdateImpl::FSEventsDirUpdateImpl()
{
    const auto attr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0);
    m_EventsQueue = dispatch_queue_create("com.nimblecommander.fsevents-dir-update", attr);
    m_TeardownQueue = dispatch_queue_create("com.nimblecommander.fsevents-dir-update.teardown", attr);
}

static bool IsDirPathOnVolume(std::string_view _path, std::string_view _mount) noexcept
{
    if( _path.empty() || _mount.empty() )
        return false;
    while( _mount.size() > 1 && _mount.back() == '/' )
        _mount.remove_suffix(1);
    if( _mount == "/" )
        return _path.starts_with('/');
    return _path == _mount ||
           (_path.size() > _mount.size() && _path.starts_with(_mount) && _path[_mount.size()] == '/');
}

FSEventsDirUpdateImpl::~FSEventsDirUpdateImpl()
{
    std::vector<std::shared_ptr<WatchData>> watches;
    {
        const auto lock = std::lock_guard{m_Lock};
        watches.reserve(m_Watches.size());
        for( auto &kv : m_Watches ) {
            kv.second->cancelled.store(true, std::memory_order_release);
            {
                const std::lock_guard handlers_lock{kv.second->handlers_mutex};
                for( auto &h : kv.second->handlers )
                    if( h.alive )
                        h.alive->store(false, std::memory_order_release);
                for( auto &h : kv.second->path_handlers )
                    if( h.alive )
                        h.alive->store(false, std::memory_order_release);
                kv.second->handlers.clear();
                kv.second->path_handlers.clear();
            }
            watches.push_back(std::move(kv.second));
        }
        m_Watches.clear();
        m_TicketToPath.clear();
    }
    if( m_TeardownQueue != nullptr ) {
        const auto tear_down = [&watches] {
            for( const auto &watch : watches ) {
                if( watch->stream != nullptr ) {
                    StopAndReleaseStream(watch->stream);
                    watch->stream = nullptr;
                }
            }
        };
        dispatch_sync(m_TeardownQueue, ^{
          tear_down();
        });
#if !OS_OBJECT_USE_OBJC
        dispatch_release(m_TeardownQueue);
#endif
        m_TeardownQueue = nullptr;
    }
    if( m_EventsQueue != nullptr ) {
        dispatch_sync(m_EventsQueue,
                      ^{
                      });
#if !OS_OBJECT_USE_OBJC
        dispatch_release(m_EventsQueue);
#endif
        m_EventsQueue = nullptr;
    }
}

static bool RequiresFullReload(const size_t _num_events, const FSEventStreamEventFlags _event_flags[]) noexcept
{
    constexpr FSEventStreamEventFlags kReloadMask =
        kFSEventStreamEventFlagRootChanged | kFSEventStreamEventFlagMustScanSubDirs |
        kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagUserDropped |
        kFSEventStreamEventFlagEventIdsWrapped;
    for( size_t i = 0; i < _num_events; ++i ) {
        if( (_event_flags[i] & kReloadMask) != 0 )
            return true;
    }
    return false;
}

bool FSEventsDirUpdateImpl::ShouldFire(const std::string_view _watched_path,
                                       const size_t _num_events,
                                       const char *_event_paths[],
                                       const FSEventStreamEventFlags _event_flags[]) noexcept
{
    assert(!_watched_path.empty() && _watched_path.back() == '/');
    const std::string_view watched_no_slash = _watched_path.substr(0, _watched_path.length() - 1);
    constexpr FSEventStreamEventFlags kReloadMask =
        kFSEventStreamEventFlagRootChanged | kFSEventStreamEventFlagMustScanSubDirs |
        kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagUserDropped |
        kFSEventStreamEventFlagEventIdsWrapped;

    for( size_t i = 0; i < _num_events; i++ ) {
        const auto flags = _event_flags[i];
        if( (flags & kReloadMask) != 0 )
            return true;

        if( _event_paths[i] == nullptr )
            continue;
        const auto path = std::string_view{_event_paths[i]};
        if( path.empty() )
            continue;

        if( path.back() == '/' ) {
            if( path == _watched_path )
                return true;
        }
        else {
            if( path == watched_no_slash )
                return true;
        }
    }
    return false;
}

void FSEventsDirUpdateImpl::FSEventsDirUpdateCallback([[maybe_unused]] ConstFSEventStreamRef _stream_ref,
                                                      void *_user_data,
                                                      size_t _num,
                                                      void *_paths,
                                                      const FSEventStreamEventFlags _flags[],
                                                      [[maybe_unused]] const FSEventStreamEventId _ids[])
{
    const auto &watch_ptr = *static_cast<const std::shared_ptr<WatchData> *>(_user_data);
    if( !watch_ptr || watch_ptr->cancelled.load(std::memory_order_acquire) )
        return;

    const char **const paths = reinterpret_cast<const char **>(_paths);
    const std::string_view watched = watch_ptr->path;
    assert(!watched.empty() && watched.back() == '/');
    const bool force_full_reload = RequiresFullReload(_num, _flags);
    const bool dir_itself_changed = force_full_reload || ShouldFire(watched, _num, paths, _flags);

    // Collect ONLY direct children of the watched directory on the background events queue,
    // filtering out deep subtree events (e.g. build/git storms) before ever waking the main thread.
    // When a root change or dropped-event flag is present, deliver an empty changed_names vector so
    // path_handlers perform a full reload instead of missing changes behind a single child event.
    std::vector<std::string> changed_names;
    if( !force_full_reload ) {
        if( _num <= 16 ) {
            for( size_t i = 0; i < _num; ++i ) {
                std::string_view path = paths[i] != nullptr ? std::string_view{paths[i]} : std::string_view{};
                if( !path.starts_with(watched) )
                    continue;
                std::string_view rem = path.substr(watched.size());
                if( !rem.empty() && rem.back() == '/' )
                    rem.remove_suffix(1);
                if( rem.empty() || rem == "." || rem == ".." || rem.contains('/') )
                    continue;
                if( std::ranges::find(changed_names, rem) == changed_names.end() )
                    changed_names.emplace_back(rem);
            }
        }
        else {
            ankerl::unordered_dense::set<std::string_view> seen;
            seen.reserve(std::min<size_t>(_num, 1024));
            for( size_t i = 0; i < _num; ++i ) {
                std::string_view path = paths[i] != nullptr ? std::string_view{paths[i]} : std::string_view{};
                if( !path.starts_with(watched) )
                    continue;
                std::string_view rem = path.substr(watched.size());
                if( !rem.empty() && rem.back() == '/' )
                    rem.remove_suffix(1);
                if( rem.empty() || rem == "." || rem == ".." || rem.contains('/') )
                    continue;
                if( seen.insert(rem).second )
                    changed_names.emplace_back(rem);
            }
        }
    }

    if( !dir_itself_changed && changed_names.empty() )
        return; // Deep subtree events only - zero main-thread wakeups!

    auto shared_watch = watch_ptr;
    dispatch_to_main_queue([shared_watch = std::move(shared_watch), changed_names = std::move(changed_names)] {
        if( shared_watch->cancelled.load(std::memory_order_acquire) )
            return;
        // Snapshot currently registered handlers on the main queue right before invoking them so a
        // ticket removed via RemoveWatchPathWithTicket() never fires stale callbacks afterward,
        // including if handler A unregisters handler B reentrantly during this dispatch.
        std::vector<HandlerEntry> handlers;
        std::vector<PathHandlerEntry> path_handlers;
        {
            const std::lock_guard lock{shared_watch->handlers_mutex};
            handlers = shared_watch->handlers;
            path_handlers = shared_watch->path_handlers;
        }
        for( auto &h : handlers )
            if( h.alive && h.alive->load(std::memory_order_acquire) )
                h.fn();
        for( auto &h : path_handlers )
            if( h.alive && h.alive->load(std::memory_order_acquire) )
                h.fn(changed_names);
    });
}

FSEventStreamRef FSEventsDirUpdateImpl::CreateEventStream(const std::string &path,
                                                          std::shared_ptr<WatchData> watch,
                                                          const FSEventStreamEventId _since_when)
{
    Log::Debug("CreateEventStream called for '{}'", path);
    auto cf_path = base::CFStringCreateWithUTF8StdString(path);
    if( !cf_path ) {
        Log::Warn("CreateEventStream failed to create a CFStringRef for '{}'", path);
        return nullptr;
    }

    CFArrayRef pathsToWatch = CFArrayCreate(nullptr, reinterpret_cast<const void **>(&cf_path), 1, nullptr);
    const auto flags =
        kFSEventStreamCreateFlagNoDefer | kFSEventStreamCreateFlagWatchRoot | kFSEventStreamCreateFlagFileEvents;
    auto *const watch_holder = new std::shared_ptr<WatchData>(std::move(watch));
    auto context = FSEventStreamContext{
        .version = 0,
        .info = watch_holder,
        .retain = nullptr,
        .release = [](const void *info) { delete static_cast<const std::shared_ptr<WatchData> *>(info); },
        .copyDescription = nullptr};
    FSEventStreamRef stream = FSEventStreamCreate(nullptr,
                                                  &FSEventsDirUpdateImpl::FSEventsDirUpdateCallback,
                                                  &context,
                                                  pathsToWatch,
                                                  _since_when,
                                                  g_FSEventsLatency,
                                                  flags);
    if( stream == nullptr ) {
        delete watch_holder;
        Log::Warn("FSEventStreamCreate failed to create a stream for '{}'", path);
    }

    CFRelease(pathsToWatch);
    CFRelease(cf_path);

    return stream;
}

uint64_t FSEventsDirUpdateImpl::AddWatchPathImpl(std::string_view _path,
                                                 const std::function<void(WatchData &, uint64_t)> &_attach)
{
    if( _path.empty() || !_attach )
        return no_ticket;

    Log::Debug("FSEventsDirUpdate::Impl::AddWatchPath called for '{}'", _path);

    const auto dir_path = GetRealPath(_path);
    if( dir_path.empty() ) {
        Log::Debug("Failed to get a real path of '{}'", _path);
        return no_ticket;
    }

    const auto ticket = m_LastTicket++;
    {
        const auto lock = std::lock_guard{m_Lock};
        if( const auto it = m_Watches.find(dir_path); it != m_Watches.end() ) {
            Log::Trace("Using an already existing watcher for '{}'", _path);
            const std::lock_guard handlers_lock{it->second->handlers_mutex};
            _attach(*it->second, ticket);
            m_TicketToPath.emplace(ticket, dir_path);
            return ticket;
        }
    }

    // Create, schedule, and start the FSEvents stream on m_EventsQueue before publishing WatchData
    // into m_Watches so concurrent AddWatchPath() callers never return before kFSEventStreamEventIdSinceNow
    // is anchored, and failed stream starts never leave orphaned tickets.
    bool started = false;
    const auto start_on_events_queue = [&] {
        {
            const auto lock = std::lock_guard{m_Lock};
            if( const auto it = m_Watches.find(dir_path); it != m_Watches.end() ) {
                Log::Trace("Using an already existing watcher for '{}'", _path);
                const std::lock_guard handlers_lock{it->second->handlers_mutex};
                _attach(*it->second, ticket);
                m_TicketToPath.emplace(ticket, dir_path);
                started = true;
                return;
            }
        }

        Log::Trace("Creating a new watcher for '{}'", _path);
        auto new_watch = std::make_shared<WatchData>();
        new_watch->path = dir_path;
        {
            const std::lock_guard handlers_lock{new_watch->handlers_mutex};
            _attach(*new_watch, ticket);
        }

        const FSEventStreamRef stream = CreateEventStream(dir_path, new_watch, kFSEventStreamEventIdSinceNow);
        if( stream == nullptr )
            return;
        FSEventStreamSetDispatchQueue(stream, m_EventsQueue);
        if( !FSEventStreamStart(stream) ) {
            Log::Error("FSEventStreamStart failed to start");
            new_watch->cancelled.store(true, std::memory_order_release);
            StopAndReleaseStream(stream);
            return;
        }
        new_watch->stream = stream;

        std::shared_ptr<WatchData> duplicate_watch;
        {
            const auto lock = std::lock_guard{m_Lock};
            if( const auto it = m_Watches.find(dir_path); it != m_Watches.end() ) {
                duplicate_watch = std::move(new_watch);
                const std::lock_guard handlers_lock{it->second->handlers_mutex};
                _attach(*it->second, ticket);
                m_TicketToPath.emplace(ticket, dir_path);
            }
            else {
                m_Watches.emplace(dir_path, std::move(new_watch));
                m_TicketToPath.emplace(ticket, dir_path);
            }
        }
        if( duplicate_watch ) {
            duplicate_watch->cancelled.store(true, std::memory_order_release);
            if( m_TeardownQueue != nullptr ) {
                auto *const holder = new std::shared_ptr<WatchData>(std::move(duplicate_watch));
                dispatch_async_f(
                    m_TeardownQueue, holder, +[](void *_raw) {
                        const std::unique_ptr<std::shared_ptr<WatchData>> watch{
                            static_cast<std::shared_ptr<WatchData> *>(_raw)};
                        if( (*watch)->stream != nullptr ) {
                            StopAndReleaseStream((*watch)->stream);
                            (*watch)->stream = nullptr;
                        }
                    });
            }
            else {
                StopAndReleaseStream(stream);
                duplicate_watch->stream = nullptr;
            }
        }
        started = true;
    };
    dispatch_sync(m_EventsQueue, ^{
      start_on_events_queue();
    });
    return started ? ticket : no_ticket;
}

uint64_t FSEventsDirUpdateImpl::AddWatchPath(std::string_view _path, std::function<void()> _handler)
{
    if( !_handler )
        return no_ticket;
    return AddWatchPathImpl(_path, [handler = std::move(_handler)](WatchData &_w, uint64_t _ticket) {
        _w.handlers.push_back(
            HandlerEntry{.ticket = _ticket, .alive = std::make_shared<std::atomic<bool>>(true), .fn = handler});
    });
}

uint64_t FSEventsDirUpdateImpl::AddWatchPath(std::string_view _path, EventPathsHandler _handler)
{
    if( !_handler )
        return no_ticket;
    return AddWatchPathImpl(_path, [handler = std::move(_handler)](WatchData &_w, uint64_t _ticket) {
        _w.path_handlers.push_back(
            PathHandlerEntry{.ticket = _ticket, .alive = std::make_shared<std::atomic<bool>>(true), .fn = handler});
    });
}

template <class Container, class Iterator>
static inline void unordered_erase(Container &_c, Iterator _i)
{
    const auto last = std::prev(std::end(_c));
    if( last != _i )
        std::iter_swap(_i, last);
    _c.erase(last);
}

void FSEventsDirUpdateImpl::RemoveWatchPathWithTicket(uint64_t _ticket)
{
    if( _ticket == no_ticket )
        return;

    std::shared_ptr<WatchData> watch_to_stop;
    {
        const auto lock = std::lock_guard{m_Lock};
        const auto path_it = m_TicketToPath.find(_ticket);
        if( path_it == m_TicketToPath.end() )
            return;
        const auto watch_it = m_Watches.find(path_it->second);
        m_TicketToPath.erase(path_it);
        if( watch_it == m_Watches.end() )
            return;

        auto &watch = *watch_it->second;
        bool no_handlers_left = false;
        {
            const std::lock_guard handlers_lock{watch.handlers_mutex};
            bool removed = false;
            for( auto h = watch.handlers.begin(), he = watch.handlers.end(); h != he; ++h ) {
                if( h->ticket == _ticket ) {
                    if( h->alive )
                        h->alive->store(false, std::memory_order_release);
                    unordered_erase(watch.handlers, h);
                    removed = true;
                    break;
                }
            }
            if( !removed ) {
                for( auto h = watch.path_handlers.begin(), he = watch.path_handlers.end(); h != he; ++h ) {
                    if( h->ticket == _ticket ) {
                        if( h->alive )
                            h->alive->store(false, std::memory_order_release);
                        unordered_erase(watch.path_handlers, h);
                        break;
                    }
                }
            }
            no_handlers_left = watch.handlers.empty() && watch.path_handlers.empty();
        }
        if( no_handlers_left ) {
            watch.cancelled.store(true, std::memory_order_release);
            watch_to_stop = std::move(watch_it->second);
            m_Watches.erase(watch_it);
        }
    }
    if( watch_to_stop && m_TeardownQueue != nullptr ) {
        auto *const holder = new std::shared_ptr<WatchData>(std::move(watch_to_stop));
        dispatch_async_f(
            m_TeardownQueue, holder, +[](void *_raw) {
                const std::unique_ptr<std::shared_ptr<WatchData>> watch{
                    static_cast<std::shared_ptr<WatchData> *>(_raw)};
                if( (*watch)->stream != nullptr ) {
                    StopAndReleaseStream((*watch)->stream);
                    (*watch)->stream = nullptr;
                }
            });
    }
}

void FSEventsDirUpdateImpl::OnVolumeDidUnmount(const std::string &_on_path)
{
    dispatch_assert_main_queue();

    std::vector<HandlerEntry> handlers;
    std::vector<PathHandlerEntry> path_handlers;
    {
        const auto lock = std::lock_guard{m_Lock};
        for( auto &i : m_Watches ) {
            if( !IsDirPathOnVolume(i.second->path, _on_path) )
                continue;
            const std::lock_guard handlers_lock{i.second->handlers_mutex};
            for( const auto &h : i.second->handlers )
                handlers.emplace_back(h);
            for( const auto &h : i.second->path_handlers )
                path_handlers.emplace_back(h);
        }
    }

    for( const auto &h : handlers )
        if( h.alive && h.alive->load(std::memory_order_acquire) )
            h.fn();
    const std::vector<std::string> no_names;
    for( const auto &h : path_handlers )
        if( h.alive && h.alive->load(std::memory_order_acquire) )
            h.fn(no_names);
}

} // namespace nc::utility
