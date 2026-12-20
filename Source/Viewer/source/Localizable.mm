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
    return NSLocalizedString(@"Find Previous (⇧⌘G)", "Tooltip for previous match button in internal viewer search");
}

NSString *ViewControllerFindNextTooltip()
{
    return NSLocalizedString(@"Find Next (⌘G)", "Tooltip for next match button in internal viewer search");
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

} // namespace nc::viewer::localizable
