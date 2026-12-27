// Copyright (C) 2016-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "FilesDraggingSource.h"
#include <VFS/Native.h>
#include <Utility/StringExtras.h>
#include <Operations/Deletion.h>
#include <Operations/Copying.h>
#include <Operations/Operation.h>
#include <Base/UnorderedUtil.h>
#include <Base/dispatch_cpp.h>
#include <cerrno>
#include <sys/stat.h>
#include <ankerl/unordered_dense.h>
#include <algorithm>
#include <atomic>
#include <memory>
#include <mutex>
#include <vector>
#include <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#include "PanelController.h"
#include "MainWindowFilePanelState.h"
#include "../MainWindowController.h"

static const auto g_PrivateDragUTI = @"com.magnumbytes.nimblecommander.filespanelsdraganddrop";

namespace {

struct PromiseOperationRegistry {
    std::mutex mutex;
    std::vector<std::shared_ptr<nc::ops::Operation>> operations;
};

PromiseOperationRegistry &PromiseOperations()
{
    // Intentionally leaked: file promises can outlive the app's normal teardown, and this avoids
    // an exit-time destructor for a global container.
    static auto *const registry = new PromiseOperationRegistry;
    return *registry;
}

void RetainPromiseOperation(const std::shared_ptr<nc::ops::Operation> &_operation)
{
    PromiseOperationRegistry &registry = PromiseOperations();
    const std::lock_guard lock(registry.mutex);
    registry.operations.emplace_back(_operation);
}

void ReleasePromiseOperation(const std::shared_ptr<nc::ops::Operation> &_operation)
{
    PromiseOperationRegistry &registry = PromiseOperations();
    const std::lock_guard lock(registry.mutex);
    const auto it = std::ranges::find(registry.operations, _operation);
    if( it != registry.operations.end() )
        registry.operations.erase(it);
}

NSError *PromiseCopyError()
{
    return [NSError errorWithDomain:@"io.github.cfanmaoli.NCFork.promise"
                               code:1
                           userInfo:@{NSLocalizedDescriptionKey: @"Copy failed"}];
}

} // namespace

// "com.apple.pasteboard.promised-file-url"
static const auto g_PasteboardFileURLPromiseUTI = static_cast<NSString *>(kPasteboardTypeFileURLPromise);

// "public.file-url"
static const auto g_PasteboardFileURLUTI = NSPasteboardTypeFileURL;

@implementation PanelDraggingItem {
    VFSListingItem m_Item;
}
@synthesize item = m_Item;
@synthesize icon;

- (PanelDraggingItem *)initWithItem:(const VFSListingItem &)_item
{
    self = [super init];
    if( self ) {
        m_Item = _item;
    }
    return self;
}

- (void)reset
{
    m_Item = VFSListingItem();
}

@end

@implementation PanelDraggingFilePromiseProvider {
    VFSListingItem m_Item;
    VFSHostPtr m_NativeHost;
}

- (instancetype)initWithItem:(const VFSListingItem &)_item nativeHost:(const VFSHostPtr &)_native_host
{
    NSString *type = _item.IsDir() ? UTTypeFolder.identifier : UTTypeData.identifier;
    if( !_item.IsDir() && _item.HasExtension() ) {
        if( NSString *const ext = [NSString stringWithUTF8StdString:std::string{_item.Extension()}]; ext.length > 0 ) {
            if( UTType *const ut = [UTType typeWithFilenameExtension:ext]; ut != nil && !ut.isDynamic )
                type = ut.identifier;
        }
    }
    self = [super initWithFileType:type delegate:self];
    if( self ) {
        m_Item = _item;
        m_NativeHost = _native_host;
    }
    return self;
}

- (NSArray<NSPasteboardType> *)writableTypesForPasteboard:(NSPasteboard *)pasteboard
{
    NSMutableArray<NSPasteboardType> *const types = [[super writableTypesForPasteboard:pasteboard] mutableCopy];
    [types addObject:g_PrivateDragUTI];
    return types;
}

- (id)pasteboardPropertyListForType:(NSPasteboardType)type
{
    if( [type isEqualToString:g_PrivateDragUTI] )
        return [NSData data];
    return [super pasteboardPropertyListForType:type];
}

- (NSString *)filePromiseProvider:(NSFilePromiseProvider *) [[maybe_unused]] _provider
                  fileNameForType:(NSString *) [[maybe_unused]] _file_type
{
    return m_Item.FilenameNS();
}

- (NSOperationQueue *)operationQueueForFilePromiseProvider:(NSFilePromiseProvider *) [[maybe_unused]] _provider
{
    static NSOperationQueue *const queue = [] {
        NSOperationQueue *const q = [NSOperationQueue new];
        q.maxConcurrentOperationCount = 2;
        q.name = @"com.magnumbytes.nimblecommander.file-promise-writer";
        return q;
    }();
    return queue;
}

- (void)filePromiseProvider:(NSFilePromiseProvider *) [[maybe_unused]] _provider
          writePromiseToURL:(NSURL *)_url
          completionHandler:(void (^)(NSError *_Nullable))_completion_handler
{
    const char *const destination = _url.path.fileSystemRepresentation;
    if( destination == nullptr || *destination == 0 ) {
        _completion_handler([NSError errorWithDomain:@"io.github.cfanmaoli.NCFork.promise"
                                                code:1
                                            userInfo:@{NSLocalizedDescriptionKey: @"Invalid destination URL"}]);
        return;
    }

    nc::ops::CopyingOptions options;
    options.docopy = true;
    options.preserve_symlinks = true;
    options.copy_xattrs = true;
    options.copy_file_times = true;
    options.copy_unix_flags = true;
    options.copy_unix_owners = true;
    options.exist_behavior = nc::ops::CopyingOptions::ExistBehavior::Stop;

    const auto operation =
        std::make_shared<nc::ops::Copying>(std::vector<VFSListingItem>{m_Item}, destination, m_NativeHost, options);
    const auto completion_called = std::make_shared<std::atomic_bool>(false);
    const std::weak_ptr<nc::ops::Operation> weak_operation = operation;
    const auto finish = [completion_called, _completion_handler](NSError *_Nullable _error) {
        if( completion_called->exchange(true) )
            return;
        _completion_handler(_error);
    };

    bool started = false;
    bool has_after_hook = false;
    try {
        RetainPromiseOperation(operation);
        // Capture only a weak_ptr here: the callback lives on the Job owned by the Operation, so a
        // strong capture would create a reference cycle. Job::Run() invokes it only after
        // Job::Execute() has unwound.
        has_after_hook = operation->SetAfterJobFinishedCallback([weak_operation] {
            dispatch_to_main_queue([weak_operation] {
                if( const auto op = weak_operation.lock() )
                    ReleasePromiseOperation(op);
            });
        });
        operation->ObserveUnticketed(nc::ops::Operation::NotifyAboutFinish, [weak_operation, finish, has_after_hook] {
            if( const auto op = weak_operation.lock() ) {
                finish(op->State() == nc::ops::OperationState::Completed ? nil : PromiseCopyError());
            }
            else {
                // The retained table should make this unreachable, but never leave the receiver
                // waiting if it happens.
                finish(PromiseCopyError());
            }
            if( !has_after_hook ) {
                dispatch_to_main_queue([weak_operation] {
                    if( const auto op = weak_operation.lock() )
                        ReleasePromiseOperation(op);
                });
            }
        });
        operation->Start();
        started = true;
    } catch( ... ) {
        finish(PromiseCopyError());
        if( !started ) {
            dispatch_to_main_queue([weak_operation] {
                if( const auto op = weak_operation.lock() )
                    ReleasePromiseOperation(op);
            });
        }
    }
}

@end

@implementation PanelDraggingFileURLWriter {
    NSURL *m_URL;
    bool m_IncludePrivateUTI;
}

- (instancetype)initWithURL:(NSURL *)_url includePrivateUTI:(bool)_include_private
{
    if( _url == nil )
        return nil;
    self = [super init];
    if( self ) {
        m_URL = _url;
        m_IncludePrivateUTI = _include_private;
    }
    return self;
}

- (NSArray<NSPasteboardType> *)writableTypesForPasteboard:(NSPasteboard *)_pasteboard
{
    NSMutableArray<NSPasteboardType> *const types = [[m_URL writableTypesForPasteboard:_pasteboard] mutableCopy];
    if( m_IncludePrivateUTI )
        [types addObject:g_PrivateDragUTI];
    return types;
}

- (NSPasteboardWritingOptions)writingOptionsForType:(NSPasteboardType)_type pasteboard:(NSPasteboard *)_pasteboard
{
    if( [_type isEqualToString:g_PrivateDragUTI] )
        return 0;
    if( [m_URL respondsToSelector:@selector(writingOptionsForType:pasteboard:)] )
        return [m_URL writingOptionsForType:_type pasteboard:_pasteboard];
    return 0;
}

- (id)pasteboardPropertyListForType:(NSPasteboardType)_type
{
    if( [_type isEqualToString:g_PrivateDragUTI] )
        return [NSData data];
    return [m_URL pasteboardPropertyListForType:_type];
}

@end

@implementation FilesDraggingSource {
    std::vector<VFSListingItem> m_Items;
    __weak PanelController *m_SourceController;
    VFSHostPtr m_CommonHost;
    std::string m_CommonDirectory;
    // Keyed by dragged directory full path with trailing '/' when all items share m_CommonHost.
    ankerl::unordered_dense::set<std::string, nc::UnorderedStringHashEqual, nc::UnorderedStringHashEqual>
        m_DraggedDirPaths;
    // Keyed by parent directory path when all items share m_CommonHost (for O(1) containsItemInDirectory:).
    ankerl::unordered_dense::set<std::string, nc::UnorderedStringHashEqual, nc::UnorderedStringHashEqual>
        m_ItemDirectoriesSet;
    // Deduplicated list of native parent directories across dragged items.
    std::vector<std::string> m_UniqueItemDirectories;
    bool m_HasCommonDirectory;
    bool m_AreAllHostsWriteable;
    bool m_AreAllHostsNative;
    bool m_AllowExternalDrop;
    bool m_PrefersCopyByDefault;
    bool m_HandledLocally;
    std::function<void(std::vector<std::string>)> m_OnMoveCompleted;
}

@synthesize areAllHostsWriteable = m_AreAllHostsWriteable;
@synthesize areAllHostsNative = m_AreAllHostsNative;
@synthesize allowExternalDrop = m_AllowExternalDrop;
@synthesize hasCommonDirectory = m_HasCommonDirectory;
@synthesize commonHost = m_CommonHost;
@synthesize commonDirectory = m_CommonDirectory;
@synthesize items = m_Items;
@synthesize uniqueItemDirectories = m_UniqueItemDirectories;
@synthesize sourceController = m_SourceController;
@synthesize prefersCopyByDefault = m_PrefersCopyByDefault;
@synthesize handledLocally = m_HandledLocally;
@synthesize onMoveCompleted = m_OnMoveCompleted;

+ (NSString *)privateDragUTI
{
    return g_PrivateDragUTI;
}
+ (NSString *)fileURLsPromiseDragUTI
{
    return g_PasteboardFileURLPromiseUTI;
}
+ (NSString *)fileURLsDragUTI
{
    return g_PasteboardFileURLUTI;
}

- (FilesDraggingSource *)initWithSourceController:(PanelController *)_controller
{
    self = [super init];
    if( self ) {
        m_SourceController = _controller;
        m_HasCommonDirectory = false;
        m_AreAllHostsWriteable = false;
        m_AreAllHostsNative = false;
        m_AllowExternalDrop = true;
        m_PrefersCopyByDefault = false;
        m_HandledLocally = false;
    }
    return self;
}

- (void)recordMetadataForItem:(const VFSListingItem &)_item
{
    const auto &host = _item.Host();
    if( m_Items.size() == 1 ) {
        m_CommonHost = host;
        m_AreAllHostsNative = host->IsNativeFS();
        m_AreAllHostsWriteable = host->IsWritableAtPath(_item.Directory());
        m_CommonDirectory = _item.Directory();
        m_HasCommonDirectory = true;
    }
    else {
        if( m_CommonHost && host != m_CommonHost ) {
            m_CommonHost = nullptr;
            m_HasCommonDirectory = false;
            m_CommonDirectory.clear();
        }
        if( m_HasCommonDirectory && _item.Directory() != m_CommonDirectory ) {
            m_HasCommonDirectory = false;
            m_CommonDirectory.clear();
        }
        if( m_AreAllHostsNative && !host->IsNativeFS() )
            m_AreAllHostsNative = false;
        if( m_AreAllHostsWriteable && !host->IsWritableAtPath(_item.Directory()) )
            m_AreAllHostsWriteable = false;
    }

    if( m_CommonHost ) {
        if( m_ItemDirectoriesSet.emplace(_item.Directory()).second )
            m_UniqueItemDirectories.emplace_back(_item.Directory());
    }
    else {
        m_ItemDirectoriesSet.clear();
        m_UniqueItemDirectories.clear();
        m_DraggedDirPaths.clear();
    }

    if( _item.IsDir() ) {
        if( m_CommonHost ) {
            std::string dir_path = _item.Path();
            dir_path.push_back('/');
            m_DraggedDirPaths.emplace(std::move(dir_path));
        }
        else {
            m_DraggedDirPaths.clear();
        }
    }
}

- (void)addItem:(PanelDraggingItem *)_item
{
    if( _item == nil || !_item.item )
        return;
    m_Items.emplace_back(_item.item);
    [self recordMetadataForItem:m_Items.back()];
}

- (void)setItems:(std::vector<VFSListingItem>)_items allowExternalDrop:(bool)_allow_external
{
    m_Items = std::move(_items);
    m_AllowExternalDrop = _allow_external;
    m_CommonHost = nullptr;
    m_CommonDirectory.clear();
    m_DraggedDirPaths.clear();
    m_ItemDirectoriesSet.clear();
    m_UniqueItemDirectories.clear();
    m_HasCommonDirectory = false;
    m_AreAllHostsWriteable = false;
    m_AreAllHostsNative = false;

    if( m_Items.empty() )
        return;

    const auto &first_listing = m_Items.front().Listing();
    const bool single_listing =
        std::ranges::all_of(m_Items, [&](const VFSListingItem &_i) { return _i.Listing() == first_listing; });

    if( single_listing && first_listing->HasCommonHost() ) {
        m_CommonHost = first_listing->Host();
        m_AreAllHostsNative = m_CommonHost->IsNativeFS();
        if( first_listing->HasCommonDirectory() ) {
            m_CommonDirectory = first_listing->Directory();
            m_HasCommonDirectory = true;
        }
        else {
            m_CommonDirectory = m_Items.front().Directory();
            m_HasCommonDirectory = std::ranges::all_of(
                m_Items, [&](const VFSListingItem &_i) { return _i.Directory() == m_CommonDirectory; });
            if( !m_HasCommonDirectory )
                m_CommonDirectory.clear();
        }
        for( const auto &item : m_Items ) {
            if( m_ItemDirectoriesSet.emplace(item.Directory()).second )
                m_UniqueItemDirectories.emplace_back(item.Directory());
            if( item.IsDir() ) {
                std::string dir_path = item.Path();
                dir_path.push_back('/');
                m_DraggedDirPaths.emplace(std::move(dir_path));
            }
        }
        m_AreAllHostsWriteable =
            m_CommonHost->IsNativeFS()
                ? std::ranges::all_of(m_UniqueItemDirectories,
                                      [&](const std::string &_d) { return m_CommonHost->IsWritableAtPath(_d); })
                : m_CommonHost->IsWritable();
    }
    else {
        const auto &first = m_Items.front();
        m_CommonHost = first.Host();
        m_AreAllHostsNative = m_CommonHost->IsNativeFS();
        m_AreAllHostsWriteable = m_CommonHost->IsWritableAtPath(first.Directory());
        m_CommonDirectory = first.Directory();
        m_HasCommonDirectory = true;
        for( const auto &item : m_Items ) {
            const auto &host = item.Host();
            if( m_CommonHost && host != m_CommonHost ) {
                m_CommonHost = nullptr;
                m_HasCommonDirectory = false;
                m_CommonDirectory.clear();
                m_DraggedDirPaths.clear();
                m_ItemDirectoriesSet.clear();
                m_UniqueItemDirectories.clear();
            }
            if( m_HasCommonDirectory && item.Directory() != m_CommonDirectory ) {
                m_HasCommonDirectory = false;
                m_CommonDirectory.clear();
            }
            if( m_AreAllHostsNative && !host->IsNativeFS() )
                m_AreAllHostsNative = false;
            if( m_AreAllHostsWriteable && !host->IsWritableAtPath(item.Directory()) )
                m_AreAllHostsWriteable = false;
            if( m_CommonHost ) {
                if( m_ItemDirectoriesSet.emplace(item.Directory()).second )
                    m_UniqueItemDirectories.emplace_back(item.Directory());
                if( item.IsDir() ) {
                    std::string dir_path = item.Path();
                    dir_path.push_back('/');
                    m_DraggedDirPaths.emplace(std::move(dir_path));
                }
            }
        }
    }
}

- (bool)containsItemInDirectory:(std::string_view)_dir_path host:(const VFSHostPtr &)_host
{
    if( m_Items.empty() )
        return false;
    if( m_HasCommonDirectory )
        return m_CommonHost == _host && m_CommonDirectory == _dir_path;
    if( m_CommonHost )
        return m_CommonHost == _host && m_ItemDirectoriesSet.contains(_dir_path);
    return std::ranges::any_of(
        m_Items, [&](const VFSListingItem &_i) { return _i.Directory() == _dir_path && _i.Host() == _host; });
}

- (bool)containsDraggedDirectoryWithTrailingSlash:(std::string_view)_dir_path_with_slash host:(const VFSHostPtr &)_host
{
    if( m_Items.empty() )
        return false;
    if( m_CommonHost ) {
        if( m_CommonHost != _host || m_DraggedDirPaths.empty() )
            return false;
        return m_DraggedDirPaths.contains(_dir_path_with_slash);
    }
    for( const auto &item : m_Items ) {
        if( item.IsDir() && item.Host() == _host ) {
            const std::string p = item.Path();
            if( _dir_path_with_slash.size() == p.size() + 1 && _dir_path_with_slash.ends_with('/') &&
                _dir_path_with_slash.starts_with(p) ) {
                return true;
            }
        }
    }
    return false;
}

- (NSDragOperation)draggingSession:(NSDraggingSession *) [[maybe_unused]] _session
    sourceOperationMaskForDraggingContext:(NSDraggingContext)context
{
    switch( context ) {
        case NSDraggingContextOutsideApplication:
            if( !m_AllowExternalDrop )
                return NSDragOperationNone;
            if( m_PrefersCopyByDefault )
                return m_AreAllHostsNative ? (NSDragOperationCopy | NSDragOperationLink | NSDragOperationGeneric)
                                           : NSDragOperationCopy;
            if( m_AreAllHostsNative && m_AreAllHostsWriteable )
                return NSDragOperationCopy | NSDragOperationLink | NSDragOperationGeneric | NSDragOperationMove |
                       NSDragOperationDelete;
            else
                return NSDragOperationCopy;

        case NSDraggingContextWithinApplication:
            if( m_AreAllHostsNative )
                return NSDragOperationCopy | NSDragOperationLink | NSDragOperationGeneric | NSDragOperationMove;
            else
                return NSDragOperationCopy | NSDragOperationGeneric | NSDragOperationMove;

        default:
            return NSDragOperationNone;
    }
}

- (void)draggingSession:(NSDraggingSession *) [[maybe_unused]] session
           endedAtPoint:(NSPoint) [[maybe_unused]] screenPoint
              operation:(NSDragOperation)operation
{
    if( operation == NSDragOperationDelete && !m_PrefersCopyByDefault ) {
        [self deleteSoureItems];
    }
    else if( m_PrefersCopyByDefault && !m_HandledLocally && operation == NSDragOperationMove && m_OnMoveCompleted ) {
        std::vector<std::string> candidate_paths;
        candidate_paths.reserve(m_Items.size());
        for( const auto &item : m_Items ) {
            if( item.Host()->IsNativeFS() )
                candidate_paths.push_back(item.Path());
        }
        auto callback = std::move(m_OnMoveCompleted);
        if( !candidate_paths.empty() ) {
            dispatch_to_background([paths = std::move(candidate_paths), cb = std::move(callback)]() mutable {
                std::vector<std::string> moved;
                for( auto &p : paths ) {
                    struct stat st{};
                    if( ::lstat(p.c_str(), &st) != 0 && errno == ENOENT )
                        moved.push_back(std::move(p));
                }
                if( !moved.empty() )
                    dispatch_to_main_queue(
                        [moved = std::move(moved), cb = std::move(cb)]() mutable { cb(std::move(moved)); });
            });
        }
    }

    m_OnMoveCompleted = nullptr;
    m_Items.clear();
    m_DraggedDirPaths.clear();
    m_ItemDirectoriesSet.clear();
    m_UniqueItemDirectories.clear();
    m_CommonHost = nullptr;
    m_CommonDirectory.clear();
    m_HasCommonDirectory = false;
}

static void AddPanelRefreshEpilogIfNeeded(PanelController *_target, nc::ops::Operation &_operation)
{
    __weak PanelController *weak_panel = _target;
    _operation.ObserveUnticketed(nc::ops::Operation::NotifyAboutFinish, [=] {
        dispatch_to_main_queue([=] {
            if( PanelController *const strong_pc = weak_panel )
                [strong_pc hintAboutFilesystemChange];
        });
    });
}

- (void)deleteSoureItems
{
    if( PanelController *target = m_SourceController ) {
        const auto operation = std::make_shared<nc::ops::Deletion>(m_Items, nc::ops::DeletionType::Trash);

        AddPanelRefreshEpilogIfNeeded(target, *operation);
        [target.mainWindowController enqueueOperation:operation];
    }
}

@end
