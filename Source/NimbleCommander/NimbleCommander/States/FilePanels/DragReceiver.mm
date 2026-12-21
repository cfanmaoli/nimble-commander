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
#include <cerrno>
#include <mutex>
#include <sys/stat.h>
#include <unordered_set>
#include <NimbleCommander/Core/Alert.h>
#include <Base/dispatch_cpp.h>
#include "../MainWindowController.h"
#include <VFS/Native.h>
#include <map>
#include <filesystem>
#include <expected>
#include <iostream>
#include <algorithm>

namespace nc::panel {

using namespace std::literals;

static void UpdateValidDropNumber(id<NSDraggingInfo> _dragging, int _valid_number, NSDragOperation _operation);
static bool DraggingIntoFoldersAllowed() noexcept;
static void PrintDragOperations(NSDragOperation _op);
static std::vector<VFSListingItem> ExtractListingItems(FilesDraggingSource *_source);
static NSArray<NSURL *> *ExtractURLs(NSPasteboard *_source);
static int CountItemsWithPromiseTypes(id<NSDraggingInfo> _sender);
static NSString *URLs_Promise_UTI();
static NSString *URLs_UTI();
static std::expected<std::vector<VFSListingItem>, Error> FetchListingItems(NSArray<NSURL *> *_input, VFSHost &_host);

static void AddPanelRefreshIfNecessary(PanelController *_target, ops::Operation &_operation);
static void AddPanelRefreshIfNecessary(PanelController *_target, PanelController *_source, ops::Operation &_operation);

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

    if( destination && destination.Host()->IsWritable() ) {
        if( const auto source = objc_cast<FilesDraggingSource>(m_Dragging.draggingSource) )
            std::tie(operation, valid_items) = ScanLocalSource(source, destination);
        else if( [m_Dragging.draggingPasteboard.types containsObject:URLs_UTI()] )
            std::tie(operation, valid_items) = ScanURLsSource(ExtractURLs(m_Dragging.draggingPasteboard), destination);
        else if( [m_Dragging.draggingPasteboard.types containsObject:URLs_Promise_UTI()] )
            std::tie(operation, valid_items) = ScanURLsPromiseSource(destination);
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
    if( !destination || !destination.Host()->IsWritable() )
        return false;

    if( const auto source = objc_cast<FilesDraggingSource>(m_Dragging.draggingSource) )
        return PerformWithLocalSource(source, destination);
    else if( [m_Dragging.draggingPasteboard.types containsObject:URLs_UTI()] )
        return PerformWithURLsSource(ExtractURLs(m_Dragging.draggingPasteboard), destination);
    else if( [m_Dragging.draggingPasteboard.types containsObject:URLs_Promise_UTI()] )
        return PerformWithURLsPromiseSource(destination);

    return false;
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

    const auto valid_items = static_cast<int>(_urls.count);
    NSDragOperation operation = BuildOperationForURLs(_urls, _destination);

    if( operation != NSDragOperationNone && _destination.Host()->IsNativeFS() ) {
        for( NSURL *url in _urls )
            if( _destination.Path() == url.fileSystemRepresentation + "/"s ) {
                operation = NSDragOperationNone;
                break;
            }
    }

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
            const auto dst_vol = _native_fs_manager.VolumeFromPath(_destination.Path());
            const bool all_same_native_fs = dst_vol != nullptr && [&] {
                for( const auto &item : _source.items ) {
                    if( _native_fs_manager.VolumeFromPath(item.Directory()) != dst_vol )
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

    // Do not compare the mask for exact equality: external drag sources (notably Parallels
    // Desktop) commonly advertise several operations at once, such as Copy|Link. Generic means
    // that the source allows the destination to decide, so keep the same-volume move behaviour
    // for such sources; Copy-only or Copy|Link sources still get a copy.
    if( m_DraggingOperationsMask & NSDragOperationGeneric ) {
        if( _destination.Host()->IsNativeFS() ) {
            const auto v1 = m_NativeFSManager.VolumeFromPath(_destination.Path());
            const auto v2 = m_NativeFSManager.VolumeFromPath(_source.firstObject.fileSystemRepresentation);
            const auto same_native_fs = (v1 != nullptr && v1 == v2);
            return same_native_fs ? NSDragOperationMove : NSDragOperationCopy;
        }
        return NSDragOperationCopy;
    }

    if( m_DraggingOperationsMask & NSDragOperationCopy )
        return NSDragOperationCopy;

    if( _destination.Host()->IsNativeFS() && (m_DraggingOperationsMask & NSDragOperationLink) )
        return NSDragOperationLink;

    if( m_DraggingOperationsMask & NSDragOperationMove )
        return NSDragOperationMove;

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
        for( const auto &file : files ) {
            const auto source_path = file.Path();
            const auto dest_path = std::filesystem::path(_destination.Path()) / file.Filename();
            const auto op = std::make_shared<nc::ops::Linkage>(
                dest_path.native(), source_path, _destination.Host(), nc::ops::LinkageType::CreateSymlink);
            AddPanelRefreshIfNecessary(m_Target, *op);
            [m_Target.mainWindowController enqueueOperation:op];
        }
        return true;
    }
    return false;
}

bool DragReceiver::PerformWithURLsSource(NSArray<NSURL *> *_source, const vfs::VFSPath &_destination)
{
    if( !_source || _source.count == 0 )
        return false;

    // start accessing the security scoped resources identified by the urls if any there are any.
    // this guard must be kept alive until operations finish, hence it's attached to observers.
    const auto urls_access_guard = std::make_shared<utility::URLSecurityScopedResourceGuard>(_source);

    const auto operation = BuildOperationForURLs(_source, _destination);

    // currently fetching listings synchronously in main thread, which is BAAAD
    auto source_items = FetchListingItems(_source, m_NativeHost);

    if( !source_items.has_value() ) {
        // failed to fetch the source items.
        // refuse the drag and show an error message asynchronously.
        const Error &error = source_items.error();
        dispatch_to_main_queue([error] {
            NCAlert *const alert = [[NCAlert alloc] init];
            alert.messageText = NSLocalizedString(@"Failed to access the dragged item:",
                                                  "Showing error when failed to access the dragged items");
            alert.informativeText = [NSString stringWithUTF8StdString:error.LocalizedFailureReason()];
            [alert addButtonWithTitle:NSLocalizedString(@"OK", "")];
            [alert runModal];
        });
        return false;
    }

    const auto coordinate_reading = [_source](const VFSCancelChecker &_cancel_checker) {
        return PasteboardSupport::CoordinateReading(_source, _cancel_checker);
    };

    if( operation == NSDragOperationCopy ) {
        const auto opts = MakeDefaultFileCopyOptions();
        const auto op = std::make_shared<nc::ops::Copying>(
            std::move(*source_items), _destination.Path(), _destination.Host(), opts);
        op->SetPreflight(coordinate_reading);
        op->ObserveUnticketed(ops::Operation::NotifyAboutFinish, [urls_access_guard] {});
        AddPanelRefreshIfNecessary(m_Target, *op);
        [m_Target.mainWindowController enqueueOperation:op];
        return true;
    }
    if( operation == NSDragOperationMove ) {
        const auto opts = MakeDefaultFileMoveOptions();
        const auto op = std::make_shared<nc::ops::Copying>(
            std::move(*source_items), _destination.Path(), _destination.Host(), opts);
        op->SetPreflight(coordinate_reading);
        op->ObserveUnticketed(ops::Operation::NotifyAboutFinish, [urls_access_guard] {});
        AddPanelRefreshIfNecessary(m_Target, *op);
        [m_Target.mainWindowController enqueueOperation:op];
        return true;
    }
    if( operation == NSDragOperationLink ) {
        for( const auto &file : *source_items ) {
            const auto source_path = file.Path();
            const auto dest_path = std::filesystem::path(_destination.Path()) / file.Filename();
            const auto op = std::make_shared<nc::ops::Linkage>(
                dest_path.native(), source_path, _destination.Host(), nc::ops::LinkageType::CreateSymlink);
            op->ObserveUnticketed(ops::Operation::NotifyAboutFinish, [urls_access_guard] {});
            AddPanelRefreshIfNecessary(m_Target, *op);
            [m_Target.mainWindowController enqueueOperation:op];
        }
        return true;
    }
    return false;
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

static std::expected<std::vector<VFSListingItem>, Error> FetchListingItems(NSArray<NSURL *> *_input, VFSHost &_host)
{
    // TODO:
    // The current implementation uses a rather moronic approach of fetching multiple single-item
    // listings. That is very inefficient as listings are meant to be bulky by nature.
    // However the implementation cannot use Host::FetchFlexibleListingItems() on a per-directory
    // basis as this might break the paranoid security model coming with NSURL. One can end up in a
    // situation when they can access a file but cannot access a directory where this file is
    // located. This breaks the mechanics of FetchDirectoryListing(), which
    // FetchFlexibleListingItems() uses under the hood. Ideally FetchFlexibleListingItems needs to
    // be made virtual so that implementation like Native can provide more efficient implementations
    // AND this function need to imply that there might not be any access to the directories and the
    // implementation must rely only on stat()-level functions.
    std::vector<VFSListingItem> source_items;
    for( NSURL *url : _input ) {
        const std::expected<VFSListingPtr, Error> listing =
            _host.FetchSingleItemListing(url.fileSystemRepresentation, 0);
        if( listing ) {
            assert(*listing && (*listing)->Count() == 1);
            source_items.emplace_back((*listing)->Item(0));
        }
        else
            return std::unexpected(listing.error());
    }
    return source_items;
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

static int CountItemsWithPromiseTypes(id<NSDraggingInfo> _sender)
{
    static NSArray<NSString *> *const promise_types = NSFilePromiseReceiver.readableDraggedTypes;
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
