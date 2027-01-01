// Copyright (C) 2018 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once

#include <string_view>
@class NSImage;

namespace nc::vfsicon {

/**
 * All methods are thread-safe.
 */
class WorkspaceExtensionIconsCache
{
public:
    virtual ~WorkspaceExtensionIconsCache() = default;

    /**
     * Returns an icon for the extension if the cache already contains it.
     * Otherwise returns nil.
     * Can return nil if the cache wasn't able to produce a corresponding image previously.
     */
    [[nodiscard]] virtual NSImage *CachedIconForExtension(std::string_view _extension) const = 0;

    [[nodiscard]] virtual NSImage *CachedIconForExtension(std::string_view _extension,
                                                          [[maybe_unused]] int _icon_px_size) const
    {
        return CachedIconForExtension(_extension);
    }

    /**
     * Returns an icon for the extension only if the exact requested pixel-size bucket is already
     * cached and non-nil (no cross-bucket fallback). Used to decide whether background production
     * can be skipped completely.
     */
    [[nodiscard]] virtual NSImage *ExactCachedIconForExtension([[maybe_unused]] std::string_view _extension,
                                                               [[maybe_unused]] int _icon_px_size) const
    {
        return nullptr;
    }

    /**
     * Checks whether the cache already contains an icon for the extension.
     * If it does - returns it.
     * Otherwise tries to produce a corresponding image.
     * Can return nil.
     */
    virtual NSImage *IconForExtension(std::string_view _extension) = 0;

    virtual NSImage *IconForExtension(std::string_view _extension, [[maybe_unused]] int _icon_px_size)
    {
        return IconForExtension(_extension);
    }

    [[nodiscard]] virtual NSImage *GenericFileIcon() const = 0;

    [[nodiscard]] virtual NSImage *GenericFileIcon([[maybe_unused]] int _icon_px_size) const
    {
        return GenericFileIcon();
    }

    [[nodiscard]] virtual NSImage *GenericFolderIcon() const = 0;

    [[nodiscard]] virtual NSImage *GenericFolderIcon([[maybe_unused]] int _icon_px_size) const
    {
        return GenericFolderIcon();
    }
};

} // namespace nc::vfsicon
