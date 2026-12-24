// Copyright (C) 2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#include "Tests.h"
#include <Config/ConfigImpl.h>
#include <Config/NonPersistentOverwritesStorage.h>
#include <NimbleCommander/States/FilePanels/Views/QuickLookOverlay.h>
#include <NimbleCommander/States/FilePanels/Views/QuickLookPanel.h>
#include <NimbleCommander/States/FilePanels/Views/QuickLookPreviewCoordinator.h>
#include <NimbleCommander/States/FilePanels/Views/QuickLookVFSBridge.h>
#include <Utility/FSEventsFileUpdateImpl.h>
#include <Utility/NativeFSManagerImpl.h>
#include <Utility/TemporaryFileStorageImpl.h>
#include <VFS/Native.h>
#include <sys/stat.h>

#define PREFIX "NCQuickLookPreviewCoordinator "

namespace {

struct Fixture {
    Fixture()
        : storage(tmp.directory.native(), "ut"), bridge(storage),
          native_host(std::make_shared<nc::vfs::NativeHost>(fs_man, fsevents))
    {
    }

    TempTestDir tmp;
    nc::utility::FSEventsFileUpdateImpl fsevents;
    nc::utility::NativeFSManagerImpl fs_man;
    nc::utility::TemporaryFileStorageImpl storage;
    nc::panel::QuickLookVFSBridge bridge;
    std::shared_ptr<nc::vfs::NativeHost> native_host;
};

} // namespace

TEST_CASE(PREFIX "Hazardous extension matching and wildcard reset tracking")
{
    Fixture f;
    NCQuickLookPreviewCoordinator *const coord = [[NCQuickLookPreviewCoordinator alloc] initWithBridge:f.bridge
                                                                               hazardousExtensionsList:"pdf, psd"];
    REQUIRE(coord != nil);
    CHECK([coord isHazardousPath:"/tmp/doc.pdf"]);
    CHECK([coord isHazardousPath:"/tmp/image.PSD"]);
    CHECK(![coord isHazardousPath:"/tmp/notes.txt"]);

    CHECK(![coord consumeHazardousResetNeeded]);
    [coord markPreviewCommittedAtPath:"/tmp/doc.pdf"];
    CHECK(coord.currentPreviewIsHazardous);
    CHECK([coord consumeHazardousResetNeeded]);
    CHECK(![coord consumeHazardousResetNeeded]);

    NCQuickLookPreviewCoordinator *const wildcard = [[NCQuickLookPreviewCoordinator alloc] initWithBridge:f.bridge
                                                                                  hazardousExtensionsList:"*"];
    CHECK([wildcard isHazardousPath:"/tmp/anything.txt"]);
    CHECK([wildcard isHazardousPath:"/tmp/noext"]);
}

TEST_CASE(PREFIX "SF_DATALESS fast path reports cloud-only file immediately")
{
    Fixture f;
    NCQuickLookPreviewCoordinator *const coord = [[NCQuickLookPreviewCoordinator alloc] initWithBridge:f.bridge
                                                                               hazardousExtensionsList:""];
    __block bool called = false;
    __block NCQuickLookPreviewOutcome outcome = NCQuickLookPreviewOutcome::Unavailable;
    __block NSURL *received_url = nil;

    const bool started = [coord resolvePreviewForPath:"/tmp/cloud.pdf"
                                                 host:f.native_host
                                            unixFlags:SF_DATALESS
                                             hasFlags:true
                                             debounce:false
                                           completion:^(NCQuickLookPreviewOutcome _out, NSURL *_url) {
                                             called = true;
                                             outcome = _out;
                                             received_url = _url;
                                           }];
    CHECK(started);
    CHECK(called);
    CHECK(outcome == NCQuickLookPreviewOutcome::DatalessCloudFile);
    CHECK(received_url == nil);
}

TEST_CASE(PREFIX "Rapid scrub detection and ticket invalidation")
{
    Fixture f;
    NCQuickLookPreviewCoordinator *const coord = [[NCQuickLookPreviewCoordinator alloc] initWithBridge:f.bridge
                                                                               hazardousExtensionsList:""];
    CHECK(![coord notePreviewSwitchAndCheckRapidScrub]);
    CHECK([coord notePreviewSwitchAndCheckRapidScrub]);

    const uint64_t t1 = [coord beginExternalRequestForPath:"/tmp/a.txt" host:f.native_host];
    const uint64_t t2 = [coord beginExternalRequestForPath:"/tmp/b.txt" host:f.native_host];
    CHECK(t2 > t1);
    CHECK(coord.currentTicket == t2);

    [coord clear];
    CHECK(coord.currentTicket > t2);

    [coord close];
    CHECK(coord.isClosed);
    CHECK(![coord resolvePreviewForPath:"/tmp/c.txt"
                                   host:f.native_host
                              unixFlags:0
                               hasFlags:true
                               debounce:false
                             completion:^(NCQuickLookPreviewOutcome, NSURL *){
                             }]);
}

TEST_CASE(PREFIX "Unmount callback fires only when active native path is under mount")
{
    Fixture f;
    NCQuickLookPreviewCoordinator *const coord = [[NCQuickLookPreviewCoordinator alloc] initWithBridge:f.bridge
                                                                               hazardousExtensionsList:""];
    __block int cleared_count = 0;
    coord.onUnmountClear = ^{
      ++cleared_count;
    };

    [coord beginExternalRequestForPath:"/Volumes/USB/photo.jpg" host:f.native_host];
    [coord releaseIfUnderMount:"/Volumes/USB2"];
    CHECK(cleared_count == 0);

    [coord releaseIfUnderMount:"/Volumes/USB"];
    CHECK(cleared_count == 1);
}

@interface NCPanelQLOverlay (FloatingPreviewTestAccess)
- (void)teardownOverlay;
@end

TEST_CASE("NCPanelQLPanelAdaptor floating window hosts NCPanelQLOverlay and manages lifecycle")
{
    Fixture f;
    nc::config::ConfigImpl config("{}", std::make_shared<nc::config::NonPersistentOverwritesStorage>(""));
    NCPanelQLPanelAdaptor *const adaptor = [[NCPanelQLPanelAdaptor alloc] initWithBridge:f.bridge config:config];
    NSObject *const owner1 = [[NSObject alloc] init];
    NSObject *const owner2 = [[NSObject alloc] init];

    [adaptor showForOwner:owner1 parentWindow:nil];
    CHECK(adaptor.isVisible);
    CHECK(adaptor.owner == owner1);

    NSPanel *const panel = [adaptor valueForKey:@"m_Panel"];
    NCPanelQLOverlay *const old_overlay = [adaptor valueForKey:@"m_Overlay"];
    REQUIRE(panel != nil);
    REQUIRE(old_overlay != nil);
    CHECK([panel isKindOfClass:NSPanel.class]);
    CHECK(panel.floatingPanel);
    CHECK(panel.hidesOnDeactivate);
    CHECK(!panel.releasedWhenClosed);
    CHECK([old_overlay isKindOfClass:NCPanelQLOverlay.class]);
    CHECK(old_overlay.superview == panel.contentView);

    [adaptor previewVFSItem:nc::vfs::VFSPath{f.native_host, "/tmp/demo_report.pdf"} forPanel:nil];
    CHECK([panel.title isEqualToString:@"demo_report.pdf"]);

    [adaptor closeIfOwnedBy:owner2];
    CHECK(adaptor.isVisible);
    CHECK(adaptor.owner == owner1);

    [adaptor closeIfOwnedBy:owner1];
    CHECK(!adaptor.isVisible);
    CHECK(adaptor.owner == nil);
    CHECK([adaptor valueForKey:@"m_Overlay"] == nil);

    [adaptor showForOwner:owner2 parentWindow:nil];
    NCPanelQLOverlay *const new_overlay = [adaptor valueForKey:@"m_Overlay"];
    REQUIRE(new_overlay != nil);
    CHECK(new_overlay != old_overlay);
    CHECK(adaptor.isVisible);
    CHECK(adaptor.owner == owner2);

    [adaptor close];
    CHECK(!adaptor.isVisible);
}

TEST_CASE("NCPanelQLOverlay floating callbacks handle cancelOperation and Tab key")
{
    Fixture f;
    nc::config::ConfigImpl config("{}", std::make_shared<nc::config::NonPersistentOverwritesStorage>(""));
    NCPanelQLOverlay *const overlay = [[NCPanelQLOverlay alloc] initWithFrame:NSMakeRect(0, 0, 320, 240)
                                                                       bridge:f.bridge
                                                                       config:config];
    __block int close_calls = 0;
    __block int focus_calls = 0;
    overlay.onCloseRequested = ^{
      ++close_calls;
    };
    overlay.onReturnFocusRequested = ^{
      ++focus_calls;
    };

    [overlay cancelOperation:nil];
    CHECK(close_calls == 1);
    CHECK(focus_calls == 0);

    NSEvent *const tab_event = [NSEvent keyEventWithType:NSEventTypeKeyDown
                                                location:NSZeroPoint
                                           modifierFlags:0
                                               timestamp:0
                                            windowNumber:0
                                                 context:nil
                                              characters:@"\t"
                             charactersIgnoringModifiers:@"\t"
                                               isARepeat:NO
                                                 keyCode:48];
    [overlay keyDown:tab_event];
    CHECK(close_calls == 1);
    CHECK(focus_calls == 1);

    [overlay teardownOverlay];
    CHECK(overlay.onCloseRequested == nil);
    CHECK(overlay.onReturnFocusRequested == nil);
}
