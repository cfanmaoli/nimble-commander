// Copyright (C) 2019-2025 Michael Kazakov. Subject to GNU General Public License version 3.
#include "TextModeFrame.h"
#include <Base/algo.h>
#include <Utility/CharInfo.h>
#include <algorithm>
#include <cmath>
#include <utility>

namespace nc::viewer {

TextModeFrame::TextModeFrame(const Source &_source)
    : m_WorkingSet{_source.working_set}, m_Highlighting{_source.working_set_highlighting},
      m_Font{base::CFPtr<CTFontRef>{_source.font}}, m_FontInfo{_source.font_info},
      m_WrappingWidth{_source.wrapping_width}
{
    assert(m_WorkingSet != nullptr);

    const auto monospace_width = _source.font_info.PreciseMonospaceWidth();
    const auto tab_width = _source.tab_spaces * monospace_width;
    m_ParagraphStyle = base::CFPtr<CTParagraphStyleRef>::adopt(CreateParagraphStyleWithRegularTabs(tab_width));

    for( size_t i = 0; i < m_ForegroundColors.size(); ++i ) {
        if( _source.foreground_colors[i] != nullptr )
            m_ForegroundColors[i] = base::CFPtr<CGColorRef>{_source.foreground_colors[i]};
    }
    m_HasStyles = m_Highlighting && m_Highlighting->Status() == TextModeWorkingSetHighlighting::Status::Done;

    const char16_t *const raw_chars = m_WorkingSet->Characters();
    const int raw_len = m_WorkingSet->Length();
    const int *const byte_offsets = m_WorkingSet->CharactersByteOffsets();

    const double effective_wrap = std::max(_source.wrapping_width, monospace_width);
    const auto starts_and_lengths =
        SplitStringIntoLines(raw_chars, raw_len, effective_wrap, monospace_width, tab_width);
    m_Lines.reserve(starts_and_lengths.size());
    for( const auto &[start, len] : starts_and_lengths ) {
        m_Lines.emplace_back(start, len, byte_offsets[start], byte_offsets[start + len] - byte_offsets[start], nullptr);
    }

    // Measure exact typographic width only for top candidate widest lines (or all lines when small),
    // instead of eagerly shaping thousands of off-screen CTLineRefs on construction.
    double max_width = 0.0;
    const int tab_spaces = std::max(1, _source.tab_spaces);
    if( !m_Lines.empty() ) {
        if( m_Lines.size() <= 64 ) {
            for( int i = 0; i < static_cast<int>(m_Lines.size()); ++i ) {
                const auto ctline = MaterializeLine(i);
                const double w = CTLineGetTypographicBounds(ctline.get(), nullptr, nullptr, nullptr);
                max_width = std::max(max_width, w);
            }
        }
        else {
            // Find top-8 candidate widest lines by visual column estimate (skipping combining marks
            // and using exact integer tab columns) and measure them with CoreText.
            struct Candidate {
                int est_cols = -1;
                int index = -1;
            };
            std::array<Candidate, 8> top{};
            for( int i = 0; i < static_cast<int>(m_Lines.size()); ++i ) {
                const auto &ln = m_Lines[i];
                const int end = ln.UniCharsEnd();
                int cols = 0;
                for( int c_idx = ln.UniCharsStart(); c_idx < end; ++c_idx ) {
                    const char16_t c = raw_chars[c_idx];
                    if( c == 0x0A || c == 0x0D )
                        continue;
                    if( c == 0x09 )
                        cols += tab_spaces - (cols % tab_spaces);
                    else if( c < 0x0080 )
                        cols += 1;
                    else if( utility::CharInfo::IsUnicodeCombiningCharacter(c) )
                        continue;
                    else
                        cols += (utility::CharInfo::WCWidthMin1(c) == 1 ? 1 : 2);
                }
                if( cols > top.back().est_cols ) {
                    top.back() = {.est_cols = cols, .index = i};
                    std::ranges::sort(top,
                                      [](const Candidate &a, const Candidate &b) { return a.est_cols > b.est_cols; });
                }
            }
            for( const auto &cand : top ) {
                if( cand.index < 0 )
                    continue;
                const auto ctline = MaterializeLine(cand.index);
                const double w = CTLineGetTypographicBounds(ctline.get(), nullptr, nullptr, nullptr);
                max_width = std::max(max_width, w);
            }
        }
    }

    const auto height = m_FontInfo.LineHeight() * static_cast<double>(m_Lines.size());
    m_Bounds = CGSizeMake(std::min(max_width, effective_wrap), height);
}

TextModeFrame::~TextModeFrame()
{
    m_CTLineMap.clear();
    m_CTLineLRU.clear();
    m_Lines.clear(); // be sure to remove CTLines before removing the reference to the working set
}

void TextModeFrame::UpdateHighlighting(std::shared_ptr<const TextModeWorkingSetHighlighting> _highlighting)
{
    const std::lock_guard lock{m_CacheMutex};
    m_Highlighting = std::move(_highlighting);
    m_HasStyles = m_Highlighting && m_Highlighting->Status() == TextModeWorkingSetHighlighting::Status::Done;
    m_CTLineMap.clear();
    m_CTLineLRU.clear();
}

base::CFPtr<CTLineRef> TextModeFrame::BuildCTLineForIndex(int _index) const
{
    const auto &line = m_Lines.at(_index);
    const int start = line.UniCharsStart();
    const int len = line.UniCharsLen();

    const base::CFPtr<CFStringRef> line_str = base::CFPtr<CFStringRef>::adopt(
        CFStringCreateWithCharactersNoCopy(kCFAllocatorDefault,
                                           reinterpret_cast<const UniChar *>(m_WorkingSet->Characters() + start),
                                           len,
                                           kCFAllocatorNull));

    const base::CFPtr<CFMutableAttributedStringRef> attr_string =
        base::CFPtr<CFMutableAttributedStringRef>::adopt(CFAttributedStringCreateMutable(kCFAllocatorDefault, len));
    const CFRange full_range = CFRangeMake(0, len);
    CFAttributedStringReplaceString(attr_string.get(), CFRangeMake(0, 0), line_str.get());
    if( m_ForegroundColors[0] )
        CFAttributedStringSetAttribute(
            attr_string.get(), full_range, kCTForegroundColorAttributeName, m_ForegroundColors[0].get());
    if( m_Font )
        CFAttributedStringSetAttribute(attr_string.get(), full_range, kCTFontAttributeName, m_Font.get());
    if( m_ParagraphStyle )
        CFAttributedStringSetAttribute(
            attr_string.get(), full_range, kCTParagraphStyleAttributeName, m_ParagraphStyle.get());

    if( m_HasStyles && m_Highlighting ) {
        const std::span<const hl::Style> styles = m_Highlighting->Styles();
        const size_t avail_end = std::min<size_t>(styles.size(), static_cast<size_t>(start + len));
        size_t run_start = 0;
        hl::Style current = hl::Style::Default;
        const auto commit = [&](size_t run_end) {
            if( run_end <= run_start || current == hl::Style::Default )
                return;
            const size_t style_idx = static_cast<size_t>(std::to_underlying(current));
            const auto color = (style_idx < m_ForegroundColors.size()) ? m_ForegroundColors[style_idx].get() : nullptr;
            if( color != nullptr ) {
                CFAttributedStringSetAttribute(
                    attr_string.get(),
                    CFRangeMake(static_cast<CFIndex>(run_start), static_cast<CFIndex>(run_end - run_start)),
                    kCTForegroundColorAttributeName,
                    color);
            }
        };
        for( size_t local_i = 0; static_cast<size_t>(start) + local_i < avail_end; ++local_i ) {
            const hl::Style st = styles[static_cast<size_t>(start) + local_i];
            if( st != current ) {
                commit(local_i);
                run_start = local_i;
                current = st;
            }
        }
        if( avail_end > static_cast<size_t>(start) )
            commit(avail_end - static_cast<size_t>(start));
    }

    return base::CFPtr<CTLineRef>::adopt(CTLineCreateWithAttributedString(attr_string.get()));
}

base::CFPtr<CTLineRef> TextModeFrame::MaterializeLine(int _index) const
{
    {
        const std::lock_guard lock{m_CacheMutex};
        if( const auto it = m_CTLineMap.find(_index); it != m_CTLineMap.end() ) {
            m_CTLineLRU.splice(m_CTLineLRU.begin(), m_CTLineLRU, it->second);
            return it->second->second;
        }
    }

    base::CFPtr<CTLineRef> built = BuildCTLineForIndex(_index);
    const std::lock_guard lock{m_CacheMutex};
    if( const auto it = m_CTLineMap.find(_index); it != m_CTLineMap.end() ) {
        m_CTLineLRU.splice(m_CTLineLRU.begin(), m_CTLineLRU, it->second);
        return it->second->second;
    }

    m_CTLineLRU.emplace_front(_index, built);
    m_CTLineMap[_index] = m_CTLineLRU.begin();

    while( m_CTLineLRU.size() > kMaxCachedCTLines ) {
        const auto &victim = m_CTLineLRU.back();
        m_CTLineMap.erase(victim.first);
        m_CTLineLRU.pop_back();
    }
    return built;
}

int TextModeFrame::CharIndexForPosition(CGPoint _position) const
{
    const auto line_index = static_cast<int>(std::floor(_position.y / m_FontInfo.LineHeight()));
    if( line_index < 0 )
        return 0;
    if( line_index >= LinesNumber() )
        return m_WorkingSet->Length();

    const auto &line = Line(line_index);
    const auto ctline = MaterializeLine(line_index);
    const auto local_char_index =
        static_cast<int>(CTLineGetStringIndexForPosition(ctline.get(), CGPointMake(_position.x, 0.)));
    if( local_char_index < 0 )
        return line.UniCharsStart();
    const int char_index = line.UniCharsStart() + local_char_index;
    assert(char_index <= m_WorkingSet->Length());

    // if the char index is after the last character in the string and that char is a newline
    // - move index one char back
    const auto is_hardbreak = [](char16_t c) -> bool {
        return c == 0xA || c == 0xD; // + more unicode stuff???
    };
    if( char_index == line.UniCharsEnd() && line.UniCharInside(char_index - 1) &&
        is_hardbreak(m_WorkingSet->Characters()[char_index - 1]) ) {
        return char_index - 1;
    }

    return char_index;
}

int TextModeFrame::LineIndexForPosition(CGPoint _position) const
{
    const auto line_index = static_cast<int>(std::floor(_position.y / m_FontInfo.LineHeight()));
    if( line_index < 0 )
        return -1;
    if( line_index >= LinesNumber() )
        return LinesNumber();
    return line_index;
}

const std::vector<TextModeIndexedTextLine> &TextModeFrame::Lines() const noexcept
{
    return m_Lines;
}

bool TextModeFrame::Empty() const noexcept
{
    return m_Lines.empty();
}

int TextModeFrame::LinesNumber() const noexcept
{
    return static_cast<int>(m_Lines.size());
}

const TextModeIndexedTextLine &TextModeFrame::Line(int _index) const
{
    return m_Lines.at(_index);
}

double TextModeFrame::LineWidth(int _index) const
{
    const auto ctline = MaterializeLine(_index);
    return CTLineGetTypographicBounds(ctline.get(), nullptr, nullptr, nullptr);
}

double TextModeFrame::WrappingWidth() const noexcept
{
    return m_WrappingWidth;
}

const TextModeWorkingSet &TextModeFrame::WorkingSet() const noexcept
{
    return *m_WorkingSet;
}

const nc::utility::FontGeometryInfo &TextModeFrame::FontGeometryInfo() const noexcept
{
    return m_FontInfo;
}

CGSize TextModeFrame::Bounds() const noexcept
{
    return m_Bounds;
}

} // namespace nc::viewer
