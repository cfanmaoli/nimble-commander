// Copyright (C) 2026 NC Fork contributors. Subject to GNU General Public License version 3.
#include "FileCollectorActions.h"
#include "../MainWindowFilePanelState.h"
#include "../PanelController.h"
#include <VFS/VFS.h>
#include <algorithm>

namespace nc::panel::actions {

bool ShowFileCollector::Predicate([[maybe_unused]] MainWindowFilePanelState *_target) const
{
    return _target != nil;
}

bool ShowFileCollector::ValidateMenuItem(MainWindowFilePanelState *_target, NSMenuItem *_item) const
{
    const bool visible = _target != nil && _target.fileCollectorInOppositePanel != nil;
    _item.title = visible ? NSLocalizedString(@"Hide File Collector", "Menu item title for hiding the file collector")
                          : NSLocalizedString(@"Show File Collector", "Menu item title for showing the file collector");
    return Predicate(_target);
}

void ShowFileCollector::Perform(MainWindowFilePanelState *_target, [[maybe_unused]] id _sender) const
{
    [_target toggleFileCollectorInOppositePanel];
}

bool AddToFileCollector::Predicate(PanelController *_target) const
{
    if( _target == nil )
        return false;
    const auto items = _target.selectedEntriesOrFocusedEntry;
    return std::ranges::any_of(items, [](const VFSListingItem &_item) { return !_item.IsDotDot(); });
}

void AddToFileCollector::Perform(PanelController *_target, [[maybe_unused]] id _sender) const
{
    if( _target == nil )
        return;
    const auto items = _target.selectedEntriesOrFocusedEntry;
    if( !items.empty() )
        [_target.state addItemsToFileCollector:items fromPanel:_target];
}

} // namespace nc::panel::actions
