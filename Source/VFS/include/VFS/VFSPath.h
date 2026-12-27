// Copyright (C) 2013-2022 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once

#include "VFSDeclarations.h"
#include "VFSConfiguration.h"

#include <filesystem>

namespace nc::vfs {

class VFSPath
{
public:
    VFSPath() noexcept;
    VFSPath(const VFSHostPtr &_host, std::filesystem::path _path);
    VFSPath(VFSHost &_host, std::filesystem::path _path);
    VFSPath(const VFSPath &_rhs) = default;
    VFSPath(VFSPath &&_rhs) = default;

    [[nodiscard]] const VFSHostPtr &Host() const noexcept;
    [[nodiscard]] const std::string &Path() const noexcept;
    operator bool() const noexcept;
    void Reset();

    VFSPath &operator=(const VFSPath &_rhs) = default;
    VFSPath &operator=(VFSPath &&_rhs) = default;

    friend bool operator<(const VFSPath &_lhs, const VFSPath &_rhs) noexcept;
    friend bool operator==(const VFSPath &_lhs, const VFSPath &_rhs) noexcept;
    friend bool operator!=(const VFSPath &_lhs, const VFSPath &_rhs) noexcept;

private:
    VFSHostPtr m_Host;
    std::filesystem::path m_Path;
};

} // namespace nc::vfs
