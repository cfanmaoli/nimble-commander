// Copyright (C) 2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "ParallelFileSearch.h"

#include <Utility/FileMask.h>

#include <algorithm>
#include <atomic>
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
    std::atomic<int32_t> cancel{0};
    std::atomic<bool> running{false};
    std::atomic<uint64_t> files_seen{0};
    std::atomic<uint64_t> dirs_seen{0};
    std::atomic<uint64_t> matches{0};
    std::mutex queue_mutex;
    std::condition_variable queue_cv;
};

namespace {

void SplitRelativePath(std::string_view _relative, std::string &_name, std::string &_dir)
{
    if( !_relative.empty() && _relative.front() == '/' )
        _relative.remove_prefix(1);
    const size_t slash = _relative.find_last_of('/');
    if( slash == std::string_view::npos ) {
        _name.assign(_relative);
        _dir.clear();
        return;
    }
    _name.assign(_relative.substr(slash + 1));
    _dir.assign(_relative.substr(0, slash + 1));
}

struct SearchContext {
    ParallelFileSearch::Impl *impl = nullptr;
    std::string root;
    utility::FileMask mask;
    bool invalid_mask = false;
    bool search_files = true;
    bool search_dirs = false;
    bool go_into_subdirs = true;
    std::optional<uint64_t> min_size;
    std::optional<uint64_t> max_size;
    ParallelFileSearch::FoundCallback found;
    std::function<void()> finish;
    ParallelFileSearch::LookInCallback looking_in;
    std::mutex look_in_mutex;
    std::mutex mutex; // the callbacks must stay serial
};

// Scans a directory using macOS getattrlistbulk (returning name, type, stat metadata & file size in
// batched syscalls) with automatic fallback to opendir/readdir on filesystems returning ENOTSUP/ENOSYS.
bool ScanDirectoryBulk(SearchContext &_ctx,
                       const std::string &_dir,
                       std::vector<char> &_bulk_buf,
                       std::vector<std::string> &_subdirs,
                       bool _size_filter,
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

    bool need_fallback = false;
    for( ;; ) {
        if( _cancelled() )
            break;
        const int count = ::getattrlistbulk(fd, &al, _bulk_buf.data(), _bulk_buf.size(), 0);
        if( count == 0 )
            break;
        if( count < 0 ) {
            if( errno == EINTR )
                continue;
            if( errno == ENOTSUP || errno == EOPNOTSUPP || errno == ENOSYS || errno == EINVAL )
                need_fallback = true;
            break;
        }

        const char *cursor = _bulk_buf.data();
        const char *const buf_end = _bulk_buf.data() + _bulk_buf.size();
        for( int i = 0; i < count; ++i ) {
            if( _cancelled() )
                break;
            if( cursor + sizeof(uint32_t) > buf_end )
                break;
            uint32_t entry_len = 0;
            std::memcpy(&entry_len, cursor, sizeof(entry_len));
            if( entry_len < sizeof(uint32_t) + sizeof(attribute_set_t) || cursor + entry_len > buf_end )
                break;

            const char *field = cursor + sizeof(uint32_t);
            const char *const entry_end = cursor + entry_len;
            attribute_set_t ret{};
            std::memcpy(&ret, field, sizeof(ret));
            field += sizeof(ret);
            cursor = entry_end;

            if( ret.commonattr & ATTR_CMN_ERROR ) {
                if( field + sizeof(uint32_t) > entry_end )
                    continue;
                uint32_t entry_err = 0;
                std::memcpy(&entry_err, field, sizeof(entry_err));
                field += sizeof(entry_err);
                if( entry_err != 0 )
                    continue;
            }

            std::string_view name;
            if( ret.commonattr & ATTR_CMN_NAME ) {
                if( field + sizeof(attrreference_t) > entry_end )
                    continue;
                attrreference_t ref{};
                std::memcpy(&ref, field, sizeof(ref));
                const char *const name_ptr = field + ref.attr_dataoffset;
                if( ref.attr_dataoffset < 0 || name_ptr < field || name_ptr >= entry_end )
                    continue;
                const size_t max_len = static_cast<size_t>(entry_end - name_ptr);
                const size_t raw_len = std::min<size_t>(ref.attr_length, max_len);
                const size_t str_len = ::strnlen(name_ptr, raw_len);
                name = std::string_view{name_ptr, str_len};
                field += sizeof(attrreference_t);
            }
            if( name.empty() || name == "." || name == ".." )
                continue;

            fsobj_type_t obj_type = VNON;
            if( ret.commonattr & ATTR_CMN_OBJTYPE ) {
                if( field + sizeof(fsobj_type_t) > entry_end )
                    continue;
                std::memcpy(&obj_type, field, sizeof(obj_type));
                field += sizeof(fsobj_type_t);
            }

            VFSStat vfs_st{};
            bool has_bulk_stat = true;
            bool has_mtime = false;
            bool has_mode_perm = false;
            bool has_file_size = false;
            if( ret.commonattr & ATTR_CMN_CRTIME ) {
                if( field + sizeof(timespec) > entry_end )
                    continue;
                std::memcpy(&vfs_st.btime, field, sizeof(timespec));
                vfs_st.meaning.btime = 1;
                field += sizeof(timespec);
            }
            if( ret.commonattr & ATTR_CMN_MODTIME ) {
                if( field + sizeof(timespec) > entry_end )
                    continue;
                std::memcpy(&vfs_st.mtime, field, sizeof(timespec));
                vfs_st.meaning.mtime = 1;
                has_mtime = true;
                field += sizeof(timespec);
            }
            if( ret.commonattr & ATTR_CMN_CHGTIME ) {
                if( field + sizeof(timespec) > entry_end )
                    continue;
                std::memcpy(&vfs_st.ctime, field, sizeof(timespec));
                vfs_st.meaning.ctime = 1;
                field += sizeof(timespec);
            }
            if( ret.commonattr & ATTR_CMN_ACCTIME ) {
                if( field + sizeof(timespec) > entry_end )
                    continue;
                std::memcpy(&vfs_st.atime, field, sizeof(timespec));
                vfs_st.meaning.atime = 1;
                field += sizeof(timespec);
            }
            if( ret.commonattr & ATTR_CMN_OWNERID ) {
                if( field + sizeof(uid_t) > entry_end )
                    continue;
                std::memcpy(&vfs_st.uid, field, sizeof(uid_t));
                vfs_st.meaning.uid = 1;
                field += sizeof(uid_t);
            }
            if( ret.commonattr & ATTR_CMN_GRPID ) {
                if( field + sizeof(gid_t) > entry_end )
                    continue;
                std::memcpy(&vfs_st.gid, field, sizeof(gid_t));
                vfs_st.meaning.gid = 1;
                field += sizeof(gid_t);
            }
            if( ret.commonattr & ATTR_CMN_ACCESSMASK ) {
                if( field + sizeof(uint32_t) > entry_end )
                    continue;
                uint32_t access = 0;
                std::memcpy(&access, field, sizeof(access));
                vfs_st.mode = static_cast<mode_t>(access & 07777u);
                has_mode_perm = true;
                field += sizeof(uint32_t);
            }
            if( ret.commonattr & ATTR_CMN_FLAGS ) {
                if( field + sizeof(uint32_t) > entry_end )
                    continue;
                std::memcpy(&vfs_st.flags, field, sizeof(uint32_t));
                vfs_st.meaning.flags = 1;
                field += sizeof(uint32_t);
            }
            if( ret.commonattr & ATTR_CMN_FILEID ) {
                if( field + sizeof(uint64_t) > entry_end )
                    continue;
                std::memcpy(&vfs_st.inode, field, sizeof(uint64_t));
                vfs_st.meaning.inode = 1;
                field += sizeof(uint64_t);
            }
            if( ret.fileattr & ATTR_FILE_DATALENGTH ) {
                if( field + sizeof(off_t) > entry_end )
                    continue;
                off_t data_len = 0;
                std::memcpy(&data_len, field, sizeof(data_len));
                vfs_st.size = data_len > 0 ? static_cast<uint64_t>(data_len) : 0;
                vfs_st.meaning.size = 1;
                has_file_size = true;
                field += sizeof(off_t);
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
                _ctx.impl->dirs_seen.fetch_add(1, std::memory_order_relaxed);
                if( _ctx.go_into_subdirs ) {
                    std::string sub = _dir;
                    if( sub.empty() || sub.back() != '/' )
                        sub += '/';
                    sub += name;
                    _subdirs.emplace_back(std::move(sub));
                }
            }
            else {
                _ctx.impl->files_seen.fetch_add(1, std::memory_order_relaxed);
            }

            if( !_ctx.mask.IsEmpty() && !_ctx.mask.MatchName(name) )
                continue;

            // For symlinks (or incomplete bulk stats), stat() resolves target type/size/mode
            // matching legacy SearchForFiles semantics (including symlink-to-directory matching).
            uint64_t size = is_dir ? 0 : vfs_st.size;
            if( obj_type == VLNK ) {
                if( !_ctx.search_dirs && !_ctx.search_files )
                    continue;
                std::string path = _dir;
                if( path.empty() || path.back() != '/' )
                    path += '/';
                path += name;
                struct stat sys_st{};
                if( ::stat(path.c_str(), &sys_st) == 0 ) {
                    is_dir = S_ISDIR(sys_st.st_mode);
                    vfs::Stat::FromSysStat(sys_st, vfs_st);
                    has_bulk_stat = true;
                    size = is_dir ? 0 : static_cast<uint64_t>(sys_st.st_size);
                }
                else if( _size_filter ) {
                    continue;
                }
            }

            if( is_dir ? !_ctx.search_dirs : !_ctx.search_files )
                continue;

            if( !has_bulk_stat ) {
                std::string path = _dir;
                if( path.empty() || path.back() != '/' )
                    path += '/';
                path += name;
                struct stat sys_st{};
                if( ::stat(path.c_str(), &sys_st) == 0 ) {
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

            _ctx.impl->matches.fetch_add(1, std::memory_order_relaxed);
            if( _ctx.found ) {
                std::string path = _dir;
                if( path.empty() || path.back() != '/' )
                    path += '/';
                path += name;

                ParallelFileSearch::Hit hit;
                std::string relative_dir;
                SplitRelativePath(std::string_view{path}.substr(_ctx.root.size()), hit.name, relative_dir);
                hit.dir_path = _ctx.root;
                if( hit.dir_path.empty() || hit.dir_path.back() != '/' )
                    hit.dir_path += '/';
                hit.dir_path += relative_dir;
                hit.size = size;
                hit.is_dir = is_dir;
                if( has_bulk_stat ) {
                    hit.st = vfs_st;
                    hit.has_stat = true;
                }
                std::lock_guard lock{_ctx.mutex};
                _ctx.found(hit);
            }
        }
    }

    ::close(fd);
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

    const auto worker = [&] {
        std::vector<char> bulk_buf(size_t{128} * 1024);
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
                std::lock_guard lock{_ctx.look_in_mutex};
                _ctx.looking_in(dir);
            }

            std::vector<std::string> subdirs;
            if( !ScanDirectoryBulk(_ctx, dir, bulk_buf, subdirs, size_filter, cancelled) ) {
                subdirs.clear();
                if( DIR *const d = ::opendir(dir.c_str()) ) {
                    while( dirent *const e = ::readdir(d) ) {
                        if( cancelled() )
                            break;
                        const std::string_view name{e->d_name};
                        if( name == "." || name == ".." )
                            continue;
                        std::string path = dir;
                        if( path.empty() || path.back() != '/' )
                            path += '/';
                        path += name;

                        bool is_dir = e->d_type == DT_DIR;
                        bool is_symlink = e->d_type == DT_LNK;
                        bool have_sys_stat = false;
                        struct stat sys_st{};
                        if( e->d_type == DT_UNKNOWN ) {
                            if( ::lstat(path.c_str(), &sys_st) == 0 ) {
                                is_dir = S_ISDIR(sys_st.st_mode);
                                is_symlink = S_ISLNK(sys_st.st_mode);
                                if( !is_symlink )
                                    have_sys_stat = true;
                            }
                        }

                        if( is_dir ) {
                            _ctx.impl->dirs_seen.fetch_add(1, std::memory_order_relaxed);
                            if( _ctx.go_into_subdirs )
                                subdirs.emplace_back(path);
                        }
                        else {
                            _ctx.impl->files_seen.fetch_add(1, std::memory_order_relaxed);
                        }

                        if( !_ctx.mask.IsEmpty() && !_ctx.mask.MatchName(name) )
                            continue;

                        if( is_symlink ) {
                            if( !_ctx.search_dirs && !_ctx.search_files )
                                continue;
                            if( ::stat(path.c_str(), &sys_st) == 0 ) {
                                is_dir = S_ISDIR(sys_st.st_mode);
                                have_sys_stat = true;
                            }
                        }

                        if( is_dir ? !_ctx.search_dirs : !_ctx.search_files )
                            continue;

                        if( !have_sys_stat && ((size_filter && !is_dir) || _ctx.found) ) {
                            if( ::stat(path.c_str(), &sys_st) == 0 )
                                have_sys_stat = true;
                        }

                        uint64_t size = 0;
                        if( size_filter && !is_dir ) {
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

                        _ctx.impl->matches.fetch_add(1, std::memory_order_relaxed);
                        if( _ctx.found ) {
                            ParallelFileSearch::Hit hit;
                            std::string relative_dir;
                            SplitRelativePath(std::string_view{path}.substr(_ctx.root.size()), hit.name, relative_dir);
                            hit.dir_path = _ctx.root;
                            if( hit.dir_path.empty() || hit.dir_path.back() != '/' )
                                hit.dir_path += '/';
                            hit.dir_path += relative_dir;
                            hit.size = size;
                            hit.is_dir = is_dir;
                            if( have_sys_stat ) {
                                vfs::Stat::FromSysStat(sys_st, hit.st);
                                hit.has_stat = true;
                            }
                            std::lock_guard lock{_ctx.mutex};
                            _ctx.found(hit);
                        }
                    }
                    ::closedir(d);
                }
            }

            {
                std::lock_guard lock{queue_mutex};
                for( auto &s : subdirs )
                    queue.emplace_back(std::move(s));
                --working;
                if( !subdirs.empty() || (queue.empty() && working == 0) )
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
