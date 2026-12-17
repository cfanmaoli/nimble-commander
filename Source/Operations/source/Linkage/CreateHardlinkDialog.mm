// Copyright (C) 2017-2025 Michael Kazakov. Subject to GNU General Public License version 3.
#include "CreateHardlinkDialog.h"
#include <Operations/Localizable.h>
#include "../Internal.h"
#include <Utility/StringExtras.h>
#include <Utility/ObjCpp.h>
#include <Operations/FilenameTextControl.h>

@interface NCOpsCreateHardlinkDialog () <NSTextFieldDelegate>

@property(strong, nonatomic) NSTextField *Text;
@property(strong, nonatomic) NSTextField *LinkName;
@property(strong, nonatomic) NSButton *createButton;
@property(nonatomic) bool isValid;

@end

@implementation NCOpsCreateHardlinkDialog {
    std::string m_SourceName;
    std::string m_Result;
}

@synthesize result = m_Result;
@synthesize Text;
@synthesize LinkName;
@synthesize createButton;
@synthesize isValid;

- (instancetype)initWithSourceName:(const std::string &)_src
{
    self = [super initWithWindowNibName:@""];
    if( self ) {
        m_SourceName = _src;
        self.isValid = false;
    }
    return self;
}

- (void)loadWindow
{
    using namespace nc::ops;
    NSPanel *const panel = [[NSPanel alloc] initWithContentRect:NSMakeRect(0., 0., 480., 122.)
                                                      styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskResizable
                                                        backing:NSBackingStoreBuffered
                                                          defer:true];
    panel.releasedWhenClosed = false;
    panel.autorecalculatesKeyViewLoop = true;
    panel.allowsToolTipsWhenApplicationIsInactive = false;
    panel.minSize = NSMakeSize(480., 122.);

    NSView *const content = panel.contentView;

    NSTextField *const text = [NSTextField labelWithString:@""];
    text.translatesAutoresizingMaskIntoConstraints = false;
    text.lineBreakMode = NSLineBreakByTruncatingMiddle;
    [text setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow
                                   forOrientation:NSLayoutConstraintOrientationHorizontal];
    [content addSubview:text];
    self.Text = text;

    NSTextField *const link = [[NSTextField alloc] initWithFrame:NSZeroRect];
    link.cell = [[NCFilenameTextCell alloc] initTextCell:@""];
    link.translatesAutoresizingMaskIntoConstraints = false;
    link.editable = true;
    link.selectable = true;
    link.bordered = true;
    link.bezeled = true;
    link.drawsBackground = true;
    link.font = [NSFont systemFontOfSize:NSFont.systemFontSize];
    link.placeholderString = NSLocalizedString(@"Enter a hardlink name", "");
    link.usesSingleLineMode = true;
    link.cell.scrollable = true;
    link.cell.lineBreakMode = NSLineBreakByClipping;
    link.cell.sendsActionOnEndEditing = true;
    link.delegate = self;
    [content addSubview:link];
    self.LinkName = link;

    NSButton *const create_btn = [NSButton buttonWithTitle:NSLocalizedString(@"Create", "")
                                                    target:self
                                                    action:@selector(OnCreate:)];
    create_btn.translatesAutoresizingMaskIntoConstraints = false;
    create_btn.bezelStyle = NSBezelStyleRounded;
    create_btn.keyEquivalent = @"\r";
    create_btn.enabled = false;
    [content addSubview:create_btn];
    self.createButton = create_btn;

    NSButton *const cancel_btn = [NSButton buttonWithTitle:NSLocalizedString(@"Cancel", "")
                                                    target:self
                                                    action:@selector(OnCancel:)];
    cancel_btn.translatesAutoresizingMaskIntoConstraints = false;
    cancel_btn.bezelStyle = NSBezelStyleRounded;
    cancel_btn.keyEquivalent = @"\x1b";
    [content addSubview:cancel_btn];

    [NSLayoutConstraint activateConstraints:@[
        [text.topAnchor constraintEqualToAnchor:content.topAnchor constant:20.],
        [text.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:20.],
        [text.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-20.],

        [link.topAnchor constraintEqualToAnchor:text.bottomAnchor constant:8.],
        [link.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:20.],
        [link.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-20.],

        [create_btn.topAnchor constraintEqualToAnchor:link.bottomAnchor constant:16.],
        [create_btn.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-20.],
        [create_btn.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-20.],
        [create_btn.widthAnchor constraintGreaterThanOrEqualToConstant:84.],

        [cancel_btn.trailingAnchor constraintEqualToAnchor:create_btn.leadingAnchor constant:-12.],
        [cancel_btn.centerYAnchor constraintEqualToAnchor:create_btn.centerYAnchor],
        [cancel_btn.widthAnchor constraintGreaterThanOrEqualToConstant:84.],
    ]];

    panel.initialFirstResponder = link;
    self.window = panel;
}

- (void)windowDidLoad
{
    using namespace nc::ops;
    [super windowDidLoad];

    auto t = [NSString
        stringWithFormat:localizable::LinkCreateHardlinkOfMessage(), [NSString stringWithUTF8StdString:m_SourceName]];
    self.Text.stringValue = t;
    [self.window makeFirstResponder:self.LinkName];
}

- (IBAction)OnCreate:(id) [[maybe_unused]] _sender
{
    if( self.LinkName.stringValue )
        m_Result = self.LinkName.stringValue.fileSystemRepresentationSafe;

    [self.window.sheetParent endSheet:self.window returnCode:nc::ops::NSModalResponseOK];
}

- (IBAction)OnCancel:(id) [[maybe_unused]] _sender
{
    [self.window.sheetParent endSheet:self.window returnCode:nc::ops::NSModalResponseCancel];
}

- (void)controlTextDidChange:(NSNotification *)notification
{
    if( nc::objc_cast<NSTextField>(notification.object) == self.LinkName )
        [self validate];
}

- (void)validate
{
    const auto v = self.LinkName.stringValue;
    self.isValid = v && v.length > 0;
    self.createButton.enabled = self.isValid;
}

@end
