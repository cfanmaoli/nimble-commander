// Copyright (C) 2026 The Das Commander contributors. Subject to GNU General Public License version 3.
#include "ShowCommandLine.h"
#include "../MainWindowFilePanelState.h"
#include "../MainWindowFilePanelState+CommandLineSupport.h"

namespace nc::panel::actions {

bool ShowCommandLine::ValidateMenuItem(MainWindowFilePanelState *_target, NSMenuItem *_item) const
{
    _item.title = _target.commandLineEnabled
                      ? NSLocalizedString(@"Hide Command Line", "Menu item title for hiding the command line")
                      : NSLocalizedString(@"Show Command Line", "Menu item title for showing the command line");
    return Predicate(_target);
}

void ShowCommandLine::Perform(MainWindowFilePanelState *_target, [[maybe_unused]] id _sender) const
{
    [_target toggleCommandLine];
}

bool FocusCommandLine::Predicate(MainWindowFilePanelState *_target) const
{
    return !_target.isPanelsSplitViewHidden;
}

void FocusCommandLine::Perform(MainWindowFilePanelState *_target, [[maybe_unused]] id _sender) const
{
    [_target focusCommandLine];
}

} // namespace nc::panel::actions
