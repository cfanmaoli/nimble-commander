// Copyright (C) 2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#include "HexModeInspector.h"

#include <array>
#include <cmath>
#include <cstdio>
#include <cstring>

namespace nc::viewer {

namespace {

constexpr char g_HexDigits[16] = {'0', '1', '2', '3', '4', '5', '6', '7', '8', '9', 'A', 'B', 'C', 'D', 'E', 'F'};

uint8_t ByteAt(std::span<const std::byte> _bytes, size_t _index) noexcept
{
    return std::to_integer<uint8_t>(_bytes[_index]);
}

uint16_t ReadU16(std::span<const std::byte> _bytes, bool _big_endian) noexcept
{
    if( _big_endian ) {
        return static_cast<uint16_t>((static_cast<uint16_t>(ByteAt(_bytes, 0)) << 8U) |
                                     static_cast<uint16_t>(ByteAt(_bytes, 1)));
    }
    return static_cast<uint16_t>(static_cast<uint16_t>(ByteAt(_bytes, 0)) |
                                 (static_cast<uint16_t>(ByteAt(_bytes, 1)) << 8U));
}

uint32_t ReadU32(std::span<const std::byte> _bytes, bool _big_endian) noexcept
{
    if( _big_endian ) {
        return (static_cast<uint32_t>(ByteAt(_bytes, 0)) << 24U) | (static_cast<uint32_t>(ByteAt(_bytes, 1)) << 16U) |
               (static_cast<uint32_t>(ByteAt(_bytes, 2)) << 8U) | static_cast<uint32_t>(ByteAt(_bytes, 3));
    }
    return static_cast<uint32_t>(ByteAt(_bytes, 0)) | (static_cast<uint32_t>(ByteAt(_bytes, 1)) << 8U) |
           (static_cast<uint32_t>(ByteAt(_bytes, 2)) << 16U) | (static_cast<uint32_t>(ByteAt(_bytes, 3)) << 24U);
}

uint64_t ReadU64(std::span<const std::byte> _bytes, bool _big_endian) noexcept
{
    uint64_t result = 0;
    if( _big_endian ) {
        for( size_t i = 0; i < 8; ++i )
            result = (result << 8U) | static_cast<uint64_t>(ByteAt(_bytes, i));
    }
    else {
        for( size_t i = 0; i < 8; ++i )
            result |= static_cast<uint64_t>(ByteAt(_bytes, i)) << (i * 8U);
    }
    return result;
}

bool IsSnippetWordChar(char16_t _c) noexcept
{
    if( (_c >= u'A' && _c <= u'Z') || (_c >= u'a' && _c <= u'z') || (_c >= u'0' && _c <= u'9') || _c == u'_' )
        return true;
    return _c >= 0x00C0 && _c != 0xFFFD;
}

} // namespace

HexByteCategory ClassifyHexByte(std::byte _b) noexcept
{
    const auto v = std::to_integer<uint8_t>(_b);
    if( v == 0x00 )
        return HexByteCategory::Null;
    if( v >= 0x20 && v <= 0x7E )
        return HexByteCategory::PrintableASCII;
    if( v < 0x20 || v == 0x7F )
        return HexByteCategory::Control;
    return HexByteCategory::HighByte;
}

HexInspectorValues DecodeHexInspectorValues(std::span<const std::byte> _bytes, bool _big_endian) noexcept
{
    HexInspectorValues out;
    if( _bytes.empty() )
        return out;

    out.valid = true;
    const uint8_t b0 = ByteAt(_bytes, 0);
    out.byte_value = b0;
    out.u8 = b0;
    int8_t s8 = 0;
    std::memcpy(&s8, &b0, sizeof(s8));
    out.i8 = s8;

    out.binary.resize(8);
    for( size_t bit = 0; bit < 8; ++bit )
        out.binary[bit] = ((b0 >> (7U - bit)) & 1U) != 0 ? '1' : '0';

    if( _bytes.size() >= 2 ) {
        const uint16_t v16 = ReadU16(_bytes, _big_endian);
        out.u16 = v16;
        int16_t s16 = 0;
        std::memcpy(&s16, &v16, sizeof(s16));
        out.i16 = s16;
    }

    if( _bytes.size() >= 4 ) {
        const uint32_t v32 = ReadU32(_bytes, _big_endian);
        out.u32 = v32;
        int32_t s32 = 0;
        std::memcpy(&s32, &v32, sizeof(s32));
        out.i32 = s32;
        float fv = 0.0f;
        std::memcpy(&fv, &v32, sizeof(fv));
        out.f32 = fv;
    }

    if( _bytes.size() >= 8 ) {
        const uint64_t v64 = ReadU64(_bytes, _big_endian);
        out.u64 = v64;
        int64_t s64 = 0;
        std::memcpy(&s64, &v64, sizeof(s64));
        out.i64 = s64;
        double dv = 0.0;
        std::memcpy(&dv, &v64, sizeof(dv));
        out.f64 = dv;
    }

    return out;
}

std::string FormatHexInspectorFloat(float _v)
{
    if( std::isnan(_v) )
        return "NaN";
    if( std::isinf(_v) )
        return std::signbit(_v) ? "-Inf" : "+Inf";
    std::array<char, 64> buf{};
    const int n = std::snprintf(buf.data(), buf.size(), "%.6g", static_cast<double>(_v));
    if( n <= 0 )
        return "0";
    return std::string{buf.data(), static_cast<size_t>(std::min<int>(n, static_cast<int>(buf.size() - 1)))};
}

std::string FormatHexInspectorDouble(double _v)
{
    if( std::isnan(_v) )
        return "NaN";
    if( std::isinf(_v) )
        return std::signbit(_v) ? "-Inf" : "+Inf";
    std::array<char, 64> buf{};
    const int n = std::snprintf(buf.data(), buf.size(), "%.10g", _v);
    if( n <= 0 )
        return "0";
    return std::string{buf.data(), static_cast<size_t>(std::min<int>(n, static_cast<int>(buf.size() - 1)))};
}

std::string FormatBytesAsHex(std::span<const std::byte> _bytes)
{
    if( _bytes.empty() )
        return {};
    std::string out;
    out.reserve((_bytes.size() * 3) - 1);
    for( size_t i = 0; i < _bytes.size(); ++i ) {
        if( i > 0 )
            out.push_back(' ');
        const uint8_t v = ByteAt(_bytes, i);
        out.push_back(g_HexDigits[(v >> 4U) & 0x0FU]);
        out.push_back(g_HexDigits[v & 0x0FU]);
    }
    return out;
}

std::string FormatBytesAsCompactHex(std::span<const std::byte> _bytes)
{
    if( _bytes.empty() )
        return {};
    std::string out;
    out.reserve(_bytes.size() * 2);
    for( const std::byte b : _bytes ) {
        const auto v = std::to_integer<uint8_t>(b);
        out.push_back(g_HexDigits[(v >> 4U) & 0x0FU]);
        out.push_back(g_HexDigits[v & 0x0FU]);
    }
    return out;
}

std::string FormatBytesAsCArray(std::span<const std::byte> _bytes)
{
    if( _bytes.empty() )
        return {};
    std::string out;
    out.reserve((_bytes.size() * 6) - 2);
    for( size_t i = 0; i < _bytes.size(); ++i ) {
        if( i > 0 ) {
            out.push_back(',');
            out.push_back(' ');
        }
        const uint8_t v = ByteAt(_bytes, i);
        out.push_back('0');
        out.push_back('x');
        out.push_back(g_HexDigits[(v >> 4U) & 0x0FU]);
        out.push_back(g_HexDigits[v & 0x0FU]);
    }
    return out;
}

std::string FormatOffsetHex(int64_t _offset, int _min_digits)
{
    const uint64_t value = _offset > 0 ? static_cast<uint64_t>(_offset) : uint64_t{0};
    const int min_digits = _min_digits > 0 ? _min_digits : 1;
    std::array<char, 20> rev{};
    size_t len = 0;
    uint64_t tmp = value;
    do {
        rev[len++] = g_HexDigits[tmp & 0x0FU];
        tmp >>= 4U;
    } while( tmp != 0 && len < rev.size() );
    while( static_cast<int>(len) < min_digits && len < rev.size() )
        rev[len++] = '0';

    std::string out;
    out.reserve(2 + len);
    out.push_back('0');
    out.push_back('x');
    for( size_t i = len; i > 0; --i )
        out.push_back(rev[i - 1]);
    return out;
}

std::pair<int, int> FindSnippetWordRange(const char16_t *_chars, int _length, int _char_index) noexcept
{
    if( _chars == nullptr || _length <= 0 || _char_index < 0 || _char_index >= _length )
        return {0, 0};

    if( !IsSnippetWordChar(_chars[_char_index]) )
        return {_char_index, _char_index + 1};

    int start = _char_index;
    while( start > 0 && IsSnippetWordChar(_chars[start - 1]) )
        --start;

    int end = _char_index + 1;
    while( end < _length && IsSnippetWordChar(_chars[end]) )
        ++end;

    return {start, end};
}

} // namespace nc::viewer
