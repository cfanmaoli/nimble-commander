// Copyright (C) 2019-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once

#include "ViewerImplementationProtocol.h"
#include "Theme.h"
#include <VFS/VFS_fwd.h>
#include <Cocoa/Cocoa.h>

#include <cstddef>
#include <cstdint>
#include <filesystem>
#include <functional>
#include <list>
#include <mutex>
#include <optional>
#include <string>
#include <string_view>
#include <unordered_map>
#include <unordered_set>
#include <vector>

namespace nc::utility {
class TemporaryFileStorage;
}

namespace nc::viewer {

// Returns true if _path lies at or beneath the mounted volume path _mount.
[[nodiscard]] inline bool IsPathUnderMount(std::string_view _path, std::string_view _mount) noexcept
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

// Bounded session-scoped LRU cache for staging remote/archive VFS items to local temporary storage for Quick Look.
class VFSPreviewCache
{
public:
    VFSPreviewCache(nc::utility::TemporaryFileStorage &_storage,
                    uint64_t _max_size = static_cast<uint64_t>(64) * 1024 * 1024,
                    uint64_t _max_cached_bytes = static_cast<uint64_t>(256) * 1024 * 1024,
                    size_t _max_cached_items = 32);
    ~VFSPreviewCache();

    VFSPreviewCache(const VFSPreviewCache &) = delete;
    VFSPreviewCache &operator=(const VFSPreviewCache &) = delete;

    // Synchronously fetches the item at _path from _host into temporary storage, reusing unchanged LRU entries.
    // Returns std::nullopt if the item exceeds MaxSize(), cannot be copied, or _cancel_checker returns true.
    [[nodiscard]] std::optional<std::filesystem::path>
    FetchItem(const std::string &_path, VFSHost &_host, const std::function<bool()> &_cancel_checker = {});

    // Removes all cached extracted temporary files/directories from disk immediately.
    void Purge() noexcept;

    // Pins/unpins an active local preview path so LRU eviction never unlinks a file currently open in Quick Look.
    void PinPath(const std::filesystem::path &_local_path) noexcept;
    void UnpinPath(const std::filesystem::path &_local_path) noexcept;

    [[nodiscard]] size_t CachedItemsCount() const noexcept;
    [[nodiscard]] uint64_t CachedBytes() const noexcept;
    [[nodiscard]] uint64_t MaxSize() const noexcept { return m_MaxSize; }

private:
    struct CacheEntry {
        VFSHostWeakPtr host;
        std::string vfs_path;
        bool is_dir = false;
        uint64_t size = 0;
        time_t mtime_sec = 0;
        long mtime_nsec = 0;
        std::filesystem::path local_path;
        uint64_t disk_bytes = 0;
    };

    bool IsPinnedLocked(const std::filesystem::path &_local_path) const noexcept;
    void ScheduleRemovalLocked(std::filesystem::path _local_path, std::vector<std::filesystem::path> &_to_remove);

    std::optional<std::filesystem::path> LookupCached(const VFSHostPtr &_host,
                                                      const std::string &_path,
                                                      bool _is_dir,
                                                      uint64_t _size,
                                                      time_t _mtime_sec,
                                                      long _mtime_nsec);
    void StoreCached(const VFSHostPtr &_host,
                     const std::string &_path,
                     bool _is_dir,
                     uint64_t _size,
                     time_t _mtime_sec,
                     long _mtime_nsec,
                     const std::filesystem::path &_local_path,
                     uint64_t _disk_bytes);

    nc::utility::TemporaryFileStorage &m_TempStorage;
    uint64_t m_MaxSize;
    uint64_t m_MaxCachedBytes;
    size_t m_MaxCachedItems;
    mutable std::mutex m_CacheLock;
    std::list<CacheEntry> m_Cache; // MRU at front
    std::vector<std::filesystem::path> m_UncachedTempPaths;
    std::unordered_map<std::string, size_t> m_PinnedPaths;
    std::unordered_set<std::string> m_DeferredRemovals;
    uint64_t m_TotalCachedBytes = 0;
};

} // namespace nc::viewer

@interface NCViewerPreviewModeView : NSView <NCViewerImplementationProtocol>

- (instancetype)initWithFrame:(NSRect)_frame NS_UNAVAILABLE;
- (instancetype)initWithFrame:(NSRect)_frame
                         path:(const std::filesystem::path &)_path
                        theme:(const nc::viewer::Theme &)_theme;
- (instancetype)initWithFrame:(NSRect)_frame
                         path:(const std::filesystem::path &)_path
                        theme:(const nc::viewer::Theme &)_theme
      hazardousExtensionsList:(std::string_view)_hazardous_extensions_list;

- (void)showStatusMessage:(NSString *)_message;
- (void)releasePreviewForUnmount;

@end
