// Copyright (C) 2018-2024 Michael Kazakov. Subject to GNU General Public License version 3.
#include "ServicesHandler.h"
#include <NimbleCommander/States/FilePanels/PanelController.h>
#include <Utility/StringExtras.h>
#include <algorithm>
#include <filesystem>
#include <optional>

namespace nc::core {

ServicesHandler::ServicesHandler(Navigator _navigator, VFSHostPtr _native_host)
    : m_Navigator(std::move(_navigator)), m_NativeHost(std::move(_native_host))
{
    assert(m_Navigator);
    assert(m_NativeHost && m_NativeHost->IsNativeFS());
}

static std::optional<std::string> ExtractFilePathFromURL(NSURL *_url)
{
    if( _url == nil || !_url.isFileURL )
        return std::nullopt;
    if( _url.host.length != 0 && [_url.host caseInsensitiveCompare:@"localhost"] != NSOrderedSame )
        return std::nullopt;
    NSString *const path = _url.path;
    if( path.length == 0 || !path.isAbsolutePath )
        return std::nullopt;
    const char *const fs_rep = path.fileSystemRepresentationSafe;
    if( fs_rep == nullptr || fs_rep[0] == '\0' )
        return std::nullopt;
    return std::string{fs_rep};
}

static std::optional<std::string> ExtractFirstFilePath(NSPasteboard *_pboard)
{
    for( NSPasteboardItem *item in _pboard.pasteboardItems ) {
        if( const auto url_string = [item stringForType:NSPasteboardTypeFileURL] ) {
            if( const auto url = [NSURL URLWithString:url_string] ) {
                if( auto path = ExtractFilePathFromURL(url) )
                    return path;
            }
        }
    }
    return std::nullopt;
}

void ServicesHandler::OpenFolder(NSPasteboard *_pboard,
                                 [[maybe_unused]] NSString *_user_data,
                                 [[maybe_unused]] __strong NSString **_error)
{
    const auto path = ExtractFirstFilePath(_pboard);
    if( !path )
        return;

    if( m_NativeHost->IsDirectory(*path, 0) )
        GoToFolder(*path);
}

void ServicesHandler::GoToFolder(const std::string &_path)
{
    const auto ctx = std::make_shared<panel::DirectoryChangeRequest>();
    ctx->RequestedDirectory = _path;
    ctx->VFS = m_NativeHost;
    ctx->InitiatedByUser = true;
    m_Navigator(ctx);
}

static std::string NormalizePath(std::string_view _path)
{
    while( _path.size() > 1 && _path.back() == '/' )
        _path.remove_suffix(1);
    return std::string{_path};
}

static std::vector<std::string> ExtractPaths(NSArray<NSString *> *_paths)
{
    std::vector<std::string> paths;
    for( NSString *path_string in _paths ) {
        // WTF Cocoa??
        if( [path_string isEqualToString:@"YES"] )
            continue;
        if( auto fs = path_string.fileSystemRepresentationSafe )
            paths.emplace_back(fs);
    }
    return paths;
}

static std::pair<std::string, std::vector<std::string>>
ExtractFirstDirectoryAndFilenamesInside(const std::vector<std::string> &_paths)
{
    std::string directory;
    std::vector<std::string> filenames;
    for( const auto &i : _paths ) {
        if( i.empty() )
            continue;

        const std::string normalized = NormalizePath(i);
        if( normalized.front() != '/' || normalized == "/" )
            continue;

        const std::filesystem::path p = normalized;
        const std::string parent = p.parent_path().native();
        const std::string filename = p.filename().native();
        if( parent.empty() || filename.empty() )
            continue;

        if( directory.empty() )
            directory = parent;
        if( parent == directory )
            filenames.emplace_back(filename);
    }

    return std::make_pair(std::move(directory), std::move(filenames));
}

static bool IsASingleRegularDirectoryPath(const std::vector<std::string> &_paths, VFSHost &_native_host)
{
    if( _paths.size() != 1 )
        return false;
    const std::string normalized = NormalizePath(_paths[0]);
    if( !_native_host.IsDirectory(normalized, 0) )
        return false;
    if( normalized == "/" )
        return true;
    NSString *const ns_path = [NSString stringWithUTF8String:normalized.c_str()];
    return ns_path == nil || ![NSWorkspace.sharedWorkspace isFilePackageAtPath:ns_path];
}

void ServicesHandler::RevealItem(NSPasteboard *_pboard,
                                 [[maybe_unused]] NSString *_user_data,
                                 [[maybe_unused]] __strong NSString **_error)
{
    std::vector<std::string> paths;
    for( NSPasteboardItem *item in _pboard.pasteboardItems ) {
        if( const auto url_string = [item stringForType:NSPasteboardTypeFileURL] ) {
            if( const auto url = [NSURL URLWithString:url_string] ) {
                if( auto path = ExtractFilePathFromURL(url) )
                    paths.emplace_back(std::move(*path));
            }
        }
    }
    RevealItems(paths);
}

void ServicesHandler::OpenFiles(NSArray<NSString *> *_paths)
{
    const auto paths = ExtractPaths(_paths);
    if( IsASingleRegularDirectoryPath(paths, *m_NativeHost) )
        GoToFolder(NormalizePath(paths[0]));
    else
        RevealItems(paths);
}

void ServicesHandler::RevealFiles(NSArray<NSString *> *_paths)
{
    RevealItems(ExtractPaths(_paths));
}

void ServicesHandler::RevealItems(const std::vector<std::string> &_paths)
{
    auto [directory, filenames] = ExtractFirstDirectoryAndFilenamesInside(_paths);
    if( directory.empty() || filenames.empty() ) {
        if( std::ranges::any_of(_paths, [](const std::string &_p) { return NormalizePath(_p) == "/"; }) )
            GoToFolder("/");
        return;
    }

    const auto ctx = std::make_shared<panel::DirectoryChangeRequest>();
    ctx->RequestedDirectory = std::move(directory);
    ctx->VFS = m_NativeHost;
    ctx->RequestFocusedEntry = filenames.front();
    if( filenames.size() > 1 )
        ctx->RequestSelectedEntries = std::move(filenames);
    ctx->InitiatedByUser = true;
    m_Navigator(ctx);
}

} // namespace nc::core
