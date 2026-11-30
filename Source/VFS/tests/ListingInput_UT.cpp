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

} // namespace

#undef PREFIX
