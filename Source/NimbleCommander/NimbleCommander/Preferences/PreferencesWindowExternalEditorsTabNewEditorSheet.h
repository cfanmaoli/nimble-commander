// Copyright (C) 2014-2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#pragma once

#include <Utility/SheetController.h>
#include <NimbleCommander/States/FilePanels/ExternalEditorInfo.h>
#include <NimbleCommander/States/FilePanels/ExternalEditorInfoPrivate.h>

@interface PreferencesWindowExternalEditorsTabNewEditorSheet : SheetController

@property(nonatomic, strong) ExternalEditorInfo *Info;
@property(nonatomic, readwrite) bool hasTerminal;

@end
