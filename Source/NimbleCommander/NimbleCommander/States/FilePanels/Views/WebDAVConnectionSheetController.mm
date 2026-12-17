// Copyright (C) 2017-2024 Michael Kazakov. Subject to GNU General Public License version 3.
#include "WebDAVConnectionSheetController.h"
#include <Utility/StringExtras.h>
#include <Base/algo.h>

@interface WebDAVConnectionSheetController () <NSTextFieldDelegate>
@property(nonatomic) bool isValid;
@property(nonatomic) NSTextField *titleTextField;
@property(nonatomic) NSPopUpButton *protocolPopup;
@property(nonatomic) NSTextField *serverTextField;
@property(nonatomic) NSTextField *basePathTextField;
@property(nonatomic) NSTextField *usernameTextField;
@property(nonatomic) NSSecureTextField *passwordTextField;
@property(nonatomic) NSTextField *remotePortTextField;
@property(nonatomic) NSButton *connectButton;

@end

@implementation WebDAVConnectionSheetController {
    std::optional<nc::panel::NetworkConnectionsManager::Connection> m_Original;
    std::optional<std::string> m_Password;
    nc::panel::NetworkConnectionsManager::WebDAV m_Connection;
}
@synthesize setupMode;
@synthesize isValid;
@synthesize titleTextField;
@synthesize protocolPopup;
@synthesize serverTextField;
@synthesize basePathTextField;
@synthesize usernameTextField;
@synthesize passwordTextField;
@synthesize remotePortTextField;
@synthesize connectButton;

- (id)init
{
    self = [super init];
    if( self ) {
        self.isValid = false;
    }
    return self;
}

- (void)loadWindow
{
    NSWindow *const win = [[NSWindow alloc] initWithContentRect:NSMakeRect(0., 0., 415., 310.)
                                                      styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable
                                                        backing:NSBackingStoreBuffered
                                                          defer:true];
    win.releasedWhenClosed = false;
    win.autorecalculatesKeyViewLoop = true;
    win.allowsToolTipsWhenApplicationIsInactive = false;

    NSView *const content = win.contentView;

    NSTextField *const header = [NSTextField labelWithString:NSLocalizedString(@"Connect to WebDAV server:", "")];
    header.translatesAutoresizingMaskIntoConstraints = false;
    header.font = [NSFont boldSystemFontOfSize:NSFont.systemFontSize];
    [content addSubview:header];

    auto make_label = [&](NSString *_text) {
        NSTextField *const lbl = [NSTextField labelWithString:_text];
        lbl.translatesAutoresizingMaskIntoConstraints = false;
        lbl.alignment = NSTextAlignmentRight;
        [content addSubview:lbl];
        return lbl;
    };
    auto make_field = [&](NSString *_placeholder, bool _secure) -> NSTextField * {
        NSTextField *const tf = _secure ? [[NSSecureTextField alloc] initWithFrame:NSZeroRect]
                                        : [[NSTextField alloc] initWithFrame:NSZeroRect];
        tf.translatesAutoresizingMaskIntoConstraints = false;
        tf.placeholderString = _placeholder;
        tf.usesSingleLineMode = true;
        tf.delegate = self;
        [content addSubview:tf];
        return tf;
    };

    NSTextField *const title_lbl = make_label(NSLocalizedString(@"Title:", ""));
    NSTextField *const title_tf = make_field(NSLocalizedString(@"arbitrary title", ""), false);
    self.titleTextField = title_tf;

    NSTextField *const proto_lbl = make_label(NSLocalizedString(@"Protocol:", ""));
    NSPopUpButton *const proto_pop = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:false];
    proto_pop.translatesAutoresizingMaskIntoConstraints = false;
    NSMenuItem *const http_item = [[NSMenuItem alloc] initWithTitle:@"http://" action:nil keyEquivalent:@""];
    http_item.tag = 0;
    [proto_pop.menu addItem:http_item];
    NSMenuItem *const https_item = [[NSMenuItem alloc] initWithTitle:@"https://" action:nil keyEquivalent:@""];
    https_item.tag = 1;
    [proto_pop.menu addItem:https_item];
    [proto_pop selectItemWithTag:1];
    [content addSubview:proto_pop];
    self.protocolPopup = proto_pop;

    NSTextField *const server_lbl = make_label(NSLocalizedString(@"Server:", ""));
    NSTextField *const server_tf = make_field(@"webdav.example.com", false);
    self.serverTextField = server_tf;

    NSTextField *const base_lbl = make_label(NSLocalizedString(@"Base path:", ""));
    NSTextField *const base_tf = make_field(NSLocalizedString(@"e.g. \"dav\", or leave it blank", ""), false);
    self.basePathTextField = base_tf;

    NSTextField *const user_lbl = make_label(NSLocalizedString(@"Username:", ""));
    NSTextField *const user_tf = make_field(@"anonymous", false);
    self.usernameTextField = user_tf;

    NSTextField *const pass_lbl = make_label(NSLocalizedString(@"Password:", ""));
    NSSecureTextField *const pass_tf =
        static_cast<NSSecureTextField *>(make_field(NSLocalizedString(@"passwd", ""), true));
    self.passwordTextField = pass_tf;

    NSTextField *const port_lbl = make_label(NSLocalizedString(@"Remote port:", ""));
    NSTextField *const port_tf = make_field(NSLocalizedString(@"Default", ""), false);
    self.remotePortTextField = port_tf;

    NSButton *const connect_btn = [NSButton buttonWithTitle:NSLocalizedString(@"Connect", "")
                                                     target:self
                                                     action:@selector(onConnect:)];
    connect_btn.translatesAutoresizingMaskIntoConstraints = false;
    connect_btn.bezelStyle = NSBezelStyleRounded;
    connect_btn.alternateTitle = NSLocalizedString(@"Save", "");
    connect_btn.keyEquivalent = @"\r";
    [content addSubview:connect_btn];
    self.connectButton = connect_btn;

    NSButton *const cancel_btn = [NSButton buttonWithTitle:NSLocalizedString(@"Cancel", "")
                                                    target:self
                                                    action:@selector(onCancel:)];
    cancel_btn.translatesAutoresizingMaskIntoConstraints = false;
    cancel_btn.bezelStyle = NSBezelStyleRounded;
    cancel_btn.keyEquivalent = @"\x1b";
    [content addSubview:cancel_btn];

    NSArray<NSTextField *> *const labels = @[title_lbl, proto_lbl, server_lbl, base_lbl, user_lbl, pass_lbl, port_lbl];
    NSArray<NSView *> *const controls = @[title_tf, proto_pop, server_tf, base_tf, user_tf, pass_tf, port_tf];

    NSMutableArray<NSLayoutConstraint *> *const c = [NSMutableArray arrayWithArray:@[
        [header.topAnchor constraintEqualToAnchor:content.topAnchor constant:20.],
        [header.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:20.],
        [header.trailingAnchor constraintLessThanOrEqualToAnchor:content.trailingAnchor constant:-20.],
    ]];

    NSView *prev = header;
    for( NSUInteger i = 0; i < labels.count; ++i ) {
        NSTextField *const lbl = labels[i];
        NSView *const ctl = controls[i];
        const CGFloat gap = (i == 0) ? 14. : 10.;
        [c addObjectsFromArray:@[
            [ctl.topAnchor constraintEqualToAnchor:prev.bottomAnchor constant:gap],
            [ctl.leadingAnchor constraintEqualToAnchor:lbl.trailingAnchor constant:8.],
            [lbl.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:20.],
            [lbl.widthAnchor constraintEqualToConstant:110.],
            [lbl.firstBaselineAnchor constraintEqualToAnchor:ctl.firstBaselineAnchor],
        ]];
        if( ctl == proto_pop || ctl == port_tf )
            [c addObject:[ctl.widthAnchor constraintEqualToConstant:110.]];
        else
            [c addObject:[ctl.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-20.]];
        prev = ctl;
    }

    [c addObjectsFromArray:@[
        [connect_btn.topAnchor constraintEqualToAnchor:prev.bottomAnchor constant:18.],
        [connect_btn.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-20.],
        [connect_btn.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-20.],
        [connect_btn.widthAnchor constraintGreaterThanOrEqualToConstant:88.],

        [cancel_btn.trailingAnchor constraintEqualToAnchor:connect_btn.leadingAnchor constant:-12.],
        [cancel_btn.centerYAnchor constraintEqualToAnchor:connect_btn.centerYAnchor],
        [cancel_btn.widthAnchor constraintGreaterThanOrEqualToConstant:88.],
    ]];
    [NSLayoutConstraint activateConstraints:c];

    win.initialFirstResponder = server_tf;
    self.window = win;
}

- (void)windowDidLoad
{
    [super windowDidLoad];

    if( self.setupMode )
        self.connectButton.title = self.connectButton.alternateTitle;

    if( m_Original ) {
        auto &c = m_Original->Get<nc::panel::NetworkConnectionsManager::WebDAV>();
        self.titleTextField.stringValue = [NSString stringWithUTF8StdString:c.title];
        self.serverTextField.stringValue = [NSString stringWithUTF8StdString:c.host];
        self.basePathTextField.stringValue = [NSString stringWithUTF8StdString:c.path];
        self.usernameTextField.stringValue = [NSString stringWithUTF8StdString:c.user];
        [self.protocolPopup selectItemWithTag:static_cast<int>(c.https)];
        if( c.port > 0 )
            self.remotePortTextField.stringValue = [NSString stringWithFormat:@"%i", c.port];
    }

    if( m_Password )
        self.passwordTextField.stringValue = [NSString stringWithUTF8StdString:*m_Password];

    [self validate];
}

- (void)setConnection:(nc::panel::NetworkConnectionsManager::Connection)connection
{
    m_Original = connection;
}

- (nc::panel::NetworkConnectionsManager::Connection)connection
{
    return nc::panel::NetworkConnectionsManager::Connection(m_Connection);
}

- (void)setPassword:(std::string)_password
{
    m_Password = _password;
}

static const char *SafeStr(const char *_s)
{
    return _s ? _s : "";
}

- (std::string)password
{
    return m_Password ? *m_Password : "";
}

- (IBAction)onConnect:(id) [[maybe_unused]] _sender
{
    if( m_Original )
        m_Connection.uuid = m_Original->Uuid();
    else
        m_Connection.uuid = nc::panel::NetworkConnectionsManager::MakeUUID();

    m_Connection.title = SafeStr(self.titleTextField.stringValue.UTF8String);
    m_Connection.host = SafeStr(self.serverTextField.stringValue.UTF8String);
    m_Connection.path = std::string{nc::base::Trim(SafeStr(self.basePathTextField.stringValue.UTF8String), '/')};
    m_Connection.user = SafeStr(self.usernameTextField.stringValue.UTF8String);
    m_Connection.https = self.protocolPopup.selectedTag == 1;
    m_Connection.port = 0;
    if( self.remotePortTextField.intValue != 0 )
        m_Connection.port = self.remotePortTextField.intValue;

    m_Password = std::string(SafeStr(self.passwordTextField.stringValue.UTF8String));

    [self endSheet:NSModalResponseOK];
}

- (IBAction)onCancel:(id) [[maybe_unused]] _sender
{
    [self endSheet:NSModalResponseCancel];
}

- (void)controlTextDidChange:(NSNotification *) [[maybe_unused]] _obj
{
    [self validate];
}

- (void)validate
{
    self.isValid = self.validateServer && self.validatePort;
    self.connectButton.enabled = self.isValid;
}

- (bool)validateServer
{
    const auto v = self.serverTextField.stringValue;
    return v != nil && v.length > 0;
}

- (bool)validatePort
{
    return !self.remotePortTextField.stringValue || (self.remotePortTextField.stringValue.intValue >= 0 &&
                                                     self.remotePortTextField.stringValue.intValue < 65'536);
}

@end
