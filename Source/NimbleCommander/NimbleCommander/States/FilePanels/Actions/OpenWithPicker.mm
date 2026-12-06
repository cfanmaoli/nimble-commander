// Copyright (C) 2017-2024 Michael Kazakov. Subject to GNU General Public License version 3.
#include "OpenWithPicker.h"
#include "OpenFile.h"
#include "../FinderReveal.h"
#include "../PanelController.h"
#include "../StateActionsDispatcher.h"
#include <Base/dispatch_cpp.h>
#include <algorithm>
#include <chrono>
#include <set>
#include <utility>

namespace nc::panel::actions {

static NSString *const g_AppPickerRecentAppsKey = @"FilePanelsOpenWithAppPickerRecentApplications";
static constexpr size_t g_AppPickerMaxRecentApps = 9;
// Recently picked applications, most recent first. Non-existing ones are skipped.
NSArray<NSString *> *RecentOpenWithApplications()
{
    NSArray *const stored = [NSUserDefaults.standardUserDefaults arrayForKey:g_AppPickerRecentAppsKey];
    NSMutableArray<NSString *> *const recent = [NSMutableArray array];
    for( id path in stored )
        if( [path isKindOfClass:NSString.class] && [NSFileManager.defaultManager fileExistsAtPath:path] )
            [recent addObject:path];
    return recent;
}

static void StoreRecentApp(NSString *_app_path)
{
    NSMutableArray<NSString *> *const recent = [RecentOpenWithApplications() mutableCopy];
    [recent removeObject:_app_path];
    [recent insertObject:_app_path atIndex:0];
    while( recent.count > g_AppPickerMaxRecentApps )
        [recent removeLastObject];
    [NSUserDefaults.standardUserDefaults setObject:recent forKey:g_AppPickerRecentAppsKey];
}

// Gathers .app bundles from the standard application folders, also looking one level deep into plain subfolders
// like "/Applications/Utilities". The result is sorted by display name.
static std::vector<OpenWithApplication> GatherOpenWithApplications()
{
    NSFileManager *const fm = NSFileManager.defaultManager;
    std::vector<NSURL *> roots;
    for( NSURL *url in [fm URLsForDirectory:NSApplicationDirectory inDomains:NSAllDomainsMask] )
        roots.emplace_back(url);
    roots.emplace_back([NSURL fileURLWithPath:@"/System/Library/CoreServices/Applications" isDirectory:true]);

    std::vector<OpenWithApplication> apps;
    std::set<std::string> seen;
    const auto add_app = [&](NSURL *_url) {
        NSString *const path = _url.URLByResolvingSymlinksInPath.path;
        if( !path || !seen.emplace(path.fileSystemRepresentation).second )
            return;
        apps.push_back({.path = path, .name = [fm displayNameAtPath:path]});
    };

    const auto scan = [&](NSURL *_dir, int _depth, const auto &_self) -> void {
        NSArray<NSURL *> *const items = [fm contentsOfDirectoryAtURL:_dir
                                          includingPropertiesForKeys:@[NSURLIsDirectoryKey, NSURLIsPackageKey]
                                                             options:NSDirectoryEnumerationSkipsHiddenFiles
                                                               error:nil];
        for( NSURL *url in items ) {
            if( [url.pathExtension caseInsensitiveCompare:@"app"] == NSOrderedSame ) {
                add_app(url);
                continue;
            }
            NSNumber *is_dir = nil;
            NSNumber *is_package = nil;
            [url getResourceValue:&is_dir forKey:NSURLIsDirectoryKey error:nil];
            [url getResourceValue:&is_package forKey:NSURLIsPackageKey error:nil];
            if( _depth > 0 && is_dir.boolValue && !is_package.boolValue )
                _self(url, _depth - 1, _self);
        }
    };

    for( NSURL *root : roots )
        scan(root, 1, scan);
    if( NSURL *const finder = [NSWorkspace.sharedWorkspace URLForApplicationWithBundleIdentifier:@"com.apple.finder"] )
        add_app(finder);

    std::ranges::sort(apps, [](const auto &_lhs, const auto &_rhs) {
        return [_lhs.name localizedStandardCompare:_rhs.name] == NSOrderedAscending;
    });
    return apps;
}

OpenWithApplications RequestOpenWithApplications(OpenWithApplicationsCompletion _completion)
{
    dispatch_assert_main_queue();
    using Clock = std::chrono::steady_clock;
    constexpr std::chrono::seconds lifetime{60};
    [[clang::no_destroy]] static OpenWithApplications cached;
    static Clock::time_point refreshed;
    static OpenWithApplicationsCompletion pending;

    if( cached && Clock::now() - refreshed < lifetime )
        return cached;

    const bool running = pending != nil;
    pending = [_completion copy];
    if( !running ) {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
          @autoreleasepool {
              const auto apps = std::make_shared<const std::vector<OpenWithApplication>>(GatherOpenWithApplications());
              dispatch_async(dispatch_get_main_queue(), ^{
                cached = apps;
                refreshed = Clock::now();
                const auto notify = std::exchange(pending, nil);
                notify(cached);
              });
          }
        });
    }
    return {};
}

bool CanOpenWithApplication(std::span<const VFSListingItem> _items)
{
    return !_items.empty() && std::ranges::all_of(_items, [&](const auto &_item) {
        return _item && _item.Host() == _items.front().Host() &&
               (!_item.IsDotDot() || (_items.size() == 1 && !LocalParentForDotDot(_item).empty()));
    });
}

bool OpenItemsWithApplication(const std::vector<VFSListingItem> &_items,
                              PanelController *_panel,
                              FileOpener &_file_opener,
                              NSString *_application_path)
{
    const char *const path = _application_path.fileSystemRepresentation;
    if( !path || !CanOpenWithApplication(_items) ) {
        NSBeep();
        return false;
    }
    StoreRecentApp(_application_path);
    OpenPanelItems(_items, _panel, _file_opener, path);
    return true;
}

bool OpenFilesWithAppPicker::Predicate(PanelController *_target) const
{
    return _target != nil;
}

void OpenFilesWithAppPicker::Perform(PanelController *_target, id /*_sender*/) const
{
    if( !Predicate(_target) || ![NSApp sendAction:@selector(onShowCommandPalette:) to:nil from:_target] )
        NSBeep();
}

} // namespace nc::panel::actions
