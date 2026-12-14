// Copyright (C) 2017-2020 Michael Kazakov. Subject to GNU General Public License version 3.
#include "CopyToPasteboard.h"
#include "../PanelController.h"
#include "../Helpers/Pasteboard.h"
#include <Panel/PanelData.h>
#include "../PanelView.h"
#include <VFS/VFS.h>

// TODO: move localizable string to a new file. FilePanelsContextMenu.string was a bad idea!

namespace nc::panel::actions {

bool CopyToPasteboard::Predicate(PanelController *_target) const
{
    const auto &data = _target.data;
    if( data.Stats().selected_entries_amount == 0 ) {
        const auto item = _target.view.item;
        return item && item.Host()->IsNativeFS();
    }
    if( data.Listing().HasCommonHost() )
        return data.Listing().Host()->IsNativeFS();

    for( const unsigned ind : data.SortedDirectoryEntries() ) {
        if( data.VolatileDataAtRawPosition(ind).is_selected() ) {
            if( const auto item = data.EntryAtRawPosition(ind); item && item.Host()->IsNativeFS() )
                return true;
        }
    }
    return false;
}

bool CopyToPasteboard::ValidateMenuItem(PanelController *_target, NSMenuItem *_item) const
{
    const auto &stats = _target.data.Stats();
    if( stats.selected_entries_amount > 0 ) {
        _item.title = [NSString
            stringWithFormat:NSLocalizedStringFromTable(@"Copy %d Items", @"FilePanelsContextMenu", "Copy many items"),
                             stats.selected_entries_amount];
    }
    else {
        if( const auto item = _target.view.item ) {
            _item.title =
                [NSString stringWithFormat:NSLocalizedStringFromTable(
                                               @"Copy \u201c%@\u201d", @"FilePanelsContextMenu", "Copy one item"),
                                           item.DisplayNameNS()];
        }
        else
            _item.title = @"";
    }
    return Predicate(_target);
}

void CopyToPasteboard::PerformWithItems(const std::vector<VFSListingItem> &_items)
{
    if( !PasteboardSupport::WriteURLSPBoard(_items, NSPasteboard.generalPasteboard) )
        NSBeep();
}

void CopyToPasteboard::Perform(PanelController *_target, id /*_sender*/) const
{
    PerformWithItems(_target.selectedEntriesOrFocusedEntryWithDotDot);
}

context::CopyToPasteboard::CopyToPasteboard(const std::vector<VFSListingItem> &_items) : m_Items(_items)
{
    if( _items.empty() )
        throw std::invalid_argument("CopyToPasteboard was made with empty items set");
}

bool context::CopyToPasteboard::Predicate([[maybe_unused]] PanelController *_target) const
{
    for( const auto &item : m_Items )
        if( item.Host()->IsNativeFS() )
            return true;
    return false;
}

bool context::CopyToPasteboard::ValidateMenuItem(PanelController *_target, NSMenuItem *_item) const
{
    if( m_Items.size() > 1 )
        _item.title = [NSString
            stringWithFormat:NSLocalizedStringFromTable(@"Copy %lu Items", @"FilePanelsContextMenu", "Copy many items"),
                             m_Items.size()];
    else
        _item.title = [NSString stringWithFormat:NSLocalizedStringFromTable(
                                                     @"Copy \u201c%@\u201d", @"FilePanelsContextMenu", "Copy one item"),
                                                 m_Items.front().DisplayNameNS()];
    return Predicate(_target);
}

void context::CopyToPasteboard::Perform([[maybe_unused]] PanelController *_target, id /*_sender*/) const
{
    PerformWithItems(m_Items);
}

} // namespace nc::panel::actions
