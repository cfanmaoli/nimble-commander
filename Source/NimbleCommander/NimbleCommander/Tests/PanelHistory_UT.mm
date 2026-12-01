// Copyright (C) 2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "Tests.h"
#include <NimbleCommander/Core/VFSInstanceManagerImpl.h>
#include <NimbleCommander/States/FilePanels/PanelHistory.h>
#include <Utility/FSEventsFileUpdateImpl.h>
#include <Utility/NativeFSManagerImpl.h>
#include <VFS/Native.h>
#include <filesystem>
#include <string>

#define PREFIX "nc::panel::History "

using namespace nc::panel;

namespace {

struct HistoryFixture {
    TempTestDir tmp;
    nc::utility::FSEventsFileUpdateImpl fsevents;
    nc::utility::NativeFSManagerImpl fs_man;
    std::shared_ptr<nc::vfs::NativeHost> host = std::make_shared<nc::vfs::NativeHost>(fs_man, fsevents);
    History history;

    static nc::core::VFSInstanceManagerImpl &VFSMgr()
    {
        [[clang::no_destroy]] static nc::core::VFSInstanceManagerImpl mgr;
        return mgr;
    }

    HistoryFixture() { history.SetVFSInstanceManager(VFSMgr()); }

    VFSListingPtr Fetch(const std::string &_subdir)
    {
        const std::filesystem::path dir = std::filesystem::path{tmp.directory} / _subdir;
        std::filesystem::create_directories(dir);
        const std::expected<VFSListingPtr, nc::Error> listing = host->FetchDirectoryListing(dir.native(), 0);
        REQUIRE(listing);
        return *listing;
    }

    std::string ExpectedPath(const std::string &_subdir) const
    {
        return (std::filesystem::path{tmp.directory} / _subdir).native() + "/";
    }
};

std::string DirectoryOf(const History::Path *_path)
{
    REQUIRE(_path != nullptr);
    const auto *uniform = std::get_if<ListingPromise::UniformListing>(&_path->Description());
    REQUIRE(uniform != nullptr);
    return uniform->directory;
}

} // namespace

TEST_CASE(PREFIX "initial state is empty and recording")
{
    HistoryFixture f;
    CHECK(f.history.Empty());
    CHECK(f.history.Length() == 0);
    CHECK(f.history.IsRecording());
    CHECK_FALSE(f.history.CanMoveBack());
    CHECK_FALSE(f.history.CanMoveForth());
    CHECK(f.history.CurrentPlaying() == nullptr);
    CHECK(f.history.MostRecent() == nullptr);
    CHECK(f.history.All().empty());
    CHECK(f.history.LastNativeDirectoryVisited().empty());
    CHECK_THROWS(f.history.MoveBack());
    CHECK_THROWS(f.history.MoveForth());
}

TEST_CASE(PREFIX "Put records listings, skips consecutive duplicates, and tracks last native dir")
{
    HistoryFixture f;
    const VFSListingPtr a = f.Fetch("a");
    const VFSListingPtr b = f.Fetch("b");

    f.history.Put(*a);
    CHECK_FALSE(f.history.Empty());
    CHECK(f.history.Length() == 1);
    CHECK_FALSE(f.history.CanMoveBack());
    CHECK(f.history.LastNativeDirectoryVisited() == f.ExpectedPath("a"));

    // Duplicate consecutive Put should not append a second entry.
    f.history.Put(*a);
    CHECK(f.history.Length() == 1);

    f.history.Put(*b);
    CHECK(f.history.Length() == 2);
    CHECK(f.history.CanMoveBack());
    CHECK_FALSE(f.history.CanMoveForth());
    CHECK(DirectoryOf(f.history.MostRecent()) == f.ExpectedPath("b"));
    CHECK(f.history.LastNativeDirectoryVisited() == f.ExpectedPath("b"));
}

TEST_CASE(PREFIX "MoveBack, MoveForth, and RewindAt navigate through history")
{
    HistoryFixture f;
    f.history.Put(*f.Fetch("a"));
    f.history.Put(*f.Fetch("b"));
    f.history.Put(*f.Fetch("c"));

    f.history.MoveBack();
    CHECK_FALSE(f.history.IsRecording());
    CHECK(DirectoryOf(f.history.CurrentPlaying()) == f.ExpectedPath("b"));
    CHECK(DirectoryOf(f.history.MostRecent()) == f.ExpectedPath("b"));
    CHECK(f.history.CanMoveBack());
    CHECK(f.history.CanMoveForth());

    f.history.MoveBack();
    CHECK(DirectoryOf(f.history.CurrentPlaying()) == f.ExpectedPath("a"));
    CHECK_FALSE(f.history.CanMoveBack());
    CHECK(f.history.CanMoveForth());
    CHECK_THROWS(f.history.MoveBack());

    f.history.MoveForth();
    CHECK(DirectoryOf(f.history.CurrentPlaying()) == f.ExpectedPath("b"));

    const History::Path *rewound = f.history.RewindAt(2);
    CHECK(DirectoryOf(rewound) == f.ExpectedPath("c"));
    CHECK_FALSE(f.history.CanMoveForth());
    CHECK_THROWS(f.history.MoveForth());
}

TEST_CASE(PREFIX "Put while playing discards forward history and resumes recording")
{
    HistoryFixture f;
    f.history.Put(*f.Fetch("a"));
    f.history.Put(*f.Fetch("b"));
    f.history.Put(*f.Fetch("c"));

    f.history.MoveBack(); // at "b"
    f.history.Put(*f.Fetch("d"));

    CHECK(f.history.IsRecording());
    CHECK(f.history.CurrentPlaying() == nullptr);
    CHECK_FALSE(f.history.CanMoveForth());

    const auto entries = f.history.All();
    REQUIRE(entries.size() == 3);
    CHECK(DirectoryOf(&entries[0].get()) == f.ExpectedPath("a"));
    CHECK(DirectoryOf(&entries[1].get()) == f.ExpectedPath("b"));
    CHECK(DirectoryOf(&entries[2].get()) == f.ExpectedPath("d"));
}

TEST_CASE(PREFIX "caps length at 128 entries by dropping the oldest")
{
    HistoryFixture f;
    for( int i = 0; i < 135; ++i )
        f.history.Put(*f.Fetch("d_" + std::to_string(i)));

    CHECK(f.history.Length() == 128);
    const auto entries = f.history.All();
    REQUIRE(entries.size() == 128);
    CHECK(DirectoryOf(&entries.front().get()) == f.ExpectedPath("d_7"));
    CHECK(DirectoryOf(&entries.back().get()) == f.ExpectedPath("d_134"));
}
