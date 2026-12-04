// Copyright (C) 2026 The Das Commander contributors. Subject to GNU General Public License version 3.
#pragma once

#include "../GoToPalette.h"
#include <CUI/CommandPopover.h>

@class MainWindowFilePanelState;
@class PanelController;

namespace nc::panel {
class NetworkConnectionsManager;
}

// Supplies folder rows to the command palette and keeps their captured navigation context.
@interface NCPaletteFolderSearch : NSObject

- (instancetype)initWithState:(MainWindowFilePanelState *)_state
                        panel:(PanelController *)_panel
                     snapshot:(nc::panel::go_to_palette::Snapshot)_snapshot
               networkManager:(nc::panel::NetworkConnectionsManager &)_network_manager;

@property(nonatomic, weak) NCCommandPopover *popover;

- (NSArray<NCCommandPopoverItem *> *)itemsMatchingString:(NSString *)_search;
- (void)cancelPendingSearch;

@end
