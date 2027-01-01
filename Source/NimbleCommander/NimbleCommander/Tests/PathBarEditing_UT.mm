// Copyright (C) 2026 The Das Commander and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#include "Tests.h"
#include <NimbleCommander/States/FilePanels/Helpers/PathBarEditing.h>
#include <NimbleCommander/States/FilePanels/NCPanelBreadcrumbsView.h>
#include <NimbleCommander/States/FilePanels/NCPanelPathBarController.h>
#include <NimbleCommander/States/FilePanels/NCPanelPathBarView.h>
#include <NimbleCommander/States/FilePanels/PanelViewHeaderTheme.h>
#include <Utility/StringExtras.h>
#include <VFS/Host.h>
#include <filesystem>
#include <objc/message.h>
#include <sys/stat.h>

using nc::panel::PathBarDotSegmentPolicy;
using nc::panel::PathBarDotSegmentPolicyForHost;
using nc::panel::PathBarEditContext;
using nc::panel::PathBarEditError;
using nc::panel::ResolvePathBarEditInput;
using nc::panel::ValidatePathBarTarget;

#define PREFIX "nc::panel::PathBarEditing "

namespace {

class StubHeaderTheme final : public nc::panel::HeaderTheme
{
public:
    [[nodiscard]] NSFont *Font() const override { return [NSFont systemFontOfSize:13.]; }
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

class TagHost final : public nc::vfs::Host
{
public:
    TagHost(const char *_tag, bool _immutable = false) : nc::vfs::Host("", nullptr, _tag), m_Immutable(_immutable) {}
    bool IsImmutableFS() const noexcept override { return m_Immutable; }

private:
    bool m_Immutable;
};

void PumpMainLoop()
{
    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.01, false);
}

} // namespace

TEST_CASE(PREFIX "resolves whitespace, empty, control chars, quotes, tilde, and relative paths")
{
    const PathBarEditContext native_ctx{
        .home = "/Users/alice",
        .cwd = "/Users/alice/Projects",
        .is_native_fs = true,
        .dot_segment_policy = PathBarDotSegmentPolicy::PreserveForHost,
    };

    const auto empty = ResolvePathBarEditInput("   \t  ", native_ctx);
    CHECK_FALSE(empty.valid);
    CHECK(empty.error == PathBarEditError::Empty);

    CHECK(ResolvePathBarEditInput("/tmp/\nfoo", native_ctx).error == PathBarEditError::InvalidPath);
    CHECK(ResolvePathBarEditInput("/tmp/\rfoo", native_ctx).error == PathBarEditError::InvalidPath);
    CHECK(ResolvePathBarEditInput(std::string_view{"/tmp/\0foo", 9}, native_ctx).error ==
          PathBarEditError::InvalidPath);

    const auto quoted_single = ResolvePathBarEditInput("  '/Users/alice/My Docs/'  ", native_ctx);
    CHECK(quoted_single.valid);
    CHECK(quoted_single.resolved_path == "/Users/alice/My Docs");

    const auto quoted_double = ResolvePathBarEditInput("\"~/Downloads///\"", native_ctx);
    CHECK(quoted_double.valid);
    CHECK(quoted_double.resolved_path == "/Users/alice/Downloads");

    const auto tilde = ResolvePathBarEditInput("~", native_ctx);
    CHECK(tilde.valid);
    CHECK(tilde.resolved_path == "/Users/alice");

    const auto relative = ResolvePathBarEditInput("sub/dir/", native_ctx);
    CHECK(relative.valid);
    CHECK(relative.resolved_path == "/Users/alice/Projects/sub/dir");

    const auto native_dots = ResolvePathBarEditInput("link/../other", native_ctx);
    CHECK(native_dots.valid);
    CHECK(native_dots.resolved_path == "/Users/alice/Projects/link/../other");

    const PathBarEditContext remote_tilde_ctx{
        .home = "/Users/alice",
        .cwd = "/remote/dir",
        .is_native_fs = false,
        .dot_segment_policy = PathBarDotSegmentPolicy::NormalizeLexically,
    };
    const auto remote_tilde = ResolvePathBarEditInput("~/sub", remote_tilde_ctx);
    CHECK(remote_tilde.valid);
    CHECK(remote_tilde.resolved_path == "/sub");
    const auto remote_dots = ResolvePathBarEditInput("/a/b/../c/./d", remote_tilde_ctx);
    CHECK(remote_dots.valid);
    CHECK(remote_dots.resolved_path == "/a/c/d");

    const PathBarEditContext sftp_ctx{
        .home = "/",
        .cwd = "/srv/link",
        .is_native_fs = false,
        .dot_segment_policy = PathBarDotSegmentPolicy::PreserveForHost,
    };
    const auto sftp_dots = ResolvePathBarEditInput("../real", sftp_ctx);
    CHECK(sftp_dots.valid);
    CHECK(sftp_dots.resolved_path == "/srv/link/../real");
}

TEST_CASE(PREFIX "selects dot-segment policy per VFS host tag")
{
    CHECK(PathBarDotSegmentPolicyForHost(nullptr) == PathBarDotSegmentPolicy::PreserveForHost);
    const TagHost sftp("net_sftp");
    CHECK(PathBarDotSegmentPolicyForHost(&sftp) == PathBarDotSegmentPolicy::PreserveForHost);
    const TagHost archive("arc_libarchive", true);
    CHECK(PathBarDotSegmentPolicyForHost(&archive) == PathBarDotSegmentPolicy::NormalizeLexically);
    const TagHost ftp("net_ftp");
    CHECK(PathBarDotSegmentPolicyForHost(&ftp) == PathBarDotSegmentPolicy::NormalizeLexically);
    const TagHost webdav("net_webdav");
    CHECK(PathBarDotSegmentPolicyForHost(&webdav) == PathBarDotSegmentPolicy::NormalizeLexically);
    const TagHost custom("custom_writable");
    CHECK(PathBarDotSegmentPolicyForHost(&custom) == PathBarDotSegmentPolicy::PreserveForHost);
}

TEST_CASE(PREFIX "validates native targets, symlink dot-dot, files, missing paths, and chmod 0 dirs")
{
    const TempTestDir tmp;
    const auto real_root = std::filesystem::canonical(tmp.directory);
    const auto target_dir = real_root / "a" / "target";
    const auto sibling_dir = real_root / "a" / "sibling";
    const auto link_dir = real_root / "link_to_target";
    const auto regular_file = real_root / "file.txt";
    const auto locked_dir = real_root / "locked";
    std::filesystem::create_directories(target_dir);
    std::filesystem::create_directories(sibling_dir);
    std::filesystem::create_directories(locked_dir);
    std::filesystem::create_directory_symlink(target_dir, link_dir);
    REQUIRE([@"hi" writeToFile:[NSString stringWithUTF8StdString:regular_file.native()]
                    atomically:false
                      encoding:NSUTF8StringEncoding
                         error:nil]);

    const auto plain_link = ValidatePathBarTarget(link_dir.native(), true);
    CHECK(plain_link.valid);
    CHECK(plain_link.resolved_path == link_dir.native());

    const auto link_dotdot = ValidatePathBarTarget(link_dir.native() + "/../sibling", true);
    CHECK(link_dotdot.valid);
    CHECK(link_dotdot.resolved_path == sibling_dir.native());

    const auto file_res = ValidatePathBarTarget(regular_file.native(), true);
    CHECK_FALSE(file_res.valid);
    CHECK(file_res.error == PathBarEditError::NotDirectory);

    const auto missing_res = ValidatePathBarTarget((real_root / "nope").native(), true);
    CHECK_FALSE(missing_res.valid);
    CHECK(missing_res.error == PathBarEditError::NotFound);

    const auto remote_res = ValidatePathBarTarget("/does/not/exist", false);
    CHECK(remote_res.valid);
    CHECK(remote_res.resolved_path == "/does/not/exist");

    REQUIRE(chmod(locked_dir.c_str(), 0) == 0);
    const auto locked_res = ValidatePathBarTarget(locked_dir.native(), true);
    chmod(locked_dir.c_str(), 0700);
    CHECK(locked_res.valid);
}

TEST_CASE(PREFIX "NCPanelPathBarController inline editing UI lifecycle, errors, stale sessions, and teardown")
{
    [NSApplication sharedApplication];
    const TempTestDir tmp;
    const auto root = std::filesystem::canonical(tmp.directory);
    const auto dir_a = root / "alpha";
    const auto dir_b = root / "beta";
    std::filesystem::create_directories(dir_a);
    std::filesystem::create_directories(dir_b);

    __weak NCPanelPathBarController *weak_controller = nil;
    @autoreleasepool {
        NSWindow *const window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 520, 40)
                                                             styleMask:NSWindowStyleMaskTitled
                                                               backing:NSBackingStoreBuffered
                                                                 defer:NO];
        window.releasedWhenClosed = NO;

        NSView *const default_resp = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 10, 10)];
        [window.contentView addSubview:default_resp];

        NCPanelPathBarController *const controller = [[NCPanelPathBarController alloc] init];
        weak_controller = controller;
        controller.defaultResponder = default_resp;
        controller.view.frame = NSMakeRect(0, 0, 520, 26);
        [window.contentView addSubview:controller.view];

        bool non_native_mode = false;
        controller.directoryContextProvider = [&]() -> std::optional<nc::panel::PanelPathContext> {
            if( non_native_mode ) {
                return nc::panel::PanelPathContext{
                    .verbose_full_path = "sftp://example/remote/sub/",
                    .directory_path = "/remote/sub/",
                    .posix_path = "/remote/sub",
                };
            }
            return nc::panel::PanelPathContext{
                .verbose_full_path = dir_a.native() + "/",
                .directory_path = dir_a.native() + "/",
                .posix_path = dir_a.native(),
            };
        };
        std::vector<std::string> parent_navs;
        controller.navigateToVFSPathCallback = [&](const std::string &p) { parent_navs.push_back(p); };
        controller.contextMenuAction = [&](NSString *, nc::panel::NCPanelPathBarContextCommand) {};
        controller.editContextProvider = [&]() -> std::optional<PathBarEditContext> {
            if( non_native_mode ) {
                return PathBarEditContext{
                    .home = "/",
                    .cwd = "/remote/sub/",
                    .is_native_fs = false,
                    .dot_segment_policy = PathBarDotSegmentPolicy::PreserveForHost,
                };
            }
            return PathBarEditContext{
                .home = root.native(),
                .cwd = dir_a.native(),
                .is_native_fs = true,
                .dot_segment_policy = PathBarDotSegmentPolicy::PreserveForHost,
            };
        };

        std::string last_edit_target;
        std::function<void(const std::expected<void, nc::Error> &)> pending_completion;
        std::function<void(const std::expected<void, nc::Error> &)> stale_completion;
        controller.editNavigationHandler = [&](const std::string &path,
                                               std::function<void(const std::expected<void, nc::Error> &)> completion) {
            last_edit_target = path;
            pending_completion = std::move(completion);
        };

        const StubHeaderTheme theme;
        [controller applyTheme:theme active:true];
        [controller setDisplayPath:[NSString stringWithUTF8StdString:dir_a.native() + "/"]];
        [window.contentView layoutSubtreeIfNeeded];

        NCPanelPathBarView *const bar_view = static_cast<NCPanelPathBarView *>(controller.view);
        REQUIRE(bar_view.breadcrumbsView != nil);
        REQUIRE(bar_view.editTextField != nil);

        // 1. Clicking empty space enters edit mode and selects the current path.
        [controller breadcrumbsViewDidClickEmptySpace:bar_view.breadcrumbsView];
        CHECK(controller.pathEditingActive);
        CHECK(bar_view.breadcrumbsView.hidden == YES);
        CHECK([bar_view.editTextField.stringValue isEqualToString:[NSString stringWithUTF8StdString:dir_a.native()]]);
        CHECK((window.firstResponder == bar_view.editTextField ||
               window.firstResponder == bar_view.editTextField.currentEditor));

        // 2. Pressing Esc cancels edit mode and restores focus to defaultResponder.
        CHECK([bar_view control:bar_view.editTextField
                       textView:static_cast<NSTextView *>(bar_view.editTextField.currentEditor)
            doCommandBySelector:@selector(cancelOperation:)]);
        CHECK_FALSE(controller.pathEditingActive);
        CHECK(bar_view.breadcrumbsView.hidden == NO);

        // 3. Invalid/missing path keeps edit mode open with error; typing clears error.
        [controller beginPathEditing];
        bar_view.editTextField.stringValue = [NSString stringWithUTF8StdString:(root / "missing").native()];
        CHECK([bar_view control:bar_view.editTextField
                       textView:static_cast<NSTextView *>(bar_view.editTextField.currentEditor)
            doCommandBySelector:@selector(insertNewline:)]);
        CHECK(controller.pathEditingActive);
        CHECK(bar_view.lastEditErrorMessage.length > 0);
        CHECK(last_edit_target.empty());

        [bar_view controlTextDidChange:[NSNotification notificationWithName:NSControlTextDidChangeNotification
                                                                     object:bar_view.editTextField]];
        CHECK(bar_view.lastEditErrorMessage.length == 0);

        // 4. Valid path invokes editNavigationHandler; stale completion is ignored; failure shows error; success exits.
        bar_view.editTextField.stringValue = [NSString stringWithUTF8StdString:dir_b.native()];
        CHECK([bar_view control:bar_view.editTextField
                       textView:static_cast<NSTextView *>(bar_view.editTextField.currentEditor)
            doCommandBySelector:@selector(insertNewline:)]);
        CHECK(last_edit_target == dir_b.native());
        REQUIRE(pending_completion != nullptr);
        stale_completion = std::move(pending_completion);

        // Start a newer edit session; old completion must be ignored.
        CHECK([bar_view control:bar_view.editTextField
                       textView:static_cast<NSTextView *>(bar_view.editTextField.currentEditor)
            doCommandBySelector:@selector(insertNewline:)]);
        REQUIRE(pending_completion != nullptr);
        stale_completion(std::unexpected(nc::Error{nc::Error::POSIX, EACCES}));
        PumpMainLoop();
        CHECK(bar_view.lastEditErrorMessage.length == 0);

        // Async failure on active session keeps edit mode open and populates error.
        pending_completion(std::unexpected(nc::Error{nc::Error::POSIX, EACCES}));
        PumpMainLoop();
        CHECK(controller.pathEditingActive);
        CHECK(bar_view.lastEditErrorMessage.length > 0);

        // Retry and succeed -> exits edit mode.
        CHECK([bar_view control:bar_view.editTextField
                       textView:static_cast<NSTextView *>(bar_view.editTextField.currentEditor)
            doCommandBySelector:@selector(insertNewline:)]);
        pending_completion({});
        PumpMainLoop();
        CHECK_FALSE(controller.pathEditingActive);
        CHECK(bar_view.breadcrumbsView.hidden == NO);

        // 5. Context menu includes "Edit Path…", and parent breadcrumb click navigates directly.
        NSMenu *const menu = reinterpret_cast<NSMenu *(*)(id, SEL, NSString *)>(objc_msgSend)(
            controller,
            NSSelectorFromString(@"contextMenuForPOSIXPath:"),
            [NSString stringWithUTF8StdString:dir_a.native()]);
        REQUIRE(menu != nil);
        bool found_edit_item = false;
        for( NSMenuItem *item in menu.itemArray ) {
            if( item.tag == static_cast<NSInteger>(nc::panel::NCPanelPathBarContextCommand::EditPath) )
                found_edit_item = true;
        }
        CHECK(found_edit_item);

        [controller breadcrumbsView:bar_view.breadcrumbsView
               didActivatePOSIXPath:[NSString stringWithUTF8StdString:root.native()]];
        CHECK(parent_navs == std::vector<std::string>{root.native()});
        CHECK_FALSE(controller.pathEditingActive);

        // 6. Non-native VFS seeds edit field from host-relative cwd instead of verbose URL.
        non_native_mode = true;
        [controller setDisplayPath:@"sftp://example/remote/sub/"];
        [controller beginPathEditing];
        CHECK(controller.pathEditingActive);
        CHECK([bar_view.editTextField.stringValue isEqualToString:@"/remote/sub"]);
        CHECK([controller cancelPathEditingRestoreFocus:true]);
        CHECK_FALSE(controller.pathEditingActive);

        [controller invalidate];
        [window close];
    }
    PumpMainLoop();
    CHECK(weak_controller == nil);
}

TEST_CASE(PREFIX "NCPanelPathBarView defers hidden TextView and edit subviews until needed")
{
    NCPanelPathBarView *const bar_view = [[NCPanelPathBarView alloc] initWithFrame:NSMakeRect(0, 0, 400, 22)];
    // Initially only the breadcrumbs view should be mounted — no hidden NSScrollView/NSTextView or edit controls.
    CHECK(bar_view.subviews.count == 1);
    CHECK(bar_view.subviews.firstObject == bar_view.breadcrumbsView);

    // Exiting inactive modes does not materialize hidden views.
    [bar_view exitFullPathSelection];
    [bar_view exitPathEditing];
    CHECK(bar_view.subviews.count == 1);

    // Entering full-path selection lazily creates the TextKit view and gives it a valid layout.
    [bar_view enterFullPathSelectionWithString:@"/tmp/example"
                                          font:[NSFont systemFontOfSize:13.]
                                     textColor:NSColor.textColor];
    CHECK(bar_view.fullPathSelectionActive);
    CHECK(bar_view.subviews.count == 2);
    CHECK([bar_view.pathTextView.string isEqualToString:@"/tmp/example"]);
    CHECK(NSWidth(bar_view.pathTextView.frame) > 0.0);
    [bar_view exitFullPathSelection];
    CHECK_FALSE(bar_view.fullPathSelectionActive);

    // Entering inline editing lazily creates the edit container and controls.
    [bar_view enterPathEditingWithString:@"/tmp/edit" font:[NSFont systemFontOfSize:13.] textColor:NSColor.textColor];
    CHECK(bar_view.pathEditingActive);
    CHECK(bar_view.subviews.count == 3);
    CHECK([bar_view.editTextField.stringValue isEqualToString:@"/tmp/edit"]);
    [bar_view exitPathEditing];
    CHECK_FALSE(bar_view.pathEditingActive);
}
