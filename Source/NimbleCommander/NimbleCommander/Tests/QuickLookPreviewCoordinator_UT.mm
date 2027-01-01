// Copyright (C) 2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#include "Tests.h"
#include <Config/ConfigImpl.h>
#include <Config/NonPersistentOverwritesStorage.h>
#include <NimbleCommander/Core/ActionsShortcutsManager.h>
#include <NimbleCommander/Core/Theming/ThemesManager.h>
#include <NimbleCommander/States/FilePanels/Actions/DefaultAction.h>
#include <NimbleCommander/States/FilePanels/Gallery/PanelGalleryCentralView.h>
#include <NimbleCommander/States/FilePanels/PanelControllerActionsDispatcher.h>
#include <NimbleCommander/States/FilePanels/Views/QuickLookOverlay.h>
#include <NimbleCommander/States/FilePanels/Views/QuickLookPanel.h>
#include <NimbleCommander/States/FilePanels/Views/QuickLookPreviewCoordinator.h>
#include <NimbleCommander/States/FilePanels/Views/QuickLookVFSBridge.h>
#include <NimbleCommander/States/InternalViewer/MainWindowInternalViewerState.h>
#include <Panel/PanelData.h>
#include <Utility/ActionsShortcutsManager.h>
#include <Utility/FSEventsFileUpdateImpl.h>
#include <Utility/NativeFSManagerImpl.h>
#include <Utility/ObjCpp.h>
#include <Utility/TemporaryFileStorageImpl.h>
#include <Utility/UTIImpl.h>
#include <VFS/Native.h>
#include <VFS/VFSGenericMemReadOnlyFile.h>
#include <VFS/VFSListingInput.h>
#include <Viewer/Highlighting/SettingsStorage.h>
#include <Viewer/History.h>
#include <Viewer/Theme.h>
#include <Viewer/ViewerSearchView.h>
#include <Viewer/ViewerView.h>
#include <Viewer/ViewerViewController.h>
#include <Quartz/Quartz.h>
#include <chrono>
#include <dirent.h>
#include <filesystem>
#include <fstream>
#include <sys/stat.h>
#include <thread>

#define PREFIX "NCQuickLookPreviewCoordinator "

namespace {

struct Fixture {
    Fixture()
        : storage(tmp.directory.native(), "ut"), bridge(storage),
          native_host(std::make_shared<nc::vfs::NativeHost>(fs_man, fsevents))
    {
        EnsureCurrentTheme();
    }

    ~Fixture()
    {
        // Wait for any in-flight background worker holding a temporary lock on native_host
        // before tearing down fs_man / fsevents.
        const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds{2};
        while( native_host.use_count() > 1 && std::chrono::steady_clock::now() < deadline )
            std::this_thread::yield();
    }

    static void EnsureCurrentTheme()
    {
        static const bool init = [] {
            static constexpr auto kJson =
                R"({"current":"Light","themes":{"themes_v1":[{"themeName":"Light","themeAppearance":"light"}]}})";
            [[clang::no_destroy]] static nc::config::ConfigImpl cfg{
                kJson, std::make_shared<nc::config::NonPersistentOverwritesStorage>("")};
            [[clang::no_destroy]] static nc::ThemesManager mgr{cfg, "current", "themes", true};
            (void)mgr;
            return true;
        }();
        (void)init;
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

TEST_CASE(PREFIX "Unmount callback splits All vs DisplayedOnly and preserves unrelated pending requests")
{
    Fixture f;
    NCQuickLookPreviewCoordinator *const coord = [[NCQuickLookPreviewCoordinator alloc] initWithBridge:f.bridge
                                                                               hazardousExtensionsList:"pdf"];
    __block int cleared_count = 0;
    __block NCQuickLookMountRelease last_release = NCQuickLookMountRelease::None;
    coord.onUnmountClear = ^(NCQuickLookMountRelease _release) {
      ++cleared_count;
      last_release = _release;
    };

    [coord beginExternalRequestForPath:"/Volumes/USB/photo.jpg" host:f.native_host];
    CHECK([coord releaseIfUnderMount:"/Volumes/USB2"] == NCQuickLookMountRelease::None);
    CHECK(cleared_count == 0);

    const uint64_t t_usb = coord.currentTicket;
    CHECK([coord releaseIfUnderMount:"/Volumes/USB"] == NCQuickLookMountRelease::All);
    CHECK(cleared_count == 1);
    CHECK(last_release == NCQuickLookMountRelease::All);
    CHECK(coord.currentTicket > t_usb);

    // Commit a displayed native preview on /Volumes/USB, then start an unrelated pending request on /tmp.
    __block bool resolved = false;
    REQUIRE([coord resolvePreviewForPath:"/Volumes/USB/doc.pdf"
                                    host:f.native_host
                               unixFlags:0
                                hasFlags:true
                                debounce:false
                              completion:^(NCQuickLookPreviewOutcome _out, NSURL *_url) {
                                resolved = (_out == NCQuickLookPreviewOutcome::ReadyNativeURL && _url != nil);
                              }]);
    REQUIRE(resolved);
    [coord markPreviewCommittedAtPath:"/Volumes/USB/doc.pdf"];
    REQUIRE(coord.currentPreviewIsHazardous);

    const uint64_t unrelated_ticket = [coord beginExternalRequestForPath:"/tmp/local.txt" host:f.native_host];

    // Unmounting /Volumes/USB must release only the displayed preview and leave the unrelated pending ticket intact.
    CHECK([coord releaseIfUnderMount:"/Volumes/USB"] == NCQuickLookMountRelease::DisplayedOnly);
    CHECK(cleared_count == 2);
    CHECK(last_release == NCQuickLookMountRelease::DisplayedOnly);
    CHECK(coord.currentTicket == unrelated_ticket);
    CHECK_FALSE(coord.currentPreviewIsHazardous);

    // A second unmount notification for /Volumes/USB is now a no-op.
    CHECK([coord releaseIfUnderMount:"/Volumes/USB"] == NCQuickLookMountRelease::None);
    CHECK(cleared_count == 2);

    // Unmounting /tmp cancels the pending request via All.
    CHECK([coord releaseIfUnderMount:"/tmp"] == NCQuickLookMountRelease::All);
    CHECK(cleared_count == 3);
    CHECK(last_release == NCQuickLookMountRelease::All);
    CHECK(coord.currentTicket > unrelated_ticket);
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

    NSPanel *const floating_panel = [adaptor valueForKey:@"m_Panel"];
    REQUIRE(floating_panel != nil);
    NSMenuItem *const mini_item = [[NSMenuItem alloc] initWithTitle:@"Minimize"
                                                             action:@selector(performMiniaturize:)
                                                      keyEquivalent:@""];
    NSMenuItem *const view_item = [[NSMenuItem alloc] initWithTitle:@"View"
                                                             action:@selector(OnFileViewCommand:)
                                                      keyEquivalent:@""];
    CHECK_FALSE([floating_panel validateMenuItem:mini_item]);
    CHECK([floating_panel validateMenuItem:view_item]);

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

namespace {

struct QLStubTheme : nc::viewer::Theme {
    [[nodiscard]] NSFont *Font() const override { return [NSFont fontWithName:@"Menlo-Regular" size:13.]; }
    [[nodiscard]] NSColor *OverlayColor() const override { return NSColor.blackColor; }
    [[nodiscard]] NSColor *TextColor() const override { return NSColor.blackColor; }
    [[nodiscard]] NSColor *TextSyntaxCommentColor() const override { return NSColor.blackColor; }
    [[nodiscard]] NSColor *TextSyntaxPreprocessorColor() const override { return NSColor.blackColor; }
    [[nodiscard]] NSColor *TextSyntaxKeywordColor() const override { return NSColor.blackColor; }
    [[nodiscard]] NSColor *TextSyntaxOperatorColor() const override { return NSColor.blackColor; }
    [[nodiscard]] NSColor *TextSyntaxIdentifierColor() const override { return NSColor.blackColor; }
    [[nodiscard]] NSColor *TextSyntaxNumberColor() const override { return NSColor.blackColor; }
    [[nodiscard]] NSColor *TextSyntaxStringColor() const override { return NSColor.blackColor; }
    [[nodiscard]] NSColor *ViewerSelectionColor() const override { return NSColor.blackColor; }
    [[nodiscard]] NSColor *ViewerBackgroundColor() const override { return NSColor.blackColor; }
    void ObserveChanges(std::function<void()>) override {}
};

class QLStubHighlightingSettings final : public nc::viewer::hl::SettingsStorage
{
public:
    std::optional<std::string> Language(std::string_view) override { return {}; }
    std::vector<std::string> List() override { return {}; }
    std::shared_ptr<const std::string> Settings(std::string_view) override { return nullptr; }
};

class QLStubShortcutsManager final : public nc::utility::ActionsShortcutsManager
{
public:
    Shortcut show_preview_shortcut{" "};

    std::optional<int> TagFromAction(std::string_view _action) const noexcept override
    {
        if( _action == "menu.file.enter" )
            return 11010;
        if( _action == "menu.file.open" )
            return 11020;
        if( _action == "menu.file.close" )
            return 11040;
        if( _action == "panel.go_root" )
            return 100090;
        if( _action == "panel.go_home" )
            return 100100;
        if( _action == "panel.show_preview" )
            return 100110;
        if( _action == "panel.go_into_enclosing_folder" )
            return 100120;
        if( _action == "panel.go_into_folder" )
            return 100130;
        if( _action == "panel.show_context_menu" )
            return 100180;
        if( _action == "panel.open_with_palette" )
            return 100190;
        if( _action == "viewer.toggle_text" )
            return 101000;
        if( _action == "viewer.toggle_hex" )
            return 101001;
        if( _action == "viewer.toggle_preview" )
            return 101002;
        if( _action == "viewer.show_goto" )
            return 101004;
        if( _action == "viewer.refresh" )
            return 101005;
        if( _action == "viewer.toggle_archive" )
            return 101006;
        return std::nullopt;
    }

    std::optional<std::string_view> ActionFromTag(int _tag) const noexcept override
    {
        switch( _tag ) {
            case 11040:
                return "menu.file.close";
            case 100110:
                return "panel.show_preview";
            case 101000:
                return "viewer.toggle_text";
            case 101001:
                return "viewer.toggle_hex";
            case 101002:
                return "viewer.toggle_preview";
            case 101004:
                return "viewer.show_goto";
            case 101005:
                return "viewer.refresh";
            case 101006:
                return "viewer.toggle_archive";
            default:
                return std::nullopt;
        }
    }

    std::optional<Shortcuts> ShortcutsFromAction(std::string_view _action) const noexcept override
    {
        if( _action == "panel.show_preview" )
            return Shortcuts{show_preview_shortcut};
        if( _action == "viewer.toggle_text" )
            return Shortcuts{Shortcut{"⌘1"}};
        if( _action == "viewer.toggle_hex" )
            return Shortcuts{Shortcut{"⌘2"}};
        if( _action == "viewer.toggle_preview" )
            return Shortcuts{Shortcut{"⌘3"}};
        if( _action == "viewer.show_goto" )
            return Shortcuts{Shortcut{"⌘l"}};
        if( _action == "viewer.refresh" )
            return Shortcuts{Shortcut{"⌘r"}};
        if( _action == "viewer.toggle_archive" )
            return Shortcuts{Shortcut{"⌘4"}};
        return std::nullopt;
    }

    std::optional<Shortcuts> ShortcutsFromTag(int _tag) const noexcept override
    {
        const auto action = ActionFromTag(_tag);
        return action ? ShortcutsFromAction(*action) : std::nullopt;
    }

    std::optional<Shortcuts> DefaultShortcutsFromTag(int _tag) const noexcept override
    {
        return ShortcutsFromTag(_tag);
    }

    std::optional<ActionTags> ActionTagsFromShortcut(Shortcut _sc, std::string_view) const noexcept override
    {
        ActionTags matched;
        for( const int tag : {100110, 101000, 101001, 101002, 101004, 101005, 101006} ) {
            const auto shortcuts = ShortcutsFromTag(tag);
            if( shortcuts && std::ranges::find(*shortcuts, _sc) != shortcuts->end() )
                matched.push_back(tag);
        }
        if( matched.empty() )
            return std::nullopt;
        return matched;
    }

    std::optional<int>
    FirstOfActionTagsFromShortcut(std::span<const int> _of_tags, Shortcut _sc, std::string_view) const noexcept override
    {
        for( const int tag : _of_tags ) {
            const auto shortcuts = ShortcutsFromTag(tag);
            if( shortcuts && std::ranges::find(*shortcuts, _sc) != shortcuts->end() )
                return tag;
        }
        return std::nullopt;
    }

    std::vector<std::pair<std::string, int>> AllShortcuts() const override { return {}; }
    void RevertToDefaults() override {}
    bool SetShortcutOverride(std::string_view, Shortcut) override { return false; }
    bool SetShortcutsOverride(std::string_view, std::span<const Shortcut>) override { return false; }
    ObservationTicket ObserveChanges(std::function<void()>) const override { return {}; }
};

std::shared_ptr<nc::vfs::FileWindow> MakeQLTestFileWindow(std::string_view _bytes)
{
    auto file = std::make_shared<nc::vfs::GenericMemReadOnlyFile>("/doc.txt", VFSHost::DummyHost(), _bytes);
    REQUIRE(file->Open(nc::vfs::Flags::OF_Read));
    return std::make_shared<nc::vfs::FileWindow>(file);
}

VFSListingItem MakeQLTestItem(const VFSHostPtr &_host, std::string _dir, std::string _name, bool _is_dir)
{
    nc::vfs::ListingInput input;
    input.hosts[0] = _host;
    input.directories[0] = std::move(_dir);
    input.filenames.push_back(std::move(_name));
    input.unix_modes.push_back(_is_dir ? (S_IFDIR | 0755) : (S_IFREG | 0644));
    input.unix_types.push_back(_is_dir ? DT_DIR : DT_REG);
    input.sizes.reset(nc::base::variable_container<>::type::dense);
    input.sizes.insert(0, 0);
    return VFSListing::Build(std::move(input))->Item(0);
}

} // namespace

@interface MainWindowInternalViewerState (TestCloseAccess)
- (IBAction)performClose:(id)_sender;
@end

@interface NCMockViewerWindowDelegate : NSObject <NSWindowDelegate>
@property(nonatomic) int resignCount;
@property(nonatomic) int windowCloseCount;
@end
@implementation NCMockViewerWindowDelegate
@synthesize resignCount = _resignCount;
@synthesize windowCloseCount = _windowCloseCount;
- (void)ResignAsWindowState:(id) [[maybe_unused]] _state
{
    ++self.resignCount;
}
- (void)windowWillClose:(NSNotification *) [[maybe_unused]] _note
{
    ++self.windowCloseCount;
}
@end

TEST_CASE("MainWindowInternalViewerState Cmd+W closes viewer instead of window and Esc dismisses search first")
{
    Fixture f;
    nc::config::ConfigImpl config("{}", std::make_shared<nc::config::NonPersistentOverwritesStorage>(""));
    nc::viewer::History history(config, config, "");
    QLStubHighlightingSettings hl;
    QLStubShortcutsManager shortcuts;

    NCViewerViewController *const ctrl = [[NCViewerViewController alloc] initWithHistory:history
                                                                                  config:config
                                                                               shortcuts:shortcuts];
    MainWindowInternalViewerState *const state = [[MainWindowInternalViewerState alloc]
                  initWithFrame:NSMakeRect(0, 0, 400, 300)
                  viewerFactory:[&](NSRect rc) {
                      return [[NCViewerView alloc] initWithFrame:rc
                                                     tempStorage:f.storage
                                                          config:config
                                                           theme:std::make_unique<QLStubTheme>()
                                            highlightingSettings:hl];
                  }
                     controller:ctrl
        actionsShortcutsManager:shortcuts];

    NSWindow *const win = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 400, 300)
                                                      styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable
                                                        backing:NSBackingStoreBuffered
                                                          defer:false];
    NCMockViewerWindowDelegate *const delegate = [[NCMockViewerWindowDelegate alloc] init];
    win.delegate = delegate;
    win.contentView = state;
    [ctrl.view setKnownFile:MakeQLTestFileWindow("hello viewer")
                   encoding:nc::utility::Encoding::ENCODING_UTF8
                       mode:nc::viewer::ViewMode::Text
                   language:std::nullopt];

    NSMenuItem *const close_item = [[NSMenuItem alloc] initWithTitle:@"Close"
                                                              action:@selector(performClose:)
                                                       keyEquivalent:@"w"];
    close_item.tag = 11040;
    CHECK([state validateMenuItem:close_item]);
    CHECK([close_item.title isEqualToString:@"Close Viewer"]);

    // First Esc hides search bar without resigning viewer state.
    ctrl.view.searchView.hidden = false;
    [state cancelOperation:nil];
    CHECK(ctrl.view.searchView.hidden);
    CHECK(delegate.resignCount == 0);

    // Cmd+W closes viewer immediately (even if search bar is open) and does NOT close host NSWindow.
    ctrl.view.searchView.hidden = false;
    [state performClose:nil];
    CHECK(delegate.resignCount == 1);
    CHECK(delegate.windowCloseCount == 0);

    // Second Esc (with search bar hidden) resigns viewer state.
    [state cancelOperation:nil];
    CHECK(delegate.resignCount == 2);
}

TEST_CASE("MainWindowInternalViewerState keeps first responder across Preview and Archive mode switches")
{
    Fixture f;
    nc::config::ConfigImpl config("{}", std::make_shared<nc::config::NonPersistentOverwritesStorage>(""));
    nc::viewer::History history(config, config, "");
    QLStubHighlightingSettings hl;
    QLStubShortcutsManager shortcuts;

    NCViewerViewController *const ctrl = [[NCViewerViewController alloc] initWithHistory:history
                                                                                  config:config
                                                                               shortcuts:shortcuts];
    MainWindowInternalViewerState *const state = [[MainWindowInternalViewerState alloc]
                  initWithFrame:NSMakeRect(0, 0, 400, 300)
                  viewerFactory:[&](NSRect rc) {
                      return [[NCViewerView alloc] initWithFrame:rc
                                                     tempStorage:f.storage
                                                          config:config
                                                           theme:std::make_unique<QLStubTheme>()
                                            highlightingSettings:hl];
                  }
                     controller:ctrl
        actionsShortcutsManager:shortcuts];

    NSWindow *const win = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 400, 300)
                                                      styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable
                                                        backing:NSBackingStoreBuffered
                                                          defer:false];
    win.releasedWhenClosed = false;
    NCMockViewerWindowDelegate *const delegate = [[NCMockViewerWindowDelegate alloc] init];
    win.delegate = delegate;
    win.contentView = state;
    [ctrl.view setKnownFile:MakeQLTestFileWindow("hello viewer")
                   encoding:nc::utility::Encoding::ENCODING_UTF8
                       mode:nc::viewer::ViewMode::Text
                   language:std::nullopt];

    REQUIRE([win makeFirstResponder:ctrl.view.keyboardResponder]);
    ctrl.view.mode = nc::viewer::ViewMode::Preview;
    CHECK(win.firstResponder != win);

    ctrl.view.mode = nc::viewer::ViewMode::Text;
    CHECK(win.firstResponder == ctrl.view.keyboardResponder);

    ctrl.view.mode = nc::viewer::ViewMode::Archive;
    CHECK(win.firstResponder == ctrl.view.keyboardResponder);
    ctrl.view.mode = nc::viewer::ViewMode::Text;
    CHECK(win.firstResponder == ctrl.view.keyboardResponder);

    // Esc in Preview mode closes the viewer.
    ctrl.view.mode = nc::viewer::ViewMode::Preview;
    CHECK(win.firstResponder != win);
    CHECK([win.firstResponder tryToPerform:@selector(cancelOperation:) with:nil]);
    CHECK(delegate.resignCount == 1);

    // Cmd+W in Text mode closes the viewer (reload first because closeViewer cleared the controller).
    [ctrl.view setKnownFile:MakeQLTestFileWindow("hello viewer")
                   encoding:nc::utility::Encoding::ENCODING_UTF8
                       mode:nc::viewer::ViewMode::Text
                   language:std::nullopt];
    REQUIRE([win makeFirstResponder:ctrl.view.keyboardResponder]);
    CHECK([win.firstResponder tryToPerform:@selector(performClose:) with:nil]);
    CHECK(delegate.resignCount == 2);
    [win close];
}

@interface NSPanel (TestQLShortcutsAccess)
- (void)setActionsShortcutsManager:(const nc::utility::ActionsShortcutsManager *)_mgr;
@end

TEST_CASE("NCFloatingPreviewPanel handles live show_preview shortcut, Cmd+Y, and Cmd+1..4 in Preview mode")
{
    Fixture f;
    nc::config::ConfigImpl config("{}", std::make_shared<nc::config::NonPersistentOverwritesStorage>(""));
    nc::viewer::History history(config, config, "");
    QLStubHighlightingSettings hl;
    QLStubShortcutsManager shortcuts;
    shortcuts.show_preview_shortcut = nc::utility::ActionShortcut{"⌥ "};

    NCPanelQLPanelAdaptor *const adaptor = [[NCPanelQLPanelAdaptor alloc] initWithBridge:f.bridge config:config];
    NSObject *const owner = [[NSObject alloc] init];
    [adaptor showForOwner:owner parentWindow:nil];
    NSPanel *const panel = [adaptor valueForKey:@"m_Panel"];
    NCPanelQLOverlay *const overlay = [adaptor valueForKey:@"m_Overlay"];
    REQUIRE(panel != nil);
    REQUIRE(overlay != nil);
    [panel setActionsShortcutsManager:&shortcuts];

    // Wire a viewer controller like finishOpeningViewer: does for the floating panel.
    NCViewerViewController *const ctrl = [[NCViewerViewController alloc] initWithHistory:history
                                                                                  config:config
                                                                               shortcuts:shortcuts];
    NCViewerView *const view = [[NCViewerView alloc] initWithFrame:overlay.bounds
                                                       tempStorage:f.storage
                                                            config:config
                                                             theme:std::make_unique<QLStubTheme>()
                                              highlightingSettings:hl];
    view.hotkeyDelegate = ctrl;
    [overlay addSubview:view];
    ctrl.view = view;
    [overlay setValue:ctrl forKey:@"m_Viewer"];
    [overlay setValue:panel forKey:@"m_ViewerResponderWindow"];
    ctrl.nextResponder = panel.nextResponder;
    panel.nextResponder = ctrl;
    [view setKnownFile:MakeQLTestFileWindow("preview test")
              encoding:nc::utility::Encoding::ENCODING_UTF8
                  mode:nc::viewer::ViewMode::Preview
              language:std::nullopt];

    // With QLPreviewView declining focus (firstResponder == panel), Cmd+1..4 and Cmd+L work in Preview mode.
    [panel makeFirstResponder:panel];
    auto cmd_key = [](NSString *ch, unsigned short code) {
        return [NSEvent keyEventWithType:NSEventTypeKeyDown
                                location:NSZeroPoint
                           modifierFlags:NSEventModifierFlagCommand
                               timestamp:0
                            windowNumber:0
                                 context:nil
                              characters:ch
             charactersIgnoringModifiers:ch
                               isARepeat:NO
                                 keyCode:code];
    };
    NSMenuItem *const find_item = [[NSMenuItem alloc] initWithTitle:@"Find"
                                                             action:@selector(onMainMenuPerformFindAction:)
                                                      keyEquivalent:@""];
    CHECK(![panel validateMenuItem:find_item]);
    CHECK(![overlay validateMenuItem:find_item]);
    CHECK([panel performKeyEquivalent:cmd_key(@"l", 37)]);
    CHECK([panel performKeyEquivalent:cmd_key(@"1", 18)]);
    CHECK(view.mode == nc::viewer::ViewMode::Text);
    CHECK([panel performKeyEquivalent:cmd_key(@"2", 19)]);
    CHECK(view.mode == nc::viewer::ViewMode::Hex);
    CHECK([panel performKeyEquivalent:cmd_key(@"4", 21)]);
    CHECK(view.mode == nc::viewer::ViewMode::Archive);
    CHECK([panel performKeyEquivalent:cmd_key(@"3", 20)]);
    CHECK(view.mode == nc::viewer::ViewMode::Preview);

    // Live panel.show_preview shortcut (rebound to Option+Space): plain Space must NOT close; Option+Space closes.
    NSEvent *const plain_space = [NSEvent keyEventWithType:NSEventTypeKeyDown
                                                  location:NSZeroPoint
                                             modifierFlags:0
                                                 timestamp:0
                                              windowNumber:0
                                                   context:nil
                                                characters:@" "
                               charactersIgnoringModifiers:@" "
                                                 isARepeat:NO
                                                   keyCode:49];
    NSEvent *const opt_space = [NSEvent keyEventWithType:NSEventTypeKeyDown
                                                location:NSZeroPoint
                                           modifierFlags:NSEventModifierFlagOption
                                               timestamp:0
                                            windowNumber:0
                                                 context:nil
                                              characters:@" "
                             charactersIgnoringModifiers:@" "
                                               isARepeat:NO
                                                 keyCode:49];
    [panel sendEvent:plain_space];
    CHECK(adaptor.isVisible);

    // When a text field is focused, even Option+Space is passed through instead of closing the panel.
    NSTextField *const tf = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 0, 100, 20)];
    [panel.contentView addSubview:tf];
    [panel makeFirstResponder:tf];
    [panel sendEvent:opt_space];
    CHECK(adaptor.isVisible);

    [panel makeFirstResponder:panel];
    [panel sendEvent:opt_space];
    CHECK(!adaptor.isVisible);

    // Cmd+Y (OnFileViewCommand:) validates YES and toggles preview off.
    [adaptor showForOwner:owner parentWindow:nil];
    NSPanel *const panel2 = [adaptor valueForKey:@"m_Panel"];
    NSMenuItem *const ql_item = [[NSMenuItem alloc] initWithTitle:@"Quick Look"
                                                           action:@selector(OnFileViewCommand:)
                                                    keyEquivalent:@"y"];
    CHECK([panel2 validateMenuItem:ql_item]);
    [panel2 performSelector:@selector(OnFileViewCommand:) withObject:nil];
    CHECK(!adaptor.isVisible);

    // Also verify standalone NCPanelQLOverlay handles OnFileViewCommand:.
    NCPanelQLOverlay *const standalone = [[NCPanelQLOverlay alloc] initWithFrame:NSMakeRect(0, 0, 200, 200)
                                                                          bridge:f.bridge
                                                                          config:config];
    __block int standalone_close = 0;
    standalone.onCloseRequested = ^{
      ++standalone_close;
    };
    CHECK([standalone validateMenuItem:ql_item]);
    [standalone OnFileViewCommand:nil];
    CHECK(standalone_close == 1);
}

TEST_CASE("QuickLookVFSBridge::IsDirectoryPackage unifies native and UTType package detection")
{
    Fixture f;
    const auto app_dir = f.tmp.directory / "Sample.app";
    const auto normal_dir = f.tmp.directory / "RegularFolder";
    std::filesystem::create_directories(app_dir);
    std::filesystem::create_directories(normal_dir);

    const auto native_app = MakeQLTestItem(f.native_host, f.tmp.directory.native() + "/", "Sample.app", true);
    const auto native_dir = MakeQLTestItem(f.native_host, f.tmp.directory.native() + "/", "RegularFolder", true);
    CHECK(nc::panel::QuickLookVFSBridge::IsDirectoryPackage(native_app));
    CHECK(!nc::panel::QuickLookVFSBridge::IsDirectoryPackage(native_dir));

    const auto virtual_app = MakeQLTestItem(VFSHost::DummyHost(), "/arc/", "Virtual.app", true);
    const auto virtual_app_upper = MakeQLTestItem(VFSHost::DummyHost(), "/arc/", "UPPER.APP", true);
    const auto virtual_rtfd = MakeQLTestItem(VFSHost::DummyHost(), "/arc/", "Doc.rtfd", true);
    const auto virtual_fw = MakeQLTestItem(VFSHost::DummyHost(), "/arc/", "Lib.framework", true);
    const auto virtual_bundle = MakeQLTestItem(VFSHost::DummyHost(), "/arc/", "Plugin.bundle", true);
    const auto virtual_pkg = MakeQLTestItem(VFSHost::DummyHost(), "/arc/", "Installer.pkg", true);
    const auto virtual_txt_dir = MakeQLTestItem(VFSHost::DummyHost(), "/arc/", "Notes.txt", true);
    const auto virtual_dir = MakeQLTestItem(VFSHost::DummyHost(), "/arc/", "VirtualDir", true);
    CHECK(nc::panel::QuickLookVFSBridge::IsDirectoryPackage(virtual_app));
    CHECK(nc::panel::QuickLookVFSBridge::IsDirectoryPackage(virtual_app_upper));
    CHECK(nc::panel::QuickLookVFSBridge::IsDirectoryPackage(virtual_rtfd));
    CHECK(nc::panel::QuickLookVFSBridge::IsDirectoryPackage(virtual_fw));
    CHECK(nc::panel::QuickLookVFSBridge::IsDirectoryPackage(virtual_bundle));
    // Verify dual-format package extensions (like .pkg / .pages / .numbers / .key) match UTTypePackage/UTTypeBundle.
    auto expected_pkg_by_uttype = [](NSString *_ext) {
        UTType *const pkg_type = [UTType typeWithFilenameExtension:_ext conformingToType:UTTypePackage];
        if( pkg_type != nil && !pkg_type.isDynamic )
            return true;
        UTType *const bundle_type = [UTType typeWithFilenameExtension:_ext conformingToType:UTTypeBundle];
        return bundle_type != nil && !bundle_type.isDynamic;
    };
    CHECK(nc::panel::QuickLookVFSBridge::IsDirectoryPackage(virtual_pkg) == expected_pkg_by_uttype(@"pkg"));
    for( const auto &[filename, ext_ns] : std::vector<std::pair<std::string, NSString *>>{
             {"Deck.key", @"key"}, {"Sheet.numbers", @"numbers"}, {"Doc.pages", @"pages"}} ) {
        const auto item = MakeQLTestItem(VFSHost::DummyHost(), "/arc/", filename, true);
        CHECK(nc::panel::QuickLookVFSBridge::IsDirectoryPackage(item) == expected_pkg_by_uttype(ext_ns));
    }
    CHECK(!nc::panel::QuickLookVFSBridge::IsDirectoryPackage(virtual_txt_dir));
    CHECK(!nc::panel::QuickLookVFSBridge::IsDirectoryPackage(virtual_dir));
}

namespace {

struct RecordingCalculateSizesAction final : nc::panel::actions::PanelAction {
    int *perform_count = nullptr;
    explicit RecordingCalculateSizesAction(int *_count) : perform_count(_count) {}
    [[nodiscard]] bool Predicate(PanelController *) const override { return true; }
    void Perform(PanelController *, id) const override
    {
        if( perform_count != nullptr )
            ++(*perform_count);
    }
};

} // namespace

@interface NCSpaceTestState : NSObject
@property(nonatomic) bool canCreatePreview;
@property(nonatomic) int makeTrueCalls;
@property(nonatomic) int makeFalseCalls;
@end
@implementation NCSpaceTestState
@synthesize canCreatePreview = _canCreatePreview;
@synthesize makeTrueCalls = _makeTrueCalls;
@synthesize makeFalseCalls = _makeFalseCalls;
- (id<NCPanelPreview>)quickLookForPanel:(PanelController *) [[maybe_unused]] _panel make:(bool)_make_if_absent
{
    if( _make_if_absent ) {
        ++self.makeTrueCalls;
        return self.canCreatePreview ? static_cast<id<NCPanelPreview>>(static_cast<id>(self)) : nil;
    }
    ++self.makeFalseCalls;
    return nil;
}
@end

@interface NCSpaceTestView : NSObject
@property(nonatomic) VFSListingItem item;
@end
@implementation NCSpaceTestView
@synthesize item = _item;
@end

@interface NCSpaceTestPanelController : NSObject
@property(nonatomic) NCSpaceTestState *state;
@property(nonatomic) NCSpaceTestView *view;
@property(nonatomic) int updateQLCalls;
@property(nonatomic) int calcPreviewSizeCalls;
- (const nc::panel::data::Model &)data;
- (nc::panel::data::Model &)mutableData;
- (void)updateAttachedQuickLook;
- (void)calculateSizeForPreviewedItem:(const VFSListingItem &)_item debounce:(bool)_debounce force:(bool)_force;
@end
@implementation NCSpaceTestPanelController {
    nc::panel::data::Model m_Data;
}
@synthesize state = _state;
@synthesize view = _view;
@synthesize updateQLCalls = _updateQLCalls;
@synthesize calcPreviewSizeCalls = _calcPreviewSizeCalls;
- (const nc::panel::data::Model &)data
{
    return m_Data;
}
- (nc::panel::data::Model &)mutableData
{
    return m_Data;
}
- (void)updateAttachedQuickLook
{
    ++self.updateQLCalls;
}
- (void)calculateSizeForPreviewedItem:(const VFSListingItem &) [[maybe_unused]] _item
                             debounce:(bool) [[maybe_unused]] _debounce
                                force:(bool) [[maybe_unused]] _force
{
    ++self.calcPreviewSizeCalls;
}
@end

@interface NCSpaceTestDispatcher : NCPanelControllerActionsDispatcher
@end
@implementation NCSpaceTestDispatcher
- (bool)showPreviewShouldCalculateFolderSize
{
    return true;
}
@end

TEST_CASE("spaceCalculatesFolderSize opens folder preview and calculates size")
{
    QLStubShortcutsManager shortcuts;
    int calc_calls = 0;
    nc::panel::PanelActionsMap actions;
    actions[@selector(OnCalculateSizes:)] = std::make_unique<RecordingCalculateSizesAction>(&calc_calls);

    NCSpaceTestState *const state = [[NCSpaceTestState alloc] init];
    NCSpaceTestView *const view = [[NCSpaceTestView alloc] init];
    NCSpaceTestPanelController *const panel = [[NCSpaceTestPanelController alloc] init];
    panel.state = state;
    panel.view = view;

    nc::vfs::ListingInput input;
    input.hosts[0] = VFSHost::DummyHost();
    input.directories[0] = "/tmp/";
    input.filenames.push_back("FolderA");
    input.unix_modes.push_back(S_IFDIR | 0755);
    input.unix_types.push_back(DT_DIR);
    input.sizes.reset(nc::base::variable_container<>::type::dense);
    input.sizes.insert(0, 0);
    const auto listing = VFSListing::Build(std::move(input));
    view.item = listing->Item(0);
    [panel mutableData].Load(listing, nc::panel::data::Model::PanelType::Directory);

    NCSpaceTestDispatcher *const dispatcher =
        [[NCSpaceTestDispatcher alloc] initWithController:static_cast<PanelController *>(static_cast<id>(panel))
                                               actionsMap:actions
                                  actionsShortcutsManager:shortcuts];

    NSEvent *const space = [NSEvent keyEventWithType:NSEventTypeKeyDown
                                            location:NSZeroPoint
                                       modifierFlags:0
                                           timestamp:0
                                        windowNumber:0
                                             context:nil
                                          characters:@" "
                         charactersIgnoringModifiers:@" "
                                           isARepeat:NO
                                             keyCode:49];

    SECTION("No selection opens preview and calculates previewed item size")
    {
        state.canCreatePreview = true;
        [dispatcher handleKeyDown:space forPanelView:nil];
        CHECK(calc_calls == 0);
        CHECK(state.makeTrueCalls == 1);
        CHECK(state.makeFalseCalls == 0);
        CHECK(panel.calcPreviewSizeCalls == 1);
        CHECK(panel.updateQLCalls == 1);
    }

    SECTION("With selection calculates sizes and opens preview")
    {
        state.canCreatePreview = true;
        [panel mutableData].CustomFlagsSelectSorted(0, true);
        REQUIRE(panel.data.Stats().selected_entries_amount == 1);
        [dispatcher handleKeyDown:space forPanelView:nil];
        CHECK(calc_calls == 1);
        CHECK(state.makeTrueCalls == 1);
        CHECK(state.makeFalseCalls == 0);
        CHECK(panel.calcPreviewSizeCalls == 0);
        CHECK(panel.updateQLCalls == 1);
    }

    SECTION("No selection falls back to OnCalculateSizes when preview is unavailable")
    {
        state.canCreatePreview = false;
        [dispatcher handleKeyDown:space forPanelView:nil];
        CHECK(calc_calls == 1);
        CHECK(state.makeTrueCalls == 1);
        CHECK(state.makeFalseCalls == 0);
        CHECK(panel.calcPreviewSizeCalls == 0);
        CHECK(panel.updateQLCalls == 0);
    }
}

TEST_CASE("NCPanelGalleryCentralView hides QL and fallback views on volume unmount")
{
    Fixture f;
    const auto sample_path = f.tmp.directory / "sample.txt";
    {
        std::ofstream ofs(sample_path);
        ofs << "hello";
    }
    const auto listing = f.native_host->FetchSingleItemListing(sample_path.native(), 0);
    REQUIRE(listing.has_value());
    REQUIRE((*listing)->Count() == 1);

    nc::utility::UTIDBImpl utidb;
    @autoreleasepool {
        NCPanelGalleryCentralView *const view =
            [[NCPanelGalleryCentralView alloc] initWithFrame:NSMakeRect(0, 0, 320, 240)
                                                       UTIDB:utidb
                                   QLHazardousExtensionsList:""
                                                 QLVFSBridge:f.bridge];
        REQUIRE(view != nil);

        [view showVFSItem:(*listing)->Item(0)];

        QLPreviewView *const ql_view = [view valueForKey:@"m_QLView"];
        NSImageView *const fallback = [view valueForKey:@"m_FallbackImageView"];
        NSTextField *const status = [view valueForKey:@"m_StatusLabel"];
        REQUIRE(ql_view != nil);
        REQUIRE(fallback != nil);
        REQUIRE(status != nil);
        REQUIRE(!ql_view.hidden);
        REQUIRE(ql_view.previewItem != nil);

        // Also populate fallback image so unmount clearing of both preview paths is verified.
        fallback.image = [NSImage imageNamed:NSImageNameFolder];
        fallback.hidden = false;

        NSString *const unmount_notif =
            [[NSString alloc] initWithBytes:nc::utility::NativeFSManager::VolumeWillUnmountNotification.data()
                                     length:nc::utility::NativeFSManager::VolumeWillUnmountNotification.size()
                                   encoding:NSUTF8StringEncoding];
        NSString *const mount_ns = [NSString stringWithUTF8String:f.tmp.directory.c_str()];
        REQUIRE(mount_ns != nil);
        [NSNotificationCenter.defaultCenter postNotificationName:unmount_notif
                                                          object:nil
                                                        userInfo:@{@"path": mount_ns}];

        CHECK(ql_view.previewItem == nil);
        CHECK(ql_view.hidden);
        CHECK(fallback.image == nil);
        CHECK(fallback.hidden);
        CHECK(status.hidden);
    }
}

TEST_CASE("NCPanelGalleryCentralView DisplayedOnly unmount hides old QL preview without cancelling pending local item")
{
    Fixture f;
    const auto vol_dir = f.tmp.directory / "vol";
    const auto local_dir = f.tmp.directory / "local";
    std::filesystem::create_directories(vol_dir);
    std::filesystem::create_directories(local_dir);

    const auto ext_path = vol_dir / "ext.txt";
    const auto local_path = local_dir / "local.txt";
    {
        std::ofstream(ext_path) << "external";
        std::ofstream(local_path) << "local";
    }
    const auto ext_listing = f.native_host->FetchSingleItemListing(ext_path.native(), 0);
    const auto local_listing = f.native_host->FetchSingleItemListing(local_path.native(), 0);
    REQUIRE(ext_listing.has_value());
    REQUIRE(local_listing.has_value());

    nc::utility::UTIDBImpl utidb;
    @autoreleasepool {
        NCPanelGalleryCentralView *const view =
            [[NCPanelGalleryCentralView alloc] initWithFrame:NSMakeRect(0, 0, 320, 240)
                                                       UTIDB:utidb
                                   QLHazardousExtensionsList:""
                                                 QLVFSBridge:f.bridge];
        REQUIRE(view != nil);

        QLPreviewView *const ql_view = [view valueForKey:@"m_QLView"];
        NCQuickLookPreviewCoordinator *const coord = [view valueForKey:@"m_Coordinator"];
        REQUIRE(ql_view != nil);
        REQUIRE(coord != nil);

        [view showVFSItem:(*ext_listing)->Item(0)];
        REQUIRE(!ql_view.hidden);
        REQUIRE(ql_view.previewItem != nil);

        // Prime rapid-scrub timing so the switch to local_path is debounced (pending) while ext_path stays displayed.
        [coord notePreviewSwitchAndCheckRapidScrub];
        [view showVFSItem:(*local_listing)->Item(0)];
        REQUIRE(ql_view.previewItem != nil);

        NSString *const unmount_notif =
            [[NSString alloc] initWithBytes:nc::utility::NativeFSManager::VolumeWillUnmountNotification.data()
                                     length:nc::utility::NativeFSManager::VolumeWillUnmountNotification.size()
                                   encoding:NSUTF8StringEncoding];
        NSString *const vol_ns = [NSString stringWithUTF8String:vol_dir.c_str()];
        REQUIRE(vol_ns != nil);
        [NSNotificationCenter.defaultCenter postNotificationName:unmount_notif object:nil userInfo:@{@"path": vol_ns}];

        // Displayed preview from the unmounting volume must be cleared and hidden immediately.
        CHECK(ql_view.previewItem == nil);
        CHECK(ql_view.hidden);

        // The unrelated pending local preview must still resolve and display.
        const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds{2};
        while( ql_view.previewItem == nil && std::chrono::steady_clock::now() < deadline )
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.005, false);

        REQUIRE(ql_view.previewItem != nil);
        CHECK_FALSE(ql_view.hidden);
        NSURL *const shown_url = nc::objc_cast<NSURL>(ql_view.previewItem);
        REQUIRE(shown_url != nil);
        CHECK(std::filesystem::weakly_canonical(shown_url.fileSystemRepresentation) ==
              std::filesystem::weakly_canonical(local_path));
    }
}

TEST_CASE("NCPanelGalleryCentralView switching from external QL preview to local fallback clears displayed native path")
{
    Fixture f;
    const auto vol_dir = f.tmp.directory / "vol";
    const auto local_dir = f.tmp.directory / "local";
    const auto local_folder = local_dir / "MyFolder";
    std::filesystem::create_directories(vol_dir);
    std::filesystem::create_directories(local_folder);

    const auto ext_path = vol_dir / "ext.txt";
    {
        std::ofstream(ext_path) << "external";
    }
    const auto ext_listing = f.native_host->FetchSingleItemListing(ext_path.native(), 0);
    const auto folder_listing = f.native_host->FetchSingleItemListing(local_folder.native(), 0);
    REQUIRE(ext_listing.has_value());
    REQUIRE(folder_listing.has_value());

    nc::utility::UTIDBImpl utidb;
    @autoreleasepool {
        NCPanelGalleryCentralView *const view =
            [[NCPanelGalleryCentralView alloc] initWithFrame:NSMakeRect(0, 0, 320, 240)
                                                       UTIDB:utidb
                                   QLHazardousExtensionsList:""
                                                 QLVFSBridge:f.bridge];
        REQUIRE(view != nil);

        QLPreviewView *const ql_view = [view valueForKey:@"m_QLView"];
        NSImageView *const fallback = [view valueForKey:@"m_FallbackImageView"];
        NCQuickLookPreviewCoordinator *const coord = [view valueForKey:@"m_Coordinator"];
        REQUIRE(ql_view != nil);
        REQUIRE(fallback != nil);
        REQUIRE(coord != nil);

        // First preview an external-volume file via QuickLook.
        [view showVFSItem:(*ext_listing)->Item(0)];
        REQUIRE(!ql_view.hidden);
        REQUIRE(ql_view.previewItem != nil);

        // Switch to a local directory (non-QL fallback icon path).
        [view showVFSItem:(*folder_listing)->Item(0)];
        const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds{2};
        while( (fallback.hidden || fallback.image == nil) && std::chrono::steady_clock::now() < deadline )
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.005, false);

        REQUIRE_FALSE(fallback.hidden);
        REQUIRE(fallback.image != nil);
        CHECK(ql_view.hidden);
        CHECK(ql_view.previewItem == nil);

        // Ejecting the previously previewed external volume must not touch the active local fallback view.
        CHECK([coord releaseIfUnderMount:vol_dir.native()] == NCQuickLookMountRelease::None);

        NSString *const unmount_notif =
            [[NSString alloc] initWithBytes:nc::utility::NativeFSManager::VolumeWillUnmountNotification.data()
                                     length:nc::utility::NativeFSManager::VolumeWillUnmountNotification.size()
                                   encoding:NSUTF8StringEncoding];
        NSString *const vol_ns = [NSString stringWithUTF8String:vol_dir.c_str()];
        REQUIRE(vol_ns != nil);
        [NSNotificationCenter.defaultCenter postNotificationName:unmount_notif object:nil userInfo:@{@"path": vol_ns}];

        CHECK_FALSE(fallback.hidden);
        CHECK(fallback.image != nil);
    }
}

TEST_CASE("NCPanelQLPanelAdaptor supports standalone folder brief info, package QuickLook, status messages, and "
          "custom focus restoration")
{
    Fixture f;
    const auto sub_dir = f.tmp.directory / "SubDir";
    std::filesystem::create_directories(sub_dir);
    {
        std::ofstream(sub_dir / "child.txt") << "hello";
    }
    const auto app_dir = f.tmp.directory / "FakeApp.app";
    std::filesystem::create_directories(app_dir / "Contents");
    {
        std::ofstream(app_dir / "Contents" / "Info.plist")
            << "<?xml version=\"1.0\" encoding=\"UTF-8\"?><plist version=\"1.0\"><dict/></plist>";
    }

    nc::config::ConfigImpl config("{}", std::make_shared<nc::config::NonPersistentOverwritesStorage>(""));
    @autoreleasepool {
        NSWindow *const parent = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 480, 320)
                                                             styleMask:NSWindowStyleMaskTitled
                                                               backing:NSBackingStoreBuffered
                                                                 defer:NO];
        parent.releasedWhenClosed = NO;

        NCPanelQLPanelAdaptor *const adaptor = [[NCPanelQLPanelAdaptor alloc] initWithBridge:f.bridge config:config];
        NSObject *const owner1 = [[NSObject alloc] init];
        NSObject *const owner2 = [[NSObject alloc] init];

        __block int restore_count = 0;
        [adaptor showForOwner:owner1
                 parentWindow:parent
               onRestoreFocus:^{
                 ++restore_count;
               }];
        REQUIRE(adaptor.isVisible);
        REQUIRE(adaptor.owner == owner1);

        NSPanel *const panel = [adaptor valueForKey:@"m_Panel"];
        NCPanelQLOverlay *const overlay = [adaptor valueForKey:@"m_Overlay"];
        REQUIRE(panel != nil);
        REQUIRE(overlay != nil);

        auto pump_until = [](const std::function<bool()> &_pred) {
            const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds{2};
            while( !_pred() && std::chrono::steady_clock::now() < deadline )
                CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.005, false);
            return _pred();
        };

        // 1. Standalone folder (forPanel:nil) probes off main thread and renders folder brief info.
        [adaptor previewVFSItem:nc::vfs::VFSPath{f.native_host, sub_dir.native()} forPanel:nil];
        CHECK([panel.title isEqualToString:@"SubDir"]);
        REQUIRE(pump_until([&] {
            NSView *const fv = [overlay valueForKey:@"m_FolderView"];
            return fv != nil && !fv.hidden;
        }));
        NSView *const folder_view = [overlay valueForKey:@"m_FolderView"];
        REQUIRE(folder_view != nil);
        CHECK_FALSE(folder_view.hidden);
        CHECK([overlay valueForKey:@"m_Viewer"] == nil);

        // 2. Standalone .app package routes directly to system QuickLook (not FolderBriefInfo, not Viewer).
        [adaptor previewVFSItem:nc::vfs::VFSPath{f.native_host, app_dir.native()} forPanel:nil];
        CHECK([panel.title isEqualToString:@"FakeApp.app"]);
        REQUIRE(pump_until([&] {
            NSView *const qv = [overlay valueForKey:@"m_QL"];
            return qv != nil && !qv.hidden && folder_view.hidden;
        }));
        NSView *const ql_view = [overlay valueForKey:@"m_QL"];
        REQUIRE(ql_view != nil);
        CHECK_FALSE(ql_view.hidden);
        CHECK(folder_view.hidden);
        CHECK([overlay valueForKey:@"m_Viewer"] == nil);

        // 2b. Standalone root "/" (where FetchSingleItemListing fails) falls back to ::stat("/") and renders folder
        // brief info cleanly instead of failing in Viewer.
        [adaptor previewVFSItem:nc::vfs::VFSPath{f.native_host, "/"} forPanel:nil];
        CHECK([panel.title isEqualToString:@"/"]);
        REQUIRE(pump_until([&] { return !folder_view.hidden && ql_view.hidden; }));
        CHECK_FALSE(folder_view.hidden);
        CHECK(ql_view.hidden);
        CHECK([overlay valueForKey:@"m_Viewer"] == nil);
        NSTextField *const root_status_label = [overlay valueForKey:@"m_StatusLabel"];
        CHECK((root_status_label == nil || root_status_label.hidden));

        // 2c. Rapid consecutive standalone probes supersede stale tickets so the latest target wins.
        [adaptor previewVFSItem:nc::vfs::VFSPath{f.native_host, sub_dir.native()} forPanel:nil];
        [adaptor previewVFSItem:nc::vfs::VFSPath{f.native_host, app_dir.native()} forPanel:nil];
        CHECK([panel.title isEqualToString:@"FakeApp.app"]);
        REQUIRE(pump_until([&] { return !ql_view.hidden && folder_view.hidden; }));
        CHECK_FALSE(ql_view.hidden);
        CHECK(folder_view.hidden);

        // 3. Explicit status message clears active preview views and displays the message + title.
        [adaptor showStatusMessage:@"Item is missing from disk." title:@"gone.txt"];
        CHECK([panel.title isEqualToString:@"gone.txt"]);
        NSTextField *const status_label = [overlay valueForKey:@"m_StatusLabel"];
        REQUIRE(status_label != nil);
        CHECK_FALSE(status_label.hidden);
        CHECK([status_label.stringValue isEqualToString:@"Item is missing from disk."]);
        CHECK(folder_view.hidden);
        CHECK(ql_view.hidden);

        // 4. Tab (return focus) and closeAndRestoreFocus both invoke custom onRestoreFocus callback.
        REQUIRE(overlay.onReturnFocusRequested != nil);
        overlay.onReturnFocusRequested();
        CHECK(restore_count == 1);
        CHECK(adaptor.isVisible);

        [adaptor closeAndRestoreFocus];
        CHECK_FALSE(adaptor.isVisible);
        CHECK(restore_count == 2);

        // 5. Taking ownership with another owner (no custom focus callback) clears previous callback.
        [adaptor showForOwner:owner1
                 parentWindow:parent
               onRestoreFocus:^{
                 ++restore_count;
               }];
        [adaptor showForOwner:owner2 parentWindow:parent];
        CHECK(adaptor.owner == owner2);
        [adaptor closeAndRestoreFocus];
        CHECK(restore_count == 2);

        [parent close];
    }
}
