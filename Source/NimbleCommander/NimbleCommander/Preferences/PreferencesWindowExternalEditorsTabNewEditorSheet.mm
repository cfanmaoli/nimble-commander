// Copyright (C) 2014-2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#include "PreferencesWindowExternalEditorsTabNewEditorSheet.h"
#include "SettingsModernUI.h"
#include <Utility/FileMask.h>
#include <Utility/StringExtras.h>

namespace {

NSTextField *MakeSheetField(NSFont *_font, NSString *_Nullable _placeholder, id<NSTextFieldDelegate> _delegate)
{
    NSTextField *const field = [[NSTextField alloc] initWithFrame:NSZeroRect];
    field.translatesAutoresizingMaskIntoConstraints = false;
    field.font = _font;
    field.bezeled = true;
    field.bezelStyle = NSTextFieldRoundedBezel;
    field.usesSingleLineMode = true;
    field.cell.scrollable = true;
    field.placeholderString = _placeholder;
    field.delegate = _delegate;
    return field;
}

NSView *MakeLabeledFieldRow(NSString *_label_key, NSView *_field, NSButton *_Nullable _accessory)
{
    NSView *const row = [[NSView alloc] initWithFrame:NSZeroRect];
    row.translatesAutoresizingMaskIntoConstraints = false;

    NSTextField *const label = [NSTextField labelWithString:NSLocalizedStringFromTable(_label_key, @"Preferences", "")];
    label.translatesAutoresizingMaskIntoConstraints = false;
    label.font = [NSFont systemFontOfSize:12.5 weight:NSFontWeightMedium];
    label.textColor = NCSettingsPalette.secondaryText;
    label.alignment = NSTextAlignmentRight;

    [row addSubview:label];
    [row addSubview:_field];

    NSMutableArray<NSLayoutConstraint *> *const constraints = [NSMutableArray arrayWithArray:@[
        [label.leadingAnchor constraintEqualToAnchor:row.leadingAnchor constant:16.],
        [label.widthAnchor constraintEqualToConstant:118.],
        [label.centerYAnchor constraintEqualToAnchor:_field.centerYAnchor],

        [_field.leadingAnchor constraintEqualToAnchor:label.trailingAnchor constant:10.],
        [_field.topAnchor constraintEqualToAnchor:row.topAnchor constant:10.],
        [row.bottomAnchor constraintEqualToAnchor:_field.bottomAnchor constant:10.],
    ]];

    if( _accessory != nil ) {
        _accessory.translatesAutoresizingMaskIntoConstraints = false;
        [row addSubview:_accessory];
        [constraints addObjectsFromArray:@[
            [_accessory.leadingAnchor constraintEqualToAnchor:_field.trailingAnchor constant:8.],
            [_accessory.trailingAnchor constraintEqualToAnchor:row.trailingAnchor constant:-16.],
            [_accessory.centerYAnchor constraintEqualToAnchor:_field.centerYAnchor],
            [_accessory.widthAnchor constraintEqualToConstant:30.],
        ]];
    }
    else {
        [constraints addObject:[_field.trailingAnchor constraintEqualToAnchor:row.trailingAnchor constant:-16.]];
    }

    [NSLayoutConstraint activateConstraints:constraints];
    return row;
}

} // namespace

@interface PreferencesWindowExternalEditorsTabNewEditorSheet () <NSTextFieldDelegate>
@property(nonatomic) NSTextField *nameField;
@property(nonatomic) NSTextField *pathField;
@property(nonatomic) NSTextField *maskField;
@property(nonatomic) NSButton *onlyFilesCheckbox;
@property(nonatomic) NSButton *terminalCheckbox;
@property(nonatomic) NSTextField *argumentsField;
@property(nonatomic) NSButton *okButton;
@end

@implementation PreferencesWindowExternalEditorsTabNewEditorSheet

@synthesize Info;
@synthesize hasTerminal;
@synthesize nameField;
@synthesize pathField;
@synthesize maskField;
@synthesize onlyFilesCheckbox;
@synthesize terminalCheckbox;
@synthesize argumentsField;
@synthesize okButton;

- (instancetype)init
{
    self = [super initWithWindow:nil];
    return self;
}

- (void)loadWindow
{
    NSPanel *const panel = [[NSPanel alloc] initWithContentRect:NSMakeRect(0., 0., 460., 310.)
                                                      styleMask:NSWindowStyleMaskTitled
                                                        backing:NSBackingStoreBuffered
                                                          defer:false];
    panel.backgroundColor = NCSettingsPalette.detailBackground;
    panel.autorecalculatesKeyViewLoop = true;

    NSView *const content = [[NSView alloc] initWithFrame:NSZeroRect];
    content.translatesAutoresizingMaskIntoConstraints = false;

    self.nameField = MakeSheetField([NSFont systemFontOfSize:13.], nil, self);
    self.pathField = MakeSheetField([NSFont systemFontOfSize:13.], nil, self);
    self.maskField = MakeSheetField([NSFont monospacedSystemFontOfSize:12. weight:NSFontWeightRegular],
                                    NSLocalizedStringFromTable(@"*, *.*, *.cpp, *.*m, etc.", @"Preferences", ""),
                                    self);
    self.argumentsField = MakeSheetField([NSFont monospacedSystemFontOfSize:12. weight:NSFontWeightRegular],
                                         NSLocalizedStringFromTable(@"%%", @"Preferences", ""),
                                         self);

    NSString *const choose_label = NSLocalizedStringFromTable(@"Choose Application…", @"Preferences", "");
    NSButton *const choose_btn = [NSButton buttonWithTitle:NSLocalizedStringFromTable(@"...", @"Preferences", "")
                                                    target:self
                                                    action:@selector(onChoosePath:)];
    choose_btn.bezelStyle = NSBezelStylePush;
    choose_btn.toolTip = choose_label;
    if( NSImage *symbol = [NSImage imageWithSystemSymbolName:@"folder" accessibilityDescription:choose_label] ) {
        NSImageSymbolConfiguration *const cfg =
            [NSImageSymbolConfiguration configurationWithPointSize:12.5 weight:NSFontWeightRegular];
        symbol = [symbol imageWithSymbolConfiguration:cfg];
        [symbol setTemplate:true];
        choose_btn.image = symbol;
        choose_btn.title = @"";
        choose_btn.imagePosition = NSImageOnly;
    }

    self.onlyFilesCheckbox = [NSButton checkboxWithTitle:NSLocalizedStringFromTable(@"Files only", @"Preferences", "")
                                                  target:self
                                                  action:@selector(onOptionChanged:)];
    self.onlyFilesCheckbox.translatesAutoresizingMaskIntoConstraints = false;
    self.onlyFilesCheckbox.font = [NSFont systemFontOfSize:13.];

    self.terminalCheckbox =
        [NSButton checkboxWithTitle:NSLocalizedStringFromTable(@"Run in terminal", @"Preferences", "")
                             target:self
                             action:@selector(onOptionChanged:)];
    self.terminalCheckbox.translatesAutoresizingMaskIntoConstraints = false;
    self.terminalCheckbox.font = [NSFont systemFontOfSize:13.];

    NSView *const toggles_row = [[NSView alloc] initWithFrame:NSZeroRect];
    toggles_row.translatesAutoresizingMaskIntoConstraints = false;
    [toggles_row addSubview:self.onlyFilesCheckbox];
    [toggles_row addSubview:self.terminalCheckbox];
    [NSLayoutConstraint activateConstraints:@[
        [self.onlyFilesCheckbox.leadingAnchor constraintEqualToAnchor:toggles_row.leadingAnchor constant:144.],
        [self.onlyFilesCheckbox.topAnchor constraintEqualToAnchor:toggles_row.topAnchor constant:10.],
        [toggles_row.bottomAnchor constraintEqualToAnchor:self.onlyFilesCheckbox.bottomAnchor constant:10.],

        [self.terminalCheckbox.leadingAnchor constraintEqualToAnchor:self.onlyFilesCheckbox.trailingAnchor
                                                            constant:20.],
        [self.terminalCheckbox.trailingAnchor constraintLessThanOrEqualToAnchor:toggles_row.trailingAnchor
                                                                       constant:-16.],
        [self.terminalCheckbox.centerYAnchor constraintEqualToAnchor:self.onlyFilesCheckbox.centerYAnchor],
    ]];

    NCSettingsCard *const card = [[NCSettingsCard alloc] initWithFrame:NSZeroRect];
    [card addRow:MakeLabeledFieldRow(@"Name:", self.nameField, nil)];
    [card addRow:MakeLabeledFieldRow(@"Application path:", self.pathField, choose_btn)];
    [card addRow:MakeLabeledFieldRow(@"File mask:", self.maskField, nil)];
    [card addRow:toggles_row];
    [card addRow:MakeLabeledFieldRow(@"Arguments:", self.argumentsField, nil)];

    NCSettingsCaptionLabel *const caption = [NCSettingsCaptionLabel
        captionWithText:NSLocalizedStringFromTable(
                            @"Any occurrences of %% will be replaced with file path. You can use backslashes to escape "
                            @"spaces, so that they are not interpreted as parameter delimiters.",
                            @"Preferences",
                            "")];
    caption.preferredMaxLayoutWidth = 412.;

    NSButton *const cancel_btn = [NSButton buttonWithTitle:NSLocalizedStringFromTable(@"Cancel", @"Preferences", "")
                                                    target:self
                                                    action:@selector(onClose:)];
    cancel_btn.translatesAutoresizingMaskIntoConstraints = false;
    cancel_btn.keyEquivalent = @"\033";

    NSButton *const ok_btn = [NSButton buttonWithTitle:NSLocalizedStringFromTable(@"OK", @"Preferences", "")
                                                target:self
                                                action:@selector(onOK:)];
    ok_btn.translatesAutoresizingMaskIntoConstraints = false;
    ok_btn.keyEquivalent = @"\r";
    self.okButton = ok_btn;

    [content addSubview:card];
    [content addSubview:caption];
    [content addSubview:cancel_btn];
    [content addSubview:ok_btn];

    [NSLayoutConstraint activateConstraints:@[
        [content.widthAnchor constraintEqualToConstant:460.],

        [card.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:20.],
        [card.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-20.],
        [card.topAnchor constraintEqualToAnchor:content.topAnchor constant:18.],

        [caption.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:24.],
        [caption.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-24.],
        [caption.topAnchor constraintEqualToAnchor:card.bottomAnchor constant:8.],

        [ok_btn.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-20.],
        [ok_btn.topAnchor constraintEqualToAnchor:caption.bottomAnchor constant:14.],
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
    if( !self.Info )
        self.Info = [ExternalEditorInfo new];

    self.nameField.stringValue = self.Info.name ?: @"";
    self.pathField.stringValue = self.Info.path ?: @"";
    self.maskField.stringValue = self.Info.mask ?: @"";
    self.argumentsField.stringValue = self.Info.arguments ?: @"";
    self.onlyFilesCheckbox.state = self.Info.only_files ? NSControlStateValueOn : NSControlStateValueOff;
    self.terminalCheckbox.enabled = self.hasTerminal;
    self.terminalCheckbox.state =
        (self.hasTerminal && self.Info.terminal) ? NSControlStateValueOn : NSControlStateValueOff;
    [self updateValidation];
}

- (void)updateValidation
{
    const bool terminal_on = self.hasTerminal && (self.terminalCheckbox.state == NSControlStateValueOn);
    self.argumentsField.enabled = terminal_on;

    const bool valid = self.nameField.stringValue.length > 0 && self.pathField.stringValue.length > 0 &&
                       self.maskField.stringValue.length > 0;
    self.okButton.enabled = valid;
}

- (void)controlTextDidChange:(NSNotification *) [[maybe_unused]] _obj
{
    [self updateValidation];
}

- (void)onOptionChanged:(id) [[maybe_unused]] _sender
{
    [self updateValidation];
}

- (void)onClose:(id) [[maybe_unused]] _sender
{
    [self endSheet:NSModalResponseCancel];
}

- (void)onOK:(id) [[maybe_unused]] _sender
{
    self.Info.name = self.nameField.stringValue ?: @"";
    self.Info.path = self.pathField.stringValue ?: @"";
    self.Info.mask = self.maskField.stringValue ?: @"";
    self.Info.arguments = self.argumentsField.stringValue ?: @"";
    self.Info.only_files = (self.onlyFilesCheckbox.state == NSControlStateValueOn);
    self.Info.terminal = self.hasTerminal && (self.terminalCheckbox.state == NSControlStateValueOn);

    const char *const utf8_mask = self.Info.mask.UTF8String ?: "";
    if( !nc::utility::FileMask::IsWildCard(utf8_mask) ) {
        const auto ewc = nc::utility::FileMask::ToExtensionWildCard(utf8_mask);
        if( NSString *const replace = [NSString stringWithUTF8StdString:ewc] )
            self.Info.mask = replace;
    }

    [self endSheet:NSModalResponseOK];
}

- (void)onChoosePath:(id) [[maybe_unused]] _sender
{
    NSOpenPanel *const panel = [NSOpenPanel openPanel];
    panel.resolvesAliases = false;
    panel.canChooseDirectories = true;
    panel.canChooseFiles = true;
    panel.allowsMultipleSelection = false;
    panel.showsHiddenFiles = true;

    if( self.pathField.stringValue.length > 0 ) {
        panel.directoryURL = [[NSURL alloc] initFileURLWithPath:self.pathField.stringValue];
    }

    if( [panel runModal] == NSModalResponseOK ) {
        if( NSString *const chosen_path = panel.URL.path ) {
            self.pathField.stringValue = chosen_path;
            self.Info.path = chosen_path;

            if( NSString *const loc_name = [NSFileManager.defaultManager displayNameAtPath:chosen_path] ) {
                self.nameField.stringValue = loc_name;
                self.Info.name = loc_name;
            }
            [self updateValidation];
        }
    }
}

@end
