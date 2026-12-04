// Copyright (C) 2017-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "ExecuteInTerminal.h"
#include "../PanelController.h"
#include "../PanelView.h"
#include "../PanelAux.h"
#include "../MainWindowFilePanelState.h"
#include <NimbleCommander/Core/Alert.h>
#include <Term/Task.h>
#include <VFS/VFS.h>
#include <Base/debug.h>
#include <sys/xattr.h>

namespace nc::panel::actions {

bool HasQuarantineAttribute(const std::filesystem::path &_path) noexcept
{
    if( _path.empty() )
        return false;
    const char *const p = _path.c_str();
    if( getxattr(p, "com.apple.quarantine", nullptr, 0, 0, 0) > 0 )
        return true;
    if( getxattr(p, "com.apple.quarantine", nullptr, 0, 0, XATTR_NOFOLLOW) > 0 )
        return true;
    return false;
}

bool ExecuteInTerminal::CanExecute(const VFSListingItem &_item)
{
    if( base::AmISandboxed() )
        return false;

    if( !_item || !_item.Host()->IsNativeFS() )
        return false;

    const std::string_view filename = _item.Filename();
    if( filename.empty() || filename.contains('/') || !nc::term::Task::IsSafeForShellFeed(filename) )
        return false;

    if( !nc::term::Task::IsSafeForShellFeed(_item.Directory()) )
        return false;

    return IsEligbleToTryToExecuteInConsole(_item);
}

void ExecuteInTerminal::PerformForItem(const VFSListingItem &_item, PanelController *_target)
{
    if( !CanExecute(_item) ) {
        NSBeep();
        return;
    }

    std::string filename{_item.Filename()};
    std::string directory = _item.Directory();
    const std::string full_path = _item.Path();

    if( HasQuarantineAttribute(full_path) ) {
        NSWindow *const window = _target.window;
        if( window == nil ) {
            NSBeep();
            return;
        }
        Alert *const alert = [[Alert alloc] init];
        alert.alertStyle = NSAlertStyleWarning;
        alert.messageText =
            [NSString localizedStringWithFormat:NSLocalizedString(@"“%@” is quarantined.",
                                                                  "Quarantine warning title before running a script"),
                                                _item.DisplayNameNS()];
        alert.informativeText =
            NSLocalizedString(@"This file was downloaded from the internet or an external source. Running it in the "
                              @"built-in terminal bypasses Gatekeeper and inherits Nimble Commander-Fork’s disk "
                              @"permissions. Run only if you trust this file.",
                              "Quarantine warning explanation before running a script in terminal");
        NSButton *const cancel_btn = [alert addButtonWithTitle:NSLocalizedString(@"Cancel", "")];
        cancel_btn.keyEquivalent = @"\r";
        NSButton *const run_btn = [alert
            addButtonWithTitle:NSLocalizedString(@"Run Anyway", "Confirm running a quarantined file in terminal")];
        run_btn.hasDestructiveAction = YES;

        __weak MainWindowFilePanelState *const weak_state = _target.state;
        [alert beginSheetModalForWindow:window
                      completionHandler:[weak_state, filename = std::move(filename), directory = std::move(directory)](
                                            NSModalResponse _response) {
                          if( _response != NSAlertSecondButtonReturn )
                              return;
                          if( MainWindowFilePanelState *const state = weak_state )
                              [state requestTerminalExecution:filename at:directory];
                      }];
        return;
    }

    [_target.state requestTerminalExecution:filename at:directory];
}

bool ExecuteInTerminal::Predicate(PanelController *_target) const
{
    return CanExecute(_target.view.item);
}

bool ExecuteInTerminal::ValidateMenuItem(PanelController *_target, NSMenuItem *_item) const
{
    const auto vfs_item = _target.view.item;
    if( CanExecute(vfs_item) ) {
        _item.title =
            [NSString stringWithFormat:NSLocalizedString(@"Execute “%@” in Terminal", "Execute a binary in terminal"),
                                       vfs_item.DisplayNameNS()];
        return true;
    }
    _item.title = NSLocalizedString(@"Execute in Terminal", "Menu item title for executing a script in terminal");
    return false;
}

void ExecuteInTerminal::Perform(PanelController *_target, id /*_sender*/) const
{
    if( !Predicate(_target) )
        return;

    PerformForItem(_target.view.item, _target);
}

} // namespace nc::panel::actions
