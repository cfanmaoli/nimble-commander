// Copyright (C) 2014-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include <Security/Security.h>
#include <Utility/SystemInformation.h>
#include <RoutedIO/RoutedIO.h>
#include <RoutedIO/Log.h>
#include <array>
#include <chrono>
#include <condition_variable>
#include <dispatch/dispatch.h>
#include <iostream>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <unistd.h>
#include "RoutedIOInterfaces.h"
#include "Internal.h"

namespace nc::routedio {

static PosixIOInterface &IODirectCreateProxy();
static PosixIOInterface &IOWrappedCreateProxy();

PosixIOInterface &RoutedIO::Direct = IODirectCreateProxy();
PosixIOInterface &RoutedIO::Default = IOWrappedCreateProxy();

static const char *g_HelperLabel = "info.filesmanager.Files.PrivilegedIOHelperV3";
static const char *g_HelperPlistName = "info.filesmanager.Files.PrivilegedIOHelperV3.plist";
static constexpr int64_t g_ExpectedHelperProtocolVersion = 5;
static constexpr std::string_view g_ExpectedHelperPathSuffix =
    "/Contents/Library/LaunchServices/info.filesmanager.Files.PrivilegedIOHelperV3";
static const char *g_LegacyHelperLabel = "info.filesmanager.Files.PrivilegedIOHelperV2";
static const char *g_LegacyPlistPath = "/Library/LaunchDaemons/info.filesmanager.Files.PrivilegedIOHelperV2.plist";
static const char *g_LegacyBinaryPath = "/Library/PrivilegedHelperTools/info.filesmanager.Files.PrivilegedIOHelperV2";

// backgroundtaskmanagementd coalesces userDataDidChange (~0.5s) and BTMStore persistence (~2-3s)
// asynchronously after unregisterWithCompletionHandler: fires. Calling register too soon or polling
// rapidly fails with "Job is not allowed to bootstrap". Space the retries out so BTM can finish
// committing the unregistered state before re-registering.
static constexpr std::array<std::chrono::milliseconds, 4> g_ReRegisterRetryDelays = {std::chrono::milliseconds{750},
                                                                                     std::chrono::milliseconds{1200},
                                                                                     std::chrono::milliseconds{2000},
                                                                                     std::chrono::milliseconds{3000}};

static const char *AuthRCToString(OSStatus _rc) noexcept;

// xpc_connection_send_message_with_reply_sync() has no timeout and blocks indefinitely in
// mach_msg2_trap if launchd cannot spawn the helper (for instance after a bundle update leaves a
// stale BTM UUID or launch constraint in launchd and launchd throttles respawns every 10s).
// Bound lifecycle/handshake replies so TurnOn() never hangs and can fall through to ReRegisterHelper().
xpc_object_t SendMessageWithReplyTimeout(xpc_connection_t _connection,
                                         xpc_object_t _message,
                                         std::chrono::milliseconds _timeout) noexcept
{
    if( !_connection || !_message )
        return nullptr;

    struct ReplyState {
        std::mutex lock;
        std::condition_variable cv;
        xpc_object_t reply = nullptr;
        bool completed = false;
        bool abandoned = false;
    };
    auto state = std::make_shared<ReplyState>();
    dispatch_queue_t reply_queue = dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0);

    xpc_connection_send_message_with_reply(_connection, _message, reply_queue, ^(xpc_object_t _reply) {
      {
          const std::lock_guard<std::mutex> guard(state->lock);
          if( !state->abandoned && _reply != nullptr )
              state->reply = xpc_retain(_reply);
          state->completed = true;
      }
      state->cv.notify_one();
    });

    std::unique_lock<std::mutex> lock(state->lock);
    if( !state->cv.wait_for(lock, _timeout, [&] { return state->completed; }) ) {
        state->abandoned = true;
        lock.unlock();
        Log::Warn("Timed out after {}ms waiting for reply from privileged helper", _timeout.count());
        return nullptr;
    }

    return state->reply;
}

namespace {

class SystemRoutedIOBackend final : public RoutedIOBackend
{
public:
    ~SystemRoutedIOBackend() override { ClearAuth(); }

    bool IsSandboxed() override { return nc::utility::IsThisProcessSandboxed(); }

    DaemonServiceStatus QueryDaemonService() override { return QueryDaemonServiceStatus(g_HelperPlistName); }

    DaemonServiceResult RegisterDaemonService() override
    {
        return nc::routedio::RegisterDaemonService(g_HelperPlistName);
    }

    DaemonServiceResult UnregisterDaemonService() override
    {
        return nc::routedio::UnregisterDaemonService(g_HelperPlistName);
    }

    bool AuthenticateAsAdmin() override
    {
        ClearAuth();

        // Request to auth as admin
        AuthorizationItem auth_rights_item = {
            .name = kAuthorizationRuleAuthenticateAsAdmin, .valueLength = 0, .value = nullptr, .flags = 0};
        const AuthorizationRights auth_rights = {.count = 1, .items = &auth_rights_item};

        // Provide a text prompt for the request
        std::string prompt = MessageAuthAsAdmin();
        AuthorizationItem auth_env_item = {
            .name = kAuthorizationEnvironmentPrompt, .valueLength = prompt.size(), .value = prompt.data(), .flags = 0};
        const AuthorizationEnvironment auth_env = {.count = 1, .items = &auth_env_item};

        // What to auth now
        const AuthorizationFlags flags =
            kAuthorizationFlagInteractionAllowed | kAuthorizationFlagPreAuthorize | kAuthorizationFlagExtendRights;

        AuthorizationRef auth_ref = nullptr;
        const OSStatus status = AuthorizationCreate(&auth_rights, &auth_env, flags, &auth_ref);
        if( status != errAuthorizationSuccess || auth_ref == nullptr ) {
            Log::Error("AuthorizationCreate() failed with the error: {}", AuthRCToString(status));
            return false;
        }

        AuthorizationExternalForm ext_form{};
        static_assert(sizeof(ext_form) == 32);
        if( const OSStatus ext_rc = AuthorizationMakeExternalForm(auth_ref, &ext_form);
            ext_rc != errAuthorizationSuccess ) {
            AuthorizationFree(auth_ref, kAuthorizationFlagDefaults);
            Log::Error("AuthorizationMakeExternalForm() failed with the error: {}", AuthRCToString(ext_rc));
            return false;
        }

        std::array<std::byte, 32> ext_bytes{};
        memcpy(ext_bytes.data(), &ext_form, sizeof(ext_form));
        {
            const std::lock_guard<std::mutex> lock(m_AuthLock);
            if( m_AuthRef != nullptr )
                AuthorizationFree(m_AuthRef, kAuthorizationFlagDefaults);
            m_AuthRef = auth_ref;
            m_AuthExternal = ext_bytes;
        }
        return true;
    }

    [[nodiscard]] std::optional<std::array<std::byte, 32>> ExternalizedAuth() const noexcept override
    {
        const std::lock_guard<std::mutex> lock(m_AuthLock);
        return m_AuthExternal;
    }

    void ClearAuth() noexcept override
    {
        AuthorizationRef old_ref = nullptr;
        {
            const std::lock_guard<std::mutex> lock(m_AuthLock);
            m_AuthExternal.reset();
            old_ref = m_AuthRef;
            m_AuthRef = nullptr;
        }
        if( old_ref != nullptr )
            AuthorizationFree(old_ref, kAuthorizationFlagDefaults);
    }

    xpc_connection_t CreateHelperConnection() override
    {
        return xpc_connection_create_mach_service(g_HelperLabel, nullptr, XPC_CONNECTION_MACH_SERVICE_PRIVILEGED);
    }

    void Sleep(std::chrono::milliseconds _duration) override { std::this_thread::sleep_for(_duration); }

    HelperTimeouts Timeouts() override { return {}; }

private:
    mutable std::mutex m_AuthLock;
    AuthorizationRef m_AuthRef = nullptr;
    std::optional<std::array<std::byte, 32>> m_AuthExternal;
};

} // namespace

std::shared_ptr<RoutedIOBackend> MakeSystemRoutedIOBackend()
{
    return std::make_shared<SystemRoutedIOBackend>();
}

struct RoutedIO::ConnectionState {
    std::mutex lock;
    std::mutex connect_lock;
    xpc_connection_t connection = nullptr;
    uint64_t connection_id = 0;
    uint64_t next_connection_id = 1;
    uint64_t disconnect_generation = 0;
};

static PosixIOInterface &IODirectCreateProxy()
{
    [[clang::no_destroy]] static PosixIOInterfaceNative direct;
    return direct;
}

static PosixIOInterface &IOWrappedCreateProxy()
{
    static PosixIOInterface *interface = []() -> PosixIOInterface * {
        return !nc::utility::IsThisProcessSandboxed() ? new PosixIOInterfaceRouted(RoutedIO::Instance())
                                                      : new PosixIOInterfaceNative();
    }();
    return *interface;
}

RoutedIO::RoutedIO() : RoutedIO(MakeSystemRoutedIOBackend())
{
}

RoutedIO::RoutedIO(std::shared_ptr<RoutedIOBackend> _backend)
    : m_Backend(std::move(_backend)), m_ConnectionState(std::make_shared<ConnectionState>()),
      m_Sandboxed(m_Backend->IsSandboxed())
{
}

RoutedIO::~RoutedIO()
{
    Disconnect();
}

RoutedIO &RoutedIO::Instance()
{
    [[clang::no_destroy]] static RoutedIO inst;
    return inst;
}

bool RoutedIO::RequiresApproval() const noexcept
{
    return m_RequiresApproval;
}

void RoutedIO::OpenSystemSettingsLoginItems() noexcept
{
    nc::routedio::OpenSystemSettingsLoginItems();
}

bool RoutedIO::EnsureHelperRegistered()
{
    if( m_Sandboxed ) {
        Log::Error("RoutedIO::EnsureHelperRegistered() was called in a sandboxed process");
        return false;
    }

    DaemonServiceStatus status = m_Backend->QueryDaemonService();
    if( status == DaemonServiceStatus::Enabled )
        return true;

    if( status == DaemonServiceStatus::NotRegistered || status == DaemonServiceStatus::NotFound ) {
        const DaemonServiceResult res = m_Backend->RegisterDaemonService();
        status = res.status;
        if( res.ok && status == DaemonServiceStatus::Enabled ) {
            Log::Info("Registered privileged helper daemon via SMAppService");
            return true;
        }
        if( status == DaemonServiceStatus::RequiresApproval ) {
            Log::Info("Privileged helper daemon registered; awaiting user approval in System Settings");
            m_RequiresApproval = true;
            return false;
        }
        if( !res.ok ) {
            Log::Error("Failed to register privileged helper daemon via SMAppService: {}", res.error);
            return false;
        }
    }

    if( status == DaemonServiceStatus::RequiresApproval ) {
        Log::Info("Privileged helper daemon requires approval in System Settings");
        m_RequiresApproval = true;
        return false;
    }

    return status == DaemonServiceStatus::Enabled;
}

bool RoutedIO::ReRegisterHelper()
{
    Log::Warn("Re-registering privileged helper daemon via SMAppService");
    const DaemonServiceResult unreg = m_Backend->UnregisterDaemonService();
    if( !unreg.ok )
        Log::Warn("SMAppService unregister returned: {}", unreg.error);

    DaemonServiceResult reg;
    for( size_t i = 0; i < g_ReRegisterRetryDelays.size(); ++i ) {
        m_Backend->Sleep(g_ReRegisterRetryDelays[i]);
        reg = m_Backend->RegisterDaemonService();
        if( reg.ok && reg.status == DaemonServiceStatus::Enabled )
            return true;
        if( reg.status == DaemonServiceStatus::RequiresApproval ) {
            m_RequiresApproval = true;
            return false;
        }
        Log::Warn("SMAppService re-register attempt {} failed (status={}): {}",
                  i + 1,
                  static_cast<int>(reg.status),
                  reg.error);
    }

    if( reg.status == DaemonServiceStatus::Enabled )
        return true;

    Log::Error("SMAppService re-register failed: {}", reg.error);
    return false;
}

void RoutedIO::CleanupLegacyHelperIfPresent()
{
    xpc_connection_t connection = nullptr;
    {
        const std::lock_guard<std::mutex> guard(m_ConnectionState->lock);
        connection = m_ConnectionState->connection;
        if( connection )
            xpc_retain(connection);
    }
    if( !connection )
        return;
    if( m_LegacyCleanupDone ) {
        xpc_release(connection);
        return;
    }

    xpc_object_t message = xpc_dictionary_create(nullptr, nullptr, 0);
    xpc_dictionary_set_string(message, "operation", "cleanup_legacy_v2");
    xpc_object_t reply = SendMessageWithReplyTimeout(connection, message, m_Backend->Timeouts().cleanup);
    xpc_release(message);
    xpc_release(connection);
    if( !reply )
        return;

    if( xpc_get_type(reply) != XPC_TYPE_ERROR && xpc_dictionary_get_bool(reply, "ok") ) {
        m_LegacyCleanupDone = true;
        Log::Info("Completed legacy SMJobBless V2 helper cleanup check");
    }
    xpc_release(reply);
}

void RoutedIO::Disconnect() noexcept
{
    xpc_connection_t connection = nullptr;
    {
        const std::lock_guard<std::mutex> guard(m_ConnectionState->lock);
        ++m_ConnectionState->disconnect_generation;
        connection = m_ConnectionState->connection;
        m_ConnectionState->connection = nullptr;
        m_ConnectionState->connection_id = 0;
    }
    if( connection ) {
        xpc_connection_cancel(connection);
        xpc_release(connection);
    }
}

void RoutedIO::AskStaleHelperToExit()
{
    // Ask a stale helper instance to exit cleanly before re-registering so launchd starts the
    // current bundle's PrivilegedIOHelperV3 binary.
    xpc_connection_t connection = nullptr;
    {
        const std::lock_guard<std::mutex> guard(m_ConnectionState->lock);
        connection = m_ConnectionState->connection;
        if( connection )
            xpc_retain(connection);
    }
    if( connection ) {
        xpc_object_t exit_msg = xpc_dictionary_create(nullptr, nullptr, 0);
        xpc_dictionary_set_string(exit_msg, "operation", "exit");
        if( xpc_object_t exit_reply = SendMessageWithReplyTimeout(connection, exit_msg, m_Backend->Timeouts().exit) )
            xpc_release(exit_reply);
        xpc_release(exit_msg);
        xpc_release(connection);
    }
    Disconnect();
}

bool RoutedIO::TurnOn()
{
    const std::lock_guard<std::mutex> lifecycle_guard(m_LifecycleLock);
    Log::Info("RoutedIO::TurnOn() called");

    if( m_Sandboxed ) {
        Log::Error("RoutedIO::TurnOn() was called in the sandboxed process.");
        return false;
    }

    if( m_Enabled )
        return true;

    m_RequiresApproval = false;

    if( !EnsureHelperRegistered() )
        return false;

    if( !AuthenticateAsAdmin() ) {
        Log::Error("Failed to authenticate as admin, cannot turn RoutedIO on");
        return false;
    }

    bool timed_out = false;
    bool alive = Connect(&timed_out);
    if( alive )
        alive = CheckHelperAlive(&timed_out);

    if( !alive ) {
        bool recovered = false;
        if( !ConnectionAvailable() && !timed_out ) {
            // If launchd simply has not bootstrapped the daemon yet (an immediate XPC error rather
            // than a timed-out Mach port held by a stuck/throttled launchd job) while BTM already
            // reports Enabled, try registering directly before falling back to unregister+register.
            const DaemonServiceResult reg = m_Backend->RegisterDaemonService();
            if( reg.status == DaemonServiceStatus::RequiresApproval ) {
                m_RequiresApproval = true;
                return false;
            }
            if( reg.ok && reg.status == DaemonServiceStatus::Enabled )
                recovered = Connect() && CheckHelperAlive(nullptr);
        }

        if( !recovered ) {
            if( ConnectionAvailable() )
                AskStaleHelperToExit();
            // Per SMAppService documentation, updating the app bundle can require unregistering and
            // re-registering the daemon before launchd will bootstrap the updated binary.
            if( !ReRegisterHelper() )
                return false;
            if( !Connect() || !CheckHelperAlive(nullptr) ) {
                Disconnect();
                Log::Error("Failed to connect to privileged helper after re-registration.");
                return false;
            }
        }
    }

    m_Enabled = true;
    CleanupLegacyHelperIfPresent();

    Log::Info("RoutedIO enabled={}", m_Enabled.load());
    return m_Enabled;
}

void RoutedIO::TurnOff()
{
    const std::lock_guard<std::mutex> lifecycle_guard(m_LifecycleLock);
    Log::Info("RoutedIO::Turnoff() called");

    m_Enabled = false;
    m_RequiresApproval = false;
    m_AuthenticatedAsAdmin = false;
    Disconnect();
    m_Backend->ClearAuth();

    Log::Info("RoutedIO enabled={}", m_Enabled.load());
}

bool RoutedIO::SayImAuthenticated(xpc_connection_t _connection, bool *_timed_out) noexcept
{
    if( _timed_out )
        *_timed_out = false;

    xpc_object_t message = xpc_dictionary_create(nullptr, nullptr, 0);
    xpc_dictionary_set_bool(message, "auth", m_AuthenticatedAsAdmin);
    if( const auto ext = m_Backend->ExternalizedAuth() )
        xpc_dictionary_set_data(message, "auth_ext", ext->data(), ext->size());

    xpc_object_t reply = SendMessageWithReplyTimeout(_connection, message, m_Backend->Timeouts().auth);
    xpc_release(message);
    if( !reply ) {
        if( _timed_out )
            *_timed_out = true;
        return false;
    }

    bool result = false;
    if( xpc_get_type(reply) != XPC_TYPE_ERROR )
        if( xpc_dictionary_get_bool(reply, "ok") )
            result = true;

    xpc_release(reply);
    return result;
}

bool RoutedIO::AuthenticateAsAdmin()
{
    Log::Debug("RoutedIO::AuthenticateAsAdmin() called");

    if( m_Sandboxed ) {
        Log::Error("RoutedIO::AuthenticateAsAdmin() was called in a sandboxed process");
        return false;
    }

    if( m_AuthenticatedAsAdmin ) {
        Log::Debug("Already authenticated");
        return true;
    }

    if( m_Backend->AuthenticateAsAdmin() ) {
        Log::Info("Successfully authenticated as administrator");
        m_AuthenticatedAsAdmin = true;
    }

    return m_AuthenticatedAsAdmin;
}

bool RoutedIO::Connect(bool *_timed_out)
{
    if( _timed_out )
        *_timed_out = false;

    const std::lock_guard<std::mutex> connect_guard(m_ConnectionState->connect_lock);

    uint64_t start_generation = 0;
    uint64_t conn_id = 0;
    {
        const std::lock_guard<std::mutex> guard(m_ConnectionState->lock);
        if( m_ConnectionState->connection != nullptr )
            return true;
        start_generation = m_ConnectionState->disconnect_generation;
        conn_id = m_ConnectionState->next_connection_id++;
    }

    if( !m_AuthenticatedAsAdmin ) {
        Log::Error("RoutedIO::Connect() was called without being authenticated as admin");
        return false;
    }

    xpc_connection_t connection = m_Backend->CreateHelperConnection();
    if( !connection ) {
        Log::Error("RoutedIO::Connect() failed to create a connection to the privileged helper");
        return false;
    }

    // The handler must not touch `this`: XPC may deliver events after RoutedIO is gone.
    // Both XPC_ERROR_CONNECTION_INTERRUPTED (helper exited/respawned with fresh unauthenticated
    // ConnectionContext) and XPC_ERROR_CONNECTION_INVALID must tear down the stale connection so
    // the next RPC cleanly reconnects and re-authenticates.
    const std::shared_ptr<ConnectionState> state = m_ConnectionState;
    const auto invalidated = std::make_shared<std::atomic<bool>>(false);
    xpc_connection_set_event_handler(connection, ^(xpc_object_t event) {
      if( xpc_get_type(event) == XPC_TYPE_ERROR &&
          (event == XPC_ERROR_CONNECTION_INVALID || event == XPC_ERROR_CONNECTION_INTERRUPTED) ) {
          invalidated->store(true, std::memory_order_release);
          xpc_connection_t to_release = nullptr;
          {
              const std::lock_guard<std::mutex> guard(state->lock);
              if( state->connection_id == conn_id && state->connection != nullptr ) {
                  to_release = state->connection;
                  state->connection = nullptr;
                  state->connection_id = 0;
              }
          }
          if( to_release != nullptr ) {
              xpc_connection_cancel(to_release);
              xpc_release(to_release);
          }
      }
    });

    xpc_connection_resume(connection);

    if( !SayImAuthenticated(connection, _timed_out) ) {
        Log::Error("RoutedIO::Connect() failed to call SayImAuthenticated()");
        xpc_connection_cancel(connection);
        xpc_release(connection);
        return false;
    }

    {
        const std::lock_guard<std::mutex> guard(m_ConnectionState->lock);
        if( invalidated->load(std::memory_order_acquire) ||
            m_ConnectionState->disconnect_generation != start_generation || !m_AuthenticatedAsAdmin ) {
            xpc_connection_cancel(connection);
            xpc_release(connection);
            return false;
        }
        if( m_ConnectionState->connection != nullptr ) {
            xpc_connection_cancel(connection);
            xpc_release(connection);
            return true;
        }
        m_ConnectionState->connection = connection;
        m_ConnectionState->connection_id = conn_id;
    }
    return true;
}

bool RoutedIO::ConnectionAvailable()
{
    const std::lock_guard<std::mutex> guard(m_ConnectionState->lock);
    return m_ConnectionState->connection != nullptr;
}

xpc_connection_t RoutedIO::Connection()
{
    {
        const std::lock_guard<std::mutex> guard(m_ConnectionState->lock);
        if( m_ConnectionState->connection )
            return m_ConnectionState->connection;
    }
    if( Connect() ) {
        const std::lock_guard<std::mutex> guard(m_ConnectionState->lock);
        return m_ConnectionState->connection;
    }
    return nullptr;
}

xpc_connection_t RoutedIO::RetainedConnection()
{
    {
        const std::lock_guard<std::mutex> guard(m_ConnectionState->lock);
        if( m_ConnectionState->connection )
            return static_cast<xpc_connection_t>(xpc_retain(m_ConnectionState->connection));
    }
    if( Connect() ) {
        const std::lock_guard<std::mutex> guard(m_ConnectionState->lock);
        if( m_ConnectionState->connection )
            return static_cast<xpc_connection_t>(xpc_retain(m_ConnectionState->connection));
    }
    return nullptr;
}

bool RoutedIO::IsHelperAlive()
{
    return CheckHelperAlive(nullptr);
}

bool RoutedIO::CheckHelperAlive(bool *_timed_out)
{
    if( _timed_out )
        *_timed_out = false;

    xpc_connection_t connection = nullptr;
    {
        const std::lock_guard<std::mutex> guard(m_ConnectionState->lock);
        connection = m_ConnectionState->connection;
        if( connection )
            xpc_retain(connection);
    }
    if( !connection ) {
        if( !Connect(_timed_out) )
            return false;
        const std::lock_guard<std::mutex> guard(m_ConnectionState->lock);
        connection = m_ConnectionState->connection;
        if( !connection )
            return false;
        xpc_retain(connection);
    }

    xpc_object_t message = xpc_dictionary_create(nullptr, nullptr, 0);
    xpc_dictionary_set_string(message, "operation", "heartbeat");

    xpc_object_t reply = SendMessageWithReplyTimeout(connection, message, m_Backend->Timeouts().heartbeat);
    xpc_release(message);
    xpc_release(connection);
    if( !reply ) {
        if( _timed_out )
            *_timed_out = true;
        Disconnect();
        return false;
    }

    bool result = false;
    if( xpc_get_type(reply) == XPC_TYPE_ERROR ) {
        Disconnect();
    }
    else if( xpc_dictionary_get_bool(reply, "ok") ) {
        const int64_t protocol = xpc_dictionary_get_int64(reply, "protocol");
        const char *const path = xpc_dictionary_get_string(reply, "path");
        const bool path_matches = path != nullptr && std::string_view{path}.ends_with(g_ExpectedHelperPathSuffix);
        if( protocol >= g_ExpectedHelperProtocolVersion && path_matches ) {
            result = true;
        }
        else {
            Log::Warn("Connected privileged helper is outdated (protocol={}, path='{}')",
                      protocol,
                      path != nullptr ? path : "");
        }
    }

    xpc_release(reply);
    return result;
}

PosixIOInterface &RoutedIO::InterfaceForAccess([[maybe_unused]] const char *_path, [[maybe_unused]] int _mode) noexcept
{
    const auto &instance = Instance();
    if( instance.m_Sandboxed || !instance.m_Enabled )
        return Direct;

    // PosixIOInterfaceRouted tries direct I/O first and escalates to the privileged helper only on
    // EACCES/EPERM, so always returning Default avoids bypassing the helper when access() disagrees
    // with the actual syscall (e.g. directories without X_OK, symlinks, ACLs, TCC, or TOCTOU).
    return Default;
}

bool RoutedIO::Enabled() const noexcept
{
    return m_Enabled;
}

void RoutedIO::InstallViaRootCLI()
{
    if( utility::IsThisProcessSandboxed() ) {
        std::cerr << "must be not a sandboxed process." << '\n';
        return;
    }

    const DaemonServiceResult res = RegisterDaemonService(g_HelperPlistName);
    if( res.status == DaemonServiceStatus::Enabled ) {
        std::cout << "Privileged helper daemon is registered and enabled." << '\n';
    }
    else if( res.status == DaemonServiceStatus::RequiresApproval ) {
        std::cout << "Privileged helper daemon registered. Approve Nimble Commander-Fork in "
                     "System Settings -> General -> Login Items & Extensions."
                  << '\n';
    }
    else {
        std::cerr << "Failed to register privileged helper daemon: " << res.error << '\n';
    }
}

void RoutedIO::UninstallViaRootCLI()
{
    using namespace std::string_literals;

    if( utility::IsThisProcessSandboxed() ) {
        std::cerr << "must be not a sandboxed process." << '\n';
        return;
    }

    const DaemonServiceResult res = UnregisterDaemonService(g_HelperPlistName);
    if( !res.ok )
        std::cerr << "SMAppService unregister: " << res.error << '\n';

    // Also unload and remove any legacy SMJobBless V2 helper left behind by older releases when run
    // as root, even if its plist and binary were already unlinked while the launchd job stayed loaded.
    if( geteuid() == 0 ) {
        system(("launchctl bootout system/"s + g_LegacyHelperLabel + " >/dev/null 2>&1").c_str());
        unlink(g_LegacyPlistPath);
        unlink(g_LegacyBinaryPath);
    }
}

PosixIOInterface::~PosixIOInterface() = default;

static const char *AuthRCToString(OSStatus _rc) noexcept
{
    switch( _rc ) {
        case errAuthorizationSuccess:
            return "errAuthorizationSuccess";
        case errAuthorizationInvalidSet:
            return "errAuthorizationInvalidSet";
        case errAuthorizationInvalidRef:
            return "errAuthorizationInvalidRef";
        case errAuthorizationInvalidTag:
            return "errAuthorizationInvalidTag";
        case errAuthorizationInvalidPointer:
            return "errAuthorizationInvalidPointer";
        case errAuthorizationDenied:
            return "errAuthorizationDenied";
        case errAuthorizationCanceled:
            return "errAuthorizationCanceled";
        case errAuthorizationInteractionNotAllowed:
            return "errAuthorizationInteractionNotAllowed";
        case errAuthorizationInternal:
            return "errAuthorizationInternal";
        case errAuthorizationExternalizeNotAllowed:
            return "errAuthorizationExternalizeNotAllowed";
        case errAuthorizationInternalizeNotAllowed:
            return "errAuthorizationInternalizeNotAllowed";
        case errAuthorizationInvalidFlags:
            return "errAuthorizationInvalidFlags";
        case errAuthorizationToolExecuteFailure:
            return "errAuthorizationToolExecuteFailure";
        case errAuthorizationToolEnvironmentError:
            return "errAuthorizationToolEnvironmentError";
        case errAuthorizationBadAddress:
            return "errAuthorizationBadAddress";
        default:
            return "Unknown OSStatus";
    }
}

} // namespace nc::routedio
