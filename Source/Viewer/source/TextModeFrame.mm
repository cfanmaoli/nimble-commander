// Copyright (C) 2019-2023 Michael Kazakov. Subject to GNU General Public License version 3.
#include "TextModeFrame.h"
#include <cmath>
#include <algorithm>

namespace nc::viewer {

std::pair<int, int> TextModeFrame::WordRangeForPosition(CGPoint _position) const
{
    if( m_WorkingSet->Length() <= 0 )
        return {0, 0};
    const int base_index = std::clamp(CharIndexForPosition(_position), 0, m_WorkingSet->Length() - 1);

    // this is not an ideal implementation since here we do search in the entire buffer.
    // that's basically a O(N) linear search, which sucks.
    // consider doing this split once during frame preparation and than using that
    // array of indices via binary serach - i.e. can get O(log2N) instead.
    __block int sel_start = 0, sel_end = 0;
    const auto block =
        ^([[maybe_unused]] NSString *word, NSRange word_range, [[maybe_unused]] NSRange enclosing_range, BOOL *stop) {
          if( NSLocationInRange(base_index, word_range) ) {
              sel_start = static_cast<int>(word_range.location);
              sel_end = static_cast<int>(word_range.location + word_range.length);
              *stop = YES;
          }
          else if( static_cast<int>(word_range.location) > base_index )
              *stop = YES;
        };

    const auto string = (__bridge NSString *)m_WorkingSet->String();
    const int length = m_WorkingSet->Length();
    constexpr int kMaxWordScanRadius = 1024;
    int scan_start = std::max(0, base_index - kMaxWordScanRadius);
    int scan_end = std::min(length, base_index + kMaxWordScanRadius);
    const char16_t *const chars = m_WorkingSet->Characters();
    for( int i = base_index; i > scan_start; --i ) {
        const char16_t ch = chars[i - 1];
        if( ch == u'\n' || ch == u'\r' ) {
            scan_start = i;
            break;
        }
    }
    for( int i = base_index; i < scan_end; ++i ) {
        const char16_t ch = chars[i];
        if( ch == u'\n' || ch == u'\r' ) {
            scan_end = i;
            break;
        }
    }
    // Keep UTF-16 surrogate pairs intact at the clamped scan window edges.
    if( scan_start > 0 && chars[scan_start] >= 0xDC00 && chars[scan_start] <= 0xDFFF &&
        chars[scan_start - 1] >= 0xD800 && chars[scan_start - 1] <= 0xDBFF ) {
        --scan_start;
    }
    if( scan_end > scan_start && scan_end < length && chars[scan_end - 1] >= 0xD800 && chars[scan_end - 1] <= 0xDBFF &&
        chars[scan_end] >= 0xDC00 && chars[scan_end] <= 0xDFFF ) {
        ++scan_end;
    }

    const auto options = NSStringEnumerationByWords | NSStringEnumerationSubstringNotRequired;
    [string enumerateSubstringsInRange:NSMakeRange(static_cast<NSUInteger>(scan_start),
                                                   static_cast<NSUInteger>(std::max(0, scan_end - scan_start)))
                               options:options
                            usingBlock:block];

    if( sel_start == sel_end ) { // selects a single character
        sel_start = base_index;
        sel_end = base_index + 1;
    }
    return {sel_start, sel_end};
}

} // namespace nc::viewer
