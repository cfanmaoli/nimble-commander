// Copyright (C) 2015-2024 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once

#include "../PanelOverlay.h"
#include <Term/ShellTask.h>
#include <Term/View.h>
#include <Term/ScrollView.h>
#include <optional>

namespace nc::panel::cmdline {
enum class RunResult : unsigned char;
}

@interface FilePanelOverlappedTerminal : NSView <NCPanelOverlay>

- (id)initWithFrame:(NSRect)frameRect attachToTop:(bool)_attach_to_top;

- (double)bottomGapForLines:(int)_lines_amount;
- (int)totalScreenLines;
- (bool)runShell:(const std::string &)_initial_wd; // an empty path starts in the home directory
@property(nonatomic, readonly) bool hasSupportedShell;
- (void)focusTerminal;
- (void)changeWorkingDirectory:(const std::string &)_new_dir;
- (void)feedShellWithInput:(const std::string &)_input;
- (void)commitShell;
- (void)terminate;

/**
 * Why a command line typed by the user can't run now: the shell is not waiting at its prompt (a program runs, the
 * folder is being changed, the first prompt hasn't appeared yet), or something is typed there. Nothing if it can run.
 */
@property(nonatomic, readonly) std::optional<nc::panel::cmdline::RunResult> commandLineRefusal;

/**
 * Types a command line typed by the user into the shell, to run it in _folder, if the shell is waiting at its prompt
 * with nothing typed there. Returns what happened.
 */
- (nc::panel::cmdline::RunResult)runCommandLine:(const std::string &)_command inFolder:(const std::string &)_folder;
- (void)runPasteMenu:(const std::vector<std::string> &)_strings;

- (bool)canFeedShellWithKeyDown:(NSEvent *)event;
- (bool)feedShellWithKeyDown:(NSEvent *)event;

@property(nonatomic, readonly) nc::term::ShellTask::TaskState state;
@property(nonatomic, readonly) NCTermView *termView;
@property(nonatomic, readonly) NCTermScrollView *termScrollView;

/**
 * tries to understand if Bash shell has something entered awaiting for Enter hit.
 * will return false if state is not Shell
 */
@property(nonatomic, readonly) bool isShellVirgin;
@property(nonatomic, readonly) bool isChDirInProgress;
@property(nonatomic) std::function<void()> onShellCWDChanged;
@property(nonatomic) std::function<void()> onLongTaskStarted;
@property(nonatomic) std::function<void()> onLongTaskFinished;
// Called on the main thread once the shell has exited, e.g. after the "exit" command.
@property(nonatomic) std::function<void()> onShellDied;
@property(nonatomic, readonly) std::string cwd;

/**
 * A short text shown in a slim bar below the terminal, e.g. the keyboard shortcuts. Nil hides the bar.
 */
@property(nonatomic, copy) NSString *hint;

@end
