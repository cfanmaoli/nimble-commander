// Copyright (C) 2017-2024 Michael Kazakov. Subject to GNU General Public License version 3.
#include "OpenFile.h"
#include "../FinderReveal.h"
#include "../NCPanelOpenWithMenuDelegate.h"
#include "../PanelController.h"
#include "../PanelView.h"
#include <Panel/PanelData.h>
#include "../PanelAux.h"
#include <VFS/VFS.h>
#include <Utility/ObjCpp.h>
#include <NimbleCommander/Core/Alert.h>
#include <algorithm>

namespace nc::panel::actions {

static constexpr size_t g_OpenManyItemsConfirmThreshold = 50;

bool HasOpenablePanelItem(PanelController *_target)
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
    return HasOpenablePanelItem(_target) || !LocalParentForDotDot(_target.view.item).empty();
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
    return HasOpenablePanelItem(_target);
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
    OpenPanelItems(entries, _target, m_FileOpener);
}

static bool ConfirmOpeningManyItems(size_t _count, PanelController *_target)
{
    if( _count <= g_OpenManyItemsConfirmThreshold )
        return true;
    NCAlert *const alert = [[NCAlert alloc] init];
    alert.messageText = [NSString
        stringWithFormat:NSLocalizedString(@"Are you sure you want to open %zu items?",
                                           "Confirmation dialog title when opening many selected items at once"),
                         _count];
    alert.informativeText = NSLocalizedString(@"Opening a large number of items at once may slow down your Mac.",
                                              "Confirmation dialog body when opening many selected items at once");
    [alert addButtonWithTitle:NSLocalizedString(@"Open", "Confirm button when opening many items")];
    [alert addButtonWithTitle:NSLocalizedString(@"Cancel", "")];
    (void)_target;
    return [alert runModal] == NSAlertFirstButtonReturn;
}

void OpenPanelItems(const std::vector<VFSListingItem> &_items,
                    PanelController *_target,
                    FileOpener &_file_opener,
                    std::string_view _with_app_at_path)
{
    if( _items.empty() )
        return;

    if( _items.size() > 1 ) {
        if( !ConfirmOpeningManyItems(_items.size(), _target) )
            return;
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
        if( item.IsDotDot() && !_with_app_at_path.empty() ) {
            if( const auto parent = LocalParentForDotDot(item); !parent.empty() )
                _file_opener.Open(parent, item.Host(), _target, _with_app_at_path);
            return;
        }
        const std::string path = item.IsDotDot() ? item.Directory() : item.Path();
        _file_opener.Open(path, item.Host(), _target, _with_app_at_path);
    }
}

context::OpenFileWithDefaultHandler::OpenFileWithDefaultHandler(const std::vector<VFSListingItem> &_items,
                                                                FileOpener &_file_opener)
    : m_Items(_items), m_FileOpener(_file_opener)
{
}

bool context::OpenFileWithDefaultHandler::Predicate([[maybe_unused]] PanelController *_target) const
{
    if( m_Items.empty() )
        return false;
    const auto &first_listing = m_Items.front().Listing();
    if( first_listing->HasCommonHost() && first_listing->Host()->IsNativeFS() &&
        std::ranges::all_of(m_Items, [&](const auto &_i) { return _i.Listing() == first_listing; }) ) {
        return true;
    }

    const auto has_reg_files = std::ranges::any_of(m_Items, [](auto &_i) { return _i.IsReg(); });
    if( has_reg_files )
        return true;

    const auto all_are_native = std::ranges::all_of(m_Items, [](auto &_i) { return _i.Host()->IsNativeFS(); });
    return all_are_native;
}

void context::OpenFileWithDefaultHandler::Perform(PanelController *_target, id /*_sender*/) const
{
    OpenPanelItems(m_Items, _target, m_FileOpener);
}

} // namespace nc::panel::actions
