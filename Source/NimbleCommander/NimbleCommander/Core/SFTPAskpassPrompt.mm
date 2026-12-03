// Copyright (C) 2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "SFTPAskpassPrompt.h"
#include <VFS/NetSFTP.h>
#include <Base/algo.h>
#include <Cocoa/Cocoa.h>
#include <atomic>
#include <chrono>
#include <memory>
#include <mutex>
#include <optional>
#include <string>
#include <thread>

namespace nc::core {

using vfs::sftp::AskpassRequest;
using vfs::sftp::PromptCategory;
using namespace std::chrono_literals;

// A question that nobody answers is given up after this time, even if ssh still waits. It's a safety net for a
// main thread that can't show the prompt, normally the question ends with its ssh process.
static constexpr auto g_MaxWait = std::chrono::minutes{10};
// How long a question that was given up waits for its dialog to close before the worker thread moves on.
static constexpr auto g_CloseGrace = 2s;
static constexpr auto g_Poll = 100ms;

namespace {

// Shared between the waiting worker thread and the main thread. The main thread only reads this flag: the
// request and its socket are gone once the worker has returned.
struct PromptState {
    std::atomic_bool abandoned = false;
};

} // namespace

// ssh prints the prompt as it is, so it's not necessarily valid UTF-8; it's shown as Latin-1 then.
static NSString *DisplayString(const std::string &_s)
{
    if( NSString *s = [[NSString alloc] initWithBytes:_s.data() length:_s.size() encoding:NSUTF8StringEncoding] )
        return s;
    if( NSString *s = [[NSString alloc] initWithBytes:_s.data() length:_s.size() encoding:NSISOLatin1StringEncoding] )
        return s;
    return @"";
}

// Runs the alert modally and aborts it once the question is given up. Returns NSModalResponseAbort then.
static NSModalResponse
RunModal(NSAlert *_alert, const std::shared_ptr<PromptState> &_state, bool _decline_shortcuts = false)
{
    NSWindow *const window = _alert.window;
    // NOLINTNEXTLINE(performance-unnecessary-copy-initialization)
    const std::shared_ptr<PromptState> state = _state;
    NSTimer *const timer = [NSTimer timerWithTimeInterval:0.2
                                                  repeats:YES
                                                    block:^(NSTimer *) {
                                                      // Another alert may run on top of this one; only this one
                                                      // may be aborted.
                                                      if( state->abandoned && NSApp.modalWindow == window )
                                                          [NSApp abortModal];
                                                    }];
    [NSRunLoop.currentRunLoop addTimer:timer forMode:NSModalPanelRunLoopMode];
    const auto invalidate = at_scope_end([timer] { [timer invalidate]; });
    id monitor = nil;
    if( _decline_shortcuts )
        monitor =
            [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskKeyDown
                                                  handler:^NSEvent *(NSEvent *_event) {
                                                    const NSString *const key = _event.characters;
                                                    if( NSApp.modalWindow == window &&
                                                        ([key isEqualToString:@"\e"] || [key isEqualToString:@"\r"] ||
                                                         [key isEqualToString:@"\003"]) ) {
                                                        [NSApp stopModalWithCode:NSAlertSecondButtonReturn];
                                                        return nil;
                                                    }
                                                    return _event;
                                                  }];
    const auto remove_monitor = at_scope_end([monitor] {
        if( monitor )
            [NSEvent removeMonitor:monitor];
    });
    if( _state->abandoned )
        return NSModalResponseAbort;
    return [_alert runModal];
}

// Return accepts the safe choice: the button added second becomes the default one.
static void MakeSecondButtonDefault(NSAlert *_alert)
{
    NSArray<NSButton *> *const buttons = _alert.buttons;
    if( buttons.count < 2 )
        return;
    buttons[0].keyEquivalent = @"";
    buttons[1].keyEquivalent = @"\r";
}

// Runs on the main thread, returns nil when the user declines.
static NSString *RunPrompt(AskpassRequest::Kind _kind,
                           PromptCategory _category,
                           NSString *_prompt,
                           NSString *_destination,
                           const std::shared_ptr<PromptState> &_state)
{
    NSAlert *const alert = [[NSAlert alloc] init];
    alert.informativeText = _prompt;

    if( _kind == AskpassRequest::Kind::Confirm ) {
        alert.messageText = [NSString
            stringWithFormat:NSLocalizedString(@"SSH confirmation for “%@”", "SFTP askpass, confirmation title"),
                             _destination];
        [alert addButtonWithTitle:NSLocalizedString(@"Allow", "SFTP askpass, accept a confirmation")];
        [alert addButtonWithTitle:NSLocalizedString(@"Deny", "SFTP askpass, decline a confirmation")];
        MakeSecondButtonDefault(alert);
        return RunModal(alert, _state, true) == NSAlertFirstButtonReturn ? @"" : nil;
    }

    if( _category == PromptCategory::HostKey ) {
        // "The authenticity of host ... can't be established ... (yes/no/[fingerprint])?"
        alert.messageText =
            [NSString stringWithFormat:NSLocalizedString(@"Connect to “%@”?", "SFTP askpass, unknown host key title"),
                                       _destination];
        alert.alertStyle = NSAlertStyleWarning;
        [alert addButtonWithTitle:NSLocalizedString(@"Connect", "SFTP askpass, accept an unknown host key")];
        [alert addButtonWithTitle:NSLocalizedString(@"Cancel", "")];
        MakeSecondButtonDefault(alert);
        return RunModal(alert, _state, true) == NSAlertFirstButtonReturn ? @"yes" : @"no";
    }

    if( _category == PromptCategory::YesNo ) {
        // another question of ssh, e.g. "Accept updated hostkeys? (yes/no)"
        alert.messageText = [NSString
            stringWithFormat:NSLocalizedString(@"SSH question for “%@”", "SFTP askpass, yes/no question title"),
                             _destination];
        [alert addButtonWithTitle:NSLocalizedString(@"Yes", "SFTP askpass, answer yes")];
        [alert addButtonWithTitle:NSLocalizedString(@"No", "SFTP askpass, answer no")];
        MakeSecondButtonDefault(alert);
        return RunModal(alert, _state, true) == NSAlertFirstButtonReturn ? @"yes" : @"no";
    }

    alert.messageText = [NSString
        stringWithFormat:NSLocalizedString(@"SSH authentication for “%@”", "SFTP askpass, secret title"), _destination];
    NSSecureTextField *const field = [[NSSecureTextField alloc] initWithFrame:NSMakeRect(0, 0, 280, 22)];
    field.usesSingleLineMode = YES;
    alert.accessoryView = field;
    [alert addButtonWithTitle:NSLocalizedString(@"OK", "")];
    [alert addButtonWithTitle:NSLocalizedString(@"Cancel", "")];
    [alert layout];
    alert.window.initialFirstResponder = field;
    if( RunModal(alert, _state) != NSAlertFirstButtonReturn )
        return nil;
    return field.stringValue;
}

// A window that stays up without blocking anything, e.g. while ssh waits for a touch of a security key.
static NSPanel *ShowNotice(NSString *_prompt, NSString *_destination)
{
    NSTextField *const title = [NSTextField
        labelWithString:[NSString stringWithFormat:NSLocalizedString(@"SSH is waiting for “%@”",
                                                                     "SFTP askpass, notice title, e.g. waiting for a "
                                                                     "security key touch"),
                                                   _destination]];
    title.font = [NSFont boldSystemFontOfSize:NSFont.systemFontSize];
    NSTextField *const text = [NSTextField wrappingLabelWithString:_prompt];
    text.preferredMaxLayoutWidth = 320;
    NSProgressIndicator *const spinner = [[NSProgressIndicator alloc] init];
    spinner.style = NSProgressIndicatorStyleSpinning;
    spinner.controlSize = NSControlSizeSmall;
    spinner.indeterminate = YES;
    [spinner startAnimation:nil];

    NSStackView *const stack = [NSStackView stackViewWithViews:@[title, text, spinner]];
    stack.orientation = NSUserInterfaceLayoutOrientationVertical;
    stack.alignment = NSLayoutAttributeLeading;
    stack.edgeInsets = NSEdgeInsetsMake(16, 20, 16, 20);
    stack.spacing = 8;

    NSPanel *const panel = [[NSPanel alloc] initWithContentRect:NSMakeRect(0, 0, 360, 100)
                                                      styleMask:NSWindowStyleMaskTitled
                                                        backing:NSBackingStoreBuffered
                                                          defer:NO];
    panel.title = NSLocalizedString(@"SSH", "SFTP askpass, notice window title");
    panel.releasedWhenClosed = NO;
    panel.hidesOnDeactivate = NO;
    panel.level = NSFloatingWindowLevel;
    panel.contentView = stack;
    [panel setContentSize:stack.fittingSize];
    [panel center];
    [panel orderFront:nil];
    return panel;
}

// Shows the notice until ssh ends the helper (or the connection goes away), never answers anything.
static void Notify(const AskpassRequest &_request)
{
    NSString *const prompt = DisplayString(_request.prompt);
    NSString *const destination = DisplayString(_request.destination);
    const auto state = std::make_shared<PromptState>();
    __block NSPanel *panel = nil;
    dispatch_async(dispatch_get_main_queue(), ^{
      if( !state->abandoned )
          panel = ShowNotice(prompt, destination);
    });
    const auto deadline = std::chrono::steady_clock::now() + g_MaxWait;
    while( !_request.IsAbandoned() && std::chrono::steady_clock::now() < deadline )
        std::this_thread::sleep_for(g_Poll);
    state->abandoned = true;
    dispatch_async(dispatch_get_main_queue(), ^{
      [panel close];
      panel = nil;
    });
}

static std::optional<std::string> Ask(const AskpassRequest &_request)
{
    if( _request.kind == AskpassRequest::Kind::Notice ) {
        Notify(_request);
        return std::nullopt;
    }

    // One dialog of ours at a time, also across connections.
    [[clang::no_destroy]] static std::timed_mutex serial;
    auto serial_lock = std::unique_lock{serial, std::defer_lock};
    while( !serial_lock.try_lock_for(g_Poll) )
        if( _request.IsAbandoned() )
            return std::nullopt;
    if( _request.IsAbandoned() ) // e.g. the connection was cancelled while another dialog was shown
        return std::nullopt;

    NSString *const prompt = DisplayString(_request.prompt);
    NSString *const destination = DisplayString(_request.destination);
    const AskpassRequest::Kind kind = _request.kind;
    const PromptCategory category = vfs::sftp::ClassifyPrompt(_request.prompt).category;
    const auto state = std::make_shared<PromptState>();

    // The request arrives on a background thread which waits here while the main thread shows the prompt.
    // Connections started on the main thread never get here (see AskpassRequest::interactive).
    __block NSString *answer = nil;
    const dispatch_semaphore_t done = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_main_queue(), ^{
      // released whatever happens, an exception included
      const auto release = at_scope_end([done] { dispatch_semaphore_signal(done); });
      if( !state->abandoned )
          answer = RunPrompt(kind, category, prompt, destination, state);
    });

    const auto wait = [done](std::chrono::milliseconds _timeout) {
        return dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, _timeout.count() * NSEC_PER_MSEC)) == 0;
    };
    const auto deadline = std::chrono::steady_clock::now() + g_MaxWait;
    while( !wait(g_Poll) ) {
        if( _request.IsAbandoned() || std::chrono::steady_clock::now() >= deadline ) {
            // The dialog closes by itself shortly; it's waited for a bit so that the next one doesn't open on top.
            state->abandoned = true;
            wait(std::chrono::duration_cast<std::chrono::milliseconds>(g_CloseGrace));
            return std::nullopt;
        }
    }

    if( answer == nil )
        return std::nullopt;
    return std::string(answer.UTF8String ? answer.UTF8String : "");
}

void InstallSFTPAskpassPrompt()
{
    vfs::sftp::SetInteractiveAskpassHandler(&Ask);
}

} // namespace nc::core
