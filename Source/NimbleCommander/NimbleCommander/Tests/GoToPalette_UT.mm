// Copyright (C) 2026 The Das Commander contributors. Subject to GNU General Public License version 3.
#include "Tests.h"
#include <NimbleCommander/Core/VFSInstanceManager.h>
#include <NimbleCommander/States/FilePanels/GoToPalette.h>
#include <Utility/StringExtras.h>
#include <VFS/Native.h>
#include <VFS/VFSListingInput.h>

#include <algorithm>
#include <cerrno>

#define PREFIX "nc::panel::go_to_palette "

using namespace nc::panel;
using namespace nc::panel::go_to_palette;

namespace {

class CountingHost final : public VFSHost
{
public:
    explicit CountingHost(const char *_tag = "palette-test", std::string_view _prefix = "sftp://same-host")
        : Host(_prefix, nullptr, _tag)
    {
    }

    int io_calls = 0;

    bool IsNativeFS() const noexcept override { return std::string_view{Tag()} == VFSNativeHost::UniqueTag; }

    std::expected<VFSStat, nc::Error> Stat([[maybe_unused]] std::string_view _path,
                                           [[maybe_unused]] unsigned long _flags,
                                           [[maybe_unused]] const VFSCancelChecker &_cancel_checker) override
    {
        ++io_calls;
        return std::unexpected(nc::Error{nc::Error::POSIX, EIO});
    }

    std::expected<VFSStatFS, nc::Error> StatFS([[maybe_unused]] std::string_view _path,
                                               [[maybe_unused]] const VFSCancelChecker &_cancel_checker) override
    {
        ++io_calls;
        return std::unexpected(nc::Error{nc::Error::POSIX, EIO});
    }

    std::expected<std::string, nc::Error> ReadSymlink([[maybe_unused]] std::string_view _path,
                                                      [[maybe_unused]] const VFSCancelChecker &_cancel_checker) override
    {
        ++io_calls;
        return std::unexpected(nc::Error{nc::Error::POSIX, EIO});
    }

    std::expected<VFSListingPtr, nc::Error>
    FetchDirectoryListing([[maybe_unused]] std::string_view _path,
                          [[maybe_unused]] unsigned long _flags,
                          [[maybe_unused]] const VFSCancelChecker &_cancel_checker) override
    {
        ++io_calls;
        return std::unexpected(nc::Error{nc::Error::POSIX, EIO});
    }

    std::expected<void, nc::Error>
    IterateDirectoryListing([[maybe_unused]] std::string_view _path,
                            [[maybe_unused]] const std::function<bool(const VFSDirEnt &)> &_handler) override
    {
        ++io_calls;
        return std::unexpected(nc::Error{nc::Error::POSIX, EIO});
    }

    std::expected<std::shared_ptr<VFSFile>, nc::Error>
    CreateFile([[maybe_unused]] std::string_view _path,
               [[maybe_unused]] const VFSCancelChecker &_cancel_checker) override
    {
        ++io_calls;
        return std::unexpected(nc::Error{nc::Error::POSIX, EIO});
    }
};

// Only cached metadata is available: restoring any promise is counted and returns no host.
class MetadataManager final : public nc::core::VFSInstanceManager
{
public:
    int restorations = 0;
    bool return_null_tag = false;
    std::vector<std::shared_ptr<VFSHost>> hosts;

    Promise TameVFS(const std::shared_ptr<VFSHost> &_host) override
    {
        auto i = std::ranges::find(hosts, _host);
        if( i == hosts.end() ) {
            hosts.push_back(_host);
            return SpawnPromise(hosts.size());
        }
        return SpawnPromise(static_cast<uint64_t>(i - hosts.begin()) + 1);
    }

    Promise PreserveVFS(const std::weak_ptr<VFSHost> &_host) override { return TameVFS(_host.lock()); }
    std::shared_ptr<VFSHost> RetrieveVFS([[maybe_unused]] const Promise &_promise,
                                         [[maybe_unused]] std::function<bool()> _cancel_checker) override
    {
        ++restorations;
        return nullptr;
    }
    const char *GetTag(const Promise &_promise) override
    {
        return return_null_tag ? nullptr : hosts.at(_promise.id() - 1)->Tag();
    }
    Promise GetParentPromise([[maybe_unused]] const Promise &_promise) override { return {}; }
    std::string GetVerboseVFSTitle(const Promise &_promise) override
    {
        const auto &host = hosts.at(_promise.id() - 1);
        return host->IsNativeFS() ? std::string{} : std::string{host->JunctionPath()};
    }
    std::vector<std::weak_ptr<VFSHost>> AliveHosts() override { return {}; }
    unsigned KnownVFSCount() override { return static_cast<unsigned>(hosts.size()); }
    Promise GetVFSPromiseByPosition(unsigned _at) override { return SpawnPromise(_at + 1); }
    ObservationTicket ObserveAliveVFSListChanged([[maybe_unused]] std::function<void()> _callback) override
    {
        return {};
    }
    ObservationTicket ObserveKnownVFSListChanged([[maybe_unused]] std::function<void()> _callback) override
    {
        return {};
    }

private:
    void IncPromiseCount([[maybe_unused]] uint64_t _inst_id) override {}
    void DecPromiseCount([[maybe_unused]] uint64_t _inst_id) override {}
};

class MetadataStorage final : public FavoriteLocationsStorage
{
public:
    std::vector<Favorite> favorites;
    std::vector<std::shared_ptr<const Location>> frecent;
    mutable int favorite_reads = 0;
    mutable int frecent_reads = 0;
    mutable int requested_frecent = 0;

    std::optional<Favorite> ComposeFavoriteLocation([[maybe_unused]] VFSHost &_host,
                                                    [[maybe_unused]] const std::string &_directory,
                                                    [[maybe_unused]] const std::string &_title) const override
    {
        throw std::logic_error("collection must not compose or probe a location");
    }
    void AddFavoriteLocation([[maybe_unused]] Favorite _favorite) override
    {
        throw std::logic_error("collection must not write");
    }
    void SetFavorites([[maybe_unused]] const std::vector<Favorite> &_new_favorites) override
    {
        throw std::logic_error("collection must not write");
    }
    std::vector<Favorite> Favorites() const override
    {
        ++favorite_reads;
        return favorites;
    }
    void ReportLocationVisit([[maybe_unused]] VFSHost &_host, [[maybe_unused]] const std::string &_directory) override
    {
        throw std::logic_error("collection must not record a visit");
    }
    std::vector<std::shared_ptr<const Location>> FrecentlyUsed(int _amount) const override
    {
        ++frecent_reads;
        requested_frecent = _amount;
        return frecent;
    }
    void ClearVisitedLocations() override { throw std::logic_error("collection must not write"); }
    ObservationTicket ObserveFavoritesChanges([[maybe_unused]] std::function<void()> _callback) override { return {}; }
};

std::shared_ptr<const FavoriteLocationsStorage::Location>
Location(std::string _path, bool _native = true, std::string _verbose = {})
{
    auto location = std::make_shared<FavoriteLocationsStorage::Location>();
    location->hosts_stack.path = std::move(_path);
    if( !_native )
        location->hosts_stack.hosts.emplace_back(std::string{"opaque-remote-host"});
    location->verbose_path = _verbose.empty() ? location->hosts_stack.path : std::move(_verbose);
    return location;
}

VFSListingPtr Listing(const std::shared_ptr<VFSHost> &_host, const std::string &_directory)
{
    nc::vfs::ListingInput input;
    input.hosts[0] = _host;
    input.directories[0] = _directory;
    return VFSListing::Build(std::move(input));
}

VFSListingPtr TemporaryListing(const std::shared_ptr<VFSHost> &_host)
{
    nc::vfs::ListingInput input;
    input.hosts[0] = _host;
    input.directories.reset(nc::base::variable_container<>::type::dense);
    input.directories.insert(0, "/a/");
    input.directories.insert(1, "/b/");
    input.filenames = {"first", "second"};
    input.unix_modes = {0, 0};
    input.unix_types = {0, 0};
    return VFSListing::Build(std::move(input));
}

std::string Directory(const Entry &_entry)
{
    if( const auto *location =
            std::get_if<std::shared_ptr<const FavoriteLocationsStorage::Location>>(&_entry.destination) )
        return (*location)->hosts_stack.path;
    return std::get<ListingPromise::UniformListing>(std::get<ListingPromise>(_entry.destination).Description())
        .directory;
}

std::vector<std::string> Directories(const Snapshot &_snapshot)
{
    std::vector<std::string> result;
    result.reserve(_snapshot.entries.size());
    for( const Entry &entry : _snapshot.entries )
        result.push_back(Directory(entry));
    return result;
}

struct Fixture {
    MetadataManager manager; // must outlive the histories and snapshots containing its promises
    MetadataStorage storage;
    History history;
    std::shared_ptr<CountingHost> native = std::make_shared<CountingHost>(VFSNativeHost::UniqueTag, "");
    std::shared_ptr<CountingHost> remote = std::make_shared<CountingHost>();

    Fixture() { history.SetVFSInstanceManager(manager); }
    void Visit(const std::string &_directory) { history.Put(*Listing(native, _directory)); }
};

} // namespace

TEST_CASE(PREFIX "Collects favorites, history, and frecents once with zero VFS I/O and owns snapshot")
{
    Fixture f;
    auto favorite = Location("/favorite/");
    std::weak_ptr<const FavoriteLocationsStorage::Location> weak_fav = favorite;
    f.storage.favorites = {{.location = favorite, .title = "My Project"}};
    f.Visit("/missing/");
    f.Visit("/symlink-loop/");
    f.history.Put(*Listing(f.remote, "/offline/"));
    f.Visit("/current/");
    f.storage.frecent = {Location("/frequent/")};

    const Snapshot snapshot = Collect(f.storage, f.history);
    CHECK(Directories(snapshot) ==
          std::vector<std::string>{"/favorite/", "/offline/", "/symlink-loop/", "/missing/", "/frequent/"});
    REQUIRE(snapshot.entries.size() == snapshot.candidates.size());
    CHECK(snapshot.entries.front().source == Source::Favorite);
    CHECK(snapshot.entries[1].source == Source::History);
    CHECK(snapshot.entries.back().source == Source::Frecent);
    CHECK([snapshot.entries.front().title isEqualToString:@"My Project"]);
    CHECK([snapshot.entries[1].path isEqualToString:@"sftp://same-host/offline/"]);
    CHECK(QueryFitsBudget(@"my proj", snapshot));
    CHECK(Rank(@"my proj", snapshot) == std::vector<size_t>{0});
    CHECK(Rank(@"same-host offline", snapshot) == std::vector<size_t>{1});
    CHECK(Rank(@"missing", snapshot) == std::vector<size_t>{3});
    CHECK(Rank(@"   ", snapshot) == std::vector<size_t>{0, 1, 2, 3, 4});
    CHECK(f.storage.favorite_reads == 1);
    CHECK(f.storage.frecent_reads == 1);
    CHECK(f.storage.requested_frecent == static_cast<int>(g_MaxFrecent));
    CHECK(f.native->io_calls == 0);
    CHECK(f.remote->io_calls == 0);
    CHECK(f.manager.restorations == 0);

    // Snapshot remains valid and owns its locations after storage/history mutate.
    f.storage.favorites.clear();
    favorite.reset();
    for( size_t i = 0; i < 150; ++i )
        f.Visit("/new/" + std::to_string(i) + "/");
    CHECK_FALSE(weak_fav.expired());
    CHECK(Directories(snapshot) ==
          std::vector<std::string>{"/favorite/", "/offline/", "/symlink-loop/", "/missing/", "/frequent/"});
}

TEST_CASE(PREFIX "Deduplication, host identity, and history filtering")
{
    SECTION("Deduplicates only proven identities and keeps favorite alias")
    {
        Fixture f;
        auto favorite = Location("/same/");
        f.storage.favorites = {{.location = favorite, .title = "Alias"}};
        f.Visit("/same/");
        f.Visit("/other/");
        f.Visit("/same/");
        f.Visit("/current/");
        f.storage.frecent = {favorite, Location("/same/"), Location("/Same/"), Location("/same-link/")};
        const Snapshot snapshot = Collect(f.storage, f.history);
        CHECK(Directories(snapshot) == std::vector<std::string>{"/same/", "/other/", "/Same/", "/same-link/"});
        CHECK([snapshot.entries.front().title isEqualToString:@"Alias"]);
    }

    SECTION("Preserves distinct remote hosts, null cached tags, and distinct promise managers")
    {
        Fixture f;
        auto second = std::make_shared<CountingHost>();
        auto saved = Location("/same/", false, "sftp://same-host/same/");
        f.storage.favorites = {{.location = saved, .title = "Saved"}};
        f.history.Put(*Listing(f.remote, "/same/"));
        f.history.Put(*Listing(second, "/same/"));
        f.history.Put(*Listing(f.remote, "/same/")); // repeated same-host entry collapses
        f.Visit("/current/");
        f.storage.frecent = {saved, Location("/same/", false, "sftp://same-host/same/")};
        const Snapshot snapshot = Collect(f.storage, f.history);
        REQUIRE(snapshot.entries.size() == 4);
        CHECK(Rank(@"same-host", snapshot).size() == 4);
        CHECK(f.manager.restorations == 0);

        // Null cached host tags still preserve distinct remote history entries.
        f.storage.favorites.clear();
        f.storage.frecent.clear();
        f.manager.return_null_tag = true;
        const Snapshot untagged = Collect(f.storage, f.history);
        REQUIRE(untagged.entries.size() == 2);
        CHECK(std::holds_alternative<ListingPromise>(untagged.entries[0].destination));
        CHECK(std::holds_alternative<ListingPromise>(untagged.entries[1].destination));
        CHECK(f.manager.restorations == 0);

        // Equal numeric promise IDs from different managers are not conflated.
        MetadataManager first_manager;
        MetadataManager second_manager;
        MetadataStorage storage;
        History history;
        history.SetVFSInstanceManager(first_manager);
        history.Put(*Listing(std::make_shared<CountingHost>(), "/same/"));
        history.SetVFSInstanceManager(second_manager);
        const auto second_host = std::make_shared<CountingHost>();
        history.Put(*Listing(second_host, "/same/"));
        history.Put(*Listing(second_host, "/current/"));
        CHECK(Directories(Collect(storage, history)) == std::vector<std::string>{"/same/", "/same/"});
    }

    SECTION("Omits current history entry while navigating and skips temporary panels")
    {
        Fixture f;
        f.Visit("/a/");
        f.history.Put(*TemporaryListing(f.native));
        f.Visit("/b/");
        f.Visit("/c/");
        f.history.MoveBack(); // current is /b/
        CHECK(Directories(Collect(f.storage, f.history)) == std::vector<std::string>{"/c/", "/a/"});
    }
}

TEST_CASE(PREFIX "Unicode matching preserves raw bytes and composed boundaries")
{
    Fixture f;
    const std::string composed = "/Caf\xc3\xa9/";
    const std::string decomposed = "/Cafe\xcc\x81/";
    f.storage.favorites = {{.location = Location(composed), .title = "Caf\xc3\xa9"},
                           {.location = Location(decomposed)},
                           {.location = Location("/\xf0\x9f\x98\x80/"), .title = "\xef\xac\x83"},
                           {.location = Location("/\xe6\x9d\xb1\xe4\xba\xac/")},
                           {.location = Location("/invalid-\xff/")}};
    const Snapshot snapshot = Collect(f.storage, f.history);
    REQUIRE(snapshot.entries.size() == 5);
    CHECK(Rank(@"CAFE", snapshot).size() == 2);
    CHECK(Rank(@"ffi", snapshot) == std::vector<size_t>{2});
    CHECK(Rank(@"😀", snapshot) == std::vector<size_t>{2});
    CHECK(Rank(@"東京", snapshot) == std::vector<size_t>{3});
    CHECK(Directory(snapshot.entries[0]) == composed);
    CHECK(Directory(snapshot.entries[1]) == decomposed);
    CHECK(Directory(snapshot.entries[4]) == "/invalid-\xff/");
    CHECK(Rank(@"invalid", snapshot) == std::vector<size_t>{4});

    // Folded matching text stops on composed boundaries while display/destination paths remain intact.
    Fixture bounded;
    const std::string long_path = "/" + std::string(g_MaxMatchLength - 2, 'a') + "\xf0\x9f\x98\x80/tail/";
    const std::string long_alias = std::string(g_MaxMatchLength - 1, 'b') + "\xf0\x9f\x98\x80";
    bounded.storage.favorites = {
        {.location = Location(long_path), .title = long_alias},
        {.location = Location("/expanded/"), .title = std::string(g_MaxMatchLength - 1, 'a') + "\xef\xac\x83"}};
    const Snapshot clipped = Collect(bounded.storage, bounded.history);
    REQUIRE(clipped.entries.size() == 2);
    CHECK(Directory(clipped.entries[0]) == long_path);
    CHECK([clipped.entries[0].path isEqualToString:[NSString stringWithUTF8StdString:long_path]]);
    CHECK(clipped.candidates[0].path.size() == g_MaxMatchLength - 1);
    CHECK(clipped.candidates[0].title.size() == g_MaxMatchLength - 1);
    CHECK(clipped.candidates[0].exact_title.size() == g_MaxMatchLength - 1);
    for( const auto &candidate : clipped.candidates ) {
        CHECK(candidate.path.size() <= g_MaxMatchLength);
        CHECK(candidate.title.size() <= g_MaxMatchLength);
        CHECK(candidate.exact_title.size() <= g_MaxMatchLength);
    }
}

TEST_CASE(PREFIX "Caps each source and excludes invalid paths")
{
    Fixture f;
    for( size_t i = 0; i < 80; ++i ) {
        f.storage.favorites.push_back({.location = Location("/favorite/" + std::to_string(i) + "/")});
        f.storage.frecent.push_back(Location("/frecent/" + std::to_string(i) + "/"));
    }
    for( size_t i = 0; i < 140; ++i )
        f.Visit("/history/" + std::to_string(i) + "/");
    const Snapshot snapshot = Collect(f.storage, f.history);
    CHECK(snapshot.entries.size() == g_MaxFavorites + g_MaxHistory - 1 + g_MaxFrecent);
    CHECK(snapshot.entries.size() <= g_MaxEntries);
    CHECK(Directory(snapshot.entries.front()) == "/favorite/0/");
    CHECK(Directory(snapshot.entries[g_MaxFavorites - 1]) == "/favorite/63/");
    CHECK(Directory(snapshot.entries[g_MaxFavorites]) == "/history/138/");
    CHECK(Directory(snapshot.entries.back()) == "/frecent/63/");

    f.storage.favorites = {{.location = nullptr},
                           {.location = Location("")},
                           {.location = Location("relative/")},
                           {.location = Location(std::string{"/nul\0tail/", 10})},
                           {.location = Location("/" + std::string(g_MaxPathBytes, 'a'))},
                           {.location = Location("/valid/"), .title = std::string(g_MaxPathBytes + 1, 'a')},
                           {.location = Location("/valid/", false, std::string(g_MaxPathBytes + 1, 'a'))},
                           {.location = Location("/accepted/")}};
    f.storage.frecent.clear();
    const History empty;
    CHECK(Directories(Collect(f.storage, empty)) == std::vector<std::string>{"/accepted/"});
}

TEST_CASE(PREFIX "Query length boundary and corpus cost budget")
{
    SECTION("Inclusive length boundary checked before whitespace folding")
    {
        Fixture f;
        f.storage.favorites = {{.location = Location("/" + std::string(g_MaxQueryLength, 'a') + "/")}};
        const Snapshot snapshot = Collect(f.storage, f.history);
        NSString *const exact = [@"" stringByPaddingToLength:g_MaxQueryLength withString:@"a" startingAtIndex:0];
        CHECK(QueryFitsBudget(exact, snapshot));
        CHECK(Rank(exact, snapshot) == std::vector<size_t>{0});
        CHECK(Rank([exact stringByAppendingString:@"a"], snapshot).empty());
        NSString *const spaces = [@"" stringByPaddingToLength:g_MaxQueryLength + 1 withString:@" " startingAtIndex:0];
        CHECK(Rank(spaces, snapshot).empty());
        CHECK(Rank(@"", snapshot) == std::vector<size_t>{0});
    }

    SECTION("Expensive query over large corpus is rejected before matching")
    {
        Fixture f;
        for( size_t i = 0; i < g_MaxFavorites; ++i )
            f.storage.favorites.push_back(
                {.location = Location("/" + std::string(g_MaxMatchLength, 'a') + std::to_string(i) + "/")});
        const Snapshot snapshot = Collect(f.storage, f.history);
        REQUIRE(snapshot.entries.size() == g_MaxFavorites);
        NSString *const expensive = [@"" stringByPaddingToLength:64 withString:@"a" startingAtIndex:0];
        REQUIRE(expensive.length <= g_MaxQueryLength);
        CHECK_FALSE(QueryFitsBudget(expensive, snapshot));
        CHECK(Rank(expensive, snapshot).empty());
        CHECK(QueryFitsBudget(@"a", snapshot));
        CHECK(Rank(@"a", snapshot).size() == g_MaxFavorites);
        CHECK(QueryFitsBudget(@"  \t", snapshot));
        CHECK(Rank(@"  \t", snapshot).size() == g_MaxFavorites);
    }
}

TEST_CASE(PREFIX "Spotlight predicate and indexed folder deduplication and ranking")
{
    NSArray<NSString *> *const scopes = IndexedFolderSearchScopes();
    CHECK([scopes isEqualToArray:@[NSMetadataQueryLocalComputerScope]]);
    CHECK_FALSE([scopes containsObject:NSMetadataQueryIndexedLocalComputerScope]);

    NSPredicate *const substr = IndexedFolderPredicate(@" café* ", IndexedMatch::Substring);
    REQUIRE(substr != nil);
    CHECK([substr
        evaluateWithObject:@{@"kMDItemContentType": @"public.folder", NSMetadataItemFSNameKey: @"CAFE* reports"}]);
    CHECK_FALSE([substr
        evaluateWithObject:@{@"kMDItemContentType": @"public.folder", NSMetadataItemFSNameKey: @"CAFE reports"}]);
    CHECK_FALSE([substr evaluateWithObject:@{
        @"kMDItemContentType": @"com.apple.application-bundle",
        NSMetadataItemFSNameKey: @"CAFE* reports"
    }]);
    CHECK(IndexedFolderPredicate(@"~/unvisited/", IndexedMatch::Substring) == nil);
    CHECK(IndexedFolderPredicate(@" ", IndexedMatch::Substring) == nil);

    NSPredicate *const exact = IndexedFolderPredicate(@"café*", IndexedMatch::Exact);
    REQUIRE(exact != nil);
    CHECK([exact evaluateWithObject:@{@"kMDItemContentType": @"public.folder", NSMetadataItemFSNameKey: @"CAFE*"}]);
    CHECK_FALSE([exact
        evaluateWithObject:@{@"kMDItemContentType": @"public.folder", NSMetadataItemFSNameKey: @"CAFE* reports"}]);

    // Staged multi-word progression: Exact -> Substring -> AllWords (capped at g_MaxIndexedTokens).
    CHECK(NextIndexedMatch(IndexedMatch::Exact, @"phds") == IndexedMatch::Substring);
    CHECK(NextIndexedMatch(IndexedMatch::Substring, @"phds") == std::nullopt);
    CHECK(IndexedFolderPredicate(@"phds", IndexedMatch::AllWords) == nil);
    CHECK(NextIndexedMatch(IndexedMatch::Exact, @"phds academy") == IndexedMatch::Substring);
    CHECK(NextIndexedMatch(IndexedMatch::Substring, @"phds academy") == IndexedMatch::AllWords);
    CHECK(NextIndexedMatch(IndexedMatch::AllWords, @"phds academy") == std::nullopt);
    CHECK(IndexedFolderPredicate(@"a b c d e f g h i", IndexedMatch::AllWords) == nil);

    NSPredicate *const all_words = IndexedFolderPredicate(@"  phds   academy  ", IndexedMatch::AllWords);
    REQUIRE(all_words != nil);
    CHECK([all_words evaluateWithObject:@{
        @"kMDItemContentType": @"public.folder",
        NSMetadataItemFSNameKey: @"2025-12-PHDS-Academy"
    }]);
    CHECK([all_words
        evaluateWithObject:@{@"kMDItemContentType": @"public.folder", NSMetadataItemFSNameKey: @"Academy of PHDS"}]);
    CHECK_FALSE([all_words
        evaluateWithObject:@{@"kMDItemContentType": @"public.folder", NSMetadataItemFSNameKey: @"2026-12 PHDS"}]);
    CHECK_FALSE([all_words evaluateWithObject:@{
        @"kMDItemContentType": @"com.apple.application-bundle",
        NSMetadataItemFSNameKey: @"2026-12 PHDS Academy"
    }]);

    // Native deduplication with zero VFS calls.
    const auto host = std::make_shared<CountingHost>(VFSNativeHost::UniqueTag);
    Snapshot known;
    known.entries.push_back({.destination = Location("/known/"), .title = @"Alias", .path = @"/known/"});
    NSArray<NSURL *> *const urls = @[
        [NSURL fileURLWithPath:@"/known" isDirectory:YES],
        [NSURL fileURLWithPath:@"/unvisited" isDirectory:YES],
        [NSURL fileURLWithPath:@"/unvisited/" isDirectory:YES],
        [NSURL URLWithString:@"sftp://server/elsewhere/"]
    ];
    const auto indexed = IndexedFolders(urls, @"unvisited", host, known);
    REQUIRE(indexed.size() == 1);
    REQUIRE(std::holds_alternative<nc::vfs::VFSPath>(indexed.front().destination));
    const auto &path = std::get<nc::vfs::VFSPath>(indexed.front().destination);
    CHECK(path.Host() == host);
    CHECK((path.Path() == "/unvisited" || path.Path() == "/unvisited/"));
    CHECK(indexed.front().source == Source::Indexed);
    CHECK(host->io_calls == 0);

    // 4-tier ranking: exact -> prefix -> contiguous substring -> split multi-word.
    NSArray<NSURL *> *const multi_urls = @[
        [NSURL fileURLWithPath:@"/a/2025-12-PHDS-Academy" isDirectory:YES],
        [NSURL fileURLWithPath:@"/b/2026-12 PHDS Academy" isDirectory:YES],
        [NSURL fileURLWithPath:@"/c/PHDS Academy 2026" isDirectory:YES],
        [NSURL fileURLWithPath:@"/d/PHDS Academy" isDirectory:YES]
    ];
    const auto tiered = IndexedFolders(multi_urls, @"phds academy", host, {});
    REQUIRE(tiered.size() == 4);
    CHECK([tiered[0].title isEqualToString:@"PHDS Academy"]);
    CHECK([tiered[1].title isEqualToString:@"PHDS Academy 2026"]);
    CHECK([tiered[2].title isEqualToString:@"2026-12 PHDS Academy"]);
    CHECK([tiered[3].title isEqualToString:@"2025-12-PHDS-Academy"]);

    // Exact and prefix matches survive the indexed results cap.
    NSMutableArray<NSURL *> *const many = [NSMutableArray array];
    for( NSUInteger i = 0; i < g_MaxIndexedResults * 5; ++i )
        [many addObject:[NSURL fileURLWithPath:[NSString stringWithFormat:@"/catalog/old work %03lu", i]
                                   isDirectory:YES]];
    [many addObject:[NSURL fileURLWithPath:@"/projects/Work Notes" isDirectory:YES]];
    [many addObject:[NSURL fileURLWithPath:@"/projects/Work" isDirectory:YES]];
    const auto ranked = IndexedFolders(many, @"work", host, {});
    REQUIRE(ranked.size() == g_MaxIndexedResults);
    CHECK([ranked[0].title isEqualToString:@"Work"]);
    CHECK([ranked[1].title isEqualToString:@"Work Notes"]);
    CHECK(host->io_calls == 0);
}

TEST_CASE(PREFIX "Typed path mode retains significant spaces and rejects embedded NULs")
{
    CHECK_FALSE(IsExplicitPath(@"unvisited/project"));
    CHECK(IsExplicitPath(@"../project"));
    CHECK(IsExplicitPath(@"~"));
    CHECK(TypedPathBytes(@"/folder with a space ", false) == "/folder with a space ");
    CHECK(TypedPathBytes(@"/folder with a space ", true) == "/folder with a space ");
    const unichar chars[] = {'/', 'x', 0, 'y'};
    NSString *const embedded_nul = [NSString stringWithCharacters:chars length:4];
    CHECK_FALSE(TypedPathBytes(embedded_nul, false).has_value());
    CHECK_FALSE(TypedPathBytes(embedded_nul, true).has_value());
}

#undef PREFIX
