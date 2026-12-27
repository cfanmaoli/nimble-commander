// Copyright (C) 2016-2025 Michael Kazakov. Subject to GNU General Public License version 3.
#include <NimbleCommander/Bootstrap/AppDelegate.h>
#include <NimbleCommander/Core/Theming/Theme.h>
#include <NimbleCommander/Core/Theming/ThemesManager.h>
#include "../MainWindowController.h"
#include <Viewer/ViewerViewController.h>
#include <Utility/ActionsShortcutsManager.h>
#include "MainWindowInternalViewerState.h"
#include <Base/dispatch_cpp.h>
#include <Utility/ObjCpp.h>

@interface MainWindowInternalViewerState ()

@property(nonatomic) NCViewerView *embeddedFileView;

@end

@implementation MainWindowInternalViewerState {
    NCViewerViewController *m_Controller;
    NSLayoutConstraint *m_TopLayoutConstraint;
    const nc::utility::ActionsShortcutsManager *m_ActionsShortcutsManager;
    nc::ThemesManager::ObservationTicket m_ThemeObservation;
}
@synthesize embeddedFileView;

- (id)initWithFrame:(NSRect)_frame_rect
              viewerFactory:(const std::function<NCViewerView *(NSRect)> &)_viewer_factory
                 controller:(NCViewerViewController *)_viewer_controller
    actionsShortcutsManager:(const nc::utility::ActionsShortcutsManager &)_actions_shortcuts_manager
{
    dispatch_assert_main_queue();
    self = [super initWithFrame:_frame_rect];
    if( self ) {
        m_ActionsShortcutsManager = &_actions_shortcuts_manager;

        self.translatesAutoresizingMaskIntoConstraints = false;

        auto viewer = _viewer_factory(NSMakeRect(0, 0, 100, 100));
        viewer.translatesAutoresizingMaskIntoConstraints = false;
        [self addSubview:viewer];
        self.embeddedFileView = viewer;

        const auto views = NSDictionaryOfVariableBindings(viewer);
        const auto constraints = {@"V:|-(==0@250)-[viewer]-(==0)-|", @"|-(==0)-[viewer]-(==0)-|"};
        for( auto constraint : constraints )
            [self addConstraints:[NSLayoutConstraint constraintsWithVisualFormat:constraint
                                                                         options:0
                                                                         metrics:nil
                                                                           views:views]];
        m_Controller = _viewer_controller;
        [self hookController];

        __weak MainWindowInternalViewerState *const weak_self = self;
        if( NCAppDelegate *const app = NCAppDelegate.me ) {
            m_ThemeObservation = app.themesManager.ObserveChanges(
                nc::ThemesManager::Notifications::Viewer | nc::ThemesManager::Notifications::Appearance, [weak_self] {
                    if( MainWindowInternalViewerState *const me = weak_self ) {
                        me.window.backgroundColor = nc::CurrentTheme()->ViewerOverlayColor();
                        [me setNeedsDisplay:true];
                    }
                });
        }
    }
    return self;
}

- (void)hookController
{
    dispatch_assert_main_queue();
    self.embeddedFileView.focusRingType = NSFocusRingTypeNone;
    m_Controller.view = self.embeddedFileView;
}

- (BOOL)acceptsFirstResponder
{
    return true;
}

- (NSView *)windowStateContentView
{
    return self;
}

- (NSToolbar *)windowStateToolbar
{
    return nil;
}

- (bool)windowStateNeedsTitle
{
    return true;
}

- (bool)openFile:(const std::string &)_path atVFS:(const VFSHostPtr &)_host
{
    [m_Controller setFile:_path at:_host];
    return [m_Controller performBackgroundOpening];
}

- (void)windowStateDidBecomeAssigned
{
    m_TopLayoutConstraint = [NSLayoutConstraint constraintWithItem:self.embeddedFileView
                                                         attribute:NSLayoutAttributeTop
                                                         relatedBy:NSLayoutRelationEqual
                                                            toItem:self.window.contentLayoutGuide
                                                         attribute:NSLayoutAttributeTop
                                                        multiplier:1
                                                          constant:0];
    m_TopLayoutConstraint.active = true;
    self.window.backgroundColor = nc::CurrentTheme()->ViewerOverlayColor();
    [self setNeedsDisplay:true];
    [self layoutSubtreeIfNeeded];

    m_Controller.nextResponder = self.window.nextResponder;
    self.window.nextResponder = m_Controller;

    [m_Controller show];
    self.window.title = m_Controller.verboseTitle;
    if( ![self.embeddedFileView.window makeFirstResponder:self.embeddedFileView.keyboardResponder] )
        [self.window makeFirstResponder:self];
}

- (void)windowStateDidResign
{
    m_TopLayoutConstraint.active = false;
    self.window.nextResponder = m_Controller.nextResponder;
    m_Controller.nextResponder = nil;
}

- (void)windowStateWillClose
{
    dispatch_assert_main_queue();
    if( [m_Controller isOpened] ) {
        [m_Controller saveFileState];
        [m_Controller clear];
    }
}

- (void)closeViewer
{
    dispatch_assert_main_queue();
    [m_Controller saveFileState];
    [m_Controller clear];
    if( id delegate = self.window.delegate; [delegate respondsToSelector:@selector(ResignAsWindowState:)] )
        [static_cast<NCMainWindowController *>(delegate) ResignAsWindowState:self];
}

- (void)cancelOperation:(id) [[maybe_unused]] _sender
{
    dispatch_assert_main_queue();
    if( [m_Controller dismissSearchViewIfVisible] )
        return;
    [self closeViewer];
}

- (IBAction)performClose:(id) [[maybe_unused]] _sender
{
    [self closeViewer];
}

- (IBAction)OnFileInternalBigViewCommand:(id) [[maybe_unused]] _sender
{
    [self closeViewer];
}

- (BOOL)validateMenuItem:(NSMenuItem *)item
{
    const long tag = item.tag;
    static const int close_tag = m_ActionsShortcutsManager->TagFromAction("menu.file.close").value();
    if( tag == close_tag ) {
        item.title = NSLocalizedString(@"Close Viewer", "Menu item title for closing internal viewer state");
        return true;
    }
    return true;
}

- (BOOL)isOpaque
{
    return true;
}
- (BOOL)wantsUpdateLayer
{
    return true;
}
- (void)updateLayer
{
    self.layer.backgroundColor = nc::CurrentTheme()->ViewerOverlayColor().CGColor;
}

@end
