// Copyright (C) 2014-2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#include "PreferencesWindowTerminalTab.h"
#include "SettingsConfigBinder.h"
#include "SettingsModernUI.h"
#include "../Bootstrap/Config.h"
#include "../Core/ExternalTerminal.h"
#include <Base/debug.h>
#include <Base/dispatch_cpp.h>
#include <Utility/ObjCpp.h>
#include <Utility/StringExtras.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

namespace {

constexpr NSInteger kChooseExternalTerminalTag = 1001;

NSString *Loc(NSString *_key, [[maybe_unused]] const char *_comment)
{
    return NSLocalizedStringFromTable(_key, @"Preferences", _comment);
}

void AddTaggedItem(NSPopUpButton *_popup, NSString *_title, NSInteger _tag)
{
    [_popup addItemWithTitle:_title];
    _popup.lastItem.tag = _tag;
}

NSImage *SmallAppIconForPath(NSString *_path)
{
    if( _path.length == 0 )
        return nil;
    NSImage *const icon = [[NSWorkspace.sharedWorkspace iconForFile:_path] copy];
    icon.size = NSMakeSize(16.0, 16.0);
    return icon;
}

} // namespace

@implementation PreferencesWindowTerminalTab {
    nc::config::Config *m_Config;
    NCSettingsBindBag *m_Bindings;
    NSPopUpButton *m_ExternalTerminalPopup;
    nc::config::Token m_ExternalTerminalObserver;
    bool m_HasAppearedOnce;
}

- (instancetype)init
{
    return [self initWithConfig:GlobalConfig()];
}

- (instancetype)initWithConfig:(nc::config::Config &)_config
{
    self = [super initWithNibName:nil bundle:nil];
    if( self ) {
        m_Config = &_config;
    }
    return self;
}

- (void)dealloc
{
    m_ExternalTerminalObserver = {};
    [m_Bindings unbindAll];
}

- (void)loadView
{
    m_Bindings = [[NCSettingsBindBag alloc] initWithConfig:*m_Config];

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

    // Section 3: External Terminal
    m_ExternalTerminalPopup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    m_ExternalTerminalPopup.translatesAutoresizingMaskIntoConstraints = NO;
    m_ExternalTerminalPopup.lineBreakMode = NSLineBreakByTruncatingMiddle;
    [m_ExternalTerminalPopup.widthAnchor constraintGreaterThanOrEqualToConstant:220.0].active = YES;
    [m_ExternalTerminalPopup.widthAnchor constraintLessThanOrEqualToConstant:260.0].active = YES;
    m_ExternalTerminalPopup.target = self;
    m_ExternalTerminalPopup.action = @selector(onExternalTerminalChanged:);
    [self rebuildExternalTerminalPopup];

    __weak PreferencesWindowTerminalTab *weak_self = self;
    m_ExternalTerminalObserver = m_Config->Observe(nc::core::g_ConfigExternalTerminalPath, [weak_self] {
        dispatch_to_main_queue([weak_self] {
            if( PreferencesWindowTerminalTab *const strong = weak_self )
                [strong rebuildExternalTerminalPopup];
        });
    });

    NCSettingsCard *const external_card = [[NCSettingsCard alloc] initWithFrame:NSZeroRect];
    [external_card
        addRow:[NCSettingsRow
                   rowWithTitle:Loc(@"Terminal application", "Terminal preferences: external terminal app label")
                       subtitle:Loc(@"Used by “Open in Terminal” in context menus, the path bar, and commands.",
                                    "Terminal preferences: external terminal app subtitle")
                   trailingView:m_ExternalTerminalPopup]];
    [form addSectionWithTitle:Loc(@"External Terminal", "Terminal preferences: external terminal section title")
                         card:external_card
                       footer:nil];

    self.view = form;
}

- (void)viewWillAppear
{
    [super viewWillAppear];
    if( m_HasAppearedOnce )
        [self rebuildExternalTerminalPopup];
    m_HasAppearedOnce = true;
}

- (void)rebuildExternalTerminalPopup
{
    if( m_ExternalTerminalPopup == nil || m_Config == nil )
        return;

    NSMenu *const menu = m_ExternalTerminalPopup.menu;
    [menu removeAllItems];

    const std::string configured =
        nc::core::NormalizeExternalTerminalPath(m_Config->GetString(nc::core::g_ConfigExternalTerminalPath));
    const std::string configured_key =
        configured.empty() ? std::string{} : nc::core::CanonicalExternalTerminalPathKey(configured);

    const auto installed = nc::core::DiscoverInstalledExternalTerminals();
    std::string sys_name = "Terminal";
    std::string sys_path;
    for( const auto &app : installed ) {
        if( app.is_system_default ) {
            if( !app.display_name.empty() )
                sys_name = app.display_name;
            sys_path = app.bundle_path;
            break;
        }
    }
    if( sys_path.empty() )
        sys_path = nc::core::DefaultSystemTerminalPath();

    NSString *const default_title =
        [NSString stringWithFormat:Loc(@"%@ (Default)", "Terminal preferences: default external terminal option"),
                                   [NSString stringWithUTF8StdStringFallback:sys_name] ?: @"Terminal"];
    NSMenuItem *const default_item = [[NSMenuItem alloc] initWithTitle:default_title action:nil keyEquivalent:@""];
    default_item.representedObject = @"";
    if( !sys_path.empty() )
        default_item.image = SmallAppIconForPath([NSString stringWithUTF8StdStringFallback:sys_path]);
    [menu addItem:default_item];

    NSMenuItem *selected_item = configured.empty() ? default_item : nil;
    if( !configured.empty() && !sys_path.empty() &&
        configured_key == nc::core::CanonicalExternalTerminalPathKey(sys_path) )
        selected_item = default_item;

    for( const auto &app : installed ) {
        if( app.is_system_default )
            continue;
        NSString *const path_ns = [NSString stringWithUTF8StdStringFallback:app.bundle_path] ?: @"";
        NSMenuItem *const item =
            [[NSMenuItem alloc] initWithTitle:[NSString stringWithUTF8StdStringFallback:app.display_name] ?: path_ns
                                       action:nil
                                keyEquivalent:@""];
        item.representedObject = path_ns;
        item.image = SmallAppIconForPath(path_ns);
        [menu addItem:item];

        if( selected_item == nil && !configured.empty() &&
            nc::core::CanonicalExternalTerminalPathKey(app.bundle_path) == configured_key )
            selected_item = item;
    }

    if( selected_item == nil && !configured.empty() ) {
        NSString *const path_ns = [NSString stringWithUTF8StdStringFallback:configured] ?: @"";
        if( const auto inspected = nc::core::InspectExternalTerminalApp(configured) ) {
            if( inspected->is_system_default ) {
                selected_item = default_item;
            }
            else {
                NSMenuItem *const custom_item = [[NSMenuItem alloc]
                    initWithTitle:[NSString stringWithUTF8StdStringFallback:inspected->display_name] ?: path_ns
                           action:nil
                    keyEquivalent:@""];
                custom_item.representedObject = path_ns;
                custom_item.image = SmallAppIconForPath(path_ns);
                [menu addItem:custom_item];
                selected_item = custom_item;
            }
        }
        else {
            std::string fallback_name = nc::core::ExternalTerminalFallbackDisplayName(configured);
            if( fallback_name.empty() )
                fallback_name = configured;
            NSString *const missing_title = [NSString
                stringWithFormat:Loc(@"%@ (Missing)", "Terminal preferences: missing external terminal option"),
                                 [NSString stringWithUTF8StdStringFallback:fallback_name] ?: @""];
            NSMenuItem *const missing_item = [[NSMenuItem alloc] initWithTitle:missing_title
                                                                        action:nil
                                                                 keyEquivalent:@""];
            missing_item.representedObject = path_ns;
            [menu addItem:missing_item];
            selected_item = missing_item;
        }
    }

    [menu addItem:NSMenuItem.separatorItem];
    NSMenuItem *const choose_item =
        [[NSMenuItem alloc] initWithTitle:Loc(@"Choose…", "Terminal preferences: choose custom external terminal app")
                                   action:nil
                            keyEquivalent:@""];
    choose_item.tag = kChooseExternalTerminalTag;
    [menu addItem:choose_item];

    [m_ExternalTerminalPopup selectItem:selected_item ?: default_item];
}

- (void)onExternalTerminalChanged:(NSPopUpButton *)_sender
{
    NSMenuItem *const selected = _sender.selectedItem;
    if( selected == nil || m_Config == nil )
        return;

    if( selected.tag == kChooseExternalTerminalTag ) {
        [self rebuildExternalTerminalPopup];
        [self chooseCustomExternalTerminal];
        return;
    }

    NSString *const path = nc::objc_cast<NSString>(selected.representedObject);
    const std::string value = path.UTF8String ? std::string{path.UTF8String} : std::string{};
    m_Config->Set(nc::core::g_ConfigExternalTerminalPath, value);
}

- (void)chooseCustomExternalTerminal
{
    NSOpenPanel *const panel = [NSOpenPanel openPanel];
    panel.canChooseFiles = YES;
    panel.canChooseDirectories = NO;
    panel.allowsMultipleSelection = NO;
    panel.allowedContentTypes = @[UTTypeApplicationBundle];
    panel.directoryURL = [NSURL fileURLWithPath:@"/Applications" isDirectory:YES];
    panel.message = Loc(@"Choose External Terminal Application", "Terminal preferences: open panel message");

    __weak PreferencesWindowTerminalTab *weak_self = self;
    const auto apply_selection = ^(NSModalResponse _response) {
      if( _response != NSModalResponseOK )
          return;
      PreferencesWindowTerminalTab *const strong = weak_self;
      if( strong == nil || strong->m_Config == nil )
          return;
      const char *const fsr = panel.URL.fileSystemRepresentation;
      if( fsr == nullptr || fsr[0] == '\0' )
          return;
      const std::string normalized = nc::core::NormalizeExternalTerminalPath(fsr);
      const auto inspected = nc::core::InspectExternalTerminalApp(normalized);
      if( !inspected ) {
          NSBeep();
          [strong rebuildExternalTerminalPopup];
          return;
      }
      const std::string target_value = inspected->is_system_default ? std::string{} : normalized;
      const std::string prev = strong->m_Config->GetString(nc::core::g_ConfigExternalTerminalPath);
      strong->m_Config->Set(nc::core::g_ConfigExternalTerminalPath, target_value);
      if( prev == target_value )
          [strong rebuildExternalTerminalPopup];
    };

    if( NSWindow *const window = self.view.window ) {
        [panel beginSheetModalForWindow:window completionHandler:apply_selection];
    }
    else {
        apply_selection([panel runModal]);
    }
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
