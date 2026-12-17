// Copyright (C) 2016-2025 Michael Kazakov. Subject to GNU General Public License version 3.
#include "PreferencesWindowToolsTab.h"
#include "SettingsModernUI.h"
#include <Panel/ExternalTools.h>
#include <Base/dispatch_cpp.h>
#include <Utility/StringExtras.h>
#include <Utility/ObjCpp.h>
#include <Base/debug.h>

using namespace std::literals;
using nc::panel::ExternalTool;

@interface PreferencesWindowToolsTab ()

@property(nonatomic) IBOutlet NSTableView *toolsTable;
@property(nonatomic) IBOutlet NSTextField *toolTitle;
@property(nonatomic) IBOutlet NSTextField *toolPath;
@property(nonatomic) IBOutlet NSTextField *toolParameters;
@property(nonatomic) IBOutlet NSPopUpButton *toolStartupMode;
@property(nonatomic) IBOutlet NSSegmentedControl *toolsAddRemove;
@property(nonatomic) IBOutlet NSMenu *parametersMenu;
@property(nonatomic) IBOutlet NSButton *chooseApplicationButton;
@property(nonatomic) IBOutlet NSButton *addParameterButton;
@property(nonatomic) bool anySelected;
@property(readonly, nonatomic) bool haveCommandLineTools;
@property(readonly, nonatomic) std::shared_ptr<const ExternalTool> selectedTool;

@end

static auto g_MyPrivateTableViewDataType = @"com.magnumbytes.nc.pref.PreferencesWindowToolsTabPrivateTableViewDataType";

static void ConfigureAccessoryButton(NSButton *_button,
                                     NSString *_symbol_name,
                                     NSString *_fallback_title,
                                     NSString *_accessibility_label)
{
    if( !_button )
        return;
    _button.bezelStyle = NSBezelStylePush;
    _button.controlSize = NSControlSizeRegular;
    _button.toolTip = _accessibility_label;
    if( NSImage *symbol = [NSImage imageWithSystemSymbolName:_symbol_name
                                    accessibilityDescription:_accessibility_label] ) {
        NSImageSymbolConfiguration *const cfg =
            [NSImageSymbolConfiguration configurationWithPointSize:12.5 weight:NSFontWeightRegular];
        symbol = [symbol imageWithSymbolConfiguration:cfg];
        [symbol setTemplate:true];
        _button.image = symbol;
        _button.title = @"";
        _button.imagePosition = NSImageOnly;
    }
    else {
        _button.image = nil;
        _button.title = _fallback_title;
        _button.imagePosition = NSNoImage;
    }
}

static bool AskUserToDeleteTool()
{
    NSAlert *const alert = [[NSAlert alloc] init];
    alert.messageText = NSLocalizedString(@"Are you sure you want to remove this tool?",
                                          "Asking the user for confirmation on deleting the external tool - message");
    alert.informativeText =
        NSLocalizedString(@"This operation is not reversible.",
                          "Asking the user for confirmation on deleting the external tool - message");
    [alert addButtonWithTitle:NSLocalizedString(@"OK", "")];
    [alert addButtonWithTitle:NSLocalizedString(@"Cancel", "")];
    [alert.buttons objectAtIndex:0].keyEquivalent = @"";
    return [alert runModal] == NSAlertFirstButtonReturn;
}

@implementation PreferencesWindowToolsTab {
    std::function<nc::panel::ExternalToolsStorage &()> m_ToolsStorage;
    std::vector<std::shared_ptr<const ExternalTool>> m_Tools;
    nc::panel::ExternalToolsStorage::ObservationTicket m_ToolsObserver;
}
@synthesize toolsTable;
@synthesize toolTitle;
@synthesize toolPath;
@synthesize toolParameters;
@synthesize toolStartupMode;
@synthesize toolsAddRemove;
@synthesize parametersMenu;
@synthesize chooseApplicationButton;
@synthesize addParameterButton;
@synthesize anySelected;

- (id)initWithToolsStorage:(std::function<nc::panel::ExternalToolsStorage &()>)_tool_storage
{
    assert(_tool_storage);
    self = [super init];
    if( self ) {
        self.anySelected = false;
        m_ToolsStorage = _tool_storage;
    }
    return self;
}

- (NSToolbarItem *)toolbarItem
{
    NSToolbarItem *item = [[NSToolbarItem alloc] initWithItemIdentifier:self.identifier];
    item.image = self.toolbarItemImage;
    item.label = self.toolbarItemLabel;
    item.enabled = true;
    return item;
}

- (NSString *)identifier
{
    return NSStringFromClass(self.class);
}

- (NSImage *)toolbarItemImage
{
    return [NSImage imageNamed:@"preferences.toolbar.tools"];
}

- (NSString *)toolbarItemLabel
{
    return NSLocalizedStringFromTable(@"Tools", @"Preferences", "Tools preferences tab title");
}

static NSView *MakeToolFieldRow(NSString *_title, NSView *_field, NSButton *_Nullable _accessory)
{
    NSView *const row = [[NSView alloc] initWithFrame:NSZeroRect];
    row.translatesAutoresizingMaskIntoConstraints = false;

    NSTextField *const label = [NSTextField labelWithString:_title ?: @""];
    label.translatesAutoresizingMaskIntoConstraints = false;
    label.font = [NSFont systemFontOfSize:12. weight:NSFontWeightMedium];
    label.textColor = NSColor.secondaryLabelColor;

    _field.translatesAutoresizingMaskIntoConstraints = false;
    [row addSubview:label];
    [row addSubview:_field];

    NSMutableArray<NSLayoutConstraint *> *const constraints = [NSMutableArray arrayWithArray:@[
        [label.leadingAnchor constraintEqualToAnchor:row.leadingAnchor constant:16.],
        [label.trailingAnchor constraintLessThanOrEqualToAnchor:row.trailingAnchor constant:-16.],
        [label.topAnchor constraintEqualToAnchor:row.topAnchor constant:12.],

        [_field.leadingAnchor constraintEqualToAnchor:row.leadingAnchor constant:16.],
        [_field.topAnchor constraintEqualToAnchor:label.bottomAnchor constant:6.],
        [row.bottomAnchor constraintEqualToAnchor:_field.bottomAnchor constant:12.],
    ]];

    if( _accessory != nil ) {
        _accessory.translatesAutoresizingMaskIntoConstraints = false;
        [row addSubview:_accessory];
        [constraints addObjectsFromArray:@[
            [_accessory.leadingAnchor constraintEqualToAnchor:_field.trailingAnchor constant:8.],
            [_accessory.trailingAnchor constraintEqualToAnchor:row.trailingAnchor constant:-16.],
            [_accessory.centerYAnchor constraintEqualToAnchor:_field.centerYAnchor],
            [_accessory.widthAnchor constraintEqualToConstant:30.],
        ]];
    }
    else {
        [constraints addObject:[_field.trailingAnchor constraintEqualToAnchor:row.trailingAnchor constant:-16.]];
    }

    [NSLayoutConstraint activateConstraints:constraints];
    [row setContentHuggingPriority:NSLayoutPriorityRequired forOrientation:NSLayoutConstraintOrientationVertical];
    return row;
}

- (void)loadView
{
    [super loadView];
    m_Tools = m_ToolsStorage().GetAllTools();
    m_ToolsObserver = m_ToolsStorage().ObserveChanges([=] {
        dispatch_to_main_queue([=] {
            m_Tools = m_ToolsStorage().GetAllTools();

            if( static_cast<long>(m_Tools.size()) != self.toolsTable.numberOfRows )
                [self.toolsTable noteNumberOfRowsChanged];
            [self.toolsTable
                reloadDataForRowIndexes:[NSIndexSet indexSetWithIndexesInRange:NSMakeRange(0, m_Tools.size())]
                          columnIndexes:[NSIndexSet indexSetWithIndex:0]];

            [self tableViewSelectionDidChange:[NSNotification notificationWithName:@"" object:nil]];
        });
    });

    [self.toolsTable registerForDraggedTypes:@[g_MyPrivateTableViewDataType]];
    self.toolsTable.rowSizeStyle = NSTableViewRowSizeStyleCustom;
    self.toolsTable.rowHeight = 26.;
    self.toolsTable.intercellSpacing = NSMakeSize(0., 1.);

    ConfigureAccessoryButton(
        self.chooseApplicationButton,
        @"folder",
        @"…",
        NSLocalizedStringFromTable(@"Choose Application…", @"Preferences", "Tools preferences: choose application"));
    ConfigureAccessoryButton(
        self.addParameterButton,
        @"plus",
        @"+",
        NSLocalizedStringFromTable(@"Insert Parameter…", @"Preferences", "Tools preferences: insert parameter"));

    // Reparent the XIB's bound controls into a clean two-column Studio layout (master list card + detail form card).
    NSScrollView *const table_scroll = self.toolsTable.enclosingScrollView;
    NSSegmentedControl *const add_remove = self.toolsAddRemove;
    NSTextField *const title_field = self.toolTitle;
    NSTextField *const path_field = self.toolPath;
    NSTextField *const params_field = self.toolParameters;
    NSPopUpButton *const startup_popup = self.toolStartupMode;
    NSButton *const choose_btn = self.chooseApplicationButton;
    NSButton *const add_param_btn = self.addParameterButton;

    for( NSView *v in @[
             table_scroll,
             add_remove,
             title_field,
             path_field,
             params_field,
             startup_popup,
             choose_btn,
             add_param_btn
         ] ) {
        [v removeFromSuperview];
        [v removeConstraints:v.constraints];
        v.translatesAutoresizingMaskIntoConstraints = false;
    }

    title_field.font = [NSFont systemFontOfSize:13.];
    path_field.font = [NSFont systemFontOfSize:13.];
    params_field.font = [NSFont monospacedSystemFontOfSize:12. weight:NSFontWeightRegular];

    NCSettingsCard *const detail_card = [[NCSettingsCard alloc] initWithFrame:NSZeroRect];
    [detail_card setContentHuggingPriority:NSLayoutPriorityRequired
                            forOrientation:NSLayoutConstraintOrientationVertical];
    [detail_card addRow:MakeToolFieldRow(NSLocalizedStringFromTable(
                                             @"Tool title", @"Preferences", "Tools preferences: tool title label"),
                                         title_field,
                                         nil)];
    [detail_card addRow:MakeToolFieldRow(NSLocalizedStringFromTable(
                                             @"Application", @"Preferences", "Tools preferences: application label"),
                                         path_field,
                                         choose_btn)];
    [detail_card addRow:MakeToolFieldRow(NSLocalizedStringFromTable(
                                             @"Parameters", @"Preferences", "Tools preferences: parameters label"),
                                         params_field,
                                         add_param_btn)];
    [detail_card
        addRow:[NCSettingsRow rowWithTitle:NSLocalizedStringFromTable(
                                               @"Startup mode", @"Preferences", "Tools preferences: startup mode label")
                                  subtitle:nil
                              trailingView:startup_popup]];

    NSView *const root = [[NSView alloc] initWithFrame:NSMakeRect(0., 0., 680., 420.)];
    [root addSubview:table_scroll];
    [root addSubview:add_remove];
    [root addSubview:detail_card];

    [NSLayoutConstraint activateConstraints:@[
        [table_scroll.leadingAnchor constraintEqualToAnchor:root.leadingAnchor],
        [table_scroll.topAnchor constraintEqualToAnchor:root.topAnchor],
        [table_scroll.widthAnchor constraintEqualToConstant:226.],
        [table_scroll.bottomAnchor constraintEqualToAnchor:add_remove.topAnchor constant:-10.],

        [add_remove.leadingAnchor constraintEqualToAnchor:table_scroll.leadingAnchor],
        [add_remove.bottomAnchor constraintEqualToAnchor:root.bottomAnchor],

        [detail_card.leadingAnchor constraintEqualToAnchor:table_scroll.trailingAnchor constant:20.],
        [detail_card.trailingAnchor constraintEqualToAnchor:root.trailingAnchor],
        [detail_card.topAnchor constraintEqualToAnchor:root.topAnchor],
        [detail_card.bottomAnchor constraintLessThanOrEqualToAnchor:root.bottomAnchor],
    ]];

    if( !self.haveCommandLineTools ) {
        NCSettingsCaptionLabel *const note = [NCSettingsCaptionLabel
            captionWithText:NSLocalizedStringFromTable(
                                @"Command-line external tools are not supported in Mac App Store builds.",
                                @"Preferences",
                                "Tools preferences: sandbox note")];
        [root addSubview:note];
        [NSLayoutConstraint activateConstraints:@[
            [note.leadingAnchor constraintEqualToAnchor:detail_card.leadingAnchor constant:4.],
            [note.trailingAnchor constraintEqualToAnchor:detail_card.trailingAnchor constant:-4.],
            [note.topAnchor constraintEqualToAnchor:detail_card.bottomAnchor constant:8.],
        ]];
    }

    self.view = [[NCSettingsResponsiveContainerView alloc] initWithContentView:root
                                                                  minimumWidth:620.0
                                                                 minimumHeight:360.0
                                                                        insets:NSEdgeInsetsMake(10., 24., 20., 24.)];
    if( !m_Tools.empty() ) {
        [self.toolsTable selectRowIndexes:[NSIndexSet indexSetWithIndex:0] byExtendingSelection:false];
    }
}

- (NSInteger)numberOfRowsInTableView:(NSTableView *) [[maybe_unused]] tableView
{
    return m_Tools.size();
}

- (NSView *)tableView:(NSTableView *) [[maybe_unused]] tableView
    viewForTableColumn:(NSTableColumn *) [[maybe_unused]] tableColumn
                   row:(NSInteger)row
{
    if( row >= static_cast<long>(m_Tools.size()) )
        return nil;

    auto &tool = m_Tools[row];

    NSTableCellView *const cell = [[NSTableCellView alloc] initWithFrame:NSZeroRect];
    NSTextField *const tf = [NSTextField labelWithString:[NSString stringWithUTF8StdString:tool->m_Title] ?: @""];
    tf.translatesAutoresizingMaskIntoConstraints = false;
    tf.font = [NSFont systemFontOfSize:12.5];
    tf.lineBreakMode = NSLineBreakByTruncatingTail;
    [cell addSubview:tf];
    cell.textField = tf;
    [NSLayoutConstraint activateConstraints:@[
        [tf.leadingAnchor constraintEqualToAnchor:cell.leadingAnchor constant:10.],
        [tf.trailingAnchor constraintEqualToAnchor:cell.trailingAnchor constant:-10.],
        [tf.centerYAnchor constraintEqualToAnchor:cell.centerYAnchor],
    ]];
    return cell;
}

- (void)tableViewSelectionDidChange:(NSNotification *) [[maybe_unused]] notification
{
    NSInteger row = self.toolsTable.selectedRow;
    self.anySelected = row >= 0;
    if( row >= 0 )
        [self fillFields];
    else
        [self clearFields];
}

- (void)fillFields
{
    auto t = self.selectedTool;
    assert(t);
    self.toolTitle.stringValue = [NSString stringWithUTF8StdString:t->m_Title];
    self.toolPath.stringValue = [NSString stringWithUTF8StdString:t->m_ExecutablePath];
    self.toolParameters.stringValue = [NSString stringWithUTF8StdString:t->m_Parameters];
    [self.toolStartupMode selectItemWithTag:static_cast<int>(t->m_StartupMode)];
}

- (void)clearFields
{
    self.toolTitle.stringValue = @"";
    self.toolPath.stringValue = @"";
    self.toolParameters.stringValue = @"";
    [self.toolStartupMode selectItemWithTag:static_cast<int>(ExternalTool::StartupMode::Automatic)];
}

- (std::shared_ptr<const ExternalTool>)selectedTool
{
    NSInteger row = self.toolsTable.selectedRow;
    return row < static_cast<long>(m_Tools.size()) ? m_Tools[row] : nullptr;
}

- (void)commitToolChanges:(const ExternalTool &)_et
{
    NSInteger row = self.toolsTable.selectedRow;
    assert(row >= 0);

    m_ToolsStorage().ReplaceTool(_et, row);
}

- (IBAction)onToolTitleChanged:(id) [[maybe_unused]] sender
{
    if( auto t = self.selectedTool ) {
        if( t->m_Title != self.toolTitle.stringValue.UTF8String ) {
            ExternalTool changed_tool = *t;
            changed_tool.m_Title = self.toolTitle.stringValue.UTF8String;
            [self commitToolChanges:changed_tool];
        }
    }
}

- (IBAction)onToolPathChanged:(id) [[maybe_unused]] sender
{
    if( auto t = self.selectedTool ) {
        if( t->m_ExecutablePath != self.toolPath.stringValue.UTF8String ) {
            ExternalTool changed_tool = *t;
            changed_tool.m_ExecutablePath = self.toolPath.stringValue.UTF8String;
            [self commitToolChanges:changed_tool];
        }
    }
}

- (IBAction)onToolParametersChanged:(id) [[maybe_unused]] sender
{
    if( auto t = self.selectedTool ) {
        if( t->m_Parameters != self.toolParameters.stringValue.UTF8String ) {
            ExternalTool changed_tool = *t;
            changed_tool.m_Parameters = self.toolParameters.stringValue.UTF8String;
            [self commitToolChanges:changed_tool];

            auto parsed = nc::panel::ExternalToolsParametersParser::Parse(changed_tool.m_Parameters);
            if( !parsed ) {
                NSHelpManager *helpManager = [NSHelpManager sharedHelpManager];
                [helpManager setContextHelp:[[NSAttributedString alloc]
                                                initWithString:[NSString stringWithUTF8StdString:parsed.error()]]
                                  forObject:self.toolParameters];
                [helpManager showContextHelpForObject:self.toolParameters locationHint:NSEvent.mouseLocation];
                [helpManager removeContextHelpForObject:self.toolParameters];
            }
        }
    }
}

- (IBAction)onPlusMinusButton:(id) [[maybe_unused]] sender
{
    const auto segment = self.toolsAddRemove.selectedSegment;
    if( segment == 0 ) {
        ExternalTool new_tool;
        new_tool.m_UUID = nc::base::UUID::Generate();
        new_tool.m_Title = m_ToolsStorage().NewTitle();
        m_ToolsStorage().InsertTool(new_tool);
        dispatch_to_main_queue_after(10ms, [=] {
            if( const long rows = self.toolsTable.numberOfRows; rows > 0 ) {
                const long new_row = rows - 1;
                [self.toolsTable selectRowIndexes:[NSIndexSet indexSetWithIndex:new_row] byExtendingSelection:false];
                [self.toolsTable scrollRowToVisible:new_row];
                [self.view.window makeFirstResponder:self.toolTitle];
            }
        });
    }
    else if( segment == 1 ) {
        const auto row = self.toolsTable.selectedRow;
        if( row < 0 )
            return;
        if( AskUserToDeleteTool() )
            m_ToolsStorage().RemoveTool(row);
    }
}

- (IBAction)onAddParameter:(id) [[maybe_unused]] sender
{
    const auto rect = self.addParameterButton.bounds;
    [self.parametersMenu popUpMenuPositioningItem:nil
                                       atLocation:NSMakePoint(NSMinX(rect), NSMaxY(rect) + 4.0)
                                           inView:self.addParameterButton];
}

- (IBAction)onAddParametersMenuItemClicked:(id)sender
{
    if( auto t = nc::objc_cast<NSMenuItem>(sender) )
        if( auto s = nc::objc_cast<NSString>(t.representedObject) )
            [self insertStringIntoParameters:s];
}

- (IBAction)onStartupModeChanged:(id) [[maybe_unused]] sender
{
    if( auto t = self.selectedTool ) {
        const auto mode = static_cast<ExternalTool::StartupMode>(self.toolStartupMode.selectedTag);
        if( t->m_StartupMode != mode ) {
            ExternalTool changed_tool = *t;
            changed_tool.m_StartupMode = mode;
            [self commitToolChanges:changed_tool];
        }
    }
}

- (void)insertStringIntoParameters:(NSString *)_str
{
    NSString *current_parameters = self.toolParameters.stringValue ? self.toolParameters.stringValue : @"";
    if( self.toolParameters.currentEditor ) {
        NSRange range = self.toolParameters.currentEditor.selectedRange;
        current_parameters = [current_parameters stringByReplacingCharactersInRange:range withString:_str];
    }
    else
        current_parameters = [current_parameters stringByAppendingString:_str];

    [self setNewParametersString:current_parameters];
}

- (void)setNewParametersString:(NSString *)_str
{
    [self.toolParameters.undoManager registerUndoWithTarget:self
                                                   selector:@selector(setNewParametersString:)
                                                     object:self.toolParameters.stringValue];

    self.toolParameters.stringValue = _str;
    [self onToolParametersChanged:self.toolParameters];
}

- (void)setNewPathString:(NSString *)_str
{
    [self.toolPath.undoManager registerUndoWithTarget:self
                                             selector:@selector(setNewPathString:)
                                               object:self.toolPath.stringValue];
    self.toolPath.stringValue = _str;
    [self onToolPathChanged:self.toolPath];
}

- (void)setNewTitleString:(NSString *)_str
{
    [self.toolTitle.undoManager registerUndoWithTarget:self
                                              selector:@selector(setNewPathString:)
                                                object:self.toolTitle.stringValue];
    self.toolTitle.stringValue = _str;
    [self onToolTitleChanged:self.toolTitle];
}

- (IBAction)onSetApplicationPathButtonClicked:(id) [[maybe_unused]] sender
{
    if( !self.selectedTool )
        return;

    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.resolvesAliases = false;
    panel.canChooseDirectories = true;
    panel.canChooseFiles = true;
    panel.allowsMultipleSelection = false;
    panel.showsHiddenFiles = true;
    panel.treatsFilePackagesAsDirectories = true;

    if( !self.selectedTool->m_ExecutablePath.empty() )
        if( auto u = [NSURL fileURLWithPath:[NSString stringWithUTF8StdString:self.selectedTool->m_ExecutablePath]] )
            panel.directoryURL = u;

    if( [panel runModal] == NSModalResponseOK )
        if( panel.URL ) {
            [self setNewPathString:panel.URL.path];

            dispatch_to_main_queue_after(1ms, [=] {
                if( const auto t = self.selectedTool )
                    if( t->m_Title.empty() )
                        if( NSString *const name = [NSFileManager.defaultManager displayNameAtPath:panel.URL.path] )
                            [self setNewTitleString:name];
            });
        }
}

- (NSDragOperation)tableView:(NSTableView *) [[maybe_unused]] aTableView
                validateDrop:(id<NSDraggingInfo>) [[maybe_unused]] info
                 proposedRow:(NSInteger) [[maybe_unused]] row
       proposedDropOperation:(NSTableViewDropOperation)operation
{
    return operation == NSTableViewDropOn ? NSDragOperationNone : NSDragOperationMove;
}

- (nullable id<NSPasteboardWriting>)tableView:(NSTableView *)_table_view pasteboardWriterForRow:(NSInteger)_row
{
    auto data = [NSKeyedArchiver archivedDataWithRootObject:[NSNumber numberWithInteger:_row]
                                      requiringSecureCoding:false
                                                      error:nil];
    NSPasteboardItem *pbitem = [[NSPasteboardItem alloc] init];
    [pbitem setData:data forType:g_MyPrivateTableViewDataType];
    return pbitem;
}

- (BOOL)tableView:(NSTableView *) [[maybe_unused]] aTableView
       acceptDrop:(id<NSDraggingInfo>)info
              row:(NSInteger)drag_to
    dropOperation:(NSTableViewDropOperation) [[maybe_unused]] operation
{
    NSData *data = [info.draggingPasteboard dataForType:g_MyPrivateTableViewDataType];
    NSNumber *ind = [NSKeyedUnarchiver unarchivedObjectOfClass:NSNumber.class fromData:data error:nil];
    NSInteger drag_from = ind.integerValue;

    if( drag_to == drag_from ||    // same index, above
        drag_to == drag_from + 1 ) // same index, below
        return false;

    const bool selected = [self.toolsTable isRowSelected:drag_from];

    if( drag_from < drag_to )
        drag_to--;

    m_ToolsStorage().MoveTool(drag_from, drag_to);

    if( selected ) {
        [self.toolsTable selectRowIndexes:[NSIndexSet indexSetWithIndex:drag_to] byExtendingSelection:false];
    }

    return true;
}

- (bool)haveCommandLineTools
{
    return !nc::base::AmISandboxed();
}

@end
