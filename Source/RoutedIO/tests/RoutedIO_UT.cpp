// Copyright (C) 2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "FakeHelper.h"
#include "../source/Internal.h"
#include <RoutedIO/RoutedIO.h>
#include <catch2/catch_all.hpp>
#include <atomic>
#include <chrono>
#include <deque>
#include <mutex>
#include <optional>
#include <string>
#include <thread>
#include <vector>

#define PREFIX "nc::routedio::RoutedIO "

using namespace nc::routedio;
using namespace nc::routedio::tests;
using namespace std::chrono_literals;

namespace {

// What the fake platform reports.
struct Script {
    bool sandboxed = false;
    bool authenticate = true;
    DaemonServiceStatus status = DaemonServiceStatus::Enabled;
    // Results of successive RegisterDaemonService() calls; the last one repeats.
    std::deque<DaemonServiceResult> register_results = {{.ok = true, .status = DaemonServiceStatus::Enabled}};
    // Mode the helper switches to after a (re-)registration, emulating launchd starting a fresh binary.
    std::optional<FakeHelper::Mode> mode_after_register;
    std::optional<FakeHelper::Mode> mode_after_unregister;
};

// Scripted SMAppService / authorization / launchd behaviour, backed by an in-process FakeHelper.
class FakeBackend : public RoutedIOBackend
{
public:
    explicit FakeBackend(FakeHelper &_helper) : m_Helper(_helper) {}

    Script &Configure() { return m_Script; }

    bool IsSandboxed() override { return m_Script.sandboxed; }

    DaemonServiceStatus QueryDaemonService() override
    {
        Log("query");
        return m_Script.status;
    }

    DaemonServiceResult RegisterDaemonService() override
    {
        Log("register");
        DaemonServiceResult result = m_Script.register_results.front();
        if( m_Script.register_results.size() > 1 )
            m_Script.register_results.pop_front();
        if( result.ok && m_Script.mode_after_register )
            m_Helper.SetMode(*m_Script.mode_after_register);
        return result;
    }

    DaemonServiceResult UnregisterDaemonService() override
    {
        Log("unregister");
        if( m_Script.mode_after_unregister )
            m_Helper.SetMode(*m_Script.mode_after_unregister);
        return {.ok = true, .status = DaemonServiceStatus::NotRegistered};
    }

    bool AuthenticateAsAdmin() override
    {
        Log("authenticate");
        return m_Script.authenticate;
    }

    xpc_connection_t CreateHelperConnection() override
    {
        Log("connect");
        return m_Helper.Connect();
    }

    void Sleep(std::chrono::milliseconds /*_duration*/) override { Log("sleep"); }

    HelperTimeouts Timeouts() override { return {.auth = 150ms, .heartbeat = 150ms, .exit = 150ms}; }

    std::vector<std::string> Calls() const
    {
        const std::lock_guard lock{m_Lock};
        return m_Calls;
    }

    size_t Count(const std::string &_call) const
    {
        const std::lock_guard lock{m_Lock};
        return std::ranges::count(m_Calls, _call);
    }

private:
    void Log(const std::string &_call)
    {
        const std::lock_guard lock{m_Lock};
        m_Calls.push_back(_call);
    }

    FakeHelper &m_Helper;
    Script m_Script;
    mutable std::mutex m_Lock;
    std::vector<std::string> m_Calls;
};

struct Fixture {
    FakeHelper helper;
    std::shared_ptr<FakeBackend> backend = std::make_shared<FakeBackend>(helper);
    std::unique_ptr<RoutedIO> routed = std::make_unique<RoutedIO>(backend);

    ~Fixture() { routed.reset(); } // disconnect before the helper goes away
};

} // namespace

TEST_CASE(PREFIX "TurnOn connects to a healthy helper without touching the registration")
{
    Fixture f;
    REQUIRE(f.routed->TurnOn());
    CHECK(f.routed->Enabled());
    CHECK_FALSE(f.routed->RequiresApproval());
    CHECK(f.backend->Count("register") == 0);
    CHECK(f.backend->Count("unregister") == 0);
    CHECK(f.helper.Count("auth") == 1);
    CHECK(f.helper.Count("heartbeat") == 1);
    CHECK(RoutedIOXPCInternal::Connection(*f.routed) != nullptr);

    // A second TurnOn is a no-op.
    REQUIRE(f.routed->TurnOn());
    CHECK(f.helper.Count("auth") == 1);
}

TEST_CASE(PREFIX "TurnOn registers the daemon when it is not registered yet")
{
    Fixture f;
    f.backend->Configure().status = DaemonServiceStatus::NotRegistered;
    REQUIRE(f.routed->TurnOn());
    CHECK(f.backend->Count("register") == 1);
    CHECK(f.routed->Enabled());
}

TEST_CASE(PREFIX "TurnOn reports that the daemon awaits approval")
{
    SECTION("already pending")
    {
        Fixture f;
        f.backend->Configure().status = DaemonServiceStatus::RequiresApproval;
        CHECK_FALSE(f.routed->TurnOn());
        CHECK(f.routed->RequiresApproval());
        CHECK(f.backend->Count("authenticate") == 0);
        CHECK(f.backend->Count("connect") == 0);
    }
    SECTION("after registering")
    {
        Fixture f;
        f.backend->Configure().status = DaemonServiceStatus::NotRegistered;
        f.backend->Configure().register_results = {{.ok = true, .status = DaemonServiceStatus::RequiresApproval}};
        CHECK_FALSE(f.routed->TurnOn());
        CHECK(f.routed->RequiresApproval());
        CHECK_FALSE(f.routed->Enabled());
    }
}

TEST_CASE(PREFIX "TurnOn stops when the user declines to authenticate")
{
    Fixture f;
    f.backend->Configure().authenticate = false;
    CHECK_FALSE(f.routed->TurnOn());
    CHECK_FALSE(f.routed->Enabled());
    CHECK(f.backend->Count("connect") == 0);
    CHECK(f.helper.Received().empty());
}

TEST_CASE(PREFIX "TurnOn is refused in a sandboxed process")
{
    FakeHelper helper;
    auto backend = std::make_shared<FakeBackend>(helper);
    backend->Configure().sandboxed = true;
    RoutedIO routed{backend};
    CHECK_FALSE(routed.TurnOn());
    CHECK(backend->Calls().empty());
}

TEST_CASE(PREFIX "TurnOn recovers from a helper that never answers by re-registering, without hanging")
{
    // Regression for the Admin Mode freeze: launchd kept the Mach port of a helper it could not
    // spawn, so the handshake never got a reply. TurnOn must time out, skip the pointless plain
    // register attempt and go straight to unregister + register.
    Fixture f;
    f.helper.SetMode(FakeHelper::Mode::Silent);
    f.backend->Configure().mode_after_unregister = FakeHelper::Mode::Healthy;

    const auto started = std::chrono::steady_clock::now();
    REQUIRE(f.routed->TurnOn());
    const auto elapsed = std::chrono::steady_clock::now() - started;

    CHECK(f.routed->Enabled());
    CHECK(elapsed < 3s);
    const std::vector<std::string> expected = {
        "query", "authenticate", "connect", "unregister", "sleep", "register", "connect"};
    CHECK(f.backend->Calls() == expected);
}

TEST_CASE(PREFIX "TurnOn treats a heartbeat timeout like a stuck helper")
{
    Fixture f;
    f.helper.SetMode(FakeHelper::Mode::SilentHeartbeat);
    f.backend->Configure().mode_after_unregister = FakeHelper::Mode::Healthy;

    REQUIRE(f.routed->TurnOn());
    CHECK(f.routed->Enabled());
    CHECK(f.backend->Count("register") == 1); // only the one inside the re-registration
    CHECK(f.backend->Count("unregister") == 1);
}

TEST_CASE(PREFIX "TurnOn retries a plain registration first when the helper is simply not running")
{
    // An immediate XPC error (nothing listening) is different from a timeout: launchd may just not
    // have bootstrapped the job yet, so a plain register is attempted before unregistering.
    Fixture f;
    f.helper.SetMode(FakeHelper::Mode::Drop);
    f.backend->Configure().mode_after_register = FakeHelper::Mode::Healthy;

    REQUIRE(f.routed->TurnOn());
    CHECK(f.routed->Enabled());
    CHECK(f.backend->Count("register") == 1);
    CHECK(f.backend->Count("unregister") == 0);
}

TEST_CASE(PREFIX "TurnOn asks an outdated helper to exit and re-registers the current one")
{
    Fixture f;
    f.helper.SetMode(FakeHelper::Mode::Outdated);
    f.backend->Configure().mode_after_unregister = FakeHelper::Mode::Healthy;

    REQUIRE(f.routed->TurnOn());
    CHECK(f.routed->Enabled());
    CHECK(f.helper.Count("exit") == 1);
    CHECK(f.backend->Count("unregister") == 1);
    CHECK(f.helper.Count("heartbeat") == 2);
}

TEST_CASE(PREFIX "TurnOn gives up after the re-registration attempts are exhausted")
{
    Fixture f;
    f.helper.SetMode(FakeHelper::Mode::Silent);
    f.backend->Configure().register_results = {
        {.ok = false, .status = DaemonServiceStatus::NotRegistered, .error = "nope"}};

    CHECK_FALSE(f.routed->TurnOn());
    CHECK_FALSE(f.routed->Enabled());
    CHECK(f.backend->Count("sleep") == 4);
    CHECK(f.backend->Count("register") == 4);
    CHECK(RoutedIOXPCInternal::Connection(*f.routed) == nullptr);
}

TEST_CASE(PREFIX "TurnOn reports approval required during the re-registration")
{
    Fixture f;
    f.helper.SetMode(FakeHelper::Mode::Silent);
    f.backend->Configure().register_results = {{.ok = true, .status = DaemonServiceStatus::RequiresApproval}};

    CHECK_FALSE(f.routed->TurnOn());
    CHECK(f.routed->RequiresApproval());
    CHECK(f.backend->Count("register") == 1);
}

TEST_CASE(PREFIX "TurnOn fails when the helper is still unreachable after re-registering")
{
    Fixture f;
    f.helper.SetMode(FakeHelper::Mode::Silent);
    CHECK_FALSE(f.routed->TurnOn());
    CHECK_FALSE(f.routed->Enabled());
    CHECK(f.backend->Count("unregister") == 1);
}

TEST_CASE(PREFIX "TurnOff drops the connection and forgets the authentication")
{
    Fixture f;
    REQUIRE(f.routed->TurnOn());
    f.routed->TurnOff();
    CHECK_FALSE(f.routed->Enabled());
    // Not authenticated any more - no new connection is made behind the user's back.
    CHECK(RoutedIOXPCInternal::Connection(*f.routed) == nullptr);
    CHECK(f.backend->Count("connect") == 1);

    // Turning it on again asks for the credentials again.
    REQUIRE(f.routed->TurnOn());
    CHECK(f.backend->Count("authenticate") == 2);
}

TEST_CASE(PREFIX "Connection reconnects after the helper went away")
{
    Fixture f;
    REQUIRE(f.routed->TurnOn());
    REQUIRE(f.routed->IsHelperAlive());

    f.helper.SetMode(FakeHelper::Mode::Drop);
    CHECK_FALSE(f.routed->IsHelperAlive());

    f.helper.SetMode(FakeHelper::Mode::Healthy);
    CHECK(f.routed->IsHelperAlive());
    CHECK(f.backend->Count("connect") == 2);
}

TEST_CASE(PREFIX "Concurrent RetainedConnection and TurnOff do not leak or resurrect connection")
{
    Fixture f;
    REQUIRE(f.routed->TurnOn());
    std::atomic<bool> stop{false};
    std::thread worker([&] {
        for( int i = 0; i < 64 && !stop.load(std::memory_order_relaxed); ++i ) {
            if( xpc_connection_t conn = RoutedIOXPCInternal::RetainedConnection(*f.routed) )
                xpc_release(conn);
        }
    });
    f.routed->TurnOff();
    stop.store(true, std::memory_order_relaxed);
    worker.join();
    CHECK_FALSE(f.routed->Enabled());
    CHECK(RoutedIOXPCInternal::Connection(*f.routed) == nullptr);
}
