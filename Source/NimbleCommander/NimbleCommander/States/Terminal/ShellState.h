// Copyright (C) 2013-2025 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once

#include <NimbleCommander/States/MainWindowStateProtocol.h>

#include <string>
#include <filesystem>
#include <functional>
#include <optional>
#include <span>

namespace nc::utility {
class ActionsShortcutsManager;
class NativeFSManager;
} // namespace nc::utility

namespace nc::term {
class ShellTask;
void ConfigureTerminalShell(ShellTask &_shell);
void ReportTerminalLaunchFailure(NSWindow *_window, bool _supported_shell);
} // namespace nc::term

namespace nc::panel::cmdline {
enum class RunResult : unsigned char;
}

@interface NCTermShellState : NSView <NCMainWindowState, NSMenuItemValidation>

@property(nonatomic, readonly) bool isAnythingRunning;

- (instancetype)initWithFrame:(NSRect)frameRect NS_UNAVAILABLE;
- (instancetype)initWithFrame:(NSRect)frameRect
              nativeFSManager:(nc::utility::NativeFSManager &)_native_fs_man
      actionsShortcutsManager:(const nc::utility::ActionsShortcutsManager &)_actions_shortcuts_manager;

- (std::string)initialWD;
- (void)setInitialWD:(const std::string &)_wd;

- (void)chDir:(const std::string &)_new_dir;
- (void)execute:(const char *)_binary_name at:(const char *)_binary_dir;
- (void)execute:(const char *)_binary_name at:(const char *)_binary_dir parameters:(const char *)_params;

- (void)executeWithFullPath:(const std::filesystem::path &)_binary_path
               andArguments:(std::span<const std::string>)_params;
- (void)executeWithFullPath:(const std::filesystem::path &)_binary_path
               andArguments:(std::span<const std::string>)_params
                         at:(const std::filesystem::path &)_cwd;

/**
 * True if the shell has been started and hasn't ended.
 */
@property(nonatomic, readonly) bool isShellAlive;

/**
 * True if the shell set in the settings is one that can be started (bash, zsh or tcsh).
 */
@property(nonatomic, readonly) bool canLaunchShell;

/**
 * Why a command line typed by the user can't run now: the shell is not waiting at its prompt, or something is typed
 * there. Nothing if it can run.
 */
@property(nonatomic, readonly) std::optional<nc::panel::cmdline::RunResult> commandLineRefusal;

/**
 * Types a command line typed by the user into the shell, to run it in _cwd, if the shell is waiting at its prompt with
 * nothing typed there. Nothing is discarded or interrupted. Returns what happened.
 */
- (nc::panel::cmdline::RunResult)runCommandLine:(const std::string &)_command at:(const std::string &)_cwd;

/**
 * Like runCommandLine:at:, for a shell that has just been started: waits until the shell shows its first prompt, for a
 * few seconds at most. Gives up when the user types into the terminal, the shell ends or the terminal is hidden.
 * _completion is called on the main queue exactly once.
 */
- (void)runCommandLineWhenReady:(const std::string &)_command
                             at:(const std::string &)_cwd
                     completion:(std::function<void(nc::panel::cmdline::RunResult)>)_completion;

- (void)terminate;

- (std::string)cwd;

- (nc::term::ShellTask &)task;

@end
