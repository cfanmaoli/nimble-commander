// Copyright (C) 2016-2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#include "PreferencesWindowToolsTab.h"
#include "SettingsModernUI.h"
#include <Panel/ExternalTools.h>
#include <Base/dispatch_cpp.h>
#include <Utility/StringExtras.h>
#include <Utility/ObjCpp.h>
#include <Base/debug.h>
#include <algorithm>
#include <vector>

using namespace std::literals;
using nc::panel::ExternalTool;

static NSString *const g_MyPrivateTableViewDataType =
    @"com.magnumbytes.nc.pref.PreferencesWindowToolsTabPrivateTableViewDataType";

static const NSUserInterfaceItemIdentifier g_ToolTitleColumnID = @"tool.title";

namespace {

struct ParameterMenuEntry {
    NSString *title;
    NSString *token; // nil means separator
};

NSMenuItem *
MakeParameterSubmenu(NSString *_title, const std::vector<ParameterMenuEntry> &_entries, id _target, SEL _action)
{
    NSString *const localized_title = NSLocalizedStringFromTable(_title, @"Preferences", "");
    NSMenuItem *const parent = [[NSMenuItem alloc] initWithTitle:localized_title action:nil keyEquivalent:@""];
    NSMenu *const sub = [[NSMenu alloc] initWithTitle:localized_title];
    for( const auto &entry : _entries ) {
        if( entry.token == nil ) {
            [sub addItem:NSMenuItem.separatorItem];
            continue;
        }
        NSMenuItem *const item =
            [[NSMenuItem alloc] initWithTitle:NSLocalizedStringFromTable(entry.title, @"Preferences", "")
                                       action:_action
                                keyEquivalent:@""];
        item.target = _target;
        item.representedObject = entry.token;
        [sub addItem:item];
    }
    parent.submenu = sub;
    return parent;
}

NSMenu *BuildParametersMenu(id _target, SEL _action)
{
    NSMenu *const menu = [[NSMenu alloc] initWithTitle:@""];

    [menu addItem:MakeParameterSubmenu(@"Insert Current Item",
                                       {
                                           {.title = @"%p\tSource item path", .token = @"%p"},
                                           {.title = @"%f\tSource item filename", .token = @"%f"},
                                           {.title = @"%n\tSource item filename without extension", .token = @"%n"},
                                           {.title = @"%e\tSource item extension", .token = @"%e"},
                                           {.title = @"%r\tSource panel path", .token = @"%r"},
                                           {.title = nil, .token = nil},
                                           {.title = @"%-p\tTarget item path", .token = @"%-p"},
                                           {.title = @"%-f\tTarget item filename", .token = @"%-f"},
                                           {.title = @"%-n\tTarget item filename without extension", .token = @"%-n"},
                                           {.title = @"%-e\tTarget item extension", .token = @"%-e"},
                                           {.title = @"%-r\tTarget panel path", .token = @"%-r"},
                                       },
                                       _target,
                                       _action)];

    [menu addItem:MakeParameterSubmenu(
                      @"Insert Selected Items",
                      {
                          {.title = @"%P\t\tSource filepaths as parameters", .token = @"%P"},
                          {.title = @"%10P\tSource filepaths as parameters, limited", .token = @"%10P"},
                          {.title = @"%LP\t\tSource filepaths in a text file", .token = @"%LP"},
                          {.title = @"%10LP \tSource filepaths in a text file, limited", .token = @"%10LP"},
                          {.title = @"%F\t\tSource filenames as parameters", .token = @"%F"},
                          {.title = @"%10F\tSource filenames as parameters, limited", .token = @"%10F"},
                          {.title = @"%LF\t\tSource filenames in a text file", .token = @"%LF"},
                          {.title = @"%10LF \tSource filenames in a text file, limited", .token = @"%10LF"},
                          {.title = nil, .token = nil},
                          {.title = @"%-P \tTarget filepaths as parameters", .token = @"%-P"},
                          {.title = @"%-10P \tTarget filepaths as parameters, limited", .token = @"%-10P"},
                          {.title = @"%-LP \tTarget filepaths in a text file", .token = @"%-LP"},
                          {.title = @"%-10LP \tTarget filepaths in a text file, limited", .token = @"%-10LP"},
                          {.title = @"%-F \tTarget filenames as parameters", .token = @"%-F"},
                          {.title = @"%-10F \tTarget filenames as parameters, limited", .token = @"%-10F"},
                          {.title = @"%-LF \tTarget filenames in a text file", .token = @"%-LF"},
                          {.title = @"%-10LF \tTarget filenames in a text file, limited", .token = @"%-10LF"},
                      },
                      _target,
                      _action)];

    [menu addItem:MakeParameterSubmenu(@"Ask For Value",
                                       {
                                           {.title = @"%? Enter the value of the parameter", .token = @"%?"},
                                           {.title = @"%\"Option name\"? Enter the value of the parameter named",
                                            .token = @"%\"Option name\"?"},
                                       },
                                       _target,
                                       _action)];

    [menu addItem:MakeParameterSubmenu(
                      @"Other",
                      {
                          {.title = @"%% Insert the % character", .token = @"%%"},
                          {.title = @"%- Use left/right panels instead of source/target", .token = @"%-"},
                          {.title = @"%5T Limit the total number of output files", .token = @"%5T"},
                      },
                      _target,
                      _action)];

    return menu;
}

void ConfigureAccessoryButton(NSButton *_button,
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

bool AskUserToDeleteTool()
{
    return NCSettingsConfirmDestructive(
        NSLocalizedString(@"Are you sure you want to remove this tool?",
                          "Asking the user for confirmation on deleting the external tool - message"),
        NSLocalizedString(@"This operation is not reversible.",
                          "Asking the user for confirmation on deleting the external tool - message"));
}

NSView *MakeToolFieldRow(NSString *_title, NSView *_field, NSButton *_Nullable _accessory)
{
    NSView *const row = [[NSView alloc] initWithFrame:NSZeroRect];
    row.translatesAutoresizingMaskIntoConstraints = false;

    NSTextField *const label = [NSTextField labelWithString:_title ?: @""];
    label.translatesAutoresizingMaskIntoConstraints = false;
    label.font = [NSFont systemFontOfSize:12. weight:NSFontWeightMedium];
    label.textColor = NCSettingsPalette.secondaryText;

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

NSTextField *MakeEditableField(NSFont *_font, id _target, SEL _action)
{
    NSTextField *const field = [[NSTextField alloc] initWithFrame:NSZeroRect];
    field.translatesAutoresizingMaskIntoConstraints = false;
    field.font = _font;
    field.editable = true;
    field.selectable = true;
    field.bezeled = true;
    field.bezelStyle = NSTextFieldRoundedBezel;
    field.usesSingleLineMode = true;
    field.cell.scrollable = true;
    field.cell.sendsActionOnEndEditing = true;
    field.target = _target;
    field.action = _action;
    return field;
}

} // namespace

@interface PreferencesWindowToolsTab ()

@property(nonatomic) NSTableView *toolsTable;
@property(nonatomic) NSTextField *toolTitle;
@property(nonatomic) NSTextField *toolPath;
@property(nonatomic) NSTextField *toolParameters;
@property(nonatomic) NSPopUpButton *toolStartupMode;
@property(nonatomic) NSSegmentedControl *toolsAddRemove;
@property(nonatomic) NSTextField *emptyLabel;
@property(nonatomic) NSMenu *parametersMenu;
@property(nonatomic) NSButton *chooseApplicationButton;
@property(nonatomic) NSButton *addParameterButton;
@property(nonatomic) bool anySelected;
@property(readonly, nonatomic) bool haveCommandLineTools;
@property(readonly, nonatomic) std::shared_ptr<const ExternalTool> selectedTool;

@end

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
@synthesize emptyLabel;
@synthesize parametersMenu;
@synthesize chooseApplicationButton;
@synthesize addParameterButton;
@synthesize anySelected;

- (id)initWithToolsStorage:(std::function<nc::panel::ExternalToolsStorage &()>)_tool_storage
{
    assert(_tool_storage);
    self = [super initWithNibName:nil bundle:nil];
    if( self ) {
        self.anySelected = false;
        m_ToolsStorage = std::move(_tool_storage);
    }
    return self;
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

- (void)loadView
{
    m_Tools = m_ToolsStorage().GetAllTools();
    __weak PreferencesWindowToolsTab *weak_self = self;
    m_ToolsObserver = m_ToolsStorage().ObserveChanges([weak_self] {
        dispatch_to_main_queue([weak_self] {
            PreferencesWindowToolsTab *const strong_self = weak_self;
            if( !strong_self )
                return;
            strong_self->m_Tools = strong_self->m_ToolsStorage().GetAllTools();

            if( static_cast<NSInteger>(strong_self->m_Tools.size()) != strong_self.toolsTable.numberOfRows )
                [strong_self.toolsTable noteNumberOfRowsChanged];
            [strong_self.toolsTable
                reloadDataForRowIndexes:[NSIndexSet
                                            indexSetWithIndexesInRange:NSMakeRange(0, strong_self->m_Tools.size())]
                          columnIndexes:[NSIndexSet indexSetWithIndex:0]];

            [strong_self tableViewSelectionDidChange:[NSNotification notificationWithName:@"" object:nil]];
        });
    });

    NSTableView *const table = [[NSTableView alloc] initWithFrame:NSZeroRect];
    table.style = NSTableViewStylePlain;
    table.backgroundColor = NSColor.clearColor;
    table.headerView = nil;
    table.usesAlternatingRowBackgroundColors = false;
    table.allowsMultipleSelection = false;
    table.allowsColumnReordering = false;
    table.allowsTypeSelect = true;
    table.columnAutoresizingStyle = NSTableViewLastColumnOnlyAutoresizingStyle;
    table.rowSizeStyle = NSTableViewRowSizeStyleCustom;
    table.rowHeight = 26.;
    table.intercellSpacing = NSMakeSize(0., 1.);
    [table registerForDraggedTypes:@[g_MyPrivateTableViewDataType]];

    NSTableColumn *const col = [[NSTableColumn alloc] initWithIdentifier:g_ToolTitleColumnID];
    col.width = 220.;
    col.minWidth = 100.;
    col.resizingMask = NSTableColumnAutoresizingMask;
    [table addTableColumn:col];
    self.toolsTable = table;
    table.dataSource = self;
    table.delegate = self;

    NCSettingsTableScrollView *const table_scroll = [[NCSettingsTableScrollView alloc] initWithDocumentView:table];

    NSImage *const add_img = [NSImage imageWithSystemSymbolName:@"plus" accessibilityDescription:@"Add"]
                                 ?: [NSImage imageNamed:NSImageNameAddTemplate];
    NSImage *const remove_img = [NSImage imageWithSystemSymbolName:@"minus" accessibilityDescription:@"Remove"]
                                    ?: [NSImage imageNamed:NSImageNameRemoveTemplate];
    NSSegmentedControl *const add_remove =
        [NSSegmentedControl segmentedControlWithImages:@[add_img, remove_img]
                                          trackingMode:NSSegmentSwitchTrackingMomentary
                                                target:self
                                                action:@selector(onPlusMinusButton:)];
    add_remove.translatesAutoresizingMaskIntoConstraints = false;
    add_remove.segmentStyle = NSSegmentStyleSmallSquare;
    [add_remove setWidth:26. forSegment:0];
    [add_remove setWidth:26. forSegment:1];
    self.toolsAddRemove = add_remove;

    self.toolTitle = MakeEditableField([NSFont systemFontOfSize:13.], self, @selector(onToolTitleChanged:));
    self.toolPath = MakeEditableField([NSFont systemFontOfSize:13.], self, @selector(onToolPathChanged:));
    self.toolParameters = MakeEditableField(
        [NSFont monospacedSystemFontOfSize:12. weight:NSFontWeightRegular], self, @selector(onToolParametersChanged:));

    NSButton *const choose_btn = [NSButton buttonWithTitle:@""
                                                    target:self
                                                    action:@selector(onSetApplicationPathButtonClicked:)];
    ConfigureAccessoryButton(
        choose_btn,
        @"folder",
        @"…",
        NSLocalizedStringFromTable(@"Choose Application…", @"Preferences", "Tools preferences: choose application"));
    self.chooseApplicationButton = choose_btn;

    NSButton *const add_param_btn = [NSButton buttonWithTitle:@"" target:self action:@selector(onAddParameter:)];
    ConfigureAccessoryButton(
        add_param_btn,
        @"plus",
        @"+",
        NSLocalizedStringFromTable(@"Insert Parameter…", @"Preferences", "Tools preferences: insert parameter"));
    self.addParameterButton = add_param_btn;

    self.parametersMenu = BuildParametersMenu(self, @selector(onAddParametersMenuItemClicked:));

    NSPopUpButton *const startup_popup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:false];
    startup_popup.translatesAutoresizingMaskIntoConstraints = false;
    startup_popup.target = self;
    startup_popup.action = @selector(onStartupModeChanged:);
    auto add_mode = [&](NSString *_title, ExternalTool::StartupMode _mode) {
        NSMenuItem *const item =
            [[NSMenuItem alloc] initWithTitle:NSLocalizedStringFromTable(_title, @"Preferences", "")
                                       action:nil
                                keyEquivalent:@""];
        item.tag = static_cast<NSInteger>(_mode);
        [startup_popup.menu addItem:item];
    };
    add_mode(@"Automatic", ExternalTool::StartupMode::Automatic);
    add_mode(@"Run in Terminal", ExternalTool::StartupMode::RunInTerminal);
    add_mode(@"Run Detached", ExternalTool::StartupMode::RunDeatached);
    self.toolStartupMode = startup_popup;

    NCSettingsCard *const detail_card = [[NCSettingsCard alloc] initWithFrame:NSZeroRect];
    [detail_card setContentHuggingPriority:NSLayoutPriorityRequired
                            forOrientation:NSLayoutConstraintOrientationVertical];
    [detail_card addRow:MakeToolFieldRow(NSLocalizedStringFromTable(
                                             @"Tool title", @"Preferences", "Tools preferences: tool title label"),
                                         self.toolTitle,
                                         nil)];
    [detail_card addRow:MakeToolFieldRow(NSLocalizedStringFromTable(
                                             @"Application", @"Preferences", "Tools preferences: application label"),
                                         self.toolPath,
                                         choose_btn)];
    [detail_card addRow:MakeToolFieldRow(NSLocalizedStringFromTable(
                                             @"Parameters", @"Preferences", "Tools preferences: parameters label"),
                                         self.toolParameters,
                                         add_param_btn)];
    [detail_card
        addRow:[NCSettingsRow rowWithTitle:NSLocalizedStringFromTable(
                                               @"Startup mode", @"Preferences", "Tools preferences: startup mode label")
                                  subtitle:nil
                              trailingView:startup_popup]];

    NCSettingsPageHeaderView *const header = [[NCSettingsPageHeaderView alloc] initWithFrame:NSZeroRect];
    header.translatesAutoresizingMaskIntoConstraints = false;
    [header setTitle:NSLocalizedStringFromTable(@"Tools", @"Preferences", "Tools pane header title")
            subtitle:NSLocalizedStringFromTable(@"Define custom external command-line tools and parameters.",
                                                @"Preferences",
                                                "Tools pane header subtitle")];

    NSTextField *const empty_label = [NSTextField
        labelWithString:NSLocalizedStringFromTable(@"No External Tools", @"Preferences", "Empty state label")];
    empty_label.translatesAutoresizingMaskIntoConstraints = false;
    empty_label.font = [NSFont systemFontOfSize:13.];
    empty_label.textColor = NSColor.secondaryLabelColor;
    empty_label.alignment = NSTextAlignmentCenter;
    empty_label.identifier = @"NCSettingsEmptyStateLabel";
    empty_label.hidden = !m_Tools.empty();
    self.emptyLabel = empty_label;

    NSView *const root = [[NSView alloc] initWithFrame:NSMakeRect(0., 0., 680., 460.)];
    [root addSubview:header];
    [root addSubview:table_scroll];
    [root addSubview:empty_label];
    [root addSubview:add_remove];
    [root addSubview:detail_card];

    [NSLayoutConstraint activateConstraints:@[
        [header.leadingAnchor constraintEqualToAnchor:root.leadingAnchor],
        [header.trailingAnchor constraintEqualToAnchor:root.trailingAnchor],
        [header.topAnchor constraintEqualToAnchor:root.topAnchor],

        [table_scroll.leadingAnchor constraintEqualToAnchor:root.leadingAnchor],
        [table_scroll.topAnchor constraintEqualToAnchor:header.bottomAnchor constant:12.],
        [table_scroll.widthAnchor constraintEqualToConstant:226.],
        [table_scroll.bottomAnchor constraintEqualToAnchor:add_remove.topAnchor constant:-10.],

        [empty_label.centerXAnchor constraintEqualToAnchor:table_scroll.centerXAnchor],
        [empty_label.centerYAnchor constraintEqualToAnchor:table_scroll.centerYAnchor],

        [add_remove.leadingAnchor constraintEqualToAnchor:table_scroll.leadingAnchor],
        [add_remove.bottomAnchor constraintEqualToAnchor:root.bottomAnchor],

        [detail_card.leadingAnchor constraintEqualToAnchor:table_scroll.trailingAnchor constant:20.],
        [detail_card.trailingAnchor constraintEqualToAnchor:root.trailingAnchor],
        [detail_card.topAnchor constraintEqualToAnchor:header.bottomAnchor constant:12.],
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
            [note.bottomAnchor constraintLessThanOrEqualToAnchor:root.bottomAnchor],
        ]];
    }

    self.view = [[NCSettingsResponsiveContainerView alloc] initWithContentView:root
                                                                  minimumWidth:620.0
                                                                 minimumHeight:360.0
                                                                        insets:NSEdgeInsetsMake(10., 24., 20., 24.)];

    [self.toolsTable reloadData];
    [self.toolsTable sizeLastColumnToFit];
    if( !m_Tools.empty() ) {
        [self.toolsTable selectRowIndexes:[NSIndexSet indexSetWithIndex:0] byExtendingSelection:false];
    }
    [self updateControlsEnabled];
}

- (void)updateControlsEnabled
{
    const bool enabled = self.anySelected;
    self.toolTitle.enabled = enabled;
    self.toolPath.enabled = enabled;
    self.toolParameters.enabled = enabled;
    self.chooseApplicationButton.enabled = enabled;
    self.addParameterButton.enabled = enabled;
    self.toolStartupMode.enabled = enabled;
    [self.toolsAddRemove setEnabled:enabled forSegment:1];
}

- (NSInteger)numberOfRowsInTableView:(NSTableView *) [[maybe_unused]] _table_view
{
    return static_cast<NSInteger>(m_Tools.size());
}

- (NSView *)tableView:(NSTableView *)_table_view
    viewForTableColumn:(NSTableColumn *) [[maybe_unused]] _table_column
                   row:(NSInteger)_row
{
    if( _row < 0 || _row >= static_cast<NSInteger>(m_Tools.size()) )
        return nil;

    const auto &tool = m_Tools[_row];

    NSTableCellView *cell = [_table_view makeViewWithIdentifier:g_ToolTitleColumnID owner:self];
    if( !cell ) {
        cell = [[NSTableCellView alloc] initWithFrame:NSZeroRect];
        cell.identifier = g_ToolTitleColumnID;
        NSTextField *const tf = [NSTextField labelWithString:@""];
        tf.translatesAutoresizingMaskIntoConstraints = false;
        tf.font = [NSFont systemFontOfSize:13.];
        tf.lineBreakMode = NSLineBreakByTruncatingTail;
        [cell addSubview:tf];
        cell.textField = tf;
        [NSLayoutConstraint activateConstraints:@[
            [tf.leadingAnchor constraintEqualToAnchor:cell.leadingAnchor constant:10.],
            [tf.trailingAnchor constraintEqualToAnchor:cell.trailingAnchor constant:-10.],
            [tf.centerYAnchor constraintEqualToAnchor:cell.centerYAnchor],
        ]];
    }
    cell.textField.stringValue = [NSString stringWithUTF8StdString:tool->m_Title] ?: @"";
    return cell;
}

- (void)tableViewSelectionDidChange:(NSNotification *) [[maybe_unused]] _notification
{
    const NSInteger row = self.toolsTable.selectedRow;
    self.anySelected = row >= 0 && row < static_cast<NSInteger>(m_Tools.size());
    self.emptyLabel.hidden = !m_Tools.empty();
    [self updateControlsEnabled];
    if( self.anySelected )
        [self fillFields];
    else
        [self clearFields];
}

- (void)fillFields
{
    const auto t = self.selectedTool;
    if( !t )
        return;
    self.toolTitle.stringValue = [NSString stringWithUTF8StdString:t->m_Title] ?: @"";
    self.toolPath.stringValue = [NSString stringWithUTF8StdString:t->m_ExecutablePath] ?: @"";
    self.toolParameters.stringValue = [NSString stringWithUTF8StdString:t->m_Parameters] ?: @"";
    [self.toolStartupMode selectItemWithTag:static_cast<NSInteger>(t->m_StartupMode)];
}

- (void)clearFields
{
    self.toolTitle.stringValue = @"";
    self.toolPath.stringValue = @"";
    self.toolParameters.stringValue = @"";
    [self.toolStartupMode selectItemWithTag:static_cast<NSInteger>(ExternalTool::StartupMode::Automatic)];
}

- (std::shared_ptr<const ExternalTool>)selectedTool
{
    const NSInteger row = self.toolsTable.selectedRow;
    return (row >= 0 && row < static_cast<NSInteger>(m_Tools.size())) ? m_Tools[row] : nullptr;
}

- (void)commitToolChanges:(const ExternalTool &)_et
{
    const NSInteger row = self.toolsTable.selectedRow;
    if( row < 0 || row >= static_cast<NSInteger>(m_Tools.size()) )
        return;
    m_ToolsStorage().ReplaceTool(_et, row);
}

- (void)onToolTitleChanged:(id) [[maybe_unused]] _sender
{
    if( const auto t = self.selectedTool ) {
        const std::string value = self.toolTitle.stringValue.UTF8String ?: "";
        if( t->m_Title != value ) {
            ExternalTool changed_tool = *t;
            changed_tool.m_Title = value;
            [self commitToolChanges:changed_tool];
        }
    }
}

- (void)onToolPathChanged:(id) [[maybe_unused]] _sender
{
    if( const auto t = self.selectedTool ) {
        const std::string value = self.toolPath.stringValue.UTF8String ?: "";
        if( t->m_ExecutablePath != value ) {
            ExternalTool changed_tool = *t;
            changed_tool.m_ExecutablePath = value;
            [self commitToolChanges:changed_tool];
        }
    }
}

- (void)onToolParametersChanged:(id) [[maybe_unused]] _sender
{
    if( const auto t = self.selectedTool ) {
        const std::string value = self.toolParameters.stringValue.UTF8String ?: "";
        if( t->m_Parameters != value ) {
            ExternalTool changed_tool = *t;
            changed_tool.m_Parameters = value;
            [self commitToolChanges:changed_tool];

            const auto parsed = nc::panel::ExternalToolsParametersParser::Parse(changed_tool.m_Parameters);
            if( !parsed ) {
                NSHelpManager *const help_manager = [NSHelpManager sharedHelpManager];
                [help_manager setContextHelp:[[NSAttributedString alloc]
                                                 initWithString:[NSString stringWithUTF8StdString:parsed.error()]]
                                   forObject:self.toolParameters];
                [help_manager showContextHelpForObject:self.toolParameters locationHint:NSEvent.mouseLocation];
                [help_manager removeContextHelpForObject:self.toolParameters];
            }
        }
    }
}

- (void)onPlusMinusButton:(id) [[maybe_unused]] _sender
{
    const NSInteger segment = self.toolsAddRemove.selectedSegment;
    if( segment == 0 ) {
        ExternalTool new_tool;
        new_tool.m_UUID = nc::base::UUID::Generate();
        new_tool.m_Title = m_ToolsStorage().NewTitle();
        m_ToolsStorage().InsertTool(new_tool);
        __weak PreferencesWindowToolsTab *weak_self = self;
        dispatch_to_main_queue_after(10ms, [weak_self] {
            PreferencesWindowToolsTab *const strong_self = weak_self;
            if( !strong_self )
                return;
            if( const NSInteger rows = strong_self.toolsTable.numberOfRows; rows > 0 ) {
                const NSInteger new_row = rows - 1;
                [strong_self.toolsTable selectRowIndexes:[NSIndexSet indexSetWithIndex:new_row]
                                    byExtendingSelection:false];
                [strong_self.toolsTable scrollRowToVisible:new_row];
                [strong_self.view.window makeFirstResponder:strong_self.toolTitle];
            }
        });
    }
    else if( segment == 1 ) {
        const NSInteger row = self.toolsTable.selectedRow;
        if( row < 0 || row >= static_cast<NSInteger>(m_Tools.size()) )
            return;
        if( AskUserToDeleteTool() )
            m_ToolsStorage().RemoveTool(row);
    }
}

- (void)onAddParameter:(id) [[maybe_unused]] _sender
{
    const NSRect rect = self.addParameterButton.bounds;
    [self.parametersMenu popUpMenuPositioningItem:nil
                                       atLocation:NSMakePoint(NSMinX(rect), NSMaxY(rect) + 4.0)
                                           inView:self.addParameterButton];
}

- (void)onAddParametersMenuItemClicked:(id)_sender
{
    if( auto t = nc::objc_cast<NSMenuItem>(_sender) )
        if( auto s = nc::objc_cast<NSString>(t.representedObject) )
            [self insertStringIntoParameters:s];
}

- (void)onStartupModeChanged:(id) [[maybe_unused]] _sender
{
    if( const auto t = self.selectedTool ) {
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
    NSString *current_parameters = self.toolParameters.stringValue ?: @"";
    if( self.toolParameters.currentEditor ) {
        const NSRange range = self.toolParameters.currentEditor.selectedRange;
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
                                              selector:@selector(setNewTitleString:)
                                                object:self.toolTitle.stringValue];
    self.toolTitle.stringValue = _str;
    [self onToolTitleChanged:self.toolTitle];
}

- (void)onSetApplicationPathButtonClicked:(id) [[maybe_unused]] _sender
{
    const auto selected = self.selectedTool;
    if( !selected )
        return;

    NSOpenPanel *const panel = [NSOpenPanel openPanel];
    panel.resolvesAliases = false;
    panel.canChooseDirectories = true;
    panel.canChooseFiles = true;
    panel.allowsMultipleSelection = false;
    panel.showsHiddenFiles = true;
    panel.treatsFilePackagesAsDirectories = true;

    if( !selected->m_ExecutablePath.empty() )
        if( NSURL *const u = [NSURL fileURLWithPath:[NSString stringWithUTF8StdString:selected->m_ExecutablePath]] )
            panel.directoryURL = u;

    if( [panel runModal] == NSModalResponseOK )
        if( NSString *const chosen_path = panel.URL.path ) {
            [self setNewPathString:chosen_path];

            __weak PreferencesWindowToolsTab *weak_self = self;
            dispatch_to_main_queue_after(1ms, [weak_self, chosen_path] {
                PreferencesWindowToolsTab *const strong_self = weak_self;
                if( !strong_self )
                    return;
                if( const auto t = strong_self.selectedTool )
                    if( t->m_Title.empty() )
                        if( NSString *const name = [NSFileManager.defaultManager displayNameAtPath:chosen_path] )
                            [strong_self setNewTitleString:name];
            });
        }
}

- (NSDragOperation)tableView:(NSTableView *) [[maybe_unused]] _table_view
                validateDrop:(id<NSDraggingInfo>) [[maybe_unused]] _info
                 proposedRow:(NSInteger) [[maybe_unused]] _row
       proposedDropOperation:(NSTableViewDropOperation)_operation
{
    return _operation == NSTableViewDropOn ? NSDragOperationNone : NSDragOperationMove;
}

- (nullable id<NSPasteboardWriting>)tableView:(NSTableView *) [[maybe_unused]] _table_view
                       pasteboardWriterForRow:(NSInteger)_row
{
    NSData *const data = [NSKeyedArchiver archivedDataWithRootObject:@(_row) requiringSecureCoding:true error:nil];
    if( !data )
        return nil;
    NSPasteboardItem *const pbitem = [[NSPasteboardItem alloc] init];
    [pbitem setData:data forType:g_MyPrivateTableViewDataType];
    return pbitem;
}

- (BOOL)tableView:(NSTableView *) [[maybe_unused]] _table_view
       acceptDrop:(id<NSDraggingInfo>)_info
              row:(NSInteger)_drag_to
    dropOperation:(NSTableViewDropOperation) [[maybe_unused]] _operation
{
    NSData *const data = [_info.draggingPasteboard dataForType:g_MyPrivateTableViewDataType];
    if( !data )
        return false;
    NSNumber *const ind = [NSKeyedUnarchiver unarchivedObjectOfClass:NSNumber.class fromData:data error:nil];
    if( !ind )
        return false;

    const NSInteger count = static_cast<NSInteger>(m_Tools.size());
    const NSInteger drag_from = ind.integerValue;
    if( drag_from < 0 || drag_from >= count )
        return false;

    if( _drag_to == drag_from ||    // same index, above
        _drag_to == drag_from + 1 ) // same index, below
        return false;

    const bool selected = [self.toolsTable isRowSelected:drag_from];

    NSInteger target = _drag_to;
    if( drag_from < target )
        target--;
    target = std::clamp<NSInteger>(target, 0, count - 1);

    m_ToolsStorage().MoveTool(drag_from, target);

    if( selected ) {
        [self.toolsTable selectRowIndexes:[NSIndexSet indexSetWithIndex:target] byExtendingSelection:false];
    }

    return true;
}

- (bool)haveCommandLineTools
{
    return !nc::base::AmISandboxed();
}

@end
