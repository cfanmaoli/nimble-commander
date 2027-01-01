// Copyright (C) 2026 Nimble Commander-Fork contributors. Subject to GNU General Public License version 3.
#include <Viewer/TableDocument.h>
#include <Viewer/BufferSearch.h>
#include <CoreFoundation/CoreFoundation.h>
#include <VFS/VFS.h>
#include <algorithm>
#include <array>
#include <chrono>
#include <cmath>
#include <cstdlib>
#include <cstring>
#include <limits>
#include <nc_ripgrep.h>
#include <xlocale.h>

#if defined(__ARM_NEON) || defined(__aarch64__)
#include <arm_neon.h>
#endif

namespace nc::viewer {
namespace {
namespace table_detail {

constexpr uint8_t kQuote = 0x22;
constexpr uint8_t kCR = 0x0D;
constexpr uint8_t kLF = 0x0A;
constexpr size_t kStreamChunkBytes = 1024ULL * 1024;
constexpr size_t kDetectSampleBytes = 64ULL * 1024;

inline bool IsUTF16(TableEncoding _enc) noexcept
{
    return _enc == TableEncoding::UTF16LE || _enc == TableEncoding::UTF16BE;
}

inline char ASCIIToLower(char _ch) noexcept
{
    return (_ch >= 'A' && _ch <= 'Z') ? static_cast<char>(_ch - 'A' + 'a') : _ch;
}

inline bool NeedsMultiByteGuard(TableEncoding _enc, char _delimiter) noexcept
{
    // In GB18030 and Shift-JIS, trailing bytes span 0x40..0xFE, which includes '|' (0x7C).
    // All other CSV structural bytes ('"', ',', '\t', ';', '\r', '\n') are < 0x40 and immune.
    return _delimiter == '|' && (_enc == TableEncoding::GB18030 || _enc == TableEncoding::ShiftJIS);
}

inline bool IsMultiByteLead(TableEncoding _enc, uint8_t _b) noexcept
{
    if( _enc == TableEncoding::GB18030 )
        return _b >= 0x81 && _b <= 0xFE;
    if( _enc == TableEncoding::ShiftJIS )
        return (_b >= 0x81 && _b <= 0x9F) || (_b >= 0xE0 && _b <= 0xFC);
    return false;
}

// Appends a Unicode scalar value as UTF-8.
inline void AppendUTF8(std::string &_out, uint32_t _cp)
{
    if( _cp <= 0x7F ) {
        _out.push_back(static_cast<char>(_cp));
    }
    else if( _cp <= 0x7FF ) {
        _out.push_back(static_cast<char>(0xC0 | (_cp >> 6)));
        _out.push_back(static_cast<char>(0x80 | (_cp & 0x3F)));
    }
    else if( _cp <= 0xFFFF ) {
        _out.push_back(static_cast<char>(0xE0 | (_cp >> 12)));
        _out.push_back(static_cast<char>(0x80 | ((_cp >> 6) & 0x3F)));
        _out.push_back(static_cast<char>(0x80 | (_cp & 0x3F)));
    }
    else if( _cp <= 0x10FFFF ) {
        _out.push_back(static_cast<char>(0xF0 | (_cp >> 18)));
        _out.push_back(static_cast<char>(0x80 | ((_cp >> 12) & 0x3F)));
        _out.push_back(static_cast<char>(0x80 | ((_cp >> 6) & 0x3F)));
        _out.push_back(static_cast<char>(0x80 | (_cp & 0x3F)));
    }
    else {
        _out.append("\xEF\xBF\xBD");
    }
}

// Validates RFC 3629 UTF-8. When _allow_truncated_tail is true, an incomplete multi-byte sequence
// at the very end of the sample buffer does not fail validation.
bool IsValidUTF8(std::span<const uint8_t> _bytes, bool _allow_truncated_tail) noexcept
{
    const size_t n = _bytes.size();
    size_t i = 0;
    while( i < n ) {
        const uint8_t b0 = _bytes[i];
        if( b0 < 0x80 ) {
            ++i;
            continue;
        }
        size_t need = 0;
        if( b0 >= 0xC2 && b0 <= 0xDF )
            need = 2;
        else if( b0 >= 0xE0 && b0 <= 0xEF )
            need = 3;
        else if( b0 >= 0xF0 && b0 <= 0xF4 )
            need = 4;
        else
            return false;

        if( i + need > n )
            return _allow_truncated_tail;

        const uint8_t b1 = _bytes[i + 1];
        if( (b1 & 0xC0) != 0x80 )
            return false;
        if( b0 == 0xE0 && b1 < 0xA0 )
            return false;
        if( b0 == 0xED && b1 >= 0xA0 )
            return false;
        if( b0 == 0xF0 && b1 < 0x90 )
            return false;
        if( b0 == 0xF4 && b1 >= 0x90 )
            return false;
        if( need >= 3 && (_bytes[i + 2] & 0xC0) != 0x80 )
            return false;
        if( need == 4 && (_bytes[i + 3] & 0xC0) != 0x80 )
            return false;
        i += need;
    }
    return true;
}

// Strict GB18030 / GBK validator with high-bit CJK pair check so Western Windows-1252
// (isolated 0x80..0xFF followed by ASCII letters) does not falsely classify as GB18030.
bool LooksLikeGB18030(std::span<const uint8_t> _bytes, bool _allow_truncated_tail) noexcept
{
    const size_t n = _bytes.size();
    size_t i = 0;
    size_t mb_total = 0;
    size_t high_trail_pairs = 0;
    size_t four_byte_seqs = 0;

    while( i < n ) {
        const uint8_t b0 = _bytes[i];
        if( b0 < 0x80 ) {
            ++i;
            continue;
        }
        if( b0 < 0x81 || b0 > 0xFE )
            return false;
        if( i + 1 >= n )
            return _allow_truncated_tail && (high_trail_pairs > 0 || four_byte_seqs > 0);
        const uint8_t b1 = _bytes[i + 1];
        if( (b1 >= 0x40 && b1 <= 0x7E) || (b1 >= 0x80 && b1 <= 0xFE) ) {
            ++mb_total;
            if( b1 >= 0xA1 )
                ++high_trail_pairs;
            i += 2;
        }
        else if( b1 >= 0x30 && b1 <= 0x39 ) {
            if( i + 3 >= n )
                return _allow_truncated_tail && (high_trail_pairs > 0 || four_byte_seqs > 0);
            const uint8_t b2 = _bytes[i + 2];
            const uint8_t b3 = _bytes[i + 3];
            if( b2 < 0x81 || b2 > 0xFE || b3 < 0x30 || b3 > 0x39 )
                return false;
            ++mb_total;
            ++four_byte_seqs;
            i += 4;
        }
        else {
            return false;
        }
    }

    if( mb_total == 0 )
        return false;
    // Require either 4-byte GB18030 sequences or a healthy share of standard double-high CJK pairs.
    return four_byte_seqs > 0 || (high_trail_pairs > 0 && high_trail_pairs * 2 >= mb_total);
}

std::string SanitizeUTF8(std::span<const uint8_t> _bytes)
{
    if( IsValidUTF8(_bytes, false) )
        return std::string(reinterpret_cast<const char *>(_bytes.data()), _bytes.size());

    std::string out;
    out.reserve(_bytes.size() + 8);
    const size_t n = _bytes.size();
    size_t i = 0;
    while( i < n ) {
        const uint8_t b0 = _bytes[i];
        if( b0 < 0x80 ) {
            out.push_back(static_cast<char>(b0));
            ++i;
            continue;
        }
        size_t need = 0;
        if( b0 >= 0xC2 && b0 <= 0xDF )
            need = 2;
        else if( b0 >= 0xE0 && b0 <= 0xEF )
            need = 3;
        else if( b0 >= 0xF0 && b0 <= 0xF4 )
            need = 4;

        bool valid = (need > 0 && i + need <= n);
        if( valid ) {
            const uint8_t b1 = _bytes[i + 1];
            if( (b1 & 0xC0) != 0x80 || (b0 == 0xE0 && b1 < 0xA0) || (b0 == 0xED && b1 >= 0xA0) ||
                (b0 == 0xF0 && b1 < 0x90) || (b0 == 0xF4 && b1 >= 0x90) )
                valid = false;
            if( valid && need >= 3 && (_bytes[i + 2] & 0xC0) != 0x80 )
                valid = false;
            if( valid && need == 4 && (_bytes[i + 3] & 0xC0) != 0x80 )
                valid = false;
        }
        if( valid ) {
            out.append(reinterpret_cast<const char *>(_bytes.data() + i), need);
            i += need;
        }
        else {
            out.append("\xEF\xBF\xBD");
            ++i;
        }
    }
    return out;
}

std::string DecodeUTF16ToUTF8(std::span<const uint8_t> _bytes, bool _big_endian)
{
    std::string out;
    out.reserve(_bytes.size());
    const size_t units = _bytes.size() / 2;
    auto read_u16 = [&](size_t _idx) noexcept -> uint16_t {
        const uint8_t lo = _bytes[_idx * 2];
        const uint8_t hi = _bytes[_idx * 2 + 1];
        return _big_endian ? static_cast<uint16_t>((static_cast<uint16_t>(lo) << 8) | hi)
                           : static_cast<uint16_t>((static_cast<uint16_t>(hi) << 8) | lo);
    };

    for( size_t i = 0; i < units; ++i ) {
        const uint16_t u = read_u16(i);
        if( u >= 0xD800 && u <= 0xDBFF ) {
            if( i + 1 < units ) {
                const uint16_t u2 = read_u16(i + 1);
                if( u2 >= 0xDC00 && u2 <= 0xDFFF ) {
                    const uint32_t cp =
                        0x10000u + ((static_cast<uint32_t>(u - 0xD800u) << 10) | static_cast<uint32_t>(u2 - 0xDC00u));
                    AppendUTF8(out, cp);
                    ++i;
                    continue;
                }
            }
            out.append("\xEF\xBF\xBD");
        }
        else if( u >= 0xDC00 && u <= 0xDFFF ) {
            out.append("\xEF\xBF\xBD");
        }
        else {
            AppendUTF8(out, u);
        }
    }
    return out;
}

std::string DecodeWithCFEncoding(std::span<const uint8_t> _bytes, CFStringEncoding _cf_enc)
{
    if( _bytes.empty() )
        return {};

    // Fast path for pure ASCII cells.
    bool ascii = true;
    for( const uint8_t b : _bytes ) {
        if( b >= 0x80 ) {
            ascii = false;
            break;
        }
    }
    if( ascii )
        return std::string(reinterpret_cast<const char *>(_bytes.data()), _bytes.size());

    auto decode_slice = [_cf_enc](const uint8_t *_ptr, size_t _len) -> std::optional<std::string> {
        if( _len == 0 )
            return std::string{};
        const CFStringRef cf =
            CFStringCreateWithBytes(kCFAllocatorDefault, _ptr, static_cast<CFIndex>(_len), _cf_enc, false);
        if( cf == nullptr )
            return std::nullopt;
        const CFIndex utf16_len = CFStringGetLength(cf);
        const CFIndex max_utf8 = CFStringGetMaximumSizeForEncoding(utf16_len, kCFStringEncodingUTF8) + 1;
        std::string result(static_cast<size_t>(std::max<CFIndex>(max_utf8, 1)), '\0');
        CFIndex used = 0;
        CFStringGetBytes(cf,
                         CFRangeMake(0, utf16_len),
                         kCFStringEncodingUTF8,
                         '?',
                         false,
                         reinterpret_cast<UInt8 *>(result.data()),
                         static_cast<CFIndex>(result.size()),
                         &used);
        CFRelease(cf);
        result.resize(static_cast<size_t>(used));
        return result;
    };

    if( auto whole = decode_slice(_bytes.data(), _bytes.size()) )
        return *whole;

    // Resilient fallback when a cell contains a corrupt byte: decode valid runs and emit U+FFFD for bad bytes.
    std::string out;
    out.reserve(_bytes.size() + 8);
    size_t i = 0;
    while( i < _bytes.size() ) {
        if( _bytes[i] < 0x80 ) {
            out.push_back(static_cast<char>(_bytes[i]));
            ++i;
            continue;
        }
        bool decoded = false;
        for( const size_t try_len : {size_t{4}, size_t{2}, size_t{1}} ) {
            if( i + try_len <= _bytes.size() ) {
                if( auto part = decode_slice(_bytes.data() + i, try_len) ) {
                    out.append(*part);
                    i += try_len;
                    decoded = true;
                    break;
                }
            }
        }
        if( !decoded ) {
            out.append("\xEF\xBF\xBD");
            ++i;
        }
    }
    return out;
}

// Incremental byte-level RFC 4180 row boundary scanner with ARM64 NEON fast-skip.
class ByteRowBoundaryScanner
{
public:
    enum class State : uint8_t {
        FieldStart,
        Unquoted,
        Quoted,
        QuoteInQuoted,
        AfterQuoted,
    };

    ByteRowBoundaryScanner(uint8_t _delimiter,
                           uint64_t _start_offset,
                           TableEncoding _encoding,
                           bool _force_scalar = false) noexcept
        : m_Delimiter(_delimiter), m_Encoding(_encoding), m_RowStart(_start_offset),
          m_NeedsMBGuard(NeedsMultiByteGuard(_encoding, static_cast<char>(_delimiter))), m_ForceScalar(_force_scalar)
    {
    }

    [[nodiscard]] uint64_t RowStart() const noexcept { return m_RowStart; }

    // Feeds a chunk starting at absolute offset _base. Invokes _on_row(start, end, col_count) for
    // each completed row; return false from _on_row to stop immediately.
    template <typename Fn>
    bool Feed(std::span<const uint8_t> _bytes, uint64_t _base, Fn &&_on_row)
    {
        const uint8_t *const data = _bytes.data();
        const size_t n = _bytes.size();
        size_t i = 0;

        if( m_SwallowLF && n > 0 ) {
            m_SwallowLF = false;
            if( data[0] == kLF ) {
                m_RowStart = _base + 1;
                i = 1;
            }
        }

#if defined(__ARM_NEON) || defined(__aarch64__)
        const uint8x16_t v_delim = vdupq_n_u8(m_Delimiter);
        const uint8x16_t v_quote = vdupq_n_u8(kQuote);
        const uint8x16_t v_cr = vdupq_n_u8(kCR);
        const uint8x16_t v_lf = vdupq_n_u8(kLF);
#endif

        while( i < n ) {
            if( m_SkipBytes > 0 ) {
                const size_t step = std::min(m_SkipBytes, n - i);
                i += step;
                m_SkipBytes -= step;
                continue;
            }

#if defined(__ARM_NEON) || defined(__aarch64__)
            if( !m_ForceScalar && !m_NeedsMBGuard && (n - i) >= 16 ) {
                if( m_State == State::Unquoted ) {
                    const uint8x16_t v = vld1q_u8(data + i);
                    const uint8x16_t hit =
                        vorrq_u8(vorrq_u8(vceqq_u8(v, v_delim), vceqq_u8(v, v_lf)), vceqq_u8(v, v_cr));
                    if( vmaxvq_u8(hit) == 0 ) {
                        i += 16;
                        continue;
                    }
                }
                else if( m_State == State::Quoted ) {
                    const uint8x16_t v = vld1q_u8(data + i);
                    if( vmaxvq_u8(vceqq_u8(v, v_quote)) == 0 ) {
                        m_RowHasContent = true;
                        i += 16;
                        continue;
                    }
                }
            }
#endif

            const uint8_t b = data[i];
            switch( m_State ) {
                case State::FieldStart:
                    if( b == kQuote ) {
                        m_RowHasContent = true;
                        m_State = State::Quoted;
                    }
                    else if( b == m_Delimiter ) {
                        m_RowHasContent = true;
                        ++m_Delimiters;
                    }
                    else if( b == kLF || b == kCR ) {
                        if( !FinishRow(_base + i, b, data, n, i, _base, _on_row) )
                            return false;
                        continue;
                    }
                    else {
                        m_RowHasContent = true;
                        m_State = State::Unquoted;
                        if( m_NeedsMBGuard && IsMultiByteLead(m_Encoding, b) )
                            m_SkipBytes = 1;
                    }
                    break;

                case State::Unquoted:
                    if( b == m_Delimiter ) {
                        ++m_Delimiters;
                        m_State = State::FieldStart;
                    }
                    else if( b == kLF || b == kCR ) {
                        if( !FinishRow(_base + i, b, data, n, i, _base, _on_row) )
                            return false;
                        continue;
                    }
                    else if( m_NeedsMBGuard && IsMultiByteLead(m_Encoding, b) ) {
                        m_SkipBytes = 1;
                    }
                    break;

                case State::Quoted:
                    if( b == kQuote ) {
                        m_State = State::QuoteInQuoted;
                    }
                    else {
                        m_RowHasContent = true;
                        if( m_NeedsMBGuard && IsMultiByteLead(m_Encoding, b) )
                            m_SkipBytes = 1;
                    }
                    break;

                case State::QuoteInQuoted:
                    if( b == kQuote ) {
                        m_RowHasContent = true;
                        m_State = State::Quoted;
                    }
                    else if( b == m_Delimiter ) {
                        m_RowHasContent = true;
                        ++m_Delimiters;
                        m_State = State::FieldStart;
                    }
                    else if( b == kLF || b == kCR ) {
                        if( !FinishRow(_base + i, b, data, n, i, _base, _on_row) )
                            return false;
                        continue;
                    }
                    else {
                        m_RowHasContent = true;
                        m_State = State::AfterQuoted;
                        if( m_NeedsMBGuard && IsMultiByteLead(m_Encoding, b) )
                            m_SkipBytes = 1;
                    }
                    break;

                case State::AfterQuoted:
                    if( b == m_Delimiter ) {
                        ++m_Delimiters;
                        m_State = State::FieldStart;
                    }
                    else if( b == kLF || b == kCR ) {
                        if( !FinishRow(_base + i, b, data, n, i, _base, _on_row) )
                            return false;
                        continue;
                    }
                    else if( m_NeedsMBGuard && IsMultiByteLead(m_Encoding, b) ) {
                        m_SkipBytes = 1;
                    }
                    break;
            }
            ++i;
        }
        return true;
    }

    template <typename Fn>
    void FinishEOF(uint64_t _file_end, Fn &&_on_row)
    {
        if( m_RowStart < _file_end && (m_RowHasContent || m_Delimiters > 0 || m_State != State::FieldStart) ) {
            const size_t cols = m_Delimiters + 1;
            _on_row(m_RowStart, _file_end, cols);
        }
        m_RowStart = _file_end;
        m_State = State::FieldStart;
        m_RowHasContent = false;
        m_Delimiters = 0;
        m_SwallowLF = false;
        m_SkipBytes = 0;
    }

private:
    template <typename Fn>
    bool FinishRow(uint64_t _break_offset,
                   uint8_t _byte,
                   const uint8_t *_data,
                   size_t _n,
                   size_t &_i,
                   uint64_t _base,
                   Fn &&_on_row)
    {
        uint64_t row_end = _break_offset + 1;
        if( _byte == kCR ) {
            if( _i + 1 < _n ) {
                if( _data[_i + 1] == kLF ) {
                    ++_i;
                    row_end = _base + _i + 1;
                }
            }
            else {
                m_SwallowLF = true;
            }
        }
        ++_i;

        const uint64_t start = m_RowStart;
        const bool emit = m_RowHasContent || m_Delimiters > 0;
        const size_t cols = m_Delimiters + 1;

        m_RowStart = row_end;
        m_State = State::FieldStart;
        m_RowHasContent = false;
        m_Delimiters = 0;

        if( emit )
            return _on_row(start, row_end, cols);
        return true;
    }

    uint8_t m_Delimiter;
    TableEncoding m_Encoding;
    State m_State = State::FieldStart;
    bool m_RowHasContent = false;
    bool m_SwallowLF = false;
    size_t m_Delimiters = 0;
    size_t m_SkipBytes = 0;
    uint64_t m_RowStart = 0;
    bool m_NeedsMBGuard = false;
    bool m_ForceScalar = false;
};

// Native UTF-16LE / UTF-16BE row boundary scanner (zero full-file transcoding).
class Utf16RowBoundaryScanner
{
public:
    enum class State : uint8_t {
        FieldStart,
        Unquoted,
        Quoted,
        QuoteInQuoted,
        AfterQuoted,
    };

    Utf16RowBoundaryScanner(uint8_t _delimiter, uint64_t _start_offset, bool _big_endian) noexcept
        : m_Delimiter(static_cast<uint16_t>(_delimiter)), m_BigEndian(_big_endian), m_RowStart(_start_offset)
    {
    }

    [[nodiscard]] uint64_t RowStart() const noexcept { return m_RowStart; }

    template <typename Fn>
    bool Feed(std::span<const uint8_t> _bytes, uint64_t _base, Fn &&_on_row)
    {
        size_t pos = 0;
        const size_t n = _bytes.size();

        auto decode_u16 = [this](uint8_t _b0, uint8_t _b1) noexcept -> uint16_t {
            return m_BigEndian ? static_cast<uint16_t>((static_cast<uint16_t>(_b0) << 8) | _b1)
                               : static_cast<uint16_t>((static_cast<uint16_t>(_b1) << 8) | _b0);
        };

        auto step_unit = [&](uint16_t _u, uint64_t _unit_offset) -> bool {
            if( m_SwallowLF ) {
                m_SwallowLF = false;
                if( _u == static_cast<uint16_t>(kLF) ) {
                    m_RowStart = _unit_offset + 2;
                    return true;
                }
            }
            const bool is_break = (_u == static_cast<uint16_t>(kLF) || _u == static_cast<uint16_t>(kCR));
            switch( m_State ) {
                case State::FieldStart:
                    if( _u == static_cast<uint16_t>(kQuote) ) {
                        m_RowHasContent = true;
                        m_State = State::Quoted;
                    }
                    else if( _u == m_Delimiter ) {
                        m_RowHasContent = true;
                        ++m_Delimiters;
                    }
                    else if( is_break ) {
                        return EmitRow(_unit_offset, _u, _on_row);
                    }
                    else {
                        m_RowHasContent = true;
                        m_State = State::Unquoted;
                    }
                    break;
                case State::Unquoted:
                    if( _u == m_Delimiter ) {
                        ++m_Delimiters;
                        m_State = State::FieldStart;
                    }
                    else if( is_break ) {
                        return EmitRow(_unit_offset, _u, _on_row);
                    }
                    break;
                case State::Quoted:
                    if( _u == static_cast<uint16_t>(kQuote) )
                        m_State = State::QuoteInQuoted;
                    else
                        m_RowHasContent = true;
                    break;
                case State::QuoteInQuoted:
                    if( _u == static_cast<uint16_t>(kQuote) ) {
                        m_RowHasContent = true;
                        m_State = State::Quoted;
                    }
                    else if( _u == m_Delimiter ) {
                        m_RowHasContent = true;
                        ++m_Delimiters;
                        m_State = State::FieldStart;
                    }
                    else if( is_break ) {
                        return EmitRow(_unit_offset, _u, _on_row);
                    }
                    else {
                        m_RowHasContent = true;
                        m_State = State::AfterQuoted;
                    }
                    break;
                case State::AfterQuoted:
                    if( _u == m_Delimiter ) {
                        ++m_Delimiters;
                        m_State = State::FieldStart;
                    }
                    else if( is_break ) {
                        return EmitRow(_unit_offset, _u, _on_row);
                    }
                    break;
            }
            return true;
        };

        if( m_HasCarry && n > 0 ) {
            m_HasCarry = false;
            const uint16_t u = decode_u16(m_CarryByte, _bytes[0]);
            if( !step_unit(u, _base - 1) )
                return false;
            pos = 1;
        }

        while( pos + 1 < n ) {
            const uint16_t u = decode_u16(_bytes[pos], _bytes[pos + 1]);
            if( !step_unit(u, _base + pos) )
                return false;
            pos += 2;
        }
        if( pos < n ) {
            m_HasCarry = true;
            m_CarryByte = _bytes[pos];
        }
        return true;
    }

    template <typename Fn>
    void FinishEOF(uint64_t _file_end, Fn &&_on_row)
    {
        if( m_RowStart < _file_end && (m_RowHasContent || m_Delimiters > 0 || m_State != State::FieldStart) ) {
            _on_row(m_RowStart, _file_end, m_Delimiters + 1);
        }
        m_RowStart = _file_end;
        m_State = State::FieldStart;
        m_RowHasContent = false;
        m_Delimiters = 0;
        m_SwallowLF = false;
        m_HasCarry = false;
    }

private:
    template <typename Fn>
    bool EmitRow(uint64_t _unit_offset, uint16_t _u, Fn &&_on_row)
    {
        const uint64_t row_end = _unit_offset + 2;
        if( _u == static_cast<uint16_t>(kCR) )
            m_SwallowLF = true;
        const uint64_t start = m_RowStart;
        const bool emit = m_RowHasContent || m_Delimiters > 0;
        const size_t cols = m_Delimiters + 1;
        m_RowStart = row_end;
        m_State = State::FieldStart;
        m_RowHasContent = false;
        m_Delimiters = 0;
        if( emit )
            return _on_row(start, row_end, cols);
        return true;
    }

    uint16_t m_Delimiter;
    bool m_BigEndian;
    State m_State = State::FieldStart;
    bool m_RowHasContent = false;
    bool m_SwallowLF = false;
    bool m_HasCarry = false;
    uint8_t m_CarryByte = 0;
    size_t m_Delimiters = 0;
    uint64_t m_RowStart = 0;
};

// Unified scanner wrapper dispatching byte vs UTF-16 scanners cleanly.
class TableRowScanner
{
public:
    TableRowScanner(const TableDialect &_dialect, uint64_t _start_offset, bool _force_scalar = false) noexcept
        : m_IsUTF16(IsUTF16(_dialect.encoding)),
          m_ByteScanner(static_cast<uint8_t>(_dialect.delimiter), _start_offset, _dialect.encoding, _force_scalar),
          m_Utf16Scanner(static_cast<uint8_t>(_dialect.delimiter),
                         _start_offset,
                         _dialect.encoding == TableEncoding::UTF16BE)
    {
    }

    [[nodiscard]] uint64_t RowStart() const noexcept
    {
        return m_IsUTF16 ? m_Utf16Scanner.RowStart() : m_ByteScanner.RowStart();
    }

    template <typename Fn>
    bool Feed(std::span<const uint8_t> _bytes, uint64_t _base, Fn &&_on_row)
    {
        if( m_IsUTF16 )
            return m_Utf16Scanner.Feed(_bytes, _base, std::forward<Fn>(_on_row));
        return m_ByteScanner.Feed(_bytes, _base, std::forward<Fn>(_on_row));
    }

    template <typename Fn>
    void FinishEOF(uint64_t _file_end, Fn &&_on_row)
    {
        if( m_IsUTF16 )
            m_Utf16Scanner.FinishEOF(_file_end, std::forward<Fn>(_on_row));
        else
            m_ByteScanner.FinishEOF(_file_end, std::forward<Fn>(_on_row));
    }

private:
    bool m_IsUTF16;
    ByteRowBoundaryScanner m_ByteScanner;
    Utf16RowBoundaryScanner m_Utf16Scanner;
};

// Parses trimmed numeric string into double using C locale (macOS 14+ compatible).
std::optional<double> ParseNumericCell(std::string_view _sv) noexcept
{
    while( !_sv.empty() && (_sv.front() == ' ' || _sv.front() == '\t') )
        _sv.remove_prefix(1);
    while( !_sv.empty() && (_sv.back() == ' ' || _sv.back() == '\t') )
        _sv.remove_suffix(1);
    if( _sv.empty() || _sv.size() > 63 )
        return std::nullopt;
    // Reject hex floats ("0x..."), "inf", "nan" so words like "infinity" or "nan" stay text.
    const char c0 = _sv.front();
    if( !(c0 == '+' || c0 == '-' || c0 == '.' || (c0 >= '0' && c0 <= '9')) )
        return std::nullopt;
    if( _sv.size() >= 2 && (c0 == '0' || ((c0 == '+' || c0 == '-') && _sv.size() >= 3 && _sv[1] == '0')) ) {
        const size_t x_pos = (c0 == '0') ? 1 : 2;
        if( _sv[x_pos] == 'x' || _sv[x_pos] == 'X' )
            return std::nullopt;
    }

    char stack_buf[64];
    std::memcpy(stack_buf, _sv.data(), _sv.size());
    stack_buf[_sv.size()] = '\0';
    char *end_ptr = nullptr;
    const double val = strtod_l(stack_buf, &end_ptr, nullptr);
    if( end_ptr != stack_buf + _sv.size() || !std::isfinite(val) )
        return std::nullopt;
    return val;
}

size_t CountUTF8DisplayChars(std::string_view _utf8) noexcept
{
    size_t count = 0;
    for( const char ch : _utf8 ) {
        const auto b = static_cast<uint8_t>(ch);
        if( (b & 0xC0) != 0x80 ) {
            // Treat CJK/non-ASCII lead bytes as roughly 2 cells wide for initial column sizing.
            count += (b >= 0xE0) ? 2 : 1;
        }
    }
    return count;
}

bool ContainsSubstring(std::string_view _haystack, std::string_view _needle, bool _case_sensitive) noexcept
{
    if( _needle.empty() )
        return true;
    if( _needle.size() > _haystack.size() )
        return false;
    if( _case_sensitive )
        return _haystack.find(_needle) != std::string_view::npos;

    const auto it = std::search(_haystack.begin(), _haystack.end(), _needle.begin(), _needle.end(), [](char a, char b) {
        return ASCIIToLower(a) == ASCIIToLower(b);
    });
    return it != _haystack.end();
}

int CompareStringsCaseInsensitive(std::string_view _a, std::string_view _b) noexcept
{
    const size_t min_len = std::min(_a.size(), _b.size());
    for( size_t i = 0; i < min_len; ++i ) {
        const auto ca = static_cast<unsigned char>(ASCIIToLower(_a[i]));
        const auto cb = static_cast<unsigned char>(ASCIIToLower(_b[i]));
        if( ca != cb )
            return ca < cb ? -1 : 1;
    }
    if( _a.size() != _b.size() )
        return _a.size() < _b.size() ? -1 : 1;
    return 0;
}

void DecodeTableBytesToUTF8Into(std::span<const uint8_t> _bytes, TableEncoding _encoding, std::string &_out)
{
    if( _bytes.empty() ) {
        _out.clear();
        return;
    }
    if( _encoding == TableEncoding::UTF8 && IsValidUTF8(_bytes, false) ) {
        _out.assign(reinterpret_cast<const char *>(_bytes.data()), _bytes.size());
        return;
    }
    _out = DecodeTableBytesToUTF8(_bytes, _encoding);
}

// Returns true iff searching raw row bytes for literal _query_utf8 is guaranteed to have zero false negatives.
bool CanUseLiteralRawRowPrefilter(std::string_view _query_utf8, const TableDialect &_dialect) noexcept
{
    if( _query_utf8.empty() || IsUTF16(_dialect.encoding) )
        return false;
    if( _dialect.encoding != TableEncoding::UTF8 && _dialect.encoding != TableEncoding::Windows1252 &&
        _dialect.encoding != TableEncoding::ISO8859_1 ) {
        return false;
    }

    const bool ascii_only_required = (_dialect.encoding != TableEncoding::UTF8);
    for( const char ch : _query_utf8 ) {
        const auto b = static_cast<uint8_t>(ch);
        if( ascii_only_required && b >= 0x80 )
            return false;
        if( b == kQuote || b == static_cast<uint8_t>(_dialect.delimiter) || b == kCR || b == kLF )
            return false;
    }
    // Invalid UTF-8 bytes in raw CSV decode to U+FFFD (\xEF\xBF\xBD) which isn't present literally in raw bytes.
    if( _dialect.encoding == TableEncoding::UTF8 && _query_utf8.find("\xEF\xBF\xBD") != std::string_view::npos )
        return false;
    return true;
}

void ParseTableRowBytesInto(std::span<const uint8_t> _row_bytes,
                            const TableDialect &_dialect,
                            size_t _max_cell_bytes,
                            std::vector<uint8_t> &_cell_scratch,
                            TableRow &_out_row)
{
    _out_row.truncated = false;
    if( _row_bytes.empty() ) {
        _out_row.cells.clear();
        return;
    }

    size_t cell_count = 0;
    _cell_scratch.clear();

    auto flush = [&] {
        if( cell_count < _out_row.cells.size() ) {
            DecodeTableBytesToUTF8Into(_cell_scratch, _dialect.encoding, _out_row.cells[cell_count]);
        }
        else {
            _out_row.cells.emplace_back();
            DecodeTableBytesToUTF8Into(_cell_scratch, _dialect.encoding, _out_row.cells.back());
        }
        ++cell_count;
        _cell_scratch.clear();
    };

    if( IsUTF16(_dialect.encoding) ) {
        const bool be = (_dialect.encoding == TableEncoding::UTF16BE);
        const uint16_t delim = static_cast<uint16_t>(_dialect.delimiter);
        const size_t units = _row_bytes.size() / 2;
        auto read_u16 = [&](size_t _idx) noexcept -> uint16_t {
            const uint8_t b0 = _row_bytes[_idx * 2];
            const uint8_t b1 = _row_bytes[_idx * 2 + 1];
            return be ? static_cast<uint16_t>((static_cast<uint16_t>(b0) << 8) | b1)
                      : static_cast<uint16_t>((static_cast<uint16_t>(b1) << 8) | b0);
        };

        enum class State : uint8_t {
            FieldStart,
            Unquoted,
            Quoted,
            QuoteInQuoted,
            AfterQuoted
        };
        State st = State::FieldStart;
        auto keep_u16 = [&](size_t _idx) {
            if( _cell_scratch.size() + 2 <= _max_cell_bytes ) {
                _cell_scratch.push_back(_row_bytes[_idx * 2]);
                _cell_scratch.push_back(_row_bytes[_idx * 2 + 1]);
            }
            else {
                _out_row.truncated = true;
            }
        };

        for( size_t i = 0; i < units; ++i ) {
            const uint16_t u = read_u16(i);
            const bool is_break = (u == static_cast<uint16_t>(kLF) || u == static_cast<uint16_t>(kCR));
            switch( st ) {
                case State::FieldStart:
                    if( u == static_cast<uint16_t>(kQuote) )
                        st = State::Quoted;
                    else if( u == delim )
                        flush();
                    else if( is_break ) {
                        i = units;
                    }
                    else {
                        keep_u16(i);
                        st = State::Unquoted;
                    }
                    break;
                case State::Unquoted:
                    if( u == delim ) {
                        flush();
                        st = State::FieldStart;
                    }
                    else if( is_break ) {
                        i = units;
                    }
                    else {
                        keep_u16(i);
                    }
                    break;
                case State::Quoted:
                    if( u == static_cast<uint16_t>(kQuote) )
                        st = State::QuoteInQuoted;
                    else
                        keep_u16(i);
                    break;
                case State::QuoteInQuoted:
                    if( u == static_cast<uint16_t>(kQuote) ) {
                        keep_u16(i);
                        st = State::Quoted;
                    }
                    else if( u == delim ) {
                        flush();
                        st = State::FieldStart;
                    }
                    else if( is_break ) {
                        i = units;
                    }
                    else {
                        st = State::AfterQuoted;
                    }
                    break;
                case State::AfterQuoted:
                    if( u == delim ) {
                        flush();
                        st = State::FieldStart;
                    }
                    else if( is_break ) {
                        i = units;
                    }
                    break;
            }
        }
        flush();
        _out_row.cells.resize(cell_count);
        return;
    }

    // Single-byte / UTF-8 / GB18030 / Shift-JIS path.
    const uint8_t delim = static_cast<uint8_t>(_dialect.delimiter);
    const bool mb_guard = NeedsMultiByteGuard(_dialect.encoding, _dialect.delimiter);
    enum class State : uint8_t {
        FieldStart,
        Unquoted,
        Quoted,
        QuoteInQuoted,
        AfterQuoted
    };
    State st = State::FieldStart;

    auto keep = [&](uint8_t _b) {
        if( _cell_scratch.size() < _max_cell_bytes )
            _cell_scratch.push_back(_b);
        else
            _out_row.truncated = true;
    };

    const size_t n = _row_bytes.size();
    for( size_t i = 0; i < n; ++i ) {
        const uint8_t b = _row_bytes[i];
        switch( st ) {
            case State::FieldStart:
                if( b == kQuote ) {
                    st = State::Quoted;
                }
                else if( b == delim ) {
                    flush();
                }
                else if( b == kCR || b == kLF ) {
                    i = n;
                }
                else {
                    keep(b);
                    if( mb_guard && IsMultiByteLead(_dialect.encoding, b) && i + 1 < n ) {
                        ++i;
                        keep(_row_bytes[i]);
                    }
                    st = State::Unquoted;
                }
                break;

            case State::Unquoted:
                if( b == delim ) {
                    flush();
                    st = State::FieldStart;
                }
                else if( b == kCR || b == kLF ) {
                    i = n;
                }
                else {
                    keep(b);
                    if( mb_guard && IsMultiByteLead(_dialect.encoding, b) && i + 1 < n ) {
                        ++i;
                        keep(_row_bytes[i]);
                    }
                }
                break;

            case State::Quoted:
                if( b == kQuote ) {
                    st = State::QuoteInQuoted;
                }
                else {
                    keep(b);
                    if( mb_guard && IsMultiByteLead(_dialect.encoding, b) && i + 1 < n ) {
                        ++i;
                        keep(_row_bytes[i]);
                    }
                }
                break;

            case State::QuoteInQuoted:
                if( b == kQuote ) {
                    keep(kQuote);
                    st = State::Quoted;
                }
                else if( b == delim ) {
                    flush();
                    st = State::FieldStart;
                }
                else if( b == kCR || b == kLF ) {
                    i = n;
                }
                else {
                    st = State::AfterQuoted;
                    if( mb_guard && IsMultiByteLead(_dialect.encoding, b) && i + 1 < n )
                        ++i;
                }
                break;

            case State::AfterQuoted:
                if( b == delim ) {
                    flush();
                    st = State::FieldStart;
                }
                else if( b == kCR || b == kLF ) {
                    i = n;
                }
                else if( mb_guard && IsMultiByteLead(_dialect.encoding, b) && i + 1 < n ) {
                    ++i;
                }
                break;
        }
    }
    flush();
    _out_row.cells.resize(cell_count);
}

// Zero-allocation single-column extractor for sort-only BuildView: skips decoding all other columns
// and stops scanning immediately once _target_col finishes. Returns true iff _target_col is non-empty.
bool ExtractSingleColumnBytes(std::span<const uint8_t> _row_bytes,
                              const TableDialect &_dialect,
                              size_t _target_col,
                              size_t _max_cell_bytes,
                              std::vector<uint8_t> &_out_bytes)
{
    _out_bytes.clear();
    if( _row_bytes.empty() )
        return false;

    enum class State : uint8_t {
        FieldStart,
        Unquoted,
        Quoted,
        QuoteInQuoted,
        AfterQuoted
    };
    State st = State::FieldStart;
    size_t cur_col = 0;

    if( IsUTF16(_dialect.encoding) ) {
        const bool be = (_dialect.encoding == TableEncoding::UTF16BE);
        const uint16_t delim = static_cast<uint16_t>(_dialect.delimiter);
        const size_t units = _row_bytes.size() / 2;
        auto read_u16 = [&](size_t _idx) noexcept -> uint16_t {
            const uint8_t b0 = _row_bytes[_idx * 2];
            const uint8_t b1 = _row_bytes[_idx * 2 + 1];
            return be ? static_cast<uint16_t>((static_cast<uint16_t>(b0) << 8) | b1)
                      : static_cast<uint16_t>((static_cast<uint16_t>(b1) << 8) | b0);
        };
        auto keep_u16 = [&](size_t _idx) {
            if( cur_col == _target_col && _out_bytes.size() + 2 <= _max_cell_bytes ) {
                _out_bytes.push_back(_row_bytes[_idx * 2]);
                _out_bytes.push_back(_row_bytes[_idx * 2 + 1]);
            }
        };

        for( size_t i = 0; i < units; ++i ) {
            const uint16_t u = read_u16(i);
            const bool is_break = (u == static_cast<uint16_t>(kLF) || u == static_cast<uint16_t>(kCR));
            switch( st ) {
                case State::FieldStart:
                    if( u == static_cast<uint16_t>(kQuote) ) {
                        st = State::Quoted;
                    }
                    else if( u == delim ) {
                        if( cur_col == _target_col )
                            return !_out_bytes.empty();
                        ++cur_col;
                    }
                    else if( is_break ) {
                        return cur_col == _target_col && !_out_bytes.empty();
                    }
                    else {
                        keep_u16(i);
                        st = State::Unquoted;
                    }
                    break;
                case State::Unquoted:
                    if( u == delim ) {
                        if( cur_col == _target_col )
                            return !_out_bytes.empty();
                        ++cur_col;
                        st = State::FieldStart;
                    }
                    else if( is_break ) {
                        return cur_col == _target_col && !_out_bytes.empty();
                    }
                    else {
                        keep_u16(i);
                    }
                    break;
                case State::Quoted:
                    if( u == static_cast<uint16_t>(kQuote) )
                        st = State::QuoteInQuoted;
                    else
                        keep_u16(i);
                    break;
                case State::QuoteInQuoted:
                    if( u == static_cast<uint16_t>(kQuote) ) {
                        keep_u16(i);
                        st = State::Quoted;
                    }
                    else if( u == delim ) {
                        if( cur_col == _target_col )
                            return !_out_bytes.empty();
                        ++cur_col;
                        st = State::FieldStart;
                    }
                    else if( is_break ) {
                        return cur_col == _target_col && !_out_bytes.empty();
                    }
                    else {
                        st = State::AfterQuoted;
                    }
                    break;
                case State::AfterQuoted:
                    if( u == delim ) {
                        if( cur_col == _target_col )
                            return !_out_bytes.empty();
                        ++cur_col;
                        st = State::FieldStart;
                    }
                    else if( is_break ) {
                        return cur_col == _target_col && !_out_bytes.empty();
                    }
                    break;
            }
        }
        return cur_col == _target_col && !_out_bytes.empty();
    }

    const uint8_t delim = static_cast<uint8_t>(_dialect.delimiter);
    const bool mb_guard = NeedsMultiByteGuard(_dialect.encoding, _dialect.delimiter);
    auto keep = [&](uint8_t _b) {
        if( cur_col == _target_col && _out_bytes.size() < _max_cell_bytes )
            _out_bytes.push_back(_b);
    };

    const size_t n = _row_bytes.size();
    for( size_t i = 0; i < n; ++i ) {
        const uint8_t b = _row_bytes[i];
        switch( st ) {
            case State::FieldStart:
                if( b == kQuote ) {
                    st = State::Quoted;
                }
                else if( b == delim ) {
                    if( cur_col == _target_col )
                        return !_out_bytes.empty();
                    ++cur_col;
                }
                else if( b == kCR || b == kLF ) {
                    return cur_col == _target_col && !_out_bytes.empty();
                }
                else {
                    keep(b);
                    if( mb_guard && IsMultiByteLead(_dialect.encoding, b) && i + 1 < n ) {
                        ++i;
                        keep(_row_bytes[i]);
                    }
                    st = State::Unquoted;
                }
                break;

            case State::Unquoted:
                if( b == delim ) {
                    if( cur_col == _target_col )
                        return !_out_bytes.empty();
                    ++cur_col;
                    st = State::FieldStart;
                }
                else if( b == kCR || b == kLF ) {
                    return cur_col == _target_col && !_out_bytes.empty();
                }
                else {
                    keep(b);
                    if( mb_guard && IsMultiByteLead(_dialect.encoding, b) && i + 1 < n ) {
                        ++i;
                        keep(_row_bytes[i]);
                    }
                }
                break;

            case State::Quoted:
                if( b == kQuote ) {
                    st = State::QuoteInQuoted;
                }
                else {
                    keep(b);
                    if( mb_guard && IsMultiByteLead(_dialect.encoding, b) && i + 1 < n ) {
                        ++i;
                        keep(_row_bytes[i]);
                    }
                }
                break;

            case State::QuoteInQuoted:
                if( b == kQuote ) {
                    keep(kQuote);
                    st = State::Quoted;
                }
                else if( b == delim ) {
                    if( cur_col == _target_col )
                        return !_out_bytes.empty();
                    ++cur_col;
                    st = State::FieldStart;
                }
                else if( b == kCR || b == kLF ) {
                    return cur_col == _target_col && !_out_bytes.empty();
                }
                else {
                    st = State::AfterQuoted;
                    if( mb_guard && IsMultiByteLead(_dialect.encoding, b) && i + 1 < n )
                        ++i;
                }
                break;

            case State::AfterQuoted:
                if( b == delim ) {
                    if( cur_col == _target_col )
                        return !_out_bytes.empty();
                    ++cur_col;
                    st = State::FieldStart;
                }
                else if( b == kCR || b == kLF ) {
                    return cur_col == _target_col && !_out_bytes.empty();
                }
                else if( mb_guard && IsMultiByteLead(_dialect.encoding, b) && i + 1 < n ) {
                    ++i;
                }
                break;
        }
    }
    return cur_col == _target_col && !_out_bytes.empty();
}

struct RegexDeleter {
    void operator()(nc_rg_regex_t *_re) const noexcept { nc_rg_regex_free(_re); }
};

class VFSRandomTableByteSource final : public TableByteSource
{
public:
    VFSRandomTableByteSource(VFSFilePtr _file, uint64_t _size, bool _lock_free) noexcept
        : m_File(std::move(_file)), m_Size(_size), m_LockFree(_lock_free)
    {
    }

    [[nodiscard]] uint64_t Size() const noexcept override { return m_Size; }

    [[nodiscard]] std::expected<size_t, Error> ReadAt(uint64_t _offset, void *_dst, size_t _size) const override
    {
        if( !m_File || _offset >= m_Size || _size == 0 )
            return size_t{0};
        const size_t to_read = static_cast<size_t>(std::min<uint64_t>(_size, m_Size - _offset));
        if( m_LockFree )
            return m_File->ReadAt(static_cast<off_t>(_offset), _dst, to_read);
        const std::lock_guard<std::mutex> lock{m_ReadMutex};
        return m_File->ReadAt(static_cast<off_t>(_offset), _dst, to_read);
    }

private:
    VFSFilePtr m_File;
    uint64_t m_Size = 0;
    bool m_LockFree = false;
    mutable std::mutex m_ReadMutex;
};

} // namespace table_detail
} // namespace

MemoryTableByteSource::MemoryTableByteSource(std::vector<uint8_t> _bytes) noexcept : m_Bytes(std::move(_bytes))
{
}

MemoryTableByteSource::MemoryTableByteSource(std::string_view _text)
    : m_Bytes(reinterpret_cast<const uint8_t *>(_text.data()),
              reinterpret_cast<const uint8_t *>(_text.data()) + _text.size())
{
}

uint64_t MemoryTableByteSource::Size() const noexcept
{
    return m_Bytes.size();
}

std::expected<size_t, Error> MemoryTableByteSource::ReadAt(uint64_t _offset, void *_dst, size_t _size) const
{
    if( _offset >= m_Bytes.size() || _size == 0 )
        return size_t{0};
    const size_t avail = static_cast<size_t>(std::min<uint64_t>(_size, m_Bytes.size() - _offset));
    std::memcpy(_dst, m_Bytes.data() + static_cast<size_t>(_offset), avail);
    return avail;
}

std::expected<std::shared_ptr<TableByteSource>, Error>
MakeVFSTableByteSource(const std::shared_ptr<nc::vfs::FileWindow> &_file_window, size_t _max_sequential_bytes)
{
    if( !_file_window || !_file_window->FileOpened() || !_file_window->File() )
        return std::unexpected(Error{Error::POSIX, EINVAL});

    const VFSFilePtr &file = _file_window->File();
    const uint64_t file_size = _file_window->FileSize();

    // If the FileWindow already holds the entire file in RAM, copy once to an in-memory source
    // so zero additional I/O or lock contention ever happens.
    if( _file_window->WindowPos() == 0 && _file_window->WindowSize() == file_size &&
        _file_window->Window() != nullptr ) {
        const auto *raw = static_cast<const uint8_t *>(_file_window->Window());
        std::vector<uint8_t> buf(raw, raw + file_size);
        return std::make_shared<MemoryTableByteSource>(std::move(buf));
    }

    if( file->GetReadParadigm() == VFSFile::ReadParadigm::Random ) {
        const bool is_native = file->Host() != nullptr && file->Host()->IsNativeFS();
        return std::make_shared<table_detail::VFSRandomTableByteSource>(file, file_size, is_native);
    }

    // Sequential/Seek VFS file (e.g. entry inside tar.gz): read up to cap using a fresh clone if possible.
    if( file_size > _max_sequential_bytes )
        return std::unexpected(Error{Error::POSIX, EFBIG});

    VFSFilePtr reader = file->Clone();
    if( !reader )
        return std::unexpected(Error{Error::POSIX, EOPNOTSUPP});
    if( const auto open_rc = reader->Open(VFSFlags::OF_Read); !open_rc )
        return std::unexpected(open_rc.error());

    std::vector<uint8_t> buf;
    buf.reserve(std::min<size_t>(static_cast<size_t>(file_size), _max_sequential_bytes));
    std::vector<uint8_t> tmp(65536);
    while( buf.size() < _max_sequential_bytes ) {
        const size_t want = std::min(tmp.size(), _max_sequential_bytes - buf.size());
        const auto got = reader->Read(tmp.data(), want);
        if( !got )
            return std::unexpected(got.error());
        if( *got == 0 )
            break;
        buf.insert(buf.end(), tmp.data(), tmp.data() + *got);
    }
    (void)reader->Close();
    return std::make_shared<MemoryTableByteSource>(std::move(buf));
}

TableEncodingDetection DetectTableEncoding(std::span<const uint8_t> _sample, bool _is_eof) noexcept
{
    if( _sample.size() >= 3 && _sample[0] == 0xEF && _sample[1] == 0xBB && _sample[2] == 0xBF )
        return {TableEncoding::UTF8, 3};
    if( _sample.size() >= 2 && _sample[0] == 0xFF && _sample[1] == 0xFE )
        return {TableEncoding::UTF16LE, 2};
    if( _sample.size() >= 2 && _sample[0] == 0xFE && _sample[1] == 0xFF )
        return {TableEncoding::UTF16BE, 2};

    // BOM-less UTF-16 heuristic on ASCII-heavy CSV content.
    if( _sample.size() >= 4 ) {
        size_t even_zeros = 0;
        size_t odd_zeros = 0;
        const size_t pairs = std::min<size_t>(_sample.size() / 2, 2048);
        for( size_t i = 0; i < pairs; ++i ) {
            if( _sample[i * 2] == 0 )
                ++even_zeros;
            if( _sample[i * 2 + 1] == 0 )
                ++odd_zeros;
        }
        if( odd_zeros * 5 > pairs && even_zeros * 50 < pairs )
            return {TableEncoding::UTF16LE, 0};
        if( even_zeros * 5 > pairs && odd_zeros * 50 < pairs )
            return {TableEncoding::UTF16BE, 0};
    }

    if( table_detail::IsValidUTF8(_sample, !_is_eof) )
        return {TableEncoding::UTF8, 0};

    if( table_detail::LooksLikeGB18030(_sample, !_is_eof) )
        return {TableEncoding::GB18030, 0};

    return {TableEncoding::Windows1252, 0};
}

std::string DecodeTableBytesToUTF8(std::span<const uint8_t> _bytes, TableEncoding _encoding)
{
    if( _bytes.empty() )
        return {};
    switch( _encoding ) {
        case TableEncoding::UTF8:
            return table_detail::SanitizeUTF8(_bytes);
        case TableEncoding::UTF16LE:
            return table_detail::DecodeUTF16ToUTF8(_bytes, false);
        case TableEncoding::UTF16BE:
            return table_detail::DecodeUTF16ToUTF8(_bytes, true);
        case TableEncoding::ISO8859_1: {
            std::string out;
            out.reserve(_bytes.size() + 8);
            for( const uint8_t b : _bytes )
                table_detail::AppendUTF8(out, b);
            return out;
        }
        case TableEncoding::GB18030:
            return table_detail::DecodeWithCFEncoding(_bytes, kCFStringEncodingGB_18030_2000);
        case TableEncoding::ShiftJIS:
            return table_detail::DecodeWithCFEncoding(_bytes, kCFStringEncodingDOSJapanese);
        case TableEncoding::Windows1252:
            return table_detail::DecodeWithCFEncoding(_bytes, kCFStringEncodingWindowsLatin1);
    }
    return table_detail::SanitizeUTF8(_bytes);
}

TableDialect DetectTableDialect(std::span<const uint8_t> _sample, std::string_view _filename_hint, bool _is_eof)
{
    const auto enc = DetectTableEncoding(_sample, _is_eof);
    TableDialect dialect;
    dialect.encoding = enc.encoding;
    dialect.bom_bytes = enc.bom_bytes;

    // Extension preference.
    char preferred = ',';
    if( const size_t dot = _filename_hint.rfind('.'); dot != std::string_view::npos ) {
        std::string ext(_filename_hint.substr(dot + 1));
        for( char &c : ext )
            c = table_detail::ASCIIToLower(c);
        if( ext == "tsv" || ext == "tab" )
            preferred = '\t';
        else if( ext == "psv" )
            preferred = '|';
    }

    const std::span<const uint8_t> body =
        (enc.bom_bytes <= _sample.size()) ? _sample.subspan(enc.bom_bytes) : std::span<const uint8_t>{};

    constexpr std::array<char, 4> kCandidates = {',', '\t', ';', '|'};
    char best_delim = preferred;
    double best_score = -1.0;

    for( const char cand : kCandidates ) {
        TableDialect trial = dialect;
        trial.delimiter = cand;
        table_detail::TableRowScanner scanner(trial, enc.bom_bytes);
        std::vector<size_t> counts;
        counts.reserve(64);
        scanner.Feed(body, enc.bom_bytes, [&](uint64_t, uint64_t, size_t _cols) {
            counts.push_back(_cols);
            return counts.size() < 50;
        });
        if( _is_eof && counts.size() < 50 ) {
            scanner.FinishEOF(_sample.size(), [&](uint64_t, uint64_t, size_t _cols) { counts.push_back(_cols); });
        }
        if( counts.empty() )
            continue;

        // Compute mode of column counts (>= 2).
        std::unordered_map<size_t, size_t> freq;
        size_t mode_cols = 1;
        size_t mode_freq = 0;
        for( const size_t c : counts ) {
            const size_t f = ++freq[c];
            if( c >= 2 && (f > mode_freq || (f == mode_freq && c > mode_cols)) ) {
                mode_cols = c;
                mode_freq = f;
            }
        }
        if( mode_cols < 2 || mode_freq == 0 )
            continue;

        const double consistency = static_cast<double>(mode_freq) / static_cast<double>(counts.size());
        const double col_bonus = std::min(static_cast<double>(mode_cols), 20.0) * 0.01;
        const double ext_bonus = (cand == preferred) ? 0.08 : 0.0;
        const double score = consistency + col_bonus + ext_bonus;
        if( score > best_score ) {
            best_score = score;
            best_delim = cand;
        }
    }
    dialect.delimiter = best_delim;

    // Header heuristic: compare row 0 vs rows 1..15.
    std::vector<TableRowByteSpan> sample_spans;
    table_detail::TableRowScanner header_scanner(dialect, enc.bom_bytes);
    header_scanner.Feed(body, enc.bom_bytes, [&](uint64_t _s, uint64_t _e, size_t) {
        sample_spans.push_back({_s, _e});
        return sample_spans.size() < 16;
    });
    if( _is_eof && sample_spans.size() < 16 ) {
        header_scanner.FinishEOF(_sample.size(),
                                 [&](uint64_t _s, uint64_t _e, size_t) { sample_spans.push_back({_s, _e}); });
    }

    if( sample_spans.size() >= 2 ) {
        const auto row0 =
            ParseTableRowBytes(_sample.subspan(static_cast<size_t>(sample_spans[0].start),
                                               static_cast<size_t>(sample_spans[0].end - sample_spans[0].start)),
                               dialect,
                               256);
        size_t row0_numeric = 0;
        size_t row0_nonempty = 0;
        for( const auto &cell : row0.cells ) {
            if( !cell.empty() ) {
                ++row0_nonempty;
                if( table_detail::ParseNumericCell(cell).has_value() )
                    ++row0_numeric;
            }
        }
        // If row 0 contains numbers, treat as data unless zero subsequent rows contain numbers.
        dialect.has_header = (row0_nonempty > 0 && row0_numeric == 0);
    }
    else {
        dialect.has_header = false;
    }

    return dialect;
}

std::vector<TableRowByteSpan>
ScanTableRowSpansForTesting(std::span<const uint8_t> _bytes, const TableDialect &_dialect, bool _force_scalar)
{
    std::vector<TableRowByteSpan> spans;
    const size_t start = std::min(_dialect.bom_bytes, _bytes.size());
    table_detail::TableRowScanner scanner(_dialect, start, _force_scalar);
    scanner.Feed(_bytes.subspan(start), start, [&](uint64_t _s, uint64_t _e, size_t) {
        spans.push_back({_s, _e});
        return true;
    });
    scanner.FinishEOF(_bytes.size(), [&](uint64_t _s, uint64_t _e, size_t) { spans.push_back({_s, _e}); });
    return spans;
}

TableRow ParseTableRowBytes(std::span<const uint8_t> _row_bytes, const TableDialect &_dialect, size_t _max_cell_bytes)
{
    TableRow row;
    std::vector<uint8_t> scratch;
    scratch.reserve(64);
    table_detail::ParseTableRowBytesInto(_row_bytes, _dialect, _max_cell_bytes, scratch, row);
    return row;
}

struct TableCellMatcher::Impl {
    std::string query;
    bool case_sensitive = false;
    bool is_regex = false;
    std::unique_ptr<nc_rg_regex_t, table_detail::RegexDeleter> regex;
};

TableCellMatcher::TableCellMatcher() noexcept = default;
TableCellMatcher::~TableCellMatcher() = default;
TableCellMatcher::TableCellMatcher(TableCellMatcher &&) noexcept = default;
TableCellMatcher &TableCellMatcher::operator=(TableCellMatcher &&) noexcept = default;

std::expected<TableCellMatcher, std::string>
TableCellMatcher::Compile(std::string_view _query_utf8, bool _case_sensitive, bool _is_regex)
{
    TableCellMatcher matcher;
    if( _query_utf8.empty() )
        return matcher;

    auto impl = std::make_unique<Impl>();
    impl->query.assign(_query_utf8);
    impl->case_sensitive = _case_sensitive;
    impl->is_regex = _is_regex;

    if( _is_regex ) {
        impl->regex.reset(nc_rg_regex_compile(_query_utf8.data(), _query_utf8.size(), _case_sensitive));
        if( !impl->regex ) {
            if( const auto err = ValidateSearchRegex(_query_utf8, _case_sensitive, false) )
                return std::unexpected(*err);
            return std::unexpected(std::string{"Invalid regular expression"});
        }
    }

    matcher.m_Impl = std::move(impl);
    return matcher;
}

bool TableCellMatcher::Empty() const noexcept
{
    return !m_Impl || m_Impl->query.empty();
}

bool TableCellMatcher::IsRegex() const noexcept
{
    return m_Impl && m_Impl->is_regex;
}

bool TableCellMatcher::CaseSensitive() const noexcept
{
    return m_Impl && m_Impl->case_sensitive;
}

std::string_view TableCellMatcher::Query() const noexcept
{
    return m_Impl ? std::string_view{m_Impl->query} : std::string_view{};
}

bool TableCellMatcher::Matches(std::string_view _cell_utf8) const noexcept
{
    if( !m_Impl || m_Impl->query.empty() || _cell_utf8.empty() )
        return false;
    if( m_Impl->is_regex ) {
        return m_Impl->regex != nullptr &&
               nc_rg_regex_is_match(m_Impl->regex.get(), _cell_utf8.data(), _cell_utf8.size());
    }
    return table_detail::ContainsSubstring(_cell_utf8, m_Impl->query, m_Impl->case_sensitive);
}

void TableCellMatcher::FindMatches(std::string_view _cell_utf8,
                                   std::vector<TableCellMatchRange> &_out,
                                   size_t _max_matches) const
{
    _out.clear();
    if( !m_Impl || m_Impl->query.empty() || _cell_utf8.empty() || _max_matches == 0 )
        return;

    if( m_Impl->is_regex ) {
        if( !m_Impl->regex )
            return;
        if( _max_matches <= 256 ) {
            std::array<nc_rg_match_t, 256> buf{};
            const size_t n = nc_rg_regex_find_all(
                m_Impl->regex.get(), _cell_utf8.data(), _cell_utf8.size(), buf.data(), _max_matches);
            _out.reserve(n);
            for( size_t i = 0; i < n; ++i )
                _out.push_back({static_cast<size_t>(buf[i].offset), static_cast<size_t>(buf[i].len)});
        }
        else {
            std::vector<nc_rg_match_t> buf(_max_matches);
            const size_t n = nc_rg_regex_find_all(
                m_Impl->regex.get(), _cell_utf8.data(), _cell_utf8.size(), buf.data(), _max_matches);
            _out.reserve(n);
            for( size_t i = 0; i < n; ++i )
                _out.push_back({static_cast<size_t>(buf[i].offset), static_cast<size_t>(buf[i].len)});
        }
        return;
    }

    const std::string_view q{m_Impl->query};
    const bool cs = m_Impl->case_sensitive;
    size_t pos = 0;
    while( pos + q.size() <= _cell_utf8.size() && _out.size() < _max_matches ) {
        size_t found = std::string_view::npos;
        if( cs ) {
            found = _cell_utf8.find(q, pos);
        }
        else {
            const auto it = std::search(
                _cell_utf8.begin() + static_cast<ptrdiff_t>(pos),
                _cell_utf8.end(),
                q.begin(),
                q.end(),
                [](char a, char b) { return table_detail::ASCIIToLower(a) == table_detail::ASCIIToLower(b); });
            if( it != _cell_utf8.end() )
                found = static_cast<size_t>(it - _cell_utf8.begin());
        }
        if( found == std::string_view::npos )
            break;
        _out.push_back({found, q.size()});
        pos = found + q.size();
    }
}

std::vector<TableCellMatchRange> TableCellMatcher::FindMatches(std::string_view _cell_utf8, size_t _max_matches) const
{
    std::vector<TableCellMatchRange> out;
    FindMatches(_cell_utf8, out, _max_matches);
    return out;
}

std::vector<TableCellMatchRange>
FindCellMatches(std::string_view _cell_utf8, std::string_view _query_utf8, bool _case_sensitive, bool _is_regex)
{
    if( _cell_utf8.empty() || _query_utf8.empty() )
        return {};
    auto matcher = TableCellMatcher::Compile(_query_utf8, _case_sensitive, _is_regex);
    if( !matcher )
        return {};
    return matcher->FindMatches(_cell_utf8, 256);
}

std::string FormatRowsAsTSV(const std::vector<std::vector<std::string>> &_rows)
{
    std::string out;
    for( size_t r = 0; r < _rows.size(); ++r ) {
        if( r > 0 )
            out.push_back('\n');
        const auto &cols = _rows[r];
        for( size_t c = 0; c < cols.size(); ++c ) {
            if( c > 0 )
                out.push_back('\t');
            const std::string &cell = cols[c];
            const bool needs_quote = cell.find_first_of("\t\r\n\"") != std::string::npos;
            if( !needs_quote ) {
                out.append(cell);
            }
            else {
                out.push_back('"');
                for( const char ch : cell ) {
                    if( ch == '"' )
                        out.push_back('"');
                    out.push_back(ch);
                }
                out.push_back('"');
            }
        }
    }
    return out;
}

std::string FormatRowsAsCSV(const std::vector<std::vector<std::string>> &_rows, char _delimiter)
{
    std::string out;
    for( size_t r = 0; r < _rows.size(); ++r ) {
        if( r > 0 )
            out.push_back('\n');
        const auto &cols = _rows[r];
        for( size_t c = 0; c < cols.size(); ++c ) {
            if( c > 0 )
                out.push_back(_delimiter);
            const std::string &cell = cols[c];
            bool needs_quote = false;
            for( const char ch : cell ) {
                if( ch == _delimiter || ch == '"' || ch == '\r' || ch == '\n' ) {
                    needs_quote = true;
                    break;
                }
            }
            if( !needs_quote ) {
                out.append(cell);
            }
            else {
                out.push_back('"');
                for( const char ch : cell ) {
                    if( ch == '"' )
                        out.push_back('"');
                    out.push_back(ch);
                }
                out.push_back('"');
            }
        }
    }
    return out;
}

TableDocument::TableDocument(std::shared_ptr<TableByteSource> _source, TableDialect _dialect)
    : m_Source(std::move(_source)), m_Dialect(_dialect)
{
    RunInitialSyncScan();
    RefreshHeaderAndColumnSamples();
}

TableDocument::~TableDocument()
{
    CancelBackgroundIndexing();
    WaitForBackgroundIndexing();
}

std::expected<std::shared_ptr<TableDocument>, Error> TableDocument::Open(std::shared_ptr<TableByteSource> _source,
                                                                         std::string_view _filename_hint,
                                                                         std::optional<TableDialect> _override_dialect)
{
    if( !_source )
        return std::unexpected(Error{Error::POSIX, EINVAL});

    TableDialect dialect;
    if( _override_dialect ) {
        dialect = *_override_dialect;
        // Re-check BOM if caller didn't compute bom_bytes.
        const uint64_t size = _source->Size();
        if( size >= 2 && dialect.bom_bytes == 0 ) {
            std::array<uint8_t, 4> hdr{};
            if( const auto got = _source->ReadAt(0, hdr.data(), std::min<uint64_t>(size, 4)); got && *got >= 2 ) {
                if( dialect.encoding == TableEncoding::UTF8 && *got >= 3 && hdr[0] == 0xEF && hdr[1] == 0xBB &&
                    hdr[2] == 0xBF )
                    dialect.bom_bytes = 3;
                else if( dialect.encoding == TableEncoding::UTF16LE && hdr[0] == 0xFF && hdr[1] == 0xFE )
                    dialect.bom_bytes = 2;
                else if( dialect.encoding == TableEncoding::UTF16BE && hdr[0] == 0xFE && hdr[1] == 0xFF )
                    dialect.bom_bytes = 2;
            }
        }
    }
    else {
        const uint64_t file_size = _source->Size();
        const size_t sample_len = static_cast<size_t>(std::min<uint64_t>(file_size, table_detail::kDetectSampleBytes));
        std::vector<uint8_t> sample(sample_len);
        size_t got_total = 0;
        if( sample_len > 0 ) {
            const auto res = _source->ReadAt(0, sample.data(), sample_len);
            if( !res )
                return std::unexpected(res.error());
            got_total = *res;
            sample.resize(got_total);
        }
        dialect = DetectTableDialect(sample, _filename_hint, got_total == file_size);
    }

    return std::make_shared<TableDocument>(std::move(_source), dialect);
}

void TableDocument::RunInitialSyncScan()
{
    const uint64_t file_size = m_Source->Size();
    const uint64_t start = std::min<uint64_t>(m_Dialect.bom_bytes, file_size);

    m_Checkpoints.clear();
    m_TotalRawRows = 0;
    m_IndexedBytes = start;
    m_MaxColumns = 0;
    m_IndexComplete = (start >= file_size);
    m_IndexCancelled = false;

    if( start >= file_size )
        return;

    table_detail::TableRowScanner scanner(m_Dialect, start);
    std::vector<uint8_t> buf;
    uint64_t cursor = start;
    bool stopped_early = false;

    // Scan at least the initial sync budget (and keep reading up to kMaxSingleRowBytes if row 0 is huge).
    while( cursor < file_size && !stopped_early ) {
        const uint64_t limit_bytes = (m_TotalRawRows == 0) ? kMaxSingleRowBytes : kInitialSyncScanBytes;
        if( m_TotalRawRows > 0 && (cursor - start) >= limit_bytes )
            break;
        if( m_TotalRawRows == 0 && (cursor - start) >= kMaxSingleRowBytes )
            break;

        const size_t chunk = static_cast<size_t>(
            std::min<uint64_t>(file_size - cursor, std::min<uint64_t>(kInitialSyncScanBytes, 262144)));
        buf.resize(chunk);
        const auto got = m_Source->ReadAt(cursor, buf.data(), chunk);
        if( !got || *got == 0 )
            break;

        const size_t read_bytes = *got;
        scanner.Feed(
            std::span<const uint8_t>{buf.data(), read_bytes}, cursor, [&](uint64_t _row_start, uint64_t, size_t _cols) {
                if( (m_TotalRawRows % kCheckpointStride) == 0 )
                    m_Checkpoints.push_back(_row_start);
                ++m_TotalRawRows;
                if( _cols > m_MaxColumns )
                    m_MaxColumns = _cols;
                if( m_TotalRawRows >= kInitialSyncMaxRows ) {
                    stopped_early = true;
                    return false;
                }
                return true;
            });
        cursor += read_bytes;
    }

    if( !stopped_early && cursor >= file_size ) {
        scanner.FinishEOF(file_size, [&](uint64_t _row_start, uint64_t, size_t _cols) {
            if( (m_TotalRawRows % kCheckpointStride) == 0 )
                m_Checkpoints.push_back(_row_start);
            ++m_TotalRawRows;
            if( _cols > m_MaxColumns )
                m_MaxColumns = _cols;
        });
        m_IndexedBytes = file_size;
        m_IndexComplete = true;
    }
    else {
        m_IndexedBytes = scanner.RowStart();
        m_IndexComplete = (m_IndexedBytes >= file_size);
    }
}

void TableDocument::StartBackgroundIndexing(std::function<void(const TableIndexProgress &)> _on_progress)
{
    CancelBackgroundIndexing();
    WaitForBackgroundIndexing();

    TableIndexProgress snap = IndexProgress();
    if( snap.complete ) {
        if( _on_progress )
            _on_progress(snap);
        return;
    }

    const std::lock_guard<std::mutex> thread_lock{m_IndexThreadMutex};
    if( m_IndexThread.joinable() )
        m_IndexThread.join();

    m_CancelFlag.store(false, std::memory_order_release);
    m_IndexThread = std::thread([this, on_progress = std::move(_on_progress)]() {
        const uint64_t file_size = m_Source->Size();
        uint64_t start_offset = 0;
        uint64_t row_count = 0;
        size_t max_cols = 0;
        {
            const std::lock_guard<std::mutex> lock{m_IndexMutex};
            start_offset = m_IndexedBytes;
            row_count = m_TotalRawRows;
            max_cols = m_MaxColumns;
        }

        table_detail::TableRowScanner scanner(m_Dialect, start_offset);
        std::vector<uint8_t> buf(table_detail::kStreamChunkBytes);
        std::vector<uint64_t> pending_checkpoints;
        pending_checkpoints.reserve(256);

        uint64_t cursor = start_offset;
        auto last_notify = std::chrono::steady_clock::now();
        bool cancelled = false;

        auto flush_progress = [&](bool _complete, bool _was_cancelled) {
            TableIndexProgress prog;
            {
                const std::lock_guard<std::mutex> lock{m_IndexMutex};
                if( !pending_checkpoints.empty() ) {
                    m_Checkpoints.insert(m_Checkpoints.end(), pending_checkpoints.begin(), pending_checkpoints.end());
                    pending_checkpoints.clear();
                }
                m_TotalRawRows = row_count;
                m_IndexedBytes = _complete ? file_size : scanner.RowStart();
                m_MaxColumns = std::max(m_MaxColumns, max_cols);
                m_IndexComplete = _complete;
                m_IndexCancelled = _was_cancelled;
                prog = TableIndexProgress{
                    .indexed_rows = m_TotalRawRows,
                    .indexed_bytes = m_IndexedBytes,
                    .total_bytes = file_size,
                    .max_columns = m_MaxColumns,
                    .complete = m_IndexComplete,
                    .cancelled = m_IndexCancelled,
                };
            }
            if( on_progress )
                on_progress(prog);
        };

        while( cursor < file_size ) {
            if( m_CancelFlag.load(std::memory_order_acquire) ) {
                cancelled = true;
                break;
            }
            const size_t want = static_cast<size_t>(std::min<uint64_t>(buf.size(), file_size - cursor));
            const auto got = m_Source->ReadAt(cursor, buf.data(), want);
            if( m_CancelFlag.load(std::memory_order_acquire) ) {
                cancelled = true;
                break;
            }
            if( !got || *got == 0 )
                break;

            const size_t read_bytes = *got;
            scanner.Feed(std::span<const uint8_t>{buf.data(), read_bytes},
                         cursor,
                         [&](uint64_t _row_start, uint64_t, size_t _cols) {
                             if( (row_count % kCheckpointStride) == 0 )
                                 pending_checkpoints.push_back(_row_start);
                             ++row_count;
                             if( _cols > max_cols )
                                 max_cols = _cols;
                             return true;
                         });
            cursor += read_bytes;

            const auto now = std::chrono::steady_clock::now();
            if( now - last_notify >= std::chrono::milliseconds{50} ) {
                flush_progress(false, false);
                last_notify = now;
            }
        }

        if( !cancelled ) {
            scanner.FinishEOF(file_size, [&](uint64_t _row_start, uint64_t, size_t _cols) {
                if( (row_count % kCheckpointStride) == 0 )
                    pending_checkpoints.push_back(_row_start);
                ++row_count;
                if( _cols > max_cols )
                    max_cols = _cols;
            });
            flush_progress(true, false);
        }
        else {
            flush_progress(false, true);
        }
    });
}

void TableDocument::CancelBackgroundIndexing()
{
    m_CancelFlag.store(true, std::memory_order_release);
}

void TableDocument::WaitForBackgroundIndexing()
{
    const std::lock_guard<std::mutex> lock{m_IndexThreadMutex};
    if( m_IndexThread.joinable() )
        m_IndexThread.join();
}

TableDialect TableDocument::Dialect() const noexcept
{
    const std::lock_guard<std::mutex> lock{m_MetaMutex};
    return m_Dialect;
}

uint64_t TableDocument::FileSize() const noexcept
{
    return m_Source ? m_Source->Size() : 0;
}

TableIndexProgress TableDocument::IndexProgress() const noexcept
{
    const std::lock_guard<std::mutex> lock{m_IndexMutex};
    return TableIndexProgress{
        .indexed_rows = m_TotalRawRows,
        .indexed_bytes = m_IndexedBytes,
        .total_bytes = m_Source ? m_Source->Size() : 0,
        .max_columns = m_MaxColumns,
        .complete = m_IndexComplete,
        .cancelled = m_IndexCancelled,
    };
}

uint64_t TableDocument::DataRowCount() const noexcept
{
    const bool has_header = Dialect().has_header;
    const std::lock_guard<std::mutex> lock{m_IndexMutex};
    if( has_header )
        return m_TotalRawRows > 0 ? (m_TotalRawRows - 1) : 0;
    return m_TotalRawRows;
}

size_t TableDocument::ColumnCount() const noexcept
{
    const std::lock_guard<std::mutex> lock{m_IndexMutex};
    return m_MaxColumns;
}

std::string TableDocument::ColumnHeader(size_t _col) const
{
    const std::lock_guard<std::mutex> lock{m_MetaMutex};
    if( m_Dialect.has_header && _col < m_HeaderCells.size() && !m_HeaderCells[_col].empty() )
        return m_HeaderCells[_col];
    return "Column " + std::to_string(_col + 1);
}

bool TableDocument::IsColumnNumeric(size_t _col) const noexcept
{
    const std::lock_guard<std::mutex> lock{m_MetaMutex};
    return _col < m_NumericColumns.size() ? m_NumericColumns[_col] : false;
}

void TableDocument::CopyNumericColumns(size_t _first_col, size_t _count, std::vector<uint8_t> &_out) const
{
    _out.resize(_count);
    const std::lock_guard<std::mutex> lock{m_MetaMutex};
    for( size_t i = 0; i < _count; ++i ) {
        const size_t col = _first_col + i;
        _out[i] = (col < m_NumericColumns.size() && m_NumericColumns[col]) ? uint8_t{1} : uint8_t{0};
    }
}

size_t TableDocument::SampledColumnChars(size_t _col) const noexcept
{
    const std::lock_guard<std::mutex> lock{m_MetaMutex};
    return _col < m_SampledColumnChars.size() ? m_SampledColumnChars[_col] : 10;
}

void TableDocument::SetHasHeader(bool _has_header)
{
    {
        const std::lock_guard<std::mutex> lock{m_MetaMutex};
        if( m_Dialect.has_header == _has_header )
            return;
        m_Dialect.has_header = _has_header;
    }
    RefreshHeaderAndColumnSamples();
}

void TableDocument::RefreshHeaderAndColumnSamples()
{
    const bool has_header = Dialect().has_header;
    uint64_t raw_rows = 0;
    size_t cols = 0;
    {
        const std::lock_guard<std::mutex> lock{m_IndexMutex};
        raw_rows = m_TotalRawRows;
        cols = m_MaxColumns;
    }

    std::vector<std::string> headers;
    if( has_header && raw_rows > 0 ) {
        if( auto row0 = GetRawRow(0) )
            headers = row0->cells;
    }

    const size_t sample_cols = std::max(cols, headers.size());
    std::vector<size_t> numeric_hits(sample_cols, 0);
    std::vector<size_t> non_empty_hits(sample_cols, 0);
    std::vector<size_t> max_chars(sample_cols, 6);

    for( size_t c = 0; c < sample_cols; ++c ) {
        const std::string title = (has_header && c < headers.size() && !headers[c].empty())
                                      ? headers[c]
                                      : ("Column " + std::to_string(c + 1));
        max_chars[c] = std::clamp<size_t>(table_detail::CountUTF8DisplayChars(title), 6, 42);
    }

    const uint64_t first_data = has_header ? 1 : 0;
    const uint64_t end_data = std::min<uint64_t>(raw_rows, first_data + 200);
    for( uint64_t r = first_data; r < end_data; ++r ) {
        const auto row = GetRawRow(r);
        if( !row )
            break;
        for( size_t c = 0; c < row->cells.size() && c < sample_cols; ++c ) {
            const std::string &cell = row->cells[c];
            if( cell.empty() )
                continue;
            ++non_empty_hits[c];
            if( table_detail::ParseNumericCell(cell).has_value() )
                ++numeric_hits[c];
            const size_t w = std::min<size_t>(table_detail::CountUTF8DisplayChars(cell), 48);
            if( w > max_chars[c] )
                max_chars[c] = w;
        }
    }

    std::vector<bool> numeric_cols(sample_cols, false);
    for( size_t c = 0; c < sample_cols; ++c ) {
        if( non_empty_hits[c] > 0 && numeric_hits[c] * 5 >= non_empty_hits[c] * 4 )
            numeric_cols[c] = true;
    }

    const std::lock_guard<std::mutex> lock{m_MetaMutex};
    m_HeaderCells = std::move(headers);
    m_NumericColumns = std::move(numeric_cols);
    m_SampledColumnChars = std::move(max_chars);
}

std::shared_ptr<const TableRow> TableDocument::GetDataRow(uint64_t _data_row_index) const
{
    const bool has_header = Dialect().has_header;
    const uint64_t raw_index = has_header ? (_data_row_index + 1) : _data_row_index;
    return GetRawRow(raw_index);
}

std::shared_ptr<const TableRow> TableDocument::GetRawRow(uint64_t _raw_row_index) const
{
    const uint64_t block_idx = _raw_row_index / kCheckpointStride;
    const size_t offset_in_block = static_cast<size_t>(_raw_row_index % kCheckpointStride);

    {
        const std::lock_guard<std::mutex> lock{m_CacheMutex};
        if( const auto it = m_BlockMap.find(block_idx); it != m_BlockMap.end() ) {
            m_BlockLRU.splice(m_BlockLRU.begin(), m_BlockLRU, it->second);
            const auto &rows = it->second->rows;
            if( offset_in_block < rows.size() )
                return rows[offset_in_block];
            // Partial block from earlier during background indexing: fall through to reload!
        }
    }

    // Load block from byte source outside cache mutex.
    uint64_t block_start = 0;
    uint64_t block_end_hint = 0;
    uint64_t total_rows = 0;
    {
        const std::lock_guard<std::mutex> lock{m_IndexMutex};
        if( _raw_row_index >= m_TotalRawRows || block_idx >= m_Checkpoints.size() )
            return nullptr;
        block_start = m_Checkpoints[static_cast<size_t>(block_idx)];
        total_rows = m_TotalRawRows;
        if( block_idx + 1 < m_Checkpoints.size() )
            block_end_hint = m_Checkpoints[static_cast<size_t>(block_idx + 1)];
        else
            block_end_hint = m_IndexedBytes;
    }

    const uint64_t file_size = m_Source->Size();
    const uint64_t read_end = std::min<uint64_t>(file_size, block_end_hint);
    const size_t expected_rows =
        static_cast<size_t>(std::min<uint64_t>(kCheckpointStride, total_rows - block_idx * kCheckpointStride));

    DecodedBlock decoded;
    decoded.block_index = block_idx;
    decoded.rows.reserve(expected_rows);

    const TableDialect dialect = Dialect();
    table_detail::TableRowScanner scanner(dialect, block_start);

    // Read block bytes. If block spans <= kMaxSingleRowBytes, read in one shot; otherwise chunk.
    const uint64_t span_bytes = (read_end > block_start) ? (read_end - block_start) : 0;
    const size_t single_read_cap = static_cast<size_t>(std::min<uint64_t>(span_bytes, kMaxSingleRowBytes));
    std::vector<uint8_t> raw(single_read_cap);
    size_t got_bytes = 0;
    if( single_read_cap > 0 ) {
        const auto res = m_Source->ReadAt(block_start, raw.data(), single_read_cap);
        if( res )
            got_bytes = *res;
        raw.resize(got_bytes);
    }

    std::vector<uint8_t> cell_scratch;
    cell_scratch.reserve(128);

    auto emit_row = [&](uint64_t _s, uint64_t _e, size_t) -> bool {
        const size_t rel_s = static_cast<size_t>(_s - block_start);
        const size_t rel_e = static_cast<size_t>(std::min<uint64_t>(_e - block_start, raw.size()));
        if( rel_s <= rel_e ) {
            auto parsed = std::make_shared<TableRow>();
            table_detail::ParseTableRowBytesInto(std::span<const uint8_t>{raw.data() + rel_s, rel_e - rel_s},
                                                 dialect,
                                                 kDefaultMaxCellBytes,
                                                 cell_scratch,
                                                 *parsed);
            for( const auto &c : parsed->cells )
                decoded.approx_bytes += c.size() + sizeof(std::string);
            decoded.rows.push_back(std::move(parsed));
        }
        return decoded.rows.size() < expected_rows;
    };

    scanner.Feed(std::span<const uint8_t>{raw.data(), raw.size()}, block_start, emit_row);
    if( decoded.rows.size() < expected_rows && block_start + raw.size() >= file_size ) {
        scanner.FinishEOF(file_size, emit_row);
    }

    // Handle extreme case where block exceeded kMaxSingleRowBytes by continuing row-by-row for target.
    if( offset_in_block >= decoded.rows.size() && block_start + raw.size() < read_end ) {
        uint64_t cursor = block_start + raw.size();
        std::vector<uint8_t> chunk_buf(262144);
        std::vector<uint8_t> cur_row;
        auto emit_chunk_row = [&](uint64_t _s, uint64_t _e, size_t) {
            const uint64_t len = std::min<uint64_t>(_e - _s, kMaxSingleRowBytes);
            cur_row.resize(static_cast<size_t>(len));
            if( const auto rr = m_Source->ReadAt(_s, cur_row.data(), cur_row.size()); rr ) {
                auto parsed = std::make_shared<TableRow>();
                table_detail::ParseTableRowBytesInto(std::span<const uint8_t>{cur_row.data(), *rr},
                                                     dialect,
                                                     kDefaultMaxCellBytes,
                                                     cell_scratch,
                                                     *parsed);
                for( const auto &c : parsed->cells )
                    decoded.approx_bytes += c.size() + sizeof(std::string);
                decoded.rows.push_back(std::move(parsed));
            }
            return decoded.rows.size() < expected_rows;
        };
        while( cursor < read_end && decoded.rows.size() <= offset_in_block ) {
            const size_t want = static_cast<size_t>(std::min<uint64_t>(chunk_buf.size(), read_end - cursor));
            const auto res = m_Source->ReadAt(cursor, chunk_buf.data(), want);
            if( !res || *res == 0 )
                break;
            const size_t rb = *res;
            scanner.Feed(std::span<const uint8_t>{chunk_buf.data(), rb}, cursor, emit_chunk_row);
            cursor += rb;
        }
        if( decoded.rows.size() < expected_rows && cursor >= file_size ) {
            scanner.FinishEOF(file_size, emit_chunk_row);
        }
    }

    std::shared_ptr<const TableRow> target =
        (offset_in_block < decoded.rows.size()) ? decoded.rows[offset_in_block] : nullptr;

    // Insert into LRU cache (only cache complete blocks or blocks with rows).
    if( !decoded.rows.empty() ) {
        const std::lock_guard<std::mutex> lock{m_CacheMutex};
        if( const auto existing = m_BlockMap.find(block_idx); existing != m_BlockMap.end() ) {
            m_CacheBytes -= existing->second->approx_bytes;
            m_BlockLRU.erase(existing->second);
            m_BlockMap.erase(existing);
        }
        m_CacheBytes += decoded.approx_bytes;
        m_BlockLRU.push_front(std::move(decoded));
        m_BlockMap[block_idx] = m_BlockLRU.begin();

        while( (m_BlockLRU.size() > kMaxCacheBlocks || m_CacheBytes > kMaxCacheBytes) && m_BlockLRU.size() > 1 ) {
            const auto &back = m_BlockLRU.back();
            m_CacheBytes -= back.approx_bytes;
            m_BlockMap.erase(back.block_index);
            m_BlockLRU.pop_back();
        }
    }

    return target;
}

std::string TableDocument::GetFullCellText(uint64_t _data_row_index, size_t _col) const
{
    const auto cached = GetDataRow(_data_row_index);
    if( !cached || _col >= cached->cells.size() )
        return {};
    if( !cached->truncated )
        return cached->cells[_col];

    // Re-read the exact row bytes with higher cell cap so copying a huge cell is lossless.
    const bool has_header = Dialect().has_header;
    const uint64_t raw_index = has_header ? (_data_row_index + 1) : _data_row_index;
    const std::vector<uint8_t> raw = ReadRawRowBytes(raw_index);
    if( raw.empty() )
        return cached->cells[_col];
    const TableRow full = ParseTableRowBytes(raw, Dialect(), kMaxSingleRowBytes);
    return _col < full.cells.size() ? full.cells[_col] : std::string{};
}

std::vector<uint8_t> TableDocument::ReadRawRowBytes(uint64_t _raw_row_index) const
{
    const uint64_t block_idx = _raw_row_index / kCheckpointStride;
    const size_t offset_in_block = static_cast<size_t>(_raw_row_index % kCheckpointStride);
    uint64_t block_start = 0;
    uint64_t block_end = 0;
    {
        const std::lock_guard<std::mutex> lock{m_IndexMutex};
        if( _raw_row_index >= m_TotalRawRows || block_idx >= m_Checkpoints.size() )
            return {};
        block_start = m_Checkpoints[static_cast<size_t>(block_idx)];
        block_end =
            (block_idx + 1 < m_Checkpoints.size()) ? m_Checkpoints[static_cast<size_t>(block_idx + 1)] : m_IndexedBytes;
    }

    const TableDialect dialect = Dialect();
    table_detail::TableRowScanner scanner(dialect, block_start);
    std::vector<uint8_t> chunk(262144);
    uint64_t cursor = block_start;
    size_t seen = 0;
    uint64_t found_start = 0;
    uint64_t found_end = 0;
    bool found = false;

    while( cursor < block_end && !found ) {
        const size_t want = static_cast<size_t>(std::min<uint64_t>(chunk.size(), block_end - cursor));
        const auto res = m_Source->ReadAt(cursor, chunk.data(), want);
        if( !res || *res == 0 )
            break;
        const size_t rb = *res;
        scanner.Feed(std::span<const uint8_t>{chunk.data(), rb}, cursor, [&](uint64_t _s, uint64_t _e, size_t) {
            if( seen == offset_in_block ) {
                found_start = _s;
                found_end = _e;
                found = true;
                return false;
            }
            ++seen;
            return true;
        });
        cursor += rb;
    }
    if( !found && cursor >= m_Source->Size() ) {
        scanner.FinishEOF(m_Source->Size(), [&](uint64_t _s, uint64_t _e, size_t) {
            if( seen == offset_in_block ) {
                found_start = _s;
                found_end = _e;
                found = true;
            }
            ++seen;
        });
    }
    if( !found || found_end <= found_start )
        return {};
    const size_t len = static_cast<size_t>(std::min<uint64_t>(found_end - found_start, kMaxSingleRowBytes));
    std::vector<uint8_t> out(len);
    const auto res = m_Source->ReadAt(found_start, out.data(), len);
    if( !res )
        return {};
    out.resize(*res);
    return out;
}

TableViewResult TableDocument::BuildView(const TableSortSpec &_sort,
                                         const TableFilterSpec &_filter,
                                         const std::atomic<bool> &_cancel) const
{
    TableViewResult result;
    const bool want_sort = (_sort.column >= 0);
    const bool want_filter = _filter.Active();

    if( !want_sort && !want_filter ) {
        result.is_identity = true;
        result.complete = true;
        return result;
    }

    TableCellMatcher matcher;
    if( want_filter ) {
        auto compiled = TableCellMatcher::Compile(_filter.query, _filter.case_sensitive, _filter.is_regex);
        if( !compiled ) {
            result.is_identity = false;
            result.invalid_regex = true;
            result.error_message = std::move(compiled.error());
            return result;
        }
        matcher = std::move(*compiled);
    }

    result.is_identity = false;
    const TableDialect dialect = Dialect();
    const auto prog = IndexProgress();
    const uint64_t scan_limit_bytes = prog.indexed_bytes;
    const uint64_t file_size = m_Source->Size();
    const uint64_t start_offset = std::min<uint64_t>(dialect.bom_bytes, scan_limit_bytes);
    const bool is_utf16 = table_detail::IsUTF16(dialect.encoding);
    const bool use_raw_prefilter =
        want_filter && !_filter.is_regex && table_detail::CanUseLiteralRawRowPrefilter(_filter.query, dialect);

    struct SortItem {
        uint32_t data_row = 0;
        bool empty = true;
        bool is_numeric = false;
        double numeric_val = 0.0;
        std::string text_key;
    };

    std::vector<SortItem> sort_items;
    std::vector<uint32_t> filtered_rows;

    // Reusable scratch buffers across all streamed rows to minimize heap churn.
    std::vector<uint8_t> assembled;
    std::vector<uint8_t> cell_scratch;
    cell_scratch.reserve(256);
    TableRow parsed_row;

    // Stream sequentially across the file for maximal throughput.
    table_detail::TableRowScanner scanner(dialect, start_offset);
    std::vector<uint8_t> buf(table_detail::kStreamChunkBytes);
    uint64_t cursor = start_offset;
    uint64_t raw_row_idx = 0;
    const size_t sort_col = want_sort ? static_cast<size_t>(_sort.column) : 0;

    auto process_row =
        [&](uint64_t _s, uint64_t _e, std::span<const uint8_t> _cur_chunk, uint64_t _chunk_base) -> bool {
        if( _cancel.load(std::memory_order_acquire) ) {
            result.cancelled = true;
            return false;
        }
        const uint64_t cur_raw = raw_row_idx++;
        if( dialect.has_header && cur_raw == 0 )
            return true;
        const uint64_t data_row = dialect.has_header ? (cur_raw - 1) : cur_raw;
        if( data_row > std::numeric_limits<uint32_t>::max() )
            return false;

        std::span<const uint8_t> row_slice;
        if( _s >= _chunk_base && _e <= _chunk_base + _cur_chunk.size() ) {
            row_slice = _cur_chunk.subspan(static_cast<size_t>(_s - _chunk_base), static_cast<size_t>(_e - _s));
        }
        else {
            const size_t len = static_cast<size_t>(std::min<uint64_t>(_e - _s, kMaxSingleRowBytes));
            assembled.resize(len);
            if( const auto rr = m_Source->ReadAt(_s, assembled.data(), len); rr ) {
                assembled.resize(*rr);
                row_slice = assembled;
            }
        }

        // Fast path: sort without text filter -> extract only the single sort column with zero cell-vector allocations.
        if( want_sort && !want_filter ) {
            SortItem item;
            item.data_row = static_cast<uint32_t>(data_row);
            if( table_detail::ExtractSingleColumnBytes(
                    row_slice, dialect, sort_col, kDefaultMaxCellBytes, cell_scratch) ) {
                item.empty = false;
                if( !is_utf16 ) {
                    const std::string_view raw_sv{reinterpret_cast<const char *>(cell_scratch.data()),
                                                  cell_scratch.size()};
                    if( const auto num = table_detail::ParseNumericCell(raw_sv) ) {
                        item.is_numeric = true;
                        item.numeric_val = *num;
                    }
                    else {
                        table_detail::DecodeTableBytesToUTF8Into(cell_scratch, dialect.encoding, item.text_key);
                    }
                }
                else {
                    std::string decoded = DecodeTableBytesToUTF8(cell_scratch, dialect.encoding);
                    if( const auto num = table_detail::ParseNumericCell(decoded) ) {
                        item.is_numeric = true;
                        item.numeric_val = *num;
                    }
                    else {
                        item.text_key = std::move(decoded);
                    }
                }
            }
            sort_items.push_back(std::move(item));
            return true;
        }

        // Raw-row literal prefilter skips non-matching rows with zero allocations before full CSV parsing.
        if( use_raw_prefilter ) {
            const std::string_view raw_sv{reinterpret_cast<const char *>(row_slice.data()), row_slice.size()};
            if( !table_detail::ContainsSubstring(raw_sv, _filter.query, _filter.case_sensitive) )
                return true;
        }

        table_detail::ParseTableRowBytesInto(row_slice, dialect, kDefaultMaxCellBytes, cell_scratch, parsed_row);

        if( want_filter ) {
            bool matched = false;
            for( const std::string &cell : parsed_row.cells ) {
                if( matcher.Matches(cell) ) {
                    matched = true;
                    break;
                }
            }
            if( !matched )
                return true;
        }

        if( want_sort ) {
            SortItem item;
            item.data_row = static_cast<uint32_t>(data_row);
            if( sort_col < parsed_row.cells.size() && !parsed_row.cells[sort_col].empty() ) {
                item.empty = false;
                const std::string &cell = parsed_row.cells[sort_col];
                if( const auto num = table_detail::ParseNumericCell(cell) ) {
                    item.is_numeric = true;
                    item.numeric_val = *num;
                }
                else {
                    item.text_key = cell;
                }
            }
            sort_items.push_back(std::move(item));
        }
        else {
            filtered_rows.push_back(static_cast<uint32_t>(data_row));
        }
        return true;
    };

    while( cursor < scan_limit_bytes ) {
        if( _cancel.load(std::memory_order_acquire) ) {
            result.cancelled = true;
            return result;
        }
        const size_t want = static_cast<size_t>(std::min<uint64_t>(buf.size(), scan_limit_bytes - cursor));
        const auto got = m_Source->ReadAt(cursor, buf.data(), want);
        if( !got || *got == 0 )
            break;
        const size_t rb = *got;
        const std::span<const uint8_t> view{buf.data(), rb};
        const bool ok = scanner.Feed(
            view, cursor, [&](uint64_t _s, uint64_t _e, size_t) { return process_row(_s, _e, view, cursor); });
        cursor += rb;
        if( !ok )
            break;
    }

    if( !result.cancelled && scan_limit_bytes >= file_size ) {
        scanner.FinishEOF(file_size, [&](uint64_t _s, uint64_t _e, size_t) {
            (void)process_row(_s, _e, std::span<const uint8_t>{}, cursor);
        });
    }

    if( result.cancelled )
        return result;

    if( want_sort ) {
        const bool asc = _sort.ascending;
        std::stable_sort(sort_items.begin(), sort_items.end(), [asc](const SortItem &_a, const SortItem &_b) {
            // Empty cells always sort last regardless of direction.
            if( _a.empty != _b.empty )
                return !_a.empty;
            if( _a.empty && _b.empty )
                return false;
            if( _a.is_numeric && _b.is_numeric ) {
                if( _a.numeric_val != _b.numeric_val )
                    return asc ? (_a.numeric_val < _b.numeric_val) : (_a.numeric_val > _b.numeric_val);
                return false;
            }
            if( _a.is_numeric != _b.is_numeric )
                return _a.is_numeric; // Numbers before text.
            const int cmp = table_detail::CompareStringsCaseInsensitive(_a.text_key, _b.text_key);
            if( cmp != 0 )
                return asc ? (cmp < 0) : (cmp > 0);
            return false;
        });

        result.row_indices.reserve(sort_items.size());
        for( const auto &it : sort_items )
            result.row_indices.push_back(it.data_row);
    }
    else {
        result.row_indices = std::move(filtered_rows);
    }

    result.complete = true;
    return result;
}

TableSearchResult TableDocument::SearchCells(std::string_view _query_utf8,
                                             bool _case_sensitive,
                                             bool _is_regex,
                                             const std::vector<uint32_t> &_view_rows,
                                             bool _use_identity,
                                             const std::atomic<bool> &_cancel,
                                             size_t _max_matches) const
{
    TableSearchResult res;
    if( _query_utf8.empty() )
        return res;

    auto compiled = TableCellMatcher::Compile(_query_utf8, _case_sensitive, _is_regex);
    if( !compiled ) {
        res.invalid_regex = true;
        res.error_message = std::move(compiled.error());
        return res;
    }
    const TableCellMatcher &matcher = *compiled;

    const TableDialect dialect = Dialect();
    const auto prog = IndexProgress();
    const uint64_t indexed_data_rows =
        dialect.has_header ? (prog.indexed_rows > 0 ? (prog.indexed_rows - 1) : 0) : prog.indexed_rows;
    if( indexed_data_rows == 0 || (!_use_identity && _view_rows.empty()) )
        return res;

    const uint64_t scan_limit_bytes = prog.indexed_bytes;
    const uint64_t file_size = m_Source->Size();
    const uint64_t start_offset = std::min<uint64_t>(dialect.bom_bytes, scan_limit_bytes);
    const bool use_raw_prefilter = !_is_regex && table_detail::CanUseLiteralRawRowPrefilter(_query_utf8, dialect);

    constexpr uint32_t kSkipRow = std::numeric_limits<uint32_t>::max();
    std::vector<uint32_t> data_to_disp;
    if( !_use_identity ) {
        data_to_disp.assign(static_cast<size_t>(indexed_data_rows), kSkipRow);
        for( size_t disp = 0; disp < _view_rows.size(); ++disp ) {
            const uint32_t dr = _view_rows[disp];
            if( dr < data_to_disp.size() )
                data_to_disp[dr] = static_cast<uint32_t>(disp);
        }
    }

    auto match_less = [](const TableSearchMatch &_a, const TableSearchMatch &_b) noexcept {
        if( _a.row != _b.row )
            return _a.row < _b.row;
        if( _a.col != _b.col )
            return _a.col < _b.col;
        return _a.byte_offset < _b.byte_offset;
    };

    // In sorted/filtered mode, periodically prune oversized buffers so memory stays bounded while
    // preserving exact top-_max_matches matches in (disp_row, col, byte_offset) order.
    uint64_t max_disp_row_threshold = std::numeric_limits<uint64_t>::max();
    const size_t prune_watermark = (_max_matches > 0 && _max_matches < (std::numeric_limits<size_t>::max() / 2))
                                       ? std::max<size_t>(_max_matches * 2, 1024)
                                       : std::numeric_limits<size_t>::max();

    std::vector<uint8_t> buf(table_detail::kStreamChunkBytes);
    std::vector<uint8_t> assembled;
    std::vector<uint8_t> cell_scratch;
    cell_scratch.reserve(256);
    TableRow parsed_row;
    std::vector<TableCellMatchRange> cell_matches;
    cell_matches.reserve(16);

    table_detail::TableRowScanner scanner(dialect, start_offset);
    uint64_t cursor = start_offset;
    uint64_t raw_row_idx = 0;
    uint64_t scanned_data_rows = 0;
    bool stopped = false;

    auto process_row =
        [&](uint64_t _s, uint64_t _e, std::span<const uint8_t> _cur_chunk, uint64_t _chunk_base) -> bool {
        if( (raw_row_idx & 255u) == 0 && _cancel.load(std::memory_order_acquire) ) {
            res.cancelled = true;
            return false;
        }
        const uint64_t cur_raw = raw_row_idx++;
        if( cur_raw >= prog.indexed_rows )
            return false;
        if( dialect.has_header && cur_raw == 0 )
            return true;

        const uint64_t data_row = dialect.has_header ? (cur_raw - 1) : cur_raw;
        uint64_t disp_row = data_row;
        if( !_use_identity ) {
            if( data_row >= data_to_disp.size() ) {
                ++scanned_data_rows;
                return true;
            }
            const uint32_t mapped = data_to_disp[static_cast<size_t>(data_row)];
            if( mapped == kSkipRow ) {
                ++scanned_data_rows;
                return true;
            }
            disp_row = mapped;
            if( disp_row > max_disp_row_threshold ) {
                ++scanned_data_rows;
                return true;
            }
        }

        std::span<const uint8_t> row_slice;
        if( _s >= _chunk_base && _e <= _chunk_base + _cur_chunk.size() ) {
            row_slice = _cur_chunk.subspan(static_cast<size_t>(_s - _chunk_base), static_cast<size_t>(_e - _s));
        }
        else {
            const size_t len = static_cast<size_t>(std::min<uint64_t>(_e - _s, kMaxSingleRowBytes));
            assembled.resize(len);
            if( const auto rr = m_Source->ReadAt(_s, assembled.data(), len); rr ) {
                assembled.resize(*rr);
                row_slice = assembled;
            }
        }

        if( use_raw_prefilter ) {
            const std::string_view raw_sv{reinterpret_cast<const char *>(row_slice.data()), row_slice.size()};
            if( !table_detail::ContainsSubstring(raw_sv, _query_utf8, _case_sensitive) ) {
                ++scanned_data_rows;
                return true;
            }
        }

        table_detail::ParseTableRowBytesInto(row_slice, dialect, kDefaultMaxCellBytes, cell_scratch, parsed_row);

        for( size_t c = 0; c < parsed_row.cells.size(); ++c ) {
            if( parsed_row.cells[c].empty() )
                continue;
            matcher.FindMatches(parsed_row.cells[c], cell_matches, 256);
            for( const auto &m : cell_matches ) {
                ++res.total_matches;
                if( _use_identity ) {
                    if( res.matches.size() < _max_matches ) {
                        res.matches.push_back({disp_row, c, m.byte_offset, m.byte_length});
                    }
                    else {
                        res.capped = true;
                        stopped = true;
                        return false;
                    }
                }
                else {
                    if( _max_matches == 0 ) {
                        res.capped = true;
                        stopped = true;
                        return false;
                    }
                    res.matches.push_back({disp_row, c, m.byte_offset, m.byte_length});
                }
            }
        }

        if( !_use_identity && res.matches.size() >= prune_watermark ) {
            std::sort(res.matches.begin(), res.matches.end(), match_less);
            res.matches.resize(_max_matches);
            res.capped = true;
            max_disp_row_threshold = res.matches.back().row;
        }

        ++scanned_data_rows;
        return true;
    };

    while( cursor < scan_limit_bytes && !stopped ) {
        if( _cancel.load(std::memory_order_acquire) ) {
            res.cancelled = true;
            return res;
        }
        const size_t want = static_cast<size_t>(std::min<uint64_t>(buf.size(), scan_limit_bytes - cursor));
        const auto got = m_Source->ReadAt(cursor, buf.data(), want);
        if( !got || *got == 0 )
            break;
        const size_t rb = *got;
        const std::span<const uint8_t> view{buf.data(), rb};
        const bool ok = scanner.Feed(
            view, cursor, [&](uint64_t _s, uint64_t _e, size_t) { return process_row(_s, _e, view, cursor); });
        cursor += rb;
        if( !ok )
            break;
    }

    if( !res.cancelled && !stopped && scan_limit_bytes >= file_size ) {
        scanner.FinishEOF(file_size, [&](uint64_t _s, uint64_t _e, size_t) {
            if( !stopped && !res.cancelled )
                (void)process_row(_s, _e, std::span<const uint8_t>{}, cursor);
        });
    }

    if( res.cancelled )
        return res;

    if( !_use_identity ) {
        std::sort(res.matches.begin(), res.matches.end(), match_less);
        if( res.matches.size() > _max_matches ) {
            res.capped = true;
            res.matches.resize(_max_matches);
        }
        res.scanned_rows =
            (scanned_data_rows >= indexed_data_rows && !res.capped) ? static_cast<uint64_t>(_view_rows.size()) : 0;
    }
    else {
        res.scanned_rows = scanned_data_rows;
    }

    return res;
}

} // namespace nc::viewer
