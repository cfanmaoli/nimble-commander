// Copyright (C) 2013-2025 Michael Kazakov. Subject to GNU General Public License version 3.
#include <Base/CommonPaths.h>
#include <Utility/PathManip.h>
#include <Utility/NSView+Sugar.h>
#include <Utility/ColoredSeparatorLine.h>
#include <VFS/Native.h>
#include <NimbleCommander/Bootstrap/AppDelegate.h>
#include <NimbleCommander/Bootstrap/Config.h>
#include <NimbleCommander/Bootstrap/NativeVFSHostInstance.h>
#include <Config/Json.h>
#include <NimbleCommander/Core/Alert.h>
#include <NimbleCommander/Core/ActionsShortcutsManager.h>
#include <NimbleCommander/Core/SandboxManager.h>
#include <NimbleCommander/Core/Theming/Theme.h>
#include <NimbleCommander/Core/Theming/ThemesManager.h>
#include <NimbleCommander/States/MainWindowController.h>
#include "MainWindowFilePanelState.h"
#include "../WindowRestorationPolicy.h"
#include "PanelController.h"
#include "PanelController+DataAccess.h"
#include "MainWindowFilePanelsStateToolbarDelegate.h"
#include "Favorites.h"
#include "Views/QuickLookOverlay.h"
#include "Views/FilePanelMainSplitView.h"
#include "PanelOverlay.h"
#include "Views/BriefSystemOverview.h"
#include "Views/FilePanelOverlappedTerminal.h"
#include "Views/FileCollectorOverlay.h"
#include "Helpers/FileCollectorStorage.h"
#include <NimbleCommander/States/Terminal/SettingsAdaptor.h>
#include <Term/Task.h>
#include <Panel/PanelData.h>
#include "PanelView.h"
#include <Operations/Pool.h>
#include <Operations/PoolViewController.h>
#include "Views/QuickLookPanel.h"
#include "PanelAux.h"
#include "PanelControllerPersistency.h"
#include "Helpers/ClosedPanelsHistory.h"
#include "PanelHistory.h"
#include "MainWindowFilePanelState+TabsSupport.h"
#include "ToolsMenuDelegate.h"
#include <Utility/ObjCpp.h>
#include <Utility/StringExtras.h>
#include <Base/dispatch_cpp.h>
#include <algorithm>
#include <chrono>
#include <Base/debug.h>

using namespace nc;
using namespace nc::panel;
using namespace std::literals;

static const auto g_ConfigGoToActivation = "filePanel.general.goToButtonForcesPanelActivation";
static const auto g_ConfigInitialLeftPath = "filePanel.general.initialLeftPanelPath";
static const auto g_ConfigInitialRightPath = "filePanel.general.initialRightPanelPath";
static const auto g_ConfigGeneralShowTabs = "general.showTabs";
static const auto g_ConfigOppositePanelTerminalFollowsFolder = "terminal.oppositePanelFollowsFolder";
static const auto g_ResorationPanelsKey = "panels_v1";
static const auto g_ResorationUIKey = "uiState";
static const auto g_ResorationUISelectedLeftTab = "selectedLeftTab";
static const auto g_ResorationUISelectedRightTab = "selectedRightTab";
static const auto g_ResorationUIFocusedSide = "focusedSide";
static const auto g_InitialStatePath = "filePanel.initialState";
static const auto g_InitialStateLeftDefaults = "left";
static const auto g_InitialStateRightDefaults = "right";

static bool GoToForcesPanelActivation()
{
    static const auto fetch = [] { return GlobalConfig().GetBool(g_ConfigGoToActivation); };
    static bool force = [] {
        [[clang::no_destroy]] static const auto ticket =
            GlobalConfig().Observe(g_ConfigGoToActivation, [] { force = fetch(); });
        return fetch();
    }();
    return force;
}

static NSString *TrimmedTitleForWindow(NSString *_title, NSWindow *_window);
static NSString *TitleForData(const data::Model *_data);

@implementation MainWindowFilePanelState

@synthesize splitView = m_SplitView;
@synthesize overlayHost = m_OverlayHost;
@synthesize closedPanelsHistory = m_ClosedPanelsHistory;
@synthesize fileCollectorStorage = m_FileCollectorStorage;
@synthesize favoriteLocationsStorage = m_FavoriteLocationsStorage;

- (void)setFileCollectorStorage:(std::shared_ptr<nc::panel::FileCollectorStorage>)_storage
{
    m_FileCollectorStorage = std::move(_storage);
    [m_ToolbarDelegate setFileCollectorStorage:m_FileCollectorStorage];
}

- (instancetype)initBaseWithFrame:(NSRect)frameRect
                          andPool:(nc::ops::Pool &)_pool
                     panelFactory:(std::function<PanelController *()>)_panel_factory
       controllerStateJSONDecoder:(ControllerStateJSONDecoder &)_controller_json_decoder
                   QLPanelAdaptor:(NCPanelQLPanelAdaptor *)_ql_panel_adaptor
{
    assert(_panel_factory);
    self = [super initWithFrame:frameRect];
    if( self ) {
        m_PanelFactory = std::move(_panel_factory);
        m_ControllerStateJSONDecoder = &_controller_json_decoder;
        m_ClosedPanelsHistory = nullptr;
        m_OperationsPool = _pool.shared_from_this();
        m_ShowTabs = GlobalConfig().GetBool(g_ConfigGeneralShowTabs);
        m_ShuttingDownOperations = false;
        m_QLPanelAdaptor = _ql_panel_adaptor;

        m_LeftPanelControllers.emplace_back(m_PanelFactory());
        [self attachPanel:m_LeftPanelControllers.front()];

        m_RightPanelControllers.emplace_back(m_PanelFactory());
        [self attachPanel:m_RightPanelControllers.front()];

        [self CreateControls];

        [self updateTabBarsVisibility];

        [self setupNotificationsCallbacks];
    }
    return self;
}

- (instancetype)initWithFrame:(NSRect)frameRect
                       andPool:(nc::ops::Pool &)_pool
            loadDefaultContent:(bool)_load_content
                  panelFactory:(std::function<PanelController *()>)_panel_factory
    controllerStateJSONDecoder:(ControllerStateJSONDecoder &)_controller_json_decoder
                QLPanelAdaptor:(NCPanelQLPanelAdaptor *)_ql_panel_adaptor
{
    self = [self initBaseWithFrame:frameRect
                           andPool:_pool
                      panelFactory:std::move(_panel_factory)
        controllerStateJSONDecoder:_controller_json_decoder
                    QLPanelAdaptor:_ql_panel_adaptor];
    if( self ) {
        if( _load_content ) {
            [self restoreDefaultPanelOptions];
            [self loadDefaultPanelContent];
        }
    }
    return self;
}

- (void)restoreDefaultPanelOptions
{
    const auto defaults = StateConfig().Get(g_InitialStatePath);
    if( defaults.GetType() != nc::config::kObjectType )
        return;

    const auto left_it = defaults.FindMember(g_InitialStateLeftDefaults);
    if( left_it != defaults.MemberEnd() )
        m_ControllerStateJSONDecoder->Decode(left_it->value, m_LeftPanelControllers.front());

    const auto right_it = defaults.FindMember(g_InitialStateRightDefaults);
    if( right_it != defaults.MemberEnd() )
        m_ControllerStateJSONDecoder->Decode(right_it->value, m_RightPanelControllers.front());
}

- (void)setupNotificationsCallbacks
{
    m_ConfigTickets.emplace_back(
        GlobalConfig().Observe(g_ConfigGeneralShowTabs, nc::objc_callback(self, @selector(onShowTabsSettingChanged))));
    m_ThemesObservationTicket = NCAppDelegate.me.themesManager.ObserveChanges(
        nc::ThemesManager::Notifications::FilePanelsGeneral, nc::objc_callback(self, @selector(onThemeChanged)));
}

- (void)dealloc
{
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

- (BOOL)acceptsFirstResponder
{
    return true;
}

- (void)setNextResponder:(NSResponder *)newNextResponder
{
    if( self.attachedResponder ) {
        [self.attachedResponder setNextResponder:newNextResponder];
        return;
    }
    [super setNextResponder:newNextResponder];
}

- (void)setAttachedResponder:(AttachedResponder *)attachedResponder
{
    if( m_AttachedResponder == attachedResponder )
        return;
    m_AttachedResponder = attachedResponder;

    if( m_AttachedResponder ) {
        auto current = self.nextResponder;
        [super setNextResponder:m_AttachedResponder];
        m_AttachedResponder.nextResponder = current;
    }
}

- (AttachedResponder *)attachedResponder
{
    return m_AttachedResponder;
}

- (NSToolbar *)windowStateToolbar
{
    return m_ToolbarDelegate.toolbar;
}

- (NSView *)windowStateContentView
{
    return self;
}

- (BOOL)isOpaque
{
    return true;
}

- (BOOL)wantsUpdateLayer
{
    return true;
}

- (void)updateLayer
{
    self.layer.backgroundColor = nc::CurrentTheme()->FilePanelsGeneralOverlayColor().CGColor;
}

- (void)loadDefaultPanelContent
{
    using nc::utility::PathManip;
    auto left_controller = m_LeftPanelControllers.front();
    auto right_controller = m_RightPanelControllers.front();
    std::vector<std::string> left_panel_desired_paths;
    std::vector<std::string> right_panel_desired_paths;

    // 1st attempt - load editable default path from config
    left_panel_desired_paths.emplace_back(EnsureTrailingSlash(
        PathManip::Expand(GlobalConfig().GetString(g_ConfigInitialLeftPath), nc::base::CommonPaths::Home(), {})));
    right_panel_desired_paths.emplace_back(EnsureTrailingSlash(
        PathManip::Expand(GlobalConfig().GetString(g_ConfigInitialRightPath), nc::base::CommonPaths::Home(), {})));

    // 2nd attempt - load home path
    left_panel_desired_paths.emplace_back(nc::base::CommonPaths::Home());
    right_panel_desired_paths.emplace_back(nc::base::CommonPaths::Home());

    // 3rd attempt - load first reachable folder in case of sandboxed environment
    if( nc::base::AmISandboxed() ) {
        left_panel_desired_paths.emplace_back(SandboxManager::Instance().FirstFolderWithAccess());
        right_panel_desired_paths.emplace_back(SandboxManager::Instance().FirstFolderWithAccess());
    }

    // 4rth attempt - load dir at startup cwd
    left_panel_desired_paths.emplace_back(nc::base::CommonPaths::StartupCWD());
    right_panel_desired_paths.emplace_back(nc::base::CommonPaths::StartupCWD());

    static void (*const try_to_load)(std::shared_ptr<std::vector<std::string>>, __weak PanelController *, size_t) =
        [](std::shared_ptr<std::vector<std::string>> _paths, __weak PanelController *_weak_panel, size_t _index) {
            PanelController *const p = _weak_panel;
            if( p == nil || !_paths || _index >= _paths->size() )
                return;
            auto req = std::make_shared<DirectoryChangeRequest>();
            req->RequestedDirectory = (*_paths)[_index];
            req->VFS = nc::bootstrap::NativeVFSHostInstance().SharedPtr();
            req->PerformAsynchronous = true;
            auto expected_epoch = std::make_shared<uint64_t>(0);
            req->LoadingResultEpoch = expected_epoch;
            req->LoadingResultCallback = [_paths, _weak_panel, _index, expected_epoch](
                                             const std::expected<void, Error> &_r) {
                if( _r || _r.error() == Error{Error::POSIX, ECANCELED} || _index + 1 >= _paths->size() )
                    return;
                dispatch_to_main_queue([_paths, _weak_panel, _index, expected_epoch] {
                    if( PanelController *const p2 = _weak_panel; p2 != nil && p2.navigationEpoch == *expected_epoch )
                        try_to_load(_paths, _weak_panel, _index + 1);
                });
            };
            if( const auto sync_rc = [p GoToDirWithContext:req]; !sync_rc )
                try_to_load(_paths, _weak_panel, _index + 1);
        };

    try_to_load(std::make_shared<std::vector<std::string>>(std::move(left_panel_desired_paths)), left_controller, 0);
    try_to_load(std::make_shared<std::vector<std::string>>(std::move(right_panel_desired_paths)), right_controller, 0);
}

- (void)CreateControls
{
    m_SplitView = [[FilePanelMainSplitView alloc] initWithFrame:NSRect()
                                        actionsShortcutsManager:NCAppDelegate.me.actionsShortcutsManager];
    m_SplitView.translatesAutoresizingMaskIntoConstraints = NO;
    m_OverlayHost = [[NCPanelOverlayHost alloc] initWithSplitView:m_SplitView];
    [m_SplitView.leftTabbedHolder addPanel:m_LeftPanelControllers.front().view];
    [m_SplitView.rightTabbedHolder addPanel:m_RightPanelControllers.front().view];
    m_SplitView.leftTabbedHolder.tabBar.delegate = self;
    m_SplitView.rightTabbedHolder.tabBar.delegate = self;
    [self addSubview:m_SplitView];

    m_SeparatorLine = [[ColoredSeparatorLine alloc] initWithFrame:NSRect()];
    m_SeparatorLine.translatesAutoresizingMaskIntoConstraints = NO;
    m_SeparatorLine.borderColor = nc::CurrentTheme()->FilePanelsGeneralTopSeparatorColor();
    [self addSubview:m_SeparatorLine];

    m_ToolbarDelegate = [[MainWindowFilePanelsStateToolbarDelegate alloc]
           initWithToolsStorage:NCAppDelegate.me.externalTools
        actionsShortcutsManager:NCAppDelegate.me.actionsShortcutsManager
                 operationsPool:self.operationsPool
           fileCollectorStorage:[NCAppDelegate.me fileCollectorStorageIfLoaded]];

    auto views = NSDictionaryOfVariableBindings(m_SeparatorLine, m_SplitView);
    auto contraints = {@"V:|-(==0@250)-[m_SeparatorLine(==1)]-(==0)-[m_SplitView(>=150@500)]-(==0)-|",
                       @"|-(0)-[m_SplitView]-(0)-|",
                       @"|-(==0)-[m_SeparatorLine]-(==0)-|"};
    for( auto vis_fmt : contraints )
        [self addConstraints:[NSLayoutConstraint constraintsWithVisualFormat:vis_fmt
                                                                     options:0
                                                                     metrics:nil
                                                                       views:views]];
}

- (void)windowStateDidBecomeAssigned
{
    NSLayoutConstraint *c = [NSLayoutConstraint constraintWithItem:m_SeparatorLine
                                                         attribute:NSLayoutAttributeTop
                                                         relatedBy:NSLayoutRelationEqual
                                                            toItem:self.window.contentLayoutGuide
                                                         attribute:NSLayoutAttributeTop
                                                        multiplier:1
                                                          constant:0];
    c.active = true;
    self.window.backgroundColor = nc::CurrentTheme()->FilePanelsGeneralOverlayColor();
    [self setNeedsDisplay:true];

    if( m_LastResponder ) {
        // if we already were active and have some focused view - restore it
        [self.window makeFirstResponder:m_LastResponder];
        m_LastResponder = nil;
    }
    else {
        // if we don't know which view should be active - make left panel a first responder
        [self.window makeFirstResponder:m_SplitView.leftTabbedHolder.current];
    }

    [self updateTitle];
}

- (void)viewWillMoveToWindow:(NSWindow *)_wnd
{
    if( _wnd == nil ) {
        m_LastResponder = nil;
        if( auto resp = nc::objc_cast<NSView>(self.window.firstResponder) ) {
            if( [resp isDescendantOf:self] )
                m_LastResponder = resp;
        }
    }
}

- (bool)isPanelActive
{
    return self.activePanelController != nil;
}

- (PanelView *)activePanelView
{
    PanelController *pc = self.activePanelController;
    return pc ? pc.view : nil;
}

- (const data::Model *)activePanelData
{
    PanelController *pc = self.activePanelController;
    return pc ? &pc.data : nullptr;
}

- (PanelController *)activePanelController
{
    if( NSResponder *r = self.window.firstResponder ) {
        for( auto &pc : m_LeftPanelControllers )
            if( r == pc.view )
                return pc;
        for( auto &pc : m_RightPanelControllers )
            if( r == pc.view )
                return pc;
    }
    return nil;
}

- (PanelController *)oppositePanelController
{
    PanelController *act = self.activePanelController;
    if( !act )
        return nil;
    if( act == self.leftPanelController )
        return self.rightPanelController;
    return self.leftPanelController;
}

- (const data::Model *)oppositePanelData
{
    PanelController *pc = self.oppositePanelController;
    return pc ? &pc.data : nullptr;
}

- (PanelView *)oppositePanelView
{
    PanelController *pc = self.oppositePanelController;
    return pc ? pc.view : nil;
}

- (PanelController *)leftPanelController
{
    return nc::objc_cast<PanelController>(m_SplitView.leftTabbedHolder.current.delegate);
}

- (PanelController *)rightPanelController
{
    return nc::objc_cast<PanelController>(m_SplitView.rightTabbedHolder.current.delegate);
}

- (const std::vector<PanelController *> &)leftControllers
{
    return m_LeftPanelControllers;
}

- (const std::vector<PanelController *> &)rightControllers
{
    return m_RightPanelControllers;
}

static bool Has(std::span<PanelController *> _c, PanelController *_p) noexcept
{
    // this is called very often, so in order to help optimizer I manually removed all
    // Objective-C / ARC related semantics by casting everything to raw void*.
    // the difference between assembly outputs is huge.
    // NOLINTBEGIN(bugprone-bitwise-pointer-cast)
    const void *const *first = std::bit_cast<const void *const *>(_c.data());
    // NOLINTEND(bugprone-bitwise-pointer-cast)
    const void *const *last = first + _c.size();
    const void *value = (__bridge const void *)_p;
    return std::find(first, last, value) != last;
}

- (bool)isLeftController:(PanelController *)_controller
{
    return Has(m_LeftPanelControllers, _controller);
}

- (bool)isRightController:(PanelController *)_controller
{
    return Has(m_RightPanelControllers, _controller);
}

- (void)changeFocusedSide
{
    if( m_SplitView.anyOverlayed ) {
        // Tab moves focus from the owner panel into a focusable opposite-panel overlay (e.g. terminal, collector,
        // tree).
        if( id<NCPanelOverlay> overlay = m_OverlayHost.activeOverlay;
            overlay != nil && overlay.overlayAcceptsFocus && self.activePanelController == m_OverlayHost.ownerPanel &&
            [overlay respondsToSelector:@selector(focusOverlay)] )
            [overlay focusOverlay];
        return;
    }
    if( auto cur = self.activePanelController ) {
        if( [self isLeftController:cur] )
            [self.window makeFirstResponder:m_SplitView.rightTabbedHolder.current];
        else
            [self.window makeFirstResponder:m_SplitView.leftTabbedHolder.current];
    }
}

- (void)ActivatePanelByController:(PanelController *)controller
{
    [controller triggerDeferredInitialLoadIfNeeded];
    if( [self isLeftController:controller] ) {
        if( m_SplitView.leftTabbedHolder.current == controller.view ) {
            [self.window makeFirstResponder:m_SplitView.leftTabbedHolder.current];
            return;
        }
        for( NSTabViewItem *it in m_SplitView.leftTabbedHolder.tabView.tabViewItems )
            if( it.view == controller.view ) {
                [m_SplitView.leftTabbedHolder.tabView selectTabViewItem:it];
                [self.window makeFirstResponder:controller.view];
                return;
            }
    }
    else if( [self isRightController:controller] ) {
        if( m_SplitView.rightTabbedHolder.current == controller.view ) {
            [self.window makeFirstResponder:m_SplitView.rightTabbedHolder.current];
            return;
        }
        for( NSTabViewItem *it in m_SplitView.rightTabbedHolder.tabView.tabViewItems )
            if( it.view == controller.view ) {
                [m_SplitView.rightTabbedHolder.tabView selectTabViewItem:it];
                [self.window makeFirstResponder:controller.view];
                return;
            }
    }
}

- (void)activePanelChangedTo:(PanelController *)controller
{
    [self updateTitle];
    m_LastFocusedPanelController = controller;
    [self synchronizeTerminalInOppositePanelWithPanel:controller];
    if( m_QLPanelAdaptor.isVisible && m_QLPanelAdaptor.owner == self )
        [controller updateAttachedQuickLook];
    [self markRestorableStateAsInvalid];
}

- (PanelController *)targetPanelController
{
    if( PanelController *const active = self.activePanelController )
        return active;
    PanelController *const last = m_LastFocusedPanelController;
    if( last != nil && (last == self.leftPanelController || last == self.rightPanelController) )
        return last;
    return self.leftPanelController;
}

- (void)updateTitle
{
    self.window.title = TrimmedTitleForWindow(TitleForData(self.activePanelData), self.window);
}

static nc::config::Value EncodePanelsStates(const std::vector<PanelController *> &_left,
                                            const std::vector<PanelController *> &_right)
{
    nc::config::Value json{nc::config::kArrayType};
    nc::config::Value left{nc::config::kArrayType};
    nc::config::Value right{nc::config::kArrayType};

    const auto encoding_opts = ControllerStateEncoding::EncodeEverything;
    PanelDataPersistency persistency(*NCAppDelegate.me.networkConnectionsManager); // TODO: evil, fix

    // NOLINTBEGIN(misc-const-correctness)

    for( PanelController *pc : _left )
        if( auto v = ControllerStateJSONEncoder{pc, persistency}.Encode(encoding_opts);
            v.GetType() != nc::config::kNullType )
            left.PushBack(std::move(v));

    for( PanelController *pc : _right )
        if( auto v = ControllerStateJSONEncoder{pc, persistency}.Encode(encoding_opts);
            v.GetType() != nc::config::kNullType )
            right.PushBack(std::move(v));

    // NOLINTEND(misc-const-correctness)

    json.PushBack(std::move(left));
    json.PushBack(std::move(right));

    return json;
}

static nc::config::Value EncodeUIState(MainWindowFilePanelState *_state)
{
    using namespace nc::config;
    nc::config::Value ui{kObjectType};

    ui.AddMember(g_ResorationUISelectedLeftTab, nc::config::Value(_state.leftTabbedHolder.selectedIndex));

    ui.AddMember(g_ResorationUISelectedRightTab, nc::config::Value(_state.rightTabbedHolder.selectedIndex));

    const auto right_side_selected = [_state isRightController:_state.targetPanelController];
    ui.AddMember(g_ResorationUIFocusedSide, MakeStandaloneString(right_side_selected ? "right" : "left"));

    return ui;
}

// Identifies this run of the app in the encoded panels state, see WindowRestorationPolicy.h.
static const std::string &SessionTag()
{
    [[clang::no_destroy]] static const std::string tag = NSUUID.UUID.UUIDString.UTF8String;
    return tag;
}

- (nc::config::Value)encodeRestorableState
{
    nc::config::Value json{nc::config::kObjectType};

    json.AddMember(nc::bootstrap::g_WindowStateSessionKey, nc::config::MakeStandaloneString(SessionTag()));
    const int64_t written_at =
        std::chrono::duration_cast<std::chrono::milliseconds>(std::chrono::system_clock::now().time_since_epoch())
            .count();
    json.AddMember(nc::bootstrap::g_WindowStateWrittenAtKey, nc::config::Value(written_at));

    json.AddMember(g_ResorationPanelsKey, EncodePanelsStates(m_LeftPanelControllers, m_RightPanelControllers));
    json.AddMember(g_ResorationUIKey, EncodeUIState(self));

    return json;
}

- (bool)decodeRestorableState:(const nc::config::Value &)_state
{
    using namespace nc::config;

    if( !_state.IsObject() )
        return false;

    int active_left_tab = 0;
    int active_right_tab = 0;
    if( _state.HasMember(g_ResorationUIKey) ) {
        const auto &json_ui = _state[g_ResorationUIKey];
        if( json_ui.IsObject() ) {
            if( const auto sel_left = GetOptionalIntFromObject(json_ui, g_ResorationUISelectedLeftTab) )
                active_left_tab = std::max(*sel_left, 0);
            if( const auto sel_right = GetOptionalIntFromObject(json_ui, g_ResorationUISelectedRightTab) )
                active_right_tab = std::max(*sel_right, 0);
        }
    }

    if( _state.HasMember(g_ResorationPanelsKey) ) {
        const auto &json_panels = _state[g_ResorationPanelsKey];
        if( json_panels.IsArray() && json_panels.Size() == 2 ) {
            const auto &left = json_panels[0];
            if( left.IsArray() ) {
                int tab_idx = 0;
                for( auto i = left.Begin(), e = left.End(); i != e; ++i, ++tab_idx ) {
                    const bool is_active = (tab_idx == active_left_tab);
                    if( i != left.Begin() ) {
                        auto pc = m_PanelFactory();
                        [self attachPanel:pc];
                        [self addNewControllerOnLeftPane:pc];
                        m_ControllerStateJSONDecoder->Decode(*i, pc, is_active);
                    }
                    else
                        m_ControllerStateJSONDecoder->Decode(*i, m_LeftPanelControllers.front(), is_active);
                }
            }

            const auto &right = json_panels[1];
            if( right.IsArray() ) {
                int tab_idx = 0;
                for( auto i = right.Begin(), e = right.End(); i != e; ++i, ++tab_idx ) {
                    const bool is_active = (tab_idx == active_right_tab);
                    if( i != right.Begin() ) {
                        auto pc = m_PanelFactory();
                        [self attachPanel:pc];
                        [self addNewControllerOnRightPane:pc];
                        m_ControllerStateJSONDecoder->Decode(*i, pc, is_active);
                    }
                    else
                        m_ControllerStateJSONDecoder->Decode(*i, m_RightPanelControllers.front(), is_active);
                }
            }
        }
    }
    if( _state.HasMember(g_ResorationUIKey) ) {
        const auto &json_ui = _state[g_ResorationUIKey];
        if( json_ui.IsObject() ) {
            // invalid indeces are ok here, they will be discarded by FilePanelsTabbedHolder
            if( auto sel_left = GetOptionalIntFromObject(json_ui, g_ResorationUISelectedLeftTab) )
                [self.leftTabbedHolder selectTabAtIndex:*sel_left];
            if( auto sel_right = GetOptionalIntFromObject(json_ui, g_ResorationUISelectedRightTab) )
                [self.rightTabbedHolder selectTabAtIndex:*sel_right];
            [self.leftPanelController triggerDeferredInitialLoadIfNeeded];
            [self.rightPanelController triggerDeferredInitialLoadIfNeeded];
            if( auto side = GetOptionalStringFromObject(json_ui, g_ResorationUIFocusedSide) ) {
                const auto focus = [&]() -> PanelController * {
                    if( *side == "right"s )
                        return self.rightPanelController;
                    else if( *side == "left"s )
                        return self.leftPanelController;
                    return nil;
                }();
                if( focus ) {
                    // if we're already assigned to window - set first responder
                    if( self.window )
                        [self ActivatePanelByController:focus];
                    // if not - memorize it, will set on Assigned
                    else {
                        m_LastResponder = focus.view;
                        m_LastFocusedPanelController = focus;
                    }
                }
            }
        }
    }

    for( const auto &pc : m_LeftPanelControllers )
        [self updateTabNameForController:pc];
    for( const auto &pc : m_RightPanelControllers )
        [self updateTabNameForController:pc];

    const auto panel_restored = [](PanelController *const _pc) {
        return _pc != nil && (_pc.data.IsLoaded() || _pc.isDoingBackgroundLoading || _pc.hasDeferredInitialLoad);
    };
    return panel_restored(self.leftPanelController) && panel_restored(self.rightPanelController);
}

- (void)markRestorableStateAsInvalid
{
    if( auto wc = nc::objc_cast<NCMainWindowController>(self.window.delegate) )
        [wc invalidateRestorableState];
}

- (void)saveDefaultInitialState
{
    const auto left_panel = self.leftPanelController;
    if( !left_panel )
        return;

    const auto right_panel = self.rightPanelController;
    if( !right_panel )
        return;

    const auto to_encode = static_cast<ControllerStateEncoding::Options>(ControllerStateEncoding::EncodeDataOptions |
                                                                         ControllerStateEncoding::EncodeViewOptions);

    PanelDataPersistency persistency(*NCAppDelegate.me.networkConnectionsManager); // TODO: evil, fix

    auto left_panel_options = ControllerStateJSONEncoder{left_panel, persistency}.Encode(to_encode);
    if( left_panel_options.GetType() == nc::config::kNullType )
        return;

    auto right_panel_options = ControllerStateJSONEncoder{right_panel, persistency}.Encode(to_encode);
    if( right_panel_options.GetType() == nc::config::kNullType )
        return;

    using namespace nc::config;
    nc::config::Value json{kObjectType};
    json.AddMember(g_InitialStateLeftDefaults, std::move(left_panel_options));
    json.AddMember(g_InitialStateRightDefaults, std::move(right_panel_options));

    StateConfig().Set(g_InitialStatePath, json);
}

- (void)PanelPathChanged:(PanelController *)_panel
{
    if( _panel == nil )
        return;

    if( _panel == self.activePanelController ) {
        [self updateTitle];
        [self synchronizeTerminalInOppositePanelWithPanel:_panel];
    }

    [self updateTabNameForController:_panel];

    if( _panel.isUniform ) {
        if( m_FavoriteLocationsStorage )
            m_FavoriteLocationsStorage->ReportLocationVisit(*_panel.vfs, _panel.currentDirectoryPath);
    }
}

- (void)viewDidMoveToWindow
{
    if( self.window ) {
        [NSNotificationCenter.defaultCenter addObserver:self
                                               selector:@selector(windowDidResize)
                                                   name:NSWindowDidResizeNotification
                                                 object:self.window];
        [NSNotificationCenter.defaultCenter addObserver:self
                                               selector:@selector(windowDidBecomeKey)
                                                   name:NSWindowDidBecomeKeyNotification
                                                 object:self.window];
    }
    else {
        [m_QLPanelAdaptor closeIfOwnedBy:self];
        if( FileCollectorOverlay *const collector = self.fileCollectorInOppositePanel )
            [m_QLPanelAdaptor closeIfOwnedBy:collector];
        [NSNotificationCenter.defaultCenter removeObserver:self name:NSWindowDidResizeNotification object:nil];
        [NSNotificationCenter.defaultCenter removeObserver:self name:NSWindowDidBecomeKeyNotification object:nil];
    }
}

- (void)windowDidResize
{
    [self updateTitle];
}

- (void)windowDidBecomeKey
{
    // The shortcuts might have been changed in the preferences meanwhile.
    if( FilePanelOverlappedTerminal *const terminal = self.terminalInOppositePanel )
        terminal.hint = [self hintForTerminalInOppositePanel];
}

- (void)windowStateWillClose
{
    [m_QLPanelAdaptor closeIfOwnedBy:self];
    [m_OverlayHost teardownAllOverlays];

    for( auto pc : m_LeftPanelControllers )
        [self panelWillBeClosed:pc];
    for( auto pc : m_RightPanelControllers )
        [self panelWillBeClosed:pc];
}

static void AskAboutStoppingRunningOperations(NSWindow *_window, std::function<void(NSModalResponse)> _handler)
{
    assert(_window && _handler);
    NCAlert *const dialog = [[NCAlert alloc] init];
    [dialog addButtonWithTitle:NSLocalizedString(@"Stop and Close",
                                                 "User action to stop running actions and close window")];
    [dialog addButtonWithTitle:NSLocalizedString(@"Cancel", "")];
    dialog.messageText =
        NSLocalizedString(@"The window has running operations. Do you want to stop them and close the window?",
                          "Asking user to close window with some operations running");
    [dialog beginSheetModalForWindow:_window
                   completionHandler:^(NSModalResponse result) {
                     _handler(result);
                   }];
}

- (bool)windowStateShouldClose:(NCMainWindowController *) [[maybe_unused]] _sender
{
    if( m_ShuttingDownOperations )
        return false;

    const auto ops_pool_nonempty = !self.operationsPool.Empty();
    const auto term_busy = self.isAnythingRunningInTerminal;
    if( ops_pool_nonempty || term_busy ) {
        __weak MainWindowFilePanelState *const weak_self = self;
        auto ops_stop_callback = [weak_self](NSModalResponse result) {
            if( result != NSAlertFirstButtonReturn )
                return;
            MainWindowFilePanelState *const me = weak_self;
            if( me == nil || me->m_ShuttingDownOperations )
                return;
            me->m_ShuttingDownOperations = true;
            const auto pool = me->m_OperationsPool;
            dispatch_to_background([pool, weak_self] {
                if( pool )
                    pool->StopAndWaitForShutdown();
                dispatch_to_main_queue([weak_self] {
                    MainWindowFilePanelState *const strong_self = weak_self;
                    if( strong_self == nil )
                        return;
                    strong_self->m_ShuttingDownOperations = false;
                    [strong_self terminateTerminal];
                    // reroute request again to trigger consequent checks
                    [strong_self.window performClose:nil];
                });
            });
        };
        AskAboutStoppingRunningOperations(self.window, ops_stop_callback);
        return false;
    }

    return true;
}

- (std::vector<std::tuple<std::string, VFSHostPtr>>)filePanelsCurrentPaths
{
    std::vector<std::tuple<std::string, VFSHostPtr>> r;
    for( auto c : {&m_LeftPanelControllers, &m_RightPanelControllers} )
        for( auto p : *c )
            if( p.isUniform )
                r.emplace_back(p.currentDirectoryPath, p.vfs);
    return r;
}

- (id<NCPanelPreview>)quickLookOverlayForPanel:(PanelController *)_panel make:(bool)_make_if_absent
{
    const bool is_left = [self isLeftController:_panel];
    const bool is_right = !is_left && [self isRightController:_panel];
    if( !is_left && !is_right )
        return nil;

    const NCPanelOverlaySide side = is_left ? NCPanelOverlaySideRight : NCPanelOverlaySideLeft;
    if( const auto ql =
            nc::objc_cast<NCPanelQLOverlay>([m_OverlayHost overlayWithIdentifier:NCPanelOverlayIdentifierQuickLook]);
        ql != nil && m_OverlayHost.overlaySide == side )
        return ql;

    if( !_make_if_absent || !m_OverlayHost.allowsTransientOverlay )
        return nil;

    const auto rc = NSMakeRect(0, 0, 100, 100);
    const auto view = [[NCPanelQLOverlay alloc] initWithFrame:rc bridge:m_QLPanelAdaptor.bridge config:GlobalConfig()];
    if( ![m_OverlayHost showOverlay:view onSide:side owner:_panel transient:true] )
        return nil;

    return view;
}

- (id<NCPanelPreview>)quickLookForPanel:(PanelController *)_panel make:(bool)_make_if_absent
{
    if( const auto ql = [self quickLookOverlayForPanel:_panel make:false] )
        return ql;

    if( m_QLPanelAdaptor.isVisible && m_QLPanelAdaptor.owner == self )
        return _panel.isActive ? m_QLPanelAdaptor : nil;

    if( !_make_if_absent )
        return nil;

    if( ShowQuickLookAsFloatingPanel() ) {
        if( !_panel.isActive )
            return nil;
        [m_QLPanelAdaptor showForOwner:self parentWindow:self.window];
        return m_QLPanelAdaptor;
    }
    else {
        return [self quickLookOverlayForPanel:_panel make:true];
    }
}

- (BriefSystemOverview *)briefSystemOverviewForPanel:(PanelController *)_panel make:(bool)_make_if_absent
{
    const bool is_left = [self isLeftController:_panel];
    const bool is_right = !is_left && [self isRightController:_panel];
    if( !is_left && !is_right )
        return nil;

    const NCPanelOverlaySide side = is_left ? NCPanelOverlaySideRight : NCPanelOverlaySideLeft;
    if( const auto bso = nc::objc_cast<BriefSystemOverview>(
            [m_OverlayHost overlayWithIdentifier:NCPanelOverlayIdentifierSystemOverview]);
        bso != nil && m_OverlayHost.overlaySide == side )
        return bso;

    if( !_make_if_absent || !m_OverlayHost.allowsTransientOverlay )
        return nil;

    const auto rc = NSMakeRect(0, 0, 100, 100);
    const auto view = [[BriefSystemOverview alloc] initWithFrame:rc];
    if( ![m_OverlayHost showOverlay:view onSide:side owner:_panel transient:true] )
        return nil;

    return view;
}

- (FilePanelOverlappedTerminal *)terminalInOppositePanel
{
    return nc::objc_cast<FilePanelOverlappedTerminal>(
        [m_OverlayHost overlayWithIdentifier:NCPanelOverlayIdentifierTerminal]);
}

// The panel on the other side of the terminal shown in place of the inactive panel - the terminal follows it.
- (PanelController *)panelOwningTerminalInOppositePanel
{
    if( self.terminalInOppositePanel == nil )
        return nil;
    return m_OverlayHost.overlaySide == NCPanelOverlaySideRight ? self.leftPanelController : self.rightPanelController;
}

- (FilePanelOverlappedTerminal *)cachedOrActiveTerminal
{
    if( FilePanelOverlappedTerminal *const active = self.terminalInOppositePanel )
        return active;
    return nc::objc_cast<FilePanelOverlappedTerminal>(
        [m_OverlayHost cachedOverlayForIdentifier:NCPanelOverlayIdentifierTerminal]);
}

- (bool)isAnythingRunningInTerminal
{
    FilePanelOverlappedTerminal *const terminal = self.cachedOrActiveTerminal;
    return terminal != nil && terminal.isAnythingRunning;
}

- (void)terminateTerminal
{
    FilePanelOverlappedTerminal *const terminal = self.cachedOrActiveTerminal;
    [m_OverlayHost dismissOverlayIfIdentifier:NCPanelOverlayIdentifierTerminal];
    [m_OverlayHost removeCachedOverlayForIdentifier:NCPanelOverlayIdentifierTerminal];
    [terminal terminate];
}

- (FilePanelOverlappedTerminal *)openOrReuseTerminalInOppositePanelForPanel:(PanelController *)_panel
                                                           initialDirectory:(const std::string &)_initial_wd
                                                                 syncFolder:(bool)_sync_folder
                                                              newlyLaunched:(bool *)_newly_launched
{
    if( _newly_launched )
        *_newly_launched = false;
    if( _panel == nil || nc::base::AmISandboxed() )
        return nil;

    const bool is_left = [self isLeftController:_panel];
    const bool is_right = !is_left && [self isRightController:_panel];
    if( !is_left && !is_right )
        return nil;
    const NCPanelOverlaySide side = is_left ? NCPanelOverlaySideRight : NCPanelOverlaySideLeft;

    // Reuse the session that was hidden before, so that whatever runs in it keeps running.
    FilePanelOverlappedTerminal *const cached = nc::objc_cast<FilePanelOverlappedTerminal>(
        [m_OverlayHost cachedOverlayForIdentifier:NCPanelOverlayIdentifierTerminal]);
    const bool reuse = cached != nil && cached.state != nc::term::ShellTask::TaskState::Dead;
    FilePanelOverlappedTerminal *const terminal =
        reuse ? cached : [[FilePanelOverlappedTerminal alloc] initWithFrame:NSMakeRect(0, 0, 100, 100)];

    if( ![m_OverlayHost showOverlay:terminal onSide:side owner:_panel transient:false] )
        return nil;

    terminal.hint = [self hintForTerminalInOppositePanel];

    if( reuse ) {
        if( _sync_folder )
            [self synchronizeTerminalInOppositePanelWithPanel:_panel];
    }
    else {
        [cached terminate];
        [m_OverlayHost setCachedOverlay:terminal forIdentifier:NCPanelOverlayIdentifierTerminal];
        __weak MainWindowFilePanelState *weak_self = self;
        __weak FilePanelOverlappedTerminal *weak_terminal = terminal;
        terminal.onShellFirstPrompt = [weak_self, weak_terminal] {
            MainWindowFilePanelState *const me = weak_self;
            FilePanelOverlappedTerminal *const active_terminal = weak_terminal;
            if( me == nil || active_terminal == nil || me.terminalInOppositePanel != active_terminal )
                return;
            if( PanelController *const owner = me.panelOwningTerminalInOppositePanel )
                [me synchronizeTerminalInOppositePanelWithPanel:owner];
        };
        terminal.onShellDied = [weak_self, weak_terminal] {
            // The user has ended the shell, e.g. with "exit" - forget the session and bring the panel back.
            MainWindowFilePanelState *const me = weak_self;
            FilePanelOverlappedTerminal *const dead_terminal = weak_terminal;
            if( me == nil || dead_terminal == nil )
                return;
            if( [me->m_OverlayHost cachedOverlayForIdentifier:NCPanelOverlayIdentifierTerminal] != dead_terminal )
                return;
            if( me.terminalInOppositePanel == dead_terminal )
                [me closeTerminalInOppositePanel];
            [dead_terminal terminate];
            [me->m_OverlayHost removeCachedOverlayForIdentifier:NCPanelOverlayIdentifierTerminal];
        };

        if( ![terminal runShell:_initial_wd] ) {
            [self closeTerminalInOppositePanel];
            [m_OverlayHost removeCachedOverlayForIdentifier:NCPanelOverlayIdentifierTerminal];
            nc::term::ReportTerminalLaunchFailure(self.window, terminal.hasSupportedShell);
            return nil;
        }
        if( _newly_launched )
            *_newly_launched = true;
    }
    return terminal;
}

- (void)toggleTerminalInOppositePanel
{
    if( self.terminalInOppositePanel ) {
        [self closeTerminalInOppositePanel];
        return;
    }

    PanelController *const panel = self.targetPanelController;
    if( panel == nil ) {
        NSBeep();
        return;
    }

    // An empty path makes the shell start in the home directory, e.g. when the panel shows an archive.
    std::string working_directory;
    if( panel.isUniform && panel.vfs->IsNativeFS() )
        working_directory = panel.currentDirectoryPath;

    FilePanelOverlappedTerminal *const terminal = [self openOrReuseTerminalInOppositePanelForPanel:panel
                                                                                  initialDirectory:working_directory
                                                                                        syncFolder:true
                                                                                     newlyLaunched:nullptr];
    if( terminal )
        [terminal focusTerminal];
}

- (FileCollectorOverlay *)fileCollectorInOppositePanel
{
    return nc::objc_cast<FileCollectorOverlay>(
        [m_OverlayHost overlayWithIdentifier:NCPanelOverlayIdentifierFileCollector]);
}

- (FileCollectorOverlay *)openOrReuseFileCollectorForPanel:(PanelController *)_panel
{
    if( _panel == nil )
        return nil;
    const bool is_left = [self isLeftController:_panel];
    const bool is_right = !is_left && [self isRightController:_panel];
    if( !is_left && !is_right )
        return nil;
    const NCPanelOverlaySide side = is_left ? NCPanelOverlaySideRight : NCPanelOverlaySideLeft;

    if( !m_FileCollectorStorage )
        self.fileCollectorStorage = NCAppDelegate.me.fileCollectorStorage;

    FileCollectorOverlay *collector = nc::objc_cast<FileCollectorOverlay>(
        [m_OverlayHost cachedOverlayForIdentifier:NCPanelOverlayIdentifierFileCollector]);
    if( collector == nil ) {
        collector = [[FileCollectorOverlay alloc] initWithFrame:NSMakeRect(0, 0, 100, 100)
                                                        storage:m_FileCollectorStorage
                                                     nativeHost:nc::bootstrap::NativeVFSHostInstance()
                                                  themesManager:NCAppDelegate.me.themesManager
                                                         config:GlobalConfig()];
        [m_OverlayHost setCachedOverlay:collector forIdentifier:NCPanelOverlayIdentifierFileCollector];
    }
    collector.previewAdaptor = m_QLPanelAdaptor;

    if( ![m_OverlayHost showOverlay:collector onSide:side owner:_panel transient:false] )
        return nil;
    return collector;
}

- (void)toggleFileCollectorInOppositePanel
{
    if( self.fileCollectorInOppositePanel != nil ) {
        PanelController *const owner = m_OverlayHost.ownerPanel;
        [m_OverlayHost dismissOverlayIfIdentifier:NCPanelOverlayIdentifierFileCollector];
        [m_ToolbarDelegate updateFileCollectorState];
        if( owner != nil )
            [self ActivatePanelByController:owner];
        return;
    }

    if( [m_OverlayHost suspendedOverlayWithIdentifier:NCPanelOverlayIdentifierFileCollector] != nil ) {
        [m_OverlayHost dismissActiveOverlay];
        [m_ToolbarDelegate updateFileCollectorState];
        if( FileCollectorOverlay *const restored = self.fileCollectorInOppositePanel )
            [restored focusOverlay];
        return;
    }

    PanelController *const panel = self.targetPanelController;
    if( panel == nil ) {
        NSBeep();
        return;
    }

    FileCollectorOverlay *const collector = [self openOrReuseFileCollectorForPanel:panel];
    [m_ToolbarDelegate updateFileCollectorState];
    if( collector != nil )
        [collector focusOverlay];
}

- (void)addItemsToFileCollector:(const std::vector<VFSListingItem> &)_items fromPanel:(PanelController *)_panel
{
    if( _items.empty() )
        return;
    PanelController *const owner = _panel ?: self.targetPanelController;
    if( owner == nil )
        return;

    FileCollectorOverlay *collector = self.fileCollectorInOppositePanel;
    if( collector == nil )
        collector = [self openOrReuseFileCollectorForPanel:owner];
    if( collector != nil ) {
        [collector addListingItems:_items];
        [m_ToolbarDelegate updateFileCollectorState];
    }
}

// Tells the user how to move between the terminal and the panel, built from the currently assigned shortcuts.
- (NSString *)hintForTerminalInOppositePanel
{
    const auto &shortcuts_manager = NCAppDelegate.me.actionsShortcutsManager;
    const auto shortcut = [&](std::string_view _action) -> NSString * {
        if( const auto shortcuts = shortcuts_manager.ShortcutsFromAction(_action) )
            for( const auto &sc : *shortcuts )
                if( static_cast<bool>(sc) )
                    return sc.PrettyString();
        return nil;
    };

    NSString *const switch_focus =
        NSLocalizedString(@"Switch between terminal and panel", "Hint below the terminal in the opposite panel");
    NSString *const hide = NSLocalizedString(@"Hide terminal", "Hint below the terminal in the opposite panel");
    NSString *const sync = NSLocalizedString(@"Sync folder", "Hint below the terminal in the opposite panel");
    NSString *const end_session =
        NSLocalizedString(@"exit - end session", "Hint below the terminal in the opposite panel");

    NSMutableArray<NSString *> *const parts = [NSMutableArray array];
    if( NSString *const sc = shortcut("menu.window.show_next_tab") )
        [parts addObject:[NSString stringWithFormat:@"%@ %@", sc, switch_focus]];
    if( NSString *const sc = shortcut("menu.view.sync_terminal_with_panel") )
        [parts addObject:[NSString stringWithFormat:@"%@ %@", sc, sync]];
    if( NSString *const sc = shortcut("menu.view.show_terminal_in_opposite_panel") )
        [parts addObject:[NSString stringWithFormat:@"%@ %@", sc, hide]];
    [parts addObject:end_session];
    return [parts componentsJoinedByString:@"   ·   "];
}

- (bool)syncTerminalInOppositePanelWithPanel
{
    FilePanelOverlappedTerminal *const terminal = self.terminalInOppositePanel;
    PanelController *const panel = self.panelOwningTerminalInOppositePanel;
    if( terminal == nil || panel == nil || terminal.state != nc::term::ShellTask::TaskState::Shell )
        return false;
    if( !panel.isUniform || !panel.vfs->IsNativeFS() )
        return false;
    [terminal forceChangeWorkingDirectory:panel.currentDirectoryPath];
    return true;
}

- (bool)hasFocusableOppositeOverlay
{
    return m_OverlayHost.hasFocusableOverlay;
}

- (void)switchFocusBetweenOppositeOverlayAndPanel
{
    const id<NCPanelOverlay> overlay = m_OverlayHost.activeOverlay;
    if( overlay == nil || !overlay.overlayAcceptsFocus )
        return;
    if( self.isPanelActive ) {
        if( [overlay respondsToSelector:@selector(focusOverlay)] )
            [overlay focusOverlay];
    }
    else if( PanelController *const panel = m_OverlayHost.ownerPanel ) {
        [self ActivatePanelByController:panel];
    }
}

// Hides the terminal, its session keeps running in the background until it's shown again.
- (void)closeTerminalInOppositePanel
{
    PanelController *const owner = self.panelOwningTerminalInOppositePanel;
    [m_OverlayHost dismissOverlayIfIdentifier:NCPanelOverlayIdentifierTerminal];
    if( owner )
        [self ActivatePanelByController:owner];
}

// Makes the terminal follow its panel to another directory, unless something is running or typed in the terminal.
- (void)synchronizeTerminalInOppositePanelWithPanel:(PanelController *)_pc
{
    if( m_SkipTerminalFolderSync )
        return;
    FilePanelOverlappedTerminal *const terminal = self.terminalInOppositePanel;
    if( terminal == nil || _pc != self.panelOwningTerminalInOppositePanel )
        return;
    if( !GlobalConfig().GetBool(g_ConfigOppositePanelTerminalFollowsFolder) )
        return;
    if( _pc.isUniform && _pc.vfs->IsNativeFS() && (terminal.isShellVirgin || terminal.isChDirInProgress) )
        [terminal changeWorkingDirectory:_pc.currentDirectoryPath];
}

- (void)closeAttachedUI:(PanelController *)_panel
{
    [_panel cancelPreviewSizeCalculation];
    [m_OverlayHost dismissTransientOverlayForOwner:_panel];
    [m_QLPanelAdaptor closeIfOwnedBy:self];
    if( FileCollectorOverlay *const collector = self.fileCollectorInOppositePanel )
        [m_QLPanelAdaptor closeIfOwnedBy:collector];
}

- (void)onShowTabsSettingChanged
{
    bool show = GlobalConfig().GetBool(g_ConfigGeneralShowTabs);
    if( show != m_ShowTabs )
        dispatch_to_main_queue_after(1ms, [=] {
            m_ShowTabs = show;
            [self updateTabBarsVisibility];
        });
}

- (void)onThemeChanged
{
    m_SeparatorLine.borderColor = nc::CurrentTheme()->FilePanelsGeneralTopSeparatorColor();
    self.window.backgroundColor = nc::CurrentTheme()->FilePanelsGeneralOverlayColor();
    if( m_QLPanelAdaptor.owner == self )
        [m_QLPanelAdaptor applyTheme];
    [self setNeedsDisplay:true];
}

- (void)feedTerminalWithCurrentFilename
{
    FilePanelOverlappedTerminal *const terminal = self.terminalInOppositePanel;
    if( terminal == nil || terminal.state != nc::term::ShellTask::TaskState::Shell )
        return;

    PanelController *const pc = self.panelOwningTerminalInOppositePanel ?: self.targetPanelController;
    if( pc && pc.isUniform && pc.vfs->IsNativeFS() )
        if( auto entry = pc.view.item ) {
            if( IsEligbleToTryToExecuteInConsole(entry) && terminal.isShellVirgin )
                [terminal feedShellWithInput:"./"s + std::string{entry.Filename()}];
            else
                [terminal feedShellWithInput:std::string{entry.Filename()}];
        }
}

- (void)feedTerminalWithFilenamesMenu
{
    FilePanelOverlappedTerminal *const terminal = self.terminalInOppositePanel;
    if( terminal == nil || terminal.state != nc::term::ShellTask::TaskState::Shell )
        return;

    PanelController *const cpc = self.panelOwningTerminalInOppositePanel ?: self.targetPanelController;
    if( cpc ) {
        auto opc = cpc == self.leftPanelController ? self.rightPanelController : self.leftPanelController;

        std::vector<std::string> strings;
        auto add = [&](const std::string &_s) {
            if( !_s.empty() )
                strings.emplace_back(_s);
        };

        if( cpc.isUniform && cpc.vfs->IsNativeFS() ) {
            add(cpc.currentFocusedEntryFilename);
            add(cpc.currentFocusedEntryPath);
        }
        if( opc && opc.isUniform && opc.vfs->IsNativeFS() ) {
            add(opc.currentFocusedEntryFilename);
            add(opc.currentFocusedEntryPath);
        }

        if( !strings.empty() )
            [terminal runPasteMenu:strings];
    }
}

- (bool)bothPanelsAreVisible
{
    return !m_SplitView.anyOverlayed;
}

- (void)requestTerminalExecution:(const std::string &)_filename at:(const std::string &)_cwd
{
    if( nc::base::AmISandboxed() || _filename.empty() || _filename.contains('/') ||
        !nc::term::Task::IsSafeForShellFeed(_filename) ||
        (!_cwd.empty() && !nc::term::Task::IsSafeForShellFeed(_cwd)) ) {
        NSBeep();
        return;
    }

    FilePanelOverlappedTerminal *const existing = self.cachedOrActiveTerminal;
    const bool existing_alive = existing != nil && existing.state != nc::term::ShellTask::TaskState::Dead;
    if( existing_alive && !existing.isReadyForCommandExecution ) {
        NSBeep();
        return;
    }

    PanelController *const panel = self.targetPanelController;
    if( panel == nil ) {
        NSBeep();
        return;
    }

    bool newly_launched = false;
    FilePanelOverlappedTerminal *const terminal = [self openOrReuseTerminalInOppositePanelForPanel:panel
                                                                                  initialDirectory:_cwd
                                                                                        syncFolder:false
                                                                                     newlyLaunched:&newly_launched];
    if( terminal == nil )
        return;

    if( !newly_launched && !terminal.isReadyForCommandExecution ) {
        NSBeep();
        return;
    }

    [terminal execute:_filename.c_str() at:_cwd.empty() ? nullptr : _cwd.c_str() parameters:nullptr];
    [terminal focusTerminal];
}

- (void)requestTerminalExecutionWithFullPath:(const std::filesystem::path &)_binary_path
                                andArguments:(std::span<const std::string>)_params
{
    if( nc::base::AmISandboxed() || _binary_path.empty() ||
        !nc::term::Task::IsSafeForShellFeed(_binary_path.native()) ||
        std::ranges::any_of(_params,
                            [](const std::string &_arg) { return !nc::term::Task::IsSafeForShellFeed(_arg); }) ) {
        NSBeep();
        return;
    }

    FilePanelOverlappedTerminal *const existing = self.cachedOrActiveTerminal;
    const bool existing_alive = existing != nil && existing.state != nc::term::ShellTask::TaskState::Dead;
    if( existing_alive && !existing.isReadyForCommandExecution ) {
        NSBeep();
        return;
    }

    PanelController *const panel = self.targetPanelController;
    if( panel == nil ) {
        NSBeep();
        return;
    }

    std::filesystem::path target_wd;
    if( panel.isUniform && panel.vfs->IsNativeFS() )
        target_wd = panel.currentDirectoryPath;

    if( !target_wd.empty() && !nc::term::Task::IsSafeForShellFeed(target_wd.native()) ) {
        NSBeep();
        return;
    }

    bool newly_launched = false;
    FilePanelOverlappedTerminal *const terminal = [self openOrReuseTerminalInOppositePanelForPanel:panel
                                                                                  initialDirectory:target_wd.native()
                                                                                        syncFolder:false
                                                                                     newlyLaunched:&newly_launched];
    if( terminal == nil )
        return;

    if( !newly_launched && !terminal.isReadyForCommandExecution ) {
        NSBeep();
        return;
    }

    [terminal executeWithFullPath:_binary_path andArguments:_params at:target_wd];
    [terminal focusTerminal];
}

- (void)addNewControllerOnLeftPane:(PanelController *)_pc
{
    m_LeftPanelControllers.emplace_back(_pc);
    [m_SplitView.leftTabbedHolder addPanel:_pc.view];
}

- (void)addNewControllerOnRightPane:(PanelController *)_pc
{
    m_RightPanelControllers.emplace_back(_pc);
    [m_SplitView.rightTabbedHolder addPanel:_pc.view];
}

- (void)revealPanel:(PanelController *)panel
{
    if( [self isRightController:panel] )
        [m_OverlayHost dismissOverlayOnSide:NCPanelOverlaySideRight];
    else if( [self isLeftController:panel] )
        [m_OverlayHost dismissOverlayOnSide:NCPanelOverlaySideLeft];
}

- (void)panelWillBeClosed:(PanelController *)_pc
{
    if( m_ClosedPanelsHistory ) {
        if( auto *listing_promise = _pc.history.MostRecent() )
            m_ClosedPanelsHistory->AddListing(*listing_promise);
    }
}

- (bool)goToForcesPanelActivation
{
    return GoToForcesPanelActivation();
}

- (nc::ops::Pool &)operationsPool
{
    return *m_OperationsPool;
}

- (NCMainWindowController *)mainWindowController
{
    return static_cast<NCMainWindowController *>(self.window.delegate);
}

- (void)swapPanels
{
    if( m_SplitView.anyOverlayed )
        return;

    swap(m_LeftPanelControllers, m_RightPanelControllers);
    [m_SplitView swapViews];
    [self markRestorableStateAsInvalid];
}

- (void)attachPanel:(PanelController *)_pc
{
    _pc.state = self;
    [_pc.view addKeystrokeSink:self];
}

- (int)bidForHandlingKeyDown:(NSEvent *)_event forPanelView:(PanelView *) [[maybe_unused]] _panel_view
{
    constexpr NSEventModifierFlags kEscDisallowedMods =
        NSEventModifierFlagCommand | NSEventModifierFlagControl | NSEventModifierFlagOption | NSEventModifierFlagShift;
    if( _event.keyCode == 53 && (_event.modifierFlags & kEscDisallowedMods) == 0 ) {
        if( FileCollectorOverlay *const collector = self.fileCollectorInOppositePanel;
            collector != nil && m_QLPanelAdaptor.isVisible && m_QLPanelAdaptor.owner == collector ) {
            return nc::panel::view::BiddingPriority::Default;
        }
    }

    const auto character = _event.charactersIgnoringModifiers;
    if( character.length == 0 )
        return nc::panel::view::BiddingPriority::Skip;
    const auto unicode = [character characterAtIndex:0];

    if( unicode == NSTabCharacter ) {
        return nc::panel::view::BiddingPriority::High;
    }

    return nc::panel::view::BiddingPriority::Skip;
}

- (void)handleKeyDown:(NSEvent *)_event forPanelView:(PanelView *) [[maybe_unused]] _panel_view
{
    constexpr NSEventModifierFlags kEscDisallowedMods =
        NSEventModifierFlagCommand | NSEventModifierFlagControl | NSEventModifierFlagOption | NSEventModifierFlagShift;
    if( _event.keyCode == 53 && (_event.modifierFlags & kEscDisallowedMods) == 0 ) {
        if( FileCollectorOverlay *const collector = self.fileCollectorInOppositePanel;
            collector != nil && m_QLPanelAdaptor.isVisible && m_QLPanelAdaptor.owner == collector ) {
            [m_QLPanelAdaptor closeIfOwnedBy:collector];
            return;
        }
    }

    const auto character = _event.charactersIgnoringModifiers;
    if( character.length == 0 )
        return;
    const auto unicode = [character characterAtIndex:0];

    if( unicode == NSTabCharacter ) {
        [self changeFocusedSide];
        return;
    }
}

- (BOOL)performKeyEquivalent:(NSEvent *)theEvent
{
    if( self.activePanelController.view.isFieldEditorActive )
        return [super performKeyEquivalent:theEvent];

    if( m_AttachedResponder && [m_AttachedResponder performKeyEquivalent:theEvent] )
        return true;

    return [super performKeyEquivalent:theEvent];
}

@end

static NSString *TrimmedTitleForWindow(NSString *_title, NSWindow *_window)
{
    static const auto attributes = @{NSFontAttributeName: [NSFont titleBarFontOfSize:0]};

    const auto left = NSMaxX([_window standardWindowButton:NSWindowZoomButton].frame);
    const auto right = _window.frame.size.width;
    const auto padding = 8.;
    const auto width = right - left - (2 * padding);
    return StringByTruncatingToWidth(_title, static_cast<float>(width), kTruncateAtStart, attributes);
}

static NSString *TitleForData(const data::Model *_data)
{
    if( !_data )
        return @"";

    const auto path = [NSString stringWithUTF8StdString:_data->VerboseDirectoryFullPath()];
    if( !path )
        return @"...";

    return path;
}
