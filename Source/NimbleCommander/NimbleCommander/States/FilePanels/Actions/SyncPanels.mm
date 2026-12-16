// Copyright (C) 2017-2026 Michael Kazakov and Nimble Commander-Fork contributors.
// Subject to GNU General Public License version 3.
#include "SyncPanels.h"
#include "../MainWindowFilePanelState.h"
#include "../PanelController.h"
#include <Panel/PanelData.h>
#include "../Views/FilePanelMainSplitView.h"
#include <NimbleCommander/Bootstrap/AppDelegate.h>
#include <Base/dispatch_cpp.h>
#include <Operations/Operation.h>
#include <NimbleCommander/States/MainWindowController.h>
#include <Viewer/InternalViewerWindowController.h>
#include <Viewer/ViewerViewController.h>
#include "../Views/DeepCompareWindowController.h"
#include <unordered_set>

namespace nc::panel::actions {

bool SyncPanels::Predicate(MainWindowFilePanelState *_target) const
{
    const auto act_pc = _target.activePanelController;
    if( !act_pc )
        return false;

    if( _target.splitView.anyOverlayed )
        return false;

    return true;
}

void SyncPanels::Perform(MainWindowFilePanelState *_target, id /*_sender*/) const
{
    if( _target.splitView.anyOverlayed )
        return;

    const auto current = _target.activePanelController;
    const auto opposite = _target.oppositePanelController;

    if( !current || !opposite )
        return;

    if( current.isUniform ) {
        const auto request = std::make_shared<DirectoryChangeRequest>();
        request->RequestedDirectory = current.currentDirectoryPath;
        request->VFS = current.vfs;
        request->PerformAsynchronous = true;
        request->InitiatedByUser = true;
        [opposite GoToDirWithContext:request];
    }
    else {
        [opposite loadListing:current.data.ListingPtr()];
    }
}

bool SwapPanels::Predicate(MainWindowFilePanelState *_target) const
{
    return _target.isPanelActive && !_target.splitView.anyOverlayed;
}

void SwapPanels::Perform(MainWindowFilePanelState *_target, id /*_sender*/) const
{
    [_target swapPanels];
}

bool CompareFoldersInDetail::Predicate(MainWindowFilePanelState *_target) const
{
    if( _target.splitView.anyOverlayed )
        return false;
    const auto left = _target.leftPanelController;
    const auto right = _target.rightPanelController;
    // Both panels must show a regular folder: temporary panels list items from many folders.
    return left && right && left.isUniform && right.isUniform;
}

void CompareFoldersInDetail::Perform(MainWindowFilePanelState *_target, id /*_sender*/) const
{
    if( !Predicate(_target) )
        return;
    const auto left = _target.leftPanelController;
    const auto right = _target.rightPanelController;
    const std::string left_path = left.currentDirectoryPath;
    const std::string right_path = right.currentDirectoryPath;

    // Gather explicitly selected names from both panels for "Only selected in main window".
    std::vector<std::string> selected_names;
    std::unordered_set<std::string> seen;
    const auto append_selected = [&](PanelController *_pc) {
        for( auto &name : _pc.data.SelectedEntriesFilenames() ) {
            if( seen.insert(name).second )
                selected_names.push_back(std::move(name));
        }
    };
    append_selected(left);
    append_selected(right);

    NCDeepCompareWindowController *const window =
        [[NCDeepCompareWindowController alloc] initWithLeftHost:left.vfs
                                                       leftPath:left_path
                                                      rightHost:right.vfs
                                                      rightPath:right_path
                                                  selectedNames:std::move(selected_names)];
    __weak MainWindowFilePanelState *weak_target = _target;
    window.enqueueOperation = [weak_target](const std::shared_ptr<nc::ops::Operation> &_operation, bool _first) {
        MainWindowFilePanelState *const target = weak_target;
        if( !target || !target.mainWindowController )
            return false;
        // Refresh both panels when the operation finishes, even if the sync window was closed meanwhile.
        _operation->ObserveUnticketed(nc::ops::Operation::NotifyAboutFinish, [weak_target] {
            dispatch_to_main_queue([weak_target] {
                if( MainWindowFilePanelState *const t = weak_target ) {
                    [t.leftPanelController forceRefreshPanel];
                    [t.rightPanelController forceRefreshPanel];
                }
            });
        });
        [target.mainWindowController enqueueOperation:_operation];
        if( _first )
            [target.window makeKeyAndOrderFront:nil];
        return true;
    };
    window.revealInPanel = [weak_target](bool _left_panel,
                                         const VFSHostPtr &_host,
                                         const std::string &_directory,
                                         const std::string &_filename) {
        MainWindowFilePanelState *const target = weak_target;
        if( !target )
            return;
        PanelController *const pc = _left_panel ? target.leftPanelController : target.rightPanelController;
        if( !pc )
            return;
        const auto request = std::make_shared<DirectoryChangeRequest>();
        request->RequestedDirectory = _directory;
        request->VFS = _host;
        request->RequestFocusedEntry = _filename;
        request->PerformAsynchronous = true;
        request->InitiatedByUser = true;
        [pc GoToDirWithContext:request];
        [target.window makeKeyAndOrderFront:nil];
    };
    window.viewFile = [](const VFSHostPtr &_host, const std::string &_filepath) {
        InternalViewerWindowController *const viewer = [NCAppDelegate.me retrieveInternalViewerWindowForPath:_filepath
                                                                                                       onVFS:_host];
        if( !viewer )
            return;
        if( viewer.internalViewerController.isOpened ) {
            [viewer showWindow:nil];
            return;
        }
        dispatch_to_background([viewer] {
            const bool opened = [viewer performBackgrounOpening];
            dispatch_to_main_queue([viewer, opened] {
                if( opened )
                    [viewer showAsFloatingWindow];
            });
        });
    };
    [window showOverWindow:_target.window];
}

} // namespace nc::panel::actions
