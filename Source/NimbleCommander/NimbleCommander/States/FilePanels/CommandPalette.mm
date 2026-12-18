// Copyright (C) 2026 The Das Commander contributors. Subject to GNU General Public License version 3.
#include "CommandPalette.h"
#include <Utility/ActionShortcut.h>
#include <Utility/ActionsShortcutsManager.h>

#include <algorithm>
#include <cmath>
#include <limits>
#include <numeric>
#include <ranges>
#include <string>
#include <unordered_map>

namespace nc::panel::command_palette {

namespace {

// Scoring weights of FuzzyScore()
constexpr int g_MatchScore = 1;           // every matched character
constexpr int g_WordStartBonus = 10;      // a matched character at the start of a word
constexpr int g_TextStartBonus = 15;      // a matched character at the very start of the text
constexpr int g_ConsecutiveBonus = 8;     // a matched character right after the previous matched one
constexpr int g_GapPenalty = 1;           // every skipped character between two matched ones
constexpr int g_MaxLeadingGapPenalty = 5; // cap of the penalty for the characters before the first match
constexpr int g_TitleMatchBonus = 20;     // a match within the title rather than within the full menu path
constexpr int g_PinyinPenalty = 15;       // keeps literal matches ahead of equivalent pinyin-initials matches
constexpr int g_Impossible = std::numeric_limits<int>::min() / 2;
constexpr size_t g_MaxVisits = 64;
constexpr size_t g_MaxRecordedQueryLength = 128;
constexpr size_t g_MaxPinyinCacheEntries = 4096;
constexpr double g_Day = 24 * 60 * 60;

constexpr bool IsIdeograph(char16_t _c) noexcept
{
    return (_c >= 0x3040 && _c <= 0x30FF) || // hiragana, katakana
           (_c >= 0x3400 && _c <= 0x4DBF) || // CJK unified ideographs extension A
           (_c >= 0x4E00 && _c <= 0x9FFF) || // CJK unified ideographs
           (_c >= 0xF900 && _c <= 0xFAFF) || // CJK compatibility ideographs
           (_c >= 0xFF66 && _c <= 0xFF9F);   // halfwidth katakana
}

bool IsPinyinQuery(std::u16string_view _query) noexcept
{
    if( _query.empty() )
        return false;
    bool has_ascii_letter = false;
    for( const char16_t c : _query ) {
        if( c >= 0x80 )
            return false;
        if( c >= u'a' && c <= u'z' )
            has_ascii_letter = true;
    }
    return has_ascii_letter;
}

std::u16string BuildPinyinInitials(std::u16string_view _folded)
{
    const bool has_ideograph = std::ranges::any_of(_folded, IsIdeograph);
    if( !has_ideograph )
        return {};

    [[clang::no_destroy]] static thread_local std::unordered_map<std::u16string, std::u16string> cache;
    std::u16string key{_folded};
    if( const auto it = cache.find(key); it != cache.end() )
        return it->second;
    if( cache.size() >= g_MaxPinyinCacheEntries )
        cache.clear();

    std::u16string out;
    out.reserve(_folded.size());
    bool any_transliterated = false;

    const size_t len = _folded.size();
    size_t idx = 0;
    while( idx < len ) {
        if( !IsIdeograph(_folded[idx]) ) {
            out.push_back(_folded[idx]);
            ++idx;
            continue;
        }

        size_t end = idx;
        while( end < len && IsIdeograph(_folded[end]) )
            ++end;

        NSString *const run = [NSString stringWithCharacters:reinterpret_cast<const unichar *>(_folded.data() + idx)
                                                      length:end - idx];
        NSMutableString *const latin = [run mutableCopy];
        const bool ok =
            CFStringTransform((__bridge CFMutableStringRef)latin, nullptr, kCFStringTransformToLatin, false) &&
            CFStringTransform(
                (__bridge CFMutableStringRef)latin, nullptr, kCFStringTransformStripCombiningMarks, false);
        if( ok ) {
            NSArray<NSString *> *const syllables = [[latin lowercaseString] componentsSeparatedByString:@" "];
            for( NSString *syllable in syllables ) {
                if( syllable.length == 0 )
                    continue;
                const unichar first = [syllable characterAtIndex:0];
                if( first >= 'a' && first <= 'z' ) {
                    out.push_back(static_cast<char16_t>(first));
                    any_transliterated = true;
                }
            }
        }
        idx = end;
    }

    if( !any_transliterated )
        out.clear();
    cache.emplace(std::move(key), out);
    return out;
}

bool IsWordSeparator(char16_t _c) noexcept
{
    if( _c < 0x80 )
        return (_c < u'a' || _c > u'z') && (_c < u'A' || _c > u'Z') && (_c < u'0' || _c > u'9');
    return _c == u'›' || _c == u'…' || _c == u' ' || _c == u'–' || _c == u'—';
}

bool IsWordStart(std::u16string_view _text, size_t _idx) noexcept
{
    return !IsWordSeparator(_text[_idx]) && (_idx == 0 || IsWordSeparator(_text[_idx - 1]));
}

std::u16string ToU16(NSString *_string)
{
    if( _string == nil )
        return {};
    std::u16string result(_string.length, u'\0');
    [_string getCharacters:reinterpret_cast<unichar *>(result.data()) range:NSMakeRange(0, _string.length)];
    return result;
}

std::string ToUTF8(NSString *_string)
{
    if( _string == nil )
        return {};
    const char *const utf8 = _string.UTF8String;
    return utf8 ? std::string{utf8} : std::string{};
}

bool IsDynamicListItem(NSMenuItem *_item)
{
    // The window list in the Window menu.
    if( [_item.target isKindOfClass:NSWindow.class] )
        return true;
    // Items generated on the fly by menu delegates carry their payload, e.g. a favorite location or an external tool.
    if( _item.representedObject != nil )
        return true;
    return false;
}

void Collect(NSMenu *_menu, NSString *_path, const CollectOptions &_options, std::vector<MenuCommand> &_commands)
{
    if( _menu == nil || std::ranges::find(_options.excluded_menus, _menu) != _options.excluded_menus.end() )
        return;

    if( _options.validate )
        [_menu update];

    for( NSMenuItem *item in _menu.itemArray ) {
        if( item.isSeparatorItem || item.hidden || item.view != nil || item.title.length == 0 )
            continue;
        if( std::ranges::find(_options.excluded_items, item) != _options.excluded_items.end() )
            continue;

        NSString *const path =
            _path.length == 0
                ? item.title
                : [NSString stringWithFormat:@"%@%@%@",
                                             _path,
                                             [NSString stringWithCharacters:reinterpret_cast<const unichar *>(
                                                                                g_PathSeparator.data())
                                                                     length:g_PathSeparator.length()],
                                             item.title];

        if( item.submenu != nil ) {
            Collect(item.submenu, path, _options, _commands);
            continue;
        }

        if( item.action == nil || (IsDynamicListItem(item) && item.action != _options.location_action) )
            continue;

        _commands.push_back(MenuCommand{.item = item, .path = path, .enabled = static_cast<bool>(item.enabled)});
    }
}

} // namespace

std::vector<MenuCommand> CollectMenuCommands(NSMenu *_menu, const CollectOptions &_options)
{
    std::vector<MenuCommand> commands;
    if( _menu == nil )
        return commands;
    if( std::ranges::find(_options.excluded_menus, _menu) != _options.excluded_menus.end() )
        return commands;

    if( _options.validate )
        [_menu update];

    // The items of the root menu are the menu bar titles, e.g. "File" - they hold the actual menus.
    for( NSMenuItem *item in _menu.itemArray ) {
        if( item.hidden || item.isSeparatorItem )
            continue;
        if( item.submenu != nil ) {
            NSString *const title = item.submenu.title.length != 0 ? item.submenu.title : item.title;
            Collect(item.submenu, title, _options, commands);
        }
    }
    return commands;
}

NSString *ShortcutTitle(NSMenuItem *_item, const nc::utility::ActionsShortcutsManager *_shortcuts_manager)
{
    if( _item == nil )
        return @"";

    if( _shortcuts_manager != nullptr ) {
        if( const auto shortcuts = _shortcuts_manager->ShortcutsFromTag(static_cast<int>(_item.tag)) )
            return shortcuts->empty() ? @"" : shortcuts->front().PrettyString();
    }

    NSString *const key = _item.keyEquivalent;
    if( key.length != 1 )
        return @"";

    unichar ch = [key characterAtIndex:0];
    unsigned long long modifiers = _item.keyEquivalentModifierMask;
    // Reverse of what -[NSMenuItem nc_setKeyEquivalentWithShortcut:] does with Backspace and Delete.
    if( ch == 0x0008 )
        ch = 0x007F;
    else if( ch == 0x007F )
        ch = 0x7F28;
    else if( [NSCharacterSet.uppercaseLetterCharacterSet characterIsMember:ch] ) {
        // An uppercase key equivalent implies Shift.
        ch = [[key lowercaseString] characterAtIndex:0];
        modifiers |= NSEventModifierFlagShift;
    }
    return nc::utility::ActionShortcut(ch, modifiers).PrettyString();
}

std::u16string Fold(NSString *_string)
{
    if( _string == nil )
        return {};
    return ToU16([_string
        stringByFoldingWithOptions:NSCaseInsensitiveSearch | NSDiacriticInsensitiveSearch | NSWidthInsensitiveSearch
                            locale:nil]);
}

std::u16string FoldQuery(NSString *_query)
{
    std::u16string folded = Fold(_query);
    std::erase_if(folded, [](char16_t _c) {
        return [NSCharacterSet.whitespaceAndNewlineCharacterSet characterIsMember:static_cast<unichar>(_c)];
    });
    return folded;
}

bool IsBlankQuery(NSString *_query)
{
    return FoldQuery(_query).empty();
}

std::optional<int> FuzzyScore(std::u16string_view _query, std::u16string_view _text) noexcept
{
    const size_t n = _query.size();
    const size_t m = _text.size();
    if( n == 0 )
        return 0;
    if( n > m )
        return std::nullopt;

    const auto bonus = [&](size_t _j) {
        int score = g_MatchScore;
        if( IsWordStart(_text, _j) )
            score += g_WordStartBonus;
        if( _j == 0 )
            score += g_TextStartBonus;
        return score;
    };

    // prev[j] / cur[j] - the best score of matching the first i characters of the query with the last of them
    // matched at _text[j].
    std::vector<int> prev(m, g_Impossible);
    std::vector<int> cur(m, g_Impossible);

    for( size_t j = 0; j < m; ++j )
        if( _text[j] == _query[0] )
            prev[j] = bonus(j) - std::min(static_cast<int>(j) * g_GapPenalty, g_MaxLeadingGapPenalty);

    for( size_t i = 1; i < n; ++i ) {
        std::ranges::fill(cur, g_Impossible);
        // The best of prev[k] + k * g_GapPenalty over k <= j - 2, i.e. over the matches leaving a gap before j.
        int best_with_gap = g_Impossible;
        for( size_t j = i; j < m; ++j ) {
            if( j >= 2 && prev[j - 2] != g_Impossible )
                best_with_gap = std::max(best_with_gap, prev[j - 2] + (static_cast<int>(j - 2) * g_GapPenalty));
            if( _text[j] != _query[i] )
                continue;
            int best = g_Impossible;
            if( prev[j - 1] != g_Impossible )
                best = prev[j - 1] + g_ConsecutiveBonus;
            if( best_with_gap != g_Impossible ) // gap of (j - k - 1) characters
                best = std::max(best, best_with_gap - (static_cast<int>(j - 1) * g_GapPenalty));
            if( best != g_Impossible )
                cur[j] = best + bonus(j);
        }
        std::swap(prev, cur);
    }

    const int best = *std::ranges::max_element(prev);
    if( best == g_Impossible )
        return std::nullopt;
    return best;
}

bool IsPaletteHotkey(std::string_view _action) noexcept
{
    return _action.starts_with("palette.") || _action == "menu.command.command_palette" ||
           _action == "menu.command.panel_folder_palette" || _action == "menu.go.go_to_palette";
}

bool CanAssignShortcut(std::string_view _action, const nc::utility::ActionShortcut &_shortcut) noexcept
{
    if( !_action.starts_with("palette.") || !_shortcut || _shortcut.modifiers.is_command() ||
        _shortcut.modifiers.is_control() )
        return true;
    // Arrows, Home, End, Page Up/Down and the F keys, but not the forward delete, which edits the search.
    return _shortcut.unicode >= NSUpArrowFunctionKey && _shortcut.unicode <= NSModeSwitchFunctionKey &&
           _shortcut.unicode != NSDeleteFunctionKey;
}

bool IsTypedPaletteKey(const nc::utility::ActionShortcut &_shortcut) noexcept
{
    const bool function_key = _shortcut.unicode >= NSUpArrowFunctionKey && _shortcut.unicode <= NSModeSwitchFunctionKey;
    const bool backspace = _shortcut.unicode == NSDeleteCharacter || _shortcut.unicode == NSBackspaceCharacter;
    // Return, Enter and Tab with Control would run the selected result or move the focus.
    const bool runs = _shortcut.unicode == NSCarriageReturnCharacter || _shortcut.unicode == NSEnterCharacter ||
                      _shortcut.unicode == NSTabCharacter || _shortcut.unicode == NSBackTabCharacter;
    if( _shortcut.modifiers.is_control() && runs )
        return false;
    // Control+Option with a character has no text binding and would type a control character.
    if( _shortcut.modifiers.is_control() && _shortcut.modifiers.is_option() && !function_key )
        return false;
    return !_shortcut.modifiers.is_command() || function_key || backspace;
}

std::vector<std::string> RecentKeys(std::span<const MenuCommand> _commands)
{
    std::unordered_map<NSInteger, size_t> tag_counts;
    for( const MenuCommand &command : _commands )
        ++tag_counts[command.item.tag];

    std::vector<std::string> keys;
    keys.reserve(_commands.size());
    for( const MenuCommand &command : _commands ) {
        const NSInteger tag = command.item.tag;
        const bool unique_tag = tag != 0 && tag_counts[tag] == 1;
        keys.emplace_back(unique_tag ? "tag:" + std::to_string(tag) : ToUTF8(command.path));
    }
    return keys;
}

Candidate::Candidate(NSString *_title, NSString *_path, bool _enabled, std::string _key)
    : title(Fold(_title)), exact_title(FoldQuery(_title)), path(Fold(_path)), title_pinyin(BuildPinyinInitials(title)),
      path_pinyin(BuildPinyinInitials(path)), key(_key.empty() ? ToUTF8(_path) : std::move(_key)), enabled(_enabled)
{
}

std::optional<int> CandidateScore(std::u16string_view _query, const Candidate &_candidate) noexcept
{
    std::optional<int> score;
    if( const auto title_score = FuzzyScore(_query, _candidate.title) )
        score = *title_score + g_TitleMatchBonus;
    if( const auto path_score = FuzzyScore(_query, _candidate.path) )
        score = std::max(score.value_or(g_Impossible), *path_score);
    if( IsPinyinQuery(_query) ) {
        if( !_candidate.title_pinyin.empty() ) {
            if( const auto py_title_score = FuzzyScore(_query, _candidate.title_pinyin) )
                score = std::max(score.value_or(g_Impossible), *py_title_score + g_TitleMatchBonus - g_PinyinPenalty);
        }
        if( !_candidate.path_pinyin.empty() ) {
            if( const auto py_path_score = FuzzyScore(_query, _candidate.path_pinyin) )
                score = std::max(score.value_or(g_Impossible), *py_path_score - g_PinyinPenalty);
        }
    }
    return score;
}

std::vector<size_t> Rank(NSString *_query, std::span<const Candidate> _candidates)
{
    return RankSearch(FoldQuery(_query), _candidates, SearchHistory{}, 0.).matches;
}

SearchHistory::SearchHistory(NSArray *_stored)
{
    const NSUInteger from = _stored.count > g_MaxVisits ? _stored.count - g_MaxVisits : 0;
    for( NSUInteger index = from; index < _stored.count; ++index ) {
        id value = _stored[index];
        if( ![value isKindOfClass:NSDictionary.class] )
            continue;
        NSDictionary *const visit = value;
        id key = visit[@"key"];
        id query = visit[@"query"];
        id time = visit[@"time"];
        if( [key isKindOfClass:NSString.class] && [query isKindOfClass:NSString.class] &&
            [time isKindOfClass:NSNumber.class] ) {
            Record(ToUTF8(key), ToU16(query), [time doubleValue]);
        }
    }
}

void SearchHistory::Record(std::string_view _key, std::u16string_view _query, double _now)
{
    if( _key.empty() || !std::isfinite(_now) )
        return;
    // Long searches can still influence an item's general usage without retaining their text.
    if( _query.size() > g_MaxRecordedQueryLength )
        _query = {};
    m_Visits.push_back({.key = std::string{_key}, .query = std::u16string{_query}, .time = _now});
    if( m_Visits.size() > g_MaxVisits )
        m_Visits.erase(m_Visits.begin());
}

NSArray *SearchHistory::StoredVisits() const
{
    NSMutableArray *const visits = [NSMutableArray arrayWithCapacity:m_Visits.size()];
    for( const Visit &visit : m_Visits ) {
        NSString *const key = [NSString stringWithUTF8String:visit.key.c_str()];
        NSString *const query = [NSString stringWithCharacters:reinterpret_cast<const unichar *>(visit.query.data())
                                                        length:visit.query.size()];
        if( key != nil && query != nil )
            [visits addObject:@{@"key": key, @"query": query, @"time": @(visit.time)}];
    }
    return visits;
}

SearchHistory::Usage SearchHistory::Relevance(std::string_view _key, std::u16string_view _query, double _now) const
{
    Usage usage;
    for( size_t idx = 0; idx < m_Visits.size(); ++idx ) {
        const Visit &visit = m_Visits[idx];
        const double age = _now - visit.time;
        if( visit.key != _key || age < 0 || age > 30 * g_Day )
            continue;
        usage.boost += age <= 7 * g_Day ? 2 : 1;
        if( !_query.empty() && visit.query == _query )
            usage.last_query_match = idx;
    }
    usage.boost = std::min(usage.boost, 6);
    return usage;
}

SearchRanking RankSearch(std::u16string_view _query,
                         std::span<const Candidate> _candidates,
                         const SearchHistory &_history,
                         double _now)
{
    SearchRanking result;
    if( _query.empty() ) {
        result.matches.resize(_candidates.size());
        std::ranges::iota(result.matches, size_t{0});
        return result;
    }

    struct Scored {
        size_t index;
        int score;
        bool exact;
        std::optional<size_t> last_query_match;
    };
    std::vector<Scored> scored;
    scored.reserve(_candidates.size());
    for( size_t i = 0; i < _candidates.size(); ++i ) {
        const Candidate &candidate = _candidates[i];
        if( const auto score = CandidateScore(_query, candidate) ) {
            const auto usage = _history.Relevance(candidate.key, _query, _now);
            scored.push_back({.index = i,
                              .score = *score + usage.boost,
                              .exact = candidate.exact_title == _query,
                              .last_query_match = usage.last_query_match});
        }
    }

    std::ranges::stable_sort(scored, [&](const Scored &_lhs, const Scored &_rhs) {
        const Candidate &lhs = _candidates[_lhs.index];
        const Candidate &rhs = _candidates[_rhs.index];
        if( lhs.enabled != rhs.enabled )
            return lhs.enabled;
        if( _lhs.exact != _rhs.exact )
            return _lhs.exact;
        if( _lhs.last_query_match != _rhs.last_query_match )
            return _lhs.last_query_match > _rhs.last_query_match;
        if( _lhs.score != _rhs.score )
            return _lhs.score > _rhs.score;
        if( lhs.title.size() != rhs.title.size() )
            return lhs.title.size() < rhs.title.size();
        return _lhs.index < _rhs.index;
    });

    if( !scored.empty() && _candidates[scored.front().index].enabled &&
        (scored.front().exact || scored.front().last_query_match) )
        result.best_match = scored.front().index;
    result.matches.reserve(scored.size());
    for( const Scored &s : scored )
        result.matches.push_back(s.index);
    return result;
}

RecentCommands::RecentCommands(size_t _capacity) noexcept : m_Capacity(_capacity)
{
}

void RecentCommands::Add(std::string_view _key)
{
    if( m_Capacity == 0 )
        return;
    std::erase(m_Keys, _key);
    m_Keys.insert(m_Keys.begin(), std::string(_key));
    if( m_Keys.size() > m_Capacity )
        m_Keys.resize(m_Capacity);
}

std::span<const std::string> RecentCommands::Keys() const noexcept
{
    return m_Keys;
}

EmptyQueryOrder OrderForEmptyQuery(std::span<const Candidate> _candidates, const RecentCommands &_recent)
{
    EmptyQueryOrder order;
    std::vector<bool> is_recent(_candidates.size(), false);
    for( const std::string &key : _recent.Keys() ) {
        const auto it = std::ranges::find(_candidates, key, &Candidate::key);
        if( it != _candidates.end() && it->enabled ) {
            const size_t idx = static_cast<size_t>(std::distance(_candidates.begin(), it));
            if( !is_recent[idx] ) {
                is_recent[idx] = true;
                order.recent.push_back(idx);
            }
        }
    }
    for( size_t i = 0; i < _candidates.size(); ++i )
        if( !is_recent[i] )
            order.others.push_back(i);
    return order;
}

} // namespace nc::panel::command_palette
