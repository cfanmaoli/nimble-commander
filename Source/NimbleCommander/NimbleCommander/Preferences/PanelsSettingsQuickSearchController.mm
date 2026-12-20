// Copyright (C) 2013-2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#include "PreferencesWindowPanelsTabInternal.h"
#include <Config/Config.h>

using namespace nc::prefs::panels;

@implementation NCSettingsPanelsQuickSearchController {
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
    return @"PanelsQuickSearch";
}

- (NSImage *)toolbarItemImage
{
    return [NSImage imageNamed:@"preferences.toolbar.panels"];
}

- (NSString *)toolbarItemLabel
{
    return Loc(@"Quick Search", "Panels preferences: Quick Search page title");
}

- (void)loadView
{
    m_Bindings = [[NCSettingsBindBag alloc] initWithConfig:m_Services->global_config];
    NCSettingsFormView *const form = [[NCSettingsFormView alloc] initWithInitialWidth:560.0];

    // Section 1: Behaviour
    NSPopUpButton *const key_popup = MakePopUp(170.0);
    [key_popup addItemWithTitle:@"⌥"];
    [key_popup addItemWithTitle:@"⌃⌥"];
    [key_popup addItemWithTitle:@"⇧⌥"];
    [key_popup addItemWithTitle:Loc(@"No modifiers", "Panels preferences: quick search no modifiers")];
    [key_popup addItemWithTitle:Loc(@"Disabled", "Panels preferences: quick search disabled")];
    [m_Bindings bindPopUp:key_popup toIntIndexKey:"filePanel.quickSearch.keyOption"];

    NSPopUpButton *const filter_popup = MakePopUp(210.0);
    AddTaggedItem(filter_popup, Loc(@"Show all items", "Panels preferences: quick search show all"), 0);
    AddTaggedItem(
        filter_popup, Loc(@"Show only matching items", "Panels preferences: quick search show matching only"), 1);
    // softFiltering == true means "Show all items" (tag 0), so inverted = true.
    [m_Bindings bindPopUp:filter_popup toBoolTagKey:"filePanel.quickSearch.softFiltering" inverted:true onChange:{}];

    NSSwitch *const typing_switch = [[NSSwitch alloc] initWithFrame:NSZeroRect];
    [m_Bindings bindSwitch:typing_switch toBoolKey:"filePanel.quickSearch.typingView"];

    NCSettingsCard *const behaviour_card = [[NCSettingsCard alloc] initWithFrame:NSZeroRect];
    [behaviour_card addRows:@[
        [NCSettingsRow rowWithTitle:Loc(@"Key modifier", "Panels preferences: quick search key modifier")
                           subtitle:nil
                       trailingView:key_popup],
        [NCSettingsRow rowWithTitle:Loc(@"When searching", "Panels preferences: quick search filtering mode")
                           subtitle:nil
                       trailingView:filter_popup],
        [NCSettingsRow rowWithTitle:Loc(@"Display the query", "Panels preferences: quick search display query")
                           subtitle:nil
                       trailingView:typing_switch],
    ]];
    [form addSectionWithTitle:Loc(@"Quick Search", "Panels preferences: quick search section")
                         card:behaviour_card
                       footer:nil];

    // Section 2: Matching
    NSPopUpButton *const where_popup = MakePopUp(190.0);
    AddTaggedItem(where_popup, Loc(@"Fuzzy", "Panels preferences: quick search fuzzy"), 4);
    AddTaggedItem(where_popup, Loc(@"Regex", "Panels preferences: quick search regex"), 5);
    AddTaggedItem(where_popup, Loc(@"Anywhere", "Panels preferences: quick search anywhere"), 0);
    AddTaggedItem(where_popup, Loc(@"Beginning", "Panels preferences: quick search beginning"), 1);
    AddTaggedItem(where_popup, Loc(@"Ending", "Panels preferences: quick search ending"), 2);
    AddTaggedItem(where_popup, Loc(@"Beginning or ending", "Panels preferences: quick search beginning or ending"), 3);
    [m_Bindings bindPopUp:where_popup toIntTagKey:"filePanel.quickSearch.whereToFind"];

    NSTextField *const ignore_field = MakeTextField(190.0, @"");
    [m_Bindings bindTextField:ignore_field toStringKey:"filePanel.quickSearch.ignoreCharacters" continuous:false];

    NCSettingsCard *const matching_card = [[NCSettingsCard alloc] initWithFrame:NSZeroRect];
    [matching_card addRows:@[
        [NCSettingsRow rowWithTitle:Loc(@"Where to search", "Panels preferences: quick search where to search")
                           subtitle:nil
                       trailingView:where_popup],
        [NCSettingsRow rowWithTitle:Loc(@"Ignore characters", "Panels preferences: quick search ignore characters")
                           subtitle:nil
                       trailingView:ignore_field],
    ]];
    [form addSectionWithTitle:Loc(@"Matching", "Panels preferences: quick search matching section")
                         card:matching_card
                       footer:nil];

    self.view = form;
}

@end
