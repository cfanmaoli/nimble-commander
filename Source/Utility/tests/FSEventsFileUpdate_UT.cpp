// Copyright (C) 2021-2025 Michael Kazakov. Subject to GNU General Public License version 3.
#include "FSEventsFileUpdateImpl.h"
#include "UnitTests_main.h"
#include <CoreFoundation/CoreFoundation.h>
#include <Base/mach_time.h>
#include <fcntl.h>
#include <chrono>
#include <thread>

namespace {

using nc::utility::FSEventsFileUpdateImpl;
using namespace std::chrono_literals;

#define PREFIX "nc::utility::FSEventsFileUpdateImpl "

static bool run_until_timeout_or_predicate(std::chrono::nanoseconds _timeout,
                                           std::chrono::nanoseconds _slice,
                                           std::function<bool()> _done);

TEST_CASE(PREFIX "Constructible/destructible")
{
    const FSEventsFileUpdateImpl file_update;
}

TEST_CASE(PREFIX "AddWatchPath to a nonexistent path")
{
    FSEventsFileUpdateImpl file_update;
    auto path = "/some_nonexistent_file!!!.txt";
    const auto token1 = file_update.AddWatchPath(path, [] {});
    REQUIRE(token1 != FSEventsFileUpdateImpl::empty_token);

    const auto token2 = file_update.AddWatchPath(path, [] {});
    REQUIRE(token2 != FSEventsFileUpdateImpl::empty_token);
    REQUIRE(token1 != token2);
}

TEST_CASE(PREFIX "RemoveWatchPathWithToken")
{
    FSEventsFileUpdateImpl file_update;
    auto path = "/some_nonexistent_file!!!.txt";
    const auto token1 = file_update.AddWatchPath(path, [] {});
    const auto token2 = file_update.AddWatchPath(path, [] {});
    SECTION("")
    {
        file_update.RemoveWatchPathWithToken(token1);
        file_update.RemoveWatchPathWithToken(token2);
    }
    SECTION("")
    {
        file_update.RemoveWatchPathWithToken(token2);
        file_update.RemoveWatchPathWithToken(token1);
    }
}

TEST_CASE(PREFIX "Notify from file events")
{
    const TempTestDir tmp_dir;
    FSEventsFileUpdateImpl file_update;
    bool fired = false;
    const auto callback = [&] { fired = true; };
    SECTION("File created")
    {
        const auto path = tmp_dir.directory / "file_0.txt";
        file_update.AddWatchPath(path, callback);
        close(open(path.c_str(), O_CREAT | O_RDWR, S_IRWXU));
    }
    SECTION("File deleted")
    {
        const auto path = tmp_dir.directory / "file_1.txt";
        close(open(path.c_str(), O_CREAT | O_RDWR, S_IRWXU));
        file_update.AddWatchPath(path, callback);
        unlink(path.c_str());
    }
    SECTION("File renamed")
    {
        const auto path = tmp_dir.directory / "file_2.txt";
        close(open(path.c_str(), O_CREAT | O_RDWR, S_IRWXU));
        file_update.AddWatchPath(path, callback);
        std::filesystem::rename(path, tmp_dir.directory / "new_filename.txt");
    }
    SECTION("Existing file contents changed")
    {
        const auto path = tmp_dir.directory / "file_3.txt";
        const int file = open(path.c_str(), O_CREAT | O_RDWR, S_IRWXU);
        file_update.AddWatchPath(path, callback);
        write(file, "hello", 5);
        close(file);
    }
    SECTION("Existing file contents changed, existing content")
    {
        const auto path = tmp_dir.directory / "file_4.txt";
        const int file = open(path.c_str(), O_CREAT | O_RDWR, S_IRWXU);
        write(file, "hello", 5);
        file_update.AddWatchPath(path, callback);
        write(file, "hello", 5);
        close(file);
    }
    SECTION("Existing file contents changed, O_SHLOCK")
    {
        const auto path = tmp_dir.directory / "file_5.txt";
        const int file = open(path.c_str(), O_CREAT | O_RDWR | O_SHLOCK, S_IRWXU);
        file_update.AddWatchPath(path, callback);
        write(file, "hello", 5);
        close(file);
    }
    SECTION("Existing file contents changed, O_EXLOCK")
    {
        const auto path = tmp_dir.directory / "file_6.txt";
        const int file = open(path.c_str(), O_CREAT | O_RDWR | O_EXLOCK, S_IRWXU);
        file_update.AddWatchPath(path, callback);
        write(file, "hello", 5);
        close(file);
    }
    //    SECTION("Existing file handle closed")
    //    {
    //        // THIS IS NOT CAUGHT
    //        const auto path = tmp_dir.directory / "file_7.txt";
    //        int file = open(path.c_str(), O_CREAT | O_RDWR, S_IRWXU);
    //        file_update.AddWatchPath(path, callback);
    //        close(file);
    //    }
    SECTION("Existing file contents changed, no closure")
    {
        const auto path = tmp_dir.directory / "file_8.txt";
        const int file = open(path.c_str(), O_CREAT | O_RDWR, S_IRWXU);
        write(file, "hello", 5);
        file_update.AddWatchPath(path, callback);
        std::vector<unsigned char> nonsense(1'000);
        write(file, nonsense.data(), nonsense.size());
        // deliberately leaking the file handle
    }
    REQUIRE(run_until_timeout_or_predicate(5s, 10ms, [&] { return fired; }));
}

TEST_CASE(PREFIX "Re-entrant RemoveWatchPathWithToken inside callback does not deadlock")
{
    const TempTestDir tmp_dir;
    FSEventsFileUpdateImpl file_update;
    const auto path = tmp_dir.directory / "reentrant.txt";
    close(open(path.c_str(), O_CREAT | O_RDWR, S_IRWXU));

    uint64_t token = FSEventsFileUpdateImpl::empty_token;
    int fire_count = 0;
    token = file_update.AddWatchPath(path, [&] {
        ++fire_count;
        file_update.RemoveWatchPathWithToken(token);
    });
    REQUIRE(token != FSEventsFileUpdateImpl::empty_token);

    const int fd = open(path.c_str(), O_RDWR);
    REQUIRE(fd >= 0);
    REQUIRE(write(fd, "abc", 3) == 3);
    close(fd);

    REQUIRE(run_until_timeout_or_predicate(5s, 10ms, [&] { return fire_count >= 1; }));
    CHECK(fire_count == 1);
}

TEST_CASE(PREFIX "OnVolumeWillUnmount tears down watches on matching mount prefix only")
{
    const TempTestDir tmp_dir;
    const auto mount_a = tmp_dir.directory / "VolA";
    const auto mount_a2 = tmp_dir.directory / "VolA2";
    std::filesystem::create_directories(mount_a);
    std::filesystem::create_directories(mount_a2);

    const auto file_a = mount_a / "a.txt";
    const auto file_a2 = mount_a2 / "a2.txt";
    close(open(file_a.c_str(), O_CREAT | O_RDWR, S_IRWXU));
    close(open(file_a2.c_str(), O_CREAT | O_RDWR, S_IRWXU));

    FSEventsFileUpdateImpl file_update;
    bool fired_a = false;
    bool fired_a2 = false;
    REQUIRE(file_update.AddWatchPath(file_a, [&] { fired_a = true; }) != FSEventsFileUpdateImpl::empty_token);
    REQUIRE(file_update.AddWatchPath(file_a2, [&] { fired_a2 = true; }) != FSEventsFileUpdateImpl::empty_token);

    // Unmount VolA — must NOT affect VolA2 despite sharing prefix string "VolA".
    file_update.OnVolumeWillUnmount(mount_a.native());

    const int fd_a = open(file_a.c_str(), O_RDWR);
    REQUIRE(fd_a >= 0);
    REQUIRE(write(fd_a, "123", 3) == 3);
    close(fd_a);

    const int fd_a2 = open(file_a2.c_str(), O_RDWR);
    REQUIRE(fd_a2 >= 0);
    REQUIRE(write(fd_a2, "456", 3) == 3);
    close(fd_a2);

    REQUIRE(run_until_timeout_or_predicate(5s, 10ms, [&] { return fired_a2; }));
    CHECK_FALSE(fired_a);
}

TEST_CASE(PREFIX "MatchesWatchStream and EvaluateWatchUpdate reject stale and replaced watch updates")
{
    int dummy_stream_a = 0;
    int dummy_stream_b = 0;
    const auto stream_a = reinterpret_cast<ConstFSEventStreamRef>(&dummy_stream_a);
    const auto stream_b = reinterpret_cast<ConstFSEventStreamRef>(&dummy_stream_b);

    CHECK(FSEventsFileUpdateImpl::MatchesWatchStream(1, 1, stream_a, stream_a));
    CHECK_FALSE(FSEventsFileUpdateImpl::MatchesWatchStream(0, 0, stream_a, stream_a));
    CHECK_FALSE(FSEventsFileUpdateImpl::MatchesWatchStream(1, 2, stream_a, stream_a));
    CHECK_FALSE(FSEventsFileUpdateImpl::MatchesWatchStream(1, 1, stream_a, stream_b));
    CHECK_FALSE(FSEventsFileUpdateImpl::MatchesWatchStream(1, 1, nullptr, nullptr));

    // Replaced watch (mismatched watch_id) or zero watch_id must neither update snapshot nor notify.
    {
        const auto d = FSEventsFileUpdateImpl::EvaluateWatchUpdate(1, 2, 5, 0, 0, true, true);
        CHECK_FALSE(d.advance_snapshot);
        CHECK_FALSE(d.notify);
    }
    {
        const auto d = FSEventsFileUpdateImpl::EvaluateWatchUpdate(0, 0, 5, 0, 0, true, true);
        CHECK_FALSE(d.advance_snapshot);
        CHECK_FALSE(d.notify);
    }

    // Newer event advances snapshot and notifies.
    {
        const auto d = FSEventsFileUpdateImpl::EvaluateWatchUpdate(7, 7, 2, 1, 1, false, true);
        CHECK(d.advance_snapshot);
        CHECK(d.notify);
    }

    // Out-of-order stale stat completion must not regress snapshot or emit duplicate notification.
    {
        const auto d = FSEventsFileUpdateImpl::EvaluateWatchUpdate(7, 7, 1, 2, 2, true, true);
        CHECK_FALSE(d.advance_snapshot);
        CHECK_FALSE(d.notify);
    }

    // Poll scan with unchanged stat advances snapshot generation without notifying.
    {
        const auto d = FSEventsFileUpdateImpl::EvaluateWatchUpdate(7, 7, 3, 2, 2, false, false);
        CHECK(d.advance_snapshot);
        CHECK_FALSE(d.notify);
    }

    // Earlier FSEvent arriving after a newer unchanged poll scan must not regress snapshot, but still notifies once.
    {
        const auto d = FSEventsFileUpdateImpl::EvaluateWatchUpdate(7, 7, 2, 3, 1, false, true);
        CHECK_FALSE(d.advance_snapshot);
        CHECK(d.notify);
    }

    // Poll scan with changed stat advances snapshot and notifies.
    {
        const auto d = FSEventsFileUpdateImpl::EvaluateWatchUpdate(7, 7, 4, 3, 2, true, false);
        CHECK(d.advance_snapshot);
        CHECK(d.notify);
    }
}

TEST_CASE(PREFIX "Destroying watcher during active file writes does not crash or UAF")
{
    const TempTestDir tmp_dir;
    const auto path = tmp_dir.directory / "teardown_race.txt";
    const int fd = open(path.c_str(), O_CREAT | O_RDWR, S_IRWXU);
    REQUIRE(fd >= 0);

    for( int iter = 0; iter < 5; ++iter ) {
        auto file_update = std::make_unique<FSEventsFileUpdateImpl>();
        const auto token = file_update->AddWatchPath(path, [] {});
        REQUIRE(token != FSEventsFileUpdateImpl::empty_token);
        const char payload[] = "churn";
        REQUIRE(write(fd, payload, sizeof(payload) - 1) == static_cast<ssize_t>(sizeof(payload) - 1));
        file_update.reset();
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.02, false);
    }
    close(fd);
}

bool run_until_timeout_or_predicate(std::chrono::nanoseconds _timeout,
                                    std::chrono::nanoseconds _slice,
                                    std::function<bool()> _done)
{
    assert(_done);
    const auto deadline = nc::base::machtime() + _timeout;
    do {
        if( _done() )
            return true;
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, std::chrono::duration<double>(_slice).count(), false);
    } while( deadline > nc::base::machtime() );
    return false;
}

} // namespace

#undef PREFIX
