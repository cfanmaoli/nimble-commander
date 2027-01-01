// Copyright (C) 2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include <VFS/ColumnarListing.h>

#include "../Listing.h"
#include "../ListingInput.h"
#include "Fetching.h"
#include <Base/algo.h>
#include <RoutedIO/RoutedIO.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <fmt/format.h>
#include <functional>
#include <limits>
#include <mutex>
#include <string_view>
#include <thread>
#include <vector>

#include <dirent.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

namespace nc::vfs {

namespace {

bool IsSkipped(const std::string &_path, const std::vector<std::string> &_prefixes)
{
    for( const std::string &prefix : _prefixes ) {
        if( prefix.empty() )
            continue;
        if( prefix.back() == '/' ) {
            if( _path.starts_with(prefix) )
                return true;
        }
        else {
            if( _path == prefix || (_path.starts_with(prefix) && _path[prefix.size()] == '/') )
                return true;
        }
    }
    return false;
}

constexpr size_t kClaimBatchSize = 256;

struct WorkerChunk {
    std::vector<char> filename_arena;
    std::vector<size_t> filename_offsets{0};
    std::vector<std::string> unique_dirs;
    std::vector<uint32_t> dir_ids;
    std::vector<uint64_t> sizes;
    std::vector<uint64_t> inodes;
    std::vector<time_t> btimes;
    std::vector<time_t> mtimes;
    std::vector<time_t> ctimes;
    std::vector<time_t> atimes;
    std::vector<std::pair<size_t, time_t>> add_times;
    std::vector<uid_t> uids;
    std::vector<gid_t> gids;
    std::vector<uint32_t> unix_flags;
    std::vector<mode_t> unix_modes;
    std::vector<uint8_t> unix_types;
    std::vector<uint8_t> no_xattrs;
    size_t skipped_directories = 0;

    [[nodiscard]] size_t Count() const noexcept { return dir_ids.size(); }

    void AppendFilename(const std::string_view _name)
    {
        const size_t next_end = filename_arena.size() + _name.size() + 1;
        filename_arena.insert(filename_arena.end(), _name.begin(), _name.end());
        filename_arena.push_back('\0');
        filename_offsets.push_back(next_end);
    }

    void SetNoXAttrs(const size_t _index, const bool _value)
    {
        if( !_value )
            return;
        const size_t byte_idx = _index >> 3;
        if( byte_idx >= no_xattrs.size() )
            no_xattrs.resize(byte_idx + 1, 0);
        no_xattrs[byte_idx] |= static_cast<uint8_t>(1u << (_index & 7u));
    }
};

struct SharedState {
    alignas(128) std::atomic<size_t> claimed_items{0};
    std::atomic<size_t> active_batch_holders{0};
    std::atomic<size_t> slack_waiters{0};
    std::mutex slack_mutex;
    std::condition_variable slack_cv;

    alignas(128) std::atomic<size_t> directories{0};
    std::atomic<bool> truncated{false};
    std::atomic<bool> items_truncated{false};
    std::atomic<bool> timed_out{false};
    std::atomic<bool> cancelled{false};

    alignas(128) std::mutex queue_mutex;
    std::condition_variable queue_cv;
    std::deque<std::string> dir_queue;
    size_t active_workers = 0;
    size_t enqueued_directories = 0;
};

void ScanDirectoryIntoChunk(SharedState &_state,
                            WorkerChunk &_chunk,
                            const std::string &_dir,
                            const size_t _max_items,
                            const size_t _worker_count,
                            std::vector<std::string> &_out_subdirs,
                            const std::vector<std::string> &_skip_prefixes,
                            const std::function<bool()> &_stop_requested)
{
    std::string dir = _dir;
    if( dir.empty() || dir.back() != '/' )
        dir += '/';

    const size_t max_slack = _worker_count * kClaimBatchSize;
    const size_t near_limit = (_max_items > max_slack) ? (_max_items - max_slack) : size_t{0};

    const size_t already_claimed = _state.claimed_items.load(std::memory_order_relaxed);
    const size_t remaining_items = already_claimed < _max_items ? (_max_items - already_claimed) : size_t{0};
    // Account for transient unspent batch slack held by sibling workers plus 1 extra entry to
    // distinguish exact fit from truncation cleanly.
    const size_t slack_pad = max_slack + 1;
    const size_t fetch_cap = (remaining_items < std::numeric_limits<size_t>::max() - slack_pad)
                                 ? (remaining_items + slack_pad)
                                 : std::numeric_limits<size_t>::max();

    auto &io = routedio::RoutedIO::InterfaceForAccess(dir.c_str(), R_OK);
    int fd = routedio::RoutedIO::Direct.open(dir.c_str(), O_RDONLY | O_NONBLOCK | O_DIRECTORY | O_CLOEXEC);
    bool opened_via_helper = false;
    if( fd < 0 && (errno == EACCES || errno == EPERM) && io.isrouted() ) {
        fd = io.open(dir.c_str(), O_RDONLY | O_NONBLOCK | O_DIRECTORY | O_CLOEXEC);
        if( fd >= 0 )
            opened_via_helper = true;
    }
    if( fd < 0 )
        return;

    const auto notify_slack_waiters = [&] {
        if( _state.slack_waiters.load(std::memory_order_seq_cst) > 0 ) {
            const std::lock_guard lock{_state.slack_mutex};
            _state.slack_cv.notify_all();
        }
    };

    size_t local_budget = 0;
    bool holding_batch = false;
    const auto refund_budget = at_scope_end([&] {
        bool released = false;
        if( local_budget > 0 ) {
            _state.claimed_items.fetch_sub(local_budget, std::memory_order_seq_cst);
            local_budget = 0;
            released = true;
        }
        if( holding_batch ) {
            _state.active_batch_holders.fetch_sub(1, std::memory_order_seq_cst);
            holding_batch = false;
            released = true;
        }
        if( released )
            notify_slack_waiters();
    });

    const auto claim_one_slot = [&]() -> bool {
        if( local_budget > 0 ) {
            --local_budget;
            if( local_budget == 0 && holding_batch ) {
                _state.active_batch_holders.fetch_sub(1, std::memory_order_seq_cst);
                holding_batch = false;
                notify_slack_waiters();
            }
            return true;
        }

        size_t cur = _state.claimed_items.load(std::memory_order_acquire);
        // Fast batched claim when safely away from _max_items: 1 fetch_add per 256 items.
        if( near_limit >= kClaimBatchSize && cur <= near_limit - kClaimBatchSize ) {
            _state.active_batch_holders.fetch_add(1, std::memory_order_seq_cst);
            const size_t prev = _state.claimed_items.fetch_add(kClaimBatchSize, std::memory_order_seq_cst);
            if( prev <= _max_items && _max_items - prev >= kClaimBatchSize ) {
                local_budget = kClaimBatchSize - 1;
                holding_batch = true;
                return true;
            }
            if( prev < _max_items ) {
                const size_t granted = _max_items - prev;
                const size_t excess = kClaimBatchSize - granted;
                _state.claimed_items.fetch_sub(excess, std::memory_order_seq_cst);
                if( granted > 1 ) {
                    local_budget = granted - 1;
                    holding_batch = true;
                }
                else {
                    _state.active_batch_holders.fetch_sub(1, std::memory_order_seq_cst);
                }
                notify_slack_waiters();
                return true;
            }
            // Overshot _max_items concurrently; refund the entire batch and fall through to exact check.
            _state.claimed_items.fetch_sub(kClaimBatchSize, std::memory_order_seq_cst);
            _state.active_batch_holders.fetch_sub(1, std::memory_order_seq_cst);
            notify_slack_waiters();
            cur = _state.claimed_items.load(std::memory_order_acquire);
        }

        // Exact 1-by-1 claiming near _max_items: never declare truncation while any sibling worker
        // still holds unspent batch slack that could be refunded, and sleep on slack_cv instead of
        // busy-spinning if a sibling still holds slack.
        while( true ) {
            if( _state.items_truncated.load(std::memory_order_acquire) )
                return false;
            if( cur >= _max_items ) {
                if( _state.active_batch_holders.load(std::memory_order_seq_cst) == 0 ) {
                    cur = _state.claimed_items.load(std::memory_order_seq_cst);
                    if( cur >= _max_items ) {
                        _state.truncated.store(true, std::memory_order_relaxed);
                        _state.items_truncated.store(true, std::memory_order_release);
                        notify_slack_waiters();
                        return false;
                    }
                    continue;
                }
                if( _stop_requested() )
                    return false;
                {
                    std::unique_lock lock{_state.slack_mutex};
                    _state.slack_waiters.fetch_add(1, std::memory_order_seq_cst);
                    const auto dec_waiters =
                        at_scope_end([&] { _state.slack_waiters.fetch_sub(1, std::memory_order_seq_cst); });
                    _state.slack_cv.wait_for(lock, std::chrono::milliseconds(2), [&] {
                        return _state.active_batch_holders.load(std::memory_order_seq_cst) == 0 ||
                               _state.claimed_items.load(std::memory_order_seq_cst) < _max_items ||
                               _state.items_truncated.load(std::memory_order_acquire) || _stop_requested();
                    });
                }
                cur = _state.claimed_items.load(std::memory_order_acquire);
                continue;
            }
            if( _state.claimed_items.compare_exchange_weak(
                    cur, cur + 1, std::memory_order_acq_rel, std::memory_order_acquire) )
                return true;
        }
    };

    uint32_t dir_id = std::numeric_limits<uint32_t>::max();
    const auto on_entry = [&](const native::Fetching::CallbackParams &_params) {
        const std::string_view name{_params.filename};
        if( name == "." || name == ".." )
            return;

        if( !claim_one_slot() )
            return;

        if( dir_id == std::numeric_limits<uint32_t>::max() ) {
            dir_id = static_cast<uint32_t>(_chunk.unique_dirs.size());
            _chunk.unique_dirs.push_back(dir);
        }

        const bool is_dir = S_ISDIR(_params.mode);
        uint8_t dtype = DT_UNKNOWN;
        if( is_dir )
            dtype = DT_DIR;
        else if( S_ISLNK(_params.mode) )
            dtype = DT_LNK;
        else if( S_ISREG(_params.mode) )
            dtype = DT_REG;
        else if( S_ISFIFO(_params.mode) )
            dtype = DT_FIFO;
        else if( S_ISSOCK(_params.mode) )
            dtype = DT_SOCK;
        else if( S_ISCHR(_params.mode) )
            dtype = DT_CHR;
        else if( S_ISBLK(_params.mode) )
            dtype = DT_BLK;

        const size_t local_idx = _chunk.Count();
        _chunk.AppendFilename(name);
        _chunk.dir_ids.push_back(dir_id);
        _chunk.sizes.push_back(_params.size >= 0 ? static_cast<uint64_t>(_params.size)
                                                 : std::numeric_limits<uint64_t>::max());
        _chunk.inodes.push_back(_params.inode);
        _chunk.btimes.push_back(_params.crt_time);
        _chunk.mtimes.push_back(_params.mod_time);
        _chunk.ctimes.push_back(_params.chg_time);
        _chunk.atimes.push_back(_params.acc_time);
        if( _params.add_time >= 0 )
            _chunk.add_times.emplace_back(local_idx, _params.add_time);
        _chunk.uids.push_back(_params.uid);
        _chunk.gids.push_back(_params.gid);
        _chunk.unix_flags.push_back(_params.flags);
        _chunk.unix_modes.push_back(_params.mode);
        _chunk.unix_types.push_back(dtype);
        _chunk.SetNoXAttrs(local_idx, _params.no_xattrs && !S_ISLNK(_params.mode));

        if( is_dir ) {
            std::string subdir;
            subdir.reserve(dir.size() + name.size());
            subdir.append(dir);
            subdir.append(name);
            std::string check_path = subdir;
            check_path.push_back('/');
            if( IsSkipped(check_path, _skip_prefixes) )
                ++_chunk.skipped_directories;
            else
                _out_subdirs.emplace_back(std::move(subdir));
        }
    };

    size_t processed_batches = 0;
    const auto on_batch = [&](const size_t _fetched_now) {
        processed_batches += _fetched_now;
        return !_stop_requested() && !_state.items_truncated.load(std::memory_order_relaxed);
    };

    const auto begin = std::chrono::steady_clock::now();
    const bool use_bulk = !opened_via_helper && (!io.isrouted() || access(dir.c_str(), R_OK | X_OK) == 0);
    const int ret =
        use_bulk
            ? native::Fetching::ReadDirAttributesBulk(fd, on_batch, on_entry, fetch_cap)
            : native::Fetching::ReadDirAttributesStat(fd, dir.c_str(), on_batch, on_entry, _stop_requested, fetch_cap);
    if( use_bulk && processed_batches == 0 &&
        (ret == ENOTSUP || ret == EOPNOTSUPP || ret == ENOSYS || ((ret == EACCES || ret == EPERM) && io.isrouted())) ) {
        lseek(fd, 0, SEEK_SET);
        std::ignore =
            native::Fetching::ReadDirAttributesStat(fd, dir.c_str(), on_batch, on_entry, _stop_requested, fetch_cap);
    }
    ::close(fd);

    if( std::getenv("NC_PERF_LOG") != nullptr ) {
        const auto ms =
            std::chrono::duration_cast<std::chrono::milliseconds>(std::chrono::steady_clock::now() - begin).count();
        if( ms > 200 ) {
            try {
                const std::string line = fmt::format("[perf] flat slowdir {}ms {}", ms, dir);
                std::fwrite(line.data(), 1, line.size(), stderr);
                std::fputc('\n', stderr);
            } catch( ... ) {
            }
        }
    }
}

} // namespace

ColumnarListingResult BuildColumnarListing(const VFSHostPtr &_host,
                                           const std::string &_root,
                                           const VFSCancelChecker &_cancel_checker,
                                           const size_t _max_items,
                                           const size_t _max_directories,
                                           const size_t _threads,
                                           const double _max_seconds,
                                           const std::vector<std::string> &_skip_prefixes)
{
    ColumnarListingResult result;
    if( _host == nullptr || _root.empty() || _max_directories == 0 )
        return result;

    const auto started = std::chrono::steady_clock::now();
    const auto out_of_time = [&] {
        if( _max_seconds <= 0 )
            return false;
        return std::chrono::duration<double>(std::chrono::steady_clock::now() - started).count() > _max_seconds;
    };

    SharedState state;
    state.dir_queue.push_back(_root);
    state.enqueued_directories = 1;

    const size_t worker_count = std::max<size_t>(1, std::min<size_t>(_threads, 16));
    std::vector<WorkerChunk> chunks(worker_count);

    const auto worker_fn = [&](const size_t _worker_id) {
        WorkerChunk &chunk = chunks[_worker_id];
        std::vector<std::string> subdirs;
        const auto should_stop = [&] {
            if( state.cancelled.load(std::memory_order_relaxed) || state.timed_out.load(std::memory_order_relaxed) )
                return true;
            if( _cancel_checker && _cancel_checker() ) {
                state.cancelled.store(true, std::memory_order_relaxed);
                return true;
            }
            if( out_of_time() ) {
                state.timed_out.store(true, std::memory_order_relaxed);
                return true;
            }
            return false;
        };

        while( true ) {
            std::string dir;
            {
                std::unique_lock lock{state.queue_mutex};
                state.queue_cv.wait(lock, [&] {
                    return state.cancelled.load(std::memory_order_relaxed) ||
                           state.timed_out.load(std::memory_order_relaxed) ||
                           state.items_truncated.load(std::memory_order_relaxed) || !state.dir_queue.empty() ||
                           state.active_workers == 0;
                });
                if( should_stop() || state.items_truncated.load(std::memory_order_relaxed) ) {
                    lock.unlock();
                    state.queue_cv.notify_all();
                    return;
                }
                if( state.dir_queue.empty() ) {
                    lock.unlock();
                    state.queue_cv.notify_all();
                    return;
                }
                dir = std::move(state.dir_queue.front());
                state.dir_queue.pop_front();
                ++state.active_workers;
            }

            state.directories.fetch_add(1, std::memory_order_relaxed);
            subdirs.clear();
            ScanDirectoryIntoChunk(state, chunk, dir, _max_items, worker_count, subdirs, _skip_prefixes, should_stop);

            bool should_wake_all = false;
            size_t added = 0;
            {
                const std::lock_guard lock{state.queue_mutex};
                if( !should_stop() && !state.items_truncated.load(std::memory_order_relaxed) ) {
                    for( auto &sub : subdirs ) {
                        if( state.enqueued_directories >= _max_directories ) {
                            state.truncated.store(true, std::memory_order_relaxed);
                            break;
                        }
                        state.dir_queue.emplace_back(std::move(sub));
                        ++state.enqueued_directories;
                        ++added;
                    }
                }
                --state.active_workers;
                if( state.cancelled.load(std::memory_order_relaxed) ||
                    state.timed_out.load(std::memory_order_relaxed) ||
                    state.items_truncated.load(std::memory_order_relaxed) ||
                    (state.dir_queue.empty() && state.active_workers == 0) ) {
                    should_wake_all = true;
                }
            }
            if( should_wake_all || added > 1 )
                state.queue_cv.notify_all();
            else if( added == 1 )
                state.queue_cv.notify_one();
        }
    };

    if( worker_count == 1 ) {
        worker_fn(0);
    }
    else {
        std::vector<std::thread> pool;
        pool.reserve(worker_count - 1);
        for( size_t i = 1; i < worker_count; ++i )
            pool.emplace_back(worker_fn, i);
        worker_fn(0);
        for( auto &t : pool )
            t.join();
    }

    if( state.cancelled.load(std::memory_order_relaxed) || (_cancel_checker && _cancel_checker()) )
        return {};
    if( state.timed_out.load(std::memory_order_relaxed) || out_of_time() )
        result.timed_out = true;

    size_t total_items = 0;
    size_t total_arena_bytes = 0;
    size_t total_unique_dirs = 0;
    size_t total_skipped = 0;
    bool any_no_xattrs = false;
    for( const auto &c : chunks ) {
        total_items += c.Count();
        total_arena_bytes += c.filename_arena.size();
        total_unique_dirs += c.unique_dirs.size();
        total_skipped += c.skipped_directories;
        if( !c.no_xattrs.empty() )
            any_no_xattrs = true;
    }

    result.items = total_items;
    result.directories = state.directories.load(std::memory_order_relaxed);
    result.skipped_directories = total_skipped;
    result.truncated = state.truncated.load(std::memory_order_relaxed) || result.timed_out;
    if( total_items == 0 )
        return result;

    // Single-pass bulk merge of all worker-private arena & indexed-directory chunks directly into
    // ListingInput without per-item std::string allocations.
    ListingInput input;
    input.hosts.reset(base::variable_container<>::type::common);
    input.hosts.insert(0, _host);
    input.sizes.reset(base::variable_container<>::type::dense);
    input.inodes.reset(base::variable_container<>::type::dense);
    input.atimes.reset(base::variable_container<>::type::dense);
    input.mtimes.reset(base::variable_container<>::type::dense);
    input.ctimes.reset(base::variable_container<>::type::dense);
    input.btimes.reset(base::variable_container<>::type::dense);
    input.add_times.reset(base::variable_container<>::type::sparse);
    input.uids.reset(base::variable_container<>::type::dense);
    input.gids.reset(base::variable_container<>::type::dense);
    input.unix_flags.reset(base::variable_container<>::type::dense);

    const bool use_arena = total_arena_bytes <= std::numeric_limits<uint32_t>::max();
    if( use_arena ) {
        input.filename_arena.resize(total_arena_bytes);
        input.filename_offsets.resize(total_items + 1);
    }
    else {
        input.filenames.reserve(total_items);
    }
    input.directory_table.reserve(total_unique_dirs);
    input.directory_indices.resize(total_items);
    input.unix_modes.resize(total_items);
    input.unix_types.resize(total_items);
    input.sizes.resize(total_items);
    input.inodes.resize(total_items);
    input.btimes.resize(total_items);
    input.mtimes.resize(total_items);
    input.ctimes.resize(total_items);
    input.atimes.resize(total_items);
    input.uids.resize(total_items);
    input.gids.resize(total_items);
    input.unix_flags.resize(total_items);
    if( any_no_xattrs )
        input.ResizeNoXAttrs(total_items);

    const auto dst_sizes = input.sizes.dense_values();
    const auto dst_inodes = input.inodes.dense_values();
    const auto dst_btimes = input.btimes.dense_values();
    const auto dst_mtimes = input.mtimes.dense_values();
    const auto dst_ctimes = input.ctimes.dense_values();
    const auto dst_atimes = input.atimes.dense_values();
    const auto dst_uids = input.uids.dense_values();
    const auto dst_gids = input.gids.dense_values();
    const auto dst_flags = input.unix_flags.dense_values();

    size_t base_index = 0;
    uint32_t arena_base = 0;
    for( auto &c : chunks ) {
        const size_t n = c.Count();
        if( n == 0 ) {
            c = WorkerChunk{};
            continue;
        }
        const auto dir_base = static_cast<uint32_t>(input.directory_table.size());
        for( auto &d : c.unique_dirs )
            input.directory_table.emplace_back(std::move(d));

        if( use_arena ) {
            if( !c.filename_arena.empty() )
                std::memcpy(input.filename_arena.data() + arena_base, c.filename_arena.data(), c.filename_arena.size());
            for( size_t i = 0; i < n; ++i )
                input.filename_offsets[base_index + i] = arena_base + static_cast<uint32_t>(c.filename_offsets[i]);
            arena_base += static_cast<uint32_t>(c.filename_arena.size());
        }
        else {
            for( size_t i = 0; i < n; ++i ) {
                const size_t b = c.filename_offsets[i];
                const size_t e = c.filename_offsets[i + 1];
                input.filenames.emplace_back(c.filename_arena.data() + b, e - b - 1);
            }
        }

        for( size_t i = 0; i < n; ++i )
            input.directory_indices[base_index + i] = dir_base + c.dir_ids[i];

        std::copy_n(c.unix_modes.begin(), n, input.unix_modes.begin() + static_cast<ptrdiff_t>(base_index));
        std::copy_n(c.unix_types.begin(), n, input.unix_types.begin() + static_cast<ptrdiff_t>(base_index));
        std::copy_n(c.sizes.begin(), n, dst_sizes.begin() + static_cast<ptrdiff_t>(base_index));
        std::copy_n(c.inodes.begin(), n, dst_inodes.begin() + static_cast<ptrdiff_t>(base_index));
        std::copy_n(c.btimes.begin(), n, dst_btimes.begin() + static_cast<ptrdiff_t>(base_index));
        std::copy_n(c.mtimes.begin(), n, dst_mtimes.begin() + static_cast<ptrdiff_t>(base_index));
        std::copy_n(c.ctimes.begin(), n, dst_ctimes.begin() + static_cast<ptrdiff_t>(base_index));
        std::copy_n(c.atimes.begin(), n, dst_atimes.begin() + static_cast<ptrdiff_t>(base_index));
        std::copy_n(c.uids.begin(), n, dst_uids.begin() + static_cast<ptrdiff_t>(base_index));
        std::copy_n(c.gids.begin(), n, dst_gids.begin() + static_cast<ptrdiff_t>(base_index));
        std::copy_n(c.unix_flags.begin(), n, dst_flags.begin() + static_cast<ptrdiff_t>(base_index));

        for( const auto &[local_idx, add_t] : c.add_times )
            input.add_times.insert(static_cast<unsigned>(base_index + local_idx), add_t);

        if( any_no_xattrs && !c.no_xattrs.empty() ) {
            const size_t max_bits = std::min(n, c.no_xattrs.size() * 8);
            for( size_t i = 0; i < max_bits; ++i )
                if( ((c.no_xattrs[i >> 3] >> (i & 7u)) & 1u) != 0 )
                    input.SetNoXAttrs(base_index + i, true);
        }

        base_index += n;
        c = WorkerChunk{};
    }
    if( use_arena )
        input.filename_offsets[total_items] = arena_base;

    try {
        result.listing = Listing::Build(std::move(input));
    } catch( ... ) {
        return result;
    }
    return result;
}

} // namespace nc::vfs
