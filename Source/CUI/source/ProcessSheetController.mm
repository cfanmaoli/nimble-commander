// Copyright (C) 2014-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "ProcessSheetController.h"
#include <Base/dispatch_cpp.h>

static const std::chrono::nanoseconds g_ShowDelay = std::chrono::milliseconds{150};

@interface ProcessSheetController () <NSWindowDelegate>
@property(nonatomic) NSTextField *titleTextField;
@property(nonatomic) NSProgressIndicator *progressIndicator;
@end

@implementation ProcessSheetController {
    bool m_Running;
    bool m_UserCancelled;
    bool m_ClientClosed;
    double m_Progress;
}

@synthesize userCancelled = m_UserCancelled;
@synthesize OnCancelOperation;
@synthesize titleTextField;
@synthesize progressIndicator;

- (id)init
{
    if( nc::dispatch_is_main_queue() ) {
        self = [super initWithWindowNibName:@""];
        (void)self.window;
    }
    else {
        __block ProcessSheetController *me = self;
        dispatch_sync(dispatch_get_main_queue(), ^{
          me = [super initWithWindowNibName:@""];
          (void)me.window;
        });
        self = me;
    }
    if( self ) {
        m_Progress = 0.;
        m_Running = false;
        m_UserCancelled = false;
        m_ClientClosed = false;
    }
    return self;
}

- (void)loadWindow
{
    NSPanel *const panel = [[NSPanel alloc] initWithContentRect:NSMakeRect(0., 0., 348., 113.)
                                                      styleMask:NSWindowStyleMaskUtilityWindow
                                                        backing:NSBackingStoreBuffered
                                                          defer:true];
    panel.releasedWhenClosed = false;
    panel.autorecalculatesKeyViewLoop = false;
    panel.allowsToolTipsWhenApplicationIsInactive = false;
    panel.delegate = self;

    NSView *const content = panel.contentView;

    NSTextField *const title_tf = [NSTextField labelWithString:@""];
    title_tf.translatesAutoresizingMaskIntoConstraints = false;
    title_tf.tag = 777;
    title_tf.alignment = NSTextAlignmentCenter;
    title_tf.font = [NSFont systemFontOfSize:NSFont.systemFontSize];
    title_tf.textColor = NSColor.labelColor;
    title_tf.lineBreakMode = NSLineBreakByClipping;
    [title_tf setContentHuggingPriority:251 forOrientation:NSLayoutConstraintOrientationHorizontal];
    [content addSubview:title_tf];
    self.titleTextField = title_tf;

    NSProgressIndicator *const indicator = [[NSProgressIndicator alloc] initWithFrame:NSZeroRect];
    indicator.translatesAutoresizingMaskIntoConstraints = false;
    indicator.style = NSProgressIndicatorStyleBar;
    indicator.minValue = 0.;
    indicator.maxValue = 1.;
    [content addSubview:indicator];
    self.progressIndicator = indicator;

    NSButton *const cancel_btn = [NSButton buttonWithTitle:NSLocalizedString(@"Cancel", "")
                                                    target:self
                                                    action:@selector(OnCancel:)];
    cancel_btn.translatesAutoresizingMaskIntoConstraints = false;
    cancel_btn.bezelStyle = NSBezelStyleRounded;
    cancel_btn.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
    cancel_btn.refusesFirstResponder = true;
    cancel_btn.keyEquivalent = @"\x1b";
    [content addSubview:cancel_btn];

    [NSLayoutConstraint activateConstraints:@[
        [title_tf.topAnchor constraintEqualToAnchor:content.topAnchor constant:20.],
        [title_tf.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:20.],
        [title_tf.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-20.],
        [title_tf.widthAnchor constraintGreaterThanOrEqualToConstant:308.],

        [indicator.topAnchor constraintEqualToAnchor:title_tf.bottomAnchor constant:8.],
        [indicator.leadingAnchor constraintEqualToAnchor:title_tf.leadingAnchor],
        [indicator.trailingAnchor constraintEqualToAnchor:title_tf.trailingAnchor],

        [cancel_btn.topAnchor constraintEqualToAnchor:indicator.bottomAnchor constant:8.],
        [cancel_btn.trailingAnchor constraintEqualToAnchor:indicator.trailingAnchor],
        [cancel_btn.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-20.],
        [cancel_btn.widthAnchor constraintGreaterThanOrEqualToConstant:65.],
    ]];

    self.window = panel;
}

- (void)windowDidLoad
{
    [super windowDidLoad];
    self.window.movableByWindowBackground = true;
}

- (IBAction)OnCancel:(id) [[maybe_unused]] _sender
{
    m_UserCancelled = true;
    if( self.OnCancelOperation )
        self.OnCancelOperation();

    [self Discard];
}

- (void)Show
{
    // consider using modal dialog here.

    if( m_Running )
        return;
    dispatch_to_main_queue_after(g_ShowDelay, [=] {
        if( m_ClientClosed )
            return;
        [self showWindow:self];
        m_Running = true;
    });
}

- (void)Close
{
    m_ClientClosed = true;
    [self Discard];
}

- (void)Discard
{
    if( !m_Running )
        return;

    dispatch_to_main_queue([=] { [self.window close]; });
    m_Running = false;
}

- (void)setTitle:(NSString *)title
{
    if( nc::dispatch_is_main_queue() ) {
        self.titleTextField.stringValue = title;
    }
    else {
        dispatch_async(dispatch_get_main_queue(), [=] { self.titleTextField.stringValue = title; });
    }
}

- (NSString *)title
{
    if( nc::dispatch_is_main_queue() ) {
        return self.titleTextField.stringValue;
    }
    else {
        NSString *result = nil;
        dispatch_sync(dispatch_get_main_queue(), [=, &result] { result = self.titleTextField.stringValue; });
        return result;
    }
}

- (void)setProgress:(double)progress
{
    if( progress == m_Progress )
        return;
    m_Progress = progress;
    if( nc::dispatch_is_main_queue() ) {
        self.progressIndicator.doubleValue = m_Progress;
    }
    else {
        dispatch_async(dispatch_get_main_queue(), [=] { self.progressIndicator.doubleValue = m_Progress; });
    }
}

- (double)progress
{
    return m_Progress;
}

@end
