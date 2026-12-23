// Copyright (C) 2021-2025 Michael Kazakov. Subject to GNU General Public License version 3.
#include "FSEventsFileUpdateImpl.h"
#include <Base/CFPtr.h>
#include <Base/algo.h>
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
    const auto attr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0);
    m_EventsQueue = dispatch_queue_create("FSEventsFileUpdateImpl.Events", attr);
    m_KickstartQueue = dispatch_queue_create("FSEventsFileUpdateImpl", attr);

    Log::Trace("FSEventsFileUpdateImpl created");
}

FSEventsFileUpdateImpl::~FSEventsFileUpdateImpl()
{
    std::vector<FSEventStreamRef> streams_to_delete;
    {
        const auto lock = std::lock_guard{m_Lock};
        streams_to_delete.reserve(m_Watches.size());
        for( auto &[_, watch] : m_Watches ) {
            for( auto &[__, handler] : watch.handlers )
                if( handler.alive )
                    handler.alive->store(false, std::memory_order_release);
            if( watch.stream != nullptr ) {
                streams_to_delete.push_back(watch.stream);
                watch.stream = nullptr;
            }
        }
        m_Watches.clear();
    }
    // Invalidate the async context and drain both background queues (plus any in-flight main-queue
    // callback if destroyed off-main) before releasing them.
    auto ctx = m_AsyncContext;
    if( ctx ) {
        const std::lock_guard lock{ctx->gate_mutex};
        ctx->alive = false;
    }
    m_AsyncContext.reset();
    if( m_KickstartQueue != nullptr ) {
        dispatch_sync(m_KickstartQueue,
                      ^{
                      });
    }
    if( m_EventsQueue != nullptr ) {
        dispatch_sync(m_EventsQueue, ^{
          for( const FSEventStreamRef stream : streams_to_delete )
              DeleteEventStream(stream);
        });
    }
    if( ctx ) {
        const bool on_main = dispatch_is_main_queue();
        std::unique_lock lock{ctx->gate_mutex};
        ctx->gate_cv.wait(lock, [&] { return ctx->active_bg == 0 && (on_main || ctx->active_main == 0); });
    }
    Log::Trace("FSEventsFileUpdateImpl destroyed");
    if( m_EventsQueue != nullptr ) {
        dispatch_release(m_EventsQueue);
        m_EventsQueue = nullptr;
    }
    if( m_KickstartQueue != nullptr ) {
        dispatch_release(m_KickstartQueue);
        m_KickstartQueue = nullptr;
    }
}

uint64_t FSEventsFileUpdateImpl::AddWatchPath(const std::filesystem::path &_path, std::function<void()> _handler)
{
    assert(_handler);
    uint64_t token = empty_token;
    auto entry = HandlerEntry{.alive = std::make_shared<std::atomic_bool>(true), .fn = std::move(_handler)};
    {
        const auto lock = std::lock_guard{m_Lock};
        token = m_NextTicket++;
        Log::Debug("Adding for path: {}, token: {}", _path, token);
        if( const auto existing = m_Watches.find(_path); existing != m_Watches.end() ) {
            auto &watch = existing->second;
            assert(watch.handlers.contains(token) == false);
            watch.handlers.emplace(token, std::move(entry));
            return token;
        }
    }

    // Do initial stat and path canonicalization outside m_Lock and off any main-queue sync hop.
    const auto snapshot = GetStat(_path);
    std::error_code canon_ec;
    const auto canonical = std::filesystem::weakly_canonical(_path, canon_ec);
    std::string canonical_path = canon_ec ? _path.native() : canonical.native();

    // Create and start the FSEvents stream synchronously on the dedicated serial m_EventsQueue so
    // background callers never block on the main queue and kFSEventStreamEventIdSinceNow is anchored
    // before AddWatchPath returns.
    bool added = false;
    const auto add_on_events_queue = [&] {
        {
            const auto lock = std::lock_guard{m_Lock};
            if( const auto existing = m_Watches.find(_path); existing != m_Watches.end() ) {
                existing->second.handlers.emplace(token, std::move(entry));
                added = true;
                return;
            }
        }
        const auto stream = CreateEventStream(_path);
        if( stream == nullptr )
            return;
        Watch watch;
        watch.stream = stream;
        watch.canonical_path = std::move(canonical_path);
        watch.handlers.emplace(token, std::move(entry));
        watch.stat = snapshot;
        watch.snapshot_time = base::machtime();

        const auto lock = std::lock_guard{m_Lock};
        const auto was_empty = m_Watches.empty();
        m_Watches.emplace(_path, std::move(watch));
        added = true;
        if( was_empty && !m_KickstartIsOnline )
            ScheduleScannerKickstart();
    };
    dispatch_sync(m_EventsQueue, ^{
      add_on_events_queue();
    });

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
            if( const auto h_it = watch.handlers.find(_token); h_it != watch.handlers.end() ) {
                Log::Debug("Removing a watch for token {} - {}", _token, watch_it->first);
                if( h_it->second.alive )
                    h_it->second.alive->store(false, std::memory_order_release);
                watch.handlers.erase(h_it);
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
    if( stream_to_delete != nullptr && m_EventsQueue != nullptr ) {
        dispatch_async(m_EventsQueue, ^{
          DeleteEventStream(stream_to_delete);
        });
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
                for( const auto &[tok, entry] : it->second.handlers ) {
                    if( entry.alive )
                        entry.alive->store(false, std::memory_order_release);
                    m_UnmountedTokens.insert(tok);
                }
                it = m_Watches.erase(it);
            }
            else {
                ++it;
            }
        }
    }
    if( streams_to_delete.empty() || m_EventsQueue == nullptr )
        return;

    auto *const heap_streams = new std::vector<FSEventStreamRef>(std::move(streams_to_delete));
    dispatch_async_f(
        m_EventsQueue, heap_streams, +[](void *_ctx) {
            const std::unique_ptr<std::vector<FSEventStreamRef>> streams{
                static_cast<std::vector<FSEventStreamRef> *>(_ctx)};
            for( FSEventStreamRef stream : *streams )
                DeleteEventStream(stream);
        });
}

FSEventStreamRef FSEventsFileUpdateImpl::CreateEventStream(const std::filesystem::path &_path) const
{
    dispatch_assert_queue(m_EventsQueue);
    auto cf_path = base::CFPtr<CFStringRef>::adopt(base::CFStringCreateWithUTF8StdString(_path.native()));
    if( !cf_path )
        return nullptr;

    const auto paths_to_watch =
        base::CFPtr<CFArrayRef>::adopt(CFArrayCreate(nullptr, reinterpret_cast<const void **>(&cf_path), 1, nullptr));
    if( !paths_to_watch )
        return nullptr;

    const auto flags = kFSEventStreamCreateFlagNoDefer | kFSEventStreamCreateFlagFileEvents;
    auto *const weak_holder = new std::weak_ptr<AsyncContext>(m_WeakAsyncContext);
    auto context = FSEventStreamContext{
        .version = 0,
        .info = weak_holder,
        .retain = nullptr,
        .release = [](const void *info) { delete static_cast<const std::weak_ptr<AsyncContext> *>(info); },
        .copyDescription = nullptr};

    FSEventStreamRef stream = FSEventStreamCreate(nullptr,
                                                  &FSEventsFileUpdateImpl::CallbackFFI,
                                                  &context,
                                                  paths_to_watch.get(),
                                                  kFSEventStreamEventIdSinceNow,
                                                  m_FSEventsLatency,
                                                  flags);
    if( stream == nullptr ) {
        delete weak_holder;
        Log::Warn("Failed to create a stream for {}", _path);
        return nullptr;
    }
    FSEventStreamSetDispatchQueue(stream, m_EventsQueue);
    FSEventStreamStart(stream);
    Log::Debug("Started a stream for {}", _path);
    return stream;
}

void FSEventsFileUpdateImpl::DeleteEventStream(FSEventStreamRef _stream)
{
    assert(_stream != nullptr);
    FSEventStreamStop(_stream);
    FSEventStreamInvalidate(_stream);
    FSEventStreamRelease(_stream);
}

void FSEventsFileUpdateImpl::Callback([[maybe_unused]] ConstFSEventStreamRef _stream_ref,
                                      size_t _num,
                                      void *_paths,
                                      [[maybe_unused]] const FSEventStreamEventFlags _flags[],
                                      [[maybe_unused]] const FSEventStreamEventId _ids[])
{
    dispatch_assert_background_queue();
    // remove any adjacent duplicates if any. we don't care about flags and ids.
    auto cpaths = reinterpret_cast<const char **>(_paths);
    std::vector<std::string_view> paths(cpaths, cpaths + _num);
    paths.erase(std::ranges::unique(paths).begin(), paths.end());

    // Snapshot matching watched paths under m_Lock on m_EventsQueue, then perform blocking stat()
    // calls on the global concurrent queue so a hung volume never stalls AddWatchPath().
    std::vector<std::filesystem::path> matched_paths;
    {
        const auto lock = std::lock_guard{m_Lock};
        matched_paths.reserve(paths.size());
        for( const auto path : paths ) {
            const auto watches_it = m_Watches.find(path);
            if( watches_it != m_Watches.end() )
                matched_paths.push_back(watches_it->first);
        }
    }
    if( matched_paths.empty() )
        return;

    dispatch_to_background([matched_paths = std::move(matched_paths), context = m_WeakAsyncContext] mutable {
        std::vector<std::optional<struct stat>> fresh_stats;
        fresh_stats.reserve(matched_paths.size());
        for( const auto &p : matched_paths )
            fresh_stats.emplace_back(GetStat(p));

        const auto ctx = context.lock();
        if( !ctx || !ctx->TryEnterBg() )
            return;
        std::vector<HandlerEntry> to_call;
        {
            const auto leave = at_scope_end([&ctx] { ctx->LeaveBg(); });
            const auto lock = std::lock_guard{ctx->me->m_Lock};
            const auto now = base::machtime();
            for( size_t i = 0; i < matched_paths.size(); ++i ) {
                Log::Debug("Callback fired for {}", matched_paths[i]);
                const auto watches_it = ctx->me->m_Watches.find(matched_paths[i]);
                if( watches_it != ctx->me->m_Watches.end() ) {
                    watches_it->second.stat = fresh_stats[i];
                    watches_it->second.snapshot_time = now;
                    for( const auto &[_, entry] : watches_it->second.handlers ) {
                        if( entry.alive && entry.alive->load(std::memory_order_acquire) && entry.fn )
                            to_call.push_back(entry);
                    }
                }
            }
        }
        if( !to_call.empty() ) {
            dispatch_to_main_queue([to_call = std::move(to_call)] {
                for( const auto &entry : to_call ) {
                    if( entry.alive && entry.alive->load(std::memory_order_acquire) && entry.fn )
                        entry.fn();
                }
            });
        }
    });
}

void FSEventsFileUpdateImpl::CallbackFFI(ConstFSEventStreamRef _stream_ref,
                                         void *_user_data,
                                         size_t _num,
                                         void *_paths,
                                         const FSEventStreamEventFlags _flags[],
                                         const FSEventStreamEventId _ids[])
{
    const auto &weak_ctx = *static_cast<const std::weak_ptr<AsyncContext> *>(_user_data);
    if( const auto ctx = weak_ctx.lock() )
        ctx->me->Callback(_stream_ref, _num, _paths, _flags, _ids);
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
    std::vector<HandlerEntry> to_call;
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
                for( const auto &[_, entry] : it->second.handlers ) {
                    if( entry.alive && entry.alive->load(std::memory_order_acquire) && entry.fn )
                        to_call.push_back(entry);
                }
            }
        }
    }
    for( const auto &entry : to_call ) {
        if( entry.alive && entry.alive->load(std::memory_order_acquire) && entry.fn )
            entry.fn();
    }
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
        if( const auto instance = _context.lock(); instance && instance->TryEnterMain() ) {
            const auto leave = at_scope_end([&instance] { instance->LeaveMain(); });
            instance->me->AcceptScannedStats(paths, stats);
        }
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
