// Copyright (C) 2016-2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#pragma once

#include "AppDelegate.h"

@interface NCAppDelegate (Migration)

- (void)migrateLegacyBundleDefaultsIfNeeded;

@end
