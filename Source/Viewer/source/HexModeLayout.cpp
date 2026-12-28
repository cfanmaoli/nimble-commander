// Copyright (C) 2019-2024 Michael Kazakov. Subject to GNU General Public License version 3.
#include "HexModeLayout.h"
#include <Base/CFRange.h>
#include <algorithm>
#include <array>
#include <cmath>

namespace nc::viewer {

namespace {

constexpr double g_ContentRightInset = 8.;
constexpr double g_RowTopInset = 2.;

double ComputeTotalContentWidth(const nc::utility::FontGeometryInfo &_font_info,
                                int _digits_in_address,
                                int _bytes_per_column,
                                int _num_columns,
                                const HexModeLayout::Gaps &_gaps) noexcept
{
    const double symb_width = _font_info.PreciseMonospaceWidth();
    const double address_width = static_cast<double>(_digits_in_address) * symb_width;
    const double column_width = (static_cast<double>(_bytes_per_column) * (symb_width * 3.)) - symb_width;
    const double columns_total = (static_cast<double>(_num_columns) * column_width) +
                                 (static_cast<double>(std::max(0, _num_columns - 1)) * _gaps.between_columns_gap);
    const double snippet_width = static_cast<double>(_bytes_per_column * _num_columns) * symb_width;
    return _gaps.left_inset + address_width + _gaps.address_columns_gap + columns_total + _gaps.columns_snippet_gap +
           snippet_width + g_ContentRightInset;
}

} // namespace

HexModeLayout::HexModeLayout(const Source &_source)
{
    m_Frame = _source.frame;
    m_ViewSize = _source.view_size;
    m_ScrollOffset = _source.scroll_offset;
    m_FileSize = _source.file_size;
    m_HeaderHeight = std::max(0., _source.header_height);
    m_HorizontalOffset = _source.horizontal_offset;
    ClampHorizontalOffset();
}

int64_t HexModeLayout::LastScrollGlobalOffset() const noexcept
{
    if( m_FileSize <= 0 )
        return 0;
    const int64_t bytes_per_row = m_Frame->BytesPerRow();
    const int64_t final_row = (m_FileSize - 1) / bytes_per_row;
    const int64_t last_top_row = std::max<int64_t>(0, final_row - std::max(1, RowsInView()) + 1);
    // If the read window is shorter than the body, even the first byte of the EOF window
    // can be later than the ideal top row. A partially aligned first row starts there.
    const int64_t eof_window_start = m_FileSize - static_cast<int64_t>(m_Frame->WorkingSet().BytesLength());
    return std::max(last_top_row * bytes_per_row, eof_window_start);
}

HexModeLayout::ScrollerPosition HexModeLayout::CalcScrollerPosition() const noexcept
{
    const int64_t last_offset = LastScrollGlobalOffset();
    if( last_offset == 0 )
        return {};
    const int64_t capacity = static_cast<int64_t>(RowsInView()) * m_Frame->BytesPerRow();
    const int64_t visible_bytes =
        std::min<int64_t>(capacity, static_cast<int64_t>(m_Frame->WorkingSet().BytesLength()));
    return {.position = std::clamp(static_cast<double>(CalcGlobalOffset()) / static_cast<double>(last_offset), 0., 1.),
            .proportion = static_cast<double>(visible_bytes) / static_cast<double>(m_FileSize)};
}

HexModeLayout::ScrollerPosition HexModeLayout::CalcHorizontalScrollerPosition() const noexcept
{
    const double content_w = ContentWidth();
    const double body_w = BodyRect().size.width;
    if( content_w > body_w && body_w > 0. )
        return {.position = std::clamp(m_HorizontalOffset / (content_w - body_w), 0., 1.),
                .proportion = std::clamp(body_w / content_w, 0., 1.)};
    return {};
}

CGRect HexModeLayout::BodyRect() const noexcept
{
    const double width = std::max(0., m_ViewSize.width);
    const double bottom = std::max(0., m_ViewSize.height);
    const double top = std::min(m_HeaderHeight, bottom);
    return CGRectMake(0., top, width, bottom - top);
}

double HexModeLayout::RowOriginY() const noexcept
{
    return m_HeaderHeight + g_RowTopInset;
}

bool HexModeLayout::HasVerticalScroller() const noexcept
{
    return LastScrollGlobalOffset() > 0;
}

bool HexModeLayout::HasHorizontalScroller() const noexcept
{
    return BodyRect().size.width > 0. && MaxHorizontalOffset() > 0.;
}

int HexModeLayout::RowsInView() const noexcept
{
    const double height = std::max(0., CGRectGetMaxY(BodyRect()) - RowOriginY());
    return static_cast<int>(std::floor(height / m_Frame->FontInfo().LineHeight()));
}

int HexModeLayout::MaxTopRow() const noexcept
{
    return std::max(0, m_Frame->NumberOfRows() - std::max(1, RowsInView()));
}

void HexModeLayout::ClampVerticalOffset() noexcept
{
    const int row = std::clamp(m_ScrollOffset.row, 0, MaxTopRow());
    if( row != m_ScrollOffset.row )
        m_ScrollOffset = {.row = row};
    const auto &ws = m_Frame->WorkingSet();
    if( (row == 0 && ws.GlobalOffset() == 0 && m_ScrollOffset.smooth < 0.) ||
        (row == MaxTopRow() &&
         static_cast<int64_t>(ws.GlobalOffset()) + static_cast<int64_t>(ws.BytesLength()) == m_FileSize &&
         m_ScrollOffset.smooth > 0.) ) {
        m_ScrollOffset.smooth = 0.;
    }
}

void HexModeLayout::ClampHorizontalOffset() noexcept
{
    m_HorizontalOffset = std::clamp(m_HorizontalOffset, 0., MaxHorizontalOffset());
}

void HexModeLayout::SetFrame(std::shared_ptr<const HexModeFrame> _new_frame)
{
    assert(_new_frame);
    m_Frame = std::move(_new_frame);
    ClampHorizontalOffset();
}

void HexModeLayout::SetViewSize(CGSize _new_view_size)
{
    m_ViewSize = _new_view_size;
    ClampHorizontalOffset();
}

void HexModeLayout::SetViewport(std::shared_ptr<const HexModeFrame> _frame, CGSize _size, double _header_height)
{
    assert(_frame);
    m_Frame = std::move(_frame);
    m_ViewSize = _size;
    m_HeaderHeight = std::max(0., _header_height);
    ClampHorizontalOffset();
}

void HexModeLayout::SetOffset(ScrollOffset _new_offset)
{
    m_ScrollOffset = _new_offset;
}

void HexModeLayout::SetHeaderHeight(double _header_height)
{
    m_HeaderHeight = std::max(0., _header_height);
    ClampHorizontalOffset();
}

void HexModeLayout::SetHorizontalOffset(double _offset)
{
    m_HorizontalOffset = std::clamp(_offset, 0., MaxHorizontalOffset());
}

double HexModeLayout::ContentWidth() const noexcept
{
    return ComputeTotalContentWidth(
        m_Frame->FontInfo(), m_Frame->DigitsInAddress(), m_Frame->BytesPerColumn(), m_Frame->NumberOfColumns(), m_Gaps);
}

double HexModeLayout::MaxHorizontalOffset() const noexcept
{
    return std::max(0., ContentWidth() - BodyRect().size.width);
}

HexModeLayout::ColumnConfig HexModeLayout::ChooseAutoLayoutForWidth(double _available_width,
                                                                    const nc::utility::FontGeometryInfo &_font_info,
                                                                    int _digits_in_address,
                                                                    const Gaps &_gaps) noexcept
{
    constexpr std::array<ColumnConfig, 4> candidates{{
        {.bytes_per_column = 8, .number_of_columns = 4}, // 32 bytes
        {.bytes_per_column = 8, .number_of_columns = 3}, // 24 bytes
        {.bytes_per_column = 8, .number_of_columns = 2}, // 16 bytes
        {.bytes_per_column = 4, .number_of_columns = 3}, // 12 bytes
    }};
    for( const auto &cfg : candidates ) {
        if( ComputeTotalContentWidth(
                _font_info, _digits_in_address, cfg.bytes_per_column, cfg.number_of_columns, _gaps) <=
            _available_width ) {
            return cfg;
        }
    }
    return {.bytes_per_column = 8, .number_of_columns = 1};
}

int HexModeLayout::ChooseColumnsForWidth(double _available_width,
                                         const nc::utility::FontGeometryInfo &_font_info,
                                         int _digits_in_address,
                                         int _bytes_per_column,
                                         const Gaps &_gaps) noexcept
{
    for( const int cols : {4, 3, 2} ) {
        if( ComputeTotalContentWidth(_font_info, _digits_in_address, _bytes_per_column, cols, _gaps) <=
            _available_width ) {
            return cols;
        }
    }
    return 1;
}

int64_t HexModeLayout::RequiredPageEnd(int64_t _top) const noexcept
{
    const int64_t stride = m_Frame->BytesPerRow();
    // The first row can start partway through an aligned row. Fill the remaining
    // rows, limited by EOF and by what can fit in one read window. Subtract before
    // adding so the exclusive end is representable even near INT64_MAX.
    const int64_t page_bytes = (static_cast<int64_t>(std::max(1, RowsInView())) * stride) - (_top % stride);
    return _top + std::min<int64_t>(
                      {page_bytes, static_cast<int64_t>(m_Frame->WorkingSet().BytesLength()), m_FileSize - _top});
}

std::optional<int> HexModeLayout::FindRowToScrollWithGlobalOffset(int64_t _global_offset) const noexcept
{
    if( _global_offset < 0 || _global_offset > m_FileSize )
        return std::nullopt;
    if( m_Frame->Empty() )
        return m_FileSize == 0 ? std::optional{0} : std::nullopt;

    const auto &ws = m_Frame->WorkingSet();
    const int64_t window_start = ws.GlobalOffset();
    const int64_t window_end = window_start + static_cast<int64_t>(ws.BytesLength());
    if( _global_offset >= LastScrollGlobalOffset() )
        return window_end == m_FileSize ? std::optional{MaxTopRow()} : std::nullopt;
    if( _global_offset < window_start || _global_offset >= window_end )
        return std::nullopt;

    const auto &rows = m_Frame->Rows();
    const int row = HexModeFrame::FindFloorClosest(
        rows.data(), rows.data() + rows.size(), static_cast<int>(_global_offset - window_start));
    const int64_t top = window_start + rows[row].BytesStart();
    if( row <= MaxTopRow() && RequiredPageEnd(top) <= window_end )
        return row;
    return std::nullopt;
}

int64_t HexModeLayout::WindowPositionForGlobalOffset(int64_t _global_offset) const noexcept
{
    assert(_global_offset >= 0 && _global_offset <= m_FileSize);
    const int64_t window_size = static_cast<int64_t>(m_Frame->WorkingSet().BytesLength());
    if( window_size <= 0 || m_FileSize <= window_size )
        return 0;
    const int64_t max_pos = m_FileSize - window_size;
    if( _global_offset >= LastScrollGlobalOffset() )
        return max_pos;

    const int64_t in_row = _global_offset % m_Frame->BytesPerRow();
    // A window smaller than a row may not even contain the target if aligned.
    if( in_row >= window_size )
        return std::min(_global_offset, max_pos);
    const int64_t top = _global_offset - in_row;
    const int64_t centered = std::min<int64_t>(_global_offset - (window_size / 2), top);
    return std::clamp(std::max(centered, RequiredPageEnd(top) - window_size), int64_t{0}, max_pos);
}

int64_t HexModeLayout::CalcGlobalOffsetForScrollerPosition(ScrollerPosition _scroller_position) const noexcept
{
    const int64_t last_offset = LastScrollGlobalOffset();
    if( _scroller_position.position <= 0. )
        return 0;
    if( _scroller_position.position >= 1. )
        return last_offset;
    return static_cast<int64_t>(std::round(_scroller_position.position * static_cast<double>(last_offset)));
}

int64_t HexModeLayout::CalcGlobalOffset() const noexcept
{
    const auto working_set_pos = m_Frame->WorkingSet().GlobalOffset();
    const auto first_row_index = m_ScrollOffset.row;
    if( first_row_index >= 0 && first_row_index < m_Frame->NumberOfRows() )
        return working_set_pos + static_cast<long>(m_Frame->RowAtIndex(first_row_index).BytesStart());
    else
        return working_set_pos;
}

int HexModeLayout::FindEqualVerticalOffsetForRebuiltFrame(const HexModeFrame &old_frame,
                                                          const int old_vertical_offset,
                                                          const HexModeFrame &new_frame)
{
    if( &old_frame.WorkingSet() == &new_frame.WorkingSet() ) {
        if( old_vertical_offset < 0 ) {
            // offseting the old frame before the first row => offset remains the same
            return old_vertical_offset;
        }
        else if( old_vertical_offset >= old_frame.NumberOfRows() ) {
            // offseting the old frame after the last row => keep the delta the same
            const auto delta_offset = old_vertical_offset - old_frame.NumberOfRows();
            return new_frame.NumberOfRows() + delta_offset;
        }
        else {
            // some old line was an offset target - find the closest equivalent line in the
            // new frame.
            const auto &old_line = old_frame.RowAtIndex(old_vertical_offset);
            const auto old_byte_offset = old_line.BytesStart();
            const auto closest = HexModeFrame::FindClosest(
                new_frame.Rows().data(), new_frame.Rows().data() + new_frame.NumberOfRows(), old_byte_offset);
            return closest;
        }
    }
    else {
        const auto old_global_offset = old_frame.WorkingSet().GlobalOffset();
        const auto new_global_offset = new_frame.WorkingSet().GlobalOffset();

        if( old_vertical_offset < 0 ) {
            // this situation is rather weird, so let's just clamp the offset
            return 0;
        }
        else if( old_vertical_offset >= old_frame.NumberOfRows() ) {
            // offseting the old frame after the last row => find the equivalent row
            // and offset that one by the same rows delta
            const auto delta_offset = old_vertical_offset - old_frame.NumberOfRows();
            if( old_frame.NumberOfRows() == 0 )
                return delta_offset;
            const auto &last_old_line = old_frame.RowAtIndex(old_frame.NumberOfRows() - 1);
            const auto old_byte_offset = last_old_line.BytesStart();
            const auto new_byte_offset = old_byte_offset + old_global_offset - new_global_offset;
            if( new_byte_offset < 0 || new_byte_offset > std::numeric_limits<int>::max() )
                return 0; // can't possibly satisfy
            const auto closest = HexModeFrame::FindClosest(new_frame.Rows().data(),
                                                           new_frame.Rows().data() + new_frame.NumberOfRows(),
                                                           static_cast<int>(new_byte_offset));
            return closest + delta_offset;
        }
        else {
            // general case - get the line and find the closest in the new frame
            const auto &old_line = old_frame.RowAtIndex(old_vertical_offset);
            const auto old_byte_offset = old_line.BytesStart();
            const auto new_byte_offset = old_byte_offset + old_global_offset - new_global_offset;
            if( new_byte_offset < 0 || new_byte_offset > std::numeric_limits<int>::max() )
                return 0; // can't possibly satisfy
            const auto closest = HexModeFrame::FindClosest(new_frame.Rows().data(),
                                                           new_frame.Rows().data() + new_frame.NumberOfRows(),
                                                           static_cast<int>(new_byte_offset));
            return closest;
        }
    }
}

void HexModeLayout::SetGaps(Gaps _gaps)
{
    m_Gaps = _gaps;
    ClampHorizontalOffset();
}

HexModeLayout::HorizontalOffsets HexModeLayout::CalcHorizontalOffsets() const noexcept
{
    HorizontalOffsets offsets;
    offsets.address = m_Gaps.left_inset - m_HorizontalOffset;

    const auto symb_width = m_Frame->FontInfo().PreciseMonospaceWidth();
    const auto address_width = m_Frame->DigitsInAddress() * symb_width;
    const auto column_width = (m_Frame->BytesPerColumn() * (symb_width * 3)) - symb_width;
    const auto number_of_columns = m_Frame->NumberOfColumns();

    double x = offsets.address + address_width + m_Gaps.address_columns_gap;
    offsets.columns.resize(number_of_columns);
    for( int i = 0; i < number_of_columns; ++i ) {
        offsets.columns[i] = std::floor(x);
        x += column_width;
        if( i != number_of_columns - 1 )
            x += m_Gaps.between_columns_gap;
    }

    x += m_Gaps.columns_snippet_gap;
    offsets.snippet = std::floor(x);
    return offsets;
}

HexModeLayout::HitPart HexModeLayout::HitTest(double _x) const
{
    const auto offsets = CalcHorizontalOffsets();
    const auto gaps = m_Gaps;
    if( _x < offsets.columns.front() - gaps.address_columns_gap )
        return HitPart::Address;
    if( _x < offsets.columns.front() )
        return HitPart::AddressColumsGap;
    if( _x < offsets.snippet - gaps.columns_snippet_gap )
        return HitPart::Columns;
    if( _x < offsets.snippet )
        return HitPart::ColumnsSnippetGap;
    return HitPart::Snippet;
}

int HexModeLayout::RowIndexFromYCoordinate(const double _y) const
{
    if( _y < RowOriginY() )
        return -1;
    if( _y >= CGRectGetMaxY(BodyRect()) )
        return m_Frame->NumberOfRows();
    const double relative_y = _y - RowOriginY() + m_ScrollOffset.smooth;
    const auto index = m_ScrollOffset.row + static_cast<int>(std::floor(relative_y / m_Frame->FontInfo().LineHeight()));
    if( index < 0 )
        return -1;
    if( index >= m_Frame->NumberOfRows() )
        return m_Frame->NumberOfRows();
    return index;
}

std::pair<int, int> HexModeLayout::VisibleRows() const noexcept
{
    const auto body = BodyRect();
    const auto relative_row = [&](double y) {
        return (y - RowOriginY() + m_ScrollOffset.smooth) / m_Frame->FontInfo().LineHeight();
    };
    const int count = m_Frame->NumberOfRows();
    const auto clamp_row = [&](double relative) {
        return static_cast<int>(
            std::clamp(static_cast<double>(m_ScrollOffset.row) + relative, 0., static_cast<double>(count)));
    };
    const double first_y = std::max(CGRectGetMinY(body), RowOriginY());
    const auto first = clamp_row(std::floor(relative_row(first_y)));
    const auto end = CGRectIsEmpty(body) ? first : clamp_row(std::ceil(relative_row(CGRectGetMaxY(body))));
    return {first, end};
}

std::optional<int> HexModeLayout::VisibleBoundaryRowForY(double _y) const noexcept
{
    const auto body = BodyRect();
    // A drag above or below the body goes to the first or past-the-last
    // visible row boundary, independent of x. Inside the body, use the actual hit.
    if( _y < RowOriginY() )
        return VisibleRows().first;
    if( _y >= CGRectGetMaxY(body) )
        return VisibleRows().second;
    return std::nullopt;
}

int HexModeLayout::ByteOffsetFromColumnHit(CGPoint _position) const
{
    const auto boundary = VisibleBoundaryRowForY(_position.y);
    const auto row_index = boundary ? *boundary : RowIndexFromYCoordinate(_position.y);
    if( row_index < 0 )
        return 0;
    if( row_index >= m_Frame->NumberOfRows() )
        return m_Frame->WorkingSet().BytesLength();

    const auto &row = m_Frame->RowAtIndex(row_index);
    if( boundary )
        return row.BytesStart();
    const auto x = _position.x;
    const auto x_offsets = CalcHorizontalOffsets();
    if( x < x_offsets.columns.front() )
        return row.BytesStart();
    if( x >= x_offsets.snippet - m_Gaps.columns_snippet_gap )
        return row.BytesEnd();

    const auto symb_width = m_Frame->FontInfo().PreciseMonospaceWidth();
    const auto bytes_per_column = m_Frame->BytesPerColumn();
    const auto column_width = (m_Frame->BytesPerColumn() * (symb_width * 3)) - symb_width;

    for( int i = 0; i < row.ColumnsNumber(); ++i ) {
        if( i != row.ColumnsNumber() - 1 && x >= x_offsets.columns[i + 1] )
            continue;

        if( x >= x_offsets.columns[i] + column_width ) {
            // hit into an inter-column-gap after the column
            return row.BytesStart() + std::min(bytes_per_column * (i + 1), row.BytesNum());
        }
        else {
            // hit into the column itself
            const auto local_x = x - x_offsets.columns[i];
            const auto triplet_fract = local_x / (symb_width * 3);
            const auto round_up = std::floor(triplet_fract) != std::floor(triplet_fract + 0.33);
            const auto local_byte = static_cast<int>(std::floor(triplet_fract)) + (round_up ? 1 : 0);
            return row.BytesStart() + std::min((bytes_per_column * i) + local_byte, row.BytesNum());
        }
    }
    return row.BytesEnd();
}

int HexModeLayout::CharOffsetFromSnippetHit(CGPoint _position) const
{
    const auto boundary = VisibleBoundaryRowForY(_position.y);
    const auto row_index = boundary ? *boundary : RowIndexFromYCoordinate(_position.y);
    if( row_index < 0 )
        return 0;
    if( row_index >= m_Frame->NumberOfRows() )
        return m_Frame->WorkingSet().Length();

    const auto &row = m_Frame->RowAtIndex(row_index);
    if( boundary )
        return row.CharsStart();
    const auto x = _position.x;
    const auto x_offsets = CalcHorizontalOffsets();
    if( x <= x_offsets.snippet || row.CharsNum() == 0 )
        return row.CharsStart();

    const auto ht = CTLineGetStringIndexForPosition(row.SnippetLine(), CGPointMake(x - x_offsets.snippet, 0.));
    if( ht == kCFNotFound )
        return row.CharsStart();
    return int(row.CharsStart() + ht);
}

std::optional<HexModeLayout::HoverHit> HexModeLayout::HitTestByte(CGPoint _position) const
{
    if( m_Frame->Empty() || !CGRectContainsPoint(BodyRect(), _position) )
        return std::nullopt;

    const int row_index = RowIndexFromYCoordinate(_position.y);
    if( row_index < 0 || row_index >= m_Frame->NumberOfRows() )
        return std::nullopt;

    const auto &row = m_Frame->RowAtIndex(row_index);
    const auto &ws = m_Frame->WorkingSet();
    const auto offsets = CalcHorizontalOffsets();
    const double symb_width = m_Frame->FontInfo().PreciseMonospaceWidth();
    const int bytes_per_col = m_Frame->BytesPerColumn();

    for( int i = 0; i < row.ColumnsNumber(); ++i ) {
        const double col_x = offsets.columns.at(i);
        const int bytes_in_col = row.BytesInColum(i);
        if( bytes_in_col <= 0 )
            continue;
        const double col_end = col_x + (((static_cast<double>(bytes_in_col) * 3.) - 1.) * symb_width);
        if( _position.x >= col_x && _position.x < col_end ) {
            const int slot = std::clamp(
                static_cast<int>(std::floor((_position.x - col_x) / (symb_width * 3.))), 0, bytes_in_col - 1);
            const int local_byte = row.BytesStart() + (i * bytes_per_col) + slot;
            if( local_byte < 0 || local_byte >= ws.BytesLength() )
                return std::nullopt;

            int ch_idx = -1;
            if( ws.Length() > 0 ) {
                ch_idx = ws.ToLocalCharIndex(local_byte);
                if( ch_idx >= ws.Length() || (ch_idx >= 0 && ws.ToLocalByteOffset(ch_idx) > local_byte) )
                    ch_idx = std::max(0, ch_idx - 1);
            }
            return HoverHit{.local_byte_index = local_byte,
                            .local_char_index = ch_idx,
                            .row_index = row_index,
                            .in_snippet = false};
        }
    }

    if( _position.x >= offsets.snippet && row.CharsNum() > 0 ) {
        const double rel_x = _position.x - offsets.snippet;
        const double snippet_w = CTLineGetOffsetForStringIndex(row.SnippetLine(), row.CharsNum(), nullptr);
        if( rel_x < snippet_w ) {
            auto ht = CTLineGetStringIndexForPosition(row.SnippetLine(), CGPointMake(rel_x, 0.));
            if( ht == kCFNotFound )
                return std::nullopt;
            ht = std::clamp<CFIndex>(ht, 0, row.CharsNum() - 1);
            while( ht > 0 && rel_x < CTLineGetOffsetForStringIndex(row.SnippetLine(), ht, nullptr) )
                --ht;
            const int local_char = row.CharsStart() + static_cast<int>(ht);
            if( local_char < 0 || local_char >= ws.Length() )
                return std::nullopt;
            const int local_byte = ws.ToLocalByteOffset(local_char);
            if( local_byte < 0 || local_byte >= ws.BytesLength() )
                return std::nullopt;
            return HoverHit{.local_byte_index = local_byte,
                            .local_char_index = local_char,
                            .row_index = row_index,
                            .in_snippet = true};
        }
    }

    return std::nullopt;
}

std::pair<double, double> HexModeLayout::CalcColumnSelectionBackground(const CFRange _bytes_selection,
                                                                       const int _row_index,
                                                                       const int _columm_index,
                                                                       const HorizontalOffsets &_offsets) const
{
    const auto &row = m_Frame->RowAtIndex(_row_index);

    const auto bytes_range =
        CFRangeMake(row.BytesStart() + (_columm_index * m_Frame->BytesPerColumn()), row.BytesInColum(_columm_index));
    const auto sel_range = base::CFRangeIntersect(_bytes_selection, bytes_range);
    if( sel_range.length <= 0 )
        return {0., 0.};

    const auto local_start_byte =
        int(sel_range.location - row.BytesStart() -
            (static_cast<long>(_columm_index) * static_cast<long>(m_Frame->BytesPerColumn())));

    const auto symb_width = m_Frame->FontInfo().PreciseMonospaceWidth();
    const auto x1 = _offsets.columns.at(_columm_index) + (local_start_byte * symb_width * 3);
    const auto x2 = x1 + (static_cast<double>(sel_range.length) * symb_width * 3) - symb_width;
    return {std::floor(x1), std::ceil(x2)};
}

std::pair<double, double> HexModeLayout::CalcSnippetSelectionBackground(const CFRange _chars_selection,
                                                                        const int _row_index,
                                                                        const HorizontalOffsets &_offsets) const
{
    const auto &row = m_Frame->RowAtIndex(_row_index);
    const auto chars_range = CFRangeMake(row.CharsStart(), row.CharsNum());
    const auto sel_range = base::CFRangeIntersect(_chars_selection, chars_range);
    if( sel_range.length <= 0 ) // [      ]
        return {0., 0.};

    const auto ctline = row.SnippetLine();
    if( base::CFRangeInside(_chars_selection, chars_range) ) { // [******]
        const auto x1 = 0.;
        const auto x2 = CTLineGetOffsetForStringIndex(ctline, row.CharsNum(), nullptr);
        return {std::floor(x1) + _offsets.snippet, std::ceil(x2) + _offsets.snippet};
    }
    else if( sel_range.location == chars_range.location ) { // [****  ]
        const auto x1 = 0.;
        const auto x2 = CTLineGetOffsetForStringIndex(ctline, base::CFRangeMax(sel_range) - row.CharsStart(), nullptr);
        return {std::floor(x1) + _offsets.snippet, std::ceil(x2) + _offsets.snippet};
    }
    else { // [ ***  ]
        const auto x1 = CTLineGetOffsetForStringIndex(ctline, sel_range.location - row.CharsStart(), nullptr);
        const auto x2 = CTLineGetOffsetForStringIndex(ctline, base::CFRangeMax(sel_range) - row.CharsStart(), nullptr);
        return {std::floor(x1) + _offsets.snippet, std::ceil(x2) + _offsets.snippet};
    }
}

std::pair<int, int> HexModeLayout::MergeSelection(const CFRange _existing_selection,
                                                  const bool _modifiying_existing,
                                                  const int _first_mouse_hit_index,
                                                  const int _current_mouse_hit_index) noexcept
{
    if( !_modifiying_existing || _existing_selection.location < 0 || _existing_selection.length <= 0 ) {
        return {std::min(_first_mouse_hit_index, _current_mouse_hit_index),
                std::max(_first_mouse_hit_index, _current_mouse_hit_index)};
    }

    if( base::CFRangeInside(_existing_selection, _first_mouse_hit_index) ) {
        const auto attach_top = _first_mouse_hit_index - _existing_selection.location >
                                _existing_selection.location + _existing_selection.length - _first_mouse_hit_index;
        const auto base =
            attach_top ? static_cast<int>(_existing_selection.location)
                       : static_cast<int>(_existing_selection.location) + static_cast<int>(_existing_selection.length);
        return {std::min(base, _current_mouse_hit_index), std::max(base, _current_mouse_hit_index)};
    }
    else if( _first_mouse_hit_index < base::CFRangeMax(_existing_selection) &&
             _current_mouse_hit_index < base::CFRangeMax(_existing_selection) ) {
        const auto base = static_cast<int>(base::CFRangeMax(_existing_selection));
        return {std::min(base, _current_mouse_hit_index), std::max(base, _current_mouse_hit_index)};
    }
    else if( _first_mouse_hit_index > _existing_selection.location &&
             _current_mouse_hit_index > _existing_selection.location ) {
        const auto base = static_cast<int>(_existing_selection.location);
        return {std::min(base, _current_mouse_hit_index), std::max(base, _current_mouse_hit_index)};
    }
    else {
        return {std::min(_first_mouse_hit_index, _current_mouse_hit_index),
                std::max(_first_mouse_hit_index, _current_mouse_hit_index)};
    }
}

void HexModeLayout::SetFileSize(int64_t _file_size)
{
    m_FileSize = _file_size;
    ClampHorizontalOffset();
}

} // namespace nc::viewer
