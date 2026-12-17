// Copyright (C) 2017-2025 Michael Kazakov. Subject to GNU General Public License version 3.
#include "AlterSymlinkDialog.h"
#include <Operations/Localizable.h>
#include "../Internal.h"
#include <Utility/StringExtras.h>
#include <Operations/FilenameTextControl.h>

@interface NCOpsAlterSymlinkDialog ()

@property(strong, nonatomic) IBOutlet NSTextField *Text;
@property(strong, nonatomic) IBOutlet NSTextField *SourcePath;

- (IBAction)OnOk:(id)sender;
- (IBAction)OnCancel:(id)sender;

@end

@implementation NCOpsAlterSymlinkDialog {
    std::string m_SrcPath;
    std::string m_LinkPath;
}

@synthesize sourcePath = m_SrcPath;
@synthesize Text;
@synthesize SourcePath;

- (instancetype)initWithSourcePath:(const std::string &)_src_path andLinkName:(const std::string &)_link_name
{
    self = [super initWithWindowNibName:@""];
    if( self ) {
        m_SrcPath = _src_path;
        m_LinkPath = _link_name;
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

    NSButton *const ok_btn = [NSButton buttonWithTitle:NSLocalizedString(@"OK", "")
                                                target:self
                                                action:@selector(OnOk:)];
    ok_btn.translatesAutoresizingMaskIntoConstraints = false;
    ok_btn.bezelStyle = NSBezelStyleRounded;
    ok_btn.keyEquivalent = @"\r";
    [content addSubview:ok_btn];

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

        [src.topAnchor constraintEqualToAnchor:text.bottomAnchor constant:8.],
        [src.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:20.],
        [src.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-20.],

        [ok_btn.topAnchor constraintEqualToAnchor:src.bottomAnchor constant:16.],
        [ok_btn.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-20.],
        [ok_btn.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-20.],
        [ok_btn.widthAnchor constraintGreaterThanOrEqualToConstant:84.],

        [cancel_btn.trailingAnchor constraintEqualToAnchor:ok_btn.leadingAnchor constant:-12.],
        [cancel_btn.centerYAnchor constraintEqualToAnchor:ok_btn.centerYAnchor],
        [cancel_btn.widthAnchor constraintGreaterThanOrEqualToConstant:84.],
    ]];

    panel.initialFirstResponder = src;
    self.window = panel;
}

- (void)windowDidLoad
{
    using namespace nc::ops;
    [super windowDidLoad];
    auto t = [NSString
        stringWithFormat:localizable::LinkSymbolicLinkPointsAtMessage(), [NSString stringWithUTF8StdString:m_LinkPath]];
    self.Text.stringValue = t;
    self.SourcePath.stringValue = [NSString stringWithUTF8StdString:m_SrcPath];
    [self.window makeFirstResponder:self.SourcePath];
}

- (IBAction)OnOk:(id) [[maybe_unused]] _sender
{
    m_SrcPath = self.SourcePath.stringValue.fileSystemRepresentationSafe;
    [self.window.sheetParent endSheet:self.window returnCode:nc::ops::NSModalResponseOK];
}

- (IBAction)OnCancel:(id) [[maybe_unused]] _sender
{
    [self.window.sheetParent endSheet:self.window returnCode:nc::ops::NSModalResponseCancel];
}

@end
