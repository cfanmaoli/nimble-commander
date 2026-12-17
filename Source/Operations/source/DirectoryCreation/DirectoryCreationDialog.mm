// Copyright (C) 2017-2025 Michael Kazakov. Subject to GNU General Public License version 3.
#include "DirectoryCreationDialog.h"
#include <Utility/StringExtras.h>
#include <Utility/ObjCpp.h>
#include <Operations/FilenameTextControl.h>
#include "../Internal.h"

@interface NCOpsDirectoryCreationDialog () <NSTextFieldDelegate>

@property(strong, nonatomic) NSTextField *TextField;
@property(strong, nonatomic) NSButton *CreateButton;
@property(nonatomic) bool isValid;
@end

@implementation NCOpsDirectoryCreationDialog {
    std::string m_Result;
    std::string m_Suggestion;
    std::function<bool(const std::string &)> m_ValidationCallback;
}

@synthesize result = m_Result;
@synthesize suggestion = m_Suggestion;
@synthesize validationCallback = m_ValidationCallback;
@synthesize TextField;
@synthesize CreateButton;
@synthesize isValid;

- (instancetype)init
{
    self = [super initWithWindowNibName:@""];
    if( self ) {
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

    NSTextField *const prompt = [NSTextField labelWithString:NSLocalizedString(@"Create the folder:", "")];
    prompt.translatesAutoresizingMaskIntoConstraints = false;
    [content addSubview:prompt];

    NSTextField *const tf = [[NSTextField alloc] initWithFrame:NSZeroRect];
    tf.cell = [[NCFilenameTextCell alloc] initTextCell:@""];
    tf.translatesAutoresizingMaskIntoConstraints = false;
    tf.editable = true;
    tf.selectable = true;
    tf.bordered = true;
    tf.bezeled = true;
    tf.drawsBackground = true;
    tf.font = [NSFont systemFontOfSize:NSFont.systemFontSize];
    tf.placeholderString = NSLocalizedString(@"Enter a folder name", "");
    tf.usesSingleLineMode = true;
    tf.cell.scrollable = true;
    tf.cell.lineBreakMode = NSLineBreakByClipping;
    tf.cell.sendsActionOnEndEditing = true;
    tf.delegate = self;
    [content addSubview:tf];
    self.TextField = tf;

    NSButton *const create_btn = [NSButton buttonWithTitle:NSLocalizedString(@"Create", "")
                                                    target:self
                                                    action:@selector(OnCreate:)];
    create_btn.translatesAutoresizingMaskIntoConstraints = false;
    create_btn.bezelStyle = NSBezelStyleRounded;
    create_btn.keyEquivalent = @"\r";
    create_btn.enabled = false;
    [content addSubview:create_btn];
    self.CreateButton = create_btn;

    NSButton *const cancel_btn = [NSButton buttonWithTitle:NSLocalizedString(@"Cancel", "")
                                                    target:self
                                                    action:@selector(OnCancel:)];
    cancel_btn.translatesAutoresizingMaskIntoConstraints = false;
    cancel_btn.bezelStyle = NSBezelStyleRounded;
    cancel_btn.keyEquivalent = @"\x1b";
    [content addSubview:cancel_btn];

    [NSLayoutConstraint activateConstraints:@[
        [prompt.topAnchor constraintEqualToAnchor:content.topAnchor constant:20.],
        [prompt.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:20.],
        [prompt.trailingAnchor constraintLessThanOrEqualToAnchor:content.trailingAnchor constant:-20.],

        [tf.topAnchor constraintEqualToAnchor:prompt.bottomAnchor constant:8.],
        [tf.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:20.],
        [tf.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-20.],

        [create_btn.topAnchor constraintEqualToAnchor:tf.bottomAnchor constant:16.],
        [create_btn.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-20.],
        [create_btn.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-20.],
        [create_btn.widthAnchor constraintGreaterThanOrEqualToConstant:84.],

        [cancel_btn.trailingAnchor constraintEqualToAnchor:create_btn.leadingAnchor constant:-12.],
        [cancel_btn.centerYAnchor constraintEqualToAnchor:create_btn.centerYAnchor],
        [cancel_btn.widthAnchor constraintGreaterThanOrEqualToConstant:84.],
    ]];

    panel.initialFirstResponder = tf;
    self.window = panel;
}

- (void)windowDidLoad
{
    [super windowDidLoad];
    if( auto v = [NSString stringWithUTF8StdString:m_Suggestion] )
        self.TextField.stringValue = v;
    [self.window makeFirstResponder:self.TextField];
    [self validate];
}

- (IBAction)OnCreate:(id) [[maybe_unused]] _sender
{
    if( !self.TextField.stringValue || !self.TextField.stringValue.length )
        return;

    if( auto p = self.TextField.stringValue.fileSystemRepresentation )
        m_Result = p;

    [self.window.sheetParent endSheet:self.window returnCode:NSModalResponseOK];
}

- (IBAction)OnCancel:(id) [[maybe_unused]] _sender
{
    [self.window.sheetParent endSheet:self.window returnCode:NSModalResponseCancel];
}

- (void)controlTextDidChange:(NSNotification *)notification
{
    if( nc::objc_cast<NSTextField>(notification.object) == self.TextField )
        [self validate];
}

- (void)validate
{
    const auto v = self.TextField.stringValue;
    if( !v ) {
        self.isValid = false;
    }
    else {
        if( m_ValidationCallback )
            self.isValid = m_ValidationCallback(v.UTF8String);
        else
            self.isValid = v.length > 0;
    }
    self.CreateButton.enabled = self.isValid;
}

@end
