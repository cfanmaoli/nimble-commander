// Copyright (C) 2016-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once
#import <Cocoa/Cocoa.h>

@class NCPanelBreadcrumbsView;

NS_ASSUME_NONNULL_BEGIN

@interface NCPanelPathBarView : NSView <NSTextViewDelegate, NSTextFieldDelegate>
@property(nonatomic, readonly) NCPanelBreadcrumbsView *breadcrumbsView;
@property(nonatomic, readonly) NSTextView *pathTextView;
@property(nonatomic, readonly) NSTextField *editTextField;
@property(nonatomic, readonly) NSButton *editCancelButton;
@property(nonatomic, readonly) NSTextField *editErrorLabel;
@property(nonatomic) bool fullPathSelectionActive;
@property(nonatomic, readonly) bool pathEditingActive;
@property(nonatomic, readonly, nullable) NSString *lastEditErrorMessage;

@property(nonatomic, copy, nullable) void (^onCancelFullPathSelection)();
// Called when the full path text stops being the first responder in its window (another view was focused by a
// click, a keyboard shortcut, the other panel or the terminal), so that the selection mode does not get stuck.
// Switching to another app keeps the selection, as it keeps the first responder.
@property(nonatomic, copy, nullable) void (^onFullPathTextResigned)();
@property(nonatomic, copy, nullable) void (^onCommitPathEdit)(NSString *rawInput);
@property(nonatomic, copy, nullable) void (^onCancelPathEdit)(bool restoreFocus);

- (void)enterFullPathSelectionWithString:(NSString *)path font:(NSFont *)font textColor:(NSColor *)textColor;
- (void)exitFullPathSelection;
- (void)enterPathEditingWithString:(NSString *)path font:(NSFont *)font textColor:(NSColor *)textColor;
- (void)exitPathEditing;
- (void)applyEditThemeFont:(NSFont *)font textColor:(NSColor *)textColor;
- (void)showPathEditError:(NSString *)message;
- (void)clearPathEditError;
- (void)syncPathTextViewVerticalAlignmentWithFont:(NSFont *)font;
@end

NS_ASSUME_NONNULL_END
