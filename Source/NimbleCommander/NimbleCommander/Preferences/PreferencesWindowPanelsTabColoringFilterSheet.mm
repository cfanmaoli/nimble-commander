// Copyright (C) 2014-2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#include "PreferencesWindowPanelsTabColoringFilterSheet.h"
#include "SettingsModernUI.h"
#include <Utility/StringExtras.h>

using nc::base::indeterminate;
using nc::base::tribool;

namespace {

NSControlStateValue TriboolToState(tribool _val)
{
    if( _val == false )
        return NSControlStateValueOff;
    if( _val == true )
        return NSControlStateValueOn;
    return NSControlStateValueMixed;
}

tribool StateToTribool(NSControlStateValue _val)
{
    if( _val == NSControlStateValueOn )
        return true;
    if( _val == NSControlStateValueOff )
        return false;
    return indeterminate;
}

NSButton *MakeTriStateCheckbox(NSString *_title_key)
{
    NSButton *const cb = [NSButton checkboxWithTitle:NSLocalizedStringFromTable(_title_key, @"Preferences", "")
                                              target:nil
                                              action:nil];
    cb.translatesAutoresizingMaskIntoConstraints = false;
    cb.font = [NSFont systemFontOfSize:13.];
    cb.allowsMixedState = true;
    return cb;
}

} // namespace

@interface PreferencesWindowPanelsTabColoringFilterSheet ()
@property(nonatomic) NSButton *executable;
@property(nonatomic) NSButton *hidden;
@property(nonatomic) NSButton *directory;
@property(nonatomic) NSButton *symlink;
@property(nonatomic) NSButton *regular;
@property(nonatomic) NSButton *selected;
@property(nonatomic) NSTextField *mask;
@end

@implementation PreferencesWindowPanelsTabColoringFilterSheet {
    nc::panel::PresentationItemsColoringFilter m_Filter;
}

@synthesize executable;
@synthesize hidden;
@synthesize directory;
@synthesize symlink;
@synthesize regular;
@synthesize selected;
@synthesize mask;

- (instancetype)initWithFilter:(nc::panel::PresentationItemsColoringFilter)_filter
{
    self = [super initWithWindow:nil];
    if( self ) {
        m_Filter = std::move(_filter);
    }
    return self;
}

- (void)loadWindow
{
    NSPanel *const panel = [[NSPanel alloc] initWithContentRect:NSMakeRect(0., 0., 360., 220.)
                                                      styleMask:NSWindowStyleMaskTitled
                                                        backing:NSBackingStoreBuffered
                                                          defer:false];
    panel.backgroundColor = NCSettingsPalette.detailBackground;
    panel.autorecalculatesKeyViewLoop = true;

    NSView *const content = [[NSView alloc] initWithFrame:NSZeroRect];
    content.translatesAutoresizingMaskIntoConstraints = false;

    NSTextField *const mask_field = [[NSTextField alloc] initWithFrame:NSZeroRect];
    mask_field.translatesAutoresizingMaskIntoConstraints = false;
    mask_field.font = [NSFont monospacedSystemFontOfSize:12. weight:NSFontWeightRegular];
    mask_field.bezeled = true;
    mask_field.bezelStyle = NSTextFieldRoundedBezel;
    mask_field.usesSingleLineMode = true;
    mask_field.cell.scrollable = true;
    [mask_field.widthAnchor constraintEqualToConstant:175.].active = true;
    self.mask = mask_field;

    self.directory = MakeTriStateCheckbox(@"Directory");
    self.symlink = MakeTriStateCheckbox(@"Symbolic link");
    self.regular = MakeTriStateCheckbox(@"Regular file");
    self.hidden = MakeTriStateCheckbox(@"Hidden");
    self.selected = MakeTriStateCheckbox(@"Selected");
    self.executable = MakeTriStateCheckbox(@"Executable");

    NSView *const flags_row = [[NSView alloc] initWithFrame:NSZeroRect];
    flags_row.translatesAutoresizingMaskIntoConstraints = false;

    NSTextField *const flags_label =
        [NSTextField labelWithString:NSLocalizedStringFromTable(@"Flags:", @"Preferences", "")];
    flags_label.translatesAutoresizingMaskIntoConstraints = false;
    flags_label.font = [NSFont systemFontOfSize:12. weight:NSFontWeightMedium];
    flags_label.textColor = NCSettingsPalette.secondaryText;

    NSStackView *const left_col = [NSStackView stackViewWithViews:@[self.directory, self.symlink, self.regular]];
    left_col.translatesAutoresizingMaskIntoConstraints = false;
    left_col.orientation = NSUserInterfaceLayoutOrientationVertical;
    left_col.alignment = NSLayoutAttributeLeading;
    left_col.spacing = 8.;

    NSStackView *const right_col = [NSStackView stackViewWithViews:@[self.hidden, self.selected, self.executable]];
    right_col.translatesAutoresizingMaskIntoConstraints = false;
    right_col.orientation = NSUserInterfaceLayoutOrientationVertical;
    right_col.alignment = NSLayoutAttributeLeading;
    right_col.spacing = 8.;

    [flags_row addSubview:flags_label];
    [flags_row addSubview:left_col];
    [flags_row addSubview:right_col];

    [NSLayoutConstraint activateConstraints:@[
        [flags_label.leadingAnchor constraintEqualToAnchor:flags_row.leadingAnchor constant:16.],
        [flags_label.topAnchor constraintEqualToAnchor:flags_row.topAnchor constant:12.],

        [left_col.leadingAnchor constraintEqualToAnchor:flags_row.leadingAnchor constant:16.],
        [left_col.topAnchor constraintEqualToAnchor:flags_label.bottomAnchor constant:8.],
        [flags_row.bottomAnchor constraintEqualToAnchor:left_col.bottomAnchor constant:14.],

        [right_col.leadingAnchor constraintEqualToAnchor:flags_row.centerXAnchor constant:8.],
        [right_col.trailingAnchor constraintLessThanOrEqualToAnchor:flags_row.trailingAnchor constant:-16.],
        [right_col.topAnchor constraintEqualToAnchor:left_col.topAnchor],
        [left_col.trailingAnchor constraintLessThanOrEqualToAnchor:right_col.leadingAnchor constant:-12.],
    ]];

    NCSettingsCard *const card = [[NCSettingsCard alloc] initWithFrame:NSZeroRect];
    [card addRow:[NCSettingsRow rowWithTitle:NSLocalizedStringFromTable(@"Filename mask:", @"Preferences", "")
                                    subtitle:nil
                                trailingView:mask_field]];
    [card addRow:flags_row];

    NSButton *const cancel_btn = [NSButton buttonWithTitle:NSLocalizedStringFromTable(@"Cancel", @"Preferences", "")
                                                    target:self
                                                    action:@selector(cancelOperation:)];
    cancel_btn.translatesAutoresizingMaskIntoConstraints = false;
    cancel_btn.keyEquivalent = @"\033";

    NSButton *const ok_btn = [NSButton buttonWithTitle:NSLocalizedStringFromTable(@"OK", @"Preferences", "")
                                                target:self
                                                action:@selector(onOK:)];
    ok_btn.translatesAutoresizingMaskIntoConstraints = false;
    ok_btn.keyEquivalent = @"\r";

    [content addSubview:card];
    [content addSubview:cancel_btn];
    [content addSubview:ok_btn];

    [NSLayoutConstraint activateConstraints:@[
        [content.widthAnchor constraintEqualToConstant:360.],

        [card.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:20.],
        [card.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-20.],
        [card.topAnchor constraintEqualToAnchor:content.topAnchor constant:18.],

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
    self.executable.state = TriboolToState(m_Filter.executable);
    self.hidden.state = TriboolToState(m_Filter.hidden);
    self.directory.state = TriboolToState(m_Filter.directory);
    self.symlink.state = TriboolToState(m_Filter.symlink);
    self.regular.state = TriboolToState(m_Filter.reg);
    self.selected.state = TriboolToState(m_Filter.selected);
    self.mask.stringValue = [NSString stringWithUTF8StdString:m_Filter.mask.Mask()] ?: @"";
}

- (void)cancelOperation:(id) [[maybe_unused]] _sender
{
    [self endSheet:NSModalResponseCancel];
}

- (void)onOK:(id) [[maybe_unused]] _sender
{
    m_Filter.executable = StateToTribool(self.executable.state);
    m_Filter.hidden = StateToTribool(self.hidden.state);
    m_Filter.directory = StateToTribool(self.directory.state);
    m_Filter.symlink = StateToTribool(self.symlink.state);
    m_Filter.reg = StateToTribool(self.regular.state);
    m_Filter.selected = StateToTribool(self.selected.state);
    NSString *mask_str = self.mask.stringValue ?: @"";
    const char *const utf8_mask = mask_str.UTF8String ?: "";
    if( !nc::utility::FileMask::IsWildCard(utf8_mask) ) {
        const auto wc = nc::utility::FileMask::ToExtensionWildCard(utf8_mask);
        if( NSString *const replace = [NSString stringWithUTF8StdString:wc] )
            mask_str = replace;
    }
    m_Filter.mask = nc::utility::FileMask(mask_str.UTF8String ?: "");
    [self endSheet:NSModalResponseOK];
}

- (nc::panel::PresentationItemsColoringFilter)filter
{
    return m_Filter;
}

@end
