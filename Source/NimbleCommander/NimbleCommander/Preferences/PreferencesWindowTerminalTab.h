// Copyright (C) 2014-2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#pragma once

#include <Cocoa/Cocoa.h>
#include <swiftToCxx/_SwiftCxxInteroperability.h>
#include <NimbleCommanderCommon-Swift.h>

namespace nc::config {
class Config;
}

@interface PreferencesWindowTerminalTab : NSViewController <PreferencesViewControllerProtocol>

- (instancetype)init;
- (instancetype)initWithConfig:(nc::config::Config &)_config;

@end
