// Copyright (C) 2015-2025 Michael Kazakov. Subject to GNU General Public License version 3.
#include <Base/CommonPaths.h>
#include <Term/ShellTask.h>
#include <Term/Terminal.h>
#include <Term/View.h>
#include <Term/ScrollView.h>
#include <Term/InputTranslatorImpl.h>
#include <NimbleCommander/Bootstrap/Config.h>
#include <NimbleCommander/States/Terminal/SettingsAdaptor.h>
#include <NimbleCommander/States/Terminal/ShellState.h>
#include <NimbleCommander/Core/Theming/Theme.h>
#include "FilePanelOverlappedTerminal.h"
#include "../Helpers/PanelCommandLine.h"
#include <Base/dispatch_cpp.h>
#include <Utility/StringExtras.h>
#include <Utility/ObjCpp.h>
#include <algorithm>
#include <atomic>
#include <vector>

using namespace nc;
using namespace nc::term;
using namespace std::literals;

static const auto g_BashPromptInputDelay = 10ms;
static const auto g_TaskStartInputDelay = 50ms;
static const auto g_LongProcessDelay = 100ms;
static const auto g_HintBarHeight = 20.;

using nc::panel::cmdline::RunResult;

static nc::panel::cmdline::ShellKind ShellKindOf(ShellTask::ShellType _type) noexcept
{
    switch( _type ) {
        case ShellTask::ShellType::Bash:
            return nc::panel::cmdline::ShellKind::Bash;
        case ShellTask::ShellType::ZSH:
            return nc::panel::cmdline::ShellKind::ZSH;
        case ShellTask::ShellType::TCSH:
            return nc::panel::cmdline::ShellKind::TCSH;
        case ShellTask::ShellType::Unknown:
            return nc::panel::cmdline::ShellKind::Unknown;
    }
    return nc::panel::cmdline::ShellKind::Unknown;
}

@implementation FilePanelOverlappedTerminal {
    NCTermScrollView *m_TermScrollView;
    NSLayoutConstraint *m_TermScrollViewBottom;
    NSTextField *m_HintLabel;
    NSBox *m_HintBar;
    std::unique_ptr<ShellTask> m_Task;
    std::unique_ptr<InputTranslator> m_InputTranslator;
    std::string m_InitalWD;
    std::function<void()> m_OnShellCWDChanged;
    std::function<void()> m_OnLongTaskStarted;
    std::function<void()> m_OnLongTaskFinished;
    std::function<void()> m_OnShellDied;
    std::mutex m_PromptSnapshotLock;
    Terminal::PromptLineSnapshot m_PromptSnapshot;
    std::string m_PendingChDir;
    std::atomic_bool m_HasUserInputSincePrompt;
    std::atomic_bool m_ExpectingChDirPrompt;
    std::atomic_uint64_t m_PromptSeq;
    // Like m_HasUserInputSincePrompt, for commands from the command line, which check it rather than isShellVirgin: it
    // also keeps text typed before the first prompt of a new shell, and a command line that couldn't be written whole.
    nc::panel::cmdline::TypedAtPrompt m_TypedAtPrompt;
    volatile bool m_RunningLongTask;
}

@synthesize onShellCWDChanged = m_OnShellCWDChanged;
@synthesize onLongTaskStarted = m_OnLongTaskStarted;
@synthesize onLongTaskFinished = m_OnLongTaskFinished;
@synthesize onShellDied = m_OnShellDied;

- (id)initWithFrame:(NSRect)frameRect
{
    return [self initWithFrame:frameRect attachToTop:false];
}

- (id)initWithFrame:(NSRect)frameRect attachToTop:(bool)_attach_to_top
{
    self = [super initWithFrame:frameRect];
    if( self ) {
        m_HasUserInputSincePrompt = false;
        m_ExpectingChDirPrompt = false;
        m_PromptSeq = 0;
        m_RunningLongTask = false;
        m_InitalWD = nc::base::CommonPaths::Home();
        __weak FilePanelOverlappedTerminal *weak_self = self;

        m_TermScrollView = [[NCTermScrollView alloc] initWithFrame:self.bounds
                                                       attachToTop:_attach_to_top
                                                          settings:TerminalSettings()];
        m_TermScrollView.translatesAutoresizingMaskIntoConstraints = false;
        m_TermScrollView.view.reportsSizeByOccupiedContent = !_attach_to_top;
        m_TermScrollView.overlapped = !_attach_to_top;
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

        // input translator
        m_InputTranslator = std::make_unique<InputTranslatorImpl>();
        m_InputTranslator->SetOuput([weak_self](std::span<const std::byte> _bytes) {
            FilePanelOverlappedTerminal *const me = weak_self;
            if( me == nil || !me->m_Task )
                return;
            if( !_bytes.empty() ) {
                if( _bytes.size() == 1 && _bytes[0] == std::byte{0x03} &&
                    me->m_Task->State() == ShellTask::TaskState::Shell ) {
                    me->m_HasUserInputSincePrompt.store(false, std::memory_order_release);
                }
                else {
                    me->m_HasUserInputSincePrompt.store(true, std::memory_order_release);
                }
                // Text typed at the prompt would become a part of a command from the command line.
                me->m_TypedAtPrompt.Typed(
                    std::string_view(reinterpret_cast<const char *>(_bytes.data()), _bytes.size()),
                    me->m_Task->State() == ShellTask::TaskState::Shell,
                    _bytes.size() != 1 || _bytes[0] != std::byte{0x03} || me->m_Task->IsAtIdlePrompt());
            }
            me->m_Task->WriteChildInput(std::string_view(reinterpret_cast<const char *>(_bytes.data()), _bytes.size()));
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
                dispatch_to_main_queue([weak_self] {
                    if( FilePanelOverlappedTerminal *const me = weak_self ) {
                        [me->m_TermScrollView.view.fpsDrawer invalidate];
                        [me->m_TermScrollView.view adjustSizes:false];
                    }
                });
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
    m_OnShellCWDChanged = {};
    m_OnLongTaskStarted = {};
    m_OnLongTaskFinished = {};
    m_OnShellDied = {};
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
        const auto &theme = nc::CurrentTheme();
        m_HintBar = [[NSBox alloc] initWithFrame:NSMakeRect(0, 0, 100, g_HintBarHeight)];
        m_HintBar.translatesAutoresizingMaskIntoConstraints = false;
        m_HintBar.boxType = NSBoxCustom;
        m_HintBar.borderWidth = 0.;
        m_HintBar.contentViewMargins = NSMakeSize(0, 0);
        m_HintBar.fillColor = theme.FilePanelsFooterInactiveBackgroundColor();

        m_HintLabel = [NSTextField labelWithString:@""];
        m_HintLabel.translatesAutoresizingMaskIntoConstraints = false;
        m_HintLabel.font = theme.FilePanelsFooterFont();
        m_HintLabel.textColor = theme.FilePanelsFooterTextColor();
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

- (void)onChildOutput:(std::span<const std::byte>)_data
{
    dispatch_assert_background_queue();

    auto &term = m_TermScrollView.terminal;
    term.Feed(_data);
    if( !m_HasUserInputSincePrompt.load(std::memory_order_acquire) && m_Task->State() == ShellTask::TaskState::Shell ) {
        auto snap = term.CapturePromptLineTail();
        const std::lock_guard lock{m_PromptSnapshotLock};
        m_PromptSnapshot = std::move(snap);
    }

    if( !term.IsRenderHeld() ) {
        __weak FilePanelOverlappedTerminal *weak_self = self;
        dispatch_to_main_queue([weak_self] {
            if( FilePanelOverlappedTerminal *const me = weak_self ) {
                [me->m_TermScrollView.view.fpsDrawer invalidate];
                [me->m_TermScrollView.view adjustSizes:false];
            }
        });
    }
}

- (void)onBashPrompt:(std::string_view) [[maybe_unused]] _cwd cwdChanged:(bool)_changed
{
    dispatch_assert_background_queue();
    m_PromptSeq.fetch_add(1, std::memory_order_acq_rel);
    m_HasUserInputSincePrompt.store(false, std::memory_order_release);
    m_TypedAtPrompt.Prompt();
    const bool was_chdir = m_ExpectingChDirPrompt.exchange(false, std::memory_order_acq_rel);

    __weak FilePanelOverlappedTerminal *weak_self = self;
    dispatch_to_main_queue_after(g_BashPromptInputDelay, [weak_self] {
        if( FilePanelOverlappedTerminal *const me = weak_self )
            if( !me->m_HasUserInputSincePrompt.load(std::memory_order_acquire) )
                [me guessWhereCommandLineIs];
    });

    if( was_chdir ) {
        dispatch_to_main_queue([weak_self] {
            if( FilePanelOverlappedTerminal *const me = weak_self ) {
                if( !me->m_PendingChDir.empty() && me.isShellVirgin ) {
                    auto next = std::move(me->m_PendingChDir);
                    me->m_PendingChDir.clear();
                    [me changeWorkingDirectory:next];
                }
            }
        });
    }
    else if( _changed ) {
        dispatch_to_main_queue([weak_self] {
            if( FilePanelOverlappedTerminal *const me = weak_self )
                if( me->m_OnShellCWDChanged )
                    me->m_OnShellCWDChanged();
        });
    }
}

- (void)onTaskStateChanged:(ShellTask::TaskState)_state
{
    __weak FilePanelOverlappedTerminal *weak_self = self;
    if( _state == ShellTask::TaskState::Dead ) {
        dispatch_to_main_queue([weak_self] {
            FilePanelOverlappedTerminal *const me = weak_self;
            if( me && me->m_OnShellDied )
                me->m_OnShellDied();
        });
    }
    if( _state == ShellTask::TaskState::ProgramInternal || _state == ShellTask::TaskState::ProgramExternal ) {
        dispatch_to_main_queue_after(g_TaskStartInputDelay, [weak_self] {
            FilePanelOverlappedTerminal *const me = weak_self;
            if( me == nil )
                return;
            const int task_pid = me->m_Task->ShellChildPID();
            if( task_pid >= 0 )
                dispatch_to_main_queue_after(g_LongProcessDelay, [weak_self, task_pid] {
                    FilePanelOverlappedTerminal *const strong = weak_self;
                    if( strong == nil )
                        return;
                    if( (strong->m_Task->State() == ShellTask::TaskState::ProgramInternal ||
                         strong->m_Task->State() == ShellTask::TaskState::ProgramExternal) &&
                        strong->m_Task->ShellChildPID() == task_pid ) {
                        strong->m_RunningLongTask = true;
                        if( strong->m_OnLongTaskStarted )
                            strong->m_OnLongTaskStarted();
                    }
                });
        });
    }
    else {
        if( m_RunningLongTask ) {
            m_RunningLongTask = false;
            dispatch_to_main_queue([weak_self] {
                if( FilePanelOverlappedTerminal *const me = weak_self )
                    if( me->m_OnLongTaskFinished )
                        me->m_OnLongTaskFinished();
            });
        }
    }
}

- (void)guessWhereCommandLineIs
{
    auto snap = m_TermScrollView.terminal.CapturePromptLineTail();
    const std::lock_guard lock{m_PromptSnapshotLock};
    m_PromptSnapshot = std::move(snap);
}

- (double)bottomGapForLines:(int)_lines_amount
{
    if( _lines_amount < 1 )
        return 0;

    const auto screen_lines_amount = m_TermScrollView.terminal.Height();
    const auto screen_line_index = screen_lines_amount - _lines_amount;
    if( screen_line_index < 0 )
        return m_TermScrollView.bounds.size.height;

    auto view_pt = [m_TermScrollView.view beginningOfScreenLine:screen_line_index];
    const auto local_pt = NSMakePoint(view_pt.x, self.frame.size.height - view_pt.y - m_TermScrollView.viewInsets.top);
    const auto gap = local_pt.y;
    return std::clamp(gap, 0., self.bounds.size.height);
}

- (int)totalScreenLines
{
    return m_TermScrollView.terminal.Height();
}

- (ShellTask::TaskState)state
{
    return m_Task->State();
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
        ConfigureTerminalShell(*m_Task);
        m_Task->ResizeWindow(m_TermScrollView.terminal.Width(), m_TermScrollView.terminal.Height());
        m_TypedAtPrompt.Launched();
        return m_Task->Launch(m_InitalWD.c_str());
    }
    return true;
}

- (bool)hasSupportedShell
{
    return m_Task->GetShellType() != ShellTask::ShellType::Unknown;
}

- (void)changeWorkingDirectory:(const std::string &)_new_dir
{
    if( m_Task->State() == ShellTask::TaskState::Shell ) {
        m_PendingChDir.clear();
        const auto seq = m_PromptSeq.load(std::memory_order_acquire);
        m_ExpectingChDirPrompt.store(true, std::memory_order_release);
        m_Task->ChDir(_new_dir.c_str());
        if( m_Task->State() == ShellTask::TaskState::Shell && m_PromptSeq.load(std::memory_order_acquire) == seq )
            m_ExpectingChDirPrompt.store(false, std::memory_order_release);
    }
    else if( m_ExpectingChDirPrompt.load(std::memory_order_acquire) ) {
        m_PendingChDir = _new_dir;
    }
}

- (bool)isChDirInProgress
{
    return m_ExpectingChDirPrompt.load(std::memory_order_acquire);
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
        m_HasUserInputSincePrompt.store(true, std::memory_order_release);
        m_TypedAtPrompt.Typed(esc, true);
        m_Task->WriteChildInput(esc);
    }
}

- (void)commitShell
{
    if( self.state != ShellTask::TaskState::Shell )
        return;
    m_TypedAtPrompt.Typed("\n", true);
    m_Task->WriteChildInput("\n");
}

- (std::optional<RunResult>)commandLineRefusal
{
    if( self.state != ShellTask::TaskState::Shell || m_PromptSeq.load(std::memory_order_acquire) == 0 ||
        self.isChDirInProgress || !m_Task->IsAtIdlePrompt() )
        return RunResult::Busy;
    // Any input since the prompt counts, also keys that leave the screen as it was, e.g. Escape switching a vi-mode
    // line editor to command mode, or the Ctrl+X prefix: the command would be taken as keys of the editor. Hence not
    // isShellVirgin, which compares the screen.
    if( m_TypedAtPrompt.Any() )
        return RunResult::TextAtPrompt;
    return std::nullopt;
}

- (RunResult)runCommandLine:(const std::string &)_command inFolder:(const std::string &)_folder
{
    dispatch_assert_main_queue();
    if( const std::optional<RunResult> refusal = self.commandLineRefusal )
        return *refusal;
    const auto input = nc::panel::cmdline::ComposeShellInput(
        _command, _folder, m_Task->IsCurrentWD(_folder), ShellKindOf(m_Task->GetShellType()));
    if( !input )
        return input.error();
    // Checked once more together with writing, so that nothing can change in between.
    switch( m_Task->WriteCommandAtIdlePrompt(*input) ) {
        case ShellTask::CommandResult::Sent:
            return RunResult::Sent;
        case ShellTask::CommandResult::Busy:
            return RunResult::Busy;
        case ShellTask::CommandResult::Failed:
            m_TypedAtPrompt.WriteFailed();
            return RunResult::NotReady;
    }
    return RunResult::NotReady;
}

- (bool)isShellVirgin
{
    if( self.state != ShellTask::TaskState::Shell )
        return false;

    if( !m_HasUserInputSincePrompt.load(std::memory_order_acquire) )
        return true;

    Terminal::PromptLineSnapshot snapshot;
    {
        const std::lock_guard lock{m_PromptSnapshotLock};
        snapshot = m_PromptSnapshot;
    }
    return m_TermScrollView.terminal.MatchesPromptLineTail(snapshot);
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

- (bool)canFeedShellWithKeyDown:(NSEvent *)event
{
    if( self.state != ShellTask::TaskState::Shell )
        return false;

    static NSCharacterSet *chars;
    static std::once_flag once;
    std::call_once(once, [] {
        NSMutableCharacterSet *const un = [NSMutableCharacterSet new];
        [un formUnionWithCharacterSet:[NSCharacterSet alphanumericCharacterSet]];
        [un formUnionWithCharacterSet:[NSCharacterSet punctuationCharacterSet]];
        [un formUnionWithCharacterSet:[NSCharacterSet symbolCharacterSet]];
        [un formUnionWithCharacterSet:[NSCharacterSet whitespaceCharacterSet]];
        [un formUnionWithCharacterSet:[NSCharacterSet characterSetWithCharactersInString:@"\u007f"]];
        chars = un;
    });

    NSString *str = event.characters;
    if( str.length == 0 )
        return false;

    bool isin = [chars characterIsMember:[str characterAtIndex:0]]; // consider uing UTF-32 here
    return isin;
}

- (bool)feedShellWithKeyDown:(NSEvent *)event
{
    if( [self canFeedShellWithKeyDown:event] ) {
        [m_TermScrollView.view keyDown:event];
        return true;
    }

    return false;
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

- (void)focusOverlay
{
    [self focusTerminal];
}

- (void)teardownOverlay
{
    [self terminate];
}

@end
