// Copyright (C) 2026 Nimble Commander-Fork contributors. Subject to GNU General Public License version 3.
#pragma once

#include <Base/CFPtr.h>
#include <Utility/FontExtras.h>
#include <CoreGraphics/CoreGraphics.h>
#include <CoreText/CoreText.h>

#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <string_view>
#include <vector>

namespace nc::viewer {

struct MonospaceGlyphBatch {
    std::vector<CGGlyph> glyphs;
    std::vector<CGPoint> positions;

    void clear() noexcept
    {
        glyphs.clear();
        positions.clear();
    }

    void reserve(size_t _capacity)
    {
        glyphs.reserve(_capacity);
        positions.reserve(_capacity);
    }

    void truncate(size_t _size) noexcept
    {
        glyphs.resize(_size);
        positions.resize(_size);
    }

    [[nodiscard]] bool empty() const noexcept { return glyphs.empty(); }
    [[nodiscard]] size_t size() const noexcept { return glyphs.size(); }

    void push(CGGlyph _glyph, CGFloat _x, CGFloat _y)
    {
        glyphs.push_back(_glyph);
        positions.push_back(CGPointMake(_x, _y));
    }

    void flush(CGContextRef _ctx, CTFontRef _font, CGColorRef _color, const CGAffineTransform &_transform) const
    {
        if( glyphs.empty() || _ctx == nullptr || _font == nullptr || _color == nullptr )
            return;
        CGContextSetTextMatrix(_ctx, _transform);
        CGContextSetFillColorWithColor(_ctx, _color);
        CTFontDrawGlyphs(_font, glyphs.data(), positions.data(), glyphs.size(), _ctx);
    }
};

struct MonospaceGlyphAtlas {
    static constexpr char16_t kFirstASCII = 0x0020;
    static constexpr char16_t kLastASCII = 0x007E;
    static constexpr size_t kASCIICount = 95; // Printable ASCII [0x20..0x7E] inclusive

    base::CFPtr<CTFontRef> font;
    double mono_width = 0.0;

    // True when ALL 95 printable ASCII characters have non-zero uniform monospace glyphs,
    // the font has an identity matrix, and CoreText CTLine shaping produces exact 1:1
    // unligated, unkerned glyph placement at i * mono_width.
    bool valid = false;

    // True when all 16 uppercase hex digits ('0'..'9', 'A'..'F') have non-zero uniform
    // monospace glyphs and the font carries an identity matrix.
    bool hex_fast_path = false;
    std::array<CGGlyph, 16> hex_glyphs{};

    // Optional middle dot (U+00B7) glyph for HexModeView non-printable placeholders.
    bool dot_fast_path = false;
    CGGlyph dot_glyph = 0;

    std::array<CGGlyph, kASCIICount> ascii_glyphs{};
    std::array<bool, kASCIICount> ascii_monospace{};

    [[nodiscard]] bool IsASCIIFast(char16_t _ch) const noexcept
    {
        if( _ch < kFirstASCII || _ch > kLastASCII )
            return false;
        return ascii_monospace[static_cast<size_t>(_ch - kFirstASCII)];
    }

    [[nodiscard]] CGGlyph GlyphForASCII(char16_t _ch) const noexcept
    {
        return ascii_glyphs[static_cast<size_t>(_ch - kFirstASCII)];
    }

    static MonospaceGlyphAtlas Build(CTFontRef _font, const nc::utility::FontGeometryInfo &_fi)
    {
        MonospaceGlyphAtlas atlas;
        atlas.mono_width = _fi.PreciseMonospaceWidth();
        if( _font == nullptr || !std::isfinite(atlas.mono_width) || atlas.mono_width <= 0.0 )
            return atlas;

        atlas.font = base::CFPtr<CTFontRef>{_font};

        // CTFontDrawGlyphs replaces the CGContext text matrix if the font carries a non-identity matrix;
        // fall back to CTLineDraw in that rare case.
        if( !CGAffineTransformIsIdentity(CTFontGetMatrix(_font)) )
            return atlas;

        constexpr double kAdvanceTolerance = 0.05;
        constexpr double kStrictAdvanceTolerance = 1e-3;

        std::array<UniChar, kASCIICount> ascii_chars{};
        for( size_t i = 0; i < kASCIICount; ++i )
            ascii_chars[i] = static_cast<UniChar>(kFirstASCII + i);
        CTFontGetGlyphsForCharacters(_font, ascii_chars.data(), atlas.ascii_glyphs.data(), kASCIICount);

        std::array<CGSize, kASCIICount> ascii_advances{};
        CTFontGetAdvancesForGlyphs(
            _font, kCTFontOrientationHorizontal, atlas.ascii_glyphs.data(), ascii_advances.data(), kASCIICount);

        bool all_ascii_strict = true;
        for( size_t i = 0; i < kASCIICount; ++i ) {
            const bool has_glyph = atlas.ascii_glyphs[i] != 0;
            const double dw = std::abs(ascii_advances[i].width - atlas.mono_width);
            const double dh = std::abs(ascii_advances[i].height);
            atlas.ascii_monospace[i] = has_glyph && (dw <= kAdvanceTolerance) && (dh <= kAdvanceTolerance);
            if( !has_glyph || dw > kStrictAdvanceTolerance || dh > kStrictAdvanceTolerance )
                all_ascii_strict = false;
        }

        bool all_hex = true;
        for( size_t i = 0; i < 16; ++i ) {
            const char16_t ch = (i < 10) ? static_cast<char16_t>('0' + i) : static_cast<char16_t>('A' + (i - 10));
            const size_t idx = static_cast<size_t>(ch - kFirstASCII);
            atlas.hex_glyphs[i] = atlas.ascii_glyphs[idx];
            if( !atlas.ascii_monospace[idx] )
                all_hex = false;
        }
        atlas.hex_fast_path = all_hex;

        const UniChar dot_ch = 0x00B7;
        if( CTFontGetGlyphsForCharacters(_font, &dot_ch, &atlas.dot_glyph, 1) && atlas.dot_glyph != 0 ) {
            CGSize dot_adv{};
            CTFontGetAdvancesForGlyphs(_font, kCTFontOrientationHorizontal, &atlas.dot_glyph, &dot_adv, 1);
            atlas.dot_fast_path = (std::abs(dot_adv.width - atlas.mono_width) <= kAdvanceTolerance) &&
                                  (std::abs(dot_adv.height) <= kAdvanceTolerance);
        }

        if( all_ascii_strict )
            atlas.valid = VerifyUnshapedASCIIParity(_font, atlas.mono_width, atlas.ascii_glyphs);

        return atlas;
    }

private:
    // Verifies that CoreText CTLine shaping does not apply typographic/programming ligatures,
    // contextual alternates, kerning, or fallback font substitution across ASCII pairs.
    static bool VerifyUnshapedASCIIParity(CTFontRef _font,
                                          double _mono_width,
                                          const std::array<CGGlyph, kASCIICount> &_ascii_glyphs) noexcept
    {
        static constexpr std::string_view kProbe =
            "fi fl ff ffi ffl -> => <- <= >= != == === !== :: /* */ // && || << >> <> ++ -- ?? .. ... AV To Wa Yo";
        const CFIndex probe_len = static_cast<CFIndex>(kProbe.size());

        const auto cf_str = base::CFPtr<CFStringRef>::adopt(
            CFStringCreateWithBytesNoCopy(kCFAllocatorDefault,
                                          reinterpret_cast<const UInt8 *>(kProbe.data()),
                                          probe_len,
                                          kCFStringEncodingASCII,
                                          false,
                                          kCFAllocatorNull));
        if( !cf_str )
            return false;

        const void *keys[1] = {kCTFontAttributeName};
        const void *values[1] = {_font};
        const auto attrs = base::CFPtr<CFDictionaryRef>::adopt(CFDictionaryCreate(
            nullptr, keys, values, 1, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks));
        if( !attrs )
            return false;

        const auto attr_str = base::CFPtr<CFAttributedStringRef>::adopt(
            CFAttributedStringCreate(kCFAllocatorDefault, cf_str.get(), attrs.get()));
        if( !attr_str )
            return false;

        const auto line = base::CFPtr<CTLineRef>::adopt(CTLineCreateWithAttributedString(attr_str.get()));
        if( !line )
            return false;

        const CFArrayRef runs = CTLineGetGlyphRuns(line.get());
        if( runs == nullptr || CFArrayGetCount(runs) != 1 )
            return false;

        const auto run = static_cast<CTRunRef>(CFArrayGetValueAtIndex(runs, 0));
        if( run == nullptr || CTRunGetGlyphCount(run) != probe_len || CTRunGetStatus(run) != kCTRunStatusNoStatus )
            return false;

        const CFDictionaryRef run_attrs = CTRunGetAttributes(run);
        const auto run_font =
            run_attrs ? static_cast<CTFontRef>(CFDictionaryGetValue(run_attrs, kCTFontAttributeName)) : nullptr;
        if( run_font == nullptr || (run_font != _font && CFEqual(run_font, _font) == 0) )
            return false;

        std::array<CGGlyph, kProbe.size()> glyphs{};
        std::array<CGPoint, kProbe.size()> positions{};
        CTRunGetGlyphs(run, CFRangeMake(0, probe_len), glyphs.data());
        CTRunGetPositions(run, CFRangeMake(0, probe_len), positions.data());

        for( size_t i = 0; i < kProbe.size(); ++i ) {
            const CGGlyph expected = _ascii_glyphs[static_cast<size_t>(static_cast<uint8_t>(kProbe[i]) - kFirstASCII)];
            if( glyphs[i] != expected )
                return false;
            const double expected_x = static_cast<double>(i) * _mono_width;
            if( std::abs(positions[i].x - expected_x) > 1e-2 || std::abs(positions[i].y) > 1e-2 )
                return false;
        }

        const double total_w = CTLineGetOffsetForStringIndex(line.get(), probe_len, nullptr);
        if( std::abs(total_w - (static_cast<double>(probe_len) * _mono_width)) > 1e-2 )
            return false;

        return true;
    }
};

} // namespace nc::viewer
