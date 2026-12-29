// Copyright (C) 2019-2025 Michael Kazakov. Subject to GNU General Public License version 3.
#include "HexModeProcessing.h"

#include <string>

namespace nc::viewer {

std::vector<HexModeSplitter::Line> HexModeSplitter::Split(const Source &_source)
{
    const int bytes_per_row = _source.bytes_per_row;
    if( bytes_per_row <= 0 )
        throw std::invalid_argument("HexModeSplitter: bytes_per_row can't be less than 1");
    const auto &working_set = *_source.working_set;

    const long window_bytes_pos = working_set.GlobalOffset();
    const int window_bytes_size = working_set.BytesLength();
    const int window_chars_size = working_set.Length();
    const int *const byte_offsets = working_set.CharactersByteOffsets();

    std::vector<HexModeSplitter::Line> result_lines;
    result_lines.reserve(static_cast<size_t>((window_bytes_size / bytes_per_row) + 2));

    int char_index = 0;
    for( int byte_index = 0; byte_index < window_bytes_size; ) {
        Line line;
        line.row_bytes_start = byte_index;
        const int row_capacity =
            byte_index == 0 ? bytes_per_row - int(window_bytes_pos % bytes_per_row) : bytes_per_row;
        line.row_bytes_num = std::min(row_capacity, window_bytes_size - byte_index);
        const int row_end = byte_index + line.row_bytes_num;

        // A character belongs to the row containing its start. Its bytes may continue into the
        // next row, and UTF-16 surrogate halves with the same start must stay together.
        line.chars_start = char_index;
        while( char_index < window_chars_size && byte_offsets[char_index] < row_end )
            ++char_index;
        line.chars_num = char_index - line.chars_start;
        line.string_bytes_start = line.chars_num > 0 ? byte_offsets[line.chars_start] : byte_index;
        line.string_bytes_num = line.chars_num > 0 ? byte_offsets[char_index] - line.string_bytes_start : 0;

        result_lines.push_back(line);
        byte_index = row_end;
    }

    return result_lines;
}

base::CFPtr<CFStringRef> HexModeSplitter::MakeAddressString(const int _row_bytes_start,
                                                            const long _working_set_global_offset,
                                                            const int _bytes_per_line,
                                                            const int _hex_digits_in_address)
{
    constexpr int max_hex_length = 64;
    if( _hex_digits_in_address > max_hex_length )
        throw std::invalid_argument("HexModeSplitter::MakeAddressString _hex_digits_in_address "
                                    "is loo big.");
    if( _hex_digits_in_address < 0 )
        throw std::invalid_argument("HexModeSplitter::MakeAddressString _hex_digits_in_address "
                                    "can't be less than 0");

    const long unrounded_row_offset = long(_row_bytes_start) + _working_set_global_offset;
    const long row_offset = unrounded_row_offset - (unrounded_row_offset % _bytes_per_line);

    char16_t buffer[max_hex_length];

    long offset = row_offset;
    for( int char_ind = _hex_digits_in_address - 1; char_ind >= 0; --char_ind ) {
        buffer[char_ind] = m_4Bits_To_Char[offset & 0xF];
        offset >>= 4;
    }

    const auto str =
        CFStringCreateWithCharacters(nullptr, reinterpret_cast<const UniChar *>(buffer), _hex_digits_in_address);
    return base::CFPtr<CFStringRef>::adopt(str);
}

void HexModeSplitter::Fill(const std::byte *const _first,
                           const std::byte *const _last,
                           char16_t *const _buffer,
                           const char16_t _gap_symbol) noexcept
{
    auto target = _buffer;
    for( auto source = _first; source < _last; source += 1, target += 3 ) {
        const auto c = static_cast<int>(*source);
        const auto lower_4bits = m_4Bits_To_Char[c & 0x0F];
        const auto upper_4bits = m_4Bits_To_Char[(c & 0xF0) >> 4];
        target[0] = upper_4bits;
        target[1] = lower_4bits;
        target[2] = _gap_symbol;
    }
}

base::CFPtr<CFStringRef> HexModeSplitter::MakeBytesHexString(const std::byte *const _first,
                                                             const std::byte *const _last,
                                                             const char16_t _gap_symbol)
{
    const size_t size = static_cast<size_t>(_last - _first);
    constexpr size_t chars_per_byte = 3;
    constexpr size_t max_bytes_via_alloca = 1024;
    if( size == 0 ) {
        const auto str = CFStringCreateWithCharacters(nullptr, nullptr, 0ull);
        return base::CFPtr<CFStringRef>::adopt(str);
    }
    else if( size * chars_per_byte * sizeof(char16_t) < max_bytes_via_alloca ) {
        auto buffer = static_cast<char16_t *>(alloca(size * chars_per_byte * sizeof(char16_t)));
        Fill(_first, _last, buffer, _gap_symbol);
        const auto str = CFStringCreateWithCharacters(
            nullptr, reinterpret_cast<const UniChar *>(buffer), (size * chars_per_byte) - 1);
        return base::CFPtr<CFStringRef>::adopt(str);
    }
    else {
        std::u16string buffer(size * chars_per_byte, static_cast<char16_t>(0));
        Fill(_first, _last, buffer.data(), _gap_symbol);
        const auto str = CFStringCreateWithCharacters(
            nullptr, reinterpret_cast<const UniChar *>(buffer.data()), (size * chars_per_byte) - 1);
        return base::CFPtr<CFStringRef>::adopt(str);
    }
}

} // namespace nc::viewer
