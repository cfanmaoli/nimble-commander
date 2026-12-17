// Copyright (C) 2017-2025 Michael Kazakov. Subject to GNU General Public License version 3.
#include <Base/CommonPaths.h>
#include <Base/algo.h>
#include "../Internal.h"
#include "DisclosureViewController.h"
#include "CopyingDialog.h"
#include "Copying.h"
#include <Operations/Localizable.h>
#include <Utility/StringExtras.h>
#include <Utility/ObjCpp.h>
#include <Operations/FilenameTextControl.h>

// removes entries of ".." and "."
// quite a bad implementation with O(n^2) complexity and possibly some allocations
static std::string CopyingDialogMakeCanonicPath(std::string _input)
{
    using namespace std::literals;

    const auto dotdot = "/../"s;
    auto pos = _input.find(dotdot);
    if( pos != std::string::npos && pos > 0 ) {
        const auto sl = _input.rfind('/', pos - 1);
        if( sl != std::string::npos ) {
            _input.erase(sl + 1, pos - sl + dotdot.size() - 1);
            return CopyingDialogMakeCanonicPath(std::move(_input));
        }
    }

    const auto dot = "/./"s;
    pos = _input.find(dot);
    if( pos != std::string::npos ) {
        _input.erase(pos, 2);
        return CopyingDialogMakeCanonicPath(std::move(_input));
    }

    return _input;
}

@interface NCOpsCopyingDialog () <NSTextFieldDelegate, NSWindowDelegate>

@property(strong, nonatomic) NSButton *CopyButton;
@property(strong, nonatomic) NSTextField *TextField;
@property(strong, nonatomic) NSTextField *DescriptionText;
@property(strong, nonatomic) NSButton *PreserveSymlinksCheckbox;
@property(strong, nonatomic) NSButton *CopyXattrsCheckbox;
@property(strong, nonatomic) NSButton *CopyFileTimesCheckbox;
@property(strong, nonatomic) NSButton *CopyUNIXFlagsCheckbox;
@property(strong, nonatomic) NSButton *CopyUnixOwnersCheckbox;
@property(nonatomic) bool isValidInput;
@property(strong, nonatomic) DisclosureViewController *DisclosedViewController;
@property(strong, nonatomic) NSStackView *StackView;
@property(strong, nonatomic) NSView *PathPart;
@property(strong, nonatomic) NSView *ButtonsPart;
@property(strong, nonatomic) NSPopUpButton *VerifySetting;

@end

@implementation NCOpsCopyingDialog {
    std::vector<VFSListingItem> m_SourceItems;
    VFSHostPtr m_SourceHost;       // can be nullptr in case of non-uniform listing
    std::string m_SourceDirectory; // may be "" if SourceHost is nullptr
    std::string m_InitialDestination;
    VFSHostPtr m_DestinationHost; // can be nullptr in case of non-uniform listing
    nc::ops::CopyingOptions m_Options;

    std::string m_ResultDestination;
    VFSHostPtr m_ResultHost;

    std::shared_ptr<nc::ops::DirectoryPathAutoCompetion> m_AutoCompletion;
    NCFilepathAutoCompletionDelegate *m_AutoCompletionDelegate;
}

@synthesize resultDestination = m_ResultDestination;
@synthesize resultHost = m_ResultHost;
@synthesize resultOptions = m_Options;
@synthesize CopyButton;
@synthesize TextField;
@synthesize DescriptionText;
@synthesize PreserveSymlinksCheckbox;
@synthesize CopyXattrsCheckbox;
@synthesize CopyFileTimesCheckbox;
@synthesize CopyUNIXFlagsCheckbox;
@synthesize CopyUnixOwnersCheckbox;
@synthesize isValidInput;
@synthesize DisclosedViewController;
@synthesize StackView;
@synthesize PathPart;
@synthesize ButtonsPart;
@synthesize VerifySetting;

- (instancetype)initWithItems:(std::vector<VFSListingItem>)_source_items
                    sourceVFS:(const VFSHostPtr &)_source_host
              sourceDirectory:(const std::string &)_source_directory
           initialDestination:(const std::string &)_initial_destination
               destinationVFS:(const VFSHostPtr &)_destination_host
             operationOptions:(const nc::ops::CopyingOptions &)_options
{
    self = [super initWithWindowNibName:@""];
    if( self ) {
        m_SourceItems = std::move(_source_items);
        m_SourceDirectory = _source_directory;
        m_SourceHost = _source_host;
        m_InitialDestination = _initial_destination;
        m_DestinationHost = _destination_host;
        m_Options = _options;
        if( m_DestinationHost ) {
            m_AutoCompletion = std::make_shared<nc::ops::DirectoryPathAutoCompletionImpl>(m_DestinationHost);
            m_AutoCompletionDelegate = [[NCFilepathAutoCompletionDelegate alloc] init];
            m_AutoCompletionDelegate.completion = m_AutoCompletion;
            m_AutoCompletionDelegate.isNativeVFS = m_DestinationHost->IsNativeFS();
        }

        self.isValidInput = [self validateInput:_initial_destination];
    }
    return self;
}

- (void)loadWindow
{
    using namespace nc::ops;
    const auto style = NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable |
                       NSWindowStyleMaskResizable;
    NSPanel *const panel = [[NSPanel alloc] initWithContentRect:NSMakeRect(0., 0., 485., 100.)
                                                      styleMask:style
                                                        backing:NSBackingStoreBuffered
                                                          defer:true];
    panel.releasedWhenClosed = false;
    panel.autorecalculatesKeyViewLoop = true;
    panel.allowsToolTipsWhenApplicationIsInactive = false;
    panel.delegate = self;

    NSView *const content = panel.contentView;

    NSStackView *const stack = [[NSStackView alloc] initWithFrame:NSZeroRect];
    stack.translatesAutoresizingMaskIntoConstraints = false;
    stack.orientation = NSUserInterfaceLayoutOrientationVertical;
    stack.alignment = NSLayoutAttributeCenterX;
    stack.spacing = 0.;
    [stack setHuggingPriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];
    [stack setHuggingPriority:NSLayoutPriorityDefaultHigh forOrientation:NSLayoutConstraintOrientationVertical];
    [content addSubview:stack];
    self.StackView = stack;

    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:content.topAnchor],
        [stack.bottomAnchor constraintEqualToAnchor:content.bottomAnchor],
        [stack.leadingAnchor constraintEqualToAnchor:content.leadingAnchor],
        [stack.trailingAnchor constraintEqualToAnchor:content.trailingAnchor],
        [stack.widthAnchor constraintGreaterThanOrEqualToConstant:100.],
        [stack.heightAnchor constraintGreaterThanOrEqualToConstant:100.],
    ]];

    // Path part
    NSView *const path_part = [[NSView alloc] initWithFrame:NSZeroRect];
    path_part.translatesAutoresizingMaskIntoConstraints = false;

    NSTextField *const desc_tf = [NSTextField labelWithString:@""];
    desc_tf.translatesAutoresizingMaskIntoConstraints = false;
    desc_tf.usesSingleLineMode = true;
    desc_tf.lineBreakMode = NSLineBreakByTruncatingTail;
    [desc_tf setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow
                                      forOrientation:NSLayoutConstraintOrientationHorizontal];
    [path_part addSubview:desc_tf];
    self.DescriptionText = desc_tf;

    NSTextField *const path_tf = [[NSTextField alloc] initWithFrame:NSZeroRect];
    path_tf.cell = [[NCFilenameTextCell alloc] initTextCell:@""];
    path_tf.translatesAutoresizingMaskIntoConstraints = false;
    path_tf.editable = true;
    path_tf.selectable = true;
    path_tf.bordered = true;
    path_tf.bezeled = true;
    path_tf.drawsBackground = true;
    path_tf.font = [NSFont systemFontOfSize:NSFont.systemFontSize];
    path_tf.usesSingleLineMode = true;
    path_tf.cell.scrollable = true;
    path_tf.cell.lineBreakMode = NSLineBreakByClipping;
    path_tf.cell.sendsActionOnEndEditing = true;
    path_tf.delegate = self;
    [path_part addSubview:path_tf];
    self.TextField = path_tf;

    [NSLayoutConstraint activateConstraints:@[
        [desc_tf.topAnchor constraintEqualToAnchor:path_part.topAnchor constant:20.],
        [desc_tf.leadingAnchor constraintEqualToAnchor:path_part.leadingAnchor constant:20.],
        [desc_tf.trailingAnchor constraintLessThanOrEqualToAnchor:path_part.trailingAnchor constant:-20.],
        [desc_tf.widthAnchor constraintGreaterThanOrEqualToConstant:100.],

        [path_tf.topAnchor constraintEqualToAnchor:desc_tf.bottomAnchor constant:8.],
        [path_tf.leadingAnchor constraintEqualToAnchor:path_part.leadingAnchor constant:20.],
        [path_tf.trailingAnchor constraintEqualToAnchor:path_part.trailingAnchor constant:-20.],
        [path_tf.bottomAnchor constraintEqualToAnchor:path_part.bottomAnchor constant:-6.],
        [path_tf.widthAnchor constraintGreaterThanOrEqualToConstant:300.],
    ]];
    self.PathPart = path_part;

    // Advanced options disclosed content
    NSView *const adv_view = [[NSView alloc] initWithFrame:NSMakeRect(0., 0., 384., 147.)];
    adv_view.translatesAutoresizingMaskIntoConstraints = false;

    NSBox *const top_sep = [[NSBox alloc] initWithFrame:NSZeroRect];
    top_sep.translatesAutoresizingMaskIntoConstraints = false;
    top_sep.boxType = NSBoxSeparator;
    [adv_view addSubview:top_sep];

    auto make_check = ^(NSString *title, bool on) {
      NSButton *const cb = [NSButton checkboxWithTitle:title target:nil action:nil];
      cb.translatesAutoresizingMaskIntoConstraints = false;
      cb.state = on ? NSControlStateValueOn : NSControlStateValueOff;
      [cb setContentHuggingPriority:751. forOrientation:NSLayoutConstraintOrientationVertical];
      [adv_view addSubview:cb];
      return cb;
    };

    NSButton *const sym_cb = make_check(NSLocalizedString(@"Preserve symbolic links", ""), m_Options.preserve_symlinks);
    NSButton *const xattr_cb = make_check(NSLocalizedString(@"Copy extended attributes", ""), m_Options.copy_xattrs);
    NSButton *const times_cb = make_check(NSLocalizedString(@"Copy file times", ""), m_Options.copy_file_times);
    NSButton *const flags_cb = make_check(NSLocalizedString(@"Copy UNIX flags", ""), m_Options.copy_unix_flags);
    NSButton *const owners_cb = make_check(NSLocalizedString(@"Copy UNIX ownership", ""), m_Options.copy_unix_owners);

    self.PreserveSymlinksCheckbox = sym_cb;
    self.CopyXattrsCheckbox = xattr_cb;
    self.CopyFileTimesCheckbox = times_cb;
    self.CopyUNIXFlagsCheckbox = flags_cb;
    self.CopyUnixOwnersCheckbox = owners_cb;

    NSTextField *const verify_lbl = [NSTextField labelWithString:NSLocalizedString(@"Verify copied files:", "")];
    verify_lbl.translatesAutoresizingMaskIntoConstraints = false;
    [adv_view addSubview:verify_lbl];

    NSPopUpButton *const verify_popup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:false];
    verify_popup.translatesAutoresizingMaskIntoConstraints = false;
    auto add_verify_item = ^(NSString *title, NSInteger tag) {
      NSMenuItem *const it = [[NSMenuItem alloc] initWithTitle:title action:nil keyEquivalent:@""];
      it.tag = tag;
      [verify_popup.menu addItem:it];
    };
    add_verify_item(NSLocalizedString(@"Always", ""), 2);
    add_verify_item(NSLocalizedString(@"When moving", ""), 1);
    add_verify_item(NSLocalizedString(@"Never", ""), 0);
    [adv_view addSubview:verify_popup];
    self.VerifySetting = verify_popup;

    NSBox *const bottom_sep = [[NSBox alloc] initWithFrame:NSZeroRect];
    bottom_sep.translatesAutoresizingMaskIntoConstraints = false;
    bottom_sep.boxType = NSBoxSeparator;
    [adv_view addSubview:bottom_sep];

    [NSLayoutConstraint activateConstraints:@[
        [top_sep.topAnchor constraintEqualToAnchor:adv_view.topAnchor],
        [top_sep.leadingAnchor constraintEqualToAnchor:adv_view.leadingAnchor constant:20.],
        [top_sep.trailingAnchor constraintEqualToAnchor:adv_view.trailingAnchor constant:-20.],

        [sym_cb.topAnchor constraintEqualToAnchor:adv_view.topAnchor constant:20.],
        [sym_cb.leadingAnchor constraintEqualToAnchor:adv_view.leadingAnchor constant:20.],
        [sym_cb.trailingAnchor constraintLessThanOrEqualToAnchor:adv_view.trailingAnchor constant:-20.],

        [xattr_cb.topAnchor constraintEqualToAnchor:sym_cb.bottomAnchor constant:6.],
        [xattr_cb.leadingAnchor constraintEqualToAnchor:adv_view.leadingAnchor constant:20.],
        [xattr_cb.trailingAnchor constraintLessThanOrEqualToAnchor:adv_view.trailingAnchor constant:-20.],

        [times_cb.topAnchor constraintEqualToAnchor:xattr_cb.bottomAnchor constant:6.],
        [times_cb.leadingAnchor constraintEqualToAnchor:adv_view.leadingAnchor constant:20.],
        [times_cb.trailingAnchor constraintLessThanOrEqualToAnchor:adv_view.trailingAnchor constant:-20.],

        [flags_cb.topAnchor constraintEqualToAnchor:times_cb.bottomAnchor constant:6.],
        [flags_cb.leadingAnchor constraintEqualToAnchor:adv_view.leadingAnchor constant:20.],
        [flags_cb.trailingAnchor constraintLessThanOrEqualToAnchor:adv_view.trailingAnchor constant:-20.],

        [owners_cb.topAnchor constraintEqualToAnchor:flags_cb.bottomAnchor constant:6.],
        [owners_cb.leadingAnchor constraintEqualToAnchor:adv_view.leadingAnchor constant:20.],
        [owners_cb.trailingAnchor constraintLessThanOrEqualToAnchor:adv_view.trailingAnchor constant:-20.],

        [verify_lbl.topAnchor constraintEqualToAnchor:owners_cb.bottomAnchor constant:8.],
        [verify_lbl.leadingAnchor constraintEqualToAnchor:adv_view.leadingAnchor constant:20.],

        [verify_popup.leadingAnchor constraintEqualToAnchor:verify_lbl.trailingAnchor constant:8.],
        [verify_popup.firstBaselineAnchor constraintEqualToAnchor:verify_lbl.firstBaselineAnchor],
        [verify_popup.trailingAnchor constraintLessThanOrEqualToAnchor:adv_view.trailingAnchor constant:-20.],

        [bottom_sep.topAnchor constraintEqualToAnchor:verify_lbl.bottomAnchor constant:8.],
        [bottom_sep.leadingAnchor constraintEqualToAnchor:adv_view.leadingAnchor constant:20.],
        [bottom_sep.trailingAnchor constraintEqualToAnchor:adv_view.trailingAnchor constant:-20.],
        [bottom_sep.bottomAnchor constraintEqualToAnchor:adv_view.bottomAnchor],
    ]];

    DisclosureViewController *const disc_vc = [[DisclosureViewController alloc] init];
    disc_vc.title = NSLocalizedString(@"Advanced options", "");
    disc_vc.hideTitle = NSLocalizedString(@"Hide", "");
    disc_vc.showTitle = NSLocalizedString(@"Show", "");
    disc_vc.disclosedView = adv_view;
    self.DisclosedViewController = disc_vc;

    // Buttons part
    NSView *const buttons_part = [[NSView alloc] initWithFrame:NSZeroRect];
    buttons_part.translatesAutoresizingMaskIntoConstraints = false;

    NSButton *const cancel_btn = [NSButton buttonWithTitle:NSLocalizedString(@"Cancel", "")
                                                    target:self
                                                    action:@selector(OnCancel:)];
    cancel_btn.translatesAutoresizingMaskIntoConstraints = false;
    cancel_btn.bezelStyle = NSBezelStyleRounded;
    cancel_btn.keyEquivalent = @"\x1b";
    [buttons_part addSubview:cancel_btn];

    NSButton *const copy_btn = [NSButton buttonWithTitle:NSLocalizedString(@"Copy", "")
                                                  target:self
                                                  action:@selector(OnCopy:)];
    copy_btn.translatesAutoresizingMaskIntoConstraints = false;
    copy_btn.bezelStyle = NSBezelStyleRounded;
    copy_btn.keyEquivalent = @"\r";
    copy_btn.enabled = self.isValidInput;
    [buttons_part addSubview:copy_btn];
    self.CopyButton = copy_btn;

    [NSLayoutConstraint activateConstraints:@[
        [copy_btn.topAnchor constraintEqualToAnchor:buttons_part.topAnchor constant:6.],
        [copy_btn.trailingAnchor constraintEqualToAnchor:buttons_part.trailingAnchor constant:-20.],
        [copy_btn.bottomAnchor constraintEqualToAnchor:buttons_part.bottomAnchor constant:-20.],
        [copy_btn.widthAnchor constraintGreaterThanOrEqualToConstant:80.],

        [cancel_btn.trailingAnchor constraintEqualToAnchor:copy_btn.leadingAnchor constant:-12.],
        [cancel_btn.centerYAnchor constraintEqualToAnchor:copy_btn.centerYAnchor],
        [cancel_btn.widthAnchor constraintGreaterThanOrEqualToConstant:80.],
        [cancel_btn.leadingAnchor constraintGreaterThanOrEqualToAnchor:buttons_part.leadingAnchor constant:20.],
    ]];
    self.ButtonsPart = buttons_part;

    panel.initialFirstResponder = path_tf;
    self.window = panel;
}

- (void)windowDidLoad
{
    using namespace nc::ops;
    [super windowDidLoad];
    [self.DisclosedViewController toggleDisclosure:self];
    [self.StackView insertView:self.PathPart atIndex:0 inGravity:NSStackViewGravityTop];
    [self.StackView insertView:self.DisclosedViewController.view atIndex:0 inGravity:NSStackViewGravityBottom];
    [self.StackView insertView:self.ButtonsPart atIndex:1 inGravity:NSStackViewGravityBottom];
    [NSLayoutConstraint activateConstraints:@[
        [self.PathPart.widthAnchor constraintEqualToAnchor:self.StackView.widthAnchor],
        [self.DisclosedViewController.view.widthAnchor constraintEqualToAnchor:self.StackView.widthAnchor],
        [self.ButtonsPart.widthAnchor constraintEqualToAnchor:self.StackView.widthAnchor],
    ]];
    [self.window.contentView updateConstraintsForSubtreeIfNeeded];
    [self.window makeFirstResponder:self.TextField];

    auto initial_path = [NSString stringWithUTF8StdString:m_InitialDestination];

    self.TextField.stringValue = initial_path;
    if( initial_path.length > 0 && [initial_path characterAtIndex:0] != u'/' ) {
        // short path, find if there's an extension, if so - select only filename without .ext
        NSRange r = [initial_path rangeOfString:@"." options:NSBackwardsSearch];
        if( r.location != NSNotFound )
            self.TextField.currentEditor.selectedRange = NSMakeRange(0, r.location);
    }

    const int amount = static_cast<int>(m_SourceItems.size());
    if( m_Options.docopy ) {
        if( amount > 1 )
            self.DescriptionText.stringValue = [NSString
                stringWithFormat:localizable::CopyingDialogCopyItemsToTitle(), [NSNumber numberWithInt:amount]];
        else
            self.DescriptionText.stringValue =
                [NSString stringWithFormat:localizable::CopyingDialogCopyItemToTitle(),
                                           [NSString stringWithUTF8String:m_SourceItems.front().FilenameC()]];
        self.CopyButton.title = NSLocalizedString(@"Copy", "");
    }
    else {
        if( amount > 1 )
            self.DescriptionText.stringValue = [NSString
                stringWithFormat:localizable::CopyingDialogMoveItemsToTitle(), [NSNumber numberWithInt:amount]];
        else
            self.DescriptionText.stringValue =
                [NSString stringWithFormat:localizable::CopyingDialogMoveItemToTitle(),
                                           [NSString stringWithUTF8String:m_SourceItems.front().FilenameC()]];
        self.CopyButton.title = NSLocalizedString(@"Rename", "");
    }
    self.CopyButton.enabled = self.isValidInput;
    [self.VerifySetting selectItemWithTag:static_cast<int>(m_Options.verification)];
}

- (IBAction)OnCopy:(id) [[maybe_unused]] _sender
{
    [self validate];
    [self fillOptions];
    [self.window.sheetParent endSheet:self.window returnCode:NSModalResponseOK];
}

- (IBAction)OnCancel:(id) [[maybe_unused]] _sender
{
    [self.window.sheetParent endSheet:self.window returnCode:NSModalResponseCancel];
}

- (bool)validateInput:(const std::string &)_input
{
    auto not_valid = [self] {
        m_ResultDestination = "";
        m_ResultHost = nullptr;
        return false;
    };

    if( _input.empty() )
        return not_valid();

    std::string input = _input;

    if( input.front() == '/' ) {
        if( !m_DestinationHost )
            return not_valid();

        // do '..'/'.' stuff
        input = CopyingDialogMakeCanonicPath(input);

        m_ResultDestination = input;
        m_ResultHost = m_DestinationHost;
    }
    else {
        if( !m_SourceHost )
            return not_valid();

        if( m_SourceHost->IsNativeFS() && _input.starts_with("~/") ) // input is relative to home dir
            input.replace(0, 2, nc::base::CommonPaths::Home());
        else if( m_SourceHost->IsNativeFS() && _input.starts_with('~') ) // input is relative to home dir
            input.replace(0, 1, nc::base::CommonPaths::Home());
        else // input is relative to source base dir
            input = m_SourceDirectory + input;

        // do '..'/'.' stuff
        input = CopyingDialogMakeCanonicPath(input);

        m_ResultDestination = input;
        m_ResultHost = m_SourceHost;
    }

    return true;
}

- (void)fillOptions
{
    m_Options.preserve_symlinks = self.PreserveSymlinksCheckbox.state == NSControlStateValueOn;
    m_Options.copy_xattrs = self.CopyXattrsCheckbox.state == NSControlStateValueOn;
    m_Options.copy_file_times = self.CopyFileTimesCheckbox.state == NSControlStateValueOn;
    m_Options.copy_unix_flags = self.CopyUNIXFlagsCheckbox.state == NSControlStateValueOn;
    m_Options.copy_unix_owners = self.CopyUnixOwnersCheckbox.state == NSControlStateValueOn;
    m_Options.verification = static_cast<nc::ops::CopyingOptions::ChecksumVerification>(self.VerifySetting.selectedTag);
}

- (void)validate
{
    NSString *val = self.TextField.stringValue;
    self.isValidInput = [self validateInput:(val ? val.fileSystemRepresentationSafe : "")];
    self.CopyButton.enabled = self.isValidInput;
}

- (void)controlTextDidChange:(NSNotification *)notification
{
    if( nc::objc_cast<NSTextField>(notification.object) == self.TextField )
        [self validate];
}

- (BOOL)control:(NSControl *)_control textView:(NSTextView *)_text_view doCommandBySelector:(SEL)_command_selector
{
    if( _control == self.TextField && _command_selector == @selector(complete:) && m_AutoCompletionDelegate ) {
        return [m_AutoCompletionDelegate control:_control textView:_text_view doCommandBySelector:_command_selector];
    }
    return false;
}

@end
