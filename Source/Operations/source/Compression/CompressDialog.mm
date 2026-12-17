// Copyright (C) 2019-2025 Michael Kazakov. Subject to GNU General Public License version 3.
#include "CompressDialog.h"
#include <Operations/Localizable.h>
#include <Utility/StringExtras.h>
#include <Utility/ObjCpp.h>
#include <Operations/FilenameTextControl.h>
#include "../Internal.h"

@interface NCOpsCompressDialog () <NSTextFieldDelegate, NSWindowDelegate>
@property(strong, nonatomic) NSButton *compressButton;
@property(strong, nonatomic) NSButton *cancelButton;
@property(strong, nonatomic) NSButton *protectWithPasswordCheckbox;
@property(strong, nonatomic) NSSecureTextField *passwordTextField;
@property(strong, nonatomic) NSTextField *destinationTextField;
@property(strong, nonatomic) NSTextField *destinationTitleTextField;
@property(nonatomic) bool protectWithPassword;
@property(nonatomic) bool validInput;
@property(nonatomic) NSString *destinationString;
@property(nonatomic) NSString *passwordString;

@end

@implementation NCOpsCompressDialog {
    std::vector<VFSListingItem> m_SourceItems;
    BOOL m_AllowsPassword;
    VFSHostPtr m_DestinationHost;
    std::string m_InitialDestination;
    std::string m_FinalDestination;
    std::string m_FinalPassword;
    std::shared_ptr<nc::ops::DirectoryPathAutoCompetion> m_AutoCompletion;
    NCFilepathAutoCompletionDelegate *m_AutoCompletionDelegate;
}

@synthesize destination = m_FinalDestination;
@synthesize password = m_FinalPassword;
@synthesize compressButton;
@synthesize cancelButton;
@synthesize protectWithPasswordCheckbox;
@synthesize passwordTextField;
@synthesize destinationTextField;
@synthesize destinationTitleTextField;
@synthesize protectWithPassword;
@synthesize validInput;
@synthesize destinationString;
@synthesize passwordString;

- (instancetype)initWithItems:(const std::vector<VFSListingItem> &)_source_items
               destinationVFS:(const VFSHostPtr &)_destination_host
           initialDestination:(const std::string &)_initial_destination
               allowsPassword:(bool)_allows_password
{
    self = [super initWithWindowNibName:@""];
    if( self ) {
        m_SourceItems = _source_items;
        m_AllowsPassword = _allows_password;
        m_DestinationHost = _destination_host;
        m_InitialDestination = _initial_destination;
        self.protectWithPassword = false;
        self.destinationString = [NSString stringWithUTF8StdString:m_InitialDestination];
        self.passwordString = @"";
        self.validInput = false;
        m_AutoCompletion = std::make_shared<nc::ops::DirectoryPathAutoCompletionImpl>(m_DestinationHost);
        m_AutoCompletionDelegate = [[NCFilepathAutoCompletionDelegate alloc] init];
        m_AutoCompletionDelegate.completion = m_AutoCompletion;
        m_AutoCompletionDelegate.isNativeVFS = m_DestinationHost->IsNativeFS();
        [self validate];
    }
    return self;
}

- (void)loadWindow
{
    using namespace nc::ops;
    const auto style = NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable |
                       NSWindowStyleMaskResizable;
    NSPanel *const panel = [[NSPanel alloc] initWithContentRect:NSMakeRect(0., 0., 541., 180.)
                                                      styleMask:style
                                                        backing:NSBackingStoreBuffered
                                                          defer:true];
    panel.releasedWhenClosed = false;
    panel.allowsToolTipsWhenApplicationIsInactive = false;
    panel.autorecalculatesKeyViewLoop = true;
    panel.delegate = self;

    NSView *const content = panel.contentView;

    NSTextField *const title_tf = [NSTextField labelWithString:NSLocalizedString(@"Compress items to:", "")];
    title_tf.translatesAutoresizingMaskIntoConstraints = false;
    title_tf.lineBreakMode = NSLineBreakByClipping;
    [content addSubview:title_tf];
    self.destinationTitleTextField = title_tf;

    NSTextField *const dest_tf = [[NSTextField alloc] initWithFrame:NSZeroRect];
    dest_tf.cell = [[NCFilenameTextCell alloc] initTextCell:@""];
    dest_tf.translatesAutoresizingMaskIntoConstraints = false;
    dest_tf.editable = true;
    dest_tf.selectable = true;
    dest_tf.bordered = true;
    dest_tf.bezeled = true;
    dest_tf.drawsBackground = true;
    dest_tf.font = [NSFont systemFontOfSize:NSFont.systemFontSize];
    dest_tf.usesSingleLineMode = true;
    dest_tf.cell.scrollable = true;
    dest_tf.cell.lineBreakMode = NSLineBreakByClipping;
    dest_tf.cell.sendsActionOnEndEditing = true;
    dest_tf.continuous = true;
    dest_tf.delegate = self;
    [content addSubview:dest_tf];
    self.destinationTextField = dest_tf;

    NSButton *const pwd_check = [NSButton checkboxWithTitle:NSLocalizedString(@"Protect with password:", "")
                                                     target:self
                                                     action:@selector(onProtectWithPassword:)];
    pwd_check.translatesAutoresizingMaskIntoConstraints = false;
    [content addSubview:pwd_check];
    self.protectWithPasswordCheckbox = pwd_check;

    NSSecureTextField *const pwd_tf = [[NSSecureTextField alloc] initWithFrame:NSZeroRect];
    pwd_tf.translatesAutoresizingMaskIntoConstraints = false;
    pwd_tf.controlSize = NSControlSizeSmall;
    pwd_tf.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
    pwd_tf.usesSingleLineMode = true;
    pwd_tf.cell.scrollable = true;
    pwd_tf.cell.lineBreakMode = NSLineBreakByClipping;
    pwd_tf.cell.sendsActionOnEndEditing = true;
    pwd_tf.continuous = true;
    pwd_tf.delegate = self;
    [content addSubview:pwd_tf];
    self.passwordTextField = pwd_tf;

    NSButton *const cancel_btn = [NSButton buttonWithTitle:NSLocalizedString(@"Cancel", "")
                                                    target:self
                                                    action:@selector(onCancel:)];
    cancel_btn.translatesAutoresizingMaskIntoConstraints = false;
    cancel_btn.bezelStyle = NSBezelStyleRounded;
    cancel_btn.keyEquivalent = @"\x1b";
    [content addSubview:cancel_btn];
    self.cancelButton = cancel_btn;

    NSButton *const compress_btn = [NSButton buttonWithTitle:NSLocalizedString(@"Compress", "")
                                                      target:self
                                                      action:@selector(onCompress:)];
    compress_btn.translatesAutoresizingMaskIntoConstraints = false;
    compress_btn.bezelStyle = NSBezelStyleRounded;
    compress_btn.keyEquivalent = @"\r";
    [content addSubview:compress_btn];
    self.compressButton = compress_btn;

    [NSLayoutConstraint activateConstraints:@[
        [title_tf.topAnchor constraintEqualToAnchor:content.topAnchor constant:20.],
        [title_tf.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:20.],
        [title_tf.trailingAnchor constraintLessThanOrEqualToAnchor:content.trailingAnchor constant:-20.],

        [dest_tf.topAnchor constraintEqualToAnchor:title_tf.bottomAnchor constant:6.],
        [dest_tf.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:20.],
        [dest_tf.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-20.],
        [dest_tf.widthAnchor constraintGreaterThanOrEqualToConstant:300.],
        [dest_tf.widthAnchor constraintLessThanOrEqualToConstant:1000.],

        [pwd_check.topAnchor constraintEqualToAnchor:dest_tf.bottomAnchor constant:16.],
        [pwd_check.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:20.],

        [pwd_tf.topAnchor constraintEqualToAnchor:pwd_check.bottomAnchor constant:6.],
        [pwd_tf.leadingAnchor constraintEqualToAnchor:pwd_check.leadingAnchor constant:24.],
        [pwd_tf.widthAnchor constraintEqualToConstant:200.],

        [cancel_btn.topAnchor constraintEqualToAnchor:pwd_tf.bottomAnchor constant:16.],
        [cancel_btn.widthAnchor constraintGreaterThanOrEqualToConstant:80.],

        [compress_btn.leadingAnchor constraintEqualToAnchor:cancel_btn.trailingAnchor constant:12.],
        [compress_btn.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-20.],
        [compress_btn.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-20.],
        [compress_btn.firstBaselineAnchor constraintEqualToAnchor:cancel_btn.firstBaselineAnchor],
        [compress_btn.widthAnchor constraintGreaterThanOrEqualToConstant:80.],
    ]];

    panel.initialFirstResponder = dest_tf;
    self.window = panel;
}

- (void)windowDidLoad
{
    using namespace nc::ops;
    [super windowDidLoad];
    const auto amount = static_cast<int>(m_SourceItems.size());
    if( amount > 1 )
        self.destinationTitleTextField.stringValue = [NSString
            stringWithFormat:localizable::CompressionDiaglogCompressItemsToTitle(), [NSNumber numberWithInt:amount]];
    else
        self.destinationTitleTextField.stringValue = [NSString
            stringWithFormat:localizable::CompressionDiaglogCompressItemToTitle(), m_SourceItems.front().FilenameNS()];

    self.destinationTextField.stringValue = self.destinationString ?: @"";
    self.passwordTextField.stringValue = self.passwordString ?: @"";
    self.protectWithPasswordCheckbox.state = self.protectWithPassword ? NSControlStateValueOn : NSControlStateValueOff;

    if( !m_AllowsPassword ) {
        // Only the zip container can protect its payload; the other formats would silently ignore
        // the password, so it must not be offered for them.
        self.protectWithPasswordCheckbox.enabled = NO;
        self.protectWithPasswordCheckbox.state = NSControlStateValueOff;
        self.protectWithPasswordCheckbox.toolTip = localizable::CompressionDiaglogPasswordRequiresZip();
        self.passwordTextField.enabled = NO;
        self.passwordTextField.stringValue = @"";
        self.protectWithPassword = false;
    }
    [self validate];
}

- (void)validate
{
    if( self.isWindowLoaded ) {
        self.destinationString = self.destinationTextField.stringValue ?: @"";
        self.passwordString = self.passwordTextField.stringValue ?: @"";
        self.protectWithPassword =
            (self.protectWithPasswordCheckbox.state == NSControlStateValueOn) && m_AllowsPassword;
    }
    bool valid = true;
    if( self.destinationString.length == 0 )
        valid = false;
    if( self.protectWithPassword && self.passwordString.length == 0 )
        valid = false;
    self.validInput = valid;
    if( self.isWindowLoaded ) {
        self.passwordTextField.enabled = self.protectWithPassword && m_AllowsPassword;
        self.compressButton.enabled = valid;
    }
}

- (IBAction)onCompress:(id) [[maybe_unused]] _sender
{
    [self validate];
    if( !self.validInput )
        return;

    const char *const dest_utf8 = self.destinationString.decomposedStringWithCanonicalMapping.UTF8String;
    m_FinalDestination = dest_utf8 ? dest_utf8 : "";

    if( self.protectWithPassword ) {
        const char *const pass_utf8 = self.passwordString.UTF8String;
        m_FinalPassword = pass_utf8 ? pass_utf8 : "";
    }

    [self.window.sheetParent endSheet:self.window returnCode:NSModalResponseOK];
}

- (IBAction)onCancel:(id) [[maybe_unused]] _sender
{
    [self.window.sheetParent endSheet:self.window returnCode:NSModalResponseCancel];
}

- (void)controlTextDidChange:(NSNotification *)notification
{
    if( nc::objc_cast<NSTextField>(notification.object) == self.destinationTextField ||
        nc::objc_cast<NSTextField>(notification.object) == self.passwordTextField )
        [self validate];
}

- (IBAction)onProtectWithPassword:(id) [[maybe_unused]] _sender
{
    [self validate];
}

- (BOOL)control:(NSControl *)_control textView:(NSTextView *)_text_view doCommandBySelector:(SEL)_command_selector
{
    if( _control == self.destinationTextField && _command_selector == @selector(complete:) ) {
        return [m_AutoCompletionDelegate control:_control textView:_text_view doCommandBySelector:_command_selector];
    }
    return false;
}

@end
