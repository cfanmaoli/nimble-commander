// Copyright (C) 2017-2025 Michael Kazakov. Subject to GNU General Public License version 3.
#include "CreateSymlinkDialog.h"
#include <Utility/StringExtras.h>
#include <Utility/ObjCpp.h>
#include <Operations/FilenameTextControl.h>
#include "../Internal.h"

@interface NCOpsCreateSymlinkDialog () <NSTextFieldDelegate>

@property(strong, nonatomic) NSTextField *SourcePath;
@property(strong, nonatomic) NSTextField *LinkPath;
@property(strong, nonatomic) NSButton *createButton;
@property(nonatomic) bool isValid;
@end

@implementation NCOpsCreateSymlinkDialog {
    std::string m_SrcPath;
    std::string m_LinkPath;
}

@synthesize sourcePath = m_SrcPath;
@synthesize linkPath = m_LinkPath;
@synthesize SourcePath;
@synthesize LinkPath;
@synthesize createButton;
@synthesize isValid;

- (instancetype)initWithSourcePath:(const std::string &)_src_path andDestPath:(const std::string &)_link_path
{
    self = [super initWithWindowNibName:@""];
    if( self ) {
        self.isValid = false;
        m_SrcPath = _src_path;
        m_LinkPath = _link_path;
    }
    return self;
}

- (void)loadWindow
{
    using namespace nc::ops;
    NSPanel *const panel = [[NSPanel alloc] initWithContentRect:NSMakeRect(0., 0., 480., 177.)
                                                      styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskResizable
                                                        backing:NSBackingStoreBuffered
                                                          defer:true];
    panel.releasedWhenClosed = false;
    panel.autorecalculatesKeyViewLoop = true;
    panel.allowsToolTipsWhenApplicationIsInactive = false;
    panel.minSize = NSMakeSize(480., 177.);

    NSView *const content = panel.contentView;

    NSTextField *const src_lbl = [NSTextField labelWithString:NSLocalizedString(@"Existing filename:", "")];
    src_lbl.translatesAutoresizingMaskIntoConstraints = false;
    [content addSubview:src_lbl];

    NSTextField *const src = [[NSTextField alloc] initWithFrame:NSZeroRect];
    src.cell = [[NCFilenameTextCell alloc] initTextCell:@""];
    src.translatesAutoresizingMaskIntoConstraints = false;
    src.editable = true;
    src.selectable = true;
    src.bordered = true;
    src.bezeled = true;
    src.drawsBackground = true;
    src.font = [NSFont systemFontOfSize:NSFont.systemFontSize];
    src.placeholderString = NSLocalizedString(@"Enter a symlink value", "");
    src.usesSingleLineMode = true;
    src.cell.scrollable = true;
    src.cell.lineBreakMode = NSLineBreakByClipping;
    src.cell.sendsActionOnEndEditing = true;
    [content addSubview:src];
    self.SourcePath = src;

    NSTextField *const link_lbl = [NSTextField labelWithString:NSLocalizedString(@"Symbolic link filename:", "")];
    link_lbl.translatesAutoresizingMaskIntoConstraints = false;
    [content addSubview:link_lbl];

    NSTextField *const link = [[NSTextField alloc] initWithFrame:NSZeroRect];
    link.cell = [[NCFilenameTextCell alloc] initTextCell:@""];
    link.translatesAutoresizingMaskIntoConstraints = false;
    link.editable = true;
    link.selectable = true;
    link.bordered = true;
    link.bezeled = true;
    link.drawsBackground = true;
    link.font = [NSFont systemFontOfSize:NSFont.systemFontSize];
    link.placeholderString = NSLocalizedString(@"Enter a symlink name", "");
    link.usesSingleLineMode = true;
    link.cell.scrollable = true;
    link.cell.lineBreakMode = NSLineBreakByClipping;
    link.cell.sendsActionOnEndEditing = true;
    link.delegate = self;
    [content addSubview:link];
    self.LinkPath = link;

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
        [src_lbl.topAnchor constraintEqualToAnchor:content.topAnchor constant:20.],
        [src_lbl.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:20.],
        [src_lbl.trailingAnchor constraintLessThanOrEqualToAnchor:content.trailingAnchor constant:-20.],

        [src.topAnchor constraintEqualToAnchor:src_lbl.bottomAnchor constant:8.],
        [src.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:20.],
        [src.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-20.],

        [link_lbl.topAnchor constraintEqualToAnchor:src.bottomAnchor constant:14.],
        [link_lbl.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:20.],
        [link_lbl.trailingAnchor constraintLessThanOrEqualToAnchor:content.trailingAnchor constant:-20.],

        [link.topAnchor constraintEqualToAnchor:link_lbl.bottomAnchor constant:8.],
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
    [super windowDidLoad];
    self.SourcePath.stringValue = [NSString stringWithUTF8StdString:m_SrcPath];
    self.LinkPath.stringValue = [NSString stringWithUTF8StdString:m_LinkPath];

    [self.window makeFirstResponder:self.LinkPath];
    const auto r =
        [self.LinkPath.stringValue rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"/"]
                                                   options:NSBackwardsSearch];
    if( r.location != NSNotFound )
        self.LinkPath.currentEditor.selectedRange = NSMakeRange(r.location + 1, self.LinkPath.stringValue.length);
    [self validate];
}

- (IBAction)OnCreate:(id) [[maybe_unused]] _sender
{
    m_SrcPath = self.SourcePath.stringValue.fileSystemRepresentationSafe;
    m_LinkPath = self.LinkPath.stringValue.fileSystemRepresentationSafe;
    [self.window.sheetParent endSheet:self.window returnCode:NSModalResponseOK];
}

- (IBAction)OnCancel:(id) [[maybe_unused]] _sender
{
    [self.window.sheetParent endSheet:self.window returnCode:NSModalResponseCancel];
}

- (void)controlTextDidChange:(NSNotification *)notification
{
    if( nc::objc_cast<NSTextField>(notification.object) == self.LinkPath )
        [self validate];
}

- (void)validate
{
    const auto v = self.LinkPath.stringValue;
    self.isValid = v && v.length > 0;
    self.createButton.enabled = self.isValid;
}

@end
