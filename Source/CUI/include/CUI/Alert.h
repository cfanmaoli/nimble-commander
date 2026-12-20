// Copyright (C) 2017-2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#pragma once

#include <Cocoa/Cocoa.h>

// this class has two purposes:
// 1. it allows focus movement via arrow keys
// 2. it sets an appropriate appearance
// full mimic of NSAlert's interface:
@interface NCAlert : NSObject
NS_ASSUME_NONNULL_BEGIN

+ (NCAlert *)alertWithError:(NSError *)error;
- (instancetype)init;

@property NSString *messageText;
@property NSString *informativeText;
@property(nullable) NSImage *icon;

- (NSButton *)addButtonWithTitle:(NSString *)title;
@property(readonly) NSArray<NSButton *> *buttons;

@property BOOL showsHelp;
@property(nullable) NSString *helpAnchor;
@property NSAlertStyle alertStyle;
@property(nullable) NSView *accessoryView;

- (NSModalResponse)runModal;
- (void)beginSheetModalForWindow:(NSWindow *)sheetWindow
               completionHandler:(void (^__nullable)(NSModalResponse returnCode))handler;

@property(readonly) NSWindow *window;
NS_ASSUME_NONNULL_END
@end
