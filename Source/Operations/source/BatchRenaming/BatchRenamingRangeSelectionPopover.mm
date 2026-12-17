// Copyright (C) 2015-2025 Michael Kazakov. Subject to GNU General Public License version 3.
#include "BatchRenamingRangeSelectionPopover.h"
#include <Operations/FilenameTextControl.h>
#include "../Internal.h"

@implementation NCOpsBatchRenamingRangeSelectionPopover {
    NSRange m_Selection;
}

@synthesize handler;
@synthesize string;
@synthesize textField;
@synthesize enclosingPopover;

- (id)init
{
    self = [super initWithNibName:nil bundle:nil];
    if( self ) {
        self.string = @"";
        m_Selection = NSMakeRange(0, 0);
    }
    return self;
}

- (void)loadView
{
    using namespace nc::ops;
    NSView *const root = [[NSView alloc] initWithFrame:NSMakeRect(0., 0., 318., 96.)];

    NSTextField *const label = [NSTextField labelWithString:NSLocalizedString(@"Select the characters to insert:", "")];
    label.translatesAutoresizingMaskIntoConstraints = false;
    [root addSubview:label];

    NSTextField *const tf = [[NSTextField alloc] initWithFrame:NSZeroRect];
    tf.cell = [[NCFilenameTextCell alloc] initTextCell:@""];
    tf.translatesAutoresizingMaskIntoConstraints = false;
    tf.editable = true;
    tf.selectable = true;
    tf.bordered = true;
    tf.bezeled = true;
    tf.drawsBackground = true;
    tf.font = [NSFont systemFontOfSize:NSFont.systemFontSize];
    tf.usesSingleLineMode = true;
    tf.cell.scrollable = true;
    tf.cell.lineBreakMode = NSLineBreakByClipping;
    tf.cell.sendsActionOnEndEditing = true;
    tf.delegate = self;
    [root addSubview:tf];
    self.textField = tf;

    NSButton *const ok_btn = [NSButton buttonWithTitle:NSLocalizedString(@"OK", "")
                                                target:self
                                                action:@selector(OnOK:)];
    ok_btn.translatesAutoresizingMaskIntoConstraints = false;
    ok_btn.bezelStyle = NSBezelStyleRounded;
    ok_btn.keyEquivalent = @"\r";
    [root addSubview:ok_btn];

    NSButton *const cancel_btn = [NSButton buttonWithTitle:NSLocalizedString(@"Cancel", "")
                                                    target:self
                                                    action:@selector(OnCancel:)];
    cancel_btn.translatesAutoresizingMaskIntoConstraints = false;
    cancel_btn.bezelStyle = NSBezelStyleRounded;
    cancel_btn.keyEquivalent = @"\x1b";
    [root addSubview:cancel_btn];

    tf.nextKeyView = ok_btn;
    ok_btn.nextKeyView = cancel_btn;
    cancel_btn.nextKeyView = tf;

    [NSLayoutConstraint activateConstraints:@[
        [label.topAnchor constraintEqualToAnchor:root.topAnchor constant:8.],
        [label.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:10.],
        [label.trailingAnchor constraintLessThanOrEqualToAnchor:root.trailingAnchor constant:-20.],

        [tf.topAnchor constraintEqualToAnchor:label.bottomAnchor constant:8.],
        [tf.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:10.],
        [tf.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-8.],
        [tf.widthAnchor constraintGreaterThanOrEqualToConstant:300.],

        [ok_btn.topAnchor constraintEqualToAnchor:tf.bottomAnchor constant:12.],
        [ok_btn.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-8.],
        [ok_btn.bottomAnchor constraintEqualToAnchor:root.bottomAnchor constant:-8.],
        [ok_btn.widthAnchor constraintGreaterThanOrEqualToConstant:80.],

        [cancel_btn.trailingAnchor constraintEqualToAnchor:ok_btn.leadingAnchor constant:-12.],
        [cancel_btn.bottomAnchor constraintEqualToAnchor:ok_btn.bottomAnchor],
        [cancel_btn.widthAnchor constraintGreaterThanOrEqualToConstant:80.],
    ]];

    self.view = root;
}

- (void)viewDidLoad
{
    [super viewDidLoad];
    self.textField.stringValue = self.string;
}

- (IBAction)OnOK:(id) [[maybe_unused]] _sender
{
    if( self.textField.currentEditor )
        m_Selection = self.textField.currentEditor.selectedRange;

    if( self.handler )
        self.handler(m_Selection);

    if( auto v = self.enclosingPopover )
        [v close];
}

- (IBAction)OnCancel:(id) [[maybe_unused]] _sender
{
    if( auto v = self.enclosingPopover )
        [v close];
}

- (void)popoverWillShow:(NSNotification *) [[maybe_unused]] _notification
{
    self.view.window.initialFirstResponder = self.textField;
}

- (void)popoverDidClose:(NSNotification *)notification
{
    static_cast<NSPopover *>(notification.object).contentViewController = nil; // here we are
}

- (void)controlTextDidEndEditing:(NSNotification *) [[maybe_unused]] _notification
{
    if( self.textField.currentEditor )
        m_Selection = self.textField.currentEditor.selectedRange;
}

- (void)controlTextDidChange:(NSNotification *) [[maybe_unused]] _notification
{
    self.textField.stringValue = self.string;
}

@end
