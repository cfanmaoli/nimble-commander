// Copyright (C) 2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#pragma once

#include <string>
#include <string_view>
#include <vector>

#ifdef __OBJC__
#import <Foundation/Foundation.h>
#endif

namespace nc::utility {

// Returns true for CJK ideographs and Kana characters that CFStringTransform can transliterate to Latin.
[[nodiscard]] constexpr bool IsIdeograph(char16_t _c) noexcept
{
    return (_c >= 0x3040 && _c <= 0x30FF) || // hiragana, katakana
           (_c >= 0x3400 && _c <= 0x4DBF) || // CJK unified ideographs extension A
           (_c >= 0x4E00 && _c <= 0x9FFF) || // CJK unified ideographs
           (_c >= 0xF900 && _c <= 0xFAFF) || // CJK compatibility ideographs
           (_c >= 0xFF66 && _c <= 0xFF9F);   // halfwidth katakana
}

// Returns true if _text is non-empty and consists solely of ASCII letters ('a'..'z', 'A'..'Z').
[[nodiscard]] bool IsAsciiLetters(std::string_view _text) noexcept;

// Returns true if a folded UTF-16 query consists only of ASCII characters (<= 0x7F) and contains
// at least one lowercase ASCII letter ('a'..'z').
[[nodiscard]] bool IsPinyinQuery(std::u16string_view _folded) noexcept;

// Builds a folded UTF-16 string where ideograph runs are replaced by their lowercase Pinyin initials
// while non-ideograph characters (digits, spaces, separators, ASCII letters) are preserved in place.
// Returns an empty string when _folded contains no transliterable ideographs.
[[nodiscard]] std::u16string PinyinInitialsPreservingNonIdeographs(std::u16string_view _folded);

#ifdef __OBJC__

struct PinyinInitials {
    std::string text;
    // For every character of 'text', the UTF-16 index in the source NSString it originated from.
    std::vector<unsigned> sources;
};

// Returns true if _text is non-empty and consists solely of ASCII letters ('a'..'z', 'A'..'Z').
[[nodiscard]] bool IsAsciiLetters(NSString *_text) noexcept;

// Returns cached compact lowercase ASCII initials for _text (ideograph initials + inline ASCII letters,
// omitting spaces/punctuation/digits) along with source UTF-16 offsets. Returns empty if _text has no ideographs.
[[nodiscard]] const PinyinInitials &PinyinInitialsWithSources(NSString *_text) noexcept;

// Convenience wrapper returning only the compact initials string (empty if _text has no ideographs).
[[nodiscard]] std::string PinyinInitialsForText(NSString *_text) noexcept;

#endif

} // namespace nc::utility
