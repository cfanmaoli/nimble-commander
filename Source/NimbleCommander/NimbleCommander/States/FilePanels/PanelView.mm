// Copyright (C) 2013-2025 Michael Kazakov. Subject to GNU General Public License version 3.
#include "PanelView.h"
#include <Utility/ActionsShortcutsManager.h>
#include <Utility/NSEventModifierFlagsHolder.h>
#include <Utility/MIMResponder.h>
#include <Utility/ObjCpp.h>
#include <Utility/StringExtras.h>
#include <Base/UnorderedUtil.h>
#include "PanelViewLayoutSupport.h"
#include <Panel/PanelData.h>
#include <Panel/Log.h>
#include "PanelController.h"
#include "Brief/PanelBriefView.h"
#include "List/PanelListView.h"
#include "Gallery/PanelGalleryView.h"
#include "PanelViewHeader.h"
#include "PanelViewFooter.h"
#include "PanelViewDelegate.h"
#include "DragReceiver.h"
#include "DragSender.h"
#include "ContextMenu.h"
#include <Panel/PanelViewFieldEditor.h>
#include <Panel/PanelViewKeystrokeSink.h>
#include "PanelViewDummyPresentation.h"
#include "PanelControllerActionsDispatcher.h"
#include <CoreGraphics/CoreGraphics.h>
#include <algorithm>
#include <cmath>

using namespace nc::panel;
using nc::vfsicon::IconRepository;

namespace nc::panel {

enum class CursorSelectionType : int8_t {
    No = 0,
    Selection = 1,
    Unselection = 2
};

struct StateStorage {
    std::string focused_item;
};

} // namespace nc::panel

static bool IsShiftModifierPressed() noexcept
{
    return (CGEventSourceFlagsState(kCGEventSourceStateCombinedSessionState) & kCGEventFlagMaskShift) != 0;
}

static NSString *CurrentDirectoryDisplayName(PanelController *_controller)
{
    if( _controller == nil || !_controller.isUniform )
        return nil;
    const std::string dir_str = _controller.currentDirectoryPath;
    std::string_view dir = dir_str;
    while( dir.size() > 1 && dir.back() == '/' )
        dir.remove_suffix(1);
    if( dir.empty() || dir == "/" )
        return @"/";
    const size_t slash = dir.rfind('/');
    const std::string_view base = (slash != std::string_view::npos) ? dir.substr(slash + 1) : dir;
    if( base.empty() )
        return @"/";
    return [NSString stringWithUTF8StdString:std::string{base}] ?: @"/";
}

@interface NCPanelDragShieldOverlayView : NSView
- (void)configureForDirectoryName:(NSString *)_name canDropToCurrentFolder:(bool)_can_drop;
@end

@implementation NCPanelDragShieldOverlayView {
    NSView *m_PillView;
    NSImageView *m_IconView;
    NSTextField *m_Label;
    bool m_LastCanDrop;
    bool m_Configured;
}

- (instancetype)initWithFrame:(NSRect)_frame
{
    self = [super initWithFrame:_frame];
    if( self ) {
        self.translatesAutoresizingMaskIntoConstraints = NO;
        self.wantsLayer = YES;
        self.hidden = YES;
        m_LastCanDrop = false;
        m_Configured = false;

        m_PillView = [[NSView alloc] initWithFrame:NSZeroRect];
        m_PillView.translatesAutoresizingMaskIntoConstraints = NO;
        m_PillView.wantsLayer = YES;
        m_PillView.layer.cornerRadius = 12.0;
        m_PillView.layer.masksToBounds = YES;
        [self addSubview:m_PillView];

        m_IconView = [[NSImageView alloc] initWithFrame:NSZeroRect];
        m_IconView.translatesAutoresizingMaskIntoConstraints = NO;
        m_IconView.contentTintColor = NSColor.whiteColor;
        [m_IconView setContentHuggingPriority:NSLayoutPriorityRequired
                               forOrientation:NSLayoutConstraintOrientationHorizontal];
        [m_IconView setContentCompressionResistancePriority:NSLayoutPriorityRequired
                                             forOrientation:NSLayoutConstraintOrientationHorizontal];

        m_Label = [NSTextField labelWithString:@""];
        m_Label.translatesAutoresizingMaskIntoConstraints = NO;
        m_Label.font = [NSFont systemFontOfSize:12.0 weight:NSFontWeightSemibold];
        m_Label.textColor = NSColor.whiteColor;
        m_Label.lineBreakMode = NSLineBreakByTruncatingMiddle;
        m_Label.maximumNumberOfLines = 1;
        [m_Label setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow
                                          forOrientation:NSLayoutConstraintOrientationHorizontal];

        NSStackView *const stack = [NSStackView stackViewWithViews:@[m_IconView, m_Label]];
        stack.translatesAutoresizingMaskIntoConstraints = NO;
        stack.orientation = NSUserInterfaceLayoutOrientationHorizontal;
        stack.alignment = NSLayoutAttributeCenterY;
        stack.spacing = 6.0;
        [m_PillView addSubview:stack];

        [NSLayoutConstraint activateConstraints:@[
            [stack.leadingAnchor constraintEqualToAnchor:m_PillView.leadingAnchor constant:12.0],
            [stack.trailingAnchor constraintEqualToAnchor:m_PillView.trailingAnchor constant:-12.0],
            [stack.topAnchor constraintEqualToAnchor:m_PillView.topAnchor constant:5.0],
            [stack.bottomAnchor constraintEqualToAnchor:m_PillView.bottomAnchor constant:-5.0],

            [m_PillView.centerXAnchor constraintEqualToAnchor:self.centerXAnchor],
            [m_PillView.topAnchor constraintEqualToAnchor:self.topAnchor constant:12.0],
            [m_PillView.leadingAnchor constraintGreaterThanOrEqualToAnchor:self.leadingAnchor constant:16.0],
            [m_PillView.trailingAnchor constraintLessThanOrEqualToAnchor:self.trailingAnchor constant:-16.0],
        ]];
    }
    return self;
}

- (BOOL)wantsUpdateLayer
{
    return YES;
}

- (void)updateLayer
{
    self.layer.backgroundColor = [NSColor.systemRedColor colorWithAlphaComponent:0.13].CGColor;
    self.layer.borderWidth = 2.0;
    self.layer.borderColor = [NSColor.systemRedColor colorWithAlphaComponent:0.65].CGColor;
    m_PillView.layer.backgroundColor = [NSColor.systemRedColor colorWithAlphaComponent:0.86].CGColor;
}

- (NSView *)hitTest:(NSPoint) [[maybe_unused]] _point
{
    return nil;
}

- (void)configureForDirectoryName:(NSString *)_name canDropToCurrentFolder:(bool)_can_drop
{
    if( !m_Configured || m_LastCanDrop != _can_drop ) {
        NSString *const symbol_name = _can_drop ? @"folder.fill" : @"lock.fill";
        if( NSImage *const sym = [NSImage imageWithSystemSymbolName:symbol_name accessibilityDescription:nil] ) {
            NSImageSymbolConfiguration *const cfg =
                [NSImageSymbolConfiguration configurationWithPointSize:12.0 weight:NSFontWeightSemibold];
            m_IconView.image = [sym imageWithSymbolConfiguration:cfg] ?: sym;
        }
        m_LastCanDrop = _can_drop;
        m_Configured = true;
    }

    if( _can_drop ) {
        NSString *const display = _name.length > 0 ? _name : @"/";
        m_Label.stringValue =
            [NSString stringWithFormat:NSLocalizedString(
                                           @"Drop into current folder: %@",
                                           "Banner shown on destination panel during Shift subfolder-shield drag mode"),
                                       display];
    }
    else if( _name.length > 0 ) {
        m_Label.stringValue = [NSString
            stringWithFormat:NSLocalizedString(@"Subfolders locked: %@",
                                               "Banner shown on hovered panel during Shift subfolder-shield drag mode "
                                               "when dropping into the current folder is not applicable"),
                             _name];
    }
    else {
        m_Label.stringValue = NSLocalizedString(
            @"Subfolders locked", "Banner shown on a non-uniform panel during Shift subfolder-shield drag mode");
    }
}

@end

// Tracks whichever PanelView currently owns the drag-shield overlay on the main thread so that
// moving the cursor directly from one panel into another clears the previous panel immediately.
static __weak PanelView *&ActiveShieldPanelView() noexcept
{
    [[clang::no_destroy]] static __weak PanelView *view = nil;
    return view;
}

@interface PanelView ()

@property(nonatomic, readonly) PanelController *controller;

@end

@implementation PanelView {
    data::Model *m_Data;
    std::vector<__weak id<NCPanelViewKeystrokeSink>> m_KeystrokeSinks;

    ankerl::unordered_dense::map<uint64_t, StateStorage> m_States;
    NSString *m_HeaderTitle;
    NCPanelViewFieldEditor *m_RenamingEditor;

    __weak id<PanelViewDelegate> m_Delegate;
    nc::panel::PresentationFactory m_PresentationFactory;
    NSView<NCPanelViewPresentationProtocol> *m_ItemsView;
    NCPanelViewHeader *m_HeaderView;
    NCPanelViewFooter *m_FooterView;

    std::unique_ptr<IconRepository> m_IconRepository;
    std::shared_ptr<nc::vfs::NativeHost> m_NativeHost;
    const nc::utility::ActionsShortcutsManager *m_ActionsShortcutsManager;

    int m_CursorPos;
    uint64_t m_DataUpdateGeneration;
    nc::utility::NSEventModifierFlagsHolder m_KeyboardModifierFlags;
    CursorSelectionType m_KeyboardCursorSelectionType;

    NCPanelDragShieldOverlayView *m_DragShieldOverlay;
    id<NSDraggingInfo> m_ActiveDragInfo;
    __weak NSView *m_ActiveDragItemView;
    __weak NSView *m_ActiveDragContainerView;
    NSTimer *m_DragModifierTimer;
    id m_DragFlagsMonitor;
    uint64_t m_DragActivitySeq;
    bool m_DragShieldOverlayVisible;
    bool m_LastObservedShiftDown;
}

@synthesize headerView = m_HeaderView;
@synthesize actionsDispatcher;

- (id)initWithFrame:(NSRect)frame
             iconRepository:(std::unique_ptr<nc::vfsicon::IconRepository>)_icon_repository
    actionsShortcutsManager:(const nc::utility::ActionsShortcutsManager &)_actions_shortcuts_manager
                  nativeVFS:(nc::vfs::NativeHost &)_native_vfs
                     header:(NCPanelViewHeader *)_header
                     footer:(NCPanelViewFooter *)_footer
        presentationFactory:(const PresentationFactory &)_factory
{
    self = [super initWithFrame:frame];
    if( self ) {
        m_Data = nullptr;
        m_CursorPos = -1;
        m_DataUpdateGeneration = 0;
        m_DragActivitySeq = 0;
        m_DragShieldOverlayVisible = false;
        m_LastObservedShiftDown = false;
        m_HeaderTitle = @"";
        m_IconRepository = std::move(_icon_repository);
        m_NativeHost = _native_vfs.SharedPtr();
        m_ActionsShortcutsManager = &_actions_shortcuts_manager;
        m_PresentationFactory = _factory;

        m_ItemsView = [[NCPanelViewDummyPresentation alloc] initWithFrame:NSMakeRect(0, 0, 100, 100)];
        [self addSubview:m_ItemsView];

        m_HeaderView = _header;
        m_HeaderView.translatesAutoresizingMaskIntoConstraints = false;
        m_HeaderView.defaultResponder = self;
        __weak PanelView *weak_self = self;
        m_HeaderView.sortModeChangeCallback = [weak_self](data::SortMode _sm) {
            if( PanelView *const strong_self = weak_self )
                [strong_self.controller changeSortingModeTo:_sm];
        };
        [self wirePathBar];
        [self addSubview:m_HeaderView];

        m_FooterView = _footer;
        m_FooterView.translatesAutoresizingMaskIntoConstraints = false;
        [self addSubview:m_FooterView];

        [self setupLayout];
    }

    return self;
}

- (id)initWithFrame:(NSRect) [[maybe_unused]] _frame
{
    assert("don't call [PanelView initWithFrame:(NSRect)frame]" == nullptr);
    return nil;
}

- (void)setupLayout
{
    const auto views = NSDictionaryOfVariableBindings(m_ItemsView, m_HeaderView, m_FooterView);
    const auto constraints = {@"V:|-(==0)-[m_HeaderView(==20)]-(==0)-[m_ItemsView]-(==0)-[m_FooterView(==20)]-(==0)-|",
                              @"|-(0)-[m_HeaderView]-(0)-|",
                              @"|-(0)-[m_ItemsView]-(0)-|",
                              @"|-(0)-[m_FooterView]-(0)-|"};
    for( auto constraint : constraints )
        [self addConstraints:[NSLayoutConstraint constraintsWithVisualFormat:constraint
                                                                     options:0
                                                                     metrics:nil
                                                                       views:views]];
}

- (NSView<NCPanelViewPresentationProtocol> *)spawnItemViewWithLayout:(const PanelViewLayout &)_layout
{
    if( const PanelListViewColumnsLayout *list_layout = _layout.list() ) {
        NCPanelListView *const view = [self spawnListView];
        view.columnsLayout = *list_layout;
        return view;
    }
    if( const PanelBriefViewColumnsLayout *brief_layout = _layout.brief() ) {
        NCPanelBriefView *const view = [self spawnBriefView];
        view.columnsLayout = *brief_layout;
        return view;
    }
    if( const PanelGalleryViewLayout *gallery_layout = _layout.gallery() ) {
        NCPanelGalleryView *const view = [self spawnGalleryView];
        view.galleryLayout = *gallery_layout;
        return view;
    }
    return nil;
}

- (void)dealloc
{
    [self endDragTracking];
    m_Data = nullptr;
}

- (void)setDelegate:(id<PanelViewDelegate>)delegate
{
    m_Delegate = delegate;
    if( auto r = nc::objc_cast<NSResponder>(delegate) ) {
        NSResponder *current = self.nextResponder;
        super.nextResponder = r;
        r.nextResponder = current;
    }
}

- (id<PanelViewDelegate>)delegate
{
    return m_Delegate;
}

- (void)setNextResponder:(NSResponder *)newNextResponder
{
    if( auto r = nc::objc_cast<AttachedResponder>(self.delegate) ) {
        [r setNextResponder:newNextResponder];
        return;
    }
    [super setNextResponder:newNextResponder];
}

- (NCPanelListView *)spawnListView
{
    NCPanelListView *const view = m_PresentationFactory.create_list_view(self.bounds, *m_IconRepository);
    view.translatesAutoresizingMaskIntoConstraints = false;
    __weak PanelView *weak_self = self;
    view.sortModeChangeCallback = [=](data::SortMode _sm) {
        if( PanelView *const strong_self = weak_self )
            [strong_self.controller changeSortingModeTo:_sm];
    };
    return view;
}

- (NCPanelBriefView *)spawnBriefView
{
    NCPanelBriefView *const view = m_PresentationFactory.create_brief_view(self.bounds, *m_IconRepository);
    view.translatesAutoresizingMaskIntoConstraints = false;
    return view;
}

- (NCPanelGalleryView *)spawnGalleryView
{
    NCPanelGalleryView *const view = m_PresentationFactory.create_gallery_view(self.bounds, *m_IconRepository);
    view.translatesAutoresizingMaskIntoConstraints = false;
    return view;
}

- (BOOL)isOpaque
{
    return true;
}

- (BOOL)acceptsFirstResponder
{
    return true;
}

- (BOOL)becomeFirstResponder
{
    [self.controller panelViewDidBecomeFirstResponder];
    [self refreshActiveStatus];
    return true;
}

- (BOOL)resignFirstResponder
{
    __weak PanelView *weak_self = self;
    dispatch_to_main_queue([=] {
        if( PanelView *const strong_self = weak_self )
            [strong_self refreshActiveStatus];
    });
    return YES;
}

- (void)refreshActiveStatus
{
    [self willChangeValueForKey:@"active"];
    [self didChangeValueForKey:@"active"];
    const auto active = self.active;
    m_FooterView.active = active;
    m_HeaderView.active = active;
}

- (void)viewWillMoveToWindow:(NSWindow *)_wnd
{
    if( _wnd == nil )
        [self endDragTracking];
    static const auto notify = NSNotificationCenter.defaultCenter;
    if( self.window ) {
        [notify removeObserver:self name:NSWindowDidBecomeKeyNotification object:nil];
        [notify removeObserver:self name:NSWindowDidResignKeyNotification object:nil];
        [notify removeObserver:self name:NSWindowDidBecomeMainNotification object:nil];
        [notify removeObserver:self name:NSWindowDidResignMainNotification object:nil];
    }
    if( _wnd ) {
        [notify addObserver:self
                   selector:@selector(windowStatusDidChange)
                       name:NSWindowDidBecomeKeyNotification
                     object:_wnd];
        [notify addObserver:self
                   selector:@selector(windowStatusDidChange)
                       name:NSWindowDidResignKeyNotification
                     object:_wnd];
        [notify addObserver:self
                   selector:@selector(windowStatusDidChange)
                       name:NSWindowDidBecomeMainNotification
                     object:_wnd];
        [notify addObserver:self
                   selector:@selector(windowStatusDidChange)
                       name:NSWindowDidResignMainNotification
                     object:_wnd];
    }
}

- (bool)active
{
    if( auto w = self.window )
        if( w.isKeyWindow || w.isMainWindow )
            if( id fr = w.firstResponder )
                return fr == self || [nc::objc_cast<NSView>(fr) isDescendantOf:self];
    return false;
}

- (data::Model *)data
{
    return m_Data;
}

- (uint64_t)dataUpdateGeneration
{
    return m_DataUpdateGeneration;
}

- (void)setData:(data::Model *)data
{
    ++m_DataUpdateGeneration;
    m_Data = data;

    if( data ) {
        [m_ItemsView setData:data];
        m_HeaderView.sortMode = data->SortMode();
    }

    if( !data ) {
        // we're in destruction phase
        [self endDragTracking];
        [m_ItemsView removeFromSuperview];
        m_ItemsView = nil;

        [m_HeaderView removeFromSuperview];
        m_HeaderView = nil;

        [m_FooterView removeFromSuperview];
        m_FooterView = nil;
    }
}

- (void)HandlePrevFile
{
    dispatch_assert_main_queue();

    int origpos = m_CursorPos;

    if( m_CursorPos < 0 )
        return;

    [self performKeyboardSelection:origpos last_included:origpos];

    if( m_CursorPos == 0 )
        return;

    m_CursorPos--;

    [self OnCursorPositionChanged];
}

- (void)HandleNextFile
{
    dispatch_assert_main_queue();

    int origpos = m_CursorPos;
    [self performKeyboardSelection:origpos last_included:origpos];
    if( m_CursorPos + 1 >= static_cast<long>(m_Data->SortedDirectoryEntries().size()) )
        return;

    m_CursorPos++;

    [self OnCursorPositionChanged];
}

- (void)HandlePrevPage
{
    dispatch_assert_main_queue();

    const auto orig_pos = m_CursorPos;

    const auto total_items = static_cast<int>(m_Data->SortedDirectoryEntries().size());
    if( !total_items )
        return;

    const auto items_per_screen = m_ItemsView.maxNumberOfVisibleItems;
    const auto new_pos = std::max(orig_pos - items_per_screen, 0);

    if( new_pos == orig_pos )
        return;

    m_CursorPos = new_pos;

    [self performKeyboardSelection:orig_pos last_included:m_CursorPos];
    [self OnCursorPositionChanged];
}

- (void)HandleNextPage
{
    dispatch_assert_main_queue();

    const auto total_items = static_cast<int>(m_Data->SortedDirectoryEntries().size());
    if( !total_items )
        return;
    const auto orig_pos = m_CursorPos;
    const auto items_per_screen = m_ItemsView.maxNumberOfVisibleItems;
    const auto new_pos = std::min(orig_pos + items_per_screen, total_items - 1);

    if( new_pos == orig_pos )
        return;

    m_CursorPos = new_pos;

    [self performKeyboardSelection:orig_pos last_included:m_CursorPos];
    [self OnCursorPositionChanged];
}

- (void)HandlePrevColumn
{
    dispatch_assert_main_queue();

    const auto orig_pos = m_CursorPos;

    if( m_Data->SortedDirectoryEntries().empty() )
        return;
    const auto items_per_column = m_ItemsView.itemsInColumn;
    const auto new_pos = std::max(orig_pos - items_per_column, 0);

    if( new_pos == orig_pos )
        return;

    m_CursorPos = new_pos;

    [self performKeyboardSelection:orig_pos last_included:m_CursorPos];
    [self OnCursorPositionChanged];
}

- (void)HandleNextColumn
{
    dispatch_assert_main_queue();

    const auto orig_pos = m_CursorPos;

    if( m_Data->SortedDirectoryEntries().empty() )
        return;
    const auto total_items = static_cast<int>(m_Data->SortedDirectoryEntries().size());
    const auto items_per_column = m_ItemsView.itemsInColumn;
    const auto new_pos = std::min(orig_pos + items_per_column, total_items - 1);

    if( new_pos == orig_pos )
        return;

    m_CursorPos = new_pos;

    [self performKeyboardSelection:orig_pos last_included:m_CursorPos];
    [self OnCursorPositionChanged];
}

- (void)HandleFirstFile
{
    dispatch_assert_main_queue();

    const auto origpos = m_CursorPos;

    if( m_Data->SortedDirectoryEntries().empty() || m_CursorPos == 0 )
        return;

    m_CursorPos = 0;

    [self performKeyboardSelection:origpos last_included:m_CursorPos];
    [self OnCursorPositionChanged];
}

- (void)HandleLastFile
{
    dispatch_assert_main_queue();

    const auto origpos = m_CursorPos;

    if( m_Data->SortedDirectoryEntries().empty() ||
        m_CursorPos == static_cast<int>(m_Data->SortedDirectoryEntries().size()) - 1 )
        return;

    m_CursorPos = static_cast<int>(m_Data->SortedDirectoryEntries().size()) - 1;

    [self performKeyboardSelection:origpos last_included:m_CursorPos];
    [self OnCursorPositionChanged];
}

- (void)onInvertCurrentItemSelectionAndMoveNext
{
    dispatch_assert_main_queue();

    const auto origpos = m_CursorPos;

    if( auto entry = m_Data->EntryAtSortPosition(origpos) )
        [self SelectUnselectInRange:origpos
                      last_included:origpos
                             select:!m_Data->VolatileDataAtSortPosition(origpos).is_selected()];

    if( m_CursorPos + 1 < static_cast<int>(m_Data->SortedDirectoryEntries().size()) ) {
        m_CursorPos++;
        [self OnCursorPositionChanged];
    }
}

- (void)onInvertCurrentItemSelection
{
    dispatch_assert_main_queue();

    int pos = m_CursorPos;
    if( auto entry = m_Data->EntryAtSortPosition(pos) )
        [self SelectUnselectInRange:pos
                      last_included:pos
                             select:!m_Data->VolatileDataAtSortPosition(pos).is_selected()];
}

- (void)setCurpos:(int)_pos
{
    dispatch_assert_main_queue();

    const auto clipped_pos = (!m_Data->SortedDirectoryEntries().empty() && _pos >= 0 &&
                              _pos < static_cast<int>(m_Data->SortedDirectoryEntries().size()))
                                 ? _pos
                                 : -1;

    if( m_CursorPos == clipped_pos )
        return;

    m_CursorPos = clipped_pos;

    [self OnCursorPositionChanged];
}

- (int)curpos
{
    dispatch_assert_main_queue();
    return m_CursorPos;
}

- (void)OnCursorPositionChanged
{
    dispatch_assert_main_queue();
    [m_ItemsView setCursorPosition:m_CursorPos];
    [m_FooterView updateFocusedItem:self.item VD:self.item_vd];

    if( id<PanelViewDelegate> del = self.delegate )
        if( [del respondsToSelector:@selector(panelViewCursorChanged:)] )
            [del panelViewCursorChanged:self];

    if( m_RenamingEditor ) {
        // If we have a field editor in flight - commit it unless the cursor pos is of the item it's currently editing.
        if( m_CursorPos != [self findSortedIndexOfForeignListingItem:m_RenamingEditor.originalItem] )
            [self commitFieldEditor];
    }
}

- (void)keyDown:(NSEvent *)event
{
    using nc::utility::ActionShortcut;

    id<NCPanelViewKeystrokeSink> best_handler = nil;
    int best_bid = view::BiddingPriority::Skip;
    for( const auto &handler : m_KeystrokeSinks )
        if( id<NCPanelViewKeystrokeSink> h = handler ) {
            const auto bid = [h bidForHandlingKeyDown:event forPanelView:self];
            if( bid > best_bid ) {
                best_handler = h;
                best_bid = bid;
            }
        }

    if( best_handler ) {
        [best_handler handleKeyDown:event forPanelView:self];
        return;
    }

    NSString *character = [event charactersIgnoringModifiers];
    if( character.length != 1 ) {
        [super keyDown:event];
        return;
    }

    [self checkKeyboardModifierFlags:event.modifierFlags];

    struct Tags {
        int up = -1;
        int down = -1;
        int left = -1;
        int right = -1;
        int first = -1;
        int last = -1;
        int page_down = -1;
        int page_up = -1;
        int invert_and_move = -1;
        int invert = -1;
        int scroll_down = -1;
        int scroll_up = -1;
        int scroll_home = -1;
        int scroll_end = -1;
    };
    static const Tags tags = [&] {
        Tags t;
        t.up = m_ActionsShortcutsManager->TagFromAction("panel.move_up").value();
        t.down = m_ActionsShortcutsManager->TagFromAction("panel.move_down").value();
        t.left = m_ActionsShortcutsManager->TagFromAction("panel.move_left").value();
        t.right = m_ActionsShortcutsManager->TagFromAction("panel.move_right").value();
        t.first = m_ActionsShortcutsManager->TagFromAction("panel.move_first").value();
        t.last = m_ActionsShortcutsManager->TagFromAction("panel.move_last").value();
        t.page_down = m_ActionsShortcutsManager->TagFromAction("panel.move_next_page").value();
        t.page_up = m_ActionsShortcutsManager->TagFromAction("panel.move_prev_page").value();
        t.invert_and_move = m_ActionsShortcutsManager->TagFromAction("panel.move_next_and_invert_selection").value();
        t.invert = m_ActionsShortcutsManager->TagFromAction("panel.invert_item_selection").value();
        t.scroll_down = m_ActionsShortcutsManager->TagFromAction("panel.scroll_next_page").value();
        t.scroll_up = m_ActionsShortcutsManager->TagFromAction("panel.scroll_prev_page").value();
        t.scroll_home = m_ActionsShortcutsManager->TagFromAction("panel.scroll_first").value();
        t.scroll_end = m_ActionsShortcutsManager->TagFromAction("panel.scroll_last").value();
        return t;
    }();

    const auto event_data = ActionShortcut::EventData(event);
    const auto event_hotkey = ActionShortcut(event_data);
    const auto event_hotkey_wo_shift =
        ActionShortcut(ActionShortcut::EventData(event_data.char_with_modifiers,
                                                 event_data.char_without_modifiers,
                                                 event_data.key_code,
                                                 event_data.modifiers & ~NSEventModifierFlagShift));

    const std::optional<int> event_action_tag = m_ActionsShortcutsManager->FirstOfActionTagsFromShortcut(
        std::array{
            tags.scroll_down, tags.scroll_up, tags.scroll_home, tags.scroll_end, tags.invert_and_move, tags.invert},
        event_hotkey);

    const std::optional<int> event_action_tag_wo_shift = m_ActionsShortcutsManager->FirstOfActionTagsFromShortcut(
        std::array{tags.up, tags.down, tags.left, tags.right, tags.first, tags.last, tags.page_down, tags.page_up},
        event_hotkey_wo_shift);

    if( event_action_tag_wo_shift == tags.up )
        [self HandlePrevFile];
    else if( event_action_tag_wo_shift == tags.down )
        [self HandleNextFile];
    else if( event_action_tag_wo_shift == tags.left )
        [self HandlePrevColumn];
    else if( event_action_tag_wo_shift == tags.right )
        [self HandleNextColumn];
    else if( event_action_tag_wo_shift == tags.first )
        [self HandleFirstFile];
    else if( event_action_tag_wo_shift == tags.last )
        [self HandleLastFile];
    else if( event_action_tag_wo_shift == tags.page_down )
        [self HandleNextPage];
    else if( event_action_tag_wo_shift == tags.page_up )
        [self HandlePrevPage];
    else if( event_action_tag == tags.scroll_down ) {
        if( [m_ItemsView respondsToSelector:@selector(onPageDown:)] )
            [m_ItemsView onPageDown:event];
    }
    else if( event_action_tag == tags.scroll_up ) {
        if( [m_ItemsView respondsToSelector:@selector(onPageUp:)] )
            [m_ItemsView onPageUp:event];
    }
    else if( event_action_tag == tags.scroll_home ) {
        if( [m_ItemsView respondsToSelector:@selector(onScrollToBeginning:)] )
            [m_ItemsView onScrollToBeginning:event];
    }
    else if( event_action_tag == tags.scroll_end ) {
        if( [m_ItemsView respondsToSelector:@selector(onScrollToEnd:)] )
            [m_ItemsView onScrollToEnd:event];
    }
    else if( event_action_tag == tags.invert_and_move )
        [self onInvertCurrentItemSelectionAndMoveNext];
    else if( event_action_tag == tags.invert )
        [self onInvertCurrentItemSelection];
    else
        [super keyDown:event];
}

- (void)checkKeyboardModifierFlags:(NSEventModifierFlags)_current_flags
{
    if( nc::utility::NSEventModifierFlagsHolder(_current_flags) == m_KeyboardModifierFlags )
        return; // we're ok

    // flags have changed, need to update selection logic
    m_KeyboardModifierFlags = _current_flags;

    if( !m_KeyboardModifierFlags.is_shift() ) {
        // clear selection type when user releases SHIFT button
        m_KeyboardCursorSelectionType = CursorSelectionType::No;
    }
    else if( m_KeyboardCursorSelectionType == CursorSelectionType::No ) {
        // lets decide if we need to select or unselect files when user will use navigation arrows
        if( auto item = self.item ) {
            if( !item.IsDotDot() ) { // regular case
                m_KeyboardCursorSelectionType =
                    self.item_vd.is_selected() ? CursorSelectionType::Unselection : CursorSelectionType::Selection;
            }
            else {
                // need to look at a first file (next to dotdot) for current representation if any.
                if( auto next_item = m_Data->EntryAtSortPosition(1) )
                    m_KeyboardCursorSelectionType = m_Data->VolatileDataAtSortPosition(1).is_selected()
                                                        ? CursorSelectionType::Unselection
                                                        : CursorSelectionType::Selection;
                else // singular case - selection doesn't matter - nothing to select
                    m_KeyboardCursorSelectionType = CursorSelectionType::Selection;
            }
        }
    }
}

- (void)flagsChanged:(NSEvent *)event
{
    [self checkKeyboardModifierFlags:event.modifierFlags];
    [super flagsChanged:event];
}

- (NSMenu *)panelItem:(int)_sorted_index menuForForEvent:(NSEvent *) [[maybe_unused]] _event
{
    if( _sorted_index >= 0 )
        return [self.delegate panelView:self requestsContextMenuForItemNo:_sorted_index];
    return nil;
}

- (VFSListingItem)item
{
    return m_Data->EntryAtSortPosition(m_CursorPos);
}

- (const data::ItemVolatileData &)item_vd
{
    dispatch_assert_main_queue();
    static const data::ItemVolatileData stub{};
    int indx = m_Data->RawIndexForSortIndex(m_CursorPos);
    if( indx < 0 )
        return stub;
    return m_Data->VolatileDataAtRawPosition(indx);
}

- (void)SelectUnselectInRange:(int)_start last_included:(int)_end select:(BOOL)_select
{
    dispatch_assert_main_queue();
    if( _start < 0 || _start >= static_cast<int>(m_Data->SortedDirectoryEntries().size()) || _end < 0 ||
        _end >= static_cast<int>(m_Data->SortedDirectoryEntries().size()) ) {
        NSLog(@"SelectUnselectInRange - invalid range");
        return;
    }

    if( _start > _end )
        std::swap(_start, _end);

    // we never want to select a first (dotdot) entry
    if( auto i = m_Data->EntryAtSortPosition(_start) )
        if( i.IsDotDot() )
            ++_start; // we don't want to select or unselect a dotdot entry - they are higher than
                      // that stuff

    for( int i = _start; i <= _end; ++i )
        m_Data->CustomFlagsSelectSorted(i, _select);

    //    [m_ItemsView syncVolatileData];
    [self volatileDataChanged];
}

- (void)performKeyboardSelection:(int)_start last_included:(int)_end
{
    dispatch_assert_main_queue();
    if( m_KeyboardCursorSelectionType == CursorSelectionType::No )
        return;
    [self SelectUnselectInRange:_start
                  last_included:_end
                         select:m_KeyboardCursorSelectionType == CursorSelectionType::Selection];
}

- (void)setupBriefPresentationWithLayout:(PanelBriefViewColumnsLayout)_layout
{
    NCPanelBriefView *view = nc::objc_cast<NCPanelBriefView>(m_ItemsView);
    if( view == nil ) {
        view = [self spawnBriefView];

        [self replaceSubview:m_ItemsView with:view];
        m_ItemsView = view;

        NSDictionary *views = NSDictionaryOfVariableBindings(m_ItemsView, m_HeaderView, m_FooterView);
        [self
            addConstraints:[NSLayoutConstraint
                               constraintsWithVisualFormat:@"V:[m_HeaderView]-(==0)-[m_ItemsView]-(==0)-[m_FooterView]"
                                                   options:0
                                                   metrics:nil
                                                     views:views]];
        [self addConstraints:[NSLayoutConstraint constraintsWithVisualFormat:@"|-(0)-[m_ItemsView]-(0)-|"
                                                                     options:0
                                                                     metrics:nil
                                                                       views:views]];
        [self layout];

        if( m_Data ) {
            m_ItemsView.data = m_Data;
        }

        if( m_CursorPos >= 0 )
            [m_ItemsView setCursorPosition:m_CursorPos];
    }

    view.columnsLayout = _layout;
}

- (void)setupListPresentationWithLayout:(PanelListViewColumnsLayout)_layout
{
    NCPanelListView *view = nc::objc_cast<NCPanelListView>(m_ItemsView);

    if( view == nil ) {
        view = [self spawnListView];

        [self replaceSubview:m_ItemsView with:view];
        m_ItemsView = view;

        NSDictionary *views = NSDictionaryOfVariableBindings(m_ItemsView, m_HeaderView, m_FooterView);
        [self
            addConstraints:[NSLayoutConstraint
                               constraintsWithVisualFormat:@"V:[m_HeaderView]-(==0)-[m_ItemsView]-(==0)-[m_FooterView]"
                                                   options:0
                                                   metrics:nil
                                                     views:views]];
        [self addConstraints:[NSLayoutConstraint constraintsWithVisualFormat:@"|-(0)-[m_ItemsView]-(0)-|"
                                                                     options:0
                                                                     metrics:nil
                                                                       views:views]];
        [self layout];

        if( m_Data ) {
            m_ItemsView.data = m_Data;
        }

        if( m_CursorPos >= 0 )
            [m_ItemsView setCursorPosition:m_CursorPos];
    }

    view.columnsLayout = _layout;
}

- (void)setupGalleryPresentationWithLayout:(PanelGalleryViewLayout)_layout
{
    NCPanelGalleryView *view = nc::objc_cast<NCPanelGalleryView>(m_ItemsView);
    if( view == nil ) {
        view = [self spawnGalleryView];

        [self replaceSubview:m_ItemsView with:view];
        m_ItemsView = view;

        NSDictionary *views = NSDictionaryOfVariableBindings(m_ItemsView, m_HeaderView, m_FooterView);
        [self
            addConstraints:[NSLayoutConstraint
                               constraintsWithVisualFormat:@"V:[m_HeaderView]-(==0)-[m_ItemsView]-(==0)-[m_FooterView]"
                                                   options:0
                                                   metrics:nil
                                                     views:views]];
        [self addConstraints:[NSLayoutConstraint constraintsWithVisualFormat:@"|-(0)-[m_ItemsView]-(0)-|"
                                                                     options:0
                                                                     metrics:nil
                                                                       views:views]];
        [self layout];

        if( m_Data ) {
            m_ItemsView.data = m_Data;
        }

        if( m_CursorPos >= 0 )
            [m_ItemsView setCursorPosition:m_CursorPos];
    }

    view.galleryLayout = _layout;
}

- (nc::panel::PanelViewLayout::LayoutVariant)presentationLayout
{
    if( auto v = nc::objc_cast<NCPanelBriefView>(m_ItemsView) )
        return [v columnsLayout];
    if( auto v = nc::objc_cast<NCPanelListView>(m_ItemsView) )
        return [v columnsLayout];
    if( auto v = nc::objc_cast<NCPanelGalleryView>(m_ItemsView) )
        return [v galleryLayout];
    return PanelViewDisabledLayout{};
}

- (void)setPresentationLayout:(const PanelViewLayout &)_layout
{
    if( const PanelListViewColumnsLayout *list_layout = _layout.list() ) {
        [self setupListPresentationWithLayout:*list_layout];
    }
    else if( const PanelBriefViewColumnsLayout *brief_layout = _layout.brief() ) {
        [self setupBriefPresentationWithLayout:*brief_layout];
    }
    else if( const PanelGalleryViewLayout *gallery_layout = _layout.gallery() ) {
        [self setupGalleryPresentationWithLayout:*gallery_layout];
    }
}

- (std::optional<std::string>)topVisibleItemName
{
    if( [m_ItemsView respondsToSelector:@selector(topVisibleItemName)] )
        return [m_ItemsView topVisibleItemName];
    return std::nullopt;
}

- (void)scrollToTopItemNamed:(std::string_view)_filename
{
    if( [m_ItemsView respondsToSelector:@selector(scrollToTopItemNamed:)] )
        [m_ItemsView scrollToTopItemNamed:_filename];
}

- (NSPoint)viewportScrollPosition
{
    if( [m_ItemsView respondsToSelector:@selector(viewportScrollPosition)] )
        return [m_ItemsView viewportScrollPosition];
    return NSMakePoint(NAN, NAN);
}

- (void)restoreViewportScrollPosition:(NSPoint)_position
{
    if( [m_ItemsView respondsToSelector:@selector(restoreViewportScrollPosition:)] )
        [m_ItemsView restoreViewportScrollPosition:_position];
}

- (void)savePathState
{
    dispatch_assert_main_queue();
    if( !m_Data || !m_Data->Listing().IsUniform() )
        return;

    auto &listing = m_Data->Listing();

    const auto item = self.item;
    if( !item )
        return;

    const auto hash = listing.Host()->FullHashForPath(listing.Directory());
    auto &storage = m_States[hash];
    storage.focused_item = item.Filename();
}

- (void)loadPathState
{
    dispatch_assert_main_queue();
    if( !m_Data || !m_Data->Listing().IsUniform() )
        return;

    const auto &listing = m_Data->Listing();

    const auto hash = listing.Host()->FullHashForPath(listing.Directory());
    const auto it = m_States.find(hash);
    if( it == end(m_States) )
        return;

    const auto &storage = it->second;
    int cursor = m_Data->SortedIndexForName(storage.focused_item);
    if( cursor < 0 )
        return;

    [self setCurpos:cursor];
    [self OnCursorPositionChanged];
}

- (void)panelChangedWithFocusedFilename:(const std::string &)_focused_filename loadPreviousState:(bool)_load
{
    dispatch_assert_main_queue();
    m_CursorPos = -1;

    if( _load )
        [self loadPathState];

    const int cur = m_Data->SortedIndexForName(_focused_filename);
    if( cur >= 0 ) {
        [self setCurpos:cur];
    }

    if( m_CursorPos < 0 && !m_Data->SortedDirectoryEntries().empty() ) {
        [self setCurpos:0];
    }

    [self discardFieldEditor];
    [self setHeaderTitle:self.headerTitleForPanel];
}

- (void)startFieldEditorRenaming
{
    if( m_RenamingEditor != nil ) {
        // if renaming editor is already here - just iterate a selection.
        // (assuming consequent ctrl+f6 hits here)
        [m_RenamingEditor markNextFilenamePart];
        return;
    }

    const int cursor_pos = m_CursorPos;
    if( ![m_ItemsView isItemVisible:cursor_pos] )
        return;

    const auto item = self.item;
    if( !item || item.IsDotDot() || !item.Host()->IsWritable() )
        return;

    m_RenamingEditor = [[NCPanelViewFieldEditor alloc] initWithItem:item];
    __weak PanelView *weak_self = self;
    __weak NSResponder *current_responder = self.window.firstResponder;
    m_RenamingEditor.onTextEntered = ^(const std::string &_new_filename) {
      if( auto sself = weak_self ) {
          if( !sself->m_RenamingEditor )
              return;

          [sself.controller requestQuickRenamingOfItem:sself->m_RenamingEditor.originalItem to:_new_filename];
      }
    };
    m_RenamingEditor.onEditingFinished = ^{
      if( auto sself = weak_self ) {
          [sself.window makeFirstResponder:current_responder];
          [sself->m_RenamingEditor removeFromSuperview];
          sself->m_RenamingEditor = nil;
      }
    };
    m_RenamingEditor.editor.nextKeyView = self;

    if( !self.window.isKeyWindow )
        [self.window makeKeyWindow];

    [m_ItemsView setupFieldEditor:m_RenamingEditor forItemAtIndex:cursor_pos];
    [self.window makeFirstResponder:m_RenamingEditor];
}

- (bool)isFieldEditorActive
{
    return m_RenamingEditor != nil;
}

- (void)commitFieldEditor
{
    if( m_RenamingEditor ) {
        [self.window makeFirstResponder:self];
        [m_RenamingEditor removeFromSuperview];
        m_RenamingEditor = nil;
    }
}

- (void)discardFieldEditor
{
    if( m_RenamingEditor ) {
        m_RenamingEditor.onTextEntered = nil;
        [self.window makeFirstResponder:self];
        [m_RenamingEditor removeFromSuperview];
        m_RenamingEditor = nil;
    }
}

// Search the current data for an item which has the same name, the same directory and the same VFS as the queried item
- (int)findSortedIndexOfForeignListingItem:(const VFSListingItem &)_item
{
    if( !_item )
        return -1;

    const auto raw_inds = m_Data->RawIndicesForName(_item.Filename()); // O(logN)
    for( const auto raw_ind : raw_inds ) {
        const auto sort_ind = m_Data->SortedIndexForRawIndex(raw_ind); // O(1)
        if( sort_ind < 0 )
            continue; // skip any items not currently presented due to filtering
        const auto new_item = m_Data->EntryAtRawPosition(raw_ind);
        assert(new_item.Filename() == _item.Filename()); // the filename is assumed to be the same
        if( new_item.Directory() != _item.Directory() )
            continue; // different directory (perhaps a non-uniform listing) - skip this entry
        if( new_item.Host() != _item.Host() )
            continue; // different vfs host (perhaps a non-uniform listing) - skip this entry

        // a match - return the sorted index
        return sort_ind;
    }
    return -1; // no luck - this item wasn't found
}

- (void)dataUpdated
{
    dispatch_assert_main_queue();
    ++m_DataUpdateGeneration;
    std::optional<int> renaming_item_ind;
    if( m_RenamingEditor ) {
        const auto new_item_ind = [self findSortedIndexOfForeignListingItem:m_RenamingEditor.originalItem];
        if( new_item_ind >= 0 ) {
            renaming_item_ind = new_item_ind;
            [m_RenamingEditor stash];
        }
        else {
            [self discardFieldEditor];
        }
    }

    [m_ItemsView onDataChanged];
    [m_ItemsView setCursorPosition:m_CursorPos];

    [self volatileDataChanged];
    [m_FooterView updateListing:m_Data->ListingPtr()];

    if( m_RenamingEditor ) {
        assert(renaming_item_ind);
        [m_ItemsView setupFieldEditor:m_RenamingEditor forItemAtIndex:*renaming_item_ind];
        [self.window makeFirstResponder:m_RenamingEditor];
        [m_RenamingEditor unstash];
    }
}

- (void)volatileDataChanged
{
    [m_ItemsView onVolatileDataChanged];
    [m_FooterView updateFocusedItem:self.item VD:self.item_vd];
    [m_FooterView updateStatistics:m_Data->Stats()];
}

- (void)windowStatusDidChange
{
    [self refreshActiveStatus];
}

- (void)setHeaderTitle:(NSString *)headerTitle
{
    dispatch_assert_main_queue();
    NSString *const next = headerTitle ?: @"";
    if( (m_HeaderTitle == next) || [m_HeaderTitle isEqualToString:next] )
        return;
    m_HeaderTitle = [next copy];
    [m_HeaderView setPath:m_HeaderTitle];
}

- (NSString *)headerTitle
{
    return m_HeaderTitle;
}

- (NSString *)headerTitleForPanel
{
    auto title = [&] {
        switch( m_Data->Type() ) {
            case data::Model::PanelType::Directory:
                return [NSString stringWithUTF8StdString:m_Data->VerboseDirectoryFullPath()];
            case data::Model::PanelType::Temporary: {
                auto &listing = m_Data->Listing();
                if( listing.Title().empty() )
                    return NSLocalizedString(@"__PANELVIEW_TEMPORARY_PANEL_WITHOUT_TITLE", "");
                else {
                    const auto fmt = NSLocalizedString(@"__PANELVIEW_TEMPORARY_PANEL_WITH_TITLE", "");
                    return [NSString localizedStringWithFormat:fmt, [NSString stringWithUTF8StdString:listing.Title()]];
                }
            }
            default:
                return @"";
        }
    }();
    return title ? title : @"";
}

- (void)otherMouseDown:(NSEvent *)_event
{
    // A mouse with side buttons reports them as "other" mouse events: button 4 is the back one and
    // button 5 the forward one, i.e. buttonNumber 3 and 4. Drive the very same actions the Go Back
    // and Go Forward commands use, so the panel history behaves identically no matter how the user
    // asked for it. Consuming the event also keeps it away from whatever else might claim it.
    switch( _event.buttonNumber ) {
        case 3:
            [self.actionsDispatcher OnGoBack:self];
            return;
        case 4:
            [self.actionsDispatcher OnGoForward:self];
            return;
        default:
            break;
    }
    [super otherMouseDown:_event];
}

- (void)panelItem:(int)_sorted_index mouseDown:(NSEvent *)_event
{
    nc::panel::Log::Trace("[PanelController panelItem:mouseDown:] called for sorted index '{}'", _sorted_index);

    if( !self.window.isKeyWindow ) {
        // any cursor movements or selection changes should be performed only in active window
        return;
    }

    if( !self.active )
        [self.window makeFirstResponder:self];

    if( !m_Data->IsValidSortPosition(_sorted_index) ) {
        [self commitFieldEditor];
        return;
    }

    const int current_cursor_pos = m_CursorPos;
    const auto click_entry_vd = m_Data->VolatileDataAtSortPosition(_sorted_index);
    const auto modifier_flags = _event.modifierFlags & NSEventModifierFlagDeviceIndependentFlagsMask;

    // Select range of items with shift+click.
    // If clicked item is selected, then deselect the range instead.
    if( modifier_flags & NSEventModifierFlagShift )
        [self SelectUnselectInRange:current_cursor_pos >= 0 ? current_cursor_pos : 0
                      last_included:_sorted_index
                             select:!click_entry_vd.is_selected()];
    else if( modifier_flags & NSEventModifierFlagCommand ) // Select or deselect a single item with cmd+click.
        [self SelectUnselectInRange:_sorted_index last_included:_sorted_index select:!click_entry_vd.is_selected()];

    [self setCurpos:_sorted_index];
}

- (void)panelItem:(int)_sorted_index fieldEditor:(NSEvent *) [[maybe_unused]] _event
{
    if( _sorted_index >= 0 && _sorted_index == m_CursorPos )
        [self startFieldEditorRenaming];
}

- (void)panelItem:(int)_sorted_index
           fieldEditor:(NSEvent *)_event
      expectedFilename:(const std::string &)_filename
     expectedDirectory:(const std::string &)_directory
          expectedHost:(const VFSHost *)_host
    expectedGeneration:(uint64_t)_generation
{
    if( !self.active || _generation != m_DataUpdateGeneration )
        return;
    if( _sorted_index < 0 || _sorted_index != m_CursorPos || !m_Data )
        return;
    const auto item = m_Data->EntryAtSortPosition(_sorted_index);
    if( !item || item.IsDotDot() )
        return;
    if( item.Filename() != _filename || item.Directory() != _directory || item.Host().get() != _host )
        return;
    [self panelItem:_sorted_index fieldEditor:_event];
}

- (void)panelItem:(int)_sorted_index dblClick:(NSEvent *) [[maybe_unused]] _event
{
    nc::panel::Log::Trace("[PanelController panelItem:dblClick:] called for sorted index '{}'", _sorted_index);
    if( _sorted_index >= 0 && _sorted_index == m_CursorPos ) {
        if( auto action_dispatcher = self.actionsDispatcher )
            [action_dispatcher OnOpen:self];
    }
}

- (void)panelItem:(int)_sorted_index mouseDragged:(NSEvent *)_event
{
    auto icon_producer = DragSender::IconCallback{[self](const VFSListingItem &_item) -> NSImage * {
        assert(m_Data->ListingPtr() == _item.Listing());
        const auto vd = m_Data->VolatileDataAtRawPosition(_item.Index());
        if( m_IconRepository->IsValidSlot(vd.icon) )
            return m_IconRepository->AvailableIconForSlot(vd.icon);
        else
            return m_IconRepository->AvailableIconForListingItem(_item);
    }};

    DragSender sender{self.controller, std::move(icon_producer), *m_NativeHost};
    sender.Start(self, _event, _sorted_index);
}

- (void)dataSortingHasChanged
{
    m_HeaderView.sortMode = m_Data->SortMode();
    if( [m_ItemsView respondsToSelector:@selector(onDataSortingHasChanged)] )
        [m_ItemsView onDataSortingHasChanged];
}

- (PanelController *)controller
{
    return nc::objc_cast<PanelController>(m_Delegate);
}

- (int)headerBarHeight
{
    return 20;
}

+ (NSArray *)acceptedDragAndDropTypes
{
    return DragReceiver::AcceptedUTIs();
}

- (bool)isDragFolderShieldActive
{
    return IsShiftModifierPressed();
}

- (void)ensureDragShieldOverlay
{
    if( m_DragShieldOverlay != nil )
        return;
    m_DragShieldOverlay = [[NCPanelDragShieldOverlayView alloc] initWithFrame:NSZeroRect];
    [self addSubview:m_DragShieldOverlay];
    [NSLayoutConstraint activateConstraints:@[
        [m_DragShieldOverlay.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
        [m_DragShieldOverlay.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
        [m_DragShieldOverlay.topAnchor constraintEqualToAnchor:m_HeaderView.bottomAnchor],
        [m_DragShieldOverlay.bottomAnchor constraintEqualToAnchor:m_FooterView.topAnchor],
    ]];
}

- (void)setDragShieldOverlayVisible:(bool)_visible canDropToCurrentFolder:(bool)_can_drop
{
    if( _visible ) {
        if( PanelView *const prev = ActiveShieldPanelView(); prev != nil && prev != self )
            [prev endDragTracking];
        ActiveShieldPanelView() = self;

        [self ensureDragShieldOverlay];
        [m_DragShieldOverlay configureForDirectoryName:CurrentDirectoryDisplayName(self.controller)
                                canDropToCurrentFolder:_can_drop];
        if( self.subviews.lastObject != m_DragShieldOverlay )
            [self addSubview:m_DragShieldOverlay positioned:NSWindowAbove relativeTo:nil];
        if( m_DragShieldOverlay.hidden ) {
            m_DragShieldOverlay.hidden = NO;
            [m_DragShieldOverlay setNeedsDisplay:YES];
        }
        m_DragShieldOverlayVisible = true;
    }
    else {
        m_DragShieldOverlayVisible = false;
        if( ActiveShieldPanelView() == self )
            ActiveShieldPanelView() = nil;
        if( m_DragShieldOverlay != nil && !m_DragShieldOverlay.hidden )
            m_DragShieldOverlay.hidden = YES;
    }
}

- (void)ensureDragModifierMonitoring
{
    __weak PanelView *weak_self = self;
    if( m_DragFlagsMonitor == nil ) {
        m_DragFlagsMonitor = [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskFlagsChanged
                                                                   handler:^NSEvent *(NSEvent *_event) {
                                                                     if( PanelView *const me = weak_self )
                                                                         [me pollDragShieldModifier];
                                                                     return _event;
                                                                   }];
    }
    if( m_DragModifierTimer == nil ) {
        // Schedule in NSRunLoopCommonModes so ticks fire during NSEventTrackingRunLoopMode while
        // dragging (including drags initiated from Finder while Nimble Commander is inactive).
        m_DragModifierTimer = [NSTimer timerWithTimeInterval:1.0 / 30.0
                                                     repeats:YES
                                                       block:^(NSTimer *_timer) {
                                                         (void)_timer;
                                                         if( PanelView *const me = weak_self )
                                                             [me pollDragShieldModifier];
                                                       }];
        [NSRunLoop.mainRunLoop addTimer:m_DragModifierTimer forMode:NSRunLoopCommonModes];
    }
}

- (void)pollDragShieldModifier
{
    if( m_ActiveDragInfo == nil || self.window == nil || m_ItemsView == nil ||
        (NSEvent.pressedMouseButtons & 1) == 0 ) {
        [self endDragTracking];
        return;
    }

    const NSPoint pt_in_window = [self.window convertPointFromScreen:NSEvent.mouseLocation];
    const NSPoint pt_in_items = [m_ItemsView convertPoint:pt_in_window fromView:nil];
    if( !NSPointInRect(pt_in_items, m_ItemsView.bounds) ) {
        [self endDragTracking];
        return;
    }

    const bool shift_down = IsShiftModifierPressed();
    if( shift_down == m_LastObservedShiftDown )
        return;

    m_LastObservedShiftDown = shift_down;
    const id<NSDraggingInfo> drag_info = m_ActiveDragInfo;
    if( NSView *const item_view = m_ActiveDragItemView; item_view != nil && item_view.window == self.window ) {
        [item_view draggingUpdated:drag_info];
    }
    else if( NSView *const container_view = m_ActiveDragContainerView;
             container_view != nil && container_view.window == self.window ) {
        [container_view draggingUpdated:drag_info];
    }
}

- (void)endDragTracking
{
    ++m_DragActivitySeq;
    if( m_DragModifierTimer != nil ) {
        [m_DragModifierTimer invalidate];
        m_DragModifierTimer = nil;
    }
    if( m_DragFlagsMonitor != nil ) {
        [NSEvent removeMonitor:m_DragFlagsMonitor];
        m_DragFlagsMonitor = nil;
    }
    m_ActiveDragInfo = nil;
    m_ActiveDragItemView = nil;
    m_ActiveDragContainerView = nil;
    m_LastObservedShiftDown = false;
    [self setDragShieldOverlayVisible:false canDropToCurrentFolder:false];
}

- (void)panelDragHoverItemView:(NSView *)_item_view containerView:(NSView *)_container_view
{
    if( PanelView *const prev = ActiveShieldPanelView(); prev != nil && prev != self )
        [prev endDragTracking];
    ++m_DragActivitySeq;
    m_ActiveDragItemView = _item_view;
    if( _container_view != nil )
        m_ActiveDragContainerView = _container_view;
}

- (void)panelDragHoverContainerView:(NSView *)_container_view
{
    if( PanelView *const prev = ActiveShieldPanelView(); prev != nil && prev != self )
        [prev endDragTracking];
    ++m_DragActivitySeq;
    if( _container_view != nil )
        m_ActiveDragContainerView = _container_view;
}

- (void)panelDragExitView:(NSView *)_view
{
    if( _view == m_ActiveDragItemView ) {
        m_ActiveDragItemView = nil;
    }
    else if( _view == m_ActiveDragContainerView && m_ActiveDragItemView != nil ) {
        // A child item view just took over the drop highlight and called [superview draggingExited:].
        return;
    }

    const uint64_t seq = m_DragActivitySeq;
    __weak PanelView *const weak_self = self;
    dispatch_to_main_queue([weak_self, seq] {
        if( PanelView *const me = weak_self; me != nil && me->m_DragActivitySeq == seq )
            [me endDragTracking];
    });
}

- (void)panelDragEnded
{
    [self endDragTracking];
}

- (NSDragOperation)panelItem:(int)_sorted_index operationForDragging:(id<NSDraggingInfo>)_dragging
{
    const bool shift_down = IsShiftModifierPressed();
    m_LastObservedShiftDown = shift_down;
    ++m_DragActivitySeq;
    m_ActiveDragInfo = _dragging;
    [self ensureDragModifierMonitoring];

    auto receiver = [self.delegate panelView:self
             requestsDragReceiverForDragging:_dragging
                                      onItem:_sorted_index
                            shieldSubfolders:shift_down];
    const NSDragOperation op = receiver->Validate();
    if( _sorted_index == -1 ) {
        [self setDragShieldOverlayVisible:shift_down canDropToCurrentFolder:(op != NSDragOperationNone)];
    }
    else if( op != NSDragOperationNone ) {
        [self setDragShieldOverlayVisible:false canDropToCurrentFolder:false];
    }
    return op;
}

- (bool)panelItem:(int)_sorted_index performDragOperation:(id<NSDraggingInfo>)_dragging
{
    const bool shift_down = IsShiftModifierPressed();
    const int effective_index = shift_down ? -1 : _sorted_index;
    [self endDragTracking];
    auto receiver = [self.delegate panelView:self
             requestsDragReceiverForDragging:_dragging
                                      onItem:effective_index
                            shieldSubfolders:shift_down];
    return receiver->Receive();
}

- (NSPopover *)showPopoverUnderPathBarWithView:(NSViewController *)_view andDelegate:(id<NSPopoverDelegate>)_delegate
{
    const auto bounds = self.bounds;
    NSPopover *popover = [NSPopover new];
    popover.contentViewController = _view;
    popover.behavior = NSPopoverBehaviorTransient;
    popover.delegate = _delegate;
    [popover showRelativeToRect:NSMakeRect(
                                    0, bounds.size.height - self.headerBarHeight, bounds.size.width, bounds.size.height)
                         ofView:self
                  preferredEdge:NSMinYEdge];
    return popover;
}

- (NSProgressIndicator *)busyIndicator
{
    return m_HeaderView.busyIndicator;
}

- (void)notifyAboutPresentationLayoutChange
{
    [self.controller panelViewDidChangePresentationLayout];
}

- (void)addKeystrokeSink:(id<NCPanelViewKeystrokeSink>)_sink
{
    m_KeystrokeSinks.emplace_back(_sink);
}

- (void)removeKeystrokeSink:(id<NCPanelViewKeystrokeSink>)_sink
{
    std::erase(m_KeystrokeSinks, _sink);
}

- (std::optional<NSRect>)frameOfItemAtSortPos:(int)_sorted_position
{
    const std::optional<NSRect> frame = [m_ItemsView frameOfItemAtIndex:_sorted_position];
    if( !frame )
        return {};
    return [self convertRect:*frame fromView:m_ItemsView];
}

- (std::optional<nc::panel::PanelPathContext>)currentPathContext
{
    if( !m_Data )
        return std::nullopt;
    const bool uniform_dir = m_Data->Type() == data::Model::PanelType::Directory && m_Data->Listing().IsUniform();
    if( !uniform_dir )
        return std::nullopt;
    PanelPathContext ctx;
    ctx.verbose_full_path = m_Data->VerboseDirectoryFullPath();
    ctx.directory_path = m_Data->DirectoryPathWithTrailingSlash();
    ctx.posix_path = m_Data->DirectoryPathWithoutTrailingSlash();
    return ctx;
}

- (void)navigateToDirectory:(const std::string &)path
{
    PanelController *const pc = self.controller;
    if( !pc )
        return;
    auto req = std::make_shared<nc::panel::DirectoryChangeRequest>();
    req->RequestedDirectory = path;
    req->VFS = pc.vfs;
    req->PerformAsynchronous = true;
    req->InitiatedByUser = true;
    [pc GoToDirWithContext:req];
}

- (void)handlePathBarContextMenuCommand:(nc::panel::NCPanelPathBarContextCommand)cmd forPath:(NSString *)path
{
    if( path.length == 0 )
        return;
    PanelController *const pc = self.controller;
    if( !pc )
        return;
    const char *const raw = path.UTF8String;
    if( !raw )
        return;
    const std::string utf8{raw};
    switch( cmd ) {
        case nc::panel::NCPanelPathBarContextCommand::Open: {
            auto req = std::make_shared<nc::panel::DirectoryChangeRequest>();
            req->RequestedDirectory = utf8;
            req->VFS = pc.vfs;
            req->PerformAsynchronous = true;
            req->InitiatedByUser = true;
            (void)[pc GoToDirWithContext:req];
            break;
        }
        case nc::panel::NCPanelPathBarContextCommand::OpenInNewTab:
            [pc openPathInNewTab:utf8];
            break;
        case nc::panel::NCPanelPathBarContextCommand::CopyPath:
            [NSPasteboard.generalPasteboard clearContents];
            [NSPasteboard.generalPasteboard setString:path forType:NSPasteboardTypeString];
            break;
        default:
            break;
    }
}

- (void)wirePathBar
{
    __weak PanelView *weak_self = self;
    [m_HeaderView wirePathBarWithContextSource:[weak_self]() -> std::optional<nc::panel::PanelPathContext> {
        PanelView *const s = weak_self;
        return s ? [s currentPathContext] : std::nullopt;
    }
        navigationHandler:[weak_self](const std::string &path) {
            if( PanelView *const s = weak_self )
                [s navigateToDirectory:path];
        }
        contextMenuAction:[weak_self](NSString *path, nc::panel::NCPanelPathBarContextCommand cmd) {
            if( PanelView *const s = weak_self )
                [s handlePathBarContextMenuCommand:cmd forPath:path];
        }];
}

@end

@interface NCEmptyOverlayScroller : NSScroller
@end

@implementation NCEmptyOverlayScroller

+ (BOOL)isCompatibleWithOverlayScrollers
{
    return YES;
}

- (void)drawRect:(NSRect) [[maybe_unused]] _dirty_rect
{
}

- (void)drawKnob
{
}

- (void)drawKnobSlotInRect:(NSRect) [[maybe_unused]] _slot_rect highlight:(BOOL) [[maybe_unused]] _flag
{
}

- (NSView *)hitTest:(NSPoint) [[maybe_unused]] _point
{
    return nil;
}

@end

@interface NCPanelOverlayScrollView ()
- (void)scrollToVisualFraction:(CGFloat)_fraction horizontal:(bool)_horizontal;
@end

@interface NCPanelFloatingScrollbar : NSView
- (instancetype)initWithOwner:(NCPanelOverlayScrollView *)_owner horizontal:(bool)_horizontal;
- (void)updateProportion:(CGFloat)_proportion fraction:(CGFloat)_fraction;
@end

@implementation NCPanelFloatingScrollbar {
    __weak NCPanelOverlayScrollView *m_Owner;
    bool m_IsHorizontal;
    CGFloat m_Proportion;
    CGFloat m_Fraction;
    bool m_Hovered;
    bool m_Dragging;
    NSTrackingArea *m_TrackingArea;
}

static constexpr CGFloat kBarStripThickness = 15.0;
static constexpr CGFloat kBarEndPad = 3.0;
static constexpr CGFloat kBarMinThumbLen = 40.0;
static constexpr CGFloat kBarThumbGrabSlop = 4.0;

- (instancetype)initWithOwner:(NCPanelOverlayScrollView *)_owner horizontal:(bool)_horizontal
{
    self = [super initWithFrame:NSZeroRect];
    if( self ) {
        m_Owner = _owner;
        m_IsHorizontal = _horizontal;
        m_Proportion = 1.0;
        m_Fraction = 0.0;
        m_Hovered = false;
        m_Dragging = false;
        self.hidden = YES;
        self.wantsLayer = YES;
    }
    return self;
}

- (BOOL)isFlipped
{
    return YES;
}

- (BOOL)isOpaque
{
    return NO;
}

- (void)updateProportion:(CGFloat)_proportion fraction:(CGFloat)_fraction
{
    const CGFloat clamped_prop = std::clamp<CGFloat>(_proportion, 0.0, 1.0);
    const CGFloat clamped_frac = std::clamp<CGFloat>(_fraction, 0.0, 1.0);
    if( std::abs(m_Proportion - clamped_prop) > 1e-4 || std::abs(m_Fraction - clamped_frac) > 1e-4 ) {
        m_Proportion = clamped_prop;
        m_Fraction = clamped_frac;
        [self setNeedsDisplay:YES];
    }
}

- (void)updateTrackingAreas
{
    [super updateTrackingAreas];
    if( m_TrackingArea )
        [self removeTrackingArea:m_TrackingArea];
    const NSTrackingAreaOptions opts = NSTrackingMouseEnteredAndExited | NSTrackingActiveInActiveApp |
                                       NSTrackingInVisibleRect | NSTrackingEnabledDuringMouseDrag;
    m_TrackingArea = [[NSTrackingArea alloc] initWithRect:self.bounds options:opts owner:self userInfo:nil];
    [self addTrackingArea:m_TrackingArea];
}

- (void)mouseEntered:(NSEvent *) [[maybe_unused]] _event
{
    if( !m_Hovered ) {
        m_Hovered = true;
        [self setNeedsDisplay:YES];
    }
}

- (void)mouseExited:(NSEvent *) [[maybe_unused]] _event
{
    if( m_Hovered && !m_Dragging ) {
        m_Hovered = false;
        [self setNeedsDisplay:YES];
    }
}

- (void)viewDidChangeEffectiveAppearance
{
    [super viewDidChangeEffectiveAppearance];
    [self setNeedsDisplay:YES];
}

- (void)scrollWheel:(NSEvent *)_event
{
    if( NSView *const doc = m_Owner.documentView )
        [doc scrollWheel:_event];
    else
        [self.superview scrollWheel:_event];
}

- (NSView *)hitTest:(NSPoint)_point
{
    if( self.isHidden )
        return nil;
    const NSPoint local = [self convertPoint:_point fromView:self.superview];
    if( !NSPointInRect(local, self.bounds) )
        return nil;
    if( m_Dragging )
        return self;

    const CGFloat perp = m_IsHorizontal ? (self.bounds.size.height - local.y) : (self.bounds.size.width - local.x);
    if( m_Hovered )
        return perp <= 12.0 ? self : nil;

    CGFloat track_len = 0.0;
    CGFloat thumb_len = 0.0;
    CGFloat thumb_offset = 0.0;
    [self computeTrackLength:&track_len thumbLength:&thumb_len thumbOffset:&thumb_offset];
    const CGFloat coord = m_IsHorizontal ? local.x : local.y;
    const bool on_thumb =
        (coord >= thumb_offset - kBarThumbGrabSlop && coord <= thumb_offset + thumb_len + kBarThumbGrabSlop);
    if( (on_thumb && perp <= 12.0) || perp <= 6.0 )
        return self;
    return nil;
}

- (void)computeTrackLength:(CGFloat *)_track_len thumbLength:(CGFloat *)_thumb_len thumbOffset:(CGFloat *)_thumb_offset
{
    const NSRect bounds = self.bounds;
    const CGFloat total = m_IsHorizontal ? bounds.size.width : bounds.size.height;
    const CGFloat track = std::max<CGFloat>(0.0, total - 2.0 * kBarEndPad);
    const CGFloat min_thumb =
        std::min<CGFloat>(track, std::min<CGFloat>(kBarMinThumbLen, std::max<CGFloat>(16.0, track * 0.35)));
    const CGFloat thumb = std::clamp<CGFloat>(track * m_Proportion, min_thumb, track);
    const CGFloat travel = std::max<CGFloat>(0.0, track - thumb);
    const CGFloat offset = kBarEndPad + travel * m_Fraction;
    if( _track_len )
        *_track_len = track;
    if( _thumb_len )
        *_thumb_len = thumb;
    if( _thumb_offset )
        *_thumb_offset = offset;
}

- (void)drawRect:(NSRect) [[maybe_unused]] _dirty_rect
{
    CGFloat track_len = 0.0;
    CGFloat thumb_len = 0.0;
    CGFloat thumb_offset = 0.0;
    [self computeTrackLength:&track_len thumbLength:&thumb_len thumbOffset:&thumb_offset];
    if( track_len <= 1.0 || thumb_len <= 1.0 )
        return;

    const bool is_dark = [self.effectiveAppearance
                             bestMatchFromAppearancesWithNames:@[NSAppearanceNameAqua, NSAppearanceNameDarkAqua]] ==
                         NSAppearanceNameDarkAqua;
    const bool expanded = m_Hovered || m_Dragging;
    const CGFloat pill_thickness = expanded ? 8.0 : 5.0;
    const CGFloat edge_inset = expanded ? 2.5 : 3.0;
    const NSRect bounds = self.bounds;

    if( expanded ) {
        const NSRect track_rect =
            m_IsHorizontal
                ? NSMakeRect(kBarEndPad, bounds.size.height - edge_inset - pill_thickness, track_len, pill_thickness)
                : NSMakeRect(bounds.size.width - edge_inset - pill_thickness, kBarEndPad, pill_thickness, track_len);
        NSColor *const track_color =
            is_dark ? [NSColor colorWithWhite:1.0 alpha:0.09] : [NSColor colorWithWhite:0.0 alpha:0.06];
        [track_color setFill];
        [[NSBezierPath bezierPathWithRoundedRect:track_rect xRadius:pill_thickness * 0.5
                                         yRadius:pill_thickness * 0.5] fill];
    }

    const NSRect thumb_rect =
        m_IsHorizontal
            ? NSMakeRect(thumb_offset, bounds.size.height - edge_inset - pill_thickness, thumb_len, pill_thickness)
            : NSMakeRect(bounds.size.width - edge_inset - pill_thickness, thumb_offset, pill_thickness, thumb_len);

    const CGFloat alpha =
        m_Dragging ? (is_dark ? 0.68 : 0.62) : (m_Hovered ? (is_dark ? 0.52 : 0.46) : (is_dark ? 0.30 : 0.24));
    NSColor *const thumb_color =
        is_dark ? [NSColor colorWithWhite:1.0 alpha:alpha] : [NSColor colorWithWhite:0.0 alpha:alpha];
    [thumb_color setFill];
    [[NSBezierPath bezierPathWithRoundedRect:thumb_rect xRadius:pill_thickness * 0.5
                                     yRadius:pill_thickness * 0.5] fill];
}

- (void)mouseDown:(NSEvent *)_event
{
    NCPanelOverlayScrollView *const owner = m_Owner;
    if( !owner || !self.window )
        return;

    CGFloat track_len = 0.0;
    CGFloat thumb_len = 0.0;
    CGFloat thumb_offset = 0.0;
    [self computeTrackLength:&track_len thumbLength:&thumb_len thumbOffset:&thumb_offset];
    const CGFloat travel = track_len - thumb_len;
    if( travel <= 0.5 )
        return;

    const NSPoint start_pt = [self convertPoint:_event.locationInWindow fromView:nil];
    const CGFloat start_coord = m_IsHorizontal ? start_pt.x : start_pt.y;

    m_Dragging = true;
    CGFloat drag_start_coord = start_coord;
    CGFloat drag_start_fraction = m_Fraction;

    if( start_coord < thumb_offset - kBarThumbGrabSlop || start_coord > thumb_offset + thumb_len + kBarThumbGrabSlop ) {
        const CGFloat clicked_fraction =
            std::clamp<CGFloat>((start_coord - kBarEndPad - thumb_len * 0.5) / travel, 0.0, 1.0);
        drag_start_fraction = clicked_fraction;
        [owner scrollToVisualFraction:clicked_fraction horizontal:m_IsHorizontal];
    }

    [self setNeedsDisplay:YES];

    const NSEventMask track_mask =
        NSEventMaskLeftMouseDragged | NSEventMaskLeftMouseUp | NSEventMaskAppKitDefined | NSEventMaskApplicationDefined;
    while( self.window && !self.isHidden && NSApp.isActive && (NSEvent.pressedMouseButtons & 1) != 0 ) {
        NSEvent *const next_event = [self.window nextEventMatchingMask:track_mask
                                                             untilDate:[NSDate dateWithTimeIntervalSinceNow:0.25]
                                                                inMode:NSEventTrackingRunLoopMode
                                                               dequeue:YES];
        if( !next_event )
            continue;
        if( next_event.type == NSEventTypeLeftMouseUp )
            break;
        if( next_event.type != NSEventTypeLeftMouseDragged ) {
            [NSApp sendEvent:next_event];
            continue;
        }

        CGFloat cur_track = 0.0;
        CGFloat cur_thumb = 0.0;
        [self computeTrackLength:&cur_track thumbLength:&cur_thumb thumbOffset:nullptr];
        const CGFloat cur_travel = cur_track - cur_thumb;
        if( cur_travel <= 0.5 )
            break;

        const NSPoint pt = [self convertPoint:next_event.locationInWindow fromView:nil];
        const CGFloat coord = m_IsHorizontal ? pt.x : pt.y;
        const CGFloat delta = (coord - drag_start_coord) / cur_travel;
        const CGFloat target_fraction = std::clamp<CGFloat>(drag_start_fraction + delta, 0.0, 1.0);
        [owner scrollToVisualFraction:target_fraction horizontal:m_IsHorizontal];
    }

    m_Dragging = false;
    if( NSWindow *const win = self.window ) {
        const NSPoint final_pt = [self convertPoint:win.mouseLocationOutsideOfEventStream fromView:nil];
        m_Hovered = NSPointInRect(final_pt, self.bounds);
    }
    else {
        m_Hovered = false;
    }
    [self setNeedsDisplay:YES];
}

@end

@implementation NCPanelOverlayScrollView {
    NCPanelFloatingScrollbar *m_VBar;
    NCPanelFloatingScrollbar *m_HBar;
    __weak NSView *m_ObservedDocView;
    bool m_UpdatingBars;
}

- (instancetype)initWithFrame:(NSRect)_frame
{
    self = [super initWithFrame:_frame];
    if( self ) {
        self.autohidesScrollers = true;
        self.contentView.postsBoundsChangedNotifications = true;
        self.contentView.postsFrameChangedNotifications = true;

        m_VBar = [[NCPanelFloatingScrollbar alloc] initWithOwner:self horizontal:false];
        m_HBar = [[NCPanelFloatingScrollbar alloc] initWithOwner:self horizontal:true];
        [self addSubview:m_VBar];
        [self addSubview:m_HBar];

        [NSNotificationCenter.defaultCenter addObserver:self
                                               selector:@selector(onScrollGeometryChanged:)
                                                   name:NSViewBoundsDidChangeNotification
                                                 object:self.contentView];
        [NSNotificationCenter.defaultCenter addObserver:self
                                               selector:@selector(onScrollGeometryChanged:)
                                                   name:NSViewFrameDidChangeNotification
                                                 object:self.contentView];

        [self enforceOverlayScrollerStyle];
    }
    return self;
}

- (void)dealloc
{
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

- (void)installSilentScrollersIfNeeded
{
    if( self.hasVerticalScroller && ![self.verticalScroller isKindOfClass:NCEmptyOverlayScroller.class] ) {
        NCEmptyOverlayScroller *const vs = [[NCEmptyOverlayScroller alloc] initWithFrame:NSZeroRect];
        vs.scrollerStyle = NSScrollerStyleOverlay;
        self.verticalScroller = vs;
    }
    if( self.hasHorizontalScroller && ![self.horizontalScroller isKindOfClass:NCEmptyOverlayScroller.class] ) {
        NCEmptyOverlayScroller *const hs = [[NCEmptyOverlayScroller alloc] initWithFrame:NSZeroRect];
        hs.scrollerStyle = NSScrollerStyleOverlay;
        self.horizontalScroller = hs;
    }
}

- (void)enforceOverlayScrollerStyle
{
    [self installSilentScrollersIfNeeded];
    if( super.scrollerStyle != NSScrollerStyleOverlay )
        [super setScrollerStyle:NSScrollerStyleOverlay];
    if( self.verticalScroller && self.verticalScroller.scrollerStyle != NSScrollerStyleOverlay )
        self.verticalScroller.scrollerStyle = NSScrollerStyleOverlay;
    if( self.horizontalScroller && self.horizontalScroller.scrollerStyle != NSScrollerStyleOverlay )
        self.horizontalScroller.scrollerStyle = NSScrollerStyleOverlay;
}

- (void)setScrollerStyle:(NSScrollerStyle) [[maybe_unused]] _scroller_style
{
    [self installSilentScrollersIfNeeded];
    [super setScrollerStyle:NSScrollerStyleOverlay];
    if( self.verticalScroller && self.verticalScroller.scrollerStyle != NSScrollerStyleOverlay )
        self.verticalScroller.scrollerStyle = NSScrollerStyleOverlay;
    if( self.horizontalScroller && self.horizontalScroller.scrollerStyle != NSScrollerStyleOverlay )
        self.horizontalScroller.scrollerStyle = NSScrollerStyleOverlay;
}

- (void)setHasVerticalScroller:(BOOL)_flag
{
    [super setHasVerticalScroller:_flag];
    [self enforceOverlayScrollerStyle];
    [self updateFloatingScrollbars];
}

- (void)setHasHorizontalScroller:(BOOL)_flag
{
    [super setHasHorizontalScroller:_flag];
    [self enforceOverlayScrollerStyle];
    [self updateFloatingScrollbars];
}

- (void)setDocumentView:(NSView *)_document_view
{
    if( NSView *const old_doc = m_ObservedDocView ) {
        [NSNotificationCenter.defaultCenter removeObserver:self name:NSViewFrameDidChangeNotification object:old_doc];
        m_ObservedDocView = nil;
    }
    [super setDocumentView:_document_view];
    if( _document_view ) {
        _document_view.postsFrameChangedNotifications = true;
        m_ObservedDocView = _document_view;
        [NSNotificationCenter.defaultCenter addObserver:self
                                               selector:@selector(onScrollGeometryChanged:)
                                                   name:NSViewFrameDidChangeNotification
                                                 object:_document_view];
    }
    [self updateFloatingScrollbars];
}

- (void)viewDidMoveToWindow
{
    [super viewDidMoveToWindow];
    if( self.window != nil ) {
        [self enforceOverlayScrollerStyle];
        [self updateFloatingScrollbars];
    }
}

- (void)tile
{
    [super tile];
    [self updateFloatingScrollbars];
}

- (void)reflectScrolledClipView:(NSClipView *)_clip_view
{
    [super reflectScrolledClipView:_clip_view];
    [self updateFloatingScrollbars];
}

- (void)setFrameSize:(NSSize)_new_size
{
    [super setFrameSize:_new_size];
    [self updateFloatingScrollbars];
}

- (void)onScrollGeometryChanged:(NSNotification *) [[maybe_unused]] _notification
{
    [self updateFloatingScrollbars];
}

- (void)ensureFloatingBarsOnTop
{
    if( !m_VBar || !m_HBar )
        return;
    NSArray<NSView *> *const subs = self.subviews;
    const NSUInteger count = subs.count;
    const bool already_top = count >= 2 && subs[count - 2] == m_VBar && subs[count - 1] == m_HBar;
    if( !already_top ) {
        [self addSubview:m_VBar positioned:NSWindowAbove relativeTo:nil];
        [self addSubview:m_HBar positioned:NSWindowAbove relativeTo:nil];
    }
}

- (void)updateFloatingScrollbars
{
    if( m_UpdatingBars || !m_VBar || !m_HBar )
        return;
    m_UpdatingBars = true;

    NSView *const doc = self.documentView;
    NSClipView *const clip = self.contentView;
    if( !doc || !clip ) {
        m_VBar.hidden = YES;
        m_HBar.hidden = YES;
        m_UpdatingBars = false;
        return;
    }

    const NSEdgeInsets insets = clip.contentInsets;
    const NSRect clip_bounds = clip.bounds;
    const NSRect doc_frame = doc.frame;
    const CGFloat vis_w = std::max<CGFloat>(0.0, clip_bounds.size.width - insets.left - insets.right);
    const CGFloat vis_h = std::max<CGFloat>(0.0, clip_bounds.size.height - insets.top - insets.bottom);
    const CGFloat max_scroll_x = doc_frame.size.width - vis_w;
    const CGFloat max_scroll_y = doc_frame.size.height - vis_h;

    const bool show_v = self.hasVerticalScroller && vis_h > 1.0 && max_scroll_y > 1.0;
    const bool show_h = self.hasHorizontalScroller && vis_w > 1.0 && max_scroll_x > 1.0;

    if( show_v || show_h )
        [self ensureFloatingBarsOnTop];

    const NSRect area = clip.frame;
    const bool self_flipped = self.isFlipped;

    CGFloat header_top = 0.0;
    if( auto tv = nc::objc_cast<NSTableView>(doc) ) {
        if( tv.headerView && !tv.headerView.hidden )
            header_top = tv.headerView.frame.size.height;
    }

    if( show_v ) {
        const CGFloat v_bottom = show_h ? kBarStripThickness : 0.0;
        const CGFloat v_height = std::max<CGFloat>(0.0, area.size.height - header_top - v_bottom);
        const CGFloat v_y = self_flipped ? (area.origin.y + header_top) : (area.origin.y + v_bottom);
        const NSRect v_frame = NSMakeRect(NSMaxX(area) - kBarStripThickness, v_y, kBarStripThickness, v_height);
        if( !NSEqualRects(m_VBar.frame, v_frame) )
            m_VBar.frame = v_frame;

        const bool doc_flipped = doc.isFlipped;
        const CGFloat min_y = doc_flipped ? -insets.top : -insets.bottom;
        const CGFloat raw_frac = std::clamp<CGFloat>((clip_bounds.origin.y - min_y) / max_scroll_y, 0.0, 1.0);
        const CGFloat visual_frac = doc_flipped ? raw_frac : (1.0 - raw_frac);
        const CGFloat proportion = std::clamp<CGFloat>(vis_h / doc_frame.size.height, 0.0, 1.0);
        [m_VBar updateProportion:proportion fraction:visual_frac];
        m_VBar.hidden = NO;
    }
    else {
        m_VBar.hidden = YES;
    }

    if( show_h ) {
        const CGFloat h_right = show_v ? kBarStripThickness : 0.0;
        const CGFloat h_width = std::max<CGFloat>(0.0, area.size.width - h_right);
        const CGFloat h_y = self_flipped ? (NSMaxY(area) - kBarStripThickness) : area.origin.y;
        const NSRect h_frame = NSMakeRect(area.origin.x, h_y, h_width, kBarStripThickness);
        if( !NSEqualRects(m_HBar.frame, h_frame) )
            m_HBar.frame = h_frame;

        const CGFloat min_x = -insets.left;
        const CGFloat visual_frac = std::clamp<CGFloat>((clip_bounds.origin.x - min_x) / max_scroll_x, 0.0, 1.0);
        const CGFloat proportion = std::clamp<CGFloat>(vis_w / doc_frame.size.width, 0.0, 1.0);
        [m_HBar updateProportion:proportion fraction:visual_frac];
        m_HBar.hidden = NO;
    }
    else {
        m_HBar.hidden = YES;
    }

    m_UpdatingBars = false;
}

- (void)scrollToVisualFraction:(CGFloat)_fraction horizontal:(bool)_horizontal
{
    NSView *const doc = self.documentView;
    NSClipView *const clip = self.contentView;
    if( !doc || !clip )
        return;

    const CGFloat clamped = std::clamp<CGFloat>(_fraction, 0.0, 1.0);
    const NSEdgeInsets insets = clip.contentInsets;
    const NSRect clip_bounds = clip.bounds;
    const NSRect doc_frame = doc.frame;
    NSPoint origin = clip_bounds.origin;

    if( _horizontal ) {
        const CGFloat vis_w = std::max<CGFloat>(0.0, clip_bounds.size.width - insets.left - insets.right);
        const CGFloat max_scroll_x = std::max<CGFloat>(0.0, doc_frame.size.width - vis_w);
        origin.x = -insets.left + clamped * max_scroll_x;
    }
    else {
        const CGFloat vis_h = std::max<CGFloat>(0.0, clip_bounds.size.height - insets.top - insets.bottom);
        const CGFloat max_scroll_y = std::max<CGFloat>(0.0, doc_frame.size.height - vis_h);
        const bool doc_flipped = doc.isFlipped;
        const CGFloat min_y = doc_flipped ? -insets.top : -insets.bottom;
        const CGFloat raw_frac = doc_flipped ? clamped : (1.0 - clamped);
        origin.y = min_y + raw_frac * max_scroll_y;
    }

    [clip scrollToPoint:origin];
    [self reflectScrolledClipView:clip];
}

@end

@implementation NCPanelFilenameHoverController {
    NSPanel *m_Panel;
    NSVisualEffectView *m_EffectView;
    NSTextField *m_Label;
    NSTimer *m_ShowTimer;
    id m_EventMonitor;
    __weak NSView *m_AnchorView;
    __weak NSWindow *m_ObservedWindow;
    NSRect m_AnchorRectInView;
    NSString *m_Filename;
    NSFont *m_Font;
    bool m_AlignAbove;
    NSTimeInterval m_LastHiddenTime;
}

static constexpr CGFloat kHoverPadX = 9.0;
static constexpr CGFloat kHoverPadY = 4.0;
static constexpr CGFloat kHoverMaxWidth = 520.0;
static constexpr NSTimeInterval kHoverInitialDelay = 0.26;
static constexpr NSTimeInterval kHoverHandoffDelay = 0.08;
static constexpr NSTimeInterval kHoverHandoffWindow = 0.35;

+ (instancetype)shared
{
    static NCPanelFilenameHoverController *instance = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
      instance = [[NCPanelFilenameHoverController alloc] init];
    });
    return instance;
}

- (instancetype)init
{
    self = [super init];
    if( self ) {
        m_LastHiddenTime = 0.0;
        [NSNotificationCenter.defaultCenter addObserver:self
                                               selector:@selector(hideImmediately)
                                                   name:NSApplicationDidResignActiveNotification
                                                 object:nil];
    }
    return self;
}

- (void)dealloc
{
    [NSNotificationCenter.defaultCenter removeObserver:self];
    [self removeEventMonitor];
    [m_ShowTimer invalidate];
}

- (void)ensurePanelCreated
{
    if( m_Panel )
        return;

    m_Panel = [[NSPanel alloc] initWithContentRect:NSMakeRect(0, 0, 100, 24)
                                         styleMask:(NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel)
                                           backing:NSBackingStoreBuffered
                                             defer:YES];
    m_Panel.opaque = NO;
    m_Panel.backgroundColor = NSColor.clearColor;
    m_Panel.hasShadow = YES;
    m_Panel.ignoresMouseEvents = YES;
    m_Panel.hidesOnDeactivate = YES;
    m_Panel.releasedWhenClosed = NO;
    m_Panel.animationBehavior = NSWindowAnimationBehaviorNone;

    m_EffectView = [[NSVisualEffectView alloc] initWithFrame:m_Panel.contentView.bounds];
    m_EffectView.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    m_EffectView.material = NSVisualEffectMaterialPopover;
    m_EffectView.blendingMode = NSVisualEffectBlendingModeBehindWindow;
    m_EffectView.state = NSVisualEffectStateActive;
    m_EffectView.wantsLayer = YES;
    m_EffectView.layer.cornerRadius = 7.0;
    m_EffectView.layer.masksToBounds = YES;
    m_EffectView.layer.borderWidth = 1.0;

    m_Label = [[NSTextField alloc] initWithFrame:NSZeroRect];
    m_Label.editable = NO;
    m_Label.selectable = NO;
    m_Label.bezeled = NO;
    m_Label.bordered = NO;
    m_Label.drawsBackground = NO;
    m_Label.lineBreakMode = NSLineBreakByCharWrapping;
    m_Label.maximumNumberOfLines = 4;
    m_Label.usesSingleLineMode = NO;
    m_Label.textColor = NSColor.labelColor;
    [m_EffectView addSubview:m_Label];

    m_Panel.contentView = m_EffectView;
}

- (void)installEventMonitorIfNeeded
{
    if( m_EventMonitor )
        return;
    __weak NCPanelFilenameHoverController *weak_self = self;
    const NSEventMask mask = NSEventMaskLeftMouseDown | NSEventMaskRightMouseDown | NSEventMaskOtherMouseDown |
                             NSEventMaskScrollWheel | NSEventMaskKeyDown;
    m_EventMonitor = [NSEvent addLocalMonitorForEventsMatchingMask:mask
                                                           handler:^NSEvent *(NSEvent *_event) {
                                                             [weak_self hideImmediately];
                                                             return _event;
                                                           }];
}

- (void)removeEventMonitor
{
    if( m_EventMonitor ) {
        [NSEvent removeMonitor:m_EventMonitor];
        m_EventMonitor = nil;
    }
}

- (void)observeAnchorWindow:(NSWindow *)_window
{
    if( m_ObservedWindow == _window )
        return;
    [self unobserveAnchorWindow];
    if( !_window )
        return;
    m_ObservedWindow = _window;
    NSNotificationCenter *const nc = NSNotificationCenter.defaultCenter;
    for( NSNotificationName name in @[
             NSWindowDidResignKeyNotification,
             NSWindowWillCloseNotification,
             NSWindowDidMiniaturizeNotification,
             NSWindowDidMoveNotification,
             NSWindowDidResizeNotification,
         ] ) {
        [nc addObserver:self selector:@selector(hideImmediately) name:name object:_window];
    }
}

- (void)unobserveAnchorWindow
{
    if( NSWindow *const win = m_ObservedWindow ) {
        NSNotificationCenter *const nc = NSNotificationCenter.defaultCenter;
        for( NSNotificationName name in @[
                 NSWindowDidResignKeyNotification,
                 NSWindowWillCloseNotification,
                 NSWindowDidMiniaturizeNotification,
                 NSWindowDidMoveNotification,
                 NSWindowDidResizeNotification,
             ] ) {
            [nc removeObserver:self name:name object:win];
        }
        m_ObservedWindow = nil;
    }
}

- (void)scheduleForAnchorView:(NSView *)_anchor_view
                   anchorRect:(NSRect)_anchor_rect_in_view
                     filename:(NSString *)_filename
                         font:(NSFont *)_font
                   alignAbove:(bool)_align_above
{
    if( !_anchor_view || !_filename || _filename.length == 0 || !_font )
        return;
    if( NSEvent.pressedMouseButtons != 0 ) {
        [self hideImmediately];
        return;
    }

    [m_ShowTimer invalidate];
    m_ShowTimer = nil;

    m_AnchorView = _anchor_view;
    m_AnchorRectInView = _anchor_rect_in_view;
    m_Filename = [_filename copy];
    m_Font = _font;
    m_AlignAbove = _align_above;

    [self observeAnchorWindow:_anchor_view.window];
    [self installEventMonitorIfNeeded];

    const bool fast_handoff =
        (m_Panel && m_Panel.isVisible) ||
        (m_LastHiddenTime > 0.0 && (NSProcessInfo.processInfo.systemUptime - m_LastHiddenTime) < kHoverHandoffWindow);
    const NSTimeInterval delay = fast_handoff ? kHoverHandoffDelay : kHoverInitialDelay;

    __weak NCPanelFilenameHoverController *weak_self = self;
    m_ShowTimer = [NSTimer timerWithTimeInterval:delay
                                         repeats:NO
                                           block:^(NSTimer *) {
                                             [weak_self presentScheduledBubble];
                                           }];
    [NSRunLoop.mainRunLoop addTimer:m_ShowTimer forMode:NSDefaultRunLoopMode];
}

- (void)cancelForAnchorView:(NSView *)_anchor_view
{
    if( m_AnchorView == _anchor_view || m_AnchorView == nil ) {
        [self hideImmediately];
    }
}

- (void)hideImmediately
{
    [m_ShowTimer invalidate];
    m_ShowTimer = nil;
    m_AnchorView = nil;
    m_Filename = nil;
    [self unobserveAnchorWindow];
    [self removeEventMonitor];

    if( m_Panel && m_Panel.isVisible ) {
        m_LastHiddenTime = NSProcessInfo.processInfo.systemUptime;
        [m_Panel orderOut:nil];
    }
}

- (void)presentScheduledBubble
{
    m_ShowTimer = nil;

    NSView *const anchor_view = m_AnchorView;
    NSWindow *const anchor_win = anchor_view.window;
    if( !anchor_view || !anchor_win || !anchor_win.isVisible || !anchor_win.isKeyWindow || !NSApp.isActive ||
        NSEvent.pressedMouseButtons != 0 || !m_Filename || m_Filename.length == 0 || !m_Font ) {
        [self hideImmediately];
        return;
    }

    // Confirm pointer is still inside the anchor view so stale timers never pop up after scrolling.
    const NSPoint mouse_in_win = [anchor_win convertPointFromScreen:NSEvent.mouseLocation];
    const NSPoint mouse_in_view = [anchor_view convertPoint:mouse_in_win fromView:nil];
    if( !NSPointInRect(mouse_in_view, anchor_view.bounds) ) {
        [self hideImmediately];
        return;
    }

    [self ensurePanelCreated];

    NSScreen *const screen = anchor_win.screen ?: NSScreen.mainScreen;
    const NSRect visible_frame = screen ? NSInsetRect(screen.visibleFrame, 8.0, 8.0) : NSMakeRect(0, 0, 1440, 900);
    const NSRect win_rect = [anchor_view convertRect:m_AnchorRectInView toView:nil];
    const NSRect screen_anchor = [anchor_win convertRectToScreen:win_rect];

    const CGFloat max_text_w =
        std::max<CGFloat>(120.0, std::min<CGFloat>(kHoverMaxWidth, visible_frame.size.width - 2.0 * kHoverPadX));

    m_Label.font = m_Font;
    m_Label.alignment = m_AlignAbove ? NSTextAlignmentCenter : NSTextAlignmentLeft;
    m_Label.stringValue = m_Filename;

    const NSSize cell_size = [m_Label.cell cellSizeForBounds:NSMakeRect(0.0, 0.0, max_text_w, CGFLOAT_MAX)];
    const CGFloat text_w = std::min<CGFloat>(max_text_w, std::ceil(cell_size.width) + 2.0);
    const CGFloat text_h = std::ceil(cell_size.height);

    const CGFloat bubble_w = text_w + 2.0 * kHoverPadX;
    const CGFloat min_h = m_AlignAbove ? (text_h + 2.0 * kHoverPadY)
                                       : std::max<CGFloat>(screen_anchor.size.height + 2.0, text_h + 2.0 * kHoverPadY);
    const CGFloat bubble_h = std::max<CGFloat>(min_h, text_h + 2.0 * kHoverPadY);

    CGFloat x = m_AlignAbove ? (NSMidX(screen_anchor) - bubble_w * 0.5) : (screen_anchor.origin.x - kHoverPadX);
    CGFloat y = m_AlignAbove ? (NSMaxY(screen_anchor) + 4.0) : (NSMidY(screen_anchor) - bubble_h * 0.5);

    if( x + bubble_w > NSMaxX(visible_frame) )
        x = NSMaxX(visible_frame) - bubble_w;
    if( x < NSMinX(visible_frame) )
        x = NSMinX(visible_frame);
    if( y + bubble_h > NSMaxY(visible_frame) )
        y = NSMaxY(visible_frame) - bubble_h;
    if( y < NSMinY(visible_frame) )
        y = NSMinY(visible_frame);

    const bool is_dark = [anchor_view.effectiveAppearance
                             bestMatchFromAppearancesWithNames:@[NSAppearanceNameAqua, NSAppearanceNameDarkAqua]] ==
                         NSAppearanceNameDarkAqua;
    m_Panel.appearance = anchor_view.effectiveAppearance;
    m_EffectView.layer.borderColor =
        (is_dark ? [NSColor colorWithWhite:1.0 alpha:0.18] : [NSColor colorWithWhite:0.0 alpha:0.12]).CGColor;

    m_Label.frame = NSMakeRect(kHoverPadX, std::floor((bubble_h - text_h) * 0.5), text_w, text_h);

    const bool was_visible = m_Panel.isVisible;
    m_Panel.level = anchor_win.level + 1;
    [m_Panel setFrame:NSMakeRect(std::round(x), std::round(y), std::ceil(bubble_w), std::ceil(bubble_h)) display:YES];

    if( !was_visible ) {
        m_Panel.alphaValue = 0.0;
        [m_Panel orderFront:nil];
        [NSAnimationContext runAnimationGroup:^(NSAnimationContext *_ctx) {
          _ctx.duration = 0.11;
          m_Panel.animator.alphaValue = 1.0;
        }];
    }
    else {
        m_Panel.alphaValue = 1.0;
        [m_Panel orderFront:nil];
    }
}

@end
