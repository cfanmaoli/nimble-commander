// Copyright (C) 2017-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include <VFSIcon/WorkspaceExtensionIconsCacheImpl.h>
#include <VFSIcon/Log.h>
#include <Cocoa/Cocoa.h>
#include <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#include <Utility/StringExtras.h>
#include <Utility/ObjCpp.h>

namespace nc::vfsicon {

namespace {

constexpr size_t g_MaxExtensionIconsCacheSize = 4096;

std::string LowercaseAscii(std::string_view _str)
{
    std::string out(_str);
    for( char &c : out ) {
        if( c >= 'A' && c <= 'Z' )
            c = static_cast<char>(c + ('a' - 'A'));
    }
    return out;
}

} // namespace

WorkspaceExtensionIconsCacheImpl::WorkspaceExtensionIconsCacheImpl(const nc::utility::UTIDB &_uti_db) : m_UTIDB(_uti_db)
{
    m_GenericFolderIcon = [NSImage imageNamed:NSImageNameFolder];
    m_GenericFileIcon = [NSWorkspace.sharedWorkspace iconForContentType:UTTypeData];
}

WorkspaceExtensionIconsCacheImpl::~WorkspaceExtensionIconsCacheImpl() = default;

NSImage *WorkspaceExtensionIconsCacheImpl::CachedIconForExtension(const std::string &_extension) const
{
    return Find_Locked(_extension);
}

NSImage *WorkspaceExtensionIconsCacheImpl::Find_Locked(const std::string &_extension) const
{
    if( _extension.empty() )
        return nil;

    const std::string key = LowercaseAscii(_extension);
    const auto lock = std::lock_guard{m_Lock};
    if( const auto i = m_Icons.find(key); i != end(m_Icons) )
        return i->second;
    return nil;
}

void WorkspaceExtensionIconsCacheImpl::Commit_Locked(const std::string &_extension, NSImage *_image)
{
    const std::string key = LowercaseAscii(_extension);
    const auto lock = std::lock_guard{m_Lock};
    if( m_Icons.size() >= g_MaxExtensionIconsCacheSize )
        m_Icons.clear();
    m_Icons.emplace(key, _image);
}

NSImage *WorkspaceExtensionIconsCacheImpl::IconForExtension(const std::string &_extension)
{
    Log::Trace("IconForExtension() called for '{}'", _extension);

    if( _extension.empty() )
        return nil;

    const std::string key = LowercaseAscii(_extension);
    {
        const auto lock = std::lock_guard{m_Lock};
        if( const auto i = m_Icons.find(key); i != m_Icons.end() ) {
            Log::Trace("IconForExtension() found a cached icon for '{}'", key);
            return i->second;
        }
    }

    const auto uti = m_UTIDB.UTIForExtension(key);
    Log::Info("IconForExtension() uti for '{}' is '{}'", key, uti);
    if( !uti.empty() && !m_UTIDB.IsDynamicUTI(uti) ) {
        Log::Info("IconForExtension() getting an icon for filetype: '{}'", key);
        Log::Debug("IconForExtension() polling [NSWorkspace iconForContentType:'{}']", uti);
        NSString *const uti_ns = [NSString stringWithUTF8StdString:uti];
        UTType *const uttype = uti_ns != nil ? [UTType typeWithIdentifier:uti_ns] : nil;
        if( uttype != nil ) {
            NSImage *const image = [NSWorkspace.sharedWorkspace iconForContentType:uttype];
            Commit_Locked(key, image);
            return image;
        }
        Log::Info("IconForExtension() '{}' resolved to nil UTType, placing nil", key);
        Commit_Locked(key, nil);
        return nil;
    }
    else {
        Log::Info("IconForExtension() '{}' has empty or dynamic uti, placing nil", key);
        Commit_Locked(key, nil);
        return nil;
    }
}

NSImage *WorkspaceExtensionIconsCacheImpl::GenericFileIcon() const
{
    Log::Trace("GenericFileIcon() called");
    return m_GenericFileIcon;
}

NSImage *WorkspaceExtensionIconsCacheImpl::GenericFolderIcon() const
{
    Log::Trace("GenericFolderIcon() called");
    return m_GenericFolderIcon;
}

} // namespace nc::vfsicon
