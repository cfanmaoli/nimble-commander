// Copyright (C) 2026 Nimble Commander-Fork contributors. Subject to GNU General Public License version 3.
#include "Tests.h"
#include <NimbleCommander/States/FilePanels/Helpers/FolderBriefInfo.h>
#include <Utility/FSEventsFileUpdateImpl.h>
#include <Utility/NativeFSManagerImpl.h>
#include <VFS/Native.h>
#include <VFS/VFSListingInput.h>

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

    const auto contents = CollectFolderDirectContents(*Env().host, tmp.path.native(), 15);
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

    const auto contents = CollectFolderDirectContents(*Env().host, tmp.path.native(), 3);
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
    const auto cancelled = CollectFolderDirectContents(*Env().host, tmp.path.native(), 15, [] { return true; });
    CHECK_FALSE(cancelled.unreadable);
    CHECK(cancelled.total_items == 0);
    CHECK(cancelled.preview_items.empty());
}
