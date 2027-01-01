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
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstdint>
#include <cstring>
#include <functional>
#include <mutex>
#include <string>
#include <thread>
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

TEST_CASE(PREFIX "Clears stale selection safely after filter narrowing and header toggle without copy underflow")
{
    const std::string csv = "id,city,tag\n"
                            "10,Shanghai,alpha\n"
                            "2,Tokyo,beta\n"
                            "100,Shenzhen,alpha-2\n"
                            "25,Osaka,gamma\n";
    auto *const view = [[NCViewerTableModeView alloc] initWithFrame:NSMakeRect(0., 0., 640., 420.)
                                                               file:MakeWindow("/sample/sel.csv", csv)
                                                              theme:g_TableTheme];
    REQUIRE(view.displayRowCount == 4);

    // Select the last row, then narrow via filter to a single row -> selection cleared, copy safe.
    [view selectCellRow:3 col:1];
    REQUIRE(view.hasSelection);
    CHECK(std::string([view copySelectionAsTSVString].UTF8String) == "Osaka");

    [view setFilterQuery:@"Shanghai"];
    REQUIRE(PollUntil(3.0, [&] { return view.displayRowCount == 1; }));
    CHECK_FALSE(view.hasSelection);
    CHECK(std::string([view copySelectionAsTSVString].UTF8String).empty());
    CHECK(std::string([view copySelectionAsCSVString].UTF8String).empty());
    [view copy:nil];

    // Clear filter, toggle header off (5 rows), select last row (row 4), then toggle header on (4 rows).
    [view setFilterQuery:@""];
    REQUIRE(PollUntil(3.0, [&] { return view.displayRowCount == 4; }));
    [view setHasHeader:false];
    REQUIRE(view.displayRowCount == 5);
    [view selectCellRow:4 col:1];
    REQUIRE(view.hasSelection);
    CHECK(std::string([view copySelectionAsTSVString].UTF8String) == "Osaka");

    [view setHasHeader:true];
    REQUIRE(view.displayRowCount == 4);
    CHECK_FALSE(view.hasSelection);
    CHECK(std::string([view copySelectionAsTSVString].UTF8String).empty());
    [view copy:nil];

    [view cancelBackgroundWork];
}

TEST_CASE(PREFIX "Refreshes active search matches on filter, sort, header toggle, and updates controller status")
{
    const std::string csv = "id,city,tag\n"
                            "10,Shanghai,alpha\n"
                            "2,Tokyo,beta\n"
                            "100,Shenzhen,alpha-2\n"
                            "25,Osaka,gamma\n";
    auto *const view = [[NCViewerTableModeView alloc] initWithFrame:NSMakeRect(0., 0., 640., 420.)
                                                               file:MakeWindow("/sample/search_refresh.csv", csv)
                                                              theme:g_TableTheme];

    auto update_seq = std::make_shared<size_t>(0);
    auto last_idx = std::make_shared<size_t>(0);
    auto last_total = std::make_shared<size_t>(0);
    view.onSearchResultsChanged = ^(size_t idx, size_t total, bool /*capped*/, bool /*invalid*/, NSString * /*err*/) {
      *last_idx = idx;
      *last_total = total;
      ++(*update_seq);
    };

    auto search_done = std::make_shared<bool>(false);
    [view setSearchQuery:@"alpha"
           caseSensitive:false
                 isRegex:false
              completion:^(size_t idx, size_t total, bool /*capped*/, bool invalid, NSString * /*err*/) {
                CHECK_FALSE(invalid);
                CHECK(idx == 1);
                CHECK(total == 2);
                *search_done = true;
              }];
    REQUIRE(PollUntil(3.0, [&] { return *search_done; }));
    CHECK(view.activeCell.row == 0);
    CHECK(view.activeCell.col == 2);

    // Filter to a row without "alpha" -> matches drop to 0 and navigation reports 0/0 without moving.
    size_t prev_seq = *update_seq;
    [view setFilterQuery:@"Tokyo"];
    REQUIRE(PollUntil(3.0, [&] { return *update_seq > prev_seq && view.displayRowCount == 1; }));
    CHECK(*last_idx == 0);
    CHECK(*last_total == 0);

    auto nav_idx = std::make_shared<size_t>(99);
    auto nav_total = std::make_shared<size_t>(99);
    [view navigateSearchMatchForward:true
                          completion:^(size_t idx, size_t total, bool /*capped*/) {
                            *nav_idx = idx;
                            *nav_total = total;
                          }];
    CHECK(*nav_idx == 0);
    CHECK(*nav_total == 0);
    CHECK_FALSE(view.hasSelection);

    // Filter to "Shenzhen" -> 1 match at display row 0, col 2.
    prev_seq = *update_seq;
    [view setFilterQuery:@"Shenzhen"];
    REQUIRE(PollUntil(3.0, [&] { return *update_seq > prev_seq && view.displayRowCount == 1; }));
    CHECK(*last_idx == 1);
    CHECK(*last_total == 1);
    [view navigateSearchMatchForward:true
                          completion:^(size_t idx, size_t total, bool /*capped*/) {
                            *nav_idx = idx;
                            *nav_total = total;
                          }];
    CHECK(*nav_idx == 1);
    CHECK(*nav_total == 1);
    CHECK(view.activeCell.row == 0);
    CHECK(view.activeCell.col == 2);

    // Clear filter and sort by city ascending (Osaka=0, Shanghai=1, Shenzhen=2, Tokyo=3).
    prev_seq = *update_seq;
    [view setFilterQuery:@""];
    REQUIRE(PollUntil(3.0, [&] { return *update_seq > prev_seq && view.displayRowCount == 4; }));
    CHECK(*last_total == 2);

    prev_seq = *update_seq;
    [view toggleSortForColumn:1];
    REQUIRE(PollUntil(3.0, [&] { return *update_seq > prev_seq; }));
    CHECK(*last_total == 2);
    // Match 0 is row 1 (Shanghai), match 1 is row 2 (Shenzhen); forward moves to match 1 (row 2), then wraps to row 1.
    [view navigateSearchMatchForward:true
                          completion:^(size_t idx, size_t total, bool /*capped*/) {
                            *nav_idx = idx;
                            *nav_total = total;
                          }];
    CHECK(*nav_idx == 2);
    CHECK(*nav_total == 2);
    CHECK(view.activeCell.row == 2);
    [view navigateSearchMatchForward:true
                          completion:^(size_t idx, size_t total, bool /*capped*/) {
                            *nav_idx = idx;
                            *nav_total = total;
                          }];
    CHECK(*nav_idx == 1);
    CHECK(view.activeCell.row == 1);

    // Clear sort (desc then unsorted), then toggle header off -> header shifts data rows down to rows 1 and 3.
    prev_seq = *update_seq;
    [view toggleSortForColumn:1];
    REQUIRE(PollUntil(3.0, [&] { return *update_seq > prev_seq && !view.sortSpec.ascending; }));
    prev_seq = *update_seq;
    [view toggleSortForColumn:1];
    REQUIRE(PollUntil(3.0, [&] { return *update_seq > prev_seq && view.sortSpec.column == -1; }));

    prev_seq = *update_seq;
    [view setHasHeader:false];
    REQUIRE(PollUntil(3.0, [&] { return *update_seq > prev_seq && view.displayRowCount == 5; }));
    CHECK(*last_total == 2);
    [view navigateSearchMatchForward:true
                          completion:^(size_t idx, size_t total, bool /*capped*/) {
                            *nav_idx = idx;
                            *nav_total = total;
                          }];
    CHECK(*nav_idx == 2);
    CHECK(*nav_total == 2);
    CHECK(view.activeCell.row == 3);
    [view navigateSearchMatchForward:true
                          completion:^(size_t idx, size_t /*total*/, bool /*capped*/) {
                            *nav_idx = idx;
                          }];
    CHECK(*nav_idx == 1);
    CHECK(view.activeCell.row == 1);

    [view cancelBackgroundWork];

    // Verify NCViewerViewController updates searchView.statusLabel when Table filter changes.
    TempTestDir tmp;
    nc::utility::TemporaryFileStorageImpl temp_storage{tmp.directory.native(), "tvut_sr_"};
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
    [viewer_view setFile:MakeWindow("/sample/auto2.csv", "k,v\n1,needle\n2,other\n3,needle\n")
            encodingHint:nc::utility::Encoding::ENCODING_INVALID];

    [controller onMainMenuPerformFindAction:nil];
    viewer_view.searchView.searchField.stringValue = @"needle";
    [controller onMainMenuPerformFindAction:nil];
    REQUIRE(PollUntil(3.0,
                      [&] { return std::string(viewer_view.searchView.statusLabel.stringValue.UTF8String) == "1/2"; }));

    NCViewerTableModeView *embedded_table = nil;
    for( NSView *sub in viewer_view.subviews ) {
        if( [sub isKindOfClass:NCViewerTableModeView.class] ) {
            embedded_table = static_cast<NCViewerTableModeView *>(sub);
            break;
        }
    }
    REQUIRE(embedded_table != nil);
    [embedded_table setFilterQuery:@"other"];
    REQUIRE(PollUntil(3.0, [&] {
        return std::string(viewer_view.searchView.statusLabel.stringValue.UTF8String) != "1/2" &&
               viewer_view.searchView.statusLabel.stringValue.length > 0;
    }));
    [embedded_table setFilterQuery:@"1"];
    REQUIRE(PollUntil(3.0,
                      [&] { return std::string(viewer_view.searchView.statusLabel.stringValue.UTF8String) == "1/1"; }));
    [viewer_view detachFromFile];
}

TEST_CASE(PREFIX "cancelBackgroundWork returns immediately without blocking on stalled background ReadAt")
{
    struct Gate {
        std::mutex mutex;
        std::condition_variable cv;
        std::thread::id main_thread_id;
        bool entered_blocked_read = false;
        bool release_read = false;
        bool source_destroyed = false;
    };

    class BlockingTableByteSource final : public TableByteSource
    {
    public:
        BlockingTableByteSource(std::string _payload, std::shared_ptr<Gate> _gate)
            : m_Payload(std::move(_payload)), m_Gate(std::move(_gate))
        {
        }
        ~BlockingTableByteSource() override
        {
            const std::lock_guard<std::mutex> lock{m_Gate->mutex};
            m_Gate->source_destroyed = true;
            m_Gate->cv.notify_all();
        }
        [[nodiscard]] uint64_t Size() const noexcept override { return m_Payload.size(); }
        [[nodiscard]] std::expected<size_t, nc::Error> ReadAt(uint64_t _offset, void *_dst, size_t _size) const override
        {
            if( std::this_thread::get_id() != m_Gate->main_thread_id ) {
                std::unique_lock<std::mutex> lock{m_Gate->mutex};
                m_Gate->entered_blocked_read = true;
                m_Gate->cv.notify_all();
                m_Gate->cv.wait(lock, [&] { return m_Gate->release_read; });
            }
            if( _offset >= m_Payload.size() )
                return 0;
            const size_t avail = static_cast<size_t>(std::min<uint64_t>(_size, m_Payload.size() - _offset));
            std::memcpy(_dst, m_Payload.data() + _offset, avail);
            return avail;
        }

    private:
        std::string m_Payload;
        std::shared_ptr<Gate> m_Gate;
    };

    // Build >300 KiB CSV (>1000 rows) so initial sync scan completes early on the main thread
    // and the background indexing worker thread blocks in ReadAt.
    std::string csv = "id,val\n";
    csv.reserve(360000);
    for( int i = 0; i < 3000; ++i ) {
        csv += std::to_string(i);
        csv += ",payload_padding_for_background_index_cancellation_test_0123456789abcdefghijklmnopqrstuvwxyz_";
        csv += std::to_string(i);
        csv += "\n";
    }

    auto gate = std::make_shared<Gate>();
    gate->main_thread_id = std::this_thread::get_id();

    __weak NCViewerTableModeView *weak_view = nil;
    @autoreleasepool {
        auto src = std::make_shared<BlockingTableByteSource>(std::move(csv), gate);
        auto *const view = [[NCViewerTableModeView alloc] initWithFrame:NSMakeRect(0., 0., 500., 300.)
                                                                 source:std::move(src)
                                                           filenameHint:"slow_remote.csv"
                                                                  theme:g_TableTheme];
        weak_view = view;

        // Wait deterministically until background indexing worker is blocked inside ReadAt.
        {
            std::unique_lock<std::mutex> lock{gate->mutex};
            REQUIRE(gate->cv.wait_for(lock, std::chrono::seconds{5}, [&] { return gate->entered_blocked_read; }));
            CHECK_FALSE(gate->release_read);
        }

        // cancelBackgroundWork and view teardown MUST return immediately even while ReadAt is still blocked!
        [view cancelBackgroundWork];
    }
    CHECK(weak_view == nil);

    // Now unblock ReadAt and verify the retired TableDocument cleanly joins its worker thread and releases the source.
    {
        std::unique_lock<std::mutex> lock{gate->mutex};
        gate->release_read = true;
        gate->cv.notify_all();
        REQUIRE(gate->cv.wait_for(lock, std::chrono::seconds{5}, [&] { return gate->source_destroyed; }));
    }
}

TEST_CASE(PREFIX "Handles multiline active search match rendering and tiny canvas drag bounds safely")
{
    const std::string csv = "k,v\n1,\"line1\nneedle\r\nneedle\"\n2,plain\n";
    auto *const view = [[NCViewerTableModeView alloc] initWithFrame:NSMakeRect(0., 0., 480., 300.)
                                                               file:MakeWindow("/sample/multiline.csv", csv)
                                                              theme:g_TableTheme];

    auto done = std::make_shared<bool>(false);
    [view setSearchQuery:@"needle"
           caseSensitive:false
                 isRegex:false
              completion:^(size_t idx, size_t total, bool /*capped*/, bool invalid, NSString * /*err*/) {
                CHECK_FALSE(invalid);
                CHECK(idx == 1);
                CHECK(total == 2);
                *done = true;
              }];
    REQUIRE(PollUntil(3.0, [&] { return *done; }));
    RenderTableOffscreen(view);

    // Advance to the second match (after \r\n inside the multiline cell) and re-render.
    auto nav_idx = std::make_shared<size_t>(0);
    [view navigateSearchMatchForward:true
                          completion:^(size_t idx, size_t total, bool /*capped*/) {
                            CHECK(total == 2);
                            *nav_idx = idx;
                          }];
    CHECK(*nav_idx == 2);
    RenderTableOffscreen(view);

    // Begin cell drag on normal-sized canvas, then shrink below header height and gutter width
    // so both clamped_y and clamped_x std::clamp calls execute with tiny bounds.
    NSView *const canvas = view.gridCanvas;
    REQUIRE(canvas != nil);
    const NSPoint cell_win_pt = [canvas convertPoint:NSMakePoint(100., 35.) toView:nil];
    NSEvent *const down = [NSEvent mouseEventWithType:NSEventTypeLeftMouseDown
                                             location:cell_win_pt
                                        modifierFlags:0
                                            timestamp:0
                                         windowNumber:0
                                              context:nil
                                          eventNumber:0
                                           clickCount:1
                                             pressure:1.0];
    [canvas mouseDown:down];

    view.frame = NSMakeRect(0., 0., 10., 10.);
    [view layoutSubtreeIfNeeded];
    NSEvent *const drag = [NSEvent mouseEventWithType:NSEventTypeLeftMouseDragged
                                             location:NSMakePoint(2., 2.)
                                        modifierFlags:0
                                            timestamp:0
                                         windowNumber:0
                                              context:nil
                                          eventNumber:0
                                           clickCount:1
                                             pressure:1.0];
    NSEvent *const up = [NSEvent mouseEventWithType:NSEventTypeLeftMouseUp
                                           location:NSMakePoint(2., 2.)
                                      modifierFlags:0
                                          timestamp:0
                                       windowNumber:0
                                            context:nil
                                        eventNumber:0
                                         clickCount:1
                                           pressure:1.0];
    [canvas mouseDragged:drag];
    [canvas mouseUp:up];

    [view cancelBackgroundWork];
}

TEST_CASE(PREFIX "Renders ASCII glyph-batched cells, numeric alignment, truncation, non-ASCII cache, and highlights")
{
    std::string csv = "id,label,unicode,amount\n";
    for( int i = 0; i < 40; ++i ) {
        csv += std::to_string(i);
        csv += ",very_long_ascii_label_to_trigger_ellipsis_truncation_";
        csv += std::to_string(i);
        csv += ",北京上海_";
        csv += std::to_string(i);
        csv += ",";
        csv += std::to_string(i * 123);
        csv += ".45\n";
    }
    auto *const view = [[NCViewerTableModeView alloc] initWithFrame:NSMakeRect(0., 0., 520., 320.)
                                                               file:MakeWindow("/sample/render_mix.csv", csv)
                                                              theme:g_TableTheme];
    REQUIRE(view.displayRowCount == 40);

    // Render unfrozen + frozen + search highlight + theme rebuild.
    RenderTableOffscreen(view);
    [view setFreezeFirstColumn:true];
    RenderTableOffscreen(view);

    auto done = std::make_shared<bool>(false);
    [view setSearchQuery:@"label"
           caseSensitive:false
                 isRegex:false
              completion:^(size_t idx, size_t total, bool /*capped*/, bool invalid, NSString * /*err*/) {
                CHECK_FALSE(invalid);
                CHECK(idx == 1);
                CHECK(total == 40);
                *done = true;
              }];
    REQUIRE(PollUntil(3.0, [&] { return *done; }));
    RenderTableOffscreen(view);
    [view themeHasChanged];
    RenderTableOffscreen(view);

    [view cancelBackgroundWork];
}

TEST_CASE(PREFIX "Progressive background indexing preserves live search highlights beyond m_SearchScannedRows and "
                 "rebuilds appearance palette on window attach")
{
    struct StagedGate {
        std::mutex mutex;
        std::condition_variable cv;
        uint64_t stage1_block_offset = 0;
        uint64_t max_allowed_offset = 0;
        bool reached_stage1 = false;
        bool release_all = false;
        bool source_destroyed = false;
    };

    class StagedTableByteSource final : public TableByteSource
    {
    public:
        StagedTableByteSource(std::string _payload, std::shared_ptr<StagedGate> _gate)
            : m_Payload(std::move(_payload)), m_Gate(std::move(_gate))
        {
        }
        ~StagedTableByteSource() override
        {
            const std::lock_guard<std::mutex> lock{m_Gate->mutex};
            m_Gate->source_destroyed = true;
            m_Gate->cv.notify_all();
        }
        [[nodiscard]] uint64_t Size() const noexcept override { return m_Payload.size(); }
        [[nodiscard]] std::expected<size_t, nc::Error> ReadAt(uint64_t _offset, void *_dst, size_t _size) const override
        {
            if( _offset >= m_Payload.size() || _size == 0 )
                return size_t{0};

            size_t capped_size = _size;
            if( _offset >= m_Gate->stage1_block_offset ) {
                std::unique_lock<std::mutex> lock{m_Gate->mutex};
                m_Gate->reached_stage1 = true;
                m_Gate->cv.notify_all();
                m_Gate->cv.wait(lock, [&] { return m_Gate->release_all || _offset < m_Gate->max_allowed_offset; });
                if( !m_Gate->release_all ) {
                    const uint64_t remaining_budget = m_Gate->max_allowed_offset - _offset;
                    capped_size = static_cast<size_t>(std::min<uint64_t>(_size, remaining_budget));
                }
            }

            const size_t avail = static_cast<size_t>(std::min<uint64_t>(capped_size, m_Payload.size() - _offset));
            std::memcpy(_dst, m_Payload.data() + _offset, avail);
            return avail;
        }

    private:
        std::string m_Payload;
        std::shared_ptr<StagedGate> m_Gate;
    };

    // Build 3000 rows (>300 KiB) where every row contains "needle" so rows 0..998 (initial sync scan)
    // and rows 1000..2999 (indexed later in background) both match.
    std::string csv = "id,val\n";
    csv.reserve(400000);
    uint64_t row_1000_offset = 0;
    for( int i = 0; i < 3000; ++i ) {
        if( i == 999 )
            row_1000_offset = csv.size();
        csv += std::to_string(i);
        csv += ",needle_payload_padding_for_progressive_search_highlight_regression_test_0123456789abcdefghij_";
        csv += std::to_string(i);
        csv += "\n";
    }
    REQUIRE(row_1000_offset > 0);
    REQUIRE(row_1000_offset < TableDocument::kInitialSyncScanBytes);

    auto gate = std::make_shared<StagedGate>();
    gate->stage1_block_offset = row_1000_offset;
    gate->max_allowed_offset = row_1000_offset;

    const auto capture_canvas_png = [](NCViewerTableModeView *_v) -> NSData * {
        [_v layoutSubtreeIfNeeded];
        NSView *const canvas = _v.gridCanvas;
        REQUIRE(canvas != nil);
        NSBitmapImageRep *const rep = [canvas bitmapImageRepForCachingDisplayInRect:canvas.bounds];
        REQUIRE(rep != nil);
        [canvas cacheDisplayInRect:canvas.bounds toBitmapImageRep:rep];
        return [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
    };

    @autoreleasepool {
        auto src = std::make_shared<StagedTableByteSource>(csv, gate);
        auto *const view = [[NCViewerTableModeView alloc] initWithFrame:NSMakeRect(0., 0., 520., 300.)
                                                                 source:std::move(src)
                                                           filenameHint:"progressive.csv"
                                                                  theme:g_TableTheme];

        // Attach to a window with an explicit dark appearance to verify viewDidMoveToWindow palette rebuild.
        NSWindow *const host_window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0., 0., 520., 300.)
                                                                  styleMask:NSWindowStyleMaskTitled
                                                                    backing:NSBackingStoreBuffered
                                                                      defer:NO];
        host_window.releasedWhenClosed = NO;
        host_window.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
        host_window.contentView = view;
        [view layoutSubtreeIfNeeded];

        // Wait until background indexer hits Stage 1 barrier right after initial 999 data rows.
        {
            std::unique_lock<std::mutex> lock{gate->mutex};
            REQUIRE(gate->cv.wait_for(lock, std::chrono::seconds{5}, [&] { return gate->reached_stage1; }));
        }
        const uint64_t initial_rows = view.displayRowCount;
        REQUIRE(initial_rows == 999);

        // Run search while only initial 999 rows are indexed -> m_SearchComplete becomes true with 999 scanned rows.
        auto search_done = std::make_shared<bool>(false);
        auto search_total = std::make_shared<size_t>(0);
        [view setSearchQuery:@"needle"
               caseSensitive:false
                     isRegex:false
                  completion:^(size_t /*idx*/, size_t total, bool capped, bool invalid, NSString * /*err*/) {
                    CHECK_FALSE(invalid);
                    CHECK_FALSE(capped);
                    *search_total = total;
                    *search_done = true;
                  }];
        REQUIRE(PollUntil(3.0, [&] { return *search_done; }));
        CHECK(*search_total == initial_rows);

        // Advance background indexing incrementally without reaching EOF so progress flushes (>1200 rows)
        // while _prog.complete remains false (so final re-search has NOT run yet).
        const uint64_t stop_before_eof = csv.size() - 8192;
        REQUIRE(PollUntil(5.0, [&] {
            if( view.displayRowCount > 1200 )
                return true;
            const std::lock_guard<std::mutex> lock{gate->mutex};
            if( gate->max_allowed_offset < stop_before_eof ) {
                gate->max_allowed_offset = std::min<uint64_t>(gate->max_allowed_offset + 4096, stop_before_eof);
                gate->cv.notify_all();
            }
            return false;
        }));
        REQUIRE(view.displayRowCount > 1200);
        REQUIRE(view.displayRowCount < 3000);

        // Scroll to newly indexed row 1150 (>= m_SearchScannedRows == 999): live matcher must highlight it!
        [view scrollToRow:1150];
        NSData *const highlighted_png = capture_canvas_png(view);
        REQUIRE(highlighted_png != nil);

        [view clearSearch];
        NSData *const unhighlighted_png = capture_canvas_png(view);
        REQUIRE(unhighlighted_png != nil);
        CHECK_FALSE([highlighted_png isEqualToData:unhighlighted_png]);

        // Switch appearance on the attached window: canvas palette must rebuild for Aqua and render differently from
        // DarkAqua.
        host_window.appearance = [NSAppearance appearanceNamed:NSAppearanceNameAqua];
        NSData *const light_png = capture_canvas_png(view);
        REQUIRE(light_png != nil);
        CHECK_FALSE([unhighlighted_png isEqualToData:light_png]);

        [view cancelBackgroundWork];
        host_window.contentView = nil;
        [host_window close];
        {
            const std::lock_guard<std::mutex> lock{gate->mutex};
            gate->release_all = true;
            gate->cv.notify_all();
        }
    }

    {
        std::unique_lock<std::mutex> lock{gate->mutex};
        REQUIRE(gate->cv.wait_for(lock, std::chrono::seconds{5}, [&] { return gate->source_destroyed; }));
    }
}

#undef PREFIX
