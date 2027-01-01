// Copyright (C) 2019 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once

#include <string_view>

namespace nc::vfsicon {

class ExtensionsWhitelist
{
public:
    virtual ~ExtensionsWhitelist() = 0;
    [[nodiscard]] virtual bool AllowExtension(std::string_view _extension) const = 0;
};

} // namespace nc::vfsicon
