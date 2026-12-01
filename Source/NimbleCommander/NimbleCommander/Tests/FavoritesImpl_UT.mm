// Copyright (C) 2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "Tests.h"
#include <Config/ConfigImpl.h>
#include <Config/NonPersistentOverwritesStorage.h>
#include <NimbleCommander/Core/ConfigBackedNetworkConnectionsManager.h>
#include <NimbleCommander/States/FilePanels/FavoritesImpl.h>
#include <NimbleCommander/States/FilePanels/PanelDataPersistency.h>
#include <Utility/FSEventsFileUpdateImpl.h>
#include <Utility/NativeFSManagerImpl.h>
#include <VFS/Native.h>
#include <ctime>
#include <filesystem>

#define PREFIX "nc::panel::FavoriteLocationsStorageImpl "

using nc::config::ConfigImpl;
using nc::config::NonPersistentOverwritesStorage;
using nc::panel::FavoriteLocationsStorage;
using nc::panel::FavoriteLocationsStorageImpl;
using nc::panel::PanelDataPersistency;

namespace {

const auto g_NetworkConfigJSON = R"({
    "connections": [],
    "mostRecentlyUsed": []
})";

// Seed with one manual favorite so FavoriteLocationsStorageImpl does not fall back to
// FavoriteComposing::DefaultFavorites() (which requires NCAppDelegate).
const auto g_SeededFavoritesConfigJSON = R"({
    "favorites": {
        "manual": [
            { "location": { "path": "/tmp/" }, "title": "Seed" }
        ],
        "automatic": []
    }
})";

struct Fixture {
    TempTestDir tmp;
    ConfigImpl net_config{g_NetworkConfigJSON, std::make_shared<NonPersistentOverwritesStorage>("")};
    ConfigImpl fav_config{g_SeededFavoritesConfigJSON, std::make_shared<NonPersistentOverwritesStorage>("")};
    nc::utility::FSEventsFileUpdateImpl fsevents;
    nc::utility::NativeFSManagerImpl fs_man;
    ConfigBackedNetworkConnectionsManager conn_mgr{net_config, fs_man};
    PanelDataPersistency persistency{conn_mgr};
    std::shared_ptr<nc::vfs::NativeHost> native_host = std::make_shared<nc::vfs::NativeHost>(fs_man, fsevents);
    FavoriteLocationsStorageImpl storage{fav_config, "favorites", persistency};

    std::string MakeDir(const std::string &_name) const
    {
        const std::filesystem::path dir = std::filesystem::path{tmp.directory} / _name;
        std::filesystem::create_directories(dir);
        return dir.native();
    }
};

} // namespace

TEST_CASE(PREFIX "loads seeded favorites, adds unique entries, and notifies observers")
{
    Fixture f;
    REQUIRE(f.storage.Favorites().size() == 1);
    CHECK(f.storage.Favorites()[0].title == "Seed");

    int notifications = 0;
    auto ticket = f.storage.ObserveFavoritesChanges([&] { ++notifications; });

    const std::string dir_a = f.MakeDir("alpha");
    const auto fav_a = f.storage.ComposeFavoriteLocation(*f.native_host, dir_a);
    REQUIRE(fav_a.has_value());
    CHECK(fav_a->title == "alpha");

    f.storage.AddFavoriteLocation(*fav_a);
    CHECK(f.storage.Favorites().size() == 2);
    CHECK(notifications == 1);

    // Adding the same location again is a no-op.
    f.storage.AddFavoriteLocation(*fav_a);
    CHECK(f.storage.Favorites().size() == 2);
    CHECK(notifications == 1);

    // Explicit custom title is preserved.
    const std::string dir_b = f.MakeDir("beta");
    const auto fav_b = f.storage.ComposeFavoriteLocation(*f.native_host, dir_b, "Custom Beta");
    REQUIRE(fav_b.has_value());
    CHECK(fav_b->title == "Custom Beta");

    ticket = {}; // unsubscribe
    f.storage.AddFavoriteLocation(*fav_b);
    CHECK(f.storage.Favorites().size() == 3);
    CHECK(notifications == 1);
}

TEST_CASE(PREFIX "SetFavorites replaces entries and drops entries with null location")
{
    Fixture f;
    const std::string dir_a = f.MakeDir("only");
    const auto fav_a = f.storage.ComposeFavoriteLocation(*f.native_host, dir_a, "Only");
    REQUIRE(fav_a.has_value());

    FavoriteLocationsStorage::Favorite invalid;
    invalid.title = "Broken";
    invalid.location = nullptr;

    int notifications = 0;
    const auto ticket = f.storage.ObserveFavoritesChanges([&] { ++notifications; });

    f.storage.SetFavorites({invalid, *fav_a});
    const auto favs = f.storage.Favorites();
    REQUIRE(favs.size() == 1);
    CHECK(favs[0].title == "Only");
    CHECK(notifications == 1);
}

TEST_CASE(PREFIX "ranks FrecentlyUsed visits, excludes manual favorites, and clears visits")
{
    Fixture f;
    const std::string dir_a = f.MakeDir("often");
    const std::string dir_b = f.MakeDir("rare");
    const std::string dir_fav = f.MakeDir("manual_fav");

    f.storage.ReportLocationVisit(*f.native_host, dir_b);
    for( int i = 0; i < 5; ++i )
        f.storage.ReportLocationVisit(*f.native_host, dir_a);
    for( int i = 0; i < 10; ++i )
        f.storage.ReportLocationVisit(*f.native_host, dir_fav);

    // Promote dir_fav to a manual favorite: it must no longer appear in FrecentlyUsed.
    const auto fav = f.storage.ComposeFavoriteLocation(*f.native_host, dir_fav);
    REQUIRE(fav.has_value());
    f.storage.AddFavoriteLocation(*fav);

    const auto top2 = f.storage.FrecentlyUsed(2);
    REQUIRE(top2.size() == 2);
    CHECK(top2[0]->hosts_stack.path == dir_a + "/");
    CHECK(top2[1]->hosts_stack.path == dir_b + "/");

    const auto top1 = f.storage.FrecentlyUsed(1);
    REQUIRE(top1.size() == 1);
    CHECK(top1[0]->hosts_stack.path == dir_a + "/");

    CHECK(f.storage.FrecentlyUsed(0).empty());

    f.storage.ClearVisitedLocations();
    CHECK(f.storage.FrecentlyUsed(10).empty());
}

TEST_CASE(PREFIX "StoreData round-trips manual favorites and recent visits through Config")
{
    Fixture f;
    const std::string dir_fav = f.MakeDir("saved_fav");
    const std::string dir_vis = f.MakeDir("saved_visit");

    const auto fav = f.storage.ComposeFavoriteLocation(*f.native_host, dir_fav, "Saved");
    REQUIRE(fav.has_value());
    f.storage.SetFavorites({*fav});
    f.storage.ReportLocationVisit(*f.native_host, dir_vis);
    f.storage.StoreData(f.fav_config, "favorites");

    FavoriteLocationsStorageImpl reloaded{f.fav_config, "favorites", f.persistency};
    const auto favs = reloaded.Favorites();
    REQUIRE(favs.size() == 1);
    CHECK(favs[0].title == "Saved");
    CHECK(favs[0].location->hosts_stack.path == dir_fav + "/");

    const auto recent = reloaded.FrecentlyUsed(5);
    REQUIRE(recent.size() == 1);
    CHECK(recent[0]->hosts_stack.path == dir_vis + "/");
}
