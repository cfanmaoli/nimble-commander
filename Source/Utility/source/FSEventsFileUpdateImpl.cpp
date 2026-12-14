// Copyright (C) 2021-2025 Michael Kazakov. Subject to GNU General Public License version 3.
#include "FSEventsFileUpdateImpl.h"
#include <Base/CFPtr.h>
#include <Base/dispatch_cpp.h>
#include <Base/mach_time.h>
#include <Utility/Log.h>
#include <Utility/StringExtras.h>
#include <algorithm>
#include <fmt/std.h>
#include <iostream>

namespace nc::utility {

static std::optional<struct stat> GetStat(const std::filesystem::path &_path) noexcept;

static bool IsPathOnVolume(std::string_view _path, std::string_view _volume_path) noexcept
{
    if( _path.empty() || _volume_path.empty() )
        return false;
    while( _volume_path.size() > 1 && _volume_path.back() == '/' )
        _volume_path.remove_suffix(1);
    if( _volume_path == "/" )
        return _path.starts_with('/');
    return _path == _volume_path ||
           (_path.size() > _volume_path.size() && _path.starts_with(_volume_path) && _path[_volume_path.size()] == '/');
}

size_t FSEventsFileUpdateImpl::PathHash::operator()(const std::filesystem::path &_path) const noexcept
{
    return ankerl::unordered_dense::hash<std::string_view>{}(_path.native());
}

size_t FSEventsFileUpdateImpl::PathHash::operator()(const std::string_view &_path) const noexcept
{
    return ankerl::unordered_dense::hash<std::string_view>{}(_path);
}

bool FSEventsFileUpdateImpl::PathEqual::operator()(const std::filesystem::path &_lhs,
                                                   const std::filesystem::path &_rhs) const noexcept
{
    return _lhs.native() == _rhs.native();
}

bool FSEventsFileUpdateImpl::PathEqual::operator()(std::string_view _lhs,
                                                   const std::filesystem::path &_rhs) const noexcept
{
    return _lhs == _rhs.native();
}

FSEventsFileUpdateImpl::FSEventsFileUpdateImpl()
{
    m_AsyncContext = std::make_shared<AsyncContext>();
    m_AsyncContext->me = this;
    m_WeakAsyncContext = m_AsyncContext;
    m_KickstartQueue = dispatch_queue_create("FSEventsFileUpdateImpl", DISPATCH_QUEUE_SERIAL);

    Log::Trace("FSEventsFileUpdateImpl created");
}

FSEventsFileUpdateImpl::~FSEventsFileUpdateImpl()
{
    dispatch_assert_main_queue();
    // Invalidate the async context and drain any in-flight kickstart block on m_KickstartQueue
    // before tearing down m_Watches / m_Lock to eliminate destructor UAF.
    m_AsyncContext.reset();
    if( m_KickstartQueue != nullptr ) {
        dispatch_sync(m_KickstartQueue,
                      ^{
                      });
    }
    for( const auto &watch : m_Watches ) {
        DeleteEventStream(watch.second.stream);
    }
    Log::Trace("FSEventsFileUpdateImpl destroyed");
    if( m_KickstartQueue != nullptr ) {
        dispatch_release(m_KickstartQueue);
        m_KickstartQueue = nullptr;
    }
}

uint64_t FSEventsFileUpdateImpl::AddWatchPath(const std::filesystem::path &_path, std::function<void()> _handler)
{
    assert(_handler);
    uint64_t token = empty_token;
    {
        const auto lock = std::lock_guard{m_Lock};
        token = m_NextTicket++;
        Log::Debug("Adding for path: {}, token: {}", _path, token);
        if( const auto existing = m_Watches.find(_path); existing != m_Watches.end() ) {
            auto &watch = existing->second;
            assert(watch.handlers.contains(token) == false);
            watch.handlers.emplace(token, std::move(_handler));
            return token;
        }
    }

    // New watches are published on the main queue, which also delivers this object's events: an event
    // can't arrive between starting the stream and publishing its watch, and only one stream starts per
    // path. Waiting for the main queue while holding m_Lock deadlocked, since the main queue takes it.
    // A caller on another queue takes the file's first snapshot itself beforehand, so a slow volume
    // doesn't block the main queue; the background scanner catches a change made before the stream starts.
    const bool on_main_queue = dispatch_is_main_queue();
    const auto snapshot = on_main_queue ? std::nullopt : GetStat(_path); // sync I/O off main thread
    std::string bg_canonical_path;
    if( !on_main_queue ) {
        std::error_code canon_ec;
        const auto canonical = std::filesystem::weakly_canonical(_path, canon_ec);
        bg_canonical_path = canon_ec ? _path.native() : canonical.native();
    }
    bool added = false;
    const auto add_watch = [&] {
        {
            const auto lock = std::lock_guard{m_Lock};
            if( const auto existing = m_Watches.find(_path); existing != m_Watches.end() ) {
                existing->second.handlers.emplace(token, std::move(_handler));
                added = true;
                return;
            }
        }
        const auto stream = CreateEventStream(_path);
        if( stream == nullptr )
            return;
        std::string canonical_path;
        if( on_main_queue ) {
            std::error_code canon_ec;
            const auto canonical = std::filesystem::weakly_canonical(_path, canon_ec);
            canonical_path = canon_ec ? _path.native() : canonical.native();
        }
        else {
            canonical_path = std::move(bg_canonical_path);
        }
        Watch watch;
        watch.stream = stream;
        watch.canonical_path = std::move(canonical_path);
        watch.handlers.emplace(token, std::move(_handler));
        watch.stat = on_main_queue ? GetStat(_path) : snapshot; // sync I/O here :(
        watch.snapshot_time = base::machtime();

        const auto lock = std::lock_guard{m_Lock};
        const auto was_empty = m_Watches.empty();
        m_Watches.emplace(_path, std::move(watch));
        added = true;
        if( was_empty && !m_KickstartIsOnline )
            ScheduleScannerKickstart();
    };
    if( on_main_queue )
        add_watch();
    else
        dispatch_sync(dispatch_get_main_queue(), add_watch);

    return added ? token : empty_token;
}

void FSEventsFileUpdateImpl::RemoveWatchPathWithToken(uint64_t _token)
{
    FSEventStreamRef stream_to_delete = nullptr;
    bool found = false;
    {
        const auto lock = std::lock_guard{m_Lock};
        for( auto watch_it = m_Watches.begin(), watch_end = m_Watches.end(); watch_it != watch_end; ++watch_it ) {
            auto &watch = watch_it->second;
            if( watch.handlers.contains(_token) ) {
                Log::Debug("Removing a watch for token {} - {}", _token, watch_it->first);
                watch.handlers.erase(_token);
                if( watch.handlers.empty() ) {
                    stream_to_delete = watch.stream;
                    m_Watches.erase(watch_it);
                }
                found = true;
                break;
            }
        }
        if( !found && m_UnmountedTokens.erase(_token) != 0 )
            return;
    }
    if( !found ) {
        Log::Warn("Unable to remove a watch for stray token: {}", _token);
        return;
    }
    if( stream_to_delete != nullptr ) {
        if( dispatch_is_main_queue() )
            DeleteEventStream(stream_to_delete);
        else
            dispatch_sync(dispatch_get_main_queue(), [stream_to_delete] { DeleteEventStream(stream_to_delete); });
    }
}

void FSEventsFileUpdateImpl::OnVolumeWillUnmount(const std::string &_on_path)
{
    if( _on_path.empty() )
        return;

    std::vector<FSEventStreamRef> streams_to_delete;
    {
        const auto lock = std::lock_guard{m_Lock};
        for( auto it = m_Watches.begin(); it != m_Watches.end(); ) {
            if( IsPathOnVolume(it->first.native(), _on_path) || IsPathOnVolume(it->second.canonical_path, _on_path) ) {
                if( it->second.stream != nullptr )
                    streams_to_delete.push_back(it->second.stream);
                for( const auto &[tok, _] : it->second.handlers )
                    m_UnmountedTokens.insert(tok);
                it = m_Watches.erase(it);
            }
            else {
                ++it;
            }
        }
    }
    if( streams_to_delete.empty() )
        return;

    const auto tear_down = [&streams_to_delete] {
        for( FSEventStreamRef stream : streams_to_delete )
            DeleteEventStream(stream);
    };
    if( dispatch_is_main_queue() )
        tear_down();
    else
        dispatch_sync(dispatch_get_main_queue(), tear_down);
}

FSEventStreamRef FSEventsFileUpdateImpl::CreateEventStream(const std::filesystem::path &_path) const
{
    auto cf_path = base::CFPtr<CFStringRef>::adopt(base::CFStringCreateWithUTF8StdString(_path.native()));
    if( !cf_path )
        return nullptr;

    const auto paths_to_watch =
        base::CFPtr<CFArrayRef>::adopt(CFArrayCreate(nullptr, reinterpret_cast<const void **>(&cf_path), 1, nullptr));
    if( !paths_to_watch )
        return nullptr;

    const auto flags = kFSEventStreamCreateFlagNoDefer | kFSEventStreamCreateFlagFileEvents;
    auto context = FSEventStreamContext{.version = 0,
                                        .info = const_cast<void *>(reinterpret_cast<const void *>(this)),
                                        .retain = nullptr,
                                        .release = nullptr,
                                        .copyDescription = nullptr};

    FSEventStreamRef stream = nullptr;
    const auto create_schedule_and_run = [&] {
        stream = FSEventStreamCreate(nullptr,
                                     &FSEventsFileUpdateImpl::CallbackFFI,
                                     &context,
                                     paths_to_watch.get(),
                                     kFSEventStreamEventIdSinceNow,
                                     m_FSEventsLatency,
                                     flags);
        if( stream == nullptr ) {
            Log::Warn("Failed to create a stream for {}", _path);
            return;
        }
        FSEventStreamSetDispatchQueue(stream, dispatch_get_main_queue());
        FSEventStreamStart(stream);

        Log::Debug("Started a stream for {}", _path);
    };

    if( dispatch_is_main_queue() )
        create_schedule_and_run();
    else
        dispatch_sync(dispatch_get_main_queue(), create_schedule_and_run);

    return stream;
}

void FSEventsFileUpdateImpl::DeleteEventStream(FSEventStreamRef _stream)
{
    assert(_stream != nullptr);
    dispatch_assert_main_queue();
    FSEventStreamStop(_stream);
    // The file watcher's callback uses |this| as its user data, so the stream must be fully
    // invalidated before the owning object or its watch entry can be destroyed. Invalidate on the
    // main queue here: a background invalidate left a window for a queued callback to outlive it.
    FSEventStreamInvalidate(_stream);
    FSEventStreamRelease(_stream);
}

void FSEventsFileUpdateImpl::Callback([[maybe_unused]] ConstFSEventStreamRef _stream_ref,
                                      size_t _num,
                                      void *_paths,
                                      [[maybe_unused]] const FSEventStreamEventFlags _flags[],
                                      [[maybe_unused]] const FSEventStreamEventId _ids[])
{
    // remove any adjacent duplicates if any. we don't care about flags and ids.
    auto cpaths = reinterpret_cast<const char **>(_paths);
    std::vector<std::string_view> paths(cpaths, cpaths + _num);
    paths.erase(std::ranges::unique(paths).begin(), paths.end());

    std::vector<std::function<void()>> to_call;
    {
        const auto lock = std::lock_guard{m_Lock};
        const auto now = base::machtime();
        for( const auto path : paths ) {
            Log::Debug("Callback fired for {}", path);
            const auto watches_it = m_Watches.find(path);
            if( watches_it != m_Watches.end() ) {
                watches_it->second.stat = GetStat(watches_it->first); // sync I/O :`(
                watches_it->second.snapshot_time = now;
                for( const auto &handler : watches_it->second.handlers ) {
                    if( handler.second )
                        to_call.push_back(handler.second);
                }
            }
        }
    }
    for( const auto &handler : to_call )
        handler();
}

void FSEventsFileUpdateImpl::CallbackFFI(ConstFSEventStreamRef _stream_ref,
                                         void *_user_data,
                                         size_t _num,
                                         void *_paths,
                                         const FSEventStreamEventFlags _flags[],
                                         const FSEventStreamEventId _ids[])
{
    FSEventsFileUpdateImpl *me = static_cast<FSEventsFileUpdateImpl *>(_user_data);
    me->Callback(_stream_ref, _num, _paths, _flags, _ids);
}

void FSEventsFileUpdateImpl::ScheduleScannerKickstart()
{
    // no dispatch_assert_main_queue here - can be scheduled from any thread
    m_KickstartIsOnline = true;
    // schedule the next scanner execution after g_ScanInterval
    dispatch_after(m_ScanInterval, m_KickstartQueue, [context = m_WeakAsyncContext] {
        if( const auto instance = context.lock() )
            instance->me->KickstartBackgroundScanner();
    });
}

void FSEventsFileUpdateImpl::KickstartBackgroundScanner()
{
    dispatch_assert_background_queue();

    const auto lock = std::lock_guard{m_Lock};

    if( m_Watches.empty() ) {
        m_KickstartIsOnline = false;
        return;
    }

    std::vector<std::filesystem::path> paths;
    paths.reserve(m_Watches.size());
    const auto now = base::machtime();
    for( const auto &watch : m_Watches ) {
        // check that the last snapshot is stale enough to bother
        if( watch.second.snapshot_time + m_StaleInterval < now ) {
            paths.emplace_back(watch.first);
        }
    }

    dispatch_to_background([paths = std::move(paths), context = m_WeakAsyncContext] mutable {
        BackgroundScanner(std::move(paths), context);
    });
}

void FSEventsFileUpdateImpl::AcceptScannedStats(const std::vector<std::filesystem::path> &_paths,
                                                const std::vector<std::optional<struct stat>> &_stats)
{
    dispatch_assert_main_queue();
    std::vector<std::function<void()>> to_call;
    {
        const auto lock = std::lock_guard{m_Lock};
        ScheduleScannerKickstart();

        assert(_paths.size() == _stats.size());
        const auto now = base::machtime();
        for( size_t i = 0; i != _paths.size(); ++i ) {
            const auto it = m_Watches.find(_paths[i]);
            if( it == m_Watches.end() )
                continue; // _paths[i] was removed in the meantime

            const auto changed = DidChange(it->second.stat, _stats[i]);
            it->second.stat = _stats[i];
            it->second.snapshot_time = now;

            if( changed ) {
                Log::Debug("Callback fired for {}", _paths[i]);
                for( const auto &handler : it->second.handlers ) {
                    if( handler.second )
                        to_call.push_back(handler.second);
                }
            }
        }
    }
    for( const auto &handler : to_call )
        handler();
}

bool FSEventsFileUpdateImpl::DidChange(const std::optional<struct stat> &_was,
                                       const std::optional<struct stat> &_now) noexcept
{
    if( _was == std::nullopt && _now != std::nullopt )
        return true;
    if( _was != std::nullopt && _now == std::nullopt )
        return true;
    if( _was == std::nullopt && _now == std::nullopt )
        return false;

    if( _was->st_size != _now->st_size )
        return true;
    if( _was->st_mtimespec.tv_sec != _now->st_mtimespec.tv_sec ||
        _was->st_mtimespec.tv_nsec != _now->st_mtimespec.tv_nsec )
        return true;
    if( _was->st_ctimespec.tv_sec != _now->st_ctimespec.tv_sec ||
        _was->st_ctimespec.tv_nsec != _now->st_ctimespec.tv_nsec )
        return true;
    if( _was->st_ino != _now->st_ino || _was->st_dev != _now->st_dev )
        return true;

    return false;
}

void FSEventsFileUpdateImpl::BackgroundScanner(std::vector<std::filesystem::path> _paths,
                                               std::weak_ptr<AsyncContext> _context) noexcept

{
    dispatch_assert_background_queue();
    Log::Trace("FSEventsFileUpdateImpl background file scan");

    std::vector<std::optional<struct stat>> stats;
    stats.reserve(_paths.size());
    for( const auto &path : _paths )
        stats.emplace_back(GetStat(path));

    dispatch_to_main_queue([paths = std::move(_paths), stats = std::move(stats), _context] {
        if( const auto instance = _context.lock() )
            instance->me->AcceptScannedStats(paths, stats);
    });
}

std::optional<struct stat> GetStat(const std::filesystem::path &_path) noexcept
{
    struct stat st;
    const int rc = stat(_path.c_str(), &st);
    if( rc == 0 )
        return st;
    else
        return std::nullopt;
}

} // namespace nc::utility
