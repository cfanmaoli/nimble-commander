// Copyright (C) 2017-2024 Michael Kazakov. Subject to GNU General Public License version 3.
#include "PanelDataEntriesComparator.h"
#include <CoreServices/CoreServices.h>
#include <Panel/Log.h>
#include <algorithm>
#include <array>
#include <memory_resource>
#include <vector>

namespace nc::panel::data {

namespace {

struct AsciiNaturalTable {
    std::array<uint8_t, 128> primary{};
    std::array<uint8_t, 128> tertiary{};
    uint8_t digit_primary = 0;
    int shorter_zero_run_cmp = -1;
    bool valid = false;
};

AsciiNaturalTable BuildAsciiNaturalTable() noexcept
{
    AsciiNaturalTable t;
    @autoreleasepool {
        const auto nat_cmp = [](NSString *_a, NSString *_b) noexcept -> int {
            return ListingComparatorBase::NaturalCompare((__bridge CFStringRef)_a, (__bridge CFStringRef)_b);
        };

        // Guard against locales where ASCII letters/punctuation have context-sensitive contractions
        // or ignorable weights (e.g. Turkish dotted-I, Danish "aa", Czech "ch", shifted punctuation).
        if( nat_cmp(@"Ia", @"iz") >= 0 || nat_cmp(@"ia", @"Iz") >= 0 )
            return t;
        if( nat_cmp(@"a-b", @"ab") >= 0 || nat_cmp(@"a b", @"ab") >= 0 || nat_cmp(@"a'b", @"ab") >= 0 )
            return t;
        if( nat_cmp(@"aa", @"az") >= 0 || nat_cmp(@"ae", @"az") >= 0 || nat_cmp(@"ch", @"cz") >= 0 ||
            nat_cmp(@"ll", @"lz") >= 0 || nat_cmp(@"dz", @"dzz") >= 0 || nat_cmp(@"oe", @"oz") >= 0 ||
            nat_cmp(@"ss", @"sz") >= 0 )
            return t;

        const int zero_cmp = nat_cmp(@"0", @"00");
        if( zero_cmp == 0 || nat_cmp(@"a1b", @"a01b") != zero_cmp )
            return t;
        t.shorter_zero_run_cmp = zero_cmp < 0 ? -1 : 1;

        std::vector<uint8_t> chars;
        chars.reserve(0x7E - 0x20 + 1);
        for( int c = 0x20; c <= 0x7E; ++c )
            chars.push_back(static_cast<uint8_t>(c));

        const auto single_char_ns = [](uint8_t _c) -> NSString * {
            const char buf[2] = {static_cast<char>(_c), '\0'};
            return [NSString stringWithUTF8String:buf];
        };

        std::ranges::sort(chars,
                          [&](uint8_t _a, uint8_t _b) { return nat_cmp(single_char_ns(_a), single_char_ns(_b)) < 0; });

        int first_digit_pos = -1;
        int last_digit_pos = -1;
        for( int idx = 0; idx < static_cast<int>(chars.size()); ++idx ) {
            if( chars[idx] >= '0' && chars[idx] <= '9' ) {
                if( first_digit_pos == -1 )
                    first_digit_pos = idx;
                last_digit_pos = idx;
            }
        }
        if( first_digit_pos < 0 || last_digit_pos - first_digit_pos != 9 )
            return t;

        const auto same_primary = [&](uint8_t _a, uint8_t _b) noexcept {
            if( _a == _b )
                return true;
            NSString *const a_low = [NSString stringWithFormat:@"%ca", static_cast<char>(_a)];
            NSString *const b_high = [NSString stringWithFormat:@"%cz", static_cast<char>(_b)];
            NSString *const b_low = [NSString stringWithFormat:@"%ca", static_cast<char>(_b)];
            NSString *const a_high = [NSString stringWithFormat:@"%cz", static_cast<char>(_a)];
            return nat_cmp(a_low, b_high) < 0 && nat_cmp(b_low, a_high) < 0;
        };

        uint8_t prim = 1;
        uint8_t tert = 0;
        for( size_t i = 0; i < chars.size(); ++i ) {
            const uint8_t c = chars[i];
            if( c >= '0' && c <= '9' ) {
                if( t.digit_primary == 0 ) {
                    if( i > 0 )
                        ++prim;
                    t.digit_primary = prim;
                }
                t.primary[c] = t.digit_primary;
                t.tertiary[c] = static_cast<uint8_t>(c - '0');
                continue;
            }
            if( i > 0 ) {
                const uint8_t prev = chars[i - 1];
                if( (prev >= '0' && prev <= '9') || !same_primary(prev, c) ) {
                    ++prim;
                    tert = 0;
                }
                else {
                    ++tert;
                }
            }
            t.primary[c] = prim;
            t.tertiary[c] = tert;
        }

        // Verify leading-zero and case differences sit at the same tie-break level in position order.
        const int case_cmp = nat_cmp(@"a", @"A");
        if( case_cmp == 0 || nat_cmp(@"0A", @"00a") != t.shorter_zero_run_cmp || nat_cmp(@"A0", @"a00") != -case_cmp )
            return t;

        t.valid = true;
    }
    return t;
}

} // namespace

// See for details:
// https://stackoverflow.com/questions/78960444/why-could-nsstring-localizedstandardcompare-produce-different-results
static bool isLocalizedStandardCompareSane() noexcept
{
    const NSComparisonResult cmp1 = [@"A 2" localizedStandardCompare:@"a 10"];
    const NSComparisonResult cmp2 = [@"A 2" localizedStandardCompare:@"a 10"];
    const bool sane = cmp1 == NSOrderedAscending && cmp2 == NSOrderedAscending;
    Log::Info("Detecting localizedStandardCompare sanity: {} ({}, {})",
              sane ? "sane" : "insane",
              static_cast<int>(cmp1),
              static_cast<int>(cmp2));
    return sane;
}

int ListingComparatorBase::NaturalCompare(CFStringRef _1st, CFStringRef _2nd) noexcept
{
    assert(_1st != nullptr);
    assert(_2nd != nullptr);
    static const bool is_localizedStandardCompare_sane = isLocalizedStandardCompareSane();
    if( is_localizedStandardCompare_sane ) {
        // Use the recommended way, i.e. the blackbox 'localizedStandardCompare'.
        NSString *const lhs = (__bridge NSString *)(_1st);
        NSString *const rhs = (__bridge NSString *)(_2nd);
        const NSComparisonResult cmp = [lhs localizedStandardCompare:rhs];
        return static_cast<int>(cmp);
    }
    else {
        // Backup strategy if 'localizedStandardCompare' went south: use the Carbon-based collation:
        // https://developer.apple.com/library/archive/qa/qa1159/_index.html
        std::array<char, 4096> mem_buffer;
        std::pmr::monotonic_buffer_resource mem_resource(mem_buffer.data(), mem_buffer.size());

        std::pmr::vector<unsigned short> lhs_buf(&mem_resource);
        const long lhs_len = CFStringGetLength(_1st);
        const unsigned short *lhs_chars = CFStringGetCharactersPtr(_1st);
        if( lhs_chars == nullptr ) {
            lhs_buf.resize(lhs_len);
            CFStringGetCharacters(_1st, CFRangeMake(0, lhs_len), lhs_buf.data());
            lhs_chars = lhs_buf.data();
        }

        std::pmr::vector<unsigned short> rhs_buf(&mem_resource);
        const long rhs_len = CFStringGetLength(_2nd);
        const unsigned short *rhs_chars = CFStringGetCharactersPtr(_2nd);
        if( rhs_chars == nullptr ) {
            rhs_buf.resize(rhs_len);
            CFStringGetCharacters(_2nd, CFRangeMake(0, rhs_len), rhs_buf.data());
            rhs_chars = rhs_buf.data();
        }

        int result = 0;
        const UCCollateOptions options = kUCCollateComposeInsensitiveMask | kUCCollateWidthInsensitiveMask |
                                         kUCCollateCaseInsensitiveMask | kUCCollateDigitsOverrideMask |
                                         kUCCollateDigitsAsNumberMask | kUCCollatePunctuationSignificantMask;
        UCCompareTextDefault(options, lhs_chars, lhs_len, rhs_chars, rhs_len, nullptr, &result);
        return std::clamp(result, -1, 1);
    }
}

std::optional<int> ListingComparatorBase::TryNaturalCompareAscii(const std::string_view _1st,
                                                                 const std::string_view _2nd) noexcept
{
    static const AsciiNaturalTable table = BuildAsciiNaturalTable();
    if( !table.valid )
        return std::nullopt;
    for( const char ch : _1st ) {
        const auto c = static_cast<unsigned char>(ch);
        if( c < 0x20 || c > 0x7E )
            return std::nullopt;
    }
    for( const char ch : _2nd ) {
        const auto c = static_cast<unsigned char>(ch);
        if( c < 0x20 || c > 0x7E )
            return std::nullopt;
    }

    size_t ia = 0;
    size_t ib = 0;
    int tertiary_diff = 0;
    while( ia < _1st.size() && ib < _2nd.size() ) {
        const auto ca = static_cast<uint8_t>(_1st[ia]);
        const auto cb = static_cast<uint8_t>(_2nd[ib]);
        const bool da = (ca >= '0' && ca <= '9');
        const bool db = (cb >= '0' && cb <= '9');
        if( da && db ) {
            const size_t sa = ia;
            const size_t sb = ib;
            while( ia < _1st.size() && _1st[ia] == '0' )
                ++ia;
            const size_t nza = ia;
            while( ia < _1st.size() && _1st[ia] >= '0' && _1st[ia] <= '9' )
                ++ia;

            while( ib < _2nd.size() && _2nd[ib] == '0' )
                ++ib;
            const size_t nzb = ib;
            while( ib < _2nd.size() && _2nd[ib] >= '0' && _2nd[ib] <= '9' )
                ++ib;

            const size_t tot_a = ia - sa;
            const size_t tot_b = ib - sb;
            if( tot_a > 18 || tot_b > 18 )
                return std::nullopt;

            const size_t lena = ia - nza;
            const size_t lenb = ib - nzb;
            if( lena != lenb )
                return lena < lenb ? -1 : 1;
            if( const int cmp = _1st.substr(nza, lena).compare(_2nd.substr(nzb, lenb)); cmp != 0 )
                return cmp < 0 ? -1 : 1;
            if( tertiary_diff == 0 && tot_a != tot_b )
                tertiary_diff = tot_a < tot_b ? table.shorter_zero_run_cmp : -table.shorter_zero_run_cmp;
            continue;
        }
        const uint8_t pa = table.primary[ca];
        const uint8_t pb = table.primary[cb];
        if( pa != pb )
            return pa < pb ? -1 : 1;
        if( tertiary_diff == 0 && table.tertiary[ca] != table.tertiary[cb] )
            tertiary_diff = table.tertiary[ca] < table.tertiary[cb] ? -1 : 1;
        ++ia;
        ++ib;
    }
    if( ia != _1st.size() || ib != _2nd.size() )
        return (_1st.size() - ia) < (_2nd.size() - ib) ? -1 : 1;
    return tertiary_diff;
}

} // namespace nc::panel::data
