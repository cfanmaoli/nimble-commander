// Copyright (C) 2023-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once

#include <Cocoa/Cocoa.h>
#include <CoreGraphics/CoreGraphics.h>
#include <Base/CFPtr.h>
#include <ankerl/unordered_dense.h>
#include <ghostty/vt/color.h>
#include <array>
#include <cstdint>

namespace nc::term {

class ColorMap
{
public:
    enum class Special : uint8_t {
        Foreground = 0,
        BoldForeground = 1,
        Background = 2,
        Selection = 3,
        Cursor = 4
    };

    ColorMap();
    ~ColorMap();

    // Sets one of the special colors in this map.
    void SetSpecialColor(Special _color_type, NSColor *_color);

    // _color_idx must be in [0..15]
    void SetANSIColor(uint8_t _color_idx, NSColor *_color);

    // Provides a special color.
    CGColorRef GetSpecialColor(Special _color_type) noexcept;

    // Provides a faint variant of a special color.
    CGColorRef GetSpecialFaintColor(Special _color_type) noexcept;

    // Provides an 8-bit color.
    // The Base ANSI colors [0..15] are settable, while [16..255] are fixed.
    // Returns a non-owned reference.
    CGColorRef GetColor(uint8_t _color_idx) noexcept;

    // Same as GetColor, but with an Alpha component less than 1.
    // Returns a non-owned reference.
    CGColorRef GetFaintColor(uint8_t _color_idx) noexcept;

    // Provides a cached 24-bit TrueColor CGColorRef (normal or faint).
    // Returns a non-owned reference valid until the next TrimRGBCacheIfNeeded()/destruction.
    CGColorRef GetRGBColor(GhosttyColorRgb _rgb, bool _faint = false) noexcept;

    // Clears the TrueColor cache when it exceeds MaxRGBCacheEntries.
    // Must only be called between frames, when no CGColorRef returned by GetRGBColor() is live.
    void TrimRGBCacheIfNeeded() noexcept;

    // Extracts an sRGB GhosttyColorRgb from an NSColor.
    static GhosttyColorRgb ToGhosttyRgb(NSColor *_color) noexcept;

    // Builds a 256-color palette matching this ColorMap's ANSI 0..15 and standard 16..255.
    [[nodiscard]] std::array<GhosttyColorRgb, 256> BuildGhosttyPalette() const noexcept;

private:
    static constexpr size_t MaxRGBCacheEntries = 4096;

    std::array<base::CFPtr<CGColorRef>, 16> m_ANSI;
    std::array<base::CFPtr<CGColorRef>, 16> m_FaintANSI;
    std::array<base::CFPtr<CGColorRef>, 5> m_Special;
    std::array<base::CFPtr<CGColorRef>, 5> m_FaintSpecial;
    ankerl::unordered_dense::map<uint32_t, base::CFPtr<CGColorRef>> m_RGBCache;
};

} // namespace nc::term
