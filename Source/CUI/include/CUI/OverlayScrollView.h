// Copyright (C) 2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#pragma once

#include <Cocoa/Cocoa.h>

/**
 * An NSScrollView that enforces translucent overlay scrollbars with a floating rounded thumb
 * and a minimum draggable thumb length, preventing space-consuming legacy scrollbar tracks
 * when an external mouse is attached or system scroller preferences change.
 */
@interface NCOverlayScrollView : NSScrollView
@end

@compatibility_alias NCPanelOverlayScrollView NCOverlayScrollView;
