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
    explicit HexContext(std::string_view _bytes,
                        size_t _window_size = nc::vfs::FileWindow::DefaultWindowSize,
                        nc::utility::Encoding _encoding = nc::utility::Encoding::ENCODING_UTF8)
    {
        file = std::make_shared<nc::vfs::GenericMemReadOnlyFile>("/sample.bin", nc::vfs::Host::DummyHost(), _bytes);
        REQUIRE(file->Open(nc::vfs::Flags::OF_Read));
        window = std::make_shared<nc::vfs::FileWindow>();
        REQUIRE(window->Attach(file, static_cast<int>(_window_size), 0));
        backend = std::make_shared<DataBackend>(window, _encoding);
    }
    std::shared_ptr<nc::vfs::GenericMemReadOnlyFile> file;
    std::shared_ptr<nc::vfs::FileWindow> window;
    std::shared_ptr<DataBackend> backend;
};

} // namespace

@interface NCHexModeTestDelegate : NSObject <NCViewerHexModeViewDelegate>
@property(nonatomic) CFRange selection;
@property(nonatomic, readonly) int64_t lastReportedBytePos;
@property(nonatomic, readonly) double lastReportedScrollerPos;
- (instancetype)initWithBackend:(std::shared_ptr<nc::viewer::DataBackend>)_backend;
@end

@implementation NCHexModeTestDelegate {
    std::shared_ptr<nc::viewer::DataBackend> m_Backend;
    CFRange m_Selection;
    int64_t m_LastReportedBytePos;
    double m_LastReportedScrollerPos;
}

@synthesize selection = m_Selection;
@synthesize lastReportedBytePos = m_LastReportedBytePos;
@synthesize lastReportedScrollerPos = m_LastReportedScrollerPos;

- (instancetype)initWithBackend:(std::shared_ptr<nc::viewer::DataBackend>)_backend
{
    self = [super init];
    if( self ) {
        m_Backend = std::move(_backend);
        m_Selection = CFRangeMake(kCFNotFound, 0);
        m_LastReportedBytePos = 0;
        m_LastReportedScrollerPos = 0.;
    }
    return self;
}

- (std::expected<void, nc::Error>)hexModeView:(NCViewerHexModeView *) [[maybe_unused]] _view
          requestsSyncBackendWindowMovementAt:(int64_t)_position
{
    return m_Backend->MoveWindowSync(_position);
}

- (void)hexModeView:(NCViewerHexModeView *) [[maybe_unused]] _view
    didScrollAtGlobalBytePosition:(int64_t)_position
             withScrollerPosition:(double)_scroller_position
{
    m_LastReportedBytePos = _position;
    m_LastReportedScrollerPos = _scroller_position;
}

- (CFRange)hexModeViewProvideSelection:(NCViewerHexModeView *) [[maybe_unused]] _view
{
    return m_Selection;
}

- (void)hexModeView:(NCViewerHexModeView *) [[maybe_unused]] _view setSelection:(CFRange)_selection
{
    m_Selection = _selection;
}

@end

namespace {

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

TEST_CASE(PREFIX "Offscreen render succeeds for empty, 1-byte UTF-16, and continuation-row files")
{
    SECTION("Empty file")
    {
        HexContext ctx{""};
        auto *const view = [[NCViewerHexModeView alloc] initWithFrame:NSMakeRect(0., 0., 700., 260.)
                                                              backend:ctx.backend
                                                                theme:g_Theme];
        RenderOffscreen(view);
    }
    SECTION("1-byte UTF-16LE file")
    {
        HexContext ctx{std::string{"A"}, 64, nc::utility::Encoding::ENCODING_UTF16LE};
        auto *const view = [[NCViewerHexModeView alloc] initWithFrame:NSMakeRect(0., 0., 700., 260.)
                                                              backend:ctx.backend
                                                                theme:g_Theme];
        RenderOffscreen(view);
    }
    SECTION("PNG header plus UTF-8 text and trailing continuation row")
    {
        const std::string payload = std::string(15, 'X') + std::string{reinterpret_cast<const char *>(u8"\U0001F600")};
        HexContext ctx{payload};
        auto *const view = [[NCViewerHexModeView alloc] initWithFrame:NSMakeRect(0., 0., 700., 260.)
                                                              backend:ctx.backend
                                                                theme:g_Theme];
        view.bytesPerRowMode = HexBytesPerRowMode::Bytes16;
        RenderOffscreen(view);
    }
}

TEST_CASE(PREFIX "Copy guards cross-window selections and never overwrites pasteboard on non-resident selection")
{
    std::string data(256, '\0');
    for( size_t i = 0; i < data.size(); ++i )
        data[i] = static_cast<char>(i & 0xFF);
    HexContext ctx{data, 64};
    auto *const delegate = [[NCHexModeTestDelegate alloc] initWithBackend:ctx.backend];
    auto *const view = [[NCViewerHexModeView alloc] initWithFrame:NSMakeRect(0., 0., 700., 260.)
                                                          backend:ctx.backend
                                                            theme:g_Theme];
    view.delegate = delegate;

    NSMenuItem *const copy_item = [[NSMenuItem alloc] initWithTitle:@"Copy" action:@selector(copy:) keyEquivalent:@"c"];
    NSPasteboard *const pb = NSPasteboard.generalPasteboard;

    // Resident selection copies exact hex bytes
    delegate.selection = CFRangeMake(0, 4);
    CHECK([view validateUserInterfaceItem:copy_item]);
    [view copy:nil];
    CHECK([[pb stringForType:NSPasteboardTypeString] isEqualToString:@"00 01 02 03"]);

    // Cross-window selection (e.g. Cmd+A over multi-window file) must NOT silently truncate or wipe clipboard
    delegate.selection = CFRangeMake(0, 200);
    CHECK_FALSE([view validateUserInterfaceItem:copy_item]);
    [view copy:nil];
    CHECK([[pb stringForType:NSPasteboardTypeString] isEqualToString:@"00 01 02 03"]);

    // Off-window selection must also refuse copy and keep pasteboard untouched
    delegate.selection = CFRangeMake(128, 4);
    CHECK_FALSE([view validateUserInterfaceItem:copy_item]);
    [view copy:nil];
    CHECK([[pb stringForType:NSPasteboardTypeString] isEqualToString:@"00 01 02 03"]);
}

TEST_CASE(PREFIX "Preserves EOF pinning on resize and keeps fully-visible seeks at Home")
{
    SECTION("Scrollable file stays pinned to EOF across resize")
    {
        const std::string data(1024, 'Z');
        HexContext ctx{data, 1024};
        auto *const delegate = [[NCHexModeTestDelegate alloc] initWithBackend:ctx.backend];
        auto *const view = [[NCViewerHexModeView alloc] initWithFrame:NSMakeRect(0., 0., 700., 200.)
                                                              backend:ctx.backend
                                                                theme:g_Theme];
        view.bytesPerRowMode = HexBytesPerRowMode::Bytes16;
        view.delegate = delegate;

        REQUIRE([view scrollToGlobalBytesOffset:1024]);
        CHECK([view isAtTheEnd]);

        view.frame = NSMakeRect(0., 0., 700., 360.);
        CHECK([view isAtTheEnd]);
    }

    SECTION("Seeking inside a fully visible file does not pin to End when shrunk")
    {
        const std::string data(64, 'K');
        HexContext ctx{data, 64};
        auto *const delegate = [[NCHexModeTestDelegate alloc] initWithBackend:ctx.backend];
        auto *const view = [[NCViewerHexModeView alloc] initWithFrame:NSMakeRect(0., 0., 700., 400.)
                                                              backend:ctx.backend
                                                                theme:g_Theme];
        view.bytesPerRowMode = HexBytesPerRowMode::Bytes16;
        view.delegate = delegate;

        CHECK([view isAtTheBeginning]);
        CHECK([view isAtTheEnd]);
        REQUIRE([view scrollToGlobalBytesOffset:16]);

        // Shrink height so only 1 row fits: should stay at byte 0 (Home), not jump to EOF
        view.frame = NSMakeRect(0., 0., 700., 112.);
        CHECK(delegate.lastReportedBytePos == 0);
    }
}

#undef PREFIX
