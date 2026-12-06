// Copyright (C) 2014-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include <Base/CommonPaths.h>
#include <Base/debug.h>
#include <VFS/NetSFTP.h>
#include "SFTPConnectionSheetController.h"
#include <Utility/StringExtras.h>

[[clang::no_destroy]] static const auto g_SSHdir = nc::base::CommonPaths::Home() + ".ssh/";

@interface SFTPConnectionSheetController ()
@property(nonatomic) NSString *title;
@property(nonatomic) NSString *server;
@property(nonatomic) NSString *username;
@property(nonatomic) NSString *passwordEntered;
@property(nonatomic) NSString *port;
@property(nonatomic) NSString *keypath;
@property(nonatomic) IBOutlet NSButton *connectButton;
@property(nonatomic) IBOutlet NSButton *builtinSSHCheckbox;
@property(nonatomic) IBOutlet NSTextField *serverField;
@property(nonatomic) IBOutlet NSTextField *usernameField;
@property(nonatomic) IBOutlet NSTextField *keypathField;
@property(nonatomic) IBOutlet NSTextField *portField;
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
@synthesize serverField;
@synthesize usernameField;
@synthesize keypathField;
@synthesize portField;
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

    [self updatePlaceholders];
    [self validate];
}

- (bool)useBuiltinSSH
{
    return m_UseBuiltinSSH;
}

// Set by the checkbox via its binding and from code: the placeholders and the validation always follow.
- (void)setUseBuiltinSSH:(bool)_use_builtin_ssh
{
    m_UseBuiltinSSH = _use_builtin_ssh;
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
}

- (void)controlTextDidChange:(NSNotification *) [[maybe_unused]] _obj
{
    [self validate];
}

@end
