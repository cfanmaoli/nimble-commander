// Copyright (C) 2022-2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#include "PreferencesWindowThemesTabAutomaticSwitchingSheet.h"
#include "SettingsModernUI.h"
#include <Utility/StringExtras.h>

@interface PreferencesWindowThemesTabAutomaticSwitchingSheet ()
@property(nonatomic) NSButton *enableCheckbox;
@property(nonatomic) NSPopUpButton *lightThemePopUp;
@property(nonatomic) NSPopUpButton *darkThemePopUp;
@property(nonatomic) bool autoSwitchingEnabled;
@end

@implementation PreferencesWindowThemesTabAutomaticSwitchingSheet {
    std::vector<std::string> m_ThemeNames;
    nc::ThemesManager::AutoSwitchingSettings m_OrigSettings;
    nc::ThemesManager::AutoSwitchingSettings m_NewSettings;
}

@synthesize settings = m_NewSettings;
@synthesize enableCheckbox;
@synthesize lightThemePopUp;
@synthesize darkThemePopUp;
@synthesize autoSwitchingEnabled;

- (instancetype)init
{
    abort();
}

- (instancetype)initWithSwitchingSettings:(const nc::ThemesManager::AutoSwitchingSettings &)_autoswitching
                            andThemeNames:(std::span<const std::string>)_names
{
    self = [super initWithWindow:nil];
    if( self ) {
        m_ThemeNames.insert(m_ThemeNames.end(), _names.begin(), _names.end());
        m_OrigSettings = _autoswitching;
        m_NewSettings = _autoswitching;
        self.autoSwitchingEnabled = _autoswitching.enabled;
    }
    return self;
}

- (void)loadWindow
{
    NSPanel *const panel = [[NSPanel alloc] initWithContentRect:NSMakeRect(0., 0., 400., 200.)
                                                      styleMask:NSWindowStyleMaskTitled
                                                        backing:NSBackingStoreBuffered
                                                          defer:false];
    panel.backgroundColor = NCSettingsPalette.detailBackground;
    panel.autorecalculatesKeyViewLoop = true;

    NSView *const content = [[NSView alloc] initWithFrame:NSZeroRect];
    content.translatesAutoresizingMaskIntoConstraints = false;

    NSButton *const enable_cb = [NSButton
        checkboxWithTitle:NSLocalizedStringFromTable(@"Switch when macOS appearance changes:", @"Preferences", "")
                   target:self
                   action:@selector(onToggleAutoSwitching:)];
    enable_cb.translatesAutoresizingMaskIntoConstraints = false;
    enable_cb.font = [NSFont systemFontOfSize:13. weight:NSFontWeightMedium];
    self.enableCheckbox = enable_cb;

    NSPopUpButton *const light_popup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:false];
    light_popup.translatesAutoresizingMaskIntoConstraints = false;
    [light_popup.widthAnchor constraintGreaterThanOrEqualToConstant:170.].active = true;
    self.lightThemePopUp = light_popup;

    NSPopUpButton *const dark_popup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:false];
    dark_popup.translatesAutoresizingMaskIntoConstraints = false;
    [dark_popup.widthAnchor constraintGreaterThanOrEqualToConstant:170.].active = true;
    self.darkThemePopUp = dark_popup;

    NCSettingsCard *const card = [[NCSettingsCard alloc] initWithFrame:NSZeroRect];
    [card addRow:[NCSettingsRow rowWithTitle:NSLocalizedStringFromTable(@"Light theme:", @"Preferences", "")
                                    subtitle:nil
                                trailingView:light_popup]];
    [card addRow:[NCSettingsRow rowWithTitle:NSLocalizedStringFromTable(@"Dark theme:", @"Preferences", "")
                                    subtitle:nil
                                trailingView:dark_popup]];

    NSButton *const cancel_btn = [NSButton buttonWithTitle:NSLocalizedStringFromTable(@"Cancel", @"Preferences", "")
                                                    target:self
                                                    action:@selector(onCancel:)];
    cancel_btn.translatesAutoresizingMaskIntoConstraints = false;
    cancel_btn.keyEquivalent = @"\033";

    NSButton *const ok_btn = [NSButton buttonWithTitle:NSLocalizedStringFromTable(@"OK", @"Preferences", "")
                                                target:self
                                                action:@selector(onOK:)];
    ok_btn.translatesAutoresizingMaskIntoConstraints = false;
    ok_btn.keyEquivalent = @"\r";

    [content addSubview:enable_cb];
    [content addSubview:card];
    [content addSubview:cancel_btn];
    [content addSubview:ok_btn];

    [NSLayoutConstraint activateConstraints:@[
        [content.widthAnchor constraintEqualToConstant:400.],

        [enable_cb.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:20.],
        [enable_cb.trailingAnchor constraintLessThanOrEqualToAnchor:content.trailingAnchor constant:-20.],
        [enable_cb.topAnchor constraintEqualToAnchor:content.topAnchor constant:18.],

        [card.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:20.],
        [card.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-20.],
        [card.topAnchor constraintEqualToAnchor:enable_cb.bottomAnchor constant:12.],

        [ok_btn.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-20.],
        [ok_btn.topAnchor constraintEqualToAnchor:card.bottomAnchor constant:16.],
        [ok_btn.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-16.],
        [ok_btn.widthAnchor constraintGreaterThanOrEqualToConstant:76.],

        [cancel_btn.trailingAnchor constraintEqualToAnchor:ok_btn.leadingAnchor constant:-10.],
        [cancel_btn.centerYAnchor constraintEqualToAnchor:ok_btn.centerYAnchor],
        [cancel_btn.widthAnchor constraintGreaterThanOrEqualToConstant:76.],
    ]];

    panel.contentView = content;
    self.window = panel;
}

- (NSWindow *)window
{
    if( super.window == nil ) {
        [self loadWindow];
        [self windowDidLoad];
    }
    return super.window;
}

- (void)windowDidLoad
{
    [super windowDidLoad];

    for( const auto &name : m_ThemeNames ) {
        if( NSString *const ns_name = [NSString stringWithUTF8StdString:name] ) {
            [self.lightThemePopUp addItemWithTitle:ns_name];
            [self.darkThemePopUp addItemWithTitle:ns_name];
        }
    }

    self.autoSwitchingEnabled = m_OrigSettings.enabled;
    self.enableCheckbox.state = self.autoSwitchingEnabled ? NSControlStateValueOn : NSControlStateValueOff;
    if( NSString *const light = [NSString stringWithUTF8StdString:m_OrigSettings.light] )
        [self.lightThemePopUp selectItemWithTitle:light];
    if( NSString *const dark = [NSString stringWithUTF8StdString:m_OrigSettings.dark] )
        [self.darkThemePopUp selectItemWithTitle:dark];
    [self syncEnabledState];
}

- (void)syncEnabledState
{
    self.lightThemePopUp.enabled = self.autoSwitchingEnabled;
    self.darkThemePopUp.enabled = self.autoSwitchingEnabled;
}

- (void)onToggleAutoSwitching:(id) [[maybe_unused]] _sender
{
    self.autoSwitchingEnabled = (self.enableCheckbox.state == NSControlStateValueOn);
    [self syncEnabledState];
}

- (void)onOK:(id) [[maybe_unused]] _sender
{
    m_NewSettings.enabled = self.autoSwitchingEnabled;
    m_NewSettings.light = self.lightThemePopUp.indexOfSelectedItem >= 0
                              ? (self.lightThemePopUp.titleOfSelectedItem.UTF8String ?: "")
                              : "";
    m_NewSettings.dark =
        self.darkThemePopUp.indexOfSelectedItem >= 0 ? (self.darkThemePopUp.titleOfSelectedItem.UTF8String ?: "") : "";
    [self endSheet:NSModalResponseOK];
}

- (void)onCancel:(id) [[maybe_unused]] _sender
{
    [self endSheet:NSModalResponseCancel];
}

@end
