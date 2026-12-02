// Copyright (C) 2017-2020 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once
#include "DefaultAction.h"
#include <VFS/VFS.h>
#include <span>

namespace nc::panel {
class FileOpener;
}

namespace nc::panel::actions {

// Opens the shared palette with application choices first.
struct OpenFilesWithAppPicker final : PanelAction {
    [[nodiscard]] bool Predicate(PanelController *_target) const override;
    void Perform(PanelController *_target, id _sender) const override;
};

struct OpenWithApplication {
    NSString *path;
    NSString *name;
};

NSArray<NSString *> *RecentOpenWithApplications();
std::vector<OpenWithApplication> GatherOpenWithApplications();
bool CanOpenWithApplication(std::span<const VFSListingItem> _items);
void OpenItemsWithApplication(const std::vector<VFSListingItem> &_items,
                              PanelController *_panel,
                              FileOpener &_file_opener,
                              NSString *_application_path);

} // namespace nc::panel::actions
