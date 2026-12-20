// Copyright (C) 2013-2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#include "PreferencesWindowPanelsTabInternal.h"
#include <Utility/ObjCpp.h>
#include <Utility/StringExtras.h>
#include <algorithm>
#include <ranges>

using namespace nc::panel;
using namespace nc::prefs::panels;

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

- (instancetype)initWithServices:(const nc::AppServices &)_services
{
    self = [super initWithNibName:nil bundle:nil];
    if( self ) {
        m_LayoutsStorage = _services.panel_layouts;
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
