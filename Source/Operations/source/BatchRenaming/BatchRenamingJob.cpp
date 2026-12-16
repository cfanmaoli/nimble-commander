// Copyright (C) 2017-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "BatchRenamingJob.h"
#include <RoutedIO/RoutedIO.h>
#include <Utility/PathManip.h>
#include <Utility/StringExtras.h>
#include <VFS/Native.h>
#include <ankerl/unordered_dense.h>
#include <algorithm>
#include <atomic>
#include <deque>
#include <fmt/format.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/stat.h>
#include <CoreFoundation/CoreFoundation.h>
#include <Base/CFPtr.h>
#include <unistd.h>

namespace nc::ops {

namespace {

std::string NormalizeKeyForPath(const std::string &_path, bool _case_sensitive)
{
    if( _case_sensitive )
        return _path;
    bool pure_ascii = true;
    for( const char ch : _path ) {
        if( static_cast<unsigned char>(ch) >= 0x80u ) {
            pure_ascii = false;
            break;
        }
    }
    if( pure_ascii ) {
        std::string out = _path;
        for( char &ch : out ) {
            if( ch >= 'A' && ch <= 'Z' )
                ch = static_cast<char>(ch + ('a' - 'A'));
        }
        return out;
    }
    const auto cf_raw =
        base::CFPtr<CFStringRef>::adopt(CFStringCreateWithBytes(kCFAllocatorDefault,
                                                                reinterpret_cast<const UInt8 *>(_path.data()),
                                                                static_cast<CFIndex>(_path.size()),
                                                                kCFStringEncodingUTF8,
                                                                false));
    if( !cf_raw )
        return _path;
    const auto cf_mut =
        base::CFPtr<CFMutableStringRef>::adopt(CFStringCreateMutableCopy(kCFAllocatorDefault, 0, cf_raw.get()));
    if( !cf_mut )
        return _path;
    CFStringFold(cf_mut.get(), kCFCompareCaseInsensitive, nullptr);
    CFStringNormalize(cf_mut.get(), kCFStringNormalizationFormC);
    const CFIndex max_utf8 =
        CFStringGetMaximumSizeForEncoding(CFStringGetLength(cf_mut.get()), kCFStringEncodingUTF8) + 1;
    std::string out(static_cast<size_t>(max_utf8), '\0');
    if( CFStringGetCString(cf_mut.get(), out.data(), max_utf8, kCFStringEncodingUTF8) ) {
        if( const auto nul = out.find('\0'); nul != std::string::npos )
            out.resize(nul);
        return out;
    }
    return _path;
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

    // Cache case-sensitivity per parent directory so multi-volume/multi-folder batches stay accurate and O(1).
    ankerl::unordered_dense::map<std::string, bool> parent_cs_cache;
    auto is_case_sensitive = [&](const std::string &_path) -> bool {
        std::string parent{utility::PathManip::Parent(_path)};
        if( parent.empty() )
            parent = "/";
        if( const auto it = parent_cs_cache.find(parent); it != parent_cs_cache.end() )
            return it->second;
        const bool cs = m_VFS->IsCaseSensitiveAtPath(_path);
        parent_cs_cache.emplace(std::move(parent), cs);
        return cs;
    };

    std::vector<uint8_t> done(n, 0);
    std::vector<size_t> active_indices;
    active_indices.reserve(n);
    std::vector<std::string> src_keys(n);
    std::vector<std::string> dst_keys(n);

    for( size_t i = 0; i < n; ++i ) {
        if( m_Source[i] == m_Destination[i] ) {
            Statistics().CommitProcessed(Statistics::SourceType::Items, 1);
            done[i] = 1;
            continue;
        }
        const bool src_cs = is_case_sensitive(m_Source[i]);
        const bool dst_cs = is_case_sensitive(m_Destination[i]);
        src_keys[i] = NormalizeKeyForPath(m_Source[i], src_cs);
        dst_keys[i] = NormalizeKeyForPath(m_Destination[i], dst_cs);
        active_indices.push_back(i);
    }

    // Build an O(N) dependency graph supporting arbitrary fan-in (handles chains, swap cycles,
    // lollipop graphs like a->b, b->c, c->b, and duplicate targets cleanly without dropping edges):
    // If dst_key[i] == src_key[j] (for j != i, and neither is a case-only self-rename), then j
    // occupies i's target and MUST vacate src[j] before i can run -> edge (j -> i).
    ankerl::unordered_dense::map<std::string_view, size_t> owner_by_src;
    owner_by_src.reserve(active_indices.size());
    for( const size_t j : active_indices ) {
        if( src_keys[j] == dst_keys[j] )
            continue; // case-only rename of itself
        owner_by_src.emplace(src_keys[j], j);
    }

    std::vector<std::vector<size_t>> dependents(n); // dependents[j] = all i waiting for j to vacate src[j]
    std::vector<ssize_t> blocker(n, -1);            // blocker[i] = j whose src[j] equals dst[i]
    std::vector<size_t> in_degree(n, 0);
    for( const size_t i : active_indices ) {
        if( src_keys[i] == dst_keys[i] )
            continue;
        if( const auto it = owner_by_src.find(dst_keys[i]); it != owner_by_src.end() && it->second != i ) {
            const size_t j = it->second;
            blocker[i] = static_cast<ssize_t>(j);
            dependents[j].push_back(i);
            in_degree[i] = 1;
        }
    }

    // 1. Kahn topological pass executes every unblocked item and every acyclic chain first.
    std::deque<size_t> ready;
    for( const size_t idx : active_indices ) {
        if( in_degree[idx] == 0 )
            ready.push_back(idx);
    }

    auto drain_ready = [&]() -> bool {
        while( !ready.empty() ) {
            const size_t idx = ready.front();
            ready.pop_front();
            if( done[idx] != 0 )
                continue;
            if( BlockIfPaused(); IsStopped() )
                return false;
            std::ignore = RenameSingle(m_Source[idx], m_Destination[idx], m_Destination[idx]);
            done[idx] = 1;
            for( const size_t dep : dependents[idx] ) {
                if( done[dep] == 0 && in_degree[dep] > 0 ) {
                    --in_degree[dep];
                    if( in_degree[dep] == 0 )
                        ready.push_back(dep);
                }
            }
        }
        return true;
    };

    if( !drain_ready() )
        return;

    // 2. Remaining undone items all have blocker[i] >= 0 (functional graph: out-degree 1 along
    // `blocker`). Walk `blocker` links to extract each pure cycle first; after resolving a cycle,
    // drain any lollipop tails that depended on nodes inside the cycle!
    static std::atomic<uint64_t> s_BatchSeq{1};
    for( const size_t start_idx : active_indices ) {
        if( done[start_idx] != 0 )
            continue;
        if( BlockIfPaused(); IsStopped() )
            return;

        // Follow `blocker` pointers until we revisit a node in this walk, isolating the true cycle.
        std::vector<size_t> walk;
        ankerl::unordered_dense::map<size_t, size_t> pos_in_walk;
        size_t cur = start_idx;
        size_t cycle_start = std::numeric_limits<size_t>::max();
        while( done[cur] == 0 ) {
            if( const auto it = pos_in_walk.find(cur); it != pos_in_walk.end() ) {
                cycle_start = it->second;
                break;
            }
            pos_in_walk.emplace(cur, walk.size());
            walk.push_back(cur);
            if( blocker[cur] < 0 )
                break;
            cur = static_cast<size_t>(blocker[cur]);
        }

        if( cycle_start == std::numeric_limits<size_t>::max() ) {
            // Tail node whose blocker was already completed/skipped
            std::ignore = RenameSingle(m_Source[start_idx], m_Destination[start_idx], m_Destination[start_idx]);
            done[start_idx] = 1;
            for( const size_t dep : dependents[start_idx] ) {
                if( done[dep] == 0 && in_degree[dep] > 0 ) {
                    --in_degree[dep];
                    if( in_degree[dep] == 0 )
                        ready.push_back(dep);
                }
            }
            if( !drain_ready() )
                return;
            continue;
        }

        // walk[cycle_start..end] follows blocker[u] = v (meaning dst[u] == src[v]).
        // Reverse it so cycle[k] -> cycle[k+1] satisfies dst[cycle[k+1]] == src[cycle[k]]:
        // once cycle[0] is moved to temp_path (vacating src[cycle[0]]), cycle[1] moves into
        // src[cycle[0]], then cycle[2] moves into src[cycle[1]], ..., and finally temp_path moves
        // into dst[cycle[0]] (= src[cycle[m-1]]).
        std::vector<size_t> cycle(walk.begin() + static_cast<ptrdiff_t>(cycle_start), walk.end());
        std::ranges::reverse(cycle);

        if( cycle.size() < 2 ) {
            std::ignore = RenameSingle(m_Source[cycle[0]], m_Destination[cycle[0]], m_Destination[cycle[0]]);
            done[cycle[0]] = 1;
            continue;
        }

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
                continue;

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

        size_t completed_in_cycle = 0;
        bool cycle_aborted = false;
        for( size_t step = 1; step < cycle.size(); ++step ) {
            if( BlockIfPaused(); IsStopped() ) {
                cycle_aborted = true;
                break;
            }
            const size_t c_idx = cycle[step];
            if( !RenameSingle(m_Source[c_idx], m_Destination[c_idx], m_Destination[c_idx]) ) {
                done[c_idx] = 1;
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
                done[pivot] = 1;
                cycle_aborted = true;
            }
        }

        if( cycle_aborted ) {
            // Roll back in reverse so temp_path never remains stranded on disk. The rollback renames are
            // exclusive too: a file that appeared at an original name meanwhile must not be overwritten.
            std::vector<std::pair<Error, std::string>> rollback_failures;
            for( size_t step = completed_in_cycle; step >= 1; --step ) {
                const size_t c_idx = cycle[step];
                if( const auto rc = TryExclusiveOrSameInodeRename(m_Destination[c_idx], m_Source[c_idx]); !rc ) {
                    rollback_failures.emplace_back(rc.error(), m_Destination[c_idx]);
                    break;
                }
            }
            if( rollback_failures.empty() ) {
                if( const auto rb_rc = TryExclusiveOrSameInodeRename(temp_path, m_Source[pivot]); !rb_rc )
                    rollback_failures.emplace_back(rb_rc.error(), temp_path);
            }
            else {
                // An earlier rollback step was blocked, so m_Source[pivot] is still occupied and temp_path
                // remains stranded under its hidden staging name. Report it too for manual recovery.
                rollback_failures.emplace_back(rollback_failures.front().first, temp_path);
            }
            // Report every item that could not be put back — even after cancellation — so hidden
            // staging paths are never silently left behind.
            for( const auto &[err, blocked_path] : rollback_failures ) {
                if( m_OnRenameError(err, blocked_path, *m_VFS) == RenameErrorResolution::Stop )
                    Stop();
            }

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

        // Unblock any lollipop tails waiting on items in this cycle.
        for( const size_t c_idx : cycle ) {
            for( const size_t dep : dependents[c_idx] ) {
                if( done[dep] == 0 && in_degree[dep] > 0 ) {
                    --in_degree[dep];
                    if( in_degree[dep] == 0 )
                        ready.push_back(dep);
                }
            }
        }
        if( !drain_ready() )
            return;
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

    auto notify_native_cache = [&] {
        if( auto *const native_host = dynamic_cast<vfs::NativeHost *>(m_VFS.get()) ) {
            native_host->NotifyPathMutated(_src);
            native_host->NotifyPathMutated(_dst);
            native_host->InvalidateDirectoryCacheFor(_src);
        }
    };

    if( is_native && !io.isrouted() ) {
        if( ::renamex_np(_src.c_str(), _dst.c_str(), RENAME_EXCL) == 0 ) {
            notify_native_cache();
            return {};
        }
        const int err = errno;
        if( err == EEXIST ) {
            // Allow case-only rename ONLY on a case-insensitive filesystem when _src and _dst
            // resolve via lstat to the exact same (st_dev, st_ino).
            if( !m_VFS->IsCaseSensitiveAtPath(_dst) && LowercaseEqual(_src, _dst) ) {
                struct stat src_st{};
                struct stat dst_st{};
                if( ::lstat(_src.c_str(), &src_st) == 0 && ::lstat(_dst.c_str(), &dst_st) == 0 &&
                    src_st.st_dev == dst_st.st_dev && src_st.st_ino == dst_st.st_ino ) {
                    if( ::rename(_src.c_str(), _dst.c_str()) == 0 ) {
                        notify_native_cache();
                        return {};
                    }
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
