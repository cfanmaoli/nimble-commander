// Copyright (C) 2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#include "ExternalTerminal.h"
#include "Alert.h"
#include <Base/debug.h>
#include <Base/dispatch_cpp.h>
#include <Utility/ObjCpp.h>
#include <Utility/StringExtras.h>
#include <algorithm>
#include <array>
#include <cctype>
#include <chrono>
#include <condition_variable>
#include <filesystem>
#include <mutex>
#include <sys/stat.h>
#include <unordered_set>

namespace nc::core {

namespace {

constexpr std::string_view kAppleTerminalBundleID = "com.apple.Terminal";

constexpr std::array<std::string_view, 13> kKnownTerminalBundleIDs = {
    "com.apple.Terminal",
    "com.googlecode.iterm2",
    "com.mitchellh.ghostty",
    "dev.warp.Warp-Stable",
    "dev.warp.Warp-Preview",
    "dev.warp.Warp",
    "com.github.wez.wezterm",
    "net.kovidgoyal.kitty",
    "org.alacritty",
    "io.alacritty",
    "org.tabby",
    "co.zeit.hyper",
    "com.raphaelamorim.rio",
};

bool EqualsIgnoreCaseASCII(std::string_view _a, std::string_view _b) noexcept
{
    if( _a.size() != _b.size() )
        return false;
    for( size_t i = 0; i < _a.size(); ++i ) {
        const auto ca = static_cast<unsigned char>(_a[i]);
        const auto cb = static_cast<unsigned char>(_b[i]);
        if( std::tolower(ca) != std::tolower(cb) )
            return false;
    }
    return true;
}

bool EndsWithIgnoreCaseASCII(std::string_view _str, std::string_view _suffix) noexcept
{
    if( _str.size() < _suffix.size() )
        return false;
    return EqualsIgnoreCaseASCII(_str.substr(_str.size() - _suffix.size()), _suffix);
}

std::string StripDotAppSuffix(std::string_view _name)
{
    if( EndsWithIgnoreCaseASCII(_name, ".app") && _name.size() > 4 )
        return std::string{_name.substr(0, _name.size() - 4)};
    return std::string{_name};
}

NSString *SafeNSString(const std::string &_str)
{
    return [NSString stringWithUTF8StdStringFallback:_str] ?: @"";
}

NSURL *_Nullable FileURLForDirectoryPath(std::string_view _path)
{
    if( _path.empty() || _path.front() != '/' )
        return nil;
    const std::string path_str{_path};
    return [NSURL fileURLWithFileSystemRepresentation:path_str.c_str() isDirectory:YES relativeToURL:nil];
}

NSString *_Nullable FileSystemPathNSString(std::string_view _path)
{
    if( _path.empty() )
        return nil;
    const std::string path_str{_path};
    return [NSFileManager.defaultManager stringWithFileSystemRepresentation:path_str.c_str() length:path_str.size()];
}

bool IsExistingAppBundleDirectory(std::string_view _path)
{
    if( _path.empty() || _path.front() != '/' )
        return false;
    const std::string path_str{_path};
    struct stat st{};
    if( stat(path_str.c_str(), &st) != 0 || !S_ISDIR(st.st_mode) )
        return false;

    NSURL *const url = FileURLForDirectoryPath(path_str);
    if( url == nil )
        return false;
    NSURL *const resolved_url = url.URLByResolvingSymlinksInPath ?: url;
    NSBundle *const bundle = [NSBundle bundleWithURL:resolved_url];
    if( bundle == nil || bundle.infoDictionary.count == 0 )
        return false;

    if( NSString *const pkg_type = nc::objc_cast<NSString>([bundle objectForInfoDictionaryKey:@"CFBundlePackageType"]) )
        return [pkg_type isEqualToString:@"APPL"];

    const char *const resolved_fsr = resolved_url.fileSystemRepresentation;
    const std::string_view resolved_sv = resolved_fsr ? std::string_view{resolved_fsr} : std::string_view{};
    return EndsWithIgnoreCaseASCII(resolved_sv, ".app") &&
           (bundle.bundleIdentifier.length > 0 || bundle.executableURL != nil);
}

NSRunningApplication *_Nullable RunningInstanceForBundleID(std::string_view _bundle_id)
{
    if( _bundle_id.empty() )
        return nil;
    NSString *const bid = [NSString stringWithUTF8StdStringView:_bundle_id];
    if( bid.length == 0 )
        return nil;
    for( NSRunningApplication *app in [NSRunningApplication runningApplicationsWithBundleIdentifier:bid] ) {
        if( !app.isTerminated )
            return app;
    }
    return nil;
}

void ShowExternalTerminalAlertOnMainThread(NSWindow *_Nullable _parent_window, NSString *_message, NSString *_info)
{
    dispatch_assert_main_queue();
    NCAlert *const alert = [[NCAlert alloc] init];
    alert.alertStyle = NSAlertStyleWarning;
    alert.messageText = _message ?: @"";
    alert.informativeText = _info ?: @"";
    [alert addButtonWithTitle:NSLocalizedString(@"OK", "Generic OK button")];
    if( _parent_window != nil && _parent_window.isVisible && _parent_window.attachedSheet == nil )
        [alert beginSheetModalForWindow:_parent_window completionHandler:nil];
    else
        [alert runModal];
}

void ReportLaunchFailureOnMainThread(__weak NSWindow *_Nullable _weak_window,
                                     const std::string &_app_name,
                                     NSString *_Nullable _error_description)
{
    dispatch_assert_main_queue();
    NSString *const title = [NSString
        localizedStringWithFormat:NSLocalizedString(@"Unable to open folder in “%@”.",
                                                    "Alert title when opening a folder in external terminal fails"),
                                  SafeNSString(_app_name)];
    NSString *const info = _error_description
                               ?: NSLocalizedString(@"The terminal application could not be launched.",
                                                    "Fallback alert detail when external terminal launch fails");
    ShowExternalTerminalAlertOnMainThread(_weak_window, title, info);
}

void LaunchWithOpenFolderURL(const ExternalTerminalApp &_app,
                             const std::string &_directory_path,
                             NSWindow *_Nullable _parent_window)
{
    NSURL *const folder_url = FileURLForDirectoryPath(_directory_path);
    NSURL *const app_url = FileURLForDirectoryPath(_app.bundle_path);
    if( folder_url == nil || app_url == nil ) {
        NSBeep();
        return;
    }

    NSWorkspaceOpenConfiguration *const config = [NSWorkspaceOpenConfiguration configuration];
    config.activates = YES;
    __weak NSWindow *const weak_window = _parent_window;
    const std::string app_name = _app.display_name;
    [NSWorkspace.sharedWorkspace openURLs:@[folder_url]
                     withApplicationAtURL:app_url
                            configuration:config
                        completionHandler:^(NSRunningApplication *_Nullable launched_app, NSError *_Nullable error) {
                          if( launched_app != nil && error == nil )
                              return;
                          NSString *const err_desc = [error.localizedDescription copy];
                          dispatch_to_main_queue([weak_window, app_name, err_desc] {
                              ReportLaunchFailureOnMainThread(weak_window, app_name, err_desc);
                          });
                        }];
}

void LaunchWithArguments(const ExternalTerminalApp &_app,
                         NSArray<NSString *> *_arguments,
                         bool _create_new_instance,
                         NSWindow *_Nullable _parent_window)
{
    NSURL *const app_url = FileURLForDirectoryPath(_app.bundle_path);
    if( app_url == nil ) {
        NSBeep();
        return;
    }

    NSWorkspaceOpenConfiguration *const config = [NSWorkspaceOpenConfiguration configuration];
    config.activates = YES;
    config.createsNewApplicationInstance = _create_new_instance;
    config.arguments = _arguments;

    __weak NSWindow *const weak_window = _parent_window;
    const std::string app_name = _app.display_name;
    [NSWorkspace.sharedWorkspace
        openApplicationAtURL:app_url
               configuration:config
           completionHandler:^(NSRunningApplication *_Nullable launched_app, NSError *_Nullable error) {
             if( launched_app != nil && error == nil )
                 return;
             NSString *const err_desc = [error.localizedDescription copy];
             dispatch_to_main_queue([weak_window, app_name, err_desc] {
                 ReportLaunchFailureOnMainThread(weak_window, app_name, err_desc);
             });
           }];
}

void LaunchAlacritty(const ExternalTerminalApp &_app,
                     const std::string &_directory_path,
                     NSWindow *_Nullable _parent_window)
{
    NSString *const dir_ns = FileSystemPathNSString(_directory_path);
    if( dir_ns.length == 0 ) {
        NSBeep();
        return;
    }

    NSRunningApplication *const running_app = RunningInstanceForBundleID(_app.bundle_id);
    if( nc::base::AmISandboxed() || running_app == nil ) {
        LaunchWithArguments(_app, @[@"--working-directory", dir_ns], running_app != nil, _parent_window);
        return;
    }

    NSURL *const app_url = FileURLForDirectoryPath(_app.bundle_path);
    NSURL *const resolved_url = app_url != nil ? (app_url.URLByResolvingSymlinksInPath ?: app_url) : nil;
    NSBundle *const bundle = resolved_url != nil ? [NSBundle bundleWithURL:resolved_url] : nil;
    NSURL *const exec_url = bundle.executableURL;
    if( exec_url == nil ) {
        LaunchWithArguments(_app, @[@"--working-directory", dir_ns], true, _parent_window);
        return;
    }

    __weak NSWindow *const weak_window = _parent_window;
    ExternalTerminalApp app_copy = _app;
    dispatch_to_default([exec_url, app_copy = std::move(app_copy), dir_ns, running_app, weak_window] {
        NSTask *const task = [[NSTask alloc] init];
        task.executableURL = exec_url;
        task.arguments = @[@"msg", @"create-window", @"--working-directory", dir_ns];
        task.standardInput = [NSFileHandle fileHandleWithNullDevice];
        task.standardOutput = [NSFileHandle fileHandleWithNullDevice];
        task.standardError = [NSFileHandle fileHandleWithNullDevice];

        struct WaitState {
            std::mutex mutex;
            std::condition_variable cv;
            bool finished = false;
        };
        auto wait_state = std::make_shared<WaitState>();
        task.terminationHandler = ^(NSTask *) {
          {
              std::lock_guard lock{wait_state->mutex};
              wait_state->finished = true;
          }
          wait_state->cv.notify_one();
        };

        NSError *launch_error = nil;
        bool ipc_succeeded = false;
        if( [task launchAndReturnError:&launch_error] ) {
            std::unique_lock lock{wait_state->mutex};
            const bool completed =
                wait_state->cv.wait_for(lock, std::chrono::seconds{2}, [&] { return wait_state->finished; });
            if( completed ) {
                ipc_succeeded = (task.terminationReason == NSTaskTerminationReasonExit && task.terminationStatus == 0);
            }
            else {
                lock.unlock();
                [task terminate];
            }
        }

        if( ipc_succeeded ) {
            dispatch_to_main_queue([running_app] {
                if( !running_app.isTerminated ) {
                    [NSApp yieldActivationToApplication:running_app];
                    [running_app activateFromApplication:NSRunningApplication.currentApplication options:0];
                }
            });
        }
        else {
            dispatch_to_main_queue([app_copy, dir_ns, weak_window] {
                LaunchWithArguments(app_copy, @[@"--working-directory", dir_ns], true, weak_window);
            });
        }
    });
}

void LaunchRio(const ExternalTerminalApp &_app, const std::string &_directory_path, NSWindow *_Nullable _parent_window)
{
    NSString *const dir_ns = FileSystemPathNSString(_directory_path);
    if( dir_ns.length == 0 ) {
        NSBeep();
        return;
    }
    NSRunningApplication *const running_app = RunningInstanceForBundleID(_app.bundle_id);
    LaunchWithArguments(_app, @[@"--working-dir", dir_ns], running_app != nil, _parent_window);
}

std::optional<ExternalTerminalApp> InspectExternalTerminalAppImpl(std::string_view _bundle_path,
                                                                  std::string_view _sys_default_canonical)
{
    const std::string path = NormalizeExternalTerminalPath(_bundle_path);
    if( !IsExistingAppBundleDirectory(path) )
        return std::nullopt;

    NSURL *const url = FileURLForDirectoryPath(path);
    if( url == nil )
        return std::nullopt;
    NSString *const ns_path = url.path;
    NSBundle *const bundle = [NSBundle bundleWithURL:(url.URLByResolvingSymlinksInPath ?: url)];

    std::string bundle_id;
    if( NSString *const bid = bundle.bundleIdentifier; bid.UTF8String != nullptr )
        bundle_id = bid.UTF8String;

    std::string display_name;
    if( ns_path.length > 0 ) {
        if( NSString *const fs_name = [NSFileManager.defaultManager displayNameAtPath:ns_path];
            fs_name.UTF8String != nullptr )
            display_name = StripDotAppSuffix(fs_name.UTF8String);
    }
    if( display_name.empty() && bundle != nil ) {
        NSString *const info_name = nc::objc_cast<NSString>([bundle objectForInfoDictionaryKey:@"CFBundleDisplayName"])
                                        ?: nc::objc_cast<NSString>([bundle objectForInfoDictionaryKey:@"CFBundleName"]);
        if( info_name.UTF8String != nullptr )
            display_name = StripDotAppSuffix(info_name.UTF8String);
    }
    if( display_name.empty() )
        display_name = ExternalTerminalFallbackDisplayName(path);

    bool is_system = EqualsIgnoreCaseASCII(bundle_id, kAppleTerminalBundleID);
    if( !is_system && !_sys_default_canonical.empty() )
        is_system = CanonicalExternalTerminalPathKey(path) == _sys_default_canonical;

    return ExternalTerminalApp{
        .display_name = std::move(display_name),
        .bundle_path = path,
        .bundle_id = std::move(bundle_id),
        .is_system_default = is_system,
    };
}

} // namespace

ExternalTerminalLaunchStrategy ExternalTerminalLaunchStrategyForBundleID(std::string_view _bundle_id) noexcept
{
    if( EqualsIgnoreCaseASCII(_bundle_id, "org.alacritty") || EqualsIgnoreCaseASCII(_bundle_id, "io.alacritty") )
        return ExternalTerminalLaunchStrategy::Alacritty;
    if( EqualsIgnoreCaseASCII(_bundle_id, "com.raphaelamorim.rio") )
        return ExternalTerminalLaunchStrategy::Rio;
    return ExternalTerminalLaunchStrategy::OpenFolderURL;
}

std::string NormalizeExternalTerminalPath(std::string_view _path)
{
    const auto is_space = [](char _c) { return _c == ' ' || _c == '\t' || _c == '\r' || _c == '\n'; };
    while( !_path.empty() && is_space(_path.front()) )
        _path.remove_prefix(1);
    while( !_path.empty() && is_space(_path.back()) )
        _path.remove_suffix(1);
    while( _path.size() > 1 && _path.back() == '/' )
        _path.remove_suffix(1);
    return std::string{_path};
}

std::string ExternalTerminalFallbackDisplayName(std::string_view _bundle_path)
{
    const std::string normalized = NormalizeExternalTerminalPath(_bundle_path);
    if( normalized.empty() || normalized == "/" )
        return {};
    const std::string filename = std::filesystem::path{normalized}.filename().string();
    if( filename.empty() || filename == "/" )
        return {};
    return StripDotAppSuffix(filename);
}

std::string ResolveExternalTerminalPath(std::string_view _configured_path,
                                        std::string_view _system_default_path,
                                        const std::function<bool(std::string_view)> &_exists_fn)
{
    std::string configured = NormalizeExternalTerminalPath(_configured_path);
    if( configured.empty() ) {
        std::string fallback = NormalizeExternalTerminalPath(_system_default_path);
        if( !fallback.empty() && _exists_fn && _exists_fn(fallback) )
            return fallback;
        return {};
    }
    if( _exists_fn && _exists_fn(configured) )
        return configured;
    return {};
}

std::string CanonicalExternalTerminalPathKey(std::string_view _path)
{
    std::string normalized = NormalizeExternalTerminalPath(_path);
    NSURL *const url = FileURLForDirectoryPath(normalized);
    if( url == nil )
        return normalized;

    id canonical_obj = nil;
    if( [url getResourceValue:&canonical_obj forKey:NSURLCanonicalPathKey error:nil] ) {
        if( NSString *const canonical = nc::objc_cast<NSString>(canonical_obj);
            canonical.length > 0 && canonical.fileSystemRepresentation != nullptr ) {
            return NormalizeExternalTerminalPath(canonical.fileSystemRepresentation);
        }
    }

    NSURL *const resolved = url.URLByResolvingSymlinksInPath ?: url;
    if( const char *const fsr = resolved.fileSystemRepresentation; fsr != nullptr && fsr[0] != '\0' )
        return NormalizeExternalTerminalPath(fsr);

    return normalized;
}

std::string DefaultSystemTerminalPath()
{
    if( NSURL *const url = [NSWorkspace.sharedWorkspace
            URLForApplicationWithBundleIdentifier:[NSString stringWithUTF8StdStringView:kAppleTerminalBundleID]] ) {
        if( const char *const fsr = url.fileSystemRepresentation; fsr != nullptr ) {
            const std::string path = NormalizeExternalTerminalPath(fsr);
            if( IsExistingAppBundleDirectory(path) )
                return path;
        }
    }
    constexpr std::array<std::string_view, 2> kFallbacks = {
        "/System/Applications/Utilities/Terminal.app",
        "/Applications/Utilities/Terminal.app",
    };
    for( const std::string_view fallback : kFallbacks ) {
        if( IsExistingAppBundleDirectory(fallback) )
            return std::string{fallback};
    }
    return {};
}

std::optional<ExternalTerminalApp> InspectExternalTerminalApp(std::string_view _bundle_path)
{
    const std::string sys_default = DefaultSystemTerminalPath();
    const std::string sys_canonical =
        sys_default.empty() ? std::string{} : CanonicalExternalTerminalPathKey(sys_default);
    return InspectExternalTerminalAppImpl(_bundle_path, sys_canonical);
}

std::optional<ExternalTerminalApp> ResolveConfiguredExternalTerminal(std::string_view _configured_path)
{
    const std::string sys_default = DefaultSystemTerminalPath();
    const std::string resolved =
        ResolveExternalTerminalPath(_configured_path, sys_default, &IsExistingAppBundleDirectory);
    if( resolved.empty() )
        return std::nullopt;
    const std::string sys_canonical =
        sys_default.empty() ? std::string{} : CanonicalExternalTerminalPathKey(sys_default);
    return InspectExternalTerminalAppImpl(resolved, sys_canonical);
}

std::optional<ExternalTerminalApp> ResolveConfiguredExternalTerminal(const nc::config::Config &_config)
{
    return ResolveConfiguredExternalTerminal(_config.GetString(g_ConfigExternalTerminalPath));
}

std::vector<ExternalTerminalApp> DiscoverInstalledExternalTerminals()
{
    std::vector<ExternalTerminalApp> apps;
    std::unordered_set<std::string> seen_paths;

    const std::string sys_default = DefaultSystemTerminalPath();
    const std::string sys_canonical =
        sys_default.empty() ? std::string{} : CanonicalExternalTerminalPathKey(sys_default);

    const auto add_path = [&](std::string_view _path) {
        auto inspected = InspectExternalTerminalAppImpl(_path, sys_canonical);
        if( !inspected )
            return;
        const std::string key = CanonicalExternalTerminalPathKey(inspected->bundle_path);
        if( seen_paths.insert(key).second )
            apps.push_back(std::move(*inspected));
    };

    if( !sys_default.empty() )
        add_path(sys_default);

    for( const std::string_view bundle_id : kKnownTerminalBundleIDs ) {
        if( EqualsIgnoreCaseASCII(bundle_id, kAppleTerminalBundleID) )
            continue;
        NSURL *const url = [NSWorkspace.sharedWorkspace
            URLForApplicationWithBundleIdentifier:[NSString stringWithUTF8StdStringView:bundle_id]];
        if( url != nil && url.fileSystemRepresentation != nullptr )
            add_path(url.fileSystemRepresentation);
    }

    return apps;
}

bool IsExistingLocalDirectoryPath(std::string_view _path)
{
    if( _path.empty() || _path.front() != '/' )
        return false;
    const std::string path_str{_path};
    struct stat st{};
    return stat(path_str.c_str(), &st) == 0 && S_ISDIR(st.st_mode);
}

bool IsOpenableTerminalFolderPath(std::string_view _path)
{
    if( !IsExistingLocalDirectoryPath(_path) )
        return false;
    NSURL *const url = FileURLForDirectoryPath(_path);
    if( url == nil )
        return false;
    NSString *const ns_path = url.path;
    if( ns_path.length == 0 || [NSWorkspace.sharedWorkspace isFilePackageAtPath:ns_path] )
        return false;
    NSString *const resolved_path = url.URLByResolvingSymlinksInPath.path;
    if( resolved_path.length > 0 && ![resolved_path isEqualToString:ns_path] &&
        [NSWorkspace.sharedWorkspace isFilePackageAtPath:resolved_path] )
        return false;
    return true;
}

NSString *OpenInExternalTerminalMenuTitle(std::string_view _configured_path)
{
    NSString *const default_title =
        NSLocalizedStringFromTable(@"Open in Terminal",
                                   @"FilePanelsContextMenu",
                                   "Menu item title for opening a folder in the default external terminal");

    const std::string normalized = NormalizeExternalTerminalPath(_configured_path);
    if( normalized.empty() )
        return default_title;

    if( const auto app = InspectExternalTerminalApp(normalized) ) {
        if( app->is_system_default || app->display_name.empty() )
            return default_title;
        return [NSString
            localizedStringWithFormat:NSLocalizedStringFromTable(
                                          @"Open in %@",
                                          @"FilePanelsContextMenu",
                                          "Menu item title for opening a folder in a specific external terminal app"),
                                      SafeNSString(app->display_name)];
    }

    const std::string fallback_name = ExternalTerminalFallbackDisplayName(normalized);
    if( fallback_name.empty() || EqualsIgnoreCaseASCII(fallback_name, "Terminal") )
        return default_title;

    return [NSString
        localizedStringWithFormat:NSLocalizedStringFromTable(
                                      @"Open in %@",
                                      @"FilePanelsContextMenu",
                                      "Menu item title for opening a folder in a specific external terminal app"),
                                  SafeNSString(fallback_name)];
}

NSString *OpenInExternalTerminalMenuTitle(const nc::config::Config &_config)
{
    return OpenInExternalTerminalMenuTitle(_config.GetString(g_ConfigExternalTerminalPath));
}

bool OpenDirectoryInExternalTerminal(std::string_view _directory_path,
                                     const nc::config::Config &_config,
                                     NSWindow *_Nullable _parent_window)
{
    dispatch_assert_main_queue();

    if( !IsExistingLocalDirectoryPath(_directory_path) ) {
        NSBeep();
        return false;
    }

    const std::string configured = _config.GetString(g_ConfigExternalTerminalPath);
    const auto resolved = ResolveConfiguredExternalTerminal(configured);
    if( !resolved ) {
        const std::string trimmed = NormalizeExternalTerminalPath(configured);
        NSString *const title = NSLocalizedString(@"External terminal application not found.",
                                                  "Alert title when the configured external terminal app is missing");
        NSString *const info =
            trimmed.empty()
                ? NSLocalizedString(@"The system Terminal application could not be found. Choose an external terminal "
                                    @"in Settings → Terminal.",
                                    "Alert detail when system Terminal.app cannot be found")
                : [NSString
                      localizedStringWithFormat:NSLocalizedString(
                                                    @"“%@” does not exist. Choose another external terminal in "
                                                    @"Settings → Terminal.",
                                                    "Alert detail when a custom external terminal app is missing"),
                                                SafeNSString(trimmed)];
        ShowExternalTerminalAlertOnMainThread(_parent_window, title, info);
        return false;
    }

    const std::string dir_str{_directory_path};
    switch( ExternalTerminalLaunchStrategyForBundleID(resolved->bundle_id) ) {
        case ExternalTerminalLaunchStrategy::Alacritty:
            LaunchAlacritty(*resolved, dir_str, _parent_window);
            break;
        case ExternalTerminalLaunchStrategy::Rio:
            LaunchRio(*resolved, dir_str, _parent_window);
            break;
        case ExternalTerminalLaunchStrategy::OpenFolderURL:
            LaunchWithOpenFolderURL(*resolved, dir_str, _parent_window);
            break;
    }
    return true;
}

} // namespace nc::core
