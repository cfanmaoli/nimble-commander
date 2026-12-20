// Copyright (C) 2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#pragma once

#include <Cocoa/Cocoa.h>
#include <CUI/OverlayScrollView.h>

NS_ASSUME_NONNULL_BEGIN

// Single source of truth for Settings panel colors (shared between Swift shell and ObjC++ panes).
@interface NCSettingsPalette : NSObject
@property(class, nonatomic, readonly) NSColor *sidebarBackground;
@property(class, nonatomic, readonly) NSColor *detailBackground;
@property(class, nonatomic, readonly) NSColor *cardBackground;
@property(class, nonatomic, readonly) NSColor *cardBorder;
@property(class, nonatomic, readonly) NSColor *divider;
@property(class, nonatomic, readonly) NSColor *accentBar;
@property(class, nonatomic, readonly) NSColor *rowSelection;
@property(class, nonatomic, readonly) NSColor *rowSelectionBorder;
@property(class, nonatomic, readonly) NSColor *rowHover;
@property(class, nonatomic, readonly) NSColor *searchBackground;
@property(class, nonatomic, readonly) NSColor *searchBorder;
@property(class, nonatomic, readonly) NSColor *badgeBackground;
@property(class, nonatomic, readonly) NSColor *primaryText;
@property(class, nonatomic, readonly) NSColor *selectedText;
@property(class, nonatomic, readonly) NSColor *selectedIcon;
@property(class, nonatomic, readonly) NSColor *navText;
@property(class, nonatomic, readonly) NSColor *navIcon;
@property(class, nonatomic, readonly) NSColor *secondaryText;
@property(class, nonatomic, readonly) NSColor *mutedText;
@property(class, nonatomic, readonly) NSColor *sectionHeaderText;
@end

// Protocol implemented by Settings pane views that adapt dynamically to the detail column width and height.
@protocol NCSettingsResponsiveView <NSObject>
- (void)settingsLayoutForWidth:(CGFloat)_width minimumHeight:(CGFloat)_minimum_height;
@end

// Bold section title rendered above an NCSettingsCard; also serves as a search breadcrumb.
@interface NCSettingsSectionHeader : NSTextField
+ (instancetype)headerWithTitle:(NSString *)_title;
@end

// Wrapping secondary caption used for row subtitles and card footers.
@interface NCSettingsCaptionLabel : NSTextField
+ (instancetype)captionWithText:(NSString *)_text;
@end

// Studio-style page header (title + short description) displayed at the top of form panes.
@interface NCSettingsPageHeaderView : NSView
- (void)setTitle:(NSString *)_title subtitle:(nullable NSString *)_subtitle;
- (void)updateWrapWidth:(CGFloat)_width;
@end

// Single full-width row inside an NCSettingsCard: left title (+ optional subtitle), right trailing control.
@interface NCSettingsRow : NSView

@property(nonatomic, readonly) NSTextField *titleLabel;
@property(nonatomic, readonly, nullable) NCSettingsCaptionLabel *subtitleLabel;
@property(nonatomic, readonly, nullable) NSView *trailingView;

+ (instancetype)rowWithTitle:(NSString *)_title
                    subtitle:(nullable NSString *)_subtitle
                trailingView:(nullable NSView *)_trailing_view;

+ (NSButton *)destructiveButtonWithTitle:(NSString *)_title target:(nullable id)_target action:(nullable SEL)_action;

- (void)updateWrapWidthForRowWidth:(CGFloat)_row_width;
- (void)highlightBriefly;

@end

// Crisp studio grouped card with subtle 1pt border and inset row separators.
@interface NCSettingsCard : NSView

- (void)addRow:(NSView *)_row;
- (void)addRows:(NSArray<NSView *> *)_rows;
- (void)updateWrapWidthsForCardWidth:(CGFloat)_card_width;
+ (NSView *)hairlineSeparator;

@end

// Flipped responsive vertical form container for modern grouped-card Settings panes.
@interface NCSettingsFormView : NSView <NCSettingsResponsiveView>

- (instancetype)initWithInitialWidth:(CGFloat)_width;

- (void)setPageTitle:(nullable NSString *)_title subtitle:(nullable NSString *)_subtitle;

- (void)addSectionWithTitle:(nullable NSString *)_title
                       card:(NCSettingsCard *)_card
                     footer:(nullable NSString *)_footer;

- (void)addFullWidthView:(NSView *)_view topSpacing:(CGFloat)_top_spacing;

- (void)setFlexibleHeightConstraint:(NSLayoutConstraint *)_constraint minimumHeight:(CGFloat)_min_height;

- (void)settingsLayoutForWidth:(CGFloat)_width minimumHeight:(CGFloat)_minimum_height;
- (void)relayout;

@end

// Rounded Studio-styled scroll view for tables/outlines that updates card background and border
// dynamically across Light and Dark appearances.
@interface NCSettingsTableScrollView : NCOverlayScrollView
@property(nonatomic) CGFloat cornerRadius;
- (instancetype)initWithDocumentView:(NSView *)_document_view;
@end

// Wraps full-bleed / master-detail pane views (Themes, Hotkeys, Editors, Tools, etc.) so they fill
// the detail pane smoothly while respecting minimum bounds and consistent margins.
@interface NCSettingsResponsiveContainerView : NSView <NCSettingsResponsiveView>

- (instancetype)initWithContentView:(NSView *)_content
                       minimumWidth:(CGFloat)_min_width
                      minimumHeight:(CGFloat)_min_height
                             insets:(NSEdgeInsets)_insets;

@end

#ifdef __cplusplus
// Displays a standardized destructive confirmation modal alert with non-default OK and Cancel buttons.
BOOL NCSettingsConfirmDestructive(NSString *_message, NSString *_Nullable _informative);
#endif

NS_ASSUME_NONNULL_END
