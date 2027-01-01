// Copyright (C) 2017-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "DragReceiver.h"
#include "FilesDraggingSource.h"
#include "PanelController.h"
#include <Panel/PanelData.h>
#include <Panel/Log.h>
#include <NimbleCommander/Bootstrap/Config.h>
#include <Utility/NativeFSManager.h>
#include <Utility/ObjCpp.h>
#include <Utility/PathManip.h>
#include <Utility/StringExtras.h>
#include <Utility/URLSecurityScopedResourceGuard.h>
#include "PanelAux.h"
#include "Helpers/Pasteboard.h"
#include <Operations/Linkage.h>
#include <Operations/Copying.h>
#include <Operations/Operation.h>
#include <Base/UnorderedUtil.h>
#include <Base/dispatch_cpp.h>
#include <ankerl/unordered_dense.h>
#include <atomic>
#include <cerrno>
#include <mutex>
#include <numeric>
#include <optional>
#include <pstld/pstld.h>
#include <sys/stat.h>
#include <NimbleCommander/Core/Alert.h>
#include "../MainWindowController.h"
#include <VFS/Native.h>
#include <map>
#include <filesystem>
#include <expected>
#include <iostream>
#include <algorithm>
#include <unordered_set>

namespace nc::panel {

using namespace std::literals;

static void UpdateValidDropNumber(id<NSDraggingInfo> _dragging, int _valid_number, NSDragOperation _operation);
static bool DraggingIntoFoldersAllowed() noexcept;
static void PrintDragOperations(NSDragOperation _op);
static std::vector<VFSListingItem> ExtractListingItems(FilesDraggingSource *_source);
static NSArray<NSURL *> *ExtractURLs(NSPasteboard *_source);
static NSArray<NSURL *> *ExtractURLsCached(id<NSDraggingInfo> _dragging);
static int CountItemsWithPromiseTypes(id<NSDraggingInfo> _sender);
static NSArray<NSString *> *PromiseUTIs();
static bool HasPromiseTypes(NSPasteboard *_pb);
static NSString *URLs_Promise_UTI();
static NSString *URLs_UTI();
static std::expected<std::vector<VFSListingItem>, Error> FetchListingItems(NSArray<NSURL *> *_input, VFSHost &_host);
static std::expected<std::vector<VFSListingItem>, Error> FetchListingItems(const std::vector<std::string> &_paths,
                                                                           VFSHost &_host);
static std::vector<std::string> ExtractFileSystemPaths(NSArray<NSURL *> *_urls,
                                                       NSMutableArray<NSURL *> *_accepted_urls = nil);

static void AddPanelRefreshIfNecessary(PanelController *_target, ops::Operation &_operation);
static void AddPanelRefreshIfNecessary(PanelController *_target, PanelController *_source, ops::Operation &_operation);
static void EnqueueSymlinkOperations(PanelController *_target,
                                     const std::vector<VFSListingItem> &_files,
                                     const vfs::VFSPath &_destination,
                                     const std::shared_ptr<utility::URLSecurityScopedResourceGuard> &_guard);

DragReceiver::DragReceiver(PanelController *_target,
                           id<NSDraggingInfo> _dragging,
                           int _dragging_over_index,
                           nc::utility::NativeFSManager &_native_fs_man,
                           nc::vfs::NativeHost &_native_host,
                           bool _shield_subfolders,
                           std::optional<bool> _allow_dragging_into_folders)
    : m_Target(_target), m_Dragging(_dragging), m_DraggingOverIndex(_dragging_over_index),
      m_ShieldSubfolders(_shield_subfolders), m_AllowDraggingIntoFoldersOverride(_allow_dragging_into_folders),
      m_NativeFSManager(_native_fs_man), m_NativeHost(_native_host)
{
    if( !m_Target || !m_Dragging )
        throw std::invalid_argument("DragReceiver can't accept nil arguments");

    m_DraggingOperationsMask = m_Dragging.draggingSourceOperationMask;
    m_ItemUnderDrag = m_Target.data.EntryAtSortPosition(m_DraggingOverIndex);
    m_DraggingOverDirectory = m_ItemUnderDrag && m_ItemUnderDrag.IsDir();
}

DragReceiver::~DragReceiver() = default;

bool DragReceiver::ShouldShieldSubfolders(const NSEventModifierFlags _modifiers) noexcept
{
    return (_modifiers & NSEventModifierFlagShift) != 0;
}

std::pair<NSDragOperation, int> DragReceiver::ValidateOperation() const
{
    if( m_ItemUnderDrag ) {
        if( m_ShieldSubfolders )
            return {NSDragOperationNone, 0};
        const bool allow_into_folders = m_AllowDraggingIntoFoldersOverride.has_value()
                                            ? *m_AllowDraggingIntoFoldersOverride
                                            : DraggingIntoFoldersAllowed();
        if( m_DraggingOverDirectory && !allow_into_folders )
            return {NSDragOperationNone, 0};
        if( !m_DraggingOverDirectory )
            return {NSDragOperationNone, 0};
    }

    int valid_items = 0;
    NSDragOperation operation = NSDragOperationNone;
    const auto destination = ComposeDestination();

    if( destination )
        panel::Log::Trace("DragReceiver::Validate() - dragging over path: {}{}",
                          destination.Host()->JunctionPath(),
                          destination.Path());
    else
        panel::Log::Trace("DragReceiver::Validate() - dragging over an empty destination");

    if( destination && destination.Host()->IsWritableAtPath(destination.Path()) ) {
        if( const auto source = objc_cast<FilesDraggingSource>(m_Dragging.draggingSource) ) {
            std::tie(operation, valid_items) = ScanLocalSource(source, destination);
        }
        else {
            NSPasteboard *const pb = m_Dragging.draggingPasteboard;
            const bool has_urls = pb != nil && [pb.types containsObject:URLs_UTI()];
            const bool has_promises = HasPromiseTypes(pb);
            if( has_urls )
                std::tie(operation, valid_items) = ScanURLsSource(ExtractURLsCached(m_Dragging), destination);
            if( has_promises ) {
                const auto [promise_op, promise_count] = ScanURLsPromiseSource(destination);
                if( promise_count > 0 ) {
                    if( operation == NSDragOperationNone )
                        operation = promise_op;
                    valid_items += promise_count;
                }
            }
        }
    }

    if( valid_items == 0 ) {
        // regardless of a previous logic - we can't accept an unacceptable drags
        operation = NSDragOperationNone;
    }
    else if( operation == NSDragOperationNone ) {
        // inverse - we can't drag here anything - amount of draggable items should be zero
        valid_items = 0;
    }

    return {operation, valid_items};
}

NSDragOperation DragReceiver::Validate()
{
    const auto [operation, valid_items] = ValidateOperation();
    const bool is_local_source = objc_cast<FilesDraggingSource>(m_Dragging.draggingSource) != nil;
    if( is_local_source ) {
        // Our own drag card already displays the item count badge in DragSender, so keep the
        // reported drop count at 1 and formation at None to avoid a duplicate red system badge
        // overlapping the card or list-formation repositioning.
        UpdateValidDropNumber(m_Dragging, valid_items > 0 ? 1 : 0, operation);
        m_Dragging.draggingFormation = NSDraggingFormationNone;
    }
    else {
        UpdateValidDropNumber(m_Dragging, valid_items, operation);
        m_Dragging.draggingFormation = NSDraggingFormationList;
    }
    return operation;
}

bool DragReceiver::Receive()
{
    const auto [operation, valid_items] = ValidateOperation();
    if( operation == NSDragOperationNone || valid_items == 0 )
        return false;

    const auto destination = ComposeDestination();
    if( !destination || !destination.Host()->IsWritableAtPath(destination.Path()) )
        return false;

    if( const auto source = objc_cast<FilesDraggingSource>(m_Dragging.draggingSource) )
        return PerformWithLocalSource(source, destination);

    NSPasteboard *const pb = m_Dragging.draggingPasteboard;
    const bool has_urls = pb != nil && [pb.types containsObject:URLs_UTI()];
    const bool has_promises = HasPromiseTypes(pb);
    bool ok = false;
    if( has_urls )
        ok |= PerformWithURLsSource(ExtractURLs(pb), destination);
    if( has_promises )
        ok |= PerformWithURLsPromiseSource(destination);
    return ok;
}

std::pair<NSDragOperation, int> DragReceiver::ScanLocalSource(FilesDraggingSource *_source,
                                                              const vfs::VFSPath &_dest) const
{
    const auto valid_items = static_cast<int>(_source.items.size());
    NSDragOperation operation = NSDragOperationNone;
    if( _source.sourceController == m_Target && !m_DraggingOverDirectory )
        operation = NSDragOperationNone; // we can't drag into the same dir on the same panel
    else
        operation = BuildOperationForLocal(_source, _dest);

    // check that we dont drag an item to the same folder in other panel
    if( operation != NSDragOperationNone && [_source containsItemInDirectory:_dest.Path() host:_dest.Host()] )
        operation = NSDragOperationNone;

    // check that we dont drag a folder into itself
    if( operation != NSDragOperationNone && m_DraggingOverDirectory &&
        [_source containsDraggedDirectoryWithTrailingSlash:_dest.Path() host:_dest.Host()] ) {
        operation = NSDragOperationNone;
    }

    return {operation, valid_items};
}

std::pair<NSDragOperation, int> DragReceiver::ScanURLsSource(NSArray<NSURL *> *_urls,
                                                             const vfs::VFSPath &_destination) const
{
    if( !_urls )
        return {NSDragOperationNone, 0};

    int valid_items = 0;
    const bool check_same_dir = _destination && _destination.Host()->IsNativeFS();
    const std::string_view dest_path = check_same_dir ? std::string_view{_destination.Path()} : std::string_view{};
    bool drops_onto_self = false;
    for( NSURL *const url in _urls ) {
        if( !url.isFileURL )
            continue;
        const char *const fs_path = url.fileSystemRepresentation;
        if( fs_path == nullptr || fs_path[0] == '\0' )
            continue;
        ++valid_items;
        if( check_same_dir ) {
            const std::string_view sv{fs_path};
            if( dest_path.size() == sv.size() + 1 && dest_path.back() == '/' && dest_path.starts_with(sv) )
                drops_onto_self = true;
        }
    }
    if( valid_items == 0 || drops_onto_self )
        return {NSDragOperationNone, 0};

    const NSDragOperation operation = BuildOperationForURLs(_urls, _destination);
    return {operation, valid_items};
}

std::pair<NSDragOperation, int> DragReceiver::ScanURLsPromiseSource(const vfs::VFSPath &_dest) const
{
    if( !_dest.Host()->IsNativeFS() )
        return {NSDragOperationNone, 0};

    const auto valid_items = CountItemsWithPromiseTypes(m_Dragging);
    const NSDragOperation operation = NSDragOperationCopy;

    return {operation, valid_items};
}

vfs::VFSPath DragReceiver::ComposeDestination() const
{
    if( m_DraggingOverDirectory ) {
        if( m_ItemUnderDrag.IsDotDot() ) {
            if( !m_Target.isUniform )
                return {};
            auto vfs = m_Target.vfs;

            std::filesystem::path parent_dir = nc::utility::PathManip::Parent(m_Target.currentDirectoryPath);
            if( parent_dir.empty() && vfs->Parent() != nullptr ) {
                // 'escape' from the current vfs into the parent one
                parent_dir = nc::utility::PathManip::Parent(vfs->JunctionPath());
                vfs = vfs->Parent();
            }

            if( parent_dir.empty() ) {
                parent_dir += "/"; // ensure that the path is 1) non-empty 2) has a trailing slash
            }

            return {vfs, std::move(parent_dir)};
        }
        else {
            return {m_ItemUnderDrag.Host(), m_ItemUnderDrag.Path() + "/"};
        }
    }
    else {
        if( !m_Target.isUniform )
            return {};
        return {m_Target.vfs, m_Target.currentDirectoryPath};
    }
}

NSDragOperation DragReceiver::ResolveLocalOperation(FilesDraggingSource *_source,
                                                    const vfs::VFSPath &_destination,
                                                    NSDragOperation _mask,
                                                    nc::utility::NativeFSManager &_native_fs_manager)
{
    if( _source == nil || _source.items.empty() || !_destination )
        return NSDragOperationNone;

    const auto src_and_dst_native = _destination.Host()->IsNativeFS() && _source.areAllHostsNative;

    if( _source.prefersCopyByDefault ) {
        if( src_and_dst_native &&
            (_mask == NSDragOperationLink || _mask == (NSDragOperationCopy | NSDragOperationGeneric)) )
            return NSDragOperationLink;

        if( _mask == NSDragOperationMove || _mask == NSDragOperationGeneric )
            return _source.areAllHostsWriteable ? NSDragOperationMove : NSDragOperationCopy;

        if( _mask & NSDragOperationCopy )
            return NSDragOperationCopy;

        return NSDragOperationNone;
    }

    if( _mask == NSDragOperationCopy )
        return NSDragOperationCopy;

    if( src_and_dst_native ) {
        if( _mask == NSDragOperationLink || _mask == (NSDragOperationCopy | NSDragOperationGeneric) )
            return NSDragOperationLink;

        if( _mask == NSDragOperationGeneric )
            return NSDragOperationMove;

        if( _mask & NSDragOperationGeneric ) {
            auto volume_for = [&](const std::string &_dir) {
                if( auto vol = _native_fs_manager.VolumeFromPathFast(_dir) )
                    return vol;
                return _native_fs_manager.VolumeFromPath(_dir);
            };
            const auto dst_vol = volume_for(_destination.Path());
            const bool all_same_native_fs = dst_vol != nullptr && [&] {
                if( _source.hasCommonDirectory )
                    return volume_for(_source.commonDirectory) == dst_vol;
                const auto &unique_dirs = _source.uniqueItemDirectories;
                if( !unique_dirs.empty() ) {
                    for( const auto &dir : unique_dirs ) {
                        if( volume_for(dir) != dst_vol )
                            return false;
                    }
                    return true;
                }
                for( const auto &item : _source.items ) {
                    if( volume_for(item.Directory()) != dst_vol )
                        return false;
                }
                return true;
            }();
            return all_same_native_fs ? NSDragOperationMove : NSDragOperationCopy;
        }
    }
    else {
        if( _source.commonHost == _destination.Host() ) {
            if( _mask & NSDragOperationGeneric )
                return _source.areAllHostsWriteable ? NSDragOperationMove : NSDragOperationCopy;
        }
        else {
            if( _mask == NSDragOperationGeneric )
                return _source.areAllHostsWriteable ? NSDragOperationMove : NSDragOperationCopy;
            if( _mask & NSDragOperationGeneric )
                return NSDragOperationCopy;
        }
    }
    return NSDragOperationNone;
}

NSDragOperation DragReceiver::BuildOperationForLocal(FilesDraggingSource *_source,
                                                     const vfs::VFSPath &_destination) const
{
    return ResolveLocalOperation(_source, _destination, m_DraggingOperationsMask, m_NativeFSManager);
}

void DragReceiver::AttachVerifiedMoveCallback(nc::ops::Operation &_operation,
                                              const std::vector<VFSListingItem> &_source_items,
                                              std::function<void(std::vector<std::string>)> _callback)
{
    if( !_callback )
        return;

    struct Tracker {
        std::mutex lock;
        std::vector<std::string> candidate_paths;
        std::unordered_set<std::string> candidate_set;
        std::unordered_set<std::string> processed_paths;
        std::function<void(std::vector<std::string>)> callback;
    };

    const auto tracker = std::make_shared<Tracker>();
    tracker->callback = std::move(_callback);
    tracker->candidate_paths.reserve(_source_items.size());
    for( const auto &item : _source_items ) {
        if( !item.Host()->IsNativeFS() )
            continue;
        std::string path = item.Path();
        while( path.size() > 1 && path.back() == '/' )
            path.pop_back();
        if( tracker->candidate_set.insert(path).second )
            tracker->candidate_paths.push_back(std::move(path));
    }
    if( tracker->candidate_paths.empty() )
        return;

    _operation.SetItemStatusCallback([tracker](const nc::ops::ItemStateReport &_report) {
        if( _report.status != nc::ops::ItemStatus::Processed || !_report.host.IsNativeFS() )
            return;
        std::string path{_report.path};
        while( path.size() > 1 && path.back() == '/' )
            path.pop_back();
        std::lock_guard lock{tracker->lock};
        if( tracker->candidate_set.contains(path) )
            tracker->processed_paths.insert(std::move(path));
    });

    _operation.ObserveUnticketed(nc::ops::Operation::NotifyAboutFinish, [tracker] {
        std::vector<std::string> to_verify;
        {
            std::lock_guard lock{tracker->lock};
            for( const auto &path : tracker->candidate_paths ) {
                if( tracker->processed_paths.contains(path) )
                    to_verify.push_back(path);
            }
        }
        if( to_verify.empty() )
            return;

        dispatch_to_background([tracker, to_verify = std::move(to_verify)]() mutable {
            std::vector<std::string> verified_moved;
            verified_moved.reserve(to_verify.size());
            for( auto &path : to_verify ) {
                struct stat st{};
                if( ::lstat(path.c_str(), &st) != 0 && errno == ENOENT )
                    verified_moved.push_back(std::move(path));
            }
            if( !verified_moved.empty() ) {
                dispatch_to_main_queue([tracker, moved = std::move(verified_moved)]() mutable {
                    if( tracker->callback )
                        tracker->callback(std::move(moved));
                });
            }
        });
    });
}

NSDragOperation DragReceiver::BuildOperationForURLs(NSArray<NSURL *> *_source, const vfs::VFSPath &_destination) const
{
    if( _source.count == 0 || !_destination )
        return NSDragOperationNone;

    const char *first_src_path = nullptr;
    for( NSURL *const url in _source ) {
        if( !url.isFileURL )
            continue;
        if( const char *const fs_path = url.fileSystemRepresentation; fs_path != nullptr && fs_path[0] != '\0' ) {
            first_src_path = fs_path;
            break;
        }
    }
    if( first_src_path == nullptr )
        return NSDragOperationNone;

    const bool dest_native = _destination.Host()->IsNativeFS();
    const auto v2 = m_NativeFSManager.VolumeFromPath(first_src_path);
    const bool source_ro = (v2 != nullptr && v2->mount_flags.read_only);
    bool same_native_fs = false;
    if( dest_native ) {
        const auto v1 = m_NativeFSManager.VolumeFromPath(_destination.Path());
        same_native_fs = nc::utility::NativeFSManager::SameVolume(v1, v2);
    }

    if( dest_native && (m_DraggingOperationsMask == NSDragOperationLink ||
                        m_DraggingOperationsMask == (NSDragOperationCopy | NSDragOperationGeneric)) ) {
        return NSDragOperationLink;
    }
    if( m_DraggingOperationsMask == NSDragOperationGeneric )
        return source_ro ? NSDragOperationCopy : NSDragOperationMove;
    if( m_DraggingOperationsMask == NSDragOperationCopy )
        return NSDragOperationCopy;

    // Do not compare remaining masks for exact equality: external drag sources (notably Parallels
    // Desktop) commonly advertise several operations at once, such as Copy|Link.
    if( m_DraggingOperationsMask & NSDragOperationGeneric )
        return (dest_native && same_native_fs && !source_ro) ? NSDragOperationMove : NSDragOperationCopy;
    if( m_DraggingOperationsMask & NSDragOperationCopy )
        return NSDragOperationCopy;
    if( dest_native && (m_DraggingOperationsMask & NSDragOperationLink) )
        return NSDragOperationLink;
    if( m_DraggingOperationsMask & NSDragOperationMove )
        return source_ro ? NSDragOperationCopy : NSDragOperationMove;

    return NSDragOperationNone;
}

bool DragReceiver::PerformWithLocalSource(FilesDraggingSource *_source, const vfs::VFSPath &_destination)
{
    const auto files = ExtractListingItems(_source);
    if( files.empty() )
        return false;

    const auto operation = BuildOperationForLocal(_source, _destination);
    if( operation == NSDragOperationCopy ) {
        _source.handledLocally = true;
        const auto opts = MakeDefaultFileCopyOptions();
        const auto op = std::make_shared<ops::Copying>(files, _destination.Path(), _destination.Host(), opts);
        AddPanelRefreshIfNecessary(m_Target, *op);
        [m_Target.mainWindowController enqueueOperation:op];
        return true;
    }
    else if( operation == NSDragOperationMove ) {
        _source.handledLocally = true;
        const auto opts = MakeDefaultFileMoveOptions();
        const auto op = std::make_shared<ops::Copying>(files, _destination.Path(), _destination.Host(), opts);
        if( _source.onMoveCompleted )
            AttachVerifiedMoveCallback(*op, files, _source.onMoveCompleted);
        AddPanelRefreshIfNecessary(m_Target, _source.sourceController, *op);
        [m_Target.mainWindowController enqueueOperation:op];
        return true;
    }
    else if( operation == NSDragOperationLink && _source.areAllHostsNative && _destination.Host()->IsNativeFS() ) {
        _source.handledLocally = true;
        EnqueueSymlinkOperations(m_Target, files, _destination, nullptr);
        return true;
    }
    return false;
}

bool DragReceiver::PerformWithURLsSource(NSArray<NSURL *> *_source, const vfs::VFSPath &_destination)
{
    if( !_source || _source.count == 0 )
        return false;

    NSMutableArray<NSURL *> *const accepted_urls_mut = [[NSMutableArray alloc] initWithCapacity:_source.count];
    auto paths = ExtractFileSystemPaths(_source, accepted_urls_mut);
    if( paths.empty() )
        return false;

    NSArray<NSURL *> *const accepted_urls = [accepted_urls_mut copy];

    // Start accessing the security-scoped resources identified by the URLs if there are any.
    // This guard must be kept alive until background fetching and all enqueued operations finish.
    const auto urls_access_guard = std::make_shared<utility::URLSecurityScopedResourceGuard>(accepted_urls);
    const auto operation = BuildOperationForURLs(accepted_urls, _destination);
    if( operation != NSDragOperationCopy && operation != NSDragOperationMove && operation != NSDragOperationLink )
        return false;

    const auto host = m_NativeHost.SharedPtr();
    __weak PanelController *const weak_target = m_Target;
    const auto &destination = _destination;

    dispatch_to_background([paths = std::move(paths),
                            host,
                            accepted_urls,
                            urls_access_guard,
                            operation,
                            destination,
                            weak_target]() mutable {
        auto source_items = FetchListingItems(paths, *host);
        if( !source_items.has_value() ) {
            const Error &error = source_items.error();
            dispatch_to_main_queue([error] {
                NCAlert *const alert = [[NCAlert alloc] init];
                alert.messageText = NSLocalizedString(@"Failed to access the dragged item:",
                                                      "Showing error when failed to access the dragged items");
                alert.informativeText = [NSString stringWithUTF8StdString:error.LocalizedFailureReason()];
                [alert addButtonWithTitle:NSLocalizedString(@"OK", "")];
                [alert runModal];
            });
            return;
        }
        if( source_items->empty() )
            return;

        const auto coordinate_reading = [accepted_urls](const VFSCancelChecker &_cancel_checker) {
            return PasteboardSupport::CoordinateReading(accepted_urls, _cancel_checker);
        };

        dispatch_to_main_queue([source_items = std::move(*source_items),
                                urls_access_guard,
                                coordinate_reading,
                                operation,
                                destination,
                                weak_target]() mutable {
            PanelController *const target = weak_target;
            if( target == nil )
                return;
            if( operation == NSDragOperationCopy ) {
                const auto opts = MakeDefaultFileCopyOptions();
                const auto op = std::make_shared<nc::ops::Copying>(
                    std::move(source_items), destination.Path(), destination.Host(), opts);
                op->SetPreflight(coordinate_reading);
                op->ObserveUnticketed(ops::Operation::NotifyAboutFinish, [urls_access_guard] {});
                AddPanelRefreshIfNecessary(target, *op);
                [target.mainWindowController enqueueOperation:op];
            }
            else if( operation == NSDragOperationMove ) {
                const auto opts = MakeDefaultFileMoveOptions();
                const auto op = std::make_shared<nc::ops::Copying>(
                    std::move(source_items), destination.Path(), destination.Host(), opts);
                op->SetPreflight(coordinate_reading);
                op->ObserveUnticketed(ops::Operation::NotifyAboutFinish, [urls_access_guard] {});
                AddPanelRefreshIfNecessary(target, *op);
                [target.mainWindowController enqueueOperation:op];
            }
            else if( operation == NSDragOperationLink ) {
                EnqueueSymlinkOperations(target, source_items, destination, urls_access_guard);
            }
        });
    });
    return true;
}

bool DragReceiver::PerformWithURLsPromiseSource(const vfs::VFSPath &_dest)
{
    if( !_dest.Host()->IsNativeFS() )
        return false;

    NSURL *const drop_url = [NSURL fileURLWithFileSystemRepresentation:_dest.Path().c_str()
                                                           isDirectory:true
                                                         relativeToURL:nil];

    NSArray<NSFilePromiseReceiver *> *const receivers =
        [m_Dragging.draggingPasteboard readObjectsForClasses:@[NSFilePromiseReceiver.class] options:@{}];
    if( receivers.count == 0 )
        return false;

    {
        static NSOperationQueue *const receive_queue = [] {
            NSOperationQueue *const queue = [NSOperationQueue new];
            queue.maxConcurrentOperationCount = 2;
            queue.name = @"com.magnumbytes.nimblecommander.file-promise-reader";
            return queue;
        }();

        __weak PanelController *weak_target = m_Target;
        for( NSFilePromiseReceiver *const receiver : receivers ) {
            [receiver receivePromisedFilesAtDestination:drop_url
                options:@{}
                operationQueue:receive_queue
                reader:^(NSURL *_file_url, NSError *_Nullable _error) {
                  (void)_file_url;
                  if( _error != nil )
                      return;
                  dispatch_to_main_queue([weak_target] {
                      if( PanelController *const target = weak_target )
                          [target hintAboutFilesystemChange];
                  });
                }];
        }
        return true;
    }
}

NSArray<NSString *> *DragReceiver::AcceptedUTIs()
{
    // why don't we support filenames pasteboard?
    static NSArray<NSString *> *const utis = [] {
        NSMutableArray<NSString *> *types = [@[
            FilesDraggingSource.fileURLsPromiseDragUTI,
            FilesDraggingSource.fileURLsDragUTI,
            FilesDraggingSource.privateDragUTI
        ] mutableCopy];
        for( NSString *const type in NSFilePromiseReceiver.readableDraggedTypes )
            if( ![types containsObject:type] )
                [types addObject:type];
        return types;
    }();
    return utis;
}

static void UpdateValidDropNumber(id<NSDraggingInfo> _dragging, int _valid_number, NSDragOperation _operation)
{
    // prevent setting of a same value to DraggingInfo, since it causes weird blinking
    static __weak id last_updated = nil;
    static int last_set = 0;

    if( last_updated == _dragging ) {
        if( last_set != _valid_number ) {
            last_set = _valid_number;
            if( _operation != NSDragOperationNone )
                _dragging.numberOfValidItemsForDrop = last_set;
        }
    }
    else {
        last_updated = _dragging;
        last_set = _valid_number;
        if( _operation != NSDragOperationNone )
            _dragging.numberOfValidItemsForDrop = last_set;
    }
}

static bool DraggingIntoFoldersAllowed() noexcept
{
    static const auto path = "filePanel.general.allowDraggingIntoFolders";
    static const auto fetch = [] { return GlobalConfig().GetBool(path); };
    static bool value = [] {
        GlobalConfig().ObserveForever(path, [] { value = fetch(); });
        return fetch();
    }();
    return value;
}

[[maybe_unused]] static void PrintDragOperations(NSDragOperation _op)
{
    if( _op == NSDragOperationNone ) {
        std::cout << "NSDragOperationNone" << '\n';
    }
    else if( _op == NSDragOperationEvery ) {
        std::cout << "NSDragOperationEvery" << '\n';
    }
    else {
        if( _op & NSDragOperationCopy )
            std::cout << "NSDragOperationCopy ";
        if( _op & NSDragOperationLink )
            std::cout << "NSDragOperationLink ";
        if( _op & NSDragOperationGeneric )
            std::cout << "NSDragOperationGeneric ";
        if( _op & NSDragOperationPrivate )
            std::cout << "NSDragOperationPrivate ";
        if( _op & NSDragOperationMove )
            std::cout << "NSDragOperationMove ";
        if( _op & NSDragOperationDelete )
            std::cout << "NSDragOperationDelete ";
        std::cout << '\n';
    }
}

static std::vector<VFSListingItem> ExtractListingItems(FilesDraggingSource *_source)
{
    return _source.items;
}

static NSArray<NSURL *> *ExtractURLs(NSPasteboard *_source)
{
    static const auto read_opts = @{NSPasteboardURLReadingFileURLsOnlyKey: @YES};
    static const auto classes = @[NSURL.class];
    return [_source readObjectsForClasses:classes options:read_opts];
}

static NSArray<NSURL *> *ExtractURLsCached(id<NSDraggingInfo> _dragging)
{
    static NSInteger cached_seq = -1;
    static NSInteger cached_change_count = -1;
    static NSString *cached_pb_name = nil;
    static NSArray<NSURL *> *cached_urls = nil;
    NSPasteboard *const pb = _dragging.draggingPasteboard;
    if( pb == nil )
        return nil;
    if( ![_dragging respondsToSelector:@selector(draggingSequenceNumber)] ||
        ![pb respondsToSelector:@selector(changeCount)] ) {
        return ExtractURLs(pb);
    }
    const NSInteger seq = _dragging.draggingSequenceNumber;
    const NSInteger change_count = pb.changeCount;
    NSString *const pb_name = pb.name;
    if( seq == 0 || pb_name == nil )
        return ExtractURLs(pb);
    if( cached_urls != nil && seq == cached_seq && change_count == cached_change_count && cached_pb_name != nil &&
        [pb_name isEqualToString:cached_pb_name] )
        return cached_urls;
    cached_urls = ExtractURLs(pb);
    cached_seq = seq;
    cached_change_count = change_count;
    cached_pb_name = [pb_name copy];
    return cached_urls;
}

static std::vector<std::string> ExtractFileSystemPaths(NSArray<NSURL *> *_urls, NSMutableArray<NSURL *> *_accepted_urls)
{
    std::vector<std::string> paths;
    paths.reserve(_urls.count);
    for( NSURL *const url : _urls ) {
        if( !url.isFileURL )
            continue;
        if( const char *const fs_path = url.fileSystemRepresentation; fs_path != nullptr && fs_path[0] != '\0' ) {
            paths.emplace_back(fs_path);
            if( _accepted_urls != nil )
                [_accepted_urls addObject:url];
        }
    }
    return paths;
}

static NSString *URLs_Promise_UTI()
{
    static const auto uti = FilesDraggingSource.fileURLsPromiseDragUTI;
    return uti;
}

static NSString *URLs_UTI()
{
    static const auto uti = FilesDraggingSource.fileURLsDragUTI;
    return uti;
}

static std::expected<std::vector<VFSListingItem>, Error> FetchListingItems(const std::vector<std::string> &_paths,
                                                                           VFSHost &_host)
{
    const size_t n = _paths.size();
    if( n == 0 )
        return std::vector<VFSListingItem>{};
    if( n == 1 ) {
        const auto listing = _host.FetchSingleItemListing(_paths.front(), 0);
        if( !listing )
            return std::unexpected(listing.error());
        return std::vector<VFSListingItem>{(*listing)->Item(0)};
    }

    std::vector<std::expected<VFSListingPtr, Error>> fetched(n, std::unexpected(Error{Error::POSIX, ECANCELED}));
    std::atomic_bool failed{false};
    std::mutex err_mutex;
    std::optional<Error> first_error;
    auto worker = [&](size_t _idx) {
        if( failed.load(std::memory_order_acquire) )
            return;
        auto res = _host.FetchSingleItemListing(_paths[_idx], 0);
        if( !res ) {
            {
                const std::lock_guard lock{err_mutex};
                if( !first_error )
                    first_error = res.error();
            }
            failed.store(true, std::memory_order_release);
        }
        fetched[_idx] = std::move(res);
    };
    if( _host.IsNativeFS() && n >= 16 ) {
        std::vector<size_t> indices(n);
        for( size_t i = 0; i < n; ++i )
            indices[i] = i;
        pstld::for_each(indices.begin(), indices.end(), worker);
    }
    else {
        for( size_t i = 0; i < n; ++i )
            worker(i);
    }

    if( first_error )
        return std::unexpected(*first_error);

    std::vector<VFSListingItem> source_items;
    source_items.reserve(n);
    for( auto &res : fetched ) {
        if( !res )
            return std::unexpected(res.error());
        if( !*res || (*res)->Count() != 1 )
            return std::unexpected(Error{Error::POSIX, EIO});
        source_items.emplace_back((*res)->Item(0));
    }
    return source_items;
}

[[maybe_unused]] static std::expected<std::vector<VFSListingItem>, Error> FetchListingItems(NSArray<NSURL *> *_input,
                                                                                            VFSHost &_host)
{
    return FetchListingItems(ExtractFileSystemPaths(_input), _host);
}

namespace {

constexpr size_t g_SymlinkSequentialThreshold = 16;
constexpr size_t g_SymlinkConfirmThreshold = 100;

struct SymlinkSequentialRunner : std::enable_shared_from_this<SymlinkSequentialRunner> {
    __weak PanelController *panel = nil;
    std::vector<std::pair<std::string, std::string>> links;
    VFSHostPtr dest_host;
    std::shared_ptr<utility::URLSecurityScopedResourceGuard> guard;
    size_t next_index = 0;

    void StartNext()
    {
        dispatch_assert_main_queue();
        PanelController *const target = panel;
        if( target == nil || next_index >= links.size() ) {
            if( target != nil )
                [target hintAboutFilesystemChange];
            return;
        }
        const auto &[src, dst] = links[next_index++];
        const auto op = std::make_shared<nc::ops::Linkage>(dst, src, dest_host, nc::ops::LinkageType::CreateSymlink);
        const auto self_ptr = shared_from_this();
        const std::weak_ptr<nc::ops::Linkage> weak_op = op;
        op->ObserveUnticketed(nc::ops::Operation::NotifyAboutFinish, [self_ptr, weak_op] {
            const auto finished = weak_op.lock();
            const bool stopped = finished && finished->State() == nc::ops::OperationState::Stopped;
            dispatch_to_main_queue([self_ptr, stopped] {
                if( stopped ) {
                    if( PanelController *const t = self_ptr->panel )
                        [t hintAboutFilesystemChange];
                    return;
                }
                self_ptr->StartNext();
            });
        });
        [target.mainWindowController enqueueOperation:op];
    }
};

} // namespace

static void EnqueueSymlinkOperations(PanelController *_target,
                                     const std::vector<VFSListingItem> &_files,
                                     const vfs::VFSPath &_destination,
                                     const std::shared_ptr<utility::URLSecurityScopedResourceGuard> &_guard)
{
    if( _target == nil || _files.empty() )
        return;

    if( _files.size() > g_SymlinkConfirmThreshold ) {
        NCAlert *const alert = [[NCAlert alloc] init];
        alert.messageText = [NSString
            stringWithFormat:NSLocalizedString(@"Are you sure you want to create %zu symbolic links?",
                                               "Confirmation dialog title when creating many symlinks via drag"),
                             _files.size()];
        [alert addButtonWithTitle:NSLocalizedString(@"Create Links", "Confirm button for creating many symlinks")];
        [alert addButtonWithTitle:NSLocalizedString(@"Cancel", "")];
        if( [alert runModal] != NSAlertFirstButtonReturn )
            return;
    }

    if( _files.size() > g_SymlinkSequentialThreshold ) {
        auto runner = std::make_shared<SymlinkSequentialRunner>();
        runner->panel = _target;
        runner->dest_host = _destination.Host();
        runner->guard = _guard;
        runner->links.reserve(_files.size());
        for( const auto &file : _files ) {
            const auto source_path = file.Path();
            const auto dest_path = std::filesystem::path(_destination.Path()) / file.Filename();
            runner->links.emplace_back(source_path, dest_path.native());
        }
        runner->StartNext();
        return;
    }

    for( const auto &file : _files ) {
        const auto source_path = file.Path();
        const auto dest_path = std::filesystem::path(_destination.Path()) / file.Filename();
        const auto op = std::make_shared<nc::ops::Linkage>(
            dest_path.native(), source_path, _destination.Host(), nc::ops::LinkageType::CreateSymlink);
        if( _guard )
            op->ObserveUnticketed(ops::Operation::NotifyAboutFinish, [_guard] {});
        AddPanelRefreshIfNecessary(_target, *op);
        [_target.mainWindowController enqueueOperation:op];
    }
}

static void AddPanelRefreshIfNecessary(PanelController *_target, ops::Operation &_operation)
{
    __weak PanelController *cntr = _target;
    _operation.ObserveUnticketed(nc::ops::Operation::NotifyAboutFinish, [=] {
        dispatch_to_main_queue([cntr] {
            if( PanelController *const pc = cntr )
                [pc hintAboutFilesystemChange];
        });
    });
}

static void AddPanelRefreshIfNecessary(PanelController *_target, PanelController *_source, ops::Operation &_operation)
{
    AddPanelRefreshIfNecessary(_target, _operation);
    AddPanelRefreshIfNecessary(_source, _operation);
}

static NSArray<NSString *> *PromiseUTIs()
{
    static NSArray<NSString *> *const types = [] {
        NSMutableArray<NSString *> *arr = [NSFilePromiseReceiver.readableDraggedTypes mutableCopy];
        NSString *const legacy = URLs_Promise_UTI();
        if( ![arr containsObject:legacy] )
            [arr addObject:legacy];
        return arr;
    }();
    return types;
}

static bool HasPromiseTypes(NSPasteboard *_pb)
{
    if( _pb == nil )
        return false;
    NSArray<NSPasteboardType> *const pb_types = _pb.types;
    if( pb_types.count == 0 )
        return false;
    for( NSString *const type in PromiseUTIs() ) {
        if( [pb_types containsObject:type] )
            return true;
    }
    return false;
}

static int CountItemsWithPromiseTypes(id<NSDraggingInfo> _sender)
{
    NSArray<NSString *> *const promise_types = PromiseUTIs();
    static const auto classes = @[NSPasteboardItem.class];
    static const auto options = @{};
    __block int amount = 0;
    const auto block = ^(NSDraggingItem *draggingItem, NSInteger, BOOL *) {
      if( const auto item = objc_cast<NSPasteboardItem>(draggingItem.item) ) {
          for( NSString *const type in promise_types ) {
              if( [item.types containsObject:type] ) {
                  amount++;
                  break;
              }
          }
      }
    };
    [_sender enumerateDraggingItemsWithOptions:0 forView:nil classes:classes searchOptions:options usingBlock:block];
    return amount;
}

} // namespace nc::panel
