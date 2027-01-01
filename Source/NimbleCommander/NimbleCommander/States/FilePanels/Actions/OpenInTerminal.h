// Copyright (C) 2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#pragma once

#include "DefaultAction.h"
#include <Config/Config.h>
#include <VFS/VFS.h>
#include <optional>
#include <string>

namespace nc::panel::actions {

struct OpenInTerminal final : PanelAction {
    explicit OpenInTerminal(const nc::config::Config &_config);

    struct TargetSelectionContext {
        size_t selected_count = 0;
        VFSListingItem single_selected_item;
        VFSListingItem focused_item;
        bool is_uniform_or_flat = false;
        bool has_native_panel_vfs = false;
        std::string current_directory_path;
    };

    [[nodiscard]] static bool CanOpenItemInTerminal(const VFSListingItem &_item);
    [[nodiscard]] static std::optional<std::string> ResolveTargetDirectory(const TargetSelectionContext &_ctx);
    [[nodiscard]] static std::optional<std::string> TargetDirectoryForPanel(PanelController *_target);

    [[nodiscard]] bool Predicate(PanelController *_target) const override;
    void Perform(PanelController *_target, id _sender) const override;

private:
    const nc::config::Config &m_Config;
};

} // namespace nc::panel::actions
