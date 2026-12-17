// Copyright (C) 2017-2025 Michael Kazakov. Subject to GNU General Public License version 3.
#import "HaltReasonDialog.h"
#include <Operations/Localizable.h>
#include <VFS/VFS.h>
#include "Internal.h"

@interface NCOpsHaltReasonDialogWindow : NSWindow
@end

@interface NCOpsHaltReasonDialog ()
@property(strong, nonatomic) IBOutlet NSTextField *pathLabel;
@property(strong, nonatomic) IBOutlet NSTextField *pathLabelPrompt;
@property(strong, nonatomic) IBOutlet NSTextField *errorLabel;
@property(strong, nonatomic) IBOutlet NSTextField *errorLabelPrompt;
@property(strong, nonatomic) IBOutlet NSTextField *messageLabel;
@property(strong, nonatomic) IBOutlet NSImageView *appIcon;
@property(strong, nonatomic) IBOutlet NSButton *closeButton;

@end

@implementation NCOpsHaltReasonDialog {
    NSString *m_Message;
    NSString *m_Path;
    NSString *m_Error;
}

@synthesize message = m_Message;
@synthesize path = m_Path;
@synthesize pathLabel;
@synthesize pathLabelPrompt;
@synthesize errorLabel;
@synthesize errorLabelPrompt;
@synthesize messageLabel;
@synthesize appIcon;
@synthesize closeButton;

- (instancetype)init
{
    self = [super initWithWindowNibName:@""];
    if( self ) {
    }
    return self;
}

- (void)loadWindow
{
    using namespace nc::ops;
    NCOpsHaltReasonDialogWindow *const win =
        [[NCOpsHaltReasonDialogWindow alloc] initWithContentRect:NSMakeRect(0., 0., 450., 144.)
                                                       styleMask:NSWindowStyleMaskTitled
                                                         backing:NSBackingStoreBuffered
                                                           defer:true];
    win.releasedWhenClosed = false;
    win.allowsToolTipsWhenApplicationIsInactive = false;

    NSView *const content = win.contentView;

    NSImageView *const stop_icon = [[NSImageView alloc] initWithFrame:NSZeroRect];
    stop_icon.translatesAutoresizingMaskIntoConstraints = false;
    stop_icon.image = [Bundle() imageForResource:@"AlertStopBig"];
    stop_icon.imageScaling = NSImageScaleProportionallyUpOrDown;
    [content addSubview:stop_icon];

    NSImageView *const app_icon = [[NSImageView alloc] initWithFrame:NSZeroRect];
    app_icon.translatesAutoresizingMaskIntoConstraints = false;
    app_icon.imageScaling = NSImageScaleProportionallyUpOrDown;
    [content addSubview:app_icon];
    self.appIcon = app_icon;

    NSTextField *const msg = [NSTextField wrappingLabelWithString:@""];
    msg.translatesAutoresizingMaskIntoConstraints = false;
    msg.font = [NSFont boldSystemFontOfSize:NSFont.systemFontSize];
    msg.selectable = true;
    [content addSubview:msg];
    self.messageLabel = msg;

    auto make_prompt = [&]() {
        NSTextField *const lbl = [NSTextField labelWithString:@""];
        lbl.translatesAutoresizingMaskIntoConstraints = false;
        lbl.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
        lbl.textColor = NSColor.secondaryLabelColor;
        [lbl setContentHuggingPriority:NSLayoutPriorityRequired forOrientation:NSLayoutConstraintOrientationHorizontal];
        [lbl setContentCompressionResistancePriority:NSLayoutPriorityRequired
                                      forOrientation:NSLayoutConstraintOrientationHorizontal];
        [content addSubview:lbl];
        return lbl;
    };
    auto make_val = [&]() {
        NSTextField *const lbl = [NSTextField labelWithString:@""];
        lbl.translatesAutoresizingMaskIntoConstraints = false;
        lbl.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
        lbl.selectable = true;
        lbl.lineBreakMode = NSLineBreakByTruncatingMiddle;
        [lbl setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow
                                      forOrientation:NSLayoutConstraintOrientationHorizontal];
        [content addSubview:lbl];
        return lbl;
    };

    NSTextField *const path_prompt = make_prompt();
    NSTextField *const path_val = make_val();
    NSTextField *const err_prompt = make_prompt();
    NSTextField *const err_val = make_val();
    err_val.lineBreakMode = NSLineBreakByTruncatingTail;
    self.pathLabelPrompt = path_prompt;
    self.pathLabel = path_val;
    self.errorLabelPrompt = err_prompt;
    self.errorLabel = err_val;

    NSButton *const close_btn = [NSButton buttonWithTitle:@"" target:self action:@selector(onClose:)];
    close_btn.translatesAutoresizingMaskIntoConstraints = false;
    close_btn.bezelStyle = NSBezelStyleRounded;
    close_btn.keyEquivalent = @"\r";
    [content addSubview:close_btn];
    self.closeButton = close_btn;

    [NSLayoutConstraint activateConstraints:@[
        [stop_icon.topAnchor constraintEqualToAnchor:content.topAnchor constant:20.],
        [stop_icon.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:20.],
        [stop_icon.widthAnchor constraintEqualToConstant:64.],
        [stop_icon.heightAnchor constraintEqualToConstant:64.],

        [app_icon.trailingAnchor constraintEqualToAnchor:stop_icon.trailingAnchor constant:4.],
        [app_icon.bottomAnchor constraintEqualToAnchor:stop_icon.bottomAnchor constant:4.],
        [app_icon.widthAnchor constraintEqualToConstant:32.],
        [app_icon.heightAnchor constraintEqualToConstant:32.],

        [msg.topAnchor constraintEqualToAnchor:content.topAnchor constant:20.],
        [msg.leadingAnchor constraintEqualToAnchor:stop_icon.trailingAnchor constant:16.],
        [msg.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-20.],
        [msg.widthAnchor constraintGreaterThanOrEqualToConstant:330.],

        [path_prompt.topAnchor constraintEqualToAnchor:msg.bottomAnchor constant:8.],
        [path_prompt.leadingAnchor constraintEqualToAnchor:msg.leadingAnchor],
        [path_val.leadingAnchor constraintEqualToAnchor:path_prompt.trailingAnchor constant:6.],
        [path_val.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-20.],
        [path_val.firstBaselineAnchor constraintEqualToAnchor:path_prompt.firstBaselineAnchor],

        [err_prompt.topAnchor constraintEqualToAnchor:path_prompt.bottomAnchor constant:4.],
        [err_prompt.leadingAnchor constraintEqualToAnchor:msg.leadingAnchor],
        [err_val.leadingAnchor constraintEqualToAnchor:err_prompt.trailingAnchor constant:6.],
        [err_val.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-20.],
        [err_val.firstBaselineAnchor constraintEqualToAnchor:err_prompt.firstBaselineAnchor],

        [close_btn.topAnchor constraintEqualToAnchor:err_val.bottomAnchor constant:16.],
        [close_btn.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-20.],
        [close_btn.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-20.],
        [close_btn.widthAnchor constraintGreaterThanOrEqualToConstant:80.],
    ]];

    self.window = win;
}

- (void)windowDidLoad
{
    using namespace nc::ops;
    [super windowDidLoad];
    self.pathLabelPrompt.stringValue = localizable::GenericErrorDialogPathPromptTitle();
    self.errorLabelPrompt.stringValue = localizable::GenericErrorDialogErrorPromptTitle();
    self.closeButton.title = localizable::GenericErrorDialogCloseTitle();
    self.pathLabel.stringValue = m_Path ? m_Path : @"";
    self.errorLabel.stringValue = m_Error ? m_Error : @"";
    self.messageLabel.stringValue = m_Message ? m_Message : @"";
    self.appIcon.image = [NSApp applicationIconImage];
    NSBeep();
}

- (IBAction)onClose:(id) [[maybe_unused]] _sender
{
    [self.window.sheetParent endSheet:self.window returnCode:NSModalResponseCancel];
}

- (void)setError:(nc::Error)_error
{
    m_Error = [NSString stringWithUTF8String:_error.LocalizedFailureReason().c_str()];
}

@end

@implementation NCOpsHaltReasonDialogWindow
- (void)cancelOperation:(id) [[maybe_unused]] _sender
{
    [self.sheetParent endSheet:self returnCode:NSModalResponseCancel];
}
@end
