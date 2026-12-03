// Copyright (C) 2013-2025 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once

#include "MainWindowStateProtocol.h"
#include <VFS/VFS.h>
#include <functional>
#include <span>

@class OperationsController;
@class MainWindowFilePanelState;
@class NCTermShellState;
@class NCMainWindow;

namespace nc::ops {
class Pool;
class Operation;
} // namespace nc::ops

namespace nc::panel::cmdline {
enum class RunResult : unsigned char;
}

@interface NCMainWindowController : NSWindowController <NSWindowDelegate, NSWindowRestoration, NSMenuItemValidation>

- (instancetype)initWithWindow:(NCMainWindow *)_window;

// Window state manipulations
- (void)ResignAsWindowState:(id)_state;

- (void)requestViewerFor:(std::string)_filepath at:(std::shared_ptr<VFSHost>)_host;

- (void)requestTerminal:(const std::string &)_cwd;
- (void)terminalShellDidExit:(NCTermShellState *)_terminal;
- (void)requestTerminalExecution:(const char *)_filename at:(const char *)_cwd;
- (void)requestTerminalExecution:(const char *)_filename at:(const char *)_cwd withParameters:(const char *)_params;
/**
 * Runs a command line typed by the user in _cwd in the full-window terminal and shows it. If the terminal's shell is
 * running, the command runs only if the shell waits at its prompt with nothing typed there; otherwise the terminal is
 * not shown. If there is no shell yet, one is started in _cwd and gets the command when its first prompt is ready.
 * _completion is called on the main queue exactly once, possibly before this method returns.
 */
- (void)requestTerminalCommandLine:(const std::string &)_command
                                at:(const std::string &)_cwd
                        completion:(std::function<void(nc::panel::cmdline::RunResult)>)_completion;
- (void)requestTerminalExecutionWithFullPath:(const std::filesystem::path &)_binary_path
                                andArguments:(std::span<const std::string>)_params;
- (void)RequestExternalEditorTerminalExecution:(const std::string &)_full_app_path
                                        params:(const std::string &)_params
                                     fileTitle:(const std::string &)_file_title;

- (bool)restoreDefaultWindowStateFromConfig;
+ (bool)restoreDefaultWindowStateFromConfig:(MainWindowFilePanelState *)_state;
- (void)restoreDefaultWindowStateFromLastOpenedWindow;
+ (bool)canRestoreDefaultWindowStateFromLastOpenedWindow;

// Access to states
@property(nonatomic, readwrite) MainWindowFilePanelState *filePanelsState; // one and only one per window
@property(nonatomic, readonly) NCTermShellState *terminalState;            // zero or one per window
@property(nonatomic, readonly) id<NCMainWindowState> topmostState;
@property(nonatomic, readonly) nc::ops::Pool &operationsPool;

- (void)setOperationsPool:(nc::ops::Pool &)_pool;

// Toolbar support
- (void)OnShowToolbar:(id)sender;

+ (NCMainWindowController *)lastFocused;

- (void)enqueueOperation:(const std::shared_ptr<nc::ops::Operation> &)_operation;
- (void)beginSheet:(NSWindow *)sheetWindow completionHandler:(void (^)(NSModalResponse rc))handler;

@end
