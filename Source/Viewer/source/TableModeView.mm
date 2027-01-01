// Copyright (C) 2026 Nimble Commander-Fork contributors. Subject to GNU General Public License version 3.
#include <Viewer/TableModeView.h>
#include <Viewer/Localizable.h>
#include <Viewer/Theme.h>
#include <Base/CFPtr.h>
#include <Base/dispatch_cpp.h>
#include <CUI/OverlayScrollView.h>
#include <Utility/ColoredSeparatorLine.h>
#include <Utility/FontExtras.h>
#include <Utility/ObjCpp.h>
#include <Utility/StringExtras.h>
#include <algorithm>
#include <array>
#include <atomic>
#include <charconv>
#include <cmath>
#include <limits>
#include <list>
#include <unordered_map>
#include <vector>

namespace nc::viewer {
namespace {
namespace table_view_detail {

constexpr CGFloat kToolbarHeight = 28.0;
constexpr CGFloat kHeaderHeight = 24.0;
constexpr CGFloat kDetailBarHeight = 26.0;
constexpr CGFloat kCellHorizPadding = 6.0;
constexpr CGFloat kMinColWidth = 44.0;
constexpr CGFloat kMaxColWidth = 800.0;
constexpr CGFloat kDefaultMinSampleWidth = 64.0;
constexpr CGFloat kDefaultMaxSampleWidth = 320.0;
constexpr CGFloat kAutoFitMinWidth = 48.0;
constexpr CGFloat kAutoFitMaxWidth = 480.0;
constexpr CGFloat kResizeHitMargin = 4.0;
constexpr size_t kMaxCopyCells = 50000;
constexpr size_t kMaxDrawCellChars = 512;

bool IsDarkColor(NSColor *_color)
{
    if( _color == nil )
        return false;
    NSColor *const srgb = [_color colorUsingColorSpace:NSColorSpace.sRGBColorSpace];
    if( srgb == nil )
        return false;
    const CGFloat lum = (0.2126 * srgb.redComponent) + (0.7152 * srgb.greenComponent) + (0.0722 * srgb.blueComponent);
    return lum < 0.5;
}

NSColor *BlendColors(NSColor *_base, NSColor *_tint, CGFloat _amount)
{
    NSColor *const b = [_base colorUsingColorSpace:NSColorSpace.sRGBColorSpace];
    NSColor *const t = [_tint colorUsingColorSpace:NSColorSpace.sRGBColorSpace];
    if( b == nil || t == nil )
        return _base;
    return [b blendedColorWithFraction:_amount ofColor:t] ?: _base;
}

NSString *EncodingDisplayName(TableEncoding _enc)
{
    switch( _enc ) {
        case TableEncoding::UTF8:
            return @"UTF-8";
        case TableEncoding::GB18030:
            return @"GB18030";
        case TableEncoding::UTF16LE:
            return @"UTF-16LE";
        case TableEncoding::UTF16BE:
            return @"UTF-16BE";
        case TableEncoding::Windows1252:
            return @"Windows-1252";
        case TableEncoding::ShiftJIS:
            return @"Shift-JIS";
        case TableEncoding::ISO8859_1:
            return @"ISO-8859-1";
    }
    return @"UTF-8";
}

struct DisplayCellMatch {
    size_t byte_offset = 0;
    size_t byte_length = 0;
    bool is_active = false;
};

// Replaces line breaks with visible return glyph and caps raw length for fast single-line CoreText drawing.
struct DisplayCellText {
    NSString *ns_text = @"";
    std::string utf8_display;
    bool has_newline = false;
    bool length_capped = false;
    std::vector<DisplayCellMatch> display_matches;
};

DisplayCellText PrepareSingleLineDisplayText(const std::string &_raw,
                                             const std::vector<TableCellMatchRange> *_raw_matches = nullptr,
                                             const TableCellMatchRange *_active_raw_match = nullptr,
                                             bool _build_ns = true)
{
    DisplayCellText out;
    if( _raw.empty() )
        return out;

    const bool want_map = (_raw_matches != nullptr && !_raw_matches->empty());
    std::vector<size_t> raw_bounds;
    std::vector<size_t> disp_bounds;
    if( want_map ) {
        raw_bounds.reserve(std::min<size_t>(_raw.size(), kMaxDrawCellChars) + 2);
        disp_bounds.reserve(std::min<size_t>(_raw.size(), kMaxDrawCellChars) + 2);
        raw_bounds.push_back(0);
        disp_bounds.push_back(0);
    }

    std::string buf;
    buf.reserve(std::min<size_t>(_raw.size(), kMaxDrawCellChars * 3));
    size_t codepoints = 0;
    const size_t n = _raw.size();
    for( size_t i = 0; i < n; ) {
        const char ch = _raw[i];
        if( ch == '\r' || ch == '\n' ) {
            out.has_newline = true;
            if( ch == '\r' && i + 1 < n && _raw[i + 1] == '\n' )
                ++i;
            ++i;
            if( codepoints < kMaxDrawCellChars ) {
                buf.append(" \xE2\x86\xB5 "); // " ↵ "
                codepoints += 3;
            }
            if( want_map ) {
                raw_bounds.push_back(i);
                disp_bounds.push_back(buf.size());
            }
            continue;
        }
        if( ch == '\t' ) {
            ++i;
            if( codepoints < kMaxDrawCellChars ) {
                buf.push_back(' ');
                ++codepoints;
            }
            if( want_map ) {
                raw_bounds.push_back(i);
                disp_bounds.push_back(buf.size());
            }
            continue;
        }
        const auto b0 = static_cast<uint8_t>(ch);
        size_t seq_len = 1;
        if( (b0 & 0xE0) == 0xC0 )
            seq_len = 2;
        else if( (b0 & 0xF0) == 0xE0 )
            seq_len = 3;
        else if( (b0 & 0xF8) == 0xF0 )
            seq_len = 4;
        if( i + seq_len > n )
            seq_len = 1;

        if( codepoints >= kMaxDrawCellChars ) {
            out.length_capped = true;
            break;
        }
        buf.append(_raw.data() + i, seq_len);
        i += seq_len;
        ++codepoints;
        if( want_map ) {
            raw_bounds.push_back(i);
            disp_bounds.push_back(buf.size());
        }
    }

    if( want_map && raw_bounds.size() >= 2 ) {
        out.display_matches.reserve(_raw_matches->size());
        const size_t raw_limit = raw_bounds.back();
        for( const auto &m : *_raw_matches ) {
            if( m.byte_length == 0 || m.byte_offset >= raw_limit )
                continue;
            const size_t raw_s = m.byte_offset;
            const size_t raw_e = m.byte_offset + m.byte_length;
            const auto it_s = std::upper_bound(raw_bounds.begin(), raw_bounds.end(), raw_s);
            const size_t idx_s = (it_s > raw_bounds.begin()) ? static_cast<size_t>((it_s - raw_bounds.begin()) - 1) : 0;
            const size_t disp_s = disp_bounds[idx_s];

            const auto it_e = std::lower_bound(raw_bounds.begin(), raw_bounds.end(), raw_e);
            const size_t disp_e = (it_e == raw_bounds.end())
                                      ? disp_bounds.back()
                                      : disp_bounds[static_cast<size_t>(it_e - raw_bounds.begin())];
            if( disp_e > disp_s ) {
                const bool is_active =
                    (_active_raw_match != nullptr && _active_raw_match->byte_offset == m.byte_offset &&
                     _active_raw_match->byte_length == m.byte_length);
                out.display_matches.push_back({disp_s, disp_e - disp_s, is_active});
            }
        }
    }

    out.utf8_display = std::move(buf);
    if( _build_ns )
        out.ns_text = [NSString stringWithUTF8StdString:out.utf8_display] ?: @"";
    return out;
}

// Converts a UTF-8 byte offset within _utf8 into a UTF-16 code-unit index for CoreText.
CFIndex UTF8ByteOffsetToUTF16Index(std::string_view _utf8, size_t _byte_offset) noexcept
{
    const size_t limit = std::min(_byte_offset, _utf8.size());
    CFIndex utf16 = 0;
    size_t i = 0;
    while( i < limit ) {
        const auto b0 = static_cast<uint8_t>(_utf8[i]);
        if( b0 < 0x80 ) {
            ++utf16;
            ++i;
            continue;
        }
        if( (b0 & 0xE0) == 0xC0 ) {
            ++utf16;
            i += 2;
        }
        else if( (b0 & 0xF0) == 0xE0 ) {
            ++utf16;
            i += 3;
        }
        else if( (b0 & 0xF8) == 0xF0 ) {
            utf16 += 2; // surrogate pair
            i += 4;
        }
        else {
            ++utf16;
            ++i;
        }
    }
    return utf16;
}

struct TableGlyphAtlas {
    base::CFPtr<CTFontRef> font;
    double mono_width = 0.0;
    bool ready = false;
    bool digits_fast_path = false;
    bool ellipsis_ok = false;
    CGGlyph ellipsis_glyph = 0;
    double ellipsis_width = 0.0;
    std::array<CGGlyph, 95> ascii_glyphs{};
    std::array<bool, 95> ascii_monospace{};

    static TableGlyphAtlas Build(CTFontRef _font, const nc::utility::FontGeometryInfo &_fi)
    {
        TableGlyphAtlas atlas;
        atlas.mono_width = _fi.PreciseMonospaceWidth();
        if( _font == nullptr || atlas.mono_width <= 0.0 )
            return atlas;

        atlas.font = base::CFPtr<CTFontRef>{_font};

        // CTFontDrawGlyphs replaces the CGContext text matrix if the font carries a non-identity matrix;
        // fall back to CTLineDraw in that rare case.
        if( !CGAffineTransformIsIdentity(CTFontGetMatrix(_font)) )
            return atlas;

        constexpr double kAdvanceTolerance = 0.05;
        const auto is_mono_advance = [&](CGSize _adv) noexcept {
            return std::abs(_adv.width - atlas.mono_width) <= kAdvanceTolerance &&
                   std::abs(_adv.height) <= kAdvanceTolerance;
        };

        std::array<UniChar, 95> ascii_chars{};
        for( size_t i = 0; i < ascii_chars.size(); ++i )
            ascii_chars[i] = static_cast<UniChar>(0x20 + i);
        CTFontGetGlyphsForCharacters(_font, ascii_chars.data(), atlas.ascii_glyphs.data(), ascii_chars.size());
        std::array<CGSize, 95> ascii_advances{};
        CTFontGetAdvancesForGlyphs(
            _font, kCTFontOrientationHorizontal, atlas.ascii_glyphs.data(), ascii_advances.data(), ascii_chars.size());
        for( size_t i = 0; i < ascii_chars.size(); ++i ) {
            atlas.ascii_monospace[i] = (atlas.ascii_glyphs[i] != 0) && is_mono_advance(ascii_advances[i]);
        }

        bool all_digits = true;
        for( char d = '0'; d <= '9'; ++d ) {
            if( !atlas.ascii_monospace[static_cast<size_t>(d - 0x20)] ) {
                all_digits = false;
                break;
            }
        }
        atlas.digits_fast_path = all_digits;

        const UniChar ell_ch = 0x2026;
        if( CTFontGetGlyphsForCharacters(_font, &ell_ch, &atlas.ellipsis_glyph, 1) && atlas.ellipsis_glyph != 0 ) {
            CGSize ell_adv{};
            CTFontGetAdvancesForGlyphs(_font, kCTFontOrientationHorizontal, &atlas.ellipsis_glyph, &ell_adv, 1);
            if( ell_adv.width > 0.0 && std::abs(ell_adv.height) <= kAdvanceTolerance ) {
                atlas.ellipsis_width = ell_adv.width;
                atlas.ellipsis_ok = true;
            }
        }

        atlas.ready = true;
        return atlas;
    }
};

struct TableGlyphBatch {
    std::vector<CGGlyph> glyphs;
    std::vector<CGPoint> positions;

    void clear() noexcept
    {
        glyphs.clear();
        positions.clear();
    }

    void push(CGGlyph _glyph, double _x, double _y)
    {
        glyphs.push_back(_glyph);
        positions.push_back(CGPointMake(_x, _y));
    }

    void flush(CGContextRef _ctx, CTFontRef _font, CGColorRef _color, const CGAffineTransform &_transform) const
    {
        if( glyphs.empty() || _font == nullptr )
            return;
        CGContextSetTextMatrix(_ctx, _transform);
        CGContextSetFillColorWithColor(_ctx, _color);
        CTFontDrawGlyphs(_font, glyphs.data(), positions.data(), glyphs.size(), _ctx);
    }
};

base::CFPtr<CFDictionaryRef> MakeTextAttrsDict(CTFontRef _font, CGColorRef _color)
{
    if( _font == nullptr || _color == nullptr )
        return {};
    const void *keys[2] = {kCTFontAttributeName, kCTForegroundColorAttributeName};
    const void *values[2] = {_font, _color};
    return base::CFPtr<CFDictionaryRef>::adopt(
        CFDictionaryCreate(nullptr, keys, values, 2, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks));
}

base::CFPtr<CTLineRef> MakeCTLineWithAttrs(CFStringRef _str, CFDictionaryRef _attrs)
{
    if( _str == nullptr || _attrs == nullptr )
        return {};
    const auto attr_str = base::CFPtr<CFAttributedStringRef>::adopt(CFAttributedStringCreate(nullptr, _str, _attrs));
    if( !attr_str )
        return {};
    return base::CFPtr<CTLineRef>::adopt(CTLineCreateWithAttributedString(attr_str.get()));
}

enum class CellStyleKind : uint8_t {
    Data = 0,
    Gutter = 1,
    Header = 2,
    HeaderGutter = 3,
};

struct TableDerivedPalette {
    base::CFPtr<CGColorRef> bg;
    base::CFPtr<CGColorRef> text;
    base::CFPtr<CGColorRef> sel;
    base::CFPtr<CGColorRef> alt_row_bg;
    base::CFPtr<CGColorRef> header_bg;
    base::CFPtr<CGColorRef> gutter_bg;
    base::CFPtr<CGColorRef> grid;
    base::CFPtr<CGColorRef> header_sep;
    base::CFPtr<CGColorRef> gutter_text;
    base::CFPtr<CGColorRef> sel_fill;
    base::CFPtr<CGColorRef> gutter_sel_fill;
    base::CFPtr<CGColorRef> active_border;
    base::CFPtr<CGColorRef> match_bg;
    base::CFPtr<CGColorRef> active_match_bg;

    base::CFPtr<CFDictionaryRef> data_attrs;
    base::CFPtr<CFDictionaryRef> gutter_attrs;
    base::CFPtr<CFDictionaryRef> header_attrs;
    base::CFPtr<CFDictionaryRef> header_gutter_attrs;

    base::CFPtr<CTLineRef> data_ellipsis;
    base::CFPtr<CTLineRef> gutter_ellipsis;
    base::CFPtr<CTLineRef> header_ellipsis;
    base::CFPtr<CTLineRef> header_gutter_ellipsis;
    base::CFPtr<CTLineRef> corner_hash_line;
    double corner_hash_width = 0.0;

    static TableDerivedPalette Build(const nc::viewer::Theme *_theme, CTFontRef _font, CTFontRef _header_font)
    {
        TableDerivedPalette p;
        NSColor *const bg_ns = _theme ? _theme->ViewerBackgroundColor() : NSColor.textBackgroundColor;
        NSColor *const text_ns = _theme ? _theme->TextColor() : NSColor.labelColor;
        NSColor *const sel_ns = _theme ? _theme->ViewerSelectionColor() : NSColor.selectedContentBackgroundColor;
        const bool is_dark = IsDarkColor(bg_ns);
        NSColor *const contrast = is_dark ? NSColor.whiteColor : NSColor.blackColor;
        NSColor *const alt_row_ns = BlendColors(bg_ns, contrast, is_dark ? 0.025 : 0.028);
        NSColor *const header_bg_ns = BlendColors(bg_ns, contrast, is_dark ? 0.065 : 0.055);
        NSColor *const gutter_bg_ns = BlendColors(bg_ns, contrast, is_dark ? 0.04 : 0.035);
        NSColor *const grid_ns = BlendColors(bg_ns, contrast, is_dark ? 0.12 : 0.11);
        NSColor *const header_sep_ns = BlendColors(bg_ns, contrast, is_dark ? 0.22 : 0.18);
        NSColor *const gutter_text_ns = BlendColors(text_ns, bg_ns, 0.45);
        NSColor *const sel_fill_ns = [sel_ns colorWithAlphaComponent:is_dark ? 0.35 : 0.28];
        NSColor *const gutter_sel_fill_ns = [sel_ns colorWithAlphaComponent:0.18];
        NSColor *const active_border_ns = NSColor.controlAccentColor;
        NSColor *const match_bg_ns = [NSColor.systemYellowColor colorWithAlphaComponent:is_dark ? 0.32 : 0.45];
        NSColor *const active_match_bg_ns = [NSColor.systemOrangeColor colorWithAlphaComponent:is_dark ? 0.58 : 0.65];

        p.bg = base::CFPtr<CGColorRef>{bg_ns.CGColor};
        p.text = base::CFPtr<CGColorRef>{text_ns.CGColor};
        p.sel = base::CFPtr<CGColorRef>{sel_ns.CGColor};
        p.alt_row_bg = base::CFPtr<CGColorRef>{alt_row_ns.CGColor};
        p.header_bg = base::CFPtr<CGColorRef>{header_bg_ns.CGColor};
        p.gutter_bg = base::CFPtr<CGColorRef>{gutter_bg_ns.CGColor};
        p.grid = base::CFPtr<CGColorRef>{grid_ns.CGColor};
        p.header_sep = base::CFPtr<CGColorRef>{header_sep_ns.CGColor};
        p.gutter_text = base::CFPtr<CGColorRef>{gutter_text_ns.CGColor};
        p.sel_fill = base::CFPtr<CGColorRef>{sel_fill_ns.CGColor};
        p.gutter_sel_fill = base::CFPtr<CGColorRef>{gutter_sel_fill_ns.CGColor};
        p.active_border = base::CFPtr<CGColorRef>{active_border_ns.CGColor};
        p.match_bg = base::CFPtr<CGColorRef>{match_bg_ns.CGColor};
        p.active_match_bg = base::CFPtr<CGColorRef>{active_match_bg_ns.CGColor};

        p.data_attrs = MakeTextAttrsDict(_font, p.text.get());
        p.gutter_attrs = MakeTextAttrsDict(_font, p.gutter_text.get());
        p.header_attrs = MakeTextAttrsDict(_header_font, p.text.get());
        p.header_gutter_attrs = MakeTextAttrsDict(_header_font, p.gutter_text.get());

        CFStringRef ellipsis_cf = CFSTR("\u2026");
        p.data_ellipsis = MakeCTLineWithAttrs(ellipsis_cf, p.data_attrs.get());
        p.gutter_ellipsis = MakeCTLineWithAttrs(ellipsis_cf, p.gutter_attrs.get());
        p.header_ellipsis = MakeCTLineWithAttrs(ellipsis_cf, p.header_attrs.get());
        p.header_gutter_ellipsis = MakeCTLineWithAttrs(ellipsis_cf, p.header_gutter_attrs.get());

        p.corner_hash_line = MakeCTLineWithAttrs(CFSTR("#"), p.header_gutter_attrs.get());
        if( p.corner_hash_line )
            p.corner_hash_width = CTLineGetTypographicBounds(p.corner_hash_line.get(), nullptr, nullptr, nullptr);

        return p;
    }

    [[nodiscard]] CFDictionaryRef AttrsFor(CellStyleKind _kind) const noexcept
    {
        switch( _kind ) {
            case CellStyleKind::Data:
                return data_attrs.get();
            case CellStyleKind::Gutter:
                return gutter_attrs.get();
            case CellStyleKind::Header:
                return header_attrs.get();
            case CellStyleKind::HeaderGutter:
                return header_gutter_attrs.get();
        }
        return data_attrs.get();
    }

    [[nodiscard]] CTLineRef EllipsisFor(CellStyleKind _kind) const noexcept
    {
        switch( _kind ) {
            case CellStyleKind::Data:
                return data_ellipsis.get();
            case CellStyleKind::Gutter:
                return gutter_ellipsis.get();
            case CellStyleKind::Header:
                return header_ellipsis.get();
            case CellStyleKind::HeaderGutter:
                return header_gutter_ellipsis.get();
        }
        return data_ellipsis.get();
    }
};

struct CachedCTLineKey {
    CellStyleKind style = CellStyleKind::Data;
    int width_half_pt = 0;
    std::string text;

    bool operator==(const CachedCTLineKey &_rhs) const noexcept = default;
};

struct CachedCTLineKeyHash {
    size_t operator()(const CachedCTLineKey &_k) const noexcept
    {
        size_t h = std::hash<std::string>{}(_k.text);
        h ^= (static_cast<size_t>(_k.style) + 0x9e3779b9u + (h << 6) + (h >> 2));
        h ^= (static_cast<size_t>(_k.width_half_pt) + 0x9e3779b9u + (h << 6) + (h >> 2));
        return h;
    }
};

struct CachedCTLineValue {
    base::CFPtr<CTLineRef> line;
    double width = 0.0;
    bool truncated = false;
};

class TableCTLineCache
{
public:
    static constexpr size_t kMaxEntries = 1024;

    void Clear() noexcept
    {
        m_Map.clear();
        m_LRU.clear();
    }

    const CachedCTLineValue *GetOrBuild(CellStyleKind _style,
                                        std::string_view _utf8_text,
                                        double _max_width,
                                        const TableDerivedPalette &_palette)
    {
        if( _utf8_text.empty() || _max_width <= 1.0 )
            return nullptr;

        const int width_key = static_cast<int>(std::lround(_max_width * 2.0));
        CachedCTLineKey key{.style = _style, .width_half_pt = width_key, .text = std::string{_utf8_text}};

        if( const auto it = m_Map.find(key); it != m_Map.end() ) {
            m_LRU.splice(m_LRU.begin(), m_LRU, it->second);
            return &it->second->second;
        }

        const auto cf_str =
            base::CFPtr<CFStringRef>::adopt(CFStringCreateWithBytes(kCFAllocatorDefault,
                                                                    reinterpret_cast<const UInt8 *>(_utf8_text.data()),
                                                                    static_cast<CFIndex>(_utf8_text.size()),
                                                                    kCFStringEncodingUTF8,
                                                                    false));
        if( !cf_str )
            return nullptr;

        base::CFPtr<CTLineRef> raw_line = MakeCTLineWithAttrs(cf_str.get(), _palette.AttrsFor(_style));
        if( !raw_line )
            return nullptr;

        const double full_width = CTLineGetTypographicBounds(raw_line.get(), nullptr, nullptr, nullptr);
        CachedCTLineValue val;
        if( full_width > _max_width + 0.5 ) {
            val.truncated = true;
            if( CTLineRef ellipsis = _palette.EllipsisFor(_style) ) {
                auto trunc = base::CFPtr<CTLineRef>::adopt(
                    CTLineCreateTruncatedLine(raw_line.get(), _max_width, kCTLineTruncationEnd, ellipsis));
                if( trunc ) {
                    val.line = std::move(trunc);
                    val.width = CTLineGetTypographicBounds(val.line.get(), nullptr, nullptr, nullptr);
                }
            }
            if( !val.line ) {
                val.line = std::move(raw_line);
                val.width = full_width;
            }
        }
        else {
            val.line = std::move(raw_line);
            val.width = full_width;
            val.truncated = false;
        }

        m_LRU.emplace_front(std::move(key), std::move(val));
        m_Map[m_LRU.front().first] = m_LRU.begin();
        while( m_LRU.size() > kMaxEntries ) {
            m_Map.erase(m_LRU.back().first);
            m_LRU.pop_back();
        }
        return &m_LRU.front().second;
    }

private:
    using ListType = std::list<std::pair<CachedCTLineKey, CachedCTLineValue>>;
    ListType m_LRU;
    std::unordered_map<CachedCTLineKey, ListType::iterator, CachedCTLineKeyHash> m_Map;
};

// Draws a single-line CoreText string using cached CTLineRef & cached attributes/ellipsis.
void DrawCachedCoreTextCell(CGContextRef _ctx,
                            TableCTLineCache &_cache,
                            const TableDerivedPalette &_palette,
                            CellStyleKind _style,
                            std::string_view _utf8_text,
                            CGFloat _ascent,
                            CGFloat _descent,
                            NSRect _rect,
                            bool _right_align,
                            const std::vector<DisplayCellMatch> *_matches)
{
    if( _utf8_text.empty() || _rect.size.width <= 1.0 )
        return;

    const CachedCTLineValue *const cached =
        _cache.GetOrBuild(_style, _utf8_text, static_cast<double>(_rect.size.width), _palette);
    if( cached == nullptr || !cached->line )
        return;

    const CGFloat draw_x = (_right_align && !cached->truncated)
                               ? (_rect.origin.x + _rect.size.width - static_cast<CGFloat>(cached->width))
                               : _rect.origin.x;
    const CGFloat baseline_y = _rect.origin.y + (_rect.size.height - (_ascent + _descent)) * 0.5 + _ascent;

    CGContextSaveGState(_ctx);
    CGContextClipToRect(_ctx, _rect);

    if( _matches != nullptr && !_matches->empty() ) {
        const CGFloat hl_y = _rect.origin.y + 2.0;
        const CGFloat hl_h = std::max<CGFloat>(1.0, _rect.size.height - 4.0);
        for( const auto &m : *_matches ) {
            const CFIndex idx0 = UTF8ByteOffsetToUTF16Index(_utf8_text, m.byte_offset);
            const CFIndex idx1 = UTF8ByteOffsetToUTF16Index(_utf8_text, m.byte_offset + m.byte_length);
            const CGFloat x0 = draw_x + CTLineGetOffsetForStringIndex(cached->line.get(), idx0, nullptr);
            const CGFloat x1 = draw_x + CTLineGetOffsetForStringIndex(cached->line.get(), idx1, nullptr);
            if( x1 > x0 + 0.5 ) {
                CGContextSetFillColorWithColor(_ctx,
                                               m.is_active ? _palette.active_match_bg.get() : _palette.match_bg.get());
                CGContextFillRect(_ctx, CGRectMake(x0, hl_y, x1 - x0, hl_h));
            }
        }
    }

    CGContextSetTextMatrix(_ctx, CGAffineTransformMakeScale(1.0, -1.0));
    CGContextSetTextPosition(_ctx, draw_x, baseline_y);
    CTLineDraw(cached->line.get(), _ctx);
    CGContextRestoreGState(_ctx);
}

// Fast-path ASCII glyph batching for printable single-line ASCII cells [0x20..0x7E].
// Returns true if the cell was handled (and queued into _batch), false if caller must use CTLine fallback.
bool TryEnqueueASCIICell(CGContextRef _ctx,
                         const TableGlyphAtlas &_atlas,
                         const TableDerivedPalette &_palette,
                         TableGlyphBatch &_batch,
                         std::string_view _raw,
                         CGFloat _ascent,
                         CGFloat _descent,
                         NSRect _rect,
                         bool _right_align,
                         const std::vector<nc::viewer::TableCellMatchRange> *_raw_matches,
                         const nc::viewer::TableCellMatchRange *_active_raw_match)
{
    if( !_atlas.ready || _raw.empty() || _rect.size.width <= 1.0 )
        return false;

    const double avail_w = static_cast<double>(_rect.size.width);
    const double mono_w = _atlas.mono_width;
    const size_t raw_len = _raw.size();
    const bool length_capped = raw_len > kMaxDrawCellChars;
    const size_t check_len = length_capped ? kMaxDrawCellChars : raw_len;

    // Validate single-line printable ASCII with monospace glyph advance.
    for( size_t i = 0; i < check_len; ++i ) {
        const auto b = static_cast<uint8_t>(_raw[i]);
        if( b < 0x20 || b > 0x7E || !_atlas.ascii_monospace[static_cast<size_t>(b - 0x20)] )
            return false;
    }

    const double full_w = static_cast<double>(check_len) * mono_w;
    const bool truncated = length_capped || (full_w > avail_w + 0.5);

    size_t draw_chars = check_len;
    bool emit_ellipsis = false;
    if( truncated ) {
        if( !_atlas.ellipsis_ok || avail_w < _atlas.ellipsis_width )
            return false;
        draw_chars =
            std::min<size_t>(check_len, static_cast<size_t>(std::floor((avail_w - _atlas.ellipsis_width) / mono_w)));
        emit_ellipsis = true;
    }

    const double draw_x = (_right_align && !truncated) ? (static_cast<double>(_rect.origin.x) + avail_w - full_w)
                                                       : static_cast<double>(_rect.origin.x);
    const double baseline_y = static_cast<double>(_rect.origin.y) +
                              (static_cast<double>(_rect.size.height) - (_ascent + _descent)) * 0.5 + _ascent;
    const double glyph_y = -baseline_y;

    if( _raw_matches != nullptr && !_raw_matches->empty() ) {
        const CGFloat hl_y = _rect.origin.y + 2.0;
        const CGFloat hl_h = std::max<CGFloat>(1.0, _rect.size.height - 4.0);
        const double clip_x0 = static_cast<double>(_rect.origin.x);
        const double clip_x1 = clip_x0 + avail_w;
        for( const auto &m : *_raw_matches ) {
            if( m.byte_length == 0 || m.byte_offset >= draw_chars )
                continue;
            const size_t s = m.byte_offset;
            const size_t e = std::min(m.byte_offset + m.byte_length, draw_chars);
            if( e <= s )
                continue;
            const double x0 = std::max(clip_x0, draw_x + static_cast<double>(s) * mono_w);
            const double x1 = std::min(clip_x1, draw_x + static_cast<double>(e) * mono_w);
            if( x1 > x0 + 0.5 ) {
                const bool is_active =
                    (_active_raw_match != nullptr && _active_raw_match->byte_offset == m.byte_offset &&
                     _active_raw_match->byte_length == m.byte_length);
                CGContextSetFillColorWithColor(_ctx,
                                               is_active ? _palette.active_match_bg.get() : _palette.match_bg.get());
                CGContextFillRect(_ctx, CGRectMake(x0, hl_y, x1 - x0, hl_h));
            }
        }
    }

    for( size_t i = 0; i < draw_chars; ++i ) {
        const auto b = static_cast<uint8_t>(_raw[i]);
        if( b == 0x20 )
            continue;
        _batch.push(
            _atlas.ascii_glyphs[static_cast<size_t>(b - 0x20)], draw_x + static_cast<double>(i) * mono_w, glyph_y);
    }
    if( emit_ellipsis ) {
        _batch.push(_atlas.ellipsis_glyph, draw_x + static_cast<double>(draw_chars) * mono_w, glyph_y);
    }
    return true;
}

} // namespace table_view_detail
} // namespace
} // namespace nc::viewer

@class NCTableGridCanvas;

@interface NCViewerTableModeView () <NSSearchFieldDelegate>
- (void)canvasDidClickHeaderColumn:(size_t)_col;
- (void)canvasDidSelectionChange;
- (void)canvasDidScroll;
- (void)canvasRequestViewAsText;
- (const nc::viewer::Theme *)viewerTheme;
- (std::shared_ptr<nc::viewer::TableDocument>)currentDocument;
- (uint64_t)dataRowForDisplayRow:(uint64_t)_display_row;
- (uint64_t)displayRowCountInternal;
- (const nc::viewer::TableSortSpec &)currentSortSpec;
- (const std::string &)currentSearchQuery;
- (bool)currentSearchCaseSensitive;
- (bool)currentSearchIsRegex;
- (std::optional<nc::viewer::TableSearchMatch>)currentActiveSearchMatch;
- (bool)hasActiveSearch;
- (void)fillSearchMatchesForDisplayRow:(uint64_t)_dr
                                   col:(size_t)_col
                              cellUTF8:(std::string_view)_cell
                            outMatches:(std::vector<nc::viewer::TableCellMatchRange> &)_out
                           activeMatch:(std::optional<nc::viewer::TableCellMatchRange> &)_out_active;
- (NSString *)emptyOrErrorMessage;
@end

// ============================================================================
// NCTableGridCanvas: CoreText 2D Virtualized Spreadsheet Canvas
// ============================================================================
@interface NCTableGridCanvas : NSView
@property(nonatomic, weak) NCViewerTableModeView *owner;
@property(nonatomic) bool freezeFirstColumn;
@property(nonatomic, readonly) bool hasSelection;
@property(nonatomic, readonly) nc::viewer::TableCellCoord anchorCell;
@property(nonatomic, readonly) nc::viewer::TableCellCoord activeCell;
@property(nonatomic, readonly) uint64_t topRow;
@property(nonatomic, readonly) double scrollX;

- (void)reloadGeometryForDocument;
- (void)rebuildFontsAndTheme;
- (void)resetScrollAndSelection;
- (void)clampOrClearSelection;
- (void)clearSelection;
- (void)clampScrollAndSyncScrollbars;
- (void)scrollToDisplayRow:(uint64_t)_display_row;
- (void)scrollToVerticalFraction:(double)_fraction;
- (void)scrollCellIntoView:(nc::viewer::TableCellCoord)_cell;
- (void)selectCell:(nc::viewer::TableCellCoord)_cell;
- (void)selectRangeFrom:(nc::viewer::TableCellCoord)_from to:(nc::viewer::TableCellCoord)_to;
- (double)columnWidthAt:(size_t)_col;
- (void)autoFitColumn:(size_t)_col;
- (bool)isCellTextTruncatedAtRow:(uint64_t)_display_row col:(size_t)_col;
- (void)copy:(id)_sender;
- (NSString *)copySelectionAsTSVString;
- (NSString *)copySelectionAsCSVString;
@end

@implementation NCTableGridCanvas {
    __weak NCViewerTableModeView *m_Owner;
    NSFont *m_Font;
    NSFont *m_HeaderFont;
    CGFloat m_Ascent;
    CGFloat m_Descent;
    CGFloat m_HeaderAscent;
    CGFloat m_HeaderDescent;
    CGFloat m_CharWidth;
    CGFloat m_RowHeight;
    CGFloat m_GutterWidth;

    nc::viewer::table_view_detail::TableGlyphAtlas m_GlyphAtlas;
    nc::viewer::table_view_detail::TableDerivedPalette m_Palette;
    nc::viewer::table_view_detail::TableCTLineCache m_CTLineCache;
    nc::viewer::table_view_detail::TableGlyphBatch m_ScrollableGlyphBatch;
    nc::viewer::table_view_detail::TableGlyphBatch m_FrozenGlyphBatch;
    nc::viewer::table_view_detail::TableGlyphBatch m_GutterGlyphBatch;
    std::vector<uint8_t> m_VisibleColNumeric;
    std::vector<std::shared_ptr<const nc::viewer::TableRow>> m_VisibleRowsBuf;
    std::vector<nc::viewer::TableCellMatchRange> m_MatchScratch;

    bool m_FreezeFirstColumn;
    std::vector<double> m_ColWidths;
    std::vector<double> m_ColOffsets; // size == colCount + 1

    // 2D virtual scroll state (topRow + sub-row pixel keeps precision up to 100M+ rows).
    uint64_t m_TopRow;
    double m_SubRowY;
    double m_ScrollX;

    // Selection state.
    bool m_HasSelection;
    nc::viewer::TableCellCoord m_AnchorCell;
    nc::viewer::TableCellCoord m_ActiveCell;

    // Mouse drag / resize state.
    enum class DragMode : uint8_t {
        None,
        SelectCells,
        SelectRows,
        ResizeColumn
    };
    DragMode m_DragMode;
    size_t m_ResizingCol;
    CGFloat m_ResizeStartX;
    double m_ResizeStartWidth;
    NSTrackingArea *m_TrackingArea;
    bool m_ResizeCursorActive;

    NCFloatingScrollbar *m_VerticalScroller;
    NCFloatingScrollbar *m_HorizontalScroller;
}

@synthesize owner = m_Owner;
@synthesize freezeFirstColumn = m_FreezeFirstColumn;
@synthesize hasSelection = m_HasSelection;
@synthesize anchorCell = m_AnchorCell;
@synthesize activeCell = m_ActiveCell;
@synthesize topRow = m_TopRow;
@synthesize scrollX = m_ScrollX;

- (instancetype)initWithFrame:(NSRect)_frame owner:(NCViewerTableModeView *)_owner
{
    self = [super initWithFrame:_frame];
    if( self ) {
        m_Owner = _owner;
        self.translatesAutoresizingMaskIntoConstraints = false;
        self.clipsToBounds = true;
        m_TopRow = 0;
        m_SubRowY = 0.0;
        m_ScrollX = 0.0;
        m_HasSelection = false;
        m_AnchorCell = {0, 0};
        m_ActiveCell = {0, 0};
        m_DragMode = DragMode::None;
        m_ResizingCol = 0;
        m_ResizeStartX = 0.0;
        m_ResizeStartWidth = 0.0;
        m_FreezeFirstColumn = false;
        m_ResizeCursorActive = false;

        m_VerticalScroller = [[NCFloatingScrollbar alloc] initWithHorizontal:false];
        m_VerticalScroller.translatesAutoresizingMaskIntoConstraints = false;
        __weak NCTableGridCanvas *const weak_self = self;
        m_VerticalScroller.onScrollToFraction = ^(CGFloat _fraction) {
          if( NCTableGridCanvas *const strong_self = weak_self )
              [strong_self scrollToVerticalFraction:static_cast<double>(_fraction)];
        };
        [self addSubview:m_VerticalScroller];

        m_HorizontalScroller = [[NCFloatingScrollbar alloc] initWithHorizontal:true];
        m_HorizontalScroller.translatesAutoresizingMaskIntoConstraints = false;
        m_HorizontalScroller.onScrollToFraction = ^(CGFloat _fraction) {
          if( NCTableGridCanvas *const strong_self = weak_self )
              [strong_self scrollToHorizontalFraction:static_cast<double>(_fraction)];
        };
        [self addSubview:m_HorizontalScroller];

        const CGFloat thickness = NCFloatingScrollbar.stripThickness;
        [NSLayoutConstraint activateConstraints:@[
            [m_VerticalScroller.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
            [m_VerticalScroller.topAnchor constraintEqualToAnchor:self.topAnchor
                                                         constant:nc::viewer::table_view_detail::kHeaderHeight],
            [m_VerticalScroller.bottomAnchor constraintEqualToAnchor:self.bottomAnchor],
            [m_VerticalScroller.widthAnchor constraintEqualToConstant:thickness],

            [m_HorizontalScroller.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
            [m_HorizontalScroller.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-thickness],
            [m_HorizontalScroller.bottomAnchor constraintEqualToAnchor:self.bottomAnchor],
            [m_HorizontalScroller.heightAnchor constraintEqualToConstant:thickness],
        ]];

        [self rebuildFontsAndTheme];
    }
    return self;
}

- (BOOL)isFlipped
{
    return true;
}

- (BOOL)isOpaque
{
    return true;
}

- (BOOL)acceptsFirstResponder
{
    return true;
}

- (void)updateTrackingAreas
{
    [super updateTrackingAreas];
    if( m_TrackingArea != nil )
        [self removeTrackingArea:m_TrackingArea];
    const NSTrackingAreaOptions opts =
        NSTrackingMouseMoved | NSTrackingMouseEnteredAndExited | NSTrackingActiveInKeyWindow | NSTrackingInVisibleRect;
    m_TrackingArea = [[NSTrackingArea alloc] initWithRect:self.bounds options:opts owner:self userInfo:nil];
    [self addTrackingArea:m_TrackingArea];
}

- (void)setFrameSize:(NSSize)_new_size
{
    [super setFrameSize:_new_size];
    [self clampScrollAndSyncScrollbars];
}

- (void)layout
{
    [super layout];
    [self clampScrollAndSyncScrollbars];
}

- (void)rebuildPaletteForCurrentAppearance
{
    const nc::viewer::Theme *const theme = m_Owner.viewerTheme;
    const CTFontRef font_cf = (__bridge CTFontRef)m_Font;
    const CTFontRef header_font_cf = (__bridge CTFontRef)m_HeaderFont;
    NSAppearance *const appearance = self.effectiveAppearance ?: NSAppearance.currentDrawingAppearance;
    if( appearance != nil ) {
        [appearance performAsCurrentDrawingAppearance:^{
          self->m_Palette = nc::viewer::table_view_detail::TableDerivedPalette::Build(theme, font_cf, header_font_cf);
        }];
    }
    else {
        m_Palette = nc::viewer::table_view_detail::TableDerivedPalette::Build(theme, font_cf, header_font_cf);
    }
    m_CTLineCache.Clear();
}

- (void)viewDidMoveToWindow
{
    [super viewDidMoveToWindow];
    if( self.window != nil ) {
        [self rebuildPaletteForCurrentAppearance];
        [self clampScrollAndSyncScrollbars];
        [self setNeedsDisplay:true];
        if( !m_VerticalScroller.isHidden )
            [m_VerticalScroller flashScroller];
        if( !m_HorizontalScroller.isHidden )
            [m_HorizontalScroller flashScroller];
    }
}

- (void)rebuildFontsAndTheme
{
    const nc::viewer::Theme *const theme = m_Owner.viewerTheme;
    m_Font = (theme != nullptr && theme->Font() != nil)
                 ? theme->Font()
                 : [NSFont monospacedSystemFontOfSize:12.0 weight:NSFontWeightRegular];
    m_HeaderFont = [NSFont systemFontOfSize:std::max<CGFloat>(11.0, m_Font.pointSize - 0.5)
                                     weight:NSFontWeightSemibold];
    const nc::utility::FontGeometryInfo fi{(__bridge CTFontRef)m_Font};
    m_Ascent = static_cast<CGFloat>(fi.Ascent());
    m_Descent = static_cast<CGFloat>(fi.Descent());
    m_CharWidth = std::max<CGFloat>(6.5, static_cast<CGFloat>(fi.MonospaceWidth()));
    m_RowHeight = std::max<CGFloat>(21.0, std::ceil(m_Ascent + m_Descent + 7.0));
    m_GutterWidth = 48.0;

    const nc::utility::FontGeometryInfo hfi{(__bridge CTFontRef)m_HeaderFont};
    m_HeaderAscent = static_cast<CGFloat>(hfi.Ascent());
    m_HeaderDescent = static_cast<CGFloat>(hfi.Descent());

    m_GlyphAtlas = nc::viewer::table_view_detail::TableGlyphAtlas::Build((__bridge CTFontRef)m_Font, fi);
    [self rebuildPaletteForCurrentAppearance];

    if( theme != nullptr ) {
        m_VerticalScroller.backdropColor = theme->ViewerBackgroundColor();
        m_HorizontalScroller.backdropColor = theme->ViewerBackgroundColor();
    }
    [self updateGutterWidth];
    [self clampScrollAndSyncScrollbars];
    [self setNeedsDisplay:true];
}

- (void)viewDidChangeEffectiveAppearance
{
    [super viewDidChangeEffectiveAppearance];
    [self rebuildPaletteForCurrentAppearance];
    [self setNeedsDisplay:true];
}

- (void)updateGutterWidth
{
    const uint64_t rows = m_Owner.displayRowCountInternal;
    size_t digits = 2;
    uint64_t v = std::max<uint64_t>(rows, 1);
    size_t d = 0;
    while( v > 0 ) {
        ++d;
        v /= 10;
    }
    digits = std::max<size_t>(3, d);
    m_GutterWidth = std::ceil(static_cast<CGFloat>(digits) * m_CharWidth + 16.0);
}

- (void)rebuildColumnOffsets
{
    m_ColOffsets.resize(m_ColWidths.size() + 1);
    double x = 0.0;
    for( size_t i = 0; i < m_ColWidths.size(); ++i ) {
        m_ColOffsets[i] = x;
        x += m_ColWidths[i];
    }
    m_ColOffsets[m_ColWidths.size()] = x;
}

- (void)clearSelection
{
    m_HasSelection = false;
    m_AnchorCell = {0, 0};
    m_ActiveCell = {0, 0};
}

- (void)clampOrClearSelection
{
    const uint64_t rows = m_Owner.displayRowCountInternal;
    const size_t cols = m_ColWidths.size();
    if( rows == 0 || cols == 0 ) {
        m_HasSelection = false;
        m_AnchorCell = {0, 0};
        m_ActiveCell = {0, 0};
        return;
    }
    if( m_HasSelection && (m_AnchorCell.row >= rows || m_ActiveCell.row >= rows || m_AnchorCell.col >= cols ||
                           m_ActiveCell.col >= cols) ) {
        m_HasSelection = false;
        m_AnchorCell = {0, 0};
        m_ActiveCell = {0, 0};
        return;
    }
    if( !m_HasSelection ) {
        m_AnchorCell = {0, 0};
        m_ActiveCell = {0, 0};
    }
}

- (void)reloadGeometryForDocument
{
    const auto doc = m_Owner.currentDocument;
    if( !doc ) {
        m_ColWidths.clear();
        m_ColOffsets.assign(1, 0.0);
        [self clampOrClearSelection];
        [self updateGutterWidth];
        [self clampScrollAndSyncScrollbars];
        [self setNeedsDisplay:true];
        return;
    }

    const size_t col_count = doc->ColumnCount();
    const size_t prev_count = m_ColWidths.size();
    if( col_count > prev_count ) {
        m_ColWidths.resize(col_count);
        for( size_t c = prev_count; c < col_count; ++c ) {
            const double sampled = static_cast<double>(doc->SampledColumnChars(c));
            const double w = sampled * static_cast<double>(m_CharWidth) + 24.0;
            m_ColWidths[c] = std::clamp(std::ceil(w),
                                        static_cast<double>(nc::viewer::table_view_detail::kDefaultMinSampleWidth),
                                        static_cast<double>(nc::viewer::table_view_detail::kDefaultMaxSampleWidth));
        }
    }
    else if( col_count < prev_count ) {
        m_ColWidths.resize(col_count);
    }

    [self rebuildColumnOffsets];
    [self clampOrClearSelection];
    [self updateGutterWidth];
    [self clampScrollAndSyncScrollbars];
    [self setNeedsDisplay:true];
}

- (void)resetScrollAndSelection
{
    m_TopRow = 0;
    m_SubRowY = 0.0;
    m_ScrollX = 0.0;
    m_ColWidths.clear();
    m_ColOffsets.assign(1, 0.0);
    m_HasSelection = false;
    m_AnchorCell = {0, 0};
    m_ActiveCell = {0, 0};
    m_DragMode = DragMode::None;
    m_CTLineCache.Clear();
    [self reloadGeometryForDocument];
    [m_Owner canvasDidSelectionChange];
}

- (void)setFreezeFirstColumn:(bool)_freeze
{
    if( m_FreezeFirstColumn == _freeze )
        return;
    m_FreezeFirstColumn = _freeze;
    [self clampScrollAndSyncScrollbars];
    [self setNeedsDisplay:true];
}

- (double)frozenCol0Width
{
    return (m_FreezeFirstColumn && m_ColWidths.size() > 1) ? m_ColWidths[0] : 0.0;
}

- (double)scrollableOriginX
{
    return static_cast<double>(m_GutterWidth) + [self frozenCol0Width];
}

- (double)scrollableTotalWidth
{
    if( m_ColOffsets.empty() )
        return 0.0;
    const double total = m_ColOffsets.back();
    return std::max(0.0, total - [self frozenCol0Width]);
}

- (double)dataViewportHeight
{
    return std::max(0.0,
                    static_cast<double>(self.bounds.size.height) -
                        static_cast<double>(nc::viewer::table_view_detail::kHeaderHeight));
}

- (double)scrollableViewportWidth
{
    return std::max(0.0, static_cast<double>(self.bounds.size.width) - [self scrollableOriginX]);
}

- (double)maxScrollY
{
    const uint64_t rows = m_Owner.displayRowCountInternal;
    const double total_h = static_cast<double>(rows) * static_cast<double>(m_RowHeight);
    return std::max(0.0, total_h - [self dataViewportHeight]);
}

- (double)maxScrollX
{
    return std::max(0.0, [self scrollableTotalWidth] - [self scrollableViewportWidth]);
}

- (double)currentScrollY
{
    return static_cast<double>(m_TopRow) * static_cast<double>(m_RowHeight) + m_SubRowY;
}

- (void)setScrollYAbsolute:(double)_y
{
    const double max_y = [self maxScrollY];
    const double clamped = std::clamp(_y, 0.0, max_y);
    const double rh = static_cast<double>(m_RowHeight);
    const uint64_t row = static_cast<uint64_t>(std::floor(clamped / rh));
    const double sub = clamped - static_cast<double>(row) * rh;
    m_TopRow = row;
    m_SubRowY = std::clamp(sub, 0.0, rh - 0.001);
}

- (void)clampScrollAndSyncScrollbars
{
    [self setScrollYAbsolute:[self currentScrollY]];
    m_ScrollX = std::clamp(m_ScrollX, 0.0, [self maxScrollX]);

    const uint64_t rows = m_Owner.displayRowCountInternal;
    const double total_h = static_cast<double>(rows) * static_cast<double>(m_RowHeight);
    const double vis_h = [self dataViewportHeight];
    const double max_y = [self maxScrollY];
    const double v_prop = (total_h > 0.5) ? std::clamp(vis_h / total_h, 0.0, 1.0) : 1.0;
    const double v_frac = (max_y > 0.5) ? std::clamp([self currentScrollY] / max_y, 0.0, 1.0) : 0.0;
    const bool v_was_hidden = m_VerticalScroller.isHidden;
    const bool v_hidden = (vis_h <= 0.5) || (v_prop >= 1.0 - 1e-4);
    m_VerticalScroller.hidden = v_hidden;
    [m_VerticalScroller updateProportion:static_cast<CGFloat>(v_prop) fraction:static_cast<CGFloat>(v_frac)];
    if( v_was_hidden && !v_hidden && self.window != nil )
        [m_VerticalScroller flashScroller];

    const double total_w = [self scrollableTotalWidth];
    const double vis_w = [self scrollableViewportWidth];
    const double max_x = [self maxScrollX];
    const double h_prop = (total_w > 0.5) ? std::clamp(vis_w / total_w, 0.0, 1.0) : 1.0;
    const double h_frac = (max_x > 0.5) ? std::clamp(m_ScrollX / max_x, 0.0, 1.0) : 0.0;
    const bool h_was_hidden = m_HorizontalScroller.isHidden;
    const bool h_hidden = (vis_w <= 0.5) || (h_prop >= 1.0 - 1e-4);
    m_HorizontalScroller.hidden = h_hidden;
    [m_HorizontalScroller updateProportion:static_cast<CGFloat>(h_prop) fraction:static_cast<CGFloat>(h_frac)];
    if( h_was_hidden && !h_hidden && self.window != nil )
        [m_HorizontalScroller flashScroller];
}

- (void)scrollToVerticalFraction:(double)_fraction
{
    const double clamped = std::clamp(_fraction, 0.0, 1.0);
    [self setScrollYAbsolute:clamped * [self maxScrollY]];
    [self clampScrollAndSyncScrollbars];
    [m_Owner canvasDidScroll];
    [self setNeedsDisplay:true];
}

- (void)scrollToHorizontalFraction:(double)_fraction
{
    const double clamped = std::clamp(_fraction, 0.0, 1.0);
    m_ScrollX = clamped * [self maxScrollX];
    [self clampScrollAndSyncScrollbars];
    [m_Owner canvasDidScroll];
    [self setNeedsDisplay:true];
}

- (void)scrollToDisplayRow:(uint64_t)_display_row
{
    const uint64_t rows = m_Owner.displayRowCountInternal;
    if( rows == 0 )
        return;
    const uint64_t clamped = std::min(_display_row, rows - 1);
    [self setScrollYAbsolute:static_cast<double>(clamped) * static_cast<double>(m_RowHeight)];
    [self clampScrollAndSyncScrollbars];
    [m_Owner canvasDidScroll];
    [self setNeedsDisplay:true];
}

- (void)scrollCellIntoView:(nc::viewer::TableCellCoord)_cell
{
    const uint64_t rows = m_Owner.displayRowCountInternal;
    if( rows == 0 || m_ColWidths.empty() )
        return;
    const uint64_t r = std::min(_cell.row, rows - 1);
    const size_t c = std::min(_cell.col, m_ColWidths.size() - 1);

    const double rh = static_cast<double>(m_RowHeight);
    const double cell_top = static_cast<double>(r) * rh;
    const double cell_bot = cell_top + rh;
    const double cur_y = [self currentScrollY];
    const double vis_h = [self dataViewportHeight];
    if( cell_top < cur_y )
        [self setScrollYAbsolute:cell_top];
    else if( cell_bot > cur_y + vis_h && vis_h > rh )
        [self setScrollYAbsolute:cell_bot - vis_h];

    const bool frozen_c0 = (m_FreezeFirstColumn && m_ColWidths.size() > 1 && c == 0);
    if( !frozen_c0 ) {
        const double col_left = m_ColOffsets[c] - [self frozenCol0Width];
        const double col_right = col_left + m_ColWidths[c];
        const double vis_w = [self scrollableViewportWidth];
        if( col_left < m_ScrollX )
            m_ScrollX = col_left;
        else if( col_right > m_ScrollX + vis_w && vis_w > 10.0 )
            m_ScrollX = col_right - vis_w;
    }

    [self clampScrollAndSyncScrollbars];
    [m_Owner canvasDidScroll];
    [self setNeedsDisplay:true];
}

- (double)columnWidthAt:(size_t)_col
{
    return (_col < m_ColWidths.size()) ? m_ColWidths[_col] : 0.0;
}

- (void)autoFitColumn:(size_t)_col
{
    const auto doc = m_Owner.currentDocument;
    if( !doc || _col >= m_ColWidths.size() )
        return;

    NSDictionary *const header_attrs = @{NSFontAttributeName: m_HeaderFont};
    NSDictionary *const cell_attrs = @{NSFontAttributeName: m_Font};

    NSString *const header_str = [NSString stringWithUTF8StdString:doc->ColumnHeader(_col)] ?: @"";
    double best = static_cast<double>([header_str sizeWithAttributes:header_attrs].width) + 28.0;

    const uint64_t total_rows = m_Owner.displayRowCountInternal;
    const uint64_t vis_count =
        static_cast<uint64_t>(std::ceil([self dataViewportHeight] / static_cast<double>(m_RowHeight))) + 2;
    const uint64_t end_row = std::min<uint64_t>(total_rows, m_TopRow + std::max<uint64_t>(vis_count, 50));

    for( uint64_t dr = m_TopRow; dr < end_row; ++dr ) {
        const auto row = doc->GetDataRow([m_Owner dataRowForDisplayRow:dr]);
        if( !row || _col >= row->cells.size() )
            continue;
        const auto disp = nc::viewer::table_view_detail::PrepareSingleLineDisplayText(row->cells[_col]);
        const double w = static_cast<double>([disp.ns_text sizeWithAttributes:cell_attrs].width) +
                         static_cast<double>(nc::viewer::table_view_detail::kCellHorizPadding) * 2.0 + 6.0;
        if( w > best )
            best = w;
    }

    m_ColWidths[_col] = std::clamp(std::ceil(best),
                                   static_cast<double>(nc::viewer::table_view_detail::kAutoFitMinWidth),
                                   static_cast<double>(nc::viewer::table_view_detail::kAutoFitMaxWidth));
    [self rebuildColumnOffsets];
    [self clampScrollAndSyncScrollbars];
    [self setNeedsDisplay:true];
}

- (void)selectCell:(nc::viewer::TableCellCoord)_cell
{
    if( const auto doc = m_Owner.currentDocument; doc && m_ColWidths.size() < doc->ColumnCount() )
        [self reloadGeometryForDocument];
    const uint64_t rows = m_Owner.displayRowCountInternal;
    if( rows == 0 || m_ColWidths.empty() ) {
        m_HasSelection = false;
        [m_Owner canvasDidSelectionChange];
        [self setNeedsDisplay:true];
        return;
    }
    const nc::viewer::TableCellCoord clamped{std::min(_cell.row, rows - 1),
                                             std::min(_cell.col, m_ColWidths.size() - 1)};
    m_HasSelection = true;
    m_AnchorCell = clamped;
    m_ActiveCell = clamped;
    [self scrollCellIntoView:clamped];
    [m_Owner canvasDidSelectionChange];
    [self setNeedsDisplay:true];
}

- (void)selectRangeFrom:(nc::viewer::TableCellCoord)_from to:(nc::viewer::TableCellCoord)_to
{
    if( const auto doc = m_Owner.currentDocument; doc && m_ColWidths.size() < doc->ColumnCount() )
        [self reloadGeometryForDocument];
    const uint64_t rows = m_Owner.displayRowCountInternal;
    if( rows == 0 || m_ColWidths.empty() ) {
        m_HasSelection = false;
        [m_Owner canvasDidSelectionChange];
        [self setNeedsDisplay:true];
        return;
    }
    m_HasSelection = true;
    m_AnchorCell = {std::min(_from.row, rows - 1), std::min(_from.col, m_ColWidths.size() - 1)};
    m_ActiveCell = {std::min(_to.row, rows - 1), std::min(_to.col, m_ColWidths.size() - 1)};
    [self scrollCellIntoView:m_ActiveCell];
    [m_Owner canvasDidSelectionChange];
    [self setNeedsDisplay:true];
}

- (bool)isCellTextTruncatedAtRow:(uint64_t)_display_row col:(size_t)_col
{
    const auto doc = m_Owner.currentDocument;
    if( !doc || _display_row >= m_Owner.displayRowCountInternal || _col >= m_ColWidths.size() )
        return false;
    const auto row = doc->GetDataRow([m_Owner dataRowForDisplayRow:_display_row]);
    if( !row || _col >= row->cells.size() )
        return false;
    const std::string &raw = row->cells[_col];
    if( raw.empty() )
        return false;
    if( row->truncated || raw.find('\n') != std::string::npos || raw.find('\r') != std::string::npos )
        return true;
    const auto disp = nc::viewer::table_view_detail::PrepareSingleLineDisplayText(raw);
    if( disp.length_capped )
        return true;
    NSDictionary *const attrs = @{NSFontAttributeName: m_Font};
    const double text_w = static_cast<double>([disp.ns_text sizeWithAttributes:attrs].width);
    const double inner_w =
        std::max(0.0, m_ColWidths[_col] - static_cast<double>(nc::viewer::table_view_detail::kCellHorizPadding) * 2.0);
    return text_w > inner_w + 0.5;
}

// Hit-testing helpers (in flipped canvas coordinates).
- (std::optional<size_t>)hitTestHeaderResizeColumnAtPoint:(NSPoint)_pt
{
    if( _pt.y < 0.0 || _pt.y > nc::viewer::table_view_detail::kHeaderHeight || m_ColWidths.empty() )
        return std::nullopt;

    const double margin = static_cast<double>(nc::viewer::table_view_detail::kResizeHitMargin);
    const double x = static_cast<double>(_pt.x);

    if( m_FreezeFirstColumn && m_ColWidths.size() > 1 ) {
        const double edge0 = static_cast<double>(m_GutterWidth) + m_ColWidths[0];
        if( std::abs(x - edge0) <= margin )
            return size_t{0};
    }

    const double scroll_origin = [self scrollableOriginX];
    if( x < scroll_origin - margin )
        return std::nullopt;

    const double doc_x = (x - scroll_origin) + m_ScrollX + [self frozenCol0Width];
    const size_t first_col = (m_FreezeFirstColumn && m_ColWidths.size() > 1) ? 1 : 0;
    const auto it = std::lower_bound(
        m_ColOffsets.begin() + static_cast<ptrdiff_t>(first_col + 1), m_ColOffsets.end(), doc_x - margin);
    if( it != m_ColOffsets.end() ) {
        const size_t idx = static_cast<size_t>(it - m_ColOffsets.begin());
        if( idx >= first_col + 1 && std::abs(*it - doc_x) <= margin )
            return idx - 1;
    }
    return std::nullopt;
}

- (std::optional<size_t>)columnAtCanvasX:(double)_x
{
    if( m_ColWidths.empty() || _x < static_cast<double>(m_GutterWidth) )
        return std::nullopt;

    if( m_FreezeFirstColumn && m_ColWidths.size() > 1 ) {
        const double frozen_end = static_cast<double>(m_GutterWidth) + m_ColWidths[0];
        if( _x < frozen_end )
            return size_t{0};
    }

    const double scroll_origin = [self scrollableOriginX];
    if( _x < scroll_origin )
        return std::nullopt;

    const double doc_x = (_x - scroll_origin) + m_ScrollX + [self frozenCol0Width];
    if( doc_x < 0.0 || doc_x >= m_ColOffsets.back() )
        return std::nullopt;

    const auto it = std::upper_bound(m_ColOffsets.begin(), m_ColOffsets.end(), doc_x);
    if( it == m_ColOffsets.begin() )
        return std::nullopt;
    const size_t col = static_cast<size_t>((it - m_ColOffsets.begin()) - 1);
    return (col < m_ColWidths.size()) ? std::optional<size_t>{col} : std::nullopt;
}

- (std::optional<uint64_t>)displayRowAtCanvasY:(double)_y
{
    const uint64_t total = m_Owner.displayRowCountInternal;
    if( total == 0 || _y < static_cast<double>(nc::viewer::table_view_detail::kHeaderHeight) )
        return std::nullopt;
    const double rel_y =
        (_y - static_cast<double>(nc::viewer::table_view_detail::kHeaderHeight)) + [self currentScrollY];
    if( rel_y < 0.0 )
        return std::nullopt;
    const uint64_t r = static_cast<uint64_t>(std::floor(rel_y / static_cast<double>(m_RowHeight)));
    return (r < total) ? std::optional<uint64_t>{r} : std::nullopt;
}

- (void)scrollWheel:(NSEvent *)_event
{
    double dx = 0.0;
    double dy = 0.0;
    if( _event.hasPreciseScrollingDeltas ) {
        dx = -static_cast<double>(_event.scrollingDeltaX);
        dy = -static_cast<double>(_event.scrollingDeltaY);
    }
    else {
        const double step = static_cast<double>(m_RowHeight) * 3.0;
        dx = -static_cast<double>(_event.scrollingDeltaX) * 40.0;
        dy = -static_cast<double>(_event.scrollingDeltaY) * step;
    }

    if( (_event.modifierFlags & NSEventModifierFlagShift) != 0 && std::abs(dx) < 0.01 && std::abs(dy) > 0.01 ) {
        dx = dy;
        dy = 0.0;
    }

    bool changed = false;
    if( std::abs(dy) > 0.01 ) {
        const double before = [self currentScrollY];
        [self setScrollYAbsolute:before + dy];
        if( std::abs([self currentScrollY] - before) > 0.01 )
            changed = true;
    }
    if( std::abs(dx) > 0.01 ) {
        const double before = m_ScrollX;
        m_ScrollX = std::clamp(m_ScrollX + dx, 0.0, [self maxScrollX]);
        if( std::abs(m_ScrollX - before) > 0.01 )
            changed = true;
    }

    if( changed ) {
        [self clampScrollAndSyncScrollbars];
        [m_Owner canvasDidScroll];
        [self setNeedsDisplay:true];
    }

    if( std::abs(dy) > 0.01 && !m_VerticalScroller.isHidden )
        [m_VerticalScroller flashScroller];
    if( std::abs(dx) > 0.01 && !m_HorizontalScroller.isHidden )
        [m_HorizontalScroller flashScroller];
}

- (void)mouseMoved:(NSEvent *)_event
{
    const NSPoint pt = [self convertPoint:_event.locationInWindow fromView:nil];
    const bool over_resize = [self hitTestHeaderResizeColumnAtPoint:pt].has_value();
    if( over_resize && !m_ResizeCursorActive ) {
        [NSCursor.resizeLeftRightCursor set];
        m_ResizeCursorActive = true;
    }
    else if( !over_resize && m_ResizeCursorActive ) {
        [NSCursor.arrowCursor set];
        m_ResizeCursorActive = false;
    }
}

- (void)mouseExited:(NSEvent *) [[maybe_unused]] _event
{
    if( m_ResizeCursorActive ) {
        [NSCursor.arrowCursor set];
        m_ResizeCursorActive = false;
    }
}

- (void)mouseDown:(NSEvent *)_event
{
    [self.window makeFirstResponder:self];
    const NSPoint pt = [self convertPoint:_event.locationInWindow fromView:nil];

    // 1. Header resize handle (drag or double-click auto-fit).
    if( const auto resize_col = [self hitTestHeaderResizeColumnAtPoint:pt] ) {
        if( _event.clickCount == 2 ) {
            [self autoFitColumn:*resize_col];
            return;
        }
        m_DragMode = DragMode::ResizeColumn;
        m_ResizingCol = *resize_col;
        m_ResizeStartX = pt.x;
        m_ResizeStartWidth = m_ColWidths[*resize_col];
        return;
    }

    // 2. Header column click -> sort (or corner click -> select all).
    if( pt.y < nc::viewer::table_view_detail::kHeaderHeight ) {
        if( pt.x < m_GutterWidth ) {
            [self selectAll:nil];
            return;
        }
        if( const auto col = [self columnAtCanvasX:static_cast<double>(pt.x)] ) {
            [m_Owner canvasDidClickHeaderColumn:*col];
        }
        return;
    }

    // 3. Gutter click -> select full row(s).
    const auto hit_row = [self displayRowAtCanvasY:static_cast<double>(pt.y)];
    if( !hit_row || m_ColWidths.empty() )
        return;

    [self clampOrClearSelection];
    const bool shift = (_event.modifierFlags & NSEventModifierFlagShift) != 0;
    if( pt.x < m_GutterWidth ) {
        m_DragMode = DragMode::SelectRows;
        if( shift && m_HasSelection ) {
            m_AnchorCell.col = 0;
            m_ActiveCell = {*hit_row, m_ColWidths.size() - 1};
        }
        else {
            m_HasSelection = true;
            m_AnchorCell = {*hit_row, 0};
            m_ActiveCell = {*hit_row, m_ColWidths.size() - 1};
        }
        [m_Owner canvasDidSelectionChange];
        [self setNeedsDisplay:true];
        return;
    }

    // 4. Data cell click -> select cell or extend range.
    const auto hit_col = [self columnAtCanvasX:static_cast<double>(pt.x)];
    if( !hit_col )
        return;

    m_DragMode = DragMode::SelectCells;
    if( shift && m_HasSelection ) {
        m_ActiveCell = {*hit_row, *hit_col};
    }
    else {
        m_HasSelection = true;
        m_AnchorCell = {*hit_row, *hit_col};
        m_ActiveCell = {*hit_row, *hit_col};
    }
    [m_Owner canvasDidSelectionChange];
    [self setNeedsDisplay:true];
}

- (void)mouseDragged:(NSEvent *)_event
{
    const NSPoint pt = [self convertPoint:_event.locationInWindow fromView:nil];
    if( m_DragMode == DragMode::ResizeColumn ) {
        if( m_ResizingCol < m_ColWidths.size() ) {
            const double delta = static_cast<double>(pt.x - m_ResizeStartX);
            m_ColWidths[m_ResizingCol] = std::clamp(m_ResizeStartWidth + delta,
                                                    static_cast<double>(nc::viewer::table_view_detail::kMinColWidth),
                                                    static_cast<double>(nc::viewer::table_view_detail::kMaxColWidth));
            [self rebuildColumnOffsets];
            [self clampScrollAndSyncScrollbars];
            [self setNeedsDisplay:true];
        }
        return;
    }

    const uint64_t total_rows = m_Owner.displayRowCountInternal;
    if( total_rows == 0 || m_ColWidths.empty() )
        return;

    const NSRect bounds = self.bounds;
    const double min_y = static_cast<double>(nc::viewer::table_view_detail::kHeaderHeight);
    const double max_y = std::max(min_y, static_cast<double>(bounds.size.height) - 1.0);
    const double clamped_y = std::clamp(static_cast<double>(pt.y), min_y, max_y);
    const auto row = [self displayRowAtCanvasY:clamped_y].value_or(total_rows - 1);

    if( m_DragMode == DragMode::SelectRows ) {
        m_ActiveCell = {row, m_ColWidths.size() - 1};
        [self scrollCellIntoView:m_ActiveCell];
        [m_Owner canvasDidSelectionChange];
        [self setNeedsDisplay:true];
        return;
    }

    if( m_DragMode == DragMode::SelectCells ) {
        const double min_x = static_cast<double>(m_GutterWidth) + 1.0;
        const double max_x = std::max(min_x, static_cast<double>(bounds.size.width) - 1.0);
        const double clamped_x = std::clamp(static_cast<double>(pt.x), min_x, max_x);
        const size_t col = [self columnAtCanvasX:clamped_x].value_or(m_ColWidths.size() - 1);
        m_ActiveCell = {row, col};
        [self scrollCellIntoView:m_ActiveCell];
        [m_Owner canvasDidSelectionChange];
        [self setNeedsDisplay:true];
    }
}

- (void)mouseUp:(NSEvent *) [[maybe_unused]] _event
{
    m_DragMode = DragMode::None;
}

- (void)keyDown:(NSEvent *)_event
{
    const uint64_t rows = m_Owner.displayRowCountInternal;
    const size_t cols = m_ColWidths.size();
    NSString *const chars = _event.charactersIgnoringModifiers;
    if( chars.length == 0 ) {
        [super keyDown:_event];
        return;
    }

    const unichar ch = [chars characterAtIndex:0];
    const NSEventModifierFlags mods = _event.modifierFlags;
    const bool shift = (mods & NSEventModifierFlagShift) != 0;
    const bool cmd = (mods & NSEventModifierFlagCommand) != 0;

    if( rows == 0 || cols == 0 ) {
        [super keyDown:_event];
        return;
    }

    auto move_to = [&](uint64_t _nr, size_t _nc) {
        if( !m_HasSelection ) {
            m_HasSelection = true;
            m_AnchorCell = {_nr, _nc};
            m_ActiveCell = {_nr, _nc};
        }
        else if( shift ) {
            m_ActiveCell = {_nr, _nc};
        }
        else {
            m_AnchorCell = {_nr, _nc};
            m_ActiveCell = {_nr, _nc};
        }
        [self scrollCellIntoView:m_ActiveCell];
        [m_Owner canvasDidSelectionChange];
        [self setNeedsDisplay:true];
    };

    const bool valid_selection = m_HasSelection && m_ActiveCell.row < rows && m_ActiveCell.col < cols &&
                                 m_AnchorCell.row < rows && m_AnchorCell.col < cols;
    if( m_HasSelection && !valid_selection )
        [self clampOrClearSelection];
    const uint64_t cur_r = valid_selection ? m_ActiveCell.row : std::min(m_TopRow, rows - 1);
    const size_t cur_c = valid_selection ? m_ActiveCell.col : 0;
    const uint64_t page_rows = std::max<uint64_t>(
        1, static_cast<uint64_t>(std::floor([self dataViewportHeight] / static_cast<double>(m_RowHeight))));

    switch( ch ) {
        case NSUpArrowFunctionKey:
            move_to(cmd ? 0 : (cur_r > 0 ? cur_r - 1 : 0), cur_c);
            return;
        case NSDownArrowFunctionKey:
            move_to(cmd ? (rows - 1) : std::min(cur_r + 1, rows - 1), cur_c);
            return;
        case NSLeftArrowFunctionKey:
            move_to(cur_r, cmd ? 0 : (cur_c > 0 ? cur_c - 1 : 0));
            return;
        case NSRightArrowFunctionKey:
            move_to(cur_r, cmd ? (cols - 1) : std::min(cur_c + 1, cols - 1));
            return;
        case NSTabCharacter:
            move_to(cur_r, std::min(cur_c + 1, cols - 1));
            return;
        case NSBackTabCharacter:
            move_to(cur_r, cur_c > 0 ? cur_c - 1 : 0);
            return;
        case NSPageUpFunctionKey:
            move_to(cur_r > page_rows ? (cur_r - page_rows) : 0, cur_c);
            return;
        case NSPageDownFunctionKey:
            move_to(std::min(cur_r + page_rows, rows - 1), cur_c);
            return;
        case NSHomeFunctionKey:
            move_to(0, 0);
            return;
        case NSEndFunctionKey:
            move_to(rows - 1, cur_c);
            return;
        default:
            break;
    }

    [super keyDown:_event];
}

- (void)selectAll:(id) [[maybe_unused]] _sender
{
    const uint64_t rows = m_Owner.displayRowCountInternal;
    if( rows == 0 || m_ColWidths.empty() )
        return;
    m_HasSelection = true;
    m_AnchorCell = {0, 0};
    m_ActiveCell = {rows - 1, m_ColWidths.size() - 1};
    [m_Owner canvasDidSelectionChange];
    [self setNeedsDisplay:true];
}

- (std::vector<std::vector<std::string>>)gatherSelectedRowsCapped
{
    std::vector<std::vector<std::string>> out;
    const auto doc = m_Owner.currentDocument;
    const uint64_t total_rows = m_Owner.displayRowCountInternal;
    const size_t total_cols = m_ColWidths.size();
    if( !doc || !m_HasSelection || total_rows == 0 || total_cols == 0 )
        return out;

    const uint64_t max_row = total_rows - 1;
    const size_t max_col = total_cols - 1;
    const uint64_t r0 = std::min(std::min(m_AnchorCell.row, m_ActiveCell.row), max_row);
    const uint64_t r1 = std::min(std::max(m_AnchorCell.row, m_ActiveCell.row), max_row);
    const size_t c0 = std::min(std::min(m_AnchorCell.col, m_ActiveCell.col), max_col);
    const size_t c1 = std::min(std::max(m_AnchorCell.col, m_ActiveCell.col), max_col);
    if( r0 > r1 || c0 > c1 )
        return out;

    const size_t sel_cols = c1 - c0 + 1;
    const uint64_t max_rows =
        std::max<uint64_t>(1, nc::viewer::table_view_detail::kMaxCopyCells / std::max<size_t>(1, sel_cols));
    const uint64_t actual_r1 = std::min(r1, r0 + max_rows - 1);
    if( actual_r1 < r0 )
        return out;

    out.reserve(static_cast<size_t>(actual_r1 - r0 + 1));
    for( uint64_t dr = r0; dr <= actual_r1; ++dr ) {
        const uint64_t data_row = [m_Owner dataRowForDisplayRow:dr];
        const auto row = doc->GetDataRow(data_row);
        std::vector<std::string> line;
        line.reserve(sel_cols);
        for( size_t c = c0; c <= c1; ++c ) {
            if( r0 == r1 && c0 == c1 )
                line.push_back(doc->GetFullCellText(data_row, c));
            else if( row && c < row->cells.size() )
                line.push_back(row->cells[c]);
            else
                line.emplace_back();
        }
        out.push_back(std::move(line));
    }
    return out;
}

- (NSString *)copySelectionAsTSVString
{
    const auto rows = [self gatherSelectedRowsCapped];
    if( rows.empty() )
        return @"";
    if( rows.size() == 1 && rows[0].size() == 1 )
        return [NSString stringWithUTF8StdString:rows[0][0]] ?: @"";
    return [NSString stringWithUTF8StdString:nc::viewer::FormatRowsAsTSV(rows)] ?: @"";
}

- (NSString *)copySelectionAsCSVString
{
    const auto rows = [self gatherSelectedRowsCapped];
    if( rows.empty() )
        return @"";
    const auto doc = m_Owner.currentDocument;
    const char delim = doc ? doc->Dialect().delimiter : ',';
    return [NSString stringWithUTF8StdString:nc::viewer::FormatRowsAsCSV(rows, delim)] ?: @"";
}

- (void)writeStringToPasteboard:(NSString *)_text
{
    if( _text == nil )
        return;
    NSPasteboard *const pb = NSPasteboard.generalPasteboard;
    [pb clearContents];
    [pb setString:_text forType:NSPasteboardTypeString];
}

- (void)copy:(id) [[maybe_unused]] _sender
{
    if( !m_HasSelection )
        return;
    [self writeStringToPasteboard:[self copySelectionAsTSVString]];
}

- (NSMenu *)menuForEvent:(NSEvent *)_event
{
    using namespace nc::viewer;
    const NSPoint pt = [self convertPoint:_event.locationInWindow fromView:nil];
    const auto col = [self columnAtCanvasX:static_cast<double>(pt.x)];
    const auto row = [self displayRowAtCanvasY:static_cast<double>(pt.y)];

    if( row && col ) {
        const uint64_t r0 = std::min(m_AnchorCell.row, m_ActiveCell.row);
        const uint64_t r1 = std::max(m_AnchorCell.row, m_ActiveCell.row);
        const size_t c0 = std::min(m_AnchorCell.col, m_ActiveCell.col);
        const size_t c1 = std::max(m_AnchorCell.col, m_ActiveCell.col);
        const bool inside = m_HasSelection && (*row >= r0 && *row <= r1 && *col >= c0 && *col <= c1);
        if( !inside )
            [self selectCell:{*row, *col}];
    }

    NSMenu *const menu = [[NSMenu alloc] initWithTitle:@""];
    if( m_HasSelection ) {
        NSMenuItem *const copy_cell = [[NSMenuItem alloc] initWithTitle:localizable::TableMenuCopyCell()
                                                                 action:@selector(onMenuCopyCell:)
                                                          keyEquivalent:@""];
        copy_cell.target = self;
        [menu addItem:copy_cell];

        NSMenuItem *const copy_tsv = [[NSMenuItem alloc] initWithTitle:localizable::TableMenuCopySelectionTSV()
                                                                action:@selector(copy:)
                                                         keyEquivalent:@""];
        copy_tsv.target = self;
        [menu addItem:copy_tsv];

        NSMenuItem *const copy_csv = [[NSMenuItem alloc] initWithTitle:localizable::TableMenuCopySelectionCSV()
                                                                action:@selector(onMenuCopyCSV:)
                                                         keyEquivalent:@""];
        copy_csv.target = self;
        [menu addItem:copy_csv];

        NSMenuItem *const copy_row = [[NSMenuItem alloc] initWithTitle:localizable::TableMenuCopyRow()
                                                                action:@selector(onMenuCopyRow:)
                                                         keyEquivalent:@""];
        copy_row.target = self;
        [menu addItem:copy_row];
    }

    if( col ) {
        NSMenuItem *const copy_hdr = [[NSMenuItem alloc] initWithTitle:localizable::TableMenuCopyColumnHeader()
                                                                action:@selector(onMenuCopyHeader:)
                                                         keyEquivalent:@""];
        copy_hdr.target = self;
        copy_hdr.tag = static_cast<NSInteger>(*col);
        [menu addItem:copy_hdr];

        NSMenuItem *const autofit = [[NSMenuItem alloc] initWithTitle:localizable::TableMenuAutoFitColumn()
                                                               action:@selector(onMenuAutoFitColumn:)
                                                        keyEquivalent:@""];
        autofit.target = self;
        autofit.tag = static_cast<NSInteger>(*col);
        [menu addItem:autofit];
    }

    if( menu.numberOfItems > 0 )
        [menu addItem:NSMenuItem.separatorItem];

    NSMenuItem *const as_text = [[NSMenuItem alloc] initWithTitle:localizable::TableMenuViewAsText()
                                                           action:@selector(onMenuViewAsText:)
                                                    keyEquivalent:@""];
    as_text.target = self;
    [menu addItem:as_text];
    return menu;
}

- (void)onMenuCopyCell:(id) [[maybe_unused]] _sender
{
    const auto doc = m_Owner.currentDocument;
    if( !doc || !m_HasSelection || m_ActiveCell.row >= m_Owner.displayRowCountInternal ||
        m_ActiveCell.col >= m_ColWidths.size() )
        return;
    const std::string text = doc->GetFullCellText([m_Owner dataRowForDisplayRow:m_ActiveCell.row], m_ActiveCell.col);
    [self writeStringToPasteboard:[NSString stringWithUTF8StdString:text] ?: @""];
}

- (void)onMenuCopyCSV:(id) [[maybe_unused]] _sender
{
    [self writeStringToPasteboard:[self copySelectionAsCSVString]];
}

- (void)onMenuCopyRow:(id) [[maybe_unused]] _sender
{
    const auto doc = m_Owner.currentDocument;
    if( !doc || !m_HasSelection || m_ActiveCell.row >= m_Owner.displayRowCountInternal ||
        m_ActiveCell.col >= m_ColWidths.size() )
        return;
    const auto row = doc->GetDataRow([m_Owner dataRowForDisplayRow:m_ActiveCell.row]);
    if( !row )
        return;
    std::vector<std::vector<std::string>> rows{row->cells};
    [self writeStringToPasteboard:[NSString stringWithUTF8StdString:nc::viewer::FormatRowsAsTSV(rows)] ?: @""];
}

- (void)onMenuCopyHeader:(NSMenuItem *)_sender
{
    const auto doc = m_Owner.currentDocument;
    if( !doc || _sender.tag < 0 )
        return;
    const std::string hdr = doc->ColumnHeader(static_cast<size_t>(_sender.tag));
    [self writeStringToPasteboard:[NSString stringWithUTF8StdString:hdr] ?: @""];
}

- (void)onMenuAutoFitColumn:(NSMenuItem *)_sender
{
    if( _sender.tag >= 0 )
        [self autoFitColumn:static_cast<size_t>(_sender.tag)];
}

- (void)onMenuViewAsText:(id) [[maybe_unused]] _sender
{
    [m_Owner canvasRequestViewAsText];
}

// ============================================================================
// CoreText 2D Virtual Rendering
// ============================================================================
- (void)drawRect:(NSRect)_dirty_rect
{
    using namespace nc::viewer::table_view_detail;
    const CGContextRef ctx = NSGraphicsContext.currentContext.CGContext;
    if( ctx == nullptr )
        return;

    const NSRect bounds = self.bounds;
    const CGFloat scale = self.window ? std::max<CGFloat>(1.0, self.window.backingScaleFactor) : 2.0;
    const CGFloat hairline = 1.0 / scale;
    const auto &pal = m_Palette;

    CGContextSetFillColorWithColor(ctx, pal.bg.get());
    CGContextFillRect(ctx, _dirty_rect);

    const auto doc = m_Owner.currentDocument;
    const uint64_t total_rows = m_Owner.displayRowCountInternal;
    const size_t col_count = m_ColWidths.size();

    NSString *const empty_msg = m_Owner.emptyOrErrorMessage;
    if( !doc || total_rows == 0 || col_count == 0 ) {
        NSString *const msg = (empty_msg.length > 0) ? empty_msg : nc::viewer::localizable::TableStatusEmptyTitle();
        NSColor *const msg_color =
            pal.gutter_text ? [NSColor colorWithCGColor:pal.gutter_text.get()] : NSColor.secondaryLabelColor;
        NSDictionary *const msg_attrs = @{
            NSFontAttributeName: [NSFont systemFontOfSize:13.0 weight:NSFontWeightMedium],
            NSForegroundColorAttributeName: msg_color,
        };
        const NSSize sz = [msg sizeWithAttributes:msg_attrs];
        const NSPoint p = NSMakePoint(std::floor((bounds.size.width - sz.width) * 0.5),
                                      std::floor((bounds.size.height - sz.height) * 0.5));
        [msg drawAtPoint:p withAttributes:msg_attrs];
        return;
    }

    const CGFloat rh = m_RowHeight;
    const double cur_scroll_y = [self currentScrollY];
    const double data_dirty_top =
        std::max(0.0, static_cast<double>(_dirty_rect.origin.y) - static_cast<double>(kHeaderHeight));
    const double data_dirty_bot =
        std::max(0.0, static_cast<double>(NSMaxY(_dirty_rect)) - static_cast<double>(kHeaderHeight));
    const uint64_t first_row =
        static_cast<uint64_t>(std::floor((cur_scroll_y + data_dirty_top) / static_cast<double>(rh)));
    const uint64_t last_row_excl = std::min<uint64_t>(
        total_rows, static_cast<uint64_t>(std::ceil((cur_scroll_y + data_dirty_bot) / static_cast<double>(rh))) + 1);

    const bool freeze_c0 = (m_FreezeFirstColumn && col_count > 1);
    const double scroll_origin_x = [self scrollableOriginX];
    const double frozen_w = [self frozenCol0Width];
    const size_t scroll_first_col_idx = freeze_c0 ? 1 : 0;

    // Binary search visible scrollable columns in O(log C).
    const double vis_doc_x0 = m_ScrollX + frozen_w;
    const double vis_doc_x1 = vis_doc_x0 + std::max(0.0, static_cast<double>(bounds.size.width) - scroll_origin_x);
    size_t first_vis_col = col_count;
    size_t last_vis_col_excl = col_count;
    if( scroll_first_col_idx < col_count ) {
        auto it0 = std::upper_bound(
            m_ColOffsets.begin() + static_cast<ptrdiff_t>(scroll_first_col_idx), m_ColOffsets.end(), vis_doc_x0);
        first_vis_col = (it0 > m_ColOffsets.begin() + static_cast<ptrdiff_t>(scroll_first_col_idx))
                            ? static_cast<size_t>((it0 - m_ColOffsets.begin()) - 1)
                            : scroll_first_col_idx;
        auto it1 = std::lower_bound(
            m_ColOffsets.begin() + static_cast<ptrdiff_t>(first_vis_col), m_ColOffsets.end(), vis_doc_x1);
        last_vis_col_excl = std::min(col_count, static_cast<size_t>(it1 - m_ColOffsets.begin()));
    }

    // Snapshot IsColumnNumeric for visible columns once per frame (avoiding per-cell m_MetaMutex locks).
    const size_t vis_col_count = (last_vis_col_excl > first_vis_col) ? (last_vis_col_excl - first_vis_col) : 0;
    doc->CopyNumericColumns(first_vis_col, vis_col_count, m_VisibleColNumeric);
    const bool col0_numeric = freeze_c0 ? doc->IsColumnNumeric(0) : false;

    const uint64_t sel_r0 = std::min(m_AnchorCell.row, m_ActiveCell.row);
    const uint64_t sel_r1 = std::max(m_AnchorCell.row, m_ActiveCell.row);
    const size_t sel_c0 = std::min(m_AnchorCell.col, m_ActiveCell.col);
    const size_t sel_c1 = std::max(m_AnchorCell.col, m_ActiveCell.col);
    const bool has_search = m_Owner.hasActiveSearch;

    const CGAffineTransform text_flip = CGAffineTransformMake(1.0, 0.0, 0.0, -1.0, 0.0, 0.0);
    CGContextSetTextDrawingMode(ctx, kCGTextFill);
    CGContextSetShouldSmoothFonts(ctx, true);
    CGContextSetShouldAntialias(ctx, true);

    auto draw_cell = [&](uint64_t _dr,
                         size_t _col,
                         bool _is_numeric,
                         const std::shared_ptr<const nc::viewer::TableRow> &_row,
                         CGFloat _x,
                         CGFloat _y,
                         CGFloat _w,
                         TableGlyphBatch &_batch) {
        const NSRect cell_rect = NSMakeRect(_x, _y, _w, rh);
        if( m_HasSelection && _dr >= sel_r0 && _dr <= sel_r1 && _col >= sel_c0 && _col <= sel_c1 ) {
            CGContextSetFillColorWithColor(ctx, pal.sel_fill.get());
            CGContextFillRect(ctx, cell_rect);
        }

        if( _row && _col < _row->cells.size() && !_row->cells[_col].empty() ) {
            const std::string &cell_str = _row->cells[_col];
            std::optional<nc::viewer::TableCellMatchRange> active_range;
            m_MatchScratch.clear();
            if( has_search ) {
                [m_Owner fillSearchMatchesForDisplayRow:_dr
                                                    col:_col
                                               cellUTF8:cell_str
                                             outMatches:m_MatchScratch
                                            activeMatch:active_range];
            }
            const nc::viewer::TableCellMatchRange *const active_ptr = active_range ? &(*active_range) : nullptr;
            const std::vector<nc::viewer::TableCellMatchRange> *const matches_ptr =
                m_MatchScratch.empty() ? nullptr : &m_MatchScratch;
            const NSRect text_rect =
                NSMakeRect(_x + kCellHorizPadding, _y, std::max<CGFloat>(0.0, _w - kCellHorizPadding * 2.0), rh);

            if( !TryEnqueueASCIICell(ctx,
                                     m_GlyphAtlas,
                                     pal,
                                     _batch,
                                     cell_str,
                                     m_Ascent,
                                     m_Descent,
                                     text_rect,
                                     _is_numeric,
                                     matches_ptr,
                                     active_ptr) ) {
                const auto disp = PrepareSingleLineDisplayText(cell_str, matches_ptr, active_ptr, false);
                DrawCachedCoreTextCell(ctx,
                                       m_CTLineCache,
                                       pal,
                                       CellStyleKind::Data,
                                       disp.utf8_display,
                                       m_Ascent,
                                       m_Descent,
                                       text_rect,
                                       _is_numeric,
                                       disp.display_matches.empty() ? nullptr : &disp.display_matches);
            }
        }
    };

    // --- 1. Draw data area (clipped below header) ---
    CGContextSaveGState(ctx);
    CGContextClipToRect(ctx, CGRectMake(0.0, kHeaderHeight, bounds.size.width, bounds.size.height - kHeaderHeight));

    // Fetch visible rows once for both scrollable and frozen columns.
    m_VisibleRowsBuf.clear();
    if( first_row < last_row_excl ) {
        m_VisibleRowsBuf.reserve(static_cast<size_t>(last_row_excl - first_row));
        for( uint64_t dr = first_row; dr < last_row_excl; ++dr ) {
            m_VisibleRowsBuf.push_back(doc->GetDataRow([m_Owner dataRowForDisplayRow:dr]));
        }
    }

    // Alternating row backgrounds across entire viewport width.
    CGContextSetFillColorWithColor(ctx, pal.alt_row_bg.get());
    for( uint64_t dr = first_row; dr < last_row_excl; ++dr ) {
        if( (dr & 1u) != 0 ) {
            const CGFloat y =
                kHeaderHeight + static_cast<CGFloat>(static_cast<double>(dr) * static_cast<double>(rh) - cur_scroll_y);
            CGContextFillRect(ctx, CGRectMake(0.0, y, bounds.size.width, rh));
        }
    }

    // Scrollable columns (clipped to [scroll_origin_x, width]).
    CGContextSaveGState(ctx);
    CGContextClipToRect(ctx,
                        CGRectMake(static_cast<CGFloat>(scroll_origin_x),
                                   kHeaderHeight,
                                   std::max<CGFloat>(0.0, bounds.size.width - static_cast<CGFloat>(scroll_origin_x)),
                                   bounds.size.height - kHeaderHeight));

    m_ScrollableGlyphBatch.clear();
    std::optional<NSRect> active_scrollable_rect;
    for( uint64_t dr = first_row; dr < last_row_excl; ++dr ) {
        const CGFloat y =
            kHeaderHeight + static_cast<CGFloat>(static_cast<double>(dr) * static_cast<double>(rh) - cur_scroll_y);
        const auto &row = m_VisibleRowsBuf[static_cast<size_t>(dr - first_row)];
        for( size_t c = first_vis_col; c < last_vis_col_excl; ++c ) {
            const CGFloat x = static_cast<CGFloat>(scroll_origin_x + (m_ColOffsets[c] - frozen_w) - m_ScrollX);
            const CGFloat w = static_cast<CGFloat>(m_ColWidths[c]);
            const bool is_num = m_VisibleColNumeric[c - first_vis_col] != 0;
            draw_cell(dr, c, is_num, row, x, y, w, m_ScrollableGlyphBatch);
            if( m_HasSelection && dr == m_ActiveCell.row && c == m_ActiveCell.col )
                active_scrollable_rect = NSMakeRect(x, y, w, rh);
        }
    }
    m_ScrollableGlyphBatch.flush(ctx, m_GlyphAtlas.font.get(), pal.text.get(), text_flip);

    // Horizontal & vertical gridlines for scrollable columns.
    CGContextSetFillColorWithColor(ctx, pal.grid.get());
    for( uint64_t dr = first_row; dr < last_row_excl; ++dr ) {
        const CGFloat y =
            kHeaderHeight + static_cast<CGFloat>(static_cast<double>(dr) * static_cast<double>(rh) - cur_scroll_y);
        CGContextFillRect(
            ctx, CGRectMake(static_cast<CGFloat>(scroll_origin_x), y + rh - hairline, bounds.size.width, hairline));
    }
    for( size_t c = first_vis_col; c < last_vis_col_excl; ++c ) {
        const CGFloat edge_x =
            static_cast<CGFloat>(scroll_origin_x + (m_ColOffsets[c + 1] - frozen_w) - m_ScrollX) - hairline;
        CGContextFillRect(ctx, CGRectMake(edge_x, kHeaderHeight, hairline, bounds.size.height - kHeaderHeight));
    }
    if( active_scrollable_rect ) {
        CGContextSetStrokeColorWithColor(ctx, pal.active_border.get());
        CGContextSetLineWidth(ctx, 1.5);
        CGContextStrokeRect(ctx, NSInsetRect(*active_scrollable_rect, 0.75, 0.75));
    }
    CGContextRestoreGState(ctx);

    // Frozen Column 0 (if enabled).
    if( freeze_c0 ) {
        const CGFloat fx = m_GutterWidth;
        const CGFloat fw = static_cast<CGFloat>(m_ColWidths[0]);
        m_FrozenGlyphBatch.clear();
        std::optional<NSRect> active_frozen_rect;
        for( uint64_t dr = first_row; dr < last_row_excl; ++dr ) {
            const CGFloat y =
                kHeaderHeight + static_cast<CGFloat>(static_cast<double>(dr) * static_cast<double>(rh) - cur_scroll_y);
            CGContextSetFillColorWithColor(ctx, ((dr & 1u) != 0 ? pal.alt_row_bg.get() : pal.bg.get()));
            CGContextFillRect(ctx, CGRectMake(fx, y, fw, rh));
            draw_cell(dr,
                      0,
                      col0_numeric,
                      m_VisibleRowsBuf[static_cast<size_t>(dr - first_row)],
                      fx,
                      y,
                      fw,
                      m_FrozenGlyphBatch);
            if( m_HasSelection && dr == m_ActiveCell.row && m_ActiveCell.col == 0 )
                active_frozen_rect = NSMakeRect(fx, y, fw, rh);
        }
        m_FrozenGlyphBatch.flush(ctx, m_GlyphAtlas.font.get(), pal.text.get(), text_flip);

        CGContextSetFillColorWithColor(ctx, pal.grid.get());
        for( uint64_t dr = first_row; dr < last_row_excl; ++dr ) {
            const CGFloat y =
                kHeaderHeight + static_cast<CGFloat>(static_cast<double>(dr) * static_cast<double>(rh) - cur_scroll_y);
            CGContextFillRect(ctx, CGRectMake(fx, y + rh - hairline, fw, hairline));
        }
        const CGColorRef freeze_line = (m_ScrollX > 0.5) ? pal.header_sep.get() : pal.grid.get();
        CGContextSetFillColorWithColor(ctx, freeze_line);
        CGContextFillRect(ctx,
                          CGRectMake(fx + fw - hairline, kHeaderHeight, hairline, bounds.size.height - kHeaderHeight));
        if( active_frozen_rect ) {
            CGContextSetStrokeColorWithColor(ctx, pal.active_border.get());
            CGContextSetLineWidth(ctx, 1.5);
            CGContextStrokeRect(ctx, NSInsetRect(*active_frozen_rect, 0.75, 0.75));
        }
    }

    // Frozen Row Number Gutter.
    CGContextSetFillColorWithColor(ctx, pal.gutter_bg.get());
    CGContextFillRect(ctx, CGRectMake(0.0, kHeaderHeight, m_GutterWidth, bounds.size.height - kHeaderHeight));
    m_GutterGlyphBatch.clear();
    const CGFloat gutter_inner_w = std::max<CGFloat>(0.0, m_GutterWidth - 10.0);
    const double gutter_mono_w = m_GlyphAtlas.mono_width;
    for( uint64_t dr = first_row; dr < last_row_excl; ++dr ) {
        const CGFloat y =
            kHeaderHeight + static_cast<CGFloat>(static_cast<double>(dr) * static_cast<double>(rh) - cur_scroll_y);
        if( m_HasSelection && dr >= sel_r0 && dr <= sel_r1 ) {
            CGContextSetFillColorWithColor(ctx, pal.gutter_sel_fill.get());
            CGContextFillRect(ctx, CGRectMake(0.0, y, m_GutterWidth, rh));
        }

        char num_buf[32];
        const auto [ptr, ec] = std::to_chars(num_buf, num_buf + sizeof(num_buf), dr + 1);
        const size_t num_len = (ec == std::errc{}) ? static_cast<size_t>(ptr - num_buf) : 0;
        if( num_len > 0 ) {
            const NSRect num_rect = NSMakeRect(4.0, y, gutter_inner_w, rh);
            if( m_GlyphAtlas.ready && m_GlyphAtlas.digits_fast_path &&
                static_cast<double>(num_len) * gutter_mono_w <= static_cast<double>(gutter_inner_w) + 0.5 ) {
                const double draw_x =
                    4.0 + static_cast<double>(gutter_inner_w) - static_cast<double>(num_len) * gutter_mono_w;
                const double baseline_y =
                    static_cast<double>(y) + (static_cast<double>(rh) - (m_Ascent + m_Descent)) * 0.5 + m_Ascent;
                const double glyph_y = -baseline_y;
                for( size_t i = 0; i < num_len; ++i ) {
                    const auto b = static_cast<uint8_t>(num_buf[i]);
                    m_GutterGlyphBatch.push(m_GlyphAtlas.ascii_glyphs[static_cast<size_t>(b - 0x20)],
                                            draw_x + static_cast<double>(i) * gutter_mono_w,
                                            glyph_y);
                }
            }
            else {
                DrawCachedCoreTextCell(ctx,
                                       m_CTLineCache,
                                       pal,
                                       CellStyleKind::Gutter,
                                       std::string_view{num_buf, num_len},
                                       m_Ascent,
                                       m_Descent,
                                       num_rect,
                                       true,
                                       nullptr);
            }
        }
    }
    m_GutterGlyphBatch.flush(ctx, m_GlyphAtlas.font.get(), pal.gutter_text.get(), text_flip);

    CGContextSetFillColorWithColor(ctx, pal.grid.get());
    for( uint64_t dr = first_row; dr < last_row_excl; ++dr ) {
        const CGFloat y =
            kHeaderHeight + static_cast<CGFloat>(static_cast<double>(dr) * static_cast<double>(rh) - cur_scroll_y);
        CGContextFillRect(ctx, CGRectMake(0.0, y + rh - hairline, m_GutterWidth, hairline));
    }
    CGContextSetFillColorWithColor(ctx, pal.header_sep.get());
    CGContextFillRect(
        ctx, CGRectMake(m_GutterWidth - hairline, kHeaderHeight, hairline, bounds.size.height - kHeaderHeight));
    CGContextRestoreGState(ctx);

    // --- 2. Draw frozen column header ---
    CGContextSetFillColorWithColor(ctx, pal.header_bg.get());
    CGContextFillRect(ctx, CGRectMake(0.0, 0.0, bounds.size.width, kHeaderHeight));

    const auto &sort = m_Owner.currentSortSpec;
    const CGFloat h_ascent = m_HeaderAscent;
    const CGFloat h_descent = m_HeaderDescent;

    auto draw_header_col = [&](size_t _col, CGFloat _x, CGFloat _w) {
        std::string title = doc->ColumnHeader(_col);
        if( sort.column == static_cast<int>(_col) )
            title.append(sort.ascending ? " \xE2\x96\xB2" : " \xE2\x96\xBC"); // ▲ / ▼
        const NSRect hrect = NSMakeRect(
            _x + kCellHorizPadding, 0.0, std::max<CGFloat>(0.0, _w - kCellHorizPadding * 2.0), kHeaderHeight);
        DrawCachedCoreTextCell(
            ctx, m_CTLineCache, pal, CellStyleKind::Header, title, h_ascent, h_descent, hrect, false, nullptr);
        CGContextSetFillColorWithColor(ctx, pal.header_sep.get());
        CGContextFillRect(ctx, CGRectMake(_x + _w - hairline, 3.0, hairline, kHeaderHeight - 6.0));
    };

    // Scrollable header columns.
    CGContextSaveGState(ctx);
    CGContextClipToRect(ctx,
                        CGRectMake(static_cast<CGFloat>(scroll_origin_x),
                                   0.0,
                                   std::max<CGFloat>(0.0, bounds.size.width - static_cast<CGFloat>(scroll_origin_x)),
                                   kHeaderHeight));
    for( size_t c = first_vis_col; c < last_vis_col_excl; ++c ) {
        const CGFloat x = static_cast<CGFloat>(scroll_origin_x + (m_ColOffsets[c] - frozen_w) - m_ScrollX);
        draw_header_col(c, x, static_cast<CGFloat>(m_ColWidths[c]));
    }
    CGContextRestoreGState(ctx);

    // Frozen Column 0 header.
    if( freeze_c0 ) {
        CGContextSetFillColorWithColor(ctx, pal.header_bg.get());
        CGContextFillRect(ctx, CGRectMake(m_GutterWidth, 0.0, static_cast<CGFloat>(m_ColWidths[0]), kHeaderHeight));
        draw_header_col(0, m_GutterWidth, static_cast<CGFloat>(m_ColWidths[0]));
    }

    // Top-left "#" corner cell.
    CGContextSetFillColorWithColor(ctx, pal.header_bg.get());
    CGContextFillRect(ctx, CGRectMake(0.0, 0.0, m_GutterWidth, kHeaderHeight));
    if( pal.corner_hash_line && gutter_inner_w > 1.0 ) {
        const CGFloat hash_x = 4.0 + gutter_inner_w - static_cast<CGFloat>(pal.corner_hash_width);
        const CGFloat hash_y = (kHeaderHeight - (h_ascent + h_descent)) * 0.5 + h_ascent;
        CGContextSetTextMatrix(ctx, text_flip);
        CGContextSetTextPosition(ctx, hash_x, hash_y);
        CTLineDraw(pal.corner_hash_line.get(), ctx);
    }
    CGContextSetFillColorWithColor(ctx, pal.header_sep.get());
    CGContextFillRect(ctx, CGRectMake(m_GutterWidth - hairline, 0.0, hairline, kHeaderHeight));
    CGContextFillRect(ctx, CGRectMake(0.0, kHeaderHeight - hairline, bounds.size.width, hairline));
}

@end

// ============================================================================
// NCViewerTableModeView: Toolbar + 2D Grid + Auto Detail Bar + Async Controller
// ============================================================================
@implementation NCViewerTableModeView {
    const nc::viewer::Theme *m_Theme;
    std::shared_ptr<nc::viewer::TableByteSource> m_Source;
    std::string m_FilenameHint;
    std::shared_ptr<nc::viewer::TableDocument> m_Document;
    NSString *m_ErrorMessage;

    // Active view mapping (identity when unsorted & unfiltered).
    nc::viewer::TableSortSpec m_SortSpec;
    nc::viewer::TableFilterSpec m_FilterSpec;
    bool m_ViewIsIdentity;
    std::vector<uint32_t> m_ViewRows;
    bool m_QueryBusy;
    NSString *m_QueryBusyText;

    // Active search state.
    std::string m_SearchQuery;
    bool m_SearchCaseSensitive;
    bool m_SearchIsRegex;
    nc::viewer::TableCellMatcher m_CompiledSearchMatcher;
    bool m_SearchComplete;
    uint64_t m_SearchScannedRows;
    std::vector<nc::viewer::TableSearchMatch> m_SearchMatches;
    size_t m_SearchTotalMatches;
    bool m_SearchCapped;
    size_t m_CurrentSearchIndex; // 0-based into m_SearchMatches

    // Background execution & cancellation.
    dispatch_queue_t m_WorkQueue;
    uint64_t m_OpenGeneration;
    uint64_t m_QueryGeneration;
    uint64_t m_SearchGeneration;
    uint64_t m_FilterDebounceGen;
    std::shared_ptr<std::atomic<bool>> m_QueryCancel;
    std::shared_ptr<std::atomic<bool>> m_SearchCancel;

    // UI Controls.
    NSView *m_ToolbarView;
    ColoredSeparatorLine *m_ToolbarSep;
    NSPopUpButton *m_DelimiterPopUp;
    NSPopUpButton *m_EncodingPopUp;
    NSButton *m_HeaderCheckbox;
    NSButton *m_FreezeCol1Button;
    NSSearchField *m_FilterField;
    NSTextField *m_StatusLabel;

    NCTableGridCanvas *m_Canvas;

    NSView *m_DetailBar;
    ColoredSeparatorLine *m_DetailSep;
    NSTextField *m_DetailCoordLabel;
    NSTextField *m_DetailTextField;
    NSButton *m_DetailCopyButton;
    NSLayoutConstraint *m_DetailBarHeightConstraint;
    bool m_DetailBarVisible;

    void (^m_OnRequestModeSwitch)(nc::viewer::ViewMode);
    void (^m_OnFooterPositionChanged)(NSString *);
    void (^m_OnSearchResultsChanged)(size_t, size_t, bool, bool, NSString *);
    void (^m_PendingSearchCompletion)(size_t, size_t, bool, bool, NSString *);
    bool m_PendingSearchSelectFirst;
}

@synthesize onRequestModeSwitch = m_OnRequestModeSwitch;
@synthesize onFooterPositionChanged = m_OnFooterPositionChanged;
@synthesize onSearchResultsChanged = m_OnSearchResultsChanged;
@synthesize detailBarVisible = m_DetailBarVisible;

- (void)setOnFooterPositionChanged:(void (^)(NSString *))_callback
{
    m_OnFooterPositionChanged = [_callback copy];
    [self updateFooterPosition];
}

- (instancetype)initWithFrame:(NSRect)_frame theme:(const nc::viewer::Theme &)_theme
{
    self = [super initWithFrame:_frame];
    if( self ) {
        self.translatesAutoresizingMaskIntoConstraints = false;
        m_Theme = &_theme;
        m_ViewIsIdentity = true;
        m_QueryBusy = false;
        m_SearchCaseSensitive = false;
        m_SearchIsRegex = false;
        m_SearchComplete = false;
        m_SearchScannedRows = 0;
        m_SearchTotalMatches = 0;
        m_SearchCapped = false;
        m_CurrentSearchIndex = 0;
        m_PendingSearchSelectFirst = false;
        m_OpenGeneration = 0;
        m_QueryGeneration = 0;
        m_SearchGeneration = 0;
        m_FilterDebounceGen = 0;
        m_DetailBarVisible = false;
        m_QueryCancel = std::make_shared<std::atomic<bool>>(false);
        m_SearchCancel = std::make_shared<std::atomic<bool>>(false);
        m_WorkQueue = dispatch_queue_create("io.github.cfanmaoli.NCFork.ViewerTableWork", DISPATCH_QUEUE_SERIAL);

        [self buildUI];
        [self applyTheme];
    }
    return self;
}

- (instancetype)initWithFrame:(NSRect)_frame
                         file:(std::shared_ptr<nc::vfs::FileWindow>)_file
                        theme:(const nc::viewer::Theme &)_theme
{
    self = [self initWithFrame:_frame theme:_theme];
    if( self ) {
        [self attachToNewFile:std::move(_file)];
    }
    return self;
}

- (instancetype)initWithFrame:(NSRect)_frame
                       source:(std::shared_ptr<nc::viewer::TableByteSource>)_source
                 filenameHint:(std::string_view)_filename_hint
                        theme:(const nc::viewer::Theme &)_theme
{
    self = [self initWithFrame:_frame theme:_theme];
    if( self ) {
        m_Source = std::move(_source);
        m_FilenameHint = std::string{_filename_hint};
        [self openCurrentSourceWithDialect:std::nullopt];
    }
    return self;
}

- (void)dealloc
{
    [self cancelBackgroundWork];
}

- (void)buildUI
{
    using namespace nc::viewer;
    using namespace nc::viewer::table_view_detail;

    // --- Compact Top Toolbar ---
    m_ToolbarView = [[NSView alloc] initWithFrame:NSZeroRect];
    m_ToolbarView.translatesAutoresizingMaskIntoConstraints = false;
    m_ToolbarView.wantsLayer = true;
    [self addSubview:m_ToolbarView];

    m_ToolbarSep = [[ColoredSeparatorLine alloc] initWithFrame:NSZeroRect];
    m_ToolbarSep.translatesAutoresizingMaskIntoConstraints = false;
    [m_ToolbarView addSubview:m_ToolbarSep];

    m_DelimiterPopUp = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:false];
    m_DelimiterPopUp.translatesAutoresizingMaskIntoConstraints = false;
    m_DelimiterPopUp.controlSize = NSControlSizeSmall;
    m_DelimiterPopUp.font = [NSFont systemFontOfSize:11.0];
    m_DelimiterPopUp.bordered = false;
    m_DelimiterPopUp.toolTip = localizable::TableDelimiterTooltip();
    NSMenu *const dmenu = [[NSMenu alloc] init];
    [dmenu addItemWithTitle:localizable::TableDelimiterCommaTitle() action:nullptr keyEquivalent:@""].tag = ',';
    [dmenu addItemWithTitle:localizable::TableDelimiterTabTitle() action:nullptr keyEquivalent:@""].tag = '\t';
    [dmenu addItemWithTitle:localizable::TableDelimiterSemicolonTitle() action:nullptr keyEquivalent:@""].tag = ';';
    [dmenu addItemWithTitle:localizable::TableDelimiterPipeTitle() action:nullptr keyEquivalent:@""].tag = '|';
    m_DelimiterPopUp.menu = dmenu;
    m_DelimiterPopUp.target = self;
    m_DelimiterPopUp.action = @selector(onDelimiterPopUpChanged:);
    [m_ToolbarView addSubview:m_DelimiterPopUp];

    m_EncodingPopUp = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:false];
    m_EncodingPopUp.translatesAutoresizingMaskIntoConstraints = false;
    m_EncodingPopUp.controlSize = NSControlSizeSmall;
    m_EncodingPopUp.font = [NSFont systemFontOfSize:11.0];
    m_EncodingPopUp.bordered = false;
    m_EncodingPopUp.toolTip = localizable::TableEncodingTooltip();
    NSMenu *const emenu = [[NSMenu alloc] init];
    for( const TableEncoding enc : {TableEncoding::UTF8,
                                    TableEncoding::GB18030,
                                    TableEncoding::UTF16LE,
                                    TableEncoding::UTF16BE,
                                    TableEncoding::Windows1252,
                                    TableEncoding::ShiftJIS,
                                    TableEncoding::ISO8859_1} ) {
        [emenu addItemWithTitle:EncodingDisplayName(enc) action:nullptr keyEquivalent:@""].tag =
            static_cast<NSInteger>(enc);
    }
    m_EncodingPopUp.menu = emenu;
    m_EncodingPopUp.target = self;
    m_EncodingPopUp.action = @selector(onEncodingPopUpChanged:);
    [m_ToolbarView addSubview:m_EncodingPopUp];

    m_HeaderCheckbox = [NSButton checkboxWithTitle:localizable::TableHeaderToggleTitle()
                                            target:self
                                            action:@selector(onHeaderCheckboxToggled:)];
    m_HeaderCheckbox.translatesAutoresizingMaskIntoConstraints = false;
    m_HeaderCheckbox.controlSize = NSControlSizeSmall;
    m_HeaderCheckbox.font = [NSFont systemFontOfSize:11.0];
    [m_ToolbarView addSubview:m_HeaderCheckbox];

    m_FreezeCol1Button = [NSButton checkboxWithTitle:localizable::TableFreezeFirstColumnTitle()
                                              target:self
                                              action:@selector(onFreezeCol1Toggled:)];
    m_FreezeCol1Button.translatesAutoresizingMaskIntoConstraints = false;
    m_FreezeCol1Button.controlSize = NSControlSizeSmall;
    m_FreezeCol1Button.font = [NSFont systemFontOfSize:11.0];
    [m_ToolbarView addSubview:m_FreezeCol1Button];

    m_FilterField = [[NSSearchField alloc] initWithFrame:NSZeroRect];
    m_FilterField.translatesAutoresizingMaskIntoConstraints = false;
    m_FilterField.controlSize = NSControlSizeSmall;
    m_FilterField.font = [NSFont systemFontOfSize:11.0];
    m_FilterField.placeholderString = localizable::TableFilterPlaceholder();
    m_FilterField.delegate = self;
    m_FilterField.target = self;
    m_FilterField.action = @selector(onFilterFieldAction:);
    [m_ToolbarView addSubview:m_FilterField];

    m_StatusLabel = [NSTextField labelWithString:@""];
    m_StatusLabel.translatesAutoresizingMaskIntoConstraints = false;
    m_StatusLabel.font = [NSFont monospacedDigitSystemFontOfSize:11.0 weight:NSFontWeightRegular];
    m_StatusLabel.alignment = NSTextAlignmentRight;
    m_StatusLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    [m_StatusLabel setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow
                                            forOrientation:NSLayoutConstraintOrientationHorizontal];
    [m_ToolbarView addSubview:m_StatusLabel];

    // --- 2D Virtual Grid Canvas ---
    m_Canvas = [[NCTableGridCanvas alloc] initWithFrame:NSZeroRect owner:self];
    [self addSubview:m_Canvas];

    // --- Auto-Shown Bottom Cell Detail Bar ---
    m_DetailBar = [[NSView alloc] initWithFrame:NSZeroRect];
    m_DetailBar.translatesAutoresizingMaskIntoConstraints = false;
    m_DetailBar.wantsLayer = true;
    m_DetailBar.clipsToBounds = true;
    m_DetailBar.hidden = true;
    [self addSubview:m_DetailBar];

    m_DetailSep = [[ColoredSeparatorLine alloc] initWithFrame:NSZeroRect];
    m_DetailSep.translatesAutoresizingMaskIntoConstraints = false;
    [m_DetailBar addSubview:m_DetailSep];

    m_DetailCoordLabel = [NSTextField labelWithString:@""];
    m_DetailCoordLabel.translatesAutoresizingMaskIntoConstraints = false;
    m_DetailCoordLabel.font = [NSFont monospacedDigitSystemFontOfSize:11.0 weight:NSFontWeightMedium];
    [m_DetailCoordLabel setContentHuggingPriority:NSLayoutPriorityRequired
                                   forOrientation:NSLayoutConstraintOrientationHorizontal];
    [m_DetailCoordLabel setContentCompressionResistancePriority:NSLayoutPriorityRequired
                                                 forOrientation:NSLayoutConstraintOrientationHorizontal];
    [m_DetailBar addSubview:m_DetailCoordLabel];

    m_DetailTextField = [[NSTextField alloc] initWithFrame:NSZeroRect];
    m_DetailTextField.translatesAutoresizingMaskIntoConstraints = false;
    m_DetailTextField.editable = false;
    m_DetailTextField.selectable = true;
    m_DetailTextField.bordered = false;
    m_DetailTextField.drawsBackground = false;
    m_DetailTextField.usesSingleLineMode = true;
    m_DetailTextField.lineBreakMode = NSLineBreakByTruncatingTail;
    m_DetailTextField.font = [NSFont monospacedSystemFontOfSize:11.5 weight:NSFontWeightRegular];
    [m_DetailTextField setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow
                                                forOrientation:NSLayoutConstraintOrientationHorizontal];
    [m_DetailBar addSubview:m_DetailTextField];

    m_DetailCopyButton = [NSButton buttonWithTitle:localizable::TableDetailCopyTitle()
                                            target:self
                                            action:@selector(onDetailCopyClicked:)];
    m_DetailCopyButton.translatesAutoresizingMaskIntoConstraints = false;
    m_DetailCopyButton.controlSize = NSControlSizeSmall;
    m_DetailCopyButton.bezelStyle = NSBezelStyleRecessed;
    [m_DetailCopyButton setContentHuggingPriority:NSLayoutPriorityRequired
                                   forOrientation:NSLayoutConstraintOrientationHorizontal];
    [m_DetailBar addSubview:m_DetailCopyButton];

    m_DetailBarHeightConstraint = [m_DetailBar.heightAnchor constraintEqualToConstant:0.0];

    [NSLayoutConstraint activateConstraints:@[
        [m_ToolbarView.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
        [m_ToolbarView.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
        [m_ToolbarView.topAnchor constraintEqualToAnchor:self.topAnchor],
        [m_ToolbarView.heightAnchor constraintEqualToConstant:kToolbarHeight],

        [m_ToolbarSep.leadingAnchor constraintEqualToAnchor:m_ToolbarView.leadingAnchor],
        [m_ToolbarSep.trailingAnchor constraintEqualToAnchor:m_ToolbarView.trailingAnchor],
        [m_ToolbarSep.bottomAnchor constraintEqualToAnchor:m_ToolbarView.bottomAnchor],
        [m_ToolbarSep.heightAnchor constraintEqualToConstant:1.0],

        [m_DelimiterPopUp.leadingAnchor constraintEqualToAnchor:m_ToolbarView.leadingAnchor constant:6.0],
        [m_DelimiterPopUp.centerYAnchor constraintEqualToAnchor:m_ToolbarView.centerYAnchor],

        [m_EncodingPopUp.leadingAnchor constraintEqualToAnchor:m_DelimiterPopUp.trailingAnchor constant:4.0],
        [m_EncodingPopUp.centerYAnchor constraintEqualToAnchor:m_ToolbarView.centerYAnchor],

        [m_HeaderCheckbox.leadingAnchor constraintEqualToAnchor:m_EncodingPopUp.trailingAnchor constant:8.0],
        [m_HeaderCheckbox.centerYAnchor constraintEqualToAnchor:m_ToolbarView.centerYAnchor],

        [m_FreezeCol1Button.leadingAnchor constraintEqualToAnchor:m_HeaderCheckbox.trailingAnchor constant:8.0],
        [m_FreezeCol1Button.centerYAnchor constraintEqualToAnchor:m_ToolbarView.centerYAnchor],

        [m_FilterField.leadingAnchor constraintEqualToAnchor:m_FreezeCol1Button.trailingAnchor constant:10.0],
        [m_FilterField.centerYAnchor constraintEqualToAnchor:m_ToolbarView.centerYAnchor],
        [m_FilterField.widthAnchor constraintGreaterThanOrEqualToConstant:120.0],
        [m_FilterField.widthAnchor constraintLessThanOrEqualToConstant:220.0],

        [m_StatusLabel.leadingAnchor constraintGreaterThanOrEqualToAnchor:m_FilterField.trailingAnchor constant:8.0],
        [m_StatusLabel.trailingAnchor constraintEqualToAnchor:m_ToolbarView.trailingAnchor constant:-10.0],
        [m_StatusLabel.centerYAnchor constraintEqualToAnchor:m_ToolbarView.centerYAnchor],

        [m_Canvas.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
        [m_Canvas.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
        [m_Canvas.topAnchor constraintEqualToAnchor:m_ToolbarView.bottomAnchor],
        [m_Canvas.bottomAnchor constraintEqualToAnchor:m_DetailBar.topAnchor],

        [m_DetailBar.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
        [m_DetailBar.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
        [m_DetailBar.bottomAnchor constraintEqualToAnchor:self.bottomAnchor],
        m_DetailBarHeightConstraint,

        [m_DetailSep.leadingAnchor constraintEqualToAnchor:m_DetailBar.leadingAnchor],
        [m_DetailSep.trailingAnchor constraintEqualToAnchor:m_DetailBar.trailingAnchor],
        [m_DetailSep.topAnchor constraintEqualToAnchor:m_DetailBar.topAnchor],
        [m_DetailSep.heightAnchor constraintEqualToConstant:1.0],

        [m_DetailCoordLabel.leadingAnchor constraintEqualToAnchor:m_DetailBar.leadingAnchor constant:8.0],
        [m_DetailCoordLabel.centerYAnchor constraintEqualToAnchor:m_DetailBar.centerYAnchor],

        [m_DetailTextField.leadingAnchor constraintEqualToAnchor:m_DetailCoordLabel.trailingAnchor constant:8.0],
        [m_DetailTextField.trailingAnchor constraintEqualToAnchor:m_DetailCopyButton.leadingAnchor constant:-8.0],
        [m_DetailTextField.centerYAnchor constraintEqualToAnchor:m_DetailBar.centerYAnchor],

        [m_DetailCopyButton.trailingAnchor constraintEqualToAnchor:m_DetailBar.trailingAnchor constant:-8.0],
        [m_DetailCopyButton.centerYAnchor constraintEqualToAnchor:m_DetailBar.centerYAnchor],
    ]];
}

- (void)applyTheme
{
    using namespace nc::viewer::table_view_detail;
    NSColor *const bg = m_Theme ? m_Theme->ViewerBackgroundColor() : NSColor.textBackgroundColor;
    NSColor *const fg = m_Theme ? m_Theme->TextColor() : NSColor.labelColor;
    const bool is_dark = IsDarkColor(bg);
    NSColor *const contrast = is_dark ? NSColor.whiteColor : NSColor.blackColor;
    NSColor *const bar_bg = BlendColors(bg, contrast, is_dark ? 0.05 : 0.045);
    NSColor *const sep = BlendColors(bg, contrast, is_dark ? 0.16 : 0.14);
    NSColor *const secondary = BlendColors(fg, bg, 0.35);

    m_ToolbarView.layer.backgroundColor = bar_bg.CGColor;
    m_ToolbarSep.borderColor = sep;
    m_StatusLabel.textColor = secondary;
    m_DelimiterPopUp.contentTintColor = fg;
    m_EncodingPopUp.contentTintColor = fg;

    m_DetailBar.layer.backgroundColor = bar_bg.CGColor;
    m_DetailSep.borderColor = sep;
    m_DetailCoordLabel.textColor = secondary;
    m_DetailTextField.textColor = fg;

    [m_Canvas rebuildFontsAndTheme];
}

- (void)themeHasChanged
{
    [self applyTheme];
}

- (void)retireDocumentAsync
{
    if( !m_Document )
        return;
    auto retired = std::move(m_Document);
    m_Document.reset();
    retired->CancelBackgroundIndexing();
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), [doc = std::move(retired)]() mutable {
        doc->WaitForBackgroundIndexing();
        doc.reset();
    });
}

- (void)cancelBackgroundWork
{
    ++m_OpenGeneration;
    ++m_QueryGeneration;
    ++m_SearchGeneration;
    ++m_FilterDebounceGen;
    if( m_QueryCancel )
        m_QueryCancel->store(true, std::memory_order_release);
    if( m_SearchCancel )
        m_SearchCancel->store(true, std::memory_order_release);
    m_PendingSearchCompletion = nil;
    m_PendingSearchSelectFirst = false;
    [self retireDocumentAsync];
}

- (void)attachToNewFile:(std::shared_ptr<nc::vfs::FileWindow>)_file
{
    [self cancelBackgroundWork];
    m_Source.reset();
    m_ErrorMessage = nil;
    m_SortSpec = {};
    m_FilterSpec = {};
    m_ViewIsIdentity = true;
    m_ViewRows.clear();
    m_QueryBusy = false;
    m_QueryBusyText = nil;
    m_FilterField.stringValue = @"";
    [self clearSearchInternal];

    if( !_file || !_file->FileOpened() || !_file->File() ) {
        [m_Canvas resetScrollAndSelection];
        [self updateStatusLabel];
        return;
    }

    const std::string path = _file->File()->Path() ?: "";
    m_FilenameHint = path;

    const auto src_exp = nc::viewer::MakeVFSTableByteSource(_file);
    if( !src_exp ) {
        m_ErrorMessage = nc::viewer::localizable::TableStatusErrorTitle();
        [m_Canvas resetScrollAndSelection];
        [self updateStatusLabel];
        return;
    }

    m_Source = *src_exp;
    [self openCurrentSourceWithDialect:std::nullopt];
}

- (void)openCurrentSourceWithDialect:(std::optional<nc::viewer::TableDialect>)_override
{
    ++m_QueryGeneration;
    if( m_QueryCancel )
        m_QueryCancel->store(true, std::memory_order_release);
    const bool had_search = !m_SearchQuery.empty();
    [self clearSearchMatchesPreservingQuery];
    [self retireDocumentAsync];
    ++m_OpenGeneration;
    const uint64_t open_gen = m_OpenGeneration;

    m_ErrorMessage = nil;
    m_SortSpec = {};
    m_ViewIsIdentity = true;
    m_ViewRows.clear();
    m_QueryBusy = false;
    m_QueryBusyText = nil;

    if( !m_Source ) {
        [m_Canvas resetScrollAndSelection];
        [self updateStatusLabel];
        if( had_search && m_OnSearchResultsChanged )
            m_OnSearchResultsChanged(0, 0, false, false, nil);
        return;
    }

    const auto doc_exp = nc::viewer::TableDocument::Open(m_Source, m_FilenameHint, _override);
    if( !doc_exp ) {
        m_ErrorMessage = nc::viewer::localizable::TableStatusErrorTitle();
        [m_Canvas resetScrollAndSelection];
        [self updateStatusLabel];
        if( had_search && m_OnSearchResultsChanged )
            m_OnSearchResultsChanged(0, 0, false, false, nil);
        return;
    }

    m_Document = *doc_exp;
    [self syncToolbarFromDialect];
    [m_Canvas resetScrollAndSelection];
    [self updateStatusLabel];
    [self updateFooterPosition];

    __weak NCViewerTableModeView *const weak_self = self;
    m_Document->StartBackgroundIndexing([weak_self, open_gen](const nc::viewer::TableIndexProgress &_prog) {
        dispatch_to_main_queue([weak_self, open_gen, _prog] {
            NCViewerTableModeView *const strong_self = weak_self;
            if( !strong_self || strong_self->m_OpenGeneration != open_gen )
                return;
            [strong_self->m_Canvas reloadGeometryForDocument];
            [strong_self updateStatusLabel];
            [strong_self updateFooterPosition];
            if( _prog.complete ) {
                if( strong_self->m_SortSpec.column >= 0 || strong_self->m_FilterSpec.Active() )
                    [strong_self rebuildActiveViewAsync];
                else if( !strong_self->m_SearchQuery.empty() )
                    [strong_self runSearchInternalSelectFirst:false completion:nil];
            }
        });
    });

    if( m_FilterSpec.Active() )
        [self rebuildActiveViewAsync];
    else if( had_search )
        [self runSearchInternalSelectFirst:false completion:nil];
}

- (void)syncToolbarFromDialect
{
    if( !m_Document )
        return;
    const auto d = m_Document->Dialect();
    [m_DelimiterPopUp selectItemWithTag:static_cast<NSInteger>(static_cast<unsigned char>(d.delimiter))];
    [m_EncodingPopUp selectItemWithTag:static_cast<NSInteger>(d.encoding)];
    m_HeaderCheckbox.state = d.has_header ? NSControlStateValueOn : NSControlStateValueOff;
    m_FreezeCol1Button.state = m_Canvas.freezeFirstColumn ? NSControlStateValueOn : NSControlStateValueOff;
}

- (void)updateStatusLabel
{
    using namespace nc::viewer;
    if( m_ErrorMessage.length > 0 ) {
        m_StatusLabel.stringValue = m_ErrorMessage;
        return;
    }
    if( !m_Document ) {
        m_StatusLabel.stringValue = @"";
        return;
    }
    if( m_QueryBusy && m_QueryBusyText.length > 0 ) {
        m_StatusLabel.stringValue = m_QueryBusyText;
        return;
    }
    const auto prog = m_Document->IndexProgress();
    const uint64_t total_data = m_Document->DataRowCount();
    const size_t cols = m_Document->ColumnCount();
    if( !prog.complete && prog.total_bytes > 0 ) {
        const int pct = static_cast<int>(std::clamp(
            100.0 * static_cast<double>(prog.indexed_bytes) / static_cast<double>(prog.total_bytes), 0.0, 99.0));
        m_StatusLabel.stringValue = [NSString stringWithFormat:localizable::TableStatusIndexingFormat(),
                                                               static_cast<unsigned long long>(total_data),
                                                               pct];
        return;
    }
    if( !m_ViewIsIdentity && m_FilterSpec.Active() ) {
        m_StatusLabel.stringValue = [NSString stringWithFormat:localizable::TableStatusFilteredFormat(),
                                                               static_cast<unsigned long long>(m_ViewRows.size()),
                                                               static_cast<unsigned long long>(total_data),
                                                               cols];
        return;
    }
    m_StatusLabel.stringValue = [NSString
        stringWithFormat:localizable::TableStatusRowsColsFormat(), static_cast<unsigned long long>(total_data), cols];
}

- (void)updateFooterPosition
{
    if( !m_OnFooterPositionChanged )
        return;
    const uint64_t total = [self displayRowCountInternal];
    if( total == 0 ) {
        m_OnFooterPositionChanged(@"");
        return;
    }
    const uint64_t cur_row = m_Canvas.hasSelection ? (m_Canvas.activeCell.row + 1) : (m_Canvas.topRow + 1);
    NSString *const text = [NSString stringWithFormat:nc::viewer::localizable::TableFooterPositionFormat(),
                                                      static_cast<unsigned long long>(std::min(cur_row, total)),
                                                      static_cast<unsigned long long>(total)];
    m_OnFooterPositionChanged(text);
}

- (void)updateDetailBar
{
    if( !m_Document || !m_Canvas.hasSelection || [self displayRowCountInternal] == 0 ) {
        [self setDetailBarShown:false coord:@"" text:@""];
        return;
    }
    const auto cell = m_Canvas.activeCell;
    const bool truncated = [m_Canvas isCellTextTruncatedAtRow:cell.row col:cell.col];
    if( !truncated ) {
        [self setDetailBarShown:false coord:@"" text:@""];
        return;
    }
    const std::string full = m_Document->GetFullCellText([self dataRowForDisplayRow:cell.row], cell.col);
    const std::string hdr = m_Document->ColumnHeader(cell.col);
    NSString *const hdr_ns = [NSString stringWithUTF8StdString:hdr] ?: @"";
    NSString *const coord = [NSString
        stringWithFormat:@"R%llu · C%zu (%@)", static_cast<unsigned long long>(cell.row + 1), cell.col + 1, hdr_ns];
    NSString *const full_ns = [NSString stringWithUTF8StdString:full] ?: @"";
    [self setDetailBarShown:true coord:coord text:full_ns];
}

- (void)setDetailBarShown:(bool)_shown coord:(NSString *)_coord text:(NSString *)_text
{
    m_DetailBarVisible = _shown;
    m_DetailBar.hidden = !_shown;
    m_DetailBarHeightConstraint.constant = _shown ? nc::viewer::table_view_detail::kDetailBarHeight : 0.0;
    m_DetailCoordLabel.stringValue = _coord ?: @"";
    m_DetailTextField.stringValue = _text ?: @"";
}

// --- Toolbar Actions & Public Setters ---
- (void)onDelimiterPopUpChanged:(NSPopUpButton *)_sender
{
    [self setDelimiter:static_cast<char>(_sender.selectedTag)];
}

- (void)onEncodingPopUpChanged:(NSPopUpButton *)_sender
{
    [self setTableEncoding:static_cast<nc::viewer::TableEncoding>(_sender.selectedTag)];
}

- (void)onHeaderCheckboxToggled:(NSButton *)_sender
{
    [self setHasHeader:_sender.state == NSControlStateValueOn];
}

- (void)onFreezeCol1Toggled:(NSButton *)_sender
{
    [self setFreezeFirstColumn:_sender.state == NSControlStateValueOn];
}

- (void)onDetailCopyClicked:(id) [[maybe_unused]] _sender
{
    if( m_DetailTextField.stringValue.length == 0 )
        return;
    NSPasteboard *const pb = NSPasteboard.generalPasteboard;
    [pb clearContents];
    [pb setString:m_DetailTextField.stringValue forType:NSPasteboardTypeString];
}

- (void)setDelimiter:(char)_delimiter
{
    if( !m_Document || m_Document->Dialect().delimiter == _delimiter )
        return;
    auto d = m_Document->Dialect();
    d.delimiter = _delimiter;
    [self openCurrentSourceWithDialect:d];
}

- (void)setTableEncoding:(nc::viewer::TableEncoding)_encoding
{
    if( !m_Document || m_Document->Dialect().encoding == _encoding )
        return;
    auto d = m_Document->Dialect();
    d.encoding = _encoding;
    d.bom_bytes = 0; // Recomputed in TableDocument::Open if matching BOM exists.
    [self openCurrentSourceWithDialect:d];
}

- (void)setHasHeader:(bool)_has_header
{
    if( !m_Document || m_Document->Dialect().has_header == _has_header )
        return;
    m_Document->SetHasHeader(_has_header);
    [self syncToolbarFromDialect];
    if( !m_ViewIsIdentity ) {
        [self rebuildActiveViewAsync];
    }
    else {
        [m_Canvas reloadGeometryForDocument];
        [self updateStatusLabel];
        [self updateFooterPosition];
        [self updateDetailBar];
        if( !m_SearchQuery.empty() )
            [self runSearchInternalSelectFirst:false completion:nil];
    }
}

- (void)setFreezeFirstColumn:(bool)_freeze
{
    m_Canvas.freezeFirstColumn = _freeze;
    m_FreezeCol1Button.state = _freeze ? NSControlStateValueOn : NSControlStateValueOff;
}

- (bool)freezeFirstColumn
{
    return m_Canvas.freezeFirstColumn;
}

- (void)setFilterQuery:(NSString *)_query
{
    const std::string q = (_query != nil && _query.UTF8String != nullptr) ? _query.UTF8String : "";
    if( m_FilterSpec.query == q )
        return;
    m_FilterSpec.query = q;
    m_FilterSpec.case_sensitive = false;
    m_FilterSpec.is_regex = false;
    if( ![m_FilterField.stringValue isEqualToString:(_query ?: @"")] )
        m_FilterField.stringValue = _query ?: @"";
    [self rebuildActiveViewAsync];
}

- (void)onFilterFieldAction:(id) [[maybe_unused]] _sender
{
    ++m_FilterDebounceGen;
    [self setFilterQuery:m_FilterField.stringValue ?: @""];
}

- (void)controlTextDidChange:(NSNotification *)_notification
{
    if( _notification.object != m_FilterField )
        return;
    const uint64_t gen = ++m_FilterDebounceGen;
    NSString *const query = [m_FilterField.stringValue copy] ?: @"";
    __weak NCViewerTableModeView *const weak_self = self;
    dispatch_to_main_queue_after(std::chrono::milliseconds{120}, [weak_self, gen, query] {
        NCViewerTableModeView *const strong_self = weak_self;
        if( !strong_self || strong_self->m_FilterDebounceGen != gen )
            return;
        [strong_self setFilterQuery:query];
    });
}

- (void)toggleSortForColumn:(size_t)_col
{
    if( !m_Document || _col >= m_Document->ColumnCount() )
        return;
    const int col_i = static_cast<int>(_col);
    if( m_SortSpec.column != col_i ) {
        m_SortSpec.column = col_i;
        m_SortSpec.ascending = true;
    }
    else if( m_SortSpec.ascending ) {
        m_SortSpec.ascending = false;
    }
    else {
        m_SortSpec.column = -1;
        m_SortSpec.ascending = true;
    }
    [self rebuildActiveViewAsync];
}

- (void)rebuildActiveViewAsync
{
    if( m_QueryCancel )
        m_QueryCancel->store(true, std::memory_order_release);

    if( !m_SearchQuery.empty() )
        [self clearSearchMatchesPreservingQuery];

    const uint64_t qgen = ++m_QueryGeneration;
    if( !m_Document )
        return;

    if( m_SortSpec.column < 0 && !m_FilterSpec.Active() ) {
        m_ViewIsIdentity = true;
        m_ViewRows.clear();
        m_QueryBusy = false;
        m_QueryBusyText = nil;
        [m_Canvas clearSelection];
        [m_Canvas clampScrollAndSyncScrollbars];
        [self updateStatusLabel];
        [self updateFooterPosition];
        [self updateDetailBar];
        [m_Canvas setNeedsDisplay:true];
        if( !m_SearchQuery.empty() )
            [self runSearchInternalSelectFirst:false completion:nil];
        return;
    }

    auto cancel = std::make_shared<std::atomic<bool>>(false);
    m_QueryCancel = cancel;
    m_QueryBusy = true;
    m_QueryBusyText = m_SortSpec.column >= 0 ? nc::viewer::localizable::TableStatusSorting()
                                             : nc::viewer::localizable::TableStatusFiltering();
    [self updateStatusLabel];

    const auto doc = m_Document;
    const auto sort_spec = m_SortSpec;
    const auto filter_spec = m_FilterSpec;
    const uint64_t open_gen = m_OpenGeneration;
    __weak NCViewerTableModeView *const weak_self = self;

    dispatch_async(m_WorkQueue, ^{
      auto result = doc->BuildView(sort_spec, filter_spec, *cancel);
      if( result.cancelled )
          return;
      auto shared_res = std::make_shared<nc::viewer::TableViewResult>(std::move(result));
      dispatch_to_main_queue([weak_self, open_gen, qgen, shared_res] {
          NCViewerTableModeView *const strong_self = weak_self;
          if( !strong_self || strong_self->m_OpenGeneration != open_gen || strong_self->m_QueryGeneration != qgen )
              return;
          strong_self->m_QueryBusy = false;
          strong_self->m_QueryBusyText = nil;
          strong_self->m_ViewIsIdentity = shared_res->is_identity;
          strong_self->m_ViewRows = std::move(shared_res->row_indices);
          [strong_self->m_Canvas clearSelection];
          [strong_self->m_Canvas scrollToDisplayRow:0];
          [strong_self->m_Canvas clampScrollAndSyncScrollbars];
          [strong_self updateStatusLabel];
          [strong_self updateFooterPosition];
          [strong_self updateDetailBar];
          [strong_self->m_Canvas setNeedsDisplay:true];
          if( !strong_self->m_SearchQuery.empty() )
              [strong_self runSearchInternalSelectFirst:false completion:nil];
      });
    });
}

// --- Integrated Search (⌘F) ---
- (void)clearSearchMatchesPreservingQuery
{
    ++m_SearchGeneration;
    if( m_SearchCancel )
        m_SearchCancel->store(true, std::memory_order_release);
    m_SearchComplete = false;
    m_SearchScannedRows = 0;
    m_SearchMatches.clear();
    m_SearchTotalMatches = 0;
    m_SearchCapped = false;
    m_CurrentSearchIndex = 0;
}

- (void)clearSearchInternal
{
    [self clearSearchMatchesPreservingQuery];
    m_SearchQuery.clear();
    m_CompiledSearchMatcher = {};
    m_PendingSearchCompletion = nil;
    m_PendingSearchSelectFirst = false;
}

- (void)clearSearch
{
    [self clearSearchInternal];
    [m_Canvas setNeedsDisplay:true];
}

- (void)runSearchInternalSelectFirst:(bool)_select_first
                          completion:(void (^)(size_t, size_t, bool, bool, NSString *))_completion
{
    if( _completion != nil ) {
        m_PendingSearchCompletion = [_completion copy];
        m_PendingSearchSelectFirst = _select_first;
    }
    const bool effective_select_first = _select_first || m_PendingSearchSelectFirst;

    [self clearSearchMatchesPreservingQuery];
    if( m_SearchQuery.empty() || !m_Document ) {
        [m_Canvas setNeedsDisplay:true];
        void (^const pending)(size_t, size_t, bool, bool, NSString *) = std::exchange(m_PendingSearchCompletion, nil);
        m_PendingSearchSelectFirst = false;
        if( pending )
            pending(0, 0, false, false, nil);
        else if( m_OnSearchResultsChanged )
            m_OnSearchResultsChanged(0, 0, false, false, nil);
        return;
    }

    const uint64_t sgen = ++m_SearchGeneration;
    const uint64_t open_gen = m_OpenGeneration;
    auto cancel = std::make_shared<std::atomic<bool>>(false);
    m_SearchCancel = cancel;

    const auto doc = m_Document;
    const std::string q = m_SearchQuery;
    const bool case_sensitive = m_SearchCaseSensitive;
    const bool is_regex = m_SearchIsRegex;
    const bool use_identity = m_ViewIsIdentity;
    auto view_rows_copy = std::make_shared<std::vector<uint32_t>>(m_ViewRows);
    __weak NCViewerTableModeView *const weak_self = self;

    dispatch_async(m_WorkQueue, ^{
      auto res = doc->SearchCells(q, case_sensitive, is_regex, *view_rows_copy, use_identity, *cancel);
      if( res.cancelled )
          return;
      auto shared_res = std::make_shared<nc::viewer::TableSearchResult>(std::move(res));
      dispatch_to_main_queue([weak_self, open_gen, sgen, effective_select_first, shared_res] {
          NCViewerTableModeView *const strong_self = weak_self;
          if( !strong_self || strong_self->m_OpenGeneration != open_gen || strong_self->m_SearchGeneration != sgen )
              return;
          void (^const pending)(size_t, size_t, bool, bool, NSString *) =
              std::exchange(strong_self->m_PendingSearchCompletion, nil);
          strong_self->m_PendingSearchSelectFirst = false;
          if( shared_res->invalid_regex ) {
              strong_self->m_SearchComplete = false;
              strong_self->m_SearchScannedRows = 0;
              strong_self->m_SearchMatches.clear();
              strong_self->m_SearchTotalMatches = 0;
              strong_self->m_SearchCapped = false;
              strong_self->m_CurrentSearchIndex = 0;
              [strong_self->m_Canvas setNeedsDisplay:true];
              NSString *const err = [NSString stringWithUTF8StdString:shared_res->error_message] ?: @"";
              if( pending )
                  pending(0, 0, false, true, err);
              else if( strong_self->m_OnSearchResultsChanged )
                  strong_self->m_OnSearchResultsChanged(0, 0, false, true, err);
              return;
          }
          strong_self->m_SearchMatches = std::move(shared_res->matches);
          strong_self->m_SearchTotalMatches = shared_res->total_matches;
          strong_self->m_SearchCapped = shared_res->capped;
          strong_self->m_SearchScannedRows = shared_res->scanned_rows;
          strong_self->m_SearchComplete = true;
          strong_self->m_CurrentSearchIndex = 0;

          if( effective_select_first && !strong_self->m_SearchMatches.empty() ) {
              const auto &m = strong_self->m_SearchMatches[0];
              [strong_self->m_Canvas selectCell:{m.row, m.col}];
          }
          [strong_self->m_Canvas setNeedsDisplay:true];
          const size_t idx_1based = strong_self->m_SearchMatches.empty() ? 0 : 1;
          if( pending ) {
              pending(idx_1based, strong_self->m_SearchTotalMatches, strong_self->m_SearchCapped, false, nil);
          }
          else if( strong_self->m_OnSearchResultsChanged ) {
              strong_self->m_OnSearchResultsChanged(
                  idx_1based, strong_self->m_SearchTotalMatches, strong_self->m_SearchCapped, false, nil);
          }
      });
    });
}

- (void)setSearchQuery:(NSString *)_query
         caseSensitive:(bool)_case_sensitive
               isRegex:(bool)_is_regex
            completion:(void (^)(size_t, size_t, bool, bool, NSString *))_completion
{
    [self clearSearchInternal];
    const std::string q = (_query != nil && _query.UTF8String != nullptr) ? _query.UTF8String : "";
    if( q.empty() || !m_Document ) {
        [m_Canvas setNeedsDisplay:true];
        if( _completion )
            _completion(0, 0, false, false, nil);
        return;
    }

    m_SearchQuery = q;
    m_SearchCaseSensitive = _case_sensitive;
    m_SearchIsRegex = _is_regex;
    if( auto compiled = nc::viewer::TableCellMatcher::Compile(q, _case_sensitive, _is_regex) )
        m_CompiledSearchMatcher = std::move(*compiled);
    else
        m_CompiledSearchMatcher = {};
    [self runSearchInternalSelectFirst:true completion:_completion];
}

- (void)navigateSearchMatchForward:(bool)_forward completion:(void (^)(size_t, size_t, bool))_completion
{
    const uint64_t total_rows = [self displayRowCountInternal];
    if( m_SearchMatches.empty() || total_rows == 0 ) {
        if( _completion )
            _completion(0, 0, false);
        return;
    }
    if( _forward )
        m_CurrentSearchIndex = (m_CurrentSearchIndex + 1) % m_SearchMatches.size();
    else
        m_CurrentSearchIndex = (m_CurrentSearchIndex + m_SearchMatches.size() - 1) % m_SearchMatches.size();

    const auto &m = m_SearchMatches[m_CurrentSearchIndex];
    if( m.row < total_rows )
        [m_Canvas selectCell:{m.row, m.col}];
    [m_Canvas setNeedsDisplay:true];
    if( _completion )
        _completion(m_CurrentSearchIndex + 1, m_SearchTotalMatches, m_SearchCapped);
}

// --- Canvas callbacks & accessors ---
- (void)canvasDidClickHeaderColumn:(size_t)_col
{
    [self toggleSortForColumn:_col];
}

- (void)canvasDidSelectionChange
{
    [self updateFooterPosition];
    [self updateDetailBar];
}

- (void)canvasDidScroll
{
    [self updateFooterPosition];
}

- (void)canvasRequestViewAsText
{
    if( m_OnRequestModeSwitch )
        m_OnRequestModeSwitch(nc::viewer::ViewMode::Text);
}

- (const nc::viewer::Theme *)viewerTheme
{
    return m_Theme;
}

- (std::shared_ptr<nc::viewer::TableDocument>)currentDocument
{
    return m_Document;
}

- (uint64_t)dataRowForDisplayRow:(uint64_t)_display_row
{
    if( m_ViewIsIdentity )
        return _display_row;
    if( _display_row < m_ViewRows.size() )
        return m_ViewRows[static_cast<size_t>(_display_row)];
    return 0;
}

- (uint64_t)displayRowCountInternal
{
    if( !m_Document )
        return 0;
    return m_ViewIsIdentity ? m_Document->DataRowCount() : static_cast<uint64_t>(m_ViewRows.size());
}

- (const nc::viewer::TableSortSpec &)currentSortSpec
{
    return m_SortSpec;
}

- (const std::string &)currentSearchQuery
{
    return m_SearchQuery;
}

- (bool)currentSearchCaseSensitive
{
    return m_SearchCaseSensitive;
}

- (bool)currentSearchIsRegex
{
    return m_SearchIsRegex;
}

- (std::optional<nc::viewer::TableSearchMatch>)currentActiveSearchMatch
{
    if( m_CurrentSearchIndex < m_SearchMatches.size() )
        return m_SearchMatches[m_CurrentSearchIndex];
    return std::nullopt;
}

- (bool)hasActiveSearch
{
    return !m_SearchQuery.empty();
}

- (void)fillSearchMatchesForDisplayRow:(uint64_t)_dr
                                   col:(size_t)_col
                              cellUTF8:(std::string_view)_cell
                            outMatches:(std::vector<nc::viewer::TableCellMatchRange> &)_out
                           activeMatch:(std::optional<nc::viewer::TableCellMatchRange> &)_out_active
{
    _out.clear();
    _out_active.reset();
    if( m_SearchQuery.empty() || _cell.empty() )
        return;

    if( m_CurrentSearchIndex < m_SearchMatches.size() ) {
        const auto &active = m_SearchMatches[m_CurrentSearchIndex];
        if( active.row == _dr && active.col == _col )
            _out_active = nc::viewer::TableCellMatchRange{active.byte_offset, active.byte_length};
    }

    const bool use_index_lookup = m_SearchComplete && !m_SearchCapped && (_dr < m_SearchScannedRows);

    if( use_index_lookup ) {
        const auto it = std::lower_bound(
            m_SearchMatches.begin(),
            m_SearchMatches.end(),
            std::pair<uint64_t, size_t>{_dr, _col},
            [](const nc::viewer::TableSearchMatch &_m, const std::pair<uint64_t, size_t> &_key) noexcept {
                if( _m.row != _key.first )
                    return _m.row < _key.first;
                return _m.col < _key.second;
            });
        for( auto cur = it; cur != m_SearchMatches.end() && cur->row == _dr && cur->col == _col; ++cur ) {
            _out.push_back({cur->byte_offset, cur->byte_length});
        }
        return;
    }

    if( !m_CompiledSearchMatcher.Empty() ) {
        m_CompiledSearchMatcher.FindMatches(_cell, _out, 256);
    }
}

- (NSString *)emptyOrErrorMessage
{
    return m_ErrorMessage;
}

// --- Public forwarded properties & methods ---
- (NSResponder *)keyboardResponder
{
    return m_Canvas;
}

- (uint64_t)displayRowCount
{
    return [self displayRowCountInternal];
}

- (size_t)columnCount
{
    return m_Document ? m_Document->ColumnCount() : 0;
}

- (nc::viewer::TableDialect)dialect
{
    return m_Document ? m_Document->Dialect() : nc::viewer::TableDialect{};
}

- (nc::viewer::TableSortSpec)sortSpec
{
    return m_SortSpec;
}

- (nc::viewer::TableCellCoord)activeCell
{
    return m_Canvas.activeCell;
}

- (bool)hasSelection
{
    return m_Canvas.hasSelection;
}

- (NSString *)detailBarText
{
    return m_DetailTextField.stringValue ?: @"";
}

- (NSView *)gridCanvas
{
    return m_Canvas;
}

- (void)scrollToRow:(uint64_t)_display_row
{
    [m_Canvas scrollToDisplayRow:_display_row];
}

- (void)scrollToVerticalFraction:(double)_fraction
{
    [m_Canvas scrollToVerticalFraction:_fraction];
}

- (double)columnWidthAt:(size_t)_col
{
    return [m_Canvas columnWidthAt:_col];
}

- (void)autoFitColumn:(size_t)_col
{
    [m_Canvas autoFitColumn:_col];
}

- (void)selectCellRow:(uint64_t)_row col:(size_t)_col
{
    [m_Canvas selectCell:{_row, _col}];
}

- (void)selectRangeFromRow:(uint64_t)_r0 col:(size_t)_c0 toRow:(uint64_t)_r1 col:(size_t)_c1
{
    [m_Canvas selectRangeFrom:{_r0, _c0} to:{_r1, _c1}];
}

- (NSString *)copySelectionAsTSVString
{
    return [m_Canvas copySelectionAsTSVString];
}

- (NSString *)copySelectionAsCSVString
{
    return [m_Canvas copySelectionAsCSVString];
}

- (void)copy:(id)_sender
{
    [m_Canvas copy:_sender];
}

- (bool)isAtTheBeginning
{
    return m_Canvas.topRow == 0;
}

- (bool)isAtTheEnd
{
    const uint64_t total = [self displayRowCountInternal];
    return total == 0 || m_Canvas.topRow + 1 >= total;
}

@end
