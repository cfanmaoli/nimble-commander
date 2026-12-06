// Copyright (C) 2020-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "FocusOverlappedTerminal.h"
#include "../MainWindowFilePanelState.h"

namespace nc::panel::actions {

bool FocusOverlappedTerminal::Predicate(MainWindowFilePanelState *_target) const
{
    return _target.terminalInOppositePanel != nil;
}

bool FocusOverlappedTerminal::ValidateMenuItem(MainWindowFilePanelState *_target, NSMenuItem *_item) const
{
    if( _target.isPanelActive ) {
        _item.title = NSLocalizedString(@"Focus Terminal", "Menu item for focusing the terminal");
    }
    else {
        _item.title = NSLocalizedString(@"Focus File Panels", "Menu item for focusing file panels");
    }

    return Predicate(_target);
}

void FocusOverlappedTerminal::Perform(MainWindowFilePanelState *_target, [[maybe_unused]] id _sender) const
{
    [_target switchFocusBetweenTerminalInOppositePanelAndPanel];
}

} // namespace nc::panel::actions
