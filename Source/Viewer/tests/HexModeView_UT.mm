// Copyright (C) 2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#include "Tests.h"
#include "HexModeView.h"
#include "Theme.h"

#include <VFS/FileWindow.h>
#include <VFS/Host.h>
#include <VFS/VFSGenericMemReadOnlyFile.h>

#include <string>

#define PREFIX "NCViewerHexModeView "

using namespace nc::viewer;

namespace {

struct DummyHexTheme : Theme {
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

struct HexContext {
    explicit HexContext(std::string_view _bytes)
    {
        file = std::make_shared<nc::vfs::GenericMemReadOnlyFile>("/sample.bin", nc::vfs::Host::DummyHost(), _bytes);
        REQUIRE(file->Open(nc::vfs::Flags::OF_Read));
        window = std::make_shared<nc::vfs::FileWindow>(file);
        backend = std::make_shared<DataBackend>(window, nc::utility::Encoding::ENCODING_UTF8);
    }
    std::shared_ptr<nc::vfs::GenericMemReadOnlyFile> file;
    std::shared_ptr<nc::vfs::FileWindow> window;
    std::shared_ptr<DataBackend> backend;
};

void RenderOffscreen(NCViewerHexModeView *_view)
{
    [_view layoutSubtreeIfNeeded];
    NSBitmapImageRep *const rep = [_view bitmapImageRepForCachingDisplayInRect:_view.bounds];
    REQUIRE(rep != nil);
    [_view cacheDisplayInRect:_view.bounds toBitmapImageRep:rep];
}

[[clang::no_destroy]] DummyHexTheme g_Theme;

} // namespace

TEST_CASE(PREFIX "Adaptive bytes per row and manual overrides")
{
    const std::string data(128, 'M');
    HexContext ctx{data};
    auto *const view = [[NCViewerHexModeView alloc] initWithFrame:NSMakeRect(0., 0., 420., 300.)
                                                          backend:ctx.backend
                                                            theme:g_Theme];
    CHECK(view.bytesPerRowMode == HexBytesPerRowMode::Auto);
    CHECK(view.effectiveBytesPerRow == 8);

    view.frame = NSMakeRect(0., 0., 520., 300.);
    CHECK(view.effectiveBytesPerRow == 12);
    RenderOffscreen(view);

    view.frame = NSMakeRect(0., 0., 630., 300.);
    CHECK(view.effectiveBytesPerRow == 16);

    view.frame = NSMakeRect(0., 0., 920., 300.);
    CHECK(view.effectiveBytesPerRow == 24);
    RenderOffscreen(view);

    view.frame = NSMakeRect(0., 0., 1400., 300.);
    CHECK(view.effectiveBytesPerRow == 32);

    view.bytesPerRowMode = HexBytesPerRowMode::Bytes8;
    CHECK(view.effectiveBytesPerRow == 8);
    view.bytesPerRowMode = HexBytesPerRowMode::Bytes16;
    CHECK(view.effectiveBytesPerRow == 16);
    view.bytesPerRowMode = HexBytesPerRowMode::Bytes32;
    CHECK(view.effectiveBytesPerRow == 32);

    view.inspectorBigEndian = true;
    CHECK(view.inspectorBigEndian == true);
    view.inspectorVisible = false;
    CHECK(view.inspectorVisible == false);
    RenderOffscreen(view);
    view.inspectorVisible = true;
    CHECK(view.inspectorVisible == true);
    RenderOffscreen(view);
}

TEST_CASE(PREFIX "Offscreen render succeeds for empty and mixed binary files")
{
    SECTION("Empty file")
    {
        HexContext ctx{""};
        auto *const view = [[NCViewerHexModeView alloc] initWithFrame:NSMakeRect(0., 0., 700., 260.)
                                                              backend:ctx.backend
                                                                theme:g_Theme];
        RenderOffscreen(view);
    }
    SECTION("PNG header plus UTF-8 text")
    {
        const std::string payload = std::string{"\x89PNG\r\n\x1A\n\x00\x00\x00\rIHDR", 16} +
                                    std::string{reinterpret_cast<const char *>(u8"你好世界!")};
        HexContext ctx{payload};
        auto *const view = [[NCViewerHexModeView alloc] initWithFrame:NSMakeRect(0., 0., 700., 260.)
                                                              backend:ctx.backend
                                                                theme:g_Theme];
        RenderOffscreen(view);
    }
}

#undef PREFIX
