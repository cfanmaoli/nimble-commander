// Copyright (C) 2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include <VFS/ColumnarListing.h>

#include "../Listing.h"
#include "../ListingInput.h"
#include "Fetching.h"
#include <RoutedIO/RoutedIO.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cstdio>
#include <fmt/format.h>
#include <cstdlib>
#include <functional>
#include <mutex>
#include <string_view>
#include <thread>
#include <tuple>
#include <vector>

#include <dirent.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

namespace nc::vfs {

namespace {

bool IsSkipped(const std::string &_path, const std::vector<std::string> &_prefixes)
{
    for( const std::string &prefix : _prefixes )
        if( _path.starts_with(prefix) )
            return true;
    return false;
}

struct SharedState {
    ListingInput input;
    size_t items = 0;
    // Directories that were actually read, the root included. The cumulative budget is spent
    // against this counter.
    std::atomic<size_t> directories{0};
    size_t skipped_directories = 0; // cloud-synced subtrees the scan didn't enter
    std::atomic<bool> truncated{false};
    std::mutex mutex; // guards input, items and skipped_directories
};

// Enumerates one directory and appends its entries to the shared input. The enumeration stops
// early when '_stop_requested' returns true, when the entry budget runs out, or when the directory
// itself can't be read any further.
void AppendDirectory(SharedState &_state,
                     const std::string &_dir,
                     const size_t _max_items,
                     std::vector<std::string> &_subdirs,
                     const std::vector<std::string> &_skip_prefixes,
                     const std::function<bool()> &_stop_requested)
{
    std::string dir = _dir;
    if( dir.empty() || dir.back() != '/' )
        dir += '/';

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

    std::vector<std::string> subdirs;
    const auto on_entry = [&](const native::Fetching::CallbackParams &_params) {
        const std::string_view name{_params.filename};
        if( name == "." || name == ".." )
            return;
        const bool is_dir = S_ISDIR(_params.mode);

        std::lock_guard lock{_state.mutex};
        if( _state.items >= _max_items ) {
            _state.truncated = true;
            return;
        }
        const unsigned index = static_cast<unsigned>(_state.input.filenames.size());
        _state.input.filenames.emplace_back(name);
        _state.input.unix_modes.emplace_back(_params.mode);
        // DT_* values, like readdir() would report them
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
        _state.input.unix_types.emplace_back(dtype);
        _state.input.directories.insert(index, dir);
        _state.input.sizes.insert(
            index, _params.size >= 0 ? static_cast<uint64_t>(_params.size) : std::numeric_limits<uint64_t>::max());
        _state.input.btimes.insert(index, _params.crt_time);
        _state.input.mtimes.insert(index, _params.mod_time);
        _state.input.ctimes.insert(index, _params.chg_time);
        _state.input.atimes.insert(index, _params.acc_time);
        if( _params.add_time >= 0 )
            _state.input.add_times.insert(index, _params.add_time);
        if( _params.inode != 0 )
            _state.input.inodes.insert(index, _params.inode);
        _state.input.uids.insert(index, _params.uid);
        _state.input.gids.insert(index, _params.gid);
        _state.input.unix_flags.insert(index, _params.flags);
        ++_state.items;
        if( is_dir ) {
            std::string subdir = dir + std::string(name);
            if( IsSkipped(subdir + '/', _skip_prefixes) )
                ++_state.skipped_directories;
            else
                subdirs.emplace_back(std::move(subdir));
        }
    };

    // Stop the enumeration once the entry budget is spent - reading a directory with a million
    // entries only to throw all of them away is exactly the kind of work the budget is for. The
    // counter is read under the same lock that guards it: the other workers are adding entries to
    // their own directories at the same time.
    size_t remaining_items = 0;
    {
        const std::lock_guard lock{_state.mutex};
        remaining_items = _state.items < _max_items ? _max_items - _state.items : 0;
    }
    if( remaining_items == 0 ) {
        _state.truncated = true;
        ::close(fd);
        return;
    }
    size_t processed_entries = 0;
    const auto on_batch = [&](const size_t _fetched_now) {
        if( _stop_requested() || processed_entries >= remaining_items )
            return false;
        processed_entries += _fetched_now;
        return true;
    };

    const auto begin = std::chrono::steady_clock::now();
    const bool use_bulk = !opened_via_helper && (!io.isrouted() || access(dir.c_str(), R_OK | X_OK) == 0);
    int ret = use_bulk ? native::Fetching::ReadDirAttributesBulk(fd, on_batch, on_entry, remaining_items)
                       : native::Fetching::ReadDirAttributesStat(
                             fd, dir.c_str(), on_batch, on_entry, _stop_requested, remaining_items);
    if( use_bulk && (ret == EACCES || ret == EPERM) && io.isrouted() && processed_entries == 0 ) {
        lseek(fd, 0, SEEK_SET);
        std::ignore = native::Fetching::ReadDirAttributesStat(
            fd, dir.c_str(), on_batch, on_entry, _stop_requested, remaining_items);
    }
    ::close(fd);
    // The bulk call also stops when it runs into the entry cap - the listing is incomplete then,
    // whether or not the item counter happens to land exactly on the limit.
    if( processed_entries >= remaining_items )
        _state.truncated = true;

    // Cloud providers and device file systems answer very slowly - log the directories that
    // stall so that a "hanging" flat view can be traced to the path that caused it.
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

    if( !subdirs.empty() )
        _subdirs.insert(_subdirs.end(), subdirs.begin(), subdirs.end());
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
    if( _host == nullptr || _root.empty() )
        return result;

    SharedState state;
    state.input.hosts.reset(base::variable_container<>::type::dense);
    state.input.directories.reset(base::variable_container<>::type::dense);
    state.input.sizes.reset(base::variable_container<>::type::sparse);
    state.input.inodes.reset(base::variable_container<>::type::sparse);
    state.input.atimes.reset(base::variable_container<>::type::sparse);
    state.input.mtimes.reset(base::variable_container<>::type::sparse);
    state.input.ctimes.reset(base::variable_container<>::type::sparse);
    state.input.btimes.reset(base::variable_container<>::type::sparse);
    state.input.add_times.reset(base::variable_container<>::type::sparse);
    state.input.uids.reset(base::variable_container<>::type::sparse);
    state.input.gids.reset(base::variable_container<>::type::sparse);
    state.input.unix_flags.reset(base::variable_container<>::type::sparse);

    const size_t workers = std::max<size_t>(1, std::min<size_t>(_threads, 32));
    std::vector<std::string> level{_root};

    // Some directories live on cloud providers and take seconds per enumeration - a flat view of
    // a home directory that contains one must not turn into a half-hour scan. The budget is a
    // wall-clock one and the caller reports the partial result as incomplete.
    const auto started = std::chrono::steady_clock::now();
    const auto out_of_time = [&] {
        if( _max_seconds <= 0 )
            return false;
        return std::chrono::duration<double>(std::chrono::steady_clock::now() - started).count() > _max_seconds;
    };

    while( !level.empty() && !state.truncated ) {
        if( out_of_time() ) {
            result.timed_out = true;
            break;
        }
        if( _cancel_checker && _cancel_checker() )
            return {};

        // Spend the directory budget before reading anything: a level wider than what is left is
        // trimmed up front, and the scan stops afterwards without entering another level.
        const size_t entered = state.directories.load();
        if( entered >= _max_directories ) {
            state.truncated = true;
            break;
        }
        const bool level_trimmed = level.size() > _max_directories - entered;
        if( level_trimmed )
            level.resize(_max_directories - entered);

        std::mutex next_mutex;
        std::vector<std::string> next;
        std::atomic<size_t> index{0};
        const size_t thread_count = std::min(workers, level.size());

        const auto worker = [&] {
            for( size_t i = index.fetch_add(1); i < level.size(); i = index.fetch_add(1) ) {
                if( _cancel_checker && _cancel_checker() )
                    return;
                if( out_of_time() )
                    return;
                state.directories.fetch_add(1, std::memory_order_relaxed);
                std::vector<std::string> subdirs;
                AppendDirectory(state, level[i], _max_items, subdirs, _skip_prefixes, [&] {
                    return (_cancel_checker && _cancel_checker()) || out_of_time();
                });
                if( state.truncated )
                    return;
                if( !subdirs.empty() ) {
                    std::lock_guard lock{next_mutex};
                    for( auto &s : subdirs )
                        next.emplace_back(std::move(s));
                }
            }
        };

        if( thread_count <= 1 ) {
            worker();
        }
        else {
            std::vector<std::thread> pool;
            pool.reserve(thread_count);
            for( size_t t = 0; t != thread_count; ++t )
                pool.emplace_back(worker);
            for( auto &t : pool )
                t.join();
        }
        if( _cancel_checker && _cancel_checker() )
            return {};
        if( out_of_time() )
            result.timed_out = true;
        if( state.truncated || level_trimmed ) {
            state.truncated = true;
            break;
        }
        level = std::move(next);
    }

    if( out_of_time() )
        result.timed_out = true;
    result.items = state.items;
    result.directories = state.directories.load();
    result.skipped_directories = state.skipped_directories;
    result.truncated = state.truncated || result.timed_out;
    if( state.input.filenames.empty() )
        return result;

    try {
        for( unsigned i = 0; i != state.input.filenames.size(); ++i )
            state.input.hosts.insert(i, _host);
        result.listing = Listing::Build(std::move(state.input));
    } catch( ... ) {
        return result;
    }
    return result;
}

} // namespace nc::vfs
