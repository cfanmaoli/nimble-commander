// Copyright (C) 2026 Nimble Commander-Fork contributors. Subject to GNU General Public License version 3.
#pragma once

#include "../Helpers/FolderBriefInfo.h"
#include <Cocoa/Cocoa.h>

@interface NCFolderBriefInfoView : NSView

- (void)updateWithInfo:(const nc::panel::FolderBriefInfo &)_info;
- (void)updateWithLoadingContents;
- (void)updateWithDirectContents:(const nc::panel::FolderDirectContents &)_contents;

@end
