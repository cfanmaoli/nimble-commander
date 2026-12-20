// Copyright (C) 2024 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once
#include <Cocoa/Cocoa.h>
#include <functional>

@interface NCViewerSearchView : NSView

- (instancetype)init NS_UNAVAILABLE;
- (instancetype)initWithFrame:(NSRect)frame;

@property(nonatomic, readonly) NSSearchField *searchField;
@property(nonatomic, readonly) NSProgressIndicator *progressIndicator;
@property(nonatomic, readonly) NSTextField *statusLabel;
@property(nonatomic, readonly) NSButton *regexButton;
@property(nonatomic, readonly) NSButton *previousButton;
@property(nonatomic, readonly) NSButton *nextButton;
@property(nonatomic, readonly) NSButton *closeButton;
@property(nonatomic) std::function<void()> onClose;

@end
