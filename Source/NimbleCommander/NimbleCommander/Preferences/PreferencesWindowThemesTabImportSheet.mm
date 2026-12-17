// Copyright (C) 2017-2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#include "PreferencesWindowThemesTabImportSheet.h"
#include "SettingsModernUI.h"

@interface PreferencesWindowThemesTabImportSheet () <NSTextFieldDelegate>
@property(nonatomic) NSButton *overwriteRadio;
@property(nonatomic) NSButton *importAsNewRadio;
@property(nonatomic) NSTextField *nameTextField;
@property(nonatomic) NSButton *importButton;
@end

@implementation PreferencesWindowThemesTabImportSheet {
    bool m_OverwriteCurrentTheme;
    bool m_ImportAsNewTheme;
    NSString *m_ImportAsName;
}

@synthesize overwriteRadio;
@synthesize importAsNewRadio;
@synthesize nameTextField;
@synthesize importButton;

- (instancetype)init
{
    self = [super initWithWindow:nil];
    if( self ) {
        m_OverwriteCurrentTheme = true;
        m_ImportAsNewTheme = false;
        m_ImportAsName = @"";
    }
    return self;
}

- (void)loadWindow
{
    NSPanel *const panel = [[NSPanel alloc] initWithContentRect:NSMakeRect(0., 0., 400., 180.)
                                                      styleMask:NSWindowStyleMaskTitled
                                                        backing:NSBackingStoreBuffered
                                                          defer:false];
    panel.backgroundColor = NCSettingsPalette.detailBackground;
    panel.autorecalculatesKeyViewLoop = true;

    NSView *const content = [[NSView alloc] initWithFrame:NSZeroRect];
    content.translatesAutoresizingMaskIntoConstraints = false;

    NSTextField *const prompt = [NSTextField
        labelWithString:NSLocalizedStringFromTable(@"How do you wish to import this theme?", @"Preferences", "")];
    prompt.translatesAutoresizingMaskIntoConstraints = false;
    prompt.font = [NSFont systemFontOfSize:13. weight:NSFontWeightSemibold];
    prompt.textColor = NCSettingsPalette.primaryText;

    NSButton *const overwrite_radio = [NSButton
        radioButtonWithTitle:NSLocalizedStringFromTable(@"Overwrite current theme settings", @"Preferences", "")
                      target:self
                      action:@selector(onModeChanged:)];
    overwrite_radio.translatesAutoresizingMaskIntoConstraints = false;
    overwrite_radio.font = [NSFont systemFontOfSize:13.];
    self.overwriteRadio = overwrite_radio;

    NSButton *const new_radio =
        [NSButton radioButtonWithTitle:NSLocalizedStringFromTable(@"Import as a new theme:", @"Preferences", "")
                                target:self
                                action:@selector(onModeChanged:)];
    new_radio.translatesAutoresizingMaskIntoConstraints = false;
    new_radio.font = [NSFont systemFontOfSize:13.];
    self.importAsNewRadio = new_radio;

    NSTextField *const name_field = [[NSTextField alloc] initWithFrame:NSZeroRect];
    name_field.translatesAutoresizingMaskIntoConstraints = false;
    name_field.font = [NSFont systemFontOfSize:13.];
    name_field.bezeled = true;
    name_field.bezelStyle = NSTextFieldRoundedBezel;
    name_field.usesSingleLineMode = true;
    name_field.cell.scrollable = true;
    name_field.delegate = self;
    self.nameTextField = name_field;

    NSView *const options_row = [[NSView alloc] initWithFrame:NSZeroRect];
    options_row.translatesAutoresizingMaskIntoConstraints = false;
    [options_row addSubview:overwrite_radio];
    [options_row addSubview:new_radio];
    [options_row addSubview:name_field];
    [NSLayoutConstraint activateConstraints:@[
        [overwrite_radio.leadingAnchor constraintEqualToAnchor:options_row.leadingAnchor constant:16.],
        [overwrite_radio.trailingAnchor constraintLessThanOrEqualToAnchor:options_row.trailingAnchor constant:-16.],
        [overwrite_radio.topAnchor constraintEqualToAnchor:options_row.topAnchor constant:14.],

        [new_radio.leadingAnchor constraintEqualToAnchor:options_row.leadingAnchor constant:16.],
        [new_radio.trailingAnchor constraintLessThanOrEqualToAnchor:options_row.trailingAnchor constant:-16.],
        [new_radio.topAnchor constraintEqualToAnchor:overwrite_radio.bottomAnchor constant:10.],

        [name_field.leadingAnchor constraintEqualToAnchor:options_row.leadingAnchor constant:36.],
        [name_field.trailingAnchor constraintEqualToAnchor:options_row.trailingAnchor constant:-16.],
        [name_field.topAnchor constraintEqualToAnchor:new_radio.bottomAnchor constant:8.],
        [options_row.bottomAnchor constraintEqualToAnchor:name_field.bottomAnchor constant:14.],
    ]];

    NCSettingsCard *const card = [[NCSettingsCard alloc] initWithFrame:NSZeroRect];
    [card addRow:options_row];

    NSButton *const cancel_btn = [NSButton buttonWithTitle:NSLocalizedStringFromTable(@"Cancel", @"Preferences", "")
                                                    target:self
                                                    action:@selector(onCancel:)];
    cancel_btn.translatesAutoresizingMaskIntoConstraints = false;
    cancel_btn.keyEquivalent = @"\033";

    NSButton *const import_btn = [NSButton buttonWithTitle:NSLocalizedStringFromTable(@"Import", @"Preferences", "")
                                                    target:self
                                                    action:@selector(onImport:)];
    import_btn.translatesAutoresizingMaskIntoConstraints = false;
    import_btn.keyEquivalent = @"\r";
    self.importButton = import_btn;

    [content addSubview:prompt];
    [content addSubview:card];
    [content addSubview:cancel_btn];
    [content addSubview:import_btn];

    [NSLayoutConstraint activateConstraints:@[
        [content.widthAnchor constraintEqualToConstant:400.],

        [prompt.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:20.],
        [prompt.trailingAnchor constraintLessThanOrEqualToAnchor:content.trailingAnchor constant:-20.],
        [prompt.topAnchor constraintEqualToAnchor:content.topAnchor constant:18.],

        [card.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:20.],
        [card.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-20.],
        [card.topAnchor constraintEqualToAnchor:prompt.bottomAnchor constant:12.],

        [import_btn.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-20.],
        [import_btn.topAnchor constraintEqualToAnchor:card.bottomAnchor constant:16.],
        [import_btn.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-16.],
        [import_btn.widthAnchor constraintGreaterThanOrEqualToConstant:76.],

        [cancel_btn.trailingAnchor constraintEqualToAnchor:import_btn.leadingAnchor constant:-10.],
        [cancel_btn.centerYAnchor constraintEqualToAnchor:import_btn.centerYAnchor],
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
    self.nameTextField.stringValue = m_ImportAsName ?: @"";
    [self syncUI];
}

- (void)syncUI
{
    if( self.nameTextField == nil )
        return;
    self.overwriteRadio.state = m_OverwriteCurrentTheme ? NSControlStateValueOn : NSControlStateValueOff;
    self.importAsNewRadio.state = m_ImportAsNewTheme ? NSControlStateValueOn : NSControlStateValueOff;
    self.nameTextField.enabled = m_ImportAsNewTheme;
    self.importButton.enabled = m_OverwriteCurrentTheme || self.nameTextField.stringValue.length > 0;
}

- (bool)overwriteCurrentTheme
{
    return m_OverwriteCurrentTheme;
}

- (void)setOverwriteCurrentTheme:(bool)_overwriteCurrentTheme
{
    m_OverwriteCurrentTheme = _overwriteCurrentTheme;
    m_ImportAsNewTheme = !_overwriteCurrentTheme;
    [self syncUI];
}

- (bool)importAsNewTheme
{
    return m_ImportAsNewTheme;
}

- (void)setImportAsNewTheme:(bool)_importAsNewTheme
{
    m_ImportAsNewTheme = _importAsNewTheme;
    m_OverwriteCurrentTheme = !_importAsNewTheme;
    [self syncUI];
}

- (NSString *)importAsName
{
    return m_ImportAsName;
}

- (void)setImportAsName:(NSString *)_importAsName
{
    m_ImportAsName = [_importAsName copy] ?: @"";
    if( self.nameTextField != nil ) {
        self.nameTextField.stringValue = m_ImportAsName;
        [self syncUI];
    }
}

- (void)onModeChanged:(id)_sender
{
    if( _sender == self.overwriteRadio ) {
        m_OverwriteCurrentTheme = true;
        m_ImportAsNewTheme = false;
        [self syncUI];
    }
    else if( _sender == self.importAsNewRadio ) {
        m_OverwriteCurrentTheme = false;
        m_ImportAsNewTheme = true;
        [self syncUI];
        [self.window makeFirstResponder:self.nameTextField];
    }
}

- (void)controlTextDidChange:(NSNotification *) [[maybe_unused]] _obj
{
    m_ImportAsName = self.nameTextField.stringValue ?: @"";
    [self syncUI];
}

- (void)onImport:(id) [[maybe_unused]] _sender
{
    m_ImportAsName = self.nameTextField.stringValue ?: @"";
    [self endSheet:NSModalResponseOK];
}

- (void)onCancel:(id) [[maybe_unused]] _sender
{
    [self endSheet:NSModalResponseCancel];
}

@end
