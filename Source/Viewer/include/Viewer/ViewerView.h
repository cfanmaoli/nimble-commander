// Copyright (C) 2013-2024 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once

#include <Utility/Encodings.h>
#include <VFS/ArchiveInspection.h>
#include <VFS/FileWindow.h>
#include "Modes.h"
#include "TextModeViewDelegate.h"
#include "HexModeViewDelegate.h"
#include <memory>
#include <optional>
#include <string>
#include <vector>

@class NCViewerFooter;
@class NCViewerSearchView;

namespace nc::utility {
class TemporaryFileStorage;
}
namespace nc::config {
class Config;
}
namespace nc::viewer {
class Theme;
class VFSPreviewCache;
} // namespace nc::viewer

namespace nc::viewer::hl {
class SettingsStorage;
}

@interface NCViewerView : NSView <NCViewerTextModeViewDelegate, NCViewerHexModeViewDelegate>

- (instancetype)init NS_UNAVAILABLE;
- (instancetype)initWithFrame:(NSRect)frame NS_UNAVAILABLE;
- (instancetype)initWithFrame:(NSRect)frame
                  tempStorage:(nc::utility::TemporaryFileStorage &)_temp_storage
                       config:(nc::config::Config &)_config
                        theme:(std::unique_ptr<nc::viewer::Theme>)_theme
         highlightingSettings:(nc::viewer::hl::SettingsStorage &)_hl_settings;

- (void)setFile:(std::shared_ptr<nc::vfs::FileWindow>)_file encodingHint:(nc::utility::Encoding)_encoding_hint;
- (void)setKnownFile:(std::shared_ptr<nc::vfs::FileWindow>)_file
            encoding:(nc::utility::Encoding)_encoding
                mode:(nc::viewer::ViewMode)_mode
            language:(const std::optional<std::string> &)_language;

// informs NCViewerView that a file window was changed completely, presumably reloaded afresh.
// the view should try to preserve its current visual state while rebuilding its backend structures.
- (void)replaceFile:(std::shared_ptr<nc::vfs::FileWindow>)_file;
- (void)replaceFile:(std::shared_ptr<nc::vfs::FileWindow>)_file
         targetMode:(std::optional<nc::viewer::ViewMode>)_target_mode;

/**
 * Releases any QuickLook preview item pointing at an unmounting volume while preserving in-memory Text/Hex state.
 */
- (void)releasePreviewForUnmountingMount:(std::string_view)_mount_path;

/**
 * Returns true if the active subview (Text/Hex) is currently scrolled to the very end of the file.
 */
- (bool)isAtTheEnd;

/**
 * This will reset the current viewer state.
 */
- (void)detachFromFile;

// Frontend section

/**
 * Setting how data backend should translate raw bytes into UniChars characters.
 * KVO-compatible.
 */
@property(nonatomic) nc::utility::Encoding encoding;

/**
 * Set if text presentation should fit lines into a view width to disable horiziontal scrolling.
 * That is done by breaking sentences by words wrapping.
 * KVO-compatible.
 */
@property(nonatomic) bool wordWrap;

/**
 * Visual presentation mode. Currently supports Text, Hex, Preview, Archive and Table.
 * KVO-compatible.
 */
@property(nonatomic) nc::viewer::ViewMode mode;

/**
 * Scroll position within whole file, now in a window
 * KVO-compatible.
 */
@property(nonatomic) uint64_t verticalPositionInBytes;

/**
 * Tried to verticalPositionInBytes.
 * KVO-compatible, read-only.
 */
@property(nonatomic, readonly) double verticalPositionPercentage;

/**
 * Selection in whole file, in raw bytes.
 * It may render to different variant within concrete file window position.
 * If set with improper range (larger than whole file), it will be implicitly trimmed
 */
@property(nonatomic) CFRange selectionInFile;

// Language for syntax highlighting in the text mode.
@property(nonatomic) std::string language;

// Hex viewer bytes-per-row mode and Data Inspector visibility.
@property(nonatomic) nc::viewer::HexBytesPerRowMode hexBytesPerRowMode;
@property(nonatomic) bool hexInspectorVisible;

// Secondary all-match highlight ranges (global byte offsets, sorted) shown during Viewer search.
- (void)setSearchHighlightRanges:(std::vector<CFRange>)_ranges;

// Applies a live substring filter when in Archive mode and returns the number of matching items.
- (size_t)setArchiveFilterQuery:(NSString *)_query;

// Archive mode inspection state and notification callbacks for keeping search status and mode switches synchronized.
@property(nonatomic, copy) void (^onArchiveStateChanged)(void);
@property(nonatomic, copy) void (^onRequestModeSwitch)(nc::viewer::ViewMode _mode);
@property(nonatomic, copy) void (^onTableSearchResultsChanged)
    (size_t current_index, size_t total_matches, bool capped, bool invalid_regex, NSString *error_message);
@property(nonatomic, readonly) bool isArchiveLoading;
@property(nonatomic, readonly) bool isArchiveFiltering;
@property(nonatomic, readonly) bool isArchiveTruncated;
@property(nonatomic, readonly) nc::vfs::ArchiveInspectionStatus archiveInspectionStatus;
@property(nonatomic, readonly) size_t archiveFilteredMatchCount;

// Returns the entry count when in Archive mode, or 0 otherwise.
- (size_t)archiveEntryCount;

// Scrolls to a 0-based display row when in Table mode.
- (void)scrollTableToRow:(uint64_t)_display_row;

// Runs a cell search when in Table mode.
- (void)setTableSearchQuery:(NSString *)_query
              caseSensitive:(bool)_case_sensitive
                    isRegex:(bool)_is_regex
                 completion:(void (^)(size_t current_index,
                                      size_t total_matches,
                                      bool capped,
                                      bool invalid_regex,
                                      NSString *error_message))_completion;

// Navigates to next/previous cell search match when in Table mode.
- (void)navigateTableSearchMatchForward:(bool)_forward
                             completion:(void (^)(size_t current_index, size_t total_matches, bool capped))_completion;

// Clears active cell search highlights when in Table mode.
- (void)clearTableSearch;

// Optional shared LRU cache for staging non-native VFS items to local temp files in Preview mode.
// When unset, NCViewerView lazily creates a private cache backed by the TemporaryFileStorage passed at init.
@property(nonatomic) std::shared_ptr<nc::viewer::VFSPreviewCache> previewCache;

- (void)scrollToVerticalPosition:(double)_p; // [0..1]
- (void)scrollToSelection;

/** Returns an object to be set as a first responder if the Viewer should have a focus. */
@property(nonatomic, readonly) NSResponder *keyboardResponder;

/** If set, NCViewerView will try to redirect performKeyEquivalent: to this responder. */
@property(nonatomic, weak) NSResponder *hotkeyDelegate;

@property(nonatomic, readonly) NCViewerFooter *footer;

@property(nonatomic, readonly) NCViewerSearchView *searchView;

@end
