// Copyright (C) 2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#include "Tests.h"
#include <Base/algo.h>
#include <Config/ConfigImpl.h>
#include <Config/NonPersistentOverwritesStorage.h>
#include <NimbleCommander/Bootstrap/Actions.h>
#include <NimbleCommander/Bootstrap/MainMenuBuilder.h>
#include <NimbleCommander/Core/ActionsShortcutsManager.h>
#include <NimbleCommander/Core/ExternalTerminal.h>
#include <NimbleCommander/Preferences/PreferencesWindowHotkeysTab.h>
#include <NimbleCommander/Preferences/PreferencesWindowTerminalTab.h>
#include <NimbleCommander/Preferences/PreferencesWindowExternalEditorsTabNewEditorSheet.h>
#include <NimbleCommander/Preferences/PreferencesWindowPanelsTabColoringFilterSheet.h>
#include <NimbleCommander/Preferences/PreferencesWindowPanelsTabOperationsConcurrencySheet.h>
#include <NimbleCommander/Preferences/PreferencesWindowThemesTabAutomaticSwitchingSheet.h>
#include <NimbleCommander/Preferences/PreferencesWindowThemesTabImportSheet.h>
#include <NimbleCommander/Preferences/PreferencesWindowToolsTab.h>
#include <NimbleCommander/Preferences/PreferencesWindowViewerTab.h>
#include <NimbleCommander/Preferences/SettingsConfigBinder.h>
#include <NimbleCommander/Preferences/SettingsModernUI.h>
#include <NimbleCommander/Preferences/SettingsSearch.h>
#include <Panel/ExternalTools.h>
#include <Utility/NSMenu+Hierarchical.h>
#include <Viewer/History.h>
#include <swiftToCxx/_SwiftCxxInteroperability.h>
#include <NimbleCommanderCommon-Swift.h>

#define PREFIX "ModernSettings "

namespace {

std::unique_ptr<nc::config::ConfigImpl> MakeTestConfig(const char *_json)
{
    return std::make_unique<nc::config::ConfigImpl>(_json,
                                                    std::make_shared<nc::config::NonPersistentOverwritesStorage>("{}"));
}

void DrainMainQueue()
{
    __block bool drained = false;
    dispatch_async(dispatch_get_main_queue(), ^{
      drained = true;
    });
    for( int i = 0; i < 100 && !drained; ++i ) {
        [NSRunLoop.mainRunLoop runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.005]];
    }
    REQUIRE(drained);
}

void EnsureNSApp()
{
    [NSApplication sharedApplication];
}

} // namespace

@interface NCTestSettingsPaneController : NSViewController <PreferencesViewControllerProtocol>
@property(nonatomic, copy) NSString *paneId;
@property(nonatomic, copy) NSString *paneTitle;
@property(nonatomic, copy) NSString *sectionTitle;
@property(nonatomic, copy) NSString *rowTitle;
@property(nonatomic, copy, nullable) NSString *rowSubtitle;
@property(nonatomic, strong, nullable) NCSettingsRow *builtRow;
@end

@implementation NCTestSettingsPaneController
@synthesize paneId;
@synthesize paneTitle;
@synthesize sectionTitle;
@synthesize rowTitle;
@synthesize rowSubtitle;
@synthesize builtRow;

- (instancetype)initWithId:(NSString *)_id
                     title:(NSString *)_title
                   section:(NSString *)_section
                       row:(NSString *)_row
                  subtitle:(nullable NSString *)_subtitle
{
    self = [super initWithNibName:nil bundle:nil];
    if( self ) {
        self.paneId = _id;
        self.paneTitle = _title;
        self.sectionTitle = _section;
        self.rowTitle = _row;
        self.rowSubtitle = _subtitle;
    }
    return self;
}

- (void)loadView
{
    NCSettingsFormView *const form = [[NCSettingsFormView alloc] initWithInitialWidth:560.0];
    NCSettingsCard *const card = [[NCSettingsCard alloc] initWithFrame:NSZeroRect];
    NSSwitch *const sw = [[NSSwitch alloc] initWithFrame:NSZeroRect];
    self.builtRow = [NCSettingsRow rowWithTitle:self.rowTitle subtitle:self.rowSubtitle trailingView:sw];
    [card addRow:self.builtRow];
    [form addSectionWithTitle:self.sectionTitle card:card footer:nil];
    self.view = form;
}

- (NSString *)identifier
{
    return self.paneId;
}

- (NSImage *)toolbarItemImage
{
    return [NSImage imageNamed:NSImageNameActionTemplate];
}

- (NSString *)toolbarItemLabel
{
    return self.paneTitle;
}

@end

@interface NCTestSettingsProviderController
    : NSViewController <PreferencesViewControllerProtocol, NCSettingsPagesProvider>
@property(nonatomic, copy) NSArray<NSViewController<PreferencesViewControllerProtocol> *> *pages;
@end

@implementation NCTestSettingsProviderController
@synthesize pages;

- (instancetype)initWithPages:(NSArray<NSViewController<PreferencesViewControllerProtocol> *> *)_pages
{
    self = [super initWithNibName:nil bundle:nil];
    if( self ) {
        self.pages = _pages;
    }
    return self;
}

- (void)loadView
{
    self.view = [[NSView alloc] initWithFrame:NSZeroRect];
}

- (NSArray<NSViewController<PreferencesViewControllerProtocol> *> *)settingsPages
{
    return self.pages;
}

- (NSString *)identifier
{
    return @"ProviderWrapper";
}

- (NSImage *)toolbarItemImage
{
    return [NSImage imageNamed:NSImageNameActionTemplate];
}

- (NSString *)toolbarItemLabel
{
    return @"Provider";
}

@end

TEST_CASE(PREFIX "BindBag two-way sync, inverted bool popup, clamping, and live config observation")
{
    EnsureNSApp();
    auto cfg = MakeTestConfig(R"({
        "test": {
            "flag": true,
            "softFiltering": true,
            "mode": 2,
            "index": 1,
            "count": 5,
            "name": "initial"
        }
    })");

    NCSettingsBindBag *const bag = [[NCSettingsBindBag alloc] initWithConfig:*cfg];

    // 1. Bool switch + onChange + external config mutation
    NSSwitch *const sw = [[NSSwitch alloc] initWithFrame:NSZeroRect];
    std::vector<bool> flag_events;
    [bag bindSwitch:sw toBoolKey:"test.flag" onChange:[&](bool v) { flag_events.push_back(v); }];
    CHECK(sw.state == NSControlStateValueOn);
    REQUIRE(flag_events.size() == 1);
    CHECK(flag_events.back() == true);

    sw.state = NSControlStateValueOff;
    [NSApp sendAction:sw.action to:sw.target from:sw];
    CHECK(cfg->GetBool("test.flag") == false);
    CHECK(flag_events.back() == false);

    cfg->Set("test.flag", true);
    DrainMainQueue();
    CHECK(sw.state == NSControlStateValueOn);
    CHECK(flag_events.back() == true);

    // 2. Inverted bool popup (softFiltering: true -> tag 0, false -> tag 1)
    NSPopUpButton *const soft_popup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    [soft_popup addItemWithTitle:@"Show all items"];
    soft_popup.lastItem.tag = 0;
    [soft_popup addItemWithTitle:@"Show only matching items"];
    soft_popup.lastItem.tag = 1;
    [bag bindPopUp:soft_popup toBoolTagKey:"test.softFiltering" inverted:true onChange:{}];
    CHECK(soft_popup.selectedTag == 0);

    [soft_popup selectItemWithTag:1];
    [NSApp sendAction:soft_popup.action to:soft_popup.target from:soft_popup];
    CHECK(cfg->GetBool("test.softFiltering") == false);

    cfg->Set("test.softFiltering", true);
    DrainMainQueue();
    CHECK(soft_popup.selectedTag == 0);

    // 3. Int tag popup & int index popup
    NSPopUpButton *const tag_popup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    [tag_popup addItemWithTitle:@"Never"];
    tag_popup.lastItem.tag = 0;
    [tag_popup addItemWithTitle:@"Always"];
    tag_popup.lastItem.tag = 2;
    [bag bindPopUp:tag_popup toIntTagKey:"test.mode"];
    CHECK(tag_popup.selectedTag == 2);
    [tag_popup selectItemWithTag:0];
    [NSApp sendAction:tag_popup.action to:tag_popup.target from:tag_popup];
    CHECK(cfg->GetInt("test.mode") == 0);

    NSPopUpButton *const idx_popup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    [idx_popup addItemWithTitle:@"A"];
    [idx_popup addItemWithTitle:@"B"];
    [idx_popup addItemWithTitle:@"C"];
    [bag bindPopUp:idx_popup toIntIndexKey:"test.index"];
    CHECK(idx_popup.indexOfSelectedItem == 1);
    [idx_popup selectItemAtIndex:2];
    [NSApp sendAction:idx_popup.action to:idx_popup.target from:idx_popup];
    CHECK(cfg->GetInt("test.index") == 2);

    // 4. Int text field clamping
    NSTextField *const int_tf = [[NSTextField alloc] initWithFrame:NSZeroRect];
    [bag bindTextField:int_tf toIntKey:"test.count" min:1 max:10];
    CHECK(int_tf.intValue == 5);
    int_tf.stringValue = @"999";
    [NSApp sendAction:int_tf.action to:int_tf.target from:int_tf];
    CHECK(cfg->GetInt("test.count") == 10);
    CHECK(int_tf.intValue == 10);

    // 5. Unbind stops observing external mutations
    [bag unbindAll];
    cfg->Set("test.flag", false);
    DrainMainQueue();
    CHECK(sw.state == NSControlStateValueOn);
}

TEST_CASE(PREFIX "FormView responsive reflow and flexible height constraint")
{
    EnsureNSApp();
    NCSettingsFormView *const form = [[NCSettingsFormView alloc] initWithInitialWidth:640.0];
    NCSettingsCard *const card = [[NCSettingsCard alloc] initWithFrame:NSZeroRect];
    NSSwitch *const sw = [[NSSwitch alloc] initWithFrame:NSZeroRect];
    [card addRow:[NCSettingsRow rowWithTitle:@"Very descriptive setting option"
                                    subtitle:@"This is a deliberately long subtitle designed to wrap onto multiple "
                                             @"lines when the settings window narrows to a compact width."
                                trailingView:sw]];
    [form addSectionWithTitle:@"General" card:card footer:nil];

    [form settingsLayoutForWidth:680.0 minimumHeight:200.0];
    const CGFloat wide_height = form.frame.size.height;
    CHECK(form.frame.size.width == Catch::Approx(680.0));

    [form settingsLayoutForWidth:380.0 minimumHeight:200.0];
    const CGFloat narrow_height = form.frame.size.height;
    CHECK(form.frame.size.width == Catch::Approx(380.0));
    CHECK(narrow_height >= wide_height);

    // Flexible height constraint expands when viewport is taller than base content.
    NSView *const table_stub = [[NSView alloc] initWithFrame:NSZeroRect];
    table_stub.translatesAutoresizingMaskIntoConstraints = NO;
    NSLayoutConstraint *const flex = [table_stub.heightAnchor constraintEqualToConstant:120.0];
    flex.active = YES;
    [form addFullWidthView:table_stub topSpacing:12.0];
    [form setFlexibleHeightConstraint:flex minimumHeight:120.0];

    [form settingsLayoutForWidth:560.0 minimumHeight:600.0];
    CHECK(flex.constant > 120.0);
    CHECK(form.frame.size.height == Catch::Approx(600.0));

    [form settingsLayoutForWidth:560.0 minimumHeight:200.0];
    CHECK(flex.constant == Catch::Approx(120.0));

    // Odd viewport width wider than max comfortable form width (700) must still keep stack on integer X.
    [form settingsLayoutForWidth:749.0 minimumHeight:200.0];
    REQUIRE(form.subviews.count > 0);
    const CGFloat stack_x = form.subviews[0].frame.origin.x;
    CHECK(stack_x == std::floor(stack_x));

    // Caption labels round to integral width and even height so trailing controls inside rows with subtitles
    // never land on half-point Y coordinates.
    NCSettingsCaptionLabel *const caption = [NCSettingsCaptionLabel captionWithText:@"Supported shells: bash, zsh"];
    const NSSize cap_size = caption.intrinsicContentSize;
    CHECK(cap_size.width == std::floor(cap_size.width));
    CHECK(cap_size.height == std::floor(cap_size.height));
    CHECK(static_cast<long>(cap_size.height) % 2 == 0);

    NSTextField *const cmd_field = [[NSTextField alloc] initWithFrame:NSZeroRect];
    cmd_field.translatesAutoresizingMaskIntoConstraints = NO;
    cmd_field.stringValue = @"/bin/zsh";
    NCSettingsCard *const sub_card = [[NCSettingsCard alloc] initWithFrame:NSZeroRect];
    [sub_card addRow:[NCSettingsRow rowWithTitle:@"Command"
                                        subtitle:@"Supported shells: bash, zsh"
                                    trailingView:cmd_field]];
    [form addSectionWithTitle:@"Shell" card:sub_card footer:nil];
    [form settingsLayoutForWidth:749.0 minimumHeight:200.0];
    const NSRect field_in_form = [cmd_field convertRect:cmd_field.bounds toView:form];
    CHECK(field_in_form.origin.x == std::floor(field_in_form.origin.x));
    CHECK(field_in_form.origin.y == std::floor(field_in_form.origin.y));
}

TEST_CASE(PREFIX "SearchIndex matches English and Chinese rows, popup keywords, and ranks exact title matches first")
{
    EnsureNSApp();
    NCSettingsFormView *const form = [[NCSettingsFormView alloc] initWithInitialWidth:560.0];
    NCSettingsCard *const card = [[NCSettingsCard alloc] initWithFrame:NSZeroRect];

    NSPopUpButton *const popup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    [popup addItemWithTitle:@"Fuzzy"];
    [popup addItemWithTitle:@"Regex"];
    NCSettingsRow *const where_row = [NCSettingsRow rowWithTitle:@"Where to search"
                                                        subtitle:@"Choose matching algorithm"
                                                    trailingView:popup];

    NSSwitch *const sw = [[NSSwitch alloc] initWithFrame:NSZeroRect];
    NCSettingsRow *const zh_row = [NCSettingsRow rowWithTitle:@"启用语法高亮"
                                                     subtitle:@"在内部查看器中为代码着色"
                                                 trailingView:sw];
    [card addRows:@[where_row, zh_row]];
    [form addSectionWithTitle:@"Quick Search" card:card footer:nil];

    NCSettingsSearchIndex *const index = [[NCSettingsSearchIndex alloc] init];
    [index indexPaneWithIdentifier:@"PanelsQuickSearch" title:@"Quick Search" rootView:form];

    // Keyword inside popup menu matches the owning row
    NSArray<NCSettingsSearchMatch *> *const regex_matches = [index matchesForQuery:@"regex"];
    REQUIRE(regex_matches.count == 1);
    CHECK([regex_matches[0].paneIdentifier isEqualToString:@"PanelsQuickSearch"]);
    CHECK(regex_matches[0].targetView == where_row);

    // Multi-token query matches across title + subtitle
    NSArray<NCSettingsSearchMatch *> *const multi_matches = [index matchesForQuery:@"search algorithm"];
    REQUIRE(multi_matches.count == 1);
    CHECK(multi_matches[0].targetView == where_row);

    // Chinese query matches Chinese row directly
    NSArray<NCSettingsSearchMatch *> *const zh_matches = [index matchesForQuery:@"语法高亮"];
    REQUIRE(zh_matches.count == 1);
    CHECK(zh_matches[0].targetView == zh_row);

    // Pinyin initials match Chinese row title (case-insensitive)
    NSArray<NCSettingsSearchMatch *> *const pinyin_title_matches = [index matchesForQuery:@"YFGL"];
    REQUIRE(pinyin_title_matches.count == 1);
    CHECK(pinyin_title_matches[0].targetView == zh_row);

    // Pinyin initials match Chinese subtitle/keywords
    NSArray<NCSettingsSearchMatch *> *const pinyin_sub_matches = [index matchesForQuery:@"dmzs"];
    REQUIRE(pinyin_sub_matches.count == 1);
    CHECK(pinyin_sub_matches[0].targetView == zh_row);

    // Unmatched token returns empty
    CHECK([index matchesForQuery:@"nonexistent_xyz_setting"].count == 0);

    // Chinese pane + section + multi-token Pinyin ranking
    NCSettingsFormView *const viewer_form = [[NCSettingsFormView alloc] initWithInitialWidth:640.0];
    NCSettingsCard *const viewer_card = [[NCSettingsCard alloc] initWithFrame:NSZeroRect];
    NSSwitch *const viewer_sw = [[NSSwitch alloc] initWithFrame:NSZeroRect];
    NCSettingsRow *const viewer_row = [NCSettingsRow rowWithTitle:@"启用语法高亮"
                                                         subtitle:@"在内部查看器中为代码着色"
                                                     trailingView:viewer_sw];
    [viewer_card addRows:@[viewer_row]];
    [viewer_form addSectionWithTitle:@"外观设置" card:viewer_card footer:nil];
    [index indexPaneWithIdentifier:@"Viewer" title:@"查看器" rootView:viewer_form];

    // Exact Pinyin pane query ("ckq" -> "查看器") ranks the pane entry first
    NSArray<NCSettingsSearchMatch *> *const pane_pinyin = [index matchesForQuery:@"ckq"];
    REQUIRE(pane_pinyin.count >= 2);
    CHECK([pane_pinyin[0].paneIdentifier isEqualToString:@"Viewer"]);
    CHECK([pane_pinyin[0].title isEqualToString:@"查看器"]);
    CHECK(pane_pinyin[0].targetView == nil);

    // Multi-token Pinyin across pane + section ("ckq wgsz") matches the row
    NSArray<NCSettingsSearchMatch *> *const multi_pinyin = [index matchesForQuery:@"ckq wgsz"];
    REQUIRE(multi_pinyin.count == 1);
    CHECK(multi_pinyin[0].targetView == viewer_row);

    // Mixed Chinese + Pinyin multi-token query ("查看器 dmzs") matches both rows and ranks the Viewer pane row first
    NSArray<NCSettingsSearchMatch *> *const mixed_pinyin = [index matchesForQuery:@"查看器 dmzs"];
    REQUIRE(mixed_pinyin.count == 2);
    CHECK(mixed_pinyin[0].targetView == viewer_row);

    // Mixed Chinese + uppercase ASCII matches lowercase Pinyin/ASCII query
    NCSettingsFormView *const mixed_form = [[NCSettingsFormView alloc] initWithInitialWidth:640.0];
    NCSettingsCard *const mixed_card = [[NCSettingsCard alloc] initWithFrame:NSZeroRect];
    NSSwitch *const mixed_sw = [[NSSwitch alloc] initWithFrame:NSZeroRect];
    NCSettingsRow *const mixed_row = [NCSettingsRow rowWithTitle:@"启用 Finder 标签"
                                                        subtitle:@"使用 NC Fork 打开文件夹"
                                                    trailingView:mixed_sw];
    [mixed_card addRows:@[mixed_row]];
    [mixed_form addSectionWithTitle:@"外部集成" card:mixed_card footer:nil];
    NSTextField *const empty_label = [NSTextField labelWithString:@"No External Editors"];
    empty_label.identifier = @"NCSettingsEmptyStateLabel";
    [mixed_form addSubview:empty_label];
    [index indexPaneWithIdentifier:@"MixedTest" title:@"测试" rootView:mixed_form];

    NSArray<NCSettingsSearchMatch *> *const mixed_ascii_pinyin = [index matchesForQuery:@"qy finder"];
    REQUIRE(mixed_ascii_pinyin.count == 1);
    CHECK(mixed_ascii_pinyin[0].targetView == mixed_row);

    NSArray<NCSettingsSearchMatch *> *const nc_pinyin = [index matchesForQuery:@"sy nc"];
    REQUIRE(nc_pinyin.count == 1);
    CHECK(nc_pinyin[0].targetView == mixed_row);

    // Empty-state placeholder labels must not be indexed by settings search
    CHECK([index matchesForQuery:@"No External Editors"].count == 0);
}

TEST_CASE(PREFIX "PreferencesWindowController expands page providers, tracks navigation history, and searches panes")
{
    EnsureNSApp();
    auto *const general = [[NCTestSettingsPaneController alloc] initWithId:@"General"
                                                                     title:@"General"
                                                                   section:@"Integration"
                                                                       row:@"Reveal from other apps"
                                                                  subtitle:nil];
    auto *const behaviour = [[NCTestSettingsPaneController alloc] initWithId:@"PanelsBehaviour"
                                                                       title:@"Behaviour"
                                                                     section:@"Notifications"
                                                                         row:@"Show when NC is active"
                                                                    subtitle:nil];
    auto *const quick_search = [[NCTestSettingsPaneController alloc] initWithId:@"PanelsQuickSearch"
                                                                          title:@"Quick Search"
                                                                        section:@"Matching"
                                                                            row:@"Ignore characters"
                                                                       subtitle:nil];
    auto *const panels_provider = [[NCTestSettingsProviderController alloc] initWithPages:@[behaviour, quick_search]];

    PreferencesWindowController *const wc =
        [[PreferencesWindowController alloc] initWithControllers:@[general, panels_provider] title:@"Settings"];

    // Provider expanded into its two child pages
    NSArray<NSString *> *const ids = wc.allPaneIdentifiers;
    REQUIRE(ids.count == 3);
    CHECK([ids[0] isEqualToString:@"General"]);
    CHECK([ids[1] isEqualToString:@"PanelsBehaviour"]);
    CHECK([ids[2] isEqualToString:@"PanelsQuickSearch"]);

    // Initial selection + Back/Forward navigation
    CHECK([wc.selectedPaneIdentifier isEqualToString:@"General"]);
    CHECK(wc.canNavigateBack == NO);
    CHECK(wc.canNavigateForward == NO);

    [wc selectPaneWithIdentifier:@"PanelsBehaviour"];
    [wc selectPaneWithIdentifier:@"PanelsQuickSearch"];
    CHECK([wc.selectedPaneIdentifier isEqualToString:@"PanelsQuickSearch"]);
    CHECK(wc.canNavigateBack == YES);
    CHECK(wc.canNavigateForward == NO);

    [wc navigateBack];
    CHECK([wc.selectedPaneIdentifier isEqualToString:@"PanelsBehaviour"]);
    CHECK(wc.canNavigateBack == YES);
    CHECK(wc.canNavigateForward == YES);

    [wc navigateForward];
    CHECK([wc.selectedPaneIdentifier isEqualToString:@"PanelsQuickSearch"]);
    CHECK(wc.canNavigateForward == NO);

    // Branching after back truncates forward stack
    [wc navigateBack];
    [wc selectPaneWithIdentifier:@"General"];
    CHECK([wc.selectedPaneIdentifier isEqualToString:@"General"]);
    CHECK(wc.canNavigateForward == NO);

    // Global search lazily indexes expanded pages and returns target row
    NSArray<NCSettingsSearchMatch *> *const matches = [wc performSearchWithQuery:@"Ignore characters"];
    REQUIRE(matches.count == 1);
    CHECK([matches[0].paneIdentifier isEqualToString:@"PanelsQuickSearch"]);
    CHECK(matches[0].targetView == quick_search.builtRow);

    // Scrolling a tall detail pane must not shrink its width (regression test for autohiding legacy scroller jump)
    auto *const tall = [[NCTestSettingsPaneController alloc] initWithId:@"Tall"
                                                                  title:@"Tall"
                                                                section:@"Section"
                                                                    row:@"Row"
                                                               subtitle:nil];
    auto *const tall_form = static_cast<NCSettingsFormView *>(tall.view);
    for( int i = 0; i < 20; ++i ) {
        NCSettingsCard *const card = [[NCSettingsCard alloc] initWithFrame:NSZeroRect];
        [card addRow:[NCSettingsRow rowWithTitle:[NSString stringWithFormat:@"Option %d", i]
                                        subtitle:nil
                                    trailingView:[[NSSwitch alloc] initWithFrame:NSZeroRect]]];
        [tall_form addSectionWithTitle:nil card:card footer:nil];
    }
    PreferencesWindowController *const scroll_wc =
        [[PreferencesWindowController alloc] initWithControllers:@[general, tall] title:@"Settings"];
    [scroll_wc.window layoutIfNeeded];
    NSScrollView *const sv = general.view.enclosingScrollView;
    REQUIRE(sv != nil);
    CHECK([sv isKindOfClass:NCOverlayScrollView.class]);
    sv.scrollerStyle = NSScrollerStyleLegacy;
    CHECK(sv.scrollerStyle == NSScrollerStyleOverlay);
    [scroll_wc selectPaneWithIdentifier:@"Tall"];
    [scroll_wc.window layoutIfNeeded];
    const CGFloat width_before_scroll = tall.view.frame.size.width;
    [sv.contentView scrollToPoint:NSMakePoint(0.0, 120.0)];
    [sv reflectScrolledClipView:sv.contentView];
    DrainMainQueue();
    CHECK(sv.scrollerStyle == NSScrollerStyleOverlay);
    CHECK(tall.view.frame.size.width == Catch::Approx(width_before_scroll));
}

namespace {

void CollectSubviewsOfClass(NSView *_root, Class _cls, NSMutableArray *_out)
{
    if( [_root isKindOfClass:_cls] )
        [_out addObject:_root];
    for( NSView *sub in _root.subviews )
        CollectSubviewsOfClass(sub, _cls, _out);
}

NSButton *FindButtonByKeyEquivalent(NSView *_root, NSString *_key)
{
    NSMutableArray<NSButton *> *const buttons = [NSMutableArray array];
    CollectSubviewsOfClass(_root, NSButton.class, buttons);
    for( NSButton *b in buttons ) {
        if( [b.keyEquivalent isEqualToString:_key] )
            return b;
    }
    return nil;
}

} // namespace

TEST_CASE(PREFIX "Programmatic settings sheets load without XIBs, validate inputs, and commit state")
{
    EnsureNSApp();

    // 1. ThemesTabImportSheet: radio mutual exclusion, button enablement, and commit
    {
        auto *const sheet = [[PreferencesWindowThemesTabImportSheet alloc] init];
        sheet.importAsName = @"My Custom Theme";
        NSWindow *const w = sheet.window;
        REQUIRE(w != nil);
        REQUIRE(w.contentView != nil);
        [w layoutIfNeeded];

        NSMutableArray<NSTextField *> *const fields = [NSMutableArray array];
        CollectSubviewsOfClass(w.contentView, NSTextField.class, fields);
        NSTextField *name_field = nil;
        for( NSTextField *tf in fields ) {
            if( tf.isEditable ) {
                name_field = tf;
                break;
            }
        }
        REQUIRE(name_field != nil);
        NSButton *const import_btn = FindButtonByKeyEquivalent(w.contentView, @"\r");
        REQUIRE(import_btn != nil);

        CHECK(sheet.overwriteCurrentTheme == true);
        CHECK(sheet.importAsNewTheme == false);
        CHECK(name_field.isEnabled == false);
        CHECK([name_field.stringValue isEqualToString:@"My Custom Theme"]);
        CHECK(import_btn.isEnabled == true);

        // Switching to "Import as a new theme" enables name field; empty name disables Import
        sheet.importAsNewTheme = true;
        CHECK(sheet.overwriteCurrentTheme == false);
        CHECK(name_field.isEnabled == true);
        sheet.importAsName = @"";
        CHECK(import_btn.isEnabled == false);
        sheet.importAsName = @"Nord Custom";
        CHECK(import_btn.isEnabled == true);

        // Strict mutual exclusion when setting false directly
        sheet.importAsNewTheme = false;
        CHECK(sheet.overwriteCurrentTheme == true);
        CHECK(sheet.importAsNewTheme == false);
        [w close];
    }

    // 2. ThemesTabAutomaticSwitchingSheet: populates popups, toggles enablement, commits on OK
    {
        nc::ThemesManager::AutoSwitchingSettings initial;
        initial.enabled = false;
        initial.light = "Light";
        initial.dark = "Dark";
        const std::vector<std::string> names = {"Light", "Dark", "Nord"};
        auto *const sheet = [[PreferencesWindowThemesTabAutomaticSwitchingSheet alloc] initWithSwitchingSettings:initial
                                                                                                   andThemeNames:names];
        NSWindow *const w = sheet.window;
        REQUIRE(w != nil);
        [w layoutIfNeeded];

        NSMutableArray<NSPopUpButton *> *const popups = [NSMutableArray array];
        CollectSubviewsOfClass(w.contentView, NSPopUpButton.class, popups);
        REQUIRE(popups.count == 2);
        CHECK(popups[0].numberOfItems == 3);
        CHECK(popups[1].numberOfItems == 3);
        CHECK(popups[0].isEnabled == false);
        CHECK(popups[1].isEnabled == false);

        // Toggle checkbox on, pick Nord for dark theme, and trigger OK
        NSMutableArray<NSButton *> *const buttons = [NSMutableArray array];
        CollectSubviewsOfClass(w.contentView, NSButton.class, buttons);
        NSButton *toggle = nil;
        for( NSButton *b in buttons ) {
            if( b.keyEquivalent.length == 0 && ![b isKindOfClass:NSPopUpButton.class] ) {
                toggle = b;
                break;
            }
        }
        REQUIRE(toggle != nil);
        toggle.state = NSControlStateValueOn;
        [NSApp sendAction:toggle.action to:toggle.target from:toggle];
        CHECK(popups[0].isEnabled == true);
        CHECK(popups[1].isEnabled == true);
        [popups[1] selectItemWithTitle:@"Nord"];

        NSButton *const ok_btn = FindButtonByKeyEquivalent(w.contentView, @"\r");
        REQUIRE(ok_btn != nil);
        [NSApp sendAction:ok_btn.action to:ok_btn.target from:ok_btn];
        CHECK(sheet.settings.enabled == true);
        CHECK(sheet.settings.light == "Light");
        CHECK(sheet.settings.dark == "Nord");
        [w close];
    }

    // 3. PanelsTabOperationsConcurrencySheet: parses exclusions into checkboxes and serializes back
    {
        auto *const sheet = [[PreferencesWindowPanelsTabOperationsConcurrencySheet alloc]
            initWithConcurrencyExclusionList:"copy, link"];
        NSWindow *const w = sheet.window;
        REQUIRE(w != nil);
        [w layoutIfNeeded];

        NSMutableArray<NSButton *> *const buttons = [NSMutableArray array];
        CollectSubviewsOfClass(w.contentView, NSButton.class, buttons);
        int on_count = 0;
        int off_count = 0;
        for( NSButton *b in buttons ) {
            if( b.keyEquivalent.length == 0 ) {
                if( b.state == NSControlStateValueOn )
                    ++on_count;
                else if( b.state == NSControlStateValueOff )
                    ++off_count;
            }
        }
        CHECK(on_count == 5);
        CHECK(off_count == 2);

        NSButton *const ok_btn = FindButtonByKeyEquivalent(w.contentView, @"\r");
        REQUIRE(ok_btn != nil);
        [NSApp sendAction:ok_btn.action to:ok_btn.target from:ok_btn];
        CHECK(sheet.exclusionList.find("copy") != std::string::npos);
        CHECK(sheet.exclusionList.find("link") != std::string::npos);
        [w close];
    }

    // 4. PanelsTabColoringFilterSheet: tri-state checkboxes & extension-to-wildcard normalization on OK
    {
        nc::panel::PresentationItemsColoringFilter f;
        f.directory = true;
        f.hidden = false;
        f.executable = nc::base::indeterminate;
        f.mask = nc::utility::FileMask("*.cpp");
        auto *const sheet = [[PreferencesWindowPanelsTabColoringFilterSheet alloc] initWithFilter:f];
        NSWindow *const w = sheet.window;
        REQUIRE(w != nil);
        [w layoutIfNeeded];

        NSMutableArray<NSTextField *> *const fields = [NSMutableArray array];
        CollectSubviewsOfClass(w.contentView, NSTextField.class, fields);
        NSTextField *mask_field = nil;
        for( NSTextField *tf in fields ) {
            if( tf.isEditable ) {
                mask_field = tf;
                break;
            }
        }
        REQUIRE(mask_field != nil);
        CHECK([mask_field.stringValue isEqualToString:@"*.cpp"]);

        // Entering bare extension "rs" normalizes to "*.rs" on OK
        mask_field.stringValue = @"rs";
        NSButton *const ok_btn = FindButtonByKeyEquivalent(w.contentView, @"\r");
        REQUIRE(ok_btn != nil);
        [NSApp sendAction:ok_btn.action to:ok_btn.target from:ok_btn];
        CHECK(sheet.filter.directory == true);
        CHECK(sheet.filter.hidden == false);
        CHECK(nc::base::indeterminate(sheet.filter.executable));
        CHECK(sheet.filter.mask.Mask() == "*.rs");
        [w close];
    }

    // 5. ExternalEditorsTabNewEditorSheet: validation, hasTerminal gating, and wildcard normalization
    {
        auto *const sheet = [[PreferencesWindowExternalEditorsTabNewEditorSheet alloc] init];
        sheet.hasTerminal = false;
        sheet.Info = [ExternalEditorInfo new];
        sheet.Info.name = @"";
        sheet.Info.path = @"/Applications/Visual Studio Code.app";
        sheet.Info.mask = @"swift";
        sheet.Info.only_files = true;
        sheet.Info.terminal = true;
        NSWindow *const w = sheet.window;
        REQUIRE(w != nil);
        [w layoutIfNeeded];

        NSButton *const ok_btn = FindButtonByKeyEquivalent(w.contentView, @"\r");
        REQUIRE(ok_btn != nil);
        // Empty name disables OK
        CHECK(ok_btn.isEnabled == false);

        NSMutableArray<NSTextField *> *const fields = [NSMutableArray array];
        CollectSubviewsOfClass(w.contentView, NSTextField.class, fields);
        NSMutableArray<NSTextField *> *const editable = [NSMutableArray array];
        for( NSTextField *tf in fields ) {
            if( tf.isEditable )
                [editable addObject:tf];
        }
        REQUIRE(editable.count == 4);
        // Arguments field (4th) disabled when hasTerminal == false
        CHECK(editable[3].isEnabled == false);

        // Filling name enables OK and commits normalized mask "*.swift"
        editable[0].stringValue = @"VS Code";
        [NSNotificationCenter.defaultCenter postNotificationName:NSControlTextDidChangeNotification object:editable[0]];
        CHECK(ok_btn.isEnabled == true);

        [NSApp sendAction:ok_btn.action to:ok_btn.target from:ok_btn];
        CHECK([sheet.Info.name isEqualToString:@"VS Code"]);
        CHECK([sheet.Info.mask isEqualToString:@"*.swift"]);
        CHECK(sheet.Info.terminal == false);
        [w close];
    }
}

TEST_CASE(PREFIX "Programmatic ToolsTab, NCSettingsCard tiny bounds, and destructive button state")
{
    EnsureNSApp();

    // ToolsTab loads cleanly with empty storage (no negative-index OOB on empty selection)
    auto cfg = MakeTestConfig(R"({"externalTools": {"tools_v1": []}})");
    nc::panel::ExternalToolsStorage storage{"externalTools.tools_v1", *cfg};
    @autoreleasepool {
        PreferencesWindowToolsTab *const tools_tab = [[PreferencesWindowToolsTab alloc]
            initWithToolsStorage:[&]() -> nc::panel::ExternalToolsStorage & { return storage; }];
        NSView *const tools_view = tools_tab.view;
        REQUIRE(tools_view != nil);
        [tools_view layoutSubtreeIfNeeded];
        NSTableView *const dummy_table = [[NSTableView alloc] initWithFrame:NSZeroRect];
        CHECK([tools_tab numberOfRowsInTableView:dummy_table] == 0);
    }

    // NCSettingsCard clamps shadowPath radius safely on tiny/zero bounds
    NCSettingsCard *const card = [[NCSettingsCard alloc] initWithFrame:NSMakeRect(0., 0., 4., 4.)];
    [card layout];
    card.frame = NSZeroRect;
    [card layout];

    // NCSettingsDestructiveButton respects enabled toggle without crashing
    NSButton *const destructive = [NCSettingsRow destructiveButtonWithTitle:@"Reset" target:nil action:nil];
    REQUIRE(destructive != nil);
    destructive.enabled = false;
    CHECK(destructive.isEnabled == false);
    destructive.enabled = true;
    CHECK(destructive.isEnabled == true);
}

namespace {

NCSettingsRow *FindRowForTitle(NSView *_root, NSString *_title)
{
    if( [_root isKindOfClass:NCSettingsRow.class] ) {
        NCSettingsRow *const row = static_cast<NCSettingsRow *>(_root);
        if( [row.titleLabel.stringValue isEqualToString:_title] )
            return row;
    }
    for( NSView *sub in _root.subviews ) {
        if( NCSettingsRow *const found = FindRowForTitle(sub, _title) )
            return found;
    }
    return nil;
}

NSView *FindTrailingViewForRowTitle(NSView *_root, NSString *_title)
{
    if( NCSettingsRow *const row = FindRowForTitle(_root, _title) )
        return row.trailingView;
    return nil;
}

} // namespace

TEST_CASE(PREFIX "ViewerTab binds Preview display, archive mode, QuickLook extensions, and indexes search")
{
    EnsureNSApp();

    auto cfg = MakeTestConfig(R"({
        "hotkeyOverrides_v1": {},
        "filePanel": {
            "presentation": {
                "showQuickLookAsFloatingPanel": false
            }
        },
        "viewer": {
            "modalMode": true,
            "fileWindowSize": 3,
            "defaultEncoding": "ENCODING_UTF8",
            "autoDetectEncoding": true,
            "respectComAppleTextEncoding": true,
            "saveFileEncoding": true,
            "saveFileMode": true,
            "saveFilePosition": true,
            "saveFileWrapping": true,
            "saveFileSelection": true,
            "saveFileLanguage": true,
            "maximumHistoryEntries": 256,
            "automaticRefresh": true,
            "enableHighlighting": true,
            "archiveDefaultMode": 0,
            "quickLookPreferredExtensions": "",
            "history": []
        }
    })");
    nc::viewer::History history{*cfg, *cfg, "viewer.history"};
    nc::core::ActionsShortcutsManager shortcuts{
        nc::bootstrap::g_ActionsTags, nc::bootstrap::g_DefaultActionShortcuts, *cfg};

    @autoreleasepool {
        PreferencesWindowViewerTab *const viewer_tab = [[PreferencesWindowViewerTab alloc] initWithHistory:history
                                                                                                    config:*cfg
                                                                                                 shortcuts:&shortcuts];
        NSView *const root = viewer_tab.view;
        REQUIRE(root != nil);
        [root layoutSubtreeIfNeeded];

        NCSettingsSearchIndex *const index = [[NCSettingsSearchIndex alloc] init];
        [index indexPaneWithIdentifier:@"Viewer" title:@"Viewer" rootView:root];
        CHECK([index matchesForQuery:@"Floating Window"].count > 0);
        CHECK([index matchesForQuery:@"Quick Look"].count > 0);
        CHECK([index matchesForQuery:@"Archive"].count > 0);

        NCSettingsRow *const preview_row = FindRowForTitle(root, @"Show Preview as a");
        NCSettingsRow *const viewer_row = FindRowForTitle(root, @"Show viewer in");
        REQUIRE(preview_row != nil);
        REQUIRE(viewer_row != nil);
        CHECK([preview_row.subtitleLabel.stringValue containsString:@"Space"]);
        CHECK([preview_row.subtitleLabel.stringValue containsString:@"⌘Y"]);
        CHECK(![preview_row.subtitleLabel.stringValue containsString:@"F3"]);
        CHECK([viewer_row.subtitleLabel.stringValue containsString:@"F3"]);
        CHECK(![viewer_row.subtitleLabel.stringValue containsString:@"⌥F3"]);

        REQUIRE(shortcuts.SetShortcutOverride("menu.command.internal_viewer", nc::utility::ActionShortcut{"⌘3"}));
        DrainMainQueue();
        CHECK([viewer_row.subtitleLabel.stringValue containsString:@"⌘3"]);
        CHECK(![viewer_row.subtitleLabel.stringValue containsString:@"F3"]);

        REQUIRE(shortcuts.SetShortcutOverride("menu.command.internal_viewer", nc::utility::ActionShortcut{}));
        DrainMainQueue();
        CHECK(![viewer_row.subtitleLabel.stringValue containsString:@"("]);

        NSPopUpButton *const preview_popup = static_cast<NSPopUpButton *>(preview_row.trailingView);
        NSPopUpButton *const archive_popup =
            static_cast<NSPopUpButton *>(FindTrailingViewForRowTitle(root, @"Archive default mode"));
        NSTextField *const ql_exts_field =
            static_cast<NSTextField *>(FindTrailingViewForRowTitle(root, @"Quick Look extensions"));

        REQUIRE(preview_popup != nil);
        REQUIRE(archive_popup != nil);
        REQUIRE(ql_exts_field != nil);
        CHECK(ql_exts_field.toolTip.length == 0);

        CHECK(preview_popup.selectedTag == 0);
        [preview_popup selectItemWithTag:1];
        [NSApp sendAction:preview_popup.action to:preview_popup.target from:preview_popup];
        CHECK(cfg->GetBool("filePanel.presentation.showQuickLookAsFloatingPanel") == true);

        CHECK(archive_popup.selectedTag == 0);
        [archive_popup selectItemWithTag:1];
        [NSApp sendAction:archive_popup.action to:archive_popup.target from:archive_popup];
        CHECK(cfg->GetInt("viewer.archiveDefaultMode") == 1);

        ql_exts_field.stringValue = @"md, html";
        [NSNotificationCenter.defaultCenter postNotificationName:NSControlTextDidChangeNotification
                                                          object:ql_exts_field];
        CHECK(cfg->GetString("viewer.quickLookPreferredExtensions") == "md, html");

        DrainMainQueue();
    }
}

namespace {

NSTableView *FindFirstTableView(NSView *_root)
{
    if( [_root isKindOfClass:NSTableView.class] )
        return static_cast<NSTableView *>(_root);
    for( NSView *sub in _root.subviews ) {
        if( NSTableView *const found = FindFirstTableView(sub) )
            return found;
    }
    return nil;
}

NSSegmentedControl *FindFirstSegmentedControl(NSView *_root)
{
    if( [_root isKindOfClass:NSSegmentedControl.class] )
        return static_cast<NSSegmentedControl *>(_root);
    for( NSView *sub in _root.subviews ) {
        if( NSSegmentedControl *const found = FindFirstSegmentedControl(sub) )
            return found;
    }
    return nil;
}

std::vector<std::string> CollectHotkeyActionIds(PreferencesWindowHotkeysTab *_tab, NSTableView *_table)
{
    std::vector<std::string> ids;
    NSTableColumn *const action_col = [_table tableColumnWithIdentifier:@"action"];
    if( action_col == nil )
        return ids;
    const NSInteger rows = [_tab numberOfRowsInTableView:_table];
    for( NSInteger row = 0; row < rows; ++row ) {
        NSView *const cell = [_tab tableView:_table viewForTableColumn:action_col row:row];
        if( [cell isKindOfClass:NSTableCellView.class] ) {
            NSString *const tooltip = static_cast<NSTableCellView *>(cell).textField.toolTip;
            if( tooltip.UTF8String != nullptr )
                ids.emplace_back(tooltip.UTF8String);
        }
    }
    return ids;
}

NSEvent *KeyEvent(NSString *_chars, unsigned short _key_code, NSEventModifierFlags _mods)
{
    return [NSEvent keyEventWithType:NSEventTypeKeyDown
                            location:NSZeroPoint
                       modifierFlags:_mods
                           timestamp:0
                        windowNumber:0
                             context:nil
                          characters:_chars
         charactersIgnoringModifiers:_chars
                           isARepeat:NO
                             keyCode:_key_code];
}

} // namespace

@interface PreferencesWindowHotkeysTab (SettingsNavigationTesting)
- (nullable NSNumber *)settingsNavigationActionForKeyEquivalent:(NSEvent *)_event;
@end

TEST_CASE(PREFIX "HotkeysTab uses starts_with, detects viewer intra-domain conflicts, and keeps hidden close_window")
{
    EnsureNSApp();
    NSMenu *const previous_menu = NSApp.mainMenu;
    const auto restore_menu = at_scope_end([&] { NSApp.mainMenu = previous_menu; });
    const auto refs = nc::bootstrap::BuildMainMenu(NSApp, [NSObject new]);
    NSApp.mainMenu = refs.main_menu;

    // Simulate single-tab state where menu.file.close_window (11041) is dynamically hidden.
    NSMenuItem *const close_window_item = [refs.main_menu itemWithTagHierarchical:11'041];
    REQUIRE(close_window_item != nil);
    close_window_item.hidden = YES;

    auto cfg = MakeTestConfig(R"({
        "general": {"alwaysUseFnKeysAsFunctional": false},
        "hotkeyOverrides_v1": {},
        "externalTools": {"tools_v1": []}
    })");
    nc::panel::ExternalToolsStorage tools{"externalTools.tools_v1", *cfg};

    static constexpr std::pair<const char *, int> test_tags[] = {
        {"menu.file.close_window", 11'041},
        {"menu.file.find", 11'050},
        {"menu.go.quick_lists.parent_folders", 14'160},
        {"mock.non_menu", 200'001},
        {"vmock.global_clash", 200'002},
        {"viewer.toggle_text", 101'000},
        {"viewer.toggle_hex", 101'001},
    };
    static constexpr std::pair<const char *, const char *> test_defaults[] = {
        {"menu.file.close_window", "⇧⌘w"},
        {"menu.file.find", "⌘f"},
        {"menu.go.quick_lists.parent_folders", "⌘1"},
        {"mock.non_menu", "⌥⌘9"},
        {"vmock.global_clash", "⌘1"},
        {"viewer.toggle_text", "⌘1"},
        {"viewer.toggle_hex", "⌘2"},
    };
    nc::core::ActionsShortcutsManager shortcuts{test_tags, test_defaults, *cfg};

    @autoreleasepool {
        PreferencesWindowHotkeysTab *const tab = [[PreferencesWindowHotkeysTab alloc]
               initWithToolsStorage:[&]() -> nc::panel::ExternalToolsStorage & { return tools; }
            actionsShortcutsManager:shortcuts
                             config:*cfg];
        NSView *const root = tab.view;
        REQUIRE(root != nil);
        [root layoutSubtreeIfNeeded];
        NSTableView *const table = FindFirstTableView(root);
        NSSegmentedControl *const seg = FindFirstSegmentedControl(root);
        REQUIRE(table != nil);
        REQUIRE(seg != nil);

        const auto contains = [](const std::vector<std::string> &_ids, std::string_view _target) {
            return std::ranges::find(_ids, _target) != _ids.end();
        };

        // "All": menu.file.close_window stays visible even when hidden; "mock.non_menu" is not dropped by menu.
        // prefix; "scope" column is present and renders localized scope badge.
        CHECK([table tableColumnWithIdentifier:@"scope"] != nil);
        const auto all_ids = CollectHotkeyActionIds(tab, table);
        CHECK(contains(all_ids, "menu.file.close_window"));
        CHECK(contains(all_ids, "mock.non_menu"));
        CHECK(contains(all_ids, "vmock.global_clash"));
        NSView *const scope_cell = [tab tableView:table
                               viewForTableColumn:[table tableColumnWithIdentifier:@"scope"]
                                              row:0];
        CHECK(scope_cell != nil);

        // Cmd+W is reserved to close Settings even if persisted on a navigation action.
        REQUIRE(shortcuts.SetShortcutOverride("menu.file.find", nc::utility::ActionShortcut{"⌘w"}));
        CHECK([tab settingsNavigationActionForKeyEquivalent:KeyEvent(@"w", 13, NSEventModifierFlagCommand)] == nil);
        REQUIRE(shortcuts.SetShortcutOverride("menu.file.find", nc::utility::ActionShortcut{"⌘f"}));

        // "Conflicts": "vmock.global_clash" clashes globally with "menu.go.quick_lists.parent_folders",
        // while viewer.toggle_text (⌘1) does NOT clash with global ⌘1.
        seg.selectedSegment = 2;
        [NSApp sendAction:seg.action to:seg.target from:seg];
        const auto initial_conflicts = CollectHotkeyActionIds(tab, table);
        CHECK(contains(initial_conflicts, "vmock.global_clash"));
        CHECK(contains(initial_conflicts, "menu.go.quick_lists.parent_folders"));
        CHECK_FALSE(contains(initial_conflicts, "viewer.toggle_text"));

        // Create an intra-domain viewer conflict (viewer.toggle_hex -> ⌘1) and a conflict with hidden close_window
        // (⇧⌘w).
        REQUIRE(shortcuts.SetShortcutOverride("viewer.toggle_hex", nc::utility::ActionShortcut{"⌘1"}));
        REQUIRE(shortcuts.SetShortcutOverride("mock.non_menu", nc::utility::ActionShortcut{"⇧⌘w"}));
        PreferencesWindowHotkeysTab *const updated_tab = [[PreferencesWindowHotkeysTab alloc]
               initWithToolsStorage:[&]() -> nc::panel::ExternalToolsStorage & { return tools; }
            actionsShortcutsManager:shortcuts
                             config:*cfg];
        NSView *const updated_root = updated_tab.view;
        REQUIRE(updated_root != nil);
        [updated_root layoutSubtreeIfNeeded];
        NSTableView *const updated_table = FindFirstTableView(updated_root);
        NSSegmentedControl *const updated_seg = FindFirstSegmentedControl(updated_root);
        REQUIRE(updated_table != nil);
        REQUIRE(updated_seg != nil);
        updated_seg.selectedSegment = 2;
        [NSApp sendAction:updated_seg.action to:updated_seg.target from:updated_seg];
        const auto updated_conflicts = CollectHotkeyActionIds(updated_tab, updated_table);
        CHECK(contains(updated_conflicts, "viewer.toggle_text"));
        CHECK(contains(updated_conflicts, "viewer.toggle_hex"));
        CHECK(contains(updated_conflicts, "menu.file.close_window"));
        CHECK(contains(updated_conflicts, "mock.non_menu"));
        CHECK([[updated_seg labelForSegment:2] containsString:@"6"]);
    }
}

TEST_CASE(PREFIX "PreferencesWindow follows ActionsShortcutsManager bindings with fallback")
{
    EnsureNSApp();
    NSMenu *const previous_menu = NSApp.mainMenu;
    const auto restore_menu = at_scope_end([&] { NSApp.mainMenu = previous_menu; });
    NSApp.mainMenu = nil;

    auto *const pane_a = [[NCTestSettingsPaneController alloc] initWithId:@"General"
                                                                    title:@"General"
                                                                  section:@"S"
                                                                      row:@"R"
                                                                 subtitle:nil];
    auto *const pane_b = [[NCTestSettingsPaneController alloc] initWithId:@"PanelsBehaviour"
                                                                    title:@"Behaviour"
                                                                  section:@"S"
                                                                      row:@"R"
                                                                 subtitle:nil];

    SECTION("Falls back to ⌘F, ⌘[, and ⌘] when no resolver or main menu items are present")
    {
        PreferencesWindowController *const wc =
            [[PreferencesWindowController alloc] initWithControllers:@[pane_a, pane_b] title:@"Settings"];
        [wc.window layoutIfNeeded];
        [wc selectPaneWithIdentifier:@"PanelsBehaviour"];
        REQUIRE([wc.selectedPaneIdentifier isEqualToString:@"PanelsBehaviour"]);
        CHECK([wc.window performKeyEquivalent:KeyEvent(@"[", 33, NSEventModifierFlagCommand)]);
        CHECK([wc.selectedPaneIdentifier isEqualToString:@"General"]);
        CHECK([wc.window performKeyEquivalent:KeyEvent(@"]", 30, NSEventModifierFlagCommand)]);
        CHECK([wc.selectedPaneIdentifier isEqualToString:@"PanelsBehaviour"]);
        CHECK([wc.window performKeyEquivalent:KeyEvent(@"f", 3, NSEventModifierFlagCommand)]);
    }

    SECTION("Uses HotkeysTab ActionsShortcutsManager overrides for find, back, and forward")
    {
        auto cfg = MakeTestConfig(R"({
            "general": {"alwaysUseFnKeysAsFunctional": false},
            "hotkeyOverrides_v1": {},
            "externalTools": {"tools_v1": []}
        })");
        nc::panel::ExternalToolsStorage tools{"externalTools.tools_v1", *cfg};
        nc::core::ActionsShortcutsManager shortcuts{
            nc::bootstrap::g_ActionsTags, nc::bootstrap::g_DefaultActionShortcuts, *cfg};
        REQUIRE(shortcuts.SetShortcutOverride("menu.file.find", nc::utility::ActionShortcut{"⌥⌘f"}));
        REQUIRE(shortcuts.SetShortcutOverride("menu.go.back", nc::utility::ActionShortcut{"⌥⌘["}));
        REQUIRE(shortcuts.SetShortcutOverride("menu.go.forward", nc::utility::ActionShortcut{"⌥⌘]"}));

        PreferencesWindowHotkeysTab *const hotkeys_tab = [[PreferencesWindowHotkeysTab alloc]
               initWithToolsStorage:[&]() -> nc::panel::ExternalToolsStorage & { return tools; }
            actionsShortcutsManager:shortcuts
                             config:*cfg];
        PreferencesWindowController *const wc =
            [[PreferencesWindowController alloc] initWithControllers:@[pane_a, pane_b, hotkeys_tab] title:@"Settings"];
        [wc.window layoutIfNeeded];
        [wc selectPaneWithIdentifier:@"PanelsBehaviour"];

        // Old hardcoded keys are ignored once overridden.
        CHECK_FALSE([wc.window performKeyEquivalent:KeyEvent(@"[", 33, NSEventModifierFlagCommand)]);
        CHECK_FALSE([wc.window performKeyEquivalent:KeyEvent(@"]", 30, NSEventModifierFlagCommand)]);
        CHECK_FALSE([wc.window performKeyEquivalent:KeyEvent(@"f", 3, NSEventModifierFlagCommand)]);
        CHECK([wc.selectedPaneIdentifier isEqualToString:@"PanelsBehaviour"]);

        // Rebound keys work.
        CHECK([wc.window
            performKeyEquivalent:KeyEvent(@"[", 33, NSEventModifierFlagOption | NSEventModifierFlagCommand)]);
        CHECK([wc.selectedPaneIdentifier isEqualToString:@"General"]);
        CHECK([wc.window
            performKeyEquivalent:KeyEvent(@"]", 30, NSEventModifierFlagOption | NSEventModifierFlagCommand)]);
        CHECK([wc.selectedPaneIdentifier isEqualToString:@"PanelsBehaviour"]);
        CHECK(
            [wc.window performKeyEquivalent:KeyEvent(@"f", 3, NSEventModifierFlagOption | NSEventModifierFlagCommand)]);
    }
}

namespace {

NSPopUpButton *FindExternalTerminalPopUp(NSView *_root)
{
    for( NSView *sub in _root.subviews ) {
        if( [sub isKindOfClass:NSPopUpButton.class] ) {
            auto *const popup = static_cast<NSPopUpButton *>(sub);
            for( NSMenuItem *item in popup.itemArray ) {
                if( item.tag == 1001 )
                    return popup;
            }
        }
        if( NSPopUpButton *const found = FindExternalTerminalPopUp(sub) )
            return found;
    }
    return nil;
}

} // namespace

TEST_CASE(PREFIX "PreferencesWindowTerminalTab binds external terminal popup to config")
{
    EnsureNSApp();

    auto cfg = MakeTestConfig(R"({
        "terminal": {
            "useDefaultLoginShell": true,
            "customShellPath": "/bin/zsh",
            "cursorMode": 0,
            "hideVerticalScrollbar": false,
            "oppositePanelFollowsFolder": true,
            "externalTerminalPath": ""
        }
    })");

    __weak PreferencesWindowTerminalTab *weak_tab = nil;
    @autoreleasepool {
        PreferencesWindowTerminalTab *const tab = [[PreferencesWindowTerminalTab alloc] initWithConfig:*cfg];
        weak_tab = tab;
        REQUIRE(tab.view != nil);

        NSPopUpButton *const popup = FindExternalTerminalPopUp(tab.view);
        REQUIRE(popup != nil);
        REQUIRE(popup.selectedItem != nil);
        CHECK([popup.selectedItem.representedObject isEqual:@""]);

        // External config change to a long missing custom path adds a "(Missing)" entry and stays width-bounded.
        const std::string long_missing =
            "/Applications/VeryLongCustomExternalTerminalApplicationBundleNameThatMustTruncate.app";
        cfg->Set(nc::core::g_ConfigExternalTerminalPath, long_missing);
        DrainMainQueue();
        REQUIRE(popup.selectedItem != nil);
        CHECK([popup.selectedItem.representedObject isEqual:[NSString stringWithUTF8String:long_missing.c_str()]]);
        CHECK([popup.selectedItem.title containsString:@"VeryLongCustomExternalTerminal"]);
        [tab.view layoutSubtreeIfNeeded];
        CHECK(NSWidth(popup.frame) <= 260.5);

        // Settings Search indexes the External Terminal row.
        NCSettingsSearchIndex *const search_index = [[NCSettingsSearchIndex alloc] init];
        [search_index indexPaneWithIdentifier:@"Terminal" title:@"Terminal" rootView:tab.view];
        NSArray<NCSettingsSearchMatch *> *const matches = [search_index matchesForQuery:@"External Terminal"];
        CHECK(matches.count > 0);

        // Selecting the default item writes "" back to config.
        [popup selectItemAtIndex:0];
        [popup sendAction:popup.action to:popup.target];
        CHECK(cfg->GetString(nc::core::g_ConfigExternalTerminalPath).empty());
        DrainMainQueue();
    }
    DrainMainQueue();
    CHECK(weak_tab == nil);
}
