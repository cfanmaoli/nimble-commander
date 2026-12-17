// Copyright (C) 2014-2024 Michael Kazakov. Subject to GNU General Public License version 3.
#include <NimbleCommander/Core/Alert.h>
#include <Panel/NetworkConnectionsManager.h>
#include "FTPConnectionSheetController.h"
#include <Utility/StringExtras.h>

@interface FTPConnectionSheetController () <NSTextFieldDelegate>
@property(nonatomic) NSString *title;
@property(nonatomic) NSString *server;
@property(nonatomic) NSString *username;
@property(nonatomic) NSString *passwordEntered;
@property(nonatomic) NSString *path;
@property(nonatomic) NSString *port;
@property(nonatomic) NSTextField *titleField;
@property(nonatomic) NSTextField *serverField;
@property(nonatomic) NSTextField *usernameField;
@property(nonatomic) NSSecureTextField *passwordField;
@property(nonatomic) NSTextField *pathField;
@property(nonatomic) NSTextField *portField;
@property(nonatomic) NSButton *activeCheckbox;
@property(nonatomic) NSButton *connectButton;
@property(nonatomic) BOOL active;
@property(nonatomic) bool isValid;
@end

@implementation FTPConnectionSheetController {
    std::optional<nc::panel::NetworkConnectionsManager::Connection> m_Original;
    nc::panel::NetworkConnectionsManager::FTP m_Connection;
}
@synthesize setupMode;
@synthesize title;
@synthesize server;
@synthesize username;
@synthesize passwordEntered;
@synthesize path;
@synthesize port;
@synthesize titleField;
@synthesize serverField;
@synthesize usernameField;
@synthesize passwordField;
@synthesize pathField;
@synthesize portField;
@synthesize activeCheckbox;
@synthesize connectButton;
@synthesize active;
@synthesize isValid;

- (instancetype)init
{
    self = [super init];
    if( self ) {
        self.isValid = false;
    }
    return self;
}

- (void)loadWindow
{
    NSPanel *const panel = [[NSPanel alloc] initWithContentRect:NSMakeRect(0., 0., 415., 320.)
                                                      styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable
                                                        backing:NSBackingStoreBuffered
                                                          defer:true];
    panel.releasedWhenClosed = false;
    panel.autorecalculatesKeyViewLoop = true;
    panel.allowsToolTipsWhenApplicationIsInactive = false;

    NSView *const content = panel.contentView;

    NSTextField *const header = [NSTextField labelWithString:NSLocalizedString(@"Connect to FTP server:", "")];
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
    self.titleField = title_tf;

    NSTextField *const server_lbl = make_label(NSLocalizedString(@"Server:", ""));
    NSTextField *const server_tf = make_field(@"ftp.example.com", false);
    self.serverField = server_tf;

    NSTextField *const user_lbl = make_label(NSLocalizedString(@"Username:", ""));
    NSTextField *const user_tf = make_field(@"anonymous", false);
    self.usernameField = user_tf;

    NSTextField *const pass_lbl = make_label(NSLocalizedString(@"Password:", ""));
    NSSecureTextField *const pass_tf = static_cast<NSSecureTextField *>(make_field(@"anonymous@domain.com", true));
    self.passwordField = pass_tf;

    NSTextField *const path_lbl = make_label(NSLocalizedString(@"Remote path:", ""));
    NSTextField *const path_tf = make_field(@"/", false);
    self.pathField = path_tf;

    NSTextField *const port_lbl = make_label(NSLocalizedString(@"Remote port:", ""));
    NSTextField *const port_tf = make_field(@"21", false);
    self.portField = port_tf;

    NSButton *const active_cb = [NSButton checkboxWithTitle:NSLocalizedString(@"Active mode", "")
                                                     target:self
                                                     action:@selector(onActiveModeChanged:)];
    active_cb.translatesAutoresizingMaskIntoConstraints = false;
    [content addSubview:active_cb];
    self.activeCheckbox = active_cb;

    NSButton *const connect_btn = [NSButton buttonWithTitle:NSLocalizedString(@"Connect", "")
                                                     target:self
                                                     action:@selector(OnConnect:)];
    connect_btn.translatesAutoresizingMaskIntoConstraints = false;
    connect_btn.bezelStyle = NSBezelStyleRounded;
    connect_btn.alternateTitle = NSLocalizedString(@"Save", "");
    connect_btn.keyEquivalent = @"\r";
    [content addSubview:connect_btn];
    self.connectButton = connect_btn;

    NSButton *const cancel_btn = [NSButton buttonWithTitle:NSLocalizedString(@"Cancel", "")
                                                    target:self
                                                    action:@selector(OnClose:)];
    cancel_btn.translatesAutoresizingMaskIntoConstraints = false;
    cancel_btn.bezelStyle = NSBezelStyleRounded;
    cancel_btn.keyEquivalent = @"\x1b";
    [content addSubview:cancel_btn];

    NSArray<NSTextField *> *const labels = @[title_lbl, server_lbl, user_lbl, pass_lbl, path_lbl, port_lbl];
    NSArray<NSTextField *> *const fields = @[title_tf, server_tf, user_tf, pass_tf, path_tf, port_tf];

    NSMutableArray<NSLayoutConstraint *> *const c = [NSMutableArray arrayWithArray:@[
        [header.topAnchor constraintEqualToAnchor:content.topAnchor constant:20.],
        [header.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:20.],
        [header.trailingAnchor constraintLessThanOrEqualToAnchor:content.trailingAnchor constant:-20.],
    ]];

    NSView *prev = header;
    for( NSUInteger i = 0; i < labels.count; ++i ) {
        NSTextField *const lbl = labels[i];
        NSTextField *const tf = fields[i];
        const CGFloat gap = (i == 0) ? 14. : 10.;
        [c addObjectsFromArray:@[
            [tf.topAnchor constraintEqualToAnchor:prev.bottomAnchor constant:gap],
            [tf.leadingAnchor constraintEqualToAnchor:lbl.trailingAnchor constant:8.],
            [tf.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-20.],
            [lbl.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:20.],
            [lbl.widthAnchor constraintEqualToConstant:110.],
            [lbl.firstBaselineAnchor constraintEqualToAnchor:tf.firstBaselineAnchor],
        ]];
        prev = tf;
    }

    [c addObjectsFromArray:@[
        [active_cb.topAnchor constraintEqualToAnchor:prev.bottomAnchor constant:12.],
        [active_cb.leadingAnchor constraintEqualToAnchor:title_tf.leadingAnchor],

        [connect_btn.topAnchor constraintEqualToAnchor:active_cb.bottomAnchor constant:18.],
        [connect_btn.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-20.],
        [connect_btn.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-20.],
        [connect_btn.widthAnchor constraintGreaterThanOrEqualToConstant:88.],

        [cancel_btn.trailingAnchor constraintEqualToAnchor:connect_btn.leadingAnchor constant:-12.],
        [cancel_btn.centerYAnchor constraintEqualToAnchor:connect_btn.centerYAnchor],
        [cancel_btn.widthAnchor constraintGreaterThanOrEqualToConstant:88.],
    ]];
    [NSLayoutConstraint activateConstraints:c];

    panel.initialFirstResponder = server_tf;
    self.window = panel;
}

- (void)windowDidLoad
{
    [super windowDidLoad];
    if( !self.passwordEntered )
        self.passwordEntered = @"";

    if( self.setupMode )
        self.connectButton.title = self.connectButton.alternateTitle;

    if( m_Original ) {
        auto &c = m_Original->Get<nc::panel::NetworkConnectionsManager::FTP>();
        self.title = [NSString stringWithUTF8StdString:c.title];
        self.server = [NSString stringWithUTF8StdString:c.host];
        self.username = [NSString stringWithUTF8StdString:c.user];
        self.path = [NSString stringWithUTF8StdString:c.path];
        self.port = [NSString stringWithFormat:@"%li", c.port];
        self.active = c.active;
    }

    self.titleField.stringValue = self.title ?: @"";
    self.serverField.stringValue = self.server ?: @"";
    self.usernameField.stringValue = self.username ?: @"";
    self.passwordField.stringValue = self.passwordEntered ?: @"";
    self.pathField.stringValue = self.path ?: @"";
    self.portField.stringValue = self.port ?: @"";
    self.activeCheckbox.state = self.active ? NSControlStateValueOn : NSControlStateValueOff;

    [self validate];
}

- (void)syncFieldsToProperties
{
    self.title = self.titleField.stringValue ?: @"";
    self.server = self.serverField.stringValue ?: @"";
    self.username = self.usernameField.stringValue ?: @"";
    self.passwordEntered = self.passwordField.stringValue ?: @"";
    self.path = self.pathField.stringValue ?: @"";
    self.port = self.portField.stringValue ?: @"";
    self.active = self.activeCheckbox.state == NSControlStateValueOn;
}

- (IBAction)onActiveModeChanged:(id) [[maybe_unused]] _sender
{
    self.active = self.activeCheckbox.state == NSControlStateValueOn;
}

- (IBAction)OnConnect:(id) [[maybe_unused]] _sender
{
    [self syncFieldsToProperties];
    if( m_Original )
        m_Connection.uuid = m_Original->Uuid();
    else
        m_Connection.uuid = nc::panel::NetworkConnectionsManager::MakeUUID();

    m_Connection.title = self.title.UTF8String ? self.title.UTF8String : "";
    m_Connection.host = self.server.UTF8String ? self.server.UTF8String : "";
    m_Connection.user = self.username ? self.username.UTF8String : "";
    m_Connection.path = self.path ? self.path.UTF8String : "/";
    if( m_Connection.path.empty() || m_Connection.path[0] != '/' )
        m_Connection.path = "/";
    m_Connection.port = 21;
    if( self.port.intValue != 0 )
        m_Connection.port = self.port.intValue;
    m_Connection.active = self.active;

    [self endSheet:NSModalResponseOK];
}

- (IBAction)OnClose:(id) [[maybe_unused]] _sender
{
    [self endSheet:NSModalResponseCancel];
}

- (nc::panel::NetworkConnectionsManager::Connection)result
{
    return nc::panel::NetworkConnectionsManager::Connection(m_Connection);
}

- (void)setConnection:(nc::panel::NetworkConnectionsManager::Connection)connection
{
    m_Original = connection;
}

- (nc::panel::NetworkConnectionsManager::Connection)connection
{
    return nc::panel::NetworkConnectionsManager::Connection(m_Connection);
}

- (void)setPassword:(std::string)password
{
    self.passwordEntered = [NSString stringWithUTF8StdString:password];
}

- (std::string)password
{
    return self.passwordEntered ? self.passwordEntered.UTF8String : "";
}

- (bool)validateServer
{
    return self.server && self.server.length > 0;
}

- (void)validate
{
    const auto valid_server = [self validateServer];
    self.isValid = valid_server;
    self.connectButton.enabled = self.isValid;
}

- (void)controlTextDidChange:(NSNotification *) [[maybe_unused]] _obj
{
    [self syncFieldsToProperties];
    [self validate];
}

@end
