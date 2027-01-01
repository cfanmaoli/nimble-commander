// Copyright (C) 2017-2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#include "CopyingJobInternal.h"
#include "../NativeBulkScan.h"
#include <RoutedIO/RoutedIO.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

namespace nc::ops {

template <class T>
static void ReverseForEachDirectoryInString(const std::string &_path, T _callable)
{
    size_t range_end = std::string::npos;
    size_t last_slash;
    while( (last_slash = _path.find_last_of('/', range_end)) != std::string::npos ) {
        if( !_callable(_path.substr(0, last_slash + 1)) )
            break;
        if( last_slash == 0 )
            break;
        range_end = last_slash - 1;
    }
}

// build directories for every entrance of '/' in m_DestinationPath
// for /bin/abra/cadabra/ will check and build: /bin, /bin/abra, /bin/abra/cadabra
// for /bin/abra/cadabra  will check and build: /bin, /bin/abra
CopyingJob::StepResult CopyingJob::BuildDestinationDirectory() const
{
    // find directories to build
    std::vector<std::string> paths_to_build;
    ReverseForEachDirectoryInString(m_DestinationPath, [&](std::string _path) {
        if( !m_DestinationHost->Exists(_path) ) {
            paths_to_build.emplace_back(std::move(_path));
            return true;
        }
        else
            return false;
    });

    // found directories are in a reverse order, so reverse this list
    std::ranges::reverse(paths_to_build);

    VFSHost::WriteBatchGuard batch(m_DestinationHost);

    // build absent directories. no skipping here - all or nothing.
    for( const auto &path : paths_to_build ) {
        while( true ) {
            const std::expected<void, Error> rc = m_DestinationHost->CreateDirectory(path, copying::g_NewDirectoryMode);
            if( rc )
                break;
            switch( m_OnCantCreateDestinationRootDir(rc.error(), path, *m_DestinationHost) ) {
                case CantCreateDestinationRootDirResolution::Stop:
                    return StepResult::Stop;
                case CantCreateDestinationRootDirResolution::Retry:
                    continue;
            };
        }
    }

    if( const auto rc = batch.Commit([this] { return IsStopped(); }); !rc ) {
        if( !IsStopped() )
            std::ignore = m_OnCantCreateDestinationRootDir(rc.error(), m_DestinationPath, *m_DestinationHost);
        return StepResult::Stop;
    }

    return StepResult::Ok;
}

CopyingJob::StepResult CopyingJob::CopyNativeDirectoryToNativeDirectory(vfs::NativeHost &_native_host,
                                                                        const std::string &_src_path,
                                                                        const std::string &_dst_path) const
{
    auto &io = routedio::RoutedIO::Default;

    std::string target_path = _dst_path;
    bool need_mkdir = true;
    struct stat dst_stat_buf{};
    if( io.lstat(_dst_path.c_str(), &dst_stat_buf) != -1 ) {
        if( !S_ISDIR(dst_stat_buf.st_mode) ) {
            switch( m_OnNotADirectory(_dst_path, _native_host) ) {
                case NotADirectoryResolution::Skip:
                    return StepResult::Skipped;
                case NotADirectoryResolution::Stop:
                    return StepResult::Stop;
                case NotADirectoryResolution::Overwrite:
                    break;
            }
            if( IsScanIncomplete(m_CurrentlyProcessingSourceItemIndex) ) {
                // At least one item inside this folder was skipped during scan: do not replace
                // the existing destination file with an incomplete directory.
                return StepResult::Skipped;
            }
            // Keep the existing file intact until the replacement directory and all of its
            // children have been copied and verified.
            while( true ) {
                const std::string candidate = copying::MakeSiblingStagingPath(_dst_path);
                if( io.mkdir(candidate.c_str(), copying::g_NewDirectoryMode) == 0 ) {
                    target_path = candidate;
                    need_mkdir = false;
                    m_StagedDirectoryReplacements.push_back(
                        {.source_index = m_CurrentlyProcessingSourceItemIndex,
                         .dst_path = std::string(utility::PathManip::WithoutTrailingSlashes(_dst_path)),
                         .staged_path = target_path});
                    break;
                }
                if( errno == EEXIST )
                    continue;
                switch( m_OnCantCreateDestinationDir(Error{Error::POSIX, errno}, _dst_path, _native_host) ) {
                    case CantCreateDestinationDirResolution::Skip:
                        return StepResult::Skipped;
                    case CantCreateDestinationDirResolution::Stop:
                        return StepResult::Stop;
                    case CantCreateDestinationDirResolution::Retry:
                        continue;
                }
            }
        }
        else {
            need_mkdir = false;
        }
    }

    if( need_mkdir ) {
        while( true ) {
            const auto rc = io.mkdir(target_path.c_str(), copying::g_NewDirectoryMode);
            if( rc == 0 )
                break;
            switch( m_OnCantCreateDestinationDir(Error{Error::POSIX, errno}, _dst_path, _native_host) ) {
                case CantCreateDestinationDirResolution::Skip:
                    return StepResult::Skipped;
                case CantCreateDestinationDirResolution::Stop:
                    return StepResult::Stop;
                case CantCreateDestinationDirResolution::Retry:
                    continue;
            }
        }
    }

    // do attributes stuff
    int src_fd = io.open(_src_path.c_str(), O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if( src_fd == -1 )
        return StepResult::Ok;
    const auto clean_src_fd = at_scope_end([&] { close(src_fd); });

    int dst_fd = io.open(target_path.c_str(), O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if( dst_fd == -1 )
        return StepResult::Ok;
    const auto clean_dst_fd = at_scope_end([&] { close(dst_fd); });

    NativeFDStatWithHints src_stat_hints{};
    if( FStatNativeFDWithHints(src_fd, src_stat_hints) != 0 )
        return StepResult::Ok;
    const struct stat &src_stat = src_stat_hints.st;

    DirectoryMetadataFixup dir_fixup;
    dir_fixup.path = std::filesystem::path{target_path};

    if( m_Options.copy_unix_flags ) {
        // Always record permission fixup because mkdir() is masked by process umask.
        dir_fixup.mode = src_stat.st_mode & copying::g_ChModMask;
        dir_fixup.has_mode = true;

        const uint32_t safe_flags =
            src_stat.st_flags & ~static_cast<uint32_t>(SF_DATALESS | UF_IMMUTABLE | SF_IMMUTABLE);
        if( safe_flags != 0 || (!need_mkdir && dst_stat_buf.st_flags != 0) )
            fchflags(dst_fd, safe_flags);
        if( (src_stat.st_flags & UF_IMMUTABLE) != 0 ) {
            m_TargetFlagsFixupEpilogue.push_back(
                {.path = std::filesystem::path{target_path},
                 .flags = src_stat.st_flags & ~static_cast<uint32_t>(SF_DATALESS | SF_IMMUTABLE)});
        }
        if( !src_stat_hints.known_no_acl ) {
            if( acl_t acl = acl_get_fd_np(src_fd, ACL_TYPE_EXTENDED) ) {
                const auto free_acl = at_scope_end([acl] { acl_free(acl); });
                std::ignore = acl_set_fd_np(dst_fd, acl, ACL_TYPE_EXTENDED);
            }
        }
    }

    if( m_Options.copy_xattrs && !src_stat_hints.known_no_xattrs )
        CopyXattrsFromNativeFDToNativeFD(src_fd, dst_fd);

    // Apply ownership BEFORE epilogue fchmod so POSIX chown does not strip S_ISUID / S_ISGID bits.
    // Skip no-op chown when dst_fd already has exact source uid/gid.
    if( m_Options.copy_unix_owners ) {
        struct stat dst_fd_stat{};
        const bool have_dst_stat = (fstat(dst_fd, &dst_fd_stat) == 0);
        if( !have_dst_stat || src_stat.st_uid != dst_fd_stat.st_uid || src_stat.st_gid != dst_fd_stat.st_gid ) {
            if( io.isrouted() )
                io.lchown(target_path.c_str(), src_stat.st_uid, src_stat.st_gid);
            else
                fchown(dst_fd, src_stat.st_uid, src_stat.st_gid);
        }
    }

    if( m_Options.copy_file_times ) {
        dir_fixup.atime = src_stat.st_atimespec;
        dir_fixup.mtime = src_stat.st_mtimespec;
        dir_fixup.ctime = src_stat.st_ctimespec;
        dir_fixup.btime = src_stat.st_birthtimespec;
        dir_fixup.has_times = true;
    }

    if( dir_fixup.has_mode || dir_fixup.has_times )
        m_TargetDirMetadataFixupEpilogue.emplace_back(std::move(dir_fixup));

    return StepResult::Ok;
}

CopyingJob::StepResult CopyingJob::CopyVFSDirectoryToNativeDirectory(VFSHost &_src_vfs,
                                                                     const std::string &_src_path,
                                                                     vfs::NativeHost &_dst_host,
                                                                     const std::string &_dst_path) const
{
    auto &io = routedio::RoutedIO::Default;

    std::string target_path = _dst_path;
    bool need_mkdir = true;
    struct stat dst_stat_buf{};
    if( io.lstat(_dst_path.c_str(), &dst_stat_buf) != -1 ) {
        if( !S_ISDIR(dst_stat_buf.st_mode) ) {
            switch( m_OnNotADirectory(_dst_path, _dst_host) ) {
                case NotADirectoryResolution::Skip:
                    return StepResult::Skipped;
                case NotADirectoryResolution::Stop:
                    return StepResult::Stop;
                case NotADirectoryResolution::Overwrite:
                    break;
            }
            if( IsScanIncomplete(m_CurrentlyProcessingSourceItemIndex) ) {
                // At least one item inside this folder was skipped during scan: do not replace
                // the existing destination file with an incomplete directory.
                return StepResult::Skipped;
            }
            // Keep the existing file intact until the replacement directory and all of its
            // children have been copied and verified.
            while( true ) {
                const std::string candidate = copying::MakeSiblingStagingPath(_dst_path);
                if( io.mkdir(candidate.c_str(), copying::g_NewDirectoryMode) == 0 ) {
                    target_path = candidate;
                    need_mkdir = false;
                    m_StagedDirectoryReplacements.push_back(
                        {.source_index = m_CurrentlyProcessingSourceItemIndex,
                         .dst_path = std::string(utility::PathManip::WithoutTrailingSlashes(_dst_path)),
                         .staged_path = target_path});
                    break;
                }
                if( errno == EEXIST )
                    continue;
                switch( m_OnCantCreateDestinationDir(Error{Error::POSIX, errno}, _dst_path, _dst_host) ) {
                    case CantCreateDestinationDirResolution::Skip:
                        return StepResult::Skipped;
                    case CantCreateDestinationDirResolution::Stop:
                        return StepResult::Stop;
                    case CantCreateDestinationDirResolution::Retry:
                        continue;
                }
            }
        }
        else {
            need_mkdir = false;
        }
    }

    if( need_mkdir ) {
        while( true ) {
            const auto rc = io.mkdir(target_path.c_str(), copying::g_NewDirectoryMode);
            if( rc == 0 )
                break;
            switch( m_OnCantCreateDestinationDir(Error{Error::POSIX, errno}, _dst_path, _dst_host) ) {
                case CantCreateDestinationDirResolution::Skip:
                    return StepResult::Skipped;
                case CantCreateDestinationDirResolution::Stop:
                    return StepResult::Stop;
                case CantCreateDestinationDirResolution::Retry:
                    continue;
            }
        }
    }

    VFSStat src_stat_buffer;
    if( const std::expected<VFSStat, Error> exp_src_stat_buffer = _src_vfs.Stat(_src_path, 0) ) {
        src_stat_buffer = *exp_src_stat_buffer;
    }
    else {
        return StepResult::Ok;
    }

    DirectoryMetadataFixup dir_fixup;
    dir_fixup.path = std::filesystem::path{target_path};

    if( m_Options.copy_unix_flags ) {
        const mode_t mode = src_stat_buffer.mode & copying::g_ChModMask;
        if( mode != copying::g_NewDirectoryMode ) {
            dir_fixup.mode = mode;
            dir_fixup.has_mode = true;
        }

        if( src_stat_buffer.meaning.flags ) {
            std::ignore = _dst_host.SetFlags(target_path,
                                             src_stat_buffer.flags &
                                                 ~static_cast<uint32_t>(SF_DATALESS | UF_IMMUTABLE | SF_IMMUTABLE),
                                             VFSFlags::F_NoFollow);
        }
    }

    // xattr processing
    if( m_Options.copy_xattrs ) {
        if( const std::expected<std::shared_ptr<VFSFile>, Error> exp_src_file = _src_vfs.CreateFile(_src_path) ) {
            const auto src_flags = VFSFlags::OF_Read | VFSFlags::OF_Directory | VFSFlags::OF_ShLock;
            if( auto &src_file = **exp_src_file; src_file.Open(src_flags) ) {
                if( src_file.XAttrCount() > 0 )
                    CopyXattrsFromVFSFileToPath(src_file, target_path.c_str());
            }
        }
    }

    if( m_Options.copy_file_times ) {
        dir_fixup.atime = src_stat_buffer.atime;
        dir_fixup.mtime = src_stat_buffer.mtime;
        dir_fixup.ctime = src_stat_buffer.ctime;
        dir_fixup.btime = src_stat_buffer.btime;
        dir_fixup.has_times = true;
    }

    if( dir_fixup.has_mode || dir_fixup.has_times )
        m_TargetDirMetadataFixupEpilogue.emplace_back(std::move(dir_fixup));

    return StepResult::Ok;
}

CopyingJob::StepResult CopyingJob::CopyVFSDirectoryToVFSDirectory(VFSHost &_src_vfs,
                                                                  const std::string &_src_path,
                                                                  const std::string &_dst_path) const
{
    VFSStat src_st;
    while( true ) {
        const std::expected<VFSStat, Error> exp_src_st = _src_vfs.Stat(_src_path, 0);
        if( exp_src_st ) {
            src_st = *exp_src_st;
            break;
        }
        switch( m_OnCantAccessSourceItem(exp_src_st.error(), _src_path, _src_vfs) ) {
            case CantAccessSourceItemResolution::Skip:
                return StepResult::Skipped;
            case CantAccessSourceItemResolution::Stop:
                return StepResult::Stop;
            case CantAccessSourceItemResolution::Retry:
                continue;
        }
    }

    std::string target_path = _dst_path;
    bool need_mkdir = true;
    if( const auto dst_st = m_DestinationHost->Stat(_dst_path, VFSFlags::F_NoFollow) ) {
        if( !S_ISDIR(dst_st->mode) ) {
            switch( m_OnNotADirectory(_dst_path, *m_DestinationHost) ) {
                case NotADirectoryResolution::Skip:
                    return StepResult::Skipped;
                case NotADirectoryResolution::Stop:
                    return StepResult::Stop;
                case NotADirectoryResolution::Overwrite:
                    break;
            }
            if( IsScanIncomplete(m_CurrentlyProcessingSourceItemIndex) ) {
                // At least one item inside this folder was skipped during scan: do not replace
                // the existing destination file with an incomplete directory.
                return StepResult::Skipped;
            }
            while( true ) {
                const std::string candidate = copying::MakeSiblingStagingPath(_dst_path);
                const std::expected<void, Error> rc =
                    m_DestinationHost->CreateDirectory(candidate, copying::g_NewDirectoryMode);
                if( rc ) {
                    target_path = candidate;
                    need_mkdir = false;
                    m_StagedDirectoryReplacements.push_back(
                        {.source_index = m_CurrentlyProcessingSourceItemIndex,
                         .dst_path = std::string(utility::PathManip::WithoutTrailingSlashes(_dst_path)),
                         .staged_path = target_path});
                    break;
                }
                if( rc.error() == Error{Error::POSIX, EEXIST} )
                    continue;
                switch( m_OnCantCreateDestinationDir(rc.error(), _dst_path, *m_DestinationHost) ) {
                    case CantCreateDestinationDirResolution::Skip:
                        return StepResult::Skipped;
                    case CantCreateDestinationDirResolution::Stop:
                        return StepResult::Stop;
                    case CantCreateDestinationDirResolution::Retry:
                        continue;
                }
            }
        }
        else {
            need_mkdir = false;
        }
    }

    if( need_mkdir ) {
        while( true ) {
            const std::expected<void, Error> rc =
                m_DestinationHost->CreateDirectory(target_path, copying::g_NewDirectoryMode);
            if( rc )
                break;
            switch( m_OnCantCreateDestinationDir(rc.error(), _dst_path, *m_DestinationHost) ) {
                case CantCreateDestinationDirResolution::Skip:
                    return StepResult::Skipped;
                case CantCreateDestinationDirResolution::Stop:
                    return StepResult::Stop;
                case CantCreateDestinationDirResolution::Retry:
                    continue;
            }
        }
    }

    if( m_Options.copy_unix_flags && (m_DestinationHost->Features() & vfs::HostFeatures::SetPermissions) ) {
        // change unix mode - only schedule if needed
        const mode_t mode = src_st.mode & copying::g_ChModMask;
        if( mode != copying::g_NewDirectoryMode )
            m_TargetDirMetadataFixupEpilogue.push_back(
                {.path = std::filesystem::path{target_path}, .mode = mode, .has_mode = true});

        // TODO: chflags??
    }

    if( m_Options.copy_file_times && (m_DestinationHost->Features() & vfs::HostFeatures::SetTimes) ) {
        // TODO: move to epilogue
        // TODO: currently silently ignoring the result of chtime, that's wrong
        // NOLINTBEGIN(bugprone-unused-return-value)
        m_DestinationHost->SetTimes(
            target_path, src_st.btime.tv_sec, src_st.mtime.tv_sec, src_st.ctime.tv_sec, src_st.atime.tv_sec);
        // NOLINTEND(bugprone-unused-return-value)
    }

    return StepResult::Ok;
}

} // namespace nc::ops
