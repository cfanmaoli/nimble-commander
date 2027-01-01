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

} // namespace

#undef PREFIX
