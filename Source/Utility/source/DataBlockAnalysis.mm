// Copyright (C) 2013-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "../include/Utility/DataBlockAnalysis.h"
#include <algorithm>
#include <cstdint>
#include <cstdlib>
#include <cstring>

namespace {

inline void DataBlockStepUTF8(const unsigned char _b, size_t &_pending, int &_errors) noexcept
{
    if( _pending == 0 ) {
        if( (_b & 0x80) == 0 ) {
            return;
        }
        else if( (_b & 0xE0) == 0xC0 ) {
            _pending = 1;
        }
        else if( (_b & 0xF0) == 0xE0 ) {
            _pending = 2;
        }
        else if( (_b & 0xF8) == 0xF0 ) {
            _pending = 3;
        }
        else {
            ++_errors;
        }
    }
    else {
        if( (_b & 0xC0) != 0x80 ) {
            ++_errors;
            _pending = 0;
        }
        else {
            --_pending;
        }
    }
}

inline void DataBlockStepUTF16(const uint16_t _val, bool &_pending_high, int &_errors) noexcept
{
    if( _pending_high ) {
        if( _val >= 0xDC00 && _val <= 0xDFFF ) {
            _pending_high = false;
            return;
        }
        ++_errors;
        _pending_high = false;
    }

    if( _val >= 0xD800 && _val <= 0xDBFF ) {
        _pending_high = true;
    }
    else if( _val >= 0xDC00 && _val <= 0xDFFF ) {
        ++_errors;
    }
}

int DataBlockUTF8Errors(const unsigned char *_bytes, size_t _n) noexcept
{
    int errors = 0;
    size_t pending = 0;
    for( size_t i = 0; i < _n; ++i )
        DataBlockStepUTF8(_bytes[i], pending, errors);
    // we DO NOT check trail issues, since data window can be cut from original big data with fixed
    // size without respect to format
    return errors;
}

} // namespace

// a very few checks implemented now, will be expanding later
// here we assume that _data is taken without odd dword offset (1, 2, 3 bytes offset)
// TODO: check for UTF16 BOM. nobody use it, but we should
// TODO: UTF-7 & UTF-32
int DoStaticDataBlockAnalysis(const void *_data, size_t _bytes_amount, StaticDataBlockAnalysis *_output)
{
    if( _bytes_amount < 4 ) // we need some reasonable data amount to do any prediction
    {
        memset(_output, 0, sizeof(*_output));
        _output->is_binary = true; // the most harmless way is to treat tiny files as binary ones
        return -1;
    }

    constexpr size_t kMaxAnalysisBytes = 65536;
    const size_t scan_bytes = std::min(_bytes_amount, kMaxAnalysisBytes);
    const unsigned char *const bytes = reinterpret_cast<const unsigned char *>(_data);

    int byte_zeros_count = 0;
    int word_zeros_count = 0;
    int inv_utf8 = 0;
    size_t utf8_pending = 0;
    int inv_utf16le = 0;
    bool le_pending_high = false;
    int inv_utf16be = 0;
    bool be_pending_high = false;
    int utf16le_spaces = 0;
    int utf16be_spaces = 0;

    const size_t word_count = scan_bytes / 2;
    for( size_t w = 0; w < word_count; ++w ) {
        const unsigned char b0 = bytes[w * 2];
        const unsigned char b1 = bytes[w * 2 + 1];

        byte_zeros_count += (b0 == 0 ? 1 : 0) + (b1 == 0 ? 1 : 0);
        DataBlockStepUTF8(b0, utf8_pending, inv_utf8);
        DataBlockStepUTF8(b1, utf8_pending, inv_utf8);

        const auto word_le = static_cast<uint16_t>(b0 | (static_cast<uint16_t>(b1) << 8));
        const auto word_be = static_cast<uint16_t>(b1 | (static_cast<uint16_t>(b0) << 8));

        word_zeros_count += (word_le == 0) ? 1 : 0;
        utf16le_spaces += (word_le == 0x0020) ? 1 : 0;
        utf16be_spaces += (word_le == 0x2000) ? 1 : 0;

        DataBlockStepUTF16(word_le, le_pending_high, inv_utf16le);
        DataBlockStepUTF16(word_be, be_pending_high, inv_utf16be);
    }

    if( le_pending_high ) {
        if( scan_bytes < _bytes_amount && scan_bytes + 2 <= _bytes_amount ) {
            const auto next_le =
                static_cast<uint16_t>(bytes[scan_bytes] | (static_cast<uint16_t>(bytes[scan_bytes + 1]) << 8));
            if( next_le < 0xDC00 || next_le > 0xDFFF )
                ++inv_utf16le;
        }
        else {
            ++inv_utf16le;
        }
    }

    if( (scan_bytes & 1U) != 0 ) {
        const unsigned char b = bytes[scan_bytes - 1];
        byte_zeros_count += (b == 0 ? 1 : 0);
        DataBlockStepUTF8(b, utf8_pending, inv_utf8);
    }

    _output->can_be_utf8 = inv_utf8 == 0;
    _output->can_be_utf16_le = inv_utf16le == 0;
    _output->likely_utf16_le = _output->can_be_utf16_le && utf16le_spaces > utf16be_spaces * 100;
    _output->can_be_utf16_be = inv_utf16be == 0;
    _output->likely_utf16_be = _output->can_be_utf16_be && utf16be_spaces > utf16le_spaces * 100;

    _output->is_binary =
        (_output->likely_utf16_le || _output->likely_utf16_be) ? word_zeros_count != 0 : byte_zeros_count != 0;

    return 0;
}

bool IsValidUTF8String(const void *_data, size_t _bytes_amount)
{
    return DataBlockUTF8Errors(reinterpret_cast<const unsigned char *>(_data), _bytes_amount) == 0;
}
