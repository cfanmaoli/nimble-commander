// Copyright (C) 2017-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once

#include "DefaultAction.h"
#include <VFS/VFS.h>
#include <filesystem>

namespace nc::panel::actions {

// Returns true if _path (or the symlink itself when _path is a symlink) carries macOS's com.apple.quarantine xattr.
[[nodiscard]] bool HasQuarantineAttribute(const std::filesystem::path &_path) noexcept;

struct ExecuteInTerminal final : PanelAction {
    [[nodiscard]] static bool CanExecute(const VFSListingItem &_item);
    static void PerformForItem(const VFSListingItem &_item, PanelController *_target);

    [[nodiscard]] bool Predicate(PanelController *_target) const override;
    [[nodiscard]] bool ValidateMenuItem(PanelController *_target, NSMenuItem *_item) const override;
    void Perform(PanelController *_target, id _sender) const override;
};

} // namespace nc::panel::actions
