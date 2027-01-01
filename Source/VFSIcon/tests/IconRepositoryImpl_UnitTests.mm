// Copyright (C) 2018-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include <VFSIcon/IconRepositoryImpl.h>
#include <VFSIcon/QLThumbnailsCacheImpl.h>
#include <VFS/VFSListingInput.h>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <mutex>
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
        });
        queue.Execute([&] {
            const std::lock_guard lock{mutex};
            executed.push_back(3);
        });
        REQUIRE(queue.QueueLength() == 2);
        CHECK(queue.EvictOldest());
        CHECK(queue.QueueLength() == 1);
        queue.Execute([&] {
            const std::lock_guard lock{mutex};
            executed.push_back(4);
        });

        {
            const std::lock_guard lock{mutex};
            allow_first_finish = true;
        }
        cv.notify_all();
    }

    // Block 2 (oldest awaiting) was evicted; blocks 1, 4 (LIFO newest), 3 ran.
    REQUIRE(executed == std::vector<int>{1, 4, 3});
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
        icon_builder->on_build = [br](const VFSListingItem &, int, const IconBuilder::CancelChecker &) { return br; };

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
        icon_builder->on_build = [br](const VFSListingItem &, int, const IconBuilder::CancelChecker &) { return br; };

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
