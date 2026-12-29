// Copyright (C) 2015-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once

#include "../PanelOverlay.h"
#include <Term/ShellTask.h>
#include <Term/View.h>
#include <Term/ScrollView.h>
#include <filesystem>
#include <span>
#include <string>
#include <vector>

@interface FilePanelOverlappedTerminal : NSView <NCPanelOverlay>

- (bool)runShell:(const std::string &)_initial_wd; // an empty path starts in the home directory
@property(nonatomic, readonly) bool hasSupportedShell;
- (void)focusTerminal;
- (void)changeWorkingDirectory:(const std::string &)_new_dir;
- (void)forceChangeWorkingDirectory:(const std::string &)_directory;
- (void)feedShellWithInput:(const std::string &)_input;
- (void)runPasteMenu:(const std::vector<std::string> &)_strings;
- (void)execute:(const char *)_binary_name at:(const char *)_binary_dir parameters:(const char *)_params;
- (void)executeWithFullPath:(const std::filesystem::path &)_binary_path
               andArguments:(std::span<const std::string>)_params
                         at:(const std::filesystem::path &)_cwd;
- (void)terminate;

@property(nonatomic, readonly) nc::term::ShellTask::TaskState state;
@property(nonatomic, readonly) bool isAnythingRunning;
@property(nonatomic, readonly) bool isReadyForCommandExecution;
@property(nonatomic, readonly) NCTermView *termView;
@property(nonatomic, readonly) NCTermScrollView *termScrollView;

/**
 * Tries to understand if the shell has something entered awaiting Enter.
 * Returns false if state is not Shell. Does not gate on first-prompt arrival; use hasSeenFirstPrompt for that.
 */
@property(nonatomic, readonly) bool isShellVirgin;
/**
 * True once the launched shell has reported at least one prompt and can accept programmatic chdir commands.
 */
@property(nonatomic, readonly) bool hasSeenFirstPrompt;
@property(nonatomic, readonly) bool isChDirInProgress;
// Called on the main thread once the launched shell reports its first prompt without prior user input.
@property(nonatomic) std::function<void()> onShellFirstPrompt;
// Called on the main thread once the shell has exited, e.g. after the "exit" command.
@property(nonatomic) std::function<void()> onShellDied;
@property(nonatomic, readonly) std::string cwd;

/**
 * A short text shown in a slim bar below the terminal, e.g. the keyboard shortcuts. Nil hides the bar.
 */
@property(nonatomic, copy) NSString *hint;

@end
