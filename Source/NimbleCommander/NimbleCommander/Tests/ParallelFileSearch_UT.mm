// Copyright (C) 2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "Tests.h"
#include <NimbleCommander/Core/ParallelFileSearch.h>
#include <VFS/SearchForFiles.h>
#include <VFS/Native.h>
#include <Utility/FSEventsFileUpdateImpl.h>
#include <Utility/NativeFSManagerImpl.h>
#include <Utility/FileMask.h>

#include <algorithm>
#include <chrono>
#include <cstdio>
#include <fmt/core.h>
#include <filesystem>
#include <fstream>
#include <memory>
#include <string>
#include <vector>

#define PREFIX "ParallelFileSearch "

namespace {

struct NativeEnv {
    std::shared_ptr<nc::utility::FSEventsFileUpdate> fsevents;
    std::shared_ptr<nc::utility::NativeFSManager> fs_man;
    std::shared_ptr<nc::vfs::NativeHost> host;
};

const NativeEnv &Env()
{
    [[clang::no_destroy]] static const auto env = [] {
        auto e = std::make_unique<NativeEnv>();
        e->fsevents = std::make_shared<nc::utility::FSEventsFileUpdateImpl>();
        e->fs_man = std::make_shared<nc::utility::NativeFSManagerImpl>();
        e->host = std::make_shared<nc::vfs::NativeHost>(*e->fs_man, *e->fsevents);
        return e;
    }();
    return *env;
}

// A small tree with a known set of names:
//   a.txt  b.txt  c.md  notes.txt  sub/d.txt  sub/e.md  sub/deep/f.txt  empty/
std::filesystem::path MakeTree()
{
    const auto root = std::filesystem::temp_directory_path() / ("nc_rust_search_" + std::to_string(::getpid()));
    std::filesystem::remove_all(root);
    std::filesystem::create_directories(root / "sub" / "deep");
    std::filesystem::create_directories(root / "empty");
    for( const char *name : {"a.txt", "b.txt", "c.md", "notes.txt"} )
        std::ofstream(root / name) << "hello";
    std::ofstream(root / "sub" / "d.txt") << "x";
    std::ofstream(root / "sub" / "e.md") << "xy";
    std::ofstream(root / "sub" / "deep" / "f.txt") << "xyz";
    return root;
}

std::vector<std::string> RunCppSearch(const std::string &_root, const std::string &_mask)
{
    std::vector<std::string> found;
    nc::vfs::SearchForFiles search;
    if( !_mask.empty() )
        search.SetFilterName(nc::utility::FileMask{_mask, nc::utility::FileMask::Type::Mask});
    const bool started = search.Go(
        _root,
        Env().host,
        nc::vfs::SearchForFiles::Options::SearchForFiles | nc::vfs::SearchForFiles::Options::GoIntoSubDirs,
        [&](std::string_view _filename, const char *_in_path, VFSHost &, CFRange) {
            std::string path = _in_path;
            if( !path.empty() && path.back() != '/' )
                path += '/';
            found.emplace_back(path + std::string(_filename));
        },
        nullptr);
    REQUIRE(started);
    search.Wait();
    std::ranges::sort(found);
    return found;
}

std::vector<std::string> RunParallelSearch(const std::string &_root, const std::string &_mask)
{
    std::vector<std::string> found;
    nc::core::ParallelFileSearch search;
    nc::core::ParallelFileSearch::Filter filter;
    filter.mask = _mask;
    filter.search_files = true;
    filter.search_dirs = false;
    filter.go_into_subdirs = true;
    bool finished = false;
    const bool started = search.Go(
        _root,
        filter,
        [&](const nc::core::ParallelFileSearch::Hit &_hit) { found.emplace_back(_hit.dir_path + _hit.name); },
        [&] { finished = true; });
    REQUIRE(started);
    search.Wait();
    REQUIRE(finished);
    std::ranges::sort(found);
    return found;
}

std::vector<std::string> Expected(const std::vector<std::string> &_all, const std::string &_mask)
{
    std::vector<std::string> result;
    const nc::utility::FileMask mask{_mask, nc::utility::FileMask::Type::Mask};
    for( const auto &path : _all ) {
        const auto name = std::filesystem::path(path).filename().string();
        if( mask.MatchName(name) )
            result.emplace_back(path);
    }
    return result;
}

} // namespace

TEST_CASE(PREFIX "finds the same files as the C++ search")
{
    const auto root = MakeTree();
    const std::string root_str = root.string();

    for( const std::string &mask : {std::string{}, std::string("*.txt"), std::string("*.md"), std::string("f*")} ) {
        const auto cpp = RunCppSearch(root_str, mask);
        const auto parallel = RunParallelSearch(root_str, mask);
        CHECK(cpp == parallel);
        // and both agree with the expected set, computed from the mask directly
        if( !mask.empty() )
            CHECK(cpp == Expected(cpp, mask));
    }

    std::filesystem::remove_all(root);
}

TEST_CASE(PREFIX "respects the size filter")
{
    const auto root = MakeTree();
    nc::core::ParallelFileSearch search;
    nc::core::ParallelFileSearch::Filter filter;
    filter.mask = "*.txt";
    filter.min_size = 2;
    std::vector<std::string> found;
    REQUIRE(search.Go(root.string(), filter, [&](const auto &_hit) { found.emplace_back(_hit.name); }, nullptr));
    search.Wait();
    std::ranges::sort(found);
    // b.txt has 5 bytes, d.txt has 1, f.txt has 3, a.txt has 5, notes.txt has 5
    CHECK(found == std::vector<std::string>{"a.txt", "b.txt", "f.txt", "notes.txt"});
    std::filesystem::remove_all(root);
}

TEST_CASE(PREFIX "benchmark against the C++ walker")
{
    // Not an assertion on timing - it prints a comparable pair of numbers. Kept small so that
    // the unit-test run doesn't take long; the real numbers come from Scripts/perf.
    const auto root = std::filesystem::temp_directory_path() / ("nc_rust_search_bench_" + std::to_string(::getpid()));
    std::filesystem::remove_all(root);
    for( int d = 0; d != 20; ++d ) {
        std::filesystem::create_directories(root / ("d" + std::to_string(d)));
        for( int i = 0; i != 250; ++i )
            std::ofstream(root / ("d" + std::to_string(d)) / ("f" + std::to_string(i) + ".txt")) << "x";
    }
    const std::string root_str = root.string();

    const auto time = [](auto &&_fn) {
        const auto begin = std::chrono::steady_clock::now();
        _fn();
        return std::chrono::duration_cast<std::chrono::microseconds>(std::chrono::steady_clock::now() - begin).count();
    };

    size_t cpp_count = 0;
    size_t parallel_count = 0;
    const auto cpp_us = time([&] { cpp_count = RunCppSearch(root_str, "*.txt").size(); });
    const auto parallel_us = time([&] { parallel_count = RunParallelSearch(root_str, "*.txt").size(); });
    CHECK(cpp_count == parallel_count);
    CHECK(cpp_count == 5000);
    fmt::println(stderr,
                 "[perf] parallel_search cpp={}us parallel={}us ratio={:.2f}",
                 cpp_us,
                 parallel_us,
                 parallel_us ? static_cast<double>(cpp_us) / static_cast<double>(parallel_us) : 0.0);
    std::filesystem::remove_all(root);
}
TEST_CASE(PREFIX "supports mask lists and rejects bad roots")
{
    // the C++ matcher understands comma-separated mask lists, unlike the previous implementation
    const auto root = MakeTree();
    const std::string root_str = root.string();
    std::vector<std::string> found;
    nc::core::ParallelFileSearch search;
    nc::core::ParallelFileSearch::Filter filter;
    filter.mask = "*.txt,*.md";
    REQUIRE(search.Go(root_str, filter, [&](const auto &_hit) { found.emplace_back(_hit.name); }, nullptr));
    search.Wait();
    std::ranges::sort(found);
    CHECK(found == std::vector<std::string>{"a.txt", "b.txt", "c.md", "d.txt", "e.md", "f.txt", "notes.txt"});
    std::filesystem::remove_all(root);

    nc::core::ParallelFileSearch bad;
    CHECK(!bad.Go("relative", filter, nullptr, nullptr));
}

TEST_CASE(PREFIX "cancellation stops the walk")
{
    const auto root = MakeTree();
    nc::core::ParallelFileSearch search;
    nc::core::ParallelFileSearch::Filter filter;
    filter.mask = "*.txt";
    std::atomic<int> found{0};
    REQUIRE(search.Go(root.string(), filter, [&](const auto &) { ++found; }, nullptr));
    search.Stop();
    search.Wait();
    // the exact count is a race, but the search must return and must not hang
    CHECK(search.IsRunning() == false);
    std::filesystem::remove_all(root);
}

TEST_CASE(PREFIX "supports RegEx mask_type and populates stat on hits")
{
    const auto root = MakeTree();
    nc::core::ParallelFileSearch search;
    nc::core::ParallelFileSearch::Filter filter;
    filter.mask = "^[ab]\\.txt$";
    filter.mask_type = nc::utility::FileMask::Type::RegEx;
    std::vector<std::string> found;
    bool all_have_stat = true;
    REQUIRE(search.Go(
        root.string(),
        filter,
        [&](const nc::core::ParallelFileSearch::Hit &_hit) {
            found.emplace_back(_hit.name);
            if( !_hit.has_stat || _hit.st.size != 5 )
                all_have_stat = false;
        },
        nullptr));
    search.Wait();
    std::ranges::sort(found);
    CHECK(found == std::vector<std::string>{"a.txt", "b.txt"});
    CHECK(all_have_stat);
    std::filesystem::remove_all(root);
}

TEST_CASE(PREFIX "invalid RegEx mask returns zero matches instead of matching all files")
{
    const auto root = MakeTree();
    nc::core::ParallelFileSearch search;
    nc::core::ParallelFileSearch::Filter filter;
    filter.mask = "[unterminated";
    filter.mask_type = nc::utility::FileMask::Type::RegEx;
    std::vector<std::string> found;
    bool running_in_finish = false;
    REQUIRE(search.Go(
        root.string(),
        filter,
        [&](const nc::core::ParallelFileSearch::Hit &_hit) { found.emplace_back(_hit.name); },
        [&] { running_in_finish = search.IsRunning(); }));
    search.Wait();
    CHECK(found.empty());
    CHECK(running_in_finish);
    CHECK_FALSE(search.IsRunning());
    std::filesystem::remove_all(root);
}

TEST_CASE(PREFIX "populates VFSStat meaning flags and matches symlink-to-directory under search_dirs")
{
    const auto root = std::filesystem::temp_directory_path() / ("nc_pfs_symdir_" + std::to_string(::getpid()));
    std::filesystem::remove_all(root);
    std::filesystem::create_directories(root / "real_dir");
    std::ofstream(root / "plain.txt") << "hello";
    std::filesystem::create_symlink(root / "real_dir", root / "link_dir");

    // 1. Regular file hit must carry meaning bits for size, mode, and mtime.
    {
        nc::core::ParallelFileSearch search;
        nc::core::ParallelFileSearch::Filter filter;
        filter.mask = "plain.txt";
        filter.search_files = true;
        filter.search_dirs = false;
        std::vector<nc::core::ParallelFileSearch::Hit> hits;
        REQUIRE(search.Go(root.string(), filter, [&](const auto &_h) { hits.push_back(_h); }, nullptr));
        search.Wait();
        REQUIRE(hits.size() == 1);
        CHECK(hits[0].has_stat);
        CHECK(hits[0].st.meaning.size == 1);
        CHECK(hits[0].st.meaning.mode == 1);
        CHECK(hits[0].st.meaning.mtime == 1);
        CHECK(hits[0].st.size == 5);
    }

    // 2. Symlink pointing to a directory must match when search_dirs=true and search_files=false.
    {
        nc::core::ParallelFileSearch search;
        nc::core::ParallelFileSearch::Filter filter;
        filter.mask = "*dir";
        filter.search_files = false;
        filter.search_dirs = true;
        std::vector<std::string> names;
        REQUIRE(search.Go(root.string(), filter, [&](const auto &_h) { names.push_back(_h.name); }, nullptr));
        search.Wait();
        std::ranges::sort(names);
        CHECK(names == std::vector<std::string>{"link_dir", "real_dir"});
    }

    // 3. Match-all "*" mask (getattrlistbulk path) and empty mask agree and populate counters + looking_in.
    {
        for( const std::string &mask : {std::string{}, std::string("*")} ) {
            nc::core::ParallelFileSearch search;
            nc::core::ParallelFileSearch::Filter filter;
            filter.mask = mask;
            filter.search_files = true;
            filter.search_dirs = true;
            std::vector<std::string> names;
            std::vector<std::string> looked_in;
            REQUIRE(search.Go(
                root.string(),
                filter,
                [&](const auto &_h) { names.push_back(_h.name); },
                nullptr,
                [&](const std::string &_d) { looked_in.push_back(_d); }));
            search.Wait();
            std::ranges::sort(names);
            CHECK(names == std::vector<std::string>{"link_dir", "plain.txt", "real_dir"});
            CHECK(search.FilesSeen() == 2); // plain.txt + link_dir (symlink counted before dereference)
            CHECK(search.DirsSeen() == 1);  // real_dir
            CHECK(search.Matches() == 3);
            CHECK_FALSE(looked_in.empty());
        }
    }

    // 4. Broken symlinks match when no size filter is active and are skipped when a size filter is set.
    std::filesystem::create_symlink(root / "does_not_exist", root / "broken_link");
    {
        for( const std::string &mask : {std::string("broken*"), std::string("*")} ) {
            nc::core::ParallelFileSearch search;
            nc::core::ParallelFileSearch::Filter filter;
            filter.mask = mask;
            filter.search_files = true;
            filter.search_dirs = false;
            std::vector<std::string> names;
            REQUIRE(search.Go(root.string(), filter, [&](const auto &_h) { names.push_back(_h.name); }, nullptr));
            search.Wait();
            CHECK(std::ranges::find(names, "broken_link") != names.end());
        }
        for( const std::string &mask : {std::string("broken*"), std::string("*")} ) {
            nc::core::ParallelFileSearch search;
            nc::core::ParallelFileSearch::Filter filter;
            filter.mask = mask;
            filter.search_files = true;
            filter.search_dirs = false;
            filter.min_size = 0;
            std::vector<std::string> names;
            REQUIRE(search.Go(root.string(), filter, [&](const auto &_h) { names.push_back(_h.name); }, nullptr));
            search.Wait();
            CHECK(std::ranges::find(names, "broken_link") == names.end());
        }
    }

    std::filesystem::remove_all(root);
}
