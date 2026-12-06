// Copyright (C) 2026 The Das Commander contributors. Subject to GNU General Public License version 3.
#pragma once

#include <Cocoa/Cocoa.h>
#include <VFS/VFS.h>
#include <functional>
#include <memory>
#include <string>

namespace nc::ops {
class Operation;
}

// A window that compares two folder trees recursively, lists the differences and copies them across. It is a
// regular window rather than a sheet, so that the copy operations can show their own dialogs on the main window.
@interface NCDeepCompareWindowController : NSWindowController <NSWindowDelegate>

- (instancetype)initWithLeftHost:(VFSHostPtr)_left_host
                        leftPath:(std::string)_left_path
                       rightHost:(VFSHostPtr)_right_host
                       rightPath:(std::string)_right_path;

// Called on the main queue with each copy operation to run. Returns false if it could not be started, e.g.
// because the main window is gone.
@property(nonatomic) std::function<bool(const std::shared_ptr<nc::ops::Operation> &, bool)> enqueueOperation;

// Shows the window centred over _parent and starts comparing. The window keeps itself alive until it is closed.
- (void)showOverWindow:(NSWindow *)_parent;

@end
