// Copyright (C) 2017-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "Pasteboard.h"
#include <VFS/VFS.h>
#include <Panel/Log.h>
#include <Utility/StringExtras.h>
#include <algorithm>
#include <chrono>
#include <condition_variable>
#include <memory>
#include <mutex>

namespace nc::panel {

using namespace std::literals;

static NSString *g_WrittenPasteboardName = nil;
static NSInteger g_WrittenChangeCount = 0;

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
    if( ![_pasteboard writeObjects:urls] )
        return false;

    g_WrittenPasteboardName = _pasteboard.name;
    g_WrittenChangeCount = _pasteboard.changeCount;
    return true;
}

bool PasteboardSupport::HoldsWrittenURLs(NSPasteboard *_pasteboard)
{
    return g_WrittenPasteboardName != nil && [_pasteboard.name isEqualToString:g_WrittenPasteboardName] &&
           _pasteboard.changeCount == g_WrittenChangeCount;
}

static bool IsCancellation(NSError *_error)
{
    return [_error.domain isEqualToString:NSCocoaErrorDomain] && _error.code == NSUserCancelledError;
}

// Waits until a coordinated read of the items is granted, i.e. until their presenters have relinquished them.
static bool WaitForCoordinatedReading(NSArray<NSURL *> *_urls, const VFSCancelChecker &_cancel_checker)
{
    static NSOperationQueue *const queue = [] {
        NSOperationQueue *const q = [[NSOperationQueue alloc] init];
        q.name = @"com.magnumbytes.nimblecommander.coordinated-reading";
        return q;
    }();

    struct State {
        std::mutex mutex;
        std::condition_variable granted_cv;
        bool granted = false;
    };
    const auto state = std::make_shared<State>();

    NSMutableArray<NSFileAccessIntent *> *const intents = [[NSMutableArray alloc] initWithCapacity:_urls.count];
    for( NSURL *const url in _urls )
        [intents addObject:[NSFileAccessIntent readingIntentWithURL:url options:0]];

    NSFileCoordinator *const coordinator = [[NSFileCoordinator alloc] initWithFilePresenter:nil];
    [coordinator coordinateAccessWithIntents:intents
                                       queue:queue
                                  byAccessor:^(NSError *_error) {
                                    (void)coordinator; // keep it alive until the access is granted or cancelled
                                    if( _error != nil && !IsCancellation(_error) )
                                        Log::Warn("Coordinated reading failed: {}", _error.description.UTF8String);
                                    const std::lock_guard lock{state->mutex};
                                    state->granted = true;
                                    state->granted_cv.notify_all();
                                  }];

    std::unique_lock lock{state->mutex};
    while( !state->granted_cv.wait_for(lock, 100ms, [&] { return state->granted; }) ) {
        if( _cancel_checker != nullptr && _cancel_checker() ) {
            lock.unlock();
            [coordinator cancel];
            return false;
        }
    }
    return true;
}

static bool FindEmptyFiles(NSURL *_directory, NSMutableArray<NSURL *> *_found, const VFSCancelChecker &_cancel_checker)
{
    static NSArray<NSURLResourceKey> *const keys = @[NSURLIsRegularFileKey, NSURLFileSizeKey];
    NSDirectoryEnumerator<NSURL *> *const enumerator = [NSFileManager.defaultManager enumeratorAtURL:_directory
                                                                          includingPropertiesForKeys:keys
                                                                                             options:0
                                                                                        errorHandler:nil];
    for( NSURL *const url in enumerator ) {
        @autoreleasepool {
            if( _cancel_checker != nullptr && _cancel_checker() )
                return false;
            NSDictionary<NSURLResourceKey, id> *const values = [url resourceValuesForKeys:keys error:nil];
            if( [values[NSURLIsRegularFileKey] boolValue] && [values[NSURLFileSizeKey] unsignedLongLongValue] == 0 )
                [_found addObject:url];
        }
    }
    return true;
}

bool PasteboardSupport::CoordinateReading(NSArray<NSURL *> *_urls, const VFSCancelChecker &_cancel_checker)
{
    // Empty files can be placeholders, and since only the files get presenters, look for them inside the directories
    // as well. That's skipped on network volumes where traversing is slow and such placeholders aren't expected.
    static NSArray<NSURLResourceKey> *const keys =
        @[NSURLIsRegularFileKey, NSURLIsDirectoryKey, NSURLIsSymbolicLinkKey, NSURLFileSizeKey, NSURLVolumeIsLocalKey];
    NSMutableArray<NSURL *> *const files = [[NSMutableArray alloc] init];
    NSMutableArray<NSURL *> *const placeholders = [[NSMutableArray alloc] init];
    for( NSURL *const url in _urls ) {
        if( !url.isFileURL )
            continue;
        NSDictionary<NSURLResourceKey, id> *const values = [url resourceValuesForKeys:keys error:nil];
        if( [values[NSURLIsRegularFileKey] boolValue] ) {
            if( [values[NSURLFileSizeKey] unsignedLongLongValue] == 0 )
                [placeholders addObject:url];
            else
                [files addObject:url];
        }
        else if( [values[NSURLIsDirectoryKey] boolValue] && ![values[NSURLIsSymbolicLinkKey] boolValue] &&
                 [values[NSURLVolumeIsLocalKey] boolValue] ) {
            if( !FindEmptyFiles(url, placeholders, _cancel_checker) )
                return false;
        }
    }

    if( files.count != 0 && !WaitForCoordinatedReading(files, _cancel_checker) )
        return false;

    // Start with a single placeholder and take more of them at once while the presenters respond quickly. A slow
    // response means that the contents was actually transferred, e.g. by an RDP client, so go back to one at a time
    // to not make it transfer lots of files simultaneously.
    NSUInteger batch = 1;
    for( NSUInteger first = 0; first < placeholders.count; ) {
        const NSUInteger count = std::min(batch, placeholders.count - first);
        const auto started = std::chrono::steady_clock::now();
        if( !WaitForCoordinatedReading([placeholders subarrayWithRange:NSMakeRange(first, count)], _cancel_checker) )
            return false;
        first += count;
        batch = std::chrono::steady_clock::now() - started < 100ms ? std::min<NSUInteger>(batch * 2, 256) : 1;
    }
    return true;
}

} // namespace nc::panel
