// Copyright (C) 2016-2019 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once

#include "DefaultAction.h"
#include <VFS/VFS.h>
#include <functional>
#include <span>
#include <string>
#include <string_view>

namespace nc::panel::actions {

std::string JoinItemStrings(std::span<const VFSListingItem> _entries,
                            std::string_view _separator,
                            const std::function<std::string(const VFSListingItem &)> &_projection);

struct CopyFileName final : PanelAction {
    [[nodiscard]] bool Predicate(PanelController *_source) const override;
    void Perform(PanelController *_source, id _sender) const override;
};

struct CopyFilePath final : PanelAction {
    [[nodiscard]] bool Predicate(PanelController *_source) const override;
    void Perform(PanelController *_source, id _sender) const override;
};

struct CopyFileDirectory final : PanelAction {
    [[nodiscard]] bool Predicate(PanelController *_source) const override;
    void Perform(PanelController *_source, id _sender) const override;
};

namespace context {

struct CopyPathname final : PanelAction {
    explicit CopyPathname(const std::vector<VFSListingItem> &_items);
    [[nodiscard]] bool ValidateMenuItem(PanelController *_source, NSMenuItem *_item) const override;
    void Perform(PanelController *_source, id _sender) const override;

private:
    const std::vector<VFSListingItem> &m_Items;
};

} // namespace context

} // namespace nc::panel::actions
