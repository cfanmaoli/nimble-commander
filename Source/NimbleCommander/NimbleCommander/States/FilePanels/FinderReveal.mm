// Copyright (C) 2013-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "FinderReveal.h"
#include <Utility/PathManip.h>
#import <AppKit/AppKit.h>
#include <algorithm>

namespace nc::panel {

std::string_view LocalParentForDotDot(const VFSListingItem &_item)
{
    if( !_item || !_item.IsDotDot() || !_item.Host()->IsNativeFS() )
        return {};
    const std::string_view directory = _item.Directory();
    return utility::PathManip::IsAbsolute(directory) ? utility::PathManip::Parent(directory) : std::string_view{};
}

bool CanRevealInFinder(std::span<const VFSListingItem> _items)
{
    if( _items.empty() || _items.size() > kMaxRevealInFinderItems )
        return false;
    return std::ranges::all_of(_items, [](const auto &_item) {
        return _item && _item.Host()->IsNativeFS() && (!_item.IsDotDot() || !LocalParentForDotDot(_item).empty());
    });
}

void RevealInFinder(std::span<const VFSListingItem> _items)
{
    if( !CanRevealInFinder(_items) )
        return;
    NSMutableArray<NSURL *> *const urls = [NSMutableArray arrayWithCapacity:_items.size()];
    for( const auto &item : _items ) {
        const auto path = item.IsDotDot() ? std::string{LocalParentForDotDot(item)} : item.Path();
        [urls addObject:[NSURL fileURLWithFileSystemRepresentation:path.c_str()
                                                       isDirectory:item.IsDir()
                                                     relativeToURL:nil]];
    }
    [NSWorkspace.sharedWorkspace activateFileViewerSelectingURLs:urls];
}

} // namespace nc::panel
