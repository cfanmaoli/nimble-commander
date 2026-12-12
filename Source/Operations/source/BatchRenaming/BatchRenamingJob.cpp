// Copyright (C) 2017-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "BatchRenamingJob.h"
#include <RoutedIO/RoutedIO.h>
#include <Utility/PathManip.h>
#include <Utility/StringExtras.h>
#include <algorithm>
#include <atomic>
#include <fmt/format.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/stat.h>
#include <unistd.h>

namespace nc::ops {

namespace {

bool PathsMatch(std::string_view _a, std::string_view _b, bool _case_sensitive)
{
    return _case_sensitive ? (_a == _b) : LowercaseEqual(_a, _b);
}

std::string BuildBatchTempPath(const std::string &_src_path, uint64_t _nonce, size_t _idx)
{
    const std::string_view parent_sv = utility::PathManip::Parent(_src_path);
    std::string parent{parent_sv};
    if( parent.empty() )
        parent = "/";
    else if( parent.back() != '/' )
        parent.push_back('/');
    return fmt::format("{}.nc.batchtmp.{}.{:x}.{}", parent, static_cast<int>(::getpid()), _nonce, _idx);
}

} // namespace

BatchRenamingJob::BatchRenamingJob(std::vector<std::string> _src_paths,
                                   std::vector<std::string> _dst_paths,
                                   std::shared_ptr<VFSHost> _vfs)
    : m_Source(std::move(_src_paths)), m_Destination(std::move(_dst_paths)), m_VFS(_vfs)
{
    assert(m_Source.size() == m_Destination.size());
    Statistics().SetPreferredSource(Statistics::SourceType::Items);
}

BatchRenamingJob::~BatchRenamingJob() = default;

void BatchRenamingJob::Perform()
{
    const size_t n = m_Source.size();
    Statistics().CommitEstimated(Statistics::SourceType::Items, n);
    if( n == 0 )
        return;

    VFSHost::WriteBatchGuard batch(m_VFS);

    const bool case_sensitive = m_VFS->IsCaseSensitiveAtPath(m_Source.front());

    std::vector<uint8_t> done(n, 0);
    std::vector<size_t> active_indices;
    active_indices.reserve(n);
    for( size_t i = 0; i < n; ++i ) {
        if( m_Source[i] == m_Destination[i] ) {
            Statistics().CommitProcessed(Statistics::SourceType::Items, 1);
            done[i] = 1;
            continue;
        }
        active_indices.push_back(i);
    }

    // For shift chains (a->b, b->c) and swap cycles (a->b, b->a):
    // If m_Destination[i] matches m_Source[j] (for j != i), item j currently occupies item i's target,
    // so j must vacate its source path before i moves into it (edge: j -> i, meaning j runs before i).
    std::vector<ssize_t> must_precede(n, -1); // must_precede[j] = i means j must run before i
    std::vector<ssize_t> depends_on(n, -1);   // depends_on[i] = j means i waits for j to vacate src[j]
    for( const size_t i : active_indices ) {
        if( PathsMatch(m_Source[i], m_Destination[i], case_sensitive) )
            continue; // case-only rename of itself
        for( const size_t j : active_indices ) {
            if( i == j || PathsMatch(m_Source[j], m_Destination[j], case_sensitive) )
                continue;
            if( PathsMatch(m_Destination[i], m_Source[j], case_sensitive) ) {
                if( must_precede[j] == -1 && depends_on[i] == -1 ) {
                    must_precede[j] = static_cast<ssize_t>(i);
                    depends_on[i] = static_cast<ssize_t>(j);
                }
                break;
            }
        }
    }

    // 1. Execute all acyclic chains & standalone items in topological order (roots have depends_on == -1).
    // Wait: in edge j -> i ("j runs before i"), roots that have NO blocker are nodes j with must_precede[j] == -1?
    // Let's check: 0: a->b, 1: b->c.
    // dst[0] == b == src[1] => 1 must run before 0!
    // Does anything block 1 (b->c)? Only if dst[1] (c) == src[k]. Nobody owns c!
    // So 1 is unblocked (depends_on[1] == -1)! 0 depends on 1 (depends_on[0] == 1)!
    // Therefore: unblocked items are those with depends_on[idx] == -1!
    // Once 1 runs, it unblocks must_precede[1] == 0!
    std::vector<uint8_t> scheduled(n, 0);
    std::vector<size_t> ordered_acyclic;
    ordered_acyclic.reserve(active_indices.size());
    for( const size_t idx : active_indices ) {
        if( scheduled[idx] != 0 || depends_on[idx] != -1 )
            continue;
        size_t cur = idx;
        while( true ) {
            scheduled[cur] = 1;
            ordered_acyclic.push_back(cur);
            const ssize_t next = must_precede[cur];
            if( next < 0 || scheduled[static_cast<size_t>(next)] != 0 )
                break;
            cur = static_cast<size_t>(next);
        }
    }

    for( const size_t idx : ordered_acyclic ) {
        if( BlockIfPaused(); IsStopped() )
            return;
        std::ignore = RenameSingle(m_Source[idx], m_Destination[idx], m_Destination[idx]);
        done[idx] = 1;
    }

    // 2. Any remaining active items have depends_on[idx] != -1 and form disjoint simple cycles.
    static std::atomic<uint64_t> s_BatchSeq{1};
    for( const size_t start_idx : active_indices ) {
        if( done[start_idx] != 0 )
            continue;
        if( BlockIfPaused(); IsStopped() )
            return;

        // Collect cycle: start_idx -> must_precede[start_idx] -> ... -> start_idx
        // Note: along must_precede, cur occupies next's destination (src[cur] == dst[next]),
        // so once start_idx is staged to temp_path (vacating src[start_idx]), the item whose
        // destination is src[start_idx] is must_precede[start_idx]!
        std::vector<size_t> cycle;
        size_t cur = start_idx;
        while( done[cur] == 0 && std::ranges::find(cycle, cur) == cycle.end() ) {
            cycle.push_back(cur);
            const ssize_t next = must_precede[cur];
            if( next < 0 )
                break;
            cur = static_cast<size_t>(next);
        }

        if( cycle.size() < 2 ) {
            std::ignore = RenameSingle(m_Source[start_idx], m_Destination[start_idx], m_Destination[start_idx]);
            done[start_idx] = 1;
            continue;
        }

        // Stage pivot = cycle[0]: m_Source[pivot] -> temp_path
        const size_t pivot = cycle[0];
        std::string temp_path;
        bool staged = false;
        while( !IsStopped() ) {
            const uint64_t nonce =
                (static_cast<uint64_t>(::arc4random()) << 32) | static_cast<uint64_t>(s_BatchSeq.fetch_add(1));
            temp_path = BuildBatchTempPath(m_Source[pivot], nonce, pivot);
            const auto stage_rc = TryExclusiveOrSameInodeRename(m_Source[pivot], temp_path);
            if( stage_rc ) {
                staged = true;
                break;
            }
            if( stage_rc.error() == Error{Error::POSIX, EEXIST} )
                continue; // extremely unlikely temp collision; regenerate nonce

            switch( m_OnRenameError(stage_rc.error(), m_Destination[pivot], *m_VFS) ) {
                case RenameErrorResolution::Skip:
                    for( const size_t c_idx : cycle ) {
                        Statistics().CommitSkipped(Statistics::SourceType::Items, 1);
                        done[c_idx] = 1;
                    }
                    break;
                case RenameErrorResolution::Stop:
                    Stop();
                    break;
                case RenameErrorResolution::Retry:
                    continue;
            }
            break;
        }

        if( !staged ) {
            if( IsStopped() )
                return;
            continue;
        }

        // Now m_Source[pivot] is free! Move cycle[1], cycle[2], ..., cycle[m-1] in order:
        // cycle[1]'s destination is m_Source[pivot] (free), freeing m_Source[cycle[1]] for cycle[2], etc.
        size_t completed_in_cycle = 0;
        bool cycle_aborted = false;
        for( size_t step = 1; step < cycle.size(); ++step ) {
            if( BlockIfPaused(); IsStopped() ) {
                cycle_aborted = true;
                break;
            }
            const size_t c_idx = cycle[step];
            if( !RenameSingle(m_Source[c_idx], m_Destination[c_idx], m_Destination[c_idx]) ) {
                done[c_idx] = 1; // RenameSingle already committed Skipped (or called Stop)
                cycle_aborted = true;
                break;
            }
            done[c_idx] = 1;
            completed_in_cycle = step;
        }

        if( !cycle_aborted ) {
            if( BlockIfPaused(); IsStopped() ) {
                cycle_aborted = true;
            }
            else if( RenameSingle(temp_path, m_Destination[pivot], m_Destination[pivot]) ) {
                done[pivot] = 1;
            }
            else {
                done[pivot] = 1; // RenameSingle already committed Skipped (or called Stop)
                cycle_aborted = true;
            }
        }

        if( cycle_aborted ) {
            // Roll back in reverse so temp_path never remains stranded on disk.
            bool rollback_ok = true;
            for( size_t step = completed_in_cycle; step >= 1; --step ) {
                const size_t c_idx = cycle[step];
                if( !m_VFS->Rename(m_Destination[c_idx], m_Source[c_idx]) ) {
                    rollback_ok = false;
                    break;
                }
            }
            if( rollback_ok )
                std::ignore = m_VFS->Rename(temp_path, m_Source[pivot]);

            if( done[pivot] == 0 ) {
                if( !IsStopped() )
                    Statistics().CommitSkipped(Statistics::SourceType::Items, 1);
                done[pivot] = 1;
            }
            for( size_t step = completed_in_cycle + 1; step < cycle.size(); ++step ) {
                if( done[cycle[step]] == 0 ) {
                    if( !IsStopped() )
                        Statistics().CommitSkipped(Statistics::SourceType::Items, 1);
                    done[cycle[step]] = 1;
                }
            }
            if( IsStopped() )
                return;
        }
    }

    if( BlockIfPaused(); IsStopped() )
        return;

    if( const auto rc = batch.Commit([this] { return IsStopped(); }); !rc ) {
        if( !IsStopped() ) {
            const std::string report_path = m_Destination.empty() ? std::string{"/"} : m_Destination.front();
            std::ignore = m_OnRenameError(rc.error(), report_path, *m_VFS);
        }
        Stop();
    }
}

std::expected<void, Error> BatchRenamingJob::TryExclusiveOrSameInodeRename(const std::string &_src,
                                                                           const std::string &_dst) const
{
    auto &io = routedio::RoutedIO::Default;
    const bool is_native = m_VFS->IsNativeFS();

    if( is_native && !io.isrouted() ) {
        if( ::renamex_np(_src.c_str(), _dst.c_str(), RENAME_EXCL) == 0 )
            return {};
        const int err = errno;
        if( err == EEXIST ) {
            // Allow case-only rename ONLY on a case-insensitive filesystem when _src and _dst
            // resolve via lstat to the exact same (st_dev, st_ino).
            if( !m_VFS->IsCaseSensitiveAtPath(_dst) && LowercaseEqual(_src, _dst) ) {
                struct stat src_st{};
                struct stat dst_st{};
                if( ::lstat(_src.c_str(), &src_st) == 0 && ::lstat(_dst.c_str(), &dst_st) == 0 &&
                    src_st.st_dev == dst_st.st_dev && src_st.st_ino == dst_st.st_ino ) {
                    if( ::rename(_src.c_str(), _dst.c_str()) == 0 )
                        return {};
                    return std::unexpected(Error{Error::POSIX, errno});
                }
            }
            return std::unexpected(Error{Error::POSIX, EEXIST});
        }
        if( err != ENOTSUP && err != EINVAL )
            return std::unexpected(Error{Error::POSIX, err});
        // Fall through on filesystems that do not support RENAME_EXCL (e.g. legacy network/FAT mounts).
    }

    if( is_native ) {
        struct stat dst_st{};
        if( io.lstat(_dst.c_str(), &dst_st) == 0 ) {
            bool same_inode_case_rename = false;
            if( !m_VFS->IsCaseSensitiveAtPath(_dst) && LowercaseEqual(_src, _dst) ) {
                struct stat src_st{};
                if( io.lstat(_src.c_str(), &src_st) == 0 && src_st.st_dev == dst_st.st_dev &&
                    src_st.st_ino == dst_st.st_ino ) {
                    same_inode_case_rename = true;
                }
            }
            if( !same_inode_case_rename )
                return std::unexpected(Error{Error::POSIX, EEXIST});
        }
        return m_VFS->Rename(_src, _dst);
    }

    if( const auto dst_st = m_VFS->Stat(_dst, VFSFlags::F_NoFollow) ) {
        bool allow_case_rename = !m_VFS->IsCaseSensitiveAtPath(_dst) && LowercaseEqual(_src, _dst);
        if( allow_case_rename && dst_st->meaning.inode ) {
            const auto src_st = m_VFS->Stat(_src, VFSFlags::F_NoFollow);
            if( !src_st || !src_st->meaning.inode || src_st->dev != dst_st->dev || src_st->inode != dst_st->inode )
                allow_case_rename = false;
        }
        if( !allow_case_rename )
            return std::unexpected(Error{Error::POSIX, EEXIST});
    }

    return m_VFS->Rename(_src, _dst);
}

bool BatchRenamingJob::RenameSingle(const std::string &_src,
                                    const std::string &_dst,
                                    const std::string &_error_report_path)
{
    if( _src == _dst ) {
        Statistics().CommitProcessed(Statistics::SourceType::Items, 1);
        return true;
    }

    while( true ) {
        const std::expected<void, Error> rc = TryExclusiveOrSameInodeRename(_src, _dst);
        if( rc )
            break;

        switch( m_OnRenameError(rc.error(), _error_report_path, *m_VFS) ) {
            case RenameErrorResolution::Skip:
                Statistics().CommitSkipped(Statistics::SourceType::Items, 1);
                return false;
            case RenameErrorResolution::Stop:
                Stop();
                return false;
            case RenameErrorResolution::Retry:
                continue;
        }
    }

    Statistics().CommitProcessed(Statistics::SourceType::Items, 1);
    return true;
}

} // namespace nc::ops
