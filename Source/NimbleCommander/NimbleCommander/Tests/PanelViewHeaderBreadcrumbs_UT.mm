// Copyright (C) 2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "Tests.h"

#include <Base/CFPtr.h>
#include <Base/algo.h>
#include <Config/ConfigImpl.h>
#include <Config/Json.h>
#include <Config/NonPersistentOverwritesStorage.h>
#include <CoreText/CoreText.h>
#include <QuartzCore/QuartzCore.h>
#include <NimbleCommander/Core/Theming/Theme.h>
#include <NimbleCommander/Core/Theming/ThemesManager.h>
#include <NimbleCommander/States/FilePanels/Brief/PanelBriefView.h>
#include <NimbleCommander/States/FilePanels/Brief/PanelBriefViewCollectionViewItem.h>
#include <NimbleCommander/States/FilePanels/Brief/PanelBriefViewItemCarrier.h>
#include <NimbleCommander/States/FilePanels/List/PanelListView.h>
#include <NimbleCommander/States/FilePanels/List/PanelListViewGeometry.h>
#include <NimbleCommander/States/FilePanels/List/PanelListViewNameView.h>
#include <NimbleCommander/States/FilePanels/List/PanelListViewRowView.h>
#include <NimbleCommander/States/FilePanels/List/PanelListViewSizeView.h>
#include <NimbleCommander/States/FilePanels/List/PanelListViewTagsView.h>
#include <NimbleCommander/States/FilePanels/NCPanelBreadcrumbsView.h>
#include <NimbleCommander/States/FilePanels/NCPanelPathBarPresentation.h>
#include <NimbleCommander/States/FilePanels/PanelViewHeader.h>
#include <NimbleCommander/States/FilePanels/PanelViewHeaderTheme.h>
#include <VFS/VFSListingInput.h>
#include <algorithm>
#include <cmath>
#include <objc/runtime.h>
#include <sys/dirent.h>
#include <sys/stat.h>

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

@interface NCPanelCoreTextTestListView : NCPanelListView
@property(nonatomic) NSFont *testFont;
@end

@implementation NCPanelCoreTextTestListView {
    NSFont *m_TestFont;
    nc::panel::PanelListViewGeometry m_TestGeometry;
}

@synthesize testFont = m_TestFont;

- (instancetype)initWithFont:(NSFont *)_font
{
    self = [super initWithFrame:NSMakeRect(0, 0, 400, 100)];
    if( self ) {
        m_TestFont = _font;
        m_TestGeometry = nc::panel::PanelListViewGeometry(_font, 1, 0);
    }
    return self;
}

- (NSFont *)font
{
    return m_TestFont;
}

- (void)setTestFont:(NSFont *)testFont
{
    m_TestFont = testFont;
    m_TestGeometry = nc::panel::PanelListViewGeometry(testFont, 1, 0);
}

- (const nc::panel::PanelListViewGeometry &)geometry
{
    return m_TestGeometry;
}

@end

@interface NCPanelCoreTextTestRowView : PanelListViewRowView
@property(nonatomic) NSColor *overrideBackgroundColor;
@property(nonatomic) NSColor *overrideTextColor;
@property(nonatomic) NSColor *overrideSecondaryTextColor;
@property(nonatomic) NSColor *overrideTagAccentColor;
@end

@implementation NCPanelCoreTextTestRowView {
    NSColor *m_OverrideBackgroundColor;
    NSColor *m_OverrideTextColor;
    NSColor *m_OverrideSecondaryTextColor;
    NSColor *m_OverrideTagAccentColor;
}

@synthesize overrideBackgroundColor = m_OverrideBackgroundColor;
@synthesize overrideTextColor = m_OverrideTextColor;
@synthesize overrideSecondaryTextColor = m_OverrideSecondaryTextColor;
@synthesize overrideTagAccentColor = m_OverrideTagAccentColor;

- (NSColor *)rowBackgroundColor
{
    return m_OverrideBackgroundColor ?: [super rowBackgroundColor];
}

- (NSColor *)rowTextColor
{
    return m_OverrideTextColor ?: [super rowTextColor];
}

- (NSColor *)rowSecondaryTextColor
{
    return m_OverrideSecondaryTextColor ?: [super rowSecondaryTextColor];
}

- (NSColor *)tagAccentColor
{
    return m_OverrideTagAccentColor ?: [super tagAccentColor];
}

- (PanelListViewNameView *)nameView
{
    for( NSView *child in self.subviews )
        if( [child isKindOfClass:PanelListViewNameView.class] )
            return static_cast<PanelListViewNameView *>(child);
    return nil;
}

@end

namespace {

nc::ThemesManager &EnsurePanelViewsTestTheme()
{
    static constexpr auto kJson = R"({"current":"Light","themes":{"themes_v1":[
        {"themeName":"Light","themeAppearance":"light","filePanelsBriefFont":"@systemFont,13"},
        {"themeName":"Dark","themeAppearance":"dark","filePanelsBriefFont":"@systemFont,13"}
    ]}})";
    [[clang::no_destroy]] static nc::config::ConfigImpl cfg{
        kJson, std::make_shared<nc::config::NonPersistentOverwritesStorage>("")};
    [[clang::no_destroy]] static nc::ThemesManager mgr{cfg, "current", "themes", true};
    return mgr;
}

CTLineRef InspectCFPtrLineIvar(id _obj, const char *_ivar_name)
{
    const Ivar ivar = class_getInstanceVariable(object_getClass(_obj), _ivar_name);
    REQUIRE(ivar != nullptr);
    const void *const raw = (__bridge const void *)_obj;
    const auto *ptr =
        reinterpret_cast<const nc::base::CFPtr<CTLineRef> *>(static_cast<const char *>(raw) + ivar_getOffset(ivar));
    return ptr->get();
}

NSBitmapImageRep *RenderViewWithAppearance(NSView *_view, NSAppearanceName _appearance_name)
{
    NSAppearance *const appearance = [NSAppearance appearanceNamed:_appearance_name];
    _view.appearance = appearance;
    __block NSBitmapImageRep *rep = nil;
    [appearance performAsCurrentDrawingAppearance:^{
      rep = [_view bitmapImageRepForCachingDisplayInRect:_view.bounds];
      REQUIRE(rep != nil);
      [_view cacheDisplayInRect:_view.bounds toBitmapImageRep:rep];
    }];
    return rep;
}

struct RenderedInkStats {
    int non_background_pixels = 0;
    int red_dominant_pixels = 0;
    int blue_dominant_pixels = 0;
    int min_ink_x = std::numeric_limits<int>::max();
    int max_ink_x = -1;
};

RenderedInkStats MeasureInkAgainstBackground(NSBitmapImageRep *_rep, NSColor *_bg)
{
    RenderedInkStats stats;
    NSColor *const bg_srgb = [_bg colorUsingColorSpace:NSColorSpace.sRGBColorSpace];
    REQUIRE(bg_srgb != nil);
    const CGFloat bg_r = bg_srgb.redComponent;
    const CGFloat bg_g = bg_srgb.greenComponent;
    const CGFloat bg_b = bg_srgb.blueComponent;

    for( NSInteger y = 0; y < _rep.pixelsHigh; ++y ) {
        for( NSInteger x = 0; x < _rep.pixelsWide; ++x ) {
            NSColor *const px = [[_rep colorAtX:x y:y] colorUsingColorSpace:NSColorSpace.sRGBColorSpace];
            if( !px )
                continue;
            const CGFloat dr = std::abs(px.redComponent - bg_r);
            const CGFloat dg = std::abs(px.greenComponent - bg_g);
            const CGFloat db = std::abs(px.blueComponent - bg_b);
            if( dr + dg + db > 0.08 ) {
                ++stats.non_background_pixels;
                stats.min_ink_x = std::min(stats.min_ink_x, static_cast<int>(x));
                stats.max_ink_x = std::max(stats.max_ink_x, static_cast<int>(x));
                if( px.redComponent > px.greenComponent + 0.25 && px.redComponent > px.blueComponent + 0.25 )
                    ++stats.red_dominant_pixels;
                if( px.blueComponent > px.redComponent + 0.25 && px.blueComponent > px.greenComponent + 0.25 )
                    ++stats.blue_dominant_pixels;
            }
        }
    }
    return stats;
}

bool BitmapsDiffer(NSBitmapImageRep *_a, NSBitmapImageRep *_b)
{
    if( _a.pixelsWide != _b.pixelsWide || _a.pixelsHigh != _b.pixelsHigh )
        return true;
    for( NSInteger y = 0; y < _a.pixelsHigh; ++y ) {
        for( NSInteger x = 0; x < _a.pixelsWide; ++x ) {
            NSColor *const ca = [[_a colorAtX:x y:y] colorUsingColorSpace:NSColorSpace.sRGBColorSpace];
            NSColor *const cb = [[_b colorAtX:x y:y] colorUsingColorSpace:NSColorSpace.sRGBColorSpace];
            if( !ca || !cb )
                continue;
            if( std::abs(ca.redComponent - cb.redComponent) + std::abs(ca.greenComponent - cb.greenComponent) +
                    std::abs(ca.blueComponent - cb.blueComponent) >
                0.08 )
                return true;
        }
    }
    return false;
}

nc::utility::Tags::Tag MakeTestTag(std::string_view _label, nc::utility::Tags::Color _color)
{
    return nc::utility::Tags::Tag{nc::utility::Tags::Tag::Internalize(_label), _color};
}

VFSListingItem MakeTestListingItem(std::string _name,
                                   bool _is_dir,
                                   uint64_t _size,
                                   bool _is_symlink = false,
                                   std::vector<nc::utility::Tags::Tag> _tags = {})
{
    nc::vfs::ListingInput input;
    input.hosts[0] = VFSHost::DummyHost();
    input.directories[0] = "/tmp/";
    input.filenames.emplace_back(std::move(_name));
    input.unix_modes.emplace_back(_is_dir ? (S_IFDIR | 0755) : (S_IFREG | 0644));
    input.unix_types.emplace_back(_is_symlink ? DT_LNK : (_is_dir ? DT_DIR : DT_REG));
    if( !_is_dir && _size != nc::vfs::ListingInput::unknown_size )
        input.sizes.insert(0, _size);
    if( _is_symlink )
        input.symlinks.insert(0, "/tmp/target");
    if( !_tags.empty() )
        input.tags[0] = std::move(_tags);
    return VFSListing::Build(std::move(input))->Item(0);
}

} // namespace

TEST_CASE("PanelListViewSizeView CoreText rendering, right-alignment, color caching, and reuse")
{
    [NSApplication sharedApplication];
    EnsurePanelViewsTestTheme();

    NCPanelCoreTextTestListView *const list_view =
        [[NCPanelCoreTextTestListView alloc] initWithFont:[NSFont systemFontOfSize:13.]];
    const auto file_item = MakeTestListingItem("report.bin", false, 24576);
    const auto dir_item = MakeTestListingItem("Documents", true, nc::vfs::ListingInput::unknown_size);
    const auto dotdot_item = MakeTestListingItem("..", true, nc::vfs::ListingInput::unknown_size);
    const auto no_size_item = MakeTestListingItem("mystery", false, nc::vfs::ListingInput::unknown_size);

    NCPanelCoreTextTestRowView *const row = [[NCPanelCoreTextTestRowView alloc] initWithItem:file_item];
    row.listView = list_view;
    row.overrideBackgroundColor = NSColor.whiteColor;
    row.overrideSecondaryTextColor = [NSColor colorWithSRGBRed:0.9 green:0.05 blue:0.05 alpha:1.0];

    PanelListViewSizeView *const view = [[PanelListViewSizeView alloc] initWithFrame:NSMakeRect(0, 0, 120, 20)];
    [view setSizeWithItem:file_item andVD:nc::panel::data::ItemVolatileData{}];
    [row addSubview:view];
    view.frame = NSMakeRect(0, 0, 120, 20);

    const CTLineRef line_before_color_flip = InspectCFPtrLineIvar(view, "m_Line");
    REQUIRE(line_before_color_flip != nullptr);

    // Aqua rendering: non-empty red ink right-aligned in the view.
    NSBitmapImageRep *const aqua_rep = RenderViewWithAppearance(view, NSAppearanceNameAqua);
    const auto aqua_stats = MeasureInkAgainstBackground(aqua_rep, NSColor.whiteColor);
    CHECK(aqua_stats.non_background_pixels > 10);
    CHECK(aqua_stats.red_dominant_pixels > 10);
    CHECK(aqua_stats.min_ink_x > aqua_rep.pixelsWide / 3); // right-aligned

    // Color flip must NOT rebuild CTLineRef, yet updates rendered pixel color.
    row.overrideSecondaryTextColor = [NSColor colorWithSRGBRed:0.05 green:0.1 blue:0.95 alpha:1.0];
    [view buildPresentation];
    CHECK(InspectCFPtrLineIvar(view, "m_Line") == line_before_color_flip);
    NSBitmapImageRep *const blue_rep = RenderViewWithAppearance(view, NSAppearanceNameAqua);
    const auto blue_stats = MeasureInkAgainstBackground(blue_rep, NSColor.whiteColor);
    CHECK(blue_stats.blue_dominant_pixels > 10);
    CHECK(blue_stats.red_dominant_pixels == 0);

    // DarkAqua rendering + narrow clipping without crash.
    row.overrideBackgroundColor = [NSColor colorWithSRGBRed:0.1 green:0.1 blue:0.1 alpha:1.0];
    row.overrideSecondaryTextColor = NSColor.whiteColor;
    [view buildPresentation];
    CHECK(InspectCFPtrLineIvar(view, "m_Line") == line_before_color_flip);
    NSBitmapImageRep *const dark_rep = RenderViewWithAppearance(view, NSAppearanceNameDarkAqua);
    CHECK(MeasureInkAgainstBackground(dark_rep, row.overrideBackgroundColor).non_background_pixels > 10);

    view.frame = NSMakeRect(0, 0, 20, 20);
    CHECK_NOTHROW(RenderViewWithAppearance(view, NSAppearanceNameDarkAqua));
    view.frame = NSMakeRect(0, 0, 120, 20);

    // Reuse: Folder -> prepareForReuse -> Folder keeps the cached CTLineRef!
    [view setSizeWithItem:dir_item andVD:nc::panel::data::ItemVolatileData{}];
    const CTLineRef folder_line = InspectCFPtrLineIvar(view, "m_Line");
    REQUIRE(folder_line != nullptr);
    [view removeFromSuperview];
    [view prepareForReuse];
    [view setSizeWithItem:dir_item andVD:nc::panel::data::ItemVolatileData{}];
    [row addSubview:view];
    CHECK(InspectCFPtrLineIvar(view, "m_Line") == folder_line);
    CHECK(MeasureInkAgainstBackground(RenderViewWithAppearance(view, NSAppearanceNameDarkAqua),
                                      row.overrideBackgroundColor)
              .non_background_pixels > 10);

    // Up ("..") and missing size clear properly.
    const nc::base::CFPtr<CTLineRef> saved_folder_line{folder_line};
    [view setSizeWithItem:dotdot_item andVD:nc::panel::data::ItemVolatileData{}];
    CHECK(InspectCFPtrLineIvar(view, "m_Line") != nullptr);
    CHECK(InspectCFPtrLineIvar(view, "m_Line") != saved_folder_line.get());
    [view setSizeWithItem:no_size_item andVD:nc::panel::data::ItemVolatileData{}];
    CHECK(InspectCFPtrLineIvar(view, "m_Line") == nullptr);
    CHECK(MeasureInkAgainstBackground(RenderViewWithAppearance(view, NSAppearanceNameDarkAqua),
                                      row.overrideBackgroundColor)
              .non_background_pixels == 0);
}

TEST_CASE("PanelListViewNameView CoreText rendering, truncation, QuickSearch underline, symlink, tags, and reuse")
{
    [NSApplication sharedApplication];
    EnsurePanelViewsTestTheme();

    NCPanelCoreTextTestListView *const list_view =
        [[NCPanelCoreTextTestListView alloc] initWithFont:[NSFont systemFontOfSize:13.]];
    const auto regular_item = MakeTestListingItem("MMMMMMMMMM", false, 100, false);
    const auto symlink_item = MakeTestListingItem("MMMMMMMMMM", false, 100, true);

    NCPanelCoreTextTestRowView *const row = [[NCPanelCoreTextTestRowView alloc] initWithItem:regular_item];
    row.listView = list_view;
    row.overrideBackgroundColor = NSColor.whiteColor;
    row.overrideTextColor = [NSColor colorWithSRGBRed:0.9 green:0.05 blue:0.05 alpha:1.0];

    PanelListViewNameView *const view = [[PanelListViewNameView alloc] initWithFrame:NSMakeRect(0, 0, 220, 20)];
    [row addSubview:view];
    view.frame = NSMakeRect(0, 0, 220, 20);
    [view setFilename:@"MMMMMMMMMM" andTags:{}];

    const CTLineRef base_line = InspectCFPtrLineIvar(view, "m_BaseLine");
    REQUIRE(base_line != nullptr);

    // Baseline render without QuickSearch highlight.
    NSBitmapImageRep *const plain_rep = RenderViewWithAppearance(view, NSAppearanceNameAqua);
    const auto plain_stats = MeasureInkAgainstBackground(plain_rep, NSColor.whiteColor);
    CHECK(plain_stats.red_dominant_pixels > 20);

    // QuickSearch highlight adds red underline pixels below the baseline (not black!).
    const nc::base::CFPtr<CTLineRef> saved_base_line{base_line};
    const nc::panel::data::QuickSearchHighlight::Range hl_ranges[] = {{0, 10}};
    row.qsHighlight = nc::panel::data::QuickSearchHighlight{hl_ranges};
    [view buildPresentation];
    const CTLineRef highlighted_line = InspectCFPtrLineIvar(view, "m_BaseLine");
    REQUIRE(highlighted_line != nullptr);
    CHECK(highlighted_line != saved_base_line.get());

    NSBitmapImageRep *const hl_rep = RenderViewWithAppearance(view, NSAppearanceNameAqua);
    const auto hl_stats = MeasureInkAgainstBackground(hl_rep, NSColor.whiteColor);
    CHECK(hl_stats.red_dominant_pixels > plain_stats.red_dominant_pixels);
    CHECK(BitmapsDiffer(plain_rep, hl_rep));

    // Color change must NOT rebuild m_BaseLine, yet switches both text and underline color to blue.
    row.overrideTextColor = [NSColor colorWithSRGBRed:0.05 green:0.1 blue:0.95 alpha:1.0];
    [view buildPresentation];
    CHECK(InspectCFPtrLineIvar(view, "m_BaseLine") == highlighted_line);
    NSBitmapImageRep *const blue_hl_rep = RenderViewWithAppearance(view, NSAppearanceNameAqua);
    const auto blue_hl_stats = MeasureInkAgainstBackground(blue_hl_rep, NSColor.whiteColor);
    CHECK(blue_hl_stats.blue_dominant_pixels > 20);
    CHECK(blue_hl_stats.red_dominant_pixels == 0);

    // Symlink toggle does NOT rebuild m_BaseLine.
    row.item = symlink_item;
    [view buildPresentation];
    CHECK(InspectCFPtrLineIvar(view, "m_BaseLine") == highlighted_line);
    CHECK_NOTHROW(RenderViewWithAppearance(view, NSAppearanceNameDarkAqua));

    // Head, Middle, and Tail truncation modes on a long filename at narrow width produce distinct renderings
    // while keeping m_BaseLine cached (zero base-line rebuild!).
    row.qsHighlight = {};
    row.overrideBackgroundColor = NSColor.whiteColor;
    row.overrideTextColor = NSColor.blackColor;
    [view setFilename:@"AAAA_Prefix_Middle_Part_Suffix_ZZZZ.txt" andTags:{}];
    const CTLineRef long_base_line = InspectCFPtrLineIvar(view, "m_BaseLine");
    REQUIRE(long_base_line != nullptr);

    view.frame = NSMakeRect(0, 0, 120, 20);
    view.trimmingMode = nc::panel::PanelViewFilenameTrimming::Heading;
    NSBitmapImageRep *const head_rep = RenderViewWithAppearance(view, NSAppearanceNameAqua);
    const nc::base::CFPtr<CTLineRef> saved_head_trunc{InspectCFPtrLineIvar(view, "m_TruncatedLine")};
    REQUIRE(saved_head_trunc.get() != nullptr);
    CHECK(InspectCFPtrLineIvar(view, "m_BaseLine") == long_base_line);
    // Repeated render at identical width/mode reuses cached truncated line.
    RenderViewWithAppearance(view, NSAppearanceNameAqua);
    CHECK(InspectCFPtrLineIvar(view, "m_TruncatedLine") == saved_head_trunc.get());

    view.trimmingMode = nc::panel::PanelViewFilenameTrimming::Middle;
    NSBitmapImageRep *const mid_rep = RenderViewWithAppearance(view, NSAppearanceNameAqua);
    const nc::base::CFPtr<CTLineRef> saved_mid_trunc{InspectCFPtrLineIvar(view, "m_TruncatedLine")};
    REQUIRE(saved_mid_trunc.get() != nullptr);
    CHECK(saved_mid_trunc.get() != saved_head_trunc.get());
    CHECK(InspectCFPtrLineIvar(view, "m_BaseLine") == long_base_line);

    view.trimmingMode = nc::panel::PanelViewFilenameTrimming::Trailing;
    NSBitmapImageRep *const tail_rep = RenderViewWithAppearance(view, NSAppearanceNameAqua);
    const nc::base::CFPtr<CTLineRef> saved_tail_trunc{InspectCFPtrLineIvar(view, "m_TruncatedLine")};
    REQUIRE(saved_tail_trunc.get() != nullptr);
    CHECK(saved_tail_trunc.get() != saved_mid_trunc.get());
    CHECK(InspectCFPtrLineIvar(view, "m_BaseLine") == long_base_line);

    // Resizing to a different truncated width recomputes only m_TruncatedLine, not m_BaseLine.
    view.frame = NSMakeRect(0, 0, 95, 20);
    RenderViewWithAppearance(view, NSAppearanceNameAqua);
    CHECK(InspectCFPtrLineIvar(view, "m_BaseLine") == long_base_line);
    CHECK(InspectCFPtrLineIvar(view, "m_TruncatedLine") != nullptr);
    CHECK(InspectCFPtrLineIvar(view, "m_TruncatedLine") != saved_tail_trunc.get());

    CHECK(BitmapsDiffer(head_rep, mid_rep));
    CHECK(BitmapsDiffer(mid_rep, tail_rep));
    CHECK(BitmapsDiffer(head_rep, tail_rep));

    // Finder tags + Unicode/CJK/RTL/Emoji + DarkAqua + reuse + dragAndDropHitTest.
    const std::vector<nc::utility::Tags::Tag> tags = {
        MakeTestTag("Red", nc::utility::Tags::Color::Red),
        MakeTestTag("Blue", nc::utility::Tags::Color::Blue),
    };
    row.overrideBackgroundColor = [NSColor colorWithSRGBRed:0.12 green:0.12 blue:0.14 alpha:1.0];
    row.overrideTextColor = NSColor.whiteColor;
    [view setFilename:@"中文_ملف_🎉_test.txt" andTags:tags];
    view.frame = NSMakeRect(0, 0, 220, 20);
    NSBitmapImageRep *const unicode_rep = RenderViewWithAppearance(view, NSAppearanceNameDarkAqua);
    CHECK(MeasureInkAgainstBackground(unicode_rep, row.overrideBackgroundColor).non_background_pixels > 20);
    CHECK([view dragAndDropHitTest:NSMakePoint(40, 10)]);

    [view removeFromSuperview];
    [view prepareForReuse];
    [row addSubview:view];
    [view setFilename:@"short.txt" andTags:{}];
    CHECK(InspectCFPtrLineIvar(view, "m_BaseLine") != nullptr);
    CHECK_NOTHROW(RenderViewWithAppearance(view, NSAppearanceNameAqua));
}

TEST_CASE("NCPanelListViewTagsView CoreText rendering, truncation, color caching, and reuse")
{
    [NSApplication sharedApplication];
    EnsurePanelViewsTestTheme();

    NCPanelCoreTextTestListView *const list_view =
        [[NCPanelCoreTextTestListView alloc] initWithFont:[NSFont systemFontOfSize:13.]];
    const auto item = MakeTestListingItem("tagged.txt", false, 42);
    NCPanelCoreTextTestRowView *const row = [[NCPanelCoreTextTestRowView alloc] initWithItem:item];
    row.listView = list_view;
    row.overrideBackgroundColor = NSColor.whiteColor;
    row.overrideSecondaryTextColor = [NSColor colorWithSRGBRed:0.9 green:0.05 blue:0.05 alpha:1.0];

    NCPanelListViewTagsView *const view = [[NCPanelListViewTagsView alloc] initWithFrame:NSMakeRect(0, 0, 220, 20)];
    const std::vector<nc::utility::Tags::Tag> tags = {
        MakeTestTag("Important", nc::utility::Tags::Color::Red),
        MakeTestTag("ProjectAlpha", nc::utility::Tags::Color::Blue),
        MakeTestTag("ReviewPending", nc::utility::Tags::Color::Yellow),
    };
    [view setTags:tags];
    [row addSubview:view];
    view.frame = NSMakeRect(0, 0, 220, 20);

    const CTLineRef base_line = InspectCFPtrLineIvar(view, "m_BaseLine");
    REQUIRE(base_line != nullptr);

    NSBitmapImageRep *const wide_rep = RenderViewWithAppearance(view, NSAppearanceNameAqua);
    CHECK(MeasureInkAgainstBackground(wide_rep, NSColor.whiteColor).red_dominant_pixels > 20);

    // Narrow width truncates via m_TruncatedLine without rebuilding m_BaseLine.
    view.frame = NSMakeRect(0, 0, 80, 20);
    NSBitmapImageRep *const narrow_rep = RenderViewWithAppearance(view, NSAppearanceNameAqua);
    CHECK(MeasureInkAgainstBackground(narrow_rep, NSColor.whiteColor).red_dominant_pixels > 10);
    CHECK(InspectCFPtrLineIvar(view, "m_BaseLine") == base_line);
    CHECK(InspectCFPtrLineIvar(view, "m_TruncatedLine") != nullptr);

    // Color change skips m_BaseLine rebuild and updates rendered pixel color.
    row.overrideSecondaryTextColor = [NSColor colorWithSRGBRed:0.05 green:0.1 blue:0.95 alpha:1.0];
    [view buildPresentation];
    CHECK(InspectCFPtrLineIvar(view, "m_BaseLine") == base_line);
    NSBitmapImageRep *const blue_rep = RenderViewWithAppearance(view, NSAppearanceNameDarkAqua);
    CHECK(MeasureInkAgainstBackground(blue_rep, NSColor.whiteColor).blue_dominant_pixels > 10);

    // prepareForReuse clears state cleanly.
    [view removeFromSuperview];
    [view prepareForReuse];
    CHECK(InspectCFPtrLineIvar(view, "m_BaseLine") == nullptr);
    [row addSubview:view];
    [view setTags:{}];
    CHECK(MeasureInkAgainstBackground(RenderViewWithAppearance(view, NSAppearanceNameAqua), NSColor.whiteColor)
              .non_background_pixels == 0);
}

TEST_CASE("PanelBriefViewItemCarrier CoreText rendering, truncation, QuickSearch underline, color caching, and tags")
{
    [NSApplication sharedApplication];
    EnsurePanelViewsTestTheme();

    PanelBriefViewItem *const controller = [[PanelBriefViewItem alloc] initWithNibName:nil bundle:nil];
    PanelBriefViewItemCarrier *const carrier = static_cast<PanelBriefViewItemCarrier *>(controller.view);
    REQUIRE(carrier != nil);

    PanelBriefViewItemLayoutConstants lc{};
    lc.inset_left = 7;
    lc.inset_top = 1;
    lc.inset_right = 5;
    lc.inset_bottom = 1;
    lc.icon_size = 16;
    lc.font_baseline = 5;
    lc.item_height = 20;

    carrier.frame = NSMakeRect(0, 0, 220, 20);
    carrier.layoutConstants = lc;
    carrier.backgroundColor = NSColor.whiteColor;
    carrier.filenameColor = [NSColor colorWithSRGBRed:0.9 green:0.05 blue:0.05 alpha:1.0];
    carrier.filename = @"MMMMMMMMMM";

    const CTLineRef base_line = InspectCFPtrLineIvar(carrier, "m_BaseLine");
    REQUIRE(base_line != nullptr);

    NSBitmapImageRep *const plain_rep = RenderViewWithAppearance(carrier, NSAppearanceNameAqua);
    const auto plain_stats = MeasureInkAgainstBackground(plain_rep, NSColor.whiteColor);
    CHECK(plain_stats.red_dominant_pixels > 20);

    // QuickSearch highlight adds colored underline pixels below the baseline.
    const nc::base::CFPtr<CTLineRef> saved_base_line{base_line};
    const nc::panel::data::QuickSearchHighlight::Range hl_ranges[] = {{0, 10}};
    carrier.qsHighlight = nc::panel::data::QuickSearchHighlight{hl_ranges};
    const CTLineRef hl_line = InspectCFPtrLineIvar(carrier, "m_BaseLine");
    REQUIRE(hl_line != nullptr);
    CHECK(hl_line != saved_base_line.get());

    NSBitmapImageRep *const hl_rep = RenderViewWithAppearance(carrier, NSAppearanceNameAqua);
    const auto hl_stats = MeasureInkAgainstBackground(hl_rep, NSColor.whiteColor);
    CHECK(hl_stats.red_dominant_pixels > plain_stats.red_dominant_pixels);

    // Changing filenameColor must NOT rebuild m_BaseLine, yet changes rendered ink to blue.
    carrier.filenameColor = [NSColor colorWithSRGBRed:0.05 green:0.1 blue:0.95 alpha:1.0];
    CHECK(InspectCFPtrLineIvar(carrier, "m_BaseLine") == hl_line);
    NSBitmapImageRep *const blue_rep = RenderViewWithAppearance(carrier, NSAppearanceNameAqua);
    const auto blue_stats = MeasureInkAgainstBackground(blue_rep, NSColor.whiteColor);
    CHECK(blue_stats.blue_dominant_pixels > 20);
    CHECK(blue_stats.red_dominant_pixels == 0);

    // Head, Middle, and Tail truncation modes on a long filename at narrow width.
    carrier.qsHighlight = {};
    carrier.filenameColor = NSColor.blackColor;
    carrier.filename = @"AAAA_Brief_Long_Middle_Filename_ZZZZ.txt";
    const CTLineRef long_line = InspectCFPtrLineIvar(carrier, "m_BaseLine");
    REQUIRE(long_line != nullptr);

    carrier.frame = NSMakeRect(0, 0, 120, 20);
    carrier.trimmingMode = nc::panel::PanelViewFilenameTrimming::Heading;
    NSBitmapImageRep *const head_rep = RenderViewWithAppearance(carrier, NSAppearanceNameAqua);
    const nc::base::CFPtr<CTLineRef> saved_head_trunc{InspectCFPtrLineIvar(carrier, "m_TruncatedLine")};
    REQUIRE(saved_head_trunc.get() != nullptr);
    RenderViewWithAppearance(carrier, NSAppearanceNameAqua);
    CHECK(InspectCFPtrLineIvar(carrier, "m_TruncatedLine") == saved_head_trunc.get());

    carrier.trimmingMode = nc::panel::PanelViewFilenameTrimming::Middle;
    NSBitmapImageRep *const mid_rep = RenderViewWithAppearance(carrier, NSAppearanceNameAqua);
    carrier.trimmingMode = nc::panel::PanelViewFilenameTrimming::Trailing;
    NSBitmapImageRep *const tail_rep = RenderViewWithAppearance(carrier, NSAppearanceNameAqua);
    const nc::base::CFPtr<CTLineRef> saved_tail_trunc{InspectCFPtrLineIvar(carrier, "m_TruncatedLine")};
    REQUIRE(saved_tail_trunc.get() != nullptr);
    CHECK(InspectCFPtrLineIvar(carrier, "m_BaseLine") == long_line);
    CHECK(BitmapsDiffer(head_rep, mid_rep));
    CHECK(BitmapsDiffer(mid_rep, tail_rep));

    carrier.frame = NSMakeRect(0, 0, 95, 20);
    RenderViewWithAppearance(carrier, NSAppearanceNameAqua);
    CHECK(InspectCFPtrLineIvar(carrier, "m_BaseLine") == long_line);
    CHECK(InspectCFPtrLineIvar(carrier, "m_TruncatedLine") != nullptr);
    CHECK(InspectCFPtrLineIvar(carrier, "m_TruncatedLine") != saved_tail_trunc.get());

    // Symlink, Finder tags via controller item, DarkAqua, and tiny width.
    const std::vector<nc::utility::Tags::Tag> tags = {
        MakeTestTag("Green", nc::utility::Tags::Color::Green),
    };
    const auto tagged_item = MakeTestListingItem("中文_ملف_🎉.txt", false, 10, true, tags);
    [controller setItem:tagged_item];
    carrier.backgroundColor = [NSColor colorWithSRGBRed:0.12 green:0.12 blue:0.14 alpha:1.0];
    carrier.filenameColor = NSColor.whiteColor;
    carrier.frame = NSMakeRect(0, 0, 220, 20);
    NSBitmapImageRep *const dark_rep = RenderViewWithAppearance(carrier, NSAppearanceNameDarkAqua);
    CHECK(MeasureInkAgainstBackground(dark_rep, carrier.backgroundColor).non_background_pixels > 20);

    carrier.frame = NSMakeRect(0, 0, 12, 20);
    CHECK_NOTHROW(RenderViewWithAppearance(carrier, NSAppearanceNameDarkAqua));
    carrier.filename = @"";
    CHECK(InspectCFPtrLineIvar(carrier, "m_BaseLine") == nullptr);
    CHECK_NOTHROW(RenderViewWithAppearance(carrier, NSAppearanceNameAqua));
}

TEST_CASE("PanelListViewNameView prepareForReuse renders zero stale text, icon, symlink, or tags until re-bound")
{
    [NSApplication sharedApplication];
    EnsurePanelViewsTestTheme();

    NCPanelCoreTextTestListView *const list_view =
        [[NCPanelCoreTextTestListView alloc] initWithFont:[NSFont systemFontOfSize:13.]];
    const auto symlink_item = MakeTestListingItem("previous_row.txt", false, 128, true);

    NCPanelCoreTextTestRowView *const row = [[NCPanelCoreTextTestRowView alloc] initWithItem:symlink_item];
    row.listView = list_view;
    row.overrideBackgroundColor = NSColor.whiteColor;
    row.overrideTextColor = [NSColor colorWithSRGBRed:0.9 green:0.05 blue:0.05 alpha:1.0];

    PanelListViewNameView *const view = [[PanelListViewNameView alloc] initWithFrame:NSMakeRect(0, 0, 220, 20)];
    [row addSubview:view];
    view.frame = NSMakeRect(0, 0, 220, 20);

    NSImage *const icon = [NSImage imageWithSize:NSMakeSize(16, 16)
                                         flipped:NO
                                  drawingHandler:^BOOL(NSRect rect) {
                                    [NSColor.greenColor setFill];
                                    NSRectFill(rect);
                                    return YES;
                                  }];
    const std::vector<nc::utility::Tags::Tag> tags = {
        MakeTestTag("Red", nc::utility::Tags::Color::Red),
        MakeTestTag("Blue", nc::utility::Tags::Color::Blue),
    };
    [view setFilename:@"previous_row.txt" andTags:tags];
    view.icon = icon;

    const auto before_stats =
        MeasureInkAgainstBackground(RenderViewWithAppearance(view, NSAppearanceNameAqua), NSColor.whiteColor);
    CHECK(before_stats.non_background_pixels > 40);
    CHECK(before_stats.red_dominant_pixels > 10);

    // Recycle view and attach to a row WITHOUT calling setFilename:andTags: yet.
    [view removeFromSuperview];
    [view prepareForReuse];
    CHECK(view.icon == nil);
    CHECK(InspectCFPtrLineIvar(view, "m_BaseLine") == nullptr);

    [row addSubview:view];
    view.frame = NSMakeRect(0, 0, 220, 20);

    const auto recycled_stats =
        MeasureInkAgainstBackground(RenderViewWithAppearance(view, NSAppearanceNameAqua), NSColor.whiteColor);
    CHECK(recycled_stats.non_background_pixels == 0);

    // Once setFilename:andTags: is called, the fresh row renders normally.
    [view setFilename:@"fresh_row.txt" andTags:{}];
    CHECK(InspectCFPtrLineIvar(view, "m_BaseLine") != nullptr);
    const auto fresh_stats =
        MeasureInkAgainstBackground(RenderViewWithAppearance(view, NSAppearanceNameAqua), NSColor.whiteColor);
    CHECK(fresh_stats.non_background_pixels > 15);
    CHECK(fresh_stats.red_dominant_pixels > 15);
}

TEST_CASE("Panel views viewDidChangeEffectiveAppearance and theme edits dirty views without rebuilding CTLineRef")
{
    [NSApplication sharedApplication];
    auto &themes_mgr = EnsurePanelViewsTestTheme();
    at_scope_end([&] { themes_mgr.DiscardThemeChanges("Light"); });

    NSWindow *const window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 400, 120)
                                                         styleMask:NSWindowStyleMaskTitled
                                                           backing:NSBackingStoreBuffered
                                                             defer:false];
    window.releasedWhenClosed = false;
    window.appearance = [NSAppearance appearanceNamed:NSAppearanceNameAqua];

    NCPanelCoreTextTestListView *const list_view =
        [[NCPanelCoreTextTestListView alloc] initWithFont:[NSFont systemFontOfSize:13.]];
    const auto item = MakeTestListingItem("document.txt", false, 4096);
    NCPanelCoreTextTestRowView *const row = [[NCPanelCoreTextTestRowView alloc] initWithItem:item];
    row.listView = list_view;
    row.frame = NSMakeRect(0, 0, 400, 20);
    row.overrideBackgroundColor = NSColor.controlBackgroundColor;
    row.overrideTextColor = NSColor.labelColor;
    row.overrideSecondaryTextColor = NSColor.secondaryLabelColor;

    PanelListViewSizeView *const size_view = [[PanelListViewSizeView alloc] initWithFrame:NSMakeRect(0, 0, 80, 20)];
    [size_view setSizeWithItem:item andVD:nc::panel::data::ItemVolatileData{}];
    [row addSubview:size_view];
    size_view.frame = NSMakeRect(0, 0, 80, 20);

    PanelListViewNameView *const name_view = [[PanelListViewNameView alloc] initWithFrame:NSMakeRect(80, 0, 180, 20)];
    [row addSubview:name_view];
    name_view.frame = NSMakeRect(80, 0, 180, 20);
    [name_view setFilename:@"document.txt" andTags:{}];

    NCPanelListViewTagsView *const tags_view =
        [[NCPanelListViewTagsView alloc] initWithFrame:NSMakeRect(260, 0, 120, 20)];
    const std::vector<nc::utility::Tags::Tag> tags = {MakeTestTag("Urgent", nc::utility::Tags::Color::Red)};
    [tags_view setTags:tags];
    [row addSubview:tags_view];
    tags_view.frame = NSMakeRect(260, 0, 120, 20);

    PanelBriefViewItem *const brief_controller = [[PanelBriefViewItem alloc] initWithNibName:nil bundle:nil];
    PanelBriefViewItemCarrier *const carrier = static_cast<PanelBriefViewItemCarrier *>(brief_controller.view);
    REQUIRE(carrier != nil);
    PanelBriefViewItemLayoutConstants lc{};
    lc.inset_left = 7;
    lc.inset_top = 1;
    lc.inset_right = 5;
    lc.inset_bottom = 1;
    lc.icon_size = 16;
    lc.font_baseline = 5;
    lc.item_height = 20;
    carrier.frame = NSMakeRect(0, 30, 220, 20);
    carrier.layoutConstants = lc;
    carrier.backgroundColor = nil;
    carrier.filenameColor = NSColor.labelColor;
    carrier.filename = @"brief_file.txt";

    [window.contentView addSubview:row];
    [window.contentView addSubview:carrier];
    [size_view buildPresentation];
    [name_view buildPresentation];
    [tags_view buildPresentation];
    carrier.filename = @"brief_file.txt";

    const CTLineRef size_line = InspectCFPtrLineIvar(size_view, "m_Line");
    const CTLineRef name_line = InspectCFPtrLineIvar(name_view, "m_BaseLine");
    const CTLineRef tags_line = InspectCFPtrLineIvar(tags_view, "m_BaseLine");
    const CTLineRef brief_line = InspectCFPtrLineIvar(carrier, "m_BaseLine");
    REQUIRE(size_line != nullptr);
    REQUIRE(name_line != nullptr);
    REQUIRE(tags_line != nullptr);
    REQUIRE(brief_line != nullptr);

    auto clear_dirty = [&] {
        for( NSView *const v in @[size_view, name_view, tags_view, carrier] ) {
            [v displayIfNeeded];
            [v.layer displayIfNeeded];
            v.needsDisplay = NO;
        }
        REQUIRE(!size_view.needsDisplay);
        REQUIRE(!name_view.needsDisplay);
        REQUIRE(!tags_view.needsDisplay);
        REQUIRE(!carrier.needsDisplay);
    };

    // Changing effective appearance on the window triggers viewDidChangeEffectiveAppearance,
    // marking all 4 views dirty without rebuilding any cached CTLineRef.
    clear_dirty();
    window.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
    CHECK(size_view.needsDisplay);
    CHECK(name_view.needsDisplay);
    CHECK(tags_view.needsDisplay);
    CHECK(carrier.needsDisplay);
    CHECK(InspectCFPtrLineIvar(size_view, "m_Line") == size_line);
    CHECK(InspectCFPtrLineIvar(name_view, "m_BaseLine") == name_line);
    CHECK(InspectCFPtrLineIvar(tags_view, "m_BaseLine") == tags_line);
    CHECK(InspectCFPtrLineIvar(carrier, "m_BaseLine") == brief_line);

    // Direct viewDidChangeEffectiveAppearance also marks dirty with zero CTLineRef rebuild.
    clear_dirty();
    [size_view viewDidChangeEffectiveAppearance];
    [name_view viewDidChangeEffectiveAppearance];
    [tags_view viewDidChangeEffectiveAppearance];
    [carrier viewDidChangeEffectiveAppearance];
    CHECK(size_view.needsDisplay);
    CHECK(name_view.needsDisplay);
    CHECK(tags_view.needsDisplay);
    CHECK(carrier.needsDisplay);
    CHECK(InspectCFPtrLineIvar(size_view, "m_Line") == size_line);
    CHECK(InspectCFPtrLineIvar(name_view, "m_BaseLine") == name_line);
    CHECK(InspectCFPtrLineIvar(tags_view, "m_BaseLine") == tags_line);
    CHECK(InspectCFPtrLineIvar(carrier, "m_BaseLine") == brief_line);

    // Sync appearance/theme state, then verify no-op presentation sync does not re-dirty.
    [size_view buildPresentation];
    [name_view buildPresentation];
    [tags_view buildPresentation];
    carrier.filename = @"brief_file.txt";
    clear_dirty();
    [size_view buildPresentation];
    [name_view buildPresentation];
    [tags_view buildPresentation];
    carrier.filename = @"brief_file.txt";
    CHECK(!size_view.needsDisplay);
    CHECK(!name_view.needsDisplay);
    CHECK(!tags_view.needsDisplay);
    CHECK(!carrier.needsDisplay);

    // Editing theme grid color / row vertical padding increments Theme::Generation() and must mark
    // all views dirty without rebuilding CTLineRef when font/text/tags/highlight did not change.
    REQUIRE(themes_mgr.SetThemeValue("Light", "filePanelsListGridColor", nc::config::MakeStandaloneString("#ff00ff")));
    [size_view buildPresentation];
    [name_view buildPresentation];
    [tags_view buildPresentation];
    CHECK(size_view.needsDisplay);
    CHECK(name_view.needsDisplay);
    CHECK(tags_view.needsDisplay);
    CHECK(InspectCFPtrLineIvar(size_view, "m_Line") == size_line);
    CHECK(InspectCFPtrLineIvar(name_view, "m_BaseLine") == name_line);
    CHECK(InspectCFPtrLineIvar(tags_view, "m_BaseLine") == tags_line);

    clear_dirty();
    REQUIRE(themes_mgr.SetThemeValue("Light", "filePanelsListRowVerticalPadding", nc::config::Value{4}));
    [size_view buildPresentation];
    [name_view buildPresentation];
    [tags_view buildPresentation];
    CHECK(size_view.needsDisplay);
    CHECK(name_view.needsDisplay);
    CHECK(tags_view.needsDisplay);
    CHECK(InspectCFPtrLineIvar(size_view, "m_Line") == size_line);
    CHECK(InspectCFPtrLineIvar(name_view, "m_BaseLine") == name_line);
    CHECK(InspectCFPtrLineIvar(tags_view, "m_BaseLine") == tags_line);

    clear_dirty();
    REQUIRE(themes_mgr.SetThemeValue("Light", "filePanelsBriefGridColor", nc::config::MakeStandaloneString("#00ffff")));
    carrier.filename = @"brief_file.txt";
    CHECK(carrier.needsDisplay);
    CHECK(InspectCFPtrLineIvar(carrier, "m_BaseLine") == brief_line);

    clear_dirty();
    REQUIRE(themes_mgr.SetThemeValue(
        "Light", "filePanelsBriefRegularEvenRowBackgroundColor", nc::config::MakeStandaloneString("#102030")));
    carrier.filename = @"brief_file.txt";
    CHECK(carrier.needsDisplay);
    CHECK(InspectCFPtrLineIvar(carrier, "m_BaseLine") == brief_line);

    [window close];
}
