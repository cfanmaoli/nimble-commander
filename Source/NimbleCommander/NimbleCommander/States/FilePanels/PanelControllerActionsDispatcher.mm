// Copyright (C) 2018-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "PanelControllerActionsDispatcher.h"
#include <Utility/ActionsShortcutsManager.h>
#include <NimbleCommander/Core/Alert.h>
#include <Utility/NSMenu+Hierarchical.h>
#include "PanelController.h"
#include "PanelView.h"
#include <Panel/PanelData.h>
#include "MainWindowFilePanelState.h"
#include "Helpers/Pasteboard.h"
#include "Views/QuickLookVFSBridge.h"
#include "Actions/GoToFolder.h"
#include "Actions/OpenFile.h"
#include "Actions/Enter.h"
#include <NimbleCommander/Bootstrap/Config.h>
#include <VFS/VFS.h>
#include <Utility/StringExtras.h>
#include <iostream>

static const auto g_ConfigSpaceCalculatesFolderSize = "filePanel.general.spaceCalculatesFolderSize";

using namespace nc::core;
using namespace nc::panel;
namespace nc::panel {

static const actions::PanelAction *ActionBySel(SEL _sel, const PanelActionsMap &_map) noexcept;
static void Perform(SEL _sel, const PanelActionsMap &_map, PanelController *_target, id _sender);

} // namespace nc::panel

@implementation NCPanelControllerActionsDispatcher {
    __unsafe_unretained PanelController *m_PC;
    const nc::panel::PanelActionsMap *m_AM;
    const nc::utility::ActionsShortcutsManager *m_ActionsShortcutsManager;
}

- (instancetype)initWithController:(PanelController *)_controller
                        actionsMap:(const nc::panel::PanelActionsMap &)_actions_map
           actionsShortcutsManager:(const nc::utility::ActionsShortcutsManager &)_actions_shortcuts_manager
{
    self = [super init];
    if( self ) {
        m_PC = _controller;
        m_AM = &_actions_map;
        m_ActionsShortcutsManager = &_actions_shortcuts_manager;
    }
    return self;
}

- (int)bidForHandlingKeyDown:(NSEvent *)_event forPanelView:(PanelView *)_panel_view
{
    return [self bidForHandlingKeyDown:_event forPanelView:_panel_view andHandle:false];
}

- (void)handleKeyDown:(NSEvent *)_event forPanelView:(PanelView *)_panel_view
{
    [self bidForHandlingKeyDown:_event forPanelView:_panel_view andHandle:true];
}

- (int)bidForHandlingKeyDown:(NSEvent *)_event
                forPanelView:(PanelView *) [[maybe_unused]] _panel_view
                   andHandle:(bool)_handle
{
    struct Tags {
        int file_enter = -1;
        int file_open = -1;
        int go_root = -1;
        int go_home = -1;
        int show_preview = -1;
        int go_into_folder = -1;
        int go_into_enclosing_folder = -1;
        int show_context_menu = -1;
        int open_with_palette = -1;
    };
    static const Tags tags = [&] {
        Tags t;
        t.file_enter = m_ActionsShortcutsManager->TagFromAction("menu.file.enter").value();
        t.file_open = m_ActionsShortcutsManager->TagFromAction("menu.file.open").value();
        t.go_root = m_ActionsShortcutsManager->TagFromAction("panel.go_root").value();
        t.go_home = m_ActionsShortcutsManager->TagFromAction("panel.go_home").value();
        t.show_preview = m_ActionsShortcutsManager->TagFromAction("panel.show_preview").value();
        t.go_into_folder = m_ActionsShortcutsManager->TagFromAction("panel.go_into_folder").value();
        t.go_into_enclosing_folder = m_ActionsShortcutsManager->TagFromAction("panel.go_into_enclosing_folder").value();
        t.show_context_menu = m_ActionsShortcutsManager->TagFromAction("panel.show_context_menu").value();
        t.open_with_palette = m_ActionsShortcutsManager->TagFromAction("panel.open_with_palette").value();
        return t;
    }();

    const nc::utility::ActionShortcut shortcut{nc::utility::ActionShortcut::EventData(_event)};
    const std::optional<int> event_action_tag = m_ActionsShortcutsManager->FirstOfActionTagsFromShortcut(
        {reinterpret_cast<const int *>(&tags), sizeof(tags) / sizeof(int)}, shortcut);

    if( event_action_tag == tags.open_with_palette ) {
        if( ![self validateActionBySelector:@selector(onOpenFileWithAppPicker:)] )
            return view::BiddingPriority::Skip;
        if( _handle )
            [self onOpenFileWithAppPicker:self];
        // Let quick search, Quick Look and loading cancellation handle plain Escape first.
        return shortcut == nc::utility::ActionShortcut{"\x1b"} ? view::BiddingPriority::Low
                                                               : view::BiddingPriority::High;
    }

    if( event_action_tag == tags.show_preview ) {
        // Space toggles the unified preview (opposite-panel overlay or floating window per config), which routes
        // through Internal Viewer (Text/Hex/Archive/QuickLook) and shows brief info for ordinary folders.
        if( [self showPreviewShouldCalculateFolderSize] ) {
            if( _handle ) {
                if( m_PC.data.Stats().selected_entries_amount > 0 ) {
                    [self OnCalculateSizes:self];
                    if( [m_PC.state quickLookForPanel:m_PC make:true] )
                        [m_PC updateAttachedQuickLook];
                }
                else if( [m_PC.state quickLookForPanel:m_PC make:true] ) {
                    [m_PC calculateSizeForPreviewedItem:m_PC.view.item debounce:false force:true];
                    [m_PC updateAttachedQuickLook];
                }
                else {
                    [self OnCalculateSizes:self];
                }
            }
            return view::BiddingPriority::High;
        }
        if( !m_PC.view.item )
            return view::BiddingPriority::Skip;
        if( _handle ) {
            if( [m_PC.state quickLookForPanel:m_PC make:false] != nil ) {
                [m_PC.state closeAttachedUI:m_PC];
            }
            else if( [m_PC.state quickLookForPanel:m_PC make:true] != nil ) {
                [m_PC updateAttachedQuickLook];
            }
        }
        return view::BiddingPriority::High;
    }

    if( event_action_tag == tags.go_home ) {
        if( _handle ) {
            static int tag = m_ActionsShortcutsManager->TagFromAction("menu.go.home").value();
            [[NSApp menu] performActionForItemWithTagHierarchical:tag];
        }
        return view::BiddingPriority::High;
    }

    if( event_action_tag == tags.go_root ) {
        if( _handle ) {
            static int tag = m_ActionsShortcutsManager->TagFromAction("menu.go.root").value();
            [[NSApp menu] performActionForItemWithTagHierarchical:tag];
        }
        return view::BiddingPriority::High;
    }

    if( event_action_tag == tags.go_into_folder ) {
        if( _handle ) {
            static int tag = m_ActionsShortcutsManager->TagFromAction("menu.go.into_folder").value();
            [[NSApp menu] performActionForItemWithTagHierarchical:tag];
        }
        return view::BiddingPriority::High;
    }

    if( event_action_tag == tags.go_into_enclosing_folder ) {
        if( _handle ) {
            static int tag = m_ActionsShortcutsManager->TagFromAction("menu.go.enclosing_folder").value();
            [[NSApp menu] performActionForItemWithTagHierarchical:tag];
        }
        return view::BiddingPriority::High;
    }

    if( event_action_tag == tags.file_enter ) {
        if( _handle ) {
            // we keep it here to avoid blinking on menu item
            [self OnOpen:nil];
        }
        return view::BiddingPriority::High;
    }

    if( event_action_tag == tags.file_open ) {
        if( _handle ) {
            [self executeBySelectorIfValidOrBeep:@selector(OnOpenNatively:) withSender:self];
        }
        return view::BiddingPriority::High;
    }

    if( event_action_tag == tags.show_context_menu ) {
        if( _handle ) {
            [self executeBySelectorIfValidOrBeep:@selector(onShowContextMenu:) withSender:self];
        }
        return view::BiddingPriority::High;
    }

    return view::BiddingPriority::Skip;
}

- (BOOL)validateMenuItem:(NSMenuItem *)item
{
    if( m_PC.view.isFieldEditorActive && item.action != @selector(OnRenameFileInPlace:) )
        return false;

    try {
        if( const auto action = ActionBySel(item.action, *m_AM) )
            return action->ValidateMenuItem(m_PC, item);
        return true;
    } catch( const std::exception &e ) {
        std::cerr << "validateMenuItem has caught an exception: " << e.what() << '\n';
    } catch( ... ) {
        std::cerr << "validateMenuItem has caught an unknown exception!" << '\n';
    }
    return false;
}

- (bool)validateActionBySelector:(SEL)_selector
{
    if( const auto action = ActionBySel(_selector, *m_AM) ) {
        try {
            return action->Predicate(m_PC);
        } catch( const std::exception &e ) {
            std::cerr << "validateActionBySelector has caught an exception: " << e.what() << '\n';
        } catch( ... ) {
            std::cerr << "validateActionBySelector has caught an unknown exception!" << '\n';
        }
        return false;
    }
    return false;
}

- (void)executeBySelectorIfValidOrBeep:(SEL)_selector withSender:(id)_sender
{
    const auto is_valid = [self validateActionBySelector:_selector];
    if( is_valid )
        Perform(_selector, *m_AM, m_PC, _sender);
    else
        NSBeep();
}

- (id)validRequestorForSendType:(NSString *)sendType returnType:(NSString *)returnType
{
    if( [sendType isEqualToString:NSPasteboardTypeFileURL] ) {
        // Expose macOS Services only for a single file/folder so opening context menus on large
        // multi-selections does not synchronously serialize thousands of URLs over pasteboard XPC.
        if( m_PC.data.Stats().selected_entries_amount > 1 )
            return nil;
        return self;
    }

    return [super validRequestorForSendType:sendType returnType:returnType];
}

- (BOOL)writeSelectionToPasteboard:(NSPasteboard *)pboard types:(NSArray *)types
{
    if( [types containsObject:NSPasteboardTypeFileURL] )
        return PasteboardSupport::WriteURLSPBoard(m_PC.selectedEntriesOrFocusedEntry, pboard);
    return false;
}

#define PERFORM Perform(_cmd, *m_AM, m_PC, sender)

- (IBAction)OnBriefSystemOverviewCommand:(id)sender
{
    PERFORM;
}
- (IBAction)OnRefreshPanel:(id)sender
{
    PERFORM;
}
- (IBAction)OnFileInternalBigViewCommand:(id)sender
{
    PERFORM;
}
- (IBAction)OnOpen:(id)sender
{
    PERFORM;
}
- (IBAction)OnGoIntoDirectory:(id)sender
{
    PERFORM;
}
- (IBAction)OnGoToUpperDirectory:(id)sender
{
    PERFORM;
}
- (IBAction)OnOpenNatively:(id)sender
{
    PERFORM;
}
- (IBAction)onExecuteInTerminal:(id)sender
{
    PERFORM;
}
- (IBAction)onOpenInTerminal:(id)sender
{
    PERFORM;
}
- (IBAction)onOpenFileWithAppPicker:(id)sender
{
    PERFORM;
}
- (IBAction)onOpenFileWith:(id)sender
{
    PERFORM;
}
- (IBAction)onAlwaysOpenFileWith:(id)sender
{
    PERFORM;
}
- (IBAction)onCompressItems:(id)sender
{
    PERFORM;
}
- (IBAction)onCompressItemsHere:(id)sender
{
    PERFORM;
}
- (IBAction)OnDuplicate:(id)sender
{
    PERFORM;
}
- (IBAction)OnGoBack:(id)sender
{
    PERFORM;
}
- (IBAction)OnGoForward:(id)sender
{
    PERFORM;
}
- (IBAction)OnGoToFavoriteLocation:(id)sender
{
    PERFORM;
}
- (IBAction)OnDeleteCommand:(id)sender
{
    PERFORM;
}
- (IBAction)OnDeletePermanentlyCommand:(id)sender
{
    PERFORM;
}
- (IBAction)OnMoveToTrash:(id)sender
{
    PERFORM;
}
- (IBAction)OnGoToTrash:(id)sender
{
    PERFORM;
}
- (IBAction)OnPutBack:(id)sender
{
    PERFORM;
}
- (IBAction)OnGoToSavedConnectionItem:(id)sender
{
    PERFORM;
}
- (IBAction)OnGoToFTP:(id)sender
{
    PERFORM;
}
- (IBAction)OnGoToSFTP:(id)sender
{
    PERFORM;
}
- (IBAction)onGoToWebDAV:(id)sender
{
    PERFORM;
}
- (IBAction)OnGoToNetworkShare:(id)sender
{
    PERFORM;
}
- (IBAction)OnConnectToNetworkServer:(id)sender
{
    PERFORM;
}
- (IBAction)copy:(id)sender
{
    PERFORM;
}
- (IBAction)OnSelectByMask:(id)sender
{
    PERFORM;
}
- (IBAction)OnDeselectByMask:(id)sender
{
    PERFORM;
}
- (IBAction)OnQuickSelectByExtension:(id)sender
{
    PERFORM;
}
- (IBAction)OnQuickDeselectByExtension:(id)sender
{
    PERFORM;
}
- (IBAction)selectAll:(id)sender
{
    PERFORM;
}
- (IBAction)deselectAll:(id)sender
{
    PERFORM;
}
- (IBAction)OnMenuInvertSelection:(id)sender
{
    PERFORM;
}
- (IBAction)OnRenameFileInPlace:(id)sender
{
    PERFORM;
}
- (IBAction)paste:(id)sender
{
    PERFORM;
}
- (IBAction)moveItemHere:(id)sender
{
    PERFORM;
}
- (IBAction)OnGoToHome:(id)sender
{
    PERFORM;
}
- (IBAction)OnGoToDocuments:(id)sender
{
    PERFORM;
}
- (IBAction)OnGoToDesktop:(id)sender
{
    PERFORM;
}
- (IBAction)OnGoToDownloads:(id)sender
{
    PERFORM;
}
- (IBAction)OnGoToApplications:(id)sender
{
    PERFORM;
}
- (IBAction)OnGoToUtilities:(id)sender
{
    PERFORM;
}
- (IBAction)OnGoToLibrary:(id)sender
{
    PERFORM;
}
- (IBAction)OnGoToRoot:(id)sender
{
    PERFORM;
}
- (IBAction)OnGoToProcessesList:(id)sender
{
    PERFORM;
}
- (IBAction)OnGoToFolder:(id)sender
{
    PERFORM;
}
- (IBAction)OnCreateDirectoryCommand:(id)sender
{
    PERFORM;
}
- (IBAction)OnCreateDirectoryInOppositePanel:(id)sender
{
    PERFORM;
}
- (IBAction)OnQuickNewFolder:(id)sender
{
    PERFORM;
}
- (IBAction)OnQuickNewFolderWithSelection:(id)sender
{
    PERFORM;
}
- (IBAction)OnQuickNewFile:(id)sender
{
    PERFORM;
}
- (IBAction)OnBatchRename:(id)sender
{
    PERFORM;
}
- (IBAction)OnOpenExtendedAttributes:(id)sender
{
    PERFORM;
}
- (IBAction)OnAddToFavorites:(id)sender
{
    PERFORM;
}
- (IBAction)OnAddToFileCollector:(id)sender
{
    PERFORM;
}
- (IBAction)OnSpotlightSearch:(id)sender
{
    PERFORM;
}
- (IBAction)OnEjectVolume:(id)sender
{
    PERFORM;
}
- (IBAction)OnCopyCurrentFileName:(id)sender
{
    PERFORM;
}
- (IBAction)OnCopyCurrentFilePath:(id)sender
{
    PERFORM;
}
- (IBAction)OnCopyCurrentFileDirectory:(id)sender
{
    PERFORM;
}
- (IBAction)OnCalculateSizes:(id)sender
{
    PERFORM;
}

// True if the focused item is an ordinary folder - not "..", nor a package like an application bundle - and no preview
// is shown, which the key has to close then.
- (bool)showPreviewShouldCalculateFolderSize
{
    if( !GlobalConfig().GetBool(g_ConfigSpaceCalculatesFolderSize) )
        return false;
    const auto item = m_PC.view.item;
    if( !item || !item.IsDir() || item.IsDotDot() )
        return false;
    if( [m_PC.state quickLookForPanel:m_PC make:false] != nil )
        return false;
    if( item.Host()->IsNativeFS() && [NSString stringWithUTF8StdString:item.Path()] == nil )
        return false;
    if( nc::panel::QuickLookVFSBridge::IsDirectoryPackage(item) )
        return false;
    return [self validateActionBySelector:@selector(OnCalculateSizes:)];
}
- (IBAction)OnCalculateAllSizes:(id)sender
{
    PERFORM;
}
- (IBAction)ToggleViewHiddenFiles:(id)sender
{
    PERFORM;
}
- (IBAction)onToggleFlatView:(id)sender
{
    PERFORM;
}
- (IBAction)ToggleSeparateFoldersFromFiles:(id)sender
{
    PERFORM;
}
- (IBAction)ToggleExtensionlessFolders:(id)sender
{
    PERFORM;
}
- (IBAction)onToggleNaturalCollation:(id)sender
{
    PERFORM;
}
- (IBAction)onToggleCaseInsensitiveCollation:(id)sender
{
    PERFORM;
}
- (IBAction)onToggleCaseSensitiveCollation:(id)sender
{
    PERFORM;
}
- (IBAction)ToggleSortByName:(id)sender
{
    PERFORM;
}
- (IBAction)ToggleSortByExt:(id)sender
{
    PERFORM;
}
- (IBAction)ToggleSortByMTime:(id)sender
{
    PERFORM;
}
- (IBAction)ToggleSortBySize:(id)sender
{
    PERFORM;
}
- (IBAction)ToggleSortByBTime:(id)sender
{
    PERFORM;
}
- (IBAction)ToggleSortByAddTime:(id)sender
{
    PERFORM;
}
- (IBAction)ToggleSortByATime:(id)sender
{
    PERFORM;
}
- (IBAction)onToggleViewLayout1:(id)sender
{
    PERFORM;
}
- (IBAction)onToggleViewLayout2:(id)sender
{
    PERFORM;
}
- (IBAction)onToggleViewLayout3:(id)sender
{
    PERFORM;
}
- (IBAction)onToggleViewLayout4:(id)sender
{
    PERFORM;
}
- (IBAction)onToggleViewLayout5:(id)sender
{
    PERFORM;
}
- (IBAction)onToggleViewLayout6:(id)sender
{
    PERFORM;
}
- (IBAction)onToggleViewLayout7:(id)sender
{
    PERFORM;
}
- (IBAction)onToggleViewLayout8:(id)sender
{
    PERFORM;
}
- (IBAction)onToggleViewLayout9:(id)sender
{
    PERFORM;
}
- (IBAction)onToggleViewLayout10:(id)sender
{
    PERFORM;
}
- (IBAction)OnOpenWithExternalEditor:(id)sender
{
    PERFORM;
}
- (IBAction)OnFileAttributes:(id)sender
{
    PERFORM;
}
- (IBAction)OnDetailedVolumeInformation:(id)sender
{
    PERFORM;
}
- (IBAction)onMainMenuPerformFindAction:(id)sender
{
    PERFORM;
}
- (IBAction)OnGoToQuickListsParents:(id)sender
{
    PERFORM;
}
- (IBAction)OnGoToQuickListsHistory:(id)sender
{
    PERFORM;
}
- (IBAction)OnGoToQuickListsVolumes:(id)sender
{
    PERFORM;
}
- (IBAction)OnGoToQuickListsFavorites:(id)sender
{
    PERFORM;
}
- (IBAction)OnGoToQuickListsConnections:(id)sender
{
    PERFORM;
}
- (IBAction)OnGoToQuickListsTags:(id)sender
{
    PERFORM;
}
- (IBAction)OnCreateSymbolicLinkCommand:(id)sender
{
    PERFORM;
}
- (IBAction)OnEditSymbolicLinkCommand:(id)sender
{
    PERFORM;
}
- (IBAction)OnCreateHardLinkCommand:(id)sender
{
    PERFORM;
}
- (IBAction)OnFileViewCommand:(id)sender
{
    PERFORM;
}
- (IBAction)onFollowSymlink:(id)sender
{
    PERFORM;
}
- (IBAction)onShowContextMenu:(id)sender
{
    PERFORM;
}
#undef PERFORM

@end

using namespace nc::panel::actions;
namespace nc::panel {

static const actions::PanelAction *ActionBySel(SEL _sel, const PanelActionsMap &_map) noexcept
{
    const auto action = _map.find(_sel);
    return action == end(_map) ? nullptr : action->second.get();
}

static void Perform(SEL _sel, const PanelActionsMap &_map, PanelController *_target, id _sender)
{
    if( const auto action = ActionBySel(_sel, _map) ) {
        try {
            action->Perform(_target, _sender);
        } catch( std::exception &e ) {
            ShowExceptionAlert(e);
        } catch( ... ) {
            ShowExceptionAlert();
        }
    }
    else {
        std::cerr << "warning - unrecognized selector: " << NSStringFromSelector(_sel).UTF8String << '\n';
    }
}

} // namespace nc::panel
