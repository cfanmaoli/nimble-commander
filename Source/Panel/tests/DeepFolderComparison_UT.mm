// Copyright (C) 2026 The Das Commander contributors. Subject to GNU General Public License version 3.
#include "Tests.h"
#include <Panel/DeepFolderComparison.h>
#include <Base/algo.h>
#include <VFS/VFSListingInput.h>
#include <algorithm>
#include <atomic>
#include <fstream>
#include <map>
#include <sys/stat.h>
#include <sys/time.h>
#include <unistd.h>

using namespace nc::panel::deep_compare;
namespace fs = std::filesystem;

#define PREFIX "nc::panel::deep_compare "

namespace {

void Write(const fs::path &_path, std::string_view _contents, time_t _mtime)
{
    fs::create_directories(_path.parent_path());
    std::ofstream(_path, std::ios::binary) << _contents;
    const timeval times[2] = {{.tv_sec = _mtime, .tv_usec = 0}, {.tv_sec = _mtime, .tv_usec = 0}};
    REQUIRE(utimes(_path.c_str(), times) == 0);
}

std::map<std::string, Difference> Run(const fs::path &_left, const fs::path &_right, const Options &_options = {})
{
    auto &host = *TestEnv().vfs_native;
    const auto result = Compare(host, _left.native(), host, _right.native(), _options);
    REQUIRE(result);
    std::map<std::string, Difference> map;
    for( const auto &entry : *result )
        map.emplace(entry.path, entry.difference);
    return map;
}

constexpr time_t t0 = 1'700'000'000;

VFSListingPtr NamedListing(std::vector<std::string> _names)
{
    nc::vfs::ListingInput input;
    input.directories[0] = "/";
    input.hosts[0] = VFSHost::DummyHost();
    input.unix_modes.assign(_names.size(), S_IFREG | 0644);
    input.unix_types.assign(_names.size(), DT_REG);
    input.filenames = std::move(_names);
    return VFSListing::Build(std::move(input));
}

} // namespace

TEST_CASE(PREFIX "classifies the items of two trees")
{
    const TempTestDir dir;
    const auto left = dir.directory / "left";
    const auto right = dir.directory / "right";
    Write(left / "same.txt", "abc", t0);
    Write(right / "same.txt", "abc", t0);
    Write(left / "only-left.txt", "x", t0);
    Write(right / "only-right.txt", "x", t0);
    Write(left / "newer-left.txt", "x", t0 + 100);
    Write(right / "newer-left.txt", "x", t0);
    Write(left / "newer-right.txt", "x", t0);
    Write(right / "newer-right.txt", "x", t0 + 100);
    Write(left / "size.txt", "abc", t0);
    Write(right / "size.txt", "abcdef", t0);
    Write(left / "clash", "x", t0);
    fs::create_directories(right / "clash");
    Write(left / "sub" / "deep" / "a.txt", "a", t0 + 50);
    Write(right / "sub" / "deep" / "a.txt", "a", t0);
    Write(left / "left-folder" / "inner.txt", "i", t0);

    const auto result = Run(left, right);
    CHECK(result.at("same.txt") == Difference::Same);
    CHECK(result.at("only-left.txt") == Difference::LeftOnly);
    CHECK(result.at("only-right.txt") == Difference::RightOnly);
    CHECK(result.at("newer-left.txt") == Difference::LeftNewer);
    CHECK(result.at("newer-right.txt") == Difference::RightNewer);
    CHECK(result.at("size.txt") == Difference::SizeDiffers);
    CHECK(result.at("clash") == Difference::TypeDiffers);
    CHECK(result.at("sub/deep/a.txt") == Difference::LeftNewer);
    // A folder on one side only is one entry; its contents are not listed.
    CHECK(result.at("left-folder") == Difference::LeftOnly);
    CHECK(!result.contains("left-folder/inner.txt"));
    // Common folders are not reported unless asked to.
    CHECK(!result.contains("sub"));
    CHECK(Run(left, right, Options{.report_common_folders = true}).at("sub") == Difference::Same);
}

TEST_CASE(PREFIX "treats close modification times as equal")
{
    const TempTestDir dir;
    Write(dir.directory / "l" / "f", "x", t0 + 1);
    Write(dir.directory / "r" / "f", "x", t0);
    CHECK(Run(dir.directory / "l", dir.directory / "r").at("f") == Difference::Same);
    CHECK(Run(dir.directory / "l", dir.directory / "r", Options{.time_tolerance = 0}).at("f") == Difference::LeftNewer);
}

TEST_CASE(PREFIX "compares contents only when asked to")
{
    const TempTestDir dir;
    Write(dir.directory / "l" / "f", "abc", t0);
    Write(dir.directory / "r" / "f", "abd", t0);
    CHECK(Run(dir.directory / "l", dir.directory / "r").at("f") == Difference::Same);
    CHECK(Run(dir.directory / "l", dir.directory / "r", Options{.compare_contents = true}).at("f") ==
          Difference::ContentDiffers);

    // Equal contents larger than one read chunk.
    const std::string big(600uz * 1024, 'q');
    Write(dir.directory / "l" / "big", big, t0);
    Write(dir.directory / "r" / "big", big, t0);
    CHECK(Run(dir.directory / "l", dir.directory / "r", Options{.compare_contents = true}).at("big") ==
          Difference::Same);
}

TEST_CASE(PREFIX "compares symlinks by target and never follows them")
{
    const TempTestDir dir;
    const auto left = dir.directory / "l";
    const auto right = dir.directory / "r";
    Write(left / "target" / "f", "x", t0);
    Write(right / "file-vs-link", "x", t0);
    fs::create_directories(right);
    fs::create_directory_symlink(left / "target", left / "link");
    fs::create_directory_symlink(left / "target", right / "link");
    fs::create_symlink("one", left / "retargeted");
    fs::create_symlink("two", right / "retargeted");
    fs::create_symlink("nowhere", left / "dangling");
    fs::create_symlink("nowhere", right / "dangling");
    fs::create_symlink("x", left / "file-vs-link");

    // With content comparison on, symlinks (including dangling ones) must not be opened.
    const auto result = Run(left, right, Options{.compare_contents = true});
    CHECK(!result.contains("link/f"));
    CHECK(result.at("link") == Difference::Same);
    CHECK(result.at("retargeted") == Difference::LinkDiffers);
    CHECK(result.at("dangling") == Difference::Same);
    CHECK(result.at("file-vs-link") == Difference::TypeDiffers);
}

TEST_CASE(PREFIX "never opens special files")
{
    const TempTestDir dir;
    fs::create_directories(dir.directory / "l");
    fs::create_directories(dir.directory / "r");
    REQUIRE(mkfifo((dir.directory / "l" / "pipe").c_str(), 0600) == 0);
    REQUIRE(mkfifo((dir.directory / "r" / "pipe").c_str(), 0600) == 0);
    // Opening a FIFO for reading would block forever.
    CHECK(Run(dir.directory / "l", dir.directory / "r", Options{.compare_contents = true}).at("pipe") ==
          Difference::Same);
}

TEST_CASE(PREFIX "matches names regardless of case and Unicode normalization")
{
    const TempTestDir dir;
    Write(dir.directory / "l" / "Report.txt", "a", t0);
    Write(dir.directory / "r" / "report.txt", "a", t0 + 100);
    Write(dir.directory / "l" / "caf\u00e9.txt", "a", t0);  // composed é
    Write(dir.directory / "r" / "cafe\u0301.txt", "a", t0); // e + combining acute accent
    const auto insensitive = Run(dir.directory / "l", dir.directory / "r");
    CHECK(insensitive.at("Report.txt") == Difference::RightNewer);
    CHECK(!insensitive.contains("report.txt"));
    CHECK(insensitive.at("caf\u00e9.txt") == Difference::Same);

    const auto sensitive = Run(dir.directory / "l", dir.directory / "r", Options{.case_insensitive = false});
    CHECK(sensitive.at("Report.txt") == Difference::LeftOnly);
    CHECK(sensitive.at("report.txt") == Difference::RightOnly);
}

TEST_CASE(PREFIX "keeps each side's spelling of a folder matched regardless of case")
{
    const TempTestDir dir;
    Write(dir.directory / "l" / "Docs" / "a.txt", "a", t0);
    Write(dir.directory / "r" / "docs" / "b.txt", "b", t0);
    auto &host = *TestEnv().vfs_native;
    const auto result = Compare(host, (dir.directory / "l").native(), host, (dir.directory / "r").native(), Options{});
    REQUIRE(result);
    const auto find = [&](std::string_view _path) {
        const auto it = std::ranges::find_if(*result, [&](const Entry &_e) { return _e.path == _path; });
        REQUIRE(it != result->end());
        return *it;
    };
    const Entry left_only = find("Docs/a.txt");
    CHECK(left_only.difference == Difference::LeftOnly);
    CHECK(left_only.left->path == "Docs/a.txt");
    CHECK(left_only.other_side_dir == "docs"); // a copy goes into the right's existing "docs"
    const Entry right_only = find("docs/b.txt");
    CHECK(right_only.difference == Difference::RightOnly);
    CHECK(right_only.right->path == "docs/b.txt");
    CHECK(right_only.other_side_dir == "Docs");
}

TEST_CASE(PREFIX "reports an unreadable subfolder and goes on")
{
    if( geteuid() == 0 )
        SKIP("Permissions don't stop root from reading a folder");
    const TempTestDir dir;
    Write(dir.directory / "l" / "locked" / "f", "x", t0);
    Write(dir.directory / "r" / "locked" / "f", "x", t0);
    Write(dir.directory / "l" / "other.txt", "x", t0);
    const fs::path locked = dir.directory / "l" / "locked";
    fs::permissions(locked, fs::perms::none);
    const auto restore = at_scope_end([&] { fs::permissions(locked, fs::perms::owner_all); });
    auto &host = *TestEnv().vfs_native;
    for( const bool report_common_folders : {false, true} ) {
        const auto result = Compare(host,
                                    (dir.directory / "l").native(),
                                    host,
                                    (dir.directory / "r").native(),
                                    Options{.report_common_folders = report_common_folders});
        REQUIRE(result);
        // Exactly one entry for the folder, even when common folders are listed too.
        CHECK(std::ranges::count_if(*result, [](const Entry &_e) { return _e.path == "locked"; }) == 1);
        const auto it = std::ranges::find_if(*result, [](const Entry &_e) { return _e.path == "locked"; });
        REQUIRE(it != result->end());
        CHECK(it->difference == Difference::Unreadable);
        CHECK(std::ranges::any_of(
            *result, [](const Entry &_e) { return _e.path == "other.txt" && _e.difference == Difference::LeftOnly; }));
    }
}

TEST_CASE(PREFIX "finds a content difference past the first read chunk")
{
    const TempTestDir dir;
    std::string a(600uz * 1024, 'q');
    std::string b = a;
    b[300uz * 1024] = 'z';
    Write(dir.directory / "l" / "big", a, t0);
    Write(dir.directory / "r" / "big", b, t0);
    CHECK(Run(dir.directory / "l", dir.directory / "r", Options{.compare_contents = true}).at("big") ==
          Difference::ContentDiffers);
}

TEST_CASE(PREFIX "stops when cancelled and reports missing folders")
{
    const TempTestDir dir;
    Write(dir.directory / "l" / "a" / "f", "x", t0);
    Write(dir.directory / "r" / "a" / "f", "x", t0);
    auto &host = *TestEnv().vfs_native;
    const auto cancelled =
        Compare(host, (dir.directory / "l").native(), host, (dir.directory / "r").native(), Options{.cancel = [] {
                    return true;
                }});
    REQUIRE(!cancelled);
    CHECK(cancelled.error() == nc::Error{nc::Error::POSIX, ECANCELED});

    const auto missing =
        Compare(host, (dir.directory / "nope").native(), host, (dir.directory / "r").native(), Options{});
    CHECK(!missing);
}

TEST_CASE(PREFIX "asks for folder listings with a trailing slash")
{
    // Hosts such as FTP key their listing caches by folder paths that end with a slash.
    struct RecordingHost final : VFSHost {
        VFSHostPtr backing = TestEnv().vfs_native;
        std::vector<std::string> paths;
        RecordingHost() : VFSHost("/", nullptr, "recording") {}
        std::expected<VFSListingPtr, Error>
        FetchDirectoryListing(std::string_view _path, unsigned long _flags, const VFSCancelChecker &_cancel) override
        {
            paths.emplace_back(_path);
            return backing->FetchDirectoryListing(_path, _flags, _cancel);
        }
    };
    const TempTestDir dir;
    Write(dir.directory / "l" / "sub" / "deeper" / "f", "x", t0);
    Write(dir.directory / "r" / "sub" / "deeper" / "f", "x", t0);
    const auto left = std::make_shared<RecordingHost>();
    const auto right = std::make_shared<RecordingHost>();
    const std::string left_dir = (dir.directory / "l").native(); // deliberately without a trailing slash
    const std::string right_dir = (dir.directory / "r").native();
    REQUIRE(Compare(*left, left_dir, *right, right_dir, Options{}));
    REQUIRE(left->paths.size() == 3);
    for( const auto &host : {left, right} )
        for( const auto &path : host->paths )
            CHECK(path.ends_with('/'));
}

TEST_CASE(PREFIX "SideOf describes items as the comparison does")
{
    const TempTestDir dir;
    Write(dir.directory / "l" / "sub" / "f.txt", "abc", t0);
    Write(dir.directory / "r" / "sub" / "f.txt", "abcd", t0);
    fs::create_symlink("target", dir.directory / "l" / "sub" / "link");
    fs::create_symlink("other", dir.directory / "r" / "sub" / "link");
    auto &host = *TestEnv().vfs_native;
    const auto result = Compare(host, (dir.directory / "l").native(), host, (dir.directory / "r").native(), {});
    REQUIRE(result);
    const auto listing = host.FetchDirectoryListing((dir.directory / "l" / "sub").native() + "/", VFSFlags::F_NoDotDot);
    REQUIRE(listing);
    size_t checked = 0;
    for( unsigned i = 0, e = (*listing)->Count(); i != e; ++i ) {
        const Side side = SideOf(**listing, i, "sub");
        const auto it = std::ranges::find_if(*result, [&](const Entry &_e) { return _e.path == side.path; });
        REQUIRE(it != result->end());
        REQUIRE(it->left);
        CHECK(it->left->path == side.path);
        CHECK(it->left->kind == side.kind);
        CHECK(it->left->size == side.size);
        CHECK(it->left->mtime == side.mtime);
        CHECK(it->left->symlink_target == side.symlink_target);
        ++checked;
    }
    CHECK(checked == 2);
}

TEST_CASE(PREFIX "StillAsCompared notices changes made after the comparison")
{
    const TempTestDir dir;
    const fs::path src = dir.directory / "src";
    const fs::path dst = dir.directory / "dst";
    Write(src / "new.txt", "new", t0);
    Write(src / "Report.txt", "newer", t0 + 100);
    Write(dst / "Report.txt", "older", t0);
    fs::create_directories(src / "folder");
    auto &host = *TestEnv().vfs_native;
    const auto snapshot = [&](const fs::path &_dir, bool _case_insensitive = true) {
        auto listing = host.FetchDirectoryListing(_dir.native() + "/", VFSFlags::F_NoDotDot | VFSFlags::F_ForceRefresh);
        REQUIRE(listing);
        return FolderSnapshot(*listing, _case_insensitive);
    };
    const auto side = [&](const FolderSnapshot &_folder, std::string_view _name) {
        const auto matching = _folder.Matching(_name);
        REQUIRE(matching.size() == 1);
        return SideOf(_folder.Listing(), matching[0], {});
    };
    // What the comparison saw.
    const FolderSnapshot src_then = snapshot(src);
    const FolderSnapshot dst_then = snapshot(dst);
    const Side new_txt = side(src_then, "new.txt");
    const Side report_src = side(src_then, "Report.txt");
    const Side report_dst = side(dst_then, "Report.txt");
    const Side folder = side(src_then, "folder");

    // Nothing changed.
    CHECK(StillAsCompared(snapshot(src), new_txt, snapshot(dst), std::nullopt, "new.txt"));
    CHECK(StillAsCompared(snapshot(src), report_src, snapshot(dst), report_dst, "Report.txt"));
    // A folder's time doesn't matter.
    Write(src / "folder" / "inner.txt", "x", t0);
    CHECK(StillAsCompared(snapshot(src), folder, snapshot(dst), std::nullopt, "folder"));

    SECTION("an item appeared where a missing one would go, in another spelling")
    {
        Write(dst / "NEW.TXT", "x", t0);
        CHECK(!StillAsCompared(snapshot(src), new_txt, snapshot(dst), std::nullopt, "new.txt"));
    }
    SECTION("the source was truncated")
    {
        Write(src / "Report.txt", "", t0 + 100);
        CHECK(!StillAsCompared(snapshot(src), report_src, snapshot(dst), report_dst, "Report.txt"));
    }
    SECTION("the source is gone")
    {
        fs::remove(src / "new.txt");
        CHECK(!StillAsCompared(snapshot(src), new_txt, snapshot(dst), std::nullopt, "new.txt"));
    }
    SECTION("the destination was updated")
    {
        Write(dst / "Report.txt", "older", t0 + 200);
        CHECK(!StillAsCompared(snapshot(src), report_src, snapshot(dst), report_dst, "Report.txt"));
    }
    SECTION("the destination was renamed to another spelling")
    {
        fs::rename(dst / "Report.txt", dst / "report.txt");
        CHECK(!StillAsCompared(snapshot(src), report_src, snapshot(dst), report_dst, "Report.txt"));
    }
}

TEST_CASE(PREFIX "matching keys")
{
    CHECK(MatchingKey("caf\u00e9", false) == MatchingKey("cafe\u0301", false)); // composed and decomposed
    CHECK(MatchingKey("Report.txt", true) == MatchingKey("report.txt", true));
    CHECK(MatchingKey("Report.txt", false) != MatchingKey("report.txt", false));
    CHECK(MatchingKey("CAFE\u0301", true) == MatchingKey("caf\u00e9", true));
    CHECK(MatchingKey("\xff\xfe", true) == "\xff\xfe"); // not UTF-8: byte by byte
}

TEST_CASE(PREFIX "a new source-side namesake invalidates the copy")
{
    const FolderSnapshot original(NamedListing({"Report.txt"}), true);
    const auto source = SideOf(original.Listing(), 0, {});
    const FolderSnapshot destination(NamedListing({}), true);
    CHECK(StillAsCompared(original, source, destination, std::nullopt, "Report.txt") == 0);

    const auto changed = NamedListing({"Report.txt", "report.txt"});
    CHECK_FALSE(StillAsCompared(FolderSnapshot(changed, true), source, destination, std::nullopt, "Report.txt"));
    CHECK(StillAsCompared(FolderSnapshot(changed, false), source, destination, std::nullopt, "Report.txt") == 0);
}

TEST_CASE(PREFIX "names that fold to the same key are reported separately")
{
    struct Host final : VFSHost {
        explicit Host(std::vector<std::string> _names)
            : VFSHost("", nullptr, "compare-test"), listing(NamedListing(std::move(_names)))
        {
        }
        std::expected<VFSListingPtr, nc::Error> FetchDirectoryListing(std::string_view /*_path*/,
                                                                      unsigned long /*_flags*/,
                                                                      const VFSCancelChecker & /*_cancel*/) override
        {
            return listing;
        }
        VFSListingPtr listing;
    };
    Host left({"report.txt", "Report.txt", "a.txt"});
    Host right({"REPORT.TXT", "z.txt"});
    const auto result = Compare(left, "/", right, "/", Options{.case_insensitive = true});
    REQUIRE(result);
    REQUIRE(result->size() == 5);
    CHECK((*result)[0].path == "a.txt");
    CHECK((*result)[1].path == "Report.txt");
    CHECK((*result)[2].path == "report.txt");
    CHECK((*result)[3].path == "REPORT.TXT");
    CHECK((*result)[4].path == "z.txt");
    for( size_t i = 1; i < 4; ++i )
        CHECK((*result)[i].difference == Difference::NameClash);
}

TEST_CASE(PREFIX "refuses to copy through a substituted ancestor directory")
{
    const TempTestDir dir;
    const auto root = dir.directory / "root";
    const auto outside = dir.directory / "outside";
    const auto nested = root / "sub" / "nested";
    fs::create_directories(nested);
    fs::create_directories(outside / "nested");
    auto &host = *TestEnv().vfs_native;
    const auto identity = IdentifyCopyRoot(host, root.native(), {});
    REQUIRE(identity);
    CHECK(CopyDirectoryIsSafe(host, root.native() + "/", identity, nested.native() + "/", {}));
    fs::rename(root / "sub", root / "old");
    fs::create_directory_symlink(outside, root / "sub");
    REQUIRE(fs::is_directory(nested));
    CHECK_FALSE(CopyDirectoryIsSafe(host, root.native() + "/", identity, nested.native() + "/", {}));
}

TEST_CASE(PREFIX "detects a changed selected root and allows an unchanged selected symlink")
{
    const TempTestDir dir;
    const auto root = dir.directory / "root";
    const auto outside = dir.directory / "outside";
    const auto moved = dir.directory / "old";
    fs::create_directories(root);
    fs::create_directories(outside);
    auto &host = *TestEnv().vfs_native;
    const auto path = root.native() + "/";
    const auto original = IdentifyCopyRoot(host, path, {});
    REQUIRE(original);
    fs::rename(root, moved);
    fs::create_directory_symlink(outside, root);
    CHECK_FALSE(CopyDirectoryIsSafe(host, path, original, path, {}));

    const auto selected_link = IdentifyCopyRoot(host, path, {});
    REQUIRE(selected_link);
    CHECK(CopyDirectoryIsSafe(host, path, selected_link, path, {}));
    fs::remove(root);
    fs::create_directory_symlink(moved, root);
    CHECK_FALSE(CopyDirectoryIsSafe(host, path, selected_link, path, {}));
}

TEST_CASE(PREFIX "Hosts with StatsViaParentListing can use a readable root with an inaccessible parent")
{
    struct Host final : VFSHost {
        explicit Host(uint64_t _features) : VFSHost("", nullptr, "test_host") { AddFeatures(_features); }
        std::expected<VFSStat, nc::Error>
        Stat(std::string_view /*_path*/, unsigned long /*_flags*/, const VFSCancelChecker & /*_cancel*/) override
        {
            return std::unexpected(nc::Error{nc::Error::POSIX, EACCES});
        }
        std::expected<VFSListingPtr, nc::Error> FetchDirectoryListing(std::string_view /*_path*/,
                                                                      unsigned long /*_flags*/,
                                                                      const VFSCancelChecker & /*_cancel*/) override
        {
            return NamedListing({"file"});
        }
    };
    const std::string root = "/shared/project/";
    {
        Host host(nc::vfs::HostFeatures::StatsViaParentListing);
        REQUIRE(host.FetchDirectoryListing(root, VFSFlags::F_ForceRefresh, {}));
        const auto identity = IdentifyCopyRoot(host, root, {});
        REQUIRE(identity);
        CHECK(CopyDirectoryIsSafe(host, root, identity, root, {}));
    }
    {
        Host regular_host(0);
        CHECK_FALSE(IdentifyCopyRoot(regular_host, root, {}).has_value());
    }
}

TEST_CASE(PREFIX "copy and sync rules")
{
    CHECK(CopiesToRight(Difference::LeftOnly));
    CHECK(CopiesToRight(Difference::LeftNewer));
    CHECK(CopiesToRight(Difference::SizeDiffers));
    CHECK(CopiesToRight(Difference::ContentDiffers));
    CHECK(CopiesToRight(Difference::LinkDiffers));
    CHECK_FALSE(CopiesToRight(Difference::RightNewer));
    CHECK_FALSE(CopiesToRight(Difference::TypeDiffers));
    CHECK_FALSE(CopiesToRight(Difference::NameClash));
    CHECK_FALSE(CopiesToRight(Difference::Unreadable));
    CHECK_FALSE(CopiesToRight(Difference::Same));
    CHECK(CopiesToLeft(Difference::RightOnly));
    CHECK(CopiesToLeft(Difference::ContentDiffers));
    CHECK_FALSE(CopiesToLeft(Difference::LeftNewer));
    CHECK(SyncBothWays(Difference::LeftNewer) == SyncDirection::ToRight);
    CHECK(SyncBothWays(Difference::RightOnly) == SyncDirection::ToLeft);
    CHECK(SyncBothWays(Difference::SizeDiffers) == SyncDirection::None);
    CHECK(SyncBothWays(Difference::TypeDiffers) == SyncDirection::None);
    CHECK(PolicyForCopy(Difference::LeftOnly) == ExistingItemPolicy::Skip);
    CHECK(PolicyForCopy(Difference::RightNewer) == ExistingItemPolicy::ReplaceIfOlder);
    CHECK(PolicyForCopy(Difference::ContentDiffers) == ExistingItemPolicy::Ask);
}

TEST_CASE(PREFIX "FilterSpec parses TC include and exclude masks")
{
    const auto all = FilterSpec::Parse("*.*");
    CHECK(all.IsUnrestricted());
    CHECK(all.MatchesFile("Makefile"));
    CHECK(all.MatchesFile(".DS_Store"));
    CHECK_FALSE(all.IsDirectoryExcluded("node_modules"));

    const auto media = FilterSpec::Parse("*.jpg; *.png | .DS_Store; build/; thumb_*");
    CHECK_FALSE(media.IsUnrestricted());
    CHECK(media.MatchesFile("photo.JPG"));
    CHECK(media.MatchesFile("icon.png"));
    CHECK_FALSE(media.MatchesFile("notes.txt"));
    CHECK_FALSE(media.MatchesFile("thumb_01.jpg"));
    CHECK_FALSE(media.MatchesFile(".DS_Store"));
    // Trailing slash excludes directories only, not files with the same name.
    CHECK(media.IsDirectoryExcluded("build"));
    CHECK(media.IsDirectoryExcluded(".DS_Store"));
    CHECK_FALSE(media.IsDirectoryExcluded("photos"));

    const auto dir_only = FilterSpec::Parse("* | build/");
    CHECK(dir_only.MatchesFile("build"));
    CHECK(dir_only.IsDirectoryExcluded("build"));
}

TEST_CASE(PREFIX
          "compare_contents treats identical bytes as Same even when dates differ, and ignore_date ignores mtime")
{
    const TempTestDir dir;
    const auto left = dir.directory / "l";
    const auto right = dir.directory / "r";
    Write(left / "same-bytes-diff-date.txt", "hello", t0 + 500);
    Write(right / "same-bytes-diff-date.txt", "hello", t0);
    Write(left / "diff-bytes-diff-date.txt", "hello", t0 + 500);
    Write(right / "diff-bytes-diff-date.txt", "world", t0);
    Write(left / "diff-size-diff-date.txt", "hi", t0 + 500);
    Write(right / "diff-size-diff-date.txt", "hello", t0);

    // Content comparison on, date respected: equal bytes => Same, different bytes => LeftNewer.
    const auto by_content = Run(left, right, Options{.compare_contents = true, .ignore_date = false});
    CHECK(by_content.at("same-bytes-diff-date.txt") == Difference::Same);
    CHECK(by_content.at("diff-bytes-diff-date.txt") == Difference::LeftNewer);
    CHECK(by_content.at("diff-size-diff-date.txt") == Difference::LeftNewer);

    // Content comparison on, date ignored: different bytes => ContentDiffers, different size => SizeDiffers.
    const auto by_content_no_date = Run(left, right, Options{.compare_contents = true, .ignore_date = true});
    CHECK(by_content_no_date.at("same-bytes-diff-date.txt") == Difference::Same);
    CHECK(by_content_no_date.at("diff-bytes-diff-date.txt") == Difference::ContentDiffers);
    CHECK(by_content_no_date.at("diff-size-diff-date.txt") == Difference::SizeDiffers);

    // No content comparison, date ignored: equal size => Same regardless of bytes/mtime.
    const auto no_date = Run(left, right, Options{.compare_contents = false, .ignore_date = true});
    CHECK(no_date.at("same-bytes-diff-date.txt") == Difference::Same);
    CHECK(no_date.at("diff-bytes-diff-date.txt") == Difference::Same);
    CHECK(no_date.at("diff-size-diff-date.txt") == Difference::SizeDiffers);
}

TEST_CASE(PREFIX "expands single-side folders, prunes excluded dirs, respects subdirs, empty dirs, and selection")
{
    const TempTestDir dir;
    const auto left = dir.directory / "l";
    const auto right = dir.directory / "r";
    Write(left / "top.txt", "a", t0);
    Write(right / "top.txt", "a", t0);
    Write(left / "only_left" / "a.jpg", "1", t0);
    Write(left / "only_left" / ".DS_Store", "x", t0);
    Write(left / "only_left" / "node_modules" / "pkg.js", "y", t0);
    fs::create_directories(left / "empty_left");
    fs::create_directories(left / "filtered_not_empty");
    Write(left / "filtered_not_empty" / "readme.txt", "z", t0);
    Write(right / "only_right" / "b.jpg", "2", t0);
    Write(left / "common" / "nested.jpg", "3", t0);
    fs::create_directories(right / "common");

    // Expanded single-side folders with exclude mask and empty dirs enabled.
    const auto expanded = Run(left,
                              right,
                              Options{.include_subfolders = true,
                                      .expand_single_side_folders = true,
                                      .include_empty_dirs = true,
                                      .filter_mask = "*.jpg | .DS_Store; node_modules/"});
    CHECK(expanded.at("only_left/a.jpg") == Difference::LeftOnly);
    CHECK_FALSE(expanded.contains("only_left/.DS_Store"));
    CHECK_FALSE(expanded.contains("only_left/node_modules/pkg.js"));
    CHECK(expanded.at("empty_left") == Difference::LeftOnly);
    // filtered_not_empty contains readme.txt on disk, so it must NOT be misclassified as an empty folder.
    CHECK_FALSE(expanded.contains("filtered_not_empty"));
    CHECK(expanded.at("only_right/b.jpg") == Difference::RightOnly);
    CHECK(expanded.at("common/nested.jpg") == Difference::LeftOnly);

    // Top-level only (include_subfolders = false): does not descend into common/ or only_left/.
    const auto flat =
        Run(left,
            right,
            Options{.include_subfolders = false, .expand_single_side_folders = true, .include_empty_dirs = true});
    CHECK(flat.at("top.txt") == Difference::Same);
    CHECK(flat.at("empty_left") == Difference::LeftOnly);
    CHECK_FALSE(flat.contains("common/nested.jpg"));
    CHECK_FALSE(flat.contains("only_left/a.jpg"));

    // Only selected root names.
    const auto selected = Run(
        left,
        right,
        Options{.include_subfolders = true, .expand_single_side_folders = true, .only_selected_names = {"only_left"}});
    CHECK(selected.at("only_left/a.jpg") == Difference::LeftOnly);
    CHECK_FALSE(selected.contains("top.txt"));
    CHECK_FALSE(selected.contains("only_right/b.jpg"));
}

TEST_CASE(PREFIX "Folder Sync actions, filtering, grouping, stats, and safety checks")
{
    const Entry e_left_only{.path = "a.txt",
                            .difference = Difference::LeftOnly,
                            .left = Side{.path = "a.txt", .kind = Kind::RegularFile, .size = 100, .mtime = t0}};
    const Entry e_right_only{.path = "b.txt",
                             .difference = Difference::RightOnly,
                             .right = Side{.path = "b.txt", .kind = Kind::RegularFile, .size = 200, .mtime = t0}};
    const Entry e_right_newer{.path = "sub/c.txt",
                              .difference = Difference::RightNewer,
                              .left = Side{.path = "sub/c.txt", .kind = Kind::RegularFile, .size = 50, .mtime = t0},
                              .right =
                                  Side{.path = "sub/c.txt", .kind = Kind::RegularFile, .size = 60, .mtime = t0 + 10}};
    const Entry e_same{.path = "sub/d.txt",
                       .difference = Difference::Same,
                       .left = Side{.path = "sub/d.txt", .kind = Kind::RegularFile, .size = 10, .mtime = t0},
                       .right = Side{.path = "sub/d.txt", .kind = Kind::RegularFile, .size = 10, .mtime = t0}};
    const Entry e_diff{.path = "sub/e.txt",
                       .difference = Difference::SizeDiffers,
                       .left = Side{.path = "sub/e.txt", .kind = Kind::RegularFile, .size = 10, .mtime = t0},
                       .right = Side{.path = "sub/e.txt", .kind = Kind::RegularFile, .size = 20, .mtime = t0}};

    // Symmetric defaults.
    CHECK(DefaultSyncAction(e_left_only, false, true, true) == SyncAction::CopyToRight);
    CHECK(DefaultSyncAction(e_right_only, false, true, true) == SyncAction::CopyToLeft);
    CHECK(DefaultSyncAction(e_right_newer, false, true, true) == SyncAction::CopyToLeft);
    CHECK(DefaultSyncAction(e_same, false, true, true) == SyncAction::None);
    CHECK(DefaultSyncAction(e_diff, false, true, true) == SyncAction::None);
    // Read-only right forbids CopyToRight and DeleteRight.
    CHECK(DefaultSyncAction(e_left_only, false, true, false) == SyncAction::None);
    CHECK_FALSE(IsActionAllowed(e_right_only, SyncAction::DeleteRight, true, false));

    // Asymmetric strict mirror defaults.
    CHECK(DefaultSyncAction(e_left_only, true, true, true) == SyncAction::CopyToRight);
    CHECK(DefaultSyncAction(e_right_only, true, true, true) == SyncAction::DeleteRight);
    CHECK(DefaultSyncAction(e_right_newer, true, true, true) == SyncAction::CopyToRight);
    CHECK(DefaultSyncAction(e_diff, true, true, true) == SyncAction::CopyToRight);
    CHECK(DefaultSyncAction(e_same, true, true, true) == SyncAction::None);

    // NextSyncAction cycling.
    CHECK(NextSyncAction(e_left_only, SyncAction::CopyToRight, false, true, true) == SyncAction::None);
    CHECK(NextSyncAction(e_left_only, SyncAction::None, false, true, true) == SyncAction::CopyToRight);
    CHECK(NextSyncAction(e_right_only, SyncAction::DeleteRight, true, true, true) == SyncAction::None);

    // DisplayFilter & grouping & stats.
    const std::vector<Entry> entries = {e_left_only, e_right_only, e_right_newer, e_same, e_diff};
    const std::vector<SyncAction> actions = {SyncAction::CopyToRight,
                                             SyncAction::DeleteRight,
                                             SyncAction::CopyToRight,
                                             SyncAction::None,
                                             SyncAction::CopyToRight};

    DisplayFilter only_singles;
    only_singles.show_duplicates = false;
    CHECK(MatchesDisplayFilter(e_left_only, SyncAction::CopyToRight, only_singles));
    CHECK(MatchesDisplayFilter(e_right_only, SyncAction::DeleteRight, only_singles));
    CHECK_FALSE(MatchesDisplayFilter(e_right_newer, SyncAction::CopyToRight, only_singles));

    const auto rows = BuildDisplayRows(entries, actions, DisplayFilter{}, DisplaySortColumn::LeftName, true);
    // Root has 2 rows (no group header), then "sub" group header + 3 rows = 6 display rows.
    REQUIRE(rows.size() == 6);
    CHECK_FALSE(rows[0].is_group_header);
    CHECK_FALSE(rows[1].is_group_header);
    CHECK(rows[2].is_group_header);
    CHECK(rows[2].group_dir == "sub");

    const std::vector<size_t> visible = {0, 1, 2, 3, 4};
    const SyncStats stats = ComputeSyncStats(entries, actions, visible);
    CHECK(stats.total_items == 5);
    CHECK(stats.same_count == 1);
    CHECK(stats.left_only_count == 1);
    CHECK(stats.right_only_count == 1);
    CHECK(stats.different_count == 2);
    CHECK(stats.copy_to_right_files == 3);
    CHECK(stats.copy_to_right_bytes == 160);
    CHECK(stats.delete_right_files == 1);
    CHECK(stats.delete_right_bytes == 200);
}

TEST_CASE(PREFIX "StillAsComparedForDelete and TargetPathIsSafeForCreation guard against mutations")
{
    const TempTestDir dir;
    auto &host = *TestEnv().vfs_native;
    const fs::path root = dir.directory / "root";
    const fs::path outside = dir.directory / "outside";
    Write(root / "file.txt", "abc", t0);
    fs::create_directories(root / "real");
    fs::create_directories(outside);
    fs::create_directory_symlink(outside, root / "escape");

    const auto listing =
        host.FetchDirectoryListing(root.native() + "/", VFSFlags::F_NoDotDot | VFSFlags::F_ForceRefresh);
    REQUIRE(listing);
    const FolderSnapshot snap(*listing, true);
    const Side expected{.path = "file.txt", .kind = Kind::RegularFile, .size = 3, .mtime = t0};
    CHECK(StillAsComparedForDelete(snap, expected).has_value());

    const Side modified{.path = "file.txt", .kind = Kind::RegularFile, .size = 4, .mtime = t0};
    CHECK_FALSE(StillAsComparedForDelete(snap, modified).has_value());

    const std::string root_str = root.native() + "/";
    const auto identity = IdentifyCopyRoot(host, root_str, {});
    REQUIRE(identity);
    CHECK(TargetPathIsSafeForCreation(host, root_str, identity, root_str + "real/new/nested/", {}));
    CHECK_FALSE(TargetPathIsSafeForCreation(host, root_str, identity, root_str + "escape/new/", {}));
    CHECK_FALSE(TargetPathIsSafeForCreation(host, root_str, identity, root_str + "file.txt/new/", {}));
}

TEST_CASE(PREFIX "MatchingKey ASCII fast path and BuildDisplayRows sorting parity")
{
    CHECK(MatchingKey("AbC_123.TXT", true) == "abc_123.txt");
    CHECK(MatchingKey("AbC_123.TXT", false) == "AbC_123.TXT");

    std::vector<Entry> entries;
    std::vector<SyncAction> actions;
    for( const std::string name : {"sub/Zebra.txt", "sub/alpha.txt", "sub/Beta.txt", "Root.txt"} ) {
        Entry e;
        e.path = name;
        e.difference = Difference::LeftOnly;
        e.left = Side{.path = name, .kind = Kind::RegularFile, .size = 10, .mtime = t0};
        entries.push_back(std::move(e));
        actions.push_back(SyncAction::CopyToRight);
    }
    const DisplayFilter all_on;
    const auto rows = BuildDisplayRows(entries, actions, all_on, DisplaySortColumn::LeftName, true);
    REQUIRE(rows.size() == 5);
    CHECK_FALSE(rows[0].is_group_header);
    CHECK(entries[rows[0].entry_index].path == "Root.txt");
    CHECK(rows[1].is_group_header);
    CHECK(rows[1].group_dir == "sub");
    CHECK(entries[rows[2].entry_index].path == "sub/alpha.txt");
    CHECK(entries[rows[3].entry_index].path == "sub/Beta.txt");
    CHECK(entries[rows[4].entry_index].path == "sub/Zebra.txt");
}

TEST_CASE(PREFIX "content comparison handles hardlinks, empty files, and adaptive 64KiB/2MiB/4MiB boundaries")
{
    const TempTestDir dir;
    const auto left = dir.directory / "l";
    const auto right = dir.directory / "r";
    fs::create_directories(left);
    fs::create_directories(right);

    // 1. Empty regular files
    Write(left / "empty.bin", "", t0);
    Write(right / "empty.bin", "", t0);

    // 2. Hardlinked same-inode pair (must short-circuit as Same)
    Write(left / "hardlink.bin", "same-inode-content", t0);
    fs::create_hard_link(left / "hardlink.bin", right / "hardlink.bin");

    // 3. Large file (>= 4 MiB, exercises F_NOCACHE + overlapped 2 MiB reads): identical
    const std::string five_mb(5uz * 1024 * 1024 + 123, 'A');
    Write(left / "large_same.bin", five_mb, t0);
    Write(right / "large_same.bin", five_mb, t0);

    // 4. Large file differing within first 64 KiB probe
    std::string early_diff = five_mb;
    early_diff[42] = 'Z';
    Write(left / "large_early_diff.bin", five_mb, t0);
    Write(right / "large_early_diff.bin", early_diff, t0);

    // 5. Large file differing past 2 MiB (in second large overlapped chunk)
    std::string late_diff = five_mb;
    late_diff[3uz * 1024 * 1024 + 7] = 'Q';
    Write(left / "large_late_diff.bin", five_mb, t0);
    Write(right / "large_late_diff.bin", late_diff, t0);

    const auto result = Run(left, right, Options{.compare_contents = true});
    CHECK(result.at("empty.bin") == Difference::Same);
    CHECK(result.at("hardlink.bin") == Difference::Same);
    CHECK(result.at("large_same.bin") == Difference::Same);
    CHECK(result.at("large_early_diff.bin") == Difference::ContentDiffers);
    CHECK(result.at("large_late_diff.bin") == Difference::ContentDiffers);
}

TEST_CASE(PREFIX "parallel native Compare matches sequential VFS fallback deterministically")
{
    // Wrap NativeHost as a non-native VFSHost to force the sequential FetchDirectoryListing + VFSFile path as oracle.
    struct SequentialWrapperHost final : VFSHost {
        VFSHostPtr backing = TestEnv().vfs_native;
        SequentialWrapperHost() : VFSHost("/", nullptr, "seq-wrapper") {}
        std::expected<VFSListingPtr, Error>
        FetchDirectoryListing(std::string_view _path, unsigned long _flags, const VFSCancelChecker &_cancel) override
        {
            return backing->FetchDirectoryListing(_path, _flags, _cancel);
        }
        std::expected<std::shared_ptr<VFSFile>, Error> CreateFile(std::string_view _path,
                                                                  const VFSCancelChecker &_cancel) override
        {
            return backing->CreateFile(_path, _cancel);
        }
    };

    const TempTestDir dir;
    const auto left = dir.directory / "l";
    const auto right = dir.directory / "r";
    for( int b = 0; b < 12; ++b ) {
        const std::string sub = "branch_" + std::to_string(b);
        Write(left / sub / "same.dat", std::string(100uz * 1024, static_cast<char>('a' + b)), t0);
        Write(right / sub / "same.dat", std::string(100uz * 1024, static_cast<char>('a' + b)), t0);

        std::string diff_r(100uz * 1024, static_cast<char>('a' + b));
        diff_r[80uz * 1024] = '!';
        Write(left / sub / "diff.dat", std::string(100uz * 1024, static_cast<char>('a' + b)), t0);
        Write(right / sub / "diff.dat", diff_r, t0);

        Write(left / sub / "only_l.txt", "L", t0);
        Write(right / sub / "only_r.txt", "R", t0);
        fs::create_symlink("target_" + std::to_string(b), left / sub / "sym");
        fs::create_symlink(b % 2 == 0 ? ("target_" + std::to_string(b)) : "other", right / sub / "sym");
    }
    Write(left / "single_left_tree" / "nested" / "x.txt", "x", t0);
    fs::create_directories(right / "single_right_empty");

    const Options opts{.compare_contents = true,
                       .include_subfolders = true,
                       .expand_single_side_folders = true,
                       .include_empty_dirs = true,
                       .report_common_folders = true};

    auto &native_host = *TestEnv().vfs_native;
    const auto parallel_res = Compare(native_host, left.native(), native_host, right.native(), opts);
    REQUIRE(parallel_res);

    const auto seq_left = std::make_shared<SequentialWrapperHost>();
    const auto seq_right = std::make_shared<SequentialWrapperHost>();
    const auto sequential_res = Compare(*seq_left, left.native(), *seq_right, right.native(), opts);
    REQUIRE(sequential_res);

    REQUIRE(parallel_res->size() == sequential_res->size());
    for( size_t i = 0; i < parallel_res->size(); ++i ) {
        const Entry &p = (*parallel_res)[i];
        const Entry &s = (*sequential_res)[i];
        CHECK(p.path == s.path);
        CHECK(p.difference == s.difference);
        CHECK(p.other_side_dir == s.other_side_dir);
        CHECK(p.left.has_value() == s.left.has_value());
        CHECK(p.right.has_value() == s.right.has_value());
        if( p.left && s.left ) {
            CHECK(p.left->path == s.left->path);
            CHECK(p.left->kind == s.left->kind);
            CHECK(p.left->size == s.left->size);
            CHECK(p.left->mtime == s.left->mtime);
            CHECK(p.left->symlink_target == s.left->symlink_target);
        }
        if( p.right && s.right ) {
            CHECK(p.right->path == s.right->path);
            CHECK(p.right->kind == s.right->kind);
            CHECK(p.right->size == s.right->size);
            CHECK(p.right->mtime == s.right->mtime);
            CHECK(p.right->symlink_target == s.right->symlink_target);
        }
    }
}

TEST_CASE(PREFIX "parallel Compare stops cleanly when cancelled mid-walk")
{
    const TempTestDir dir;
    const auto left = dir.directory / "l";
    const auto right = dir.directory / "r";
    for( int i = 0; i < 20; ++i ) {
        const std::string sub = "d_" + std::to_string(i);
        Write(left / sub / "f.bin", std::string(128uz * 1024, 'x'), t0);
        Write(right / sub / "f.bin", std::string(128uz * 1024, 'x'), t0);
    }

    std::atomic_int progress_calls{0};
    auto &host = *TestEnv().vfs_native;
    const Options opts{
        .compare_contents = true,
        .cancel = [&] { return progress_calls.load(std::memory_order_acquire) >= 3; },
        .progress = [&](const std::string &) { progress_calls.fetch_add(1, std::memory_order_release); },
    };
    const auto res = Compare(host, left.native(), host, right.native(), opts);
    REQUIRE(!res);
    CHECK(res.error() == nc::Error{nc::Error::POSIX, ECANCELED});
}

TEST_CASE(PREFIX "NativeHost subclass uses VFS fallback and root symlink works without following child symlinks")
{
    const TempTestDir dir;
    const auto real_left = dir.directory / "real_left";
    const auto real_right = dir.directory / "real_right";
    const auto outside = dir.directory / "outside";
    Write(real_left / "file.txt", "hello", t0);
    Write(real_right / "file.txt", "hello", t0);
    Write(outside / "secret.txt", "secret", t0);
    fs::create_symlink(outside, real_left / "child_link");
    fs::create_symlink(outside, real_right / "child_link");

    // Root directory symlink must be followed cleanly (_is_root == true), while child symlinks
    // inside the tree stay Kind::Symlink and are never traversed.
    const auto link_left = dir.directory / "link_left";
    const auto link_right = dir.directory / "link_right";
    fs::create_symlink(real_left, link_left);
    fs::create_symlink(real_right, link_right);

    const auto root_link_res = Run(link_left, link_right, Options{.compare_contents = true});
    CHECK(root_link_res.at("file.txt") == Difference::Same);
    CHECK(root_link_res.at("child_link") == Difference::Same);
    CHECK_FALSE(root_link_res.contains("child_link/secret.txt"));

    // A NativeHost subclass (IsNativeFS() == true, typeid != NativeHost) must NOT bypass into
    // raw POSIX fast paths; its FetchDirectoryListing() and CreateFile() overrides must be invoked.
    struct SpyNativeHost final : nc::vfs::NativeHost {
        using NativeHost::NativeHost;
        std::atomic_int list_calls{0};
        std::atomic_int file_calls{0};
        std::expected<VFSListingPtr, nc::Error>
        FetchDirectoryListing(std::string_view _path, unsigned long _flags, const VFSCancelChecker &_cancel) override
        {
            list_calls.fetch_add(1, std::memory_order_relaxed);
            return NativeHost::FetchDirectoryListing(_path, _flags, _cancel);
        }
        std::expected<std::shared_ptr<VFSFile>, nc::Error> CreateFile(std::string_view _path,
                                                                      const VFSCancelChecker &_cancel) override
        {
            file_calls.fetch_add(1, std::memory_order_relaxed);
            return NativeHost::CreateFile(_path, _cancel);
        }
    };

    const auto spy = std::make_shared<SpyNativeHost>(*TestEnv().native_fs_man, *TestEnv().fsevents_file_update);
    REQUIRE(spy->IsNativeFS());
    const auto spy_res =
        Compare(*spy, real_left.native(), *spy, real_right.native(), Options{.compare_contents = true});
    REQUIRE(spy_res);
    CHECK(spy->list_calls.load(std::memory_order_relaxed) >= 2);
    CHECK(spy->file_calls.load(std::memory_order_relaxed) >= 2);
}

#undef PREFIX
