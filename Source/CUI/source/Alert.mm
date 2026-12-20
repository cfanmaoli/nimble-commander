// Copyright (C) 2017-2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#include <CUI/Alert.h>

@interface NCAlertWindowController : NSWindowController
@end

@implementation NCAlertWindowController

- (void)moveRight:(id)sender
{
    [self.window selectNextKeyView:sender];
}

- (void)moveLeft:(id)sender
{
    [self.window selectPreviousKeyView:sender];
}

@end

@implementation NCAlert {
    NSAlert *m_Alert;
    NCAlertWindowController *m_Controller;
}

+ (NCAlert *)alertWithError:(NSError *)error
{
    NSAlert *a = [NSAlert alertWithError:error];
    return [[NCAlert alloc] initWithAlert:a];
}

- (instancetype)init
{
    return [self initWithAlert:[[NSAlert alloc] init]];
}

- (instancetype)initWithAlert:(NSAlert *)_alert
{
    self = [super init];
    if( self ) {
        m_Alert = _alert;

        // m_Alert.window has no controller set, at least in 10.12/13.
        // use this fact to hijack the panel's window and move focus with arrow buttons:
        m_Controller = [[NCAlertWindowController alloc] initWithWindow:m_Alert.window];
    }
    return self;
}

- (NSString *)messageText
{
    return m_Alert.messageText;
}

- (void)setMessageText:(NSString *)messageText
{
    m_Alert.messageText = messageText;
}

- (NSString *)informativeText
{
    return m_Alert.informativeText;
}

- (void)setInformativeText:(NSString *)informativeText
{
    m_Alert.informativeText = informativeText;
}

- (NSImage *)icon
{
    return m_Alert.icon;
}

- (void)setIcon:(NSImage *)icon
{
    m_Alert.icon = icon;
}

- (NSButton *)addButtonWithTitle:(NSString *)title
{
    return [m_Alert addButtonWithTitle:title];
}

- (NSArray<NSButton *> *)buttons
{
    return m_Alert.buttons;
}

- (BOOL)showsHelp
{
    return m_Alert.showsHelp;
}

- (void)setShowsHelp:(BOOL)showsHelp
{
    m_Alert.showsHelp = showsHelp;
}

- (NSString *)helpAnchor
{
    return m_Alert.helpAnchor;
}

- (void)setHelpAnchor:(NSString *)helpAnchor
{
    m_Alert.helpAnchor = helpAnchor;
}

- (NSAlertStyle)alertStyle
{
    return m_Alert.alertStyle;
}

- (void)setAlertStyle:(NSAlertStyle)alertStyle
{
    m_Alert.alertStyle = alertStyle;
}

- (NSView *)accessoryView
{
    return m_Alert.accessoryView;
}

- (void)setAccessoryView:(NSView *)accessoryView
{
    m_Alert.accessoryView = accessoryView;
}

- (NSModalResponse)runModal
{
    return [m_Alert runModal];
}

- (void)beginSheetModalForWindow:(NSWindow *)sheetWindow
               completionHandler:(void (^__nullable)(NSModalResponse returnCode))handler
{
    // Retain `self` for the lifetime of the sheet without creating a persistent ivar cycle.
    NCAlert *const kept_alive = self;
    [m_Alert beginSheetModalForWindow:sheetWindow
                    completionHandler:^(NSModalResponse returnCode) {
                      if( handler )
                          handler(returnCode);
                      (void)kept_alive;
                    }];
}

- (NSWindow *)window
{
    return m_Alert.window;
}

@end
