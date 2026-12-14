// Copyright (C) 2026 The Das Commander contributors. Subject to GNU General Public License version 3.
#include "ShowGoToPalette.h"
#include "Helpers.h"
#include "../GoToPalette.h"
#include "../MainWindowFilePanelState.h"
#include "../PanelController.h"
#include "../PanelView.h"
#include <Base/CommonPaths.h>
#include <Base/dispatch_cpp.h>
#include <CUI/CommandPopover.h>
#include <NimbleCommander/Bootstrap/NativeVFSHostInstance.h>
#include <NimbleCommander/Core/AnyHolder.h>
#include <Utility/StringExtras.h>
#include <Utility/ObjCpp.h>
#include <Utility/PathManip.h>

#include <algorithm>
#include <unordered_map>

using namespace nc::panel;

namespace {

// Captured when the palette opens; never redirect a delayed selection to another window or tab.
struct Target {
    __weak MainWindowFilePanelState *state;
    __weak PanelController *panel;
    __weak NSWindow *window;
    uint64_t epoch;

    [[nodiscard]] bool IsCurrent() const
    {
        MainWindowFilePanelState *const s = state;
        PanelController *const p = panel;
        NSWindow *const w = window;
        return s != nil && p != nil && w != nil && s.window == w && w.isVisible && w.isKeyWindow &&
               w.attachedSheet == nil && ([s isLeftController:p] || [s isRightController:p]) &&
               s.targetPanelController == p && !p.view.isFieldEditorActive && p.navigationEpoch == epoch;
    }
};

// The normal Go To restorers run in the panel's loading queue. Only this completion may submit a directory request.
// They may finish after cancellation (notably a persistent network location); an epoch check is still necessary.
void Navigate(const go_to_palette::Destination &_destination,
              Target _target,
              NetworkConnectionsManager &_network_manager)
{
    if( !_target.IsCurrent() )
        return;

    PanelController *const panel = _target.panel;
    _target.epoch = [panel beginNavigationEpoch];
    const auto failure = [target = _target](const nc::Error &_error) {
        dispatch_to_main_queue([target, error = _error] {
            if( !nc::IsCancellation(error) && target.IsCurrent() )
                NSBeep();
        });
    };

    const auto load = [target = _target](const std::string &_path, const VFSHostPtr &_host) {
        if( !target.IsCurrent() )
            return;
        if( !_host ) {
            NSBeep();
            return;
        }
        PanelController *const panel = target.panel;
        const auto request = std::make_shared<DirectoryChangeRequest>();
        request->RequestedDirectory = _path;
        request->VFS = _host;
        request->PerformAsynchronous = true;
        request->InitiatedByUser = true;
        // A pending request can be submitted more than once, advancing the epoch each time. Keep its actual
        // epoch alive even when the request dies before its main-queue callback executes.
        const auto result_epoch = std::make_shared<uint64_t>(0);
        request->LoadingResultEpoch = result_epoch;
        request->LoadingResultCallback = [target, result_epoch](const std::expected<void, nc::Error> &_result) {
            Target loading = target;
            loading.epoch = *result_epoch;
            if( !_result && !nc::IsCancellation(_result.error()) && loading.IsCurrent() )
                NSBeep();
        };
        const auto result = [panel GoToDirWithContext:request];
        Target loading = target;
        loading.epoch = *result_epoch;
        if( !result && !nc::IsCancellation(result.error()) && loading.IsCurrent() )
            NSBeep();
    };

    // Successful panel navigation performs the usual history and frecency updates.
    if( const auto path = std::get_if<nc::vfs::VFSPath>(&_destination) ) {
        load(path->Path(), path->Host());
        return;
    }
    const auto restore = [load](std::string _path) {
        return [load, path = std::move(_path)](VFSHostPtr _host) {
            dispatch_to_main_queue([load, path, host = std::move(_host)] { load(path, host); });
        };
    };
    // Restore known destinations via the same typed routes as ShowGoToPopup.
    if( const auto location = std::get_if<std::shared_ptr<const FavoriteLocationsStorage::Location>>(&_destination) ) {
        auto restorer = actions::AsyncPersistentLocationRestorer(panel, panel.vfsInstanceManager, _network_manager);
        restorer.Restore((*location)->hosts_stack, restore((*location)->hosts_stack.path), failure);
    }
    else if( const auto listing = std::get_if<ListingPromise>(&_destination) ) {
        if( const auto uniform = std::get_if<ListingPromise::UniformListing>(&listing->Description()) ) {
            auto restorer = actions::AsyncVFSPromiseRestorer(panel, panel.vfsInstanceManager);
            restorer.Restore(uniform->promise, restore(uniform->directory), failure);
        }
    }
}

NSString *SourceTitle(go_to_palette::Source _source)
{
    switch( _source ) {
        case go_to_palette::Source::Favorite:
            return NSLocalizedString(@"Favorites", "Go To palette section");
        case go_to_palette::Source::History:
            return NSLocalizedString(@"Panel History", "Go To palette section");
        case go_to_palette::Source::Frecent:
            return NSLocalizedString(@"Frequently Visited", "Go To palette section");
        case go_to_palette::Source::Indexed:
            return NSLocalizedString(@"Indexed Folders", "Go To palette section");
    }
    return @"";
}

const go_to_palette::Destination *ItemDestination(NCCommandPopoverItem *_item)
{
    const auto holder = nc::objc_cast<AnyHolder>(_item.representedObject);
    return holder != nil ? std::any_cast<go_to_palette::Destination>(&holder.any) : nullptr;
}

NCCommandPopoverItem *Message(NSString *_text)
{
    NCCommandPopoverItem *const item = [[NCCommandPopoverItem alloc] init];
    item.title = _text;
    item.enabled = false;
    return item;
}

} // namespace

static constexpr NSUInteger g_MaxIndexedCandidates = go_to_palette::g_MaxIndexedResults * 4;

@implementation NCPaletteFolderSearch {
    Target m_Target;
    NetworkConnectionsManager *m_NetworkManager;
    go_to_palette::Snapshot m_Snapshot;
    NSArray<NCCommandPopoverItem *> *m_Items;
    NSArray<NCCommandPopoverItem *> *m_InitialItems;
    NSString *m_Search;
    NSMetadataQuery *m_MetadataQuery;
    go_to_palette::IndexedMatch m_Match;
    NSMutableArray<NSURL *> *m_CollectedURLs;
    NSArray<NCCommandPopoverItem *> *m_IndexedItems;
    uint64_t m_SearchGeneration;
    bool m_Searching;
    bool m_SearchFailed;
}

@synthesize popover;

- (instancetype)initWithState:(MainWindowFilePanelState *)_state
                        panel:(PanelController *)_panel
                     snapshot:(go_to_palette::Snapshot)_snapshot
               networkManager:(NetworkConnectionsManager &)_network_manager
{
    self = [super init];
    if( self ) {
        m_Target = Target{.state = _state, .panel = _panel, .window = _state.window, .epoch = _panel.navigationEpoch};
        m_NetworkManager = &_network_manager;
        m_Snapshot = std::move(_snapshot);
        NSMutableArray<NCCommandPopoverItem *> *const items = [NSMutableArray array];
        NSMutableArray<NCCommandPopoverItem *> *const initial = [NSMutableArray array];
        std::optional<go_to_palette::Source> previous_source;
        size_t suggestions = 0;
        for( const auto &entry : m_Snapshot.entries ) {
            NCCommandPopoverItem *const item = [self itemForEntry:entry];
            [items addObject:item];

            if( previous_source != entry.source ) {
                [initial addObject:[NCCommandPopoverItem sectionHeaderWithTitle:SourceTitle(entry.source)]];
                previous_source = entry.source;
                suggestions = 0;
            }
            if( suggestions < 3 ) {
                [initial addObject:item];
                ++suggestions;
            }
        }
        m_Items = items;
        m_InitialItems = initial;
    }
    return self;
}

- (NCCommandPopoverItem *)itemForEntry:(const go_to_palette::Entry &)_entry
{
    NCCommandPopoverItem *const item = [[NCCommandPopoverItem alloc] init];
    NSString *const short_path = _entry.path.stringByAbbreviatingWithTildeInPath;
    NSString *const title = [_entry.title isEqualToString:_entry.path]
                                ? short_path
                                : [NSString stringWithFormat:@"%@ — %@", _entry.title, short_path];
    item.title =
        StringByTruncatingToWidth(title, 520., kTruncateAtMiddle, @{NSFontAttributeName: [NSFont menuFontOfSize:0.]});
    item.toolTip = _entry.path;
    // A path-specific icon can access the volume or resolve a link before selection.
    item.representedObject = [[AnyHolder alloc] initWithAny:std::any{_entry.destination}];
    item.target = self;
    item.action = @selector(onLocationChosen:);
    return item;
}

- (void)dealloc
{
    [self stopIndexedSearch];
}

- (void)stopIndexedSearch
{
    if( m_MetadataQuery == nil )
        return;
    [NSNotificationCenter.defaultCenter removeObserver:self name:nil object:m_MetadataQuery];
    [m_MetadataQuery stopQuery];
    m_MetadataQuery = nil;
}

- (void)indexedSearchUpdated:(NSNotification *)_notification
{
    NSMetadataQuery *const query = nc::objc_cast<NSMetadataQuery>(_notification.object);
    const bool finished = [_notification.name isEqualToString:NSMetadataQueryDidFinishGatheringNotification];
    __weak NCPaletteFolderSearch *const weak_self = self;
    dispatch_async(dispatch_get_main_queue(), ^{
      [weak_self collectIndexedResults:query finished:finished];
    });
}

- (void)collectIndexedResults:(NSMetadataQuery *)_query finished:(bool)_finished
{
    if( _query == nil || _query != m_MetadataQuery || (!_finished && _query.resultCount < g_MaxIndexedCandidates) )
        return;
    [_query disableUpdates];
    NSMutableArray<NSURL *> *const urls = [NSMutableArray array];
    // Bound the snapshot even when the index matches thousands of folders.
    const NSUInteger count = std::min(_query.resultCount, g_MaxIndexedCandidates);
    for( NSUInteger i = 0; i < count; ++i ) {
        const auto item = nc::objc_cast<NSMetadataItem>([_query resultAtIndex:i]);
        NSURL *url = nc::objc_cast<NSURL>([item valueForAttribute:NSMetadataItemURLKey]);
        if( url == nil ) {
            const auto path = nc::objc_cast<NSString>([item valueForAttribute:NSMetadataItemPathKey]);
            if( [path hasPrefix:@"/"] )
                url = [NSURL fileURLWithPath:path isDirectory:YES];
        }
        if( url != nil )
            [urls addObject:url];
    }
    [self stopIndexedSearch];

    if( m_CollectedURLs == nil )
        m_CollectedURLs = [NSMutableArray array];
    [m_CollectedURLs addObjectsFromArray:urls];

    // Preserve the menu items already on screen so a later stage cannot change
    // which exact or contiguous match Return activates.
    std::unordered_map<std::string, NCCommandPopoverItem *> previous;
    for( NCCommandPopoverItem *item in m_IndexedItems )
        if( const auto *destination = ItemDestination(item) )
            previous.emplace(std::get<nc::vfs::VFSPath>(*destination).Path(), item);
    const auto host = nc::bootstrap::NativeVFSHostInstance().SharedPtr();
    NSMutableArray<NCCommandPopoverItem *> *const items = [NSMutableArray array];
    for( const auto &entry : go_to_palette::IndexedFolders(m_CollectedURLs, m_Search, host, m_Snapshot) ) {
        const auto old = previous.find(std::get<nc::vfs::VFSPath>(entry.destination).Path());
        [items addObject:(old != previous.end() ? old->second : [self itemForEntry:entry])];
    }
    m_IndexedItems = items;
    const auto next = items.count < go_to_palette::g_MaxIndexedResults
                          ? go_to_palette::NextIndexedMatch(m_Match, m_Search)
                          : std::nullopt;
    m_Searching = next.has_value();
    if( next )
        [self startIndexedSearch:*next generation:m_SearchGeneration];
    [self.popover reloadSearchResults];
}

- (void)startIndexedSearch:(go_to_palette::IndexedMatch)_match generation:(uint64_t)_generation
{
    if( _generation != m_SearchGeneration )
        return;

    NSPredicate *const predicate = go_to_palette::IndexedFolderPredicate(m_Search, _match);
    if( predicate == nil ) {
        m_Searching = false;
        [self.popover reloadSearchResults];
        return;
    }

    m_Match = _match;
    m_MetadataQuery = [NSMetadataQuery new];
    m_MetadataQuery.searchScopes = go_to_palette::IndexedFolderSearchScopes();
    m_MetadataQuery.predicate = predicate;
    for( NSString *name in
         @[NSMetadataQueryDidFinishGatheringNotification, NSMetadataQueryGatheringProgressNotification] )
        [NSNotificationCenter.defaultCenter addObserver:self
                                               selector:@selector(indexedSearchUpdated:)
                                                   name:name
                                                 object:m_MetadataQuery];
    if( ![m_MetadataQuery startQuery] ) {
        [self stopIndexedSearch];
        m_Searching = false;
        m_SearchFailed = true;
        [self.popover reloadSearchResults];
    }
}

- (void)updateSearch:(NSString *)_search
{
    if( [m_Search isEqualToString:_search] )
        return;
    m_Search = [_search copy];
    const uint64_t generation = ++m_SearchGeneration;
    [self stopIndexedSearch];
    m_CollectedURLs = nil;
    m_IndexedItems = nil;
    m_SearchFailed = false;
    NSPredicate *const predicate = go_to_palette::IndexedFolderPredicate(_search, go_to_palette::IndexedMatch::Exact);
    m_Searching = predicate != nil;
    if( predicate == nil )
        return;

    __weak NCPaletteFolderSearch *const weak_self = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 120 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
      [weak_self startIndexedSearch:go_to_palette::IndexedMatch::Exact generation:generation];
    });
}

- (NSArray<NCCommandPopoverItem *> *)itemsForTypedPath:(NSString *)_search
{
    PanelController *const panel = m_Target.panel;
    if( panel == nil )
        return @[];
    const auto host = panel.isUniform ? panel.vfs : nc::bootstrap::NativeVFSHostInstance().SharedPtr();
    if( !host )
        return @[];
    const auto input = go_to_palette::TypedPathBytes(_search, host->IsNativeFS());
    if( !input )
        return @[Message(NSLocalizedString(@"Invalid folder path", "Go To palette path error"))];
    const std::string path = panel.isUniform
                                 ? [panel expandPath:*input]
                                 : nc::utility::PathManip::Expand(*input, nc::base::CommonPaths::Home(), "/").native();
    if( path.empty() || path.front() != '/' || path.size() > go_to_palette::g_MaxPathBytes )
        return @[Message(NSLocalizedString(@"Invalid folder path", "Go To palette path error"))];
    const go_to_palette::Entry entry{
        .destination = nc::vfs::VFSPath(host, path),
        .title = NSLocalizedString(@"Go to folder", "Go To palette path action"),
        .path = [NSString stringWithUTF8StdStringFallback:path],
    };
    return @[[self itemForEntry:entry]];
}

- (NSArray<NCCommandPopoverItem *> *)itemsMatchingString:(NSString *)_search
{
    NSString *const path_input = [_search stringByTrimmingLeadingWhitespace];
    if( go_to_palette::IsExplicitPath(path_input) ) {
        [self updateSearch:@""];
        return [self itemsForTypedPath:path_input];
    }
    if( !go_to_palette::QueryFitsBudget(_search, m_Snapshot) ) {
        [self updateSearch:@""];
        return @[Message(NSLocalizedString(@"Search is too long; use fewer characters", "Go To palette search limit"))];
    }
    [self updateSearch:_search];
    if( command_palette::IsBlankQuery(_search) )
        return m_InitialItems;

    NSMutableArray<NCCommandPopoverItem *> *const items = [NSMutableArray array];
    const auto known = go_to_palette::Rank(_search, m_Snapshot);
    if( !known.empty() ) {
        [items addObject:[NCCommandPopoverItem
                             sectionHeaderWithTitle:NSLocalizedString(@"Known Folders", "Palette section")]];
        for( const size_t i : known )
            [items addObject:m_Items[i]];
    }
    if( m_IndexedItems.count != 0 ) {
        [items addObject:[NCCommandPopoverItem sectionHeaderWithTitle:SourceTitle(go_to_palette::Source::Indexed)]];
        [items addObjectsFromArray:m_IndexedItems];
    }
    if( m_Searching )
        [items addObject:Message(NSLocalizedString(@"Searching Spotlight…", "Go To palette search in progress"))];
    else if( m_SearchFailed )
        [items addObject:Message(NSLocalizedString(@"Spotlight search is unavailable. You can type a folder path.",
                                                   "Go To palette search error"))];

    return items;
}

- (void)onLocationChosen:(id)_sender
{
    const auto item = nc::objc_cast<NCCommandPopoverItem>(_sender);
    const auto *const selected = ItemDestination(item);
    if( selected == nullptr )
        return;
    // NCCommandPopover closes before calling the action. Keep the payload, not a reference into its controller.
    const auto destination = *selected;
    const Target target = m_Target;
    NetworkConnectionsManager *const network_manager = m_NetworkManager;
    NSWindow *const window = target.window;
    if( window != nil && window.isVisible && !window.isKeyWindow )
        [window makeKeyWindow];
    dispatch_async(dispatch_get_main_queue(), ^{
      if( target.IsCurrent() )
          Navigate(destination, target, *network_manager);
    });
}

- (void)cancelPendingSearch
{
    ++m_SearchGeneration;
    [self stopIndexedSearch];
}

@end
