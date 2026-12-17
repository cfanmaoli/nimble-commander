// Copyright (C) 2017-2025 Michael Kazakov. Subject to GNU General Public License version 3.
#include "BriefOperationViewController.h"
#include "BriefOperationView.h"
#include "Internal.h"
#include <Operations/Localizable.h>
#include "Operation.h"
#include "Statistics.h"
#include "StatisticsFormatter.h"
#include <Base/dispatch_cpp.h>
#include <Utility/ByteCountFormatter.h>
#include <Utility/ObjCpp.h>
#include <Utility/StringExtras.h>

static const std::chrono::milliseconds g_BriefOperationViewAppearTimeout = std::chrono::milliseconds{100};
static const double g_BriefOperationViewRapidUpdateFreq = 30.0;
static const double g_BriefOperationViewSlowUpdateFreq = 1.0;

@interface NCOpsBriefOperationViewController ()
@property(strong, nonatomic) IBOutlet NSTextField *titleLabel;
@property(strong, nonatomic) IBOutlet NSTextField *ETA;
@property(strong, nonatomic) IBOutlet NSProgressIndicator *progressBar;
@property(strong, nonatomic) IBOutlet NSButton *pauseButton;
@property(strong, nonatomic) IBOutlet NSButton *resumeButton;
@property(strong, nonatomic) IBOutlet NSButton *stopButton;
@property(nonatomic) bool isPaused;
@property(nonatomic) bool isCold;
@end

@implementation NCOpsBriefOperationViewController {
    std::shared_ptr<nc::ops::Operation> m_Operation;
    NSTimer *m_RapidTimer;
    NSTimer *m_SlowTimer;
    NSString *m_ETA;
    bool m_ShouldDelayAppearance;
    bool m_Stopped;
    bool m_ObservingMouseOver;
}

@synthesize shouldDelayAppearance = m_ShouldDelayAppearance;
@synthesize titleLabel;
@synthesize ETA;
@synthesize progressBar;
@synthesize pauseButton;
@synthesize resumeButton;
@synthesize stopButton;
@synthesize isPaused;
@synthesize isCold;

- (instancetype)initWithOperation:(const std::shared_ptr<nc::ops::Operation> &)_operation
{
    using namespace nc::ops;
    dispatch_assert_main_queue();
    assert(_operation);

    self = [super initWithNibName:nil bundle:nil];
    if( self ) {
        m_ShouldDelayAppearance = false;
        m_Stopped = false;
        m_ObservingMouseOver = false;
        m_Operation = _operation;
        const auto current_state = _operation->State();
        self.isPaused = current_state == OperationState::Paused;
        self.isCold = current_state == OperationState::Cold;
        _operation->ObserveUnticketed(Operation::NotifyAboutStateChange,
                                      nc::objc_callback_to_main_queue(self, @selector(onOperationStateChanged)));
        _operation->ObserveUnticketed(Operation::NotifyAboutTitleChange,
                                      nc::objc_callback_to_main_queue(self, @selector(onOperationTitleChanged)));
    }
    return self;
}

- (void)dealloc
{
    if( m_ObservingMouseOver && self.isViewLoaded ) {
        [self.view removeObserver:self forKeyPath:@"isMouseOver"];
        m_ObservingMouseOver = false;
    }
}

- (void)loadView
{
    using namespace nc::ops;
    NCOpsBriefOperationView *const root = [[NCOpsBriefOperationView alloc] initWithFrame:NSMakeRect(0., 0., 500., 38.)];
    root.translatesAutoresizingMaskIntoConstraints = false;
    [root setContentHuggingPriority:200 forOrientation:NSLayoutConstraintOrientationHorizontal];

    NSProgressIndicator *const bar = [[NSProgressIndicator alloc] initWithFrame:NSZeroRect];
    bar.translatesAutoresizingMaskIntoConstraints = false;
    bar.wantsLayer = true;
    bar.style = NSProgressIndicatorStyleBar;
    bar.controlSize = NSControlSizeSmall;
    bar.indeterminate = true;
    bar.minValue = 0.;
    bar.maxValue = 1.;
    [bar setContentHuggingPriority:100 forOrientation:NSLayoutConstraintOrientationHorizontal];
    [root addSubview:bar];
    self.progressBar = bar;

    NSTextField *const title_lbl = [NSTextField labelWithString:@""];
    title_lbl.translatesAutoresizingMaskIntoConstraints = false;
    title_lbl.focusRingType = NSFocusRingTypeNone;
    title_lbl.alignment = NSTextAlignmentCenter;
    title_lbl.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
    title_lbl.textColor = NSColor.labelColor;
    title_lbl.usesSingleLineMode = true;
    title_lbl.lineBreakMode = NSLineBreakByTruncatingMiddle;
    [title_lbl setContentHuggingPriority:100 forOrientation:NSLayoutConstraintOrientationHorizontal];
    [root addSubview:title_lbl];
    self.titleLabel = title_lbl;

    NSTextField *const eta_lbl = [NSTextField labelWithString:@""];
    eta_lbl.translatesAutoresizingMaskIntoConstraints = false;
    eta_lbl.focusRingType = NSFocusRingTypeNone;
    eta_lbl.alignment = NSTextAlignmentCenter;
    eta_lbl.font = [NSFont systemFontOfSize:10.];
    eta_lbl.textColor = NSColor.secondaryLabelColor;
    eta_lbl.usesSingleLineMode = true;
    eta_lbl.lineBreakMode = NSLineBreakByClipping;
    [eta_lbl setContentHuggingPriority:100 forOrientation:NSLayoutConstraintOrientationHorizontal];
    [root addSubview:eta_lbl];
    self.ETA = eta_lbl;

    auto make_icon_btn = [&](NSString *_img_name, SEL _action) {
        NSButton *const btn = [[NSButton alloc] initWithFrame:NSZeroRect];
        btn.translatesAutoresizingMaskIntoConstraints = false;
        btn.bordered = false;
        btn.bezelStyle = NSBezelStyleRegularSquare;
        btn.image = [Bundle() imageForResource:_img_name];
        btn.imagePosition = NSImageOnly;
        btn.hidden = true;
        btn.target = self;
        btn.action = _action;
        [root addSubview:btn];
        return btn;
    };

    NSButton *const stop_btn = make_icon_btn(@"xmark.circle.fill.14", @selector(onStop:));
    NSButton *const resume_btn = make_icon_btn(@"arrow.clockwise.circle.fill.14", @selector(onResume:));
    NSButton *const pause_btn = make_icon_btn(@"pause.circle.fill.14", @selector(onPause:));
    self.stopButton = stop_btn;
    self.resumeButton = resume_btn;
    self.pauseButton = pause_btn;

    [NSLayoutConstraint activateConstraints:@[
        [title_lbl.topAnchor constraintEqualToAnchor:root.topAnchor],
        [title_lbl.leadingAnchor constraintEqualToAnchor:root.leadingAnchor],
        [pause_btn.leadingAnchor constraintEqualToAnchor:title_lbl.trailingAnchor constant:-7.],

        [bar.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:9.],
        [bar.centerYAnchor constraintEqualToAnchor:root.centerYAnchor],
        [pause_btn.leadingAnchor constraintEqualToAnchor:bar.trailingAnchor constant:1.],

        [eta_lbl.leadingAnchor constraintEqualToAnchor:root.leadingAnchor],
        [eta_lbl.topAnchor constraintEqualToAnchor:bar.bottomAnchor constant:-1.],
        [eta_lbl.bottomAnchor constraintEqualToAnchor:root.bottomAnchor constant:1.],
        [pause_btn.leadingAnchor constraintEqualToAnchor:eta_lbl.trailingAnchor constant:-8.],

        [pause_btn.centerYAnchor constraintEqualToAnchor:bar.centerYAnchor],
        [pause_btn.widthAnchor constraintEqualToConstant:14.],
        [pause_btn.heightAnchor constraintEqualToConstant:14.],

        [resume_btn.leadingAnchor constraintEqualToAnchor:bar.trailingAnchor constant:1.],
        [resume_btn.centerYAnchor constraintEqualToAnchor:bar.centerYAnchor],
        [resume_btn.widthAnchor constraintEqualToConstant:14.],
        [resume_btn.heightAnchor constraintEqualToConstant:14.],

        [stop_btn.leadingAnchor constraintEqualToAnchor:pause_btn.trailingAnchor constant:2.],
        [stop_btn.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-1.],
        [stop_btn.centerYAnchor constraintEqualToAnchor:pause_btn.centerYAnchor],
        [stop_btn.widthAnchor constraintEqualToConstant:14.],
        [stop_btn.heightAnchor constraintEqualToConstant:14.],
    ]];

    self.view = root;
}

- (void)updateButtonsVisibility
{
    if( !self.isViewLoaded )
        return;
    if( m_Stopped ) {
        self.stopButton.hidden = true;
        self.pauseButton.hidden = true;
        self.resumeButton.hidden = true;
        return;
    }
    const auto view = nc::objc_cast<NCOpsBriefOperationView>(self.view);
    const bool over = view != nil && view.isMouseOver;
    self.stopButton.hidden = !over;
    self.resumeButton.hidden = !over || !self.isPaused;
    self.pauseButton.hidden = !over || self.isPaused;
    self.pauseButton.enabled = !self.isCold;
}

- (void)observeValueForKeyPath:(NSString *)_key_path
                      ofObject:(id)_object
                        change:(NSDictionary<NSKeyValueChangeKey, id> *) [[maybe_unused]] _change
                       context:(void *) [[maybe_unused]] _context
{
    if( _object == self.view && [_key_path isEqualToString:@"isMouseOver"] )
        [self updateButtonsVisibility];
}

- (const std::shared_ptr<nc::ops::Operation> &)operation
{
    return m_Operation;
}

- (bool)isAnimating
{
    return m_RapidTimer != nil;
}

- (void)viewDidLoad
{
    [super viewDidLoad];
    if( m_ShouldDelayAppearance ) {
        self.view.hidden = true;
        dispatch_to_main_queue_after(g_BriefOperationViewAppearTimeout, [self] { self.view.hidden = false; });
    }
    self.ETA.font = [NSFont monospacedDigitSystemFontOfSize:self.ETA.font.pointSize weight:NSFontWeightRegular];
    [self.view addObserver:self forKeyPath:@"isMouseOver" options:0 context:nullptr];
    m_ObservingMouseOver = true;
    [self updateButtonsVisibility];
    [self onOperationTitleChanged];
}

- (void)viewDidAppear
{
    [super viewDidAppear];
    [self startAnimating];
    [self.progressBar startAnimation:self];
}

- (void)viewWillDisappear
{
    [super viewWillDisappear];
    [self stopAnimating];
}

- (void)startAnimating
{
    dispatch_assert_main_queue();
    if( !m_RapidTimer ) {
        m_RapidTimer = [NSTimer scheduledTimerWithTimeInterval:1.0 / g_BriefOperationViewRapidUpdateFreq
                                                        target:self
                                                      selector:@selector(updateRapid)
                                                      userInfo:nil
                                                       repeats:YES];
        m_RapidTimer.tolerance = m_RapidTimer.timeInterval / 10.;
    }
    if( !m_SlowTimer ) {
        m_SlowTimer = [NSTimer scheduledTimerWithTimeInterval:1.0 / g_BriefOperationViewSlowUpdateFreq
                                                       target:self
                                                     selector:@selector(updateSlow)
                                                     userInfo:nil
                                                      repeats:YES];
        m_SlowTimer.tolerance = m_SlowTimer.timeInterval / 10.;
    }
    [self updateSlow];
    [self updateRapid];
}

- (void)stopAnimating
{
    dispatch_assert_main_queue();
    if( m_RapidTimer ) {
        [m_RapidTimer invalidate];
        m_RapidTimer = nil;
    }
    if( m_SlowTimer ) {
        [m_SlowTimer invalidate];
        m_SlowTimer = nil;
    }
}

- (void)updateRapid
{
    const auto preffered_source = m_Operation->Statistics().PreferredSource();
    const auto done = m_Operation->Statistics().DoneFraction(preffered_source);
    if( done != 0.0 && self.progressBar.isIndeterminate ) {
        [self.progressBar setIndeterminate:false];
        [self.progressBar stopAnimation:self];
    }
    self.progressBar.doubleValue = done;
}

- (void)updateSlow
{
    using namespace nc::ops;
    if( m_Operation->State() == OperationState::Cold )
        self.ETA.stringValue = localizable::BriefOperationViewControllerWaitingInTheQueueTitle();
    else
        self.ETA.stringValue = StatisticsFormatter{m_Operation->Statistics()}.ProgressCaption();
}

- (IBAction)onStop:(id) [[maybe_unused]] sender
{
    m_Stopped = true;
    m_Operation->Stop();
    [self updateButtonsVisibility];
}

- (IBAction)onPause:(id) [[maybe_unused]] sender
{
    m_Operation->Pause();
}

- (IBAction)onResume:(id) [[maybe_unused]] sender
{
    m_Operation->Resume();
}

- (void)onOperationStateChanged
{
    using namespace nc::ops;
    const auto new_state = m_Operation->State();
    self.isPaused = new_state == OperationState::Paused;
    self.isCold = new_state == OperationState::Cold;
    [self updateButtonsVisibility];
}

- (void)onOperationTitleChanged
{
    self.titleLabel.stringValue = [NSString stringWithUTF8StdString:m_Operation->Title()];
}

@end
