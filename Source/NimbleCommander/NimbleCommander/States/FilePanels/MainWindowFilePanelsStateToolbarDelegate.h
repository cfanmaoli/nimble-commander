// Copyright (C) 2016-2025 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once

#include <memory>

@class NCOpsPoolViewController;

namespace nc::panel {
class ExternalToolsStorage;
class FileCollectorStorage;
} // namespace nc::panel
namespace nc::utility {
class ActionsShortcutsManager;
}
namespace nc::ops {
class Pool;
}

@interface MainWindowFilePanelsStateToolbarDelegate : NSObject <NSToolbarDelegate>

- (instancetype)initWithToolsStorage:(nc::panel::ExternalToolsStorage &)_storage
             actionsShortcutsManager:(const nc::utility::ActionsShortcutsManager &)_actions_shortcuts_manager
                      operationsPool:(nc::ops::Pool &)_pool
                fileCollectorStorage:(std::shared_ptr<nc::panel::FileCollectorStorage>)_collector_storage;

- (void)setFileCollectorStorage:(std::shared_ptr<nc::panel::FileCollectorStorage>)_collector_storage;
- (void)updateFileCollectorState;

@property(nonatomic, readonly) NSToolbar *toolbar;
@property(nonatomic, readonly) NCOpsPoolViewController *operationsPoolViewController;

@end
