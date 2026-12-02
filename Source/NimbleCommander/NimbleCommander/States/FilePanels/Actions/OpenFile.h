// Copyright (C) 2017-2020 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once

#include <VFS/VFS.h>
#include <span>
#include "DefaultAction.h"

@class NCPanelOpenWithMenuDelegate;

namespace nc::panel {
class FileOpener;
}

namespace nc::panel::actions {

struct OpenFileWithSubmenu final : PanelAction {
    OpenFileWithSubmenu(NCPanelOpenWithMenuDelegate *_menu_delegate);
    [[nodiscard]] bool Predicate(PanelController *_target) const override;
    [[nodiscard]] bool ValidateMenuItem(PanelController *_target, NSMenuItem *_item) const override;

private:
    NCPanelOpenWithMenuDelegate *m_MenuDelegate;
};

struct AlwaysOpenFileWithSubmenu final : PanelAction {
    AlwaysOpenFileWithSubmenu(NCPanelOpenWithMenuDelegate *_menu_delegate);
    [[nodiscard]] bool Predicate(PanelController *_target) const override;
    [[nodiscard]] bool ValidateMenuItem(PanelController *_target, NSMenuItem *_item) const override;

private:
    NCPanelOpenWithMenuDelegate *m_MenuDelegate;
};

struct OpenFilesWithDefaultHandler final : PanelAction {
    OpenFilesWithDefaultHandler(FileOpener &_file_opener);
    [[nodiscard]] bool Predicate(PanelController *_target) const override;
    [[nodiscard]] bool ValidateMenuItem(PanelController *_target, NSMenuItem *_item) const override;
    void Perform(PanelController *_target, id _sender) const override;

private:
    FileOpener &m_FileOpener;
};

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

namespace context {

struct OpenFileWithDefaultHandler final : PanelAction {
    OpenFileWithDefaultHandler(const std::vector<VFSListingItem> &_items, FileOpener &_file_opener);
    [[nodiscard]] bool Predicate(PanelController *_target) const override;
    void Perform(PanelController *_target, id _sender) const override;

private:
    const std::vector<VFSListingItem> &m_Items;
    FileOpener &m_FileOpener;
};

} // namespace context

} // namespace nc::panel::actions
