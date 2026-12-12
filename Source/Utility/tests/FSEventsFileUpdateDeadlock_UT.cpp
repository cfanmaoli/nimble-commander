// Copyright (C) 2026 The Das Commander contributors. Subject to GNU General Public License version 3.
#include "FSEventsFileUpdateImpl.h"
#include "UnitTests_main.h"
#include <CoreFoundation/CoreFoundation.h>
#include <atomic>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <fmt/format.h>
#include <functional>
#include <thread>

namespace FSEventsFileUpdateDeadlockTests {

using nc::utility::FSEventsFileUpdateImpl;
using namespace std::chrono_literals;
using Clock = std::chrono::steady_clock;

static bool PumpMainQueueUntil(std::chrono::nanoseconds _timeout, const std::function<bool()> &_done)
{
    const auto deadline = Clock::now() + _timeout;
    while( !_done() ) {
        if( Clock::now() > deadline )
            return false;
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.001, false);
    }
    return true;
}

// The Viewer opens files on a background queue, and each open adds a watch for its file. Adding a new
// path off the main queue waits for the main queue, which takes the watcher's lock to deliver events
// and scanner results. The watcher used to wait while holding that lock, so both sides hung.
TEST_CASE("nc::utility::FSEventsFileUpdateImpl AddWatchPath off the main queue doesn't deadlock with the main queue")
{
    FSEventsFileUpdateImpl file_update;
    const auto main_path = "/some_nonexistent_file_main!!!.txt";
    const auto main_token = file_update.AddWatchPath(main_path, [] {});
    REQUIRE(main_token != FSEventsFileUpdateImpl::empty_token);

    // A deadlock can't be failed gracefully: end the test run with a message instead of hanging.
    std::atomic_bool finished = false;
    std::thread watchdog([&] {
        const auto deadline = Clock::now() + 10s;
        while( !finished && Clock::now() < deadline )
            std::this_thread::sleep_for(10ms);
        if( !finished ) {
            fmt::println(stderr,
                         "FSEventsFileUpdateImpl deadlocked: AddWatchPath waited for the main queue under its lock");
            std::_Exit(EXIT_FAILURE);
        }
    });

    std::atomic_bool entering = false;
    std::atomic_bool added = false;
    std::atomic<uint64_t> background_token = FSEventsFileUpdateImpl::empty_token;
    std::thread background([&] {
        entering = true;
        // A new path: registering it needs the main queue, which isn't serviced until below.
        background_token = file_update.AddWatchPath("/some_nonexistent_file_background!!!.txt", [] {});
        added = true;
    });
    while( !entering )
        std::this_thread::yield();
    // From here the background thread needs microseconds to start waiting for the main queue; it can't
    // signal that it's waiting, so allow ample time before taking the lock on the main thread, as
    // delivering events or scanner results does.
    std::this_thread::sleep_for(100ms);
    CHECK(!added);
    const auto second_main_token = file_update.AddWatchPath(main_path, [] {});
    file_update.RemoveWatchPathWithToken(second_main_token);
    const bool background_done = PumpMainQueueUntil(5s, [&] { return added.load(); });
    background.join();
    finished = true;
    watchdog.join();
    CHECK(background_done);
    CHECK(background_token != FSEventsFileUpdateImpl::empty_token);
    file_update.RemoveWatchPathWithToken(background_token);
    file_update.RemoveWatchPathWithToken(main_token);
}

} // namespace FSEventsFileUpdateDeadlockTests
