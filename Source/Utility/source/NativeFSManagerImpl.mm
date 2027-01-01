// Copyright (C) 2014-2025 Michael Kazakov. Subject to GNU General Public License version 3.
#include "NativeFSManagerImpl.h"
#include "NativeFSManagerVolumeLookup.h"
#include <AppKit/AppKit.h>
#include <Base/CFPtr.h>
#include <Base/CFString.h>
#include <Base/StackAllocator.h>
#include <Base/algo.h>
#include <Base/dispatch_cpp.h>
#include <DiskArbitration/DiskArbitration.h>
#include <Utility/FSEventsDirUpdate.h>
#include <Utility/Log.h>
#include <Utility/PathManip.h>
#include <Utility/StringExtras.h>
#include <Utility/SystemInformation.h>
#include <algorithm>
#include <climits>
#include <condition_variable>
#include <fstream>
#include <functional>
#include <future>
#include <iostream>
#include <shared_mutex>
#include <string_view>
#include <sys/mount.h>
#include <sys/param.h>
#include <sys/stat.h>
#include <sys/ucred.h>
#include <unordered_map>
#include <utility>

@interface NCUtilityNativeFSManagerNotificationsReceiver : NSObject
@property(readwrite, nonatomic) std::function<void(NSNotification *)> onVolumeDidMount;
@property(readwrite, nonatomic) std::function<void(NSNotification *)> onVolumeDidRename;
@property(readwrite, nonatomic) std::function<void(NSNotification *)> onVolumeWillUnmount;
@property(readwrite, nonatomic) std::function<void(NSNotification *)> onVolumeDidUnmount;
- (void)volumeDidMount:(NSNotification *)_notification;
- (void)volumeDidRename:(NSNotification *)_notification;
- (void)volumeWillUnmount:(NSNotification *)_notification;
- (void)volumeDidUnmount:(NSNotification *)_notification;
@end

namespace nc::utility {

static const auto g_FirmlinksMappingPath = "/usr/share/firmlinks";

static bool GetAllInfos(NativeFileSystemInfo &_volume);
static std::shared_ptr<NativeFileSystemInfo> CloneFileSystemInfo(const NativeFileSystemInfo &_src);
static void PopulateBasicInfoFromStatfs(NativeFileSystemInfo &_volume, const struct statfs &_stat);
static void PopulateStubVerboseAndFlags(NativeFileSystemInfo &_volume, const struct statfs &_stat);
static bool GetBasicInfo(NativeFileSystemInfo &_volume);
static bool GetFormatAndInterfacesInfo(NativeFileSystemInfo &_v, bool _query_trash = true);
static bool GetVerboseInfo(NativeFileSystemInfo &_volume);
static bool UpdateSpaceInfo(NativeFileSystemInfo &_volume);
static bool VolumeHasTrash(const std::string &_volume_path);
static std::optional<std::string> GetBSDName(const NativeFileSystemInfo &_volume);
static DASessionRef DASessionForMainThread();
static std::vector<FirmlinksMappingParser::Firmlink> FetchFirmlinks() noexcept;

struct NativeFSManagerImpl::VolumeState {
    mutable std::shared_mutex lock;
    std::vector<std::shared_ptr<NativeFileSystemInfo>> volumes;
    NativeFSManagerVolumeLookup volume_lookup;
    uint64_t mount_sequence = 0;
    std::unordered_map<std::string, uint64_t> pending_mounts;
    std::function<bool(NativeFileSystemInfo &)> info_fetcher;
    std::condition_variable_any async_mount_cv;
    size_t active_async_mounts = 0;
    std::condition_variable_any initial_enrichment_cv;
    size_t active_initial_enrichments = 0;
    std::vector<FirmlinksMappingParser::Firmlink> root_firmlinks;
    std::shared_ptr<NativeFileSystemInfo> root_data_volume;
    bool alive = true;

    void InsertNewVolume_Unlocked(const std::shared_ptr<NativeFileSystemInfo> &_volume);
    Info VolumeFromMountPoint_Unlocked(std::string_view _mount_point) const noexcept;
    Info VolumeFromBSDName_Unlocked(std::string_view _bsd_name) const noexcept;
};

NativeFSManagerImpl::NativeFSManagerImpl() : m_State(std::make_shared<VolumeState>())
{
    Log::Debug("Started initializing NativeFSManagerImpl {}", static_cast<void *>(this));
    Log::Trace("Gathering info about all native filesystems {}", static_cast<void *>(this));

    struct statfs *mounts_ptr = nullptr;
    const int num_mounts = getmntinfo_r_np(&mounts_ptr, MNT_NOWAIT);
    const std::unique_ptr<struct statfs[], decltype(&std::free)> mounts(mounts_ptr, &std::free);

    std::vector<std::shared_ptr<NativeFileSystemInfo>> deferred_local_volumes;
    std::vector<std::shared_ptr<NativeFileSystemInfo>> deferred_remote_volumes;
    for( int i = 0; i < num_mounts; ++i ) {
        const struct statfs &mnt = mounts[i];
        if( mnt.f_mntonname[0] == '\0' )
            continue;

        const auto volume = std::make_shared<NativeFileSystemInfo>();
        volume->mounted_at_path = mnt.f_mntonname;
        PopulateBasicInfoFromStatfs(*volume, mnt);
        PopulateStubVerboseAndFlags(*volume, mnt);

        if( (mnt.f_flags & MNT_LOCAL) != 0 ) {
            struct stat entry_stat{};
            if( ::stat(volume->mounted_at_path.c_str(), &entry_stat) == 0 )
                volume->basic.dev_id = entry_stat.st_dev;
            // Only query fast kernel volume capabilities synchronously; defer slow NSURL/LaunchServices/
            // IconServices/Trash queries off the main thread, and skip them for hidden nobrowse mounts
            // (such as Time Machine snapshots and system helper volumes) other than /System/Volumes/Data.
            if( !GetFormatAndInterfacesInfo(*volume, false) )
                Log::Error("failed to GetFormatAndInterfacesInfo() on the volume {}", volume->mounted_at_path);
            if( !volume->mount_flags.dont_browse || volume->mounted_at_path == "/System/Volumes/Data" )
                deferred_local_volumes.emplace_back(volume);
        }
        else {
            deferred_remote_volumes.emplace_back(volume);
        }

        m_State->volumes.emplace_back(volume);
        m_State->volume_lookup.Insert(volume, EnsureTrailingSlash(volume->mounted_at_path));
    }

    Log::Trace("Getting firmlinks {}", static_cast<void *>(this));
    m_RootFirmlinks = FetchFirmlinks();
    InjectRootFirmlinks();

    const size_t total_deferred = deferred_local_volumes.size() + deferred_remote_volumes.size();
    if( total_deferred > 0 ) {
        {
            const std::unique_lock lock{m_State->lock};
            m_State->active_initial_enrichments = total_deferred;
        }

        for( const auto &stub : deferred_local_volumes ) {
            dispatch_to_background([state = m_State, stub] {
                const auto finish = at_scope_end([state] {
                    const std::unique_lock lock{state->lock};
                    if( state->active_initial_enrichments > 0 )
                        --state->active_initial_enrichments;
                    state->initial_enrichment_cv.notify_all();
                });
                {
                    const std::shared_lock lock{state->lock};
                    if( !state->alive )
                        return;
                }
                const auto enriched = CloneFileSystemInfo(*stub);
                @autoreleasepool {
                    enriched->interfaces.has_trash = VolumeHasTrash(enriched->mounted_at_path);
                    if( !GetVerboseInfo(*enriched) )
                        Log::Error("failed to GetVerboseInfo() on the volume {}", enriched->mounted_at_path);
                }
                const std::unique_lock lock{state->lock};
                if( !state->alive )
                    return;
                // Only replace the original stub if it is still mounted and not superseded by an in-flight
                // mount/rename; never resurrect unmounted volumes.
                const auto it = std::ranges::find(state->volumes, stub);
                if( it != state->volumes.end() && !state->pending_mounts.contains(stub->mounted_at_path) ) {
                    *it = enriched;
                    state->volume_lookup.Insert(enriched, EnsureTrailingSlash(enriched->mounted_at_path));
                    if( state->root_data_volume == stub ) {
                        state->root_data_volume = enriched;
                        for( const auto &firmlink : state->root_firmlinks )
                            state->volume_lookup.Insert(enriched, EnsureTrailingSlash(firmlink.target));
                    }
                }
            });
        }

        for( const auto &stub : deferred_remote_volumes ) {
            const std::string mount_path = stub->mounted_at_path;
            dispatch_to_background([state = m_State, stub, mount_path] {
                const auto finish = at_scope_end([state] {
                    const std::unique_lock lock{state->lock};
                    if( state->active_initial_enrichments > 0 )
                        --state->active_initial_enrichments;
                    state->initial_enrichment_cv.notify_all();
                });
                {
                    const std::shared_lock lock{state->lock};
                    if( !state->alive )
                        return;
                }
                const auto enriched = std::make_shared<NativeFileSystemInfo>();
                enriched->mounted_at_path = mount_path;
                bool ok = false;
                @autoreleasepool {
                    ok = GetAllInfos(*enriched);
                }
                if( !ok )
                    return;
                const std::unique_lock lock{state->lock};
                if( !state->alive )
                    return;
                // Only replace the original stub if it is still mounted and not superseded by an in-flight
                // mount/rename; never resurrect unmounted volumes.
                const auto it = std::ranges::find(state->volumes, stub);
                if( it != state->volumes.end() && !state->pending_mounts.contains(stub->mounted_at_path) ) {
                    *it = enriched;
                    state->volume_lookup.Insert(enriched, EnsureTrailingSlash(enriched->mounted_at_path));
                }
            });
        }
    }

    m_NotificationsReceiver = [[NCUtilityNativeFSManagerNotificationsReceiver alloc] init];

    SubscribeToWorkspaceNotifications();

    Log::Debug("Finished initializing NativeFSManagerImpl {}", static_cast<void *>(this));
}

NativeFSManagerImpl::~NativeFSManagerImpl()
{
    m_Alive->store(false, std::memory_order_release);
    UnsubscribeFromWorkspaceNotifications();
    {
        std::function<bool(NativeFileSystemInfo &)> old_fetcher;
        {
            const std::unique_lock lock{m_State->lock};
            m_State->alive = false;
            m_State->pending_mounts.clear();
            old_fetcher = std::exchange(m_State->info_fetcher, nullptr);
        }
    }
    {
        std::vector<UnmountObserver> old_observers;
        {
            const std::lock_guard lock{m_UnmountState->lock};
            m_UnmountState->alive = false;
            old_observers = std::exchange(m_UnmountState->observers, {});
        }
    }
}

void NativeFSManagerImpl::SubscribeToWorkspaceNotifications()
{
    const auto receiver = m_NotificationsReceiver;
    assert(receiver);

    receiver.onVolumeDidMount = [this](NSNotification *_notification) {
        if( NSString *const path = _notification.userInfo[@"NSDevicePath"] )
            OnDidMount(path.fileSystemRepresentationSafe);
    };
    receiver.onVolumeDidRename = [this](NSNotification *_notification) {
        NSURL *const new_path = _notification.userInfo[NSWorkspaceVolumeURLKey];
        NSURL *const old_path = _notification.userInfo[NSWorkspaceVolumeOldURLKey];
        if( new_path && old_path )
            OnDidRename(old_path.path.fileSystemRepresentationSafe, new_path.path.fileSystemRepresentationSafe);
    };
    receiver.onVolumeWillUnmount = [this](NSNotification *_notification) {
        if( NSString *const path = _notification.userInfo[@"NSDevicePath"] )
            OnWillUnmount(path.fileSystemRepresentationSafe);
    };
    receiver.onVolumeDidUnmount = [this](NSNotification *_notification) {
        if( NSString *const path = _notification.userInfo[@"NSDevicePath"] )
            OnDidUnmount(path.fileSystemRepresentationSafe);
    };

    const auto center = NSWorkspace.sharedWorkspace.notificationCenter;
    [center addObserver:receiver selector:@selector(volumeDidMount:) name:NSWorkspaceDidMountNotification object:nil];
    [center addObserver:receiver
               selector:@selector(volumeDidRename:)
                   name:NSWorkspaceDidRenameVolumeNotification
                 object:nil];
    [center addObserver:receiver
               selector:@selector(volumeWillUnmount:)
                   name:NSWorkspaceWillUnmountNotification
                 object:nil];
    [center addObserver:receiver
               selector:@selector(volumeDidUnmount:)
                   name:NSWorkspaceDidUnmountNotification
                 object:nil];
}

void NativeFSManagerImpl::UnsubscribeFromWorkspaceNotifications()
{
    const auto receiver = m_NotificationsReceiver;
    assert(receiver);

    const auto center = NSWorkspace.sharedWorkspace.notificationCenter;
    [center removeObserver:receiver name:NSWorkspaceDidMountNotification object:nil];
    [center removeObserver:receiver name:NSWorkspaceDidRenameVolumeNotification object:nil];
    [center removeObserver:receiver name:NSWorkspaceWillUnmountNotification object:nil];
    [center removeObserver:receiver name:NSWorkspaceDidUnmountNotification object:nil];
}

static bool GetAllInfos(NativeFileSystemInfo &_volume)
{
    Log::Info("Gatherning info about {}", _volume.mounted_at_path);

    if( !GetBasicInfo(_volume) ) {
        Log::Error("failed to GetBasicInfo() on the volume {}", _volume.mounted_at_path);
        return false;
    }

    if( !GetFormatAndInterfacesInfo(_volume) )
        Log::Error("failed to GetFormatAndInterfacesInfo() on the volume {}", _volume.mounted_at_path);

    if( !GetVerboseInfo(_volume) )
        Log::Error("failed to GetVerboseInfo() on the volume {}", _volume.mounted_at_path);

    if( !UpdateSpaceInfo(_volume) )
        Log::Error("failed to UpdateSpaceInfo() on the volume {}", _volume.mounted_at_path);

    return true;
}

static void PopulateBasicInfoFromStatfs(NativeFileSystemInfo &_volume, const struct statfs &_stat)
{
    _volume.fs_type_name = _stat.f_fstypename;
    _volume.mounted_from_name = _stat.f_mntfromname;
    _volume.basic.fs_id = _stat.f_fsid;
    _volume.basic.owner = _stat.f_owner;
    _volume.basic.block_size = _stat.f_bsize;
    _volume.basic.io_size = _stat.f_iosize;
    _volume.basic.total_blocks = _stat.f_blocks;
    _volume.basic.free_blocks = _stat.f_bfree;
    _volume.basic.available_blocks = _stat.f_bavail;
    _volume.basic.total_bytes = _volume.basic.block_size * _volume.basic.total_blocks;
    _volume.basic.free_bytes = _volume.basic.block_size * _volume.basic.free_blocks;
    _volume.basic.available_bytes = _volume.basic.block_size * _volume.basic.available_blocks;
    _volume.basic.total_nodes = _stat.f_files;
    _volume.basic.free_nodes = _stat.f_ffree;
    _volume.basic.mount_flags = _stat.f_flags;

    _volume.mount_flags.read_only = _stat.f_flags & MNT_RDONLY;
    _volume.mount_flags.synchronous = _stat.f_flags & MNT_SYNCHRONOUS;
    _volume.mount_flags.no_exec = _stat.f_flags & MNT_NOEXEC;
    _volume.mount_flags.no_suid = _stat.f_flags & MNT_NOSUID;
    _volume.mount_flags.no_dev = _stat.f_flags & MNT_NODEV;
    _volume.mount_flags.f_union = _stat.f_flags & MNT_UNION;
    _volume.mount_flags.asynchronous = _stat.f_flags & MNT_ASYNC;
    _volume.mount_flags.exported = _stat.f_flags & MNT_EXPORTED;
    _volume.mount_flags.local = _stat.f_flags & MNT_LOCAL;
    _volume.mount_flags.quota = _stat.f_flags & MNT_QUOTA;
    _volume.mount_flags.root = _stat.f_flags & MNT_ROOTFS;
    _volume.mount_flags.vol_fs = _stat.f_flags & MNT_DOVOLFS;
    _volume.mount_flags.dont_browse = _stat.f_flags & MNT_DONTBROWSE;
    _volume.mount_flags.unknown_permissions = _stat.f_flags & MNT_UNKNOWNPERMISSIONS;
    _volume.mount_flags.auto_mounted = _stat.f_flags & MNT_AUTOMOUNTED;
    _volume.mount_flags.journaled = _stat.f_flags & MNT_JOURNALED;
    _volume.mount_flags.defer_writes = _stat.f_flags & MNT_DEFWRITE;
    _volume.mount_flags.multi_label = _stat.f_flags & MNT_MULTILABEL;
    _volume.mount_flags.cprotect = _stat.f_flags & MNT_CPROTECT;
}

static std::shared_ptr<NativeFileSystemInfo> CloneFileSystemInfo(const NativeFileSystemInfo &_src)
{
    auto dst = std::make_shared<NativeFileSystemInfo>();
    dst->mounted_at_path = _src.mounted_at_path;
    dst->fs_type_name = _src.fs_type_name;
    dst->mounted_from_name = _src.mounted_from_name;
    dst->basic.fs_id = _src.basic.fs_id;
    dst->basic.dev_id = _src.basic.dev_id;
    dst->basic.owner = _src.basic.owner;
    dst->basic.block_size = _src.basic.block_size;
    dst->basic.io_size = _src.basic.io_size;
    dst->basic.total_blocks.store(_src.basic.total_blocks.load(std::memory_order_relaxed), std::memory_order_relaxed);
    dst->basic.free_blocks.store(_src.basic.free_blocks.load(std::memory_order_relaxed), std::memory_order_relaxed);
    dst->basic.available_blocks.store(_src.basic.available_blocks.load(std::memory_order_relaxed),
                                      std::memory_order_relaxed);
    dst->basic.total_nodes = _src.basic.total_nodes;
    dst->basic.free_nodes = _src.basic.free_nodes;
    dst->basic.mount_flags = _src.basic.mount_flags;
    dst->basic.total_bytes.store(_src.basic.total_bytes.load(std::memory_order_relaxed), std::memory_order_relaxed);
    dst->basic.free_bytes.store(_src.basic.free_bytes.load(std::memory_order_relaxed), std::memory_order_relaxed);
    dst->basic.available_bytes.store(_src.basic.available_bytes.load(std::memory_order_relaxed),
                                     std::memory_order_relaxed);
    dst->mount_flags = _src.mount_flags;
    dst->format = _src.format;
    dst->interfaces = _src.interfaces;
    dst->verbose = _src.verbose;
    return dst;
}

static void PopulateStubVerboseAndFlags(NativeFileSystemInfo &_volume, const struct statfs &_stat)
{
    // Populate pure-memory URL fields so early eject attempts before background enrichment
    // finishes never pass a nil CFURLRef to DADiskCreateFromVolumePath.
    if( NSString *const path_str = [NSString stringWithUTF8String:_volume.mounted_at_path.c_str()] ) {
        _volume.verbose.mounted_at_path = path_str;
        _volume.verbose.url = [NSURL fileURLWithPath:path_str isDirectory:true];
        _volume.verbose.localized_name = @"";
    }

    constexpr std::string_view kVolumesPrefix = "/Volumes/";
    if( _volume.mounted_at_path.starts_with(kVolumesPrefix) &&
        _volume.mounted_at_path.size() > kVolumesPrefix.size() ) {
        const std::string_view rest = std::string_view{_volume.mounted_at_path}.substr(kVolumesPrefix.size());
        if( rest.find('/') == std::string_view::npos )
            _volume.verbose.name = std::string{rest};
    }

    if( (_stat.f_flags & MNT_LOCAL) != 0 && (_stat.f_flags & (MNT_ROOTFS | MNT_DONTBROWSE)) != 0 )
        _volume.mount_flags.internal = true;
}

static bool GetBasicInfo(NativeFileSystemInfo &_volume)
{
    Log::Trace("Getting basic info about {}", _volume.mounted_at_path);

    struct statfs stat{};

    if( statfs(_volume.mounted_at_path.c_str(), &stat) != 0 )
        return false;

    PopulateBasicInfoFromStatfs(_volume, stat);

    struct stat entry_stat{};
    if( ::stat(_volume.mounted_at_path.c_str(), &entry_stat) != 0 ) {
        std::cerr << "failed to stat() a volume: " << _volume.mounted_at_path << '\n';
        return false;
    }

    _volume.basic.dev_id = entry_stat.st_dev;

    return true;
}

static bool GetFormatAndInterfacesInfo(NativeFileSystemInfo &_v, bool _query_trash)
{
    Log::Trace("Getting format and interface info about {}", _v.mounted_at_path);

    struct {
        u_int32_t attr_length;
        vol_capabilities_attr_t c;
    } __attribute__((aligned(4), packed)) i{};

    struct attrlist attrs{};
    attrs.bitmapcount = ATTR_BIT_MAP_COUNT;
    attrs.volattr = ATTR_VOL_INFO | ATTR_VOL_CAPABILITIES;

    if( getattrlist(_v.mounted_at_path.c_str(), &attrs, &i, sizeof(i), 0) != 0 )
        return false;

    const auto volume_format = i.c.capabilities[VOL_CAPABILITIES_FORMAT];
    _v.format.persistent_objects_ids = volume_format & VOL_CAP_FMT_PERSISTENTOBJECTIDS;
    _v.format.symbolic_links = volume_format & VOL_CAP_FMT_SYMBOLICLINKS;
    _v.format.hard_links = volume_format & VOL_CAP_FMT_HARDLINKS;
    _v.format.journal = volume_format & VOL_CAP_FMT_JOURNAL;
    _v.format.journal_active = volume_format & VOL_CAP_FMT_JOURNAL_ACTIVE;
    _v.format.no_root_times = volume_format & VOL_CAP_FMT_NO_ROOT_TIMES;
    _v.format.sparse_files = volume_format & VOL_CAP_FMT_SPARSE_FILES;
    _v.format.zero_runs = volume_format & VOL_CAP_FMT_ZERO_RUNS;
    _v.format.case_sensitive = volume_format & VOL_CAP_FMT_CASE_SENSITIVE;
    _v.format.case_preserving = volume_format & VOL_CAP_FMT_CASE_PRESERVING;
    _v.format.fast_statfs = volume_format & VOL_CAP_FMT_FAST_STATFS;
    _v.format.filesize_2tb = volume_format & VOL_CAP_FMT_2TB_FILESIZE;
    _v.format.open_deny_modes = volume_format & VOL_CAP_FMT_OPENDENYMODES;
    _v.format.hidden_files = volume_format & VOL_CAP_FMT_HIDDEN_FILES;
    _v.format.path_from_id = volume_format & VOL_CAP_FMT_PATH_FROM_ID;
    _v.format.no_volume_sizes = volume_format & VOL_CAP_FMT_NO_VOLUME_SIZES;
    _v.format.object_ids_64bit = volume_format & VOL_CAP_FMT_64BIT_OBJECT_IDS;
    _v.format.decmpfs_compression = volume_format & VOL_CAP_FMT_DECMPFS_COMPRESSION;
    _v.format.dir_hardlinks = volume_format & VOL_CAP_FMT_DIR_HARDLINKS;
    _v.format.document_id = volume_format & VOL_CAP_FMT_DOCUMENT_ID;
    _v.format.write_generation_count = volume_format & VOL_CAP_FMT_WRITE_GENERATION_COUNT;
    _v.format.no_immutable_files = volume_format & VOL_CAP_FMT_NO_IMMUTABLE_FILES;
    _v.format.no_permissions = volume_format & VOL_CAP_FMT_NO_PERMISSIONS;
    _v.format.shared_space = volume_format & VOL_CAP_FMT_SHARED_SPACE;
    _v.format.volume_groups = volume_format & VOL_CAP_FMT_VOL_GROUPS;
    _v.format.sealed = volume_format & VOL_CAP_FMT_SEALED;

    const auto volume_interfaces = i.c.capabilities[VOL_CAPABILITIES_INTERFACES];
    _v.interfaces.search_fs = volume_interfaces & VOL_CAP_INT_SEARCHFS;
    _v.interfaces.attr_list = volume_interfaces & VOL_CAP_INT_ATTRLIST;
    _v.interfaces.nfs_export = volume_interfaces & VOL_CAP_INT_NFSEXPORT;
    _v.interfaces.read_dir_attr = volume_interfaces & VOL_CAP_INT_READDIRATTR;
    _v.interfaces.exchange_data = volume_interfaces & VOL_CAP_INT_EXCHANGEDATA;
    _v.interfaces.copy_file = volume_interfaces & VOL_CAP_INT_COPYFILE;
    _v.interfaces.allocate = volume_interfaces & VOL_CAP_INT_ALLOCATE;
    _v.interfaces.vol_rename = volume_interfaces & VOL_CAP_INT_VOL_RENAME;
    _v.interfaces.adv_lock = volume_interfaces & VOL_CAP_INT_ADVLOCK;
    _v.interfaces.file_lock = volume_interfaces & VOL_CAP_INT_FLOCK;
    _v.interfaces.extended_security = volume_interfaces & VOL_CAP_INT_EXTENDED_SECURITY;
    _v.interfaces.user_access = volume_interfaces & VOL_CAP_INT_USERACCESS;
    _v.interfaces.mandatory_lock = volume_interfaces & VOL_CAP_INT_MANLOCK;
    _v.interfaces.extended_attr = volume_interfaces & VOL_CAP_INT_EXTENDED_ATTR;
    _v.interfaces.named_streams = volume_interfaces & VOL_CAP_INT_NAMEDSTREAMS;
    _v.interfaces.clone = volume_interfaces & VOL_CAP_INT_CLONE;
    _v.interfaces.snapshot = volume_interfaces & VOL_CAP_INT_SNAPSHOT;
    _v.interfaces.rename_swap = volume_interfaces & VOL_CAP_INT_RENAME_SWAP;
    _v.interfaces.rename_excl = volume_interfaces & VOL_CAP_INT_RENAME_EXCL;
    if( _query_trash )
        _v.interfaces.has_trash = VolumeHasTrash(_v.mounted_at_path);
    return true;
}

static bool GetVerboseInfo(NativeFileSystemInfo &_volume)
{
    Log::Trace("Getting verbose info about {}", _volume.mounted_at_path);

    NSString *const path_str = [NSString stringWithUTF8String:_volume.mounted_at_path.c_str()];
    if( path_str == nil )
        return false;

    _volume.verbose.mounted_at_path = path_str;

    NSURL *const url = [NSURL fileURLWithPath:path_str isDirectory:true];
    if( url == nil )
        return false;

    _volume.verbose.url = url;

    NSString *string;
    NSImage *img;
    NSNumber *number;
    NSError *error;

    if( [url getResourceValue:&string forKey:NSURLVolumeNameKey error:&error] && string != nil )
        _volume.verbose.name = string.UTF8String;

    if( [url getResourceValue:&string forKey:NSURLVolumeLocalizedNameKey error:&error] )
        _volume.verbose.localized_name = string;
    if( !_volume.verbose.localized_name )
        _volume.verbose.localized_name = @"";

    if( [url getResourceValue:&img forKey:NSURLEffectiveIconKey error:&error] )
        _volume.verbose.icon = img;
    else
        _volume.verbose.icon = nil;

    if( [url getResourceValue:&number forKey:NSURLVolumeIsEjectableKey error:&error] )
        _volume.mount_flags.ejectable = number.boolValue;
    else
        _volume.mount_flags.ejectable = false;

    if( [url getResourceValue:&number forKey:NSURLVolumeIsRemovableKey error:&error] )
        _volume.mount_flags.removable = number.boolValue;
    else
        _volume.mount_flags.removable = false;

    if( [url getResourceValue:&number forKey:NSURLVolumeIsInternalKey error:&error] )
        _volume.mount_flags.internal = number.boolValue;
    else
        _volume.mount_flags.internal = false;

    return true;
}

void NativeFSManagerImpl::DispatchAsyncMount(const std::shared_ptr<VolumeState> &_state,
                                             std::string _on_path,
                                             uint64_t _seq)
{
    // presumably called from main thread, so go async to keep UI smooth
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_HIGH, 0),
                   [state = _state, on_path = std::move(_on_path), seq = _seq] {
                       const auto finish_task = at_scope_end([state] {
                           const std::unique_lock lock{state->lock};
                           --state->active_async_mounts;
                           state->async_mount_cv.notify_all();
                       });

                       std::function<bool(NativeFileSystemInfo &)> fetcher;
                       {
                           const std::shared_lock lock{state->lock};
                           if( !state->alive )
                               return;
                           const auto it = state->pending_mounts.find(on_path);
                           if( it == state->pending_mounts.end() || it->second != seq )
                               return;
                           fetcher = state->info_fetcher;
                       }
                       const auto volume = std::make_shared<NativeFileSystemInfo>();
                       volume->mounted_at_path = on_path;
                       const bool ok = fetcher ? fetcher(*volume) : GetAllInfos(*volume);

                       const std::unique_lock lock{state->lock};
                       if( !state->alive )
                           return;
                       const auto it = state->pending_mounts.find(on_path);
                       if( it == state->pending_mounts.end() || it->second != seq )
                           return;
                       state->pending_mounts.erase(it);
                       if( ok )
                           state->InsertNewVolume_Unlocked(volume);
                   });
}

void NativeFSManagerImpl::OnDidMount(const std::string &_on_path)
{
    const auto state = m_State;
    uint64_t seq = 0;
    {
        const std::unique_lock lock{state->lock};
        if( !state->alive )
            return;
        seq = ++state->mount_sequence;
        state->pending_mounts[_on_path] = seq;
        ++state->active_async_mounts;
    }

    DispatchAsyncMount(state, _on_path, seq);
}

void NativeFSManagerImpl::VolumeState::InsertNewVolume_Unlocked(const std::shared_ptr<NativeFileSystemInfo> &_volume)
{
    const auto pred = [=](const std::shared_ptr<NativeFileSystemInfo> &_v) {
        return _v->mounted_at_path == _volume->mounted_at_path;
    };
    const auto it = std::ranges::find_if(volumes, pred);
    if( it != std::end(volumes) )
        *it = _volume;
    else
        volumes.emplace_back(_volume);

    volume_lookup.Insert(_volume, EnsureTrailingSlash(_volume->mounted_at_path));
}

uint64_t NativeFSManagerImpl::AddWillUnmountObserver(UnmountCallback _callback)
{
    if( !_callback )
        return 0;
    const std::lock_guard lock{m_UnmountState->lock};
    const uint64_t ticket = m_UnmountState->next_ticket++;
    m_UnmountState->observers.push_back(UnmountObserver{.ticket = ticket, .callback = std::move(_callback)});
    return ticket;
}

void NativeFSManagerImpl::RemoveWillUnmountObserver(uint64_t _ticket)
{
    if( _ticket == 0 )
        return;
    const std::lock_guard lock{m_UnmountState->lock};
    std::erase_if(m_UnmountState->observers, [_ticket](const UnmountObserver &_obs) { return _obs.ticket == _ticket; });
}

void NativeFSManagerImpl::NotifyWillUnmountImpl(const std::shared_ptr<UnmountState> &_unmount_state,
                                                const std::string &_on_path)
{
    if( !_unmount_state || _on_path.empty() )
        return;

    std::vector<UnmountCallback> callbacks;
    {
        const std::lock_guard lock{_unmount_state->lock};
        if( !_unmount_state->alive )
            return;
        const auto now = std::chrono::steady_clock::now();
        std::erase_if(_unmount_state->recent_will_unmounts,
                      [now](const auto &_entry) { return now - _entry.second > std::chrono::seconds{10}; });
        _unmount_state->recent_will_unmounts.emplace_back(_on_path, now);
        callbacks.reserve(_unmount_state->observers.size());
        for( const auto &obs : _unmount_state->observers )
            if( obs.callback )
                callbacks.push_back(obs.callback);
    }
    for( const auto &cb : callbacks )
        cb(_on_path);

    const auto post_ui_notification = [_on_path] {
        NSString *const ns_path = [NSString stringWithUTF8StdString:_on_path];
        if( ns_path == nil )
            return;
        NSString *const notif_name = [[NSString alloc] initWithBytes:VolumeWillUnmountNotification.data()
                                                              length:VolumeWillUnmountNotification.size()
                                                            encoding:NSUTF8StringEncoding];
        [NSNotificationCenter.defaultCenter postNotificationName:notif_name object:nil userInfo:@{@"path": ns_path}];
    };
    if( dispatch_is_main_queue() )
        post_ui_notification();
    else
        dispatch_to_main_queue([_unmount_state, post_ui_notification] {
            {
                const std::lock_guard lock{_unmount_state->lock};
                if( !_unmount_state->alive )
                    return;
            }
            post_ui_notification();
        });
}

void NativeFSManagerImpl::NotifyWillUnmount(const std::string &_on_path)
{
    NotifyWillUnmountImpl(m_UnmountState, _on_path);
}

void NativeFSManagerImpl::OnWillUnmount(const std::string &_on_path)
{
    NotifyWillUnmount(_on_path);
}

void NativeFSManagerImpl::OnDidUnmount(const std::string &_on_path)
{
    {
        const std::unique_lock lock{m_State->lock};
        m_State->pending_mounts.erase(_on_path);
        const auto pred = [=](std::shared_ptr<NativeFileSystemInfo> &_v) { return _v->mounted_at_path == _on_path; };
        const auto it = std::ranges::find_if(m_State->volumes, pred);
        if( it != std::end(m_State->volumes) )
            m_State->volumes.erase(it);

        m_State->volume_lookup.Remove(EnsureTrailingSlash(_on_path));
    }

    if( !_on_path.empty() ) {
        // On forced unmount or physical USB yank, macOS may post DidUnmount without WillUnmount.
        // Deliver pre-unmount cache/watcher/UI cleanup if WillUnmount was not recently seen.
        bool already_notified = false;
        {
            const std::lock_guard lock{m_UnmountState->lock};
            const auto now = std::chrono::steady_clock::now();
            std::erase_if(m_UnmountState->recent_will_unmounts,
                          [now](const auto &_entry) { return now - _entry.second > std::chrono::seconds{10}; });
            for( auto it = m_UnmountState->recent_will_unmounts.begin();
                 it != m_UnmountState->recent_will_unmounts.end();
                 ++it ) {
                if( it->first == _on_path ) {
                    already_notified = true;
                    m_UnmountState->recent_will_unmounts.erase(it);
                    break;
                }
            }
        }
        if( !already_notified )
            NotifyWillUnmount(_on_path);

        const auto notify_dir_update = [_on_path] { FSEventsDirUpdate::Instance().OnVolumeDidUnmount(_on_path); };
        if( dispatch_is_main_queue() )
            notify_dir_update();
        else
            dispatch_to_main_queue(notify_dir_update);
    }
}

void NativeFSManagerImpl::OnDidRename(const std::string &_old_path, const std::string &_new_path)
{
    const auto state = m_State;
    const auto alive = m_Alive;
    const auto unmount_state = m_UnmountState;
    const bool path_changed = !_old_path.empty() && _old_path != _new_path;

    std::function<bool(NativeFileSystemInfo &)> fetcher;
    uint64_t new_path_seq = 0;
    bool should_notify_old_unmount = false;
    bool dispatch_async_mount = false;
    {
        const std::unique_lock lock{state->lock};
        if( !state->alive )
            return;
        state->pending_mounts.erase(_old_path);
        state->pending_mounts.erase(_new_path);

        const auto pred = [&](const std::shared_ptr<NativeFileSystemInfo> &_v) {
            return _v->mounted_at_path == _old_path;
        };
        if( const auto old_it = std::ranges::find_if(state->volumes, pred); old_it != std::end(state->volumes) ) {
            if( path_changed ) {
                state->volumes.erase(old_it);
                state->volume_lookup.Remove(EnsureTrailingSlash(_old_path));
                should_notify_old_unmount = true;
            }
            if( !_new_path.empty() ) {
                fetcher = state->info_fetcher;
                new_path_seq = ++state->mount_sequence;
                state->pending_mounts[_new_path] = new_path_seq;
            }
        }
        else if( !_new_path.empty() ) {
            new_path_seq = ++state->mount_sequence;
            state->pending_mounts[_new_path] = new_path_seq;
            ++state->active_async_mounts;
            dispatch_async_mount = true;
        }
    }

    if( dispatch_async_mount ) {
        DispatchAsyncMount(state, _new_path, new_path_seq);
        return;
    }

    if( should_notify_old_unmount ) {
        NotifyWillUnmountImpl(unmount_state, _old_path);
        const auto notify_dir_update = [alive, _old_path] {
            if( !alive->load(std::memory_order_acquire) )
                return;
            FSEventsDirUpdate::Instance().OnVolumeDidUnmount(_old_path);
        };
        if( dispatch_is_main_queue() )
            notify_dir_update();
        else
            dispatch_to_main_queue(notify_dir_update);
    }

    if( new_path_seq == 0 )
        return;

    // Rebuild volume info off-lock so published NativeFileSystemInfo objects stay immutable
    // and callers never block on NSURL resource I/O.
    const auto updated = std::make_shared<NativeFileSystemInfo>();
    updated->mounted_at_path = _new_path;
    const bool ok = fetcher ? fetcher(*updated) : GetAllInfos(*updated);

    {
        const std::unique_lock lock{state->lock};
        if( state->alive ) {
            const auto pending_it = state->pending_mounts.find(_new_path);
            if( pending_it != state->pending_mounts.end() && pending_it->second == new_path_seq ) {
                state->pending_mounts.erase(pending_it);
                if( ok )
                    state->InsertNewVolume_Unlocked(updated);
            }
        }
    }
}

std::vector<NativeFSManager::Info> NativeFSManagerImpl::Volumes() const
{
    const std::shared_lock lock{m_State->lock};
    std::vector<NativeFSManager::Info> volumes(std::begin(m_State->volumes), std::end(m_State->volumes));
    return volumes;
}

static bool UpdateSpaceInfo(NativeFileSystemInfo &_volume)
{
    struct statfs stat;

    if( statfs(_volume.mounted_at_path.c_str(), &stat) != 0 )
        return false;

    _volume.basic.total_blocks = stat.f_blocks;
    _volume.basic.free_blocks = stat.f_bfree;
    _volume.basic.available_blocks = stat.f_bavail;

    _volume.basic.total_bytes = _volume.basic.block_size * _volume.basic.total_blocks;
    _volume.basic.free_bytes = _volume.basic.block_size * _volume.basic.free_blocks;
    _volume.basic.available_bytes = _volume.basic.block_size * _volume.basic.available_blocks;

    return true;
}

void NativeFSManagerImpl::UpdateSpaceInformation(const Info &_volume)
{
    if( !_volume )
        return;

    UpdateSpaceInfo(const_cast<NativeFileSystemInfo &>(*_volume.get()));
}

NativeFSManager::Info NativeFSManagerImpl::VolumeFromFD(int _fd) const noexcept
{
    struct statfs info;
    if( fstatfs(_fd, &info) < 0 )
        return nullptr;

    return VolumeFromMountPoint(info.f_mntonname);
}

NativeFSManager::Info NativeFSManagerImpl::VolumeFromPathFast(std::string_view _path) const noexcept
{
    const std::shared_lock lock{m_State->lock};
    return m_State->volume_lookup.FindVolumeForLocation(_path);
}

NativeFSManager::Info NativeFSManagerImpl::VolumeFromMountPoint(std::string_view _mount_point) const noexcept
{
    if( _mount_point.empty() )
        return nullptr;

    const std::shared_lock lock{m_State->lock};
    return m_State->VolumeFromMountPoint_Unlocked(_mount_point);
}

NativeFSManagerImpl::Info
NativeFSManagerImpl::VolumeState::VolumeFromMountPoint_Unlocked(std::string_view _mount_point) const noexcept
{
    if( _mount_point.empty() )
        return nullptr;
    const auto it = std::ranges::find_if(volumes, [=](auto &_) { return _->mounted_at_path == _mount_point; });
    if( it != std::end(volumes) )
        return *it;
    return nullptr;
}

NativeFSManagerImpl::Info
NativeFSManagerImpl::VolumeState::VolumeFromBSDName_Unlocked(std::string_view _bsd_name) const noexcept
{
    // not sure how legit this is...
    const auto device = "/dev/" + std::string(_bsd_name);
    const auto it = std::ranges::find_if(volumes, [&](auto &_) { return _->mounted_from_name == device; });
    if( it != std::end(volumes) )
        return *it;
    return nullptr;
}

NativeFSManager::Info NativeFSManagerImpl::VolumeFromPathInState(const std::shared_ptr<VolumeState> &_state,
                                                                 std::string_view _path) noexcept
{
    if( !_state || _path.empty() )
        return nullptr;

    nc::StackAllocator alloc;
    const std::pmr::string path(_path, &alloc);
    struct statfs info{};
    if( statfs(path.c_str(), &info) < 0 )
        return nullptr;

    const std::shared_lock lock{_state->lock};
    if( !_state->alive )
        return nullptr;
    return _state->VolumeFromMountPoint_Unlocked(info.f_mntonname);
}

NativeFSManager::Info NativeFSManagerImpl::VolumeFromPath(std::string_view _path) const noexcept
{
    return VolumeFromPathInState(m_State, _path);
}

static bool IsVolumeInfoEjectable(const NativeFileSystemInfo &_volume) noexcept
{
    using namespace std::string_view_literals;
    static const auto excl_list = std::initializer_list<std::string_view>{"/net"sv, "/dev"sv, "/home"sv};

    if( std::ranges::find(excl_list, _volume.mounted_at_path) != excl_list.end() )
        return false;

    return _volume.mount_flags.ejectable || _volume.mount_flags.removable || !_volume.mount_flags.internal ||
           !_volume.mount_flags.local;
}

static std::optional<std::string> CopyDiskVolumeUUID(DADiskRef _disk)
{
    if( _disk == nullptr )
        return std::nullopt;
    const auto desc = base::CFPtr<CFDictionaryRef>::adopt(DADiskCopyDescription(_disk));
    if( !desc )
        return std::nullopt;
    const auto *raw_uuid = CFDictionaryGetValue(desc.get(), kDADiskDescriptionVolumeUUIDKey);
    if( raw_uuid == nullptr || CFGetTypeID(raw_uuid) != CFUUIDGetTypeID() )
        return std::nullopt;
    const auto uuid_str =
        base::CFPtr<CFStringRef>::adopt(CFUUIDCreateString(kCFAllocatorDefault, static_cast<CFUUIDRef>(raw_uuid)));
    if( !uuid_str )
        return std::nullopt;
    std::string uuid = base::CFStringGetUTF8StdString(uuid_str.get());
    if( uuid.empty() )
        return std::nullopt;
    return uuid;
}

static std::optional<std::string> CopyDiskVolumePath(DADiskRef _disk)
{
    if( _disk == nullptr )
        return std::nullopt;
    const auto desc = base::CFPtr<CFDictionaryRef>::adopt(DADiskCopyDescription(_disk));
    if( !desc )
        return std::nullopt;
    const auto *raw_url = CFDictionaryGetValue(desc.get(), kDADiskDescriptionVolumePathKey);
    if( raw_url == nullptr || CFGetTypeID(raw_url) != CFURLGetTypeID() )
        return std::nullopt;
    const auto url = static_cast<CFURLRef>(raw_url);
    char fs_path[PATH_MAX];
    if( CFURLGetFileSystemRepresentation(
            url, true, reinterpret_cast<UInt8 *>(fs_path), static_cast<CFIndex>(sizeof(fs_path))) &&
        fs_path[0] != '\0' ) {
        return std::string{fs_path};
    }
    const auto cf_path = base::CFPtr<CFStringRef>::adopt(CFURLCopyFileSystemPath(url, kCFURLPOSIXPathStyle));
    if( !cf_path )
        return std::nullopt;
    std::string path = base::CFStringGetUTF8StdString(cf_path.get());
    if( path.empty() )
        return std::nullopt;
    return path;
}

static std::string NormalizeVolumePathNFD(std::string_view _path)
{
    while( _path.size() > 1 && _path.back() == '/' )
        _path.remove_suffix(1);
    if( _path.empty() )
        return {};
    const bool is_ascii =
        std::ranges::all_of(_path, [](char _c) noexcept { return static_cast<unsigned char>(_c) < 0x80; });
    if( is_ascii )
        return std::string{_path};

    const auto cf_str =
        base::CFPtr<CFStringRef>::adopt(CFStringCreateWithBytes(kCFAllocatorDefault,
                                                                reinterpret_cast<const UInt8 *>(_path.data()),
                                                                static_cast<CFIndex>(_path.size()),
                                                                kCFStringEncodingUTF8,
                                                                false));
    if( !cf_str )
        return std::string{_path};
    const auto cf_mut =
        base::CFPtr<CFMutableStringRef>::adopt(CFStringCreateMutableCopy(kCFAllocatorDefault, 0, cf_str.get()));
    if( !cf_mut )
        return std::string{_path};
    CFStringNormalize(cf_mut.get(), kCFStringNormalizationFormD);
    std::string normalized = base::CFStringGetUTF8StdString(cf_mut.get());
    while( normalized.size() > 1 && normalized.back() == '/' )
        normalized.pop_back();
    return normalized;
}

bool VolumePathsMatch(std::string_view _a, std::string_view _b) noexcept;
bool MatchesNetworkMountEntry(const NativeFileSystemInfo &_volume, const struct statfs &_entry) noexcept;

bool VolumePathsMatch(std::string_view _a, std::string_view _b) noexcept
{
    if( _a.empty() || _b.empty() )
        return false;
    try {
        const std::string na = NormalizeVolumePathNFD(_a);
        const std::string nb = NormalizeVolumePathNFD(_b);
        if( na.empty() || nb.empty() )
            return false;
        return na == nb;
    } catch( ... ) {
        return false;
    }
}

bool MatchesNetworkMountEntry(const NativeFileSystemInfo &_volume, const struct statfs &_entry) noexcept
{
    if( _volume.mounted_from_name.empty() || _entry.f_mntfromname[0] == '\0' )
        return false;
    if( _entry.f_mntfromname != _volume.mounted_from_name )
        return false;
    if( _entry.f_fsid.val[0] != _volume.basic.fs_id.val[0] || _entry.f_fsid.val[1] != _volume.basic.fs_id.val[1] )
        return false;
    return VolumePathsMatch(_entry.f_mntonname, _volume.mounted_at_path);
}

static bool NetworkMountStillPresent(const NativeFileSystemInfo &_volume) noexcept
{
    struct statfs *entries = nullptr;
    const int count = getmntinfo_r_np(&entries, MNT_NOWAIT);
    const auto free_entries = at_scope_end([&] { std::free(entries); });
    if( count <= 0 || entries == nullptr )
        return false;

    for( int i = 0; i < count; ++i ) {
        if( MatchesNetworkMountEntry(_volume, entries[i]) )
            return true;
    }
    return false;
}

bool NativeFSManagerImpl::MatchesDiskIdentity(std::optional<std::string_view> _expected_bsd,
                                              std::string_view _actual_bsd,
                                              std::optional<std::string_view> _expected_uuid,
                                              std::optional<std::string_view> _actual_uuid,
                                              bool _require_uuid) noexcept
{
    const bool bsd_ok =
        _expected_bsd.has_value() ? (!_actual_bsd.empty() && *_expected_bsd == _actual_bsd) : _actual_bsd.empty();
    const bool uuid_ok =
        _require_uuid ? (_expected_uuid.has_value() && !_expected_uuid->empty() && _actual_uuid.has_value() &&
                         !_actual_uuid->empty() && *_expected_uuid == *_actual_uuid)
                      : (!_expected_uuid ||
                         (!_expected_uuid->empty() && _actual_uuid.has_value() && *_expected_uuid == *_actual_uuid));
    return bsd_ok && uuid_ok;
}

bool NativeFSManagerImpl::IsVolumeContainingPathEjectable(const std::string &_path)
{
    // Fast non-blocking lexical lookup for UI hints (e.g. menu enablement); EjectVolumeContainingPath()
    // resolves the actual filesystem via statfs() off the main thread before unmounting.
    const auto volume = VolumeFromPathFast(_path);
    if( !volume )
        return false;

    return IsVolumeInfoEjectable(*volume);
}

void NativeFSManagerImpl::EjectVolumeContainingPath(const std::string &_path)
{
    dispatch_to_background([state = m_State, alive = m_Alive, unmount_state = m_UnmountState, _path] {
        if( !alive->load(std::memory_order_acquire) )
            return;
        // Resolve the real mounted filesystem via statfs() so symlinks pointing across volumes eject the target.
        auto volume = VolumeFromPathInState(state, _path);
        if( !volume || !IsVolumeInfoEjectable(*volume) )
            return;
        dispatch_to_main_queue([alive, unmount_state, volume = std::move(volume)] {
            if( !alive->load(std::memory_order_acquire) )
                return;
            PerformUnmounting(volume, alive, unmount_state);
        });
    });
}

void NativeFSManagerImpl::PerformUnmounting(const Info &_volume,
                                            const std::shared_ptr<std::atomic_bool> &_alive,
                                            const std::shared_ptr<UnmountState> &_unmount_state)
{
    dispatch_assert_main_queue();

    if( _volume->fs_type_name == "apfs" ) {
        PerformAPFSUnmounting(_volume, _alive, _unmount_state);
    }
    else {
        PerformGenericUnmounting(_volume, _unmount_state);
    }
}

static std::optional<std::string_view> APFSContainerPrefix(std::string_view _bsd_name) noexcept
{
    if( !_bsd_name.starts_with("disk") )
        return std::nullopt;
    size_t pos = 4;
    if( pos >= _bsd_name.size() || _bsd_name[pos] < '0' || _bsd_name[pos] > '9' )
        return std::nullopt;
    while( pos < _bsd_name.size() && _bsd_name[pos] >= '0' && _bsd_name[pos] <= '9' )
        ++pos;
    if( pos >= _bsd_name.size() || _bsd_name[pos] != 's' )
        return std::nullopt;
    return _bsd_name.substr(0, pos + 1); // e.g. "disk3s"
}

void NativeFSManagerImpl::InjectRootFirmlinks()
{
    // Resolve /System/Volumes/Data directly from m_State->volumes without spawning diskutil in ctor.
    const auto root = m_State->VolumeFromMountPoint_Unlocked("/");
    if( root == nullptr || root->fs_type_name != "apfs" )
        return;

    const auto root_bsd_name = GetBSDName(*root);
    if( !root_bsd_name )
        return;
    const auto root_prefix = APFSContainerPrefix(*root_bsd_name);
    if( !root_prefix )
        return;

    const auto data_volume_ptr = m_State->VolumeFromMountPoint_Unlocked("/System/Volumes/Data");
    if( data_volume_ptr == nullptr || data_volume_ptr->fs_type_name != "apfs" )
        return;
    const auto data_bsd_name = GetBSDName(*data_volume_ptr);
    if( !data_bsd_name )
        return;
    const auto data_prefix = APFSContainerPrefix(*data_bsd_name);
    if( !data_prefix || *data_prefix != *root_prefix )
        return;

    m_State->root_firmlinks = m_RootFirmlinks;
    m_State->root_data_volume = std::const_pointer_cast<NativeFileSystemInfo>(data_volume_ptr);
    for( const auto &firmlink : m_RootFirmlinks )
        m_State->volume_lookup.Insert(data_volume_ptr, EnsureTrailingSlash(firmlink.target));
}

static void GenericDiskUnmountCallback(DADiskRef _disk, DADissenterRef _dissenter, void * /*_context*/)
{
    if( _dissenter != nullptr )
        return;

    const auto whole_disk = DADiskCopyWholeDisk(_disk);
    if( whole_disk == nullptr )
        return;
    const auto release_disk = at_scope_end([=] { CFRelease(whole_disk); });

    DADiskEject(whole_disk, kDADiskEjectOptionDefault, nullptr, nullptr);
}

void NativeFSManagerImpl::PerformGenericUnmounting(const Info &_volume,
                                                   const std::shared_ptr<UnmountState> &_unmount_state)
{
    const auto url = (__bridge CFURLRef)_volume->verbose.url;
    if( url == nullptr )
        return;
    const auto session = DASessionForMainThread();
    const auto disk = base::CFPtr<DADiskRef>::adopt(DADiskCreateFromVolumePath(kCFAllocatorDefault, session, url));
    if( !disk )
        return;

    const auto expected_bsd = GetBSDName(*_volume);
    const char *const actual_bsd_cstr = DADiskGetBSDName(disk.get());
    const std::string_view actual_bsd = actual_bsd_cstr != nullptr ? actual_bsd_cstr : "";
    if( !MatchesDiskIdentity(expected_bsd, actual_bsd, std::nullopt, std::nullopt) )
        return;

    if( !expected_bsd ) {
        const auto disk_volume_path = CopyDiskVolumePath(disk.get());
        if( !disk_volume_path || !VolumePathsMatch(*disk_volume_path, _volume->mounted_at_path) )
            return;
        if( !NetworkMountStillPresent(*_volume) ) {
            Log::Warn("Aborting unmount of '{}' ({}): original network mount is no longer present",
                      _volume->mounted_at_path,
                      _volume->mounted_from_name);
            return;
        }
    }

    NotifyWillUnmountImpl(_unmount_state, _volume->mounted_at_path);

    if( _volume->mount_flags.ejectable ) {
        DADiskUnmount(disk.get(), kDADiskUnmountOptionForce, GenericDiskUnmountCallback, nullptr);
    }
    else {
        DADiskUnmount(disk.get(), kDADiskUnmountOptionForce, nullptr, nullptr);
    }
}

struct APFSUnmountingContext {
    APFSUnmountingContext(nc::utility::APFSTree _tree, const NativeFSManager::Info &_unmounted_volume)
        : apfs_tree(std::move(_tree)), unmounted_volume(_unmounted_volume)
    {
    }

    nc::utility::APFSTree apfs_tree;
    NativeFSManager::Info unmounted_volume;
};

static void APFSUnmountCallback([[maybe_unused]] DADiskRef _disk, DADissenterRef _dissenter, void *_context)
{
    const auto context = std::unique_ptr<APFSUnmountingContext>{static_cast<APFSUnmountingContext *>(_context)};

    if( _dissenter != nullptr )
        return;

    const auto volume_bsd_name = GetBSDName(*context->unmounted_volume);
    if( volume_bsd_name == std::nullopt )
        return;

    const auto apfs_container = context->apfs_tree.FindContainerOfVolume(*volume_bsd_name);
    if( apfs_container == std::nullopt )
        return;

    // TODO:
    // do we need to check whether other volumes in this container are not mounted at the moment?
    // is it guaranteed that the disk will not be ejected while there is still some mounted volume?

    const auto stores = context->apfs_tree.FindPhysicalStoresOfContainer(*apfs_container);
    if( stores == std::nullopt )
        return;

    for( const auto &store : *stores ) {
        const auto store_partition =
            DADiskCreateFromBSDName(kCFAllocatorDefault, DASessionForMainThread(), store.c_str());
        if( store_partition == nullptr )
            continue;
        const auto release_disk = at_scope_end([=] { CFRelease(store_partition); });

        const auto whole_disk = DADiskCopyWholeDisk(store_partition);
        if( whole_disk == nullptr )
            continue;
        const auto release_whole_disk = at_scope_end([=] { CFRelease(whole_disk); });

        DADiskEject(whole_disk, kDADiskEjectOptionDefault, nullptr, nullptr);
    }
}

void NativeFSManagerImpl::PerformAPFSUnmounting(const Info &_volume,
                                                const std::shared_ptr<std::atomic_bool> &_alive,
                                                const std::shared_ptr<UnmountState> &_unmount_state)
{
    const auto url = (__bridge CFURLRef)_volume->verbose.url;
    if( url == nullptr )
        return;
    const auto session = DASessionForMainThread();
    const auto disk = base::CFPtr<DADiskRef>::adopt(DADiskCreateFromVolumePath(kCFAllocatorDefault, session, url));
    if( !disk )
        return;

    const auto expected_bsd = GetBSDName(*_volume);
    if( !expected_bsd )
        return;
    const char *const initial_bsd_cstr = DADiskGetBSDName(disk.get());
    const std::string_view initial_bsd = initial_bsd_cstr != nullptr ? initial_bsd_cstr : "";
    if( !MatchesDiskIdentity(expected_bsd, initial_bsd, std::nullopt, std::nullopt) )
        return;

    const std::optional<std::string> captured_uuid = CopyDiskVolumeUUID(disk.get());
    if( !captured_uuid || captured_uuid->empty() )
        return;

    if( !_volume->mount_flags.ejectable ) {
        NotifyWillUnmountImpl(_unmount_state, _volume->mounted_at_path);
        DADiskUnmount(disk.get(), kDADiskUnmountOptionForce, nullptr, nullptr);
        return;
    }

    const std::string captured_bsd{initial_bsd};

    // Fetch APFS topology off the main thread while retaining the original DADiskRef and volume identity so a
    // replacement volume mounted at the same URL cannot receive the forced unmount.
    dispatch_to_background(
        [alive = _alive, unmount_state = _unmount_state, volume = _volume, disk, captured_bsd, captured_uuid] {
            if( !alive->load(std::memory_order_acquire) )
                return;
            NSDictionary *const apfs_plist = nc::utility::DiskUtility::ListAPFSObjects();
            if( apfs_plist == nil || !alive->load(std::memory_order_acquire) )
                return;
            auto tree = std::make_shared<nc::utility::APFSTree>(apfs_plist);
            dispatch_to_main_queue(
                [alive, unmount_state, volume, disk, captured_bsd, captured_uuid, tree = std::move(tree)] {
                    if( !alive->load(std::memory_order_acquire) )
                        return;
                    const auto mount_url = (__bridge CFURLRef)volume->verbose.url;
                    if( mount_url == nullptr )
                        return;
                    const auto current_disk = base::CFPtr<DADiskRef>::adopt(
                        DADiskCreateFromVolumePath(kCFAllocatorDefault, DASessionForMainThread(), mount_url));
                    if( !current_disk )
                        return;
                    const char *const current_bsd_cstr = DADiskGetBSDName(current_disk.get());
                    const std::string_view current_bsd = current_bsd_cstr != nullptr ? current_bsd_cstr : "";
                    const std::optional<std::string> current_uuid = CopyDiskVolumeUUID(current_disk.get());
                    if( !MatchesDiskIdentity(captured_bsd, current_bsd, captured_uuid, current_uuid, true) )
                        return;
                    NotifyWillUnmountImpl(unmount_state, volume->mounted_at_path);
                    auto context = std::make_unique<APFSUnmountingContext>(std::move(*tree), volume);
                    DADiskUnmount(disk.get(), kDADiskUnmountOptionForce, APFSUnmountCallback, context.release());
                });
        });
}

static bool VolumeHasTrash(const std::string &_volume_path)
{
    const auto url = base::CFPtr<CFURLRef>::adopt(CFURLCreateFromFileSystemRepresentation(
        kCFAllocatorDefault, reinterpret_cast<const UInt8 *>(_volume_path.c_str()), _volume_path.length(), true));
    if( !url )
        return false;

    const auto file_manager = NSFileManager.defaultManager;
    const auto trash = [file_manager URLForDirectory:NSTrashDirectory
                                            inDomain:NSUserDomainMask
                                   appropriateForURL:(__bridge NSURL *)url.get()
                                              create:false
                                               error:nil];
    return trash != nil;
}

static DASessionRef DASessionForMainThread()
{
    dispatch_assert_main_queue();
    static const auto session = [] {
        const auto s = DASessionCreate(kCFAllocatorDefault);
        DASessionScheduleWithRunLoop(s, CFRunLoopGetCurrent(), kCFRunLoopDefaultMode);
        return s;
    }();
    return session;
}

static std::optional<std::string> GetBSDName(const NativeFileSystemInfo &_volume)
{
    const auto &source = _volume.mounted_from_name;
    const auto prefix = std::string_view{"/dev/"};
    if( source.length() <= prefix.length() || !source.starts_with(prefix) )
        return {};

    return source.substr(prefix.length());
}

static std::vector<FirmlinksMappingParser::Firmlink> FetchFirmlinks() noexcept
{
    try {
        std::ifstream in(g_FirmlinksMappingPath, std::ios::in | std::ios::binary);
        if( !in )
            return {};
        std::string mapping;
        in.seekg(0, std::ios::end);
        mapping.resize(in.tellg());
        in.seekg(0, std::ios::beg);
        in.read(mapping.data(), mapping.size());
        in.close();

        return nc::utility::FirmlinksMappingParser::Parse(mapping);
    } catch( ... ) {
        return {};
    }
}

struct NativeFSManagerTestPeer {
    static void SetInfoFetcher(NativeFSManagerImpl &_fsm, std::function<bool(NativeFileSystemInfo &)> _fetcher);
    static void OnDidMount(NativeFSManagerImpl &_fsm, const std::string &_path);
    static void OnDidUnmount(NativeFSManagerImpl &_fsm, const std::string &_path);
    static void OnDidRename(NativeFSManagerImpl &_fsm, const std::string &_old_path, const std::string &_new_path);
    static bool WaitForAsyncMounts(NativeFSManagerImpl &_fsm, std::chrono::milliseconds _timeout);
    static void WaitForAsyncMountsUnconditionally(NativeFSManagerImpl &_fsm);
    static bool WaitForInitialEnrichments(NativeFSManagerImpl &_fsm, std::chrono::milliseconds _timeout);
    static size_t PendingMountCount(const NativeFSManagerImpl &_fsm);
};

void NativeFSManagerTestPeer::SetInfoFetcher(NativeFSManagerImpl &_fsm,
                                             std::function<bool(NativeFileSystemInfo &)> _fetcher)
{
    std::function<bool(NativeFileSystemInfo &)> old_fetcher;
    {
        const std::unique_lock lock{_fsm.m_State->lock};
        old_fetcher = std::exchange(_fsm.m_State->info_fetcher, std::move(_fetcher));
    }
}

void NativeFSManagerTestPeer::OnDidMount(NativeFSManagerImpl &_fsm, const std::string &_path)
{
    _fsm.OnDidMount(_path);
}

void NativeFSManagerTestPeer::OnDidUnmount(NativeFSManagerImpl &_fsm, const std::string &_path)
{
    _fsm.OnDidUnmount(_path);
}

void NativeFSManagerTestPeer::OnDidRename(NativeFSManagerImpl &_fsm,
                                          const std::string &_old_path,
                                          const std::string &_new_path)
{
    _fsm.OnDidRename(_old_path, _new_path);
}

bool NativeFSManagerTestPeer::WaitForAsyncMounts(NativeFSManagerImpl &_fsm, std::chrono::milliseconds _timeout)
{
    std::unique_lock lock{_fsm.m_State->lock};
    return _fsm.m_State->async_mount_cv.wait_for(
        lock, _timeout, [&] { return _fsm.m_State->active_async_mounts == 0; });
}

void NativeFSManagerTestPeer::WaitForAsyncMountsUnconditionally(NativeFSManagerImpl &_fsm)
{
    std::unique_lock lock{_fsm.m_State->lock};
    _fsm.m_State->async_mount_cv.wait(lock, [&] { return _fsm.m_State->active_async_mounts == 0; });
}

bool NativeFSManagerTestPeer::WaitForInitialEnrichments(NativeFSManagerImpl &_fsm, std::chrono::milliseconds _timeout)
{
    std::unique_lock lock{_fsm.m_State->lock};
    return _fsm.m_State->initial_enrichment_cv.wait_for(
        lock, _timeout, [&] { return _fsm.m_State->active_initial_enrichments == 0; });
}

size_t NativeFSManagerTestPeer::PendingMountCount(const NativeFSManagerImpl &_fsm)
{
    const std::shared_lock lock{_fsm.m_State->lock};
    return _fsm.m_State->pending_mounts.size();
}

} // namespace nc::utility

@implementation NCUtilityNativeFSManagerNotificationsReceiver

@synthesize onVolumeDidMount;
@synthesize onVolumeDidRename;
@synthesize onVolumeWillUnmount;
@synthesize onVolumeDidUnmount;

- (void)volumeDidMount:(NSNotification *)_notification
{
    if( self.onVolumeDidMount )
        self.onVolumeDidMount(_notification);
}

- (void)volumeDidRename:(NSNotification *)_notification
{
    if( self.onVolumeDidRename )
        self.onVolumeDidRename(_notification);
}

- (void)volumeWillUnmount:(NSNotification *)_notification
{
    if( self.onVolumeWillUnmount )
        self.onVolumeWillUnmount(_notification);
}

- (void)volumeDidUnmount:(NSNotification *)_notification
{
    if( self.onVolumeDidUnmount )
        self.onVolumeDidUnmount(_notification);
}

@end
