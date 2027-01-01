// Copyright (C) 2019-2025 Michael Kazakov. Subject to GNU General Public License version 3.
#include "Tests.h"
#include "TextModeFrame.h"
#include "TextModeWorkingSet.h"
#include <Utility/Encodings.h>
#include <Base/algo.h>

#include <algorithm>
#include <atomic>
#include <numeric>
#include <thread>
#include <vector>

#define PREFIX "TextModeFrame "

namespace TestModeFrameTests {

using nc::viewer::TextModeFrame;
using nc::viewer::TextModeWorkingSet;

static std::shared_ptr<const TextModeWorkingSet> ProduceWorkingSet(const char16_t *_chars, int _chars_number);
static std::shared_ptr<const TextModeFrame> ProduceFrame(std::shared_ptr<const TextModeWorkingSet> _working_set,
                                                         double _wrapping_width,
                                                         int _tab_spaces,
                                                         CTFontRef _font);

TEST_CASE(PREFIX "Does proper hit-test")
{
    const auto font = CTFontCreateWithName(CFSTR("Menlo-Regular"), 13., nullptr);
    const auto release_font = at_scope_end([&] { CFRelease(font); });
    const auto str = u"01234"
                     "\x0A"
                     "56789";
    const auto len = std::char_traits<char16_t>::length(str);
    const auto frame = ProduceFrame(ProduceWorkingSet(str, len), 10000., 4, font);
    CHECK(frame->CharIndexForPosition({-50., -50.}) == 0);
    CHECK(frame->CharIndexForPosition({-50., 5.}) == 0);
    CHECK(frame->CharIndexForPosition({0., 5.}) == 0);
    CHECK(frame->CharIndexForPosition({2., 5.}) == 0);
    CHECK(frame->CharIndexForPosition({3., 5.}) == 0);
    CHECK(frame->CharIndexForPosition({4., 5.}) == 1);
    CHECK(frame->CharIndexForPosition({5., 5.}) == 1);
    CHECK(frame->CharIndexForPosition({6., 5.}) == 1);
    CHECK(frame->CharIndexForPosition({7., 5.}) == 1);
    CHECK(frame->CharIndexForPosition({8., 5.}) == 1);
    CHECK(frame->CharIndexForPosition({9., 5.}) == 1);
    CHECK(frame->CharIndexForPosition({10., 5.}) == 1);
    CHECK(frame->CharIndexForPosition({11., 5.}) == 1);
    CHECK(frame->CharIndexForPosition({12., 5.}) == 2);
    CHECK(frame->CharIndexForPosition({100., 5.}) == 5);
    CHECK(frame->CharIndexForPosition({-50., 15.}) == 6);
    CHECK(frame->CharIndexForPosition({2., 15.}) == 6);
    CHECK(frame->CharIndexForPosition({100., 15.}) == 11);
    CHECK(frame->CharIndexForPosition({100., 100.}) == 11);
}

TEST_CASE(PREFIX "Properly selects text by words")
{
    const auto font = CTFontCreateWithName(CFSTR("Menlo-Regular"), 13., nullptr);
    const auto release_font = at_scope_end([&] { CFRelease(font); });
    const auto str = u"01234"
                     "\x0A"
                     "56789";
    const auto len = std::char_traits<char16_t>::length(str);
    const auto frame = ProduceFrame(ProduceWorkingSet(str, len), 10000., 4, font);
    CHECK(frame->WordRangeForPosition({-100., -100.}).first == 0);
    CHECK(frame->WordRangeForPosition({-100., -100.}).second == 5);
    CHECK(frame->WordRangeForPosition({-100., 5.}).first == 0);
    CHECK(frame->WordRangeForPosition({-100., 5.}).second == 5);
    CHECK(frame->WordRangeForPosition({4., 5.}).first == 0);
    CHECK(frame->WordRangeForPosition({4., 5.}).second == 5);
    CHECK(frame->WordRangeForPosition({10., 5.}).first == 0);
    CHECK(frame->WordRangeForPosition({10., 5.}).second == 5);
    CHECK(frame->WordRangeForPosition({100., 5.}).first == 5);
    CHECK(frame->WordRangeForPosition({100., 5.}).second == 6);
    CHECK(frame->WordRangeForPosition({-100., 100.}).first == 6);
    CHECK(frame->WordRangeForPosition({-100., 100.}).second == 11);
    CHECK(frame->WordRangeForPosition({100., 100.}).first == 6);
    CHECK(frame->WordRangeForPosition({100., 100.}).second == 11);
}

TEST_CASE(PREFIX "Lazy CTLine materialization and LRU cache handle large frames accurately")
{
    const auto font = CTFontCreateWithName(CFSTR("Menlo-Regular"), 13., nullptr);
    const auto release_font = at_scope_end([&] { CFRelease(font); });
    std::u16string text;
    text.reserve(size_t{800} * 24);
    for( int i = 0; i < 800; ++i ) {
        text.append(u"0123456789abcdef");
        if( i == 400 )
            text.append(u"_widest_line_here");
        text.push_back(u'\n');
    }
    const auto ws = ProduceWorkingSet(text.data(), static_cast<int>(text.size()));
    const auto frame = ProduceFrame(ws, 10000., 4, font);
    REQUIRE(frame->LinesNumber() == 800);
    // Bounds width should reflect the widest line (line 400) even without materializing all 800 lines up front.
    CHECK(frame->Bounds().width == Catch::Approx(frame->LineWidth(400)).margin(1.0));
    // Materializing more than kMaxCachedCTLines (512) lines evicts cleanly and still supports re-materializing line 0.
    for( int i = 0; i < 700; ++i )
        REQUIRE(frame->MaterializeLine(i).get() != nullptr);
    REQUIRE(frame->MaterializeLine(0).get() != nullptr);
    // Hit testing on a line beyond the cache window returns working-set-global char index.
    const double line650_y = (650.5) * frame->FontGeometryInfo().LineHeight();
    const int hit = frame->CharIndexForPosition(CGPoint{.x = 0., .y = line650_y});
    CHECK(hit == frame->Line(650).UniCharsStart());
}

TEST_CASE(PREFIX "Handles narrow wrapping widths and empty working sets safely")
{
    const auto font = CTFontCreateWithName(CFSTR("Menlo-Regular"), 13., nullptr);
    const auto release_font = at_scope_end([&] { CFRelease(font); });

    // Empty working set must not crash or return invalid range on WordRangeForPosition.
    const auto empty_ws = ProduceWorkingSet(u"", 0);
    const auto empty_frame = ProduceFrame(empty_ws, 100., 4, font);
    CHECK(empty_frame->LinesNumber() == 0);
    const auto empty_word = empty_frame->WordRangeForPosition(CGPoint{.x = 0., .y = 0.});
    CHECK(empty_word.first == 0);
    CHECK(empty_word.second == 0);

    // Wrapping width narrower than a single glyph must still advance by at least 1 character per line.
    const auto narrow_str = u"abcdef";
    const auto narrow_ws = ProduceWorkingSet(narrow_str, 6);
    const auto narrow_frame = ProduceFrame(narrow_ws, 1.0, 4, font);
    CHECK(narrow_frame->LinesNumber() >= 6);
    for( int i = 0; i < narrow_frame->LinesNumber(); ++i )
        CHECK(narrow_frame->MaterializeLine(i).get() != nullptr);
}

TEST_CASE(PREFIX "UpdateHighlighting invalidates CTLine cache without rebuilding lines")
{
    const auto font = CTFontCreateWithName(CFSTR("Menlo-Regular"), 13., nullptr);
    const auto release_font = at_scope_end([&] { CFRelease(font); });

    const auto ws = ProduceWorkingSet(u"int x = 42;\nreturn x;", 21);
    TextModeFrame::Source source;
    source.working_set = ws;
    source.wrapping_width = 1000.;
    source.tab_spaces = 4;
    source.font = font;
    source.font_info = nc::utility::FontGeometryInfo{font};
    source.foreground_colors.fill(CGColorGetConstantColor(kCGColorBlack));

    TextModeFrame frame{source};
    const auto initial_bounds = frame.Bounds();
    const auto initial_lines = frame.LinesNumber();
    const auto line0_before = frame.MaterializeLine(0);
    REQUIRE(line0_before.get() != nullptr);

    frame.UpdateHighlighting(nullptr);
    const auto line0_after = frame.MaterializeLine(0);
    REQUIRE(line0_after.get() != nullptr);
    CHECK(line0_after.get() != line0_before.get());
    CHECK(frame.LinesNumber() == initial_lines);
    CHECK(frame.Bounds().width == initial_bounds.width);
    CHECK(frame.Bounds().height == initial_bounds.height);
}

TEST_CASE(PREFIX "UpdateForegroundColors generation prevents stale CTLine cache poisoning under concurrency")
{
    const auto font = CTFontCreateWithName(CFSTR("Menlo-Regular"), 13., nullptr);
    const auto release_font = at_scope_end([&] { CFRelease(font); });

    std::u16string text;
    for( int i = 0; i < 32; ++i )
        text.append(u"line_content_for_cache_generation_test\n");
    const auto ws = ProduceWorkingSet(text.data(), static_cast<int>(text.size()));

    const CGColorRef black = CGColorGetConstantColor(kCGColorBlack);
    const CGColorRef white = CGColorGetConstantColor(kCGColorWhite);

    TextModeFrame::Source source;
    source.working_set = ws;
    source.wrapping_width = 1000.;
    source.tab_spaces = 4;
    source.font = font;
    source.font_info = nc::utility::FontGeometryInfo{font};
    source.foreground_colors.fill(black);

    TextModeFrame frame{source};

    const auto run_color_of = [](CTLineRef _line) -> CGColorRef {
        const CFArrayRef runs = CTLineGetGlyphRuns(_line);
        if( runs == nullptr || CFArrayGetCount(runs) == 0 )
            return nullptr;
        const auto run = static_cast<CTRunRef>(CFArrayGetValueAtIndex(runs, 0));
        const CFDictionaryRef attrs = CTRunGetAttributes(run);
        if( attrs == nullptr )
            return nullptr;
        return static_cast<CGColorRef>(
            const_cast<void *>(CFDictionaryGetValue(attrs, kCTForegroundColorAttributeName)));
    };

    std::array<CGColorRef, nc::viewer::hl::kStyleCount> white_colors{};
    white_colors.fill(white);
    std::array<CGColorRef, nc::viewer::hl::kStyleCount> black_colors{};
    black_colors.fill(black);

    std::atomic<bool> stop{false};
    std::thread reader([&] {
        int iter = 0;
        while( !stop.load(std::memory_order_relaxed) ) {
            const auto ctline = frame.MaterializeLine(iter % frame.LinesNumber());
            const auto fg = frame.ForegroundColor(nc::viewer::hl::Style::Default);
            (void)ctline;
            (void)fg;
            ++iter;
        }
    });

    for( int i = 0; i < 60; ++i ) {
        frame.UpdateForegroundColors((i % 2 == 0) ? white_colors : black_colors);
        frame.UpdateHighlighting(nullptr);
    }
    frame.UpdateForegroundColors(white_colors);
    stop.store(true, std::memory_order_relaxed);
    reader.join();

    // After final UpdateForegroundColors(white_colors), no stale black CTLine may reside in cache.
    const auto final_fg = frame.ForegroundColor(nc::viewer::hl::Style::Default);
    REQUIRE(final_fg.get() != nullptr);
    CHECK(CFEqual(final_fg.get(), white) != 0);
    for( int i = 0; i < frame.LinesNumber(); ++i ) {
        const auto ctline = frame.MaterializeLine(i);
        REQUIRE(ctline.get() != nullptr);
        const CGColorRef c = run_color_of(ctline.get());
        REQUIRE(c != nullptr);
        CHECK(CFEqual(c, white) != 0);
    }
}

static std::shared_ptr<const TextModeFrame> ProduceFrame(std::shared_ptr<const TextModeWorkingSet> _working_set,
                                                         double _wrapping_width,
                                                         int _tab_spaces,
                                                         CTFontRef _font)
{
    TextModeFrame::Source source;
    source.working_set = _working_set;
    source.wrapping_width = _wrapping_width;
    source.tab_spaces = _tab_spaces;
    source.font = _font;
    source.font_info = nc::utility::FontGeometryInfo{_font};
    source.foreground_colors.fill(CGColorGetConstantColor(kCGColorBlack));
    return std::make_shared<TextModeFrame>(source);
}

static std::shared_ptr<const TextModeWorkingSet> ProduceWorkingSet(const char16_t *_chars, const int _chars_number)
{
    std::vector<int> offsets(static_cast<size_t>(std::max(_chars_number, 1)), 0);
    for( int i = 0; i < _chars_number; ++i )
        offsets[static_cast<size_t>(i)] = i * 2;
    TextModeWorkingSet::Source source;
    source.unprocessed_characters = _chars;
    source.mapping_to_byte_offsets = offsets.data();
    source.characters_number = _chars_number;
    source.bytes_offset = 0;
    source.bytes_length = _chars_number * 2;
    return std::make_shared<TextModeWorkingSet>(source);
}

} // namespace TestModeFrameTests

#undef PREFIX
