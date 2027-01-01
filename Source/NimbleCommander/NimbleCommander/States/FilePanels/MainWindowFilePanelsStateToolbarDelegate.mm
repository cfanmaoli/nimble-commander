// Copyright (C) 2016-2025 Michael Kazakov. Subject to GNU General Public License version 3.
#include "MainWindowFilePanelState.h"
#include "Helpers/FileCollectorStorage.h"
#include "StateActionsDispatcher.h"
#include <Config/Config.h>
#include <NimbleCommander/Bootstrap/Config.h>
#include <Utility/ActionsShortcutsManager.h>
#include "MainWindowFilePanelsStateToolbarDelegate.h"
#include <Operations/PoolView.h>
#include <Operations/PoolViewController.h>
#include "Actions/ExecuteExternalTool.h"
#include <NimbleCommander/Core/AnyHolder.h>
#include <Panel/ExternalTools.h>
#include <Base/dispatch_cpp.h>
#include <Base/WhereIs.h>
#include <Utility/StringExtras.h>
#include <Utility/ObjCpp.h>
#include <deque>
#include <algorithm>
#include <fmt/format.h>

using nc::panel::ExternalTool;

// do not change these strings, they are used for persistency in NSUserDefaults
static auto g_ToolbarIdentifier = @"FilePanelsToolbar";
static auto g_FileCollectorToolbarIdentifier = @"filepanels_file_collector_button";
static constexpr auto g_ConfigToolbarCollectorMigrated = "filePanel.toolbar.collectorButtonInserted_v1";
static std::string_view g_ExternalToolsIdentifiersPrefix = "external_tool_";

static NSImage *MakeFileCollectorToolbarImage(size_t _total_count, size_t _missing_count)
{
    NSString *const symbol = _total_count > 0 ? @"tray.full" : @"tray";
    NSImage *const base = [NSImage imageWithSystemSymbolName:symbol
                                    accessibilityDescription:NSLocalizedString(@"File Collector", "")];
    if( base == nil )
        return nil;

    if( _total_count == 0 ) {
        [base setTemplate:true];
        return base;
    }

    const NSSize canvas = NSMakeSize(26.0, 18.0);
    NSImage *const img = [NSImage
         imageWithSize:canvas
               flipped:NO
        drawingHandler:^BOOL(NSRect) {
          NSImageSymbolConfiguration *const sym_cfg =
              [[NSImageSymbolConfiguration configurationWithPointSize:14.0 weight:NSFontWeightRegular]
                  configurationByApplyingConfiguration:[NSImageSymbolConfiguration
                                                           configurationWithHierarchicalColor:NSColor.labelColor]];
          NSImage *const tinted_base = [base imageWithSymbolConfiguration:sym_cfg] ?: base;
          const NSRect icon_rect = NSMakeRect(0.0, 1.0, 18.0, 16.0);
          [tinted_base drawInRect:icon_rect
                         fromRect:NSZeroRect
                        operation:NSCompositingOperationSourceOver
                         fraction:1.0];

          NSString *const badge_text = _total_count > 99 ? @"99+" : [NSString stringWithFormat:@"%zu", _total_count];
          static NSDictionary *const attrs = @{
              NSFontAttributeName: [NSFont monospacedDigitSystemFontOfSize:9.0 weight:NSFontWeightBold],
              NSForegroundColorAttributeName: NSColor.whiteColor,
          };
          const NSSize ts = [badge_text sizeWithAttributes:attrs];
          const CGFloat bw = std::max<CGFloat>(12.0, std::ceil(ts.width) + 5.0);
          const CGFloat bh = 12.0;
          const NSRect pill = NSMakeRect(canvas.width - bw, canvas.height - bh, bw, bh);
          NSColor *const pill_color = _missing_count > 0 ? NSColor.systemRedColor : NSColor.controlAccentColor;
          [pill_color setFill];
          [[NSBezierPath bezierPathWithRoundedRect:pill xRadius:bh / 2.0 yRadius:bh / 2.0] fill];
          const NSRect text_rect =
              NSMakeRect(NSMidX(pill) - (ts.width / 2.0), NSMidY(pill) - (ts.height / 2.0), ts.width, ts.height);
          [badge_text drawInRect:text_rect withAttributes:attrs];
          return YES;
        }];
    [img setTemplate:false];
    return img;
}

@implementation MainWindowFilePanelsStateToolbarDelegate {
    NSToolbar *m_Toolbar;

    NCOpsPoolViewController *m_PoolViewController;

    NSArray *m_AllowedToolbarItemsIdentifiers;
    nc::panel::ExternalToolsStorage *m_Storage;
    nc::panel::ExternalToolsStorage::ObservationTicket m_ToolsChangesTicket;
    std::shared_ptr<nc::panel::FileCollectorStorage> m_CollectorStorage;
    nc::base::ObservableBase::ObservationTicket m_CollectorChangesTicket;
    nc::utility::ActionsShortcutsManager::ObservationTicket m_ShortcutsChangesTicket;
    const nc::utility::ActionsShortcutsManager *m_ActionsShortcutsManager;

    id m_RepresentedObject;
}

@synthesize toolbar = m_Toolbar;
@synthesize operationsPoolViewController = m_PoolViewController;

- (instancetype)initWithToolsStorage:(nc::panel::ExternalToolsStorage &)_storage
             actionsShortcutsManager:(const nc::utility::ActionsShortcutsManager &)_actions_shortcuts_manager
                      operationsPool:(nc::ops::Pool &)_pool
                fileCollectorStorage:(std::shared_ptr<nc::panel::FileCollectorStorage>)_collector_storage
{
    self = [super init];
    if( self ) {
        m_Storage = &_storage;
        m_ActionsShortcutsManager = &_actions_shortcuts_manager;
        m_CollectorStorage = std::move(_collector_storage);

        m_PoolViewController = [[NCOpsPoolViewController alloc] initWithPool:_pool];
        [m_PoolViewController loadView];

        [self buildToolbar];
        [self buildAllowedIdentifiers];
        [self insertCollectorToolbarItemOnceIfNeeded];

        __weak MainWindowFilePanelsStateToolbarDelegate *weak_self = self;
        m_ToolsChangesTicket = m_Storage->ObserveChanges([=] {
            dispatch_to_main_queue(
                [=] { [static_cast<MainWindowFilePanelsStateToolbarDelegate *>(weak_self) externalToolsChanged]; });
        });

        if( m_CollectorStorage ) {
            [self observeCollectorStorage];
        }

        m_ShortcutsChangesTicket = m_ActionsShortcutsManager->ObserveChanges([weak_self] {
            dispatch_to_main_queue([weak_self] {
                if( MainWindowFilePanelsStateToolbarDelegate *const me = weak_self )
                    [me updateShortcutTooltips];
            });
        });
    }
    return self;
}

- (void)observeCollectorStorage
{
    m_CollectorChangesTicket = {};
    if( !m_CollectorStorage )
        return;
    __weak MainWindowFilePanelsStateToolbarDelegate *const weak_self = self;
    m_CollectorChangesTicket = m_CollectorStorage->ObserveChanges(
        nc::panel::FileCollectorStorage::CollectionsChanged | nc::panel::FileCollectorStorage::ItemsStatusChanged,
        [weak_self] {
            dispatch_to_main_queue([weak_self] {
                if( MainWindowFilePanelsStateToolbarDelegate *const me = weak_self )
                    [me updateFileCollectorState];
            });
        });
}

- (void)setFileCollectorStorage:(std::shared_ptr<nc::panel::FileCollectorStorage>)_collector_storage
{
    dispatch_assert_main_queue();
    if( m_CollectorStorage == _collector_storage )
        return;
    m_CollectorStorage = std::move(_collector_storage);
    [self observeCollectorStorage];
    [self updateFileCollectorState];
}

- (void)insertCollectorToolbarItemOnceIfNeeded
{
    if( StateConfig().GetBool(g_ConfigToolbarCollectorMigrated) )
        return;
    StateConfig().Set(g_ConfigToolbarCollectorMigrated, true);

    for( NSToolbarItem *item in m_Toolbar.items ) {
        if( [item.itemIdentifier isEqualToString:g_FileCollectorToolbarIdentifier] )
            return;
    }

    NSInteger insert_idx = static_cast<NSInteger>(m_Toolbar.items.count);
    for( NSInteger i = 0; i < static_cast<NSInteger>(m_Toolbar.items.count); ++i ) {
        if( [m_Toolbar.items[static_cast<NSUInteger>(i)].itemIdentifier
                isEqualToString:@"filepanels_right_goto_button"] ) {
            insert_idx = i;
            break;
        }
    }
    [m_Toolbar insertItemWithItemIdentifier:g_FileCollectorToolbarIdentifier atIndex:insert_idx];
}

- (NSString *)shortcutTooltipForAction:(std::string_view)_action
{
    if( const auto sc = m_ActionsShortcutsManager->ShortcutsFromAction(_action); sc && !sc->empty() )
        return sc->front().PrettyString();
    return @"";
}

- (void)configureGoToItem:(NSToolbarItem *)_item action:(SEL)_action
{
    const bool is_left = (_action == @selector(onLeftPanelGoToButtonAction:));
    NSString *const label = is_left ? NSLocalizedString(@"Left GoTo", "Toolbar palette")
                                    : NSLocalizedString(@"Right GoTo", "Toolbar palette");
    _item.label = label;
    _item.paletteLabel = label;
    _item.bordered = true;
    _item.image = [NSImage imageWithSystemSymbolName:@"list.bullet" accessibilityDescription:label]
                      ?: [NSImage imageNamed:NSImageNamePathTemplate];
    _item.target = nil;
    _item.action = _action;
    _item.toolTip = [self shortcutTooltipForAction:is_left ? "menu.go.left_panel" : "menu.go.right_panel"];
}

- (void)configureFileCollectorItem:(NSToolbarItem *)_item
{
    NSString *const label = NSLocalizedString(@"Collector", "Short toolbar label for File Collector");
    _item.label = label;
    _item.paletteLabel = NSLocalizedString(@"File Collector", "Toolbar palette");
    _item.bordered = true;
    _item.target = nil;
    _item.action = @selector(OnShowFileCollectorInOppositePanel:);

    const size_t total = m_CollectorStorage ? m_CollectorStorage->TotalItemsCount() : 0;
    const size_t missing = m_CollectorStorage ? m_CollectorStorage->TotalMissingCount() : 0;
    _item.image = MakeFileCollectorToolbarImage(total, missing);

    NSString *base_tip = NSLocalizedString(@"File Collector", "Toolbar palette");
    if( const auto sc = m_ActionsShortcutsManager->ShortcutsFromAction("menu.view.show_file_collector");
        sc && !sc->empty() )
        base_tip = [NSString stringWithFormat:@"%@ (%@)", base_tip, sc->front().PrettyString()];

    if( total > 0 && missing > 0 )
        _item.toolTip = [NSString stringWithFormat:@"%@ — %zu / %zu", base_tip, total, missing];
    else if( total > 0 )
        _item.toolTip = [NSString stringWithFormat:@"%@ — %zu", base_tip, total];
    else
        _item.toolTip = base_tip;
}

- (void)updateShortcutTooltips
{
    dispatch_assert_main_queue();
    for( NSToolbarItem *const item in m_Toolbar.items ) {
        if( [item.itemIdentifier isEqualToString:@"filepanels_left_goto_button"] )
            item.toolTip = [self shortcutTooltipForAction:"menu.go.left_panel"];
        else if( [item.itemIdentifier isEqualToString:@"filepanels_right_goto_button"] )
            item.toolTip = [self shortcutTooltipForAction:"menu.go.right_panel"];
        else if( [item.itemIdentifier isEqualToString:g_FileCollectorToolbarIdentifier] )
            [self configureFileCollectorItem:item];
    }
}

- (void)updateFileCollectorState
{
    dispatch_assert_main_queue();
    for( NSToolbarItem *const item in m_Toolbar.items ) {
        if( [item.itemIdentifier isEqualToString:g_FileCollectorToolbarIdentifier] )
            [self configureFileCollectorItem:item];
    }
}

- (void)buildToolbar
{
    m_Toolbar = [[NSToolbar alloc] initWithIdentifier:g_ToolbarIdentifier];
    m_Toolbar.delegate = self;
    m_Toolbar.displayMode = NSToolbarDisplayModeIconOnly;
    m_Toolbar.allowsUserCustomization = true;
    m_Toolbar.autosavesConfiguration = true;
    m_Toolbar.showsBaselineSeparator = false;
}

static NSImage *MakeBackupToolImage()
{
    const auto path = @"/System/Library/CoreServices/CoreTypes.bundle/Contents/Resources/"
                      @"GenericQuestionMarkIcon.icns";
    const auto image = [[NSImage alloc] initWithContentsOfURL:[NSURL fileURLWithPath:path isDirectory:false]];
    if( !image )
        return nil;
    image.size = NSMakeSize(24, 24);
    return image;
}

static NSImage *ImageForTool(const nc::panel::ExternalTool &_et)
{
    std::filesystem::path tool_path = _et.m_ExecutablePath;
    if( !std::filesystem::exists(tool_path) ) {
        // presumably this is a short name of a CLI tool, i.e. 'zip'. let's resolve it
        const auto paths = nc::base::WhereIs(_et.m_ExecutablePath);
        if( paths.empty() )
            return MakeBackupToolImage(); // sorry, can't find, give up
        tool_path = paths.front();
    }

    NSURL *const exec_url = [[NSURL alloc] initFileURLWithPath:[NSString stringWithUTF8StdString:tool_path.native()]];
    if( !exec_url )
        return MakeBackupToolImage();

    NSImage *img;
    [exec_url getResourceValue:&img forKey:NSURLEffectiveIconKey error:nil];
    if( !img )
        return MakeBackupToolImage();

    img.size = NSMakeSize(24, 24);
    return img;
}

static NSString *EncodeToolIdentifier(const ExternalTool &_et)
{
    const std::string identifier = fmt::format("{}{}", g_ExternalToolsIdentifiersPrefix, _et.m_UUID.ToString());
    return [NSString stringWithUTF8StdString:identifier];
}

- (std::shared_ptr<const ExternalTool>)findToolWithIdentifier:(NSString *)_identifier
{
    std::string_view identifier = _identifier.UTF8String;
    if( identifier.starts_with(g_ExternalToolsIdentifiersPrefix) ) {
        identifier.remove_prefix(g_ExternalToolsIdentifiersPrefix.length());
        if( const auto uuid = nc::base::UUID::FromString(identifier) ) {
            return m_Storage->GetTool(uuid.value());
        }
    }
    return nullptr;
}

- (void)setupExternalToolItem:(NSToolbarItem *)_item forTool:(const nc::panel::ExternalTool &)_et
{
    const auto title = [NSString stringWithUTF8StdString:_et.m_Title];
    _item.image = ImageForTool(_et);
    _item.label = title;
    _item.paletteLabel = title;
    _item.target = self;
    _item.action = @selector(onExternalToolAction:);
    _item.toolTip = [&] {
        const auto hotkey = _et.m_Shorcut.PrettyString();
        if( hotkey.length == 0 )
            return title;
        else
            return [NSString stringWithFormat:@"%@ (%@)", title, hotkey];
    }();
}

static NSView *MakeOperationsPoolPalettePreviewView()
{
    NCOpsPoolView *const preview = [[NCOpsPoolView alloc] initWithFrame:NSMakeRect(0., 0., 180., 38.)];
    preview.translatesAutoresizingMaskIntoConstraints = false;
    preview.active = true;

    NSProgressIndicator *const bar = [[NSProgressIndicator alloc] initWithFrame:NSZeroRect];
    bar.translatesAutoresizingMaskIntoConstraints = false;
    bar.style = NSProgressIndicatorStyleBar;
    bar.indeterminate = false;
    bar.minValue = 0.;
    bar.maxValue = 1.;
    bar.doubleValue = 0.45;
    bar.controlSize = NSControlSizeSmall;
    [preview addSubview:bar];

    [NSLayoutConstraint activateConstraints:@[
        [preview.widthAnchor constraintEqualToConstant:180.],
        [preview.heightAnchor constraintEqualToConstant:38.],
        [bar.leadingAnchor constraintEqualToAnchor:preview.leadingAnchor constant:12.],
        [bar.trailingAnchor constraintEqualToAnchor:preview.trailingAnchor constant:-12.],
        [bar.centerYAnchor constraintEqualToAnchor:preview.centerYAnchor],
    ]];
    return preview;
}

- (NSToolbarItem *)toolbar:(NSToolbar *) [[maybe_unused]] _toolbar
        itemForItemIdentifier:(NSString *)itemIdentifier
    willBeInsertedIntoToolbar:(BOOL)_flag
{
    if( [itemIdentifier isEqualToString:@"filepanels_left_goto_button"] ) {
        NSToolbarItem *const item = [[NSToolbarItem alloc] initWithItemIdentifier:itemIdentifier];
        [self configureGoToItem:item action:@selector(onLeftPanelGoToButtonAction:)];
        return item;
    }
    if( [itemIdentifier isEqualToString:@"filepanels_right_goto_button"] ) {
        NSToolbarItem *const item = [[NSToolbarItem alloc] initWithItemIdentifier:itemIdentifier];
        [self configureGoToItem:item action:@selector(onRightPanelGoToButtonAction:)];
        return item;
    }
    if( [itemIdentifier isEqualToString:g_FileCollectorToolbarIdentifier] ) {
        NSToolbarItem *const item = [[NSToolbarItem alloc] initWithItemIdentifier:itemIdentifier];
        [self configureFileCollectorItem:item];
        return item;
    }
    if( [itemIdentifier isEqualToString:@"operations_pool"] ) {
        NSToolbarItem *const item = [[NSToolbarItem alloc] initWithItemIdentifier:itemIdentifier];
        item.view = _flag ? m_PoolViewController.view : MakeOperationsPoolPalettePreviewView();
        item.paletteLabel = item.label = NSLocalizedString(@"Operations", "Toolbar palette");
        item.bordered = false;
        return item;
    }
    if( const auto tool = [self findToolWithIdentifier:itemIdentifier] ) {
        NSToolbarItem *item = [[NSToolbarItem alloc] initWithItemIdentifier:itemIdentifier];
        [self setupExternalToolItem:item forTool:*tool];
        return item;
    }

    return nil;
}

- (id)representedObject
{
    return m_RepresentedObject;
}

- (IBAction)onExternalToolAction:(id)sender
{
    if( auto i = nc::objc_cast<NSToolbarItem>(sender) )
        if( auto tool = [self findToolWithIdentifier:i.itemIdentifier] ) {
            m_RepresentedObject = [[AnyHolder alloc] initWithAny:std::any{tool}];
            [NSApp sendAction:@selector(onExecuteExternalTool:) to:nil from:self];
            m_RepresentedObject = nil;
        }
}

- (NSArray *)toolbarDefaultItemIdentifiers:(NSToolbar *) [[maybe_unused]] _toolbar
{
    static NSArray *allowed_items = @[
        @"filepanels_left_goto_button",
        NSToolbarFlexibleSpaceItemIdentifier,
        @"operations_pool",
        NSToolbarFlexibleSpaceItemIdentifier,
        @"filepanels_file_collector_button",
        @"filepanels_right_goto_button"
    ];

    return allowed_items;
}

- (NSArray *)toolbarAllowedItemIdentifiers:(NSToolbar *) [[maybe_unused]] _toolbar
{
    return m_AllowedToolbarItemsIdentifiers;
}

- (void)buildAllowedIdentifiers
{
    // this is a bit redundant, since we're building this list for _every_ window, and this list is
    // the same for them
    NSMutableArray *a = [[NSMutableArray alloc] init];
    [a addObject:@"filepanels_left_goto_button"];
    [a addObject:@"filepanels_file_collector_button"];
    [a addObject:@"filepanels_right_goto_button"];
    [a addObject:@"operations_pool"];

    const std::vector<std::shared_ptr<const ExternalTool>> tools = m_Storage->GetAllTools();
    for( const auto &tool : tools ) {
        [a addObject:EncodeToolIdentifier(*tool)];
    }

    [a addObject:NSToolbarFlexibleSpaceItemIdentifier];
    [a addObject:NSToolbarSpaceItemIdentifier];

    m_AllowedToolbarItemsIdentifiers = a;
}

- (void)externalToolsChanged
{
    dispatch_assert_main_queue();
    std::vector<int> to_remove;
    for( NSToolbarItem *i in m_Toolbar.items ) {
        //        if( [i.itemIdentifier hasPrefix:g_ExternalToolsIdentifiersPrefix] ) {
        if( std::string_view(i.itemIdentifier.UTF8String).starts_with(g_ExternalToolsIdentifiersPrefix) ) {
            //            const int n = atoi(i.itemIdentifier.UTF8String + g_ExternalToolsIdentifiersPrefix.length);
            if( const auto tool = [self findToolWithIdentifier:i.itemIdentifier] ) {
                [self setupExternalToolItem:i forTool:*tool];
            }
            else
                to_remove.push_back(static_cast<int>([m_Toolbar.items indexOfObject:i]));
        }
    }

    // this will immediately trigger removing of same elements from other windows' toolbars.
    // this is intended and should work fine.
    std::ranges::reverse(to_remove);
    for( auto i : to_remove )
        [m_Toolbar removeItemAtIndex:i];

    [self buildAllowedIdentifiers];
}

@end
