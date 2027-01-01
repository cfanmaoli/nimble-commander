// Copyright (C) 2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#include "Tests.h"
#include <Config/ConfigImpl.h>
#include <Config/NonPersistentOverwritesStorage.h>
#include <NimbleCommander/Core/ExternalTerminal.h>
#include <NimbleCommander/States/FilePanels/Actions/OpenInTerminal.h>
#include <NimbleCommander/States/FilePanels/NCPanelPathBarController.h>
#include <NimbleCommander/States/FilePanels/NCPanelPathBarView.h>
#include <Utility/StringExtras.h>
#include <VFS/VFSListingInput.h>
#include <dirent.h>
#include <filesystem>
#include <fstream>
#include <sys/stat.h>

#define PREFIX "ExternalTerminal "

namespace {

class StubHost final : public VFSHost
{
public:
    explicit StubHost(bool _native)
        : VFSHost(_native ? "" : "sftp://host", nullptr, _native ? "ut_native" : "ut_sftp"), m_Native(_native)
    {
    }
    bool IsNativeFS() const noexcept override { return m_Native; }

private:
    bool m_Native;
};

VFSListingItem MakeItem(const VFSHostPtr &_host, std::string _dir, std::string _name, bool _is_dir)
{
    if( !_dir.empty() && _dir.back() != '/' )
        _dir.push_back('/');
    nc::vfs::ListingInput input;
    input.hosts[0] = _host;
    input.directories[0] = std::move(_dir);
    input.filenames.emplace_back(std::move(_name));
    input.unix_modes.emplace_back(_is_dir ? (S_IFDIR | 0755) : (S_IFREG | 0644));
    input.unix_types.emplace_back(_is_dir ? DT_DIR : DT_REG);
    return VFSListingItem{VFSListing::Build(std::move(input)), 0};
}

std::filesystem::path CreateMockBundle(const std::filesystem::path &_parent,
                                       const std::string &_bundle_filename,
                                       const std::string &_bundle_id,
                                       const std::string &_bundle_name,
                                       const std::string &_package_type = "APPL",
                                       const std::string &_extra_plist_xml = "")
{
    const auto bundle_dir = _parent / _bundle_filename;
    const auto contents_dir = bundle_dir / "Contents";
    std::filesystem::create_directories(contents_dir);
    std::ofstream plist{contents_dir / "Info.plist"};
    plist << "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
             "<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" "
             "\"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n"
             "<plist version=\"1.0\"><dict>\n"
             "<key>CFBundleIdentifier</key><string>"
          << _bundle_id
          << "</string>\n"
             "<key>CFBundleName</key><string>"
          << _bundle_name
          << "</string>\n"
             "<key>CFBundlePackageType</key><string>"
          << _package_type << "</string>\n"
          << _extra_plist_xml << "</dict></plist>\n";
    plist.close();
    return bundle_dir;
}

std::unique_ptr<nc::config::ConfigImpl> MakeTestConfig(const char *_json)
{
    return std::make_unique<nc::config::ConfigImpl>(_json,
                                                    std::make_shared<nc::config::NonPersistentOverwritesStorage>("{}"));
}

} // namespace

TEST_CASE(PREFIX "ExternalTerminalLaunchStrategyForBundleID classifies terminals")
{
    using nc::core::ExternalTerminalLaunchStrategy;
    using nc::core::ExternalTerminalLaunchStrategyForBundleID;

    CHECK(ExternalTerminalLaunchStrategyForBundleID("com.apple.Terminal") ==
          ExternalTerminalLaunchStrategy::OpenFolderURL);
    CHECK(ExternalTerminalLaunchStrategyForBundleID("com.googlecode.iterm2") ==
          ExternalTerminalLaunchStrategy::OpenFolderURL);
    CHECK(ExternalTerminalLaunchStrategyForBundleID("com.mitchellh.ghostty") ==
          ExternalTerminalLaunchStrategy::OpenFolderURL);
    CHECK(ExternalTerminalLaunchStrategyForBundleID("dev.warp.Warp-Stable") ==
          ExternalTerminalLaunchStrategy::OpenFolderURL);
    CHECK(ExternalTerminalLaunchStrategyForBundleID("com.github.wez.wezterm") ==
          ExternalTerminalLaunchStrategy::OpenFolderURL);
    CHECK(ExternalTerminalLaunchStrategyForBundleID("net.kovidgoyal.kitty") ==
          ExternalTerminalLaunchStrategy::OpenFolderURL);
    CHECK(ExternalTerminalLaunchStrategyForBundleID("org.alacritty") == ExternalTerminalLaunchStrategy::Alacritty);
    CHECK(ExternalTerminalLaunchStrategyForBundleID("IO.ALACRITTY") == ExternalTerminalLaunchStrategy::Alacritty);
    CHECK(ExternalTerminalLaunchStrategyForBundleID("com.raphaelamorim.rio") == ExternalTerminalLaunchStrategy::Rio);
    CHECK(ExternalTerminalLaunchStrategyForBundleID("") == ExternalTerminalLaunchStrategy::OpenFolderURL);
}

TEST_CASE(PREFIX "NormalizeExternalTerminalPath and fallback display name")
{
    using nc::core::ExternalTerminalFallbackDisplayName;
    using nc::core::NormalizeExternalTerminalPath;

    CHECK(NormalizeExternalTerminalPath("") == "");
    CHECK(NormalizeExternalTerminalPath("   \t\n ") == "");
    CHECK(NormalizeExternalTerminalPath("/") == "/");
    CHECK(NormalizeExternalTerminalPath("  /Applications/Ghostty.app///  ") == "/Applications/Ghostty.app");

    CHECK(ExternalTerminalFallbackDisplayName("/Applications/Ghostty.app") == "Ghostty");
    CHECK(ExternalTerminalFallbackDisplayName("/Applications/My.Term.app/") == "My.Term");
    CHECK(ExternalTerminalFallbackDisplayName("/Applications/My.Term") == "My.Term");
    CHECK(ExternalTerminalFallbackDisplayName("/").empty());
    CHECK(ExternalTerminalFallbackDisplayName("").empty());
}

TEST_CASE(PREFIX "ResolveExternalTerminalPath handles default, custom, and missing paths")
{
    using nc::core::ResolveExternalTerminalPath;

    const auto exists = [](std::string_view _p) {
        return _p == "/System/Applications/Utilities/Terminal.app" || _p == "/Applications/Ghostty.app";
    };

    CHECK(ResolveExternalTerminalPath("", "/System/Applications/Utilities/Terminal.app", exists) ==
          "/System/Applications/Utilities/Terminal.app");
    CHECK(ResolveExternalTerminalPath("   ", "/System/Applications/Utilities/Terminal.app", exists) ==
          "/System/Applications/Utilities/Terminal.app");
    CHECK(ResolveExternalTerminalPath("/Applications/Ghostty.app/",
                                      "/System/Applications/Utilities/Terminal.app",
                                      exists) == "/Applications/Ghostty.app");
    // Missing explicitly configured app must NOT silently fall back to system default.
    CHECK(ResolveExternalTerminalPath(
              "/Applications/DeletedTerminal.app", "/System/Applications/Utilities/Terminal.app", exists)
              .empty());
    CHECK(ResolveExternalTerminalPath("", "/Missing/Terminal.app", exists).empty());
}

TEST_CASE(PREFIX "Folder path predicates distinguish directories, symlinks, files, and app packages")
{
    TempTestDir tmp;
    const auto real_dir = tmp.directory / "folder";
    std::filesystem::create_directory(real_dir);

    const auto reg_file = tmp.directory / "file.txt";
    std::ofstream{reg_file} << "hello";

    const auto dir_symlink = tmp.directory / "folder_link";
    std::filesystem::create_symlink(real_dir, dir_symlink);

    const auto broken_symlink = tmp.directory / "broken_link";
    std::filesystem::create_symlink(tmp.directory / "does_not_exist", broken_symlink);

    const auto app_bundle = CreateMockBundle(tmp.directory, "SampleApp.app", "com.example.sample", "SampleApp");

    const auto app_symlink = tmp.directory / "sample_app_link";
    std::filesystem::create_symlink(app_bundle, app_symlink);

    CHECK(nc::core::IsExistingLocalDirectoryPath(real_dir.native()));
    CHECK(nc::core::IsOpenableTerminalFolderPath(real_dir.native()));

    CHECK(nc::core::IsExistingLocalDirectoryPath(dir_symlink.native()));
    CHECK(nc::core::IsOpenableTerminalFolderPath(dir_symlink.native()));

    CHECK_FALSE(nc::core::IsExistingLocalDirectoryPath(reg_file.native()));
    CHECK_FALSE(nc::core::IsOpenableTerminalFolderPath(reg_file.native()));

    CHECK_FALSE(nc::core::IsExistingLocalDirectoryPath(broken_symlink.native()));
    CHECK_FALSE(nc::core::IsOpenableTerminalFolderPath(broken_symlink.native()));

    CHECK_FALSE(nc::core::IsExistingLocalDirectoryPath("relative/path"));
    CHECK_FALSE(nc::core::IsOpenableTerminalFolderPath("relative/path"));

    // An .app bundle (or a symlink pointing to one) is a directory on disk (can be opened when navigated into),
    // but is rejected as a folder item in context menus.
    CHECK(nc::core::IsExistingLocalDirectoryPath(app_bundle.native()));
    CHECK_FALSE(nc::core::IsOpenableTerminalFolderPath(app_bundle.native()));

    CHECK(nc::core::IsExistingLocalDirectoryPath(app_symlink.native()));
    CHECK_FALSE(nc::core::IsOpenableTerminalFolderPath(app_symlink.native()));
}

TEST_CASE(PREFIX "InspectExternalTerminalApp validates app bundles and formats menu titles")
{
    TempTestDir tmp;

    // Plain directories, empty .app folders, and non-APPL bundles must be rejected.
    const auto plain_dir = tmp.directory / "not_an_app";
    std::filesystem::create_directory(plain_dir);
    CHECK_FALSE(nc::core::InspectExternalTerminalApp(plain_dir.native()).has_value());

    const auto empty_app_dir = tmp.directory / "Empty.app";
    std::filesystem::create_directory(empty_app_dir);
    CHECK_FALSE(nc::core::InspectExternalTerminalApp(empty_app_dir.native()).has_value());

    const auto framework_bundle =
        CreateMockBundle(tmp.directory, "Sample.framework", "com.example.fw", "SampleFW", "FMWK");
    CHECK_FALSE(nc::core::InspectExternalTerminalApp(framework_bundle.native()).has_value());

    // Valid app bundle (even with non-string CFBundleDisplayName) must not throw and must inspect cleanly.
    const auto mock_app = CreateMockBundle(tmp.directory,
                                           "CustomTerm.app",
                                           "com.example.customterm",
                                           "CustomTerm",
                                           "APPL",
                                           "<key>CFBundleDisplayName</key><integer>42</integer>\n");
    const auto inspected = nc::core::InspectExternalTerminalApp(mock_app.native());
    REQUIRE(inspected.has_value());
    CHECK(inspected->bundle_path == mock_app.native());
    CHECK(inspected->bundle_id == "com.example.customterm");
    CHECK(inspected->display_name == "CustomTerm");
    CHECK_FALSE(inspected->is_system_default);

    auto cfg = MakeTestConfig(R"({"terminal": {"externalTerminalPath": ""}})");
    CHECK([nc::core::OpenInExternalTerminalMenuTitle(*cfg) isEqualToString:@"Open in Terminal"]);

    cfg->Set(nc::core::g_ConfigExternalTerminalPath, mock_app.native());
    CHECK([nc::core::OpenInExternalTerminalMenuTitle(*cfg) isEqualToString:@"Open in CustomTerm"]);

    // Missing custom path preserves dotted stem and strips only .app; "/" falls back to default title.
    cfg->Set(nc::core::g_ConfigExternalTerminalPath, "/Applications/My.Term.app/");
    CHECK([nc::core::OpenInExternalTerminalMenuTitle(*cfg) isEqualToString:@"Open in My.Term"]);

    cfg->Set(nc::core::g_ConfigExternalTerminalPath, "/Applications/My.Term");
    CHECK([nc::core::OpenInExternalTerminalMenuTitle(*cfg) isEqualToString:@"Open in My.Term"]);

    cfg->Set(nc::core::g_ConfigExternalTerminalPath, "/");
    CHECK([nc::core::OpenInExternalTerminalMenuTitle(*cfg) isEqualToString:@"Open in Terminal"]);

    const std::string sys_term = nc::core::DefaultSystemTerminalPath();
    if( !sys_term.empty() ) {
        cfg->Set(nc::core::g_ConfigExternalTerminalPath, sys_term);
        CHECK([nc::core::OpenInExternalTerminalMenuTitle(*cfg) isEqualToString:@"Open in Terminal"]);
    }
}

TEST_CASE(PREFIX "OpenInTerminal target selection priority across uniform, non-uniform, and remote panels")
{
    using nc::panel::actions::OpenInTerminal;

    TempTestDir tmp;
    const auto dir_a = tmp.directory / "dirA";
    const auto dir_b = tmp.directory / "dirB";
    std::filesystem::create_directory(dir_a);
    std::filesystem::create_directory(dir_b);
    const auto file_a = dir_a / "note.txt";
    const auto file_b = dir_b / "other.txt";
    std::ofstream{file_a} << "a";
    std::ofstream{file_b} << "b";
    const auto app_bundle = CreateMockBundle(tmp.directory, "Tool.app", "com.example.tool", "Tool");

    const auto native_host = std::make_shared<StubHost>(true);
    const auto remote_host = std::make_shared<StubHost>(false);

    const auto item_dir_a = MakeItem(native_host, tmp.directory.native(), "dirA", true);
    const auto item_file_a = MakeItem(native_host, dir_a.native(), "note.txt", false);
    const auto item_file_b = MakeItem(native_host, dir_b.native(), "other.txt", false);
    const auto item_dotdot = MakeItem(native_host, tmp.directory.native(), "..", true);
    const auto item_app = MakeItem(native_host, tmp.directory.native(), "Tool.app", true);
    const auto item_remote_dir = MakeItem(remote_host, "/remote", "sub", true);

    CHECK(OpenInTerminal::CanOpenItemInTerminal(item_dir_a));
    CHECK_FALSE(OpenInTerminal::CanOpenItemInTerminal(item_file_a));
    CHECK_FALSE(OpenInTerminal::CanOpenItemInTerminal(item_dotdot));
    CHECK_FALSE(OpenInTerminal::CanOpenItemInTerminal(item_app));
    CHECK_FALSE(OpenInTerminal::CanOpenItemInTerminal(item_remote_dir));

    SECTION("Focused local folder opens that folder when nothing is selected")
    {
        OpenInTerminal::TargetSelectionContext ctx;
        ctx.selected_count = 0;
        ctx.focused_item = item_dir_a;
        ctx.is_uniform_or_flat = true;
        ctx.has_native_panel_vfs = true;
        ctx.current_directory_path = tmp.directory.native();
        CHECK(OpenInTerminal::ResolveTargetDirectory(ctx) == dir_a.native());
    }

    SECTION("Focused regular file, dotdot, or .app package falls back to current panel directory")
    {
        for( const auto &item : {item_file_a, item_dotdot, item_app} ) {
            OpenInTerminal::TargetSelectionContext ctx;
            ctx.selected_count = 0;
            ctx.focused_item = item;
            ctx.is_uniform_or_flat = true;
            ctx.has_native_panel_vfs = true;
            ctx.current_directory_path = tmp.directory.native();
            CHECK(OpenInTerminal::ResolveTargetDirectory(ctx) == tmp.directory.native());
        }
    }

    SECTION("Single selected local folder takes precedence over focused item")
    {
        OpenInTerminal::TargetSelectionContext ctx;
        ctx.selected_count = 1;
        ctx.single_selected_item = item_dir_a;
        ctx.focused_item = item_file_b;
        ctx.is_uniform_or_flat = true;
        ctx.has_native_panel_vfs = true;
        ctx.current_directory_path = tmp.directory.native();
        CHECK(OpenInTerminal::ResolveTargetDirectory(ctx) == dir_a.native());
    }

    SECTION("Multi-selection opens current panel directory")
    {
        OpenInTerminal::TargetSelectionContext ctx;
        ctx.selected_count = 2;
        ctx.focused_item = item_dir_a;
        ctx.is_uniform_or_flat = true;
        ctx.has_native_panel_vfs = true;
        ctx.current_directory_path = tmp.directory.native();
        CHECK(OpenInTerminal::ResolveTargetDirectory(ctx) == tmp.directory.native());
    }

    SECTION("Non-uniform panel with single selected regular file uses selected file's parent directory")
    {
        OpenInTerminal::TargetSelectionContext ctx;
        ctx.selected_count = 1;
        ctx.single_selected_item = item_file_a;
        ctx.focused_item = item_file_b;
        ctx.is_uniform_or_flat = false;
        ctx.has_native_panel_vfs = false;
        CHECK(OpenInTerminal::ResolveTargetDirectory(ctx) == dir_a.native() + "/");
    }

    SECTION("Remote VFS returns no target directory")
    {
        OpenInTerminal::TargetSelectionContext ctx;
        ctx.selected_count = 0;
        ctx.focused_item = item_remote_dir;
        ctx.is_uniform_or_flat = true;
        ctx.has_native_panel_vfs = false;
        ctx.current_directory_path = "/remote";
        CHECK_FALSE(OpenInTerminal::ResolveTargetDirectory(ctx).has_value());
    }
}

TEST_CASE(PREFIX "NCPanelPathBarController includes Open in Terminal for native parent and current crumbs only")
{
    [NSApplication sharedApplication];

    bool is_native = true;
    std::optional<nc::panel::NCPanelPathBarContextCommand> fired_cmd;
    std::string fired_path;

    @autoreleasepool {
        NSWindow *const window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 520, 120)
                                                             styleMask:NSWindowStyleMaskTitled
                                                               backing:NSBackingStoreBuffered
                                                                 defer:NO];
        window.releasedWhenClosed = NO;

        NCPanelPathBarController *const controller = [[NCPanelPathBarController alloc] init];
        controller.directoryContextProvider = [&]() -> std::optional<nc::panel::PanelPathContext> {
            return nc::panel::PanelPathContext{
                .verbose_full_path = is_native ? "/tmp/demo/sub/" : "sftp://host/tmp/demo/sub/",
                .directory_path = "/tmp/demo/sub/",
                .posix_path = "/tmp/demo/sub",
                .is_native_fs = is_native,
            };
        };
        controller.externalTerminalMenuTitleProvider = []() -> NSString * { return @"Open in CustomTerm"; };
        controller.contextMenuAction = [&](NSString *path, nc::panel::NCPanelPathBarContextCommand cmd) {
            fired_cmd = cmd;
            fired_path = path.UTF8String ?: "";
        };

        const auto find_terminal_item = [](NSMenu *menu) -> NSMenuItem * {
            for( NSMenuItem *item in menu.itemArray ) {
                if( item.tag == static_cast<NSInteger>(nc::panel::NCPanelPathBarContextCommand::OpenInTerminal) &&
                    item.action != nil )
                    return item;
            }
            return nil;
        };

        controller.view.frame = NSMakeRect(0, 0, 480, 26);
        [window.contentView addSubview:controller.view];
        [controller setDisplayPath:@"/tmp/demo/sub/"];
        [window.contentView layoutSubtreeIfNeeded];

        auto *const path_bar_view = static_cast<NCPanelPathBarView *>(controller.view);
        NCPanelBreadcrumbsView *const crumbs = path_bar_view.breadcrumbsView;
        REQUIRE(crumbs.menuForEventBlock != nil);

        // Find exact x-coordinates that hit parent "/tmp/demo" and current "/tmp/demo/sub".
        const CGFloat mid_y = NSMidY(crumbs.bounds);
        std::optional<NSPoint> parent_hit_pt;
        std::optional<NSPoint> current_hit_pt;
        for( CGFloat x = 2.0; x < NSWidth(crumbs.bounds); x += 4.0 ) {
            NSString *const hit = [crumbs posixPathAtViewPoint:NSMakePoint(x, mid_y)
                                             fallbackPOSIXPath:@"/tmp/demo/sub"
                                                     plainPath:nil];
            if( !parent_hit_pt && [hit isEqualToString:@"/tmp/demo"] )
                parent_hit_pt = NSMakePoint(x, mid_y);
            if( !current_hit_pt && [hit isEqualToString:@"/tmp/demo/sub"] )
                current_hit_pt = NSMakePoint(x, mid_y);
        }
        REQUIRE(parent_hit_pt.has_value());
        REQUIRE(current_hit_pt.has_value());

        const auto right_click_at = [&](NSPoint pt_in_crumbs) -> NSMenu * {
            const NSPoint win_pt = [crumbs convertPoint:pt_in_crumbs toView:nil];
            NSEvent *const ev = [NSEvent mouseEventWithType:NSEventTypeRightMouseDown
                                                   location:win_pt
                                              modifierFlags:0
                                                  timestamp:0
                                               windowNumber:window.windowNumber
                                                    context:nil
                                                eventNumber:0
                                                 clickCount:1
                                                   pressure:1.0];
            return crumbs.menuForEventBlock(ev);
        };

        // Parent segment right-click opens exact parent path.
        NSMenu *const parent_menu = right_click_at(*parent_hit_pt);
        REQUIRE(parent_menu != nil);
        NSMenuItem *const parent_term = find_terminal_item(parent_menu);
        REQUIRE(parent_term != nil);
        CHECK([parent_term.title isEqualToString:@"Open in CustomTerm"]);
        [parent_menu performActionForItemAtIndex:[parent_menu indexOfItem:parent_term]];
        CHECK(fired_cmd == nc::panel::NCPanelPathBarContextCommand::OpenInTerminal);
        CHECK(fired_path == "/tmp/demo");

        // Current segment right-click opens current directory path.
        fired_cmd.reset();
        fired_path.clear();
        NSMenu *const current_menu = right_click_at(*current_hit_pt);
        REQUIRE(current_menu != nil);
        NSMenuItem *const current_term = find_terminal_item(current_menu);
        REQUIRE(current_term != nil);
        [current_menu performActionForItemAtIndex:[current_menu indexOfItem:current_term]];
        CHECK(fired_cmd == nc::panel::NCPanelPathBarContextCommand::OpenInTerminal);
        CHECK(fired_path == "/tmp/demo/sub");

        // Switch to non-native VFS: Open in Terminal must disappear.
        is_native = false;
        [controller setDisplayPath:@"sftp://host/tmp/demo/sub/"];
        [window.contentView layoutSubtreeIfNeeded];
        NSMenu *const remote_menu = right_click_at(*current_hit_pt);
        REQUIRE(remote_menu != nil);
        CHECK(find_terminal_item(remote_menu) == nil);

        [controller invalidate];
        [window close];
    }
}
