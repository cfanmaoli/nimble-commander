// Copyright (C) 2023-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "ColorMap.h"
#include <Utility/HexadecimalColor.h>
#include <ghostty/vt/color.h>
#include <algorithm>
#include <cassert>
#include <cmath>

namespace nc::term {

static constexpr double g_FaintColorAlpha = 0.6;

static const std::array<CGColorRef, 256> &BuiltInColors() noexcept
{
    static const std::array<CGColorRef, 256> colors = [] {
        std::array<CGColorRef, 256> colors;
        colors[0] = CGColorCreateCopy([NSColor colorWithHexString:"#000000"].CGColor);
        colors[1] = CGColorCreateCopy([NSColor colorWithHexString:"#990000"].CGColor);
        colors[2] = CGColorCreateCopy([NSColor colorWithHexString:"#00A600"].CGColor);
        colors[3] = CGColorCreateCopy([NSColor colorWithHexString:"#999900"].CGColor);
        colors[4] = CGColorCreateCopy([NSColor colorWithHexString:"#0000B2"].CGColor);
        colors[5] = CGColorCreateCopy([NSColor colorWithHexString:"#B200B2"].CGColor);
        colors[6] = CGColorCreateCopy([NSColor colorWithHexString:"#00A6B2"].CGColor);
        colors[7] = CGColorCreateCopy([NSColor colorWithHexString:"#BFBFBF"].CGColor);
        colors[8] = CGColorCreateCopy([NSColor colorWithHexString:"#666666"].CGColor);
        colors[9] = CGColorCreateCopy([NSColor colorWithHexString:"#E50000"].CGColor);
        colors[10] = CGColorCreateCopy([NSColor colorWithHexString:"#00D900"].CGColor);
        colors[11] = CGColorCreateCopy([NSColor colorWithHexString:"#E5E500"].CGColor);
        colors[12] = CGColorCreateCopy([NSColor colorWithHexString:"#0000FF"].CGColor);
        colors[13] = CGColorCreateCopy([NSColor colorWithHexString:"#E500E5"].CGColor);
        colors[14] = CGColorCreateCopy([NSColor colorWithHexString:"#00E5E5"].CGColor);
        colors[15] = CGColorCreateCopy([NSColor colorWithHexString:"#E5E5E5"].CGColor);
        for( int i = 16; i < 256; ++i ) {
            if( i >= 232 ) {
                const int v = i - 232;                          // [0, 23]
                const double dv = static_cast<double>(v) / 27.; // [0, 0.85]
                const double dv1 = dv + 0.05;                   // [0.05, 0.90]
                colors[i] = CGColorCreateCopy([NSColor colorWithWhite:dv1 alpha:1.].CGColor);
            }
            else {
                const int b = (i - 16) % 6;
                const int g = ((i - 16) / 6) % 6;
                const int r = (i - 16) / 36;
                colors[i] = CGColorCreateCopy([NSColor colorWithCalibratedRed:static_cast<double>(r) / 5.
                                                                        green:static_cast<double>(g) / 5.
                                                                         blue:static_cast<double>(b) / 5.
                                                                        alpha:1.]
                                                  .CGColor);
            }
        }
        return colors;
    }();
    return colors;
}

static const std::array<CGColorRef, 256> &BuiltInFaintColors() noexcept
{
    static const std::array<CGColorRef, 256> faint_colors = [] {
        const std::array<CGColorRef, 256> &colors = BuiltInColors();
        std::array<CGColorRef, 256> faint_colors;
        for( int i = 0; i < 256; ++i )
            faint_colors[i] = CGColorCreateCopyWithAlpha(colors[i], g_FaintColorAlpha);
        return faint_colors;
    }();
    return faint_colors;
}

ColorMap::ColorMap()
{
    const auto &colors = BuiltInColors();
    m_Special[static_cast<size_t>(Special::Foreground)] = base::CFPtr<CGColorRef>(colors[7]);
    m_Special[static_cast<size_t>(Special::BoldForeground)] = base::CFPtr<CGColorRef>(colors[15]);
    m_Special[static_cast<size_t>(Special::Background)] = base::CFPtr<CGColorRef>(colors[0]);
    m_Special[static_cast<size_t>(Special::Selection)] = base::CFPtr<CGColorRef>(colors[15]);
    m_Special[static_cast<size_t>(Special::Cursor)] = base::CFPtr<CGColorRef>(colors[8]);
    for( size_t i = 0; i < m_Special.size(); ++i ) {
        m_FaintSpecial[i] =
            base::CFPtr<CGColorRef>::adopt(CGColorCreateCopyWithAlpha(m_Special[i].get(), g_FaintColorAlpha));
    }
}

ColorMap::~ColorMap() = default;

CGColorRef ColorMap::GetColor(uint8_t _color) noexcept
{
    if( _color < 16 && m_ANSI[_color] )
        return m_ANSI[_color].get();
    else
        return BuiltInColors()[_color];
}

CGColorRef ColorMap::GetFaintColor(uint8_t _color) noexcept
{
    if( _color < 16 && m_FaintANSI[_color] )
        return m_FaintANSI[_color].get();
    else
        return BuiltInFaintColors()[_color];
}

CGColorRef ColorMap::GetRGBColor(RGB8 _rgb, bool _faint) noexcept
{
    const uint32_t key = (static_cast<uint32_t>(_faint ? 1u : 0u) << 24) | (static_cast<uint32_t>(_rgb.r) << 16) |
                         (static_cast<uint32_t>(_rgb.g) << 8) | static_cast<uint32_t>(_rgb.b);
    if( const auto it = m_RGBCache.find(key); it != m_RGBCache.end() )
        return it->second.get();

    const CGFloat alpha = _faint ? g_FaintColorAlpha : 1.0;
    auto color = base::CFPtr<CGColorRef>::adopt(CGColorCreateSRGB(static_cast<CGFloat>(_rgb.r) / 255.0,
                                                                  static_cast<CGFloat>(_rgb.g) / 255.0,
                                                                  static_cast<CGFloat>(_rgb.b) / 255.0,
                                                                  alpha));
    CGColorRef raw = color.get();
    m_RGBCache.emplace(key, std::move(color));
    return raw;
}

void ColorMap::TrimRGBCacheIfNeeded() noexcept
{
    if( m_RGBCache.size() >= MaxRGBCacheEntries )
        m_RGBCache.clear();
}

void ColorMap::SetANSIColor(uint8_t _color_idx, NSColor *_color)
{
    assert(_color != nil);
    assert(_color_idx < 16);
    m_ANSI[_color_idx] = base::CFPtr<CGColorRef>::adopt(CGColorCreateCopy(_color.CGColor));
    m_FaintANSI[_color_idx] =
        base::CFPtr<CGColorRef>::adopt(CGColorCreateCopyWithAlpha(m_ANSI[_color_idx].get(), g_FaintColorAlpha));
}

void ColorMap::SetSpecialColor(Special _color_type, NSColor *_color)
{
    assert(static_cast<size_t>(_color_type) < m_Special.size());
    assert(_color != nil);
    const auto idx = static_cast<size_t>(_color_type);
    m_Special[idx] = base::CFPtr<CGColorRef>::adopt(CGColorCreateCopy(_color.CGColor));
    m_FaintSpecial[idx] =
        base::CFPtr<CGColorRef>::adopt(CGColorCreateCopyWithAlpha(m_Special[idx].get(), g_FaintColorAlpha));
}

CGColorRef ColorMap::GetSpecialColor(Special _color_type) noexcept
{
    assert(static_cast<size_t>(_color_type) < m_Special.size());
    return m_Special[static_cast<size_t>(_color_type)].get();
}

CGColorRef ColorMap::GetSpecialFaintColor(Special _color_type) noexcept
{
    assert(static_cast<size_t>(_color_type) < m_FaintSpecial.size());
    return m_FaintSpecial[static_cast<size_t>(_color_type)].get();
}

RGB8 ColorMap::ToRGB(NSColor *_color) noexcept
{
    if( !_color )
        return {.r = 0, .g = 0, .b = 0};
    NSColor *const srgb = [_color colorUsingColorSpace:NSColorSpace.sRGBColorSpace];
    if( !srgb )
        return {.r = 0, .g = 0, .b = 0};
    const auto to_u8 = [](CGFloat v) noexcept -> uint8_t {
        return static_cast<uint8_t>(std::clamp(std::lround(v * 255.0), 0L, 255L));
    };
    return {
        .r = to_u8(srgb.redComponent),
        .g = to_u8(srgb.greenComponent),
        .b = to_u8(srgb.blueComponent),
    };
}

std::array<RGB8, 256> ColorMap::BuildPalette() const noexcept
{
    std::array<GhosttyColorRgb, 256> ghostty_palette{};
    ghostty_color_palette_default(ghostty_palette.data());
    std::array<RGB8, 256> palette{};
    for( size_t i = 0; i < 256; ++i )
        palette[i] = RGB8{.r = ghostty_palette[i].r, .g = ghostty_palette[i].g, .b = ghostty_palette[i].b};
    for( uint8_t i = 0; i < 16; ++i ) {
        CGColorRef cg = m_ANSI[i] ? m_ANSI[i].get() : BuiltInColors()[i];
        if( NSColor *ns = [NSColor colorWithCGColor:cg] )
            palette[i] = ToRGB(ns);
    }
    return palette;
}

} // namespace nc::term
