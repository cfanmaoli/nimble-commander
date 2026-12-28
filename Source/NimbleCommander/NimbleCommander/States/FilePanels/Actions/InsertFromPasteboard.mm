// Copyright (C) 2017-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include <VFS/Native.h>
#include <Utility/PathManip.h>
#include "../PanelController.h"
#include "../PanelAux.h"
#include "../MainWindowFilePanelState.h"
#include "InsertFromPasteboard.h"
#include "../Helpers/Pasteboard.h"
#include <Operations/Copying.h>
#include "../../MainWindowController.h"
#include <Utility/URLSecurityScopedResourceGuard.h>
#include <Base/dispatch_cpp.h>
#include <memory>
#include <numeric>
#include <pstld/pstld.h>

namespace nc::panel::actions {

static NSArray<NSURL *> *FetchFileURLsFromPasteboard(NSPasteboard *_pasteboard)
{
    static NSArray *const classes = @[NSURL.class];
    static NSDictionary *const options = @{NSPasteboardURLReadingFileURLsOnlyKey: @YES};
    return [_pasteboard readObjectsForClasses:classes options:options];
}

static bool PasteboardHasFileURLs()
{
    return [NSPasteboard.generalPasteboard availableTypeFromArray:@[NSPasteboardTypeFileURL]] != nil;
}

static void EnqueuePasteOrMove(PanelController *_target,
                               const std::string &_dest_dir,
                               const VFSHostPtr &_dest_vfs,
                               bool _paste,
                               std::vector<VFSListingItem> _items,
                               NSArray<NSURL *> *_urls,
                               bool _holds_written_urls,
                               std::shared_ptr<nc::utility::URLSecurityScopedResourceGuard> _guard)
{
    if( _items.empty() || _target == nil || !_dest_vfs || !_dest_vfs->IsWritableAtPath(_dest_dir) )
        return;

    auto opts = MakeDefaultFileCopyOptions();
    opts.docopy = _paste;
    __weak PanelController *wpc = _target;
    const auto op = std::make_shared<nc::ops::Copying>(std::move(_items), _dest_dir, _dest_vfs, opts);
    if( !_holds_written_urls && _urls != nil )
        op->SetPreflight([urls = _urls](const VFSCancelChecker &_cancel_checker) {
            return PasteboardSupport::CoordinateReading(urls, _cancel_checker);
        });
    op->ObserveUnticketed(nc::ops::Operation::NotifyAboutFinish, [wpc, guard = std::move(_guard)] {
        dispatch_to_main_queue([wpc] {
            if( PanelController *const pc = wpc )
                [pc refreshPanel];
        });
    });
    [_target.mainWindowController enqueueOperation:op];
}

static void PasteOrMove(PanelController *_target, bool _paste, vfs::NativeHost &_native_host)
{
    // check if we're on uniform panel with a writeable VFS
    if( !_target.isUniform || !_target.vfs->IsWritableAtPath(_target.currentDirectoryPath) )
        return;

    // Snapshot destination directory and host before any async work so user navigation cannot drift it.
    const std::string dest_dir = _target.currentDirectoryPath;
    const VFSHostPtr dest_vfs = _target.vfs;
    NSPasteboard *const pb = NSPasteboard.generalPasteboard;

    // Single locked snapshot check avoids TOCTOU between HoldsWrittenURLs and TakeWrittenItemsSnapshot.
    if( auto snapshot = PasteboardSupport::TakeWrittenItemsSnapshot(pb); !snapshot.empty() ) {
        EnqueuePasteOrMove(_target, dest_dir, dest_vfs, _paste, std::move(snapshot), nil, true, nullptr);
        return;
    }

    NSArray<NSURL *> *const urls = FetchFileURLsFromPasteboard(pb);
    if( urls.count == 0 )
        return;

    NSMutableArray<NSURL *> *const candidate_urls_mut = [[NSMutableArray alloc] initWithCapacity:urls.count];
    std::vector<std::string> paths;
    paths.reserve(urls.count);
    for( NSURL *const url : urls ) {
        if( !url.isFileURL )
            continue;
        const char *const path = url.fileSystemRepresentation;
        if( path != nullptr && path[0] != '\0' ) {
            paths.emplace_back(path);
            [candidate_urls_mut addObject:url];
        }
    }
    if( paths.empty() )
        return;

    NSArray<NSURL *> *const candidate_urls = [candidate_urls_mut copy];
    auto guard = std::make_shared<nc::utility::URLSecurityScopedResourceGuard>(candidate_urls);
    const auto host = _native_host.SharedPtr();
    __weak PanelController *wpc = _target;

    dispatch_to_background([paths = std::move(paths),
                            host,
                            wpc,
                            dest_dir,
                            dest_vfs,
                            _paste,
                            candidate_urls,
                            guard = std::move(guard)]() mutable {
        const size_t n = paths.size();
        std::vector<VFSListingPtr> listings(n);
        auto fetch_one = [&](size_t _idx) {
            if( const auto listing = host->FetchSingleItemListing(paths[_idx], 0) )
                listings[_idx] = *listing;
        };
        if( n >= 16 ) {
            std::vector<size_t> indices(n);
            for( size_t i = 0; i < n; ++i )
                indices[i] = i;
            pstld::for_each(indices.begin(), indices.end(), fetch_one);
        }
        else {
            for( size_t i = 0; i < n; ++i )
                fetch_one(i);
        }

        std::vector<VFSListingItem> items;
        items.reserve(n);
        NSMutableArray<NSURL *> *const accepted_urls_mut = [[NSMutableArray alloc] initWithCapacity:n];
        for( size_t i = 0; i < n; ++i ) {
            if( listings[i] && listings[i]->Count() == 1 ) {
                items.emplace_back(listings[i]->Item(0));
                [accepted_urls_mut addObject:candidate_urls[i]];
            }
        }
        if( items.empty() )
            return;

        NSArray<NSURL *> *const accepted_urls = [accepted_urls_mut copy];
        dispatch_to_main_queue(
            [wpc, dest_dir, dest_vfs, _paste, items = std::move(items), accepted_urls, guard]() mutable {
                if( PanelController *const pc = wpc )
                    EnqueuePasteOrMove(
                        pc, dest_dir, dest_vfs, _paste, std::move(items), accepted_urls, false, std::move(guard));
            });
    });
}

PasteFromPasteboard::PasteFromPasteboard(nc::vfs::NativeHost &_native_host) : m_NativeHost(_native_host)
{
}

bool PasteFromPasteboard::Predicate(PanelController *_target) const
{
    return _target.isUniform && _target.vfs->IsWritableAtPath(_target.currentDirectoryPath) && PasteboardHasFileURLs();
}

void PasteFromPasteboard::Perform(PanelController *_target, [[maybe_unused]] id _sender) const
{
    PasteOrMove(_target, true, m_NativeHost);
}

MoveFromPasteboard::MoveFromPasteboard(nc::vfs::NativeHost &_native_host) : m_NativeHost(_native_host)
{
}

bool MoveFromPasteboard::Predicate(PanelController *_target) const
{
    return _target.isUniform && _target.vfs->IsWritableAtPath(_target.currentDirectoryPath) && PasteboardHasFileURLs();
}

void MoveFromPasteboard::Perform(PanelController *_target, [[maybe_unused]] id _sender) const
{
    PasteOrMove(_target, false, m_NativeHost);
}

}; // namespace nc::panel::actions
