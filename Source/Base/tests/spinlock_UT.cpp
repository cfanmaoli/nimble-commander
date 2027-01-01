// Copyright (C) 2018-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "spinlock.h"
#include "UnitTests_main.h"
#include <array>
#include <string>
#include <thread>
#include <atomic>

#define PREFIX "spinlock "

TEST_CASE(PREFIX "non-contested passage")
{
    bool flag = false;
    nc::spinlock lock;
    {
        const auto guard = std::lock_guard{lock};
        flag = true;
    }
    CHECK(flag == true);
}

TEST_CASE(PREFIX "contested passage")
{
    constexpr int num_threads = 8;
    constexpr int increments_per_thread = 10000;

    nc::spinlock lock;
    int counter = 0;

    const auto worker = [&]() {
        for( int i = 0; i < increments_per_thread; ++i ) {
            const auto guard = std::lock_guard{lock};
            ++counter;
        }
    };

    std::array<std::thread, num_threads> threads;
    for( int i = 0; i < num_threads; ++i ) {
        threads[i] = std::thread(worker);
    }

    for( auto &t : threads ) {
        t.join();
    }

    CHECK(counter == num_threads * increments_per_thread);
}

TEST_CASE(PREFIX "try_lock() takes only a free lock")
{
    static_assert(sizeof(nc::spinlock) == 4);
    static_assert(!std::is_copy_constructible_v<nc::spinlock>);
    static_assert(!std::is_copy_assignable_v<nc::spinlock>);
    static_assert(std::is_trivially_destructible_v<nc::spinlock>);

    nc::spinlock lock;
    REQUIRE(lock.try_lock());
    CHECK(!lock.try_lock());
    lock.unlock();
    CHECK(lock.try_lock());
    lock.unlock();
}

#undef PREFIX
