// Copyright (C) 2014-2025 Michael Kazakov. Subject to GNU General Public License version 3.
#include "ViewerSheet.h"
#include <Viewer/ViewerViewController.h>
#include <Base/dispatch_cpp.h>
#include <Utility/ObjCpp.h>
#include "Internal.h"

@interface NCViewerSheet () <NSWindowDelegate>

@property(nonatomic) NCViewerView *view;
@property(nonatomic) IBOutlet NSView *viewPlaceholder;
@property(nonatomic) IBOutlet NSPopover *settingsPopover;

- (IBAction)OnClose:(id)sender;

@end

@implementation NCViewerSheet {
    VFSHostPtr m_VFS;
    std::string m_Path;
    std::unique_ptr<nc::vfs::FileWindow> m_FileWindow;

    NCViewerViewController *m_Controller;
}
@synthesize view;
@synthesize viewPlaceholder;
@synthesize settingsPopover;

- (id)initWithFilepath:(std::string)path
                    at:(VFSHostPtr)vfs
         viewerFactory:(const std::function<NCViewerView *(NSRect)> &)_viewer_factory
      viewerController:(NCViewerViewController *)_viewer_controller
{
    dispatch_assert_main_queue();
    self = [super init];
    if( self ) {
        m_VFS = vfs;
        m_Path = path;

        m_Controller = _viewer_controller;
        [m_Controller setFile:path at:vfs];

        self.view = _viewer_factory(NSMakeRect(0, 0, 100, 100));
        self.view.translatesAutoresizingMaskIntoConstraints = false;
        self.view.focusRingType = NSFocusRingTypeNone;
    }
    return self;
}

- (void)loadWindow
{
    using namespace nc::viewer;
    NSPanel *const panel =
        [[NSPanel alloc] initWithContentRect:NSMakeRect(0., 0., 739., 491.)
                                   styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                                             NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable
                                     backing:NSBackingStoreBuffered
                                       defer:true];
    panel.releasedWhenClosed = false;
    panel.allowsToolTipsWhenApplicationIsInactive = false;
    panel.minSize = NSMakeSize(300., 491.);
    panel.frameAutosaveName = @"BigFileViewSheet";
    panel.delegate = self;

    NSView *const content = panel.contentView;

    NSView *const placeholder = [[NSView alloc] initWithFrame:NSZeroRect];
    placeholder.translatesAutoresizingMaskIntoConstraints = false;
    [content addSubview:placeholder];
    self.viewPlaceholder = placeholder;

    auto make_hsep = [&]() {
        NSBox *const sep = [[NSBox alloc] initWithFrame:NSMakeRect(0., 0., 100., 1.)];
        sep.translatesAutoresizingMaskIntoConstraints = false;
        sep.boxType = NSBoxSeparator;
        [content addSubview:sep];
        return sep;
    };
    auto make_vsep = [&]() {
        NSBox *const sep = [[NSBox alloc] initWithFrame:NSMakeRect(0., 0., 1., 100.)];
        sep.translatesAutoresizingMaskIntoConstraints = false;
        sep.boxType = NSBoxSeparator;
        [content addSubview:sep];
        return sep;
    };
    NSBox *const top_sep = make_hsep();
    NSBox *const bot_sep = make_hsep();
    NSBox *const left_sep = make_vsep();
    NSBox *const right_sep = make_vsep();

    NSButton *const close_btn = [NSButton buttonWithTitle:NSLocalizedString(@"Close", "")
                                                   target:self
                                                   action:@selector(OnClose:)];
    close_btn.translatesAutoresizingMaskIntoConstraints = false;
    close_btn.bezelStyle = NSBezelStyleRounded;
    close_btn.keyEquivalent = @"\x1b";
    [content addSubview:close_btn];

    [NSLayoutConstraint activateConstraints:@[
        [top_sep.topAnchor constraintEqualToAnchor:content.topAnchor constant:20.],
        [top_sep.leadingAnchor constraintEqualToAnchor:placeholder.leadingAnchor],
        [top_sep.trailingAnchor constraintEqualToAnchor:placeholder.trailingAnchor],
        [top_sep.heightAnchor constraintEqualToConstant:1.],

        [left_sep.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:20.],
        [left_sep.topAnchor constraintEqualToAnchor:placeholder.topAnchor constant:-1.],
        [left_sep.bottomAnchor constraintEqualToAnchor:placeholder.bottomAnchor constant:1.],
        [left_sep.widthAnchor constraintEqualToConstant:1.],

        [right_sep.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-20.],
        [right_sep.topAnchor constraintEqualToAnchor:placeholder.topAnchor constant:-1.],
        [right_sep.bottomAnchor constraintEqualToAnchor:placeholder.bottomAnchor constant:1.],
        [right_sep.widthAnchor constraintEqualToConstant:1.],

        [placeholder.topAnchor constraintEqualToAnchor:top_sep.bottomAnchor],
        [placeholder.leadingAnchor constraintEqualToAnchor:left_sep.trailingAnchor],
        [placeholder.trailingAnchor constraintEqualToAnchor:right_sep.leadingAnchor],

        [bot_sep.topAnchor constraintEqualToAnchor:placeholder.bottomAnchor],
        [bot_sep.leadingAnchor constraintEqualToAnchor:placeholder.leadingAnchor],
        [bot_sep.trailingAnchor constraintEqualToAnchor:placeholder.trailingAnchor],
        [bot_sep.heightAnchor constraintEqualToConstant:1.],

        [close_btn.topAnchor constraintEqualToAnchor:bot_sep.bottomAnchor constant:20.],
        [close_btn.trailingAnchor constraintEqualToAnchor:placeholder.trailingAnchor],
        [close_btn.leadingAnchor constraintGreaterThanOrEqualToAnchor:content.leadingAnchor constant:20.],
        [close_btn.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-20.],
        [close_btn.widthAnchor constraintGreaterThanOrEqualToConstant:80.],
    ]];

    NSPopover *const popover = [[NSPopover alloc] init];
    popover.animates = false;
    popover.behavior = NSPopoverBehaviorTransient;
    popover.contentViewController = [[NSViewController alloc] init];
    self.settingsPopover = popover;

    panel.initialFirstResponder = placeholder;
    self.window = panel;
}

- (void)dealloc
{
    dispatch_assert_main_queue();
}

- (bool)open
{
    dispatch_assert_background_queue();

    return [m_Controller performBackgroundOpening];
}

- (void)windowDidLoad
{
    [super windowDidLoad];

    [self.viewPlaceholder addSubview:self.view];
    auto viewer = self.view;
    const auto views = NSDictionaryOfVariableBindings(viewer);
    const auto constraints = {@"V:|-(==0)-[viewer]-(==0)-|", @"|-(==0)-[viewer]-(==0)-|"};
    for( auto constraint : constraints ) {
        auto constaints = [NSLayoutConstraint constraintsWithVisualFormat:constraint options:0 metrics:nil views:views];
        [self.viewPlaceholder addConstraints:constaints];
    }

    self.view.wantsLayer = true; // to reduce side-effects of overdrawing by scrolling with touchpad

    m_Controller.view = self.view;

    [m_Controller show];
    m_Controller.nextResponder = self.window.nextResponder;
    self.window.nextResponder = m_Controller;

    [self.window recalculateKeyViewLoop];
    [self.window makeFirstResponder:self.view.keyboardResponder];
}

- (IBAction)OnClose:(id) [[maybe_unused]] _sender
{
    [m_Controller saveFileState];
    [m_Controller clear];
    [self endSheet:NSModalResponseOK];
}

- (IBAction)OnFileInternalBigViewCommand:(id) [[maybe_unused]] _sender
{
    [self OnClose:self];
}

- (void)markInitialSelection:(CFRange)_selection searchTerm:(std::string)_request
{
    [m_Controller markSelection:_selection forSearchTerm:_request];
}

- (IBAction)onSettingsClicked:(id)sender
{
    [self.settingsPopover showRelativeToRect:nc::objc_cast<NSButton>(sender).bounds
                                      ofView:nc::objc_cast<NSButton>(sender)
                               preferredEdge:NSMaxYEdge];
}

@end
