// Copyright (C) 2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "Tests.h"
#include <NimbleCommander/Core/VFSInstanceManagerImpl.h>
#include <VFS/VFS.h>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <future>
#include <mutex>
#include <thread>

#define PREFIX "nc::core::VFSInstanceManagerImpl "

using namespace std::chrono_literals;

namespace VFSInstanceManagerImplTests {

static constexpr const char *g_Tag = "nc_test_blocking_vfs";

struct BlockingConfig {
    std::string name;
    [[nodiscard]] static const char *Tag() { return g_Tag; }
    [[nodiscard]] const char *Junction() const { return name.c_str(); }
    [[nodiscard]] const char *VerboseJunction() const { return name.c_str(); }
    bool operator==(const BlockingConfig &) const = default;
};

class BlockingHost final : public nc::vfs::Host
{
public:
    explicit BlockingHost(const BlockingConfig &_config) : Host(_config.name, nullptr, g_Tag), m_Config(_config) {}
    [[nodiscard]] VFSConfiguration Configuration() const override { return m_Config; }

private:
    VFSConfiguration m_Config;
};

// Restoring a host of this kind blocks until the test opens the gate, like a network connection that waits for
// the user to answer a password prompt.
struct Gate {
    std::mutex lock;
    std::condition_variable cv;
    bool open = false;
    int spawning = 0;

    void Open()
    {
        const auto guard = std::lock_guard{lock};
        open = true;
        cv.notify_all();
    }

    bool WaitForSpawning(int _count)
    {
        auto guard = std::unique_lock{lock};
        return cv.wait_for(guard, 5s, [&] { return spawning >= _count; });
    }
};

static Gate &TheGate()
{
    [[clang::no_destroy]] static Gate gate;
    return gate;
}

static void RegisterBlockingVFS()
{
    [[maybe_unused]] static const bool registered = [] {
        VFSMeta meta;
        meta.Tag = g_Tag;
        meta.SpawnWithConfig = [](const VFSHostPtr &, const VFSConfiguration &_config, VFSCancelChecker) {
            Gate &gate = TheGate();
            auto guard = std::unique_lock{gate.lock};
            ++gate.spawning;
            gate.cv.notify_all();
            gate.cv.wait(guard, [&] { return gate.open; });
            return std::make_shared<BlockingHost>(_config.Get<BlockingConfig>());
        };
        VFSFactory::Instance().RegisterVFS(std::move(meta));
        return true;
    }();
}

static void ResetGate()
{
    Gate &gate = TheGate();
    const auto guard = std::lock_guard{gate.lock};
    gate.open = false;
    gate.spawning = 0;
}

static nc::core::VFSInstanceManagerImpl &Manager()
{
    [[clang::no_destroy]] static nc::core::VFSInstanceManagerImpl mgr;
    return mgr;
}

TEST_CASE(PREFIX "restoring a host doesn't block other users of the manager")
{
    RegisterBlockingVFS();
    ResetGate();
    auto &mgr = Manager();

    nc::core::VFSInstanceManager::Promise promise;
    {
        const auto host = std::make_shared<BlockingHost>(BlockingConfig{"restore-unblocked"});
        promise = mgr.TameVFS(host);
    } // the host is gone, only the promise to restore it is left
    REQUIRE(promise);

    auto restored = std::async(std::launch::async, [&] { return mgr.RetrieveVFS(promise); });
    REQUIRE(TheGate().WaitForSpawning(1));

    // While the host is being restored, e.g. the main thread copies and destroys promises and reads titles.
    auto other = std::async(std::launch::async, [&] {
        // NOLINTNEXTLINE(performance-unnecessary-copy-initialization)
        const nc::core::VFSInstanceManager::Promise copy = promise;
        return mgr.GetVerboseVFSTitle(copy) + std::to_string(mgr.KnownVFSCount() > 0);
    });
    const bool other_finished = other.wait_for(2s) == std::future_status::ready;
    TheGate().Open(); // unblock everything before checking, so that a failure can't hang the test run
    CHECK(other_finished);
    CHECK(other.get() == "restore-unblocked1");

    const VFSHostPtr host = restored.get();
    REQUIRE(host);
    CHECK(mgr.RetrieveVFS(promise) == host); // alive now, returned without spawning
}

TEST_CASE(PREFIX "concurrent restorations of the same host yield a single instance")
{
    RegisterBlockingVFS();
    ResetGate();
    auto &mgr = Manager();

    nc::core::VFSInstanceManager::Promise promise;
    {
        const auto host = std::make_shared<BlockingHost>(BlockingConfig{"restore-concurrent"});
        promise = mgr.TameVFS(host);
    }
    REQUIRE(promise);

    auto first = std::async(std::launch::async, [&] { return mgr.RetrieveVFS(promise); });
    auto second = std::async(std::launch::async, [&] { return mgr.RetrieveVFS(promise); });
    const bool both_spawning = TheGate().WaitForSpawning(2);
    TheGate().Open();
    CHECK(both_spawning);

    const VFSHostPtr a = first.get();
    const VFSHostPtr b = second.get();
    REQUIRE(a);
    CHECK(a == b);
    CHECK(mgr.RetrieveVFS(promise) == a);
}

static void SelfMoveAssign(nc::core::VFSInstanceManager::Promise &_dst, nc::core::VFSInstanceManager::Promise &_src)
{
    _dst = std::move(_src);
}

TEST_CASE(PREFIX "promise self-assignment preserves the tracked instance")
{
    RegisterBlockingVFS();
    ResetGate();
    auto &mgr = Manager();

    nc::core::VFSInstanceManager::Promise promise;
    {
        const auto host = std::make_shared<BlockingHost>(BlockingConfig{"self-assign"});
        promise = mgr.TameVFS(host);
    }
    REQUIRE(promise);
    const uint64_t id = promise.id();

    auto &alias = promise;
    promise = alias;
    REQUIRE(promise);
    CHECK(promise.id() == id);
    CHECK(mgr.GetVerboseVFSTitle(promise) == "self-assign");

    SelfMoveAssign(promise, alias);
    REQUIRE(promise);
    CHECK(promise.id() == id);
    CHECK(mgr.GetVerboseVFSTitle(promise) == "self-assign");
}

} // namespace VFSInstanceManagerImplTests

#undef PREFIX
