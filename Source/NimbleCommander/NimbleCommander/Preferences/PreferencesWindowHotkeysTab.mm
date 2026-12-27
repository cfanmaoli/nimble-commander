// Copyright (C) 2014-2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#include "PreferencesWindowHotkeysTab.h"
#include "HotkeyScopes.h"
#include "SettingsModernUI.h"
#include <Base/KeyCodes.h>
#include <Base/debug.h>
#include <Base/dispatch_cpp.h>
#include <NimbleCommander/Bootstrap/Config.h>
#include <NimbleCommander/States/FilePanels/CommandPalette.h>
#include <Panel/ExternalTools.h>
#include <Utility/ActionsShortcutsManager.h>
#include <Utility/FunctionKeysPass.h>
#include <Utility/NSMenu+ActionsShortcutsManager.h>
#include <Utility/NSMenu+Hierarchical.h>
#include <Utility/ObjCpp.h>
#include <Utility/Pinyin.h>
#include <Utility/StringExtras.h>
#include <algorithm>
#include <any>
#include <array>
#include <charconv>
#include <functional>
#include <numeric>
#include <ranges>

using nc::panel::ExternalTool;
using nc::utility::ActionShortcut;
using nc::utility::ActionsShortcutsManager;
using nc::utility::ShortcutRecordDisposition;
using nc::utility::ShortcutRecordResult;

static const auto g_ConfigForceFn = "general.alwaysUseFnKeysAsFunctional";

static NSString *ComposeVerboseMenuItemTitle(NSMenuItem *_item);
static NSString *ComposeVerboseNonMenuActionTitle(const std::string &_action);
static NSString *ComposeExternalToolTitle(const ExternalTool &_et, unsigned _index);
static NSString *LabelTitleForAction(const std::string &_action, NSMenuItem *_item_for_tag);

// Native pure-AppKit shortcut recorder view (replaces legacy Carbon-backed GTMHotKeyTextField).
// Renders a Studio-style keycap pill in idle mode, hover affordance on empty slots, and an
// accent-ringed recording state with inline SF Symbol revert & clear buttons.
@interface NCShortcutRecorderView : NSView

@property(nonatomic) ActionShortcut shortcut;
@property(nonatomic) ActionShortcut defaultShortcut;
@property(nonatomic) bool menuHotKey;
@property(nonatomic) bool customized;
@property(nonatomic) bool conflicted;
@property(nonatomic) bool enabled;
@property(nonatomic, copy) void (^onShortcutChanged)(ActionShortcut _shortcut);

@end

@implementation NCShortcutRecorderView {
    ActionShortcut m_Shortcut;
    ActionShortcut m_DefaultShortcut;
    bool m_MenuHotKey;
    bool m_Customized;
    bool m_Conflicted;
    bool m_Enabled;
    bool m_Recording;
    bool m_Hovered;

    NSView *m_PillView;
    NSTextField *m_Label;
    NSStackView *m_ButtonsStack;
    NSButton *m_RevertButton;
    NSButton *m_ClearButton;
    NSTrackingArea *m_TrackingArea;
}

@synthesize shortcut = m_Shortcut;
@synthesize defaultShortcut = m_DefaultShortcut;
@synthesize menuHotKey = m_MenuHotKey;
@synthesize customized = m_Customized;
@synthesize conflicted = m_Conflicted;
@synthesize enabled = m_Enabled;
@synthesize onShortcutChanged;

static NSButton *MakeInlineRecorderIconButton(NSString *_symbol_name, NSString *_tooltip, id _target, SEL _action)
{
    NSButton *const btn = [[NSButton alloc] initWithFrame:NSZeroRect];
    btn.translatesAutoresizingMaskIntoConstraints = false;
    btn.bordered = false;
    btn.bezelStyle = NSBezelStyleInline;
    btn.imagePosition = NSImageOnly;
    btn.refusesFirstResponder = true;
    btn.toolTip = _tooltip;
    btn.target = _target;
    btn.action = _action;
    NSImageSymbolConfiguration *const cfg = [NSImageSymbolConfiguration configurationWithPointSize:10.5
                                                                                            weight:NSFontWeightMedium];
    NSImage *const img = [NSImage imageWithSystemSymbolName:_symbol_name accessibilityDescription:_tooltip];
    btn.image = [img imageWithSymbolConfiguration:cfg];
    btn.contentTintColor = NSColor.secondaryLabelColor;
    [NSLayoutConstraint activateConstraints:@[
        [btn.widthAnchor constraintEqualToConstant:16.],
        [btn.heightAnchor constraintEqualToConstant:16.],
    ]];
    return btn;
}

- (instancetype)initWithFrame:(NSRect)_frame
{
    self = [super initWithFrame:_frame];
    if( self ) {
        m_Enabled = true;

        m_PillView = [[NSView alloc] initWithFrame:NSZeroRect];
        m_PillView.translatesAutoresizingMaskIntoConstraints = false;
        m_PillView.wantsLayer = true;
        m_PillView.layer.cornerRadius = 5.5;
        m_PillView.layer.masksToBounds = true;
        [self addSubview:m_PillView];

        m_Label = [NSTextField labelWithString:@""];
        m_Label.translatesAutoresizingMaskIntoConstraints = false;
        m_Label.alignment = NSTextAlignmentCenter;
        m_Label.lineBreakMode = NSLineBreakByTruncatingTail;
        m_Label.maximumNumberOfLines = 1;
        [m_PillView addSubview:m_Label];

        m_RevertButton = MakeInlineRecorderIconButton(
            @"arrow.counterclockwise",
            NSLocalizedStringFromTable(@"Revert to Default", @"Preferences", "Tooltip for revert shortcut button"),
            self,
            @selector(onRevertClicked:));
        m_RevertButton.hidden = true;

        m_ClearButton = MakeInlineRecorderIconButton(
            @"xmark.circle.fill",
            NSLocalizedStringFromTable(@"Clear Shortcut", @"Preferences", "Tooltip for clear shortcut button"),
            self,
            @selector(onClearClicked:));
        m_ClearButton.hidden = true;

        m_ButtonsStack = [NSStackView stackViewWithViews:@[m_RevertButton, m_ClearButton]];
        m_ButtonsStack.translatesAutoresizingMaskIntoConstraints = false;
        m_ButtonsStack.orientation = NSUserInterfaceLayoutOrientationHorizontal;
        m_ButtonsStack.alignment = NSLayoutAttributeCenterY;
        m_ButtonsStack.spacing = 1.;
        m_ButtonsStack.detachesHiddenViews = true;
        [m_ButtonsStack setContentHuggingPriority:NSLayoutPriorityRequired
                                   forOrientation:NSLayoutConstraintOrientationHorizontal];
        [m_ButtonsStack setContentCompressionResistancePriority:NSLayoutPriorityRequired
                                                 forOrientation:NSLayoutConstraintOrientationHorizontal];
        [m_PillView addSubview:m_ButtonsStack];

        [NSLayoutConstraint activateConstraints:@[
            [m_PillView.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:2.],
            [m_PillView.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-2.],
            [m_PillView.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
            [m_PillView.heightAnchor constraintEqualToConstant:22.],

            [m_Label.leadingAnchor constraintEqualToAnchor:m_PillView.leadingAnchor constant:6.],
            [m_Label.trailingAnchor constraintEqualToAnchor:m_ButtonsStack.leadingAnchor constant:-2.],
            [m_Label.centerYAnchor constraintEqualToAnchor:m_PillView.centerYAnchor],

            [m_ButtonsStack.trailingAnchor constraintEqualToAnchor:m_PillView.trailingAnchor constant:-4.],
            [m_ButtonsStack.centerYAnchor constraintEqualToAnchor:m_PillView.centerYAnchor],
        ]];

        [self updateAppearance];
    }
    return self;
}

- (void)dealloc
{
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

- (void)viewDidMoveToWindow
{
    [super viewDidMoveToWindow];
    [NSNotificationCenter.defaultCenter removeObserver:self name:NSWindowDidResignKeyNotification object:nil];
    if( self.window != nil ) {
        [NSNotificationCenter.defaultCenter addObserver:self
                                               selector:@selector(windowDidResignKey:)
                                                   name:NSWindowDidResignKeyNotification
                                                 object:self.window];
    }
    if( m_Hovered ) {
        m_Hovered = false;
        [self updateAppearance];
    }
}

- (void)updateTrackingAreas
{
    [super updateTrackingAreas];
    if( m_TrackingArea != nil )
        [self removeTrackingArea:m_TrackingArea];
    m_TrackingArea = [[NSTrackingArea alloc]
        initWithRect:self.bounds
             options:NSTrackingMouseEnteredAndExited | NSTrackingActiveInKeyWindow | NSTrackingInVisibleRect
               owner:self
            userInfo:nil];
    [self addTrackingArea:m_TrackingArea];

    bool now_hovered = false;
    if( m_Enabled && self.window != nil && self.window.isKeyWindow ) {
        const NSPoint pt = [self convertPoint:self.window.mouseLocationOutsideOfEventStream fromView:nil];
        now_hovered = NSPointInRect(pt, self.visibleRect);
    }
    if( m_Hovered != now_hovered ) {
        m_Hovered = now_hovered;
        [self updateAppearance];
    }
}

- (void)mouseEntered:(NSEvent *) [[maybe_unused]] _event
{
    if( !m_Enabled )
        return;
    m_Hovered = true;
    [self updateAppearance];
}

- (void)mouseExited:(NSEvent *) [[maybe_unused]] _event
{
    if( m_Hovered ) {
        m_Hovered = false;
        [self updateAppearance];
    }
}

- (void)setShortcut:(ActionShortcut)_shortcut
{
    m_Shortcut = _shortcut;
    [self updateAppearance];
}

- (void)setDefaultShortcut:(ActionShortcut)_default_shortcut
{
    m_DefaultShortcut = _default_shortcut;
    [self updateAppearance];
}

- (void)setCustomized:(bool)_customized
{
    m_Customized = _customized;
    [self updateAppearance];
}

- (void)setConflicted:(bool)_conflicted
{
    m_Conflicted = _conflicted;
    [self updateAppearance];
}

- (void)setEnabled:(bool)_enabled
{
    m_Enabled = _enabled;
    self.alphaValue = _enabled ? 1.0 : 0.45;
    [self updateAppearance];
}

- (void)viewDidChangeEffectiveAppearance
{
    [super viewDidChangeEffectiveAppearance];
    [self updateAppearance];
}

- (void)updateAppearance
{
    const bool has_shortcut = static_cast<bool>(m_Shortcut);
    const bool can_revert = (m_Shortcut != m_DefaultShortcut);

    if( m_Recording ) {
        m_Label.stringValue =
            NSLocalizedStringFromTable(@"Record…", @"Preferences", "Placeholder while recording a keyboard shortcut");
        m_Label.alignment = NSTextAlignmentLeft;
        m_Label.font = [NSFont systemFontOfSize:11.5 weight:NSFontWeightMedium];
        m_Label.textColor = NSColor.controlAccentColor;

        m_ClearButton.hidden = !has_shortcut;
        m_RevertButton.hidden = !can_revert;
    }
    else {
        m_ClearButton.hidden = true;
        m_RevertButton.hidden = true;
        m_Label.alignment = NSTextAlignmentCenter;

        if( has_shortcut ) {
            m_Label.stringValue = m_Shortcut.PrettyString();
            m_Label.font =
                [NSFont monospacedDigitSystemFontOfSize:12.
                                                 weight:m_Customized ? NSFontWeightSemibold : NSFontWeightMedium];
            if( m_Conflicted )
                m_Label.textColor = NSColor.systemOrangeColor;
            else if( m_Customized )
                m_Label.textColor = NSColor.controlAccentColor;
            else
                m_Label.textColor = NSColor.labelColor;
        }
        else if( m_Hovered && m_Enabled ) {
            m_Label.stringValue = @"+";
            m_Label.font = [NSFont systemFontOfSize:12. weight:NSFontWeightMedium];
            m_Label.textColor = NSColor.tertiaryLabelColor;
        }
        else {
            m_Label.stringValue = @"";
        }
    }

    [self.effectiveAppearance performAsCurrentDrawingAppearance:^{
      CALayer *const layer = m_PillView.layer;
      if( m_Recording ) {
          layer.backgroundColor = [NSColor.controlAccentColor colorWithAlphaComponent:0.10].CGColor;
          layer.borderColor = NSColor.controlAccentColor.CGColor;
          layer.borderWidth = 1.5;
      }
      else if( has_shortcut ) {
          if( m_Conflicted ) {
              layer.backgroundColor = [NSColor.systemOrangeColor colorWithAlphaComponent:0.12].CGColor;
              layer.borderColor = [NSColor.systemOrangeColor colorWithAlphaComponent:0.65].CGColor;
              layer.borderWidth = 1.0;
          }
          else if( m_Customized ) {
              layer.backgroundColor = [NSColor.controlAccentColor colorWithAlphaComponent:0.10].CGColor;
              layer.borderColor = [NSColor.controlAccentColor colorWithAlphaComponent:0.42].CGColor;
              layer.borderWidth = 1.0;
          }
          else {
              layer.backgroundColor = NCSettingsPalette.badgeBackground.CGColor;
              layer.borderColor = NCSettingsPalette.cardBorder.CGColor;
              layer.borderWidth = 1.0;
          }
      }
      else if( m_Hovered && m_Enabled ) {
          layer.backgroundColor = NCSettingsPalette.rowHover.CGColor;
          layer.borderColor = NCSettingsPalette.cardBorder.CGColor;
          layer.borderWidth = 1.0;
      }
      else {
          layer.backgroundColor = NSColor.clearColor.CGColor;
          layer.borderColor = NSColor.clearColor.CGColor;
          layer.borderWidth = 0.0;
      }
    }];
}

- (BOOL)acceptsFirstResponder
{
    return m_Enabled;
}

- (BOOL)becomeFirstResponder
{
    if( !m_Enabled )
        return NO;
    m_Recording = true;
    [self updateAppearance];
    return YES;
}

- (BOOL)resignFirstResponder
{
    m_Recording = false;
    [self updateAppearance];
    return YES;
}

- (void)windowDidResignKey:(NSNotification *) [[maybe_unused]] _note
{
    if( m_Hovered ) {
        m_Hovered = false;
        [self updateAppearance];
    }
    if( m_Recording )
        [self.window makeFirstResponder:nil];
}

- (void)mouseDown:(NSEvent *)_event
{
    if( !m_Enabled ) {
        [super mouseDown:_event];
        return;
    }
    if( !m_Recording ) {
        [self.window makeFirstResponder:self];
    }
}

- (void)onClearClicked:(id) [[maybe_unused]] _sender
{
    [self commitShortcut:ActionShortcut{}];
}

- (void)onRevertClicked:(id) [[maybe_unused]] _sender
{
    [self commitShortcut:m_DefaultShortcut];
}

- (void)commitShortcut:(ActionShortcut)_new_shortcut
{
    m_Shortcut = _new_shortcut;
    [self.window makeFirstResponder:nil];
    [self updateAppearance];
    if( self.onShortcutChanged )
        self.onShortcutChanged(_new_shortcut);
}

- (BOOL)handleKeyEvent:(NSEvent *)_event
{
    const ShortcutRecordResult res = ActionShortcut::RecordKeyEvent(_event, m_MenuHotKey);
    switch( res.disposition ) {
        case ShortcutRecordDisposition::Bypass: {
            using namespace nc::base::keycodes;
            const NSUInteger mods = _event.modifierFlags & (NSEventModifierFlagCommand | NSEventModifierFlagOption |
                                                            NSEventModifierFlagControl | NSEventModifierFlagShift);
            if( _event.keyCode == kVK_Tab ) {
                if( mods == 0 ) {
                    [self.window selectNextKeyView:self];
                    return YES;
                }
                if( mods == NSEventModifierFlagShift ) {
                    [self.window selectPreviousKeyView:self];
                    return YES;
                }
                NSBeep();
            }
            return NO;
        }
        case ShortcutRecordDisposition::Cancel:
            [self.window makeFirstResponder:nil];
            return YES;
        case ShortcutRecordDisposition::Reject:
            NSBeep();
            return YES;
        case ShortcutRecordDisposition::Recorded:
            [self commitShortcut:res.shortcut];
            return YES;
    }
    return NO;
}

- (void)keyDown:(NSEvent *)_event
{
    if( !m_Recording || ![self handleKeyEvent:_event] )
        [super keyDown:_event];
}

- (BOOL)performKeyEquivalent:(NSEvent *)_event
{
    if( !m_Recording )
        return [super performKeyEquivalent:_event];
    return [self handleKeyEvent:_event];
}

@end

namespace {

struct ActionShortcutNode {
    std::pair<std::string, int> tag;
    ActionsShortcutsManager::Shortcuts current_shortcuts;
    ActionsShortcutsManager::Shortcuts default_shortcuts;
    NSString *label = @"";
    std::string pinyin_initials;
    nc::preferences::HotkeyScope scope = nc::preferences::HotkeyScope::Global;
    NSString *scope_label = @"";
    std::string scope_pinyin;
    bool is_menu_action = false;
    bool has_submenu = false;
    bool is_customized = false;
    bool is_conflicted = false;
    NSString *conflict_tooltip = nil;
};

struct ToolShortcutNode {
    std::shared_ptr<const ExternalTool> tool;
    NSString *label;
    std::string pinyin_initials;
    nc::preferences::HotkeyScope scope = nc::preferences::HotkeyScope::Global;
    NSString *scope_label = @"";
    std::string scope_pinyin;
    int tool_index;
    bool is_customized;
    bool is_conflicted;
    NSString *conflict_tooltip = nil;
};

NSString *LocalizedScopeName(const nc::preferences::HotkeyScope _scope)
{
    const auto key = nc::preferences::ScopeDisplayKey(_scope);
    NSString *const ns_key = [NSString stringWithUTF8String:std::string{key}.c_str()];
    return NSLocalizedStringFromTable(ns_key, @"Preferences", "Hotkey scope badge title");
}

NSString *LocalizedScopeDescription(const nc::preferences::HotkeyScope _scope)
{
    const auto key = nc::preferences::ScopeDescriptionKey(_scope);
    NSString *const ns_key = [NSString stringWithUTF8String:std::string{key}.c_str()];
    return NSLocalizedStringFromTable(ns_key, @"Preferences", "Hotkey scope badge tooltip");
}

std::string UTF8StringOrEmpty(NSString *_str)
{
    if( _str == nil )
        return {};
    const char *const raw = _str.UTF8String;
    return raw != nullptr ? std::string{raw} : std::string{};
}

enum class SourceType : uint8_t {
    All,
    Customized,
    Conflicts
};

NSAttributedString *AttributedBreadcrumbTitle(NSString *_label)
{
    NSString *const text = _label ?: @"";
    const NSRange sep = [text rangeOfString:@" ▶ " options:NSBackwardsSearch];
    NSMutableAttributedString *const attr = [[NSMutableAttributedString alloc]
        initWithString:text
            attributes:@{
                NSFontAttributeName: [NSFont systemFontOfSize:13. weight:NSFontWeightRegular],
                NSForegroundColorAttributeName: NSColor.labelColor,
            }];
    if( sep.location != NSNotFound ) {
        const NSRange prefix_range = NSMakeRange(0, sep.location + sep.length);
        const NSRange leaf_range = NSMakeRange(sep.location + sep.length, text.length - (sep.location + sep.length));
        [attr addAttributes:@{
            NSForegroundColorAttributeName: NSColor.secondaryLabelColor,
        }
                      range:prefix_range];
        if( leaf_range.length > 0 ) {
            [attr addAttributes:@{
                NSFontAttributeName: [NSFont systemFontOfSize:13. weight:NSFontWeightMedium],
                NSForegroundColorAttributeName: NSColor.labelColor,
            }
                          range:leaf_range];
        }
    }
    return attr;
}

} // namespace

@interface NCScopeBadgeView : NSView
- (instancetype)initWithTitle:(NSString *)_title tooltip:(NSString *)_tooltip;
@end

@implementation NCScopeBadgeView {
    NSView *m_Pill;
    NSTextField *m_Label;
}

- (instancetype)initWithTitle:(NSString *)_title tooltip:(NSString *)_tooltip
{
    self = [super initWithFrame:NSZeroRect];
    if( self ) {
        m_Pill = [[NSView alloc] initWithFrame:NSZeroRect];
        m_Pill.translatesAutoresizingMaskIntoConstraints = false;
        m_Pill.wantsLayer = true;
        m_Pill.layer.cornerRadius = 5.0;
        m_Pill.layer.borderWidth = 1.0;

        m_Label = [NSTextField labelWithString:_title ?: @""];
        m_Label.translatesAutoresizingMaskIntoConstraints = false;
        m_Label.font = [NSFont systemFontOfSize:10.5 weight:NSFontWeightMedium];
        m_Label.lineBreakMode = NSLineBreakByTruncatingTail;
        m_Label.alignment = NSTextAlignmentCenter;

        [m_Pill addSubview:m_Label];
        [self addSubview:m_Pill];
        self.toolTip = _tooltip;
        m_Pill.toolTip = _tooltip;
        m_Label.toolTip = _tooltip;

        [NSLayoutConstraint activateConstraints:@[
            [m_Pill.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:2.],
            [m_Pill.trailingAnchor constraintLessThanOrEqualToAnchor:self.trailingAnchor constant:-2.],
            [m_Pill.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
            [m_Pill.heightAnchor constraintEqualToConstant:19.],

            [m_Label.leadingAnchor constraintEqualToAnchor:m_Pill.leadingAnchor constant:7.],
            [m_Label.trailingAnchor constraintEqualToAnchor:m_Pill.trailingAnchor constant:-7.],
            [m_Label.centerYAnchor constraintEqualToAnchor:m_Pill.centerYAnchor],
        ]];
        [self updateColors];
    }
    return self;
}

- (void)viewDidChangeEffectiveAppearance
{
    [super viewDidChangeEffectiveAppearance];
    [self updateColors];
}

- (void)updateColors
{
    [self.effectiveAppearance performAsCurrentDrawingAppearance:^{
      m_Pill.layer.backgroundColor = NCSettingsPalette.badgeBackground.CGColor;
      m_Pill.layer.borderColor = NCSettingsPalette.cardBorder.CGColor;
      m_Label.textColor = NCSettingsPalette.secondaryText;
    }];
}

@end

@interface PreferencesWindowHotkeysTab () <NSMenuItemValidation, NSSearchFieldDelegate>

@property(nonatomic) NSTableView *table;
@property(nonatomic) NSTextField *emptyLabel;
@property(nonatomic) NSSwitch *forceFnSwitch;
@property(nonatomic) NSView *forceFnContainer;
@property(nonatomic) NSSearchField *filterTextField;
@property(nonatomic) NSSegmentedControl *sourceFilterControl;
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
    nc::config::Config *m_Config;
    NSString *m_LastFilter;
}

@synthesize sourceType = m_SourceType;
@synthesize table;
@synthesize emptyLabel;
@synthesize forceFnSwitch;
@synthesize forceFnContainer;
@synthesize filterTextField;
@synthesize sourceFilterControl;
@synthesize firstShortcutColumn;
@synthesize secondShortcutColumn;
@synthesize thirdShortcutColumn;
@synthesize fourthShortcutColumn;
@synthesize headerMenu;

- (id)initWithToolsStorage:(std::function<nc::panel::ExternalToolsStorage &()>)_tool_storage
    actionsShortcutsManager:(nc::utility::ActionsShortcutsManager &)_actions_shortcuts_manager
{
    return [self initWithToolsStorage:std::move(_tool_storage)
              actionsShortcutsManager:_actions_shortcuts_manager
                               config:GlobalConfig()];
}

- (instancetype)initWithToolsStorage:(std::function<nc::panel::ExternalToolsStorage &()>)_tool_storage
             actionsShortcutsManager:(nc::utility::ActionsShortcutsManager &)_actions_shortcuts_manager
                              config:(nc::config::Config &)_config
{
    self = [super initWithNibName:nil bundle:nil];
    if( self ) {
        m_SourceType = SourceType::All;
        m_LastFilter = @"";
        m_ToolsStorage = std::move(_tool_storage);
        m_ActionsShortcutsManager = &_actions_shortcuts_manager;
        m_Config = &_config;
        m_Shortcuts = m_ActionsShortcutsManager->AllShortcuts();

        // remove shortcuts which are absent in main menu (keep dynamically hidden live items such as
        // menu.file.close_window, which is hidden when fewer than two tabs are open)
        const auto absent = [](auto &_t) {
            if( !_t.first.starts_with("menu.") )
                return false;
            const auto menu_item = [NSApp.mainMenu itemWithTagHierarchical:_t.second];
            if( menu_item == nil )
                return true;
            if( _t.first == "menu.file.close_window" )
                return false;
            return static_cast<bool>(menu_item.isHidden);
        };
        std::erase_if(m_Shortcuts, absent);
    }
    return self;
}

- (void)reloadTableAndEmptyState
{
    [self.table reloadData];
    self.emptyLabel.hidden = !m_FilteredNodes.empty();
}

- (void)rebuildAll
{
    [self buildData];
    [self buildSourceNodes];
    [self buildFilteredNodes];
    [self reloadTableAndEmptyState];
}

- (std::vector<nc::preferences::HotkeyEntry>)buildHotkeyEntries
{
    std::vector<nc::preferences::HotkeyEntry> entries;
    entries.reserve(m_AllNodes.size());
    for( const auto &v : m_AllNodes ) {
        if( const auto *const node = std::any_cast<ActionShortcutNode>(&v) ) {
            entries.push_back(nc::preferences::HotkeyEntry{
                .id = node->tag.first,
                .label = UTF8StringOrEmpty(node->label),
                .scope = node->scope,
                .shortcuts = {node->current_shortcuts.begin(), node->current_shortcuts.end()},
            });
        }
        else if( const auto *const tool_node = std::any_cast<ToolShortcutNode>(&v) ) {
            std::vector<ActionShortcut> scs;
            if( tool_node->tool->m_Shorcut )
                scs.push_back(tool_node->tool->m_Shorcut);
            entries.push_back(nc::preferences::HotkeyEntry{
                .id = "tool:" + std::to_string(tool_node->tool_index),
                .label = UTF8StringOrEmpty(tool_node->label),
                .scope = tool_node->scope,
                .shortcuts = std::move(scs),
            });
        }
    }
    return entries;
}

- (void)buildData
{
    m_AllNodes.clear();
    int customized_amount = 0;

    for( auto &v : m_Shortcuts ) {
        if( v.first == "menu.file.open_with_submenu" || v.first == "menu.file.always_open_with_submenu" ) {
            continue;
        }

        const auto menu_item = [NSApp.mainMenu itemWithTagHierarchical:v.second];

        ActionShortcutNode shortcut;
        shortcut.tag = v;
        shortcut.label = LabelTitleForAction(v.first, menu_item);
        shortcut.pinyin_initials = nc::utility::PinyinInitialsForText(shortcut.label);
        shortcut.scope = nc::preferences::ScopeForAction(v.first);
        shortcut.scope_label = LocalizedScopeName(shortcut.scope);
        shortcut.scope_pinyin = nc::utility::PinyinInitialsForText(shortcut.scope_label);
        shortcut.current_shortcuts = m_ActionsShortcutsManager->ShortcutsFromTag(v.second).value();
        shortcut.default_shortcuts = m_ActionsShortcutsManager->DefaultShortcutsFromTag(v.second).value();
        shortcut.is_menu_action = v.first.starts_with("menu.");
        shortcut.is_customized = shortcut.current_shortcuts != shortcut.default_shortcuts;
        if( shortcut.is_customized )
            ++customized_amount;
        shortcut.has_submenu = menu_item != nil && menu_item.hasSubmenu;

        m_AllNodes.emplace_back(std::move(shortcut));
    }

    NSString *const global_scope_label = LocalizedScopeName(nc::preferences::HotkeyScope::Global);
    const std::string global_scope_pinyin = nc::utility::PinyinInitialsForText(global_scope_label);
    for( int i = 0, e = static_cast<int>(m_Tools.size()); i != e; ++i ) {
        const auto &v = m_Tools[i];
        ToolShortcutNode shortcut;
        shortcut.tool = v;
        shortcut.tool_index = i;
        shortcut.label = ComposeExternalToolTitle(*v, i);
        shortcut.pinyin_initials = nc::utility::PinyinInitialsForText(shortcut.label);
        shortcut.scope = nc::preferences::HotkeyScope::Global;
        shortcut.scope_label = global_scope_label;
        shortcut.scope_pinyin = global_scope_pinyin;
        shortcut.is_customized = static_cast<bool>(v->m_Shorcut);
        if( shortcut.is_customized )
            ++customized_amount;
        m_AllNodes.emplace_back(std::move(shortcut));
    }

    const auto entries = [self buildHotkeyEntries];
    auto format_conflicts = [](const nc::preferences::HotkeyScope _self_scope,
                               const std::vector<nc::preferences::HotkeyConflict> &_conflicts) -> NSString * {
        if( _conflicts.empty() )
            return nil;
        NSMutableArray<NSString *> *const peers = [NSMutableArray array];
        for( const auto &conflict : _conflicts ) {
            NSString *const peer_label = [NSString stringWithUTF8StdString:conflict.label];
            NSString *const entry =
                (conflict.scope == _self_scope)
                    ? peer_label
                    : [NSString stringWithFormat:@"%@ (%@)", peer_label, LocalizedScopeName(conflict.scope)];
            if( ![peers containsObject:entry] )
                [peers addObject:entry];
        }
        if( peers.count == 0 )
            return nil;
        NSString *const fmt = NSLocalizedStringFromTable(
            @"Conflicts with:\n%@", @"Preferences", "Tooltip listing actions with conflicting shortcuts");
        return [NSString stringWithFormat:fmt, [peers componentsJoinedByString:@"\n"]];
    };

    int conflicts_amount = 0;
    for( size_t idx = 0; idx < m_AllNodes.size(); ++idx ) {
        const auto conflicts = nc::preferences::FindAllConflictsForEntry(entries, entries[idx]);
        if( auto *const node = std::any_cast<ActionShortcutNode>(&m_AllNodes[idx]) ) {
            node->is_conflicted = !conflicts.empty();
            if( node->is_conflicted ) {
                ++conflicts_amount;
                node->conflict_tooltip = format_conflicts(node->scope, conflicts);
            }
        }
        else if( auto *const tool_node = std::any_cast<ToolShortcutNode>(&m_AllNodes[idx]) ) {
            tool_node->is_conflicted = !conflicts.empty();
            if( tool_node->is_conflicted ) {
                ++conflicts_amount;
                tool_node->conflict_tooltip = format_conflicts(tool_node->scope, conflicts);
            }
        }
    }

    NSString *const all_title = NSLocalizedStringFromTable(@"All", @"Preferences", "");
    NSString *const customized_title =
        customized_amount > 0
            ? [NSString stringWithFormat:NSLocalizedStringFromTable(@"Customized (%@)", @"Preferences", ""),
                                         @(customized_amount)]
            : NSLocalizedStringFromTable(@"Customized", @"Preferences", "");
    NSString *const conflicts_title =
        conflicts_amount > 0
            ? [NSString stringWithFormat:NSLocalizedStringFromTable(@"Conflicts (%@)", @"Preferences", ""),
                                         @(conflicts_amount)]
            : NSLocalizedStringFromTable(@"Conflicts", @"Preferences", "");

    [self.sourceFilterControl setLabel:all_title forSegment:0];
    [self.sourceFilterControl setLabel:customized_title forSegment:1];
    [self.sourceFilterControl setLabel:conflicts_title forSegment:2];
    [self.sourceFilterControl sizeToFit];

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
    else if( m_SourceType == SourceType::Customized ) {
        m_SourceNodes.clear();
        for( auto &v : m_AllNodes ) {
            if( auto *const node = std::any_cast<ActionShortcutNode>(&v) )
                if( node->is_customized )
                    m_SourceNodes.emplace_back(v);
            if( auto *const node = std::any_cast<ToolShortcutNode>(&v) )
                if( node->is_customized )
                    m_SourceNodes.emplace_back(v);
        }
    }
    else if( m_SourceType == SourceType::Conflicts ) {
        m_SourceNodes.clear();
        for( auto &v : m_AllNodes ) {
            if( auto *const node = std::any_cast<ActionShortcutNode>(&v) )
                if( node->is_conflicted )
                    m_SourceNodes.emplace_back(v);
            if( auto *const node = std::any_cast<ToolShortcutNode>(&v) )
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

    NSSegmentedControl *const segmented =
        [NSSegmentedControl segmentedControlWithLabels:@[
            NSLocalizedStringFromTable(@"All", @"Preferences", ""),
            NSLocalizedStringFromTable(@"Customized", @"Preferences", ""),
            NSLocalizedStringFromTable(@"Conflicts", @"Preferences", ""),
        ]
                                          trackingMode:NSSegmentSwitchTrackingSelectOne
                                                target:self
                                                action:@selector(onSourceFilterChanged:)];
    segmented.translatesAutoresizingMaskIntoConstraints = false;
    segmented.segmentStyle = NSSegmentStyleAutomatic;
    segmented.controlSize = NSControlSizeRegular;
    segmented.selectedSegment = 0;
    self.sourceFilterControl = segmented;

    NSSearchField *const filter = [[NSSearchField alloc] initWithFrame:NSZeroRect];
    filter.translatesAutoresizingMaskIntoConstraints = false;
    filter.controlSize = NSControlSizeRegular;
    filter.font = [NSFont systemFontOfSize:12.5];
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
    tbl.selectionHighlightStyle = NSTableViewSelectionHighlightStyleNone;
    tbl.columnAutoresizingStyle = NSTableViewFirstColumnOnlyAutoresizingStyle;
    tbl.rowSizeStyle = NSTableViewRowSizeStyleCustom;
    tbl.rowHeight = 30.;
    tbl.intercellSpacing = NSMakeSize(6., 0.);

    NSTableColumn *const action_col = [[NSTableColumn alloc] initWithIdentifier:@"action"];
    action_col.title = NSLocalizedStringFromTable(@"Action", @"Preferences", "");
    action_col.width = 290.;
    action_col.minWidth = 180.;
    action_col.maxWidth = 10000.;
    action_col.resizingMask = NSTableColumnAutoresizingMask;
    [tbl addTableColumn:action_col];

    NSTableColumn *const scope_col = [[NSTableColumn alloc] initWithIdentifier:@"scope"];
    scope_col.title = NSLocalizedStringFromTable(@"Scope", @"Preferences", "Hotkeys table Scope column header");
    scope_col.width = 104.;
    scope_col.minWidth = 88.;
    scope_col.maxWidth = 132.;
    scope_col.resizingMask = NSTableColumnNoResizing;
    [tbl addTableColumn:scope_col];

    auto make_shortcut_col = [&](NSString *_ident, NSString *_title_key, bool _hidden) {
        NSTableColumn *const col = [[NSTableColumn alloc] initWithIdentifier:_ident];
        col.title = NSLocalizedStringFromTable(_title_key, @"Preferences", "");
        col.width = 114.;
        col.minWidth = 98.;
        col.maxWidth = 150.;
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
    flag_col.width = 24.;
    flag_col.minWidth = 24.;
    flag_col.maxWidth = 24.;
    flag_col.resizingMask = NSTableColumnNoResizing;
    [tbl addTableColumn:flag_col];

    self.headerMenu = [self buildHeaderMenu];
    tbl.headerView.menu = self.headerMenu;
    self.table = tbl;
    tbl.dataSource = self;
    tbl.delegate = self;

    NCSettingsTableScrollView *const scroll = [[NCSettingsTableScrollView alloc] initWithDocumentView:tbl];

    NSSwitch *const force_fn_switch = [[NSSwitch alloc] initWithFrame:NSZeroRect];
    force_fn_switch.translatesAutoresizingMaskIntoConstraints = false;
    force_fn_switch.controlSize = NSControlSizeSmall;
    force_fn_switch.state = m_Config->GetBool(g_ConfigForceFn) ? NSControlStateValueOn : NSControlStateValueOff;
    force_fn_switch.target = self;
    force_fn_switch.action = @selector(onForceFnChanged:);
    self.forceFnSwitch = force_fn_switch;

    NSTextField *const force_fn_label = [NSTextField
        labelWithString:NSLocalizedStringFromTable(@"Always use the Fn buttons as F1 ... F19", @"Preferences", "")];
    force_fn_label.translatesAutoresizingMaskIntoConstraints = false;
    force_fn_label.font = [NSFont systemFontOfSize:13.];
    force_fn_label.textColor = NSColor.labelColor;
    force_fn_label.lineBreakMode = NSLineBreakByTruncatingTail;

    NSStackView *const force_fn_stack = [NSStackView stackViewWithViews:@[force_fn_label, force_fn_switch]];
    force_fn_stack.translatesAutoresizingMaskIntoConstraints = false;
    force_fn_stack.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    force_fn_stack.alignment = NSLayoutAttributeCenterY;
    force_fn_stack.spacing = 10.;
    if( nc::base::AmISandboxed() )
        force_fn_stack.hidden = true;
    self.forceFnContainer = force_fn_stack;

    m_ForceFnObserver = m_Config->Observe(g_ConfigForceFn, [weak_self] {
        dispatch_to_main_queue([weak_self] {
            if( PreferencesWindowHotkeysTab *const strong_self = weak_self ) {
                strong_self.forceFnSwitch.state =
                    strong_self->m_Config->GetBool(g_ConfigForceFn) ? NSControlStateValueOn : NSControlStateValueOff;
            }
        });
    });

    NSButton *const defaults_btn =
        [NCSettingsRow destructiveButtonWithTitle:NSLocalizedStringFromTable(@"Defaults", @"Preferences", "")
                                           target:self
                                           action:@selector(OnDefaults:)];

    NSTextField *const empty_label = [NSTextField
        labelWithString:NSLocalizedStringFromTable(
                            @"No Matching Hotkeys", @"Preferences", "Empty state label when no hotkeys match")];
    empty_label.translatesAutoresizingMaskIntoConstraints = false;
    empty_label.font = [NSFont systemFontOfSize:13.];
    empty_label.textColor = NSColor.secondaryLabelColor;
    empty_label.alignment = NSTextAlignmentCenter;
    empty_label.hidden = true;
    self.emptyLabel = empty_label;

    NCSettingsPageHeaderView *const header = [[NCSettingsPageHeaderView alloc] initWithFrame:NSZeroRect];
    header.translatesAutoresizingMaskIntoConstraints = false;
    [header setTitle:NSLocalizedStringFromTable(@"Hotkeys", @"Preferences", "Hotkeys pane header title")
            subtitle:NSLocalizedStringFromTable(@"Search and customize keyboard shortcuts across NC Fork.",
                                                @"Preferences",
                                                "Hotkeys pane header subtitle")];

    NSView *const root = [[NSView alloc] initWithFrame:NSMakeRect(0., 0., 700., 480.)];
    [root addSubview:header];
    [root addSubview:segmented];
    [root addSubview:filter];
    [root addSubview:scroll];
    [root addSubview:empty_label];
    [root addSubview:force_fn_stack];
    [root addSubview:defaults_btn];

    [NSLayoutConstraint activateConstraints:@[
        [header.leadingAnchor constraintEqualToAnchor:root.leadingAnchor],
        [header.trailingAnchor constraintEqualToAnchor:root.trailingAnchor],
        [header.topAnchor constraintEqualToAnchor:root.topAnchor],

        [segmented.leadingAnchor constraintEqualToAnchor:root.leadingAnchor],
        [segmented.centerYAnchor constraintEqualToAnchor:filter.centerYAnchor],

        [filter.topAnchor constraintEqualToAnchor:header.bottomAnchor constant:12.],
        [filter.trailingAnchor constraintEqualToAnchor:root.trailingAnchor],
        [filter.leadingAnchor constraintGreaterThanOrEqualToAnchor:segmented.trailingAnchor constant:12.],
        [filter.widthAnchor constraintEqualToConstant:210.],

        [scroll.leadingAnchor constraintEqualToAnchor:root.leadingAnchor],
        [scroll.trailingAnchor constraintEqualToAnchor:root.trailingAnchor],
        [scroll.topAnchor constraintEqualToAnchor:filter.bottomAnchor constant:12.],
        [scroll.bottomAnchor constraintEqualToAnchor:defaults_btn.topAnchor constant:-14.],

        [empty_label.centerXAnchor constraintEqualToAnchor:scroll.centerXAnchor],
        [empty_label.centerYAnchor constraintEqualToAnchor:scroll.centerYAnchor constant:12.],

        [force_fn_stack.leadingAnchor constraintEqualToAnchor:root.leadingAnchor],
        [force_fn_stack.centerYAnchor constraintEqualToAnchor:defaults_btn.centerYAnchor],
        [force_fn_stack.trailingAnchor constraintLessThanOrEqualToAnchor:defaults_btn.leadingAnchor constant:-12.],

        [defaults_btn.trailingAnchor constraintEqualToAnchor:root.trailingAnchor],
        [defaults_btn.bottomAnchor constraintEqualToAnchor:root.bottomAnchor],
        [defaults_btn.widthAnchor constraintGreaterThanOrEqualToConstant:84.],
    ]];

    [self rebuildAll];
    [self.table sizeToFit];

    self.view = [[NCSettingsResponsiveContainerView alloc] initWithContentView:root
                                                                  minimumWidth:620.0
                                                                 minimumHeight:420.0
                                                                        insets:NSEdgeInsetsMake(12., 24., 20., 24.)];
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

static NSTableCellView *SpawnActionLabelCell(NSString *_text, NSString *_tooltip)
{
    NSTableCellView *const cell = [[NSTableCellView alloc] initWithFrame:NSZeroRect];
    NSTextField *const tf = [NSTextField labelWithString:@""];
    tf.translatesAutoresizingMaskIntoConstraints = false;
    tf.attributedStringValue = AttributedBreadcrumbTitle(_text);
    tf.toolTip = _tooltip;
    tf.lineBreakMode = NSLineBreakByTruncatingTail;
    [cell addSubview:tf];
    cell.textField = tf;
    [NSLayoutConstraint activateConstraints:@[
        [tf.leadingAnchor constraintEqualToAnchor:cell.leadingAnchor constant:10.],
        [tf.trailingAnchor constraintEqualToAnchor:cell.trailingAnchor constant:-6.],
        [tf.centerYAnchor constraintEqualToAnchor:cell.centerYAnchor],
    ]];
    return cell;
}

static NSView *SpawnConflictBadge(NSString *_tooltip)
{
    NSView *const container = [[NSView alloc] initWithFrame:NSZeroRect];
    NSImageView *const iv = [[NSImageView alloc] initWithFrame:NSZeroRect];
    iv.translatesAutoresizingMaskIntoConstraints = false;
    NSImageSymbolConfiguration *const cfg = [NSImageSymbolConfiguration configurationWithPointSize:13.
                                                                                            weight:NSFontWeightMedium];
    NSImage *const sym =
        [NSImage imageWithSystemSymbolName:@"exclamationmark.triangle.fill"
                  accessibilityDescription:NSLocalizedStringFromTable(@"Conflicts", @"Preferences", "")];
    iv.image = [sym imageWithSymbolConfiguration:cfg];
    iv.contentTintColor = NSColor.systemOrangeColor;
    iv.toolTip = _tooltip;
    container.toolTip = _tooltip;
    [container addSubview:iv];
    [NSLayoutConstraint activateConstraints:@[
        [iv.centerXAnchor constraintEqualToAnchor:container.centerXAnchor],
        [iv.centerYAnchor constraintEqualToAnchor:container.centerYAnchor],
    ]];
    return container;
}

- (NSView *)tableView:(NSTableView *) [[maybe_unused]] _table_view
    viewForTableColumn:(NSTableColumn *)_table_column
                   row:(NSInteger)_row
{
    if( _row < 0 || _row >= static_cast<NSInteger>(m_FilteredNodes.size()) )
        return nil;

    __weak PreferencesWindowHotkeysTab *weak_self = self;

    if( const auto *const node = std::any_cast<ActionShortcutNode>(&m_FilteredNodes[_row]) ) {
        if( [_table_column.identifier isEqualToString:@"action"] ) {
            return SpawnActionLabelCell(node->label, [NSString stringWithUTF8StdString:node->tag.first]);
        }
        if( [_table_column.identifier isEqualToString:@"scope"] ) {
            return [[NCScopeBadgeView alloc] initWithTitle:node->scope_label
                                                   tooltip:LocalizedScopeDescription(node->scope)];
        }

        const std::array columns{
            self.firstShortcutColumn, self.secondShortcutColumn, self.thirdShortcutColumn, self.fourthShortcutColumn};
        if( const auto it = std::ranges::find(columns, _table_column); it != columns.end() ) {
            const size_t shortcut_idx = static_cast<size_t>(std::distance(columns.begin(), it));
            const ActionShortcut default_shortcut = node->default_shortcuts.size() > shortcut_idx
                                                        ? node->default_shortcuts[shortcut_idx]
                                                        : ActionShortcut{};
            const ActionShortcut current_shortcut = node->current_shortcuts.size() > shortcut_idx
                                                        ? node->current_shortcuts[shortcut_idx]
                                                        : ActionShortcut{};

            NCShortcutRecorderView *const recorder = [[NCShortcutRecorderView alloc] initWithFrame:NSZeroRect];
            recorder.shortcut = current_shortcut;
            recorder.defaultShortcut = default_shortcut;
            recorder.menuHotKey = node->is_menu_action && shortcut_idx == 0;
            recorder.customized = current_shortcut != default_shortcut;
            recorder.conflicted = node->is_conflicted && static_cast<bool>(current_shortcut);
            recorder.enabled = !node->has_submenu;

            const int action_tag = node->tag.second;
            recorder.onShortcutChanged = ^(ActionShortcut _updated_shortcut) {
              if( PreferencesWindowHotkeysTab *const strong_self = weak_self ) {
                  [strong_self applyActionShortcut:_updated_shortcut forTag:action_tag slotIndex:shortcut_idx];
              }
            };
            return recorder;
        }

        if( [_table_column.identifier isEqualToString:@"flag"] ) {
            return node->is_conflicted ? SpawnConflictBadge(node->conflict_tooltip) : nil;
        }
    }

    if( const auto *const node = std::any_cast<ToolShortcutNode>(&m_FilteredNodes[_row]) ) {
        if( [_table_column.identifier isEqualToString:@"action"] ) {
            return SpawnActionLabelCell(node->label, [NSString stringWithUTF8StdString:node->tool->m_ExecutablePath]);
        }
        if( [_table_column.identifier isEqualToString:@"scope"] ) {
            return [[NCScopeBadgeView alloc] initWithTitle:node->scope_label
                                                   tooltip:LocalizedScopeDescription(node->scope)];
        }
        if( [_table_column.identifier isEqualToString:@"first"] ) {
            const auto &tool = *node->tool;
            NCShortcutRecorderView *const recorder = [[NCShortcutRecorderView alloc] initWithFrame:NSZeroRect];
            recorder.shortcut = tool.m_Shorcut;
            recorder.defaultShortcut = ActionShortcut{};
            recorder.menuHotKey = false;
            recorder.customized = node->is_customized;
            recorder.conflicted = node->is_conflicted;
            recorder.enabled = true;

            const int tool_index = node->tool_index;
            recorder.onShortcutChanged = ^(ActionShortcut _updated_shortcut) {
              if( PreferencesWindowHotkeysTab *const strong_self = weak_self ) {
                  [strong_self applyToolShortcut:_updated_shortcut forIndex:tool_index];
              }
            };
            return recorder;
        }
        if( [_table_column.identifier isEqualToString:@"flag"] ) {
            return node->is_conflicted ? SpawnConflictBadge(node->conflict_tooltip) : nil;
        }
    }

    return nil;
}

- (bool)resolveConflictsBeforeAssigning:(ActionShortcut)_shortcut
                            candidateId:(std::string_view)_candidate_id
                                  scope:(nc::preferences::HotkeyScope)_scope
{
    if( !_shortcut || self.view.window == nil )
        return true;

    const auto entries = [self buildHotkeyEntries];
    const auto conflicts = nc::preferences::FindConflictingEntries(entries, _candidate_id, _scope, _shortcut);
    if( conflicts.empty() )
        return true;

    NSMutableArray<NSString *> *const peer_lines = [NSMutableArray array];
    for( const auto &conflict : conflicts ) {
        NSString *const name = [NSString stringWithUTF8StdString:conflict.label];
        NSString *const line = (conflict.scope == _scope)
                                   ? name
                                   : [NSString stringWithFormat:@"%@ (%@)", name, LocalizedScopeName(conflict.scope)];
        if( ![peer_lines containsObject:line] )
            [peer_lines addObject:line];
    }

    NSAlert *const alert = [[NSAlert alloc] init];
    alert.alertStyle = NSAlertStyleInformational;
    alert.messageText =
        NSLocalizedStringFromTable(@"Shortcut Conflict", @"Preferences", "Alert title when assigning a taken shortcut");
    NSString *const fmt = NSLocalizedStringFromTable(
        @"“%@” is already assigned to:\n%@\n\nDo you want to replace the existing assignment?",
        @"Preferences",
        "Alert message listing actions using the conflicting shortcut");
    alert.informativeText =
        [NSString stringWithFormat:fmt, _shortcut.PrettyString(), [peer_lines componentsJoinedByString:@"\n"]];
    [alert addButtonWithTitle:NSLocalizedStringFromTable(
                                  @"Replace", @"Preferences", "Button to replace conflicting shortcut")];
    [alert addButtonWithTitle:NSLocalizedStringFromTable(
                                  @"Keep Both", @"Preferences", "Button to keep conflicting shortcuts")];
    [alert addButtonWithTitle:NSLocalizedStringFromTable(@"Cancel", @"Preferences", "")];

    const NSModalResponse response = [alert runModal];
    if( response == NSAlertThirdButtonReturn )
        return false;
    if( response == NSAlertFirstButtonReturn ) {
        bool modified_actions = false;
        for( const auto &conflict : conflicts ) {
            if( conflict.id.starts_with("tool:") ) {
                int tool_idx = -1;
                const auto sv = std::string_view{conflict.id}.substr(5);
                const auto [ptr, ec] = std::from_chars(sv.data(), sv.data() + sv.size(), tool_idx);
                if( ec == std::errc{} && ptr == sv.data() + sv.size() && tool_idx >= 0 &&
                    tool_idx < static_cast<int>(m_Tools.size()) && m_Tools[tool_idx]->m_Shorcut == _shortcut ) {
                    ExternalTool changed_tool = *m_Tools[tool_idx];
                    changed_tool.m_Shorcut = ActionShortcut{};
                    m_ToolsStorage().ReplaceTool(changed_tool, tool_idx);
                }
            }
            else if( const auto peer_sc = m_ActionsShortcutsManager->ShortcutsFromAction(conflict.id) ) {
                std::vector<ActionShortcut> stripped(peer_sc->begin(), peer_sc->end());
                if( nc::preferences::RemoveShortcut(stripped, _shortcut) &&
                    m_ActionsShortcutsManager->SetShortcutsOverride(conflict.id, stripped) ) {
                    modified_actions = true;
                }
            }
        }
        if( modified_actions )
            [NSApp.mainMenu nc_setMenuItemShortcutsWithActionsShortcutsManager:*m_ActionsShortcutsManager];
    }
    return true;
}

- (void)applyToolShortcut:(ActionShortcut)_shortcut forIndex:(int)_tool_index
{
    if( _tool_index < 0 || _tool_index >= static_cast<int>(m_Tools.size()) )
        return;
    const auto &tool = m_Tools[_tool_index];
    if( _shortcut != tool->m_Shorcut ) {
        if( ![self resolveConflictsBeforeAssigning:_shortcut
                                       candidateId:"tool:" + std::to_string(_tool_index)
                                             scope:nc::preferences::HotkeyScope::Global] ) {
            [self rebuildAll];
            return;
        }
        ExternalTool changed_tool = *tool;
        changed_tool.m_Shorcut = _shortcut;
        m_ToolsStorage().ReplaceTool(changed_tool, _tool_index);
    }
}

- (void)applyActionShortcut:(ActionShortcut)_updated_shortcut forTag:(int)_tag slotIndex:(size_t)_shortcut_idx
{
    const std::optional<std::string_view> action = m_ActionsShortcutsManager->ActionFromTag(_tag);
    if( !action )
        return;
    if( !nc::panel::command_palette::CanAssignShortcut(*action, _updated_shortcut) ||
        nc::preferences::IsReservedInSettingsWindow(*action, _updated_shortcut) ) {
        NSBeep();
        [self rebuildAll]; // restores the previous shortcut visually
        return;
    }

    if( ![self resolveConflictsBeforeAssigning:_updated_shortcut
                                   candidateId:*action
                                         scope:nc::preferences::ScopeForAction(*action)] ) {
        [self rebuildAll];
        return;
    }

    const std::optional<ActionsShortcutsManager::Shortcuts> current_shortcuts =
        m_ActionsShortcutsManager->ShortcutsFromTag(_tag);
    if( !current_shortcuts )
        return;

    std::vector<ActionShortcut> updated_shortcuts(current_shortcuts->begin(), current_shortcuts->end());

    if( _shortcut_idx < updated_shortcuts.size() )
        updated_shortcuts[_shortcut_idx] = _updated_shortcut;
    else
        updated_shortcuts.push_back(_updated_shortcut);

    if( m_ActionsShortcutsManager->SetShortcutsOverride(*action, updated_shortcuts) ) {
        [NSApp.mainMenu nc_setMenuItemShortcutsWithActionsShortcutsManager:*m_ActionsShortcutsManager];
    }

    // Rebuild everything just in case the shortcut was a duplicate that ASM filtered out
    [self rebuildAll];
}

- (void)OnDefaults:(id) [[maybe_unused]] sender
{
    if( NCSettingsConfirmDestructive(
            NSLocalizedStringFromTable(@"Are you sure you want to reset hotkeys to defaults?",
                                       @"Preferences",
                                       "Message text asking if user really wants to reset hotkeys to defaults"),
            NSLocalizedStringFromTable(@"This will clear any custom hotkeys.",
                                       @"Preferences",
                                       "Informative text when user wants to reset hotkeys to defaults")) ) {
        m_ActionsShortcutsManager->RevertToDefaults();
        [NSApp.mainMenu nc_setMenuItemShortcutsWithActionsShortcutsManager:*m_ActionsShortcutsManager];
        [self rebuildAll];
    }
}

- (void)onForceFnChanged:(id) [[maybe_unused]] sender
{
    const bool enabled = (self.forceFnSwitch.state == NSControlStateValueOn);
    m_Config->Set(g_ConfigForceFn, enabled);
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
    [self reloadTableAndEmptyState];
}

- (void)onFilterChanged:(id) [[maybe_unused]] _sender
{
    [self applyFilterIfChanged];
}

- (void)controlTextDidChange:(NSNotification *) [[maybe_unused]] obj
{
    [self applyFilterIfChanged];
}

static bool MatchesPinyin(const std::string &_initials, std::string_view _ascii_lower_query) noexcept
{
    return !_initials.empty() && nc::utility::IsAsciiLetters(_ascii_lower_query) &&
           _initials.contains(_ascii_lower_query);
}

static bool ValidateNodeForToken(const std::any &_node, NSString *_token, std::string_view _lower_ascii_token)
{
    if( const auto *const node = std::any_cast<ActionShortcutNode>(&_node) ) {
        if( [node->label rangeOfString:_token options:NSCaseInsensitiveSearch].length != 0 )
            return true;

        if( MatchesPinyin(node->pinyin_initials, _lower_ascii_token) )
            return true;

        if( [node->scope_label rangeOfString:_token options:NSCaseInsensitiveSearch].length != 0 ||
            MatchesPinyin(node->scope_pinyin, _lower_ascii_token) )
            return true;

        const auto scid = [NSString stringWithUTF8StdString:node->tag.first];
        if( [scid rangeOfString:_token options:NSCaseInsensitiveSearch].length != 0 )
            return true;

        return std::ranges::any_of(node->current_shortcuts, [&](const ActionShortcut &_sc) {
            const auto pretty_hotkey = _sc.PrettyString();
            return [pretty_hotkey rangeOfString:_token options:NSCaseInsensitiveSearch].length != 0;
        });
    }
    if( const auto *const node = std::any_cast<ToolShortcutNode>(&_node) ) {
        if( [node->label rangeOfString:_token options:NSCaseInsensitiveSearch].length != 0 )
            return true;

        if( MatchesPinyin(node->pinyin_initials, _lower_ascii_token) )
            return true;

        if( [node->scope_label rangeOfString:_token options:NSCaseInsensitiveSearch].length != 0 ||
            MatchesPinyin(node->scope_pinyin, _lower_ascii_token) )
            return true;

        const auto pretty_hotkey = node->tool->m_Shorcut.PrettyString();
        if( [pretty_hotkey rangeOfString:_token options:NSCaseInsensitiveSearch].length != 0 )
            return true;

        const auto app_path = [NSString stringWithUTF8StdString:node->tool->m_ExecutablePath];
        return [app_path rangeOfString:_token options:NSCaseInsensitiveSearch].length != 0;
    }

    return false;
}

- (void)buildFilteredNodes
{
    NSString *const raw = [self.filterTextField.stringValue
        stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if( raw == nil || raw.length == 0 ) {
        m_FilteredNodes = m_SourceNodes;
    }
    else {
        NSArray<NSString *> *const parts =
            [raw componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        std::vector<std::pair<NSString *, std::string>> tokens;
        for( NSString *part in parts ) {
            if( part.length == 0 )
                continue;
            const char *const utf8 = part.lowercaseString.UTF8String;
            tokens.emplace_back(part, utf8 != nullptr ? std::string{utf8} : std::string{});
        }

        m_FilteredNodes.clear();
        for( auto &v : m_SourceNodes ) {
            const bool matched = std::ranges::all_of(
                tokens, [&](const auto &_tok) { return ValidateNodeForToken(v, _tok.first, _tok.second); });
            if( matched )
                m_FilteredNodes.emplace_back(v);
        }
    }
}

- (void)onSourceFilterChanged:(id) [[maybe_unused]] _sender
{
    switch( self.sourceFilterControl.selectedSegment ) {
        case 1:
            self.sourceType = SourceType::Customized;
            break;
        case 2:
            self.sourceType = SourceType::Conflicts;
            break;
        default:
            self.sourceType = SourceType::All;
            break;
    }
}

- (void)setSourceType:(SourceType)sourceType
{
    if( m_SourceType == sourceType )
        return;

    m_SourceType = sourceType;
    [self buildSourceNodes];
    [self buildFilteredNodes];
    [self reloadTableAndEmptyState];
}

// Consulted by SettingsWindow (PreferencesWindow.swift) so Settings navigation follows live
// ActionsShortcutsManager bindings (including overrides and secondary shortcuts).
- (nullable NSNumber *)settingsNavigationActionForKeyEquivalent:(NSEvent *)_event
{
    if( m_ActionsShortcutsManager == nullptr || _event == nil || _event.type != NSEventTypeKeyDown )
        return nil;
    const ActionShortcut::EventData event_data{_event};
    const ActionShortcut shortcut{event_data};
    if( !shortcut )
        return nil;
    ActionShortcut unshifted_shortcut = shortcut;
    if( _event.modifierFlags & NSEventModifierFlagShift ) {
        if( NSString *const chars = [_event charactersByApplyingModifiers:0]; chars.length == 1 ) {
            auto unshifted_data = event_data;
            unshifted_data.char_without_modifiers = [chars characterAtIndex:0];
            unshifted_shortcut = ActionShortcut{unshifted_data};
        }
    }
    static constexpr std::array<std::string_view, 3> actions{
        "menu.file.find",
        "menu.go.back",
        "menu.go.forward",
    };
    for( size_t i = 0; i < actions.size(); ++i ) {
        if( nc::preferences::IsReservedInSettingsWindow(actions[i], shortcut) ||
            nc::preferences::IsReservedInSettingsWindow(actions[i], unshifted_shortcut) ) {
            continue;
        }
        const auto shortcuts = m_ActionsShortcutsManager->ShortcutsFromAction(actions[i]);
        if( shortcuts && std::ranges::any_of(*shortcuts, [&](const ActionShortcut &_sc) {
                return _sc == shortcut || _sc == unshifted_shortcut;
            }) ) {
            return @(static_cast<NSInteger>(i + 1)); // 1 = find, 2 = back, 3 = forward
        }
    }
    return nil;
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
        {"viewer.toggle_archive", NSLocalizedString(@"Viewer ▶ Toggle Archive", "")},
        {"viewer.toggle_table", NSLocalizedString(@"Viewer ▶ Toggle Table", "")},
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
