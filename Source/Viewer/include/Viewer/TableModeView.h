// Copyright (C) 2026 Nimble Commander-Fork contributors. Subject to GNU General Public License version 3.
#pragma once

#include <VFS/FileWindow.h>
#include "Modes.h"
#include "TableDocument.h"
#include "ViewerImplementationProtocol.h"
#include <memory>
#include <string_view>

namespace nc::viewer {
class Theme;
}

@interface NCViewerTableModeView : NSView <NCViewerImplementationProtocol>

- (instancetype)init NS_UNAVAILABLE;
- (instancetype)initWithFrame:(NSRect)_frame NS_UNAVAILABLE;
- (instancetype)initWithFrame:(NSRect)_frame
                         file:(std::shared_ptr<nc::vfs::FileWindow>)_file
                        theme:(const nc::viewer::Theme &)_theme;
- (instancetype)initWithFrame:(NSRect)_frame
                       source:(std::shared_ptr<nc::viewer::TableByteSource>)_source
                 filenameHint:(std::string_view)_filename_hint
                        theme:(const nc::viewer::Theme &)_theme;

@property(nonatomic, copy) void (^onRequestModeSwitch)(nc::viewer::ViewMode _mode);
@property(nonatomic, copy) void (^onFooterPositionChanged)(NSString *_position);
@property(nonatomic, copy) void (^onSearchResultsChanged)
    (size_t current_index, size_t total_matches, bool capped, bool invalid_regex, NSString *error_message);
@property(nonatomic, readonly) NSResponder *keyboardResponder;
@property(nonatomic, readonly) uint64_t displayRowCount;
@property(nonatomic, readonly) size_t columnCount;
@property(nonatomic, readonly) nc::viewer::TableDialect dialect;
@property(nonatomic, readonly) nc::viewer::TableSortSpec sortSpec;
@property(nonatomic, readonly) nc::viewer::TableCellCoord activeCell;
@property(nonatomic, readonly) bool hasSelection;
@property(nonatomic, readonly) bool freezeFirstColumn;
@property(nonatomic, readonly) bool detailBarVisible;
@property(nonatomic, readonly) NSString *detailBarText;
@property(nonatomic, readonly) NSView *gridCanvas;

- (void)attachToNewFile:(std::shared_ptr<nc::vfs::FileWindow>)_file;
- (void)cancelBackgroundWork;
- (void)setFreezeFirstColumn:(bool)_freeze;
- (void)setDelimiter:(char)_delimiter;
- (void)setTableEncoding:(nc::viewer::TableEncoding)_encoding;
- (void)setHasHeader:(bool)_has_header;
- (void)setFilterQuery:(NSString *)_query;
- (void)toggleSortForColumn:(size_t)_col;
- (void)scrollToRow:(uint64_t)_display_row;
- (void)scrollToVerticalFraction:(double)_fraction;
- (double)columnWidthAt:(size_t)_col;
- (void)autoFitColumn:(size_t)_col;
- (void)selectCellRow:(uint64_t)_row col:(size_t)_col;
- (void)selectRangeFromRow:(uint64_t)_r0 col:(size_t)_c0 toRow:(uint64_t)_r1 col:(size_t)_c1;
- (NSString *)copySelectionAsTSVString;
- (NSString *)copySelectionAsCSVString;
- (void)copy:(id)_sender;

- (void)setSearchQuery:(NSString *)_query
         caseSensitive:(bool)_case_sensitive
               isRegex:(bool)_is_regex
            completion:(void (^)(size_t current_index,
                                 size_t total_matches,
                                 bool capped,
                                 bool invalid_regex,
                                 NSString *error_message))_completion;
- (void)navigateSearchMatchForward:(bool)_forward
                        completion:(void (^)(size_t current_index, size_t total_matches, bool capped))_completion;
- (void)clearSearch;

@end
