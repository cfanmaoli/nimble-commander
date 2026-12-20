// Copyright (C) 2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#pragma once

#include <Cocoa/Cocoa.h>
#ifndef __cplusplus
#include <stdbool.h>
#endif

/**
 * A floating, pill-style overlay scrollbar with a minimum draggable thumb length.
 * Non-pill regions pass mouse events through to underlying content.
 */
@interface NCFloatingScrollbar : NSView

- (instancetype _Nullable)initWithHorizontal:(bool)_horizontal;

+ (CGFloat)stripThickness;

@property(nonatomic, readonly) bool isHorizontal;
@property(nonatomic, readonly) bool isVisuallyVisible;
@property(nonatomic, readonly) CGFloat fraction;
@property(nonatomic, readonly) CGFloat proportion;
@property(nonatomic, nullable) NSColor *backdropColor;
@property(nonatomic, copy, nullable) void (^onScrollToFraction)(CGFloat fraction);

- (void)updateProportion:(CGFloat)_proportion fraction:(CGFloat)_fraction;
- (void)flashScroller;

@end

/**
 * An NSScrollView that enforces translucent overlay scrollbars with a floating rounded thumb
 * and a minimum draggable thumb length, preventing space-consuming legacy scrollbar tracks
 * when an external mouse is attached or system scroller preferences change.
 */
@interface NCOverlayScrollView : NSScrollView
@end

@compatibility_alias NCPanelOverlayScrollView NCOverlayScrollView;
