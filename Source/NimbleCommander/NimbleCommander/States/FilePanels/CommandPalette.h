// Copyright (C) 2026 The Das Commander contributors. Subject to GNU General Public License version 3.
#pragma once

#include <Cocoa/Cocoa.h>
#include <Utility/ActionShortcut.h>

#include <cstddef>
#include <optional>
#include <span>
#include <string>
#include <string_view>
#include <vector>

namespace nc::utility {
class ActionsShortcutsManager;
}

// The model behind the command palette: collecting the commands from a menu, matching a search string against them
// and ranking the results. It doesn't depend on any UI and is covered by unit tests.
namespace nc::panel::command_palette {

// The separator between the components of a command's menu path, e.g. "View › Sorting › By Name".
inline constexpr std::u16string_view g_PathSeparator = u" › ";

// A menu item that can be run from the command palette.
struct MenuCommand {
    // The menu item itself, it's the one to be performed.
    NSMenuItem *item = nil;

    // The full path of the item, including the titles of the top-level menu and of the submenus,
    // e.g. "Command › Links › Create Symbolic Link".
    NSString *path = nil;

    // Whether the item was enabled after validating its menu.
    bool enabled = true;
};

struct CollectOptions {
    // Menus to skip together with all their items and submenus, e.g. the Services menu.
    std::span<NSMenu *const> excluded_menus;

    // Items to skip, e.g. the item that opens the command palette itself.
    std::span<NSMenuItem *const> excluded_items;

    // Whether to call -[NSMenu update] on every visited menu before reading the enabled state of its items.
    // The validation goes through the responder chain of the current key window.
    bool validate = true;

    // Payload-bearing menu items are normally excluded. This action can supply location snapshots.
    SEL location_action = nullptr;
};

// Walks the menu recursively and returns the items that can be run, in menu order.
// Skipped are: separators, hidden items, items with a custom view, items without an action or a title, submenu
// holders (their items are visited instead), the window list (items targeting an NSWindow) and items generated on the
// fly by menu delegates, which carry their payload in .representedObject (except the configured location action).
// The items of a submenu are only visited if its holder item is not hidden.
std::vector<MenuCommand> CollectMenuCommands(NSMenu *_menu, const CollectOptions &_options);

// Returns a human-readable shortcut of a menu item, e.g. "⇧⌘C" or "F5", or an empty string if it has none.
// If the item's tag is known to the shortcuts manager, its first shortcut from there is used, otherwise the item's
// key equivalent.
NSString *ShortcutTitle(NSMenuItem *_item, const nc::utility::ActionsShortcutsManager *_shortcuts_manager);

// Folds a string for matching: case-, diacritic- and width-insensitive.
std::u16string Fold(NSString *_string);

// Folds a search string and drops whitespace from it.
std::u16string FoldQuery(NSString *_query);

// Whether a search string has nothing to match, i.e. is empty or consists of whitespace only. Such a query shows the
// same list as an empty one.
bool IsBlankQuery(NSString *_query);

// Scores how well a folded query matches a folded text as a subsequence, the higher the better.
// Returns std::nullopt if the query is not a subsequence of the text. An empty query matches with zero score.
// Matches at the start of the text, at word starts and consecutive matches are preferred, gaps between the matched
// characters are penalized.
std::optional<int> FuzzyScore(std::u16string_view _query, std::u16string_view _text) noexcept;

// Returns the keys to remember the commands by as recently used, one per command: "tag:<tag>" if the item's tag is
// non-zero and not shared with another command, so that the key survives title changes such as "Show Hidden Files" /
// "Hide Hidden Files", and the full menu path otherwise.
std::vector<std::string> RecentKeys(std::span<const MenuCommand> _commands);

// Whether the action's shortcut works inside an open palette: the palette's own actions ("palette.*") and the
// shortcuts that close it or switch its target. These must differ from each other, but may repeat menu shortcuts.
bool IsPaletteHotkey(std::string_view _action) noexcept;

// Whether Settings may assign the shortcut to the action. The palette's own actions ("palette.*") work inside its
// search field, so their keys must not type or edit text: they need Command or Control, or a key such as an arrow or
// a function key. Other actions take any shortcut, and no shortcut is always allowed.
bool CanAssignShortcut(std::string_view _action, const nc::utility::ActionShortcut &_shortcut) noexcept;

// Whether an open palette passes a key that isn't one of its shortcuts on to its search field or list: text editing
// and navigation keys, e.g. Backspace, the arrows or F8, with any modifiers. Command with any other key, e.g. Cmd+O,
// Control with Return, Enter or Tab, and Control+Option with a character are refused. No key reaches the menus while
// the palette is open, so that e.g. Cmd+Backspace edits the search instead of moving the selected files to the Trash.
bool IsTypedPaletteKey(const nc::utility::ActionShortcut &_shortcut) noexcept;

// A command prepared for matching.
struct Candidate {
    // An empty key means the unfolded path.
    Candidate(NSString *_title, NSString *_path, bool _enabled = true, std::string _key = {});

    // Folded title of the menu item, e.g. "copy to...".
    std::u16string title;

    // The title folded the same way as the query, for exact matches.
    std::u16string exact_title;

    // Folded full path of the menu item, e.g. "command › copy to...".
    std::u16string path;

    // Pinyin initials of title/path for CJK/kana matching (preserving ASCII letters, digits, and separators);
    // empty when the corresponding string contains no CJK/kana characters.
    std::u16string title_pinyin;
    std::u16string path_pinyin;

    // An identifier of the command to remember it as recently used, see RecentKeys().
    std::string key;

    bool enabled = true;
};

// Returns the score of a folded query against a candidate, matching against its title first and against its full
// menu path otherwise. Matches in the title get a bonus over matches that need the menu path.
std::optional<int> CandidateScore(std::u16string_view _query, const Candidate &_candidate) noexcept;

// Returns the indices of the candidates matching the query, the best matches first.
// Enabled commands go before disabled ones, then exact titles, fuzzy score, shorter titles and menu order.
// An empty query matches everything in menu order.
std::vector<size_t> Rank(NSString *_query, std::span<const Candidate> _candidates);

// Bounded local history of results chosen in the palette. Times are seconds since the Unix epoch.
class SearchHistory
{
public:
    explicit SearchHistory(NSArray *_stored = nil);
    void Record(std::string_view _key, std::u16string_view _query, double _now);
    [[nodiscard]] NSArray *StoredVisits() const;

    struct Usage {
        int boost = 0;
        std::optional<size_t> last_query_match;
    };
    [[nodiscard]] Usage Relevance(std::string_view _key, std::u16string_view _query, double _now) const;

private:
    struct Visit {
        std::string key;
        std::u16string query;
        double time;
    };
    std::vector<Visit> m_Visits;
};

struct SearchRanking {
    std::vector<size_t> matches;
    std::optional<size_t> best_match;
};

// Exact names win first, then the latest choice for the same query. Only matching, enabled items
// can be the best match. A modest usage boost helps order the remaining fuzzy matches.
SearchRanking RankSearch(std::u16string_view _query,
                         std::span<const Candidate> _candidates,
                         const SearchHistory &_history,
                         double _now);

// An in-memory list of recently used commands, the most recent one first.
class RecentCommands
{
public:
    explicit RecentCommands(size_t _capacity = 8) noexcept;

    // Puts the command at the front of the list, removing the oldest one if the capacity is exceeded.
    void Add(std::string_view _key);

    [[nodiscard]] std::span<const std::string> Keys() const noexcept;

private:
    size_t m_Capacity;
    std::vector<std::string> m_Keys;
};

// The order of the commands to show for an empty query.
struct EmptyQueryOrder {
    // Indices of recently used commands that are enabled, the most recent first. Disabled ones stay in the others.
    std::vector<size_t> recent;

    // Indices of all other commands, in menu order.
    std::vector<size_t> others;
};

EmptyQueryOrder OrderForEmptyQuery(std::span<const Candidate> _candidates, const RecentCommands &_recent);

} // namespace nc::panel::command_palette
