// Copyright (C) 2019-2025 Michael Kazakov. Subject to GNU General Public License version 3.
#include "Tests.h"
#include "TextProcessing.h"
#include "TextModeIndexedTextLine.h"
#include <Utility/StringExtras.h>
#include <Utility/Encodings.h>
#include <Utility/FontExtras.h>
#include <Base/algo.h>

#include <cstdint>
#include <limits>
#include <string>

namespace TextProcessingTest {

using namespace nc::viewer;

TEST_CASE("SplitStringIntoLines breaks lines on wrapping width")
{
    const auto str = u"0123456789";
    const auto len = std::char_traits<char16_t>::length(str);
    SECTION("precisely divisible")
    {
        const auto lines = SplitStringIntoLines(str, len, 40., 10., 10.);
        REQUIRE(lines.size() == 3);
        CHECK(lines[0].first == 0);
        CHECK(lines[0].second == 4);
        CHECK(lines[1].first == 4);
        CHECK(lines[1].second == 4);
        CHECK(lines[2].first == 8);
        CHECK(lines[2].second == 2);
    }
    SECTION("no overflow")
    {
        const auto lines = SplitStringIntoLines(str, len, 40., 9., 10.);
        REQUIRE(lines.size() == 3);
        CHECK(lines[0].first == 0);
        CHECK(lines[0].second == 4);
        CHECK(lines[1].first == 4);
        CHECK(lines[1].second == 4);
        CHECK(lines[2].first == 8);
        CHECK(lines[2].second == 2);
    }
}

TEST_CASE("SplitStringIntoLines breaks lines 0xA or 0xD")
{
    const auto str = u"0123"
                     "\x0A"
                     "4567"
                     "\x0D"
                     "89";
    const auto len = std::char_traits<char16_t>::length(str);
    const auto lines = SplitStringIntoLines(str, len, 1000., 10., 10.);
    REQUIRE(lines.size() == 3);
    CHECK(lines[0].first == 0);
    CHECK(lines[0].second == 5);
    CHECK(lines[1].first == 5);
    CHECK(lines[1].second == 5);
    CHECK(lines[2].first == 10);
    CHECK(lines[2].second == 2);
}

TEST_CASE("SplitStringIntoLines handles tabs")
{
    SECTION("one tab")
    {
        const auto str = u"aaa	aaa	aa	a	a";
        const auto len = std::char_traits<char16_t>::length(str);
        const auto lines = SplitStringIntoLines(str, len, 50., 10., 40.);
        REQUIRE(lines.size() == 4);
        CHECK(lines[0].first == 0);
        CHECK(lines[0].second == 5);
        CHECK(lines[1].first == 5);
        CHECK(lines[1].second == 4);
        CHECK(lines[2].first == 9);
        CHECK(lines[2].second == 3);
        CHECK(lines[3].first == 12);
        CHECK(lines[3].second == 2);
    }
    SECTION("two tabs")
    {
        const auto str = u"\taa\ta";
        const auto len = std::char_traits<char16_t>::length(str);
        const auto lines = SplitStringIntoLines(str, len, 80., 10., 40.);
        REQUIRE(lines.size() == 2);
        CHECK(lines[0].first == 0);
        CHECK(lines[0].second == 4);
        CHECK(lines[1].first == 4);
        CHECK(lines[1].second == 1);
    }
}

TEST_CASE("SplitStringIntoLines handles double-sized characters")
{
    const auto str = u"百000";
    const auto len = std::char_traits<char16_t>::length(str);
    const auto lines = SplitStringIntoLines(str, len, 20., 10., 40.);
    REQUIRE(lines.size() == 3);
    CHECK(lines[0].first == 0);
    CHECK(lines[0].second == 1);
    CHECK(lines[1].first == 1);
    CHECK(lines[1].second == 2);
    CHECK(lines[2].first == 3);
    CHECK(lines[2].second == 1);
}

TEST_CASE("FindFirstControlSymbolToClean and CleanUnicodeControlSymbols across NEON/scalar lengths")
{
    // Test boundary lengths around 8-char16_t NEON vectors.
    for( const int len : {0, 1, 7, 8, 9, 15, 16, 17, 31, 32, 33, 64} ) {
        std::u16string clean(static_cast<size_t>(len), u'A');
        if( len >= 3 ) {
            clean[0] = u'\t';
            clean[static_cast<size_t>(len - 1)] = u'\n';
        }
        if( len >= 5 )
            clean[2] = u'中';
        CHECK(FindFirstControlSymbolToClean(clean.data(), len) == -1);
        std::u16string copy = clean;
        CleanUnicodeControlSymbols(copy.data(), len);
        CHECK(copy == clean);
    }

    SECTION("Control characters at every position including NEON lane edges")
    {
        for( const int pos : {0, 1, 7, 8, 9, 15, 16, 23, 24} ) {
            std::u16string buf(32, u'x');
            buf[static_cast<size_t>(pos)] = static_cast<char16_t>(0x01);
            CHECK(FindFirstControlSymbolToClean(buf.data(), 32) == pos);
            CleanUnicodeControlSymbols(buf.data(), 32);
            CHECK(buf[static_cast<size_t>(pos)] == u' ');
            CHECK(FindFirstControlSymbolToClean(buf.data(), 32) == -1);
        }

        // DEL (0x7F) and NUL (0x00)
        std::u16string del_buf = u"01234567\x7F"
                                 u"abcdefgh";
        CHECK(FindFirstControlSymbolToClean(del_buf.data(), static_cast<int>(del_buf.size())) == 8);
        CleanUnicodeControlSymbols(del_buf.data(), static_cast<int>(del_buf.size()));
        CHECK(del_buf[8] == u' ');
    }

    SECTION("CRLF straddling 8-char NEON vector boundary vs standalone CR")
    {
        // Index 7 is '\r' (last lane of first NEON vector), index 8 is '\n' (first lane of second vector).
        std::u16string buf = u"0123456\r\nabcdefg\rxyz";
        CHECK(FindFirstControlSymbolToClean(buf.data(), static_cast<int>(buf.size())) == 7);
        CleanUnicodeControlSymbols(buf.data(), static_cast<int>(buf.size()));
        CHECK(buf[7] == u' ');
        CHECK(buf[8] == u'\n');
        // Standalone CR at index 16 stays '\r' (Wait: CleanUnicodeControlSymbols keeps standalone '\r'!)
        CHECK(buf[16] == u'\r');
        CHECK(FindFirstControlSymbolToClean(buf.data(), static_cast<int>(buf.size())) == -1);
    }
}

TEST_CASE("SplitStringIntoLinesWithWidest tracks top-8 widest lines and matches SplitStringIntoLines")
{
    std::u16string text;
    for( int i = 0; i < 40; ++i ) {
        if( i == 13 )
            text.append(u"012345678901234567890123456789_widest_1\n");
        else if( i == 27 )
            text.append(u"\t\t\twide_with_tabs_01234567890123456789\n");
        else
            text.append(u"short\n");
    }

    const auto res = SplitStringIntoLinesWithWidest(text.data(), static_cast<int>(text.size()), 1000., 10., 40.);
    const auto legacy = SplitStringIntoLines(text.data(), static_cast<int>(text.size()), 1000., 10., 40.);
    CHECK(res.lines == legacy);
    REQUIRE(res.lines.size() == 40);

    bool found_13 = false;
    bool found_27 = false;
    for( const int idx : res.widest_line_indices ) {
        if( idx == 13 )
            found_13 = true;
        if( idx == 27 )
            found_27 = true;
    }
    CHECK(found_13);
    CHECK(found_27);
}

TEST_CASE("SplitStringIntoLinesWithWidest handles non-finite, huge, and negative wrapping widths safely")
{
    const std::u16string text = u"alpha\tbeta\ngamma\rdelta";
    const int len = static_cast<int>(text.size());

    for( const double huge_w : {std::numeric_limits<double>::infinity(), 1e30} ) {
        const auto res = SplitStringIntoLinesWithWidest(text.data(), len, huge_w, 10., 40.);
        REQUIRE(res.lines.size() == 3);
        CHECK(res.lines[0] == std::pair<int, int>{0, 11});
        CHECK(res.lines[1] == std::pair<int, int>{11, 6});
        CHECK(res.lines[2] == std::pair<int, int>{17, 5});
    }

    const auto nan_res =
        SplitStringIntoLinesWithWidest(text.data(), len, std::numeric_limits<double>::quiet_NaN(), 10., 40.);
    REQUIRE(nan_res.lines.size() == 3);
    CHECK(nan_res.lines[0] == std::pair<int, int>{0, 11});

    const auto neg_res = SplitStringIntoLinesWithWidest(u"abc", 3, -1000., 10., 40.);
    REQUIRE(neg_res.lines.size() == 3);
    CHECK(neg_res.lines[0] == std::pair<int, int>{0, 1});
    CHECK(neg_res.lines[1] == std::pair<int, int>{1, 1});
    CHECK(neg_res.lines[2] == std::pair<int, int>{2, 1});
}

} // namespace TextProcessingTest
