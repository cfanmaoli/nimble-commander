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
        m_TokenToPath.clear();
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
        ctx->me = nullptr;
    }
    ctx.reset();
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
            m_TokenToPath.emplace(token, _path);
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
        uint64_t watch_id = 0;
        {
            const auto lock = std::lock_guard{m_Lock};
            if( const auto existing = m_Watches.find(_path); existing != m_Watches.end() ) {
                existing->second.handlers.emplace(token, std::move(entry));
                m_TokenToPath.emplace(token, _path);
                added = true;
                return;
            }
            watch_id = m_NextWatchId++;
        }
        const auto stream = CreateEventStream(_path, watch_id);
        if( stream == nullptr )
            return;
        Watch watch;
        watch.stream = stream;
        watch.watch_id = watch_id;
        watch.canonical_path = std::move(canonical_path);
        watch.handlers.emplace(token, std::move(entry));
        watch.stat = snapshot;
        watch.snapshot_time = base::machtime();

        const auto lock = std::lock_guard{m_Lock};
        const auto was_empty = m_Watches.empty();
        m_Watches.emplace(_path, std::move(watch));
        m_TokenToPath.emplace(token, _path);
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
        if( const auto tok_it = m_TokenToPath.find(_token); tok_it != m_TokenToPath.end() ) {
            const auto watch_it = m_Watches.find(tok_it->second);
            m_TokenToPath.erase(tok_it);
            if( watch_it != m_Watches.end() ) {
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
                }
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
                    m_TokenToPath.erase(tok);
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

FSEventStreamRef FSEventsFileUpdateImpl::CreateEventStream(const std::filesystem::path &_path, uint64_t _watch_id) const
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
    auto *const stream_ctx = new StreamCallbackContext{.async_context = m_WeakAsyncContext, .watch_id = _watch_id};
    auto context = FSEventStreamContext{
        .version = 0,
        .info = stream_ctx,
        .retain = nullptr,
        .release = [](const void *info) { delete static_cast<const StreamCallbackContext *>(info); },
        .copyDescription = nullptr};

    FSEventStreamRef stream = FSEventStreamCreate(nullptr,
                                                  &FSEventsFileUpdateImpl::CallbackFFI,
                                                  &context,
                                                  paths_to_watch.get(),
                                                  kFSEventStreamEventIdSinceNow,
                                                  m_FSEventsLatency,
                                                  flags);
    if( stream == nullptr ) {
        delete stream_ctx;
        Log::Warn("Failed to create a stream for {}", _path);
        return nullptr;
    }
    FSEventStreamSetDispatchQueue(stream, m_EventsQueue);
    if( !FSEventStreamStart(stream) ) {
        Log::Warn("Failed to start a stream for {}", _path);
        FSEventStreamInvalidate(stream);
        FSEventStreamRelease(stream);
        return nullptr;
    }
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

bool FSEventsFileUpdateImpl::MatchesWatchStream(uint64_t _expected_watch_id,
                                                uint64_t _actual_watch_id,
                                                ConstFSEventStreamRef _expected_stream,
                                                ConstFSEventStreamRef _actual_stream) noexcept
{
    return _expected_watch_id != 0 && _expected_watch_id == _actual_watch_id && _expected_stream != nullptr &&
           _expected_stream == _actual_stream;
}

FSEventsFileUpdateImpl::WatchUpdateDecision FSEventsFileUpdateImpl::EvaluateWatchUpdate(uint64_t _expected_watch_id,
                                                                                        uint64_t _actual_watch_id,
                                                                                        uint64_t _event_gen,
                                                                                        uint64_t _last_applied_gen,
                                                                                        uint64_t _last_notified_gen,
                                                                                        bool _stat_changed,
                                                                                        bool _always_notify) noexcept
{
    if( _expected_watch_id == 0 || _expected_watch_id != _actual_watch_id )
        return {};
    const bool advance_snapshot = _event_gen > _last_applied_gen;
    const bool notify = (_always_notify || _stat_changed) && _event_gen > _last_notified_gen;
    return {.advance_snapshot = advance_snapshot, .notify = notify};
}

void FSEventsFileUpdateImpl::Callback(ConstFSEventStreamRef _stream_ref,
                                      uint64_t _watch_id,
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

    // Snapshot matching watched paths and generation numbers under m_Lock on m_EventsQueue, then perform blocking
    // stat() calls on the global concurrent queue so a hung volume never stalls AddWatchPath().
    std::vector<WatchSnapshot> matched_watches;
    {
        const auto lock = std::lock_guard{m_Lock};
        matched_watches.reserve(paths.size());
        for( const auto path : paths ) {
            const auto watches_it = m_Watches.find(path);
            if( watches_it != m_Watches.end() &&
                MatchesWatchStream(_watch_id, watches_it->second.watch_id, _stream_ref, watches_it->second.stream) ) {
                auto &watch = watches_it->second;
                matched_watches.push_back(WatchSnapshot{
                    .path = watches_it->first,
                    .watch_id = watch.watch_id,
                    .event_gen = watch.next_event_gen++,
                });
            }
        }
    }
    if( matched_watches.empty() )
        return;

    dispatch_to_background([matched_watches = std::move(matched_watches), context = m_WeakAsyncContext] mutable {
        std::vector<std::optional<struct stat>> fresh_stats;
        fresh_stats.reserve(matched_watches.size());
        for( const auto &target : matched_watches )
            fresh_stats.emplace_back(GetStat(target.path));

        // Apply event completions on the same serial main queue as poll completions so snapshot/notification
        // selection and handler delivery stay strictly serialized.
        dispatch_to_main_queue([targets = std::move(matched_watches), stats = std::move(fresh_stats), context] {
            if( const auto instance = context.lock(); instance && instance->TryEnterMain() ) {
                const auto leave = at_scope_end([&instance] { instance->LeaveMain(); });
                instance->me->ApplyWatchStats(targets, stats, true, false);
            }
        });
    });
}

void FSEventsFileUpdateImpl::CallbackFFI(ConstFSEventStreamRef _stream_ref,
                                         void *_user_data,
                                         size_t _num,
                                         void *_paths,
                                         const FSEventStreamEventFlags _flags[],
                                         const FSEventStreamEventId _ids[])
{
    const auto *const stream_ctx = static_cast<const StreamCallbackContext *>(_user_data);
    if( const auto ctx = stream_ctx->async_context.lock(); ctx && ctx->TryEnterBg() ) {
        const auto leave = at_scope_end([&ctx] { ctx->LeaveBg(); });
        ctx->me->Callback(_stream_ref, stream_ctx->watch_id, _num, _paths, _flags, _ids);
    }
}

void FSEventsFileUpdateImpl::ScheduleScannerKickstart()
{
    // no dispatch_assert_main_queue here - can be scheduled from any thread
    m_KickstartIsOnline = true;
    // schedule the next scanner execution after g_ScanInterval
    dispatch_after(m_ScanInterval, m_KickstartQueue, [context = m_WeakAsyncContext] {
        if( const auto instance = context.lock(); instance && instance->TryEnterBg() ) {
            const auto leave = at_scope_end([&instance] { instance->LeaveBg(); });
            instance->me->KickstartBackgroundScanner();
        }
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

    std::vector<WatchSnapshot> targets;
    targets.reserve(m_Watches.size());
    const auto now = base::machtime();
    for( auto &[path, watch] : m_Watches ) {
        // check that the last snapshot is stale enough to bother
        if( watch.snapshot_time + m_StaleInterval < now ) {
            targets.push_back(WatchSnapshot{
                .path = path,
                .watch_id = watch.watch_id,
                .event_gen = watch.next_event_gen++,
            });
        }
    }

    if( targets.empty() ) {
        ScheduleScannerKickstart();
        return;
    }

    dispatch_to_background([targets = std::move(targets), context = m_WeakAsyncContext] mutable {
        BackgroundScanner(std::move(targets), context);
    });
}

std::vector<FSEventsFileUpdateImpl::HandlerEntry>
FSEventsFileUpdateImpl::CollectWatchUpdates(const std::vector<WatchSnapshot> &_targets,
                                            const std::vector<std::optional<struct stat>> &_stats,
                                            bool _always_notify,
                                            bool _reschedule_scanner)
{
    std::vector<HandlerEntry> to_call;
    const auto lock = std::lock_guard{m_Lock};
    if( _reschedule_scanner ) {
        if( m_Watches.empty() )
            m_KickstartIsOnline = false;
        else
            ScheduleScannerKickstart();
    }

    assert(_targets.size() == _stats.size());
    const auto now = base::machtime();
    for( size_t i = 0; i != _targets.size(); ++i ) {
        const auto &target = _targets[i];
        const auto it = m_Watches.find(target.path);
        if( it == m_Watches.end() || it->second.watch_id != target.watch_id )
            continue; // removed or replaced

        auto &watch = it->second;
        const bool stat_changed = DidChange(watch.stat, _stats[i]);
        const auto decision = EvaluateWatchUpdate(target.watch_id,
                                                  watch.watch_id,
                                                  target.event_gen,
                                                  watch.last_applied_gen,
                                                  watch.last_notified_gen,
                                                  stat_changed,
                                                  _always_notify);
        if( decision.advance_snapshot ) {
            watch.last_applied_gen = target.event_gen;
            watch.stat = _stats[i];
            watch.snapshot_time = now;
        }
        if( decision.notify ) {
            watch.last_notified_gen = target.event_gen;
            Log::Debug("Callback fired for {}", target.path);
            for( const auto &[_, entry] : watch.handlers ) {
                if( entry.alive && entry.alive->load(std::memory_order_acquire) && entry.fn )
                    to_call.push_back(entry);
            }
        }
    }
    return to_call;
}

void FSEventsFileUpdateImpl::ApplyWatchStats(const std::vector<WatchSnapshot> &_targets,
                                             const std::vector<std::optional<struct stat>> &_stats,
                                             bool _always_notify,
                                             bool _reschedule_scanner)
{
    dispatch_assert_main_queue();
    const auto to_call = CollectWatchUpdates(_targets, _stats, _always_notify, _reschedule_scanner);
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

void FSEventsFileUpdateImpl::BackgroundScanner(std::vector<WatchSnapshot> _targets,
                                               std::weak_ptr<AsyncContext> _context) noexcept
{
    dispatch_assert_background_queue();
    Log::Trace("FSEventsFileUpdateImpl background file scan");

    std::vector<std::optional<struct stat>> stats;
    stats.reserve(_targets.size());
    for( const auto &target : _targets )
        stats.emplace_back(GetStat(target.path));

    std::vector<HandlerEntry> to_call;
    if( const auto instance = _context.lock(); instance && instance->TryEnterBg() ) {
        const auto leave = at_scope_end([&instance] { instance->LeaveBg(); });
        to_call = instance->me->CollectWatchUpdates(_targets, stats, false, true);
    }

    if( !to_call.empty() ) {
        dispatch_to_main_queue([to_call = std::move(to_call), _context] {
            if( const auto instance = _context.lock(); instance && instance->TryEnterMain() ) {
                const auto leave = at_scope_end([&instance] { instance->LeaveMain(); });
                for( const auto &entry : to_call ) {
                    if( entry.alive && entry.alive->load(std::memory_order_acquire) && entry.fn )
                        entry.fn();
                }
            }
        });
    }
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
