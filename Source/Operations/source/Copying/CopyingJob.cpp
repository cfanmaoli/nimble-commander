// Copyright (C) 2017-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "CopyingJob.h"
#include "CopyingJobInternal.h"
#include "../NativeBulkScan.h"
#include "../Statistics.h"
#include "Helpers.h"
#include "NativeFSHelpers.h"
#include <Base/Hash.h>
#include <Base/algo.h>
#include <Base/StackAllocator.h>
#include <RoutedIO/RoutedIO.h>
#include <Utility/PathManip.h>
#include <Utility/StringExtras.h>
#include <VFS/ArcLA.h>
#include <VFS/Native.h>
#include <VFS/VFSEasyOps.h>
#include <algorithm>
#include <atomic>
#include <cstdio>
#include <cstdlib>
#include <fmt/format.h>
#include <iostream>
#include <ranges>
#include <sys/acl.h>
#include <sys/mount.h>
#include <sys/param.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/xattr.h>
#include <sys/clonefile.h>
#include <fcntl.h>
#include <unistd.h>

namespace nc::ops {

CopyingJob::CopyingJob(std::vector<VFSListingItem> _source_items,
                       const std::string &_dest_path,
                       const VFSHostPtr &_dest_host,
                       CopyingOptions _opts)
    : m_VFSListingItems(std::move(_source_items)), m_DestinationHost(_dest_host),
      m_IsDestinationHostNative(_dest_host->IsNativeFS()), m_InitialDestinationPath(_dest_path),
      m_NativeFSManager(_dest_host->IsNativeFS() ? &dynamic_cast<VFSNativeHost *>(_dest_host.get())->NativeFSManager()
                                                 : nullptr)
{
    if( m_InitialDestinationPath.empty() || m_InitialDestinationPath.front() != '/' ) {
        const auto msg = "CopyingJob::CopyingJob(): destination path should be an absolute path";
        throw std::invalid_argument(msg);
    }
    m_Options = _opts;
    m_IsSingleInitialItemProcessing = m_VFSListingItems.size() == 1;
    arc4random_buf(&m_ChecksumSeed, sizeof(m_ChecksumSeed));

    if( m_VFSListingItems.empty() )
        std::cerr << "CopyingJob(..) was called with an empty entries list!" << '\n';

    Statistics().SetPreferredSource(Statistics::SourceType::Bytes);
}

CopyingJob::~CopyingJob() = default;

bool CopyingJob::IsSingleInitialItemProcessing() const noexcept
{
    return m_IsSingleInitialItemProcessing;
}

bool CopyingJob::IsSingleScannedItemProcessing() const noexcept
{
    return m_IsSingleScannedItemProcessing;
}

enum CopyingJob::Stage CopyingJob::Stage() const noexcept
{
    return m_Stage;
}

void CopyingJob::SetPreflight(std::function<bool(const VFSCancelChecker &)> _preflight)
{
    m_Preflight = std::move(_preflight);
}

void CopyingJob::Perform()
{
    SetStage(Stage::Preparing);

    if( m_Preflight && (!m_Preflight([this] { return IsStopped(); }) || IsStopped()) ) {
        Stop();
        return;
    }

    bool need_to_build = false;
    const auto composition_type = AnalyzeInitialDestination(m_DestinationPath, need_to_build);
    if( need_to_build ) {
        if( BuildDestinationDirectory() != StepResult::Ok ) {
            Stop();
            return;
        }
    }
    m_PathCompositionType = composition_type;

    if( m_NativeFSManager ) {
        // APFS Volume Groups (e.g. "/" and "/System/Volumes/Data" on macOS 10.15+) share a
        // logical st_dev across distinct mounts. Never key m_VolumeInfoCache by a colliding dev_t.
        m_AmbiguousDevIds.clear();
        const auto volumes = m_NativeFSManager->Volumes();
        std::vector<dev_t> seen_devs;
        seen_devs.reserve(volumes.size());
        for( const auto &vol : volumes ) {
            if( !vol || vol->basic.dev_id == 0 )
                continue;
            if( std::ranges::find(seen_devs, vol->basic.dev_id) != seen_devs.end() ) {
                if( std::ranges::find(m_AmbiguousDevIds, vol->basic.dev_id) == m_AmbiguousDevIds.end() )
                    m_AmbiguousDevIds.push_back(vol->basic.dev_id);
            }
            else {
                seen_devs.push_back(vol->basic.dev_id);
            }
        }
    }

    if( m_IsDestinationHostNative ) {
        const auto fs_info = copying::FindFirstFSInfoUpToRoot(*m_NativeFSManager, m_DestinationPath);
        if( !fs_info ) {
            Stop(); // we're totally broken. can't go on
            return;
        }
        m_DestinationNativeFSInfo = fs_info;
        if( IsCacheableDevId(fs_info->basic.dev_id) )
            m_VolumeInfoCache.emplace_back(fs_info->basic.dev_id, fs_info);
    }

    auto [scan_result, source_db] = ScanSourceItems();
    if( scan_result != StepResult::Ok ) {
        Stop();
        return;
    }
    m_SourceItems = std::move(source_db);
    m_IsSingleScannedItemProcessing = m_SourceItems.ItemsAmount() == 1;

    ProcessItems();

    if( BlockIfPaused(); IsStopped() )
        return;

    SetStage(Stage::Default);
}

void CopyingJob::ProcessItems()
{
    SetStage(Stage::Process);

    Statistics().CommitEstimated(Statistics::SourceType::Bytes, m_SourceItems.TotalRegBytes());

    VFSHost::WriteBatchGuard dst_batch(m_DestinationHost);
    const auto cleanup_staged_dirs = at_scope_end([this] { CleanupStagedDirectoryReplacements(); });

    enum class SubtreeState : uint8_t {
        Normal = 0,
        Skipped = 1,
        Moved = 2
    };
    const int items_amount = m_SourceItems.ItemsAmount();
    std::vector<SubtreeState> subtree_state(static_cast<size_t>(std::max(items_amount, 0)), SubtreeState::Normal);

    // For archive extraction (not same-host move), process directories first in original scan order
    // (preserving parent-before-child subtree_state and reverse deletion), then non-dirs stably
    // sorted by (host, ItemUID) so libarchive reads sequentially instead of O(N^2) re-scanning.
    std::vector<int> execution_order;
    execution_order.reserve(static_cast<size_t>(std::max(items_amount, 0)));
    bool has_archive_extraction = false;
    for( int index = 0; index < items_amount; ++index ) {
        auto &src_host = m_SourceItems.ItemHost(index);
        if( (m_Options.docopy || &src_host != m_DestinationHost.get()) &&
            dynamic_cast<vfs::ArchiveHost *>(&src_host) != nullptr ) {
            has_archive_extraction = true;
            break;
        }
    }
    if( has_archive_extraction ) {
        struct NonDirEntry {
            int index = 0;
            uintptr_t host_ptr = 0;
            uint32_t uid = 0;
        };
        std::vector<NonDirEntry> non_dirs;
        non_dirs.reserve(static_cast<size_t>(std::max(items_amount, 0)));
        for( int index = 0; index < items_amount; ++index ) {
            if( S_ISDIR(m_SourceItems.ItemMode(index)) ) {
                execution_order.push_back(index);
            }
            else {
                auto &src_host = m_SourceItems.ItemHost(index);
                uint32_t uid = 0;
                if( auto *const arc_host = dynamic_cast<vfs::ArchiveHost *>(&src_host) ) {
                    const std::string path = m_SourceItems.ComposeFullPath(index);
                    uid = arc_host->ItemUID(path.c_str());
                }
                non_dirs.push_back(
                    NonDirEntry{.index = index, .host_ptr = reinterpret_cast<uintptr_t>(&src_host), .uid = uid});
            }
        }
        std::ranges::stable_sort(non_dirs, [](const NonDirEntry &_a, const NonDirEntry &_b) {
            if( _a.host_ptr != _b.host_ptr )
                return _a.host_ptr < _b.host_ptr;
            return _a.uid < _b.uid;
        });
        for( const auto &entry : non_dirs )
            execution_order.push_back(entry.index);
    }
    else {
        for( int index = 0; index < items_amount; ++index )
            execution_order.push_back(index);
    }

    for( const int index : execution_order ) {
        const int parent_index = m_SourceItems.ItemParentIndex(index);
        if( parent_index >= 0 && subtree_state[static_cast<size_t>(parent_index)] != SubtreeState::Normal ) {
            const SubtreeState inherited = subtree_state[static_cast<size_t>(parent_index)];
            subtree_state[static_cast<size_t>(index)] = inherited;
            if( S_ISREG(m_SourceItems.ItemMode(index)) ) {
                if( inherited == SubtreeState::Moved )
                    Statistics().CommitProcessed(Statistics::SourceType::Bytes, m_SourceItems.ItemSize(index));
                else
                    Statistics().CommitSkipped(Statistics::SourceType::Bytes, m_SourceItems.ItemSize(index));
            }
            auto &source_host = m_SourceItems.ItemHost(index);
            const auto source_path = m_SourceItems.ComposeFullPath(index);
            TellItemReport(ItemStateReport{.host = source_host,
                                           .path = std::string_view(source_path),
                                           .status = inherited == SubtreeState::Moved ? ItemStatus::Processed
                                                                                      : ItemStatus::Skipped});
            continue;
        }

        bool subtree_moved = false;
        const auto step_result = ProcessItemNo(index, subtree_moved);

        if( step_result == StepResult::Skipped ) {
            subtree_state[static_cast<size_t>(index)] = SubtreeState::Skipped;
            if( !m_StagedDirectoryReplacements.empty() ) {
                int ancestor = m_SourceItems.ItemParentIndex(index);
                while( ancestor >= 0 ) {
                    for( auto &staged : m_StagedDirectoryReplacements ) {
                        if( staged.source_index == ancestor )
                            staged.has_skipped_descendant = true;
                    }
                    ancestor = m_SourceItems.ItemParentIndex(ancestor);
                }
            }
        }
        else if( subtree_moved )
            subtree_state[static_cast<size_t>(index)] = SubtreeState::Moved;

        // check current item result
        if( step_result == StepResult::Stop ) {
            Stop();
            return;
        }
        if( BlockIfPaused(); IsStopped() )
            return;
    }

    // Apply permissions and timestamps fixups in a single reverse pass over directories
    ApplyDirectoryMetadataFixups();
    if( BlockIfPaused(); IsStopped() )
        return;

    // Commit batched destination mutations (e.g. archive rebuild) BEFORE checksum verification and
    // source cleanup so a failed move never deletes source files.
    if( const auto commit_rc = dst_batch.Commit([this] { return IsStopped(); }); !commit_rc ) {
        if( !IsStopped() )
            std::ignore = m_OnDestinationFileWriteError(commit_rc.error(), m_DestinationPath, *m_DestinationHost);
        Stop();
        return;
    }

    bool all_matched = true;
    if( !m_Checksums.empty() ) {
        SetStage(Stage::Verify);
        for( const auto &item : m_Checksums ) {
            bool matched = false;
            const auto step_result = VerifyCopiedFile(item, matched);
            if( step_result != StepResult::Ok || !matched ) {
                m_OnFileVerificationFailed(item.destination_path, *m_DestinationHost);
                all_matched = false;
            }
        }
    }

    if( BlockIfPaused(); IsStopped() )
        return;

    if( !all_matched ) {
        // A verification mismatch must not be reported as a successful move/copy.
        Stop();
        return;
    }

    if( !CommitStagedDirectoryReplacements() ) {
        Stop();
        return;
    }

    // Re-apply immutable directory flags only after permissions, timestamps, and staged installs are finalized
    ApplyFlagsFixups();
    if( BlockIfPaused(); IsStopped() )
        return;

    if( !m_Options.docopy && m_IsDestinationHostNative && !m_SourceItemsToDelete.empty() ) {
        if( const auto sync_rc = SyncMovedDestinationParentDirs(); !sync_rc ) {
            if( !IsStopped() )
                std::ignore =
                    m_OnDestinationFileWriteError(sync_rc.error().first, sync_rc.error().second, *m_DestinationHost);
            Stop();
            return;
        }
    }

    // be sure to all it only if ALL previous steps wre OK.
    SetStage(Stage::Cleaning);
    ClearSourceItems();
}

CopyingJob::StepResult CopyingJob::ProcessItemNo(int _item_number, bool &_subtree_moved)
{
    _subtree_moved = false;
    m_CurrentlyProcessingSourceItemIndex = _item_number;
    const auto source_mode = m_SourceItems.ItemMode(_item_number);
    auto &source_host = m_SourceItems.ItemHost(_item_number);
    const auto source_size = m_SourceItems.ItemSize(_item_number);
    auto destination_path = ComposeDestinationNameForItem(_item_number);
    auto source_path = m_SourceItems.ComposeFullPath(_item_number);
    const auto nonexistent_dst_req_handler = RequestNonexistentDst([&] {
        auto new_path =
            copying::FindNonExistingItemPath(destination_path, *m_DestinationHost, [&] { return IsStopped(); });
        if( !new_path.empty() )
            destination_path = std::move(new_path);
    });
    const auto is_same_native_volume = [&]() {
        assert(m_NativeFSManager);
        const auto src_fsinfo = VolumeInfoForDevPath(m_SourceItems.ItemDev(_item_number), source_path);
        return utility::NativeFSManager::SameVolume(src_fsinfo, m_DestinationNativeFSInfo);
    };

    StepResult step_result = StepResult::Stop;

    if( S_ISREG(source_mode) ) {
        /////////////////////////////////////////////////////////////////////////////////////////////////
        // Regular files
        /////////////////////////////////////////////////////////////////////////////////////////////////
        const bool should_verify = m_Options.verification == ChecksumVerification::Always ||
                                   (!m_Options.docopy && m_Options.verification >= ChecksumVerification::WhenMoves);
        std::optional<base::Hash> hash;
        bool copied = false;

        const auto hash_feedback = [&](const void *_data, unsigned _sz) {
            if( !hash )
                hash.emplace(base::Hash::XXH3_128, m_ChecksumSeed);
            hash->Feed(_data, _sz);
        };

        std::function<void(const void *_data, unsigned _sz)> data_feedback = nullptr;
        if( should_verify )
            data_feedback = hash_feedback;

        if( source_host.IsNativeFS() && m_IsDestinationHostNative ) { // native -> native ///////////////////////
            // native fs processing
            if( m_Options.docopy ) { // copy
                copied = true;
                step_result = CopyNativeFileToNativeFile(dynamic_cast<vfs::NativeHost &>(source_host),
                                                         source_path,
                                                         destination_path,
                                                         data_feedback,
                                                         nonexistent_dst_req_handler);
            }
            else {
                if( is_same_native_volume() ) { // rename
                    step_result = RenameNativeFile(dynamic_cast<vfs::NativeHost &>(source_host),
                                                   source_path,
                                                   destination_path,
                                                   nonexistent_dst_req_handler);
                    if( step_result == StepResult::Ok )
                        Statistics().CommitProcessed(Statistics::SourceType::Bytes, source_size);
                }
                else { // move
                    copied = true;
                    step_result = CopyNativeFileToNativeFile(dynamic_cast<vfs::NativeHost &>(source_host),
                                                             source_path,
                                                             destination_path,
                                                             data_feedback,
                                                             nonexistent_dst_req_handler);
                    if( step_result == StepResult::Ok ) {
                        RecordMovedDestinationParentDir(destination_path);
                        m_SourceItemsToDelete.emplace_back(_item_number); // mark source file for deletion
                    }
                }
            }
        }
        else if( m_IsDestinationHostNative ) { // vfs -> native
                                               // ///////////////////////////////////////////////
            copied = true;
            step_result = CopyVFSFileToNativeFile(source_host,
                                                  source_path,
                                                  dynamic_cast<vfs::NativeHost &>(*m_DestinationHost),
                                                  destination_path,
                                                  data_feedback,
                                                  nonexistent_dst_req_handler);
            if( !m_Options.docopy ) { // move
                if( step_result == StepResult::Ok ) {
                    RecordMovedDestinationParentDir(destination_path);
                    m_SourceItemsToDelete.emplace_back(_item_number); // mark source file for deletion
                }
            }
        }
        else {                       // vfs -> vfs
                                     // /////////////////////////////////////////////////////////////////////////////
            if( m_Options.docopy ) { // copy
                copied = true;
                step_result = CopyVFSFileToVFSFile(
                    source_host, source_path, destination_path, data_feedback, nonexistent_dst_req_handler);
            }
            else {                                              // move
                if( &source_host == m_DestinationHost.get() ) { // rename
                    // moving on the same host - lets do rename
                    step_result =
                        RenameVFSFile(source_host, source_path, destination_path, nonexistent_dst_req_handler);
                    if( step_result == StepResult::Ok )
                        Statistics().CommitProcessed(Statistics::SourceType::Bytes, source_size);
                }
                else { // move
                    copied = true;
                    step_result = CopyVFSFileToVFSFile(
                        source_host, source_path, destination_path, data_feedback, nonexistent_dst_req_handler);
                    if( step_result == StepResult::Ok )
                        m_SourceItemsToDelete.emplace_back(_item_number); // mark source file for deletion
                }
            }
        }

        // Only verify files that were actually copied cleanly. Skipped/failed items must not enter
        // m_Checksums, and empty files only produce an empty checksum expectation when a copy
        // succeeded (a non-empty APFS clone skips data_feedback and keeps its existing behavior).
        if( step_result == StepResult::Ok ) {
            if( !hash && should_verify && copied && source_size == 0 )
                hash.emplace(base::Hash::XXH3_128, m_ChecksumSeed);
            if( hash )
                m_Checksums.emplace_back(_item_number, destination_path, hash->Final());
        }
    }
    else if( S_ISDIR(source_mode) ) {
        const auto [dir_result, aftermath] =
            ProcessDirectoryItem(source_host, source_path, _item_number, destination_path, nonexistent_dst_req_handler);
        step_result = dir_result;
        _subtree_moved = (step_result == StepResult::Ok && aftermath == SourceItemAftermath::Moved);
    }
    else if( S_ISLNK(source_mode) )
        step_result = ProcessSymlinkItem(source_host, source_path, destination_path, nonexistent_dst_req_handler);

    if( step_result == StepResult::Ok ) {
        if( auto *const staged = FindStagedReplacementForItem(_item_number) ) {
            // Defer reporting success (and first-written path) until the staged folder is actually installed.
            staged->deferred_processed_items.push_back(_item_number);
            return step_result;
        }
        const auto guard = std::lock_guard{m_FirstWrittenPathLock};
        if( !m_FirstWrittenDestinationPath )
            m_FirstWrittenDestinationPath = destination_path;
    }

    if( step_result == StepResult::Ok || step_result == StepResult::Skipped ) {
        const ItemStatus status = step_result == StepResult::Ok ? ItemStatus::Processed : ItemStatus::Skipped;
        const ItemStateReport report{.host = source_host, .path = std::string_view(source_path), .status = status};
        TellItemReport(report);
    }

    return step_result;
}

std::optional<std::string> CopyingJob::FirstWrittenDestinationPath() const
{
    const auto guard = std::lock_guard{m_FirstWrittenPathLock};
    return m_FirstWrittenDestinationPath;
}

std::pair<CopyingJob::StepResult, CopyingJob::SourceItemAftermath>
CopyingJob::ProcessDirectoryItem(VFSHost &_source_host,
                                 const std::string &_source_path,
                                 int _source_index,
                                 const std::string &_destination_path,
                                 const RequestNonexistentDst &_new_dst_callback)
{
    auto result = StepResult::Stop;
    auto aftermath = SourceItemAftermath::NoChanges;
    if( _source_host.IsNativeFS() && m_IsDestinationHostNative ) { // native -> native
        if( m_Options.docopy ) {                                   // copy
            result = CopyNativeDirectoryToNativeDirectory(
                dynamic_cast<vfs::NativeHost &>(*m_DestinationHost), _source_path, _destination_path);
        }
        else { // move
            const auto src_fs_info = VolumeInfoForDevPath(m_SourceItems.ItemDev(_source_index), _source_path);
            const auto same_volume = utility::NativeFSManager::SameVolume(src_fs_info, m_DestinationNativeFSInfo);
            if( same_volume ) { // rename
                const auto rename_result = RenameNativeDirectory(dynamic_cast<vfs::NativeHost &>(*m_DestinationHost),
                                                                 _source_path,
                                                                 _destination_path,
                                                                 _new_dst_callback);
                result = rename_result.first;
                aftermath = rename_result.second;
                if( result == StepResult::Ok && aftermath == SourceItemAftermath::NeedsToBeDeleted ) {
                    // in some complicated case rename can fall back into "copy + delete source"
                    m_SourceItemsToDelete.emplace_back(_source_index);
                }
            }
            else { // move
                result = CopyNativeDirectoryToNativeDirectory(
                    dynamic_cast<vfs::NativeHost &>(*m_DestinationHost), _source_path, _destination_path);
                if( result == StepResult::Ok ) {
                    RecordMovedDestinationParentDir(_destination_path);
                    m_SourceItemsToDelete.emplace_back(_source_index);
                    aftermath = SourceItemAftermath::NeedsToBeDeleted;
                }
            }
        }
    }
    else if( m_IsDestinationHostNative ) { // vfs -> native
        result = CopyVFSDirectoryToNativeDirectory(
            _source_host, _source_path, dynamic_cast<vfs::NativeHost &>(*m_DestinationHost), _destination_path);
        if( !m_Options.docopy && result == StepResult::Ok ) {
            RecordMovedDestinationParentDir(_destination_path);
            m_SourceItemsToDelete.emplace_back(_source_index);
            aftermath = SourceItemAftermath::NeedsToBeDeleted;
        }
    }
    else {                       // vfs -> vfs
        if( m_Options.docopy ) { // copy
            result = CopyVFSDirectoryToVFSDirectory(_source_host, _source_path, _destination_path);
        }
        else {                                                              // move
            const auto same_vfs = &_source_host == m_DestinationHost.get(); // bad comparison!
            if( same_vfs ) {                                                // moving on the same host - lets do rename
                const auto rename_result =
                    RenameVFSDirectory(_source_host, _source_path, _destination_path, _new_dst_callback);
                result = rename_result.first;
                aftermath = rename_result.second;
                if( result == StepResult::Ok && aftermath == SourceItemAftermath::NeedsToBeDeleted ) {
                    // in some complicated case rename can fall back into "copy + delete source"
                    m_SourceItemsToDelete.emplace_back(_source_index);
                }
            }
            else {
                result = CopyVFSDirectoryToVFSDirectory(_source_host, _source_path, _destination_path);
                if( !m_Options.docopy && result == StepResult::Ok ) {
                    // mark source file for deletion
                    m_SourceItemsToDelete.emplace_back(_source_index);
                    aftermath = SourceItemAftermath::NeedsToBeDeleted;
                }
            }
        }
    }
    return {result, aftermath};
}

std::string CopyingJob::ComposeDestinationNameForItemInDB(int _src_item_index, const copying::SourceItems &_db) const
{
    const auto relative_src_path = _db.ComposeRelativePath(_src_item_index);
    if( m_PathCompositionType == PathCompositionType::PathPreffix ) {
        // PathPreffix, path = dest_path + source_rel_path
        return m_DestinationPath + relative_src_path;
    }
    else {
        // FixedPath, path = dest_path + [source_rel_path without heading]
        // for top level we need to just leave path without changes: skip top level's entry name.
        // for nested entries we need to cut the first part of a path.
        auto result = m_DestinationPath;
        if( const auto slash = relative_src_path.find('/'); slash != std::string::npos )
            result.append(relative_src_path, slash);
        return result;
    }
}

std::string CopyingJob::ComposeDestinationNameForItem(int _src_item_index) const
{
    return RewriteStagedDestinationPath(ComposeDestinationNameForItemInDB(_src_item_index, m_SourceItems));
}

CopyingJob::PathCompositionType CopyingJob::AnalyzeInitialDestination(std::string &_result_destination,
                                                                      bool &_need_to_build)
{
    if( const std::expected<VFSStat, Error> st = m_DestinationHost->Stat(m_InitialDestinationPath, 0) ) {
        // destination entry already exist
        m_IsSingleDirectoryCaseRenaming = copying::IsSingleDirectoryCaseRenaming(
            m_Options, m_VFSListingItems, *m_DestinationHost, m_InitialDestinationPath, *st);
        if( S_ISDIR(st->mode) && !m_IsSingleDirectoryCaseRenaming ) {
            _result_destination = EnsureTrailingSlash(m_InitialDestinationPath);
            return PathCompositionType::PathPreffix;
        }
        else {
            // special exception for renaming a single directory on native case-insensitive fs
            _result_destination = m_InitialDestinationPath;
            return PathCompositionType::FixedPath; // if we have more than one item - it will cause
                                                   // "item already exist" on a second one
        }
    }
    else {
        // TODO: check single-item mode here?
        // destination entry is non-existent
        _need_to_build = true;
        if( m_InitialDestinationPath.back() == '/' || m_VFSListingItems.size() > 1 ) {
            // user want to copy/rename/move file(s) to some directory, like "/bin/Abra/Carabra/"
            // OR user want to copy/rename/move file(s) to some directory, like "/bin/Abra/Carabra"
            //   and have MANY items to copy/rename/move
            _result_destination = EnsureTrailingSlash(m_InitialDestinationPath);
            return PathCompositionType::PathPreffix;
        }
        else {
            // user want to copy/rename/move file/dir to some filename, like "/bin/abra"
            _result_destination = m_InitialDestinationPath;
            return PathCompositionType::FixedPath;
        }
    }
}

std::tuple<CopyingJob::StepResult, copying::SourceItems> CopyingJob::ScanSourceItems()
{
    copying::SourceItems db;
    m_ScanIncompleteItemIndices.clear();
    const auto mark_incomplete = [&](int _dir_index) {
        int cur = _dir_index;
        while( cur >= 0 ) {
            m_ScanIncompleteItemIndices.push_back(cur);
            cur = db.ItemParentIndex(cur);
        }
    };
    const auto stat_flags = m_Options.preserve_symlinks ? VFSFlags::F_NoFollow : 0;
    std::vector<char> bulk_scratch;

    for( auto &i : m_VFSListingItems ) {
        if( BlockIfPaused(); IsStopped() )
            return {StepResult::Stop, {}};

        const auto host_indx = db.InsertOrFindHost(i.Host());
        auto &host = db.Host(host_indx);
        const auto base_dir_indx = db.InsertOrFindBaseDir(i.Directory());
        const bool can_bulk_scan = CanUseNativeBulkScan(host);
        std::vector<std::pair<int32_t, uint64_t>> active_dirs;

        std::function<StepResult(int, const std::string &, const std::string &, const VFSStat &)> process_entry;
        std::function<StepResult(int, const std::string &, const std::string &)> scan_item;

        process_entry = [this,
                         &db,
                         &mark_incomplete,
                         stat_flags,
                         host_indx,
                         &host,
                         base_dir_indx,
                         can_bulk_scan,
                         &bulk_scratch,
                         &active_dirs,
                         &process_entry,
                         &scan_item](int _parent_ind,
                                     const std::string &_full_relative_path,
                                     const std::string &_item_name,
                                     const VFSStat &_st) -> StepResult {
            const std::string path = db.BaseDir(base_dir_indx) + _full_relative_path;

            if( S_ISREG(_st.mode) ) {
                // check if file is an external EA
                const auto *const src_fs_man =
                    host.IsNativeFS() ? &dynamic_cast<vfs::NativeHost &>(host).NativeFSManager() : m_NativeFSManager;
                if( src_fs_man != nullptr &&
                    copying::IsAnExternalExtenedAttributesStorage(host, path, _item_name, _st, src_fs_man) )
                    // we're skipping "._xxx" files as they are processed by OS itself
                    // when we copy xattrs
                    return StepResult::Ok;

                db.InsertItem(host_indx, base_dir_indx, _parent_ind, _item_name, _st);
            }
            else if( S_ISLNK(_st.mode) ) {
                db.InsertItem(host_indx, base_dir_indx, _parent_ind, _item_name, _st);
            }
            else if( S_ISDIR(_st.mode) ) {
                bool tracked_dir_identity = false;
                if( !m_Options.preserve_symlinks && _st.meaning.inode && _st.inode != 0 ) {
                    const std::pair<int32_t, uint64_t> dir_id{_st.dev, _st.inode};
                    if( std::ranges::find(active_dirs, dir_id) != active_dirs.end() ) {
                        switch( m_OnCantAccessSourceItem(Error{Error::POSIX, ELOOP}, path, host) ) {
                            case CantAccessSourceItemResolution::Skip:
                            case CantAccessSourceItemResolution::Retry:
                                mark_incomplete(_parent_ind);
                                return StepResult::Skipped;
                            case CantAccessSourceItemResolution::Stop:
                                return StepResult::Stop;
                        }
                    }
                    active_dirs.push_back(dir_id);
                    tracked_dir_identity = true;
                }
                const auto pop_active_dir = at_scope_end([&] {
                    if( tracked_dir_identity )
                        active_dirs.pop_back();
                });

                const int my_indx = db.InsertItem(host_indx, base_dir_indx, _parent_ind, _item_name, _st);

                bool should_go_inside = m_Options.docopy;
                if( !should_go_inside ) {
                    // if we're not copying - need to check if vfs is the same.
                    // comparing hosts by their addresses, which is NOT GREAT at all
                    if( &host != &*m_DestinationHost )
                        should_go_inside = true;
                }
                if( !should_go_inside ) {
                    // check if we're on the same native volume
                    if( m_IsDestinationHostNative &&
                        !utility::NativeFSManager::SameVolume(
                            m_DestinationNativeFSInfo,
                            VolumeInfoForDevPath(_st.meaning.dev ? static_cast<dev_t>(_st.dev) : 0, path)) )
                        should_go_inside = true;
                }
                if( !should_go_inside ) {
                    // if we're renaming, and there's a destination file already
                    if( !m_IsSingleDirectoryCaseRenaming ) {
                        const auto dest_path = ComposeDestinationNameForItemInDB(my_indx, db);
                        const bool is_case_rename =
                            !m_DestinationHost->IsCaseSensitiveAtPath(dest_path) && LowercaseEqual(path, dest_path);
                        if( !is_case_rename && m_DestinationHost->Stat(dest_path, VFSFlags::F_NoFollow).has_value() )
                            should_go_inside = true;
                    }
                }

                if( should_go_inside ) {
                    bool bulk_handled = false;
                    if( can_bulk_scan ) {
                        while( true ) {
                            auto bulk = ReadNativeDirBulk(
                                path, BulkScanAttrs::Basic, !m_Options.preserve_symlinks, bulk_scratch, [this] {
                                    if( BlockIfPaused(); IsStopped() )
                                        return true;
                                    return false;
                                });
                            if( bulk.status == BulkScanStatus::Cancelled || IsStopped() )
                                return StepResult::Stop;
                            if( bulk.status == BulkScanStatus::Unsupported )
                                break; // fall back to IterateDirectoryListing + Stat
                            if( bulk.status == BulkScanStatus::AccessError ) {
                                switch( m_OnCantAccessSourceItem(Error{Error::POSIX, bulk.error_code}, path, host) ) {
                                    case CantAccessSourceItemResolution::Skip:
                                        mark_incomplete(my_indx);
                                        return StepResult::Skipped;
                                    case CantAccessSourceItemResolution::Stop:
                                        return StepResult::Stop;
                                    case CantAccessSourceItemResolution::Retry:
                                        continue;
                                }
                            }

                            bulk_handled = true;
                            for( auto &entry : bulk.entries ) {
                                if( BlockIfPaused(); IsStopped() )
                                    return StepResult::Stop;

                                const std::string child_rel = fmt::format("{}/{}", _full_relative_path, entry.name);
                                if( entry.error != 0 ) {
                                    const std::string child_path = db.BaseDir(base_dir_indx) + child_rel;
                                    Error err{Error::POSIX, entry.error};
                                    bool resolved = false;
                                    while( true ) {
                                        switch( m_OnCantAccessSourceItem(err, child_path, host) ) {
                                            case CantAccessSourceItemResolution::Skip:
                                                mark_incomplete(my_indx);
                                                break;
                                            case CantAccessSourceItemResolution::Stop:
                                                return StepResult::Stop;
                                            case CantAccessSourceItemResolution::Retry: {
                                                const std::expected<VFSStat, Error> exp_st =
                                                    host.Stat(child_path, stat_flags);
                                                if( exp_st ) {
                                                    entry.stat = *exp_st;
                                                    resolved = true;
                                                    break;
                                                }
                                                err = exp_st.error();
                                                continue;
                                            }
                                        }
                                        break;
                                    }
                                    if( !resolved )
                                        continue;
                                }

                                const auto sub_result = process_entry(my_indx, child_rel, entry.name, entry.stat);
                                if( sub_result == StepResult::Stop )
                                    return StepResult::Stop;
                            }
                            break;
                        }
                    }

                    if( !bulk_handled ) {
                        std::vector<std::string> dir_ents;
                        while( true ) {
                            const auto callback = [&](auto &_) {
                                // A single huge directory can take a long time to enumerate. Check for
                                // pause/stop here as well, not only between directories.
                                if( BlockIfPaused(); IsStopped() )
                                    return false;
                                dir_ents.emplace_back(_.name);
                                return true;
                            };
                            const std::expected<void, Error> rc = host.IterateDirectoryListing(path, callback);
                            if( IsStopped() )
                                return StepResult::Stop;
                            if( rc )
                                break;
                            switch( m_OnCantAccessSourceItem(rc.error(), path, host) ) {
                                case CantAccessSourceItemResolution::Skip:
                                    mark_incomplete(my_indx);
                                    return StepResult::Skipped;
                                case CantAccessSourceItemResolution::Stop:
                                    return StepResult::Stop;
                                case CantAccessSourceItemResolution::Retry:
                                    continue;
                            }
                        }

                        for( auto &entry : dir_ents ) {
                            if( BlockIfPaused(); IsStopped() )
                                return StepResult::Stop;

                            // go into recursion
                            const auto sub_result =
                                scan_item(my_indx, fmt::format("{}/{}", _full_relative_path, entry), entry);
                            if( sub_result == StepResult::Stop )
                                return StepResult::Stop;
                        }
                    }
                }
            }

            return StepResult::Ok;
        };

        scan_item =
            [this, &db, &mark_incomplete, stat_flags, &host, base_dir_indx, &process_entry](
                int _parent_ind, const std::string &_full_relative_path, const std::string &_item_name) -> StepResult {
            // compose a full path for current entry
            const std::string path = db.BaseDir(base_dir_indx) + _full_relative_path;

            // gather stat() information regarding current entry
            VFSStat st;
            while( true ) {
                const std::expected<VFSStat, Error> exp_st = host.Stat(path, stat_flags);
                if( exp_st ) {
                    st = *exp_st;
                    break;
                }
                switch( m_OnCantAccessSourceItem(exp_st.error(), path, host) ) {
                    case CantAccessSourceItemResolution::Skip:
                        mark_incomplete(_parent_ind);
                        return StepResult::Skipped;
                    case CantAccessSourceItemResolution::Stop:
                        return StepResult::Stop;
                    case CantAccessSourceItemResolution::Retry:
                        continue;
                }
            }

            return process_entry(_parent_ind, _full_relative_path, _item_name, st);
        };

        const std::string item_filename{i.Filename()};
        const auto result = scan_item(-1, item_filename, item_filename);
        if( result != StepResult::Ok )
            return {result, {}};
    }

    return {StepResult::Ok, std::move(db)};
}

////////////////////////////////////////////////////////////////////////////////////////////////////
// native file -> native file copying routine
////////////////////////////////////////////////////////////////////////////////////////////////////

static void TurnIntoBlockingOrThrow(const int _fd)
{
    // get current file descriptor's open flags
    const auto flags = fcntl(_fd, F_GETFL);
    if( flags < 0 ) {
        const auto msg = "fcntl(source_fd, F_GETFL) returned a negative value";
        throw std::runtime_error(msg); // if this happens then we're deeply in asshole
    }

    // exclude non-blocking flag for current descriptor, so we will go straight blocking sync next
    const auto rc = fcntl(_fd, F_SETFL, flags & ~O_NONBLOCK);
    if( rc < 0 ) {
        const auto msg = "fcntl(_fd, F_SETFL, flags & ~O_NONBLOCK) returned a negative value";
        throw std::runtime_error(msg); // -""-
    }
}

CopyingJob::StepResult CopyingJob::CopyNativeFileToNativeFile(vfs::NativeHost &_native_host,
                                                              const std::string &_src_path,
                                                              const std::string &_dst_path,
                                                              const SourceDataFeedback &_source_data_feedback,
                                                              const RequestNonexistentDst &_new_dst_callback)
{
    auto &io = routedio::RoutedIO::Default;

    // Single-syscall APFS clone fast path before opening source_fd: when copying (not moving) a
    // local non-dataless regular file to a nonexistent destination on the same clone-capable volume
    // with full metadata preservation, clonefileat() avoids open/fstat/fcntl/close overhead.
    // Gated on destination clone capability and same-volume check to avoid doomed syscalls on
    // cross-volume or non-APFS (exFAT/HFS+) copies.
    const auto can_try_quick_clone = [&]() -> bool {
        if( !m_Options.docopy || m_Options.verification != CopyingOptions::ChecksumVerification::Never ||
            !m_Options.copy_xattrs || !m_Options.copy_file_times || !m_Options.copy_unix_flags ||
            !m_Options.copy_unix_owners || io.isrouted() || !m_DestinationNativeFSInfo ||
            !m_DestinationNativeFSInfo->mount_flags.local || !m_DestinationNativeFSInfo->interfaces.clone )
            return false;
        if( m_CurrentlyProcessingSourceItemIndex >= 0 &&
            m_CurrentlyProcessingSourceItemIndex < m_SourceItems.ItemsAmount() ) {
            const dev_t scanned_dev = m_SourceItems.ItemDev(m_CurrentlyProcessingSourceItemIndex);
            if( scanned_dev != 0 ) {
                const auto src_vol = VolumeInfoForDevPath(scanned_dev, _src_path);
                if( !utility::NativeFSManager::SameVolume(src_vol, m_DestinationNativeFSInfo) )
                    return false;
            }
        }
        return true;
    };
    if( can_try_quick_clone() ) {
        struct stat quick_src_st{};
        if( ::lstat(_src_path.c_str(), &quick_src_st) == 0 && S_ISREG(quick_src_st.st_mode) &&
            (quick_src_st.st_flags & (SF_DATALESS | UF_IMMUTABLE | SF_IMMUTABLE)) == 0 &&
            (quick_src_st.st_mode & (S_ISUID | S_ISGID)) == 0 &&
            ::clonefileat(AT_FDCWD, _src_path.c_str(), AT_FDCWD, _dst_path.c_str(), CLONE_NOFOLLOW | CLONE_ACL) == 0 ) {
            Statistics().CommitProcessed(Statistics::SourceType::Bytes,
                                         static_cast<uint64_t>(std::max<int64_t>(quick_src_st.st_size, 0)));
            return StepResult::Ok;
        }
    }

    // we initially try to open a source file in non-blocking mode, so we can fail early.
    int source_fd = -1;
    while( true ) {
        source_fd = io.open(_src_path.c_str(), O_RDONLY | O_NONBLOCK | O_SHLOCK);
        if( source_fd == -1 )
            source_fd = io.open(_src_path.c_str(), O_RDONLY | O_NONBLOCK);
        if( source_fd >= 0 )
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

    // be sure to close source file descriptor
    const auto close_source_fd = at_scope_end([&] {
        if( source_fd >= 0 )
            close(source_fd);
    });

    if( m_Options.disable_system_caches ) {
        fcntl(source_fd, F_NOCACHE, 1); // do not waste OS file cache with one-way data
    }

    TurnIntoBlockingOrThrow(source_fd);

    // Query live open-FD metadata + EF_NO_XATTRS + ATTR_CMN_EXTENDED_SECURITY in one syscall
    // (falling back cleanly to fstat() with conservative hints if fgetattrlist() is unavailable).
    NativeFDStatWithHints src_stat_hints{};
    struct stat &src_stat_buffer = src_stat_hints.st;
    while( true ) {
        const auto rc = FStatNativeFDWithHints(source_fd, src_stat_hints);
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

    // Cloud-only (FileProvider) stubs carry SF_DATALESS. Opening with O_NONBLOCK suppresses
    // materialization on macOS; reopen without O_NONBLOCK to force download and refresh stat.
    const bool was_dataless = (src_stat_buffer.st_flags & SF_DATALESS) != 0;
    if( was_dataless ) {
        close(source_fd);
        source_fd = -1;
        while( true ) {
            source_fd = io.open(_src_path.c_str(), O_RDONLY);
            if( source_fd >= 0 ) {
                if( FStatNativeFDWithHints(source_fd, src_stat_hints) == 0 ) {
                    if( (src_stat_buffer.st_flags & SF_DATALESS) == 0 || src_stat_buffer.st_size > 0 )
                        break;
                    errno = EIO;
                }
                const int err = errno;
                close(source_fd);
                source_fd = -1;
                errno = err;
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
        if( m_Options.disable_system_caches ) {
            fcntl(source_fd, F_NOCACHE, 1);
        }
    }

    // find fs info for source file.
    assert(m_NativeFSManager);
    const auto src_fs_info_holder = VolumeInfoForDev(src_stat_buffer.st_dev, source_fd);
    if( !src_fs_info_holder ) {
        std::cerr << "Failed to find fs_info for dev_id: " << src_stat_buffer.st_dev << '\n';
        return StepResult::Stop; // something VERY BAD has happened, can't go on
    }

    // setting up copying scenario
    int dst_open_flags = 0;
    bool is_staged_overwrite = false;
    bool is_new_or_staged = false;
    bool do_copy_xattrs = true;
    bool do_unlink_on_stop = false;
    bool do_set_times = true;
    bool do_set_unix_flags = true;
    bool need_dst_truncate = false;
    int64_t dst_size_on_stop = 0;
    int64_t total_dst_size = src_stat_buffer.st_size;
    uint64_t preallocate_delta = 0;
    int64_t initial_writing_offset = 0;
    bool may_use_clone = false;

    const auto setup_new = [&] {
        dst_open_flags = O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC;
        is_staged_overwrite = false;
        is_new_or_staged = true;
        do_unlink_on_stop = true;
        dst_size_on_stop = 0;
        preallocate_delta = static_cast<uint64_t>(std::max<int64_t>(src_stat_buffer.st_size, 0));
        may_use_clone = true;
    };

    // lstat destination so symlinks (live or dangling) are never silently followed on overwrite/append
    struct stat dst_stat_buffer{};
    if( io.lstat(_dst_path.c_str(), &dst_stat_buffer) != -1 ) {
        const auto setup_overwrite = [&] {
            dst_open_flags = O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC;
            is_staged_overwrite = true;
            is_new_or_staged = true;
            do_unlink_on_stop = true;
            dst_size_on_stop = 0;
            preallocate_delta = static_cast<uint64_t>(std::max<int64_t>(src_stat_buffer.st_size, 0));
            may_use_clone = true;
        };
        const auto setup_append = [&] {
            dst_open_flags = O_WRONLY | O_NOFOLLOW | O_CLOEXEC;
            is_staged_overwrite = false;
            is_new_or_staged = false;
            do_unlink_on_stop = false;
            do_copy_xattrs = false;
            do_set_times = false;
            do_set_unix_flags = false;
            dst_size_on_stop = dst_stat_buffer.st_size;
            total_dst_size += dst_stat_buffer.st_size;
            initial_writing_offset = dst_stat_buffer.st_size;
            preallocate_delta = static_cast<uint64_t>(std::max<int64_t>(src_stat_buffer.st_size, 0));
        };

        const auto res = m_OnCopyDestinationAlreadyExists(src_stat_buffer, dst_stat_buffer, _dst_path);
        switch( res ) {
            case CopyDestExistsResolution::Skip:
                return StepResult::Skipped;
            case CopyDestExistsResolution::OverwriteOld:
                if( !copying::EntryIsOlder(dst_stat_buffer, src_stat_buffer) )
                    return StepResult::Skipped;
                [[fallthrough]];
            case CopyDestExistsResolution::Overwrite:
                if( !S_ISLNK(dst_stat_buffer.st_mode) && src_stat_buffer.st_dev == dst_stat_buffer.st_dev &&
                    src_stat_buffer.st_ino == dst_stat_buffer.st_ino ) {
                    Statistics().CommitProcessed(Statistics::SourceType::Bytes,
                                                 static_cast<uint64_t>(src_stat_buffer.st_size));
                    return StepResult::Ok;
                }
                while( S_ISDIR(dst_stat_buffer.st_mode) ) {
                    const auto resolution =
                        OnCantOpenDestinationFile(Error{Error::POSIX, EISDIR}, _dst_path, _native_host);
                    if( resolution != StepResult::Ok )
                        return resolution;
                    if( io.lstat(_dst_path.c_str(), &dst_stat_buffer) != 0 ) {
                        setup_new();
                        break;
                    }
                }
                if( !is_new_or_staged ) {
                    while( (dst_stat_buffer.st_flags & UF_IMMUTABLE) != 0 ) {
                        const auto resolution =
                            OnCantOpenDestinationFile(Error{Error::POSIX, EPERM}, _dst_path, _native_host);
                        if( resolution != StepResult::Ok )
                            return resolution;
                        if( io.lstat(_dst_path.c_str(), &dst_stat_buffer) != 0 ) {
                            setup_new();
                            break;
                        }
                    }
                }
                if( !is_new_or_staged )
                    setup_overwrite();
                break;
            case CopyDestExistsResolution::Append:
                setup_append();
                break;
            case CopyDestExistsResolution::KeepBoth:
                _new_dst_callback();
                setup_new();
                break;
            default:
                return StepResult::Stop;
        }
    }
    else {
        // no dest file - just create it
        setup_new();
    }

    std::string write_target_path = is_staged_overwrite ? copying::MakeSiblingStagingPath(_dst_path) : _dst_path;

    // On APFS a clone is both faster and more faithful than a byte-by-byte copy. With sibling
    // staging, it can also safely replace an existing destination atomically via rename().
    if( may_use_clone && m_Options.docopy && m_Options.verification == CopyingOptions::ChecksumVerification::Never &&
        m_Options.copy_xattrs && m_Options.copy_file_times && m_Options.copy_unix_flags && m_Options.copy_unix_owners &&
        !io.isrouted() && m_DestinationNativeFSInfo && m_DestinationNativeFSInfo->interfaces.clone &&
        utility::NativeFSManager::SameVolume(src_fs_info_holder, m_DestinationNativeFSInfo) && !was_dataless &&
        (src_stat_buffer.st_flags & (SF_DATALESS | UF_IMMUTABLE | SF_IMMUTABLE)) == 0 &&
        (src_stat_buffer.st_mode & (S_ISUID | S_ISGID)) == 0 ) {
        if( fclonefileat(source_fd, AT_FDCWD, write_target_path.c_str(), CLONE_ACL) == 0 ) {
            if( !is_staged_overwrite || io.rename(write_target_path.c_str(), _dst_path.c_str()) == 0 ) {
                Statistics().CommitProcessed(Statistics::SourceType::Bytes,
                                             static_cast<uint64_t>(src_stat_buffer.st_size));
                return StepResult::Ok;
            }
            io.unlink(write_target_path.c_str());
        }
        // Any failure (ENOTSUP, EXDEV, a race with another writer, ...) falls back to the regular
        // read/write path below.
    }

    // Only apply explicit fchmod when copy_unix_flags is enabled or when replacing an existing
    // regular file (never inherit a symlink's 0755/0777 mode!). For brand-new files with
    // copy_unix_flags == false, let open(..., 0666) honor the process umask atomically.
    const bool apply_explicit_mode =
        m_Options.copy_unix_flags || (is_staged_overwrite && S_ISREG(dst_stat_buffer.st_mode));
    const mode_t target_mode =
        m_Options.copy_unix_flags ? (src_stat_buffer.st_mode & copying::g_ChModMask)
                                  : (S_ISREG(dst_stat_buffer.st_mode) ? (dst_stat_buffer.st_mode & copying::g_ChModMask)
                                                                      : (S_IRUSR | S_IWUSR | S_IRGRP | S_IROTH));

    // open a file descriptor for the destination (or sibling staging file on overwrite) without mutating process umask
    int destination_fd = -1;
    while( true ) {
        const mode_t create_mode =
            (is_new_or_staged && apply_explicit_mode) ? (S_IRUSR | S_IWUSR) : (S_IRUSR | S_IWUSR | S_IRGRP | S_IROTH);
        destination_fd = io.open(write_target_path.c_str(), dst_open_flags, create_mode);
        const int open_errno = errno;

        if( destination_fd >= 0 )
            break;

        if( is_staged_overwrite && open_errno == EEXIST ) {
            write_target_path = copying::MakeSiblingStagingPath(_dst_path);
            continue;
        }

        const auto resolution = OnCantOpenDestinationFile(Error{Error::POSIX, open_errno}, _dst_path, _native_host);
        if( resolution != StepResult::Ok )
            return resolution;
    }

    bool staging_committed = !is_staged_overwrite;
    auto clean_staged_file = at_scope_end([&] {
        if( !staging_committed )
            io.unlink(write_target_path.c_str());
    });

    // don't forget to close destination file descriptor anyway
    const auto close_destination = at_scope_end([&] {
        if( destination_fd != -1 ) {
            close(destination_fd);
            destination_fd = -1;
        }
    });

    // for some circumstances we have to clean up remains if anything goes wrong
    // and do it BEFORE close_destination fires
    auto clean_destination = at_scope_end([&] {
        if( destination_fd != -1 ) {
            if( !do_unlink_on_stop )
                ftruncate(destination_fd, dst_size_on_stop);
            close(destination_fd);
            destination_fd = -1;
            if( do_unlink_on_stop ) {
                io.unlink(write_target_path.c_str());
                staging_committed = true; // already unlinked write_target_path
            }
        }
    });

    if( m_Options.disable_system_caches ) {
        fcntl(destination_fd, F_NOCACHE, 1); // caching is meaningless here
    }

    // find fs info for destination file.
    struct stat dst_fd_stat{};
    const bool have_dst_fd_stat = (fstat(destination_fd, &dst_fd_stat) == 0);
    const auto dst_fs_info_holder = have_dst_fd_stat ? VolumeInfoForDev(dst_fd_stat.st_dev, destination_fd)
                                                     : m_NativeFSManager->VolumeFromFD(destination_fd);
    if( !dst_fs_info_holder )
        return StepResult::Stop; // something VERY BAD has happened, can't go on
    auto &dst_fs_info = *dst_fs_info_holder;

    if( copying::ShouldPreallocateSpace(preallocate_delta, dst_fs_info) ) {
        // tell the system to preallocate a space for data since we dont want to trash our disk
        if( copying::TryToPreallocateSpace(preallocate_delta, destination_fd) ) {
            if( copying::SupportsFastTruncationAfterPreallocation(dst_fs_info) ) {
                // truncate is needed for actual preallocation
                need_dst_truncate = true;
            }
        }
    }

    // set right size for destination file for preallocating itself and for reducing file size if
    // necessary
    if( need_dst_truncate ) {
        while( true ) {
            const int rc = ftruncate(destination_fd, total_dst_size);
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
    }

    // find the right position in destination file
    if( initial_writing_offset > 0 ) {
        while( true ) {
            const auto rc = lseek(destination_fd, initial_writing_offset, SEEK_SET);
            if( rc >= 0 )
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
    }

    auto read_buffer = m_Buffers[0].get();
    auto write_buffer = m_Buffers[1].get();
    const uint32_t dst_preferred_io_size =
        dst_fs_info.basic.io_size < m_BufferSize ? dst_fs_info.basic.io_size : m_BufferSize;
    constexpr int max_io_loops = 5; // looked in Apple's copyfile() - treat 5 zero-resulting reads/writes as an error
    uint32_t bytes_to_write = 0;
    uint64_t source_bytes_read = 0;
    uint64_t destination_bytes_written = 0;
    uint64_t target_source_size = static_cast<uint64_t>(std::max<int64_t>(src_stat_buffer.st_size, 0));

    const auto write_buffer_sync = [&](const uint8_t *_buf, uint32_t _len) -> std::optional<StepResult> {
        uint32_t left_to_write = _len;
        uint32_t has_written = 0;
        int write_loops = 0;
        while( left_to_write > 0 ) {
            const size_t to_write = std::min(left_to_write, dst_preferred_io_size);
            const int64_t n_written = write(destination_fd, _buf + has_written, to_write);
            if( n_written > 0 ) {
                has_written += static_cast<uint32_t>(n_written);
                left_to_write -= static_cast<uint32_t>(n_written);
                destination_bytes_written += static_cast<uint64_t>(n_written);
            }
            else if( n_written < 0 || (++write_loops > max_io_loops) ) {
                const int write_err = n_written < 0 ? errno : EIO;
                if( write_err == EINTR )
                    continue;
                switch( m_OnDestinationFileWriteError(Error{Error::POSIX, write_err}, _dst_path, _native_host) ) {
                    case DestinationFileWriteErrorResolution::Skip:
                        return StepResult::Skipped;
                    case DestinationFileWriteErrorResolution::Stop:
                        return StepResult::Stop;
                    case DestinationFileWriteErrorResolution::Retry:
                        continue;
                }
            }
        }
        return std::nullopt;
    };

    // Single-buffer files execute read+write synchronously on the job thread with zero GCD thread-hop
    // overhead; multi-buffer files overlap secondary-thread writes with primary-thread reads.
    // For regular Copy (docopy == true), keep the snapshot semantics at initial st_size.
    // For cross-volume Move (!docopy), re-check fstat(source_fd) after reaching target_source_size
    // so concurrently appended tail bytes are never silently lost when source is unlinked.
    bool source_truncated_mid_read = false;
    while( true ) {
        while( target_source_size != destination_bytes_written ) {
            if( BlockIfPaused(); IsStopped() )
                return StepResult::Stop;

            // Fill the full 2 MiB buffer before flipping so external USB/SMB mounts with small
            // f_iosize (64-128 KiB) amortize buffer swaps and network RTTs.
            uint32_t to_read = static_cast<uint32_t>(m_BufferSize);
            if( target_source_size - source_bytes_read < to_read )
                to_read = static_cast<uint32_t>(target_source_size - source_bytes_read);

            const bool async_write = (bytes_to_write > 0 && to_read > 0);
            std::optional<StepResult> write_return;
            if( async_write ) {
                m_IOGroup.Run([&write_buffer_sync, write_buffer, bytes_to_write, &write_return] {
                    write_return = write_buffer_sync(write_buffer, bytes_to_write);
                });
            }
            else if( bytes_to_write > 0 ) {
                write_return = write_buffer_sync(write_buffer, bytes_to_write);
            }

            uint32_t has_read = 0;
            int read_loops = 0;
            std::optional<StepResult> read_return;
            while( to_read != 0 ) {
                const int64_t read_result = read(source_fd, read_buffer + has_read, to_read);
                assert(read_result <= static_cast<int64_t>(to_read));
                if( read_result > 0 ) {
                    if( _source_data_feedback )
                        _source_data_feedback(read_buffer + has_read, static_cast<unsigned>(read_result));
                    source_bytes_read += static_cast<uint64_t>(read_result);
                    has_read += static_cast<uint32_t>(read_result);
                    to_read -= static_cast<uint32_t>(read_result);
                }
                else if( read_result == 0 && ++read_loops > max_io_loops ) {
                    source_truncated_mid_read = true;
                    target_source_size = source_bytes_read;
                    break;
                }
                else if( read_result < 0 ) {
                    const int read_err = errno;
                    if( read_err == EINTR )
                        continue;
                    switch( m_OnSourceFileReadError(Error{Error::POSIX, read_err}, _src_path, _native_host) ) {
                        case SourceFileReadErrorResolution::Skip:
                            read_return = StepResult::Skipped;
                            break;
                        case SourceFileReadErrorResolution::Stop:
                            read_return = StepResult::Stop;
                            break;
                        case SourceFileReadErrorResolution::Retry:
                            continue;
                    }
                    break;
                }
            }

            if( async_write )
                m_IOGroup.Wait();

            if( write_return )
                return *write_return;
            if( read_return )
                return *read_return;

            if( bytes_to_write > 0 )
                Statistics().CommitProcessed(Statistics::SourceType::Bytes, bytes_to_write);

            bytes_to_write = has_read;
            std::swap(read_buffer, write_buffer);

            // Flush final pending buffer if source was truncated concurrently (target_source_size == source_bytes_read)
            if( target_source_size == destination_bytes_written && bytes_to_write > 0 )
                target_source_size += bytes_to_write;
        }

        if( m_Options.docopy )
            break;

        struct stat latest_src_stat{};
        if( fstat(source_fd, &latest_src_stat) != 0 ) {
            const int stat_err = errno;
            switch( m_OnSourceFileReadError(Error{Error::POSIX, stat_err}, _src_path, _native_host) ) {
                case SourceFileReadErrorResolution::Skip:
                    return StepResult::Skipped;
                case SourceFileReadErrorResolution::Stop:
                    return StepResult::Stop;
                case SourceFileReadErrorResolution::Retry:
                    continue;
            }
        }
        const uint64_t latest_size = static_cast<uint64_t>(std::max<int64_t>(latest_src_stat.st_size, 0));
        const bool mtime_changed = (latest_src_stat.st_mtimespec.tv_sec != src_stat_buffer.st_mtimespec.tv_sec ||
                                    latest_src_stat.st_mtimespec.tv_nsec != src_stat_buffer.st_mtimespec.tv_nsec);
        if( source_truncated_mid_read || latest_size != source_bytes_read || mtime_changed ) {
            // Source was concurrently modified, grown, or truncated during Move: refuse to delete source.
            switch( m_OnSourceFileReadError(Error{Error::POSIX, EBUSY}, _src_path, _native_host) ) {
                case SourceFileReadErrorResolution::Skip:
                case SourceFileReadErrorResolution::Retry:
                    return StepResult::Skipped;
                case SourceFileReadErrorResolution::Stop:
                    return StepResult::Stop;
            }
        }
        break;
    }

    if( need_dst_truncate &&
        static_cast<int64_t>(initial_writing_offset + destination_bytes_written) != total_dst_size ) {
        std::ignore = ftruncate(destination_fd, static_cast<off_t>(initial_writing_offset + destination_bytes_written));
    }

    // Copy xattrs (staged/new files start clean so no EraseXattrs needed; skip flistxattr when
    // the kernel confirmed EF_NO_XATTRS on the already-open source_fd).
    if( m_Options.copy_xattrs && do_copy_xattrs && !src_stat_hints.known_no_xattrs ) {
        CopyXattrsFromNativeFDToNativeFD(source_fd, destination_fd);
    }

    // Copy extended ACLs if present (never clobber existing destination ACL in Append mode; skip
    // acl_get_fd_np when live fgetattrlist confirmed no ATTR_CMN_EXTENDED_SECURITY).
    if( m_Options.copy_unix_flags && do_set_unix_flags && !src_stat_hints.known_no_acl ) {
        if( acl_t acl = acl_get_fd_np(source_fd, ACL_TYPE_EXTENDED) ) {
            const auto free_acl = at_scope_end([acl] { acl_free(acl); });
            std::ignore = acl_set_fd_np(destination_fd, acl, ACL_TYPE_EXTENDED);
        }
    }

    // Apply file timestamps on FD BEFORE changing ownership (chown to root in Admin Mode can cause
    // subsequent fsetattrlist() calls to fail with EPERM).
    if( m_Options.copy_file_times && do_set_times && m_DestinationNativeFSInfo->mount_flags.local ) {
        copying::AdjustFileTimesForNativeFD(destination_fd, src_stat_buffer);
        do_set_times = false;
    }

    // Apply ownership BEFORE fchmod so POSIX chown does not strip S_ISUID / S_ISGID bits.
    // Skip no-op chown when destination_fd already has exact source uid/gid.
    if( m_Options.copy_unix_owners && (!have_dst_fd_stat || src_stat_buffer.st_uid != dst_fd_stat.st_uid ||
                                       src_stat_buffer.st_gid != dst_fd_stat.st_gid) ) {
        if( io.isrouted() )
            io.lchown(write_target_path.c_str(), src_stat_buffer.st_uid, src_stat_buffer.st_gid);
        else
            fchown(destination_fd, src_stat_buffer.st_uid, src_stat_buffer.st_gid);
    }

    // Apply exact target permissions without touching process umask
    if( is_new_or_staged && apply_explicit_mode ) {
        if( fchmod(destination_fd, target_mode) != 0 && io.isrouted() )
            std::ignore = io.lchmod(write_target_path.c_str(), target_mode);
    }

    // Apply non-immutable BSD flags before rename; defer UF_IMMUTABLE until after rename
    uint32_t deferred_immutable_flags = 0;
    if( m_Options.copy_unix_flags && do_set_unix_flags ) {
        const uint32_t dst_flags = src_stat_buffer.st_flags & ~static_cast<uint32_t>(SF_DATALESS);
        const uint32_t safe_pre_rename_flags = dst_flags & ~static_cast<uint32_t>(UF_IMMUTABLE | SF_IMMUTABLE);
        if( safe_pre_rename_flags != 0 ) {
            if( io.isrouted() )
                io.lchflags(write_target_path.c_str(), safe_pre_rename_flags);
            else
                fchflags(destination_fd, safe_pre_rename_flags);
        }
        if( (dst_flags & UF_IMMUTABLE) != 0 )
            deferred_immutable_flags = dst_flags;
    }

    // Durability barrier before committing move or verified copy; propagate real writeback errors
    // (only fall back from F_FULLFSYNC / F_BARRIERFSYNC on unsupported errno, never masking EIO).
    const bool need_full_sync = (m_Options.verification == ChecksumVerification::Always) ||
                                (!m_Options.docopy && m_Options.verification == ChecksumVerification::WhenMoves);
    if( need_full_sync || !m_Options.docopy ) {
        const auto is_sync_unsupported = [](int _e) noexcept {
            return _e == ENOTSUP || _e == EOPNOTSUPP || _e == EINVAL || _e == ENOTTY;
        };
        while( true ) {
            int sync_rc = 0;
            int sync_err = 0;
            if( need_full_sync ) {
                if( fcntl(destination_fd, F_FULLFSYNC) != 0 ) {
                    sync_err = errno;
                    if( is_sync_unsupported(sync_err) ) {
                        if( fcntl(destination_fd, F_BARRIERFSYNC) != 0 ) {
                            sync_err = errno;
                            if( is_sync_unsupported(sync_err) ) {
                                sync_rc = fsync(destination_fd);
                                sync_err = (sync_rc != 0) ? errno : 0;
                            }
                            else {
                                sync_rc = -1;
                            }
                        }
                    }
                    else {
                        sync_rc = -1;
                    }
                }
            }
            else {
                if( fcntl(destination_fd, F_BARRIERFSYNC) != 0 ) {
                    sync_err = errno;
                    if( is_sync_unsupported(sync_err) ) {
                        sync_rc = fsync(destination_fd);
                        sync_err = (sync_rc != 0) ? errno : 0;
                    }
                    else {
                        sync_rc = -1;
                    }
                }
            }
            if( sync_rc == 0 )
                break;
            switch( m_OnDestinationFileWriteError(Error{Error::POSIX, sync_err}, _dst_path, _native_host) ) {
                case DestinationFileWriteErrorResolution::Skip:
                    return StepResult::Skipped;
                case DestinationFileWriteErrorResolution::Stop:
                    return StepResult::Stop;
                case DestinationFileWriteErrorResolution::Retry:
                    continue;
            }
        }
    }

    clean_destination.disengage();

    const int close_rc = close(destination_fd);
    const int close_errno = errno;
    destination_fd = -1;
    if( close_rc != 0 ) {
        if( do_unlink_on_stop ) {
            io.unlink(write_target_path.c_str());
            staging_committed = true;
        }
        else {
            std::ignore = ::truncate(write_target_path.c_str(), dst_size_on_stop);
        }
        switch( m_OnDestinationFileWriteError(Error{Error::POSIX, close_errno}, _dst_path, _native_host) ) {
            case DestinationFileWriteErrorResolution::Skip:
            case DestinationFileWriteErrorResolution::Retry:
                return StepResult::Skipped;
            case DestinationFileWriteErrorResolution::Stop:
                return StepResult::Stop;
        }
    }

    if( is_staged_overwrite ) {
        while( true ) {
            if( io.rename(write_target_path.c_str(), _dst_path.c_str()) == 0 ) {
                staging_committed = true;
                break;
            }
            const Error ren_err{Error::POSIX, errno};
            if( IsNativeLockedItemNoFollow(ren_err, _dst_path) ) {
                const auto res = OnCantOpenDestinationFile(ren_err, _dst_path, _native_host);
                if( res == StepResult::Ok )
                    continue;
                return res;
            }
            switch( m_OnDestinationFileWriteError(ren_err, _dst_path, _native_host) ) {
                case DestinationFileWriteErrorResolution::Skip:
                    return StepResult::Skipped;
                case DestinationFileWriteErrorResolution::Stop:
                    return StepResult::Stop;
                case DestinationFileWriteErrorResolution::Retry:
                    continue;
            }
        }
    }

    // do times things #2 (remote mounts) BEFORE setting UF_IMMUTABLE
    if( m_Options.copy_file_times && do_set_times ) {
        copying::AdjustFileTimesForNativePath(_dst_path.c_str(), src_stat_buffer);
    }

    if( deferred_immutable_flags != 0 ) {
        std::ignore = _native_host.SetFlags(_dst_path, deferred_immutable_flags, VFSFlags::F_NoFollow);
    }

    return StepResult::Ok;
}

////////////////////////////////////////////////////////////////////////////////////////////////////
// vfs file -> native file copying routine
////////////////////////////////////////////////////////////////////////////////////////////////////
CopyingJob::StepResult CopyingJob::CopyVFSFileToNativeFile(VFSHost &_src_vfs,
                                                           const std::string &_src_path,
                                                           vfs::NativeHost &_dst_host,
                                                           const std::string &_dst_path,
                                                           const SourceDataFeedback &_source_data_feedback,
                                                           const RequestNonexistentDst &_new_dst_callback)
{
    auto &io = routedio::RoutedIO::Default;

    // get information about the source file
    VFSStat src_stat_buffer;
    while( true ) {
        const std::expected<VFSStat, Error> exp_stat = _src_vfs.Stat(_src_path, 0);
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

    // create the source file object
    VFSFilePtr src_file;
    while( true ) {
        const std::expected<std::shared_ptr<VFSFile>, Error> exp_src_file = _src_vfs.CreateFile(_src_path);
        if( exp_src_file ) {
            src_file = *exp_src_file;
            break;
        }
        switch( m_OnCantAccessSourceItem(exp_src_file.error(), _src_path, _src_vfs) ) {
            case CantAccessSourceItemResolution::Skip:
                return StepResult::Skipped;
            case CantAccessSourceItemResolution::Stop:
                return StepResult::Stop;
            case CantAccessSourceItemResolution::Retry:
                continue;
        }
    }

    // open the source file
    while( true ) {
        const auto flags =
            VFSFlags::OF_Read | VFSFlags::OF_ShLock | (m_Options.disable_system_caches ? VFSFlags::OF_NoCache : 0);
        const std::expected<void, Error> rc = src_file->Open(flags);
        if( rc )
            break;
        switch( m_OnCantAccessSourceItem(rc.error(), _src_path, _src_vfs) ) {
            case CantAccessSourceItemResolution::Skip:
                return StepResult::Skipped;
            case CantAccessSourceItemResolution::Stop:
                return StepResult::Stop;
            case CantAccessSourceItemResolution::Retry:
                continue;
        }
    }

    // setting up the copying scenario
    int dst_open_flags = 0;
    bool is_staged_overwrite = false;
    bool is_new_or_staged = false;
    bool do_copy_xattrs = true;
    bool do_unlink_on_stop = false;
    bool do_set_times = true;
    bool do_set_unix_flags = true;
    bool need_dst_truncate = false;
    int64_t dst_size_on_stop = 0;
    int64_t total_dst_size = static_cast<int64_t>(src_stat_buffer.size);
    int64_t preallocate_delta = 0;
    int64_t initial_writing_offset = 0;

    const auto setup_new = [&] {
        dst_open_flags = O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC;
        is_staged_overwrite = false;
        is_new_or_staged = true;
        do_unlink_on_stop = true;
        dst_size_on_stop = 0;
        preallocate_delta = static_cast<int64_t>(src_stat_buffer.size);
    };

    // lstat destination so symlinks are never silently followed on overwrite/append
    struct stat dst_stat_buffer{};
    if( io.lstat(_dst_path.c_str(), &dst_stat_buffer) != -1 ) {
        const auto setup_overwrite = [&] {
            dst_open_flags = O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC;
            is_staged_overwrite = true;
            is_new_or_staged = true;
            do_unlink_on_stop = true;
            dst_size_on_stop = 0;
            preallocate_delta = static_cast<int64_t>(src_stat_buffer.size);
        };
        const auto setup_append = [&] {
            dst_open_flags = O_WRONLY | O_NOFOLLOW | O_CLOEXEC;
            is_staged_overwrite = false;
            is_new_or_staged = false;
            do_unlink_on_stop = false;
            do_copy_xattrs = false;
            do_set_times = false;
            do_set_unix_flags = false;
            dst_size_on_stop = dst_stat_buffer.st_size;
            total_dst_size += dst_stat_buffer.st_size;
            initial_writing_offset = dst_stat_buffer.st_size;
            preallocate_delta = static_cast<int64_t>(src_stat_buffer.size);
        };

        const auto src_sys_stat = src_stat_buffer.SysStat();
        const auto res = m_OnCopyDestinationAlreadyExists(src_sys_stat, dst_stat_buffer, _dst_path);
        switch( res ) {
            case CopyDestExistsResolution::Skip:
                return StepResult::Skipped;
            case CopyDestExistsResolution::OverwriteOld:
                if( !copying::EntryIsOlder(dst_stat_buffer, src_sys_stat) )
                    return StepResult::Skipped;
                [[fallthrough]];
            case CopyDestExistsResolution::Overwrite:
                while( S_ISDIR(dst_stat_buffer.st_mode) ) {
                    const auto resolution =
                        OnCantOpenDestinationFile(Error{Error::POSIX, EISDIR}, _dst_path, _dst_host);
                    if( resolution != StepResult::Ok )
                        return resolution;
                    if( io.lstat(_dst_path.c_str(), &dst_stat_buffer) != 0 ) {
                        setup_new();
                        break;
                    }
                }
                if( !is_new_or_staged ) {
                    while( (dst_stat_buffer.st_flags & UF_IMMUTABLE) != 0 ) {
                        const auto resolution =
                            OnCantOpenDestinationFile(Error{Error::POSIX, EPERM}, _dst_path, _dst_host);
                        if( resolution != StepResult::Ok )
                            return resolution;
                        if( io.lstat(_dst_path.c_str(), &dst_stat_buffer) != 0 ) {
                            setup_new();
                            break;
                        }
                    }
                }
                if( !is_new_or_staged )
                    setup_overwrite();
                break;
            case CopyDestExistsResolution::Append:
                setup_append();
                break;
            case CopyDestExistsResolution::KeepBoth:
                _new_dst_callback();
                setup_new();
                break;
            default:
                return StepResult::Stop;
        }
    }
    else {
        // no dest file - just create it
        setup_new();
    }

    std::string write_target_path = is_staged_overwrite ? copying::MakeSiblingStagingPath(_dst_path) : _dst_path;
    const bool apply_explicit_mode =
        m_Options.copy_unix_flags || (is_staged_overwrite && S_ISREG(dst_stat_buffer.st_mode));
    const mode_t target_mode =
        m_Options.copy_unix_flags ? (src_stat_buffer.mode & copying::g_ChModMask)
                                  : (S_ISREG(dst_stat_buffer.st_mode) ? (dst_stat_buffer.st_mode & copying::g_ChModMask)
                                                                      : (S_IRUSR | S_IWUSR | S_IRGRP | S_IROTH));

    // open file descriptor for destination (or sibling staging file on overwrite) without mutating process umask
    int destination_fd = -1;
    while( true ) {
        const mode_t create_mode =
            (is_new_or_staged && apply_explicit_mode) ? (S_IRUSR | S_IWUSR) : (S_IRUSR | S_IWUSR | S_IRGRP | S_IROTH);
        destination_fd = io.open(write_target_path.c_str(), dst_open_flags, create_mode);
        const int open_errno = errno;

        if( destination_fd >= 0 )
            break;

        if( is_staged_overwrite && open_errno == EEXIST ) {
            write_target_path = copying::MakeSiblingStagingPath(_dst_path);
            continue;
        }

        const auto resolution = OnCantOpenDestinationFile(Error{Error::POSIX, open_errno}, _dst_path, _dst_host);
        if( resolution != StepResult::Ok )
            return resolution;
    }

    bool staging_committed = !is_staged_overwrite;
    auto clean_staged_file = at_scope_end([&] {
        if( !staging_committed )
            io.unlink(write_target_path.c_str());
    });

    // don't forget ot close destination file descriptor anyway
    const auto close_destination = at_scope_end([&] {
        if( destination_fd != -1 ) {
            close(destination_fd);
            destination_fd = -1;
        }
    });

    // for some circumstances we have to clean up remains if anything goes wrong
    // and do it BEFORE close_destination fires
    auto clean_destination = at_scope_end([&] {
        if( destination_fd != -1 ) {
            if( !do_unlink_on_stop )
                ftruncate(destination_fd, dst_size_on_stop);
            close(destination_fd);
            destination_fd = -1;
            if( do_unlink_on_stop ) {
                io.unlink(write_target_path.c_str());
                staging_committed = true;
            }
        }
    });

    if( m_Options.disable_system_caches ) {
        fcntl(destination_fd, F_NOCACHE, 1); // caching is meaningless here
    }

    // find fs info for destination file (cached by dev_t).
    assert(m_NativeFSManager);
    struct stat dst_fd_stat{};
    const bool have_dst_fd_stat = (fstat(destination_fd, &dst_fd_stat) == 0);
    const auto dst_fs_info_holder = have_dst_fd_stat ? VolumeInfoForDev(dst_fd_stat.st_dev, destination_fd)
                                                     : m_NativeFSManager->VolumeFromFD(destination_fd);
    if( !dst_fs_info_holder )
        return StepResult::Stop; // something VERY BAD has happened, can't go on
    auto &dst_fs_info = *dst_fs_info_holder;

    if( copying::ShouldPreallocateSpace(preallocate_delta, dst_fs_info) ) {
        // tell the system to preallocate a space for data since we dont want to trash our disk
        if( copying::TryToPreallocateSpace(preallocate_delta, destination_fd) ) {
            if( copying::SupportsFastTruncationAfterPreallocation(dst_fs_info) ) {
                // truncate is needed for actual preallocation
                need_dst_truncate = true;
            }
        }
    }

    // set right size for destination file for preallocating itself and for reducing file size if
    // necessary
    if( need_dst_truncate ) {
        while( true ) {
            const int rc = ftruncate(destination_fd, total_dst_size);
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
    }

    // find the right position in destination file
    if( initial_writing_offset > 0 ) {
        while( true ) {
            const long rc = lseek(destination_fd, initial_writing_offset, SEEK_SET);
            if( rc >= 0 )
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
    }

    auto read_buffer = m_Buffers[0].get();
    auto write_buffer = m_Buffers[1].get();
    const uint32_t dst_preffered_io_size =
        dst_fs_info.basic.io_size < m_BufferSize ? dst_fs_info.basic.io_size : m_BufferSize;
    // A VFS may prefer larger reads than our fixed-size buffers can hold.
    const uint32_t src_preffered_io_size = static_cast<uint32_t>(
        std::min<size_t>(src_file->PreferredIOSize().value_or(dst_preffered_io_size), m_BufferSize));
    constexpr int max_io_loops = 5; // looked in Apple's copyfile() - treat 5 zero-resulting reads/writes as an error
    uint32_t bytes_to_write = 0;
    uint64_t source_bytes_read = 0;
    uint64_t destination_bytes_written = 0;

    const auto write_vfs_buf_sync = [&](const uint8_t *_buf, uint32_t _len) -> std::optional<StepResult> {
        uint32_t left_to_write = _len;
        uint32_t has_written = 0;
        int write_loops = 0;
        while( left_to_write > 0 ) {
            const int64_t n_written =
                write(destination_fd, _buf + has_written, std::min(left_to_write, dst_preffered_io_size));
            if( n_written > 0 ) {
                has_written += static_cast<uint32_t>(n_written);
                left_to_write -= static_cast<uint32_t>(n_written);
                destination_bytes_written += static_cast<uint64_t>(n_written);
            }
            else if( n_written < 0 || (++write_loops > max_io_loops) ) {
                const int write_err = n_written < 0 ? errno : EIO;
                if( write_err == EINTR )
                    continue;
                switch( m_OnDestinationFileWriteError(Error{Error::POSIX, write_err}, _dst_path, _dst_host) ) {
                    case DestinationFileWriteErrorResolution::Skip:
                        return StepResult::Skipped;
                    case DestinationFileWriteErrorResolution::Stop:
                        return StepResult::Stop;
                    case DestinationFileWriteErrorResolution::Retry:
                        continue;
                }
            }
        }
        return std::nullopt;
    };

    // read from source within current thread and write to destination within secondary queue
    while( src_stat_buffer.size != destination_bytes_written ) {

        // check user decided to pause operation or discard it
        if( BlockIfPaused(); IsStopped() )
            return StepResult::Stop;

        uint32_t to_read = static_cast<uint32_t>(m_BufferSize);
        if( src_stat_buffer.size - source_bytes_read < to_read )
            to_read = static_cast<uint32_t>(src_stat_buffer.size - source_bytes_read);

        const bool async_write = (bytes_to_write > 0 && to_read > 0);
        std::optional<StepResult> write_return;
        if( async_write ) {
            m_IOGroup.Run([&write_vfs_buf_sync, write_buffer, bytes_to_write, &write_return] {
                write_return = write_vfs_buf_sync(write_buffer, bytes_to_write);
            });
        }
        else if( bytes_to_write > 0 ) {
            write_return = write_vfs_buf_sync(write_buffer, bytes_to_write);
        }

        // <<<--- reading in current thread --->>>
        uint32_t has_read = 0;                 // amount of bytes read into buffer this time
        int read_loops = 0;                    // amount of zero-resulting reads
        std::optional<StepResult> read_return; // optional storage for error returning
        while( to_read != 0 ) {
            const std::expected<size_t, Error> read_result =
                src_file->Read(read_buffer + has_read, std::min(to_read, src_preffered_io_size));
            if( read_result && *read_result > 0 ) {
                if( _source_data_feedback )
                    _source_data_feedback(read_buffer + has_read, static_cast<unsigned>(*read_result));
                source_bytes_read += *read_result;
                has_read += *read_result;
                assert(to_read >= *read_result); // regression assert
                to_read -= *read_result;
            }
            else if( !read_result || (++read_loops > max_io_loops) ) {
                switch( m_OnSourceFileReadError(read_result.error_or(Error{Error::POSIX, EIO}), _src_path, _src_vfs) ) {
                    case SourceFileReadErrorResolution::Skip:
                        read_return = StepResult::Skipped;
                        break;
                    case SourceFileReadErrorResolution::Stop:
                        read_return = StepResult::Stop;
                        break;
                    case SourceFileReadErrorResolution::Retry:
                        continue;
                }
                break;
            }
        }

        if( async_write )
            m_IOGroup.Wait();

        // if something bad happened in reading or writing - return from this routine
        if( write_return )
            return *write_return;
        if( read_return )
            return *read_return;

        if( bytes_to_write > 0 )
            Statistics().CommitProcessed(Statistics::SourceType::Bytes, bytes_to_write);

        // swap buffers and go again
        bytes_to_write = has_read;
        std::swap(read_buffer, write_buffer);
    }

    if( !m_Options.docopy ) {
        if( const auto cur_src = _src_vfs.Stat(_src_path, 0);
            !cur_src || cur_src->size != src_stat_buffer.size ||
            cur_src->mtime.tv_sec != src_stat_buffer.mtime.tv_sec ||
            cur_src->mtime.tv_nsec != src_stat_buffer.mtime.tv_nsec ) {
            switch( m_OnSourceFileReadError(Error{Error::POSIX, EBUSY}, _src_path, _src_vfs) ) {
                case SourceFileReadErrorResolution::Skip:
                case SourceFileReadErrorResolution::Retry:
                    return StepResult::Skipped;
                case SourceFileReadErrorResolution::Stop:
                    return StepResult::Stop;
            }
        }
    }

    // copy xattrs from src to dst
    if( m_Options.copy_xattrs && do_copy_xattrs && src_file->XAttrCount() > 0 )
        CopyXattrsFromVFSFileToNativeFD(*src_file, destination_fd);

    // do times things #1 before chown
    if( m_Options.copy_file_times && do_set_times && m_DestinationNativeFSInfo->mount_flags.local ) {
        copying::AdjustFileTimesForNativeFD(destination_fd, src_stat_buffer);
        do_set_times = false;
    }

    // change ownership before fchmod so S_ISUID / S_ISGID bits are preserved; skip no-op chown.
    if( m_Options.copy_unix_owners && (!have_dst_fd_stat || src_stat_buffer.uid != dst_fd_stat.st_uid ||
                                       src_stat_buffer.gid != dst_fd_stat.st_gid) ) {
        if( io.isrouted() )
            io.lchown(write_target_path.c_str(), src_stat_buffer.uid, src_stat_buffer.gid);
        else
            fchown(destination_fd, src_stat_buffer.uid, src_stat_buffer.gid);
    }

    if( is_new_or_staged && apply_explicit_mode ) {
        if( fchmod(destination_fd, target_mode) != 0 && io.isrouted() )
            std::ignore = io.lchmod(write_target_path.c_str(), target_mode);
    }

    // change flags (defer UF_IMMUTABLE until after rename)
    uint32_t deferred_immutable_flags = 0;
    if( m_Options.copy_unix_flags && do_set_unix_flags && src_stat_buffer.meaning.flags ) {
        const uint32_t dst_flags = src_stat_buffer.flags & ~static_cast<uint32_t>(SF_DATALESS);
        const uint32_t safe_pre_rename_flags = dst_flags & ~static_cast<uint32_t>(UF_IMMUTABLE | SF_IMMUTABLE);
        if( safe_pre_rename_flags != 0 ) {
            if( io.isrouted() )
                io.lchflags(write_target_path.c_str(), safe_pre_rename_flags);
            else
                fchflags(destination_fd, safe_pre_rename_flags);
        }
        if( (dst_flags & UF_IMMUTABLE) != 0 )
            deferred_immutable_flags = dst_flags;
    }

    const bool need_full_sync = (m_Options.verification == ChecksumVerification::Always) ||
                                (!m_Options.docopy && m_Options.verification == ChecksumVerification::WhenMoves);
    if( need_full_sync || !m_Options.docopy ) {
        const auto is_sync_unsupported = [](int _e) noexcept {
            return _e == ENOTSUP || _e == EOPNOTSUPP || _e == EINVAL || _e == ENOTTY;
        };
        while( true ) {
            int sync_rc = 0;
            int sync_err = 0;
            if( need_full_sync ) {
                if( fcntl(destination_fd, F_FULLFSYNC) != 0 ) {
                    sync_err = errno;
                    if( is_sync_unsupported(sync_err) ) {
                        if( fcntl(destination_fd, F_BARRIERFSYNC) != 0 ) {
                            sync_err = errno;
                            if( is_sync_unsupported(sync_err) ) {
                                sync_rc = fsync(destination_fd);
                                sync_err = (sync_rc != 0) ? errno : 0;
                            }
                            else {
                                sync_rc = -1;
                            }
                        }
                    }
                    else {
                        sync_rc = -1;
                    }
                }
            }
            else {
                if( fcntl(destination_fd, F_BARRIERFSYNC) != 0 ) {
                    sync_err = errno;
                    if( is_sync_unsupported(sync_err) ) {
                        sync_rc = fsync(destination_fd);
                        sync_err = (sync_rc != 0) ? errno : 0;
                    }
                    else {
                        sync_rc = -1;
                    }
                }
            }
            if( sync_rc == 0 )
                break;
            switch( m_OnDestinationFileWriteError(Error{Error::POSIX, sync_err}, _dst_path, _dst_host) ) {
                case DestinationFileWriteErrorResolution::Skip:
                    return StepResult::Skipped;
                case DestinationFileWriteErrorResolution::Stop:
                    return StepResult::Stop;
                case DestinationFileWriteErrorResolution::Retry:
                    continue;
            }
        }
    }

    clean_destination.disengage();

    const int close_rc = close(destination_fd);
    const int close_errno = errno;
    destination_fd = -1;
    if( close_rc != 0 ) {
        if( do_unlink_on_stop ) {
            io.unlink(write_target_path.c_str());
            staging_committed = true;
        }
        else {
            std::ignore = ::truncate(write_target_path.c_str(), dst_size_on_stop);
        }
        switch( m_OnDestinationFileWriteError(Error{Error::POSIX, close_errno}, _dst_path, _dst_host) ) {
            case DestinationFileWriteErrorResolution::Skip:
            case DestinationFileWriteErrorResolution::Retry:
                return StepResult::Skipped;
            case DestinationFileWriteErrorResolution::Stop:
                return StepResult::Stop;
        }
    }

    if( is_staged_overwrite ) {
        while( true ) {
            if( io.rename(write_target_path.c_str(), _dst_path.c_str()) == 0 ) {
                staging_committed = true;
                break;
            }
            const Error ren_err{Error::POSIX, errno};
            if( IsNativeLockedItemNoFollow(ren_err, _dst_path) ) {
                const auto res = OnCantOpenDestinationFile(ren_err, _dst_path, _dst_host);
                if( res == StepResult::Ok )
                    continue;
                return res;
            }
            switch( m_OnDestinationFileWriteError(ren_err, _dst_path, _dst_host) ) {
                case DestinationFileWriteErrorResolution::Skip:
                    return StepResult::Skipped;
                case DestinationFileWriteErrorResolution::Stop:
                    return StepResult::Stop;
                case DestinationFileWriteErrorResolution::Retry:
                    continue;
            }
        }
    }

    // do times things #2
    if( m_Options.copy_file_times && do_set_times ) {
        copying::AdjustFileTimesForNativePath(_dst_path.c_str(), src_stat_buffer);
    }

    if( deferred_immutable_flags != 0 ) {
        std::ignore = _dst_host.SetFlags(_dst_path, deferred_immutable_flags, VFSFlags::F_NoFollow);
    }

    return StepResult::Ok;
}

CopyingJob::StepResult CopyingJob::CopyVFSFileToVFSFile(VFSHost &_src_vfs,
                                                        const std::string &_src_path,
                                                        const std::string &_dst_path,
                                                        const SourceDataFeedback &_source_data_feedback,
                                                        const RequestNonexistentDst &_new_dst_callback)
{
    // get information about the source file
    VFSStat src_stat_buffer;
    while( true ) {
        const std::expected<VFSStat, Error> exp_stat = _src_vfs.Stat(_src_path, 0);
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

    // create the source file object
    VFSFilePtr src_file;
    while( true ) {
        const std::expected<std::shared_ptr<VFSFile>, Error> exp_src_file = _src_vfs.CreateFile(_src_path);
        if( exp_src_file ) {
            src_file = *exp_src_file;
            break;
        }
        switch( m_OnCantAccessSourceItem(exp_src_file.error(), _src_path, _src_vfs) ) {
            case CantAccessSourceItemResolution::Skip:
                return StepResult::Skipped;
            case CantAccessSourceItemResolution::Stop:
                return StepResult::Stop;
            case CantAccessSourceItemResolution::Retry:
                continue;
        }
    }

    // open source file
    while( true ) {
        const auto flags =
            VFSFlags::OF_Read | VFSFlags::OF_ShLock | (m_Options.disable_system_caches ? VFSFlags::OF_NoCache : 0);
        const std::expected<void, Error> rc = src_file->Open(flags);
        if( rc )
            break;
        switch( m_OnCantAccessSourceItem(rc.error(), _src_path, _src_vfs) ) {
            case CantAccessSourceItemResolution::Skip:
                return StepResult::Skipped;
            case CantAccessSourceItemResolution::Stop:
                return StepResult::Stop;
            case CantAccessSourceItemResolution::Retry:
                continue;
        }
    }

    // setting up copying scenario
    int dst_open_flags = 0;
    bool do_erase_xattrs = false;
    bool do_copy_xattrs = true;
    bool do_unlink_on_stop = false;
    bool do_set_times = true;
    bool do_set_unix_flags = true;
    bool need_dst_truncate = false;
    int64_t dst_size_on_stop = 0;
    int64_t total_dst_size = src_stat_buffer.size;
    int64_t initial_writing_offset = 0;

    const auto setup_new = [&] {
        dst_open_flags = VFSFlags::OF_Write | VFSFlags::OF_Create | VFSFlags::OF_NoExist |
                         (m_Options.disable_system_caches ? VFSFlags::OF_NoCache : 0);
        do_unlink_on_stop = true;
        dst_size_on_stop = 0;
    };

    const std::string_view dst_tag =
        m_DestinationHost->Tag() != nullptr ? std::string_view{m_DestinationHost->Tag()} : std::string_view{};
    // ArchiveHost, ArchiveRawHost, and XAttrHost already stage writes atomically until Close() and
    // discard on destruction without Close(); sibling temp-file staging breaks ArchiveRawHost and
    // exceeds XAttrHost's 127-byte name limit.
    const bool host_stages_atomically =
        (dst_tag == "arc_libarchive_raw" || dst_tag == "arc_libarchive" || dst_tag == "xattr");

    bool is_staged_vfs_overwrite = false;
    // stat destination without following symlinks
    if( const std::expected<VFSStat, Error> exp_dst_stat_buffer =
            m_DestinationHost->Stat(_dst_path, VFSFlags::F_NoFollow) ) {
        // file already exist. what should we do now?
        const VFSStat &dst_stat_buffer = *exp_dst_stat_buffer;
        if( S_ISDIR(dst_stat_buffer.mode) ) {
            switch( m_OnCantOpenDestinationFile(Error{Error::POSIX, EISDIR}, _dst_path, *m_DestinationHost) ) {
                case CantOpenDestinationFileResolution::Skip:
                    return StepResult::Skipped;
                case CantOpenDestinationFileResolution::Stop:
                    return StepResult::Stop;
                case CantOpenDestinationFileResolution::Retry:
                    break;
            }
        }
        const auto setup_overwrite = [&] {
            if( host_stages_atomically ) {
                is_staged_vfs_overwrite = false;
                dst_open_flags = VFSFlags::OF_Write | VFSFlags::OF_Create | VFSFlags::OF_Truncate |
                                 (m_Options.disable_system_caches ? VFSFlags::OF_NoCache : 0);
                // Do not unlink existing archive/xattr entry on cancel: dropping dst_file without
                // Close() discards the staged write while preserving the existing entry intact.
                do_unlink_on_stop = false;
                dst_size_on_stop = 0;
                do_erase_xattrs = false;
                need_dst_truncate = false;
            }
            else {
                // Stage overwrite into a sibling temp path so abort/read-error never destroys the
                // user's existing destination file on network/generic VFS hosts.
                is_staged_vfs_overwrite = true;
                dst_open_flags = VFSFlags::OF_Write | VFSFlags::OF_Create | VFSFlags::OF_NoExist |
                                 (m_Options.disable_system_caches ? VFSFlags::OF_NoCache : 0);
                do_unlink_on_stop = true;
                dst_size_on_stop = 0;
                do_erase_xattrs = false;
                need_dst_truncate = false;
            }
        };
        const auto setup_append = [&] {
            dst_open_flags =
                VFSFlags::OF_Write | VFSFlags::OF_Append | (m_Options.disable_system_caches ? VFSFlags::OF_NoCache : 0);
            do_unlink_on_stop = false;
            do_copy_xattrs = false;
            do_set_times = false;
            do_set_unix_flags = false;
            dst_size_on_stop = dst_stat_buffer.size;
            total_dst_size += dst_stat_buffer.size;
            initial_writing_offset = dst_stat_buffer.size;
        };

        const auto res =
            m_OnCopyDestinationAlreadyExists(src_stat_buffer.SysStat(), dst_stat_buffer.SysStat(), _dst_path);
        switch( res ) {
            case CopyDestExistsResolution::Skip:
                return StepResult::Skipped;
            case CopyDestExistsResolution::OverwriteOld:
                if( !copying::EntryIsOlder(dst_stat_buffer, src_stat_buffer) )
                    return StepResult::Skipped;
                [[fallthrough]];
            case CopyDestExistsResolution::Overwrite:
                setup_overwrite();
                break;
            case CopyDestExistsResolution::Append:
                setup_append();
                break;
            case CopyDestExistsResolution::KeepBoth:
                _new_dst_callback();
                setup_new();
                break;
            default:
                return StepResult::Stop;
        }
    }
    else {
        // no dest file - just create it
        setup_new();
    }

    std::string write_target_path = is_staged_vfs_overwrite ? copying::MakeSiblingStagingPath(_dst_path) : _dst_path;

    // open file object for destination (or sibling staging file on overwrite)
    VFSFilePtr dst_file;
    while( true ) {
        const std::expected<std::shared_ptr<VFSFile>, Error> exp_dst_file =
            m_DestinationHost->CreateFile(write_target_path);
        if( exp_dst_file ) {
            dst_file = *exp_dst_file;
            break;
        }
        switch( m_OnCantOpenDestinationFile(exp_dst_file.error(), _dst_path, *m_DestinationHost) ) {
            case CantOpenDestinationFileResolution::Skip:
                return StepResult::Skipped;
            case CantOpenDestinationFileResolution::Stop:
                return StepResult::Stop;
            case CantOpenDestinationFileResolution::Retry:
                continue;
        }
    }

    // open file itself
    dst_open_flags |= m_Options.copy_unix_flags ? (src_stat_buffer.mode & (S_IRWXU | S_IRWXG | S_IRWXO))
                                                : (S_IRUSR | S_IWUSR | S_IRGRP);
    while( true ) {
        const std::expected<void, Error> rc = dst_file->Open(dst_open_flags);
        if( rc )
            break;
        if( is_staged_vfs_overwrite && rc.error() == Error{Error::POSIX, EEXIST} ) {
            write_target_path = copying::MakeSiblingStagingPath(_dst_path);
            if( auto exp_retry_file = m_DestinationHost->CreateFile(write_target_path) ) {
                dst_file = *exp_retry_file;
                continue;
            }
        }
        switch( m_OnCantOpenDestinationFile(rc.error(), _dst_path, *m_DestinationHost) ) {
            case CantOpenDestinationFileResolution::Skip:
                return StepResult::Skipped;
            case CantOpenDestinationFileResolution::Stop:
                return StepResult::Stop;
            case CantOpenDestinationFileResolution::Retry:
                continue;
        }
    }

    // Never call dst_file->Close() on abort/error cleanup: ArcLA and ArcLARaw commit staged writes
    // inside Close() and discard cleanly in ~File(). Always unlink temp/new targets even if the VFS
    // closed the handle internally upon a write error.
    auto clean_destination = at_scope_end([&] {
        dst_file.reset();
        if( do_unlink_on_stop )
            std::ignore = m_DestinationHost->Unlink(write_target_path);
    });

    // tell upload-only vfs'es how much we're going to write
    std::ignore = dst_file->SetUploadSize(src_stat_buffer.size);

    // find the right position in destination file
    if( dst_file->Pos() != initial_writing_offset ) {
        while( true ) {
            const std::expected<uint64_t, Error> rc = dst_file->Seek(initial_writing_offset, VFSFile::Seek_Set);
            if( rc )
                break;
            switch( m_OnDestinationFileWriteError(rc.error(), _dst_path, *m_DestinationHost) ) {
                case DestinationFileWriteErrorResolution::Skip:
                    return StepResult::Skipped;
                case DestinationFileWriteErrorResolution::Stop:
                    return StepResult::Stop;
                case DestinationFileWriteErrorResolution::Retry:
                    continue;
            }
        }
    }

    auto read_buffer = m_Buffers[0].get();
    auto write_buffer = m_Buffers[1].get();
    const uint32_t dst_preffered_io_size = m_BufferSize;
    const uint32_t src_preffered_io_size = m_BufferSize;
    constexpr int max_io_loops = 5; // looked in Apple's copyfile() - treat 5 zero-resulting reads/writes as an error
    uint32_t bytes_to_write = 0;
    uint64_t source_bytes_read = 0;
    uint64_t destination_bytes_written = 0;

    const auto write_vfs_to_vfs_sync = [&](const uint8_t *_buf, uint32_t _len) -> std::optional<StepResult> {
        uint32_t left_to_write = _len;
        uint32_t has_written = 0;
        int write_loops = 0;
        while( left_to_write > 0 ) {
            const std::expected<size_t, Error> n_written =
                dst_file->Write(_buf + has_written, std::min(left_to_write, dst_preffered_io_size));
            if( n_written && *n_written > 0 ) {
                has_written += static_cast<uint32_t>(*n_written);
                left_to_write -= static_cast<uint32_t>(*n_written);
                destination_bytes_written += *n_written;
            }
            else if( !n_written || (++write_loops > max_io_loops) ) {
                switch( m_OnDestinationFileWriteError(
                    n_written.error_or(Error{Error::POSIX, EIO}), _dst_path, *m_DestinationHost) ) {
                    case DestinationFileWriteErrorResolution::Skip:
                        return StepResult::Skipped;
                    case DestinationFileWriteErrorResolution::Stop:
                        return StepResult::Stop;
                    case DestinationFileWriteErrorResolution::Retry:
                        continue;
                }
            }
        }
        return std::nullopt;
    };

    // read from source within current thread and write to destination within secondary queue
    while( src_stat_buffer.size != destination_bytes_written ) {

        // check user decided to pause operation or discard it
        if( BlockIfPaused(); IsStopped() )
            return StepResult::Stop;

        uint32_t to_read = std::max(src_preffered_io_size, dst_preffered_io_size);
        if( src_stat_buffer.size - source_bytes_read < to_read )
            to_read = static_cast<uint32_t>(src_stat_buffer.size - source_bytes_read);

        const bool async_write = (bytes_to_write > 0 && to_read > 0);
        std::optional<StepResult> write_return;
        if( async_write ) {
            m_IOGroup.Run([&write_vfs_to_vfs_sync, write_buffer, bytes_to_write, &write_return] {
                write_return = write_vfs_to_vfs_sync(write_buffer, bytes_to_write);
            });
        }
        else if( bytes_to_write > 0 ) {
            write_return = write_vfs_to_vfs_sync(write_buffer, bytes_to_write);
        }

        // <<<--- reading in current thread --->>>
        uint32_t has_read = 0;                 // amount of bytes read into buffer this time
        int read_loops = 0;                    // amount of zero-resulting reads
        std::optional<StepResult> read_return; // optional storage for error returning
        while( to_read != 0 ) {
            const std::expected<size_t, Error> read_result =
                src_file->Read(read_buffer + has_read, std::min(to_read, src_preffered_io_size));
            if( read_result && *read_result > 0 ) {
                if( _source_data_feedback )
                    _source_data_feedback(read_buffer + has_read, static_cast<unsigned>(*read_result));
                source_bytes_read += *read_result;
                has_read += *read_result;
                to_read -= *read_result;
            }
            else if( !read_result || (++read_loops > max_io_loops) ) {
                switch( m_OnSourceFileReadError(read_result.error_or(Error{Error::POSIX, EIO}), _src_path, _src_vfs) ) {
                    case SourceFileReadErrorResolution::Skip:
                        read_return = StepResult::Skipped;
                        break;
                    case SourceFileReadErrorResolution::Stop:
                        read_return = StepResult::Stop;
                        break;
                    case SourceFileReadErrorResolution::Retry:
                        continue;
                }
                break;
            }
        }

        if( async_write )
            m_IOGroup.Wait();

        // if something bad happened in reading or writing - return from this routine
        if( write_return )
            return *write_return;
        if( read_return )
            return *read_return;

        if( bytes_to_write > 0 )
            Statistics().CommitProcessed(Statistics::SourceType::Bytes, bytes_to_write);

        // swap buffers ang go again
        bytes_to_write = has_read;
        std::swap(read_buffer, write_buffer);
    }

    if( !m_Options.docopy ) {
        if( const auto cur_src = _src_vfs.Stat(_src_path, 0);
            !cur_src || cur_src->size != src_stat_buffer.size ||
            cur_src->mtime.tv_sec != src_stat_buffer.mtime.tv_sec ||
            cur_src->mtime.tv_nsec != src_stat_buffer.mtime.tv_nsec ) {
            switch( m_OnSourceFileReadError(Error{Error::POSIX, EBUSY}, _src_path, _src_vfs) ) {
                case SourceFileReadErrorResolution::Skip:
                case SourceFileReadErrorResolution::Retry:
                    return StepResult::Skipped;
                case SourceFileReadErrorResolution::Stop:
                    return StepResult::Stop;
            }
        }
    }

    // we're ok, turn off destination cleaning
    clean_destination.disengage();

    // Never call Close() a second time on failure (implementations invalidate their handle on first Close).
    const std::expected<void, Error> close_rc = dst_file->Close();
    dst_file.reset();
    if( !close_rc ) {
        if( do_unlink_on_stop )
            std::ignore = m_DestinationHost->Unlink(write_target_path);
        switch( m_OnDestinationFileWriteError(close_rc.error(), _dst_path, *m_DestinationHost) ) {
            case DestinationFileWriteErrorResolution::Skip:
            case DestinationFileWriteErrorResolution::Retry:
                return StepResult::Skipped;
            case DestinationFileWriteErrorResolution::Stop:
                return StepResult::Stop;
        }
    }

    if( is_staged_vfs_overwrite ) {
        while( true ) {
            auto rename_rc = m_DestinationHost->Rename(write_target_path, _dst_path);
            if( !rename_rc && m_DestinationHost->Exists(_dst_path) ) {
                // Non-POSIX VFS (e.g. legacy SFTP without posix-rename, FTP RNTO): swap via backup
                // so the existing destination can still be restored if the second rename fails.
                const std::string bak_path = copying::MakeSiblingStagingPath(_dst_path);
                if( m_DestinationHost->Rename(_dst_path, bak_path) ) {
                    rename_rc = m_DestinationHost->Rename(write_target_path, _dst_path);
                    if( rename_rc ) {
                        std::ignore = m_DestinationHost->Unlink(bak_path);
                    }
                    else {
                        std::ignore = m_DestinationHost->Rename(bak_path, _dst_path);
                    }
                }
            }
            if( rename_rc )
                break;
            switch( m_OnDestinationFileWriteError(rename_rc.error(), _dst_path, *m_DestinationHost) ) {
                case DestinationFileWriteErrorResolution::Skip:
                    std::ignore = m_DestinationHost->Unlink(write_target_path);
                    return StepResult::Skipped;
                case DestinationFileWriteErrorResolution::Stop:
                    std::ignore = m_DestinationHost->Unlink(write_target_path);
                    return StepResult::Stop;
                case DestinationFileWriteErrorResolution::Retry:
                    continue;
            }
        }
    }

    if( m_Options.copy_file_times && do_set_times && m_DestinationHost->Features() & vfs::HostFeatures::SetTimes ) {
        // TODO: currently silently ignoring the result of chtime, that's wrong
        // NOLINTBEGIN(bugprone-unused-return-value)
        m_DestinationHost->SetTimes(_dst_path,
                                    src_stat_buffer.btime.tv_sec,
                                    src_stat_buffer.mtime.tv_sec,
                                    src_stat_buffer.ctime.tv_sec,
                                    src_stat_buffer.atime.tv_sec);
        // NOLINTEND(bugprone-unused-return-value)
    }
    return StepResult::Ok;
}

std::pair<CopyingJob::StepResult, CopyingJob::SourceItemAftermath>
CopyingJob::RenameNativeDirectory(vfs::NativeHost &_native_host,
                                  const std::string &_src_path,
                                  const std::string &_dst_path,
                                  const RequestNonexistentDst &_new_dst_callback) const
{
    auto &io = routedio::RoutedIO::Default;

    // check if destination file already exist
    struct stat dst_stat_buffer;
    const auto dst_exists = io.lstat(_dst_path.c_str(), &dst_stat_buffer) != -1;
    auto dst_dir_is_dummy = false;
    if( dst_exists && !S_ISDIR(dst_stat_buffer.st_mode) ) {
        // if user agrees - remove exising file and create a directory with a same name
        switch( m_OnNotADirectory(_dst_path, _native_host) ) {
            case NotADirectoryResolution::Skip:
                return {StepResult::Skipped, SourceItemAftermath::NoChanges};
            case NotADirectoryResolution::Stop:
                return {StepResult::Stop, SourceItemAftermath::NoChanges};
            case NotADirectoryResolution::Overwrite:
                break;
        }

        while( true ) {
            const auto rc = io.unlink(_dst_path.c_str());
            if( rc == 0 )
                break;
            const Error error{Error::POSIX, errno};
            switch( m_OnCantDeleteDestinationFile(error, _dst_path, _native_host) ) {
                case CantDeleteDestinationFileResolution::Skip:
                    return {StepResult::Skipped, SourceItemAftermath::NoChanges};
                case CantDeleteDestinationFileResolution::Stop:
                    return {StepResult::Stop, SourceItemAftermath::NoChanges};
                case CantDeleteDestinationFileResolution::Retry:
                    continue;
            }
        }

        while( true ) {
            const auto rc = io.mkdir(_dst_path.c_str(), copying::g_NewDirectoryMode);
            if( rc == 0 )
                break;
            switch( m_OnCantCreateDestinationDir(Error{Error::POSIX, errno}, _dst_path, _native_host) ) {
                case CantCreateDestinationDirResolution::Skip:
                    return {StepResult::Skipped, SourceItemAftermath::NoChanges};
                case CantCreateDestinationDirResolution::Stop:
                    return {StepResult::Stop, SourceItemAftermath::NoChanges};
                case CantCreateDestinationDirResolution::Retry:
                    continue;
            }
        }

        dst_dir_is_dummy = true;
    }

    if( dst_exists ) {
        struct stat src_stat_buffer;
        while( true ) {
            const auto rc = io.lstat(_src_path.c_str(), &src_stat_buffer);
            if( rc == 0 )
                break;
            switch( m_OnCantAccessSourceItem(Error{Error::POSIX, errno}, _src_path, _native_host) ) {
                case CantAccessSourceItemResolution::Skip:
                    return {StepResult::Skipped, SourceItemAftermath::NoChanges};
                case CantAccessSourceItemResolution::Stop:
                    return {StepResult::Stop, SourceItemAftermath::NoChanges};
                case CantAccessSourceItemResolution::Retry:
                    continue;
            }
        }

        const auto same_inode = src_stat_buffer.st_ino == dst_stat_buffer.st_ino;
        // if same_inode is true it means that we're probably doing a case renaming,
        // need to pass this call down to the fs level

        if( !same_inode ) {
            bool keep_both = false;
            if( !dst_dir_is_dummy ) {
                const auto res = m_OnRenameDestinationAlreadyExists(src_stat_buffer, dst_stat_buffer, _dst_path);
                switch( res ) {
                    case RenameDestExistsResolution::Skip:
                        return {StepResult::Skipped, SourceItemAftermath::NoChanges};
                    case RenameDestExistsResolution::OverwriteOld:
                        if( !copying::EntryIsOlder(dst_stat_buffer, src_stat_buffer) )
                            return {StepResult::Skipped, SourceItemAftermath::NoChanges};
                        [[fallthrough]];
                    case RenameDestExistsResolution::Overwrite:
                        break;
                    case RenameDestExistsResolution::KeepBoth: {
                        const std::string orig_dst{std::string_view{_dst_path}};
                        _new_dst_callback();
                        if( IsStopped() || _dst_path == orig_dst )
                            return {StepResult::Stop, SourceItemAftermath::NoChanges};
                        keep_both = true;
                        break;
                    }
                    default:
                        return {StepResult::Stop, SourceItemAftermath::NoChanges};
                }
            }

            if( !keep_both ) {
                // just copy attributes from the source directory to the existing target directory
                int src_fd = io.open(_src_path.c_str(), O_RDONLY);
                if( src_fd == -1 )
                    return {StepResult::Ok, SourceItemAftermath::NoChanges};
                const auto clean_src_fd = at_scope_end([&] { close(src_fd); });

                int dst_fd = io.open(_dst_path.c_str(), O_RDONLY); // strangely this works
                if( dst_fd == -1 )
                    return {StepResult::Ok, SourceItemAftermath::NoChanges};
                const auto clean_dst_fd = at_scope_end([&] { close(dst_fd); });

                NativeFDStatWithHints src_stat_hints{};
                if( FStatNativeFDWithHints(src_fd, src_stat_hints) != 0 )
                    return {StepResult::Ok, SourceItemAftermath::NoChanges};
                const struct stat &src_stat = src_stat_hints.st;

                if( m_Options.copy_xattrs && !src_stat_hints.known_no_xattrs )
                    CopyXattrsFromNativeFDToNativeFD(src_fd, dst_fd);

                DirectoryMetadataFixup dir_fixup;
                dir_fixup.path = std::filesystem::path{_dst_path};

                if( m_Options.copy_unix_flags ) {
                    dir_fixup.mode = src_stat.st_mode & copying::g_ChModMask;
                    dir_fixup.has_mode = true;
                    const uint32_t safe_flags =
                        src_stat.st_flags & ~static_cast<uint32_t>(SF_DATALESS | UF_IMMUTABLE | SF_IMMUTABLE);
                    if( safe_flags != 0 ) {
                        if( io.isrouted() )
                            std::ignore = io.lchflags(_dst_path.c_str(), safe_flags);
                        else
                            std::ignore = fchflags(dst_fd, safe_flags);
                    }
                    if( (src_stat.st_flags & UF_IMMUTABLE) != 0 ) {
                        m_TargetFlagsFixupEpilogue.push_back(
                            {.path = std::filesystem::path{_dst_path},
                             .flags = src_stat.st_flags & ~static_cast<uint32_t>(SF_DATALESS | SF_IMMUTABLE)});
                    }
                }

                if( m_Options.copy_unix_owners ) {
                    struct stat dst_fd_stat{};
                    const bool have_dst_stat = (fstat(dst_fd, &dst_fd_stat) == 0);
                    if( !have_dst_stat || src_stat.st_uid != dst_fd_stat.st_uid ||
                        src_stat.st_gid != dst_fd_stat.st_gid ) {
                        if( io.isrouted() )
                            io.lchown(_dst_path.c_str(), src_stat.st_uid, src_stat.st_gid);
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

                return {StepResult::Ok, SourceItemAftermath::NeedsToBeDeleted};
            }
        }
    }

    // do actual rename on fs level
    while( true ) {
        const int rc = io.rename(_src_path.c_str(), _dst_path.c_str());
        if( rc == 0 )
            break;
        const Error error{Error::POSIX, errno};
        if( IsNativeLockedItemNoFollow(error, _src_path) ) {
            switch( m_OnCantRenameLockedItem(error, _src_path, _native_host) ) {
                case LockedItemResolution::Unlock:
                    if( const auto step_result = UnlockNativeItemNoFollow(_src_path, _native_host);
                        step_result == StepResult::Ok )
                        continue;
                    else
                        return {step_result, SourceItemAftermath::NoChanges};
                case LockedItemResolution::Retry:
                    continue;
                case LockedItemResolution::Skip:
                    return {StepResult::Skipped, SourceItemAftermath::NoChanges};
                case LockedItemResolution::Stop:
                    return {StepResult::Stop, SourceItemAftermath::NoChanges};
            }
        }
        switch( m_OnDestinationFileWriteError(error, _dst_path, _native_host) ) {
            case DestinationFileWriteErrorResolution::Skip:
                return {StepResult::Skipped, SourceItemAftermath::NoChanges};
            case DestinationFileWriteErrorResolution::Stop:
                return {StepResult::Stop, SourceItemAftermath::NoChanges};
            case DestinationFileWriteErrorResolution::Retry:
                continue;
        }
    }
    return {StepResult::Ok, SourceItemAftermath::Moved};
}

std::pair<CopyingJob::StepResult, CopyingJob::SourceItemAftermath>
CopyingJob::RenameVFSDirectory(VFSHost &_common_host,
                               const std::string &_src_path,
                               const std::string &_dst_path,
                               const RequestNonexistentDst &_new_dst_callback) const
{
    // check if a destination item already exists
    const std::expected<VFSStat, Error> exp_dst_stat_buffer = _common_host.Stat(_dst_path, VFSFlags::F_NoFollow);
    const bool dst_exists = static_cast<bool>(exp_dst_stat_buffer);
    const VFSStat dst_stat_buffer = exp_dst_stat_buffer.value_or(VFSStat{});
    bool dst_dir_is_dummy = false;
    if( dst_exists && !S_ISDIR(dst_stat_buffer.mode) ) {
        // if user agrees - remove exising file and create a directory with a same name
        switch( m_OnNotADirectory(_dst_path, _common_host) ) {
            case NotADirectoryResolution::Skip:
                return {StepResult::Skipped, SourceItemAftermath::NoChanges};
            case NotADirectoryResolution::Stop:
                return {StepResult::Stop, SourceItemAftermath::NoChanges};
            case NotADirectoryResolution::Overwrite:
                break;
        }

        while( true ) {
            const std::expected<void, Error> rc = _common_host.Unlink(_dst_path);
            if( rc )
                break;

            switch( m_OnCantDeleteDestinationFile(rc.error(), _dst_path, _common_host) ) {
                case CantDeleteDestinationFileResolution::Skip:
                    return {StepResult::Skipped, SourceItemAftermath::NoChanges};
                case CantDeleteDestinationFileResolution::Stop:
                    return {StepResult::Stop, SourceItemAftermath::NoChanges};
                case CantDeleteDestinationFileResolution::Retry:
                    continue;
            }
        }

        while( true ) {
            const std::expected<void, Error> rc = _common_host.CreateDirectory(_dst_path, copying::g_NewDirectoryMode);
            if( rc )
                break;
            switch( m_OnCantCreateDestinationDir(rc.error(), _dst_path, _common_host) ) {
                case CantCreateDestinationDirResolution::Skip:
                    return {StepResult::Skipped, SourceItemAftermath::NoChanges};
                case CantCreateDestinationDirResolution::Stop:
                    return {StepResult::Stop, SourceItemAftermath::NoChanges};
                case CantCreateDestinationDirResolution::Retry:
                    continue;
            }
        }

        dst_dir_is_dummy = true;
    }

    if( dst_exists ) {
        // Destination file already exists.
        const auto case_renaming =
            !_common_host.IsCaseSensitiveAtPath(_dst_path) && LowercaseEqual(_dst_path, _src_path);
        if( !case_renaming ) {
            VFSStat src_stat;
            while( true ) {
                const std::expected<VFSStat, Error> exp_src_stat = _common_host.Stat(_src_path, VFSFlags::F_NoFollow);
                if( exp_src_stat ) {
                    src_stat = *exp_src_stat;
                    break;
                }
                switch( m_OnCantAccessSourceItem(exp_src_stat.error(), _src_path, _common_host) ) {
                    case CantAccessSourceItemResolution::Skip:
                        return {StepResult::Skipped, SourceItemAftermath::NoChanges};
                    case CantAccessSourceItemResolution::Stop:
                        return {StepResult::Stop, SourceItemAftermath::NoChanges};
                    case CantAccessSourceItemResolution::Retry:
                        continue;
                }
            }

            bool keep_both = false;
            if( !dst_dir_is_dummy ) {
                // renaming into _dst_path will erase it. need to ask user what to do
                const auto res =
                    m_OnRenameDestinationAlreadyExists(src_stat.SysStat(), dst_stat_buffer.SysStat(), _dst_path);
                switch( res ) {
                    case RenameDestExistsResolution::Skip:
                        return {StepResult::Skipped, SourceItemAftermath::NoChanges};
                    case RenameDestExistsResolution::OverwriteOld:
                        if( !copying::EntryIsOlder(dst_stat_buffer, src_stat) )
                            return {StepResult::Skipped, SourceItemAftermath::NoChanges};
                        [[fallthrough]];
                    case RenameDestExistsResolution::Overwrite:
                        break;
                    case RenameDestExistsResolution::KeepBoth: {
                        const std::string orig_dst{std::string_view{_dst_path}};
                        _new_dst_callback();
                        if( IsStopped() || _dst_path == orig_dst )
                            return {StepResult::Stop, SourceItemAftermath::NoChanges};
                        keep_both = true;
                        break;
                    }
                    default:
                        return {StepResult::Stop, SourceItemAftermath::NoChanges};
                }
            }

            if( !keep_both ) {
                // copy attributes and sentence the source to death

                if( m_Options.copy_file_times && m_DestinationHost->Features() & vfs::HostFeatures::SetTimes ) {
                    // TODO: currently silently ignoring the result of chtime, that's wrong
                    // NOLINTBEGIN(bugprone-unused-return-value)
                    m_DestinationHost->SetTimes(_dst_path,
                                                src_stat.btime.tv_sec,
                                                src_stat.mtime.tv_sec,
                                                src_stat.ctime.tv_sec,
                                                src_stat.atime.tv_sec);
                    // NOLINTEND(bugprone-unused-return-value)
                }

                if( m_Options.copy_unix_owners && m_DestinationHost->Features() & vfs::HostFeatures::SetOwnership ) {
                    // TODO: currently silently ignoring the result of chown, that's wrong
                    // NOLINTBEGIN(bugprone-unused-return-value)
                    m_DestinationHost->SetOwnership(_dst_path, src_stat.uid, src_stat.gid);
                    // NOLINTEND(bugprone-unused-return-value)
                }

                if( m_Options.copy_unix_flags && m_DestinationHost->Features() & vfs::HostFeatures::SetPermissions ) {
                    // TODO: currently silently ignoring the result of chmod, that's wrong
                    // NOLINTBEGIN(bugprone-unused-return-value)
                    m_DestinationHost->SetPermissions(_dst_path, src_stat.mode);
                    // NOLINTEND(bugprone-unused-return-value)
                }

                return {StepResult::Ok, SourceItemAftermath::NeedsToBeDeleted};
            }
        }
    }

    // do rename itself
    while( true ) {
        const std::expected<void, Error> rc = _common_host.Rename(_src_path, _dst_path);
        if( rc )
            break;
        switch( m_OnDestinationFileWriteError(rc.error(), _dst_path, _common_host) ) {
            case DestinationFileWriteErrorResolution::Skip:
                return {StepResult::Skipped, SourceItemAftermath::NoChanges};
            case DestinationFileWriteErrorResolution::Stop:
                return {StepResult::Stop, SourceItemAftermath::NoChanges};
            case DestinationFileWriteErrorResolution::Retry:
                continue;
        }
    }

    return {StepResult::Ok, SourceItemAftermath::Moved};
}

CopyingJob::StepResult CopyingJob::RenameNativeFile(vfs::NativeHost &_native_host,
                                                    const std::string &_src_path,
                                                    const std::string &_dst_path,
                                                    const RequestNonexistentDst &_new_dst_callback) const
{
    auto &io = routedio::RoutedIO::Default;

    // check if destination file already exist
    struct stat dst_stat_buffer;
    if( io.lstat(_dst_path.c_str(), &dst_stat_buffer) != -1 ) {
        // Destination file already exists.
        // Check if destination and source paths reference the same file. In this case,
        // silently rename the file.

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

        if( src_stat_buffer.st_dev != dst_stat_buffer.st_dev || src_stat_buffer.st_ino != dst_stat_buffer.st_ino ) {
            // files are different, so renaming into _dst_path will erase it.
            // need to ask user what to do
            const auto res = m_OnRenameDestinationAlreadyExists(src_stat_buffer, dst_stat_buffer, _dst_path);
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
                    break;
                default:
                    return StepResult::Stop;
            }
        }
    }

    // do the rename itself
    while( true ) {
        const int rc = io.rename(_src_path.c_str(), _dst_path.c_str());
        if( rc == 0 )
            break;
        const Error error{Error::POSIX, errno};
        if( const auto src_locked = IsNativeLockedItemNoFollow(error, _src_path),
            dst_locked = IsNativeLockedItemNoFollow(error, _dst_path);
            src_locked || dst_locked ) {
            const auto locked_path = src_locked ? _src_path : _dst_path;
            switch( m_OnCantRenameLockedItem(error, locked_path, _native_host) ) {
                case LockedItemResolution::Unlock: {
                    const auto step_result = UnlockNativeItemNoFollow(locked_path, _native_host);
                    if( step_result == StepResult::Ok )
                        continue;
                    else
                        return step_result;
                }
                case LockedItemResolution::Retry:
                    continue;
                case LockedItemResolution::Skip:
                    return StepResult::Skipped;
                case LockedItemResolution::Stop:
                    return StepResult::Stop;
            }
        }
        switch( m_OnDestinationFileWriteError(error, _dst_path, _native_host) ) {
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

CopyingJob::StepResult CopyingJob::RenameVFSFile(VFSHost &_common_host,
                                                 const std::string &_src_path,
                                                 const std::string &_dst_path,
                                                 const RequestNonexistentDst &_new_dst_callback) const
{
    // check if destination file already exist
    if( const std::expected<VFSStat, Error> dst_stat_buffer = _common_host.Stat(_dst_path, VFSFlags::F_NoFollow) ) {
        // Destination file already exists.

        VFSStat src_stat_buffer;
        while( true ) {
            const std::expected<VFSStat, Error> exp_stat = _common_host.Stat(_src_path, VFSFlags::F_NoFollow);
            if( exp_stat ) {
                src_stat_buffer = *exp_stat;
                break;
            }
            switch( m_OnCantAccessSourceItem(exp_stat.error(), _src_path, _common_host) ) {
                case CantAccessSourceItemResolution::Skip:
                    return StepResult::Skipped;
                case CantAccessSourceItemResolution::Stop:
                    return StepResult::Stop;
                case CantAccessSourceItemResolution::Retry:
                    continue;
            }
        }

        // renaming into _dst_path will erase it. need to ask user what to do
        const auto res =
            m_OnRenameDestinationAlreadyExists(src_stat_buffer.SysStat(), dst_stat_buffer->SysStat(), _dst_path);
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
                break;
            default:
                return StepResult::Stop;
        }
    }

    // do rename itself
    while( true ) {
        const std::expected<void, Error> rc = _common_host.Rename(_src_path, _dst_path);
        if( rc )
            break;
        switch( m_OnDestinationFileWriteError(rc.error(), _dst_path, _common_host) ) {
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

void CopyingJob::ClearSourceItems()
{
    std::vector<VFSHostPtr> unique_hosts;
    std::vector<VFSHost::WriteBatchGuard> batches;
    for( const unsigned int index : m_SourceItemsToDelete ) {
        auto host_ptr = m_SourceItems.ItemHost(index).shared_from_this();
        if( std::ranges::find(unique_hosts, host_ptr) == unique_hosts.end() ) {
            unique_hosts.push_back(host_ptr);
            batches.emplace_back(std::move(host_ptr));
        }
    }

    for( const unsigned int index : std::ranges::reverse_view(m_SourceItemsToDelete) ) {
        const auto mode = m_SourceItems.ItemMode(index);
        auto &host = m_SourceItems.ItemHost(index);
        const auto source_path = m_SourceItems.ComposeFullPath(index);

        ClearSourceItem(source_path, mode, host);

        if( BlockIfPaused(); IsStopped() )
            return;
    }

    for( size_t i = 0; i < batches.size(); ++i ) {
        if( const auto rc = batches[i].Commit([this] { return IsStopped(); }); !rc ) {
            if( !IsStopped() )
                std::ignore = m_OnCantDeleteSourceItem(rc.error(), "/", *unique_hosts[i]);
            Stop();
            return;
        }
    }
}

void CopyingJob::ClearSourceItem(const std::string &_path, mode_t _mode, VFSHost &_host)
{
    while( true ) {
        const auto is_dir = S_ISDIR(_mode);
        const std::expected<void, Error> rc = is_dir ? _host.RemoveDirectory(_path) : _host.Unlink(_path);

        if( rc )
            break;

        if( _host.IsNativeFS() && IsNativeLockedItemNoFollow(rc.error(), _path) ) {
            switch( m_OnCantDeleteLockedItem(rc.error(), _path, _host) ) {
                case LockedItemResolution::Unlock:
                    switch( UnlockNativeItemNoFollow(_path, dynamic_cast<VFSNativeHost &>(_host)) ) {
                        case StepResult::Ok:
                            continue;
                        case StepResult::Skipped:
                            return;
                        case StepResult::Stop:
                            Stop();
                            return;
                    }
                case LockedItemResolution::Retry:
                    continue;
                case LockedItemResolution::Skip:
                    return;
                case LockedItemResolution::Stop:
                    Stop();
                    return;
            }
        }
        switch( m_OnCantDeleteSourceItem(rc.error(), _path, _host) ) {
            case CantDeleteSourceFileResolution::Skip:
                return;
            case CantDeleteSourceFileResolution::Stop:
                Stop();
                return;
            case CantDeleteSourceFileResolution::Retry:
                continue;
        }
    }
}

CopyingJob::StepResult CopyingJob::VerifyCopiedFile(const copying::ChecksumExpectation &_exp, bool &_matched)
{
    _matched = false;
    VFSFilePtr file;
    if( const std::expected<VFSFilePtr, Error> exp_file = m_DestinationHost->CreateFile(_exp.destination_path) ) {
        file = *exp_file;
    }
    else {
        switch( m_OnDestinationFileReadError(exp_file.error(), _exp.destination_path, *m_DestinationHost) ) {
            case DestinationFileReadErrorResolution::Skip:
                return StepResult::Skipped;
            case DestinationFileReadErrorResolution::Stop:
                return StepResult::Stop;
        }
    }

    const auto open_flags = VFSFlags::OF_Read | VFSFlags::OF_ShLock |
                            ((m_Options.disable_system_caches || m_IsDestinationHostNative) ? VFSFlags::OF_NoCache : 0);
    if( const std::expected<void, Error> rc = file->Open(open_flags); !rc )
        switch( m_OnDestinationFileReadError(rc.error(), _exp.destination_path, *m_DestinationHost) ) {
            case DestinationFileReadErrorResolution::Skip:
                return StepResult::Skipped;
            case DestinationFileReadErrorResolution::Stop:
                return StepResult::Stop;
        }

    base::Hash hash(base::Hash::XXH3_128, m_ChecksumSeed);

    const std::expected<uint64_t, Error> sz = file->Size();
    if( !sz ) {
        switch( m_OnDestinationFileReadError(sz.error(), _exp.destination_path, *m_DestinationHost) ) {
            case DestinationFileReadErrorResolution::Skip:
                return StepResult::Skipped;
            case DestinationFileReadErrorResolution::Stop:
                return StepResult::Stop;
        }
    }
    uint64_t szleft = *sz;
    const uint64_t buf_sz = m_BufferSize;
    uint8_t *cur_buf = m_Buffers[0].get();
    uint8_t *next_buf = m_Buffers[1].get();

    const auto handle_read_error = [&](const std::expected<size_t, Error> &_r) -> StepResult {
        const Error err = _r ? Error{Error::POSIX, EIO} : _r.error();
        switch( m_OnDestinationFileReadError(err, _exp.destination_path, *m_DestinationHost) ) {
            case DestinationFileReadErrorResolution::Skip:
                return StepResult::Skipped;
            case DestinationFileReadErrorResolution::Stop:
                return StepResult::Stop;
        }
        return StepResult::Stop;
    };

    if( szleft > 0 ) {
        if( BlockIfPaused(); IsStopped() )
            return StepResult::Stop;

        const size_t first_req = static_cast<size_t>(std::min(szleft, buf_sz));
        const std::expected<size_t, Error> first_r = file->Read(cur_buf, first_req);
        if( !first_r || *first_r == 0 || *first_r > first_req )
            return handle_read_error(first_r);

        size_t cur_len = *first_r;
        szleft -= cur_len;

        // Overlap reading the next buffer on m_IOGroup concurrently with XXH3-128 hashing of the
        // current buffer; small single-chunk files stay completely synchronous on the job thread.
        while( cur_len > 0 ) {
            if( BlockIfPaused(); IsStopped() )
                return StepResult::Stop;

            const bool prefetch_next = (szleft > 0);
            const size_t next_req = prefetch_next ? static_cast<size_t>(std::min(szleft, buf_sz)) : 0;
            std::expected<size_t, Error> next_r;
            if( prefetch_next ) {
                m_IOGroup.Run([&file, next_buf, next_req, &next_r] { next_r = file->Read(next_buf, next_req); });
            }

            hash.Feed(cur_buf, cur_len);

            if( prefetch_next ) {
                m_IOGroup.Wait();
                if( !next_r || *next_r == 0 || *next_r > next_req )
                    return handle_read_error(next_r);
                cur_len = *next_r;
                szleft -= cur_len;
                std::swap(cur_buf, next_buf);
            }
            else {
                cur_len = 0;
            }
        }
    }
    std::ignore = file->Close();

    _matched = _exp == hash.Final();
    return StepResult::Ok;
}

void CopyingJob::SetStage(enum Stage _stage)
{
    if( m_Stage != _stage ) {
        m_Stage = _stage;
        m_OnStageChanged();
    }
}

const std::vector<VFSListingItem> &CopyingJob::SourceItems() const noexcept
{
    return m_VFSListingItems;
}

const std::string &CopyingJob::DestinationPath() const noexcept
{
    return m_DestinationPath;
}

const CopyingOptions &CopyingJob::Options() const noexcept
{
    return m_Options;
}

bool CopyingJob::IsCacheableDevId(const dev_t _dev) const noexcept
{
    if( _dev == 0 )
        return false;
    return std::ranges::find(m_AmbiguousDevIds, _dev) == m_AmbiguousDevIds.end();
}

std::shared_ptr<const utility::NativeFileSystemInfo> CopyingJob::VolumeInfoForDev(const dev_t _dev, const int _fd) const
{
    const bool cacheable = IsCacheableDevId(_dev);
    if( cacheable ) {
        for( const auto &[cached_dev, cached_info] : m_VolumeInfoCache )
            if( cached_dev == _dev )
                return cached_info;
    }

    if( !m_NativeFSManager )
        return nullptr;
    auto info = m_NativeFSManager->VolumeFromFD(_fd);
    if( info && cacheable && info->basic.dev_id == _dev )
        m_VolumeInfoCache.emplace_back(_dev, info);
    return info;
}

std::shared_ptr<const utility::NativeFileSystemInfo> CopyingJob::VolumeInfoForDevPath(const dev_t _dev,
                                                                                      const std::string &_path) const
{
    const bool cacheable = IsCacheableDevId(_dev);
    if( cacheable ) {
        for( const auto &[cached_dev, cached_info] : m_VolumeInfoCache )
            if( cached_dev == _dev )
                return cached_info;
    }

    if( !m_NativeFSManager )
        return nullptr;
    auto info = m_NativeFSManager->VolumeFromPath(_path);
    if( info && cacheable && info->basic.dev_id == _dev )
        m_VolumeInfoCache.emplace_back(_dev, info);
    return info;
}

} // namespace nc::ops
