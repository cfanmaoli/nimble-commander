// Copyright (C) 2013-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "QuickLookVFSBridge.h"
#include <AppKit/AppKit.h>
#include <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#include <Utility/StringExtras.h>
#include <VFS/VFS.h>
#include <Viewer/PreviewModeView.h>
#include <ankerl/unordered_dense.h>
#include <mutex>
#include <shared_mutex>

namespace nc::panel {

QuickLookVFSBridge::QuickLookVFSBridge(nc::utility::TemporaryFileStorage &_storage,
                                       uint64_t _max_size,
                                       uint64_t _max_cached_bytes,
                                       size_t _max_cached_items)
    : m_Cache(std::make_shared<nc::viewer::VFSPreviewCache>(_storage, _max_size, _max_cached_bytes, _max_cached_items))
{
}

QuickLookVFSBridge::~QuickLookVFSBridge() = default;

void QuickLookVFSBridge::Purge() noexcept
{
    m_Cache->Purge();
}

void QuickLookVFSBridge::PinPath(const std::filesystem::path &_local_path) noexcept
{
    m_Cache->PinPath(_local_path);
}

void QuickLookVFSBridge::UnpinPath(const std::filesystem::path &_local_path) noexcept
{
    m_Cache->UnpinPath(_local_path);
}

const std::shared_ptr<nc::viewer::VFSPreviewCache> &QuickLookVFSBridge::SharedCache() const noexcept
{
    return m_Cache;
}

size_t QuickLookVFSBridge::CachedItemsCount() const noexcept
{
    return m_Cache->CachedItemsCount();
}

uint64_t QuickLookVFSBridge::CachedBytes() const noexcept
{
    return m_Cache->CachedBytes();
}

NSURL *
QuickLookVFSBridge::FetchItem(const std::string &_path, VFSHost &_host, const std::function<bool()> &_cancel_checker)
{
    const auto copied_path = m_Cache->FetchItem(_path, _host, _cancel_checker);
    if( !copied_path )
        return nil;

    NSString *const ns_copied_path = [NSString stringWithUTF8StdString:*copied_path];
    if( !ns_copied_path )
        return nil;

    return [NSURL fileURLWithPath:ns_copied_path];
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
    return nc::viewer::IsPathUnderMount(_path, _mount);
}

namespace {

struct TransparentStringHash {
    using is_transparent = void;
    using is_avalanching = void;
    [[nodiscard]] uint64_t operator()(std::string_view _sv) const noexcept
    {
        return ankerl::unordered_dense::hash<std::string_view>{}(_sv);
    }
};

struct TransparentStringEq {
    using is_transparent = void;
    [[nodiscard]] bool operator()(std::string_view _lhs, std::string_view _rhs) const noexcept { return _lhs == _rhs; }
};

bool IsPackageExtensionSlow(std::string_view _ext)
{
    @autoreleasepool {
        NSString *const ext = [[NSString alloc] initWithBytes:_ext.data()
                                                       length:_ext.size()
                                                     encoding:NSUTF8StringEncoding];
        if( ext == nil || ext.length == 0 )
            return false;
        UTType *const pkg_type = [UTType typeWithFilenameExtension:ext conformingToType:UTTypePackage];
        if( pkg_type != nil && !pkg_type.isDynamic )
            return true;
        UTType *const bundle_type = [UTType typeWithFilenameExtension:ext conformingToType:UTTypeBundle];
        return bundle_type != nil && !bundle_type.isDynamic;
    }
}

struct ExtensionPackageCache {
    static constexpr size_t kMaxEntries = 4096;
    std::shared_mutex mutex;
    ankerl::unordered_dense::map<std::string, bool, TransparentStringHash, TransparentStringEq> entries;
};

} // namespace

bool QuickLookVFSBridge::IsDirectoryPackage(const VFSListingItem &_item) noexcept
{
    if( !_item || !_item.IsDir() || _item.IsDotDot() )
        return false;
    if( !_item.HasExtension() )
        return false;
    const std::string_view ext = _item.Extension();
    if( ext.empty() )
        return false;
    try {
        constexpr size_t kMaxCachedExtLen = 64;
        if( ext.size() > kMaxCachedExtLen )
            return IsPackageExtensionSlow(ext);

        char lower_buf[kMaxCachedExtLen];
        for( size_t i = 0; i != ext.size(); ++i ) {
            const char c = ext[i];
            lower_buf[i] = (c >= 'A' && c <= 'Z') ? static_cast<char>(c + ('a' - 'A')) : c;
        }
        const std::string_view key{lower_buf, ext.size()};

        [[clang::no_destroy]] static ExtensionPackageCache cache;

        {
            const std::shared_lock lock{cache.mutex};
            if( const auto it = cache.entries.find(key); it != cache.entries.end() )
                return it->second;
        }

        const bool is_pkg = IsPackageExtensionSlow(key);

        {
            const std::unique_lock lock{cache.mutex};
            if( !cache.entries.contains(key) ) {
                if( cache.entries.size() >= ExtensionPackageCache::kMaxEntries )
                    cache.entries.clear();
                cache.entries.emplace(std::string{key}, is_pkg);
            }
        }
        return is_pkg;
    } catch( ... ) {
        return false;
    }
}

} // namespace nc::panel
