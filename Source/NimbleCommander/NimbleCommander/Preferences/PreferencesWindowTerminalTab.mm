// Copyright (C) 2014-2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#include "PreferencesWindowTerminalTab.h"
#include "SettingsConfigBinder.h"
#include "SettingsModernUI.h"
#include "../Bootstrap/Config.h"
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

@implementation PreferencesWindowTerminalTab {
    NCSettingsBindBag *m_Bindings;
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

    // Section 1: Shell
    NSPopUpButton *const shell_mode = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    shell_mode.translatesAutoresizingMaskIntoConstraints = NO;
    [shell_mode.widthAnchor constraintGreaterThanOrEqualToConstant:210.0].active = YES;
    AddTaggedItem(shell_mode, Loc(@"Default login shell", "Terminal preferences: default login shell"), 1);
    AddTaggedItem(shell_mode, Loc(@"Command (complete path)", "Terminal preferences: custom shell command"), 0);
    shell_mode.enabled = !sandboxed;

    NSTextField *const shell_path = [[NSTextField alloc] initWithFrame:NSZeroRect];
    shell_path.translatesAutoresizingMaskIntoConstraints = NO;
    shell_path.bezelStyle = NSTextFieldRoundedBezel;
    shell_path.usesSingleLineMode = YES;
    shell_path.placeholderString = @"/bin/zsh";
    [shell_path.widthAnchor constraintEqualToConstant:240.0].active = YES;

    __weak NSTextField *weak_shell_path = shell_path;
    [m_Bindings bindPopUp:shell_mode
             toBoolTagKey:"terminal.useDefaultLoginShell"
                 inverted:false
                 onChange:[weak_shell_path, sandboxed](bool _use_default) {
                     weak_shell_path.enabled = !sandboxed && !_use_default;
                 }];
    [m_Bindings bindTextField:shell_path toStringKey:"terminal.customShellPath" continuous:false];

    NCSettingsCard *const shell_card = [[NCSettingsCard alloc] initWithFrame:NSZeroRect];
    [shell_card addRow:[NCSettingsRow rowWithTitle:Loc(@"Open shell with", "Terminal preferences: open shell label")
                                          subtitle:nil
                                      trailingView:shell_mode]];
    [shell_card
        addRow:[NCSettingsRow rowWithTitle:Loc(@"Command (complete path)", "Terminal preferences: custom command label")
                                  subtitle:Loc(@"Supported shells: bash, zsh and [t]csh",
                                               "Terminal preferences: supported shells caption")
                              trailingView:shell_path]];

    NSString *const shell_footer = sandboxed ? Loc(@"Integrated terminal is unavailable in sandboxed builds.",
                                                   "Terminal preferences: sandbox note")
                                             : nil;
    [form addSectionWithTitle:Loc(@"Shell", "Terminal preferences: section title") card:shell_card footer:shell_footer];

    // Section 2: Appearance & Behaviour
    NSPopUpButton *const cursor_popup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    cursor_popup.translatesAutoresizingMaskIntoConstraints = NO;
    [cursor_popup.widthAnchor constraintGreaterThanOrEqualToConstant:170.0].active = YES;
    [cursor_popup addItemWithTitle:Loc(@"█ Block", "Terminal preferences: block cursor")];
    [cursor_popup addItemWithTitle:Loc(@"▁ Underline", "Terminal preferences: underline cursor")];
    [cursor_popup addItemWithTitle:Loc(@" ▏Vertical Bar", "Terminal preferences: vertical bar cursor")];
    cursor_popup.enabled = !sandboxed;
    [m_Bindings bindPopUp:cursor_popup toIntIndexKey:"terminal.cursorMode"];

    NSSwitch *const hide_scrollbar = [[NSSwitch alloc] initWithFrame:NSZeroRect];
    hide_scrollbar.enabled = !sandboxed;
    [m_Bindings bindSwitch:hide_scrollbar toBoolKey:"terminal.hideVerticalScrollbar"];

    NSSwitch *const opposite_follows = [[NSSwitch alloc] initWithFrame:NSZeroRect];
    opposite_follows.enabled = !sandboxed;
    [m_Bindings bindSwitch:opposite_follows toBoolKey:"terminal.oppositePanelFollowsFolder"];

    NCSettingsCard *const display_card = [[NCSettingsCard alloc] initWithFrame:NSZeroRect];
    [display_card addRow:[NCSettingsRow rowWithTitle:Loc(@"Cursor", "Terminal preferences: cursor label")
                                            subtitle:nil
                                        trailingView:cursor_popup]];
    [display_card addRow:[NCSettingsRow rowWithTitle:Loc(@"Hide scrollbar", "Terminal preferences: hide scrollbar")
                                            subtitle:nil
                                        trailingView:hide_scrollbar]];
    [display_card addRow:[NCSettingsRow rowWithTitle:Loc(@"Terminal in opposite panel follows the panel's folder",
                                                         "Terminal preferences: opposite panel follows folder")
                                            subtitle:nil
                                        trailingView:opposite_follows]];
    [form addSectionWithTitle:Loc(@"Display & Integration", "Terminal preferences: section title")
                         card:display_card
                       footer:nil];

    self.view = form;
}

- (NSString *)identifier
{
    return NSStringFromClass(self.class);
}

- (NSImage *)toolbarItemImage
{
    return [NSImage imageNamed:@"preferences.toolbar.terminal"];
}

- (NSString *)toolbarItemLabel
{
    return NSLocalizedStringFromTable(@"Terminal", @"Preferences", "General preferences tab title");
}

@end
