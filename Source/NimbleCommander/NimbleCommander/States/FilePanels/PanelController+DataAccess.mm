// Copyright (C) 2013-2024 Michael Kazakov. Subject to GNU General Public License version 3.
#include <Base/CommonPaths.h>
#include "PanelController.h"
#include <Panel/PanelDataItemVolatileData.h>
#include <Panel/PanelData.h>
#include "PanelView.h"
#include <Utility/PathManip.h>
#include <VFS/VFS.h>

@implementation PanelController (DataAccess)

- (std::string)currentFocusedEntryFilename
{
    if( !self.view )
        return "";

    if( auto item = self.view.item )
        return std::string{item.Filename()};

    return "";
}

- (std::string)currentFocusedEntryPath
{
    if( !self.view )
        return "";

    return self.data.FullPathForEntry(self.data.RawIndexForSortIndex(self.view.curpos));
}

- (std::vector<std::string>)selectedEntriesOrFocusedEntryFilenames
{
    if( !self.view )
        return {};

    if( self.data.Stats().selected_entries_amount )
        return self.data.SelectedEntriesFilenames();

    auto item = self.view.item;
    if( item && !item.IsDotDot() )
        return std::vector<std::string>{std::string{item.Filename()}};

    return {};
}

- (std::vector<unsigned>)selectedEntriesOrFocusedEntryIndeces
{
    auto &d = self.data;
    std::vector<unsigned> inds;
    if( const auto selected_amount = d.Stats().selected_entries_amount; selected_amount > 0 ) {
        inds.reserve(selected_amount);
        for( auto ind : d.SortedDirectoryEntries() ) {
            if( !d.VolatileDataAtRawPosition(ind).is_selected() )
                continue;
            auto e = d.EntryAtRawPosition(ind);
            if( !e || e.IsDotDot() )
                continue;
            inds.emplace_back(ind);
        }
    }

    if( inds.empty() ) {
        if( !self.view || !self.view.item || self.view.item.IsDotDot() || self.view.curpos < 0 )
            return {};

        auto i = d.RawIndexForSortIndex(self.view.curpos);
        if( i < 0 )
            return {};

        inds.emplace_back(static_cast<unsigned>(i));
    }
    return inds;
}

- (std::vector<VFSListingItem>)selectedEntriesOrFocusedEntry
{
    auto &d = self.data;
    std::vector<VFSListingItem> items;
    if( const auto selected_amount = d.Stats().selected_entries_amount; selected_amount > 0 ) {
        items.reserve(selected_amount);
        for( unsigned ind : d.SortedDirectoryEntries() )
            if( d.VolatileDataAtRawPosition(ind).is_selected() )
                if( VFSListingItem e = d.EntryAtRawPosition(ind) )
                    items.emplace_back(std::move(e));
    }

    if( items.empty() && self.view )
        if( auto e = d.EntryAtSortPosition(self.view.curpos) )
            if( !e.IsDotDot() )
                items.emplace_back(std::move(e));
    return items;
}

- (std::vector<VFSListingItem>)selectedEntriesOrFocusedEntryWithDotDot
{
    auto &d = self.data;
    std::vector<VFSListingItem> items;
    if( const auto selected_amount = d.Stats().selected_entries_amount; selected_amount > 0 ) {
        items.reserve(selected_amount);
        for( auto ind : d.SortedDirectoryEntries() )
            if( d.VolatileDataAtRawPosition(ind).is_selected() )
                if( auto e = d.EntryAtRawPosition(ind) )
                    items.emplace_back(std::move(e));
    }

    if( items.empty() && self.view )
        if( auto e = d.EntryAtSortPosition(self.view.curpos) )
            items.emplace_back(std::move(e));
    return items;
}

- (std::vector<std::string>)selectedEntriesOrFocusedEntryFilenamesWithDotDot
{
    if( !self.view )
        return {};

    if( self.data.Stats().selected_entries_amount )
        return self.data.SelectedEntriesFilenames();

    if( auto item = self.view.item )
        return std::vector<std::string>{std::string{item.Filename()}};

    return {};
}

- (std::string)currentDirectoryPath
{
    if( self.isFlatView )
        return self.flatViewRoot; // the flat listing spans nested directories, the root is the anchor
    return self.data.DirectoryPathWithTrailingSlash();
}

- (const VFSHostPtr &)vfs
{
    if( self.isFlatView && self.flatViewHost != nullptr )
        return self.flatViewHost;
    return self.data.Host();
}

- (std::string)expandPath:(const std::string &)_ref
{
    auto &listing = self.data.Listing();
    if( listing.HasCommonHost() && listing.Host()->IsNativeFS() ) {
        return nc::utility::PathManip::Expand(_ref, nc::base::CommonPaths::Home(), self.currentDirectoryPath);
    }
    else {
        return nc::utility::PathManip::Expand(_ref, "/", self.currentDirectoryPath);
    }
}

@end
