// Copyright (C) 2023-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once

#include <CoreText/CoreText.h>
#include <Base/CFPtr.h>
#include <ankerl/unordered_dense.h>
#include <array>
#include <span>
#include <string>

namespace nc::term {

// NB! these classes are currently thread-agnostic and shouldn't be used concurrently

class CTCache
{
public:
    explicit CTCache(base::CFPtr<CTFontRef> _font);

    // Returns a base font for this cache, no refcnt change is made
    [[nodiscard]] CTFontRef GetBaseFont() const noexcept;

    // Size of the base font
    [[nodiscard]] double Size() const noexcept;

    // Glyph height of the base font
    [[nodiscard]] double Height() const noexcept;

    // Glyph width of the base font, rounded
    [[nodiscard]] double Width() const noexcept;

    // Ascent of the base font
    [[nodiscard]] double Ascent() const noexcept;

    // Descent of the base font
    [[nodiscard]] double Descent() const noexcept;

    // Leading of the base font
    [[nodiscard]] double Leading() const noexcept;

    // Draw a single character with semantics following CTLineDraw.
    // Use CGContextSetTextPosition to set up a start position.
    void DrawCharacter(char32_t _code, CGContextRef _ctx);

    // Draws a batch of single-codepoint characters with semantics following CTLineDraw.
    // Sets coordinates automatically, _positions are relative to (0, 0).
    void DrawCharacters(const char32_t *_codes, const CGPoint *_positions, size_t _count, CGContextRef _ctx);

    // Draws a multi-codepoint grapheme cluster at _position.
    void DrawGrapheme(std::span<const uint32_t> _codepoints, CGPoint _position, CGContextRef _ctx);

private:
    enum class Kind : uint8_t {
        Single = 0,  // A simple single glyph, stored in m_Singles
        Complex = 1, // A complex CTLine, stored in m_Complexes
        Empty = 2,   // Nothing to draw
    };

    struct Single {
        uint16_t glyph;
        uint16_t font;
    };

    struct DisplayChar {
        Kind kind;
        uint32_t index;
    };

    void InitBasicLatinChars();

    DisplayChar Internalize(CTLineRef _line);

    DisplayChar GetChar(char32_t _code) noexcept;
    DisplayChar GetGrapheme(std::span<const uint32_t> _codepoints);

    CTLineRef Build(char32_t _code);
    CTLineRef BuildGrapheme(std::span<const uint32_t> _codepoints);
    CTLineRef BuildFromCFString(CFStringRef _str);

    uint16_t FindOrInsert(CTFontRef _font);

    std::array<DisplayChar, 128> m_BasicLatinChars;                        // [0..127], contiguous
    ankerl::unordered_dense::map<char32_t, DisplayChar> m_OtherChars;      // [128..inf], sparse
    ankerl::unordered_dense::map<std::u32string, DisplayChar> m_Graphemes; // multi-codepoint clusters

    std::vector<base::CFPtr<CTFontRef>> m_Fonts; // 0 - the base font
    std::vector<Single> m_Singles;
    std::vector<base::CFPtr<CTLineRef>> m_Complexes;
    double m_GeomSize;
    double m_GeomWidth;
    double m_GeomHeight;
    double m_GeomAscent;
    double m_GeomDescent;
    double m_GeomLeading;
};

class CTCacheRegistry
{
public:
    CTCacheRegistry() = default;

    // Either returns an existing cache which was made for this font or creates a new one, memorizes and returns that.
    // The registry doesn't extend the lifetime of the caches - if all the users of a particular cache release their
    // references, it will be removed.
    std::shared_ptr<CTCache> CacheForFont(base::CFPtr<CTFontRef> _font);

private:
    std::vector<std::weak_ptr<CTCache>> m_Caches;
};

} // namespace nc::term
