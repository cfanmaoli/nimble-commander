// Copyright (C) 2014-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include <VFSIcon/WorkspaceIconsCacheImpl.h>
#include <VFSIcon/Log.h>
#include "IconRasterization.h"
#include <sys/stat.h>
#include <Utility/StringExtras.h>
#include <Utility/ObjCpp.h>
#include <Base/algo.h>

namespace nc::vfsicon {

WorkspaceIconsCacheImpl::WorkspaceIconsCacheImpl(FileStateReader &_file_state_reader, IconBuilder &_icon_builder)
    : m_FileStateReader(_file_state_reader), m_IconBuilder(_icon_builder)
{
}

WorkspaceIconsCacheImpl::~WorkspaceIconsCacheImpl() = default;

NSImage *WorkspaceIconsCacheImpl::PickBestImageLocked(const Info &_info, size_t _bucket) noexcept
{
    if( _info.images[_bucket] != nil )
        return _info.images[_bucket];
    // Fall back to the nearest already-materialized bucket (preferring larger over smaller to avoid blur)
    // while the requested bucket is produced asynchronously.
    for( size_t i = _bucket + 1; i < m_SizeBuckets; ++i )
        if( _info.images[i] != nil )
            return _info.images[i];
    for( size_t i = _bucket; i > 0; --i )
        if( _info.images[i - 1] != nil )
            return _info.images[i - 1];
    return nil;
}

bool WorkspaceIconsCacheImpl::IsSameFileState(const Info &_info, const FileStateHint &_hint) noexcept
{
    if( _info.mtime != _hint.mtime || _info.mode != _hint.mode || _info.flags != _hint.flags )
        return false;
    // Ignore st_size on directories so listing hints (size 0) and stat() (on-disk directory block size)
    // agree across List/Brief and Gallery buckets without cache thrashing.
    if( S_ISDIR(_hint.mode) )
        return true;
    return _info.file_size == _hint.size;
}

NSImage *WorkspaceIconsCacheImpl::IconIfHas(const std::string &_file_path)
{
    return IconIfHas(_file_path, detail::IconBucketPixelSize(0));
}

NSImage *WorkspaceIconsCacheImpl::IconIfHas(const std::string &_file_path, int _icon_px_size)
{
    Log::Trace("IconIfHas() called for '{}', px={}", _file_path, _icon_px_size);
    const size_t bucket = detail::IconSizeBucketIndex(_icon_px_size);
    const auto lock = std::lock_guard{m_ItemsLock};
    if( auto *const found = m_Items.find(_file_path) ) { // single O(1) lookup
        const auto &info = *found;
        assert(info != nullptr);
        NSImage *const img = PickBestImageLocked(*info, bucket);
        Log::Trace("found, image={}", objc_bridge_cast<void>(img));
        return img;
    }
    Log::Trace("wasn't found");
    return nil;
}

NSImage *WorkspaceIconsCacheImpl::ProduceIcon(const std::string &_file_path)
{
    return ProduceIcon(_file_path, detail::IconBucketPixelSize(0), std::nullopt);
}

NSImage *WorkspaceIconsCacheImpl::ProduceIcon(const std::string &_file_path, int _icon_px_size)
{
    return ProduceIcon(_file_path, _icon_px_size, std::nullopt);
}

NSImage *WorkspaceIconsCacheImpl::ProduceIcon(const std::string &_file_path,
                                              int _icon_px_size,
                                              const std::optional<FileStateHint> &_hint)
{
    Log::Trace("ProduceIcon() called for '{}', px={}", _file_path, _icon_px_size);
    const size_t bucket = detail::IconSizeBucketIndex(_icon_px_size);
    const uint8_t bucket_bit = static_cast<uint8_t>(1u << bucket);
    auto lock = std::unique_lock{m_ItemsLock};
    if( auto *const found = m_Items.find(_file_path) ) { // single O(1) lookup
        const auto info = *found;                        // acquiring a copy of intrusive_ptr **by*value**!
        assert(info != nullptr);
        if( _hint.has_value() && (info->built_mask & bucket_bit) != 0 && IsSameFileState(*info, *_hint) ) {
            NSImage *const img = PickBestImageLocked(*info, bucket);
            Log::Trace("fresh hint hit, image={}", objc_bridge_cast<void>(img));
            return img;
        }
        lock.unlock();
        UpdateIfNeeded(_file_path, *info, bucket, _hint);
        const auto read_lock = std::lock_guard{m_ItemsLock};
        NSImage *const img = PickBestImageLocked(*info, bucket);
        Log::Trace("found, image={}", objc_bridge_cast<void>(img));
        return img;
    }
    else {
        // insert dummy info into the structure, so no one else can try producing it
        // concurrently - prohibit wasting of resources
        Log::Trace("wasn't found");
        const auto info = base::intrusive_ptr{new Info};
        info->is_in_work.test_and_set();
        m_Items.insert(_file_path, info); // O(1)
        lock.unlock();
        ProduceNew(_file_path, *info, bucket, _hint);
        const auto read_lock = std::lock_guard{m_ItemsLock};
        return PickBestImageLocked(*info, bucket);
    }
}

void WorkspaceIconsCacheImpl::UpdateIfNeeded(const std::string &_file_path,
                                             Info &_info,
                                             size_t _bucket,
                                             const std::optional<FileStateHint> &_hint)
{
    if( !_info.is_in_work.test_and_set() ) {
        const auto clear_lock = at_scope_end([&] { _info.is_in_work.clear(); });
        // we're first to take control of this item

        const auto file_state_hint = _hint.has_value() ? _hint : m_FileStateReader.ReadState(_file_path);
        if( !file_state_hint.has_value() )
            return; // can't proceed without recent information about the file.

        const uint8_t bucket_bit = static_cast<uint8_t>(1u << _bucket);
        bool file_unchanged = false;
        {
            const auto check_lock = std::lock_guard{m_ItemsLock};
            file_unchanged = IsSameFileState(_info, *file_state_hint);
            if( file_unchanged && (_info.built_mask & bucket_bit) != 0 ) {
                return; // requested bucket is up-to-date => nothing to do
            }
        }

        Log::Trace("not up-to-date or missing bucket {}, updating: '{}'", _bucket, _file_path);

        const int bucket_px = detail::IconBucketPixelSize(_bucket);
        NSImage *const new_image = m_IconBuilder.Build(_file_path, bucket_px);
        const auto write_lock = std::lock_guard{m_ItemsLock};
        if( !file_unchanged ) {
            _info.file_size = file_state_hint->size;
            _info.mtime = file_state_hint->mtime;
            _info.mode = file_state_hint->mode;
            _info.flags = file_state_hint->flags;
            _info.built_mask = bucket_bit;
            if( new_image != nil ) {
                _info.images.fill(nil);
                _info.images[_bucket] = new_image;
            }
            else {
                // Keep the previous icon if rebuilding failed for the changed file.
                Log::Warn("failed to build at icon for '{}'", _file_path);
            }
        }
        else {
            _info.built_mask |= bucket_bit;
            if( new_image != nil )
                _info.images[_bucket] = new_image;
            else
                Log::Warn("failed to build at icon for '{}'", _file_path);
        }
    }
    else {
        // the item is currently in updating state, let's use the current image
        Log::Trace("currently already updating, skip: '{}'", _file_path);
    }
}

void WorkspaceIconsCacheImpl::ProduceNew(const std::string &_file_path,
                                         Info &_info,
                                         size_t _bucket,
                                         const std::optional<FileStateHint> &_hint)
{
    assert(_info.is_in_work.test_and_set() == true); // _info should be locked initially
    const auto clear_lock = at_scope_end([&] { _info.is_in_work.clear(); });

    // file must exist and be accessible
    const auto file_state_hint = _hint.has_value() ? _hint : m_FileStateReader.ReadState(_file_path);
    if( !file_state_hint.has_value() ) {
        Log::Warn("failed to get a file state hint for '{}'", _file_path);
        return;
    }

    const int bucket_px = detail::IconBucketPixelSize(_bucket);
    NSImage *const built = m_IconBuilder.Build(_file_path, bucket_px); // img may be nil - it's ok
    {
        const auto write_lock = std::lock_guard{m_ItemsLock};
        _info.file_size = file_state_hint->size;
        _info.mtime = file_state_hint->mtime;
        _info.mode = file_state_hint->mode;
        _info.flags = file_state_hint->flags;
        _info.images[_bucket] = built;
        _info.built_mask = static_cast<uint8_t>(1u << _bucket);
    }

    if( built == nil ) {
        Log::Warn("failed to build at icon for '{}'", _file_path);
    }
}

namespace detail {

[[clang::no_destroy]] WorkspaceIconsCacheImplBase::FileStateReaderImpl
    WorkspaceIconsCacheImplBase::FileStateReaderImpl::instance;

std::optional<WorkspaceIconsCacheImplBase::FileStateHint>
WorkspaceIconsCacheImplBase::FileStateReaderImpl::ReadState(const std::string &_file_path)
{
    struct stat st;
    if( stat(_file_path.c_str(), &st) != 0 )
        return std::nullopt; // for some reason the file is not accessible - can't do anything

    FileStateHint hint;
    hint.size = static_cast<uint64_t>(st.st_size);
    hint.mtime = static_cast<uint64_t>(st.st_mtime);
    hint.mode = st.st_mode;
    hint.flags = st.st_flags;
    return hint;
}

[[clang::no_destroy]] WorkspaceIconsCacheImplBase::IconBuilderImpl
    WorkspaceIconsCacheImplBase::IconBuilderImpl::instance;

NSImage *WorkspaceIconsCacheImplBase::IconBuilderImpl::Build(const std::string &_file_path)
{
    return Build(_file_path, detail::IconBucketPixelSize(0));
}

NSImage *WorkspaceIconsCacheImplBase::IconBuilderImpl::Build(const std::string &_file_path, int _px_size)
{
    @autoreleasepool {
        static const auto workspace = NSWorkspace.sharedWorkspace;
        NSString *const ns_path = [NSString stringWithUTF8StdString:_file_path];
        if( ns_path == nil )
            return nil;
        NSImage *const image = [workspace iconForFile:ns_path];
        if( image == nil )
            return nil;
        const int target_px = detail::IconBucketPixelSize(detail::IconSizeBucketIndex(_px_size));
        return detail::RasterizeIconForPixelSize(image, target_px);
    }
}

} // namespace detail

} // namespace nc::vfsicon
