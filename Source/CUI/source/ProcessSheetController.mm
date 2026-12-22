// Copyright (C) 2014-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "ProcessSheetController.h"
#include <Base/dispatch_cpp.h>
#include <atomic>

static const std::chrono::nanoseconds g_ShowDelay = std::chrono::milliseconds{150};

@interface ProcessSheetController () <NSWindowDelegate>
@property(nonatomic) NSTextField *titleTextField;
@property(nonatomic) NSProgressIndicator *progressIndicator;
@end

@implementation ProcessSheetController {
    bool m_Running;       // main queue only
    bool m_ShowScheduled; // main queue only
    std::atomic_bool m_UserCancelled;
    std::atomic_bool m_ClientClosed;
    std::atomic<double> m_Progress;
    std::atomic_bool m_ProgressDispatchPending;
}

@synthesize OnCancelOperation;
@synthesize titleTextField;
@synthesize progressIndicator;

- (bool)userCancelled
{
    return m_UserCancelled.load(std::memory_order_acquire);
}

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
        m_Progress.store(0., std::memory_order_relaxed);
        m_ProgressDispatchPending.store(false, std::memory_order_relaxed);
        m_Running = false;
        m_ShowScheduled = false;
        m_UserCancelled.store(false, std::memory_order_relaxed);
        m_ClientClosed.store(false, std::memory_order_relaxed);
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
    m_UserCancelled.store(true, std::memory_order_release);
    if( self.OnCancelOperation )
        self.OnCancelOperation();

    [self Discard];
}

- (void)Show
{
    dispatch_or_run_in_main_queue([self] {
        if( self->m_Running || self->m_ShowScheduled || self->m_ClientClosed.load(std::memory_order_acquire) )
            return;
        self->m_ShowScheduled = true;
        __weak ProcessSheetController *const weak_self = self;
        dispatch_to_main_queue_after(g_ShowDelay, [weak_self] {
            ProcessSheetController *const me = weak_self;
            if( me == nil )
                return;
            me->m_ShowScheduled = false;
            if( me->m_ClientClosed.load(std::memory_order_acquire) || me->m_Running )
                return;
            [me showWindow:me];
            me->m_Running = true;
        });
    });
}

- (void)Close
{
    m_ClientClosed.store(true, std::memory_order_release);
    [self Discard];
}

- (void)Discard
{
    dispatch_or_run_in_main_queue([self] {
        self->m_ShowScheduled = false;
        if( !self->m_Running )
            return;
        self->m_Running = false;
        [self.window close];
    });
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
    const double prev = m_Progress.exchange(progress, std::memory_order_acq_rel);
    if( prev == progress )
        return;
    if( nc::dispatch_is_main_queue() ) {
        self.progressIndicator.doubleValue = progress;
    }
    else if( !m_ProgressDispatchPending.exchange(true, std::memory_order_acq_rel) ) {
        __weak ProcessSheetController *const weak_self = self;
        dispatch_to_main_queue([weak_self] {
            if( ProcessSheetController *const me = weak_self ) {
                me->m_ProgressDispatchPending.store(false, std::memory_order_release);
                me.progressIndicator.doubleValue = me->m_Progress.load(std::memory_order_acquire);
            }
        });
    }
}

- (double)progress
{
    return m_Progress.load(std::memory_order_acquire);
}

@end
