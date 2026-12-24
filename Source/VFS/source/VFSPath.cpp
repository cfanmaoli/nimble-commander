// Copyright (C) 2013-2024 Michael Kazakov. Subject to GNU General Public License version 3.
#include "../include/VFS/Host.h"
#include "../include/VFS/VFSPath.h"

namespace nc::vfs {

VFSPath::VFSPath() noexcept = default;

VFSPath::VFSPath(const VFSHostPtr &_host, std::filesystem::path _path) : m_Host(_host), m_Path(std::move(_path))
{
}

VFSPath::VFSPath(VFSHost &_host, std::filesystem::path _path) : VFSPath(_host.shared_from_this(), std::move(_path))
{
}

const VFSHostPtr &VFSPath::Host() const noexcept
{
    return m_Host;
}

const std::string &VFSPath::Path() const noexcept
{
    return m_Path.native();
}

VFSPath::operator bool() const noexcept
{
    return static_cast<bool>(m_Host);
}

void VFSPath::Reset()
{
    m_Host.reset();
    m_Path.clear();
}

bool operator<(const VFSPath &_lhs, const VFSPath &_rhs) noexcept
{
    return _lhs.Host() != _rhs.Host() ? _lhs.Host() < _rhs.Host() : _lhs.Path() < _rhs.Path();
}

bool operator==(const VFSPath &_lhs, const VFSPath &_rhs) noexcept
{
    return _lhs.Host() == _rhs.Host() && _lhs.Path() == _rhs.Path();
}

bool operator!=(const VFSPath &_lhs, const VFSPath &_rhs) noexcept
{
    return !(_lhs == _rhs);
}

} // namespace nc::vfs
