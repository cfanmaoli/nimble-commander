// Copyright (C) 2026 The Das Commander contributors. Subject to GNU General Public License version 3.
#include "Tests.h"
#include <NimbleCommander/States/FilePanels/GoToPalette.h>
#include <NimbleCommander/States/FilePanels/PanelController.h>
#include <NimbleCommander/States/FilePanels/Actions/Helpers.h>
#include <NimbleCommander/Core/VFSInstanceManager.h>
#include <CUI/CommandPopover.h>
#include <VFS/VFSListingInput.h>
#include <array>
#include <chrono>

#define PREFIX "Go To palette navigation "

using namespace nc::panel;
namespace palette = nc::panel::go_to_palette;

namespace {

class PaletteUTVFSManager final : public nc::core::VFSInstanceManager
{
public:
    VFSHostPtr host = std::make_shared<VFSHost>("", nullptr, "palette-navigation-test");
    unsigned restores = 0;
    bool return_null = false;
    bool throw_error = false;
    std::function<void()> during_restore;

    Promise TameVFS([[maybe_unused]] const VFSHostPtr &_instance) override { return SpawnPromise(1); }
    Promise PreserveVFS([[maybe_unused]] const std::weak_ptr<VFSHost> &_instance) override { return SpawnPromise(1); }
    VFSHostPtr RetrieveVFS([[maybe_unused]] const Promise &_promise,
                           [[maybe_unused]] std::function<bool()> _cancel_checker) override
    {
        ++restores;
        if( during_restore )
            during_restore();
        if( throw_error )
            throw nc::ErrorException{nc::Error{nc::Error::POSIX, EIO}};
        return return_null ? nullptr : host;
    }
    const char *GetTag([[maybe_unused]] const Promise &_promise) override { return "palette-navigation-test"; }
    Promise GetParentPromise([[maybe_unused]] const Promise &_promise) override { return {}; }
    std::string GetVerboseVFSTitle([[maybe_unused]] const Promise &_promise) override { return "test://server"; }
    std::vector<std::weak_ptr<VFSHost>> AliveHosts() override { return {host}; }
    unsigned KnownVFSCount() override { return 1; }
    Promise GetVFSPromiseByPosition([[maybe_unused]] unsigned _at) override { return SpawnPromise(1); }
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

class PaletteUTNetworkManager final : public NetworkConnectionsManager
{
public:
    [[nodiscard]] std::optional<Connection>
    ConnectionByUUID([[maybe_unused]] const nc::base::UUID &_uuid) const override
    {
        FAIL("Unexpected NetworkConnectionsManager::ConnectionByUUID call");
        return std::nullopt;
    }
    [[nodiscard]] std::optional<Connection> ConnectionForVFS([[maybe_unused]] const VFSHost &_vfs) const override
    {
        FAIL("Unexpected NetworkConnectionsManager::ConnectionForVFS call");
        return std::nullopt;
    }
    void InsertConnection([[maybe_unused]] const Connection &_connection) override
    {
        FAIL("Unexpected NetworkConnectionsManager::InsertConnection call");
    }
    void RemoveConnection([[maybe_unused]] const Connection &_connection) override
    {
        FAIL("Unexpected NetworkConnectionsManager::RemoveConnection call");
    }
    void ReportUsage([[maybe_unused]] const Connection &_connection) override
    {
        FAIL("Unexpected NetworkConnectionsManager::ReportUsage call");
    }
    [[nodiscard]] std::vector<Connection> AllConnectionsByMRU() const override
    {
        FAIL("Unexpected NetworkConnectionsManager::AllConnectionsByMRU call");
        return {};
    }
    [[nodiscard]] std::vector<Connection> FTPConnectionsByMRU() const override
    {
        FAIL("Unexpected NetworkConnectionsManager::FTPConnectionsByMRU call");
        return {};
    }
    [[nodiscard]] std::vector<Connection> SFTPConnectionsByMRU() const override
    {
        FAIL("Unexpected NetworkConnectionsManager::SFTPConnectionsByMRU call");
        return {};
    }
    [[nodiscard]] std::vector<Connection> LANShareConnectionsByMRU() const override
    {
        FAIL("Unexpected NetworkConnectionsManager::LANShareConnectionsByMRU call");
        return {};
    }
    bool SetPassword([[maybe_unused]] const Connection &_conn, [[maybe_unused]] const std::string &_password) override
    {
        FAIL("Unexpected NetworkConnectionsManager::SetPassword call");
        return false;
    }
    bool GetPassword([[maybe_unused]] const Connection &_conn, [[maybe_unused]] std::string &_password) override
    {
        FAIL("Unexpected NetworkConnectionsManager::GetPassword call");
        return false;
    }
    bool AskForPassword([[maybe_unused]] const Connection &_conn, [[maybe_unused]] std::string &_password) override
    {
        FAIL("Unexpected NetworkConnectionsManager::AskForPassword call");
        return false;
    }
    VFSHostPtr SpawnHostFromConnection([[maybe_unused]] const Connection &_conn,
                                       [[maybe_unused]] bool _allow_password_ui) override
    {
        FAIL("Unexpected NetworkConnectionsManager::SpawnHostFromConnection call");
        return {};
    }
    bool MountShareAsync([[maybe_unused]] const Connection &_conn,
                         [[maybe_unused]] const std::string &_password,
                         [[maybe_unused]] MountShareCallback _callback) override
    {
        FAIL("Unexpected NetworkConnectionsManager::MountShareAsync call");
        return false;
    }
};

using LoadingTask = std::function<void(const std::function<bool()> &)>;

// Drain previously submitted main-queue completions, with a deadline rather than an arbitrary sleep.
bool DrainMainQueue()
{
    __block bool reached = false;
    dispatch_async(dispatch_get_main_queue(), ^{
      reached = true;
    });
    const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(2);
    while( !reached && std::chrono::steady_clock::now() < deadline )
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.01, false);
    return reached;
}

} // namespace

// Selector fakes avoid constructing a file panel, opening windows or accessing a filesystem. The production
// controller, destination model, restoration helper and deferred completion code are exercised unchanged.
@interface NCGoToPaletteUTWindow : NSObject
@property(nonatomic) bool isVisible;
@property(nonatomic) bool isKeyWindow;
@property(nonatomic, strong) id attachedSheet;
- (void)makeKeyWindow;
@end

@implementation NCGoToPaletteUTWindow
@synthesize isVisible;
@synthesize isKeyWindow;
@synthesize attachedSheet;
- (void)makeKeyWindow
{
    self.isKeyWindow = true;
}
@end

@interface NCGoToPaletteUTView : NSObject
@property(nonatomic) bool isFieldEditorActive;
@end
@implementation NCGoToPaletteUTView
@synthesize isFieldEditorActive;
@end

@interface NCGoToPaletteUTPanel : NSObject
@property(nonatomic, strong) NCGoToPaletteUTView *view;
- (uint64_t)navigationEpoch;
- (uint64_t)beginNavigationEpoch;
- (nc::core::VFSInstanceManager &)vfsInstanceManager;
- (void)commitCancelableLoadingTask:(LoadingTask)_task;
- (std::expected<void, nc::Error>)GoToDirWithContext:(std::shared_ptr<DirectoryChangeRequest>)_request;
@end

@implementation NCGoToPaletteUTPanel {
@public
    uint64_t epoch;
    PaletteUTVFSManager *manager;
    std::vector<LoadingTask> tasks;
    std::vector<std::shared_ptr<DirectoryChangeRequest>> requests;
}
@synthesize view;

- (uint64_t)navigationEpoch
{
    return epoch;
}
- (uint64_t)beginNavigationEpoch
{
    return ++epoch;
}
- (nc::core::VFSInstanceManager &)vfsInstanceManager
{
    return *manager;
}
- (void)commitCancelableLoadingTask:(LoadingTask)_task
{
    tasks.emplace_back(std::move(_task));
}
- (std::expected<void, nc::Error>)GoToDirWithContext:(std::shared_ptr<DirectoryChangeRequest>)_request
{
    ++epoch; // the real panel advances this before validating or scheduling the load
    if( _request->LoadingResultEpoch )
        *_request->LoadingResultEpoch = epoch;
    requests.emplace_back(std::move(_request));
    return {};
}
@end

@interface NCGoToPaletteUTState : NSObject
@property(nonatomic, strong) NCGoToPaletteUTWindow *window;
@property(nonatomic, strong) NCGoToPaletteUTPanel *activePanelController;
@property(nonatomic, strong) NCGoToPaletteUTPanel *lastFocusedPanel;
- (NCGoToPaletteUTPanel *)targetPanelController;
@property(nonatomic) bool containsPanel;
- (bool)isLeftController:(PanelController *)_panel;
- (bool)isRightController:(PanelController *)_panel;
@end

@implementation NCGoToPaletteUTState
@synthesize window;
@synthesize activePanelController;
@synthesize lastFocusedPanel;
@synthesize containsPanel;

- (NCGoToPaletteUTPanel *)targetPanelController
{
    return self.activePanelController ?: self.lastFocusedPanel;
}
- (bool)isLeftController:(PanelController *)_panel
{
    return self.containsPanel && static_cast<id>(_panel) == self.targetPanelController;
}
- (bool)isRightController:(PanelController *) [[maybe_unused]] _panel
{
    return false;
}
@end

// Test-only protocol for the existing private controller; no test entry point in production.
@protocol NCGoToPaletteNavigationUTController <NSObject>
- (instancetype)initWithState:(MainWindowFilePanelState *)_state
                        panel:(PanelController *)_panel
                     snapshot:(palette::Snapshot)_snapshot
               networkManager:(NetworkConnectionsManager &)_network_manager;
- (NCCommandPopoverItem *)itemForEntry:(const palette::Entry &)_entry;
- (void)onLocationChosen:(id)_sender;
@end

namespace {

struct NavigationContext {
    PaletteUTVFSManager manager;
    PaletteUTNetworkManager network;
    NCGoToPaletteUTWindow *window = [[NCGoToPaletteUTWindow alloc] init];
    NCGoToPaletteUTPanel *panel = [[NCGoToPaletteUTPanel alloc] init];
    NCGoToPaletteUTState *state = [[NCGoToPaletteUTState alloc] init];
    id<NCGoToPaletteNavigationUTController> controller;
    palette::Entry entry;
    const std::string path = "/same-name/\xFF/"; // not UTF-8: navigation must retain the original bytes

    NavigationContext()
    {
        [NSApplication sharedApplication];
        window.isVisible = true;
        window.isKeyWindow = true;
        panel->manager = &manager;
        panel->epoch = 41;
        panel.view = [[NCGoToPaletteUTView alloc] init];
        state.window = window;
        state.activePanelController = panel;
        state.containsPanel = true;

        nc::vfs::ListingInput input;
        input.hosts[0] = manager.host;
        input.directories[0] = path;
        const auto listing = VFSListing::Build(std::move(input));
        ListingPromise promise{*listing, [&](const VFSHostPtr &_host) { return manager.TameVFS(_host); }};
        palette::Snapshot snapshot;
        entry = {.destination = promise,
                 .title = @"Folder",
                 .path = @"test://server/same-name/folder/",
                 .source = palette::Source::History};
        snapshot.entries.push_back(entry);
        snapshot.candidates.emplace_back(snapshot.entries[0].title, snapshot.entries[0].path);
        controller =
            [static_cast<id<NCGoToPaletteNavigationUTController>>([NSClassFromString(@"NCPaletteFolderSearch") alloc])
                 initWithState:reinterpret_cast<MainWindowFilePanelState *>(state)
                         panel:reinterpret_cast<PanelController *>(panel)
                      snapshot:std::move(snapshot)
                networkManager:network];
    }

    ~NavigationContext()
    {
        // Ensure weak targets are gone before draining any unexpected completion from an interrupted assertion.
        state.activePanelController = nil;
        state = nil;
        controller = nil;
        static_cast<void>(DrainMainQueue());
        panel->tasks.clear();
        panel->requests.clear();
        panel = nil;
    }

    void Choose() { [controller onLocationChosen:[controller itemForEntry:entry]]; }

    void Restore()
    {
        REQUIRE(panel->tasks.size() == 1);
        auto task = std::move(panel->tasks.front());
        panel->tasks.clear();
        task([] { return false; });
    }
};

} // namespace

TEST_CASE(PREFIX "Selection restores after deferred target check, preserves raw bytes, and skips unavailable host")
{
    SECTION("Available host completes navigation")
    {
        NavigationContext ctx;
        REQUIRE(ctx.controller != nil);
        ctx.Choose();
        CHECK(ctx.panel->tasks.empty());
        CHECK(ctx.manager.restores == 0);
        CHECK(ctx.panel->requests.empty());
        REQUIRE(DrainMainQueue());
        CHECK(ctx.panel->epoch == 42);
        REQUIRE(ctx.panel->tasks.size() == 1);
        ctx.Restore();
        CHECK(ctx.panel->requests.empty()); // restoration completion also goes through the main queue
        REQUIRE(DrainMainQueue());
        CHECK(ctx.manager.restores == 1);
        REQUIRE(ctx.panel->requests.size() == 1);
        const auto &request = ctx.panel->requests.front();
        CHECK(request->RequestedDirectory == ctx.path);
        CHECK(request->VFS == ctx.manager.host);
        CHECK(request->PerformAsynchronous);
        CHECK(request->InitiatedByUser);
        CHECK(static_cast<bool>(request->LoadingResultCallback));
        CHECK(ctx.panel->epoch == 43);
    }

    SECTION("Unavailable promised host never submits a directory change")
    {
        NavigationContext ctx;
        ctx.manager.return_null = true;
        ctx.Choose();
        REQUIRE(DrainMainQueue());
        ctx.Restore();
        REQUIRE(DrainMainQueue());
        CHECK(ctx.manager.restores == 1);
        CHECK(ctx.panel->requests.empty());
    }
}

TEST_CASE(PREFIX "Indexed/typed path navigates directly and falls back to last focused panel")
{
    for( const bool use_last_focused : {false, true} ) {
        CAPTURE(use_last_focused);
        NavigationContext ctx;
        if( use_last_focused ) {
            ctx.state.activePanelController = nil;
            ctx.state.lastFocusedPanel = ctx.panel;
        }
        ctx.entry.destination = nc::vfs::VFSPath(ctx.manager.host, "/unvisited/");
        ctx.Choose();
        CHECK(ctx.panel->requests.empty());
        REQUIRE(DrainMainQueue());
        CHECK(ctx.panel->tasks.empty());
        CHECK(ctx.manager.restores == 0);
        REQUIRE(ctx.panel->requests.size() == 1);
        CHECK(ctx.panel->requests.front()->VFS == ctx.manager.host);
        CHECK(ctx.panel->requests.front()->RequestedDirectory == "/unvisited/");
    }
}

TEST_CASE(PREFIX "Target invalidation blocks both deferred activation and late restoration")
{
    struct Invalidation {
        const char *name;
        void (*apply)(NavigationContext &);
    };
    const std::array<Invalidation, 8> cases = {{
        {.name = "Newer navigation", .apply = [](NavigationContext &_c) { ++_c.panel->epoch; }},
        {.name = "Window closed", .apply = [](NavigationContext &_c) { _c.window.isVisible = false; }},
        {.name = "Another window became key", .apply = [](NavigationContext &_c) { _c.window.isKeyWindow = false; }},
        {.name = "Sheet opened",
         .apply = [](NavigationContext &_c) { _c.window.attachedSheet = [[NSObject alloc] init]; }},
        {.name = "Panel removed", .apply = [](NavigationContext &_c) { _c.state.containsPanel = false; }},
        {.name = "Active panel changed", .apply = [](NavigationContext &_c) { _c.state.activePanelController = nil; }},
        {.name = "Rename began", .apply = [](NavigationContext &_c) { _c.panel.view.isFieldEditorActive = true; }},
        {.name = "State moved to another window",
         .apply = [](NavigationContext &_c) { _c.state.window = [[NCGoToPaletteUTWindow alloc] init]; }},
    }};

    for( const auto &[name, apply] : cases ) {
        CAPTURE(name);
        { // Before deferred activation
            NavigationContext ctx;
            ctx.Choose();
            apply(ctx);
            REQUIRE(DrainMainQueue());
            CHECK(ctx.manager.restores == 0);
            CHECK(ctx.panel->tasks.empty());
            CHECK(ctx.panel->requests.empty());
        }
        { // After restoration, before late main-queue completion
            NavigationContext ctx;
            ctx.Choose();
            REQUIRE(DrainMainQueue());
            ctx.Restore();
            apply(ctx);
            REQUIRE(DrainMainQueue());
            CHECK(ctx.manager.restores == 1);
            CHECK(ctx.panel->requests.empty());
        }
    }
}

TEST_CASE(PREFIX "Loading callback retains the actual epoch token after its request is released")
{
    NavigationContext ctx;
    ctx.Choose();
    REQUIRE(DrainMainQueue());
    ctx.Restore();
    REQUIRE(DrainMainQueue());
    REQUIRE(ctx.panel->requests.size() == 1);
    auto request = ctx.panel->requests.front();
    REQUIRE(request->LoadingResultEpoch);
    CHECK(*request->LoadingResultEpoch == ctx.panel->epoch);
    const std::weak_ptr<uint64_t> token = request->LoadingResultEpoch;
    const std::weak_ptr<DirectoryChangeRequest> weak_request = request;
    const auto callback = request->LoadingResultCallback;

    // A re-submitted request updates its independent epoch token without creating a reference cycle.
    REQUIRE([ctx.panel GoToDirWithContext:request]);
    CHECK(*request->LoadingResultEpoch == ctx.panel->epoch);
    CHECK(*request->LoadingResultEpoch == 44);
    ctx.panel->requests.clear();
    request.reset();
    CHECK(weak_request.expired());
    REQUIRE_FALSE(token.expired());
    CHECK(*token.lock() == 44);
    callback({});
}

TEST_CASE(PREFIX "Async restorers report failed host once and suppress cancelled completions")
{
    SECTION("Promise restorer error and cancellation modes")
    {
        NavigationContext ctx;
        const auto promise = ctx.manager.GetVFSPromiseByPosition(0);
        actions::AsyncVFSPromiseRestorer restorer(reinterpret_cast<PanelController *>(ctx.panel), ctx.manager);
        unsigned succeeded = 0;
        unsigned failed = 0;
        std::optional<nc::Error> error;
        bool cancelled = false;
        unsigned expected_restores = 1;
        unsigned expected_failures = 0;
        SECTION("Null host")
        {
            ctx.manager.return_null = true;
            expected_failures = 1;
        }
        SECTION("Thrown restoration error")
        {
            ctx.manager.throw_error = true;
            expected_failures = 1;
        }
        SECTION("Cancelled before work")
        {
            cancelled = true;
            expected_restores = 0;
        }
        SECTION("Cancelled while restoring")
        {
            ctx.manager.during_restore = [&] { cancelled = true; };
        }
        SECTION("Error after cancellation")
        {
            ctx.manager.throw_error = true;
            ctx.manager.during_restore = [&] { cancelled = true; };
        }
        restorer.Restore(
            promise,
            [&](VFSHostPtr) { ++succeeded; },
            [&](nc::Error _error) {
                ++failed;
                error = std::move(_error);
            });
        REQUIRE(ctx.panel->tasks.size() == 1);
        auto task = std::move(ctx.panel->tasks.front());
        ctx.panel->tasks.clear();
        task([&] { return cancelled; });
        CHECK(ctx.manager.restores == expected_restores);
        CHECK(succeeded == 0);
        CHECK(failed == expected_failures);
        if( expected_failures ) {
            REQUIRE(error);
            CHECK(error->Domain() == nc::Error::POSIX);
            CHECK(error->Code() == EIO);
        }
    }

    SECTION("Cancelled persistent restore never accesses the location")
    {
        NavigationContext ctx;
        actions::AsyncPersistentLocationRestorer restorer(
            reinterpret_cast<PanelController *>(ctx.panel), ctx.manager, ctx.network);
        PersistentLocation location;
        location.path = "/unvisited/";
        unsigned succeeded = 0;
        unsigned failed = 0;
        restorer.Restore(location, [&](VFSHostPtr) { ++succeeded; }, [&](nc::Error) { ++failed; });
        REQUIRE(ctx.panel->tasks.size() == 1);
        auto task = std::move(ctx.panel->tasks.front());
        ctx.panel->tasks.clear();
        task([] { return true; });
        CHECK(ctx.manager.restores == 0);
        CHECK(succeeded == 0);
        CHECK(failed == 0);
    }
}

#undef PREFIX
