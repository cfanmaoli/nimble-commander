// Copyright (C) 2017-2020 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once
#include "DefaultAction.h"
#include <VFS/VFS.h>
#include <memory>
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

using OpenWithApplications = std::shared_ptr<const std::vector<OpenWithApplication>>;
using OpenWithApplicationsCompletion = void (^)(OpenWithApplications);
using OpenWithApplicationsRequest = OpenWithApplications (^)(OpenWithApplicationsCompletion);

NSArray<NSString *> *RecentOpenWithApplications();
// On the main queue, return a fresh cached result or start/join discovery and reply asynchronously.
// Only the latest requester receives the reply because there is one command palette at a time.
OpenWithApplications RequestOpenWithApplications(OpenWithApplicationsCompletion _completion);
bool CanOpenWithApplication(std::span<const VFSListingItem> _items);
bool OpenItemsWithApplication(const std::vector<VFSListingItem> &_items,
                              PanelController *_panel,
                              FileOpener &_file_opener,
                              NSString *_application_path);

} // namespace nc::panel::actions
