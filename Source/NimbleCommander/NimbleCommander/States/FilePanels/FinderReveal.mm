// Copyright (C) 2013-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "FinderReveal.h"
#import <AppKit/AppKit.h>
#include <algorithm>

namespace nc::panel {

bool CanRevealInFinder(std::span<const VFSListingItem> _items)
{
    return !_items.empty() && std::ranges::all_of(_items, [](const auto &_item) {
        return !_item.IsDotDot() && _item.Host()->IsNativeFS();
    });
}

void RevealInFinder(std::span<const VFSListingItem> _items)
{
    if( !CanRevealInFinder(_items) )
        return;
    NSMutableArray<NSURL *> *const urls = [NSMutableArray arrayWithCapacity:_items.size()];
    for( const auto &item : _items ) {
        const auto path = item.Path();
        [urls addObject:[NSURL fileURLWithFileSystemRepresentation:path.c_str()
                                                       isDirectory:item.IsDir()
                                                     relativeToURL:nil]];
    }
    [NSWorkspace.sharedWorkspace activateFileViewerSelectingURLs:urls];
}

} // namespace nc::panel
