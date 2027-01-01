// Copyright (C) 2019-2025 Michael Kazakov. Subject to GNU General Public License version 3.
#include "TextProcessing.h"
#include "TextModeIndexedTextLine.h"

#include <Base/algo.h>
#include <Base/dispatch_cpp.h>
#include <Utility/CharInfo.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <limits>
#include <stdexcept>

#if defined(__ARM_NEON) || defined(__aarch64__)
#include <arm_neon.h>
#endif

namespace nc::viewer {

namespace {

inline bool NeedsControlCleaning(const char16_t *const _characters, const int _index, const int _length) noexcept
{
    const char16_t c = _characters[_index];
    if( c >= 0x0080 || (c >= 0x0020 && c != 0x007F) )
        return false;
    if( c == 0x0009 || c == 0x000A )
        return false;
    if( c == 0x000D )
        return (_index + 1 < _length) && (_characters[_index + 1] == 0x000A);
    return true;
}

} // namespace

int FindFirstControlSymbolToClean(const char16_t *const _characters, const int _characters_length) noexcept
{
    if( _characters == nullptr || _characters_length <= 0 )
        return -1;

    int i = 0;
#if defined(__ARM_NEON) || defined(__aarch64__)
    const uint16x8_t v_lo = vdupq_n_u16(0x0020);
    const uint16x8_t v_del = vdupq_n_u16(0x007F);
    while( i + 8 <= _characters_length ) {
        const uint16x8_t v = vld1q_u16(reinterpret_cast<const uint16_t *>(_characters + i));
        const uint16x8_t suspect = vorrq_u16(vcltq_u16(v, v_lo), vceqq_u16(v, v_del));
        if( vmaxvq_u16(suspect) == 0 ) {
            i += 8;
            continue;
        }
        const int end = i + 8;
        for( ; i < end; ++i ) {
            if( NeedsControlCleaning(_characters, i, _characters_length) )
                return i;
        }
    }
#endif

    for( ; i < _characters_length; ++i ) {
        if( NeedsControlCleaning(_characters, i, _characters_length) )
            return i;
    }
    return -1;
}

void CleanUnicodeControlSymbols(char16_t *const _characters, const int _characters_length, const char16_t _replacement)
{
    if( _characters == nullptr || _characters_length < 0 )
        throw std::invalid_argument("CleanUnicodeControlSymbols: invalid input");

    int i = 0;
#if defined(__ARM_NEON) || defined(__aarch64__)
    const uint16x8_t v_lo = vdupq_n_u16(0x0020);
    const uint16x8_t v_del = vdupq_n_u16(0x007F);
    while( i + 8 <= _characters_length ) {
        const uint16x8_t v = vld1q_u16(reinterpret_cast<const uint16_t *>(_characters + i));
        const uint16x8_t suspect = vorrq_u16(vcltq_u16(v, v_lo), vceqq_u16(v, v_del));
        if( vmaxvq_u16(suspect) == 0 ) {
            i += 8;
            continue;
        }
        const int end = i + 8;
        for( ; i < end; ++i ) {
            if( NeedsControlCleaning(_characters, i, _characters_length) )
                _characters[i] = _replacement;
        }
    }
#endif

    for( ; i < _characters_length; ++i ) {
        if( NeedsControlCleaning(_characters, i, _characters_length) )
            _characters[i] = _replacement;
    }
}

CTParagraphStyleRef CreateParagraphStyleWithRegularTabs(double _tab_width)
{
    const auto tab_width = _tab_width;
    const auto tab_stops = CFArrayCreate(nullptr, nullptr, 0, nullptr);
    const auto release_tab_stops = at_scope_end([&] { CFRelease(tab_stops); });
    CTParagraphStyleSetting settings[2];
    settings[0].spec = kCTParagraphStyleSpecifierDefaultTabInterval;
    settings[0].valueSize = sizeof(tab_width);
    settings[0].value = &tab_width;
    settings[1].spec = kCTParagraphStyleSpecifierTabStops;
    settings[1].valueSize = sizeof(CFArrayRef);
    settings[1].value = static_cast<const void *>(&tab_stops);
    return CTParagraphStyleCreate(settings, 2);
}

SplitLinesResult SplitStringIntoLinesWithWidest(const char16_t *_characters,
                                                int _characters_number,
                                                double _wrapping_width,
                                                double _monospace_width,
                                                double _tab_width)
{
    constexpr double wrapping_epsilon = 0.2;
    const auto is_hardbreak = [](char16_t c) noexcept -> bool { return c == 0xA || c == 0xD; };

    SplitLinesResult result;
    if( _characters_number <= 0 )
        return result;

    // Reserve heuristically to avoid repeated reallocations on typical ~64-byte lines.
    result.lines.reserve(static_cast<size_t>(std::max(16, _characters_number / 48)));

    struct Candidate {
        int est_cols = -1;
        int index = -1;
    };
    std::array<Candidate, 8> top{};
    auto record_line_cols = [&](int _line_idx, int _cols) noexcept {
        if( _cols > top.back().est_cols ) {
            top.back() = {.est_cols = _cols, .index = _line_idx};
            for( size_t k = top.size() - 1; k > 0 && top[k].est_cols > top[k - 1].est_cols; --k )
                std::swap(top[k], top[k - 1]);
        }
    };

    int tab_spaces = 0;
    bool integer_tabs = false;
    if( _monospace_width > 0. && _tab_width > 0. ) {
        const double ratio = _tab_width / _monospace_width;
        if( std::isfinite(ratio) && ratio >= 0.5 && ratio <= 1024.5 ) {
            const long rounded = std::lround(ratio);
            if( rounded >= 1 && rounded <= 1024 &&
                std::abs(_tab_width - static_cast<double>(rounded) * _monospace_width) <= 1e-6 * _monospace_width ) {
                tab_spaces = static_cast<int>(rounded);
                integer_tabs = true;
            }
        }
    }

    const double limit_w = _wrapping_width + wrapping_epsilon;
    if( integer_tabs && (!std::isfinite(limit_w) || limit_w < 0. ||
                         limit_w / _monospace_width >= static_cast<double>(std::numeric_limits<int>::max() - 2048)) ) {
        integer_tabs = false;
    }

    if( integer_tabs ) {
        int max_cols = static_cast<int>(std::floor(limit_w / _monospace_width));
        while( static_cast<double>(max_cols + 1) * _monospace_width <= limit_w )
            ++max_cols;
        while( max_cols > 0 && static_cast<double>(max_cols) * _monospace_width > limit_w )
            --max_cols;

        int start = 0;
        while( start < _characters_number ) {
            int count = 0;
            int cols = 0;

            for( int i = start; i < _characters_number; ++i ) {
                const char16_t c = _characters[i];
                if( c >= 0x20 && c < 0x80 ) {
                    if( count > 0 && cols + 1 > max_cols )
                        break;
                    cols += 1;
                    ++count;
                    continue;
                }
                if( is_hardbreak(c) ) {
                    ++count;
                    break;
                }
                if( c == 0x09 ) {
                    const int probe_cols = cols + (tab_spaces - (cols % tab_spaces));
                    if( count > 0 && probe_cols > max_cols )
                        break;
                    cols = probe_cols;
                    ++count;
                    continue;
                }
                if( c < 0x20 ) {
                    if( count > 0 && cols + 1 > max_cols )
                        break;
                    cols += 1;
                    ++count;
                    continue;
                }
                if( utility::CharInfo::IsUnicodeCombiningCharacter(c) ) {
                    ++count;
                    continue;
                }
                const int cw = (utility::CharInfo::WCWidthMin1(c) == 1) ? 1 : 2;
                if( count > 0 && cols + cw > max_cols )
                    break;
                cols += cw;
                ++count;
            }

            if( count == 0 )
                count = 1; // Defensive guarantee of forward progress on extreme narrow widths.

            const int line_idx = static_cast<int>(result.lines.size());
            result.lines.emplace_back(start, count);
            record_line_cols(line_idx, cols);
            start += count;
        }
    }
    else {
        const int est_tab_spaces = (_monospace_width > 0. && _tab_width > 0.)
                                       ? std::max(1, static_cast<int>(std::lround(_tab_width / _monospace_width)))
                                       : 4;
        int start = 0;
        while( start < _characters_number ) {
            int count = 0;
            int est_cols = 0;
            double width = 0.;

            for( int i = start; i < _characters_number; ++i ) {
                const char16_t c = _characters[i];
                if( c >= 0x20 && c < 0x80 ) {
                    const double probe_width = width + _monospace_width;
                    if( count > 0 && probe_width > limit_w )
                        break;
                    width = probe_width;
                    est_cols += 1;
                    ++count;
                    continue;
                }
                if( is_hardbreak(c) ) {
                    ++count;
                    break;
                }
                if( c == 0x09 ) {
                    const double probe_width = width + _tab_width - std::fmod(width, _tab_width);
                    if( count > 0 && probe_width > limit_w )
                        break;
                    width = probe_width;
                    est_cols += est_tab_spaces - (est_cols % est_tab_spaces);
                    ++count;
                    continue;
                }
                if( c < 0x20 ) {
                    const double probe_width = width + _monospace_width;
                    if( count > 0 && probe_width > limit_w )
                        break;
                    width = probe_width;
                    est_cols += 1;
                    ++count;
                    continue;
                }
                if( utility::CharInfo::IsUnicodeCombiningCharacter(c) ) {
                    ++count;
                    continue;
                }
                const int cw = (utility::CharInfo::WCWidthMin1(c) == 1) ? 1 : 2;
                const double probe_width = width + (static_cast<double>(cw) * _monospace_width);
                if( count > 0 && probe_width > limit_w )
                    break;
                width = probe_width;
                est_cols += cw;
                ++count;
            }

            if( count == 0 )
                count = 1;

            const int line_idx = static_cast<int>(result.lines.size());
            result.lines.emplace_back(start, count);
            record_line_cols(line_idx, est_cols);
            start += count;
        }
    }

    for( size_t k = 0; k < top.size(); ++k )
        result.widest_line_indices[k] = top[k].index;
    return result;
}

std::vector<std::pair<int, int>> SplitStringIntoLines(const char16_t *_characters,
                                                      int _characters_number,
                                                      double _wrapping_width,
                                                      double _monospace_width,
                                                      double _tab_width)
{
    return SplitStringIntoLinesWithWidest(
               _characters, _characters_number, _wrapping_width, _monospace_width, _tab_width)
        .lines;
}

std::vector<TextModeIndexedTextLine> SplitAttributedStringsIntoLines(const CFAttributedStringRef _attributed_string,
                                                                     const double _wrapping_width,
                                                                     const double _monospace_width,
                                                                     const double _tab_width,
                                                                     const int *const _unichars_to_byte_indices)
{
    assert(_wrapping_width > 0.);
    assert(_monospace_width > 0.);
    assert(_tab_width > 0.);

    const auto cf_string = CFAttributedStringGetString(_attributed_string);
    assert(cf_string != nullptr);

    const auto raw_chars_length = static_cast<int>(CFStringGetLength(cf_string));
    if( raw_chars_length == 0 )
        return {};

    // Create a typesetter using the attributed string.
    const auto typesetter = CTTypesetterCreateWithAttributedString(_attributed_string);
    const auto release_typesetter = at_scope_end([&] { CFRelease(typesetter); });

    const auto raw_chars = reinterpret_cast<const char16_t *>(CFStringGetCharactersPtr(cf_string));
    if( raw_chars == nullptr )
        throw std::invalid_argument("SplitIntoLines: can't get raw characters pointer");

    const auto starts_and_lengths =
        SplitStringIntoLines(raw_chars, raw_chars_length, _wrapping_width, _monospace_width, _tab_width);

    // build our CTLines in multiple threads since it can be time-consuming
    std::vector<nc::viewer::TextModeIndexedTextLine> lines(starts_and_lengths.size());
    const auto block = [&](size_t n) {
        const auto &position = starts_and_lengths[n];
        const auto unichar_range = CFRangeMake(position.first, position.second);
        const auto line = CTTypesetterCreateLine(typesetter, unichar_range);
        lines[n] = TextModeIndexedTextLine{position.first,
                                           position.second,
                                           _unichars_to_byte_indices[position.first],
                                           _unichars_to_byte_indices[position.first + position.second] -
                                               _unichars_to_byte_indices[position.first],
                                           line};
    };
    dispatch_apply(lines.size(), dispatch_get_global_queue(0, 0), block);

    return lines;
}

} // namespace nc::viewer
