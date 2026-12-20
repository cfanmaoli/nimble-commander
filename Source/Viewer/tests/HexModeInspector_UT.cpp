// Copyright (C) 2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#include "Tests.h"
#include "HexModeInspector.h"

#include <array>
#include <cmath>
#include <limits>
#include <span>

#define PREFIX "HexModeInspector "

namespace HexModeInspectorTests {

using namespace nc::viewer;
using Catch::Approx;

TEST_CASE(PREFIX "ClassifyHexByte categorizes all byte classes")
{
    CHECK(ClassifyHexByte(std::byte{0x00}) == HexByteCategory::Null);
    CHECK(ClassifyHexByte(std::byte{0x01}) == HexByteCategory::Control);
    CHECK(ClassifyHexByte(std::byte{0x0A}) == HexByteCategory::Control);
    CHECK(ClassifyHexByte(std::byte{0x1F}) == HexByteCategory::Control);
    CHECK(ClassifyHexByte(std::byte{0x20}) == HexByteCategory::PrintableASCII);
    CHECK(ClassifyHexByte(std::byte{0x41}) == HexByteCategory::PrintableASCII);
    CHECK(ClassifyHexByte(std::byte{0x7E}) == HexByteCategory::PrintableASCII);
    CHECK(ClassifyHexByte(std::byte{0x7F}) == HexByteCategory::Control);
    CHECK(ClassifyHexByte(std::byte{0x80}) == HexByteCategory::HighByte);
    CHECK(ClassifyHexByte(std::byte{0xFF}) == HexByteCategory::HighByte);
}

TEST_CASE(PREFIX "DecodeHexInspectorValues handles empty and short buffers")
{
    const auto empty = DecodeHexInspectorValues({}, false);
    CHECK_FALSE(empty.valid);
    CHECK_FALSE(empty.u8.has_value());
    CHECK(empty.binary.empty());

    const std::array<std::byte, 1> one = {std::byte{0x4D}}; // 'M'
    const auto v1 = DecodeHexInspectorValues(one, false);
    REQUIRE(v1.valid);
    CHECK(v1.byte_value == 0x4D);
    CHECK(v1.u8 == 0x4D);
    CHECK(v1.i8 == 0x4D);
    CHECK(v1.binary == "01001101");
    CHECK_FALSE(v1.u16.has_value());
    CHECK_FALSE(v1.u32.has_value());
    CHECK_FALSE(v1.u64.has_value());
    CHECK_FALSE(v1.f32.has_value());
    CHECK_FALSE(v1.f64.has_value());

    const std::array<std::byte, 3> three = {std::byte{0x01}, std::byte{0x80}, std::byte{0xFF}};
    const auto v3_le = DecodeHexInspectorValues(three, false);
    CHECK(v3_le.u16 == 0x8001);
    CHECK(v3_le.i16 == static_cast<int16_t>(0x8001));
    CHECK_FALSE(v3_le.u32.has_value());
    CHECK_FALSE(v3_le.f32.has_value());

    const auto v3_be = DecodeHexInspectorValues(three, true);
    CHECK(v3_be.u16 == 0x0180);
    CHECK(v3_be.i16 == 0x0180);
}

TEST_CASE(PREFIX "DecodeHexInspectorValues decodes full 8-byte LE and BE values")
{
    const std::array<std::byte, 8> bytes = {
        std::byte{0x00},
        std::byte{0x00},
        std::byte{0x80},
        std::byte{0x3F},
        std::byte{0x00},
        std::byte{0x00},
        std::byte{0x00},
        std::byte{0xC0},
    };
    const auto le = DecodeHexInspectorValues(bytes, false);
    REQUIRE(le.valid);
    CHECK(le.binary == "00000000");
    CHECK(le.u8 == 0);
    CHECK(le.i8 == 0);
    CHECK(le.u32 == 0x3F800000U);
    REQUIRE(le.f32.has_value());
    CHECK(*le.f32 == Approx(1.0f));
    CHECK(le.u64 == 0xC00000003F800000ULL);

    const std::array<std::byte, 8> neg_two_half_be = {
        std::byte{0xC0},
        std::byte{0x04},
        std::byte{0x00},
        std::byte{0x00},
        std::byte{0x00},
        std::byte{0x00},
        std::byte{0x00},
        std::byte{0x00},
    };
    const auto be = DecodeHexInspectorValues(neg_two_half_be, true);
    REQUIRE(be.valid);
    CHECK(be.i8 == -64);
    CHECK(be.u8 == 0xC0);
    CHECK(be.binary == "11000000");
    CHECK(be.u16 == 0xC004U);
    REQUIRE(be.f64.has_value());
    CHECK(*be.f64 == Approx(-2.5));

    const std::array<std::byte, 1> max_b = {std::byte{0xFF}};
    const auto vmax = DecodeHexInspectorValues(max_b, false);
    CHECK(vmax.u8 == 255);
    CHECK(vmax.i8 == -1);
    CHECK(vmax.binary == "11111111");
}

TEST_CASE(PREFIX "Float and double formatters handle special values")
{
    CHECK(FormatHexInspectorFloat(std::numeric_limits<float>::quiet_NaN()) == "NaN");
    CHECK(FormatHexInspectorFloat(std::numeric_limits<float>::infinity()) == "+Inf");
    CHECK(FormatHexInspectorFloat(-std::numeric_limits<float>::infinity()) == "-Inf");
    CHECK(FormatHexInspectorFloat(1.5f) == "1.5");

    CHECK(FormatHexInspectorDouble(std::numeric_limits<double>::quiet_NaN()) == "NaN");
    CHECK(FormatHexInspectorDouble(std::numeric_limits<double>::infinity()) == "+Inf");
    CHECK(FormatHexInspectorDouble(-std::numeric_limits<double>::infinity()) == "-Inf");
    CHECK(FormatHexInspectorDouble(-2.5) == "-2.5");
}

TEST_CASE(PREFIX "Copy formatters produce expected representations")
{
    CHECK(FormatBytesAsHex({}).empty());
    CHECK(FormatBytesAsCompactHex({}).empty());
    CHECK(FormatBytesAsCArray({}).empty());

    const std::array<std::byte, 1> single = {std::byte{0x0F}};
    CHECK(FormatBytesAsHex(single) == "0F");
    CHECK(FormatBytesAsCompactHex(single) == "0F");
    CHECK(FormatBytesAsCArray(single) == "0x0F");

    const std::array<std::byte, 4> png = {std::byte{0x89}, std::byte{0x50}, std::byte{0x4E}, std::byte{0x47}};
    CHECK(FormatBytesAsHex(png) == "89 50 4E 47");
    CHECK(FormatBytesAsCompactHex(png) == "89504E47");
    CHECK(FormatBytesAsCArray(png) == "0x89, 0x50, 0x4E, 0x47");

    CHECK(FormatOffsetHex(0) == "0x00000000");
    CHECK(FormatOffsetHex(-42) == "0x00000000");
    CHECK(FormatOffsetHex(0x1A40) == "0x00001A40");
    CHECK(FormatOffsetHex(0x123456789ABCLL) == "0x123456789ABC");
}

TEST_CASE(PREFIX "FindSnippetWordRange selects contiguous words or single punctuation")
{
    const char16_t ascii[] = u"Hello, world_123!";
    const int len = static_cast<int>(std::char_traits<char16_t>::length(ascii));
    CHECK(FindSnippetWordRange(ascii, len, 0) == std::pair{0, 5});   // Hello
    CHECK(FindSnippetWordRange(ascii, len, 4) == std::pair{0, 5});   // Hello
    CHECK(FindSnippetWordRange(ascii, len, 5) == std::pair{5, 6});   // ','
    CHECK(FindSnippetWordRange(ascii, len, 6) == std::pair{6, 7});   // ' '
    CHECK(FindSnippetWordRange(ascii, len, 10) == std::pair{7, 16}); // world_123
    CHECK(FindSnippetWordRange(ascii, len, 16) == std::pair{16, 17});
    CHECK(FindSnippetWordRange(ascii, len, -1) == std::pair{0, 0});
    CHECK(FindSnippetWordRange(ascii, len, len) == std::pair{0, 0});
    CHECK(FindSnippetWordRange(nullptr, 0, 0) == std::pair{0, 0});

    const char16_t unicode[] = u"·Привет·";
    const int ulen = static_cast<int>(std::char_traits<char16_t>::length(unicode));
    CHECK(FindSnippetWordRange(unicode, ulen, 0) == std::pair{0, 1});
    CHECK(FindSnippetWordRange(unicode, ulen, 3) == std::pair{1, 7});
}

} // namespace HexModeInspectorTests

#undef PREFIX
