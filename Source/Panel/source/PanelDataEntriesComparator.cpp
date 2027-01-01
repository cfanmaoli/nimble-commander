// Copyright (C) 2017-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "PanelDataEntriesComparator.h"
#include "PanelDataItemVolatileData.h"
#include "PanelDataExternalEntryKey.h"
#include <CoreFoundation/CoreFoundation.h>
#include <algorithm>
#include <array>
#include <cstdint>
#include <cstring>
#include <limits>
#include <optional>
#include <pstld/pstld.h>
#include <string>
#include <string_view>
#include <vector>

namespace nc::panel::data {

namespace {
namespace comparator_detail {

constexpr size_t kSchwartzianThreshold = 64;
constexpr size_t kParallelSubrangeThreshold = 10'000;

inline unsigned char AsciiLowerFast(const unsigned char _c) noexcept
{
    return (static_cast<unsigned>(_c - 'A') <= ('Z' - 'A')) ? static_cast<unsigned char>(_c | 0x20U) : _c;
}

// Single-pass ASCII check + branchless lowercase comparison.
// Falls back to std::nullopt whenever any non-ASCII byte is encountered at or immediately after
// a differing position (preventing false ordering on NFD combining marks such as "a\u0301" vs "b").
std::optional<int>
TryCompareAscii(const std::string_view _lhs, const std::string_view _rhs, const bool _case_sensitive) noexcept
{
    const size_t n1 = _lhs.size();
    const size_t n2 = _rhs.size();
    const char *const p1 = _lhs.data();
    const char *const p2 = _rhs.data();
    const size_t common = std::min(n1, n2);

    const auto next_is_ascii = [](const char *_p, size_t _idx, size_t _len) noexcept -> bool {
        return _idx >= _len || static_cast<unsigned char>(_p[_idx]) < 0x80U;
    };

    if( _case_sensitive ) {
        for( size_t i = 0; i != common; ++i ) {
            const auto lhs = static_cast<unsigned char>(p1[i]);
            const auto rhs = static_cast<unsigned char>(p2[i]);
            if( (lhs | rhs) >= 0x80U )
                return std::nullopt;
            if( lhs != rhs ) {
                if( !next_is_ascii(p1, i + 1, n1) || !next_is_ascii(p2, i + 1, n2) )
                    return std::nullopt;
                return lhs < rhs ? -1 : 1;
            }
        }
    }
    else {
        for( size_t i = 0; i != common; ++i ) {
            const auto raw_lhs = static_cast<unsigned char>(p1[i]);
            const auto raw_rhs = static_cast<unsigned char>(p2[i]);
            if( (raw_lhs | raw_rhs) >= 0x80U )
                return std::nullopt;
            const auto lhs = AsciiLowerFast(raw_lhs);
            const auto rhs = AsciiLowerFast(raw_rhs);
            if( lhs != rhs ) {
                if( !next_is_ascii(p1, i + 1, n1) || !next_is_ascii(p2, i + 1, n2) )
                    return std::nullopt;
                return lhs < rhs ? -1 : 1;
            }
        }
    }

    if( n1 == n2 )
        return 0;
    if( !next_is_ascii(p1, common, n1) || !next_is_ascii(p2, common, n2) )
        return std::nullopt;
    return n1 < n2 ? -1 : 1;
}

int CompareCStringCaseInsensitive(const char *_1st, const char *_2nd) noexcept
{
    const auto *p1 = reinterpret_cast<const unsigned char *>(_1st);
    const auto *p2 = reinterpret_cast<const unsigned char *>(_2nd);
    while( true ) {
        const unsigned char raw1 = *p1;
        const unsigned char raw2 = *p2;
        if( (raw1 | raw2) >= 0x80U )
            return strcasecmp(reinterpret_cast<const char *>(p1), reinterpret_cast<const char *>(p2));
        const unsigned char c1 = AsciiLowerFast(raw1);
        const unsigned char c2 = AsciiLowerFast(raw2);
        if( c1 != c2 )
            return static_cast<int>(c1) - static_cast<int>(c2);
        if( c1 == 0 )
            return 0;
        ++p1;
        ++p2;
    }
}

constexpr uint32_t kInvalidCodePoint = 0xFFFFFFFFU;

// CFStringCreateWithBytes(..., kCFStringEncodingUTF8, false) strips a single leading UTF-8 BOM
// (EF BB BF). Reject leading-BOM strings from the direct UTF-8 fast paths so they delegate to
// CFStringCompare directly and stay 100% identical across macOS versions.
inline bool HasLeadingUtf8Bom(const std::string_view _s) noexcept
{
    return _s.size() >= 3 && static_cast<uint8_t>(_s[0]) == 0xEFU && static_cast<uint8_t>(_s[1]) == 0xBBU &&
           static_cast<uint8_t>(_s[2]) == 0xBFU;
}

inline uint32_t DecodeUtf8One(const uint8_t *&_p, const uint8_t *const _end) noexcept
{
    const uint8_t b0 = *_p;
    if( b0 < 0x80U ) {
        ++_p;
        return b0;
    }
    if( b0 < 0xC2U )
        return kInvalidCodePoint;
    if( b0 < 0xE0U ) {
        if( _end - _p < 2 )
            return kInvalidCodePoint;
        const uint8_t b1 = _p[1];
        if( (b1 & 0xC0U) != 0x80U )
            return kInvalidCodePoint;
        _p += 2;
        return (static_cast<uint32_t>(b0 & 0x1FU) << 6) | static_cast<uint32_t>(b1 & 0x3FU);
    }
    if( b0 < 0xF0U ) {
        if( _end - _p < 3 )
            return kInvalidCodePoint;
        const uint8_t b1 = _p[1];
        const uint8_t b2 = _p[2];
        if( (b1 & 0xC0U) != 0x80U || (b2 & 0xC0U) != 0x80U )
            return kInvalidCodePoint;
        const uint32_t cp = (static_cast<uint32_t>(b0 & 0x0FU) << 12) | (static_cast<uint32_t>(b1 & 0x3FU) << 6) |
                            static_cast<uint32_t>(b2 & 0x3FU);
        if( cp < 0x800U || (cp >= 0xD800U && cp <= 0xDFFFU) )
            return kInvalidCodePoint;
        _p += 3;
        return cp;
    }
    if( b0 <= 0xF4U ) {
        if( _end - _p < 4 )
            return kInvalidCodePoint;
        const uint8_t b1 = _p[1];
        const uint8_t b2 = _p[2];
        const uint8_t b3 = _p[3];
        if( (b1 & 0xC0U) != 0x80U || (b2 & 0xC0U) != 0x80U || (b3 & 0xC0U) != 0x80U )
            return kInvalidCodePoint;
        const uint32_t cp = (static_cast<uint32_t>(b0 & 0x07U) << 18) | (static_cast<uint32_t>(b1 & 0x3FU) << 12) |
                            (static_cast<uint32_t>(b2 & 0x3FU) << 6) | static_cast<uint32_t>(b3 & 0x3FU);
        if( cp < 0x10000U || cp > 0x10FFFFU )
            return kInvalidCodePoint;
        _p += 4;
        return cp;
    }
    return kInvalidCodePoint;
}

inline void AppendUtf8(const uint32_t _cp, std::string &_out)
{
    if( _cp < 0x80U ) {
        _out.push_back(static_cast<char>(_cp));
    }
    else if( _cp < 0x800U ) {
        _out.push_back(static_cast<char>(0xC0U | (_cp >> 6)));
        _out.push_back(static_cast<char>(0x80U | (_cp & 0x3FU)));
    }
    else if( _cp < 0x10000U ) {
        _out.push_back(static_cast<char>(0xE0U | (_cp >> 12)));
        _out.push_back(static_cast<char>(0x80U | ((_cp >> 6) & 0x3FU)));
        _out.push_back(static_cast<char>(0x80U | (_cp & 0x3FU)));
    }
    else {
        _out.push_back(static_cast<char>(0xF0U | (_cp >> 18)));
        _out.push_back(static_cast<char>(0x80U | ((_cp >> 12) & 0x3FU)));
        _out.push_back(static_cast<char>(0x80U | ((_cp >> 6) & 0x3FU)));
        _out.push_back(static_cast<char>(0x80U | (_cp & 0x3FU)));
    }
}

bool IsValidNonNulUtf8(const std::string_view _s) noexcept
{
    const auto *p = reinterpret_cast<const uint8_t *>(_s.data());
    const auto *const end = p + _s.size();
    while( p < end ) {
        const uint8_t b0 = *p;
        if( b0 < 0x80U ) {
            if( b0 == 0U )
                return false;
            ++p;
            continue;
        }
        if( DecodeUtf8One(p, end) == kInvalidCodePoint )
            return false;
    }
    return true;
}

// Bijection on valid UTF-8 lead bytes [0x00..0xF4] that swaps U+E000..U+FFFF ([0xEE..0xEF]) after
// U+10000..U+10FFFF ([0xF0..0xF4]), matching UTF-16 code-unit order (CFStringCompare(..., 0))
// while preserving 8-byte ASCII prefixes.
inline uint8_t RemapUtf8LeadForUtf16Order(const uint8_t _b) noexcept
{
    if( _b < 0xEEU )
        return _b;
    if( _b <= 0xEFU )
        return static_cast<uint8_t>(_b + 5U); // 0xF3..0xF4
    return static_cast<uint8_t>(_b - 2U);     // 0xEE..0xF2 (for 0xF0..0xF4)
}

inline int CompareRawFrom8(const std::string_view _a, const std::string_view _b) noexcept
{
    const size_t rem_a = _a.size() - 8;
    const size_t rem_b = _b.size() - 8;
    const size_t common = std::min(rem_a, rem_b);
    if( common != 0 ) {
        const int cmp = std::memcmp(_a.data() + 8, _b.data() + 8, common);
        if( cmp != 0 )
            return cmp < 0 ? -1 : 1;
    }
    return rem_a < rem_b ? -1 : (rem_a > rem_b ? 1 : 0);
}

// Exact UTF-16 code-unit comparison of two valid UTF-8 strings whose raw bytes [0.._start) match.
// Matches CFStringCompare(a, b, 0) with 0 differences across all Unicode codepoints.
int CompareValidUtf8AsUtf16From(const std::string_view _a, const std::string_view _b, const size_t _start) noexcept
{
    const auto *const pa = reinterpret_cast<const uint8_t *>(_a.data());
    const auto *const pb = reinterpret_cast<const uint8_t *>(_b.data());
    const size_t na = _a.size();
    const size_t nb = _b.size();
    const size_t common = std::min(na, nb);
    size_t i = _start;
    while( i < common && pa[i] == pb[i] )
        ++i;
    if( i == common )
        return na < nb ? -1 : (na > nb ? 1 : 0);
    if( (pa[i] | pb[i]) < 0x80U )
        return pa[i] < pb[i] ? -1 : 1;
    while( i > 0 && (pa[i] & 0xC0U) == 0x80U )
        --i;
    const uint8_t *qa = pa + i;
    const uint8_t *qb = pb + i;
    const uint32_t cpa = DecodeUtf8One(qa, pa + na);
    const uint32_t cpb = DecodeUtf8One(qb, pb + nb);
    const uint32_t ua = (cpa <= 0xFFFFU) ? cpa : (0xD800U + ((cpa - 0x10000U) >> 10));
    const uint32_t ub = (cpb <= 0xFFFFU) ? cpb : (0xD800U + ((cpb - 0x10000U) >> 10));
    if( ua != ub )
        return ua < ub ? -1 : 1;
    return cpa < cpb ? -1 : (cpa > cpb ? 1 : 0);
}

std::optional<int> TryCompareUtf8CaseSensitive(const std::string_view _lhs, const std::string_view _rhs) noexcept
{
    if( HasLeadingUtf8Bom(_lhs) || HasLeadingUtf8Bom(_rhs) )
        return std::nullopt;
    if( !IsValidNonNulUtf8(_lhs) || !IsValidNonNulUtf8(_rhs) )
        return std::nullopt;
    return CompareValidUtf8AsUtf16From(_lhs, _rhs, 0);
}

// Builds a CaseSensitive NameSortEntry prefix key + full UTF-8 validation in a single pass.
// prefix_kind values:
//   0 = invalid UTF-8 / embedded NUL / leading BOM (fall back to CFStringCompare)
//   1 = valid UTF-8, len > 8, contains byte >= 0xEE (tie-break via CompareValidUtf8AsUtf16From(..., 8))
//   2 = valid UTF-8, len <= 8 (entire string encoded in prefix_key)
//   3 = valid UTF-8, len > 8, all bytes < 0xEE (tie-break via CompareRawFrom8)
uint32_t BuildCaseSensitivePrefixKey(const std::string_view _s, uint64_t &_out_key) noexcept
{
    const auto *const p = reinterpret_cast<const uint8_t *>(_s.data());
    const size_t len = _s.size();
    const uint8_t *const end = p + len;

    uint64_t key = 0;
    size_t i = 0;
    const size_t pref_lim = std::min<size_t>(8, len);
    bool all_ascii_pref = true;
    for( ; i < pref_lim; ++i ) {
        const uint8_t c = p[i];
        if( c == 0U )
            return 0U;
        if( c >= 0x80U ) {
            all_ascii_pref = false;
            break;
        }
        key |= static_cast<uint64_t>(c) << ((7U - i) * 8U);
    }
    if( all_ascii_pref ) {
        if( len <= 8 ) {
            _out_key = key;
            return 2U;
        }
        uint8_t or_hi = 0;
        bool has_nul = false;
        for( size_t j = 8; j < len; ++j ) {
            const uint8_t c = p[j];
            or_hi |= c;
            if( c == 0U )
                has_nul = true;
        }
        if( has_nul )
            return 0U;
        if( or_hi < 0x80U ) {
            _out_key = key;
            return 3U;
        }
        bool simple_u16 = true;
        const uint8_t *q = p + 8;
        while( q < end ) {
            const uint8_t b0 = *q;
            if( b0 < 0x80U ) {
                ++q;
                continue;
            }
            if( b0 >= 0xEEU )
                simple_u16 = false;
            if( DecodeUtf8One(q, end) == kInvalidCodePoint )
                return 0U;
        }
        _out_key = key;
        return simple_u16 ? 3U : 1U;
    }

    if( HasLeadingUtf8Bom(_s) )
        return 0U;
    bool simple_u16 = true;
    const uint8_t *q = p + i;
    size_t pos = i;
    while( q < end ) {
        const uint8_t b0 = *q;
        if( b0 < 0x80U ) {
            if( b0 == 0U )
                return 0U;
            if( pos < 8 )
                key |= static_cast<uint64_t>(b0) << ((7U - pos) * 8U);
            ++pos;
            ++q;
            continue;
        }
        if( b0 >= 0xEEU )
            simple_u16 = false;
        const uint8_t *const prev = q;
        const uint32_t cp = DecodeUtf8One(q, end);
        if( cp == kInvalidCodePoint )
            return 0U;
        if( pos < 8 ) {
            key |= static_cast<uint64_t>(RemapUtf8LeadForUtf16Order(*prev)) << ((7U - pos) * 8U);
            ++pos;
            for( const uint8_t *r = prev + 1; r < q && pos < 8; ++r, ++pos )
                key |= static_cast<uint64_t>(*r) << ((7U - pos) * 8U);
        }
    }
    _out_key = key;
    if( len <= 8 )
        return 2U;
    return simple_u16 ? 3U : 1U;
}

// Runtime OS-exact BMP case-folding table built lazily from CFStringFold(..., kCFCompareCaseInsensitive, nullptr).
// CFStringCompare(a, b, kCFCompareCaseInsensitive) folds every BMP codepoint identically to CFStringFold,
// leaves non-BMP codepoints (>= U+10000) unfolded, and compares resulting Unicode scalar values
// (exact UTF-8 byte order). Only ~18 of 256 BMP pages contain folding codepoints; all CJK, Hangul,
// Hiragana, and Katakana pages are identity pages (nullptr) requiring zero per-character table lookups.
struct BmpCaseFoldTable {
    static constexpr size_t kMaxFoldBytes = 32;

    std::array<const uint32_t *, 256> pages{};
    std::vector<std::array<uint32_t, 256>> page_storage;
    std::string multi_utf8;
    bool valid = false;

    static const BmpCaseFoldTable &Instance() noexcept
    {
        // Intentional process-lifetime immutable table (avoids -Wexit-time-destructors and heap allocation).
        [[clang::no_destroy]] static const BmpCaseFoldTable instance;
        return instance;
    }

    BmpCaseFoldTable() noexcept
    {
        CFMutableStringRef mut = nullptr;
        try {
            mut = CFStringCreateMutable(nullptr, 512);
            if( mut == nullptr )
                return;
            const CFStringRef empty = CFSTR("");
            std::array<UniChar, 256> orig{};
            std::array<UniChar, 256> folded{};
            std::array<uint64_t, 4> page_mask{};

            for( uint32_t page = 0; page < 256; ++page ) {
                if( page >= 0xD8U && page <= 0xDFU )
                    continue; // UTF-16 surrogates
                for( uint32_t lo = 0; lo < 256; ++lo )
                    orig[lo] = static_cast<UniChar>((page << 8) | lo);
                CFStringReplaceAll(mut, empty);
                CFStringAppendCharacters(mut, orig.data(), 256);
                CFStringFold(mut, kCFCompareCaseInsensitive, nullptr);
                const CFIndex flen = CFStringGetLength(mut);
                bool changed = (flen != 256);
                if( !changed ) {
                    CFStringGetCharacters(mut, CFRangeMake(0, 256), folded.data());
                    changed = (std::memcmp(orig.data(), folded.data(), 256 * sizeof(UniChar)) != 0);
                }
                if( !changed )
                    continue;

                page_mask[page >> 6] |= (uint64_t{1} << (page & 63U));
                page_storage.emplace_back();
                auto &tbl = page_storage.back();
                for( uint32_t lo = 0; lo < 256; ++lo ) {
                    const UniChar ch = static_cast<UniChar>((page << 8) | lo);
                    CFStringReplaceAll(mut, empty);
                    CFStringAppendCharacters(mut, &ch, 1);
                    CFStringFold(mut, kCFCompareCaseInsensitive, nullptr);
                    const CFIndex n = CFStringGetLength(mut);
                    if( n == 1 ) {
                        tbl[lo] = CFStringGetCharacterAtIndex(mut, 0);
                    }
                    else if( n > 1 && n <= 16 ) {
                        std::array<UniChar, 16> tmp{};
                        CFStringGetCharacters(mut, CFRangeMake(0, n), tmp.data());
                        const size_t off = multi_utf8.size();
                        for( CFIndex k = 0; k < n; ++k ) {
                            uint32_t cp = tmp[static_cast<size_t>(k)];
                            if( cp >= 0xD800U && cp <= 0xDBFFU && k + 1 < n ) {
                                const uint32_t lo_surr = tmp[static_cast<size_t>(k + 1)];
                                if( lo_surr >= 0xDC00U && lo_surr <= 0xDFFFU ) {
                                    cp = 0x10000U + ((cp - 0xD800U) << 10) + (lo_surr - 0xDC00U);
                                    ++k;
                                }
                            }
                            AppendUtf8(cp, multi_utf8);
                        }
                        const size_t flen_bytes = multi_utf8.size() - off;
                        if( flen_bytes == 0 || flen_bytes > kMaxFoldBytes || off >= (size_t{1} << 24) ) {
                            CFRelease(mut);
                            mut = nullptr;
                            pages.fill(nullptr);
                            page_storage.clear();
                            multi_utf8.clear();
                            return;
                        }
                        tbl[lo] = 0x80000000U | (static_cast<uint32_t>(flen_bytes) << 24) | static_cast<uint32_t>(off);
                    }
                    else {
                        CFRelease(mut);
                        mut = nullptr;
                        pages.fill(nullptr);
                        page_storage.clear();
                        multi_utf8.clear();
                        return;
                    }
                }
            }
            CFRelease(mut);
            mut = nullptr;

            size_t idx = 0;
            for( uint32_t page = 0; page < 256; ++page ) {
                if( (page_mask[page >> 6] & (uint64_t{1} << (page & 63U))) != 0U )
                    pages[page] = page_storage[idx++].data();
            }
            valid = true;
        } catch( ... ) {
            if( mut != nullptr )
                CFRelease(mut);
            pages.fill(nullptr);
            page_storage.clear();
            multi_utf8.clear();
            valid = false;
        }
    }

    int CompareValidUtf8(const std::string_view _a, const std::string_view _b) const noexcept
    {
        const auto *pa = reinterpret_cast<const uint8_t *>(_a.data());
        const uint8_t *const ea = pa + _a.size();
        const auto *pb = reinterpret_cast<const uint8_t *>(_b.data());
        const uint8_t *const eb = pb + _b.size();

        uint8_t bufa[kMaxFoldBytes];
        uint8_t bufb[kMaxFoldBytes];
        size_t ia = 0;
        size_t la = 0;
        size_t ib = 0;
        size_t lb = 0;

        const auto refill = [&](const uint8_t *&_p,
                                const uint8_t *const _e,
                                uint8_t *_buf,
                                size_t &_idx,
                                size_t &_len) noexcept -> bool {
            if( _p >= _e )
                return false;
            const uint8_t b0 = *_p;
            if( b0 < 0x80U ) {
                _buf[0] = AsciiLowerFast(b0);
                _idx = 0;
                _len = 1;
                ++_p;
                return true;
            }
            const uint8_t *const prev = _p;
            const uint32_t cp = DecodeUtf8One(_p, _e);
            if( cp > 0xFFFFU || pages[cp >> 8] == nullptr ) {
                _len = static_cast<size_t>(_p - prev);
                std::memcpy(_buf, prev, _len);
                _idx = 0;
                return true;
            }
            const uint32_t entry = pages[cp >> 8][cp & 0xFFU];
            if( (entry & 0x80000000U) == 0U ) {
                if( entry == cp ) {
                    _len = static_cast<size_t>(_p - prev);
                    std::memcpy(_buf, prev, _len);
                }
                else if( entry < 0x80U ) {
                    _buf[0] = static_cast<uint8_t>(entry);
                    _len = 1;
                }
                else if( entry < 0x800U ) {
                    _buf[0] = static_cast<uint8_t>(0xC0U | (entry >> 6));
                    _buf[1] = static_cast<uint8_t>(0x80U | (entry & 0x3FU));
                    _len = 2;
                }
                else {
                    _buf[0] = static_cast<uint8_t>(0xE0U | (entry >> 12));
                    _buf[1] = static_cast<uint8_t>(0x80U | ((entry >> 6) & 0x3FU));
                    _buf[2] = static_cast<uint8_t>(0x80U | (entry & 0x3FU));
                    _len = 3;
                }
                _idx = 0;
                return true;
            }
            _len = (entry >> 24) & 0x7FU;
            const uint32_t off = entry & 0x00FFFFFFU;
            std::memcpy(_buf, multi_utf8.data() + off, _len);
            _idx = 0;
            return true;
        };

        while( true ) {
            if( ia == la && ib == lb ) {
                while( pa < ea && pb < eb && *pa == *pb ) {
                    if( *pa < 0x80U ) {
                        ++pa;
                        ++pb;
                        continue;
                    }
                    const uint8_t *qa = pa;
                    const uint8_t *qb = pb;
                    const uint32_t cpa = DecodeUtf8One(qa, ea);
                    const uint32_t cpb = DecodeUtf8One(qb, eb);
                    if( cpa == cpb ) {
                        pa = qa;
                        pb = qb;
                        continue;
                    }
                    break;
                }
            }
            if( ia == la && !refill(pa, ea, bufa, ia, la) )
                return (ib < lb || pb < eb) ? -1 : 0;
            if( ib == lb && !refill(pb, eb, bufb, ib, lb) )
                return 1;
            while( ia < la && ib < lb ) {
                if( bufa[ia] != bufb[ib] )
                    return bufa[ia] < bufb[ib] ? -1 : 1;
                ++ia;
                ++ib;
            }
        }
    }
};

inline int CompareSimpleCaseInsensitiveFrom8(const std::string_view _a, const std::string_view _b) noexcept
{
    const auto *const pa = reinterpret_cast<const uint8_t *>(_a.data());
    const auto *const pb = reinterpret_cast<const uint8_t *>(_b.data());
    const size_t na = _a.size();
    const size_t nb = _b.size();
    const size_t common = std::min(na, nb);
    for( size_t i = 8; i < common; ++i ) {
        const uint8_t ca = AsciiLowerFast(pa[i]);
        const uint8_t cb = AsciiLowerFast(pb[i]);
        if( ca != cb )
            return ca < cb ? -1 : 1;
    }
    return na < nb ? -1 : (na > nb ? 1 : 0);
}

std::optional<int> TryCompareUtf8CaseInsensitive(const std::string_view _lhs, const std::string_view _rhs) noexcept
{
    if( HasLeadingUtf8Bom(_lhs) || HasLeadingUtf8Bom(_rhs) )
        return std::nullopt;
    if( !IsValidNonNulUtf8(_lhs) || !IsValidNonNulUtf8(_rhs) )
        return std::nullopt;
    const auto &table = BmpCaseFoldTable::Instance();
    if( !table.valid )
        return std::nullopt;
    return table.CompareValidUtf8(_lhs, _rhs);
}

// Builds a CaseInsensitive NameSortEntry prefix key + full UTF-8 validation in a single pass.
// prefix_kind values:
//   0 = invalid UTF-8 / embedded NUL / leading BOM / unavailable fold table (fall back to CFStringCompare)
//   1 = valid UTF-8, folded len > 8, contains non-ASCII folding char (tie-break via BmpCaseFoldTable::CompareValidUtf8)
//   2 = valid UTF-8, folded len <= 8 (entire folded string encoded in prefix_key)
//   3 = valid UTF-8, folded len > 8, no non-ASCII folding chars (tie-break via CompareSimpleCaseInsensitiveFrom8)
uint32_t BuildCaseInsensitivePrefixKey(const std::string_view _s, uint64_t &_out_key) noexcept
{
    const auto *const p = reinterpret_cast<const uint8_t *>(_s.data());
    const size_t len = _s.size();
    const uint8_t *const end = p + len;

    uint64_t key = 0;
    size_t i = 0;
    const size_t pref_lim = std::min<size_t>(8, len);
    bool all_ascii_pref = true;
    for( ; i < pref_lim; ++i ) {
        const uint8_t c = p[i];
        if( c == 0U )
            return 0U;
        if( c >= 0x80U ) {
            all_ascii_pref = false;
            break;
        }
        key |= static_cast<uint64_t>(AsciiLowerFast(c)) << ((7U - i) * 8U);
    }
    if( all_ascii_pref ) {
        if( len <= 8 ) {
            _out_key = key;
            return 2U;
        }
        uint8_t or_hi = 0;
        bool has_nul = false;
        for( size_t j = 8; j < len; ++j ) {
            const uint8_t c = p[j];
            or_hi |= c;
            if( c == 0U )
                has_nul = true;
        }
        if( has_nul )
            return 0U;
        if( or_hi < 0x80U ) {
            _out_key = key;
            return 3U;
        }
        const auto &table = BmpCaseFoldTable::Instance();
        if( !table.valid )
            return 0U;
        bool simple_fold = true;
        const uint8_t *q = p + 8;
        while( q < end ) {
            const uint8_t b0 = *q;
            if( b0 < 0x80U ) {
                ++q;
                continue;
            }
            const uint32_t cp = DecodeUtf8One(q, end);
            if( cp == kInvalidCodePoint )
                return 0U;
            if( cp <= 0xFFFFU ) {
                if( const uint32_t *const tbl = table.pages[cp >> 8]; tbl != nullptr && tbl[cp & 0xFFU] != cp )
                    simple_fold = false;
            }
        }
        _out_key = key;
        return simple_fold ? 3U : 1U;
    }

    if( HasLeadingUtf8Bom(_s) )
        return 0U;
    const auto &table = BmpCaseFoldTable::Instance();
    if( !table.valid )
        return 0U;

    bool simple_fold = true;
    size_t out_len = i;
    const auto push_byte = [&](const uint8_t _b) noexcept {
        if( out_len < 8 ) {
            key |= static_cast<uint64_t>(_b) << ((7U - out_len) * 8U);
            ++out_len;
        }
        else {
            out_len = 9;
        }
    };
    const uint8_t *q = p + i;
    while( q < end ) {
        const uint8_t b0 = *q;
        if( b0 < 0x80U ) {
            if( b0 == 0U )
                return 0U;
            if( out_len <= 8 )
                push_byte(AsciiLowerFast(b0));
            ++q;
            continue;
        }
        const uint8_t *const prev = q;
        const uint32_t cp = DecodeUtf8One(q, end);
        if( cp == kInvalidCodePoint )
            return 0U;
        const uint32_t *const tbl = (cp <= 0xFFFFU) ? table.pages[cp >> 8] : nullptr;
        if( tbl == nullptr ) {
            if( out_len <= 8 ) {
                for( const uint8_t *r = prev; r < q; ++r )
                    push_byte(*r);
            }
            continue;
        }
        const uint32_t entry = tbl[cp & 0xFFU];
        if( entry == cp ) {
            if( out_len <= 8 ) {
                for( const uint8_t *r = prev; r < q; ++r )
                    push_byte(*r);
            }
            continue;
        }
        simple_fold = false;
        if( out_len <= 8 ) {
            if( (entry & 0x80000000U) == 0U ) {
                if( entry < 0x80U ) {
                    push_byte(static_cast<uint8_t>(entry));
                }
                else if( entry < 0x800U ) {
                    push_byte(static_cast<uint8_t>(0xC0U | (entry >> 6)));
                    push_byte(static_cast<uint8_t>(0x80U | (entry & 0x3FU)));
                }
                else {
                    push_byte(static_cast<uint8_t>(0xE0U | (entry >> 12)));
                    push_byte(static_cast<uint8_t>(0x80U | ((entry >> 6) & 0x3FU)));
                    push_byte(static_cast<uint8_t>(0x80U | (entry & 0x3FU)));
                }
            }
            else {
                const uint32_t flen = (entry >> 24) & 0x7FU;
                const uint32_t off = entry & 0x00FFFFFFU;
                for( uint32_t k = 0; k < flen; ++k )
                    push_byte(static_cast<uint8_t>(table.multi_utf8[off + k]));
            }
        }
    }
    _out_key = key;
    if( out_len <= 8 )
        return 2U;
    return simple_fold ? 3U : 1U;
}

template <SortMode::Collation Collation, bool HasDisplayNames>
inline int CompareNamesHoisted(const VFSListing &_listing, const unsigned _lhs, const unsigned _rhs) noexcept
{
    const std::string_view name1 = HasDisplayNames ? _listing.DisplayFilename(_lhs) : _listing.Filename(_lhs);
    const std::string_view name2 = HasDisplayNames ? _listing.DisplayFilename(_rhs) : _listing.Filename(_rhs);
    if constexpr( Collation == SortMode::Collation::CaseSensitive ) {
        if( const auto ascii_cmp = TryCompareAscii(name1, name2, true) )
            return *ascii_cmp;
        if( const auto utf8_cmp = TryCompareUtf8CaseSensitive(name1, name2) )
            return *utf8_cmp;
        return static_cast<int>(CFStringCompare(_listing.DisplayFilenameCF(_lhs), _listing.DisplayFilenameCF(_rhs), 0));
    }
    else if constexpr( Collation == SortMode::Collation::CaseInsensitive ) {
        if( const auto ascii_cmp = TryCompareAscii(name1, name2, false) )
            return *ascii_cmp;
        if( const auto utf8_cmp = TryCompareUtf8CaseInsensitive(name1, name2) )
            return *utf8_cmp;
        return static_cast<int>(CFStringCompare(
            _listing.DisplayFilenameCF(_lhs), _listing.DisplayFilenameCF(_rhs), kCFCompareCaseInsensitive));
    }
    else {
        if( const auto ascii_cmp = ListingComparatorBase::TryNaturalCompareAscii(name1, name2) )
            return *ascii_cmp;
        return ListingComparatorBase::NaturalCompare(_listing.DisplayFilenameCF(_lhs),
                                                     _listing.DisplayFilenameCF(_rhs));
    }
}

// 16-byte contiguous key for numeric sorts (size, mtime, btime, add_time, atime).
// `group` packs sep_dirs and missing/invalid ordering cleanly without restricting the 64-bit `key`.
struct NumericSortEntry {
    uint64_t key;
    uint32_t raw_idx;
    uint32_t group;
};
static_assert(sizeof(NumericSortEntry) == 16);

// 16-byte contiguous key for name sorts.
// `prefix_kind`:
//   0 = invalid / fallback to CFStringCompare / NaturalCompare
//   1 = valid 8-byte prefix, len > 8 (general tie-break, or Natural ASCII prefix)
//   2 = valid prefix encoding the entire string (len <= 8, CaseSensitive/CaseInsensitive only)
//   3 = valid 8-byte prefix, len > 8, simple byte-from-8 tie-break (CaseSensitive/CaseInsensitive only)
struct NameSortEntry {
    uint64_t prefix_key;
    uint32_t raw_idx;
    uint32_t prefix_kind;
};
static_assert(sizeof(NameSortEntry) == 16);

// 16-byte contiguous key for extension sorts.
// `meta`: bit 0 = group (0 comes before 1), bit 1 = ascii_key_valid, bit 2 = fits_in_8_bytes.
struct ExtSortEntry {
    uint64_t ext_key;
    uint32_t raw_idx;
    uint32_t meta;
};
static_assert(sizeof(ExtSortEntry) == 16);

// 16-byte contiguous key for raw C-filename byte sorts.
struct RawNameSortEntry {
    uint64_t prefix_key;
    uint32_t raw_idx;
    uint32_t fits_in_8;
};
static_assert(sizeof(RawNameSortEntry) == 16);

inline uint64_t EncodeTimeAsc(const time_t _t) noexcept
{
    return static_cast<uint64_t>(_t) ^ (uint64_t{1} << 63);
}

inline uint64_t EncodeTimeDesc(const time_t _t) noexcept
{
    return ~EncodeTimeAsc(_t);
}

template <typename It, typename Cmp>
void SortRange(It _first, It _last, const Cmp &_cmp, const bool _parallel)
{
    if( _parallel && static_cast<size_t>(_last - _first) >= kParallelSubrangeThreshold )
        pstld::sort(_first, _last, _cmp);
    else
        std::sort(_first, _last, _cmp);
}

template <typename KeyBuilder, typename TieBreak>
void SortByNumericKey(std::span<unsigned> _indices,
                      const KeyBuilder &_build_entry,
                      const TieBreak &_tie_break,
                      const bool _parallel)
{
    const size_t n = _indices.size();
    if( n < kSchwartzianThreshold ) {
        std::sort(_indices.begin(), _indices.end(), [&](const unsigned _a, const unsigned _b) {
            const NumericSortEntry ea = _build_entry(_a);
            const NumericSortEntry eb = _build_entry(_b);
            if( ea.group != eb.group )
                return ea.group < eb.group;
            if( ea.key != eb.key )
                return ea.key < eb.key;
            return _tie_break(_a, _b);
        });
        return;
    }

    std::vector<NumericSortEntry> entries(n);
    if( _parallel && n >= kParallelSubrangeThreshold ) {
        pstld::transform(_indices.begin(), _indices.end(), entries.begin(), _build_entry);
    }
    else {
        for( size_t i = 0; i != n; ++i )
            entries[i] = _build_entry(_indices[i]);
    }

    const auto entry_cmp = [&](const NumericSortEntry &_a, const NumericSortEntry &_b) {
        if( _a.group != _b.group )
            return _a.group < _b.group;
        if( _a.key != _b.key )
            return _a.key < _b.key;
        return _tie_break(_a.raw_idx, _b.raw_idx);
    };
    SortRange(entries.begin(), entries.end(), entry_cmp, _parallel);

    for( size_t i = 0; i != n; ++i )
        _indices[i] = entries[i].raw_idx;
}

template <SortMode::Collation Collation, bool HasDisplayNames, bool Reversed>
void SortSubrangeByName(std::span<unsigned> _indices, const VFSListing &_l, const bool _parallel)
{
    const size_t n = _indices.size();
    if( n <= 1 )
        return;

    const auto cmp_idx = [&](const unsigned _a, const unsigned _b) {
        const int r = CompareNamesHoisted<Collation, HasDisplayNames>(_l, _a, _b);
        return Reversed ? (r > 0) : (r < 0);
    };

    if( n < kSchwartzianThreshold ) {
        std::sort(_indices.begin(), _indices.end(), cmp_idx);
        return;
    }

    const auto build_entry = [&](const unsigned _raw) noexcept -> NameSortEntry {
        const std::string_view name = HasDisplayNames ? _l.DisplayFilename(_raw) : _l.Filename(_raw);
        if constexpr( Collation == SortMode::Collation::Natural ) {
            if( const auto key = ListingComparatorBase::TryBuildAsciiNaturalPrefixKey(name) )
                return NameSortEntry{.prefix_key = *key, .raw_idx = _raw, .prefix_kind = 1U};
            return NameSortEntry{.prefix_key = 0, .raw_idx = _raw, .prefix_kind = 0U};
        }
        else if constexpr( Collation == SortMode::Collation::CaseSensitive ) {
            uint64_t key = 0;
            const uint32_t kind = BuildCaseSensitivePrefixKey(name, key);
            return NameSortEntry{.prefix_key = key, .raw_idx = _raw, .prefix_kind = kind};
        }
        else {
            uint64_t key = 0;
            const uint32_t kind = BuildCaseInsensitivePrefixKey(name, key);
            return NameSortEntry{.prefix_key = key, .raw_idx = _raw, .prefix_kind = kind};
        }
    };

    std::vector<NameSortEntry> entries(n);
    if( _parallel && n >= kParallelSubrangeThreshold ) {
        pstld::transform(_indices.begin(), _indices.end(), entries.begin(), build_entry);
    }
    else {
        for( size_t i = 0; i != n; ++i )
            entries[i] = build_entry(_indices[i]);
    }

    const auto entry_cmp = [&](const NameSortEntry &_a, const NameSortEntry &_b) {
        if( (_a.prefix_kind != 0U) && (_b.prefix_kind != 0U) ) {
            if( _a.prefix_key != _b.prefix_key )
                return Reversed ? (_a.prefix_key > _b.prefix_key) : (_a.prefix_key < _b.prefix_key);
            if constexpr( Collation != SortMode::Collation::Natural ) {
                if( _a.prefix_kind == 2U && _b.prefix_kind == 2U )
                    return false; // Both entire strings fit in 8 key bytes and are equal.
                if( _a.prefix_kind == 2U )
                    return !Reversed; // _a is an exact 8-byte prefix of _b.
                if( _b.prefix_kind == 2U )
                    return Reversed; // _b is an exact 8-byte prefix of _a.
                const std::string_view na = HasDisplayNames ? _l.DisplayFilename(_a.raw_idx) : _l.Filename(_a.raw_idx);
                const std::string_view nb = HasDisplayNames ? _l.DisplayFilename(_b.raw_idx) : _l.Filename(_b.raw_idx);
                int r = 0;
                if constexpr( Collation == SortMode::Collation::CaseSensitive ) {
                    if( _a.prefix_kind == 3U && _b.prefix_kind == 3U )
                        r = CompareRawFrom8(na, nb);
                    else
                        r = CompareValidUtf8AsUtf16From(na, nb, 8);
                }
                else {
                    if( _a.prefix_kind == 3U && _b.prefix_kind == 3U )
                        r = CompareSimpleCaseInsensitiveFrom8(na, nb);
                    else
                        r = BmpCaseFoldTable::Instance().CompareValidUtf8(na, nb);
                }
                return Reversed ? (r > 0) : (r < 0);
            }
        }
        return cmp_idx(_a.raw_idx, _b.raw_idx);
    };
    SortRange(entries.begin(), entries.end(), entry_cmp, _parallel);

    for( size_t i = 0; i != n; ++i )
        _indices[i] = entries[i].raw_idx;
}

template <SortMode::Collation Collation, bool HasDisplayNames, bool Reversed>
void SortSubrangeByExt(std::span<unsigned> _indices,
                       const VFSListing &_l,
                       const bool _check_extensionless_dirs,
                       const bool _parallel)
{
    const size_t n = _indices.size();
    if( n <= 1 )
        return;

    constexpr bool ext_case_sensitive = (Collation == SortMode::Collation::CaseSensitive);
    const auto cmp_ext_cstr = [](const char *_a, const char *_b) noexcept -> int {
        if constexpr( ext_case_sensitive )
            return strcmp(_a, _b);
        else
            return CompareCStringCaseInsensitive(_a, _b);
    };
    const auto tie_break = [&](const unsigned _a, const unsigned _b) {
        const int r = CompareNamesHoisted<Collation, HasDisplayNames>(_l, _a, _b);
        return Reversed ? (r > 0) : (r < 0);
    };

    if( n < kSchwartzianThreshold ) {
        std::sort(_indices.begin(), _indices.end(), [&](const unsigned _1, const unsigned _2) {
            const bool h1 = _l.HasExtension(_1) && (!_check_extensionless_dirs || !_l.IsDir(_1));
            const bool h2 = _l.HasExtension(_2) && (!_check_extensionless_dirs || !_l.IsDir(_2));
            if( h1 && h2 ) {
                const int r = cmp_ext_cstr(_l.Extension(_1), _l.Extension(_2));
                if( r != 0 )
                    return Reversed ? (r > 0) : (r < 0);
                return tie_break(_1, _2);
            }
            if( h1 != h2 )
                return Reversed ? h1 : !h1;
            return tie_break(_1, _2);
        });
        return;
    }

    const auto build_entry = [&](const unsigned _raw) noexcept -> ExtSortEntry {
        const bool has_ext = _l.HasExtension(_raw) && (!_check_extensionless_dirs || !_l.IsDir(_raw));
        // Direct: no-extension comes first (group 0), has-extension second (group 1).
        // Reversed: has-extension comes first (group 0), no-extension second (group 1).
        const uint32_t group_bit = Reversed ? (has_ext ? 0U : 1U) : (has_ext ? 1U : 0U);
        if( !has_ext )
            return ExtSortEntry{.ext_key = 0, .raw_idx = _raw, .meta = group_bit};

        const char *const ext = _l.Extension(_raw);
        uint64_t key = 0;
        size_t i = 0;
        for( ; i < 8; ++i ) {
            const auto c = static_cast<unsigned char>(ext[i]);
            if( c == 0U )
                return ExtSortEntry{.ext_key = key, .raw_idx = _raw, .meta = group_bit | 2U | 4U};
            if( c >= 0x80U )
                return ExtSortEntry{.ext_key = 0, .raw_idx = _raw, .meta = group_bit};
            const unsigned char v = ext_case_sensitive ? c : AsciiLowerFast(c);
            key |= static_cast<uint64_t>(v) << ((7U - i) * 8U);
        }
        const bool fits = (ext[8] == '\0');
        return ExtSortEntry{.ext_key = key, .raw_idx = _raw, .meta = group_bit | 2U | (fits ? 4U : 0U)};
    };

    std::vector<ExtSortEntry> entries(n);
    if( _parallel && n >= kParallelSubrangeThreshold ) {
        pstld::transform(_indices.begin(), _indices.end(), entries.begin(), build_entry);
    }
    else {
        for( size_t i = 0; i != n; ++i )
            entries[i] = build_entry(_indices[i]);
    }

    const auto entry_cmp = [&](const ExtSortEntry &_a, const ExtSortEntry &_b) {
        const uint32_t ga = _a.meta & 1U;
        const uint32_t gb = _b.meta & 1U;
        if( ga != gb )
            return ga < gb;
        const bool has_ext = Reversed ? (ga == 0U) : (ga == 1U);
        if( !has_ext )
            return tie_break(_a.raw_idx, _b.raw_idx);
        if( (_a.meta & _b.meta & 2U) != 0U ) {
            if( _a.ext_key != _b.ext_key )
                return Reversed ? (_a.ext_key > _b.ext_key) : (_a.ext_key < _b.ext_key);
            if( (_a.meta & _b.meta & 4U) != 0U )
                return tie_break(_a.raw_idx, _b.raw_idx);
        }
        const int r = cmp_ext_cstr(_l.Extension(_a.raw_idx), _l.Extension(_b.raw_idx));
        if( r != 0 )
            return Reversed ? (r > 0) : (r < 0);
        return tie_break(_a.raw_idx, _b.raw_idx);
    };
    SortRange(entries.begin(), entries.end(), entry_cmp, _parallel);

    for( size_t i = 0; i != n; ++i )
        _indices[i] = entries[i].raw_idx;
}

void SortSubrangeByRawCName(std::span<unsigned> _indices, const VFSListing &_l, const bool _parallel)
{
    const size_t n = _indices.size();
    if( n <= 1 )
        return;

    if( n < kSchwartzianThreshold ) {
        std::sort(_indices.begin(), _indices.end(), [&](const unsigned _a, const unsigned _b) {
            return _l.Filename(_a) < _l.Filename(_b);
        });
        return;
    }

    const auto build_entry = [&](const unsigned _raw) noexcept -> RawNameSortEntry {
        const std::string_view name = _l.Filename(_raw);
        const size_t len = name.size();
        const char *const p = name.data();
        uint64_t key = 0;
        const size_t copy_len = std::min<size_t>(8, len);
        for( size_t i = 0; i != copy_len; ++i )
            key |= static_cast<uint64_t>(static_cast<unsigned char>(p[i])) << ((7U - i) * 8U);
        return RawNameSortEntry{.prefix_key = key, .raw_idx = _raw, .fits_in_8 = len <= 8 ? 1U : 0U};
    };

    std::vector<RawNameSortEntry> entries(n);
    if( _parallel && n >= kParallelSubrangeThreshold ) {
        pstld::transform(_indices.begin(), _indices.end(), entries.begin(), build_entry);
    }
    else {
        for( size_t i = 0; i != n; ++i )
            entries[i] = build_entry(_indices[i]);
    }

    const auto entry_cmp = [&](const RawNameSortEntry &_a, const RawNameSortEntry &_b) {
        if( _a.prefix_key != _b.prefix_key )
            return _a.prefix_key < _b.prefix_key;
        if( (_a.fits_in_8 & _b.fits_in_8) != 0U )
            return false;
        return _l.Filename(_a.raw_idx) < _l.Filename(_b.raw_idx);
    };
    SortRange(entries.begin(), entries.end(), entry_cmp, _parallel);

    for( size_t i = 0; i != n; ++i )
        _indices[i] = entries[i].raw_idx;
}

template <SortMode::Collation Collation, bool HasDisplayNames>
void SortWithCollationAndDisplay(std::span<unsigned> _indices,
                                 const VFSListing &_l,
                                 std::span<const ItemVolatileData> _vd,
                                 const SortMode _sort_mode,
                                 const bool _parallel)
{
    using M = SortMode::Mode;
    const bool sep_dirs = _sort_mode.sep_dirs;

    const auto tie_asc = [&](const unsigned _a, const unsigned _b) {
        return CompareNamesHoisted<Collation, HasDisplayNames>(_l, _a, _b) < 0;
    };
    const auto tie_desc = [&](const unsigned _a, const unsigned _b) {
        return CompareNamesHoisted<Collation, HasDisplayNames>(_l, _a, _b) > 0;
    };

    switch( _sort_mode.sort ) {
        case M::SortNoSort:
            return;

        case M::SortByName:
            if( sep_dirs ) {
                const auto mid =
                    std::partition(_indices.begin(), _indices.end(), [&](const unsigned _i) { return _l.IsDir(_i); });
                const size_t dir_count = static_cast<size_t>(mid - _indices.begin());
                SortSubrangeByName<Collation, HasDisplayNames, false>(_indices.subspan(0, dir_count), _l, _parallel);
                SortSubrangeByName<Collation, HasDisplayNames, false>(_indices.subspan(dir_count), _l, _parallel);
            }
            else {
                SortSubrangeByName<Collation, HasDisplayNames, false>(_indices, _l, _parallel);
            }
            return;

        case M::SortByNameRev:
            if( sep_dirs ) {
                const auto mid =
                    std::partition(_indices.begin(), _indices.end(), [&](const unsigned _i) { return _l.IsDir(_i); });
                const size_t dir_count = static_cast<size_t>(mid - _indices.begin());
                SortSubrangeByName<Collation, HasDisplayNames, true>(_indices.subspan(0, dir_count), _l, _parallel);
                SortSubrangeByName<Collation, HasDisplayNames, true>(_indices.subspan(dir_count), _l, _parallel);
            }
            else {
                SortSubrangeByName<Collation, HasDisplayNames, true>(_indices, _l, _parallel);
            }
            return;

        case M::SortByExt:
            if( sep_dirs ) {
                const auto mid =
                    std::partition(_indices.begin(), _indices.end(), [&](const unsigned _i) { return _l.IsDir(_i); });
                const size_t dir_count = static_cast<size_t>(mid - _indices.begin());
                if( _sort_mode.extensionless_dirs )
                    SortSubrangeByName<Collation, HasDisplayNames, false>(
                        _indices.subspan(0, dir_count), _l, _parallel);
                else
                    SortSubrangeByExt<Collation, HasDisplayNames, false>(
                        _indices.subspan(0, dir_count), _l, false, _parallel);
                SortSubrangeByExt<Collation, HasDisplayNames, false>(_indices.subspan(dir_count), _l, false, _parallel);
            }
            else {
                SortSubrangeByExt<Collation, HasDisplayNames, false>(
                    _indices, _l, _sort_mode.extensionless_dirs, _parallel);
            }
            return;

        case M::SortByExtRev:
            if( sep_dirs ) {
                const auto mid =
                    std::partition(_indices.begin(), _indices.end(), [&](const unsigned _i) { return _l.IsDir(_i); });
                const size_t dir_count = static_cast<size_t>(mid - _indices.begin());
                if( _sort_mode.extensionless_dirs )
                    SortSubrangeByName<Collation, HasDisplayNames, true>(_indices.subspan(0, dir_count), _l, _parallel);
                else
                    SortSubrangeByExt<Collation, HasDisplayNames, true>(
                        _indices.subspan(0, dir_count), _l, false, _parallel);
                SortSubrangeByExt<Collation, HasDisplayNames, true>(_indices.subspan(dir_count), _l, false, _parallel);
            }
            else {
                SortSubrangeByExt<Collation, HasDisplayNames, true>(
                    _indices, _l, _sort_mode.extensionless_dirs, _parallel);
            }
            return;

        case M::SortBySize: {
            constexpr uint64_t invalid_size = ItemVolatileData::invalid_size;
            SortByNumericKey(
                _indices,
                [&](const unsigned _i) noexcept -> NumericSortEntry {
                    const uint64_t s = _vd[_i].size;
                    const bool is_invalid = (s == invalid_size);
                    const uint32_t dir_group = (sep_dirs && !_l.IsDir(_i)) ? 2U : 0U;
                    // Direct SortBySize: invalid_size comes first, then descending valid size.
                    return NumericSortEntry{
                        .key = is_invalid ? 0ULL : ~s, .raw_idx = _i, .group = dir_group | (is_invalid ? 0U : 1U)};
                },
                tie_asc,
                _parallel);
            return;
        }

        case M::SortBySizeRev: {
            constexpr uint64_t invalid_size = ItemVolatileData::invalid_size;
            SortByNumericKey(
                _indices,
                [&](const unsigned _i) noexcept -> NumericSortEntry {
                    const uint64_t s = _vd[_i].size;
                    const bool is_invalid = (s == invalid_size);
                    const uint32_t dir_group = (sep_dirs && !_l.IsDir(_i)) ? 2U : 0U;
                    // Reversed SortBySizeRev: ascending valid size comes first, then invalid_size.
                    return NumericSortEntry{
                        .key = is_invalid ? 0ULL : s, .raw_idx = _i, .group = dir_group | (is_invalid ? 1U : 0U)};
                },
                tie_desc,
                _parallel);
            return;
        }

        case M::SortByModTime:
            SortByNumericKey(
                _indices,
                [&](const unsigned _i) noexcept -> NumericSortEntry {
                    return NumericSortEntry{.key = EncodeTimeDesc(_l.MTime(_i)),
                                            .raw_idx = _i,
                                            .group = (sep_dirs && !_l.IsDir(_i)) ? 1U : 0U};
                },
                tie_asc,
                _parallel);
            return;

        case M::SortByModTimeRev:
            SortByNumericKey(
                _indices,
                [&](const unsigned _i) noexcept -> NumericSortEntry {
                    return NumericSortEntry{.key = EncodeTimeAsc(_l.MTime(_i)),
                                            .raw_idx = _i,
                                            .group = (sep_dirs && !_l.IsDir(_i)) ? 1U : 0U};
                },
                tie_desc,
                _parallel);
            return;

        case M::SortByBirthTime:
            SortByNumericKey(
                _indices,
                [&](const unsigned _i) noexcept -> NumericSortEntry {
                    return NumericSortEntry{.key = EncodeTimeDesc(_l.BTime(_i)),
                                            .raw_idx = _i,
                                            .group = (sep_dirs && !_l.IsDir(_i)) ? 1U : 0U};
                },
                tie_asc,
                _parallel);
            return;

        case M::SortByBirthTimeRev:
            SortByNumericKey(
                _indices,
                [&](const unsigned _i) noexcept -> NumericSortEntry {
                    return NumericSortEntry{.key = EncodeTimeAsc(_l.BTime(_i)),
                                            .raw_idx = _i,
                                            .group = (sep_dirs && !_l.IsDir(_i)) ? 1U : 0U};
                },
                tie_desc,
                _parallel);
            return;

        case M::SortByAddTime:
            SortByNumericKey(
                _indices,
                [&](const unsigned _i) noexcept -> NumericSortEntry {
                    const bool h = _l.HasAddTime(_i);
                    const uint32_t dir_group = (sep_dirs && !_l.IsDir(_i)) ? 2U : 0U;
                    // Direct SortByAddTime: entries with AddTime come first (descending), then without.
                    return NumericSortEntry{.key = h ? EncodeTimeDesc(_l.AddTime(_i)) : 0ULL,
                                            .raw_idx = _i,
                                            .group = dir_group | (h ? 0U : 1U)};
                },
                tie_asc,
                _parallel);
            return;

        case M::SortByAddTimeRev:
            SortByNumericKey(
                _indices,
                [&](const unsigned _i) noexcept -> NumericSortEntry {
                    const bool h = _l.HasAddTime(_i);
                    const uint32_t dir_group = (sep_dirs && !_l.IsDir(_i)) ? 2U : 0U;
                    // Reversed SortByAddTimeRev: entries without AddTime come first, then with AddTime (ascending).
                    return NumericSortEntry{.key = h ? EncodeTimeAsc(_l.AddTime(_i)) : 0ULL,
                                            .raw_idx = _i,
                                            .group = dir_group | (h ? 1U : 0U)};
                },
                tie_desc,
                _parallel);
            return;

        case M::SortByAccessTime:
            SortByNumericKey(
                _indices,
                [&](const unsigned _i) noexcept -> NumericSortEntry {
                    return NumericSortEntry{.key = EncodeTimeDesc(_l.ATime(_i)),
                                            .raw_idx = _i,
                                            .group = (sep_dirs && !_l.IsDir(_i)) ? 1U : 0U};
                },
                tie_asc,
                _parallel);
            return;

        case M::SortByAccessTimeRev:
            SortByNumericKey(
                _indices,
                [&](const unsigned _i) noexcept -> NumericSortEntry {
                    return NumericSortEntry{.key = EncodeTimeAsc(_l.ATime(_i)),
                                            .raw_idx = _i,
                                            .group = (sep_dirs && !_l.IsDir(_i)) ? 1U : 0U};
                },
                tie_desc,
                _parallel);
            return;

        case M::SortByRawCName:
            if( sep_dirs ) {
                const auto mid =
                    std::partition(_indices.begin(), _indices.end(), [&](const unsigned _i) { return _l.IsDir(_i); });
                const size_t dir_count = static_cast<size_t>(mid - _indices.begin());
                SortSubrangeByRawCName(_indices.subspan(0, dir_count), _l, _parallel);
                SortSubrangeByRawCName(_indices.subspan(dir_count), _l, _parallel);
            }
            else {
                SortSubrangeByRawCName(_indices, _l, _parallel);
            }
            return;
    }
}

template <bool HasDisplayNames>
void DispatchByCollation(std::span<unsigned> _indices,
                         const VFSListing &_l,
                         std::span<const ItemVolatileData> _vd,
                         const SortMode _sort_mode,
                         const bool _parallel)
{
    switch( _sort_mode.collation ) {
        case SortMode::Collation::CaseSensitive:
            SortWithCollationAndDisplay<SortMode::Collation::CaseSensitive, HasDisplayNames>(
                _indices, _l, _vd, _sort_mode, _parallel);
            return;
        case SortMode::Collation::CaseInsensitive:
            SortWithCollationAndDisplay<SortMode::Collation::CaseInsensitive, HasDisplayNames>(
                _indices, _l, _vd, _sort_mode, _parallel);
            return;
        case SortMode::Collation::Natural:
            SortWithCollationAndDisplay<SortMode::Collation::Natural, HasDisplayNames>(
                _indices, _l, _vd, _sort_mode, _parallel);
            return;
    }
}

} // namespace comparator_detail
} // namespace

ListingComparatorBase::ListingComparatorBase(const VFSListing &_items,
                                             std::span<const ItemVolatileData> _vd,
                                             SortMode _sort_mode)
    : l{_items}, vd{_vd}, sort_mode{_sort_mode}, has_display_filenames{_items.HasAnyDisplayFilenames()}
{
    assert(_vd.size() == _items.Count());
}

int ListingComparatorBase::Compare(CFStringRef _1st, CFStringRef _2nd) const noexcept
{
    switch( sort_mode.collation ) {
        case SortMode::Collation::Natural:
            return NaturalCompare(_1st, _2nd);
        case SortMode::Collation::CaseInsensitive:
            return static_cast<int>(CFStringCompare(_1st, _2nd, kCFCompareCaseInsensitive));
        case SortMode::Collation::CaseSensitive:
            return static_cast<int>(CFStringCompare(_1st, _2nd, 0));
    }
}

int ListingComparatorBase::Compare(const char *_1st, const char *_2nd) const noexcept
{
    switch( sort_mode.collation ) {
        case SortMode::Collation::Natural:
            [[fallthrough]];
        case SortMode::Collation::CaseInsensitive:
            return comparator_detail::CompareCStringCaseInsensitive(_1st, _2nd);
        case SortMode::Collation::CaseSensitive:
            return strcmp(_1st, _2nd);
    }
}

void SortListingEntries(std::span<unsigned> _indices,
                        const VFSListing &_items,
                        std::span<const ItemVolatileData> _vd,
                        SortMode _sort_mode,
                        bool _parallel)
{
    assert(_vd.size() == _items.Count());
    if( _indices.size() <= 1 || _sort_mode.sort == SortMode::SortNoSort )
        return;

    if( _items.HasAnyDisplayFilenames() )
        comparator_detail::DispatchByCollation<true>(_indices, _items, _vd, _sort_mode, _parallel);
    else
        comparator_detail::DispatchByCollation<false>(_indices, _items, _vd, _sort_mode, _parallel);
}

void SortListingEntriesByRawName(std::span<unsigned> _indices, const VFSListing &_items, bool _parallel)
{
    comparator_detail::SortSubrangeByRawCName(_indices, _items, _parallel);
}

IndirectListingComparator::IndirectListingComparator(const VFSListing &_items,
                                                     std::span<const ItemVolatileData> _vd,
                                                     SortMode sort_mode)
    : ListingComparatorBase(_items, _vd, sort_mode)
{
}

bool IndirectListingComparator::operator()(unsigned _1, unsigned _2) const
{
    // TODO: using if's and switches is pretty stupid in such function.
    // TODO: Refactor it employ less pointless branching
    using _ = SortMode::Mode;

    if( sort_mode.sep_dirs ) {
        if( l.IsDir(_1) && !l.IsDir(_2) )
            return true;
        if( !l.IsDir(_1) && l.IsDir(_2) )
            return false;
    }

    switch( sort_mode.sort ) {
        case _::SortNoSort:
            assert(0); // meaningless call
            return false;
        case _::SortByName:
            return IsLessByName(_1, _2);
        case _::SortByNameRev:
            return IsLessByNameReversed(_1, _2);
        case _::SortByExt:
            return IsLessByExension(_1, _2);
        case _::SortByExtRev:
            return IsLessByExensionReversed(_1, _2);
        case _::SortByModTime:
            return IsLessByModificationTime(_1, _2);
        case _::SortByModTimeRev:
            return IsLessByModificationTimeReversed(_1, _2);
        case _::SortByBirthTime:
            return IsLessByBirthTime(_1, _2);
        case _::SortByBirthTimeRev:
            return IsLessByBirthTimeReversed(_1, _2);
        case _::SortByAddTime:
            return IsLessByAddedTime(_1, _2);
        case _::SortByAddTimeRev:
            return IsLessByAddedTimeReversed(_1, _2);
        case _::SortByAccessTime:
            return IsLessByAccessTime(_1, _2);
        case _::SortByAccessTimeRev:
            return IsLessByAccessTimeReversed(_1, _2);
        case _::SortBySize:
            return IsLessBySize(_1, _2);
        case _::SortBySizeRev:
            return IsLessBySizeReversed(_1, _2);
        case _::SortByRawCName:
            return IsLessByFilesystemRepresentation(_1, _2);
    };
}

bool IndirectListingComparator::IsLessByFilesystemRepresentation(unsigned _1, unsigned _2) const
{
    return l.Filename(_1) < l.Filename(_2);
}

bool IndirectListingComparator::IsLessBySizeReversed(unsigned _1, unsigned _2) const
{
    constexpr auto invalid_size = ItemVolatileData::invalid_size;
    const auto s1 = vd[_1].size;
    const auto s2 = vd[_2].size;
    if( s1 != invalid_size && s2 != invalid_size )
        if( s1 != s2 )
            return s1 < s2;
    if( s1 != invalid_size && s2 == invalid_size )
        return true;
    if( s1 == invalid_size && s2 != invalid_size )
        return false;
    return CompareNames(_1, _2) > 0; // fallback case
}

bool IndirectListingComparator::IsLessBySize(unsigned _1, unsigned _2) const
{
    constexpr auto invalid_size = ItemVolatileData::invalid_size;
    const auto s1 = vd[_1].size;
    const auto s2 = vd[_2].size;
    if( s1 != invalid_size && s2 != invalid_size )
        if( s1 != s2 )
            return s1 > s2;
    if( s1 != invalid_size && s2 == invalid_size )
        return false;
    if( s1 == invalid_size && s2 != invalid_size )
        return true;
    return CompareNames(_1, _2) < 0; // fallback case
}

bool IndirectListingComparator::IsLessByAddedTimeReversed(unsigned _1, unsigned _2) const
{
    const auto h1 = l.HasAddTime(_1);
    const auto h2 = l.HasAddTime(_2);
    if( h1 && h2 ) {
        const auto v1 = l.AddTime(_1);
        const auto v2 = l.AddTime(_2);
        if( v1 != v2 )
            return v1 < v2;
    }
    if( h1 && !h2 )
        return false;
    if( h2 && !h1 )
        return true;
    return CompareNames(_1, _2) > 0; // fallback case
}

bool IndirectListingComparator::IsLessByAddedTime(unsigned _1, unsigned _2) const
{
    const auto h1 = l.HasAddTime(_1);
    const auto h2 = l.HasAddTime(_2);
    if( h1 && h2 ) {
        const auto v1 = l.AddTime(_1);
        const auto v2 = l.AddTime(_2);
        if( v1 != v2 )
            return v1 > v2;
    }
    if( h1 && !h2 )
        return true;
    if( h2 && !h1 )
        return false;
    return CompareNames(_1, _2) < 0; // fallback case
}

bool IndirectListingComparator::IsLessByAccessTime(unsigned _1, unsigned _2) const
{
    const auto v1 = l.ATime(_1);
    const auto v2 = l.ATime(_2);
    if( v1 != v2 )
        return v1 > v2;
    return CompareNames(_1, _2) < 0;
}

bool IndirectListingComparator::IsLessByAccessTimeReversed(unsigned _1, unsigned _2) const
{
    const auto v1 = l.ATime(_1);
    const auto v2 = l.ATime(_2);
    if( v1 != v2 )
        return v1 < v2;
    return CompareNames(_1, _2) > 0;
}

bool IndirectListingComparator::IsLessByBirthTimeReversed(unsigned _1, unsigned _2) const
{
    const auto v1 = l.BTime(_1);
    const auto v2 = l.BTime(_2);
    if( v1 != v2 )
        return v1 < v2;
    return CompareNames(_1, _2) > 0;
}

bool IndirectListingComparator::IsLessByBirthTime(unsigned _1, unsigned _2) const
{
    const auto v1 = l.BTime(_1);
    const auto v2 = l.BTime(_2);
    if( v1 != v2 )
        return v1 > v2;
    return CompareNames(_1, _2) < 0;
}

bool IndirectListingComparator::IsLessByModificationTimeReversed(unsigned _1, unsigned _2) const
{
    const auto v1 = l.MTime(_1);
    const auto v2 = l.MTime(_2);
    if( v1 != v2 )
        return v1 < v2;
    return CompareNames(_1, _2) > 0;
}

bool IndirectListingComparator::IsLessByModificationTime(unsigned _1, unsigned _2) const
{
    const auto v1 = l.MTime(_1);
    const auto v2 = l.MTime(_2);
    if( v1 != v2 )
        return v1 > v2;
    return CompareNames(_1, _2) < 0;
}

bool IndirectListingComparator::IsLessByExensionReversed(unsigned _1, unsigned _2) const
{
    const auto first_has_extension = l.HasExtension(_1) && (!sort_mode.extensionless_dirs || !l.IsDir(_1));
    const auto second_has_extension = l.HasExtension(_2) && (!sort_mode.extensionless_dirs || !l.IsDir(_2));
    if( first_has_extension && second_has_extension ) {
        const auto r = Compare(l.Extension(_1), l.Extension(_2));
        if( r < 0 )
            return false;
        if( r > 0 )
            return true;
        return CompareNames(_1, _2) > 0;
    }
    if( first_has_extension && !second_has_extension )
        return true;
    if( !first_has_extension && second_has_extension )
        return false;
    return CompareNames(_1, _2) > 0;
}

bool IndirectListingComparator::IsLessByExension(unsigned _1, unsigned _2) const
{
    const auto first_has_extension = l.HasExtension(_1) && (!sort_mode.extensionless_dirs || !l.IsDir(_1));
    const auto second_has_extension = l.HasExtension(_2) && (!sort_mode.extensionless_dirs || !l.IsDir(_2));
    if( first_has_extension && second_has_extension ) {
        const auto r = Compare(l.Extension(_1), l.Extension(_2));
        if( r < 0 )
            return true;
        if( r > 0 )
            return false;
        return CompareNames(_1, _2) < 0;
    }
    if( first_has_extension && !second_has_extension )
        return false;
    if( !first_has_extension && second_has_extension )
        return true;
    return CompareNames(_1, _2) < 0;
}

bool IndirectListingComparator::IsLessByName(unsigned _1, unsigned _2) const
{
    return CompareNames(_1, _2) < 0;
}

bool IndirectListingComparator::IsLessByNameReversed(unsigned _1, unsigned _2) const
{
    return CompareNames(_1, _2) > 0;
}

int IndirectListingComparator::CompareNames(unsigned _1, unsigned _2) const
{
    // Fast path: single-pass ASCII and direct UTF-8 comparisons avoid materialising CFStrings on
    // big listings. Invalid UTF-8, leading BOM, embedded NUL, and Natural non-ASCII fall back to CFString.
    const std::string_view name1 = has_display_filenames ? l.DisplayFilename(_1) : l.Filename(_1);
    const std::string_view name2 = has_display_filenames ? l.DisplayFilename(_2) : l.Filename(_2);
    if( sort_mode.collation == SortMode::Collation::CaseSensitive ) {
        if( const auto ascii_cmp = comparator_detail::TryCompareAscii(name1, name2, true) )
            return *ascii_cmp;
        if( const auto utf8_cmp = comparator_detail::TryCompareUtf8CaseSensitive(name1, name2) )
            return *utf8_cmp;
    }
    else if( sort_mode.collation == SortMode::Collation::CaseInsensitive ) {
        if( const auto ascii_cmp = comparator_detail::TryCompareAscii(name1, name2, false) )
            return *ascii_cmp;
        if( const auto utf8_cmp = comparator_detail::TryCompareUtf8CaseInsensitive(name1, name2) )
            return *utf8_cmp;
    }
    else if( const auto ascii_cmp = TryNaturalCompareAscii(name1, name2) ) {
        return *ascii_cmp;
    }
    return Compare(l.DisplayFilenameCF(_1), l.DisplayFilenameCF(_2));
}

ExternalListingComparator::ExternalListingComparator(const VFSListing &_items,
                                                     std::span<const ItemVolatileData> _vd,
                                                     SortMode sort_mode)
    : ListingComparatorBase(_items, _vd, sort_mode)
{
}

bool ExternalListingComparator::operator()(unsigned _1, const ExternalEntryKey &_val2) const
{
    using _ = SortMode::Mode;
    const auto invalid_size = ItemVolatileData::invalid_size;

    if( sort_mode.sep_dirs ) {
        if( l.IsDir(_1) && !_val2.is_dir )
            return true;
        if( !l.IsDir(_1) && _val2.is_dir )
            return false;
    }

    const auto by_name = [&] { return Compare(l.DisplayFilenameCF(_1), _val2.display_name.get()); };

    switch( sort_mode.sort ) {
        case _::SortByName:
            return by_name() < 0;
        case _::SortByNameRev:
            return by_name() > 0;
        case _::SortByExt: {
            const bool first_has_extension = l.HasExtension(_1) && (!sort_mode.extensionless_dirs || !l.IsDir(_1));
            const bool second_has_extension =
                !_val2.extension.empty() && (!sort_mode.extensionless_dirs || !_val2.is_dir);
            if( first_has_extension && second_has_extension ) {
                const int r = Compare(l.Extension(_1), _val2.extension.c_str());
                if( r < 0 )
                    return true;
                if( r > 0 )
                    return false;
                return by_name() < 0;
            }
            if( first_has_extension && !second_has_extension )
                return false;
            if( !first_has_extension && second_has_extension )
                return true;
            return by_name() < 0; // fallback case
        }
        case _::SortByExtRev: {
            const bool first_has_extension = l.HasExtension(_1) && (!sort_mode.extensionless_dirs || !l.IsDir(_1));
            const bool second_has_extension =
                !_val2.extension.empty() && (!sort_mode.extensionless_dirs || !_val2.is_dir);
            if( first_has_extension && second_has_extension ) {
                const int r = Compare(l.Extension(_1), _val2.extension.c_str());
                if( r < 0 )
                    return false;
                if( r > 0 )
                    return true;
                return by_name() > 0;
            }
            if( first_has_extension && !second_has_extension )
                return true;
            if( !first_has_extension && second_has_extension )
                return false;
            return by_name() > 0; // fallback case
        }
        case _::SortByModTime: {
            if( l.MTime(_1) != _val2.mtime )
                return l.MTime(_1) > _val2.mtime;
            return by_name() < 0;
        }
        case _::SortByModTimeRev: {
            if( l.MTime(_1) != _val2.mtime )
                return l.MTime(_1) < _val2.mtime;
            return by_name() > 0;
        }
        case _::SortByBirthTime: {
            if( l.BTime(_1) != _val2.btime )
                return l.BTime(_1) > _val2.btime;
            return by_name() < 0;
        }
        case _::SortByBirthTimeRev: {
            if( l.BTime(_1) != _val2.btime )
                return l.BTime(_1) < _val2.btime;
            return by_name() > 0;
        }
        case _::SortByAddTime: {
            const auto h1 = l.HasAddTime(_1);
            const auto h2 = _val2.add_time >= 0;
            if( h1 && h2 )
                if( l.AddTime(_1) != _val2.add_time )
                    return l.AddTime(_1) > _val2.add_time;
            if( h1 && !h2 )
                return true;
            if( h2 && !h1 )
                return false;
            return by_name() < 0; // fallback case
        }
        case _::SortByAddTimeRev: {
            const auto h1 = l.HasAddTime(_1);
            const auto h2 = _val2.add_time >= 0;
            if( h1 && h2 )
                if( l.AddTime(_1) != _val2.add_time )
                    return l.AddTime(_1) < _val2.add_time;
            if( h1 && !h2 )
                return false;
            if( h2 && !h1 )
                return true;
            return by_name() > 0; // fallback case
        }
        case _::SortByAccessTime: {
            if( l.ATime(_1) != _val2.atime )
                return l.ATime(_1) > _val2.atime;
            return by_name() < 0;
        }
        case _::SortByAccessTimeRev: {
            if( l.ATime(_1) != _val2.atime )
                return l.ATime(_1) < _val2.atime;
            return by_name() > 0;
        }
        case _::SortBySize: {
            const auto s1 = vd[_1].size;
            if( s1 != invalid_size && _val2.size != invalid_size )
                if( s1 != _val2.size )
                    return s1 > _val2.size;
            if( s1 != invalid_size && _val2.size == invalid_size )
                return false;
            if( s1 == invalid_size && _val2.size != invalid_size )
                return true;
            return by_name() < 0; // fallback case
        }
        case _::SortBySizeRev: {
            const auto s1 = vd[_1].size;
            if( s1 != invalid_size && _val2.size != invalid_size )
                if( s1 != _val2.size )
                    return s1 < _val2.size;
            if( s1 != invalid_size && _val2.size == invalid_size )
                return true;
            if( s1 == invalid_size && _val2.size != invalid_size )
                return false;
            return by_name() > 0; // fallback case
        }
        case _::SortByRawCName:
            return l.Filename(_1) < _val2.name;
            break;
        case _::SortNoSort:
            assert(0); // meaningless sort call
            break;
        default:;
    };

    return false;
}

} // namespace nc::panel::data
