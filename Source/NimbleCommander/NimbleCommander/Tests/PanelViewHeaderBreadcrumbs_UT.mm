// Copyright (C) 2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "Tests.h"

#include <NimbleCommander/States/FilePanels/NCPanelBreadcrumbsView.h>
#include <NimbleCommander/States/FilePanels/NCPanelPathBarPresentation.h>
#include <NimbleCommander/States/FilePanels/PanelViewHeader.h>
#include <NimbleCommander/States/FilePanels/PanelViewHeaderTheme.h>

using nc::panel::BuildPanelHeaderBreadcrumbs;
using nc::panel::NormalizePanelHeaderPOSIXPathForActions;
using nc::panel::PanelHeaderBreadcrumb;
using nc::panel::PanelPathContext;
using nc::panel::ResolvePanelBreadcrumbSegmentPOSIXForMenu;

#define PREFIX "NCPanelPathBarPresentation "

static std::string ToUTF8(NSString *s)
{
    if( !s )
        return {};
    const char *const p = s.UTF8String;
    return p ? std::string{p} : std::string{};
}

TEST_CASE(PREFIX "Root without junction")
{
    const auto crumbs =
        BuildPanelHeaderBreadcrumbs({.verbose_full_path = "/", .directory_path = "/", .posix_path = "/"});
    REQUIRE(crumbs.size() == 1);
    CHECK(ToUTF8(crumbs[0].label) == "/");
    CHECK(!crumbs[0].navigate_to_vfs_path.has_value());
    CHECK(crumbs[0].is_current_directory);
}

TEST_CASE(PREFIX "Simple path without junction")
{
    const auto crumbs = BuildPanelHeaderBreadcrumbs({.verbose_full_path = "/Users/me/Projects/",
                                                     .directory_path = "/Users/me/Projects/",
                                                     .posix_path = "/Users/me/Projects"});
    REQUIRE(crumbs.size() == 4);
    CHECK(ToUTF8(crumbs[0].label) == "/");
    CHECK(crumbs[0].navigate_to_vfs_path == "/");
    CHECK(!crumbs[0].is_current_directory);

    CHECK(ToUTF8(crumbs[1].label) == "Users");
    CHECK(crumbs[1].navigate_to_vfs_path == "/Users");
    CHECK(!crumbs[1].is_current_directory);

    CHECK(ToUTF8(crumbs[2].label) == "me");
    CHECK(crumbs[2].navigate_to_vfs_path == "/Users/me");
    CHECK(!crumbs[2].is_current_directory);

    CHECK(ToUTF8(crumbs[3].label) == "Projects");
    CHECK(!crumbs[3].navigate_to_vfs_path.has_value()); // current dir segment
    CHECK(crumbs[3].is_current_directory);
}

TEST_CASE(PREFIX "Root with junction prefix")
{
    const auto crumbs =
        BuildPanelHeaderBreadcrumbs({.verbose_full_path = "sftp://host/", .directory_path = "/", .posix_path = "/"});
    REQUIRE(crumbs.size() == 1);
    CHECK(ToUTF8(crumbs[0].label) == "sftp://host");
    CHECK(crumbs[0].navigate_to_vfs_path == "/");
    CHECK(crumbs[0].is_current_directory);
}

TEST_CASE(PREFIX "Non-root with junction prefix")
{
    const auto crumbs = BuildPanelHeaderBreadcrumbs(
        {.verbose_full_path = "sftp://host/Users/me/", .directory_path = "/Users/me/", .posix_path = "/Users/me"});
    REQUIRE(crumbs.size() == 3);
    CHECK(ToUTF8(crumbs[0].label) == "sftp://host");
    CHECK(crumbs[0].navigate_to_vfs_path == "/");
    CHECK(!crumbs[0].is_current_directory);

    CHECK(ToUTF8(crumbs[1].label) == "Users");
    CHECK(crumbs[1].navigate_to_vfs_path == "/Users");
    CHECK(!crumbs[1].is_current_directory);

    CHECK(ToUTF8(crumbs[2].label) == "me");
    CHECK(!crumbs[2].navigate_to_vfs_path.has_value());
    CHECK(crumbs[2].is_current_directory);
}

TEST_CASE(PREFIX "Normalizes POSIX path for actions")
{
    CHECK(NormalizePanelHeaderPOSIXPathForActions("") == "/");
    CHECK(NormalizePanelHeaderPOSIXPathForActions("/") == "/");
    CHECK(NormalizePanelHeaderPOSIXPathForActions("/Users/me") == "/Users/me");
    CHECK(NormalizePanelHeaderPOSIXPathForActions("/Users/me/") == "/Users/me");
    CHECK(NormalizePanelHeaderPOSIXPathForActions("Users/me") == "/Users/me");
}

TEST_CASE(PREFIX "Invalid directory context falls back to the plain path")
{
    CHECK(BuildPanelHeaderBreadcrumbs({"sftp://host/Users/me/", "/Users/me/", ""}).empty());
    CHECK(BuildPanelHeaderBreadcrumbs({"sftp://host/Users/me/", "/Users/me/", "Users/me"}).empty());
}

TEST_CASE(PREFIX "Junction root current segment uses panel path for menu actions, not navigate link")
{
    // Model: single crumb "sftp://host" with navigate "/" and isCurrentDirectory (see Root with junction prefix).
    const auto r = ResolvePanelBreadcrumbSegmentPOSIXForMenu(true, "/", "/", std::nullopt);
    REQUIRE(r.has_value());
    CHECK(*r == "/");
}

TEST_CASE(PREFIX "Context menu path: parent link still uses navigate target")
{
    const auto r = ResolvePanelBreadcrumbSegmentPOSIXForMenu(false, "/Users", "/Users/me", std::nullopt);
    REQUIRE(r.has_value());
    CHECK(*r == "/Users");
}

TEST_CASE(PREFIX "Non-current segment without navigate uses fallback or plain path")
{
    CHECK(!ResolvePanelBreadcrumbSegmentPOSIXForMenu(false, std::nullopt, std::nullopt, std::nullopt).has_value());
    const auto fb = ResolvePanelBreadcrumbSegmentPOSIXForMenu(false, std::nullopt, "/x", std::nullopt);
    REQUIRE(fb.has_value());
    CHECK(*fb == "/x");
    const auto pl = ResolvePanelBreadcrumbSegmentPOSIXForMenu(false, std::nullopt, std::nullopt, "/plain");
    REQUIRE(pl.has_value());
    CHECK(*pl == "/plain");
}

namespace {

class StubHeaderTheme final : public nc::panel::HeaderTheme
{
public:
    [[nodiscard]] NSFont *Font() const override { return [NSFont systemFontOfSize:12.]; }
    [[nodiscard]] NSColor *TextColor() const override { return NSColor.labelColor; }
    [[nodiscard]] NSColor *ActiveTextColor() const override { return NSColor.labelColor; }
    [[nodiscard]] NSColor *ActiveBackgroundColor() const override { return NSColor.windowBackgroundColor; }
    [[nodiscard]] NSColor *InactiveBackgroundColor() const override { return NSColor.windowBackgroundColor; }
    [[nodiscard]] NSColor *SeparatorColor() const override { return NSColor.separatorColor; }
    [[nodiscard]] NSColor *PathSeparatorColor() const override { return NSColor.secondaryLabelColor; }
    [[nodiscard]] NSColor *PathAccentColor() const override { return NSColor.controlAccentColor; }
    [[nodiscard]] double PathHoverPadX() const override { return 4.; }
    [[nodiscard]] double PathHoverPadY() const override { return 2.; }
    [[nodiscard]] unsigned PathHoverCornerRadius() const override { return 4; }
    [[nodiscard]] double PathSeparatorVerticalNudgeCoefficient() const override { return 0.; }
    void ObserveChanges(std::function<void()>) override {}
};

} // namespace

TEST_CASE("NCPanelViewHeader cancelOperation forwards without throwing")
{
    [NSApplication sharedApplication];
    NSWindow *const window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 400, 100)
                                                         styleMask:NSWindowStyleMaskTitled
                                                           backing:NSBackingStoreBuffered
                                                             defer:true];
    window.releasedWhenClosed = false;
    NCPanelViewHeader *const header = [[NCPanelViewHeader alloc] initWithFrame:NSMakeRect(0, 0, 400, 24)
                                                                         theme:std::make_unique<StubHeaderTheme>()];
    [window.contentView addSubview:header];
    CHECK_NOTHROW([header cancelOperation:nil]);
    [window close];
}

TEST_CASE("NCPanelBreadcrumbsView CoreText layout, truncation, hit testing, and rendering")
{
    [NSApplication sharedApplication];
    const auto crumbs = BuildPanelHeaderBreadcrumbs({
        .verbose_full_path = "/Users/developer/Workspace/Projects/NimbleCommander/",
        .directory_path = "/Users/developer/Workspace/Projects/NimbleCommander/",
        .posix_path = "/Users/developer/Workspace/Projects/NimbleCommander",
    });
    REQUIRE(crumbs.size() == 6);

    NCPanelBreadcrumbsView *const view = [[NCPanelBreadcrumbsView alloc] initWithFrame:NSMakeRect(0, 0, 600, 22)];
    view.crumbFont = [NSFont systemFontOfSize:12.];
    view.textColor = NSColor.labelColor;
    view.linkColor = NSColor.labelColor;
    view.separatorColor = NSColor.secondaryLabelColor;
    view.hoverFillColor = [NSColor.controlAccentColor colorWithAlphaComponent:0.2];
    view.hoverPadX = 4.;
    view.hoverPadY = 2.;
    view.hoverCornerRadius = 4;
    view.separatorVerticalNudgeCoefficient = 0.25;
    [view setBreadcrumbs:crumbs];

    // Wide width: every segment fits and is reachable via hit testing along the center line.
    // Note: clicking the current-directory (last) segment returns fallbackPOSIXPath, whereas
    // clicking empty space also returns fallbackPOSIXPath; passing distinct paths distinguishes
    // parent link segments from current/empty hits.
    std::vector<std::string> hit_paths;
    for( CGFloat x = 0.0; x < 600.0; x += 4.0 ) {
        NSString *const p = [view posixPathAtViewPoint:NSMakePoint(x, 11.0)
                                     fallbackPOSIXPath:@"/Users/developer/Workspace/Projects/NimbleCommander"
                                             plainPath:nil];
        if( p ) {
            const std::string s = ToUTF8(p);
            if( hit_paths.empty() || hit_paths.back() != s )
                hit_paths.push_back(s);
        }
    }
    // Expect leading empty space (fallback), then "/", "/Users", "/Users/developer",
    // "/Users/developer/Workspace", "/Users/developer/Workspace/Projects", then current/trailing space.
    CHECK(std::ranges::find(hit_paths, "/") != hit_paths.end());
    CHECK(std::ranges::find(hit_paths, "/Users") != hit_paths.end());
    CHECK(std::ranges::find(hit_paths, "/Users/developer") != hit_paths.end());
    CHECK(std::ranges::find(hit_paths, "/Users/developer/Workspace") != hit_paths.end());
    CHECK(std::ranges::find(hit_paths, "/Users/developer/Workspace/Projects") != hit_paths.end());
    CHECK(hit_paths.back() == "/Users/developer/Workspace/Projects/NimbleCommander");

    // Render wide view (with hover pill) to bitmap and verify non-empty ink.
    view.hoveredSegmentIndex = 2;
    {
        NSBitmapImageRep *const rep = [view bitmapImageRepForCachingDisplayInRect:view.bounds];
        REQUIRE(rep != nil);
        [view cacheDisplayInRect:view.bounds toBitmapImageRep:rep];
        bool has_ink = false;
        for( NSInteger y = 0; y < rep.pixelsHigh && !has_ink; ++y )
            for( NSInteger x = 0; x < rep.pixelsWide && !has_ink; ++x )
                if( [rep colorAtX:x y:y].alphaComponent > 0.05 )
                    has_ink = true;
        CHECK(has_ink);
    }

    // Medium-narrow width: truncates leading segments ("/" and "/Users") while keeping trailing
    // parent ("Projects") and current folder ("NimbleCommander") clickable.
    view.frame = NSMakeRect(0, 0, 220, 22);
    [view layout];

    std::vector<std::string> narrow_hits;
    for( CGFloat x = 0.0; x < 220.0; x += 4.0 ) {
        NSString *const p = [view posixPathAtViewPoint:NSMakePoint(x, 11.0)
                                     fallbackPOSIXPath:@"/fallback"
                                             plainPath:nil];
        if( p && ![p isEqualToString:@"/fallback"] ) {
            const std::string s = ToUTF8(p);
            if( narrow_hits.empty() || narrow_hits.back() != s )
                narrow_hits.push_back(s);
        }
    }
    REQUIRE(!narrow_hits.empty());
    CHECK(std::ranges::find(narrow_hits, "/") == narrow_hits.end()); // root was truncated
    CHECK(narrow_hits.back() == "/Users/developer/Workspace/Projects");

    // Render truncated view and verify no crash/exception.
    {
        NSBitmapImageRep *const rep = [view bitmapImageRepForCachingDisplayInRect:view.bounds];
        REQUIRE(rep != nil);
        CHECK_NOTHROW([view cacheDisplayInRect:view.bounds toBitmapImageRep:rep]);
    }

    // Widening back restores full trail without re-setting breadcrumbs.
    view.frame = NSMakeRect(0, 0, 600, 22);
    [view layout];
    std::vector<std::string> restored_hits;
    for( CGFloat x = 0.0; x < 600.0; x += 4.0 ) {
        NSString *const p = [view posixPathAtViewPoint:NSMakePoint(x, 11.0)
                                     fallbackPOSIXPath:@"/fallback"
                                             plainPath:nil];
        if( p && ![p isEqualToString:@"/fallback"] ) {
            const std::string s = ToUTF8(p);
            if( restored_hits.empty() || restored_hits.back() != s )
                restored_hits.push_back(s);
        }
    }
    REQUIRE(!restored_hits.empty());
    CHECK(restored_hits.front() == "/");
}
