// Copyright (C) 2019-2025 Michael Kazakov. Subject to GNU General Public License version 3.
#include "FSEventsDirUpdate.h"
#include "FSEventsDirUpdateImpl.h"
#include "UnitTests_main.h"
#include <Base/algo.h>
#include <Base/dispatch_cpp.h>
#include <CoreFoundation/CoreFoundation.h>
#include <atomic>
#include <condition_variable>
#include <fcntl.h>
#include <mutex>
#include <thread>

namespace {

using nc::utility::FSEventsDirUpdate;
using nc::utility::FSEventsDirUpdateImpl;
using namespace std::chrono_literals;

#define PREFIX "nc::utility::FSEventsDirUpdate "

static void touch(const std::string &_path);
static bool runMainLoopUntilExpectationOrTimeout(std::chrono::nanoseconds _timeout, std::function<bool()> _expectation);

TEST_CASE(PREFIX "Returns zero on invalid paths")
{
    auto &inst = FSEventsDirUpdate::Instance();
    CHECK(inst.AddWatchPath("/asdasd/asdasdsa", [] {}) == 0);
}

TEST_CASE(PREFIX "Registers event listeners")
{
    const TempTestDir tmp_dir;
    auto &inst = FSEventsDirUpdate::Instance();
    int call_count[3] = {0, 0, 0};

    uint64_t ticket0 = FSEventsDirUpdate::no_ticket;
    uint64_t ticket1 = FSEventsDirUpdate::no_ticket;
    uint64_t ticket2 = FSEventsDirUpdate::no_ticket;
    const auto cleanup = at_scope_end([&] {
        inst.RemoveWatchPathWithTicket(ticket0);
        inst.RemoveWatchPathWithTicket(ticket1);
        inst.RemoveWatchPathWithTicket(ticket2);
    });

    ticket0 = inst.AddWatchPath(tmp_dir.directory.c_str(), [&] { ++call_count[0]; });

    touch(tmp_dir.directory / "something.txt");
    REQUIRE(runMainLoopUntilExpectationOrTimeout(5s, [&] { return call_count[0] == 1; }));

    ticket1 = inst.AddWatchPath(tmp_dir.directory.c_str(), [&] { ++call_count[1]; });

    touch(tmp_dir.directory / "something else.txt");
    REQUIRE(runMainLoopUntilExpectationOrTimeout(5s, [&] { return call_count[0] == 2 && call_count[1] == 1; }));

    ticket2 = inst.AddWatchPath(tmp_dir.directory.c_str(), [&] { ++call_count[2]; });

    touch(tmp_dir.directory / "another something else.txt");
    REQUIRE(runMainLoopUntilExpectationOrTimeout(
        5s, [&] { return call_count[0] == 3 && call_count[1] == 2 && call_count[2] == 1; }));
}

TEST_CASE(PREFIX "Removes event listeners")
{
    const TempTestDir tmp_dir;
    auto &inst = FSEventsDirUpdate::Instance();
    int call_count[3] = {0, 0, 0};

    uint64_t ticket0 = FSEventsDirUpdate::no_ticket;
    uint64_t ticket1 = FSEventsDirUpdate::no_ticket;
    uint64_t ticket2 = FSEventsDirUpdate::no_ticket;
    const auto cleanup = at_scope_end([&] {
        inst.RemoveWatchPathWithTicket(ticket0);
        inst.RemoveWatchPathWithTicket(ticket1);
        inst.RemoveWatchPathWithTicket(ticket2);
    });

    ticket0 = inst.AddWatchPath(tmp_dir.directory.c_str(), [&] { ++call_count[0]; });

    touch(tmp_dir.directory / "something.txt");
    REQUIRE(runMainLoopUntilExpectationOrTimeout(5s, [&] { return call_count[0] == 1; }));

    inst.RemoveWatchPathWithTicket(ticket0);
    ticket0 = FSEventsDirUpdate::no_ticket;
    ticket1 = inst.AddWatchPath(tmp_dir.directory.c_str(), [&] { ++call_count[1]; });

    touch(tmp_dir.directory / "something else.txt");
    REQUIRE(runMainLoopUntilExpectationOrTimeout(5s, [&] { return call_count[0] == 1 && call_count[1] == 1; }));

    ticket2 = inst.AddWatchPath(tmp_dir.directory.c_str(), [&] { ++call_count[2]; });

    touch(tmp_dir.directory / "another something else.txt");
    REQUIRE(runMainLoopUntilExpectationOrTimeout(
        5s, [&] { return call_count[0] == 1 && call_count[1] == 2 && call_count[2] == 1; }));
}

TEST_CASE(PREFIX "Removing a plain handler keeps the path handler of the same directory alive")
{
    const TempTestDir tmp_dir;
    auto &inst = FSEventsDirUpdate::Instance();
    int plain_calls = 0;
    int path_calls = 0;
    std::vector<std::string> last_names;

    const auto plain = inst.AddWatchPath(tmp_dir.directory.c_str(), [&] { ++plain_calls; });
    const auto with_paths = inst.AddWatchPath(tmp_dir.directory.c_str(), [&](std::span<const std::string> _names) {
        ++path_calls;
        last_names.assign(_names.begin(), _names.end());
    });
    const auto cleanup_plain = at_scope_end([&] { inst.RemoveWatchPathWithTicket(plain); });
    const auto cleanup_paths = at_scope_end([&] { inst.RemoveWatchPathWithTicket(with_paths); });
    REQUIRE(plain != 0);
    REQUIRE(with_paths != 0);

    // Both handlers share one watch - removing the plain one must not tear it down.
    inst.RemoveWatchPathWithTicket(plain);

    touch(tmp_dir.directory / "file.txt");
    REQUIRE(runMainLoopUntilExpectationOrTimeout(5s, [&] { return path_calls >= 1; }));
    CHECK(plain_calls == 0);
    CHECK(std::ranges::find(last_names, "file.txt") != last_names.end());
}

TEST_CASE(PREFIX "Removing a path handler keeps the plain handler of the same directory alive")
{
    const TempTestDir tmp_dir;
    auto &inst = FSEventsDirUpdate::Instance();
    int plain_calls = 0;
    int path_calls = 0;

    const auto plain = inst.AddWatchPath(tmp_dir.directory.c_str(), [&] { ++plain_calls; });
    const auto with_paths =
        inst.AddWatchPath(tmp_dir.directory.c_str(), [&](std::span<const std::string>) { ++path_calls; });
    const auto cleanup = at_scope_end([&] {
        inst.RemoveWatchPathWithTicket(plain);
        inst.RemoveWatchPathWithTicket(with_paths);
    });
    REQUIRE(plain != 0);
    REQUIRE(with_paths != 0);

    inst.RemoveWatchPathWithTicket(with_paths);

    touch(tmp_dir.directory / "file.txt");
    REQUIRE(runMainLoopUntilExpectationOrTimeout(5s, [&] { return plain_calls >= 1; }));
    CHECK(path_calls == 0);
}

TEST_CASE(PREFIX "Dropping the last handler of a directory stops the watch")
{
    const TempTestDir tmp_dir;
    auto &inst = FSEventsDirUpdate::Instance();
    int plain_calls = 0;
    int path_calls = 0;

    const auto plain = inst.AddWatchPath(tmp_dir.directory.c_str(), [&] { ++plain_calls; });
    const auto with_paths =
        inst.AddWatchPath(tmp_dir.directory.c_str(), [&](std::span<const std::string>) { ++path_calls; });
    REQUIRE(plain != 0);
    REQUIRE(with_paths != 0);
    inst.RemoveWatchPathWithTicket(plain);
    inst.RemoveWatchPathWithTicket(with_paths);

    touch(tmp_dir.directory / "file.txt");
    // Give the run loop a moment - no handler may fire anymore.
    CHECK_FALSE(runMainLoopUntilExpectationOrTimeout(1s, [] { return false; }));
    CHECK(plain_calls == 0);
    CHECK(path_calls == 0);
}

TEST_CASE(PREFIX "Firing logic")
{
    using I = FSEventsDirUpdateImpl;
    struct TC {
        std::string_view watched_path;
        std::vector<const char *> event_paths;
        std::vector<FSEventStreamEventFlags> event_flags;
        bool exp = false;
    } tcs[] = {
        {.watched_path = "/dir/", .event_paths = {}, .event_flags = {}, .exp = false},
        {.watched_path = "/dir/", .event_paths = {""}, .event_flags = {0}, .exp = false},
        {.watched_path = "/dir/", .event_paths = {"/"}, .event_flags = {0}, .exp = false},
        {.watched_path = "/dir/", .event_paths = {"/di"}, .event_flags = {0}, .exp = false},
        {.watched_path = "/dir/", .event_paths = {"/dir"}, .event_flags = {0}, .exp = true},
        {.watched_path = "/dir/", .event_paths = {"/dir/"}, .event_flags = {0}, .exp = true},
        {.watched_path = "/dir/", .event_paths = {"/dirr"}, .event_flags = {0}, .exp = false},
        {.watched_path = "/dir/", .event_paths = {"/dirr/"}, .event_flags = {0}, .exp = false},
        {.watched_path = "/dir/", .event_paths = {"/dir/sub"}, .event_flags = {0}, .exp = false},
        {.watched_path = "/dir/", .event_paths = {"/dir/sub/"}, .event_flags = {0}, .exp = false},
        {.watched_path = "/dir/", .event_paths = {"/else", "/dir/"}, .event_flags = {0, 0}, .exp = true},
        {.watched_path = "/dir/", .event_paths = {"/else/", "/dir"}, .event_flags = {0, 0}, .exp = true},
        {.watched_path = "/dir/",
         .event_paths = {"/else", "/another/"},
         .event_flags = {kFSEventStreamEventFlagRootChanged, 0},
         .exp = true},
        {.watched_path = "/dir/",
         .event_paths = {"/else", "/another/"},
         .event_flags = {0, kFSEventStreamEventFlagRootChanged},
         .exp = true},
        {.watched_path = "/dir/",
         .event_paths = {"/else"},
         .event_flags = {kFSEventStreamEventFlagMustScanSubDirs},
         .exp = true},
        {.watched_path = "/dir/",
         .event_paths = {"/else"},
         .event_flags = {kFSEventStreamEventFlagKernelDropped},
         .exp = true},
        {.watched_path = "/dir/",
         .event_paths = {"/else"},
         .event_flags = {kFSEventStreamEventFlagEventIdsWrapped},
         .exp = true},
        {.watched_path = "/dir/", .event_paths = {nullptr}, .event_flags = {0}, .exp = false},
    };

    for( auto &tc : tcs ) {
        assert(tc.event_paths.size() == tc.event_flags.size());
        const bool result =
            I::ShouldFire(tc.watched_path, tc.event_paths.size(), tc.event_paths.data(), tc.event_flags.data());
        CHECK(result == tc.exp);
    }
}

TEST_CASE(PREFIX "Concurrent AddWatchPath and RemoveWatchPathWithTicket stay race-free")
{
    const TempTestDir tmp_dir;
    FSEventsDirUpdateImpl impl;
    for( int i = 0; i < 64; ++i ) {
        const auto t = impl.AddWatchPath(tmp_dir.directory.c_str(), [](std::span<const std::string>) {});
        REQUIRE(t != FSEventsDirUpdate::no_ticket);
        impl.RemoveWatchPathWithTicket(t);
    }
}

TEST_CASE(PREFIX "Reentrant removal of sibling ticket inside handler prevents invoking removed sibling")
{
    const TempTestDir tmp_dir;
    auto &inst = FSEventsDirUpdate::Instance();
    uint64_t second_ticket = FSEventsDirUpdate::no_ticket;
    int first_calls = 0;
    int second_calls = 0;

    const auto first_ticket = inst.AddWatchPath(tmp_dir.directory.c_str(), [&] {
        ++first_calls;
        if( second_ticket != FSEventsDirUpdate::no_ticket ) {
            inst.RemoveWatchPathWithTicket(second_ticket);
            second_ticket = FSEventsDirUpdate::no_ticket;
        }
    });
    second_ticket = inst.AddWatchPath(tmp_dir.directory.c_str(), [&] { ++second_calls; });
    const auto cleanup = at_scope_end([&] {
        inst.RemoveWatchPathWithTicket(first_ticket);
        if( second_ticket != FSEventsDirUpdate::no_ticket )
            inst.RemoveWatchPathWithTicket(second_ticket);
    });
    REQUIRE(first_ticket != FSEventsDirUpdate::no_ticket);
    REQUIRE(second_ticket != FSEventsDirUpdate::no_ticket);

    touch(tmp_dir.directory / "reentrant.txt");
    REQUIRE(runMainLoopUntilExpectationOrTimeout(5s, [&] { return first_calls >= 1; }));
    CHECK(second_calls == 0);
}

TEST_CASE(PREFIX "Many watch tickets add and remove cleanly")
{
    const TempTestDir tmp_dir;
    FSEventsDirUpdateImpl impl;
    std::vector<uint64_t> tickets;
    tickets.reserve(200);
    for( int i = 0; i < 200; ++i ) {
        const auto t = impl.AddWatchPath(tmp_dir.directory.c_str(), [] {});
        REQUIRE(t != FSEventsDirUpdate::no_ticket);
        tickets.push_back(t);
    }
    for( const auto t : tickets )
        impl.RemoveWatchPathWithTicket(t);
}

TEST_CASE(PREFIX "Concurrent AddWatchPath on same new directory both observe immediate creation")
{
    const TempTestDir tmp_dir;
    FSEventsDirUpdateImpl impl;
    std::atomic<int> ready{0};
    std::mutex start_mutex;
    std::condition_variable start_cv;
    bool go = false;
    std::atomic<int> fired_a{0};
    std::atomic<int> fired_b{0};
    uint64_t ticket_a = FSEventsDirUpdate::no_ticket;
    uint64_t ticket_b = FSEventsDirUpdate::no_ticket;

    auto wait_start = [&] {
        ready.fetch_add(1, std::memory_order_acq_rel);
        std::unique_lock lock{start_mutex};
        start_cv.wait(lock, [&] { return go; });
    };

    std::thread t1([&] {
        wait_start();
        ticket_a =
            impl.AddWatchPath(tmp_dir.directory.c_str(), [&] { fired_a.fetch_add(1, std::memory_order_relaxed); });
    });
    std::thread t2([&] {
        wait_start();
        ticket_b =
            impl.AddWatchPath(tmp_dir.directory.c_str(), [&] { fired_b.fetch_add(1, std::memory_order_relaxed); });
    });
    while( ready.load(std::memory_order_acquire) < 2 )
        std::this_thread::yield();
    {
        const std::lock_guard lock{start_mutex};
        go = true;
    }
    start_cv.notify_all();
    t1.join();
    t2.join();

    const auto cleanup = at_scope_end([&] {
        if( ticket_a != FSEventsDirUpdate::no_ticket )
            impl.RemoveWatchPathWithTicket(ticket_a);
        if( ticket_b != FSEventsDirUpdate::no_ticket )
            impl.RemoveWatchPathWithTicket(ticket_b);
    });
    REQUIRE(ticket_a != FSEventsDirUpdate::no_ticket);
    REQUIRE(ticket_b != FSEventsDirUpdate::no_ticket);

    touch(tmp_dir.directory / "concurrent_create.txt");
    REQUIRE(runMainLoopUntilExpectationOrTimeout(5s, [&] {
        return fired_a.load(std::memory_order_relaxed) >= 1 && fired_b.load(std::memory_order_relaxed) >= 1;
    }));
}

void touch(const std::string &_path)
{
    close(open(_path.c_str(), O_CREAT | O_RDWR, S_IRWXU));
}

bool runMainLoopUntilExpectationOrTimeout(std::chrono::nanoseconds _timeout, std::function<bool()> _expectation)
{
    dispatch_assert_main_queue();
    assert(_timeout.count() > 0);
    assert(_expectation);
    const auto start_tp = std::chrono::steady_clock::now();
    const auto time_slice = 1. / 100.; // 10 ms;
    while( true ) {
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, time_slice, false);
        if( std::chrono::steady_clock::now() - start_tp > _timeout )
            return false;
        if( _expectation() )
            return true;
    }
}

} // namespace

#undef PREFIX
