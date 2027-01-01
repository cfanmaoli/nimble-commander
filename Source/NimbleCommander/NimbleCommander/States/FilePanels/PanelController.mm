// Copyright (C) 2013-2025 Michael Kazakov. Subject to GNU General Public License version 3.
#include "PanelController.h"
#include "PanelController+DataAccess.h"
#include <VFS/VFSListingInput.h>
#include <Base/algo.h>
#include <Utility/NSView+Sugar.h>
#include <Utility/NSMenu+Hierarchical.h>
#include "../MainWindowController.h"
#include "PanelPreview.h"
#include "MainWindowFilePanelState.h"
#include "MainWindowFilePanelState+TabsSupport.h"
#include "Views/FilePanelsTabbedHolder.h"
#include "Views/BriefSystemOverview.h"
#include <NimbleCommander/Core/FlatListingBuilder.h>
#include <NimbleCommander/Core/ActionsShortcutsManager.h>
#include <NimbleCommander/Bootstrap/Config.h>
#include "PanelViewLayoutSupport.h"
#include <Panel/PanelDataItemVolatileData.h>
#include "PanelDataOptionsPersistence.h"
#include <Base/CommonPaths.h>
#include <Base/DispatchGroup.h>
#include <VFS/Native.h>
#include "PanelHistory.h"
#include <Base/SerialQueue.h>
#include <Panel/PanelData.h>
#include "PanelView.h"
#include "DragReceiver.h"
#include "ContextMenu.h"
#include "FinderReveal.h"
#include <Panel/PanelDataExternalEntryKey.h>
#include "PanelDataPersistency.h"
#include <NimbleCommander/Core/VFSInstanceManager.h>
#include "Actions/OpenFile.h"
#include "Actions/GoToFolder.h"
#include <NimbleCommander/Core/Alert.h>
#include <chrono>
#include <condition_variable>
#include <cstdio>
#include <fmt/format.h>
#include <thread>
#include <ankerl/unordered_dense.h>
#include "Actions/Enter.h"
#include <Operations/Copying.h>
#include <Panel/CursorBackup.h>
#include <Panel/QuickSearch.h>
#include <Panel/Log.h>
#include "PanelViewHeader.h"
#include <Config/Json.h>
#include <Utility/ObjCpp.h>
#include <Utility/StringExtras.h>
#include <Utility/PathManip.h>
#include <Base/mach_time.h>

#include <algorithm>
#include <array>
#include <numeric>
#include <pstld/pstld.h>
#include <span>
#include <vector>

using namespace nc;
using namespace nc::core;
using namespace nc::panel;
using namespace std::literals;

static constexpr std::chrono::nanoseconds g_PreviewSizeDebounceDelay = std::chrono::milliseconds{150};
static constexpr std::chrono::nanoseconds g_FilesystemHintTriggerDelay = std::chrono::milliseconds{500}; // 0.5s

static const auto g_ConfigShowDotDotEntry = "filePanel.general.showDotDotEntry";
static const auto g_ConfigIgnoreDirectoriesOnMaskSelection = "filePanel.general.ignoreDirectoriesOnSelectionWithMask";
static const auto g_ConfigShowLocalizedFilenames = "filePanel.general.showLocalizedFilenames";
static const auto g_ConfigEnableFinderTags = "filePanel.FinderTags.enable";

namespace nc::panel {

ActivityTicket::ActivityTicket() : ticket(0), panel(nil)
{
}

ActivityTicket::ActivityTicket(PanelController *_panel, uint64_t _ticket) : ticket(_ticket), panel(_panel)
{
}

ActivityTicket::ActivityTicket(ActivityTicket &&_rhs) noexcept : ticket(_rhs.ticket), panel(_rhs.panel)
{
    _rhs.panel = nil;
    _rhs.ticket = 0;
}

ActivityTicket::~ActivityTicket()
{
    Reset();
}

ActivityTicket &ActivityTicket::operator=(ActivityTicket &&_rhs) noexcept
{
    Reset();
    panel = _rhs.panel;
    ticket = _rhs.ticket;
    _rhs.panel = nil;
    _rhs.ticket = 0;
    return *this;
}

void ActivityTicket::Reset()
{
    if( ticket )
        if( PanelController *const pc = panel )
            [pc finishExtActivityWithTicket:ticket];
    panel = nil;
    ticket = 0;
}

struct CalculatedSizesBatch {
    std::vector<VFSListingItem> items;
    std::vector<uint64_t> sizes;
};

} // namespace nc::panel

#define MAKE_AUTO_UPDATING_BOOL_CONFIG_VALUE(_name, _path)                                                             \
    static bool _name()                                                                                                \
    {                                                                                                                  \
        static const auto fetch = [] { return GlobalConfig().GetBool((_path)); };                                      \
        static bool value = [] {                                                                                       \
            GlobalConfig().ObserveForever((_path), [] { value = fetch(); });                                           \
            return fetch();                                                                                            \
        }();                                                                                                           \
        return value;                                                                                                  \
    }

MAKE_AUTO_UPDATING_BOOL_CONFIG_VALUE(ConfigShowDotDotEntry, g_ConfigShowDotDotEntry);
MAKE_AUTO_UPDATING_BOOL_CONFIG_VALUE(ConfigShowLocalizedFilenames, g_ConfigShowLocalizedFilenames);
MAKE_AUTO_UPDATING_BOOL_CONFIG_VALUE(ConfigEnableFinderTags, g_ConfigEnableFinderTags);

#define MAKE_AUTO_UPDATING_INT_CONFIG_VALUE(_name, _path, _fallback)                                                   \
    static long _name()                                                                                                \
    {                                                                                                                  \
        static const auto fetch = [] { return GlobalConfig().GetInt((_path)); };                                       \
        static long value = [] {                                                                                       \
            GlobalConfig().ObserveForever((_path), [] { value = fetch(); });                                           \
            return fetch();                                                                                            \
        }();                                                                                                           \
        return value > 0 ? value : (_fallback);                                                                        \
    }

// A flat view of a whole subtree is inherently heavy - these are the safety limits. They are
// generous on purpose: silently dropping a million of entries was far worse than the memory.
MAKE_AUTO_UPDATING_INT_CONFIG_VALUE(ConfigFlatViewMaxItems, "filePanel.general.flatViewMaxItems", 1'000'000);
MAKE_AUTO_UPDATING_INT_CONFIG_VALUE(ConfigFlatViewMaxDirectories,
                                    "filePanel.general.flatViewMaxDirectories",
                                    2'000'000);

// How many directories the flat scan enumerates in parallel. 0 (the default) means "pick
// something sensible for the machine".
MAKE_AUTO_UPDATING_INT_CONFIG_VALUE(ConfigFlatScanThreads, "filePanel.general.flatScanThreads", 0);

// Wall-clock budget for the flat scan. Directories on cloud providers answer in seconds, and a
// flat view of a home directory that contains one must not turn into a half-hour scan; when the
// budget runs out the partial result is shown and reported as incomplete. 0 = no limit.
MAKE_AUTO_UPDATING_INT_CONFIG_VALUE(ConfigFlatViewMaxSeconds, "filePanel.general.flatViewMaxSeconds", 30);

// The flat view does not descend into cloud-synced directories: every enumeration there costs a
// network round trip (1.5-2 s per directory for some providers), which turned a home-directory
// scan into a many-minute one.
MAKE_AUTO_UPDATING_BOOL_CONFIG_VALUE(ConfigFlatViewSkipCloudStorage, "filePanel.general.flatViewSkipCloudStorage");

// How the flat listing is enumerated: "columnar" (the default - the native bulk walk in
// (built in Columnar.cpp), entries straight into one ListingInput) or "composed" (one VFS listing per
// directory, composed at the end - the only option for archives and network hosts). The names
// describe the strategy; the implementation language is an implementation detail.
// Read on every call on purpose: a cached std::string would need an exit-time destructor.
static std::string ConfigFlatScanStrategy()
{
    const auto &config = GlobalConfig();
    if( !config.Has("filePanel.general.flatScanStrategy") )
        return std::string{"columnar"};
    std::string value = config.GetString("filePanel.general.flatScanStrategy");
    // accept the names the setting had before it was renamed
    if( value == "rust" )
        return "columnar";
    if( value == "vfs" )
        return "composed";
    return value;
}

// The cloud-synced directories the flat view leaves alone: enumerating them costs a network round
// trip per directory (1.5-2s for some providers), which is what made a home-directory scan take
// many minutes. A flat view opened *inside* one of them scans it as usual - the skip only applies
// to trees that merely contain them.
static std::vector<std::string> FlatViewCloudSkipPrefixes(const std::string &_root)
{
    std::vector<std::string> prefixes;
    if( !ConfigFlatViewSkipCloudStorage() )
        return prefixes;
    const std::string home = NSHomeDirectory().fileSystemRepresentationSafe;
    if( home.empty() )
        return prefixes;
    for( const char *const relative : {"/Library/CloudStorage/", "/Library/Mobile Documents/"} ) {
        const std::string prefix = home + relative;
        if( _root.starts_with(prefix) )
            return {}; // the user asked for this subtree explicitly
        prefixes.emplace_back(prefix);
    }
    return prefixes;
}

static void HeatUpConfigValues()
{
    ConfigShowDotDotEntry();
    ConfigShowLocalizedFilenames();
    ConfigEnableFinderTags();
}

@interface PanelController ()

@property(nonatomic, readonly)
    bool receivesUpdateNotifications; // returns true if underlying vfs will notify controller that content has changed

- (void)accumulateChangedNames:(const std::vector<std::string> &)_names;
- (void)schedulePendingRefresh;
- (void)drainPendingRefreshIfIdle;
- (void)flushPendingRefresh;
- (void)cancelBackgroundOperationsUpdatingQuickLook:(bool)_update_quick_look;
- (void)refreshPanelIncrementallyWithChangedNames:(std::vector<std::string>)_names
                                 oldestEventTicks:(std::chrono::nanoseconds)_oldest_event_ticks;
- (void)applyPatchedListing:(const VFSListingPtr &)_listing
                    removed:(const std::vector<unsigned> &)_removed
                   appended:(unsigned)_appended;
- (void)applyPatchedListing:(const VFSListingPtr &)_listing
                       removed:(const std::vector<unsigned> &)_removed
                      appended:(unsigned)_appended
    cancelBackgroundOperations:(bool)_cancel_background;
- (void)applyPreparedPatch:(data::Model::PreparedPatch &&)_prepared
           fallbackRemoved:(const std::vector<unsigned> &)_removed;
- (void)installPreparedReload:(data::Model::PreparedLoad &&)_prepared;
- (void)reportFlatViewTruncation:(size_t)_scanned_items
                     directories:(size_t)_scanned_directories
                       timed_out:(bool)_timed_out
                         skipped:(size_t)_skipped
                       truncated:(bool)_truncated;
@end

namespace {

// Collects everything underneath the given directory into a single listing. Symbolic links to
// directories are listed but not followed, so that a link loop cannot hang the traversal.
namespace {

// Which of the two strategies builds the flat listing. The columnar one enumerates with
// getattrlistbulk and fills a single ListingInput; the VFS one goes through the host abstraction
// (and stays in charge of archives and network hosts).
nc::core::FlatListingResult BuildFlatListingForPanel(const VFSHostPtr &_host,
                                                     const std::string &_root,
                                                     const unsigned long _fetch_flags,
                                                     const VFSCancelChecker &_cancel_checker,
                                                     const size_t _max_items,
                                                     const size_t _max_directories,
                                                     const size_t _threads,
                                                     const double _max_seconds,
                                                     const std::vector<std::string> &_skip_prefixes)
{
    if( ConfigFlatScanStrategy() != "composed" )
        return nc::core::BuildFlatListingColumnar(_host,
                                                  _root,
                                                  _fetch_flags,
                                                  _cancel_checker,
                                                  _max_items,
                                                  _max_directories,
                                                  _threads,
                                                  _max_seconds,
                                                  _skip_prefixes);
    return nc::core::BuildFlatListingComposed(_host,
                                              _root,
                                              _fetch_flags,
                                              _cancel_checker,
                                              _max_items,
                                              _max_directories,
                                              _threads,
                                              _max_seconds,
                                              _skip_prefixes);
}

// Adaptive flush budget for streaming appends: keeps the first screen and initial growth snappy,
// then backs off to larger batches so a million-entry directory does ~2-3 full merges instead of 5+.
std::pair<size_t, std::chrono::milliseconds> StreamingFlushBudget(const size_t _flush_index) noexcept
{
    if( _flush_index == 0 )
        return {size_t{128} * 1024, std::chrono::milliseconds{400}};
    if( _flush_index == 1 )
        return {size_t{384} * 1024, std::chrono::milliseconds{900}};
    return {size_t{512} * 1024, std::chrono::milliseconds{1500}};
}

template <typename... Args>
void PerfLog(fmt::format_string<Args...> _fmt, Args &&..._args) noexcept
{
    try {
        const std::string line = fmt::format(_fmt, std::forward<Args>(_args)...);
        std::fwrite(line.data(), 1, line.size(), stderr);
        std::fputc('\n', stderr);
    } catch( ... ) {
    }
}

} // namespace

// Produces a new listing out of '_base' by dropping the entries at '_removed' (sorted ascending)
// and appending the items from '_appended' (single-item listings of the freshly stat'ed entries).
// Rebuilding through VFSListing::Compose() would sort the data into sparse containers, which is
// O(n) hash-map insertions for a million items - here everything that can stay dense stays dense.
VFSListingPtr ProducePatchedListingGeneric(const VFSListing &_base,
                                           const std::vector<unsigned> &_removed,
                                           const std::vector<VFSListingPtr> &_appended)
{
    using nc::base::variable_container;
    if( !_base.HasCommonHost() || !_base.HasCommonDirectory() )
        return {};

    nc::vfs::ListingInput in;
    in.hosts.insert(0, _base.Host(0));
    in.directories.insert(0, _base.Directory(0));
    in.sizes.reset(variable_container<>::type::dense);
    in.inodes.reset(variable_container<>::type::dense);
    // a listing may simply not carry the timestamps - keep them absent instead of
    // filling in zeros, the panel would otherwise show 1970 for every entry
    const bool base_has_times = _base.HasAnyTimes();
    const auto times_type = base_has_times ? variable_container<>::type::dense : variable_container<>::type::sparse;
    in.atimes.reset(times_type);
    in.mtimes.reset(times_type);
    in.ctimes.reset(times_type);
    in.btimes.reset(times_type);
    in.uids.reset(variable_container<>::type::dense);
    in.gids.reset(variable_container<>::type::dense);
    in.unix_flags.reset(variable_container<>::type::dense);

    const auto appended_items = [&] {
        size_t n = 0;
        for( auto &ptr : _appended )
            n += ptr->Count();
        return n;
    }();
    const auto total = static_cast<size_t>(_base.Count()) - _removed.size() + appended_items;
    in.filenames.reserve(total);
    in.unix_modes.reserve(total);
    in.unix_types.reserve(total);
    // pre-size the dense containers so that the per-item inserts below are plain assignments
    // instead of a size check + an amortized growth of a million-element vector
    in.sizes.resize(total);
    in.inodes.resize(total);
    if( base_has_times ) {
        in.atimes.resize(total);
        in.mtimes.resize(total);
        in.ctimes.resize(total);
        in.btimes.resize(total);
    }
    in.uids.resize(total);
    in.gids.resize(total);
    in.unix_flags.resize(total);

    // the per-item attribute checks are not free - skip the whole category when a listing simply
    // doesn't carry it
    struct Attrs {
        bool display_filenames;
        bool add_times;
        bool symlinks;
        bool tags;
    };
    const auto attrs_of = [](const VFSListing &_l) {
        return Attrs{.display_filenames = _l.HasAnyDisplayFilenames(),
                     .add_times = _l.HasAnyAddTimes(),
                     .symlinks = _l.HasAnySymlinks(),
                     .tags = _l.HasAnyTags()};
    };

    unsigned n = 0;
    const auto append_item = [&](const VFSListing &_l, const Attrs &_attrs, unsigned _i) {
        in.filenames.emplace_back(_l.Filename(_i));
        in.unix_modes.emplace_back(_l.UnixMode(_i));
        in.unix_types.emplace_back(_l.UnixType(_i));
        // the containers are dense and pre-sized, so a direct index beats a mode dispatch + a
        // bounds check per element
        in.sizes[n] = _l.HasSize(_i) ? _l.Size(_i) : uint64_t(-1);
        in.inodes[n] = _l.HasInode(_i) ? _l.Inode(_i) : 0;
        if( base_has_times ) {
            in.atimes[n] = _l.HasATime(_i) ? _l.ATime(_i) : 0;
            in.mtimes[n] = _l.HasMTime(_i) ? _l.MTime(_i) : 0;
            in.ctimes[n] = _l.HasCTime(_i) ? _l.CTime(_i) : 0;
            in.btimes[n] = _l.HasBTime(_i) ? _l.BTime(_i) : 0;
        }
        else { // only the items that actually carry them
            if( _l.HasATime(_i) )
                in.atimes.insert(n, _l.ATime(_i));
            if( _l.HasMTime(_i) )
                in.mtimes.insert(n, _l.MTime(_i));
            if( _l.HasCTime(_i) )
                in.ctimes.insert(n, _l.CTime(_i));
            if( _l.HasBTime(_i) )
                in.btimes.insert(n, _l.BTime(_i));
        }
        in.uids[n] = _l.HasUID(_i) ? _l.UID(_i) : 0;
        in.gids[n] = _l.HasGID(_i) ? _l.GID(_i) : 0;
        in.unix_flags[n] = _l.HasUnixFlags(_i) ? _l.UnixFlags(_i) : 0;
        if( _attrs.display_filenames && _l.HasDisplayFilename(_i) )
            in.display_filenames.insert(n, std::string{_l.DisplayFilename(_i)});
        if( _attrs.add_times && _l.HasAddTime(_i) )
            in.add_times.insert(n, _l.AddTime(_i));
        if( _attrs.symlinks && _l.HasSymlink(_i) )
            in.symlinks.insert(n, _l.Symlink(_i));
        if( _attrs.tags && _l.HasTags(_i) ) {
            const auto tags = _l.Tags(_i);
            in.tags.emplace(n, std::vector<utility::Tags::Tag>(tags.begin(), tags.end()));
        }
        ++n;
    };

    const Attrs base_attrs = attrs_of(_base);
    const auto perf_copy_begin = std::chrono::steady_clock::now();
    size_t removed_pos = 0;
    for( unsigned i = 0, e = _base.Count(); i != e; ++i ) {
        if( removed_pos < _removed.size() && _removed[removed_pos] == i ) {
            ++removed_pos;
            continue;
        }
        append_item(_base, base_attrs, i);
    }
    for( auto &ptr : _appended ) {
        const Attrs attrs = attrs_of(*ptr);
        for( unsigned i = 0, e = ptr->Count(); i != e; ++i )
            append_item(*ptr, attrs, i);
    }

    assert(n == total);
    const auto perf_copied = std::chrono::steady_clock::now();
    VFSListingPtr patched = VFSListing::Build(std::move(in));
    if( std::getenv("NC_PERF_LOG") != nullptr ) {
        using namespace std::chrono;
        const auto perf_end = steady_clock::now();
        const auto ms = [](auto _from, auto _to) {
            return static_cast<double>(duration_cast<microseconds>(_to - _from).count()) / 1000.0;
        };
        PerfLog("[perf] patchcopy n={} copy={:.1f}ms build={:.1f}ms",
                total,
                ms(perf_copy_begin, perf_copied),
                ms(perf_copied, perf_end));
    }
    return patched;
}

} // namespace

@implementation PanelController {
    data::Model m_Data; // owns
    PanelView *m_View;  // create and owns

    // VFS changes observation
    vfs::HostDirObservationTicket m_UpdatesObservationTicket;

    // Names of the entries reported as changed, coalesced over a short time window so that a burst
    // of changes (e.g. unpacking an archive into a directory) results in a handful of patches
    // instead of a reload per file.
    std::vector<std::string> m_PendingChangedNames;
    std::chrono::nanoseconds m_OldestPendingChangeTicks;
    std::chrono::nanoseconds m_LastFullReloadStartTicks;
    std::chrono::nanoseconds m_LastCleanIncrementalTicks;
    bool m_PendingFullRefresh;
    bool m_PendingFullRefreshForce;
    bool m_PendingRefreshScheduled;
    bool m_PendingRefreshDeferred;

    // VFS listing fetch flags
    unsigned long m_VFSFetchingFlags;

    // flat view state
    bool m_FlatView;
    unsigned long m_FlatViewGeneration;

    // Identifies the incremental directory load whose chunks are being installed; bumped by every
    // navigation so that the stale chunks of a superseded load are ignored.
    std::atomic<unsigned long> m_StreamingLoadId;
    // Number of streaming chunk installs posted to the main queue that have not finished yet;
    // keeps FSEvents / periodic refreshes from racing ahead of a queued tail chunk after
    // m_DirectoryLoadingQ empties.
    std::atomic<unsigned> m_PendingStreamingInstalls;

    // Invalidates a listing restore that finishes after the user has already navigated elsewhere.
    std::atomic<uint64_t> m_NavigationEpoch;
    std::string m_FlatViewRoot;
    VFSHostPtr m_FlatViewHost;

    // background operations' queues
    nc::base::SerialQueue m_DirectorySizeCountingQ;
    nc::base::SerialQueue m_DirectoryLoadingQ;
    nc::base::SerialQueue m_DirectoryReLoadingQ;

    // per-request cancellable folder size calculation for QuickLook/Brief Info preview browsing
    uint64_t m_PreviewSizeTicket;
    std::shared_ptr<std::atomic_bool> m_PreviewSizeCancel;
    std::string m_PreviewSizePath;
    VFSHostWeakPtr m_PreviewSizeHost;

    // Navigation or a listing-restore task requested while another one is still streaming. The
    // current load is stopped and only the newest pending operation is started once the loading
    // queue becomes dry.
    std::shared_ptr<DirectoryChangeRequest> m_PendingDirectoryChangeRequest;
    std::function<void(const std::function<bool()> &)> m_PendingLoadingTask;
    bool m_FlatTruncationReported;
    NCPanelQuickSearch *m_QuickSearch;

    // navigation support
    History m_History;

    // spinning indicator support
    bool m_IsAnythingWorksInBackground;

    // Tickets to show some external activities on this panel
    uint64_t m_NextActivityTicket;
    std::vector<uint64_t> m_ActivitiesTickets;
    spinlock m_ActivitiesTicketsLock;

    // delayed entry selection support
    struct {
        /**
         * Requested item name to select. Empty filename means that request is invalid.
         */
        std::string filename;

        /**
         * Time after which request is meaningless and should be removed
         */
        std::chrono::nanoseconds request_end;

        /**
         * Called when changed a cursor position
         */
        std::function<void()> done;
    } m_DelayedSelection;

    __weak MainWindowFilePanelState *m_FilePanelState;

    std::vector<nc::config::Token> m_ConfigObservers;
    nc::core::VFSInstanceManager *m_VFSInstanceManager;
    nc::panel::DirectoryAccessProvider *m_DirectoryAccessProvider;
    std::shared_ptr<PanelViewLayoutsStorage> m_Layouts;
    int m_ViewLayoutIndex;
    std::shared_ptr<const PanelViewLayout> m_AssignedViewLayout;
    PanelViewLayoutsStorage::ObservationTicket m_LayoutsObservation;
    ContextMenuProvider m_ContextMenuProvider;
    nc::utility::NativeFSManager *m_NativeFSManager;
    nc::vfs::NativeHost *m_NativeHost;

    unsigned long m_DataGeneration;
    std::function<void()> m_DeferredInitialLoad;
    std::optional<PersistentLocation> m_DeferredLocation;
    std::optional<PersistentLocation> m_PendingInitialLocation;
}

@synthesize view = m_View;
@synthesize data = m_Data;
@synthesize history = m_History;
@synthesize layoutIndex = m_ViewLayoutIndex;
@synthesize vfsFetchingFlags = m_VFSFetchingFlags;
@synthesize dataGeneration = m_DataGeneration;

- (void)openPathInNewTab:(const std::string &)path
{
    MainWindowFilePanelState *const state = self.state;
    if( !state )
        return;
    NSTabView *const tab_view =
        [state isLeftController:self] ? state.leftTabbedHolder.tabView : state.rightTabbedHolder.tabView;
    PanelController *const new_pc = [state spawnNewTabInTabView:tab_view
                                           autoDirectoryLoading:false
                                               activateNewPanel:false];
    if( !new_pc )
        return;
    auto req = std::make_shared<nc::panel::DirectoryChangeRequest>();
    req->RequestedDirectory = path;
    req->VFS = self.vfs;
    req->PerformAsynchronous = true;
    req->InitiatedByUser = true;
    (void)[new_pc GoToDirWithContext:req];
}

- (instancetype)initWithView:(PanelView *)_panel_view
                     layouts:(std::shared_ptr<nc::panel::PanelViewLayoutsStorage>)_layouts
          vfsInstanceManager:(nc::core::VFSInstanceManager &)_vfs_mgr
     directoryAccessProvider:(nc::panel::DirectoryAccessProvider &)_directory_access_provider
         contextMenuProvider:(nc::panel::ContextMenuProvider)_context_menu_provider
             nativeFSManager:(nc::utility::NativeFSManager &)_native_fs_mgr
                  nativeHost:(nc::vfs::NativeHost &)_native_host
{
    assert(_layouts);
    assert(_context_menu_provider);

    static std::once_flag once;
    std::call_once(once, HeatUpConfigValues);

    self = [super init];
    if( self ) {
        m_Layouts = std::move(_layouts);
        m_VFSInstanceManager = &_vfs_mgr;
        m_NativeFSManager = &_native_fs_mgr;
        m_NativeHost = &_native_host;
        m_DirectoryAccessProvider = &_directory_access_provider;
        m_ContextMenuProvider = std::move(_context_menu_provider);
        m_History.SetVFSInstanceManager(_vfs_mgr);
        m_VFSFetchingFlags = 0;
        m_NextActivityTicket = 1;
        m_DataGeneration = 0;
        m_StreamingLoadId = 0;
        m_PendingStreamingInstalls = 0;
        m_NavigationEpoch = 0;
        m_PreviewSizeTicket = 0;
        m_IsAnythingWorksInBackground = false;
        m_OldestPendingChangeTicks = std::chrono::nanoseconds{0};
        m_LastFullReloadStartTicks = std::chrono::nanoseconds{0};
        m_LastCleanIncrementalTicks = std::chrono::nanoseconds{0};
        m_PendingFullRefresh = false;
        m_PendingFullRefreshForce = false;
        m_PendingRefreshScheduled = false;
        m_PendingRefreshDeferred = false;
        m_FlatTruncationReported = false;
        m_ViewLayoutIndex = m_Layouts->DefaultLayoutIndex();
        m_AssignedViewLayout = m_Layouts->DefaultLayout();
        {
            data::HardFilter default_filtering = m_Data.HardFiltering();
            default_filtering.show_hidden = false;
            m_Data.SetHardFiltering(default_filtering);
        }

        __weak PanelController *weakself = self;
        auto on_change = [=] {
            dispatch_to_main_queue([=] {
                PanelController *const panel = static_cast<PanelController *>(weakself);
                [panel startPendingDirectoryLoadIfPossible];
                [panel drainPendingRefreshIfIdle];
                [panel updateSpinningIndicator];
            });
        };
        m_DirectorySizeCountingQ.SetOnChange([=] {
            dispatch_to_main_queue([=] {
                PanelController *const panel = static_cast<PanelController *>(weakself);
                [panel startPendingDirectoryLoadIfPossible];
                [panel updateSpinningIndicator];
                [panel updateAttachedQuickLook];
            });
        });
        m_DirectoryReLoadingQ.SetOnChange(on_change);
        m_DirectoryLoadingQ.SetOnChange(on_change);

        m_View = _panel_view;
        m_View.delegate = self;
        m_View.data = &m_Data;
        [m_View setPresentationLayout:*m_AssignedViewLayout];

        // wire up config changing notifications
        auto add_co = [&](const char *_path, SEL _sel) {
            m_ConfigObservers.emplace_back(GlobalConfig().Observe(_path, objc_callback_to_main_queue(self, _sel)));
        };
        add_co(g_ConfigShowDotDotEntry, @selector(configVFSFetchFlagsChanged));
        add_co(g_ConfigShowLocalizedFilenames, @selector(configVFSFetchFlagsChanged));
        add_co(g_ConfigEnableFinderTags, @selector(configVFSFetchFlagsChanged));

        m_LayoutsObservation = m_Layouts->ObserveChanges(objc_callback(self, @selector(panelLayoutsChanged)));

        // loading config via simulating it's change
        [self configVFSFetchFlagsChanged];

        m_QuickSearch = [[NCPanelQuickSearch alloc] initWithData:m_Data delegate:self config:GlobalConfig()];
        __weak NCPanelQuickSearch *weak_qs = m_QuickSearch;
        auto callback = [weak_qs](NSString *_request) {
            if( NCPanelQuickSearch *const strong_qs = weak_qs )
                strong_qs.searchCriteria = _request;
        };
        m_View.headerView.searchRequestChangeCallback = std::move(callback);

        [m_View addKeystrokeSink:self];
        [m_View addKeystrokeSink:m_QuickSearch];
    }

    return self;
}

- (void)dealloc
{
    if( m_PreviewSizeCancel ) {
        m_PreviewSizeCancel->store(true, std::memory_order_relaxed);
        m_PreviewSizeCancel.reset();
    }
    // we need to manually set data to nullptr, since PanelView can be destroyed a bit later due
    // to other strong pointers. in that case view will contain a dangling pointer, which can lead
    // to a crash.
    m_View.data = nullptr;
}

- (void)configVFSFetchFlagsChanged
{
    if( !ConfigShowDotDotEntry() )
        m_VFSFetchingFlags |= VFSFlags::F_NoDotDot;
    else
        m_VFSFetchingFlags &= ~VFSFlags::F_NoDotDot;

    if( ConfigShowLocalizedFilenames() )
        m_VFSFetchingFlags |= VFSFlags::F_LoadDisplayNames;
    else
        m_VFSFetchingFlags &= ~VFSFlags::F_LoadDisplayNames;

    if( ConfigEnableFinderTags() )
        m_VFSFetchingFlags |= VFSFlags::F_LoadTags;
    else
        m_VFSFetchingFlags &= ~VFSFlags::F_LoadTags;

    [self refreshPanel];
}

- (void)setState:(MainWindowFilePanelState *)state
{
    m_FilePanelState = state;
}

- (MainWindowFilePanelState *)state
{
    return m_FilePanelState;
}

- (NSWindow *)window
{
    return self.state.window;
}

- (NCMainWindowController *)mainWindowController
{
    return static_cast<NCMainWindowController *>(self.window.delegate);
}

- (bool)isUniform
{
    return m_Data.Listing().IsUniform();
}

- (bool)receivesUpdateNotifications
{
    return static_cast<bool>(m_UpdatesObservationTicket);
}

- (bool)ignoreDirectoriesOnSelectionByMask
{
    return GlobalConfig().GetBool(g_ConfigIgnoreDirectoriesOnMaskSelection);
}

- (void)copyOptionsFromController:(PanelController *)_pc
{
    if( !_pc )
        return;

    data::OptionsImporter{m_Data}.Import(data::OptionsExporter{_pc.data}.Export());
    [self.view dataUpdated];
    [self.view dataSortingHasChanged];
    self.layoutIndex = _pc.layoutIndex;
}

- (bool)isActive
{
    return m_View.active;
}

namespace {

} // namespace
- (void)changeSortingModeTo:(data::SortMode)_mode
{
    if( _mode != m_Data.SortMode() ) {
        const auto pers = CursorBackup{m_View.curpos, m_Data};

        m_Data.SetSortMode(_mode);

        m_View.curpos = pers.RestoredCursorPosition();

        [m_View dataSortingHasChanged];
        [m_View dataUpdated];
        [self markRestorableStateAsInvalid];
    }
}

- (void)changeHardFilteringTo:(data::HardFilter)_filter
{
    if( _filter != m_Data.HardFiltering() ) {
        const auto pers = CursorBackup{m_View.curpos, m_Data};

        m_Data.SetHardFiltering(_filter);

        m_View.curpos = pers.RestoredCursorPosition();
        [m_View dataUpdated];
        [self updateAttachedQuickLook];
        [self markRestorableStateAsInvalid];
    }
}

- (void)reloadRefreshedListing:(const VFSListingPtr &)_ptr
{
    assert(dispatch_is_main_queue());
    Log::Info("Reloading refreshed listing, {}", _ptr->IsUniform() ? _ptr->Directory().c_str() : "uniform");

    m_StreamingLoadId.fetch_add(1);
    const std::optional<std::string> top_item = [m_View topVisibleItemName];
    const auto pers = CursorBackup{m_View.curpos, m_Data};

    m_Data.ReLoad(_ptr);
    [self setListingIncomplete:false];
    [m_View dataUpdated];
    [m_QuickSearch dataUpdated];

    const bool focused_requested = [self checkAgainstRequestedFocusing];
    if( focused_requested ) {
        Log::Trace("Cursor position was changed by requested focusing, skipping RestoredCursorPosition()");
    }
    else {
        m_View.curpos = pers.RestoredCursorPosition();
    }

    [self onCursorChanged];
    if( !focused_requested && top_item )
        [m_View scrollToTopItemNamed:*top_item];
    [m_View setNeedsDisplay];
}

// Coalesces the changes reported by FSEvents over a short window: a bulk operation then costs a
// single patch instead of one per reported file.
- (void)accumulateChangedNames:(const std::vector<std::string> &)_names
{
    if( _names.empty() )
        return;
    if( m_PendingFullRefresh )
        return; // a pending full reload supersedes individual name patches
    if( m_PendingChangedNames.empty() )
        m_OldestPendingChangeTicks = nc::base::machtime();
    m_PendingChangedNames.insert(m_PendingChangedNames.end(), _names.begin(), _names.end());
    [self schedulePendingRefresh];
}

- (void)schedulePendingRefresh
{
    if( m_PendingRefreshScheduled )
        return;
    m_PendingRefreshScheduled = true;
    __weak PanelController *weak_self = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
      PanelController *const pc = weak_self;
      if( pc == nil )
          return;
      pc->m_PendingRefreshScheduled = false;
      [pc flushPendingRefresh];
    });
}

- (void)drainPendingRefreshIfIdle
{
    dispatch_assert_main_queue();
    if( !m_PendingRefreshDeferred )
        return;
    if( !m_DirectoryLoadingQ.Empty() || m_PendingStreamingInstalls.load(std::memory_order_acquire) != 0 ||
        m_DirectoryReLoadingQ.Length() > 0 ) {
        return;
    }
    m_PendingRefreshDeferred = false;
    [self flushPendingRefresh];
}

- (void)flushPendingRefresh
{
    dispatch_assert_main_queue();
    // Don't step on the toes of an operation that is already running - queue on_change and
    // streaming install completions will drain us immediately when idle instead of polling.
    if( !m_DirectoryLoadingQ.Empty() || m_PendingStreamingInstalls.load(std::memory_order_acquire) != 0 ||
        m_DirectoryReLoadingQ.Length() > 0 ) {
        m_PendingRefreshDeferred = true;
        return;
    }

    m_PendingRefreshDeferred = false;
    if( m_PendingFullRefresh ) {
        const bool force = m_PendingFullRefreshForce;
        m_PendingFullRefresh = false;
        m_PendingFullRefreshForce = false;
        m_PendingChangedNames.clear();
        m_OldestPendingChangeTicks = std::chrono::nanoseconds{0};
        [self refreshPanelDiscardingCaches:force];
        return;
    }

    std::vector<std::string> names;
    names.swap(m_PendingChangedNames);
    const auto batch_oldest_ticks = m_OldestPendingChangeTicks;
    m_OldestPendingChangeTicks = std::chrono::nanoseconds{0};
    if( names.empty() )
        return;
    std::ranges::sort(names);
    names.erase(std::ranges::unique(names).begin(), names.end());
    if( names.size() > 2048 ) {
        // too many to patch, the bookkeeping would cost more than a reload
        [self refreshPanel];
        return;
    }
    [self refreshPanelIncrementallyWithChangedNames:std::move(names) oldestEventTicks:batch_oldest_ticks];
}

- (void)refreshPanelIncrementallyWithChangedNames:(std::vector<std::string>)_names
                                 oldestEventTicks:(std::chrono::nanoseconds)_oldest_event_ticks
{
    Log::Debug("[PanelController refreshPanelIncrementallyWithChangedNames] {} name(s)", _names.size());

    if( m_FlatView || !self.isUniform || _names.size() > 2048 ) {
        [self refreshPanel];
        return;
    }
    if( !m_DirectoryLoadingQ.Empty() || m_PendingStreamingInstalls.load(std::memory_order_acquire) != 0 ||
        m_DirectoryReLoadingQ.Length() > 0 ) {
        // a load/reload is already in flight - replay these names once it's finished
        [self accumulateChangedNames:_names];
        return;
    }

    const VFSListingPtr listing = m_Data.ListingPtr();
    if( listing == nullptr || listing->Count() == 0 || !listing->IsUniform() || !listing->HasCommonHost() ||
        !listing->HasCommonDirectory() ) {
        [self refreshPanel];
        return;
    }

    const VFSHostPtr host = self.vfs;
    const std::string directory = m_Data.DirectoryPathWithTrailingSlash();
    if( host == nullptr || directory.empty() ) {
        [self refreshPanel];
        return;
    }

    struct Change {
        std::string name;
        int old_index;
    };
    std::vector<Change> changes;
    changes.reserve(_names.size());
    for( const auto &name : _names ) {
        // m_Data is a main-thread-only object, so resolve the names against the listing here
        const auto indices = m_Data.RawIndicesForName(name);
        changes.push_back(Change{.name = name, .old_index = indices.empty() ? -1 : static_cast<int>(indices.front())});
    }

    constexpr unsigned kOffMainPatchThreshold = 2048;
    std::shared_ptr<data::Model::PatchSnapshot> patch_snapshot;
    if( listing->Count() >= kOffMainPatchThreshold )
        patch_snapshot = std::make_shared<data::Model::PatchSnapshot>(m_Data.SnapshotForPatch());

    const unsigned long fetch_flags = m_VFSFetchingFlags;
    __weak PanelController *weak_self = self;
    m_DirectoryReLoadingQ.Run([=] {
        if( m_DirectoryReLoadingQ.IsStopped() )
            return;
        const auto perf_begin = std::chrono::steady_clock::now();

        const auto cancel_checker = VFSCancelChecker([&] { return m_DirectoryReLoadingQ.IsStopped(); });
        std::vector<unsigned> removed;
        std::vector<VFSListingPtr> appended;
        bool need_full_reload = false;
        if( changes.size() > 16 && host->IsNativeFS() ) {
            std::vector<std::expected<VFSListingPtr, Error>> results(changes.size(),
                                                                     std::unexpected(Error{Error::POSIX, ECANCELED}));
            std::vector<size_t> indices(changes.size());
            std::iota(indices.begin(), indices.end(), size_t{0});
            std::atomic_bool aborted{false};
            pstld::for_each(indices.begin(), indices.end(), [&](const size_t _idx) {
                if( aborted.load(std::memory_order_relaxed) || m_DirectoryReLoadingQ.IsStopped() )
                    return;
                auto fetched =
                    host->FetchSingleItemListing(directory + changes[_idx].name, fetch_flags, cancel_checker);
                if( !fetched && !(fetched.error().Domain() == Error::POSIX && fetched.error().Code() == ENOENT) )
                    aborted.store(true, std::memory_order_relaxed);
                results[_idx] = std::move(fetched);
            });
            if( m_DirectoryReLoadingQ.IsStopped() )
                return;
            removed.reserve(changes.size());
            appended.reserve(changes.size());
            for( size_t i = 0; i < changes.size(); ++i ) {
                auto &fetched = results[i];
                if( fetched ) {
                    appended.emplace_back(std::move(*fetched));
                    if( changes[i].old_index >= 0 )
                        removed.emplace_back(static_cast<unsigned>(changes[i].old_index));
                }
                else if( fetched.error().Domain() == Error::POSIX && fetched.error().Code() == ENOENT ) {
                    if( changes[i].old_index >= 0 )
                        removed.emplace_back(static_cast<unsigned>(changes[i].old_index));
                }
                else {
                    if( std::getenv("NC_PERF_LOG") != nullptr )
                        PerfLog("[perf] incr.fetch-failed domain={} code={} name={}",
                                fetched.error().Domain(),
                                fetched.error().Code(),
                                changes[i].name);
                    need_full_reload = true;
                    break;
                }
            }
        }
        else {
            for( const auto &change : changes ) {
                if( m_DirectoryReLoadingQ.IsStopped() )
                    return;
                const std::expected<VFSListingPtr, Error> fetched =
                    host->FetchSingleItemListing(directory + change.name, fetch_flags, cancel_checker);
                if( m_DirectoryReLoadingQ.IsStopped() )
                    return;
                if( fetched ) {
                    appended.emplace_back(*fetched);
                    if( change.old_index >= 0 )
                        removed.emplace_back(static_cast<unsigned>(change.old_index));
                }
                else if( fetched.error().Domain() == Error::POSIX && fetched.error().Code() == ENOENT ) {
                    // the entry is really gone
                    if( change.old_index >= 0 )
                        removed.emplace_back(static_cast<unsigned>(change.old_index));
                }
                else {
                    // something unusual, e.g. a permission problem - let the slow path deal with it
                    if( std::getenv("NC_PERF_LOG") != nullptr )
                        PerfLog("[perf] incr.fetch-failed domain={} code={} name={}",
                                fetched.error().Domain(),
                                fetched.error().Code(),
                                change.name);
                    need_full_reload = true;
                    break;
                }
            }
        }

        if( m_DirectoryReLoadingQ.IsStopped() )
            return;

        if( need_full_reload ) {
            dispatch_to_main_queue([=] {
                if( PanelController *const pc = weak_self )
                    [pc refreshPanel];
            });
            return;
        }

        if( removed.empty() && appended.empty() )
            return;

        std::ranges::sort(removed);
        removed.erase(std::ranges::unique(removed).begin(), removed.end());
        const unsigned appended_count = static_cast<unsigned>(appended.size());
        const auto perf_fetched = std::chrono::steady_clock::now();
        // the bulk implementation is the fast path, the generic one handles the listings that
        // carry per-item extras (display names, tags, symlinks)
        VFSListingPtr patched = VFSListing::ProducePatchedListing(*listing, removed, appended);
        if( patched == nullptr )
            patched = ProducePatchedListingGeneric(*listing, removed, appended);
        if( std::getenv("NC_PERF_LOG") != nullptr ) {
            using namespace std::chrono;
            const auto perf_end = steady_clock::now();
            const auto ms = [](auto _from, auto _to) {
                return static_cast<double>(duration_cast<microseconds>(_to - _from).count()) / 1000.0;
            };
            PerfLog("[perf] incr k={} removed={} appended={} mem={:.1f}MB fetch={:.1f}ms patch={:.1f}ms",
                    changes.size(),
                    removed.size(),
                    appended_count,
                    patched ? static_cast<double>(patched->ApproximateMemoryFootprint()) / (1024.0 * 1024.0) : 0.0,
                    ms(perf_begin, perf_fetched),
                    ms(perf_fetched, perf_end));
        }
        if( patched == nullptr ) {
            Log::Warn("[PanelController] failed to patch the listing, falling back to a full reload");
            dispatch_to_main_queue([=] {
                if( PanelController *const pc = weak_self )
                    [pc refreshPanel];
            });
            return;
        }

        if( m_DirectoryReLoadingQ.IsStopped() )
            return;

        std::shared_ptr<data::Model::PreparedPatch> prepared_patch;
        if( patch_snapshot != nullptr && patched->IsUniform() ) {
            try {
                prepared_patch = std::make_shared<data::Model::PreparedPatch>(
                    data::Model::PreparePatch(patched, removed, appended_count, std::move(*patch_snapshot)));
            } catch( ... ) {
                prepared_patch.reset();
            }
            *patch_snapshot = {};
            if( m_DirectoryReLoadingQ.IsStopped() )
                return;
        }

        dispatch_to_main_queue([=] {
            PanelController *const pc = weak_self;
            if( pc == nil )
                return;
            if( pc.currentDirectoryPath != directory )
                return;
            if( pc->m_Data.ListingPtr() != listing ) {
                // Another load, streaming chunk, or reload replaced the model while this patch was
                // built - applying raw indices computed against the old listing would mismatch or
                // corrupt the model. Replay the changed names against the current listing instead.
                if( !pc->m_PendingFullRefresh ) {
                    Log::Debug("[PanelController] discarding stale incremental patch; replaying {} change(s)",
                               changes.size());
                    std::vector<std::string> replay_names;
                    replay_names.reserve(changes.size());
                    for( const auto &change : changes )
                        replay_names.push_back(change.name);
                    [pc accumulateChangedNames:replay_names];
                }
                return;
            }
            if( prepared_patch != nullptr )
                [pc applyPreparedPatch:std::move(*prepared_patch) fallbackRemoved:removed];
            else
                [pc applyPatchedListing:patched removed:removed appended:appended_count];
            if( _oldest_event_ticks > std::chrono::nanoseconds{0} )
                pc->m_LastCleanIncrementalTicks = std::max(pc->m_LastCleanIncrementalTicks, _oldest_event_ticks);
        });
    });
}

- (void)applyPreparedPatch:(data::Model::PreparedPatch &&)_prepared
           fallbackRemoved:(const std::vector<unsigned> &)_removed
{
    const VFSListingPtr patched_listing = _prepared.listing;
    const bool removed_empty = _removed.empty();
    const size_t removed_count = _removed.size();
    const unsigned appended = _prepared.appended_count;
    Log::Info("Applying a prepared patched listing, {} entries ({} dropped, {} added)",
              patched_listing->Count(),
              removed_count,
              appended);
    [self cancelBackgroundOperationsUpdatingQuickLook:false];
    const std::optional<std::string> top_item = [m_View topVisibleItemName];
    const NSPoint viewport_position = [m_View viewportScrollPosition];
    if( std::getenv("NC_PERF_LOG") != nullptr )
        PerfLog("[perf] anchor {}", top_item ? *top_item : std::string{"<none>"});
    const auto perf_begin = std::chrono::steady_clock::now();
    const auto pers = CursorBackup{m_View.curpos, m_Data};
    if( !m_Data.InstallPreparedPatch(std::move(_prepared)) )
        m_Data.ApplyPatchedListing(patched_listing, _removed, appended);
    const auto perf_patched = std::chrono::steady_clock::now();
    m_DataGeneration++;
    const auto perf_view_begin = std::chrono::steady_clock::now();
    [m_View dataUpdated];
    const auto perf_view_done = std::chrono::steady_clock::now();
    [m_QuickSearch dataUpdated];
    const auto perf_qs_done = std::chrono::steady_clock::now();
    const bool focused_requested = [self checkAgainstRequestedFocusing];
    if( focused_requested ) {
        Log::Trace("Cursor position was changed by requested focusing, skipping RestoredCursorPosition()");
    }
    else {
        m_View.curpos = pers.RestoredCursorPosition();
    }
    [self onCursorChanged];
    if( !focused_requested ) {
        if( removed_empty && appended != 0 && !std::isnan(viewport_position.x) && !std::isnan(viewport_position.y) )
            [m_View restoreViewportScrollPosition:viewport_position];
        else if( top_item )
            [m_View scrollToTopItemNamed:*top_item];
    }
    [m_View setNeedsDisplay];
    if( std::getenv("NC_PERF_LOG") != nullptr ) {
        using namespace std::chrono;
        const auto perf_end = steady_clock::now();
        const auto ms = [](auto _from, auto _to) {
            return static_cast<double>(duration_cast<microseconds>(_to - _from).count()) / 1000.0;
        };
        PerfLog("[perf] incr.ui.prep n={} model={:.1f}ms view={:.1f}ms qs={:.1f}ms rest={:.1f}ms total={:.1f}ms",
                patched_listing->Count(),
                ms(perf_begin, perf_patched),
                ms(perf_view_begin, perf_view_done),
                ms(perf_view_done, perf_qs_done),
                ms(perf_qs_done, perf_end),
                ms(perf_begin, perf_end));
    }
}

- (void)applyPatchedListing:(const VFSListingPtr &)_listing
                    removed:(const std::vector<unsigned> &)_removed
                   appended:(unsigned)_appended
{
    [self applyPatchedListing:_listing removed:_removed appended:_appended cancelBackgroundOperations:true];
}

- (void)applyPatchedListing:(const VFSListingPtr &)_listing
                       removed:(const std::vector<unsigned> &)_removed
                      appended:(unsigned)_appended
    cancelBackgroundOperations:(bool)_cancel_background
{
    Log::Info(
        "Applying a patched listing, {} entries ({} dropped, {} added)", _listing->Count(), _removed.size(), _appended);
    if( _cancel_background )
        [self cancelBackgroundOperationsUpdatingQuickLook:false];
    // The table reloads its rows wholesale when the count changes by more than a thousand - keep
    // the item the user is looking at in place instead of dropping the viewport to the top.
    const std::optional<std::string> top_item = [m_View topVisibleItemName];
    const NSPoint viewport_position = [m_View viewportScrollPosition];
    if( std::getenv("NC_PERF_LOG") != nullptr )
        PerfLog("[perf] anchor {}", top_item ? *top_item : std::string{"<none>"});
    const auto perf_begin = std::chrono::steady_clock::now();
    const auto pers = CursorBackup{m_View.curpos, m_Data};
    m_Data.ApplyPatchedListing(_listing, _removed, _appended);
    const auto perf_patched = std::chrono::steady_clock::now();
    m_DataGeneration++;
    const auto perf_view_begin = std::chrono::steady_clock::now();
    [m_View dataUpdated];
    const auto perf_view_done = std::chrono::steady_clock::now();
    [m_QuickSearch dataUpdated];
    const auto perf_qs_done = std::chrono::steady_clock::now();
    const bool focused_requested = [self checkAgainstRequestedFocusing];
    if( focused_requested ) {
        Log::Trace("Cursor position was changed by requested focusing, skipping RestoredCursorPosition()");
    }
    else {
        m_View.curpos = pers.RestoredCursorPosition();
    }
    [self onCursorChanged];
    if( !focused_requested ) {
        if( _removed.empty() && _appended != 0 && !std::isnan(viewport_position.x) && !std::isnan(viewport_position.y) )
            [m_View restoreViewportScrollPosition:viewport_position];
        else if( top_item )
            [m_View scrollToTopItemNamed:*top_item];
    }
    [m_View setNeedsDisplay];
    if( std::getenv("NC_PERF_LOG") != nullptr ) {
        using namespace std::chrono;
        const auto perf_end = steady_clock::now();
        const auto ms = [](auto _from, auto _to) {
            return static_cast<double>(duration_cast<microseconds>(_to - _from).count()) / 1000.0;
        };
        PerfLog("[perf] incr.ui n={} model={:.1f}ms view={:.1f}ms qs={:.1f}ms rest={:.1f}ms total={:.1f}ms",
                _listing->Count(),
                ms(perf_begin, perf_patched),
                ms(perf_view_begin, perf_view_done),
                ms(perf_view_done, perf_qs_done),
                ms(perf_qs_done, perf_end),
                ms(perf_begin, perf_end));
    }
}

- (void)applyPreparedAppend:(data::Model::PreparedAppend &&)_prepared
              fallbackBatch:(const std::vector<VFSListingPtr> &)_batch
{
    const VFSListingPtr current_base = m_Data.ListingPtr();
    if( !current_base || !current_base->IsUniform() )
        return;
    if( current_base != _prepared.base_listing ) {
        VFSListingPtr patched = VFSListing::ProducePatchedListing(*current_base, {}, _batch);
        if( patched == nullptr )
            patched = ProducePatchedListingGeneric(*current_base, {}, _batch);
        if( patched != nullptr )
            [self applyPatchedListing:patched
                                   removed:{}
                                  appended:_prepared.appended_count
                cancelBackgroundOperations:false];
        return;
    }

    const VFSListingPtr patched_listing = _prepared.listing;
    const unsigned appended = _prepared.appended_count;
    Log::Info("Applying a prepared streaming append, {} entries ({} added)", patched_listing->Count(), appended);

    const std::optional<std::string> top_item = [m_View topVisibleItemName];
    const NSPoint viewport_position = [m_View viewportScrollPosition];
    if( std::getenv("NC_PERF_LOG") != nullptr )
        PerfLog("[perf] anchor {}", top_item ? *top_item : std::string{"<none>"});
    const auto perf_begin = std::chrono::steady_clock::now();
    const auto pers = CursorBackup{m_View.curpos, m_Data};
    if( !m_Data.TryInstallPreparedAppend(std::move(_prepared)) )
        m_Data.ApplyPatchedListing(patched_listing, {}, appended);
    const auto perf_patched = std::chrono::steady_clock::now();
    m_DataGeneration++;
    const auto perf_view_begin = std::chrono::steady_clock::now();
    [m_View dataUpdated];
    const auto perf_view_done = std::chrono::steady_clock::now();
    [m_QuickSearch dataUpdated];
    const auto perf_qs_done = std::chrono::steady_clock::now();
    const bool focused_requested = [self checkAgainstRequestedFocusing];
    if( focused_requested ) {
        Log::Trace("Cursor position was changed by requested focusing, skipping RestoredCursorPosition()");
    }
    else {
        m_View.curpos = pers.RestoredCursorPosition();
    }
    [self onCursorChanged];
    if( !focused_requested ) {
        if( appended != 0 && !std::isnan(viewport_position.x) && !std::isnan(viewport_position.y) )
            [m_View restoreViewportScrollPosition:viewport_position];
        else if( top_item )
            [m_View scrollToTopItemNamed:*top_item];
    }
    [m_View setNeedsDisplay];
    if( std::getenv("NC_PERF_LOG") != nullptr ) {
        using namespace std::chrono;
        const auto perf_end = steady_clock::now();
        const auto ms = [](auto _from, auto _to) {
            return static_cast<double>(duration_cast<microseconds>(_to - _from).count()) / 1000.0;
        };
        PerfLog("[perf] incr.ui n={} model={:.1f}ms view={:.1f}ms qs={:.1f}ms rest={:.1f}ms total={:.1f}ms",
                patched_listing->Count(),
                ms(perf_begin, perf_patched),
                ms(perf_view_begin, perf_view_done),
                ms(perf_view_done, perf_qs_done),
                ms(perf_qs_done, perf_end),
                ms(perf_begin, perf_end));
    }
}

- (void)setListingIncomplete:(bool)_incomplete
{
    m_Data.SetIncomplete(_incomplete);
    [m_View.headerView setIncomplete:_incomplete];
}

- (void)installPreparedReload:(data::Model::PreparedLoad &&)_prepared
{
    assert(dispatch_is_main_queue());
    [self cancelBackgroundOperationsUpdatingQuickLook:false];
    const std::optional<std::string> top_item = [m_View topVisibleItemName];
    const auto pers = CursorBackup{m_View.curpos, m_Data};
    m_Data.InstallLoad(std::move(_prepared));
    [self setListingIncomplete:false];
    m_DataGeneration++;
    [m_View dataUpdated];
    [m_QuickSearch dataUpdated];
    const bool focused_requested = [self checkAgainstRequestedFocusing];
    if( focused_requested ) {
        Log::Trace("Cursor position was changed by requested focusing, skipping RestoredCursorPosition()");
    }
    else {
        m_View.curpos = pers.RestoredCursorPosition();
    }
    [self onCursorChanged];
    if( !focused_requested && top_item )
        [m_View scrollToTopItemNamed:*top_item];
    [m_View setNeedsDisplay];
}

- (void)refreshPanelDiscardingCaches:(bool)_force
{
    Log::Debug("refreshPanelDiscardingCaches:{} was called", _force);

    if( m_View == nil )
        return; // guard agains calls from init process
    if( &m_Data.Listing() == VFSListing::EmptyListing().get() )
        return; // guard agains calls from init process

    if( !m_DirectoryLoadingQ.Empty() || m_PendingStreamingInstalls.load(std::memory_order_acquire) != 0 ||
        m_DirectoryReLoadingQ.Length() >= 2 ) {
        Log::Debug("Coalescing refresh request while loading/reloading is busy (reload queue len={})",
                   m_DirectoryReLoadingQ.Length());
        m_PendingFullRefresh = true;
        m_PendingFullRefreshForce = m_PendingFullRefreshForce || _force;
        m_PendingChangedNames.clear();
        m_OldestPendingChangeTicks = std::chrono::nanoseconds{0};
        m_PendingRefreshDeferred = true;
        [self drainPendingRefreshIfIdle];
        return;
    }

    // later: maybe check PanelType somehow

    if( m_FlatView ) {
        [self reloadFlatView];
        return;
    }

    if( self.isUniform ) {
        const auto fetch_flags = m_VFSFetchingFlags | (_force ? VFSFlags::F_ForceRefresh : 0);
        const auto dirpath = m_Data.DirectoryPathWithTrailingSlash();
        const auto vfs = self.vfs;
        const uint64_t expected_epoch = m_NavigationEpoch.load();
        // the model is main-thread-only, so its state is captured here and the heavy merging is
        // done on the reloading queue
        const auto snapshot = std::make_shared<data::Model::ReloadSnapshot>(m_Data.SnapshotForReload());

        m_DirectoryReLoadingQ.Run([=] {
            if( m_DirectoryReLoadingQ.IsStopped() ) {
                Log::Trace("[PanelController refreshPanelDiscardingCaches] cancelled the refresh");
                return;
            }
            const auto fetch_start_ticks = nc::base::machtime();
            const std::expected<VFSListingPtr, Error> listing =
                vfs->FetchDirectoryListing(dirpath, fetch_flags, [&] { return m_DirectoryReLoadingQ.IsStopped(); });
            if( m_DirectoryReLoadingQ.IsStopped() ) {
                Log::Trace("[PanelController refreshPanelDiscardingCaches] cancelled the refresh");
                return;
            }
            std::shared_ptr<data::Model::PreparedLoad> prepared;
            if( listing ) {
                try {
                    prepared = std::make_shared<data::Model::PreparedLoad>(
                        data::Model::PrepareReload(*listing, std::move(*snapshot)));
                } catch( ... ) {
                    prepared.reset();
                }
            }
            dispatch_to_main_queue([=] {
                if( m_NavigationEpoch.load() != expected_epoch || self.currentDirectoryPath != dirpath ) {
                    Log::Debug(
                        "[PanelController refreshPanelDiscardingCaches]: discarding a stale request to refresh '{}'",
                        dirpath);
                    return;
                }

                if( prepared ) {
                    m_LastFullReloadStartTicks = std::max(m_LastFullReloadStartTicks, fetch_start_ticks);
                    [self installPreparedReload:std::move(*prepared)];
                }
                else if( listing ) {
                    m_LastFullReloadStartTicks = std::max(m_LastFullReloadStartTicks, fetch_start_ticks);
                    [self reloadRefreshedListing:*listing];
                }
                else
                    [self recoverFromInvalidDirectory];
            });
        });
    }
    else {
        const VFSListingPtr captured_listing = m_Data.ListingPtr();
        const uint64_t expected_epoch = m_NavigationEpoch.load();
        if( !captured_listing )
            return;
        auto snapshot = std::make_shared<data::Model::ReloadSnapshot>(m_Data.SnapshotForReload());
        m_DirectoryReLoadingQ.Run([=] {
            if( m_DirectoryReLoadingQ.IsStopped() )
                return;
            const auto fetch_start_ticks = nc::base::machtime();
            const auto listing = VFSListing::ProduceUpdatedTemporaryPanelListing(
                *captured_listing, [&] { return m_DirectoryReLoadingQ.IsStopped(); });
            if( !listing || m_DirectoryReLoadingQ.IsStopped() )
                return;
            auto prepared =
                std::make_shared<data::Model::PreparedLoad>(data::Model::PrepareReload(listing, std::move(*snapshot)));
            if( m_DirectoryReLoadingQ.IsStopped() )
                return;
            dispatch_to_main_queue([=] {
                if( m_NavigationEpoch.load() != expected_epoch || m_Data.ListingPtr() != captured_listing )
                    return;
                m_LastFullReloadStartTicks = std::max(m_LastFullReloadStartTicks, fetch_start_ticks);
                [self installPreparedReload:std::move(*prepared)];
            });
        });
    }
}

- (void)refreshPanel
{
    Log::Trace("[Panel refreshPanel] was called");
    [self refreshPanelDiscardingCaches:false];
}

- (void)forceRefreshPanel
{
    Log::Trace("[Panel forceRefreshPanel] was called");
    [self refreshPanelDiscardingCaches:true];
}

- (int)bidForHandlingKeyDown:(NSEvent *)_event forPanelView:(PanelView *) [[maybe_unused]] _panel_view
{
    // this is doubtful, actually. need to figure out something clearer:
    if( m_Data.IsLoaded() )
        m_PendingInitialLocation.reset();
    [self clearFocusingRequest]; // on any key press we clear entry selection request, if any

    const auto keycode = _event.keyCode;
    if( keycode == 53 ) { // Esc button
        if( m_IsAnythingWorksInBackground )
            return panel::view::BiddingPriority::Default;
        if( self.quickLook || self.briefSystemOverview )
            return panel::view::BiddingPriority::Default;
        ;
    }

    return panel::view::BiddingPriority::Skip;
}

- (void)handleKeyDown:(NSEvent *)_event forPanelView:(PanelView *) [[maybe_unused]] _panel_view
{
    const auto keycode = _event.keyCode;
    if( keycode == 53 ) { // Esc button
        if( m_IsAnythingWorksInBackground ) {
            [self CancelBackgroundOperations];
            return;
        }
        if( self.quickLook || self.briefSystemOverview ) {
            [self.state closeAttachedUI:self];
            return;
        }
    }
}

- (void)calculateSizesOfItems:(const std::vector<VFSListingItem> &)_items
{
    if( !_items.empty() ) {
        m_DirectorySizeCountingQ.Run([=] { [self doCalculateSizesOfItems:_items]; });
    }
}

- (void)doCalculateSizesOfItems:(const std::vector<VFSListingItem> &)_items
{
    dispatch_assert_background_queue();
    assert(!_items.empty());

    std::vector<VFSListingItem> dir_items;
    dir_items.reserve(_items.size());
    bool all_native = true;
    for( const auto &item : _items ) {
        if( !item.IsDir() )
            continue;
        if( !item.Host()->IsNativeFS() )
            all_native = false;
        dir_items.emplace_back(item);
    }
    if( dir_items.empty() )
        return;

    const auto post_commit = [self](panel::CalculatedSizesBatch &&_calculated) {
        if( _calculated.items.empty() )
            return;
        auto commit_batch = [self, calculated = std::move(_calculated)] {
            assert(!calculated.items.empty());

            // may cause re-sorting if current sorting is by size so save the cursor
            const auto pers = CursorBackup{m_View.curpos, m_Data};

            size_t num_set = 0;
            if( &m_Data.Listing() == calculated.items.front().Listing().get() ) {
                // the listing is the same, can use indices directly
                std::vector<unsigned> raw_indices(calculated.items.size());
                std::ranges::transform(calculated.items, raw_indices.begin(), [](auto &i) { return i.Index(); });
                num_set = m_Data.SetCalculatedSizesForDirectories(raw_indices, calculated.sizes);
            }
            else {
                // the listing has changed, need to use indirects: filename and directory
                std::vector<std::string_view> filenames(calculated.items.size());
                std::vector<std::string_view> directories(calculated.items.size());
                std::ranges::transform(
                    calculated.items, filenames.begin(), [](auto &i) { return std::string_view{i.Filename()}; });
                std::ranges::transform(
                    calculated.items, directories.begin(), [](auto &i) { return std::string_view{i.Directory()}; });
                num_set = m_Data.SetCalculatedSizesForDirectories(filenames, directories, calculated.sizes);
            }
            if( num_set != 0 ) {
                const auto sort = m_Data.SortMode().sort;
                if( sort == data::SortMode::SortBySize || sort == data::SortMode::SortBySizeRev ) {
                    [m_View dataUpdated];
                    m_View.curpos = pers.RestoredCursorPosition();
                }
                else {
                    [m_View volatileDataChanged];
                }
                [self updateAttachedQuickLook];
            }
        };
        dispatch_to_main_queue(std::move(commit_batch));
    };

    constexpr auto kCommitInterval = std::chrono::milliseconds{75};
    const size_t hw = std::max<size_t>(1, std::thread::hardware_concurrency());
    const size_t worker_count = all_native ? std::min<size_t>({dir_items.size(), hw, size_t{6}}) : size_t{1};

    std::atomic<size_t> next_index{0};
    std::mutex batch_mutex;
    panel::CalculatedSizesBatch pending_batch;
    auto last_commit_time = std::chrono::steady_clock::now();

    auto worker = [&] {
        while( true ) {
            if( m_DirectorySizeCountingQ.IsStopped() )
                return;
            const size_t idx = next_index.fetch_add(1, std::memory_order_relaxed);
            if( idx >= dir_items.size() )
                return;

            const auto &i = dir_items[idx];
            const std::expected<uint64_t, Error> result = i.Host()->CalculateDirectorySize(
                !i.IsDotDot() ? i.Path() : i.Directory(), [self] { return m_DirectorySizeCountingQ.IsStopped(); });

            if( !result )
                continue; // silently skip items that caused errors while calculating size

            panel::CalculatedSizesBatch to_commit;
            {
                const std::lock_guard<std::mutex> lock(batch_mutex);
                pending_batch.items.emplace_back(i);
                pending_batch.sizes.emplace_back(*result);
                const auto now = std::chrono::steady_clock::now();
                if( now - last_commit_time >= kCommitInterval ) {
                    to_commit.items.swap(pending_batch.items);
                    to_commit.sizes.swap(pending_batch.sizes);
                    last_commit_time = now;
                }
            }
            if( !to_commit.items.empty() )
                post_commit(std::move(to_commit));
        }
    };

    if( worker_count <= 1 ) {
        worker();
    }
    else {
        nc::base::DispatchGroup group{nc::base::DispatchGroup::Default};
        for( size_t w = 1; w < worker_count; ++w )
            group.Run(worker);
        worker();
        group.Wait();
    }

    if( !m_DirectorySizeCountingQ.IsStopped() ) {
        panel::CalculatedSizesBatch remaining;
        {
            const std::lock_guard<std::mutex> lock(batch_mutex);
            remaining.items.swap(pending_batch.items);
            remaining.sizes.swap(pending_batch.sizes);
        }
        if( !remaining.items.empty() )
            post_commit(std::move(remaining));
    }
}

- (void)CancelBackgroundOperations
{
    [self cancelBackgroundOperationsUpdatingQuickLook:true];
}

- (void)cancelBackgroundOperationsUpdatingQuickLook:(bool)_update_quick_look
{
    // Invalidate the chunks of an incremental load that is being torn down: the fetching queue
    // will stop at its next checkpoint, but the chunks it has already posted must not land on top
    // of whatever gets installed instead.
    m_StreamingLoadId.fetch_add(1);
    if( m_PendingDirectoryChangeRequest && m_PendingDirectoryChangeRequest->LoadingResultCallback ) {
        m_PendingDirectoryChangeRequest->LoadingResultCallback(std::unexpected(Error{Error::POSIX, ECANCELED}));
    }
    m_PendingDirectoryChangeRequest.reset();
    m_PendingLoadingTask = nullptr;
    m_DirectorySizeCountingQ.Stop();
    m_DirectoryLoadingQ.Stop();
    m_DirectoryReLoadingQ.Stop();
    [self cancelPreviewSizeCalculation];
    if( _update_quick_look )
        [self updateAttachedQuickLook];
}

- (bool)isCalculatingDirectorySizes
{
    return !m_DirectorySizeCountingQ.Empty();
}

- (bool)isCalculatingSizeForItem:(const VFSListingItem &)_item
{
    dispatch_assert_main_queue();
    if( !_item )
        return false;
    if( m_PreviewSizeCancel && !m_PreviewSizeCancel->load(std::memory_order_relaxed) &&
        _item.Path() == m_PreviewSizePath && _item.Host() == m_PreviewSizeHost.lock() )
        return true;
    return !m_DirectorySizeCountingQ.Empty();
}

- (void)cancelPreviewSizeCalculation
{
    dispatch_assert_main_queue();
    ++m_PreviewSizeTicket;
    if( m_PreviewSizeCancel ) {
        m_PreviewSizeCancel->store(true, std::memory_order_relaxed);
        m_PreviewSizeCancel.reset();
    }
    m_PreviewSizePath.clear();
    m_PreviewSizeHost.reset();
}

- (void)applyCalculatedSize:(uint64_t)_size forItem:(const VFSListingItem &)_item
{
    dispatch_assert_main_queue();

    const auto pers = CursorBackup{m_View.curpos, m_Data};

    size_t num_set = 0;
    const std::array<uint64_t, 1> sizes = {_size};
    if( &m_Data.Listing() == _item.Listing().get() ) {
        const std::array<unsigned, 1> raw_indices = {_item.Index()};
        num_set = m_Data.SetCalculatedSizesForDirectories(raw_indices, sizes);
    }
    else {
        const std::array<std::string_view, 1> filenames = {std::string_view{_item.Filename()}};
        const std::array<std::string_view, 1> directories = {std::string_view{_item.Directory()}};
        num_set = m_Data.SetCalculatedSizesForDirectories(filenames, directories, sizes);
    }
    if( num_set != 0 ) {
        const auto sort = m_Data.SortMode().sort;
        if( sort == data::SortMode::SortBySize || sort == data::SortMode::SortBySizeRev ) {
            [m_View dataUpdated];
            [m_View volatileDataChanged];
            m_View.curpos = pers.RestoredCursorPosition();
        }
        else {
            [m_View volatileDataChanged];
        }
    }
    [self updateAttachedQuickLook];
}

- (void)calculateSizeForPreviewedItem:(const VFSListingItem &)_item debounce:(bool)_debounce force:(bool)_force
{
    dispatch_assert_main_queue();

    if( !_item || !_item.IsDir() || _item.IsDotDot() ) {
        [self cancelPreviewSizeCalculation];
        return;
    }

    const std::string path = _item.Path();
    const VFSHostPtr &host = _item.Host();
    if( !_force && m_PreviewSizeCancel && !m_PreviewSizeCancel->load(std::memory_order_relaxed) &&
        path == m_PreviewSizePath && host == m_PreviewSizeHost.lock() ) {
        return;
    }

    if( !_force && &m_Data.Listing() == _item.Listing().get() &&
        m_Data.VolatileDataAtRawPosition(_item.Index()).is_size_calculated() ) {
        [self cancelPreviewSizeCalculation];
        return;
    }

    [self cancelPreviewSizeCalculation];

    auto cancel = std::make_shared<std::atomic_bool>(false);
    m_PreviewSizeCancel = cancel;
    m_PreviewSizePath = path;
    m_PreviewSizeHost = host;
    const uint64_t ticket = ++m_PreviewSizeTicket;

    __weak PanelController *weakself = self;
    auto work = [weakself, item = _item, path, host, ticket, cancel] {
        if( cancel->load(std::memory_order_relaxed) )
            return;

        const std::expected<uint64_t, Error> result =
            host->CalculateDirectorySize(path, [cancel] { return cancel->load(std::memory_order_relaxed); });

        if( cancel->load(std::memory_order_relaxed) )
            return;

        dispatch_to_main_queue([weakself, item, ticket, cancel, result] {
            PanelController *const pc = weakself;
            if( pc == nil || ticket != pc->m_PreviewSizeTicket || cancel->load(std::memory_order_relaxed) )
                return;
            pc->m_PreviewSizeCancel.reset();
            pc->m_PreviewSizePath.clear();
            pc->m_PreviewSizeHost.reset();
            if( result )
                [pc applyCalculatedSize:*result forItem:item];
            else
                [pc updateAttachedQuickLook];
        });
    };

    const dispatch_queue_t q = dispatch_get_global_queue(QOS_CLASS_UTILITY, 0);
    if( _debounce )
        dispatch_after(g_PreviewSizeDebounceDelay, q, std::move(work));
    else
        dispatch_async(q, std::move(work));
}

- (void)startPendingDirectoryLoadIfPossible
{
    dispatch_assert_main_queue();
    if( !m_DirectoryLoadingQ.Empty() )
        return;
    if( m_PendingDirectoryChangeRequest ) {
        std::shared_ptr<DirectoryChangeRequest> request = std::move(m_PendingDirectoryChangeRequest);
        m_PendingDirectoryChangeRequest.reset();
        [self GoToDirWithContext:request];
        return;
    }

    if( m_PendingLoadingTask ) {
        std::function<void(const std::function<bool()> &)> task = std::move(m_PendingLoadingTask);
        m_PendingLoadingTask = nullptr;
        m_DirectoryLoadingQ.Run(
            [task = std::move(task), sq = &m_DirectoryLoadingQ] { task([sq] { return sq->IsStopped(); }); });
    }
}

- (void)updateSpinningIndicator
{
    dispatch_assert_main_queue();

    size_t ext_activities_no = call_locked(m_ActivitiesTicketsLock, [&] { return m_ActivitiesTickets.size(); });
    bool is_anything_working = !m_DirectorySizeCountingQ.Empty() || !m_DirectoryLoadingQ.Empty() ||
                               !m_DirectoryReLoadingQ.Empty() || ext_activities_no > 0;

    if( is_anything_working == m_IsAnythingWorksInBackground )
        return; // nothing to update;

    if( is_anything_working ) {
        // there should be 100ms of workload before the user gets the spinning indicator
        dispatch_to_main_queue_after(100ms, [=] {
            // need to check if task was already done
            if( m_IsAnythingWorksInBackground )
                [m_View.busyIndicator startAnimation:nil];
        });
    }
    else
        [m_View.busyIndicator stopAnimation:nil];

    m_IsAnythingWorksInBackground = is_anything_working;
}

- (void)selectEntriesWithFilenames:(const std::vector<std::string> &)_filenames
{
    for( auto &i : _filenames )
        m_Data.CustomFlagsSelectSorted(m_Data.SortedIndexForName(i), true);
    [m_View volatileDataChanged];
}

- (void)setEntriesSelection:(const std::vector<bool> &)_selection
{
    if( m_Data.CustomFlagsSelectSorted(_selection) )
        [m_View volatileDataChanged];
}

- (void)setSelectionForItemAtIndex:(int)_index selected:(bool)_selected
{
    if( m_Data.VolatileDataAtSortPosition(_index).is_selected() == _selected )
        return;
    m_Data.CustomFlagsSelectSorted(_index, _selected);
    [m_View volatileDataChanged];
}

- (void)deselectItemsAtSortedIndices:(std::span<const int>)_indices
{
    bool changed = false;
    const int sorted_count = m_Data.SortedEntriesCount();
    for( const int index : _indices ) {
        if( index < 0 || index >= sorted_count )
            continue;
        if( !m_Data.VolatileDataAtSortPosition(index).is_selected() )
            continue;
        m_Data.CustomFlagsSelectSorted(index, false);
        changed = true;
    }
    if( changed )
        [m_View volatileDataChanged];
}

- (void)onPathChanged
{
    Log::Trace("[PanelController onPathChanged] was called");
    // update directory changes notification ticket
    __weak PanelController *weakself = self;
    m_UpdatesObservationTicket.reset();
    m_PendingChangedNames.clear();
    m_OldestPendingChangeTicks = std::chrono::nanoseconds{0};
    m_PendingFullRefresh = false;
    m_PendingFullRefreshForce = false;
    m_PendingRefreshDeferred = false;
    m_LastFullReloadStartTicks = nc::base::machtime();
    m_LastCleanIncrementalTicks = std::chrono::nanoseconds{0};
    if( self.isUniform ) {
        const std::string current_directory_path = self.currentDirectoryPath;
        auto dir_change_callback = [=](std::span<const std::string> _changed_names) {
            // the handler may inject changes from different threads - hand them over by value
            const std::vector<std::string> changed_names(_changed_names.begin(), _changed_names.end());
            dispatch_to_main_queue([=] {
                Log::Debug("Got a notification about a directory change: '{}', {} changed entr{}",
                           current_directory_path,
                           changed_names.size(),
                           changed_names.size() == 1 ? "y" : "ies");
                PanelController *const pc = weakself;
                if( pc == nil )
                    return;
                if( pc.currentDirectoryPath != current_directory_path ) {
                    Log::Debug("Discarded a stale directory change notification");
                    return;
                }
                if( !changed_names.empty() ) {
                    if( std::getenv("NC_PERF_LOG") != nullptr )
                        PerfLog("[perf] change.paths n={}", changed_names.size());
                    [pc accumulateChangedNames:changed_names];
                }
                else {
                    if( std::getenv("NC_PERF_LOG") != nullptr )
                        PerfLog("[perf] change.no_paths -> full refresh");
                    [pc refreshPanel];
                }
            });
        };
        m_UpdatesObservationTicket =
            self.vfs->ObserveDirectoryChangesWithPaths(current_directory_path, std::move(dir_change_callback));
    }

    if( m_Data.IsLoaded() )
        m_PendingInitialLocation.reset();
    [self clearFocusingRequest];
    [m_QuickSearch setSearchCriteria:nil];

    [self.state PanelPathChanged:self];
    [self onCursorChanged];
    [self updateAttachedBriefSystemOverview];
    if( !m_FlatView && (m_Data.Listing().IsUniform() || m_Data.Listing().Count() <= 10'000) )
        m_History.Put(m_Data.Listing());

    [self markRestorableStateAsInvalid];
}

- (void)markRestorableStateAsInvalid
{
    if( auto wc = objc_cast<NCMainWindowController>(self.state.window.delegate) )
        [wc invalidateRestorableState];
}

- (void)onCursorChanged
{
    [self updateAttachedQuickLook];
}

- (void)updateAttachedQuickLook
{
    if( auto ql = self.quickLook )
        if( auto i = self.view.item )
            [ql previewVFSItem:vfs::VFSPath{i.Host(), i.Path()} forPanel:self];
}

- (void)updateAttachedBriefSystemOverview
{
    if( const auto bso = self.briefSystemOverview ) {
        if( auto i = self.view.item )
            [bso UpdateVFSTarget:i.Directory() host:i.Host()];
        else if( self.isUniform )
            [bso UpdateVFSTarget:self.currentDirectoryPath host:self.vfs];
    }
}

- (void)panelViewCursorChanged:(PanelView *) [[maybe_unused]] _view
{
    [self onCursorChanged];
}

- (NCPanelContextMenu *)panelView:(PanelView *)_view requestsContextMenuForItemNo:(int)_sort_pos
{
    dispatch_assert_main_queue();

    const auto clicked_item = m_Data.EntryAtSortPosition(_sort_pos);
    if( !clicked_item || (clicked_item.IsDotDot() && nc::panel::LocalParentForDotDot(clicked_item).empty()) )
        return nil;

    const auto clicked_item_vd = m_Data.VolatileDataAtSortPosition(_sort_pos);

    std::vector<VFSListingItem> vfs_items;
    if( clicked_item.IsDotDot() || !clicked_item_vd.is_selected() )
        vfs_items.emplace_back(clicked_item); // only clicked item
    else
        vfs_items = m_Data.SelectedEntriesSorted(); // all selected items

    for( auto &i : vfs_items )
        m_Data.VolatileDataAtRawPosition(i.Index()).toggle_highlight(true);
    [_view volatileDataChanged];

    NCPanelContextMenu *const menu = m_ContextMenuProvider(std::move(vfs_items), self);
    return menu;
}

- (void)contextMenuDidClose:(NSMenu *) [[maybe_unused]] _menu
{
    m_Data.CustomFlagsClearHighlights();
    [m_View volatileDataChanged];
}

static void ShowAlertAboutInvalidFilename(const std::string &_filename)
{
    NCAlert *const a = [[NCAlert alloc] init];
    auto fn = [NSString stringWithUTF8StdString:_filename];
    if( fn.length > 256 )
        fn = [[fn substringToIndex:256] stringByAppendingString:@"..."];

    const auto msg =
        NSLocalizedString(@"The name “%@” can’t be used.", "Message text when user is entering an invalid filename");
    a.messageText = [NSString stringWithFormat:msg, fn];
    const auto info = NSLocalizedString(@"Try using a name with fewer characters or without punctuation marks.",
                                        "Informative text when user is entering an invalid filename");
    a.informativeText = info;
    a.alertStyle = NSAlertStyleCritical;
    [a runModal];
}

- (void)requestQuickRenamingOfItem:(VFSListingItem)_item to:(const std::string &)_filename
{
    if( _filename == "." || _filename == ".." || !_item || _item.IsDotDot() || !_item.Host()->IsWritable() ||
        _filename == _item.Filename() )
        return;

    const auto &target_fn = _filename;

    // checking for invalid symbols
    if( !_item.Host()->ValidateFilename(target_fn) ) {
        ShowAlertAboutInvalidFilename(target_fn);
        return;
    }

    nc::ops::CopyingOptions opts;
    opts.docopy = false;

    const auto op = std::make_shared<nc::ops::Copying>(
        std::vector<VFSListingItem>{_item}, _item.Directory() + target_fn, _item.Host(), opts);

    if( self.isUniform && m_View.item && m_View.item.Filename() == _item.Filename() ) {
        std::string curr_path = self.currentDirectoryPath;
        auto curr_vfs = self.vfs;
        op->ObserveUnticketed(nc::ops::Operation::NotifyAboutCompletion, [=] {
            std::string final_fn = target_fn;
            if( const auto written = op->FirstWrittenDestinationPath() ) {
                if( const auto slash = written->rfind('/'); slash != std::string::npos && slash + 1 < written->size() )
                    final_fn = written->substr(slash + 1);
            }
            if( self.currentDirectoryPath == curr_path && self.vfs == curr_vfs )
                dispatch_to_main_queue([=] {
                    DelayedFocusing req;
                    req.filename = final_fn;
                    [self scheduleDelayedFocusing:req];
                    [self refreshPanel];
                });
        });
    }
    else if( m_FlatView ) {
        const bool focused = m_View.item && m_View.item.Filename() == _item.Filename() &&
                             m_View.item.Directory() == _item.Directory() && m_View.item.Host() == _item.Host();
        op->ObserveUnticketed(nc::ops::Operation::NotifyAboutCompletion, [=] {
            std::string final_fn = target_fn;
            if( const auto written = op->FirstWrittenDestinationPath() ) {
                if( const auto slash = written->rfind('/'); slash != std::string::npos && slash + 1 < written->size() )
                    final_fn = written->substr(slash + 1);
            }
            dispatch_to_main_queue([=] {
                if( !m_FlatView )
                    return;
                if( focused ) {
                    DelayedFocusing req;
                    req.filename = final_fn;
                    [self scheduleDelayedFocusing:req];
                }
                [self refreshPanel];
            });
        });
    }
    else if( !self.isUniform ) {
        const auto &orig_host = _item.Host();
        const auto &orig_dir = _item.Directory();
        const auto orig_fn = std::string{_item.Filename()};
        const bool focused = m_View.item && m_View.item.Filename() == _item.Filename() &&
                             m_View.item.Directory() == _item.Directory() && m_View.item.Host() == _item.Host();
        op->ObserveUnticketed(nc::ops::Operation::NotifyAboutCompletion, [=] {
            std::string final_fn = target_fn;
            if( const auto written = op->FirstWrittenDestinationPath() ) {
                if( const auto slash = written->rfind('/'); slash != std::string::npos && slash + 1 < written->size() )
                    final_fn = written->substr(slash + 1);
            }
            dispatch_to_main_queue([=] {
                if( self.isUniform || m_FlatView )
                    return;
                if( focused ) {
                    DelayedFocusing req;
                    req.filename = final_fn;
                    [self scheduleDelayedFocusing:req];
                }
                const auto current_listing = m_Data.ListingPtr();
                auto snapshot = std::make_shared<data::Model::ReloadSnapshot>(m_Data.SnapshotForReload());
                m_DirectoryReLoadingQ.Run([=] {
                    if( m_DirectoryReLoadingQ.IsStopped() )
                        return;
                    const auto updated = VFSListing::ProduceUpdatedTemporaryPanelListing(
                        *current_listing,
                        [&] { return m_DirectoryReLoadingQ.IsStopped(); },
                        [&](const unsigned _idx) -> std::optional<std::string> {
                            if( current_listing->Host(_idx) == orig_host &&
                                current_listing->Directory(_idx) == orig_dir &&
                                current_listing->Filename(_idx) == orig_fn ) {
                                return final_fn;
                            }
                            return std::nullopt;
                        });
                    if( !updated || m_DirectoryReLoadingQ.IsStopped() )
                        return;
                    auto prepared = std::make_shared<data::Model::PreparedLoad>(
                        data::Model::PrepareReload(updated, std::move(*snapshot)));
                    if( m_DirectoryReLoadingQ.IsStopped() )
                        return;
                    dispatch_to_main_queue([=] {
                        if( !self.isUniform && !m_FlatView && m_Data.ListingPtr() == current_listing )
                            [self installPreparedReload:std::move(*prepared)];
                    });
                });
            });
        });
    }

    [self.mainWindowController enqueueOperation:op];
}

- (void)panelViewDidBecomeFirstResponder
{
    [self.state activePanelChangedTo:self];
    [self updateAttachedQuickLook];
    [self updateAttachedBriefSystemOverview];
}

- (void)changeDataOptions:(const std::function<void(nc::panel::data::Model &_data)> &)_workload
{
    assert(dispatch_is_main_queue());
    assert(_workload);

    const auto pers = CursorBackup{m_View.curpos, m_Data};

    _workload(m_Data);

    [m_View dataUpdated];
    [m_View dataSortingHasChanged];
    m_View.curpos = pers.RestoredCursorPosition();
}

- (ActivityTicket)registerExtActivity
{
    auto ticket = call_locked(m_ActivitiesTicketsLock, [&] {
        m_ActivitiesTickets.emplace_back(m_NextActivityTicket);
        return ActivityTicket(self, m_NextActivityTicket++);
    });
    dispatch_to_main_queue([=] { [self updateSpinningIndicator]; });
    return ticket;
}

- (void)finishExtActivityWithTicket:(uint64_t)_ticket
{
    {
        auto lock = std::lock_guard{m_ActivitiesTicketsLock};
        auto i = std::ranges::find(m_ActivitiesTickets, _ticket);
        if( i == end(m_ActivitiesTickets) )
            return;
        m_ActivitiesTickets.erase(i);
    }
    dispatch_to_main_queue([=] { [self updateSpinningIndicator]; });
}

- (void)setLayoutIndex:(int)layoutIndex
{
    if( m_ViewLayoutIndex != layoutIndex ) {
        if( auto l = m_Layouts->GetLayout(layoutIndex) )
            if( !l->is_disabled() ) {
                m_ViewLayoutIndex = layoutIndex;
                m_AssignedViewLayout = l;
                [m_View setPresentationLayout:*l];
                [self markRestorableStateAsInvalid];
            }
    }
}

- (void)panelLayoutsChanged
{
    if( auto l = m_Layouts->GetLayout(m_ViewLayoutIndex) ) {
        if( m_AssignedViewLayout && *m_AssignedViewLayout == *l )
            return;

        if( !l->is_disabled() ) {
            m_AssignedViewLayout = l;
            [m_View setPresentationLayout:*l];
        }
        else {
            m_AssignedViewLayout = nc::panel::PanelViewLayoutsStorage::LastResortLayout();
            [m_View setPresentationLayout:*m_AssignedViewLayout];
        }
    }
}

- (void)panelViewDidChangePresentationLayout
{
    PanelViewLayout layout;
    layout.name = m_AssignedViewLayout->name;
    layout.layout = [m_View presentationLayout];

    if( layout != *m_AssignedViewLayout )
        m_Layouts->ReplaceLayout(std::move(layout), m_ViewLayoutIndex);
}

- (void)commitCancelableLoadingTask:(std::function<void(const std::function<bool()> &_is_cancelled)>)_task
{
    if( !dispatch_is_main_queue() ) {
        dispatch_to_main_queue(
            [self, task = std::move(_task)]() mutable { [self commitCancelableLoadingTask:std::move(task)]; });
        return;
    }

    if( !m_DirectoryLoadingQ.Empty() ) {
        // A back/forward navigation restores a listing through this path instead of
        // GoToDirWithContext. Treat it like a newer navigation: stop the current stream and run
        // only this task once the queue is dry.
        m_StreamingLoadId.fetch_add(1);
        if( m_PendingDirectoryChangeRequest && m_PendingDirectoryChangeRequest->LoadingResultCallback ) {
            m_PendingDirectoryChangeRequest->LoadingResultCallback(std::unexpected(Error{Error::POSIX, ECANCELED}));
        }
        m_PendingDirectoryChangeRequest.reset();
        m_PendingLoadingTask = std::move(_task);
        m_DirectoryLoadingQ.Stop();
        return;
    }

    if( m_PendingDirectoryChangeRequest && m_PendingDirectoryChangeRequest->LoadingResultCallback ) {
        m_PendingDirectoryChangeRequest->LoadingResultCallback(std::unexpected(Error{Error::POSIX, ECANCELED}));
    }
    m_PendingDirectoryChangeRequest.reset();
    m_PendingLoadingTask = nullptr;
    m_DirectoryLoadingQ.Run(
        [task = std::move(_task), sq = &m_DirectoryLoadingQ] { task([sq] { return sq->IsStopped(); }); });
}

- (bool)probeDirectoryAccessForRequest:(DirectoryChangeRequest &)_request
{
    const auto &directory = _request.RequestedDirectory;
    auto &vfs = *_request.VFS;
    auto &access_provider = *m_DirectoryAccessProvider;
    const auto has_access = access_provider.HasAccess(self, directory, vfs);
    if( has_access ) {
        return true;
    }
    else {
        if( _request.InitiatedByUser )
            return access_provider.RequestAccessSync(self, directory, vfs);
        else
            return false;
    }
}

- (std::expected<void, Error>)doGoToDirWithContext:(std::shared_ptr<DirectoryChangeRequest>)_request
                                          sortMode:(data::SortMode)_sort_mode
                                        hardFilter:(data::HardFilter)_hard_filter
                                        softFilter:(data::TextualFilter)_soft_filter
                                   previousListing:(const VFSListingPtr &)_previous_listing
{
    assert(_request != nullptr);
    assert(_request->VFS != nullptr);
    Log::Debug("[PanelController doGoToDirWithContext] was called with {}", *_request);

    try {
        if( ![self probeDirectoryAccessForRequest:*_request] ) {
            const std::expected<void, Error> err = std::unexpected(Error{Error::POSIX, EPERM});
            if( _request->LoadingResultCallback )
                dispatch_or_run_in_main_queue([callback = _request->LoadingResultCallback, err] { callback(err); });
            return err;
        }

        auto directory = _request->RequestedDirectory;
        auto &vfs = *_request->VFS;
        const auto canceller = VFSCancelChecker([&] { return m_DirectoryLoadingQ.IsStopped(); });

        const unsigned long fetch_flags = m_VFSFetchingFlags;

        // Deliver the listing to the panel chunk by chunk instead of producing a preview listing
        // and then replacing it with an unrelated full one: the first chunk is the first screenful,
        // every following chunk extends the same model in place. This is what keeps the scroll
        // position and the focused item intact while a huge directory is being read - the view
        // never sees a second, different listing.
        const unsigned long stream_id = m_StreamingLoadId.fetch_add(1) + 1;
        auto is_first_chunk = std::make_shared<bool>(true);
        auto saw_first_chunk = std::make_shared<bool>(false);
        auto stream_state = std::make_shared<data::Model::AppendState>();
        // Decouple kernel enumeration from listing patching and parallel index merges: the
        // enumerator thread pushes completed chunks into a bounded queue and returns straight to
        // getattrlistbulk(), while a dedicated merger worker runs ProducePatchedListing() and
        // Model::PrepareAppend() concurrently and posts ready-to-swap arrays to the main queue.
        struct StreamingMergePipeline {
            std::mutex mutex;
            std::condition_variable cv;
            std::vector<VFSListingPtr> pending_chunks;
            size_t pending_count = 0;
            bool producer_done = false;
            bool cancelled = false;
            bool merger_failed = false;
            bool merger_started = false;
        };
        auto pipe = std::make_shared<StreamingMergePipeline>();
        const bool use_async_pipeline = !dispatch_is_main_queue();
        nc::base::DispatchGroup merge_group{nc::base::DispatchGroup::High};
        const auto join_merger = at_scope_end([pipe, &merge_group] {
            {
                const std::lock_guard<std::mutex> lock(pipe->mutex);
                pipe->producer_done = true;
                pipe->cancelled = true;
            }
            pipe->cv.notify_all();
            merge_group.Wait();
        });
        const auto apply_merge_batch =
            [self, stream_id, stream_state](const std::shared_ptr<std::vector<VFSListingPtr>> &_batch) -> bool {
            if( _batch->empty() || m_StreamingLoadId.load() != stream_id || m_DirectoryLoadingQ.IsStopped() ||
                !stream_state->listing )
                return true;
            unsigned appended = 0;
            for( const VFSListingPtr &chunk : *_batch )
                appended += chunk->Count();
            VFSListingPtr patched = VFSListing::ProducePatchedListing(*stream_state->listing, {}, *_batch);
            if( patched == nullptr )
                patched = ProducePatchedListingGeneric(*stream_state->listing, {}, *_batch);
            if( patched == nullptr )
                return false;
            auto prepared_append = std::make_shared<data::Model::PreparedAppend>(
                data::Model::PrepareAppend(patched, appended, *stream_state));
            m_PendingStreamingInstalls.fetch_add(1, std::memory_order_acq_rel);
            dispatch_or_run_in_main_queue([self, stream_id, batch = _batch, prepared_append] {
                const auto finish_pending = at_scope_end([self] {
                    if( m_PendingStreamingInstalls.fetch_sub(1, std::memory_order_acq_rel) == 1 )
                        [self drainPendingRefreshIfIdle];
                });
                if( m_StreamingLoadId.load() != stream_id )
                    return;
                const unsigned total_count = prepared_append->listing->Count();
                const unsigned chunk_count = prepared_append->appended_count;
                [self applyPreparedAppend:std::move(*prepared_append) fallbackBatch:*batch];
                if( std::getenv("NC_PERF_LOG") != nullptr )
                    PerfLog("[perf] stream n={} chunk={}", total_count, chunk_count);
            });
            return true;
        };
        const auto flush_sync_pending = [pipe, apply_merge_batch] {
            auto batch = std::make_shared<std::vector<VFSListingPtr>>();
            {
                const std::lock_guard<std::mutex> lock(pipe->mutex);
                batch->swap(pipe->pending_chunks);
                pipe->pending_count = 0;
            }
            if( !apply_merge_batch(batch) ) {
                const std::lock_guard<std::mutex> lock(pipe->mutex);
                pipe->merger_failed = true;
            }
        };
        auto sync_flush_index = std::make_shared<size_t>(0);
        auto sync_last_flush =
            std::make_shared<std::chrono::steady_clock::time_point>(std::chrono::steady_clock::now());
        const auto start_async_merger = [self, stream_id, pipe, &merge_group, apply_merge_batch] {
            merge_group.Run([self, stream_id, pipe, apply_merge_batch] {
                size_t flush_index = 0;
                auto last_flush = std::chrono::steady_clock::now();
                while( true ) {
                    auto batch = std::make_shared<std::vector<VFSListingPtr>>();
                    {
                        std::unique_lock<std::mutex> lock(pipe->mutex);
                        while( true ) {
                            if( pipe->cancelled || m_StreamingLoadId.load() != stream_id ||
                                m_DirectoryLoadingQ.IsStopped() ) {
                                pipe->cancelled = true;
                                pipe->cv.notify_all();
                                return;
                            }
                            const auto [entry_budget, time_budget] = StreamingFlushBudget(flush_index);
                            const auto now = std::chrono::steady_clock::now();
                            const bool ready = !pipe->pending_chunks.empty() &&
                                               (pipe->producer_done || pipe->pending_count >= entry_budget ||
                                                (now - last_flush) >= time_budget);
                            if( ready ) {
                                batch->swap(pipe->pending_chunks);
                                pipe->pending_count = 0;
                                last_flush = now;
                                ++flush_index;
                                break;
                            }
                            if( pipe->producer_done && pipe->pending_chunks.empty() )
                                return;
                            const auto wake_at = last_flush + time_budget;
                            const auto poll_at = now + std::chrono::milliseconds(50);
                            pipe->cv.wait_until(lock, std::min(wake_at, poll_at));
                        }
                    }
                    pipe->cv.notify_all();
                    try {
                        if( !apply_merge_batch(batch) ) {
                            Log::Error("[PanelController] streaming merge failed to patch listing");
                            const std::lock_guard<std::mutex> lock(pipe->mutex);
                            pipe->merger_failed = true;
                            pipe->cancelled = true;
                            pipe->cv.notify_all();
                            return;
                        }
                    } catch( const std::exception &e ) {
                        Log::Error("[PanelController] streaming merge failed: {}", e.what());
                        const std::lock_guard<std::mutex> lock(pipe->mutex);
                        pipe->merger_failed = true;
                        pipe->cancelled = true;
                        pipe->cv.notify_all();
                        return;
                    } catch( ... ) {
                        Log::Error("[PanelController] streaming merge failed with unknown exception");
                        const std::lock_guard<std::mutex> lock(pipe->mutex);
                        pipe->merger_failed = true;
                        pipe->cancelled = true;
                        pipe->cv.notify_all();
                        return;
                    }
                }
            });
        };
        const auto on_chunk = [self,
                               stream_id,
                               is_first_chunk,
                               saw_first_chunk,
                               stream_state,
                               pipe,
                               use_async_pipeline,
                               start_async_merger,
                               flush_sync_pending,
                               sync_flush_index,
                               sync_last_flush,
                               _request,
                               _sort_mode,
                               _hard_filter,
                               _soft_filter](VFSListingPtr _chunk) -> bool {
            if( m_StreamingLoadId.load() != stream_id || m_DirectoryLoadingQ.IsStopped() )
                return false; // superseded by a newer navigation or cancelled outright
            if( *is_first_chunk ) {
                *is_first_chunk = false;
                *saw_first_chunk = true;
                // the expensive part of the model setup happens here, on the fetching queue
                auto prepared = std::make_shared<data::Model::PreparedLoad>(data::Model::PrepareLoad(
                    _chunk, data::Model::PanelType::Directory, _sort_mode, _hard_filter, _soft_filter));
                prepared->preserve_current_view_state = true;
                *stream_state = data::Model::MakeAppendState(*prepared, _sort_mode);
                m_PendingStreamingInstalls.fetch_add(1, std::memory_order_acq_rel);
                dispatch_or_run_in_main_queue([self, stream_id, prepared, _request] {
                    const auto finish_pending = at_scope_end([self] {
                        if( m_PendingStreamingInstalls.fetch_sub(1, std::memory_order_acq_rel) == 1 )
                            [self drainPendingRefreshIfIdle];
                    });
                    if( m_StreamingLoadId.load() != stream_id )
                        return;
                    const auto perf_begin = std::chrono::steady_clock::now();
                    [self cancelPreviewSizeCalculation];
                    [self setListingIncomplete:false];
                    [m_View savePathState];
                    m_FlatView = false;
                    m_FlatViewHost.reset();
                    m_FlatViewRoot.clear();
                    ++m_FlatViewGeneration;
                    m_Data.InstallLoad(std::move(*prepared));
                    const auto perf_loaded = std::chrono::steady_clock::now();
                    for( const auto &i : _request->RequestSelectedEntries )
                        m_Data.CustomFlagsSelectSorted(m_Data.SortedIndexForName(i), true);
                    m_DataGeneration++;
                    [m_View dataUpdated];
                    const auto perf_updated = std::chrono::steady_clock::now();
                    [m_View panelChangedWithFocusedFilename:_request->RequestFocusedEntry
                                          loadPreviousState:_request->LoadPreviousViewState];
                    [self onPathChanged];
                    if( std::getenv("NC_PERF_LOG") != nullptr ) {
                        using namespace std::chrono;
                        const auto perf_end = steady_clock::now();
                        const auto ms = [](auto _from, auto _to) {
                            return static_cast<double>(duration_cast<microseconds>(_to - _from).count()) / 1000.0;
                        };
                        PerfLog("[perf] ui n={} modelLoad={:.1f}ms dataUpdated={:.1f}ms tail={:.1f}ms "
                                "total={:.1f}ms",
                                m_Data.ListingPtr()->Count(),
                                ms(perf_begin, perf_loaded),
                                ms(perf_loaded, perf_updated),
                                ms(perf_updated, perf_end),
                                ms(perf_begin, perf_end));
                    }
                });
            }
            else if( use_async_pipeline ) {
                // Bounded backpressure keeps queued chunks from growing unbounded if sorting lags
                // behind enumeration.
                constexpr size_t max_queued_entries = size_t{512} * 1024;
                bool need_start_merger = false;
                {
                    std::unique_lock<std::mutex> lock(pipe->mutex);
                    while( pipe->pending_count >= max_queued_entries && !pipe->cancelled ) {
                        if( m_StreamingLoadId.load() != stream_id || m_DirectoryLoadingQ.IsStopped() ) {
                            pipe->cancelled = true;
                            lock.unlock();
                            pipe->cv.notify_all();
                            return false;
                        }
                        pipe->cv.wait_for(lock, std::chrono::milliseconds(50));
                    }
                    if( pipe->cancelled )
                        return false;
                    pipe->pending_count += _chunk->Count();
                    pipe->pending_chunks.emplace_back(std::move(_chunk));
                    if( !pipe->merger_started ) {
                        pipe->merger_started = true;
                        need_start_merger = true;
                    }
                }
                if( need_start_merger )
                    start_async_merger();
                pipe->cv.notify_one();
            }
            else {
                bool should_flush = false;
                {
                    const std::lock_guard<std::mutex> lock(pipe->mutex);
                    pipe->pending_count += _chunk->Count();
                    pipe->pending_chunks.emplace_back(std::move(_chunk));
                    const auto [entry_budget, time_budget] = StreamingFlushBudget(*sync_flush_index);
                    const auto now = std::chrono::steady_clock::now();
                    should_flush = pipe->pending_count >= entry_budget || (now - *sync_last_flush) >= time_budget;
                    if( should_flush ) {
                        *sync_last_flush = now;
                        ++(*sync_flush_index);
                    }
                }
                if( should_flush )
                    flush_sync_pending();
            }
            return true;
        };

        const std::expected<void, Error> stream_result =
            vfs.FetchDirectoryListingIncremental(directory, fetch_flags, canceller, on_chunk);
        const bool was_cancelled = !stream_result && IsCancellation(stream_result.error());
        if( use_async_pipeline ) {
            {
                const std::lock_guard<std::mutex> lock(pipe->mutex);
                pipe->producer_done = true;
                if( was_cancelled )
                    pipe->cancelled = true;
            }
            pipe->cv.notify_all();
            merge_group.Wait();
        }
        else if( !was_cancelled ) {
            flush_sync_pending();
        }
        bool merger_failed = false;
        {
            const std::lock_guard<std::mutex> lock(pipe->mutex);
            merger_failed = pipe->merger_failed;
        }
        std::expected<void, Error> final_result = stream_result;
        if( merger_failed && (final_result || IsCancellation(final_result.error())) &&
            m_StreamingLoadId.load() == stream_id && !m_DirectoryLoadingQ.IsStopped() ) {
            final_result = std::unexpected(Error{Error::POSIX, EIO});
        }
        if( final_result && !merger_failed && stream_state->listing && m_StreamingLoadId.load() == stream_id &&
            !m_DirectoryLoadingQ.IsStopped() ) {
            if( auto *const native_host = dynamic_cast<VFSNativeHost *>(&vfs) )
                native_host->CacheDirectoryListing(directory, fetch_flags, stream_state->listing);
        }
        if( !final_result && !IsCancellation(final_result.error()) && *saw_first_chunk ) {
            // The first screenful is already visible, so do not throw it away on a late error;
            // mark the header instead and let the user retry/refresh.
            dispatch_or_run_in_main_queue([self, stream_id] {
                if( m_StreamingLoadId.load() == stream_id )
                    [self setListingIncomplete:true];
            });
        }
        if( _request->LoadingResultCallback )
            dispatch_or_run_in_main_queue(
                [callback = _request->LoadingResultCallback, final_result] { callback(final_result); });
        if( !final_result )
            return std::unexpected(final_result.error());
    } catch( std::exception &e ) {
        ShowExceptionAlert(e);
    } catch( ... ) {
        ShowExceptionAlert();
    }
    return {};
}

- (std::expected<void, Error>)GoToDirWithContext:(std::shared_ptr<DirectoryChangeRequest>)_request
{
    if( _request == nullptr )
        return std::unexpected(Error{Error::POSIX, EINVAL});

    if( !dispatch_is_main_queue() ) {
        dispatch_to_main_queue([self, _request] { [self GoToDirWithContext:_request]; });
        return {};
    }

    m_DeferredInitialLoad = nullptr;
    m_DeferredLocation.reset();

    const uint64_t epoch = m_NavigationEpoch.fetch_add(1) + 1;
    if( _request->LoadingResultEpoch )
        *_request->LoadingResultEpoch = epoch;
    if( _request->RequestedDirectory.empty() || _request->RequestedDirectory.front() != '/' ||
        _request->VFS == nullptr )
        return std::unexpected(Error{Error::POSIX, EINVAL});

    assert(_request != nullptr);
    assert(_request->VFS != nullptr);
    Log::Debug("[PanelController GoToDirWithContext] was called with {}", *_request);

    if( nc::dispatch_is_main_queue() )
        [self cancelPreviewSizeCalculation];

    // The sort order and the filters are owned by the model, which is main-thread-only - take a
    // snapshot of them here so that the heavy part of the load can run on a background queue.
    const data::SortMode sort_mode = m_Data.SortMode();
    const data::HardFilter hard_filtering = m_Data.HardFiltering();
    const data::TextualFilter soft_filtering = m_Data.SoftFiltering();

    if( !_request->PerformAsynchronous ) {
        assert(dispatch_is_main_queue());
        m_StreamingLoadId.fetch_add(1);
        m_DirectoryLoadingQ.Stop();
        m_DirectoryLoadingQ.Wait();
        if( m_PendingDirectoryChangeRequest && m_PendingDirectoryChangeRequest->LoadingResultCallback ) {
            m_PendingDirectoryChangeRequest->LoadingResultCallback(std::unexpected(Error{Error::POSIX, ECANCELED}));
        }
        m_PendingDirectoryChangeRequest.reset();
        m_PendingLoadingTask = nullptr;

        const std::expected<void, Error> result = [self doGoToDirWithContext:_request
                                                                    sortMode:sort_mode
                                                                  hardFilter:hard_filtering
                                                                  softFilter:soft_filtering
                                                             previousListing:m_Data.ListingPtr()];
        return result;
    }
    else {
        if( !m_DirectoryLoadingQ.Empty() ) {
            // Do not ignore navigation while a huge directory is streaming in. Cancel the current
            // fetch and remember only the newest request; startPendingDirectoryLoadIfPossible will
            // run it when the serial queue becomes dry.
            m_StreamingLoadId.fetch_add(1);
            if( m_PendingDirectoryChangeRequest && m_PendingDirectoryChangeRequest->LoadingResultCallback ) {
                m_PendingDirectoryChangeRequest->LoadingResultCallback(std::unexpected(Error{Error::POSIX, ECANCELED}));
            }
            m_PendingDirectoryChangeRequest = std::move(_request);
            m_PendingLoadingTask = nullptr;
            m_DirectoryLoadingQ.Stop();
            return {};
        }

        if( m_PendingDirectoryChangeRequest && m_PendingDirectoryChangeRequest->LoadingResultCallback ) {
            m_PendingDirectoryChangeRequest->LoadingResultCallback(std::unexpected(Error{Error::POSIX, ECANCELED}));
        }
        m_PendingDirectoryChangeRequest.reset();
        m_PendingLoadingTask = nullptr;
        const VFSListingPtr previous_listing = m_Data.ListingPtr();
        m_DirectoryLoadingQ.Run([=] {
            [self doGoToDirWithContext:_request
                              sortMode:sort_mode
                            hardFilter:hard_filtering
                            softFilter:soft_filtering
                       previousListing:previous_listing];
        });
        return {};
    }
}

- (uint64_t)navigationEpoch
{
    return m_NavigationEpoch.load();
}

- (uint64_t)beginNavigationEpoch
{
    return m_NavigationEpoch.fetch_add(1) + 1;
}

- (bool)listingIncomplete
{
    return m_Data.IsIncomplete();
}

- (void)loadListing:(const VFSListingPtr &)_listing
{
    const uint64_t epoch = [self beginNavigationEpoch];
    [self loadListing:_listing navigationEpoch:epoch];
}

- (void)loadListing:(const VFSListingPtr &)_listing navigationEpoch:(uint64_t)_epoch
{
    [self loadListing:_listing navigationEpoch:_epoch preserveFlatView:false];
}

- (void)setDeferredInitialLoad:(std::function<void()>)_loader location:(const nc::panel::PersistentLocation &)_location
{
    dispatch_assert_main_queue();
    m_DeferredInitialLoad = std::move(_loader);
    m_DeferredLocation = _location;
    m_PendingInitialLocation = _location;
}

- (void)setPendingInitialLocation:(const nc::panel::PersistentLocation &)_location
{
    dispatch_assert_main_queue();
    m_PendingInitialLocation = _location;
}

- (void)triggerDeferredInitialLoadIfNeeded
{
    dispatch_assert_main_queue();
    if( !m_DeferredInitialLoad )
        return;
    auto loader = std::move(m_DeferredInitialLoad);
    m_DeferredInitialLoad = nullptr;
    m_DeferredLocation.reset();
    // Keep m_PendingInitialLocation intact until a real listing is loaded (in onPathChanged),
    // so state encoding and tab titles do not lose the tab while its async load is in flight.
    loader();
}

- (bool)hasDeferredInitialLoad
{
    return static_cast<bool>(m_DeferredInitialLoad);
}

- (const std::optional<nc::panel::PersistentLocation> &)deferredLocation
{
    return m_DeferredLocation;
}

- (const std::optional<nc::panel::PersistentLocation> &)pendingInitialLocation
{
    return m_PendingInitialLocation;
}

- (void)loadListing:(const VFSListingPtr &)_listing
     navigationEpoch:(uint64_t)_epoch
    preserveFlatView:(bool)_preserve_flat_view
{
    [self loadListing:_listing navigationEpoch:_epoch preserveFlatView:_preserve_flat_view completion:nullptr];
}

- (void)loadListing:(const VFSListingPtr &)_listing
     navigationEpoch:(uint64_t)_epoch
    preserveFlatView:(bool)_preserve_flat_view
          completion:(std::function<void()>)_completion
{
    auto shared_completion = std::make_shared<std::function<void()>>(std::move(_completion));
    dispatch_or_run_in_main_queue([self, _listing, _epoch, _preserve_flat_view, shared_completion] {
        if( _epoch != m_NavigationEpoch.load() )
            return;
        m_DeferredInitialLoad = nullptr;
        m_DeferredLocation.reset();
        [self cancelBackgroundOperationsUpdatingQuickLook:false]; // clean running operations if any
        if( !_preserve_flat_view && m_FlatView ) {
            m_FlatView = false;
            m_FlatViewHost.reset();
            m_FlatViewRoot.clear();
            ++m_FlatViewGeneration;
        }

        const auto panel_type =
            _listing->IsUniform() ? data::Model::PanelType::Directory : data::Model::PanelType::Temporary;

        // Offload sorting/indexing of large listings (e.g. Flat View / Find results) off the main thread.
        if( _listing->Count() >= 20'000 ) {
            const auto sort_mode = m_Data.SortMode();
            const auto hard_filter = m_Data.HardFiltering();
            const auto soft_filter = m_Data.SoftFiltering();
            auto activity = std::make_shared<ActivityTicket>([self registerExtActivity]);
            __weak PanelController *weak_self = self;
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0),
                           [weak_self,
                            _listing,
                            _epoch,
                            panel_type,
                            sort_mode,
                            hard_filter,
                            soft_filter,
                            activity,
                            shared_completion] {
                               auto prepared = std::make_shared<data::Model::PreparedLoad>(
                                   data::Model::PrepareLoad(_listing, panel_type, sort_mode, hard_filter, soft_filter));
                               prepared->preserve_current_view_state = true;
                               dispatch_to_main_queue(
                                   [weak_self, _epoch, prepared = std::move(prepared), activity, shared_completion] {
                                       PanelController *const pc = weak_self;
                                       if( pc == nil || _epoch != pc->m_NavigationEpoch.load() )
                                           return;
                                       [pc setListingIncomplete:false];
                                       [pc->m_View savePathState];
                                       pc->m_Data.InstallLoad(std::move(*prepared));
                                       pc->m_DataGeneration++;
                                       [pc->m_View dataUpdated];
                                       [pc->m_View panelChangedWithFocusedFilename:"" loadPreviousState:false];
                                       [pc onPathChanged];
                                       if( *shared_completion )
                                           (*shared_completion)();
                                   });
                           });
            return;
        }

        const auto perf_begin = std::chrono::steady_clock::now();
        [self setListingIncomplete:false];
        [m_View savePathState];
        m_Data.Load(_listing, panel_type);
        const auto perf_loaded = std::chrono::steady_clock::now();
        m_DataGeneration++;
        [m_View dataUpdated];
        const auto perf_updated = std::chrono::steady_clock::now();
        [m_View panelChangedWithFocusedFilename:"" loadPreviousState:false];
        [self onPathChanged];
        if( *shared_completion )
            (*shared_completion)();
        if( std::getenv("NC_PERF_LOG") != nullptr ) {
            using namespace std::chrono;
            const auto perf_end = steady_clock::now();
            const auto ms = [](auto _from, auto _to) {
                return static_cast<double>(duration_cast<microseconds>(_to - _from).count()) / 1000.0;
            };
            PerfLog("[perf] ui n={} loadListing={:.1f}ms dataUpdated={:.1f}ms pathChanged={:.1f}ms total={:.1f}ms",
                    _listing->Count(),
                    ms(perf_begin, perf_loaded),
                    ms(perf_loaded, perf_updated),
                    ms(perf_updated, perf_end),
                    ms(perf_begin, perf_end));
        }
    });
}

- (bool)isFlatView
{
    return m_FlatView;
}

- (std::string)flatViewRoot
{
    return m_FlatViewRoot;
}

- (const VFSHostPtr &)flatViewHost
{
    return m_FlatViewHost;
}

- (void)toggleFlatView
{
    if( m_FlatView ) {
        [self leaveFlatView];
        return;
    }

    if( !self.isUniform )
        return;

    const VFSHostPtr host = self.vfs;
    const std::string root = m_Data.DirectoryPathWithTrailingSlash();
    if( host == nullptr || root.empty() )
        return;

    m_FlatViewHost = host;
    m_FlatViewRoot = root;
    m_FlatView = true;
    ++m_FlatViewGeneration;
    m_FlatTruncationReported = false;
    [self reloadFlatView];
}

- (void)leaveFlatView
{
    const VFSHostPtr host = m_FlatViewHost;
    const std::string root = m_FlatViewRoot;

    m_FlatView = false;
    m_FlatViewHost.reset();
    m_FlatViewRoot.clear();
    ++m_FlatViewGeneration;

    if( host == nullptr || root.empty() )
        return;

    const auto request = std::make_shared<DirectoryChangeRequest>();
    request->RequestedDirectory = root;
    request->VFS = host;
    request->PerformAsynchronous = true;
    [self GoToDirWithContext:request];
}

- (void)reportFlatViewTruncation:(size_t)_scanned_items
                     directories:(size_t)_scanned_directories
                       timed_out:(bool)_timed_out
                         skipped:(size_t)_skipped
                       truncated:(bool)_truncated
{
    assert(dispatch_is_main_queue());
    Log::Warn("The flat view of '{}' was truncated: {} entries in {} directories, timed out: {}, the limits are "
              "{} / {}",
              m_FlatViewRoot,
              _scanned_items,
              _scanned_directories,
              _timed_out,
              ConfigFlatViewMaxItems(),
              ConfigFlatViewMaxDirectories());
    // Leaving cloud-synced directories out is deliberate, so it gets one explanation per launch
    // rather than a dialog every time a flat view is opened.
    static std::atomic<bool> s_cloud_skip_reported{false};
    const bool cloud_skip_only = _skipped > 0 && !_timed_out && !_truncated;
    if( cloud_skip_only && s_cloud_skip_reported.exchange(true) ) {
        Log::Info("The flat view of '{}' skipped {} cloud-synced directories", m_FlatViewRoot, _skipped);
        return;
    }
    if( m_FlatTruncationReported )
        return; // don't nag on every refresh
    m_FlatTruncationReported = true;

    NCAlert *const alert = [[NCAlert alloc] init];
    alert.messageText = NSLocalizedString(@"The flat view is incomplete", "");
    NSString *const reason = [&] {
        if( cloud_skip_only )
            return NSLocalizedString(
                @"Cloud-synced directories (Library/CloudStorage and Library/Mobile Documents) are skipped in the "
                @"flat view, so their contents are not listed. That can be changed with the "
                @"filePanel.general.flatViewSkipCloudStorage setting.",
                "");
        if( _timed_out )
            return [NSString
                stringWithFormat:NSLocalizedString(@"Scanning took too long, so only the first %ld entries are shown. "
                                                   @"Some directories (usually ones synced by a cloud provider) answer "
                                                   @"very slowly. The time limit can be raised with the "
                                                   @"filePanel.general.flatViewMaxSeconds setting.",
                                                   ""),
                                 static_cast<long>(_scanned_items)];
        return [NSString
            stringWithFormat:NSLocalizedString(@"There are too many entries under this directory - only the first %ld "
                                               @"are shown. The limit can be raised with the "
                                               @"filePanel.general.flatViewMaxItems setting.",
                                               ""),
                             static_cast<long>(_scanned_items)];
    }();
    alert.informativeText = reason;
    [alert addButtonWithTitle:NSLocalizedString(@"OK", "")];
    if( NSWindow *const window = m_View.window )
        [alert beginSheetModalForWindow:window completionHandler:nil];
    else
        [alert runModal];
}

- (void)reloadFlatView
{
    if( !m_FlatView )
        return;

    const VFSHostPtr host = m_FlatViewHost;
    const std::string root = m_FlatViewRoot;
    const unsigned long generation = m_FlatViewGeneration;
    const unsigned long fetch_flags = m_VFSFetchingFlags;
    if( host == nullptr || root.empty() )
        return;

    const size_t max_items = static_cast<size_t>(ConfigFlatViewMaxItems());
    const size_t max_directories = static_cast<size_t>(ConfigFlatViewMaxDirectories());
    const double max_seconds = static_cast<double>(ConfigFlatViewMaxSeconds());
    const std::vector<std::string> skip_prefixes = FlatViewCloudSkipPrefixes(root);
    const size_t threads = [&]() -> size_t {
        const long configured = ConfigFlatScanThreads();
        if( configured > 0 )
            return std::min<size_t>(static_cast<size_t>(configured), 32);
        return std::min<size_t>(std::max(1u, std::thread::hardware_concurrency()), 8);
    }();
    __weak PanelController *weak_self = self;
    [self commitCancelableLoadingTask:[host,
                                       root,
                                       generation,
                                       fetch_flags,
                                       max_items,
                                       max_directories,
                                       threads,
                                       max_seconds,
                                       skip_prefixes,
                                       weak_self](const std::function<bool()> &_is_cancelled) {
        const auto flat_begin = std::chrono::steady_clock::now();
        const nc::core::FlatListingResult result = BuildFlatListingForPanel(
            host, root, fetch_flags, _is_cancelled, max_items, max_directories, threads, max_seconds, skip_prefixes);
        if( std::getenv("NC_PERF_LOG") != nullptr ) {
            using namespace std::chrono;
            const auto ms = duration_cast<milliseconds>(steady_clock::now() - flat_begin).count();
            PerfLog("[perf] flat root={} items={} dirs={} skipped={} truncated={} listing={} took={}ms "
                    "scan={}ms compose={}ms fetch={}ms fold={}ms threads={} strategy={}",
                    root,
                    result.scanned_items,
                    result.scanned_directories,
                    result.skipped_cloud_directories,
                    result.truncated ? 1 : 0,
                    result.listing ? 1 : 0,
                    static_cast<long long>(ms),
                    result.scan_ms,
                    result.compose_ms,
                    result.fetch_ms,
                    result.fold_ms,
                    threads,
                    ConfigFlatScanStrategy().c_str());
        }
        if( !result.listing )
            return; // cancelled, or nothing could be fetched at all
        dispatch_to_main_queue([weak_self, result, generation] {
            PanelController *const panel = weak_self;
            if( panel == nil || !panel->m_FlatView || panel->m_FlatViewGeneration != generation )
                return;
            const uint64_t epoch = [panel beginNavigationEpoch];
            std::function<void()> on_done;
            if( result.truncated || result.skipped_cloud_directories > 0 ) {
                on_done = [weak_self, result, generation] {
                    PanelController *const p = weak_self;
                    if( p == nil || !p->m_FlatView || p->m_FlatViewGeneration != generation )
                        return;
                    [p reportFlatViewTruncation:result.scanned_items
                                    directories:result.scanned_directories
                                      timed_out:result.timed_out
                                        skipped:result.skipped_cloud_directories
                                      truncated:result.truncated];
                };
            }
            [panel loadListing:result.listing
                 navigationEpoch:epoch
                preserveFlatView:true
                      completion:std::move(on_done)];
        });
    }];
}

- (void)recoverFromInvalidDirectory
{
    std::filesystem::path initial_path = EnsureNoTrailingSlash(self.currentDirectoryPath);
    auto initial_vfs = self.vfs;
    const auto native_host = m_NativeHost->SharedPtr();
    m_DirectoryLoadingQ.Run([=] {
        // 1st - try to locate a valid dir in current host
        std::filesystem::path path = initial_path;
        const auto &vfs = initial_vfs;

        while( true ) {
            if( vfs->IterateDirectoryListing(path.native(), [](const VFSDirEnt &) { return false; }) ) {
                dispatch_to_main_queue([=] {
                    const auto request = std::make_shared<DirectoryChangeRequest>();
                    request->RequestedDirectory = path.native();
                    request->VFS = vfs;
                    request->PerformAsynchronous = true;
                    [self GoToDirWithContext:request];
                });
                return;
            }

            if( path == "/" )
                break;

            path = path.parent_path();
        }

        // we can't work on this vfs. currently for simplicity - just go home
        const auto request = std::make_shared<DirectoryChangeRequest>();
        request->RequestedDirectory = nc::base::CommonPaths::Home();
        request->VFS = native_host;
        request->PerformAsynchronous = true;
        dispatch_to_main_queue([self, request] { [self GoToDirWithContext:request]; });
    });
}

- (void)scheduleDelayedFocusing:(const DelayedFocusing &)request
{
    assert(dispatch_is_main_queue()); // to preserve against fancy threading stuff
    // we assume that _item_name will not contain any forward slashes

    if( request.filename.empty() )
        return;

    nc::panel::Log::Trace("[PanelController scheduleDelayedFocusing] called for '{}'", request.filename);

    m_DelayedSelection.request_end = nc::base::machtime() + request.timeout;
    m_DelayedSelection.filename = request.filename;
    m_DelayedSelection.done = request.done;

    if( request.check_now )
        [self checkAgainstRequestedFocusing];
}

// This function checks if a requested focusing can be satisfied and if so - changes the cursor.
// The check is destructive/has side effects - it clears a focus request if either it was satisfied
// or if it became outdated.
// Returns true if the request was satisfied and the cursor position was changed.
- (bool)checkAgainstRequestedFocusing
{
    assert(dispatch_is_main_queue()); // to preserve against fancy threading stuff
    if( m_DelayedSelection.filename.empty() )
        return false;

    if( nc::base::machtime() > m_DelayedSelection.request_end ) {
        nc::panel::Log::Trace("[PanelController checkAgainstRequestedFocusing] removing a stale request for '{}'",
                              m_DelayedSelection.filename);
        if( m_Data.IsLoaded() )
            m_PendingInitialLocation.reset();
        [self clearFocusingRequest];
        return false;
    }

    // now try to find it
    int raw_index = m_Data.RawIndexForName(m_DelayedSelection.filename);
    if( raw_index < 0 )
        return false;
    nc::panel::Log::Trace("[PanelController checkAgainstRequestedFocusing] found an entry for '{}'",
                          m_DelayedSelection.filename);

    // we found this entry. regardless of appearance of this entry in current directory presentation
    // there's no reason to search for it again
    auto done = std::move(m_DelayedSelection.done);

    const int sort_index = m_Data.SortedIndexForRawIndex(raw_index);
    if( sort_index >= 0 ) {
        m_View.curpos = sort_index;
        if( !self.isActive )
            [self.state ActivatePanelByController:self];
        if( done )
            done();
    }

    // focus requests are one-shot
    if( m_Data.IsLoaded() )
        m_PendingInitialLocation.reset();
    [self clearFocusingRequest];

    // return 'true' only if the entry was actually focused, regardless if it is present in raw
    // listing.
    return sort_index >= 0;
}

- (void)clearFocusingRequest
{
    m_DelayedSelection.filename.clear();
    m_DelayedSelection.done = nullptr;
}

- (BriefSystemOverview *)briefSystemOverview
{
    return [self.state briefSystemOverviewForPanel:self make:false];
}

- (id<NCPanelPreview>)quickLook
{
    return [self.state quickLookForPanel:self make:false];
}

- (nc::panel::PanelViewLayoutsStorage &)layoutStorage
{
    return *m_Layouts;
}

- (nc::core::VFSInstanceManager &)vfsInstanceManager
{
    return *m_VFSInstanceManager;
}

- (int)quickSearchNeedsCursorPosition:(NCPanelQuickSearch *) [[maybe_unused]] _qs
{
    return m_View.curpos;
}

- (void)quickSearch:(NCPanelQuickSearch *) [[maybe_unused]] _qs wantsToSetCursorPosition:(int)_cursor_position
{
    m_View.curpos = _cursor_position;
}

- (void)quickSearchHasChangedVolatileData:(NCPanelQuickSearch *) [[maybe_unused]] _qs
{
    [m_View volatileDataChanged];
}

- (void)quickSearchHasUpdatedData:(NCPanelQuickSearch *) [[maybe_unused]] _qs
{
    [m_View dataUpdated];
}

- (void)quickSearch:(NCPanelQuickSearch *) [[maybe_unused]] _qs
    wantsToSetSearchPrompt:(NSString *)_prompt
          withMatchesCount:(int)_count
{
    m_View.headerView.searchPrompt = _prompt;
    m_View.headerView.searchMatches = _count;
}

- (bool)isDoingBackgroundLoading
{
    return !m_DirectoryLoadingQ.Empty();
}

- (std::unique_ptr<nc::panel::DragReceiver>)panelView:(PanelView *) [[maybe_unused]] _view
                      requestsDragReceiverForDragging:(id<NSDraggingInfo>)_dragging
                                               onItem:(int)_on_sorted_index
                                     shieldSubfolders:(bool)_shield_subfolders
{
    return std::make_unique<nc::panel::DragReceiver>(
        self, _dragging, _on_sorted_index, *m_NativeFSManager, *m_NativeHost, _shield_subfolders);
}

- (void)hintAboutFilesystemChange
{
    Log::Trace("[PanelController hintAboutFilesystemChange] was called");
    dispatch_assert_main_queue(); // to preserve against fancy threading stuff
    if( self.receivesUpdateNotifications ) {
        // check in some future that the notification actually came
        const auto timestamp = nc::base::machtime();
        const uint64_t expected_epoch = m_NavigationEpoch.load();
        __weak PanelController *weak_me = self;
        dispatch_to_main_queue_after(g_FilesystemHintTriggerDelay, [weak_me, timestamp, expected_epoch] {
            if( PanelController *const me = weak_me ) {
                if( me->m_NavigationEpoch.load() != expected_epoch )
                    return;
                // A full reload whose directory enumeration started after the hint already
                // reflects all filesystem changes completed before the hint.
                if( me->m_LastFullReloadStartTicks > timestamp )
                    return;
                // Avoid forcing an expensive full reload on large directories if a clean
                // incremental patch from FSEvents received strictly after the hint already applied
                // and no full reload is pending. Small directories keep the cheap fallback reload.
                if( me->m_Data.RawEntriesCount() >= 2048 && !me->m_PendingFullRefresh &&
                    me->m_LastCleanIncrementalTicks > timestamp )
                    return;

                // nope, stale -> refresh
                [me refreshPanel];
            }
        });
    }
    else {
        // immediately request a listing reload since a notification won't come anyway
        [self refreshPanel];
    }
}

@end
