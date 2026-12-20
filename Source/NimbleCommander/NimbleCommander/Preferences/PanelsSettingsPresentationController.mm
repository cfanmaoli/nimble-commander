// Copyright (C) 2013-2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#include "PreferencesWindowPanelsTabInternal.h"
#include <Config/Config.h>
#include <Utility/ByteCountFormatter.h>

using namespace nc::prefs::panels;

@implementation NCSettingsPanelsPresentationController {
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
    return @"PanelsPresentation";
}

- (NSImage *)toolbarItemImage
{
    return [NSImage imageNamed:@"preferences.toolbar.panels"];
}

- (NSString *)toolbarItemLabel
{
    return Loc(@"Presentation", "Panels preferences: Presentation page title");
}

- (void)loadView
{
    m_Bindings = [[NCSettingsBindBag alloc] initWithConfig:m_Services->global_config];
    NCSettingsFormView *const form = [[NCSettingsFormView alloc] initWithInitialWidth:560.0];

    // Section 1: Directory Listing
    NSSwitch *const localized_switch = [[NSSwitch alloc] initWithFrame:NSZeroRect];
    [m_Bindings bindSwitch:localized_switch toBoolKey:"filePanel.general.showLocalizedFilenames"];

    NSSwitch *const dotdot_switch = [[NSSwitch alloc] initWithFrame:NSZeroRect];
    [m_Bindings bindSwitch:dotdot_switch toBoolKey:"filePanel.general.showDotDotEntry"];

    NSPopUpButton *const trim_popup = MakePopUp(150.0);
    AddTaggedItem(trim_popup, Loc(@"Beginning", "Panels preferences: trim filenames at beginning"), 0);
    AddTaggedItem(trim_popup, Loc(@"Middle", "Panels preferences: trim filenames in middle"), 1);
    AddTaggedItem(trim_popup, Loc(@"End", "Panels preferences: trim filenames at end"), 2);
    [m_Bindings bindPopUp:trim_popup toIntTagKey:"filePanel.presentation.filenamesTrimmingMode"];

    NCSettingsCard *const listing_card = [[NCSettingsCard alloc] initWithFrame:NSZeroRect];
    [listing_card addRows:@[
        [NCSettingsRow rowWithTitle:Loc(@"Show localized filenames", "Panels preferences: localized filenames")
                           subtitle:nil
                       trailingView:localized_switch],
        [NCSettingsRow rowWithTitle:Loc(@"Show “..” entry in directory listing", "Panels preferences: show dotdot")
                           subtitle:nil
                       trailingView:dotdot_switch],
        [NCSettingsRow rowWithTitle:Loc(@"Trim filenames at the", "Panels preferences: filename trimming mode")
                           subtitle:nil
                       trailingView:trim_popup],
    ]];
    [form addSectionWithTitle:Loc(@"Directory listing", "Panels preferences: directory listing section")
                         card:listing_card
                       footer:nil];

    // Section 2: Sizes
    constexpr uint64_t magic_size = 2597065;
    NSPopUpButton *const file_size_popup = MakePopUp(180.0);
    for( NSInteger tag : {1, 2} ) {
        NSString *const sample =
            ByteCountFormatter::Instance().ToNSString(magic_size, static_cast<ByteCountFormatter::Type>(tag));
        AddTaggedItem(file_size_popup, sample, tag);
    }
    [m_Bindings bindPopUp:file_size_popup toIntTagKey:"filePanel.general.fileSizeFormat"];

    NSPopUpButton *const sel_size_popup = MakePopUp(180.0);
    for( NSInteger tag : {0, 1, 2, 3} ) {
        NSString *const sample =
            ByteCountFormatter::Instance().ToNSString(magic_size, static_cast<ByteCountFormatter::Type>(tag));
        AddTaggedItem(sel_size_popup, sample, tag);
    }
    [m_Bindings bindPopUp:sel_size_popup toIntTagKey:"filePanel.general.selectionSizeFormat"];

    NCSettingsCard *const sizes_card = [[NCSettingsCard alloc] initWithFrame:NSZeroRect];
    [sizes_card addRows:@[
        [NCSettingsRow rowWithTitle:Loc(@"File size format", "Panels preferences: file size format")
                           subtitle:nil
                       trailingView:file_size_popup],
        [NCSettingsRow rowWithTitle:Loc(@"Selection size format", "Panels preferences: selection size format")
                           subtitle:nil
                       trailingView:sel_size_popup],
    ]];
    [form addSectionWithTitle:Loc(@"Size Formatting", "Panels preferences: sizes section") card:sizes_card footer:nil];

    // Section 3: Folder Change Menu
    NSSwitch *const other_windows_switch = [[NSSwitch alloc] initWithFrame:NSZeroRect];
    [m_Bindings bindSwitch:other_windows_switch toBoolKey:"filePanel.general.appendOtherWindowsPathsToGoToMenu"];

    NSTextField *const max_net_field = MakeTextField(70.0, @"5");
    [m_Bindings bindTextField:max_net_field
                     toIntKey:"filePanel.general.maximumNetworkConnectionsInGoToMenu"
                          min:0
                          max:100];

    NSSwitch *const show_net_switch = [[NSSwitch alloc] initWithFrame:NSZeroRect];
    __weak NSTextField *weak_max_net = max_net_field;
    [m_Bindings bindSwitch:show_net_switch
                 toBoolKey:"filePanel.general.showNetworkConnectionsInGoToMenu"
                  onChange:[weak_max_net](bool _enabled) { weak_max_net.enabled = _enabled; }];

    NCSettingsCard *const goto_card = [[NCSettingsCard alloc] initWithFrame:NSZeroRect];
    [goto_card addRows:@[
        [NCSettingsRow rowWithTitle:Loc(@"Show other windows’ paths", "Panels preferences: show other windows paths")
                           subtitle:nil
                       trailingView:other_windows_switch],
        [NCSettingsRow rowWithTitle:Loc(@"Show network connections", "Panels preferences: show network connections")
                           subtitle:nil
                       trailingView:show_net_switch],
        [NCSettingsRow
            rowWithTitle:Loc(@"Maximum network connections", "Panels preferences: maximum network connections")
                subtitle:nil
            trailingView:max_net_field],
    ]];
    [form addSectionWithTitle:Loc(@"Folder change menu", "Panels preferences: folder change menu section")
                         card:goto_card
                       footer:nil];

    // Section 4: Preview
    NSPopUpButton *const quicklook_popup = MakePopUp(170.0);
    AddTaggedItem(quicklook_popup, Loc(@"Panel Overlay", "Panels preferences: quicklook overlay"), 0);
    AddTaggedItem(quicklook_popup, Loc(@"Floating Window", "Panels preferences: quicklook floating"), 1);
    [m_Bindings bindPopUp:quicklook_popup
             toBoolTagKey:"filePanel.presentation.showQuickLookAsFloatingPanel"
                 inverted:false
                 onChange:{}];

    NCSettingsCard *const preview_card = [[NCSettingsCard alloc] initWithFrame:NSZeroRect];
    [preview_card addRow:[NCSettingsRow rowWithTitle:Loc(@"Show Preview as a", "Panels preferences: quicklook mode")
                                            subtitle:nil
                                        trailingView:quicklook_popup]];
    [form addSectionWithTitle:Loc(@"Preview", "Panels preferences: preview section") card:preview_card footer:nil];

    self.view = form;
}

@end
