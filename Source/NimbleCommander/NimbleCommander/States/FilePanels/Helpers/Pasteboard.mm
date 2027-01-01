// Copyright (C) 2017-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "Pasteboard.h"
#include <VFS/VFS.h>
#include <Panel/Log.h>
#include <Utility/StringExtras.h>
#include <algorithm>
#include <cerrno>
#include <chrono>
#include <condition_variable>
#include <memory>
#include <mutex>
#include <optional>

namespace nc::panel {

using namespace std::literals;

namespace {

struct WrittenPasteboardState {
    std::mutex mutex;
    std::optional<NSInteger> general_change_count;
    std::vector<VFSListingItem> general_items;
    NSString *other_name = nil;
    NSInteger other_change_count = 0;
    std::vector<VFSListingItem> other_items;
};

WrittenPasteboardState &WrittenState()
{
    static auto *const state = new WrittenPasteboardState;
    return *state;
}

} // namespace

bool PasteboardSupport::WriteURLSPBoard(const std::vector<VFSListingItem> &_items, NSPasteboard *_pasteboard)
{
    if( !_pasteboard )
        return false;

    std::vector<VFSListingItem> native_items;
    native_items.reserve(_items.size());
    const auto urls = [[NSMutableArray alloc] initWithCapacity:_items.size()];
    @autoreleasepool {
        for( const auto &i : _items ) {
            if( i.Host()->IsNativeFS() ) {
                const std::string path = i.Path();
                if( NSURL *const url = [NSURL fileURLWithFileSystemRepresentation:path.c_str()
                                                                      isDirectory:i.IsDir()
                                                                    relativeToURL:nil] ) {
                    [urls addObject:url];
                    native_items.push_back(i);
                }
            }
        }
    }

    if( urls.count == 0 )
        return false;

    [_pasteboard clearContents];
    if( ![_pasteboard writeObjects:urls] )
        return false;

    auto &state = WrittenState();
    const std::lock_guard lock{state.mutex};
    if( [_pasteboard.name isEqualToString:NSPasteboardNameGeneral] ) {
        state.general_change_count = _pasteboard.changeCount;
        state.general_items = std::move(native_items);
    }
    else {
        state.other_name = _pasteboard.name;
        state.other_change_count = _pasteboard.changeCount;
        state.other_items = std::move(native_items);
    }
    return true;
}

bool PasteboardSupport::HoldsWrittenURLs(NSPasteboard *_pasteboard)
{
    if( !_pasteboard )
        return false;
    auto &state = WrittenState();
    const std::lock_guard lock{state.mutex};
    if( [_pasteboard.name isEqualToString:NSPasteboardNameGeneral] ) {
        if( state.general_change_count.has_value() && _pasteboard.changeCount == *state.general_change_count )
            return true;
        state.general_change_count.reset();
        state.general_items.clear();
        return false;
    }
    if( state.other_name != nil && [_pasteboard.name isEqualToString:state.other_name] &&
        _pasteboard.changeCount == state.other_change_count ) {
        return true;
    }
    state.other_name = nil;
    state.other_change_count = 0;
    state.other_items.clear();
    return false;
}

std::vector<VFSListingItem> PasteboardSupport::TakeWrittenItemsSnapshot(NSPasteboard *_pasteboard)
{
    if( !_pasteboard )
        return {};
    auto &state = WrittenState();
    const std::lock_guard lock{state.mutex};
    if( [_pasteboard.name isEqualToString:NSPasteboardNameGeneral] ) {
        if( state.general_change_count.has_value() && _pasteboard.changeCount == *state.general_change_count )
            return state.general_items;
        state.general_change_count.reset();
        state.general_items.clear();
        return {};
    }
    if( state.other_name != nil && [_pasteboard.name isEqualToString:state.other_name] &&
        _pasteboard.changeCount == state.other_change_count ) {
        return state.other_items;
    }
    state.other_name = nil;
    state.other_change_count = 0;
    state.other_items.clear();
    return {};
}

static bool IsCancellation(NSError *_error)
{
    return [_error.domain isEqualToString:NSCocoaErrorDomain] && _error.code == NSUserCancelledError;
}

// Waits until a coordinated read of the items is granted, i.e. until their presenters have relinquished them.
static bool WaitForCoordinatedReading(NSArray<NSURL *> *_urls, const VFSCancelChecker &_cancel_checker)
{
    if( _cancel_checker != nullptr && _cancel_checker() )
        return false;
    if( _urls.count == 0 )
        return true;

    static NSOperationQueue *const queue = [] {
        NSOperationQueue *const q = [[NSOperationQueue alloc] init];
        q.name = @"io.github.cfanmaoli.NCFork.coordinated-reading";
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

static bool HasRequiredMetadata(NSDictionary<NSURLResourceKey, id> *_values)
{
    if( _values == nil )
        return false;
    if( _values[NSURLIsRegularFileKey] == nil || _values[NSURLIsDirectoryKey] == nil ||
        _values[NSURLIsSymbolicLinkKey] == nil )
        return false;
    if( [_values[NSURLIsRegularFileKey] boolValue] && _values[NSURLFileSizeKey] == nil )
        return false;
    if( [_values[NSURLIsDirectoryKey] boolValue] && ![_values[NSURLIsSymbolicLinkKey] boolValue] &&
        _values[NSURLVolumeIsLocalKey] == nil )
        return false;
    return true;
}

static bool IsSkippableEnumerationError(NSError *_error)
{
    NSError *err = _error;
    for( int depth = 0; err != nil && depth < 8; ++depth ) {
        if( [err.domain isEqualToString:NSCocoaErrorDomain] &&
            (err.code == NSFileReadNoPermissionError || err.code == NSFileReadNoSuchFileError) )
            return true;
        if( [err.domain isEqualToString:NSPOSIXErrorDomain] &&
            (err.code == EACCES || err.code == EPERM || err.code == ENOENT) )
            return true;
        const id underlying = err.userInfo[NSUnderlyingErrorKey];
        err = [underlying isKindOfClass:NSError.class] ? static_cast<NSError *>(underlying) : nil;
    }
    return false;
}

static bool FindEmptyFiles(NSURL *_directory, NSMutableArray<NSURL *> *_found, const VFSCancelChecker &_cancel_checker)
{
    static NSArray<NSURLResourceKey> *const keys =
        @[NSURLIsRegularFileKey, NSURLIsDirectoryKey, NSURLIsSymbolicLinkKey, NSURLFileSizeKey, NSURLVolumeIsLocalKey];
    __block bool enumeration_failed = false;
    NSDirectoryEnumerator<NSURL *> *const enumerator =
        [NSFileManager.defaultManager enumeratorAtURL:_directory
                           includingPropertiesForKeys:keys
                                              options:0
                                         errorHandler:^BOOL(NSURL *_url, NSError *_error) {
                                           if( IsSkippableEnumerationError(_error) ) {
                                               Log::Warn("Skipping unreadable or vanished entry during coordinated "
                                                         "reading scan ({}): {}",
                                                         _url.path.UTF8String ?: "",
                                                         _error.description.UTF8String ?: "");
                                               return YES;
                                           }
                                           Log::Warn("Could not enumerate entry during coordinated reading scan ({}): "
                                                     "{}",
                                                     _url.path.UTF8String ?: "",
                                                     _error.description.UTF8String ?: "");
                                           enumeration_failed = true;
                                           return NO;
                                         }];
    for( NSURL *const url in enumerator ) {
        @autoreleasepool {
            if( _cancel_checker != nullptr && _cancel_checker() )
                return false;
            NSError *err = nil;
            NSDictionary<NSURLResourceKey, id> *const values = [url resourceValuesForKeys:keys error:&err];
            if( !HasRequiredMetadata(values) ) {
                if( err == nil )
                    [url checkResourceIsReachableAndReturnError:&err];
                if( IsSkippableEnumerationError(err) ) {
                    Log::Warn("Skipping entry with unavailable metadata during coordinated reading scan ({}): {}",
                              url.path.UTF8String ?: "",
                              err.description.UTF8String ?: "");
                    continue;
                }
                Log::Warn("Could not inspect nested entry for coordinated reading ({}): {}",
                          url.path.UTF8String ?: "",
                          err ? err.description.UTF8String : "incomplete metadata");
                return false;
            }
            if( [values[NSURLIsSymbolicLinkKey] boolValue] )
                continue;
            if( [values[NSURLIsDirectoryKey] boolValue] && ![values[NSURLVolumeIsLocalKey] boolValue] ) {
                [enumerator skipDescendants];
                continue;
            }
            if( [values[NSURLIsRegularFileKey] boolValue] && [values[NSURLFileSizeKey] unsignedLongLongValue] == 0 )
                [_found addObject:url];
        }
    }
    return !enumeration_failed;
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
        if( _cancel_checker != nullptr && _cancel_checker() )
            return false;
        if( !url.isFileURL )
            continue;
        NSError *err = nil;
        NSDictionary<NSURLResourceKey, id> *const values = [url resourceValuesForKeys:keys error:&err];
        if( !HasRequiredMetadata(values) ) {
            if( err == nil )
                [url checkResourceIsReachableAndReturnError:&err];
            if( IsSkippableEnumerationError(err) ) {
                Log::Warn("Skipping entry with unavailable metadata during coordinated reading ({}): {}",
                          url.path.UTF8String ?: "",
                          err.description.UTF8String ?: "");
                continue;
            }
            Log::Warn("Could not inspect entry for coordinated reading ({}): {}",
                      url.path.UTF8String ?: "",
                      err ? err.description.UTF8String : "incomplete metadata");
            return false;
        }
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

    constexpr NSUInteger max_batch = 256;
    for( NSUInteger first = 0; first < files.count; ) {
        const NSUInteger count = std::min(max_batch, files.count - first);
        if( !WaitForCoordinatedReading([files subarrayWithRange:NSMakeRange(first, count)], _cancel_checker) )
            return false;
        first += count;
    }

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
        batch = std::chrono::steady_clock::now() - started < 100ms ? std::min<NSUInteger>(batch * 2, max_batch) : 1;
    }
    return true;
}

} // namespace nc::panel
