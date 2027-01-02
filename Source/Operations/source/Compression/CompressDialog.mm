// Copyright (C) 2019-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "CompressDialog.h"
#include <Operations/Localizable.h>
#include <Utility/StringExtras.h>
#include <Utility/ObjCpp.h>
#include <Operations/FilenameTextControl.h>
#include "../Internal.h"

namespace {

NSArray<NSDictionary<NSString *, NSString *> *> *CompressDialogFormatItems()
{
    return @[
        @{@"value": @"zip", @"title": @"Zip"},
        @{@"value": @"7z", @"title": @"7z"},
        @{@"value": @"tar", @"title": @"Tar"},
    ];
}

NSArray<NSDictionary<NSString *, NSString *> *> *CompressDialogMethodItemsForFormat(NSString *_format)
{
    if( [_format isEqualToString:@"tar"] )
        return @[
            @{@"value": @"none", @"title": @"None"},
            @{@"value": @"gzip", @"title": @"Gzip"},
            @{@"value": @"bzip2", @"title": @"Bzip2"},
            @{@"value": @"xz", @"title": @"Xz"},
            @{@"value": @"zstd", @"title": @"Zstd"},
        ];

    return @[
        @{@"value": @"store", @"title": @"Store"},
        @{@"value": @"deflate", @"title": @"Deflate"},
        @{@"value": @"bzip2", @"title": @"Bzip2"},
        @{@"value": @"lzma", @"title": @"LZMA"},
        @{@"value": @"zstd", @"title": @"Zstd"},
    ];
}

NSString *CompressDialogDefaultMethodForFormat(NSString *_format)
{
    if( [_format isEqualToString:@"tar"] )
        return @"none";
    if( [_format isEqualToString:@"7z"] )
        return @"lzma";
    return @"deflate";
}

void CompressDialogAddPopUpItem(NSPopUpButton *_popup, NSString *_title, id _represented_object)
{
    [_popup addItemWithTitle:_title];
    _popup.lastItem.representedObject = _represented_object;
}

NSString *CompressDialogSelectedString(NSPopUpButton *_popup)
{
    return nc::objc_cast<NSString>(_popup.selectedItem.representedObject);
}

void CompressDialogSelectValue(NSPopUpButton *_popup, id _value)
{
    for( NSMenuItem *item in _popup.itemArray )
        if( [item.representedObject isEqual:_value] ) {
            [_popup selectItem:item];
            return;
        }
}

} // namespace

@interface NCOpsCompressDialog () <NSTextFieldDelegate, NSWindowDelegate>
@property(strong, nonatomic) NSButton *compressButton;
@property(strong, nonatomic) NSButton *cancelButton;
@property(strong, nonatomic) NSButton *protectWithPasswordCheckbox;
@property(strong, nonatomic) NSSecureTextField *passwordTextField;
@property(strong, nonatomic) NSTextField *destinationTextField;
@property(strong, nonatomic) NSTextField *destinationTitleTextField;
@property(strong, nonatomic) NSPopUpButton *formatPopUp;
@property(strong, nonatomic) NSPopUpButton *methodPopUp;
@property(strong, nonatomic) NSPopUpButton *levelPopUp;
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
    nc::ops::CompressionOptions m_Options;
    std::shared_ptr<nc::ops::DirectoryPathAutoCompetion> m_AutoCompletion;
    NCFilepathAutoCompletionDelegate *m_AutoCompletionDelegate;
}

@synthesize destination = m_FinalDestination;
@synthesize password = m_FinalPassword;
@synthesize options = m_Options;
@synthesize compressButton;
@synthesize cancelButton;
@synthesize protectWithPasswordCheckbox;
@synthesize passwordTextField;
@synthesize destinationTextField;
@synthesize destinationTitleTextField;
@synthesize formatPopUp;
@synthesize methodPopUp;
@synthesize levelPopUp;
@synthesize protectWithPassword;
@synthesize validInput;
@synthesize destinationString;
@synthesize passwordString;

- (instancetype)initWithItems:(const std::vector<VFSListingItem> &)_source_items
               destinationVFS:(const VFSHostPtr &)_destination_host
           initialDestination:(const std::string &)_initial_destination
               initialOptions:(nc::ops::CompressionOptions)_initial_options
{
    self = [super initWithWindowNibName:@""];
    if( self ) {
        m_SourceItems = _source_items;
        m_Options = nc::ops::ResolveCompressionOptions(nc::ops::CompressionFormatName(_initial_options.format),
                                                       nc::ops::CompressionMethodName(_initial_options.method),
                                                       _initial_options.level);
        m_AllowsPassword = (m_Options.format == nc::ops::CompressionFormat::zip);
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

- (instancetype)initWithItems:(const std::vector<VFSListingItem> &)_source_items
               destinationVFS:(const VFSHostPtr &)_destination_host
           initialDestination:(const std::string &)_initial_destination
               allowsPassword:(bool)_allows_password
{
    nc::ops::CompressionOptions opts;
    if( _allows_password ) {
        opts.format = nc::ops::CompressionFormat::zip;
        opts.method = nc::ops::CompressionMethod::deflate;
    }
    else {
        opts.format = nc::ops::CompressionFormat::sevenzip;
        opts.method = nc::ops::CompressionMethod::lzma;
    }
    return [self initWithItems:_source_items
                destinationVFS:_destination_host
            initialDestination:_initial_destination
                initialOptions:opts];
}

- (void)loadWindow
{
    using namespace nc::ops;
    const auto style = NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable |
                       NSWindowStyleMaskResizable;
    NSPanel *const panel = [[NSPanel alloc] initWithContentRect:NSMakeRect(0., 0., 541., 216.)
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

    NSTextField *const format_lbl = [NSTextField labelWithString:localizable::CompressionDialogFormatLabel()];
    format_lbl.translatesAutoresizingMaskIntoConstraints = false;
    format_lbl.controlSize = NSControlSizeSmall;
    format_lbl.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
    [content addSubview:format_lbl];

    NSPopUpButton *const format_popup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    format_popup.translatesAutoresizingMaskIntoConstraints = false;
    format_popup.controlSize = NSControlSizeSmall;
    format_popup.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
    for( NSDictionary<NSString *, NSString *> *item in CompressDialogFormatItems() )
        CompressDialogAddPopUpItem(format_popup, item[@"title"], item[@"value"]);
    format_popup.target = self;
    format_popup.action = @selector(onFormatChanged:);
    [content addSubview:format_popup];
    self.formatPopUp = format_popup;

    NSTextField *const method_lbl = [NSTextField labelWithString:localizable::CompressionDialogAlgorithmLabel()];
    method_lbl.translatesAutoresizingMaskIntoConstraints = false;
    method_lbl.controlSize = NSControlSizeSmall;
    method_lbl.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
    [content addSubview:method_lbl];

    NSPopUpButton *const method_popup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    method_popup.translatesAutoresizingMaskIntoConstraints = false;
    method_popup.controlSize = NSControlSizeSmall;
    method_popup.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
    method_popup.target = self;
    method_popup.action = @selector(onMethodChanged:);
    [content addSubview:method_popup];
    self.methodPopUp = method_popup;

    NSTextField *const level_lbl = [NSTextField labelWithString:localizable::CompressionDialogLevelLabel()];
    level_lbl.translatesAutoresizingMaskIntoConstraints = false;
    level_lbl.controlSize = NSControlSizeSmall;
    level_lbl.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
    [content addSubview:level_lbl];

    NSPopUpButton *const level_popup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    level_popup.translatesAutoresizingMaskIntoConstraints = false;
    level_popup.controlSize = NSControlSizeSmall;
    level_popup.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
    for( int level = 1; level <= 9; ++level )
        CompressDialogAddPopUpItem(level_popup, [NSString stringWithFormat:@"%d", level], @(level));
    level_popup.target = self;
    level_popup.action = @selector(onLevelChanged:);
    [content addSubview:level_popup];
    self.levelPopUp = level_popup;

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
        [dest_tf.widthAnchor constraintGreaterThanOrEqualToConstant:440.],
        [dest_tf.widthAnchor constraintLessThanOrEqualToConstant:1000.],

        [format_popup.topAnchor constraintEqualToAnchor:dest_tf.bottomAnchor constant:12.],
        [format_lbl.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:20.],
        [format_lbl.firstBaselineAnchor constraintEqualToAnchor:format_popup.firstBaselineAnchor],
        [format_popup.leadingAnchor constraintEqualToAnchor:format_lbl.trailingAnchor constant:6.],
        [format_popup.widthAnchor constraintGreaterThanOrEqualToConstant:72.],

        [method_lbl.leadingAnchor constraintEqualToAnchor:format_popup.trailingAnchor constant:14.],
        [method_lbl.firstBaselineAnchor constraintEqualToAnchor:format_popup.firstBaselineAnchor],
        [method_popup.leadingAnchor constraintEqualToAnchor:method_lbl.trailingAnchor constant:6.],
        [method_popup.firstBaselineAnchor constraintEqualToAnchor:format_popup.firstBaselineAnchor],
        [method_popup.widthAnchor constraintGreaterThanOrEqualToConstant:92.],

        [level_lbl.leadingAnchor constraintEqualToAnchor:method_popup.trailingAnchor constant:14.],
        [level_lbl.firstBaselineAnchor constraintEqualToAnchor:format_popup.firstBaselineAnchor],
        [level_popup.leadingAnchor constraintEqualToAnchor:level_lbl.trailingAnchor constant:6.],
        [level_popup.firstBaselineAnchor constraintEqualToAnchor:format_popup.firstBaselineAnchor],
        [level_popup.widthAnchor constraintGreaterThanOrEqualToConstant:56.],
        [level_popup.trailingAnchor constraintLessThanOrEqualToAnchor:content.trailingAnchor constant:-20.],

        [pwd_check.topAnchor constraintEqualToAnchor:format_popup.bottomAnchor constant:14.],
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

    NSString *const format = [NSString stringWithUTF8String:CompressionFormatName(m_Options.format)];
    NSString *const method = [NSString stringWithUTF8String:CompressionMethodName(m_Options.method)];
    CompressDialogSelectValue(self.formatPopUp, format);
    [self rebuildMethodPopUpForFormat:format preferredMethod:method];
    CompressDialogSelectValue(self.levelPopUp, @(m_Options.level));

    [self syncOptionsControls];
    [self validate];
}

- (void)rebuildMethodPopUpForFormat:(NSString *)_format preferredMethod:(NSString *)_preferred_method
{
    [self.methodPopUp removeAllItems];
    bool preferred_exists = false;
    for( NSDictionary<NSString *, NSString *> *item in CompressDialogMethodItemsForFormat(_format) ) {
        CompressDialogAddPopUpItem(self.methodPopUp, item[@"title"], item[@"value"]);
        if( [item[@"value"] isEqualToString:_preferred_method] )
            preferred_exists = true;
    }
    CompressDialogSelectValue(self.methodPopUp,
                              preferred_exists ? _preferred_method : CompressDialogDefaultMethodForFormat(_format));
}

- (void)syncOptionsControls
{
    NSString *const format_str = CompressDialogSelectedString(self.formatPopUp) ?: @"zip";
    NSString *const method_str = CompressDialogSelectedString(self.methodPopUp) ?: @"deflate";
    const int level = [self.levelPopUp.selectedItem.representedObject intValue];
    m_Options = nc::ops::ResolveCompressionOptions(format_str.UTF8String, method_str.UTF8String, level);

    const bool level_enabled =
        (m_Options.method != nc::ops::CompressionMethod::store && m_Options.method != nc::ops::CompressionMethod::none);
    self.levelPopUp.enabled = level_enabled;

    m_AllowsPassword = (m_Options.format == nc::ops::CompressionFormat::zip);
    if( m_AllowsPassword ) {
        self.protectWithPasswordCheckbox.enabled = YES;
        self.protectWithPasswordCheckbox.toolTip = nil;
    }
    else {
        // Only the zip container can protect its payload; the other formats would silently ignore
        // the password, so it must not be offered for them.
        self.protectWithPasswordCheckbox.enabled = NO;
        self.protectWithPasswordCheckbox.state = NSControlStateValueOff;
        self.protectWithPasswordCheckbox.toolTip = nc::ops::localizable::CompressionDiaglogPasswordRequiresZip();
        self.passwordTextField.enabled = NO;
        self.passwordTextField.stringValue = @"";
        self.passwordString = @"";
        self.protectWithPassword = false;
    }
}

- (IBAction)onFormatChanged:(id) [[maybe_unused]] _sender
{
    NSString *const format = CompressDialogSelectedString(self.formatPopUp) ?: @"zip";
    NSString *const prev_method = CompressDialogSelectedString(self.methodPopUp) ?: @"deflate";
    [self rebuildMethodPopUpForFormat:format preferredMethod:prev_method];
    [self syncOptionsControls];
    [self validate];
}

- (IBAction)onMethodChanged:(id) [[maybe_unused]] _sender
{
    [self syncOptionsControls];
    [self validate];
}

- (IBAction)onLevelChanged:(id) [[maybe_unused]] _sender
{
    [self syncOptionsControls];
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
    if( self.isWindowLoaded )
        [self syncOptionsControls];
    [self validate];
    if( !self.validInput )
        return;

    const char *const dest_utf8 = self.destinationString.decomposedStringWithCanonicalMapping.UTF8String;
    m_FinalDestination = dest_utf8 ? dest_utf8 : "";

    if( self.protectWithPassword && m_AllowsPassword ) {
        const char *const pass_utf8 = self.passwordString.UTF8String;
        m_FinalPassword = pass_utf8 ? pass_utf8 : "";
    }
    else {
        m_FinalPassword.clear();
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
