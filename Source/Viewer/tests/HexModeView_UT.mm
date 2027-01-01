// Copyright (C) 2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#include "Tests.h"
#include "HexModeView.h"
#include "HexModeLayout.h"
#include "Theme.h"
#include "../source/MonospaceGlyphAtlas.h"

#include <Utility/FontExtras.h>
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

namespace {

bool RectHasNonBackgroundPixels(NSBitmapImageRep *_rep, NSRect _rect, NSColor *_bg, CGFloat _view_height)
{
    NSColor *const bg_srgb = [_bg colorUsingColorSpace:NSColorSpace.sRGBColorSpace];
    REQUIRE(bg_srgb != nil);
    const CGFloat scale_x = static_cast<CGFloat>(_rep.pixelsWide) / _rep.size.width;
    const CGFloat scale_y = static_cast<CGFloat>(_rep.pixelsHigh) / _rep.size.height;
    const NSInteger x0 =
        std::clamp<NSInteger>(static_cast<NSInteger>(std::floor(_rect.origin.x * scale_x)), 0, _rep.pixelsWide);
    const NSInteger x1 =
        std::clamp<NSInteger>(static_cast<NSInteger>(std::ceil(NSMaxX(_rect) * scale_x)), 0, _rep.pixelsWide);
    // NSBitmapImageRep colorAtX:y: has y=0 at top of image, matching flipped NSView y.
    const NSInteger y0 =
        std::clamp<NSInteger>(static_cast<NSInteger>(std::floor(_rect.origin.y * scale_y)), 0, _rep.pixelsHigh);
    const NSInteger y1 = std::clamp<NSInteger>(
        static_cast<NSInteger>(std::ceil(std::min<CGFloat>(NSMaxY(_rect), _view_height) * scale_y)),
        0,
        _rep.pixelsHigh);

    for( NSInteger y = y0; y < y1; ++y ) {
        for( NSInteger x = x0; x < x1; ++x ) {
            NSColor *const px = [[_rep colorAtX:x y:y] colorUsingColorSpace:NSColorSpace.sRGBColorSpace];
            if( px == nil )
                continue;
            const double diff = std::abs(px.redComponent - bg_srgb.redComponent) +
                                std::abs(px.greenComponent - bg_srgb.greenComponent) +
                                std::abs(px.blueComponent - bg_srgb.blueComponent);
            if( diff > 0.15 )
                return true;
        }
    }
    return false;
}

} // namespace

@interface NCHexModeAsyncTestDelegate : NSObject <NCViewerHexModeViewDelegate>
@property(nonatomic, readonly) int64_t lastReportedBytePos;
@property(nonatomic, readonly) size_t asyncRequestCount;
@property(nonatomic, readonly) int64_t lastRequestedPos;
@property(nonatomic, readonly) bool hasPendingMove;
- (instancetype)initWithBackend:(std::shared_ptr<nc::viewer::DataBackend>)_backend;
- (void)completePendingMove;
@end

@implementation NCHexModeAsyncTestDelegate {
    std::shared_ptr<nc::viewer::DataBackend> m_Backend;
    int64_t m_LastReportedBytePos;
    size_t m_AsyncRequestCount;
    int64_t m_LastRequestedPos;
    bool m_HasPendingMove;
    int64_t m_PendingPos;
    void (^m_PendingCompletion)(std::expected<void, nc::Error>);
}

@synthesize lastReportedBytePos = m_LastReportedBytePos;
@synthesize asyncRequestCount = m_AsyncRequestCount;
@synthesize lastRequestedPos = m_LastRequestedPos;
@synthesize hasPendingMove = m_HasPendingMove;

- (instancetype)initWithBackend:(std::shared_ptr<nc::viewer::DataBackend>)_backend
{
    self = [super init];
    if( self ) {
        m_Backend = std::move(_backend);
        m_LastReportedBytePos = 0;
        m_AsyncRequestCount = 0;
        m_LastRequestedPos = -1;
        m_HasPendingMove = false;
        m_PendingPos = 0;
    }
    return self;
}

- (std::expected<void, nc::Error>)hexModeView:(NCViewerHexModeView *) [[maybe_unused]] _view
          requestsSyncBackendWindowMovementAt:(int64_t)_position
{
    return m_Backend->MoveWindowSync(_position);
}

- (void)hexModeView:(NCViewerHexModeView *) [[maybe_unused]] _view
    requestsAsyncBackendWindowMovementAt:(int64_t)_position
                              completion:(void (^)(std::expected<void, nc::Error>))_completion
{
    ++m_AsyncRequestCount;
    m_LastRequestedPos = _position;
    if( static_cast<uint64_t>(_position) == m_Backend->FilePos() && _completion == nil ) {
        m_HasPendingMove = false;
        m_PendingCompletion = nil;
        return;
    }
    m_HasPendingMove = true;
    m_PendingPos = _position;
    m_PendingCompletion = [_completion copy];
}

- (void)completePendingMove
{
    if( !m_HasPendingMove )
        return;
    m_HasPendingMove = false;
    const int64_t pos = m_PendingPos;
    void (^completion)(std::expected<void, nc::Error>) = m_PendingCompletion;
    m_PendingCompletion = nil;
    const auto rc = m_Backend->MoveWindowSync(pos);
    if( completion )
        completion(rc);
}

- (void)hexModeView:(NCViewerHexModeView *) [[maybe_unused]] _view
    didScrollAtGlobalBytePosition:(int64_t)_position
             withScrollerPosition:(double) [[maybe_unused]] _scroller_position
{
    m_LastReportedBytePos = _position;
}

- (CFRange)hexModeViewProvideSelection:(NCViewerHexModeView *) [[maybe_unused]] _view
{
    return CFRangeMake(kCFNotFound, 0);
}

- (void)hexModeView:(NCViewerHexModeView *) [[maybe_unused]] _view setSelection:(CFRange) [[maybe_unused]] _selection
{
}

@end

TEST_CASE(PREFIX "Batched glyph rendering places ruler, address, hex, and snippet ink inside expected rects")
{
    std::string payload;
    // Row 0: printable ASCII + null + control + high byte
    payload.append("Hello!\x00\x0A\x7F\xFF\x80World", 15);
    payload.push_back('!');
    // Row 1: UTF-8 Cyrillic to exercise CTLine snippet fallback alongside batched hex glyphs
    payload.append(reinterpret_cast<const char *>(u8"Привет!!"));

    HexContext ctx{payload};
    auto *const view = [[NCViewerHexModeView alloc] initWithFrame:NSMakeRect(0., 0., 760., 260.)
                                                          backend:ctx.backend
                                                            theme:g_Theme];
    view.bytesPerRowMode = HexBytesPerRowMode::Bytes16;
    view.inspectorVisible = false;
    [view layoutSubtreeIfNeeded];

    NSBitmapImageRep *const rep = [view bitmapImageRepForCachingDisplayInRect:view.bounds];
    REQUIRE(rep != nil);
    [view cacheDisplayInRect:view.bounds toBitmapImageRep:rep];

    NSColor *const bg = g_Theme.ViewerBackgroundColor();
    const nc::utility::FontGeometryInfo fi{(__bridge CTFontRef)g_Theme.Font()};
    const double hdr_h = std::ceil(fi.LineHeight()) + 8.;
    const double row0_y = hdr_h + 2.;
    const double lh = fi.LineHeight();
    const double w = fi.PreciseMonospaceWidth();
    const double addr_x = 8.;
    const double col0_x = std::floor(addr_x + (8. * w) + 16.);
    const double col0_w = ((8. * 3.) - 1.) * w;
    const double col1_x = std::floor(col0_x + col0_w + 10.);
    const double snippet_x = std::floor(col1_x + col0_w + 16.);

    // Ruler labels ("00".."07") inside header band (must not be upside-down / off-canvas)
    CHECK(RectHasNonBackgroundPixels(rep, NSMakeRect(col0_x, 2., col0_w, hdr_h - 4.), bg, view.bounds.size.height));
    // Row 0 address, hex col 0, hex col 1, and ASCII+dot snippet
    CHECK(RectHasNonBackgroundPixels(rep, NSMakeRect(addr_x, row0_y, 8. * w, lh), bg, view.bounds.size.height));
    CHECK(RectHasNonBackgroundPixels(rep, NSMakeRect(col0_x, row0_y, col0_w, lh), bg, view.bounds.size.height));
    CHECK(RectHasNonBackgroundPixels(rep, NSMakeRect(col1_x, row0_y, col0_w, lh), bg, view.bounds.size.height));
    CHECK(RectHasNonBackgroundPixels(rep, NSMakeRect(snippet_x, row0_y, 16. * w, lh), bg, view.bounds.size.height));
    // Row 1 UTF-8 Cyrillic fallback snippet
    CHECK(
        RectHasNonBackgroundPixels(rep, NSMakeRect(snippet_x, row0_y + lh, 12. * w, lh), bg, view.bounds.size.height));
}

TEST_CASE(PREFIX "CTFontDrawGlyphs in flipped context matches CTLineDraw baseline and glyph orientation")
{
    const CTFontRef font = (__bridge CTFontRef)g_Theme.Font();
    REQUIRE(font != nullptr);
    const nc::utility::FontGeometryInfo fi{font};
    const double mono_w = fi.PreciseMonospaceWidth();
    const int width = 120;
    const int height = 32;
    const double origin_x = 8.;
    const double baseline_y = 22.;

    auto make_bitmap = [&]() {
        NSBitmapImageRep *const rep = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:nullptr
                                                                              pixelsWide:width
                                                                              pixelsHigh:height
                                                                           bitsPerSample:8
                                                                         samplesPerPixel:4
                                                                                hasAlpha:YES
                                                                                isPlanar:NO
                                                                          colorSpaceName:NSCalibratedRGBColorSpace
                                                                             bytesPerRow:NSInteger{width} * 4
                                                                            bitsPerPixel:32];
        REQUIRE(rep != nil);
        return rep;
    };

    auto draw_into = [&](NSBitmapImageRep *_rep, auto _fn) {
        NSGraphicsContext *const gctx = [NSGraphicsContext graphicsContextWithBitmapImageRep:_rep];
        REQUIRE(gctx != nil);
        [NSGraphicsContext saveGraphicsState];
        NSGraphicsContext.currentContext = gctx;
        const CGContextRef ctx = gctx.CGContext;
        // Flip to match NCViewerHexModeView (isFlipped == YES)
        CGContextTranslateCTM(ctx, 0., height);
        CGContextScaleCTM(ctx, 1., -1.);
        CGContextSetRGBFillColor(ctx, 1., 1., 1., 1.);
        CGContextFillRect(ctx, CGRectMake(0., 0., width, height));
        CGContextSetTextDrawingMode(ctx, kCGTextFill);
        CGContextSetShouldSmoothFonts(ctx, false);
        CGContextSetShouldAntialias(ctx, true);
        _fn(ctx);
        [NSGraphicsContext restoreGraphicsState];
    };

    // Asymmetric glyphs ('4', 'A', 'F', '7') immediately catch vertical inversion or baseline drift
    NSBitmapImageRep *const ref_rep = make_bitmap();
    draw_into(ref_rep, [&](CGContextRef _ctx) {
        CGContextSetTextMatrix(_ctx, CGAffineTransformMake(1., 0., 0., -1., 0., 0.));
        const void *keys[2] = {kCTFontAttributeName, kCTForegroundColorAttributeName};
        const void *values[2] = {font, CGColorGetConstantColor(kCGColorBlack)};
        const auto attrs = nc::base::CFPtr<CFDictionaryRef>::adopt(CFDictionaryCreate(
            nullptr, keys, values, 2, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks));
        const auto attr = nc::base::CFPtr<CFAttributedStringRef>::adopt(
            CFAttributedStringCreate(nullptr, CFSTR("4AF7"), attrs.get()));
        const auto line = nc::base::CFPtr<CTLineRef>::adopt(CTLineCreateWithAttributedString(attr.get()));
        CGContextSetTextPosition(_ctx, origin_x, baseline_y);
        CTLineDraw(line.get(), _ctx);
    });

    NSBitmapImageRep *const fast_rep = make_bitmap();
    draw_into(fast_rep, [&](CGContextRef _ctx) {
        CGContextSetTextMatrix(_ctx, CGAffineTransformMake(1., 0., 0., -1., 0., 0.));
        CGContextSetFillColorWithColor(_ctx, CGColorGetConstantColor(kCGColorBlack));
        constexpr std::array<UniChar, 4> chars = {'4', 'A', 'F', '7'};
        std::array<CGGlyph, 4> glyphs{};
        REQUIRE(CTFontGetGlyphsForCharacters(font, chars.data(), glyphs.data(), chars.size()));
        std::array<CGPoint, 4> positions{};
        for( size_t i = 0; i < chars.size(); ++i )
            positions[i] = CGPointMake(origin_x + (static_cast<double>(i) * mono_w), -baseline_y);
        CTFontDrawGlyphs(font, glyphs.data(), positions.data(), glyphs.size(), _ctx);
    });

    const uint8_t *const ref_px = ref_rep.bitmapData;
    const uint8_t *const fast_px = fast_rep.bitmapData;
    size_t dark_ref = 0;
    size_t differing_px = 0;
    for( int i = 0; i < width * height; ++i ) {
        const ptrdiff_t px_off = ptrdiff_t{i} * 4;
        const uint8_t r_ref = ref_px[px_off];
        const uint8_t r_fast = fast_px[px_off];
        if( r_ref < 200 )
            ++dark_ref;
        if( std::abs(static_cast<int>(r_ref) - static_cast<int>(r_fast)) > 8 )
            ++differing_px;
    }
    REQUIRE(dark_ref > 40);
    CHECK(differing_px == 0);
}

TEST_CASE(PREFIX "Proactive cross-window prefetch preserves live scroll progress and cancels on reversal")
{
    // 128 KiB file with 32 KiB window (2048 rows at 16 B/row)
    std::string data(size_t{128} * 1024, '\0');
    for( size_t i = 0; i < data.size(); ++i )
        data[i] = static_cast<char>('A' + (i % 26));

    HexContext ctx{data, size_t{32} * 1024};
    auto *const delegate = [[NCHexModeAsyncTestDelegate alloc] initWithBackend:ctx.backend];
    auto *const view = [[NCViewerHexModeView alloc] initWithFrame:NSMakeRect(0., 0., 700., 260.)
                                                          backend:ctx.backend
                                                            theme:g_Theme];
    view.bytesPerRowMode = HexBytesPerRowMode::Bytes16;
    view.delegate = delegate;

    SECTION("Prefetch starts before hitting MaxTopRow and preserves live rows scrolled during I/O")
    {
        // Window [0, 32K) has 2048 rows; prefetch margin is 64 rows below MaxTopRow (~2038).
        // Jump into the lower prefetch margin (row 1980) and scroll down.
        REQUIRE([view scrollToGlobalBytesOffset:int64_t{1980} * 16]);
        CHECK_FALSE(delegate.hasPendingMove);

        // One line down triggers proactive prefetch before reaching MaxTopRow
        [view moveDown:nil];
        CHECK(delegate.hasPendingMove);
        CHECK(delegate.lastReportedBytePos == 1981 * 16);

        // Keep scrolling smoothly while background I/O is in flight
        for( int i = 0; i < 5; ++i )
            [view moveDown:nil];
        CHECK(delegate.lastReportedBytePos == 1986 * 16);

        // Complete background window slide: must keep the live byte offset without jumping back
        [delegate completePendingMove];
        CHECK(delegate.lastReportedBytePos == 1986 * 16);
        CHECK(ctx.backend->FilePos() > 0);
    }

    SECTION("Reversing scroll direction cancels in-flight directional prefetch")
    {
        REQUIRE([view scrollToGlobalBytesOffset:int64_t{1980} * 16]);
        [view moveDown:nil];
        REQUIRE(delegate.hasPendingMove);
        const size_t reqs_before = delegate.asyncRequestCount;

        // Scroll back up -> must cancel the downward prefetch
        [view moveUp:nil];
        CHECK_FALSE(delegate.hasPendingMove);
        CHECK(delegate.asyncRequestCount > reqs_before);
        CHECK(delegate.lastReportedBytePos == 1980 * 16);
    }
}

TEST_CASE(PREFIX "Boundary scroll coalesces pending rows while async window move is in flight")
{
    // 512-byte window (32 rows of 16 B) over a 4 KiB file so MaxTopRow (~26) < 64 (boundary-only trigger)
    std::string data(4096, 'Z');
    HexContext ctx{data, 512};
    auto *const delegate = [[NCHexModeAsyncTestDelegate alloc] initWithBackend:ctx.backend];
    auto *const view = [[NCViewerHexModeView alloc] initWithFrame:NSMakeRect(0., 0., 700., 120.)
                                                          backend:ctx.backend
                                                            theme:g_Theme];
    view.bytesPerRowMode = HexBytesPerRowMode::Bytes16;
    view.inspectorVisible = false;
    view.delegate = delegate;

    // Move to MaxTopRow inside first 512-byte window: landing on MaxTopRow triggers async slide with 0 pending rows
    for( int i = 0; i < 40 && !delegate.hasPendingMove; ++i )
        [view moveDown:nil];
    REQUIRE(delegate.hasPendingMove);
    const int64_t pos_at_boundary = delegate.lastReportedBytePos;

    // Three additional down steps while async move is in flight must all be coalesced and applied on completion
    [view moveDown:nil];
    [view moveDown:nil];
    [view moveDown:nil];

    [delegate completePendingMove];
    CHECK(delegate.lastReportedBytePos == pos_at_boundary + (int64_t{3} * 16));
}

namespace {

struct SwitchableFontHexTheme : Theme {
    NSFont *current_font = [NSFont fontWithName:@"Menlo-Regular" size:13.];
    [[nodiscard]] NSFont *Font() const override { return current_font; }
    [[nodiscard]] NSColor *OverlayColor() const override { return NSColor.grayColor; }
    [[nodiscard]] NSColor *TextColor() const override { return NSColor.blackColor; }
    [[nodiscard]] NSColor *TextSyntaxCommentColor() const override { return NSColor.darkGrayColor; }
    [[nodiscard]] NSColor *TextSyntaxPreprocessorColor() const override { return NSColor.systemOrangeColor; }
    [[nodiscard]] NSColor *TextSyntaxKeywordColor() const override { return NSColor.systemBlueColor; }
    [[nodiscard]] NSColor *TextSyntaxOperatorColor() const override { return NSColor.systemTealColor; }
    [[nodiscard]] NSColor *TextSyntaxIdentifierColor() const override { return NSColor.blackColor; }
    [[nodiscard]] NSColor *TextSyntaxNumberColor() const override { return NSColor.systemRedColor; }
    [[nodiscard]] NSColor *TextSyntaxStringColor() const override { return NSColor.systemGreenColor; }
    [[nodiscard]] NSColor *ViewerSelectionColor() const override
    {
        return [NSColor colorWithSRGBRed:0.2 green:0.5 blue:0.95 alpha:1.0];
    }
    [[nodiscard]] NSColor *ViewerBackgroundColor() const override { return NSColor.whiteColor; }
    void ObserveChanges(std::function<void()> /*_callback*/) override {}
};

bool RectHasBlueDominantPixels(NSBitmapImageRep *_rep, NSRect _rect, CGFloat _view_height)
{
    const CGFloat scale_x = static_cast<CGFloat>(_rep.pixelsWide) / _rep.size.width;
    const CGFloat scale_y = static_cast<CGFloat>(_rep.pixelsHigh) / _rep.size.height;
    const NSInteger x0 =
        std::clamp<NSInteger>(static_cast<NSInteger>(std::floor(_rect.origin.x * scale_x)), 0, _rep.pixelsWide);
    const NSInteger x1 =
        std::clamp<NSInteger>(static_cast<NSInteger>(std::ceil(NSMaxX(_rect) * scale_x)), 0, _rep.pixelsWide);
    const NSInteger y0 =
        std::clamp<NSInteger>(static_cast<NSInteger>(std::floor(_rect.origin.y * scale_y)), 0, _rep.pixelsHigh);
    const NSInteger y1 = std::clamp<NSInteger>(
        static_cast<NSInteger>(std::ceil(std::min<CGFloat>(NSMaxY(_rect), _view_height) * scale_y)),
        0,
        _rep.pixelsHigh);

    for( NSInteger y = y0; y < y1; ++y ) {
        for( NSInteger x = x0; x < x1; ++x ) {
            NSColor *const px = [[_rep colorAtX:x y:y] colorUsingColorSpace:NSColorSpace.sRGBColorSpace];
            if( px == nil )
                continue;
            if( px.blueComponent > 0.7 && (px.blueComponent - px.redComponent) > 0.35 )
                return true;
        }
    }
    return false;
}

} // namespace

TEST_CASE(PREFIX "ASCII snippet selection, search highlights, non-ASCII encodings, and proportional font fallback")
{
    SwitchableFontHexTheme theme;
    // Row 0: pure ASCII (fast path); Row 1: UTF-8 CJK + emoji (CTLine snippet fallback)
    std::string payload = "0123456789ABCDEF";
    payload.append(reinterpret_cast<const char *>(u8"中文😀!"));
    HexContext ctx{payload};
    auto *const delegate = [[NCHexModeTestDelegate alloc] initWithBackend:ctx.backend];
    auto *const view = [[NCViewerHexModeView alloc] initWithFrame:NSMakeRect(0., 0., 760., 260.)
                                                          backend:ctx.backend
                                                            theme:theme];
    view.bytesPerRowMode = HexBytesPerRowMode::Bytes16;
    view.inspectorVisible = false;
    view.delegate = delegate;

    // Select bytes [2, 6) ("2345") and also add secondary search highlight on bytes [8, 12) ("89AB").
    delegate.selection = CFRangeMake(2, 4);
    [view setSearchHighlightRanges:{CFRangeMake(8, 4), CFRangeMake(16, 6)}];
    [view selectionHasChanged];
    [view layoutSubtreeIfNeeded];

    NSBitmapImageRep *const rep = [view bitmapImageRepForCachingDisplayInRect:view.bounds];
    REQUIRE(rep != nil);
    [view cacheDisplayInRect:view.bounds toBitmapImageRep:rep];

    const nc::utility::FontGeometryInfo fi{(__bridge CTFontRef)theme.Font()};
    const double hdr_h = std::ceil(fi.LineHeight()) + 8.;
    const double row0_y = hdr_h + 2.;
    const double lh = fi.LineHeight();
    const double w = fi.PreciseMonospaceWidth();
    const double col0_x = std::floor(8. + (8. * w) + 16.);
    const double col0_w = ((8. * 3.) - 1.) * w;
    const double col1_x = std::floor(col0_x + col0_w + 10.);
    const double snippet_x = std::floor(col1_x + col0_w + 16.);

    // Blue selection background must appear in both hex col 0 (bytes 2..5) AND ASCII snippet (chars 2..5),
    // and must NOT leak onto unselected bytes 0..1 of the snippet.
    CHECK(RectHasBlueDominantPixels(
        rep, NSMakeRect(col0_x + (2. * 3. * w), row0_y, 4. * 3. * w - w, lh), view.bounds.size.height));
    CHECK(
        RectHasBlueDominantPixels(rep, NSMakeRect(snippet_x + (2. * w), row0_y, 4. * w, lh), view.bounds.size.height));
    CHECK_FALSE(RectHasBlueDominantPixels(rep, NSMakeRect(snippet_x, row0_y, 1.5 * w, lh), view.bounds.size.height));

    // Row 1 UTF-8 CJK + emoji fallback snippet must render non-background ink.
    CHECK(RectHasNonBackgroundPixels(
        rep, NSMakeRect(snippet_x, row0_y + lh, 10. * w, lh), NSColor.whiteColor, view.bounds.size.height));

    // Copy parity for selected ASCII bytes.
    [view copy:nil];
    CHECK([[NSPasteboard.generalPasteboard stringForType:NSPasteboardTypeString] isEqualToString:@"32 33 34 35"]);

    // Switching to a proportional font invalidates MonospaceGlyphAtlas and falls back cleanly to CTLineDraw.
    theme.current_font = [NSFont fontWithName:@"Helvetica" size:13.];
    REQUIRE(theme.current_font != nil);
    const auto prop_atlas = MonospaceGlyphAtlas::Build(
        (__bridge CTFontRef)theme.current_font, nc::utility::FontGeometryInfo{(__bridge CTFontRef)theme.current_font});
    CHECK_FALSE(prop_atlas.valid);
    [view themeHasChanged];
    RenderOffscreen(view);

    // Switching back to Menlo restores the valid monospace atlas and renders cleanly.
    theme.current_font = [NSFont fontWithName:@"Menlo-Regular" size:13.];
    [view themeHasChanged];
    RenderOffscreen(view);
}

namespace {

struct LuminanceRange {
    double min_luma = 1.0;
    double max_luma = 0.0;
    size_t count = 0;
};

LuminanceRange MeasureRectLuminance(NSBitmapImageRep *_rep, NSRect _rect, CGFloat _view_height)
{
    const CGFloat scale_x = static_cast<CGFloat>(_rep.pixelsWide) / _rep.size.width;
    const CGFloat scale_y = static_cast<CGFloat>(_rep.pixelsHigh) / _rep.size.height;
    const NSInteger x0 =
        std::clamp<NSInteger>(static_cast<NSInteger>(std::floor(_rect.origin.x * scale_x)), 0, _rep.pixelsWide);
    const NSInteger x1 =
        std::clamp<NSInteger>(static_cast<NSInteger>(std::ceil(NSMaxX(_rect) * scale_x)), 0, _rep.pixelsWide);
    const NSInteger y0 =
        std::clamp<NSInteger>(static_cast<NSInteger>(std::floor(_rect.origin.y * scale_y)), 0, _rep.pixelsHigh);
    const NSInteger y1 = std::clamp<NSInteger>(
        static_cast<NSInteger>(std::ceil(std::min<CGFloat>(NSMaxY(_rect), _view_height) * scale_y)),
        0,
        _rep.pixelsHigh);

    LuminanceRange range;
    for( NSInteger y = y0; y < y1; ++y ) {
        for( NSInteger x = x0; x < x1; ++x ) {
            NSColor *const px = [[_rep colorAtX:x y:y] colorUsingColorSpace:NSColorSpace.sRGBColorSpace];
            if( px == nil )
                continue;
            const double luma = (0.2126 * px.redComponent) + (0.7152 * px.greenComponent) + (0.0722 * px.blueComponent);
            range.min_luma = std::min(range.min_luma, luma);
            range.max_luma = std::max(range.max_luma, luma);
            ++range.count;
        }
    }
    return range;
}

} // namespace

TEST_CASE(PREFIX "viewDidChangeEffectiveAppearance and viewDidMoveToWindow refresh non-ASCII fallback rows")
{
    // Row 0: printable ASCII (atlas fast path); Row 1: UTF-8 CJK (HexModeFrame CTLine fallback).
    std::string payload = "0123456789ABCDEF";
    payload.append(reinterpret_cast<const char *>(u8"中文漢字テスト！"));

    const nc::utility::FontGeometryInfo fi{(__bridge CTFontRef)g_Theme.Font()};
    const double hdr_h = std::ceil(fi.LineHeight()) + 8.;
    const double row0_y = hdr_h + 2.;
    const double lh = fi.LineHeight();
    const double w = fi.PreciseMonospaceWidth();
    const double col0_x = std::floor(8. + (8. * w) + 16.);
    const double col0_w = ((8. * 3.) - 1.) * w;
    const double col1_x = std::floor(col0_x + col0_w + 10.);
    const double snippet_x = std::floor(col1_x + col0_w + 16.);
    const NSRect cjk_snippet_rect = NSMakeRect(snippet_x, row0_y + lh, 12. * w, lh);

    SECTION("Switching window appearance from Aqua to DarkAqua updates non-ASCII fallback CTLine ink")
    {
        @autoreleasepool {
            HexContext ctx{payload};
            auto *const delegate = [[NCHexModeTestDelegate alloc] initWithBackend:ctx.backend];
            auto *const view = [[NCViewerHexModeView alloc] initWithFrame:NSMakeRect(0., 0., 760., 260.)
                                                                  backend:ctx.backend
                                                                    theme:g_Theme];
            view.bytesPerRowMode = HexBytesPerRowMode::Bytes16;
            view.inspectorVisible = false;
            view.delegate = delegate;

            NSWindow *const host_window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0., 0., 760., 260.)
                                                                      styleMask:NSWindowStyleMaskTitled
                                                                        backing:NSBackingStoreBuffered
                                                                          defer:NO];
            host_window.releasedWhenClosed = NO;
            host_window.appearance = [NSAppearance appearanceNamed:NSAppearanceNameAqua];
            host_window.contentView = view;
            [view layoutSubtreeIfNeeded];

            // Light appearance: bright background with dark CJK fallback ink.
            NSBitmapImageRep *const light_rep = [view bitmapImageRepForCachingDisplayInRect:view.bounds];
            REQUIRE(light_rep != nil);
            [view cacheDisplayInRect:view.bounds toBitmapImageRep:light_rep];
            const auto light_luma = MeasureRectLuminance(light_rep, cjk_snippet_rect, view.bounds.size.height);
            REQUIRE(light_luma.count > 0);
            CHECK(light_luma.max_luma > 0.8);
            CHECK(light_luma.min_luma < 0.35);

            // Switch to DarkAqua while thread drawing appearance is explicitly Aqua to prove
            // viewDidChangeEffectiveAppearance resolves dynamic colors via self.effectiveAppearance
            // AND rebuilds m_Frame so CJK CTLine fallback rows render bright ink on dark background.
            [[NSAppearance appearanceNamed:NSAppearanceNameAqua] performAsCurrentDrawingAppearance:^{
              host_window.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
            }];
            [view layoutSubtreeIfNeeded];

            NSBitmapImageRep *const dark_rep = [view bitmapImageRepForCachingDisplayInRect:view.bounds];
            REQUIRE(dark_rep != nil);
            [view cacheDisplayInRect:view.bounds toBitmapImageRep:dark_rep];
            const auto dark_luma = MeasureRectLuminance(dark_rep, cjk_snippet_rect, view.bounds.size.height);
            REQUIRE(dark_luma.count > 0);
            CHECK(dark_luma.min_luma < 0.3);
            CHECK(dark_luma.max_luma > 0.65);

            host_window.contentView = nil;
        }
    }

    SECTION("Attaching a detached Aqua-initialized view to a DarkAqua window refreshes fallback CTLine ink")
    {
        @autoreleasepool {
            HexContext ctx{payload};
            auto *const delegate = [[NCHexModeTestDelegate alloc] initWithBackend:ctx.backend];
            __block NCViewerHexModeView *view = nil;
            [[NSAppearance appearanceNamed:NSAppearanceNameAqua] performAsCurrentDrawingAppearance:^{
              view = [[NCViewerHexModeView alloc] initWithFrame:NSMakeRect(0., 0., 760., 260.)
                                                        backend:ctx.backend
                                                          theme:g_Theme];
              view.bytesPerRowMode = HexBytesPerRowMode::Bytes16;
              view.inspectorVisible = false;
              view.delegate = delegate;
            }];
            REQUIRE(view != nil);

            NSWindow *const host_window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0., 0., 760., 260.)
                                                                      styleMask:NSWindowStyleMaskTitled
                                                                        backing:NSBackingStoreBuffered
                                                                          defer:NO];
            host_window.releasedWhenClosed = NO;
            host_window.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
            [[NSAppearance appearanceNamed:NSAppearanceNameAqua] performAsCurrentDrawingAppearance:^{
              host_window.contentView = view;
            }];
            [view layoutSubtreeIfNeeded];

            NSBitmapImageRep *const dark_rep = [view bitmapImageRepForCachingDisplayInRect:view.bounds];
            REQUIRE(dark_rep != nil);
            [view cacheDisplayInRect:view.bounds toBitmapImageRep:dark_rep];
            const auto dark_luma = MeasureRectLuminance(dark_rep, cjk_snippet_rect, view.bounds.size.height);
            REQUIRE(dark_luma.count > 0);
            CHECK(dark_luma.min_luma < 0.3);
            CHECK(dark_luma.max_luma > 0.65);

            host_window.contentView = nil;
        }
    }
}

@interface NCHexModeSyncAsyncDelegate : NCHexModeTestDelegate
@property(nonatomic, readonly) int asyncRequestCount;
@end

@implementation NCHexModeSyncAsyncDelegate {
    std::shared_ptr<nc::viewer::DataBackend> m_SyncAsyncBackend;
    int m_AsyncRequestCount;
}

@synthesize asyncRequestCount = m_AsyncRequestCount;

- (instancetype)initWithBackend:(std::shared_ptr<nc::viewer::DataBackend>)_backend
{
    self = [super initWithBackend:_backend];
    if( self ) {
        m_SyncAsyncBackend = std::move(_backend);
        m_AsyncRequestCount = 0;
    }
    return self;
}

- (void)hexModeView:(NCViewerHexModeView *) [[maybe_unused]] _view
    requestsAsyncBackendWindowMovementAt:(int64_t)_position
                              completion:(void (^)(std::expected<void, nc::Error>))_completion
{
    ++m_AsyncRequestCount;
    const auto rc = m_SyncAsyncBackend->MoveWindowSync(_position);
    if( _completion )
        _completion(rc);
}

@end

TEST_CASE(PREFIX "Synchronous async-delegate completion advances rows and pages across window boundaries")
{
    @autoreleasepool {
        // 32 KiB file with 4 KiB window forces multiple window crossings in 16-byte rows.
        std::string payload(size_t{32} * 1024, '\0');
        for( size_t i = 0; i < payload.size(); ++i )
            payload[i] = static_cast<char>('A' + (i % 26));

        HexContext ctx{payload, size_t{4} * 1024};
        auto *const delegate = [[NCHexModeSyncAsyncDelegate alloc] initWithBackend:ctx.backend];
        auto *const view = [[NCViewerHexModeView alloc] initWithFrame:NSMakeRect(0., 0., 760., 260.)
                                                              backend:ctx.backend
                                                                theme:g_Theme];
        view.bytesPerRowMode = HexBytesPerRowMode::Bytes16;
        view.inspectorVisible = false;
        view.delegate = delegate;
        [view layoutSubtreeIfNeeded];

        int64_t prev_pos = delegate.lastReportedBytePos;
        for( int p = 0; p < 30; ++p ) {
            [view pageDown:nil];
            CHECK(delegate.lastReportedBytePos >= prev_pos);
            prev_pos = delegate.lastReportedBytePos;
        }
        CHECK(delegate.asyncRequestCount > 0);
        CHECK(ctx.backend->FilePos() > 0);
        CHECK(delegate.lastReportedBytePos > 4 * 1024);

        const int64_t mid_pos = delegate.lastReportedBytePos;
        for( int p = 0; p < 30; ++p ) {
            [view pageUp:nil];
        }
        CHECK(delegate.lastReportedBytePos < mid_pos);
        CHECK(ctx.backend->FilePos() == 0);
    }
}

#undef PREFIX
