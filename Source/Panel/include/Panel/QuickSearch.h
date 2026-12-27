// Copyright (C) 2018-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once

#include <Config/Config.h>
#include <Panel/PanelViewKeystrokeSink.h>
#include <chrono>

namespace nc::panel {
namespace data {
class Model;
}

namespace QuickSearch {

enum class KeyModif : int8_t { // persistancy-bound values, don't change it
    WithAlt = 0,
    WithCtrlAlt = 1,
    WithShiftAlt = 2,
    WithoutModif = 3,
    Disabled = 4
};

constexpr auto g_ConfigWhereToFind = "filePanel.quickSearch.whereToFind";
constexpr auto g_ConfigIsSoftFiltering = "filePanel.quickSearch.softFiltering";
constexpr auto g_ConfigTypingView = "filePanel.quickSearch.typingView";
constexpr auto g_ConfigKeyOption = "filePanel.quickSearch.keyOption";
constexpr auto g_ConfigIgnoreCharacters = "filePanel.quickSearch.ignoreCharacters";

inline constexpr std::chrono::nanoseconds g_SoftFilteringTimeout = std::chrono::seconds{4};
inline constexpr std::chrono::nanoseconds g_BackspaceAfterDiscardGuard = std::chrono::milliseconds{250};

[[nodiscard]] KeyModif KeyModifFromInt(int _k) noexcept;
[[nodiscard]] bool IsQuickSearchModifier(NSUInteger _modif, KeyModif _mode) noexcept;
[[nodiscard]] bool IsQuickSearchStringCharacter(NSString *_s);
[[nodiscard]] bool IsBackspace(NSString *_s) noexcept;
[[nodiscard]] bool IsLeft(NSString *_s) noexcept;
[[nodiscard]] bool IsRight(NSString *_s) noexcept;
[[nodiscard]] bool IsUp(NSString *_s) noexcept;
[[nodiscard]] bool IsDown(NSString *_s) noexcept;
[[nodiscard]] NSString *ModifyStringByKeyDownString(NSString *_str, NSString *_key);

} // namespace QuickSearch
} // namespace nc::panel

@class NCPanelQuickSearch;

@protocol NCPanelQuickSearchDelegate <NSObject>
@required

- (int)quickSearchNeedsCursorPosition:(NCPanelQuickSearch *)_qs;
- (void)quickSearch:(NCPanelQuickSearch *)_qs wantsToSetCursorPosition:(int)_cursor_position;
- (void)quickSearchHasChangedVolatileData:(NCPanelQuickSearch *)_qs;
- (void)quickSearchHasUpdatedData:(NCPanelQuickSearch *)_qs;
- (void)quickSearch:(NCPanelQuickSearch *)_qs wantsToSetSearchPrompt:(NSString *)_prompt withMatchesCount:(int)_count;

@end

@interface NCPanelQuickSearch : NSObject <NCPanelViewKeystrokeSink>

- (instancetype)initWithData:(nc::panel::data::Model &)_data
                    delegate:(NSObject<NCPanelQuickSearchDelegate> *)_delegate
                      config:(nc::config::Config &)_config;

- (void)setSearchCriteria:(NSString *)_request; // pass nil to discard filtering
- (NSString *)searchCriteria;                   // will return nil if there's no filtering

// Notifies the QuickSearch that the associated Model has reloaded its data.
// Potentially causes to update the search prompt UI
- (void)dataUpdated;

@end
