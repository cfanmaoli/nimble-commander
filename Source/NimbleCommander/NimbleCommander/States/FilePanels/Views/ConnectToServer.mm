// Copyright (C) 2017-2025 Michael Kazakov. Subject to GNU General Public License version 3.
#include "ConnectToServer.h"
#include <CUI/OverlayScrollView.h>
#include "FTPConnectionSheetController.h"
#include "SFTPConnectionSheetController.h"
#include "NetworkShareSheetController.h"
#include "WebDAVConnectionSheetController.h"
#include <Utility/SheetWithHotkeys.h>
#include <Utility/ObjCpp.h>
#include <Utility/StringExtras.h>
#include <Base/debug.h>
#include <NimbleCommander/Core/Alert.h>
#include <Base/KeyCodes.h>
using namespace nc::base::keycodes;

#include <algorithm>

namespace {
class SheetsDispatcher : public nc::panel::NetworkConnectionsManager::ConnectionVisitor
{
public:
    SheetsDispatcher(nc::panel::NetworkConnectionsManager::Connection _connection) : m_Connection(_connection) {}

    SheetController<ConnectionSheetProtocol> *CreateSheet()
    {
        m_Connection.Accept(*this);
        if( m_Sheet )
            m_Sheet.connection = m_Connection;
        return m_Sheet;
    }

private:
    void Visit(const nc::panel::NetworkConnectionsManager::FTP & /*_ftp*/) override
    {
        m_Sheet = [[FTPConnectionSheetController alloc] init];
    }

    void Visit(const nc::panel::NetworkConnectionsManager::SFTP & /*_sftp*/) override
    {
        m_Sheet = [[SFTPConnectionSheetController alloc] init];
    }

    void Visit(const nc::panel::NetworkConnectionsManager::LANShare & /*_share*/) override
    {
        m_Sheet = [[NetworkShareSheetController alloc] init];
    }

    void Visit(const nc::panel::NetworkConnectionsManager::WebDAV & /*_webdav*/) override
    {
        m_Sheet = [[WebDAVConnectionSheetController alloc] init];
    }

    nc::panel::NetworkConnectionsManager::Connection m_Connection;
    SheetController<ConnectionSheetProtocol> *m_Sheet;
};

} // namespace

static void PeformClickIfEnabled(NSSegmentedControl *_control, int _segment)
{
    if( [_control isEnabledForSegment:_segment] ) {
        _control.selectedSegment = _segment;
        [_control performClick:nil];
    }
}

@interface ConnectToServer ()
@property(nonatomic) IBOutlet NSTableView *connectionsTable;
@property(nonatomic) IBOutlet NSSegmentedControl *controlButtons;
@property(nonatomic) IBOutlet NSMenu *addNewConnectionMenu;
@property(nonatomic) IBOutlet NSButton *connectButton;

@property(nonatomic, readonly) bool LANSharesEnabled;

@end

@implementation ConnectToServer {
    nc::panel::NetworkConnectionsManager *m_Manager;
    std::vector<nc::panel::NetworkConnectionsManager::Connection> m_Connections;
    std::optional<nc::panel::NetworkConnectionsManager::Connection> m_OutputConnection;
    bool m_Shown;
}

@synthesize connection = m_OutputConnection;
@synthesize connectionsTable;
@synthesize controlButtons;
@synthesize addNewConnectionMenu;
@synthesize connectButton;

- (instancetype)initWithNetworkConnectionsManager:(nc::panel::NetworkConnectionsManager &)_manager
{
    self = [super init];
    if( self ) {
        m_Shown = false;
        m_Manager = &_manager;
    }
    return self;
}

- (void)loadWindow
{
    NCSheetWithHotkeys *const win =
        [[NCSheetWithHotkeys alloc] initWithContentRect:NSMakeRect(0., 0., 611., 483.)
                                              styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                                                        NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable
                                                backing:NSBackingStoreBuffered
                                                  defer:true];
    win.releasedWhenClosed = false;
    win.autorecalculatesKeyViewLoop = true;
    win.allowsToolTipsWhenApplicationIsInactive = false;
    win.minSize = NSMakeSize(611., 483.);

    NSView *const content = win.contentView;

    NSTableView *const tbl = [[NSTableView alloc] initWithFrame:NSZeroRect];
    tbl.usesAlternatingRowBackgroundColors = true;
    tbl.allowsMultipleSelection = false;
    tbl.allowsColumnReordering = false;
    tbl.columnAutoresizingStyle = NSTableViewLastColumnOnlyAutoresizingStyle;
    tbl.rowHeight = 20.;
    tbl.dataSource = self;
    tbl.delegate = self;
    tbl.target = self;
    tbl.doubleAction = @selector(onEdit:);

    NSTableColumn *const title_col = [[NSTableColumn alloc] initWithIdentifier:@"Title"];
    title_col.title = NSLocalizedString(@"Title", "");
    title_col.width = 116.;
    title_col.minWidth = 80.;
    title_col.maxWidth = 300.;
    title_col.resizingMask = NSTableColumnUserResizingMask | NSTableColumnAutoresizingMask;
    [tbl addTableColumn:title_col];

    NSTableColumn *const path_col = [[NSTableColumn alloc] initWithIdentifier:@"Connection Path"];
    path_col.title = NSLocalizedString(@"Connection Path", "");
    path_col.width = 409.;
    path_col.minWidth = 180.;
    path_col.maxWidth = 10000.;
    path_col.resizingMask = NSTableColumnUserResizingMask | NSTableColumnAutoresizingMask;
    [tbl addTableColumn:path_col];

    NCOverlayScrollView *const scroll = [[NCOverlayScrollView alloc] initWithFrame:NSZeroRect];
    scroll.translatesAutoresizingMaskIntoConstraints = false;
    scroll.hasVerticalScroller = true;
    scroll.hasHorizontalScroller = false;
    scroll.autohidesScrollers = true;
    scroll.borderType = NSBezelBorder;
    scroll.documentView = tbl;
    [content addSubview:scroll];
    self.connectionsTable = tbl;

    NSSegmentedControl *const seg = [NSSegmentedControl segmentedControlWithImages:@[
        [NSImage imageNamed:NSImageNameAddTemplate],
        [NSImage imageNamed:NSImageNameRemoveTemplate],
        [NSImage imageNamed:NSImageNameActionTemplate],
    ]
                                                                      trackingMode:NSSegmentSwitchTrackingMomentary
                                                                            target:self
                                                                            action:@selector(onControlButtonClicked:)];
    seg.translatesAutoresizingMaskIntoConstraints = false;
    seg.segmentStyle = NSSegmentStyleSmallSquare;
    [seg setWidth:23. forSegment:0];
    [seg setWidth:23. forSegment:1];
    [seg setWidth:23. forSegment:2];
    [seg setEnabled:false forSegment:1];
    [seg setEnabled:false forSegment:2];
    [seg setToolTip:@"^A" forSegment:0];
    [seg setToolTip:@"^X, \u232B" forSegment:1];
    [seg setToolTip:@"^E" forSegment:2];
    [content addSubview:seg];
    self.controlButtons = seg;

    NSMenu *const add_menu = [[NSMenu alloc] initWithTitle:@""];
    add_menu.autoenablesItems = false;
    auto add_conn_item = [&](NSString *_title, SEL _sel, bool _enabled) {
        NSMenuItem *const it = [[NSMenuItem alloc] initWithTitle:_title action:_sel keyEquivalent:@""];
        it.target = self;
        it.enabled = _enabled;
        [add_menu addItem:it];
    };
    add_conn_item(NSLocalizedString(@"FTP Server", ""), @selector(onAddFTPServer:), true);
    add_conn_item(NSLocalizedString(@"SFTP Server", ""), @selector(onAddSFTPServer:), true);
    add_conn_item(NSLocalizedString(@"WebDAV Server", ""), @selector(onAddWebDAVServer:), true);
    [add_menu addItem:NSMenuItem.separatorItem];
    add_conn_item(NSLocalizedString(@"Network Share", ""), @selector(onAddNetworkShare:), self.LANSharesEnabled);
    self.addNewConnectionMenu = add_menu;

    NSButton *const connect_btn = [NSButton buttonWithTitle:NSLocalizedString(@"Connect", "")
                                                     target:self
                                                     action:@selector(onConnect:)];
    connect_btn.translatesAutoresizingMaskIntoConstraints = false;
    connect_btn.bezelStyle = NSBezelStyleRounded;
    connect_btn.keyEquivalent = @"\r";
    connect_btn.enabled = false;
    [content addSubview:connect_btn];
    self.connectButton = connect_btn;

    NSButton *const close_btn = [NSButton buttonWithTitle:NSLocalizedString(@"Close", "")
                                                   target:self
                                                   action:@selector(onClose:)];
    close_btn.translatesAutoresizingMaskIntoConstraints = false;
    close_btn.bezelStyle = NSBezelStyleRounded;
    close_btn.keyEquivalent = @"\x1b";
    [content addSubview:close_btn];

    [NSLayoutConstraint activateConstraints:@[
        [scroll.topAnchor constraintEqualToAnchor:content.topAnchor constant:20.],
        [scroll.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:20.],
        [scroll.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-20.],

        [seg.topAnchor constraintEqualToAnchor:scroll.bottomAnchor constant:12.],
        [seg.leadingAnchor constraintEqualToAnchor:scroll.leadingAnchor],
        [seg.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-20.],

        [connect_btn.trailingAnchor constraintEqualToAnchor:scroll.trailingAnchor],
        [connect_btn.centerYAnchor constraintEqualToAnchor:seg.centerYAnchor],
        [connect_btn.widthAnchor constraintGreaterThanOrEqualToConstant:88.],

        [close_btn.trailingAnchor constraintEqualToAnchor:connect_btn.leadingAnchor constant:-12.],
        [close_btn.centerYAnchor constraintEqualToAnchor:seg.centerYAnchor],
        [close_btn.widthAnchor constraintGreaterThanOrEqualToConstant:88.],
    ]];

    self.window = win;
}

- (void)windowDidLoad
{
    [super windowDidLoad];

    auto sheet = nc::objc_cast<NCSheetWithHotkeys>(self.window);
    __weak ConnectToServer *weak_self = self;
    sheet.onCtrlA = ^{
      if( ConnectToServer *const s = weak_self )
          PeformClickIfEnabled(s.controlButtons, 0);
    };
    sheet.onCtrlI = [sheet makeFocusHotkey:self.connectionsTable];
    sheet.onCtrlX = ^{
      if( ConnectToServer *const s = weak_self )
          PeformClickIfEnabled(s.controlButtons, 1);
    };
    sheet.onCtrlE = ^{
      if( ConnectToServer *const s = weak_self )
          PeformClickIfEnabled(s.controlButtons, 2);
    };
    [self.controlButtons setMenu:self.addNewConnectionMenu forSegment:0];

    m_Connections = m_Manager->AllConnectionsByMRU();

    [self reloadConnections];
    if( !m_Connections.empty() )
        [self focusConnection:m_Connections.front()];
}

- (void)reloadConnections
{
    m_Connections = m_Manager->AllConnectionsByMRU();

    int current = static_cast<int>(self.connectionsTable.selectedRow);
    [self.connectionsTable reloadData];
    if( current >= 0 ) {
        const auto rows = self.connectionsTable.numberOfRows;
        if( rows > current )
            [self.connectionsTable selectRowIndexes:[NSIndexSet indexSetWithIndex:current] byExtendingSelection:false];
        else if( rows > 0 )
            [self.connectionsTable selectRowIndexes:[NSIndexSet indexSetWithIndex:rows - 1] byExtendingSelection:false];
    }

    [self validateButtons];
}

- (NSInteger)numberOfRowsInTableView:(NSTableView *) [[maybe_unused]] _tableView
{
    return m_Connections.size();
}

- (NSView *)makeTitleTableViewForConnection:(const nc::panel::NetworkConnectionsManager::Connection &)_c
{
    NSTextField *tf = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 0, 0, 0)];
    if( auto l = [NSString stringWithUTF8StdString:_c.Title()] )
        tf.stringValue = l;
    tf.bordered = false;
    tf.editable = false;
    tf.drawsBackground = false;
    tf.usesSingleLineMode = true;
    tf.lineBreakMode = NSLineBreakByTruncatingTail;
    return tf;
}

- (NSView *)makePathTableViewForConnection:(const nc::panel::NetworkConnectionsManager::Connection &)_c
{
    NSTextField *tf = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 0, 0, 0)];
    if( auto l = [NSString stringWithUTF8StdString:nc::panel::NetworkConnectionsManager::MakeConnectionPath(_c)] )
        tf.stringValue = l;
    tf.bordered = false;
    tf.editable = false;
    tf.drawsBackground = false;
    tf.usesSingleLineMode = true;
    tf.lineBreakMode = NSLineBreakByTruncatingTail;
    return tf;
    return tf;
}

- (nullable NSView *)tableView:(NSTableView *) [[maybe_unused]] _tableView
            viewForTableColumn:(nullable NSTableColumn *)tableColumn
                           row:(NSInteger)row
{
    if( row >= static_cast<int>(m_Connections.size()) )
        return nil;

    const auto c = m_Connections[row];
    const auto identifier = tableColumn.identifier;

    if( [identifier isEqualToString:@"Title"] )
        return [self makeTitleTableViewForConnection:c];
    if( [identifier isEqualToString:@"Connection Path"] )
        return [self makePathTableViewForConnection:c];

    return nil;
}

- (IBAction)onClose:(id) [[maybe_unused]] _sender
{
    [self endSheet:NSModalResponseCancel];
}

- (IBAction)onConnect:(id) [[maybe_unused]] _sender
{
    const auto row = self.connectionsTable.selectedRow;
    if( row >= 0 )
        m_OutputConnection = m_Connections.at(row);

    [self endSheet:NSModalResponseOK];
}

- (void)tableViewSelectionDidChange:(NSNotification *) [[maybe_unused]] _notification
{
    [self validateButtons];
}

- (void)validateButtons
{
    const auto row = self.connectionsTable.selectedRow;
    const auto has_selection = row >= 0;
    [self.controlButtons setEnabled:has_selection forSegment:1];
    [self.controlButtons setEnabled:has_selection forSegment:2];
    self.connectButton.enabled = has_selection;
}

- (IBAction)onEdit:(id) [[maybe_unused]] _sender
{
    const auto row = self.connectionsTable.selectedRow;
    if( row < 0 )
        return;
    auto connection = m_Connections.at(row);

    SheetsDispatcher dispatcher{connection};
    auto sheet = dispatcher.CreateSheet();
    if( !sheet )
        return;

    sheet.setupMode = true;

    std::string password;
    if( m_Manager->GetPassword(connection, password) )
        sheet.password = password;

    [sheet beginSheetForWindow:self.window
             completionHandler:^(NSModalResponse returnCode) {
               if( returnCode == NSModalResponseOK ) {
                   const auto new_connection = sheet.connection;
                   const auto new_password = sheet.password;
                   if( new_connection != connection ) {
                       self->m_Manager->InsertConnection(new_connection);
                       [self reloadConnections];
                   }
                   if( nc::panel::NetworkConnectionsManager::ShouldUpdateEditedPassword(
                           connection, password, new_connection, new_password) )
                       self->m_Manager->SetPassword(new_connection, new_password);
               }
             }];
}

- (void)focusConnection:(const nc::panel::NetworkConnectionsManager::Connection &)_connection
{
    const auto new_it = std::ranges::find(m_Connections, _connection);
    if( new_it != end(m_Connections) ) {
        const auto new_ind = distance(begin(m_Connections), new_it);
        [self.connectionsTable selectRowIndexes:[NSIndexSet indexSetWithIndex:new_ind] byExtendingSelection:false];
        [self.connectionsTable scrollRowToVisible:new_ind];
    }
}

- (void)insertCreatedConnection:(nc::panel::NetworkConnectionsManager::Connection)_connection
                   withPassword:(const std::string &)_password
{
    m_Manager->InsertConnection(_connection);
    if( nc::panel::NetworkConnectionsManager::ShouldSavePassword(_connection, _password) )
        m_Manager->SetPassword(_connection, _password);

    [self reloadConnections];
    [self focusConnection:_connection];
}

- (void)runNewConnectionSheet:(SheetController<ConnectionSheetProtocol> *)_sheet
{
    _sheet.setupMode = true;
    [_sheet beginSheetForWindow:self.window
              completionHandler:^(NSModalResponse returnCode) {
                if( returnCode == NSModalResponseOK )
                    [self insertCreatedConnection:_sheet.connection withPassword:_sheet.password];
              }];
}

- (IBAction)onAddFTPServer:(id) [[maybe_unused]] _sender
{
    [self runNewConnectionSheet:[[FTPConnectionSheetController alloc] init]];
}

- (IBAction)onAddSFTPServer:(id) [[maybe_unused]] _sender
{
    [self runNewConnectionSheet:[[SFTPConnectionSheetController alloc] init]];
}

- (IBAction)onAddWebDAVServer:(id) [[maybe_unused]] _sender
{
    [self runNewConnectionSheet:[[WebDAVConnectionSheetController alloc] init]];
}

- (IBAction)onAddNetworkShare:(id) [[maybe_unused]] _sender
{
    [self runNewConnectionSheet:[[NetworkShareSheetController alloc] init]];
}

- (IBAction)onControlButtonClicked:(id)sender
{
    const auto segment = self.controlButtons.selectedSegment;
    if( segment == 0 )
        [self showNewConnectionMenu:sender];
    else if( segment == 1 )
        [self onRemoveConnection:sender];
    else if( segment == 2 )
        [self onEdit:sender];
}

- (void)showNewConnectionMenu:(id) [[maybe_unused]] _sender
{
    const auto origin = NSMakePoint(2, self.controlButtons.bounds.size.height + 3);
    [self.addNewConnectionMenu popUpMenuPositioningItem:nil atLocation:origin inView:self.controlButtons];
}

- (void)onRemoveConnection:(id) [[maybe_unused]] _sender
{
    const auto row = self.connectionsTable.selectedRow;
    if( row < 0 )
        return;
    auto connection = m_Connections.at(row);

    NCAlert *alert = [[NCAlert alloc] init];
    alert.messageText =
        NSLocalizedString(@"Are you sure you want to delete this connection?",
                          "Asking user if he really wants to delete information about a stored connection");
    alert.informativeText = NSLocalizedString(@"You can’t undo this action.", "");
    [alert addButtonWithTitle:NSLocalizedString(@"Yes", "")];
    [alert addButtonWithTitle:NSLocalizedString(@"No", "")];
    if( [alert runModal] == NSAlertFirstButtonReturn ) {
        m_Manager->RemoveConnection(connection);
        [self reloadConnections];
    }
}

- (void)keyDown:(NSEvent *)event
{
    if( event.type == NSEventTypeKeyDown && event.keyCode == kVK_Delete &&
        self.window.firstResponder == self.connectionsTable ) {
        PeformClickIfEnabled(self.controlButtons, 1);
        return;
    }

    [super keyDown:event];
    return;
}

- (bool)LANSharesEnabled
{
    return !nc::base::AmISandboxed();
}

@end
