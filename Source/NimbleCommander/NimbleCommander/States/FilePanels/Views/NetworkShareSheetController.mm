// Copyright (C) 2014-2024 Michael Kazakov. Subject to GNU General Public License version 3.
#include "NetworkShareSheetController.h"
#include <Utility/StringExtras.h>

@interface NetworkShareSheetController () <NSTextFieldDelegate>

@property(nonatomic) NSString *title;
@property(nonatomic) NSString *server;
@property(nonatomic) NSString *share;
@property(nonatomic) NSString *username;
@property(nonatomic) NSString *passwordEntered;
@property(nonatomic) NSString *mountpath;
@property(nonatomic) NSPopUpButton *protocol;
@property(nonatomic) NSTextField *titleField;
@property(nonatomic) NSTextField *serverField;
@property(nonatomic) NSTextField *shareField;
@property(nonatomic) NSTextField *usernameField;
@property(nonatomic) NSSecureTextField *passwordField;
@property(nonatomic) NSTextField *mountpathField;
@property(nonatomic) NSButton *connectButton;

@property(nonatomic) bool valid;
@property(nonatomic) bool nfsSelected;
@end

@implementation NetworkShareSheetController {
    std::optional<nc::panel::NetworkConnectionsManager::Connection> m_Original;
    nc::panel::NetworkConnectionsManager::LANShare m_Connection;
}
@synthesize setupMode;
@synthesize title;
@synthesize server;
@synthesize share;
@synthesize username;
@synthesize passwordEntered;
@synthesize mountpath;
@synthesize protocol;
@synthesize titleField;
@synthesize serverField;
@synthesize shareField;
@synthesize usernameField;
@synthesize passwordField;
@synthesize mountpathField;
@synthesize connectButton;
@synthesize valid;
@synthesize nfsSelected;

- (instancetype)init
{
    self = [super init];
    if( self ) {
        self.valid = true;
        self.nfsSelected = false;
    }
    return self;
}

- (instancetype)initWithConnection:(nc::panel::NetworkConnectionsManager::Connection)_connection
{
    self = [self init];
    if( self ) {
        m_Original = _connection;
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

    NSTextField *const header = [NSTextField labelWithString:NSLocalizedString(@"Connect to network share:", "")];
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

    NSTextField *const proto_lbl = make_label(NSLocalizedString(@"Protocol:", ""));
    NSPopUpButton *const proto_pop = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:false];
    proto_pop.translatesAutoresizingMaskIntoConstraints = false;
    proto_pop.target = self;
    proto_pop.action = @selector(onProtocolChanged:);
    for( const auto &[name, tag] :
         std::array<std::pair<NSString *, NSInteger>, 3>{{{@"SMB", 0}, {@"AFP", 1}, {@"NFS", 2}}} ) {
        NSMenuItem *const it = [[NSMenuItem alloc] initWithTitle:name action:nil keyEquivalent:@""];
        it.tag = tag;
        [proto_pop.menu addItem:it];
    }
    [proto_pop selectItemWithTag:0];
    [content addSubview:proto_pop];
    self.protocol = proto_pop;

    NSTextField *const title_lbl = make_label(NSLocalizedString(@"Title:", ""));
    NSTextField *const title_tf = make_field(NSLocalizedString(@"arbitrary title", ""), false);
    self.titleField = title_tf;

    NSTextField *const server_lbl = make_label(NSLocalizedString(@"Server:", ""));
    NSTextField *const server_tf = make_field(@"local-server", false);
    self.serverField = server_tf;

    NSTextField *const share_lbl = make_label(NSLocalizedString(@"Share:", ""));
    NSTextField *const share_tf = make_field(@"shared_folder", false);
    self.shareField = share_tf;

    NSTextField *const user_lbl = make_label(NSLocalizedString(@"Username:", ""));
    NSTextField *const user_tf = make_field(NSLocalizedString(@"guest", ""), false);
    self.usernameField = user_tf;

    NSTextField *const pass_lbl = make_label(NSLocalizedString(@"Password:", ""));
    NSSecureTextField *const pass_tf =
        static_cast<NSSecureTextField *>(make_field(NSLocalizedString(@"passwd", ""), true));
    self.passwordField = pass_tf;

    NSTextField *const mount_lbl = make_label(NSLocalizedString(@"Mount path:", ""));
    NSTextField *const mount_tf = make_field(NSLocalizedString(@"automatic", ""), false);
    self.mountpathField = mount_tf;

    NSButton *const choose_btn = [NSButton buttonWithTitle:NSLocalizedString(@"...", "")
                                                    target:self
                                                    action:@selector(onChooseMountPath:)];
    choose_btn.translatesAutoresizingMaskIntoConstraints = false;
    choose_btn.bezelStyle = NSBezelStyleSmallSquare;
    [content addSubview:choose_btn];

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
                                                    action:@selector(onClose:)];
    cancel_btn.translatesAutoresizingMaskIntoConstraints = false;
    cancel_btn.bezelStyle = NSBezelStyleRounded;
    cancel_btn.keyEquivalent = @"\x1b";
    [content addSubview:cancel_btn];

    NSArray<NSTextField *> *const labels =
        @[proto_lbl, title_lbl, server_lbl, share_lbl, user_lbl, pass_lbl, mount_lbl];
    NSArray<NSView *> *const controls = @[proto_pop, title_tf, server_tf, share_tf, user_tf, pass_tf, mount_tf];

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
            [lbl.widthAnchor constraintEqualToConstant:105.],
            [lbl.firstBaselineAnchor constraintEqualToAnchor:ctl.firstBaselineAnchor],
        ]];
        if( ctl == proto_pop ) {
            [c addObject:[ctl.widthAnchor constraintEqualToConstant:100.]];
        }
        else if( ctl == mount_tf ) {
            [c addObjectsFromArray:@[
                [ctl.trailingAnchor constraintEqualToAnchor:choose_btn.leadingAnchor constant:-6.],
                [choose_btn.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-20.],
                [choose_btn.centerYAnchor constraintEqualToAnchor:mount_tf.centerYAnchor],
                [choose_btn.widthAnchor constraintEqualToConstant:28.],
                [choose_btn.heightAnchor constraintEqualToAnchor:mount_tf.heightAnchor],
            ]];
        }
        else {
            [c addObject:[ctl.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-20.]];
        }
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

- (void)syncFieldsToProperties
{
    self.title = self.titleField.stringValue ?: @"";
    self.server = self.serverField.stringValue ?: @"";
    self.share = self.shareField.stringValue ?: @"";
    self.username = self.usernameField.stringValue ?: @"";
    self.passwordEntered = self.passwordField.stringValue ?: @"";
    self.mountpath = self.mountpathField.stringValue ?: @"";
}

- (void)windowDidLoad
{
    [super windowDidLoad];

    if( self.setupMode )
        self.connectButton.title = self.connectButton.alternateTitle;

    if( m_Original ) {
        auto &c = m_Original->Get<nc::panel::NetworkConnectionsManager::LANShare>();
        self.title = [NSString stringWithUTF8StdString:c.title];
        self.server = [NSString stringWithUTF8StdString:c.host];
        self.username = [NSString stringWithUTF8StdString:c.user];
        self.share = [NSString stringWithUTF8StdString:c.share];
        self.mountpath = [NSString stringWithUTF8StdString:c.mountpoint];
        [self.protocol selectItemWithTag:static_cast<int>(c.proto)];
    }

    self.titleField.stringValue = self.title ?: @"";
    self.serverField.stringValue = self.server ?: @"";
    self.shareField.stringValue = self.share ?: @"";
    self.usernameField.stringValue = self.username ?: @"";
    self.passwordField.stringValue = self.passwordEntered ?: @"";
    self.mountpathField.stringValue = self.mountpath ?: @"";

    [self validate];
}

- (IBAction)onClose:(id) [[maybe_unused]] _sender
{
    [self endSheet:NSModalResponseCancel];
}

- (IBAction)onConnect:(id) [[maybe_unused]] _sender
{
    [self syncFieldsToProperties];
    if( m_Original )
        m_Connection.uuid = m_Original->Uuid();
    else
        m_Connection.uuid = nc::panel::NetworkConnectionsManager::MakeUUID();

    auto extract_string = [](NSString *s) { return s.UTF8String ? s.UTF8String : ""; };

    m_Connection.title = extract_string(self.title);
    m_Connection.share = extract_string(self.share);
    m_Connection.host = extract_string(self.server);
    m_Connection.user = extract_string(self.username);
    m_Connection.mountpoint = extract_string(self.mountpath);
    m_Connection.proto = nc::panel::NetworkConnectionsManager::LANShare::Protocol(self.protocol.selectedTag);

    [self endSheet:NSModalResponseOK];
}

- (nc::panel::NetworkConnectionsManager::Connection)connection
{
    return nc::panel::NetworkConnectionsManager::Connection(m_Connection);
}

- (void)setConnection:(nc::panel::NetworkConnectionsManager::Connection)connection
{
    m_Original = connection;
}

- (NSString *)providedPassword
{
    return self.passwordEntered ? self.passwordEntered : @"";
}

- (std::string)password
{
    return self.passwordEntered ? self.passwordEntered.UTF8String : "";
}

- (void)setPassword:(std::string)password
{
    self.passwordEntered = [NSString stringWithUTF8StdString:password];
}

- (IBAction)onChooseMountPath:(id) [[maybe_unused]] _sender
{
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.resolvesAliases = false;
    panel.canChooseDirectories = true;
    panel.canChooseFiles = false;
    panel.allowsMultipleSelection = false;
    panel.showsHiddenFiles = true;
    panel.treatsFilePackagesAsDirectories = true;

    if( [panel runModal] == NSModalResponseOK ) {
        if( panel.URL ) {
            self.mountpath = panel.URL.path;
            self.mountpathField.stringValue = self.mountpath ?: @"";
            [self validate];
        }
    }
}

- (IBAction)onServerChanged:(id) [[maybe_unused]] _sender
{
    [self syncFieldsToProperties];
    [self validate];
}

- (IBAction)onShareChanged:(id) [[maybe_unused]] _sender
{
    [self syncFieldsToProperties];
    [self validate];
}

- (IBAction)onMountPathChanged:(id) [[maybe_unused]] _sender
{
    [self syncFieldsToProperties];
    [self validate];
}

- (void)controlTextDidChange:(NSNotification *) [[maybe_unused]] _notification
{
    [self syncFieldsToProperties];
    [self validate];
}

- (IBAction)onProtocolChanged:(id) [[maybe_unused]] _sender
{
    [self validate];
}

- (void)validate
{
    self.valid = [self isValid];
    self.nfsSelected =
        self.protocol.selectedTag == static_cast<int>(nc::panel::NetworkConnectionsManager::LANShare::Protocol::NFS);
    self.connectButton.enabled = self.valid;
    self.usernameField.enabled = !self.nfsSelected;
    self.passwordField.enabled = !self.nfsSelected;
}

- (bool)isValid
{
    if( self.server == nil || self.server.length == 0 || [self.server containsString:@"/"] )
        return false;

    // The server can optionally have a port specified as "host:port"
    const NSRange colon = [self.server rangeOfString:@":"];
    if( colon.location != NSNotFound ) {
        NSString *const host = [self.server substringToIndex:colon.location];
        NSString *const port = [self.server substringFromIndex:colon.location + 1];
        if( host.length == 0 || port.length == 0 || port.length > 5 )
            return false;
        if( [port rangeOfCharacterFromSet:NSCharacterSet.decimalDigitCharacterSet.invertedSet].location != NSNotFound )
            return false;
        if( port.intValue < 1 || port.intValue > 65535 )
            return false;
    }

    if( self.share == nil || self.share.length == 0 )
        return false;

    if( self.mountpath != nil && self.mountpath.length != 0 )
        if( [self.mountpath characterAtIndex:0] != '/' )
            return false;

    return true;
}

@end
