// Copyright (C) 2026 The Das Commander contributors. Subject to GNU General Public License version 3.
#pragma once

#include <Cocoa/Cocoa.h>

namespace nc::panel::cmdline {
class History;
}

@class NCCommandLineBar;

@protocol NCCommandLineBarDelegate <NSObject>

// Return was pressed with this text in the field.
- (void)commandLineBar:(NCCommandLineBar *)_bar didSubmitLine:(NSString *)_line;

// Escape was pressed.
- (void)commandLineBarDidCancel:(NCCommandLineBar *)_bar;

@end

// The Total Commander-style command line below the panels: the active panel's folder as a prompt, a single-line
// text field, and room for a short error message. Up and Down walk the history of entered lines; the history is
// shared, the position in it is the bar's own.
@interface NCCommandLineBar : NSView <NSTextFieldDelegate>

- (instancetype)initWithFrame:(NSRect)_frame NS_UNAVAILABLE;
- (instancetype)initWithCoder:(NSCoder *)_coder NS_UNAVAILABLE;
- (instancetype)initWithHistory:(const nc::panel::cmdline::History &)_history;

@property(nonatomic, weak) id<NCCommandLineBarDelegate> delegate;

// The folder shown in front of the field.
@property(nonatomic, copy) NSString *prompt;

// The text in the field. Setting it ends any walk through the history.
@property(nonatomic, copy) NSString *text;

// True while the field has the keyboard focus.
@property(nonatomic, readonly) bool isEditing;

// The height the bar needs when it is shown.
@property(nonatomic, readonly) double preferredHeight;

// Gives the keyboard focus to the field and puts the caret at the end of the text.
- (void)focus;

// Shows a short message next to the field until the text is changed.
- (void)showMessage:(NSString *)_message;
- (void)clearMessage;

@end
