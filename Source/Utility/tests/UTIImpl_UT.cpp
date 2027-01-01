// Copyright (C) 2019-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "UTIImpl.h"
#include "UnitTests_main.h"
#include <atomic>
#include <condition_variable>
#include <mutex>
#include <thread>
#include <vector>

using nc::utility::UTIDBImpl;

#define PREFIX "nc::utility::UTIDBImpl "
TEST_CASE(PREFIX "getting uti by extension works")
{
    const UTIDBImpl db;
    CHECK(db.UTIForExtension("jpg") == "public.jpeg");
    CHECK(db.UTIForExtension("icns") == "com.apple.icns");
    CHECK(db.UTIForExtension("pdf") == "com.adobe.pdf");
    CHECK(db.UTIForExtension("app") == "com.apple.application-bundle");
    CHECK(db.UTIForExtension("rtfd") == "com.apple.rtfd");
    CHECK(db.UTIForExtension("framework") == "com.apple.framework");
}

TEST_CASE(PREFIX "getting uti by extension is case insensitive")
{
    const UTIDBImpl db;
    CHECK(db.UTIForExtension("jpg") == "public.jpeg");
    CHECK(db.UTIForExtension("JPG") == "public.jpeg");
    CHECK(db.UTIForExtension("Jpg") == "public.jpeg");
    CHECK(db.UTIForExtension("jPG") == "public.jpeg");
}

TEST_CASE(PREFIX "IsDeclaredUTI works")
{
    const UTIDBImpl db;
    CHECK(db.IsDeclaredUTI("public.jpeg") == true);
    CHECK(db.IsDeclaredUTI("com.apple.icns") == true);
    CHECK(db.IsDeclaredUTI("com.adobe.pdf") == true);
    CHECK(db.IsDeclaredUTI("com.adobe.abracadabra") == false);
}

TEST_CASE(PREFIX "IsDynamicUTI works")
{
    const UTIDBImpl db;
    CHECK(db.IsDynamicUTI("dyn.ah62d4r34gq81k3p2su1zuppgsm10esvvhzxhe55c") == true);
    CHECK(db.IsDynamicUTI("com.apple.icns") == false);
    CHECK(db.IsDynamicUTI("") == false);
}

TEST_CASE(PREFIX "UTI for non-existing extensions is dynamic")
{
    const UTIDBImpl db;
    CHECK(db.IsDynamicUTI(db.UTIForExtension("iasgduygdiuwbuiwebvciuewtvciue")) == true);
    CHECK(db.UTIForExtension("") == "");
}

TEST_CASE(PREFIX "ConformsTo works")
{
    const UTIDBImpl db;
    CHECK(db.ConformsTo("public.jpeg", "public.image") == true);
    CHECK(db.ConformsTo("public.jpeg", "public.content") == true);
    CHECK(db.ConformsTo("public.jpeg", "public.text") == false);
    CHECK(db.ConformsTo("", "public.text") == false);
    CHECK(db.ConformsTo("public.jpeg", "") == false);
    CHECK(db.ConformsTo("public.volume", "public.folder") == true);
    CHECK(db.ConformsTo("public.folder", "public.volume") == false);
    CHECK(db.ConformsTo("public.volume", "public.directory") == true);
    CHECK(db.ConformsTo("public.volume", "public.item") == true);
    CHECK(db.ConformsTo("public.folder", "public.directory") == true);
}

TEST_CASE(PREFIX "Concurrent cold-miss singleflight and long extensions")
{
    const UTIDBImpl db;
    const std::string long_ext(80, 'X');
    const std::string long_ext_lc(80, 'x');
    CHECK(db.UTIForExtension(long_ext) == db.UTIForExtension(long_ext_lc));

    constexpr int num_threads = 12;
    std::atomic<int> ready{0};
    std::mutex start_mutex;
    std::condition_variable start_cv;
    bool go = false;
    std::atomic<int> mismatches{0};

    std::vector<std::thread> threads;
    threads.reserve(num_threads);
    for( int i = 0; i < num_threads; ++i ) {
        threads.emplace_back([&] {
            ready.fetch_add(1, std::memory_order_acq_rel);
            {
                std::unique_lock lock{start_mutex};
                start_cv.wait(lock, [&] { return go; });
            }
            if( db.UTIForExtension("PNG") != "public.png" )
                mismatches.fetch_add(1, std::memory_order_relaxed);
            if( db.UTIForExtension("png") != "public.png" )
                mismatches.fetch_add(1, std::memory_order_relaxed);
            if( !db.IsDeclaredUTI("public.png") )
                mismatches.fetch_add(1, std::memory_order_relaxed);
            if( !db.ConformsTo("public.png", "public.image") )
                mismatches.fetch_add(1, std::memory_order_relaxed);
        });
    }
    while( ready.load(std::memory_order_acquire) < num_threads )
        std::this_thread::yield();
    {
        const std::lock_guard lock{start_mutex};
        go = true;
    }
    start_cv.notify_all();
    for( auto &t : threads )
        t.join();

    CHECK(mismatches.load() == 0);
}

TEST_CASE(PREFIX "Concurrent singleflight preserves long non-SSO UTIs across leader, waiters, and cache")
{
    constexpr int num_rounds = 8;
    constexpr int num_threads = 16;

    for( int round = 0; round < num_rounds; ++round ) {
        const UTIDBImpl db;
        std::atomic<int> ready{0};
        std::mutex start_mutex;
        std::condition_variable start_cv;
        bool go = false;
        std::atomic<int> failures{0};

        std::vector<std::thread> threads;
        threads.reserve(num_threads);
        for( int i = 0; i < num_threads; ++i ) {
            threads.emplace_back([&, i] {
                ready.fetch_add(1, std::memory_order_acq_rel);
                {
                    std::unique_lock lock{start_mutex};
                    start_cv.wait(lock, [&] { return go; });
                }

                const std::string app_uti = db.UTIForExtension((i % 2 == 0) ? "app" : "APP");
                if( app_uti != "com.apple.application-bundle" )
                    failures.fetch_add(1, std::memory_order_relaxed);

                const std::string jpg_uti = db.UTIForExtension((i % 2 == 0) ? "jpg" : "JPG");
                if( jpg_uti != "public.jpeg" )
                    failures.fetch_add(1, std::memory_order_relaxed);

                if( !db.IsDeclaredUTI("com.apple.application-bundle") )
                    failures.fetch_add(1, std::memory_order_relaxed);
                if( !db.IsDeclaredUTI("public.jpeg") )
                    failures.fetch_add(1, std::memory_order_relaxed);

                if( !db.ConformsTo("com.apple.application-bundle", "com.apple.bundle") )
                    failures.fetch_add(1, std::memory_order_relaxed);
                if( !db.ConformsTo("public.jpeg", "public.image") )
                    failures.fetch_add(1, std::memory_order_relaxed);

                if( db.IsDynamicUTI(app_uti) )
                    failures.fetch_add(1, std::memory_order_relaxed);
                if( !db.IsDynamicUTI("dyn.ah62d4r34gq81k3p2su1zuppgsm10esvvhzxhe55c") )
                    failures.fetch_add(1, std::memory_order_relaxed);
            });
        }

        while( ready.load(std::memory_order_acquire) < num_threads )
            std::this_thread::yield();
        {
            const std::lock_guard lock{start_mutex};
            go = true;
        }
        start_cv.notify_all();
        for( auto &t : threads )
            t.join();

        CHECK(failures.load() == 0);
        // Verify subsequent cache hits also return intact non-empty values.
        CHECK(db.UTIForExtension("app") == "com.apple.application-bundle");
        CHECK(db.UTIForExtension("jpg") == "public.jpeg");
        CHECK(db.IsDeclaredUTI("com.apple.application-bundle") == true);
        CHECK(db.ConformsTo("com.apple.application-bundle", "com.apple.bundle") == true);
        CHECK(db.ConformsTo("public.jpeg", "public.image") == true);
    }
}

TEST_CASE(PREFIX "Concurrent singleflight preserves long dynamic non-SSO UTIs without LaunchServices")
{
    constexpr int num_rounds = 8;
    constexpr int num_threads = 16;
    const std::string ext_lower = "nonexistentlongextsingleflightregression";
    const std::string ext_upper = "NONEXISTENTLONGEXTSINGLEFLIGHTREGRESSION";

    for( int round = 0; round < num_rounds; ++round ) {
        const UTIDBImpl db;
        std::atomic<int> ready{0};
        std::mutex start_mutex;
        std::condition_variable start_cv;
        bool go = false;
        std::vector<std::string> results(num_threads);
        std::atomic<int> failures{0};

        std::vector<std::thread> threads;
        threads.reserve(num_threads);
        for( int i = 0; i < num_threads; ++i ) {
            threads.emplace_back([&, i] {
                ready.fetch_add(1, std::memory_order_acq_rel);
                {
                    std::unique_lock lock{start_mutex};
                    start_cv.wait(lock, [&] { return go; });
                }
                const std::string uti = db.UTIForExtension((i % 2 == 0) ? ext_lower : ext_upper);
                results[static_cast<size_t>(i)] = uti;
                if( uti.size() <= 22 || !db.IsDynamicUTI(uti) )
                    failures.fetch_add(1, std::memory_order_relaxed);
                if( db.IsDeclaredUTI(uti) )
                    failures.fetch_add(1, std::memory_order_relaxed);
                // Exercise ConformsTo singleflight concurrently as well.
                (void)db.ConformsTo(uti, "public.data");
            });
        }

        while( ready.load(std::memory_order_acquire) < num_threads )
            std::this_thread::yield();
        {
            const std::lock_guard lock{start_mutex};
            go = true;
        }
        start_cv.notify_all();
        for( auto &t : threads )
            t.join();

        CHECK(failures.load() == 0);
        REQUIRE(results[0].size() > 22);
        for( const auto &r : results )
            CHECK(r == results[0]);
        CHECK(db.UTIForExtension(ext_lower) == results[0]);
        CHECK(db.UTIForExtension(ext_upper) == results[0]);
    }
}

#undef PREFIX
