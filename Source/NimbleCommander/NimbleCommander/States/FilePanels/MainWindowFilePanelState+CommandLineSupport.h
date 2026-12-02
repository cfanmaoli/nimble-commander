// Copyright (C) 2026 The Das Commander contributors. Subject to GNU General Public License version 3.
#pragma once
#include "MainWindowFilePanelState.h"
#include "Views/NCCommandLineBar.h"

// The Total Commander-style command line below the panels. A path (or "cd <path>") sends the active panel there,
// "!command" runs the command in a terminal, in the active panel's folder.
@interface MainWindowFilePanelState (CommandLineSupport) <NCCommandLineBarDelegate>

// Creates the bar and adds it to the view; the caller pins its own views to the bar's top.
- (NCCommandLineBar *)createCommandLineBar;

// Whether the command line is switched on in the settings (it is still hidden while the panels are hidden).
@property(nonatomic, readonly) bool commandLineEnabled;

// True while the command line has the keyboard focus.
@property(nonatomic, readonly) bool isCommandLineFocused;

// The panel the command line works on: the active one, or the one that was active before the command line got
// the focus.
@property(nonatomic, readonly) PanelController *commandLineTargetPanel;

- (void)toggleCommandLine;
- (void)focusCommandLine;

// Shows or hides the bar according to the setting and to whether the panels are shown.
- (void)updateCommandLineVisibility;

// Shows the folder of the target panel in front of the field.
- (void)updateCommandLinePrompt;

@end
