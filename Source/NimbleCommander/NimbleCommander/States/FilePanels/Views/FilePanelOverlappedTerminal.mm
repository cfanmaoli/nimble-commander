// Copyright (C) 2015-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include <Base/CommonPaths.h>
#include <Term/ShellTask.h>
#include <Term/Terminal.h>
#include <Term/View.h>
#include <Term/ScrollView.h>
#include <Term/InputTranslatorImpl.h>
#include <NimbleCommander/States/Terminal/SettingsAdaptor.h>
#include <NimbleCommander/Core/Theming/Theme.h>
#include "FilePanelOverlappedTerminal.h"
#include <Base/dispatch_cpp.h>
#include <Utility/StringExtras.h>
#include <Utility/ObjCpp.h>
#include <atomic>
#include <cstdint>
#include <mutex>
#include <optional>
#include <utility>
#include <vector>

using namespace nc;
using namespace nc::term;
using namespace std::literals;

static const auto g_BashPromptInputDelay = 10ms;
static const auto g_HintBarHeight = 20.;

namespace {

bool ContainsOpaqueControlByte(std::string_view _bytes) noexcept
{
    for( const char ch : _bytes ) {
        const auto uc = static_cast<unsigned char>(ch);
        if( uc >= 0x20 && uc != 0x7F )
            continue;
        switch( uc ) {
            case '\b':   // 0x08 BS / Ctrl+H
            case '\n':   // 0x0A LF / Enter
            case '\x0b': // 0x0B Ctrl+K (kill to end of line)
            case '\x0c': // 0x0C Ctrl+L (clear screen / redraw prompt)
            case '\r':   // 0x0D CR / Enter
            case '\x15': // 0x15 Ctrl+U (kill line)
            case '\x17': // 0x17 Ctrl+W (kill word)
            case 0x7F:   // DEL / Backspace
                continue;
            default:
                return true;
        }
    }
    return false;
}

// Synchronizes first-prompt readiness, user-input cancellation, and programmatic `cd` tracking/replay
// between the main queue (UI folder changes, keystrokes, commands) and the shell prompt callback
// on a background queue.
class PromptChDirState
{
public:
    enum class InputState : uint8_t {
        Clean,
        Editable,
        Opaque
    };

    struct ChDirRequest {
        bool start_now = false;
        uint64_t chdir_id = 0;
    };

    struct PromptEvent {
        uint64_t launch_gen = 0;
        bool is_first_prompt = false;
        bool had_input = false;
        uint64_t cancel_seq = 0;
        uint64_t completed_chdir_id = 0;
    };

    struct ReplayAction {
        std::optional<std::string> replay_dir;
        bool replay_force = false;
        bool notify_first_prompt = false;
    };

    void ResetForLaunch() noexcept
    {
        const auto lock = std::lock_guard{m_Lock};
        ++m_LaunchGen;
        m_PromptSeq = 0;
        ++m_CancelSeq;
        m_LaunchCancelSeq = m_CancelSeq;
        m_HasUserInputSincePrompt = false;
        m_HasOpaqueUserInput = false;
        m_SubmittedPromptLine = false;
        m_ActiveChDirId = 0;
        m_ActiveChDirCancelSeq = 0;
        m_LaunchChDirIdBase = m_NextChDirId;
        ClearPendingChDirLocked();
    }

    void Terminate() noexcept
    {
        const auto lock = std::lock_guard{m_Lock};
        ++m_LaunchGen;
        ++m_CancelSeq;
        m_HasUserInputSincePrompt = false;
        m_HasOpaqueUserInput = false;
        m_SubmittedPromptLine = false;
        m_ActiveChDirId = 0;
        m_ActiveChDirCancelSeq = 0;
        ClearPendingChDirLocked();
    }

    void RecordUserInput(std::string_view _bytes, bool _shell_state, bool _idle_prompt) noexcept
    {
        if( _bytes.empty() )
            return;
        const auto lock = std::lock_guard{m_Lock};
        if( _bytes == "\x0c" && _shell_state && _idle_prompt && m_PromptSeq > 0 && !m_HasUserInputSincePrompt ) {
            // Ctrl+L on a clean idle prompt redraws the empty prompt without entering command text.
            return;
        }
        ++m_CancelSeq;
        ClearPendingChDirLocked();

        if( _bytes == "\x03" ) {
            if( _shell_state && _idle_prompt && m_PromptSeq > 0 ) {
                m_HasUserInputSincePrompt = false;
                m_HasOpaqueUserInput = false;
                m_SubmittedPromptLine = false;
                return;
            }
            m_HasUserInputSincePrompt = true;
            m_SubmittedPromptLine = true;
            return;
        }
        m_HasUserInputSincePrompt = true;
        if( ContainsOpaqueControlByte(_bytes) )
            m_HasOpaqueUserInput = true;
        // Input typed into a foreground program (not an in-flight programmatic cd) is consumed by that
        // program, so the next shell prompt re-enables snapshot capture and folder following. Unsubmitted
        // text typed before the first prompt or during an in-flight cd stays buffered for the shell.
        const bool in_foreground_program = !_shell_state && m_ActiveChDirId == 0;
        m_SubmittedPromptLine = in_foreground_program || (_bytes.back() == '\r' || _bytes.back() == '\n');
    }

    void RecordCommandSent() noexcept
    {
        const auto lock = std::lock_guard{m_Lock};
        ++m_CancelSeq;
        ClearPendingChDirLocked();
    }

    [[nodiscard]] ChDirRequest
    RequestChDir(std::string_view _dir, bool _shell_state, bool _force = false, bool _prompt_line_clean = false)
    {
        const auto lock = std::lock_guard{m_Lock};
        if( m_ActiveChDirId != 0 ) {
            if( _force || !m_HasUserInputSincePrompt ) {
                m_PendingChDir.assign(_dir);
                m_PendingChDirCancelSeq = m_CancelSeq;
                m_PendingChDirOwnerId = m_ActiveChDirId;
                m_PendingChDirForce = _force;
            }
            return {};
        }
        if( !_shell_state )
            return {};
        if( m_PromptSeq == 0 ) {
            if( _force || !m_HasUserInputSincePrompt ) {
                m_PendingChDir.assign(_dir);
                m_PendingChDirCancelSeq = m_CancelSeq;
                m_PendingChDirOwnerId = 0;
                m_PendingChDirForce = _force;
            }
            return {};
        }
        if( !_force ) {
            if( m_HasOpaqueUserInput )
                return {};
            if( m_HasUserInputSincePrompt && !_prompt_line_clean )
                return {};
        }
        ClearPendingChDirLocked();
        const uint64_t chdir_id = m_NextChDirId++;
        m_ActiveChDirId = chdir_id;
        m_ActiveChDirCancelSeq = m_CancelSeq;
        return {.start_now = true, .chdir_id = chdir_id};
    }

    void ConfirmChDirStarted(uint64_t _chdir_id) noexcept
    {
        const auto lock = std::lock_guard{m_Lock};
        if( m_ActiveChDirId == _chdir_id && m_CancelSeq == m_ActiveChDirCancelSeq ) {
            m_HasUserInputSincePrompt = false;
            m_HasOpaqueUserInput = false;
            m_SubmittedPromptLine = false;
        }
    }

    void CancelChDirStart(uint64_t _chdir_id) noexcept
    {
        const auto lock = std::lock_guard{m_Lock};
        if( m_ActiveChDirId == _chdir_id ) {
            m_ActiveChDirId = 0;
            m_ActiveChDirCancelSeq = 0;
        }
    }

    [[nodiscard]] PromptEvent OnPrompt() noexcept
    {
        const auto lock = std::lock_guard{m_Lock};
        PromptEvent ev;
        ev.launch_gen = m_LaunchGen;
        ev.is_first_prompt = (m_PromptSeq == 0);
        ++m_PromptSeq;
        ev.had_input = m_HasUserInputSincePrompt;
        ev.cancel_seq = m_CancelSeq;
        if( !ev.is_first_prompt ) {
            ev.completed_chdir_id = m_ActiveChDirId;
            const bool chdir_untouched = (ev.completed_chdir_id != 0 && m_CancelSeq == m_ActiveChDirCancelSeq);
            m_ActiveChDirId = 0;
            m_ActiveChDirCancelSeq = 0;
            if( chdir_untouched ) {
                ev.had_input = false;
                m_HasUserInputSincePrompt = false;
                m_HasOpaqueUserInput = false;
                m_SubmittedPromptLine = false;
            }
            else if( m_SubmittedPromptLine ) {
                m_HasUserInputSincePrompt = false;
                m_HasOpaqueUserInput = false;
                m_SubmittedPromptLine = false;
            }
        }
        return ev;
    }

    [[nodiscard]] ReplayAction ConsumePromptReplay(const PromptEvent &_event, bool _is_shell_virgin)
    {
        const auto lock = std::lock_guard{m_Lock};
        ReplayAction action;
        if( _event.launch_gen != m_LaunchGen )
            return action;
        if( _event.is_first_prompt ) {
            bool replayed = false;
            if( !m_PendingChDir.empty() && m_PendingChDirOwnerId == 0 ) {
                std::string next = std::exchange(m_PendingChDir, {});
                const uint64_t pending_seq = m_PendingChDirCancelSeq;
                const bool pending_force = m_PendingChDirForce;
                m_PendingChDirCancelSeq = 0;
                m_PendingChDirOwnerId = 0;
                m_PendingChDirForce = false;
                if( pending_seq == _event.cancel_seq && m_CancelSeq == pending_seq &&
                    (pending_force || (!_event.had_input && _is_shell_virgin)) ) {
                    action.replay_dir = std::move(next);
                    action.replay_force = pending_force;
                    replayed = true;
                }
            }
            if( !replayed && !_event.had_input && m_NextChDirId == m_LaunchChDirIdBase &&
                m_CancelSeq == m_LaunchCancelSeq && m_CancelSeq == _event.cancel_seq ) {
                action.notify_first_prompt = true;
            }
            return action;
        }
        if( _event.completed_chdir_id != 0 && !m_PendingChDir.empty() &&
            m_PendingChDirOwnerId == _event.completed_chdir_id ) {
            std::string next = std::exchange(m_PendingChDir, {});
            const uint64_t pending_seq = m_PendingChDirCancelSeq;
            const bool pending_force = m_PendingChDirForce;
            m_PendingChDirCancelSeq = 0;
            m_PendingChDirOwnerId = 0;
            m_PendingChDirForce = false;
            if( pending_seq == _event.cancel_seq && m_CancelSeq == pending_seq &&
                (pending_force || (!_event.had_input && _is_shell_virgin)) ) {
                action.replay_dir = std::move(next);
                action.replay_force = pending_force;
            }
        }
        return action;
    }

    [[nodiscard]] bool HasSeenFirstPrompt() const noexcept
    {
        const auto lock = std::lock_guard{m_Lock};
        return m_PromptSeq != 0;
    }

    [[nodiscard]] bool IsChDirInProgress() const noexcept
    {
        const auto lock = std::lock_guard{m_Lock};
        return m_ActiveChDirId != 0;
    }

    [[nodiscard]] bool HasUserInputSincePrompt() const noexcept
    {
        const auto lock = std::lock_guard{m_Lock};
        return m_HasUserInputSincePrompt;
    }

    [[nodiscard]] InputState UserInputState() const noexcept
    {
        const auto lock = std::lock_guard{m_Lock};
        if( !m_HasUserInputSincePrompt )
            return InputState::Clean;
        return m_HasOpaqueUserInput ? InputState::Opaque : InputState::Editable;
    }

private:
    void ClearPendingChDirLocked() noexcept
    {
        m_PendingChDir.clear();
        m_PendingChDirCancelSeq = 0;
        m_PendingChDirOwnerId = 0;
        m_PendingChDirForce = false;
    }

    mutable std::mutex m_Lock;
    uint64_t m_LaunchGen = 0;
    uint64_t m_PromptSeq = 0;
    uint64_t m_CancelSeq = 0;
    uint64_t m_LaunchCancelSeq = 0;
    uint64_t m_NextChDirId = 1;
    uint64_t m_LaunchChDirIdBase = 1;
    uint64_t m_ActiveChDirId = 0;
    uint64_t m_ActiveChDirCancelSeq = 0;
    bool m_HasUserInputSincePrompt = false;
    bool m_HasOpaqueUserInput = false;
    bool m_SubmittedPromptLine = false;
    std::string m_PendingChDir;
    uint64_t m_PendingChDirCancelSeq = 0;
    uint64_t m_PendingChDirOwnerId = 0;
    bool m_PendingChDirForce = false;
};

} // namespace

@implementation FilePanelOverlappedTerminal {
    NCTermScrollView *m_TermScrollView;
    NSLayoutConstraint *m_TermScrollViewBottom;
    NSTextField *m_HintLabel;
    NSBox *m_HintBar;
    std::unique_ptr<ShellTask> m_Task;
    std::unique_ptr<InputTranslator> m_InputTranslator;
    std::string m_InitalWD;
    std::function<void()> m_OnShellFirstPrompt;
    std::function<void()> m_OnShellDied;
    std::mutex m_PromptSnapshotLock;
    Terminal::PromptLineSnapshot m_PromptSnapshot;
    std::atomic_bool m_PromptSnapshotDirty;
    PromptChDirState m_PromptSync;
    std::atomic_bool m_PendingOutputRefresh;
}

@synthesize onShellFirstPrompt = m_OnShellFirstPrompt;
@synthesize onShellDied = m_OnShellDied;

- (id)initWithFrame:(NSRect)frameRect
{
    self = [super initWithFrame:frameRect];
    if( self ) {
        m_PendingOutputRefresh = false;
        m_PromptSnapshotDirty = false;
        m_InitalWD = nc::base::CommonPaths::Home();
        __weak FilePanelOverlappedTerminal *weak_self = self;

        m_TermScrollView = [[NCTermScrollView alloc] initWithFrame:self.bounds
                                                       attachToTop:true
                                                          settings:TerminalSettings()];
        m_TermScrollView.translatesAutoresizingMaskIntoConstraints = false;
        [self addSubview:m_TermScrollView];
        [self addConstraints:[NSLayoutConstraint
                                 constraintsWithVisualFormat:@"|-(==0)-[m_TermScrollView]-(==0)-|"
                                                     options:0
                                                     metrics:nil
                                                       views:NSDictionaryOfVariableBindings(m_TermScrollView)]];
        [m_TermScrollView.topAnchor constraintEqualToAnchor:self.topAnchor].active = true;
        m_TermScrollViewBottom = [m_TermScrollView.bottomAnchor constraintEqualToAnchor:self.bottomAnchor];
        m_TermScrollViewBottom.active = true;

        m_Task = std::make_unique<ShellTask>();

        m_InputTranslator = std::make_unique<InputTranslatorImpl>();
        m_InputTranslator->SetOuput([weak_self](std::span<const std::byte> _bytes) {
            FilePanelOverlappedTerminal *const me = weak_self;
            if( me == nil || !me->m_Task )
                return;
            const std::string_view input{reinterpret_cast<const char *>(_bytes.data()), _bytes.size()};
            if( !input.empty() ) {
                // Flush any deferred prompt snapshot before user input mutates the prompt line.
                [me capturePromptLineSnapshotIfDirtyAndIdle];
                const bool in_shell = me->m_Task->State() == ShellTask::TaskState::Shell;
                const bool idle_prompt =
                    (in_shell && (input == "\x03" || input == "\x0c")) && me->m_Task->IsAtIdlePrompt();
                me->m_PromptSync.RecordUserInput(input, in_shell, idle_prompt);
            }
            me->m_Task->WriteChildInput(input);
        });

        auto &terminal = m_TermScrollView.terminal;
        terminal.SetOnOutput([weak_self](std::span<const std::byte> _bytes) {
            if( FilePanelOverlappedTerminal *const me = weak_self; me != nil && me->m_Task )
                me->m_Task->WriteChildInput(
                    std::string_view(reinterpret_cast<const char *>(_bytes.data()), _bytes.size()));
        });
        terminal.SetOnBell([] { dispatch_to_main_queue([] { NSBeep(); }); });
        terminal.SetOnRenderHoldChanged([weak_self](bool _held) {
            if( !_held ) {
                FilePanelOverlappedTerminal *const target = weak_self;
                if( target != nil && !target->m_PendingOutputRefresh.exchange(true, std::memory_order_seq_cst) ) {
                    dispatch_to_main_queue([weak_self] {
                        if( FilePanelOverlappedTerminal *const me = weak_self ) {
                            me->m_PendingOutputRefresh.store(false, std::memory_order_seq_cst);
                            [me capturePromptLineSnapshotIfDirtyAndIdle];
                            [me->m_TermScrollView.view scheduleOutputRefresh];
                        }
                    });
                }
            }
        });

        [m_TermScrollView.view AttachToInputTranslator:m_InputTranslator.get()];
        m_TermScrollView.onScreenResized = [weak_self](int _sx, int _sy) {
            if( FilePanelOverlappedTerminal *const me = weak_self )
                me->m_Task->ResizeWindow(_sx, _sy);
        };

        m_Task->SetOnChildOutput([weak_self](const std::span<const std::byte> _data) {
            [static_cast<FilePanelOverlappedTerminal *>(weak_self) onChildOutput:_data];
        });
        m_Task->SetOnPwdPrompt([weak_self](const std::string_view _cwd, bool _changed) {
            [static_cast<FilePanelOverlappedTerminal *>(weak_self) onBashPrompt:_cwd cwdChanged:_changed];
        });
        m_Task->SetOnStateChange([weak_self](ShellTask::TaskState _state) {
            [static_cast<FilePanelOverlappedTerminal *>(weak_self) onTaskStateChanged:_state];
        });
    }
    return self;
}

- (void)dealloc
{
    [self teardownTerminal];
}

- (void)terminate
{
    dispatch_assert_main_queue();
    [self teardownTerminal];
}

- (void)teardownTerminal
{
    if( m_Task ) {
        m_Task->SetOnChildOutput({});
        m_Task->SetOnPwdPrompt({});
        m_Task->SetOnStateChange({});
        m_Task->Terminate();
    }
    if( m_InputTranslator )
        m_InputTranslator->SetOuput({});
    if( m_TermScrollView ) {
        [m_TermScrollView.view AttachToInputTranslator:nullptr];
        m_TermScrollView.onScreenResized = nil;
        auto &terminal = m_TermScrollView.terminal;
        terminal.SetOnOutput({});
        terminal.SetOnBell({});
        terminal.SetOnRenderHoldChanged({});
    }
    m_OnShellFirstPrompt = {};
    m_OnShellDied = {};
    m_PromptSync.Terminate();
}

- (NSString *)hint
{
    return m_HintLabel ? m_HintLabel.stringValue : nil;
}

- (void)setHint:(NSString *)_hint
{
    if( _hint == nil ) {
        [m_HintBar removeFromSuperview];
        m_HintBar = nil;
        m_HintLabel = nil;
        m_TermScrollViewBottom.constant = 0.;
        return;
    }

    if( m_HintBar == nil ) {
        const auto theme = nc::CurrentTheme();
        m_HintBar = [[NSBox alloc] initWithFrame:NSMakeRect(0, 0, 100, g_HintBarHeight)];
        m_HintBar.translatesAutoresizingMaskIntoConstraints = false;
        m_HintBar.boxType = NSBoxCustom;
        m_HintBar.borderWidth = 0.;
        m_HintBar.contentViewMargins = NSMakeSize(0, 0);
        m_HintBar.fillColor = theme->FilePanelsFooterInactiveBackgroundColor();

        m_HintLabel = [NSTextField labelWithString:@""];
        m_HintLabel.translatesAutoresizingMaskIntoConstraints = false;
        m_HintLabel.font = theme->FilePanelsFooterFont();
        m_HintLabel.textColor = theme->FilePanelsFooterTextColor();
        m_HintLabel.alignment = NSTextAlignmentCenter;
        m_HintLabel.lineBreakMode = NSLineBreakByTruncatingTail;
        [m_HintLabel setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow
                                              forOrientation:NSLayoutConstraintOrientationHorizontal];
        [m_HintBar addSubview:m_HintLabel];
        [self addSubview:m_HintBar];

        [NSLayoutConstraint activateConstraints:@[
            [m_HintBar.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
            [m_HintBar.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
            [m_HintBar.bottomAnchor constraintEqualToAnchor:self.bottomAnchor],
            [m_HintBar.heightAnchor constraintEqualToConstant:g_HintBarHeight],
            [m_HintLabel.leadingAnchor constraintEqualToAnchor:m_HintBar.leadingAnchor constant:6.],
            [m_HintLabel.trailingAnchor constraintEqualToAnchor:m_HintBar.trailingAnchor constant:-6.],
            [m_HintLabel.centerYAnchor constraintEqualToAnchor:m_HintBar.centerYAnchor]
        ]];
        m_TermScrollViewBottom.constant = -g_HintBarHeight;
    }
    m_HintLabel.stringValue = _hint;
}

- (void)capturePromptLineSnapshotIfDirtyAndIdle
{
    if( !m_Task || !m_TermScrollView )
        return;
    if( !m_PromptSnapshotDirty.exchange(false, std::memory_order_acq_rel) )
        return;
    if( !m_PromptSync.HasUserInputSincePrompt() && !m_PromptSync.IsChDirInProgress() &&
        m_Task->State() == ShellTask::TaskState::Shell ) {
        auto snap = m_TermScrollView.terminal.CapturePromptLineTail();
        const std::lock_guard lock{m_PromptSnapshotLock};
        m_PromptSnapshot = std::move(snap);
    }
}

- (void)onChildOutput:(std::span<const std::byte>)_data
{
    dispatch_assert_background_queue();

    auto &term = m_TermScrollView.terminal;
    term.Feed(_data);
    if( !m_PromptSync.HasUserInputSincePrompt() && !m_PromptSync.IsChDirInProgress() &&
        m_Task->State() == ShellTask::TaskState::Shell ) {
        m_PromptSnapshotDirty.store(true, std::memory_order_release);
    }

    if( !term.IsRenderHeld() && !m_PendingOutputRefresh.exchange(true, std::memory_order_seq_cst) ) {
        __weak FilePanelOverlappedTerminal *weak_self = self;
        dispatch_to_main_queue([weak_self] {
            if( FilePanelOverlappedTerminal *const me = weak_self ) {
                me->m_PendingOutputRefresh.store(false, std::memory_order_seq_cst);
                [me capturePromptLineSnapshotIfDirtyAndIdle];
                [me->m_TermScrollView.view scheduleOutputRefresh];
            }
        });
    }
}

- (void)onBashPrompt:(std::string_view) [[maybe_unused]] _cwd cwdChanged:(bool) [[maybe_unused]] _changed
{
    dispatch_assert_background_queue();
    const auto ev = m_PromptSync.OnPrompt();

    __weak FilePanelOverlappedTerminal *weak_self = self;
    dispatch_to_main_queue_after(g_BashPromptInputDelay, [weak_self] {
        if( FilePanelOverlappedTerminal *const me = weak_self )
            if( !me->m_PromptSync.HasUserInputSincePrompt() && !me->m_PromptSync.IsChDirInProgress() )
                [me guessWhereCommandLineIs];
    });

    if( ev.is_first_prompt || ev.completed_chdir_id != 0 ) {
        dispatch_to_main_queue([weak_self, ev] {
            if( FilePanelOverlappedTerminal *const me = weak_self ) {
                const bool is_virgin = me.isShellVirgin;
                const auto action = me->m_PromptSync.ConsumePromptReplay(ev, is_virgin);
                if( action.replay_dir ) {
                    if( action.replay_force )
                        [me forceChangeWorkingDirectory:*action.replay_dir];
                    else
                        [me changeWorkingDirectory:*action.replay_dir];
                }
                else if( action.notify_first_prompt && me->m_OnShellFirstPrompt ) {
                    me->m_OnShellFirstPrompt();
                }
            }
        });
    }
}

- (void)onTaskStateChanged:(ShellTask::TaskState)_state
{
    if( _state == ShellTask::TaskState::Dead ) {
        __weak FilePanelOverlappedTerminal *weak_self = self;
        dispatch_to_main_queue([weak_self] {
            FilePanelOverlappedTerminal *const me = weak_self;
            if( me && me->m_OnShellDied )
                me->m_OnShellDied();
        });
    }
}

- (void)guessWhereCommandLineIs
{
    m_PromptSnapshotDirty.store(false, std::memory_order_release);
    auto snap = m_TermScrollView.terminal.CapturePromptLineTail();
    const std::lock_guard lock{m_PromptSnapshotLock};
    m_PromptSnapshot = std::move(snap);
}

- (ShellTask::TaskState)state
{
    return m_Task->State();
}

- (bool)isAnythingRunning
{
    const auto s = self.state;
    return s == ShellTask::TaskState::ProgramInternal || s == ShellTask::TaskState::ProgramExternal;
}

- (bool)isReadyForCommandExecution
{
    return self.state == ShellTask::TaskState::Shell && m_PromptSync.HasSeenFirstPrompt() && !self.isChDirInProgress &&
           !m_PromptSync.HasUserInputSincePrompt() && m_Task->IsAtIdlePrompt();
}

- (NCTermView *)termView
{
    return m_TermScrollView.view;
}

- (NCTermScrollView *)termScrollView
{
    return m_TermScrollView;
}

- (bool)runShell:(const std::string &)_initial_wd
{
    if( !_initial_wd.empty() )
        m_InitalWD = _initial_wd;

    const auto s = m_Task->State();
    if( s == ShellTask::TaskState::Inactive || s == ShellTask::TaskState::Dead ) {
        m_PromptSync.ResetForLaunch();
        ConfigureTerminalShell(*m_Task);
        m_Task->ResizeWindow(m_TermScrollView.terminal.Width(), m_TermScrollView.terminal.Height());
        return m_Task->Launch(m_InitalWD.c_str());
    }
    return true;
}

- (bool)hasSupportedShell
{
    return m_Task->GetShellType() != ShellTask::ShellType::Unknown;
}

- (bool)matchesPromptLineSnapshot
{
    [self capturePromptLineSnapshotIfDirtyAndIdle];
    Terminal::PromptLineSnapshot snapshot;
    {
        const std::lock_guard lock{m_PromptSnapshotLock};
        snapshot = m_PromptSnapshot;
    }
    return m_TermScrollView.terminal.MatchesPromptLineTail(snapshot);
}

- (void)performChangeWorkingDirectory:(const std::string &)_dir force:(bool)_force
{
    const bool in_shell = m_Task->State() == ShellTask::TaskState::Shell;
    const bool prompt_line_clean = !_force && in_shell && [self matchesPromptLineSnapshot];
    const auto req = m_PromptSync.RequestChDir(_dir, in_shell, _force, prompt_line_clean);
    if( !req.start_now )
        return;
    if( m_Task->ChDir(_dir.c_str()) )
        m_PromptSync.ConfirmChDirStarted(req.chdir_id);
    else
        m_PromptSync.CancelChDirStart(req.chdir_id);
}

- (void)changeWorkingDirectory:(const std::string &)_new_dir
{
    [self performChangeWorkingDirectory:_new_dir force:false];
}

- (void)forceChangeWorkingDirectory:(const std::string &)_directory
{
    [self performChangeWorkingDirectory:_directory force:true];
}

- (bool)hasSeenFirstPrompt
{
    return m_PromptSync.HasSeenFirstPrompt();
}

- (bool)isChDirInProgress
{
    return m_PromptSync.IsChDirInProgress();
}

- (void)focusTerminal
{
    [self.window makeFirstResponder:m_TermScrollView.view];
}

- (std::string)cwd
{
    return m_Task->CWD();
}

- (void)feedShellWithInput:(const std::string &)_input
{
    if( self.state != ShellTask::TaskState::Shell )
        return;

    if( !Task::IsSafeForShellFeed(_input) ) {
        NSBeep();
        return;
    }

    auto esc = Task::EscapeShellFeed(_input);
    if( !esc.empty() ) {
        esc += ' ';
        [self capturePromptLineSnapshotIfDirtyAndIdle];
        m_PromptSync.RecordUserInput(esc, true, false);
        m_Task->WriteChildInput(esc);
    }
}

- (void)execute:(const char *)_binary_name at:(const char *)_binary_dir parameters:(const char *)_params
{
    m_PromptSync.RecordCommandSent();
    m_Task->Execute(_binary_name, _binary_dir, _params);
}

- (void)executeWithFullPath:(const std::filesystem::path &)_binary_path
               andArguments:(std::span<const std::string>)_params
                         at:(const std::filesystem::path &)_cwd
{
    m_PromptSync.RecordCommandSent();
    m_Task->ExecuteWithFullPath(_binary_path, _params, _cwd);
}

- (bool)isShellVirgin
{
    if( self.state != ShellTask::TaskState::Shell )
        return false;

    switch( m_PromptSync.UserInputState() ) {
        case PromptChDirState::InputState::Clean:
            return true;
        case PromptChDirState::InputState::Opaque:
            return false;
        case PromptChDirState::InputState::Editable:
            return [self matchesPromptLineSnapshot];
    }
}

- (void)runPasteMenu:(const std::vector<std::string> &)_strings
{
    NSMenu *menu = [[NSMenu alloc] init];

    menu.font = m_TermScrollView.view.font;

    for( auto &i : _strings ) {
        NSMenuItem *it = [[NSMenuItem alloc] init];
        it.title = [NSString stringWithUTF8StdString:i];
        it.target = self;
        it.action = @selector(handlePasteMenuItem:);
        [menu addItem:it];
    }

    [menu popUpMenuPositioningItem:nil atLocation:NSMakePoint(0, 0) inView:self];
}

- (void)handlePasteMenuItem:(id)_sender
{
    if( auto it = objc_cast<NSMenuItem>(_sender) )
        [self feedShellWithInput:it.title.fileSystemRepresentationSafe];
}

- (NSString *)overlayIdentifier
{
    return NCPanelOverlayIdentifierTerminal;
}

- (NSView *)overlayView
{
    return self;
}

- (bool)overlayAcceptsFocus
{
    return true;
}

- (NCPanelOverlayTabSwitchPolicy)overlayTabSwitchPolicy
{
    return NCPanelOverlayTabSwitchFollowOwner;
}

- (bool)overlayProtectsSlotFromTransientOverlays
{
    return true;
}

- (NSString *)overlaySplitRatioKey
{
    return NCPanelOverlayIdentifierTerminal;
}

- (void)focusOverlay
{
    [self focusTerminal];
}

- (void)teardownOverlay
{
    [self terminate];
}

@end
