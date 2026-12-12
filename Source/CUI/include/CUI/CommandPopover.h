// Copyright (C) 2024-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once
#include <Cocoa/Cocoa.h>

@class NCCommandPopover;
@class NCCommandPopoverItem;

// Controls the horizontal alignment of the popover window relative to the positioning rectangle
enum class NCCommandPopoverAlignment : uint8_t {
    Left = 0,
    Center = 1,
    Right = 2
};

// NCCommandPopoverItem mimics the semantics of NSMenuItem but for NCCommandPopover instead
@interface NCCommandPopoverItem : NSObject

- (instancetype _Nonnull)init;

+ (instancetype _Nonnull)separatorItem;

+ (instancetype _Nonnull)sectionHeaderWithTitle:(NSString *_Nonnull)_title;

@property(nonatomic, copy) NSString *_Nonnull title;

@property(nonatomic, nullable, copy) NSString *toolTip;

@property(nonatomic, nullable, strong) NSImage *image;

@property(nonatomic, nullable, weak) id target;

@property(nonatomic, nullable) SEL action;

@property(nonatomic) NSInteger tag;

@property(nonatomic, nullable, strong) id representedObject;

@property(nonatomic, readonly) bool separatorItem;

@property(nonatomic, readonly) bool sectionHeader;

// An optional text shown right-aligned next to the title, e.g. a keyboard shortcut like "⇧⌘C". Nil by default.
@property(nonatomic, nullable, copy) NSString *shortcut;

// A disabled item is shown greyed out and can be selected but not triggered. True by default.
@property(nonatomic, getter=isEnabled) bool enabled;

@end

@protocol NCCommandPopoverDelegate <NSObject>
@optional
// Called after the popover is closed due to any reason.
- (void)commandPopoverDidClose:(NCCommandPopover *_Nonnull)_popover;

// Give the delegate first refusal on the popover window's key equivalents.
- (bool)commandPopover:(NCCommandPopover *_Nonnull)_popover performKeyEquivalent:(NSEvent *_Nonnull)_event;

// If implemented, the returned items are shown instead of the regular ones filtered by title. The delegate also
// receives the empty search string when the user clears the search.
- (NSArray<NCCommandPopoverItem *> *_Nonnull)commandPopover:(NCCommandPopover *_Nonnull)_popover
                                       itemsForSearchString:(NSString *_Nonnull)_search;
@end

@interface NCCommandPopover : NSObject <NSWindowDelegate>

- (instancetype _Nonnull)init NS_UNAVAILABLE;
- (instancetype _Nonnull)initWithTitle:(NSString *_Nonnull)_title;

// Adds a new item to be shown in the list later
- (void)addItem:(NCCommandPopoverItem *_Nonnull)_newItem;

// Shows the popover positioning it under the specified rectangle of a particular view.
// Can be aligned horizontally.
- (void)showRelativeToRect:(NSRect)_positioning_rect
                    ofView:(NSView *_Nonnull)_positioning_view
                 alignment:(NCCommandPopoverAlignment)_alignment;

- (void)close;

// Re-filter the current query, keeping the selected item if it is still present.
- (void)reloadSearchResults;

// Return focus to the search field after an accessory control is used.
- (void)focusSearchField;

// Select the first row of the next (positive) or previous (negative) section. Rows before the first section header
// form a section too. Does nothing when there is no such section.
- (void)moveSelectionToSectionBy:(long)_direction;

// Select the last row of the current section (positive) or its first row (negative), or of the next or previous
// section when the selection is already there.
- (void)moveSelectionToSectionEndBy:(long)_direction;

// The popover's window while it is shown.
@property(nonatomic, readonly, nullable) NSWindow *window;

@property(nonatomic, nullable, weak) id<NCCommandPopoverDelegate> delegate;

// An optional row between the search field and results. Set it before showing the popover.
@property(nonatomic, nullable, strong) NSView *searchAccessoryView;

// The minimum width of the titles column, useful when the items can change while searching. Zero by default.
@property(nonatomic) double minimumTitleWidth;

// Whether the first items can be triggered with the 1...9, 0, -, = keys while the search string is empty.
// True by default. Should be turned off if the user is expected to search by typing digits.
@property(nonatomic) bool allowsNumericHotkeys;

// Whether the Space key is typed into the search string instead of triggering the selected item. False by default.
@property(nonatomic) bool allowsSpacesInSearch;

// The maximum number of rows shown at once, the rest of the list can be scrolled. 30 by default.
@property(nonatomic) size_t maximumVisibleRows;

// Whether the mouse pointer changes the selected row only when it actually moves. False by default.
// If turned on, the popover opens with the first row selected even if the pointer happens to be over another one,
// rows that move under a stationary pointer (e.g. while the list is filtered or resized) don't get selected, and the
// selection stays when the pointer leaves the list. This keeps Return triggering the row the user has last seen
// selected. If turned off, the row under the pointer is selected on opening and the selection is cleared when the
// pointer leaves the list.
@property(nonatomic) bool hoverSelectsRowsOnlyOnMovement;

// Whether the search field receives the initial focus instead of the list. False by default.
// Search palettes should enable this to use AppKit's text editing, paste and input methods from the first keypress.
@property(nonatomic) bool focusesSearchField;

@end
