// Copyright (C) 2017-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include <VFSIcon/WorkspaceExtensionIconsCacheImpl.h>
#include <VFSIcon/Log.h>
#include "IconRasterization.h"
#include <Base/dispatch_cpp.h>
#include <Cocoa/Cocoa.h>
#include <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#include <Utility/StringExtras.h>
#include <Utility/ObjCpp.h>

namespace nc::vfsicon {

namespace {

constexpr size_t g_MaxExtensionIconsCacheSize = 4096;

std::string_view LowercaseExtToBuffer(std::string_view _str, char (&_stack_buf)[64], std::string &_heap_buf)
{
    char *dst = _stack_buf;
    if( _str.size() > sizeof(_stack_buf) ) {
        _heap_buf.resize(_str.size());
        dst = _heap_buf.data();
    }
    for( size_t i = 0; i != _str.size(); ++i ) {
        const char c = _str[i];
        dst[i] = (c >= 'A' && c <= 'Z') ? static_cast<char>(c + ('a' - 'A')) : c;
    }
    return std::string_view{dst, _str.size()};
}

} // namespace

struct WorkspaceExtensionIconsCacheImpl::GenericIconsState {
    std::mutex lock;
    std::array<NSImage *, kSizeBuckets> folder = {nil, nil, nil};
    std::array<NSImage *, kSizeBuckets> file = {nil, nil, nil};
    NSImage *raw_folder = nil;
    NSImage *raw_file = nil;
    std::once_flag prewarm_once;
};

WorkspaceExtensionIconsCacheImpl::WorkspaceExtensionIconsCacheImpl(const nc::utility::UTIDB &_uti_db)
    : m_GenericState(std::make_shared<GenericIconsState>()), m_UTIDB(_uti_db)
{
    m_GenericState->raw_folder = [NSImage imageNamed:NSImageNameFolder];
    m_GenericState->raw_file = [NSWorkspace.sharedWorkspace iconForContentType:UTTypeData];
}

WorkspaceExtensionIconsCacheImpl::~WorkspaceExtensionIconsCacheImpl() = default;

void WorkspaceExtensionIconsCacheImpl::PrewarmGenericIconsAsync()
{
    const auto state = m_GenericState;
    std::call_once(state->prewarm_once, [state] {
        dispatch_to_default([state] {
            @autoreleasepool {
                NSImage *const raw_folder = state->raw_folder;
                NSImage *const raw_file = state->raw_file;
                // Materialize small (32px) first so List/Brief frame-1 rendering hits a ready bitmap
                // immediately, then populate medium (64px) and large (256px) buckets.
                for( size_t bucket = 0; bucket < kSizeBuckets; ++bucket ) {
                    const int px = detail::IconBucketPixelSize(bucket);
                    NSImage *const folder_img = detail::RasterizeIconForPixelSize(raw_folder, px);
                    NSImage *const file_img = detail::RasterizeIconForPixelSize(raw_file, px);
                    const auto lock = std::lock_guard{state->lock};
                    if( folder_img != nil )
                        state->folder[bucket] = folder_img;
                    if( file_img != nil )
                        state->file[bucket] = file_img;
                }
            }
        });
    });
}

NSImage *WorkspaceExtensionIconsCacheImpl::CachedIconForExtension(std::string_view _extension) const
{
    return CachedIconForExtension(_extension, detail::IconBucketPixelSize(0));
}

NSImage *WorkspaceExtensionIconsCacheImpl::CachedIconForExtension(std::string_view _extension, int _icon_px_size) const
{
    return Find_Locked(_extension, detail::IconSizeBucketIndex(_icon_px_size), false);
}

NSImage *WorkspaceExtensionIconsCacheImpl::ExactCachedIconForExtension(std::string_view _extension,
                                                                       int _icon_px_size) const
{
    return Find_Locked(_extension, detail::IconSizeBucketIndex(_icon_px_size), true);
}

NSImage *
WorkspaceExtensionIconsCacheImpl::Find_Locked(std::string_view _extension, size_t _bucket, bool _exact_only) const
{
    if( _extension.empty() )
        return nil;

    char stack_buf[64];
    std::string heap_buf;
    const std::string_view key = LowercaseExtToBuffer(_extension, stack_buf, heap_buf);
    const auto lock = std::lock_guard{m_Lock};
    if( const auto i = m_Icons.find(key); i != end(m_Icons) ) {
        if( i->second.icons[_bucket].has_value() )
            return *i->second.icons[_bucket];
        if( _exact_only )
            return nil;
        for( size_t b = _bucket + 1; b < kSizeBuckets; ++b )
            if( i->second.icons[b].has_value() && *i->second.icons[b] != nil )
                return *i->second.icons[b];
        for( size_t b = _bucket; b > 0; --b )
            if( i->second.icons[b - 1].has_value() && *i->second.icons[b - 1] != nil )
                return *i->second.icons[b - 1];
    }
    return nil;
}

void WorkspaceExtensionIconsCacheImpl::Commit_Locked(std::string_view _lowercase_key, size_t _bucket, NSImage *_image)
{
    const auto lock = std::lock_guard{m_Lock};
    if( const auto it = m_Icons.find(_lowercase_key); it != m_Icons.end() ) {
        it->second.icons[_bucket] = _image;
        return;
    }
    if( m_Icons.size() >= g_MaxExtensionIconsCacheSize )
        m_Icons.clear();
    m_Icons[std::string{_lowercase_key}].icons[_bucket] = _image;
}

NSImage *WorkspaceExtensionIconsCacheImpl::IconForExtension(std::string_view _extension)
{
    return IconForExtension(_extension, detail::IconBucketPixelSize(0));
}

NSImage *WorkspaceExtensionIconsCacheImpl::IconForExtension(std::string_view _extension, int _icon_px_size)
{
    Log::Trace("IconForExtension() called for '{}', px={}", _extension, _icon_px_size);

    if( _extension.empty() )
        return nil;

    const size_t bucket = detail::IconSizeBucketIndex(_icon_px_size);
    char stack_buf[64];
    std::string heap_buf;
    const std::string_view key = LowercaseExtToBuffer(_extension, stack_buf, heap_buf);
    {
        const auto lock = std::lock_guard{m_Lock};
        if( const auto i = m_Icons.find(key); i != m_Icons.end() && i->second.icons[bucket].has_value() ) {
            Log::Trace("IconForExtension() found a cached icon for '{}' (bucket={})", key, bucket);
            return *i->second.icons[bucket];
        }
    }

    const auto uti = m_UTIDB.UTIForExtension(key);
    Log::Info("IconForExtension() uti for '{}' is '{}'", key, uti);
    if( !uti.empty() && !m_UTIDB.IsDynamicUTI(uti) ) {
        Log::Info("IconForExtension() getting an icon for filetype: '{}'", key);
        Log::Debug("IconForExtension() polling [NSWorkspace iconForContentType:'{}']", uti);
        @autoreleasepool {
            NSString *const uti_ns = [NSString stringWithUTF8StdString:uti];
            UTType *const uttype = uti_ns != nil ? [UTType typeWithIdentifier:uti_ns] : nil;
            if( uttype != nil ) {
                NSImage *const raw = [NSWorkspace.sharedWorkspace iconForContentType:uttype];
                NSImage *const materialized =
                    detail::RasterizeIconForPixelSize(raw, detail::IconBucketPixelSize(bucket));
                Commit_Locked(key, bucket, materialized);
                return materialized;
            }
        }
        Log::Info("IconForExtension() '{}' resolved to nil UTType, placing nil", key);
        Commit_Locked(key, bucket, nil);
        return nil;
    }
    else {
        Log::Info("IconForExtension() '{}' has empty or dynamic uti, placing nil", key);
        Commit_Locked(key, bucket, nil);
        return nil;
    }
}

NSImage *WorkspaceExtensionIconsCacheImpl::GenericFileIcon() const
{
    return GenericFileIcon(detail::IconBucketPixelSize(0));
}

NSImage *WorkspaceExtensionIconsCacheImpl::GenericFileIcon(int _icon_px_size) const
{
    Log::Trace("GenericFileIcon() called, px={}", _icon_px_size);
    const size_t bucket = detail::IconSizeBucketIndex(_icon_px_size);
    const auto lock = std::lock_guard{m_GenericState->lock};
    if( m_GenericState->file[bucket] != nil )
        return m_GenericState->file[bucket];
    return m_GenericState->raw_file;
}

NSImage *WorkspaceExtensionIconsCacheImpl::GenericFolderIcon() const
{
    return GenericFolderIcon(detail::IconBucketPixelSize(0));
}

NSImage *WorkspaceExtensionIconsCacheImpl::GenericFolderIcon(int _icon_px_size) const
{
    Log::Trace("GenericFolderIcon() called, px={}", _icon_px_size);
    const size_t bucket = detail::IconSizeBucketIndex(_icon_px_size);
    const auto lock = std::lock_guard{m_GenericState->lock};
    if( m_GenericState->folder[bucket] != nil )
        return m_GenericState->folder[bucket];
    return m_GenericState->raw_folder;
}

} // namespace nc::vfsicon
