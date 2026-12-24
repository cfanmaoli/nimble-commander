// Copyright (C) 2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#include "MainMenuBuilder.h"
#include "AppDelegate.h"
#include "Application.h"

namespace nc::bootstrap {

namespace {

NSString *Loc(NSString *_key)
{
    return [NSBundle.mainBundle localizedStringForKey:_key value:@"" table:@"MainMenu"];
}

NSMenuItem *AddItem(NSMenu *_menu,
                    NSString *_title_key,
                    SEL _action,
                    id _target,
                    NSInteger _tag,
                    NSString *_key_equiv,
                    NSEventModifierFlags _modifiers,
                    bool _alternate,
                    bool _enabled)
{
    NSMenuItem *const item = [[NSMenuItem alloc] initWithTitle:Loc(_title_key)
                                                        action:_action
                                                 keyEquivalent:_key_equiv ?: @""];
    item.keyEquivalentModifierMask = _modifiers;
    item.target = _target;
    item.tag = _tag;
    item.alternate = _alternate;
    item.enabled = _enabled;
    [_menu addItem:item];
    return item;
}

} // namespace

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wundeclared-selector"

MainMenuRefs BuildMainMenu(NSApplication *_app, id _app_delegate)
{
    MainMenuRefs refs;
    NSMenu *const main_menu = [[NSMenu alloc] initWithTitle:@"AMainMenu"];
    refs.main_menu = main_menu;
    {
        NSMenu *const menu_1 = [[NSMenu alloc] initWithTitle:Loc(@"NC Fork")];
        AddItem(menu_1, @"About NC Fork", @selector(orderFrontStandardAboutPanel:), _app, 10000, @"", 0, false, true);
        [menu_1 addItem:NSMenuItem.separatorItem];
        AddItem(menu_1,
                @"Settings\u2026",
                @selector(OnPreferencesCommand:),
                nil,
                10010,
                @",",
                NSEventModifierFlagCommand,
                false,
                true);
        [menu_1 addItem:NSMenuItem.separatorItem];
        AddItem(menu_1, @"Turn Admin Mode On", @selector(OnMenuToggleAdminMode:), nil, 10070, @"", 0, false, true);
        {
            NSMenu *const menu_2 = [[NSMenu alloc] initWithTitle:Loc(@"Services")];
            refs.services_menu = menu_2;
            NSMenuItem *const item = AddItem(menu_1, @"Services", nil, nil, 0, @"", 0, false, true);
            item.submenu = menu_2;
        }
        [menu_1 addItem:NSMenuItem.separatorItem];
        AddItem(menu_1, @"Hide NC Fork", @selector(hide:), nil, 10020, @"h", NSEventModifierFlagCommand, false, true);
        AddItem(menu_1,
                @"Hide Others",
                @selector(hideOtherApplications:),
                nil,
                10030,
                @"h",
                NSEventModifierFlagCommand | NSEventModifierFlagOption,
                false,
                true);
        AddItem(menu_1, @"Show All", @selector(unhideAllApplications:), nil, 10040, @"", 0, false, true);
        [menu_1 addItem:NSMenuItem.separatorItem];
        AddItem(
            menu_1, @"Quit NC Fork", @selector(terminate:), _app, 10050, @"q", NSEventModifierFlagCommand, false, true);
        NSMenuItem *const item = AddItem(main_menu, @"NC Fork", nil, nil, 0, @"", 0, false, true);
        item.submenu = menu_1;
    }
    {
        NSMenu *const menu_3 = [[NSMenu alloc] initWithTitle:Loc(@"File")];
        AddItem(menu_3,
                @"New Window",
                @selector(onMainMenuNewWindow:),
                _app_delegate,
                11000,
                @"n",
                NSEventModifierFlagCommand,
                false,
                true);
        AddItem(menu_3,
                @"New Folder",
                @selector(OnQuickNewFolder:),
                nil,
                11090,
                @"N",
                NSEventModifierFlagCommand,
                false,
                true);
        AddItem(menu_3,
                @"New Folder with Selection",
                @selector(OnQuickNewFolderWithSelection:),
                nil,
                11100,
                @"n",
                NSEventModifierFlagCommand | NSEventModifierFlagControl,
                false,
                true);
        AddItem(menu_3,
                @"New File",
                @selector(OnQuickNewFile:),
                nil,
                11120,
                @"n",
                NSEventModifierFlagCommand | NSEventModifierFlagOption,
                false,
                true);
        AddItem(
            menu_3, @"New Tab", @selector(OnFileNewTab:), nil, 11110, @"t", NSEventModifierFlagCommand, false, true);
        [menu_3 addItem:NSMenuItem.separatorItem];
        AddItem(menu_3, @"Enter", @selector(OnOpen:), nil, 11010, @"", 0, false, true);
        AddItem(menu_3, @"Open", @selector(OnOpenNatively:), nil, 11020, @"", NSEventModifierFlagShift, false, true);
        AddItem(menu_3, @"Open With", @selector(onOpenFileWith:), nil, 11160, @"", 0, false, true);
        AddItem(menu_3, @"Always Open With", @selector(onAlwaysOpenFileWith:), nil, 11170, @"", 0, true, true);
        AddItem(menu_3, @"Execute in Terminal", @selector(onExecuteInTerminal:), nil, 11025, @"", 0, false, true);
        AddItem(menu_3,
                @"Reveal In Opposite Panel",
                @selector(OnFileOpenInOppositePanel:),
                nil,
                11021,
                @"",
                NSEventModifierFlagOption,
                false,
                true);
        AddItem(menu_3,
                @"Reveal In Opposite Panel Tab",
                @selector(OnFileOpenInNewOppositePanelTab:),
                nil,
                11024,
                @"",
                0,
                false,
                true);
        AddItem(menu_3,
                @"Paste Filename to Terminal",
                @selector(OnFileFeedFilenameToTerminal:),
                nil,
                11022,
                @"",
                0,
                false,
                true);
        AddItem(menu_3,
                @"Paste Filenames to Terminal...",
                @selector(OnFileFeedFilenamesToTerminal:),
                nil,
                11023,
                @"",
                0,
                true,
                true);
        [menu_3 addItem:NSMenuItem.separatorItem];
        AddItem(menu_3, @"Calculate Folders Sizes", @selector(OnCalculateSizes:), nil, 11030, @"", 0, false, true);
        AddItem(
            menu_3, @"Calculate All Folders Sizes", @selector(OnCalculateAllSizes:), nil, 11031, @"", 0, false, true);
        [menu_3 addItem:NSMenuItem.separatorItem];
        AddItem(menu_3, @"Duplicate", @selector(OnDuplicate:), nil, 11150, @"", 0, false, true);
        AddItem(menu_3, @"Add to Favorites", @selector(OnAddToFavorites:), nil, 11140, @"", 0, false, true);
        AddItem(menu_3,
                @"Add to File Collector",
                @selector(OnAddToFileCollector:),
                nil,
                11141,
                @"K",
                NSEventModifierFlagCommand | NSEventModifierFlagShift,
                false,
                true);
        [menu_3 addItem:NSMenuItem.separatorItem];
        AddItem(menu_3,
                @"Close Window",
                @selector(OnFileCloseWindow:),
                nil,
                11041,
                @"W",
                NSEventModifierFlagCommand,
                false,
                true);
        AddItem(menu_3, @"Close", @selector(performClose:), nil, 11040, @"w", NSEventModifierFlagCommand, false, true);
        AddItem(menu_3, @"Close Other Tabs", @selector(onFileCloseOtherTabs:), nil, 11180, @"", 0, true, true);
        [menu_3 addItem:NSMenuItem.separatorItem];
        AddItem(menu_3,
                @"Find...",
                @selector(onMainMenuPerformFindAction:),
                nil,
                11050,
                @"f",
                NSEventModifierFlagCommand,
                false,
                true);
        AddItem(menu_3, @"Find Next", @selector(onMainMenuPerformFindNextAction:), nil, 11051, @"", 0, false, true);
        AddItem(
            menu_3, @"Find Previous", @selector(onMainMenuPerformFindPreviousAction:), nil, 11052, @"", 0, false, true);
        AddItem(menu_3, @"Find with Spotlight...", @selector(OnSpotlightSearch:), nil, 11130, @"", 0, false, true);
        NSMenuItem *const item = AddItem(main_menu, @"File", nil, nil, 0, @"", 0, false, true);
        item.submenu = menu_3;
    }
    {
        NSMenu *const menu_4 = [[NSMenu alloc] initWithTitle:Loc(@"Edit")];
        AddItem(menu_4, @"Undo", @selector(undo:), nil, 0, @"z", NSEventModifierFlagCommand, false, true);
        AddItem(menu_4, @"Redo", @selector(redo:), nil, 0, @"Z", NSEventModifierFlagCommand, false, true);
        [menu_4 addItem:NSMenuItem.separatorItem];
        AddItem(menu_4, @"Cut", @selector(cut:), nil, 0, @"x", NSEventModifierFlagCommand, false, true);
        AddItem(menu_4, @"Copy", @selector(copy:), nil, 12000, @"c", NSEventModifierFlagCommand, false, true);
        AddItem(menu_4, @"Paste", @selector(paste:), nil, 12010, @"v", NSEventModifierFlagCommand, false, true);
        AddItem(menu_4, @"Move Item Here", @selector(moveItemHere:), nil, 12050, @"", 0, true, true);
        AddItem(
            menu_4, @"Select All", @selector(selectAll:), nil, 12020, @"a", NSEventModifierFlagCommand, false, true);
        AddItem(menu_4,
                @"Deselect All",
                @selector(deselectAll:),
                nil,
                12030,
                @"a",
                NSEventModifierFlagCommand | NSEventModifierFlagOption,
                true,
                true);
        AddItem(menu_4, @"Invert Selection", @selector(OnMenuInvertSelection:), nil, 12040, @"", 0, true, true);
        NSMenuItem *const item = AddItem(main_menu, @"Edit", nil, nil, 0, @"", 0, false, true);
        item.submenu = menu_4;
    }
    {
        NSMenu *const menu_5 = [[NSMenu alloc] initWithTitle:Loc(@"View")];
        AddItem(menu_5,
                @"Swap Panels",
                @selector(OnSwapPanels:),
                nil,
                13020,
                @"u",
                NSEventModifierFlagCommand,
                false,
                true);
        AddItem(menu_5,
                @"Sync Panels",
                @selector(OnSyncPanels:),
                nil,
                13030,
                @"u",
                NSEventModifierFlagCommand | NSEventModifierFlagOption,
                false,
                true);
        AddItem(
            menu_5, @"Refresh", @selector(OnRefreshPanel:), nil, 13040, @"r", NSEventModifierFlagCommand, false, true);
        [menu_5 addItem:NSMenuItem.separatorItem];
        {
            NSMenu *const menu_6 = [[NSMenu alloc] initWithTitle:Loc(@"View Mode")];
            AddItem(menu_6, @"1", @selector(onToggleViewLayout1:), nil, 13050, @"", 0, false, true);
            AddItem(menu_6, @"2", @selector(onToggleViewLayout2:), nil, 13051, @"", 0, false, true);
            AddItem(menu_6, @"3", @selector(onToggleViewLayout3:), nil, 13052, @"", 0, false, true);
            AddItem(menu_6, @"4", @selector(onToggleViewLayout4:), nil, 13053, @"", 0, false, true);
            AddItem(menu_6, @"5", @selector(onToggleViewLayout5:), nil, 13054, @"", 0, false, true);
            AddItem(menu_6, @"6", @selector(onToggleViewLayout6:), nil, 13055, @"", 0, false, true);
            AddItem(menu_6, @"7", @selector(onToggleViewLayout7:), nil, 13056, @"", 0, false, true);
            AddItem(menu_6, @"8", @selector(onToggleViewLayout8:), nil, 13057, @"", 0, false, true);
            AddItem(menu_6, @"9", @selector(onToggleViewLayout9:), nil, 13058, @"", 0, false, true);
            AddItem(menu_6, @"10", @selector(onToggleViewLayout10:), nil, 13059, @"", 0, false, true);
            NSMenuItem *const item = AddItem(menu_5, @"View Mode", nil, nil, 0, @"", 0, false, true);
            item.submenu = menu_6;
        }
        {
            NSMenu *const menu_7 = [[NSMenu alloc] initWithTitle:Loc(@"Sorting")];
            AddItem(menu_7, @"Sort by Name", @selector(ToggleSortByName:), nil, 13090, @"", 0, false, true);
            AddItem(menu_7, @"Sort by Extension", @selector(ToggleSortByExt:), nil, 13100, @"", 0, false, true);
            AddItem(menu_7, @"Sort by Modified Time", @selector(ToggleSortByMTime:), nil, 13110, @"", 0, false, true);
            AddItem(menu_7, @"Sort by Size", @selector(ToggleSortBySize:), nil, 13120, @"", 0, false, true);
            AddItem(menu_7, @"Sort by Creation Time", @selector(ToggleSortByBTime:), nil, 13130, @"", 0, false, true);
            AddItem(menu_7, @"Sort by Added Time", @selector(ToggleSortByAddTime:), nil, 13131, @"", 0, false, true);
            AddItem(menu_7, @"Sort by Accessed Time", @selector(ToggleSortByATime:), nil, 13132, @"", 0, false, true);
            [menu_7 addItem:NSMenuItem.separatorItem];
            AddItem(menu_7,
                    @"Separate Folders from Files",
                    @selector(ToggleSeparateFoldersFromFiles:),
                    nil,
                    13150,
                    @"",
                    0,
                    false,
                    true);
            AddItem(menu_7,
                    @"Extensionless Folders",
                    @selector(ToggleExtensionlessFolders:),
                    nil,
                    13270,
                    @"",
                    0,
                    false,
                    true);
            [menu_7 addItem:NSMenuItem.separatorItem];
            AddItem(
                menu_7, @"Natural Comparison", @selector(onToggleNaturalCollation:), nil, 13161, @"", 0, false, true);
            AddItem(menu_7,
                    @"Case-Insensitive Comparison",
                    @selector(onToggleCaseInsensitiveCollation:),
                    nil,
                    13162,
                    @"",
                    0,
                    false,
                    true);
            AddItem(menu_7,
                    @"Case-Sensitive Comparison",
                    @selector(onToggleCaseSensitiveCollation:),
                    nil,
                    13163,
                    @"",
                    0,
                    false,
                    true);
            NSMenuItem *const item = AddItem(menu_5, @"Sorting", nil, nil, 0, @"", 0, false, true);
            item.submenu = menu_7;
        }
        AddItem(menu_5,
                @"Show Hidden Files",
                @selector(ToggleViewHiddenFiles:),
                nil,
                13140,
                @".",
                NSEventModifierFlagCommand | NSEventModifierFlagShift,
                false,
                true);
        AddItem(menu_5,
                @"Flat View",
                @selector(onToggleFlatView:),
                nil,
                13181,
                @"b",
                NSEventModifierFlagCommand | NSEventModifierFlagOption,
                false,
                true);
        [menu_5 addItem:NSMenuItem.separatorItem];
        AddItem(menu_5, @"Show/Hide Tab Bar", @selector(OnShowTabs:), nil, 13179, @"", 0, false, true);
        AddItem(menu_5, @"Show/Hide Toolbar", @selector(OnShowToolbar:), nil, 13180, @"", 0, false, true);
        AddItem(menu_5,
                @"Show Terminal",
                @selector(OnShowTerminalInOppositePanel:),
                nil,
                13195,
                @"o",
                NSEventModifierFlagCommand | NSEventModifierFlagOption,
                false,
                true);
        AddItem(menu_5,
                @"Sync Terminal Folder with Panel",
                @selector(OnSyncTerminalInOppositePanelWithPanel:),
                nil,
                13196,
                @"s",
                NSEventModifierFlagCommand | NSEventModifierFlagOption,
                false,
                true);
        AddItem(menu_5,
                @"Show File Collector",
                @selector(OnShowFileCollectorInOppositePanel:),
                nil,
                13197,
                @"B",
                NSEventModifierFlagCommand | NSEventModifierFlagShift,
                false,
                true);
        NSMenuItem *const item = AddItem(main_menu, @"View", nil, nil, 0, @"", 0, false, true);
        item.submenu = menu_5;
    }
    {
        NSMenu *const menu_8 = [[NSMenu alloc] initWithTitle:Loc(@"Go")];
        AddItem(
            menu_8, @"Left Panel...", @selector(onLeftPanelGoToButtonAction:), nil, 14260, @"\uf704", 0, false, true);
        AddItem(
            menu_8, @"Right Panel...", @selector(onRightPanelGoToButtonAction:), nil, 14270, @"\uf705", 0, false, true);
        [menu_8 addItem:NSMenuItem.separatorItem];
        AddItem(menu_8, @"Back", @selector(OnGoBack:), nil, 14000, @"[", NSEventModifierFlagCommand, false, true);
        AddItem(menu_8, @"Forward", @selector(OnGoForward:), nil, 14010, @"]", NSEventModifierFlagCommand, false, true);
        AddItem(menu_8,
                @"Enclosing Folder",
                @selector(OnGoToUpperDirectory:),
                nil,
                14020,
                @"\uf700",
                NSEventModifierFlagCommand,
                false,
                true);
        AddItem(menu_8,
                @"Into Folder",
                @selector(OnGoIntoDirectory:),
                nil,
                14030,
                @"\uf701",
                NSEventModifierFlagCommand,
                false,
                true);
        AddItem(menu_8,
                @"Follow Symlink",
                @selector(onFollowSymlink:),
                nil,
                14300,
                @"\uf703",
                NSEventModifierFlagCommand,
                false,
                true);
        [menu_8 addItem:NSMenuItem.separatorItem];
        AddItem(menu_8,
                @"Documents",
                @selector(OnGoToDocuments:),
                nil,
                14040,
                @"O",
                NSEventModifierFlagCommand,
                false,
                true);
        AddItem(
            menu_8, @"Desktop", @selector(OnGoToDesktop:), nil, 14050, @"D", NSEventModifierFlagCommand, false, true);
        AddItem(menu_8,
                @"Downloads",
                @selector(OnGoToDownloads:),
                nil,
                14060,
                @"l",
                NSEventModifierFlagCommand | NSEventModifierFlagOption,
                false,
                true);
        AddItem(menu_8, @"Home", @selector(OnGoToHome:), nil, 14070, @"H", NSEventModifierFlagCommand, false, true);
        AddItem(menu_8, @"Trash", @selector(OnGoToTrash:), nil, 14255, @"", 0, false, true);
        AddItem(menu_8, @"Library", @selector(OnGoToLibrary:), nil, 14080, @"", 0, false, true);
        AddItem(menu_8,
                @"Applications",
                @selector(OnGoToApplications:),
                nil,
                14090,
                @"A",
                NSEventModifierFlagCommand,
                false,
                true);
        AddItem(menu_8,
                @"Utilities",
                @selector(OnGoToUtilities:),
                nil,
                14100,
                @"U",
                NSEventModifierFlagCommand,
                false,
                true);
        AddItem(menu_8, @"Root", @selector(OnGoToRoot:), nil, 14150, @"", 0, false, true);
        AddItem(menu_8,
                @"Processes List",
                @selector(OnGoToProcessesList:),
                nil,
                14120,
                @"p",
                NSEventModifierFlagCommand | NSEventModifierFlagOption,
                false,
                true);
        [menu_8 addItem:NSMenuItem.separatorItem];
        {
            NSMenu *const menu_9 = [[NSMenu alloc] initWithTitle:Loc(@"Favorites")];
            [menu_9 addItem:NSMenuItem.separatorItem];
            AddItem(menu_9,
                    @"Manage Favorites...",
                    @selector(onMainMenuPerformShowFavorites:),
                    nil,
                    14210,
                    @"",
                    0,
                    false,
                    true);
            NSMenuItem *const item = AddItem(menu_8, @"Favorites", nil, nil, 0, @"", 0, false, true);
            item.submenu = menu_9;
        }
        {
            NSMenu *const menu_10 = [[NSMenu alloc] initWithTitle:Loc(@"Frequently Visited")];
            [menu_10 addItem:NSMenuItem.separatorItem];
            AddItem(menu_10, @"Clear Menu", nil, nil, 14220, @"", 0, false, true);
            NSMenuItem *const item = AddItem(menu_8, @"Frequently Visited", nil, nil, 0, @"", 0, false, true);
            item.submenu = menu_10;
        }
        {
            NSMenu *const menu_11 = [[NSMenu alloc] initWithTitle:Loc(@"Recently Closed")];
            refs.recently_closed_menu = menu_11;
            AddItem(menu_11, @"Restore Closed Tab", nil, nil, 14290, @"", 0, false, true);
            [menu_11 addItem:NSMenuItem.separatorItem];
            NSMenuItem *const item = AddItem(menu_8, @"Recently Closed", nil, nil, 0, @"", 0, false, true);
            item.submenu = menu_11;
        }
        [menu_8 addItem:NSMenuItem.separatorItem];
        {
            NSMenu *const menu_12 = [[NSMenu alloc] initWithTitle:Loc(@"Quick Lists")];
            AddItem(menu_12, @"Parent Folders", @selector(OnGoToQuickListsParents:), nil, 14160, @"", 0, false, true);
            AddItem(menu_12, @"History", @selector(OnGoToQuickListsHistory:), nil, 14170, @"", 0, false, true);
            AddItem(menu_12, @"Favorites", @selector(OnGoToQuickListsFavorites:), nil, 14180, @"", 0, false, true);
            AddItem(menu_12, @"Volumes", @selector(OnGoToQuickListsVolumes:), nil, 14190, @"", 0, false, true);
            AddItem(menu_12, @"Connections", @selector(OnGoToQuickListsConnections:), nil, 14200, @"", 0, false, true);
            AddItem(menu_12, @"Tags", @selector(OnGoToQuickListsTags:), nil, 14310, @"", 0, false, true);
            NSMenuItem *const item = AddItem(menu_8, @"Quick Lists", nil, nil, 0, @"", 0, false, true);
            item.submenu = menu_12;
        }
        [menu_8 addItem:NSMenuItem.separatorItem];
        AddItem(menu_8,
                @"Go To Folder...",
                @selector(OnGoToFolder:),
                nil,
                14110,
                @"G",
                NSEventModifierFlagCommand,
                false,
                true);
        AddItem(menu_8, @"Command Palette...", @selector(onShowGoToPalette:), nil, 14320, @"", 0, false, true);
        {
            NSMenu *const menu_13 = [[NSMenu alloc] initWithTitle:Loc(@"Connect To")];
            AddItem(menu_13, @"FTP Server...", @selector(OnGoToFTP:), nil, 14130, @"", 0, false, true);
            AddItem(menu_13, @"SFTP Server...", @selector(OnGoToSFTP:), nil, 14140, @"", 0, false, true);
            AddItem(menu_13, @"WebDAV Server...", @selector(onGoToWebDAV:), nil, 14280, @"", 0, false, true);
            AddItem(menu_13, @"Network Share...", @selector(OnGoToNetworkShare:), nil, 14230, @"", 0, false, true);
            [menu_13 addItem:NSMenuItem.separatorItem];
            AddItem(menu_13,
                    @"Manage Connections...",
                    @selector(OnConnectToNetworkServer:),
                    nil,
                    14240,
                    @"",
                    0,
                    false,
                    true);
            [menu_13 addItem:NSMenuItem.separatorItem];
            AddItem(menu_13, @"Recent Connections", nil, nil, 0, @"", 0, false, false);
            NSMenuItem *const item = AddItem(menu_8, @"Connect To", nil, nil, 0, @"", 0, false, true);
            item.submenu = menu_13;
        }
        NSMenuItem *const item = AddItem(main_menu, @"Go", nil, nil, 0, @"", 0, false, true);
        item.submenu = menu_8;
    }
    {
        NSMenu *const menu_14 = [[NSMenu alloc] initWithTitle:Loc(@"Command")];
        AddItem(menu_14, @"Command Palette...", @selector(onShowCommandPalette:), nil, 15250, @"", 0, false, true);
        AddItem(menu_14,
                @"Command Palette for Panel Folder...",
                @selector(onShowPanelFolderPalette:),
                nil,
                15251,
                @"",
                0,
                false,
                true);
        [menu_14 addItem:NSMenuItem.separatorItem];
        AddItem(menu_14,
                @"Brief System Overview",
                @selector(OnBriefSystemOverviewCommand:),
                nil,
                15000,
                @"l",
                NSEventModifierFlagCommand,
                false,
                true);
        AddItem(menu_14,
                @"Detailed Volume Information",
                @selector(OnDetailedVolumeInformation:),
                nil,
                15010,
                @"",
                0,
                false,
                true);
        AddItem(menu_14,
                @"File Attributes",
                @selector(OnFileAttributes:),
                nil,
                15020,
                @"a",
                NSEventModifierFlagControl,
                false,
                true);
        AddItem(menu_14,
                @"Open Extended Attributes",
                @selector(OnOpenExtendedAttributes:),
                nil,
                15230,
                @"",
                0,
                false,
                true);
        [menu_14 addItem:NSMenuItem.separatorItem];
        AddItem(menu_14,
                @"Copy Item Name",
                @selector(OnCopyCurrentFileName:),
                nil,
                15030,
                @"C",
                NSEventModifierFlagCommand,
                false,
                true);
        AddItem(menu_14,
                @"Copy Item Path",
                @selector(OnCopyCurrentFilePath:),
                nil,
                15040,
                @"c",
                NSEventModifierFlagCommand | NSEventModifierFlagOption,
                false,
                true);
        AddItem(
            menu_14, @"Copy Item Directory", @selector(OnCopyCurrentFileDirectory:), nil, 15240, @"", 0, false, true);
        AddItem(menu_14,
                @"Select by Mask...",
                @selector(OnSelectByMask:),
                nil,
                15050,
                @"=",
                NSEventModifierFlagCommand,
                false,
                true);
        AddItem(menu_14, @"Select by Extension", @selector(OnQuickSelectByExtension:), nil, 15051, @"", 0, true, true);
        AddItem(menu_14,
                @"Deselect by Mask...",
                @selector(OnDeselectByMask:),
                nil,
                15060,
                @"-",
                NSEventModifierFlagCommand,
                false,
                true);
        AddItem(
            menu_14, @"Deselect by Extension", @selector(OnQuickDeselectByExtension:), nil, 15061, @"", 0, true, true);
        [menu_14 addItem:NSMenuItem.separatorItem];
        AddItem(menu_14,
                @"Preview",
                @selector(OnFileViewCommand:),
                nil,
                15070,
                @"y",
                NSEventModifierFlagCommand,
                false,
                true);
        AddItem(menu_14,
                @"Internal Viewer",
                @selector(OnFileInternalBigViewCommand:),
                nil,
                15080,
                @"\uf706",
                0,
                false,
                true);
        AddItem(menu_14, @"External Editor", @selector(OnOpenWithExternalEditor:), nil, 15081, @"", 0, false, true);
        [menu_14 addItem:NSMenuItem.separatorItem];
        AddItem(menu_14, @"Eject Volume", @selector(OnEjectVolume:), nil, 15090, @"", 0, false, true);
        AddItem(menu_14, @"Batch Rename...", @selector(OnBatchRename:), nil, 15220, @"", 0, false, true);
        AddItem(menu_14,
                @"Synchronize Folders\u2026",
                @selector(OnCompareFoldersInDetail:),
                nil,
                12070,
                @"",
                0,
                false,
                true);
        AddItem(menu_14, @"Copy To...", @selector(OnFileCopyCommand:), nil, 15110, @"\uf708", 0, false, true);
        AddItem(menu_14,
                @"Copy As...",
                @selector(OnFileCopyAsCommand:),
                nil,
                15120,
                @"\uf708",
                NSEventModifierFlagShift,
                true,
                true);
        AddItem(
            menu_14, @"Rename/Move To...", @selector(OnFileRenameMoveCommand:), nil, 15130, @"\uf709", 0, false, true);
        AddItem(menu_14,
                @"Rename/Move As...",
                @selector(OnFileRenameMoveAsCommand:),
                nil,
                15140,
                @"\uf709",
                NSEventModifierFlagShift,
                true,
                true);
        AddItem(menu_14, @"Rename In Place", @selector(OnRenameFileInPlace:), nil, 15141, @"", 0, false, true);
        AddItem(menu_14,
                @"Create Directory...",
                @selector(OnCreateDirectoryCommand:),
                nil,
                15150,
                @"\uf70a",
                0,
                false,
                true);
        AddItem(menu_14,
                @"Create Directory In Opposite Panel...",
                @selector(OnCreateDirectoryInOppositePanel:),
                nil,
                15151,
                @"\uf70a",
                NSEventModifierFlagShift,
                true,
                true);
        AddItem(menu_14, @"Move To Trash", @selector(OnMoveToTrash:), nil, 15160, @"", 0, false, true);
        AddItem(menu_14, @"Put Back", @selector(OnPutBack:), nil, 15165, @"", 0, false, true);
        [menu_14 addItem:NSMenuItem.separatorItem];
        AddItem(menu_14, @"Delete...", @selector(OnDeleteCommand:), nil, 15170, @"\uf70b", 0, false, true);
        AddItem(menu_14,
                @"Delete Permanently...",
                @selector(OnDeletePermanentlyCommand:),
                nil,
                15180,
                @"\uf70b",
                NSEventModifierFlagShift,
                true,
                true);
        AddItem(menu_14, @"Compress...", @selector(onCompressItemsHere:), nil, 15100, @"", 0, false, true);
        AddItem(menu_14, @"Compress To...", @selector(onCompressItems:), nil, 15101, @"", 0, true, true);
        {
            NSMenu *const menu_15 = [[NSMenu alloc] initWithTitle:Loc(@"Links")];
            AddItem(menu_15, @"Create Hard Link", @selector(OnCreateHardLinkCommand:), nil, 15200, @"", 0, false, true);
            AddItem(menu_15,
                    @"Create Symbolic Link",
                    @selector(OnCreateSymbolicLinkCommand:),
                    nil,
                    15190,
                    @"",
                    0,
                    false,
                    true);
            AddItem(
                menu_15, @"Edit Symbolic Link", @selector(OnEditSymbolicLinkCommand:), nil, 15210, @"", 0, false, true);
            NSMenuItem *const item = AddItem(menu_14, @"Links", nil, nil, 0, @"", 0, false, true);
            item.submenu = menu_15;
        }
        {
            NSMenu *const menu_16 = [[NSMenu alloc] initWithTitle:Loc(@"Tools")];
            refs.tools_menu = menu_16;
            NSMenuItem *const item = AddItem(menu_14, @"Tools", nil, nil, 0, @"", 0, false, true);
            item.submenu = menu_16;
        }
        NSMenuItem *const item = AddItem(main_menu, @"Command", nil, nil, 0, @"", 0, false, true);
        item.submenu = menu_14;
    }
    {
        NSMenu *const menu_17 = [[NSMenu alloc] initWithTitle:Loc(@"Window")];
        refs.windows_menu = menu_17;
        AddItem(menu_17,
                @"Minimize",
                @selector(performMiniaturize:),
                nil,
                16000,
                @"m",
                NSEventModifierFlagCommand,
                false,
                true);
        AddItem(menu_17,
                @"Enter Full Screen",
                @selector(toggleFullScreen:),
                nil,
                16010,
                @"f",
                NSEventModifierFlagCommand | NSEventModifierFlagControl,
                false,
                true);
        AddItem(menu_17, @"Zoom", @selector(performZoom:), nil, 16020, @"", 0, false, true);
        [menu_17 addItem:NSMenuItem.separatorItem];
        AddItem(menu_17,
                @"Show Previous Tab",
                @selector(OnWindowShowPreviousTab:),
                nil,
                16040,
                @"",
                NSEventModifierFlagShift | NSEventModifierFlagControl,
                false,
                true);
        AddItem(menu_17,
                @"Show Next Tab",
                @selector(OnWindowShowNextTab:),
                nil,
                16050,
                @"",
                NSEventModifierFlagControl,
                false,
                true);
        [menu_17 addItem:NSMenuItem.separatorItem];
        AddItem(menu_17, @"Bring All to Front", @selector(arrangeInFront:), nil, 16030, @"", 0, false, true);
        NSMenuItem *const item = AddItem(main_menu, @"Window", nil, nil, 0, @"", 0, false, true);
        item.submenu = menu_17;
    }
    {
        NSMenu *const menu_18 = [[NSMenu alloc] initWithTitle:Loc(@"Help")];
        refs.help_menu = menu_18;
        AddItem(menu_18,
                @"NC Fork Help",
                @selector(OnShowHelp:),
                nil,
                17000,
                @"?",
                NSEventModifierFlagCommand,
                false,
                true);
        AddItem(menu_18,
                @"Visit the Forum",
                @selector(onMainMenuPerformGoToProductForum:),
                nil,
                17010,
                @"",
                0,
                false,
                true);
        {
            NSMenu *const menu_19 = [[NSMenu alloc] initWithTitle:Loc(@"Debug")];
            AddItem(menu_19, @"Show Logs...", @selector(onMainMenuShowLogs:), nil, 0, @"", 0, false, true);
            NSMenuItem *const item = AddItem(menu_18, @"Debug", nil, nil, 17020, @"", 0, false, true);
            item.submenu = menu_19;
        }
        NSMenuItem *const item = AddItem(main_menu, @"Help", nil, nil, 0, @"", 0, false, true);
        item.submenu = menu_18;
    }
    return refs;
}

#pragma clang diagnostic pop

int RunApplication()
{
    @autoreleasepool {
        NSApplication *const app = [Application sharedApplication];
        NCAppDelegate *const delegate = [[NCAppDelegate alloc] init];
        app.delegate = delegate;

        const MainMenuRefs refs = BuildMainMenu(app, delegate);
        app.mainMenu = refs.main_menu;
        app.servicesMenu = refs.services_menu;
        app.windowsMenu = refs.windows_menu;
        app.helpMenu = refs.help_menu;
        [delegate attachMainMenuRefsWithRecentlyClosedMenu:refs.recently_closed_menu toolsMenu:refs.tools_menu];

        [app run];
    }
    return 0;
}

} // namespace nc::bootstrap
