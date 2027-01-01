// Copyright (C) 2026 The Das Commander contributors. Subject to GNU General Public License version 3.
#include "Tests.h"
#include <NimbleCommander/Core/ExternalReveal.h>
#include <NimbleCommander/Core/ServicesHandler.h>
#include <NimbleCommander/States/FilePanels/PanelController.h>
#include <Utility/FSEventsFileUpdateImpl.h>
#include <Utility/NativeFSManagerImpl.h>
#include <VFS/Native.h>
#include <fstream>
#include <string>
#include <vector>

#define PREFIX "nc::core::PlanExternalReveal "

using nc::core::ExternalRevealPlan;
using nc::core::ExternalRevealTarget;
using nc::core::ExternalRevealTargetFromConfigValue;
using nc::core::ExternalRevealWindow;
using nc::core::PlanExternalReveal;

TEST_CASE(PREFIX "reads the setting and falls back to a new tab")
{
    CHECK(ExternalRevealTargetFromConfigValue(0) == ExternalRevealTarget::NewTab);
    CHECK(ExternalRevealTargetFromConfigValue(1) == ExternalRevealTarget::CurrentTab);
    CHECK(ExternalRevealTargetFromConfigValue(2) == ExternalRevealTarget::NewWindow);
    CHECK(ExternalRevealTargetFromConfigValue(3) == ExternalRevealTarget::NewTab);
    CHECK(ExternalRevealTargetFromConfigValue(-1) == ExternalRevealTarget::NewTab);
}

TEST_CASE(PREFIX "opens a new tab in the frontmost window by default")
{
    CHECK(PlanExternalReveal(ExternalRevealTarget::NewTab, ExternalRevealWindow::Existing) ==
          ExternalRevealPlan{.use_frontmost_window = true, .open_new_tab = true});
}

TEST_CASE(PREFIX "reuses the current tab when asked to")
{
    CHECK(PlanExternalReveal(ExternalRevealTarget::CurrentTab, ExternalRevealWindow::Existing) ==
          ExternalRevealPlan{.use_frontmost_window = true, .open_new_tab = false});
}

TEST_CASE(PREFIX "opens a new window when asked to, even with a window open")
{
    CHECK(PlanExternalReveal(ExternalRevealTarget::NewWindow, ExternalRevealWindow::Existing) ==
          ExternalRevealPlan{.use_frontmost_window = false, .open_new_tab = false});
}

TEST_CASE(PREFIX "opens one window without an extra tab when no window is open")
{
    for( const auto target :
         {ExternalRevealTarget::NewTab, ExternalRevealTarget::CurrentTab, ExternalRevealTarget::NewWindow} )
        CHECK(PlanExternalReveal(target, ExternalRevealWindow::None) ==
              ExternalRevealPlan{.use_frontmost_window = false, .open_new_tab = false});
}

TEST_CASE(PREFIX "uses the window opened at launch instead of opening a second one")
{
    // The launch window may show the saved tabs, so the request gets a tab of its own there.
    CHECK(PlanExternalReveal(ExternalRevealTarget::NewWindow, ExternalRevealWindow::OpenedAtLaunch) ==
          ExternalRevealPlan{.use_frontmost_window = true, .open_new_tab = true});
    CHECK(PlanExternalReveal(ExternalRevealTarget::NewTab, ExternalRevealWindow::OpenedAtLaunch) ==
          ExternalRevealPlan{.use_frontmost_window = true, .open_new_tab = true});
    CHECK(PlanExternalReveal(ExternalRevealTarget::CurrentTab, ExternalRevealWindow::OpenedAtLaunch) ==
          ExternalRevealPlan{.use_frontmost_window = true, .open_new_tab = false});
}

namespace {

struct ServicesHandlerTestContext {
    TempTestDir tmp;
    nc::utility::FSEventsFileUpdateImpl fsevents;
    nc::utility::NativeFSManagerImpl fs_man;
    std::shared_ptr<nc::vfs::NativeHost> host = std::make_shared<nc::vfs::NativeHost>(fs_man, fsevents);
    std::vector<std::shared_ptr<nc::panel::DirectoryChangeRequest>> requests;
    nc::core::ServicesHandler handler{[this](const auto &_req) { requests.push_back(_req); }, host};
};

std::string NormalizeForCheck(std::string _path)
{
    while( _path.size() > 1 && _path.back() == '/' )
        _path.pop_back();
    return _path;
}

void TouchFile(const std::filesystem::path &_path)
{
    std::ofstream out{_path};
    out << "test";
}

} // namespace

TEST_CASE("nc::core::ServicesHandler OpenFiles opens a single regular directory directly")
{
    ServicesHandlerTestContext ctx;
    const auto subdir = ctx.tmp.directory / "subdir";
    std::filesystem::create_directory(subdir);

    ctx.handler.OpenFiles(@[@(subdir.c_str())]);

    REQUIRE(ctx.requests.size() == 1);
    CHECK(NormalizeForCheck(ctx.requests[0]->RequestedDirectory) == NormalizeForCheck(subdir.native()));
    CHECK(ctx.requests[0]->RequestFocusedEntry.empty());
    CHECK(ctx.requests[0]->RequestSelectedEntries.empty());
}

TEST_CASE("nc::core::ServicesHandler OpenFiles reveals a single regular file in its parent directory")
{
    ServicesHandlerTestContext ctx;
    const auto file = ctx.tmp.directory / "note.txt";
    TouchFile(file);

    ctx.handler.OpenFiles(@[@(file.c_str())]);

    REQUIRE(ctx.requests.size() == 1);
    CHECK(NormalizeForCheck(ctx.requests[0]->RequestedDirectory) == NormalizeForCheck(ctx.tmp.directory.native()));
    CHECK(ctx.requests[0]->RequestFocusedEntry == "note.txt");
    CHECK(ctx.requests[0]->RequestSelectedEntries.empty());
}

TEST_CASE("nc::core::ServicesHandler OpenFiles reveals an app package bundle instead of entering it")
{
    ServicesHandlerTestContext ctx;
    const auto app_bundle = ctx.tmp.directory / "Sample.app";
    std::filesystem::create_directories(app_bundle / "Contents");
    TouchFile(app_bundle / "Contents" / "Info.plist");

    ctx.handler.OpenFiles(@[@(app_bundle.c_str())]);
    ctx.handler.OpenFiles(@[@((app_bundle.native() + "/").c_str())]);

    REQUIRE(ctx.requests.size() == 2);
    for( const auto &req : ctx.requests ) {
        CHECK(NormalizeForCheck(req->RequestedDirectory) == NormalizeForCheck(ctx.tmp.directory.native()));
        CHECK(req->RequestFocusedEntry == "Sample.app");
        CHECK(req->RequestSelectedEntries.empty());
    }
}

TEST_CASE("nc::core::ServicesHandler OpenFiles selects multiple files in the first file's directory")
{
    ServicesHandlerTestContext ctx;
    const auto file_a = ctx.tmp.directory / "a.txt";
    const auto file_b = ctx.tmp.directory / "b.txt";
    const auto subdir = ctx.tmp.directory / "sub";
    const auto file_c = subdir / "c.txt";
    std::filesystem::create_directory(subdir);
    TouchFile(file_a);
    TouchFile(file_b);
    TouchFile(file_c);

    ctx.handler.OpenFiles(@[@(file_a.c_str()), @(file_b.c_str()), @(file_c.c_str())]);

    REQUIRE(ctx.requests.size() == 1);
    CHECK(NormalizeForCheck(ctx.requests[0]->RequestedDirectory) == NormalizeForCheck(ctx.tmp.directory.native()));
    CHECK(ctx.requests[0]->RequestFocusedEntry == "a.txt");
    CHECK(ctx.requests[0]->RequestSelectedEntries == std::vector<std::string>{"a.txt", "b.txt"});
}

TEST_CASE("nc::core::ServicesHandler RevealFiles reveals a folder with or without trailing slash and handles root")
{
    ServicesHandlerTestContext ctx;
    const auto subdir = ctx.tmp.directory / "subdir";
    std::filesystem::create_directory(subdir);

    ctx.handler.RevealFiles(@[@((subdir.native() + "/").c_str())]);
    REQUIRE(ctx.requests.size() == 1);
    CHECK(NormalizeForCheck(ctx.requests[0]->RequestedDirectory) == NormalizeForCheck(ctx.tmp.directory.native()));
    CHECK(ctx.requests[0]->RequestFocusedEntry == "subdir");
    CHECK(ctx.requests[0]->RequestSelectedEntries.empty());

    ctx.handler.RevealFiles(@[@"/"]);
    REQUIRE(ctx.requests.size() == 2);
    CHECK(ctx.requests[1]->RequestedDirectory == "/");
    CHECK(ctx.requests[1]->RequestFocusedEntry.empty());
}

TEST_CASE("nc::core::ServicesHandler ignores non-file, empty, and remote-host pasteboard URLs without throwing")
{
    ServicesHandlerTestContext ctx;
    const auto subdir = ctx.tmp.directory / "svc_dir";
    std::filesystem::create_directory(subdir);
    const auto file = ctx.tmp.directory / "svc_file.txt";
    TouchFile(file);

    NSPasteboard *const pb = [NSPasteboard pasteboardWithUniqueName];
    REQUIRE(pb != nil);
    struct ReleasePB {
        NSPasteboard *pb;
        ~ReleasePB() { [pb releaseGlobally]; }
    } pb_guard{pb};

    auto make_item = [](NSString *_url_str) {
        NSPasteboardItem *const item = [[NSPasteboardItem alloc] init];
        [item setString:_url_str forType:NSPasteboardTypeFileURL];
        return item;
    };

    [pb clearContents];
    REQUIRE([pb writeObjects:@[
        make_item(@"http://example.com/not-a-file"),
        make_item(@"file://"),
        make_item(@"file://remotehost.example/tmp/foo"),
    ]]);
    CHECK_NOTHROW(ctx.handler.OpenFolder(pb, nil, nullptr));
    CHECK_NOTHROW(ctx.handler.RevealItem(pb, nil, nullptr));
    CHECK(ctx.requests.empty());

    NSURL *const dir_url = [NSURL fileURLWithPath:@(subdir.c_str()) isDirectory:YES];
    NSURLComponents *const dir_comps = [NSURLComponents componentsWithURL:dir_url resolvingAgainstBaseURL:NO];
    REQUIRE(dir_comps != nil);
    dir_comps.host = @"LOCALHOST";
    NSString *const localhost_dir = dir_comps.URL.absoluteString;
    REQUIRE(localhost_dir != nil);
    [pb clearContents];
    REQUIRE([pb writeObjects:@[
        make_item(@"http://example.com/skip-me"),
        make_item(localhost_dir),
    ]]);
    CHECK_NOTHROW(ctx.handler.OpenFolder(pb, nil, nullptr));
    REQUIRE(ctx.requests.size() == 1);
    CHECK(NormalizeForCheck(ctx.requests[0]->RequestedDirectory) == NormalizeForCheck(subdir.native()));

    NSURL *const file_url = [NSURL fileURLWithPath:@(file.c_str()) isDirectory:NO];
    [pb clearContents];
    REQUIRE([pb writeObjects:@[
        make_item(@"file://"),
        make_item(file_url.absoluteString),
    ]]);
    CHECK_NOTHROW(ctx.handler.RevealItem(pb, nil, nullptr));
    REQUIRE(ctx.requests.size() == 2);
    CHECK(NormalizeForCheck(ctx.requests[1]->RequestedDirectory) == NormalizeForCheck(ctx.tmp.directory.native()));
    CHECK(ctx.requests[1]->RequestFocusedEntry == "svc_file.txt");
}
