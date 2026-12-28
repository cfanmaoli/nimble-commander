// Copyright (C) 2025 Michael Kazakov. Subject to GNU General Public License version 3.
#include <Viewer/Localizable.h>
#include "Internal.h"

// NB! Do NOT include this file into the unity build lest it break Xcode's automatic extraction of localizable strings.

namespace nc::viewer::localizable {

NSString *FooterSyntaxPlainText()
{
    return NSLocalizedString(@"Plain Text", "Menu element of language selection");
}

NSString *FooterModeTextTitle()
{
    return NSLocalizedString(@"Text", "Tooltip for menu element");
}

NSString *FooterModeHexTitle()
{
    return NSLocalizedString(@"Hex", "Tooltip for menu element");
}

NSString *FooterModePreviewTitle()
{
    return NSLocalizedString(@"Preview", "Tooltip for menu element");
}

NSString *FooterModeArchiveTitle()
{
    return NSLocalizedString(@"Archive", "Menu item title for archive contents viewer mode");
}

NSString *FooterModeTableTitle()
{
    return NSLocalizedString(@"Table", "Menu item title for CSV/TSV table viewer mode");
}

NSString *FooterModeTooltip()
{
    return NSLocalizedString(@"View mode", "Tooltip for the footer element");
}

NSString *FooterEncodingTooltip()
{
    return NSLocalizedString(@"File encoding", "Tooltip for the footer element");
}

NSString *FooterLanguageHighlightingTooltip()
{
    return NSLocalizedString(@"Language highlighting", "Tooltip for the footer element");
}

NSString *FooterWrapLinesTooltip()
{
    return NSLocalizedString(@"Wrap lines", "Tooltip for the footer element");
}

NSString *FooterFileSizeTooltip()
{
    return NSLocalizedString(@"File size", "Tooltip for the footer element");
}

NSString *FooterFilePositionTooltip()
{
    return NSLocalizedString(@"File position", "Tooltip for the footer element");
}

NSString *ViewControllerSearchInFilePlaceholder()
{
    return NSLocalizedString(@"Search in file", "Placeholder for search text field in internal viewer");
}

NSString *ViewControllerSearchInHexPlaceholder()
{
    return NSLocalizedString(@"Hex bytes (e.g. 4D 5A) or text",
                             "Placeholder for search text field in internal viewer hex mode");
}

NSString *ViewControllerSearchInArchivePlaceholder()
{
    return NSLocalizedString(@"Filter archive entries",
                             "Placeholder for search text field in internal viewer archive mode");
}

NSString *ViewControllerSearchInTablePlaceholder()
{
    return NSLocalizedString(@"Search in table", "Placeholder for search text field in internal viewer table mode");
}

NSString *ViewControllerGoToRowTitle()
{
    return NSLocalizedString(@"Row", "Go to row option in internal viewer table mode");
}

NSString *ViewControllerCaseSensitiveSearchMenuTitle()
{
    return NSLocalizedString(@"Case-sensitive search", "Menu item option in internal viewer search");
}

NSString *ViewControllerFindWholePhraseMenuTitle()
{
    return NSLocalizedString(@"Find whole phrase", "Menu item option in internal viewer search");
}

NSString *ViewControllerRegexSearchMenuTitle()
{
    return NSLocalizedString(@"Regular expression", "Menu item option in internal viewer search");
}

NSString *ViewControllerFindPreviousTooltip()
{
    return NSLocalizedString(@"Find Previous", "Tooltip for previous match button in internal viewer search");
}

NSString *ViewControllerFindNextTooltip()
{
    return NSLocalizedString(@"Find Next", "Tooltip for next match button in internal viewer search");
}

NSString *ViewControllerRegexTooltip()
{
    return NSLocalizedString(@"Regular Expression", "Tooltip for regex toggle button in internal viewer search");
}

NSString *ViewControllerSearchNotFoundStatus()
{
    return NSLocalizedString(@"Not found", "Status text in internal viewer search when no match is found");
}

NSString *ViewControllerSearchInvalidRegexStatus()
{
    return NSLocalizedString(@"Invalid regex", "Status text in internal viewer search when regex is invalid");
}

NSString *ViewControllerClearRecentsMenuTitle()
{
    return NSLocalizedString(@"Clear Recents", "Menu item title in internal viewer search");
}

NSString *ViewControllerRecentSearchesMenuTitle()
{
    return NSLocalizedString(@"Recent Searches", "Menu item title in internal viewer search");
}

NSString *ViewControllerRecentsMenuTitle()
{
    return NSLocalizedString(@"Recents", "Menu item title in internal viewer search");
}

NSString *ViewControllerTitleFormat()
{
    return NSLocalizedString(@"File View - %@", "Window title for internal file viewer");
}

NSString *ViewControllerOpeningFileTitle()
{
    return NSLocalizedString(@"Opening file...", "Title for process sheet when opening a vfs file");
}

NSString *HexRulerOffsetTitle()
{
    return NSLocalizedString(@"Offset", "Column ruler title for byte offset column in hex viewer");
}

NSString *HexRulerDecodedTitle()
{
    return NSLocalizedString(@"Decoded", "Column ruler title for decoded text column in hex viewer");
}

NSString *HexFooterAutoTitle()
{
    return NSLocalizedString(@"Auto", "Automatic bytes-per-row option in hex viewer");
}

NSString *HexFooterBytesPerRowTooltip()
{
    return NSLocalizedString(@"Bytes per row", "Tooltip for hex viewer bytes-per-row selector");
}

NSString *HexFooterInspectorTooltip()
{
    return NSLocalizedString(@"Toggle Data Inspector", "Tooltip for hex viewer data inspector toggle button");
}

NSString *HexInspectorHideTooltip()
{
    return NSLocalizedString(@"Hide Data Inspector", "Tooltip for hex viewer data inspector collapse button");
}

NSString *HexInspectorEndianTooltip()
{
    return NSLocalizedString(@"Byte order (Little-Endian / Big-Endian)",
                             "Tooltip for hex viewer data inspector endianness toggle");
}

NSString *HexMenuCopyHexTitle()
{
    return NSLocalizedString(@"Copy as Hex", "Hex viewer context menu item");
}

NSString *HexMenuCopyCompactHexTitle()
{
    return NSLocalizedString(@"Copy as Compact Hex", "Hex viewer context menu item");
}

NSString *HexMenuCopyTextTitle()
{
    return NSLocalizedString(@"Copy as Text", "Hex viewer context menu item");
}

NSString *HexMenuCopyCArrayTitle()
{
    return NSLocalizedString(@"Copy as C Byte Array", "Hex viewer context menu item");
}

NSString *HexMenuCopyOffsetTitle()
{
    return NSLocalizedString(@"Copy Offset", "Hex viewer context menu item");
}

NSString *HexMenuSelectionNotLoadedTitle()
{
    return NSLocalizedString(@"Cannot copy: the entire selection is not loaded", "Hex viewer copy restriction");
}

NSString *HexMenuCopyClickedByteTitle()
{
    return NSLocalizedString(@"Copy Clicked Byte", "Hex viewer context menu submenu title");
}

NSString *HexMenuBytesPerRowTitle()
{
    return NSLocalizedString(@"Bytes per Row", "Hex viewer context menu submenu title");
}

NSString *HexMenuBytes8Title()
{
    return NSLocalizedString(@"8 Bytes", "Hex viewer context menu item");
}

NSString *HexMenuBytes16Title()
{
    return NSLocalizedString(@"16 Bytes", "Hex viewer context menu item");
}

NSString *HexMenuBytes32Title()
{
    return NSLocalizedString(@"32 Bytes", "Hex viewer context menu item");
}

NSString *HexMenuInspectorTitle()
{
    return NSLocalizedString(@"Data Inspector", "Hex viewer context menu item");
}

NSString *ArchiveColumnNameTitle()
{
    return NSLocalizedString(@"Name", "Archive viewer column header");
}

NSString *ArchiveColumnSizeTitle()
{
    return NSLocalizedString(@"Size", "Archive viewer column header");
}

NSString *ArchiveColumnModifiedTitle()
{
    return NSLocalizedString(@"Modified", "Archive viewer column header");
}

NSString *ArchiveBadgeEncryptedTitle()
{
    return NSLocalizedString(@"Encrypted", "Archive viewer encrypted badge");
}

NSString *ArchiveStatusInspecting()
{
    return NSLocalizedString(@"Inspecting archive…", "Archive viewer loading state");
}

NSString *ArchiveStatusEmptyTitle()
{
    return NSLocalizedString(@"Empty archive", "Archive viewer empty state title");
}

NSString *ArchiveStatusEmptyDetail()
{
    return NSLocalizedString(@"This archive contains no files or folders.", "Archive viewer empty state detail");
}

NSString *ArchiveStatusTruncatedTitle()
{
    return NSLocalizedString(@"Listing truncated", "Archive viewer all-omitted truncated state title");
}

NSString *ArchiveStatusTruncatedDetail()
{
    return NSLocalizedString(@"No entries could be shown within inspection safety limits.",
                             "Archive viewer all-omitted truncated state detail");
}

NSString *ArchiveStatusDeferredStreamingTitle()
{
    return NSLocalizedString(@"Large streaming archive", "Archive viewer deferred large streaming title");
}

NSString *ArchiveStatusDeferredRemoteTitle()
{
    return NSLocalizedString(@"Remote archive", "Archive viewer deferred remote archive title");
}

NSString *ArchiveStatusDeferredDetailFormat()
{
    return NSLocalizedString(@"Compressed size is %@. Listing contents requires reading the archive stream.",
                             "Archive viewer deferred scan detail");
}

NSString *ArchiveStatusEncryptedTitle()
{
    return NSLocalizedString(@"Encrypted Archive", "Archive viewer encrypted headers state title");
}

NSString *ArchiveStatusEncryptedDetail()
{
    return NSLocalizedString(
        @"Headers are password-protected. Press Enter in the panel to enter the password and browse.",
        "Archive viewer encrypted headers state detail");
}

NSString *ArchiveStatusNotArchiveTitle()
{
    return NSLocalizedString(@"Unable to inspect archive", "Archive viewer unsupported or corrupt archive title");
}

NSString *ArchiveStatusNotArchiveDetail()
{
    return NSLocalizedString(@"This file is not a valid or supported archive format.",
                             "Archive viewer unsupported or corrupt archive detail");
}

NSString *ArchiveStatusErrorTitle()
{
    return NSLocalizedString(@"Unable to inspect archive", "Archive viewer error state title");
}

NSString *ArchiveActionScanContents()
{
    return NSLocalizedString(@"Scan Contents", "Archive viewer action button");
}

NSString *ArchiveActionViewAsHex()
{
    return NSLocalizedString(@"View as Hex", "Archive viewer action button");
}

NSString *ArchiveActionQuickLook()
{
    return NSLocalizedString(@"Quick Look", "Archive viewer action button");
}

NSString *ArchiveMenuCopyPath()
{
    return NSLocalizedString(@"Copy Path", "Archive viewer context menu item");
}

NSString *ArchiveMenuCopyName()
{
    return NSLocalizedString(@"Copy Name", "Archive viewer context menu item");
}

NSString *ArchiveMenuExpandAll()
{
    return NSLocalizedString(@"Expand All", "Archive viewer context menu item");
}

NSString *ArchiveMenuCollapseAll()
{
    return NSLocalizedString(@"Collapse All", "Archive viewer context menu item");
}

NSString *ArchiveNoticeTruncatedFormat()
{
    return NSLocalizedString(@"Showing first %zu entries. Press Enter in the panel to browse the full archive.",
                             "Archive viewer truncation notice");
}

NSString *ArchiveNoticeEncryptedEntries()
{
    return NSLocalizedString(@"Contains encrypted entries. Press Enter in the panel to extract with a password.",
                             "Archive viewer encrypted entries notice");
}

NSString *ArchiveSummaryCountsFormat()
{
    return NSLocalizedString(@"%zu folders, %zu files", "Archive viewer summary counts");
}

NSString *ArchiveSummaryCountsTruncatedFormat()
{
    return NSLocalizedString(@"%zu+ folders, %zu+ files", "Archive viewer truncated summary counts");
}

NSString *ArchiveFilterMatchesFormat()
{
    return NSLocalizedString(@"%zu items", "Archive viewer filter match count");
}

NSString *ArchiveFilterNotFoundInPartialStatus()
{
    return NSLocalizedString(@"Not in listed items", "Archive viewer filter zero matches on truncated listing");
}

NSString *PreviewTooLargeStatus()
{
    return NSLocalizedString(@"Preview is unavailable for remote or archive files larger than 64 MB.",
                             "Status message when remote or archive file exceeds 64 MB Quick Look preview limit");
}

NSString *PreviewPreparingStatus()
{
    return NSLocalizedString(@"Preparing Quick Look preview…",
                             "Status message while extracting a remote or archive file for Quick Look preview");
}

NSString *PreviewPrepareFailedStatus()
{
    return NSLocalizedString(@"Unable to prepare Quick Look preview for this file.",
                             "Status message when extracting a remote or archive file for Quick Look preview fails");
}

NSString *TableDelimiterCommaTitle()
{
    return NSLocalizedString(@"Comma (,)", "CSV/TSV table viewer delimiter menu item");
}

NSString *TableDelimiterTabTitle()
{
    return NSLocalizedString(@"Tab (\\t)", "CSV/TSV table viewer delimiter menu item");
}

NSString *TableDelimiterSemicolonTitle()
{
    return NSLocalizedString(@"Semicolon (;)", "CSV/TSV table viewer delimiter menu item");
}

NSString *TableDelimiterPipeTitle()
{
    return NSLocalizedString(@"Pipe (|)", "CSV/TSV table viewer delimiter menu item");
}

NSString *TableDelimiterTooltip()
{
    return NSLocalizedString(@"Column delimiter", "Tooltip for CSV/TSV table viewer delimiter selector");
}

NSString *TableEncodingTooltip()
{
    return NSLocalizedString(@"Text encoding", "Tooltip for CSV/TSV table viewer encoding selector");
}

NSString *TableHeaderToggleTitle()
{
    return NSLocalizedString(@"Header", "Checkbox title in CSV/TSV table viewer to treat first row as header");
}

NSString *TableFreezeFirstColumnTitle()
{
    return NSLocalizedString(@"Freeze Col 1", "Checkbox title in CSV/TSV table viewer to freeze first column");
}

NSString *TableFilterPlaceholder()
{
    return NSLocalizedString(@"Filter rows…", "Placeholder for row filter field in CSV/TSV table viewer");
}

NSString *TableStatusRowsColsFormat()
{
    return NSLocalizedString(@"%llu rows · %zu cols", "Status summary in CSV/TSV table viewer");
}

NSString *TableStatusFilteredFormat()
{
    return NSLocalizedString(@"%llu / %llu rows · %zu cols", "Filtered status summary in CSV/TSV table viewer");
}

NSString *TableStatusIndexingFormat()
{
    return NSLocalizedString(@"Indexing %llu rows (%d%%)…", "Background indexing progress in CSV/TSV table viewer");
}

NSString *TableStatusSorting()
{
    return NSLocalizedString(@"Sorting…", "Status text while sorting CSV/TSV table viewer");
}

NSString *TableStatusFiltering()
{
    return NSLocalizedString(@"Filtering…", "Status text while filtering CSV/TSV table viewer");
}

NSString *TableStatusEmptyTitle()
{
    return NSLocalizedString(@"Empty table", "Empty state message in CSV/TSV table viewer");
}

NSString *TableStatusErrorTitle()
{
    return NSLocalizedString(@"Unable to read table", "Error state message in CSV/TSV table viewer");
}

NSString *TableDetailCopyTitle()
{
    return NSLocalizedString(@"Copy", "Copy button title in CSV/TSV table cell detail bar");
}

NSString *TableFooterPositionFormat()
{
    return NSLocalizedString(@"Row %llu / %llu", "Footer row position indicator in CSV/TSV table viewer");
}

NSString *TableMenuCopyCell()
{
    return NSLocalizedString(@"Copy Cell", "CSV/TSV table viewer context menu item");
}

NSString *TableMenuCopySelectionTSV()
{
    return NSLocalizedString(@"Copy Selection as TSV", "CSV/TSV table viewer context menu item");
}

NSString *TableMenuCopySelectionCSV()
{
    return NSLocalizedString(@"Copy Selection as CSV", "CSV/TSV table viewer context menu item");
}

NSString *TableMenuCopyRow()
{
    return NSLocalizedString(@"Copy Row", "CSV/TSV table viewer context menu item");
}

NSString *TableMenuCopyColumnHeader()
{
    return NSLocalizedString(@"Copy Column Header", "CSV/TSV table viewer context menu item");
}

NSString *TableMenuAutoFitColumn()
{
    return NSLocalizedString(@"Auto-Fit Column Width", "CSV/TSV table viewer context menu item");
}

NSString *TableMenuViewAsText()
{
    return NSLocalizedString(@"View as Text", "CSV/TSV table viewer context menu item");
}

} // namespace nc::viewer::localizable
