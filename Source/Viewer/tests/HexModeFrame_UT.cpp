// Copyright (C) 2019-2025 Michael Kazakov. Subject to GNU General Public License version 3.
#include "Tests.h"
#include "TextModeWorkingSet.h"
#include "HexModeProcessing.h"
#include "HexModeFrame.h"
#include <Utility/Encodings.h>
#include <Base/algo.h>

#include <algorithm>

#define PREFIX "HexModeFrame "

namespace HexModeFrameTests {

using namespace nc::viewer;

static std::shared_ptr<const TextModeWorkingSet>
ProduceWorkingSet(const char16_t *_chars, int _chars_number, long _ws_offset = 0);

static std::shared_ptr<const TextModeWorkingSet>
ProduceWorkingSet(const char *_chars, int _chars_number, long _ws_offset = 0);

static bool Equal(CFStringRef _lhs, CFStringRef _rhs);

TEST_CASE(PREFIX "Verify lazy HexModeFrame rows against Hello, World!")
{
    const auto string = std::string{reinterpret_cast<const char *>(u8"Hello, World!")};
    const auto ws = ProduceWorkingSet(string.data(), static_cast<int>(string.length()));
    const auto font = CTFontCreateWithName(CFSTR("Menlo-Regular"), 13., nullptr);
    const auto release_font = at_scope_end([&] { CFRelease(font); });
    HexModeFrame::Source source;
    source.working_set = ws;
    source.raw_bytes_begin = reinterpret_cast<const std::byte *>(string.data());
    source.raw_bytes_end = reinterpret_cast<const std::byte *>(string.data()) + string.size();
    source.font = font;
    source.font_info = nc::utility::FontGeometryInfo{font};
    source.foreground_color = CGColorGetConstantColor(kCGColorBlack);
    source.digits_in_address = 6;
    SECTION("8 bytes per column, 2 columns")
    {
        source.bytes_per_column = 8;
        source.number_of_columns = 2;
        const HexModeFrame frame(source);
        REQUIRE(frame.NumberOfRows() == 1);
        const auto &row = frame.RowAtIndex(0);
        REQUIRE(row.ColumnsNumber() == 2);
        CHECK(Equal(row.AddressString(), CFSTR("000000")));
        CHECK(Equal(row.SnippetString(), CFSTR("Hello, World!")));
        CHECK(Equal(row.ColumnString(0), CFSTR("48 65 6C 6C 6F 2C 20 57")));
        CHECK(Equal(row.ColumnString(1), CFSTR("6F 72 6C 64 21")));
    }
    SECTION("4 bytes per column, 4 columns")
    {
        source.bytes_per_column = 4;
        source.number_of_columns = 4;
        const HexModeFrame frame(source);
        REQUIRE(frame.NumberOfRows() == 1);
        const auto &row = frame.RowAtIndex(0);
        REQUIRE(row.ColumnsNumber() == 4);
        CHECK(Equal(row.AddressString(), CFSTR("000000")));
        CHECK(Equal(row.SnippetString(), CFSTR("Hello, World!")));
        CHECK(Equal(row.ColumnString(0), CFSTR("48 65 6C 6C")));
        CHECK(Equal(row.ColumnString(1), CFSTR("6F 2C 20 57")));
        CHECK(Equal(row.ColumnString(2), CFSTR("6F 72 6C 64")));
        CHECK(Equal(row.ColumnString(3), CFSTR("21")));
    }
    SECTION("4 bytes per column, 2 columns, two rows")
    {
        source.bytes_per_column = 4;
        source.number_of_columns = 2;
        const HexModeFrame frame(source);
        REQUIRE(frame.NumberOfRows() == 2);
        const auto &row0 = frame.RowAtIndex(0);
        REQUIRE(row0.ColumnsNumber() == 2);
        CHECK(Equal(row0.AddressString(), CFSTR("000000")));
        CHECK(Equal(row0.SnippetString(), CFSTR("Hello, W")));
        CHECK(Equal(row0.ColumnString(0), CFSTR("48 65 6C 6C")));
        CHECK(Equal(row0.ColumnString(1), CFSTR("6F 2C 20 57")));

        const auto &row1 = frame.RowAtIndex(1);
        REQUIRE(row1.ColumnsNumber() == 2);
        CHECK(Equal(row1.AddressString(), CFSTR("000008")));
        CHECK(Equal(row1.SnippetString(), CFSTR("orld!")));
        CHECK(Equal(row1.ColumnString(0), CFSTR("6F 72 6C 64")));
        CHECK(Equal(row1.ColumnString(1), CFSTR("21")));
    }
}

TEST_CASE(PREFIX "Replaces control and invalid bytes with middle dot while keeping 1:1 length")
{
    const char raw_bytes[] = {'\x00', 'A', '\x0A', '\x1F', '\x7F', '\x89', '\xFF', 'Z'};
    const std::string data{raw_bytes, sizeof(raw_bytes)};
    const auto ws = ProduceWorkingSet(data.data(), static_cast<int>(data.size()));
    const auto font = CTFontCreateWithName(CFSTR("Menlo-Regular"), 13., nullptr);
    const auto release_font = at_scope_end([&] { CFRelease(font); });

    HexModeFrame::Source source;
    source.working_set = ws;
    source.raw_bytes_begin = reinterpret_cast<const std::byte *>(data.data());
    source.raw_bytes_end = reinterpret_cast<const std::byte *>(data.data()) + data.size();
    source.font = font;
    source.font_info = nc::utility::FontGeometryInfo{font};
    source.foreground_color = CGColorGetConstantColor(kCGColorBlack);
    source.address_color = CGColorGetConstantColor(kCGColorBlack);
    source.null_byte_color = CGColorCreateGenericRGB(0.5, 0.5, 0.5, 1.0);
    source.control_byte_color = CGColorCreateGenericRGB(0.8, 0.3, 0.2, 1.0);
    source.high_byte_color = CGColorCreateGenericRGB(0.2, 0.4, 0.8, 1.0);
    source.non_printable_snippet_color = CGColorCreateGenericRGB(0.5, 0.5, 0.5, 1.0);
    const auto release_colors = at_scope_end([&] {
        CFRelease(source.null_byte_color);
        CFRelease(source.control_byte_color);
        CFRelease(source.high_byte_color);
        CFRelease(source.non_printable_snippet_color);
    });
    source.digits_in_address = 8;
    source.bytes_per_column = 8;
    source.number_of_columns = 1;

    const HexModeFrame frame(source);
    REQUIRE(frame.NumberOfRows() == 1);
    const auto &row = frame.RowAtIndex(0);
    CHECK(CFStringGetLength(row.SnippetString()) == row.CharsNum());
    CHECK(Equal(row.SnippetString(), CFSTR("·A·····Z")));
    CHECK(row.AddressLine() != nullptr);
    CHECK(row.ColumnLine(0) != nullptr);
    CHECK(row.SnippetLine() != nullptr);
}

TEST_CASE(PREFIX "Preserves valid UTF-8 text in snippet")
{
    const auto data = std::string{reinterpret_cast<const char *>(u8"Привет")};
    const auto ws = ProduceWorkingSet(data.data(), static_cast<int>(data.size()));
    const auto font = CTFontCreateWithName(CFSTR("Menlo-Regular"), 13., nullptr);
    const auto release_font = at_scope_end([&] { CFRelease(font); });

    HexModeFrame::Source source;
    source.working_set = ws;
    source.raw_bytes_begin = reinterpret_cast<const std::byte *>(data.data());
    source.raw_bytes_end = reinterpret_cast<const std::byte *>(data.data()) + data.size();
    source.font = font;
    source.font_info = nc::utility::FontGeometryInfo{font};
    source.foreground_color = CGColorGetConstantColor(kCGColorBlack);
    source.digits_in_address = 8;
    source.bytes_per_column = 8;
    source.number_of_columns = 2;

    const HexModeFrame frame(source);
    REQUIRE(frame.NumberOfRows() == 1);
    CHECK(Equal(frame.RowAtIndex(0).SnippetString(), CFSTR("Привет")));
}

TEST_CASE(PREFIX "Lazy Row reports zero columns when raw_bytes is shorter than row_bytes")
{
    const std::string data = "abcd";
    const auto ws = ProduceWorkingSet(data.data(), static_cast<int>(data.size()));
    auto lazy = std::make_shared<HexModeFrame::Row::LazySource>();
    lazy->working_set = ws;
    lazy->raw_bytes = std::make_shared<std::vector<std::byte>>(reinterpret_cast<const std::byte *>(data.data()),
                                                               reinterpret_cast<const std::byte *>(data.data()) + 4);
    lazy->bytes_per_column = 8;
    lazy->number_of_columns = 2;
    lazy->digits_in_address = 6;

    const HexModeFrame::Row row(std::make_pair(0, 4), std::make_pair(0, 4), std::make_pair(0, 8), lazy);
    CHECK(row.ColumnsNumber() == 0);
    CHECK(row.AddressString() != nullptr);
    CHECK(row.SnippetString() != nullptr);
}

TEST_CASE(PREFIX "BytesInColum and RawBytes match partial tail and unaligned first rows")
{
    const std::string data = "0123456789ABCDEFGHIJK"; // 21 bytes
    const auto ws = ProduceWorkingSet(data.data(), static_cast<int>(data.size()), /*_ws_offset=*/5);
    const auto font = CTFontCreateWithName(CFSTR("Menlo-Regular"), 13., nullptr);
    const auto release_font = at_scope_end([&] { CFRelease(font); });

    HexModeFrame::Source source;
    source.working_set = ws;
    source.raw_bytes_begin = reinterpret_cast<const std::byte *>(data.data());
    source.raw_bytes_end = reinterpret_cast<const std::byte *>(data.data()) + data.size();
    source.font = font;
    source.font_info = nc::utility::FontGeometryInfo{font};
    source.foreground_color = CGColorGetConstantColor(kCGColorBlack);
    source.digits_in_address = 8;
    source.bytes_per_column = 8;
    source.number_of_columns = 2; // 16 B/row

    const HexModeFrame frame(source);
    REQUIRE(frame.RawBytes().size() == data.size());
    CHECK(std::to_integer<char>(frame.RawBytes()[0]) == '0');
    CHECK(std::to_integer<char>(frame.RawBytes()[20]) == 'K');

    // Global offset 5 -> first row takes 16 - 5 = 11 bytes (col 0: 8, col 1: 3); second row takes 10 bytes (col 0: 8,
    // col 1: 2)
    REQUIRE(frame.NumberOfRows() == 2);
    CHECK(frame.RowAtIndex(0).ColumnsNumber() == 2);
    CHECK(frame.RowAtIndex(0).BytesInColum(0) == 8);
    CHECK(frame.RowAtIndex(0).BytesInColum(1) == 3);
    CHECK_THROWS_AS(frame.RowAtIndex(0).BytesInColum(2), std::out_of_range);
    CHECK_THROWS_AS(frame.RowAtIndex(0).BytesInColum(-1), std::out_of_range);

    CHECK(frame.RowAtIndex(1).ColumnsNumber() == 2);
    CHECK(frame.RowAtIndex(1).BytesInColum(0) == 8);
    CHECK(frame.RowAtIndex(1).BytesInColum(1) == 2);
}

[[maybe_unused]] static std::shared_ptr<const TextModeWorkingSet>
ProduceWorkingSet(const char16_t *_chars, const int _chars_number, long _ws_offset)
{
    std::vector<int> offsets(_chars_number, 0);
    std::ranges::generate(offsets, [offset = -2]() mutable { return offset += 2; });
    TextModeWorkingSet::Source source;
    source.unprocessed_characters = _chars;
    source.mapping_to_byte_offsets = offsets.data();
    source.characters_number = _chars_number;
    source.bytes_offset = _ws_offset;
    source.bytes_offset = static_cast<long>(_chars_number) * 2l;
    return std::make_shared<TextModeWorkingSet>(source);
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

static bool Equal(CFStringRef _lhs, CFStringRef _rhs)
{
    return CFStringCompare(_lhs, _rhs, 0) == kCFCompareEqualTo;
}

} // namespace HexModeFrameTests

#undef PREFIX
