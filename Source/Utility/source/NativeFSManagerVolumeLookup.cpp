// Copyright (C) 2019-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include <Utility/NativeFSManagerVolumeLookup.h>
#include <algorithm>
#include <cassert>

namespace nc::utility {

void NativeFSManagerVolumeLookup::Insert(const std::shared_ptr<const NativeFileSystemInfo> &_volume,
                                         std::string_view _at)
{
    if( _volume == nullptr )
        throw std::invalid_argument("VolumeLookup::Insert(): _volume can't be nullptr");
    if( _at.empty() || _at.front() != '/' )
        throw std::invalid_argument("VolumeLookup::Insert(): _at must be an absolute path");
    if( _at.back() != '/' )
        throw std::invalid_argument("VolumeLookup::Insert(): _at must end with /");

    const auto it = std::ranges::find(m_Targets, _at);
    if( it == m_Targets.end() ) {
        const auto pos = std::lower_bound(
            m_Targets.begin(), m_Targets.end(), _at.size(), [](const std::string &_lhs, const size_t _len) noexcept {
                return _lhs.size() > _len;
            });
        const auto dist = std::distance(m_Targets.begin(), pos);
        m_Targets.emplace(pos, _at);
        m_Sources.insert(std::next(m_Sources.begin(), dist), _volume);
    }
    else {
        const auto dist = static_cast<size_t>(std::distance(m_Targets.begin(), it));
        assert(dist < m_Sources.size());
        m_Sources[dist] = _volume;
    }
}

void NativeFSManagerVolumeLookup::Remove(std::string_view _from)
{
    if( _from.empty() || _from.front() != '/' )
        throw std::invalid_argument("VolumeLookup::Remove(): _from must be an absolute path");
    if( _from.back() != '/' )
        throw std::invalid_argument("VolumeLookup::Remove(): _from must end with /");

    const auto it = std::ranges::find(m_Targets, _from);
    if( it != m_Targets.end() ) {
        const auto dist = std::distance(m_Targets.begin(), it);
        m_Targets.erase(it);
        m_Sources.erase(std::next(m_Sources.begin(), dist));
    }
}

std::shared_ptr<const NativeFileSystemInfo>
NativeFSManagerVolumeLookup::FindVolumeForLocation(std::string_view _location) const noexcept
{
    const size_t size = m_Targets.size();
    assert(m_Sources.size() == size);

    for( size_t index = 0; index != size; ++index ) {
        if( _location.starts_with(m_Targets[index]) )
            return m_Sources[index];
    }
    return nullptr;
}

} // namespace nc::utility
