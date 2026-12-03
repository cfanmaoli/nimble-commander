// Copyright (C) 2026 The Das Commander contributors. Subject to GNU General Public License version 3.
#include "MainWindowFilePanelState+CommandLineSupport.h"
#include "MainWindowFilePanelState+OverlappedTerminalSupport.h"
#include "Helpers/PanelCommandLine.h"
#include "Views/FilePanelMainSplitView.h"
#include "Views/FilePanelOverlappedTerminal.h"
#include "PanelController.h"
#include "PanelController+DataAccess.h"
#include "PanelHistory.h"
#include "PanelView.h"
#include <Panel/PanelData.h>
#include <NimbleCommander/Bootstrap/Config.h>
#include <NimbleCommander/Bootstrap/NativeVFSHostInstance.h>
#include <NimbleCommander/States/MainWindowController.h>
#include <NimbleCommander/States/Terminal/ShellState.h>
#include <Config/RapidJSON.h>
#include <Base/CommonPaths.h>
#include <Base/debug.h>
#include <Base/dispatch_cpp.h>
#include <Utility/ObjCpp.h>
#include <Utility/StringExtras.h>
#include <VFS/VFS.h>
#include <filesystem>
#include <optional>
#include <utility>

using namespace nc;
using namespace nc::panel;
namespace cmdline = nc::panel::cmdline;

static const auto g_ConfigShowCommandLine = "filePanel.general.showCommandLine";
static const auto g_StateHistoryPath = "filePanel.commandLineHistory";

// One history for all windows, kept in the state file between launches.
static cmdline::History &SharedHistory()
{
    [[clang::no_destroy]] static cmdline::History history = [] {
        cmdline::History h;
        std::vector<std::string> entries;
        const auto json = StateConfig().Get(g_StateHistoryPath);
        if( json.GetType() == rapidjson::kArrayType )
            for( auto i = json.Begin(), e = json.End(); i != e; ++i )
                if( i->GetType() == rapidjson::kStringType )
                    entries.emplace_back(i->GetString(), i->GetStringLength());
        h.Assign(entries);
        return h;
    }();
    return history;
}

static void SaveSharedHistory()
{
    config::Value json(rapidjson::kArrayType);
    for( const auto &entry : SharedHistory().Entries() )
        json.PushBack(
            config::Value(entry.c_str(), static_cast<rapidjson::SizeType>(entry.size()), config::g_CrtAllocator),
            config::g_CrtAllocator);
    StateConfig().Set(g_StateHistoryPath, json);
}

// Paths that aren't valid UTF-8 are shown in a fallback encoding rather than not at all.
static NSString *ToNS(const std::string &_s)
{
    NSString *const s = [NSString stringWithUTF8StdStringFallback:_s];
    return s ? s : @"";
}

// The terminals a command can be typed into, named in messages about them.
enum class TerminalPlace : unsigned char {
    BelowPanels,
    OppositePanel,
    FullWindow
};

static NSString *TextAtPromptMessage(TerminalPlace _place)
{
    switch( _place ) {
        case TerminalPlace::BelowPanels:
            return NSLocalizedString(
                @"The terminal below the panels may have pending input. Press Ctrl+C at its prompt.",
                "Error in the command line below the panels");
        case TerminalPlace::OppositePanel:
            return NSLocalizedString(
                @"The terminal in the other panel may have pending input. Press Ctrl+C at its prompt.",
                "Error in the command line below the panels");
        case TerminalPlace::FullWindow:
            return NSLocalizedString(@"The full-window terminal may have pending input. Press Ctrl+C at its prompt.",
                                     "Error in the command line below the panels");
    }
    return @"";
}

// Only the full-window terminal reports Busy and TextAtPrompt this way: busy terminals next to the panels are skipped,
// and text typed into them is reported with TextAtPromptMessage().
static NSString *MessageForRunResult(cmdline::RunResult _result)
{
    using enum cmdline::RunResult;
    switch( _result ) {
        case Sent:
            return @"";
        case Busy:
            return NSLocalizedString(@"The full-window terminal is busy: a program is running in it, or it is changing "
                                     @"its folder.",
                                     "Error in the command line below the panels");
        case TextAtPrompt:
            return TextAtPromptMessage(TerminalPlace::FullWindow);
        case NotReady:
            return NSLocalizedString(@"The terminal didn't get ready to run the command.",
                                     "Error in the command line below the panels");
        case WindowClosed:
            return @"";
        case EmptyCommand:
            return NSLocalizedString(@"Type a command after “!”.", "Error in the command line below the panels");
        case UnsafeCommand:
            return NSLocalizedString(@"The command contains a line break, a tab or another control character.",
                                     "Error in the command line below the panels");
        case UnsafeFolder:
            return NSLocalizedString(@"Commands can't run in this folder: its path contains a line break or another "
                                     @"control character.",
                                     "Error in the command line below the panels");
        case CommandTooLong:
            return NSLocalizedString(@"The command is too long.", "Error in the command line below the panels");
        case InputTooLong:
            return NSLocalizedString(@"The command and the folder's path together are too long for the terminal.",
                                     "Error in the command line below the panels");
        case UnsupportedShell:
            return NSLocalizedString(@"Choose /bin/zsh, bash or tcsh in Nimble Commander-Fork Settings → Terminal.",
                                     "Error in the command line below the panels");
        case TcshInOtherFolder:
            return NSLocalizedString(@"The terminal runs tcsh in another folder, and tcsh can't safely change the "
                                     @"folder first. Switch the terminal to this folder and try again.",
                                     "Error in the command line below the panels");
    }
    return @"";
}

@implementation MainWindowFilePanelState (CommandLineSupport)

- (NCCommandLineBar *)createCommandLineBar
{
    m_CommandLineBar = [[NCCommandLineBar alloc] initWithHistory:SharedHistory()];
    m_CommandLineBar.translatesAutoresizingMaskIntoConstraints = false;
    m_CommandLineBar.delegate = self;
    [self addSubview:m_CommandLineBar];

    const auto views = NSDictionaryOfVariableBindings(m_CommandLineBar);
    [self addConstraints:[NSLayoutConstraint constraintsWithVisualFormat:@"|-(0)-[m_CommandLineBar]-(0)-|"
                                                                 options:0
                                                                 metrics:nil
                                                                   views:views]];
    [self addConstraints:[NSLayoutConstraint constraintsWithVisualFormat:@"V:[m_CommandLineBar]-(0)-|"
                                                                 options:0
                                                                 metrics:nil
                                                                   views:views]];
    m_CommandLineBarHeight = [NSLayoutConstraint constraintWithItem:m_CommandLineBar
                                                          attribute:NSLayoutAttributeHeight
                                                          relatedBy:NSLayoutRelationEqual
                                                             toItem:nil
                                                          attribute:NSLayoutAttributeNotAnAttribute
                                                         multiplier:1
                                                           constant:0];
    [self addConstraint:m_CommandLineBarHeight];

    // Observers may fire on a background thread, e.g. when the settings file is reloaded.
    m_ConfigTickets.emplace_back(GlobalConfig().Observe(
        g_ConfigShowCommandLine, nc::objc_callback_to_main_queue(self, @selector(updateCommandLineVisibility))));
    [self updateCommandLineVisibility];
    return m_CommandLineBar;
}

- (bool)commandLineEnabled
{
    return GlobalConfig().GetBool(g_ConfigShowCommandLine);
}

- (bool)isCommandLineFocused
{
    return m_CommandLineBar != nil && m_CommandLineBar.isEditing;
}

- (PanelController *)commandLineTargetPanel
{
    if( PanelController *const active = self.activePanelController )
        return active;
    PanelController *const last = m_LastFocusedPanelController;
    if( last != nil && (last == self.leftPanelController || last == self.rightPanelController) )
        return last;
    return self.leftPanelController;
}

- (void)updateCommandLineVisibility
{
    if( m_CommandLineBar == nil )
        return;
    const bool visible = self.commandLineEnabled && !self.isPanelsSplitViewHidden;
    if( !visible && self.isCommandLineFocused ) {
        // Hand the focus over first: hiding a focused view makes AppKit move the focus elsewhere.
        if( PanelController *const panel = self.commandLineTargetPanel )
            [self ActivatePanelByController:panel];
    }
    m_CommandLineBar.hidden = !visible;
    m_CommandLineBarHeight.constant = visible ? m_CommandLineBar.preferredHeight : 0.;
    if( visible )
        [self updateCommandLinePrompt];
}

- (void)updateCommandLinePrompt
{
    if( m_CommandLineBar == nil || m_CommandLineBar.hidden )
        return;
    PanelController *const panel = self.commandLineTargetPanel;
    if( panel == nil ) {
        m_CommandLineBar.prompt = @"";
        return;
    }
    std::string folder;
    if( panel.isUniform && panel.vfs->IsNativeFS() )
        folder = cmdline::PromptPath(panel.currentDirectoryPath, base::CommonPaths::Home());
    else
        folder = cmdline::PromptPath(panel.data.VerboseDirectoryFullPath(), "");
    m_CommandLineBar.prompt = [ToNS(folder) stringByAppendingString:@">"];
}

- (void)toggleCommandLine
{
    // The settings observer updates the bar in every window.
    GlobalConfig().Set(g_ConfigShowCommandLine, !self.commandLineEnabled);
}

- (void)focusCommandLine
{
    if( self.isPanelsSplitViewHidden ) {
        NSBeep();
        return;
    }
    if( PanelController *const active = self.activePanelController )
        m_LastFocusedPanelController = active;
    if( !self.commandLineEnabled )
        GlobalConfig().Set(g_ConfigShowCommandLine, true);
    [self updateCommandLineVisibility];
    [self updateCommandLinePrompt];
    // A bar that was hidden has no height yet; the field editor needs its final frame.
    [self layoutSubtreeIfNeeded];
    [m_CommandLineBar focus];
}

// Shows an error without a dialog; the text stays in the field so that it can be corrected.
- (void)reportCommandLineError:(NSString *)_message
{
    NSBeep();
    [m_CommandLineBar showMessage:_message];
}

- (void)reportRunResult:(cmdline::RunResult)_result
{
    [self reportCommandLineError:MessageForRunResult(_result)];
}

// Adds a line that was carried out to the history, unless it starts with a space.
- (void)rememberCommandLine:(const std::string &)_line
{
    if( !cmdline::History::ShouldRemember(_line) )
        return;
    SharedHistory().Add(_line);
    SaveSharedHistory();
}

// The line was carried out: clear the field, give the focus back to the panel and remember the line.
- (void)acceptCommandLine:(const std::string &)_line forPanel:(PanelController *)_panel
{
    m_CommandLineBar.text = @"";
    [m_CommandLineBar clearMessage];
    [self ActivatePanelByController:_panel];
    [self rememberCommandLine:_line];
}

// A command has been typed into a terminal next to the panels. The focus goes back to the panel without sending the
// terminals to the panel's folder: the command already runs there, and a "cd" sent once it ends would undo a "!cd"
// or hide its error.
- (void)acceptCommandLineRunInTerminal:(const std::string &)_line forPanel:(PanelController *)_panel
{
    m_CommandLineBar.text = @"";
    [m_CommandLineBar clearMessage];
    m_SkipTerminalFolderSync = true;
    [self ActivatePanelByController:_panel];
    m_SkipTerminalFolderSync = false;
    [self rememberCommandLine:_line];
}

- (void)commandLineBarDidCancel:(NCCommandLineBar *) [[maybe_unused]] _bar
{
    // Like in Total Commander, Escape clears the command line.
    ++m_CommandLineRequest;
    m_CommandLineBar.text = @"";
    [m_CommandLineBar clearMessage];
    if( PanelController *const panel = self.commandLineTargetPanel )
        [self ActivatePanelByController:panel];
}

- (void)commandLineBar:(NCCommandLineBar *) [[maybe_unused]] _bar didSubmitLine:(NSString *)_line
{
    ++m_CommandLineRequest;
    PanelController *const panel = self.commandLineTargetPanel;
    if( panel == nil ) {
        NSBeep();
        return;
    }

    // The whole text, including any NUL character, which would otherwise cut the line short unnoticed.
    const std::optional<std::string> utf8 = cmdline::ToUTF8(_line);
    if( !utf8 ) {
        [self reportCommandLineError:NSLocalizedString(@"The line contains a character that can't be used.",
                                                       "Error in the command line below the panels")];
        return;
    }
    const std::string &line = *utf8;
    const cmdline::ParsedLine parsed = cmdline::Parse(line);
    switch( parsed.kind ) {
        case cmdline::ParsedLine::Kind::Empty:
            [self commandLineBarDidCancel:m_CommandLineBar];
            return;
        case cmdline::ParsedLine::Kind::Navigate:
            [self navigateFromCommandLineTo:parsed.argument line:line panel:panel];
            return;
        case cmdline::ParsedLine::Kind::Run:
            [self runFromCommandLine:parsed.argument line:line panel:panel];
            return;
    }
}

- (void)navigateFromCommandLineTo:(const std::string &)_path
                             line:(const std::string &)_line
                            panel:(PanelController *)_panel
{
    if( _path.empty() ) {
        [self reportCommandLineError:NSLocalizedString(@"Type the path of a folder or file.",
                                                       "Error in the command line below the panels")];
        return;
    }
    if( !cmdline::IsSafeText(_path) ) {
        [self reportCommandLineError:NSLocalizedString(@"The path contains a line break, a tab or another control "
                                                       @"character.",
                                                       "Error in the command line below the panels")];
        return;
    }

    // Where to look for the path, in this order.
    struct Candidate {
        VFSHostPtr host;
        std::string path;
    };
    std::vector<Candidate> candidates;
    const std::string &home = base::CommonPaths::Home();
    const VFSHostPtr native = nc::bootstrap::NativeVFSHostInstance().SharedPtr();
    if( cmdline::IsHomeRelative(_path) ) {
        // "~" is always the home folder on this Mac, even when the panel shows an archive or a server.
        candidates.push_back({.host = native, .path = cmdline::Resolve(_path, "/", home)});
    }
    else if( _panel.isUniform ) {
        // Paths are resolved in the location the panel shows, like Go > Go to Folder does: relative paths and
        // ".." move inside an archive or on a server. An absolute path that doesn't exist there is looked up on
        // this Mac, so that "/Users" leaves an archive.
        const VFSHostPtr &host = _panel.vfs;
        candidates.push_back({.host = host, .path = cmdline::Resolve(_path, _panel.currentDirectoryPath, home)});
        if( !host->IsNativeFS() && _path.front() == '/' )
            candidates.push_back({.host = native, .path = cmdline::Resolve(_path, "/", home)});
    }
    else {
        // A panel with items from several folders, e.g. search results: relative paths start in the last folder of
        // this Mac the panel showed.
        std::string base_folder = _panel.history.LastNativeDirectoryVisited();
        if( base_folder.empty() )
            base_folder = home;
        candidates.push_back({.host = native, .path = cmdline::Resolve(_path, base_folder, home)});
    }

    // Where the panel was when the line was submitted: the answer only counts if it is still there.
    const bool was_uniform = _panel.isUniform;
    const std::string location = was_uniform ? _panel.currentDirectoryPath : std::string{};
    const VFSHostPtr location_host = was_uniform ? _panel.vfs : nullptr;

    const uint64_t request = m_CommandLineRequest;
    __weak MainWindowFilePanelState *weak_self = self;
    __weak PanelController *weak_panel = _panel;
    dispatch_to_background([candidates = std::move(candidates),
                            request,
                            weak_self,
                            weak_panel,
                            line = _line,
                            was_uniform,
                            location,
                            location_host] {
        // Stat() may take a while on a server, so it runs in the background.
        std::optional<Candidate> found;
        bool is_directory = false;
        std::optional<Error> error;
        for( const Candidate &candidate : candidates ) {
            const std::expected<VFSStat, Error> st = candidate.host->Stat(candidate.path, 0);
            if( st ) {
                found = candidate;
                is_directory = (st->mode & S_IFMT) == S_IFDIR;
                break;
            }
            // A broken symlink can't be followed, but it can be shown in its folder.
            const bool dangling =
                st.error().Domain() == Error::POSIX && (st.error().Code() == ENOENT || st.error().Code() == ELOOP);
            if( dangling && candidate.host->Stat(candidate.path, VFSFlags::F_NoFollow) ) {
                found = candidate;
                is_directory = false;
                break;
            }
            if( !error )
                error = st.error();
        }
        dispatch_to_main_queue([candidates,
                                request,
                                weak_self,
                                weak_panel,
                                line,
                                was_uniform,
                                location,
                                location_host,
                                found = std::move(found),
                                is_directory,
                                error = std::move(error)] {
            MainWindowFilePanelState *const me = weak_self;
            PanelController *const panel = weak_panel;
            if( me == nil || panel == nil )
                return;
            // The user has moved on meanwhile: submitted or cleared the line, edited it, left the command line,
            // switched to another panel or tab, or the panel went elsewhere.
            const bool same_location =
                panel.isUniform == was_uniform &&
                (!was_uniform || (panel.currentDirectoryPath == location && panel.vfs == location_host));
            if( me->m_CommandLineRequest != request || !me.isCommandLineFocused || me.commandLineTargetPanel != panel ||
                !same_location || ![me->m_CommandLineBar.text isEqualToString:ToNS(line)] )
                return;
            if( !found ) {
                [me reportCommandLineNotFound:candidates.front().path error:error];
                return;
            }
            [me goFromCommandLineTo:found->path on:found->host isDirectory:is_directory line:line panel:panel];
        });
    });
}

- (void)reportCommandLineNotFound:(const std::string &)_path error:(const std::optional<Error> &)_error
{
    const bool missing =
        !_error || (_error->Domain() == Error::POSIX && (_error->Code() == ENOENT || _error->Code() == ENOTDIR));
    if( missing ) {
        [self reportCommandLineError:[NSString stringWithFormat:NSLocalizedString(@"No such folder or file: %@",
                                                                                  "Error in the command line below "
                                                                                  "the panels, with the path"),
                                                                ToNS(_path)]];
    }
    else {
        [self reportCommandLineError:[NSString stringWithFormat:NSLocalizedString(@"Can't open %@: %@",
                                                                                  "Error in the command line below "
                                                                                  "the panels, with the path and "
                                                                                  "the reason"),
                                                                ToNS(_path),
                                                                ToNS(_error->LocalizedFailureReason())]];
    }
}

- (void)goFromCommandLineTo:(const std::string &)_path
                         on:(const VFSHostPtr &)_host
                isDirectory:(bool)_is_directory
                       line:(const std::string &)_line
                      panel:(PanelController *)_panel
{
    const auto request = std::make_shared<DirectoryChangeRequest>();
    request->VFS = _host;
    request->PerformAsynchronous = true;
    request->InitiatedByUser = true;
    if( _is_directory || _path == "/" ) {
        request->RequestedDirectory = _path;
    }
    else {
        // A file: go to its folder and put the cursor on it.
        const std::filesystem::path path = _path;
        request->RequestedDirectory = path.parent_path();
        request->RequestFocusedEntry = path.filename();
    }

    __weak MainWindowFilePanelState *weak_self = self;
    request->LoadingResultCallback = [weak_self, line = _line, command_line_request = m_CommandLineRequest](
                                         const std::expected<void, Error> &_result) {
        // Called on the main queue.
        MainWindowFilePanelState *const me = weak_self;
        if( me == nil || _result || IsCancellation(_result.error()) )
            return;
        if( me->m_CommandLineRequest != command_line_request )
            return; // another line has been submitted or cleared since, the error would be confusing
        NSString *const typed = me->m_CommandLineBar.text;
        if( typed.length != 0 && ![typed isEqualToString:ToNS(line)] )
            return; // the user is typing another line, the error would be shown next to it
        // E.g. no permission to read the folder: show why, and give the line back for correcting it.
        if( typed.length == 0 )
            me->m_CommandLineBar.text = ToNS(line);
        [me reportCommandLineError:[NSString stringWithFormat:NSLocalizedString(@"Can't open %@: %@",
                                                                                "Error in the command line below the "
                                                                                "panels, with the path and the reason"),
                                                              ToNS(line),
                                                              ToNS(_result.error().LocalizedFailureReason())]];
    };

    [self acceptCommandLine:_line forPanel:_panel];
    [_panel GoToDirWithContext:request];
}

- (void)runFromCommandLine:(const std::string &)_command line:(const std::string &)_line panel:(PanelController *)_panel
{
    if( base::AmISandboxed() ) {
        [self reportCommandLineError:NSLocalizedString(@"This version of Nimble Commander-Fork can't run commands.",
                                                       "Error in the command line below the panels")];
        return;
    }
    if( !_panel.isUniform || !_panel.vfs->IsNativeFS() ) {
        // A command works with files on this Mac; running it somewhere else than the folder that is shown would
        // be surprising, and possibly harmful.
        [self reportCommandLineError:NSLocalizedString(@"Commands run only in folders on this Mac, not in an "
                                                       @"archive, on a server or in search results.",
                                                       "Error in the command line below the panels")];
        return;
    }
    const std::string folder = _panel.currentDirectoryPath;
    // Checked again when the command is typed into a terminal; checking here as well refuses it before a terminal is
    // shown.
    if( const std::optional<cmdline::RunResult> refusal = cmdline::CheckCommand(_command, folder) ) {
        [self reportRunResult:*refusal];
        return;
    }

    // A terminal that is already visible is preferred, so that the output appears next to the panels. A terminal
    // that is busy is left alone: the next one is tried. Text typed into a terminal is not skipped silently: the
    // command is refused, naming that terminal, so that it doesn't run somewhere unexpected while the text waits. Any
    // other refusal, e.g. a command too long together with the "cd", is reported as well.
    FilePanelOverlappedTerminal *const overlapped =
        self.overlappedTerminalVisible ? m_OverlappedTerminal->terminal : nil;
    FilePanelOverlappedTerminal *const opposite =
        self.panelOwningTerminalInOppositePanel == _panel ? self.terminalInOppositePanel : nil;
    const std::pair<FilePanelOverlappedTerminal *, TerminalPlace> terminals[] = {
        {overlapped, TerminalPlace::BelowPanels}, {opposite, TerminalPlace::OppositePanel}};
    for( const auto &[terminal, place] : terminals ) {
        if( terminal == nil )
            continue;
        const cmdline::RunResult result = [terminal runCommandLine:_command inFolder:folder];
        if( result == cmdline::RunResult::Busy )
            continue;
        if( result == cmdline::RunResult::Sent )
            [self acceptCommandLineRunInTerminal:_line forPanel:_panel];
        else if( result == cmdline::RunResult::TextAtPrompt )
            [self reportCommandLineError:TextAtPromptMessage(place)];
        else
            [self reportRunResult:result];
        return;
    }

    NCMainWindowController *const window_controller = self.mainWindowController;
    if( window_controller == nil ) {
        NSBeep();
        return;
    }
    const uint64_t request = m_CommandLineRequest;
    __weak MainWindowFilePanelState *weak_self = self;
    [window_controller requestTerminalCommandLine:_command
                                               at:folder
                                       completion:[weak_self, line = _line, request](cmdline::RunResult _result) {
                                           if( MainWindowFilePanelState *const me = weak_self )
                                               [me finishTerminalCommandLine:line result:_result request:request];
                                       }];
}

// The full-window terminal has run the command, or refused it. This may happen later, when a terminal that has just
// been started shows its prompt.
- (void)finishTerminalCommandLine:(const std::string &)_line
                           result:(cmdline::RunResult)_result
                          request:(uint64_t)_request
{
    if( _result == cmdline::RunResult::WindowClosed )
        return; // nothing to tell, and nobody to tell it
    const bool current = m_CommandLineRequest == _request;
    if( _result == cmdline::RunResult::Sent ) {
        [self rememberCommandLine:_line];
        if( current && [m_CommandLineBar.text isEqualToString:ToNS(_line)] ) {
            m_CommandLineBar.text = @"";
            [m_CommandLineBar clearMessage];
        }
        return;
    }
    if( !current ) {
        NSBeep();
        return;
    }
    // The text stays (or comes back) so that it can be run again.
    if( m_CommandLineBar.text.length == 0 )
        m_CommandLineBar.text = ToNS(_line);
    [self reportRunResult:_result];
}

@end
