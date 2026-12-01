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
static constexpr int64_t g_ExpectedHelperProtocolVersion = 4;
static constexpr std::string_view g_ExpectedHelperPathSuffix =
    "/Contents/Library/LaunchServices/info.filesmanager.Files.PrivilegedIOHelperV3";
static const char *g_LegacyHelperLabel = "info.filesmanager.Files.PrivilegedIOHelperV2";
static const char *g_LegacyPlistPath = "/Library/LaunchDaemons/info.filesmanager.Files.PrivilegedIOHelperV2.plist";
static const char *g_LegacyBinaryPath = "/Library/PrivilegedHelperTools/info.filesmanager.Files.PrivilegedIOHelperV2";
static constexpr std::chrono::milliseconds g_HelperAuthTimeout{2000};
static constexpr std::chrono::milliseconds g_HelperHeartbeatTimeout{2000};
static constexpr std::chrono::milliseconds g_HelperExitTimeout{2000};
static constexpr std::chrono::milliseconds g_HelperCleanupTimeout{5000};

static const char *AuthRCToString(OSStatus _rc) noexcept;

// xpc_connection_send_message_with_reply_sync() has no timeout and blocks indefinitely in
// mach_msg2_trap if launchd cannot spawn the helper (for instance after a bundle update leaves a
// stale BTM UUID or launch constraint in launchd and launchd throttles respawns every 10s).
// Bound lifecycle/handshake replies so TurnOn() never hangs and can fall through to ReRegisterHelper().
static xpc_object_t SendMessageWithReplyTimeout(xpc_connection_t _connection,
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

RoutedIO::RoutedIO() : m_Sandboxed(nc::utility::IsThisProcessSandboxed())
{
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

    DaemonServiceStatus status = QueryDaemonServiceStatus(g_HelperPlistName);
    if( status == DaemonServiceStatus::Enabled )
        return true;

    if( status == DaemonServiceStatus::NotRegistered || status == DaemonServiceStatus::NotFound ) {
        const DaemonServiceResult res = RegisterDaemonService(g_HelperPlistName);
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
    const DaemonServiceResult unreg = UnregisterDaemonService(g_HelperPlistName);
    if( !unreg.ok )
        Log::Warn("SMAppService unregister returned: {}", unreg.error);

    // backgroundtaskmanagementd coalesces userDataDidChange (~0.5s) and BTMStore persistence
    // (~2-3s) asynchronously after unregisterWithCompletionHandler: fires. Calling register too
    // soon or polling rapidly fails with "Job is not allowed to bootstrap". Space retries out so
    // BTM can finish committing the unregistered state before re-registering.
    constexpr std::array<int, 4> retry_delays_ms = {750, 1200, 2000, 3000};
    DaemonServiceResult reg;
    for( size_t i = 0; i < retry_delays_ms.size(); ++i ) {
        std::this_thread::sleep_for(std::chrono::milliseconds(retry_delays_ms[i]));
        reg = RegisterDaemonService(g_HelperPlistName);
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
        const std::lock_guard<std::mutex> guard(m_ConnectionLock);
        connection = m_Connection;
    }
    if( !connection || m_LegacyCleanupDone )
        return;

    xpc_object_t message = xpc_dictionary_create(nullptr, nullptr, 0);
    xpc_dictionary_set_string(message, "operation", "cleanup_legacy_v2");
    xpc_object_t reply = SendMessageWithReplyTimeout(connection, message, g_HelperCleanupTimeout);
    xpc_release(message);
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
        const std::lock_guard<std::mutex> guard(m_ConnectionLock);
        connection = m_Connection;
        m_Connection = nullptr;
    }
    if( connection ) {
        xpc_connection_cancel(connection);
        xpc_release(connection);
    }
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

    bool connect_timed_out = false;
    if( !Connect(&connect_timed_out) || !IsHelperAlive() ) {
        bool recovered = false;
        if( !ConnectionAvailable() && !connect_timed_out ) {
            // If launchd simply has not bootstrapped the daemon yet (immediate XPC error rather
            // than a timed-out Mach port held by a stuck/throttled launchd job) while BTM already
            // reports Enabled, try registering directly before falling back to unregister+register.
            const DaemonServiceResult reg = RegisterDaemonService(g_HelperPlistName);
            if( reg.status == DaemonServiceStatus::RequiresApproval ) {
                m_RequiresApproval = true;
                return false;
            }
            if( reg.ok && reg.status == DaemonServiceStatus::Enabled )
                recovered = Connect() && IsHelperAlive();
        }

        if( !recovered ) {
            if( ConnectionAvailable() ) {
                // Ask a stale helper instance to exit cleanly before re-registering so launchd
                // starts the current bundle's PrivilegedIOHelperV3 binary.
                xpc_connection_t connection = nullptr;
                {
                    const std::lock_guard<std::mutex> guard(m_ConnectionLock);
                    connection = m_Connection;
                }
                if( connection ) {
                    xpc_object_t exit_msg = xpc_dictionary_create(nullptr, nullptr, 0);
                    xpc_dictionary_set_string(exit_msg, "operation", "exit");
                    if( xpc_object_t exit_reply =
                            SendMessageWithReplyTimeout(connection, exit_msg, g_HelperExitTimeout) ) {
                        xpc_release(exit_reply);
                    }
                    xpc_release(exit_msg);
                }
                Disconnect();
            }
            // Per SMAppService documentation, updating the app bundle can require unregistering and
            // re-registering the daemon before launchd will bootstrap the updated binary.
            if( !ReRegisterHelper() )
                return false;
            if( !Connect() || !IsHelperAlive() ) {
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

    Disconnect();
    m_Enabled = false;
    m_RequiresApproval = false;
    m_AuthenticatedAsAdmin = false;

    Log::Info("RoutedIO enabled={}", m_Enabled.load());
}

bool RoutedIO::SayImAuthenticated(xpc_connection_t _connection, bool *_timed_out) noexcept
{
    if( _timed_out )
        *_timed_out = false;

    xpc_object_t message = xpc_dictionary_create(nullptr, nullptr, 0);
    xpc_dictionary_set_bool(message, "auth", m_AuthenticatedAsAdmin);

    xpc_object_t reply = SendMessageWithReplyTimeout(_connection, message, g_HelperAuthTimeout);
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

    const OSStatus status = AuthorizationCreate(&auth_rights, &auth_env, flags, nullptr);

    if( status == errAuthorizationSuccess ) {
        Log::Info("Successfully authenticated as administrator");
        m_AuthenticatedAsAdmin = true;
    }
    else {
        Log::Error("RoutedIO::AuthenticateAsAdmin() failed to execute AuthorizationCreate() with "
                   "the error: {}",
                   AuthRCToString(status));
    }

    return m_AuthenticatedAsAdmin;
}

bool RoutedIO::Connect(bool *_timed_out)
{
    if( _timed_out )
        *_timed_out = false;

    if( ConnectionAvailable() )
        return true;

    if( !m_AuthenticatedAsAdmin ) {
        Log::Error("RoutedIO::Connect() was called without being authenticated as admin");
        return false;
    }

    xpc_connection_t connection =
        xpc_connection_create_mach_service(g_HelperLabel, nullptr, XPC_CONNECTION_MACH_SERVICE_PRIVILEGED);
    if( !connection ) {
        Log::Error("RoutedIO::Connect() failed to call xpc_connection_create_mach_service()");
        return false;
    }

    xpc_connection_set_event_handler(connection, ^(xpc_object_t event) {
      if( xpc_get_type(event) == XPC_TYPE_ERROR && event == XPC_ERROR_CONNECTION_INVALID ) {
          const std::lock_guard<std::mutex> guard(m_ConnectionLock);
          if( m_Connection == connection )
              m_Connection = nullptr;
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
        const std::lock_guard<std::mutex> guard(m_ConnectionLock);
        m_Connection = connection;
    }
    return true;
}

bool RoutedIO::ConnectionAvailable()
{
    const std::lock_guard<std::mutex> guard(m_ConnectionLock);
    return m_Connection != nullptr;
}

xpc_connection_t RoutedIO::Connection()
{
    {
        const std::lock_guard<std::mutex> guard(m_ConnectionLock);
        if( m_Connection )
            return m_Connection;
    }
    if( Connect() ) {
        const std::lock_guard<std::mutex> guard(m_ConnectionLock);
        return m_Connection;
    }
    return nullptr;
}

bool RoutedIO::IsHelperAlive()
{
    xpc_connection_t connection = Connection();
    if( !connection )
        return false;

    xpc_object_t message = xpc_dictionary_create(nullptr, nullptr, 0);
    xpc_dictionary_set_string(message, "operation", "heartbeat");

    xpc_object_t reply = SendMessageWithReplyTimeout(connection, message, g_HelperHeartbeatTimeout);
    xpc_release(message);
    if( !reply ) {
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
