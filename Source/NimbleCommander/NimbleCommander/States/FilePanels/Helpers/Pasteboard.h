// Copyright (C) 2017-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once

#include <Cocoa/Cocoa.h>
#include <VFS/VFS.h>

namespace nc::panel {

struct PasteboardSupport {

    static bool WriteURLSPBoard(const std::vector<VFSListingItem> &_items, NSPasteboard *_pasteboard);

    // Tells whether the pasteboard still holds the URLs put there by WriteURLSPBoard.
    static bool HoldsWrittenURLs(NSPasteboard *_pasteboard);

    // Returns the in-process listing snapshot written by WriteURLSPBoard if `_pasteboard` still
    // matches the recorded change count, otherwise an empty vector.
    static std::vector<VFSListingItem> TakeWrittenItemsSnapshot(NSPasteboard *_pasteboard);

    // Waits for the apps presenting the files to provide their actual contents, e.g. RDP clients put empty
    // placeholders onto the pasteboard and fill them only once asked for a coordinated read.
    // Blocks the calling thread, returns false if cancelled.
    static bool CoordinateReading(NSArray<NSURL *> *_urls, const VFSCancelChecker &_cancel_checker);
};

} // namespace nc::panel
