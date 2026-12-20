// Copyright (C) 2013-2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#include "PreferencesWindowPanelsTabInternal.h"
#include <NimbleCommander/Bootstrap/AppDelegate.h>

@implementation PreferencesWindowPanelsTab {
    NSArray<NSViewController<PreferencesViewControllerProtocol> *> *m_Pages;
}

- (instancetype)init
{
    self = [super initWithNibName:nil bundle:nil];
    if( self ) {
        const auto &services = NCAppDelegate.me.services;
        m_Pages = @[
            [[NCSettingsPanelsBehaviourController alloc] initWithServices:services],
            [[NCSettingsPanelsLayoutsController alloc] initWithServices:services],
            [[NCSettingsPanelsPresentationController alloc] initWithServices:services],
            [[NCSettingsPanelsQuickSearchController alloc] initWithServices:services],
            [[NCSettingsPanelsTagsController alloc] initWithServices:services],
        ];
    }
    return self;
}

- (void)loadView
{
    self.view = [[NSView alloc] initWithFrame:NSZeroRect];
}

- (NSArray<NSViewController<PreferencesViewControllerProtocol> *> *)settingsPages
{
    return m_Pages;
}

- (NSString *)identifier
{
    return NSStringFromClass(self.class);
}

- (NSImage *)toolbarItemImage
{
    return [NSImage imageNamed:@"preferences.toolbar.panels"];
}

- (NSString *)toolbarItemLabel
{
    return NSLocalizedStringFromTable(@"Panels", @"Preferences", "General preferences tab title");
}

@end
