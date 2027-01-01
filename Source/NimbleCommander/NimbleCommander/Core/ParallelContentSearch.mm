// Copyright (C) 2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "ParallelContentSearch.h"

#include <nc_ripgrep.h>

#include <array>
#include <atomic>
#include <chrono>
#include <mutex>
#include <sys/stat.h>
#include <thread>

namespace nc::core {

struct ParallelContentSearch::Impl {
    std::thread worker;
    std::atomic<int32_t> cancel{0};
    std::atomic<bool> running{false};
    std::atomic<uint64_t> files_scanned{0};
    std::atomic<uint64_t> files_skipped{0};
    std::atomic<uint64_t> matches{0};
};

namespace {

constexpr int64_t kLookInThrottleMs = 40;

int64_t MonotonicMs() noexcept
{
    return std::chrono::duration_cast<std::chrono::milliseconds>(std::chrono::steady_clock::now().time_since_epoch())
        .count();
}

struct SearchContext {
    ParallelContentSearch::Impl *impl = nullptr;
    std::string root;
    ParallelContentSearch::Filter filter;
    utility::FileMask filename_mask;
    bool has_filename_mask = false;
    bool invalid_mask = false;
    ParallelContentSearch::FoundCallback found;
    std::function<void()> finish;
    ParallelContentSearch::LookInCallback looking_in;
    alignas(128) std::atomic<int64_t> last_look_in_ms{0};
    std::mutex look_in_mutex;
    std::mutex hit_mutex; // callbacks must stay serial
};

bool OnFilenameFilter(const char *_filename, size_t _filename_len, void *_ctx)
{
    auto *const ctx = static_cast<SearchContext *>(_ctx);
    return ctx->filename_mask.MatchName(std::string_view{_filename, _filename_len});
}

void OnDirEnter(const char *_dir_path, size_t _dir_path_len, void *_ctx)
{
    auto *const ctx = static_cast<SearchContext *>(_ctx);
    if( !ctx->looking_in )
        return;
    const int64_t now_ms = MonotonicMs();
    int64_t prev_ms = ctx->last_look_in_ms.load(std::memory_order_relaxed);
    if( (prev_ms != 0 && (now_ms - prev_ms) < kLookInThrottleMs) ||
        !ctx->last_look_in_ms.compare_exchange_strong(prev_ms, now_ms, std::memory_order_relaxed) ) {
        return;
    }
    std::string dir{_dir_path, _dir_path_len};
    if( dir.empty() || dir.back() != '/' )
        dir += '/';
    const std::lock_guard lock{ctx->look_in_mutex};
    ctx->looking_in(dir);
}

void OnHit(const nc_rg_dir_hit_t *_rg_hit, void *_ctx)
{
    auto *const ctx = static_cast<SearchContext *>(_ctx);
    if( !ctx->found )
        return;

    const std::string full_path{_rg_hit->full_path, _rg_hit->full_path_len};
    ParallelContentSearch::Hit hit;

    const size_t slash = full_path.find_last_of('/');
    if( slash == std::string::npos ) {
        hit.name = full_path;
        hit.dir_path = ctx->root;
        if( hit.dir_path.empty() || hit.dir_path.back() != '/' )
            hit.dir_path += '/';
    }
    else {
        hit.dir_path.assign(full_path, 0, slash + 1);
        hit.name.assign(full_path, slash + 1, std::string::npos);
    }

    hit.offset = _rg_hit->first_match_offset;
    hit.bytes_len = _rg_hit->first_match_len;
    hit.line_number = _rg_hit->first_match_line;
    hit.match_count = _rg_hit->match_count;
    hit.match_count_capped = _rg_hit->match_count_capped;
    if( _rg_hit->snippet != nullptr && _rg_hit->snippet_len > 0 ) {
        hit.snippet.assign(_rg_hit->snippet, _rg_hit->snippet_len);
        hit.snippet_match_offset = _rg_hit->snippet_match_offset;
        hit.snippet_match_len = _rg_hit->snippet_match_len;
    }

    struct stat sys_st{};
    if( ::stat(full_path.c_str(), &sys_st) == 0 ) {
        vfs::Stat::FromSysStat(sys_st, hit.st);
        hit.has_stat = true;
    }

    const std::lock_guard lock{ctx->hit_mutex};
    ctx->found(hit);
}

void RunSearch(SearchContext &_ctx)
{
    if( _ctx.invalid_mask )
        return;

    const bool has_min = _ctx.filter.enforce_min_file_size || _ctx.filter.min_file_size > 0;
    const bool has_max = _ctx.filter.enforce_max_file_size || _ctx.filter.max_file_size > 0;

    static_assert(sizeof(std::atomic<int32_t>) == sizeof(int32_t));
    static_assert(alignof(std::atomic<int32_t>) == alignof(int32_t));

    const nc_rg_dir_options_t opts{
        .root_path = _ctx.root.c_str(),
        .pattern = _ctx.filter.text.data(),
        .pattern_len = _ctx.filter.text.size(),
        .is_regex = _ctx.filter.is_regex,
        .case_sensitive = _ctx.filter.case_sensitive,
        .whole_word = _ctx.filter.whole_phrase,
        .not_containing = _ctx.filter.not_containing,
        .respect_gitignore = _ctx.filter.respect_gitignore,
        .skip_binary = _ctx.filter.skip_binary,
        .go_into_subdirs = _ctx.filter.go_into_subdirs,
        .has_min_file_size = has_min,
        .min_file_size = _ctx.filter.min_file_size,
        .has_max_file_size = has_max,
        .max_file_size = _ctx.filter.max_file_size,
        .threads = 0,
        .match_count_limit = 1000,
        .cancel_flag = reinterpret_cast<const int32_t *>(&_ctx.impl->cancel),
        .filename_filter = _ctx.has_filename_mask ? &OnFilenameFilter : nullptr,
        .filename_filter_ctx = &_ctx,
        .on_dir_enter = _ctx.looking_in ? &OnDirEnter : nullptr,
        .on_dir_enter_ctx = &_ctx,
        .on_hit = &OnHit,
        .on_hit_ctx = &_ctx,
    };

    nc_rg_dir_stats_t stats{};
    nc_rg_search_dir(&opts, &stats, nullptr, 0);

    _ctx.impl->files_scanned.store(stats.files_scanned, std::memory_order_relaxed);
    _ctx.impl->files_skipped.store(stats.files_skipped, std::memory_order_relaxed);
    _ctx.impl->matches.store(stats.matches, std::memory_order_relaxed);
}

} // namespace

std::optional<std::string>
ParallelContentSearch::ValidateRegex(std::string_view _pattern, bool _case_sensitive, bool _whole_phrase)
{
    std::array<char, 512> err_buf{};
    const int rc = nc_rg_validate_regex(
        _pattern.data(), _pattern.size(), _case_sensitive, _whole_phrase, err_buf.data(), err_buf.size());
    if( rc == 0 )
        return std::nullopt;
    return std::string{err_buf.data()};
}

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
    if( _root.empty() || _filter.text.empty() )
        return false;
    if( _filter.is_regex && ValidateRegex(_filter.text, _filter.case_sensitive, _filter.whole_phrase).has_value() )
        return false;

    Wait();

    m_Impl->cancel.store(0, std::memory_order_release);
    m_Impl->files_scanned.store(0, std::memory_order_relaxed);
    m_Impl->files_skipped.store(0, std::memory_order_relaxed);
    m_Impl->matches.store(0, std::memory_order_relaxed);
    m_Impl->running.store(true, std::memory_order_release);

    auto ctx = std::make_shared<SearchContext>();
    ctx->impl = m_Impl.get();
    ctx->root = _root;
    ctx->filter = _filter;
    if( !_filter.filename_mask.empty() ) {
        if( utility::FileMask::Validate(_filter.filename_mask, _filter.filename_mask_type) ) {
            ctx->filename_mask = utility::FileMask{_filter.filename_mask, _filter.filename_mask_type};
            ctx->has_filename_mask = !ctx->filename_mask.IsEmpty() && !ctx->filename_mask.IsMatchAll();
        }
        else {
            ctx->invalid_mask = true;
        }
    }
    ctx->found = std::move(_found);
    ctx->finish = std::move(_finish);
    ctx->looking_in = std::move(_looking_in);

    m_Impl->worker = std::thread([ctx = std::move(ctx)] {
        RunSearch(*ctx);
        ctx->impl->running.store(false, std::memory_order_release);
        if( ctx->finish )
            ctx->finish();
    });

    return true;
}

void ParallelContentSearch::Stop()
{
    m_Impl->cancel.store(1, std::memory_order_release);
}

void ParallelContentSearch::Wait()
{
    if( m_Impl->worker.joinable() )
        m_Impl->worker.join();
}

bool ParallelContentSearch::IsRunning() const
{
    return m_Impl->running.load(std::memory_order_acquire);
}

uint64_t ParallelContentSearch::FilesScanned() const
{
    return m_Impl->files_scanned.load(std::memory_order_relaxed);
}

uint64_t ParallelContentSearch::FilesSkipped() const
{
    return m_Impl->files_skipped.load(std::memory_order_relaxed);
}

uint64_t ParallelContentSearch::Matches() const
{
    return m_Impl->matches.load(std::memory_order_relaxed);
}

} // namespace nc::core
