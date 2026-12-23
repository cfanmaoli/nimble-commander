// Copyright (C) 2019-2025 Michael Kazakov. Subject to GNU General Public License version 3.
#include "Tests.h"
#include "SearchInFile.h"
#include "VFSGenericMemReadOnlyFile.h"
#include <Utility/Encodings.h>
#include <Utility/StringExtras.h>
#include <Base/CFString.h>

#define PREFIX "nc::vfs::SearchInFile "

namespace SearchInFileTest {

using namespace nc::base;
using nc::utility::Encoding;
using nc::vfs::FileWindow;
using nc::vfs::GenericMemReadOnlyFile;
using nc::vfs::SearchInFile;

static FileWindow MakeFileWindow(std::string_view _data);

TEST_CASE(PREFIX "Throws if FileWindow is not open")
{
    FileWindow fw;
    CHECK_THROWS(SearchInFile{fw});
}

TEST_CASE(PREFIX "Doesn't search for empty strings")
{
    auto fw = MakeFileWindow("some string data");
    auto search = SearchInFile{fw};
    search.ToggleTextSearch(CFSTR(""), Encoding::ENCODING_UTF8);
    const auto result = search.Search();
    CHECK(result.response != SearchInFile::Response::Found);
}

TEST_CASE(PREFIX "Does simple search")
{
    auto fw = MakeFileWindow("0123456789hello56789");
    auto search = SearchInFile{fw};

    SECTION("Search for 0123")
    {
        search.ToggleTextSearch(CFSTR("0123"), Encoding::ENCODING_UTF8);

        const auto result = search.Search();
        REQUIRE(result.response == SearchInFile::Response::Found);
        CHECK(result.location->offset == 0);
        CHECK(result.location->bytes_len == 4);
    }
    SECTION("Search for hello")
    {
        search.ToggleTextSearch(CFSTR("hello"), Encoding::ENCODING_UTF8);

        const auto result = search.Search();
        REQUIRE(result.response == SearchInFile::Response::Found);
        CHECK(result.location->offset == 10);
        CHECK(result.location->bytes_len == 5);
    }
    SECTION("Search for HELLO")
    {
        search.ToggleTextSearch(CFSTR("HELLO"), Encoding::ENCODING_UTF8);

        const auto result = search.Search();
        REQUIRE(result.response == SearchInFile::Response::Found);
        CHECK(result.location->offset == 10);
        CHECK(result.location->bytes_len == 5);
    }
    SECTION("Search for 56789 twice")
    {
        search.ToggleTextSearch(CFSTR("56789"), Encoding::ENCODING_UTF8);

        const auto result1 = search.Search();
        REQUIRE(result1.response == SearchInFile::Response::Found);
        CHECK(result1.location->offset == 5);
        CHECK(result1.location->bytes_len == 5);

        const auto result2 = search.Search();
        REQUIRE(result2.response == SearchInFile::Response::Found);
        CHECK(result2.location->offset == 15);
        CHECK(result2.location->bytes_len == 5);
    }
    SECTION("Search for 9 twice")
    {
        search.ToggleTextSearch(CFSTR("9"), Encoding::ENCODING_UTF8);

        const auto result1 = search.Search();
        REQUIRE(result1.response == SearchInFile::Response::Found);
        CHECK(result1.location->offset == 9);
        CHECK(result1.location->bytes_len == 1);

        const auto result2 = search.Search();
        REQUIRE(result2.response == SearchInFile::Response::Found);
        CHECK(result2.location->offset == 19);
        CHECK(result2.location->bytes_len == 1);
    }
}

TEST_CASE(PREFIX "Does search for text which is outside of file window size")
{
    const auto window_size = FileWindow::DefaultWindowSize;
    const auto hello_offset = 10 * window_size;
    std::string memory;
    memory.resize(hello_offset, ' ');
    memory += "hello";

    auto fw = MakeFileWindow(memory);
    auto search = SearchInFile{fw};
    search.ToggleTextSearch(CFSTR("hello"), Encoding::ENCODING_UTF8);

    const auto result = search.Search();
    REQUIRE(result.response == SearchInFile::Response::Found);
    CHECK(result.location->offset == hello_offset);
    CHECK(result.location->bytes_len == 5);
}

TEST_CASE(PREFIX "Can search for non-ANSI characters")
{
    SECTION("Aligned (even) position")
    {
        auto fw = MakeFileWindow(reinterpret_cast<const char *>(u8"0123456789привет"));
        auto search = SearchInFile{fw};
        const auto cf_string = CFString(reinterpret_cast<const char *>(u8"привет"));
        search.ToggleTextSearch(*cf_string, Encoding::ENCODING_UTF8);
        const auto result = search.Search();
        REQUIRE(result.response == SearchInFile::Response::Found);
        CHECK(result.location->offset == 10);
        CHECK(result.location->bytes_len == 12);
    }
    SECTION("Random (non-even) position")
    {
        auto fw = MakeFileWindow(reinterpret_cast<const char *>(u8"01234567890привет"));
        auto search = SearchInFile{fw};
        const auto cf_string = CFString(reinterpret_cast<const char *>(u8"привет"));
        search.ToggleTextSearch(*cf_string, Encoding::ENCODING_UTF8);
        const auto result = search.Search();
        REQUIRE(result.response == SearchInFile::Response::Found);
        CHECK(result.location->offset == 11);
        CHECK(result.location->bytes_len == 12);
    }
}

// TODO: mock a vfs file instead?
TEST_CASE(PREFIX "Can search for text located beyond 32bit boundary")
{
    const auto hello_offset = uint64_t{std::numeric_limits<int>::max()} + 4242;
    const auto memory = std::string(hello_offset, ' ') + "hello";
    auto fw = MakeFileWindow(memory);
    auto search = SearchInFile{fw};
    search.MoveCurrentPosition(hello_offset - 100);
    search.ToggleTextSearch(CFSTR("hello"), Encoding::ENCODING_MACOS_ROMAN_WESTERN);
    const auto result = search.Search();
    REQUIRE(result.response == SearchInFile::Response::Found);
    CHECK(result.location->offset == hello_offset);
    CHECK(result.location->bytes_len == 5);
}

TEST_CASE(PREFIX "Handles case the sensitivity flag")
{
    auto fw = MakeFileWindow(reinterpret_cast<const char *>(u8"0123456789привет"));
    auto search = SearchInFile{fw};

    SECTION("case insensitive - match")
    { // default option
        const auto cf_string = CFString(reinterpret_cast<const char *>(u8"привет"));
        search.ToggleTextSearch(*cf_string, Encoding::ENCODING_UTF8);
        const auto result = search.Search();
        REQUIRE(result.response == SearchInFile::Response::Found);
    }
    SECTION("case insensitive - match")
    { // default option
        const auto cf_string = CFString(reinterpret_cast<const char *>(u8"ПРИВЕТ"));
        search.ToggleTextSearch(*cf_string, Encoding::ENCODING_UTF8);
        const auto result = search.Search();
        REQUIRE(result.response == SearchInFile::Response::Found);
    }
    SECTION("case sensitive - match")
    {
        const auto cf_string = CFString(reinterpret_cast<const char *>(u8"привет"));
        search.ToggleTextSearch(*cf_string, Encoding::ENCODING_UTF8);
        search.SetSearchOptions(SearchInFile::Options::CaseSensitive);
        const auto result = search.Search();
        REQUIRE(result.response == SearchInFile::Response::Found);
    }
    SECTION("case sensitive - no match")
    {
        const auto cf_string = CFString(reinterpret_cast<const char *>(u8"ПРИВЕТ"));
        search.ToggleTextSearch(*cf_string, Encoding::ENCODING_UTF8);
        search.SetSearchOptions(SearchInFile::Options::CaseSensitive);
        const auto result = search.Search();
        REQUIRE(result.response == SearchInFile::Response::NotFound);
    }
}

TEST_CASE(PREFIX "Handles case the whole phrase flag")
{
    auto fw = MakeFileWindow(reinterpret_cast<const char *>(u8"0123456789hello, hello"));
    auto search = SearchInFile{fw};
    SECTION("regardless")
    { // default option
        const auto cf_string = CFString(reinterpret_cast<const char *>(u8"hello"));
        search.ToggleTextSearch(*cf_string, Encoding::ENCODING_UTF8);
        const auto result = search.Search();
        REQUIRE(result.response == SearchInFile::Response::Found);
        CHECK(result.location->offset == 10);
        CHECK(result.location->bytes_len == 5);
    }
    SECTION("whole phrase")
    {
        const auto cf_string = CFString(reinterpret_cast<const char *>(u8"hello"));
        search.ToggleTextSearch(*cf_string, Encoding::ENCODING_UTF8);
        search.SetSearchOptions(SearchInFile::Options::FindWholePhrase);
        const auto result = search.Search();
        REQUIRE(result.response == SearchInFile::Response::Found);
        CHECK(result.location->offset == 17);
        CHECK(result.location->bytes_len == 5);
    }
}

TEST_CASE(PREFIX "Finds matches straddling small window boundaries and resists oversized needles")
{
    // 3-byte UTF-8 CJK characters ("中文") placed right across a 64-byte FileWindow boundary
    std::string cjk_haystack(62, 'x');
    cjk_haystack += reinterpret_cast<const char *>(u8"中文");
    cjk_haystack.append(64, 'y');

    const auto mem_file = std::make_shared<GenericMemReadOnlyFile>("", nullptr, cjk_haystack);
    REQUIRE(mem_file->Open(VFSFlags::OF_Read));
    FileWindow small_fw{mem_file, 64};

    SearchInFile search{small_fw};
    const auto cjk_needle = CFString(reinterpret_cast<const char *>(u8"中文"));
    search.ToggleTextSearch(*cjk_needle, Encoding::ENCODING_UTF8);
    const auto cjk_res = search.Search();
    REQUIRE(cjk_res.response == SearchInFile::Response::Found);
    CHECK(cjk_res.location->offset == 62);
    CHECK(cjk_res.location->bytes_len == 6);

    // Pure-ASCII case-insensitive match straddling a 64-byte window boundary
    std::string ascii_haystack(61, '.');
    ascii_haystack += "NeEdLe";
    ascii_haystack.append(64, '.');
    const auto ascii_file = std::make_shared<GenericMemReadOnlyFile>("", nullptr, ascii_haystack);
    REQUIRE(ascii_file->Open(VFSFlags::OF_Read));
    FileWindow ascii_fw{ascii_file, 64};
    SearchInFile ascii_search{ascii_fw};
    ascii_search.ToggleTextSearch(CFSTR("needle"), Encoding::ENCODING_UTF8);
    const auto ascii_res = ascii_search.Search();
    REQUIRE(ascii_res.response == SearchInFile::Response::Found);
    CHECK(ascii_res.location->offset == 61);
    CHECK(ascii_res.location->bytes_len == 6);

    // Needle larger than window size must never underflow size_t or trigger an assertion
    const std::string huge_needle_str(80, 'Q');
    const auto huge_needle_cf = CFString(huge_needle_str);
    ascii_search.MoveCurrentPosition(0);
    ascii_search.ToggleTextSearch(*huge_needle_cf, Encoding::ENCODING_UTF8);
    const auto huge_res = ascii_search.Search();
    CHECK(huge_res.response == SearchInFile::Response::NotFound);

    // MoveCurrentPosition at or past EOF must clamp cleanly instead of throwing std::out_of_range
    CHECK_NOTHROW(ascii_search.MoveCurrentPosition(ascii_file->Size().value()));
    CHECK(ascii_search.IsEOF());
    CHECK_NOTHROW(ascii_search.MoveCurrentPosition(ascii_file->Size().value() + 100));
    CHECK(ascii_search.IsEOF());
}

TEST_CASE(PREFIX "Case-sensitive UTF-8 fast path matches CJK and emoji across window boundaries")
{
    std::string haystack(62, 'a');
    haystack += reinterpret_cast<const char *>(u8"中文🚀Match");
    haystack.append(64, 'b');

    const auto mem_file = std::make_shared<GenericMemReadOnlyFile>("", nullptr, haystack);
    REQUIRE(mem_file->Open(VFSFlags::OF_Read));
    FileWindow fw{mem_file, 64};

    SearchInFile search{fw};
    search.SetSearchOptions(SearchInFile::Options::CaseSensitive);
    const auto needle = CFString(reinterpret_cast<const char *>(u8"中文🚀Match"));
    search.ToggleTextSearch(*needle, Encoding::ENCODING_UTF8);

    const auto res = search.Search();
    REQUIRE(res.response == SearchInFile::Response::Found);
    CHECK(res.location->offset == 62);
    CHECK(res.location->bytes_len == 15);

    // Wrong case must not match in case-sensitive mode
    search.MoveCurrentPosition(0);
    const auto wrong_case = CFString(reinterpret_cast<const char *>(u8"中文🚀match"));
    search.ToggleTextSearch(*wrong_case, Encoding::ENCODING_UTF8);
    CHECK(search.Search().response == SearchInFile::Response::NotFound);
}

TEST_CASE(PREFIX "Whole-phrase search handles overlapping rejections and window reuse boundaries")
{
    SECTION("Overlapping hellohello followed by standalone hello")
    {
        auto fw = MakeFileWindow("hellohello hello");
        SearchInFile search{fw};
        search.SetSearchOptions(SearchInFile::Options::FindWholePhrase);
        search.ToggleTextSearch(CFSTR("hello"), Encoding::ENCODING_UTF8);

        const auto res1 = search.Search();
        REQUIRE(res1.response == SearchInFile::Response::Found);
        CHECK(res1.location->offset == 11);
        CHECK(res1.location->bytes_len == 5);

        const auto res2 = search.Search();
        CHECK(res2.response != SearchInFile::Response::Found);
    }

    SECTION("Previous match does not hide left word boundary on window reuse")
    {
        auto fw = MakeFileWindow("foo barfoo bar");
        SearchInFile search{fw};
        search.SetSearchOptions(SearchInFile::Options::FindWholePhrase);
        search.ToggleTextSearch(CFSTR("foo"), Encoding::ENCODING_UTF8);

        const auto res1 = search.Search();
        REQUIRE(res1.response == SearchInFile::Response::Found);
        CHECK(res1.location->offset == 0);
        CHECK(res1.location->bytes_len == 3);

        const auto res2 = search.Search();
        CHECK(res2.response != SearchInFile::Response::Found);
    }

    SECTION("Repeated hits across a 64 KiB buffer are all found at exact offsets")
    {
        constexpr size_t kTotalSize = size_t{64} * size_t{1024};
        constexpr size_t kCount = 50;
        constexpr size_t kStride = 1024;
        std::string buf(kTotalSize, ' ');
        for( size_t i = 0; i < kCount; ++i )
            buf.replace(i * kStride, 6, "needle");

        auto fw = MakeFileWindow(buf);
        SearchInFile search{fw};
        search.SetSearchOptions(SearchInFile::Options::FindWholePhrase);
        search.ToggleTextSearch(CFSTR("needle"), Encoding::ENCODING_UTF8);

        for( size_t i = 0; i < kCount; ++i ) {
            const auto res = search.Search();
            REQUIRE(res.response == SearchInFile::Response::Found);
            CHECK(res.location->offset == i * kStride);
            CHECK(res.location->bytes_len == 6);
        }
        CHECK(search.Search().response != SearchInFile::Response::Found);
    }

    SECTION("Left word boundary before 64-byte window prevents false positive")
    {
        std::string haystack(63, ' ');
        haystack += "Xcat ";
        haystack.append(12, ' ');
        haystack += " cat ";
        haystack.append(64, ' ');
        const auto mem_file = std::make_shared<GenericMemReadOnlyFile>("", nullptr, haystack);
        REQUIRE(mem_file->Open(VFSFlags::OF_Read));
        FileWindow fw{mem_file, 64};

        SearchInFile search{fw};
        search.SetSearchOptions(SearchInFile::Options::FindWholePhrase);
        search.ToggleTextSearch(CFSTR("cat"), Encoding::ENCODING_UTF8);

        const auto res1 = search.Search();
        REQUIRE(res1.response == SearchInFile::Response::Found);
        CHECK(res1.location->offset == 81);
        CHECK(res1.location->bytes_len == 3);
        CHECK(search.Search().response != SearchInFile::Response::Found);
    }

    SECTION("4-byte UTF-8 boundary character straddling 64-byte window")
    {
        std::string haystack(62, ' ');
        haystack += reinterpret_cast<const char *>(u8"🚀match ");
        haystack.append(64, ' ');
        const auto mem_file = std::make_shared<GenericMemReadOnlyFile>("", nullptr, haystack);
        REQUIRE(mem_file->Open(VFSFlags::OF_Read));
        FileWindow fw{mem_file, 64};

        SearchInFile search{fw};
        search.SetSearchOptions(SearchInFile::Options::FindWholePhrase);
        const auto needle = CFString(reinterpret_cast<const char *>(u8"match"));
        search.ToggleTextSearch(*needle, Encoding::ENCODING_UTF8);

        const auto res = search.Search();
        REQUIRE(res.response == SearchInFile::Response::Found);
        CHECK(res.location->offset == 66);
        CHECK(res.location->bytes_len == 5);
    }

    SECTION("Odd-length UTF-16LE buffer reports even byte length at window tail")
    {
        std::string raw(58, '\0');
        for( size_t i = 0; i < 58; i += 2 )
            raw[i] = ' ';
        const char match[] = {'a', '\0', 'b', '\0', 'c', '\0'};
        raw.append(match, sizeof(match));
        raw.push_back(' '); // trailing odd byte at offset 64
        REQUIRE(raw.size() == 65);

        const auto mem_file = std::make_shared<GenericMemReadOnlyFile>("", nullptr, raw);
        REQUIRE(mem_file->Open(VFSFlags::OF_Read));
        FileWindow fw{mem_file, 65};

        SearchInFile search{fw};
        search.SetSearchOptions(SearchInFile::Options::FindWholePhrase);
        search.ToggleTextSearch(CFSTR("abc"), Encoding::ENCODING_UTF16LE);

        const auto res = search.Search();
        REQUIRE(res.response == SearchInFile::Response::Found);
        CHECK(res.location->offset == 58);
        CHECK(res.location->bytes_len == 6);
    }

    SECTION("Near-window-size whole-phrase match ending at window boundary is found")
    {
        const std::string needle_str(60, 'a');
        std::string haystack(4, ' ');
        haystack += needle_str;
        haystack.push_back(' ');
        haystack.append(64, ' ');
        const auto mem_file = std::make_shared<GenericMemReadOnlyFile>("", nullptr, haystack);
        REQUIRE(mem_file->Open(VFSFlags::OF_Read));
        FileWindow fw{mem_file, 64};

        SearchInFile search{fw};
        search.SetSearchOptions(SearchInFile::Options::FindWholePhrase);
        const auto needle_cf = CFString(needle_str);
        search.ToggleTextSearch(*needle_cf, Encoding::ENCODING_UTF8);

        const auto res = search.Search();
        REQUIRE(res.response == SearchInFile::Response::Found);
        CHECK(res.location->offset == 4);
        CHECK(res.location->bytes_len == 60);
    }
}

static FileWindow MakeFileWindow(std::string_view _data)
{
    assert(_data.data() != nullptr);
    const auto mem_file = std::make_shared<GenericMemReadOnlyFile>("", nullptr, _data);
    REQUIRE(mem_file->Open(VFSFlags::OF_Read));
    return FileWindow{mem_file};
}

} // namespace SearchInFileTest

#undef PREFIX
