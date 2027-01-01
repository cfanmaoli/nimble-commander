// Copyright (C) 2014-2025 Michael Kazakov. Subject to GNU General Public License version 3.
#include <sys/dirent.h>
#include <VFS/VFS.h>
#include <VFS/VFSListingInput.h>
#include "PanelDataEntriesComparator.h"
#include "PanelDataItemVolatileData.h"
#include <memory>
#include <span>
#include <fmt/format.h>
#include "Tests.h"

#define PREFIX "IndirectListingComparator "

namespace {

using namespace nc;
using namespace nc::base;
using namespace nc::panel::data;

namespace {
struct DummyListingEntry {
    std::string name;
    std::optional<std::string> display_name;
    bool is_directory = false;
};
} // namespace

VFSListingPtr ProduceDummyListing(std::span<const DummyListingEntry> _entries)
{
    vfs::ListingInput l;

    l.directories.reset(variable_container<>::type::common);
    l.directories[0] = "/";

    l.hosts.reset(variable_container<>::type::common);
    l.hosts[0] = VFSHost::DummyHost();

    size_t index = 0;
    for( auto &i : _entries ) {
        l.filenames.emplace_back(i.name);
        l.unix_modes.emplace_back(i.is_directory ? (S_IRUSR | S_IWUSR | S_IFDIR) : (S_IRUSR | S_IWUSR | S_IFREG));
        l.unix_types.emplace_back(i.is_directory ? DT_DIR : DT_REG);
        if( i.display_name )
            l.display_filenames.insert(index, *i.display_name);
        ++index;
    }
    return VFSListing::Build(std::move(l));
}

TEST_CASE(PREFIX "SortByName")
{
    std::array<DummyListingEntry, 5> entries;
    entries[0].name = "A";
    entries[1].name = "B";
    entries[1].is_directory = true;
    entries[2].name = "A";
    entries[2].display_name = "C";
    entries[2].is_directory = true;
    entries[3].name = "B";
    entries[3].display_name = "b";
    entries[4].name = "b";
    entries[4].is_directory = true;
    const auto listing = ProduceDummyListing(entries);
    const std::array<ItemVolatileData, 5> vd;

    SortMode sort;
    sort.sort = SortMode::SortByName;

    SECTION("Default flags")
    {
        const IndirectListingComparator cmp(*listing, vd, sort);
        CHECK(cmp(0, 0) == false); // A vs A
        CHECK(cmp(0, 1) == true);  // A vs B'
        CHECK(cmp(1, 0) == false); // B' vs A
        CHECK(cmp(0, 2) == true);  // A vs A(C)'
        CHECK(cmp(2, 0) == false); // A(C)' vs A
        CHECK(cmp(2, 2) == false); // A(C)' vs A(C)'
        CHECK(cmp(1, 3) == false); // B' vs B(b)
        CHECK(cmp(3, 1) == false); // B(b) vs B'
        CHECK(cmp(3, 4) == false); // B(b) vs b'
        CHECK(cmp(4, 3) == false); // b' vs B(b)
    }
    SECTION("Case-sensitive")
    {
        sort.collation = SortMode::Collation::CaseSensitive;
        const IndirectListingComparator cmp(*listing, vd, sort);
        CHECK(cmp(0, 0) == false); // A vs A
        CHECK(cmp(0, 1) == true);  // A vs B'
        CHECK(cmp(1, 0) == false); // B' vs A
        CHECK(cmp(0, 2) == true);  // A vs A(C)'
        CHECK(cmp(2, 0) == false); // A(C)' vs A
        CHECK(cmp(2, 2) == false); // A(C)' vs A(C)'
        CHECK(cmp(1, 3) == true);  // B' vs B(b)
        CHECK(cmp(3, 1) == false); // B(b) vs B'
        CHECK(cmp(3, 4) == false); // B(b) vs b'
        CHECK(cmp(4, 3) == false); // b' vs B(b)
    }
    SECTION("Separate directories")
    {
        sort.sep_dirs = true;
        const IndirectListingComparator cmp(*listing, vd, sort);
        CHECK(cmp(0, 0) == false); // A vs A
        CHECK(cmp(0, 1) == false); // A vs B'
        CHECK(cmp(1, 0) == true);  // B' vs A
        CHECK(cmp(0, 2) == false); // A vs A(C)'
        CHECK(cmp(2, 0) == true);  // A(C)' vs A
        CHECK(cmp(2, 2) == false); // A(C)' vs A(C)'
        CHECK(cmp(1, 3) == true);  // B' vs B(b)
        CHECK(cmp(3, 1) == false); // B(b) vs B'
        CHECK(cmp(3, 4) == false); // B(b) vs b'
        CHECK(cmp(4, 3) == true);  // b' vs B(b)
    }
    SECTION("Case-sensitive, separate directories")
    {
        sort.collation = SortMode::Collation::CaseSensitive;
        sort.sep_dirs = true;
        const IndirectListingComparator cmp(*listing, vd, sort);
        CHECK(cmp(0, 0) == false); // A vs A
        CHECK(cmp(0, 1) == false); // A vs B'
        CHECK(cmp(1, 0) == true);  // B' vs A
        CHECK(cmp(0, 2) == false); // A vs A(C)'
        CHECK(cmp(2, 0) == true);  // A(C)' vs A
        CHECK(cmp(2, 2) == false); // A(C)' vs A(C)'
        CHECK(cmp(1, 3) == true);  // B' vs B(b)
        CHECK(cmp(3, 1) == false); // B(b) vs B'
        CHECK(cmp(3, 4) == false); // B(b) vs b'
        CHECK(cmp(4, 3) == true);  // b' vs B(b)
    }
}

TEST_CASE(PREFIX "SortByName, collation")
{
    std::array<DummyListingEntry, 5> entries;
    entries[0].name = "A 2";
    entries[1].name = "a 2";
    entries[2].name = "a 10";
    entries[3].name = "__42";
    entries[4].name = "42__";
    const auto listing = ProduceDummyListing(entries);
    const std::array<ItemVolatileData, 5> vd;

    SortMode sort;
    sort.sort = SortMode::SortByName;
    SECTION("CaseSensitive")
    {
        sort.collation = SortMode::Collation::CaseSensitive;
        const IndirectListingComparator cmp(*listing, vd, sort);
        // clang-format off
        bool const v[5][5] = {
            /*        A 2 a 2 a 10 __42 42__ */
            /*A 2*/  {  0,  1,   1,   1,   0 },
            /*a 2*/  {  0,  0,   0,   0,   0 },
            /*a 10*/ {  0,  1,   0,   0,   0 },
            /*__42*/ {  0,  1,   1,   0,   0 },
            /*42__*/ {  1,  1,   1,   1,   0 },
        };
        // clang-format on
        for( int i = 0; i < 5; ++i )
            for( int j = 0; j < 5; ++j ) {
                INFO(fmt::format("'{}' - '{}'", entries[i].name, entries[j].name));
                CHECK(cmp(i, j) == v[i][j]);
            }
    }
    SECTION("CaseInsensitive")
    {
        sort.collation = SortMode::Collation::CaseInsensitive;
        const IndirectListingComparator cmp(*listing, vd, sort);
        // clang-format off
        bool const v[5][5] = {
            /*        A 2 a 2 a 10 __42 42__ */
            /*A 2*/  {  0,  0,   0,   0,   0 },
            /*a 2*/  {  0,  0,   0,   0,   0 },
            /*a 10*/ {  1,  1,   0,   0,   0 },
            /*__42*/ {  1,  1,   1,   0,   0 },
            /*42__*/ {  1,  1,   1,   1,   0 },
        };
        // clang-format on
        for( int i = 0; i < 5; ++i )
            for( int j = 0; j < 5; ++j ) {
                INFO(fmt::format("'{}' - '{}'", entries[i].name, entries[j].name));
                CHECK(cmp(i, j) == v[i][j]);
            }
    }
    SECTION("Natural")
    {
        sort.collation = SortMode::Collation::Natural;
        const IndirectListingComparator cmp(*listing, vd, sort);
        // clang-format off
        bool const v[5][5] = {
            /*        A 2 a 2 a 10 __42 42__ */
            /*A 2*/  {  0,  0,   1,   0,   0 },
            /*a 2*/  {  1,  0,   1,   0,   0 },
            /*a 10*/ {  0,  0,   0,   0,   0 },
            /*__42*/ {  1,  1,   1,   0,   1 },
            /*42__*/ {  1,  1,   1,   0,   0 },
        };
        // clang-format on
        for( int i = 0; i < 5; ++i )
            for( int j = 0; j < 5; ++j ) {
                INFO(fmt::format("'{}'({}) - '{}'({})", entries[i].name, i, entries[j].name, j));
                CHECK(cmp(i, j) == v[i][j]);
            }
    }
}

TEST_CASE(PREFIX "SortByNameRev")
{
    std::array<DummyListingEntry, 5> entries;
    entries[0].name = "A";
    entries[1].name = "B";
    entries[1].is_directory = true;
    entries[2].name = "A";
    entries[2].display_name = "C";
    entries[2].is_directory = true;
    entries[3].name = "B";
    entries[3].display_name = "b";
    entries[4].name = "b";
    entries[4].is_directory = true;
    const auto listing = ProduceDummyListing(entries);
    const std::array<ItemVolatileData, 5> vd;

    SortMode sort;
    sort.sort = SortMode::SortByNameRev;

    SECTION("Default flags")
    {
        const IndirectListingComparator cmp(*listing, vd, sort);
        CHECK(cmp(0, 0) == false); // A vs A
        CHECK(cmp(0, 1) == false); // A vs B'
        CHECK(cmp(1, 0) == true);  // B' vs A
        CHECK(cmp(0, 2) == false); // A vs A(C)'
        CHECK(cmp(2, 0) == true);  // A(C)' vs A
        CHECK(cmp(2, 2) == false); // A(C)' vs A(C)'
        CHECK(cmp(1, 3) == false); // B' vs B(b)
        CHECK(cmp(3, 1) == false); // B(b) vs B'
        CHECK(cmp(3, 4) == false); // B(b) vs b'
        CHECK(cmp(4, 3) == false); // b' vs B(b)
    }
    SECTION("Case-sensitive")
    {
        sort.collation = SortMode::Collation::CaseSensitive;
        const IndirectListingComparator cmp(*listing, vd, sort);
        CHECK(cmp(0, 0) == false); // A vs A
        CHECK(cmp(0, 1) == false); // A vs B'
        CHECK(cmp(1, 0) == true);  // B' vs A
        CHECK(cmp(0, 2) == false); // A vs A(C)'
        CHECK(cmp(2, 0) == true);  // A(C)' vs A
        CHECK(cmp(2, 2) == false); // A(C)' vs A(C)'
        CHECK(cmp(1, 3) == false); // B' vs B(b)
        CHECK(cmp(3, 1) == true);  // B(b) vs B'
        CHECK(cmp(3, 4) == false); // B(b) vs b'
        CHECK(cmp(4, 3) == false); // b' vs B(b)
    }
    SECTION("Separate directories")
    {
        sort.sep_dirs = true;
        const IndirectListingComparator cmp(*listing, vd, sort);
        CHECK(cmp(0, 0) == false); // A vs A
        CHECK(cmp(0, 1) == false); // A vs B'
        CHECK(cmp(1, 0) == true);  // B' vs A
        CHECK(cmp(0, 2) == false); // A vs A(C)'
        CHECK(cmp(2, 0) == true);  // A(C)' vs A
        CHECK(cmp(2, 2) == false); // A(C)' vs A(C)'
        CHECK(cmp(1, 3) == true);  // B' vs B(b)
        CHECK(cmp(3, 1) == false); // B(b) vs B'
        CHECK(cmp(3, 4) == false); // B(b) vs b'
        CHECK(cmp(4, 3) == true);  // b' vs B(b)
    }
    SECTION("Case-sensitive, separate directories")
    {
        sort.collation = SortMode::Collation::CaseSensitive;
        sort.sep_dirs = true;
        const IndirectListingComparator cmp(*listing, vd, sort);
        CHECK(cmp(0, 0) == false); // A vs A
        CHECK(cmp(0, 1) == false); // A vs B'
        CHECK(cmp(1, 0) == true);  // B' vs A
        CHECK(cmp(0, 2) == false); // A vs A(C)'
        CHECK(cmp(2, 0) == true);  // A(C)' vs A
        CHECK(cmp(2, 2) == false); // A(C)' vs A(C)'
        CHECK(cmp(1, 3) == true);  // B' vs B(b)
        CHECK(cmp(3, 1) == false); // B(b) vs B'
        CHECK(cmp(3, 4) == false); // B(b) vs b'
        CHECK(cmp(4, 3) == true);  // b' vs B(b)
    }
}

TEST_CASE(PREFIX "Natural ASCII fast path matches NaturalCompare")
{
    const std::vector<std::pair<std::string, std::string>> tricky = {
        {"0", "00"},
        {"00", "000"},
        {"01", "001"},
        {"a1b", "a01b"},
        {"a01b", "a1c"},
        {"0A", "00a"},
        {"A0", "a00"},
        {"a01B", "A1b"},
        {"a-b", "a_b"},
        {"a-b", "ab"},
        {"a b", "ab"},
        {"__42", "42__"},
        {".DS_Store", "0"},
        {"f_2.txt", "f_10.txt"},
        {"3704000039007800090", "370004000039000780090"},
    };
    for( const auto &[lhs, rhs] : tricky ) {
        std::array<DummyListingEntry, 2> entries;
        entries[0].name = lhs;
        entries[1].name = rhs;
        const auto listing = ProduceDummyListing(entries);
        const std::array<ItemVolatileData, 2> vd;
        const IndirectListingComparator cmp(
            *listing, vd, SortMode{.sort = SortMode::SortByName, .collation = SortMode::Collation::Natural});

        const base::CFString cf_lhs(lhs);
        const base::CFString cf_rhs(rhs);
        const int ref = ListingComparatorBase::NaturalCompare(*cf_lhs, *cf_rhs);
        INFO(fmt::format("'{}' vs '{}' (ref={})", lhs, rhs, ref));
        CHECK(cmp(0, 1) == (ref < 0));
        CHECK(cmp(1, 0) == (ref > 0));
    }
}

TEST_CASE(PREFIX "Single-pass ASCII fast paths match CFString on combining marks and mixed Unicode")
{
    const std::vector<std::pair<std::string, std::string>> pairs = {
        {"a\xCC\x81", "b"},                       // NFD á vs b
        {"e", "e\xCC\x81"},                       // e vs NFD é
        {"caf\xC3\xA9", "cafe\xCC\x81"},          // NFC vs NFD
        {"12\xCC\x81", "100"},                    // digits followed by combining mark
        {"12\xCC\x81", "alpha"},                  // digits+combining vs ASCII word
        {"abcdefgh\xCC\x81", "abcdefgi"},         // combining mark at byte 8 boundary
        {"abcdefgh\xCC\x81", "abcdefgh"},         // combining mark at byte 8 vs exact 8-byte prefix
        {"file_1", "file_2\xCC\x81"},             // natural digit followed by combining mark
        {"file_01", "file_1\xCC\x81"},            // zero run + combining mark
        {"a\tb", "a b"},                          // control char vs space
        {"\xD0\xB0\xD0\xB0", "\xD0\x90\xD0\x90"}, // Cyrillic case
        {"\xE4\xB8\xAD\xE6\x96\x87", "zhongwen"}, // CJK vs ASCII
    };

    const SortMode::Collation collations[] = {
        SortMode::Collation::CaseSensitive,
        SortMode::Collation::CaseInsensitive,
        SortMode::Collation::Natural,
    };

    for( const auto collation : collations ) {
        for( const auto &[lhs, rhs] : pairs ) {
            std::array<DummyListingEntry, 2> entries;
            entries[0].name = lhs;
            entries[1].name = rhs;
            const auto listing = ProduceDummyListing(entries);
            const std::array<ItemVolatileData, 2> vd;
            const SortMode mode{.sort = SortMode::SortByName, .collation = collation};
            const IndirectListingComparator cmp(*listing, vd, mode);

            const base::CFString cf_lhs(lhs);
            const base::CFString cf_rhs(rhs);
            int ref = 0;
            if( collation == SortMode::Collation::Natural )
                ref = ListingComparatorBase::NaturalCompare(*cf_lhs, *cf_rhs);
            else if( collation == SortMode::Collation::CaseInsensitive )
                ref = static_cast<int>(CFStringCompare(*cf_lhs, *cf_rhs, kCFCompareCaseInsensitive));
            else
                ref = static_cast<int>(CFStringCompare(*cf_lhs, *cf_rhs, 0));

            CHECK(cmp(0, 1) == (ref < 0));
            CHECK(cmp(1, 0) == (ref > 0));
        }
    }
}

TEST_CASE(PREFIX "SortListingEntries matches IndirectListingComparator across all modes and collations")
{
    auto build_rich_listing = [](const size_t _count, const bool _with_display_names) {
        vfs::ListingInput l;
        l.directories.reset(variable_container<>::type::common);
        l.directories[0] = "/";
        l.hosts.reset(variable_container<>::type::common);
        l.hosts[0] = VFSHost::DummyHost();
        l.sizes.reset(variable_container<>::type::dense);
        l.mtimes.reset(variable_container<>::type::dense);
        l.btimes.reset(variable_container<>::type::dense);
        l.atimes.reset(variable_container<>::type::dense);
        l.add_times.reset(variable_container<>::type::sparse);
        l.display_filenames.reset(variable_container<>::type::sparse);

        const std::vector<std::string> base_names = {
            "alpha.txt",
            "Alpha.TXT",
            "beta.tar.gz",
            "file_2.log",
            "file_10.log",
            "file_010.log",
            "noext",
            "dir.with.ext",
            "very_long_extension.abcdefghij",
            "very_long_extension.abcdefghi",
            "caf\xC3\xA9.pdf",
            "cafe\xCC\x81.pdf",
            "a\xCC\x81_nfd.txt",
            "abcdefgh\xCC\x81.bin",
            "\xD0\x9F\xD1\x80\xD0\xB8\xD0\xB2\xD0\xB5\xD1\x82.doc",
            "\xE6\x8A\xA5\xE5\x91\x8A.xlsx",
            "__42",
            "42__",
            "same_key_a",
            "same_key_b",
        };

        std::vector<ItemVolatileData> vd(_count);
        for( size_t i = 0; i < _count; ++i ) {
            const bool is_dir = (i % 5 == 0);
            std::string name = base_names[i % base_names.size()];
            if( i >= base_names.size() )
                name = fmt::format("{}_{}", i % 37, name);
            l.filenames.push_back(std::move(name));
            l.unix_modes.push_back(is_dir ? (S_IRUSR | S_IWUSR | S_IFDIR) : (S_IRUSR | S_IWUSR | S_IFREG));
            l.unix_types.push_back(is_dir ? DT_DIR : DT_REG);

            const uint64_t sz = (i % 7 == 0) ? ItemVolatileData::invalid_size : ((i * 997ULL) % 50ULL) * 1024ULL;
            l.sizes.insert(static_cast<unsigned>(i), is_dir ? 0ULL : sz);
            vd[i].size = sz;

            // Include negative (pre-1970) and post-2038 timestamps plus equal ties.
            const time_t mtime = (i % 11 == 0)   ? -2'524'521'600LL
                                 : (i % 11 == 1) ? 2'524'608'000LL
                                                 : static_cast<time_t>(1'700'000'000LL + static_cast<long long>(i % 9));
            l.mtimes.insert(static_cast<unsigned>(i), mtime);
            l.btimes.insert(static_cast<unsigned>(i), mtime - static_cast<time_t>(i % 5));
            l.atimes.insert(static_cast<unsigned>(i), mtime + static_cast<time_t>(i % 4));
            if( i % 3 != 0 )
                l.add_times.insert(static_cast<unsigned>(i), mtime + static_cast<time_t>(i % 7));
            if( _with_display_names && (i % 4 == 0) )
                l.display_filenames.insert(static_cast<unsigned>(i), fmt::format("Disp_{:04}", _count - i));
        }

        return std::pair{VFSListing::Build(std::move(l)), std::move(vd)};
    };

    const SortMode::Mode all_modes[] = {
        SortMode::SortByName,
        SortMode::SortByNameRev,
        SortMode::SortByExt,
        SortMode::SortByExtRev,
        SortMode::SortBySize,
        SortMode::SortBySizeRev,
        SortMode::SortByModTime,
        SortMode::SortByModTimeRev,
        SortMode::SortByBirthTime,
        SortMode::SortByBirthTimeRev,
        SortMode::SortByAddTime,
        SortMode::SortByAddTimeRev,
        SortMode::SortByAccessTime,
        SortMode::SortByAccessTimeRev,
        SortMode::SortByRawCName,
    };
    const SortMode::Collation all_collations[] = {
        SortMode::Collation::CaseSensitive,
        SortMode::Collation::CaseInsensitive,
        SortMode::Collation::Natural,
    };

    for( const auto &[count, with_disp] :
         std::vector<std::pair<size_t, bool>>{{30, false}, {120, false}, {120, true}} ) {
        const auto [listing, vd] = build_rich_listing(count, with_disp);
        for( const auto mode_val : all_modes ) {
            for( const auto collation : all_collations ) {
                for( const bool sep_dirs : {false, true} ) {
                    for( const bool extless_dirs : {false, true} ) {
                        if( extless_dirs && mode_val != SortMode::SortByExt && mode_val != SortMode::SortByExtRev )
                            continue;
                        SortMode sm;
                        sm.sort = mode_val;
                        sm.collation = collation;
                        sm.sep_dirs = sep_dirs;
                        sm.extensionless_dirs = extless_dirs;

                        std::vector<unsigned> indices(count);
                        for( unsigned i = 0; i < count; ++i )
                            indices[i] = i;

                        SortListingEntries(indices, *listing, vd, sm, false);

                        const IndirectListingComparator oracle(*listing, vd, sm);
                        for( size_t i = 1; i < count; ++i ) {
                            INFO(fmt::format("count={} disp={} mode={} col={} sep={} extless={} i={}",
                                             count,
                                             with_disp,
                                             static_cast<int>(mode_val),
                                             static_cast<int>(collation),
                                             sep_dirs,
                                             extless_dirs,
                                             i));
                            CHECK_FALSE(oracle(indices[i], indices[i - 1]));
                        }
                    }
                }
            }
        }
    }

    // Parallel threshold path (>= 10,000 items) across Name/Ext/Size/ModTime.
    const auto [large_listing, large_vd] = build_rich_listing(10'500, false);
    for( const auto mode_val :
         {SortMode::SortByName, SortMode::SortByExt, SortMode::SortBySize, SortMode::SortByModTime} ) {
        SortMode sm;
        sm.sort = mode_val;
        sm.sep_dirs = true;
        sm.collation = SortMode::Collation::Natural;
        std::vector<unsigned> indices(large_listing->Count());
        for( unsigned i = 0; i < large_listing->Count(); ++i )
            indices[i] = i;

        SortListingEntries(indices, *large_listing, large_vd, sm, true);
        const IndirectListingComparator oracle(*large_listing, large_vd, sm);
        for( size_t i = 1; i < indices.size(); ++i )
            REQUIRE_FALSE(oracle(indices[i], indices[i - 1]));
    }
}

TEST_CASE(PREFIX "CJK and Unicode adversarial oracle matches CFStringCompare and NaturalCompare")
{
    const std::vector<std::string> adversarial = {
        // ASCII and 7/8/9-byte boundary traps
        "a",
        "A",
        "abcdefg",
        "abcdefgh",
        "abcdefgH",
        "abcdefghi",
        "abcdefghI",
        "abcdefgh\xC3\xA9",
        "abcdefgh\xC3\x89",
        "abcdefgh\xE4\xB8\xAD",
        "abcdefgh\xEF\xBC\x81",
        "abcdefgh\xF0\x9F\x98\x80",
        "abcdefgh\xF0\x9F\x98\x81",
        "abcdef\xC3\x9F",
        "abcdefss",
        "abcdefg\xC3\x9F",
        "abcdefgs",
        "abcdefgSS",
        "abcde\xEF\xAC\x83",
        "abcdeffi",
        "abcdeFFI",
        "abcdef\xEE\x80\x80",
        "abcdef\xF0\x9F\x98\x80",
        // Simplified & Traditional Chinese, polyphones, mixed digits, Ext A/B, Compat
        "\xE9\x98\xBF",
        "\xE5\x95\x8A",
        "\xE5\xAE\x89",
        "\xE5\x8C\x97\xE4\xBA\xAC",
        "\xE4\xB8\x8A\xE6\xB5\xB7",
        "\xE9\x87\x8D",
        "\xE9\x87\x8D\xE5\xBA\x86",
        "\xE5\xA4\xA7",
        "\xE9\x95\xBF",
        "\xE9\x95\xBF\xE6\xB2\x99",
        "\xE5\x9B\xBD",
        "\xE5\x9C\x8B",
        "\xE9\xBE\x99",
        "\xE9\xBE\x8D",
        "\xE7\xAC\xAC"
        "2\xE7\xAB\xA0",
        "\xE7\xAC\xAC"
        "02\xE7\xAB\xA0",
        "\xE7\xAC\xAC"
        "10\xE7\xAB\xA0",
        "\xE6\x96\x87\xE4\xBB\xB6_1",
        "\xE6\x96\x87\xE4\xBB\xB6_01",
        "\xE6\x96\x87\xE4\xBB\xB6_2",
        "\xE6\x96\x87\xE4\xBB\xB6_10",
        "\xE4\xB8\xAD\xE6\x96\x87\xE6\x8A\xA5\xE5\x91\x8A"
        "1",
        "\xE4\xB8\xAD\xE6\x96\x87\xE6\x8A\xA5\xE5\x91\x8A"
        "2",
        "\xE4\xB8\xAD\xE6\x96\x87\xE6\x8A\xA5\xE5\x91\x8A"
        "a",
        "\xE4\xB8\xAD\xE6\x96\x87\xE6\x8A\xA5\xE5\x91\x8A"
        "A",
        "\xE3\x90\x80",
        "\xF0\xA0\x80\x80",
        "\xEF\xA4\x80",
        "\xE8\xB1\x88",
        // Japanese: Hiragana, Katakana, Halfwidth Katakana, voiced, prolonged, Kanji
        "\xE3\x81\x82",
        "\xE3\x82\xA2",
        "\xEF\xBD\xB1",
        "\xE3\x81\x8B",
        "\xE3\x81\x8C",
        "\xE3\x82\xAB",
        "\xE3\x82\xAC",
        "\xEF\xBD\xB6",
        "\xEF\xBD\xB6\xEF\xBE\x9E",
        "\xE3\x81\x8B\xE3\x81\x82",
        "\xE3\x81\x8B\xE3\x83\xBC",
        "\xE6\x97\xA5\xE6\x9C\xAC",
        // Korean: Hangul NFC vs NFD Jamo
        "\xEA\xB0\x80",
        "\xE1\x84\x80\xE1\x85\xA1",
        "\xEA\xB0\x81",
        "\xE1\x84\x80\xE1\x85\xA1\xE1\x86\xA8",
        "\xED\x95\x9C\xEA\xB8\x80",
        // Accented Latin NFC/NFD, German, Nordic, Turkish, Greek, ligatures, symbols
        "\xC3\xA9",
        "e\xCC\x81",
        "\xC3\x89",
        "E\xCC\x81",
        "caf\xC3\xA9",
        "cafe\xCC\x81",
        "CAF\xC3\x89",
        "a\xCC\x81\xCC\xA3",
        "a\xCC\xA3\xCC\x81",
        "\xC3\x9F",
        "ss",
        "SS",
        "\xE1\xBA\x9E",
        "\xC3\xB8",
        "\xC3\xA5",
        "\xC3\xA6",
        "\xC4\xB0",
        "\xC4\xB1",
        "i",
        "I",
        "i\xCC\x87",
        "\xCE\xA3",
        "\xCF\x83",
        "\xCF\x82",
        "\xEF\xAC\x81",
        "fi",
        "\xE2\x84\xAB",
        "\xC3\x85",
        "\xE2\x84\xA6",
        "\xCE\xA9",
        // Fullwidth digits/punctuation, huge numbers, surrogate boundaries, emoji, non-BMP cased
        "\xEF\xBC\x90",
        "\xEF\xBC\x91",
        "\xEF\xBC\x91\xEF\xBC\x90",
        "2",
        "18446744073709551615",
        "18446744073709551616",
        "\xEF\xBC\x88",
        "\xE3\x80\x90",
        "\xE3\x80\x81",
        "\xE3\x80\x82",
        "\xED\x9F\xBF",
        "\xEE\x80\x80",
        "\xEF\xBC\x81",
        "\xEF\xBF\xBF",
        "\xF0\x90\x90\x80",
        "\xF0\x90\x90\xA8",
        "\xF0\x9F\x98\x80",
        "\xF0\x9F\x98\x81",
        "\xF0\x9F\x91\xA8\xE2\x80\x8D\xF0\x9F\x91\xA9\xE2\x80\x8D\xF0\x9F\x91\xA7",
        "\xF0\x9F\x91\x8D",
        "\xF0\x9F\x91\x8D\xF0\x9F\x8F\xBB",
        "\xF0\x9F\x87\xA8\xF0\x9F\x87\xB3",
        // Leading BOM, double BOM, mid-string BOM, invalid UTF-8 (MacRoman fallback)
        "\xEF\xBB\xBF",
        "\xEF\xBB\xBF"
        "a",
        "\xEF\xBB\xBF\xEF\xBB\xBF",
        "a\xEF\xBB\xBF"
        "b",
        "\xFF",
        "abc\xFF",
        "abcdefgh\xFF",
        "\xE4\xB8\xAD\xFF",
    };

    std::vector<DummyListingEntry> entries;
    entries.reserve(adversarial.size());
    for( size_t i = 0; i < adversarial.size(); ++i ) {
        entries.push_back(
            DummyListingEntry{.name = adversarial[i], .display_name = std::nullopt, .is_directory = (i % 7 == 0)});
    }
    const auto listing = ProduceDummyListing(entries);
    const std::vector<ItemVolatileData> vd(entries.size());

    const auto cf_ground_truth = [&](const SortMode::Collation _col, const unsigned _a, const unsigned _b) -> int {
        const CFStringRef ca = listing->DisplayFilenameCF(_a);
        const CFStringRef cb = listing->DisplayFilenameCF(_b);
        if( _col == SortMode::Collation::CaseSensitive )
            return static_cast<int>(CFStringCompare(ca, cb, 0));
        if( _col == SortMode::Collation::CaseInsensitive )
            return static_cast<int>(CFStringCompare(ca, cb, kCFCompareCaseInsensitive));
        return ListingComparatorBase::NaturalCompare(ca, cb);
    };

    const SortMode::Collation all_collations[] = {
        SortMode::Collation::CaseSensitive,
        SortMode::Collation::CaseInsensitive,
        SortMode::Collation::Natural,
    };

    // 1. Exhaustive all-pairs oracle on IndirectListingComparator against raw CFStringCompare / NaturalCompare.
    for( const auto col : all_collations ) {
        const SortMode sm{.sort = SortMode::SortByName, .collation = col};
        const IndirectListingComparator cmp(*listing, vd, sm);
        for( unsigned i = 0; i < listing->Count(); ++i ) {
            for( unsigned j = 0; j < listing->Count(); ++j ) {
                const int ref = cf_ground_truth(col, i, j);
                INFO(fmt::format("col={} i={} j={} ref={}", static_cast<int>(col), i, j, ref));
                REQUIRE(cmp(i, j) == (ref < 0));
            }
        }
    }

    // 2. SortListingEntries (Schwartzian path, N >= 64) for Name / NameRev / sep_dirs.
    // CaseSensitive and CaseInsensitive satisfy strict weak ordering on the full adversarial corpus
    // (including polyphone prefix pairs and >2^64 integers).
    for( const auto col : {SortMode::Collation::CaseSensitive, SortMode::Collation::CaseInsensitive} ) {
        for( const auto mode : {SortMode::SortByName, SortMode::SortByNameRev} ) {
            for( const bool sep_dirs : {false, true} ) {
                const SortMode sm{.sort = mode, .sep_dirs = sep_dirs, .collation = col};
                std::vector<unsigned> indices(listing->Count());
                for( unsigned i = 0; i < listing->Count(); ++i )
                    indices[i] = i;

                SortListingEntries(indices, *listing, vd, sm, false);

                const IndirectListingComparator oracle(*listing, vd, sm);
                for( size_t k = 1; k < indices.size(); ++k ) {
                    const unsigned prev = indices[k - 1];
                    const unsigned curr = indices[k];
                    INFO(fmt::format(
                        "col={} mode={} sep={} k={}", static_cast<int>(col), static_cast<int>(mode), sep_dirs, k));
                    REQUIRE_FALSE(oracle(curr, prev));
                    if( !sep_dirs || listing->IsDir(curr) == listing->IsDir(prev) ) {
                        const int ref = cf_ground_truth(col, curr, prev);
                        if( mode == SortMode::SortByName )
                            REQUIRE_FALSE(ref < 0);
                        else
                            REQUIRE_FALSE(ref > 0);
                    }
                }
            }
        }
    }

    // Natural SortListingEntries on CJK/Japanese/Korean/NFD/Emoji/mixed-digit filenames.
    // Excludes Apple localizedStandardCompare: non-transitive inputs (e.g. zh_CN "重"<"重庆"<"大"<"重"
    // and uint64 numeric wraparound) which trip libc++ Debug strict-weak-ordering assertions inside std::sort.
    {
        const std::vector<std::string> natural_corpus = {
            "\xE9\x98\xBF",
            "\xE5\x95\x8A",
            "\xE5\xAE\x89",
            "\xE5\x8C\x97\xE4\xBA\xAC",
            "\xE4\xB8\x8A\xE6\xB5\xB7",
            "\xE5\xB9\xBF\xE5\xB7\x9E",
            "\xE6\xB7\xB1\xE5\x9C\xB3",
            "\xE7\xAC\xAC"
            "1\xE7\xAB\xA0",
            "\xE7\xAC\xAC"
            "2\xE7\xAB\xA0",
            "\xE7\xAC\xAC"
            "02\xE7\xAB\xA0",
            "\xE7\xAC\xAC"
            "10\xE7\xAB\xA0",
            "\xE6\x96\x87\xE4\xBB\xB6_1",
            "\xE6\x96\x87\xE4\xBB\xB6_01",
            "\xE6\x96\x87\xE4\xBB\xB6_2",
            "\xE6\x96\x87\xE4\xBB\xB6_10",
            "\xE3\x81\x82",
            "\xE3\x82\xA2",
            "\xEF\xBD\xB1",
            "\xE3\x81\x8B",
            "\xE3\x81\x8C",
            "\xE3\x82\xAB",
            "\xE3\x82\xAC",
            "\xE6\x97\xA5\xE6\x9C\xAC",
            "\xEA\xB0\x80",
            "\xE1\x84\x80\xE1\x85\xA1",
            "\xED\x95\x9C\xEA\xB8\x80",
            "caf\xC3\xA9",
            "cafe\xCC\x81",
            "CAF\xC3\x89",
            "\xC3\x9F",
            "ss",
            "\xF0\x9F\x98\x80",
            "\xF0\x9F\x98\x81",
            "file_1.txt",
            "file_2.txt",
            "file_10.txt",
            "File_10.txt",
        };
        std::vector<DummyListingEntry> nat_entries;
        nat_entries.reserve(80);
        for( size_t i = 0; i < 80; ++i ) {
            std::string name = natural_corpus[i % natural_corpus.size()];
            if( i >= natural_corpus.size() )
                name = fmt::format("{}_{}", name, i);
            nat_entries.push_back(
                DummyListingEntry{.name = std::move(name), .display_name = std::nullopt, .is_directory = (i % 6 == 0)});
        }
        const auto nat_listing = ProduceDummyListing(nat_entries);
        const std::vector<ItemVolatileData> nat_vd(nat_entries.size());
        for( const auto mode : {SortMode::SortByName, SortMode::SortByNameRev} ) {
            const SortMode sm{.sort = mode, .sep_dirs = true, .collation = SortMode::Collation::Natural};
            std::vector<unsigned> indices(nat_listing->Count());
            for( unsigned i = 0; i < nat_listing->Count(); ++i )
                indices[i] = i;

            SortListingEntries(indices, *nat_listing, nat_vd, sm, false);

            const IndirectListingComparator oracle(*nat_listing, nat_vd, sm);
            for( size_t k = 1; k < indices.size(); ++k )
                REQUIRE_FALSE(oracle(indices[k], indices[k - 1]));
        }
    }

    // 3. Parallel CJK/Unicode sort path (N = 10,500) for CaseSensitive and CaseInsensitive.
    {
        std::vector<DummyListingEntry> big_entries;
        big_entries.reserve(10'500);
        for( size_t i = 0; i < 10'500; ++i ) {
            std::string name = adversarial[i % adversarial.size()];
            if( i >= adversarial.size() )
                name = fmt::format("{}_{:04}", name, (i * 2654435761ULL) % 10'000ULL);
            big_entries.push_back(
                DummyListingEntry{.name = std::move(name), .display_name = std::nullopt, .is_directory = (i % 5 == 0)});
        }
        const auto big_listing = ProduceDummyListing(big_entries);
        const std::vector<ItemVolatileData> big_vd(big_entries.size());

        for( const auto col : {SortMode::Collation::CaseSensitive, SortMode::Collation::CaseInsensitive} ) {
            for( const auto mode : {SortMode::SortByName, SortMode::SortByNameRev} ) {
                const SortMode sm{.sort = mode, .sep_dirs = true, .collation = col};
                std::vector<unsigned> indices(big_listing->Count());
                for( unsigned i = 0; i < big_listing->Count(); ++i )
                    indices[i] = i;

                SortListingEntries(indices, *big_listing, big_vd, sm, true);

                for( size_t k = 1; k < indices.size(); ++k ) {
                    const unsigned prev = indices[k - 1];
                    const unsigned curr = indices[k];
                    if( big_listing->IsDir(prev) != big_listing->IsDir(curr) ) {
                        REQUIRE(big_listing->IsDir(prev));
                        continue;
                    }
                    const CFStringCompareFlags flags =
                        (col == SortMode::Collation::CaseInsensitive) ? kCFCompareCaseInsensitive : 0;
                    const CFComparisonResult ref = CFStringCompare(
                        big_listing->DisplayFilenameCF(curr), big_listing->DisplayFilenameCF(prev), flags);
                    if( mode == SortMode::SortByName )
                        REQUIRE_FALSE(ref == kCFCompareLessThan);
                    else
                        REQUIRE_FALSE(ref == kCFCompareGreaterThan);
                }
            }
        }
    }
}

} // namespace

#undef PREFIX
