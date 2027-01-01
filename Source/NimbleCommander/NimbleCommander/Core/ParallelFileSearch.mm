// Copyright (C) 2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "ParallelFileSearch.h"

#include <Base/BulkAttrCursor.h>
#include <Utility/FileMask.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <climits>
#include <condition_variable>
#include <mutex>
#include <thread>
#include <utility>
#include <vector>

#include <dirent.h>
#include <cerrno>
#include <cstring>
#include <fcntl.h>
#include <sys/attr.h>
#include <sys/stat.h>
#include <sys/vnode.h>
#include <unistd.h>

namespace nc::core {

struct ParallelFileSearch::Impl {
    std::thread worker;
    alignas(128) std::atomic<int32_t> cancel{0};
    std::atomic<bool> running{false};
    alignas(128) std::atomic<uint64_t> files_seen{0};
    std::atomic<uint64_t> dirs_seen{0};
    std::atomic<uint64_t> matches{0};
    alignas(128) std::mutex queue_mutex;
    std::condition_variable queue_cv;
};

namespace {

constexpr int64_t kLookInThrottleMs = 40;
constexpr size_t kBulkBufSize = size_t{1024} * 1024;

int64_t MonotonicMs() noexcept
{
    return std::chrono::duration_cast<std::chrono::milliseconds>(std::chrono::steady_clock::now().time_since_epoch())
        .count();
}

int FstatatByNameView(int _dir_fd, std::string_view _name, struct stat &_st, int _flags) noexcept
{
    char stack_buf[NAME_MAX + 1];
    if( _name.size() < sizeof(stack_buf) ) {
        std::memcpy(stack_buf, _name.data(), _name.size());
        stack_buf[_name.size()] = '\0';
        return ::fstatat(_dir_fd, stack_buf, &_st, _flags);
    }
    std::string heap_name{_name};
    return ::fstatat(_dir_fd, heap_name.c_str(), &_st, _flags);
}

struct SearchContext {
    ParallelFileSearch::Impl *impl;
    std::string root;
    utility::FileMask mask;
    bool invalid_mask;
    bool search_files;
    bool search_dirs;
    bool go_into_subdirs;
    std::optional<uint64_t> min_size;
    std::optional<uint64_t> max_size;
    ParallelFileSearch::FoundCallback found;
    std::function<void()> finish;
    ParallelFileSearch::LookInCallback looking_in;
    std::mutex mutex;
    std::mutex look_in_mutex;
    alignas(128) std::atomic<int64_t> last_look_in_ms{0};
};

void EmitHit(SearchContext &_ctx,
             const std::string &_dir_with_slash,
             std::string_view _name,
             uint64_t _size,
             bool _is_dir,
             bool _has_stat,
             const VFSStat &_vfs_st)
{
    if( !_ctx.found )
        return;

    ParallelFileSearch::Hit hit;
    hit.name.assign(_name);
    hit.dir_path = _dir_with_slash;
    hit.size = _size;
    hit.is_dir = _is_dir;
    if( _has_stat ) {
        hit.st = _vfs_st;
        hit.has_stat = true;
    }
    std::lock_guard lock{_ctx.mutex};
    _ctx.found(hit);
}

// Fast readdir path for selective filename masks or dirs-only searches: avoids requesting full
// stat metadata from the kernel for non-matching entries and only calls fstatat() on hits (plus
// DT_UNKNOWN / matching symlinks).
void ScanDirectoryReaddir(SearchContext &_ctx,
                          const std::string &_dir,
                          std::vector<std::string> &_subdirs,
                          bool _size_filter,
                          bool _use_mask,
                          const std::function<bool()> &_cancelled)
{
    const int fd = ::open(_dir.c_str(), O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if( fd < 0 )
        return;
    DIR *const d = ::fdopendir(fd);
    if( d == nullptr ) {
        ::close(fd);
        return;
    }

    std::string dir_with_slash = _dir;
    if( dir_with_slash.empty() || dir_with_slash.back() != '/' )
        dir_with_slash += '/';

    uint64_t local_files = 0;
    uint64_t local_dirs = 0;
    uint64_t local_matches = 0;

    while( dirent *const e = ::readdir(d) ) {
        if( _cancelled() )
            break;
        const std::string_view name{e->d_name, e->d_namlen};
        if( name == "." || name == ".." )
            continue;

        bool is_dir = (e->d_type == DT_DIR);
        bool is_symlink = (e->d_type == DT_LNK);
        bool have_sys_stat = false;
        struct stat sys_st{};
        if( e->d_type == DT_UNKNOWN ) {
            if( ::fstatat(fd, e->d_name, &sys_st, AT_SYMLINK_NOFOLLOW) == 0 ) {
                is_dir = S_ISDIR(sys_st.st_mode);
                is_symlink = S_ISLNK(sys_st.st_mode);
                if( !is_symlink )
                    have_sys_stat = true;
            }
        }

        if( is_dir ) {
            ++local_dirs;
            if( _ctx.go_into_subdirs ) {
                std::string sub;
                sub.reserve(dir_with_slash.size() + name.size());
                sub.append(dir_with_slash);
                sub.append(name);
                _subdirs.emplace_back(std::move(sub));
            }
        }
        else {
            ++local_files;
        }

        if( !is_symlink && (is_dir ? !_ctx.search_dirs : !_ctx.search_files) )
            continue;

        if( _use_mask && !_ctx.mask.MatchName(name) )
            continue;

        bool stat_failed = false;
        if( is_symlink ) {
            if( !_ctx.search_dirs && !_ctx.search_files )
                continue;
            if( ::fstatat(fd, e->d_name, &sys_st, 0) == 0 ) {
                is_dir = S_ISDIR(sys_st.st_mode);
                have_sys_stat = true;
            }
            else {
                stat_failed = true;
                if( _size_filter )
                    continue;
            }
        }

        if( is_dir ? !_ctx.search_dirs : !_ctx.search_files )
            continue;

        if( !have_sys_stat && !stat_failed && ((_size_filter && !is_dir) || _ctx.found) ) {
            if( ::fstatat(fd, e->d_name, &sys_st, 0) == 0 )
                have_sys_stat = true;
        }

        uint64_t size = 0;
        if( _size_filter && !is_dir ) {
            if( !have_sys_stat )
                continue;
            size = static_cast<uint64_t>(sys_st.st_size);
            if( _ctx.min_size && size < *_ctx.min_size )
                continue;
            if( _ctx.max_size && size > *_ctx.max_size )
                continue;
        }
        else if( have_sys_stat && !is_dir ) {
            size = static_cast<uint64_t>(sys_st.st_size);
        }

        ++local_matches;
        if( _ctx.found ) {
            VFSStat vfs_st{};
            if( have_sys_stat )
                vfs::Stat::FromSysStat(sys_st, vfs_st);
            EmitHit(_ctx, dir_with_slash, name, size, is_dir, have_sys_stat, vfs_st);
        }
    }

    ::closedir(d);

    if( local_files != 0 )
        _ctx.impl->files_seen.fetch_add(local_files, std::memory_order_relaxed);
    if( local_dirs != 0 )
        _ctx.impl->dirs_seen.fetch_add(local_dirs, std::memory_order_relaxed);
    if( local_matches != 0 )
        _ctx.impl->matches.fetch_add(local_matches, std::memory_order_relaxed);
}

// Scans a directory using macOS getattrlistbulk (returning name, type, stat metadata & file size in
// batched syscalls) with automatic fallback to open/fdopendir/readdir on filesystems returning
// ENOTSUP/ENOSYS.
bool ScanDirectoryBulk(SearchContext &_ctx,
                       const std::string &_dir,
                       std::vector<char> &_bulk_buf,
                       std::vector<std::string> &_subdirs,
                       bool _size_filter,
                       bool _use_mask,
                       const std::function<bool()> &_cancelled)
{
    const int fd = ::open(_dir.c_str(), O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if( fd < 0 )
        return true; // inaccessible dir: handled (no need to fallback)

    struct attrlist al{};
    al.bitmapcount = ATTR_BIT_MAP_COUNT;
    al.commonattr = ATTR_CMN_RETURNED_ATTRS | ATTR_CMN_ERROR | ATTR_CMN_NAME | ATTR_CMN_OBJTYPE | ATTR_CMN_CRTIME |
                    ATTR_CMN_MODTIME | ATTR_CMN_CHGTIME | ATTR_CMN_ACCTIME | ATTR_CMN_OWNERID | ATTR_CMN_GRPID |
                    ATTR_CMN_ACCESSMASK | ATTR_CMN_FLAGS | ATTR_CMN_FILEID;
    al.fileattr = ATTR_FILE_DATALENGTH;

    std::string dir_with_slash = _dir;
    if( dir_with_slash.empty() || dir_with_slash.back() != '/' )
        dir_with_slash += '/';

    uint64_t local_files = 0;
    uint64_t local_dirs = 0;
    uint64_t local_matches = 0;

    bool need_fallback = false;
    size_t batches_read = 0;
    for( ;; ) {
        if( _cancelled() )
            break;
        const int count = ::getattrlistbulk(fd, &al, _bulk_buf.data(), _bulk_buf.size(), 0);
        if( count == 0 )
            break;
        if( count < 0 ) {
            if( errno == EINTR )
                continue;
            if( batches_read == 0 && (errno == ENOTSUP || errno == EOPNOTSUPP || errno == ENOSYS || errno == EINVAL) )
                need_fallback = true;
            break;
        }
        ++batches_read;

        nc::base::BulkAttrBatch batch{_bulk_buf.data(), _bulk_buf.size(), count};
        nc::base::BulkAttrEntry entry;
        while( batch.Next(entry) ) {
            if( _cancelled() )
                break;

            if( entry.ReadError() != 0 )
                continue;

            const std::string_view name = entry.HasCommon(ATTR_CMN_NAME) ? entry.ReadStringRef() : std::string_view{};
            if( name.empty() || name == "." || name == ".." )
                continue;

            fsobj_type_t obj_type = VNON;
            if( entry.HasCommon(ATTR_CMN_OBJTYPE) && !entry.Read(obj_type) )
                continue;

            VFSStat vfs_st{};
            bool has_bulk_stat = true;
            bool has_mtime = false;
            bool has_mode_perm = false;
            bool has_file_size = false;
            if( entry.HasCommon(ATTR_CMN_CRTIME) ) {
                if( !entry.Read(vfs_st.btime) )
                    continue;
                vfs_st.meaning.btime = 1;
            }
            if( entry.HasCommon(ATTR_CMN_MODTIME) ) {
                if( !entry.Read(vfs_st.mtime) )
                    continue;
                vfs_st.meaning.mtime = 1;
                has_mtime = true;
            }
            if( entry.HasCommon(ATTR_CMN_CHGTIME) ) {
                if( !entry.Read(vfs_st.ctime) )
                    continue;
                vfs_st.meaning.ctime = 1;
            }
            if( entry.HasCommon(ATTR_CMN_ACCTIME) ) {
                if( !entry.Read(vfs_st.atime) )
                    continue;
                vfs_st.meaning.atime = 1;
            }
            if( entry.HasCommon(ATTR_CMN_OWNERID) ) {
                if( !entry.Read(vfs_st.uid) )
                    continue;
                vfs_st.meaning.uid = 1;
            }
            if( entry.HasCommon(ATTR_CMN_GRPID) ) {
                if( !entry.Read(vfs_st.gid) )
                    continue;
                vfs_st.meaning.gid = 1;
            }
            if( entry.HasCommon(ATTR_CMN_ACCESSMASK) ) {
                uint32_t access = 0;
                if( !entry.Read(access) )
                    continue;
                vfs_st.mode = static_cast<mode_t>(access & 07777u);
                has_mode_perm = true;
            }
            if( entry.HasCommon(ATTR_CMN_FLAGS) ) {
                if( !entry.Read(vfs_st.flags) )
                    continue;
                vfs_st.meaning.flags = 1;
            }
            if( entry.HasCommon(ATTR_CMN_FILEID) ) {
                if( !entry.Read(vfs_st.inode) )
                    continue;
                vfs_st.meaning.inode = 1;
            }
            if( entry.HasFile(ATTR_FILE_DATALENGTH) ) {
                off_t data_len = 0;
                if( !entry.Read(data_len) )
                    continue;
                vfs_st.size = data_len > 0 ? static_cast<uint64_t>(data_len) : 0;
                vfs_st.meaning.size = 1;
                has_file_size = true;
            }

            switch( obj_type ) {
                case VREG:
                    vfs_st.mode |= S_IFREG;
                    if( !has_file_size )
                        has_bulk_stat = false;
                    break;
                case VDIR:
                    vfs_st.mode |= S_IFDIR;
                    break;
                case VLNK:
                    vfs_st.mode |= S_IFLNK;
                    break;
                case VFIFO:
                    vfs_st.mode |= S_IFIFO;
                    break;
                case VCHR:
                    vfs_st.mode |= S_IFCHR;
                    break;
                case VBLK:
                    vfs_st.mode |= S_IFBLK;
                    break;
                case VSOCK:
                    vfs_st.mode |= S_IFSOCK;
                    break;
                default:
                    has_bulk_stat = false;
                    break;
            }
            if( has_mode_perm && obj_type != VNON )
                vfs_st.meaning.mode = 1;
            if( !has_mtime || !has_mode_perm )
                has_bulk_stat = false;

            bool is_dir = (obj_type == VDIR);
            if( is_dir ) {
                ++local_dirs;
                if( _ctx.go_into_subdirs ) {
                    std::string sub;
                    sub.reserve(dir_with_slash.size() + name.size());
                    sub.append(dir_with_slash);
                    sub.append(name);
                    _subdirs.emplace_back(std::move(sub));
                }
            }
            else {
                ++local_files;
            }

            if( _use_mask && !_ctx.mask.MatchName(name) )
                continue;

            // For symlinks (or incomplete bulk stats), fstatat() resolves target type/size/mode
            // matching legacy SearchForFiles semantics (including symlink-to-directory matching).
            uint64_t size = is_dir ? 0 : vfs_st.size;
            bool symlink_stat_failed = false;
            if( obj_type == VLNK ) {
                if( !_ctx.search_dirs && !_ctx.search_files )
                    continue;
                struct stat sys_st{};
                if( FstatatByNameView(fd, name, sys_st, 0) == 0 ) {
                    is_dir = S_ISDIR(sys_st.st_mode);
                    vfs::Stat::FromSysStat(sys_st, vfs_st);
                    has_bulk_stat = true;
                    size = is_dir ? 0 : static_cast<uint64_t>(sys_st.st_size);
                }
                else {
                    symlink_stat_failed = true;
                    if( _size_filter )
                        continue;
                }
            }

            if( is_dir ? !_ctx.search_dirs : !_ctx.search_files )
                continue;

            if( !has_bulk_stat && !symlink_stat_failed ) {
                struct stat sys_st{};
                if( FstatatByNameView(fd, name, sys_st, 0) == 0 ) {
                    is_dir = S_ISDIR(sys_st.st_mode);
                    if( is_dir ? !_ctx.search_dirs : !_ctx.search_files )
                        continue;
                    vfs::Stat::FromSysStat(sys_st, vfs_st);
                    has_bulk_stat = true;
                    size = is_dir ? 0 : static_cast<uint64_t>(sys_st.st_size);
                }
                else if( _size_filter && !is_dir ) {
                    continue;
                }
            }

            if( _size_filter && !is_dir ) {
                if( _ctx.min_size && size < *_ctx.min_size )
                    continue;
                if( _ctx.max_size && size > *_ctx.max_size )
                    continue;
            }

            ++local_matches;
            EmitHit(_ctx, dir_with_slash, name, size, is_dir, has_bulk_stat, vfs_st);
        }
    }

    ::close(fd);

    if( !need_fallback ) {
        if( local_files != 0 )
            _ctx.impl->files_seen.fetch_add(local_files, std::memory_order_relaxed);
        if( local_dirs != 0 )
            _ctx.impl->dirs_seen.fetch_add(local_dirs, std::memory_order_relaxed);
        if( local_matches != 0 )
            _ctx.impl->matches.fetch_add(local_matches, std::memory_order_relaxed);
    }
    return !need_fallback;
}

void RunSearch(SearchContext &_ctx)
{
    if( _ctx.invalid_mask )
        return;

    const size_t threads = std::min<size_t>(std::max(1u, std::thread::hardware_concurrency()), 16);
    auto &queue_mutex = _ctx.impl->queue_mutex;
    auto &queue_cv = _ctx.impl->queue_cv;
    std::vector<std::string> queue{_ctx.root};
    size_t working = 0;
    auto cancelled = [&] { return _ctx.impl->cancel.load(std::memory_order_relaxed) != 0; };
    const bool size_filter = _ctx.min_size.has_value() || _ctx.max_size.has_value();
    const bool has_selective_mask = !_ctx.mask.IsEmpty() && !_ctx.mask.IsMatchAll();
    const bool prefer_readdir = has_selective_mask || (_ctx.search_dirs && !_ctx.search_files);

    const auto worker = [&] {
        std::vector<char> bulk_buf;
        if( !prefer_readdir )
            bulk_buf.resize(kBulkBufSize);

        for( ;; ) {
            std::string dir;
            {
                std::unique_lock lock{queue_mutex};
                queue_cv.wait(lock, [&] { return cancelled() || !queue.empty() || working == 0; });
                if( cancelled() || (queue.empty() && working == 0) )
                    return;
                dir = std::move(queue.back());
                queue.pop_back();
                ++working; // increment INSIDE queue_mutex so siblings never observe empty queue && working == 0
            }

            if( _ctx.looking_in ) {
                const int64_t now_ms = MonotonicMs();
                int64_t prev_ms = _ctx.last_look_in_ms.load(std::memory_order_relaxed);
                if( (prev_ms == 0 || (now_ms - prev_ms) >= kLookInThrottleMs) &&
                    _ctx.last_look_in_ms.compare_exchange_strong(prev_ms, now_ms, std::memory_order_relaxed) ) {
                    std::lock_guard lock{_ctx.look_in_mutex};
                    _ctx.looking_in(dir);
                }
            }

            std::vector<std::string> subdirs;
            if( prefer_readdir ) {
                ScanDirectoryReaddir(_ctx, dir, subdirs, size_filter, has_selective_mask, cancelled);
            }
            else if( !ScanDirectoryBulk(_ctx, dir, bulk_buf, subdirs, size_filter, has_selective_mask, cancelled) ) {
                subdirs.clear();
                ScanDirectoryReaddir(_ctx, dir, subdirs, size_filter, has_selective_mask, cancelled);
            }

            {
                std::lock_guard lock{queue_mutex};
                const size_t added = subdirs.size();
                for( auto &s : subdirs )
                    queue.emplace_back(std::move(s));
                --working;
                if( queue.empty() && working == 0 )
                    queue_cv.notify_all();
                else if( added == 1 )
                    queue_cv.notify_one();
                else if( added > 1 )
                    queue_cv.notify_all();
            }
        }
    };

    std::vector<std::thread> pool;
    pool.reserve(threads);
    for( size_t i = 0; i != threads; ++i )
        pool.emplace_back(worker);
    for( auto &t : pool )
        t.join();
}

} // namespace

ParallelFileSearch::ParallelFileSearch() : m_Impl(std::make_unique<Impl>())
{
}

ParallelFileSearch::~ParallelFileSearch()
{
    Stop();
    Wait();
}

bool ParallelFileSearch::Go(const std::string &_root,
                            const Filter &_filter,
                            FoundCallback _found,
                            std::function<void()> _finish,
                            LookInCallback _looking_in)
{
    if( IsRunning() )
        return false;
    if( _root.empty() || _root.front() != '/' )
        return false;
    if( _filter.min_size && _filter.max_size && *_filter.min_size > *_filter.max_size )
        return false;

    Wait(); // join any completed previous thread before starting a new search

    m_Impl->cancel = 0;
    m_Impl->files_seen = 0;
    m_Impl->dirs_seen = 0;
    m_Impl->matches = 0;

    utility::FileMask built_mask{_filter.mask, _filter.mask_type};
    const bool invalid_mask = !_filter.mask.empty() && built_mask.IsEmpty();

    auto *const ctx = new SearchContext{.impl = m_Impl.get(),
                                        .root = _root,
                                        .mask = std::move(built_mask),
                                        .invalid_mask = invalid_mask,
                                        .search_files = _filter.search_files,
                                        .search_dirs = _filter.search_dirs,
                                        .go_into_subdirs = _filter.go_into_subdirs,
                                        .min_size = _filter.min_size,
                                        .max_size = _filter.max_size,
                                        .found = std::move(_found),
                                        .finish = std::move(_finish),
                                        .looking_in = std::move(_looking_in)};

    m_Impl->running = true;
    m_Impl->worker = std::thread([ctx] {
        RunSearch(*ctx);
        ParallelFileSearch::Impl *const impl = ctx->impl;
        auto finish = std::move(ctx->finish);
        delete ctx;
        if( finish )
            finish();
        impl->running = false;
    });
    return true;
}

void ParallelFileSearch::Stop()
{
    std::lock_guard lock{m_Impl->queue_mutex};
    m_Impl->cancel = 1;
    m_Impl->queue_cv.notify_all();
}

void ParallelFileSearch::Wait()
{
    if( m_Impl->worker.joinable() )
        m_Impl->worker.join();
}

bool ParallelFileSearch::IsRunning() const
{
    return m_Impl->running;
}

uint64_t ParallelFileSearch::FilesSeen() const
{
    return m_Impl->files_seen;
}

uint64_t ParallelFileSearch::DirsSeen() const
{
    return m_Impl->dirs_seen;
}

uint64_t ParallelFileSearch::Matches() const
{
    return m_Impl->matches;
}

} // namespace nc::core
