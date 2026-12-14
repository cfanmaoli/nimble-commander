// Copyright (C) 2017-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "Pasteboard.h"
#include <VFS/VFS.h>
#include <Utility/StringExtras.h>

namespace nc::panel {

bool PasteboardSupport::WriteURLSPBoard(const std::vector<VFSListingItem> &_items, NSPasteboard *_pasteboard)
{
    if( !_pasteboard )
        return false;

    const auto urls = [[NSMutableArray alloc] initWithCapacity:_items.size()];
    for( const auto &i : _items ) {
        if( i.Host()->IsNativeFS() ) {
            const std::string path = i.Path();
            if( NSURL *const url = [NSURL fileURLWithFileSystemRepresentation:path.c_str()
                                                                  isDirectory:i.IsDir()
                                                                relativeToURL:nil] ) {
                [urls addObject:url];
            }
        }
    }

    if( urls.count == 0 )
        return false;

    [_pasteboard clearContents];
    return [_pasteboard writeObjects:urls];
}

} // namespace nc::panel
