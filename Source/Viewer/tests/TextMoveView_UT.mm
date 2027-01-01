// Copyright (C) 2021-2025 Michael Kazakov. Subject to GNU General Public License version 3.
#include "Tests.h"
#include "TextModeView.h"
#include "TextModeFrame.h"
#include "Theme.h"
#include "Highlighting/SettingsStorage.h"
#include "TextModeWorkingSet.h"
#include "../source/MonospaceGlyphAtlas.h"
#include "ViewerView.h"
#include "ViewerViewController.h"
#include "ViewerFooter.h"
#include "ViewerSearchView.h"
#include "PreviewModeView.h"
#include "History.h"
#include "InternalViewerWindowController.h"
#include "ViewerSheet.h"
#include <Config/ConfigImpl.h>
#include <Config/NonPersistentOverwritesStorage.h>
#include <Utility/ActionsShortcutsManager.h>
#include <Utility/Encodings.h>
#include <Utility/TemporaryFileStorageImpl.h>
#include <Base/algo.h>
#include <VFS/VFSGenericMemReadOnlyFile.h>
#include <VFS/Host.h>
#include <VFS/FileWindow.h>

#include <algorithm>
#include <iostream>
#include <numeric>
#include <thread>
#include <vector>

#define PREFIX "NCViewerTextModeView "

using namespace nc::viewer;
using Catch::Approx;

namespace {

struct DummyTheme : Theme {
    [[nodiscard]] NSFont *Font() const override;
    [[nodiscard]] NSColor *OverlayColor() const override;
    [[nodiscard]] NSColor *TextColor() const override;
    [[nodiscard]] NSColor *TextSyntaxCommentColor() const override;
    [[nodiscard]] NSColor *TextSyntaxPreprocessorColor() const override;
    [[nodiscard]] NSColor *TextSyntaxKeywordColor() const override;
    [[nodiscard]] NSColor *TextSyntaxOperatorColor() const override;
    [[nodiscard]] NSColor *TextSyntaxIdentifierColor() const override;
    [[nodiscard]] NSColor *TextSyntaxNumberColor() const override;
    [[nodiscard]] NSColor *TextSyntaxStringColor() const override;
    [[nodiscard]] NSColor *ViewerSelectionColor() const override;
    [[nodiscard]] NSColor *ViewerBackgroundColor() const override;
    void ObserveChanges(std::function<void()> /*_callback*/) override;
};

struct DummySettingsStorage : hl::SettingsStorage {
    std::optional<std::string> Language(std::string_view /*_filename*/) override { return {}; }
    std::vector<std::string> List() override { return {}; }
    std::shared_ptr<const std::string> Settings(std::string_view /*_lang*/) override
    {
        const auto settings = R"({
            "lexer": "cpp",
            "wordlists": ["alignas alignof and and_eq asm auto bitand bitor bool break case catch char char8_t char16_t char32_t class compl concept const consteval constexpr constinit const_cast continue co_await co_return co_yield decltype default delete do double dynamic_cast else enum explicit export extern false float for friend goto if inline int long mutable namespace new noexcept not not_eq nullptr operator or or_eq private protected public register reinterpret_cast requires return short signed sizeof static static_assert static_cast struct switch template this thread_local throw true try typedef typeid typename union unsigned using virtual void volatile wchar_t while xor xor_eq"],
            "mapping": {
                "SCE_C_DEFAULT": "default",
                "SCE_C_COMMENT": "comment",
                "SCE_C_COMMENTLINE": "comment",
                "SCE_C_COMMENTDOC": "comment",
                "SCE_C_NUMBER": "number",
                "SCE_C_WORD": "keyword",
                "SCE_C_STRING": "string",
                "SCE_C_CHARACTER": "string",
                "SCE_C_UUID": "string",
                "SCE_C_PREPROCESSOR": "preprocessor",
                "SCE_C_OPERATOR": "operator",
                "SCE_C_IDENTIFIER": "identifier",
                "SCE_C_STRINGEOL": "string"
            }
        })";
        [[clang::no_destroy]] static const auto ptr = std::make_shared<std::string>(settings);
        return ptr;
    }
};

struct Context {
    Context(std::string_view _string);
    void Reload(std::string_view _new_string);

    std::shared_ptr<nc::vfs::GenericMemReadOnlyFile> file;
    std::shared_ptr<nc::vfs::FileWindow> window;
    std::shared_ptr<DataBackend> backend;
    DummySettingsStorage hl_settings;

private:
    void Open(std::string_view _string);
};

} // namespace

@interface NCViewerTextModeViewMockDelegate : NSObject <NCViewerTextModeViewDelegate>
@property(nonatomic, readwrite) std::function<std::expected<void, nc::Error>(NCViewerTextModeView *, int64_t _position)>
    syncBackendWindowMovement;
@property(nonatomic, readonly) int64_t lastReportedBytePos;
@end

@interface NCViewerTextModeViewAsyncMockDelegate : NCViewerTextModeViewMockDelegate
@property(nonatomic, readwrite)
    std::function<void(NCViewerTextModeView *, int64_t _position, void (^)(std::expected<void, nc::Error>))>
        asyncBackendWindowMovement;
@end

static const auto g_MenloRegular13 = [NSFont fontWithName:@"Menlo-Regular" size:13.];
static const auto g_500x100 = NSMakeRect(0., 0., 500., 100.);
[[clang::no_destroy]] static DummyTheme g_DummyTheme;

TEST_CASE(PREFIX "Basic geomtery initialization")
{
    const std::string data = "Hello, world!";
    Context ctx{data}; // NOLINT
    const auto view = [[NCViewerTextModeView alloc] initWithFrame:g_500x100
                                                          backend:ctx.backend
                                                            theme:g_DummyTheme
                                             highlightingSettings:ctx.hl_settings
                                               enableHighlighting:false];
    // let's pretend that I happen to know the internal insets and sizes.
    CHECK(view.contentsSize.width == Approx(486.)); // 500-4-10 (floating overlay scrollbar reserves 0pt)
    CHECK(view.contentsSize.height == Approx(100.));
    CHECK(view.numberOfLinesFittingInView == 6); // floor(100 / 15);
    auto &frame = view.textFrame;
    CHECK(frame.LinesNumber() == 1);
    CHECK(frame.Bounds().height == Approx(15.));
    CHECK(frame.Bounds().width == Approx(101).margin(1.));
    CHECK(frame.WrappingWidth() == view.contentsSize.width);
}

TEST_CASE(PREFIX "isAtTheBeginning/isAtTheEnd")
{
    SECTION("Full file window coverage")
    {
        SECTION("short")
        {
            const std::string data = "text1\n"
                                     "text2\n"
                                     "text3\n"
                                     "text4\n"
                                     "text5\n"
                                     "text6";
            Context ctx{data}; // NOLINT
            const auto view = [[NCViewerTextModeView alloc] initWithFrame:g_500x100
                                                                  backend:ctx.backend
                                                                    theme:g_DummyTheme
                                                     highlightingSettings:ctx.hl_settings
                                                       enableHighlighting:false];
            CHECK(view.isAtTheBeginning == true);
            CHECK(view.isAtTheEnd == true);
        }
        SECTION("long")
        {
            const std::string data = "text1\n"
                                     "text2\n"
                                     "text3\n"
                                     "text4\n"
                                     "text5\n"
                                     "text6\n"
                                     "text7\n";
            Context ctx{data}; // NOLINT
            const auto view = [[NCViewerTextModeView alloc] initWithFrame:g_500x100
                                                                  backend:ctx.backend
                                                                    theme:g_DummyTheme
                                                     highlightingSettings:ctx.hl_settings
                                                       enableHighlighting:false];
            CHECK(view.isAtTheBeginning == true);
            CHECK(view.isAtTheEnd == false);

            [view scrollToGlobalBytesOffset:data.size()];
            CHECK(view.isAtTheBeginning == false);
            CHECK(view.isAtTheEnd == true);
        }
    }
    SECTION("Partial file window coverage")
    {
        std::string lorem; // 64 * 2048 = 131072b long
        for( size_t i = 0; i != 2048; ++i )
            lorem += "Lorem ipsum dolor sit amet, consectetur adipiscing elit, sed do\n";
        Context ctx{lorem};
        REQUIRE(ctx.window->WindowSize() == 32768);
        const auto delegate = [[NCViewerTextModeViewMockDelegate alloc] init];
        delegate.syncBackendWindowMovement = [&](NCViewerTextModeView *, int64_t _position) {
            return ctx.backend->MoveWindowSync(_position);
        };

        const auto view = [[NCViewerTextModeView alloc] initWithFrame:g_500x100
                                                              backend:ctx.backend
                                                                theme:g_DummyTheme
                                                 highlightingSettings:ctx.hl_settings
                                                   enableHighlighting:false];
        view.delegate = delegate;
        CHECK(view.isAtTheBeginning == true);
        CHECK(view.isAtTheEnd == false);

        [view scrollToGlobalBytesOffset:lorem.size() / 2];

        CHECK(view.isAtTheBeginning == false);
        CHECK(view.isAtTheEnd == false);

        [view scrollToGlobalBytesOffset:lorem.size()];

        CHECK(view.isAtTheBeginning == false);
        CHECK(view.isAtTheEnd == true);
    }
}

TEST_CASE(PREFIX "attachToNewBackend")
{
    const std::string data1 = "text1\n"
                              "text2\n"
                              "text3\n"
                              "text4\n"
                              "text5\n"
                              "text6\n"
                              "text7\n";
    Context ctx{data1};
    const auto view = [[NCViewerTextModeView alloc] initWithFrame:g_500x100
                                                          backend:ctx.backend
                                                            theme:g_DummyTheme
                                             highlightingSettings:ctx.hl_settings
                                               enableHighlighting:false];
    [view scrollToGlobalBytesOffset:data1.size()];
    CHECK(view.textFrame.LinesNumber() == 7);
    CHECK(view.isAtTheBeginning == false);
    CHECK(view.isAtTheEnd == true);

    SECTION("Smaller")
    {
        const std::string data2 = "text1\n"
                                  "text2\n"
                                  "text3\n";
        ctx.Reload(data2);
        [view attachToNewBackend:ctx.backend];
        [view scrollToGlobalBytesOffset:0];
        CHECK(view.textFrame.LinesNumber() == 3);
        CHECK(view.isAtTheBeginning == true);
        CHECK(view.isAtTheEnd == true);
    }
    SECTION("Empty")
    {
        const std::string data2;
        ctx.Reload(data2);
        [view attachToNewBackend:ctx.backend];
        [view scrollToGlobalBytesOffset:0]; // TODO: a view shouldn't need this!
        CHECK(view.textFrame.LinesNumber() == 0);
        CHECK(view.isAtTheBeginning == true);
        CHECK(view.isAtTheEnd == true);
    }
}

NSFont *DummyTheme::Font() const
{
    return g_MenloRegular13;
}

NSColor *DummyTheme::OverlayColor() const
{
    return NSColor.blackColor;
}

NSColor *DummyTheme::TextColor() const
{
    return NSColor.blackColor;
}

NSColor *DummyTheme::TextSyntaxCommentColor() const
{
    return NSColor.blackColor;
}

NSColor *DummyTheme::TextSyntaxPreprocessorColor() const
{
    return NSColor.blackColor;
}

NSColor *DummyTheme::TextSyntaxKeywordColor() const
{
    return NSColor.blackColor;
}

NSColor *DummyTheme::TextSyntaxOperatorColor() const
{
    return NSColor.blackColor;
}

NSColor *DummyTheme::TextSyntaxIdentifierColor() const
{
    return NSColor.blackColor;
}

NSColor *DummyTheme::TextSyntaxNumberColor() const
{
    return NSColor.blackColor;
}

NSColor *DummyTheme::TextSyntaxStringColor() const
{
    return NSColor.blackColor;
}

NSColor *DummyTheme::ViewerSelectionColor() const
{
    return NSColor.blackColor;
}

NSColor *DummyTheme::ViewerBackgroundColor() const
{
    return NSColor.blackColor;
}

void DummyTheme::ObserveChanges(std::function<void()> /*_callback*/)
{
}

Context::Context(std::string_view _string)
{
    Open(_string);
}

void Context::Open(std::string_view _string)
{
    file = std::make_shared<nc::vfs::GenericMemReadOnlyFile>("/foo.txt", nc::vfs::Host::DummyHost(), _string);
    REQUIRE(file->Open(nc::vfs::Flags::OF_Read));
    window = std::make_shared<nc::vfs::FileWindow>(file);
    backend = std::make_shared<DataBackend>(window, nc::utility::Encoding::ENCODING_UTF8);
}

void Context::Reload(std::string_view _new_string)
{
    Open(_new_string);
}

@implementation NCViewerTextModeViewMockDelegate {
    int64_t m_LastReportedBytePos;
}

@synthesize syncBackendWindowMovement;
@synthesize lastReportedBytePos = m_LastReportedBytePos;

- (std::expected<void, nc::Error>)textModeView:(NCViewerTextModeView *)_view
           requestsSyncBackendWindowMovementAt:(int64_t)_position
{
    assert(self.syncBackendWindowMovement);
    return self.syncBackendWindowMovement(_view, _position);
}

- (void)textModeView:(NCViewerTextModeView *)_view
    didScrollAtGlobalBytePosition:(int64_t)_position
             withScrollerPosition:(double)_scroller_position
{
    m_LastReportedBytePos = _position;
}

- (void)textModeView:(NCViewerTextModeView *)_view setSelection:(CFRange)_selection
{
}

- (bool)textModeViewProvideLineWrapping:(NCViewerTextModeView *)_view
{
    return false;
}

- (CFRange)textModeViewProvideSelection:(NCViewerTextModeView *)_view
{
    return {};
}

@end

@implementation NCViewerTextModeViewAsyncMockDelegate

@synthesize asyncBackendWindowMovement;

- (void)textModeView:(NCViewerTextModeView *)_view
    requestsAsyncBackendWindowMovementAt:(int64_t)_position
                              completion:(void (^)(std::expected<void, nc::Error>))_completion
{
    if( self.asyncBackendWindowMovement )
        self.asyncBackendWindowMovement(_view, _position, _completion);
}

@end

TEST_CASE(PREFIX "Instant scroll cancels in-flight async window move and ignores stale completion")
{
    std::string lorem; // 64 * 2048 = 131072 bytes
    for( size_t i = 0; i != 2048; ++i )
        lorem += "Lorem ipsum dolor sit amet, consectetur adipiscing elit, sed do\n";
    Context ctx{lorem};
    REQUIRE(ctx.window->WindowSize() == 32768);

    std::vector<int64_t> requested_positions;
    std::vector<void (^)(std::expected<void, nc::Error>)> completions;
    const auto delegate = [[NCViewerTextModeViewAsyncMockDelegate alloc] init];
    delegate.syncBackendWindowMovement = [&](NCViewerTextModeView *, int64_t _position) {
        return ctx.backend->MoveWindowSync(_position);
    };
    delegate.asyncBackendWindowMovement =
        [&](NCViewerTextModeView *, int64_t _position, void (^_completion)(std::expected<void, nc::Error>)) {
            requested_positions.push_back(_position);
            completions.push_back([_completion copy]);
        };

    const auto view = [[NCViewerTextModeView alloc] initWithFrame:g_500x100
                                                          backend:ctx.backend
                                                            theme:g_DummyTheme
                                             highlightingSettings:ctx.hl_settings
                                               enableHighlighting:false];
    view.delegate = delegate;

    // Trigger async window move into middle of file without completing it.
    [view scrollToGlobalBytesOffset:lorem.size() / 2];
    REQUIRE(requested_positions.size() == 1);
    REQUIRE(completions.size() == 1);
    CHECK(requested_positions[0] > 0);

    // Instant scroll back to offset 0 must cancel the in-flight async request at FilePos() (0).
    [view scrollToGlobalBytesOffset:0];
    REQUIRE(requested_positions.size() == 2);
    CHECK(requested_positions[1] == 0);
    CHECK(completions[1] == nil);

    // Firing the stale first completion (even if backend moved) must be ignored.
    completions[0]({});
    CHECK(view.isAtTheBeginning == true);
    CHECK(ctx.backend->FilePos() == 0);
}

TEST_CASE(PREFIX "Proactive 25%-edge async prefetch preserves live scroll progress and cancels on reversal")
{
    std::string lorem; // 64 * 2048 = 131072 bytes (4 windows of 32 KiB)
    for( size_t i = 0; i != 2048; ++i )
        lorem += "Lorem ipsum dolor sit amet, consectetur adipiscing elit, sed do\n";
    Context ctx{lorem};
    REQUIRE(ctx.window->WindowSize() == 32768);

    std::vector<int64_t> requested_positions;
    std::vector<void (^)(std::expected<void, nc::Error>)> completions;
    const auto delegate = [[NCViewerTextModeViewAsyncMockDelegate alloc] init];
    delegate.syncBackendWindowMovement = [&](NCViewerTextModeView *, int64_t _position) {
        return ctx.backend->MoveWindowSync(_position);
    };
    delegate.asyncBackendWindowMovement =
        [&](NCViewerTextModeView *, int64_t _position, void (^_completion)(std::expected<void, nc::Error>)) {
            requested_positions.push_back(_position);
            completions.push_back([_completion copy]);
        };

    const auto view = [[NCViewerTextModeView alloc] initWithFrame:g_500x100
                                                          backend:ctx.backend
                                                            theme:g_DummyTheme
                                             highlightingSettings:ctx.hl_settings
                                               enableHighlighting:false];
    view.delegate = delegate;

    // Jump to ~80% of the first 32 KiB window (still inside window 0 -> sync, no async move yet).
    REQUIRE([view scrollToGlobalBytesOffset:26000]);
    CHECK(requested_positions.empty());

    // Moving down inside the lower 25% prefetch band starts proactive async prefetch before reaching boundary.
    [view moveDown:nil];
    REQUIRE(requested_positions.size() == 1);
    CHECK(requested_positions[0] > 0);
    REQUIRE(completions[0] != nil);

    // Continue scrolling smoothly while async move is in flight.
    [view moveDown:nil];
    [view moveDown:nil];
    const int64_t pos_before_completion = delegate.lastReportedBytePos;
    CHECK(pos_before_completion > 26000);

    // Complete the async move: backend advances and live scroll position is preserved (does not jump back).
    REQUIRE(ctx.backend->MoveWindowSync(requested_positions[0]).has_value());
    completions[0]({});
    CHECK(ctx.backend->FilePos() == static_cast<uint64_t>(requested_positions[0]));
    CHECK(delegate.lastReportedBytePos == pos_before_completion);

    // Trigger another downward prefetch near lower 25% of the new window, then reverse direction -> cancels prefetch.
    const size_t req_count_before = requested_positions.size();
    const int64_t near_bottom = static_cast<int64_t>(ctx.backend->FilePos() + (ctx.backend->RawSize() * 4 / 5));
    REQUIRE([view scrollToGlobalBytesOffset:near_bottom]);
    [view moveDown:nil];
    REQUIRE(requested_positions.size() == req_count_before + 1);
    REQUIRE(completions.back() != nil);

    [view moveUp:nil];
    CHECK(requested_positions.size() == req_count_before + 2);
    CHECK(completions.back() == nil);
}

TEST_CASE(PREFIX "Synchronous async-delegate completion applies initial delta and leaves no stray rows")
{
    std::string lorem; // 64 * 2048 = 131072 bytes (4 windows of 32 KiB)
    for( size_t i = 0; i != 2048; ++i )
        lorem += "Lorem ipsum dolor sit amet, consectetur adipiscing elit, sed do\n";
    Context ctx{lorem};
    REQUIRE(ctx.window->WindowSize() == 32768);

    const auto delegate = [[NCViewerTextModeViewAsyncMockDelegate alloc] init];
    delegate.syncBackendWindowMovement = [&](NCViewerTextModeView *, int64_t _position) {
        return ctx.backend->MoveWindowSync(_position);
    };
    // Simulate non-Random VFS delegate that completes window movement synchronously inside the callback.
    delegate.asyncBackendWindowMovement =
        [&](NCViewerTextModeView *, int64_t _position, void (^_completion)(std::expected<void, nc::Error>)) {
            if( _completion == nil )
                return;
            const auto rc = ctx.backend->MoveWindowSync(_position);
            _completion(rc);
        };

    const auto view = [[NCViewerTextModeView alloc] initWithFrame:g_500x100
                                                          backend:ctx.backend
                                                            theme:g_DummyTheme
                                             highlightingSettings:ctx.hl_settings
                                               enableHighlighting:false];
    view.delegate = delegate;
    [view lineWrappingHasChanged]; // Sync unwrapped mode (delegate returns false) so 1 visual line == 64 bytes.

    const int lines_per_page = view.numberOfLinesFittingInView;
    REQUIRE(lines_per_page == 6);
    constexpr int64_t line_bytes = 64;

    // Helper: place view at exact bottom or top boundary of the current window without triggering prefetch during
    // setup.
    const auto position_at_bottom_boundary = [&] {
        const uint64_t cur_pos = ctx.backend->FilePos();
        const int64_t one_before_bottom =
            static_cast<int64_t>(cur_pos + ctx.backend->RawSize()) - ((lines_per_page + 1) * line_bytes);
        view.delegate = nil;
        REQUIRE([view scrollToGlobalBytesOffset:one_before_bottom]);
        [view moveDown:nil]; // Lands on exact last screen of current window (m_VerticalLineOffset + 6 == LinesNumber).
        REQUIRE(ctx.backend->FilePos() == cur_pos);
        view.delegate = delegate;
        [view lineWrappingHasChanged];
    };

    position_at_bottom_boundary();
    REQUIRE(ctx.backend->FilePos() == 0);
    const int64_t pos_at_boundary = delegate.lastReportedBytePos;
    REQUIRE(pos_at_boundary == static_cast<int64_t>(ctx.backend->RawSize()) - (lines_per_page * line_bytes));

    // Single moveDown: across boundary must move the window AND advance by exactly 1 line immediately.
    [view moveDown:nil];
    CHECK(ctx.backend->FilePos() > 0);
    CHECK(delegate.lastReportedBytePos == pos_at_boundary + line_bytes);

    // Next moveDown: must advance by exactly 1 more line (no stray pending delta left behind).
    [view moveDown:nil];
    CHECK(delegate.lastReportedBytePos == pos_at_boundary + (2 * line_bytes));

    // Position at exact bottom of the current window and issue pageDown: -> must advance all 6 lines cleanly.
    const uint64_t cur_wnd_pos = ctx.backend->FilePos();
    position_at_bottom_boundary();
    REQUIRE(ctx.backend->FilePos() == cur_wnd_pos);
    const int64_t pos_before_pgdn = delegate.lastReportedBytePos;

    [view pageDown:nil];
    CHECK(ctx.backend->FilePos() > cur_wnd_pos);
    CHECK(delegate.lastReportedBytePos == pos_before_pgdn + (lines_per_page * line_bytes));

    // Now jump to line 0 of the current non-zero window and test synchronous moveUp: + pageUp: across top boundary.
    const uint64_t wnd_pos_up = ctx.backend->FilePos();
    REQUIRE(wnd_pos_up > 0);
    REQUIRE([view scrollToGlobalBytesOffset:static_cast<int64_t>(wnd_pos_up)]);
    REQUIRE(ctx.backend->FilePos() == wnd_pos_up);
    const int64_t pos_at_top_boundary = delegate.lastReportedBytePos;

    [view moveUp:nil];
    CHECK(ctx.backend->FilePos() < wnd_pos_up);
    CHECK(delegate.lastReportedBytePos == pos_at_top_boundary - line_bytes);

    const uint64_t wnd_pos_pgup = ctx.backend->FilePos();
    REQUIRE(wnd_pos_pgup > 0);
    REQUIRE([view scrollToGlobalBytesOffset:static_cast<int64_t>(wnd_pos_pgup)]);
    const int64_t pos_before_pgup = delegate.lastReportedBytePos;

    [view pageUp:nil];
    CHECK(ctx.backend->FilePos() < wnd_pos_pgup);
    CHECK(delegate.lastReportedBytePos == pos_before_pgup - (lines_per_page * line_bytes));
}

TEST_CASE(PREFIX "backendContentHasChanged cancels in-flight async window move and clears pending scroll delta")
{
    std::string lorem; // 64 * 2048 = 131072 bytes
    for( size_t i = 0; i != 2048; ++i )
        lorem += "Lorem ipsum dolor sit amet, consectetur adipiscing elit, sed do\n";
    Context ctx{lorem};
    REQUIRE(ctx.window->WindowSize() == 32768);

    std::vector<int64_t> requested_positions;
    std::vector<void (^)(std::expected<void, nc::Error>)> completions;
    const auto delegate = [[NCViewerTextModeViewAsyncMockDelegate alloc] init];
    delegate.syncBackendWindowMovement = [&](NCViewerTextModeView *, int64_t _position) {
        return ctx.backend->MoveWindowSync(_position);
    };
    delegate.asyncBackendWindowMovement =
        [&](NCViewerTextModeView *, int64_t _position, void (^_completion)(std::expected<void, nc::Error>)) {
            requested_positions.push_back(_position);
            completions.push_back([_completion copy]);
        };

    const auto view = [[NCViewerTextModeView alloc] initWithFrame:g_500x100
                                                          backend:ctx.backend
                                                            theme:g_DummyTheme
                                             highlightingSettings:ctx.hl_settings
                                               enableHighlighting:false];
    view.delegate = delegate;
    [view lineWrappingHasChanged]; // Unwrapped mode so 1 visual line == 64 bytes.

    // Position at exact bottom boundary of window 0 without triggering prefetch, then attach delegate and pageDown.
    const int64_t one_before_bottom = static_cast<int64_t>(ctx.backend->RawSize()) -
                                      ((static_cast<int64_t>(view.numberOfLinesFittingInView) + 1) * 64);
    view.delegate = nil;
    REQUIRE([view scrollToGlobalBytesOffset:one_before_bottom]);
    [view moveDown:nil];
    REQUIRE(ctx.backend->FilePos() == 0);
    view.delegate = delegate;
    [view lineWrappingHasChanged];
    const int64_t pos_before = delegate.lastReportedBytePos;
    REQUIRE(pos_before == static_cast<int64_t>(ctx.backend->RawSize()) -
                              (static_cast<int64_t>(view.numberOfLinesFittingInView) * 64));

    [view pageDown:nil];
    REQUIRE(requested_positions.size() == 1);
    REQUIRE(completions[0] != nil);

    // Reloading backend content (e.g. encoding change) MUST cancel the in-flight async move and clear pending delta.
    [view backendContentHasChanged];
    REQUIRE(requested_positions.size() == 2);
    CHECK(requested_positions[1] == 0);
    CHECK(completions[1] == nil);

    // Firing the stale completion afterward must be ignored completely.
    completions[0]({});
    CHECK(delegate.lastReportedBytePos == pos_before);

    // Starting a brand-new moveDown: must work cleanly (not stuck in-flight) and only accumulate +1 row, not stale
    // pageDown rows.
    [view moveDown:nil];
    REQUIRE(requested_positions.size() == 3);
    REQUIRE(completions[2] != nil);
    REQUIRE(ctx.backend->MoveWindowSync(requested_positions[2]).has_value());
    completions[2]({});
    CHECK(delegate.lastReportedBytePos == pos_before + 64);
}

namespace {

class StubActionsShortcutsManager final : public nc::utility::ActionsShortcutsManager
{
public:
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
        return std::nullopt;
    }

    std::optional<std::string_view> ActionFromTag(int _tag) const noexcept override
    {
        switch( _tag ) {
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

    std::optional<ActionTags> ActionTagsFromShortcut(Shortcut _sc,
                                                     std::string_view /*_in_domain*/) const noexcept override
    {
        ActionTags matched;
        for( const int tag : {101000, 101001, 101002, 101004, 101005, 101006} ) {
            const auto shortcuts = ShortcutsFromTag(tag);
            if( shortcuts && std::ranges::find(*shortcuts, _sc) != shortcuts->end() )
                matched.push_back(tag);
        }
        if( matched.empty() )
            return std::nullopt;
        return matched;
    }

    std::optional<int> FirstOfActionTagsFromShortcut(std::span<const int> _of_tags,
                                                     Shortcut _sc,
                                                     std::string_view /*_in_domain*/) const noexcept override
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
    bool SetShortcutOverride(std::string_view /*_action*/, Shortcut /*_sc*/) override { return false; }
    bool SetShortcutsOverride(std::string_view /*_action*/, std::span<const Shortcut> /*_shortcuts*/) override
    {
        return false;
    }

    ObservationTicket ObserveChanges(std::function<void()> /*_callback*/) const override { return {}; }
};

std::shared_ptr<nc::vfs::FileWindow> MakeMemFileWindow(std::string_view _bytes, const char *_path = "/sample.txt")
{
    auto file = std::make_shared<nc::vfs::GenericMemReadOnlyFile>(_path, nc::vfs::Host::DummyHost(), _bytes);
    REQUIRE(file->Open(nc::vfs::Flags::OF_Read));
    return std::make_shared<nc::vfs::FileWindow>(file);
}

NSEvent *MakeCmdKeyEvent(NSString *_chars, unsigned short _key_code)
{
    return [NSEvent keyEventWithType:NSEventTypeKeyDown
                            location:NSZeroPoint
                       modifierFlags:NSEventModifierFlagCommand
                           timestamp:0
                        windowNumber:0
                             context:nil
                          characters:_chars
         charactersIgnoringModifiers:_chars
                           isARepeat:NO
                             keyCode:_key_code];
}

struct ViewerTestEnv {
    TempTestDir tmp;
    nc::utility::TemporaryFileStorageImpl temp_storage;
    nc::config::ConfigImpl config;
    History history;
    DummySettingsStorage hl_settings;
    StubActionsShortcutsManager shortcuts;

    explicit ViewerTestEnv(std::string_view _json_config = "{}")
        : temp_storage(tmp.directory.native(), "vut_"),
          config(_json_config, std::make_shared<nc::config::NonPersistentOverwritesStorage>("")),
          history(config, config, "")
    {
    }

    NCViewerView *MakeView()
    {
        return [[NCViewerView alloc] initWithFrame:NSMakeRect(0, 0, 500, 300)
                                       tempStorage:temp_storage
                                            config:config
                                             theme:std::make_unique<DummyTheme>()
                              highlightingSettings:hl_settings];
    }

    NCViewerViewController *MakeController()
    {
        return [[NCViewerViewController alloc] initWithHistory:history config:config shortcuts:shortcuts];
    }
};

} // namespace

TEST_CASE("NCViewerView encoding fallback preserves non-UTF default and defaults invalid to UTF-8")
{
    // Windows-1251 bytes ("Привет") that are neither valid UTF-8 nor UTF-16.
    const std::string non_utf_bytes = {'\xCF', '\xF0', '\xE8', '\xE2', '\xE5', '\xF2'};
    const std::string utf8_bytes = "Hello, UTF-8 text!";

    SECTION("Invalid defaultEncoding falls back to UTF-8 when autoDetect is off")
    {
        ViewerTestEnv env{R"({"viewer":{"defaultEncoding":"NO_SUCH_ENCODING","autoDetectEncoding":false}})"};
        NCViewerView *const view = env.MakeView();
        [view setFile:MakeMemFileWindow(utf8_bytes) encodingHint:nc::utility::Encoding::ENCODING_INVALID];
        CHECK(view.encoding == nc::utility::Encoding::ENCODING_UTF8);
    }

    SECTION("Auto-detect preserves configured non-UTF defaultEncoding for non-UTF-8 bytes")
    {
        ViewerTestEnv env{R"({"viewer":{"defaultEncoding":"ENCODING_WIN1251","autoDetectEncoding":true}})"};
        NCViewerView *const view = env.MakeView();
        [view setFile:MakeMemFileWindow(non_utf_bytes) encodingHint:nc::utility::Encoding::ENCODING_INVALID];
        CHECK(view.encoding == nc::utility::Encoding::ENCODING_WIN1251);
    }

    SECTION("Auto-detect still detects UTF-8 when configured defaultEncoding is non-UTF")
    {
        ViewerTestEnv env{R"({"viewer":{"defaultEncoding":"ENCODING_WIN1251","autoDetectEncoding":true}})"};
        NCViewerView *const view = env.MakeView();
        [view setFile:MakeMemFileWindow(utf8_bytes) encodingHint:nc::utility::Encoding::ENCODING_INVALID];
        CHECK(view.encoding == nc::utility::Encoding::ENCODING_UTF8);
    }

    SECTION("Auto-detect falls back to Mac Roman when configured defaultEncoding is UTF-8")
    {
        ViewerTestEnv env{R"({"viewer":{"defaultEncoding":"ENCODING_UTF8","autoDetectEncoding":true}})"};
        NCViewerView *const view = env.MakeView();
        [view setFile:MakeMemFileWindow(non_utf_bytes) encodingHint:nc::utility::Encoding::ENCODING_INVALID];
        CHECK(view.encoding == nc::utility::Encoding::ENCODING_MACOS_ROMAN_WESTERN);
    }

    SECTION("Auto-detect falls back to Mac Roman when configured defaultEncoding is invalid")
    {
        ViewerTestEnv env{R"({"viewer":{"defaultEncoding":"BAD_VALUE","autoDetectEncoding":true}})"};
        NCViewerView *const view = env.MakeView();
        [view setFile:MakeMemFileWindow(non_utf_bytes) encodingHint:nc::utility::Encoding::ENCODING_INVALID];
        CHECK(view.encoding == nc::utility::Encoding::ENCODING_MACOS_ROMAN_WESTERN);
    }

    SECTION("Auto-detect falls back to Mac Roman when configured defaultEncoding is UTF-16LE")
    {
        ViewerTestEnv env{R"({"viewer":{"defaultEncoding":"ENCODING_UTF16LE","autoDetectEncoding":true}})"};
        NCViewerView *const view = env.MakeView();
        [view setFile:MakeMemFileWindow(non_utf_bytes) encodingHint:nc::utility::Encoding::ENCODING_INVALID];
        CHECK(view.encoding == nc::utility::Encoding::ENCODING_MACOS_ROMAN_WESTERN);
    }
}

TEST_CASE("NCViewerViewController disables Find in Preview mode, hides search bar, and consumes Cmd+L")
{
    ViewerTestEnv env;
    NCViewerView *const view = env.MakeView();
    NCViewerViewController *const ctrl = env.MakeController();
    ctrl.view = view;
    [view setKnownFile:MakeMemFileWindow("hello world")
              encoding:nc::utility::Encoding::ENCODING_UTF8
                  mode:ViewMode::Text
              language:std::nullopt];

    NSMenuItem *const find_item = [[NSMenuItem alloc] initWithTitle:@"Find"
                                                             action:@selector(onMainMenuPerformFindAction:)
                                                      keyEquivalent:@""];
    NSMenuItem *const next_item = [[NSMenuItem alloc] initWithTitle:@"Find Next"
                                                             action:@selector(onMainMenuPerformFindNextAction:)
                                                      keyEquivalent:@""];
    NSMenuItem *const prev_item = [[NSMenuItem alloc] initWithTitle:@"Find Previous"
                                                             action:@selector(onMainMenuPerformFindPreviousAction:)
                                                      keyEquivalent:@""];

    CHECK([ctrl validateMenuItem:find_item]);
    CHECK([ctrl validateMenuItem:next_item]);
    CHECK([ctrl validateMenuItem:prev_item]);

    [ctrl onMainMenuPerformFindAction:nil];
    CHECK(!view.searchView.hidden);

    // Switching into Preview mode via Cmd+3 hides the search bar automatically.
    CHECK([ctrl performKeyEquivalent:MakeCmdKeyEvent(@"3", 20)]);
    CHECK(view.mode == ViewMode::Preview);
    CHECK(view.searchView.hidden);

    // Find menu items are disabled and no-op in Preview mode.
    CHECK(![ctrl validateMenuItem:find_item]);
    CHECK(![ctrl validateMenuItem:next_item]);
    CHECK(![ctrl validateMenuItem:prev_item]);
    [ctrl onMainMenuPerformFindAction:nil];
    [ctrl onMainMenuPerformFindNextAction:nil];
    [ctrl onMainMenuPerformFindPreviousAction:nil];
    CHECK(view.searchView.hidden);

    // Cmd+L (viewer.show_goto) is consumed in Preview and Archive modes instead of leaking to MainMenu.
    CHECK([ctrl performKeyEquivalent:MakeCmdKeyEvent(@"l", 37)]);
    CHECK([ctrl performKeyEquivalent:MakeCmdKeyEvent(@"4", 21)]);
    CHECK(view.mode == ViewMode::Archive);
    CHECK([ctrl validateMenuItem:find_item]);
    CHECK([ctrl performKeyEquivalent:MakeCmdKeyEvent(@"l", 37)]);

    // Direct setMode:Preview also hides search bar.
    [ctrl onMainMenuPerformFindAction:nil];
    CHECK(!view.searchView.hidden);
    view.mode = ViewMode::Preview;
    CHECK(view.searchView.hidden);
}

TEST_CASE("NCViewerView and NCViewerViewController safely ignore mode switches when no file is attached")
{
    ViewerTestEnv env;
    NCViewerView *const view = env.MakeView();
    NCViewerViewController *const ctrl = env.MakeController();
    ctrl.view = view;

    // Direct setMode: on an unopened view must not instantiate backend views or crash.
    for( const ViewMode m : {ViewMode::Text, ViewMode::Hex, ViewMode::Preview, ViewMode::Archive, ViewMode::Table} ) {
        view.mode = m;
        CHECK(view.keyboardResponder == nil);
        CHECK(view.footer.mode == view.mode);
    }

    // Footer popup selection (KVO -> selectViewerMode:) and mode-switch callback while closed must resync safely.
    view.footer.mode = ViewMode::Hex;
    CHECK(view.keyboardResponder == nil);
    CHECK(view.footer.mode == view.mode);
    REQUIRE(view.onRequestModeSwitch != nil);
    view.onRequestModeSwitch(ViewMode::Hex);
    CHECK(view.keyboardResponder == nil);
    CHECK(view.footer.mode == view.mode);

    // Same invariant holds after opening a file and clearing the controller.
    [view setKnownFile:MakeMemFileWindow("hello world")
              encoding:nc::utility::Encoding::ENCODING_UTF8
                  mode:ViewMode::Hex
              language:std::nullopt];
    REQUIRE(view.keyboardResponder != nil);
    [ctrl clear];
    CHECK(view.keyboardResponder == nil);

    view.mode = ViewMode::Hex;
    CHECK(view.keyboardResponder == nil);
    CHECK(view.footer.mode == view.mode);

    view.footer.mode = ViewMode::Archive;
    CHECK(view.keyboardResponder == nil);
    CHECK(view.footer.mode == view.mode);
}

TEST_CASE("NCViewerPreviewModeView resets QLPreviewView when leaving hazardous extension")
{
    const auto pdf_path = std::filesystem::path{"/tmp/sample_a.pdf"};
    const auto pdf_path2 = std::filesystem::path{"/tmp/sample_b.pdf"};
    const auto txt_path1 = std::filesystem::path{"/tmp/sample_1.txt"};
    const auto txt_path2 = std::filesystem::path{"/tmp/sample_2.txt"};

    NCViewerPreviewModeView *const pv = [[NCViewerPreviewModeView alloc] initWithFrame:NSMakeRect(0, 0, 200, 200)
                                                                                  path:txt_path1
                                                                                 theme:g_DummyTheme
                                                               hazardousExtensionsList:"pdf"];
    NSView *const txt_ql1 = [pv valueForKey:@"m_Preview"];
    REQUIRE(txt_ql1 != nil);

    [pv attachToNewFilepath:txt_path2];
    CHECK([pv valueForKey:@"m_Preview"] == txt_ql1);

    [pv attachToNewFilepath:pdf_path];
    NSView *const pdf_ql1 = [pv valueForKey:@"m_Preview"];
    REQUIRE(pdf_ql1 != nil);
    CHECK(pdf_ql1 == txt_ql1);

    // Leaving pdf recreates QLPreviewView while still previewing the next pdf normally.
    [pv attachToNewFilepath:pdf_path2];
    NSView *const pdf_ql2 = [pv valueForKey:@"m_Preview"];
    REQUIRE(pdf_ql2 != nil);
    CHECK(pdf_ql2 != pdf_ql1);

    [pv attachToNewFilepath:txt_path1];
    NSView *const txt_ql2 = [pv valueForKey:@"m_Preview"];
    REQUIRE(txt_ql2 != nil);
    CHECK(txt_ql2 != pdf_ql2);
}

class SingleMemFileHost final : public nc::vfs::Host
{
public:
    explicit SingleMemFileHost(std::string _content) : Host("/mem/", nullptr, "mem"), m_Content(std::move(_content)) {}

    std::expected<std::shared_ptr<VFSFile>, nc::Error>
    CreateFile(std::string_view _path, const VFSCancelChecker & /*_cancel_checker*/ = {}) override
    {
        return std::make_shared<nc::vfs::GenericMemReadOnlyFile>(_path, SharedPtr(), m_Content);
    }

    std::expected<void, nc::Error>
    IterateDirectoryListing(std::string_view /*_path*/,
                            const std::function<bool(const VFSDirEnt &_dirent)> & /*_handler*/) override
    {
        return std::unexpected(nc::Error{nc::Error::POSIX, ENOTSUP});
    }

private:
    std::string m_Content;
};

TEST_CASE("InternalViewerWindow and NCViewerSheet dismiss search bar before closing on Esc")
{
    ViewerTestEnv env;
    const auto host = std::make_shared<SingleMemFileHost>("alpha beta gamma delta");
    NCViewerView *const view = env.MakeView();
    NCViewerViewController *const ctrl = env.MakeController();
    InternalViewerWindowController *const wc =
        [[InternalViewerWindowController alloc] initWithFilepath:"/sample.txt"
                                                              at:host
                                                   viewerFactory:[&](NSRect) { return view; }
                                                      controller:ctrl];
    bool opened_wc = false;
    std::thread([&] { opened_wc = [wc performBackgrounOpening]; }).join();
    REQUIRE(opened_wc);
    [wc showAsFloatingWindow];
    NSWindow *const win = wc.window;
    REQUIRE(win != nil);
    view.searchView.hidden = false;

    [win cancelOperation:nil];
    CHECK(view.searchView.hidden);
    CHECK(win.delegate != nil);

    // Second Esc closes the window cleanly.
    [win cancelOperation:nil];
    CHECK(win.delegate == nil);

    // Verify NCViewerSheet close button no longer binds Esc directly and dismisses search bar first.
    NCViewerView *const sheet_view = env.MakeView();
    NCViewerViewController *const sheet_ctrl = env.MakeController();
    NCViewerSheet *const sheet = [[NCViewerSheet alloc] initWithFilepath:"/sample.txt"
                                                                      at:host
                                                           viewerFactory:[&](NSRect) { return sheet_view; }
                                                        viewerController:sheet_ctrl];
    bool opened_sheet = false;
    std::thread([&] { opened_sheet = [sheet open]; }).join();
    REQUIRE(opened_sheet);
    NSWindow *const sheet_win = sheet.window;
    REQUIRE(sheet_win != nil);
    for( NSView *subview in sheet_win.contentView.subviews ) {
        if( [subview isKindOfClass:NSButton.class] )
            CHECK(![static_cast<NSButton *>(subview).keyEquivalent isEqualToString:@"\x1b"]);
    }
    sheet_view.searchView.hidden = false;
    [sheet_win cancelOperation:nil];
    CHECK(sheet_view.searchView.hidden);
}

TEST_CASE("nc::viewer::IsPathUnderMount matches mount boundaries accurately")
{
    CHECK(IsPathUnderMount("/Volumes/USB", "/Volumes/USB"));
    CHECK(IsPathUnderMount("/Volumes/USB/a/b", "/Volumes/USB"));
    CHECK(IsPathUnderMount("/Volumes/USB/a", "/Volumes/USB/"));
    CHECK(!IsPathUnderMount("/Volumes/USB2/a", "/Volumes/USB"));
    CHECK(IsPathUnderMount("/a", "/"));
    CHECK(!IsPathUnderMount("", "/Volumes/USB"));
    CHECK(!IsPathUnderMount("/a", ""));
}

namespace {

struct ColoredTextTheme : Theme {
    NSFont *current_font = [NSFont fontWithName:@"Menlo-Regular" size:13.];
    [[nodiscard]] NSFont *Font() const override { return current_font; }
    [[nodiscard]] NSColor *OverlayColor() const override { return NSColor.grayColor; }
    [[nodiscard]] NSColor *TextColor() const override { return NSColor.blackColor; }
    [[nodiscard]] NSColor *TextSyntaxCommentColor() const override
    {
        return [NSColor colorWithSRGBRed:0.45 green:0.45 blue:0.45 alpha:1.0];
    }
    [[nodiscard]] NSColor *TextSyntaxPreprocessorColor() const override
    {
        return [NSColor colorWithSRGBRed:0.75 green:0.35 blue:0.05 alpha:1.0];
    }
    [[nodiscard]] NSColor *TextSyntaxKeywordColor() const override
    {
        return [NSColor colorWithSRGBRed:0.05 green:0.20 blue:0.90 alpha:1.0];
    }
    [[nodiscard]] NSColor *TextSyntaxOperatorColor() const override { return NSColor.blackColor; }
    [[nodiscard]] NSColor *TextSyntaxIdentifierColor() const override { return NSColor.blackColor; }
    [[nodiscard]] NSColor *TextSyntaxNumberColor() const override
    {
        return [NSColor colorWithSRGBRed:0.85 green:0.10 blue:0.10 alpha:1.0];
    }
    [[nodiscard]] NSColor *TextSyntaxStringColor() const override
    {
        return [NSColor colorWithSRGBRed:0.05 green:0.65 blue:0.15 alpha:1.0];
    }
    [[nodiscard]] NSColor *ViewerSelectionColor() const override
    {
        return [NSColor colorWithSRGBRed:0.70 green:0.85 blue:1.00 alpha:1.0];
    }
    [[nodiscard]] NSColor *ViewerBackgroundColor() const override { return NSColor.whiteColor; }
    void ObserveChanges(std::function<void()> /*_callback*/) override {}
};

struct TreeSitterCppSettingsStorage : hl::SettingsStorage {
    std::optional<std::string> Language(std::string_view /*_filename*/) override { return "cpp"; }
    std::vector<std::string> List() override { return {"cpp"}; }
    std::shared_ptr<const std::string> Settings(std::string_view /*_lang*/) override
    {
        [[clang::no_destroy]] static const auto ptr = std::make_shared<std::string>(R"({"grammar": "cpp"})");
        return ptr;
    }
};

struct ColorCounts {
    size_t non_white = 0;
    size_t red_dominant = 0;
    size_t green_dominant = 0;
    size_t blue_dominant = 0;
};

ColorCounts ScanRectColors(NSBitmapImageRep *_rep, NSRect _rect, CGFloat _view_height)
{
    ColorCounts out;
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
            const double white_diff = (1.0 - px.redComponent) + (1.0 - px.greenComponent) + (1.0 - px.blueComponent);
            if( white_diff > 0.15 )
                ++out.non_white;
            if( px.redComponent > 0.55 && (px.redComponent - px.greenComponent) > 0.25 &&
                (px.redComponent - px.blueComponent) > 0.25 )
                ++out.red_dominant;
            if( px.greenComponent > 0.45 && (px.greenComponent - px.redComponent) > 0.20 &&
                (px.greenComponent - px.blueComponent) > 0.20 )
                ++out.green_dominant;
            if( px.blueComponent > 0.55 && (px.blueComponent - px.redComponent) > 0.25 )
                ++out.blue_dominant;
        }
    }
    return out;
}

} // namespace

TEST_CASE(PREFIX "MonospaceGlyphAtlas validation and zero-drift parity against CTLineGetOffsetForStringIndex")
{
    const std::array<NSFont *, 4> mono_fonts = {
        [NSFont fontWithName:@"Menlo-Regular" size:11.],
        [NSFont fontWithName:@"Menlo-Regular" size:13.],
        [NSFont fontWithName:@"Menlo-Regular" size:15.],
        [NSFont monospacedSystemFontOfSize:13. weight:NSFontWeightRegular],
    };

    for( NSFont *const &ns_font : mono_fonts ) {
        REQUIRE(ns_font != nil);
        const CTFontRef font = (__bridge CTFontRef)ns_font;
        const nc::utility::FontGeometryInfo fi{font};
        const auto atlas = MonospaceGlyphAtlas::Build(font, fi);
        REQUIRE(atlas.valid);
        CHECK(atlas.hex_fast_path);
        CHECK(atlas.mono_width == Approx(fi.PreciseMonospaceWidth()));

        // Verify all 95 printable ASCII characters + trailing '\n' match CTLineGetOffsetForStringIndex with 0 drift.
        std::u16string all_ascii;
        all_ascii.reserve(96);
        for( char16_t ch = 0x0020; ch <= 0x007E; ++ch )
            all_ascii.push_back(ch);
        all_ascii.push_back(u'\n');

        std::vector<int> offsets(all_ascii.size(), 0);
        std::iota(offsets.begin(), offsets.end(), 0);
        TextModeWorkingSet::Source ws_src;
        ws_src.unprocessed_characters = all_ascii.data();
        ws_src.mapping_to_byte_offsets = offsets.data();
        ws_src.characters_number = static_cast<int>(all_ascii.size());
        ws_src.bytes_offset = 0;
        ws_src.bytes_length = static_cast<int>(all_ascii.size());
        const auto ws = std::make_shared<TextModeWorkingSet>(ws_src);

        TextModeFrame::Source frame_src;
        frame_src.working_set = ws;
        frame_src.wrapping_width = 10000.;
        frame_src.tab_spaces = 4;
        frame_src.font = font;
        frame_src.font_info = fi;
        frame_src.foreground_colors.fill(CGColorGetConstantColor(kCGColorBlack));
        const TextModeFrame frame{frame_src};
        REQUIRE(frame.LinesNumber() == 1);
        const auto ctline = frame.MaterializeLine(0);
        for( int i = 0; i <= 95; ++i ) {
            const double ct_x = CTLineGetOffsetForStringIndex(ctline.get(), i, nullptr);
            CHECK(ct_x == Approx(static_cast<double>(i) * atlas.mono_width).margin(0.01));
        }
        // Trailing '\n' has zero advance.
        CHECK(CTLineGetOffsetForStringIndex(ctline.get(), 96, nullptr) == Approx(95.0 * atlas.mono_width).margin(0.01));

        // Verify tab stop parity at every column 0..32 (including exact multiples of tab_spaces = 4) and trailing '\r'.
        std::u16string tabbed;
        for( int prefix = 0; prefix <= 32; ++prefix ) {
            tabbed.append(static_cast<size_t>(prefix), u'a');
            tabbed.append(u"\tX\tY");
            tabbed.push_back((prefix % 2 == 0) ? u'\n' : u'\r');
        }
        std::vector<int> tab_offsets(tabbed.size(), 0);
        std::iota(tab_offsets.begin(), tab_offsets.end(), 0);
        TextModeWorkingSet::Source tab_ws_src;
        tab_ws_src.unprocessed_characters = tabbed.data();
        tab_ws_src.mapping_to_byte_offsets = tab_offsets.data();
        tab_ws_src.characters_number = static_cast<int>(tabbed.size());
        tab_ws_src.bytes_offset = 0;
        tab_ws_src.bytes_length = static_cast<int>(tabbed.size());
        const auto tab_ws = std::make_shared<TextModeWorkingSet>(tab_ws_src);

        TextModeFrame::Source tab_frame_src = frame_src;
        tab_frame_src.working_set = tab_ws;
        const TextModeFrame tab_frame{tab_frame_src};
        REQUIRE(tab_frame.LinesNumber() == 33);
        const char16_t *const chars = tab_ws->Characters();
        for( int line_no = 0; line_no < tab_frame.LinesNumber(); ++line_no ) {
            const auto &line = tab_frame.Line(line_no);
            const auto line_ct = tab_frame.MaterializeLine(line_no);
            const int start = line.UniCharsStart();
            const int len = line.UniCharsLen();
            const int draw_len =
                (len > 0 && (chars[start + len - 1] == u'\n' || chars[start + len - 1] == u'\r')) ? (len - 1) : len;
            int col = 0;
            for( int i = 0; i <= draw_len; ++i ) {
                const double ct_x = CTLineGetOffsetForStringIndex(line_ct.get(), i, nullptr);
                const double fast_x = static_cast<double>(col) * atlas.mono_width;
                CHECK(ct_x == Approx(fast_x).margin(0.01));
                if( i < draw_len ) {
                    if( chars[start + i] == u'\t' )
                        col += 4 - (col % 4);
                    else
                        ++col;
                }
            }
            // Trailing '\n' or '\r' offset matches draw_len offset.
            CHECK(CTLineGetOffsetForStringIndex(line_ct.get(), len, nullptr) ==
                  Approx(static_cast<double>(col) * atlas.mono_width).margin(0.01));
        }
    }

    // Proportional font must be rejected.
    NSFont *const helvetica = [NSFont fontWithName:@"Helvetica" size:13.];
    REQUIRE(helvetica != nil);
    const auto prop_atlas = MonospaceGlyphAtlas::Build((__bridge CTFontRef)helvetica,
                                                       nc::utility::FontGeometryInfo{(__bridge CTFontRef)helvetica});
    CHECK_FALSE(prop_atlas.valid);

    // Non-identity font transform matrix must be rejected.
    CGAffineTransform shear = CGAffineTransformMake(1.0, 0.0, 0.25, 1.0, 0.0, 0.0);
    const auto sheared_font =
        nc::base::CFPtr<CTFontRef>::adopt(CTFontCreateWithName(CFSTR("Menlo-Regular"), 13., &shear));
    REQUIRE(sheared_font);
    const auto sheared_atlas =
        MonospaceGlyphAtlas::Build(sheared_font.get(), nc::utility::FontGeometryInfo{sheared_font.get()});
    CHECK_FALSE(sheared_atlas.valid);
    CHECK_FALSE(sheared_atlas.hex_fast_path);
}

@interface NCViewerTextModeSelectionDelegate : NCViewerTextModeViewMockDelegate
@property(nonatomic) CFRange selection;
@property(nonatomic) bool lineWrap;
@end

@implementation NCViewerTextModeSelectionDelegate {
    CFRange m_Selection;
    bool m_LineWrap;
}

@synthesize selection = m_Selection;
@synthesize lineWrap = m_LineWrap;

- (instancetype)init
{
    self = [super init];
    if( self ) {
        m_Selection = CFRangeMake(kCFNotFound, 0);
        m_LineWrap = false;
    }
    return self;
}

- (bool)textModeViewProvideLineWrapping:(NCViewerTextModeView *) [[maybe_unused]] _view
{
    return m_LineWrap;
}

- (CFRange)textModeViewProvideSelection:(NCViewerTextModeView *) [[maybe_unused]] _view
{
    return m_Selection;
}

@end

TEST_CASE(PREFIX "Batched ASCII glyph rendering with tabs, syntax highlighting, selection, and non-ASCII fallback")
{
    ColoredTextTheme theme;
    TreeSitterCppSettingsStorage ts_hl_settings;

    const std::string code = "\tint value = 42;\n"
                             "const char *s = \"hello_world\";\n"
                             "中文 😀 e\xCC\x81 مرحبا\n";
    auto file = std::make_shared<nc::vfs::GenericMemReadOnlyFile>("/sample.cpp", nc::vfs::Host::DummyHost(), code);
    REQUIRE(file->Open(nc::vfs::Flags::OF_Read));
    auto window = std::make_shared<nc::vfs::FileWindow>(file);
    auto backend = std::make_shared<DataBackend>(window, nc::utility::Encoding::ENCODING_UTF8);

    auto *const delegate = [[NCViewerTextModeSelectionDelegate alloc] init];
    auto *const view = [[NCViewerTextModeView alloc] initWithFrame:NSMakeRect(0., 0., 560., 160.)
                                                           backend:backend
                                                             theme:theme
                                              highlightingSettings:ts_hl_settings
                                                enableHighlighting:true];
    view.delegate = delegate;
    [view lineWrappingHasChanged];
    [view setHighlightingLanguage:"cpp"];

    // Wait for async Tree-sitter highlighting from Highlighter.xpc to populate styles.
    NSDate *const deadline = [NSDate dateWithTimeIntervalSinceNow:5.0];
    const auto has_styles = [&] {
        const auto hl = view.textFrame.Highlighting();
        return hl != nullptr && !hl->Styles().empty();
    };
    while( [deadline timeIntervalSinceNow] > 0.0 && !has_styles() ) {
        [NSRunLoop.currentRunLoop runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
    }
    REQUIRE(has_styles());

    // Add selection across part of line 0 ("value") and search highlight on line 1 ("hello_world").
    const size_t val_pos = code.find("value");
    const size_t str_pos = code.find("hello_world");
    REQUIRE(val_pos != std::string::npos);
    REQUIRE(str_pos != std::string::npos);
    delegate.selection = CFRangeMake(static_cast<CFIndex>(val_pos), 5);
    [view setSearchHighlightRanges:{CFRangeMake(static_cast<CFIndex>(str_pos), 11)}];
    [view selectionHasChanged];
    [view layoutSubtreeIfNeeded];

    NSBitmapImageRep *const rep = [view bitmapImageRepForCachingDisplayInRect:view.bounds];
    REQUIRE(rep != nil);
    [view cacheDisplayInRect:view.bounds toBitmapImageRep:rep];

    const auto &fi = view.textFrame.FontGeometryInfo();
    const double lh = fi.LineHeight();
    const double mono_w = fi.PreciseMonospaceWidth();
    constexpr double left_inset = 4.;
    constexpr double top_inset = 4.;

    // Line 0: "\tint value = 42;\n"
    // Leading tab occupies cols 0..3 (must be blank white, no glyph ink).
    const auto tab_gap =
        ScanRectColors(rep, NSMakeRect(left_inset, top_inset, 3.5 * mono_w, lh), view.bounds.size.height);
    CHECK(tab_gap.non_white == 0);
    // "int" starts at col 4 (Type/Keyword -> blue).
    const auto int_kw = ScanRectColors(
        rep, NSMakeRect(left_inset + (4. * mono_w), top_inset, 3. * mono_w, lh), view.bounds.size.height);
    CHECK(int_kw.blue_dominant > 0);
    // "42" starts at col 16 (4 + 3 + 1 + 5 + 3 = 16 -> Number -> red).
    const auto num_42 = ScanRectColors(
        rep, NSMakeRect(left_inset + (16. * mono_w), top_inset, 2. * mono_w, lh), view.bounds.size.height);
    CHECK(num_42.red_dominant > 0);

    // Hit-test parity on tabbed line 0: clicking col 4 lands on 'i' (index 1), col 16 lands on '4' (index 13).
    CHECK(view.textFrame.CharIndexForPosition(CGPointMake((4.2) * mono_w, 0.5 * lh)) == 1);
    CHECK(view.textFrame.CharIndexForPosition(CGPointMake((16.2) * mono_w, 0.5 * lh)) == 13);

    // Line 1: "const char *s = \"hello_world\";\n" -> string literal in green.
    const auto str_lit = ScanRectColors(
        rep, NSMakeRect(left_inset + (16. * mono_w), top_inset + lh, 13. * mono_w, lh), view.bounds.size.height);
    CHECK(str_lit.green_dominant > 0);

    // Line 2: non-ASCII CJK + emoji + combining + Arabic RTL fallback via CTLineDraw renders non-white ink.
    const auto unicode_line =
        ScanRectColors(rep, NSMakeRect(left_inset, top_inset + (2. * lh), 20. * mono_w, lh), view.bounds.size.height);
    CHECK(unicode_line.non_white > 40);

    // Exercise horizontal scroll culling on both tabbed and non-tabbed ASCII lines.
    [view moveRight:nil];
    [view moveRight:nil];
    NSBitmapImageRep *const scrolled_rep = [view bitmapImageRepForCachingDisplayInRect:view.bounds];
    REQUIRE(scrolled_rep != nil);
    [view cacheDisplayInRect:view.bounds toBitmapImageRep:scrolled_rep];
    const auto scrolled_line0 =
        ScanRectColors(scrolled_rep, NSMakeRect(left_inset, top_inset, 40. * mono_w, lh), view.bounds.size.height);
    CHECK(scrolled_line0.non_white > 20);

    // Appearance and theme updates (including fallback to proportional font) render cleanly.
    [view viewDidChangeEffectiveAppearance];
    theme.current_font = [NSFont fontWithName:@"Helvetica" size:13.];
    [view themeHasChanged];
    NSBitmapImageRep *const prop_rep = [view bitmapImageRepForCachingDisplayInRect:view.bounds];
    REQUIRE(prop_rep != nil);
    [view cacheDisplayInRect:view.bounds toBitmapImageRep:prop_rep];

    theme.current_font = [NSFont fontWithName:@"Menlo-Regular" size:13.];
    [view themeHasChanged];
    [view cacheDisplayInRect:view.bounds toBitmapImageRep:rep];
}

TEST_CASE(PREFIX "Batched ASCII glyph rendering in flipped TextModeView matches CTLineDraw pixel-for-pixel")
{
    ColoredTextTheme theme;
    const CTFontRef font = (__bridge CTFontRef)theme.Font();
    REQUIRE(font != nullptr);
    const nc::utility::FontGeometryInfo fi{font};
    const auto atlas = MonospaceGlyphAtlas::Build(font, fi);
    REQUIRE(atlas.valid);

    const std::string line_text = "\treturn (a + b) * 42;";
    const int width = 320;
    const int height = 32;
    const double origin_x = 4.;
    const double baseline_y = 4. + fi.LineHeight() - fi.Descent();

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

    NSBitmapImageRep *const ref_rep = make_bitmap();
    draw_into(ref_rep, [&](CGContextRef _ctx) {
        const auto para = nc::base::CFPtr<CTParagraphStyleRef>::adopt(
            CreateParagraphStyleWithRegularTabs(4. * fi.PreciseMonospaceWidth()));
        const void *keys[3] = {kCTFontAttributeName, kCTForegroundColorAttributeName, kCTParagraphStyleAttributeName};
        const void *values[3] = {font, CGColorGetConstantColor(kCGColorBlack), para.get()};
        const auto attrs = nc::base::CFPtr<CFDictionaryRef>::adopt(CFDictionaryCreate(
            nullptr, keys, values, 3, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks));
        const auto cf_str = nc::base::CFPtr<CFStringRef>::adopt(
            CFStringCreateWithBytes(nullptr,
                                    reinterpret_cast<const UInt8 *>(line_text.data()),
                                    static_cast<CFIndex>(line_text.size()),
                                    kCFStringEncodingASCII,
                                    false));
        const auto attr =
            nc::base::CFPtr<CFAttributedStringRef>::adopt(CFAttributedStringCreate(nullptr, cf_str.get(), attrs.get()));
        const auto ctline = nc::base::CFPtr<CTLineRef>::adopt(CTLineCreateWithAttributedString(attr.get()));
        CGContextSetTextMatrix(_ctx, CGAffineTransformMake(1., 0., 0., -1., 0., 0.));
        CGContextSetTextPosition(_ctx, origin_x, baseline_y);
        CTLineDraw(ctline.get(), _ctx);
    });

    NSBitmapImageRep *const fast_rep = make_bitmap();
    draw_into(fast_rep, [&](CGContextRef _ctx) {
        MonospaceGlyphBatch batch;
        int col = 0;
        for( const char c : line_text ) {
            if( c == '\t' ) {
                col += 4 - (col % 4);
                continue;
            }
            if( c != ' ' ) {
                batch.push(atlas.GlyphForASCII(static_cast<char16_t>(c)),
                           origin_x + (static_cast<double>(col) * atlas.mono_width),
                           -baseline_y);
            }
            ++col;
        }
        batch.flush(_ctx,
                    atlas.font.get(),
                    CGColorGetConstantColor(kCGColorBlack),
                    CGAffineTransformMake(1., 0., 0., -1., 0., 0.));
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
    REQUIRE(dark_ref > 100);
    CHECK(differing_px == 0);
}
