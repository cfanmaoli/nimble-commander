// Copyright (C) 2013-2025 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once

#include "MainWindowStateProtocol.h"
#include <VFS/VFS.h>
#include <string>

@class OperationsController;
@class MainWindowFilePanelState;
@class NCMainWindow;

namespace nc::ops {
class Pool;
class Operation;
} // namespace nc::ops

@interface NCMainWindowController : NSWindowController <NSWindowDelegate, NSWindowRestoration, NSMenuItemValidation>

- (instancetype)initWithWindow:(NCMainWindow *)_window;

// Window state manipulations
- (void)ResignAsWindowState:(id)_state;

- (void)requestViewerFor:(std::string)_filepath at:(std::shared_ptr<VFSHost>)_host;

- (void)RequestExternalEditorTerminalExecution:(const std::string &)_full_app_path
                                        params:(const std::string &)_params
                                     fileTitle:(const std::string &)_file_title;

- (bool)restoreDefaultWindowStateFromConfig;
+ (bool)restoreDefaultWindowStateFromConfig:(MainWindowFilePanelState *)_state;
- (void)restoreDefaultWindowStateFromLastOpenedWindow;
+ (bool)canRestoreDefaultWindowStateFromLastOpenedWindow;

// Access to states
@property(nonatomic, readwrite) MainWindowFilePanelState *filePanelsState; // one and only one per window
@property(nonatomic, readonly) id<NCMainWindowState> topmostState;
@property(nonatomic, readonly) nc::ops::Pool &operationsPool;

- (void)setOperationsPool:(nc::ops::Pool &)_pool;

// Toolbar support
- (void)OnShowToolbar:(id)sender;

+ (NCMainWindowController *)lastFocused;

- (void)enqueueOperation:(const std::shared_ptr<nc::ops::Operation> &)_operation;
- (void)beginSheet:(NSWindow *)sheetWindow completionHandler:(void (^)(NSModalResponse rc))handler;

@end
