// Copyright (C) 2024 Michael Kazakov. Subject to GNU General Public License version 3.
#include "../Tests.h"
#include "../TestEnv.h"
#include "../../source/Native/DisplayNamesCache.h" // TODO: reogranize the tests to avoid this
#include <atomic>
#include <condition_variable>
#include <mutex>
#include <thread>
#include <vector>

using DNC = nc::vfs::native::DisplayNamesCache;

#define PREFIX "nc::vfs::native::DisplayNamesCache "

TEST_CASE(PREFIX "Empty cache, erroring out the IO")
{
    struct IO : DNC::IO {
        NSString *next;

        NSString *DisplayNameAtPath(NSString * /*_path*/) override
        {
            if( !next ) {
                FAIL();
                abort();
            }
            return next;
        };
        int Stat(const char * /*_path*/, struct stat * /*_st*/) override
        {
            FAIL();
            abort();
        };
    } io;
    DNC dnc{io};

    // Probe once
    SECTION("Same path returned is treated as an error")
    {
        io.next = @"/my/dir";
    }
    SECTION("Empty string is treated as an error")
    {
        io.next = @"";
    }
    CHECK(dnc.DisplayName(0, 0, "/my/dir") == std::nullopt);

    // Shouldn't probe again
    io.next = nil;
    CHECK(dnc.DisplayName(0, 0, "/my/dir") == std::nullopt);
}

TEST_CASE(PREFIX "Different devices")
{
    struct IO : DNC::IO {
        NSString *next;
        NSString *DisplayNameAtPath(NSString * /*_path*/) override
        {
            if( !next ) {
                FAIL();
                abort();
            }
            return next;
        };
        int Stat(const char * /*_path*/, struct stat * /*_st*/) override
        {
            FAIL();
            abort();
        };
    } io;
    DNC dnc{io};

    // Check that the data is correctly probed
    io.next = @"Meow!";
    CHECK(dnc.DisplayName(0, 0, "/meow") == "Meow!");
    io.next = @"Woof!";
    CHECK(dnc.DisplayName(1, 0, "/woof") == "Woof!");
    io.next = @"Hiss!";
    CHECK(dnc.DisplayName(2, 0, "/hiss") == "Hiss!");

    // Check that the data is cached
    io.next = nil;
    CHECK(dnc.DisplayName(0, 0, "/meow") == "Meow!");
    CHECK(dnc.DisplayName(1, 0, "/woof") == "Woof!");
    CHECK(dnc.DisplayName(2, 0, "/hiss") == "Hiss!");
}

TEST_CASE(PREFIX "Different inodes")
{
    struct IO : DNC::IO {
        NSString *next;
        NSString *DisplayNameAtPath(NSString * /*_path*/) override
        {
            if( !next ) {
                FAIL();
                abort();
            }
            return next;
        };
        int Stat(const char * /*_path*/, struct stat * /*_st*/) override
        {
            FAIL();
            abort();
        };
    } io;
    DNC dnc{io};

    // Check that the data is correctly probed
    io.next = @"Meow!";
    CHECK(dnc.DisplayName(0, 0, "/meow") == "Meow!");
    io.next = @"Woof!";
    CHECK(dnc.DisplayName(0, 1, "/woof") == "Woof!");
    io.next = @"Hiss!";
    CHECK(dnc.DisplayName(0, 2, "/hiss") == "Hiss!");

    // Check that the data is cached
    io.next = nil;
    CHECK(dnc.DisplayName(0, 0, "/meow") == "Meow!");
    CHECK(dnc.DisplayName(0, 1, "/woof") == "Woof!");
    CHECK(dnc.DisplayName(0, 2, "/hiss") == "Hiss!");
}

TEST_CASE(PREFIX "Per-inode collision")
{
    struct IO : DNC::IO {
        NSString *next;
        NSString *DisplayNameAtPath(NSString * /*_path*/) override
        {
            if( !next ) {
                FAIL();
                abort();
            }
            return next;
        };
        int Stat(const char * /*_path*/, struct stat * /*_st*/) override
        {
            FAIL();
            abort();
        };
    } io;
    DNC dnc{io};

    // Check that the data is correctly probed
    io.next = @"Meow!";
    CHECK(dnc.DisplayName(0, 0, "/meow") == "Meow!");
    io.next = @"Woof!";
    CHECK(dnc.DisplayName(0, 0, "/woof") == "Woof!");
    io.next = @"Hiss!";
    CHECK(dnc.DisplayName(0, 0, "/hiss") == "Hiss!");

    // Check that the data is cached
    io.next = nil;
    CHECK(dnc.DisplayName(0, 0, "/meow") == "Meow!");
    CHECK(dnc.DisplayName(0, 0, "/woof") == "Woof!");
    CHECK(dnc.DisplayName(0, 0, "/hiss") == "Hiss!");
}

TEST_CASE(PREFIX "Concurrent lookups for the same inode coalesce into a single IO call")
{
    struct BarrierIO : DNC::IO {
        std::mutex mtx;
        std::condition_variable cv;
        bool entered = false;
        bool release = false;
        std::atomic_int calls{0};
        NSString *response = nil;

        NSString *DisplayNameAtPath(NSString * /*_path*/) override
        {
            ++calls;
            std::unique_lock lock{mtx};
            entered = true;
            cv.notify_all();
            cv.wait(lock, [&] { return release; });
            return response;
        }
        int Stat(const char * /*_path*/, struct stat * /*_st*/) override
        {
            FAIL();
            abort();
        }
    };

    SECTION("Localized display name")
    {
        BarrierIO io;
        io.response = @"LocalizedDesktop";
        DNC dnc{io};

        constexpr int kThreads = 4;
        std::vector<std::optional<std::string>> results(kThreads);
        std::vector<std::thread> workers;
        workers.reserve(kThreads);

        // Start leader first and wait until it is inside DisplayNameAtPath.
        workers.emplace_back([&] {
            if( auto r = dnc.DisplayName(42, 7, "/Users/test/Desktop") )
                results[0] = std::string(*r);
        });
        {
            std::unique_lock lock{io.mtx};
            io.cv.wait(lock, [&] { return io.entered; });
        }

        // Launch additional concurrent callers while the first lookup is still in flight.
        std::atomic_int started{0};
        for( int i = 1; i < kThreads; ++i ) {
            workers.emplace_back([&, i] {
                ++started;
                if( auto r = dnc.DisplayName(42, 7, "/Users/test/Desktop") )
                    results[static_cast<size_t>(i)] = std::string(*r);
            });
        }
        while( started.load() < kThreads - 1 )
            std::this_thread::yield();

        {
            std::lock_guard lock{io.mtx};
            io.release = true;
        }
        io.cv.notify_all();
        for( auto &t : workers )
            t.join();

        CHECK(io.calls.load() == 1);
        for( const auto &r : results )
            CHECK(r == "LocalizedDesktop");
    }

    SECTION("Non-localized negative cache result")
    {
        BarrierIO io;
        io.response = @"PlainDir";
        DNC dnc{io};

        std::optional<std::string> r0;
        std::optional<std::string> r1;
        std::thread t0([&] {
            if( auto r = dnc.DisplayName(99, 7, "/Users/test/PlainDir") )
                r0 = std::string(*r);
        });
        {
            std::unique_lock lock{io.mtx};
            io.cv.wait(lock, [&] { return io.entered; });
        }
        std::thread t1([&] {
            if( auto r = dnc.DisplayName(99, 7, "/Users/test/PlainDir") )
                r1 = std::string(*r);
        });
        {
            std::lock_guard lock{io.mtx};
            io.release = true;
        }
        io.cv.notify_all();
        t0.join();
        t1.join();

        CHECK(io.calls.load() == 1);
        CHECK_FALSE(r0.has_value());
        CHECK_FALSE(r1.has_value());
    }
}

TEST_CASE(PREFIX "Concurrent mixed readers and writers stress shared_mutex safely")
{
    struct StressIO : DNC::IO {
        std::atomic_int calls{0};
        NSString *DisplayNameAtPath(NSString *_path) override
        {
            calls.fetch_add(1, std::memory_order_relaxed);
            return [NSString stringWithFormat:@"Loc_%@", _path.lastPathComponent];
        }
        int Stat(const char * /*_path*/, struct stat * /*_st*/) override
        {
            FAIL();
            abort();
        }
    } io;
    DNC dnc{io};

    constexpr int kThreads = 8;
    constexpr int kKeys = 128;
    constexpr int kRounds = 4;
    std::atomic_bool ok{true};
    std::vector<std::thread> threads;
    threads.reserve(kThreads);
    for( int t = 0; t < kThreads; ++t ) {
        threads.emplace_back([&, t] {
            for( int r = 0; r < kRounds; ++r ) {
                for( int k = 0; k < kKeys; ++k ) {
                    const int idx = (k + t * 17) % kKeys;
                    const std::string name = "dir_" + std::to_string(idx);
                    const std::string path = "/root/" + name;
                    const auto got =
                        dnc.DisplayName(ino_t{1000} + static_cast<ino_t>(idx), static_cast<dev_t>(idx % 3), path);
                    if( !got || *got != ("Loc_" + name) ) {
                        ok.store(false, std::memory_order_relaxed);
                        return;
                    }
                }
            }
        });
    }
    for( auto &th : threads )
        th.join();

    CHECK(ok.load(std::memory_order_relaxed));
    CHECK(io.calls.load(std::memory_order_relaxed) == kKeys);
}
