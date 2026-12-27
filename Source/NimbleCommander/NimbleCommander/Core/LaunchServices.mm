// Copyright (C) 2013-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "LaunchServices.h"
#include <sys/stat.h>
#include <VFS/VFS.h>
#include <Utility/StringExtras.h>
#include <Utility/PathManip.h>
#include <Base/UnorderedUtil.h>
#include <Cocoa/Cocoa.h>
#include <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#include <unordered_map>
#include <ankerl/unordered_dense.h>
#include <chrono>
#include <mutex>

namespace nc::core {

using namespace std::literals;

/**
 * If container is not empty and has only the equal elements - return it.
 * Otherwise, return _default
 */
template <class InputIterator, class UnaryPredicate, class T>
inline T all_equal_or_default(InputIterator _first, InputIterator _last, UnaryPredicate _pred, T &&_default)
{
    if( _first == _last )
        return std::forward<T>(_default);

    T &&val = _pred(*_first);
    _first++;

    while( _first != _last ) {
        if( _pred(*_first) != val )
            return std::forward<T>(_default);
        ++_first;
    }
    return std::move(val);
}

static std::string GetDefaultHandlerPathForNativeItem(std::string_view _path)
{
    std::string result;
    const auto cf_url = CFURLCreateFromFileSystemRepresentation(
        nullptr, reinterpret_cast<const UInt8 *>(_path.data()), static_cast<CFIndex>(_path.length()), false);
    if( cf_url != nullptr ) {
        NSURL *const ns_url = (__bridge_transfer NSURL *)cf_url;
        if( NSURL *const handler_url = [NSWorkspace.sharedWorkspace URLForApplicationToOpenURL:ns_url];
            handler_url != nil && handler_url.path != nil ) {
            result = handler_url.path.fileSystemRepresentation;
        }
    }
    return result;
}

static std::vector<std::string> GetHandlersPathsForNativeItem(std::string_view _path)
{
    std::vector<std::string> result;
    const auto cf_url = CFURLCreateFromFileSystemRepresentation(
        nullptr, reinterpret_cast<const UInt8 *>(_path.data()), static_cast<CFIndex>(_path.length()), false);
    if( cf_url != nullptr ) {
        NSURL *const ns_url = (__bridge_transfer NSURL *)cf_url;
        NSArray<NSURL *> *const apps = [NSWorkspace.sharedWorkspace URLsForApplicationsToOpenURL:ns_url];
        result.reserve(apps.count);
        for( NSURL *app_url in apps )
            if( app_url.path != nil )
                result.emplace_back(app_url.path.fileSystemRepresentation);
    }
    return result;
}

static std::string GetDefaultHandlerPathForUTI(const std::string &_uti)
{
    NSString *const uti = [NSString stringWithUTF8StdString:_uti];
    if( !uti )
        return {};

    UTType *const type = [UTType typeWithIdentifier:uti];
    if( !type )
        return {};

    NSURL *const app_url = [NSWorkspace.sharedWorkspace URLForApplicationToOpenContentType:type];
    if( app_url != nil && app_url.path != nil )
        return app_url.path.fileSystemRepresentation;
    return {};
}

static std::vector<std::string> GetHandlersPathsForUTI(const std::string &_uti)
{
    NSString *const uti = [NSString stringWithUTF8StdString:_uti];
    if( !uti )
        return {};

    UTType *const type = [UTType typeWithIdentifier:uti];
    if( !type )
        return {};

    NSArray<NSURL *> *const apps = [NSWorkspace.sharedWorkspace URLsForApplicationsToOpenContentType:type];
    std::vector<std::string> result;
    result.reserve(apps.count);
    for( NSURL *app_url in apps )
        if( app_url.path != nil )
            result.emplace_back(app_url.path.fileSystemRepresentation);

    return result;
}

LauchServicesHandlers::LauchServicesHandlers() = default;

LauchServicesHandlers::LauchServicesHandlers(const VFSListingItem &_item, const nc::utility::UTIDB &_uti_db)
{
    if( _item.Host()->IsNativeFS() ) {
        m_UTI = _item.HasExtension() ? _uti_db.UTIForExtension(_item.Extension()) : "public.data";
        const auto path = _item.Path();
        m_Paths = GetHandlersPathsForNativeItem(path);
        m_DefaultHandlerPath = GetDefaultHandlerPathForNativeItem(path);
    }
    else if( !_item.IsDir() && _item.HasExtension() ) {
        m_UTI = _uti_db.UTIForExtension(_item.Extension());
        m_Paths = GetHandlersPathsForUTI(m_UTI);
        m_DefaultHandlerPath = GetDefaultHandlerPathForUTI(m_UTI);
    }
}

LauchServicesHandlers::LauchServicesHandlers(std::string_view _item_path,
                                             VFSHost &_host,
                                             const nc::utility::UTIDB &_uti_db)
{
    const std::string_view extension = nc::utility::PathManip::Extension(_item_path);
    if( _host.IsNativeFS() ) {
        m_UTI = extension.empty() ? "public.data" : _uti_db.UTIForExtension(extension);
        m_Paths = GetHandlersPathsForNativeItem(_item_path);
        m_DefaultHandlerPath = GetDefaultHandlerPathForNativeItem(_item_path);
    }
    else if( !extension.empty() ) {
        m_UTI = _uti_db.UTIForExtension(extension);
        m_Paths = GetHandlersPathsForUTI(m_UTI);
        m_DefaultHandlerPath = GetDefaultHandlerPathForUTI(m_UTI);
    }
}

LauchServicesHandlers::LauchServicesHandlers(const std::vector<LauchServicesHandlers> &_handlers_to_merge)
{
    // empty handler path means that there's no default handler available
    const auto default_handler = all_equal_or_default(
        begin(_handlers_to_merge), end(_handlers_to_merge), [](auto &i) { return i.m_DefaultHandlerPath; }, ""s);

    m_UTI =
        all_equal_or_default(begin(_handlers_to_merge), end(_handlers_to_merge), [](auto &i) { return i.m_UTI; }, ""s);

    // maps handler path to usage amount
    // then use only handlers with usage amount == _input.size() (or common ones)
    ankerl::unordered_dense::map<std::string, int> handlers_count;
    ankerl::unordered_dense::set<std::string_view, nc::UnorderedStringHashEqual, nc::UnorderedStringHashEqual> inserted;
    for( auto &i : _handlers_to_merge ) {
        // a very inefficient approach, should be rewritten if will cause lags on UI
        for( auto &p : i.m_Paths ) {
            // here we exclude multiple counting for repeating handlers for one content type
            if( !inserted.contains(p) ) {
                handlers_count[p]++;
                inserted.insert(p);
            }
        }
        inserted.clear();
    }

    for( const auto &i : handlers_count )
        if( i.second == static_cast<int>(_handlers_to_merge.size()) ) {
            m_Paths.emplace_back(i.first);
            if( i.first == default_handler )
                m_DefaultHandlerPath = default_handler;
        }
}

const std::vector<std::string> &LauchServicesHandlers::HandlersPaths() const noexcept
{
    return m_Paths;
}

const std::string &LauchServicesHandlers::DefaultHandlerPath() const noexcept
{
    return m_DefaultHandlerPath;
}

const std::string &LauchServicesHandlers::CommonUTI() const noexcept
{
    return m_UTI;
}

static std::string AsciiLowercase(std::string_view _s)
{
    std::string out;
    out.reserve(_s.size());
    for( const unsigned char ch : _s )
        out.push_back(static_cast<char>((ch >= 'A' && ch <= 'Z') ? (ch - 'A' + 'a') : ch));
    return out;
}

std::vector<size_t> LauchServicesHandlers::SelectRepresentativeItemIndices(std::span<const VFSListingItem> _items)
{
    std::vector<size_t> indices;
    if( _items.empty() )
        return indices;

    if( _items.size() <= kDeduplicateThreshold ) {
        indices.reserve(_items.size());
        for( size_t i = 0; i < _items.size(); ++i )
            indices.push_back(i);
        return indices;
    }

    ankerl::unordered_dense::set<std::string, nc::UnorderedStringHashEqual, nc::UnorderedStringHashEqual> seen;
    for( size_t i = 0; i < _items.size(); ++i ) {
        const auto &item = _items[i];
        std::string key;
        key.reserve(32);
        char kind = 'f';
        if( item.IsDotDot() )
            kind = 'p';
        else if( item.IsDir() )
            kind = 'd';
        key.push_back(kind);
        key.push_back(item.Host()->IsNativeFS() ? 'n' : 'v');
        if( !item.IsDotDot() && item.HasExtension() ) {
            key.push_back(':');
            key.append(AsciiLowercase(item.Extension()));
        }
        if( seen.emplace(std::move(key)).second )
            indices.push_back(i);
    }
    return indices;
}

std::vector<size_t> LauchServicesHandlers::SelectRepresentativePathIndices(std::span<const std::string> _paths)
{
    std::vector<size_t> indices;
    if( _paths.empty() )
        return indices;

    if( _paths.size() <= kDeduplicateThreshold ) {
        indices.reserve(_paths.size());
        for( size_t i = 0; i < _paths.size(); ++i )
            indices.push_back(i);
        return indices;
    }

    bool seen_extensionless_dir = false;
    bool seen_extensionless_file = false;
    ankerl::unordered_dense::set<std::string, nc::UnorderedStringHashEqual, nc::UnorderedStringHashEqual> seen;
    for( size_t i = 0; i < _paths.size(); ++i ) {
        const std::string_view path = _paths[i];
        std::string key = AsciiLowercase(nc::utility::PathManip::Extension(path));
        if( key == "app" ) {
            indices.push_back(i);
            continue;
        }
        if( key.empty() ) {
            bool is_dir = path.ends_with('/');
            if( !is_dir ) {
                struct stat st{};
                if( ::stat(_paths[i].c_str(), &st) == 0 )
                    is_dir = S_ISDIR(st.st_mode);
            }
            bool &flag = is_dir ? seen_extensionless_dir : seen_extensionless_file;
            if( !flag ) {
                flag = true;
                indices.push_back(i);
            }
            continue;
        }
        if( seen.emplace(std::move(key)).second )
            indices.push_back(i);
    }
    return indices;
}

std::string LauchServicesHandlers::DefaultHandlerPathForItem(std::string_view _item_path,
                                                             VFSHost &_host,
                                                             const nc::utility::UTIDB &_uti_db)
{
    if( _host.IsNativeFS() )
        return GetDefaultHandlerPathForNativeItem(_item_path);
    const std::string_view extension = nc::utility::PathManip::Extension(_item_path);
    if( extension.empty() )
        return {};
    return GetDefaultHandlerPathForUTI(_uti_db.UTIForExtension(extension));
}

struct CachedLaunchServiceHandler {
    static constexpr auto kStatTTL = std::chrono::seconds{2};

    std::string path;
    time_t mtime = 0;
    std::chrono::steady_clock::time_point last_stat_check;
    NSString *name = nil;
    NSImage *icon = nil;
    NSString *version = nil;
    NSString *identifier = nil;

    static CachedLaunchServiceHandler GetLaunchHandlerInfo(const std::string &_handler_path)
    {
        std::optional<CachedLaunchServiceHandler> cached;
        const auto now = std::chrono::steady_clock::now();
        {
            const std::lock_guard<std::mutex> lock{g_HandlersByPathLock};
            if( const auto i = g_HandlersByPath.find(_handler_path); i != end(g_HandlersByPath) ) {
                if( now - i->second.last_stat_check < kStatTTL )
                    return i->second;
                cached = i->second;
            }
        }

        if( cached && !IsOutdated(cached->path, cached->mtime) ) {
            const auto checked_at = std::chrono::steady_clock::now();
            const std::lock_guard<std::mutex> lock{g_HandlersByPathLock};
            if( const auto i = g_HandlersByPath.find(_handler_path); i != end(g_HandlersByPath) ) {
                if( i->second.mtime == cached->mtime )
                    i->second.last_stat_check = checked_at;
                return i->second;
            }
            return *cached;
        }

        auto h = BuildLaunchHandler(_handler_path);
        h.last_stat_check = std::chrono::steady_clock::now();
        {
            const std::lock_guard<std::mutex> lock{g_HandlersByPathLock};
            g_HandlersByPath[_handler_path] = h;
        }
        return h;
    }

private:
    static CachedLaunchServiceHandler BuildLaunchHandler(const std::string &_handler_path)
    {
        NSString *const path = [NSString stringWithUTF8StdString:_handler_path];
        if( !path )
            throw std::domain_error("malformed path");

        NSBundle *const handler_bundle = [NSBundle bundleWithPath:path];
        if( handler_bundle == nil )
            throw std::domain_error("can't open NSBundle");

        struct stat st;
        if( stat(_handler_path.c_str(), &st) != 0 )
            throw std::domain_error("stat() failed");

        CachedLaunchServiceHandler h;
        h.path = _handler_path;
        h.name = [NSFileManager.defaultManager displayNameAtPath:path];
        h.icon = CropHiResRepresentations([NSWorkspace.sharedWorkspace iconForFile:path]);
        h.version = [handler_bundle.infoDictionary objectForKey:@"CFBundleVersion"];
        h.identifier = handler_bundle.bundleIdentifier;
        h.mtime = st.st_mtime;

        return h;
    }

    static bool IsOutdated(const std::string &_path, time_t _mtime)
    {
        struct stat st;
        if( stat(_path.c_str(), &st) != 0 )
            return true;
        return _mtime != st.st_mtime;
    }

    static NSImage *CropHiResRepresentations(NSImage *_image)
    {
        const auto representations = _image.representations;
        std::vector<NSImageRep *> to_remove;
        for( NSImageRep *representation in representations )
            if( representation.pixelsHigh > 32 && representation.pixelsWide > 32 )
                to_remove.emplace_back(representation);
        for( NSImageRep *const &representation : to_remove )
            [_image removeRepresentation:representation];
        return _image;
    }

    static std::unordered_map<std::string, CachedLaunchServiceHandler> g_HandlersByPath;
    static std::mutex g_HandlersByPathLock;
};

[[clang::no_destroy]] std::unordered_map<std::string, CachedLaunchServiceHandler>
    CachedLaunchServiceHandler::g_HandlersByPath;
[[clang::no_destroy]] std::mutex CachedLaunchServiceHandler::g_HandlersByPathLock;

LaunchServiceHandler::LaunchServiceHandler(const std::string &_handler_path)
{
    const auto handler = CachedLaunchServiceHandler::GetLaunchHandlerInfo(_handler_path);
    m_AppID = handler.identifier;
    m_AppVersion = handler.version;
    m_AppName = handler.name;
    m_AppIcon = handler.icon;
    m_Path = _handler_path;
}

const std::string &LaunchServiceHandler::Path() const noexcept
{
    return m_Path;
}

NSString *LaunchServiceHandler::Name() const noexcept
{
    return m_AppName;
}

NSImage *LaunchServiceHandler::Icon() const noexcept
{
    return m_AppIcon;
}

NSString *LaunchServiceHandler::Version() const noexcept
{
    return m_AppVersion;
}

NSString *LaunchServiceHandler::Identifier() const noexcept
{
    return m_AppID;
}

bool LaunchServiceHandler::SetAsDefaultHandlerForUTI(const std::string &_uti) const
{
    if( _uti.empty() )
        return false;

    NSString *const uti = [NSString stringWithUTF8StdString:_uti];
    if( !uti )
        return false;

    const OSStatus ret =
        LSSetDefaultRoleHandlerForContentType((__bridge CFStringRef)uti, kLSRolesAll, (__bridge CFStringRef)m_AppID);
    return ret == noErr;
}

} // namespace nc::core
