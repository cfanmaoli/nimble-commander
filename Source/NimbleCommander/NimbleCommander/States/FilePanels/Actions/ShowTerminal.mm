// Copyright (C) 2017-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "ShowTerminal.h"
#include "../MainWindowFilePanelState.h"
#include <Base/debug.h>

namespace nc::panel::actions {

bool ShowTerminalInOppositePanel::Predicate([[maybe_unused]] MainWindowFilePanelState *_target) const
{
    return !nc::base::AmISandboxed();
}

bool ShowTerminalInOppositePanel::ValidateMenuItem(MainWindowFilePanelState *_target, NSMenuItem *_item) const
{
    _item.title = _target.terminalInOppositePanel
                      ? NSLocalizedString(@"Hide Terminal", "Menu item title for hiding the terminal")
                      : NSLocalizedString(@"Show Terminal", "Menu item title for showing the terminal");
    return Predicate(_target);
}

void ShowTerminalInOppositePanel::Perform(MainWindowFilePanelState *_target, [[maybe_unused]] id _sender) const
{
    [_target toggleTerminalInOppositePanel];
}

bool SyncTerminalInOppositePanelWithPanel::Predicate(MainWindowFilePanelState *_target) const
{
    return !nc::base::AmISandboxed() && _target.terminalInOppositePanel != nil;
}

void SyncTerminalInOppositePanelWithPanel::Perform(MainWindowFilePanelState *_target, [[maybe_unused]] id _sender) const
{
    if( ![_target syncTerminalInOppositePanelWithPanel] )
        NSBeep();
}

} // namespace nc::panel::actions
