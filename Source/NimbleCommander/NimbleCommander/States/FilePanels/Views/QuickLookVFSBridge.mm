// Copyright (C) 2013-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "QuickLookVFSBridge.h"
#include <Utility/StringExtras.h>
#include <Utility/TemporaryFileStorage.h>
#include <VFS/VFS.h>
#include <algorithm>
#include <sys/stat.h>
#include <unistd.h>
#include <vector>

namespace nc::panel {

using nc::vfs::easy::CopyDirectoryToTempStorage;
using nc::vfs::easy::CopyFileToTempStorage;

namespace {

uint64_t ComputeLocalDiskUsage(const std::filesystem::path &_path) noexcept
{
    std::error_code ec;
    const auto status = std::filesystem::symlink_status(_path, ec);
    if( ec )
        return 0;
    if( std::filesystem::is_regular_file(status) ) {
        const auto sz = std::filesystem::file_size(_path, ec);
        return ec ? 0 : static_cast<uint64_t>(sz);
    }
    if( std::filesystem::is_directory(status) ) {
        uint64_t sum = 0;
        for( std::filesystem::recursive_directory_iterator it(_path, ec), end; !ec && it != end; it.increment(ec) ) {
            std::error_code item_ec;
            if( it->is_regular_file(item_ec) && !item_ec ) {
                const auto sz = it->file_size(item_ec);
                if( !item_ec )
                    sum += static_cast<uint64_t>(sz);
            }
        }
        return sum;
    }
    return 0;
}

void RemoveTempPaths(const std::vector<std::filesystem::path> &_paths) noexcept
{
    for( const auto &p : _paths ) {
        if( p.empty() )
            continue;
        std::error_code ec;
        std::filesystem::remove_all(p, ec);
    }
}

} // namespace

QuickLookVFSBridge::QuickLookVFSBridge(nc::utility::TemporaryFileStorage &_storage,
                                       uint64_t _max_size,
                                       uint64_t _max_cached_bytes,
                                       size_t _max_cached_items)
    : m_TempStorage(_storage), m_MaxSize(_max_size), m_MaxCachedBytes(_max_cached_bytes),
      m_MaxCachedItems(_max_cached_items)
{
}

QuickLookVFSBridge::~QuickLookVFSBridge()
{
    Purge();
}

void QuickLookVFSBridge::Purge() noexcept
{
    std::vector<std::filesystem::path> to_remove;
    {
        const std::lock_guard lock{m_CacheLock};
        to_remove.reserve(m_Cache.size() + m_UncachedTempPaths.size() + m_DeferredRemovals.size());
        for( auto &entry : m_Cache )
            to_remove.push_back(std::move(entry.local_path));
        for( auto &path : m_UncachedTempPaths )
            to_remove.push_back(std::move(path));
        for( const auto &deferred : m_DeferredRemovals )
            to_remove.emplace_back(deferred);
        m_Cache.clear();
        m_UncachedTempPaths.clear();
        m_DeferredRemovals.clear();
        m_PinnedPaths.clear();
        m_TotalCachedBytes = 0;
    }
    RemoveTempPaths(to_remove);
}

bool QuickLookVFSBridge::IsPinnedLocked(const std::filesystem::path &_local_path) const noexcept
{
    if( _local_path.empty() )
        return false;
    return m_PinnedPaths.contains(_local_path.native());
}

void QuickLookVFSBridge::ScheduleRemovalLocked(std::filesystem::path _local_path,
                                               std::vector<std::filesystem::path> &_to_remove)
{
    if( _local_path.empty() )
        return;
    if( IsPinnedLocked(_local_path) )
        m_DeferredRemovals.insert(_local_path.native());
    else
        _to_remove.push_back(std::move(_local_path));
}

void QuickLookVFSBridge::PinPath(const std::filesystem::path &_local_path) noexcept
{
    if( _local_path.empty() )
        return;
    const std::lock_guard lock{m_CacheLock};
    ++m_PinnedPaths[_local_path.native()];
}

void QuickLookVFSBridge::UnpinPath(const std::filesystem::path &_local_path) noexcept
{
    if( _local_path.empty() )
        return;
    std::vector<std::filesystem::path> to_remove;
    {
        const std::lock_guard lock{m_CacheLock};
        const auto pin_it = m_PinnedPaths.find(_local_path.native());
        if( pin_it == m_PinnedPaths.end() )
            return;
        if( pin_it->second > 1 ) {
            --pin_it->second;
            return;
        }
        m_PinnedPaths.erase(pin_it);

        if( const auto def_it = m_DeferredRemovals.find(_local_path.native()); def_it != m_DeferredRemovals.end() ) {
            to_remove.emplace_back(*def_it);
            m_DeferredRemovals.erase(def_it);
        }
        else if( const auto unc_it = std::ranges::find(m_UncachedTempPaths, _local_path);
                 unc_it != m_UncachedTempPaths.end() ) {
            to_remove.push_back(std::move(*unc_it));
            m_UncachedTempPaths.erase(unc_it);
        }
    }
    RemoveTempPaths(to_remove);
}

size_t QuickLookVFSBridge::CachedItemsCount() const noexcept
{
    const std::lock_guard lock{m_CacheLock};
    return m_Cache.size();
}

uint64_t QuickLookVFSBridge::CachedBytes() const noexcept
{
    const std::lock_guard lock{m_CacheLock};
    return m_TotalCachedBytes;
}

NSURL *QuickLookVFSBridge::LookupCached(const VFSHostPtr &_host,
                                        const std::string &_path,
                                        bool _is_dir,
                                        uint64_t _size,
                                        time_t _mtime_sec,
                                        long _mtime_nsec)
{
    if( !_host || m_MaxCachedItems == 0 )
        return nil;

    std::vector<std::filesystem::path> stale_to_remove;
    std::filesystem::path hit_path;
    {
        const std::lock_guard lock{m_CacheLock};
        for( auto it = m_Cache.begin(); it != m_Cache.end(); ) {
            const auto locked = it->host.lock();
            if( !locked ) {
                if( m_TotalCachedBytes >= it->disk_bytes )
                    m_TotalCachedBytes -= it->disk_bytes;
                else
                    m_TotalCachedBytes = 0;
                ScheduleRemovalLocked(std::move(it->local_path), stale_to_remove);
                it = m_Cache.erase(it);
                continue;
            }
            if( locked == _host && it->vfs_path == _path && it->is_dir == _is_dir ) {
                if( it->size == _size && it->mtime_sec == _mtime_sec && it->mtime_nsec == _mtime_nsec &&
                    ::access(it->local_path.c_str(), R_OK) == 0 ) {
                    m_Cache.splice(m_Cache.begin(), m_Cache, it);
                    hit_path = m_Cache.front().local_path;
                }
                else {
                    if( m_TotalCachedBytes >= it->disk_bytes )
                        m_TotalCachedBytes -= it->disk_bytes;
                    else
                        m_TotalCachedBytes = 0;
                    ScheduleRemovalLocked(std::move(it->local_path), stale_to_remove);
                    m_Cache.erase(it);
                }
                break;
            }
            ++it;
        }
    }

    RemoveTempPaths(stale_to_remove);
    if( hit_path.empty() )
        return nil;

    NSString *const ns_path = [NSString stringWithUTF8StdString:hit_path.native()];
    return ns_path ? [NSURL fileURLWithPath:ns_path] : nil;
}

void QuickLookVFSBridge::StoreCached(const VFSHostPtr &_host,
                                     const std::string &_path,
                                     bool _is_dir,
                                     uint64_t _size,
                                     time_t _mtime_sec,
                                     long _mtime_nsec,
                                     const std::filesystem::path &_local_path,
                                     uint64_t _disk_bytes)
{
    if( !_host || m_MaxCachedItems == 0 || _disk_bytes > m_MaxCachedBytes ) {
        std::vector<std::filesystem::path> pruned;
        if( !_local_path.empty() ) {
            const std::lock_guard lock{m_CacheLock};
            m_UncachedTempPaths.push_back(_local_path);
            constexpr size_t kMaxUnpinnedUncached = 4;
            size_t unpinned_count = 0;
            for( const auto &p : m_UncachedTempPaths ) {
                if( !IsPinnedLocked(p) )
                    ++unpinned_count;
            }
            for( auto it = m_UncachedTempPaths.begin();
                 it != m_UncachedTempPaths.end() && unpinned_count > kMaxUnpinnedUncached; ) {
                if( !IsPinnedLocked(*it) && *it != _local_path ) {
                    pruned.push_back(std::move(*it));
                    it = m_UncachedTempPaths.erase(it);
                    --unpinned_count;
                }
                else {
                    ++it;
                }
            }
        }
        RemoveTempPaths(pruned);
        return;
    }

    std::vector<std::filesystem::path> evicted;
    {
        const std::lock_guard lock{m_CacheLock};
        for( auto it = m_Cache.begin(); it != m_Cache.end(); ) {
            const auto locked = it->host.lock();
            if( !locked || (locked == _host && it->vfs_path == _path) ) {
                if( m_TotalCachedBytes >= it->disk_bytes )
                    m_TotalCachedBytes -= it->disk_bytes;
                else
                    m_TotalCachedBytes = 0;
                ScheduleRemovalLocked(std::move(it->local_path), evicted);
                it = m_Cache.erase(it);
            }
            else {
                ++it;
            }
        }

        m_Cache.push_front(CacheEntry{
            .host = _host,
            .vfs_path = _path,
            .is_dir = _is_dir,
            .size = _size,
            .mtime_sec = _mtime_sec,
            .mtime_nsec = _mtime_nsec,
            .local_path = _local_path,
            .disk_bytes = _disk_bytes,
        });
        m_TotalCachedBytes += _disk_bytes;

        while( m_Cache.size() > 1 && (m_Cache.size() > m_MaxCachedItems || m_TotalCachedBytes > m_MaxCachedBytes) ) {
            // Find the least-recently-used entry that is not currently pinned by an active QuickLook viewer.
            auto victim = m_Cache.end();
            for( auto it = std::prev(m_Cache.end()); it != m_Cache.begin(); --it ) {
                if( !IsPinnedLocked(it->local_path) ) {
                    victim = it;
                    break;
                }
            }
            if( victim == m_Cache.end() )
                break; // All older entries are pinned by active previews; defer eviction until unpinned.

            if( m_TotalCachedBytes >= victim->disk_bytes )
                m_TotalCachedBytes -= victim->disk_bytes;
            else
                m_TotalCachedBytes = 0;
            evicted.push_back(std::move(victim->local_path));
            m_Cache.erase(victim);
        }
    }
    RemoveTempPaths(evicted);
}

NSURL *
QuickLookVFSBridge::FetchItem(const std::string &_path, VFSHost &_host, const std::function<bool()> &_cancel_checker)
{
    if( _cancel_checker && _cancel_checker() )
        return nil;

    const std::expected<VFSStat, Error> st = _host.Stat(_path, 0, _cancel_checker);
    if( !st )
        return nil;

    const VFSHostPtr host_ptr = _host.SharedPtr();
    const bool is_dir = st->mode_bits.dir;

    if( !is_dir ) {
        if( st->size > m_MaxSize )
            return nil;

        if( NSURL *const cached = LookupCached(host_ptr, _path, false, st->size, st->mtime.tv_sec, st->mtime.tv_nsec) )
            return cached;

        const std::optional<std::filesystem::path> copied_path =
            CopyFileToTempStorage(_path, _host, m_TempStorage, _cancel_checker, m_MaxSize);
        if( !copied_path )
            return nil;

        const uint64_t disk_bytes = ComputeLocalDiskUsage(*copied_path);
        StoreCached(host_ptr, _path, false, st->size, st->mtime.tv_sec, st->mtime.tv_nsec, *copied_path, disk_bytes);

        NSString *const ns_copied_path = [NSString stringWithUTF8StdString:*copied_path];
        if( !ns_copied_path )
            return nil;

        return [NSURL fileURLWithPath:ns_copied_path];
    }
    else {
        // basic check that directory looks like a bundle
        const std::filesystem::path fs_path(_path);
        if( !fs_path.has_extension() || fs_path.filename() == fs_path.extension() )
            return nil;

        if( NSURL *const cached = LookupCached(host_ptr, _path, true, st->size, st->mtime.tv_sec, st->mtime.tv_nsec) )
            return cached;

        const std::optional<std::filesystem::path> copied_path =
            CopyDirectoryToTempStorage(_path, _host, m_MaxSize, m_TempStorage, _cancel_checker);
        if( !copied_path )
            return nil;

        const uint64_t disk_bytes = ComputeLocalDiskUsage(*copied_path);
        StoreCached(host_ptr, _path, true, st->size, st->mtime.tv_sec, st->mtime.tv_nsec, *copied_path, disk_bytes);

        NSString *const ns_copied_path = [NSString stringWithUTF8StdString:*copied_path];
        if( !ns_copied_path )
            return nil;

        return [NSURL fileURLWithPath:ns_copied_path];
    }
}

void QuickLookVFSBridge::UpdatePinnedURL(QuickLookVFSBridge *_bridge,
                                         std::filesystem::path &_pinned_path,
                                         NSURL *_url) noexcept
{
    std::filesystem::path next_path;
    if( _url != nil && _url.isFileURL ) {
        if( const char *const fs_rep = _url.fileSystemRepresentation )
            next_path = fs_rep;
    }
    if( next_path == _pinned_path )
        return;
    if( !next_path.empty() && _bridge != nullptr )
        _bridge->PinPath(next_path);
    if( !_pinned_path.empty() && _bridge != nullptr )
        _bridge->UnpinPath(_pinned_path);
    _pinned_path = std::move(next_path);
}

bool QuickLookVFSBridge::IsPathUnderMount(std::string_view _path, std::string_view _mount) noexcept
{
    if( _path.empty() || _mount.empty() )
        return false;
    while( _mount.size() > 1 && _mount.back() == '/' )
        _mount.remove_suffix(1);
    if( _mount == "/" )
        return _path.starts_with('/');
    return _path == _mount ||
           (_path.size() > _mount.size() && _path.starts_with(_mount) && _path[_mount.size()] == '/');
}

} // namespace nc::panel
