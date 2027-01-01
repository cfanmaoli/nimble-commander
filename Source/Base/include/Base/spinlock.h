// Copyright (C) 2016-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once

#include <atomic>
#include <mutex>
#include <os/lock.h>

namespace nc {

class spinlock
{
    os_unfair_lock m_Lock = OS_UNFAIR_LOCK_INIT;

public:
    constexpr spinlock() noexcept = default;
    spinlock(const spinlock &) = delete;
    spinlock &operator=(const spinlock &) = delete;

    void lock() noexcept;
    // Takes the lock if it is free; never waits. True if it was taken.
    bool try_lock() noexcept;
    void unlock() noexcept;
};

static_assert(sizeof(spinlock) == 4);

template <typename _Lock, typename _Callable>
auto call_locked(_Lock &_lock, _Callable _callable)
{
    const std::lock_guard<_Lock> guard(_lock);
    return _callable();
}

} // namespace nc
