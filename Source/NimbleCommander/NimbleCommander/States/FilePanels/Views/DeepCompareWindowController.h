// Copyright (C) 2026 The Das Commander contributors and Nimble Commander-Fork contributors.
// Subject to GNU General Public License version 3.
#pragma once

#include <Cocoa/Cocoa.h>
#include <VFS/VFS.h>
#include <functional>
#include <memory>
#include <string>
#include <vector>

namespace nc::ops {
class Operation;
}

// A window that compares two folder trees and synchronizes differences (Total Commander style).
// Kept as a regular window rather than a sheet so that file operations can show their own dialogs on the main window.
@interface NCDeepCompareWindowController : NSWindowController <NSWindowDelegate>

- (instancetype)initWithLeftHost:(VFSHostPtr)_left_host
                        leftPath:(std::string)_left_path
                       rightHost:(VFSHostPtr)_right_host
                       rightPath:(std::string)_right_path
                   selectedNames:(std::vector<std::string>)_selected_names;

// Called on the main queue with each operation (mkdir / copy / delete) to run.
// Returns false if it could not be started, e.g. because the main window is gone.
@property(nonatomic) std::function<bool(const std::shared_ptr<nc::ops::Operation> &, bool)> enqueueOperation;

// Called on the main queue when the user asks to reveal a compared item in the left or right main panel.
@property(nonatomic) std::function<
    void(bool _left_panel, const VFSHostPtr &_host, const std::string &_directory, const std::string &_filename)>
    revealInPanel;

// Called on the main queue when the user double-clicks or chooses "View" on a compared file.
@property(nonatomic) std::function<void(const VFSHostPtr &_host, const std::string &_filepath)> viewFile;

// Shows the window centred over _parent without auto-scanning. The window keeps itself alive until closed.
- (void)showOverWindow:(NSWindow *)_parent;

@end
