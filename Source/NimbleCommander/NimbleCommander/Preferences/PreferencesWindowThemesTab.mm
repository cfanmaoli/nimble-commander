// Copyright (C) 2017-2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#include "PreferencesWindowThemesTab.h"
#include "PreferencesWindowThemesControls.h"
#include "PreferencesWindowThemesTabAutomaticSwitchingSheet.h"
#include "PreferencesWindowThemesTabImportSheet.h"
#include "PreferencesWindowThemesTabModel.h"
#include "SettingsModernUI.h"
#include <Config/Json.h>
#include <NimbleCommander/Bootstrap/AppDelegate.h>
#include <NimbleCommander/Bootstrap/Config.h>
#include <NimbleCommander/Core/Theming/ThemePersistence.h>
#include <NimbleCommander/Core/Theming/ThemesManager.h>
#include <Panel/UI/PanelViewPresentationItemsColoringFilter.h>
#include <Utility/ObjCpp.h>
#include <Utility/StringExtras.h>
#include <algorithm>
#include <fstream>
#include <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

using namespace std::literals;
using nc::ThemePersistence;

static NSTableCellView *SpawnSectionTitle(NSString *_title)
{
    NSTextField *const tf = [NSTextField labelWithString:_title ?: @""];
    tf.font = [NSFont systemFontOfSize:13. weight:NSFontWeightSemibold];
    tf.translatesAutoresizingMaskIntoConstraints = false;
    NSTableCellView *const cv = [[NSTableCellView alloc] initWithFrame:NSZeroRect];
    [cv addSubview:tf];
    [NSLayoutConstraint activateConstraints:@[
        [tf.leadingAnchor constraintEqualToAnchor:cv.leadingAnchor],
        [tf.trailingAnchor constraintEqualToAnchor:cv.trailingAnchor],
        [tf.centerYAnchor constraintEqualToAnchor:cv.centerYAnchor],
    ]];
    return cv;
}

static NSTableCellView *SpawnEntryTitle(NSString *_title)
{
    NSTextField *const tf = [NSTextField labelWithString:_title ?: @""];
    tf.font = [NSFont systemFontOfSize:13.];
    tf.lineBreakMode = NSLineBreakByTruncatingTail;
    tf.translatesAutoresizingMaskIntoConstraints = false;
    NSTableCellView *const cv = [[NSTableCellView alloc] initWithFrame:NSZeroRect];
    [cv addSubview:tf];
    [NSLayoutConstraint activateConstraints:@[
        [tf.leadingAnchor constraintEqualToAnchor:cv.leadingAnchor],
        [tf.trailingAnchor constraintEqualToAnchor:cv.trailingAnchor],
        [tf.centerYAnchor constraintEqualToAnchor:cv.centerYAnchor],
    ]];
    return cv;
}

@interface PreferencesWindowThemesTab ()
@property(nonatomic) NSMenu *tableAdditionalMenu;
@property(nonatomic) NSSegmentedControl *tableButtons;
@property(nonatomic) NSTableView *themesTable;
@property(nonatomic) NSOutlineView *outlineView;
@end

@implementation PreferencesWindowThemesTab {
    NSArray *m_Nodes;
    nc::config::Document m_Doc;
    nc::ThemesManager *m_Manager;
    nc::ThemesManager::ObservationTicket m_ThemeObserver;
    std::vector<std::string> m_ThemeNames;
    size_t m_SelectedTheme;
    bool m_IgnoreThemeCursorChange;
    bool m_SelectedThemeCanBeRemoved;
    bool m_SelectedThemeCanBeReverted;
}

@synthesize tableAdditionalMenu;
@synthesize tableButtons;
@synthesize themesTable;
@synthesize outlineView;

- (instancetype)init
{
    self = [super initWithNibName:nil bundle:nil];
    if( self ) {
        m_IgnoreThemeCursorChange = false;
        m_SelectedThemeCanBeRemoved = false;
        m_SelectedThemeCanBeReverted = false;
        m_Manager = &NCAppDelegate.me.themesManager;
        [self loadThemesNames];
        [self loadSelectedDocument];

        __weak PreferencesWindowThemesTab *weak_self = self;
        m_ThemeObserver = m_Manager->ObserveChanges(nc::ThemesManager::Notifications::Name, [weak_self] {
            if( PreferencesWindowThemesTab *const strong_self = weak_self )
                [strong_self onThemeManagerThemeChanged];
        });

        m_Nodes = BuildThemeSettingsNodesTree();
    }
    return self;
}

- (void)loadThemesNames
{
    m_ThemeNames = m_Manager->ThemeNames();
    assert(!m_ThemeNames.empty()); // there should be at least 3 default themes!
    m_SelectedTheme = 0;
    const auto it = std::ranges::find(m_ThemeNames, m_Manager->SelectedThemeName());
    if( it != std::end(m_ThemeNames) )
        m_SelectedTheme = static_cast<size_t>(std::distance(std::begin(m_ThemeNames), it));
}

- (NSMenu *)buildAdditionalMenu
{
    NSMenu *const menu = [[NSMenu alloc] initWithTitle:@""];
    auto add_item = [&](NSString *_title_key, SEL _action) {
        NSMenuItem *const item =
            [[NSMenuItem alloc] initWithTitle:NSLocalizedStringFromTable(_title_key, @"Preferences", "")
                                       action:_action
                                keyEquivalent:@""];
        item.target = self;
        [menu addItem:item];
    };
    add_item(@"Revert theme", @selector(onRevertClicked:));
    add_item(@"Revert all themes", @selector(onRevertAllClicked:));
    add_item(@"Import theme...", @selector(onImportClicked:));
    add_item(@"Export theme...", @selector(onExportClicked:));
    [menu addItem:NSMenuItem.separatorItem];
    add_item(@"Configure automatic switching...", @selector(onConfigureAutomaticSwitching:));
    return menu;
}

- (void)loadView
{
    NSTableView *const themes_tbl = [[NSTableView alloc] initWithFrame:NSZeroRect];
    themes_tbl.style = NSTableViewStylePlain;
    themes_tbl.backgroundColor = NSColor.clearColor;
    themes_tbl.rowSizeStyle = NSTableViewRowSizeStyleCustom;
    themes_tbl.rowHeight = 26.;
    themes_tbl.intercellSpacing = NSMakeSize(0., 1.);
    themes_tbl.allowsMultipleSelection = false;
    themes_tbl.allowsEmptySelection = false;
    themes_tbl.allowsColumnSelection = false;
    themes_tbl.allowsColumnReordering = false;
    themes_tbl.allowsTypeSelect = false;
    themes_tbl.columnAutoresizingStyle = NSTableViewLastColumnOnlyAutoresizingStyle;

    NSTableColumn *const theme_col = [[NSTableColumn alloc] initWithIdentifier:@"Theme"];
    theme_col.width = 156.;
    theme_col.minWidth = 136.;
    theme_col.maxWidth = 220.;
    theme_col.title = NSLocalizedString(@"Theme", "Preferences window themes list");
    theme_col.resizingMask = NSTableColumnAutoresizingMask;
    theme_col.editable = false;
    [themes_tbl addTableColumn:theme_col];
    self.themesTable = themes_tbl;
    themes_tbl.dataSource = self;
    themes_tbl.delegate = self;

    NCSettingsTableScrollView *const themes_scroll =
        [[NCSettingsTableScrollView alloc] initWithDocumentView:themes_tbl];

    NSOutlineView *const outline = [[NSOutlineView alloc] initWithFrame:NSZeroRect];
    outline.style = NSTableViewStylePlain;
    outline.backgroundColor = NSColor.clearColor;
    outline.headerView = nil;
    outline.allowsMultipleSelection = false;
    outline.allowsEmptySelection = false;
    outline.allowsColumnSelection = false;
    outline.allowsColumnReordering = false;
    outline.allowsColumnResizing = false;
    outline.indentationPerLevel = 4.;
    outline.intercellSpacing = NSMakeSize(3., 2.);
    outline.columnAutoresizingStyle = NSTableViewLastColumnOnlyAutoresizingStyle;

    NSTableColumn *const title_col = [[NSTableColumn alloc] initWithIdentifier:@"title"];
    title_col.width = 164.;
    title_col.minWidth = 136.;
    title_col.maxWidth = 240.;
    title_col.resizingMask = NSTableColumnUserResizingMask;
    title_col.editable = false;
    [outline addTableColumn:title_col];
    outline.outlineTableColumn = title_col;

    NSTableColumn *const value_col = [[NSTableColumn alloc] initWithIdentifier:@"value"];
    value_col.width = 320.;
    value_col.minWidth = 240.;
    value_col.maxWidth = 10000.;
    value_col.resizingMask = NSTableColumnAutoresizingMask;
    value_col.editable = false;
    [outline addTableColumn:value_col];
    self.outlineView = outline;
    outline.dataSource = self;
    outline.delegate = self;

    NCSettingsTableScrollView *const outline_scroll = [[NCSettingsTableScrollView alloc] initWithDocumentView:outline];

    NSImage *const add_img = [NSImage imageWithSystemSymbolName:@"plus" accessibilityDescription:@"Add"]
                                 ?: [NSImage imageNamed:NSImageNameAddTemplate];
    NSImage *const remove_img = [NSImage imageWithSystemSymbolName:@"minus" accessibilityDescription:@"Remove"]
                                    ?: [NSImage imageNamed:NSImageNameRemoveTemplate];
    NSImage *const action_img = [NSImage imageWithSystemSymbolName:@"ellipsis" accessibilityDescription:@"More"]
                                    ?: [NSImage imageNamed:NSImageNameActionTemplate];
    NSSegmentedControl *const buttons =
        [NSSegmentedControl segmentedControlWithImages:@[add_img, remove_img, action_img]
                                          trackingMode:NSSegmentSwitchTrackingMomentary
                                                target:self
                                                action:@selector(onTableButtonClicked:)];
    buttons.translatesAutoresizingMaskIntoConstraints = false;
    buttons.segmentStyle = NSSegmentStyleSmallSquare;
    [buttons setWidth:26. forSegment:0];
    [buttons setWidth:26. forSegment:1];
    [buttons setWidth:26. forSegment:2];
    self.tableButtons = buttons;

    self.tableAdditionalMenu = [self buildAdditionalMenu];

    NCSettingsPageHeaderView *const header = [[NCSettingsPageHeaderView alloc] initWithFrame:NSZeroRect];
    header.translatesAutoresizingMaskIntoConstraints = false;
    [header setTitle:NSLocalizedStringFromTable(@"Themes", @"Preferences", "Themes pane header title")
            subtitle:NSLocalizedStringFromTable(@"Customize colors, fonts, and automatic light/dark switching.",
                                                @"Preferences",
                                                "Themes pane header subtitle")];

    NSView *const root = [[NSView alloc] initWithFrame:NSMakeRect(0., 0., 700., 460.)];
    [root addSubview:header];
    [root addSubview:themes_scroll];
    [root addSubview:buttons];
    [root addSubview:outline_scroll];

    [NSLayoutConstraint activateConstraints:@[
        [header.leadingAnchor constraintEqualToAnchor:root.leadingAnchor],
        [header.trailingAnchor constraintEqualToAnchor:root.trailingAnchor],
        [header.topAnchor constraintEqualToAnchor:root.topAnchor],

        [themes_scroll.leadingAnchor constraintEqualToAnchor:root.leadingAnchor],
        [themes_scroll.topAnchor constraintEqualToAnchor:header.bottomAnchor constant:12.],
        [themes_scroll.widthAnchor constraintEqualToConstant:158.],
        [themes_scroll.bottomAnchor constraintEqualToAnchor:buttons.topAnchor constant:-10.],

        [buttons.leadingAnchor constraintEqualToAnchor:themes_scroll.leadingAnchor],
        [buttons.bottomAnchor constraintEqualToAnchor:root.bottomAnchor],

        [outline_scroll.leadingAnchor constraintEqualToAnchor:themes_scroll.trailingAnchor constant:12.],
        [outline_scroll.trailingAnchor constraintEqualToAnchor:root.trailingAnchor],
        [outline_scroll.topAnchor constraintEqualToAnchor:header.bottomAnchor constant:12.],
        [outline_scroll.bottomAnchor constraintEqualToAnchor:root.bottomAnchor],
    ]];

    self.view = [[NCSettingsResponsiveContainerView alloc] initWithContentView:root
                                                                  minimumWidth:620.0
                                                                 minimumHeight:400.0
                                                                        insets:NSEdgeInsetsMake(10., 24., 20., 24.)];
}

- (void)viewDidLoad
{
    [super viewDidLoad];
    [self.themesTable sizeLastColumnToFit];
    [self.outlineView sizeLastColumnToFit];
    [self reloadAll];
    [self.outlineView expandItem:nil expandChildren:true];
}

- (void)onThemeManagerThemeChanged
{
    const auto new_theme_name = m_Manager->SelectedThemeName();
    if( m_SelectedTheme < m_ThemeNames.size() && new_theme_name == m_ThemeNames[m_SelectedTheme] )
        return;

    const auto it = std::ranges::find(m_ThemeNames, new_theme_name);
    if( it == std::end(m_ThemeNames) )
        return;
    m_SelectedTheme = static_cast<size_t>(std::distance(std::begin(m_ThemeNames), it));
    m_IgnoreThemeCursorChange = true;
    [self.themesTable selectRowIndexes:[NSIndexSet indexSetWithIndex:m_SelectedTheme] byExtendingSelection:false];
    m_IgnoreThemeCursorChange = false;
    [self reloadSelectedTheme];
}

- (NSInteger)numberOfRowsInTableView:(NSTableView *) [[maybe_unused]] _table_view
{
    assert(_table_view == self.themesTable);
    return static_cast<NSInteger>(m_ThemeNames.size());
}

- (NSString *)visualTitleForTheme:(size_t)_theme
{
    if( _theme >= m_ThemeNames.size() )
        return nil;
    const auto &name = m_ThemeNames[_theme];
    const auto ns_name = [NSString stringWithUTF8StdString:name];
    if( const auto auto_switching = m_Manager->AutomaticSwitching(); auto_switching.enabled ) {
        const bool is_light = auto_switching.light == name;
        const bool is_dark = auto_switching.dark == name;
        if( is_light && is_dark )
            return [NSString stringWithFormat:@"%@ 🔆🌙", ns_name];
        else if( is_light )
            return [NSString stringWithFormat:@"%@ 🔆", ns_name];
        else if( is_dark )
            return [NSString stringWithFormat:@"%@ 🌙", ns_name];
        else
            return ns_name;
    }
    return ns_name;
}

- (NSView *)tableView:(NSTableView *) [[maybe_unused]] _table_view
    viewForTableColumn:(NSTableColumn *) [[maybe_unused]] _table_column
                   row:(NSInteger)_row
{
    assert(_table_view == self.themesTable);
    assert(_table_column == [self.themesTable.tableColumns objectAtIndex:0]);
    if( _row < 0 || _row >= static_cast<NSInteger>(m_ThemeNames.size()) )
        return nil;
    NSTableCellView *const cell = [[NSTableCellView alloc] initWithFrame:NSZeroRect];
    NSTextField *const tf = [NSTextField labelWithString:[self visualTitleForTheme:_row] ?: @""];
    tf.translatesAutoresizingMaskIntoConstraints = false;
    tf.font = [NSFont systemFontOfSize:13.];
    tf.lineBreakMode = NSLineBreakByTruncatingTail;
    [cell addSubview:tf];
    cell.textField = tf;
    [NSLayoutConstraint activateConstraints:@[
        [tf.leadingAnchor constraintEqualToAnchor:cell.leadingAnchor constant:8.],
        [tf.trailingAnchor constraintEqualToAnchor:cell.trailingAnchor constant:-8.],
        [tf.centerYAnchor constraintEqualToAnchor:cell.centerYAnchor],
    ]];
    return cell;
}

- (void)tableViewSelectionDidChange:(NSNotification *) [[maybe_unused]] _notification
{
    assert(_notification.object == self.themesTable);
    if( m_IgnoreThemeCursorChange )
        return;
    if( self.themesTable.selectedRow < 0 )
        return;
    const size_t row = static_cast<size_t>(self.themesTable.selectedRow);
    if( row >= m_ThemeNames.size() )
        return;

    m_Manager->SelectTheme(m_ThemeNames[row]);
}

- (NSString *)identifier
{
    return NSStringFromClass(self.class);
}

- (NSImage *)toolbarItemImage
{
    return [NSImage imageNamed:@"preferences.toolbar.themes"];
}

- (NSString *)toolbarItemLabel
{
    return NSLocalizedStringFromTable(@"Themes", @"Preferences", "General preferences tab title");
}

- (NSInteger)outlineView:(NSOutlineView *) [[maybe_unused]] outlineView numberOfChildrenOfItem:(nullable id)item
{
    if( item == nil )
        return m_Nodes.count;
    if( auto n = nc::objc_cast<PreferencesWindowThemesTabGroupNode>(item) )
        return n.children.count;
    return 0;
}

- (id)outlineView:(NSOutlineView *) [[maybe_unused]] outlineView child:(NSInteger)index ofItem:(nullable id)item
{
    if( auto n = nc::objc_cast<PreferencesWindowThemesTabGroupNode>(item) )
        return n.children[index];
    return m_Nodes[index];
}

- (BOOL)outlineView:(NSOutlineView *) [[maybe_unused]] outlineView isItemExpandable:(id)item
{
    return nc::objc_cast<PreferencesWindowThemesTabGroupNode>(item) != nil;
}

- (nullable NSView *)outlineView:(NSOutlineView *) [[maybe_unused]] outlineView
              viewForTableColumn:(nullable NSTableColumn *)tableColumn
                            item:(id)item
{
    if( auto n = nc::objc_cast<PreferencesWindowThemesTabGroupNode>(item) ) {
        if( [tableColumn.identifier isEqualToString:@"title"] )
            return SpawnSectionTitle(n.title);

        return nil;
    }
    if( auto i = nc::objc_cast<PreferencesWindowThemesTabItemNode>(item) ) {
        if( [tableColumn.identifier isEqualToString:@"title"] )
            return SpawnEntryTitle(i.title);

        if( [tableColumn.identifier isEqualToString:@"value"] ) {
            if( i.type == PreferencesWindowThemesTabItemType::Color ) {
                auto v = [[PreferencesWindowThemesTabColorControl alloc] initWithFrame:NSRect{}];
                if( NSColor *color = [self colorForEntry:i.entry.c_str()] )
                    v.color = color;
                v.action = @selector(onColorChanged:);
                v.target = self;
                return v;
            }
            if( i.type == PreferencesWindowThemesTabItemType::Font ) {
                auto v = [[PreferencesWindowThemesTabFontControl alloc] initWithFrame:NSRect{}];
                v.font = ThemePersistence::ExtractFont(self.selectedThemeFrontend, i.entry.c_str());
                v.action = @selector(onFontChanged:);
                v.target = self;
                return v;
            }
            if( i.type == PreferencesWindowThemesTabItemType::UInt ) {
                auto v = [[PreferencesWindowThemesTabUIntControl alloc] initWithFrame:NSRect{}];
                if( auto val = ThemePersistence::ExtractUInt(self.selectedThemeFrontend, i.entry.c_str()) ) {
                    v.value = val.value();
                }
                v.action = @selector(onUIntChanged:);
                v.target = self;
                return v;
            }
            if( i.type == PreferencesWindowThemesTabItemType::ColoringRules ) {
                auto v = [[PreferencesWindowThemesTabColoringRulesControl alloc] initWithFrame:NSRect{}];
                v.rules = ThemePersistence::ExtractRules(self.selectedThemeFrontend, i.entry.c_str());
                v.action = @selector(onColoringRulesChanged:);
                v.target = self;
                return v;
            }
            if( i.type == PreferencesWindowThemesTabItemType::Appearance ) {
                auto v = [[PreferencesWindowThemesAppearanceControl alloc] initWithFrame:NSRect{}];
                v.themeAppearance = ThemePersistence::ExtractAppearance(self.selectedThemeFrontend, i.entry.c_str());
                v.action = @selector(onAppearanceChanged:);
                v.target = self;
                /* due to a issue with MAS review proccess the following compromise decision was
                 made: let choosing UI appearance only for *non* standard themes.
                 It (hopefuly) will reduce astonishment when user changes UI appearance of *current*
                 theme instead of choosing a needed theme instead.
                 */
                v.enabled = !m_SelectedThemeCanBeReverted;

                return v;
            }
            if( i.type == PreferencesWindowThemesTabItemType::ThemeTitle ) {
                NSTextField *const v = [[NSTextField alloc] initWithFrame:NSZeroRect];
                const auto &doc = self.selectedThemeFrontend;
                const char *const key = i.entry.c_str();
                NSString *title = @"";
                if( doc.IsObject() && doc.HasMember(key) && doc[key].IsString() )
                    title = [NSString stringWithUTF8StdString:doc[key].GetString()] ?: @"";
                v.stringValue = title;
                v.bordered = false;
                v.drawsBackground = false;
                v.editable = true;
                v.enabled = m_SelectedThemeCanBeRemoved;
                v.usesSingleLineMode = true;
                v.lineBreakMode = NSLineBreakByTruncatingHead;
                v.delegate = self;
                return v;
            }
        }
    }

    return nil;
}

- (void)onAppearanceChanged:(id)sender
{
    if( const auto v = nc::objc_cast<PreferencesWindowThemesAppearanceControl>(sender) ) {
        const auto row = [self.outlineView rowForView:v];
        const id item = [self.outlineView itemAtRow:row];
        if( const auto node = nc::objc_cast<PreferencesWindowThemesTabItemNode>(item) )
            [self commitChangedValue:ThemePersistence::EncodeAppearance(v.themeAppearance) forKey:node.entry];
    }
}

- (void)onColoringRulesChanged:(id)sender
{
    if( const auto v = nc::objc_cast<PreferencesWindowThemesTabColoringRulesControl>(sender) ) {
        const auto row = [self.outlineView rowForView:v];
        const id item = [self.outlineView itemAtRow:row];
        if( const auto node = nc::objc_cast<PreferencesWindowThemesTabItemNode>(item) )
            [self commitChangedValue:ThemePersistence::EncodeRules(v.rules) forKey:node.entry];
    }
}

- (void)onColorChanged:(id)sender
{
    if( const auto v = nc::objc_cast<PreferencesWindowThemesTabColorControl>(sender) ) {
        const auto row = [self.outlineView rowForView:v];
        const id item = [self.outlineView itemAtRow:row];
        if( const auto node = nc::objc_cast<PreferencesWindowThemesTabItemNode>(item) )
            [self commitChangedValue:ThemePersistence::EncodeColor(v.color) forKey:node.entry];
    }
}

- (void)onFontChanged:(id)sender
{
    if( const auto v = nc::objc_cast<PreferencesWindowThemesTabFontControl>(sender) ) {
        const auto row = [self.outlineView rowForView:v];
        const id item = [self.outlineView itemAtRow:row];
        if( const auto node = nc::objc_cast<PreferencesWindowThemesTabItemNode>(item) )
            [self commitChangedValue:ThemePersistence::EncodeFont(v.font) forKey:node.entry];
    }
}

- (void)onUIntChanged:(id)sender
{
    if( const auto v = nc::objc_cast<PreferencesWindowThemesTabUIntControl>(sender) ) {
        const auto row = [self.outlineView rowForView:v];
        const id item = [self.outlineView itemAtRow:row];
        if( const auto node = nc::objc_cast<PreferencesWindowThemesTabItemNode>(item) )
            [self commitChangedValue:ThemePersistence::EncodeUInt(v.value) forKey:node.entry];
    }
}

- (const nc::config::Document &)selectedThemeFrontend
{
    return m_Doc;
}

- (nullable NSColor *)colorForEntry:(const char *)entry
{
    if( NSColor *color = ThemePersistence::ExtractColor(self.selectedThemeFrontend, entry) )
        return color;
    if( m_SelectedTheme >= m_ThemeNames.size() )
        return nil;
    const auto &theme_name = m_ThemeNames[m_SelectedTheme];
    std::string backup_name = "Light";
    if( m_Manager->HasDefaultSettings(theme_name) )
        backup_name = theme_name;
    else if( ThemePersistence::ExtractAppearance(self.selectedThemeFrontend, "themeAppearance") ==
             nc::ThemeAppearance::Dark )
        backup_name = "Dark";
    if( auto backup = m_Manager->BackupThemeData(backup_name) )
        return ThemePersistence::ExtractColor(*backup, entry);
    return nil;
}

- (void)commitChangedValue:(const nc::config::Value &)_value forKey:(const std::string &)_key
{
    if( m_SelectedTheme >= m_ThemeNames.size() )
        return;
    const auto &theme_name = m_ThemeNames[m_SelectedTheme];
    m_Manager->SetThemeValue(theme_name, _key, _value);
}

- (CGFloat)outlineView:(NSOutlineView *) [[maybe_unused]] outlineView heightOfRowByItem:(id)item
{
    if( auto i = nc::objc_cast<PreferencesWindowThemesTabItemNode>(item) )
        if( i.type == PreferencesWindowThemesTabItemType::ColoringRules )
            return 140.;

    return 22.;
}

- (void)loadSelectedDocument
{
    if( m_SelectedTheme >= m_ThemeNames.size() )
        return;
    const auto &theme_name = m_ThemeNames[m_SelectedTheme];
    m_Doc.CopyFrom(*m_Manager->ThemeData(theme_name));

    m_SelectedThemeCanBeRemoved = m_Manager->CanBeRemoved(theme_name);
    m_SelectedThemeCanBeReverted = m_Manager->HasDefaultSettings(theme_name);
    [self.tableButtons setEnabled:m_SelectedThemeCanBeRemoved forSegment:1];
}

- (void)onTableButtonClicked:(id) [[maybe_unused]] sender
{
    const auto segment = self.tableButtons.selectedSegment;
    if( segment == 0 ) {
        const auto theme_name = m_ThemeNames.at(m_SelectedTheme);
        const auto new_name = m_Manager->SuitableNameForNewTheme(theme_name);
        if( m_Manager->AddTheme(new_name, self.selectedThemeFrontend) ) {
            [self reloadAll];
            m_Manager->SelectTheme(new_name);
        }
    }
    else if( segment == 1 ) {
        if( NCSettingsConfirmDestructive(
                NSLocalizedString(@"Are you sure you want to remove this theme?",
                                  "Asking user for confirmation on erasing custom theme - message"),
                NSLocalizedString(@"You can’t undo this action.",
                                  "Asking user for confirmation on erasing custom theme - informative text")) ) {
            const auto theme_name = m_ThemeNames.at(m_SelectedTheme);
            if( m_Manager->RemoveTheme(theme_name) )
                [self reloadAll];
        }
    }
    else if( segment == 2 ) {
        [self onDisplayAdditionalMenu];
    }
}

- (void)onDisplayAdditionalMenu
{
    const NSRect b = self.tableButtons.bounds;
    const NSPoint origin = NSMakePoint(b.size.width - [self.tableButtons widthForSegment:2] - 3., b.size.height + 3.);
    [self.tableAdditionalMenu popUpMenuPositioningItem:nil atLocation:origin inView:self.tableButtons];
}

- (void)onRevertClicked:(id) [[maybe_unused]] sender
{
    if( NCSettingsConfirmDestructive(
            NSLocalizedString(@"Are you sure you want to revert the changes of this theme?",
                              "Asking user for confirmation on reverting a standard theme - message"),
            NSLocalizedString(@"You can’t undo this action.",
                              "Asking user for confirmation on reverting a standard theme - informative text")) ) {
        const auto &theme_name = m_ThemeNames.at(m_SelectedTheme);
        if( m_Manager->DiscardThemeChanges(theme_name) ) {
            [self reloadSelectedTheme];
        }
    }
}

- (void)onRevertAllClicked:(id) [[maybe_unused]] sender
{
    if( NCSettingsConfirmDestructive(
            NSLocalizedString(@"Are you sure you want to revert all built-in themes to their defaults?",
                              "Asking user for confirmation on reverting all standard themes - message"),
            NSLocalizedString(@"Custom themes will be kept. You can’t undo this action.",
                              "Asking user for confirmation on reverting all standard themes - informative text")) ) {
        if( m_Manager->DiscardAllThemesChanges() ) {
            [self reloadAll];
        }
    }
}

- (void)onExportClicked:(id) [[maybe_unused]] sender
{
    const auto &theme_name = m_ThemeNames.at(m_SelectedTheme);
    if( auto v = m_Manager->ThemeData(theme_name) ) {
        const std::string json = nc::config::SerializeJSON(*v, true);

        NSSavePanel *const panel = [NSSavePanel savePanel];
        panel.nameFieldStringValue = [NSString stringWithUTF8StdString:theme_name];
        panel.allowedContentTypes = @[UTTypeJSON];
        panel.allowsOtherFileTypes = false;
        panel.directoryURL = [NSFileManager.defaultManager URLForDirectory:NSDesktopDirectory
                                                                  inDomain:NSUserDomainMask
                                                         appropriateForURL:nil
                                                                    create:false
                                                                     error:nil];
        if( [panel runModal] == NSModalResponseOK )
            if( panel.URL != nil ) {
                NSData *const data = [NSData dataWithBytes:json.data() length:json.size()];
                [data writeToURL:panel.URL atomically:true];
            }
    }
}

- (void)importThemeWithURL:(NSURL *)url
{
    if( NSData *const d = [NSData dataWithContentsOfURL:url] ) {
        if( d.length == 0 || d.bytes == nullptr )
            return;
        const std::string str{static_cast<const char *>(d.bytes), d.length};

        auto parsed = nc::config::ParseJSON(str, true);
        if( !parsed )
            return;
        auto doc = std::make_shared<nc::config::Document>(std::move(*parsed.value));

        PreferencesWindowThemesTabImportSheet *const sheet = [[PreferencesWindowThemesTabImportSheet alloc] init];
        sheet.importAsName = url.lastPathComponent.stringByDeletingPathExtension;

        __weak PreferencesWindowThemesTab *weak_self = self;
        [sheet beginSheetForWindow:self.view.window
                 completionHandler:^(NSModalResponse returnCode) {
                   PreferencesWindowThemesTab *const strong_self = weak_self;
                   if( !strong_self || returnCode != NSModalResponseOK )
                       return;
                   if( sheet.overwriteCurrentTheme && strong_self->m_SelectedTheme >= strong_self->m_ThemeNames.size() )
                       return;

                   const auto name = sheet.overwriteCurrentTheme
                                         ? strong_self->m_ThemeNames[strong_self->m_SelectedTheme]
                                         : std::string(sheet.importAsName.UTF8String ?: "");

                   const bool result = sheet.overwriteCurrentTheme ? strong_self->m_Manager->ImportThemeData(name, *doc)
                                                                   : strong_self->m_Manager->AddTheme(name, *doc);

                   if( result )
                       [strong_self reloadAll];
                 }];
    }
}

- (void)onImportClicked:(id) [[maybe_unused]] sender
{
    NSOpenPanel *const panel = [NSOpenPanel openPanel];
    panel.allowedContentTypes = @[UTTypeJSON];
    panel.allowsOtherFileTypes = false;
    if( [panel runModal] == NSModalResponseOK && panel.URL != nil ) {
        NSURL *const url = panel.URL;
        __weak PreferencesWindowThemesTab *weak_self = self;
        dispatch_to_main_queue_after(200ms, [weak_self, url] {
            if( PreferencesWindowThemesTab *const strong_self = weak_self )
                [strong_self importThemeWithURL:url];
        });
    }
}

- (void)reloadAll
{
    [self loadThemesNames];
    m_IgnoreThemeCursorChange = true;
    [self.themesTable reloadData];
    [self.themesTable selectRowIndexes:[NSIndexSet indexSetWithIndex:m_SelectedTheme] byExtendingSelection:false];
    m_IgnoreThemeCursorChange = false;
    [self reloadSelectedTheme];
}

- (void)reloadSelectedTheme
{
    [self loadSelectedDocument];
    [self.outlineView reloadData];
}

- (void)controlTextDidEndEditing:(NSNotification *)obj
{
    NSTextField *const tf = nc::objc_cast<NSTextField>(obj.object);
    if( !tf )
        return;

    const auto row = [self.outlineView rowForView:tf];
    const id item = [self.outlineView itemAtRow:row];
    if( const auto node = nc::objc_cast<PreferencesWindowThemesTabItemNode>(item) ) {
        if( node.type == PreferencesWindowThemesTabItemType::ThemeTitle ) {
            const auto theme_name = m_ThemeNames.at(m_SelectedTheme);
            if( m_Manager->RenameTheme(theme_name, tf.stringValue.UTF8String ?: "") )
                [self reloadAll];
            else
                tf.stringValue = [NSString stringWithUTF8StdString:theme_name];
        }
    }
}

- (BOOL)validateMenuItem:(NSMenuItem *)_item
{
    if( _item.menu != self.tableAdditionalMenu )
        return false;
    if( _item.action == @selector(onRevertClicked:) )
        return m_SelectedThemeCanBeReverted;
    if( _item.action == @selector(onRevertAllClicked:) )
        return m_Manager->HasAnyModifiedDefaultTheme();
    return true;
}

- (void)onConfigureAutomaticSwitching:(id) [[maybe_unused]] sender
{
    const auto current = m_Manager->AutomaticSwitching();
    PreferencesWindowThemesTabAutomaticSwitchingSheet *const sheet =
        [[PreferencesWindowThemesTabAutomaticSwitchingSheet alloc] initWithSwitchingSettings:current
                                                                               andThemeNames:m_ThemeNames];

    __weak PreferencesWindowThemesTab *weak_self = self;
    [sheet beginSheetForWindow:self.view.window
             completionHandler:^(NSModalResponse _rc) {
               PreferencesWindowThemesTab *const strong_self = weak_self;
               if( !strong_self || _rc != NSModalResponseOK )
                   return;
               const auto new_settings = sheet.settings;
               if( new_settings == current )
                   return;
               strong_self->m_Manager->SetAutomaticSwitching(new_settings);
               [strong_self reloadAll];
             }];
}

@end
