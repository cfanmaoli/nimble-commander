// Copyright (C) 2026 NC Fork contributors. Subject to GNU General Public License version 3.
#include <Viewer/BufferSearch.h>

#include <nc_ripgrep.h>

#include <algorithm>
#include <array>

namespace nc::viewer {

namespace {

int HexNibble(char _ch) noexcept
{
    if( _ch >= '0' && _ch <= '9' )
        return _ch - '0';
    if( _ch >= 'a' && _ch <= 'f' )
        return 10 + (_ch - 'a');
    if( _ch >= 'A' && _ch <= 'F' )
        return 10 + (_ch - 'A');
    return -1;
}

nc_rg_buffer_options_t MakeBufferOpts(const BufferSearchQuery &_query) noexcept
{
    return nc_rg_buffer_options_t{
        .pattern = _query.pattern.data(),
        .pattern_len = _query.pattern.size(),
        .is_regex = _query.is_regex && !_query.is_hex_bytes,
        .case_sensitive = _query.case_sensitive,
        .whole_word = _query.whole_word && !_query.is_hex_bytes,
        .is_hex_bytes = _query.is_hex_bytes,
    };
}

uint64_t ComputeOverlap(const BufferSearchQuery &_query, uint64_t _window_size) noexcept
{
    if( _window_size <= 1 )
        return 0;
    const uint64_t max_overlap = _window_size / 4;
    if( _query.is_hex_bytes ) {
        const uint64_t need = (_query.pattern.size() > 1) ? (_query.pattern.size() - 1) : 0;
        return std::min(need, max_overlap);
    }
    if( _query.is_regex ) {
        return std::min<uint64_t>(65536, max_overlap);
    }
    const uint64_t need = _query.pattern.size() + 4;
    return std::min(need, max_overlap);
}

BufferSearchResult SearchForwardRange(nc::vfs::FileWindow &_window,
                                      uint64_t _range_begin,
                                      uint64_t _range_end,
                                      uint64_t _overlap,
                                      const BufferSearchQuery &_query,
                                      const std::function<bool()> &_cancel)
{
    const uint64_t file_size = _window.FileSize();
    const uint64_t win_size = _window.WindowSize();
    if( file_size == 0 || win_size == 0 || _range_begin >= _range_end || _range_begin >= file_size )
        return {.status = BufferSearchResult::Status::NotFound};

    const uint64_t clamped_end = std::min(_range_end, file_size);
    const nc_rg_buffer_options_t opts = MakeBufferOpts(_query);
    std::array<char, 512> err_buf{};

    uint64_t pos = _range_begin;
    while( pos < clamped_end ) {
        if( _cancel && _cancel() )
            return {.status = BufferSearchResult::Status::Cancelled};

        const uint64_t desired_win = (pos > 0 && !_query.is_hex_bytes) ? (pos - 1) : pos;
        const uint64_t max_win_pos = (file_size > win_size) ? (file_size - win_size) : 0;
        const uint64_t target_win = std::min(desired_win, max_win_pos);

        if( target_win != _window.WindowPos() ) {
            if( !_window.MoveWindow(static_cast<size_t>(target_win)) )
                return {.status = BufferSearchResult::Status::IOError};
        }

        const uint64_t win_pos = _window.WindowPos();
        const uint64_t win_end = win_pos + _window.WindowSize();
        const size_t local_start = (pos > win_pos) ? static_cast<size_t>(pos - win_pos) : 0;
        const size_t search_len = static_cast<size_t>(std::min(win_end, clamped_end) - win_pos);

        nc_rg_match_t match{};
        const int rc = nc_rg_find_in_buffer(static_cast<const uint8_t *>(_window.Window()),
                                            search_len,
                                            local_start,
                                            true,
                                            &opts,
                                            &match,
                                            err_buf.data(),
                                            err_buf.size());
        if( rc < 0 ) {
            return {
                .status = BufferSearchResult::Status::InvalidRegex,
                .error_message = std::string{err_buf.data()},
            };
        }
        if( rc > 0 ) {
            return {
                .status = BufferSearchResult::Status::Found,
                .range = CFRangeMake(static_cast<CFIndex>(win_pos + match.offset), static_cast<CFIndex>(match.len)),
            };
        }

        if( win_end >= clamped_end )
            break;

        const uint64_t step_back = std::min<uint64_t>(_overlap, _window.WindowSize() - 1);
        const uint64_t next_pos = win_end - step_back;
        pos = std::max(pos + 1, next_pos);
    }

    return {.status = BufferSearchResult::Status::NotFound};
}

BufferSearchResult SearchBackwardRange(nc::vfs::FileWindow &_window,
                                       uint64_t _range_begin,
                                       uint64_t _range_end,
                                       uint64_t _overlap,
                                       const BufferSearchQuery &_query,
                                       const std::function<bool()> &_cancel)
{
    const uint64_t file_size = _window.FileSize();
    const uint64_t win_size = _window.WindowSize();
    if( file_size == 0 || win_size == 0 || _range_begin >= _range_end || _range_begin >= file_size )
        return {.status = BufferSearchResult::Status::NotFound};

    const nc_rg_buffer_options_t opts = MakeBufferOpts(_query);
    std::array<char, 512> err_buf{};

    uint64_t end = std::min(_range_end, file_size);
    while( end > _range_begin ) {
        if( _cancel && _cancel() )
            return {.status = BufferSearchResult::Status::Cancelled};

        const uint64_t win_end_target = std::min(file_size, end + 1);
        const uint64_t target_win = (win_end_target > win_size) ? (win_end_target - win_size) : 0;

        if( target_win != _window.WindowPos() ) {
            if( !_window.MoveWindow(static_cast<size_t>(target_win)) )
                return {.status = BufferSearchResult::Status::IOError};
        }

        const uint64_t win_pos = _window.WindowPos();
        const size_t local_end = (end > win_pos) ? static_cast<size_t>(end - win_pos) : 0;

        nc_rg_match_t match{};
        const int rc = nc_rg_find_in_buffer(static_cast<const uint8_t *>(_window.Window()),
                                            _window.WindowSize(),
                                            local_end,
                                            false,
                                            &opts,
                                            &match,
                                            err_buf.data(),
                                            err_buf.size());
        if( rc < 0 ) {
            return {
                .status = BufferSearchResult::Status::InvalidRegex,
                .error_message = std::string{err_buf.data()},
            };
        }
        if( rc > 0 ) {
            const uint64_t global_off = win_pos + match.offset;
            if( global_off >= _range_begin ) {
                return {
                    .status = BufferSearchResult::Status::Found,
                    .range = CFRangeMake(static_cast<CFIndex>(global_off), static_cast<CFIndex>(match.len)),
                };
            }
        }

        if( win_pos <= _range_begin )
            break;

        const uint64_t step_fwd = std::min<uint64_t>(_overlap, _window.WindowSize() - 1);
        const uint64_t next_end = win_pos + step_fwd;
        if( next_end >= end )
            end -= 1;
        else
            end = next_end;
    }

    return {.status = BufferSearchResult::Status::NotFound};
}

} // namespace

std::optional<std::vector<uint8_t>> ParseHexBytePattern(std::string_view _input)
{
    std::vector<uint8_t> bytes;
    size_t i = 0;
    const size_t n = _input.size();
    while( i < n ) {
        const char ch = _input[i];
        if( ch == ' ' || ch == '\t' || ch == ',' || ch == ':' || ch == '-' ) {
            ++i;
            continue;
        }
        if( ch == '0' && (i + 1) < n && (_input[i + 1] == 'x' || _input[i + 1] == 'X') ) {
            i += 2;
            if( i >= n || HexNibble(_input[i]) < 0 )
                return std::nullopt;
            continue;
        }
        const int hi = HexNibble(ch);
        if( hi < 0 || (i + 1) >= n )
            return std::nullopt;
        const int lo = HexNibble(_input[i + 1]);
        if( lo < 0 )
            return std::nullopt;
        bytes.push_back(static_cast<uint8_t>((hi << 4) | lo));
        i += 2;
    }
    if( bytes.empty() )
        return std::nullopt;
    return bytes;
}

std::optional<std::string> ValidateSearchRegex(std::string_view _pattern, bool _case_sensitive, bool _whole_word)
{
    std::array<char, 512> err_buf{};
    const int rc = nc_rg_validate_regex(
        _pattern.data(), _pattern.size(), _case_sensitive, _whole_word, err_buf.data(), err_buf.size());
    if( rc == 0 )
        return std::nullopt;
    return std::string{err_buf.data()};
}

BufferSearchResult SearchInFileWindow(nc::vfs::FileWindow &_window,
                                      uint64_t _start_offset,
                                      bool _forward,
                                      const BufferSearchQuery &_query,
                                      const std::function<bool()> &_cancel)
{
    if( _query.pattern.empty() || !_window.FileOpened() || _window.FileSize() == 0 )
        return {.status = BufferSearchResult::Status::NotFound};

    if( _query.is_regex && !_query.is_hex_bytes ) {
        if( const auto err = ValidateSearchRegex(_query.pattern, _query.case_sensitive, _query.whole_word) ) {
            return {
                .status = BufferSearchResult::Status::InvalidRegex,
                .error_message = *err,
            };
        }
    }

    const uint64_t file_size = _window.FileSize();
    const uint64_t overlap = ComputeOverlap(_query, _window.WindowSize());

    if( _forward ) {
        const uint64_t start = std::min(_start_offset, file_size);
        if( start < file_size ) {
            const auto res = SearchForwardRange(_window, start, file_size, overlap, _query, _cancel);
            if( res.status != BufferSearchResult::Status::NotFound )
                return res;
        }
        if( start > 0 ) {
            const uint64_t wrap_end = std::min(file_size, start + overlap);
            auto res = SearchForwardRange(_window, 0, wrap_end, overlap, _query, _cancel);
            if( res.status == BufferSearchResult::Status::Found ) {
                res.wrapped = true;
                return res;
            }
            if( res.status != BufferSearchResult::Status::NotFound )
                return res;
        }
        return {.status = BufferSearchResult::Status::NotFound};
    }

    const uint64_t start = std::min(_start_offset, file_size);
    if( start > 0 ) {
        const auto res = SearchBackwardRange(_window, 0, start, overlap, _query, _cancel);
        if( res.status != BufferSearchResult::Status::NotFound )
            return res;
    }
    if( start < file_size ) {
        const uint64_t wrap_begin = (start > overlap) ? (start - overlap) : 0;
        auto res = SearchBackwardRange(_window, wrap_begin, file_size, overlap, _query, _cancel);
        if( res.status == BufferSearchResult::Status::Found ) {
            res.wrapped = true;
            return res;
        }
        if( res.status != BufferSearchResult::Status::NotFound )
            return res;
    }
    return {.status = BufferSearchResult::Status::NotFound};
}

WindowSearchMatches FindAllMatchesInWindow(const uint8_t *_data,
                                           size_t _size,
                                           uint64_t _window_pos,
                                           const BufferSearchQuery &_query,
                                           size_t _max_ranges)
{
    WindowSearchMatches out;
    if( _data == nullptr || _size == 0 || _query.pattern.empty() )
        return out;

    const nc_rg_buffer_options_t opts = MakeBufferOpts(_query);
    std::vector<nc_rg_match_t> raw(_max_ranges);
    size_t total = 0;
    std::array<char, 512> err_buf{};

    const int64_t written =
        nc_rg_find_all_in_buffer(_data, _size, &opts, raw.data(), raw.size(), &total, err_buf.data(), err_buf.size());
    if( written < 0 ) {
        out.invalid_regex = true;
        out.error_message = err_buf.data();
        return out;
    }

    out.total_count = total;
    out.ranges.reserve(static_cast<size_t>(written));
    for( int64_t i = 0; i < written; ++i ) {
        const auto &m = raw[static_cast<size_t>(i)];
        out.ranges.push_back(CFRangeMake(static_cast<CFIndex>(_window_pos + m.offset), static_cast<CFIndex>(m.len)));
    }
    return out;
}

} // namespace nc::viewer
