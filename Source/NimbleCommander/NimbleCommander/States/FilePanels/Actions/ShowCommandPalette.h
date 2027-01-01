// Copyright (C) 2026 The Das Commander contributors. Subject to GNU General Public License version 3.
#pragma once

#include "DefaultAction.h"
#include "OpenWithPicker.h"
#include "../CommandPalette.h"
#include <CUI/CommandPopover.h>

@class NCPaletteFolderSearch;

namespace nc::config {
class Config;
}

namespace nc::utility {
class ActionsShortcutsManager;
}

namespace nc::panel {
class FileOpener;
class NetworkConnectionsManager;
} // namespace nc::panel

@interface NCCommandPaletteController : NSObject <NCCommandPopoverDelegate>

- (instancetype)initWithPanel:(PanelController *)_panel
                     commands:(std::vector<nc::panel::command_palette::MenuCommand>)_commands
                 folderSearch:(NCPaletteFolderSearch *)_folder_search
                  panelFolder:(NSURL *)_panel_folder
           targetsPanelFolder:(bool)_targets_panel_folder
                   fileOpener:(nc::panel::FileOpener &)_file_opener
             shortcutsManager:(const nc::utility::ActionsShortcutsManager &)_shortcuts_manager
                       config:(const nc::config::Config &)_config
          requestApplications:(nc::panel::actions::OpenWithApplicationsRequest)_request_applications;

- (void)showRelativeToRect:(NSRect)_rect ofView:(NSView *)_view;

- (void)close;
- (void)switchTarget;

@end

namespace nc::panel::actions {

// Shows a searchable list of the main menu commands and runs the chosen one the same way the menu would.
// Invoking it again while the palette is shown closes the palette.
// The palette can only be opened while the state's window is key and has no sheet attached, otherwise the commands
// would be validated against another window or could act on this one behind a sheet.
struct ShowCommandPalette final : StateAction {
    ShowCommandPalette(const nc::utility::ActionsShortcutsManager &_shortcuts_manager,
                       FileOpener &_file_opener,
                       NetworkConnectionsManager &_network_manager,
                       const nc::config::Config &_config,
                       bool _targets_panel_folder = false);
    [[nodiscard]] bool Predicate(MainWindowFilePanelState *_target) const override;
    void Perform(MainWindowFilePanelState *_target, id _sender) const override;

private:
    const nc::utility::ActionsShortcutsManager &m_ShortcutsManager;
    FileOpener &m_FileOpener;
    NetworkConnectionsManager &m_NetworkManager;
    const nc::config::Config &m_Config;
    bool m_TargetsPanelFolder;
};

} // namespace nc::panel::actions
