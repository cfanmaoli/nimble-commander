// Copyright (C) 2017-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once

#include <atomic>
#include <chrono>
#include <cstdint>
#include <deque>
#include <Cocoa/Cocoa.h>

namespace nc::ops {
class Operation;
}

namespace nc::core {

class UserNotificationsCenter
{
public:
    UserNotificationsCenter(const UserNotificationsCenter &) = delete;

    ~UserNotificationsCenter() = default;

    void operator=(const UserNotificationsCenter &) = delete;

    static UserNotificationsCenter &Instance();

    // Lazily connects to UNUserNotificationCenter and requests authorization.
    void EnsureInitialized();

    void ReportCompletedOperation(const nc::ops::Operation &_operation, NSWindow *_in_window);

    [[nodiscard]] bool ShowWhenActive() const noexcept;
    void SetShowWhenActive(bool _value);

    [[nodiscard]] std::chrono::nanoseconds MinElapsedOperationTime() const noexcept;
    void SetMinElapsedOperationTime(std::chrono::nanoseconds _value);

private:
    enum class AuthState : uint8_t {
        NotStarted,
        Pending,
        Authorized,
        Denied,
    };

    struct PendingNotification {
        NSString *subtitle = nil;
        unsigned long wnd_address = 0;
    };

    static constexpr size_t kMaxPendingNotifications = 16;

    UserNotificationsCenter();
    void EnqueueOrDeliverOnMain(NSString *_subtitle, unsigned long _wnd_address);
    void DeliverNotification(NSString *_subtitle, unsigned long _wnd_address);

    std::atomic<bool> m_ShowWhenActive{true};
    AuthState m_AuthState = AuthState::NotStarted;
    std::deque<PendingNotification> m_PendingNotifications;
    std::atomic<std::chrono::nanoseconds::rep> m_MinElapsedOperationTime;
};

} // namespace nc::core
