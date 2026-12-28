// Copyright (C) 2019-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once

#include "HexModeFrame.h"

#include <optional>

namespace nc::viewer {

/****
 * Horizontal layout:
 * (left_inset)[address](address_columns_gap)[column1](columns_gap)..(columns_snippet_gap)
 * [snippet]
 */
class HexModeLayout
{
public:
    struct ScrollOffset {
        int row = 0;
        double smooth = 0.;
        [[nodiscard]] ScrollOffset WithoutSmoothOffset() const noexcept;
    };
    struct Source {
        std::shared_ptr<const HexModeFrame> frame;
        CGSize view_size; // full width and height above the inspector
        ScrollOffset scroll_offset;
        long file_size;
        double header_height = 0.;
        double horizontal_offset = 0.;
    };
    struct HoverHit {
        int local_byte_index = -1; // [0, WorkingSet().BytesLength())
        int local_char_index = -1; // [0, WorkingSet().Length()) or -1
        int row_index = -1;
        bool in_snippet = false;
        bool operator==(const HoverHit &) const noexcept = default;
    };
    struct ScrollerPosition {
        double position = 0.;
        double proportion = 1.;
    };
    struct Gaps {
        double left_inset = 4.;
        double address_columns_gap = 32.;
        double between_columns_gap = 16.;
        double columns_snippet_gap = 32.;
    };
    struct ColumnConfig {
        int bytes_per_column = 8;
        int number_of_columns = 2;
        [[nodiscard]] constexpr int BytesPerRow() const noexcept { return bytes_per_column * number_of_columns; }
        bool operator==(const ColumnConfig &) const noexcept = default;
    };
    struct HorizontalOffsets {
        double address;
        double snippet;
        std::vector<double> columns;
    };
    enum class HitPart : uint8_t {
        Address,
        AddressColumsGap,
        Columns,
        ColumnsSnippetGap,
        Snippet
    };
    HexModeLayout(const Source &_source);

    [[nodiscard]] ScrollerPosition CalcScrollerPosition() const noexcept;
    [[nodiscard]] ScrollerPosition CalcHorizontalScrollerPosition() const noexcept;
    [[nodiscard]] int64_t CalcGlobalOffset() const noexcept;
    [[nodiscard]] int64_t CalcGlobalOffsetForScrollerPosition(ScrollerPosition _scroller_position) const noexcept;

    [[nodiscard]] ScrollOffset GetOffset() const noexcept;
    void SetOffset(ScrollOffset _new_offset);

    [[nodiscard]] double HeaderHeight() const noexcept;
    void SetHeaderHeight(double _header_height);

    [[nodiscard]] CGRect BodyRect() const noexcept;
    [[nodiscard]] double RowOriginY() const noexcept;
    [[nodiscard]] bool HasVerticalScroller() const noexcept;
    [[nodiscard]] bool HasHorizontalScroller() const noexcept;

    [[nodiscard]] double HorizontalOffset() const noexcept;
    void SetHorizontalOffset(double _offset);

    [[nodiscard]] double ContentWidth() const noexcept;
    [[nodiscard]] double MaxHorizontalOffset() const noexcept;

    [[nodiscard]] static ColumnConfig ChooseAutoLayoutForWidth(double _available_width,
                                                               const nc::utility::FontGeometryInfo &_font_info,
                                                               int _digits_in_address,
                                                               const Gaps &_gaps) noexcept;

    [[nodiscard]] static int ChooseColumnsForWidth(double _available_width,
                                                   const nc::utility::FontGeometryInfo &_font_info,
                                                   int _digits_in_address,
                                                   int _bytes_per_column,
                                                   const Gaps &_gaps) noexcept;

    /** Number of rows that can theoretically fit in the view without being clipped */
    [[nodiscard]] int RowsInView() const noexcept;
    [[nodiscard]] int MaxTopRow() const noexcept;
    void ClampVerticalOffset() noexcept;

    void SetFileSize(int64_t _file_size);

    void SetFrame(std::shared_ptr<const HexModeFrame> _new_frame);

    void SetViewSize(CGSize _new_view_size);
    void SetViewport(std::shared_ptr<const HexModeFrame> _frame, CGSize _size, double _header_height);

    [[nodiscard]] std::optional<int> FindRowToScrollWithGlobalOffset(int64_t _global_offset) const noexcept;
    [[nodiscard]] int64_t WindowPositionForGlobalOffset(int64_t _global_offset) const noexcept;

    /** Frame row indices [first, end) intersecting the clipped body, including partially visible rows. */
    [[nodiscard]] std::pair<int, int> VisibleRows() const noexcept;

    void SetGaps(Gaps _gaps);
    [[nodiscard]] Gaps GetGaps() const noexcept;

    [[nodiscard]] HorizontalOffsets CalcHorizontalOffsets() const noexcept;

    /**
     * Does a primitive hit-testing, considering only a horizontal position.
     * Does not take into consideration any real row of the frame.
     */
    [[nodiscard]] HitPart HitTest(double _x) const;

    /**
     * Returns a range [x1, x2) which should be highlighted in columns to reflect a selected
     * range(_bytes_selection) inside a working set. Returns {0., 0.} if there's no intersection.
     */
    [[nodiscard]] std::pair<double, double> CalcColumnSelectionBackground(CFRange _bytes_selection,
                                                                          int _row,
                                                                          int _colum,
                                                                          const HorizontalOffsets &_offsets) const;

    /**
     * Returns a range [x1, x2) which should be highlighted in a snippet to reflect a selected
     * range(_chars_selection) inside a working set. Returns {0., 0.} if there's no intersection.
     */
    [[nodiscard]] std::pair<double, double>
    CalcSnippetSelectionBackground(CFRange _chars_selection, int _row, const HorizontalOffsets &_offsets) const;

    /**
     * Returns an index of a row which corresponds to the specified Y coordinate.
     * If the coordinate is above any existing content, -1 is returned.
     * If the coordinate is below any existing content, Frame->NumberOfRow() is returned.
     */
    [[nodiscard]] int RowIndexFromYCoordinate(double _y) const;

    /** Returns a byte offset inside a working set which corresponds to the position. */
    [[nodiscard]] int ByteOffsetFromColumnHit(CGPoint _position) const;

    /** Returns a char offset inside a working set which corresponds to the position. */
    [[nodiscard]] int CharOffsetFromSnippetHit(CGPoint _position) const;

    /**
     * Exact byte/character hit-test for hover cross-highlight and double-click.
     * Returns std::nullopt when hitting the header, address column, gaps, or outside content.
     */
    [[nodiscard]] std::optional<HoverHit> HitTestByte(CGPoint _position) const;

    static int FindEqualVerticalOffsetForRebuiltFrame(const HexModeFrame &old_frame,
                                                      const int old_vertical_offset,
                                                      const HexModeFrame &new_frame);

    /**
     * Returns a pair of indices [start, end) which represents selection with given:
     * - originally existed selection, which is taken into consideration when _modifiying_existing
     *   is true;
     * - first mouse hit index;
     * - current mouse hit index.
     */
    static std::pair<int, int> MergeSelection(CFRange _existing_selection,
                                              bool _modifiying_existing,
                                              int _first_mouse_hit_index,
                                              int _current_mouse_hit_index) noexcept;

private:
    [[nodiscard]] int64_t LastScrollGlobalOffset() const noexcept;
    [[nodiscard]] int64_t RequiredPageEnd(int64_t _top) const noexcept;
    [[nodiscard]] std::optional<int> VisibleBoundaryRowForY(double _y) const noexcept;
    void ClampHorizontalOffset() noexcept;

    std::shared_ptr<const HexModeFrame> m_Frame;
    CGSize m_ViewSize;
    ScrollOffset m_ScrollOffset;
    int64_t m_FileSize = 0;
    double m_HeaderHeight = 0.;
    double m_HorizontalOffset = 0.;
    Gaps m_Gaps;
};

inline double HexModeLayout::HeaderHeight() const noexcept
{
    return m_HeaderHeight;
}

inline double HexModeLayout::HorizontalOffset() const noexcept
{
    return m_HorizontalOffset;
}

inline HexModeLayout::ScrollOffset HexModeLayout::GetOffset() const noexcept
{
    return m_ScrollOffset;
}

inline HexModeLayout::ScrollOffset HexModeLayout::ScrollOffset::WithoutSmoothOffset() const noexcept
{
    ScrollOffset offset;
    offset.row = row;
    return offset;
}

inline HexModeLayout::Gaps HexModeLayout::GetGaps() const noexcept
{
    return m_Gaps;
}

} // namespace nc::viewer
