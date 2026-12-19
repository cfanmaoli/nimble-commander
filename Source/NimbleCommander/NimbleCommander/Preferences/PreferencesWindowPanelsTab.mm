// Copyright (C) 2013-2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#include "PreferencesWindowPanelsTab.h"
#include "PreferencesWindowPanelsTabOperationsConcurrencySheet.h"
#include "SettingsConfigBinder.h"
#include "SettingsModernUI.h"
#include <Base/dispatch_cpp.h>
#include <CUI/Alert.h>
#include <Config/Config.h>
#include <NimbleCommander/Bootstrap/AppDelegate.h>
#include <NimbleCommander/Bootstrap/Config.h>
#include <NimbleCommander/States/FilePanels/PanelViewLayoutSupport.h>
#include <Panel/TagsStorage.h>
#include <Panel/UI/TagsPresentation.h>
#include <Utility/ByteCountFormatter.h>
#include <Utility/ObjCpp.h>
#include <Utility/StringExtras.h>
#include <algorithm>
#include <fmt/format.h>
#include <fmt/ranges.h>
#include <ranges>

using namespace nc::panel;

namespace {

constexpr auto g_LayoutColumnsDDType = @"com.magnumbytes.nc.pref.PreferencesWindowPanelsTabPrivateTableViewDataColumns";
constexpr auto g_TagsDDType = @"com.magnumbytes.nc.pref.PreferencesWindowPanelsTabPrivateTableViewTagRows";

NSString *Loc(NSString *_key, [[maybe_unused]] const char *_comment)
{
    return NSLocalizedStringFromTable(_key, @"Preferences", _comment);
}

void AddTaggedItem(NSPopUpButton *_popup, NSString *_title, NSInteger _tag)
{
    [_popup addItemWithTitle:_title];
    _popup.lastItem.tag = _tag;
}

NSPopUpButton *MakePopUp(CGFloat _min_width)
{
    NSPopUpButton *const popup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    popup.translatesAutoresizingMaskIntoConstraints = NO;
    [popup.widthAnchor constraintGreaterThanOrEqualToConstant:_min_width].active = YES;
    return popup;
}

NSTextField *MakeTextField(CGFloat _width, NSString *_placeholder)
{
    NSTextField *const tf = [[NSTextField alloc] initWithFrame:NSZeroRect];
    tf.translatesAutoresizingMaskIntoConstraints = NO;
    tf.bezelStyle = NSTextFieldRoundedBezel;
    tf.usesSingleLineMode = YES;
    tf.placeholderString = _placeholder ?: @"";
    [tf.widthAnchor constraintEqualToConstant:_width].active = YES;
    return tf;
}

NSSegmentedControl *MakeIconScaleControl(id _target, SEL _action)
{
    NSSegmentedControl *const seg = [NSSegmentedControl segmentedControlWithLabels:@[
        Loc(@"None", "Panel layouts: no icons"),
        @"1×",
        @"2×",
    ]
                                                                      trackingMode:NSSegmentSwitchTrackingSelectOne
                                                                            target:_target
                                                                            action:_action];
    seg.translatesAutoresizingMaskIntoConstraints = NO;
    return seg;
}

NSString *PanelListColumnTypeToString(PanelListViewColumns _c)
{
    switch( _c ) {
        case PanelListViewColumns::Filename:
            return NSLocalizedString(@"__PANELVIEW_LIST_COLUMN_TITLE_NAME", "");
        case PanelListViewColumns::Extension:
            return NSLocalizedString(@"__PANELVIEW_LIST_COLUMN_TITLE_EXTENSION", "");
        case PanelListViewColumns::Size:
            return NSLocalizedString(@"__PANELVIEW_LIST_COLUMN_TITLE_SIZE", "");
        case PanelListViewColumns::DateCreated:
            return NSLocalizedString(@"__PANELVIEW_LIST_COLUMN_TITLE_DATE_CREATED", "");
        case PanelListViewColumns::DateAdded:
            return NSLocalizedString(@"__PANELVIEW_LIST_COLUMN_TITLE_DATE_ADDED", "");
        case PanelListViewColumns::DateModified:
            return NSLocalizedString(@"__PANELVIEW_LIST_COLUMN_TITLE_DATE_MODIFIED", "");
        case PanelListViewColumns::DateAccessed:
            return NSLocalizedString(@"__PANELVIEW_LIST_COLUMN_TITLE_DATE_ACCESSED", "");
        case PanelListViewColumns::Tags:
            return NSLocalizedString(@"__PANELVIEW_LIST_COLUMN_TITLE_TAGS", "");
        default:
            return @"";
    }
}

NSMenu *BuildTagColorMenu()
{
    using Color = nc::utility::Tags::Color;
    [[clang::no_destroy]] static const std::pair<Color, NSString *> items[] = {
        {Color::None, NSLocalizedString(@"No Colour", "")},
        {Color::Red, NSLocalizedString(@"Red", "")},
        {Color::Orange, NSLocalizedString(@"Orange", "")},
        {Color::Yellow, NSLocalizedString(@"Yellow", "")},
        {Color::Green, NSLocalizedString(@"Green", "")},
        {Color::Blue, NSLocalizedString(@"Blue", "")},
        {Color::Purple, NSLocalizedString(@"Purple", "")},
        {Color::Gray, NSLocalizedString(@"Gray", "")}};
    NSMenu *const menu = [[NSMenu alloc] init];
    for( const auto &item : items ) {
        NSMenuItem *const it = [[NSMenuItem alloc] initWithTitle:item.second action:nil keyEquivalent:@""];
        it.image = TagsMenuDisplay::Images().at(std::to_underlying(item.first));
        it.tag = std::to_underlying(item.first);
        [menu addItem:it];
    }
    return menu;
}

} // namespace

// ============================================================================
// Page 1: File Panels -> Behaviour
// ============================================================================

@interface NCSettingsPanelsBehaviourController : NSViewController <PreferencesViewControllerProtocol>
@end

@implementation NCSettingsPanelsBehaviourController {
    NCSettingsBindBag *m_Bindings;
}

- (instancetype)init
{
    return [super initWithNibName:nil bundle:nil];
}

- (void)dealloc
{
    [m_Bindings unbindAll];
}

- (NSString *)identifier
{
    return @"PanelsBehaviour";
}

- (NSImage *)toolbarItemImage
{
    return [NSImage imageNamed:@"preferences.toolbar.panels"];
}

- (NSString *)toolbarItemLabel
{
    return Loc(@"Behaviour", "Panels preferences: Behaviour page title");
}

- (void)loadView
{
    m_Bindings = [[NCSettingsBindBag alloc] initWithConfig:GlobalConfig()];
    NCSettingsFormView *const form = [[NCSettingsFormView alloc] initWithInitialWidth:560.0];

    // Section 1: Initial Window
    NSSwitch *const restore_switch = [[NSSwitch alloc] initWithFrame:NSZeroRect];
    [m_Bindings bindSwitch:restore_switch toBoolKey:"filePanel.general.restoreLastWindowState"];

    NSTextField *const left_path = MakeTextField(230.0, @"~");
    [m_Bindings bindTextField:left_path toStringKey:"filePanel.general.initialLeftPanelPath" continuous:true];

    NSTextField *const right_path = MakeTextField(230.0, @"~");
    [m_Bindings bindTextField:right_path toStringKey:"filePanel.general.initialRightPanelPath" continuous:true];

    NCSettingsCard *const startup_card = [[NCSettingsCard alloc] initWithFrame:NSZeroRect];
    [startup_card addRows:@[
        [NCSettingsRow rowWithTitle:Loc(@"Restore last state", "Panels preferences: restore last state")
                           subtitle:nil
                       trailingView:restore_switch],
        [NCSettingsRow rowWithTitle:Loc(@"Default left panel path", "Panels preferences: default left path")
                           subtitle:nil
                       trailingView:left_path],
        [NCSettingsRow rowWithTitle:Loc(@"Default right panel path", "Panels preferences: default right path")
                           subtitle:nil
                       trailingView:right_path],
    ]];
    [form addSectionWithTitle:Loc(@"Initial window", "Panels preferences: initial window section")
                         card:startup_card
                       footer:nil];

    // Section 2: File Operations
    NSPopUpButton *const verify_popup = MakePopUp(160.0);
    AddTaggedItem(verify_popup, Loc(@"Always", "Panels preferences: verify checksum always"), 2);
    AddTaggedItem(verify_popup, Loc(@"When moving", "Panels preferences: verify checksum when moving"), 1);
    AddTaggedItem(verify_popup, Loc(@"Never", "Panels preferences: verify checksum never"), 0);
    [m_Bindings bindPopUp:verify_popup toIntTagKey:"filePanel.operations.defaultChecksumVerification"];

    NSPopUpButton *const concurrency_popup = MakePopUp(70.0);
    for( NSInteger n : {1, 2, 3, 4, 5, 10} )
        AddTaggedItem(concurrency_popup, [NSString stringWithFormat:@"%ld", static_cast<long>(n)], n);
    [m_Bindings bindPopUp:concurrency_popup toIntTagKey:"filePanel.operations.concurrencyPerWindow"];

    NSButton *const choose_ops_btn =
        [NSButton buttonWithTitle:Loc(@"Choose operations…", "Panels preferences: choose concurrency operations button")
                           target:self
                           action:@selector(onChooseOperationsConcurrency:)];

    NSStackView *const concurrency_group = [NSStackView stackViewWithViews:@[concurrency_popup, choose_ops_btn]];
    concurrency_group.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    concurrency_group.alignment = NSLayoutAttributeCenterY;
    concurrency_group.spacing = 8.0;

    NSSwitch *const drag_folders_switch = [[NSSwitch alloc] initWithFrame:NSZeroRect];
    [m_Bindings bindSwitch:drag_folders_switch toBoolKey:"filePanel.general.allowDraggingIntoFolders"];

    NSSwitch *const ignore_dirs_switch = [[NSSwitch alloc] initWithFrame:NSZeroRect];
    [m_Bindings bindSwitch:ignore_dirs_switch toBoolKey:"filePanel.general.ignoreDirectoriesOnSelectionWithMask"];

    NSSwitch *const deselect_switch = [[NSSwitch alloc] initWithFrame:NSZeroRect];
    [m_Bindings bindSwitch:deselect_switch toBoolKey:"filePanel.general.deselectItemsAfterFileOperations"];

    NCSettingsCard *const ops_card = [[NCSettingsCard alloc] initWithFrame:NSZeroRect];
    [ops_card addRows:@[
        [NCSettingsRow rowWithTitle:Loc(@"Verify copied files", "Panels preferences: verify copied files")
                           subtitle:nil
                       trailingView:verify_popup],
        [NCSettingsRow
            rowWithTitle:Loc(@"Simultaneous file operations per window", "Panels preferences: concurrency limit")
                subtitle:nil
            trailingView:concurrency_group],
        [NCSettingsRow rowWithTitle:Loc(@"Allow dragging and dropping into folders",
                                        "Panels preferences: drag and drop into folders")
                           subtitle:nil
                       trailingView:drag_folders_switch],
        [NCSettingsRow rowWithTitle:Loc(@"Ignore directories when selecting by mask",
                                        "Panels preferences: ignore dirs on mask selection")
                           subtitle:nil
                       trailingView:ignore_dirs_switch],
        [NCSettingsRow rowWithTitle:Loc(@"Deselect items after file operations",
                                        "Panels preferences: deselect items after file operations")
                           subtitle:nil
                       trailingView:deselect_switch],
    ]];
    [form addSectionWithTitle:Loc(@"File Operations", "Panels preferences: file operations section")
                         card:ops_card
                       footer:nil];

    // Section 3: Notifications
    NSSwitch *const show_active_switch = [[NSSwitch alloc] initWithFrame:NSZeroRect];
    [m_Bindings bindSwitch:show_active_switch toBoolKey:"general.notifications.showWhenActive"];

    NSPopUpButton *const min_time_popup = MakePopUp(150.0);
    AddTaggedItem(min_time_popup, Loc(@"None", "Panels preferences: notifications min time none"), 0);
    AddTaggedItem(min_time_popup, Loc(@"5 seconds", "Panels preferences: notifications min time"), 5);
    AddTaggedItem(min_time_popup, Loc(@"10 seconds", "Panels preferences: notifications min time"), 10);
    AddTaggedItem(min_time_popup, Loc(@"30 seconds", "Panels preferences: notifications min time"), 30);
    AddTaggedItem(min_time_popup, Loc(@"1 minute", "Panels preferences: notifications min time"), 60);
    AddTaggedItem(min_time_popup, Loc(@"5 minutes", "Panels preferences: notifications min time"), 300);
    AddTaggedItem(min_time_popup, Loc(@"10 minutes", "Panels preferences: notifications min time"), 600);
    AddTaggedItem(min_time_popup, Loc(@"30 minutes", "Panels preferences: notifications min time"), 1800);
    [m_Bindings bindPopUp:min_time_popup toIntTagKey:"general.notifications.minElapsedOperationTime"];

    NCSettingsCard *const notif_card = [[NCSettingsCard alloc] initWithFrame:NSZeroRect];
    [notif_card addRows:@[
        [NCSettingsRow rowWithTitle:Loc(@"Show when NC is active", "Panels preferences: show notification when active")
                           subtitle:nil
                       trailingView:show_active_switch],
        [NCSettingsRow rowWithTitle:Loc(@"Minimum operation time", "Panels preferences: minimum operation time")
                           subtitle:nil
                       trailingView:min_time_popup],
    ]];
    [form addSectionWithTitle:Loc(@"Notifications", "Panels preferences: notifications section")
                         card:notif_card
                       footer:nil];

    self.view = form;
}

- (void)onChooseOperationsConcurrency:(id) [[maybe_unused]] _sender
{
    constexpr auto path = "filePanel.operations.concurrencyPerWindowDoesntApplyTo";
    const auto orig_list = GlobalConfig().GetString(path);
    PreferencesWindowPanelsTabOperationsConcurrencySheet *const sheet =
        [[PreferencesWindowPanelsTabOperationsConcurrencySheet alloc] initWithConcurrencyExclusionList:orig_list];
    [sheet beginSheetForWindow:self.view.window
             completionHandler:^(NSModalResponse rc) {
               if( rc != NSModalResponseOK )
                   return;
               GlobalConfig().Set(path, sheet.exclusionList);
             }];
}

@end

// ============================================================================
// Page 2: File Panels -> Layouts
// ============================================================================

@interface NCSettingsPanelsLayoutsController : NSViewController <PreferencesViewControllerProtocol,
                                                                 NSTableViewDataSource,
                                                                 NSTableViewDelegate,
                                                                 NSTextFieldDelegate>
@end

@implementation NCSettingsPanelsLayoutsController {
    std::shared_ptr<PanelViewLayoutsStorage> m_LayoutsStorage;
    std::vector<std::pair<PanelListViewColumnsLayout::Column, bool>> m_LayoutListColumns;

    NCSettingsFormView *m_FormView;
    NSTableView *m_LayoutsTable;
    NSTextField *m_TitleField;
    NSPopUpButton *m_TypePopUp;
    NSView *m_DetailHost;

    // Brief controls
    NCSettingsCard *m_BriefCard;
    NSPopUpButton *m_BriefModePopUp;
    NSTextField *m_BriefFixedWidthField;
    NSTextField *m_BriefFixedAmountField;
    NSTextField *m_BriefDynMinField;
    NSTextField *m_BriefDynMaxField;
    NSSwitch *m_BriefDynEqualSwitch;
    NSSegmentedControl *m_BriefIconScale;

    // List controls
    NCSettingsCard *m_ListCard;
    NSTableView *m_ListColumnsTable;
    NSSegmentedControl *m_ListIconScale;

    // Gallery controls
    NCSettingsCard *m_GalleryCard;
    NSPopUpButton *m_GalleryTextLinesPopUp;
    NSSegmentedControl *m_GalleryIconScale;

    // Disabled notice
    NCSettingsCard *m_DisabledCard;

    bool m_SuppressCommit;
}

- (instancetype)initWithLayoutsStorage:(std::shared_ptr<PanelViewLayoutsStorage>)_storage
{
    self = [super initWithNibName:nil bundle:nil];
    if( self ) {
        m_LayoutsStorage = std::move(_storage);
        m_SuppressCommit = false;
    }
    return self;
}

- (NSString *)identifier
{
    return @"PanelsLayouts";
}

- (NSImage *)toolbarItemImage
{
    return [NSImage imageNamed:@"preferences.toolbar.panels"];
}

- (NSString *)toolbarItemLabel
{
    return Loc(@"Layout", "Panels preferences: Layout page title");
}

- (std::shared_ptr<const PanelViewLayout>)selectedLayout
{
    const auto row = m_LayoutsTable.selectedRow;
    if( row < 0 || !m_LayoutsStorage )
        return nullptr;
    return m_LayoutsStorage->GetLayout(static_cast<int>(row));
}

- (void)loadView
{
    m_FormView = [[NCSettingsFormView alloc] initWithInitialWidth:560.0];

    // Left: Layouts table
    m_LayoutsTable = [[NSTableView alloc] initWithFrame:NSZeroRect];
    m_LayoutsTable.headerView = nil;
    m_LayoutsTable.allowsEmptySelection = NO;
    m_LayoutsTable.allowsMultipleSelection = NO;
    m_LayoutsTable.rowHeight = 24.0;
    m_LayoutsTable.dataSource = self;
    m_LayoutsTable.delegate = self;
    NSTableColumn *const name_col = [[NSTableColumn alloc] initWithIdentifier:@"name"];
    name_col.resizingMask = NSTableColumnAutoresizingMask;
    [m_LayoutsTable addTableColumn:name_col];

    NCSettingsTableScrollView *const layouts_scroll =
        [[NCSettingsTableScrollView alloc] initWithDocumentView:m_LayoutsTable];
    [layouts_scroll.widthAnchor constraintEqualToConstant:155.0].active = YES;
    [layouts_scroll.heightAnchor constraintGreaterThanOrEqualToConstant:280.0].active = YES;

    // Right: Header card (Title + Layout Type) + dynamic detail card
    m_TitleField = MakeTextField(200.0, @"");
    m_TitleField.target = self;
    m_TitleField.action = @selector(onLayoutTitleChanged:);
    m_TitleField.delegate = self;

    m_TypePopUp = MakePopUp(160.0);
    AddTaggedItem(m_TypePopUp,
                  Loc(@"Brief", "Panels preferences: Brief layout"),
                  static_cast<NSInteger>(PanelViewLayout::Type::Brief));
    AddTaggedItem(m_TypePopUp,
                  Loc(@"List", "Panels preferences: List layout"),
                  static_cast<NSInteger>(PanelViewLayout::Type::List));
    AddTaggedItem(m_TypePopUp,
                  Loc(@"Gallery", "Panels preferences: Gallery layout"),
                  static_cast<NSInteger>(PanelViewLayout::Type::Gallery));
    AddTaggedItem(m_TypePopUp,
                  Loc(@"Disabled", "Panels preferences: Disabled layout"),
                  static_cast<NSInteger>(PanelViewLayout::Type::Disabled));
    m_TypePopUp.target = self;
    m_TypePopUp.action = @selector(onLayoutTypeChanged:);

    NCSettingsCard *const header_card = [[NCSettingsCard alloc] initWithFrame:NSZeroRect];
    [header_card addRows:@[
        [NCSettingsRow rowWithTitle:Loc(@"Title", "Panels preferences: layout title")
                           subtitle:nil
                       trailingView:m_TitleField],
        [NCSettingsRow rowWithTitle:Loc(@"Layout type", "Panels preferences: layout type")
                           subtitle:nil
                       trailingView:m_TypePopUp],
    ]];

    [self buildBriefCard];
    [self buildListCard];
    [self buildGalleryCard];
    [self buildDisabledCard];

    m_DetailHost = [[NSView alloc] initWithFrame:NSZeroRect];
    m_DetailHost.translatesAutoresizingMaskIntoConstraints = NO;

    NSStackView *const right_stack = [[NSStackView alloc] initWithFrame:NSZeroRect];
    right_stack.orientation = NSUserInterfaceLayoutOrientationVertical;
    right_stack.alignment = NSLayoutAttributeLeading;
    right_stack.spacing = 12.0;
    right_stack.translatesAutoresizingMaskIntoConstraints = NO;
    [right_stack addArrangedSubview:header_card];
    [right_stack addArrangedSubview:m_DetailHost];
    [NSLayoutConstraint activateConstraints:@[
        [header_card.widthAnchor constraintEqualToAnchor:right_stack.widthAnchor],
        [m_DetailHost.widthAnchor constraintEqualToAnchor:right_stack.widthAnchor],
    ]];

    NSStackView *const split_row = [[NSStackView alloc] initWithFrame:NSZeroRect];
    split_row.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    split_row.alignment = NSLayoutAttributeTop;
    split_row.spacing = 16.0;
    split_row.translatesAutoresizingMaskIntoConstraints = NO;
    [split_row addArrangedSubview:layouts_scroll];
    [split_row addArrangedSubview:right_stack];
    [right_stack setContentHuggingPriority:NSLayoutPriorityDefaultLow
                            forOrientation:NSLayoutConstraintOrientationHorizontal];
    [layouts_scroll.bottomAnchor constraintGreaterThanOrEqualToAnchor:right_stack.bottomAnchor].active = YES;

    NCSettingsSectionHeader *const header =
        [NCSettingsSectionHeader headerWithTitle:Loc(@"Layouts", "Panels preferences: layouts section title")];
    [m_FormView addFullWidthView:header topSpacing:0.0];
    [m_FormView addFullWidthView:split_row topSpacing:8.0];

    self.view = m_FormView;

    if( m_LayoutsStorage && m_LayoutsStorage->LayoutsCount() > 0 ) {
        [m_LayoutsTable selectRowIndexes:[NSIndexSet indexSetWithIndex:0] byExtendingSelection:NO];
        [self fillLayoutFields];
    }
}

- (void)buildBriefCard
{
    m_BriefModePopUp = MakePopUp(190.0);
    AddTaggedItem(m_BriefModePopUp,
                  Loc(@"Fixed column width", "Panels preferences: brief fixed width"),
                  static_cast<NSInteger>(PanelBriefViewColumnsLayout::Mode::FixedWidth));
    AddTaggedItem(m_BriefModePopUp,
                  Loc(@"Fixed columns amount", "Panels preferences: brief fixed amount"),
                  static_cast<NSInteger>(PanelBriefViewColumnsLayout::Mode::FixedAmount));
    AddTaggedItem(m_BriefModePopUp,
                  Loc(@"Dynamic columns width", "Panels preferences: brief dynamic width"),
                  static_cast<NSInteger>(PanelBriefViewColumnsLayout::Mode::DynamicWidth));
    m_BriefModePopUp.target = self;
    m_BriefModePopUp.action = @selector(onBriefModeChanged:);

    m_BriefFixedWidthField = MakeTextField(80.0, @"150");
    m_BriefFixedWidthField.target = self;
    m_BriefFixedWidthField.action = @selector(onLayoutBriefParamChanged:);
    m_BriefFixedWidthField.delegate = self;

    m_BriefFixedAmountField = MakeTextField(80.0, @"3");
    m_BriefFixedAmountField.target = self;
    m_BriefFixedAmountField.action = @selector(onLayoutBriefParamChanged:);
    m_BriefFixedAmountField.delegate = self;

    m_BriefDynMinField = MakeTextField(80.0, @"140");
    m_BriefDynMinField.target = self;
    m_BriefDynMinField.action = @selector(onLayoutBriefParamChanged:);
    m_BriefDynMinField.delegate = self;

    m_BriefDynMaxField = MakeTextField(80.0, @"250");
    m_BriefDynMaxField.target = self;
    m_BriefDynMaxField.action = @selector(onLayoutBriefParamChanged:);
    m_BriefDynMaxField.delegate = self;

    m_BriefDynEqualSwitch = [[NSSwitch alloc] initWithFrame:NSZeroRect];
    m_BriefDynEqualSwitch.target = self;
    m_BriefDynEqualSwitch.action = @selector(onLayoutBriefParamChanged:);

    m_BriefIconScale = MakeIconScaleControl(self, @selector(onLayoutBriefParamChanged:));

    m_BriefCard = [[NCSettingsCard alloc] initWithFrame:NSZeroRect];
    [m_BriefCard addRows:@[
        [NCSettingsRow rowWithTitle:Loc(@"Column sizing", "Panels preferences: brief column sizing mode")
                           subtitle:nil
                       trailingView:m_BriefModePopUp],
        [NCSettingsRow rowWithTitle:Loc(@"Width", "Panels preferences: brief fixed width")
                           subtitle:nil
                       trailingView:m_BriefFixedWidthField],
        [NCSettingsRow rowWithTitle:Loc(@"Amount", "Panels preferences: brief fixed amount")
                           subtitle:nil
                       trailingView:m_BriefFixedAmountField],
        [NCSettingsRow rowWithTitle:Loc(@"Minimum width", "Panels preferences: brief dynamic min width")
                           subtitle:nil
                       trailingView:m_BriefDynMinField],
        [NCSettingsRow rowWithTitle:Loc(@"Maximum width", "Panels preferences: brief dynamic max width")
                           subtitle:nil
                       trailingView:m_BriefDynMaxField],
        [NCSettingsRow rowWithTitle:Loc(@"Equalize widths", "Panels preferences: brief equalize widths")
                           subtitle:nil
                       trailingView:m_BriefDynEqualSwitch],
        [NCSettingsRow rowWithTitle:Loc(@"Icon Size", "Panels preferences: icon size")
                           subtitle:nil
                       trailingView:m_BriefIconScale],
    ]];
}

- (void)buildListCard
{
    m_ListColumnsTable = [[NSTableView alloc] initWithFrame:NSZeroRect];
    m_ListColumnsTable.allowsEmptySelection = YES;
    m_ListColumnsTable.allowsMultipleSelection = NO;
    m_ListColumnsTable.rowHeight = 22.0;
    m_ListColumnsTable.dataSource = self;
    m_ListColumnsTable.delegate = self;
    [m_ListColumnsTable registerForDraggedTypes:@[g_LayoutColumnsDDType]];

    NSTableColumn *const enabled_col = [[NSTableColumn alloc] initWithIdentifier:@"enabled"];
    enabled_col.title = Loc(@"Show", "Panels preferences: list column show header");
    enabled_col.width = 48.0;
    enabled_col.minWidth = 42.0;
    enabled_col.maxWidth = 60.0;
    [m_ListColumnsTable addTableColumn:enabled_col];

    NSTableColumn *const title_col = [[NSTableColumn alloc] initWithIdentifier:@"title"];
    title_col.title = Loc(@"Column", "Panels preferences: list column name header");
    title_col.resizingMask = NSTableColumnAutoresizingMask;
    [m_ListColumnsTable addTableColumn:title_col];

    NCSettingsTableScrollView *const cols_scroll =
        [[NCSettingsTableScrollView alloc] initWithDocumentView:m_ListColumnsTable];
    cols_scroll.cornerRadius = 8.0;
    [cols_scroll.heightAnchor constraintEqualToConstant:196.0].active = YES;

    NSView *const table_wrapper = [[NSView alloc] initWithFrame:NSZeroRect];
    table_wrapper.translatesAutoresizingMaskIntoConstraints = NO;
    [table_wrapper addSubview:cols_scroll];
    [NSLayoutConstraint activateConstraints:@[
        [cols_scroll.topAnchor constraintEqualToAnchor:table_wrapper.topAnchor constant:10.0],
        [cols_scroll.bottomAnchor constraintEqualToAnchor:table_wrapper.bottomAnchor constant:-10.0],
        [cols_scroll.leadingAnchor constraintEqualToAnchor:table_wrapper.leadingAnchor constant:14.0],
        [cols_scroll.trailingAnchor constraintEqualToAnchor:table_wrapper.trailingAnchor constant:-14.0],
    ]];

    m_ListIconScale = MakeIconScaleControl(self, @selector(onLayoutListParamChanged:));

    m_ListCard = [[NCSettingsCard alloc] initWithFrame:NSZeroRect];
    [m_ListCard addRows:@[
        table_wrapper,
        [NCSettingsRow rowWithTitle:Loc(@"Icon Size", "Panels preferences: icon size")
                           subtitle:nil
                       trailingView:m_ListIconScale],
    ]];
}

- (void)buildGalleryCard
{
    m_GalleryTextLinesPopUp = MakePopUp(100.0);
    for( NSInteger n = 1; n <= 4; ++n )
        AddTaggedItem(m_GalleryTextLinesPopUp, [NSString stringWithFormat:@"%ld", static_cast<long>(n)], n);
    m_GalleryTextLinesPopUp.target = self;
    m_GalleryTextLinesPopUp.action = @selector(onLayoutGalleryParamChanged:);

    m_GalleryIconScale = MakeIconScaleControl(self, @selector(onLayoutGalleryParamChanged:));

    m_GalleryCard = [[NCSettingsCard alloc] initWithFrame:NSZeroRect];
    [m_GalleryCard addRows:@[
        [NCSettingsRow rowWithTitle:Loc(@"Text Lines", "Panels preferences: gallery text lines")
                           subtitle:nil
                       trailingView:m_GalleryTextLinesPopUp],
        [NCSettingsRow rowWithTitle:Loc(@"Icon Size", "Panels preferences: icon size")
                           subtitle:nil
                       trailingView:m_GalleryIconScale],
    ]];
}

- (void)buildDisabledCard
{
    m_DisabledCard = [[NCSettingsCard alloc] initWithFrame:NSZeroRect];
    [m_DisabledCard addRow:[NCSettingsRow rowWithTitle:Loc(@"Disabled", "Panels preferences: disabled layout")
                                              subtitle:Loc(@"Select a layout type above to enable this slot.",
                                                           "Panels preferences: disabled layout hint")
                                          trailingView:nil]];
}

- (void)showDetailCard:(NCSettingsCard *)_card
{
    for( NSView *sub in [m_DetailHost.subviews copy] )
        [sub removeFromSuperview];
    [m_DetailHost addSubview:_card];
    [NSLayoutConstraint activateConstraints:@[
        [_card.topAnchor constraintEqualToAnchor:m_DetailHost.topAnchor],
        [_card.bottomAnchor constraintEqualToAnchor:m_DetailHost.bottomAnchor],
        [_card.leadingAnchor constraintEqualToAnchor:m_DetailHost.leadingAnchor],
        [_card.trailingAnchor constraintEqualToAnchor:m_DetailHost.trailingAnchor],
    ]];
    [m_FormView relayout];
}

- (void)updateBriefFieldEnablement
{
    const auto mode = static_cast<PanelBriefViewColumnsLayout::Mode>(m_BriefModePopUp.selectedTag);
    const bool is_fixed_width = mode == PanelBriefViewColumnsLayout::Mode::FixedWidth;
    const bool is_fixed_amount = mode == PanelBriefViewColumnsLayout::Mode::FixedAmount;
    const bool is_dynamic = mode == PanelBriefViewColumnsLayout::Mode::DynamicWidth;
    m_BriefFixedWidthField.enabled = is_fixed_width;
    m_BriefFixedAmountField.enabled = is_fixed_amount;
    m_BriefDynMinField.enabled = is_dynamic;
    m_BriefDynMaxField.enabled = is_dynamic;
    m_BriefDynEqualSwitch.enabled = is_dynamic;
}

- (void)fillLayoutFields
{
    const auto l = self.selectedLayout;
    if( !l ) {
        m_TitleField.enabled = NO;
        m_TypePopUp.enabled = NO;
        m_TitleField.stringValue = @"";
        [self showDetailCard:m_DisabledCard];
        return;
    }

    m_SuppressCommit = true;
    m_TitleField.enabled = YES;
    m_TypePopUp.enabled = YES;
    m_TitleField.stringValue = [NSString stringWithUTF8StdString:l->name];
    const auto t = l->type();
    [m_TypePopUp selectItemWithTag:static_cast<NSInteger>(t)];

    if( const auto *const brief = l->brief() ) {
        [m_BriefModePopUp selectItemWithTag:static_cast<NSInteger>(brief->mode)];
        m_BriefFixedWidthField.intValue = brief->fixed_mode_width;
        m_BriefFixedAmountField.intValue = brief->fixed_amount_value;
        m_BriefDynMinField.intValue = brief->dynamic_width_min;
        m_BriefDynMaxField.intValue = brief->dynamic_width_max;
        m_BriefDynEqualSwitch.state = brief->dynamic_width_equal ? NSControlStateValueOn : NSControlStateValueOff;
        m_BriefIconScale.selectedSegment = std::clamp<NSInteger>(brief->icon_scale, 0, 2);
        [self updateBriefFieldEnablement];
        [self showDetailCard:m_BriefCard];
    }
    else if( const auto *const list = l->list() ) {
        constexpr PanelListViewColumns columns_order[] = {PanelListViewColumns::Filename,
                                                          PanelListViewColumns::Extension,
                                                          PanelListViewColumns::Size,
                                                          PanelListViewColumns::DateCreated,
                                                          PanelListViewColumns::DateModified,
                                                          PanelListViewColumns::DateAdded,
                                                          PanelListViewColumns::DateAccessed,
                                                          PanelListViewColumns::Tags};
        m_LayoutListColumns.clear();
        for( const auto c : list->columns )
            m_LayoutListColumns.emplace_back(c, true);
        for( const auto c : columns_order ) {
            if( std::ranges::none_of(m_LayoutListColumns, [c](const auto &v) { return v.first.kind == c; }) ) {
                PanelListViewColumnsLayout::Column dummy;
                dummy.kind = c;
                m_LayoutListColumns.emplace_back(dummy, false);
            }
        }
        [m_ListColumnsTable reloadData];
        m_ListIconScale.selectedSegment = std::clamp<NSInteger>(list->icon_scale, 0, 2);
        [self showDetailCard:m_ListCard];
    }
    else if( const auto *const gallery = l->gallery() ) {
        [m_GalleryTextLinesPopUp selectItemWithTag:gallery->text_lines];
        m_GalleryIconScale.selectedSegment = std::clamp<NSInteger>(gallery->icon_scale, 0, 2);
        [self showDetailCard:m_GalleryCard];
    }
    else {
        [self showDetailCard:m_DisabledCard];
    }
    m_SuppressCommit = false;
}

- (PanelBriefViewColumnsLayout)gatherBriefLayoutInfo
{
    PanelBriefViewColumnsLayout l;
    l.mode = static_cast<PanelBriefViewColumnsLayout::Mode>(m_BriefModePopUp.selectedTag);
    l.fixed_mode_width = static_cast<short>(std::max(m_BriefFixedWidthField.intValue, 40));
    l.fixed_amount_value = static_cast<short>(std::max(m_BriefFixedAmountField.intValue, 1));
    l.dynamic_width_min = static_cast<short>(std::max(m_BriefDynMinField.intValue, 40));
    l.dynamic_width_max = std::max(static_cast<short>(m_BriefDynMaxField.intValue), l.dynamic_width_min);
    l.dynamic_width_equal = m_BriefDynEqualSwitch.state == NSControlStateValueOn;
    l.icon_scale = static_cast<uint8_t>(std::clamp<NSInteger>(m_BriefIconScale.selectedSegment, 0, 2));
    return l;
}

- (PanelListViewColumnsLayout)gatherListLayoutInfo
{
    PanelListViewColumnsLayout l;
    for( const auto &c : m_LayoutListColumns ) {
        if( c.second )
            l.columns.emplace_back(c.first);
    }
    l.icon_scale = static_cast<uint8_t>(std::clamp<NSInteger>(m_ListIconScale.selectedSegment, 0, 2));
    return l;
}

- (PanelGalleryViewLayout)gatherGalleryLayoutInfo
{
    PanelGalleryViewLayout l;
    l.text_lines = static_cast<uint8_t>(std::clamp<NSInteger>(m_GalleryTextLinesPopUp.selectedTag, 1, 4));
    l.icon_scale = static_cast<uint8_t>(std::clamp<NSInteger>(m_GalleryIconScale.selectedSegment, 0, 2));
    return l;
}

- (void)commitLayoutChanges
{
    if( m_SuppressCommit )
        return;
    if( const auto l = self.selectedLayout ) {
        auto new_layout = *l;
        new_layout.name = m_TitleField.stringValue.UTF8String ?: "";

        const auto selected_type = static_cast<PanelViewLayout::Type>(m_TypePopUp.selectedTag);
        if( selected_type == PanelViewLayout::Type::Brief )
            new_layout.layout = [self gatherBriefLayoutInfo];
        else if( selected_type == PanelViewLayout::Type::List )
            new_layout.layout = [self gatherListLayoutInfo];
        else if( selected_type == PanelViewLayout::Type::Gallery )
            new_layout.layout = [self gatherGalleryLayoutInfo];
        else
            new_layout.layout = PanelViewDisabledLayout{};

        if( new_layout != *l ) {
            const auto row = static_cast<int>(m_LayoutsTable.selectedRow);
            m_LayoutsStorage->ReplaceLayoutWithMandatoryNotification(std::move(new_layout), row);
        }
    }
}

- (void)onLayoutTitleChanged:(id) [[maybe_unused]] _sender
{
    [self commitLayoutChanges];
    [m_LayoutsTable
        reloadDataForRowIndexes:[NSIndexSet indexSetWithIndexesInRange:NSMakeRange(0, m_LayoutsStorage->LayoutsCount())]
                  columnIndexes:[NSIndexSet indexSetWithIndex:0]];
}

- (void)onLayoutTypeChanged:(id) [[maybe_unused]] _sender
{
    if( const auto l = self.selectedLayout ) {
        auto new_layout = *l;
        new_layout.name = m_TitleField.stringValue.UTF8String ?: "";

        const auto selected_type = static_cast<PanelViewLayout::Type>(m_TypePopUp.selectedTag);
        if( selected_type == PanelViewLayout::Type::Brief ) {
            PanelBriefViewColumnsLayout brief;
            brief.mode = PanelBriefViewColumnsLayout::Mode::DynamicWidth;
            brief.dynamic_width_min = 140;
            brief.dynamic_width_max = 250;
            brief.dynamic_width_equal = false;
            new_layout.layout = brief;
        }
        else if( selected_type == PanelViewLayout::Type::List ) {
            PanelListViewColumnsLayout list;
            PanelListViewColumnsLayout::Column col;
            col.kind = PanelListViewColumns::Filename;
            list.columns.emplace_back(col);
            new_layout.layout = list;
        }
        else if( selected_type == PanelViewLayout::Type::Gallery ) {
            new_layout.layout = PanelGalleryViewLayout{};
        }
        else {
            new_layout.layout = PanelViewDisabledLayout{};
        }

        if( new_layout != *l ) {
            const auto row = static_cast<int>(m_LayoutsTable.selectedRow);
            m_LayoutsStorage->ReplaceLayoutWithMandatoryNotification(std::move(new_layout), row);
            [self fillLayoutFields];
        }
    }
}

- (void)onBriefModeChanged:(id) [[maybe_unused]] _sender
{
    [self updateBriefFieldEnablement];
    [self commitLayoutChanges];
}

- (void)onLayoutBriefParamChanged:(id) [[maybe_unused]] _sender
{
    [self commitLayoutChanges];
}

- (void)onLayoutListParamChanged:(id) [[maybe_unused]] _sender
{
    [self commitLayoutChanges];
}

- (void)onLayoutGalleryParamChanged:(id) [[maybe_unused]] _sender
{
    [self commitLayoutChanges];
}

- (void)controlTextDidEndEditing:(NSNotification *)_notification
{
    const id obj = _notification.object;
    if( obj == m_TitleField )
        [self onLayoutTitleChanged:obj];
    else if( obj == m_BriefFixedWidthField || obj == m_BriefFixedAmountField || obj == m_BriefDynMinField ||
             obj == m_BriefDynMaxField )
        [self onLayoutBriefParamChanged:obj];
}

- (void)onLayoutListColumnEnabledClicked:(id)_sender
{
    const int row = static_cast<int>([m_ListColumnsTable rowForView:static_cast<NSView *>(_sender)]);
    if( row >= 0 && row < static_cast<int>(m_LayoutListColumns.size()) ) {
        m_LayoutListColumns[row].second = static_cast<NSButton *>(_sender).state == NSControlStateValueOn;
        [self commitLayoutChanges];
    }
}

// MARK: - NSTableViewDataSource / Delegate

- (NSInteger)numberOfRowsInTableView:(NSTableView *)_table
{
    if( _table == m_LayoutsTable )
        return m_LayoutsStorage ? m_LayoutsStorage->LayoutsCount() : 0;
    if( _table == m_ListColumnsTable )
        return static_cast<NSInteger>(m_LayoutListColumns.size());
    return 0;
}

- (NSView *)tableView:(NSTableView *)_table viewForTableColumn:(NSTableColumn *)_column row:(NSInteger)_row
{
    if( _table == m_LayoutsTable ) {
        if( const auto l = m_LayoutsStorage->GetLayout(static_cast<int>(_row)) ) {
            NSTextField *const tf = [NSTextField labelWithString:@""];
            tf.stringValue =
                l->name.empty() ? [NSString stringWithFormat:Loc(@"Layout #%ld", "Fallback name for an unnamed layout"),
                                                             static_cast<long>(_row)]
                                : [NSString stringWithUTF8StdString:l->name];
            tf.lineBreakMode = NSLineBreakByTruncatingTail;
            return tf;
        }
    }
    if( _table == m_ListColumnsTable && _row >= 0 && static_cast<size_t>(_row) < m_LayoutListColumns.size() ) {
        const auto &col = m_LayoutListColumns[static_cast<size_t>(_row)];
        if( [_column.identifier isEqualToString:@"enabled"] ) {
            NSButton *const cb = [NSButton checkboxWithTitle:@""
                                                      target:self
                                                      action:@selector(onLayoutListColumnEnabledClicked:)];
            cb.enabled = _row != 0;
            cb.state = col.second ? NSControlStateValueOn : NSControlStateValueOff;
            return cb;
        }
        if( [_column.identifier isEqualToString:@"title"] ) {
            NSTextField *const tf = [NSTextField labelWithString:PanelListColumnTypeToString(col.first.kind)];
            tf.lineBreakMode = NSLineBreakByTruncatingTail;
            return tf;
        }
    }
    return nil;
}

- (void)tableViewSelectionDidChange:(NSNotification *)_notification
{
    if( _notification.object == m_LayoutsTable )
        [self fillLayoutFields];
}

- (NSDragOperation)tableView:(NSTableView *)_table
                validateDrop:(id<NSDraggingInfo>) [[maybe_unused]] _info
                 proposedRow:(NSInteger) [[maybe_unused]] _row
       proposedDropOperation:(NSTableViewDropOperation)_operation
{
    if( _table == m_ListColumnsTable )
        return _operation == NSTableViewDropOn ? NSDragOperationNone : NSDragOperationMove;
    return NSDragOperationNone;
}

- (nullable id<NSPasteboardWriting>)tableView:(NSTableView *)_table pasteboardWriterForRow:(NSInteger)_row
{
    if( _table == m_ListColumnsTable ) {
        if( _row == 0 )
            return nil;
        NSData *const data = [NSKeyedArchiver archivedDataWithRootObject:@(_row) requiringSecureCoding:YES error:nil];
        NSPasteboardItem *const pb = [[NSPasteboardItem alloc] init];
        [pb setData:data forType:g_LayoutColumnsDDType];
        return pb;
    }
    return nil;
}

- (BOOL)tableView:(NSTableView *)_table
       acceptDrop:(id<NSDraggingInfo>)_info
              row:(NSInteger)_drag_to
    dropOperation:(NSTableViewDropOperation) [[maybe_unused]] _operation
{
    if( _table != m_ListColumnsTable )
        return NO;
    NSData *const data = [_info.draggingPasteboard dataForType:g_LayoutColumnsDDType];
    NSNumber *const ind = [NSKeyedUnarchiver unarchivedObjectOfClass:NSNumber.class fromData:data error:nil];
    if( ind == nil )
        return NO;
    const NSInteger drag_from = ind.integerValue;
    if( _drag_to == drag_from || _drag_to == drag_from + 1 || _drag_to == 0 )
        return NO;
    if( drag_from < 0 || static_cast<size_t>(drag_from) >= m_LayoutListColumns.size() )
        return NO;
    auto begin = m_LayoutListColumns.begin();
    if( drag_from < _drag_to )
        std::rotate(begin + drag_from, begin + drag_from + 1, begin + _drag_to);
    else
        std::rotate(begin + _drag_to, begin + drag_from, begin + drag_from + 1);
    [m_ListColumnsTable reloadData];
    [self commitLayoutChanges];
    return YES;
}

@end

// ============================================================================
// Page 3: File Panels -> Presentation
// ============================================================================

@interface NCSettingsPanelsPresentationController : NSViewController <PreferencesViewControllerProtocol>
@end

@implementation NCSettingsPanelsPresentationController {
    NCSettingsBindBag *m_Bindings;
}

- (instancetype)init
{
    return [super initWithNibName:nil bundle:nil];
}

- (void)dealloc
{
    [m_Bindings unbindAll];
}

- (NSString *)identifier
{
    return @"PanelsPresentation";
}

- (NSImage *)toolbarItemImage
{
    return [NSImage imageNamed:@"preferences.toolbar.panels"];
}

- (NSString *)toolbarItemLabel
{
    return Loc(@"Presentation", "Panels preferences: Presentation page title");
}

- (void)loadView
{
    m_Bindings = [[NCSettingsBindBag alloc] initWithConfig:GlobalConfig()];
    NCSettingsFormView *const form = [[NCSettingsFormView alloc] initWithInitialWidth:560.0];

    // Section 1: Directory Listing
    NSSwitch *const localized_switch = [[NSSwitch alloc] initWithFrame:NSZeroRect];
    [m_Bindings bindSwitch:localized_switch toBoolKey:"filePanel.general.showLocalizedFilenames"];

    NSSwitch *const dotdot_switch = [[NSSwitch alloc] initWithFrame:NSZeroRect];
    [m_Bindings bindSwitch:dotdot_switch toBoolKey:"filePanel.general.showDotDotEntry"];

    NSPopUpButton *const trim_popup = MakePopUp(150.0);
    AddTaggedItem(trim_popup, Loc(@"Beginning", "Panels preferences: trim filenames at beginning"), 0);
    AddTaggedItem(trim_popup, Loc(@"Middle", "Panels preferences: trim filenames in middle"), 1);
    AddTaggedItem(trim_popup, Loc(@"End", "Panels preferences: trim filenames at end"), 2);
    [m_Bindings bindPopUp:trim_popup toIntTagKey:"filePanel.presentation.filenamesTrimmingMode"];

    NCSettingsCard *const listing_card = [[NCSettingsCard alloc] initWithFrame:NSZeroRect];
    [listing_card addRows:@[
        [NCSettingsRow rowWithTitle:Loc(@"Show localized filenames", "Panels preferences: localized filenames")
                           subtitle:nil
                       trailingView:localized_switch],
        [NCSettingsRow rowWithTitle:Loc(@"Show “..” entry in directory listing", "Panels preferences: show dotdot")
                           subtitle:nil
                       trailingView:dotdot_switch],
        [NCSettingsRow rowWithTitle:Loc(@"Trim filenames at the", "Panels preferences: filename trimming mode")
                           subtitle:nil
                       trailingView:trim_popup],
    ]];
    [form addSectionWithTitle:Loc(@"Directory listing", "Panels preferences: directory listing section")
                         card:listing_card
                       footer:nil];

    // Section 2: Sizes
    constexpr uint64_t magic_size = 2597065;
    NSPopUpButton *const file_size_popup = MakePopUp(180.0);
    for( NSInteger tag : {1, 2} ) {
        NSString *const sample =
            ByteCountFormatter::Instance().ToNSString(magic_size, static_cast<ByteCountFormatter::Type>(tag));
        AddTaggedItem(file_size_popup, sample, tag);
    }
    [m_Bindings bindPopUp:file_size_popup toIntTagKey:"filePanel.general.fileSizeFormat"];

    NSPopUpButton *const sel_size_popup = MakePopUp(180.0);
    for( NSInteger tag : {0, 1, 2, 3} ) {
        NSString *const sample =
            ByteCountFormatter::Instance().ToNSString(magic_size, static_cast<ByteCountFormatter::Type>(tag));
        AddTaggedItem(sel_size_popup, sample, tag);
    }
    [m_Bindings bindPopUp:sel_size_popup toIntTagKey:"filePanel.general.selectionSizeFormat"];

    NCSettingsCard *const sizes_card = [[NCSettingsCard alloc] initWithFrame:NSZeroRect];
    [sizes_card addRows:@[
        [NCSettingsRow rowWithTitle:Loc(@"File size format", "Panels preferences: file size format")
                           subtitle:nil
                       trailingView:file_size_popup],
        [NCSettingsRow rowWithTitle:Loc(@"Selection size format", "Panels preferences: selection size format")
                           subtitle:nil
                       trailingView:sel_size_popup],
    ]];
    [form addSectionWithTitle:Loc(@"Size Formatting", "Panels preferences: sizes section") card:sizes_card footer:nil];

    // Section 3: Folder Change Menu
    NSSwitch *const other_windows_switch = [[NSSwitch alloc] initWithFrame:NSZeroRect];
    [m_Bindings bindSwitch:other_windows_switch toBoolKey:"filePanel.general.appendOtherWindowsPathsToGoToMenu"];

    NSTextField *const max_net_field = MakeTextField(70.0, @"5");
    [m_Bindings bindTextField:max_net_field
                     toIntKey:"filePanel.general.maximumNetworkConnectionsInGoToMenu"
                          min:0
                          max:100];

    NSSwitch *const show_net_switch = [[NSSwitch alloc] initWithFrame:NSZeroRect];
    __weak NSTextField *weak_max_net = max_net_field;
    [m_Bindings bindSwitch:show_net_switch
                 toBoolKey:"filePanel.general.showNetworkConnectionsInGoToMenu"
                  onChange:[weak_max_net](bool _enabled) { weak_max_net.enabled = _enabled; }];

    NCSettingsCard *const goto_card = [[NCSettingsCard alloc] initWithFrame:NSZeroRect];
    [goto_card addRows:@[
        [NCSettingsRow rowWithTitle:Loc(@"Show other windows’ paths", "Panels preferences: show other windows paths")
                           subtitle:nil
                       trailingView:other_windows_switch],
        [NCSettingsRow rowWithTitle:Loc(@"Show network connections", "Panels preferences: show network connections")
                           subtitle:nil
                       trailingView:show_net_switch],
        [NCSettingsRow
            rowWithTitle:Loc(@"Maximum network connections", "Panels preferences: maximum network connections")
                subtitle:nil
            trailingView:max_net_field],
    ]];
    [form addSectionWithTitle:Loc(@"Folder change menu", "Panels preferences: folder change menu section")
                         card:goto_card
                       footer:nil];

    // Section 4: Preview
    NSPopUpButton *const quicklook_popup = MakePopUp(170.0);
    AddTaggedItem(quicklook_popup, Loc(@"Panel Overlay", "Panels preferences: quicklook overlay"), 0);
    AddTaggedItem(quicklook_popup, Loc(@"Floating Window", "Panels preferences: quicklook floating"), 1);
    [m_Bindings bindPopUp:quicklook_popup
             toBoolTagKey:"filePanel.presentation.showQuickLookAsFloatingPanel"
                 inverted:false
                 onChange:{}];

    NCSettingsCard *const preview_card = [[NCSettingsCard alloc] initWithFrame:NSZeroRect];
    [preview_card addRow:[NCSettingsRow rowWithTitle:Loc(@"Show Preview as a", "Panels preferences: quicklook mode")
                                            subtitle:nil
                                        trailingView:quicklook_popup]];
    [form addSectionWithTitle:Loc(@"Preview", "Panels preferences: preview section") card:preview_card footer:nil];

    self.view = form;
}

@end

// ============================================================================
// Page 4: File Panels -> Quick Search
// ============================================================================

@interface NCSettingsPanelsQuickSearchController : NSViewController <PreferencesViewControllerProtocol>
@end

@implementation NCSettingsPanelsQuickSearchController {
    NCSettingsBindBag *m_Bindings;
}

- (instancetype)init
{
    return [super initWithNibName:nil bundle:nil];
}

- (void)dealloc
{
    [m_Bindings unbindAll];
}

- (NSString *)identifier
{
    return @"PanelsQuickSearch";
}

- (NSImage *)toolbarItemImage
{
    return [NSImage imageNamed:@"preferences.toolbar.panels"];
}

- (NSString *)toolbarItemLabel
{
    return Loc(@"Quick Search", "Panels preferences: Quick Search page title");
}

- (void)loadView
{
    m_Bindings = [[NCSettingsBindBag alloc] initWithConfig:GlobalConfig()];
    NCSettingsFormView *const form = [[NCSettingsFormView alloc] initWithInitialWidth:560.0];

    // Section 1: Behaviour
    NSPopUpButton *const key_popup = MakePopUp(170.0);
    [key_popup addItemWithTitle:@"⌥"];
    [key_popup addItemWithTitle:@"⌃⌥"];
    [key_popup addItemWithTitle:@"⇧⌥"];
    [key_popup addItemWithTitle:Loc(@"No modifiers", "Panels preferences: quick search no modifiers")];
    [key_popup addItemWithTitle:Loc(@"Disabled", "Panels preferences: quick search disabled")];
    [m_Bindings bindPopUp:key_popup toIntIndexKey:"filePanel.quickSearch.keyOption"];

    NSPopUpButton *const filter_popup = MakePopUp(210.0);
    AddTaggedItem(filter_popup, Loc(@"Show all items", "Panels preferences: quick search show all"), 0);
    AddTaggedItem(
        filter_popup, Loc(@"Show only matching items", "Panels preferences: quick search show matching only"), 1);
    // softFiltering == true means "Show all items" (tag 0), so inverted = true.
    [m_Bindings bindPopUp:filter_popup toBoolTagKey:"filePanel.quickSearch.softFiltering" inverted:true onChange:{}];

    NSSwitch *const typing_switch = [[NSSwitch alloc] initWithFrame:NSZeroRect];
    [m_Bindings bindSwitch:typing_switch toBoolKey:"filePanel.quickSearch.typingView"];

    NCSettingsCard *const behaviour_card = [[NCSettingsCard alloc] initWithFrame:NSZeroRect];
    [behaviour_card addRows:@[
        [NCSettingsRow rowWithTitle:Loc(@"Key modifier", "Panels preferences: quick search key modifier")
                           subtitle:nil
                       trailingView:key_popup],
        [NCSettingsRow rowWithTitle:Loc(@"When searching", "Panels preferences: quick search filtering mode")
                           subtitle:nil
                       trailingView:filter_popup],
        [NCSettingsRow rowWithTitle:Loc(@"Display the query", "Panels preferences: quick search display query")
                           subtitle:nil
                       trailingView:typing_switch],
    ]];
    [form addSectionWithTitle:Loc(@"Quick Search", "Panels preferences: quick search section")
                         card:behaviour_card
                       footer:nil];

    // Section 2: Matching
    NSPopUpButton *const where_popup = MakePopUp(190.0);
    AddTaggedItem(where_popup, Loc(@"Fuzzy", "Panels preferences: quick search fuzzy"), 4);
    AddTaggedItem(where_popup, Loc(@"Regex", "Panels preferences: quick search regex"), 5);
    AddTaggedItem(where_popup, Loc(@"Anywhere", "Panels preferences: quick search anywhere"), 0);
    AddTaggedItem(where_popup, Loc(@"Beginning", "Panels preferences: quick search beginning"), 1);
    AddTaggedItem(where_popup, Loc(@"Ending", "Panels preferences: quick search ending"), 2);
    AddTaggedItem(where_popup, Loc(@"Beginning or ending", "Panels preferences: quick search beginning or ending"), 3);
    [m_Bindings bindPopUp:where_popup toIntTagKey:"filePanel.quickSearch.whereToFind"];

    NSTextField *const ignore_field = MakeTextField(190.0, @"");
    [m_Bindings bindTextField:ignore_field toStringKey:"filePanel.quickSearch.ignoreCharacters" continuous:false];

    NCSettingsCard *const matching_card = [[NCSettingsCard alloc] initWithFrame:NSZeroRect];
    [matching_card addRows:@[
        [NCSettingsRow rowWithTitle:Loc(@"Where to search", "Panels preferences: quick search where to search")
                           subtitle:nil
                       trailingView:where_popup],
        [NCSettingsRow rowWithTitle:Loc(@"Ignore characters", "Panels preferences: quick search ignore characters")
                           subtitle:nil
                       trailingView:ignore_field],
    ]];
    [form addSectionWithTitle:Loc(@"Matching", "Panels preferences: quick search matching section")
                         card:matching_card
                       footer:nil];

    self.view = form;
}

@end

// ============================================================================
// Page 5: File Panels -> Tags
// ============================================================================

@interface NCSettingsPanelsTagsController : NSViewController <PreferencesViewControllerProtocol,
                                                              NSTableViewDataSource,
                                                              NSTableViewDelegate,
                                                              NSTextFieldDelegate>
@end

@implementation NCSettingsPanelsTagsController {
    TagsStorage *m_TagsStorage;
    std::vector<nc::utility::Tags::Tag> m_Tags;
    dispatch_queue m_TagOperationsQue;
    NCSettingsBindBag *m_Bindings;
    bool m_TagsEnabled;

    NCSettingsFormView *m_FormView;
    NSTableView *m_TagsTable;
    NSTextField *m_EmptyTagsLabel;
    NSSegmentedControl *m_PlusMinus;
    NSMenu *m_AdditionalMenu;
}

- (instancetype)initWithTagsStorage:(TagsStorage &)_storage
{
    self = [super initWithNibName:nil bundle:nil];
    if( self ) {
        m_TagsStorage = &_storage;
        m_Tags = m_TagsStorage->Get();
        m_TagsEnabled = true;
    }
    return self;
}

- (void)dealloc
{
    [m_Bindings unbindAll];
}

- (NSString *)identifier
{
    return @"PanelsTags";
}

- (NSImage *)toolbarItemImage
{
    return [NSImage imageNamed:@"preferences.toolbar.panels"];
}

- (NSString *)toolbarItemLabel
{
    return Loc(@"Tags", "Panels preferences: Tags page title");
}

- (void)loadView
{
    m_Bindings = [[NCSettingsBindBag alloc] initWithConfig:GlobalConfig()];
    m_FormView = [[NCSettingsFormView alloc] initWithInitialWidth:560.0];

    // Section 1: Enable switch
    NSSwitch *const enable_switch = [[NSSwitch alloc] initWithFrame:NSZeroRect];
    NCSettingsCard *const enable_card = [[NCSettingsCard alloc] initWithFrame:NSZeroRect];
    [enable_card addRow:[NCSettingsRow rowWithTitle:Loc(@"Enable Tags", "Panels preferences: enable Finder tags")
                                           subtitle:nil
                                       trailingView:enable_switch]];
    [m_FormView addSectionWithTitle:Loc(@"Finder Tags", "Panels preferences: Finder tags section")
                               card:enable_card
                             footer:nil];

    // Section 2: Tags table + +/-/... action bar
    m_TagsTable = [[NSTableView alloc] initWithFrame:NSZeroRect];
    m_TagsTable.headerView = nil;
    m_TagsTable.allowsEmptySelection = YES;
    m_TagsTable.allowsMultipleSelection = NO;
    m_TagsTable.rowHeight = 26.0;
    m_TagsTable.dataSource = self;
    m_TagsTable.delegate = self;
    [m_TagsTable registerForDraggedTypes:@[g_TagsDDType]];

    NSTableColumn *const color_col = [[NSTableColumn alloc] initWithIdentifier:@"color"];
    color_col.width = 48.0;
    color_col.minWidth = 48.0;
    color_col.maxWidth = 48.0;
    [m_TagsTable addTableColumn:color_col];

    NSTableColumn *const label_col = [[NSTableColumn alloc] initWithIdentifier:@"label"];
    label_col.resizingMask = NSTableColumnAutoresizingMask;
    [m_TagsTable addTableColumn:label_col];

    NCSettingsTableScrollView *const scroll = [[NCSettingsTableScrollView alloc] initWithDocumentView:m_TagsTable];

    NSLayoutConstraint *const table_height = [scroll.heightAnchor constraintEqualToConstant:260.0];
    table_height.active = YES;

    NSImage *const plus_img = [NSImage imageWithSystemSymbolName:@"plus" accessibilityDescription:@"Add"]
                                  ?: [NSImage imageNamed:NSImageNameAddTemplate];
    NSImage *const minus_img = [NSImage imageWithSystemSymbolName:@"minus" accessibilityDescription:@"Remove"]
                                   ?: [NSImage imageNamed:NSImageNameRemoveTemplate];
    NSImage *const more_img = [NSImage imageWithSystemSymbolName:@"ellipsis" accessibilityDescription:@"More"]
                                  ?: [NSImage imageNamed:NSImageNameActionTemplate];

    m_PlusMinus = [NSSegmentedControl segmentedControlWithImages:@[plus_img, minus_img, more_img]
                                                    trackingMode:NSSegmentSwitchTrackingMomentary
                                                          target:self
                                                          action:@selector(onTagPlusMinusClicked:)];
    m_PlusMinus.translatesAutoresizingMaskIntoConstraints = NO;
    m_PlusMinus.segmentStyle = NSSegmentStyleSmallSquare;
    [m_PlusMinus setWidth:28.0 forSegment:0];
    [m_PlusMinus setWidth:28.0 forSegment:1];
    [m_PlusMinus setWidth:28.0 forSegment:2];

    m_AdditionalMenu = [[NSMenu alloc] init];
    NSMenuItem *const search_item =
        [[NSMenuItem alloc] initWithTitle:Loc(@"Search for new tags…", "Panels preferences: search for new tags")
                                   action:@selector(onSearchForNewTags:)
                            keyEquivalent:@""];
    search_item.target = self;
    [m_AdditionalMenu addItem:search_item];

    m_EmptyTagsLabel = [NSTextField labelWithString:Loc(@"No Tags", "Panels preferences: empty tags state")];
    m_EmptyTagsLabel.translatesAutoresizingMaskIntoConstraints = NO;
    m_EmptyTagsLabel.font = [NSFont systemFontOfSize:13.];
    m_EmptyTagsLabel.textColor = NSColor.secondaryLabelColor;
    m_EmptyTagsLabel.alignment = NSTextAlignmentCenter;
    m_EmptyTagsLabel.hidden = !m_Tags.empty();

    NSView *const table_container = [[NSView alloc] initWithFrame:NSZeroRect];
    table_container.translatesAutoresizingMaskIntoConstraints = NO;
    [table_container addSubview:scroll];
    [table_container addSubview:m_EmptyTagsLabel];
    [table_container addSubview:m_PlusMinus];
    [NSLayoutConstraint activateConstraints:@[
        [scroll.topAnchor constraintEqualToAnchor:table_container.topAnchor constant:12.0],
        [scroll.leadingAnchor constraintEqualToAnchor:table_container.leadingAnchor constant:14.0],
        [scroll.trailingAnchor constraintEqualToAnchor:table_container.trailingAnchor constant:-14.0],

        [m_EmptyTagsLabel.centerXAnchor constraintEqualToAnchor:scroll.centerXAnchor],
        [m_EmptyTagsLabel.centerYAnchor constraintEqualToAnchor:scroll.centerYAnchor],

        [m_PlusMinus.topAnchor constraintEqualToAnchor:scroll.bottomAnchor constant:8.0],
        [m_PlusMinus.leadingAnchor constraintEqualToAnchor:scroll.leadingAnchor],
        [m_PlusMinus.bottomAnchor constraintEqualToAnchor:table_container.bottomAnchor constant:-12.0],
    ]];

    NCSettingsCard *const table_card = [[NCSettingsCard alloc] initWithFrame:NSZeroRect];
    [table_card addRow:table_container];

    [m_FormView addSectionWithTitle:Loc(@"Tags", "Panels preferences: tags list section") card:table_card footer:nil];
    [m_FormView setFlexibleHeightConstraint:table_height minimumHeight:240.0];

    __weak NCSettingsPanelsTagsController *weak_self = self;
    [m_Bindings bindSwitch:enable_switch
                 toBoolKey:"filePanel.FinderTags.enable"
                  onChange:[weak_self](bool _enabled) {
                      if( NCSettingsPanelsTagsController *const me = weak_self )
                          [me applyTagsEnabled:_enabled];
                  }];

    self.view = m_FormView;
}

- (void)applyTagsEnabled:(bool)_enabled
{
    m_TagsEnabled = _enabled;
    m_TagsTable.enabled = _enabled;
    m_PlusMinus.enabled = _enabled;
    [m_TagsTable reloadData];
}

// MARK: - NSTableViewDataSource / Delegate

- (NSInteger)numberOfRowsInTableView:(NSTableView *) [[maybe_unused]] _table
{
    m_EmptyTagsLabel.hidden = !m_Tags.empty();
    return static_cast<NSInteger>(m_Tags.size());
}

- (NSView *)tableView:(NSTableView *) [[maybe_unused]] _table
    viewForTableColumn:(NSTableColumn *)_column
                   row:(NSInteger)_row
{
    if( _row < 0 || static_cast<size_t>(_row) >= m_Tags.size() )
        return nil;
    const auto &tag = m_Tags[static_cast<size_t>(_row)];
    if( [_column.identifier isEqualToString:@"color"] ) {
        NSPopUpButton *const but = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(0, 0, 44, 22) pullsDown:NO];
        but.imagePosition = NSImageOnly;
        but.bordered = NO;
        but.menu = BuildTagColorMenu();
        [but selectItemWithTag:std::to_underlying(tag.Color())];
        but.target = self;
        but.action = @selector(onTagsTableColorChanged:);
        but.enabled = m_TagsEnabled;
        return but;
    }
    if( [_column.identifier isEqualToString:@"label"] ) {
        NSTextField *const tf = [[NSTextField alloc] initWithFrame:NSZeroRect];
        tf.stringValue = [NSString stringWithUTF8StdString:tag.Label()];
        tf.bordered = NO;
        tf.editable = YES;
        tf.drawsBackground = NO;
        tf.usesSingleLineMode = YES;
        tf.translatesAutoresizingMaskIntoConstraints = NO;
        tf.delegate = self;
        tf.enabled = m_TagsEnabled;
        NSTableCellView *const cv = [[NSTableCellView alloc] initWithFrame:NSZeroRect];
        [cv addSubview:tf];
        cv.textField = tf;
        [NSLayoutConstraint activateConstraints:@[
            [tf.leadingAnchor constraintEqualToAnchor:cv.leadingAnchor constant:4.0],
            [tf.trailingAnchor constraintEqualToAnchor:cv.trailingAnchor constant:-4.0],
            [tf.centerYAnchor constraintEqualToAnchor:cv.centerYAnchor],
        ]];
        return cv;
    }
    return nil;
}

- (NSDragOperation)tableView:(NSTableView *) [[maybe_unused]] _table
                validateDrop:(id<NSDraggingInfo>) [[maybe_unused]] _info
                 proposedRow:(NSInteger) [[maybe_unused]] _row
       proposedDropOperation:(NSTableViewDropOperation)_operation
{
    return _operation == NSTableViewDropOn ? NSDragOperationNone : NSDragOperationMove;
}

- (nullable id<NSPasteboardWriting>)tableView:(NSTableView *) [[maybe_unused]] _table
                       pasteboardWriterForRow:(NSInteger)_row
{
    NSData *const data = [NSKeyedArchiver archivedDataWithRootObject:@(_row) requiringSecureCoding:YES error:nil];
    NSPasteboardItem *const pb = [[NSPasteboardItem alloc] init];
    [pb setData:data forType:g_TagsDDType];
    return pb;
}

- (BOOL)tableView:(NSTableView *) [[maybe_unused]] _table
       acceptDrop:(id<NSDraggingInfo>)_info
              row:(NSInteger)_drag_to
    dropOperation:(NSTableViewDropOperation) [[maybe_unused]] _operation
{
    NSData *const data = [_info.draggingPasteboard dataForType:g_TagsDDType];
    NSNumber *const ind = [NSKeyedUnarchiver unarchivedObjectOfClass:NSNumber.class fromData:data error:nil];
    if( ind == nil )
        return NO;
    const NSInteger drag_from = ind.integerValue;
    if( _drag_to == drag_from || _drag_to == drag_from + 1 )
        return NO;
    if( drag_from < 0 || static_cast<size_t>(drag_from) >= m_Tags.size() )
        return NO;

    auto begin = m_Tags.begin();
    if( drag_from < _drag_to )
        std::rotate(begin + drag_from, begin + drag_from + 1, begin + _drag_to);
    else
        std::rotate(begin + _drag_to, begin + drag_from, begin + drag_from + 1);
    [m_TagsTable reloadData];
    m_TagsStorage->Set(m_Tags);
    return YES;
}

- (void)onTagsTableColorChanged:(id)_sender
{
    NSPopUpButton *const but = nc::objc_cast<NSPopUpButton>(_sender);
    if( !but )
        return;
    const long row = [m_TagsTable rowForView:but];
    if( row < 0 || static_cast<size_t>(row) >= m_Tags.size() )
        return;

    const long selected_color = std::clamp(but.selectedTag, 0L, 7L);
    const nc::utility::Tags::Tag old_tag = m_Tags[static_cast<size_t>(row)];
    const nc::utility::Tags::Tag new_tag{&old_tag.Label(), static_cast<nc::utility::Tags::Color>(selected_color)};
    if( old_tag == new_tag )
        return;

    m_Tags[static_cast<size_t>(row)] = new_tag;
    m_TagsStorage->Set(m_Tags);
    m_TagOperationsQue.async(
        [new_tag] { nc::utility::Tags::ChangeColorOfAllItemsWithTag(new_tag.Label(), new_tag.Color()); });
}

- (void)controlTextDidEndEditing:(NSNotification *)_notification
{
    NSTextField *const tf = nc::objc_cast<NSTextField>(_notification.object);
    if( !tf || !tf.stringValue )
        return;

    if( const long row = [m_TagsTable rowForView:tf]; row >= 0 && static_cast<size_t>(row) < m_Tags.size() ) {
        const nc::utility::Tags::Tag old_tag = m_Tags[static_cast<size_t>(row)];

        NSString *const value = tf.stringValue;
        if( value.length == 0 || value.length > 255 ) {
            tf.stringValue = [NSString stringWithUTF8StdString:old_tag.Label()];
            return;
        }

        const std::string new_label = value.UTF8String;
        if( old_tag.Label() == new_label )
            return;

        if( std::ranges::find_if(m_Tags, [&](const auto &_tag) { return _tag.Label() == new_label; }) !=
            m_Tags.end() ) {
            NSString *const fmt_str =
                NSLocalizedString(@"The name “%@” is already taken.\nPlease choose a different name.",
                                  "Alert shown when a user tries to enter a tag label that is already in use");
            Alert *const alert = [[Alert alloc] init];
            alert.messageText = [NSString localizedStringWithFormat:fmt_str, value];
            alert.alertStyle = NSAlertStyleCritical;
            [alert beginSheetModalForWindow:m_TagsTable.window
                          completionHandler:^([[maybe_unused]] NSModalResponse){
                          }];
            tf.stringValue = [NSString stringWithUTF8StdString:old_tag.Label()];
            return;
        }

        const nc::utility::Tags::Tag new_tag{nc::utility::Tags::Tag::Internalize(new_label), old_tag.Color()};
        m_Tags[static_cast<size_t>(row)] = new_tag;
        m_TagsStorage->Set(m_Tags);
        m_TagOperationsQue.async(
            [old_tag, new_tag] { nc::utility::Tags::ChangeLabelOfAllItemsWithTag(old_tag.Label(), new_tag.Label()); });
    }
}

- (std::string)findNextTagLabel
{
    const std::string base = NSLocalizedString(@"Untitled", "Name of a newly created tag").UTF8String;
    for( int i = 1;; ++i ) {
        const std::string label = i == 1 ? base : fmt::format("{} {}", base, i);
        if( std::ranges::none_of(m_Tags, [&](const auto &_tag) { return _tag.Label() == label; }) )
            return label;
    }
}

- (void)onTagPlusMinusClicked:(id)_sender
{
    using nc::utility::Tags;
    if( _sender != m_PlusMinus )
        return;

    const auto segment = m_PlusMinus.selectedSegment;
    if( segment == 0 ) {
        const std::string new_label = [self findNextTagLabel];
        const Tags::Tag new_tag{Tags::Tag::Internalize(new_label), Tags::Color::None};
        m_Tags.insert(m_Tags.begin(), new_tag);
        m_TagsStorage->Set(m_Tags);
        [m_TagsTable reloadData];
        [m_TagsTable scrollRowToVisible:0];
        if( NSTableRowView *const row = [m_TagsTable rowViewAtRow:0 makeIfNecessary:YES] ) {
            if( NSTableCellView *const cell = nc::objc_cast<NSTableCellView>([row viewAtColumn:1]) ) {
                if( NSTextField *const tf = cell.textField ) {
                    [m_TagsTable.window makeFirstResponder:tf];
                    [tf selectText:nil];
                }
            }
        }
    }
    else if( segment == 1 ) {
        const long row = m_TagsTable.selectedRow;
        if( row < 0 || static_cast<size_t>(row) >= m_Tags.size() )
            return;

        const nc::utility::Tags::Tag tag = m_Tags[static_cast<size_t>(row)];
        Alert *const alert = [[Alert alloc] init];
        NSString *const fmt_str =
            NSLocalizedString(@"Do you want to delete tag “%@”?", "Alert shown when a user removes a tag");
        alert.messageText =
            [NSString localizedStringWithFormat:fmt_str, [NSString stringWithUTF8StdString:tag.Label()]];
        alert.informativeText =
            NSLocalizedString(@"You can’t undo this action.", "Alert shown when a user removes a tag - message");
        [alert addButtonWithTitle:NSLocalizedString(@"Delete Tag", "")];
        [alert addButtonWithTitle:NSLocalizedString(@"Cancel", "")];
        [alert.buttons objectAtIndex:0].keyEquivalent = @"";
        alert.alertStyle = NSAlertStyleCritical;
        [alert beginSheetModalForWindow:m_TagsTable.window
                      completionHandler:^(NSModalResponse _resp) {
                        if( _resp != NSAlertFirstButtonReturn )
                            return;
                        if( static_cast<size_t>(row) >= self->m_Tags.size() )
                            return;
                        self->m_Tags.erase(std::next(self->m_Tags.begin(), row));
                        self->m_TagsStorage->Set(self->m_Tags);
                        [self->m_TagsTable reloadData];
                        self->m_TagOperationsQue.async([tag] { Tags::RemoveTagFromAllItems(tag.Label()); });
                      }];
    }
    else if( segment == 2 ) {
        const NSRect b = m_PlusMinus.bounds;
        const NSPoint origin = NSMakePoint(b.size.width - [m_PlusMinus widthForSegment:2] - 3.0, b.size.height + 3.0);
        [m_AdditionalMenu popUpMenuPositioningItem:nil atLocation:origin inView:m_PlusMinus];
    }
}

- (void)onSearchForNewTags:(id) [[maybe_unused]] _sender
{
    __weak NCSettingsPanelsTagsController *weak_self = self;
    m_TagOperationsQue.async([weak_self] {
        if( weak_self ) {
            auto all_tags = nc::utility::Tags::GatherAllItemsTags();
            dispatch_to_main_queue([all_tags = std::move(all_tags), weak_self] {
                if( NCSettingsPanelsTagsController *const me = weak_self )
                    [me acceptFSTags:all_tags];
            });
        }
    });
}

- (void)acceptFSTags:(const std::vector<nc::utility::Tags::Tag> &)_tags
{
    using nc::utility::Tags;
    std::vector<Tags::Tag> added;
    for( const auto &fs_tag : _tags ) {
        if( std::ranges::none_of(m_Tags, [&](const auto &_tag) { return _tag.Label() == fs_tag.Label(); }) ) {
            m_Tags.push_back(fs_tag);
            added.push_back(fs_tag);
        }
    }

    if( added.empty() ) {
        Alert *const alert = [[Alert alloc] init];
        alert.messageText = NSLocalizedString(@"No new tags were found.",
                                              "Information shown when no new tags were found after searching the fs");
        alert.alertStyle = NSAlertStyleInformational;
        [alert beginSheetModalForWindow:m_TagsTable.window
                      completionHandler:^([[maybe_unused]] NSModalResponse){
                      }];
    }
    else {
        m_TagsStorage->Set(m_Tags);
        [m_TagsTable reloadData];
        std::vector<std::string> labels;
        labels.reserve(added.size());
        for( const auto &tag : added )
            labels.push_back(fmt::format("“{}”", tag.Label()));

        Alert *const alert = [[Alert alloc] init];
        NSString *const msg = NSLocalizedString(@"The following tags were added: %@.",
                                                "Information shown when new tags were found after searching the fs");
        alert.messageText = [NSString
            localizedStringWithFormat:msg,
                                      [NSString stringWithUTF8StdString:fmt::format("{}", fmt::join(labels, ", "))]];
        alert.alertStyle = NSAlertStyleInformational;
        [alert beginSheetModalForWindow:m_TagsTable.window
                      completionHandler:^([[maybe_unused]] NSModalResponse){
                      }];
    }
}

@end

// ============================================================================
// Provider: PreferencesWindowPanelsTab -> 5 first-class sidebar pages
// ============================================================================

@implementation PreferencesWindowPanelsTab {
    NSArray<NSViewController<PreferencesViewControllerProtocol> *> *m_Pages;
}

- (instancetype)init
{
    self = [super initWithNibName:nil bundle:nil];
    if( self ) {
        m_Pages = @[
            [NCSettingsPanelsBehaviourController new],
            [[NCSettingsPanelsLayoutsController alloc] initWithLayoutsStorage:NCAppDelegate.me.panelLayouts],
            [NCSettingsPanelsPresentationController new],
            [NCSettingsPanelsQuickSearchController new],
            [[NCSettingsPanelsTagsController alloc] initWithTagsStorage:NCAppDelegate.me.tagsStorage],
        ];
    }
    return self;
}

- (void)loadView
{
    self.view = [[NSView alloc] initWithFrame:NSZeroRect];
}

- (NSArray<NSViewController<PreferencesViewControllerProtocol> *> *)settingsPages
{
    return m_Pages;
}

- (NSString *)identifier
{
    return NSStringFromClass(self.class);
}

- (NSImage *)toolbarItemImage
{
    return [NSImage imageNamed:@"preferences.toolbar.panels"];
}

- (NSString *)toolbarItemLabel
{
    return NSLocalizedStringFromTable(@"Panels", @"Preferences", "General preferences tab title");
}

@end
