// Copyright (C) 2019-2025 Michael Kazakov. Subject to GNU General Public License version 3.
#include "Tests.h"
#include "TextModeWorkingSet.h"
#include "HexModeProcessing.h"
#include "HexModeFrame.h"
#include "HexModeLayout.h"
#include <Utility/Encodings.h>
#include <Base/algo.h>

#define PREFIX "HexModeLayout "

namespace HexModeLayoutTests {

using namespace nc::viewer;
using Catch::Approx;

static std::shared_ptr<const TextModeWorkingSet>
ProduceWorkingSet(const char *_chars, int _chars_number, long _ws_offset = 0);
static std::shared_ptr<const HexModeFrame>
ProduceFrame(const std::shared_ptr<const TextModeWorkingSet> &ws, const char *_chars, int _chars_number);

static std::unique_ptr<HexModeLayout> ProduceLayout(std::shared_ptr<const HexModeFrame> _frame);

TEST_CASE(PREFIX "Correctly performs a hit-test on columns")
{
    const auto string = std::string(10000, 'X');
    const auto ws = ProduceWorkingSet(string.data(), static_cast<int>(string.length()));
    const auto frame = ProduceFrame(ws, string.data(), static_cast<int>(string.length()));
    const auto layout = ProduceLayout(frame);
    const auto offsets = layout->CalcHorizontalOffsets();
    const auto fc = offsets.columns.front();
    const auto fs = offsets.snippet;

    CHECK(layout->ByteOffsetFromColumnHit({fc - 64., 8.}) == 0);
    CHECK(layout->ByteOffsetFromColumnHit({fc + 10., 8.}) == 0);
    CHECK(layout->ByteOffsetFromColumnHit({fc + 14., 8.}) == 0);
    CHECK(layout->ByteOffsetFromColumnHit({fc + 20., 8.}) == 1);
    CHECK(layout->ByteOffsetFromColumnHit({fc + 36., 8.}) == 1);
    CHECK(layout->ByteOffsetFromColumnHit({fc + 174., 8.}) == 7);
    CHECK(layout->ByteOffsetFromColumnHit({fc + 374., 8.}) == 15);
    CHECK(layout->ByteOffsetFromColumnHit({fc + 386., 8.}) == 16);
    CHECK(layout->ByteOffsetFromColumnHit({fc + 374., 22.}) == 31);
    CHECK(layout->ByteOffsetFromColumnHit({fc + 386., 22.}) == 32);
    CHECK(layout->CharOffsetFromSnippetHit({fs - 50., 8.}) == 0);
    CHECK(layout->CharOffsetFromSnippetHit({fs + 3., 8.}) == 0);
    CHECK(layout->CharOffsetFromSnippetHit({fs + 10., 8.}) == 1);
    CHECK(layout->CharOffsetFromSnippetHit({fs + 121., 8.}) == 15);
    CHECK(layout->CharOffsetFromSnippetHit({fs + 178., 8.}) == 16);
}

TEST_CASE(PREFIX "Correctly calculates a selection background range")
{
    const auto string = std::string(100, 'X');
    const auto ws = ProduceWorkingSet(string.data(), static_cast<int>(string.length()));
    const auto frame = ProduceFrame(ws, string.data(), static_cast<int>(string.length()));
    const auto layout = ProduceLayout(frame);
    const auto offsets = layout->CalcHorizontalOffsets();
    const auto fc = offsets.columns.front();
    const auto fs = offsets.snippet;

    {
        const auto sel = layout->CalcColumnSelectionBackground({.location = 1000, .length = 1}, 0, 0, offsets);
        CHECK(sel.first == 0.);
        CHECK(sel.second == 0.);
    }
    {
        const auto sel = layout->CalcColumnSelectionBackground({.location = 0, .length = 1}, 0, 0, offsets);
        CHECK(sel.first == Approx(fc + 0.));
        CHECK(sel.second == Approx(fc + 16.));
    }
    {
        const auto sel = layout->CalcColumnSelectionBackground({.location = 0, .length = 2}, 0, 0, offsets);
        CHECK(sel.first == Approx(fc + 0.));
        CHECK(sel.second == Approx(fc + 40.));
    }
    {
        const auto sel = layout->CalcColumnSelectionBackground({.location = 7, .length = 1}, 0, 0, offsets);
        CHECK(sel.first == Approx(fc + 164.));
        CHECK(sel.second == Approx(fc + 181.));
    }
    {
        const auto sel = layout->CalcColumnSelectionBackground({.location = 0, .length = 8}, 0, 0, offsets);
        CHECK(sel.first == Approx(fc + 0.));
        CHECK(sel.second == Approx(fc + 181.));
    }
    {
        const auto sel = layout->CalcSnippetSelectionBackground({.location = 1000, .length = 1}, 0, offsets);
        CHECK(sel.first == 0.);
        CHECK(sel.second == 0.);
    }
    {
        const auto sel = layout->CalcSnippetSelectionBackground({.location = 0, .length = 1}, 0, offsets);
        CHECK(sel.first == Approx(fs + 0.));
        CHECK(sel.second == Approx(fs + 8.));
    }
    {
        const auto sel = layout->CalcSnippetSelectionBackground({.location = 0, .length = 2}, 0, offsets);
        CHECK(sel.first == Approx(fs + 0.));
        CHECK(sel.second == Approx(fs + 16.));
    }
    {
        const auto sel = layout->CalcSnippetSelectionBackground({.location = 0, .length = 1000}, 0, offsets);
        CHECK(sel.first == Approx(fs + 0.));
        CHECK(sel.second == Approx(fs + 126.));
    }
    {
        const auto sel = layout->CalcSnippetSelectionBackground({.location = 1, .length = 1000}, 0, offsets);
        CHECK(sel.first == Approx(fs + 7.));
        CHECK(sel.second == Approx(fs + 126.));
    }
    {
        const auto sel = layout->CalcSnippetSelectionBackground({.location = 1, .length = 3}, 0, offsets);
        CHECK(sel.first == Approx(fs + 7.));
        CHECK(sel.second == Approx(fs + 32.));
    }
}

TEST_CASE(PREFIX "Adaptive columns, header height, and horizontal scroll")
{
    const auto font = CTFontCreateWithName(CFSTR("Menlo-Regular"), 13., nullptr);
    const auto release_font = at_scope_end([&] { CFRelease(font); });
    const nc::utility::FontGeometryInfo fi{font};
    const HexModeLayout::Gaps gaps{
        .left_inset = 8., .address_columns_gap = 24., .between_columns_gap = 14., .columns_snippet_gap = 24.};
    CHECK(HexModeLayout::ChooseColumnsForWidth(420., fi, 8, 8, gaps) == 1);
    CHECK(HexModeLayout::ChooseColumnsForWidth(760., fi, 8, 8, gaps) == 2);
    CHECK(HexModeLayout::ChooseColumnsForWidth(950., fi, 8, 8, gaps) == 3);
    CHECK(HexModeLayout::ChooseColumnsForWidth(1400., fi, 8, 8, gaps) == 4);

    const HexModeLayout::Gaps modern_gaps{
        .left_inset = 8., .address_columns_gap = 16., .between_columns_gap = 10., .columns_snippet_gap = 16.};
    CHECK(HexModeLayout::ChooseAutoLayoutForWidth(420., fi, 8, modern_gaps) ==
          HexModeLayout::ColumnConfig{.bytes_per_column = 8, .number_of_columns = 1});
    CHECK(HexModeLayout::ChooseAutoLayoutForWidth(520., fi, 8, modern_gaps) ==
          HexModeLayout::ColumnConfig{.bytes_per_column = 4, .number_of_columns = 3});
    CHECK(HexModeLayout::ChooseAutoLayoutForWidth(630., fi, 8, modern_gaps) ==
          HexModeLayout::ColumnConfig{.bytes_per_column = 8, .number_of_columns = 2});
    CHECK(HexModeLayout::ChooseAutoLayoutForWidth(920., fi, 8, modern_gaps) ==
          HexModeLayout::ColumnConfig{.bytes_per_column = 8, .number_of_columns = 3});
    CHECK(HexModeLayout::ChooseAutoLayoutForWidth(1400., fi, 8, modern_gaps) ==
          HexModeLayout::ColumnConfig{.bytes_per_column = 8, .number_of_columns = 4});

    const auto string = std::string(128, 'A');
    const auto ws = ProduceWorkingSet(string.data(), static_cast<int>(string.length()));
    const auto frame = ProduceFrame(ws, string.data(), static_cast<int>(string.length()));
    const auto layout = ProduceLayout(frame);
    const double lh = fi.LineHeight();

    layout->SetHeaderHeight(24.);
    CHECK(layout->RowOriginY() == Approx(26.));
    CHECK(layout->RowsInView() == static_cast<int>(std::floor((1000. - layout->RowOriginY()) / lh)));
    CHECK(layout->RowIndexFromYCoordinate(10.) == -1);
    CHECK(layout->RowIndexFromYCoordinate(25.) == -1);
    CHECK(layout->RowIndexFromYCoordinate(layout->RowOriginY()) == 0);
    CHECK(layout->RowIndexFromYCoordinate(layout->RowOriginY() + lh + 1.) == 1);

    const auto unshifted = layout->CalcHorizontalOffsets();
    const double content_w = layout->ContentWidth();
    layout->SetViewSize(CGSizeMake(300., 500.));
    REQUIRE(content_w > 300.);
    const auto hpos_start = layout->CalcHorizontalScrollerPosition();
    CHECK(hpos_start.proportion == Approx(300. / content_w));
    CHECK(hpos_start.position == Approx(0.));

    layout->SetHorizontalOffset(50.);
    const auto shifted = layout->CalcHorizontalOffsets();
    CHECK(shifted.address == Approx(unshifted.address - 50.));
    CHECK(shifted.columns.front() == Approx(unshifted.columns.front() - 50.));
    CHECK(shifted.snippet == Approx(unshifted.snippet - 50.));

    // Clamps when growing view width
    layout->SetHorizontalOffset(99999.);
    CHECK(layout->HorizontalOffset() == Approx(layout->MaxHorizontalOffset()));
    layout->SetViewSize(CGSizeMake(2000., 500.));
    CHECK(layout->HorizontalOffset() == Approx(0.));
    CHECK(layout->CalcHorizontalScrollerPosition().proportion == Approx(1.));
}

TEST_CASE(PREFIX "HitTestByte maps hex columns, snippet, and multi-byte UTF-8")
{
    const auto string = std::string{reinterpret_cast<const char *>(u8"HiПр")}; // 2 + 4 = 6 bytes, 4 chars
    const auto ws = ProduceWorkingSet(string.data(), static_cast<int>(string.length()));
    const auto frame = ProduceFrame(ws, string.data(), static_cast<int>(string.length()));
    const auto layout = ProduceLayout(frame);
    layout->SetHeaderHeight(20.);
    const auto offsets = layout->CalcHorizontalOffsets();
    const double symb_w = frame->FontInfo().PreciseMonospaceWidth();
    const double y_row0 = 25.;

    // Header & address column return nullopt
    CHECK_FALSE(layout->HitTestByte({.x = offsets.columns.front() + 2., .y = 5.}));
    CHECK_FALSE(layout->HitTestByte({.x = offsets.address + 2., .y = y_row0}));

    // First hex byte ('H')
    const auto h0 = layout->HitTestByte({.x = offsets.columns.front() + 1., .y = y_row0});
    REQUIRE(h0.has_value());
    CHECK(h0->local_byte_index == 0);
    CHECK(h0->local_char_index == 0);
    CHECK(h0->row_index == 0);
    CHECK_FALSE(h0->in_snippet);

    // Second byte of UTF-8 'П' (byte index 3 -> maps back to char index 2)
    const auto h3 = layout->HitTestByte({.x = offsets.columns.front() + (3 * symb_w * 3.) + 1., .y = y_row0});
    REQUIRE(h3.has_value());
    CHECK(h3->local_byte_index == 3);
    CHECK(h3->local_char_index == 2);
    CHECK_FALSE(h3->in_snippet);

    // Snippet hit on 'П' (char index 2 -> byte index 2)
    const auto s2 = layout->HitTestByte({.x = offsets.snippet + (2.2 * symb_w), .y = y_row0});
    REQUIRE(s2.has_value());
    CHECK(s2->in_snippet);
    CHECK(s2->local_char_index == 2);
    CHECK(s2->local_byte_index == 2);

    // Beyond row content returns nullopt
    CHECK_FALSE(layout->HitTestByte({.x = offsets.columns.front() + (7 * symb_w * 3.), .y = y_row0}));
    CHECK_FALSE(layout->HitTestByte({.x = offsets.snippet + 200., .y = y_row0}));
}

TEST_CASE(PREFIX "Partial last row scrolling, window seeking, and drag boundary clamping")
{
    SECTION("Partial last row and RowsInView() == 0")
    {
        const std::string data(100, 'B'); // 7 rows at 16 B/row (last row has 4 bytes)
        const auto ws = ProduceWorkingSet(data.data(), static_cast<int>(data.size()));
        const auto frame = ProduceFrame(ws, data.data(), static_cast<int>(data.size()));
        const double lh = frame->FontInfo().LineHeight();

        HexModeLayout::Source src;
        src.frame = frame;
        src.file_size = 100;
        src.header_height = 20.;
        // Height allows exactly 3 rows: header(20) + top_inset(2) + 3 * lh
        src.view_size = CGSizeMake(900., 22. + (3. * lh) + 0.5);
        HexModeLayout layout{src};

        CHECK(layout.RowsInView() == 3);
        CHECK(layout.MaxTopRow() == 4);
        CHECK(layout.HasVerticalScroller());
        CHECK(layout.FindRowToScrollWithGlobalOffset(100) == 4);
        CHECK(layout.CalcGlobalOffsetForScrollerPosition({.position = 1., .proportion = 0.5}) == 64);

        layout.SetOffset({.row = 4, .smooth = 0.});
        CHECK(layout.CalcScrollerPosition().position == Approx(1.));

        // Clamping out-of-range row and bounce smooth offset at EOF
        layout.SetOffset({.row = 99, .smooth = 5.});
        layout.ClampVerticalOffset();
        CHECK(layout.GetOffset().row == 4);
        CHECK(layout.GetOffset().smooth == Approx(0.));

        // Tiny viewport with RowsInView() == 0 still scrolls safely to final row
        layout.SetViewSize(CGSizeMake(900., 24.));
        CHECK(layout.RowsInView() == 0);
        CHECK(layout.MaxTopRow() == 6);
        CHECK(layout.HasVerticalScroller());
        CHECK(layout.FindRowToScrollWithGlobalOffset(100) == 6);
    }

    SECTION("Multi-window seeking uses WindowPositionForGlobalOffset and rejects partial trailing pages")
    {
        const std::string win_data(1024, 'C');
        const auto ws = ProduceWorkingSet(win_data.data(), static_cast<int>(win_data.size()), 0);
        const auto frame = ProduceFrame(ws, win_data.data(), static_cast<int>(win_data.size()));
        const double lh = frame->FontInfo().LineHeight();

        HexModeLayout::Source src;
        src.frame = frame;
        src.file_size = 10000;
        src.header_height = 20.;
        src.view_size = CGSizeMake(900., 22. + (10. * lh) + 0.5);
        HexModeLayout layout{src};

        REQUIRE(layout.RowsInView() == 10);
        // Offset 960 starts row 60, needing 160 bytes (960..1120) which exceeds window end 1024
        CHECK_FALSE(layout.FindRowToScrollWithGlobalOffset(960).has_value());
        const int64_t new_win = layout.WindowPositionForGlobalOffset(960);
        CHECK(new_win <= 960);
        CHECK(new_win + 1024 >= 960 + 160);

        // Seeking EOF when window doesn't reach EOF requests EOF window
        CHECK_FALSE(layout.FindRowToScrollWithGlobalOffset(10000).has_value());
        CHECK(layout.WindowPositionForGlobalOffset(10000) == 10000 - 1024);
    }

    SECTION("Drag above or below body clamps to visible rows instead of BOF/EOF")
    {
        const std::string data(1600, 'D'); // 100 rows
        const auto ws = ProduceWorkingSet(data.data(), static_cast<int>(data.size()));
        const auto frame = ProduceFrame(ws, data.data(), static_cast<int>(data.size()));
        const double lh = frame->FontInfo().LineHeight();

        HexModeLayout::Source src;
        src.frame = frame;
        src.file_size = 1600;
        src.header_height = 20.;
        src.view_size = CGSizeMake(900., 22. + (4. * lh));
        src.scroll_offset = {.row = 10, .smooth = 0.};
        HexModeLayout layout{src};

        const auto [vis_first, vis_end] = layout.VisibleRows();
        CHECK(vis_first == 9);
        CHECK(vis_end == 14);
        CHECK(layout.ByteOffsetFromColumnHit({.x = 200., .y = 5.}) == 9 * 16);
        CHECK(layout.ByteOffsetFromColumnHit({.x = 200., .y = 999.}) == 14 * 16);
        CHECK(layout.CharOffsetFromSnippetHit({.x = 600., .y = 5.}) == 9 * 16);
        CHECK(layout.CharOffsetFromSnippetHit({.x = 600., .y = 999.}) == 14 * 16);
    }

    SECTION("Top 2px inset maps smooth-scrolled rows and 1px body height stays non-empty")
    {
        const std::string data(1600, 'E'); // 100 rows
        const auto ws = ProduceWorkingSet(data.data(), static_cast<int>(data.size()));
        const auto frame = ProduceFrame(ws, data.data(), static_cast<int>(data.size()));
        const double lh = frame->FontInfo().LineHeight();

        // At row=0, smooth=0, y inside [header_height, RowOriginY()) still returns -1 via floor.
        {
            HexModeLayout::Source src;
            src.frame = frame;
            src.file_size = 1600;
            src.header_height = 20.;
            src.view_size = CGSizeMake(900., 22. + (4. * lh));
            src.scroll_offset = {.row = 0, .smooth = 0.};
            HexModeLayout layout{src};
            CHECK(layout.RowIndexFromYCoordinate(21.5) == -1);
        }

        // At row=10, smooth=+1.0, row 10 starts at y=21.0 (inside the 2px top inset).
        // y=21.5 must hit row 10 and respect X rather than clamping to the top boundary row.
        {
            HexModeLayout::Source src;
            src.frame = frame;
            src.file_size = 1600;
            src.header_height = 20.;
            src.view_size = CGSizeMake(900., 22. + (4. * lh));
            src.scroll_offset = {.row = 10, .smooth = 1.0};
            HexModeLayout layout{src};

            const auto offsets = layout.CalcHorizontalOffsets();
            const double symb_w = frame->FontInfo().PreciseMonospaceWidth();
            CHECK(layout.RowIndexFromYCoordinate(21.5) == 10);
            CHECK(layout.ByteOffsetFromColumnHit({.x = offsets.columns.front() + (3. * symb_w * 3.) + 1., .y = 21.5}) ==
                  (10 * 16) + 3);
            CHECK(layout.CharOffsetFromSnippetHit({.x = offsets.snippet + (3.2 * symb_w), .y = 21.5}) == (10 * 16) + 3);
        }

        // 1px body height [20, 21) with row=10, smooth=+0.5 intersects row 9 -> {9, 10}.
        {
            HexModeLayout::Source src;
            src.frame = frame;
            src.file_size = 1600;
            src.header_height = 20.;
            src.view_size = CGSizeMake(900., 21.);
            src.scroll_offset = {.row = 10, .smooth = 0.5};
            HexModeLayout layout{src};

            const auto [first, end] = layout.VisibleRows();
            CHECK(first == 9);
            CHECK(end == 10);
        }
    }

    SECTION("CharOffsetFromSnippetHit handles zero-character continuation row safely")
    {
        const std::string data = std::string(15, 'A') + std::string{reinterpret_cast<const char *>(u8"\U0001F600")};
        const auto ws = ProduceWorkingSet(data.data(), static_cast<int>(data.size()));
        const auto frame = ProduceFrame(ws, data.data(), static_cast<int>(data.size()));
        REQUIRE(frame->NumberOfRows() == 2);
        REQUIRE(frame->RowAtIndex(1).CharsNum() == 0);

        const auto layout = ProduceLayout(frame);
        const double lh = frame->FontInfo().LineHeight();
        const auto offsets = layout->CalcHorizontalOffsets();
        const int hit =
            layout->CharOffsetFromSnippetHit({.x = offsets.snippet + 20., .y = layout->RowOriginY() + lh + 2.});
        CHECK(hit == frame->RowAtIndex(1).CharsStart());
    }
}

static std::shared_ptr<const TextModeWorkingSet>
ProduceWorkingSet(const char *_chars, const int _chars_number, long _ws_offset)
{
    const auto utf16_chars = std::make_unique<unsigned short[]>(_chars_number);
    const auto utf16_chars_offsets = std::make_unique<unsigned[]>(_chars_number);
    size_t utf16_length = 0;
    nc::utility::InterpretAsUnichar(nc::utility::Encoding::ENCODING_UTF8,
                                    reinterpret_cast<const unsigned char *>(_chars),
                                    _chars_number,
                                    utf16_chars.get(),
                                    utf16_chars_offsets.get(),
                                    &utf16_length);
    auto source = TextModeWorkingSet::Source{};
    source.unprocessed_characters = reinterpret_cast<const char16_t *>(utf16_chars.get());
    source.mapping_to_byte_offsets = reinterpret_cast<const int *>(utf16_chars_offsets.get());
    source.characters_number = static_cast<int>(utf16_length);
    source.bytes_offset = _ws_offset;
    source.bytes_length = static_cast<int>(_chars_number);
    return std::make_shared<TextModeWorkingSet>(source);
}

static std::shared_ptr<const HexModeFrame>
ProduceFrame(const std::shared_ptr<const TextModeWorkingSet> &ws, const char *_chars, const int _chars_number)
{
    const auto font = CTFontCreateWithName(CFSTR("Menlo-Regular"), 13., nullptr);
    const auto release_font = at_scope_end([&] { CFRelease(font); });
    HexModeFrame::Source source;
    source.working_set = ws;
    source.raw_bytes_begin = reinterpret_cast<const std::byte *>(_chars);
    source.raw_bytes_end = reinterpret_cast<const std::byte *>(_chars) + _chars_number;
    source.font = font;
    source.font_info = nc::utility::FontGeometryInfo{font};
    source.foreground_color = CGColorGetConstantColor(kCGColorBlack);
    source.digits_in_address = 10;
    source.bytes_per_column = 8;
    source.number_of_columns = 2;
    return std::make_shared<HexModeFrame>(source);
}

static std::unique_ptr<HexModeLayout> ProduceLayout(std::shared_ptr<const HexModeFrame> _frame)
{
    HexModeLayout::Source source;
    source.frame = _frame;
    source.view_size = CGSizeMake(1000., 1000.);
    source.file_size = _frame->WorkingSet().BytesLength();
    return std::make_unique<HexModeLayout>(source);
}

} // namespace HexModeLayoutTests

#undef PREFIX
