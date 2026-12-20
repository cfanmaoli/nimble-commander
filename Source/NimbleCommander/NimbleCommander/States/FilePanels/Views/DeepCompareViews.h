// Copyright (C) 2026 The Das Commander contributors and Nimble Commander-Fork contributors.
// Subject to GNU General Public License version 3.
#pragma once

#include <Cocoa/Cocoa.h>

NS_ASSUME_NONNULL_BEGIN

namespace nc::panel::deep_compare_ui {

NSColor *DynamicColor(NSColor *_dark, NSColor *_light);
NSColor *CanvasBackgroundColor();
NSColor *CardBackgroundColor();
NSColor *CardBorderColor();
NSColor *HairlineDividerColor();
NSColor *TrayBackgroundColor();
NSColor *PillOnBackgroundColor();
NSColor *PillOnBorderColor();
NSColor *PillHoverBackgroundColor();
NSColor *PrimaryTextColor();
NSColor *SecondaryTextColor();
NSColor *MutedTextColor();
NSColor *GreenActionColor();
NSColor *GreenPillFillColor();
NSColor *BlueActionColor();
NSColor *BluePillFillColor();
NSColor *RedActionColor();
NSColor *RedPillFillColor();
NSColor *AmberConflictColor();
NSColor *AmberPillFillColor();
NSColor *GroupRowBackgroundColor();

} // namespace nc::panel::deep_compare_ui

@interface NCFolderSyncSurfaceView : NSView
@property(nonatomic, strong) NSColor *fillColor;
@property(nonatomic, strong, nullable) NSColor *strokeColor;
@property(nonatomic) CGFloat cornerRadiusValue;
@end

@interface NCFolderSyncFilterPillButton : NSButton
@property(nonatomic, strong, nullable) NSColor *activeTintColor;
- (void)syncContentAppearance;
@end

@interface NCFolderSyncCellView : NSTableCellView
@property(nonatomic, strong) NSColor *normalColor;
@end

@interface NCFolderSyncActionBadgeCellView : NSTableCellView
@property(nonatomic, strong) NCFolderSyncSurfaceView *badgeView;
@property(nonatomic, strong) NSColor *normalTextColor;
@property(nonatomic, strong, nullable) NSColor *normalPillFill;
- (void)applyStyle;
@end

@interface NCFolderSyncGroupRowView : NSTableRowView
@end

@protocol NCFolderSyncTableDelegate <NSObject>
- (void)syncTableToggleSpace:(NSTableView *)_table;
- (void)syncTableViewFocused:(NSTableView *)_table;
- (NSMenu *_Nullable)syncTableContextMenuForRow:(NSInteger)_row;
@end

@interface NCFolderSyncTableView : NSTableView
@property(nonatomic, weak, nullable) id<NCFolderSyncTableDelegate> syncDelegate;
@end

NS_ASSUME_NONNULL_END
