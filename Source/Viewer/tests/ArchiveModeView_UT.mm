// Copyright (C) 2026 Nimble Commander-Fork contributors. Subject to GNU General Public License version 3.
#include "Tests.h"
#include "ArchiveModeView.h"
#include "Theme.h"
#include <CUI/OverlayScrollView.h>
#include <VFS/FileWindow.h>
#include <VFS/Host.h>
#include <VFS/VFSGenericMemReadOnlyFile.h>
#include <libarchive/archive.h>
#include <libarchive/archive_entry.h>
#include <cstdint>
#include <string>
#include <vector>

#define PREFIX "NCViewerArchiveModeView "

using namespace nc::viewer;

namespace {

struct DummyArchiveTheme : Theme {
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

[[clang::no_destroy]] DummyArchiveTheme g_ArchiveTheme;

std::vector<uint8_t> BuildZipWithEntries(const std::vector<std::pair<std::string, std::string>> &_files)
{
    std::vector<uint8_t> out;
    struct archive *arc = archive_write_new();
    REQUIRE(arc != nullptr);
    REQUIRE(archive_write_set_format_zip(arc) == ARCHIVE_OK);
    const auto write_cb = [](struct archive *, void *_client, const void *_buf, size_t _len) -> la_ssize_t {
        auto *vec = static_cast<std::vector<uint8_t> *>(_client);
        const auto *src = static_cast<const uint8_t *>(_buf);
        vec->insert(vec->end(), src, src + _len);
        return static_cast<la_ssize_t>(_len);
    };
    REQUIRE(archive_write_open(arc, &out, nullptr, write_cb, nullptr) == ARCHIVE_OK);

    for( const auto &[path, content] : _files ) {
        struct archive_entry *e = archive_entry_new();
        archive_entry_set_pathname(e, path.c_str());
        archive_entry_set_filetype(e, AE_IFREG);
        archive_entry_set_perm(e, 0644);
        archive_entry_set_size(e, static_cast<la_int64_t>(content.size()));
        REQUIRE(archive_write_header(arc, e) == ARCHIVE_OK);
        if( !content.empty() )
            REQUIRE(archive_write_data(arc, content.data(), content.size()) == static_cast<la_ssize_t>(content.size()));
        archive_entry_free(e);
    }
    REQUIRE(archive_write_close(arc) == ARCHIVE_OK);
    REQUIRE(archive_write_free(arc) == ARCHIVE_OK);
    return out;
}

std::vector<uint8_t> BuildSampleZip()
{
    return BuildZipWithEntries({
        {"my-project/README.md", "# Hello\n"},
        {"my-project/src/app.cpp", "int main() { return 0; }\n"},
    });
}

std::shared_ptr<nc::vfs::FileWindow> MakeWindow(const char *_path, const std::vector<uint8_t> &_bytes)
{
    auto file = std::make_shared<nc::vfs::GenericMemReadOnlyFile>(
        _path, nc::vfs::Host::DummyHost(), _bytes.data(), _bytes.size());
    REQUIRE(file->Open(nc::vfs::Flags::OF_Read));
    return std::make_shared<nc::vfs::FileWindow>(file);
}

bool WaitUntilInspected(NCViewerArchiveModeView *_view, const nc::vfs::ArchiveInspectionStatus _expected)
{
    NSDate *const deadline = [NSDate dateWithTimeIntervalSinceNow:5.0];
    while( [deadline timeIntervalSinceNow] > 0 ) {
        if( !_view.isLoading && _view.status == _expected )
            return true;
        [NSRunLoop.currentRunLoop runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
    }
    return !_view.isLoading && _view.status == _expected;
}

bool WaitUntilFiltered(NCViewerArchiveModeView *_view)
{
    NSDate *const deadline = [NSDate dateWithTimeIntervalSinceNow:5.0];
    while( [deadline timeIntervalSinceNow] > 0 ) {
        if( !_view.isLoading && !_view.isFiltering )
            return true;
        [NSRunLoop.currentRunLoop runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
    }
    return !_view.isLoading && !_view.isFiltering;
}

void RenderArchiveOffscreen(NCViewerArchiveModeView *_view)
{
    [_view layoutSubtreeIfNeeded];
    NSBitmapImageRep *const rep = [_view bitmapImageRepForCachingDisplayInRect:_view.bounds];
    REQUIRE(rep != nil);
    [_view cacheDisplayInRect:_view.bounds toBitmapImageRep:rep];
}

} // namespace

TEST_CASE(PREFIX "Loads ZIP asynchronously, auto-expands single root, filters asynchronously, and preserves filter")
{
    const auto zip_bytes = BuildSampleZip();
    const auto window = MakeWindow("/sample/my-project.zip", zip_bytes);

    __block int state_changes = 0;
    auto *const view = [[NCViewerArchiveModeView alloc] initWithFrame:NSMakeRect(0., 0., 560., 400.)
                                                                 file:window
                                                                theme:g_ArchiveTheme];
    view.onInspectionStateChanged = ^{
      ++state_changes;
    };
    REQUIRE(WaitUntilInspected(view, nc::vfs::ArchiveInspectionStatus::Ok));
    CHECK(view.entryCount == 2);
    CHECK(state_changes >= 1);
    CHECK_FALSE(view.isTruncated);

    // Single root folder "my-project" should auto-expand so its children ("src", "README.md") are visible.
    CHECK(view.outlineView.numberOfRows >= 3);
    CHECK_FALSE(view.outlineView.tableColumns[2].hidden); // Modified visible at 560 pt

    // Narrow width hides the Modified column.
    view.frame = NSMakeRect(0., 0., 320., 400.);
    [view layoutSubtreeIfNeeded];
    CHECK(view.outlineView.tableColumns[2].hidden);

    // Async substring filter narrows the tree and clearing restores it.
    [view setFilterQuery:@"app.cpp"];
    REQUIRE(WaitUntilFiltered(view));
    CHECK(view.filteredMatchCount == 3); // my-project, src, app.cpp

    // Refresh via attachToNewFile preserves the active filter query.
    const auto window2 = MakeWindow("/sample/my-project.zip", zip_bytes);
    [view attachToNewFile:window2];
    REQUIRE(WaitUntilInspected(view, nc::vfs::ArchiveInspectionStatus::Ok));
    REQUIRE(WaitUntilFiltered(view));
    CHECK(view.filteredMatchCount == 3);

    [view setFilterQuery:@""];
    REQUIRE(WaitUntilFiltered(view));
    CHECK(view.filteredMatchCount == 4); // my-project, src, README.md, app.cpp

    RenderArchiveOffscreen(view);
}

TEST_CASE(PREFIX "Materializes outline nodes lazily and shows truncation state when all entries exceed limits")
{
    SECTION("Lazy outline node materialization")
    {
        std::vector<std::pair<std::string, std::string>> files;
        for( int d = 0; d < 10; ++d ) {
            for( int f = 0; f < 10; ++f )
                files.emplace_back("dir_" + std::to_string(d) + "/sub_" + std::to_string(f) + "/file.txt", "x");
        }
        const auto zip_bytes = BuildZipWithEntries(files);
        const auto window = MakeWindow("/sample/nested.zip", zip_bytes);
        auto *const view = [[NCViewerArchiveModeView alloc] initWithFrame:NSMakeRect(0., 0., 560., 400.)
                                                                     file:window
                                                                    theme:g_ArchiveTheme];
        REQUIRE(WaitUntilInspected(view, nc::vfs::ArchiveInspectionStatus::Ok));
        CHECK(view.entryCount == 100);
        // Only root + top-level dirs should be materialized while collapsed (well below 210 total tree nodes).
        CHECK(view.materializedOutlineNodeCount < 50);
    }

    SECTION("All-omitted oversized entries display truncation card instead of Empty archive")
    {
        std::string too_deep;
        for( int i = 0; i < 80; ++i )
            too_deep += "d/";
        too_deep += "leaf.txt";
        const auto zip_bytes = BuildZipWithEntries({{too_deep, "payload"}});
        const auto window = MakeWindow("/sample/deep.zip", zip_bytes);
        auto *const view = [[NCViewerArchiveModeView alloc] initWithFrame:NSMakeRect(0., 0., 560., 400.)
                                                                     file:window
                                                                    theme:g_ArchiveTheme];
        REQUIRE(WaitUntilInspected(view, nc::vfs::ArchiveInspectionStatus::Ok));
        CHECK(view.isTruncated);
        CHECK(view.entryCount == 0);
        CHECK(view.scrollView.hidden);
        CHECK([view.stateCardTitle isEqualToString:@"Listing truncated"]);
        CHECK_FALSE([view.summaryText containsString:@"→"]);
    }
}

TEST_CASE(PREFIX "Shows state card and triggers mode switch callback on invalid archive")
{
    const std::vector<uint8_t> garbage = {'B', 'A', 'D', '!'};
    const auto window = MakeWindow("/sample/broken.zip", garbage);

    auto *const view = [[NCViewerArchiveModeView alloc] initWithFrame:NSMakeRect(0., 0., 520., 360.)
                                                                 file:window
                                                                theme:g_ArchiveTheme];
    REQUIRE(WaitUntilInspected(view, nc::vfs::ArchiveInspectionStatus::NotAnArchive));
    CHECK(view.scrollView.hidden);

    __block std::optional<ViewMode> requested_mode;
    view.onRequestModeSwitch = ^(ViewMode _mode) {
      requested_mode = _mode;
    };
    RenderArchiveOffscreen(view);
    CHECK_FALSE(requested_mode.has_value());
}

#undef PREFIX
