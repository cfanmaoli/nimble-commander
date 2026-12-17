// Copyright (C) 2016-2024 Michael Kazakov. Subject to GNU General Public License version 3.
#include "AskForPasswordWindowController.h"
#include <Base/dispatch_cpp.h>
#include <Utility/StringExtras.h>

@interface AskForPasswordWindowController ()
@property(nonatomic) NSSecureTextField *Password;
@property(nonatomic) NSTextField *Resource;

@end

@implementation AskForPasswordWindowController
@synthesize Password;
@synthesize Resource;

- (id)initWithResourceName:(NSString *)_name
{
    self = [super initWithWindowNibName:@""];
    if( self ) {
        (void)self.window;
        self.Resource.stringValue = _name ?: @"";
    }
    return self;
}

- (void)loadWindow
{
    NSWindow *const win = [[NSWindow alloc] initWithContentRect:NSMakeRect(0., 0., 407., 144.)
                                                      styleMask:NSWindowStyleMaskTitled
                                                        backing:NSBackingStoreBuffered
                                                          defer:true];
    win.title = NSLocalizedString(@"Password Needed", "");
    win.restorable = false;
    win.releasedWhenClosed = false;
    win.autorecalculatesKeyViewLoop = true;
    win.allowsToolTipsWhenApplicationIsInactive = false;

    NSView *const content = win.contentView;

    NSTextField *const prompt = [NSTextField labelWithString:NSLocalizedString(@"Please provide a password for:", "")];
    prompt.translatesAutoresizingMaskIntoConstraints = false;
    [content addSubview:prompt];

    NSTextField *const resource = [NSTextField labelWithString:@""];
    resource.translatesAutoresizingMaskIntoConstraints = false;
    resource.font = [NSFont boldSystemFontOfSize:NSFont.systemFontSize];
    resource.lineBreakMode = NSLineBreakByTruncatingMiddle;
    [content addSubview:resource];
    self.Resource = resource;

    NSSecureTextField *const passwd = [[NSSecureTextField alloc] initWithFrame:NSZeroRect];
    passwd.translatesAutoresizingMaskIntoConstraints = false;
    passwd.usesSingleLineMode = true;
    [content addSubview:passwd];
    self.Password = passwd;

    NSButton *const ok_btn = [NSButton buttonWithTitle:NSLocalizedString(@"OK", "")
                                                target:self
                                                action:@selector(onOk:)];
    ok_btn.translatesAutoresizingMaskIntoConstraints = false;
    ok_btn.bezelStyle = NSBezelStyleRounded;
    ok_btn.keyEquivalent = @"\r";
    [content addSubview:ok_btn];

    NSButton *const cancel_btn = [NSButton buttonWithTitle:NSLocalizedString(@"Cancel", "")
                                                    target:self
                                                    action:@selector(onCancel:)];
    cancel_btn.translatesAutoresizingMaskIntoConstraints = false;
    cancel_btn.bezelStyle = NSBezelStyleRounded;
    cancel_btn.keyEquivalent = @"\x1b";
    [content addSubview:cancel_btn];

    [NSLayoutConstraint activateConstraints:@[
        [prompt.topAnchor constraintEqualToAnchor:content.topAnchor constant:20.],
        [prompt.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:20.],
        [prompt.trailingAnchor constraintLessThanOrEqualToAnchor:content.trailingAnchor constant:-20.],

        [resource.topAnchor constraintEqualToAnchor:prompt.bottomAnchor constant:6.],
        [resource.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:20.],
        [resource.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-20.],

        [passwd.topAnchor constraintEqualToAnchor:resource.bottomAnchor constant:10.],
        [passwd.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:20.],
        [passwd.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-20.],

        [ok_btn.topAnchor constraintEqualToAnchor:passwd.bottomAnchor constant:16.],
        [ok_btn.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-20.],
        [ok_btn.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-20.],
        [ok_btn.widthAnchor constraintGreaterThanOrEqualToConstant:80.],

        [cancel_btn.trailingAnchor constraintEqualToAnchor:ok_btn.leadingAnchor constant:-12.],
        [cancel_btn.centerYAnchor constraintEqualToAnchor:ok_btn.centerYAnchor],
        [cancel_btn.widthAnchor constraintGreaterThanOrEqualToConstant:80.],
    ]];

    win.initialFirstResponder = passwd;
    self.window = win;
}

- (NSString *)enteredPasswd
{
    return self.Password.stringValue ? self.Password.stringValue : @"";
}

- (IBAction)onOk:(id) [[maybe_unused]] _sender
{
    if( NSApp.modalWindow == self.window ) {
        [self.window close];
        [NSApp stopModalWithCode:NSModalResponseOK];
    }
    else {
        // ...
    }
}

- (IBAction)onCancel:(id) [[maybe_unused]] _sender
{
    if( NSApp.modalWindow == self.window ) {
        [self.window close];
        [NSApp stopModalWithCode:NSModalResponseCancel];
    }
    else {
        // ...
    }
}
@end

// consider the following:
// http://stackoverflow.com/questions/25310545/how-to-let-dropboxapi-work-in-runmodalforwindow

bool RunAskForPasswordModalWindow(const std::string &_password_for, std::string &_passwd)
{
    if( !nc::dispatch_is_main_queue() ) {
        bool r = false;
        dispatch_sync(dispatch_get_main_queue(), [&] { r = RunAskForPasswordModalWindow(_password_for, _passwd); });
        return r;
    }

    const auto wnd =
        [[AskForPasswordWindowController alloc] initWithResourceName:[NSString stringWithUTF8StdString:_password_for]];
    const NSModalResponse ret = [NSApp runModalForWindow:wnd.window];
    if( ret == NSModalResponseOK ) {
        _passwd = wnd.enteredPasswd.UTF8String;
        return true;
    }
    return false;
}
