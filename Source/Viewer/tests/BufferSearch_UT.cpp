// Copyright (C) 2026 NC Fork contributors. Subject to GNU General Public License version 3.
#include "Tests.h"
#include <Viewer/BufferSearch.h>
#include <VFS/VFSGenericMemReadOnlyFile.h>

#define PREFIX "nc::viewer::BufferSearch "

using namespace nc::viewer;
using nc::vfs::FileWindow;
using nc::vfs::GenericMemReadOnlyFile;

namespace {

FileWindow MakeWindow(std::string_view _data, size_t _window_size = 64)
{
    const auto file = std::make_shared<GenericMemReadOnlyFile>("", nullptr, _data);
    REQUIRE(file->Open(VFSFlags::OF_Read));
    return FileWindow{file, static_cast<int>(_window_size)};
}

} // namespace

TEST_CASE(PREFIX "ParseHexBytePattern parses valid inputs and rejects invalid ones")
{
    CHECK(ParseHexBytePattern("4D 5A 90") == std::vector<uint8_t>{0x4D, 0x5A, 0x90});
    CHECK(ParseHexBytePattern("0xca, 0xfe, 0xba, 0xbe") == std::vector<uint8_t>{0xCA, 0xFE, 0xBA, 0xBE});
    CHECK(ParseHexBytePattern("deadbeef") == std::vector<uint8_t>{0xDE, 0xAD, 0xBE, 0xEF});
    CHECK(ParseHexBytePattern("01:02-03") == std::vector<uint8_t>{0x01, 0x02, 0x03});

    CHECK(ParseHexBytePattern("") == std::nullopt);
    CHECK(ParseHexBytePattern("   ") == std::nullopt);
    CHECK(ParseHexBytePattern("4D 5") == std::nullopt);
    CHECK(ParseHexBytePattern("hello") == std::nullopt);
    CHECK(ParseHexBytePattern("0x") == std::nullopt);
}

TEST_CASE(PREFIX "Forward, backward, and wrap-around search across small FileWindow boundaries")
{
    std::string data(58, '.');
    data += "ALPHA_1"; // straddles 64-byte boundary: [58, 65)
    data.append(70, '.');
    data += "ALPHA_2"; // [135, 142)
    data.append(20, '.');

    auto fw = MakeWindow(data, 64);
    const BufferSearchQuery query{
        .pattern = "ALPHA_[0-9]",
        .is_regex = true,
        .case_sensitive = true,
    };

    // Forward from 0 -> ALPHA_1
    const auto r1 = SearchInFileWindow(fw, 0, true, query);
    REQUIRE(r1.status == BufferSearchResult::Status::Found);
    CHECK(!r1.wrapped);
    CHECK(r1.range.location == 58);
    CHECK(r1.range.length == 7);

    // Forward from 65 -> ALPHA_2
    const auto r2 = SearchInFileWindow(fw, 65, true, query);
    REQUIRE(r2.status == BufferSearchResult::Status::Found);
    CHECK(!r2.wrapped);
    CHECK(r2.range.location == 135);
    CHECK(r2.range.length == 7);

    // Forward from 142 wraps around to ALPHA_1
    const auto r3 = SearchInFileWindow(fw, 142, true, query);
    REQUIRE(r3.status == BufferSearchResult::Status::Found);
    CHECK(r3.wrapped);
    CHECK(r3.range.location == 58);
    CHECK(r3.range.length == 7);

    // Backward from 135 -> ALPHA_1
    const auto b1 = SearchInFileWindow(fw, 135, false, query);
    REQUIRE(b1.status == BufferSearchResult::Status::Found);
    CHECK(!b1.wrapped);
    CHECK(b1.range.location == 58);
    CHECK(b1.range.length == 7);

    // Backward from 58 wraps around to ALPHA_2
    const auto b2 = SearchInFileWindow(fw, 58, false, query);
    REQUIRE(b2.status == BufferSearchResult::Status::Found);
    CHECK(b2.wrapped);
    CHECK(b2.range.location == 135);
    CHECK(b2.range.length == 7);
}

TEST_CASE(PREFIX "Hex raw-byte search and window match collector")
{
    std::string bin(62, '\x00');
    bin.push_back('\x4D');
    bin.push_back('\x5A');
    bin.push_back('\x90');
    bin.append(20, '\xFF');
    bin.push_back('\x4D');
    bin.push_back('\x5A');
    bin.push_back('\x90');

    auto fw = MakeWindow(bin, 64);
    const auto parsed = ParseHexBytePattern("4D 5A 90");
    REQUIRE(parsed.has_value());
    const BufferSearchQuery hex_q{
        .pattern = std::string(reinterpret_cast<const char *>(parsed->data()), parsed->size()),
        .is_hex_bytes = true,
    };

    const auto fwd = SearchInFileWindow(fw, 0, true, hex_q);
    REQUIRE(fwd.status == BufferSearchResult::Status::Found);
    CHECK(fwd.range.location == 62);
    CHECK(fwd.range.length == 3);

    const auto bwd = SearchInFileWindow(fw, bin.size(), false, hex_q);
    REQUIRE(bwd.status == BufferSearchResult::Status::Found);
    CHECK(bwd.range.location == 85);
    CHECK(bwd.range.length == 3);

    const auto all = FindAllMatchesInWindow(reinterpret_cast<const uint8_t *>(bin.data()), bin.size(), 1000, hex_q, 16);
    CHECK(!all.invalid_regex);
    CHECK(all.total_count == 2);
    REQUIRE(all.ranges.size() == 2);
    CHECK(all.ranges[0].location == 1062);
    CHECK(all.ranges[1].location == 1085);
}

#undef PREFIX
