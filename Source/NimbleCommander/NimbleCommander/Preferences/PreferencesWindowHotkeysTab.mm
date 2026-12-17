// Copyright (C) 2014-2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#include "PreferencesWindowHotkeysTab.h"
#include "SettingsModernUI.h"
#include <NimbleCommander/Bootstrap/Config.h>
#include <Utility/ActionsShortcutsManager.h>
#include <Base/debug.h>
#include <Base/dispatch_cpp.h>
#import <GTMHotKeyTextField/GTMHotKeyTextField.h>
#include <Panel/ExternalTools.h>
#include <NimbleCommander/States/FilePanels/CommandPalette.h>
#include <Utility/FunctionKeysPass.h>
#include <Utility/NSMenu+Hierarchical.h>
#include <Utility/NSMenu+ActionsShortcutsManager.h>
#include <Utility/ObjCpp.h>
#include <Utility/StringExtras.h>
#include <algorithm>
#include <numeric>
#include <ranges>
#include <any>

using nc::panel::ExternalTool;
using nc::utility::ActionShortcut;
using nc::utility::ActionsShortcutsManager;

static const auto g_ConfigForceFn = "general.alwaysUseFnKeysAsFunctional";

static NSString *ComposeVerboseMenuItemTitle(NSMenuItem *_item);
static NSString *ComposeVerboseNonMenuActionTitle(const std::string &_action);
static NSString *ComposeExternalToolTitle(const ExternalTool &_et, unsigned _index);
static NSString *LabelTitleForAction(const std::string &_action, NSMenuItem *_item_for_tag);

namespace {

struct ActionShortcutNode {
    std::pair<std::string, int> tag;
    ActionsShortcutsManager::Shortcuts current_shortcuts;
    ActionsShortcutsManager::Shortcuts default_shortcuts;
    NSString *label = @"";
    bool is_menu_action = false;
    bool has_submenu = false;
    bool is_customized = false;
    bool participates_in_conflicts = true;
    bool is_conflicted = false;
};

struct ToolShortcutNode {
    std::shared_ptr<const ExternalTool> tool;
    NSString *label;
    int tool_index;
    bool is_customized;
    bool is_conflicted;
};

enum class SourceType : uint8_t {
    All,
    Customized,
    Conflicts
};

NSButton *MakeSourceFilterButton(NSString *_title_key, bool _selected, id _target, SEL _action)
{
    NSString *const title = NSLocalizedStringFromTable(_title_key, @"Preferences", "");
    NSButton *const btn = [NSButton buttonWithTitle:title target:_target action:_action];
    btn.translatesAutoresizingMaskIntoConstraints = false;
    btn.bezelStyle = NSBezelStyleRecessed;
    btn.buttonType = NSButtonTypePushOnPushOff;
    btn.controlSize = NSControlSizeSmall;
    btn.font = [NSFont systemFontOfSize:12. weight:NSFontWeightMedium];
    btn.refusesFirstResponder = true;
    btn.alternateTitle = title;
    btn.state = _selected ? NSControlStateValueOn : NSControlStateValueOff;
    [btn.widthAnchor constraintGreaterThanOrEqualToConstant:44.].active = true;
    return btn;
}

} // namespace

@interface PreferencesWindowHotkeysTab () <NSMenuItemValidation, NSSearchFieldDelegate>

@property(nonatomic) NSTableView *table;
@property(nonatomic) NSButton *forceFnButton;
@property(nonatomic) NSSearchField *filterTextField;
@property(nonatomic) NSButton *sourceAllButton;
@property(nonatomic) NSButton *sourceCustomizedButton;
@property(nonatomic) NSButton *sourceConflictsButton;
@property(nonatomic) NSTableColumn *firstShortcutColumn;
@property(nonatomic) NSTableColumn *secondShortcutColumn;
@property(nonatomic) NSTableColumn *thirdShortcutColumn;
@property(nonatomic) NSTableColumn *fourthShortcutColumn;
@property(nonatomic) NSMenu *headerMenu;

@property(nonatomic) SourceType sourceType;

@end

@implementation PreferencesWindowHotkeysTab {
    std::vector<std::pair<std::string, int>> m_Shortcuts;
    std::function<nc::panel::ExternalToolsStorage &()> m_ToolsStorage;
    nc::panel::ExternalToolsStorage::ObservationTicket m_ToolsObserver;
    nc::config::Token m_ForceFnObserver;
    std::vector<std::shared_ptr<const ExternalTool>> m_Tools;
    std::vector<std::any> m_AllNodes;
    std::vector<std::any> m_SourceNodes;
    std::vector<std::any> m_FilteredNodes;
    SourceType m_SourceType;
    nc::utility::ActionsShortcutsManager *m_ActionsShortcutsManager;
    NSString *m_LastFilter;
}

@synthesize sourceType = m_SourceType;
@synthesize table;
@synthesize forceFnButton;
@synthesize filterTextField;
@synthesize sourceAllButton;
@synthesize sourceCustomizedButton;
@synthesize sourceConflictsButton;
@synthesize firstShortcutColumn;
@synthesize secondShortcutColumn;
@synthesize thirdShortcutColumn;
@synthesize fourthShortcutColumn;
@synthesize headerMenu;

- (id)initWithToolsStorage:(std::function<nc::panel::ExternalToolsStorage &()>)_tool_storage
    actionsShortcutsManager:(nc::utility::ActionsShortcutsManager &)_actions_shortcuts_manager
{
    self = [super initWithNibName:nil bundle:nil];
    if( self ) {
        m_SourceType = SourceType::All;
        m_LastFilter = @"";
        m_ToolsStorage = std::move(_tool_storage);
        m_ActionsShortcutsManager = &_actions_shortcuts_manager;
        m_Shortcuts = m_ActionsShortcutsManager->AllShortcuts();

        // remove shortcuts whichs are absent in main menu
        const auto absent = [](auto &_t) {
            if( _t.first.find_first_of("menu.") != 0 )
                return false;
            const auto menu_item = [NSApp.mainMenu itemWithTagHierarchical:_t.second];
            return menu_item == nil || menu_item.isHidden;
        };
        std::erase_if(m_Shortcuts, absent);
    }
    return self;
}

- (void)rebuildAll
{
    [self buildData];
    [self buildSourceNodes];
    [self buildFilteredNodes];
    [self.table reloadData];
}

// At this moment Viewer's hotkey mechanism completely bypasses the normal Cocoa menu-driven
// hotkeys system and does manual hotkeys processing. This allows having the same hotkeys as
// used for many Panel actions, but legally speaking these actions are unaccessible (grayed) and
// should beep instead.
static bool ParticipatesInConflicts(const std::string &_action_name)
{
    // The command palette handles its own hotkeys while it's open, before the menu.
    if( _action_name.starts_with("palette.") )
        return false;
    // Only actions starting with "viewer." should not participate in conflicts resolution.
    return _action_name.find_first_of("viewer.") != 0;
}

- (void)buildData
{
    m_AllNodes.clear();
    ankerl::unordered_dense::map<nc::utility::ActionShortcut, int> counts;
    ankerl::unordered_dense::map<nc::utility::ActionShortcut, int> palette_counts; // within an open palette
    for( auto &v : m_Shortcuts ) {
        if( v.first == "menu.file.open_with_submenu" || v.first == "menu.file.always_open_with_submenu" ) {
            // Skip the menu items that are actually placeholders for submenus as shortcuts don't work for them.
            // At least for now.
            continue;
        }

        const auto menu_item = [NSApp.mainMenu itemWithTagHierarchical:v.second];

        ActionShortcutNode shortcut;
        shortcut.tag = v;
        shortcut.label = LabelTitleForAction(v.first, menu_item);
        shortcut.current_shortcuts = m_ActionsShortcutsManager->ShortcutsFromTag(v.second).value();
        shortcut.default_shortcuts = m_ActionsShortcutsManager->DefaultShortcutsFromTag(v.second).value();
        shortcut.is_menu_action = v.first.find_first_of("menu.") == 0;
        shortcut.is_customized = shortcut.current_shortcuts != shortcut.default_shortcuts;
        shortcut.has_submenu = menu_item != nil && menu_item.hasSubmenu;
        shortcut.participates_in_conflicts = ParticipatesInConflicts(v.first);
        if( shortcut.participates_in_conflicts ) {
            for( auto &sc : shortcut.current_shortcuts )
                counts[sc]++;
        }
        if( nc::panel::command_palette::IsPaletteHotkey(v.first) )
            for( auto &sc : shortcut.current_shortcuts )
                palette_counts[sc]++;

        m_AllNodes.emplace_back(std::move(shortcut));
    }
    for( int i = 0, e = static_cast<int>(m_Tools.size()); i != e; ++i ) {
        const auto &v = m_Tools[i];
        ToolShortcutNode shortcut;
        shortcut.tool = v;
        shortcut.tool_index = i;
        shortcut.label = ComposeExternalToolTitle(*v, i);
        shortcut.is_customized = bool(v->m_Shorcut);
        m_AllNodes.emplace_back(std::move(shortcut));
        counts[v->m_Shorcut]++;
    }

    int conflicts_amount = 0;
    for( auto &v : m_AllNodes ) {
        if( auto node = std::any_cast<ActionShortcutNode>(&v) ) {
            const bool palette_conflict =
                nc::panel::command_palette::IsPaletteHotkey(node->tag.first) &&
                std::ranges::any_of(node->current_shortcuts, [&](auto &_sc) { return palette_counts[_sc] > 1; });
            if( !node->participates_in_conflicts && !palette_conflict )
                continue;
            node->is_conflicted = palette_conflict || std::ranges::any_of(node->current_shortcuts,
                                                                          [&](auto &_sc) { return counts[_sc] > 1; });
            if( node->is_conflicted )
                conflicts_amount++;
        }
        if( auto node = std::any_cast<ToolShortcutNode>(&v) ) {
            node->is_conflicted = node->tool->m_Shorcut && counts[node->tool->m_Shorcut] > 1;
            if( node->is_conflicted )
                conflicts_amount++;
        }
    }

    if( conflicts_amount ) {
        auto fmt = NSLocalizedString(@"Conflicts (%@)", "");
        self.sourceConflictsButton.title = [NSString stringWithFormat:fmt, @(conflicts_amount)];
    }
    else {
        self.sourceConflictsButton.title = self.sourceConflictsButton.alternateTitle;
    }

    if( NSTableColumn *const flag_col = [self.table tableColumnWithIdentifier:@"flag"] ) {
        const bool should_hide = (conflicts_amount == 0);
        if( flag_col.hidden != should_hide ) {
            flag_col.hidden = should_hide;
            [self.table sizeToFit];
        }
    }
}

- (void)buildSourceNodes
{
    if( m_SourceType == SourceType::All ) {
        m_SourceNodes = m_AllNodes;
    }
    if( m_SourceType == SourceType::Customized ) {
        m_SourceNodes.clear();
        for( auto &v : m_AllNodes ) {
            if( auto node = std::any_cast<ActionShortcutNode>(&v) )
                if( node->is_customized )
                    m_SourceNodes.emplace_back(v);
            if( auto node = std::any_cast<ToolShortcutNode>(&v) )
                if( node->is_customized )
                    m_SourceNodes.emplace_back(v);
        }
    }
    if( m_SourceType == SourceType::Conflicts ) {
        m_SourceNodes.clear();
        for( auto &v : m_AllNodes ) {
            if( auto node = std::any_cast<ActionShortcutNode>(&v) )
                if( node->is_conflicted )
                    m_SourceNodes.emplace_back(v);
            if( auto node = std::any_cast<ToolShortcutNode>(&v) )
                if( node->is_conflicted )
                    m_SourceNodes.emplace_back(v);
        }
    }
}

- (NSMenu *)buildHeaderMenu
{
    NSMenu *const menu = [[NSMenu alloc] initWithTitle:@""];
    auto add_col_item = [&](NSTableColumn *_col, NSInteger _tag, bool _enabled) {
        NSMenuItem *const item = [[NSMenuItem alloc] initWithTitle:_col.title
                                                            action:_enabled ? @selector(onToggleShortcutColumn:) : nil
                                                     keyEquivalent:@""];
        item.target = self;
        item.tag = _tag;
        item.state = _col.hidden ? NSControlStateValueOff : NSControlStateValueOn;
        item.enabled = _enabled;
        [menu addItem:item];
    };
    add_col_item(self.firstShortcutColumn, 0, false);
    add_col_item(self.secondShortcutColumn, 1, true);
    add_col_item(self.thirdShortcutColumn, 2, true);
    add_col_item(self.fourthShortcutColumn, 3, true);
    return menu;
}

- (NSTableColumn *)shortcutColumnForMenuTag:(NSInteger)_tag
{
    switch( _tag ) {
        case 0:
            return self.firstShortcutColumn;
        case 1:
            return self.secondShortcutColumn;
        case 2:
            return self.thirdShortcutColumn;
        case 3:
            return self.fourthShortcutColumn;
        default:
            return nil;
    }
}

- (void)onToggleShortcutColumn:(NSMenuItem *)_sender
{
    if( NSTableColumn *const col = [self shortcutColumnForMenuTag:_sender.tag] ) {
        col.hidden = !col.hidden;
        [self.table sizeToFit];
    }
}

- (BOOL)validateMenuItem:(NSMenuItem *)_item
{
    if( _item.menu != self.headerMenu )
        return false;
    if( NSTableColumn *const col = [self shortcutColumnForMenuTag:_item.tag] ) {
        _item.state = col.hidden ? NSControlStateValueOff : NSControlStateValueOn;
        return _item.tag != 0;
    }
    return false;
}

- (void)loadView
{
    m_Tools = m_ToolsStorage().GetAllTools();

    __weak PreferencesWindowHotkeysTab *weak_self = self;
    m_ToolsObserver = m_ToolsStorage().ObserveChanges([weak_self] {
        dispatch_to_main_queue([weak_self] {
            PreferencesWindowHotkeysTab *const strong_self = weak_self;
            if( !strong_self )
                return;
            strong_self->m_Tools = strong_self->m_ToolsStorage().GetAllTools();
            [strong_self rebuildAll];
        });
    });

    self.sourceAllButton = MakeSourceFilterButton(@"All", true, self, @selector(onSourceButtonClicked:));
    self.sourceCustomizedButton = MakeSourceFilterButton(@"Customized", false, self, @selector(onSourceButtonClicked:));
    self.sourceConflictsButton = MakeSourceFilterButton(@"Conflicts", false, self, @selector(onSourceButtonClicked:));

    NSSearchField *const filter = [[NSSearchField alloc] initWithFrame:NSZeroRect];
    filter.translatesAutoresizingMaskIntoConstraints = false;
    filter.controlSize = NSControlSizeSmall;
    filter.font = [NSFont systemFontOfSize:12.];
    filter.placeholderString = NSLocalizedStringFromTable(@"Filter", @"Preferences", "");
    filter.sendsWholeSearchString = false;
    filter.delegate = self;
    filter.target = self;
    filter.action = @selector(onFilterChanged:);
    self.filterTextField = filter;

    NSTableView *const tbl = [[NSTableView alloc] initWithFrame:NSZeroRect];
    tbl.style = NSTableViewStylePlain;
    tbl.backgroundColor = NSColor.clearColor;
    tbl.usesAlternatingRowBackgroundColors = true;
    tbl.allowsMultipleSelection = false;
    tbl.allowsColumnReordering = false;
    tbl.columnAutoresizingStyle = NSTableViewFirstColumnOnlyAutoresizingStyle;
    tbl.rowSizeStyle = NSTableViewRowSizeStyleCustom;
    tbl.rowHeight = 18.;
    tbl.intercellSpacing = NSMakeSize(3., 2.);

    NSTableColumn *const action_col = [[NSTableColumn alloc] initWithIdentifier:@"action"];
    action_col.title = NSLocalizedStringFromTable(@"Action", @"Preferences", "");
    action_col.width = 400.;
    action_col.minWidth = 200.;
    action_col.maxWidth = 10000.;
    action_col.resizingMask = NSTableColumnAutoresizingMask;
    [tbl addTableColumn:action_col];

    auto make_shortcut_col = [&](NSString *_ident, NSString *_title_key, bool _hidden) {
        NSTableColumn *const col = [[NSTableColumn alloc] initWithIdentifier:_ident];
        col.title = NSLocalizedStringFromTable(_title_key, @"Preferences", "");
        col.width = 92.;
        col.minWidth = 82.;
        col.maxWidth = 120.;
        col.resizingMask = NSTableColumnNoResizing;
        col.hidden = _hidden;
        [tbl addTableColumn:col];
        return col;
    };
    self.firstShortcutColumn = make_shortcut_col(@"first", @"Primary", false);
    self.secondShortcutColumn = make_shortcut_col(@"second", @"Secondary", false);
    self.thirdShortcutColumn = make_shortcut_col(@"third", @"Third", true);
    self.fourthShortcutColumn = make_shortcut_col(@"fourth", @"Fourth", true);

    NSTableColumn *const flag_col = [[NSTableColumn alloc] initWithIdentifier:@"flag"];
    flag_col.title = @"";
    flag_col.width = 20.;
    flag_col.minWidth = 20.;
    flag_col.maxWidth = 20.;
    flag_col.resizingMask = NSTableColumnNoResizing;
    [tbl addTableColumn:flag_col];

    self.headerMenu = [self buildHeaderMenu];
    tbl.headerView.menu = self.headerMenu;
    self.table = tbl;
    tbl.dataSource = self;
    tbl.delegate = self;

    NCSettingsTableScrollView *const scroll = [[NCSettingsTableScrollView alloc] initWithDocumentView:tbl];

    NSButton *const force_fn = [NSButton
        checkboxWithTitle:NSLocalizedStringFromTable(@"Always use the Fn buttons as F1 ... F19", @"Preferences", "")
                   target:self
                   action:@selector(onForceFnChanged:)];
    force_fn.translatesAutoresizingMaskIntoConstraints = false;
    force_fn.font = [NSFont systemFontOfSize:13.];
    force_fn.state = GlobalConfig().GetBool(g_ConfigForceFn) ? NSControlStateValueOn : NSControlStateValueOff;
    if( nc::base::AmISandboxed() )
        force_fn.hidden = true;
    self.forceFnButton = force_fn;

    m_ForceFnObserver = GlobalConfig().Observe(g_ConfigForceFn, [weak_self] {
        dispatch_to_main_queue([weak_self] {
            if( PreferencesWindowHotkeysTab *const strong_self = weak_self ) {
                strong_self.forceFnButton.state =
                    GlobalConfig().GetBool(g_ConfigForceFn) ? NSControlStateValueOn : NSControlStateValueOff;
            }
        });
    });

    NSButton *const defaults_btn = [NSButton buttonWithTitle:NSLocalizedStringFromTable(@"Defaults", @"Preferences", "")
                                                      target:self
                                                      action:@selector(OnDefaults:)];
    defaults_btn.translatesAutoresizingMaskIntoConstraints = false;
    defaults_btn.bezelStyle = NSBezelStylePush;
    defaults_btn.font = [NSFont systemFontOfSize:13. weight:NSFontWeightMedium];

    NSView *const root = [[NSView alloc] initWithFrame:NSMakeRect(0., 0., 700., 420.)];
    [root addSubview:self.sourceAllButton];
    [root addSubview:self.sourceCustomizedButton];
    [root addSubview:self.sourceConflictsButton];
    [root addSubview:filter];
    [root addSubview:scroll];
    [root addSubview:force_fn];
    [root addSubview:defaults_btn];

    [NSLayoutConstraint activateConstraints:@[
        [self.sourceAllButton.leadingAnchor constraintEqualToAnchor:root.leadingAnchor],
        [self.sourceAllButton.centerYAnchor constraintEqualToAnchor:filter.centerYAnchor],

        [self.sourceCustomizedButton.leadingAnchor constraintEqualToAnchor:self.sourceAllButton.trailingAnchor
                                                                  constant:4.],
        [self.sourceCustomizedButton.centerYAnchor constraintEqualToAnchor:filter.centerYAnchor],

        [self.sourceConflictsButton.leadingAnchor constraintEqualToAnchor:self.sourceCustomizedButton.trailingAnchor
                                                                 constant:4.],
        [self.sourceConflictsButton.centerYAnchor constraintEqualToAnchor:filter.centerYAnchor],

        [filter.topAnchor constraintEqualToAnchor:root.topAnchor],
        [filter.trailingAnchor constraintEqualToAnchor:root.trailingAnchor],
        [filter.leadingAnchor constraintGreaterThanOrEqualToAnchor:self.sourceConflictsButton.trailingAnchor
                                                          constant:12.],
        [filter.widthAnchor constraintEqualToConstant:180.],

        [scroll.leadingAnchor constraintEqualToAnchor:root.leadingAnchor],
        [scroll.trailingAnchor constraintEqualToAnchor:root.trailingAnchor],
        [scroll.topAnchor constraintEqualToAnchor:filter.bottomAnchor constant:10.],
        [scroll.bottomAnchor constraintEqualToAnchor:defaults_btn.topAnchor constant:-12.],

        [force_fn.leadingAnchor constraintEqualToAnchor:root.leadingAnchor],
        [force_fn.centerYAnchor constraintEqualToAnchor:defaults_btn.centerYAnchor],
        [force_fn.trailingAnchor constraintLessThanOrEqualToAnchor:defaults_btn.leadingAnchor constant:-12.],

        [defaults_btn.trailingAnchor constraintEqualToAnchor:root.trailingAnchor],
        [defaults_btn.bottomAnchor constraintEqualToAnchor:root.bottomAnchor],
        [defaults_btn.widthAnchor constraintGreaterThanOrEqualToConstant:80.],
    ]];

    [self rebuildAll];
    [self.table sizeToFit];

    self.view = [[NCSettingsResponsiveContainerView alloc] initWithContentView:root
                                                                  minimumWidth:620.0
                                                                 minimumHeight:400.0
                                                                        insets:NSEdgeInsetsMake(10., 24., 20., 24.)];
}

- (void)viewDidLayout
{
    [super viewDidLayout];
    [self.table sizeToFit];
}

- (NSString *)identifier
{
    return NSStringFromClass(self.class);
}

- (NSImage *)toolbarItemImage
{
    return [NSImage imageNamed:@"preferences.toolbar.hotkeys"];
}

- (NSString *)toolbarItemLabel
{
    return NSLocalizedStringFromTable(@"Hotkeys", @"Preferences", "General preferences tab title");
}

- (NSInteger)numberOfRowsInTableView:(NSTableView *) [[maybe_unused]] tableView
{
    return static_cast<NSInteger>(m_FilteredNodes.size());
}

- (GTMHotKeyTextField *)makeDefaultGTMHotKeyTextField
{
    GTMHotKeyTextField *const text_field = [[GTMHotKeyTextField alloc] initWithFrame:NSZeroRect];
    text_field.drawsBackground = false;
    text_field.bordered = false;
    text_field.font = [NSFont systemFontOfSize:[NSFont systemFontSizeForControlSize:NSControlSizeRegular]];
    [text_field.cell setSendsActionOnEndEditing:true];
    text_field.editable = true;
    text_field.allowsEditingTextAttributes = false;
    text_field.alignment = NSTextAlignmentNatural;
    text_field.lineBreakMode = NSLineBreakByClipping;
    text_field.enabled = true;
    return text_field;
}

static NSTableCellView *SpawnActionLabelCell(NSString *_text, NSString *_tooltip)
{
    NSTableCellView *const cell = [[NSTableCellView alloc] initWithFrame:NSZeroRect];
    NSTextField *const tf = [NSTextField labelWithString:_text ?: @""];
    tf.translatesAutoresizingMaskIntoConstraints = false;
    tf.font = [NSFont systemFontOfSize:13.];
    tf.toolTip = _tooltip;
    tf.lineBreakMode = NSLineBreakByTruncatingTail;
    [cell addSubview:tf];
    cell.textField = tf;
    [NSLayoutConstraint activateConstraints:@[
        [tf.leadingAnchor constraintEqualToAnchor:cell.leadingAnchor constant:8.],
        [tf.trailingAnchor constraintEqualToAnchor:cell.trailingAnchor constant:-6.],
        [tf.centerYAnchor constraintEqualToAnchor:cell.centerYAnchor],
    ]];
    return cell;
}

static NSView *SpawnLabelForAction(const ActionShortcutNode &_action)
{
    return SpawnActionLabelCell(_action.label, [NSString stringWithUTF8StdString:_action.tag.first]);
}

static NSView *SpawnLabelForTool(const ToolShortcutNode &_node)
{
    return SpawnActionLabelCell(_node.label, [NSString stringWithUTF8StdString:_node.tool->m_ExecutablePath]);
}

static NSImageView *SpawnCautionSign()
{
    NSImageView *const iv = [[NSImageView alloc] initWithFrame:NSZeroRect];
    iv.image = [NSImage imageNamed:@"AlertCaution"];
    return iv;
}

- (NSView *)tableView:(NSTableView *) [[maybe_unused]] _table_view
    viewForTableColumn:(NSTableColumn *)_table_column
                   row:(NSInteger)_row
{
    if( _row >= 0 && _row < static_cast<NSInteger>(m_FilteredNodes.size()) ) {
        if( auto node = std::any_cast<ActionShortcutNode>(&m_FilteredNodes[_row]) ) {
            if( [_table_column.identifier isEqualToString:@"action"] ) {
                return SpawnLabelForAction(*node);
            }

            const std::array columns{self.firstShortcutColumn,
                                     self.secondShortcutColumn,
                                     self.thirdShortcutColumn,
                                     self.fourthShortcutColumn};
            if( auto it = std::ranges::find(columns, _table_column); it != columns.end() ) {
                const size_t shortcut_idx = std::distance(columns.begin(), it);

                const auto key_text_field = [self makeDefaultGTMHotKeyTextField];
                assert(key_text_field);
                key_text_field.action = @selector(onHKChanged:);
                key_text_field.target = self;
                key_text_field.tag = node->tag.second;

                const ActionShortcut default_shortcut = node->default_shortcuts.size() > shortcut_idx
                                                            ? node->default_shortcuts[shortcut_idx]
                                                            : ActionShortcut{};
                const ActionShortcut current_shortcut = node->current_shortcuts.size() > shortcut_idx
                                                            ? node->current_shortcuts[shortcut_idx]
                                                            : ActionShortcut{};
                const auto field_cell = nc::objc_cast<GTMHotKeyTextFieldCell>(key_text_field.cell);
                field_cell.hotKey = [GTMHotKey hotKeyWithKey:current_shortcut.Key()
                                                   modifiers:current_shortcut.modifiers];
                field_cell.defaultHotKey = [GTMHotKey hotKeyWithKey:default_shortcut.Key()
                                                          modifiers:default_shortcut.modifiers];
                field_cell.menuHotKey = node->is_menu_action && shortcut_idx == 0;

                if( node->is_customized )
                    field_cell.font = [NSFont boldSystemFontOfSize:field_cell.font.pointSize];
                if( node->has_submenu )
                    key_text_field.enabled = false;

                return key_text_field;
            }

            if( [_table_column.identifier isEqualToString:@"flag"] ) {
                return node->is_conflicted ? SpawnCautionSign() : nil;
            }
        }
        if( auto node = std::any_cast<ToolShortcutNode>(&m_FilteredNodes[_row]) ) {
            if( [_table_column.identifier isEqualToString:@"action"] ) {
                return SpawnLabelForTool(*node);
            }
            if( [_table_column.identifier isEqualToString:@"first"] ) {
                const auto &tool = *node->tool;
                const auto key_text_field = [self makeDefaultGTMHotKeyTextField];
                assert(key_text_field);
                key_text_field.action = @selector(onToolHKChanged:);
                key_text_field.target = self;
                key_text_field.tag = node->tool_index;

                const auto field_cell = nc::objc_cast<GTMHotKeyTextFieldCell>(key_text_field.cell);
                field_cell.hotKey = [GTMHotKey hotKeyWithKey:tool.m_Shorcut.Key() modifiers:tool.m_Shorcut.modifiers];
                field_cell.defaultHotKey = [GTMHotKey hotKeyWithKey:tool.m_Shorcut.Key()
                                                          modifiers:tool.m_Shorcut.modifiers];
                if( node->is_customized )
                    field_cell.font = [NSFont boldSystemFontOfSize:field_cell.font.pointSize];

                return key_text_field;
            }
            if( [_table_column.identifier isEqualToString:@"flag"] ) {
                return node->is_conflicted ? SpawnCautionSign() : nil;
            }
        }
    }
    return nil;
}

- (nc::utility::ActionShortcut)shortcutFromGTMHotKey:(GTMHotKey *)_key
{
    const auto key = _key.key.length > 0 ? [_key.key characterAtIndex:0] : static_cast<uint16_t>(0);
    return ActionsShortcutsManager::Shortcut(key, _key.modifiers);
}

- (void)onToolHKChanged:(id)sender
{
    if( auto tf = nc::objc_cast<GTMHotKeyTextField>(sender) ) {
        if( auto gtm_hk = nc::objc_cast<GTMHotKeyTextFieldCell>(tf.cell).hotKey ) {
            const NSInteger tool_index = tf.tag;
            const auto hk = [self shortcutFromGTMHotKey:gtm_hk];
            if( tool_index >= 0 && tool_index < static_cast<NSInteger>(m_Tools.size()) ) {
                const auto &tool = m_Tools[tool_index];
                if( hk != tool->m_Shorcut ) {
                    ExternalTool changed_tool = *tool;
                    changed_tool.m_Shorcut = hk;
                    m_ToolsStorage().ReplaceTool(changed_tool, tool_index);
                }
            }
        }
    }
}

- (void)onHKChanged:(id)sender
{
    GTMHotKeyTextField *const tf = nc::objc_cast<GTMHotKeyTextField>(sender);
    if( !tf )
        return;

    GTMHotKey *const hk = nc::objc_cast<GTMHotKeyTextFieldCell>(tf.cell).hotKey;
    if( !hk )
        return;

    const ActionShortcut updated_shortcut = [self shortcutFromGTMHotKey:hk];

    const long column = [self.table columnForView:tf];
    if( column < 1 )
        return;

    const size_t shortcut_idx = column - 1; // primary shortcut is the column #1

    const int tag = static_cast<int>(tf.tag);

    const std::optional<std::string_view> action = m_ActionsShortcutsManager->ActionFromTag(tag);
    if( !action )
        return;
    if( !nc::panel::command_palette::CanAssignShortcut(*action, updated_shortcut) ) {
        NSBeep();
        [self rebuildAll]; // shows the previous shortcut again
        return;
    }

    const std::optional<ActionsShortcutsManager::Shortcuts> current_shortcuts =
        m_ActionsShortcutsManager->ShortcutsFromTag(tag);
    if( !current_shortcuts )
        return;

    std::vector<ActionShortcut> updated_shortcuts(current_shortcuts->begin(), current_shortcuts->end());

    if( shortcut_idx < updated_shortcuts.size() )
        updated_shortcuts[shortcut_idx] = updated_shortcut;
    else
        updated_shortcuts.push_back(updated_shortcut);

    if( m_ActionsShortcutsManager->SetShortcutsOverride(*action, updated_shortcuts) ) {
        [NSApp.mainMenu nc_setMenuItemShortcutsWithActionsShortcutsManager:*m_ActionsShortcutsManager];
    }

    // Rebuild everything just in case the shortcut was a duplicate that ASM filtered out
    [self rebuildAll];
}

- (void)OnDefaults:(id) [[maybe_unused]] sender
{
    NSAlert *const alert = [[NSAlert alloc] init];
    alert.messageText =
        NSLocalizedStringFromTable(@"Are you sure you want to reset hotkeys to defaults?",
                                   @"Preferences",
                                   "Message text asking if user really wants to reset hotkeys to defaults");
    alert.informativeText = NSLocalizedStringFromTable(@"This will clear any custom hotkeys.",
                                                       @"Preferences",
                                                       "Informative text when user wants to reset hotkeys to defaults");
    [alert addButtonWithTitle:NSLocalizedString(@"OK", "")];
    [alert addButtonWithTitle:NSLocalizedString(@"Cancel", "")];
    [[alert.buttons objectAtIndex:0] setKeyEquivalent:@""];
    if( [alert runModal] == NSAlertFirstButtonReturn ) {
        m_ActionsShortcutsManager->RevertToDefaults();
        [NSApp.mainMenu nc_setMenuItemShortcutsWithActionsShortcutsManager:*m_ActionsShortcutsManager];
        [self rebuildAll];
    }
}

- (void)onForceFnChanged:(id) [[maybe_unused]] sender
{
    const bool enabled = (self.forceFnButton.state == NSControlStateValueOn);
    GlobalConfig().Set(g_ConfigForceFn, enabled);
    if( enabled )
        nc::utility::FunctionalKeysPass::Instance().Enable();
    else
        nc::utility::FunctionalKeysPass::Instance().Disable();
}

- (void)applyFilterIfChanged
{
    NSString *const current = self.filterTextField.stringValue ?: @"";
    if( [current isEqualToString:m_LastFilter] )
        return;
    m_LastFilter = [current copy];
    [self buildFilteredNodes];
    [self.table reloadData];
}

- (void)onFilterChanged:(id) [[maybe_unused]] _sender
{
    [self applyFilterIfChanged];
}

- (void)controlTextDidChange:(NSNotification *) [[maybe_unused]] obj
{
    [self applyFilterIfChanged];
}

static bool ValidateNodeForFilter(const std::any &_node, NSString *_filter)
{
    if( auto node = std::any_cast<ActionShortcutNode>(&_node) ) {
        const auto label = node->label;
        if( [label rangeOfString:_filter options:NSCaseInsensitiveSearch].length != 0 )
            return true;

        const auto scid = [NSString stringWithUTF8StdString:node->tag.first];
        if( [scid rangeOfString:_filter options:NSCaseInsensitiveSearch].length != 0 )
            return true;

        return std::ranges::any_of(node->current_shortcuts, [&](const ActionShortcut &_sc) {
            const auto pretty_hotkey = _sc.PrettyString();
            return [pretty_hotkey rangeOfString:_filter options:NSCaseInsensitiveSearch].length != 0;
        });
    }
    if( auto node = std::any_cast<ToolShortcutNode>(&_node) ) {
        const auto label = node->label;
        if( [label rangeOfString:_filter options:NSCaseInsensitiveSearch].length != 0 )
            return true;

        const auto pretty_hotkey = node->tool->m_Shorcut.PrettyString();
        if( [pretty_hotkey rangeOfString:_filter options:NSCaseInsensitiveSearch].length != 0 )
            return true;

        const auto app_path = [NSString stringWithUTF8StdString:node->tool->m_ExecutablePath];
        return [app_path rangeOfString:_filter options:NSCaseInsensitiveSearch].length != 0;
    }

    return false;
}

- (void)buildFilteredNodes
{
    const auto filter = self.filterTextField.stringValue;
    if( !filter || filter.length == 0 ) {
        m_FilteredNodes = m_SourceNodes;
    }
    else {
        m_FilteredNodes.clear();
        for( auto &v : m_SourceNodes )
            if( ValidateNodeForFilter(v, filter) )
                m_FilteredNodes.emplace_back(v);
    }
}

- (void)onSourceButtonClicked:(id)sender
{
    SourceType required = SourceType::All;
    if( sender == self.sourceAllButton ) {
        required = SourceType::All;
        self.sourceAllButton.state = NSControlStateValueOn;
        self.sourceCustomizedButton.state = NSControlStateValueOff;
        self.sourceConflictsButton.state = NSControlStateValueOff;
    }
    else if( sender == self.sourceCustomizedButton ) {
        required = SourceType::Customized;
        self.sourceAllButton.state = NSControlStateValueOff;
        self.sourceCustomizedButton.state = NSControlStateValueOn;
        self.sourceConflictsButton.state = NSControlStateValueOff;
    }
    else if( sender == self.sourceConflictsButton ) {
        required = SourceType::Conflicts;
        self.sourceAllButton.state = NSControlStateValueOff;
        self.sourceCustomizedButton.state = NSControlStateValueOff;
        self.sourceConflictsButton.state = NSControlStateValueOn;
    }
    self.sourceType = required;
}

- (void)setSourceType:(SourceType)sourceType
{
    if( m_SourceType == sourceType )
        return;

    m_SourceType = sourceType;
    [self buildSourceNodes];
    [self buildFilteredNodes];
    [self.table reloadData];
}

@end

static NSString *LabelTitleForAction(const std::string &_action, NSMenuItem *_item_for_tag)
{
    if( const auto menu_item_title = ComposeVerboseMenuItemTitle(_item_for_tag) )
        return menu_item_title;
    else if( const auto action_title = ComposeVerboseNonMenuActionTitle(_action) )
        return action_title;
    else
        return [NSString stringWithUTF8StdString:_action];
}

static NSString *ComposeVerboseMenuItemTitle(NSMenuItem *_item)
{
    if( !_item )
        return nil;

    NSString *title = _item.title;

    NSMenuItem *current = _item.parentItem;
    while( current ) {
        title = [NSString stringWithFormat:@"%@ ▶ %@", current.title, title];
        current = current.parentItem;
    }

    return title;
}

static NSString *ComposeVerboseNonMenuActionTitle(const std::string &_action)
{
    [[clang::no_destroy]] static const ankerl::unordered_dense::map<std::string, NSString *> titles = {
        {"panel.move_up", NSLocalizedString(@"File Panels ▶ Move Up", "")},
        {"panel.move_down", NSLocalizedString(@"File Panels ▶ Move Down", "")},
        {"panel.move_left", NSLocalizedString(@"File Panels ▶ Move Left", "")},
        {"panel.move_right", NSLocalizedString(@"File Panels ▶ Move Right", "")},
        {"panel.move_first", NSLocalizedString(@"File Panels ▶ Move to the First Element", "")},
        {"panel.scroll_first", NSLocalizedString(@"File Panels ▶ Scroll to the First Element", "")},
        {"panel.move_last", NSLocalizedString(@"File Panels ▶ Move to the Last Element", "")},
        {"panel.scroll_last", NSLocalizedString(@"File Panels ▶ Scroll to the Last Element", "")},
        {"panel.move_next_page", NSLocalizedString(@"File Panels ▶ Move to the Next Page", "")},
        {"panel.scroll_next_page", NSLocalizedString(@"File Panels ▶ Scroll to the Next Page", "")},
        {"panel.move_prev_page", NSLocalizedString(@"File Panels ▶ Move to the Previous Page", "")},
        {"panel.scroll_prev_page", NSLocalizedString(@"File Panels ▶ Scroll to the Previous Page", "")},
        {"panel.move_next_and_invert_selection",
         NSLocalizedString(@"File Panels ▶ Toggle Selection and Move Down", "")},
        {"panel.invert_item_selection", NSLocalizedString(@"File Panels ▶ Toggle Selection", "")},
        {"panel.go_root", NSLocalizedString(@"File Panels ▶ Go to Root / Directory", "")},
        {"panel.go_home", NSLocalizedString(@"File Panels ▶ Go to Home ~ Directory", "")},
        {"panel.show_preview", NSLocalizedString(@"File Panels ▶ Show Preview", "")},
        {"panel.go_into_enclosing_folder", NSLocalizedString(@"File Panels ▶ Go to Enclosing Folder", "")},
        {"panel.go_into_folder", NSLocalizedString(@"File Panels ▶ Go Into Folder", "")},
        {"panel.show_previous_tab", NSLocalizedString(@"File Panels ▶ Show Previous Tab", "")},
        {"panel.show_next_tab", NSLocalizedString(@"File Panels ▶ Show Next Tab", "")},
        {"panel.show_tab_no_1", NSLocalizedString(@"File Panels ▶ Show Tab №1", "")},
        {"panel.show_tab_no_2", NSLocalizedString(@"File Panels ▶ Show Tab №2", "")},
        {"panel.show_tab_no_3", NSLocalizedString(@"File Panels ▶ Show Tab №3", "")},
        {"panel.show_tab_no_4", NSLocalizedString(@"File Panels ▶ Show Tab №4", "")},
        {"panel.show_tab_no_5", NSLocalizedString(@"File Panels ▶ Show Tab №5", "")},
        {"panel.show_tab_no_6", NSLocalizedString(@"File Panels ▶ Show Tab №6", "")},
        {"panel.show_tab_no_7", NSLocalizedString(@"File Panels ▶ Show Tab №7", "")},
        {"panel.show_tab_no_8", NSLocalizedString(@"File Panels ▶ Show Tab №8", "")},
        {"panel.show_tab_no_9", NSLocalizedString(@"File Panels ▶ Show Tab №9", "")},
        {"panel.show_tab_no_10", NSLocalizedString(@"File Panels ▶ Show Tab №10", "")},
        {"panel.focus_left_panel", NSLocalizedString(@"File Panels ▶ Focus Left Panel", "")},
        {"panel.focus_right_panel", NSLocalizedString(@"File Panels ▶ Focus Right Panel", "")},
        {"panel.show_context_menu", NSLocalizedString(@"File Panels ▶ Show Context Menu", "")},
        {"panel.open_with_palette", NSLocalizedString(@"File Panels ▶ Command Palette", "")},
        {"viewer.toggle_text", NSLocalizedString(@"Viewer ▶ Toggle Text", "")},
        {"viewer.toggle_hex", NSLocalizedString(@"Viewer ▶ Toggle Hex", "")},
        {"viewer.toggle_preview", NSLocalizedString(@"Viewer ▶ Toggle Preview", "")},
        {"viewer.show_settings", NSLocalizedString(@"Viewer ▶ Show Settings", "")},
        {"viewer.show_goto", NSLocalizedString(@"Viewer ▶ Show GoTo", "")},
        {"viewer.refresh", NSLocalizedString(@"Viewer ▶ Refresh", "")},
        {"palette.previous_section", NSLocalizedString(@"Command Palette ▶ Previous Section", "")},
        {"palette.next_section", NSLocalizedString(@"Command Palette ▶ Next Section", "")},
        {"palette.section_start", NSLocalizedString(@"Command Palette ▶ Start of Section", "")},
        {"palette.section_end", NSLocalizedString(@"Command Palette ▶ End of Section", "")},
        {"palette.target_selection", NSLocalizedString(@"Command Palette ▶ Act on Selection", "")},
        {"palette.target_panel_folder", NSLocalizedString(@"Command Palette ▶ Act on Panel Folder", "")},
    };

    if( const auto it = titles.find(_action); it != titles.end() )
        return it->second;

    return nil;
}

static NSString *ComposeExternalToolTitle(const ExternalTool &_et, unsigned _index)
{
    return [NSString
        stringWithFormat:NSLocalizedString(@"Tools ▶ %@", ""),
                         (_et.m_Title.empty() ? [NSString stringWithFormat:NSLocalizedString(@"Tool #%u", ""), _index]
                                              : [NSString stringWithUTF8StdString:_et.m_Title])];
}
