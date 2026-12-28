// Copyright (C) 2026 Nimble Commander-Fork contributors. Subject to GNU General Public License version 3.
#pragma once

#include <VFS/ArchiveInspection.h>
#include <VFS/FileWindow.h>
#include "Modes.h"
#include "ViewerImplementationProtocol.h"
#include <memory>

@class NCOverlayScrollView;

namespace nc::viewer {
class Theme;
}

@interface NCViewerArchiveModeView : NSView <NCViewerImplementationProtocol>

- (instancetype)init NS_UNAVAILABLE;
- (instancetype)initWithFrame:(NSRect)_frame NS_UNAVAILABLE;
- (instancetype)initWithFrame:(NSRect)_frame
                         file:(std::shared_ptr<nc::vfs::FileWindow>)_file
                        theme:(const nc::viewer::Theme &)_theme;

@property(nonatomic, copy) void (^onRequestModeSwitch)(nc::viewer::ViewMode _mode);
@property(nonatomic, copy) void (^onInspectionStateChanged)(void);
@property(nonatomic, readonly) NSResponder *keyboardResponder;
@property(nonatomic, readonly) size_t filteredMatchCount;
@property(nonatomic, readonly) bool isLoading;
@property(nonatomic, readonly) bool isFiltering;
@property(nonatomic, readonly) bool isTruncated;
@property(nonatomic, readonly) nc::vfs::ArchiveInspectionStatus status;
@property(nonatomic, readonly) size_t entryCount;
@property(nonatomic, readonly) NSOutlineView *outlineView;
@property(nonatomic, readonly) NCOverlayScrollView *scrollView;
@property(nonatomic, readonly) NSString *summaryText;
@property(nonatomic, readonly) NSString *stateCardTitle;
@property(nonatomic, readonly) size_t materializedOutlineNodeCount;

- (void)attachToNewFile:(std::shared_ptr<nc::vfs::FileWindow>)_file;
- (void)cancelInspection;
- (void)setFilterQuery:(NSString *)_query;
- (void)copy:(id)_sender;

@end
