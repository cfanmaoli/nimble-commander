// Copyright (C) 2017-2020 Michael Kazakov. Subject to GNU General Public License version 3.
#include "SyncPanels.h"
#include "../MainWindowFilePanelState.h"
#include "../PanelController.h"
#include <Panel/PanelData.h>
#include <Panel/PanelDataSelection.h>
#include "../Views/FilePanelMainSplitView.h"
#include <NimbleCommander/Core/Alert.h>
#include <Base/dispatch_cpp.h>
#include <Operations/Operation.h>
#include <NimbleCommander/States/MainWindowController.h>
#include "../Views/DeepCompareWindowController.h"
#include <Utility/StringExtras.h>
#include <climits>
#include <cstdlib>
#include <sys/stat.h>

namespace nc::panel::actions {

bool SyncPanels::Predicate(MainWindowFilePanelState *_target) const
{
    const auto act_pc = _target.activePanelController;
    if( !act_pc )
        return false;

    if( _target.splitView.anyCollapsedOrOverlayed )
        return false;

    return true;
}

void SyncPanels::Perform(MainWindowFilePanelState *_target, id /*_sender*/) const
{
    if( _target.splitView.anyCollapsedOrOverlayed )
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
    return _target.isPanelActive && !_target.splitView.anyCollapsedOrOverlayed;
}

void SwapPanels::Perform(MainWindowFilePanelState *_target, id /*_sender*/) const
{
    [_target swapPanels];
}

bool CompareFolders::Predicate(MainWindowFilePanelState *_target) const
{
    if( _target.splitView.anyCollapsedOrOverlayed )
        return false;
    const auto left = _target.leftPanelController;
    const auto right = _target.rightPanelController;
    // Temporary panels with items from different folders can't be compared by names.
    return left && right && left.isUniform && right.isUniform;
}

void CompareFolders::Perform(MainWindowFilePanelState *_target, id /*_sender*/) const
{
    if( !Predicate(_target) )
        return;

    const auto left = _target.leftPanelController;
    const auto right = _target.rightPanelController;

    // Huge folders are streamed into the panel in chunks. Comparing a listing that is still loading,
    // or whose loading was interrupted, would report the entries that haven't arrived yet as missing.
    if( left.isLoadingListing || right.isLoadingListing || left.listingIncomplete || right.listingIncomplete ) {
        Alert *const alert = [[Alert alloc] init];
        alert.messageText =
            NSLocalizedString(@"The folders can't be compared yet", "Comparing folders while a listing is loading");
        alert.informativeText = NSLocalizedString(
            @"A panel is still loading its folder, or didn't load it completely. Try again once the folder has loaded.",
            "Comparing folders while a listing is loading");
        [alert addButtonWithTitle:NSLocalizedString(@"OK", "")];
        [alert beginSheetModalForWindow:_target.window
                      completionHandler:^([[maybe_unused]] NSModalResponse _response){
                      }];
        return;
    }

    const auto comparison = data::CompareFolders(left.data, right.data);
    [left setEntriesSelection:comparison.left];
    [right setEntriesSelection:comparison.right];

    if( comparison.differences == 0 ) {
        Alert *const alert = [[Alert alloc] init];
        alert.messageText = NSLocalizedString(@"No differences found", "Result of comparing the folders of two panels");
        alert.informativeText =
            NSLocalizedString(@"The items in both panels have the same names, sizes and modification dates.",
                              "Result of comparing the folders of two panels");
        [alert addButtonWithTitle:NSLocalizedString(@"OK", "")];
        [alert beginSheetModalForWindow:_target.window
                      completionHandler:^([[maybe_unused]] NSModalResponse _response){
                      }];
    }
}

bool CompareFoldersInDetail::Predicate(MainWindowFilePanelState *_target) const
{
    if( _target.splitView.anyCollapsedOrOverlayed )
        return false;
    const auto left = _target.leftPanelController;
    const auto right = _target.rightPanelController;
    // Both panels must show a regular folder: temporary panels list items from many folders.
    return left && right && left.isUniform && right.isUniform;
}

// Whether _inner is _outer or a folder inside it, on the native file system: compares the identity of _outer
// with _inner's real path and each of its parents, so that symlinks, case and Unicode spelling don't matter.
static bool IsSameOrInsideNative(const std::string &_inner, const std::string &_outer)
{
    struct stat outer;
    if( stat(_outer.c_str(), &outer) != 0 )
        return false;
    char buffer[PATH_MAX];
    if( realpath(_inner.c_str(), buffer) == nullptr )
        return false;
    std::string path = buffer;
    while( true ) {
        struct stat st;
        if( stat(path.c_str(), &st) == 0 && st.st_dev == outer.st_dev && st.st_ino == outer.st_ino )
            return true;
        const auto slash = path.rfind('/');
        if( slash == std::string::npos || path == "/" )
            return false;
        path = slash == 0 ? std::string("/") : path.substr(0, slash);
    }
}

// The same for other file systems, by the paths alone. Compared with trailing slashes, so that "/a/b" is not
// mistaken for a parent of "/a/bc", and case-folded where the file system ignores case.
static bool AreNestedByPath(const std::string &_a, const std::string &_b, bool _case_insensitive)
{
    const auto normalized = [_case_insensitive](const std::string &_path) {
        std::string result = _path; // paths that aren't valid UTF-8 are compared byte by byte
        if( NSString *s = [NSString stringWithUTF8StdString:_path] ) {
            if( _case_insensitive )
                s = s.lowercaseString;
            if( const char *const utf8 = s.precomposedStringWithCanonicalMapping.UTF8String )
                result = utf8;
        }
        if( result.empty() || result.back() != '/' )
            result += '/';
        return result;
    };
    const std::string a = normalized(_a);
    const std::string b = normalized(_b);
    return a.starts_with(b) || b.starts_with(a);
}

void CompareFoldersInDetail::Perform(MainWindowFilePanelState *_target, id /*_sender*/) const
{
    if( !Predicate(_target) )
        return;
    const auto left = _target.leftPanelController;
    const auto right = _target.rightPanelController;
    const std::string left_path = left.currentDirectoryPath;
    const std::string right_path = right.currentDirectoryPath;

    // A folder compared with one of its own subfolders would be copied into itself.
    bool nested = false;
    if( left.vfs->IsNativeFS() && right.vfs->IsNativeFS() )
        nested = IsSameOrInsideNative(left_path, right_path) || IsSameOrInsideNative(right_path, left_path);
    else if( left.vfs == right.vfs )
        nested = AreNestedByPath(left_path, right_path, !left.vfs->IsCaseSensitiveAtPath(left_path));
    if( nested ) {
        Alert *const alert = [[Alert alloc] init];
        alert.messageText = NSLocalizedString(@"These folders can't be compared in detail",
                                              "Compare Folders in Detail: refusing to compare nested folders");
        alert.informativeText =
            NSLocalizedString(@"One panel shows the same folder as the other, or a folder inside it.",
                              "Compare Folders in Detail: refusing to compare nested folders");
        [alert addButtonWithTitle:NSLocalizedString(@"OK", "")];
        [alert beginSheetModalForWindow:_target.window
                      completionHandler:^([[maybe_unused]] NSModalResponse _response){
                      }];
        return;
    }

    NCDeepCompareWindowController *const window = [[NCDeepCompareWindowController alloc] initWithLeftHost:left.vfs
                                                                                                 leftPath:left_path
                                                                                                rightHost:right.vfs
                                                                                                rightPath:right_path];
    __weak MainWindowFilePanelState *weak_target = _target;
    window.enqueueOperation = [weak_target](const std::shared_ptr<nc::ops::Operation> &_operation, bool _first) {
        MainWindowFilePanelState *const target = weak_target;
        if( !target || !target.mainWindowController )
            return false;
        // Refresh both panels when the copy is done, even if the comparison window was closed meanwhile.
        _operation->ObserveUnticketed(nc::ops::Operation::NotifyAboutFinish, [weak_target] {
            dispatch_to_main_queue([weak_target] {
                if( MainWindowFilePanelState *const t = weak_target ) {
                    [t.leftPanelController forceRefreshPanel];
                    [t.rightPanelController forceRefreshPanel];
                }
            });
        });
        [target.mainWindowController enqueueOperation:_operation];
        // The copy shows its progress and any questions about existing items on the main window.
        if( _first )
            [target.window makeKeyAndOrderFront:nil];
        return true;
    };
    [window showOverWindow:_target.window];
}

} // namespace nc::panel::actions
