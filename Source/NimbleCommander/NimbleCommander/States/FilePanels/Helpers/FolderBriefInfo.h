// Copyright (C) 2026 Nimble Commander-Fork contributors. Subject to GNU General Public License version 3.
#pragma once

#include <VFS/VFS.h>
#include <cstdint>
#include <optional>
#include <string>
#include <string_view>
#include <sys/types.h>
#include <vector>

namespace nc::panel {

struct FolderBriefInfo {
    std::string name;
    std::string path;
    std::string symlink_target;
    bool is_native = false;
    time_t mtime = 0;
    time_t btime = 0;
    mode_t mode = 0;
    std::optional<uint64_t> calculated_size;
    bool calculating_size = false;
};

struct FolderDirectContents {
    struct PreviewItem {
        std::string name;
        bool is_dir = false;
        bool is_symlink = false;
        uint64_t size = 0;
    };

    size_t total_items = 0;
    size_t folder_count = 0;
    size_t file_count = 0;
    size_t symlink_count = 0;
    std::vector<PreviewItem> preview_items;
    bool truncated = false;
    bool count_capped = false;
    bool unreadable = false;
};

[[nodiscard]] bool ShouldShowFolderBriefInfo(const VFSListingItem &_item, bool _is_package) noexcept;
[[nodiscard]] bool IsSystemMetadataEntry(std::string_view _filename) noexcept;
[[nodiscard]] std::string FormatPosixPermissions(mode_t _mode);
[[nodiscard]] FolderDirectContents CollectFolderDirectContents(VFSHost &_host,
                                                               std::string_view _path,
                                                               bool _show_hidden = true,
                                                               size_t _max_preview = 15,
                                                               const VFSCancelChecker &_cancel = {});

} // namespace nc::panel
