// Copyright (C) 2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#pragma once

#if !__has_feature(objc_arc)
#error "RequestTimeoutManager.h requires Objective-C++ ARC"
#endif

#include <chrono>
#include <cstdint>
#include <dispatch/dispatch.h>
#include <functional>
#include <memory>
#include <mutex>
#include <utility>
#include <vector>

namespace nc::vfsicon::detail {

// Single lightweight periodic timeout sweep shared across in-flight thumbnail/icon requests.
// Replaces per-request 15-20s dispatch_after timers (which retained requests and contexts long
// after 5ms completions). The underlying dispatch timer stays suspended whenever no entries are
// registered, so idle overhead is zero.
class RequestTimeoutManager
{
public:
    explicit RequestTimeoutManager(std::chrono::milliseconds _sweep_interval = std::chrono::milliseconds{1000})
        : m_State(std::make_shared<State>(_sweep_interval))
    {
        m_Queue = dispatch_queue_create("nc.vfsicon.timeout-sweep", DISPATCH_QUEUE_SERIAL);
        m_Timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, m_Queue);
        m_State->timer = m_Timer;
        std::weak_ptr<State> weak_state = m_State;
        dispatch_source_set_event_handler(m_Timer, ^{
          if( const auto state = weak_state.lock() )
              Sweep(*state);
        });
    }

    ~RequestTimeoutManager()
    {
        std::vector<Entry> dropped;
        {
            const std::lock_guard lock{m_State->lock};
            m_State->shutting_down = true;
            dropped.swap(m_State->entries);
            dispatch_source_cancel(m_Timer);
            if( !m_State->timer_running ) {
                dispatch_resume(m_Timer);
                m_State->timer_running = true;
            }
            m_State->timer = nullptr;
        }
        // Destroy dropped callbacks outside m_State->lock.
        dropped.clear();
    }

    RequestTimeoutManager(const RequestTimeoutManager &) = delete;
    RequestTimeoutManager &operator=(const RequestTimeoutManager &) = delete;

    static RequestTimeoutManager &Shared()
    {
        [[clang::no_destroy]] static RequestTimeoutManager instance;
        return instance;
    }

    [[nodiscard]] uint64_t Register(std::chrono::milliseconds _timeout, std::function<void()> _on_timeout)
    {
        const auto deadline = std::chrono::steady_clock::now() + _timeout;
        const std::lock_guard lock{m_State->lock};
        if( m_State->shutting_down )
            return 0;
        const uint64_t token = ++m_State->next_token;
        m_State->entries.push_back(Entry{
            .token = token,
            .deadline = deadline,
            .on_timeout = std::move(_on_timeout),
        });
        if( !m_State->timer_running && m_State->timer != nullptr ) {
            const uint64_t interval_ns =
                static_cast<uint64_t>(std::max<int64_t>(m_State->sweep_interval.count(), 1)) * NSEC_PER_MSEC;
            const uint64_t leeway_ns = std::min<uint64_t>(interval_ns / 4, 250 * NSEC_PER_MSEC);
            dispatch_source_set_timer(m_State->timer,
                                      dispatch_time(DISPATCH_TIME_NOW, static_cast<int64_t>(interval_ns)),
                                      interval_ns,
                                      leeway_ns);
            dispatch_resume(m_State->timer);
            m_State->timer_running = true;
        }
        return token;
    }

    void Unregister(uint64_t _token) noexcept
    {
        if( _token == 0 )
            return;
        Entry removed;
        {
            const std::lock_guard lock{m_State->lock};
            for( size_t i = 0; i != m_State->entries.size(); ++i ) {
                if( m_State->entries[i].token == _token ) {
                    removed = std::move(m_State->entries[i]);
                    if( i + 1 != m_State->entries.size() )
                        m_State->entries[i] = std::move(m_State->entries.back());
                    m_State->entries.pop_back();
                    break;
                }
            }
            if( m_State->entries.empty() && m_State->timer_running && !m_State->shutting_down &&
                m_State->timer != nullptr ) {
                dispatch_suspend(m_State->timer);
                m_State->timer_running = false;
            }
        }
        // `removed` (and any captured request/closures) is destroyed here outside m_State->lock.
    }

    [[nodiscard]] size_t ActiveCount() const noexcept
    {
        const std::lock_guard lock{m_State->lock};
        return m_State->entries.size();
    }

private:
    struct Entry {
        uint64_t token = 0;
        std::chrono::steady_clock::time_point deadline;
        std::function<void()> on_timeout;
    };

    struct State {
        explicit State(std::chrono::milliseconds _interval) : sweep_interval(_interval) {}
        mutable std::mutex lock;
        std::vector<Entry> entries;
        uint64_t next_token = 0;
        std::chrono::milliseconds sweep_interval;
        dispatch_source_t timer = nullptr;
        bool timer_running = false;
        bool shutting_down = false;
    };

    static void Sweep(State &_state)
    {
        const auto now = std::chrono::steady_clock::now();
        std::vector<Entry> expired;
        {
            const std::lock_guard lock{_state.lock};
            if( _state.shutting_down )
                return;
            size_t i = 0;
            while( i < _state.entries.size() ) {
                if( now >= _state.entries[i].deadline ) {
                    expired.emplace_back(std::move(_state.entries[i]));
                    if( i + 1 != _state.entries.size() )
                        _state.entries[i] = std::move(_state.entries.back());
                    _state.entries.pop_back();
                }
                else {
                    ++i;
                }
            }
            if( _state.entries.empty() && _state.timer_running && _state.timer != nullptr ) {
                dispatch_suspend(_state.timer);
                _state.timer_running = false;
            }
        }
        for( auto &entry : expired ) {
            if( entry.on_timeout )
                entry.on_timeout();
        }
    }

    std::shared_ptr<State> m_State;
    dispatch_queue_t m_Queue = nullptr;
    dispatch_source_t m_Timer = nullptr;
};

} // namespace nc::vfsicon::detail
