// Copyright (C) 2020-2025 Michael Kazakov. Subject to GNU General Public License version 3.
#include "Tests.h"
#include "TestEnv.h"
#include <VFSListingInput.h>
#include <Native.h>
#include <VFSDeclarations.h>
#include <Base/mach_time.h>
#include <Base/variable_container.h>
#include <dirent.h>
#include <thread>

#define PREFIX "nc::vfs::ListingInput "

namespace {

using namespace nc;
using namespace nc::vfs;
using nc::base::variable_container;

TEST_CASE(PREFIX "Title is preserved after building")
{
    ListingInput input;
    input.title = "Test";
    input.hosts.insert(0, TestEnv().vfs_native);
    input.directories.insert(0, "/");
    auto listing = Listing::Build(std::move(input));
    REQUIRE(listing);
    CHECK(listing->Title() == "Test");
}

TEST_CASE(PREFIX "Title is preserved after updating")
{
    ListingInput input;
    input.title = "Test";
    input.hosts.insert(0, TestEnv().vfs_native);
    input.directories.insert(0, "/");
    auto orig_listing = Listing::Build(std::move(input));
    REQUIRE(orig_listing);
    auto updated_listing = Listing::ProduceUpdatedTemporaryPanelListing(*orig_listing, {});
    REQUIRE(updated_listing);
    CHECK(updated_listing->Title() == "Test");
}

TEST_CASE(PREFIX "Prodives a correct ticks timestamp")
{
    ListingInput input;
    input.hosts.insert(0, TestEnv().vfs_native);
    input.directories.insert(0, "/");
    const auto old_ts = nc::base::machtime();
    std::this_thread::sleep_for(std::chrono::microseconds(1));
    const auto listing = Listing::Build(std::move(input));
    std::this_thread::sleep_for(std::chrono::microseconds(1));
    const auto new_ts = nc::base::machtime();
    CHECK(listing->BuildTicksTimestamp() >= old_ts);
    CHECK(listing->BuildTicksTimestamp() <= new_ts);
}

TEST_CASE(PREFIX "ProducePatchedListing preserves the surviving entries")
{
    const auto build = [](const std::vector<std::string> &_names, bool _with_times) {
        ListingInput input;
        input.hosts.insert(0, TestEnv().vfs_native);
        input.directories.insert(0, "/dir/");
        if( _with_times ) {
            input.sizes.reset(variable_container<>::type::dense);
            input.inodes.reset(variable_container<>::type::dense);
            input.mtimes.reset(variable_container<>::type::dense);
        }
        for( size_t i = 0; i != _names.size(); ++i ) {
            input.filenames.emplace_back(_names[i]);
            input.unix_modes.emplace_back(S_IFREG | 0644);
            input.unix_types.emplace_back(DT_REG);
            if( _with_times ) {
                input.sizes.insert(i, 100 + i);
                input.inodes.insert(i, 1000 + i);
                input.mtimes.insert(i, 1'700'000'000 + static_cast<time_t>(i));
            }
        }
        return Listing::Build(std::move(input));
    };

    const auto base = build({"a", "b", "c"}, true);
    REQUIRE(base);
    REQUIRE(base->Count() == 3);

    const auto appended = build({"d"}, true);
    REQUIRE(appended);

    const std::vector<unsigned> removed = {1}; // drop "b"
    const auto patched = Listing::ProducePatchedListing(*base, removed, {appended});
    REQUIRE(patched);
    REQUIRE(patched->Count() == 3);
    CHECK(patched->Filename(0) == "a");
    CHECK(patched->Filename(1) == "c");
    CHECK(patched->Filename(2) == "d");
    CHECK(patched->Size(0) == 100);
    CHECK(patched->Size(1) == 102);
    CHECK(patched->HasMTime(1));
    CHECK(patched->MTime(1) == 1'700'000'002);
    CHECK(patched->Directory(0) == "/dir/");
    CHECK(patched->IsReg(0));
}

TEST_CASE(PREFIX "ProducePatchedListing preserves symlinks, display names, tags and sparse add times")
{
    ListingInput base_in;
    base_in.hosts.insert(0, TestEnv().vfs_native);
    base_in.directories.insert(0, "/dir/");
    for( const char *name : {"a", "drop_me", "link_item"} ) {
        base_in.filenames.emplace_back(name);
        base_in.unix_modes.emplace_back(S_IFREG | 0644);
        base_in.unix_types.emplace_back(DT_REG);
    }
    base_in.unix_types[2] = DT_LNK;
    base_in.symlinks.insert(2, "target_a");
    base_in.display_filenames.insert(0, "Localized A");
    base_in.add_times.insert(2, 1'700'000'100);
    base_in.tags.emplace(2,
                         std::vector<utility::Tags::Tag>{
                             utility::Tags::Tag{utility::Tags::Tag::Internalize("Red"), utility::Tags::Color::Red}});
    const auto base = Listing::Build(std::move(base_in));
    REQUIRE(base);

    ListingInput app_in;
    app_in.hosts.insert(0, TestEnv().vfs_native);
    app_in.directories.insert(0, "/dir/");
    app_in.filenames.emplace_back("new_app.app");
    app_in.unix_modes.emplace_back(S_IFDIR | 0755);
    app_in.unix_types.emplace_back(DT_LNK);
    app_in.symlinks.insert(0, "/Applications/NewApp.app");
    app_in.display_filenames.insert(0, "New App");
    app_in.add_times.insert(0, 1'700'000'200);
    app_in.tags.emplace(0,
                        std::vector<utility::Tags::Tag>{
                            utility::Tags::Tag{utility::Tags::Tag::Internalize("Blue"), utility::Tags::Color::Blue}});
    const auto appended = Listing::Build(std::move(app_in));
    REQUIRE(appended);

    // Pre-materialize one CFString on base to verify cached CFStrings survive patching.
    const CFStringRef cached_a = base->FilenameCF(0);
    REQUIRE(cached_a != nullptr);

    const std::vector<unsigned> removed = {1}; // drop "drop_me", shifting "link_item" from 2 -> 1
    const auto patched = Listing::ProducePatchedListing(*base, removed, {appended});
    REQUIRE(patched);
    REQUIRE(patched->Count() == 3);

    CHECK(patched->Filename(0) == "a");
    CHECK(patched->FilenameCF(0) == cached_a);
    CHECK(patched->HasDisplayFilename(0));
    CHECK(patched->DisplayFilename(0) == "Localized A");
    CHECK_FALSE(patched->HasSymlink(0));
    CHECK_FALSE(patched->HasTags(0));
    CHECK_FALSE(patched->HasAddTime(0));

    CHECK(patched->Filename(1) == "link_item");
    CHECK(patched->HasSymlink(1));
    CHECK(patched->Symlink(1) == "target_a");
    CHECK(patched->HasAddTime(1));
    CHECK(patched->AddTime(1) == 1'700'000'100);
    REQUIRE(patched->HasTags(1));
    REQUIRE(patched->Tags(1).size() == 1);
    CHECK(patched->Tags(1)[0].Label() == "Red");

    CHECK(patched->Filename(2) == "new_app.app");
    CHECK(patched->HasSymlink(2));
    CHECK(patched->Symlink(2) == "/Applications/NewApp.app");
    CHECK(patched->HasDisplayFilename(2));
    CHECK(patched->DisplayFilename(2) == "New App");
    CHECK(patched->HasAddTime(2));
    CHECK(patched->AddTime(2) == 1'700'000'200);
    REQUIRE(patched->HasTags(2));
    REQUIRE(patched->Tags(2).size() == 1);
    CHECK(patched->Tags(2)[0].Label() == "Blue");
}

TEST_CASE(PREFIX "Concurrent FilenameCF materialization is thread-safe")
{
    ListingInput input;
    input.hosts.insert(0, TestEnv().vfs_native);
    input.directories.insert(0, "/dir/");
    constexpr unsigned count = 256;
    for( unsigned i = 0; i != count; ++i ) {
        input.filenames.emplace_back("文件_" + std::to_string(i) + ".txt");
        input.unix_modes.emplace_back(S_IFREG | 0644);
        input.unix_types.emplace_back(DT_REG);
    }
    const auto listing = Listing::Build(std::move(input));
    REQUIRE(listing);

    std::vector<CFStringRef> first_seen(count, nullptr);
    std::vector<std::thread> threads;
    threads.reserve(8);
    for( int t = 0; t < 8; ++t ) {
        threads.emplace_back([&, t] {
            for( unsigned i = 0; i != count; ++i ) {
                const CFStringRef ref = listing->FilenameCF(i);
                REQUIRE(ref != nullptr);
                if( t == 0 )
                    first_seen[i] = ref;
            }
        });
    }
    for( auto &th : threads )
        th.join();
    for( unsigned i = 0; i != count; ++i )
        CHECK(listing->FilenameCF(i) == first_seen[i]);
}

TEST_CASE(PREFIX "Filename arena handles edge cases, multi-run removals and empty base patches")
{
    ListingInput in;
    in.hosts.insert(0, TestEnv().vfs_native);
    in.directories.insert(0, "/dir/");
    const std::string long_name = "a_very_long_filename_exceeding_sso_threshold_1234567890_suffix.tar.gz";
    const std::vector<std::string> names = {
        "..", "a", "drop_first_mid", long_name, "drop_second_mid", "z.txt", "drop_last"};
    for( const auto &name : names ) {
        in.filenames.emplace_back(name);
        in.unix_modes.emplace_back(S_IFREG | 0644);
        in.unix_types.emplace_back(DT_REG);
    }
    const auto base = Listing::Build(std::move(in));
    REQUIRE(base);

    CHECK(base->IsDotDot(0));
    CHECK_FALSE(base->IsDotDot(1));
    CHECK(std::string_view{base->FilenameC(3)} == long_name);
    CHECK(std::string_view{base->Extension(3)} == "gz");
    CHECK(base->FilenameWithoutExt(3) == "a_very_long_filename_exceeding_sso_threshold_1234567890_suffix.tar");
    CHECK(base->Path(1) == "/dir/a");
    CHECK(base->Path(0) == "/dir");

    ListingInput app_in;
    app_in.hosts.insert(0, TestEnv().vfs_native);
    app_in.directories.insert(0, "/dir/");
    app_in.filenames.emplace_back("appended_entry.bin");
    app_in.unix_modes.emplace_back(S_IFREG | 0644);
    app_in.unix_types.emplace_back(DT_REG);
    const auto appended = Listing::Build(std::move(app_in));
    REQUIRE(appended);

    // Drop indices 2, 4, and 6 (multiple non-adjacent runs + trailing removal).
    const std::vector<unsigned> removed = {2, 4, 6};
    const auto patched = Listing::ProducePatchedListing(*base, removed, {appended});
    REQUIRE(patched);
    REQUIRE(patched->Count() == 5);
    CHECK(patched->Filename(0) == "..");
    CHECK(patched->Filename(1) == "a");
    CHECK(patched->Filename(2) == long_name);
    CHECK(std::string_view{patched->FilenameC(2)} == long_name);
    CHECK(std::string_view{patched->Extension(2)} == "gz");
    CHECK(patched->Filename(3) == "z.txt");
    CHECK(std::string_view{patched->Extension(3)} == "txt");
    CHECK(patched->Filename(4) == "appended_entry.bin");
    CHECK(std::string_view{patched->FilenameC(4)} == "appended_entry.bin");
    CHECK(std::string_view{patched->Extension(4)} == "bin");

    // Patching an empty uniform listing with an appended chunk.
    ListingInput empty_in;
    empty_in.hosts.insert(0, TestEnv().vfs_native);
    empty_in.directories.insert(0, "/dir/");
    const auto empty_base = Listing::Build(std::move(empty_in));
    REQUIRE(empty_base);
    REQUIRE(empty_base->Empty());
    const auto from_empty = Listing::ProducePatchedListing(*empty_base, {}, {appended});
    REQUIRE(from_empty);
    REQUIRE(from_empty->Count() == 1);
    CHECK(from_empty->Filename(0) == "appended_entry.bin");
    CHECK(std::string_view{from_empty->FilenameC(0)} == "appended_entry.bin");
}

TEST_CASE(PREFIX "Preserves 64-bit timestamps before 1901 and after 2038 across Build and ProducePatchedListing")
{
    constexpr time_t t_1890 = -2'524'521'600LL; // 1890-01-01T00:00:00Z (< INT32_MIN)
    constexpr time_t t_2025 = 1'735'689'600LL;  // 2025-01-01T00:00:00Z (in int32 range)
    constexpr time_t t_2038 = static_cast<time_t>(std::numeric_limits<int32_t>::max());
    constexpr time_t t_2040 = 2'208'988'800LL; // 2040-01-01T00:00:00Z (> INT32_MAX)
    constexpr time_t t_2050 = 2'524'608'000LL; // 2050-01-01T00:00:00Z (> INT32_MAX)

    // 1. Compact base listing (all timestamps in 1901..2038).
    ListingInput base_in;
    base_in.hosts.insert(0, TestEnv().vfs_native);
    base_in.directories.insert(0, "/dir/");
    base_in.filenames = {"a_2025", "b_2038"};
    base_in.unix_modes = {S_IFREG | 0644, S_IFREG | 0644};
    base_in.unix_types = {DT_REG, DT_REG};
    base_in.atimes.reset(variable_container<>::type::dense);
    base_in.mtimes.reset(variable_container<>::type::dense);
    base_in.ctimes.reset(variable_container<>::type::dense);
    base_in.btimes.reset(variable_container<>::type::dense);
    base_in.atimes.resize(2);
    base_in.mtimes.resize(2);
    base_in.ctimes.resize(2);
    base_in.btimes.resize(2);
    base_in.atimes[0] = t_2025;
    base_in.atimes[1] = t_2038;
    base_in.mtimes[0] = t_2025;
    base_in.mtimes[1] = t_2038;
    base_in.ctimes[0] = t_2025;
    base_in.ctimes[1] = t_2038;
    base_in.btimes[0] = t_2025;
    base_in.btimes[1] = t_2038;
    base_in.add_times.insert(1, t_2038);
    const auto compact_base = Listing::Build(std::move(base_in));
    REQUIRE(compact_base);
    CHECK(compact_base->MTime(0) == t_2025);
    CHECK(compact_base->MTime(1) == t_2038);
    CHECK(compact_base->AddTime(1) == t_2038);

    // 2. Appended listing with pre-1901 and post-2038 timestamps across all five columns.
    ListingInput wide_in;
    wide_in.hosts.insert(0, TestEnv().vfs_native);
    wide_in.directories.insert(0, "/dir/");
    wide_in.filenames = {"c_1890", "d_2040"};
    wide_in.unix_modes = {S_IFREG | 0644, S_IFREG | 0644};
    wide_in.unix_types = {DT_REG, DT_REG};
    wide_in.atimes.reset(variable_container<>::type::dense);
    wide_in.mtimes.reset(variable_container<>::type::dense);
    wide_in.ctimes.reset(variable_container<>::type::dense);
    wide_in.btimes.reset(variable_container<>::type::dense);
    wide_in.atimes.resize(2);
    wide_in.mtimes.resize(2);
    wide_in.ctimes.resize(2);
    wide_in.btimes.resize(2);
    wide_in.atimes[0] = t_1890;
    wide_in.atimes[1] = t_2040;
    wide_in.mtimes[0] = t_1890;
    wide_in.mtimes[1] = t_2040;
    wide_in.ctimes[0] = t_1890;
    wide_in.ctimes[1] = t_2040;
    wide_in.btimes[0] = t_1890;
    wide_in.btimes[1] = t_2040;
    wide_in.add_times.insert(0, t_1890);
    wide_in.add_times.insert(1, t_2050);
    const auto wide_chunk = Listing::Build(std::move(wide_in));
    REQUIRE(wide_chunk);
    CHECK(wide_chunk->ATime(0) == t_1890);
    CHECK(wide_chunk->MTime(0) == t_1890);
    CHECK(wide_chunk->CTime(0) == t_1890);
    CHECK(wide_chunk->BTime(0) == t_1890);
    CHECK(wide_chunk->AddTime(0) == t_1890);
    CHECK(wide_chunk->ATime(1) == t_2040);
    CHECK(wide_chunk->MTime(1) == t_2040);
    CHECK(wide_chunk->CTime(1) == t_2040);
    CHECK(wide_chunk->BTime(1) == t_2040);
    CHECK(wide_chunk->AddTime(1) == t_2050);
    // Wide 64-bit time columns use strictly more memory than compact 32-bit time columns.
    CHECK(wide_chunk->ApproximateMemoryFootprint() > compact_base->ApproximateMemoryFootprint());

    // 3. Patching a compact base with a wide chunk promotes columns without clamping.
    const auto promoted = Listing::ProducePatchedListing(*compact_base, {}, {wide_chunk});
    REQUIRE(promoted);
    REQUIRE(promoted->Count() == 4);
    CHECK(promoted->MTime(0) == t_2025);
    CHECK(promoted->MTime(1) == t_2038);
    CHECK(promoted->MTime(2) == t_1890);
    CHECK(promoted->MTime(3) == t_2040);
    CHECK(promoted->ATime(2) == t_1890);
    CHECK(promoted->CTime(3) == t_2040);
    CHECK(promoted->BTime(3) == t_2040);
    CHECK_FALSE(promoted->HasAddTime(0));
    CHECK(promoted->AddTime(1) == t_2038);
    CHECK(promoted->AddTime(2) == t_1890);
    CHECK(promoted->AddTime(3) == t_2050);

    // 4. Removing from a wide listing and appending a compact chunk preserves wide timestamps.
    ListingInput tail_in;
    tail_in.hosts.insert(0, TestEnv().vfs_native);
    tail_in.directories.insert(0, "/dir/");
    tail_in.filenames = {"e_2025"};
    tail_in.unix_modes = {S_IFREG | 0644};
    tail_in.unix_types = {DT_REG};
    tail_in.mtimes.insert(0, t_2025);
    const auto compact_tail = Listing::Build(std::move(tail_in));
    REQUIRE(compact_tail);
    const std::vector<unsigned> removed = {0};
    const auto patched_wide = Listing::ProducePatchedListing(*promoted, removed, {compact_tail});
    REQUIRE(patched_wide);
    REQUIRE(patched_wide->Count() == 4);
    CHECK(patched_wide->MTime(0) == t_2038);
    CHECK(patched_wide->MTime(1) == t_1890);
    CHECK(patched_wide->MTime(2) == t_2040);
    CHECK(patched_wide->MTime(3) == t_2025);
    CHECK(patched_wide->AddTime(0) == t_2038);
    CHECK(patched_wide->AddTime(1) == t_1890);
    CHECK(patched_wide->AddTime(2) == t_2050);
    CHECK_FALSE(patched_wide->HasAddTime(3));

    // 5. Common-mode out-of-range timestamp is preserved verbatim.
    ListingInput common_in;
    common_in.hosts.insert(0, TestEnv().vfs_native);
    common_in.directories.insert(0, "/dir/");
    common_in.filenames = {"f1", "f2"};
    common_in.unix_modes = {S_IFREG | 0644, S_IFREG | 0644};
    common_in.unix_types = {DT_REG, DT_REG};
    common_in.mtimes = variable_container<time_t>{t_2050};
    const auto common_wide = Listing::Build(std::move(common_in));
    REQUIRE(common_wide);
    CHECK(common_wide->MTime(0) == t_2050);
    CHECK(common_wide->MTime(1) == t_2050);
}

TEST_CASE(PREFIX "Build adopts pre-packed filename_arena directly and validates malformed inputs")
{
    ListingInput in;
    in.hosts.insert(0, TestEnv().vfs_native);
    in.directories.insert(0, "/dir/");
    in.AppendArenaFilename("alpha.txt");
    in.AppendArenaFilename("beta_long_name_exceeding_short_string_optimization.tar.gz");
    in.AppendArenaFilename("gamma");
    in.unix_modes = {S_IFREG | 0644, S_IFREG | 0644, S_IFDIR | 0755};
    in.unix_types = {DT_REG, DT_REG, DT_DIR};

    const auto sliced = MakeListingInputRange(in, 1, 3);
    REQUIRE(sliced.HasFilenameArena());
    REQUIRE(sliced.ItemCount() == 2);
    CHECK(sliced.FilenameAt(0) == "beta_long_name_exceeding_short_string_optimization.tar.gz");
    CHECK(sliced.FilenameAt(1) == "gamma");

    const auto listing = Listing::Build(std::move(in));
    REQUIRE(listing);
    REQUIRE(listing->Count() == 3);
    CHECK(listing->Filename(0) == "alpha.txt");
    CHECK(std::string_view{listing->FilenameC(1)} == "beta_long_name_exceeding_short_string_optimization.tar.gz");
    CHECK(std::string_view{listing->Extension(1)} == "gz");
    CHECK(listing->Filename(2) == "gamma");

    ListingInput conflict;
    conflict.hosts.insert(0, TestEnv().vfs_native);
    conflict.directories.insert(0, "/dir/");
    conflict.filenames.emplace_back("a");
    conflict.AppendArenaFilename("a");
    conflict.unix_modes = {S_IFREG | 0644};
    conflict.unix_types = {DT_REG};
    CHECK_THROWS_AS(Listing::Build(std::move(conflict)), std::logic_error);

    ListingInput bad_offsets;
    bad_offsets.hosts.insert(0, TestEnv().vfs_native);
    bad_offsets.directories.insert(0, "/dir/");
    bad_offsets.filename_arena = {'a', '\0'};
    bad_offsets.filename_offsets = {0, 1}; // missing NUL terminator
    bad_offsets.unix_modes = {S_IFREG | 0644};
    bad_offsets.unix_types = {DT_REG};
    CHECK_THROWS_AS(Listing::Build(std::move(bad_offsets)), std::logic_error);
}

TEST_CASE(PREFIX "ProduceUpdatedTemporaryPanelListing reflects in-place renamed entry")
{
    const TestDir dir;
    const auto dir_path = dir.directory;
    const auto a_path = dir_path / "a.txt";
    const auto a_new_path = dir_path / "a_renamed.txt";
    const auto b_path = dir_path / "b.txt";
    REQUIRE(close(open(a_path.c_str(), O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)) == 0);
    REQUIRE(close(open(b_path.c_str(), O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)) == 0);

    ListingInput input;
    input.title = "Temp";
    input.hosts.reset(variable_container<>::type::dense);
    input.directories.reset(variable_container<>::type::dense);
    const std::string &dir_str = dir_path.native();
    input.filenames = {"a.txt", "b.txt"};
    input.unix_modes = {S_IFREG | 0644, S_IFREG | 0644};
    input.unix_types = {DT_REG, DT_REG};
    input.hosts.insert(0, TestEnv().vfs_native);
    input.hosts.insert(1, TestEnv().vfs_native);
    input.directories.insert(0, dir_str);
    input.directories.insert(1, dir_str);

    const auto orig = Listing::Build(std::move(input));
    REQUIRE(orig);
    REQUIRE_FALSE(orig->IsUniform());

    std::filesystem::rename(a_path, a_new_path);

    const auto updated =
        Listing::ProduceUpdatedTemporaryPanelListing(*orig, {}, [](const unsigned _idx) -> std::optional<std::string> {
            if( _idx == 0 )
                return "a_renamed.txt";
            return std::nullopt;
        });
    REQUIRE(updated);
    REQUIRE(updated->Count() == 2);
    CHECK(updated->Filename(0) == "a_renamed.txt");
    CHECK(updated->Filename(1) == "b.txt");
}

TEST_CASE(PREFIX "Indexed directory table deduplicates paths, validates inputs, and reduces memory footprint")
{
    constexpr unsigned kItems = 2000;
    const std::string dir_a = "/Users/example/Projects/VeryLongDirectoryPathAlpha/";
    const std::string dir_b = "/Users/example/Projects/VeryLongDirectoryPathBeta/";

    ListingInput indexed;
    indexed.hosts.insert(0, TestEnv().vfs_native);
    indexed.directory_table = {dir_a, dir_b};
    indexed.directory_indices.reserve(kItems);
    indexed.unix_modes.resize(kItems, S_IFREG | 0644);
    indexed.unix_types.resize(kItems, DT_REG);
    indexed.ResizeNoXAttrs(kItems);
    for( unsigned i = 0; i != kItems; ++i ) {
        indexed.AppendArenaFilename("file_" + std::to_string(i) + ".txt");
        indexed.directory_indices.push_back(i % 2);
        indexed.SetNoXAttrs(i, (i % 3) == 0);
    }

    // Slicing via MakeListingInputRange preserves indexed directories and no_xattrs bits cleanly.
    const auto slice = MakeListingInputRange(indexed, 10, 35);
    REQUIRE(slice.HasIndexedDirectories());
    REQUIRE(slice.ItemCount() == 25);
    const auto sliced_listing = Listing::Build(ListingInput{slice});
    REQUIRE(sliced_listing);
    CHECK_FALSE(sliced_listing->HasCommonDirectory());
    CHECK_FALSE(sliced_listing->IsUniform());
    for( unsigned i = 0; i != 25; ++i ) {
        const unsigned orig = 10 + i;
        CHECK(sliced_listing->Directory(i) == ((orig % 2 == 0) ? dir_a : dir_b));
        CHECK(sliced_listing->Path(i) == (((orig % 2 == 0) ? dir_a : dir_b) + "file_" + std::to_string(orig) + ".txt"));
        CHECK(sliced_listing->HasNoXAttrs(i) == ((orig % 3) == 0));
        CHECK(sliced_listing->Item(i).HasNoXAttrs() == ((orig % 3) == 0));
    }

    const auto indexed_listing = Listing::Build(std::move(indexed));
    REQUIRE(indexed_listing);
    CHECK_FALSE(indexed_listing->HasCommonDirectory());
    CHECK_FALSE(indexed_listing->IsUniform());
    CHECK(indexed_listing->Directory(0) == dir_a);
    CHECK(indexed_listing->Directory(1) == dir_b);
    CHECK(indexed_listing->Path(0) == dir_a + "file_0.txt");
    CHECK(indexed_listing->Path(1) == dir_b + "file_1.txt");
    CHECK(indexed_listing->HasNoXAttrs(0));
    CHECK_FALSE(indexed_listing->HasNoXAttrs(1));
    CHECK(indexed_listing->HasNoXAttrs(3));

    // Compare footprint against dense per-item std::string directories.
    ListingInput dense;
    dense.hosts.insert(0, TestEnv().vfs_native);
    dense.directories.reset(variable_container<>::type::dense);
    dense.directories.resize(kItems);
    dense.unix_modes.resize(kItems, S_IFREG | 0644);
    dense.unix_types.resize(kItems, DT_REG);
    for( unsigned i = 0; i != kItems; ++i ) {
        dense.AppendArenaFilename("file_" + std::to_string(i) + ".txt");
        dense.directories[i] = (i % 2 == 0) ? dir_a : dir_b;
    }
    const auto dense_listing = Listing::Build(std::move(dense));
    REQUIRE(dense_listing);
    CHECK(indexed_listing->ApproximateMemoryFootprint() < dense_listing->ApproximateMemoryFootprint());

    // Validation catches out-of-range directory indices, mismatched counts, and conflicting fields.
    {
        ListingInput bad_idx;
        bad_idx.hosts.insert(0, TestEnv().vfs_native);
        bad_idx.directory_table = {dir_a};
        bad_idx.directory_indices = {1};
        bad_idx.filenames = {"a"};
        bad_idx.unix_modes = {S_IFREG | 0644};
        bad_idx.unix_types = {DT_REG};
        CHECK_THROWS_AS(Listing::Build(std::move(bad_idx)), std::logic_error);
    }
    {
        ListingInput conflict;
        conflict.hosts.insert(0, TestEnv().vfs_native);
        conflict.directories[0] = dir_a;
        conflict.directory_table = {dir_a};
        conflict.directory_indices = {0};
        conflict.filenames = {"a"};
        conflict.unix_modes = {S_IFREG | 0644};
        conflict.unix_types = {DT_REG};
        CHECK_THROWS_AS(Listing::Build(std::move(conflict)), std::logic_error);
    }
}

TEST_CASE(PREFIX "Compose and ProducePatchedListing preserve dense columns, indexed dirs, and no_xattrs")
{
    const auto make_dir_listing = [](const std::string &_dir, const unsigned _count, const unsigned _base) {
        ListingInput in;
        in.hosts.insert(0, TestEnv().vfs_native);
        in.directories[0] = _dir;
        in.sizes.reset(variable_container<>::type::dense);
        in.inodes.reset(variable_container<>::type::dense);
        in.mtimes.reset(variable_container<>::type::dense);
        in.sizes.resize(_count);
        in.inodes.resize(_count);
        in.mtimes.resize(_count);
        in.unix_modes.resize(_count, S_IFREG | 0644);
        in.unix_types.resize(_count, DT_REG);
        in.ResizeNoXAttrs(_count);
        for( unsigned i = 0; i != _count; ++i ) {
            in.AppendArenaFilename("f_" + std::to_string(_base + i) + ".dat");
            in.sizes[i] = 1000 + _base + i;
            in.inodes[i] = 5000 + _base + i;
            in.mtimes[i] = 1'700'000'000 + static_cast<time_t>(_base + i);
            in.SetNoXAttrs(i, ((_base + i) & 1u) == 0);
        }
        return Listing::Build(std::move(in));
    };

    const auto l1 = make_dir_listing("/alpha/", 11, 0);
    const auto l2 = make_dir_listing("/beta/", 13, 100);
    REQUIRE(l1);
    REQUIRE(l2);

    // Full Compose produces indexed directories and dense columns.
    auto composed_in = Listing::Compose({l1, l2});
    CHECK(composed_in.HasIndexedDirectories());
    CHECK(composed_in.HasFilenameArena());
    CHECK(composed_in.directory_table.size() == 2);
    CHECK(composed_in.sizes.mode() == variable_container<>::type::dense);
    CHECK(composed_in.mtimes.mode() == variable_container<>::type::dense);
    const auto composed = Listing::Build(std::move(composed_in));
    REQUIRE(composed);
    REQUIRE(composed->Count() == 24);
    CHECK_FALSE(composed->IsUniform());
    for( unsigned i = 0; i != 11; ++i ) {
        CHECK(composed->Directory(i) == "/alpha/");
        CHECK(composed->Size(i) == 1000 + i);
        CHECK(composed->HasNoXAttrs(i) == ((i & 1u) == 0));
    }
    for( unsigned i = 0; i != 13; ++i ) {
        CHECK(composed->Directory(11 + i) == "/beta/");
        CHECK(composed->Size(11 + i) == 1100 + i);
        CHECK(composed->HasNoXAttrs(11 + i) == (((100 + i) & 1u) == 0));
    }

    // Indexed-selection Compose overload preserves exact selection and no_xattrs.
    auto sel_in = Listing::Compose({l1, l2}, {{0, 5, 10}, {2, 12}});
    CHECK(sel_in.HasIndexedDirectories());
    const auto sel = Listing::Build(std::move(sel_in));
    REQUIRE(sel);
    REQUIRE(sel->Count() == 5);
    CHECK(sel->Filename(0) == "f_0.dat");
    CHECK(sel->HasNoXAttrs(0));
    CHECK(sel->Filename(1) == "f_5.dat");
    CHECK_FALSE(sel->HasNoXAttrs(1));
    CHECK(sel->Filename(3) == "f_102.dat");
    CHECK(sel->Directory(3) == "/beta/");
    CHECK(sel->HasNoXAttrs(3));

    // ProducePatchedListing preserves no_xattrs across unaligned removals & multi-chunk appends.
    const auto chunk_b = make_dir_listing("/alpha/", 9, 200);
    const std::vector<unsigned> removed = {1, 4, 7};
    const auto patched = Listing::ProducePatchedListing(*l1, removed, {chunk_b});
    REQUIRE(patched);
    REQUIRE(patched->Count() == 17);
    const std::vector<unsigned> expected_ids = {0, 2, 3, 5, 6, 8, 9, 10, 200, 201, 202, 203, 204, 205, 206, 207, 208};
    for( unsigned i = 0; i != expected_ids.size(); ++i ) {
        CHECK(patched->Filename(i) == "f_" + std::to_string(expected_ids[i]) + ".dat");
        CHECK(patched->Size(i) == 1000 + expected_ids[i]);
        CHECK(patched->HasNoXAttrs(i) == ((expected_ids[i] & 1u) == 0));
    }
}

TEST_CASE(PREFIX "ProduceUpdatedTemporaryPanelListing parallelizes native stats and updates metadata")
{
    const TestDir dir;
    const std::string dir_str = dir.directory.native();
    constexpr unsigned kCount = 80; // exceeds kParallelThreshold (32)

    ListingInput input;
    input.title = "ParallelTemp";
    input.hosts.insert(0, TestEnv().vfs_native);
    input.directory_table = {dir_str};
    input.directory_indices.resize(kCount, 0);
    input.unix_modes.resize(kCount, S_IFREG | 0644);
    input.unix_types.resize(kCount, DT_REG);

    for( unsigned i = 0; i != kCount; ++i ) {
        const std::string name = "item_" + std::to_string(i) + ".bin";
        input.AppendArenaFilename(name);
        const int fd = ::open((dir.directory / name).c_str(), O_WRONLY | O_CREAT | O_TRUNC, 0644);
        REQUIRE(fd >= 0);
        const std::string data(i + 1, 'x');
        REQUIRE(::write(fd, data.data(), data.size()) == static_cast<ssize_t>(data.size()));
        ::close(fd);
    }

    const auto orig = Listing::Build(std::move(input));
    REQUIRE(orig);

    // Remove every 10th file and grow item_5.bin on disk.
    for( unsigned i = 0; i < kCount; i += 10 )
        REQUIRE(std::filesystem::remove(dir.directory / ("item_" + std::to_string(i) + ".bin")));
    {
        const int fd = ::open((dir.directory / "item_5.bin").c_str(), O_WRONLY | O_TRUNC, 0644);
        REQUIRE(fd >= 0);
        const std::string grown(777, 'Z');
        REQUIRE(::write(fd, grown.data(), grown.size()) == static_cast<ssize_t>(grown.size()));
        ::close(fd);
    }

    const auto updated = Listing::ProduceUpdatedTemporaryPanelListing(*orig, {});
    REQUIRE(updated);
    CHECK(updated->Title() == "ParallelTemp");
    REQUIRE(updated->Count() == kCount - (kCount / 10));

    unsigned out_idx = 0;
    for( unsigned i = 0; i != kCount; ++i ) {
        if( i % 10 == 0 )
            continue;
        CHECK(updated->Filename(out_idx) == "item_" + std::to_string(i) + ".bin");
        CHECK(updated->Directory(out_idx) == dir_str);
        CHECK(updated->Size(out_idx) == (i == 5 ? 777ULL : static_cast<uint64_t>(i + 1)));
        ++out_idx;
    }

    // Immediate cancellation returns nullptr.
    CHECK(Listing::ProduceUpdatedTemporaryPanelListing(*orig, [] { return true; }) == nullptr);
}

TEST_CASE(PREFIX "MakeListingInputRange on empty slice of indexed-directory input builds cleanly")
{
    ListingInput src;
    src.title = "IndexedRange";
    src.hosts.insert(0, TestEnv().vfs_native);
    src.directory_table = {"/dir_a/", "/dir_b/"};
    src.directory_indices = {0, 1};
    src.AppendArenaFilename("one.txt");
    src.AppendArenaFilename("two.txt");
    src.unix_modes = {S_IFREG | 0644, S_IFREG | 0644};
    src.unix_types = {DT_REG, DT_REG};

    auto empty_start = MakeListingInputRange(src, 0, 0);
    const auto built_start = Listing::Build(std::move(empty_start));
    REQUIRE(built_start);
    CHECK(built_start->Empty());
    CHECK(built_start->Title() == "IndexedRange");

    auto empty_end = MakeListingInputRange(src, 2, 2);
    const auto built_end = Listing::Build(std::move(empty_end));
    REQUIRE(built_end);
    CHECK(built_end->Empty());
}

} // namespace

#undef PREFIX
