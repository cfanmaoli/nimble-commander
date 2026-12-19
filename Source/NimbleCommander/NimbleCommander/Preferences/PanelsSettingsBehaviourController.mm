// Copyright (C) 2013-2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#include "PreferencesWindowPanelsTabInternal.h"
#include "PreferencesWindowPanelsTabOperationsConcurrencySheet.h"
#include <Config/Config.h>

using namespace nc::prefs::panels;

@implementation NCSettingsPanelsBehaviourController {
    const nc::AppServices *m_Services;
    NCSettingsBindBag *m_Bindings;
}

- (instancetype)initWithServices:(const nc::AppServices &)_services
{
    self = [super initWithNibName:nil bundle:nil];
    if( self )
        m_Services = &_services;
    return self;
}

- (void)dealloc
{
    [m_Bindings unbindAll];
}

- (NSString *)identifier
{
    return @"PanelsBehaviour";
}

- (NSImage *)toolbarItemImage
{
    return [NSImage imageNamed:@"preferences.toolbar.panels"];
}

- (NSString *)toolbarItemLabel
{
    return Loc(@"Behaviour", "Panels preferences: Behaviour page title");
}

- (void)loadView
{
    m_Bindings = [[NCSettingsBindBag alloc] initWithConfig:m_Services->global_config];
    NCSettingsFormView *const form = [[NCSettingsFormView alloc] initWithInitialWidth:560.0];

    // Section 1: Initial Window
    NSSwitch *const restore_switch = [[NSSwitch alloc] initWithFrame:NSZeroRect];
    [m_Bindings bindSwitch:restore_switch toBoolKey:"filePanel.general.restoreLastWindowState"];

    NSTextField *const left_path = MakeTextField(230.0, @"~");
    [m_Bindings bindTextField:left_path toStringKey:"filePanel.general.initialLeftPanelPath" continuous:true];

    NSTextField *const right_path = MakeTextField(230.0, @"~");
    [m_Bindings bindTextField:right_path toStringKey:"filePanel.general.initialRightPanelPath" continuous:true];

    NCSettingsCard *const startup_card = [[NCSettingsCard alloc] initWithFrame:NSZeroRect];
    [startup_card addRows:@[
        [NCSettingsRow rowWithTitle:Loc(@"Restore last state", "Panels preferences: restore last state")
                           subtitle:nil
                       trailingView:restore_switch],
        [NCSettingsRow rowWithTitle:Loc(@"Default left panel path", "Panels preferences: default left path")
                           subtitle:nil
                       trailingView:left_path],
        [NCSettingsRow rowWithTitle:Loc(@"Default right panel path", "Panels preferences: default right path")
                           subtitle:nil
                       trailingView:right_path],
    ]];
    [form addSectionWithTitle:Loc(@"Initial window", "Panels preferences: initial window section")
                         card:startup_card
                       footer:nil];

    // Section 2: File Operations
    NSPopUpButton *const verify_popup = MakePopUp(160.0);
    AddTaggedItem(verify_popup, Loc(@"Always", "Panels preferences: verify checksum always"), 2);
    AddTaggedItem(verify_popup, Loc(@"When moving", "Panels preferences: verify checksum when moving"), 1);
    AddTaggedItem(verify_popup, Loc(@"Never", "Panels preferences: verify checksum never"), 0);
    [m_Bindings bindPopUp:verify_popup toIntTagKey:"filePanel.operations.defaultChecksumVerification"];

    NSPopUpButton *const concurrency_popup = MakePopUp(70.0);
    for( NSInteger n : {1, 2, 3, 4, 5, 10} )
        AddTaggedItem(concurrency_popup, [NSString stringWithFormat:@"%ld", static_cast<long>(n)], n);
    [m_Bindings bindPopUp:concurrency_popup toIntTagKey:"filePanel.operations.concurrencyPerWindow"];

    NSButton *const choose_ops_btn =
        [NSButton buttonWithTitle:Loc(@"Choose operations…", "Panels preferences: choose concurrency operations button")
                           target:self
                           action:@selector(onChooseOperationsConcurrency:)];

    NSStackView *const concurrency_group = [NSStackView stackViewWithViews:@[concurrency_popup, choose_ops_btn]];
    concurrency_group.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    concurrency_group.alignment = NSLayoutAttributeCenterY;
    concurrency_group.spacing = 8.0;

    NSSwitch *const drag_folders_switch = [[NSSwitch alloc] initWithFrame:NSZeroRect];
    [m_Bindings bindSwitch:drag_folders_switch toBoolKey:"filePanel.general.allowDraggingIntoFolders"];

    NSSwitch *const ignore_dirs_switch = [[NSSwitch alloc] initWithFrame:NSZeroRect];
    [m_Bindings bindSwitch:ignore_dirs_switch toBoolKey:"filePanel.general.ignoreDirectoriesOnSelectionWithMask"];

    NSSwitch *const deselect_switch = [[NSSwitch alloc] initWithFrame:NSZeroRect];
    [m_Bindings bindSwitch:deselect_switch toBoolKey:"filePanel.general.deselectItemsAfterFileOperations"];

    NCSettingsCard *const ops_card = [[NCSettingsCard alloc] initWithFrame:NSZeroRect];
    [ops_card addRows:@[
        [NCSettingsRow rowWithTitle:Loc(@"Verify copied files", "Panels preferences: verify copied files")
                           subtitle:nil
                       trailingView:verify_popup],
        [NCSettingsRow
            rowWithTitle:Loc(@"Simultaneous file operations per window", "Panels preferences: concurrency limit")
                subtitle:nil
            trailingView:concurrency_group],
        [NCSettingsRow rowWithTitle:Loc(@"Allow dragging and dropping into folders",
                                        "Panels preferences: drag and drop into folders")
                           subtitle:nil
                       trailingView:drag_folders_switch],
        [NCSettingsRow rowWithTitle:Loc(@"Ignore directories when selecting by mask",
                                        "Panels preferences: ignore dirs on mask selection")
                           subtitle:nil
                       trailingView:ignore_dirs_switch],
        [NCSettingsRow rowWithTitle:Loc(@"Deselect items after file operations",
                                        "Panels preferences: deselect items after file operations")
                           subtitle:nil
                       trailingView:deselect_switch],
    ]];
    [form addSectionWithTitle:Loc(@"File Operations", "Panels preferences: file operations section")
                         card:ops_card
                       footer:nil];

    // Section 3: Notifications
    NSSwitch *const show_active_switch = [[NSSwitch alloc] initWithFrame:NSZeroRect];
    [m_Bindings bindSwitch:show_active_switch toBoolKey:"general.notifications.showWhenActive"];

    NSPopUpButton *const min_time_popup = MakePopUp(150.0);
    AddTaggedItem(min_time_popup, Loc(@"None", "Panels preferences: notifications min time none"), 0);
    AddTaggedItem(min_time_popup, Loc(@"5 seconds", "Panels preferences: notifications min time"), 5);
    AddTaggedItem(min_time_popup, Loc(@"10 seconds", "Panels preferences: notifications min time"), 10);
    AddTaggedItem(min_time_popup, Loc(@"30 seconds", "Panels preferences: notifications min time"), 30);
    AddTaggedItem(min_time_popup, Loc(@"1 minute", "Panels preferences: notifications min time"), 60);
    AddTaggedItem(min_time_popup, Loc(@"5 minutes", "Panels preferences: notifications min time"), 300);
    AddTaggedItem(min_time_popup, Loc(@"10 minutes", "Panels preferences: notifications min time"), 600);
    AddTaggedItem(min_time_popup, Loc(@"30 minutes", "Panels preferences: notifications min time"), 1800);
    [m_Bindings bindPopUp:min_time_popup toIntTagKey:"general.notifications.minElapsedOperationTime"];

    NCSettingsCard *const notif_card = [[NCSettingsCard alloc] initWithFrame:NSZeroRect];
    [notif_card addRows:@[
        [NCSettingsRow rowWithTitle:Loc(@"Show when NC is active", "Panels preferences: show notification when active")
                           subtitle:nil
                       trailingView:show_active_switch],
        [NCSettingsRow rowWithTitle:Loc(@"Minimum operation time", "Panels preferences: minimum operation time")
                           subtitle:nil
                       trailingView:min_time_popup],
    ]];
    [form addSectionWithTitle:Loc(@"Notifications", "Panels preferences: notifications section")
                         card:notif_card
                       footer:nil];

    self.view = form;
}

- (void)onChooseOperationsConcurrency:(id) [[maybe_unused]] _sender
{
    constexpr auto path = "filePanel.operations.concurrencyPerWindowDoesntApplyTo";
    const auto orig_list = m_Services->global_config.GetString(path);
    PreferencesWindowPanelsTabOperationsConcurrencySheet *const sheet =
        [[PreferencesWindowPanelsTabOperationsConcurrencySheet alloc] initWithConcurrencyExclusionList:orig_list];
    const auto *services = m_Services;
    [sheet beginSheetForWindow:self.view.window
             completionHandler:^(NSModalResponse rc) {
               if( rc != NSModalResponseOK )
                   return;
               services->global_config.Set(path, sheet.exclusionList);
             }];
}

@end
