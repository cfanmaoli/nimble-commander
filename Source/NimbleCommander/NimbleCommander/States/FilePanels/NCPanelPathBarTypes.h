#pragma once

#include <Base/Error.h>
#include <Panel/PathBar.h>

#include <cstdint>
#include <expected>
#include <functional>

namespace nc::panel {

// UI-level commands triggered from the path bar context menu.
enum class NCPanelPathBarContextCommand : uint8_t {
    Open = 0,
    OpenInNewTab,
    OpenInTerminal,
    CopyPath,
    EditPath,
};

using NCPanelPathBarContextMenuAction =
    std::function<void(NSString *_Nonnull posixPath, NCPanelPathBarContextCommand command)>;

using NCPanelPathBarEditNavigationHandler =
    std::function<void(const std::string &path,
                       std::function<void(const std::expected<void, nc::Error> &)> completion)>;

} // namespace nc::panel
