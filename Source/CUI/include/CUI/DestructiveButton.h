// Copyright (C) 2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#pragma once

#include <Cocoa/Cocoa.h>

NS_ASSUME_NONNULL_BEGIN

// Unified destructive action button with tinted red surface, border, hover/pressed feedback, and regular/small sizing.
@interface NCDestructiveButton : NSButton

- (instancetype)initWithTitle:(NSString *)_title target:(nullable id)_target action:(nullable SEL)_action;
- (instancetype)initWithTitle:(NSString *)_title
                  controlSize:(NSControlSize)_control_size
                       target:(nullable id)_target
                       action:(nullable SEL)_action;

@end

NS_ASSUME_NONNULL_END
