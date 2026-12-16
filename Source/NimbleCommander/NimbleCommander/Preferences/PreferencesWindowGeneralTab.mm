// Copyright (C) 2013-2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#include "PreferencesWindowGeneralTab.h"
#include "SettingsConfigBinder.h"
#include "SettingsModernUI.h"
#include "../Bootstrap/AppDelegate.h"
#include "../Bootstrap/Config.h"
#include "../Core/SandboxManager.h"
#include "../Core/SystemIntegration.h"
#include "../Core/UpstreamSettingsImport.h"
#include <Base/debug.h>

namespace {

NSString *Loc(NSString *_key, [[maybe_unused]] const char *_comment)
{
    return NSLocalizedStringFromTable(_key, @"Preferences", _comment);
}

void AddTaggedItem(NSPopUpButton *_popup, NSString *_title, NSInteger _tag)
{
    [_popup addItemWithTitle:_title];
    _popup.lastItem.tag = _tag;
}

} // namespace

@implementation PreferencesWindowGeneralTab {
    NCSettingsBindBag *m_Bindings;
    NSSwitch *m_FolderHandlerSwitch;
    NSSwitch *m_FileViewerSwitch;
}

- (instancetype)init
{
    return [super initWithNibName:nil bundle:nil];
}

- (void)dealloc
{
    [m_Bindings unbindAll];
}

- (void)loadView
{
    m_Bindings = [[NCSettingsBindBag alloc] initWithConfig:GlobalConfig()];

    const bool sandboxed = nc::base::AmISandboxed();
    NCSettingsFormView *const form = [[NCSettingsFormView alloc] initWithInitialWidth:560.0];

    // Section 1: System Integration
    NCSettingsCard *const integration_card = [[NCSettingsCard alloc] initWithFrame:NSZeroRect];

    if( !sandboxed ) {
        m_FolderHandlerSwitch = [[NSSwitch alloc] initWithFrame:NSZeroRect];
        m_FolderHandlerSwitch.target = self;
        m_FolderHandlerSwitch.action = @selector(onToggleFolderHandler:);
        [integration_card
            addRow:[NCSettingsRow
                       rowWithTitle:Loc(@"Open folders in NC Fork",
                                        "General preferences: default folder handler switch")
                           subtitle:Loc(@"Register as the default handler for folders (public.folder). Log out and "
                                        @"back in (or restart) for Launch Services to apply; desktop double-clicks "
                                        @"and system Open/Save dialogs remain handled by Finder.",
                                        "General preferences: default folder handler subtitle")
                       trailingView:m_FolderHandlerSwitch]];

        m_FileViewerSwitch = [[NSSwitch alloc] initWithFrame:NSZeroRect];
        m_FileViewerSwitch.target = self;
        m_FileViewerSwitch.action = @selector(onToggleFileViewer:);
        [integration_card
            addRow:[NCSettingsRow
                       rowWithTitle:Loc(@"Handle “Reveal in Finder” requests",
                                        "General preferences: NSFileViewer switch")
                           subtitle:Loc(@"Set macOS NSFileViewer so other apps reveal items here. Already running "
                                        @"apps may need to be restarted to pick up the change.",
                                        "General preferences: NSFileViewer subtitle")
                       trailingView:m_FileViewerSwitch]];
    }

    NSPopUpButton *const reveal_popup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    reveal_popup.translatesAutoresizingMaskIntoConstraints = NO;
    [reveal_popup.widthAnchor constraintGreaterThanOrEqualToConstant:170.0].active = YES;
    AddTaggedItem(reveal_popup, Loc(@"New Tab", "General preferences: external reveal option"), 0);
    AddTaggedItem(reveal_popup, Loc(@"Current Tab", "General preferences: external reveal option"), 1);
    AddTaggedItem(reveal_popup, Loc(@"New Window", "General preferences: external reveal option"), 2);
    [m_Bindings bindPopUp:reveal_popup toIntTagKey:"filePanel.general.externalRevealTarget"];

    [integration_card
        addRow:[NCSettingsRow rowWithTitle:Loc(@"Reveal from other apps in", "General preferences: reveal label")
                                  subtitle:Loc(@"Choose where folders opened from Finder or other apps appear.",
                                               "General preferences: reveal subtitle")
                              trailingView:reveal_popup]];
    [form addSectionWithTitle:Loc(@"External Integration", "General preferences: section title")
                         card:integration_card
                       footer:nil];

    // Section 2: Settings & Migration
    NSButton *const import_button = [NSButton
        buttonWithTitle:Loc(@"Import…", "Button title importing the settings of the original Nimble Commander app")
                 target:self
                 action:@selector(ImportUpstreamSettings:)];

    NSButton *const fs_reset_button =
        [NSButton buttonWithTitle:Loc(@"Reset", "General preferences: reset filesystem access button")
                           target:self
                           action:@selector(OnFSAccessReset:)];
    fs_reset_button.enabled = sandboxed;

    NSButton *const reset_defaults_button =
        [NSButton buttonWithTitle:Loc(@"Reset to defaults", "General preferences: reset to defaults button")
                           target:self
                           action:@selector(ResetToDefaults:)];

    NCSettingsCard *const settings_card = [[NCSettingsCard alloc] initWithFrame:NSZeroRect];
    [settings_card
        addRow:[NCSettingsRow
                   rowWithTitle:Loc(@"Import Settings",
                                    "Label for the row importing the settings of the original Nimble Commander app")
                       subtitle:Loc(@"Import configuration from the original Nimble Commander app.",
                                    "General preferences: import upstream settings subtitle")
                   trailingView:import_button]];
    [settings_card
        addRow:[NCSettingsRow
                   rowWithTitle:Loc(@"Granted filesystem access",
                                    "General preferences: granted filesystem access label")
                       subtitle:sandboxed ? Loc(@"Revoke saved folder access permissions.",
                                                "General preferences: sandbox filesystem access subtitle")
                                          : Loc(@"Only used in sandboxed builds.",
                                                "General preferences: non-sandbox filesystem access subtitle")
                   trailingView:fs_reset_button]];
    [settings_card
        addRow:[NCSettingsRow rowWithTitle:Loc(@"Reset to defaults", "General preferences: reset defaults label")
                                  subtitle:Loc(@"Restore all settings to their factory defaults.",
                                               "General preferences: reset defaults subtitle")
                              trailingView:reset_defaults_button]];
    [form addSectionWithTitle:Loc(@"Settings & Migration", "General preferences: section title")
                         card:settings_card
                       footer:nil];

    self.view = form;
    [self refreshIntegrationSwitches];
}

- (void)viewWillAppear
{
    [super viewWillAppear];
    [self refreshIntegrationSwitches];
}

- (void)refreshIntegrationSwitches
{
    if( m_FolderHandlerSwitch != nil ) {
        m_FolderHandlerSwitch.state =
            nc::core::SystemIntegration::IsDefaultFolderHandler() ? NSControlStateValueOn : NSControlStateValueOff;
    }
    if( m_FileViewerSwitch != nil ) {
        m_FileViewerSwitch.state =
            nc::core::SystemIntegration::IsDefaultFileViewer() ? NSControlStateValueOn : NSControlStateValueOff;
    }
}

- (void)onToggleFolderHandler:(NSSwitch *)_sender
{
    const bool turn_on = _sender.state == NSControlStateValueOn;
    if( !nc::core::SystemIntegration::SetDefaultFolderHandler(turn_on) ) {
        _sender.state = turn_on ? NSControlStateValueOff : NSControlStateValueOn;
        NSAlert *const alert = [[NSAlert alloc] init];
        alert.alertStyle = NSAlertStyleWarning;
        alert.messageText =
            Loc(@"Could not change the default folder handler", "General preferences: folder handler failure title");
        alert.informativeText = Loc(@"Failed to write the Launch Services folder handler preference.",
                                    "General preferences: folder handler failure detail");
        [alert runModal];
        return;
    }
    [self refreshIntegrationSwitches];
}

- (void)onToggleFileViewer:(NSSwitch *)_sender
{
    const bool turn_on = _sender.state == NSControlStateValueOn;
    if( !nc::core::SystemIntegration::SetDefaultFileViewer(turn_on) ) {
        _sender.state = turn_on ? NSControlStateValueOff : NSControlStateValueOn;
        NSAlert *const alert = [[NSAlert alloc] init];
        alert.alertStyle = NSAlertStyleWarning;
        alert.messageText =
            Loc(@"Could not update macOS NSFileViewer", "General preferences: NSFileViewer error title");
        alert.informativeText = Loc(@"Failed to write the global NSFileViewer preference.",
                                    "General preferences: NSFileViewer error detail");
        [alert runModal];
        return;
    }
    [self refreshIntegrationSwitches];
}

- (NSString *)identifier
{
    return NSStringFromClass(self.class);
}

- (NSImage *)toolbarItemImage
{
    return [NSImage imageNamed:@"preferences.toolbar.general"];
}

- (NSString *)toolbarItemLabel
{
    return NSLocalizedStringFromTable(@"General", @"Preferences", "General preferences tab title");
}

- (IBAction)ResetToDefaults:(id) [[maybe_unused]] _sender
{
    [NCAppDelegate.me askToResetDefaults];
}

- (IBAction)ImportUpstreamSettings:(id) [[maybe_unused]] _sender
{
    nc::upstream::PromptToImport(NCAppDelegate.me.supportDirectory);
}

- (IBAction)OnFSAccessReset:(id) [[maybe_unused]] _sender
{
    NSAlert *const alert = [[NSAlert alloc] init];
    alert.messageText =
        NSLocalizedStringFromTable(@"Are you sure you want to reset granted filesystem access?",
                                   @"Preferences",
                                   "Message text asking if user really wants to reset current file system access");
    alert.informativeText =
        NSLocalizedStringFromTable(@"This will cause NC Fork to ask you for access when necessary.",
                                   @"Preferences",
                                   "Informative text saying that NC Fork will ask for filesystem access when need it");
    [alert addButtonWithTitle:NSLocalizedString(@"OK", "")];
    [alert addButtonWithTitle:NSLocalizedString(@"Cancel", "")];
    [[alert.buttons objectAtIndex:0] setKeyEquivalent:@""];
    if( [alert runModal] == NSAlertFirstButtonReturn )
        SandboxManager::Instance().ResetBookmarks();
}

@end
