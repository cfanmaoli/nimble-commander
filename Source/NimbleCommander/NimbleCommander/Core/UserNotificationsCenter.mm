// Copyright (C) 2017-2025 Michael Kazakov. Subject to GNU General Public License version 3.
#include "UserNotificationsCenter.h"
#include <Cocoa/Cocoa.h>
#include <UserNotifications/UserNotifications.h>
#include <Operations/Statistics.h>
#include <Operations/Operation.h>
#include <Utility/StringExtras.h>
#include <Utility/ObjCpp.h>
#include <Base/dispatch_cpp.h>

using namespace std::literals;

static const auto g_DefaultMinElapsedOperationTime = 30s;
static const auto g_Window = @"window";

@interface NCCoreUserNotificationCenterDelegate : NSObject <UNUserNotificationCenterDelegate>
@end

namespace nc::core {

UserNotificationsCenter::UserNotificationsCenter()
    : m_MinElapsedOperationTime{std::chrono::nanoseconds{g_DefaultMinElapsedOperationTime}.count()}
{
    // Intentionally decoupled from UNUserNotificationCenter.currentNotificationCenter so config
    // wiring at launch does not trigger eager usernoted XPC before first frame.
}

UserNotificationsCenter &UserNotificationsCenter::Instance()
{
    static const auto inst = new UserNotificationsCenter;
    return *inst;
}

void UserNotificationsCenter::EnsureInitialized()
{
    if( !dispatch_is_main_queue() ) {
        dispatch_to_main_queue([this] { EnsureInitialized(); });
        return;
    }
    if( m_AuthState != AuthState::NotStarted )
        return;
    m_AuthState = AuthState::Pending;
    static NCCoreUserNotificationCenterDelegate *const delegate = [[NCCoreUserNotificationCenterDelegate alloc] init];
    UNUserNotificationCenter *const center = UNUserNotificationCenter.currentNotificationCenter;
    center.delegate = delegate;
    [center requestAuthorizationWithOptions:(UNAuthorizationOptionAlert | UNAuthorizationOptionSound)
                          completionHandler:^(BOOL _granted, NSError *_Nullable) {
                            dispatch_to_main_queue([this, _granted] {
                                if( _granted ) {
                                    m_AuthState = AuthState::Authorized;
                                    auto pending = std::move(m_PendingNotifications);
                                    m_PendingNotifications.clear();
                                    for( const auto &item : pending )
                                        DeliverNotification(item.subtitle, item.wnd_address);
                                }
                                else {
                                    // Reset to NotStarted rather than caching denial for process lifetime:
                                    // macOS does not re-prompt after initial denial, so a subsequent long
                                    // operation silently observes if the user later enables notifications
                                    // in System Settings.
                                    m_AuthState = AuthState::NotStarted;
                                    m_PendingNotifications.clear();
                                }
                            });
                          }];
}

void UserNotificationsCenter::EnqueueOrDeliverOnMain(NSString *_subtitle, unsigned long _wnd_address)
{
    dispatch_assert_main_queue();
    switch( m_AuthState ) {
        case AuthState::NotStarted:
        case AuthState::Pending:
            if( m_PendingNotifications.size() >= kMaxPendingNotifications )
                m_PendingNotifications.pop_front();
            m_PendingNotifications.push_back(PendingNotification{
                .subtitle = _subtitle,
                .wnd_address = _wnd_address,
            });
            EnsureInitialized();
            return;
        case AuthState::Authorized:
            DeliverNotification(_subtitle, _wnd_address);
            return;
    }
}

void UserNotificationsCenter::DeliverNotification(NSString *_subtitle, unsigned long _wnd_address)
{
    UNMutableNotificationContent *const content = [[UNMutableNotificationContent alloc] init];
    content.title = NSLocalizedString(@"Operation is complete", "Notification text");
    content.subtitle = _subtitle;
    content.sound = [UNNotificationSound defaultSound];
    content.userInfo = @{g_Window: [NSNumber numberWithUnsignedLong:_wnd_address]};

    NSString *const identifier = [NSString stringWithFormat:@"nc.op.complete.%lu", _wnd_address];
    UNNotificationRequest *const request = [UNNotificationRequest requestWithIdentifier:identifier
                                                                                content:content
                                                                                trigger:nil];

    [UNUserNotificationCenter.currentNotificationCenter addNotificationRequest:request
                                                         withCompletionHandler:^(NSError *_Nullable error) {
                                                           (void)error;
                                                         }];
}

void UserNotificationsCenter::ReportCompletedOperation(const nc::ops::Operation &_operation, NSWindow *_in_window)
{
    if( _operation.Statistics().ElapsedTime() < MinElapsedOperationTime() )
        return;

    NSString *const subtitle = [NSString stringWithUTF8StdString:_operation.Title()];
    const unsigned long wnd_address = reinterpret_cast<unsigned long>(objc_bridge_cast<void>(_in_window));

    if( !dispatch_is_main_queue() ) {
        dispatch_to_main_queue([this, subtitle, wnd_address] { EnqueueOrDeliverOnMain(subtitle, wnd_address); });
        return;
    }
    EnqueueOrDeliverOnMain(subtitle, wnd_address);
}

bool UserNotificationsCenter::ShowWhenActive() const noexcept
{
    return m_ShowWhenActive.load(std::memory_order_relaxed);
}

void UserNotificationsCenter::SetShowWhenActive(bool _value)
{
    m_ShowWhenActive.store(_value, std::memory_order_relaxed);
}

std::chrono::nanoseconds UserNotificationsCenter::MinElapsedOperationTime() const noexcept
{
    return std::chrono::nanoseconds{m_MinElapsedOperationTime.load(std::memory_order_relaxed)};
}

void UserNotificationsCenter::SetMinElapsedOperationTime(std::chrono::nanoseconds _value)
{
    m_MinElapsedOperationTime.store(_value.count(), std::memory_order_relaxed);
}

static void MakeWindowKey(unsigned long _wnd_adress)
{
    const auto windows = NSApp.windows;
    for( NSWindow *window : windows )
        if( reinterpret_cast<unsigned long>(objc_bridge_cast<void>(window)) == _wnd_adress ) {
            [window makeKeyAndOrderFront:nil];
            break;
        }
}

} // namespace nc::core

@implementation NCCoreUserNotificationCenterDelegate

- (void)userNotificationCenter:(UNUserNotificationCenter *)center
       willPresentNotification:(UNNotification *)notification
         withCompletionHandler:(void (^)(UNNotificationPresentationOptions options))completionHandler
{
    const bool is_active = [NSApp isActive];
    const bool should_show_when_active = nc::core::UserNotificationsCenter::Instance().ShowWhenActive();
    if( !is_active || should_show_when_active ) {
        completionHandler(UNNotificationPresentationOptionBanner | UNNotificationPresentationOptionSound);
    }
    else {
        completionHandler(UNNotificationPresentationOptionNone);
    }
}

- (void)userNotificationCenter:(UNUserNotificationCenter *)center
    didReceiveNotificationResponse:(UNNotificationResponse *)response
             withCompletionHandler:(void (^)())completionHandler
{
    if( [response.actionIdentifier isEqualToString:UNNotificationDefaultActionIdentifier] ) {
        if( NSDictionary *userInfo = response.notification.request.content.userInfo ) {
            if( NSNumber *packed = nc::objc_cast<NSNumber>(userInfo[g_Window]) ) {
                const unsigned long wnd_key = packed.unsignedLongValue;
                dispatch_to_main_queue([wnd_key]() { nc::core::MakeWindowKey(wnd_key); });
            }
        }
    }
    if( completionHandler )
        completionHandler();
}

@end
