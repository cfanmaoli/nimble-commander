// Copyright (C) 2014-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include <Base/CommonPaths.h>
#include <Base/debug.h>
#include <VFS/NetSFTP.h>
#include "SFTPConnectionSheetController.h"
#include <Utility/StringExtras.h>

[[clang::no_destroy]] static const auto g_SSHdir = nc::base::CommonPaths::Home() + ".ssh/";

@interface SFTPConnectionSheetController () <NSTextFieldDelegate>
@property(nonatomic) NSString *title;
@property(nonatomic) NSString *server;
@property(nonatomic) NSString *username;
@property(nonatomic) NSString *passwordEntered;
@property(nonatomic) NSString *port;
@property(nonatomic) NSString *keypath;
@property(nonatomic) NSButton *connectButton;
@property(nonatomic) NSButton *builtinSSHCheckbox;
@property(nonatomic) NSTextField *titleField;
@property(nonatomic) NSTextField *serverField;
@property(nonatomic) NSTextField *usernameField;
@property(nonatomic) NSSecureTextField *passwordField;
@property(nonatomic) NSTextField *keypathField;
@property(nonatomic) NSTextField *portField;
@property(nonatomic) NSImageView *invalidPasswordIcon;
@property(nonatomic) NSImageView *invalidKeypathIcon;
@property(nonatomic) bool useBuiltinSSH;
@property(nonatomic) bool isValid;
@property(nonatomic) bool invalidPassword;
@property(nonatomic) bool invalidKeypath;

@end

static bool ValidateFileExistence(const std::string &_filepath)
{
    return access(_filepath.c_str(), R_OK) == 0;
}

@implementation SFTPConnectionSheetController {
    std::optional<nc::panel::NetworkConnectionsManager::Connection> m_Original;
    nc::panel::NetworkConnectionsManager::SFTP m_Connection;
    bool m_UseBuiltinSSH;
}
@synthesize setupMode;
@synthesize title;
@synthesize server;
@synthesize username;
@synthesize passwordEntered;
@synthesize port;
@synthesize keypath;
@synthesize connectButton;
@synthesize builtinSSHCheckbox;
@synthesize titleField;
@synthesize serverField;
@synthesize usernameField;
@synthesize passwordField;
@synthesize keypathField;
@synthesize portField;
@synthesize invalidPasswordIcon;
@synthesize invalidKeypathIcon;
@synthesize isValid;
@synthesize invalidPassword;
@synthesize invalidKeypath;

- (id)init
{
    self = [super init];
    if( self ) {
        // No key is preselected: by default ssh picks keys from its configuration and the agent.
        m_UseBuiltinSSH = false;
        self.isValid = false;
        self.invalidPassword = false;
        self.invalidKeypath = false;
    }
    return self;
}

- (void)loadWindow
{
    NSPanel *const panel = [[NSPanel alloc] initWithContentRect:NSMakeRect(0., 0., 430., 310.)
                                                      styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable
                                                        backing:NSBackingStoreBuffered
                                                          defer:true];
    panel.releasedWhenClosed = false;
    panel.autorecalculatesKeyViewLoop = true;
    panel.allowsToolTipsWhenApplicationIsInactive = false;

    NSView *const content = panel.contentView;

    NSTextField *const header = [NSTextField labelWithString:NSLocalizedString(@"Connect to SFTP server:", "")];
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
    auto make_alert_icon = [&]() {
        NSImageView *const iv = [[NSImageView alloc] initWithFrame:NSZeroRect];
        iv.translatesAutoresizingMaskIntoConstraints = false;
        iv.image = [NSImage imageNamed:@"AlertStop"];
        iv.imageScaling = NSImageScaleProportionallyDown;
        iv.hidden = true;
        [content addSubview:iv];
        return iv;
    };

    NSTextField *const title_lbl = make_label(NSLocalizedString(@"Title:", ""));
    NSTextField *const title_tf = make_field(NSLocalizedString(@"arbitrary title", ""), false);
    self.titleField = title_tf;

    NSTextField *const server_lbl = make_label(NSLocalizedString(@"Server:", ""));
    NSTextField *const server_tf = make_field(@"", false);
    self.serverField = server_tf;

    NSTextField *const user_lbl = make_label(NSLocalizedString(@"Username:", ""));
    NSTextField *const user_tf = make_field(@"", false);
    self.usernameField = user_tf;

    NSTextField *const pass_lbl = make_label(NSLocalizedString(@"Password:", ""));
    NSSecureTextField *const pass_tf =
        static_cast<NSSecureTextField *>(make_field(NSLocalizedString(@"server password or key passphrase", ""), true));
    self.passwordField = pass_tf;
    NSImageView *const bad_pass = make_alert_icon();
    self.invalidPasswordIcon = bad_pass;

    NSTextField *const key_lbl = make_label(NSLocalizedString(@"Key file:", ""));
    NSTextField *const key_tf = make_field(@"", false);
    self.keypathField = key_tf;
    NSButton *const key_btn = [NSButton buttonWithTitle:@"🔑" target:self action:@selector(OnChooseKey:)];
    key_btn.translatesAutoresizingMaskIntoConstraints = false;
    key_btn.bezelStyle = NSBezelStyleSmallSquare;
    [content addSubview:key_btn];
    NSImageView *const bad_key = make_alert_icon();
    self.invalidKeypathIcon = bad_key;

    NSTextField *const port_lbl = make_label(NSLocalizedString(@"Remote port:", ""));
    NSTextField *const port_tf = make_field(@"", false);
    self.portField = port_tf;

    NSButton *const builtin_cb = [NSButton checkboxWithTitle:@"" target:self action:@selector(onUseBuiltinSSHChanged:)];
    builtin_cb.translatesAutoresizingMaskIntoConstraints = false;
    [content addSubview:builtin_cb];
    self.builtinSSHCheckbox = builtin_cb;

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

    [NSLayoutConstraint activateConstraints:@[
        [header.topAnchor constraintEqualToAnchor:content.topAnchor constant:20.],
        [header.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:20.],
        [header.trailingAnchor constraintLessThanOrEqualToAnchor:content.trailingAnchor constant:-20.],

        [title_lbl.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:20.],
        [title_lbl.widthAnchor constraintEqualToConstant:105.],
        [title_lbl.firstBaselineAnchor constraintEqualToAnchor:title_tf.firstBaselineAnchor],
        [title_tf.topAnchor constraintEqualToAnchor:header.bottomAnchor constant:14.],
        [title_tf.leadingAnchor constraintEqualToAnchor:title_lbl.trailingAnchor constant:8.],
        [title_tf.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-28.],

        [server_lbl.leadingAnchor constraintEqualToAnchor:title_lbl.leadingAnchor],
        [server_lbl.widthAnchor constraintEqualToAnchor:title_lbl.widthAnchor],
        [server_lbl.firstBaselineAnchor constraintEqualToAnchor:server_tf.firstBaselineAnchor],
        [server_tf.topAnchor constraintEqualToAnchor:title_tf.bottomAnchor constant:10.],
        [server_tf.leadingAnchor constraintEqualToAnchor:title_tf.leadingAnchor],
        [server_tf.trailingAnchor constraintEqualToAnchor:title_tf.trailingAnchor],

        [user_lbl.leadingAnchor constraintEqualToAnchor:title_lbl.leadingAnchor],
        [user_lbl.widthAnchor constraintEqualToAnchor:title_lbl.widthAnchor],
        [user_lbl.firstBaselineAnchor constraintEqualToAnchor:user_tf.firstBaselineAnchor],
        [user_tf.topAnchor constraintEqualToAnchor:server_tf.bottomAnchor constant:10.],
        [user_tf.leadingAnchor constraintEqualToAnchor:title_tf.leadingAnchor],
        [user_tf.trailingAnchor constraintEqualToAnchor:title_tf.trailingAnchor],

        [pass_lbl.leadingAnchor constraintEqualToAnchor:title_lbl.leadingAnchor],
        [pass_lbl.widthAnchor constraintEqualToAnchor:title_lbl.widthAnchor],
        [pass_lbl.firstBaselineAnchor constraintEqualToAnchor:pass_tf.firstBaselineAnchor],
        [pass_tf.topAnchor constraintEqualToAnchor:user_tf.bottomAnchor constant:10.],
        [pass_tf.leadingAnchor constraintEqualToAnchor:title_tf.leadingAnchor],
        [pass_tf.trailingAnchor constraintEqualToAnchor:title_tf.trailingAnchor],

        [bad_pass.leadingAnchor constraintEqualToAnchor:pass_tf.trailingAnchor constant:4.],
        [bad_pass.centerYAnchor constraintEqualToAnchor:pass_tf.centerYAnchor],
        [bad_pass.widthAnchor constraintEqualToConstant:16.],
        [bad_pass.heightAnchor constraintEqualToConstant:16.],

        [key_lbl.leadingAnchor constraintEqualToAnchor:title_lbl.leadingAnchor],
        [key_lbl.widthAnchor constraintEqualToAnchor:title_lbl.widthAnchor],
        [key_lbl.firstBaselineAnchor constraintEqualToAnchor:key_tf.firstBaselineAnchor],
        [key_tf.topAnchor constraintEqualToAnchor:pass_tf.bottomAnchor constant:10.],
        [key_tf.leadingAnchor constraintEqualToAnchor:title_tf.leadingAnchor],
        [key_tf.trailingAnchor constraintEqualToAnchor:key_btn.leadingAnchor constant:-6.],

        [key_btn.trailingAnchor constraintEqualToAnchor:title_tf.trailingAnchor],
        [key_btn.centerYAnchor constraintEqualToAnchor:key_tf.centerYAnchor],
        [key_btn.widthAnchor constraintEqualToConstant:26.],
        [key_btn.heightAnchor constraintEqualToAnchor:key_tf.heightAnchor],

        [bad_key.leadingAnchor constraintEqualToAnchor:key_btn.trailingAnchor constant:4.],
        [bad_key.centerYAnchor constraintEqualToAnchor:key_tf.centerYAnchor],
        [bad_key.widthAnchor constraintEqualToConstant:16.],
        [bad_key.heightAnchor constraintEqualToConstant:16.],

        [port_lbl.leadingAnchor constraintEqualToAnchor:title_lbl.leadingAnchor],
        [port_lbl.widthAnchor constraintEqualToAnchor:title_lbl.widthAnchor],
        [port_lbl.firstBaselineAnchor constraintEqualToAnchor:port_tf.firstBaselineAnchor],
        [port_tf.topAnchor constraintEqualToAnchor:key_tf.bottomAnchor constant:10.],
        [port_tf.leadingAnchor constraintEqualToAnchor:title_tf.leadingAnchor],
        [port_tf.widthAnchor constraintEqualToConstant:90.],

        [builtin_cb.topAnchor constraintEqualToAnchor:port_tf.bottomAnchor constant:12.],
        [builtin_cb.leadingAnchor constraintEqualToAnchor:title_tf.leadingAnchor],
        [builtin_cb.trailingAnchor constraintLessThanOrEqualToAnchor:content.trailingAnchor constant:-20.],

        [connect_btn.topAnchor constraintEqualToAnchor:builtin_cb.bottomAnchor constant:18.],
        [connect_btn.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-20.],
        [connect_btn.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-20.],
        [connect_btn.widthAnchor constraintGreaterThanOrEqualToConstant:88.],

        [cancel_btn.trailingAnchor constraintEqualToAnchor:connect_btn.leadingAnchor constant:-12.],
        [cancel_btn.centerYAnchor constraintEqualToAnchor:connect_btn.centerYAnchor],
        [cancel_btn.widthAnchor constraintGreaterThanOrEqualToConstant:88.],
    ]];

    panel.initialFirstResponder = server_tf;
    self.window = panel;
}

- (void)syncFieldsToProperties
{
    self.title = self.titleField.stringValue ?: @"";
    self.server = self.serverField.stringValue ?: @"";
    self.username = self.usernameField.stringValue ?: @"";
    self.passwordEntered = self.passwordField.stringValue ?: @"";
    self.keypath = self.keypathField.stringValue ?: @"";
    self.port = self.portField.stringValue ?: @"";
}

- (IBAction)onUseBuiltinSSHChanged:(id) [[maybe_unused]] _sender
{
    self.useBuiltinSSH = (self.builtinSSHCheckbox.state == NSControlStateValueOn);
}

- (void)windowDidLoad
{
    [super windowDidLoad];

    if( self.setupMode )
        self.connectButton.title = self.connectButton.alternateTitle;

    self.builtinSSHCheckbox.title = NSLocalizedString(
        @"Use built-in SSH (legacy)", "SFTP connection sheet, checkbox to use libssh2 instead of OpenSSH");
    self.builtinSSHCheckbox.toolTip =
        NSLocalizedString(@"By default the connection uses the system's OpenSSH client with your ~/.ssh/config, "
                          @"SSH agent and known_hosts. The built-in client ignores them and will be removed in a "
                          @"future version.",
                          "SFTP connection sheet, tooltip for the built-in SSH checkbox");
    self.serverField.toolTip = NSLocalizedString(@"A host name, an IP address or a Host alias from ~/.ssh/config.",
                                                 "SFTP connection sheet, tooltip for the server field");

    if( m_Original ) {
        auto &c = m_Original->Get<nc::panel::NetworkConnectionsManager::SFTP>();
        self.title = [NSString stringWithUTF8StdString:c.title];
        self.server = [NSString stringWithUTF8StdString:c.host];
        self.username = [NSString stringWithUTF8StdString:c.user];
        self.keypath = [NSString stringWithUTF8StdString:c.keypath];
        self.port = c.port > 0 ? [NSString stringWithFormat:@"%li", c.port] : @"";
        self.useBuiltinSSH = c.builtin_ssh;
    }

    if( nc::base::AmISandboxed() ) {
        // this process can't run /usr/bin/ssh with ~/.ssh, so SFTP always uses the built-in client
        self.useBuiltinSSH = true;
        self.builtinSSHCheckbox.enabled = false;
        self.builtinSSHCheckbox.toolTip =
            NSLocalizedString(@"This version of the application can only use the built-in SSH client.",
                              "SFTP connection sheet, tooltip for the built-in SSH checkbox in a sandboxed build");
    }

    self.titleField.stringValue = self.title ?: @"";
    self.serverField.stringValue = self.server ?: @"";
    self.usernameField.stringValue = self.username ?: @"";
    self.passwordField.stringValue = self.passwordEntered ?: @"";
    self.keypathField.stringValue = self.keypath ?: @"";
    self.portField.stringValue = self.port ?: @"";
    self.builtinSSHCheckbox.state = m_UseBuiltinSSH ? NSControlStateValueOn : NSControlStateValueOff;

    [self updatePlaceholders];
    [self validate];
}

- (bool)useBuiltinSSH
{
    return m_UseBuiltinSSH;
}

- (void)setUseBuiltinSSH:(bool)_use_builtin_ssh
{
    m_UseBuiltinSSH = _use_builtin_ssh;
    self.builtinSSHCheckbox.state = m_UseBuiltinSSH ? NSControlStateValueOn : NSControlStateValueOff;
    [self updatePlaceholders];
    [self validate];
}

- (void)updatePlaceholders
{
    if( self.useBuiltinSSH ) {
        self.serverField.placeholderString =
            NSLocalizedString(@"example.com", "SFTP connection sheet, server placeholder for the built-in SSH");
        self.usernameField.placeholderString =
            NSLocalizedString(@"required", "SFTP connection sheet, placeholder of a required field");
        self.keypathField.placeholderString =
            NSLocalizedString(@"none, use the password", "SFTP connection sheet, key placeholder for the built-in SSH");
        self.portField.placeholderString = @"22";
    }
    else {
        self.serverField.placeholderString =
            NSLocalizedString(@"host or ssh config alias", "SFTP connection sheet, server placeholder for OpenSSH");
        self.usernameField.placeholderString =
            NSLocalizedString(@"from ssh config", "SFTP connection sheet, placeholder of a field ssh can fill in");
        self.keypathField.placeholderString =
            NSLocalizedString(@"from ssh config or agent", "SFTP connection sheet, key placeholder for OpenSSH");
        self.portField.placeholderString =
            NSLocalizedString(@"auto", "SFTP connection sheet, port placeholder for OpenSSH");
    }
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
    m_Connection.user = self.username.UTF8String ? self.username.UTF8String : "";
    m_Connection.keypath = self.keypath.UTF8String ? self.keypath.UTF8String : "";
    m_Connection.builtin_ssh = self.useBuiltinSSH;
    // An empty port lets the ssh config decide; the built-in SSH treats it as 22.
    m_Connection.port = self.port.intValue > 0 ? self.port.intValue : 0;

    [self endSheet:NSModalResponseOK];
}

- (IBAction)OnClose:(id) [[maybe_unused]] _sender
{
    [self endSheet:NSModalResponseCancel];
}

- (IBAction)OnChooseKey:(id) [[maybe_unused]] _sender
{
    auto initial_dir = access(g_SSHdir.c_str(), X_OK) == 0 ? g_SSHdir : nc::base::CommonPaths::Home();
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.allowsMultipleSelection = false;
    panel.canChooseFiles = true;
    panel.canChooseDirectories = false;
    panel.directoryURL = [[NSURL alloc] initFileURLWithPath:[NSString stringWithUTF8StdString:initial_dir]
                                                isDirectory:true];
    [panel beginSheetModalForWindow:self.window
                  completionHandler:^(NSInteger result) {
                    if( result == NSModalResponseOK ) {
                        self.keypath = panel.URL.path;
                        self.keypathField.stringValue = self.keypath ?: @"";
                        [self validate];
                    }
                  }];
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
    if( !self.server || self.server.length == 0 )
        return false;
    // something ssh would read as an option or that can't be a host name or an alias
    if( [self.server hasPrefix:@"-"] )
        return false;
    return [self.server rangeOfCharacterFromSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].location == NSNotFound;
}

- (bool)validateUsername
{
    if( self.useBuiltinSSH )
        return self.username && self.username.length > 0;
    if( !self.username )
        return true;
    // as for the server: ssh would read it as an option, and a user name has no white space
    return ![self.username hasPrefix:@"-"] &&
           [self.username rangeOfCharacterFromSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].location ==
               NSNotFound;
}

- (bool)validatePort
{
    return !self.port || (self.port.length == 0) || (self.port.intValue > 0 && self.port.intValue < 65'536);
}

- (bool)validateKeypath
{
    const auto entered_keypath = self.keypath && self.keypath.length != 0;
    if( !entered_keypath ) {
        self.invalidPassword = false;
        self.invalidKeypath = false;
        return true;
    }

    if( !ValidateFileExistence(self.keypath.fileSystemRepresentationSafe) ) {
        self.invalidKeypath = true;
        self.invalidPassword = false;
        return false;
    }

    self.invalidKeypath = false;

    if( !self.useBuiltinSSH ) {
        // ssh gets a passphrase from the agent, the keychain or by asking, so it's not checked here
        self.invalidPassword = false;
        return true;
    }

    nc::vfs::sftp::KeyValidator validator{self.keypath.fileSystemRepresentation,
                                          self.passwordEntered.UTF8String ? self.passwordEntered.UTF8String : ""};
    if( validator.Validate() ) {
        self.invalidPassword = false;
        return true;
    }
    else {
        self.invalidPassword = true;
        return false;
    }
}

- (bool)validatePassword
{
    if( !self.useBuiltinSSH )
        return true; // ssh asks when it needs a password
    const auto entered_keypath = self.keypath && self.keypath.length != 0;
    const auto entered_password = self.passwordEntered && self.passwordEntered.length != 0;
    return entered_keypath || entered_password;
}

- (void)validate
{
    const auto valid_server = [self validateServer];
    const auto valid_username = [self validateUsername];
    const auto valid_port = [self validatePort];
    const auto valid_password = [self validatePassword];
    const auto valid_keypath = [self validateKeypath];
    self.isValid = valid_server && valid_username && valid_port && valid_password && valid_keypath;
    self.connectButton.enabled = self.isValid;
    self.invalidPasswordIcon.hidden = !self.invalidPassword;
    self.invalidKeypathIcon.hidden = !self.invalidKeypath;
}

- (void)controlTextDidChange:(NSNotification *) [[maybe_unused]] _obj
{
    [self syncFieldsToProperties];
    [self validate];
}

@end
