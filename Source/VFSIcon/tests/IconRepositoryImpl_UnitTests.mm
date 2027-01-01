// Copyright (C) 2018-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include <VFSIcon/IconRepositoryImpl.h>
#include <VFSIcon/IconBuilderImpl.h>
#include <VFSIcon/QLThumbnailsCacheImpl.h>
#include <VFSIcon/QLVFSThumbnailsCacheImpl.h>
#include "../source/DirectImageThumbnail.h"
#include "../source/RequestTimeoutManager.h"
#include <VFS/VFSListingInput.h>
#include <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <dirent.h>
#include <mutex>
#include <sys/stat.h>
#include <thread>
#include "Tests.h"

using namespace nc::vfsicon;
using base = detail::IconRepositoryImplBase;

namespace {

struct FakeIconBuilder final : IconBuilder {
    std::function<LookupResult(const VFSListingItem &, int)> on_lookup;
    std::function<BuildResult(const VFSListingItem &, int, const CancelChecker &)> on_build;
    int lookup_calls = 0;
    int build_calls = 0;

    LookupResult LookupExistingIcon(const VFSListingItem &_item, int _icon_px_size) override
    {
        ++lookup_calls;
        return on_lookup ? on_lookup(_item, _icon_px_size) : LookupResult{};
    }

    void BuildRealIconAsync(const VFSListingItem &_item,
                            int _icon_px_size,
                            BuildCallback _callback,
                            const CancelChecker &_cancel_checker) override
    {
        ++build_calls;
        _callback(on_build ? on_build(_item, _icon_px_size, _cancel_checker) : BuildResult{});
    }
};

struct FakeExecutor final : base::Executor {
    std::function<void(std::function<void()>)> on_execute;
    int execute_calls = 0;

    void Execute(std::function<void()> _block) override
    {
        ++execute_calls;
        if( on_execute )
            on_execute(std::move(_block));
    }
};

struct FakeLimitedConcurrentQueue final : base::LimitedConcurrentQueue {
    std::function<void(std::function<void()>)> on_execute;
    std::function<int()> on_queue_length;
    int execute_calls = 0;
    int queue_length_calls = 0;

    void Execute(std::function<void()> _block) override
    {
        ++execute_calls;
        if( on_execute )
            on_execute(std::move(_block));
    }

    [[nodiscard]] int QueueLength() const override
    {
        ++const_cast<FakeLimitedConcurrentQueue *>(this)->queue_length_calls;
        return on_queue_length ? on_queue_length() : 0;
    }
};

} // namespace

static VFSListingItem CookListingItem();
static VFSListingItem CookListingItem(uint64_t _size, time_t _mtime, mode_t _mode);
static IconBuilder::BuildResult CookSomeBuildResult();

TEST_CASE("IconRepositoryImpl allocates a valid slot")
{
    const auto icon_builder = std::make_shared<FakeIconBuilder>();
    const auto executor = std::make_shared<FakeExecutor>();
    auto queue = std::make_unique<FakeLimitedConcurrentQueue>();
    IconRepositoryImpl repository{icon_builder, std::move(queue), executor};

    const auto key = repository.Register(CookListingItem());

    CHECK(repository.IsValidSlot(key));
    CHECK(icon_builder->lookup_calls == 1);
}

TEST_CASE("IconRepositoryImpl tracks its capacity")
{
    const auto icon_builder = std::make_shared<FakeIconBuilder>();
    const auto executor = std::make_shared<FakeExecutor>();
    auto queue = std::make_unique<FakeLimitedConcurrentQueue>();
    const auto some_big_max_length = 500;
    IconRepositoryImpl repository{icon_builder, std::move(queue), executor, some_big_max_length, 1};

    const auto item = CookListingItem();
    CHECK(repository.IsValidSlot(repository.Register(item)) == true);
    CHECK(repository.IsValidSlot(repository.Register(item)) == false);
    CHECK(icon_builder->lookup_calls == 1);
}

TEST_CASE("IconRepositoryImpl does lookup for existing icon when registering")
{
    const auto icon_builder = std::make_shared<FakeIconBuilder>();
    const auto executor = std::make_shared<FakeExecutor>();
    auto queue = std::make_unique<FakeLimitedConcurrentQueue>();

    IconRepositoryImpl repository{icon_builder, std::move(queue), executor};

    repository.Register(CookListingItem());
    CHECK(icon_builder->lookup_calls == 1);
}

TEST_CASE("IconRepositoryImpl returns lookup results got from IconBuilder")
{
    const auto icon_builder = std::make_shared<FakeIconBuilder>();
    const auto executor = std::make_shared<FakeExecutor>();
    auto queue = std::make_unique<FakeLimitedConcurrentQueue>();

    SECTION("only generic")
    {
        IconBuilder::LookupResult lr;
        lr.generic = [[NSImage alloc] init];
        icon_builder->on_lookup = [lr](const VFSListingItem &, int) { return lr; };
        IconRepositoryImpl repository{icon_builder, std::move(queue), executor};

        const auto key = repository.Register(CookListingItem());
        const auto image = repository.AvailableIconForSlot(key);

        CHECK(image == lr.generic);
    }
    SECTION("only filetype")
    {
        IconBuilder::LookupResult lr;
        lr.filetype = [[NSImage alloc] init];
        icon_builder->on_lookup = [lr](const VFSListingItem &, int) { return lr; };
        IconRepositoryImpl repository{icon_builder, std::move(queue), executor};

        const auto key = repository.Register(CookListingItem());
        const auto image = repository.AvailableIconForSlot(key);

        CHECK(image == lr.filetype);
    }
    SECTION("only thumbnail")
    {
        IconBuilder::LookupResult lr;
        lr.thumbnail = [[NSImage alloc] init];
        icon_builder->on_lookup = [lr](const VFSListingItem &, int) { return lr; };
        IconRepositoryImpl repository{icon_builder, std::move(queue), executor};

        const auto key = repository.Register(CookListingItem());
        const auto image = repository.AvailableIconForSlot(key);

        CHECK(image == lr.thumbnail);
    }
    SECTION("all three")
    {
        IconBuilder::LookupResult lr;
        lr.thumbnail = [[NSImage alloc] init];
        lr.filetype = [[NSImage alloc] init];
        lr.generic = [[NSImage alloc] init];
        icon_builder->on_lookup = [lr](const VFSListingItem &, int) { return lr; };
        IconRepositoryImpl repository{icon_builder, std::move(queue), executor};

        const auto key = repository.Register(CookListingItem());
        const auto image = repository.AvailableIconForSlot(key);

        CHECK(image == lr.thumbnail);
    }
}

TEST_CASE("IconRepositoryImpl returns a valid array of registered slot keys")
{
    const auto icon_builder = std::make_shared<FakeIconBuilder>();
    const auto executor = std::make_shared<FakeExecutor>();
    auto queue = std::make_unique<FakeLimitedConcurrentQueue>();
    IconRepositoryImpl repository{icon_builder, std::move(queue), executor};

    const auto item = CookListingItem();
    const auto key1 = repository.Register(item);
    const auto key2 = repository.Register(item);

    const auto all_keys = repository.AllSlots();
    REQUIRE(all_keys.size() == 2);
    CHECK(all_keys[0] == key1);
    CHECK(all_keys[1] == key2);
    CHECK(icon_builder->lookup_calls == 2);
}

TEST_CASE("IconRepositoryImpl makes an unregistered key invalid")
{
    const auto icon_builder = std::make_shared<FakeIconBuilder>();
    const auto executor = std::make_shared<FakeExecutor>();
    auto queue = std::make_unique<FakeLimitedConcurrentQueue>();
    IconRepositoryImpl repository{icon_builder, std::move(queue), executor};

    const auto key = repository.Register(CookListingItem());
    repository.Unregister(key);

    CHECK(repository.IsValidSlot(key) == false);
    CHECK(repository.AllSlots().empty());
    CHECK(icon_builder->lookup_calls == 1);
}

TEST_CASE("IconRepositoryImpl reuses unregistered keys")
{
    const auto icon_builder = std::make_shared<FakeIconBuilder>();
    const auto executor = std::make_shared<FakeExecutor>();
    auto queue = std::make_unique<FakeLimitedConcurrentQueue>();
    IconRepositoryImpl repository{icon_builder, std::move(queue), executor};

    const auto item = CookListingItem();
    SECTION("1,2,(2),2")
    {
        repository.Register(item);
        const auto key2 = repository.Register(item);
        repository.Unregister(key2);
        const auto key3 = repository.Register(item);
        CHECK(key3 == key2);
    }
    SECTION("1,2,(1),1")
    {
        const auto key1 = repository.Register(item);
        repository.Register(item);
        repository.Unregister(key1);
        const auto key3 = repository.Register(item);
        CHECK(key3 == key1);
    }
}

TEST_CASE("IconRepositoryImpl passes the right icon size to IconBuilder")
{
    const auto icon_builder = std::make_shared<FakeIconBuilder>();
    const auto executor = std::make_shared<FakeExecutor>();
    auto queue = std::make_unique<FakeLimitedConcurrentQueue>();
    const auto px_size = 96;
    int seen_px_size = 0;
    icon_builder->on_lookup = [&](const VFSListingItem &, int _px_size) {
        seen_px_size = _px_size;
        return IconBuilder::LookupResult{};
    };
    IconRepositoryImpl repository{icon_builder, std::move(queue), executor};
    repository.SetPxSize(px_size);
    repository.Register(CookListingItem());
    CHECK(icon_builder->lookup_calls == 1);
    CHECK(seen_px_size == px_size);
}

TEST_CASE("IconRepositoryImpl uses a concurrent queue to produce real icons")
{
    const auto icon_builder = std::make_shared<FakeIconBuilder>();
    const auto executor = std::make_shared<FakeExecutor>();
    auto queue = std::make_unique<FakeLimitedConcurrentQueue>();
    auto *const queue_ptr = queue.get();
    IconRepositoryImpl repository{icon_builder, std::move(queue), executor};
    const auto item = CookListingItem();
    const auto key = repository.Register(item);
    repository.ScheduleIconProduction(key, item);
    CHECK(icon_builder->lookup_calls == 1);
    CHECK(queue_ptr->execute_calls == 1);
}

TEST_CASE("IconRepositoryImpl uses updated results from IconBuilder")
{
    const auto icon_builder = std::make_shared<FakeIconBuilder>();
    const auto executor = std::make_shared<FakeExecutor>();
    auto queue = std::make_unique<FakeLimitedConcurrentQueue>();
    queue->on_execute = [](const std::function<void()> &f) { f(); };
    executor->on_execute = [](const std::function<void()> &f) { f(); };

    SECTION("Thumbnail passage")
    {
        IconBuilder::BuildResult br;
        br.thumbnail = [[NSImage alloc] init];
        icon_builder->on_build = [br](const VFSListingItem &, int, const IconBuilder::CancelChecker &) { return br; };

        IconRepositoryImpl repository{icon_builder, std::move(queue), executor};
        const auto item = CookListingItem();
        const auto key = repository.Register(item);
        repository.ScheduleIconProduction(key, item);

        const auto img = repository.AvailableIconForSlot(key);
        CHECK(img == br.thumbnail);
    }
    SECTION("Filetype passage")
    {
        IconBuilder::BuildResult br;
        br.filetype = [[NSImage alloc] init];
        icon_builder->on_build = [br](const VFSListingItem &, int, const IconBuilder::CancelChecker &) { return br; };

        IconRepositoryImpl repository{icon_builder, std::move(queue), executor};
        const auto item = CookListingItem();
        const auto key = repository.Register(item);
        repository.ScheduleIconProduction(key, item);

        const auto img = repository.AvailableIconForSlot(key);
        CHECK(img == br.filetype);
    }
}

TEST_CASE("IconRepositoryImpl doesn't call IconBuilder concurrently for a single item")
{
    const auto icon_builder = std::make_shared<FakeIconBuilder>();
    const auto executor = std::make_shared<FakeExecutor>();
    auto queue = std::make_unique<FakeLimitedConcurrentQueue>();
    queue->on_execute = [](const std::function<void()> &f) { f(); };
    executor->on_execute = [](const std::function<void()> &) { /* no-op */ };

    auto br = CookSomeBuildResult();
    icon_builder->on_build = [br](const VFSListingItem &, int, const IconBuilder::CancelChecker &) { return br; };

    IconRepositoryImpl repository{icon_builder, std::move(queue), executor};
    const auto item = CookListingItem();
    const auto key = repository.Register(item);
    repository.ScheduleIconProduction(key, item);
    repository.ScheduleIconProduction(key, item);
    CHECK(icon_builder->build_calls == 1);
}

TEST_CASE("IconRepositoryImpl doesn't call IconBuilder again if entry didn't change")
{
    const auto icon_builder = std::make_shared<FakeIconBuilder>();
    const auto executor = std::make_shared<FakeExecutor>();
    auto queue = std::make_unique<FakeLimitedConcurrentQueue>();
    queue->on_execute = [](const std::function<void()> &f) { f(); };
    executor->on_execute = [](const std::function<void()> &f) { f(); };

    auto br = CookSomeBuildResult();
    icon_builder->on_build = [br](const VFSListingItem &, int, const IconBuilder::CancelChecker &) { return br; };

    IconRepositoryImpl repository{icon_builder, std::move(queue), executor};
    const auto item = CookListingItem();
    const auto key = repository.Register(item);
    repository.ScheduleIconProduction(key, item);
    repository.ScheduleIconProduction(key, item);
    CHECK(icon_builder->build_calls == 1);
}

TEST_CASE("IconRepositoryImpl call IconBuilder again if entry did change")
{
    const auto icon_builder = std::make_shared<FakeIconBuilder>();
    const auto executor = std::make_shared<FakeExecutor>();
    auto queue = std::make_unique<FakeLimitedConcurrentQueue>();
    queue->on_execute = [](const std::function<void()> &f) { f(); };
    executor->on_execute = [](const std::function<void()> &f) { f(); };

    auto br = CookSomeBuildResult();
    icon_builder->on_build = [br](const VFSListingItem &, int, const IconBuilder::CancelChecker &) { return br; };

    IconRepositoryImpl repository{icon_builder, std::move(queue), executor};
    const auto item1 = CookListingItem(1234, 4567, 2467);
    const auto key = repository.Register(item1);
    repository.ScheduleIconProduction(key, item1);
    SECTION("Changed size")
    {
        const auto item2 = CookListingItem(3456, 4567, 2467);
        repository.ScheduleIconProduction(key, item2);
        CHECK(icon_builder->build_calls == 2);
    }
    SECTION("Changed mtime")
    {
        const auto item2 = CookListingItem(1234, 3244, 2467);
        repository.ScheduleIconProduction(key, item2);
        CHECK(icon_builder->build_calls == 2);
    }
    SECTION("Changed mode")
    {
        const auto item2 = CookListingItem(1234, 3244, 453);
        repository.ScheduleIconProduction(key, item2);
        CHECK(icon_builder->build_calls == 2);
    }
}

TEST_CASE("IconRepositoryImpl calls a callback when icon changes")
{
    const auto icon_builder = std::make_shared<FakeIconBuilder>();
    const auto executor = std::make_shared<FakeExecutor>();
    auto queue = std::make_unique<FakeLimitedConcurrentQueue>();
    queue->on_execute = [](const std::function<void()> &f) { f(); };
    executor->on_execute = [](const std::function<void()> &f) { f(); };

    auto br = CookSomeBuildResult();
    icon_builder->on_build = [br](const VFSListingItem &, int, const IconBuilder::CancelChecker &) { return br; };

    IconRepositoryImpl repository{icon_builder, std::move(queue), executor};
    const auto item = CookListingItem();
    const auto key = repository.Register(item);
    bool called = false;
    const auto callback = [&called, key, br](IconRepository::SlotKey _key, NSImage *_img) -> void {
        called = true;
        CHECK(_key == key);
        CHECK(_img == br.thumbnail);
    };
    repository.SetUpdateCallback(callback);
    repository.ScheduleIconProduction(key, item);
    CHECK(icon_builder->build_calls == 1);
    CHECK(called == true);
}

TEST_CASE("IconRepositoryImpl doesn't call a callback when icon is the same")
{
    const auto icon_builder = std::make_shared<FakeIconBuilder>();
    const auto executor = std::make_shared<FakeExecutor>();
    auto queue = std::make_unique<FakeLimitedConcurrentQueue>();
    queue->on_execute = [](const std::function<void()> &f) { f(); };
    executor->on_execute = [](const std::function<void()> &f) { f(); };
    const auto img = [[NSImage alloc] init];
    IconBuilder::LookupResult lr;
    lr.thumbnail = img;
    icon_builder->on_lookup = [lr](const VFSListingItem &, int) { return lr; };

    IconBuilder::BuildResult br;
    br.thumbnail = img;
    icon_builder->on_build = [br](const VFSListingItem &, int, const IconBuilder::CancelChecker &) { return br; };

    IconRepositoryImpl repository{icon_builder, std::move(queue), executor};
    const auto item = CookListingItem();
    const auto key = repository.Register(item);
    bool called = false;
    const auto callback = [&called](IconRepository::SlotKey, NSImage *) -> void { called = true; };
    repository.SetUpdateCallback(callback);
    repository.ScheduleIconProduction(key, item);
    CHECK(called == false);
}

TEST_CASE("IconRepositoryImpl doesn't call IconBuilder concurrently when prod queue is too long")
{
    const auto icon_builder = std::make_shared<FakeIconBuilder>();
    const auto executor = std::make_shared<FakeExecutor>();
    auto queue = std::make_unique<FakeLimitedConcurrentQueue>();
    auto *const queue_ptr = queue.get();
    queue->on_queue_length = [queue_ptr] { return queue_ptr->queue_length_calls == 1 ? 0 : 1; };

    IconRepositoryImpl repository{icon_builder, std::move(queue), executor, 1};
    const auto item = CookListingItem();
    const auto key1 = repository.Register(item);
    const auto key2 = repository.Register(item);
    repository.ScheduleIconProduction(key1, item);
    repository.ScheduleIconProduction(key2, item);
    CHECK(icon_builder->lookup_calls == 2);
    CHECK(queue_ptr->queue_length_calls == 2);
    CHECK(queue_ptr->execute_calls == 1);
}

TEST_CASE("IconRepositoryImpl teardown does not hang on stalled async builder and ignores late callbacks")
{
    struct StalledIconBuilder final : IconBuilder {
        LookupResult LookupExistingIcon(const VFSListingItem & /*_item*/, int /*_icon_px_size*/) override { return {}; }
        void BuildRealIconAsync(const VFSListingItem & /*_item*/,
                                int /*_icon_px_size*/,
                                BuildCallback _callback,
                                const CancelChecker & /*_cancel_checker*/) override
        {
            const std::lock_guard lock{mutex};
            captured_callbacks.emplace_back(std::move(_callback));
            cv.notify_all();
        }
        std::mutex mutex;
        std::condition_variable cv;
        std::vector<BuildCallback> captured_callbacks;
    };

    const auto icon_builder = std::make_shared<StalledIconBuilder>();
    const auto executor = std::make_shared<FakeExecutor>();
    std::vector<std::function<void()>> queued_ui_blocks;
    executor->on_execute = [&](std::function<void()> f) { queued_ui_blocks.emplace_back(std::move(f)); };

    bool updated = false;
    const auto begin = [&] {
        auto queue = std::make_unique<base::GCDLimitedConcurrentQueue>(2);
        IconRepositoryImpl repository{icon_builder, std::move(queue), executor};
        repository.SetUpdateCallback([&](IconRepository::SlotKey, NSImage *) { updated = true; });

        const auto item1 = CookListingItem(1, 2, 3);
        const auto item2 = CookListingItem(4, 5, 6);
        const auto key1 = repository.Register(item1);
        const auto key2 = repository.Register(item2);
        repository.ScheduleIconProduction(key1, item1);
        repository.ScheduleIconProduction(key2, item2);

        {
            std::unique_lock lock{icon_builder->mutex};
            REQUIRE(icon_builder->cv.wait_for(
                lock, std::chrono::seconds{5}, [&] { return icon_builder->captured_callbacks.size() == 2; }));
        }

        // Unregister one slot before destroying to ensure already-unregistered in-flight workers
        // are woken up as well.
        repository.Unregister(key2);

        return std::chrono::steady_clock::now();
    }();
    const auto elapsed = std::chrono::steady_clock::now() - begin;
    CHECK(elapsed < std::chrono::seconds{2});

    // Late callbacks arriving after repository destruction must be ignored safely.
    const auto result = CookSomeBuildResult();
    for( auto &cb : icon_builder->captured_callbacks )
        cb(result);
    for( auto &block : queued_ui_blocks )
        block();
    CHECK_FALSE(updated);
}

TEST_CASE("QLThumbnailsCacheImpl stores and validates externally decoded thumbnails")
{
    QLThumbnailsCacheImpl cache;
    const std::string path = "/tmp/nonexistent-direct-image.png";
    const QLThumbnailsCache::FileStateHint hint1{.size = 1024, .mtime = 1700000000};
    const QLThumbnailsCache::FileStateHint hint2{.size = 2048, .mtime = 1700000001};
    NSImage *const img1 = [[NSImage alloc] initWithSize:NSMakeSize(64, 48)];
    NSImage *const img2 = [[NSImage alloc] initWithSize:NSMakeSize(64, 36)];

    CHECK(cache.ThumbnailIfHas(path, 64) == nil);
    CHECK(cache.ThumbnailIfFresh(path, 64, hint1) == nil);

    cache.StoreThumbnail(path, 64, hint1, img1);
    CHECK(cache.ThumbnailIfHas(path, 64) == img1);
    CHECK(cache.ThumbnailIfFresh(path, 64, hint1) == img1);
    CHECK(cache.ThumbnailIfFresh(path, 64, hint2) == nil);
    CHECK(cache.ThumbnailIfHas(path, 32) == nil);

    cache.StoreThumbnail(path, 64, hint2, img2);
    CHECK(cache.ThumbnailIfHas(path, 64) == img2);
    CHECK(cache.ThumbnailIfFresh(path, 64, hint2) == img2);
    CHECK(cache.ThumbnailIfFresh(path, 64, hint1) == nil);
}

TEST_CASE("GCDLimitedConcurrentQueue prioritizes most recent queued blocks in LIFO order")
{
    std::mutex mutex;
    std::condition_variable cv;
    bool worker_entered = false;
    bool allow_first_finish = false;
    std::vector<int> execution_order;

    {
        base::GCDLimitedConcurrentQueue queue{1};
        queue.Execute([&] {
            std::unique_lock lock{mutex};
            worker_entered = true;
            execution_order.push_back(1);
            cv.notify_all();
            cv.wait(lock, [&] { return allow_first_finish; });
        });

        {
            std::unique_lock lock{mutex};
            REQUIRE(cv.wait_for(lock, std::chrono::seconds{5}, [&] { return worker_entered; }));
        }

        queue.Execute([&] {
            const std::lock_guard lock{mutex};
            execution_order.push_back(2);
            cv.notify_all();
        });
        queue.Execute([&] {
            const std::lock_guard lock{mutex};
            execution_order.push_back(3);
            cv.notify_all();
        });
        CHECK(queue.QueueLength() == 2);

        {
            const std::lock_guard lock{mutex};
            allow_first_finish = true;
        }
        cv.notify_all();

        {
            std::unique_lock lock{mutex};
            REQUIRE(cv.wait_for(lock, std::chrono::seconds{5}, [&] { return execution_order.size() == 3; }));
        }
    }

    REQUIRE(execution_order.size() == 3);
    CHECK(execution_order[0] == 1);
    CHECK(execution_order[1] == 3);
    CHECK(execution_order[2] == 2);
}

TEST_CASE("GCDLimitedConcurrentQueue EvictOldest drops front stale block and preserves newest block")
{
    std::mutex mutex;
    std::condition_variable cv;
    bool worker_entered = false;
    bool allow_first_finish = false;
    std::vector<int> executed;

    {
        base::GCDLimitedConcurrentQueue queue{1};
        queue.Execute([&] {
            std::unique_lock lock{mutex};
            worker_entered = true;
            executed.push_back(1);
            cv.notify_all();
            cv.wait(lock, [&] { return allow_first_finish; });
        });
        {
            std::unique_lock lock{mutex};
            REQUIRE(cv.wait_for(lock, std::chrono::seconds{5}, [&] { return worker_entered; }));
        }

        queue.Execute([&] {
            const std::lock_guard lock{mutex};
            executed.push_back(2);
            cv.notify_all();
        });
        queue.Execute([&] {
            const std::lock_guard lock{mutex};
            executed.push_back(3);
            cv.notify_all();
        });
        REQUIRE(queue.QueueLength() == 2);
        CHECK(queue.EvictOldest());
        CHECK(queue.QueueLength() == 1);
        queue.Execute([&] {
            const std::lock_guard lock{mutex};
            executed.push_back(4);
            cv.notify_all();
        });

        {
            const std::lock_guard lock{mutex};
            allow_first_finish = true;
        }
        cv.notify_all();

        {
            std::unique_lock lock{mutex};
            REQUIRE(cv.wait_for(lock, std::chrono::seconds{5}, [&] { return executed.size() == 3; }));
        }
    }

    // Block 2 (oldest awaiting) was evicted; blocks 1, 4 (LIFO newest), 3 ran.
    REQUIRE(executed == std::vector<int>{1, 4, 3});
}

TEST_CASE("GCDLimitedConcurrentQueue destructor drops awaiting blocks before waiting for in-flight work")
{
    std::mutex mutex;
    std::condition_variable cv;
    bool worker_entered = false;
    bool awaiting_dropped = false;
    bool allow_first_finish = false;
    std::atomic_int awaiting_ran{0};

    struct DropSignal {
        std::mutex *mu;
        std::condition_variable *cv;
        bool *dropped;
        ~DropSignal()
        {
            {
                const std::lock_guard lock{*mu};
                *dropped = true;
            }
            cv->notify_all();
        }
    };

    auto queue = std::make_unique<base::GCDLimitedConcurrentQueue>(1);
    queue->Execute([&] {
        std::unique_lock lock{mutex};
        worker_entered = true;
        cv.notify_all();
        cv.wait(lock, [&] { return allow_first_finish; });
    });
    {
        std::unique_lock lock{mutex};
        REQUIRE(cv.wait_for(lock, std::chrono::seconds{5}, [&] { return worker_entered; }));
    }

    auto drop_signal = std::make_shared<DropSignal>(&mutex, &cv, &awaiting_dropped);
    queue->Execute([&awaiting_ran, sig = std::move(drop_signal)] {
        (void)sig;
        awaiting_ran.fetch_add(1, std::memory_order_relaxed);
    });
    queue->Execute([&awaiting_ran] { awaiting_ran.fetch_add(1, std::memory_order_relaxed); });
    REQUIRE(queue->QueueLength() == 2);

    std::thread destroyer([&] { queue.reset(); });

    // Destructor must clear awaiting blocks BEFORE dispatch_group_wait blocks on the in-flight worker.
    {
        std::unique_lock lock{mutex};
        REQUIRE(cv.wait_for(lock, std::chrono::seconds{5}, [&] { return awaiting_dropped; }));
        allow_first_finish = true;
    }
    cv.notify_all();
    destroyer.join();

    CHECK(awaiting_ran.load() == 0);
}

TEST_CASE("IconRepositoryImpl Unregister wakes waiter and destructor does not block on stalled worker")
{
    struct BlockingIconBuilder final : IconBuilder {
        LookupResult LookupExistingIcon(const VFSListingItem & /*_item*/, int /*_icon_px_size*/) override { return {}; }
        void BuildRealIconAsync(const VFSListingItem & /*_item*/,
                                int /*_icon_px_size*/,
                                BuildCallback _callback,
                                const CancelChecker & /*_cancel_checker*/) override
        {
            const std::lock_guard lock{mu};
            callbacks.push_back(std::move(_callback));
            started = true;
            cv.notify_all();
        }
        std::mutex mu;
        std::condition_variable cv;
        bool started = false;
        std::vector<BuildCallback> callbacks;
    };

    const auto builder = std::make_shared<BlockingIconBuilder>();
    const auto executor = std::make_shared<FakeExecutor>();
    auto repo =
        std::make_unique<IconRepositoryImpl>(builder, std::make_unique<base::GCDLimitedConcurrentQueue>(1), executor);

    const auto item1 = CookListingItem(1, 2, 3);
    const auto key1 = repo->Register(item1);
    REQUIRE(key1 != IconRepository::InvalidKey);
    repo->ScheduleIconProduction(key1, item1);
    {
        std::unique_lock lock{builder->mu};
        REQUIRE(builder->cv.wait_for(lock, std::chrono::seconds{5}, [&] { return builder->started; }));
    }

    // Unregistering wakes the blocked worker so a subsequent item can start without a 20s stall.
    repo->Unregister(key1);
    {
        std::lock_guard lock{builder->mu};
        builder->started = false;
    }
    const auto item2 = CookListingItem(4, 5, 6);
    const auto key2 = repo->Register(item2);
    REQUIRE(key2 != IconRepository::InvalidKey);
    repo->ScheduleIconProduction(key2, item2);
    {
        std::unique_lock lock{builder->mu};
        REQUIRE(builder->cv.wait_for(lock, std::chrono::seconds{5}, [&] { return builder->started; }));
    }

    // Destroying IconRepositoryImpl with an active GCDLimitedConcurrentQueue must return immediately.
    const auto start = std::chrono::steady_clock::now();
    repo.reset();
    CHECK(std::chrono::steady_clock::now() - start < std::chrono::seconds{2});

    // Completing late callbacks after teardown must remain safe.
    std::vector<IconBuilder::BuildCallback> late;
    {
        std::lock_guard lock{builder->mu};
        late.swap(builder->callbacks);
    }
    for( auto &cb : late )
        cb(CookSomeBuildResult());
}

TEST_CASE(
    "IconRepositoryImpl synchronizes client_executor teardown, allows re-entrant destruction, and releases executor")
{
    SECTION("re-entrant destruction inside update callback does not deadlock")
    {
        const auto icon_builder = std::make_shared<FakeIconBuilder>();
        const auto executor = std::make_shared<FakeExecutor>();
        auto queue = std::make_unique<FakeLimitedConcurrentQueue>();
        queue->on_execute = [](const std::function<void()> &f) { f(); };
        executor->on_execute = [](const std::function<void()> &f) { f(); };

        const auto br = CookSomeBuildResult();
        icon_builder->on_build = [br](const VFSListingItem &, int, const IconBuilder::CancelChecker &) {
            return IconBuilder::BuildResult{br};
        };

        auto repo = std::make_unique<IconRepositoryImpl>(icon_builder, std::move(queue), executor);
        bool destroyed_in_callback = false;
        repo->SetUpdateCallback([&](IconRepository::SlotKey, NSImage *) {
            repo.reset();
            destroyed_in_callback = true;
        });

        const auto item = CookListingItem();
        const auto key = repo->Register(item);
        repo->ScheduleIconProduction(key, item);
        CHECK(destroyed_in_callback);
        CHECK(repo == nullptr);
    }

    SECTION("client_executor is released on destruction even while a stalled async builder retains state")
    {
        struct HoldingIconBuilder final : IconBuilder {
            LookupResult LookupExistingIcon(const VFSListingItem &, int) override { return {}; }
            void
            BuildRealIconAsync(const VFSListingItem &, int, BuildCallback _callback, const CancelChecker &) override
            {
                const std::lock_guard lock{mu};
                held_callback = std::move(_callback);
                cv.notify_all();
            }
            std::mutex mu;
            std::condition_variable cv;
            BuildCallback held_callback;
        };

        const auto builder = std::make_shared<HoldingIconBuilder>();
        std::weak_ptr<FakeExecutor> weak_executor;
        {
            auto executor = std::make_shared<FakeExecutor>();
            weak_executor = executor;
            auto repo = std::make_unique<IconRepositoryImpl>(
                builder, std::make_unique<base::GCDLimitedConcurrentQueue>(1), std::move(executor));
            const auto item = CookListingItem();
            const auto key = repo->Register(item);
            repo->ScheduleIconProduction(key, item);
            {
                std::unique_lock lock{builder->mu};
                REQUIRE(builder->cv.wait_for(
                    lock, std::chrono::seconds{5}, [&] { return static_cast<bool>(builder->held_callback); }));
            }
            repo.reset();
        }
        CHECK(weak_executor.expired());

        // Firing the late builder callback after teardown must remain safe with a cleared executor.
        IconBuilder::BuildCallback cb;
        {
            std::lock_guard lock{builder->mu};
            cb = std::move(builder->held_callback);
        }
        REQUIRE(cb != nullptr);
        cb(CookSomeBuildResult());
    }

    SECTION("concurrent client_executor commit racing with destructor does not UAF")
    {
        const auto icon_builder = std::make_shared<FakeIconBuilder>();
        const auto br = CookSomeBuildResult();
        icon_builder->on_build = [br](const VFSListingItem &, int, const IconBuilder::CancelChecker &) {
            return IconBuilder::BuildResult{br};
        };

        auto executor = std::make_shared<FakeExecutor>();
        std::vector<std::function<void()>> queued;
        executor->on_execute = [&](std::function<void()> f) { queued.push_back(std::move(f)); };

        auto queue = std::make_unique<FakeLimitedConcurrentQueue>();
        queue->on_execute = [](const std::function<void()> &f) { f(); };

        auto repo = std::make_unique<IconRepositoryImpl>(icon_builder, std::move(queue), executor);
        const auto item = CookListingItem();
        const auto key = repo->Register(item);
        repo->ScheduleIconProduction(key, item);
        REQUIRE(queued.size() == 1);

        std::thread runner([block = std::move(queued.front())] { block(); });
        repo.reset();
        runner.join();
    }
}

TEST_CASE("IconRepositoryImpl reschedules production when SetPxSize changes")
{
    const auto icon_builder = std::make_shared<FakeIconBuilder>();
    std::vector<int> built_px_sizes;
    icon_builder->on_build = [&](const VFSListingItem &, int _px_size, const IconBuilder::CancelChecker &) {
        built_px_sizes.push_back(_px_size);
        IconBuilder::BuildResult br;
        br.filetype = [[NSImage alloc] initWithSize:NSMakeSize(_px_size / 2.0, _px_size / 2.0)];
        return br;
    };

    const auto executor = std::make_shared<FakeExecutor>();
    executor->on_execute = [](const std::function<void()> &f) { f(); };
    auto queue = std::make_unique<FakeLimitedConcurrentQueue>();
    queue->on_execute = [](const std::function<void()> &f) { f(); };

    IconRepositoryImpl repository{icon_builder, std::move(queue), executor};
    const auto item = CookListingItem();
    const auto key = repository.Register(item);

    repository.ScheduleIconProduction(key, item);
    REQUIRE(built_px_sizes == std::vector<int>{32});

    // Redundant ScheduleIconProduction at the same pixel size does not rebuild.
    repository.ScheduleIconProduction(key, item);
    CHECK(built_px_sizes == std::vector<int>{32});

    // Switching pixel size (e.g. List -> Gallery) triggers fresh production at the new size.
    repository.SetPxSize(128);
    repository.ScheduleIconProduction(key, item);
    CHECK(built_px_sizes == std::vector<int>{32, 128});
    CHECK(repository.AvailableIconForSlot(key).size.width == 64.0);
}

TEST_CASE("IconRepositoryImpl coalesces rapid background completions into a single executor flush")
{
    struct AsyncFakeIconBuilder final : IconBuilder {
        LookupResult LookupExistingIcon(const VFSListingItem &, int) override { return {}; }
        void BuildRealIconAsync(const VFSListingItem &, int, BuildCallback _callback, const CancelChecker &) override
        {
            callbacks.emplace_back(std::move(_callback));
        }
        std::vector<BuildCallback> callbacks;
    };

    const auto builder = std::make_shared<AsyncFakeIconBuilder>();
    const auto executor = std::make_shared<FakeExecutor>();
    std::vector<std::function<void()>> pending_ui_flushes;
    executor->on_execute = [&](std::function<void()> f) { pending_ui_flushes.emplace_back(std::move(f)); };

    auto queue = std::make_unique<FakeLimitedConcurrentQueue>();
    queue->on_execute = [](const std::function<void()> &f) { f(); };

    IconRepositoryImpl repository{builder, std::move(queue), executor};
    std::vector<IconRepository::SlotKey> updated_keys;
    repository.SetUpdateCallback([&](IconRepository::SlotKey _key, NSImage *) { updated_keys.push_back(_key); });

    const auto item = CookListingItem();
    std::vector<IconRepository::SlotKey> keys;
    for( int i = 0; i < 4; ++i ) {
        keys.push_back(repository.Register(item));
        repository.ScheduleIconProduction(keys.back(), item);
    }
    REQUIRE(builder->callbacks.size() == 4);

    // Fire all 4 background completions before the main executor runs: they must coalesce into ONE flush.
    for( auto &cb : builder->callbacks )
        cb(CookSomeBuildResult());
    CHECK(executor->execute_calls == 1);
    REQUIRE(pending_ui_flushes.size() == 1);

    pending_ui_flushes.front()();
    CHECK(updated_keys == keys);
    for( const auto key : keys )
        CHECK(repository.AvailableIconForSlot(key) != nil);
}

TEST_CASE("IconRepositoryImpl async concurrency pumps next queued item on completion without blocking threads")
{
    struct AsyncPumpBuilder final : IconBuilder {
        LookupResult LookupExistingIcon(const VFSListingItem &, int) override { return {}; }
        void
        BuildRealIconAsync(const VFSListingItem &_item, int, BuildCallback _callback, const CancelChecker &) override
        {
            {
                const std::lock_guard lock{mu};
                started_sizes.push_back(_item.Size());
                callbacks.emplace_back(std::move(_callback));
            }
            cv.notify_all();
        }
        std::mutex mu;
        std::condition_variable cv;
        std::vector<uint64_t> started_sizes;
        std::vector<BuildCallback> callbacks;
    };

    const auto builder = std::make_shared<AsyncPumpBuilder>();
    const auto executor = std::make_shared<FakeExecutor>();
    auto queue = std::make_unique<base::GCDLimitedConcurrentQueue>(1);
    auto *const queue_ptr = queue.get();
    IconRepositoryImpl repository{builder, std::move(queue), executor};

    const auto item1 = CookListingItem(1, 10, S_IFREG | 0644);
    const auto item2 = CookListingItem(2, 10, S_IFREG | 0644);
    const auto item3 = CookListingItem(3, 10, S_IFREG | 0644);
    const auto k1 = repository.Register(item1);
    const auto k2 = repository.Register(item2);
    const auto k3 = repository.Register(item3);

    repository.ScheduleIconProduction(k1, item1);
    {
        std::unique_lock lock{builder->mu};
        REQUIRE(builder->cv.wait_for(lock, std::chrono::seconds{5}, [&] { return builder->callbacks.size() == 1; }));
    }

    // Queue two more items while concurrency=1 slot is occupied by item1's async request.
    repository.ScheduleIconProduction(k2, item2);
    repository.ScheduleIconProduction(k3, item3);
    CHECK(queue_ptr->QueueLength() == 2);

    // Completing item1 asynchronously must immediately pump item3 (LIFO), then completing item3 pumps item2.
    IconBuilder::BuildCallback cb1;
    {
        const std::lock_guard lock{builder->mu};
        cb1 = std::move(builder->callbacks[0]);
    }
    cb1(CookSomeBuildResult());
    {
        std::unique_lock lock{builder->mu};
        REQUIRE(builder->cv.wait_for(lock, std::chrono::seconds{5}, [&] { return builder->callbacks.size() == 2; }));
    }

    IconBuilder::BuildCallback cb2;
    {
        const std::lock_guard lock{builder->mu};
        cb2 = std::move(builder->callbacks[1]);
    }
    cb2(CookSomeBuildResult());
    {
        std::unique_lock lock{builder->mu};
        REQUIRE(builder->cv.wait_for(lock, std::chrono::seconds{5}, [&] { return builder->callbacks.size() == 3; }));
    }

    IconBuilder::BuildCallback cb3;
    {
        const std::lock_guard lock{builder->mu};
        cb3 = std::move(builder->callbacks[2]);
        CHECK(builder->started_sizes == std::vector<uint64_t>{1, 3, 2});
    }
    cb3(CookSomeBuildResult());
}

TEST_CASE("IconBuilderImpl skips QL lookup and background scheduling for EF_NO_XATTRS regular files")
{
    struct FakeNativeHost final : VFSHost {
        FakeNativeHost() : VFSHost("/", nullptr, "fake_native") {}
        bool IsNativeFS() const noexcept override { return true; }
        VFSConfiguration Configuration() const override { return VFSHost::DummyHost()->Configuration(); }
    };
    struct SpyQLCache final : QLThumbnailsCache {
        int lookup_calls = 0;
        NSImage *ThumbnailIfHas(const std::string &, int) override
        {
            ++lookup_calls;
            return nil;
        }
        void ProduceThumbnailAsync(const std::string &,
                                   int,
                                   const std::optional<FileStateHint> &,
                                   ThumbnailCallback _cb) override
        {
            _cb(nil);
        }
    };
    struct SpyWorkspaceCache final : WorkspaceIconsCache {
        int lookup_calls = 0;
        int produce_calls = 0;
        NSImage *IconIfHas(const std::string &) override
        {
            ++lookup_calls;
            return nil;
        }
        NSImage *ProduceIcon(const std::string &) override
        {
            ++produce_calls;
            return nil;
        }
    };
    struct FakeExtCache final : WorkspaceExtensionIconsCache {
        NSImage *icon_32 = [[NSImage alloc] initWithSize:NSMakeSize(16, 16)];
        NSImage *generic_file = [[NSImage alloc] initWithSize:NSMakeSize(16, 16)];
        NSImage *generic_dir = [[NSImage alloc] initWithSize:NSMakeSize(16, 16)];
        NSImage *CachedIconForExtension(std::string_view _ext) const override { return _ext == "cpp" ? icon_32 : nil; }
        NSImage *ExactCachedIconForExtension(std::string_view _ext, int _px) const override
        {
            return (_ext == "cpp" && _px <= 32) ? icon_32 : nil;
        }
        NSImage *IconForExtension(std::string_view _ext) override { return _ext == "cpp" ? icon_32 : nil; }
        NSImage *GenericFileIcon() const override { return generic_file; }
        NSImage *GenericFolderIcon() const override { return generic_dir; }
    };
    struct FakeVFSThumbCache final : QLVFSThumbnailsCache {
        NSImage *ThumbnailIfHas(const std::string &, VFSHost &, int) override { return nil; }
        void ProduceThumbnailAsync(const std::string &, VFSHost &, int, ThumbnailCallback _cb) override { _cb(nil); }
    };
    struct FakeBundleCache final : VFSBundleIconsCache {
        NSImage *IconIfHas(const std::string &, VFSHost &) override { return nil; }
        NSImage *ProduceIcon(const std::string &, VFSHost &) override { return nil; }
    };
    struct FakeWhitelist final : ExtensionsWhitelist {
        bool AllowExtension(std::string_view _ext) const override { return _ext == "png"; }
    };

    const auto host = std::make_shared<FakeNativeHost>();
    const auto ql_cache = std::make_shared<SpyQLCache>();
    const auto ws_cache = std::make_shared<SpyWorkspaceCache>();
    const auto ext_cache = std::make_shared<FakeExtCache>();
    const auto vfs_thumb = std::make_shared<FakeVFSThumbCache>();
    const auto vfs_bundle = std::make_shared<FakeBundleCache>();
    const auto whitelist = std::make_shared<FakeWhitelist>();

    const auto builder =
        std::make_shared<IconBuilderImpl>(ql_cache, ws_cache, ext_cache, vfs_thumb, vfs_bundle, whitelist);

    auto make_native_item =
        [&](const std::string &_name, mode_t _mode, uint8_t _type, uint32_t _flags, bool _no_xattrs) -> VFSListingItem {
        nc::vfs::ListingInput l;
        l.directories[0] = "/tmp/";
        l.hosts[0] = host;
        l.filenames.emplace_back(_name);
        l.unix_modes.emplace_back(_mode);
        l.unix_types.emplace_back(_type);
        l.sizes.insert(0, 128);
        l.mtimes.insert(0, 1700000000);
        l.unix_flags.insert(0, _flags);
        if( _no_xattrs )
            l.no_xattrs = {true};
        return VFSListing::Build(std::move(l))->Item(0);
    };

    // 1. Native regular file with EF_NO_XATTRS and exact cached extension icon: final hit, zero QL/WS locks,
    //    and IconRepositoryImpl::ScheduleIconProduction skips background scheduling completely.
    const auto plain_cpp = make_native_item("main.cpp", S_IFREG | 0644, DT_REG, 0, true);
    const auto lr_final = builder->LookupExistingIcon(plain_cpp, 32);
    CHECK(lr_final.filetype == ext_cache->icon_32);
    CHECK(lr_final.is_final == true);
    CHECK(ql_cache->lookup_calls == 0);
    CHECK(ws_cache->lookup_calls == 0);

    const auto executor = std::make_shared<FakeExecutor>();
    auto queue = std::make_unique<FakeLimitedConcurrentQueue>();
    auto *const queue_ptr = queue.get();
    IconRepositoryImpl repo{builder, std::move(queue), executor};
    const auto slot = repo.Register(plain_cpp);
    CHECK(repo.AvailableIconForSlot(slot) == ext_cache->icon_32);
    repo.ScheduleIconProduction(slot, plain_cpp);
    CHECK(queue_ptr->execute_calls == 0);

    // 2. Same file at 256px (only 32px bucket cached): placeholder returned, NOT final, must schedule build.
    const auto lr_upsize = builder->LookupExistingIcon(plain_cpp, 256);
    CHECK(lr_upsize.filetype == ext_cache->icon_32);
    CHECK(lr_upsize.is_final == false);
    CHECK(ql_cache->lookup_calls == 0);

    // 3. Regular file without EF_NO_XATTRS (might have custom icon/alias): NOT final, QL still skipped.
    const auto xattr_cpp = make_native_item("custom.cpp", S_IFREG | 0644, DT_REG, 0, false);
    const auto lr_xattr = builder->LookupExistingIcon(xattr_cpp, 32);
    CHECK(lr_xattr.is_final == false);
    CHECK(ql_cache->lookup_calls == 0);

    // 4. Directory (.app bundle), symlink, locked file, hidden file: NEVER final, QL skipped.
    CHECK_FALSE(builder->LookupExistingIcon(make_native_item("Foo.app", S_IFDIR | 0755, DT_DIR, 0, true), 32).is_final);
    CHECK_FALSE(
        builder->LookupExistingIcon(make_native_item("link.cpp", S_IFREG | 0644, DT_LNK, 0, true), 32).is_final);
    CHECK_FALSE(
        builder->LookupExistingIcon(make_native_item("lock.cpp", S_IFREG | 0644, DT_REG, UF_IMMUTABLE, true), 32)
            .is_final);
    CHECK_FALSE(
        builder->LookupExistingIcon(make_native_item("hid.cpp", S_IFREG | 0644, DT_REG, UF_HIDDEN, true), 32).is_final);
    CHECK(ql_cache->lookup_calls == 0);

    // 5. QL-whitelisted image DOES query QL cache and is NOT final.
    const auto img = make_native_item("photo.png", S_IFREG | 0644, DT_REG, 0, true);
    CHECK_FALSE(builder->LookupExistingIcon(img, 32).is_final);
    CHECK(ql_cache->lookup_calls == 1);
}

TEST_CASE("RequestTimeoutManager releases cancelled entries immediately and fires expired timeouts")
{
    detail::RequestTimeoutManager mgr{std::chrono::milliseconds{15}};

    // Register + immediate Unregister releases captured objects right away without waiting for timeout.
    auto sentinel = std::make_shared<int>(42);
    const std::weak_ptr<int> weak_sentinel = sentinel;
    const uint64_t t1 = mgr.Register(std::chrono::seconds{60}, [s = std::move(sentinel)] { (void)s; });
    CHECK(mgr.ActiveCount() == 1);
    CHECK_FALSE(weak_sentinel.expired());
    mgr.Unregister(t1);
    CHECK(mgr.ActiveCount() == 0);
    CHECK(weak_sentinel.expired());

    // Uncancelled entry fires when its deadline elapses.
    std::mutex mu;
    std::condition_variable cv;
    bool fired = false;
    const uint64_t t2 = mgr.Register(std::chrono::milliseconds{25}, [&] {
        {
            const std::lock_guard lock{mu};
            fired = true;
        }
        cv.notify_all();
    });
    REQUIRE(t2 != 0);
    {
        std::unique_lock lock{mu};
        REQUIRE(cv.wait_for(lock, std::chrono::seconds{5}, [&] { return fired; }));
    }
    CHECK(mgr.ActiveCount() == 0);
}

TEST_CASE("QLVFSThumbnailsCacheImpl decodes direct images in memory and coalesces in-flight waiters")
{
    // Encode a small 64x48 PNG entirely in memory.
    std::vector<uint8_t> png_bytes;
    {
        constexpr size_t w = 64;
        constexpr size_t h = 48;
        std::vector<uint8_t> pixels(w * h * 4, 200);
        const CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
        REQUIRE(cs != nullptr);
        const CGContextRef ctx =
            CGBitmapContextCreate(pixels.data(), w, h, 8, w * 4, cs, kCGImageAlphaPremultipliedLast);
        REQUIRE(ctx != nullptr);
        const CGImageRef img = CGBitmapContextCreateImage(ctx);
        REQUIRE(img != nullptr);
        NSMutableData *const data = [NSMutableData data];
        const CGImageDestinationRef dest = CGImageDestinationCreateWithData(
            (__bridge CFMutableDataRef)data, (__bridge CFStringRef)UTTypePNG.identifier, 1, nullptr);
        REQUIRE(dest != nullptr);
        CGImageDestinationAddImage(dest, img, nullptr);
        REQUIRE(CGImageDestinationFinalize(dest));
        png_bytes.assign(static_cast<const uint8_t *>(data.bytes),
                         static_cast<const uint8_t *>(data.bytes) + data.length);
        CFRelease(dest);
        CGImageRelease(img);
        CGContextRelease(ctx);
        CGColorSpaceRelease(cs);
    }

    struct GatedMemFile final : VFSFile {
        GatedMemFile(std::string_view _p,
                     const VFSHostPtr &_h,
                     const std::vector<uint8_t> &_bytes,
                     std::mutex &_mu,
                     std::condition_variable &_cv,
                     bool &_entered,
                     bool &_release)
            : VFSFile(_p, _h), bytes(_bytes), mu(_mu), cv(_cv), entered(_entered), release(_release)
        {
        }
        std::expected<void, nc::Error> Open(unsigned long, const VFSCancelChecker &) override
        {
            opened = true;
            return {};
        }
        bool IsOpened() const override { return opened; }
        std::expected<void, nc::Error> Close() override
        {
            opened = false;
            return {};
        }
        ReadParadigm GetReadParadigm() const override { return ReadParadigm::Sequential; }
        std::expected<uint64_t, nc::Error> Pos() const override { return pos; }
        std::expected<uint64_t, nc::Error> Size() const override { return bytes.size(); }
        bool Eof() const override { return pos >= bytes.size(); }
        std::expected<size_t, nc::Error> Read(void *_buf, size_t _sz) override
        {
            {
                std::unique_lock lock{mu};
                entered = true;
                cv.notify_all();
                cv.wait(lock, [&] { return release; });
            }
            if( pos >= bytes.size() )
                return 0;
            const size_t n = std::min(_sz, bytes.size() - pos);
            std::memcpy(_buf, bytes.data() + pos, n);
            pos += n;
            return n;
        }
        const std::vector<uint8_t> &bytes;
        std::mutex &mu;
        std::condition_variable &cv;
        bool &entered;
        bool &release;
        size_t pos = 0;
        bool opened = false;
    };

    struct GatedMemHost final : VFSHost {
        GatedMemHost(std::vector<uint8_t> _bytes) : VFSHost("/mem", nullptr, "gated_mem"), bytes(std::move(_bytes)) {}
        VFSConfiguration Configuration() const override { return VFSHost::DummyHost()->Configuration(); }
        std::expected<std::shared_ptr<VFSFile>, nc::Error> CreateFile(std::string_view _path,
                                                                      const VFSCancelChecker &) override
        {
            ++create_file_calls;
            return std::make_shared<GatedMemFile>(_path, SharedPtr(), bytes, mu, cv, entered, release);
        }
        std::vector<uint8_t> bytes;
        std::atomic_int create_file_calls{0};
        std::mutex mu;
        std::condition_variable cv;
        bool entered = false;
        bool release = false;
    };

    const auto host = std::make_shared<GatedMemHost>(std::move(png_bytes));
    // Passing nullptr temp storage proves direct image extensions decode purely in memory with no disk temp file.
    QLVFSThumbnailsCacheImpl cache{nullptr};

    std::mutex res_mu;
    std::condition_variable res_cv;
    NSImage *img1 = nil;
    NSImage *img2 = nil;
    int finished = 0;

    std::thread t1([&] {
        cache.ProduceThumbnailAsync("/photo.png", *host, 32, [&](NSImage *_img) {
            {
                const std::lock_guard lock{res_mu};
                img1 = _img;
                ++finished;
            }
            res_cv.notify_all();
        });
    });

    // Wait until t1 is inside Read() so t2 coalesces onto the in-flight request.
    {
        std::unique_lock lock{host->mu};
        REQUIRE(host->cv.wait_for(lock, std::chrono::seconds{5}, [&] { return host->entered; }));
    }

    cache.ProduceThumbnailAsync("/photo.png", *host, 32, [&](NSImage *_img) {
        {
            const std::lock_guard lock{res_mu};
            img2 = _img;
            ++finished;
        }
        res_cv.notify_all();
    });

    {
        const std::lock_guard lock{host->mu};
        host->release = true;
    }
    host->cv.notify_all();
    t1.join();

    {
        std::unique_lock lock{res_mu};
        REQUIRE(res_cv.wait_for(lock, std::chrono::seconds{5}, [&] { return finished == 2; }));
    }

    CHECK(host->create_file_calls.load() == 1);
    REQUIRE(img1 != nil);
    CHECK(img2 == img1);
    CHECK(cache.ThumbnailIfHas("/photo.png", *host, 32) == img1);
}

TEST_CASE("ProduceThumbnailFromImageSource falls back to full decode when embedded thumbnail is smaller than px_size")
{
    // Build a 160x120 JPEG with an embedded thumbnail and verify large target sizes produce full-res bitmaps.
    constexpr size_t w = 160;
    constexpr size_t h = 120;
    std::vector<uint8_t> pixels(w * h * 4, 180);
    const CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    REQUIRE(cs != nullptr);
    const CGContextRef ctx = CGBitmapContextCreate(pixels.data(), w, h, 8, w * 4, cs, kCGImageAlphaPremultipliedLast);
    REQUIRE(ctx != nullptr);
    const CGImageRef cg_img = CGBitmapContextCreateImage(ctx);
    REQUIRE(cg_img != nullptr);

    NSMutableData *const jpeg_data = [NSMutableData data];
    const CGImageDestinationRef dest = CGImageDestinationCreateWithData(
        (__bridge CFMutableDataRef)jpeg_data, (__bridge CFStringRef)UTTypeJPEG.identifier, 1, nullptr);
    REQUIRE(dest != nullptr);
    NSDictionary *const dest_props = @{
        (__bridge NSString *)kCGImageDestinationEmbedThumbnail: @YES,
        (__bridge NSString *)kCGImageDestinationLossyCompressionQuality: @0.9,
    };
    CGImageDestinationAddImage(dest, cg_img, (__bridge CFDictionaryRef)dest_props);
    REQUIRE(CGImageDestinationFinalize(dest));
    CFRelease(dest);
    CGImageRelease(cg_img);
    CGContextRelease(ctx);
    CGColorSpaceRelease(cs);

    const CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)jpeg_data, nullptr);
    REQUIRE(source != nullptr);

    NSImage *const small_thumb = detail::ProduceThumbnailFromImageSource(source, 32);
    REQUIRE(small_thumb != nil);
    CHECK(small_thumb.size.width == Catch::Approx(32.0));
    CHECK(small_thumb.size.height == Catch::Approx(24.0));

    NSImage *const large_thumb = detail::ProduceThumbnailFromImageSource(source, 128);
    REQUIRE(large_thumb != nil);
    CHECK(large_thumb.size.width == Catch::Approx(128.0));
    CHECK(large_thumb.size.height == Catch::Approx(96.0));
    NSRect r128 = NSMakeRect(0, 0, 128, 96);
    const CGImageRef cg128 = [large_thumb CGImageForProposedRect:&r128
                                                         context:nil
                                                           hints:@{NSImageHintCTM: [NSAffineTransform transform]}];
    REQUIRE(cg128 != nullptr);
    CHECK(std::max(CGImageGetWidth(cg128), CGImageGetHeight(cg128)) == 128);
    CHECK(detail::ShouldFallbackToFullImageDecode(source, 64, 128));

    CFRelease(source);
}

TEST_CASE("ProduceThumbnailFromImageSource avoids full re-decode on natively small images")
{
    // Build a 32x32 PNG and request a 256px thumbnail: native max dimension (32) <= returned thumbnail (32),
    // so ShouldFallbackToFullImageDecode must be false while still producing a valid scaled NSImage.
    constexpr size_t w = 32;
    constexpr size_t h = 32;
    std::vector<uint8_t> pixels(w * h * 4, 200);
    const CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    REQUIRE(cs != nullptr);
    const CGContextRef ctx = CGBitmapContextCreate(pixels.data(), w, h, 8, w * 4, cs, kCGImageAlphaPremultipliedLast);
    REQUIRE(ctx != nullptr);
    const CGImageRef cg_img = CGBitmapContextCreateImage(ctx);
    REQUIRE(cg_img != nullptr);

    NSMutableData *const png_data = [NSMutableData data];
    const CGImageDestinationRef dest = CGImageDestinationCreateWithData(
        (__bridge CFMutableDataRef)png_data, (__bridge CFStringRef)UTTypePNG.identifier, 1, nullptr);
    REQUIRE(dest != nullptr);
    CGImageDestinationAddImage(dest, cg_img, nullptr);
    REQUIRE(CGImageDestinationFinalize(dest));
    CFRelease(dest);
    CGImageRelease(cg_img);
    CGContextRelease(ctx);
    CGColorSpaceRelease(cs);

    const CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)png_data, nullptr);
    REQUIRE(source != nullptr);

    CHECK_FALSE(detail::ShouldFallbackToFullImageDecode(source, 32, 256));
    NSImage *const img = detail::ProduceThumbnailFromImageSource(source, 256);
    REQUIRE(img != nil);
    CHECK(img.size.width == Catch::Approx(256.0));
    CHECK(img.size.height == Catch::Approx(256.0));

    CFRelease(source);
}

TEST_CASE("QLVFSThumbnailsCacheImpl cleans up in_flight entry and notifies waiters on exception")
{
    struct ThrowingFile final : VFSFile {
        ThrowingFile(std::string_view _p,
                     const VFSHostPtr &_h,
                     std::mutex &_mu,
                     std::condition_variable &_cv,
                     bool &_entered,
                     bool &_release)
            : VFSFile(_p, _h), mu(_mu), cv(_cv), entered(_entered), release(_release)
        {
        }
        std::expected<void, nc::Error> Open(unsigned long, const VFSCancelChecker &) override
        {
            opened = true;
            return {};
        }
        bool IsOpened() const override { return opened; }
        std::expected<void, nc::Error> Close() override
        {
            opened = false;
            return {};
        }
        ReadParadigm GetReadParadigm() const override { return ReadParadigm::Sequential; }
        std::expected<uint64_t, nc::Error> Pos() const override { return 0; }
        std::expected<uint64_t, nc::Error> Size() const override { return 16; }
        bool Eof() const override { return false; }
        std::expected<size_t, nc::Error> Read(void *, size_t) override
        {
            {
                std::unique_lock lock{mu};
                entered = true;
                cv.notify_all();
                cv.wait(lock, [&] { return release; });
            }
            throw std::runtime_error("simulated VFS read failure");
        }
        std::mutex &mu;
        std::condition_variable &cv;
        bool &entered;
        bool &release;
        bool opened = false;
    };

    struct ThrowingHost final : VFSHost {
        ThrowingHost() : VFSHost("/throw", nullptr, "throwing_vfs") {}
        VFSConfiguration Configuration() const override { return VFSHost::DummyHost()->Configuration(); }
        std::expected<std::shared_ptr<VFSFile>, nc::Error> CreateFile(std::string_view _path,
                                                                      const VFSCancelChecker &) override
        {
            const int call = ++create_calls;
            if( call == 1 )
                return std::make_shared<ThrowingFile>(_path, SharedPtr(), mu, cv, entered, release);
            return std::unexpected(nc::Error{nc::Error::POSIX, ENOENT});
        }
        std::atomic_int create_calls{0};
        std::mutex mu;
        std::condition_variable cv;
        bool entered = false;
        bool release = false;
    };

    const auto host = std::make_shared<ThrowingHost>();
    QLVFSThumbnailsCacheImpl cache{nullptr};

    std::mutex res_mu;
    std::condition_variable res_cv;
    int finished = 0;
    int non_nil = 0;

    std::thread t1([&] {
        cache.ProduceThumbnailAsync("/bad.png", *host, 32, [&](NSImage *_img) {
            {
                const std::lock_guard lock{res_mu};
                ++finished;
                if( _img != nil )
                    ++non_nil;
            }
            res_cv.notify_all();
        });
    });

    {
        std::unique_lock lock{host->mu};
        REQUIRE(host->cv.wait_for(lock, std::chrono::seconds{5}, [&] { return host->entered; }));
    }

    // Coalesce a second waiter while the first is about to throw.
    cache.ProduceThumbnailAsync("/bad.png", *host, 32, [&](NSImage *_img) {
        {
            const std::lock_guard lock{res_mu};
            ++finished;
            if( _img != nil )
                ++non_nil;
        }
        res_cv.notify_all();
    });

    {
        const std::lock_guard lock{host->mu};
        host->release = true;
    }
    host->cv.notify_all();
    t1.join();

    {
        std::unique_lock lock{res_mu};
        REQUIRE(res_cv.wait_for(lock, std::chrono::seconds{5}, [&] { return finished == 2; }));
    }
    CHECK(non_nil == 0);

    // A subsequent request for the same key must NOT be stranded behind an orphaned in_flight entry.
    bool retry_called = false;
    cache.ProduceThumbnailAsync("/bad.png", *host, 32, [&](NSImage *_img) {
        retry_called = true;
        CHECK(_img == nil);
    });
    CHECK(retry_called);
    CHECK(host->create_calls.load() == 2);
}

TEST_CASE("IconBuilderImpl omits WorkspaceIconsCache FileStateHint for symlinks")
{
    struct RecordingWorkspaceCache final : WorkspaceIconsCache {
        using WorkspaceIconsCache::IconIfHas;
        using WorkspaceIconsCache::ProduceIcon;
        std::vector<std::optional<FileStateHint>> hints;
        NSImage *IconIfHas(const std::string &) override { return nil; }
        NSImage *ProduceIcon(const std::string &) override { return nil; }
        NSImage *ProduceIcon(const std::string &, int, const std::optional<FileStateHint> &_hint) override
        {
            hints.push_back(_hint);
            return [[NSImage alloc] initWithSize:NSMakeSize(16, 16)];
        }
    };
    struct DummyExtCache final : WorkspaceExtensionIconsCache {
        using WorkspaceExtensionIconsCache::CachedIconForExtension;
        using WorkspaceExtensionIconsCache::GenericFileIcon;
        using WorkspaceExtensionIconsCache::GenericFolderIcon;
        using WorkspaceExtensionIconsCache::IconForExtension;
        NSImage *CachedIconForExtension(std::string_view) const override { return nil; }
        NSImage *IconForExtension(std::string_view) override { return nil; }
        NSImage *GenericFileIcon() const override { return nil; }
        NSImage *GenericFolderIcon() const override { return nil; }
    };
    struct DummyNativeHost final : VFSHost {
        DummyNativeHost() : VFSHost("/", nullptr, "native_stub") {}
        VFSConfiguration Configuration() const override { return VFSHost::DummyHost()->Configuration(); }
        bool IsNativeFS() const noexcept override { return true; }
    };
    struct DummyWhitelist final : ExtensionsWhitelist {
        bool AllowExtension(std::string_view) const override { return false; }
    };

    const auto ws_cache = std::make_shared<RecordingWorkspaceCache>();
    const auto ext_cache = std::make_shared<DummyExtCache>();
    const auto whitelist = std::make_shared<DummyWhitelist>();
    IconBuilderImpl builder{nullptr, ws_cache, ext_cache, nullptr, nullptr, whitelist, 1024, 1024};

    const auto host = std::make_shared<DummyNativeHost>();
    nc::vfs::ListingInput input;
    input.directories[0] = "/dir/";
    input.hosts[0] = host;
    input.filenames = {"link_item", "dir_item"};
    input.unix_modes = {S_IFLNK | 0777, S_IFDIR | 0755};
    input.unix_types = {DT_LNK, DT_DIR};
    input.symlinks.reset(nc::base::variable_container<>::type::sparse);
    input.symlinks.insert(0, "/target");
    input.sizes.insert(0, 7);
    input.sizes.insert(1, std::numeric_limits<uint64_t>::max());
    input.mtimes.insert(0, 1000);
    input.mtimes.insert(1, 2000);
    input.unix_flags.insert(0, 0);
    input.unix_flags.insert(1, 0);
    const auto listing = VFSListing::Build(std::move(input));

    bool cb1 = false;
    builder.BuildRealIconAsync(listing->Item(0), 32, [&](IconBuilder::BuildResult) { cb1 = true; }, {});
    REQUIRE(cb1);
    bool cb2 = false;
    builder.BuildRealIconAsync(listing->Item(1), 32, [&](IconBuilder::BuildResult) { cb2 = true; }, {});
    REQUIRE(cb2);

    REQUIRE(ws_cache->hints.size() == 2);
    CHECK_FALSE(ws_cache->hints[0].has_value()); // symlink -> nullopt so stat() resolves target
    REQUIRE(ws_cache->hints[1].has_value());     // directory -> hint with size normalized to 0
    CHECK(ws_cache->hints[1]->size == 0);
    CHECK(S_ISDIR(ws_cache->hints[1]->mode));
}

static IconBuilder::BuildResult CookSomeBuildResult()
{
    IconBuilder::BuildResult br;
    br.thumbnail = [[NSImage alloc] init];
    br.filetype = [[NSImage alloc] init];
    return br;
}

static VFSListingItem CookListingItem()
{
    return CookListingItem(1234, 4567, 2467);
}

static VFSListingItem CookListingItem(uint64_t _size, time_t _mtime, mode_t _mode)
{
    nc::vfs::ListingInput l;
    l.directories[0] = "/DOESN'T MATTER/";
    l.hosts[0] = VFSHost::DummyHost();
    l.filenames.emplace_back("SOME FILENAME");
    l.unix_modes.emplace_back(_mode);
    l.unix_types.emplace_back(0);
    l.sizes.insert(0, _size);
    l.mtimes.insert(0, _mtime);

    const auto listing = VFSListing::Build(std::move(l));
    return listing->Item(0);
}
