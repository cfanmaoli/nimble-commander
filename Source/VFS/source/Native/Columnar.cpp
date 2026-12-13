// Copyright (C) 2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include <VFS/ColumnarListing.h>

#include "../Listing.h"
#include "../ListingInput.h"
#include "Fetching.h"
#include <RoutedIO/RoutedIO.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstdio>
#include <cstdlib>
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

struct WorkerChunk {
    std::vector<std::string> filenames;
    std::vector<std::string> directories;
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
    size_t skipped_directories = 0;

    [[nodiscard]] size_t Count() const noexcept { return filenames.size(); }
};

struct SharedState {
    std::atomic<size_t> claimed_items{0};
    std::atomic<size_t> directories{0};
    std::atomic<bool> truncated{false};
    std::atomic<bool> items_truncated{false};
    std::atomic<bool> timed_out{false};
    std::atomic<bool> cancelled{false};

    std::mutex queue_mutex;
    std::condition_variable queue_cv;
    std::deque<std::string> dir_queue;
    size_t active_workers = 0;
    size_t enqueued_directories = 0;
};

void ScanDirectoryIntoChunk(SharedState &_state,
                            WorkerChunk &_chunk,
                            const std::string &_dir,
                            const size_t _max_items,
                            std::vector<std::string> &_out_subdirs,
                            const std::vector<std::string> &_skip_prefixes,
                            const std::function<bool()> &_stop_requested)
{
    std::string dir = _dir;
    if( dir.empty() || dir.back() != '/' )
        dir += '/';

    const size_t already_claimed = _state.claimed_items.load(std::memory_order_relaxed);
    if( already_claimed >= _max_items ) {
        // Still probe one entry below? Only if we actually encounter an entry would it truncate,
        // so fall through with cap = 1 to detect whether this directory is non-empty.
    }
    const size_t remaining_items = already_claimed < _max_items ? (_max_items - already_claimed) : size_t{0};
    // Request one extra entry beyond remaining_items so we can distinguish "exact fit" from "truncated".
    const size_t fetch_cap =
        (remaining_items < std::numeric_limits<size_t>::max()) ? (remaining_items + 1) : remaining_items;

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

    const auto on_entry = [&](const native::Fetching::CallbackParams &_params) {
        const std::string_view name{_params.filename};
        if( name == "." || name == ".." )
            return;

        size_t cur = _state.claimed_items.load(std::memory_order_relaxed);
        while( true ) {
            if( cur >= _max_items ) {
                _state.truncated.store(true, std::memory_order_relaxed);
                _state.items_truncated.store(true, std::memory_order_relaxed);
                return;
            }
            if( _state.claimed_items.compare_exchange_weak(cur, cur + 1, std::memory_order_relaxed) )
                break;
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

        const size_t local_idx = _chunk.filenames.size();
        _chunk.filenames.emplace_back(name);
        _chunk.directories.push_back(dir);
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

        if( is_dir ) {
            std::string subdir = dir + std::string(name);
            if( IsSkipped(subdir + '/', _skip_prefixes) )
                ++_chunk.skipped_directories;
            else
                _out_subdirs.emplace_back(std::move(subdir));
        }
    };

    size_t processed_batches = 0;
    const auto on_batch = [&](const size_t _fetched_now) {
        processed_batches += _fetched_now;
        if( _stop_requested() || _state.items_truncated.load(std::memory_order_relaxed) )
            return false;
        return true;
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
            ScanDirectoryIntoChunk(state, chunk, dir, _max_items, subdirs, _skip_prefixes, should_stop);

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
    size_t total_skipped = 0;
    for( const auto &c : chunks ) {
        total_items += c.Count();
        total_skipped += c.skipped_directories;
    }

    result.items = total_items;
    result.directories = state.directories.load(std::memory_order_relaxed);
    result.skipped_directories = total_skipped;
    result.truncated = state.truncated.load(std::memory_order_relaxed) || result.timed_out;
    if( total_items == 0 )
        return result;

    // Single-pass merge of all worker-private dense chunks into ListingInput with exact preallocation.
    ListingInput input;
    input.hosts.reset(base::variable_container<>::type::common);
    input.hosts.insert(0, _host);
    input.directories.reset(base::variable_container<>::type::dense);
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

    input.filenames.reserve(total_items);
    input.unix_modes.reserve(total_items);
    input.unix_types.reserve(total_items);
    input.directories.resize(total_items);
    input.sizes.resize(total_items);
    input.inodes.resize(total_items);
    input.btimes.resize(total_items);
    input.mtimes.resize(total_items);
    input.ctimes.resize(total_items);
    input.atimes.resize(total_items);
    input.uids.resize(total_items);
    input.gids.resize(total_items);
    input.unix_flags.resize(total_items);

    size_t base_index = 0;
    for( auto &c : chunks ) {
        const size_t n = c.Count();
        for( size_t i = 0; i < n; ++i ) {
            const unsigned dst = static_cast<unsigned>(base_index + i);
            input.filenames.emplace_back(std::move(c.filenames[i]));
            input.unix_modes.emplace_back(c.unix_modes[i]);
            input.unix_types.emplace_back(c.unix_types[i]);
            input.directories[dst] = std::move(c.directories[i]);
            input.sizes[dst] = c.sizes[i];
            input.inodes[dst] = c.inodes[i];
            input.btimes[dst] = c.btimes[i];
            input.mtimes[dst] = c.mtimes[i];
            input.ctimes[dst] = c.ctimes[i];
            input.atimes[dst] = c.atimes[i];
            input.uids[dst] = c.uids[i];
            input.gids[dst] = c.gids[i];
            input.unix_flags[dst] = c.unix_flags[i];
        }
        for( const auto &[local_idx, add_t] : c.add_times )
            input.add_times.insert(static_cast<unsigned>(base_index + local_idx), add_t);
        base_index += n;
    }

    try {
        result.listing = Listing::Build(std::move(input));
    } catch( ... ) {
        return result;
    }
    return result;
}

} // namespace nc::vfs
