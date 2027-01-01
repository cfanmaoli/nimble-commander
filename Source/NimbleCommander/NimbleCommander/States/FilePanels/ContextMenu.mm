// Copyright (C) 2013-2024 Michael Kazakov. Subject to GNU General Public License version 3.
#include "ContextMenu.h"
#include "PanelView.h"
#include "Actions/Compress.h"
#include "Actions/CopyFilePaths.h"
#include "Actions/CopyToPasteboard.h"
#include "Actions/Delete.h"
#include "Actions/Duplicate.h"
#include "Actions/ExecuteInTerminal.h"
#include "Actions/OpenFile.h"
#include "Actions/OpenInTerminal.h"
#include "NCPanelOpenWithMenuDelegate.h"
#include "MainWindowFilePanelState.h"
#include "PanelController.h"
#include "PanelAux.h"
#include "FinderReveal.h"
#include <NimbleCommander/Core/ExternalTerminal.h>
#include <Panel/TagsStorage.h>
#include <Panel/UI/TagsPresentation.h>
#include <Utility/ObjCpp.h>
#include <Utility/StringExtras.h>
#include <VFS/VFS.h>
#include <ankerl/unordered_dense.h>
#include <algorithm>
#include <memory>
#include <pstld/pstld.h>
#include <ranges>

// TODO: remove this global dependency
#include <NimbleCommander/Bootstrap/AppDelegate.h>

#include <NimbleCommander/Core/AnyHolder.h>

using namespace nc::panel;

// The context menu can be released as soon as the selected action returns, while the sharing
// picker may still be on screen. Keep the active picker alive only until it finishes or is
// replaced by a later share request.
@interface NCActiveSharePickerDelegate : NSObject <NSSharingServicePickerDelegate>
@end

static NSSharingServicePicker *g_ActiveSharePicker = nil;
static NCActiveSharePickerDelegate *g_ActiveSharePickerDelegate = nil;

@implementation NCActiveSharePickerDelegate

- (void)sharingServicePicker:(NSSharingServicePicker *)_picker
     didChooseSharingService:(NSSharingService *) [[maybe_unused]] _service
{
    if( g_ActiveSharePicker == _picker ) {
        g_ActiveSharePicker.delegate = nil;
        g_ActiveSharePicker = nil;
    }
}

@end

static constexpr size_t g_MaxShareItems = 200;

static bool AllItemsAreNativeFS(const std::vector<VFSListingItem> &_items)
{
    if( _items.empty() )
        return false;
    const auto &first_listing = _items.front().Listing();
    if( first_listing->HasCommonHost() &&
        std::ranges::all_of(_items, [&](const VFSListingItem &_i) { return _i.Listing() == first_listing; }) ) {
        return first_listing->Host()->IsNativeFS();
    }
    return std::ranges::all_of(_items, [](const auto &_i) { return _i.Host()->IsNativeFS(); });
}

@implementation NCPanelContextMenu {
    std::shared_ptr<std::vector<VFSListingItem>> m_Items;
    bool m_AllAreNative;
    PanelController *m_Panel;
    NCPanelOpenWithMenuDelegate *m_OpenWithDelegate;
    std::unique_ptr<actions::PanelAction> m_CopyAction;
    std::unique_ptr<actions::PanelAction> m_CopyPathnameAction;
    std::unique_ptr<actions::PanelAction> m_MoveToTrashAction;
    std::unique_ptr<actions::PanelAction> m_PutBackAction;
    std::unique_ptr<actions::PanelAction> m_DeletePermanentlyAction;
    std::unique_ptr<actions::PanelAction> m_DuplicateAction;
    std::unique_ptr<actions::PanelAction> m_CompressHereAction;
    std::unique_ptr<actions::PanelAction> m_CompressToOppositeAction;
    std::unique_ptr<actions::PanelAction> m_OpenFileAction;
}

- (instancetype)initWithItems:(std::vector<VFSListingItem>)_items
                      ofPanel:(PanelController *)_panel
               withFileOpener:(nc::panel::FileOpener &)_file_opener
                    withUTIDB:(const nc::utility::UTIDB &)_uti_db
{
    if( _items.empty() )
        throw std::invalid_argument("NCPanelContextMenu.initWithData - there's no items");
    self = [super init];
    if( self ) {
        m_Panel = _panel;
        m_Items = std::make_shared<std::vector<VFSListingItem>>(std::move(_items));
        m_AllAreNative = AllItemsAreNativeFS(*m_Items);

        self.delegate = self;
        self.minimumWidth = 230; // hardcoding is bad!
        // Only expose macOS Services plug-ins for a single file or folder; multi-selection menus
        // skip plug-ins so AppKit never stalls serializing thousands of URLs over pasteboard XPC.
        self.allowsContextMenuPlugIns = (m_Items->size() == 1);
        auto &global_config = NCAppDelegate.me.globalConfig;

        m_CopyAction = std::make_unique<actions::context::CopyToPasteboard>(*m_Items);
        m_CopyPathnameAction = std::make_unique<actions::context::CopyPathname>(*m_Items);
        m_MoveToTrashAction = std::make_unique<actions::context::MoveToTrash>(*m_Items);
        m_PutBackAction = std::make_unique<actions::PutBack>();
        m_DeletePermanentlyAction = std::make_unique<actions::context::DeletePermanently>(*m_Items);
        m_DuplicateAction = std::make_unique<actions::context::Duplicate>(global_config, *m_Items);
        m_CompressHereAction = std::make_unique<actions::context::CompressHere>(global_config, *m_Items);
        m_CompressToOppositeAction = std::make_unique<actions::context::CompressToOpposite>(global_config, *m_Items);
        m_OpenFileAction = std::make_unique<actions::context::OpenFileWithDefaultHandler>(*m_Items, _file_opener);
        m_OpenWithDelegate = [[NCPanelOpenWithMenuDelegate alloc] initWithFileOpener:_file_opener utiDB:_uti_db];
        [m_OpenWithDelegate setSharedContextSource:m_Items];
        m_OpenWithDelegate.target = m_Panel;

        [self doStuffing];
    }
    return self;
}

- (void)menuDidClose:(NSMenu *)menu
{
    [m_Panel contextMenuDidClose:menu];
}

- (void)doStuffing
{
    const auto &items = *m_Items;
    const bool is_parent = items.size() == 1 && items.front().IsDotDot();
    //////////////////////////////////////////////////////////////////////
    // regular Open item
    if( !is_parent ) {
        const auto open_item = [NSMenuItem new];
        open_item.title = NSLocalizedStringFromTable(
            @"Open", @"FilePanelsContextMenu", "Menu item title for opening a file by default, for English is 'Open'");
        open_item.target = self;
        open_item.action = @selector(OnRegularOpen:);
        [self addItem:open_item];

        if( items.size() == 1 && actions::ExecuteInTerminal::CanExecute(items.front()) ) {
            NSMenuItem *const exec_item = [NSMenuItem new];
            exec_item.title = NSLocalizedStringFromTable(
                @"Execute in Terminal",
                @"FilePanelsContextMenu",
                "Menu item title for running an executable script or binary in the built-in terminal");
            exec_item.target = self;
            exec_item.action = @selector(OnExecuteInTerminal:);
            [self addItem:exec_item];
        }
    }

    //////////////////////////////////////////////////////////////////////
    // Open With... stuff
    {
        NSMenu *openwith_submenu = [NSMenu new];
        openwith_submenu.identifier = NCPanelOpenWithMenuDelegate.regularMenuIdentifier;
        openwith_submenu.delegate = m_OpenWithDelegate;
        [m_OpenWithDelegate addManagedMenu:openwith_submenu];

        NSMenuItem *openwith = [NSMenuItem new];
        openwith.title =
            NSLocalizedStringFromTable(@"Open With",
                                       @"FilePanelsContextMenu",
                                       "Submenu title to choose app to open with, for English is 'Open With'");
        openwith.submenu = openwith_submenu;
        openwith.keyEquivalent = @"";
        [self addItem:openwith];

        if( !is_parent ) {
            NSMenu *always_openwith_submenu = [NSMenu new];
            always_openwith_submenu.identifier = NCPanelOpenWithMenuDelegate.alwaysOpenWithMenuIdentifier;
            always_openwith_submenu.delegate = m_OpenWithDelegate;
            [m_OpenWithDelegate addManagedMenu:always_openwith_submenu];

            NSMenuItem *always_openwith = [NSMenuItem new];
            always_openwith.title = NSLocalizedStringFromTable(
                @"Always Open With",
                @"FilePanelsContextMenu",
                "Submenu title to choose app to always open with, for English is 'Always Open With'");
            always_openwith.submenu = always_openwith_submenu;
            always_openwith.alternate = true;
            always_openwith.keyEquivalent = @"";
            always_openwith.keyEquivalentModifierMask = NSEventModifierFlagOption;
            [self addItem:always_openwith];
        }

        if( m_AllAreNative ) {
            const bool can_reveal = CanRevealInFinder(items);
            NSMenuItem *const reveal = [[NSMenuItem alloc]
                initWithTitle:NSLocalizedString(@"Reveal in Finder", "Reveal selected items in Finder")
                       action:@selector(OnRevealInFinder:)
                keyEquivalent:@""];
            reveal.target = self;
            reveal.enabled = can_reveal;
            if( can_reveal || items.size() > kMaxRevealInFinderItems )
                [self addItem:reveal];

            if( !is_parent ) {
                if( items.size() == 1 && actions::OpenInTerminal::CanOpenItemInTerminal(items.front()) ) {
                    NSMenuItem *const open_term = [[NSMenuItem alloc]
                        initWithTitle:nc::core::OpenInExternalTerminalMenuTitle(NCAppDelegate.me.globalConfig)
                               action:@selector(OnOpenInTerminal:)
                        keyEquivalent:@""];
                    open_term.target = self;
                    [self addItem:open_term];
                }

                NSMenuItem *const collect = [[NSMenuItem alloc]
                    initWithTitle:NSLocalizedStringFromTable(@"Add to File Collector",
                                                             @"FilePanelsContextMenu",
                                                             "Menu item title to add selected items to File Collector")
                           action:@selector(OnAddToFileCollector:)
                    keyEquivalent:@""];
                collect.target = self;
                [self addItem:collect];
            }
        }

        if( is_parent )
            return;
        [self addItem:NSMenuItem.separatorItem];
    }

    //////////////////////////////////////////////////////////////////////
    // Put Back / Move to Trash / Delete Permanently stuff
    const auto put_back_item = [NSMenuItem new];
    put_back_item.title = NSLocalizedStringFromTable(
        @"Put Back", @"FilePanelsContextMenu", "Menu item title to restore an item from the trash");
    put_back_item.target = self;
    put_back_item.action = @selector(OnPutBack:);
    put_back_item.hidden = !m_PutBackAction->Predicate(m_Panel);
    put_back_item.keyEquivalent = @"";
    [self addItem:put_back_item];

    const auto trash_item = [NSMenuItem new];
    trash_item.title = NSLocalizedStringFromTable(
        @"Move to Trash", @"FilePanelsContextMenu", "Menu item title to move to trash, for English is 'Move to Trash'");
    trash_item.target = self;
    trash_item.action = @selector(OnMoveToTrash:);
    trash_item.hidden = !m_MoveToTrashAction->Predicate(m_Panel);
    trash_item.keyEquivalent = @"";
    [self addItem:trash_item];

    const auto delete_item = [NSMenuItem new];
    delete_item.title =
        NSLocalizedStringFromTable(@"Delete Permanently",
                                   @"FilePanelsContextMenu",
                                   "Menu item title to delete file, for English is 'Delete Permanently'");
    delete_item.target = self;
    delete_item.action = @selector(OnDeletePermanently:);
    delete_item.alternate = !trash_item.hidden;
    delete_item.keyEquivalent = @"";
    delete_item.keyEquivalentModifierMask = trash_item.hidden ? 0 : NSEventModifierFlagOption;

    // The Option-key alternate bypasses the Trash; highlight that destructive action in red.
    const auto delete_title = [[NSMutableAttributedString alloc] initWithString:delete_item.title];
    [delete_title addAttribute:NSForegroundColorAttributeName
                         value:NSColor.systemRedColor
                         range:NSMakeRange(0, delete_title.length)];
    delete_item.attributedTitle = delete_title;

    [self addItem:delete_item];

    [self addItem:NSMenuItem.separatorItem];

    //////////////////////////////////////////////////////////////////////
    // Compression stuff
    const auto compress_here_item = [NSMenuItem new];
    compress_here_item.title =
        NSLocalizedStringFromTable(@"Compress", @"FilePanelsContextMenu", "Compress some items here");
    compress_here_item.target = self;
    compress_here_item.action = @selector(OnCompressToCurrentPanel:);
    compress_here_item.keyEquivalent = @"";
    [self addItem:compress_here_item];

    const auto compress_in_opposite_item = [NSMenuItem new];
    compress_in_opposite_item.title =
        NSLocalizedStringFromTable(@"Compress in Opposite Panel", @"FilePanelsContextMenu", "Compress some items");
    compress_in_opposite_item.target = self;
    compress_in_opposite_item.action = @selector(OnCompressToOppositePanel:);
    compress_in_opposite_item.keyEquivalent = @"";
    compress_in_opposite_item.alternate = YES;
    compress_in_opposite_item.keyEquivalentModifierMask = NSEventModifierFlagOption;
    [self addItem:compress_in_opposite_item];

    //////////////////////////////////////////////////////////////////////
    // Duplicate stuff
    const auto duplicate_item = [NSMenuItem new];
    duplicate_item.title = NSLocalizedStringFromTable(@"Duplicate", @"FilePanelsContextMenu", "Duplicate an item");
    duplicate_item.target = self;
    duplicate_item.action = @selector(OnDuplicateItem:);
    [self addItem:duplicate_item];

    //////////////////////////////////////////////////////////////////////
    // Share stuff
    {
        const bool eligible = m_AllAreNative && items.size() <= g_MaxShareItems;
        NSMenuItem *const share_item = [[NSMenuItem alloc]
            initWithTitle:NSLocalizedStringFromTable(@"Share", @"FilePanelsContextMenu", "Share submenu title")
                   action:@selector(OnShare:)
            keyEquivalent:@""];
        share_item.target = self;
        share_item.enabled = eligible;
        [self addItem:share_item];
    }

    [self addItem:NSMenuItem.separatorItem];

    //////////////////////////////////////////////////////////////////////
    // Tags stuff
    if( m_AllAreNative && NCAppDelegate.me.globalConfig.GetBool("filePanel.FinderTags.enable") ) {
        std::vector<nc::utility::Tags::Tag> all_tags = NCAppDelegate.me.tagsStorage.Get();
        std::vector<size_t> tag_counts(all_tags.size(), 0);
        // Cache resolved slot per interned (label_ptr, color) so 20k items only resolve each
        // distinct tag once instead of O(N * M) nested MatchesTag scans.
        struct TagKey {
            const std::string *label;
            uint8_t color;
            bool operator==(const TagKey &) const noexcept = default;
        };
        struct TagKeyHash {
            size_t operator()(const TagKey &_k) const noexcept
            {
                return std::hash<const void *>{}(_k.label) ^ (static_cast<size_t>(_k.color) * 0x9e3779b97f4a7c15ULL);
            }
        };
        ankerl::unordered_dense::map<TagKey, size_t, TagKeyHash> slot_cache;
        slot_cache.reserve(all_tags.size() * 2);
        for( size_t i = 0; i < all_tags.size(); ++i ) {
            slot_cache.emplace(
                TagKey{.label = &all_tags[i].Label(), .color = static_cast<uint8_t>(all_tags[i].Color())}, i);
        }

        auto resolve_slot = [&](const nc::utility::Tags::Tag &_tag) -> size_t {
            const TagKey key{.label = &_tag.Label(), .color = static_cast<uint8_t>(_tag.Color())};
            if( const auto it = slot_cache.find(key); it != slot_cache.end() )
                return it->second;
            for( size_t i = 0; i < all_tags.size(); ++i ) {
                if( nc::utility::Tags::MatchesTag(all_tags[i], _tag) ) {
                    slot_cache.emplace(key, i);
                    return i;
                }
            }
            const size_t idx = all_tags.size();
            all_tags.push_back(_tag);
            tag_counts.push_back(0);
            slot_cache.emplace(key, idx);
            return idx;
        };

        std::vector<size_t> item_slots;
        for( const VFSListingItem &_item : items ) {
            const auto item_tags = _item.Tags();
            if( item_tags.empty() )
                continue;
            item_slots.clear();
            for( const auto &item_tag : item_tags ) {
                const size_t slot = resolve_slot(item_tag);
                if( std::ranges::find(item_slots, slot) == item_slots.end() ) {
                    item_slots.push_back(slot);
                    ++tag_counts[slot];
                }
            }
        }

        const auto tags_submenu = [NSMenu new];
        for( size_t i = 0; i < all_tags.size(); ++i ) {
            const auto &tag = all_tags[i];
            const size_t count = tag_counts[i];
            NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:[NSString stringWithUTF8StdString:tag.Label()]
                                                          action:@selector(onTagItem:)
                                                   keyEquivalent:@""];
            item.image = TagsMenuDisplay::Images().at(std::to_underlying(tag.Color()));
            if( count == 0 )
                item.state = NSControlStateValueOff;
            else if( count == items.size() )
                item.state = NSControlStateValueOn;
            else
                item.state = NSControlStateValueMixed;
            item.representedObject = [[AnyHolder alloc] initWithAny:tag];
            item.target = self;
            [tags_submenu addItem:item];
        }

        const auto tags_menuitem = [NSMenuItem new];
        tags_menuitem.title = NSLocalizedStringFromTable(@"Tags", @"FilePanelsContextMenu", "Tags submenu title");
        tags_menuitem.submenu = tags_submenu;
        tags_menuitem.enabled = tags_submenu.numberOfItems > 0;
        [self addItem:tags_menuitem];
        [self addItem:NSMenuItem.separatorItem];
    }

    //////////////////////////////////////////////////////////////////////
    // Copy element for native FS. simply copies selected items' paths
    {
        NSMenuItem *item = [NSMenuItem new];
        item.target = self;
        item.action = @selector(OnCopyPaths:);
        [self addItem:item];

        item = [NSMenuItem new];
        item.target = self;
        item.action = @selector(OnCopyPathname:);
        item.alternate = true;
        item.keyEquivalent = @"";
        item.keyEquivalentModifierMask = NSEventModifierFlagOption;
        [self addItem:item];
    }

    [self addItem:NSMenuItem.separatorItem];
}

- (BOOL)validateMenuItem:(NSMenuItem *)item
{
    if( item.action == @selector(OnRevealInFinder:) )
        return m_AllAreNative && m_Items->size() <= kMaxRevealInFinderItems && CanRevealInFinder(*m_Items);
    if( item.action == @selector(OnOpenInTerminal:) )
        return m_AllAreNative && m_Items->size() == 1 &&
               actions::OpenInTerminal::CanOpenItemInTerminal(m_Items->front());
    if( item.action == @selector(OnAddToFileCollector:) )
        return m_AllAreNative;
    if( item.action == @selector(OnShare:) )
        return m_AllAreNative && m_Items->size() <= g_MaxShareItems;
    if( item.action == @selector(OnCopyPaths:) )
        return m_CopyAction->ValidateMenuItem(m_Panel, item);
    if( item.action == @selector(OnCopyPathname:) )
        return m_CopyPathnameAction->ValidateMenuItem(m_Panel, item);
    if( item.action == @selector(OnMoveToTrash:) )
        return m_MoveToTrashAction->ValidateMenuItem(m_Panel, item);
    if( item.action == @selector(OnPutBack:) )
        return m_PutBackAction->ValidateMenuItem(m_Panel, item);
    if( item.action == @selector(OnDeletePermanently:) )
        return m_DeletePermanentlyAction->ValidateMenuItem(m_Panel, item);
    if( item.action == @selector(OnDuplicateItem:) )
        return m_DuplicateAction->ValidateMenuItem(m_Panel, item);
    if( item.action == @selector(OnCompressToCurrentPanel:) )
        return m_CompressHereAction->ValidateMenuItem(m_Panel, item);
    if( item.action == @selector(OnCompressToOppositePanel:) )
        return m_CompressToOppositeAction->ValidateMenuItem(m_Panel, item);
    if( item.action == @selector(OnRegularOpen:) )
        return m_OpenFileAction->ValidateMenuItem(m_Panel, item);

    return true;
}

- (void)OnRegularOpen:(id)sender
{
    m_OpenFileAction->Perform(m_Panel, sender);
}

- (void)OnExecuteInTerminal:(id) [[maybe_unused]] sender
{
    if( m_Items->size() == 1 )
        actions::ExecuteInTerminal::PerformForItem(m_Items->front(), m_Panel);
}

- (void)OnRevealInFinder:(id) [[maybe_unused]] _sender
{
    RevealInFinder(*m_Items);
}

- (void)OnOpenInTerminal:(id) [[maybe_unused]] _sender
{
    if( m_Items->size() == 1 && actions::OpenInTerminal::CanOpenItemInTerminal(m_Items->front()) ) {
        nc::core::OpenDirectoryInExternalTerminal(
            m_Items->front().Path(), NCAppDelegate.me.globalConfig, m_Panel.window);
    }
}

- (void)OnAddToFileCollector:(id) [[maybe_unused]] _sender
{
    [m_Panel.state addItemsToFileCollector:*m_Items fromPanel:m_Panel];
}

- (void)OnMoveToTrash:(id)sender
{
    m_MoveToTrashAction->Perform(m_Panel, sender);
}

- (void)OnPutBack:(id)sender
{
    m_PutBackAction->Perform(m_Panel, sender);
}

- (void)OnDeletePermanently:(id)sender
{
    m_DeletePermanentlyAction->Perform(m_Panel, sender);
}

- (void)OnCopyPaths:(id)sender
{
    m_CopyAction->Perform(m_Panel, sender);
}

- (void)OnCopyPathname:(id)sender
{
    m_CopyPathnameAction->Perform(m_Panel, sender);
}

- (void)OnCompressToOppositePanel:(id)sender
{
    m_CompressToOppositeAction->Perform(m_Panel, sender);
}

- (void)OnCompressToCurrentPanel:(id)sender
{
    m_CompressHereAction->Perform(m_Panel, sender);
}

- (void)OnShare:(id) [[maybe_unused]] sender
{
    if( !m_AllAreNative || m_Items->size() > g_MaxShareItems )
        return;

    NSMutableArray<NSURL *> *const urls = [NSMutableArray arrayWithCapacity:m_Items->size()];
    for( const auto &item : *m_Items ) {
        const std::string path = item.Path();
        if( NSURL *const url = [NSURL fileURLWithFileSystemRepresentation:path.c_str()
                                                              isDirectory:item.IsDir()
                                                            relativeToURL:nil] ) {
            [urls addObject:url];
        }
    }
    if( urls.count == 0 )
        return;

    NSView *const target_view = m_Panel.view;
    if( target_view == nil )
        return;

    NSRect anchor = target_view.bounds;
    anchor.origin.x = NSMidX(anchor);
    anchor.origin.y = NSMidY(anchor);
    anchor.size = NSMakeSize(1, 1);
    if( const auto item_frame = [m_Panel.view frameOfItemAtSortPos:m_Panel.view.curpos] )
        anchor = *item_frame;

    // Defer showing the picker to the next runloop turn so it does not present synchronously
    // inside the closing NSMenu tracking callback.
    __weak NSView *const weak_view = target_view;
    dispatch_to_main_queue([urls, anchor, weak_view] {
        NSView *const view = weak_view;
        if( view == nil || view.window == nil )
            return;
        if( g_ActiveSharePickerDelegate == nil )
            g_ActiveSharePickerDelegate = [NCActiveSharePickerDelegate new];
        NSSharingServicePicker *const picker = [[NSSharingServicePicker alloc] initWithItems:urls];
        picker.delegate = g_ActiveSharePickerDelegate;
        g_ActiveSharePicker = picker;
        [picker showRelativeToRect:anchor ofView:view preferredEdge:NSMinYEdge];
    });
}

- (void)OnDuplicateItem:(id)sender
{
    m_DuplicateAction->Perform(m_Panel, sender);
}

- (void)onTagItem:(id)_sender
{
    // TODO: somehow move this action code into actual actions
    NSMenuItem *it = nc::objc_cast<NSMenuItem>(_sender);
    if( !it )
        return;
    const auto tag = std::any_cast<nc::utility::Tags::Tag>(nc::objc_cast<AnyHolder>(it.representedObject).any);
    const auto state = it.state;
    dispatch_to_background([tag, state, items = m_Items] {
        pstld::for_each(items->begin(), items->end(), [&](const VFSListingItem &_item) {
            if( state == NSControlStateValueOn )
                nc::utility::Tags::RemoveMatchingTag(_item.Path(), tag);
            else
                nc::utility::Tags::AddTag(_item.Path(), tag);
        });
    });
}

- (std::span<VFSListingItem>)items
{
    return *m_Items;
}

@end
