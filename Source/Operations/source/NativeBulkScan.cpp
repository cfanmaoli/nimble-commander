// Copyright (C) 2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#include "NativeBulkScan.h"
#include <Base/BulkAttrCursor.h>
#include <Base/algo.h>
#include <RoutedIO/RoutedIO.h>
#include <VFS/Native.h>
#include <algorithm>
#include <cerrno>
#include <cstring>
#include <fcntl.h>
#include <sys/attr.h>
#include <sys/stat.h>
#include <sys/vnode.h>
#include <typeinfo>
#include <unistd.h>

namespace nc::ops {

namespace {

constexpr size_t kBulkScanBufferSize = size_t{256} * 1024;

constexpr mode_t BulkVNodeToUnixMode(const fsobj_type_t _vtype) noexcept
{
    switch( _vtype ) {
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
    }
}

bool IsUnsupportedBulkErrno(const int _err) noexcept
{
    return _err == ENOTSUP || _err == EOPNOTSUPP || _err == ENOSYS || _err == EINVAL;
}

bool ParseStatWithHintsBuffer(const char *_buf,
                              const size_t _buf_size,
                              const bool _expect_ext_sec,
                              struct ::stat &_out_st,
                              bool &_out_no_xattrs,
                              bool &_out_no_acl) noexcept
{
    uint32_t total_len = 0;
    std::memcpy(&total_len, _buf, sizeof(total_len));
    constexpr size_t kHeaderSize = sizeof(uint32_t) + sizeof(attribute_set_t);
    // With FSOPT_REPORT_FULLSIZE, total_len is the full size required for all requested
    // attributes; reject truncated buffers so oversized ACLs fall back with known_no_acl = false.
    if( total_len < kHeaderSize || total_len > _buf_size )
        return false;

    attribute_set_t ret{};
    std::memcpy(&ret, _buf + sizeof(uint32_t), sizeof(ret));

    constexpr attrgroup_t kRequiredCommon = ATTR_CMN_DEVID | ATTR_CMN_OBJTYPE | ATTR_CMN_CRTIME | ATTR_CMN_MODTIME |
                                            ATTR_CMN_CHGTIME | ATTR_CMN_ACCTIME | ATTR_CMN_OWNERID | ATTR_CMN_GRPID |
                                            ATTR_CMN_ACCESSMASK | ATTR_CMN_FLAGS | ATTR_CMN_FILEID;
    if( (ret.commonattr & kRequiredCommon) != kRequiredCommon )
        return false;

    nc::base::BulkAttrEntry entry{_buf + kHeaderSize, _buf + total_len, ret};

    dev_t dev = 0;
    fsobj_type_t obj_type = VNON;
    timespec crtime{};
    timespec modtime{};
    timespec chgtime{};
    timespec acctime{};
    uid_t uid = 0;
    gid_t gid = 0;
    uint32_t access_mask = 0;
    uint32_t flags = 0;
    bool has_ext_sec = false;
    uint64_t fileid = 0;
    uint32_t link_count = 1;
    off_t data_len = 0;
    bool has_data_len = false;
    uint64_t ext_flags = 0;
    bool has_ext_flags = false;

    if( !entry.Read(dev) || !entry.Read(obj_type) || !entry.Read(crtime) || !entry.Read(modtime) ||
        !entry.Read(chgtime) || !entry.Read(acctime) || !entry.Read(uid) || !entry.Read(gid) ||
        !entry.Read(access_mask) || !entry.Read(flags) ) {
        return false;
    }

    if( entry.HasCommon(ATTR_CMN_EXTENDED_SECURITY) ) {
        attrreference_t extsec{};
        if( !entry.Read(extsec) )
            return false;
        has_ext_sec = true;
    }

    if( !entry.Read(fileid) )
        return false;

    if( obj_type != VREG && obj_type != VDIR )
        return false;

    if( entry.HasFile(ATTR_FILE_LINKCOUNT) ) {
        if( !entry.Read(link_count) )
            return false;
    }

    if( entry.HasFile(ATTR_FILE_DATALENGTH) ) {
        if( !entry.Read(data_len) )
            return false;
        has_data_len = true;
    }

    if( obj_type == VREG && !has_data_len )
        return false;

    if( entry.HasFork(ATTR_CMNEXT_EXT_FLAGS) ) {
        if( !entry.Read(ext_flags) )
            return false;
        has_ext_flags = true;
    }

    std::memset(&_out_st, 0, sizeof(_out_st));
    _out_st.st_dev = dev;
    _out_st.st_ino = fileid;
    _out_st.st_mode = static_cast<mode_t>(BulkVNodeToUnixMode(obj_type) | (access_mask & ~S_IFMT));
    _out_st.st_nlink = static_cast<nlink_t>(std::min<uint32_t>(link_count, std::numeric_limits<nlink_t>::max()));
    _out_st.st_uid = uid;
    _out_st.st_gid = gid;
    _out_st.st_size = (obj_type == VREG) ? data_len : 0;
    _out_st.st_flags = flags;
    _out_st.st_birthtimespec = crtime;
    _out_st.st_mtimespec = modtime;
    _out_st.st_ctimespec = chgtime;
    _out_st.st_atimespec = acctime;

    _out_no_xattrs = has_ext_flags && ((ext_flags & EF_NO_XATTRS) != 0);
    _out_no_acl = _expect_ext_sec && !has_ext_sec;
    return true;
}

} // namespace

bool CanUseNativeBulkScan(const VFSHost &_host) noexcept
{
    return _host.IsNativeFS() && typeid(_host) == typeid(vfs::NativeHost) && !routedio::RoutedIO::Default.isrouted();
}

BulkScanResult ReadNativeDirBulk(const std::string &_dir_path,
                                 const BulkScanAttrs _attrs,
                                 const bool _follow_symlinks,
                                 std::vector<char> &_scratch_buf,
                                 const std::function<bool()> &_should_stop)
{
    BulkScanResult result;
    if( _should_stop && _should_stop() ) {
        result.status = BulkScanStatus::Cancelled;
        return result;
    }

    int open_flags = O_RDONLY | O_DIRECTORY | O_CLOEXEC;
    if( !_follow_symlinks )
        open_flags |= O_NOFOLLOW;

    const int dir_fd = ::open(_dir_path.c_str(), open_flags);
    if( dir_fd < 0 ) {
        const int err = errno;
        result.status = IsUnsupportedBulkErrno(err) ? BulkScanStatus::Unsupported : BulkScanStatus::AccessError;
        result.error_code = err;
        return result;
    }
    const auto close_dir = at_scope_end([dir_fd] { ::close(dir_fd); });

    if( _scratch_buf.size() < kBulkScanBufferSize )
        _scratch_buf.resize(kBulkScanBufferSize);

    struct attrlist al{};
    al.bitmapcount = ATTR_BIT_MAP_COUNT;
    al.commonattr = ATTR_CMN_RETURNED_ATTRS | ATTR_CMN_NAME | ATTR_CMN_ERROR | ATTR_CMN_DEVID | ATTR_CMN_OBJTYPE |
                    ATTR_CMN_ACCESSMASK | ATTR_CMN_FLAGS | ATTR_CMN_FILEID;
    if( _attrs == BulkScanAttrs::Full )
        al.commonattr |= ATTR_CMN_MODTIME | ATTR_CMN_OWNERID | ATTR_CMN_GRPID;
    al.dirattr = ATTR_DIR_MOUNTSTATUS;
    al.fileattr = ATTR_FILE_DATALENGTH;

    constexpr uint64_t options = FSOPT_NOFOLLOW;

    while( true ) {
        if( _should_stop && _should_stop() ) {
            result.status = BulkScanStatus::Cancelled;
            result.entries.clear();
            return result;
        }

        const int retcount = ::getattrlistbulk(dir_fd, &al, _scratch_buf.data(), _scratch_buf.size(), options);
        if( retcount < 0 ) {
            const int err = errno;
            if( err == EINTR )
                continue;
            result.status = IsUnsupportedBulkErrno(err) ? BulkScanStatus::Unsupported : BulkScanStatus::AccessError;
            result.error_code = err;
            result.entries.clear();
            return result;
        }
        if( retcount == 0 )
            break;

        nc::base::BulkAttrBatch batch{_scratch_buf.data(), _scratch_buf.size(), retcount};
        nc::base::BulkAttrEntry entry;
        while( batch.Next(entry) ) {
            const uint32_t entry_err = entry.ReadError();
            const char *name_cstr = nullptr;
            std::string_view name;
            if( entry.HasCommon(ATTR_CMN_NAME) )
                name = entry.ReadStringRef(&name_cstr);

            if( entry_err != 0 ) {
                if( name.empty() || name_cstr == nullptr ) {
                    result.status = BulkScanStatus::Unsupported;
                    result.error_code = static_cast<int>(entry_err);
                    result.entries.clear();
                    return result;
                }
                if( name == "." || name == ".." )
                    continue;
                BulkScanEntry err_item;
                err_item.name.assign(name.data(), name.size());
                err_item.error = static_cast<int>(entry_err);
                result.entries.emplace_back(std::move(err_item));
                continue;
            }

            if( name.empty() || name_cstr == nullptr ) {
                result.status = BulkScanStatus::Unsupported;
                result.error_code = EBADMSG;
                result.entries.clear();
                return result;
            }
            if( name == "." || name == ".." )
                continue;

            dev_t dev = 0;
            bool has_dev = false;
            if( entry.HasCommon(ATTR_CMN_DEVID) ) {
                if( !entry.Read(dev) ) {
                    result.status = BulkScanStatus::Unsupported;
                    result.error_code = EBADMSG;
                    result.entries.clear();
                    return result;
                }
                has_dev = true;
            }

            fsobj_type_t obj_type = VNON;
            if( !entry.HasCommon(ATTR_CMN_OBJTYPE) || !entry.Read(obj_type) ) {
                result.status = BulkScanStatus::Unsupported;
                result.error_code = EBADMSG;
                result.entries.clear();
                return result;
            }

            timespec mtime{};
            bool has_mtime = false;
            if( entry.HasCommon(ATTR_CMN_MODTIME) ) {
                if( !entry.Read(mtime) ) {
                    result.status = BulkScanStatus::Unsupported;
                    result.error_code = EBADMSG;
                    result.entries.clear();
                    return result;
                }
                has_mtime = true;
            }

            uid_t uid = 0;
            bool has_uid = false;
            if( entry.HasCommon(ATTR_CMN_OWNERID) ) {
                if( !entry.Read(uid) ) {
                    result.status = BulkScanStatus::Unsupported;
                    result.error_code = EBADMSG;
                    result.entries.clear();
                    return result;
                }
                has_uid = true;
            }

            gid_t gid = 0;
            bool has_gid = false;
            if( entry.HasCommon(ATTR_CMN_GRPID) ) {
                if( !entry.Read(gid) ) {
                    result.status = BulkScanStatus::Unsupported;
                    result.error_code = EBADMSG;
                    result.entries.clear();
                    return result;
                }
                has_gid = true;
            }

            uint32_t access_mask = 0;
            if( !entry.HasCommon(ATTR_CMN_ACCESSMASK) || !entry.Read(access_mask) ) {
                result.status = BulkScanStatus::Unsupported;
                result.error_code = EBADMSG;
                result.entries.clear();
                return result;
            }

            uint32_t flags = 0;
            bool has_flags = false;
            if( entry.HasCommon(ATTR_CMN_FLAGS) ) {
                if( !entry.Read(flags) ) {
                    result.status = BulkScanStatus::Unsupported;
                    result.error_code = EBADMSG;
                    result.entries.clear();
                    return result;
                }
                has_flags = true;
            }

            uint64_t inode = 0;
            bool has_inode = false;
            if( entry.HasCommon(ATTR_CMN_FILEID) ) {
                if( !entry.Read(inode) ) {
                    result.status = BulkScanStatus::Unsupported;
                    result.error_code = EBADMSG;
                    result.entries.clear();
                    return result;
                }
                has_inode = true;
            }

            uint32_t mount_status = 0;
            if( entry.HasDir(ATTR_DIR_MOUNTSTATUS) ) {
                if( !entry.Read(mount_status) ) {
                    result.status = BulkScanStatus::Unsupported;
                    result.error_code = EBADMSG;
                    result.entries.clear();
                    return result;
                }
            }

            off_t data_len = 0;
            bool has_size = false;
            if( entry.HasFile(ATTR_FILE_DATALENGTH) ) {
                if( !entry.Read(data_len) ) {
                    result.status = BulkScanStatus::Unsupported;
                    result.error_code = EBADMSG;
                    result.entries.clear();
                    return result;
                }
                has_size = true;
            }

            if( _attrs == BulkScanAttrs::Full && (!has_uid || !has_gid || !has_flags) ) {
                result.status = BulkScanStatus::Unsupported;
                result.error_code = ENOTSUP;
                result.entries.clear();
                return result;
            }

            BulkScanEntry item;
            item.name.assign(name.data(), name.size());

            const bool is_mnt_or_firmlink =
                obj_type == VDIR && ((mount_status & DIR_MNTSTATUS_MNTPOINT) != 0 || (flags & SF_FIRMLINK) != 0);

            if( _follow_symlinks && obj_type == VLNK ) {
                struct ::stat resolved_st{};
                if( ::fstatat(dir_fd, name_cstr, &resolved_st, 0) == 0 ) {
                    VFSStat::FromSysStat(resolved_st, item.stat);
                }
                else {
                    item.error = errno;
                }
            }
            else if( is_mnt_or_firmlink ) {
                // getattrlistbulk() returns attributes of the underlying mountpoint / firmlink vnode
                // rather than the mounted root / firmlink target; fstatat(AT_SYMLINK_NOFOLLOW)
                // crosses mountpoints and firmlinks without following symlinks.
                struct ::stat mounted_st{};
                if( ::fstatat(dir_fd, name_cstr, &mounted_st, AT_SYMLINK_NOFOLLOW) == 0 ) {
                    VFSStat::FromSysStat(mounted_st, item.stat);
                }
                else {
                    item.error = errno;
                }
            }
            else if( obj_type == VNON || (obj_type == VREG && !has_size) ) {
                // Rare filesystem returning VNON or omitting ATTR_FILE_DATALENGTH for a regular file.
                struct ::stat fallback_st{};
                const int fstat_flags = (obj_type == VNON && _follow_symlinks) ? 0 : AT_SYMLINK_NOFOLLOW;
                if( ::fstatat(dir_fd, name_cstr, &fallback_st, fstat_flags) == 0 ) {
                    VFSStat::FromSysStat(fallback_st, item.stat);
                }
                else {
                    item.error = errno;
                }
            }
            else {
                item.stat.mode = static_cast<uint16_t>(BulkVNodeToUnixMode(obj_type) | (access_mask & ~S_IFMT));
                item.stat.meaning.mode = 1;
                if( has_dev ) {
                    item.stat.dev = dev;
                    item.stat.meaning.dev = 1;
                }
                if( has_inode ) {
                    item.stat.inode = inode;
                    item.stat.meaning.inode = 1;
                }
                if( has_size ) {
                    item.stat.size = static_cast<uint64_t>(std::max<off_t>(data_len, 0));
                    item.stat.meaning.size = 1;
                }
                if( has_mtime ) {
                    item.stat.mtime = mtime;
                    item.stat.meaning.mtime = 1;
                }
                if( has_uid ) {
                    item.stat.uid = uid;
                    item.stat.meaning.uid = 1;
                }
                if( has_gid ) {
                    item.stat.gid = gid;
                    item.stat.meaning.gid = 1;
                }
                if( has_flags ) {
                    item.stat.flags = flags;
                    item.stat.meaning.flags = 1;
                }
            }

            result.entries.emplace_back(std::move(item));
        }

        if( batch.Malformed() ) {
            result.status = BulkScanStatus::Unsupported;
            result.error_code = EBADMSG;
            result.entries.clear();
            return result;
        }
    }

    result.status = BulkScanStatus::Ok;
    return result;
}

int FStatNativeFDWithHints(const int _fd, NativeFDStatWithHints &_out) noexcept
{
    _out = {};

    struct attrlist al{};
    al.bitmapcount = ATTR_BIT_MAP_COUNT;
    al.commonattr = ATTR_CMN_RETURNED_ATTRS | ATTR_CMN_DEVID | ATTR_CMN_OBJTYPE | ATTR_CMN_CRTIME | ATTR_CMN_MODTIME |
                    ATTR_CMN_CHGTIME | ATTR_CMN_ACCTIME | ATTR_CMN_OWNERID | ATTR_CMN_GRPID | ATTR_CMN_ACCESSMASK |
                    ATTR_CMN_FLAGS | ATTR_CMN_EXTENDED_SECURITY | ATTR_CMN_FILEID;
    al.fileattr = ATTR_FILE_LINKCOUNT | ATTR_FILE_DATALENGTH;
    al.forkattr = ATTR_CMNEXT_EXT_FLAGS;

    alignas(8) char buf[4096];
    if( ::fgetattrlist(_fd, &al, buf, sizeof(buf), FSOPT_ATTR_CMN_EXTENDED | FSOPT_REPORT_FULLSIZE) == 0 ) {
        if( ParseStatWithHintsBuffer(buf, sizeof(buf), true, _out.st, _out.known_no_xattrs, _out.known_no_acl) )
            return 0;
    }

    _out.known_no_xattrs = false;
    _out.known_no_acl = false;
    return ::fstat(_fd, &_out.st);
}

int LStatNativePathWithXAttrHint(const char *_path, struct ::stat &_st, bool &_known_no_xattrs) noexcept
{
    _known_no_xattrs = false;

    struct attrlist al{};
    al.bitmapcount = ATTR_BIT_MAP_COUNT;
    al.commonattr = ATTR_CMN_RETURNED_ATTRS | ATTR_CMN_DEVID | ATTR_CMN_OBJTYPE | ATTR_CMN_CRTIME | ATTR_CMN_MODTIME |
                    ATTR_CMN_CHGTIME | ATTR_CMN_ACCTIME | ATTR_CMN_OWNERID | ATTR_CMN_GRPID | ATTR_CMN_ACCESSMASK |
                    ATTR_CMN_FLAGS | ATTR_CMN_FILEID;
    al.fileattr = ATTR_FILE_LINKCOUNT | ATTR_FILE_DATALENGTH;
    al.forkattr = ATTR_CMNEXT_EXT_FLAGS;

    alignas(8) char buf[512];
    if( ::getattrlist(_path, &al, buf, sizeof(buf), FSOPT_NOFOLLOW | FSOPT_ATTR_CMN_EXTENDED | FSOPT_REPORT_FULLSIZE) ==
        0 ) {
        bool ignored_acl = false;
        if( ParseStatWithHintsBuffer(buf, sizeof(buf), false, _st, _known_no_xattrs, ignored_acl) )
            return 0;
    }
    else if( !IsUnsupportedBulkErrno(errno) ) {
        return -1;
    }

    _known_no_xattrs = false;
    return ::lstat(_path, &_st);
}

} // namespace nc::ops
