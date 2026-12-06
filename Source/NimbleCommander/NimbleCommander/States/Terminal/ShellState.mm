// Copyright (C) 2013-2025 Michael Kazakov. Subject to GNU General Public License version 3.
#include "ShellState.h"
#include <Base/CommonPaths.h>
#include <Utility/NativeFSManager.h>
#include <Utility/PathManip.h>
#include <NimbleCommander/Core/Alert.h>
#include <NimbleCommander/Bootstrap/Config.h>
#include <NimbleCommander/Core/Theming/Theme.h>
#include <Utility/ActionsShortcutsManager.h>
#include <NimbleCommander/States/MainWindowController.h>
#include <Term/ShellTask.h>
#include <Term/Terminal.h>
#include <Term/Log.h>
#include <Term/View.h>
#include <Term/ScrollView.h>
#include <Term/InputTranslatorImpl.h>
#include <Term/Settings.h>
#include <Term/ChildrenTracker.h>
#include "SettingsAdaptor.h"
#include <NimbleCommander/States/FilePanels/Helpers/PanelCommandLine.h>
#include <Base/dispatch_cpp.h>
#include <Utility/StringExtras.h>
#include <chrono>
#include <fmt/core.h>

using namespace nc;
using namespace nc::term;

static const auto g_UseDefault = "terminal.useDefaultLoginShell";
static const auto g_CustomPath = "terminal.customShellPath";

void nc::term::ConfigureTerminalShell(ShellTask &_shell)
{
    if( _shell.State() == ShellTask::TaskState::Dead )
        _shell.Terminate();
    const auto &config = GlobalConfig();
    if( !config.GetBool(g_UseDefault) && config.Has(g_CustomPath) )
        _shell.SetShellPath(config.GetString(g_CustomPath));
    else
        _shell.SetShellPath(ShellTask::DefaultShellPath());
}

void nc::term::ReportTerminalLaunchFailure(NSWindow *_window, bool _supported_shell)
{
    NSAlert *const alert = [[NSAlert alloc] init];
    alert.messageText =
        NSLocalizedString(@"Nimble Commander-Fork couldn’t start the terminal", "Terminal startup error");
    alert.informativeText =
        _supported_shell ? NSLocalizedString(@"Check the shell path in Nimble Commander-Fork Settings → Terminal.",
                                             "Invalid terminal shell path")
                         : NSLocalizedString(@"In Nimble Commander-Fork Settings → Terminal, set Command (complete "
                                             @"path) to /bin/zsh or choose bash or tcsh.",
                                             "Unsupported terminal shell");
    [alert addButtonWithTitle:NSLocalizedString(@"OK", "")];
    if( _window )
        [alert beginSheetModalForWindow:_window completionHandler:nil];
    else
        [alert runModal];
}

// How long a command line from the panels waits for a shell that has just been started to show its first prompt.
static constexpr auto g_CommandLineStartTimeout = std::chrono::seconds(10);
static constexpr auto g_CommandLinePollPeriod = std::chrono::milliseconds(50);

using nc::panel::cmdline::RunResult;

namespace {

// A command line from the panels that waits for the shell's first prompt.
struct PendingCommandLine {
    std::string command;
    std::string cwd;
    std::function<void(RunResult)> completion;
    std::chrono::steady_clock::time_point deadline;
};

nc::panel::cmdline::ShellKind ShellKindOf(ShellTask::ShellType _type) noexcept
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

RunResult RunResultOf(ShellTask::CommandResult _result) noexcept
{
    switch( _result ) {
        case ShellTask::CommandResult::Sent:
            return RunResult::Sent;
        case ShellTask::CommandResult::Busy:
            return RunResult::Busy;
        case ShellTask::CommandResult::Failed:
            return RunResult::NotReady;
    }
    return RunResult::NotReady;
}

} // namespace

@implementation NCTermShellState {
    NCTermScrollView *m_TermScrollView;
    std::unique_ptr<ShellTask> m_Task;
    std::unique_ptr<InputTranslator> m_InputTranslator;
    NSLayoutConstraint *m_TopLayoutConstraint;
    nc::utility::NativeFSManager *m_NativeFSManager;
    const nc::utility::ActionsShortcutsManager *m_ActionsShortcutsManager;
    std::string m_InitalWD;
    std::string m_WindowTitle;
    std::unique_ptr<ChildrenTracker> m_ChildrenTracker;
    nc::panel::cmdline::TypedAtPrompt m_TypedAtPrompt;
    std::optional<PendingCommandLine> m_PendingCommandLine; // main queue only
}

- (id)initWithFrame:(NSRect)frameRect
            nativeFSManager:(nc::utility::NativeFSManager &)_native_fs_man
    actionsShortcutsManager:(const nc::utility::ActionsShortcutsManager &)_actions_shortcuts_manager
{
    self = [super initWithFrame:frameRect];
    if( self ) {
        __weak NCTermShellState *weak_self = self;
        m_NativeFSManager = &_native_fs_man;
        m_ActionsShortcutsManager = &_actions_shortcuts_manager;
        m_InitalWD = nc::base::CommonPaths::Home();

        m_TermScrollView = [[NCTermScrollView alloc] initWithFrame:self.bounds
                                                       attachToTop:true
                                                          settings:TerminalSettings()];
        m_TermScrollView.translatesAutoresizingMaskIntoConstraints = false;
        [self addSubview:m_TermScrollView];
        const auto views = NSDictionaryOfVariableBindings(m_TermScrollView);
        [self addConstraints:[NSLayoutConstraint constraintsWithVisualFormat:@"|-(==0)-[m_TermScrollView]-(==0)-|"
                                                                     options:0
                                                                     metrics:nil
                                                                       views:views]];
        [self addConstraints:[NSLayoutConstraint constraintsWithVisualFormat:@"V:|-(==0@250)-[m_TermScrollView]-(==0)-|"
                                                                     options:0
                                                                     metrics:nil
                                                                       views:views]];

        m_Task = std::make_unique<ShellTask>();

        m_InputTranslator = std::make_unique<InputTranslatorImpl>();
        m_InputTranslator->SetOuput([weak_self](std::span<const std::byte> _bytes) {
            NCTermShellState *const me = weak_self;
            if( me == nil || !me->m_Task )
                return;
            if( !_bytes.empty() ) {
                // Text typed at the prompt would become a part of a command line typed from the panels.
                me->m_TypedAtPrompt.Typed(
                    std::string_view(reinterpret_cast<const char *>(_bytes.data()), _bytes.size()),
                    me->m_Task->State() == ShellTask::TaskState::Shell,
                    _bytes.size() != 1 || _bytes[0] != std::byte{0x03} || me->m_Task->IsAtIdlePrompt());
                // The user takes over: a command line from the panels waiting for the first prompt is given up.
                dispatch_or_run_in_main_queue([weak_self] {
                    if( NCTermShellState *const strong = weak_self )
                        [strong finishPendingCommandLine:RunResult::TextAtPrompt];
                });
            }
            me->m_Task->WriteChildInput(std::string_view(reinterpret_cast<const char *>(_bytes.data()), _bytes.size()));
        });

        auto &terminal = m_TermScrollView.terminal;
        terminal.SetOnOutput([weak_self](std::span<const std::byte> _bytes) {
            if( NCTermShellState *const me = weak_self; me != nil && me->m_Task )
                me->m_Task->WriteChildInput(
                    std::string_view(reinterpret_cast<const char *>(_bytes.data()), _bytes.size()));
        });
        terminal.SetOnBell([] { dispatch_to_main_queue([] { NSBeep(); }); });
        terminal.SetOnTitleChanged([weak_self](const std::string &_title) {
            dispatch_to_main_queue([weak_self, _title] {
                if( NCTermShellState *const me = weak_self ) {
                    me->m_WindowTitle = _title;
                    [me updateTitle];
                }
            });
        });
        terminal.SetOnRenderHoldChanged([weak_self](bool _held) {
            if( !_held ) {
                dispatch_to_main_queue([weak_self] {
                    if( NCTermShellState *const me = weak_self ) {
                        [me->m_TermScrollView.view.fpsDrawer invalidate];
                        [me->m_TermScrollView.view adjustSizes:false];
                    }
                });
            }
        });
        terminal.SetOnClipboardWrite([](std::string_view _text) {
            std::string copy(_text);
            dispatch_to_main_queue([copy = std::move(copy)] {
                NSString *const str = [[NSString alloc] initWithBytes:copy.data()
                                                               length:copy.size()
                                                             encoding:NSUTF8StringEncoding];
                if( str ) {
                    NSPasteboard *const pb = NSPasteboard.generalPasteboard;
                    [pb clearContents];
                    [pb setString:str forType:NSPasteboardTypeString];
                }
            });
        });

        [m_TermScrollView.view AttachToInputTranslator:m_InputTranslator.get()];
        m_TermScrollView.onScreenResized = [weak_self](int _sx, int _sy) {
            if( NCTermShellState *const me = weak_self ) {
                me->m_Task->ResizeWindow(_sx, _sy);
                [me updateTitle];
            }
        };

        self.wantsLayer = true;

        [NSWorkspace.sharedWorkspace.notificationCenter addObserver:self
                                                           selector:@selector(volumeWillUnmount:)
                                                               name:NSWorkspaceWillUnmountNotification
                                                             object:nil];
    }
    return self;
}

- (void)dealloc
{
    [NSWorkspace.sharedWorkspace.notificationCenter removeObserver:self];
    [self teardownTerminal];
}

- (BOOL)canDrawSubviewsIntoLayer
{
    return true;
}

- (BOOL)isOpaque
{
    return true;
}

- (void)drawRect:(NSRect)dirtyRect
{
    // can't use updateLayer, as canDrawSubviewsIntoLayer=true, so use drawRect
    [CurrentTheme().TerminalOverlayColor() set];
    NSRectFill(dirtyRect);
}

- (NSView *)windowStateContentView
{
    return self;
}

- (NSToolbar *)windowStateToolbar
{
    return nil;
}

- (ShellTask &)task
{
    assert(m_Task);
    return *m_Task;
}

- (std::string)initialWD
{
    return m_InitalWD;
}

- (void)setInitialWD:(const std::string &)_wd
{
    if( !_wd.empty() )
        m_InitalWD = _wd;
}

- (void)windowStateDidBecomeAssigned
{
    m_TopLayoutConstraint = [NSLayoutConstraint constraintWithItem:m_TermScrollView
                                                         attribute:NSLayoutAttributeTop
                                                         relatedBy:NSLayoutRelationEqual
                                                            toItem:self.window.contentLayoutGuide
                                                         attribute:NSLayoutAttributeTop
                                                        multiplier:1
                                                          constant:0];
    m_TopLayoutConstraint.active = true;
    [self layoutSubtreeIfNeeded];

    __weak NCTermShellState *weakself = self;
    m_Task->SetOnChildOutput([=](const std::span<const std::byte> _data) {
        const auto strongself = weakself;
        if( !strongself )
            return;

        [strongself dumpRawInputIfRequired:_data];

        auto &term = strongself->m_TermScrollView.terminal;
        term.Feed(_data);
        if( !term.IsRenderHeld() ) {
            dispatch_to_main_queue([weakself] {
                if( NCTermShellState *const me = weakself ) {
                    [me->m_TermScrollView.view.fpsDrawer invalidate];
                    [me->m_TermScrollView.view adjustSizes:false];
                }
            });
        }
    });

    m_Task->SetOnPwdPrompt([=]([[maybe_unused]] const std::string_view _cwd, [[maybe_unused]] bool _changed) {
        if( const auto strongself = weakself ) {
            strongself->m_TypedAtPrompt.Prompt();
            dispatch_to_main_queue([weakself] {
                if( NCTermShellState *const me = weakself ) {
                    me->m_WindowTitle.clear();
                    [me updateTitle];
                }
            });
        }
    });

    __weak NCMainWindowController *weak_controller = static_cast<NCMainWindowController *>(self.window.delegate);
    m_Task->SetOnStateChange([weakself, weak_controller](ShellTask::TaskState _new_state) {
        if( const auto strongself = weakself )
            [strongself taskStateChanged:_new_state];
        if( _new_state == ShellTask::TaskState::Dead )
            dispatch_to_main_queue([weakself, weak_controller] { [weak_controller terminalShellDidExit:weakself]; });
    });

    // need right CWD here
    if( m_Task->State() == ShellTask::TaskState::Inactive || m_Task->State() == ShellTask::TaskState::Dead ) {
        ConfigureTerminalShell(*m_Task);
        m_Task->ResizeWindow(m_TermScrollView.terminal.Width(), m_TermScrollView.terminal.Height());
        m_TypedAtPrompt.Launched();
        m_Task->Launch(m_InitalWD.c_str());
    }

    [self.window makeFirstResponder:m_TermScrollView.view];
    [self updateTitle];
    [m_TermScrollView tile];
    [m_TermScrollView.view adjustSizes:true];
}

- (void)windowStateWillClose
{
    // Closing the window is no failure to report.
    [self finishPendingCommandLine:RunResult::WindowClosed];
}

- (void)windowStateDidResign
{
    m_TopLayoutConstraint.active = false;
    // A hidden terminal never gets a command line typed into it.
    [self finishPendingCommandLine:RunResult::NotReady];
}

- (NSString *)buildTitle
{
    // NB! may be called from a background thread
    const auto sx = m_TermScrollView.terminal.Width();
    const auto sy = m_TermScrollView.terminal.Height();

    std::string title;

    if( !m_WindowTitle.empty() ) {
        title = fmt::format("{} \u2015 {}x{}", m_WindowTitle, sx, sy);
    }
    else {
        auto children = m_Task->ChildrenList();
        if( children.empty() ) {
            title = fmt::format("{} \u2015 {}x{}", EnsureTrailingSlash(m_Task->CWD()), sx, sy);
        }
        else {
            title =
                fmt::format("{} \u2015 {} \u2015 {}x{}", EnsureTrailingSlash(m_Task->CWD()), children.back(), sx, sy);
        }
    }
    return [NSString stringWithUTF8StdString:title];
}

- (void)updateTitle
{
    NSString *new_title = [self buildTitle];
    dispatch_or_run_in_main_queue([=] { self.window.title = new_title; });
}

- (void)chDir:(const std::string &)_new_dir
{
    m_Task->ChDir(_new_dir.c_str());
}

- (void)execute:(const char *)_binary_name at:(const char *)_binary_dir
{
    [self execute:_binary_name at:_binary_dir parameters:nullptr];
}

- (void)execute:(const char *)_binary_name at:(const char *)_binary_dir parameters:(const char *)_params
{
    m_Task->Execute(_binary_name, _binary_dir, _params);
}

- (void)executeWithFullPath:(const std::filesystem::path &)_binary_path
               andArguments:(std::span<const std::string>)_params
{
    m_Task->ExecuteWithFullPath(_binary_path, _params);
}

- (void)executeWithFullPath:(const std::filesystem::path &)_binary_path
               andArguments:(std::span<const std::string>)_params
                         at:(const std::filesystem::path &)_cwd
{
    m_Task->ExecuteWithFullPath(_binary_path, _params, _cwd);
}

- (bool)isShellAlive
{
    const auto state = m_Task->State();
    return state != ShellTask::TaskState::Inactive && state != ShellTask::TaskState::Dead;
}

- (bool)canLaunchShell
{
    if( !self.isShellAlive )
        ConfigureTerminalShell(*m_Task);
    return m_Task->GetShellType() != ShellTask::ShellType::Unknown;
}

- (std::optional<RunResult>)commandLineRefusal
{
    if( !m_Task->IsAtIdlePrompt() )
        return RunResult::Busy;
    // Any key since the prompt counts, also one that leaves the screen as it was, e.g. Escape in a vi-mode editor.
    if( m_TypedAtPrompt.Any() )
        return RunResult::TextAtPrompt;
    return std::nullopt;
}

- (RunResult)runCommandLine:(const std::string &)_command at:(const std::string &)_cwd
{
    dispatch_assert_main_queue();
    // The cheap checks first: this runs every few milliseconds while a new shell starts.
    if( const std::optional<RunResult> refusal = self.commandLineRefusal )
        return *refusal;
    const auto input = nc::panel::cmdline::ComposeShellInput(
        _command, _cwd, m_Task->IsCurrentWD(_cwd), ShellKindOf(m_Task->GetShellType()));
    if( !input )
        return input.error();
    // Checked once more together with writing, so that nothing can change in between.
    const ShellTask::CommandResult result = m_Task->WriteCommandAtIdlePrompt(*input);
    if( result == ShellTask::CommandResult::Failed )
        m_TypedAtPrompt.WriteFailed();
    return RunResultOf(result);
}

- (void)runCommandLineWhenReady:(const std::string &)_command
                             at:(const std::string &)_cwd
                     completion:(std::function<void(RunResult)>)_completion
{
    dispatch_assert_main_queue();
    if( m_PendingCommandLine ) {
        if( _completion )
            _completion(RunResult::Busy);
        return;
    }
    m_PendingCommandLine = PendingCommandLine{.command = _command,
                                              .cwd = _cwd,
                                              .completion = std::move(_completion),
                                              .deadline = std::chrono::steady_clock::now() + g_CommandLineStartTimeout};
    [self checkPendingCommandLine];
}

// Runs the pending command line once the shell waits at its prompt, polling until then.
- (void)checkPendingCommandLine
{
    if( !m_PendingCommandLine )
        return;
    if( !self.isShellAlive || std::chrono::steady_clock::now() >= m_PendingCommandLine->deadline ) {
        [self finishPendingCommandLine:RunResult::NotReady];
        return;
    }
    const RunResult result = [self runCommandLine:m_PendingCommandLine->command at:m_PendingCommandLine->cwd];
    if( result != RunResult::Busy ) {
        // Sent, or refused for good, e.g. because something was typed before the first prompt.
        [self finishPendingCommandLine:result];
        return;
    }
    __weak NCTermShellState *weak_self = self;
    dispatch_to_main_queue_after(g_CommandLinePollPeriod, [weak_self] {
        if( NCTermShellState *const me = weak_self )
            [me checkPendingCommandLine];
    });
}

- (void)finishPendingCommandLine:(RunResult)_result
{
    dispatch_assert_main_queue();
    if( !m_PendingCommandLine )
        return;
    auto completion = std::move(m_PendingCommandLine->completion);
    m_PendingCommandLine.reset();
    if( completion )
        completion(_result);
}

- (bool)windowStateShouldClose:(NCMainWindowController *)sender
{
    if( m_Task->State() == ShellTask::TaskState::Dead || m_Task->State() == ShellTask::TaskState::Inactive ||
        m_Task->State() == ShellTask::TaskState::Shell )
        return true;

    auto children = m_Task->ChildrenList();
    if( children.empty() )
        return true;

    Alert *dialog = [[Alert alloc] init];
    dialog.messageText =
        NSLocalizedString(@"Do you want to close this window?", "Asking to close window with processes running");
    NSMutableString *cap = [NSMutableString new];
    [cap appendString:NSLocalizedString(@"Closing this window will terminate the running processes: ",
                                        "Informing when closing with running terminal processes")];
    for( int i = 0, e = static_cast<int>(children.size()); i != e; ++i ) {
        [cap appendString:[NSString stringWithUTF8String:children[i].c_str()]];
        if( i != static_cast<int>(children.size()) - 1 )
            [cap appendString:@", "];
    }
    [cap appendString:@"."];
    dialog.informativeText = cap;
    [dialog addButtonWithTitle:NSLocalizedString(@"Terminate and Close", "User confirmation on message box")];
    [dialog addButtonWithTitle:NSLocalizedString(@"Cancel", "")];
    [dialog beginSheetModalForWindow:sender.window
                   completionHandler:^(NSModalResponse result) {
                     if( result == NSAlertFirstButtonReturn )
                         [sender.window close];
                   }];

    return false;
}

- (bool)isAnythingRunning
{
    auto state = m_Task->State();
    return state == ShellTask::TaskState::ProgramExternal || state == ShellTask::TaskState::ProgramInternal;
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
        terminal.SetOnTitleChanged({});
        terminal.SetOnRenderHoldChanged({});
        terminal.SetOnClipboardWrite({});
    }
}

- (std::string)cwd
{
    if( m_Task->State() == ShellTask::TaskState::Inactive || m_Task->State() == ShellTask::TaskState::Dead )
        return "";

    return m_Task->CWD();
}

- (IBAction)OnShowTerminal:(id) [[maybe_unused]] _sender
{
    [static_cast<NCMainWindowController *>(self.window.delegate) ResignAsWindowState:self];
}

- (BOOL)validateMenuItem:(NSMenuItem *)item
{
    static const int show_terminal_tag = m_ActionsShortcutsManager->TagFromAction("menu.view.show_terminal").value();
    const long tag = item.tag;
    if( tag == show_terminal_tag ) {
        item.title = NSLocalizedString(@"Hide Terminal", "Menu item title for hiding terminal");
        return true;
    }
    return true;
}

- (void)volumeWillUnmount:(NSNotification *)notification
{
    // manually check if attached terminal is locking the volument is about to be unmounted.
    // in that case - change working directory so volume can be actually unmounted.
    if( NSString *path = notification.userInfo[@"NSDevicePath"] ) {
        auto state = self.task.State();
        if( state == ShellTask::TaskState::Shell ) {
            auto cwd_volume = m_NativeFSManager->VolumeFromPath(self.cwd);
            auto unmounting_volume = m_NativeFSManager->VolumeFromPath(path.fileSystemRepresentationSafe);
            if( cwd_volume == unmounting_volume )
                [self chDir:"/Volumes/"]; // TODO: need to do something more elegant
        }
    }
}

- (void)dumpRawInputIfRequired:(std::span<const std::byte>)_bytes
{
    dispatch_assert_background_queue();
    if( Log::Level() <= spdlog::level::trace ) {
        auto input = term::FormatRawInput(_bytes);
        dispatch_to_main_queue([input = std::move(input)] { Log::Trace("raw input: {}", input); });
    }
}

- (void)taskStateChanged:(ShellTask::TaskState)_new_state
{
    // may be a background thread
    if( m_ChildrenTracker == nullptr || m_ChildrenTracker->pid() != m_Task->ShellPID() ) {
        if( m_Task->ShellPID() < 0 ) {
            m_ChildrenTracker.reset();
        }
        else {
            __weak NCTermShellState *weakself = self;
            auto cb = [weakself](ChildrenTracker::Event) {
                dispatch_to_main_queue([weakself] {
                    if( const auto strongself = weakself )
                        [strongself updateTitle];
                });
            };
            m_ChildrenTracker = std::make_unique<ChildrenTracker>(m_Task->ShellPID(), cb);
        }
    }
}

@end
