// Copyright (C) 2013-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "FinderReveal.h"
#include <Base/dispatch_cpp.h>
#include <Utility/PathManip.h>
#import <AppKit/AppKit.h>
#include <algorithm>
#include <chrono>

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
    auto perform = [urls] {
        // Call Finder's built-in reveal service directly (matching AppKit's native path when
        // NSFileViewer is unset) so NSFileViewer overrides never redirect or downgrade to openURLs:.
        NSPasteboard *const pb = [NSPasteboard pasteboardWithUniqueName];
        [pb clearContents];
        [pb writeObjects:urls];
        const BOOL ok = NSPerformService(@"Finder/Reveal", pb);
        dispatch_to_main_queue_after(std::chrono::seconds{30}, [pb] { [pb releaseGlobally]; });
        if( ok )
            return;

        NSURL *const finder_url =
            [NSWorkspace.sharedWorkspace URLForApplicationWithBundleIdentifier:@"com.apple.finder"];
        if( finder_url == nil )
            return;
        NSMutableOrderedSet<NSURL *> *const parent_urls = [NSMutableOrderedSet orderedSetWithCapacity:urls.count];
        for( NSURL *const url in urls ) {
            if( NSURL *const parent = url.URLByDeletingLastPathComponent )
                [parent_urls addObject:parent];
        }
        if( parent_urls.count == 0 )
            return;
        [NSWorkspace.sharedWorkspace openURLs:parent_urls.array
                         withApplicationAtURL:finder_url
                                configuration:NSWorkspaceOpenConfiguration.configuration
                            completionHandler:nil];
    };
    if( NSThread.isMainThread )
        perform();
    else
        dispatch_to_main_queue(std::move(perform));
}

} // namespace nc::panel
