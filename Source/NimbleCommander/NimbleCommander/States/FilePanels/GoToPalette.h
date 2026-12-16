// Copyright (C) 2026 The Das Commander contributors. Subject to GNU General Public License version 3.
#pragma once

#include "CommandPalette.h"
#include "Favorites.h"
#include "PanelHistory.h"
#include <VFS/VFSPath.h>

#include <cstdint>
#include <variant>

namespace nc::panel::go_to_palette {

inline constexpr size_t g_MaxFavorites = 64;
inline constexpr size_t g_MaxHistory = 128;
inline constexpr size_t g_MaxFrecent = 64;
inline constexpr size_t g_MaxEntries = g_MaxFavorites + g_MaxHistory + g_MaxFrecent;
inline constexpr size_t g_MaxPathBytes = size_t{16} * 1024;
inline constexpr NSUInteger g_MaxMatchLength = 2048;
inline constexpr NSUInteger g_MaxQueryLength = 256;
inline constexpr NSUInteger g_MaxIndexedResults = 64;
inline constexpr NSUInteger g_MaxIndexedTokens = 8;
inline constexpr size_t g_MaxMatchCells = 8'000'000;

enum class Source : std::uint8_t {
    Favorite,
    History,
    Frecent,
    Indexed
};

using Destination =
    std::variant<std::shared_ptr<const FavoriteLocationsStorage::Location>, ListingPromise, vfs::VFSPath>;

struct Entry {
    // The original destination, including its host identity and unmodified path bytes.
    Destination destination;
    NSString *title = nil; // favorite alias or directory basename
    NSString *path = nil;  // complete host-qualified display path, also suitable for a tooltip
    Source source = Source::History;
};

struct Snapshot {
    std::vector<Entry> entries;
    std::vector<command_palette::Candidate> candidates; // same indices as entries; bounded matching text
};

// Main-thread only, like the source storage and History. Copies known metadata; never restores a host,
// enumerates a directory, checks existence, resolves a symlink or asks the system for a path's icon.
// Favorites come first, then this panel's history (newest first, without its current location), then frecents.
// Only uniform history listings are folders. Identity is exact; display/folded strings are never identity keys.
// Invalid or over-budget paths/display metadata are omitted; a destination is never shortened.
Snapshot Collect(const FavoriteLocationsStorage &_storage, const History &_history);

// Only explicit path prefixes switch the palette away from name search.
bool IsExplicitPath(NSString *_query);
std::optional<std::string> TypedPathBytes(NSString *_query, bool _native);

enum class IndexedMatch : std::uint8_t {
    Exact,
    Substring,
    AllWords,
};

// Local Spotlight scope. Uses NSMetadataQueryLocalComputerScope rather than
// NSMetadataQueryIndexedLocalComputerScope, which returns zero results on macOS.
NSArray<NSString *> *IndexedFolderSearchScopes();

// Parameterized literal filename predicates. Exact, contiguous substring, and multi-word
// all-words stages run in order so loose matches cannot crowd out exact or contiguous hits
// within the Spotlight candidate limit. AllWords returns nil unless the query has
// 2..g_MaxIndexedTokens whitespace-separated tokens.
NSPredicate *IndexedFolderPredicate(NSString *_query, IndexedMatch _match);
std::optional<IndexedMatch> NextIndexedMatch(IndexedMatch _match, NSString *_query);
std::vector<Entry>
IndexedFolders(NSArray<NSURL *> *_urls, NSString *_query, const VFSHostPtr &_host, const Snapshot &_known);

// Checks the raw query length before folding, then bounds its aggregate dynamic-programming work.
// The UI can use this to distinguish an over-budget query from an ordinary query with no matches.
bool QueryFitsBudget(NSString *_query, const Snapshot &_snapshot);

// Rejects an over-budget query, then reuses the command palette's ranking.
std::vector<size_t> Rank(NSString *_query, const Snapshot &_snapshot);

} // namespace nc::panel::go_to_palette
