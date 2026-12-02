// Copyright (C) 2017-2024 Michael Kazakov. Subject to GNU General Public License version 3.
#include "OpenFile.h"
#include "../NCPanelOpenWithMenuDelegate.h"
#include "../PanelController.h"
#include "../PanelView.h"
#include <Panel/PanelData.h>
#include "../PanelAux.h"
#include <VFS/VFS.h>
#include <Utility/ObjCpp.h>
#include <Utility/StringExtras.h>
#include "../StateActionsDispatcher.h"
#include <algorithm>
#include <set>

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

static void PerformOpeningFilesWithDefaultHandler(const std::vector<VFSListingItem> &_items,
                                                  PanelController *_target,
                                                  FileOpener &_file_opener,
                                                  std::string_view _with_app_at_path = {});

static bool CommonPredicate(PanelController *_target)
{
    const auto i = _target.view.item;
    if( !i )
        return false;

    return !i.IsDotDot() || _target.data.Stats().selected_entries_amount > 0;
}

static bool ShouldRebuildSubmenu(NSMenuItem *_item) noexcept
{
    return !_item.hasSubmenu || objc_cast<NCPanelOpenWithMenuDelegate>(_item.submenu.delegate) == nil;
}

OpenFileWithSubmenu::OpenFileWithSubmenu(NCPanelOpenWithMenuDelegate *_menu_delegate) : m_MenuDelegate(_menu_delegate)
{
}

bool OpenFileWithSubmenu::Predicate(PanelController *_target) const
{
    return CommonPredicate(_target);
}

bool OpenFileWithSubmenu::ValidateMenuItem(PanelController *_target, NSMenuItem *_item) const
{
    if( ShouldRebuildSubmenu(_item) ) {
        NSMenu *const menu = [[NSMenu alloc] init];
        menu.identifier = NCPanelOpenWithMenuDelegate.regularMenuIdentifier;
        menu.delegate = m_MenuDelegate;
        [m_MenuDelegate addManagedMenu:menu];
        _item.submenu = menu;
    }

    m_MenuDelegate.target = _target;

    return Predicate(_target);
}

AlwaysOpenFileWithSubmenu::AlwaysOpenFileWithSubmenu(NCPanelOpenWithMenuDelegate *_menu_delegate)
    : m_MenuDelegate(_menu_delegate)
{
}

bool AlwaysOpenFileWithSubmenu::Predicate(PanelController *_target) const
{
    return CommonPredicate(_target);
}

bool AlwaysOpenFileWithSubmenu::ValidateMenuItem(PanelController *_target, NSMenuItem *_item) const
{
    if( ShouldRebuildSubmenu(_item) ) {
        NSMenu *const menu = [[NSMenu alloc] init];
        menu.identifier = NCPanelOpenWithMenuDelegate.alwaysOpenWithMenuIdentifier;
        menu.delegate = m_MenuDelegate;
        [m_MenuDelegate addManagedMenu:menu];
        _item.submenu = menu;
    }

    m_MenuDelegate.target = _target;

    return Predicate(_target);
}

OpenFilesWithDefaultHandler::OpenFilesWithDefaultHandler(FileOpener &_file_opener) : m_FileOpener(_file_opener)
{
}

bool OpenFilesWithDefaultHandler::Predicate(PanelController *_target) const
{
    return static_cast<bool>(_target.view.item);
}

bool OpenFilesWithDefaultHandler::ValidateMenuItem(PanelController *_target, NSMenuItem *_item) const
{
    if( const auto vfs_item = _target.view.item ) {
        _item.title = [NSString
            stringWithFormat:NSLocalizedString(@"Open \u201c%@\u201d", "Open an item"), vfs_item.DisplayNameNS()];
    }

    return Predicate(_target);
}

void OpenFilesWithDefaultHandler::Perform(PanelController *_target, id /*_sender*/) const
{
    if( !Predicate(_target) ) {
        NSBeep();
        return;
    }

    const auto entries = _target.selectedEntriesOrFocusedEntryWithDotDot;
    PerformOpeningFilesWithDefaultHandler(entries, _target, m_FileOpener);
}

static void PerformOpeningFilesWithDefaultHandler(const std::vector<VFSListingItem> &_items,
                                                  PanelController *_target,
                                                  FileOpener &_file_opener,
                                                  std::string_view _with_app_at_path)
{
    if( _items.empty() )
        return;

    if( _items.size() > 1 ) {
        const auto same_host =
            std::ranges::all_of(_items, [&](const auto &i) { return i.Host() == _items.front().Host(); });
        if( same_host ) {
            std::vector<std::string> items;
            items.reserve(_items.size());
            for( auto &i : _items )
                items.emplace_back(i.Path());
            _file_opener.Open(items, _items.front().Host(), _target, _with_app_at_path);
        }
    }
    else /* if( _items.size() == 1 ) */ {
        auto &item = _items.front();
        const std::string path = item.IsDotDot() ? item.Directory() : item.Path();
        _file_opener.Open(path, item.Host(), _target, _with_app_at_path);
    }
}

// Gathers .app bundles from the standard application folders, also looking one level deep into plain subfolders
// like "/Applications/Utilities". The result is sorted by display name.
std::vector<OpenWithApplication> GatherOpenWithApplications()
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

    std::ranges::sort(apps, [](const auto &_lhs, const auto &_rhs) {
        return [_lhs.name localizedStandardCompare:_rhs.name] == NSOrderedAscending;
    });
    return apps;
}

bool CanOpenWithApplication(std::span<const VFSListingItem> _items)
{
    return !_items.empty() &&
           std::ranges::all_of(_items, [&](const auto &_item) { return _item.Host() == _items.front().Host(); });
}

void OpenItemsWithApplication(const std::vector<VFSListingItem> &_items,
                              PanelController *_panel,
                              FileOpener &_file_opener,
                              NSString *_application_path)
{
    const char *const path = _application_path.fileSystemRepresentation;
    if( !path || !CanOpenWithApplication(_items) ) {
        NSBeep();
        return;
    }
    StoreRecentApp(_application_path);
    PerformOpeningFilesWithDefaultHandler(_items, _panel, _file_opener, path);
}

bool OpenFilesWithAppPicker::Predicate(PanelController *_target) const
{
    return CommonPredicate(_target);
}

void OpenFilesWithAppPicker::Perform(PanelController *_target, id /*_sender*/) const
{
    if( !Predicate(_target) || ![NSApp sendAction:@selector(onShowCommandPalette:) to:nil from:_target] )
        NSBeep();
}

context::OpenFileWithDefaultHandler::OpenFileWithDefaultHandler(const std::vector<VFSListingItem> &_items,
                                                                FileOpener &_file_opener)
    : m_Items(_items), m_FileOpener(_file_opener)
{
}

bool context::OpenFileWithDefaultHandler::Predicate([[maybe_unused]] PanelController *_target) const
{
    const auto has_reg_files = std::ranges::any_of(m_Items, [](auto &_i) { return _i.IsReg(); });
    if( has_reg_files )
        return true;

    const auto all_are_native = std::ranges::all_of(m_Items, [](auto &_i) { return _i.Host()->IsNativeFS(); });
    return all_are_native;
}

void context::OpenFileWithDefaultHandler::Perform(PanelController *_target, id /*_sender*/) const
{
    PerformOpeningFilesWithDefaultHandler(m_Items, _target, m_FileOpener);
}

} // namespace nc::panel::actions
