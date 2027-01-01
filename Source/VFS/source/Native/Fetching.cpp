// Copyright (C) 2013-2025 Michael Kazakov. Subject to GNU General Public License version 3.
#include "Fetching.h"
#include <Base/BulkAttrCursor.h>
#include <Base/DispatchGroup.h>
#include <sys/errno.h>
#include <sys/vnode.h>
#include <Base/algo.h>
#include <Base/StackAllocator.h>
#include <RoutedIO/RoutedIO.h>
#include <Utility/PathManip.h>
#include <algorithm>
#include <cstdlib>
#include <fcntl.h>
#include <pthread.h>
#include <sys/stat.h>
#include <thread>
#include <vector>

namespace nc::vfs::native {

static mode_t VNodeToUnixMode(const fsobj_type_t _type)
{
    switch( _type ) {
        case VREG:
            return S_IFREG;
        case VDIR:
            return S_IFDIR;
        case VBLK:
            return S_IFBLK;
        case VCHR:
            return S_IFCHR;
        case VLNK:
            return S_IFLNK;
        case VSOCK:
            return S_IFSOCK;
        case VFIFO:
            return S_IFIFO;
        default:
            return 0;
    };
}

static int LStatByPath(nc::routedio::PosixIOInterface &_io, const char *_path, const Fetching::Callback &_cb_param)
{
    struct stat stat_buffer;
    const int ret = _io.lstat(_path, &stat_buffer);
    if( ret != 0 )
        return errno;

    Fetching::CallbackParams params;
    params.filename = "";
    params.crt_time = stat_buffer.st_birthtimespec.tv_sec;
    params.mod_time = stat_buffer.st_mtimespec.tv_sec;
    params.chg_time = stat_buffer.st_ctimespec.tv_sec;
    params.acc_time = stat_buffer.st_atimespec.tv_sec;
    params.add_time = -1;
    params.uid = stat_buffer.st_uid;
    params.gid = stat_buffer.st_gid;
    params.mode = stat_buffer.st_mode;
    params.dev = stat_buffer.st_dev;
    params.inode = stat_buffer.st_ino;
    params.flags = stat_buffer.st_flags;
    params.ext_flags = 0;
    params.size = stat_buffer.st_size;
    params.no_xattrs = false;

    _cb_param(params);

    return 0;
}

namespace {

struct SingleEntryAttrs {
    uint32_t length;
    attribute_set_t returned;
    dev_t dev;
    fsobj_type_t obj_type;
    struct timespec crt_time;
    struct timespec mod_time;
    struct timespec chg_time;
    struct timespec acc_time;
    uid_t uid;
    gid_t gid;
    u_int32_t access;
    u_int32_t flags;
    u_int64_t inode;
    struct timespec add_time;
    off_t file_size;
    uint64_t ext_flags;
} __attribute__((aligned(4), packed));

attrlist MakeSingleEntryAttrList() noexcept
{
    attrlist attr_list{};
    attr_list.bitmapcount = ATTR_BIT_MAP_COUNT;
    attr_list.commonattr = ATTR_CMN_RETURNED_ATTRS | ATTR_CMN_DEVID | ATTR_CMN_OBJTYPE | ATTR_CMN_CRTIME |
                           ATTR_CMN_MODTIME | ATTR_CMN_CHGTIME | ATTR_CMN_ACCTIME | ATTR_CMN_OWNERID | ATTR_CMN_GRPID |
                           ATTR_CMN_ACCESSMASK | ATTR_CMN_FLAGS | ATTR_CMN_FILEID | ATTR_CMN_ADDEDTIME;
    attr_list.fileattr = ATTR_FILE_DATALENGTH;
    attr_list.forkattr = ATTR_CMNEXT_EXT_FLAGS;
    return attr_list;
}

void ParseSingleEntryAttrs(const SingleEntryAttrs &_attrs, Fetching::CallbackParams &_params) noexcept
{
    _params = Fetching::CallbackParams{};
    _params.filename = "";

    const char *field = reinterpret_cast<const char *>(&_attrs.dev);
    if( _attrs.returned.commonattr & ATTR_CMN_DEVID ) {
        std::memcpy(&_params.dev, field, sizeof(dev_t));
        field += sizeof(dev_t);
    }

    _params.mode = 0;
    if( _attrs.returned.commonattr & ATTR_CMN_OBJTYPE ) {
        fsobj_type_t obj_type = VNON;
        std::memcpy(&obj_type, field, sizeof(fsobj_type_t));
        _params.mode = VNodeToUnixMode(obj_type);
        field += sizeof(fsobj_type_t);
    }

    if( _attrs.returned.commonattr & ATTR_CMN_CRTIME ) {
        struct timespec ts{};
        std::memcpy(&ts, field, sizeof(struct timespec));
        _params.crt_time = ts.tv_sec;
        field += sizeof(struct timespec);
    }

    if( _attrs.returned.commonattr & ATTR_CMN_MODTIME ) {
        struct timespec ts{};
        std::memcpy(&ts, field, sizeof(struct timespec));
        _params.mod_time = ts.tv_sec;
        field += sizeof(struct timespec);
    }

    if( _attrs.returned.commonattr & ATTR_CMN_CHGTIME ) {
        struct timespec ts{};
        std::memcpy(&ts, field, sizeof(struct timespec));
        _params.chg_time = ts.tv_sec;
        field += sizeof(struct timespec);
    }

    if( _attrs.returned.commonattr & ATTR_CMN_ACCTIME ) {
        struct timespec ts{};
        std::memcpy(&ts, field, sizeof(struct timespec));
        _params.acc_time = ts.tv_sec;
        field += sizeof(struct timespec);
    }

    if( _attrs.returned.commonattr & ATTR_CMN_OWNERID ) {
        std::memcpy(&_params.uid, field, sizeof(uid_t));
        field += sizeof(uid_t);
    }

    if( _attrs.returned.commonattr & ATTR_CMN_GRPID ) {
        std::memcpy(&_params.gid, field, sizeof(gid_t));
        field += sizeof(gid_t);
    }

    if( _attrs.returned.commonattr & ATTR_CMN_ACCESSMASK ) {
        u_int32_t access = 0;
        std::memcpy(&access, field, sizeof(u_int32_t));
        _params.mode |= access & (~S_IFMT);
        field += sizeof(u_int32_t);
    }

    if( _attrs.returned.commonattr & ATTR_CMN_FLAGS ) {
        std::memcpy(&_params.flags, field, sizeof(u_int32_t));
        field += sizeof(u_int32_t);
    }

    if( _attrs.returned.commonattr & ATTR_CMN_FILEID ) {
        std::memcpy(&_params.inode, field, sizeof(u_int64_t));
        field += sizeof(u_int64_t);
    }

    if( _attrs.returned.commonattr & ATTR_CMN_ADDEDTIME ) {
        struct timespec ts{};
        std::memcpy(&ts, field, sizeof(struct timespec));
        _params.add_time = ts.tv_sec;
        field += sizeof(struct timespec);
    }
    else {
        _params.add_time = -1;
    }

    if( _attrs.returned.fileattr & ATTR_FILE_DATALENGTH ) {
        off_t file_size = 0;
        std::memcpy(&file_size, field, sizeof(off_t));
        _params.size = file_size;
        field += sizeof(off_t);
    }
    else {
        _params.size = -1;
    }

    if( _attrs.returned.forkattr & ATTR_CMNEXT_EXT_FLAGS ) {
        std::memcpy(&_params.ext_flags, field, sizeof(uint64_t));
        field += sizeof(uint64_t);
        _params.no_xattrs = (_params.ext_flags & EF_NO_XATTRS) != 0;
    }
    else {
        _params.ext_flags = 0;
        _params.no_xattrs = false;
    }
}

} // namespace

int Fetching::ReadSingleEntryAttributesByFD(const int _fd, const Callback &_cb_param)
{
    SingleEntryAttrs attrs{};
    attrlist attr_list = MakeSingleEntryAttrList();
    constexpr uint64_t options = FSOPT_ATTR_CMN_EXTENDED;

    if( fgetattrlist(_fd, &attr_list, &attrs, sizeof(attrs), options) != 0 )
        return errno;

    CallbackParams params;
    ParseSingleEntryAttrs(attrs, params);
    _cb_param(params);
    return 0;
}

int Fetching::ReadSingleEntryAttributesByPath(nc::routedio::PosixIOInterface &_io,
                                              std::string_view _path,
                                              const Callback &_cb_param)
{
    StackAllocator alloc;
    const std::pmr::string path(_path, &alloc);

    // Direct non-routed path: a single getattrlist() replaces open + fgetattrlist + close
    // (and handles symlinks natively via FSOPT_NOFOLLOW without an ELOOP round-trip).
    // Custom PosixIOInterface mocks/routed interfaces still go through _io.open()/_io.lstat().
    const bool direct_syscall =
        &_io == &nc::routedio::RoutedIO::Direct || (!_io.isrouted() && &_io == &nc::routedio::RoutedIO::Default);
    if( direct_syscall ) {
        SingleEntryAttrs attrs{};
        attrlist attr_list = MakeSingleEntryAttrList();
        constexpr uint64_t options = FSOPT_NOFOLLOW | FSOPT_ATTR_CMN_EXTENDED;
        if( ::getattrlist(path.c_str(), &attr_list, &attrs, sizeof(attrs), options) == 0 ) {
            CallbackParams params;
            ParseSingleEntryAttrs(attrs, params);
            _cb_param(params);
            return 0;
        }
        const int err = errno;
        if( err == ENOTSUP || err == EOPNOTSUPP || err == ENOSYS || err == EINVAL )
            return LStatByPath(_io, path.c_str(), _cb_param);
        return err;
    }

    const int fd = _io.open(path.c_str(), O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
    if( fd < 0 ) {
        const int error = errno;
        if( error == ELOOP ) {
            // special treating for symlinks - they can't be opened by open(), so fall back to
            // regular stat():
            return LStatByPath(_io, path.c_str(), _cb_param);
        }

        return error;
    }
    const auto close_fd = at_scope_end([fd] { close(fd); });

    return ReadSingleEntryAttributesByFD(fd, _cb_param);
}

// Fallback enumeration when getattrlistbulk() is unavailable (non-bulk filesystems or older
// privileged helpers). Streams entries in batches so the first screen appears promptly, and runs
// bounded-parallel fstatat() on direct filesystems instead of a single-threaded stat loop.
int Fetching::ReadDirAttributesStat(const int _dir_fd,
                                    const char *_dir_path,
                                    const std::function<bool(size_t _fetched_now)> &_cb_fetch,
                                    const Callback &_cb_param,
                                    const std::function<bool()> &_cancelled,
                                    const size_t _max_entries)
{
    const int dup_fd = dup(_dir_fd);
    if( dup_fd < 0 )
        return errno;
    DIR *const dirp = fdopendir(dup_fd);
    if( dirp == nullptr ) {
        const int err = errno;
        close(dup_fd);
        return err;
    }
    const auto close_dir = at_scope_end([dirp] { closedir(dirp); });

    auto &io = nc::routedio::RoutedIO::Default;
    const bool routed = io.isrouted();
    const std::string_view dir_prefix = _dir_path != nullptr ? std::string_view{_dir_path} : std::string_view{};

    constexpr size_t kFirstBatchSize = 512;
    constexpr size_t kNextBatchSize = 4096;
    constexpr size_t kParallelThreshold = 64;
    const unsigned worker_count = std::min<unsigned>(8u, std::max<unsigned>(1u, std::thread::hardware_concurrency()));

    std::vector<std::string> batch_names;
    std::vector<struct ::stat> batch_stats;
    std::vector<uint8_t> batch_ok;
    size_t batch_limit = kFirstBatchSize;
    size_t total_delivered = 0;

    auto process_batch = [&]() -> bool {
        const size_t n = batch_names.size();
        if( n == 0 )
            return true;
        batch_stats.resize(n);
        batch_ok.assign(n, 0);

        if( routed ) {
            std::string entry_path;
            for( size_t i = 0; i != n; ++i ) {
                if( _cancelled && _cancelled() )
                    return false;
                entry_path.assign(dir_prefix);
                entry_path.append(batch_names[i]);
                if( io.lstat(entry_path.c_str(), &batch_stats[i]) == 0 )
                    batch_ok[i] = 1;
            }
        }
        else if( n >= kParallelThreshold && worker_count > 1 ) {
            const unsigned threads = std::min<unsigned>(worker_count, static_cast<unsigned>(n));
            const size_t chunk = (n + threads - 1) / threads;
            const nc::base::DispatchGroup group{nc::base::DispatchGroup::High};
            for( unsigned t = 0; t != threads; ++t ) {
                const size_t begin = static_cast<size_t>(t) * chunk;
                const size_t end = std::min(n, begin + chunk);
                if( begin >= end )
                    break;
                group.Run([&, begin, end] {
                    for( size_t i = begin; i != end; ++i ) {
                        if( _cancelled && _cancelled() )
                            return;
                        if( ::fstatat(_dir_fd, batch_names[i].c_str(), &batch_stats[i], AT_SYMLINK_NOFOLLOW) == 0 )
                            batch_ok[i] = 1;
                    }
                });
            }
            group.Wait();
            if( _cancelled && _cancelled() )
                return false;
        }
        else {
            for( size_t i = 0; i != n; ++i ) {
                if( _cancelled && _cancelled() )
                    return false;
                if( ::fstatat(_dir_fd, batch_names[i].c_str(), &batch_stats[i], AT_SYMLINK_NOFOLLOW) == 0 )
                    batch_ok[i] = 1;
            }
        }

        size_t valid_count = 0;
        for( const uint8_t ok : batch_ok )
            valid_count += ok;
        if( valid_count == 0 )
            return true;
        size_t to_deliver = valid_count;
        if( _max_entries != 0 ) {
            if( total_delivered >= _max_entries )
                return false;
            to_deliver = std::min(valid_count, _max_entries - total_delivered);
        }
        if( !_cb_fetch(to_deliver) )
            return false;

        size_t delivered_now = 0;
        for( size_t i = 0; i != n && delivered_now != to_deliver; ++i ) {
            if( batch_ok[i] == 0 )
                continue;
            const struct ::stat &stat_buffer = batch_stats[i];
            CallbackParams params;
            params.filename = batch_names[i].c_str();
            params.crt_time = stat_buffer.st_birthtimespec.tv_sec;
            params.mod_time = stat_buffer.st_mtimespec.tv_sec;
            params.chg_time = stat_buffer.st_ctimespec.tv_sec;
            params.acc_time = stat_buffer.st_atimespec.tv_sec;
            params.add_time = -1;
            params.uid = stat_buffer.st_uid;
            params.gid = stat_buffer.st_gid;
            params.mode = stat_buffer.st_mode;
            params.dev = stat_buffer.st_dev;
            params.inode = stat_buffer.st_ino;
            params.flags = stat_buffer.st_flags;
            params.ext_flags = 0;
            params.size = S_ISDIR(stat_buffer.st_mode) ? -1 : stat_buffer.st_size;
            params.no_xattrs = false;
            _cb_param(params);
            ++delivered_now;
        }
        total_delivered += delivered_now;
        return _max_entries == 0 || total_delivered < _max_entries;
    };

    const auto effective_limit = [&]() -> size_t {
        if( _max_entries == 0 )
            return batch_limit;
        return total_delivered < _max_entries ? std::min(batch_limit, _max_entries - total_delivered) : 0;
    };

    batch_names.reserve(effective_limit());
    while( auto *const entp = ::readdir(dirp) ) {
        if( _cancelled && _cancelled() )
            return 0;
        if( entp->d_ino == 0 ||                      // apple's documentation suggest to skip such files
            entp->d_name == std::string_view{"."} || // do not process self entry
            entp->d_name == std::string_view{".."} ) // do not process parent entry
            continue;

        batch_names.emplace_back(entp->d_name, entp->d_namlen);
        if( batch_names.size() >= effective_limit() ) {
            if( !process_batch() )
                return 0;
            batch_names.clear();
            batch_limit = kNextBatchSize;
            batch_names.reserve(effective_limit());
        }
    }

    process_batch();
    return 0;
}

int Fetching::ReadDirAttributesBulk(const int _dir_fd,
                                    const std::function<bool(size_t _fetched_now)> &_cb_fetch,
                                    const Callback &_cb_param,
                                    const size_t _max_entries)
{
    return ReadDirAttributesBulk(nc::routedio::RoutedIO::Direct, _dir_fd, _cb_fetch, _cb_param, _max_entries, false);
}

int Fetching::ReadDirAttributesBulk(routedio::PosixIOInterface &_io,
                                    const int _dir_fd,
                                    const std::function<bool(size_t _fetched_now)> &_cb_fetch,
                                    const Callback &_cb_param,
                                    const size_t _max_entries,
                                    const bool _prefer_helper)
{
    attrlist attr_list;
    memset(&attr_list, 0, sizeof(attr_list));
    attr_list.bitmapcount = ATTR_BIT_MAP_COUNT;
    attr_list.commonattr = ATTR_CMN_RETURNED_ATTRS | ATTR_CMN_NAME | ATTR_CMN_ERROR | ATTR_CMN_DEVID |
                           ATTR_CMN_OBJTYPE | ATTR_CMN_OWNERID | ATTR_CMN_GRPID | ATTR_CMN_ACCESSMASK | ATTR_CMN_FLAGS |
                           ATTR_CMN_FILEID;
    attr_list.commonattr |=
        ATTR_CMN_CRTIME | ATTR_CMN_MODTIME | ATTR_CMN_CHGTIME | ATTR_CMN_ACCTIME | ATTR_CMN_ADDEDTIME;
    attr_list.fileattr = ATTR_FILE_DATALENGTH;
    attr_list.forkattr = ATTR_CMNEXT_EXT_FLAGS;

    constexpr uint64_t options = FSOPT_ATTR_CMN_EXTENDED;
    // A larger buffer means fewer getattrlistbulk() calls - the per-call overhead is non-trivial
    // for directories with hundreds of thousands of entries (2809 calls for 1M items with 64 KiB
    // vs 176 calls with 1 MiB, measured ~5% faster end-to-end). Helper XPC messages cap at 512 KiB.
    constexpr size_t attr_buf_size = size_t{1024} * 1024;
    constexpr size_t helper_buf_size = size_t{512} * 1024;
    const size_t call_buf_size = (_prefer_helper || _io.isrouted()) ? helper_buf_size : attr_buf_size;
    // A per-thread scratch buffer reused across calls on the same thread and automatically freed
    // via pthread TLS destructor when ephemeral worker threads (e.g. BuildColumnarListing) exit.
    static const pthread_key_t attr_buf_key = [] {
        pthread_key_t k = 0;
        pthread_key_create(&k, std::free);
        return k;
    }();
    auto *attr_buf = static_cast<char *>(pthread_getspecific(attr_buf_key));
    if( attr_buf == nullptr ) {
        attr_buf = static_cast<char *>(std::malloc(attr_buf_size));
        if( attr_buf == nullptr )
            return ENOMEM;
        pthread_setspecific(attr_buf_key, attr_buf);
    }
    size_t processed_entries = 0;
    CallbackParams params;
    while( true ) {
        const int retcount = _io.getattrlistbulk(_dir_fd, &attr_list, attr_buf, call_buf_size, options, _prefer_helper);
        if( retcount < 0 )
            return errno;

        if( retcount == 0 )
            return 0;

        if( !_cb_fetch(retcount) )
            return 0;

        nc::base::BulkAttrBatch batch{attr_buf, call_buf_size, retcount};
        nc::base::BulkAttrEntry entry;
        while( batch.Next(entry) ) {
            if( _max_entries != 0 && processed_entries >= _max_entries )
                return 0;

            if( entry.ReadError() != 0 )
                continue;

            const char *filename_cstr = nullptr;
            if( !entry.HasCommon(ATTR_CMN_NAME) || entry.ReadStringRef(&filename_cstr).empty() ||
                filename_cstr == nullptr )
                continue; // can't work without filename
            params.filename = filename_cstr;

            if( entry.HasCommon(ATTR_CMN_DEVID) ) {
                if( !entry.Read(params.dev) )
                    continue;
            }

            params.mode = 0;
            if( entry.HasCommon(ATTR_CMN_OBJTYPE) ) {
                fsobj_type_t obj_type = VNON;
                if( !entry.Read(obj_type) )
                    continue;
                params.mode = VNodeToUnixMode(obj_type);
            }

            if( entry.HasCommon(ATTR_CMN_CRTIME) ) {
                timespec ts{};
                if( !entry.Read(ts) )
                    continue;
                params.crt_time = ts.tv_sec;
            }
            else {
                params.crt_time = 0;
            }

            if( entry.HasCommon(ATTR_CMN_MODTIME) ) {
                timespec ts{};
                if( !entry.Read(ts) )
                    continue;
                params.mod_time = ts.tv_sec;
            }
            else {
                params.mod_time = 0;
            }

            if( entry.HasCommon(ATTR_CMN_CHGTIME) ) {
                timespec ts{};
                if( !entry.Read(ts) )
                    continue;
                params.chg_time = ts.tv_sec;
            }
            else {
                params.chg_time = 0;
            }

            if( entry.HasCommon(ATTR_CMN_ACCTIME) ) {
                timespec ts{};
                if( !entry.Read(ts) )
                    continue;
                params.acc_time = ts.tv_sec;
            }
            else {
                params.acc_time = 0;
            }

            if( entry.HasCommon(ATTR_CMN_OWNERID) ) {
                if( !entry.Read(params.uid) )
                    continue;
            }
            else {
                params.uid = 0;
            }

            if( entry.HasCommon(ATTR_CMN_GRPID) ) {
                if( !entry.Read(params.gid) )
                    continue;
            }
            else {
                params.gid = 0;
            }

            if( entry.HasCommon(ATTR_CMN_ACCESSMASK) ) {
                u_int32_t access = 0;
                if( !entry.Read(access) )
                    continue;
                params.mode |= access & (~S_IFMT);
            }

            if( entry.HasCommon(ATTR_CMN_FLAGS) ) {
                if( !entry.Read(params.flags) )
                    continue;
            }
            else {
                params.flags = 0;
            }

            if( entry.HasCommon(ATTR_CMN_FILEID) ) {
                if( !entry.Read(params.inode) )
                    continue;
            }
            else {
                params.inode = 0;
            }

            if( entry.HasCommon(ATTR_CMN_ADDEDTIME) ) {
                timespec ts{};
                if( !entry.Read(ts) )
                    continue;
                params.add_time = ts.tv_sec;
            }
            else {
                params.add_time = -1;
            }

            if( entry.HasFile(ATTR_FILE_DATALENGTH) ) {
                if( !entry.Read(params.size) )
                    continue;
            }
            else {
                params.size = -1;
            }

            if( entry.HasFork(ATTR_CMNEXT_EXT_FLAGS) ) {
                if( !entry.Read(params.ext_flags) )
                    continue;
                params.no_xattrs = (params.ext_flags & EF_NO_XATTRS) != 0;
            }
            else {
                params.ext_flags = 0;
                params.no_xattrs = false;
            }

            _cb_param(params);
            ++processed_entries;
        }
    }
}

} // namespace nc::vfs::native
