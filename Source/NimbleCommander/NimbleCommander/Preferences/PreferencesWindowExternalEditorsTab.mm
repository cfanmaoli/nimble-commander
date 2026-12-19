// Copyright (C) 2014-2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#include <NimbleCommander/States/FilePanels/ExternalEditorInfo.h>
#include "PreferencesWindowExternalEditorsTabNewEditorSheet.h"
#include "PreferencesWindowExternalEditorsTab.h"
#include "SettingsModernUI.h"
#include <Utility/StringExtras.h>
#include <Base/debug.h>
#include <algorithm>

static NSString *const g_TableViewDataType =
    @"com.magnumbytes.nc.pref.PreferencesWindowExternalEditorsTabPrivateTableViewDataType";

static const NSUserInterfaceItemIdentifier g_NameColumnID = @"editor.name";
static const NSUserInterfaceItemIdentifier g_MaskColumnID = @"editor.mask";

static bool AskUserToDeleteEditor()
{
    return NCSettingsConfirmDestructive(
        NSLocalizedString(@"Are you sure you want to remove this editor?",
                          "Asking the user for confirmation on deleting the external editor - message"),
        NSLocalizedString(@"This operation is not reversible.",
                          "Asking the user for confirmation on deleting the external editor - informative text"));
}

@interface PreferencesWindowExternalEditorsTab ()

@property(nonatomic) NSTableView *tableView;
@property(nonatomic) NSSegmentedControl *addRemove;
@property(nonatomic) NSTextField *emptyLabel;

@end

@implementation PreferencesWindowExternalEditorsTab {
    NSMutableArray<ExternalEditorInfo *> *m_Editors;
    ExternalEditorsStorage *m_ExternalEditorsStorage;
    bool m_ResizingColumns;
}

@synthesize tableView;
@synthesize addRemove;
@synthesize emptyLabel;

- (instancetype)initWithEditorsStorage:(ExternalEditorsStorage &)_storage
{
    self = [super initWithNibName:nil bundle:nil];
    if( self ) {
        m_ExternalEditorsStorage = &_storage;
        const auto v = m_ExternalEditorsStorage->AllExternalEditors();
        m_Editors = [NSMutableArray new];
        for( const auto &i : v ) {
            ExternalEditorInfo *const ed = [ExternalEditorInfo new];
            ed.name = [NSString stringWithUTF8StdString:i->Name()];
            ed.path = [NSString stringWithUTF8StdString:i->Path()];
            ed.arguments = [NSString stringWithUTF8StdString:i->Arguments()];
            ed.mask = [NSString stringWithUTF8StdString:i->Mask()];
            ed.only_files = i->OnlyFiles();
            ed.max_size = i->MaxFileSize();
            ed.terminal = i->OpenInTerminal();
            [m_Editors addObject:ed];
        }
    }
    return self;
}

- (void)loadView
{
    NSTableView *const table = [[NSTableView alloc] initWithFrame:NSZeroRect];
    table.style = NSTableViewStylePlain;
    table.backgroundColor = NSColor.clearColor;
    table.usesAlternatingRowBackgroundColors = true;
    table.allowsMultipleSelection = false;
    table.allowsColumnReordering = false;
    table.allowsTypeSelect = false;
    table.columnAutoresizingStyle = NSTableViewLastColumnOnlyAutoresizingStyle;
    table.gridStyleMask = NSTableViewSolidVerticalGridLineMask;
    table.rowHeight = 26.;
    table.intercellSpacing = NSMakeSize(0., 1.);
    table.target = self;
    table.doubleAction = @selector(onTableDoubleClick:);
    [table registerForDraggedTypes:@[g_TableViewDataType]];

    NSTableColumn *const name_col = [[NSTableColumn alloc] initWithIdentifier:g_NameColumnID];
    name_col.title = NSLocalizedStringFromTable(@"External editor", @"Preferences", "");
    name_col.width = 240.;
    name_col.minWidth = 120.;
    name_col.maxWidth = 600.;
    name_col.resizingMask = NSTableColumnUserResizingMask | NSTableColumnAutoresizingMask;
    [table addTableColumn:name_col];

    NSTableColumn *const mask_col = [[NSTableColumn alloc] initWithIdentifier:g_MaskColumnID];
    mask_col.title = NSLocalizedStringFromTable(@"File mask", @"Preferences", "");
    mask_col.width = 360.;
    mask_col.minWidth = 100.;
    mask_col.maxWidth = 10000.;
    // Never allow dragging the trailing edge of the last column inward into dead space.
    mask_col.resizingMask = NSTableColumnAutoresizingMask;
    [table addTableColumn:mask_col];

    self.tableView = table;
    table.dataSource = self;
    table.delegate = self;

    NCSettingsTableScrollView *const scroll = [[NCSettingsTableScrollView alloc] initWithDocumentView:table];

    NSImage *const add_img = [NSImage imageWithSystemSymbolName:@"plus" accessibilityDescription:@"Add"]
                                 ?: [NSImage imageNamed:NSImageNameAddTemplate];
    NSImage *const remove_img = [NSImage imageWithSystemSymbolName:@"minus" accessibilityDescription:@"Remove"]
                                    ?: [NSImage imageNamed:NSImageNameRemoveTemplate];
    NSSegmentedControl *const seg = [NSSegmentedControl segmentedControlWithImages:@[add_img, remove_img]
                                                                      trackingMode:NSSegmentSwitchTrackingMomentary
                                                                            target:self
                                                                            action:@selector(onPlusMinus:)];
    seg.translatesAutoresizingMaskIntoConstraints = false;
    seg.segmentStyle = NSSegmentStyleSmallSquare;
    [seg setWidth:26. forSegment:0];
    [seg setWidth:26. forSegment:1];
    self.addRemove = seg;

    NCSettingsCaptionLabel *const caption = [NCSettingsCaptionLabel
        captionWithText:NSLocalizedStringFromTable(@"When choosing an editor to start, editors are checked in order of "
                                                   @"appearance in this list.",
                                                   @"Preferences",
                                                   "")];
    caption.alignment = NSTextAlignmentRight;
    [caption setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow
                                      forOrientation:NSLayoutConstraintOrientationHorizontal];

    NCSettingsPageHeaderView *const header = [[NCSettingsPageHeaderView alloc] initWithFrame:NSZeroRect];
    header.translatesAutoresizingMaskIntoConstraints = false;
    [header setTitle:NSLocalizedStringFromTable(@"Editors", @"Preferences", "Editors pane header title")
            subtitle:NSLocalizedStringFromTable(@"Configure external editors and file mask matching order.",
                                                @"Preferences",
                                                "Editors pane header subtitle")];

    NSTextField *const empty_label = [NSTextField
        labelWithString:NSLocalizedStringFromTable(@"No External Editors", @"Preferences", "Empty state label")];
    empty_label.translatesAutoresizingMaskIntoConstraints = false;
    empty_label.font = [NSFont systemFontOfSize:13.];
    empty_label.textColor = NSColor.secondaryLabelColor;
    empty_label.alignment = NSTextAlignmentCenter;
    empty_label.identifier = @"NCSettingsEmptyStateLabel";
    empty_label.hidden = true;
    self.emptyLabel = empty_label;

    NSView *const root = [[NSView alloc] initWithFrame:NSMakeRect(0., 0., 680., 420.)];
    [root addSubview:header];
    [root addSubview:scroll];
    [root addSubview:empty_label];
    [root addSubview:seg];
    [root addSubview:caption];

    [NSLayoutConstraint activateConstraints:@[
        [header.leadingAnchor constraintEqualToAnchor:root.leadingAnchor],
        [header.trailingAnchor constraintEqualToAnchor:root.trailingAnchor],
        [header.topAnchor constraintEqualToAnchor:root.topAnchor],

        [scroll.leadingAnchor constraintEqualToAnchor:root.leadingAnchor],
        [scroll.trailingAnchor constraintEqualToAnchor:root.trailingAnchor],
        [scroll.topAnchor constraintEqualToAnchor:header.bottomAnchor constant:12.],
        [scroll.heightAnchor constraintGreaterThanOrEqualToConstant:200.],
        [scroll.bottomAnchor constraintLessThanOrEqualToAnchor:seg.topAnchor constant:-10.],
        [scroll.bottomAnchor constraintLessThanOrEqualToAnchor:caption.topAnchor constant:-8.],

        [empty_label.centerXAnchor constraintEqualToAnchor:scroll.centerXAnchor],
        [empty_label.centerYAnchor constraintEqualToAnchor:scroll.centerYAnchor],

        [seg.leadingAnchor constraintEqualToAnchor:scroll.leadingAnchor],
        [seg.bottomAnchor constraintLessThanOrEqualToAnchor:root.bottomAnchor],

        [caption.leadingAnchor constraintGreaterThanOrEqualToAnchor:seg.trailingAnchor constant:12.],
        [caption.trailingAnchor constraintEqualToAnchor:scroll.trailingAnchor],
        [caption.centerYAnchor constraintEqualToAnchor:seg.centerYAnchor],
        [caption.bottomAnchor constraintLessThanOrEqualToAnchor:root.bottomAnchor],
    ]];

    self.view = [[NCSettingsResponsiveContainerView alloc] initWithContentView:root
                                                                  minimumWidth:620.0
                                                                 minimumHeight:360.0
                                                                        insets:NSEdgeInsetsMake(10., 24., 20., 24.)];

    [self.tableView reloadData];
    [self.tableView sizeLastColumnToFit];
    [self updateRemoveButtonState];
}

- (void)viewDidLayout
{
    [super viewDidLayout];
    [self fitLastColumn];
}

- (void)fitLastColumn
{
    if( m_ResizingColumns || self.tableView == nil )
        return;
    m_ResizingColumns = true;
    [self.tableView sizeLastColumnToFit];
    m_ResizingColumns = false;
}

- (void)tableViewColumnDidResize:(NSNotification *) [[maybe_unused]] _notification
{
    [self fitLastColumn];
}

- (NSString *)identifier
{
    return NSStringFromClass(self.class);
}

- (NSImage *)toolbarItemImage
{
    return [NSImage imageNamed:@"preferences.toolbar.editors"];
}

- (NSString *)toolbarItemLabel
{
    return NSLocalizedStringFromTable(@"Editors", @"Preferences", "General preferences tab title");
}

- (void)persistEditors
{
    std::vector<std::shared_ptr<ExternalEditorStartupInfo>> eds;
    eds.reserve(m_Editors.count);
    for( ExternalEditorInfo *i in m_Editors )
        eds.emplace_back([i toStartupInfo]);
    m_ExternalEditorsStorage->SetExternalEditors(eds);
}

- (void)updateRemoveButtonState
{
    const NSInteger row = self.tableView.selectedRow;
    const bool has_selection = row >= 0 && row < static_cast<NSInteger>(m_Editors.count);
    [self.addRemove setEnabled:has_selection forSegment:1];
    self.emptyLabel.hidden = m_Editors.count > 0;
}

- (PreferencesWindowExternalEditorsTabNewEditorSheet *)createEditor
{
    PreferencesWindowExternalEditorsTabNewEditorSheet *const sheet =
        [PreferencesWindowExternalEditorsTabNewEditorSheet new];
    sheet.hasTerminal = !nc::base::AmISandboxed();
    return sheet;
}

- (void)onNewEditor:(id) [[maybe_unused]] _sender
{
    PreferencesWindowExternalEditorsTabNewEditorSheet *const sheet = [self createEditor];
    sheet.Info = [ExternalEditorInfo new];
    sheet.Info.mask = @"*";
    __weak PreferencesWindowExternalEditorsTab *weak_self = self;
    [sheet beginSheetForWindow:self.view.window
             completionHandler:^(NSModalResponse returnCode) {
               PreferencesWindowExternalEditorsTab *const strong_self = weak_self;
               if( !strong_self || returnCode != NSModalResponseOK )
                   return;
               [strong_self->m_Editors insertObject:sheet.Info atIndex:0];
               [strong_self persistEditors];
               [strong_self.tableView reloadData];
               [strong_self.tableView selectRowIndexes:[NSIndexSet indexSetWithIndex:0] byExtendingSelection:false];
               [strong_self updateRemoveButtonState];
             }];
}

- (void)onTableDoubleClick:(id) [[maybe_unused]] _sender
{
    const NSInteger row = self.tableView.clickedRow;
    if( row < 0 || row >= static_cast<NSInteger>(m_Editors.count) )
        return;

    ExternalEditorInfo *const item = m_Editors[row];
    PreferencesWindowExternalEditorsTabNewEditorSheet *const sheet = [self createEditor];
    sheet.Info = [item copy];
    __weak PreferencesWindowExternalEditorsTab *weak_self = self;
    [sheet beginSheetForWindow:self.view.window
             completionHandler:^(NSModalResponse returnCode) {
               PreferencesWindowExternalEditorsTab *const strong_self = weak_self;
               if( !strong_self || returnCode != NSModalResponseOK )
                   return;
               if( row < 0 || row >= static_cast<NSInteger>(strong_self->m_Editors.count) )
                   return;
               strong_self->m_Editors[row] = sheet.Info;
               [strong_self persistEditors];
               [strong_self.tableView reloadData];
               [strong_self.tableView selectRowIndexes:[NSIndexSet indexSetWithIndex:row] byExtendingSelection:false];
               [strong_self updateRemoveButtonState];
             }];
}

- (NSInteger)numberOfRowsInTableView:(NSTableView *) [[maybe_unused]] _table_view
{
    return static_cast<NSInteger>(m_Editors.count);
}

- (NSView *)tableView:(NSTableView *)_table_view viewForTableColumn:(NSTableColumn *)_table_column row:(NSInteger)_row
{
    if( _row < 0 || _row >= static_cast<NSInteger>(m_Editors.count) )
        return nil;

    ExternalEditorInfo *const info = m_Editors[_row];
    const bool is_mask = [_table_column.identifier isEqualToString:g_MaskColumnID];
    NSString *const text = is_mask ? (info.mask ?: @"") : (info.name ?: @"");

    NSTableCellView *cell = [_table_view makeViewWithIdentifier:_table_column.identifier owner:self];
    if( !cell ) {
        cell = [[NSTableCellView alloc] initWithFrame:NSZeroRect];
        cell.identifier = _table_column.identifier;
        NSTextField *const tf = [NSTextField labelWithString:@""];
        tf.translatesAutoresizingMaskIntoConstraints = false;
        tf.lineBreakMode = NSLineBreakByTruncatingTail;
        tf.font = is_mask ? [NSFont monospacedSystemFontOfSize:13. weight:NSFontWeightRegular]
                          : [NSFont systemFontOfSize:13.];
        tf.textColor = is_mask ? NSColor.secondaryLabelColor : NSColor.labelColor;
        [cell addSubview:tf];
        cell.textField = tf;
        [NSLayoutConstraint activateConstraints:@[
            [tf.leadingAnchor constraintEqualToAnchor:cell.leadingAnchor constant:10.],
            [tf.trailingAnchor constraintEqualToAnchor:cell.trailingAnchor constant:-10.],
            [tf.centerYAnchor constraintEqualToAnchor:cell.centerYAnchor],
        ]];
    }
    cell.textField.stringValue = text;
    return cell;
}

- (void)tableViewSelectionDidChange:(NSNotification *) [[maybe_unused]] _notification
{
    [self updateRemoveButtonState];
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
    [pbitem setData:data forType:g_TableViewDataType];
    return pbitem;
}

- (BOOL)tableView:(NSTableView *) [[maybe_unused]] _table_view
       acceptDrop:(id<NSDraggingInfo>)_info
              row:(NSInteger)_drag_to
    dropOperation:(NSTableViewDropOperation) [[maybe_unused]] _operation
{
    NSData *const data = [_info.draggingPasteboard dataForType:g_TableViewDataType];
    if( !data )
        return false;
    NSNumber *const ind = [NSKeyedUnarchiver unarchivedObjectOfClass:NSNumber.class fromData:data error:nil];
    if( !ind )
        return false;

    const NSInteger count = static_cast<NSInteger>(m_Editors.count);
    const NSInteger drag_from = ind.integerValue;
    if( drag_from < 0 || drag_from >= count )
        return false;

    if( _drag_to == drag_from ||    // same index, above
        _drag_to == drag_from + 1 ) // same index, below
        return false;

    NSInteger target = _drag_to;
    if( drag_from < target )
        target--;
    target = std::clamp<NSInteger>(target, 0, count - 1);

    ExternalEditorInfo *const item = m_Editors[drag_from];
    [m_Editors removeObjectAtIndex:drag_from];
    [m_Editors insertObject:item atIndex:target];
    [self persistEditors];
    [self.tableView reloadData];
    [self.tableView selectRowIndexes:[NSIndexSet indexSetWithIndex:target] byExtendingSelection:false];
    [self updateRemoveButtonState];
    return true;
}

- (void)onPlusMinus:(id)_sender
{
    const NSInteger segment = self.addRemove.selectedSegment;
    if( segment == 0 ) {
        [self onNewEditor:_sender];
    }
    else if( segment == 1 ) {
        const NSInteger row = self.tableView.selectedRow;
        if( row < 0 || row >= static_cast<NSInteger>(m_Editors.count) )
            return;
        if( AskUserToDeleteEditor() ) {
            [m_Editors removeObjectAtIndex:row];
            [self persistEditors];
            [self.tableView reloadData];
            if( m_Editors.count > 0 ) {
                const NSInteger next_row = std::min<NSInteger>(row, static_cast<NSInteger>(m_Editors.count) - 1);
                [self.tableView selectRowIndexes:[NSIndexSet indexSetWithIndex:next_row] byExtendingSelection:false];
            }
            [self updateRemoveButtonState];
        }
    }
}

@end
