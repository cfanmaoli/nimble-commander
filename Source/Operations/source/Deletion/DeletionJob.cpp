// Copyright (C) 2017-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "DeletionJob.h"
#include "../NativeBulkScan.h"
#include <Utility/PathManip.h>
#include <Utility/NativeFSManager.h>
#include <VFS/Native.h>
#include <Base/StackAllocator.h>
#include <Base/algo.h>
#include <Base/dispatch_cpp.h>
#include <cerrno>
#include <dirent.h>
#include <fcntl.h>
#include <sys/param.h>
#include <sys/stat.h>
#include <algorithm>
#include <thread>
#include <unistd.h>

namespace nc::ops {

namespace {

constexpr size_t kParallelUnlinkThreshold = 8;
constexpr size_t kMaxParallelUnlinkBatch = 512;
constexpr size_t kMaxParallelUnlinkWorkers = 6;
constexpr int kUnlinkNotAttempted = -1;

[[nodiscard]] bool IsSafeLeafName(const std::string_view _name) noexcept
{
    if( _name.empty() || _name == "." || _name == ".." )
        return false;
    return _name.find('/') == std::string_view::npos && _name.find('\0') == std::string_view::npos;
}

} // namespace

DeletionJob::DeletionJob(std::vector<VFSListingItem> _items, DeletionType _type)
{
    m_SourceItems = std::move(_items);
    m_Type = _type;
    if( _type == DeletionType::Trash &&
        !std::ranges::all_of(m_SourceItems, [](auto &i) { return i.Host()->IsNativeFS(); }) )
        throw std::invalid_argument("DeletionJob: invalid work mode for the provided items");
    Statistics().SetPreferredSource(Statistics::SourceType::Items);
}

DeletionJob::~DeletionJob() = default;

void DeletionJob::Perform()
{
    DoScan();

    if( BlockIfPaused(); IsStopped() )
        return;

    DoDelete();
}

void DeletionJob::DoScan()
{
    std::vector<char> bulk_scratch;
    for( int i = 0, e = static_cast<int>(m_SourceItems.size()); i != e; ++i ) {
        if( BlockIfPaused(); IsStopped() )
            return;

        const auto &item = m_SourceItems[i];
        Statistics().CommitEstimated(Statistics::SourceType::Items, 1);

        if( item.UnixType() == DT_DIR ) {
            m_Paths.push_back(EnsureTrailingSlash(std::string{item.Filename()}), nullptr);
            SourceItem si;
            si.listing_item_index = i;
            si.filename = &m_Paths.back();
            si.parent = nullptr;
            si.type = m_Type;
            m_Script.emplace(si);

            const auto nonempty_rm = bool(item.Host()->Features() & vfs::HostFeatures::NonEmptyRmDir);
            if( m_Type == DeletionType::Permanent && !nonempty_rm )
                ScanDirectory(item.Path(), i, si.filename, bulk_scratch);
        }
        else {
            const auto is_ea_storage = IsEAStorage(*item.Host(), item.Directory(), item.FilenameC(), item.UnixType());
            if( !is_ea_storage ) {
                m_Paths.push_back(std::string{item.Filename()}, nullptr);
                SourceItem si;
                si.listing_item_index = i;
                si.filename = &m_Paths.back();
                si.parent = nullptr;
                si.type = m_Type;
                m_Script.emplace(si);
            }
        }
    }
}

void DeletionJob::ScanDirectory(const std::string &_path,
                                int _listing_item_index,
                                const base::chained_strings::node *_prefix,
                                std::vector<char> &_bulk_scratch)
{
    auto &vfs = *m_SourceItems[_listing_item_index].Host();

    if( CanUseNativeBulkScan(vfs) ) {
        const std::string scan_path = EnsureNoTrailingSlash(_path);
        while( true ) {
            if( BlockIfPaused(); IsStopped() )
                return;

            auto bulk =
                ReadNativeDirBulk(scan_path, BulkScanAttrs::Basic, /*_follow_symlinks=*/false, _bulk_scratch, [this] {
                    if( BlockIfPaused(); IsStopped() )
                        return true;
                    return false;
                });
            if( bulk.status == BulkScanStatus::Cancelled || IsStopped() )
                return;
            if( bulk.status == BulkScanStatus::Unsupported )
                break; // fall back to vfs.IterateDirectoryListing
            if( bulk.status == BulkScanStatus::AccessError ) {
                switch( m_OnReadDirError(Error{Error::POSIX, bulk.error_code}, _path, vfs) ) {
                    case ReadDirErrorResolution::Retry:
                        continue;
                    case ReadDirErrorResolution::Stop:
                        Stop();
                        [[fallthrough]];
                    case ReadDirErrorResolution::Skip:
                        return;
                }
            }
            if( std::ranges::any_of(bulk.entries, [](const BulkScanEntry &_e) { return _e.error != 0; }) )
                break; // fall back to vfs.IterateDirectoryListing so no entry with error != 0 is misclassified

            // Emit leaf entries of this directory contiguously before recursing into subdirs so
            // all leaves of a directory stay adjacent in m_Script and bulk.entries is freed
            // before descending.
            std::vector<std::string> subdirs;
            for( auto &e : bulk.entries ) {
                if( BlockIfPaused(); IsStopped() )
                    return;

                if( S_ISDIR(e.stat.mode) ) {
                    subdirs.emplace_back(std::move(e.name));
                }
                else {
                    Statistics().CommitEstimated(Statistics::SourceType::Items, 1);
                    const auto unix_type = static_cast<uint8_t>(IFTODT(e.stat.mode));
                    const auto is_ea_storage = IsEAStorage(vfs, _path, e.name, unix_type);
                    if( !is_ea_storage ) {
                        m_Paths.push_back(e.name, _prefix);
                        SourceItem si;
                        si.listing_item_index = _listing_item_index;
                        si.filename = &m_Paths.back();
                        si.parent = _prefix;
                        si.type = DeletionType::Permanent;
                        m_Script.emplace(si);
                    }
                }
            }
            bulk.entries.clear();
            bulk.entries.shrink_to_fit();

            const std::string dir_prefix = EnsureTrailingSlash(_path);
            for( const auto &subdir : subdirs ) {
                if( BlockIfPaused(); IsStopped() )
                    return;

                Statistics().CommitEstimated(Statistics::SourceType::Items, 1);
                m_Paths.push_back(EnsureTrailingSlash(subdir), _prefix);
                SourceItem si;
                si.listing_item_index = _listing_item_index;
                si.filename = &m_Paths.back();
                si.parent = _prefix;
                si.type = DeletionType::Permanent;
                m_Script.emplace(si);

                ScanDirectory(dir_prefix + subdir, _listing_item_index, si.filename, _bulk_scratch);
            }
            return;
        }
    }

    struct Entry {
        VFSDirEnt::Type type;
        std::string name;
    };

    std::vector<Entry> dir_entries;
    const auto it_callback = [&](const VFSDirEnt &_entry) {
        dir_entries.emplace_back(_entry.type, std::string{_entry.name});
        return true;
    };
    while( true ) {
        if( BlockIfPaused(); IsStopped() )
            return;

        if( const std::expected<void, Error> rc = vfs.IterateDirectoryListing(_path, it_callback); rc )
            break;
        else
            switch( m_OnReadDirError(rc.error(), _path, vfs) ) {
                case ReadDirErrorResolution::Retry:
                    dir_entries.clear();
                    continue;
                case ReadDirErrorResolution::Stop:
                    Stop();
                    [[fallthrough]];
                case ReadDirErrorResolution::Skip:
                    return;
            }
    }

    for( const auto &e : dir_entries ) {
        if( BlockIfPaused(); IsStopped() )
            return;

        Statistics().CommitEstimated(Statistics::SourceType::Items, 1);
        if( e.type == DT_DIR ) {
            m_Paths.push_back(EnsureTrailingSlash(e.name), _prefix);
            SourceItem si;
            si.listing_item_index = _listing_item_index;
            si.filename = &m_Paths.back();
            si.parent = _prefix;
            si.type = DeletionType::Permanent;
            m_Script.emplace(si);

            ScanDirectory(EnsureTrailingSlash(_path) + e.name, _listing_item_index, si.filename, _bulk_scratch);
        }
        else {
            const auto is_ea_storage = IsEAStorage(vfs, _path, e.name, static_cast<uint8_t>(e.type));
            if( !is_ea_storage ) {
                m_Paths.push_back(e.name, _prefix);
                SourceItem si;
                si.listing_item_index = _listing_item_index;
                si.filename = &m_Paths.back();
                si.parent = _prefix;
                si.type = DeletionType::Permanent;
                m_Script.emplace(si);
            }
        }
    }
}

void DeletionJob::DoDelete()
{
    std::vector<VFSHostPtr> unique_hosts;
    std::vector<VFSHost::WriteBatchGuard> batches;
    for( const auto &item : m_SourceItems ) {
        const auto &host = item.Host();
        if( host && std::ranges::find(unique_hosts, host) == unique_hosts.end() ) {
            unique_hosts.push_back(host);
            batches.emplace_back(host);
        }
    }

    std::vector<SourceItem> leaf_batch;
    while( !m_Script.empty() ) {
        if( BlockIfPaused(); IsStopped() )
            return;

        const auto entry = m_Script.top();
        m_Script.pop();

        const auto &vfs = m_SourceItems[entry.listing_item_index].Host();
        const auto type = entry.type;

        if( type == DeletionType::Permanent ) {
            const std::string &base_dir = m_SourceItems[entry.listing_item_index].Directory();
            const std::string_view leaf_name{entry.filename->c_str(), entry.filename->size()};
            const bool is_dir =
                leaf_name.empty() ? utility::PathManip::HasTrailingSlash(base_dir + entry.filename->to_str_with_pref())
                                  : utility::PathManip::HasTrailingSlash(leaf_name);
            if( is_dir ) {
                DoRmDir(base_dir + entry.filename->to_str_with_pref(), *vfs);
                continue;
            }

            const bool eligible_for_parallel = m_Type == DeletionType::Permanent &&
                                               m_Script.size() + 1 >= kParallelUnlinkThreshold &&
                                               CanUseNativeBulkScan(*vfs) && IsSafeLeafName(leaf_name) &&
                                               utility::PathManip::HasTrailingSlash(base_dir);
            if( eligible_for_parallel ) {
                leaf_batch.clear();
                leaf_batch.push_back(entry);

                while( !m_Script.empty() && leaf_batch.size() < kMaxParallelUnlinkBatch ) {
                    const auto &next = m_Script.top();
                    if( next.type != DeletionType::Permanent )
                        break;
                    const bool same_parent =
                        (entry.parent != nullptr)
                            ? (next.listing_item_index == entry.listing_item_index && next.parent == entry.parent)
                            : (next.parent == nullptr && m_SourceItems[next.listing_item_index].Host() == vfs &&
                               m_SourceItems[next.listing_item_index].Directory() == base_dir);
                    if( !same_parent )
                        break;
                    const std::string_view next_leaf{next.filename->c_str(), next.filename->size()};
                    if( !IsSafeLeafName(next_leaf) )
                        break;
                    leaf_batch.push_back(next);
                    m_Script.pop();
                }

                const std::string parent_dir =
                    (entry.parent != nullptr) ? (base_dir + entry.parent->to_str_with_pref()) : base_dir;
                if( leaf_batch.size() >= kParallelUnlinkThreshold &&
                    utility::PathManip::HasTrailingSlash(parent_dir) ) {
                    DoUnlinkBatch(leaf_batch, parent_dir, *vfs);
                    continue;
                }

                size_t remaining = leaf_batch.size();
                m_PendingBatchItems.store(remaining, std::memory_order_relaxed);
                const auto clear_pending =
                    at_scope_end([this] { m_PendingBatchItems.store(0, std::memory_order_relaxed); });
                for( size_t i = 0; i < leaf_batch.size(); ++i ) {
                    --remaining;
                    m_PendingBatchItems.store(remaining, std::memory_order_relaxed);
                    if( i > 0 ) {
                        if( BlockIfPaused(); IsStopped() )
                            return;
                    }
                    const auto &item = leaf_batch[i];
                    const auto path =
                        m_SourceItems[item.listing_item_index].Directory() + item.filename->to_str_with_pref();
                    DoUnlink(path, *vfs);
                    if( IsStopped() )
                        return;
                }
                continue;
            }

            DoUnlink(base_dir + entry.filename->to_str_with_pref(), *vfs);
        }
        else {
            const auto path = m_SourceItems[entry.listing_item_index].Directory() + entry.filename->to_str_with_pref();
            DoTrash(path, *vfs, entry);
        }
    }

    if( BlockIfPaused(); IsStopped() )
        return;

    for( size_t i = 0; i < batches.size(); ++i ) {
        if( const auto rc = batches[i].Commit([this] { return IsStopped(); }); !rc ) {
            if( !IsStopped() )
                std::ignore = m_OnUnlinkError(rc.error(), "/", *unique_hosts[i]);
            Stop();
            return;
        }
    }
}

void DeletionJob::DoUnlinkBatch(const std::span<const SourceItem> _batch, const std::string &_parent_dir, VFSHost &_vfs)
{
    const size_t count = _batch.size();
    std::vector<int> results(count, kUnlinkNotAttempted);

    const std::string open_dir_path = EnsureNoTrailingSlash(_parent_dir);
    {
        const int dir_fd = ::open(open_dir_path.c_str(), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
        if( dir_fd >= 0 ) {
            const auto close_dir = at_scope_end([dir_fd] { ::close(dir_fd); });

            const size_t hw_workers =
                std::min<size_t>(kMaxParallelUnlinkWorkers, std::max<size_t>(1, std::thread::hardware_concurrency()));
            const size_t worker_count = std::min<size_t>(hw_workers, count);

            std::atomic<size_t> next_idx{0};
            const auto worker_fn = [&](size_t) {
                while( true ) {
                    if( IsStopped() || IsPaused() )
                        break;
                    const size_t idx = next_idx.fetch_add(1, std::memory_order_relaxed);
                    if( idx >= count )
                        break;
                    const char *const name = _batch[idx].filename->c_str();
                    int rc = 0;
                    do {
                        rc = ::unlinkat(dir_fd, name, 0);
                    } while( rc != 0 && errno == EINTR );
                    if( rc == 0 ) {
                        results[idx] = 0;
                    }
                    else {
                        const int err = errno;
                        results[idx] = (err != 0) ? err : EIO;
                    }
                }
            };

            if( worker_count <= 1 )
                worker_fn(0);
            else
                dispatch_apply(worker_count, worker_fn);
        }
    }

    size_t succeeded = 0;
    for( const int r : results )
        if( r == 0 )
            ++succeeded;

    if( succeeded > 0 ) {
        static_cast<vfs::NativeHost &>(_vfs).InvalidateDirectoryCacheFor(_parent_dir);
        Statistics().CommitProcessed(Statistics::SourceType::Items, succeeded);
    }

    size_t remaining = count - succeeded;
    if( remaining == 0 )
        return;

    m_PendingBatchItems.store(remaining, std::memory_order_relaxed);
    const auto clear_pending = at_scope_end([this] { m_PendingBatchItems.store(0, std::memory_order_relaxed); });

    std::string full_path;
    full_path.reserve(_parent_dir.size() + 64);
    for( size_t i = 0; i < count; ++i ) {
        if( results[i] == 0 )
            continue;

        --remaining;
        m_PendingBatchItems.store(remaining, std::memory_order_relaxed);

        if( BlockIfPaused(); IsStopped() )
            return;

        full_path.assign(_parent_dir);
        full_path.append(_batch[i].filename->c_str(), _batch[i].filename->size());
        DoUnlink(full_path, _vfs);
        if( IsStopped() )
            return;
    }
}

bool DeletionJob::DoUnlock(const std::string &_path, VFSHost &_vfs)
{
    while( true ) {
        const std::expected<void, Error> unlock_rc = UnlockItem(_path, _vfs);
        if( unlock_rc )
            return true;
        switch( m_OnUnlockError(unlock_rc.error(), _path, _vfs) ) {
            case DeletionJobCallbacks::UnlockErrorResolution::Retry:
                continue;
            case DeletionJobCallbacks::UnlockErrorResolution::Skip:
                Statistics().CommitSkipped(Statistics::SourceType::Items, 1);
                return false;
            case DeletionJobCallbacks::UnlockErrorResolution::Stop:
                Stop();
                return false;
        }
    }
    return true;
}

void DeletionJob::DoUnlink(const std::string &_path, VFSHost &_vfs)
{
    while( true ) {
        const std::expected<void, Error> rc = _vfs.Unlink(_path);
        if( rc ) {
            Statistics().CommitProcessed(Statistics::SourceType::Items, 1);
            break;
        }
        else if( IsNativeLockedItem(rc.error(), _path, _vfs) ) {
            switch( m_OnLockedItem(rc.error(), _path, _vfs, DeletionType::Permanent) ) {
                case LockedItemResolution::Unlock: {
                    if( !DoUnlock(_path, _vfs) )
                        return;
                    continue;
                }
                case LockedItemResolution::Retry:
                    continue;
                case LockedItemResolution::Skip:
                    Statistics().CommitSkipped(Statistics::SourceType::Items, 1);
                    return;
                case LockedItemResolution::Stop:
                    Stop();
                    return;
            }
        }
        else {
            switch( m_OnUnlinkError(rc.error(), _path, _vfs) ) {
                case UnlinkErrorResolution::Retry:
                    continue;
                case UnlinkErrorResolution::Skip:
                    Statistics().CommitSkipped(Statistics::SourceType::Items, 1);
                    return;
                case UnlinkErrorResolution::Stop:
                    Stop();
                    return;
            }
        }
    }
}

void DeletionJob::DoRmDir(const std::string &_path, VFSHost &_vfs)
{
    while( true ) {
        const std::expected<void, Error> rc = _vfs.RemoveDirectory(_path);
        if( rc ) {
            Statistics().CommitProcessed(Statistics::SourceType::Items, 1);
            break;
        }
        else if( IsNativeLockedItem(rc.error(), _path, _vfs) ) {
            switch( m_OnLockedItem(rc.error(), _path, _vfs, DeletionType::Permanent) ) {
                case LockedItemResolution::Unlock: {
                    if( !DoUnlock(_path, _vfs) )
                        return;
                    continue;
                }
                case LockedItemResolution::Retry:
                    continue;
                case LockedItemResolution::Skip:
                    Statistics().CommitSkipped(Statistics::SourceType::Items, 1);
                    return;
                case LockedItemResolution::Stop:
                    Stop();
                    return;
            }
        }
        else {
            switch( m_OnRmdirError(rc.error(), _path, _vfs) ) {
                case RmdirErrorResolution::Retry:
                    continue;
                case RmdirErrorResolution::Skip:
                    Statistics().CommitSkipped(Statistics::SourceType::Items, 1);
                    return;
                case RmdirErrorResolution::Stop:
                    Stop();
                    return;
            }
        }
    }
}

void DeletionJob::DoTrash(const std::string &_path, VFSHost &_vfs, SourceItem _src)
{
    while( true ) {
        const std::expected<void, nc::Error> result = _vfs.Trash(_path);
        if( result ) {
            Statistics().CommitProcessed(Statistics::SourceType::Items, 1);
        }
        else if( IsNativeLockedItem(result.error(), _path, _vfs) ) {
            switch( m_OnLockedItem(result.error(), _path, _vfs, DeletionType::Trash) ) {
                case LockedItemResolution::Unlock: {
                    if( !DoUnlock(_path, _vfs) )
                        return;
                    continue;
                }
                case LockedItemResolution::Retry:
                    continue;
                case LockedItemResolution::Skip:
                    Statistics().CommitSkipped(Statistics::SourceType::Items, 1);
                    return;
                case LockedItemResolution::Stop:
                    Stop();
                    return;
            }
        }
        else {
            const auto resolution = m_OnTrashError(result.error(), _path, _vfs);
            if( resolution == TrashErrorResolution::Retry ) {
                continue;
            }
            else if( resolution == TrashErrorResolution::Skip ) {
                Statistics().CommitSkipped(Statistics::SourceType::Items, 1);
            }
            else if( resolution == TrashErrorResolution::DeletePermanently ) {
                SourceItem si = _src;
                si.type = DeletionType::Permanent;
                m_Script.emplace(si);
                const auto is_dir = utility::PathManip::HasTrailingSlash(_path);
                if( is_dir ) {
                    std::vector<char> bulk_scratch;
                    ScanDirectory(_path, si.listing_item_index, si.filename, bulk_scratch);
                }
            }
            else {
                Stop();
            }
        }
        return;
    }
}

int DeletionJob::ItemsInScript() const
{
    return static_cast<int>(m_Script.size() + m_PendingBatchItems.load(std::memory_order_relaxed));
}

bool DeletionJob::IsNativeLockedItem(const nc::Error &_err, const std::string &_path, VFSHost &_vfs)
{
    if( _err != Error{Error::POSIX, EPERM} )
        return false;

    if( !_vfs.IsNativeFS() )
        return false;

    const std::expected<VFSStat, Error> st = _vfs.Stat(_path, nc::vfs::Flags::F_NoFollow);
    if( !st )
        return false;

    return st->flags & UF_IMMUTABLE;
}

std::expected<void, Error> DeletionJob::UnlockItem(std::string_view _path, VFSHost &_vfs)
{
    // this is kind of stupid to call stat() essentially twice :-|

    const std::expected<VFSStat, Error> st = _vfs.Stat(_path, vfs::Flags::F_NoFollow);
    if( !st )
        return std::unexpected(st.error());

    const uint32_t flags = (st->flags & ~UF_IMMUTABLE);
    const std::expected<void, Error> chflags_rc = _vfs.SetFlags(_path, flags, vfs::Flags::F_NoFollow);
    return chflags_rc;
}

// TODO: this is not covered with unit tests
bool DeletionJob::IsEAStorage(VFSHost &_host,
                              const std::string_view _directory,
                              const std::string_view _filename,
                              const uint8_t _unix_type)
{
    if( _unix_type != DT_REG || //
        !_host.IsNativeFS() ||  //
        !_filename.starts_with("._") )
        return false;

    StackAllocator alloc;
    std::pmr::string origin_file_path{&alloc};

    // reconstruct original filename: "Dir" + "._Meow" -> "Dir/Meow"
    origin_file_path = _directory;
    if( !utility::PathManip::HasTrailingSlash(origin_file_path) )
        origin_file_path += '/';
    origin_file_path += _filename.substr(2);

    return _host.Exists(origin_file_path);
}

} // namespace nc::ops
