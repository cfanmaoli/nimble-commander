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
#include <mutex>
#include <vector>

using namespace nc;
using namespace nc::term;
using namespace std::literals;

static const auto g_BashPromptInputDelay = 10ms;
static const auto g_HintBarHeight = 20.;

@implementation FilePanelOverlappedTerminal {
    NCTermScrollView *m_TermScrollView;
    NSLayoutConstraint *m_TermScrollViewBottom;
    NSTextField *m_HintLabel;
    NSBox *m_HintBar;
    std::unique_ptr<ShellTask> m_Task;
    std::unique_ptr<InputTranslator> m_InputTranslator;
    std::string m_InitalWD;
    std::function<void()> m_OnShellDied;
    std::mutex m_PromptSnapshotLock;
    Terminal::PromptLineSnapshot m_PromptSnapshot;
    std::string m_PendingChDir;
    std::atomic_bool m_HasUserInputSincePrompt;
    std::atomic_bool m_ExpectingChDirPrompt;
    std::atomic_bool m_PendingOutputRefresh;
    std::atomic_uint64_t m_PromptSeq;
}

@synthesize onShellDied = m_OnShellDied;

- (id)initWithFrame:(NSRect)frameRect
{
    self = [super initWithFrame:frameRect];
    if( self ) {
        m_HasUserInputSincePrompt = false;
        m_ExpectingChDirPrompt = false;
        m_PendingOutputRefresh = false;
        m_PromptSeq = 0;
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
            if( !_bytes.empty() ) {
                if( _bytes.size() == 1 && _bytes[0] == std::byte{0x03} &&
                    me->m_Task->State() == ShellTask::TaskState::Shell ) {
                    me->m_HasUserInputSincePrompt.store(false, std::memory_order_release);
                }
                else {
                    me->m_HasUserInputSincePrompt.store(true, std::memory_order_release);
                }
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
                FilePanelOverlappedTerminal *const target = weak_self;
                if( target != nil && !target->m_PendingOutputRefresh.exchange(true, std::memory_order_seq_cst) ) {
                    dispatch_to_main_queue([weak_self] {
                        if( FilePanelOverlappedTerminal *const me = weak_self ) {
                            me->m_PendingOutputRefresh.store(false, std::memory_order_seq_cst);
                            [me->m_TermScrollView.view.fpsDrawer invalidate];
                            [me->m_TermScrollView.view adjustSizes:false];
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

    if( !term.IsRenderHeld() && !m_PendingOutputRefresh.exchange(true, std::memory_order_seq_cst) ) {
        __weak FilePanelOverlappedTerminal *weak_self = self;
        dispatch_to_main_queue([weak_self] {
            if( FilePanelOverlappedTerminal *const me = weak_self ) {
                me->m_PendingOutputRefresh.store(false, std::memory_order_seq_cst);
                [me->m_TermScrollView.view.fpsDrawer invalidate];
                [me->m_TermScrollView.view adjustSizes:false];
            }
        });
    }
}

- (void)onBashPrompt:(std::string_view) [[maybe_unused]] _cwd cwdChanged:(bool) [[maybe_unused]] _changed
{
    dispatch_assert_background_queue();
    m_PromptSeq.fetch_add(1, std::memory_order_acq_rel);
    m_HasUserInputSincePrompt.store(false, std::memory_order_release);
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
    return self.state == ShellTask::TaskState::Shell && !self.isChDirInProgress &&
           !m_HasUserInputSincePrompt.load(std::memory_order_acquire) && m_Task->IsAtIdlePrompt();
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
        m_Task->WriteChildInput(esc);
    }
}

- (void)execute:(const char *)_binary_name at:(const char *)_binary_dir parameters:(const char *)_params
{
    m_Task->Execute(_binary_name, _binary_dir, _params);
}

- (void)executeWithFullPath:(const std::filesystem::path &)_binary_path
               andArguments:(std::span<const std::string>)_params
                         at:(const std::filesystem::path &)_cwd
{
    m_Task->ExecuteWithFullPath(_binary_path, _params, _cwd);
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
