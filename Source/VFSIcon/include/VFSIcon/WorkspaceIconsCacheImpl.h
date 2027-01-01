// Copyright (C) 2014-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once

#include <array>
#include <cstdint>
#include <mutex>
#include <optional>
#include "WorkspaceIconsCache.h"
#include <Base/LRUCache.h>
#include <Base/intrusive_ptr.h>
#include <Cocoa/Cocoa.h>

namespace nc::vfsicon {

namespace detail {

struct WorkspaceIconsCacheImplBase {
    using FileStateHint = WorkspaceIconsCache::FileStateHint;
    struct FileStateReader {
        virtual ~FileStateReader() = default;
        virtual std::optional<FileStateHint> ReadState(const std::string &_file_path) = 0;
    };
    struct FileStateReaderImpl final : FileStateReader {
        std::optional<FileStateHint> ReadState(const std::string &_file_path) override;
        static FileStateReaderImpl instance;
    };
    struct IconBuilder {
        virtual ~IconBuilder() = default;
        virtual NSImage *Build(const std::string &_file_path) = 0;
        virtual NSImage *Build(const std::string &_file_path, [[maybe_unused]] int _px_size)
        {
            return Build(_file_path);
        }
    };
    struct IconBuilderImpl final : IconBuilder {
        NSImage *Build(const std::string &_file_path) override;
        NSImage *Build(const std::string &_file_path, int _px_size) override;
        static IconBuilderImpl instance;
    };
};

} // namespace detail

class WorkspaceIconsCacheImpl final : public WorkspaceIconsCache, public detail::WorkspaceIconsCacheImplBase
{
public:
    WorkspaceIconsCacheImpl(FileStateReader &_file_state_reader = FileStateReaderImpl::instance,
                            IconBuilder &_icon_builder = IconBuilderImpl::instance);
    ~WorkspaceIconsCacheImpl() override;

    NSImage *IconIfHas(const std::string &_file_path) override;
    NSImage *IconIfHas(const std::string &_file_path, int _icon_px_size) override;

    NSImage *ProduceIcon(const std::string &_file_path) override;
    NSImage *ProduceIcon(const std::string &_file_path, int _icon_px_size) override;
    NSImage *
    ProduceIcon(const std::string &_file_path, int _icon_px_size, const std::optional<FileStateHint> &_hint) override;

    static int CacheMaxSize() noexcept { return m_CacheSize; }

private:
    static constexpr size_t m_CacheSize = 4096;
    static constexpr size_t m_SizeBuckets = 3;

    struct Info : base::intrusive_ref_counter<Info> {
        uint64_t file_size = 0;
        uint64_t mtime = 0;
        mode_t mode = 0;
        uint32_t flags = 0;
        // Per-bucket materialized icons (32px, 64px, 256px). Entries may be nil when Workspace
        // cannot produce an icon; built_mask records which buckets were produced for current state.
        std::array<NSImage *, m_SizeBuckets> images = {nil, nil, nil};
        uint8_t built_mask = 0;
        std::atomic_flag is_in_work = {false}; // item is currently updating its image
    };

    using Container = base::LRUCache<std::string, base::intrusive_ptr<Info>, m_CacheSize>;

    static NSImage *PickBestImageLocked(const Info &_info, size_t _bucket) noexcept;
    static bool IsSameFileState(const Info &_info, const FileStateHint &_hint) noexcept;

    void UpdateIfNeeded(const std::string &_file_path,
                        Info &_info,
                        size_t _bucket,
                        const std::optional<FileStateHint> &_hint);
    void
    ProduceNew(const std::string &_file_path, Info &_info, size_t _bucket, const std::optional<FileStateHint> &_hint);

    Container m_Items;
    std::mutex m_ItemsLock;
    FileStateReader &m_FileStateReader;
    IconBuilder &m_IconBuilder;
};

} // namespace nc::vfsicon
