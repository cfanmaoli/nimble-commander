// Copyright (C) 2026 The Das Commander contributors and Nimble Commander-Fork contributors.
// Subject to GNU General Public License version 3.
#pragma once

#include <Cocoa/Cocoa.h>
#include <Panel/DeepFolderComparison.h>
#include <vector>

namespace nc::panel::deep_compare_ui {

struct SyncConfirmSelection {
    bool copy_to_right = true;
    bool copy_to_left = true;
    bool delete_right = true;
    bool delete_left = true;
    bool use_trash = true;
    bool confirm_overwrites = false;
    bool only_selected = false;
};

} // namespace nc::panel::deep_compare_ui

// Modal confirmation sheet displayed when the user clicks "Synchronize…".
@interface NCFolderSyncConfirmSheet : NSWindowController
- (instancetype)initWithEntries:(const std::vector<nc::panel::deep_compare::Entry> *)_entries
                        actions:(const std::vector<nc::panel::deep_compare::SyncAction> *)_actions
                 visibleIndices:(std::vector<size_t>)_visible_indices
                selectedIndices:(std::vector<size_t>)_selected_indices
                  leftPathLabel:(NSString *)_left_label
                 rightPathLabel:(NSString *)_right_label
                 supportsTrashL:(bool)_trash_left
                 supportsTrashR:(bool)_trash_right
                  sizeFormatter:(NSByteCountFormatter *)_size_formatter;
@property(nonatomic, readonly) nc::panel::deep_compare_ui::SyncConfirmSelection selection;
@end
