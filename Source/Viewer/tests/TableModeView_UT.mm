// Copyright (C) 2026 Nimble Commander-Fork contributors. Subject to GNU General Public License version 3.
#include "Tests.h"
#include "History.h"
#include "TableModeView.h"
#include "Theme.h"
#include "ViewerFooter.h"
#include "ViewerSearchView.h"
#include "ViewerView.h"
#include "ViewerViewController.h"
#include "Highlighting/SettingsStorage.h"
#include <Config/ConfigImpl.h>
#include <Config/NonPersistentOverwritesStorage.h>
#include <CUI/OverlayScrollView.h>
#include <Utility/ActionsShortcutsManager.h>
#include <Utility/TemporaryFileStorageImpl.h>
#include <VFS/FileWindow.h>
#include <VFS/Host.h>
#include <VFS/VFSGenericMemReadOnlyFile.h>
#include <cstdint>
#include <functional>
#include <string>
#include <vector>

#define PREFIX "NCViewerTableModeView "

using namespace nc::viewer;

namespace {

struct DummyTableTheme : Theme {
    [[nodiscard]] NSFont *Font() const override { return [NSFont fontWithName:@"Menlo-Regular" size:13.]; }
    [[nodiscard]] NSColor *OverlayColor() const override { return NSColor.grayColor; }
    [[nodiscard]] NSColor *TextColor() const override { return NSColor.labelColor; }
    [[nodiscard]] NSColor *TextSyntaxCommentColor() const override { return NSColor.secondaryLabelColor; }
    [[nodiscard]] NSColor *TextSyntaxPreprocessorColor() const override { return NSColor.systemOrangeColor; }
    [[nodiscard]] NSColor *TextSyntaxKeywordColor() const override { return NSColor.systemBlueColor; }
    [[nodiscard]] NSColor *TextSyntaxOperatorColor() const override { return NSColor.systemTealColor; }
    [[nodiscard]] NSColor *TextSyntaxIdentifierColor() const override { return NSColor.labelColor; }
    [[nodiscard]] NSColor *TextSyntaxNumberColor() const override { return NSColor.systemRedColor; }
    [[nodiscard]] NSColor *TextSyntaxStringColor() const override { return NSColor.systemGreenColor; }
    [[nodiscard]] NSColor *ViewerSelectionColor() const override { return NSColor.selectedTextBackgroundColor; }
    [[nodiscard]] NSColor *ViewerBackgroundColor() const override { return NSColor.textBackgroundColor; }
    void ObserveChanges(std::function<void()> /*_callback*/) override {}
};

[[clang::no_destroy]] DummyTableTheme g_TableTheme;

std::shared_ptr<nc::vfs::FileWindow> MakeWindow(const char *_path, const std::string &_bytes)
{
    auto file = std::make_shared<nc::vfs::GenericMemReadOnlyFile>(
        _path, nc::vfs::Host::DummyHost(), _bytes.data(), _bytes.size());
    REQUIRE(file->Open(nc::vfs::Flags::OF_Read));
    return std::make_shared<nc::vfs::FileWindow>(file);
}

bool PollUntil(const double _timeout_sec, const std::function<bool()> &_pred)
{
    NSDate *const deadline = [NSDate dateWithTimeIntervalSinceNow:_timeout_sec];
    while( [deadline timeIntervalSinceNow] > 0.0 ) {
        if( _pred() )
            return true;
        [NSRunLoop.currentRunLoop runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
    }
    return _pred();
}

void RenderTableOffscreen(NCViewerTableModeView *_view)
{
    [_view layoutSubtreeIfNeeded];
    NSBitmapImageRep *const rep = [_view bitmapImageRepForCachingDisplayInRect:_view.bounds];
    REQUIRE(rep != nil);
    [_view cacheDisplayInRect:_view.bounds toBitmapImageRep:rep];
}

} // namespace

TEST_CASE(PREFIX "Renders CSV grid, updates footer, freezes col 1, and auto-shows detail bar")
{
    const std::string long_note(260, 'X');
    const std::string csv = "id,name,score,note\n"
                            "10,Alice,95.5,short\n"
                            "2,Bob,100,\"" +
                            long_note +
                            "\"\n"
                            "100,Carol,88,\"line1\nline2\"\n";
    const auto window = MakeWindow("/sample/report.csv", csv);

    auto *const view = [[NCViewerTableModeView alloc] initWithFrame:NSMakeRect(0., 0., 640., 420.)
                                                               file:window
                                                              theme:g_TableTheme];
    __block NSString *latest_footer = nil;
    view.onFooterPositionChanged = ^(NSString *_pos) {
      latest_footer = _pos;
    };

    REQUIRE(view.columnCount == 4);
    REQUIRE(view.displayRowCount == 3);
    CHECK(view.dialect.delimiter == ',');
    CHECK(view.dialect.has_header);
    CHECK(view.dialect.encoding == TableEncoding::UTF8);
    CHECK(latest_footer != nil);
    CHECK(latest_footer.length > 0);

    RenderTableOffscreen(view);

    // Short cell keeps bottom detail bar collapsed.
    [view selectCellRow:0 col:3];
    CHECK(view.hasSelection);
    CHECK_FALSE(view.detailBarVisible);

    // Very long truncated cell auto-shows detail bar with full text.
    [view selectCellRow:1 col:3];
    CHECK(view.detailBarVisible);
    CHECK(std::string(view.detailBarText.UTF8String) == long_note);

    // Multiline cell also auto-shows detail bar.
    [view selectCellRow:2 col:3];
    CHECK(view.detailBarVisible);
    CHECK(std::string(view.detailBarText.UTF8String) == "line1\nline2");

    // Rectangular range selection and TSV/CSV copy formatting.
    [view selectRangeFromRow:0 col:1 toRow:1 col:2];
    NSString *const tsv = [view copySelectionAsTSVString];
    CHECK(std::string(tsv.UTF8String) == "Alice\t95.5\nBob\t100");
    NSString *const csv_copy = [view copySelectionAsCSVString];
    CHECK(std::string(csv_copy.UTF8String) == "Alice,95.5\nBob,100");

    // Freeze first column + theme reload + column auto-fit render cleanly.
    [view setFreezeFirstColumn:true];
    CHECK(view.freezeFirstColumn);
    const double width_before = [view columnWidthAt:3];
    [view autoFitColumn:3];
    CHECK([view columnWidthAt:3] >= width_before);
    [view themeHasChanged];
    RenderTableOffscreen(view);

    [view cancelBackgroundWork];
}

TEST_CASE(PREFIX "Sorts numerically, filters live, and runs cell search with navigation")
{
    const std::string csv = "id,city,tag\n"
                            "10,Shanghai,alpha\n"
                            "2,Tokyo,beta\n"
                            "100,Shenzhen,alpha-2\n"
                            "25,Osaka,gamma\n";
    const auto window = MakeWindow("/sample/cities.csv", csv);

    auto *const view = [[NCViewerTableModeView alloc] initWithFrame:NSMakeRect(0., 0., 640., 420.)
                                                               file:window
                                                              theme:g_TableTheme];
    REQUIRE(view.displayRowCount == 4);

    // Sort by numeric column 0 ascending -> row 0 becomes id=2 (Tokyo).
    [view toggleSortForColumn:0];
    REQUIRE(PollUntil(3.0, [&] {
        [view selectCellRow:0 col:0];
        return std::string([view copySelectionAsTSVString].UTF8String) == "2";
    }));
    CHECK(view.sortSpec.column == 0);
    CHECK(view.sortSpec.ascending);

    // Toggle again -> descending -> row 0 becomes id=100 (Shenzhen).
    [view toggleSortForColumn:0];
    REQUIRE(PollUntil(3.0, [&] {
        [view selectCellRow:0 col:0];
        return std::string([view copySelectionAsTSVString].UTF8String) == "100";
    }));
    CHECK_FALSE(view.sortSpec.ascending);

    // Toggle third time -> clears sort back to original order (id=10).
    [view toggleSortForColumn:0];
    REQUIRE(PollUntil(3.0, [&] {
        [view selectCellRow:0 col:0];
        return std::string([view copySelectionAsTSVString].UTF8String) == "10";
    }));
    CHECK(view.sortSpec.column == -1);

    // Filter rows containing "sh" (case-insensitive -> Shanghai, Shenzhen).
    [view setFilterQuery:@"sh"];
    REQUIRE(PollUntil(3.0, [&] { return view.displayRowCount == 2; }));

    // Clear filter restores all 4 rows.
    [view setFilterQuery:@""];
    REQUIRE(PollUntil(3.0, [&] { return view.displayRowCount == 4; }));

    // Search cells for "alpha" (matches row 0 col 2 and row 2 col 2).
    auto search_done = std::make_shared<bool>(false);
    auto found_idx = std::make_shared<size_t>(0);
    auto found_total = std::make_shared<size_t>(0);
    auto found_invalid = std::make_shared<bool>(false);
    [view setSearchQuery:@"alpha"
           caseSensitive:false
                 isRegex:false
              completion:^(size_t idx, size_t total, bool /*capped*/, bool invalid, NSString * /*err*/) {
                *found_idx = idx;
                *found_total = total;
                *found_invalid = invalid;
                *search_done = true;
              }];
    REQUIRE(PollUntil(3.0, [&] { return *search_done; }));
    CHECK_FALSE(*found_invalid);
    CHECK(*found_idx == 1);
    CHECK(*found_total == 2);
    CHECK(view.activeCell.row == 0);
    CHECK(view.activeCell.col == 2);

    // Navigate forward to second match.
    auto nav_idx = std::make_shared<size_t>(0);
    [view navigateSearchMatchForward:true
                          completion:^(size_t idx, size_t /*total*/, bool /*capped*/) {
                            *nav_idx = idx;
                          }];
    CHECK(*nav_idx == 2);
    CHECK(view.activeCell.row == 2);
    CHECK(view.activeCell.col == 2);

    // Invalid regex reports gracefully.
    *search_done = false;
    [view setSearchQuery:@"[unclosed"
           caseSensitive:false
                 isRegex:true
              completion:^(size_t /*idx*/, size_t /*total*/, bool /*capped*/, bool invalid, NSString *err) {
                *found_invalid = invalid;
                CHECK(err.length > 0);
                *search_done = true;
              }];
    REQUIRE(PollUntil(3.0, [&] { return *search_done; }));
    CHECK(*found_invalid);

    [view clearSearch];
    [view cancelBackgroundWork];
}

TEST_CASE(PREFIX "Auto-detects GB18030 semicolon file, toggles header, and deallocates cleanly")
{
    // "编号;城市\n1;上海\n2;深圳\n" encoded in GB18030
    const std::string gb18030 = "\xB1\xE0\xBA\xC5;\xB3\xC7\xCA\xD0\n"
                                "1;\xC9\xCF\xBA\xA3\n"
                                "2;\xC9\xEE\xDB\xDA\n";
    const auto window = MakeWindow("/sample/cn.csv", gb18030);

    __weak NCViewerTableModeView *weak_view = nil;
    @autoreleasepool {
        auto *const view = [[NCViewerTableModeView alloc] initWithFrame:NSMakeRect(0., 0., 560., 360.)
                                                                   file:window
                                                                  theme:g_TableTheme];
        weak_view = view;
        CHECK(view.dialect.encoding == TableEncoding::GB18030);
        CHECK(view.dialect.delimiter == ';');
        CHECK(view.displayRowCount == 2);

        [view selectCellRow:0 col:1];
        CHECK(std::string([view copySelectionAsTSVString].UTF8String) == "上海");

        // Turning off header exposes row 0 ("编号;城市") as data row 0 -> 3 data rows total.
        [view setHasHeader:false];
        CHECK(view.displayRowCount == 3);
        [view selectCellRow:0 col:0];
        CHECK(std::string([view copySelectionAsTSVString].UTF8String) == "编号");

        [view cancelBackgroundWork];
    }
    CHECK(weak_view == nil);
}

namespace {

struct DummyTableHLSettings final : nc::viewer::hl::SettingsStorage {
    std::optional<std::string> Language(std::string_view /*_filename*/) override { return std::nullopt; }
    std::shared_ptr<const std::string> Settings(std::string_view /*_lang*/) override { return nullptr; }
    std::vector<std::string> List() override { return {}; }
};

struct TableStubShortcuts final : nc::utility::ActionsShortcutsManager {
    std::optional<int> TagFromAction(std::string_view _action) const noexcept override
    {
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
        if( _action == "viewer.toggle_table" )
            return 101007;
        return std::nullopt;
    }
    std::optional<std::string_view> ActionFromTag(int /*_tag*/) const noexcept override { return std::nullopt; }
    std::optional<Shortcuts> ShortcutsFromAction(std::string_view /*_action*/) const noexcept override
    {
        return std::nullopt;
    }
    std::optional<Shortcuts> ShortcutsFromTag(int /*_tag*/) const noexcept override { return std::nullopt; }
    std::optional<Shortcuts> DefaultShortcutsFromTag(int /*_tag*/) const noexcept override { return std::nullopt; }
    std::optional<ActionTags> ActionTagsFromShortcut(Shortcut /*_sc*/,
                                                     std::string_view /*_in_domain*/) const noexcept override
    {
        return std::nullopt;
    }
    std::optional<int> FirstOfActionTagsFromShortcut(std::span<const int> /*_of_tags*/,
                                                     Shortcut /*_sc*/,
                                                     std::string_view /*_in_domain*/) const noexcept override
    {
        return std::nullopt;
    }
    std::vector<std::pair<std::string, int>> AllShortcuts() const override { return {}; }
    void RevertToDefaults() override {}
    bool SetShortcutOverride(std::string_view /*_action*/, Shortcut /*_sc*/) override { return false; }
    bool SetShortcutsOverride(std::string_view /*_action*/, std::span<const Shortcut> /*_shortcuts*/) override
    {
        return false;
    }
    ObservationTicket ObserveChanges(std::function<void()> /*_callback*/) const override { return {}; }
};

} // namespace

TEST_CASE(PREFIX "NCViewerView auto-opens CSV in Table mode, wires Cmd+F search and mode switching")
{
    TempTestDir tmp;
    nc::utility::TemporaryFileStorageImpl temp_storage{tmp.directory.native(), "tvut_"};
    nc::config::ConfigImpl config{"{}", std::make_shared<nc::config::NonPersistentOverwritesStorage>("")};
    History history{config, config, ""};
    DummyTableHLSettings hl_settings;
    TableStubShortcuts shortcuts;

    auto *const viewer_view = [[NCViewerView alloc] initWithFrame:NSMakeRect(0., 0., 640., 420.)
                                                      tempStorage:temp_storage
                                                           config:config
                                                            theme:std::make_unique<DummyTableTheme>()
                                             highlightingSettings:hl_settings];
    auto *const controller = [[NCViewerViewController alloc] initWithHistory:history config:config shortcuts:shortcuts];
    controller.view = viewer_view;

    const std::string csv = "k,v\n1,needle\n2,other\n3,needle\n";
    const auto fw = MakeWindow("/sample/auto.csv", csv);
    [viewer_view setFile:fw encodingHint:nc::utility::Encoding::ENCODING_INVALID];

    CHECK(viewer_view.mode == ViewMode::Table);
    CHECK(viewer_view.footer.mode == ViewMode::Table);
    CHECK(viewer_view.footer.filePosition.length > 0);

    // Run Cmd+F search through NCViewerViewController.
    [controller onMainMenuPerformFindAction:nil];
    CHECK_FALSE(viewer_view.searchView.hidden);
    CHECK_FALSE(viewer_view.searchView.regexButton.hidden);
    viewer_view.searchView.searchField.stringValue = @"needle";
    [controller onMainMenuPerformFindAction:nil];
    REQUIRE(PollUntil(3.0,
                      [&] { return std::string(viewer_view.searchView.statusLabel.stringValue.UTF8String) == "1/2"; }));

    // Find Next advances to 2/2.
    [controller onMainMenuPerformFindNextAction:nil];
    CHECK(std::string(viewer_view.searchView.statusLabel.stringValue.UTF8String) == "2/2");

    // Switching Table -> Text -> Table works cleanly.
    viewer_view.mode = ViewMode::Text;
    CHECK(viewer_view.mode == ViewMode::Text);
    viewer_view.mode = ViewMode::Table;
    CHECK(viewer_view.mode == ViewMode::Table);

    [viewer_view detachFromFile];
}

TEST_CASE(PREFIX "Unhides vertical and horizontal floating scrollbars when table overflows viewport")
{
    auto find_scrollers = [](NSView *_canvas) -> std::pair<NCFloatingScrollbar *, NCFloatingScrollbar *> {
        NCFloatingScrollbar *vbar = nil;
        NCFloatingScrollbar *hbar = nil;
        for( NSView *sub in _canvas.subviews ) {
            if( [sub isKindOfClass:NCFloatingScrollbar.class] ) {
                auto *bar = static_cast<NCFloatingScrollbar *>(sub);
                if( bar.isHorizontal )
                    hbar = bar;
                else
                    vbar = bar;
            }
        }
        return {vbar, hbar};
    };

    // Small table fits entirely within 640x420 -> both scrollbars stay hidden.
    {
        const std::string small_csv = "a,b\n1,2\n3,4\n";
        auto *const view = [[NCViewerTableModeView alloc] initWithFrame:NSMakeRect(0., 0., 640., 420.)
                                                                   file:MakeWindow("/sample/small.csv", small_csv)
                                                                  theme:g_TableTheme];
        [view layoutSubtreeIfNeeded];
        const auto [vbar, hbar] = find_scrollers(view.gridCanvas);
        REQUIRE(vbar != nil);
        REQUIRE(hbar != nil);
        CHECK(vbar.isHidden);
        CHECK(hbar.isHidden);
        [view cancelBackgroundWork];
    }

    // Large table (200 rows x 20 columns) overflows both axes -> both scrollbars become visible & interactive.
    {
        std::string large_csv;
        for( int c = 0; c < 20; ++c ) {
            if( c > 0 )
                large_csv.push_back(',');
            large_csv += "column_" + std::to_string(c);
        }
        large_csv.push_back('\n');
        for( int r = 0; r < 200; ++r ) {
            for( int c = 0; c < 20; ++c ) {
                if( c > 0 )
                    large_csv.push_back(',');
                large_csv += "val_" + std::to_string(r) + "_" + std::to_string(c);
            }
            large_csv.push_back('\n');
        }
        auto *const view = [[NCViewerTableModeView alloc] initWithFrame:NSMakeRect(0., 0., 480., 300.)
                                                                   file:MakeWindow("/sample/large.csv", large_csv)
                                                                  theme:g_TableTheme];
        [view layoutSubtreeIfNeeded];
        const auto [vbar, hbar] = find_scrollers(view.gridCanvas);
        REQUIRE(vbar != nil);
        REQUIRE(hbar != nil);
        CHECK_FALSE(vbar.isHidden);
        CHECK_FALSE(hbar.isHidden);
        CHECK(vbar.proportion < 0.5);
        CHECK(hbar.proportion < 0.5);

        // Dragging vertical scrollbar updates table scroll fraction.
        REQUIRE(vbar.onScrollToFraction != nil);
        vbar.onScrollToFraction(0.5);
        CHECK(vbar.fraction == Catch::Approx(0.5).margin(0.05));

        // Dragging horizontal scrollbar updates horizontal scroll fraction.
        REQUIRE(hbar.onScrollToFraction != nil);
        hbar.onScrollToFraction(0.5);
        CHECK(hbar.fraction == Catch::Approx(0.5).margin(0.05));

        [view cancelBackgroundWork];
    }
}

#undef PREFIX
