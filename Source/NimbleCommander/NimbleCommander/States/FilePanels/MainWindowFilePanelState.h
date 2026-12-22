// Copyright (C) 2013-2024 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once

#include <VFS/VFS.h>
#include <filesystem>
#include <span>
#include <Panel/UI/PanelTabBarView.h>
#include "../MainWindowStateProtocol.h"
#include <Config/Config.h>
#include <Panel/PanelViewKeystrokeSink.h>
#include "PanelPreview.h"
#include "PanelControllerPersistency.h"
#include <Utility/MIMResponder.h>
#include <Base/Observable.h>

namespace nc::ops {
class Pool;
}

namespace nc::panel {
class FavoriteLocationsStorage;
class ClosedPanelsHistory;
class FileCollectorStorage;
class ExternalToolsStorage;
namespace data {
class Model;
}
} // namespace nc::panel

@class NCMainWindowController;
@class Operation;
@class PanelView;
@class PanelController;
@class BriefSystemOverview;
@class FilePanelMainSplitView;
@class NCPanelOverlayHost;
@class FilePanelOverlappedTerminal;
@class FileCollectorOverlay;
@class MainWindowFilePanelsStateToolbarDelegate;
@class ColoredSeparatorLine;
@class NCPanelQLPanelAdaptor;
@class NCCommandPopover;

@interface MainWindowFilePanelState : NSView <NCMainWindowState, NCPanelViewKeystrokeSink, NCPanelTabBarViewDelegate> {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wobjc-interface-ivars"
    std::function<PanelController *()> m_PanelFactory;
    std::vector<PanelController *> m_LeftPanelControllers;
    std::vector<PanelController *> m_RightPanelControllers;
    __weak PanelController *m_LastFocusedPanelController;

    AttachedResponder *m_AttachedResponder;

    FilePanelMainSplitView *m_SplitView;
    NCPanelOverlayHost *m_OverlayHost;

    ColoredSeparatorLine *m_SeparatorLine;
    MainWindowFilePanelsStateToolbarDelegate *m_ToolbarDelegate;
    __weak NSResponder *m_LastResponder;
    NCCommandPopover *m_CommandPopover;

    bool m_ShowTabs;
    bool m_SkipTerminalFolderSync;
    bool m_ShuttingDownOperations;

    std::vector<nc::config::Token> m_ConfigTickets;
    std::shared_ptr<nc::ops::Pool> m_OperationsPool;
    std::shared_ptr<nc::panel::ClosedPanelsHistory> m_ClosedPanelsHistory;
    std::shared_ptr<nc::panel::FileCollectorStorage> m_FileCollectorStorage;
    std::shared_ptr<nc::panel::FavoriteLocationsStorage> m_FavoriteLocationsStorage;
    nc::panel::ControllerStateJSONDecoder *m_ControllerStateJSONDecoder;
    NCPanelQLPanelAdaptor *m_QLPanelAdaptor;
    nc::base::ObservableBase::ObservationTicket m_ThemesObservationTicket;
#pragma clang diagnostic pop
}

@property(nonatomic, readonly) NCMainWindowController *mainWindowController;
@property(nonatomic, readonly) FilePanelMainSplitView *splitView;
@property(nonatomic, readonly) NCPanelOverlayHost *overlayHost;
@property(nonatomic, readonly) nc::ops::Pool &operationsPool;
@property(nonatomic, readonly) bool isPanelActive;
@property(nonatomic, readonly) bool goToForcesPanelActivation;
@property(nonatomic, readwrite) std::shared_ptr<nc::panel::ClosedPanelsHistory> closedPanelsHistory;
@property(nonatomic, readwrite) std::shared_ptr<nc::panel::FileCollectorStorage> fileCollectorStorage;
@property(nonatomic, readwrite) std::shared_ptr<nc::panel::FavoriteLocationsStorage> favoriteLocationsStorage;
@property(nonatomic, readwrite) AttachedResponder *attachedResponder;

- (instancetype)initWithFrame:(NSRect)frameRect
                       andPool:(nc::ops::Pool &)_pool
            loadDefaultContent:(bool)_load_content
                  panelFactory:(std::function<PanelController *()>)_panel_factory
    controllerStateJSONDecoder:(nc::panel::ControllerStateJSONDecoder &)_controller_json_decoder
                QLPanelAdaptor:(NCPanelQLPanelAdaptor *)_ql_panel_adaptor;

- (void)loadDefaultPanelContent;

- (void)ActivatePanelByController:(PanelController *)controller;
- (void)activePanelChangedTo:(PanelController *)controller;

/**
 * Ensures that this panel is not collapsed and is not overlaid.
 */
- (void)revealPanel:(PanelController *)panel;

/**
 * Called by panel controller when it sucessfuly changes it's current path
 */
- (void)PanelPathChanged:(PanelController *)_panel;

/**
 * result may contain duplicates
 */
@property(nonatomic, readonly) std::vector<std::tuple<std::string, VFSHostPtr>> filePanelsCurrentPaths;

- (id<NCPanelPreview>)quickLookForPanel:(PanelController *)_panel make:(bool)_make_if_absent;
- (id<NCPanelPreview>)quickLookOverlayForPanel:(PanelController *)_panel make:(bool)_make_if_absent;
- (BriefSystemOverview *)briefSystemOverviewForPanel:(PanelController *)_panel make:(bool)_make_if_absent;

/**
 * A terminal shown in place of the inactive panel, if any.
 */
@property(nonatomic, readonly) FilePanelOverlappedTerminal *terminalInOppositePanel;

/**
 * The panel next to the terminal shown in place of the inactive panel - the terminal follows its directory.
 */
@property(nonatomic, readonly) PanelController *panelOwningTerminalInOppositePanel;

/**
 * Shows a terminal in place of the panel opposite to the active one, starting in the active panel's directory,
 * or closes it if it's already shown.
 */
- (void)toggleTerminalInOppositePanel;

/**
 * Virtual File Collector overlay shown in place of the inactive panel, if currently active.
 */
@property(nonatomic, readonly) FileCollectorOverlay *fileCollectorInOppositePanel;

/**
 * Shows or hides the virtual File Collector in the opposite panel.
 * If suspended behind a transient QuickLook preview, dismisses the preview to restore the collector.
 */
- (void)toggleFileCollectorInOppositePanel;

/**
 * Adds items from _panel into the active File Collector tab, opening the collector on the opposite side.
 */
- (void)addItemsToFileCollector:(const std::vector<VFSListingItem> &)_items fromPanel:(PanelController *)_panel;

/**
 * True when the active opposite-panel overlay accepts keyboard focus (e.g. terminal, collector, tree).
 */
@property(nonatomic, readonly) bool hasFocusableOppositeOverlay;

/**
 * Moves focus between a focusable opposite-panel overlay and its owner panel.
 */
- (void)switchFocusBetweenOppositeOverlayAndPanel;

/**
 * Changes the folder of the terminal shown in place of the inactive panel to the folder of the panel next to it,
 * discarding anything typed in the terminal. Returns false if it's not possible, e.g. while a program is running.
 */
- (bool)syncTerminalInOppositePanelWithPanel;
- (void)synchronizeTerminalInOppositePanelWithPanel:(PanelController *)_pc;

@property(nonatomic, readonly) bool isAnythingRunningInTerminal;
- (void)terminateTerminal;
- (void)feedTerminalWithCurrentFilename;
- (void)feedTerminalWithFilenamesMenu;

- (void)requestTerminalExecution:(const std::string &)_filename at:(const std::string &)_cwd;
- (void)requestTerminalExecutionWithFullPath:(const std::filesystem::path &)_binary_path
                                andArguments:(std::span<const std::string>)_params;
- (void)closeAttachedUI:(PanelController *)_panel;

- (nc::config::Value)encodeRestorableState;
- (bool)decodeRestorableState:(const nc::config::Value &)_state;
- (void)markRestorableStateAsInvalid;

- (void)saveDefaultInitialState;

- (void)swapPanels;

/**
 * Return currently active file panel if any.
 */
@property(nonatomic, readonly) PanelController *activePanelController;
/**
 * Return the active file panel, falling back to the last focused panel (e.g. while an overlay or palette has focus).
 */
@property(nonatomic, readonly) PanelController *targetPanelController;
@property(nonatomic, readonly) const nc::panel::data::Model *activePanelData; // based on .ActivePanelController
@property(nonatomic, readonly) PanelView *activePanelView;                    // based on .ActivePanelController

/**
 * If current active panel controller is left - return .rightPanelController,
 * If current active panel controller is right - return .leftPanelController,
 * If there's no active panel controller (no focus) - return nil
 * (regardless if this panel is collapsed or overlayed)
 */
@property(nonatomic, readonly) PanelController *oppositePanelController;
@property(nonatomic, readonly) const nc::panel::data::Model *oppositePanelData; // based on oppositePanelController
@property(nonatomic, readonly) PanelView *oppositePanelView;                    // based on oppositePanelController

/**
 * Pick one of a controllers in left side tabbed bar, which is currently selected (regardless if it
 * is active or not). May return nil in init/shutdown period or in invalid state.
 */
@property(nonatomic, readonly) PanelController *leftPanelController;
@property(nonatomic, readonly) const std::vector<PanelController *> &leftControllers;

/**
 * Pick one of a controllers in right side tabbed bar, which is currently selected (regardless if it
 * is active or not). May return nil in init/shutdown period or in invalid state.
 */
@property(nonatomic, readonly) PanelController *rightPanelController;
@property(nonatomic, readonly) const std::vector<PanelController *> &rightControllers;

/**
 * Checks if this controller is one of a state's left-side controllers set.
 */
- (bool)isLeftController:(PanelController *)_controller;

/**
 * Checks if this controller is one of a state's right-side controllers set.
 */
- (bool)isRightController:(PanelController *)_controller;

@property(nonatomic, readonly) bool bothPanelsAreVisible;

/**
 * Process Tab button - change focus from left panel to right and vice versa.
 */
- (void)changeFocusedSide;

@end

@interface MainWindowFilePanelState ()

- (void)addNewControllerOnLeftPane:(PanelController *)_pc;
- (void)addNewControllerOnRightPane:(PanelController *)_pc;
- (void)panelWillBeClosed:(PanelController *)_pc;

- (void)attachPanel:(PanelController *)_pc; // +detach in the future

@property(nonatomic) IBOutlet NSToolbar *filePanelsToolsbar;

@end
