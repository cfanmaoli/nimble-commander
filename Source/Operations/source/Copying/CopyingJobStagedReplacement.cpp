// Copyright (C) 2017-2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#include "CopyingJobInternal.h"
#include "NativeFSHelpers.h"
#include <RoutedIO/RoutedIO.h>
#include <cerrno>
#include <fcntl.h>
#include <ranges>
#include <sys/stat.h>
#include <unistd.h>

namespace nc::ops {

void CopyingJob::RecordMovedDestinationParentDir(const std::string &_dst_path)
{
    const std::string_view parent_sv = utility::PathManip::Parent(_dst_path);
    if( parent_sv.empty() )
        m_MovedDestinationParentDirs.emplace_back("/");
    else
        m_MovedDestinationParentDirs.emplace_back(parent_sv);
}

std::expected<void, std::pair<Error, std::string>> CopyingJob::SyncMovedDestinationParentDirs()
{
    if( m_MovedDestinationParentDirs.empty() )
        return {};
    std::ranges::sort(m_MovedDestinationParentDirs);
    const auto [first_dup, end] = std::ranges::unique(m_MovedDestinationParentDirs);
    m_MovedDestinationParentDirs.erase(first_dup, end);

    const auto is_sync_unsupported = [](int _e) noexcept {
        return _e == ENOTSUP || _e == EOPNOTSUPP || _e == EINVAL || _e == ENOTTY || _e == EBADF;
    };

    auto &io = routedio::RoutedIO::Default;
    for( const auto &dir_path : m_MovedDestinationParentDirs ) {
        const int fd = io.open(dir_path.c_str(), O_RDONLY | O_DIRECTORY | O_CLOEXEC);
        if( fd < 0 )
            return std::unexpected(std::pair{Error{Error::POSIX, errno}, dir_path});
        int sync_rc = 0;
        int sync_err = 0;
        if( fcntl(fd, F_FULLFSYNC) != 0 ) {
            sync_err = errno;
            if( is_sync_unsupported(sync_err) ) {
                sync_rc = fsync(fd);
                sync_err = (sync_rc != 0) ? errno : 0;
                if( sync_rc != 0 && is_sync_unsupported(sync_err) ) {
                    // SMB/NFS/FUSE/exFAT mounts may not support directory fsync.
                    sync_rc = 0;
                }
            }
            else {
                sync_rc = -1;
            }
        }
        close(fd);
        if( sync_rc != 0 )
            return std::unexpected(std::pair{Error{Error::POSIX, sync_err}, dir_path});
    }
    return {};
}

std::string CopyingJob::RewriteStagedDestinationPath(std::string _path) const
{
    for( const auto &staged : m_StagedDirectoryReplacements ) {
        if( staged.staged_path.empty() )
            continue;
        if( _path == staged.dst_path )
            return staged.staged_path;
        if( _path.size() > staged.dst_path.size() && _path.starts_with(staged.dst_path) &&
            _path[staged.dst_path.size()] == '/' ) {
            _path.replace(0, staged.dst_path.size(), staged.staged_path);
            return _path;
        }
    }
    return _path;
}

CopyingJob::StagedDirectoryReplacement *CopyingJob::FindStagedReplacementForItem(int _source_index) const noexcept
{
    if( m_StagedDirectoryReplacements.empty() || _source_index < 0 )
        return nullptr;
    int cur = _source_index;
    while( cur >= 0 ) {
        for( auto &staged : m_StagedDirectoryReplacements ) {
            if( !staged.staged_path.empty() && staged.source_index == cur )
                return &staged;
        }
        cur = m_SourceItems.ItemParentIndex(cur);
    }
    return nullptr;
}

bool CopyingJob::IsScanIncomplete(int _source_index) const noexcept
{
    return _source_index >= 0 &&
           std::ranges::find(m_ScanIncompleteItemIndices, _source_index) != m_ScanIncompleteItemIndices.end();
}

bool CopyingJob::CommitStagedDirectoryReplacements()
{
    if( m_StagedDirectoryReplacements.empty() )
        return true;

    const auto rewrite_moved_and_flags = [&](const std::string &_from, const std::string &_to) {
        for( auto &dir : m_MovedDestinationParentDirs ) {
            if( dir == _from )
                dir = _to;
            else if( dir.size() > _from.size() && dir.starts_with(_from) && dir[_from.size()] == '/' )
                dir.replace(0, _from.size(), _to);
        }
        for( auto &fix : m_TargetFlagsFixupEpilogue ) {
            std::string p = fix.path.native();
            if( p == _from )
                fix.path = std::filesystem::path{_to};
            else if( p.size() > _from.size() && p.starts_with(_from) && p[_from.size()] == '/' ) {
                p.replace(0, _from.size(), _to);
                fix.path = std::filesystem::path{std::move(p)};
            }
        }
    };

    const auto drop_moved_and_flags = [&](const std::string &_prefix) {
        const auto under_prefix = [&](const std::string &_p) {
            return _p == _prefix ||
                   (_p.size() > _prefix.size() && _p.starts_with(_prefix) && _p[_prefix.size()] == '/');
        };
        std::erase_if(m_MovedDestinationParentDirs, under_prefix);
        std::erase_if(m_TargetFlagsFixupEpilogue,
                      [&](const FlagsFixup &_fix) { return under_prefix(_fix.path.native()); });
    };

    const auto drop_source_subtree_from_delete = [&](int _root_index) {
        if( _root_index < 0 )
            return;
        std::erase_if(m_SourceItemsToDelete, [&](unsigned _idx) {
            int cur = static_cast<int>(_idx);
            while( cur >= 0 ) {
                if( cur == _root_index )
                    return true;
                cur = m_SourceItems.ItemParentIndex(cur);
            }
            return false;
        });
    };

    const auto report_deferred_items = [&](StagedDirectoryReplacement &_staged, const ItemStatus _status) {
        if( _status == ItemStatus::Processed ) {
            const auto guard = std::lock_guard{m_FirstWrittenPathLock};
            if( !m_FirstWrittenDestinationPath )
                m_FirstWrittenDestinationPath = _staged.dst_path;
        }
        for( const int idx : _staged.deferred_processed_items ) {
            auto &host = m_SourceItems.ItemHost(idx);
            const auto path = m_SourceItems.ComposeFullPath(idx);
            TellItemReport(ItemStateReport{.host = host, .path = std::string_view(path), .status = _status});
        }
        _staged.deferred_processed_items.clear();
    };

    const auto discard_staged = [&](StagedDirectoryReplacement &_staged) {
        drop_moved_and_flags(_staged.staged_path);
        drop_source_subtree_from_delete(_staged.source_index);
        DeleteStagedDirectory(_staged.staged_path);
        _staged.staged_path.clear();
        report_deferred_items(_staged, ItemStatus::Skipped);
    };

    for( auto &staged : m_StagedDirectoryReplacements ) {
        if( staged.staged_path.empty() )
            continue;
        if( BlockIfPaused(); IsStopped() )
            return false;

        if( staged.has_skipped_descendant || IsScanIncomplete(staged.source_index) ) {
            // At least one item inside the replacement folder was skipped during scan or copy:
            // do not replace the original destination file with an incomplete directory.
            discard_staged(staged);
            continue;
        }

        if( m_IsDestinationHostNative ) {
            auto &io = routedio::RoutedIO::Default;
            auto &native_host = dynamic_cast<vfs::NativeHost &>(*m_DestinationHost);

            struct stat dst_stat{};
            const bool dst_exists = io.lstat(staged.dst_path.c_str(), &dst_stat) == 0;
            if( dst_exists && S_ISDIR(dst_stat.st_mode) ) {
                std::ignore =
                    m_OnDestinationFileWriteError(Error{Error::POSIX, EEXIST}, staged.dst_path, *m_DestinationHost);
                return false;
            }

            bool swapped = false;
            if( !dst_exists ) {
                if( io.rename(staged.staged_path.c_str(), staged.dst_path.c_str()) == 0 ) {
                    swapped = true;
                }
                else {
                    std::ignore =
                        m_OnDestinationFileWriteError(Error{Error::POSIX, errno}, staged.dst_path, *m_DestinationHost);
                    return false;
                }
            }
            else if( !io.isrouted() &&
                     ::renamex_np(staged.staged_path.c_str(), staged.dst_path.c_str(), RENAME_SWAP) == 0 ) {
                // Atomically swapped: staged.staged_path now holds the old non-directory file.
                std::ignore = io.unlink(staged.staged_path.c_str());
                swapped = true;
            }

            if( !swapped ) {
                std::string backup_path;
                bool has_backup = false;
                bool skip_this = false;
                while( true ) {
                    backup_path = copying::MakeSiblingStagingPath(staged.dst_path);
                    if( io.rename(staged.dst_path.c_str(), backup_path.c_str()) == 0 ) {
                        has_backup = true;
                        break;
                    }
                    const int err = errno;
                    if( err == ENOENT )
                        break;
                    if( err == EEXIST )
                        continue;
                    const Error error{Error::POSIX, err};
                    if( IsNativeLockedItemNoFollow(error, staged.dst_path) ) {
                        switch( m_OnCantDeleteLockedItem(error, staged.dst_path, native_host) ) {
                            case LockedItemResolution::Unlock:
                                if( const auto step = UnlockNativeItemNoFollow(staged.dst_path, native_host);
                                    step == StepResult::Ok )
                                    continue;
                                else if( step == StepResult::Skipped ) {
                                    skip_this = true;
                                    break;
                                }
                                else {
                                    return false;
                                }
                            case LockedItemResolution::Retry:
                                continue;
                            case LockedItemResolution::Skip:
                                skip_this = true;
                                break;
                            case LockedItemResolution::Stop:
                                return false;
                        }
                        if( skip_this )
                            break;
                    }
                    switch( m_OnCantDeleteDestinationFile(error, staged.dst_path, native_host) ) {
                        case CantDeleteDestinationFileResolution::Skip:
                            skip_this = true;
                            break;
                        case CantDeleteDestinationFileResolution::Stop:
                            return false;
                        case CantDeleteDestinationFileResolution::Retry:
                            continue;
                    }
                    if( skip_this )
                        break;
                }
                if( skip_this ) {
                    discard_staged(staged);
                    continue;
                }

                if( io.rename(staged.staged_path.c_str(), staged.dst_path.c_str()) != 0 ) {
                    const int err = errno;
                    bool restored = false;
                    int restore_err = 0;
                    if( has_backup ) {
                        restored = io.rename(backup_path.c_str(), staged.dst_path.c_str()) == 0;
                        if( !restored )
                            restore_err = errno;
                    }
                    std::ignore =
                        m_OnDestinationFileWriteError(Error{Error::POSIX, err}, staged.dst_path, *m_DestinationHost);
                    if( has_backup && !restored ) {
                        // Keep backup_path intact and report its exact path so the user can recover the original file.
                        std::ignore = m_OnDestinationFileWriteError(
                            Error{Error::POSIX, restore_err}, backup_path, *m_DestinationHost);
                    }
                    return false;
                }
                if( has_backup )
                    std::ignore = io.unlink(backup_path.c_str());
            }

            rewrite_moved_and_flags(staged.staged_path, staged.dst_path);
            if( !m_Options.docopy )
                RecordMovedDestinationParentDir(staged.dst_path);
            staged.staged_path.clear();
            report_deferred_items(staged, ItemStatus::Processed);
        }
        else {
            std::string backup_path;
            bool has_backup = false;
            bool skip_this = false;
            while( true ) {
                backup_path = copying::MakeSiblingStagingPath(staged.dst_path);
                const std::expected<void, Error> rc = m_DestinationHost->Rename(staged.dst_path, backup_path);
                if( rc ) {
                    has_backup = true;
                    break;
                }
                if( rc.error() == Error{Error::POSIX, ENOENT} )
                    break;
                if( rc.error() == Error{Error::POSIX, EEXIST} )
                    continue;
                switch( m_OnCantDeleteDestinationFile(rc.error(), staged.dst_path, *m_DestinationHost) ) {
                    case CantDeleteDestinationFileResolution::Skip:
                        skip_this = true;
                        break;
                    case CantDeleteDestinationFileResolution::Stop:
                        return false;
                    case CantDeleteDestinationFileResolution::Retry:
                        continue;
                }
                if( skip_this )
                    break;
            }
            if( skip_this ) {
                discard_staged(staged);
                continue;
            }

            if( const std::expected<void, Error> rc = m_DestinationHost->Rename(staged.staged_path, staged.dst_path);
                !rc ) {
                std::optional<Error> restore_err;
                if( has_backup ) {
                    if( const std::expected<void, Error> restore_rc =
                            m_DestinationHost->Rename(backup_path, staged.dst_path);
                        !restore_rc ) {
                        restore_err = restore_rc.error();
                    }
                }
                std::ignore = m_OnDestinationFileWriteError(rc.error(), staged.dst_path, *m_DestinationHost);
                if( restore_err ) {
                    // Keep backup_path intact and report its exact path so the user can recover the original file.
                    std::ignore = m_OnDestinationFileWriteError(*restore_err, backup_path, *m_DestinationHost);
                }
                return false;
            }
            if( has_backup )
                std::ignore = m_DestinationHost->Unlink(backup_path);
            staged.staged_path.clear();
            report_deferred_items(staged, ItemStatus::Processed);
        }
    }
    return true;
}

void CopyingJob::DeleteStagedDirectory(const std::string &_staged_path) const
{
    if( _staged_path.empty() )
        return;
    // Restore write permission on any read-only directories inside the staged tree so cleanup succeeds
    // even if ApplyDirectoryMetadataFixups() already ran before verification or commit failed.
    if( m_IsDestinationHostNative ) {
        auto &io = routedio::RoutedIO::Default;
        for( const auto &fix : m_TargetDirMetadataFixupEpilogue ) {
            if( !fix.has_mode )
                continue;
            const std::string p = fix.path.native();
            if( p == _staged_path ||
                (p.size() > _staged_path.size() && p.starts_with(_staged_path) && p[_staged_path.size()] == '/') ) {
                std::ignore = io.lchmod(p.c_str(), copying::g_NewDirectoryMode);
            }
        }
    }
    std::ignore = vfs::easy::VFSEasyDelete(_staged_path.c_str(), m_DestinationHost);
}

void CopyingJob::CleanupStagedDirectoryReplacements()
{
    for( auto &staged : m_StagedDirectoryReplacements ) {
        if( staged.staged_path.empty() )
            continue;
        DeleteStagedDirectory(staged.staged_path);
        staged.staged_path.clear();
    }
}

void CopyingJob::ApplyFlagsFixups()
{
    if( !m_IsDestinationHostNative || m_TargetFlagsFixupEpilogue.empty() )
        return;
    auto &io = routedio::RoutedIO::Default;
    for( const auto &i : std::ranges::reverse_view(m_TargetFlagsFixupEpilogue) ) {
        if( io.isrouted() )
            std::ignore = io.lchflags(i.path.c_str(), i.flags);
        else
            std::ignore = ::lchflags(i.path.c_str(), i.flags);
    }
}

void CopyingJob::ApplyDirectoryMetadataFixups()
{
    if( m_TargetDirMetadataFixupEpilogue.empty() )
        return;

    // Single reverse (child-before-parent) pass opening each directory ONCE with
    // O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC. Ownership was already applied during
    // directory creation so fchmod preserves S_ISUID/S_ISGID, and timestamps are applied after
    // fchmod so ctime is not clobbered. UF_IMMUTABLE flags remain deferred to ApplyFlagsFixups().
    if( m_IsDestinationHostNative ) {
        auto &io = routedio::RoutedIO::Default;
        for( const auto &i : std::ranges::reverse_view(m_TargetDirMetadataFixupEpilogue) ) {
            if( const int fd = io.open(i.path.c_str(), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC); fd >= 0 ) {
                const auto close_fd = at_scope_end([fd] { close(fd); });
                if( i.has_mode ) {
                    if( fchmod(fd, i.mode) != 0 && io.isrouted() )
                        std::ignore = io.lchmod(i.path.c_str(), i.mode);
                }
                if( i.has_times ) {
                    struct stat st{};
                    st.st_atimespec = i.atime;
                    st.st_mtimespec = i.mtime;
                    st.st_ctimespec = i.ctime;
                    st.st_birthtimespec = i.btime;
                    copying::AdjustFileTimesForNativeFD(fd, st);
                }
            }
            else if( i.has_mode && io.isrouted() ) {
                std::ignore = io.lchmod(i.path.c_str(), i.mode);
            }
        }
    }
    else {
        for( const auto &i : std::ranges::reverse_view(m_TargetDirMetadataFixupEpilogue) ) {
            if( i.has_mode ) {
                // TODO: currently silently ignoring the result of chmod, that's wrong
                // NOLINTBEGIN(bugprone-unused-return-value)
                m_DestinationHost->SetPermissions(i.path.c_str(), i.mode);
                // NOLINTEND(bugprone-unused-return-value)
            }
        }
    }
}

bool CopyingJob::IsNativeLockedItemNoFollow(const Error &_error, const std::string &_path)
{
    if( _error != Error{Error::POSIX, EPERM} )
        return false;

    struct stat item_stat;
    auto &io = routedio::RoutedIO::Default;
    if( io.lstat(_path.c_str(), &item_stat) != 0 )
        return false;

    return item_stat.st_flags & UF_IMMUTABLE;
}

CopyingJob::StepResult CopyingJob::UnlockNativeItemNoFollow(const std::string &_path,
                                                            vfs::NativeHost &_native_host) const
{
    const auto unlock = [&]() -> std::expected<void, Error> {
        const std::expected<VFSStat, Error> st = _native_host.Stat(_path, VFSFlags::F_NoFollow);
        if( !st )
            return std::unexpected(st.error());
        const uint32_t flags = (st->flags & ~UF_IMMUTABLE);
        return _native_host.SetFlags(_path, flags, VFSFlags::F_NoFollow);
    };
    while( true ) {
        const std::expected<void, Error> unlock_rc = unlock();
        if( unlock_rc )
            return StepResult::Ok;
        switch( m_OnUnlockError(unlock_rc.error(), _path, _native_host) ) {
            case UnlockErrorResolution::Retry:
                continue;
            case UnlockErrorResolution::Skip:
                return StepResult::Skipped;
            case UnlockErrorResolution::Stop:
                return StepResult::Stop;
        }
    }
}

CopyingJob::StepResult
CopyingJob::OnCantOpenDestinationFile(const Error &_error, const std::string &_path, VFSHost &_vfs)
{
    if( _vfs.IsNativeFS() && IsNativeLockedItemNoFollow(_error, _path) ) {
        switch( m_OnCantOpenLockedItem(_error, _path, _vfs) ) {
            case LockedItemResolution::Unlock: {
                const auto step_result = UnlockNativeItemNoFollow(_path, dynamic_cast<VFSNativeHost &>(_vfs));
                if( step_result == StepResult::Ok )
                    return StepResult::Ok;
                else
                    return step_result;
            }
            case LockedItemResolution::Retry:
                return StepResult::Ok;
            case LockedItemResolution::Skip:
                return StepResult::Skipped;
            case LockedItemResolution::Stop:
                return StepResult::Stop;
        }
    }
    else {
        switch( m_OnCantOpenDestinationFile(_error, _path, _vfs) ) {
            case CantOpenDestinationFileResolution::Skip:
                return StepResult::Skipped;
            case CantOpenDestinationFileResolution::Stop:
                return StepResult::Stop;
            case CantOpenDestinationFileResolution::Retry:
                return StepResult::Ok;
        }
    }
}

} // namespace nc::ops
