// Copyright (C) 2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "Tests.h"
#include <NimbleCommander/Core/VFSInstanceManagerImpl.h>
#include <NimbleCommander/States/FilePanels/Helpers/ClosedPanelsHistoryImpl.h>
#include <Utility/FSEventsFileUpdateImpl.h>
#include <Utility/NativeFSManagerImpl.h>
#include <VFS/Native.h>
#include <filesystem>
#include <string>

#define PREFIX "nc::panel::ClosedPanelsHistoryImpl "

using namespace nc::panel;

namespace {

struct ListingFactory {
    TempTestDir tmp;
    nc::utility::FSEventsFileUpdateImpl fsevents;
    nc::utility::NativeFSManagerImpl fs_man;
    std::shared_ptr<nc::vfs::NativeHost> host = std::make_shared<nc::vfs::NativeHost>(fs_man, fsevents);

    static nc::core::VFSInstanceManagerImpl &VFSMgr()
    {
        [[clang::no_destroy]] static nc::core::VFSInstanceManagerImpl mgr;
        return mgr;
    }

    ListingPromise Make(const std::string &_subdir)
    {
        const std::filesystem::path dir = std::filesystem::path{tmp.directory} / _subdir;
        std::filesystem::create_directories(dir);
        const std::expected<VFSListingPtr, nc::Error> listing = host->FetchDirectoryListing(dir.native(), 0);
        REQUIRE(listing);
        return ListingPromise{**listing, [](const std::shared_ptr<VFSHost> &_h) { return VFSMgr().TameVFS(_h); }};
    }
};

std::string DirectoryOf(const ListingPromise &_promise)
{
    const auto *uniform = std::get_if<ListingPromise::UniformListing>(&_promise.Description());
    REQUIRE(uniform != nullptr);
    return uniform->directory;
}

} // namespace

TEST_CASE(PREFIX "starts empty and handles boundary counts")
{
    const ClosedPanelsHistoryImpl history{4};
    CHECK(history.Size() == 0);
    CHECK(history.FrontElements(0).empty());
    CHECK(history.FrontElements(-5).empty());
    CHECK(history.FrontElements(10).empty());
}

TEST_CASE(PREFIX "adds listings in LIFO order and limits FrontElements")
{
    ListingFactory factory;
    ClosedPanelsHistoryImpl history{8};

    const ListingPromise a = factory.Make("a");
    const ListingPromise b = factory.Make("b");
    const ListingPromise c = factory.Make("c");

    history.AddListing(a);
    history.AddListing(b);
    history.AddListing(c);

    REQUIRE(history.Size() == 3);
    const std::vector<ListingPromise> top2 = history.FrontElements(2);
    REQUIRE(top2.size() == 2);
    CHECK(DirectoryOf(top2[0]) == DirectoryOf(c));
    CHECK(DirectoryOf(top2[1]) == DirectoryOf(b));

    const std::vector<ListingPromise> all = history.FrontElements(100);
    REQUIRE(all.size() == 3);
    CHECK(DirectoryOf(all[2]) == DirectoryOf(a));
}

TEST_CASE(PREFIX "re-adding an existing listing promotes it to the front without duplicating")
{
    ListingFactory factory;
    ClosedPanelsHistoryImpl history{8};

    const ListingPromise a = factory.Make("a");
    const ListingPromise b = factory.Make("b");
    const ListingPromise c = factory.Make("c");

    history.AddListing(a);
    history.AddListing(b);
    history.AddListing(c);
    history.AddListing(a);

    REQUIRE(history.Size() == 3);
    const std::vector<ListingPromise> all = history.FrontElements(3);
    CHECK(DirectoryOf(all[0]) == DirectoryOf(a));
    CHECK(DirectoryOf(all[1]) == DirectoryOf(c));
    CHECK(DirectoryOf(all[2]) == DirectoryOf(b));
}

TEST_CASE(PREFIX "evicts the oldest listing once capacity is reached")
{
    ListingFactory factory;
    ClosedPanelsHistoryImpl history{2};

    const ListingPromise a = factory.Make("a");
    const ListingPromise b = factory.Make("b");
    const ListingPromise c = factory.Make("c");

    history.AddListing(a);
    history.AddListing(b);
    history.AddListing(c);

    REQUIRE(history.Size() == 2);
    const std::vector<ListingPromise> all = history.FrontElements(2);
    CHECK(DirectoryOf(all[0]) == DirectoryOf(c));
    CHECK(DirectoryOf(all[1]) == DirectoryOf(b));
}

TEST_CASE(PREFIX "RemoveListing deletes matching entries and ignores missing ones")
{
    ListingFactory factory;
    ClosedPanelsHistoryImpl history{4};

    const ListingPromise a = factory.Make("a");
    const ListingPromise b = factory.Make("b");
    const ListingPromise missing = factory.Make("missing");

    history.AddListing(a);
    history.AddListing(b);

    history.RemoveListing(missing);
    CHECK(history.Size() == 2);

    history.RemoveListing(b);
    REQUIRE(history.Size() == 1);
    CHECK(DirectoryOf(history.FrontElements(1)[0]) == DirectoryOf(a));
}
