// Copyright (C) 2026 The Das Commander contributors. Subject to GNU General Public License version 3.
#include "GoToPalette.h"
#include <Utility/StringExtras.h>
#include <VFS/Native.h>

#include <algorithm>
#include <array>
#include <string_view>
#include <tuple>
#include <unordered_set>

namespace nc::panel::go_to_palette {
namespace {

bool ValidDirectory(std::string_view _path)
{
    return !_path.empty() && _path.front() == '/' && _path.size() <= g_MaxPathBytes && !_path.contains('\0');
}

NSString *DisplayString(const std::string &_text)
{
    // Some remote/archive names are not UTF-8. The existing MacRoman fallback is display-only;
    // the bytes in Destination are preserved for navigation and identity.
    return [NSString stringWithUTF8StdStringFallback:_text] ?: @"";
}

NSString *Basename(const std::string &_path)
{
    std::string_view path = _path;
    while( path.size() > 1 && path.back() == '/' )
        path.remove_suffix(1);
    if( path == "/" )
        return @"/";
    return DisplayString(std::string{path.substr(path.find_last_of('/') + 1)});
}

NSString *MatchPrefix(NSString *_text)
{
    if( _text.length <= g_MaxMatchLength )
        return _text;
    // The range containing the first excluded code unit starts either on the boundary or before it.
    // Keeping only its prefix avoids splitting a surrogate pair or a composed character sequence.
    const NSRange boundary = [_text rangeOfComposedCharacterSequenceAtIndex:g_MaxMatchLength];
    return [_text substringToIndex:boundary.location];
}

void BoundFoldedText(std::u16string &_text)
{
    if( _text.size() <= g_MaxMatchLength )
        return;
    NSString *const string = [[NSString alloc] initWithCharacters:reinterpret_cast<const unichar *>(_text.data())
                                                           length:_text.size()];
    _text.resize([MatchPrefix(string) length]);
}

const ListingPromise::UniformListing *Uniform(const Destination &_destination)
{
    const auto *listing = std::get_if<ListingPromise>(&_destination);
    return listing ? std::get_if<ListingPromise::UniformListing>(&listing->Description()) : nullptr;
}

const std::string *NativePath(const Destination &_destination)
{
    if( const auto *location = std::get_if<std::shared_ptr<const FavoriteLocationsStorage::Location>>(&_destination) )
        return (*location)->hosts_stack.is_native() ? &(*location)->hosts_stack.path : nullptr;
    if( const auto *uniform = Uniform(_destination) ) {
        const char *const tag = uniform->promise.tag();
        if( tag != nullptr && std::string_view{tag} == VFSNativeHost::UniqueTag )
            return &uniform->directory;
    }
    if( const auto *path = std::get_if<vfs::VFSPath>(&_destination);
        path && path->Host() && path->Host()->IsNativeFS() )
        return &path->Path();
    return nullptr;
}

std::string_view WithoutTrailingSlash(std::string_view _path)
{
    while( _path.size() > 1 && _path.back() == '/' )
        _path.remove_suffix(1);
    return _path;
}

bool SameDestination(const Destination &_lhs, const Destination &_rhs)
{
    const auto *lhs_location = std::get_if<std::shared_ptr<const FavoriteLocationsStorage::Location>>(&_lhs);
    const auto *rhs_location = std::get_if<std::shared_ptr<const FavoriteLocationsStorage::Location>>(&_rhs);
    if( lhs_location && rhs_location && *lhs_location == *rhs_location )
        return true;

    if( const auto *lhs_uniform = Uniform(_lhs) )
        if( const auto *rhs_uniform = Uniform(_rhs); rhs_uniform && *lhs_uniform == *rhs_uniform )
            return true;

    const std::string *const lhs_native = NativePath(_lhs);
    const std::string *const rhs_native = NativePath(_rhs);
    return lhs_native && rhs_native && *lhs_native == *rhs_native;
}

void Append(Snapshot &_snapshot, Entry _entry)
{
    if( _snapshot.entries.size() >= g_MaxEntries )
        return;
    if( std::ranges::any_of(_snapshot.entries, [&](const Entry &_existing) {
            return SameDestination(_existing.destination, _entry.destination);
        }) )
        return;

    command_palette::Candidate candidate{MatchPrefix(_entry.title), MatchPrefix(_entry.path), true, "location"};
    // Folding can expand a character (e.g. a ligature), so bound the folded buffers too.
    BoundFoldedText(candidate.title);
    BoundFoldedText(candidate.exact_title);
    BoundFoldedText(candidate.path);
    _snapshot.candidates.emplace_back(std::move(candidate));
    _snapshot.entries.emplace_back(std::move(_entry));
}

void AppendLocation(Snapshot &_snapshot,
                    const std::shared_ptr<const FavoriteLocationsStorage::Location> &_location,
                    const std::string &_alias,
                    Source _source)
{
    if( !_location || !ValidDirectory(_location->hosts_stack.path) || _location->verbose_path.size() > g_MaxPathBytes ||
        _alias.size() > g_MaxPathBytes )
        return;
    const std::string &path = _location->verbose_path.empty() ? _location->hosts_stack.path : _location->verbose_path;
    Append(_snapshot,
           Entry{.destination = _location,
                 .title = _alias.empty() ? Basename(_location->hosts_stack.path) : DisplayString(_alias),
                 .path = DisplayString(path),
                 .source = _source});
}

} // namespace

Snapshot Collect(const FavoriteLocationsStorage &_storage, const History &_history)
{
    Snapshot snapshot;
    snapshot.entries.reserve(g_MaxEntries);
    snapshot.candidates.reserve(g_MaxEntries);

    const auto favorites = _storage.Favorites();
    for( size_t i = 0, count = std::min(favorites.size(), g_MaxFavorites); i < count; ++i )
        AppendLocation(snapshot, favorites[i].location, favorites[i].title, Source::Favorite);

    const auto history = _history.All();
    const ListingPromise *const current = _history.MostRecent();
    for( size_t i = 0, count = std::min(history.size(), g_MaxHistory); i < count; ++i ) {
        const ListingPromise &listing = history[history.size() - 1 - i].get();
        const auto *uniform = std::get_if<ListingPromise::UniformListing>(&listing.Description());
        if( !uniform || !uniform->promise || !ValidDirectory(uniform->directory) || (current && listing == *current) )
            continue;
        const std::string prefix = uniform->promise.verbose_title(); // cached VFS metadata, no restoration
        if( prefix.size() > g_MaxPathBytes - uniform->directory.size() )
            continue;
        Append(snapshot,
               Entry{.destination = listing,
                     .title = Basename(uniform->directory),
                     .path = DisplayString(prefix + uniform->directory),
                     .source = Source::History});
    }

    const auto frecent = _storage.FrecentlyUsed(static_cast<int>(g_MaxFrecent));
    for( size_t i = 0, count = std::min(frecent.size(), g_MaxFrecent); i < count; ++i )
        AppendLocation(snapshot, frecent[i], {}, Source::Frecent);

    return snapshot;
}

bool IsExplicitPath(NSString *_query)
{
    return [_query hasPrefix:@"/"] || [_query isEqualToString:@"~"] || [_query hasPrefix:@"~/"] ||
           [_query hasPrefix:@"./"] || [_query hasPrefix:@"../"] || [_query isEqualToString:@"."] ||
           [_query isEqualToString:@".."];
}

std::optional<std::string> TypedPathBytes(NSString *_query, bool _native)
{
    const unichar nul = 0;
    if( !IsExplicitPath(_query) || _query.length > g_MaxPathBytes ||
        [_query rangeOfString:[NSString stringWithCharacters:&nul length:1] options:NSLiteralSearch].location !=
            NSNotFound )
        return std::nullopt;

    if( _native ) {
        std::array<char, g_MaxPathBytes + 1> bytes;
        if( ![_query getFileSystemRepresentation:bytes.data() maxLength:bytes.size()] )
            return std::nullopt;
        return std::string{bytes.data()};
    }

    const char *const bytes = _query.UTF8String;
    if( bytes == nullptr )
        return std::nullopt;
    std::string path(bytes);
    return path.size() <= g_MaxPathBytes ? std::optional{std::move(path)} : std::nullopt;
}

NSArray<NSString *> *IndexedFolderSearchScopes()
{
    return @[NSMetadataQueryLocalComputerScope];
}

NSPredicate *IndexedFolderPredicate(NSString *_query, IndexedMatch _match)
{
    NSString *const trimmed = [_query stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if( trimmed.length < 2 || trimmed.length > g_MaxQueryLength || IsExplicitPath(trimmed) )
        return nil;
    if( _match == IndexedMatch::Exact )
        return [NSPredicate predicateWithFormat:@"kMDItemContentType == %@ AND %K ==[cd] %@",
                                                @"public.folder",
                                                NSMetadataItemFSNameKey,
                                                trimmed];
    if( _match == IndexedMatch::Substring )
        return [NSPredicate predicateWithFormat:@"kMDItemContentType == %@ AND %K CONTAINS[cd] %@",
                                                @"public.folder",
                                                NSMetadataItemFSNameKey,
                                                trimmed];
    NSArray<NSString *> *const parts =
        [trimmed componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSMutableArray<NSString *> *const tokens = [NSMutableArray arrayWithCapacity:parts.count];
    for( NSString *part in parts )
        if( part.length != 0 )
            [tokens addObject:part];
    if( tokens.count < 2 || tokens.count > g_MaxIndexedTokens )
        return nil;
    NSMutableArray<NSPredicate *> *const predicates = [NSMutableArray arrayWithCapacity:tokens.count + 1];
    [predicates addObject:[NSPredicate predicateWithFormat:@"kMDItemContentType == %@", @"public.folder"]];
    for( NSString *token in tokens )
        [predicates addObject:[NSPredicate predicateWithFormat:@"%K CONTAINS[cd] %@", NSMetadataItemFSNameKey, token]];
    return [NSCompoundPredicate andPredicateWithSubpredicates:predicates];
}

std::optional<IndexedMatch> NextIndexedMatch(IndexedMatch _match, NSString *_query)
{
    switch( _match ) {
        case IndexedMatch::Exact:
            return IndexedFolderPredicate(_query, IndexedMatch::Substring) != nil
                       ? std::optional{IndexedMatch::Substring}
                       : std::nullopt;
        case IndexedMatch::Substring:
            return IndexedFolderPredicate(_query, IndexedMatch::AllWords) != nil ? std::optional{IndexedMatch::AllWords}
                                                                                 : std::nullopt;
        case IndexedMatch::AllWords:
            return std::nullopt;
    }
    return std::nullopt;
}

std::vector<Entry>
IndexedFolders(NSArray<NSURL *> *_urls, NSString *_query, const VFSHostPtr &_host, const Snapshot &_known)
{
    std::vector<Entry> entries;
    if( !_host || !_host->IsNativeFS() )
        return entries;

    std::unordered_set<std::string> seen;
    for( const auto &entry : _known.entries )
        if( const auto *path = NativePath(entry.destination) )
            seen.emplace(WithoutTrailingSlash(*path));

    std::array<char, g_MaxPathBytes + 1> buffer;
    for( NSURL *url in _urls ) {
        if( !url.isFileURL || ![url getFileSystemRepresentation:buffer.data() maxLength:buffer.size()] )
            continue;
        const std::string_view path{buffer.data()};
        if( !ValidDirectory(path) || !seen.emplace(WithoutTrailingSlash(path)).second )
            continue;
        const std::string name{path};
        entries.push_back(Entry{.destination = vfs::VFSPath(_host, name),
                                .title = Basename(name),
                                .path = DisplayString(name),
                                .source = Source::Indexed});
    }

    NSString *const name = [_query stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    const auto rank = [name](const Entry &_entry) {
        constexpr NSStringCompareOptions options = NSCaseInsensitiveSearch | NSDiacriticInsensitiveSearch;
        const auto match = [_entry.title rangeOfString:name options:options];
        int tier = 3;
        if( [_entry.title compare:name options:options] == NSOrderedSame )
            tier = 0;
        else if( match.location == 0 )
            tier = 1;
        else if( match.location != NSNotFound )
            tier = 2;
        const std::string_view path = std::get<vfs::VFSPath>(_entry.destination).Path();
        return std::tuple{tier, _entry.title.length, path};
    };
    std::ranges::sort(entries, std::ranges::less{}, rank);
    if( entries.size() > g_MaxIndexedResults )
        entries.resize(g_MaxIndexedResults);
    return entries;
}

bool QueryFitsBudget(NSString *_query, const Snapshot &_snapshot)
{
    if( _query.length > g_MaxQueryLength )
        return false;
    const std::u16string query = command_palette::FoldQuery(_query);
    if( query.empty() )
        return true;

    // Division and subtraction avoid overflowing the product or the sum, even for a manually built snapshot.
    size_t remaining_text = g_MaxMatchCells / query.size();
    for( const auto &candidate : _snapshot.candidates ) {
        if( candidate.title.size() > remaining_text )
            return false;
        remaining_text -= candidate.title.size();
        if( candidate.path.size() > remaining_text )
            return false;
        remaining_text -= candidate.path.size();
        if( candidate.title_pinyin.size() > remaining_text )
            return false;
        remaining_text -= candidate.title_pinyin.size();
        if( candidate.path_pinyin.size() > remaining_text )
            return false;
        remaining_text -= candidate.path_pinyin.size();
    }
    return true;
}

std::vector<size_t> Rank(NSString *_query, const Snapshot &_snapshot)
{
    if( !QueryFitsBudget(_query, _snapshot) )
        return {};
    return command_palette::Rank(_query, _snapshot.candidates);
}

} // namespace nc::panel::go_to_palette
