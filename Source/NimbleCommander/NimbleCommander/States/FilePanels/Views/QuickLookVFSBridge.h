// Copyright (C) 2013-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once

#include <VFS/VFS_fwd.h>
#include <VFS/VFSListing.h>

#include <cstddef>
#include <cstdint>
#include <filesystem>
#include <functional>
#include <memory>
#include <string>
#include <string_view>

namespace nc::utility {
class TemporaryFileStorage;
}
namespace nc::viewer {
class VFSPreviewCache;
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

    // Shared cache backing this bridge, injectable into NCViewerView so all previews share one LRU pool.
    [[nodiscard]] const std::shared_ptr<nc::viewer::VFSPreviewCache> &SharedCache() const noexcept;

    // Updates a caller-owned pinned path to match _url (pinning the new file URL and unpinning the previous one).
    static void UpdatePinnedURL(QuickLookVFSBridge *_bridge, std::filesystem::path &_pinned_path, NSURL *_url) noexcept;

    // Returns true if _path lies at or beneath the mounted volume path _mount.
    [[nodiscard]] static bool IsPathUnderMount(std::string_view _path, std::string_view _mount) noexcept;

    // Returns true if _item is a directory package/bundle (uses NSWorkspace on native FS, UTType fallback otherwise).
    [[nodiscard]] static bool IsDirectoryPackage(const VFSListingItem &_item) noexcept;

    [[nodiscard]] size_t CachedItemsCount() const noexcept;
    [[nodiscard]] uint64_t CachedBytes() const noexcept;

private:
    std::shared_ptr<nc::viewer::VFSPreviewCache> m_Cache;
};

} // namespace nc::panel
