// Copyright (C) 2019-2025 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once

#include "TextModeWorkingSet.h"
#include "TextModeWorkingSetHighlighting.h"
#include "TextProcessing.h"
#include "TextModeIndexedTextLine.h"
#include <Base/CFPtr.h>
#include <Utility/FontExtras.h>
#include <cstdint>
#include <list>
#include <mutex>
#include <unordered_map>

namespace nc::viewer {

class TextModeFrame
{
public:
    struct Source {
        std::shared_ptr<const TextModeWorkingSet> working_set;
        // TODO: should be a span of styles instead
        std::shared_ptr<const TextModeWorkingSetHighlighting> working_set_highlighting; // optional
        double wrapping_width = 10000.;
        int tab_spaces = 4;
        CTFontRef font = nullptr;
        nc::utility::FontGeometryInfo font_info;
        std::array<CGColorRef, hl::kStyleCount> foreground_colors = {};
    };

    TextModeFrame(const Source &_source);
    TextModeFrame(const TextModeFrame &) = delete;
    TextModeFrame(TextModeFrame &&) = delete;
    ~TextModeFrame();
    TextModeFrame &operator=(const TextModeFrame &) = delete;
    TextModeFrame &operator=(TextModeFrame &&) = delete;

    [[nodiscard]] const std::vector<TextModeIndexedTextLine> &Lines() const noexcept;
    [[nodiscard]] bool Empty() const noexcept;
    /** Returns the number of IndexedTextLine lines in the frame. */
    [[nodiscard]] int LinesNumber() const noexcept;
    [[nodiscard]] const TextModeIndexedTextLine &Line(int _index) const;
    /**
     * Lazily materializes and caches a 0-based CTLineRef for line `_index` (covering
     * [Line(_index).UniCharsStart(), Line(_index).UniCharsEnd())).
     * Callers converting string indices must offset by Line(_index).UniCharsStart().
     */
    [[nodiscard]] base::CFPtr<CTLineRef> MaterializeLine(int _index) const;
    [[nodiscard]] double LineWidth(int _index) const;
    [[nodiscard]] CGSize Bounds() const noexcept;

    /**
     * Returns an index of a character which corresponds to the pixel specified by _position.
     * If _position is located before the first character in the line, index of the first character
     * in the line will be returned. If _position is located after the last character in the line,
     * the index of the last character in the line + 1 will be returned.
     * This function assumes top-bottom Y coordidates increase.
     * (0., 0.) is assumed to be at the left-top corner of the first line.
     * This function guarantees to return a value in the range of [0, m_WorkinSet->Length()].
     * This function performs not a strict hit-testing, but instead it returns an index of caret
     * position which would correspond to the _position see CTLineGetStringIndexForPosition()
     * for more details.
     */
    [[nodiscard]] int CharIndexForPosition(CGPoint _position) const;

    /** Returns an index for a line corresponding to _position.
     * If _position is above any exisiting lines - will return -1.
     * If _position is below any exisiting lines - will return LinesNumber().
     * This function guarantees to return a value in the range of [-1, LinesNumber()].
     */
    [[nodiscard]] int LineIndexForPosition(CGPoint _position) const;

    /**
     * Returns a range [characters_begin, characters_end) corresponding a word substring in a
     * specified position. That's a behaviour of double-click selection.
     * Will always return a valid range, which can be empty.
     */
    [[nodiscard]] std::pair<int, int> WordRangeForPosition(CGPoint _position) const;

    /**
     * Returns the wrapping width which used to layout out this frame.
     */
    [[nodiscard]] double WrappingWidth() const noexcept;

    /**
     * Returns the underlying immutable working set.
     */
    [[nodiscard]] const TextModeWorkingSet &WorkingSet() const noexcept;

    /**
     * Returns the info on the font used to lay out the frame.
     */
    [[nodiscard]] const nc::utility::FontGeometryInfo &FontGeometryInfo() const noexcept;

    [[nodiscard]] CTFontRef Font() const noexcept;
    [[nodiscard]] int TabSpaces() const noexcept;
    [[nodiscard]] base::CFPtr<CGColorRef> ForegroundColor(hl::Style _style) const;
    [[nodiscard]] std::shared_ptr<const TextModeWorkingSetHighlighting> Highlighting() const;

    /**
     * Updates syntax highlighting for the existing working set and clears cached CTLines
     * without re-splitting lines or re-measuring layout bounds.
     */
    void UpdateHighlighting(std::shared_ptr<const TextModeWorkingSetHighlighting> _highlighting);

    /**
     * Updates foreground colors (e.g. after appearance changes) and clears cached CTLines
     * without re-splitting lines or re-measuring layout bounds.
     */
    void UpdateForegroundColors(const std::array<CGColorRef, hl::kStyleCount> &_colors);

private:
    static constexpr size_t kMaxCachedCTLines = 512;

    struct StyleSnapshot {
        uint64_t generation = 0;
        std::array<base::CFPtr<CGColorRef>, hl::kStyleCount> foreground_colors;
        std::shared_ptr<const TextModeWorkingSetHighlighting> highlighting;
        bool has_styles = false;
    };

    [[nodiscard]] base::CFPtr<CTLineRef> BuildCTLineForIndex(int _index, const StyleSnapshot &_snapshot) const;

    std::shared_ptr<const TextModeWorkingSet> m_WorkingSet;
    std::shared_ptr<const TextModeWorkingSetHighlighting> m_Highlighting;
    std::vector<TextModeIndexedTextLine> m_Lines;
    base::CFPtr<CTFontRef> m_Font;
    base::CFPtr<CTParagraphStyleRef> m_ParagraphStyle;
    std::array<base::CFPtr<CGColorRef>, hl::kStyleCount> m_ForegroundColors;
    bool m_HasStyles = false;
    int m_TabSpaces = 4;
    mutable std::mutex m_CacheMutex;
    uint64_t m_CacheGeneration = 0;
    mutable std::list<std::pair<int, base::CFPtr<CTLineRef>>> m_CTLineLRU;
    mutable std::unordered_map<int, std::list<std::pair<int, base::CFPtr<CTLineRef>>>::iterator> m_CTLineMap;
    nc::utility::FontGeometryInfo m_FontInfo;
    CGSize m_Bounds;
    double m_WrappingWidth = 0.;
};

} // namespace nc::viewer
