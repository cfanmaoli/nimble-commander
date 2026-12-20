// Copyright (C) 2013-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once

#include <VFS/VFS_fwd.h>

#include <cstddef>
#include <cstdint>
#include <filesystem>
#include <functional>
#include <list>
#include <mutex>
#include <string>
#include <string_view>
#include <unordered_map>
#include <unordered_set>
#include <vector>

namespace nc::utility {
class TemporaryFileStorage;
}

namespace nc::panel {

// TODO: there's actually nothing specific to QuickLook here, the same mechanism can be used e.g. for iconForFile:...
class QuickLookVFSBridge
{
public:
    QuickLookVFSBridge(nc::utility::TemporaryFileStorage &_storage,
                       uint64_t _max_size = static_cast<uint64_t>(64) * 1024 * 1024,
                       uint64_t _max_cached_bytes = static_cast<uint64_t>(256) * 1024 * 1024,
                       size_t _max_cached_items = 32);
    ~QuickLookVFSBridge();

    QuickLookVFSBridge(const QuickLookVFSBridge &) = delete;
    QuickLookVFSBridge &operator=(const QuickLookVFSBridge &) = delete;

    // Synchronously fetches the item at the specified path from the specified host into a temporary storage on the real
    // native filesystem, reusing bounded session-scoped LRU entries when unchanged.
    // In case the total size of the item (including subdirectories and files) exceeds m_MaxSize, nil is returned.
    // By providing a cancel checker, the operation can be cancelled from outside. In this case, nil is returned.
    NSURL *FetchItem(const std::string &_path, VFSHost &_host, const std::function<bool()> &_cancel_checker = {});

    // Removes all cached extracted temporary files/directories from disk immediately.
    void Purge() noexcept;

    // Pins/unpins an active local preview path so LRU eviction never unlinks a file currently open in QuickLook.
    void PinPath(const std::filesystem::path &_local_path) noexcept;
    void UnpinPath(const std::filesystem::path &_local_path) noexcept;

    // Updates a caller-owned pinned path to match _url (pinning the new file URL and unpinning the previous one).
    static void UpdatePinnedURL(QuickLookVFSBridge *_bridge, std::filesystem::path &_pinned_path, NSURL *_url) noexcept;

    // Returns true if _path lies at or beneath the mounted volume path _mount.
    [[nodiscard]] static bool IsPathUnderMount(std::string_view _path, std::string_view _mount) noexcept;

    [[nodiscard]] size_t CachedItemsCount() const noexcept;
    [[nodiscard]] uint64_t CachedBytes() const noexcept;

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

    NSURL *LookupCached(const VFSHostPtr &_host,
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

} // namespace nc::panel
