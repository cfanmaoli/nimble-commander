// Copyright (C) 2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "UnitTests_main.h"
#include <Utility/DataBlockAnalysis.h>
#include <cstdint>
#include <string>
#include <vector>

#define PREFIX "DataBlockAnalysis "

TEST_CASE(PREFIX "Tiny buffer treated as binary")
{
    StaticDataBlockAnalysis out{};
    const char tiny[3] = {'a', 'b', 'c'};
    CHECK(DoStaticDataBlockAnalysis(tiny, sizeof(tiny), &out) == -1);
    CHECK(out.is_binary == true);
}

TEST_CASE(PREFIX "Pure ASCII and UTF-8 text")
{
    StaticDataBlockAnalysis out{};
    const std::string text = reinterpret_cast<const char *>(u8"Hello, world! Привет мир! 日本語テスト\n");
    REQUIRE(DoStaticDataBlockAnalysis(text.data(), text.size(), &out) == 0);
    CHECK(out.is_binary == false);
    CHECK(out.can_be_utf8 == true);
    CHECK(out.likely_utf16_le == false);
    CHECK(out.likely_utf16_be == false);
    CHECK(IsValidUTF8String(text.data(), text.size()) == true);
}

TEST_CASE(PREFIX "Binary data with NUL bytes")
{
    StaticDataBlockAnalysis out{};
    const unsigned char bin[] = {0x89, 'P', 'N', 'G', 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0xFF, 0xFE};
    REQUIRE(DoStaticDataBlockAnalysis(bin, sizeof(bin), &out) == 0);
    CHECK(out.is_binary == true);
    CHECK(out.can_be_utf8 == false);
    CHECK(IsValidUTF8String(bin, sizeof(bin)) == false);
}

TEST_CASE(PREFIX "UTF-16LE and UTF-16BE detection and surrogate validation")
{
    // UTF-16LE with spaces and valid surrogate pair U+1F600 (D83D DE00)
    std::vector<uint8_t> le;
    const std::u16string sample = u"hello world this is utf16 text ";
    for( const char16_t ch : sample ) {
        le.push_back(static_cast<uint8_t>(ch & 0xFF));
        le.push_back(static_cast<uint8_t>(ch >> 8));
    }
    le.push_back(0x3D);
    le.push_back(0xD8);
    le.push_back(0x00);
    le.push_back(0xDE);

    StaticDataBlockAnalysis out{};
    REQUIRE(DoStaticDataBlockAnalysis(le.data(), le.size(), &out) == 0);
    CHECK(out.can_be_utf16_le == true);
    CHECK(out.likely_utf16_le == true);
    CHECK(out.likely_utf16_be == false);
    CHECK(out.is_binary == false);

    // UTF-16BE with spaces and valid surrogate pair
    std::vector<uint8_t> be;
    for( const char16_t ch : sample ) {
        be.push_back(static_cast<uint8_t>(ch >> 8));
        be.push_back(static_cast<uint8_t>(ch & 0xFF));
    }
    be.push_back(0xD8);
    be.push_back(0x3D);
    be.push_back(0xDE);
    be.push_back(0x00);

    REQUIRE(DoStaticDataBlockAnalysis(be.data(), be.size(), &out) == 0);
    CHECK(out.can_be_utf16_be == true);
    CHECK(out.likely_utf16_be == true);
    CHECK(out.likely_utf16_le == false);
    CHECK(out.is_binary == false);

    // Corrupted UTF-16LE lone high surrogate at end of buffer
    std::vector<uint8_t> bad_le = le;
    bad_le.push_back(0x3D);
    bad_le.push_back(0xD8);
    REQUIRE(DoStaticDataBlockAnalysis(bad_le.data(), bad_le.size(), &out) == 0);
    CHECK(out.can_be_utf16_le == false);
}

TEST_CASE(PREFIX "64 KiB cap ignores bytes beyond 65536 while IsValidUTF8String checks full buffer")
{
    std::string big(70000, 'a');
    big[69999] = '\0';
    big[69998] = static_cast<char>(0xFF);

    StaticDataBlockAnalysis out{};
    REQUIRE(DoStaticDataBlockAnalysis(big.data(), big.size(), &out) == 0);
    CHECK(out.is_binary == false);
    CHECK(out.can_be_utf8 == true);
    CHECK(IsValidUTF8String(big.data(), big.size()) == false);
}

#undef PREFIX
