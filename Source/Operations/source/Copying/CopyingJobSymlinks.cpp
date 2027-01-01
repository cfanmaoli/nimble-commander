// Copyright (C) 2017-2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#include "CopyingJobInternal.h"
#include <RoutedIO/RoutedIO.h>
#include <VFS/Native.h>
#include <cerrno>
#include <sys/stat.h>
#include <unistd.h>

namespace nc::ops {

CopyingJob::StepResult CopyingJob::ProcessSymlinkItem(VFSHost &_source_host,
                                                      const std::string &_source_path,
                                                      const std::string &_destination_path,
                                                      const RequestNonexistentDst &_new_dst_callback)
{
    const auto dest_host_is_native = m_DestinationHost->IsNativeFS();
    if( _source_host.IsNativeFS() && dest_host_is_native ) { // native -> native
        if( m_Options.docopy ) {
            return CopyNativeSymlinkToNative(dynamic_cast<vfs::NativeHost &>(*m_DestinationHost),
                                             _source_path,
                                             _destination_path,
                                             _new_dst_callback);
        }
        else {
            const dev_t src_dev = (m_CurrentlyProcessingSourceItemIndex >= 0 &&
                                   m_CurrentlyProcessingSourceItemIndex < m_SourceItems.ItemsAmount())
                                      ? m_SourceItems.ItemDev(m_CurrentlyProcessingSourceItemIndex)
                                      : 0;
            const auto item_fs_info =
                VolumeInfoForDevPath(src_dev, std::filesystem::path{_source_path}.parent_path().native());
            const auto is_same_native_volume =
                utility::NativeFSManager::SameVolume(item_fs_info, m_DestinationNativeFSInfo);
            if( is_same_native_volume ) {
                return RenameNativeFile(
                    dynamic_cast<vfs::NativeHost &>(_source_host), _source_path, _destination_path, _new_dst_callback);
            }
            else {
                const auto result = CopyNativeSymlinkToNative(dynamic_cast<vfs::NativeHost &>(*m_DestinationHost),
                                                              _source_path,
                                                              _destination_path,
                                                              _new_dst_callback);
                if( result == StepResult::Ok ) { // mark source file for deletion
                    RecordMovedDestinationParentDir(_destination_path);
                    m_SourceItemsToDelete.emplace_back(m_CurrentlyProcessingSourceItemIndex);
                }
                return result;
            }
        }
    }
    else if( dest_host_is_native ) { // vfs -> native
        const auto result = CopyVFSSymlinkToNative(_source_host,
                                                   _source_path,
                                                   dynamic_cast<vfs::NativeHost &>(*m_DestinationHost),
                                                   _destination_path,
                                                   _new_dst_callback);
        if( !m_Options.docopy && result == StepResult::Ok ) {
            RecordMovedDestinationParentDir(_destination_path);
            m_SourceItemsToDelete.emplace_back(m_CurrentlyProcessingSourceItemIndex);
        }
        return result;
    }
    else { // vfs -> vfs
        const auto result = CopyVFSSymlinkToVFS(_source_host, _source_path, _destination_path, _new_dst_callback);
        if( !m_Options.docopy && result == StepResult::Ok )
            m_SourceItemsToDelete.emplace_back(m_CurrentlyProcessingSourceItemIndex);
        return result;
    }
    return StepResult::Stop;
}

CopyingJob::StepResult CopyingJob::CopyNativeSymlinkToNative(vfs::NativeHost &_native_host,
                                                             const std::string &_src_path,
                                                             const std::string &_dst_path,
                                                             const RequestNonexistentDst &_new_dst_callback) const
{
    auto &io = routedio::RoutedIO::Default;

    char linkpath[MAXPATHLEN];
    while( true ) {
        const auto sz = io.readlink(_src_path.c_str(), linkpath, sizeof(linkpath) - 1);
        if( sz >= 0 ) {
            linkpath[sz] = 0;
            break;
        }
        switch( m_OnCantAccessSourceItem(Error{Error::POSIX, errno}, _src_path, _native_host) ) {
            case CantAccessSourceItemResolution::Skip:
                return StepResult::Skipped;
            case CantAccessSourceItemResolution::Stop:
                return StepResult::Stop;
            case CantAccessSourceItemResolution::Retry:
                continue;
        }
    }

    struct stat dst_stat_buffer;
    if( io.lstat(_dst_path.c_str(), &dst_stat_buffer) == 0 ) {
        struct stat src_stat_buffer;
        while( true ) {
            const auto rc = io.lstat(_src_path.c_str(), &src_stat_buffer);
            if( rc == 0 )
                break;
            switch( m_OnCantAccessSourceItem(Error{Error::POSIX, errno}, _src_path, _native_host) ) {
                case CantAccessSourceItemResolution::Skip:
                    return StepResult::Skipped;
                case CantAccessSourceItemResolution::Stop:
                    return StepResult::Stop;
                case CantAccessSourceItemResolution::Retry:
                    continue;
            }
        }

        if( src_stat_buffer.st_dev == dst_stat_buffer.st_dev && src_stat_buffer.st_ino == dst_stat_buffer.st_ino ) {
            // symlinks have the same inode - it's the same object => we're done.
            return StepResult::Ok;
        }

        // different objects, need to erase destination before calling symlink()
        // need to ask user what to do
        const auto res = m_OnRenameDestinationAlreadyExists(src_stat_buffer, dst_stat_buffer, _dst_path);
        auto new_path = false;
        switch( res ) {
            case RenameDestExistsResolution::Skip:
                return StepResult::Skipped;
            case RenameDestExistsResolution::OverwriteOld:
                if( !copying::EntryIsOlder(dst_stat_buffer, src_stat_buffer) )
                    return StepResult::Skipped;
                [[fallthrough]];
            case RenameDestExistsResolution::Overwrite:
                break;
            case RenameDestExistsResolution::KeepBoth:
                _new_dst_callback();
                new_path = true;
                break;
            default:
                return StepResult::Stop;
        }

        if( !new_path ) {
            if( io.trash(_dst_path.c_str()) != 0 ) {
                while( true ) {
                    const auto rc =
                        S_ISDIR(dst_stat_buffer.st_mode) ? io.rmdir(_dst_path.c_str()) : io.unlink(_dst_path.c_str());
                    if( rc == 0 )
                        break;
                    switch( m_OnCantDeleteDestinationFile(Error{Error::POSIX, errno}, _dst_path, _native_host) ) {
                        case CantDeleteDestinationFileResolution::Skip:
                            return StepResult::Skipped;
                        case CantDeleteDestinationFileResolution::Stop:
                            return StepResult::Stop;
                        case CantDeleteDestinationFileResolution::Retry:
                            continue;
                    }
                }
            }
        }
    }

    while( true ) {
        const auto rc = io.symlink(linkpath, _dst_path.c_str());
        if( rc == 0 )
            break;
        switch( m_OnDestinationFileWriteError(Error{Error::POSIX, errno}, _dst_path, _native_host) ) {
            case DestinationFileWriteErrorResolution::Skip:
                return StepResult::Skipped;
            case DestinationFileWriteErrorResolution::Stop:
                return StepResult::Stop;
            case DestinationFileWriteErrorResolution::Retry:
                continue;
        }
    }

    return StepResult::Ok;
}

CopyingJob::StepResult CopyingJob::CopyVFSSymlinkToNative(VFSHost &_src_vfs,
                                                          const std::string &_src_path,
                                                          vfs::NativeHost &_dst_host,
                                                          const std::string &_dst_path,
                                                          const RequestNonexistentDst &_new_dst_callback) const
{
    auto &io = routedio::RoutedIO::Default;

    std::string linkpath;
    while( true ) {
        std::expected<std::string, Error> rc = _src_vfs.ReadSymlink(_src_path);
        if( rc ) {
            linkpath = std::move(*rc);
            break;
        }
        switch( m_OnCantAccessSourceItem(rc.error(), _src_path, _src_vfs) ) {
            case CantAccessSourceItemResolution::Skip:
                return StepResult::Skipped;
            case CantAccessSourceItemResolution::Stop:
                return StepResult::Stop;
            case CantAccessSourceItemResolution::Retry:
                continue;
        }
    }

    struct stat dst_stat_buffer;
    if( io.lstat(_dst_path.c_str(), &dst_stat_buffer) == 0 ) {
        VFSStat src_stat_buffer;
        while( true ) {
            const std::expected<VFSStat, Error> exp_stat = _src_vfs.Stat(_src_path, VFSFlags::F_NoFollow);
            if( exp_stat ) {
                src_stat_buffer = *exp_stat;
                break;
            }
            switch( m_OnCantAccessSourceItem(exp_stat.error(), _src_path, _src_vfs) ) {
                case CantAccessSourceItemResolution::Skip:
                    return StepResult::Skipped;
                case CantAccessSourceItemResolution::Stop:
                    return StepResult::Stop;
                case CantAccessSourceItemResolution::Retry:
                    continue;
            }
        }

        // different objects, need to erase destination before calling symlink()
        // need to ask user what to do
        struct stat posix_src_stat_buffer;
        VFSStat::ToSysStat(src_stat_buffer, posix_src_stat_buffer);
        const auto res = m_OnRenameDestinationAlreadyExists(posix_src_stat_buffer, dst_stat_buffer, _dst_path);
        auto new_dst_path = false;
        switch( res ) {
            case RenameDestExistsResolution::Skip:
                return StepResult::Skipped;
            case RenameDestExistsResolution::OverwriteOld:
                if( !copying::EntryIsOlder(dst_stat_buffer, posix_src_stat_buffer) )
                    return StepResult::Skipped;
                [[fallthrough]];
            case RenameDestExistsResolution::Overwrite:
                break;
            case RenameDestExistsResolution::KeepBoth:
                _new_dst_callback();
                new_dst_path = true;
                break;
            default:
                return StepResult::Stop;
        }

        if( !new_dst_path ) {
            if( io.trash(_dst_path.c_str()) != 0 ) {
                while( true ) {
                    const int rc =
                        S_ISDIR(dst_stat_buffer.st_mode) ? io.rmdir(_dst_path.c_str()) : io.unlink(_dst_path.c_str());
                    if( rc == 0 )
                        break;
                    switch( m_OnCantDeleteDestinationFile(Error{Error::POSIX, errno}, _dst_path, _dst_host) ) {
                        case CantDeleteDestinationFileResolution::Skip:
                            return StepResult::Skipped;
                        case CantDeleteDestinationFileResolution::Stop:
                            return StepResult::Stop;
                        case CantDeleteDestinationFileResolution::Retry:
                            continue;
                    }
                }
            }
        }
    }

    while( true ) {
        const auto rc = io.symlink(linkpath.c_str(), _dst_path.c_str());
        if( rc == 0 )
            break;
        switch( m_OnDestinationFileWriteError(Error{Error::POSIX, errno}, _dst_path, _dst_host) ) {
            case DestinationFileWriteErrorResolution::Skip:
                return StepResult::Skipped;
            case DestinationFileWriteErrorResolution::Stop:
                return StepResult::Stop;
            case DestinationFileWriteErrorResolution::Retry:
                continue;
        }
    }

    return StepResult::Ok;
}

CopyingJob::StepResult CopyingJob::CopyVFSSymlinkToVFS(VFSHost &_src_vfs,
                                                       const std::string &_src_path,
                                                       const std::string &_dst_path,
                                                       const RequestNonexistentDst &_new_dst_callback) const
{
    auto &dst_host = *m_DestinationHost;

    std::string linkpath;
    while( true ) {
        std::expected<std::string, Error> rc = _src_vfs.ReadSymlink(_src_path);
        if( rc ) {
            linkpath = std::move(*rc);
            break;
        }
        switch( m_OnCantAccessSourceItem(rc.error(), _src_path, _src_vfs) ) {
            case CantAccessSourceItemResolution::Skip:
                return StepResult::Skipped;
            case CantAccessSourceItemResolution::Stop:
                return StepResult::Stop;
            case CantAccessSourceItemResolution::Retry:
                continue;
        }
    }

    if( const std::expected<VFSStat, Error> dst_stat_buffer = dst_host.Stat(_dst_path, VFSFlags::F_NoFollow) ) {
        VFSStat src_stat_buffer;
        while( true ) {
            const std::expected<VFSStat, Error> exp_stat = _src_vfs.Stat(_src_path, VFSFlags::F_NoFollow);
            if( exp_stat ) {
                src_stat_buffer = *exp_stat;
                break;
            }
            switch( m_OnCantAccessSourceItem(exp_stat.error(), _src_path, _src_vfs) ) {
                case CantAccessSourceItemResolution::Skip:
                    return StepResult::Skipped;
                case CantAccessSourceItemResolution::Stop:
                    return StepResult::Stop;
                case CantAccessSourceItemResolution::Retry:
                    continue;
            }
        }

        // different objects, need to erase destination before calling symlink()
        // need to ask user what to do
        struct stat posix_src_stat_buffer;
        struct stat posix_dst_stat_buffer;
        VFSStat::ToSysStat(src_stat_buffer, posix_src_stat_buffer);
        VFSStat::ToSysStat(*dst_stat_buffer, posix_dst_stat_buffer);
        const auto res = m_OnRenameDestinationAlreadyExists(posix_src_stat_buffer, posix_dst_stat_buffer, _dst_path);
        auto new_path = false;
        switch( res ) {
            case RenameDestExistsResolution::Skip:
                return StepResult::Skipped;
            case RenameDestExistsResolution::OverwriteOld:
                if( !copying::EntryIsOlder(*dst_stat_buffer, src_stat_buffer) )
                    return StepResult::Skipped;
                [[fallthrough]];
            case RenameDestExistsResolution::Overwrite:
                break;
            case RenameDestExistsResolution::KeepBoth:
                _new_dst_callback();
                new_path = true;
                break;
            default:
                return StepResult::Stop;
        }

        if( !new_path ) {
            if( !dst_host.Trash(_dst_path, nullptr) ) {
                while( true ) {
                    const std::expected<void, Error> rc = dst_stat_buffer->mode_bits.dir
                                                              ? dst_host.RemoveDirectory(_dst_path)
                                                              : dst_host.Unlink(_dst_path);
                    if( rc )
                        break;
                    switch( m_OnCantDeleteDestinationFile(rc.error(), _dst_path, dst_host) ) {
                        case CantDeleteDestinationFileResolution::Skip:
                            return StepResult::Skipped;
                        case CantDeleteDestinationFileResolution::Stop:
                            return StepResult::Stop;
                        case CantDeleteDestinationFileResolution::Retry:
                            continue;
                    }
                }
            }
        }
    }

    while( true ) {
        const std::expected<void, Error> rc = dst_host.CreateSymlink(_dst_path, linkpath);
        if( rc )
            break;
        switch( m_OnDestinationFileWriteError(rc.error(), _dst_path, dst_host) ) {
            case DestinationFileWriteErrorResolution::Skip:
                return StepResult::Skipped;
            case DestinationFileWriteErrorResolution::Stop:
                return StepResult::Stop;
            case DestinationFileWriteErrorResolution::Retry:
                continue;
        }
    }

    return StepResult::Ok;
}

} // namespace nc::ops
