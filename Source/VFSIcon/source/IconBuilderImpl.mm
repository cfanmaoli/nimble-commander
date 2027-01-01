// Copyright (C) 2018-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include <VFSIcon/IconBuilderImpl.h>
#include "DirectImageThumbnail.h"
#include <algorithm>
#include <ImageIO/ImageIO.h>
#include <cctype>
#include <optional>
#include <string_view>
#include <sys/stat.h>
#include <sys/xattr.h>
#include <VFSIcon/Log.h>
#include <Utility/ObjCpp.h>

namespace nc::vfsicon {

static NSImage *ProduceImageThumbnailDirectly(const std::string &_path, int _px_size);

static std::optional<WorkspaceIconsCache::FileStateHint> MakeWorkspaceFileStateHint(const VFSListingItem &_item)
{
    // Symlinks need stat() to resolve their target cleanly instead of comparing link metadata.
    if( _item.IsSymlink() || !_item.HasMTime() || !_item.HasUnixFlags() )
        return std::nullopt;
    if( _item.IsReg() && !_item.HasSize() )
        return std::nullopt;
    WorkspaceIconsCache::FileStateHint hint;
    hint.size = (_item.IsDir() || !_item.HasSize()) ? 0 : _item.Size();
    hint.mtime = static_cast<uint64_t>(_item.MTime());
    hint.mode = _item.UnixMode();
    hint.flags = _item.UnixFlags();
    return hint;
}

static std::optional<QLThumbnailsCache::FileStateHint> MakeQLFileStateHint(const VFSListingItem &_item)
{
    // Symlinks need target stat() inside QLThumbnailsCacheImpl so target edits invalidate cached
    // thumbnails and broken symlinks fail fast instead of dispatching doomed QuickLook XPC work.
    if( _item.IsSymlink() || !_item.HasSize() || !_item.HasMTime() || !_item.HasUnixFlags() )
        return std::nullopt;
    QLThumbnailsCache::FileStateHint hint;
    hint.size = _item.Size();
    hint.mtime = static_cast<uint64_t>(_item.MTime());
    hint.flags = _item.UnixFlags();
    return hint;
}

IconBuilderImpl::IconBuilderImpl(const std::shared_ptr<QLThumbnailsCache> &_ql_cache,
                                 const std::shared_ptr<WorkspaceIconsCache> &_workspace_icons_cache,
                                 const std::shared_ptr<WorkspaceExtensionIconsCache> &_extension_icons_cache,
                                 const std::shared_ptr<QLVFSThumbnailsCache> &_vfs_thumbnails_cache,
                                 const std::shared_ptr<VFSBundleIconsCache> &_vfs_bundle_icons_cache,
                                 const std::shared_ptr<ExtensionsWhitelist> &_extensions_whitelist,
                                 long _max_filesize_for_thumbnails_on_native_fs,
                                 long _max_filesize_for_thumbnails_on_vfs)
    : m_QLThumbnailsCache(_ql_cache), m_WorkspaceIconsCache(_workspace_icons_cache),
      m_ExtensionIconsCache(_extension_icons_cache), m_VFSThumbnailsCache(_vfs_thumbnails_cache),
      m_VFSBundleIconsCache(_vfs_bundle_icons_cache), m_ExtensionsWhitelist(_extensions_whitelist),
      m_MaxFilesizeForThumbnailsOnNativeFS(_max_filesize_for_thumbnails_on_native_fs),
      m_MaxFilesizeForThumbnailsOnVFS(_max_filesize_for_thumbnails_on_vfs)
{
}

IconBuilderImpl::~IconBuilderImpl() = default;

bool IconBuilderImpl::CanUseExtensionIconDirectlyOnNativeFS(const VFSListingItem &_item) const
{
    // Ordinary non-symlink regular files with a file extension and no locked/hidden flags never
    // need bundle/symlink/badge resolution; unless they carry a FinderInfo custom/alias icon xattr,
    // their UTType extension icon is the exact final icon.
    return _item.IsReg() && !_item.IsDir() && !_item.IsSymlink() && _item.HasExtension() &&
           (_item.UnixFlags() & (UF_IMMUTABLE | SF_IMMUTABLE | UF_HIDDEN)) == 0 &&
           !ShouldTryProducingQLThumbnailOnNativeFS(_item);
}

IconBuilder::LookupResult IconBuilderImpl::LookupExistingIcon(const VFSListingItem &_item, int _icon_px_size)
{
    if( !_item || _icon_px_size <= 0 ) {
        Log::Warn("LookupExistingIcon(): invalid lookup request");
        return {};
    }

    Log::Trace("LookupExistingIcon(): looking up at '{}' for '{}', vfs: '{}'",
               _item.Directory(),
               _item.Filename(),
               _item.Host()->JunctionPath());

    LookupResult result;

    if( _item.Host()->IsNativeFS() ) {
        const bool try_ql = ShouldTryProducingQLThumbnailOnNativeFS(_item);
        if( !try_ql && _item.HasNoXAttrs() && _item.IsReg() && !_item.IsDir() && !_item.IsSymlink() &&
            _item.HasExtension() && (_item.UnixFlags() & (UF_IMMUTABLE | SF_IMMUTABLE | UF_HIDDEN)) == 0 ) {
            // Fast path: kernel confirmed EF_NO_XATTRS (so no custom FinderIcon / Finder alias xattr
            // can exist), not a QL candidate, and exact pixel-size bucket is already cached.
            // Avoids _item.Path() allocation, QLThumbnailsCache lock, WorkspaceIconsCache lock,
            // and background ScheduleIconProduction + getxattr altogether.
            if( NSImage *const exact_ext_icon =
                    m_ExtensionIconsCache->ExactCachedIconForExtension(_item.Extension(), _icon_px_size) ) {
                result.filetype = exact_ext_icon;
                result.is_final = true;
                return result;
            }
        }

        const auto path = _item.Path();
        if( try_ql ) {
            result.thumbnail = m_QLThumbnailsCache->ThumbnailIfHas(path, _icon_px_size);
            if( result.thumbnail ) {
                Log::Debug("got a thumbnail for '{}'", path);
                return result;
            }
        }

        result.filetype = m_WorkspaceIconsCache->IconIfHas(path, _icon_px_size);
        if( result.filetype ) {
            Log::Debug("got a workspace icon for '{}'", path);
            return result;
        }
    }
    else {
        if( _item.Host()->ShouldProduceThumbnails() ) {
            if( ShouldTryProducingBundleIconOnVFS(_item) ) {
                result.thumbnail = m_VFSBundleIconsCache->IconIfHas(_item.Path(), *_item.Host());
                if( result.thumbnail )
                    return result;
            }
            result.thumbnail = m_VFSThumbnailsCache->ThumbnailIfHas(_item.Path(), *_item.Host(), _icon_px_size);
            if( result.thumbnail )
                return result;
        }
    }

    if( _item.HasExtension() ) {
        result.filetype = m_ExtensionIconsCache->CachedIconForExtension(_item.Extension(), _icon_px_size);
        if( result.filetype ) {
            Log::Debug("got a cached filetype icon for '{}'", _item.Filename());
            return result;
        }
    }

    Log::Debug("have only a generic icon for '{}'", _item.Filename());
    result.generic = GetGenericIcon(_item, _icon_px_size);
    return result;
}

void IconBuilderImpl::BuildRealIconAsync(const VFSListingItem &_item,
                                         int _icon_px_size,
                                         BuildCallback _callback,
                                         const CancelChecker &_cancel_checker)
{
    if( !_callback )
        return;
    if( !_item || _icon_px_size <= 0 ) {
        _callback({});
        return;
    }
    if( _cancel_checker && _cancel_checker() ) {
        _callback({});
        return;
    }

    if( _item.Host()->IsNativeFS() ) {
        if( !ShouldTryProducingQLThumbnailOnNativeFS(_item) ) {
            // Fast path for ordinary regular files with a known non-dynamic UTType extension and no
            // custom Finder icon xattr: reuse the extension UTType icon directly instead of paying a
            // per-file [NSWorkspace iconForFile:] LaunchServices IPC on every entry in huge folders.
            if( CanUseExtensionIconDirectlyOnNativeFS(_item) ) {
                if( NSImage *const ext_icon =
                        m_ExtensionIconsCache->IconForExtension(_item.Extension(), _icon_px_size) ) {
                    if( _item.HasNoXAttrs() ) {
                        BuildResult result;
                        result.filetype = ext_icon;
                        _callback(result);
                        return;
                    }
                    const auto path = _item.Path();
                    uint8_t finder_info[32] = {};
                    const ssize_t xlen = ::getxattr(
                        path.c_str(), "com.apple.FinderInfo", finder_info, sizeof(finder_info), 0, XATTR_NOFOLLOW);
                    // FinderInfo byte 8: 0x04 is kHasCustomIcon, 0x80 is kIsAlias (big-endian at bytes 8..9).
                    const bool has_custom_or_alias_icon = (xlen >= 10) && ((finder_info[8] & 0x84u) != 0);
                    if( !has_custom_or_alias_icon ) {
                        BuildResult result;
                        result.filetype = ext_icon;
                        _callback(result);
                        return;
                    }
                    BuildResult result;
                    result.filetype =
                        m_WorkspaceIconsCache->ProduceIcon(path, _icon_px_size, MakeWorkspaceFileStateHint(_item));
                    _callback(result);
                    return;
                }
            }
            const auto path = _item.Path();
            BuildResult result;
            result.filetype =
                m_WorkspaceIconsCache->ProduceIcon(path, _icon_px_size, MakeWorkspaceFileStateHint(_item));
            _callback(result);
            return;
        }

        const auto path = _item.Path();
        const auto ql_hint = MakeQLFileStateHint(_item);
        if( ql_hint.has_value() && ql_hint->size <= 64ull * 1024 * 1024 &&
            detail::IsDirectImageExtension(_item.Extension()) ) {
            if( NSImage *const cached = m_QLThumbnailsCache->ThumbnailIfFresh(path, _icon_px_size, *ql_hint) ) {
                BuildResult result;
                result.thumbnail = cached;
                _callback(result);
                return;
            }
            if( NSImage *const image = ProduceImageThumbnailDirectly(path, _icon_px_size) ) {
                m_QLThumbnailsCache->StoreThumbnail(path, _icon_px_size, *ql_hint, image);
                BuildResult result;
                result.thumbnail = image;
                _callback(result);
                return;
            }
        }

        const auto ws_hint = MakeWorkspaceFileStateHint(_item);
        m_QLThumbnailsCache->ProduceThumbnailAsync(
            path,
            _icon_px_size,
            ql_hint,
            [this, path, _icon_px_size, ws_hint, _callback, _cancel_checker](NSImage *thumbnail) {
                if( _cancel_checker && _cancel_checker() ) {
                    _callback({});
                    return;
                }
                if( thumbnail != nil ) {
                    BuildResult result;
                    result.thumbnail = thumbnail;
                    _callback(result);
                    return;
                }
                BuildResult result;
                result.filetype = m_WorkspaceIconsCache->ProduceIcon(path, _icon_px_size, ws_hint);
                _callback(result);
            });
        return;
    }

    const auto path = _item.Path();
    auto resolve_ext_icon = [this, &_item, _icon_px_size]() -> NSImage * {
        return _item.HasExtension() ? m_ExtensionIconsCache->IconForExtension(_item.Extension(), _icon_px_size) : nil;
    };

    if( !_item.Host()->ShouldProduceThumbnails() ) {
        BuildResult result;
        result.filetype = resolve_ext_icon();
        _callback(result);
        return;
    }

    BuildResult result;
    if( ShouldTryProducingBundleIconOnVFS(_item) )
        result.thumbnail = m_VFSBundleIconsCache->ProduceIcon(path, *_item.Host());
    if( result.thumbnail != nil ) {
        _callback(result);
        return;
    }
    if( _cancel_checker && _cancel_checker() ) {
        _callback({});
        return;
    }

    if( !ShouldTryProducingQLThumbnailOnVFS(_item) ) {
        result.filetype = resolve_ext_icon();
        _callback(result);
        return;
    }

    NSImage *const fallback_filetype = resolve_ext_icon();
    m_VFSThumbnailsCache->ProduceThumbnailAsync(
        path, *_item.Host(), _icon_px_size, [fallback_filetype, _callback, _cancel_checker](NSImage *thumbnail) {
            if( _cancel_checker && _cancel_checker() ) {
                _callback({});
                return;
            }
            BuildResult result;
            if( thumbnail != nil )
                result.thumbnail = thumbnail;
            else
                result.filetype = fallback_filetype;
            _callback(result);
        });
}

static NSImage *ProduceImageThumbnailDirectly(const std::string &_path, int _px_size)
{
    NSImage *result = nil;
    @autoreleasepool {
        NSString *const path = [NSString stringWithUTF8String:_path.c_str()];
        if( path == nil )
            return nil;
        NSURL *const url = [NSURL fileURLWithPath:path];
        const CGImageSourceRef source = CGImageSourceCreateWithURL((__bridge CFURLRef)url, nullptr);
        if( source == nullptr )
            return nil;
        result = detail::ProduceThumbnailFromImageSource(source, _px_size);
        CFRelease(source);
    }
    return result;
}

NSImage *IconBuilderImpl::GetGenericIcon(const VFSListingItem &_item, int _icon_px_size) const
{
    return _item.IsDir() ? m_ExtensionIconsCache->GenericFolderIcon(_icon_px_size)
                         : m_ExtensionIconsCache->GenericFileIcon(_icon_px_size);
}

bool IconBuilderImpl::ShouldTryProducingQLThumbnailOnNativeFS(const VFSListingItem &_item) const
{
    return !_item.IsDir() && _item.Size() > 0 && long(_item.Size()) < m_MaxFilesizeForThumbnailsOnNativeFS &&
           _item.HasExtension() && m_ExtensionsWhitelist->AllowExtension(_item.Extension());
}

bool IconBuilderImpl::ShouldTryProducingQLThumbnailOnVFS(const VFSListingItem &_item) const
{
    return !_item.IsDir() && _item.Size() > 0 && long(_item.Size()) < m_MaxFilesizeForThumbnailsOnVFS &&
           _item.HasExtension() && m_ExtensionsWhitelist->AllowExtension(_item.Extension());
}

static bool MightBeBundle(const VFSListingItem &_item)
{
    if( !_item.HasExtension() )
        return false;

    const auto extension = _item.Extension();
    using namespace std::string_view_literals;
    return "app"sv == extension;
}

bool IconBuilderImpl::ShouldTryProducingBundleIconOnVFS(const VFSListingItem &_item)
{
    return MightBeBundle(_item);
}

} // namespace nc::vfsicon
