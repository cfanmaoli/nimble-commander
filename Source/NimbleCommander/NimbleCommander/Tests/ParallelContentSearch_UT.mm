// Copyright (C) 2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "Tests.h"
#include <NimbleCommander/Core/ParallelContentSearch.h>
#include <VFS/SearchForFiles.h>
#include <VFS/Native.h>
#include <Utility/FSEventsFileUpdateImpl.h>
#include <Utility/NativeFSManagerImpl.h>

#include <algorithm>
#include <chrono>
#include <cstdio>
#include <fmt/core.h>
#include <filesystem>
#include <fstream>
#include <memory>
#include <string>
#include <vector>

#define PREFIX "ParallelContentSearch "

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

std::filesystem::path MakeTree()
{
    const auto root = std::filesystem::temp_directory_path() / ("nc_content_" + std::to_string(::getpid()));
    std::filesystem::remove_all(root);
    std::filesystem::create_directories(root / "sub");
    std::ofstream(root / "a.txt") << "the needle is here";
    std::ofstream(root / "b.txt") << "nothing to see";
    std::ofstream(root / "sub" / "c.txt") << "another NEEDLE";
    std::ofstream(root / "sub" / "d.bin") << "xxxxxxxx";
    return root;
}

std::vector<std::pair<std::string, uint64_t>>
RunCpp(const std::string &_root, const std::string &_text, const bool _case_sensitive)
{
    std::vector<std::pair<std::string, uint64_t>> found;
    nc::vfs::SearchForFiles search;
    nc::vfs::SearchForFiles::FilterContent filter;
    filter.text = _text;
    filter.encoding = nc::utility::Encoding::ENCODING_UTF8;
    filter.case_sensitive = _case_sensitive;
    search.SetFilterContent(filter);
    const bool started = search.Go(
        _root,
        Env().host,
        nc::vfs::SearchForFiles::Options::SearchForFiles | nc::vfs::SearchForFiles::Options::GoIntoSubDirs,
        [&](std::string_view _filename, const char *_in_path, nc::vfs::Host &, CFRange _range) {
            std::string dir = _in_path;
            if( !dir.empty() && dir.back() != '/' )
                dir += '/';
            found.emplace_back(dir + std::string(_filename),
                               _range.location >= 0 ? static_cast<uint64_t>(_range.location) : 0);
        },
        nullptr);
    REQUIRE(started);
    search.Wait();
    std::ranges::sort(found);
    return found;
}

std::vector<std::pair<std::string, uint64_t>>
RunParallel(const std::string &_root, const std::string &_text, const bool _case_sensitive)
{
    std::vector<std::pair<std::string, uint64_t>> found;
    nc::core::ParallelContentSearch search;
    nc::core::ParallelContentSearch::Filter filter;
    filter.text = _text;
    filter.case_sensitive = _case_sensitive;
    bool finished = false;
    const bool started = search.Go(
        _root,
        filter,
        [&](const nc::core::ParallelContentSearch::Hit &_hit) {
            found.emplace_back(_hit.dir_path + _hit.name, _hit.offset);
        },
        [&] { finished = true; });
    REQUIRE(started);
    search.Wait();
    REQUIRE(finished);
    std::ranges::sort(found);
    return found;
}

} // namespace

TEST_CASE(PREFIX "finds the same files as the C++ content search")
{
    const auto root = MakeTree();
    const std::string root_str = root.string();

    for( const bool case_sensitive : {false, true} ) {
        const auto cpp = RunCpp(root_str, "needle", case_sensitive);
        const auto par = RunParallel(root_str, "needle", case_sensitive);
        if( cpp != par ) {
            for( const auto &e : cpp )
                fmt::println(stderr, "  cpp: {} @ {}", e.first, e.second);
            for( const auto &e : par )
                fmt::println(stderr, "  par: {} @ {}", e.first, e.second);
        }
        CHECK(cpp == par);
    }

    std::filesystem::remove_all(root);
}

TEST_CASE(PREFIX "honours the maximum file size")
{
    const auto root = MakeTree();
    nc::core::ParallelContentSearch search;
    nc::core::ParallelContentSearch::Filter filter;
    filter.text = "needle";
    filter.max_file_size = 8; // "the needle is here" is longer than that
    std::vector<std::string> found;
    REQUIRE(search.Go(root.string(), filter, [&](const auto &_hit) { found.emplace_back(_hit.name); }, nullptr));
    search.Wait();
    CHECK(found.empty());
    CHECK(search.FilesSkipped() >= 1);
    std::filesystem::remove_all(root);
}

TEST_CASE(PREFIX "benchmark against the C++ content search")
{
    const auto root = std::filesystem::temp_directory_path() / ("nc_content_bench_" + std::to_string(::getpid()));
    std::filesystem::remove_all(root);
    std::filesystem::create_directories(root);
    std::string payload(4096, 'x');
    for( int i = 0; i != 2000; ++i ) {
        if( i % 10 == 0 )
            payload.replace(2000, 6, "needle");
        std::ofstream(root / ("f" + std::to_string(i) + ".txt")) << payload;
        payload = std::string(4096, 'x');
    }
    const std::string root_str = root.string();

    const auto time = [](auto &&_fn) {
        const auto begin = std::chrono::steady_clock::now();
        const size_t n = _fn();
        const auto us =
            std::chrono::duration_cast<std::chrono::microseconds>(std::chrono::steady_clock::now() - begin).count();
        return std::pair<size_t, long long>{n, us};
    };

    const auto [cpp_n, cpp_us] = time([&] { return RunCpp(root_str, "needle", false).size(); });
    const auto [rust_n, rust_us] = time([&] { return RunParallel(root_str, "needle", false).size(); });
    CHECK(cpp_n == rust_n);
    CHECK(cpp_n == 200);
    fmt::println(stderr,
                 "[perf] parallel_content cpp={}us rust={}us ratio={:.2f}",
                 cpp_us,
                 rust_us,
                 rust_us ? static_cast<double>(cpp_us) / static_cast<double>(rust_us) : 0.0);

    std::filesystem::remove_all(root);
}

TEST_CASE(PREFIX "finds matches straddling 256 KiB sliding-window boundaries and filters filenames before reading")
{
    const auto root = std::filesystem::temp_directory_path() / ("nc_content_window_" + std::to_string(::getpid()));
    std::filesystem::remove_all(root);
    std::filesystem::create_directories(root);

    // Place a whole-word match straddling byte 262144 (256 KiB)
    constexpr size_t window_edge = size_t{256} * 1024;
    std::string big((window_edge * 2) + 128, ' ');
    const std::string phrase = "BOUNDARY_TOKEN_42";
    const size_t expected_offset = window_edge - 7;
    big.replace(expected_offset, phrase.size(), phrase);
    std::ofstream(root / "match.log", std::ios::binary) << big;
    std::ofstream(root / "ignored.bin", std::ios::binary) << phrase;

    nc::core::ParallelContentSearch search;
    nc::core::ParallelContentSearch::Filter filter;
    filter.text = phrase;
    filter.filename_mask = "*.log";
    filter.case_sensitive = true;
    filter.whole_phrase = true;

    std::vector<nc::core::ParallelContentSearch::Hit> hits;
    REQUIRE(search.Go(root.string(), filter, [&](const auto &_hit) { hits.push_back(_hit); }, nullptr));
    search.Wait();

    REQUIRE(hits.size() == 1);
    CHECK(hits[0].name == "match.log");
    CHECK(hits[0].offset == expected_offset);
    CHECK(hits[0].has_stat);
    // ignored.bin must NOT have been opened or scanned at all!
    CHECK(search.FilesScanned() == 1);

    std::filesystem::remove_all(root);
}

TEST_CASE(PREFIX "invalid RegEx filename mask yields zero matches and case-insensitive memchr matches mixed case")
{
    const auto root = std::filesystem::temp_directory_path() / ("nc_content_ci_regex_" + std::to_string(::getpid()));
    std::filesystem::remove_all(root);
    std::filesystem::create_directories(root);
    std::ofstream(root / "sample.txt", std::ios::binary) << "prefix MiXeD_CaSe_ToKeN suffix";

    // Invalid RegEx filename mask must return zero matches
    {
        nc::core::ParallelContentSearch search;
        nc::core::ParallelContentSearch::Filter filter;
        filter.text = "mixed_case_token";
        filter.filename_mask = "[invalid";
        filter.filename_mask_type = nc::utility::FileMask::Type::RegEx;
        filter.case_sensitive = false;
        std::vector<std::string> hits;
        REQUIRE(search.Go(root.string(), filter, [&](const auto &_h) { hits.push_back(_h.name); }, nullptr));
        search.Wait();
        CHECK(hits.empty());
    }

    // Valid mask + case-insensitive SIMD memchr scan finds mixed-case token
    {
        nc::core::ParallelContentSearch search;
        nc::core::ParallelContentSearch::Filter filter;
        filter.text = "mixed_case_token";
        filter.filename_mask = "*.txt";
        filter.case_sensitive = false;
        std::vector<nc::core::ParallelContentSearch::Hit> hits;
        REQUIRE(search.Go(root.string(), filter, [&](const auto &_h) { hits.push_back(_h); }, nullptr));
        search.Wait();
        REQUIRE(hits.size() == 1);
        CHECK(hits[0].offset == 7);
    }

    // Worst-case dual-case memchr input (256 KiB of 'a' searching for "aZ") must stay linear-time.
    {
        std::string repeated(size_t{256} * 1024, 'a');
        repeated.append("aZ");
        std::ofstream(root / "repeated.dat", std::ios::binary) << repeated;

        nc::core::ParallelContentSearch search;
        nc::core::ParallelContentSearch::Filter filter;
        filter.text = "az";
        filter.filename_mask = "repeated.dat";
        filter.case_sensitive = false;
        std::vector<nc::core::ParallelContentSearch::Hit> hits;
        const auto t0 = std::chrono::steady_clock::now();
        REQUIRE(search.Go(root.string(), filter, [&](const auto &_h) { hits.push_back(_h); }, nullptr));
        search.Wait();
        const auto elapsed_ms =
            std::chrono::duration_cast<std::chrono::milliseconds>(std::chrono::steady_clock::now() - t0).count();
        REQUIRE(hits.size() == 1);
        CHECK(hits[0].offset == size_t{256} * 1024);
        CHECK(elapsed_ms < 2000);
    }

    std::filesystem::remove_all(root);
}

TEST_CASE(PREFIX "supports regex, Unicode, gitignore, binary skipping, not_containing, and snippets")
{
    const auto root = std::filesystem::temp_directory_path() / ("nc_content_rg_feat_" + std::to_string(::getpid()));
    std::filesystem::remove_all(root);
    std::filesystem::create_directories(root / "sub");

    std::ofstream(root / ".gitignore") << "ignored.log\n";
    std::ofstream(root / "ignored.log") << "alpha_123\n";
    std::ofstream(root / "code.cpp") << "first line\n  auto alpha_99 = 1;\n  auto alpha_42 = 2;\n";
    std::ofstream(root / "unicode.txt") << reinterpret_cast<const char *>(u8"你好 世界 ПРИВЕТ мир\n");
    std::ofstream(root / "plain.txt") << "no matching tokens here\n";
    {
        std::ofstream bin(root / "binary.dat", std::ios::binary);
        const char bytes[] = {'a', 'b', '\0', 'a', 'l', 'p', 'h', 'a', '_', '7', '7'};
        bin.write(bytes, sizeof(bytes));
    }

    // ValidateRegex catches invalid syntax and accepts valid syntax
    CHECK(nc::core::ParallelContentSearch::ValidateRegex("alpha_[0-9]+", true, false) == std::nullopt);
    CHECK(nc::core::ParallelContentSearch::ValidateRegex("[unclosed", true, false).has_value());

    // Regex + respect_gitignore + skip_binary + rich snippet metadata
    {
        nc::core::ParallelContentSearch search;
        nc::core::ParallelContentSearch::Filter filter;
        filter.text = "alpha_[0-9]+";
        filter.is_regex = true;
        filter.case_sensitive = true;
        filter.respect_gitignore = true;
        filter.skip_binary = true;

        std::vector<nc::core::ParallelContentSearch::Hit> hits;
        REQUIRE(search.Go(root.string(), filter, [&](const auto &_h) { hits.push_back(_h); }, nullptr));
        search.Wait();

        REQUIRE(hits.size() == 1);
        CHECK(hits[0].name == "code.cpp");
        CHECK(hits[0].line_number == 2);
        CHECK(hits[0].match_count == 2);
        CHECK(!hits[0].match_count_capped);
        CHECK(hits[0].snippet == "auto alpha_99 = 1;");
        CHECK(hits[0].snippet.substr(hits[0].snippet_match_offset, hits[0].snippet_match_len) == "alpha_99");
    }

    // Respect gitignore OFF + skip_binary OFF finds ignored.log, code.cpp, and binary.dat
    {
        nc::core::ParallelContentSearch search;
        nc::core::ParallelContentSearch::Filter filter;
        filter.text = "alpha_[0-9]+";
        filter.is_regex = true;
        filter.case_sensitive = true;
        filter.respect_gitignore = false;
        filter.skip_binary = false;

        std::vector<std::string> names;
        REQUIRE(search.Go(root.string(), filter, [&](const auto &_h) { names.push_back(_h.name); }, nullptr));
        search.Wait();
        std::ranges::sort(names);
        CHECK(names == std::vector<std::string>{"binary.dat", "code.cpp", "ignored.log"});
    }

    // Unicode case-insensitive search (Cyrillic + CJK)
    {
        nc::core::ParallelContentSearch search;
        nc::core::ParallelContentSearch::Filter filter;
        filter.text = reinterpret_cast<const char *>(u8"привет");
        filter.case_sensitive = false;
        filter.whole_phrase = true;
        std::vector<nc::core::ParallelContentSearch::Hit> hits;
        REQUIRE(search.Go(root.string(), filter, [&](const auto &_h) { hits.push_back(_h); }, nullptr));
        search.Wait();
        REQUIRE(hits.size() == 1);
        CHECK(hits[0].name == "unicode.txt");
    }

    // not_containing skips binary files and returns only non-matching text files
    {
        nc::core::ParallelContentSearch search;
        nc::core::ParallelContentSearch::Filter filter;
        filter.text = "alpha_";
        filter.not_containing = true;
        filter.respect_gitignore = true;
        filter.skip_binary = true;
        filter.filename_mask = "*.txt";
        std::vector<std::string> names;
        REQUIRE(search.Go(root.string(), filter, [&](const auto &_h) { names.push_back(_h.name); }, nullptr));
        search.Wait();
        std::ranges::sort(names);
        CHECK(names == std::vector<std::string>{"plain.txt", "unicode.txt"});
    }

    // Match-all "*" filename mask bypasses per-file FFI filter and invokes looking_in callback
    {
        nc::core::ParallelContentSearch search;
        nc::core::ParallelContentSearch::Filter filter;
        filter.text = "alpha_99";
        filter.filename_mask = "*";
        filter.respect_gitignore = true;
        filter.skip_binary = true;
        std::vector<std::string> names;
        std::vector<std::string> dirs;
        REQUIRE(search.Go(
            root.string(),
            filter,
            [&](const auto &_h) { names.push_back(_h.name); },
            nullptr,
            [&](const std::string &_d) { dirs.push_back(_d); }));
        search.Wait();
        CHECK(names == std::vector<std::string>{"code.cpp"});
        CHECK_FALSE(dirs.empty());
    }

    std::filesystem::remove_all(root);
}
