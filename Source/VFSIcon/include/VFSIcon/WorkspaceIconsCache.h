// Copyright (C) 2018 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once

#include <cstdint>
#include <optional>
#include <string>
#include <sys/types.h>
@class NSImage;

namespace nc::vfsicon {

/**
 * All methods are thread-safe.
 */
class WorkspaceIconsCache
{
public:
    struct FileStateHint {
        uint64_t size = 0;
        uint64_t mtime = 0;
        mode_t mode = 0;
        uint32_t flags = 0;
    };

    virtual ~WorkspaceIconsCache() = default;

    /**
     * Returns cached Workspace Icon for specified filename without any checking if it is outdated.
     * Caller should call ProduceThumbnail if he wants to get an actual one.
     */
    virtual NSImage *IconIfHas(const std::string &_file_path) = 0;

    /**
     * Size-aware lookup; defaults to the unsized lookup for mocks/implementations without
     * per-size rasterization buckets.
     */
    virtual NSImage *IconIfHas(const std::string &_file_path, [[maybe_unused]] int _icon_px_size)
    {
        return IconIfHas(_file_path);
    }

    /**
     * Will check if the cache has an appropriate icon for the path.
     * If it does not - will build an icon from scratch.
     * If it has - will check if the file changed and will rebuild the icon only if this is
     * required.
     * Will return nil for files inaccessible with regular rights.
     */
    virtual NSImage *ProduceIcon(const std::string &_file_path) = 0;

    /**
     * Size-aware production; defaults to the unsized production for mocks/implementations without
     * per-size rasterization buckets.
     */
    virtual NSImage *ProduceIcon(const std::string &_file_path, [[maybe_unused]] int _icon_px_size)
    {
        return ProduceIcon(_file_path);
    }

    /**
     * Size-aware production with optional caller-supplied FileStateHint to avoid redundant stat()
     * syscalls on valid cache hits.
     */
    virtual NSImage *ProduceIcon(const std::string &_file_path,
                                 int _icon_px_size,
                                 [[maybe_unused]] const std::optional<FileStateHint> &_hint)
    {
        return ProduceIcon(_file_path, _icon_px_size);
    }
};

} // namespace nc::vfsicon
