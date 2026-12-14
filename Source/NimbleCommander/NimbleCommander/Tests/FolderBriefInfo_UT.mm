// Copyright (C) 2026 Nimble Commander-Fork contributors. Subject to GNU General Public License version 3.
#include "Tests.h"
#include <NimbleCommander/States/FilePanels/Helpers/FolderBriefInfo.h>
#include <NimbleCommander/States/FilePanels/Views/QuickLookVFSBridge.h>
#include <Utility/FSEventsFileUpdateImpl.h>
#include <Utility/NativeFSManagerImpl.h>
#include <Utility/TemporaryFileStorageImpl.h>
#include <VFS/Native.h>
#include <VFS/VFSListingInput.h>

#include <atomic>
#include <filesystem>
#include <fstream>
#include <memory>
#include <string>
#include <sys/stat.h>
#include <unistd.h>

#define PREFIX "FolderBriefInfo "

using namespace nc::panel;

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

struct ScopedTempDir {
    std::filesystem::path path;

    explicit ScopedTempDir(const char *_tag)
        : path(std::filesystem::temp_directory_path() /
               (std::string{"nc_folder_brief_info_"} + _tag + "_" + std::to_string(::getpid())))
    {
        std::filesystem::remove_all(path);
        std::filesystem::create_directories(path);
    }

    ~ScopedTempDir()
    {
        std::error_code ec;
        std::filesystem::remove_all(path, ec);
    }

    ScopedTempDir(const ScopedTempDir &) = delete;
    ScopedTempDir &operator=(const ScopedTempDir &) = delete;
};

} // namespace

TEST_CASE(PREFIX "ShouldShowFolderBriefInfo")
{
    const ScopedTempDir tmp{"should_show"};
    std::filesystem::create_directories(tmp.path / "RegularDir");
    std::ofstream(tmp.path / "regular.txt") << "abc";

    const auto listing = Env().host->FetchDirectoryListing(tmp.path.native(), 0, {});
    REQUIRE(listing.has_value());

    bool saw_dotdot = false;
    bool saw_dir = false;
    bool saw_file = false;
    for( unsigned i = 0; i < (*listing)->Count(); ++i ) {
        const auto item = (*listing)->Item(i);
        if( item.IsDotDot() ) {
            saw_dotdot = true;
            CHECK_FALSE(ShouldShowFolderBriefInfo(item, false));
            CHECK_FALSE(ShouldShowFolderBriefInfo(item, true));
        }
        else if( item.Filename() == "RegularDir" ) {
            saw_dir = true;
            CHECK(ShouldShowFolderBriefInfo(item, false));
            CHECK_FALSE(ShouldShowFolderBriefInfo(item, true));
        }
        else if( item.Filename() == "regular.txt" ) {
            saw_file = true;
            CHECK_FALSE(ShouldShowFolderBriefInfo(item, false));
            CHECK_FALSE(ShouldShowFolderBriefInfo(item, true));
        }
    }
    CHECK(saw_dotdot);
    CHECK(saw_dir);
    CHECK(saw_file);

    const VFSListingItem empty_item;
    CHECK_FALSE(ShouldShowFolderBriefInfo(empty_item, false));
}

TEST_CASE(PREFIX "FormatPosixPermissions")
{
    CHECK(FormatPosixPermissions(S_IFDIR | 0755) == "drwxr-xr-x (0755)");
    CHECK(FormatPosixPermissions(S_IFLNK | 0777) == "lrwxrwxrwx (0777)");
    CHECK(FormatPosixPermissions(S_IFDIR | S_ISUID | 0755) == "drwsr-xr-x (4755)");
    CHECK(FormatPosixPermissions(S_IFDIR | S_ISGID | 0750) == "drwxr-s--- (2750)");
    CHECK(FormatPosixPermissions(S_IFDIR | S_ISVTX | 0777) == "drwxrwxrwt (1777)");
    CHECK(FormatPosixPermissions(S_IFDIR | 0700) == "drwx------ (0700)");
    CHECK(FormatPosixPermissions(S_IFDIR | S_ISUID | 0644) == "drwSr--r-- (4644)");
    CHECK(FormatPosixPermissions(S_IFDIR | S_ISVTX | 0666) == "drw-rw-rwT (1666)");
}

TEST_CASE(PREFIX "CollectFolderDirectContents empty directory")
{
    const ScopedTempDir tmp{"empty"};
    const auto contents = CollectFolderDirectContents(*Env().host, tmp.path.native());
    CHECK_FALSE(contents.unreadable);
    CHECK_FALSE(contents.truncated);
    CHECK(contents.total_items == 0);
    CHECK(contents.folder_count == 0);
    CHECK(contents.file_count == 0);
    CHECK(contents.symlink_count == 0);
    CHECK(contents.preview_items.empty());
}

TEST_CASE(PREFIX "CollectFolderDirectContents sorting, counts, and symlinks")
{
    const ScopedTempDir tmp{"mixed"};
    std::filesystem::create_directories(tmp.path / "beta");
    std::filesystem::create_directories(tmp.path / "Alpha");
    // Nested file inside Alpha must not be counted in direct contents
    std::ofstream(tmp.path / "Alpha" / "nested.txt") << "nested";

    std::ofstream(tmp.path / "B.txt") << "12345";
    std::ofstream(tmp.path / "a.txt") << "12";
    std::filesystem::create_symlink(tmp.path / "a.txt", tmp.path / "link_to_file");
    std::filesystem::create_symlink(tmp.path / "beta", tmp.path / "link_to_dir");

    const auto contents = CollectFolderDirectContents(*Env().host, tmp.path.native(), true, 15);
    CHECK_FALSE(contents.unreadable);
    CHECK_FALSE(contents.truncated);
    CHECK(contents.total_items == 6);
    CHECK(contents.folder_count == 3); // Alpha, beta, link_to_dir
    CHECK(contents.file_count == 3);   // a.txt, B.txt, link_to_file
    CHECK(contents.symlink_count == 2);
    REQUIRE(contents.preview_items.size() == 6);

    // Folders first, case-insensitive, then files case-insensitive
    CHECK(contents.preview_items[0].name == "Alpha");
    CHECK(contents.preview_items[0].is_dir);
    CHECK_FALSE(contents.preview_items[0].is_symlink);

    CHECK(contents.preview_items[1].name == "beta");
    CHECK(contents.preview_items[1].is_dir);

    CHECK(contents.preview_items[2].name == "link_to_dir");
    CHECK(contents.preview_items[2].is_dir);
    CHECK(contents.preview_items[2].is_symlink);

    CHECK(contents.preview_items[3].name == "a.txt");
    CHECK_FALSE(contents.preview_items[3].is_dir);
    CHECK(contents.preview_items[3].size == 2);

    CHECK(contents.preview_items[4].name == "B.txt");
    CHECK_FALSE(contents.preview_items[4].is_dir);
    CHECK(contents.preview_items[4].size == 5);

    CHECK(contents.preview_items[5].name == "link_to_file");
    CHECK_FALSE(contents.preview_items[5].is_dir);
    CHECK(contents.preview_items[5].is_symlink);
}

TEST_CASE(PREFIX "CollectFolderDirectContents truncation")
{
    const ScopedTempDir tmp{"trunc"};
    std::filesystem::create_directories(tmp.path / "z_dir");
    std::filesystem::create_directories(tmp.path / "a_dir");
    std::ofstream(tmp.path / "c.txt") << "c";
    std::ofstream(tmp.path / "b.txt") << "b";
    std::ofstream(tmp.path / "a.txt") << "a";

    const auto contents = CollectFolderDirectContents(*Env().host, tmp.path.native(), true, 3);
    CHECK_FALSE(contents.unreadable);
    CHECK(contents.truncated);
    CHECK(contents.total_items == 5);
    CHECK(contents.folder_count == 2);
    CHECK(contents.file_count == 3);
    REQUIRE(contents.preview_items.size() == 3);
    CHECK(contents.preview_items[0].name == "a_dir");
    CHECK(contents.preview_items[1].name == "z_dir");
    CHECK(contents.preview_items[2].name == "a.txt");
}

TEST_CASE(PREFIX "CollectFolderDirectContents nonexistent and cancelled")
{
    const ScopedTempDir tmp{"err"};
    const auto missing = CollectFolderDirectContents(*Env().host, (tmp.path / "does_not_exist").native());
    CHECK(missing.unreadable);
    CHECK(missing.total_items == 0);
    CHECK(missing.preview_items.empty());

    std::ofstream(tmp.path / "file.txt") << "x";
    const auto cancelled = CollectFolderDirectContents(*Env().host, tmp.path.native(), true, 15, [] { return true; });
    CHECK_FALSE(cancelled.unreadable);
    CHECK(cancelled.total_items == 0);
    CHECK(cancelled.preview_items.empty());
}

TEST_CASE(PREFIX "IsSystemMetadataEntry")
{
    CHECK(IsSystemMetadataEntry("$RECYCLE.BIN"));
    CHECK(IsSystemMetadataEntry("$recycle.bin"));
    CHECK(IsSystemMetadataEntry("$Recycle.Bin"));
    CHECK(IsSystemMetadataEntry("System Volume Information"));
    CHECK(IsSystemMetadataEntry("system volume information"));
    CHECK(IsSystemMetadataEntry("Thumbs.db"));
    CHECK(IsSystemMetadataEntry("desktop.ini"));
    CHECK(IsSystemMetadataEntry("$MFT"));

    CHECK_FALSE(IsSystemMetadataEntry("recycle.bin"));
    CHECK_FALSE(IsSystemMetadataEntry("Documents"));
    CHECK_FALSE(IsSystemMetadataEntry(".git"));
    CHECK_FALSE(IsSystemMetadataEntry("notes.txt"));
}

TEST_CASE(PREFIX "CollectFolderDirectContents respects show_hidden and excludes system metadata")
{
    const ScopedTempDir tmp{"hidden_and_sys"};
    std::filesystem::create_directories(tmp.path / "VisibleDir");
    std::filesystem::create_directories(tmp.path / ".hidden_dir");
    std::filesystem::create_directories(tmp.path / "$RECYCLE.BIN");
    std::filesystem::create_directories(tmp.path / "System Volume Information");
    std::ofstream(tmp.path / "visible.txt") << "ok";
    std::ofstream(tmp.path / ".hidden_file") << "secret";
    std::ofstream(tmp.path / "Thumbs.db") << "thumb";
    std::ofstream(tmp.path / "desktop.ini") << "ini";

    const auto flagged = tmp.path / "uf_hidden.txt";
    std::ofstream(flagged) << "flag";
    const bool chflags_ok = (::chflags(flagged.c_str(), UF_HIDDEN) == 0);

    const auto without_hidden = CollectFolderDirectContents(*Env().host, tmp.path.native(), false, 15);
    CHECK_FALSE(without_hidden.unreadable);
    CHECK(without_hidden.total_items == (chflags_ok ? 2 : 3));
    CHECK(without_hidden.folder_count == 1);
    CHECK(without_hidden.file_count == (chflags_ok ? 1 : 2));
    REQUIRE(without_hidden.preview_items.size() == without_hidden.total_items);
    CHECK(without_hidden.preview_items[0].name == "VisibleDir");
    if( chflags_ok ) {
        CHECK(without_hidden.preview_items[1].name == "visible.txt");
    }

    const auto with_hidden = CollectFolderDirectContents(*Env().host, tmp.path.native(), true, 15);
    CHECK_FALSE(with_hidden.unreadable);
    // System metadata ($RECYCLE.BIN, System Volume Information, Thumbs.db, desktop.ini) are still excluded
    CHECK(with_hidden.total_items == 5);
    CHECK(with_hidden.folder_count == 2); // .hidden_dir, VisibleDir
    CHECK(with_hidden.file_count == 3);   // .hidden_file, uf_hidden.txt, visible.txt
    REQUIRE(with_hidden.preview_items.size() == 5);
    CHECK(with_hidden.preview_items[0].name == ".hidden_dir");
    CHECK(with_hidden.preview_items[1].name == "VisibleDir");
    CHECK(with_hidden.preview_items[2].name == ".hidden_file");
    CHECK(with_hidden.preview_items[3].name == "uf_hidden.txt");
    CHECK(with_hidden.preview_items[4].name == "visible.txt");
}

TEST_CASE(PREFIX "NativeHost CalculateDirectorySize returns ECANCELED when cancelled mid-traversal")
{
    const ScopedTempDir tmp{"cancel_size"};
    for( int i = 0; i < 8; ++i ) {
        const auto dir = tmp.path / ("sub_" + std::to_string(i));
        std::filesystem::create_directories(dir);
        std::ofstream(dir / "payload.bin") << std::string(1024, 'x');
    }

    // Uncancelled calculation returns the full byte total.
    const auto full = Env().host->CalculateDirectorySize(tmp.path.native(), {});
    REQUIRE(full.has_value());
    CHECK(*full == 8 * 1024);

    // Cancelling after the first few checker polls must return ECANCELED rather than a partial size.
    std::atomic_int checks{0};
    const auto cancelled =
        Env().host->CalculateDirectorySize(tmp.path.native(), [&] { return checks.fetch_add(1) >= 2; });
    REQUIRE_FALSE(cancelled.has_value());
    CHECK(cancelled.error() == nc::Error{nc::Error::POSIX, ECANCELED});
}

TEST_CASE(PREFIX "QuickLookVFSBridge caches unchanged items, evicts LRU within budget, and purges on demand")
{
    const ScopedTempDir src_dir{"ql_bridge_src"};
    const ScopedTempDir tmp_root{"ql_bridge_tmp"};

    const auto f1 = src_dir.path / "one.txt";
    const auto f2 = src_dir.path / "two.txt";
    const auto f3 = src_dir.path / "three.txt";
    const auto f_big = src_dir.path / "too_big.bin";
    std::ofstream(f1) << std::string(100, 'a');
    std::ofstream(f2) << std::string(100, 'b');
    std::ofstream(f3) << std::string(100, 'c');
    std::ofstream(f_big) << std::string(512, 'z');

    nc::utility::TemporaryFileStorageImpl temp_storage{tmp_root.path.native(), "ql_"};
    // Max single item 256 B, max cached bytes 250 B, max cached items 2
    QuickLookVFSBridge bridge{temp_storage, 256, 250, 2};

    // Oversized file is rejected without caching
    CHECK(bridge.FetchItem(f_big.native(), *Env().host) == nil);
    CHECK(bridge.CachedItemsCount() == 0);

    // First fetch extracts to temp storage and caches
    NSURL *const url1_first = bridge.FetchItem(f1.native(), *Env().host);
    REQUIRE(url1_first != nil);
    const std::filesystem::path cached_p1{url1_first.fileSystemRepresentation};
    CHECK(std::filesystem::exists(cached_p1));
    CHECK(bridge.CachedItemsCount() == 1);

    // Second fetch of unchanged f1 hits session cache and returns the exact same temp file path
    NSURL *const url1_second = bridge.FetchItem(f1.native(), *Env().host);
    REQUIRE(url1_second != nil);
    CHECK(std::filesystem::path{url1_second.fileSystemRepresentation} == cached_p1);
    CHECK(bridge.CachedItemsCount() == 1);

    // Fetch f2 -> fits in 250 B / 2-item budget alongside f1
    NSURL *const url2 = bridge.FetchItem(f2.native(), *Env().host);
    REQUIRE(url2 != nil);
    const std::filesystem::path cached_p2{url2.fileSystemRepresentation};
    CHECK(std::filesystem::exists(cached_p2));
    CHECK(bridge.CachedItemsCount() == 2);

    // Touch f1 again so f2 becomes LRU, then fetch f3 -> f2 must be evicted and removed from disk!
    REQUIRE(bridge.FetchItem(f1.native(), *Env().host) != nil);
    NSURL *const url3 = bridge.FetchItem(f3.native(), *Env().host);
    REQUIRE(url3 != nil);
    const std::filesystem::path cached_p3{url3.fileSystemRepresentation};
    CHECK(bridge.CachedItemsCount() == 2);
    CHECK(std::filesystem::exists(cached_p1));
    CHECK_FALSE(std::filesystem::exists(cached_p2));
    CHECK(std::filesystem::exists(cached_p3));

    // Mutating f1's size invalidates the old cached copy and extracts fresh content
    std::ofstream(f1, std::ios::trunc) << std::string(120, 'x');
    NSURL *const url1_updated = bridge.FetchItem(f1.native(), *Env().host);
    REQUIRE(url1_updated != nil);
    CHECK(std::filesystem::file_size(url1_updated.fileSystemRepresentation) == 120);

    // Pinning an active preview path must protect it from LRU eviction until unpinned.
    NSURL *const pinned_url1 = bridge.FetchItem(f1.native(), *Env().host);
    REQUIRE(pinned_url1 != nil);
    const std::filesystem::path pinned_p1{pinned_url1.fileSystemRepresentation};
    bridge.PinPath(pinned_p1);

    // Fetch f2 and f3 to exceed the 2-item / 250 B budget while f1 is pinned.
    NSURL *const url2_pin = bridge.FetchItem(f2.native(), *Env().host);
    REQUIRE(url2_pin != nil);
    NSURL *const url3_pin = bridge.FetchItem(f3.native(), *Env().host);
    REQUIRE(url3_pin != nil);
    CHECK(std::filesystem::exists(pinned_p1));

    // Mutate f1 while pinned -> replacement defers unlinking old pinned_p1 until UnpinPath.
    std::ofstream(f1, std::ios::trunc) << std::string(130, 'y');
    NSURL *const url1_mut = bridge.FetchItem(f1.native(), *Env().host);
    REQUIRE(url1_mut != nil);
    CHECK(std::filesystem::exists(pinned_p1));
    bridge.UnpinPath(pinned_p1);
    CHECK_FALSE(std::filesystem::exists(pinned_p1));

    // Purge deletes all remaining cached temp files immediately
    bridge.Purge();
    CHECK(bridge.CachedItemsCount() == 0);
    CHECK(bridge.CachedBytes() == 0);
    CHECK_FALSE(std::filesystem::exists(cached_p3));
    CHECK_FALSE(std::filesystem::exists(url1_updated.fileSystemRepresentation));
    CHECK_FALSE(std::filesystem::exists(url1_mut.fileSystemRepresentation));
}
