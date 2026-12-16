// Copyright (C) 2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#pragma once

#include <Cocoa/Cocoa.h>

NS_ASSUME_NONNULL_BEGIN

@interface NCSettingsSearchMatch : NSObject
@property(nonatomic, readonly, copy) NSString *paneIdentifier;
@property(nonatomic, readonly, copy) NSString *paneTitle;
@property(nonatomic, readonly, copy) NSString *sectionTitle;
@property(nonatomic, readonly, copy) NSString *title;
@property(nonatomic, readonly, copy) NSString *subtitle;
@property(nonatomic, readonly, weak, nullable) NSView *targetView;
@property(nonatomic, readonly) NSInteger score;
@end

@interface NCSettingsSearchIndex : NSObject
- (void)reset;
- (void)indexPaneWithIdentifier:(NSString *)_identifier title:(NSString *)_title rootView:(NSView *)_root_view;
- (NSArray<NCSettingsSearchMatch *> *)matchesForQuery:(NSString *)_query;
@end

NS_ASSUME_NONNULL_END
