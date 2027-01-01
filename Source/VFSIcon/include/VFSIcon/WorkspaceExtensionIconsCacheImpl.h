// Copyright (C) 2017-2024 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once

#include <array>
#include <memory>
#include <mutex>
#include <optional>
#include <string>
#include "WorkspaceExtensionIconsCache.h"
#include <Utility/UTI.h>
#include <Base/UnorderedUtil.h>

namespace nc::vfsicon {

class WorkspaceExtensionIconsCacheImpl : public WorkspaceExtensionIconsCache
{
public:
    WorkspaceExtensionIconsCacheImpl(const nc::utility::UTIDB &_uti_db);
    ~WorkspaceExtensionIconsCacheImpl() override;

    NSImage *CachedIconForExtension(const std::string &_extension) const override;
    NSImage *CachedIconForExtension(const std::string &_extension, int _icon_px_size) const override;
    NSImage *IconForExtension(const std::string &_extension) override;
    NSImage *IconForExtension(const std::string &_extension, int _icon_px_size) override;

    NSImage *GenericFileIcon() const override;
    NSImage *GenericFileIcon(int _icon_px_size) const override;
    NSImage *GenericFolderIcon() const override;
    NSImage *GenericFolderIcon(int _icon_px_size) const override;

    // Pre-materializes generic folder/file icon bitmaps off the main thread so first-frame
    // panel rendering avoids synchronous IconServices XPC and main-thread resampling.
    void PrewarmGenericIconsAsync();

private:
    static constexpr size_t kSizeBuckets = 3;

    struct ExtensionEntry {
        std::array<std::optional<NSImage *>, kSizeBuckets> icons;
    };

    struct GenericIconsState;

    using IconsStorage =
        ankerl::unordered_dense::map<std::string, ExtensionEntry, UnorderedStringHashEqual, UnorderedStringHashEqual>;

    NSImage *Find_Locked(const std::string &_extension, size_t _bucket) const;
    void Commit_Locked(const std::string &_extension, size_t _bucket, NSImage *_image);

    IconsStorage m_Icons;
    mutable std::mutex m_Lock;
    std::shared_ptr<GenericIconsState> m_GenericState;
    const nc::utility::UTIDB &m_UTIDB;
};

} // namespace nc::vfsicon
