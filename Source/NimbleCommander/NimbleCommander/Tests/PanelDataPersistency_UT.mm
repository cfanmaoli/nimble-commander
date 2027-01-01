// Copyright (C) 2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "Tests.h"
#include <Base/CommonPaths.h>
#include <Base/dispatch_cpp.h>
#include <Config/ConfigImpl.h>
#include <Config/NonPersistentOverwritesStorage.h>
#include <Config/Json.h>
#include <NimbleCommander/Core/ConfigBackedNetworkConnectionsManager.h>
#include <NimbleCommander/Core/VFSInstanceManagerImpl.h>
#include <NimbleCommander/States/FilePanels/PanelController.h>
#include <NimbleCommander/States/FilePanels/PanelControllerPersistency.h>
#include <NimbleCommander/States/FilePanels/PanelDataPersistency.h>
#include <Panel/PanelData.h>
#include <Utility/FSEventsFileUpdateImpl.h>
#include <Utility/NativeFSManagerImpl.h>
#include <VFS/Native.h>
#include <VFS/PS.h>
#include <cerrno>
#include <chrono>
#include <vector>

#define PREFIX "nc::panel::PanelDataPersistency "

using nc::config::ConfigImpl;
using nc::config::NonPersistentOverwritesStorage;
using nc::panel::NetworkConnectionsManager;
using nc::panel::PanelDataPersistency;
using nc::panel::PersistentLocation;

namespace {

const auto g_EmptyNetworkConfigJSON = R"({
    "connections": [],
    "mostRecentlyUsed": []
})";

nc::config::Value ParseJSON(const char *_json)
{
    auto parsed = nc::config::ParseJSON(_json, false);
    REQUIRE(parsed);
    return std::move(*parsed.value);
}

struct Fixture {
    ConfigImpl config{g_EmptyNetworkConfigJSON, std::make_shared<NonPersistentOverwritesStorage>("")};
    nc::utility::FSEventsFileUpdateImpl fsevents;
    nc::utility::NativeFSManagerImpl fs_man;
    ConfigBackedNetworkConnectionsManager conn_mgr{config, fs_man};
    PanelDataPersistency persistency{conn_mgr};
    std::shared_ptr<nc::vfs::NativeHost> native_host = std::make_shared<nc::vfs::NativeHost>(fs_man, fsevents);
};

} // namespace

TEST_CASE(PREFIX "encodes native location with trailing slash and round-trips through JSON")
{
    Fixture f;
    const auto loc = f.persistency.EncodeLocation(*f.native_host, "/tmp/demo");
    REQUIRE(loc.has_value());
    CHECK(loc->is_native());
    CHECK_FALSE(loc->is_network());
    CHECK(loc->path == "/tmp/demo/");

    const auto json = f.persistency.LocationToJSON(*loc);
    REQUIRE(json.IsObject());
    CHECK(f.persistency.GetPathFromState(json) == "/tmp/demo/");

    const auto decoded = f.persistency.JSONToLocation(json);
    REQUIRE(decoded.has_value());
    CHECK(decoded->is_native());
    CHECK(decoded->path == "/tmp/demo/");
    CHECK(f.persistency.MakeFootprintString(*decoded) == f.persistency.MakeFootprintString(*loc));
    CHECK(f.persistency.MakeFootprintStringHash(*decoded) == f.persistency.MakeFootprintStringHash(*loc));
    CHECK(f.persistency.MakeVerbosePathString(*decoded) == "/tmp/demo/");
}

TEST_CASE(PREFIX "round-trips nested archive and xattr locations through JSON")
{
    Fixture f;
    const auto archive_json = ParseJSON(R"({
        "hosts_v1": [
            { "type": "native" },
            { "type": "arc_libarchive", "junction": "/tmp/foo.zip" }
        ],
        "path": "/inner/dir/"
    })");

    const auto loc = f.persistency.JSONToLocation(archive_json);
    REQUIRE(loc.has_value());
    CHECK_FALSE(loc->is_native());
    CHECK_FALSE(loc->is_network());
    CHECK(loc->hosts.size() == 2);
    CHECK(loc->path == "/inner/dir/");

    const auto reencoded = f.persistency.LocationToJSON(*loc);
    const auto decoded2 = f.persistency.JSONToLocation(reencoded);
    REQUIRE(decoded2.has_value());
    CHECK(f.persistency.MakeFootprintString(*decoded2) == f.persistency.MakeFootprintString(*loc));
    CHECK(f.persistency.MakeVerbosePathString(*decoded2) == "/tmp/foo.zip/inner/dir/");

    const auto xattr_json = ParseJSON(R"({
        "hosts_v1": [
            { "type": "native" },
            { "type": "xattr", "junction": "/tmp/file.txt" }
        ],
        "path": "/"
    })");
    const auto xattr_loc = f.persistency.JSONToLocation(xattr_json);
    REQUIRE(xattr_loc.has_value());
    CHECK(xattr_loc->hosts.size() == 2);
    CHECK(f.persistency.MakeFootprintString(*xattr_loc) != f.persistency.MakeFootprintString(*loc));
}

TEST_CASE(PREFIX "round-trips network location and resolves its connection")
{
    Fixture f;
    NetworkConnectionsManager::SFTP sftp;
    sftp.uuid = NetworkConnectionsManager::MakeUUID();
    sftp.title = "Prod";
    sftp.user = "alice";
    sftp.host = "prod.example.com";
    sftp.keypath = "";
    sftp.port = 22;
    const NetworkConnectionsManager::Connection conn{sftp};
    f.conn_mgr.InsertConnection(conn);

    const std::string raw =
        std::string{R"({"hosts_v1":[{"type":"network","uuid":")"} + sftp.uuid.ToString() + R"("}],"path":"/var/log/"})";
    const auto loc = f.persistency.JSONToLocation(ParseJSON(raw.c_str()));
    REQUIRE(loc.has_value());
    CHECK_FALSE(loc->is_native());
    CHECK(loc->is_network());

    const auto extracted = f.persistency.ExtractConnectionFromLocation(*loc);
    REQUIRE(extracted.has_value());
    CHECK(*extracted == conn);

    const std::string verbose = f.persistency.MakeVerbosePathString(*loc);
    CHECK(verbose.find("prod.example.com") != std::string::npos);
    CHECK(verbose.ends_with("/var/log/"));
}

TEST_CASE(PREFIX "rejects malformed JSON locations and handles missing state gracefully")
{
    Fixture f;
    CHECK_FALSE(f.persistency.JSONToLocation(ParseJSON("42")).has_value());
    CHECK_FALSE(f.persistency.JSONToLocation(ParseJSON("{}")).has_value());
    // Missing "type" field in host object is invalid.
    CHECK_FALSE(f.persistency.JSONToLocation(ParseJSON(R"({"hosts_v1":[{}],"path":"/"})")).has_value());
    // Archive without a parent host is invalid.
    CHECK_FALSE(
        f.persistency
            .JSONToLocation(ParseJSON(R"({"hosts_v1":[{"type":"arc_libarchive","junction":"/a.zip"}],"path":"/"})"))
            .has_value());
    // Network with invalid UUID is invalid.
    CHECK_FALSE(
        f.persistency.JSONToLocation(ParseJSON(R"({"hosts_v1":[{"type":"network","uuid":"not-a-uuid"}],"path":"/"})"))
            .has_value());

    CHECK(f.persistency.GetPathFromState(ParseJSON("{}")).empty());
    CHECK(f.persistency.GetPathFromState(ParseJSON("null")).empty());
}

TEST_CASE(PREFIX "encodes PSFS host info")
{
    Fixture f;
    const auto ps_host = nc::vfs::PSHost::GetSharedOrNew();
    const auto loc = f.persistency.EncodeLocation(*ps_host, "/");
    REQUIRE(loc.has_value());
    CHECK_FALSE(loc->is_native());
    const auto json = f.persistency.LocationToJSON(*loc);
    const auto decoded = f.persistency.JSONToLocation(json);
    REQUIRE(decoded.has_value());
    CHECK(f.persistency.MakeFootprintString(*decoded) == f.persistency.MakeFootprintString(*loc));
}

@interface NCPersistencyCancelTestPanel : NSObject
@property(nonatomic) uint64_t navigationEpoch;
@property(nonatomic) int goToDirCalls;
@property(nonatomic) int failNonNativeRemaining;
@property(nonatomic) std::function<void(const std::function<bool()> &)> capturedTask;
@property(nonatomic) std::function<void()> deferredLoader;
- (const std::vector<std::string> &)requestedPaths;
- (void)setPendingInitialLocation:(const nc::panel::PersistentLocation &)_location;
- (void)setDeferredInitialLoad:(std::function<void()>)_loader location:(const nc::panel::PersistentLocation &)_location;
- (void)commitCancelableLoadingTask:(std::function<void(const std::function<bool()> &_is_cancelled)>)_task;
- (std::expected<void, nc::Error>)GoToDirWithContext:(std::shared_ptr<nc::panel::DirectoryChangeRequest>)_context;
- (const nc::panel::data::Model &)data;
@end

@implementation NCPersistencyCancelTestPanel {
    nc::panel::data::Model m_Data;
    std::vector<std::string> m_RequestedPaths;
}
@synthesize navigationEpoch = _navigationEpoch;
@synthesize goToDirCalls = _goToDirCalls;
@synthesize failNonNativeRemaining = _failNonNativeRemaining;
@synthesize capturedTask = _capturedTask;
@synthesize deferredLoader = _deferredLoader;

- (const std::vector<std::string> &)requestedPaths
{
    return m_RequestedPaths;
}

- (void)setPendingInitialLocation:(const nc::panel::PersistentLocation &) [[maybe_unused]] _location
{
}

- (void)setDeferredInitialLoad:(std::function<void()>)_loader
                      location:(const nc::panel::PersistentLocation &) [[maybe_unused]] _location
{
    self.deferredLoader = std::move(_loader);
}

- (void)commitCancelableLoadingTask:(std::function<void(const std::function<bool()> &_is_cancelled)>)_task
{
    self.capturedTask = std::move(_task);
}

- (std::expected<void, nc::Error>)GoToDirWithContext:(std::shared_ptr<nc::panel::DirectoryChangeRequest>)_context
{
    if( _context != nullptr && _context->LoadingResultEpoch )
        *_context->LoadingResultEpoch = ++self.navigationEpoch;
    else
        ++self.navigationEpoch;
    ++self.goToDirCalls;
    if( _context != nullptr ) {
        m_RequestedPaths.push_back(_context->RequestedDirectory);
        if( self.failNonNativeRemaining > 0 && _context->VFS != nullptr && !_context->VFS->IsNativeFS() &&
            _context->LoadingResultCallback ) {
            --self.failNonNativeRemaining;
            _context->LoadingResultCallback(std::unexpected(nc::Error{nc::Error::POSIX, ENOENT}));
        }
    }
    return {};
}

- (const nc::panel::data::Model &)data
{
    return m_Data;
}

@end

namespace {

void DrainMainQueueForPersistencyTests()
{
    bool flushed = false;
    dispatch_to_main_queue([&] { flushed = true; });
    const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds{2};
    while( !flushed && std::chrono::steady_clock::now() < deadline )
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.005, false);
}

} // namespace

TEST_CASE("nc::panel::ControllerStateJSONDecoder respects cancellation and navigationEpoch during async recovery")
{
    Fixture f;
    nc::core::VFSInstanceManagerImpl vfs_mgr;
    nc::panel::ControllerStateJSONDecoder decoder{f.fs_man, vfs_mgr, f.persistency};

    const auto state = ParseJSON(R"({
        "data": {
            "hosts_v1": [ { "type": "psfs" } ],
            "path": "/"
        }
    })");

    SECTION("Active async recovery aborts when cancelled before or after VFS creation")
    {
        NCPersistencyCancelTestPanel *const panel = [[NCPersistencyCancelTestPanel alloc] init];
        panel.navigationEpoch = 10;
        decoder.Decode(state, static_cast<PanelController *>(static_cast<id>(panel)), true);
        REQUIRE(panel.capturedTask != nullptr);

        // Cancelled before CreateVFSFromLocation.
        panel.capturedTask([] { return true; });
        DrainMainQueueForPersistencyTests();
        CHECK(panel.goToDirCalls == 0);

        // Cancelled after CreateVFSFromLocation completes.
        int checks = 0;
        panel.capturedTask([&checks] { return ++checks >= 2; });
        DrainMainQueueForPersistencyTests();
        CHECK(panel.goToDirCalls == 0);
    }

    SECTION("Active async recovery ignores commit when navigationEpoch advanced before main-queue delivery")
    {
        NCPersistencyCancelTestPanel *const panel = [[NCPersistencyCancelTestPanel alloc] init];
        panel.navigationEpoch = 20;
        decoder.Decode(state, static_cast<PanelController *>(static_cast<id>(panel)), true);
        REQUIRE(panel.capturedTask != nullptr);

        // Recovery finishes and enqueues main-queue delivery, then an external open advances navigationEpoch.
        panel.capturedTask([] { return false; });
        panel.navigationEpoch = 21;
        DrainMainQueueForPersistencyTests();
        CHECK(panel.goToDirCalls == 0);
    }

    SECTION("Active async recovery commits when uncancelled and navigationEpoch unchanged")
    {
        NCPersistencyCancelTestPanel *const panel = [[NCPersistencyCancelTestPanel alloc] init];
        panel.navigationEpoch = 30;
        decoder.Decode(state, static_cast<PanelController *>(static_cast<id>(panel)), true);
        REQUIRE(panel.capturedTask != nullptr);

        panel.capturedTask([] { return false; });
        DrainMainQueueForPersistencyTests();
        CHECK(panel.goToDirCalls == 1);
    }

    SECTION("Deferred inactive tab recovery respects cancellation and navigationEpoch")
    {
        NCPersistencyCancelTestPanel *const panel = [[NCPersistencyCancelTestPanel alloc] init];
        panel.navigationEpoch = 40;
        decoder.Decode(state, static_cast<PanelController *>(static_cast<id>(panel)), false);
        REQUIRE(panel.deferredLoader != nullptr);

        panel.deferredLoader();
        REQUIRE(panel.capturedTask != nullptr);

        panel.capturedTask([] { return true; });
        DrainMainQueueForPersistencyTests();
        CHECK(panel.goToDirCalls == 0);

        panel.capturedTask([] { return false; });
        panel.navigationEpoch = 41;
        DrainMainQueueForPersistencyTests();
        CHECK(panel.goToDirCalls == 0);
    }

    SECTION("Failing root path on non-native VFS falls back to Home directory without looping")
    {
        NCPersistencyCancelTestPanel *const panel = [[NCPersistencyCancelTestPanel alloc] init];
        panel.navigationEpoch = 50;
        panel.failNonNativeRemaining = 10;
        decoder.Decode(state, static_cast<PanelController *>(static_cast<id>(panel)), true);
        REQUIRE(panel.capturedTask != nullptr);

        panel.capturedTask([] { return false; });

        const std::string &home = nc::base::CommonPaths::Home();
        const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds{2};
        while( (panel.requestedPaths.size() < 2 || panel.requestedPaths.back() != home) &&
               std::chrono::steady_clock::now() < deadline ) {
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.005, false);
        }
        DrainMainQueueForPersistencyTests();

        CHECK(panel.goToDirCalls == 2);
        REQUIRE(panel.requestedPaths.size() == 2);
        CHECK(panel.requestedPaths[0] == "/");
        CHECK(panel.requestedPaths[1] == home);
    }

    SECTION("Failing nested path walks up to root once and then falls back to Home directory")
    {
        const auto nested_state = ParseJSON(R"({
            "data": {
                "hosts_v1": [ { "type": "psfs" } ],
                "path": "/missing/sub/"
            }
        })");
        NCPersistencyCancelTestPanel *const panel = [[NCPersistencyCancelTestPanel alloc] init];
        panel.navigationEpoch = 60;
        panel.failNonNativeRemaining = 10;
        decoder.Decode(nested_state, static_cast<PanelController *>(static_cast<id>(panel)), true);
        REQUIRE(panel.capturedTask != nullptr);

        panel.capturedTask([] { return false; });

        const std::string &home = nc::base::CommonPaths::Home();
        const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds{2};
        while( (panel.requestedPaths.size() < 4 || panel.requestedPaths.back() != home) &&
               std::chrono::steady_clock::now() < deadline ) {
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.005, false);
        }
        DrainMainQueueForPersistencyTests();

        CHECK(panel.goToDirCalls == 4);
        REQUIRE(panel.requestedPaths.size() == 4);
        CHECK(panel.requestedPaths[0] == "/missing/sub/");
        CHECK(panel.requestedPaths[1] == "/missing");
        CHECK(panel.requestedPaths[2] == "/");
        CHECK(panel.requestedPaths[3] == home);
    }
}
