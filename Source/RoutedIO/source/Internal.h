// Copyright (C) 2021 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once

#ifdef __OBJC__
#include <Cocoa/Cocoa.h>
#endif

#include <array>
#include <chrono>
#include <cstddef>
#include <cstdint>
#include <memory>
#include <optional>
#include <string>
#include <xpc/xpc.h>

namespace nc::routedio {

#ifdef __OBJC__
NSBundle *Bundle() noexcept;

#undef NSLocalizedString
NSString *NSLocalizedString(NSString *_key, const char *_comment) noexcept;

#endif

enum class DaemonServiceStatus : uint8_t {
    NotRegistered,
    Enabled,
    RequiresApproval,
    NotFound,
};

struct DaemonServiceResult {
    bool ok = false;
    DaemonServiceStatus status = DaemonServiceStatus::NotFound;
    std::string error;
};

DaemonServiceStatus QueryDaemonServiceStatus(const char *_plist_name) noexcept;
DaemonServiceResult RegisterDaemonService(const char *_plist_name) noexcept;
DaemonServiceResult UnregisterDaemonService(const char *_plist_name) noexcept;
void OpenSystemSettingsLoginItems() noexcept;

std::string MessageAuthAsAdmin() noexcept;

// Sends _message and waits at most _timeout for the reply. Returns a retained reply (possibly an
// XPC error object), or nullptr if no reply arrived in time. Unlike
// xpc_connection_send_message_with_reply_sync() it never blocks indefinitely when the peer's Mach
// port is held by launchd but the service cannot be spawned.
xpc_object_t SendMessageWithReplyTimeout(xpc_connection_t _connection,
                                         xpc_object_t _message,
                                         std::chrono::milliseconds _timeout) noexcept;

struct HelperTimeouts {
    std::chrono::milliseconds auth{2000};
    std::chrono::milliseconds heartbeat{2000};
    std::chrono::milliseconds exit{2000};
};

// Platform services used by the Admin Mode lifecycle in RoutedIO. The system implementation talks
// to SMAppService, Authorization Services and launchd; tests substitute fakes.
class RoutedIOBackend
{
public:
    virtual ~RoutedIOBackend() = default;
    virtual bool IsSandboxed() = 0;
    virtual DaemonServiceStatus QueryDaemonService() = 0;
    virtual DaemonServiceResult RegisterDaemonService() = 0;
    virtual DaemonServiceResult UnregisterDaemonService() = 0;
    // Interactive admin authentication.
    virtual bool AuthenticateAsAdmin() = 0;
    [[nodiscard]] virtual std::optional<std::array<std::byte, 32>> ExternalizedAuth() const noexcept
    {
        return std::nullopt;
    }
    virtual void ClearAuth() noexcept {}
    // A new, not yet resumed, connection to the privileged helper (+1 retained), or nullptr.
    virtual xpc_connection_t CreateHelperConnection() = 0;
    virtual void Sleep(std::chrono::milliseconds _duration) = 0;
    virtual HelperTimeouts Timeouts() = 0;
};

class RoutedIO;
std::shared_ptr<RoutedIOBackend> MakeSystemRoutedIOBackend();

struct RoutedIOXPCInternal {
    static xpc_connection_t Connection(RoutedIO &_io);
    static xpc_connection_t RetainedConnection(RoutedIO &_io);
    static bool SayImAuthenticated(RoutedIO &_io, xpc_connection_t _connection, bool *_timed_out = nullptr) noexcept;
};

} // namespace nc::routedio
