// Copyright (C) 2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "ParallelContentSearch.h"

#include <algorithm>
#include <atomic>
#include <condition_variable>
#include <cstring>
#include <mutex>
#include <thread>
#include <vector>

#include <dirent.h>
#include <cerrno>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

namespace nc::core {

struct ParallelContentSearch::Impl {
    std::thread worker;
    std::atomic<int32_t> cancel{0};
    std::atomic<bool> running{false};
    std::atomic<uint64_t> files_scanned{0};
    std::atomic<uint64_t> files_skipped{0};
    std::atomic<uint64_t> matches{0};
    std::mutex queue_mutex;
    std::condition_variable queue_cv;
};

namespace {

inline unsigned char Fold(const unsigned char _c)
{
    return _c >= 'A' && _c <= 'Z' ? static_cast<unsigned char>(_c + ('a' - 'A')) : _c;
}

inline bool IsWordByte(const unsigned char _c)
{
    return (_c >= '0' && _c <= '9') || (_c >= 'a' && _c <= 'z') || (_c >= 'A' && _c <= 'Z') || _c == '_';
}

// Finds the first occurrence of _needle in _hay[start_pos..).
// When !_at_file_end and _whole is true, the last byte of _hay is reserved as lookahead for
// trailing word-boundary checking so matches right at chunk borders are never misclassified.
size_t FindBytesWindow(const char *_hay,
                       size_t _hay_len,
                       size_t _start_pos,
                       const char *_needle,
                       size_t _needle_len,
                       bool _ci,
                       bool _whole,
                       bool _at_file_end)
{
    if( _needle_len == 0 )
        return std::string_view::npos;
    const size_t searchable_len = (!_at_file_end && _whole && _hay_len > 0) ? (_hay_len - 1) : _hay_len;
    if( searchable_len < _needle_len || _start_pos > searchable_len - _needle_len )
        return std::string_view::npos;
    const size_t last = searchable_len - _needle_len;

    const unsigned char first_lo = Fold(static_cast<unsigned char>(_needle[0]));
    const unsigned char first_hi =
        (first_lo >= 'a' && first_lo <= 'z') ? static_cast<unsigned char>(first_lo - ('a' - 'A')) : first_lo;

    for( size_t i = _start_pos; i <= last; ++i ) {
        if( _ci ) {
            const size_t rem = last - i + 1;
            const void *const p_lo = std::memchr(_hay + i, first_lo, rem);
            const size_t hi_rem =
                p_lo != nullptr ? static_cast<size_t>(static_cast<const char *>(p_lo) - (_hay + i)) : rem;
            const void *const p_hi =
                (first_hi != first_lo && hi_rem > 0) ? std::memchr(_hay + i, first_hi, hi_rem) : nullptr;
            const void *const found = p_hi != nullptr ? p_hi : p_lo;
            if( found == nullptr )
                return std::string_view::npos;
            i = static_cast<size_t>(static_cast<const char *>(found) - _hay);
        }
        else {
            const void *const found = std::memchr(_hay + i, _needle[0], last - i + 1);
            if( found == nullptr )
                return std::string_view::npos;
            i = static_cast<size_t>(static_cast<const char *>(found) - _hay);
        }
        if( _ci ) {
            bool equal = true;
            for( size_t k = 0; k != _needle_len; ++k ) {
                if( Fold(static_cast<unsigned char>(_hay[i + k])) != Fold(static_cast<unsigned char>(_needle[k])) ) {
                    equal = false;
                    break;
                }
            }
            if( !equal )
                continue;
        }
        else if( std::memcmp(_hay + i, _needle, _needle_len) != 0 ) {
            continue;
        }
        if( _whole ) {
            const bool before_ok = i == 0 || !IsWordByte(static_cast<unsigned char>(_hay[i - 1]));
            const bool after_ok = (i + _needle_len == _hay_len)
                                      ? _at_file_end
                                      : !IsWordByte(static_cast<unsigned char>(_hay[i + _needle_len]));
            if( !before_ok || !after_ok )
                continue;
        }
        return i;
    }
    return std::string_view::npos;
}

struct SearchContext {
    ParallelContentSearch::Impl *impl = nullptr;
    std::string root;
    std::string text;
    utility::FileMask filename_mask;
    bool invalid_mask = false;
    bool case_sensitive = false;
    bool whole_phrase = false;
    uint64_t max_file_size = 0;
    bool go_into_subdirs = true;
    ParallelContentSearch::FoundCallback found;
    std::function<void()> finish;
    ParallelContentSearch::LookInCallback looking_in;
    std::mutex look_in_mutex;
    std::mutex mutex; // the callbacks must stay serial
};

void SplitRelativePath(std::string_view _relative, std::string &_name, std::string &_dir)
{
    if( !_relative.empty() && _relative.front() == '/' )
        _relative.remove_prefix(1);
    const size_t slash = _relative.find_last_of('/');
    if( slash == std::string_view::npos ) {
        _name.assign(_relative);
        _dir.clear();
        return;
    }
    _name.assign(_relative.substr(slash + 1));
    _dir.assign(_relative.substr(0, slash + 1));
}

void ReportFound(SearchContext &_ctx,
                 std::string_view _relative,
                 uint64_t _offset,
                 uint64_t _len,
                 const struct stat &_sys_st)
{
    std::lock_guard lock{_ctx.mutex};
    if( !_ctx.found )
        return;
    ParallelContentSearch::Hit hit;
    std::string relative_dir;
    SplitRelativePath(_relative, hit.name, relative_dir);
    hit.dir_path = _ctx.root;
    if( hit.dir_path.empty() || hit.dir_path.back() != '/' )
        hit.dir_path += '/';
    hit.dir_path += relative_dir;
    hit.offset = _offset;
    hit.bytes_len = _len;
    vfs::Stat::FromSysStat(_sys_st, hit.st);
    hit.has_stat = true;
    _ctx.found(hit);
}

// Streams one file through a reusable 256 KiB sliding window per worker thread instead of reading
// multi-GB files into memory as a single std::string.
bool SearchFile(SearchContext &_ctx,
                const std::string &_path,
                std::string_view _relative,
                std::vector<char> &_window_buf)
{
    struct stat st{};
    if( ::stat(_path.c_str(), &st) != 0 || !S_ISREG(st.st_mode) )
        return false;
    if( _ctx.max_file_size != 0 && static_cast<uint64_t>(st.st_size) > _ctx.max_file_size ) {
        _ctx.impl->files_skipped.fetch_add(1, std::memory_order_relaxed);
        return false;
    }

    const size_t needle_len = _ctx.text.size();
    if( static_cast<uint64_t>(st.st_size) < needle_len ) {
        _ctx.impl->files_scanned.fetch_add(1, std::memory_order_relaxed);
        return true;
    }

    const int fd = ::open(_path.c_str(), O_RDONLY | O_CLOEXEC);
    if( fd < 0 )
        return false;

    _ctx.impl->files_scanned.fetch_add(1, std::memory_order_relaxed);

    size_t overlap = 0;
    if( _ctx.whole_phrase )
        overlap = needle_len + 1;
    else if( needle_len > 0 )
        overlap = needle_len - 1;
    uint64_t buf_file_offset = 0;
    size_t valid = 0;
    bool eof = false;

    while( !eof && _ctx.impl->cancel.load(std::memory_order_relaxed) == 0 ) {
        while( valid < _window_buf.size() ) {
            const ssize_t r = ::read(fd, _window_buf.data() + valid, _window_buf.size() - valid);
            if( r > 0 ) {
                valid += static_cast<size_t>(r);
            }
            else if( r < 0 && errno == EINTR ) {
                continue;
            }
            else {
                eof = true;
                break;
            }
        }

        const size_t start_pos = (_ctx.whole_phrase && buf_file_offset > 0) ? 1 : 0;
        const size_t found_in_buf = FindBytesWindow(_window_buf.data(),
                                                    valid,
                                                    start_pos,
                                                    _ctx.text.data(),
                                                    needle_len,
                                                    !_ctx.case_sensitive,
                                                    _ctx.whole_phrase,
                                                    eof);
        if( found_in_buf != std::string_view::npos ) {
            ::close(fd);
            _ctx.impl->matches.fetch_add(1, std::memory_order_relaxed);
            ReportFound(_ctx, _relative, buf_file_offset + found_in_buf, needle_len, st);
            return true;
        }

        if( eof || valid <= overlap )
            break;

        const size_t step = valid - overlap;
        if( overlap > 0 )
            std::memmove(_window_buf.data(), _window_buf.data() + step, overlap);
        buf_file_offset += step;
        valid = overlap;
    }

    ::close(fd);
    return true;
}

void RunSearch(SearchContext &_ctx)
{
    if( _ctx.invalid_mask )
        return;

    const size_t threads = std::min<size_t>(std::max(1u, std::thread::hardware_concurrency()), 16);
    auto &queue_mutex = _ctx.impl->queue_mutex;
    auto &queue_cv = _ctx.impl->queue_cv;
    std::vector<std::string> queue{_ctx.root};
    size_t working = 0;
    auto cancelled = [&] { return _ctx.impl->cancel.load(std::memory_order_relaxed) != 0; };
    const size_t window_cap = std::max<size_t>(size_t{256} * 1024, (_ctx.text.size() * 2) + 16);

    const auto worker = [&] {
        std::vector<char> window_buf(window_cap);
        for( ;; ) {
            std::string dir;
            {
                std::unique_lock lock{queue_mutex};
                queue_cv.wait(lock, [&] { return cancelled() || !queue.empty() || working == 0; });
                if( cancelled() || (queue.empty() && working == 0) )
                    return;
                dir = std::move(queue.back());
                queue.pop_back();
                ++working; // increment INSIDE queue_mutex to close premature termination race
            }

            if( _ctx.looking_in ) {
                std::lock_guard lock{_ctx.look_in_mutex};
                _ctx.looking_in(dir);
            }

            std::vector<std::string> subdirs;
            if( DIR *const d = ::opendir(dir.c_str()) ) {
                while( dirent *const e = ::readdir(d) ) {
                    if( cancelled() )
                        break;
                    const std::string_view name{e->d_name};
                    if( name == "." || name == ".." )
                        continue;
                    std::string path = dir;
                    if( path.empty() || path.back() != '/' )
                        path += '/';
                    path += name;

                    bool is_dir = e->d_type == DT_DIR;
                    if( e->d_type == DT_UNKNOWN ) {
                        struct stat l_st{};
                        if( ::lstat(path.c_str(), &l_st) == 0 )
                            is_dir = S_ISDIR(l_st.st_mode);
                    }

                    if( is_dir ) {
                        if( _ctx.go_into_subdirs )
                            subdirs.emplace_back(path);
                        continue;
                    }
                    // Check filename mask BEFORE opening and reading file contents!
                    if( !_ctx.filename_mask.IsEmpty() && !_ctx.filename_mask.MatchName(name) )
                        continue;

                    const std::string_view rel = std::string_view{path}.substr(_ctx.root.size());
                    SearchFile(_ctx, path, rel, window_buf);
                }
                ::closedir(d);
            }

            {
                std::lock_guard lock{queue_mutex};
                for( auto &s : subdirs )
                    queue.emplace_back(std::move(s));
                --working;
                if( !subdirs.empty() || (queue.empty() && working == 0) )
                    queue_cv.notify_all();
            }
        }
    };

    std::vector<std::thread> pool;
    pool.reserve(threads);
    for( size_t i = 0; i != threads; ++i )
        pool.emplace_back(worker);
    for( auto &t : pool )
        t.join();
}

} // namespace

ParallelContentSearch::ParallelContentSearch() : m_Impl(std::make_unique<Impl>())
{
}

ParallelContentSearch::~ParallelContentSearch()
{
    Stop();
    Wait();
}

bool ParallelContentSearch::Go(const std::string &_root,
                               const Filter &_filter,
                               FoundCallback _found,
                               std::function<void()> _finish,
                               LookInCallback _looking_in)
{
    if( IsRunning() )
        return false;
    if( _root.empty() || _root.front() != '/' )
        return false;
    if( _filter.text.empty() )
        return false;

    Wait();

    m_Impl->cancel = 0;
    m_Impl->files_scanned = 0;
    m_Impl->files_skipped = 0;
    m_Impl->matches = 0;

    utility::FileMask built_mask{_filter.filename_mask, _filter.filename_mask_type};
    const bool invalid_mask = !_filter.filename_mask.empty() && built_mask.IsEmpty();

    auto *const ctx = new SearchContext{.impl = m_Impl.get(),
                                        .root = _root,
                                        .text = _filter.text,
                                        .filename_mask = std::move(built_mask),
                                        .invalid_mask = invalid_mask,
                                        .case_sensitive = _filter.case_sensitive,
                                        .whole_phrase = _filter.whole_phrase,
                                        .max_file_size = _filter.max_file_size,
                                        .go_into_subdirs = _filter.go_into_subdirs,
                                        .found = std::move(_found),
                                        .finish = std::move(_finish),
                                        .looking_in = std::move(_looking_in)};

    m_Impl->running = true;
    m_Impl->worker = std::thread([ctx] {
        RunSearch(*ctx);
        ParallelContentSearch::Impl *const impl = ctx->impl;
        auto finish = std::move(ctx->finish);
        delete ctx;
        if( finish )
            finish();
        impl->running = false;
    });
    return true;
}

void ParallelContentSearch::Stop()
{
    std::lock_guard lock{m_Impl->queue_mutex};
    m_Impl->cancel = 1;
    m_Impl->queue_cv.notify_all();
}

void ParallelContentSearch::Wait()
{
    if( m_Impl->worker.joinable() )
        m_Impl->worker.join();
}

bool ParallelContentSearch::IsRunning() const
{
    return m_Impl->running;
}

uint64_t ParallelContentSearch::FilesScanned() const
{
    return m_Impl->files_scanned;
}

uint64_t ParallelContentSearch::FilesSkipped() const
{
    return m_Impl->files_skipped;
}

uint64_t ParallelContentSearch::Matches() const
{
    return m_Impl->matches;
}

} // namespace nc::core
