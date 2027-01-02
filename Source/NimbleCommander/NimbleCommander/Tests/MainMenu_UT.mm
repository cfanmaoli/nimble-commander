// Copyright (C) 2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#include "Tests.h"
#include <CUI/ProcessSheetController.h>
#include <NimbleCommander/Bootstrap/Actions.h>
#include <NimbleCommander/Bootstrap/MainMenuBuilder.h>
#include <NimbleCommander/GeneralUI/AskForPasswordWindowController.h>
#include <NimbleCommander/GeneralUI/DetailedVolumeInformationSheetController.h>
#include <NimbleCommander/States/FilePanels/ExternalToolParameterValueSheetController.h>
#include <NimbleCommander/States/FilePanels/Views/FTPConnectionSheetController.h>
#include <NimbleCommander/States/FilePanels/Views/NetworkShareSheetController.h>
#include <NimbleCommander/States/FilePanels/Views/SFTPConnectionSheetController.h>
#include <NimbleCommander/States/FilePanels/Views/WebDAVConnectionSheetController.h>
#include <Operations/AlterSymlinkDialog.h>
#include <Operations/AttrsChangingDialog.h>
#include <Operations/BatchRenamingDialog.h>
#include <Operations/CompressDialog.h>
#include <Operations/CopyingDialog.h>
#include <Operations/CreateHardlinkDialog.h>
#include <Operations/CreateSymlinkDialog.h>
#include <Operations/DeletionDialog.h>
#include <Operations/DirectoryCreationDialog.h>
#include <Utility/ActionShortcut.h>
#include <Utility/FSEventsFileUpdateImpl.h>
#include <Utility/NSMenu+Hierarchical.h>
#include <Utility/NativeFSManagerImpl.h>
#include <VFS/Native.h>
#include <fstream>
#include <set>
#include <unordered_map>

#define PREFIX "MainMenu "

namespace {

void CollectMenuTags(NSMenu *_menu, std::vector<NSInteger> &_tags, int &_alternates)
{
    for( NSMenuItem *item in _menu.itemArray ) {
        if( item.tag != 0 )
            _tags.push_back(item.tag);
        if( item.isAlternate )
            ++_alternates;
        if( item.hasSubmenu )
            CollectMenuTags(item.submenu, _tags, _alternates);
    }
}

} // namespace

TEST_CASE(PREFIX "BuildMainMenu populates all system menus, references, alternates, and action tags")
{
    NSObject *const dummy_delegate = [NSObject new];
    const auto refs = nc::bootstrap::BuildMainMenu(NSApplication.sharedApplication, dummy_delegate);

    REQUIRE(refs.main_menu != nil);
    REQUIRE(refs.services_menu != nil);
    REQUIRE(refs.windows_menu != nil);
    REQUIRE(refs.help_menu != nil);
    REQUIRE(refs.recently_closed_menu != nil);
    REQUIRE(refs.tools_menu != nil);

    // Top-level menus: NC Fork, File, Edit, View, Go, Command, Window, Help (no stray trailing Help item)
    REQUIRE(refs.main_menu.numberOfItems == 8);

    std::vector<NSInteger> tags;
    int alternates = 0;
    CollectMenuTags(refs.main_menu, tags, alternates);
    CHECK(tags.size() == 148);
    CHECK(alternates == 13);

    // Verify no duplicate tags exist in the main menu
    const std::set<NSInteger> unique_tags(tags.begin(), tags.end());
    CHECK(unique_tags.size() == tags.size());

    // Verify critical non-FirstResponder targets
    NSMenuItem *const about_item = [refs.main_menu itemWithTagHierarchical:10'000];
    REQUIRE(about_item != nil);
    CHECK(about_item.action == @selector(orderFrontStandardAboutPanel:));
    CHECK(about_item.target == NSApplication.sharedApplication);

    NSMenuItem *const quit_item = [refs.main_menu itemWithTagHierarchical:10'050];
    REQUIRE(quit_item != nil);
    CHECK(quit_item.action == @selector(terminate:));
    CHECK(quit_item.target == NSApplication.sharedApplication);

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wundeclared-selector"
    NSMenuItem *const new_win_item = [refs.main_menu itemWithTagHierarchical:11'000];
    REQUIRE(new_win_item != nil);
    CHECK(new_win_item.action == @selector(onMainMenuNewWindow:));
    CHECK(new_win_item.target == dummy_delegate);

    NSMenuItem *const open_term_item = [refs.main_menu itemWithTagHierarchical:11'026];
    REQUIRE(open_term_item != nil);
    CHECK(open_term_item.action == @selector(onOpenInTerminal:));
#pragma clang diagnostic pop

    // Verify all delegate-lookup anchor tags exist
    CHECK([refs.main_menu itemWithTagHierarchical:13'050] != nil); // layout 1
    CHECK([refs.main_menu itemWithTagHierarchical:14'210] != nil); // manage favorites
    CHECK([refs.main_menu itemWithTagHierarchical:14'220] != nil); // clear frequent
    CHECK([refs.main_menu itemWithTagHierarchical:14'240] != nil); // manage connections
    CHECK([refs.main_menu itemWithTagHierarchical:14'290] != nil); // restore closed tab
    CHECK([refs.main_menu itemWithTagHierarchical:17'000] != nil); // help

    // Every live menu.* action tag in g_ActionsTags must exist in the built menu.
    for( const auto &[name, tag] : nc::bootstrap::g_ActionsTags ) {
        const std::string_view sv{name};
        if( !sv.starts_with("menu.") )
            continue;
        INFO("Missing menu item for action " << sv << " tag=" << tag);
        CHECK([refs.main_menu itemWithTagHierarchical:tag] != nil);
    }
}

TEST_CASE(PREFIX "Default action shortcuts have no conflicts within any hotkey domain")
{
    std::unordered_map<nc::utility::ActionShortcut, std::string_view> global_owners;
    std::unordered_map<nc::utility::ActionShortcut, std::string_view> viewer_owners;
    std::unordered_map<nc::utility::ActionShortcut, std::string_view> palette_owners;

    for( const auto &[action_name, shortcut_str] : nc::bootstrap::g_DefaultActionShortcuts ) {
        const std::string_view shortcut{shortcut_str};
        if( shortcut.empty() )
            continue;
        const std::string_view name{action_name};
        INFO("Action " << name << " contains literal 0x08 backspace byte in default shortcut");
        CHECK(shortcut.find('\x08') == std::string_view::npos);
        // Submenu-only entries (e.g. Option-modified "Always Open With") are excluded from hotkeys conflict tracking.
        if( name == "menu.file.open_with_submenu" || name == "menu.file.always_open_with_submenu" )
            continue;
        const nc::utility::ActionShortcut sc{shortcut};
        INFO("Action " << name << " has invalid default shortcut '" << shortcut << "'");
        REQUIRE(static_cast<bool>(sc));

        std::unordered_map<nc::utility::ActionShortcut, std::string_view> *owners = &global_owners;
        if( name.starts_with("viewer.") )
            owners = &viewer_owners;
        else if( name.starts_with("palette.") )
            owners = &palette_owners;
        const auto [it, inserted] = owners->emplace(sc, name);
        INFO("Default shortcut '" << shortcut << "' conflicts between '" << it->second << "' and '" << name << "'");
        CHECK(inserted);
    }
}

namespace {

void VerifyWindowControllerLoads(NSWindowController *_wc, bool _expect_auto_key_loop)
{
    REQUIRE(_wc != nil);
    NSWindow *const win = _wc.window;
    REQUIRE(win != nil);
    CHECK(_wc.isWindowLoaded);
    REQUIRE(win.contentView != nil);
    [win.contentView layoutSubtreeIfNeeded];
    CHECK(win.contentView.frame.size.width > 0.);
    CHECK(win.contentView.frame.size.height > 0.);
    if( _expect_auto_key_loop )
        CHECK(win.autorecalculatesKeyViewLoop);
    [win close];
}

void CollectSubviews(NSView *_root, NSMutableArray<NSView *> *_out)
{
    [_out addObject:_root];
    for( NSView *sub in _root.subviews )
        CollectSubviews(sub, _out);
}

} // namespace

TEST_CASE(PREFIX "Programmatic window controllers load cleanly without NIBs")
{
    VerifyWindowControllerLoads([[ProcessSheetController alloc] init], false);
    VerifyWindowControllerLoads([[AskForPasswordWindowController alloc] initWithResourceName:@"test"], true);
    VerifyWindowControllerLoads(
        [[ExternalToolParameterValueSheetController alloc] initWithValueNames:{"param"} toolName:"tool"], true);
    VerifyWindowControllerLoads([[FTPConnectionSheetController alloc] init], true);
    VerifyWindowControllerLoads([[SFTPConnectionSheetController alloc] init], true);
    VerifyWindowControllerLoads([[WebDAVConnectionSheetController alloc] init], true);
    VerifyWindowControllerLoads([[NetworkShareSheetController alloc] init], true);

    VerifyWindowControllerLoads([[NCOpsDirectoryCreationDialog alloc] init], true);
    VerifyWindowControllerLoads([[NCOpsAlterSymlinkDialog alloc] initWithSourcePath:"/tmp/a" andLinkName:"link"], true);
    VerifyWindowControllerLoads([[NCOpsCreateHardlinkDialog alloc] initWithSourceName:"file.txt"], true);
    VerifyWindowControllerLoads([[NCOpsCreateSymlinkDialog alloc] initWithSourcePath:"/tmp/a" andDestPath:"/tmp/b"],
                                true);

    TempTestDir tmp;
    {
        std::ofstream(tmp.directory / "sample.txt") << "hello";
    }
    nc::utility::FSEventsFileUpdateImpl fsevents;
    nc::utility::NativeFSManagerImpl fs_man;
    auto native_host = std::make_shared<nc::vfs::NativeHost>(fs_man, fsevents);

    @autoreleasepool {
        DetailedVolumeInformationSheetController *const vol =
            [[DetailedVolumeInformationSheetController alloc] initWithFSManager:fs_man];
        VerifyWindowControllerLoads(vol, false);
        CHECK(vol.window.initialFirstResponder != nil);
    }

    const auto listing = native_host->FetchDirectoryListing(tmp.directory.native(), VFSFlags::F_NoDotDot);
    REQUIRE(listing.has_value());
    REQUIRE(!listing.value()->Empty());
    @autoreleasepool {
        std::vector<VFSListingItem> items{listing.value()->Item(0)};

        NCOpsDeletionDialog *const del =
            [[NCOpsDeletionDialog alloc] initWithItems:std::make_shared<std::vector<VFSListingItem>>(items)];
        VerifyWindowControllerLoads(del, false);
        CHECK(del.window.initialFirstResponder != nil);
        CHECK(del.window.initialFirstResponder.nextKeyView != nil);
        VerifyWindowControllerLoads([[NCOpsCompressDialog alloc] initWithItems:items
                                                                destinationVFS:native_host
                                                            initialDestination:"/tmp/out.zip"
                                                                allowsPassword:true],
                                    true);
        {
            const nc::ops::CompressionOptions initial_opts{
                .format = nc::ops::CompressionFormat::zip,
                .method = nc::ops::CompressionMethod::zstd,
                .level = 7,
            };
            NCOpsCompressDialog *const cmp = [[NCOpsCompressDialog alloc] initWithItems:items
                                                                         destinationVFS:native_host
                                                                     initialDestination:"/tmp/"
                                                                         initialOptions:initial_opts];
            VerifyWindowControllerLoads(cmp, true);
            CHECK(cmp.options.format == nc::ops::CompressionFormat::zip);
            CHECK(cmp.options.method == nc::ops::CompressionMethod::zstd);
            CHECK(cmp.options.level == 7);

            // Verify switching Format selects each format's default algorithm (Zip->Deflate, 7z->LZMA, Tar->None).
            NSMutableArray<NSView *> *const cmp_views = [NSMutableArray array];
            CollectSubviews(cmp.window.contentView, cmp_views);
            NSPopUpButton *format_popup = nil;
            for( NSView *v in cmp_views ) {
                if( [v isKindOfClass:NSPopUpButton.class] ) {
                    NSPopUpButton *const p = static_cast<NSPopUpButton *>(v);
                    if( [p.selectedItem.representedObject isEqual:@"zip"] ) {
                        format_popup = p;
                        break;
                    }
                }
            }
            REQUIRE(format_popup != nil);
            auto select_format = [&](NSString *_fmt) {
                for( NSMenuItem *mi in format_popup.itemArray ) {
                    if( [mi.representedObject isEqual:_fmt] ) {
                        [format_popup selectItem:mi];
                        [NSApp sendAction:format_popup.action to:format_popup.target from:format_popup];
                        return;
                    }
                }
                FAIL("format item not found");
            };
            select_format(@"7z");
            CHECK(cmp.options.format == nc::ops::CompressionFormat::sevenzip);
            CHECK(cmp.options.method == nc::ops::CompressionMethod::lzma);
            select_format(@"tar");
            CHECK(cmp.options.format == nc::ops::CompressionFormat::tar);
            CHECK(cmp.options.method == nc::ops::CompressionMethod::none);
            select_format(@"zip");
            CHECK(cmp.options.format == nc::ops::CompressionFormat::zip);
            CHECK(cmp.options.method == nc::ops::CompressionMethod::deflate);
        }
        VerifyWindowControllerLoads([[NCOpsCopyingDialog alloc] initWithItems:items
                                                                    sourceVFS:native_host
                                                              sourceDirectory:tmp.directory.native()
                                                           initialDestination:"/tmp/"
                                                               destinationVFS:native_host
                                                             operationOptions:nc::ops::CopyingOptions{}],
                                    true);

        // Verify AttrsChangingDialog loads, has Tab key view loop, and all NSDatePickers remain bezeled.
        NCOpsAttrsChangingDialog *const attrs = [[NCOpsAttrsChangingDialog alloc] initWithItems:items];
        VerifyWindowControllerLoads(attrs, true);
        NSMutableArray<NSView *> *const attrs_views = [NSMutableArray array];
        CollectSubviews(attrs.window.contentView, attrs_views);
        int date_pickers = 0;
        for( NSView *v in attrs_views ) {
            if( [v isKindOfClass:NSDatePicker.class] ) {
                NSDatePicker *const dp = static_cast<NSDatePicker *>(v);
                CHECK(dp.isBezeled);
                CHECK(dp.drawsBackground);
                ++date_pickers;
            }
        }
        CHECK(date_pickers == 4);

        // Verify BatchRenamingDialog loads, its two vertical NSBoxSeparators are vertically oriented,
        // and its preview NSTableView is immediately populated with rows and columns.
        NCOpsBatchRenamingDialog *const batch = [[NCOpsBatchRenamingDialog alloc] initWithItems:items];
        VerifyWindowControllerLoads(batch, false);
        CHECK(batch.window.initialFirstResponder != nil);
        NSMutableArray<NSView *> *const batch_views = [NSMutableArray array];
        CollectSubviews(batch.window.contentView, batch_views);
        int vertical_seps = 0;
        int tables = 0;
        for( NSView *v in batch_views ) {
            if( [v isKindOfClass:NSBox.class] && static_cast<NSBox *>(v).boxType == NSBoxSeparator ) {
                if( v.frame.size.height > v.frame.size.width )
                    ++vertical_seps;
            }
            if( [v isKindOfClass:NSTableView.class] ) {
                NSTableView *const tv = static_cast<NSTableView *>(v);
                CHECK(tv.numberOfColumns == 2);
                CHECK(tv.numberOfRows == 1);
                ++tables;
            }
        }
        CHECK(vertical_seps == 2);
        CHECK(tables == 1);
    }
}
