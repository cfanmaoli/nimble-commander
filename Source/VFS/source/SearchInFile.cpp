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
    const uint8_t first_lower = fold(static_cast<uint8_t>(_needle[0]));
    const uint8_t first_upper =
        (first_lower >= 'a' && first_lower <= 'z') ? static_cast<uint8_t>(first_lower - 'a' + 'A') : first_lower;
    const size_t limit = _haystack_len - _needle.size();

    for( size_t i = 0; i <= limit; ++i ) {
        const uint8_t c = _haystack[i];
        if( c != first_lower && c != first_upper )
            continue;
        bool match = true;
        for( size_t j = 1; j < _needle.size(); ++j ) {
            if( fold(_haystack[i + j]) != fold(static_cast<uint8_t>(_needle[j])) ) {
                match = false;
                break;
            }
        }
        if( match )
            return _haystack + i;
    }
    return nullptr;
}

} // namespace

SearchInFile::SearchInFile(nc::vfs::FileWindow &_file) : m_File(_file)
{
    if( !m_File.FileOpened() )
        throw std::invalid_argument("SearchInFile: FileWindow should be opened");
    m_Position = _file.WindowPos();
    m_DecodedBuffer = std::make_unique<uint16_t[]>(_file.WindowSize());
    m_DecodedBufferIndx = std::make_unique<uint32_t[]>(_file.WindowSize());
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
    const auto is_valid = (m_File.FileSize() > 0 && _pos < m_File.FileSize()) || _pos == 0;
    if( !is_valid )
        throw std::out_of_range("SearchInFile::MoveCurrentPosition: invalid index");

    m_Position = _pos;

    // TODO: what to do when moving fails?
    if( m_File.WindowSize() + m_Position > m_File.FileSize() )
        std::ignore = m_File.MoveWindow(m_File.FileSize() - m_File.WindowSize());
    else
        std::ignore = m_File.MoveWindow(m_Position);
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
    const size_t max_bytes_per_unichar =
        (m_TextSearchEncoding == utility::Encoding::ENCODING_UTF8) ? size_t{3} : size_t{m_MaximumCodeUnit};
    const size_t tail_overlap = needle_unichars * max_bytes_per_unichar;

    // Fast path for pure-ASCII non-whole-phrase searches in UTF-8 or single-byte encodings:
    // scans raw window bytes directly without allocating/decoding millions of UniChars per window.
    const bool can_use_raw_ascii =
        !m_SearchOptionsBits.find_whole_phrase && (m_TextSearchEncoding == utility::Encoding::ENCODING_UTF8 ||
                                                   utility::BytesForCodeUnit(m_TextSearchEncoding) == 1);
    const std::optional<std::string> ascii_needle =
        can_use_raw_ascii ? ExtractPureAsciiNeedle(m_RequestedTextSearch) : std::nullopt;

    while( true ) {
        if( m_Position >= m_File.FileSize() )
            break; // when finished searching

        if( _checker && _checker() )
            return Response::Canceled;

        // move our load window inside a file
        size_t window_pos = m_Position;
        size_t left_window_gap = 0;
        if( window_pos + m_File.WindowSize() > m_File.FileSize() ) {
            window_pos = m_File.FileSize() - m_File.WindowSize();
            left_window_gap = m_Position - window_pos;
        }
        if( !m_File.MoveWindow(window_pos) )
            return Response::IOErr;
        assert(m_Position >= m_File.WindowPos() &&
               m_Position < m_File.WindowPos() + m_File.WindowSize()); // sanity check

        if( ascii_needle && ascii_needle->size() <= m_File.WindowSize() ) {
            const auto *const slice_begin = static_cast<const uint8_t *>(m_File.Window()) + left_window_gap;
            const size_t slice_len = m_File.WindowSize() - left_window_gap;
            if( const uint8_t *const hit =
                    FindAsciiRaw(slice_begin, slice_len, *ascii_needle, m_SearchOptionsBits.case_sensitive) ) {
                const size_t rel_off = static_cast<size_t>(hit - slice_begin);
                if( _offset != nullptr )
                    *_offset = m_Position + rel_off;
                if( _bytes_len != nullptr )
                    *_bytes_len = ascii_needle->size();
                m_Position = m_Position + rel_off + ascii_needle->size();
                return Response::Found;
            }

            if( m_File.WindowPos() + m_File.WindowSize() < m_File.FileSize() ) {
                const size_t raw_overlap = !ascii_needle->empty() ? ascii_needle->size() - 1 : 0;
                const size_t step =
                    (raw_overlap < m_File.WindowSize()) ? (m_File.WindowSize() - raw_overlap) : size_t{1};
                m_Position += step;
            }
            else {
                m_Position = m_File.FileSize();
            }
            continue;
        }

        // get UniChars from this window using given encoding
        assert(utility::BytesForCodeUnit(m_TextSearchEncoding) <= 2); // TODO: support for UTF-32 in the future
        const bool isodd = (utility::BytesForCodeUnit(m_TextSearchEncoding) == 2) && ((m_File.WindowPos() & 1) == 1);
        const size_t byte_skip = left_window_gap + (isodd ? 1 : 0);
        if( byte_skip >= m_File.WindowSize() ) {
            m_Position = m_File.FileSize();
            break;
        }
        utility::InterpretAsUnichar(m_TextSearchEncoding,
                                    static_cast<const unsigned char *>(m_File.Window()) + byte_skip,
                                    m_File.WindowSize() - byte_skip,
                                    m_DecodedBuffer.get(),
                                    m_DecodedBufferIndx.get(),
                                    &m_DecodedBufferSize);

        if( m_DecodedBufferSize == 0 ) {
            m_Position = m_File.FileSize();
            break;
        }

        // use this UniChars to produce a regular CFString
        if( m_DecodedBufferString != nullptr )
            CFRelease(m_DecodedBufferString);
        m_DecodedBufferString =
            CFStringCreateWithCharactersNoCopy(nullptr, m_DecodedBuffer.get(), m_DecodedBufferSize, kCFAllocatorNull);

        const auto find_flags = m_SearchOptionsBits.case_sensitive ? 0 : kCFCompareCaseInsensitive;
        const CFRange result = CFStringFind(m_DecodedBufferString, m_RequestedTextSearch, find_flags);

        if( result.location == kCFNotFound ) {
            // lets proceed further
            if( m_File.WindowPos() + m_File.WindowSize() < m_File.FileSize() ) { // can move on
                // Leave enough tail bytes so a match straddling two windows is never cut in half,
                // while guarding against size_t underflow if the search string is >= WindowSize.
                assert(left_window_gap == 0);
                const size_t step =
                    (tail_overlap < m_File.WindowSize()) ? (m_File.WindowSize() - tail_overlap) : size_t{1};
                m_Position += step;
            }
            else { // this is the end (c)
                m_Position = m_File.FileSize();
            }
        }
        else {
            assert(size_t(result.location + result.length) <= m_DecodedBufferSize); // sanity check
            // The match may end exactly at the end of the decoded window, in which case the index
            // array has no entry for its end - the byte length of the window tail has to be used
            // instead. Reading the entry unconditionally overran the buffer by one element.
            const size_t match_end = static_cast<size_t>(result.location + result.length);
            const size_t match_end_byte =
                match_end < m_DecodedBufferSize ? m_DecodedBufferIndx[match_end] : (m_File.WindowSize() - byte_skip);
            // check for whole phrase is this option is set
            if( m_SearchOptionsBits.find_whole_phrase && !IsWholePhrase(m_DecodedBufferString, result) ) {
                // false alarm - just move position beyond found part ang go on
                m_Position = m_Position + (isodd ? 1 : 0) + match_end_byte;
                continue;
            }

            if( _offset != nullptr )
                *_offset = m_Position + (isodd ? 1 : 0) + m_DecodedBufferIndx[result.location];

            if( _bytes_len != nullptr )
                *_bytes_len = match_end_byte - m_DecodedBufferIndx[result.location];
            m_Position = m_Position + (isodd ? 1 : 0) + match_end_byte;
            return Response::Found;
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
