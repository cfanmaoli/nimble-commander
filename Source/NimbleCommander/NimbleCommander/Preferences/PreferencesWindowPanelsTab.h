// Copyright (C) 2013-2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#pragma once

#include <Cocoa/Cocoa.h>
#include <swiftToCxx/_SwiftCxxInteroperability.h>
#include <NimbleCommanderCommon-Swift.h>

@interface PreferencesWindowPanelsTab : NSViewController <PreferencesViewControllerProtocol, NCSettingsPagesProvider>

@end
