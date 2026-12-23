// Copyright (C) 2013-2025 Michael Kazakov. Subject to GNU General Public License version 3.
#include "SearchInFile.h"
#include <Utility/Encodings.h>
#include <VFS/FileWindow.h>
#include <algorithm>
#include <cstring>
#include <exception>
#include <string>
#include <string_view>

namespace nc::vfs {

namespace {

std::optional<std::string> ExtractPureAsciiNeedle(CFStringRef _str)
{
    if( _str == nullptr )
        return std::nullopt;
    const CFIndex len = CFStringGetLength(_str);
    if( len <= 0 )
        return std::nullopt;
    std::string out;
    out.resize(static_cast<size_t>(len));
    for( CFIndex i = 0; i < len; ++i ) {
        const UniChar ch = CFStringGetCharacterAtIndex(_str, i);
        if( ch >= 0x80 )
            return std::nullopt;
        out[static_cast<size_t>(i)] = static_cast<char>(ch);
    }
    return out;
}

std::optional<std::string> ExtractUtf8Needle(CFStringRef _str)
{
    if( _str == nullptr )
        return std::nullopt;
    const CFIndex len = CFStringGetLength(_str);
    if( len <= 0 )
        return std::nullopt;
    CFIndex used_len = 0;
    const CFRange full_range = CFRangeMake(0, len);
    if( CFStringGetBytes(_str, full_range, kCFStringEncodingUTF8, 0, false, nullptr, 0, &used_len) != len ||
        used_len <= 0 )
        return std::nullopt;
    std::string out(static_cast<size_t>(used_len), '\0');
    if( CFStringGetBytes(_str,
                         full_range,
                         kCFStringEncodingUTF8,
                         0,
                         false,
                         reinterpret_cast<UInt8 *>(out.data()),
                         used_len,
                         &used_len) != len )
        return std::nullopt;
    out.resize(static_cast<size_t>(used_len));
    return out.empty() ? std::nullopt : std::optional<std::string>{std::move(out)};
}

const uint8_t *FindAsciiRaw(const uint8_t *_haystack, size_t _haystack_len, std::string_view _needle, bool _case_sens)
{
    if( _needle.empty() || _haystack_len < _needle.size() )
        return nullptr;
    if( _case_sens ) {
        return static_cast<const uint8_t *>(::memmem(_haystack, _haystack_len, _needle.data(), _needle.size()));
    }

    const auto fold = [](uint8_t _c) noexcept -> uint8_t {
        return (_c >= 'A' && _c <= 'Z') ? static_cast<uint8_t>(_c - 'A' + 'a') : _c;
    };
    const size_t nlen = _needle.size();
    uint8_t folded_stack[256];
    std::string folded_heap;
    uint8_t *folded = folded_stack;
    if( nlen > sizeof(folded_stack) ) {
        folded_heap.resize(nlen);
        folded = reinterpret_cast<uint8_t *>(folded_heap.data());
    }
    for( size_t j = 0; j < nlen; ++j )
        folded[j] = fold(static_cast<uint8_t>(_needle[j]));

    const uint8_t first_lower = folded[0];
    const uint8_t first_upper =
        (first_lower >= 'a' && first_lower <= 'z') ? static_cast<uint8_t>(first_lower - 'a' + 'A') : first_lower;
    const uint8_t last_lower = folded[nlen - 1];
    const size_t search_span = _haystack_len - nlen + 1;

    // Use SIMD-accelerated libc memchr() to jump directly to candidate first-byte positions.
    size_t pos = 0;
    while( pos < search_span ) {
        const size_t rem = search_span - pos;
        const uint8_t *cand = nullptr;
        if( first_lower == first_upper ) {
            cand = static_cast<const uint8_t *>(std::memchr(_haystack + pos, first_lower, rem));
        }
        else {
            const size_t slab = std::min<size_t>(rem, 65536);
            const auto *const p_lo = static_cast<const uint8_t *>(std::memchr(_haystack + pos, first_lower, slab));
            const size_t hi_lim = p_lo != nullptr ? static_cast<size_t>(p_lo - (_haystack + pos)) : slab;
            const auto *const p_hi =
                hi_lim > 0 ? static_cast<const uint8_t *>(std::memchr(_haystack + pos, first_upper, hi_lim)) : nullptr;
            cand = p_hi != nullptr ? p_hi : p_lo;
            if( cand == nullptr ) {
                pos += slab;
                continue;
            }
        }
        if( cand == nullptr )
            return nullptr;

        const size_t idx = static_cast<size_t>(cand - _haystack);
        if( nlen == 1 )
            return cand;
        if( fold(_haystack[idx + nlen - 1]) == last_lower ) {
            bool match = true;
            for( size_t j = 1; j + 1 < nlen; ++j ) {
                if( fold(_haystack[idx + j]) != folded[j] ) {
                    match = false;
                    break;
                }
            }
            if( match )
                return cand;
        }
        pos = idx + 1;
    }
    return nullptr;
}

} // namespace

SearchInFile::SearchInFile(nc::vfs::FileWindow &_file) : m_File(_file)
{
    if( !m_File.FileOpened() )
        throw std::invalid_argument("SearchInFile: FileWindow should be opened");
    m_Position = _file.WindowPos();
    // m_DecodedBuffer and m_DecodedBufferIndx are allocated lazily on first non-ASCII / whole-phrase
    // decode so ASCII searches and unused instances avoid allocating 12 MiB for a 2 MiB window.
}

SearchInFile::~SearchInFile()
{
    if( m_RequestedTextSearch != nullptr )
        CFRelease(m_RequestedTextSearch);
    if( m_DecodedBufferString != nullptr )
        CFRelease(m_DecodedBufferString);
}

void SearchInFile::MoveCurrentPosition(uint64_t _pos)
{
    const size_t file_size = m_File.FileSize();
    const size_t window_size = m_File.WindowSize();
    if( file_size == 0 || _pos >= file_size ) {
        m_Position = file_size;
        return;
    }

    m_Position = _pos;

    const size_t max_win_pos = file_size > window_size ? (file_size - window_size) : size_t{0};
    const size_t target_win_pos = std::min<size_t>(m_Position, max_win_pos);
    std::ignore = m_File.MoveWindow(target_win_pos);
}

void SearchInFile::ToggleTextSearch(CFStringRef _string, utility::Encoding _encoding)
{
    if( m_RequestedTextSearch != nullptr )
        CFRelease(m_RequestedTextSearch);
    m_RequestedTextSearch = CFStringCreateCopy(nullptr, _string);
    m_TextSearchEncoding = _encoding;

    m_WorkMode = WorkMode::Text;
}

SearchInFile::Result SearchInFile::Search(const CancelChecker &_checker)
{
    if( m_WorkMode == WorkMode::Text ) {
        uint64_t offset = 0;
        uint64_t bytes_len = 0;
        Result result;
        result.response = SearchText(&offset, &bytes_len, _checker);
        if( result.response == Response::Found )
            result.location = {.offset = offset, .bytes_len = bytes_len};
        return result;
    }
    else {
        Result result;
        result.response = Response::NotFound;
        return result;
    }
}

bool SearchInFile::IsEOF() const
{
    return m_Position >= m_File.FileSize();
}

SearchInFile::Response SearchInFile::SearchText(uint64_t *_offset, uint64_t *_bytes_len, CancelChecker _checker)
{
    if( m_File.FileSize() == 0 )
        return Response::NotFound; // for singular case

    if( m_File.FileSize() < static_cast<size_t>(utility::BytesForCodeUnit(m_TextSearchEncoding)) )
        return Response::NotFound; // for singular case

    if( m_Position >= m_File.FileSize() )
        return Response::EndOfFile; // when finished searching

    if( m_RequestedTextSearch == nullptr || CFStringGetLength(m_RequestedTextSearch) <= 0 )
        return Response::Invalid;

    const size_t needle_unichars = static_cast<size_t>(CFStringGetLength(m_RequestedTextSearch));
    const size_t min_bytes_per_unichar = utility::BytesForCodeUnit(m_TextSearchEncoding);
    const size_t min_needle_bytes = needle_unichars * std::max<size_t>(1, min_bytes_per_unichar);
    const bool is_utf16 = utility::BytesForCodeUnit(m_TextSearchEncoding) == 2;
    const size_t max_bytes_per_unichar =
        (m_TextSearchEncoding == utility::Encoding::ENCODING_UTF8) ? size_t{4} : size_t{m_MaximumCodeUnit};
    const size_t raw_tail_overlap = needle_unichars * max_bytes_per_unichar;
    constexpr size_t kWholePhraseLeftContextBytes = 4;

    // Fast path for non-whole-phrase searches:
    // - Case-sensitive UTF-8 (including non-ASCII/CJK/emoji) scans raw UTF-8 bytes via memmem().
    // - Pure-ASCII searches in UTF-8 or single-byte encodings scan raw bytes via FindAsciiRaw().
    const bool can_use_raw_utf8_cs = !m_SearchOptionsBits.find_whole_phrase && m_SearchOptionsBits.case_sensitive &&
                                     m_TextSearchEncoding == utility::Encoding::ENCODING_UTF8;
    const bool can_use_raw_ascii =
        !m_SearchOptionsBits.find_whole_phrase && (m_TextSearchEncoding == utility::Encoding::ENCODING_UTF8 ||
                                                   utility::BytesForCodeUnit(m_TextSearchEncoding) == 1);
    std::optional<std::string> raw_needle;
    if( can_use_raw_utf8_cs )
        raw_needle = ExtractUtf8Needle(m_RequestedTextSearch);
    else if( can_use_raw_ascii )
        raw_needle = ExtractPureAsciiNeedle(m_RequestedTextSearch);

    size_t min_window_pos = 0;
    while( true ) {
        const size_t file_size = m_File.FileSize();
        const size_t window_size = m_File.WindowSize();
        if( file_size == 0 || window_size == 0 || file_size < window_size || m_Position >= file_size ||
            min_needle_bytes > file_size || min_needle_bytes > window_size )
            break; // finished searching, needle cannot fit in window/file, or file shrank below window size

        if( _checker && _checker() )
            return Response::Canceled;

        // Reuse the already-loaded window when m_Position lies inside it (and either covers the tail
        // or still has enough runway beyond m_Position) to avoid redundant memmove/re-reads.
        const size_t effective_overlap =
            m_SearchOptionsBits.find_whole_phrase ? (raw_tail_overlap + max_bytes_per_unichar) : raw_tail_overlap;
        const size_t cur_win_pos = m_File.WindowPos();
        const bool has_left_context = !m_SearchOptionsBits.find_whole_phrase || cur_win_pos == 0 ||
                                      (m_Position >= cur_win_pos + kWholePhraseLeftContextBytes);
        const bool can_reuse_window =
            m_File.Window() != nullptr && cur_win_pos >= min_window_pos && m_Position >= cur_win_pos &&
            m_Position < cur_win_pos + window_size && has_left_context &&
            (cur_win_pos + window_size >= file_size || (cur_win_pos + window_size - m_Position) > effective_overlap);

        size_t left_window_gap = 0;
        if( can_reuse_window ) {
            left_window_gap = m_Position - cur_win_pos;
            min_window_pos = 0;
        }
        else {
            size_t window_pos = m_Position;
            if( m_SearchOptionsBits.find_whole_phrase && window_pos > 0 ) {
                // Keep preceding bytes inside the window so IsWholePhrase() sees the true left boundary.
                window_pos =
                    window_pos > kWholePhraseLeftContextBytes ? (window_pos - kWholePhraseLeftContextBytes) : size_t{0};
                if( is_utf16 )
                    window_pos &= ~size_t{1};
            }
            window_pos = std::max(window_pos, min_window_pos);
            if( is_utf16 )
                window_pos &= ~size_t{1};
            min_window_pos = 0;
            window_pos = std::min(window_pos, file_size - window_size);
            left_window_gap = m_Position - window_pos;
            if( !m_File.MoveWindow(window_pos) )
                return Response::IOErr;
        }
        const size_t active_win_pos = m_File.WindowPos();
        if( m_Position < active_win_pos || m_Position >= active_win_pos + window_size )
            return Response::IOErr;

        if( raw_needle && raw_needle->size() <= window_size ) {
            const auto *const slice_begin = static_cast<const uint8_t *>(m_File.Window()) + left_window_gap;
            const size_t slice_len = window_size - left_window_gap;
            if( const uint8_t *const hit =
                    FindAsciiRaw(slice_begin, slice_len, *raw_needle, m_SearchOptionsBits.case_sensitive) ) {
                const size_t rel_off = static_cast<size_t>(hit - slice_begin);
                if( _offset != nullptr )
                    *_offset = m_Position + rel_off;
                if( _bytes_len != nullptr )
                    *_bytes_len = raw_needle->size();
                m_Position = m_Position + rel_off + raw_needle->size();
                return Response::Found;
            }

            if( active_win_pos + window_size < file_size ) {
                const size_t raw_overlap = !raw_needle->empty() ? raw_needle->size() - 1 : 0;
                const size_t step = (raw_overlap < window_size) ? (window_size - raw_overlap) : size_t{1};
                const size_t next_pos = active_win_pos + step;
                m_Position = next_pos > m_Position ? next_pos : (m_Position + 1);
            }
            else {
                m_Position = file_size;
            }
            continue;
        }

        // Lazily allocate UTF-16 decode buffers only when needed.
        if( !m_DecodedBuffer ) {
            m_DecodedBuffer = std::make_unique<uint16_t[]>(window_size);
            m_DecodedBufferIndx = std::make_unique<uint32_t[]>(window_size);
        }

        // get UniChars from this full window so whole-phrase left/right boundary checks see context
        assert(utility::BytesForCodeUnit(m_TextSearchEncoding) <= 2); // TODO: support for UTF-32 in the future
        const bool win_odd = is_utf16 && ((active_win_pos & 1) == 1);
        const size_t decode_start = win_odd ? size_t{1} : size_t{0};
        if( decode_start >= window_size ) {
            m_Position = file_size;
            break;
        }
        utility::InterpretAsUnichar(m_TextSearchEncoding,
                                    static_cast<const unsigned char *>(m_File.Window()) + decode_start,
                                    window_size - decode_start,
                                    m_DecodedBuffer.get(),
                                    m_DecodedBufferIndx.get(),
                                    &m_DecodedBufferSize);

        if( m_DecodedBufferSize == 0 ) {
            m_Position = file_size;
            break;
        }

        // use this UniChars to produce a regular CFString
        if( m_DecodedBufferString != nullptr )
            CFRelease(m_DecodedBufferString);
        m_DecodedBufferString =
            CFStringCreateWithCharactersNoCopy(nullptr, m_DecodedBuffer.get(), m_DecodedBufferSize, kCFAllocatorNull);

        const size_t desired_gap = left_window_gap + ((is_utf16 && ((m_Position & 1) == 1)) ? size_t{1} : size_t{0});
        const size_t min_rel_byte = desired_gap > decode_start ? (desired_gap - decode_start) : size_t{0};
        const uint32_t *const idx_begin = m_DecodedBufferIndx.get();
        const uint32_t *const idx_end = idx_begin + m_DecodedBufferSize;
        const auto start_it = std::lower_bound(idx_begin, idx_end, static_cast<uint32_t>(min_rel_byte));

        const auto find_flags = m_SearchOptionsBits.case_sensitive ? 0 : kCFCompareCaseInsensitive;
        const CFIndex decoded_len = static_cast<CFIndex>(m_DecodedBufferSize);
        const size_t decoded_byte_limit =
            is_utf16 ? ((window_size - decode_start) & ~size_t{1}) : (window_size - decode_start);
        bool deferred_tail_match = false;
        CFIndex search_loc = static_cast<CFIndex>(start_it - idx_begin);
        while( search_loc < decoded_len ) {
            CFRange result{};
            if( !CFStringFindWithOptions(m_DecodedBufferString,
                                         m_RequestedTextSearch,
                                         CFRangeMake(search_loc, decoded_len - search_loc),
                                         find_flags,
                                         &result) ) {
                break;
            }
            assert(size_t(result.location + result.length) <= m_DecodedBufferSize); // sanity check
            // The match may end exactly at the end of the decoded window, in which case the index
            // array has no entry for its end - the byte length of the window tail has to be used
            // instead. Reading the entry unconditionally overran the buffer by one element.
            const size_t match_end = static_cast<size_t>(result.location + result.length);
            if( m_SearchOptionsBits.find_whole_phrase && match_end == m_DecodedBufferSize &&
                active_win_pos + window_size < file_size ) {
                // Defer directly to a window anchored at the match start (plus left context) so
                // the trailing boundary character is visible even for needles > window_size / 2.
                const size_t match_start_pos = active_win_pos + decode_start + m_DecodedBufferIndx[result.location];
                if( match_start_pos <= active_win_pos + kWholePhraseLeftContextBytes && result.location > 0 ) {
                    const size_t prev_char_pos =
                        active_win_pos + decode_start + m_DecodedBufferIndx[result.location - 1];
                    if( prev_char_pos > active_win_pos ) {
                        // Strictly advance the window while keeping the full preceding character intact.
                        min_window_pos = prev_char_pos;
                        m_Position = match_start_pos;
                    }
                    else {
                        m_Position = match_start_pos > m_Position ? match_start_pos : (m_Position + 1);
                    }
                }
                else {
                    m_Position = match_start_pos > m_Position ? match_start_pos : (m_Position + 1);
                }
                deferred_tail_match = true;
                break;
            }
            const size_t match_end_byte =
                match_end < m_DecodedBufferSize ? m_DecodedBufferIndx[match_end] : decoded_byte_limit;
            // check for whole phrase if this option is set
            if( m_SearchOptionsBits.find_whole_phrase && !IsWholePhrase(m_DecodedBufferString, result) ) {
                // Advance within the already-decoded buffer by 1 code unit so overlapping matches
                // (e.g. "hellohello") are never skipped and we never re-decode the whole window.
                search_loc = result.location + 1;
                continue;
            }

            if( _offset != nullptr )
                *_offset = active_win_pos + decode_start + m_DecodedBufferIndx[result.location];

            if( _bytes_len != nullptr )
                *_bytes_len = match_end_byte - m_DecodedBufferIndx[result.location];
            m_Position = active_win_pos + decode_start + match_end_byte;
            return Response::Found;
        }
        if( deferred_tail_match )
            continue;

        // No match in the remaining decoded slice - advance to the next overlapping window.
        if( active_win_pos + window_size < file_size ) {
            // Leave enough tail bytes so a match straddling two windows is never cut in half,
            // while guarding against size_t underflow if the search string is >= WindowSize.
            const size_t capped_overlap = std::min(effective_overlap, window_size / 2);
            const size_t step = (capped_overlap < window_size) ? (window_size - capped_overlap) : size_t{1};
            const size_t next_pos = active_win_pos + step;
            m_Position = next_pos > m_Position ? next_pos : (m_Position + 1);
        }
        else { // this is the end (c)
            m_Position = file_size;
        }
    }

    return Response::NotFound;
}

CFStringRef SearchInFile::TextSearchString()
{
    return m_RequestedTextSearch;
}

utility::Encoding SearchInFile::TextSearchEncoding()
{
    return m_TextSearchEncoding;
}

void SearchInFile::SetSearchOptions(Options _options)
{
    m_SearchOptions = _options;
}

SearchInFile::Options SearchInFile::SearchOptions() const
{
    return m_SearchOptions;
}

bool SearchInFile::IsWholePhrase(CFStringRef _string, CFRange _range)
{
    static const auto alphanumeric = CFCharacterSetGetPredefined(kCFCharacterSetAlphaNumeric);
    assert(_range.length > 0);
    assert(_range.location >= 0);

    if( _range.location > 0 ) {
        const auto character = CFStringGetCharacterAtIndex(_string, _range.location - 1);
        if( CFCharacterSetIsCharacterMember(alphanumeric, character) )
            return false;
    }

    if( _range.location + _range.length < CFStringGetLength(_string) ) {
        const auto character = CFStringGetCharacterAtIndex(_string, _range.location + _range.length);
        if( CFCharacterSetIsCharacterMember(alphanumeric, character) )
            return false;
    }

    return true;
}

} // namespace nc::vfs
